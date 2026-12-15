#!/usr/bin/env bash
# changed.sh images            < plan: the images a `scripts/build.sh -n` plan rebuilds ("BUILD image <name> (...)")
# changed.sh tests <image...>:        the make targets that test those images, once each, in phase-b order
# The incremental job runs only these suites, the CVE gate (scan-<image>) and signing for the images it rebuilt.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh

# Suites per image (mk/tests.mk).
declare -A TESTS=(
  [percona-valkey]="test-valkey test-upgrade"
  [percona-valkey-bundle]="test-bundle test-upgrade"
  [percona-valkey-distroless]="test-valkey"
)
# phase-b order
ORDER=(test-valkey test-bundle test-upgrade)

case ${1:-} in
  images)
    awk '$1 == "BUILD" && $2 == "image" {print $3}'
    ;;
  tests)
    shift
    declare -A want=()
    for i in "$@"; do
      [[ -n ${TESTS[$i]:-} ]] || die "no test suites known for image: $i"
      for t in ${TESTS[$i]}; do want[$t]=1; done
    done
    for t in "${ORDER[@]}"; do [[ -z ${want[$t]:-} ]] || echo "$t"; done
    ;;
  *) die "usage: changed.sh images < plan | changed.sh tests <image...>" ;;
esac
