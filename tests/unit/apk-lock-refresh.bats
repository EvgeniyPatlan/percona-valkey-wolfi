#!/usr/bin/env bats

# scripts/lib/apk-lock-refresh.py <lock> <out>: the entries of locally built packages are recomputed from the apks.

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  S=$ROOT/scripts/lib/apk-lock-refresh.py
  T=$BATS_TEST_TMPDIR
  mkdir -p "$T/repo"
  cd "$T" || return 1
  # mkapk <path> <name> <version> [signed=1]: an apk of three gzip members (signature, control, data)
  mkapk() {
    python3 -I - "$@" << 'EOF'
import gzip, io, sys, tarfile
path, name, ver = sys.argv[1:4]
signed = (sys.argv[4] if len(sys.argv) > 4 else "1") == "1"
def member(files):
    b = io.BytesIO()
    with tarfile.open(fileobj=b, mode="w") as t:
        for n, data in files:
            i = tarfile.TarInfo(n); i.size = len(data); t.addfile(i, io.BytesIO(data))
    return gzip.compress(b.getvalue(), mtime=0)
out = b""
if signed:
    out += member([(".SIGN.RSA.valkey-wolfi.rsa.pub", b"sig-" + name.encode())])
out += member([(".PKGINFO", f"pkgname = {name}\npkgver = {ver}\narch = x86_64\n".encode())])
out += member([("usr/bin/" + name, b"data-" + name.encode())])
open(path, "wb").write(out)
EOF
  }
  mkapk repo/percona-valkey-9.9.1-r0.apk percona-valkey 9.9.1-r0
  stale='"signature":{"range":"bytes=0-1","checksum":"sha1-AA=="},"control":{"range":"bytes=2-3","checksum":"sha1-AA=="},"data":{"range":"bytes=4-5","checksum":"sha256-AA=="},"checksum":"Q1AA=="'
  remote='{"name":"busybox","url":"https://packages.wolfi.dev/os/x86_64/busybox-1.0-r0.apk","version":"1.0-r0","architecture":"x86_64","signature":{"range":"","checksum":""},"control":{"range":"bytes=0-9","checksum":"sha1-BB=="},"data":{"range":"bytes=10-19","checksum":"sha256-BB=="},"checksum":"Q1BB=="}'
  lockjson() { # lockjson <local-version>
    printf '{"version":"v1","config":{"name":"x"},"contents":{"repositories":[],"packages":[%s,{"name":"percona-valkey","url":"repo/percona-valkey-9.9.1-r0.apk","version":"%s","architecture":"x86_64",%s}]}}\n' \
      "$remote" "$1" "$stale"
  }
  lockjson 9.9.1-r0 > lock.json
}

# expected <apk> <field>: what the refreshed entry must hold, computed independently
expected() {
  python3 -I - "$@" << 'EOF'
import base64, hashlib, sys, zlib
b = open(sys.argv[1], "rb").read()
ms, off = [], 0
while off < len(b):
    d = zlib.decompressobj(31); d.decompress(b[off:]); n = len(b) - off - len(d.unused_data); ms.append((off, n)); off += n
(so, sn), (co, cn), (do, dn) = ms
b64 = lambda h: base64.b64encode(h).decode()
print({
  "signature": f"bytes=0-{sn-1} sha1-{b64(hashlib.sha1(b[so:so+sn]).digest())}",
  "control": f"bytes={co}-{co+cn-1} sha1-{b64(hashlib.sha1(b[co:co+cn]).digest())}",
  "data": f"bytes={do}-{do+dn-1} sha256-{b64(hashlib.sha256(b[do:do+dn]).digest())}",
  "checksum": "Q1" + b64(hashlib.sha1(b[co:co+cn]).digest()),
}[sys.argv[2]])
EOF
}

field() { # field <lock> <package> <signature|control|data|checksum>
  python3 -I -c '
import json, sys
p = [p for p in json.load(open(sys.argv[1]))["contents"]["packages"] if p["name"] == sys.argv[2]][0]
f = p[sys.argv[3]]
print(f if isinstance(f, str) else (f["range"] + " " + f["checksum"]).strip())' "$@"
}

@test "local packages get the ranges and checksums of the built apk; Wolfi entries and the rest stay as committed" {
  cp lock.json lock.orig
  run python3 -I "$S" lock.json out.json
  [ "$status" -eq 0 ]
  cmp lock.json lock.orig
  for f in signature control data checksum; do
    [ "$(field out.json percona-valkey $f)" = "$(expected repo/percona-valkey-9.9.1-r0.apk $f)" ]
  done
  python3 -I -c '
import json, sys
a, b = json.load(open("lock.orig")), json.load(open("out.json"))
assert a["version"] == b["version"] and a["config"] == b["config"]
assert a["contents"]["packages"][0] == b["contents"]["packages"][0]
assert {k: v for k, v in a["contents"].items() if k != "packages"} == {k: v for k, v in b["contents"].items() if k != "packages"}'
}

@test "an unsigned local apk, a first member that is not a signature, or a corrupt apk fails cleanly" {
  mkapk repo/percona-valkey-9.9.1-r0.apk percona-valkey 9.9.1-r0 0
  run python3 -I "$S" lock.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"not signed"* && $output != *Traceback* ]]
  python3 -I -c '
import gzip, sys
b = open(sys.argv[1], "rb").read()
open(sys.argv[1], "wb").write(gzip.compress(b"x" * 600, mtime=0) + b)' repo/percona-valkey-9.9.1-r0.apk
  run python3 -I "$S" lock.json out.json
  [ "$status" -ne 0 ]
  [[ $output != *Traceback* ]]
  printf 'garbage' > repo/percona-valkey-9.9.1-r0.apk
  run python3 -I "$S" lock.json out.json
  [ "$status" -ne 0 ]
  [[ $output != *Traceback* ]]
  [ ! -e out.json ]
}

@test "an arch mismatch, a lock entry without its fields, or a non-http url scheme fails cleanly" {
  sed 's/"architecture":"x86_64",\("signature":{"range":"bytes=0-1"\)/"architecture":"aarch64",\1/' lock.json > a.json
  grep -q aarch64 a.json
  run python3 -I "$S" a.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"relock"* ]]
  echo '{"contents":{"packages":[{"name":"percona-valkey","url":"repo/percona-valkey-9.9.1-r0.apk"}]}}' > m.json
  run python3 -I "$S" m.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"percona-valkey"* && $output != *Traceback* ]]
  sed 's|"url":"repo/|"url":"file:///x/repo/|' lock.json > f.json
  run python3 -I "$S" f.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"file:///x/repo/"* && $output != *Traceback* ]]
}

@test "a version change, a missing apk or another package name fails: that needs a relock" {
  lockjson 9.9.0-r0 > lock.json
  run python3 -I "$S" lock.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"relock"* && $output == *"9.9.0-r0"* ]]
  [ ! -e out.json ]
  lockjson 9.9.1-r0 > lock.json
  mkapk repo/percona-valkey-9.9.1-r0.apk percona-valkey-other 9.9.1-r0
  run python3 -I "$S" lock.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"relock"* ]]
  rm repo/percona-valkey-9.9.1-r0.apk
  run python3 -I "$S" lock.json out.json
  [ "$status" -ne 0 ]
  [[ $output == *"relock"* && $output == *"repo/percona-valkey-9.9.1-r0.apk"* ]]
}

@test "a lock without packages, or an entry without a url, is copied as is" {
  echo '{"contents":{"packages":[{"name":"busybox"}]}}' > n.json
  run python3 -I "$S" n.json out.json
  [ "$status" -eq 0 ]
  [ "$(python3 -I -c 'import json; print(json.load(open("out.json")))')" = "{'contents': {'packages': [{'name': 'busybox'}]}}" ]
  echo '{"keep":1}' > k.json
  run python3 -I "$S" k.json out.json
  [ "$status" -eq 0 ]
  [ "$(python3 -I -c 'import json; print(json.load(open("out.json")))')" = "{'keep': 1}" ]
}
