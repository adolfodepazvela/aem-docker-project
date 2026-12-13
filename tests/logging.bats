#!/usr/bin/env bats
# Log analysis: sources, settings and the collector config. No Docker needed.

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  export AEMCTL_ROOT="$ROOT"
  export AEMCTL_ENVS_DIR="$BATS_TEST_TMPDIR/envs" AEMCTL_BUILD_DIR="$BATS_TEST_TMPDIR/build"
  export AEMCTL_SECRETS_DIR="$BATS_TEST_TMPDIR/secrets"
  export AEMCTL_NO_CONTAINER_PORTS=1 AEMCTL_LISTEN_CMD=true
  # shellcheck source=/dev/null
  . "$ROOT/scripts/lib/common.sh"
  . "$ROOT/scripts/lib/registry.sh"
  . "$ROOT/scripts/lib/health.sh"
  . "$ROOT/scripts/lib/domains.sh"
  . "$ROOT/scripts/lib/logging.sh"
  mkdir -p "$ENVS_DIR"
  registry_names() { printf 'dev\nqa\n'; }
}

@test "sources are the author/publish log volumes that exist, minus an excluded environment" {
  DOCKER=fake_docker
  fake_docker() { [ "$1 $2" = "volume inspect" ] && [ "$3" != aem-qa-publish-logs ]; }
  run logging_sources
  [ "$output" = "$(printf 'dev author aem-dev-author-logs\ndev publish aem-dev-publish-logs\nqa author aem-qa-author-logs')" ]
  run logging_sources dev
  [ "$output" = "qa author aem-qa-author-logs" ]
}

@test "settings: default port and retention, URL follows local domains" {
  [ "$(logging_port)" = 3300 ]
  [ "$(logging_retention)" = 7d ]
  [ "$(logging_url)" = "http://localhost:3300" ]
  mkdir -p "$(proxy_dir)"; touch "$(proxy_dir)/enabled"
  [ "$(logging_url)" = "https://logs.local" ]
}

@test "admin password is generated once, in the secrets folder" {
  p1="$(logging_admin_password)"; p2="$(logging_admin_password)"
  [ "${#p1}" = 24 ] && [ "$p1" = "$p2" ]
  [ "$(stat -f %Lp "$AEMCTL_SECRETS_DIR" 2>/dev/null || stat -c %a "$AEMCTL_SECRETS_DIR")" = 700 ]
}

@test "collector reads every AEM log file and the dispatcher output, with env/instance/file labels" {
  c="$ROOT/docker/logging/config.alloy"
  grep -q '"__path__" *= "/logs/\*/\*/\*.log"' "$c"
  grep -q 'regex *= "/logs/(\[^/\]+)/(\[^/\]+)/(.+)"' "$c"
  grep -q 'regex *= "/aem-(.+)-dispatcher"' "$c"
  grep -q 'firstline' "$c"
  python3 -m json.tool "$ROOT/docker/logging/grafana/dashboards/aem-logs.json" >/dev/null
  grep -q 'retention_period: ${LOKI_RETENTION:-7d}' "$ROOT/docker/logging/loki.yml"
}
