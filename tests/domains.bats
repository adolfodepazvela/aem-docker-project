#!/usr/bin/env bats
# Local domains: names per environment, proxy config, /etc/hosts managed block. No Docker needed.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export AEMCTL_ROOT="$ROOT"
  export AEMCTL_ENVS_DIR="$BATS_TEST_TMPDIR/envs"
  export AEMCTL_BUILD_DIR="$BATS_TEST_TMPDIR/build"
  export AEMCTL_NO_CONTAINER_PORTS=1 AEMCTL_LISTEN_CMD=true
  unset DOCKER AEMCTL_IN_CONTAINER AEMCTL_HOSTS_FILE_RO
  # shellcheck source=/dev/null
  . "$ROOT/scripts/lib/common.sh"
  . "$ROOT/scripts/lib/ports.sh"
  . "$ROOT/scripts/lib/registry.sh"
  . "$ROOT/scripts/lib/health.sh"
  . "$ROOT/scripts/lib/domains.sh"
  env_get() { sed -nE "s/^$2=\"?([^\"]*)\"?$/\1/p" "$ENVS_DIR/$1/.env" | tail -n1; }
  HOSTS_FILE="$BATS_TEST_TMPDIR/hosts"
  printf '127.0.0.1 localhost\n::1 localhost\n10.0.0.5 nas.home\n' > "$HOSTS_FILE"
}

mkenv() {  # mkenv NAME DISPATCHER(true|false)
  registry_allocate "$1" 1.0 >/dev/null
  mkdir -p "$ENVS_DIR/$1"
  printf 'ENV_NAME=%s\nDISPATCHER_ENABLED=%s\n' "$1" "$2" > "$ENVS_DIR/$1/.env"
}

@test "each environment gets author, publish and (with a dispatcher) a site name" {
  mkenv dev true
  mkenv qa false
  run domains_routes
  [ "$status" -eq 0 ]
  [[ "$output" == *"author.dev.local aem-dev-author:4502"* ]]
  [[ "$output" == *"publish.dev.local aem-dev-publish:4503"* ]]
  [[ "$output" == *"dev.local aem-dev-dispatcher:80"* ]]
  [[ "$output" == *"author.qa.local aem-qa-author:4502"* ]]
  [[ "$output" != *" aem-qa-dispatcher"* ]]
}

@test "proxy config routes each name and keeps the Host header" {
  mkenv dev true
  run domains_nginx_conf "$(domains_routes)"
  [ "$status" -eq 0 ]
  [[ "$output" == *"server_name author.dev.local;"* ]]
  [[ "$output" == *'set $upstream aem-dev-author:4502;'* ]]
  [[ "$output" == *'proxy_set_header Host $host;'* ]]
  [[ "$output" == *"resolver 127.0.0.11"* ]]
  [[ "$output" == *"listen 80 default_server;"* ]]
}

@test "hosts block is added, replaced and removed without touching other lines" {
  mkenv dev true
  mkdir -p "$(proxy_dir)"; touch "$(proxy_dir)/enabled"
  ! domains_hosts_in_sync
  run domains_hosts_sync
  [ "$status" -eq 0 ]
  grep -q '^127.0.0.1 author.dev.local$' "$HOSTS_FILE"
  grep -q '^::1 dev.local$' "$HOSTS_FILE"
  grep -q '^10.0.0.5 nas.home$' "$HOSTS_FILE"
  domains_hosts_in_sync
  # A second environment: the block is replaced, not duplicated.
  mkenv qa true
  ! domains_hosts_in_sync
  domains_hosts_sync >/dev/null
  [ "$(grep -c "$HOSTS_BEGIN" "$HOSTS_FILE")" -eq 1 ]
  grep -q '^127.0.0.1 qa.local$' "$HOSTS_FILE"
  # Turned off: the block goes away, the rest stays.
  rm "$(proxy_dir)/enabled"
  domains_hosts_sync >/dev/null
  ! grep -q 'aemctl domains' "$HOSTS_FILE"
  ! grep -q '\.local$' "$HOSTS_FILE"
  [ "$(cat "$HOSTS_FILE")" = "$(printf '127.0.0.1 localhost\n::1 localhost\n10.0.0.5 nas.home')" ]
}

@test "inside a container the hosts file is only checked, with the command to run" {
  mkenv dev true
  mkdir -p "$(proxy_dir)"; touch "$(proxy_dir)/enabled"
  cp "$HOSTS_FILE" "$BATS_TEST_TMPDIR/before"
  AEMCTL_IN_CONTAINER=1 AEMCTL_HOSTS_FILE_RO="$HOSTS_FILE" run domains_hosts_sync
  [ "$status" -eq 0 ]
  [[ "$output" == *"./aemctl domains sync"* ]]
  cmp -s "$HOSTS_FILE" "$BATS_TEST_TMPDIR/before"
}

@test "status json lists names and URLs" {
  mkenv dev true
  mkdir -p "$(proxy_dir)"; touch "$(proxy_dir)/enabled"; echo 8081 > "$(proxy_dir)/port"
  DOCKER=true
  detect_runtime() { :; }
  ctr_state() { echo running; }
  run domains_status_json
  [ "$status" -eq 0 ]
  [ "$(jq -r '.enabled' <<<"$output")" = true ]
  [ "$(jq -r '.names[] | select(.host == "author.dev.local") | .url' <<<"$output")" = "http://author.dev.local:8081" ]
  [ "$(jq -r '.hosts_in_sync' <<<"$output")" = false ]
}
