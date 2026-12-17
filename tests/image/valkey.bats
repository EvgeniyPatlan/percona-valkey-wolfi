#!/usr/bin/env bats
# Percona Valkey server images: the drop-in image (percona-valkey) against the official percona/valkey (config,
# layout, version fields, entrypoint behaviour), then the server itself: standalone commands, RDB and AOF persistence
# across a restart and across images, replication, a sentinel failover, a three-master cluster, TLS (also with an
# OpenSSL 3 peer), ACL; and the distroless image. Where a check runs on both images, both must pass the same way;
# the differences that are intended are in deviations.md and asserted as such here.
#
# Environment: VALKEY_IMAGE (default $REGISTRY/percona-valkey:<version>), VALKEY_DISTROLESS (default the same tag with
# -distroless). Needs docker and openssl on the host; no network access beyond the pulls.

setup_file() {
  load helpers
  local v
  v=$(pin valkey_version)
  ps_pull_images "${VALKEY_IMAGE:-$REGISTRY/percona-valkey:$v}" "${VALKEY_DISTROLESS:-$REGISTRY/percona-valkey:$v-distroless}" \
    "$(pin official_valkey_image)" "$(pin lab_valkey_image)" "$(pin upstream_valkey_image)"
}

setup() {
  load helpers
  load valkey
  VERSION=$(pin valkey_version)
  VALKEY_IMAGE=${VALKEY_IMAGE:-$REGISTRY/percona-valkey:$VERSION}
  VALKEY_DISTROLESS=${VALKEY_DISTROLESS:-$REGISTRY/percona-valkey:$VERSION-distroless}
  OFFICIAL=$(pin official_valkey_image)
  LAB=$(pin lab_valkey_image)
  UPSTREAM=$(pin upstream_valkey_image)
  UID_=$(pin valkey_uid)
  GID_=$(pin valkey_gid)
}

teardown() {
  ps_cleanup
}

# ---- the drop-in claim: config, layout, version ----

@test "image config as the official one: user, entrypoint, cmd, workdir, volume, environment names" {
  vk_config "$OFFICIAL" > "$BATS_TEST_TMPDIR/official"
  vk_config "$VALKEY_IMAGE" > "$BATS_TEST_TMPDIR/wolfi"
  diff "$BATS_TEST_TMPDIR/official" "$BATS_TEST_TMPDIR/wolfi"
  run ps_docker image inspect -f '{{range .Config.Env}}{{.}} {{end}}' "$VALKEY_IMAGE"
  [[ $output == *"container=oci"* ]]
  [[ $output == *"VALKEY_VERSION=$VERSION"* ]]
  # apko's addition, the system CA bundle (deviation)
  [[ $output == *"SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt"* ]]
}

@test "deviation: no EXPOSE and no HEALTHCHECK (apko cannot set them; deviations.md)" {
  [ "$(ps_docker image inspect -f '{{json .Config.ExposedPorts}}' "$OFFICIAL")" = '{"6379/tcp":{}}' ]
  [ "$(ps_docker image inspect -f '{{json .Config.Healthcheck.Test}}' "$OFFICIAL")" != null ]
  [ "$(ps_docker image inspect -f '{{json .Config.ExposedPorts}}' "$VALKEY_IMAGE")" = null ]
  [ "$(ps_docker image inspect -f '{{json .Config.Healthcheck}}' "$VALKEY_IMAGE")" = null ]
}

@test "file layout as the official one: user ids, /etc/valkey files and modes, /data, /var/lib/valkey, binaries" {
  # shellcheck disable=SC2016 # expanded by the shell in the image
  script='id valkey
    find /etc/valkey -printf "%P %m %u:%g\n" | sort
    stat -c "%n %a %U:%G" /data /var/lib/valkey /var/lib/valkey/default /var/log/valkey
    for b in valkey-server valkey-cli valkey-benchmark valkey-check-aof valkey-check-rdb valkey-sentinel setpriv; do readlink -f "$(command -v $b)"; done
    command -v redis-server || echo "no redis-server"
    test -d /usr/lib64/valkey/modules && echo "modules dir"'
  vk_shell "$OFFICIAL" "$script" > "$BATS_TEST_TMPDIR/official"
  vk_shell "$VALKEY_IMAGE" "$script" > "$BATS_TEST_TMPDIR/wolfi"
  cat "$BATS_TEST_TMPDIR/wolfi"
  diff "$BATS_TEST_TMPDIR/official" "$BATS_TEST_TMPDIR/wolfi"
  grep -q "uid=$UID_(valkey) gid=$GID_(valkey)" "$BATS_TEST_TMPDIR/wolfi"
}

@test "valkey-server --version: the fields of Percona's build (bundled jemalloc 5.3.0, sha 00000000:1)" {
  lab=$(vk_version_fields "$LAB")
  wolfi=$(vk_version_fields "$VALKEY_IMAGE")
  echo "lab:   $lab"
  echo "wolfi: $wolfi"
  [ "$lab" = "$wolfi" ]
  [ "$wolfi" = "v=$VERSION sha=00000000:1 malloc=jemalloc-5.3.0 bits=64" ]
  [ "$(vk_version_fields "$OFFICIAL" | cut -d' ' -f3-)" = "malloc=jemalloc-5.3.0 bits=64" ]
}

@test "INFO server as Percona's build (gcc_version, ids, paths and times excluded)" {
  fields='redis_version|valkey_version|server_name|redis_git_sha1|redis_git_dirty|redis_mode|server_mode|arch_bits|multiplexing_api|atomicvar_api|monotonic_clock|tcp_port|executable|config_file'
  n=0
  for img in "$LAB" "$VALKEY_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "info$n" "$img")
    vk_wait "$c"
    vk_cli "$c" info server | tr -d '\r' | grep -E "^($fields):" | sed -e 's/^executable:.*\//executable:/' \
      -e 's/^\(monotonic_clock:.*\) @ .*/\1/'   # the clock source only: the TSC rate is measured at each start
  done > "$BATS_TEST_TMPDIR/info"
  half=$(($(wc -l < "$BATS_TEST_TMPDIR/info") / 2))
  diff <(head -n "$half" "$BATS_TEST_TMPDIR/info") <(tail -n "$half" "$BATS_TEST_TMPDIR/info")
  grep -q "^valkey_version:$VERSION" "$BATS_TEST_TMPDIR/info"
}

@test "OpenSSL 4 and libsystemd linked (official: OpenSSL 3; deviations.md)" {
  run vk_shell "$VALKEY_IMAGE" 'ldd /usr/bin/valkey-server'
  echo "$output"
  [[ $output == *libssl.so.4* ]]
  [[ $output == *libsystemd.so.0* ]]
  [[ $output != *libjemalloc* ]]
}

# ---- the entrypoint (docker-entrypoint.sh), on both images ----

@test "entrypoint: --option and config-file argument forms" {
  printf 'port 7001\n' > "$BATS_TEST_TMPDIR/x.conf"
  chmod 0644 "$BATS_TEST_TMPDIR/x.conf"
  n=0
  for img in "$OFFICIAL" "$VALKEY_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "opt$n" "$img" -- --port 7000)
    vk_wait "$c" -p 7000
    c=$(ps_run_d "conf$n" "$img" -v "$BATS_TEST_TMPDIR/x.conf:/etc/x.conf:ro" -- /etc/x.conf)
    vk_wait "$c" -p 7001
    [ "$(vk_cli "$c" -p 7001 config get port | tail -n1)" = 7001 ]
  done
}

@test "entrypoint: VALKEY_PASSWORD, VALKEY_MAXMEMORY and VALKEY_BIND" {
  n=0
  for img in "$OFFICIAL" "$VALKEY_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "env$n" "$img" -e VALKEY_PASSWORD=secret -e VALKEY_MAXMEMORY=64mb -e VALKEY_BIND=0.0.0.0)
    vk_wait "$c" -a secret --no-auth-warning
    run vk_cli "$c" ping
    [[ $output == *NOAUTH* ]]
    [ "$(vk_cli "$c" -a secret --no-auth-warning config get maxmemory | tail -n1)" = 67108864 ]
    [ "$(vk_cli "$c" -a secret --no-auth-warning config get bind | tail -n1)" = 0.0.0.0 ]
  done
}

@test "entrypoint: umask 0077 for new files, --user 0 drops to valkey, an arbitrary uid with a writable /data" {
  n=0
  for img in "$OFFICIAL" "$VALKEY_IMAGE"; do
    n=$((n + 1))
    vol=$(ps_volume "umask$n")
    c=$(ps_run_d "root$n" "$img" --user 0 -v "$vol:/data")
    vk_wait "$c"
    vk_cli "$c" save
    [ "$(ps_docker exec "$c" stat -c '%a %U' /data/dump.rdb)" = "600 valkey" ]
    [ "$(ps_docker exec "$c" sh -c 'grep ^Uid: /proc/1/status' | awk '{print $2}')" = "$UID_" ]
    c=$(ps_run_d "uid$n" "$img" --user 12345:0 --tmpfs /data:rw,mode=1777)
    vk_wait "$c"
    vk_cli "$c" save
    [ "$(ps_docker exec "$c" stat -c '%u' /data/dump.rdb)" = 12345 ]
  done
}

@test "protected mode as the official build: a remote client without a password is refused" {
  net=$(ps_network prot)
  n=0
  for img in "$OFFICIAL" "$VALKEY_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "prot$n" "$img" --network "$net")
    vk_wait "$c"
    run ps_run "$VALKEY_IMAGE" --network "$net" --entrypoint valkey-cli -- -h "$c" ping
    [[ $output == *DENIED* ]]
  done
}

# ---- the server ----

@test "standalone: strings, Lua EVAL, FUNCTION LOAD, pub/sub, valkey-benchmark" {
  c=$(ps_run_d std "$VALKEY_IMAGE")
  vk_wait "$c"
  [ "$(vk_cli "$c" set k v)" = OK ]
  [ "$(vk_cli "$c" get k)" = v ]
  [ "$(vk_cli "$c" eval 'return redis.call("incrby", KEYS[1], ARGV[1])' 1 n 41)" = 41 ]
  lib='#!lua name=vktest
redis.register_function("vkecho", function(keys, args) return args[1] end)'
  [ "$(vk_cli "$c" function load "$lib")" = vktest ]
  [ "$(vk_cli "$c" fcall vkecho 0 hello)" = hello ]
  ps_docker exec -d "$c" valkey-cli subscribe chan
  ps_wait 10 sh -c "[ \"\$(${DOCKER:-docker} exec $c valkey-cli pubsub numsub chan | tail -n1)\" = 1 ]"
  [ "$(vk_cli "$c" publish chan msg)" = 1 ]
  run ps_docker exec "$c" valkey-benchmark -q -n 1000 -t set,get
  echo "$output"
  [ "$status" -eq 0 ]
  [[ $output == *"SET:"* ]]
}

@test "persistence: RDB across a restart, valkey-check-rdb" {
  vol=$(ps_volume rdb)
  c=$(ps_run_d rdb "$VALKEY_IMAGE" -v "$vol:/data")
  vk_wait "$c"
  vk_cli "$c" set persisted yes
  vk_cli "$c" save
  ps_docker restart "$c" > /dev/null
  vk_wait "$c"
  [ "$(vk_cli "$c" get persisted)" = yes ]
  run ps_docker exec "$c" valkey-check-rdb /data/dump.rdb
  [[ $output == *"RDB looks OK"* ]]
}

@test "persistence: AOF (multi-part manifest, BGREWRITEAOF) recovered by a new container, valkey-check-aof" {
  vol=$(ps_volume aof)
  c=$(ps_run_d aof "$VALKEY_IMAGE" -v "$vol:/data" -- --appendonly yes)
  vk_wait "$c"
  for i in 1 2 3; do vk_cli "$c" rpush l "$i" > /dev/null; done
  vk_cli "$c" bgrewriteaof
  ps_wait 30 sh -c "${DOCKER:-docker} exec $c valkey-cli info persistence | grep -q 'aof_rewrite_in_progress:0'"
  vk_cli "$c" rpush l 4 > /dev/null
  ps_docker exec "$c" test -f /data/appendonlydir/appendonly.aof.manifest
  ps_docker rm -f "$c" > /dev/null
  c=$(ps_run_d aof2 "$VALKEY_IMAGE" -v "$vol:/data" -- --appendonly yes)
  vk_wait "$c"
  [ "$(vk_cli "$c" lrange l 0 -1 | paste -sd,)" = 1,2,3,4 ]
  run ps_docker exec "$c" valkey-check-aof /data/appendonlydir/appendonly.aof.manifest
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "persistence across images: official data opens in the Wolfi image and back (the migration path)" {
  vol=$(ps_volume cross)
  c=$(ps_run_d off "$OFFICIAL" -v "$vol:/data")
  vk_wait "$c"
  vk_cli "$c" hset h from official > /dev/null
  vk_cli "$c" save
  ps_docker rm -f "$c" > /dev/null
  c=$(ps_run_d wolfi "$VALKEY_IMAGE" -v "$vol:/data")
  vk_wait "$c"
  [ "$(vk_cli "$c" hget h from)" = official ]
  vk_cli "$c" hset h back wolfi > /dev/null
  vk_cli "$c" save
  ps_docker rm -f "$c" > /dev/null
  c=$(ps_run_d off2 "$OFFICIAL" -v "$vol:/data")
  vk_wait "$c"
  [ "$(vk_cli "$c" hget h back)" = wolfi ]
}

@test "replication: a primary and two replicas (one of them the official image), WAIT, diskless sync" {
  net=$(ps_network repl)
  auth=(--requirepass "$VK_PW" --masterauth "$VK_PW")
  p=$(ps_run_d primary "$VALKEY_IMAGE" --network "$net" -- "${auth[@]}" --repl-diskless-sync yes)
  vk_wait "$p" -a "$VK_PW" --no-auth-warning
  r1=$(ps_run_d replica1 "$VALKEY_IMAGE" --network "$net" -- "${auth[@]}" --replicaof "$p" 6379)
  r2=$(ps_run_d replica2 "$OFFICIAL" --network "$net" -- "${auth[@]}" --replicaof "$p" 6379)
  cli=(-a "$VK_PW" --no-auth-warning)
  ps_wait 60 sh -c "${DOCKER:-docker} exec $p valkey-cli ${cli[*]} info replication | grep -q 'connected_slaves:2'"
  # connected_slaves counts a replica from its first connection, also during the initial (diskless) sync: write only
  # once both have finished it
  for r in "$r1" "$r2"; do
    ps_wait 60 sh -c "[ \"\$(${DOCKER:-docker} exec $r valkey-cli ${cli[*]} info replication | tr -d '\r' | sed -n 's/^master_link_status://p')\" = up ]"
  done
  vk_cli "$p" "${cli[@]}" set replicated yes
  [ "$(vk_cli "$p" "${cli[@]}" wait 2 5000)" = 2 ]
  for r in "$r1" "$r2"; do
    [ "$(vk_cli "$r" "${cli[@]}" get replicated)" = yes ]
    [ "$(vk_info "$r" replication master_link_status "${cli[@]}")" = up ]
  done
  [ "$(vk_cli "$p" "${cli[@]}" config get repl-diskless-sync | tail -n1)" = yes ]
  run ps_logs "$p"
  [[ ${output,,} == *diskless* || $output == *"replicas sockets"* ]]
}

@test "sentinel: three sentinels fail the primary over; the old primary rejoins as a replica" {
  net=$(ps_network sent)
  auth=(--requirepass "$VK_PW" --masterauth "$VK_PW")
  cli=(-a "$VK_PW" --no-auth-warning)
  p=$(ps_run_d s-primary "$VALKEY_IMAGE" --network "$net" -- "${auth[@]}")
  vk_wait "$p" "${cli[@]}"
  pip=$(vk_ip "$p")
  r=$(ps_run_d s-replica "$VALKEY_IMAGE" --network "$net" -- "${auth[@]}" --replicaof "$pip" 6379)
  vk_wait "$r" "${cli[@]}"
  rip=$(vk_ip "$r")
  conf="port 26379
protected-mode no
sentinel monitor mymaster $pip 6379 2
sentinel auth-pass mymaster $VK_PW
sentinel down-after-milliseconds mymaster 2000
sentinel failover-timeout mymaster 10000"
  for i in 1 2 3; do
    s=$(ps_run_d "sentinel$i" "$VALKEY_IMAGE" --network "$net" --entrypoint sh -- -c \
      "printf '%s\n' \"\$0\" > /data/sentinel.conf && exec valkey-sentinel /data/sentinel.conf" "$conf")
  done
  ps_wait 60 sh -c "[ \"\$(${DOCKER:-docker} exec $s valkey-cli -p 26379 sentinel master mymaster | grep -A1 -x num-other-sentinels | tail -n1)\" = 2 ]"
  [ "$(vk_cli "$s" -p 26379 sentinel get-master-addr-by-name mymaster | head -n1)" = "$pip" ]
  ps_docker pause "$p" > /dev/null
  ps_wait 90 sh -c "[ \"\$(${DOCKER:-docker} exec $s valkey-cli -p 26379 sentinel get-master-addr-by-name mymaster | head -n1)\" = $rip ]"
  [ "$(vk_info "$r" replication role "${cli[@]}")" = master ]
  ps_docker unpause "$p" > /dev/null
  ps_wait 90 sh -c "${DOCKER:-docker} exec $p valkey-cli ${cli[*]} info replication | grep -q '^role:slave'"
}

@test "sentinel: the packaged sentinel-default.conf starts as the image user and saves its state as the official one" {
  # Sentinel rewrites its config file on every state change (9.2: a temp file in /etc/valkey renamed over it, hence
  # the 1770 directory and the valkey-owned file of the 9.2 spec); both images must behave the same
  n=0
  for img in "$OFFICIAL" "$VALKEY_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "sdef$n" "$img" -- valkey-sentinel /etc/valkey/sentinel-default.conf)
    vk_wait "$c" -p 26379
    {
      vk_cli "$c" -p 26379 sentinel monitor m 127.0.0.1 6379 1
      vk_cli "$c" -p 26379 sentinel flushconfig
      ps_docker exec "$c" grep -c '^sentinel monitor m 127.0.0.1 6379 1' /etc/valkey/sentinel-default.conf || true
    } > "$BATS_TEST_TMPDIR/sentinel$n" 2>&1
    ps_docker restart "$c" > /dev/null
    vk_wait "$c" -p 26379
    vk_cli "$c" -p 26379 sentinel masters | grep -cx m >> "$BATS_TEST_TMPDIR/sentinel$n" || true
    cat "$BATS_TEST_TMPDIR/sentinel$n"
  done
  diff "$BATS_TEST_TMPDIR/sentinel1" "$BATS_TEST_TMPDIR/sentinel2"
}

@test "cluster: three masters with a replica each, slot coverage, -c redirects, CLUSTER FAILOVER, resharding" {
  net=$(ps_network clu)
  cli=(-a "$VK_PW" --no-auth-warning)
  addrs=()
  for i in 1 2 3 4 5 6; do
    n=$(ps_run_d "node$i" "$VALKEY_IMAGE" --network "$net" -- --cluster-enabled yes --cluster-node-timeout 3000 \
      --requirepass "$VK_PW" --masterauth "$VK_PW")
    vk_wait "$n" "${cli[@]}"
    nodes[i]=$n
    addrs+=("$(vk_ip "$n"):6379")
  done
  vk_cli "${nodes[1]}" "${cli[@]}" --cluster create "${addrs[@]}" --cluster-replicas 1 --cluster-yes
  ps_wait 60 sh -c "${DOCKER:-docker} exec ${nodes[1]} valkey-cli ${cli[*]} cluster info | grep -q 'cluster_state:ok'"
  info=$(vk_cli "${nodes[1]}" "${cli[@]}" cluster info | tr -d '\r')
  [[ $info == *"cluster_slots_assigned:16384"* ]]
  [[ $info == *"cluster_size:3"* ]]
  for k in a b c d e f; do vk_cli "${nodes[1]}" "${cli[@]}" -c set "key-$k" "$k" > /dev/null; done
  for k in a b c d e f; do [ "$(vk_cli "${nodes[2]}" "${cli[@]}" -c get "key-$k")" = "$k" ]; done
  vk_cli "${nodes[1]}" "${cli[@]}" --cluster check "${addrs[0]}"
  # a replica takes over its primary
  rep=$(vk_cli "${nodes[1]}" "${cli[@]}" cluster nodes | awk '$3 ~ /slave|replica/ {print $2}' | head -n1 | cut -d@ -f1)
  for i in 1 2 3 4 5 6; do [[ ${addrs[i-1]} == "$rep" ]] && rn=${nodes[i]}; done
  # only once the replica's initial sync is done: a manual failover still waiting for it after 5 s is dropped silently
  ps_wait 60 sh -c "${DOCKER:-docker} exec $rn valkey-cli ${cli[*]} info replication | grep -q '^master_link_status:up'"
  vk_cli "$rn" "${cli[@]}" cluster failover
  ps_wait 60 sh -c "${DOCKER:-docker} exec $rn valkey-cli ${cli[*]} role | head -n1 | grep -qx master"
  # move ten slots between two primaries
  mapfile -t ids < <(vk_cli "${nodes[1]}" "${cli[@]}" cluster nodes | awk '$3 ~ /master|primary/ {print $1}')
  vk_cli "${nodes[1]}" "${cli[@]}" --cluster reshard "${addrs[0]}" --cluster-from "${ids[0]}" --cluster-to "${ids[1]}" \
    --cluster-slots 10 --cluster-yes > /dev/null
  vk_cli "${nodes[1]}" "${cli[@]}" --cluster check "${addrs[0]}"
  for k in a b c d e f; do [ "$(vk_cli "${nodes[3]}" "${cli[@]}" -c get "key-$k")" = "$k" ]; done
}

@test "TLS: client certificates, TLS 1.3, tls-replication with the OpenSSL 3 upstream image in both directions" {
  vk_certs "$BATS_TEST_TMPDIR/tls"
  net=$(ps_network tls)
  tlsv=(-v "$BATS_TEST_TMPDIR/tls:/tls:ro")
  srv=(--port 0 --tls-port 6380 "${VK_TLS_ARGS[@]}" --tls-replication yes --tls-protocols TLSv1.3
    --requirepass "$VK_PW" --masterauth "$VK_PW")
  cli=(-p 6380 "${VK_TLS_CLI[@]}" -a "$VK_PW" --no-auth-warning)
  p=$(ps_run_d tls-primary "$VALKEY_IMAGE" --network "$net" "${tlsv[@]}" -- "${srv[@]}")
  vk_wait "$p" "${cli[@]}"
  # without a client certificate the handshake is refused (tls-auth-clients yes is the default)
  run vk_cli "$p" -p 6380 --tls --cacert /tls/ca.crt -a "$VK_PW" --no-auth-warning ping
  [[ $output != PONG ]]
  [ "$(vk_cli "$p" "${cli[@]}" config get tls-protocols | tail -n1)" = TLSv1.3 ]
  # the OpenSSL 3 upstream image as a replica of the OpenSSL 4 primary
  u=$(ps_run_d tls-upstream "$UPSTREAM" --network "$net" "${tlsv[@]}" -- valkey-server "${srv[@]}" --replicaof "$p" 6380)
  vk_cli "$p" "${cli[@]}" set tls-repl one > /dev/null
  ps_wait 60 sh -c "[ \"\$(${DOCKER:-docker} exec $u valkey-cli ${cli[*]} get tls-repl)\" = one ]"
  # and the Wolfi image as a replica of the upstream image
  u2=$(ps_run_d tls-upstream-primary "$UPSTREAM" --network "$net" "${tlsv[@]}" -- valkey-server "${srv[@]}")
  vk_wait "$u2" "${cli[@]}"
  vk_cli "$u2" "${cli[@]}" set tls-repl two > /dev/null
  w=$(ps_run_d tls-wolfi-replica "$VALKEY_IMAGE" --network "$net" "${tlsv[@]}" -- "${srv[@]}" --replicaof "$u2" 6380)
  ps_wait 60 sh -c "[ \"\$(${DOCKER:-docker} exec $w valkey-cli ${cli[*]} get tls-repl)\" = two ]"
}

@test "ACL: SETUSER, denied commands and keys, an aclfile on the volume survives ACL SAVE and a restart" {
  vol=$(ps_volume acl)
  ps_run "$VALKEY_IMAGE" -v "$vol:/data" --entrypoint sh -- -c 'touch /data/users.acl'
  c=$(ps_run_d acl "$VALKEY_IMAGE" -v "$vol:/data" -- --aclfile /data/users.acl)
  vk_wait "$c"
  [ "$(vk_cli "$c" acl setuser alice on '>alicepw' '~app:*' +get +set)" = OK ]
  [ "$(vk_cli "$c" --user alice --pass alicepw --no-auth-warning set app:1 x)" = OK ]
  run vk_cli "$c" --user alice --pass alicepw --no-auth-warning set other x
  [[ $output == *NOPERM* ]]
  run vk_cli "$c" --user alice --pass alicepw --no-auth-warning flushall
  [[ $output == *NOPERM* ]]
  run vk_cli "$c" --user alice --pass wrong --no-auth-warning get app:1
  [[ $output == *WRONGPASS* || $output == *"invalid username-password"* ]]
  [ "$(vk_cli "$c" acl save)" = OK ]
  ps_docker restart "$c" > /dev/null
  vk_wait "$c"
  [ "$(vk_cli "$c" acl load)" = OK ]
  [[ $(vk_cli "$c" acl list) == *"user alice on"* ]]
}

# ---- distroless ----

@test "distroless: no shell, user valkey, serves clients with options passed as arguments" {
  run ps_run "$VALKEY_DISTROLESS" --entrypoint sh -- -c true
  [ "$status" -ne 0 ]
  [ "$(ps_docker image inspect -f '{{.Config.User}} {{json .Config.Entrypoint}} {{.Config.WorkingDir}}' "$VALKEY_DISTROLESS")" = \
    "$UID_ [\"/usr/bin/valkey-server\"] /data" ]
  [ "$(vk_version_fields "$VALKEY_DISTROLESS")" = "$(vk_version_fields "$VALKEY_IMAGE")" ]
  net=$(ps_network dl)
  c=$(ps_run_d dl "$VALKEY_DISTROLESS" --network "$net" -- --requirepass "$VK_PW" --save 60 1)
  vk_wait "$c" -a "$VK_PW" --no-auth-warning
  run ps_run "$VALKEY_IMAGE" --network "$net" --entrypoint valkey-cli -- -h "$c" -a "$VK_PW" --no-auth-warning set k v
  [ "$output" = OK ]
  vk_cli "$c" -a "$VK_PW" --no-auth-warning save
  [ "$(vk_info "$c" server process_id -a "$VK_PW" --no-auth-warning)" = 1 ]
}
