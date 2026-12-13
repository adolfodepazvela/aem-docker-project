#!/usr/bin/env bash
# Local domain names for the environments, over HTTPS: a shared Traefik load balancer, a local
# certificate authority and /etc/hosts entries.
#
#   https://author.<env>.local    -> author of <env>       (aem-<env>-author:4502)
#   https://publish.<env>.local   -> publish of <env>      (aem-<env>-publish:4503)
#   https://<env>.local           -> dispatcher of <env>   (aem-<env>-dispatcher:80)
#   https://gateway.openfaas.local -> the shared OpenFaaS gateway (when it is installed)
#   https://traefik.local         -> the Traefik dashboard (routes and their state)
#   https://lab.local             -> AEM Local Lab, the web UI (when it runs: ./aemctl ui start)
#   https://logs.local            -> Grafana log analysis (when on: ./aemctl logging on)
#
# The web UI is reached on a second listener on network aem-lab (Linux: the network's gateway
# address, the UI uses the host network there). Traefik adds a secret header the UI checks there
# (.secrets/ui-proxy-secret), so other containers that can reach that address cannot use the UI.
#
# Traefik (container aem-proxy) listens on 127.0.0.1:80 and :443 only; http redirects to https.
# It joins each environment's network and reads its routes from a file that aemctl rewrites on
# every change (create/start/destroy, OpenFaaS) and Traefik watches: no reloads, and Traefik does
# not need the Docker socket. A stopped container gives 502/503.
#
# HTTPS: aemctl keeps a local CA in .secrets/tls (key mode 600, never leaves this machine; its
# certificate is limited to *.local names by a name constraint) and signs one certificate for all
# the names, renewed when names change or it gets old. Trust the CA once: ./aemctl domains trust.
#
# /etc/hosts gets a managed block between markers (sudo once per change of names).

PROXY_CONTAINER="${AEMCTL_PROXY_CONTAINER:-aem-proxy}"
PROXY_IMAGE="${AEMCTL_PROXY_IMAGE:-traefik:v3.1}"
DOMAIN_SUFFIX="${AEMCTL_DOMAIN_SUFFIX:-local}"
HOSTS_FILE="${AEMCTL_HOSTS_FILE:-/etc/hosts}"
HOSTS_BEGIN="# >>> aemctl domains (managed by ./aemctl domains; do not edit) >>>"
HOSTS_END="# <<< aemctl domains <<<"
TLS_DAYS=397          # leaf certificate validity (browsers accept up to 398 days)
TLS_RENEW_DAYS=30     # renew when it expires sooner than this

proxy_dir() { echo "$BUILD_DIR/proxy"; }
LAB_NETWORK="${AEMCTL_LAB_NETWORK:-aem-lab}"
secrets_dir() { echo "${AEMCTL_SECRETS_DIR:-$AEMCTL_ROOT/.secrets}"; }
tls_dir() { echo "${AEMCTL_TLS_DIR:-$(secrets_dir)/tls}"; }
lab_host() { echo "lab.$DOMAIN_SUFFIX"; }

# ui_proxy_secret: the secret header value shared by Traefik and the web UI (created once).
ui_proxy_secret() {
  local f; f="$(secrets_dir)/ui-proxy-secret"
  if [ ! -s "$f" ]; then
    mkdir -p "$(secrets_dir)"; chmod 700 "$(secrets_dir)"
    ( umask 077; od -An -tx1 -N32 /dev/urandom | tr -d ' \n' > "$f" )
  fi
  cat "$f"
}

lab_network_ensure() {
  $DOCKER network inspect "$LAB_NETWORK" >/dev/null 2>&1 \
    || $DOCKER network create --label aemctl=lab "$LAB_NETWORK" >/dev/null || die "Could not create network $LAB_NETWORK"
}

# lab_target: where Traefik reaches the web UI ("host:port"), or "ui-off" when it is not running.
lab_target() {
  local t=""
  if [ -n "${DOCKER:-}" ] && [ "$(ctr_state "${UI_CONTAINER:-aem-sdk-ui}")" = running ]; then
    t="$($DOCKER inspect --format '{{index .Config.Labels "aemctl.ui.proxy"}}' "${UI_CONTAINER:-aem-sdk-ui}" 2>/dev/null)"
  fi
  echo "${t:-ui-off}"
}
proxy_port() { cat "$(proxy_dir)/port" 2>/dev/null || echo "${AEMCTL_PROXY_PORT:-80}"; }
proxy_https_port() { cat "$(proxy_dir)/https-port" 2>/dev/null || echo "${AEMCTL_PROXY_HTTPS_PORT:-443}"; }
domains_enabled() { [ -f "$(proxy_dir)/enabled" ]; }

# domains_routes: one "hostname target" line per name, for every environment (+ OpenFaaS, dashboard).
domains_routes() {
  local n
  for n in $(registry_names); do
    [ -f "$ENVS_DIR/$n/.env" ] || continue
    echo "author.$n.$DOMAIN_SUFFIX aem-$n-author:4502"
    echo "publish.$n.$DOMAIN_SUFFIX aem-$n-publish:4503"
    [ "$(env_get "$n" DISPATCHER_ENABLED)" != "true" ] || echo "$n.$DOMAIN_SUFFIX aem-$n-dispatcher:80"
  done
  if declare -F faas_exists >/dev/null && faas_exists; then
    echo "gateway.openfaas.$DOMAIN_SUFFIX $FAAS_NODE:$FAAS_NODEPORT"
  fi
  echo "traefik.$DOMAIN_SUFFIX dashboard"
  echo "$(lab_host) $(lab_target)"
  if declare -F logging_exists >/dev/null && logging_exists; then
    echo "logs.$DOMAIN_SUFFIX $GRAFANA_CTR:3000"
  else
    echo "logs.$DOMAIN_SUFFIX logs-off"
  fi
}

# route_label HOST TARGET: what a name leads to, for people.
route_label() {
  if [ "$2" = dashboard ]; then echo "Traefik dashboard"
  elif [ "$1" = "$(lab_host)" ]; then
    if [ "$2" = ui-off ]; then echo "AEM Local Lab - not running (./aemctl ui start)"; else echo "AEM Local Lab (web UI)"; fi
  elif [ "$1" = "logs.$DOMAIN_SUFFIX" ]; then
    if [ "$2" = logs-off ]; then echo "Log analysis - off (./aemctl logging on)"; else echo "Log analysis (Grafana)"; fi
  else echo "$2"; fi
}

domains_url() {  # domains_url HOST -> https://HOST[:port]
  local p; p="$(proxy_https_port)"
  if [ "$p" = 443 ]; then echo "https://$1"; else echo "https://$1:$p"; fi
}

# domains_traefik_conf ROUTES: Traefik dynamic configuration (file provider).
domains_traefik_conf() {
  local routes="$1" host target id
  echo "# Generated by ./aemctl domains - do not edit (rewritten on every change; Traefik watches it)."
  echo "http:"
  echo "  routers:"
  while read -r host target; do
    [ -n "$host" ] && [ "${target%-off}" = "$target" ] || continue
    id="$(printf '%s' "$host" | tr '.' '-')"
    if [ "$host" = "$(lab_host)" ]; then
      printf '    %s:\n      rule: "Host(`%s`)"\n      entryPoints: [websecure]\n      service: %s\n      middlewares: [lab-proxy-secret]\n      tls: {}\n' "$id" "$host" "$id"
    elif [ "$target" = dashboard ]; then
      printf '    %s:\n      rule: "Host(`%s`)"\n      entryPoints: [websecure]\n      service: api@internal\n      tls: {}\n' "$id" "$host"
    else
      printf '    %s:\n      rule: "Host(`%s`)"\n      entryPoints: [websecure]\n      service: %s\n      tls: {}\n' "$id" "$host" "$id"
    fi
  done <<<"$routes"
  if grep -q "^$(lab_host) " <<<"$routes" && ! grep -q "^$(lab_host) ui-off$" <<<"$routes"; then
    printf '  middlewares:\n    lab-proxy-secret:\n      headers:\n        customRequestHeaders:\n          X-Aemctl-Proxy: "%s"\n' "$(ui_proxy_secret)"
  fi
  echo "  services:"
  while read -r host target; do
    [ -n "$host" ] && [ "$target" != dashboard ] && [ "${target%-off}" = "$target" ] || continue
    id="$(printf '%s' "$host" | tr '.' '-')"
    printf '    %s:\n      loadBalancer:\n        passHostHeader: true\n        servers:\n          - url: "http://%s"\n' "$id" "$target"
  done <<<"$routes"
  cat <<'EOF'
tls:
  stores:
    default:
      defaultCertificate:
        certFile: /certs/local.crt
        keyFile: /certs/local.key
  certificates:
    - certFile: /certs/local.crt
      keyFile: /certs/local.key
EOF
}

# --- local certificate authority ------------------------------------------------------------------
tls_ca_ensure() {
  local d; d="$(tls_dir)"
  [ -f "$d/ca.crt" ] && [ -f "$d/ca.key" ] && return 0
  have openssl || die "openssl is needed for HTTPS (macOS: included; Oracle Linux: sudo dnf install -y openssl)"
  mkdir -p "$d/leaf"; chmod 700 "$(dirname "$d")" "$d" "$d/leaf"
  log "Creating the local certificate authority (only for *.$DOMAIN_SUFFIX names, kept in $d)"
  cat > "$d/ca.cnf" <<EOF
[req]
distinguished_name = dn
prompt = no
x509_extensions = v3_ca
[dn]
CN = aemctl local CA ($(hostname -s 2>/dev/null || hostname) $(date +%Y-%m-%d))
O = aemctl (local development)
[v3_ca]
basicConstraints = critical, CA:TRUE, pathlen:0
keyUsage = critical, keyCertSign, cRLSign
nameConstraints = critical, permitted;DNS:$DOMAIN_SUFFIX
subjectKeyIdentifier = hash
EOF
  ( umask 077; openssl req -x509 -newkey rsa:3072 -nodes -keyout "$d/ca.key" -out "$d/ca.crt" \
      -days 3650 -config "$d/ca.cnf" >/dev/null 2>&1 ) || die "Could not create the local CA"
  chmod 600 "$d/ca.key"; chmod 644 "$d/ca.crt"
}

# tls_leaf_ensure NAMES...: one certificate for all names; renewed when names change or it ages.
tls_leaf_ensure() {
  local d want
  d="$(tls_dir)"
  want="$(printf '%s\n' "$@" | sort -u)"
  if [ -f "$d/leaf/local.crt" ] && [ "$(cat "$d/leaf/names" 2>/dev/null)" = "$want" ] \
     && openssl x509 -checkend $((TLS_RENEW_DAYS * 86400)) -noout -in "$d/leaf/local.crt" >/dev/null 2>&1; then
    return 0
  fi
  tls_ca_ensure
  local san tmp
  san="$(printf '%s\n' "$want" | sed 's/^/DNS:/' | paste -sd, - | sed 's/,/, /g')"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/aemctl-tls.XXXXXX")"
  printf 'basicConstraints = CA:FALSE\nkeyUsage = critical, digitalSignature, keyEncipherment\nextendedKeyUsage = serverAuth\nsubjectAltName = %s\n' \
    "$san" > "$tmp/leaf.ext"
  if ( umask 077
       openssl req -new -newkey rsa:2048 -nodes -keyout "$tmp/local.key" -out "$tmp/local.csr" \
         -subj "/CN=$(printf '%s\n' "$want" | head -n1)" >/dev/null 2>&1 &&
       openssl x509 -req -in "$tmp/local.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" \
         -set_serial "0x$(openssl rand -hex 16)" -days "$TLS_DAYS" -extfile "$tmp/leaf.ext" \
         -out "$tmp/local.crt" >/dev/null 2>&1 ); then
    mkdir -p "$d/leaf"
    # The proxy runs as root in its container; the key stays readable only by the owner.
    chmod 600 "$tmp/local.key"; chmod 644 "$tmp/local.crt"
    cat "$tmp/local.crt" "$d/ca.crt" > "$tmp/chain.crt"
    mv "$tmp/local.key" "$d/leaf/local.key"; mv "$tmp/chain.crt" "$d/leaf/local.crt"
    printf '%s\n' "$want" > "$d/leaf/names"
  else
    rm -rf "$tmp"; die "Could not create the HTTPS certificate"
  fi
  rm -rf "$tmp"
}

# tls_trusted: 0 if this computer trusts the CA (unknown inside a container: returns 2).
tls_trusted() {
  local ca; ca="$(tls_dir)/ca.crt"
  [ -f "$ca" ] || return 1
  [ "${AEMCTL_IN_CONTAINER:-0}" != 1 ] || return 2
  case "$(uname -s)" in
    Darwin) security verify-cert -c "$ca" >/dev/null 2>&1 ;;
    *) [ -f /etc/pki/ca-trust/source/anchors/aemctl-local-ca.crt ] || [ -f /usr/local/share/ca-certificates/aemctl-local-ca.crt ] ;;
  esac
}

tls_trust() {
  [ "${AEMCTL_IN_CONTAINER:-0}" != 1 ] || die "Run this in a terminal on your computer (not in the web UI or aemctl-docker): ./aemctl domains trust"
  tls_ca_ensure
  local ca; ca="$(tls_dir)/ca.crt"
  log "Adding the aemctl local CA to this computer's trusted certificates (sudo may ask for your password)"
  case "$(uname -s)" in
    Darwin)
      sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain "$ca" || die "Could not add the CA" ;;
    *)
      if [ -d /etc/pki/ca-trust/source/anchors ]; then
        sudo cp "$ca" /etc/pki/ca-trust/source/anchors/aemctl-local-ca.crt && sudo update-ca-trust || die "Could not add the CA"
      elif [ -d /usr/local/share/ca-certificates ]; then
        sudo cp "$ca" /usr/local/share/ca-certificates/aemctl-local-ca.crt && sudo update-ca-certificates || die "Could not add the CA"
      else
        die "Unknown trust store: add $ca to your system's trusted certificates by hand"
      fi ;;
  esac
  ok "Trusted. Restart the browser if it was open. Firefox: Settings > Privacy & Security > Certificates >
  'Allow Firefox to automatically trust third-party root certificates' (or import $ca)."
}

tls_untrust() {
  [ "${AEMCTL_IN_CONTAINER:-0}" != 1 ] || die "Run this in a terminal on your computer: ./aemctl domains untrust"
  local ca; ca="$(tls_dir)/ca.crt"
  case "$(uname -s)" in
    Darwin) [ ! -f "$ca" ] || sudo security remove-trusted-cert -d "$ca" 2>/dev/null || true
            sudo security delete-certificate -c "$(openssl x509 -in "$ca" -noout -subject 2>/dev/null | sed 's/.*CN *= *//;s/,.*//')" \
              /Library/Keychains/System.keychain 2>/dev/null || true ;;
    *) sudo rm -f /etc/pki/ca-trust/source/anchors/aemctl-local-ca.crt /usr/local/share/ca-certificates/aemctl-local-ca.crt
       if have update-ca-trust; then sudo update-ca-trust; elif have update-ca-certificates; then sudo update-ca-certificates --fresh >/dev/null; fi ;;
  esac
  ok "The aemctl local CA is no longer trusted by this computer"
}

# --- /etc/hosts ----------------------------------------------------------------------------------
# domains_hosts_block ROUTES: the managed block (IPv4 and IPv6: avoids slow .local lookups on macOS).
domains_hosts_block() {
  local routes="$1" host _t
  echo "$HOSTS_BEGIN"
  while read -r host _t; do
    [ -n "$host" ] || continue
    printf '127.0.0.1 %s\n::1 %s\n' "$host" "$host"
  done <<<"$routes"
  echo "$HOSTS_END"
}

hosts_without_block() {
  awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '$0 == b {skip=1; next} $0 == e {skip=0; next} !skip' "$1"
}

hosts_current_block() {
  awk -v b="$HOSTS_BEGIN" -v e="$HOSTS_END" '$0 == b {on=1} on {print} $0 == e {on=0}' "$1" 2>/dev/null
}

# The hosts file the CLI can see. In the web UI container the host's file is mounted read-only.
hosts_file_seen() { echo "${AEMCTL_HOSTS_FILE_RO:-$HOSTS_FILE}"; }

domains_hosts_wanted() {
  domains_enabled || return 0
  domains_hosts_block "$(domains_routes)"
}

domains_hosts_in_sync() {
  [ "$(hosts_current_block "$(hosts_file_seen)")" = "$(domains_hosts_wanted)" ]
}

# domains_hosts_sync: rewrite the managed block of /etc/hosts (sudo). Only from a terminal on the host.
domains_hosts_sync() {
  local want tmp
  want="$(domains_hosts_wanted)"
  if [ "${AEMCTL_IN_CONTAINER:-0}" = 1 ]; then  # web UI / aemctl-docker: cannot write the host's file
    if domains_hosts_in_sync; then ok "/etc/hosts is up to date"; else
      warn "/etc/hosts of your computer needs updating: run this once in a terminal on it:
    ./aemctl domains sync"
    fi
    return 0
  fi
  if [ "$(hosts_current_block "$HOSTS_FILE")" = "$want" ]; then
    ok "/etc/hosts is up to date"
    return 0
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/aemctl-hosts.XXXXXX")"
  hosts_without_block "$HOSTS_FILE" > "$tmp"
  [ -z "$want" ] || printf '%s\n' "$want" >> "$tmp"
  local n; n="$(printf '%s\n' "$want" | grep -c '^127\.0\.0\.1 ' || true)"
  log "Updating $HOSTS_FILE ($n names; sudo may ask for your password)"
  # cat > keeps the file (and its inode: bind mounts of it stay valid).
  if [ -w "$HOSTS_FILE" ]; then
    cat "$tmp" > "$HOSTS_FILE"
  elif have sudo; then
    sudo sh -c "cat '$tmp' > '$HOSTS_FILE'" || { rm -f "$tmp"; die "Could not update $HOSTS_FILE"; }
  else
    rm -f "$tmp"; die "$HOSTS_FILE is not writable and sudo is not available"
  fi
  rm -f "$tmp"
  if [ "$(uname -s)" = Darwin ] && [ "$HOSTS_FILE" = /etc/hosts ]; then  # flush the macOS resolver cache
    sudo -n dscacheutil -flushcache 2>/dev/null || true
    sudo -n killall -HUP mDNSResponder 2>/dev/null || true
  fi
  ok "/etc/hosts updated"
}

# --- proxy container ------------------------------------------------------------------------------
proxy_running() { [ "$(ctr_state "$PROXY_CONTAINER")" = running ]; }

# net_attach NAME: join the proxy (and the OpenFaaS node) to the environment's network.
net_attach() {
  local net="aem-$1"
  $DOCKER network inspect "$net" >/dev/null 2>&1 || return 0
  if proxy_running; then
    $DOCKER network connect "$net" "$PROXY_CONTAINER" >/dev/null 2>&1 || true
  fi
  if declare -F faas_attach >/dev/null; then faas_attach "$1"; fi
}

# net_detach NAME: leave the environment's network (before compose down removes it).
net_detach() {
  local net="aem-$1" c
  $DOCKER network inspect "$net" >/dev/null 2>&1 || return 0
  for c in "$PROXY_CONTAINER" ${FAAS_NODE:+"$FAAS_NODE"}; do
    $DOCKER network disconnect -f "$net" "$c" >/dev/null 2>&1 || true
  done
}

# domains_write_config: routes file + certificate for the current names.
domains_write_config() {
  local d routes
  d="$(proxy_dir)"; routes="$(domains_routes)"
  mkdir -p "$d/dynamic"
  # shellcheck disable=SC2046
  tls_leaf_ensure $(awk '{print $1}' <<<"$routes")
  # Traefik watches this file, not the certificate: the fingerprint line makes a new certificate
  # change the file, so Traefik loads it.
  { umask 077; domains_traefik_conf "$routes"
    echo "# certificate: $(openssl x509 -noout -fingerprint -sha256 -in "$(tls_dir)/leaf/local.crt" 2>/dev/null | sed 's/.*=//')"
  } > "$d/dynamic/.aemctl.yml.tmp" && mv "$d/dynamic/.aemctl.yml.tmp" "$d/dynamic/aemctl.yml"
}

# domains_refresh [--quiet]: new routes and certificate, join all networks. Called after
# create/start/restart/destroy and OpenFaaS changes. Does not touch /etc/hosts (that needs sudo).
domains_refresh() {
  domains_enabled || return 0
  local n
  domains_write_config
  proxy_running || return 0
  for n in $(registry_names); do net_attach "$n"; done
  if declare -F faas_exists >/dev/null && faas_exists; then
    $DOCKER network connect "$FAAS_NETWORK" "$PROXY_CONTAINER" >/dev/null 2>&1 || true
  fi
  lab_network_ensure
  $DOCKER network connect "$LAB_NETWORK" "$PROXY_CONTAINER" >/dev/null 2>&1 || true
  if [ -n "${LOG_NETWORK:-}" ] && $DOCKER network inspect "$LOG_NETWORK" >/dev/null 2>&1; then
    $DOCKER network connect "$LOG_NETWORK" "$PROXY_CONTAINER" >/dev/null 2>&1 || true
  fi
  if [ "${1:-}" != --quiet ] && ! domains_hosts_in_sync; then
    warn "New local names: update /etc/hosts with './aemctl domains sync' (in a terminal on this computer)."
  fi
}

proxy_start() {
  local port hport d to
  port="$(proxy_port)"; hport="$(proxy_https_port)"; d="$(proxy_dir)"
  mkdir -p "$d/dynamic"
  touch "$d/enabled"; echo "$port" > "$d/port"; echo "$hport" > "$d/https-port"
  domains_write_config
  # An older proxy (nginx) or other ports: replace the container.
  if [ "$(ctr_state "$PROXY_CONTAINER")" != missing ]; then
    if [ "$($DOCKER inspect --format '{{.Config.Image}}|{{index .Config.Labels "aemctl.ports"}}' "$PROXY_CONTAINER" 2>/dev/null)" \
         != "$PROXY_IMAGE|$port/$hport" ]; then
      $DOCKER rm -f "$PROXY_CONTAINER" >/dev/null 2>&1 || true
    fi
  fi
  if [ "$(ctr_state "$PROXY_CONTAINER")" = missing ]; then
    $DOCKER image inspect "$PROXY_IMAGE" >/dev/null 2>&1 || $DOCKER pull -q "$PROXY_IMAGE" >/dev/null || die "Could not pull $PROXY_IMAGE"
    log "Starting the Traefik load balancer ($PROXY_CONTAINER) on 127.0.0.1:$port (http) and :$hport (https)"
    if [ "$hport" = 443 ]; then to=websecure; else to=":$hport"; fi
    # Loopback only. label=disable: no SELinux relabel of the repo folder. No Docker socket.
    $DOCKER run -d --name "$PROXY_CONTAINER" --restart unless-stopped \
      --security-opt label=disable --label "aemctl.ports=$port/$hport" \
      -p "127.0.0.1:$port:80" -p "127.0.0.1:$hport:443" \
      -v "$d/dynamic:/etc/traefik/dynamic:ro" \
      -v "$(tls_dir)/leaf:/certs:ro" \
      "$PROXY_IMAGE" \
      --entrypoints.web.address=:80 \
      --entrypoints.websecure.address=:443 \
      --entrypoints.web.http.redirections.entrypoint.to="$to" \
      --entrypoints.web.http.redirections.entrypoint.scheme=https \
      --providers.file.directory=/etc/traefik/dynamic --providers.file.watch=true \
      --api.dashboard=true --log.level=WARN --global.sendanonymoususage=false \
      --global.checknewversion=false >/dev/null \
      || die "Could not start the load balancer. Are ports $port/$hport in use? Try: ./aemctl domains on --port 8081 --https-port 8443"
  else
    $DOCKER start "$PROXY_CONTAINER" >/dev/null || die "Could not start $PROXY_CONTAINER"
  fi
  domains_refresh --quiet
}

# --- commands ------------------------------------------------------------------------------------
cmd_domains() {
  local sub="${1:-status}"; shift || true
  case "$sub" in
    on)
      mkdir -p "$(proxy_dir)"
      while [ $# -gt 0 ]; do
        case "$1" in
          --port) echo "${2:-}" | grep -Eq '^[0-9]+$' || die "--port needs a number"
                  echo "$2" > "$(proxy_dir)/port"; shift 2 ;;
          --https-port) echo "${2:-}" | grep -Eq '^[0-9]+$' || die "--https-port needs a number"
                  echo "$2" > "$(proxy_dir)/https-port"; shift 2 ;;
          *) die "Unknown option for domains on: $1" ;;
        esac
      done
      detect_runtime
      proxy_start
      domains_hosts_sync
      if [ "${AEMCTL_IN_CONTAINER:-0}" != 1 ] && ! tls_trusted; then
        warn "Browsers do not trust the local HTTPS certificates yet. Once: ./aemctl domains trust"
      fi
      domains_status ;;
    off)
      detect_runtime
      rm -f "$(proxy_dir)/enabled"
      if $DOCKER rm -f "$PROXY_CONTAINER" >/dev/null 2>&1; then ok "Load balancer removed"; fi
      domains_hosts_sync ;;
    sync)
      detect_runtime
      domains_enabled || die "Local domains are off. Turn them on with: ./aemctl domains on"
      proxy_running || proxy_start
      domains_refresh --quiet
      domains_hosts_sync ;;
    trust) tls_trust ;;
    untrust) tls_untrust ;;
    status|ls|list)
      if [ "${1:-}" = --json ]; then domains_status_json; else detect_runtime; domains_status; fi ;;
    *) die "Usage: ./aemctl domains on [--port 80] [--https-port 443] | off | sync | trust | untrust | status [--json]" ;;
  esac
}

domains_status() {
  if ! domains_enabled; then
    echo "Local domains: off (turn on: ./aemctl domains on)"
    return 0
  fi
  local st="stopped" host target
  proxy_running && st="running"
  echo "Local domains: on   Traefik ($PROXY_CONTAINER) $st on 127.0.0.1:$(proxy_port) -> https :$(proxy_https_port)"
  while read -r host target; do
    [ -n "$host" ] || continue
    target="$(route_label "$host" "$target")"
    printf '  %-44s -> %s\n' "$(domains_url "$host")" "$target"
  done <<<"$(domains_routes)"
  if domains_hosts_in_sync; then echo "  /etc/hosts: up to date"
  else echo "  /etc/hosts: needs updating - run ./aemctl domains sync (in a terminal on this computer)"; fi
  local rc=0; tls_trusted || rc=$?
  case "$rc" in
    0) echo "  HTTPS: certificates trusted by this computer" ;;
    2) ;;
    *) echo "  HTTPS: not trusted yet - run ./aemctl domains trust (once, in a terminal on this computer)" ;;
  esac
}

domains_status_json() {
  detect_runtime
  local st=missing routes insync=false trusted=null rc=0 expires=""
  domains_enabled && st="$(ctr_state "$PROXY_CONTAINER")"
  routes="$(domains_routes | while read -r h t; do [ -n "$h" ] && printf '%s\t%s\n' "$h" "$(route_label "$h" "$t")"; done)"
  domains_hosts_in_sync && insync=true
  tls_trusted || rc=$?
  case "$rc" in 0) trusted=true ;; 2) trusted=null ;; *) trusted=false ;; esac
  [ ! -f "$(tls_dir)/leaf/local.crt" ] || expires="$(openssl x509 -enddate -noout -in "$(tls_dir)/leaf/local.crt" 2>/dev/null | sed 's/notAfter=//')"
  jq -n --argjson on "$(domains_enabled && echo true || echo false)" --arg st "$st" \
     --arg port "$(proxy_port)" --arg hport "$(proxy_https_port)" \
     --arg suffix "$DOMAIN_SUFFIX" --argjson insync "$insync" --argjson trusted "$trusted" \
     --arg expires "$expires" --arg routes "$routes" '
    {enabled: $on, proxy: $st, port: ($port | tonumber), https_port: ($hport | tonumber), suffix: $suffix,
     hosts_in_sync: $insync, hosts_command: "./aemctl domains sync",
     https: {ca_trusted: $trusted, trust_command: "./aemctl domains trust",
             certificate_expires: (if $expires == "" then null else $expires end)},
     names: [$routes | split("\n")[] | select(length > 0) | split("\t") |
             {host: .[0], target: .[1],
              url: (if $hport == "443" then "https://" + .[0] else "https://" + .[0] + ":" + $hport end)}]}'
}
