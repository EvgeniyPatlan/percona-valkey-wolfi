#!/usr/bin/env bats
# Percona Valkey bundle image (percona-valkey-bundle) against the official percona/valkey-bundle: the image config, the
# modules the entrypoint loads (MODULE LIST), each module answering a command (JSON, Bloom, Search with a vector and a
# tag field, LDAP authentication against an OpenLDAP server, the audit log), a config file that loads a module itself,
# the root start, persistence of module data across a restart.
#
# Environment: BUNDLE_IMAGE (default $REGISTRY/percona-valkey-bundle:<bundle_version>). Docker only; the OpenLDAP
# server is the image pinned in versions/tools.yaml (openldap).

setup_file() {
  load helpers
  ps_pull_images "${BUNDLE_IMAGE:-$REGISTRY/percona-valkey-bundle:$(pin bundle_version)}" "$(pin official_bundle_image)" \
    "$(ps_tool_image openldap)"
}

setup() {
  load helpers
  load valkey
  BUNDLE_IMAGE=${BUNDLE_IMAGE:-$REGISTRY/percona-valkey-bundle:$(pin bundle_version)}
  OFFICIAL=$(pin official_bundle_image)
  UID_=$(pin valkey_uid)
}

teardown() {
  ps_cleanup
}

# modules <container> [cli args...]: "name version" of every loaded module, sorted
modules() {
  local c=$1
  shift
  vk_cli "$c" "$@" module list | tr -d '\r' | awk '$0 == "name" {getline n} $0 == "ver" {getline v; print n, v}' | sort
}

@test "image config as the official one: user, entrypoint, cmd, workdir, volume, environment names" {
  vk_config "$OFFICIAL" > "$BATS_TEST_TMPDIR/official"
  vk_config "$BUNDLE_IMAGE" > "$BATS_TEST_TMPDIR/wolfi"
  diff "$BATS_TEST_TMPDIR/official" "$BATS_TEST_TMPDIR/wolfi"
}

@test "MODULE LIST: the official bundle's modules (official_bundle_modules), each loaded once" {
  want=$(pin official_bundle_modules)
  n=0
  for img in "$OFFICIAL" "$BUNDLE_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "mods$n" "$img")
    vk_wait "$c"
    modules "$c" | awk '{print $1}' > "$BATS_TEST_TMPDIR/mods$n"
    modules "$c"
  done
  [ "$(paste -sd' ' "$BATS_TEST_TMPDIR/mods1")" = "$want" ]
  diff "$BATS_TEST_TMPDIR/mods1" "$BATS_TEST_TMPDIR/mods2"
  # one copy of each: /usr/lib64 is /usr/lib on Wolfi, the entrypoint scans it once
  [ "$(wc -l < "$BATS_TEST_TMPDIR/mods2")" = "$(wc -w <<< "$want")" ]
}

@test "modules answer: JSON.SET/GET, BF.ADD/EXISTS, FT.CREATE + FT.SEARCH (vector and tag)" {
  n=0
  for img in "$OFFICIAL" "$BUNDLE_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "cmd$n" "$img")
    vk_wait "$c"
    [ "$(vk_cli "$c" JSON.SET doc '$' '{"a":[1,{"b":"c"}]}')" = OK ]
    [ "$(vk_cli "$c" JSON.GET doc '$.a[1].b')" = '["c"]' ]
    [ "$(vk_cli "$c" BF.ADD f x)" = 1 ]
    [ "$(vk_cli "$c" BF.EXISTS f x)" = 1 ]
    [ "$(vk_cli "$c" BF.EXISTS f y)" = 0 ]
    [ "$(vk_cli "$c" FT.CREATE idx ON HASH PREFIX 1 doc: SCHEMA tag TAG vec VECTOR HNSW 6 TYPE FLOAT32 DIM 2 \
      DISTANCE_METRIC L2)" = OK ]
    printf 'HSET doc:1 tag red vec "\\x00\\x00\\x80\\x3f\\x00\\x00\\x00\\x00"\n' | ps_docker exec -i "$c" valkey-cli
    # shellcheck disable=SC2016 # $q is the query parameter, for the server
    q='FT.SEARCH idx "@tag:{red}=>[KNN 1 @vec $q]" PARAMS 2 q "\x00\x00\x80\x3f\x00\x00\x00\x00" DIALECT 2'
    ps_wait 30 sh -c "printf '%s\n' '$q' | ${DOCKER:-docker} exec -i $c valkey-cli | grep -q doc:1"
  done
}

@test "LDAP: AUTH of a Valkey user against an OpenLDAP server (bind mode), a wrong password refused" {
  net=$(ps_network ldap)
  l=$(ps_run_d ldap "$(ps_tool_image openldap)" --network "$net" -e LDAP_ORGANISATION=valkey -e LDAP_DOMAIN=valkey.io \
    -e LDAP_ADMIN_PASSWORD=ldap-admin-pw)
  ps_wait 60 ps_docker exec "$l" ldapsearch -x -H ldap://localhost -b dc=valkey,dc=io -D cn=admin,dc=valkey,dc=io \
    -w ldap-admin-pw
  n=0
  for img in "$OFFICIAL" "$BUNDLE_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "ldapc$n" "$img" --network "$net")
    vk_wait "$c"
    vk_cli "$c" config set ldap.servers "ldap://$l:389"
    vk_cli "$c" config set ldap.bind_dn_suffix ",dc=valkey,dc=io"
    # the user must exist in Valkey (its ACL rules); the password is LDAP's
    vk_cli "$c" acl setuser admin on '~*' '&*' +@all
    # the module connects to the server in the background after `config set ldap.servers`: wait for the first
    # successful bind. ACL WHOAMI, not PING: valkey-cli reports a failed AUTH on stderr and still runs the command
    # as the default user
    ps_wait 30 ldap_whoami "$c" ldap-admin-pw
    run ldap_whoami "$c" wrong
    [ "$status" -ne 0 ]
  done
}

# ldap_whoami <container> <password>: 0 when AUTH as admin with <password> succeeds (the connection is admin's)
ldap_whoami() {
  [[ $(vk_cli "$1" --user admin --pass "$2" --no-auth-warning acl whoami 2> /dev/null) == admin ]]
}

@test "audit: the module writes the audit log it is configured for" {
  c=$(ps_run_d audit "$BUNDLE_IMAGE")
  vk_wait "$c"
  vk_cli "$c" config get 'audit.*'
  vk_cli "$c" config set audit.protocol "file /data/audit.log"
  vk_cli "$c" config set audit.enabled yes
  vk_cli "$c" set audited 1 > /dev/null
  ps_wait 20 ps_docker exec "$c" test -s /data/audit.log
  ps_docker exec "$c" cat /data/audit.log
}

@test "entrypoint: a config that loads a module itself (rpm path), VALKEY_PASSWORD, root start" {
  printf 'loadmodule /usr/lib64/valkey/modules/libjson.so\nport 7002\n' > "$BATS_TEST_TMPDIR/m.conf"
  chmod 0644 "$BATS_TEST_TMPDIR/m.conf"
  n=0
  for img in "$OFFICIAL" "$BUNDLE_IMAGE"; do
    n=$((n + 1))
    c=$(ps_run_d "conf$n" "$img" -v "$BATS_TEST_TMPDIR/m.conf:/etc/m.conf:ro" -- /etc/m.conf)
    vk_wait "$c" -p 7002
    [ "$(modules "$c" -p 7002 | grep -c '^json ')" = 1 ]
    c=$(ps_run_d "pw$n" "$img" --user 0 -e VALKEY_PASSWORD=secret)
    vk_wait "$c" -a secret --no-auth-warning
    [ "$(ps_docker exec "$c" sh -c 'grep ^Uid: /proc/1/status' | awk '{print $2}')" = "$UID_" ]
    modules "$c" -a secret --no-auth-warning | grep -q '^search '
  done
}

@test "module data persists across a restart (RDB with JSON and Bloom types)" {
  vol=$(ps_volume bdata)
  c=$(ps_run_d persist "$BUNDLE_IMAGE" -v "$vol:/data")
  vk_wait "$c"
  vk_cli "$c" JSON.SET kept '$' '{"x":1}' > /dev/null
  vk_cli "$c" BF.ADD keptf a > /dev/null
  vk_cli "$c" save
  ps_docker restart "$c" > /dev/null
  vk_wait "$c"
  [ "$(vk_cli "$c" JSON.GET kept '$.x')" = '[1]' ]
  [ "$(vk_cli "$c" BF.EXISTS keptf a)" = 1 ]
}
