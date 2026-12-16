#!/usr/bin/env bats

setup() {
  ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
  TMP=$BATS_TEST_TMPDIR
  cat > "$TMP/recipe.yaml" <<'Y'
package:
  name: foo
  version: 1.0
environment:
  contents:
    repositories:
      - https://packages.wolfi.dev/os
    packages:
      # build tools
      - wolfi-base
      - busybox
      - git
pipeline:
  - runs: echo hi
test:
  environment:
    contents:
      packages:
        - bash
  pipeline:
    - runs: true
Y
  # the recorded config melange writes into every apk: the resolved build environment, pinned
  mkdir -p "$TMP/rec"
  cat > "$TMP/rec/.melange.yaml" <<'Y'
package:
  name: foo
  version: 1.0
environment:
  contents:
    build_repositories:
      - out/9.1/repo
    repositories:
      - https://packages.wolfi.dev/os
    packages:
      - busybox=1.38.0-r4
      - git=2.56.1-r4
      - openssl-4.0-libcrypto=4.0.4-r4
      - wolfi-base=1-r8
  accounts:
    run-as: ""
pipeline:
  - runs: echo hi
Y
  mkapk "$TMP/rec" "$TMP/foo-1.0-r0.apk"
}

# mkapk <dir> <apk>: an apk-like file - a signature gzip stream followed by the content gzip stream (.PKGINFO and
# .melange.yaml from <dir>), as apk-tools writes them.
mkapk() {
  mkdir -p "$TMP/sig"
  touch "$TMP/sig/.SIGN.RSA256.k.rsa.pub" "$1/.PKGINFO"
  tar -czf "$TMP/sig.tgz" -C "$TMP/sig" .SIGN.RSA256.k.rsa.pub
  local files=(.PKGINFO)
  [[ -e $1/.melange.yaml ]] && files+=(.melange.yaml)
  tar -czf "$TMP/content.tgz" -C "$1" "${files[@]}"
  cat "$TMP/sig.tgz" "$TMP/content.tgz" > "$2"
}

@test "top-level build packages become the recorded, pinned list; everything else is unchanged" {
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/foo-1.0-r0.apk" "$TMP/recipe.yaml" "$TMP/out.yaml"
  [ "$status" -eq 0 ]
  cat > "$TMP/want.yaml" <<'Y'
package:
  name: foo
  version: 1.0
environment:
  contents:
    repositories:
      - https://packages.wolfi.dev/os
    packages:
      - busybox=1.38.0-r4
      - git=2.56.1-r4
      - openssl-4.0-libcrypto=4.0.4-r4
      - wolfi-base=1-r8
pipeline:
  - runs: echo hi
test:
  environment:
    contents:
      packages:
        - bash
  pipeline:
    - runs: true
Y
  diff -u "$TMP/want.yaml" "$TMP/out.yaml"
}

@test "packages as the last block of the environment is replaced too" {
  printf 'environment:\n  contents:\n    packages:\n      - a\n' > "$TMP/r2.yaml"
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/foo-1.0-r0.apk" "$TMP/r2.yaml" "$TMP/out.yaml"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^      - ' "$TMP/out.yaml")" -eq 4 ]
  run grep -qx '      - a' "$TMP/out.yaml"; [ "$status" -ne 0 ]
}

@test "missing reference apk fails and writes nothing" {
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/nope.apk" "$TMP/recipe.yaml" "$TMP/out.yaml"
  [ "$status" -ne 0 ]
  [[ $output == *"nope.apk"* ]]
  [ ! -e "$TMP/out.yaml" ]
}

@test "reference apk without a recorded config fails and writes nothing" {
  mkdir -p "$TMP/empty"
  mkapk "$TMP/empty" "$TMP/bare.apk"
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/bare.apk" "$TMP/recipe.yaml" "$TMP/out.yaml"
  [ "$status" -ne 0 ]
  [[ $output == *".melange.yaml"* ]]
  [ ! -e "$TMP/out.yaml" ]
}

@test "recorded config without build packages fails" {
  printf 'package:\n  name: foo\nenvironment:\n  contents:\n    repositories:\n      - r\n' > "$TMP/rec/.melange.yaml"
  mkapk "$TMP/rec" "$TMP/nopk.apk"
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/nopk.apk" "$TMP/recipe.yaml" "$TMP/out.yaml"
  [ "$status" -ne 0 ]
  [[ $output == *"no build packages"* ]]
  [ ! -e "$TMP/out.yaml" ]
}

@test "recipe without a top-level environment.contents.packages fails" {
  printf 'package:\n  name: foo\ntest:\n  environment:\n    contents:\n      packages:\n        - a\n' > "$TMP/r3.yaml"
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/foo-1.0-r0.apk" "$TMP/r3.yaml" "$TMP/out.yaml"
  [ "$status" -ne 0 ]
  [[ $output == *"environment.contents.packages"* ]]
  [ ! -e "$TMP/out.yaml" ]
}

@test "wrong argument count fails with usage" {
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/foo-1.0-r0.apk"
  [ "$status" -ne 0 ]
  [[ $output == *usage* ]]
}

@test "out may be the recipe itself (pinned in place)" {
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/foo-1.0-r0.apk" "$TMP/recipe.yaml" "$TMP/recipe.yaml"
  [ "$status" -eq 0 ]
  grep -qx '      - git=2.56.1-r4' "$TMP/recipe.yaml"
  grep -qx '        - bash' "$TMP/recipe.yaml"
  for f in "$TMP"/recipe.yaml.*; do [ ! -e "$f" ]; done # no temp file left behind
}

@test "the written recipe is world-readable like a rendered one" {
  run "$ROOT/scripts/pin-build-env.sh" "$TMP/foo-1.0-r0.apk" "$TMP/recipe.yaml" "$TMP/out.yaml"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$TMP/out.yaml")" = 644 ]
}
