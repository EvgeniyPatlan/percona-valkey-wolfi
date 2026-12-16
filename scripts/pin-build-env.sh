#!/usr/bin/env bash
# pin-build-env.sh <reference apk> <rendered recipe> <out>
# Writes <out> (may be the recipe itself): the recipe with its top-level environment.contents.packages replaced by the
# build packages the reference apk recorded (its .melange.yaml: every resolved package as name=version).
# Why: every apk records its resolved build environment, so a reproducibility build that resolves the recipe's
# unpinned package list again picks up whatever Wolfi published since the reference build (a new openssl revision,
# say) and differs from it even when every built file is identical. Built from the pinned list it resolves to the
# same packages and records the same config; any other difference is still a real one.
# Wolfi keeps superseded revisions in its index, so the pins resolve; one that is ever withdrawn fails the build
# (unsatisfiable constraint) instead of producing a silent difference.
# Only the top-level build environment is pinned: `test:` and pipeline environments are not recorded.
# The recipes are rendered by render.sh in the fixed two-space layout this parser expects; anything else fails.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib/common.sh
. "$here/lib/common.sh"

(($# == 3)) || die "usage: pin-build-env.sh <reference apk> <rendered recipe> <out>"
apk=$1 recipe=$2 out=$3
[[ -f $apk ]] || die "reference apk not found: $apk"
[[ -f $recipe ]] || die "recipe not found: $recipe"

# build_packages: the "      - <item>" lines of the top-level environment.contents.packages list, comments skipped.
build_packages() {
  awk '
    /^[^[:space:]#]/ { env = ($0 ~ /^environment:[[:space:]]*$/); cont = 0; pk = 0; next }
    env && /^  [^[:space:]#]/ { cont = ($0 ~ /^  contents:[[:space:]]*$/); pk = 0; next }
    cont && /^    [^[:space:]#]/ { pk = ($0 ~ /^    packages:[[:space:]]*$/); next }
    pk && /^      - / { print }
  '
}

# an apk is concatenated gzip streams (signature, control, data); --ignore-zeros reads past each segment's end blocks
recorded=$(tar --ignore-zeros -xzOf "$apk" .melange.yaml 2>/dev/null) || die "no recorded config (.melange.yaml) in $apk"
pinned=$(printf '%s\n' "$recorded" | build_packages)
[[ -n $pinned ]] || die "no build packages in the recorded config (.melange.yaml) of $apk"
current=$(build_packages < "$recipe")
[[ -n $current ]] || die "no top-level environment.contents.packages in $recipe"

tmp=$(mktemp "$out.XXXXXX")
trap 'rm -f "$tmp"' EXIT
chmod 644 "$tmp" # as render.sh writes it (mktemp creates 0600)
# Same state machine as build_packages; the first item of the list is replaced by the pinned list, the others dropped.
PINNED=$pinned awk '
  /^[^[:space:]#]/ { env = ($0 ~ /^environment:[[:space:]]*$/); cont = 0; pk = 0 }
  env && /^  [^[:space:]#]/ { cont = ($0 ~ /^  contents:[[:space:]]*$/); pk = 0 }
  cont && /^    [^[:space:]#]/ { pk = ($0 ~ /^    packages:[[:space:]]*$/); print; next }
  pk && /^      [-#]/ { if (!done) { print ENVIRON["PINNED"]; done = 1 } next }
  { print }
' "$recipe" > "$tmp"
mv "$tmp" "$out"
trap - EXIT
log_info "pinned $(printf '%s\n' "$pinned" | wc -l) build packages of $(basename "$recipe") to $(basename "$apk")"
