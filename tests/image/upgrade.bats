#!/usr/bin/env bats
# Upgrade from the previous series (upgrade_from_series in the version file, e.g. 9.1 -> 9.2): data written by the
# previous series' images - ours (built from series/<from>/) and the official GA ones - opens in this series' images:
# RDB and AOF of every core type, a 9.2 replica of a 9.1 primary (the rolling upgrade) promoted afterwards, and the
# bundle's module data (JSON, Bloom, a search index with a vector and a tag field). Downgrade is not tested.
#
# Environment: VALKEY_IMAGE / BUNDLE_IMAGE (this series, default $REGISTRY/percona-valkey[-bundle]:<version>),
# FROM_VERSION_FILE (default series/<upgrade_from_series>/versions.yaml), FROM_VALKEY_IMAGE / FROM_BUNDLE_IMAGE
# (default $REGISTRY/percona-valkey[-bundle]:<the previous series' version>: build that series first). Docker only.
# Our previous-series images are optional: on a registry without them (a clean CI agent) their cases are skipped,
# with a message, and the official images stand in for the rolling upgrade; UPGRADE_REQUIRE_OURS=1 makes them required.

setup_file() {
  load helpers
  load upgrade
  ps_pull_images "$VALKEY_IMAGE" "$BUNDLE_IMAGE" "$FROM_OFFICIAL" "$FROM_OFFICIAL_BUNDLE"
  if ps_pull_images "$FROM_VALKEY_IMAGE" "$FROM_BUNDLE_IMAGE" 2> /dev/null; then
    export UP_HAVE_OURS=1
  elif [[ ${UPGRADE_REQUIRE_OURS:-0} == 1 ]]; then
    echo "upgrade: $FROM_VALKEY_IMAGE / $FROM_BUNDLE_IMAGE not available (build series $FROM_SERIES first)" >&2
    return 1
  else
    echo "# upgrade: our $FROM_SERIES images are not in $REGISTRY: only the official ones are tested" >&3
    export UP_HAVE_OURS=0
  fi
}

setup() {
  load helpers
  load valkey
  load upgrade
}

teardown() {
  ps_cleanup
}

@test "versions: this series is newer than the one it upgrades from" {
  from=$(from_pin valkey_version)
  to=$(pin valkey_version)
  echo "$from -> $to"
  [ "$(printf '%s\n%s\n' "$from" "$to" | sort -V | tail -n1)" = "$to" ]
  [ "$from" != "$to" ]
  if [[ $UP_HAVE_OURS == 1 ]]; then [ "$(up_version "$FROM_VALKEY_IMAGE")" = "$from" ]; fi
  [ "$(up_version "$FROM_OFFICIAL")" = "$(from_pin official_valkey_version)" ]
  [ "$(up_version "$VALKEY_IMAGE")" = "$to" ]
}

@test "RDB and AOF written by our previous-series image open in this series' image" {
  [[ $UP_HAVE_OURS == 1 ]] || skip "our $FROM_SERIES image is not in $REGISTRY"
  vol=$(ps_volume data)
  c=$(ps_run_d old "$FROM_VALKEY_IMAGE" -v "$vol:/data" -- valkey-server --appendonly yes)
  vk_wait "$c"
  up_write "$c"
  vk_cli "$c" save > /dev/null
  vk_cli "$c" bgrewriteaof > /dev/null
  ps_wait 30 up_aof_done "$c"
  vk_cli "$c" set after-rewrite 1 > /dev/null
  ps_docker stop "$c" > /dev/null
  # AOF (manifest, RDB-encoded base, incremental file) first, then the RDB alone
  c=$(ps_run_d new-aof "$VALKEY_IMAGE" -v "$vol:/data" -- valkey-server --appendonly yes)
  vk_wait "$c"
  up_check "$c"
  [ "$(vk_cli "$c" get after-rewrite)" = 1 ]
  ps_docker stop "$c" > /dev/null
  ps_docker run --rm -v "$vol:/data" --user 0 --entrypoint rm "$VALKEY_IMAGE" -rf /data/appendonlydir
  c=$(ps_run_d new-rdb "$VALKEY_IMAGE" -v "$vol:/data")
  vk_wait "$c"
  up_check "$c"
}

@test "an RDB of the official previous-series image opens in this series' image" {
  vol=$(ps_volume off)
  c=$(ps_run_d off "$FROM_OFFICIAL" -v "$vol:/data")
  vk_wait "$c"
  up_write "$c"
  vk_cli "$c" save > /dev/null
  ps_docker stop "$c" > /dev/null
  c=$(ps_run_d new "$VALKEY_IMAGE" -v "$vol:/data")
  vk_wait "$c"
  up_check "$c"
}

@test "rolling upgrade: a replica of this series syncs from a previous-series primary, then takes over" {
  net=$(ps_network roll)
  auth=(--requirepass "$VK_PW" --masterauth "$VK_PW")
  from=$FROM_VALKEY_IMAGE
  [[ $UP_HAVE_OURS == 1 ]] || from=$FROM_OFFICIAL
  p=$(ps_run_d primary "$from" --network "$net" -- valkey-server "${auth[@]}")
  vk_wait "$p" -a "$VK_PW" --no-auth-warning
  up_write "$p" -a "$VK_PW" --no-auth-warning
  r=$(ps_run_d replica "$VALKEY_IMAGE" --network "$net" -- valkey-server "${auth[@]}" --replicaof "$p" 6379)
  ps_wait 60 up_link_up "$r" -a "$VK_PW" --no-auth-warning
  vk_cli "$p" -a "$VK_PW" --no-auth-warning set live 1 > /dev/null
  ps_wait 30 up_has "$r" live -a "$VK_PW" --no-auth-warning
  up_check "$r" -a "$VK_PW" --no-auth-warning
  # the upgrade: the new replica becomes the primary
  vk_cli "$r" -a "$VK_PW" --no-auth-warning replicaof no one
  [ "$(vk_info "$r" replication role -a "$VK_PW" --no-auth-warning)" = master ]
  [ "$(vk_cli "$r" -a "$VK_PW" --no-auth-warning set promoted 1)" = OK ]
}

@test "bundle: JSON, Bloom and a search index of the previous series are served by this series' bundle" {
  froms=("$FROM_OFFICIAL_BUNDLE")
  [[ $UP_HAVE_OURS != 1 ]] || froms+=("$FROM_BUNDLE_IMAGE")
  for from in "${froms[@]}"; do
    vol=$(ps_volume "b$RANDOM")
    c=$(ps_run_d "oldb$RANDOM" "$from" -v "$vol:/data")
    vk_wait "$c"
    up_write_modules "$c"
    vk_cli "$c" save > /dev/null
    ps_docker stop "$c" > /dev/null
    c=$(ps_run_d "newb$RANDOM" "$BUNDLE_IMAGE" -v "$vol:/data")
    vk_wait "$c"
    up_check_modules "$c"
  done
}
