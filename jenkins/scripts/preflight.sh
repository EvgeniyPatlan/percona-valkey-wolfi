#!/usr/bin/env bash
# preflight.sh <release|incremental|mtr>: checks that take seconds, run before hours of building. Every check is
# printed as OK or FAIL; exit 1 if any failed.
#   all:         the host tools (make - MAKE_CMD -, git, curl, python3); docker can run privileged containers (melange); free disk (MIN_GB, default 300 release, 150
#                otherwise, via scripts/check-disk.sh)
#   release:     keys/valkey-wolfi.rsa.pub and keys/cosign.pub committed; images/<image>.lock.json
#                committed for every image, the image list read with make (skipped with RELOCK=1 or RELOCK=true, the job parameter); no
#                uncommitted change in the build inputs
# Env: SERIES (9.1), VERSION_FILE (series/$SERIES/versions.yaml), RELOCK, MIN_GB, DOCKER.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh

(($# == 1)) || die "usage: preflight.sh <release|incremental|mtr>"
mode=$1
case $mode in
  release) min_gb=${MIN_GB:-300} ;;
  incremental | mtr) min_gb=${MIN_GB:-150} ;;
  *) die "unknown job: $mode" ;;
esac
vf=$VERSION_FILE
fails=0
check() { # <description> <command...>
  local d=$1
  shift
  if "$@" > /dev/null 2>&1; then echo "OK    $d"; else echo "FAIL  $d"; fails=$((fails + 1)); fi
}

check "host tool make" command -v "${MAKE_CMD:-make}"
for t in git curl python3; do check "host tool $t" command -v "$t"; done
check "docker runs privileged containers" tool wolfi_sdk --privileged --entrypoint true --
check "at least $min_gb GB free" env MIN_GB="$min_gb" scripts/check-disk.sh
check "version file $vf readable" test -r "$vf"
if [[ $mode == release ]]; then
  for f in keys/valkey-wolfi.rsa.pub keys/cosign.pub; do
    check "$f committed" git ls-files --error-unmatch "$f"
  done
  if [[ ${RELOCK:-0} != 1 && ${RELOCK:-} != true ]]; then
    # an empty list would pass the loop below without checking anything
    if images=$(images_list 2> /dev/null) && [[ -n $images ]]; then
      for i in $images; do
        check "$SERIES_DIR/images/$i.lock.json committed" git ls-files --error-unmatch "$SERIES_DIR/images/$i.lock.json"
      done
    else
      check "image list (make)" false
    fi
  fi
  clean_inputs() { [[ -z $(git status --porcelain -- "${BUILD_INPUT_PATHS[@]}" "$SERIES_DIR/images") ]]; }
  check "no uncommitted change in ${BUILD_INPUT_PATHS[*]} $SERIES_DIR/images" clean_inputs
fi
((fails == 0)) || die "$fails preflight check(s) failed"
log_info "preflight ($mode): all checks passed"
