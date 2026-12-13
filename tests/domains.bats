#!/usr/bin/env bats
# Local domains: names per environment, proxy config, /etc/hosts managed block. No Docker needed.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export AEMCTL_ROOT="$ROOT"
  export AEMCTL_ENVS_DIR="$BATS_TEST_TMPDIR/envs"
  export AEMCTL_BUILD_DIR="$BATS_TEST_TMPDIR/build"
  export AEMCTL_NO_CONTAINER_PORTS=1 AEMCTL_LISTEN_CMD=true
  export AEMCTL_TLS_DIR="$BATS_TEST_TMPDIR/tls" AEMCTL_SECRETS_DIR="$BATS_TEST_TMPDIR/secrets"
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

@test "Traefik routes each name over https to its container and keeps the Host header" {
  mkenv dev true
  run domains_traefik_conf "$(domains_routes)"
  [ "$status" -eq 0 ]
  [[ "$output" == *'rule: "Host(`author.dev.local`)"'* ]]
  [[ "$output" == *'- url: "http://aem-dev-author:4502"'* ]]
  [[ "$output" == *"passHostHeader: true"* ]]
  [[ "$output" == *"entryPoints: [websecure]"* ]]
  [[ "$output" == *"service: api@internal"* ]]     # traefik.local dashboard
  [[ "$output" == *"certFile: /certs/local.crt"* ]]
  # Valid YAML with the expected routers.
  if command -v python3 >/dev/null && python3 -c 'import yaml' 2>/dev/null; then
    python3 -c 'import sys, yaml; d = yaml.safe_load(sys.stdin); assert "author-dev-local" in d["http"]["routers"]' <<<"$output"
  fi
}

@test "lab.local reaches the web UI only with the secret header, and only when it runs" {
  mkenv dev true
  run domains_routes
  [[ "$output" == *"lab.local ui-off"* ]]
  run domains_traefik_conf "$(domains_routes)"
  [[ "$output" != *"Host(\`lab.local\`)"* ]]
  [[ "$output" != *"X-Aemctl-Proxy"* ]]
  [ "$(route_label lab.local ui-off)" = "AEM Local Lab - not running (./aemctl ui start)" ]
  lab_target() { echo "aem-sdk-ui:9001"; }
  run domains_traefik_conf "$(domains_routes)"
  [[ "$output" == *'rule: "Host(`lab.local`)"'* ]]
  [[ "$output" == *"middlewares: [lab-proxy-secret]"* ]]
  [[ "$output" == *"X-Aemctl-Proxy: \"$(cat "$AEMCTL_SECRETS_DIR/ui-proxy-secret")\""* ]]
  [[ "$output" == *'- url: "http://aem-sdk-ui:9001"'* ]]
  [ "$(wc -c < "$AEMCTL_SECRETS_DIR/ui-proxy-secret" | tr -d ' ')" = 64 ]
  [ "$(stat -f %Lp "$AEMCTL_SECRETS_DIR/ui-proxy-secret" 2>/dev/null || stat -c %a "$AEMCTL_SECRETS_DIR/ui-proxy-secret")" = 600 ]
  [ "$(route_label lab.local aem-sdk-ui:9001)" = "AEM Local Lab (web UI)" ]
}

@test "local CA is limited to .local names and signs one certificate for all names" {
  command -v openssl >/dev/null || skip "openssl not installed"
  tls_leaf_ensure author.dev.local dev.local traefik.local
  [ "$(stat -f %Lp "$AEMCTL_TLS_DIR/ca.key" 2>/dev/null || stat -c %a "$AEMCTL_TLS_DIR/ca.key")" = 600 ]
  [ "$(stat -f %Lp "$AEMCTL_TLS_DIR/leaf/local.key" 2>/dev/null || stat -c %a "$AEMCTL_TLS_DIR/leaf/local.key")" = 600 ]
  openssl x509 -in "$AEMCTL_TLS_DIR/ca.crt" -noout -text | grep -A2 "Name Constraints" | grep -q "DNS:local"
  openssl verify -CAfile "$AEMCTL_TLS_DIR/ca.crt" "$AEMCTL_TLS_DIR/leaf/local.crt"
  openssl x509 -in "$AEMCTL_TLS_DIR/leaf/local.crt" -noout -text | grep -q "DNS:author.dev.local, DNS:dev.local, DNS:traefik.local"
  # Same names: kept. New names: renewed by the same CA.
  local before; before="$(openssl x509 -in "$AEMCTL_TLS_DIR/leaf/local.crt" -noout -serial)"
  tls_leaf_ensure dev.local traefik.local author.dev.local
  [ "$(openssl x509 -in "$AEMCTL_TLS_DIR/leaf/local.crt" -noout -serial)" = "$before" ]
  tls_leaf_ensure author.dev.local dev.local traefik.local qa.local
  [ "$(openssl x509 -in "$AEMCTL_TLS_DIR/leaf/local.crt" -noout -serial)" != "$before" ]
  openssl x509 -in "$AEMCTL_TLS_DIR/leaf/local.crt" -noout -text | grep -q "DNS:qa.local"
  # A certificate for a name outside .local is refused by the CA's name constraint.
  printf 'subjectAltName = DNS:www.example.com\n' > "$BATS_TEST_TMPDIR/bad.ext"
  openssl req -new -newkey rsa:2048 -nodes -keyout "$BATS_TEST_TMPDIR/bad.key" -out "$BATS_TEST_TMPDIR/bad.csr" -subj /CN=www.example.com 2>/dev/null
  openssl x509 -req -in "$BATS_TEST_TMPDIR/bad.csr" -CA "$AEMCTL_TLS_DIR/ca.crt" -CAkey "$AEMCTL_TLS_DIR/ca.key" \
    -set_serial 7 -days 1 -extfile "$BATS_TEST_TMPDIR/bad.ext" -out "$BATS_TEST_TMPDIR/bad.crt" 2>/dev/null
  ! openssl verify -CAfile "$AEMCTL_TLS_DIR/ca.crt" "$BATS_TEST_TMPDIR/bad.crt" 2>/dev/null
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
  echo 8443 > "$(proxy_dir)/https-port"
  run domains_status_json
  [ "$(jq -r '.names[] | select(.host == "author.dev.local") | .url' <<<"$output")" = "https://author.dev.local:8443" ]
  [ "$(jq -r '.names[] | select(.host == "traefik.local") | .target' <<<"$output")" = "Traefik dashboard" ]
  [ "$(jq -r '.https.trust_command' <<<"$output")" = "./aemctl domains trust" ]
  [ "$(jq -r '.hosts_in_sync' <<<"$output")" = false ]
}

@test "logs.local is a stable name, routed only when log analysis exists" {
  mkenv dev true
  run domains_routes
  [[ "$output" == *"logs.local logs-off"* ]]
  run domains_traefik_conf "$(domains_routes)"
  [[ "$output" != *'Host(`logs.local`)'* ]]
  . "$ROOT/scripts/lib/logging.sh"
  DOCKER=true
  ctr_state() { echo running; }
  lab_target() { echo ui-off; }
  run domains_routes
  [[ "$output" == *"logs.local aem-grafana:3000"* ]]
  run domains_traefik_conf "$(domains_routes)"
  [[ "$output" == *'rule: "Host(`logs.local`)"'* ]]
  [[ "$output" == *'- url: "http://aem-grafana:3000"'* ]]
  [ "$(route_label logs.local aem-grafana:3000)" = "Log analysis (Grafana)" ]
}
