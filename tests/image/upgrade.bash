#!/usr/bin/env bash
# Helpers of tests/image/upgrade.bats, on top of helpers.bash and valkey.bash. Sets the image variables of the suite:
# this series' images and the previous series' (upgrade_from_series), ours and the official ones.

FROM_SERIES=$(pin upgrade_from_series) || return 1
FROM_VERSION_FILE=${FROM_VERSION_FILE:-$PS_ROOT/series/$FROM_SERIES/versions.yaml}
# from_pin <key>: a value of the previous series' version file.
from_pin() { vars_get "$FROM_VERSION_FILE" "$1"; }
VALKEY_IMAGE=${VALKEY_IMAGE:-$REGISTRY/percona-valkey:$(pin valkey_version)}
BUNDLE_IMAGE=${BUNDLE_IMAGE:-$REGISTRY/percona-valkey-bundle:$(pin bundle_version)}
FROM_VALKEY_IMAGE=${FROM_VALKEY_IMAGE:-$REGISTRY/percona-valkey:$(from_pin valkey_version)}
FROM_BUNDLE_IMAGE=${FROM_BUNDLE_IMAGE:-$REGISTRY/percona-valkey-bundle:$(from_pin bundle_version)}
# shellcheck disable=SC2034 # used by upgrade.bats
FROM_OFFICIAL=$(from_pin official_valkey_image)
# shellcheck disable=SC2034
FROM_OFFICIAL_BUNDLE=$(from_pin official_bundle_image)

# up_version <image>: the server version of an image (valkey-server --version).
up_version() {
  ps_run "$1" --entrypoint valkey-server -- --version | tr ' ' '\n' | sed -n 's/^v=//p'
}

# up_write <container> [cli args...]: one key of every core type, one with a TTL.
up_write() {
  local c=$1
  shift
  vk_cli "$c" "$@" set s "a string" > /dev/null
  vk_cli "$c" "$@" set n 41 > /dev/null
  vk_cli "$c" "$@" incr n > /dev/null
  vk_cli "$c" "$@" rpush l a b c > /dev/null
  vk_cli "$c" "$@" sadd st x y > /dev/null
  vk_cli "$c" "$@" zadd z 1 one 2 two > /dev/null
  vk_cli "$c" "$@" hset h f v g w > /dev/null
  vk_cli "$c" "$@" xadd x 1-1 k v > /dev/null
  vk_cli "$c" "$@" set ttl v ex 86400 > /dev/null
}

# up_check <container> [cli args...]: the keys of up_write, with their values.
up_check() {
  local c=$1
  shift
  [ "$(vk_cli "$c" "$@" get s)" = "a string" ]
  [ "$(vk_cli "$c" "$@" get n)" = 42 ]
  [ "$(vk_cli "$c" "$@" lrange l 0 -1 | paste -sd,)" = a,b,c ]
  [ "$(vk_cli "$c" "$@" smembers st | sort | paste -sd,)" = x,y ]
  [ "$(vk_cli "$c" "$@" zrange z 0 -1 withscores | paste -sd,)" = one,1,two,2 ]
  [ "$(vk_cli "$c" "$@" hget h g)" = w ]
  [ "$(vk_cli "$c" "$@" xrange x - + | paste -sd,)" = 1-1,k,v ]
  local ttl
  ttl=$(vk_cli "$c" "$@" ttl ttl)
  [ "$ttl" -gt 0 ] && [ "$ttl" -le 86400 ]
}

# up_aof_done <container>: no AOF rewrite in progress.
up_aof_done() { [ "$(vk_info "$1" persistence aof_rewrite_in_progress)" = 0 ]; }

# up_link_up <container> [cli args...]: the replica's link to its primary is up.
up_link_up() {
  local c=$1
  shift
  [ "$(vk_info "$c" replication master_link_status "$@")" = up ]
}

# up_has <container> <key> [cli args...]: the key exists.
up_has() {
  local c=$1 k=$2
  shift 2
  [ "$(vk_cli "$c" "$@" exists "$k")" = 1 ]
}

# The search query of up_write_modules / up_check_modules: the doc tagged red, nearest to (1, 0).
# shellcheck disable=SC2016 # $q is the query parameter, for the server
UP_FT_QUERY='FT.SEARCH idx "@tag:{red}=>[KNN 1 @vec $q]" PARAMS 2 q "\x00\x00\x80\x3f\x00\x00\x00\x00" DIALECT 2'

# up_ft_finds <container>: the query returns doc:1.
up_ft_finds() { printf '%s\n' "$UP_FT_QUERY" | ps_docker exec -i "$1" valkey-cli | grep -q 'doc:1'; }

# up_write_modules <container>: a JSON document, a Bloom filter and a search index with one document.
up_write_modules() {
  local c=$1
  [ "$(vk_cli "$c" JSON.SET doc '$' '{"a":[1,{"b":"c"}]}')" = OK ]
  [ "$(vk_cli "$c" BF.ADD f x)" = 1 ]
  [ "$(vk_cli "$c" FT.CREATE idx ON HASH PREFIX 1 doc: SCHEMA tag TAG vec VECTOR HNSW 6 TYPE FLOAT32 DIM 2 \
    DISTANCE_METRIC L2)" = OK ]
  printf 'HSET doc:1 tag red vec "\\x00\\x00\\x80\\x3f\\x00\\x00\\x00\\x00"\n' | ps_docker exec -i "$c" valkey-cli
  ps_wait 30 up_ft_finds "$c"
}

# up_check_modules <container>: the data of up_write_modules, the index answering (after its backfill).
up_check_modules() {
  local c=$1
  [ "$(vk_cli "$c" JSON.GET doc '$.a[1].b')" = '["c"]' ]
  [ "$(vk_cli "$c" BF.EXISTS f x)" = 1 ]
  vk_cli "$c" FT._LIST | grep -qx idx
  ps_wait 60 up_ft_finds "$c"
}
