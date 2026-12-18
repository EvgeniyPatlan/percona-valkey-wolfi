#!/usr/bin/env bats
# series/<series>/vex/*.openvex.json: the statements the CVE gate (grype, trivy) applies.

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
}

# check_vex <file>: OpenVEX structure, and products named the way the scanners match them. Each statement names the
# image twice: pkg:oci/<local repository> for grype (the CVE gate, localhost:5003/percona-valkey) and
# pkg:oci/<Docker Hub repository> for trivy (scan-published.sh, docker.io/perconalab/valkey): both match the last
# path element of the repository they scan, and ignore a product named by registry host
# ("localhost:5003/percona-valkey") without an error, so a wrong name would silently not apply.
check_vex() {
  python3 -I - "$1" << 'EOF'
import json, os, re, sys
path = sys.argv[1]
image = os.path.basename(path).removesuffix(".openvex.json")
repo = "percona-valkey" if image == "percona-valkey-distroless" else image
hub = "valkey-bundle" if image == "percona-valkey-bundle" else "valkey"
want = {f"pkg:oci/{repo}", f"pkg:oci/{hub}"}
d = json.load(open(path))
assert d["@context"] == "https://openvex.dev/ns/v0.2.0", "context"
for k in ("@id", "author", "timestamp", "version"):
    assert d.get(k), f"missing {k}"
ids = set()
for s in d["statements"]:
    cve = s["vulnerability"]["name"]
    assert re.fullmatch(r"CVE-\d{4}-\d{4,}", cve), cve
    assert cve not in ids, f"duplicate {cve}"
    ids.add(cve)
    assert s["status"] in ("not_affected", "affected", "fixed", "under_investigation"), s["status"]
    if s["status"] == "not_affected":
        assert s.get("justification") in (
            "component_not_present", "vulnerable_code_not_present", "vulnerable_code_not_in_execute_path",
            "vulnerable_code_cannot_be_controlled_by_adversary", "inline_mitigations_already_exist"), cve
        assert len(s.get("impact_statement", "")) >= 40, f"{cve}: impact_statement must give the evidence"
    ids_ = sorted(p["@id"] for p in s["products"])
    assert ids_ == sorted(want), f"{cve}: products {ids_} (expected {sorted(want)})"
    subs = [p.get("subcomponents", []) for p in s["products"]]
    assert all(x == subs[0] for x in subs), f"{cve}: the products name different subcomponents"
    for p in s["products"]:
        for c in p.get("subcomponents", []):
            assert re.fullmatch(r"pkg:apk/wolfi/[a-z0-9.+_-]+", c["@id"]), f"{cve}: subcomponent {c['@id']}"
EOF
}

@test "vex: every series' files are valid OpenVEX with products named as grype and trivy match them" {
  n=0
  for f in "$ROOT"/series/*/vex/*.openvex.json; do
    run check_vex "$f"
    [ "$status" -eq 0 ] || { echo "$f: $output"; false; }
    n=$((n + 1))
  done
  [ "$n" -ge 6 ]
}

@test "vex: a product named by registry host, only one of the two names, the wrong Docker Hub name or no evidence is refused" {
  d=$BATS_TEST_TMPDIR
  doc() { # doc <products, comma separated> <impact statement>
    local p ids
    IFS=, read -r -a ids <<< "$1"
    printf -v p '{"@id":"%s"},' "${ids[@]}"
    p=${p%,}
    printf '{"@context":"https://openvex.dev/ns/v0.2.0","@id":"urn:x","author":"a","timestamp":"t","version":1,"statements":[%s]}' \
      "$(printf '{"vulnerability":{"name":"CVE-2026-1234"},"products":[%s],"status":"not_affected","justification":"vulnerable_code_not_in_execute_path","impact_statement":"%s"}' "$p" "$2")"
  }
  ev="no setuid or setgid file in the image, checked with find -perm"
  doc localhost:5003/percona-valkey,pkg:oci/valkey "$ev" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -ne 0 ]
  # only the local name: trivy would not apply it to the published image
  doc pkg:oci/percona-valkey "$ev" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -ne 0 ]
  doc pkg:oci/percona-valkey,pkg:oci/valkey "short" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -ne 0 ]
  doc pkg:oci/percona-valkey,pkg:oci/valkey "$ev" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -eq 0 ]
  cp "$d/percona-valkey.openvex.json" "$d/percona-valkey-distroless.openvex.json"
  run check_vex "$d/percona-valkey-distroless.openvex.json"
  [ "$status" -eq 0 ]
  doc pkg:oci/percona-valkey-bundle,pkg:oci/valkey "$ev" > "$d/percona-valkey-bundle.openvex.json"
  run check_vex "$d/percona-valkey-bundle.openvex.json"
  [ "$status" -ne 0 ]
  doc pkg:oci/percona-valkey-bundle,pkg:oci/valkey-bundle "$ev" > "$d/percona-valkey-bundle.openvex.json"
  run check_vex "$d/percona-valkey-bundle.openvex.json"
  [ "$status" -eq 0 ]
}

@test "vex: the glibc CVEs without a Wolfi fix are not_affected in every image of every series" {
  for f in "$ROOT"/series/*/vex/*.openvex.json; do
    for c in CVE-2026-136270 CVE-2026-146837 CVE-2026-146838; do
      python3 -I -c '
import json, sys
s = [s for s in json.load(open(sys.argv[1]))["statements"] if s["vulnerability"]["name"] == sys.argv[2]]
assert len(s) == 1 and s[0]["status"] == "not_affected", (sys.argv[1], sys.argv[2])
assert all(p["subcomponents"] == [{"@id": "pkg:apk/wolfi/glibc-2.44"}] for p in s[0]["products"]), (sys.argv[1], sys.argv[2])' "$f" "$c"
    done
  done
}
