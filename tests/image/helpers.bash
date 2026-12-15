#!/usr/bin/env bash
# Shared helpers for the image test suites (tests/image/*.bats). Load with `load helpers` in setup/setup_file.
#
# Environment:
#   DOCKER        docker command (default docker)
#   PS_PULL       0: do not `docker pull` the images in setup_file (they must then be in the local docker already)
#   VERSION_FILE  version pins (default series/$SERIES/versions.yaml, SERIES default 9.1)
#   REGISTRY      where the images under test are (default localhost:5003)
#
# Everything a test creates (containers, volumes, networks) is recorded in $PS_STATE_DIR and removed by ps_cleanup,
# which teardown calls; names carry a per-run prefix, so a leftover from another run never collides.

PS_HELPERS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PS_ROOT=$(cd "$PS_HELPERS_DIR/../.." && pwd)
# shellcheck source=../../scripts/lib/common.sh
source "$PS_ROOT/scripts/lib/common.sh"

# common.sh defaults VERSION_FILE to series/$SERIES/versions.yaml, relative to the repo root: anchor it there
[[ $VERSION_FILE == /* ]] || VERSION_FILE=$PS_ROOT/$VERSION_FILE
REGISTRY=${REGISTRY:-localhost:5003}
PS_TOOLS_FILE=${PS_TOOLS_FILE:-$PS_ROOT/versions/tools.yaml}
PS_STATE_DIR=${PS_STATE_DIR:-${BATS_TEST_TMPDIR:-${BATS_FILE_TMPDIR:-$(mktemp -d)}}/ps-state}

# ps_docker <args...>: the configured docker command.
ps_docker() {
  # shellcheck disable=SC2086 # DOCKER may be a multi-word command
  ${DOCKER:-docker} "$@"
}

# pin <key>: a value of the version file.
pin() { vars_get "$VERSION_FILE" "$1"; }

# ps_prefix: unique per test, so parallel or leftover runs never collide.
ps_prefix() { printf 'valkeyw-%s-%s\n' "$$" "${BATS_TEST_NUMBER:-0}"; }

# ps_track <kind> <name>: remember a resource for ps_cleanup (kind: containers, volumes, networks).
ps_track() {
  mkdir -p "$PS_STATE_DIR"
  printf '%s\n' "$2" >> "$PS_STATE_DIR/$1"
}

# ps_tool_image <name>: digest-pinned image from versions/tools.yaml (minio, python, wolfi_sdk, ...).
ps_tool_image() { vars_get "$PS_TOOLS_FILE" "$1"; }

# ps_pull_images <ref>...: docker pull every ref (apko publishes to the registry only), then check it is present.
# Any failure is an error (call it from setup_file: the suite then fails instead of skipping).
ps_pull_images() {
  local ref
  (($#)) || { echo "ps_pull_images: no image refs" >&2; return 1; }
  for ref in "$@"; do
    if [[ ${PS_PULL:-1} != 0 ]]; then
      ps_docker pull -q "$ref" > /dev/null || { echo "ps_pull_images: cannot pull $ref" >&2; return 1; }
    fi
    ps_docker image inspect "$ref" > /dev/null || { echo "ps_pull_images: image $ref not in the local docker" >&2; return 1; }
  done
}

# ps_volume <name> / ps_network <name>: create a tracked, prefixed volume / network; prints its full name.
ps_volume() {
  local full
  full=$(ps_prefix)-$1
  ps_track volumes "$full"
  ps_docker volume create "$full" > /dev/null || return 1
  printf '%s\n' "$full"
}
ps_network() {
  local full
  full=$(ps_prefix)-$1
  ps_track networks "$full"
  ps_docker network create "$full" > /dev/null || return 1
  printf '%s\n' "$full"
}

# ps_run_d <name> <image> [docker-run-args...] [-- cmd...]: docker run -d (prefixed name, tracked); prints the full
# container name.
ps_run_d() {
  local name=$1 image=$2 full
  shift 2
  local -a dargs=()
  while (($#)) && [[ $1 != -- ]]; do dargs+=("$1"); shift; done
  if (($#)); then shift; fi
  full=$(ps_prefix)-$name
  ps_track containers "$full"
  ps_docker run -d --name "$full" "${dargs[@]}" "$image" "$@" > /dev/null || return 1
  printf '%s\n' "$full"
}

# ps_run <image> [docker-run-args...] [-- cmd...]: docker run --rm; prints both streams.
ps_run() {
  local image=$1
  shift
  local -a dargs=()
  while (($#)) && [[ $1 != -- ]]; do dargs+=("$1"); shift; done
  if (($#)); then shift; fi
  ps_docker run --rm "${dargs[@]}" "$image" "$@" 2>&1
}

# ps_wait <timeout> <cmd...>: retry the command every second until it succeeds; 1 after <timeout> seconds.
ps_wait() {
  local timeout=$1 deadline
  shift
  deadline=$((SECONDS + timeout))
  until "$@" > /dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      echo "ps_wait: '$*' did not succeed within ${timeout}s" >&2
      return 1
    fi
    sleep "${PS_POLL_INTERVAL:-1}"
  done
}

# ps_logs <container>: stdout and stderr of the container.
ps_logs() { ps_docker logs "$1" 2>&1; }

# ps_cleanup: remove every tracked container, then network, then volume. Never fails.
ps_cleanup() {
  local kind name
  for kind in containers networks volumes; do
    [[ -f $PS_STATE_DIR/$kind ]] || continue
    while read -r name; do
      [[ -n $name ]] || continue
      case $kind in
        containers) ps_docker rm -f -v "$name" > /dev/null 2>&1 || true ;;
        networks) ps_docker network rm "$name" > /dev/null 2>&1 || true ;;
        volumes) ps_docker volume rm -f "$name" > /dev/null 2>&1 || true ;;
      esac
    done < "$PS_STATE_DIR/$kind"
    : > "$PS_STATE_DIR/$kind"
  done
  return 0
}
