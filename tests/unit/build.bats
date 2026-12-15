#!/usr/bin/env bats
# scripts/build.sh: builds only the packages and images whose inputs changed. make and curl are stubs; the real
# recipes and image templates are used, the apk repo, stamps, lock files and results live in the test dir.

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  T=$BATS_TEST_TMPDIR
  S="$ROOT/scripts/build.sh"
  mkdir -p "$T/bin" "$T/img" "$T/results" "$T/repo/x86_64" "$T/kd"
  cp "$ROOT"/series/9.1/images/*.apko.yaml.tmpl "$T/img/"
  touch "$T/kd/valkey-wolfi-dev.rsa.pub"
  # stub make: logs its target (with RELOCK), "builds" image-<name> by writing a lock with no local packages and a digest
  cat > "$T/bin/make" <<STUB
#!/usr/bin/env bash
shift   # --no-print-directory
echo "\$1 RELOCK=\${RELOCK:-}" >> "$T/calls"
case \$1 in
  image-*) n=\${1#image-}
    echo '{"contents":{"packages":[{"name":"wolfi-baselayout","url":"https://packages.wolfi.dev/os/x.apk"}]}}' > "$T/img/\$n.lock.json"
    echo "sha256:\$(printf 'a%.0s' {1..64})" > "$T/results/\$n.digest" ;;
esac
[[ \$1 != \${STUB_FAIL:-none} ]]
STUB
  cat > "$T/bin/curl" <<STUB
#!/usr/bin/env bash
echo "\${*: -1}" >> "$T/curl.log"
exit "\${STUB_CURL_RC:-0}"
STUB
  chmod +x "$T/bin/make" "$T/bin/curl"
  export MAKE_CMD="$T/bin/make" CURL="$T/bin/curl" STAMP_DIR="$T/stamps" APK_REPO="$T/repo" IMAGES_DIR="$T/img" \
    RESULTS_DIR="$T/results" KEY_DIR="$T/kd" REGISTRY=localhost:5003
  unset VERSION_FILE RELOCK
}

# have_apks: create every main apk the dry run reports as missing
have_apks() {
  run "$S" -n --packages-only
  local p
  while read -r p; do echo apk > "$p"; done < <(grep -oE 'no [^ ]+\.apk' <<< "$output" | cut -d' ' -f2)
}

@test "fresh tree: every package and image is planned, a dry run calls nothing" {
  vf=$ROOT/series/9.1/versions.yaml
  v=$(grep '^valkey_version:' "$vf" | cut -d'"' -f2)
  bv=$(grep '^bundle_version:' "$vf" | cut -d'"' -f2)
  jv=$(grep '^json_version:' "$vf" | cut -d'"' -f2)
  sv=$(grep '^search_version:' "$vf" | cut -d'"' -f2)
  run "$S" -n
  [ "$status" -eq 0 ]
  [ "$(grep -c '^BUILD package' <<< "$output")" -eq 8 ]
  [[ $output == *"BUILD package percona-valkey (no $T/repo/x86_64/percona-valkey-$v-r0.apk)"* ]]
  [[ $output == *"BUILD package percona-valkey-docker-scripts (no $T/repo/x86_64/percona-valkey-docker-scripts-$v-r0.apk)"* ]]
  [[ $output == *"BUILD package percona-valkey-json (no $T/repo/x86_64/percona-valkey-json-$jv-r0.apk)"* ]]
  [[ $output == *"BUILD package percona-valkey-search (no $T/repo/x86_64/percona-valkey-search-$sv-r0.apk)"* ]]
  [[ $output == *"BUILD package percona-valkey-bundle (no $T/repo/x86_64/percona-valkey-bundle-$bv-r0.apk)"* ]]
  [[ $output == *"BUILD image percona-valkey (no lock file (first build))"* ]]
  [[ $output == *"BUILD image percona-valkey-bundle (no lock file (first build))"* ]]
  [[ $output == *"BUILD image percona-valkey-distroless (no lock file (first build))"* ]]
  [ ! -e "$T/calls" ]
}

@test "build runs sources, the packages in order, then the images; a second run skips all" {
  have_apks
  run "$S"
  [ "$status" -eq 0 ]
  run cat "$T/calls"
  [ "${lines[0]}" = "sources RELOCK=" ]
  [ "${lines[1]}" = "git-mirrors RELOCK=" ]
  [ "${lines[2]}" = "pkg-percona-valkey RELOCK=" ]
  [ "${lines[3]}" = "pkg-percona-valkey-docker-scripts RELOCK=" ]
  [ "${lines[4]}" = "pkg-percona-valkey-json RELOCK=" ]
  [ "${lines[8]}" = "pkg-percona-valkey-search RELOCK=" ]
  [ "${lines[9]}" = "pkg-percona-valkey-bundle RELOCK=" ]
  [ "${lines[10]}" = "registry-up RELOCK=" ]
  [ "${lines[11]}" = "image-percona-valkey RELOCK=" ]
  [ "${lines[12]}" = "image-percona-valkey-bundle RELOCK=" ]
  [ "${lines[13]}" = "image-percona-valkey-distroless RELOCK=" ]
  [ -s "$T/stamps/pkg-percona-valkey" ] && [ -s "$T/stamps/image-percona-valkey-distroless" ]
  rm "$T/calls"
  run "$S"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^SKIP' <<< "$output")" -eq 11 ]
  run cat "$T/calls"
  [ "$output" = "registry-up RELOCK=" ]
}

@test "a changed pin rebuilds that package and the packages built on it, nothing else" {
  have_apks
  "$S" > /dev/null 2>&1
  sed 's/^rapidjson_commit: .*/rapidjson_commit: "0000000000000000000000000000000000000000"/' \
    "$ROOT/series/9.1/versions.yaml" > "$T/v.yaml"
  VERSION_FILE=$T/v.yaml run "$S" -n --packages-only
  [[ $output == *"BUILD package percona-valkey-json (inputs changed)"* ]]
  [[ $output == *"BUILD package percona-valkey-bundle (inputs changed)"* ]]
  [[ $output == *"SKIP  package percona-valkey (up to date)"* ]]
  [[ $output == *"SKIP  package percona-valkey-search (up to date)"* ]]
  # a server pin rebuilds every module built against its header
  sed 's/^valkey_commit: .*/valkey_commit: "0000000000000000000000000000000000000000"/' \
    "$ROOT/series/9.1/versions.yaml" > "$T/v2.yaml"
  VERSION_FILE=$T/v2.yaml run "$S" -n --packages-only
  [ "$(grep -c '(inputs changed)' <<< "$output")" -eq 8 ]
}

@test "a failed package build stops the run: earlier stamps kept, its own and later ones unwritten" {
  have_apks
  STUB_FAIL=pkg-percona-valkey-docker-scripts run "$S" --packages-only
  [ "$status" -ne 0 ]
  [ -s "$T/stamps/pkg-percona-valkey" ]
  [ ! -e "$T/stamps/pkg-percona-valkey-docker-scripts" ]
  run grep -q '^pkg-percona-valkey-json ' "$T/calls"
  [ "$status" -ne 0 ]
}

@test "distroless only: the server package, no module or script; the percona-valkey registry repository" {
  have_apks
  run "$S" -n percona-valkey-distroless
  [ "$status" -eq 0 ]
  [[ $output == *"BUILD package percona-valkey "* ]]
  [[ $output != *"package percona-valkey-docker-scripts"* ]]
  [[ $output != *"package percona-valkey-json"* ]]
  [[ $output != *"image percona-valkey-bundle"* ]]
  "$S" percona-valkey-distroless > /dev/null 2>&1
  # the second run checks the digest in the image's repository (the distroless image is a tag of percona-valkey)
  "$S" -n percona-valkey-distroless > /dev/null 2>&1
  grep -q 'localhost:5003/v2/percona-valkey/manifests/sha256:' "$T/curl.log"
}

@test "build order matches PACKAGES in mk/packages.mk" {
  # shellcheck disable=SC2016 # $(PACKAGES) is for make
  want=$(make --no-print-directory -s -f "$ROOT/mk/packages.mk" -f - print <<< 'print: ; @echo $(PACKAGES)')
  got=$(sed -n 's/^ORDER=(\(.*\))$/\1/p' "$S")
  [ "$got" = "$want" ]
}

@test "stale lock: the image is re-locked (RELOCK=1) and the rewrite is reported, even with --images-only" {
  have_apks
  "$S" > /dev/null 2>&1
  echo apk > "$T/repo/x86_64/x.apk"
  cat > "$T/img/percona-valkey-bundle.lock.json" <<EOF
{"contents":{"packages":[{"name":"x","url":"$T/repo/x86_64/x.apk","control":{"range":"bytes=0-1","checksum":"sha1-AAAAAAAAAAAAAAAAAAAAAAAAAAA="}}]}}
EOF
  rm -f "$T/calls"
  run "$S" --images-only percona-valkey-bundle
  [ "$status" -eq 0 ]
  [[ $output == *"BUILD image percona-valkey-bundle (lock file stale (x: $T/repo/x86_64/x.apk differs from the lock): re-locking)"* ]]
  [[ $output == *"was rewritten: review and commit it"* ]]
  grep -qx "image-percona-valkey-bundle RELOCK=1" "$T/calls"
}

@test "a lock made from another image config is re-locked; a lock of the current config is kept" {
  have_apks
  "$S" > /dev/null 2>&1
  "$ROOT/scripts/render.sh" "$T/img/percona-valkey-bundle.apko.yaml.tmpl" "$ROOT/series/9.1/versions.yaml" "$T/cfg.yaml" > /dev/null
  cur=$(python3 -c 'import base64,hashlib,sys; print(base64.b64encode(hashlib.sha256(open(sys.argv[1],"rb").read()).digest()).decode())' "$T/cfg.yaml")
  printf '{"config":{"checksum":"sha256-%s"},"contents":{"packages":[]}}\n' "$cur" > "$T/img/percona-valkey-bundle.lock.json"
  "$S" --images-only percona-valkey-bundle > /dev/null 2>&1
  run "$S" -n --images-only percona-valkey-bundle
  [[ $output == *"SKIP  image percona-valkey-bundle (up to date)"* ]]
  printf '{"config":{"checksum":"sha256-AAAA"},"contents":{"packages":[]}}\n' > "$T/img/percona-valkey-bundle.lock.json"
  rm -f "$T/calls"
  run "$S" --images-only percona-valkey-bundle
  [ "$status" -eq 0 ]
  [[ $output == *"BUILD image percona-valkey-bundle (lock file stale (image config changed since the lock was made): re-locking)"* ]]
  grep -qx "image-percona-valkey-bundle RELOCK=1" "$T/calls"
}

@test "a digest that is not in the registry rebuilds the image; --force rebuilds everything" {
  have_apks
  "$S" > /dev/null 2>&1
  STUB_CURL_RC=22 run "$S" -n --images-only
  [[ $output == *"BUILD image percona-valkey-bundle (digest not in localhost:5003)"* ]]
  run "$S" -n -f
  [ "$(grep -c '(--force)' <<< "$output")" -eq 11 ]
}

@test "bad arguments are rejected" {
  run "$S" nope
  [ "$status" -ne 0 ]
  run "$S" --packages-only --images-only
  [ "$status" -ne 0 ]
  [[ $output == *"exclude each other"* ]]
}
