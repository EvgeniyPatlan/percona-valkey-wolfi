#!/usr/bin/env bash
# verify-relock.sh <org> <series>: after a relock release build pushed its images (publish.sh), checks that the
# relock did what it was for: cve-watch.sh scans the series' moving tags in <org> (now the new digests) with grype and
# trivy at every severity, and any finding a relock would still remove (relock-check.py: the fixed Wolfi package is in
# the index) fails, named with its package, installed and fixed version. The release build then stops before the
# approval. Findings without a fix in the index (pending, nofix, source) do not fail here.
# Env: as cve-watch.sh; RESULTS_DIR defaults to $OUT/results/verify-relock.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh

(($# == 2)) || die "usage: verify-relock.sh <org> <series>"
org=$1 series=$2
export RESULTS_DIR=${RESULTS_DIR:-$OUT/results/verify-relock}
"$here/cve-watch.sh" "$org" "$series" || die "the scan of the $series images in $org failed"

left=$(awk -F'\t' '$9 == "relock" { print "  " $2 ": " $4 " (" $3 ", " $5 ") " $6 " " $7 ", fixed in " $8 }' \
  "$RESULTS_DIR/watch-findings.tsv" | sort -u)
if [[ -n $left ]]; then
  log_warn "findings a relock should have removed are still in the new $series images:"$'\n'"$left"
  die "the relock did not remove its findings: not released"
fi
log_info "$series: no finding with a fixed Wolfi package is left in the new images in $org"
