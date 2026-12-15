#!/usr/bin/env bash
# series.sh: the release series of the repository (series/<series>/versions.yaml), one per line, in version order.
# The incremental job plans, builds, tests and publishes each of them in turn.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
cd "$here/../.."
# shellcheck source=../../scripts/lib/common.sh
. scripts/lib/common.sh
# shellcheck source=lib.sh
. jenkins/scripts/lib.sh
series_list
