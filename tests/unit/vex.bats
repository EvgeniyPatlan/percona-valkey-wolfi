#!/usr/bin/env bats
# series/<series>/vex/*.openvex.json: the statements the CVE gate (grype, trivy) applies.

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
}

# check_vex <file>: OpenVEX structure, and products named the way grype matches them. grype ignores a product named
# by registry host ("localhost:5003/percona-valkey") without an error, so a wrong name would silently not apply.
check_vex() {
  python3 -I - "$1" << 'EOF'
import json, os, re, sys
path = sys.argv[1]
image = os.path.basename(path).removesuffix(".openvex.json")
repo = "percona-valkey" if image == "percona-valkey-distroless" else image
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
    for p in s["products"]:
        assert p["@id"] == f"pkg:oci/{repo}", f"{cve}: product {p['@id']} (expected pkg:oci/{repo})"
        for c in p.get("subcomponents", []):
            assert re.fullmatch(r"pkg:apk/wolfi/[a-z0-9.+_-]+", c["@id"]), f"{cve}: subcomponent {c['@id']}"
EOF
}

@test "vex: every series' files are valid OpenVEX with products named as grype matches them" {
  n=0
  for f in "$ROOT"/series/*/vex/*.openvex.json; do
    run check_vex "$f"
    [ "$status" -eq 0 ] || { echo "$f: $output"; false; }
    n=$((n + 1))
  done
  [ "$n" -ge 6 ]
}

@test "vex: a product named by registry host, or a not_affected without evidence, is refused" {
  d=$BATS_TEST_TMPDIR
  doc() { # doc <product> <impact statement>
    printf '{"@context":"https://openvex.dev/ns/v0.2.0","@id":"urn:x","author":"a","timestamp":"t","version":1,"statements":[%s]}' \
      "$(printf '{"vulnerability":{"name":"CVE-2026-1234"},"products":[{"@id":"%s"}],"status":"not_affected","justification":"vulnerable_code_not_in_execute_path","impact_statement":"%s"}' "$1" "$2")"
  }
  doc localhost:5003/percona-valkey "no setuid or setgid file in the image, checked with find -perm" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -ne 0 ]
  doc pkg:oci/percona-valkey "short" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -ne 0 ]
  doc pkg:oci/percona-valkey "no setuid or setgid file in the image, checked with find -perm" > "$d/percona-valkey.openvex.json"
  run check_vex "$d/percona-valkey.openvex.json"
  [ "$status" -eq 0 ]
  cp "$d/percona-valkey.openvex.json" "$d/percona-valkey-distroless.openvex.json"
  run check_vex "$d/percona-valkey-distroless.openvex.json"
  [ "$status" -eq 0 ]
}

@test "vex: the glibc CVEs without a Wolfi fix are not_affected in every image of every series" {
  for f in "$ROOT"/series/*/vex/*.openvex.json; do
    for c in CVE-2026-136270 CVE-2026-146837 CVE-2026-146838; do
      python3 -I -c '
import json, sys
s = [s for s in json.load(open(sys.argv[1]))["statements"] if s["vulnerability"]["name"] == sys.argv[2]]
assert len(s) == 1 and s[0]["status"] == "not_affected", (sys.argv[1], sys.argv[2])
assert s[0]["products"][0]["subcomponents"] == [{"@id": "pkg:apk/wolfi/glibc-2.44"}], (sys.argv[1], sys.argv[2])' "$f" "$c"
    done
  done
}
