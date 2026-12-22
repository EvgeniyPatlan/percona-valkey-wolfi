#!/usr/bin/env bats
# jenkins/scripts/relock-handoff.sh: the relocked lock files go from Jenkins to the GitHub Action through a signed OCI
# artifact in perconalab/valkey, with stubbed oras and cosign (a registry in a directory) and a local git remote.

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  HANDOFF=$ROOT/jenkins/scripts/relock-handoff.sh
  # like a Jenkins agent or a GitHub runner: no git identity or other settings from this machine
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
}

lock_json() { # <out> <name=version...>: a minimal apko lock file
  local out=$1 p sep=''
  shift
  {
    printf '{"version":"v1","contents":{"packages":['
    for p in "$@"; do
      printf '%s{"name":"%s","version":"%s","url":"https://packages.wolfi.dev/os/x86_64/%s-%s.apk"}' \
        "$sep" "${p%%=*}" "${p#*=}" "${p%%=*}" "${p#*=}"
      sep=,
    done
    printf ']}}\n'
  } > "$out"
}

# handoff_stub: a docker stub that runs the oras and cosign calls of the script against $REGISTRY_DIR, translating
# the container paths of its -v mounts. oras push stores the files under $REGISTRY_DIR/<org>/<repo>/<tag>/ and prints
# the digest and its artifact type in .type; manifest fetch prints the OCI manifest of the stored files (layer sizes,
# titles, .type), whose sha256 is the digest; pull copies them back (by tag or digest); repo tags lists the tags.
# SWAP_AFTER_FETCH=<file>: manifest fetch then changes the stored artifact (a tag moved between fetch and pull).
# cosign sign-blob writes "sig <sha256 of the blob> <key file content>"; verify-blob checks it with the public key
# file, whose content equals the private one's in these tests. Every call goes to $DOCKER_LOG; a call containing
# $FAIL_ON fails.
handoff_stub() {
  export DOCKER_LOG=$BATS_TEST_TMPDIR/docker.log DOCKER=$BATS_TEST_TMPDIR/docker REGISTRY_DIR=$BATS_TEST_TMPDIR/registry
  : > "$DOCKER_LOG"
  mkdir -p "$REGISTRY_DIR"
  cat > "$DOCKER" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$DOCKER_LOG"
[[ -n ${FAIL_ON:-} && "$*" == *"$FAIL_ON"* ]] && exit 1
args=("$@") maps=() wd=/ image='' cmd=()
for ((i = 1; i < ${#args[@]}; i++)); do
  a=${args[i]}
  if [[ -z $image ]]; then
    case $a in
      -v) m=${args[i + 1]%:ro}; maps+=("${m#*:}=${m%%:*}"); i=$((i + 1)) ;;
      -w) wd=${args[i + 1]}; i=$((i + 1)) ;;
      -e | --user | --network) i=$((i + 1)) ;;
      --rm) ;;
      *@sha256:*) image=$a ;;
    esac
  else
    cmd+=("$a")
  fi
done
host() { # a container path (absolute or relative to the work dir) on the host
  local p=$1 m
  [[ $p == /* ]] || p=$wd/$p
  for m in "${maps[@]}"; do
    [[ $p == "${m%%=*}" || $p == "${m%%=*}/"* ]] && { echo "${m#*=}${p#"${m%%=*}"}"; return; }
  done
  echo "unmapped path $p" >&2
  exit 3
}
manifest() { # <dir>: the OCI manifest of the stored files
  python3 -I - "$1" <<'PY'
import hashlib, json, os, sys
d = sys.argv[1]
t = open(os.path.join(d, ".type")).read().strip() if os.path.exists(os.path.join(d, ".type")) else ""
blob = lambda f: "sha256:" + hashlib.sha256(open(os.path.join(d, f), "rb").read()).hexdigest()
layers = [{"mediaType": "application/vnd.oci.image.layer.v1.tar", "digest": blob(f),
           "size": os.path.getsize(os.path.join(d, f)), "annotations": {"org.opencontainers.image.title": f}}
          for f in sorted(os.listdir(d)) if not f.startswith(".")]
print(json.dumps({"schemaVersion": 2, "mediaType": "application/vnd.oci.image.manifest.v1+json",
                  "artifactType": t, "layers": layers}))
PY
}
digest() { echo "sha256:$(manifest "$1" | sha256sum | cut -c1-64)"; }
store() { # <ref>: the registry dir of a tag ref, or of the tag a digest ref names
  local ref=${1#*/} d
  if [[ $ref == *@sha256:* ]]; then
    for d in "$REGISTRY_DIR/${ref%%[:@]*}"/*/; do
      [[ $(digest "${d%/}") == "${ref#*@}" ]] && { echo "${d%/}"; return; }
    done
    echo "not found" >&2
    exit 1
  fi
  echo "$REGISTRY_DIR/${ref%%:*}/${ref#*:}"
}
if [[ $image == *oras* ]]; then
  set -- "${cmd[@]}"
  sub=$1
  shift
  [[ $sub == repo ]] && { sub="repo $1"; shift; }
  pos=() out='' atype=''
  [[ $sub == manifest ]] && { sub="manifest $1"; shift; }
  while (($#)); do
    case $1 in
      --artifact-type) atype=$2; shift 2 ;;
      --registry-config | --format) shift 2 ;;
      -o) out=$2; shift 2 ;;
      --*) shift ;;
      *) pos+=("$1"); shift ;;
    esac
  done
  case $sub in
    push)
      d=$(store "${pos[0]}")
      rm -rf "$d" && mkdir -p "$d"
      for f in "${pos[@]:1}"; do cp "$(host "$f")" "$d/$(basename "$f")"; done
      echo "$atype" > "$d/.type"
      digest "$d" > "$d/.digest"
      cat "$d/.digest" ;;
    "manifest fetch")
      d=$(store "${pos[0]}")
      [[ -d $d ]] || { echo "not found" >&2; exit 1; }
      manifest "$d"
      [[ -z ${SWAP_AFTER_FETCH:-} ]] || echo '{"swapped":1}' > "$d/$SWAP_AFTER_FETCH"
      ;;
    pull)
      d=$(store "${pos[0]}")
      [[ -d $d ]] || { echo "not found" >&2; exit 1; }
      (cd "$d" && cp $(ls) "$(host "$out")/") ;;
    "repo tags")
      r=${pos[0]#*/}
      ls "$REGISTRY_DIR/$r" 2> /dev/null || true ;;
    *) echo "stub: oras $sub" >&2; exit 2 ;;
  esac
elif [[ $image == *cosign* ]]; then
  [[ -n ${COSIGN_DOCKER_FAIL:-} ]] && { echo "docker: Error response from daemon: pull access denied" >&2; exit 125; }
  set -- "${cmd[@]}"
  sub=$1
  shift
  key='' bundle='' blob=''
  while (($#)); do
    case $1 in
      --key) key=$(host "$2"); shift 2 ;;
      --bundle) bundle=$(host "$2"); shift 2 ;;
      --signing-config) shift 2 ;;
      --*) shift ;;
      *) blob=$(host "$1"); shift ;;
    esac
  done
  sig="sig $(sha256sum < "$blob" | cut -c1-64) $(cat "$key")"
  case $sub in
    sign-blob) echo "$sig" > "$bundle" ;;
    verify-blob) [[ $(cat "$bundle") == "$sig" ]] || { echo "invalid signature" >&2; exit 1; } ;;
    *) echo "stub: cosign $sub" >&2; exit 2 ;;
  esac
else
  echo "stub: unknown image $image" >&2
  exit 2
fi
S
  chmod +x "$DOCKER"
}

# handoff_setup: the work tree of the AUTO_RELOCK build (RELOCK_REPO_DIR) with committed 9.2 lock files and
# keys/cosign.pub, its origin a local bare repository; the release key in KEY_DIR; Docker Hub credentials.
handoff_setup() {
  handoff_stub
  export RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/work REMOTE=$BATS_TEST_TMPDIR/remote.git
  git init -q --bare -b main "$REMOTE"
  git init -q -b main "$RELOCK_REPO_DIR"
  mkdir -p "$RELOCK_REPO_DIR/series/9.2/images" "$RELOCK_REPO_DIR/keys"
  echo KEYA > "$RELOCK_REPO_DIR/keys/cosign.pub"
  lock_json "$RELOCK_REPO_DIR/series/9.2/images/percona-valkey.lock.json" glibc=2.44-r35 zlib=1.3-r0
  lock_json "$RELOCK_REPO_DIR/series/9.2/images/percona-valkey-bundle.lock.json" glibc=2.44-r35
  git -C "$RELOCK_REPO_DIR" add -A
  git -C "$RELOCK_REPO_DIR" -c user.name=t -c user.email=t@t commit -q -m init
  git -C "$RELOCK_REPO_DIR" remote add origin "$REMOTE"
  git -C "$RELOCK_REPO_DIR" push -q origin main
  BASE=$(git -C "$RELOCK_REPO_DIR" rev-parse HEAD)
  export KEY_DIR=$BATS_TEST_TMPDIR/keys
  mkdir -p "$KEY_DIR"
  echo KEYA > "$KEY_DIR/cosign.key"
  export DOCKER_USER=bot DOCKER_PASS=hub-secret-123 COSIGN_PASSWORD=pw DEST_REGISTRY=reg.test
  export RELOCK_STAMP=20261222T060000Z
  REF=reg.test/perconalab/valkey:relock-9.2-20261222T060000Z-locks
}

relock_glibc() { # the AUTO_RELOCK build re-resolved the lock files: glibc moved in percona-valkey
  lock_json "$RELOCK_REPO_DIR/series/9.2/images/percona-valkey.lock.json" glibc=2.44-r37 zlib=1.3-r0
}

# clone_at <dir> <commit>: a fresh clone of the remote, checked out at <commit> (the release build, the Action)
clone_at() {
  git clone -q "$REMOTE" "$1"
  git -C "$1" checkout -q --detach "$2"
}

stored() { echo "$REGISTRY_DIR/perconalab/valkey/relock-9.2-20261222T060000Z-locks"; }

# --- create -------------------------------------------------------------------------------------------------------

@test "relock-handoff create: unchanged lock files, or a checksum-only change, push nothing" {
  handoff_setup
  run "$HANDOFF" create 9.2
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = unchanged ]
  sed -i 's#zlib-1.3-r0.apk"#zlib-1.3-r0.apk","checksum":"Q1x"#' "$RELOCK_REPO_DIR/series/9.2/images/percona-valkey.lock.json"
  run "$HANDOFF" create 9.2
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = unchanged ]
  run grep -q ' push ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

@test "relock-handoff create: pushes the changed lock files and a signed manifest to perconalab/valkey, by digest" {
  handoff_setup
  relock_glibc
  echo scratch > "$RELOCK_REPO_DIR/series/9.2/images/notes.txt"
  run "$HANDOFF" create 9.2
  [ "$status" -eq 0 ]
  d=$(stored)
  [ "${lines[-1]}" = "$REF@$(cat "$d/.digest")" ]
  # only the manifest, its signature and the lock file that changed
  [ "$(ls "$d")" = "$(printf '%s\n' percona-valkey.lock.json relock.bundle relock.json)" ]
  cmp "$d/percona-valkey.lock.json" "$RELOCK_REPO_DIR/series/9.2/images/percona-valkey.lock.json"
  python3 -I - "$d/relock.json" "$BASE" <<'PY'
import hashlib, json, re, sys
m = json.load(open(sys.argv[1]))
assert m["schema"] == 1 and m["series"] == "9.2" and m["stamp"] == "20261222T060000Z", m
assert m["base"] == sys.argv[2] and re.fullmatch(r"[0-9a-f]{40}", m["commit"]) and m["commit"] != m["base"], m
assert m["message"].startswith("chore(locks): relock 9.2\n"), m
assert "percona-valkey: glibc 2.44-r35 -> 2.44-r37" in m["message"], m
d = sys.argv[1].rsplit("/", 1)[0]
assert m["files"] == {"series/9.2/images/percona-valkey.lock.json":
                      hashlib.sha256(open(d + "/percona-valkey.lock.json", "rb").read()).hexdigest()}, m
PY
  # signed with the release key; the Docker Hub password only in a login file, never on a command line
  [ "$(cat "$d/relock.bundle")" = "sig $(sha256sum < "$d/relock.json" | cut -c1-64) KEYA" ]
  grep -q -- '--artifact-type application/vnd.percona.valkey-wolfi.relock.v1+json' "$DOCKER_LOG"
  run grep -q hub-secret-123 "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  # the work tree and the remote are left alone: the commit exists only as an object
  [ "$(git -C "$RELOCK_REPO_DIR" rev-parse HEAD)" = "$BASE" ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)')" = refs/heads/main ]
}

@test "relock-handoff create: needs the Docker Hub login, the release key, a known series and a sane stamp" {
  handoff_setup
  relock_glibc
  DOCKER_PASS='' run "$HANDOFF" create 9.2
  [ "$status" -ne 0 ]
  KEY_DIR=$BATS_TEST_TMPDIR/nokeys run "$HANDOFF" create 9.2
  [ "$status" -ne 0 ]
  [[ $output == *"cosign.key"* ]]
  run "$HANDOFF" create 7.0
  [ "$status" -ne 0 ]
  RELOCK_STAMP='2026; rm -rf /' run "$HANDOFF" create 9.2
  [ "$status" -ne 0 ]
  FAIL_ON=sign-blob run "$HANDOFF" create 9.2
  [ "$status" -ne 0 ]
  run grep -q ' push ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

@test "relock-handoff create: refuses a base that is not on origin's main (a relock of another branch)" {
  handoff_setup
  echo x > "$RELOCK_REPO_DIR/other.txt"
  git -C "$RELOCK_REPO_DIR" add other.txt
  git -C "$RELOCK_REPO_DIR" -c user.name=t -c user.email=t@t commit -q -m other
  relock_glibc
  run "$HANDOFF" create 9.2
  [ "$status" -ne 0 ]
  [[ $output == *"not on main"* ]]
  run grep -q ' push ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

# --- apply --------------------------------------------------------------------------------------------------------

# created: an artifact from the AUTO_RELOCK build; sets ART (ref@digest) and COMMIT (the commit it records)
created() {
  handoff_setup
  relock_glibc
  run "$HANDOFF" create 9.2
  [ "$status" -eq 0 ]
  ART=${lines[-1]}
  COMMIT=$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["commit"])' "$(stored)/relock.json")
  unset DOCKER_USER DOCKER_PASS COSIGN_PASSWORD KEY_DIR
}

@test "relock-handoff apply: the release build gets the very commit the artifact records, anonymously" {
  created
  clone_at "$BATS_TEST_TMPDIR/build" "$BASE"
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/build run "$HANDOFF" apply "$ART"
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "$COMMIT" ]
  [ "$(git -C "$BATS_TEST_TMPDIR/build" rev-parse HEAD)" = "$COMMIT" ]
  [ -z "$(git -C "$BATS_TEST_TMPDIR/build" status --porcelain)" ]
  cmp "$BATS_TEST_TMPDIR/build/series/9.2/images/percona-valkey.lock.json" "$RELOCK_REPO_DIR/series/9.2/images/percona-valkey.lock.json"
  [ "$(git -C "$BATS_TEST_TMPDIR/build" log -1 --format=%an "$COMMIT")" = valkey-wolfi-ci ]
  [ "$(git -C "$BATS_TEST_TMPDIR/build" diff --name-only "$BASE" "$COMMIT")" = series/9.2/images/percona-valkey.lock.json ]
}

@test "relock-handoff apply: the build's checkout must be the artifact's base" {
  created
  clone_at "$BATS_TEST_TMPDIR/build" "$BASE"
  echo x > "$BATS_TEST_TMPDIR/build/other.txt"
  git -C "$BATS_TEST_TMPDIR/build" add other.txt
  git -C "$BATS_TEST_TMPDIR/build" -c user.name=t -c user.email=t@t commit -q -m other
  head=$(git -C "$BATS_TEST_TMPDIR/build" rev-parse HEAD)
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/build run "$HANDOFF" apply "$ART"
  [ "$status" -ne 0 ]
  [[ $output == *"not the artifact's base"* ]]
  [ "$(git -C "$BATS_TEST_TMPDIR/build" rev-parse HEAD)" = "$head" ]
}

@test "relock-handoff apply: an artifact of another type, an odd file name or an oversized file is not even pulled" {
  created
  d=$(stored)
  cp -r "$d" "$BATS_TEST_TMPDIR/orig"
  for bad in type name size; do
    rm -rf "$d" && cp -r "$BATS_TEST_TMPDIR/orig" "$d"
    case $bad in
      type) echo application/vnd.oci.image.config.v1+json > "$d/.type" ;;
      name) echo '{}' > "$d/EVIL json" ;;
      size) head -c 6000000 /dev/zero > "$d/percona-valkey-bundle.lock.json" ;;
    esac
    : > "$DOCKER_LOG"
    rm -rf "$BATS_TEST_TMPDIR/build"
    clone_at "$BATS_TEST_TMPDIR/build" "$BASE"
    RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/build run "$HANDOFF" apply "$REF"
    [ "$status" -ne 0 ] || { echo "accepted: $bad"; return 1; }
    if grep -q ' pull ' "$DOCKER_LOG"; then echo "pulled: $bad"; return 1; fi
  done
}

@test "relock-handoff apply: a tampered manifest or lock file, another key, or an extra file is refused" {
  created
  d=$(stored)
  try() { # <what>: apply in a fresh clone must fail
    rm -rf "$BATS_TEST_TMPDIR/build"
    clone_at "$BATS_TEST_TMPDIR/build" "$BASE"
    RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/build run "$HANDOFF" apply "$REF"
    [ "$status" -ne 0 ] || { echo "accepted: $1"; return 1; }
    [ "$(git -C "$BATS_TEST_TMPDIR/build" rev-parse HEAD)" = "$BASE" ]
  }
  cp -r "$d" "$BATS_TEST_TMPDIR/orig"
  restore() { rm -rf "$d" && cp -r "$BATS_TEST_TMPDIR/orig" "$d"; }
  sed -i 's/2.44-r37/2.44-r36/' "$d/relock.json"
  try "a changed manifest"
  restore
  sed -i 's/2.44-r37/2.44-r36/' "$d/percona-valkey.lock.json"
  try "a changed lock file"
  restore
  echo '{}' > "$d/percona-valkey-bundle.lock.json"
  try "an extra file"
  restore
  sed -i 's/KEYA$/KEYB/' "$d/relock.bundle"
  try "a signature by another key"
  restore
  rm "$d/relock.bundle"
  try "no signature"
}

@test "relock-handoff apply: a signed manifest naming other paths, another series or an unknown base is refused" {
  created
  d=$(stored)
  resign() { # <python edit of m>: rewrite the manifest and sign it with the release key, like a bad Jenkins build
    python3 -I - "$d/relock.json" "$1" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
exec(sys.argv[2])
json.dump(m, open(sys.argv[1], "w"))
PY
    echo "sig $(sha256sum < "$d/relock.json" | cut -c1-64) KEYA" > "$d/relock.bundle"
  }
  cp -r "$d" "$BATS_TEST_TMPDIR/orig"
  for edit in \
    'm["files"] = {"series/9.2/images/../../../.git/hooks/post-checkout.lock.json": list(m["files"].values())[0]}' \
    'm["files"] = {"Makefile": list(m["files"].values())[0]}' \
    'm["files"] = {"series/9.1/images/percona-valkey.lock.json": list(m["files"].values())[0]}' \
    'm["files"] = {"series/9.2/images/percona-nothing.lock.json": list(m["files"].values())[0]}' \
    'm["series"] = "9.1"' \
    'm["stamp"] = "20261223T060000Z"' \
    'm["base"] = "f" * 40' \
    'm["commit"] = "e" * 40' \
    'm["schema"] = 2' \
    'del m["purpose"]' \
    'm["message"] += "```\\nrm -rf /\\n"' \
    'm["message"] += "\\x1b[31m"'; do
    rm -rf "$d" && cp -r "$BATS_TEST_TMPDIR/orig" "$d"
    resign "$edit"
    rm -rf "$BATS_TEST_TMPDIR/build"
    clone_at "$BATS_TEST_TMPDIR/build" "$BASE"
    RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/build run "$HANDOFF" apply "$REF"
    [ "$status" -ne 0 ] || { echo "accepted: $edit"; return 1; }
    [ "$(git -C "$BATS_TEST_TMPDIR/build" rev-parse HEAD)" = "$BASE" ]
  done
}

@test "relock-handoff apply: only a relock tag of perconalab/valkey" {
  created
  clone_at "$BATS_TEST_TMPDIR/build" "$BASE"
  for ref in reg.test/percona/valkey:relock-9.2-20261222T060000Z-locks \
    reg.test/perconalab/valkey-bundle:relock-9.2-20261222T060000Z-locks \
    reg.test/perconalab/valkey:9.2-wolfi \
    reg.test/perconalab/valkey:relock-9.2-20261222T060000Z-locks@sha256:abc \
    '--output=/etc reg.test/perconalab/valkey:relock-9.2-20261222T060000Z-locks'; do
    RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/build run "$HANDOFF" apply "$ref"
    [ "$status" -ne 0 ] || { echo "accepted: $ref"; return 1; }
  done
  run grep -q ' pull ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
}

# --- pr (the GitHub Action) ---------------------------------------------------------------------------------------

# gh_stub: records `gh` calls in $GH_LOG; `pr list` prints $GH_PRS (JSON, default []); `pr create` prints a PR URL, or
# fails when GH_FAIL is set
gh_stub() {
  export GH=$BATS_TEST_TMPDIR/gh GH_LOG=$BATS_TEST_TMPDIR/gh.log GITHUB_REPOSITORY=acme/percona-valkey-wolfi
  : > "$GH_LOG"
  cat > "$GH" <<'S'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do [[ ${args[i]} == --body-file ]] && cat "${args[i + 1]}" >> "$GH_LOG"; done
[[ "$1 $2" == "pr list" ]] && { echo "${GH_PRS:-[]}"; exit 0; }
[[ -n ${GH_FAIL:-} ]] && exit 1
echo https://github.com/acme/percona-valkey-wolfi/pull/12
S
  chmod +x "$GH"
}

@test "relock-handoff pr: a new artifact becomes a branch, a tag and a PR of the very commit it records" {
  created
  gh_stub
  # tags that are not relock artifacts are ignored
  mkdir -p "$REGISTRY_DIR/perconalab/valkey/9.2-wolfi" "$REGISTRY_DIR/perconalab/valkey/relock-9.2-x-locks"
  clone_at "$BATS_TEST_TMPDIR/action" main
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -eq 0 ]
  [ "$(git -C "$REMOTE" rev-parse refs/heads/auto/relock-9.2-20261222T060000Z)" = "$COMMIT" ]
  [ "$(git -C "$REMOTE" rev-parse refs/tags/relock-9.2-20261222T060000Z)" = "$COMMIT" ]
  grep -q -- 'pr create --repo acme/percona-valkey-wolfi --base main --head auto/relock-9.2-20261222T060000Z' "$GH_LOG"
  grep -q 'glibc 2.44-r35 -> 2.44-r37' "$GH_LOG"
  grep -q 'relock-9.2-20261222T060000Z-locks' "$GH_LOG"
  [ "$(grep -c 'pr create' "$GH_LOG")" -eq 1 ]
  # handled once: the tag on origin marks it, the next run opens nothing
  : > "$GH_LOG"
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -eq 0 ]
  [ ! -s "$GH_LOG" ]
}

@test "relock-handoff pr: the tag that marks an artifact done goes last; a PR made by an earlier run is completed" {
  created
  gh_stub
  clone_at "$BATS_TEST_TMPDIR/action" main
  # an earlier run pushed the branch and opened the PR, then stopped before the tag
  git -C "$RELOCK_REPO_DIR" push -q origin "$COMMIT:refs/heads/auto/relock-9.2-20261222T060000Z"
  GH_PRS="[{\"isCrossRepository\":false,\"headRefOid\":\"$COMMIT\"}]" RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -eq 0 ]
  [ "$(git -C "$REMOTE" rev-parse refs/tags/relock-9.2-20261222T060000Z)" = "$COMMIT" ]
  run grep -q 'pr create' "$GH_LOG"
  [ "$status" -ne 0 ]
}

@test "relock-handoff pr: a fork's PR with the branch name does not count; this repository's PR of another commit fails" {
  created
  gh_stub
  clone_at "$BATS_TEST_TMPDIR/action" main
  GH_PRS='[{"isCrossRepository":true,"headRefOid":"1111111111111111111111111111111111111111"}]' \
    RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -eq 0 ]
  grep -q 'pr create' "$GH_LOG"
  [ "$(git -C "$REMOTE" rev-parse refs/heads/auto/relock-9.2-20261222T060000Z)" = "$COMMIT" ]
  # this repository's branch PR, but of another commit: not done, not rejected
  git -C "$REMOTE" tag -d relock-9.2-20261222T060000Z > /dev/null
  : > "$GH_LOG"
  GH_PRS='[{"isCrossRepository":false,"headRefOid":"2222222222222222222222222222222222222222"}]' \
    RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  run git -C "$REMOTE" rev-parse -q --verify refs/tags/relock-9.2-20261222T060000Z
  [ "$status" -ne 0 ]
  run git -C "$REMOTE" rev-parse -q --verify refs/tags/relock-9.2-20261222T060000Z-rejected
  [ "$status" -ne 0 ]
}

@test "relock-handoff pr: a tool that cannot run is retried, not a rejection; a tag moved after the manifest check is not used" {
  created
  gh_stub
  clone_at "$BATS_TEST_TMPDIR/action" main
  COSIGN_DOCKER_FAIL=1 RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)')" = refs/heads/main ]
  # the pull is by the digest of the manifest that was checked: the moved tag's files never arrive
  SWAP_AFTER_FETCH=extra.json RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)')" = refs/heads/main ]
  grep -q " pull .*@sha256:" "$DOCKER_LOG"
}

@test "relock-handoff pr: at most RELOCK_MAX_PER_RUN artifacts a run" {
  created
  gh_stub
  cp -r "$(stored)" "$REGISTRY_DIR/perconalab/valkey/relock-9.2-20261221T060000Z-locks"
  clone_at "$BATS_TEST_TMPDIR/action" main
  RELOCK_MAX_PER_RUN=1 RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [[ $output == *"1 more"* ]]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)' refs/tags | wc -l)" -eq 1 ]
}

@test "relock-handoff pr: no PR takes the branch back and is retried; a base not on main is rejected" {
  created
  gh_stub
  clone_at "$BATS_TEST_TMPDIR/action" main
  GH_FAIL=1 RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)')" = refs/heads/main ]
  : > "$GH_LOG"
  # main rewritten without the base: the artifact is not built on main
  other=$(git -C "$RELOCK_REPO_DIR" -c user.name=t -c user.email=t@t commit-tree -m other "$BASE^{tree}")
  git -C "$RELOCK_REPO_DIR" push -q -f origin "$other:refs/heads/main"
  rm -rf "$BATS_TEST_TMPDIR/action"
  clone_at "$BATS_TEST_TMPDIR/action" main
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  [[ $output == *"not on main"* ]]
  # rejected for good, on the new main; no branch, no PR
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)')" = "$(printf '%s\n' refs/heads/main refs/tags/relock-9.2-20261222T060000Z-rejected)" ]
  [ "$(git -C "$REMOTE" rev-parse refs/tags/relock-9.2-20261222T060000Z-rejected)" = "$other" ]
  run grep -q 'pr create' "$GH_LOG"
  [ "$status" -ne 0 ]
}

@test "relock-handoff pr: a bad artifact fails the run but does not hold back the good ones" {
  created
  gh_stub
  # an older artifact whose lock file was changed after signing, listed before the good one
  cp -r "$(stored)" "$REGISTRY_DIR/perconalab/valkey/relock-9.2-20261221T060000Z-locks"
  sed -i 's/2.44-r37/2.44-r36/' "$REGISTRY_DIR/perconalab/valkey/relock-9.2-20261221T060000Z-locks/percona-valkey.lock.json"
  clone_at "$BATS_TEST_TMPDIR/action" main
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  [[ $output == *"relock-9.2-20261221T060000Z-locks"* ]]
  [ "$(git -C "$REMOTE" rev-parse refs/heads/auto/relock-9.2-20261222T060000Z)" = "$COMMIT" ]
  run git -C "$REMOTE" rev-parse --verify -q refs/heads/auto/relock-9.2-20261221T060000Z
  [ "$status" -ne 0 ]
  [ "$(grep -c 'pr create' "$GH_LOG")" -eq 1 ]
  # rejected for good: a tag marks it, the next run skips it and passes
  [ -n "$(git -C "$REMOTE" rev-parse -q --verify refs/tags/relock-9.2-20261221T060000Z-rejected)" ]
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -eq 0 ]
}

@test "relock-handoff pr: an artifact that cannot be pulled now is retried, not rejected" {
  created
  gh_stub
  clone_at "$BATS_TEST_TMPDIR/action" main
  FAIL_ON=' pull ' RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -ne 0 ]
  [ "$(git -C "$REMOTE" for-each-ref --format='%(refname)')" = refs/heads/main ]
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  [ "$status" -eq 0 ]
  [ "$(git -C "$REMOTE" rev-parse refs/tags/relock-9.2-20261222T060000Z)" = "$COMMIT" ]
}

# --- pending (the CVE watch) --------------------------------------------------------------------------------------

@test "relock-handoff pending: an artifact the GitHub Action has not turned into a PR yet holds back the next relock" {
  created
  gh_stub
  clone_at "$BATS_TEST_TMPDIR/watch" main
  mkdir -p "$REGISTRY_DIR/perconalab/valkey/relock-9.1-20261222T060000Z-locks" "$REGISTRY_DIR/perconalab/valkey/9.2-wolfi"
  : > "$DOCKER_LOG"
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/watch run "$HANDOFF" pending 9.2
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "pending relock-9.2-20261222T060000Z-locks" ]
  # anonymous: no login, nothing pushed
  run grep -q -- ' push ' "$DOCKER_LOG"
  [ "$status" -ne 0 ]
  # handled by the Action (its git tag on origin): none
  clone_at "$BATS_TEST_TMPDIR/action" main
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/action run "$HANDOFF" pr
  # the empty 9.1 artifact is rejected (the run fails once, naming it); the 9.2 one gets its PR
  [ "$status" -ne 0 ]
  [[ ${lines[-1]} == *"rejected: relock-9.1-20261222T060000Z-locks"* ]]
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/watch run "$HANDOFF" pending 9.2
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = none ]
  RELOCK_REPO_DIR=$BATS_TEST_TMPDIR/watch run "$HANDOFF" pending 9.1
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = none ]
}

@test "relock-handoff pending: no artifact is none; a registry error or an unknown series fails" {
  handoff_setup
  unset DOCKER_USER DOCKER_PASS
  RELOCK_REPO_DIR=$RELOCK_REPO_DIR run "$HANDOFF" pending 9.2
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = none ]
  FAIL_ON='repo tags' run "$HANDOFF" pending 9.2
  [ "$status" -ne 0 ]
  [[ ${lines[-1]} != none ]]
  run "$HANDOFF" pending 7.0
  [ "$status" -ne 0 ]
}
