#!/usr/bin/env bash
# Valkey helpers for tests/image/{valkey,bundle}.bats, on top of helpers.bash (load both: `load helpers; load valkey`).
#
# The official image's valkey-server runs without a config file, so protected mode is on: clients from other
# containers are refused unless a password is set. Tests that connect across containers therefore set
# --requirepass/--masterauth (VK_PW), as a deployment would; single-container tests use valkey-cli inside the
# container (loopback).

VK_PW=${VK_PW:-vk-test-pw}

# vk_cli <container> [valkey-cli args...]: valkey-cli inside the container (no shell needed: works on distroless too).
vk_cli() {
  local c=$1
  shift
  ps_docker exec "$c" valkey-cli "$@"
}

# vk_ping <container> [valkey-cli args...]: 0 when the server answers PONG.
vk_ping() {
  local out
  out=$(vk_cli "$@" ping 2> /dev/null) || return 1
  [[ $out == PONG ]]
}

# vk_wait <container> [valkey-cli args...]: wait up to 60 s for PONG.
vk_wait() { ps_wait "${VK_WAIT:-60}" vk_ping "$@"; }

# vk_info <container> <section> <field> [valkey-cli args...]: one field of INFO <section>.
vk_info() {
  local c=$1 section=$2 field=$3
  shift 3
  vk_cli "$c" "$@" info "$section" | tr -d '\r' | sed -n "s/^$field://p"
}

# vk_ip <container>: the container's address on its (single) network.
vk_ip() { ps_docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$1"; }

# vk_shell <image> <script>: run a shell script in the image as its user (the entrypoint is bypassed).
vk_shell() {
  local image=$1 script=$2
  ps_run "$image" --entrypoint bash -- -c "$script"
}

# vk_config <image>: the image config fields the drop-in claim covers, one per line ("key value"); the environment as
# sorted variable names only (apko orders them by name; the values differ by version and are checked separately).
# The user is printed as a uid: apko always writes the numeric uid (998), the official Dockerfile the name, which is
# resolved in the image. SSL_CERT_FILE is left out: apko sets it in every image (docs/deviations.md; checked apart).
vk_config() {
  local user
  user=$(ps_docker image inspect -f '{{.Config.User}}' "$1") || return 1
  case $user in
    '' | *[!0-9]*) user=$(ps_run "$1" --user 0 --entrypoint id -- -u "$user") || return 1 ;;
  esac
  echo "user $user"
  ps_docker image inspect -f \
    'entrypoint {{json .Config.Entrypoint}}{{"\n"}}cmd {{json .Config.Cmd}}{{"\n"}}workdir {{.Config.WorkingDir}}{{"\n"}}volumes {{json .Config.Volumes}}' \
    "$1" || return 1
  ps_docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" | sed -n 's/^\([^=]*\)=.*/env \1/p' | grep -vx 'env SSL_CERT_FILE' |
    LC_ALL=C sort
}

# vk_version_fields <image>: `valkey-server --version` without the build id (it hashes the build host and time).
vk_version_fields() {
  ps_run "$1" --entrypoint valkey-server -- --version | tr ' ' '\n' | grep -E '^(v|sha|malloc|bits)=' | paste -sd' '
}

# vk_certs <dir>: a CA and one certificate for server and client use (CN localhost, any IP in the tests' networks is
# accepted because Valkey does not check host names), readable by every uid (test material only).
vk_certs() {
  local d=$1
  mkdir -p "$d"
  openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=vk-test-ca \
    -keyout "$d/ca.key" -out "$d/ca.crt" 2> /dev/null || return 1
  openssl req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout "$d/vk.key" -out "$d/vk.csr" 2> /dev/null || return 1
  printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth,clientAuth\n' > "$d/ext.cnf"
  openssl x509 -req -in "$d/vk.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial -days 2 \
    -extfile "$d/ext.cnf" -out "$d/vk.crt" 2> /dev/null || return 1
  chmod 0755 "$d"
  chmod 0644 "$d"/*
}

# VK_TLS_ARGS: server TLS options for certificates mounted at /tls (vk_certs); VK_TLS_CLI: the matching client options.
# shellcheck disable=SC2034 # used by the .bats suites that load this file
VK_TLS_ARGS=(--tls-cert-file /tls/vk.crt --tls-key-file /tls/vk.key --tls-ca-cert-file /tls/ca.crt)
# shellcheck disable=SC2034
VK_TLS_CLI=(--tls --cert /tls/vk.crt --key /tls/vk.key --cacert /tls/ca.crt)
