#!/usr/bin/env bash
# Log analysis for all environments: Grafana (UI) + Loki (store) + Alloy (collector).
#
#   ./aemctl logging on [--port 3300] [--retention 7d]   start (first time: pulls the images)
#   ./aemctl logging off                                 stop; logs are kept
#   ./aemctl logging delete                              remove the containers and the stored logs
#   ./aemctl logging status [--json]
#
# UI: https://logs.local with local domains on, else http://localhost:3300 (loopback only).
# Alloy reads every *.log of each environment's author and publish log volume (mounted read-only;
# the Alloy container is recreated when environments are created or destroyed) and the dispatcher
# output through Docker. Every line is labelled env, instance, file and (when found) level.
# Config files: docker/logging/.

LOG_NETWORK="${AEMCTL_LOG_NETWORK:-aem-logging}"
LOKI_CTR="aem-loki"
ALLOY_CTR="aem-alloy"
GRAFANA_CTR="aem-grafana"
LOKI_IMAGE="${AEMCTL_LOKI_IMAGE:-grafana/loki:3.3.2}"
ALLOY_IMAGE="${AEMCTL_ALLOY_IMAGE:-grafana/alloy:v1.5.1}"
GRAFANA_IMAGE="${AEMCTL_GRAFANA_IMAGE:-grafana/grafana-oss:11.4.0}"

logging_dir() { echo "$BUILD_DIR/logging"; }
logging_enabled() { [ -f "$(logging_dir)/enabled" ]; }
logging_port() { cat "$(logging_dir)/port" 2>/dev/null || echo 3300; }
logging_retention() { cat "$(logging_dir)/retention" 2>/dev/null || echo 7d; }
logging_exists() { [ -n "${DOCKER:-}" ] && [ "$(ctr_state "$GRAFANA_CTR")" != missing ]; }
logging_running() { [ -n "${DOCKER:-}" ] && [ "$(ctr_state "$GRAFANA_CTR")" = running ]; }

logging_url() {
  if declare -F domains_enabled >/dev/null && domains_enabled; then domains_url "logs.$DOMAIN_SUFFIX"
  else echo "http://localhost:$(logging_port)"; fi
}

logging_admin_password() {
  local f; f="$(secrets_dir)/grafana-admin-password"
  if [ ! -s "$f" ]; then
    mkdir -p "$(secrets_dir)"; chmod 700 "$(secrets_dir)"
    od -An -tx1 -N12 /dev/urandom | tr -d ' \n' > "$f"
    # Readable by Grafana in its container (uid 472); the .secrets folder itself stays 700.
    chmod 644 "$f"
  fi
  cat "$f"
}

# logging_sources [EXCLUDE]: "env instance volume" for every author/publish log volume.
logging_sources() {
  local n inst vol
  for n in $(registry_names); do
    [ "$n" != "${1:-}" ] || continue
    for inst in author publish; do
      vol="aem-$n-$inst-logs"
      $DOCKER volume inspect "$vol" >/dev/null 2>&1 && echo "$n $inst $vol"
    done
  done
  return 0
}

_logging_pull() {
  local img
  for img in "$LOKI_IMAGE" "$ALLOY_IMAGE" "$GRAFANA_IMAGE"; do
    $DOCKER image inspect "$img" >/dev/null 2>&1 && continue
    log "Pulling $img"
    $DOCKER pull -q "$img" >/dev/null || die "Could not pull $img"
  done
}

_logging_start_loki() {
  local want
  want="$LOKI_IMAGE|$(logging_retention)"
  if [ "$(ctr_state "$LOKI_CTR")" != missing ] && \
     [ "$($DOCKER inspect --format '{{index .Config.Labels "aemctl.config"}}' "$LOKI_CTR" 2>/dev/null)" != "$want" ]; then
    $DOCKER rm -f "$LOKI_CTR" >/dev/null
  fi
  if [ "$(ctr_state "$LOKI_CTR")" = missing ]; then
    local ret; ret="$(logging_retention)"
    $DOCKER run -d --name "$LOKI_CTR" --restart unless-stopped --network "$LOG_NETWORK" \
      --security-opt label=disable --label "aemctl.config=$want" \
      -v aem-loki-data:/loki \
      -v "$AEMCTL_ROOT/docker/logging/loki.yml:/etc/loki/config.yml:ro" \
      -e LOKI_RETENTION="$ret" \
      "$LOKI_IMAGE" -config.file=/etc/loki/config.yml -config.expand-env=true >/dev/null \
      || die "Could not start Loki"
  else
    $DOCKER start "$LOKI_CTR" >/dev/null
  fi
}

_logging_start_grafana() {
  local port root want
  port="$(logging_port)"; root="$(logging_url)/"
  want="$GRAFANA_IMAGE|$port|$root"
  logging_admin_password >/dev/null
  if [ "$(ctr_state "$GRAFANA_CTR")" != missing ] && \
     [ "$($DOCKER inspect --format '{{index .Config.Labels "aemctl.config"}}' "$GRAFANA_CTR" 2>/dev/null)" != "$want" ]; then
    $DOCKER rm -f "$GRAFANA_CTR" >/dev/null
  fi
  if [ "$(ctr_state "$GRAFANA_CTR")" = missing ]; then
    # Anyone who opens it (on this computer) can search logs (Viewer + Explore); changes need the
    # admin login. No calls home, no plugin downloads.
    $DOCKER run -d --name "$GRAFANA_CTR" --restart unless-stopped --network "$LOG_NETWORK" \
      --security-opt label=disable --label "aemctl.config=$want" \
      -p "127.0.0.1:$port:3000" \
      -v aem-grafana-data:/var/lib/grafana \
      -v "$AEMCTL_ROOT/docker/logging/grafana/provisioning:/etc/grafana/provisioning:ro" \
      -v "$AEMCTL_ROOT/docker/logging/grafana/dashboards:/etc/grafana/dashboards:ro" \
      -v "$(secrets_dir)/grafana-admin-password:/run/secrets/grafana-admin-password:ro" \
      -e GF_SERVER_ROOT_URL="$root" \
      -e GF_SECURITY_ADMIN_USER=admin \
      -e GF_SECURITY_ADMIN_PASSWORD__FILE=/run/secrets/grafana-admin-password \
      -e GF_AUTH_ANONYMOUS_ENABLED=true -e GF_AUTH_ANONYMOUS_ORG_ROLE=Viewer \
      -e GF_USERS_VIEWERS_CAN_EDIT=true \
      -e GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=/etc/grafana/dashboards/aem-logs.json \
      -e GF_ANALYTICS_REPORTING_ENABLED=false -e GF_ANALYTICS_CHECK_FOR_UPDATES=false \
      -e GF_ANALYTICS_CHECK_FOR_PLUGIN_UPDATES=false -e GF_NEWS_NEWS_FEED_ENABLED=false \
      -e GF_PLUGINS_PREINSTALL_DISABLED=true \
      "$GRAFANA_IMAGE" >/dev/null \
      || die "Could not start Grafana. Is port $port in use? Try: ./aemctl logging on --port 3301"
  else
    $DOCKER start "$GRAFANA_CTR" >/dev/null
  fi
}

# _logging_start_alloy [EXCLUDE]: (re)create the collector when the set of log volumes changed.
_logging_start_alloy() {
  local sources want n inst vol
  sources="$(logging_sources "${1:-}")"
  want="$ALLOY_IMAGE|$(printf '%s' "$sources" | awk '{print $3}' | paste -sd, -)"
  if [ "$(ctr_state "$ALLOY_CTR")" != missing ]; then
    if [ "$($DOCKER inspect --format '{{index .Config.Labels "aemctl.config"}}' "$ALLOY_CTR" 2>/dev/null)" = "$want" ]; then
      [ "$(ctr_state "$ALLOY_CTR")" = running ] || $DOCKER start "$ALLOY_CTR" >/dev/null
      return 0
    fi
    $DOCKER rm -f "$ALLOY_CTR" >/dev/null
  fi
  set -- --name "$ALLOY_CTR" --restart unless-stopped -d --network "$LOG_NETWORK" \
    --security-opt label=disable --label "aemctl.config=$want" \
    -v aem-alloy-data:/var/lib/alloy/data \
    -v "$AEMCTL_ROOT/docker/logging/config.alloy:/etc/alloy/config.alloy:ro" \
    -v /var/run/docker.sock:/var/run/docker.sock:ro
  while read -r n inst vol; do
    [ -n "$n" ] || continue
    set -- "$@" -v "$vol:/logs/$n/$inst:ro"
  done <<<"$sources"
  $DOCKER run "$@" "$ALLOY_IMAGE" run --storage.path=/var/lib/alloy/data --disable-reporting \
    /etc/alloy/config.alloy >/dev/null || die "Could not start the log collector (Alloy)"
}

logging_up() {
  local d; d="$(logging_dir)"
  mkdir -p "$d"; touch "$d/enabled"
  $DOCKER network inspect "$LOG_NETWORK" >/dev/null 2>&1 \
    || $DOCKER network create --label aemctl=logging "$LOG_NETWORK" >/dev/null || die "Could not create network $LOG_NETWORK"
  _logging_pull
  log "Starting log analysis: Loki, Grafana and the Alloy collector (retention $(logging_retention))"
  _logging_start_loki
  _logging_start_grafana
  _logging_start_alloy
  domains_refresh --quiet
  local _i
  for _i in $(seq 1 60); do
    $DOCKER exec "$GRAFANA_CTR" wget -qO- http://127.0.0.1:3000/api/health >/dev/null 2>&1 && break
    sleep 2
  done
  ok "Log analysis: $(logging_url)   (search: dashboard 'AEM logs' or Explore; admin login: ./aemctl logging password)"
  if declare -F domains_enabled >/dev/null && domains_enabled && ! domains_hosts_in_sync; then
    warn "Add logs.$DOMAIN_SUFFIX to /etc/hosts once: ./aemctl domains sync"
  fi
}

# logging_refresh [--exclude NAME]: called when environments are created/started/destroyed.
logging_refresh() {
  local ex=""
  [ "${1:-}" != --exclude ] || ex="${2:-}"
  if logging_enabled && [ "$(ctr_state "$LOKI_CTR")" = running ]; then
    _logging_start_alloy "$ex"
  elif [ -n "$ex" ] && [ "$(ctr_state "$ALLOY_CTR")" != missing ] && \
       $DOCKER inspect --format '{{index .Config.Labels "aemctl.config"}}' "$ALLOY_CTR" 2>/dev/null | grep -q "aem-$ex-"; then
    # Stopped collector still holding the volumes of an environment being destroyed.
    $DOCKER rm -f "$ALLOY_CTR" >/dev/null 2>&1 || true
  fi
}

logging_status_json() {
  local sources
  sources="$(logging_sources)"
  jq -n --argjson on "$(logging_enabled && echo true || echo false)" \
    --arg loki "$(ctr_state "$LOKI_CTR")" --arg grafana "$(ctr_state "$GRAFANA_CTR")" --arg alloy "$(ctr_state "$ALLOY_CTR")" \
    --arg url "$(logging_url)" --arg local "http://localhost:$(logging_port)" --arg retention "$(logging_retention)" \
    --arg sources "$sources" '
    {enabled: $on, containers: {loki: $loki, grafana: $grafana, alloy: $alloy},
     state: (if $grafana == "missing" then "missing"
             elif ($loki == "running" and $grafana == "running" and $alloy == "running") then "running"
             else "stopped" end),
     url: $url, local_url: $local, retention: $retention,
     dashboard: ($url + "/d/aem-logs/aem-logs"),
     sources: [$sources | split("\n")[] | select(length > 0) | split(" ") | {env: .[0], instance: .[1]}]}'
}

cmd_logging() {
  local sub="${1:-status}"; shift || true
  detect_runtime
  case "$sub" in
    on|up|start)
      mkdir -p "$(logging_dir)"
      while [ $# -gt 0 ]; do
        case "$1" in
          --port) echo "${2:-}" | grep -Eq '^[0-9]+$' || die "--port needs a number"
                  echo "$2" > "$(logging_dir)/port"; shift 2 ;;
          --retention) echo "${2:-}" | grep -Eq '^[0-9]+[hdw]$' || die "--retention needs e.g. 24h, 7d or 4w"
                  echo "$2" > "$(logging_dir)/retention"; shift 2 ;;
          *) die "Unknown option for logging on: $1" ;;
        esac
      done
      logging_up ;;
    off|stop)
      rm -f "$(logging_dir)/enabled"
      $DOCKER stop "$ALLOY_CTR" "$GRAFANA_CTR" "$LOKI_CTR" >/dev/null 2>&1 || true
      ok "Log analysis stopped (logs kept; start again: ./aemctl logging on)" ;;
    delete)
      rm -f "$(logging_dir)/enabled"
      $DOCKER rm -f "$ALLOY_CTR" "$GRAFANA_CTR" "$LOKI_CTR" >/dev/null 2>&1 || true
      $DOCKER volume rm aem-loki-data aem-grafana-data aem-alloy-data >/dev/null 2>&1 || true
      $DOCKER network rm "$LOG_NETWORK" >/dev/null 2>&1 || true
      domains_refresh --quiet
      ok "Log analysis removed (containers and stored logs). AEM's own log files are not touched." ;;
    password) logging_admin_password; echo ;;
    status)
      if [ "${1:-}" = --json ]; then logging_status_json; return; fi
      logging_status_json | jq -r '"Log analysis: \(.state)   \(.url)   retention \(.retention)",
        (.containers | to_entries[] | "  \(.key): \(.value)"),
        "  sources: \([.sources[] | "\(.env)/\(.instance)"] | join(", ")) + dispatcher output"' ;;
    *) die "Usage: ./aemctl logging on [--port 3300] [--retention 7d] | off | delete | status [--json] | password" ;;
  esac
}
