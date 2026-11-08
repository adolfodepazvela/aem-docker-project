#!/usr/bin/env bash
# Runs during `docker build` of the AEM 6.5 / 6.5 LTS images (docker/aem/Dockerfile.classic).
#
#   bake.sh base  DIR   first start (creates the repository for AEM_RUNMODE), then installs the
#                       service pack(s) in DIR, if any; AEM is restarted after each package
#   bake.sh forms DIR   installs the Forms add-on package(s) in DIR, then applies Adobe's mandatory
#                       Forms post-install configuration:
#                         - Deserialization firewall allowlist += sun.util.calendar
#                         - sling.properties boot delegation for RSA / BouncyCastle
#                       Source: experienceleague.adobe.com/en/docs/experience-manager-65/content/forms/
#                               install-aem-forms/osgi-installation/installing-configuring-aem-forms-osgi
#
# Packages are installed through Package Manager (/crx/packmgr/service.jsp) on localhost. A package
# counts as done when Package Manager shows it (and every package in its group, i.e. sub-packages)
# as unpacked and the bundle counts stop changing (Adobe: "wait until the log is stable"). AEM is then
# restarted, and after the restart every bundle must be active (bundles still being updated by a
# service pack often stay "Installed" until a restart). If some stay inactive, the build fails and
# names them.
#
# Env: AEM_RUNMODE (author|publish), BAKE_JVM_OPTS, BAKE_TIMEOUT (seconds per wait, default 5400)
set -euo pipefail
cd /aem

MODE="${1:?usage: bake.sh base|forms DIR}"
DIR="${2:-/bake}"
RUNMODE="${AEM_RUNMODE:-author}"
PORT=4502; [ "$RUNMODE" = publish ] && PORT=4503
CRED="${AEM_ADMIN_USER:-admin}:${AEM_ADMIN_PASSWORD:-admin}"
TIMEOUT="${BAKE_TIMEOUT:-5400}"
OUT=/tmp/aem-bake.out
PID=""

log() { echo "[bake $(date +%H:%M:%S) $RUNMODE] $*"; }
fail() {
  log "ERROR: $*"
  log "---- last 80 lines of AEM output ----"; tail -n 80 "$OUT" 2>/dev/null || true
  log "---- last 80 lines of error.log ----"; tail -n 80 crx-quickstart/logs/error.log 2>/dev/null || true
  [ -z "$PID" ] || kill -TERM "$PID" 2>/dev/null || true
  exit 1
}
http() { local p="$1"; shift; curl -s --max-time 30 -u "$CRED" "$@" "http://localhost:$PORT$p" 2>/dev/null || true; }
alive() { [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; }

start_aem() {
  log "starting AEM ($RUNMODE, port $PORT, ${BAKE_JVM_OPTS:-default heap})"
  AEM_RUNMODES="$RUNMODE,local" AEM_PORT="$PORT" AEM_DEBUG=false AEM_FORMS=false \
    AEM_JVM_OPTS="${BAKE_JVM_OPTS:--Xms1g -Xmx4g}" /aem/start.sh >>"$OUT" 2>&1 &
  PID=$!
}

stop_aem() {
  local w=0
  alive || return 0
  log "stopping AEM (pid $PID)"
  kill -TERM "$PID"
  while alive; do
    [ "$w" -lt 900 ] || fail "AEM did not stop within 900s"
    sleep 5; w=$((w + 5))
  done
  wait "$PID" 2>/dev/null || true
  PID=""
  log "AEM stopped after ${w}s"
}

# "total active fragment resolved installed"
bundle_counts() { http /system/console/bundles.json | jq -r '.s | map(tostring) | join(" ")' 2>/dev/null || true; }
bundles_ok() {  # counts
  # shellcheck disable=SC2086
  set -- $1
  [ "$#" -ge 5 ] && [ "$1" -gt 0 ] && [ $(( $2 + $3 )) -eq "$1" ]
}

# Bundles that are not Active/Fragment: "symbolicName (state)", one per line.
not_active() {
  http /system/console/bundles.json \
    | jq -r '.data[]? | select(.state != "Active" and .state != "Fragment") | "\(.symbolicName) (\(.state))"' 2>/dev/null || true
}

# why_not_active: for each inactive bundle, the imports Felix reports as unresolved.
why_not_active() {
  local n
  for n in $(http /system/console/bundles.json | jq -r '.data[]? | select(.state != "Active" and .state != "Fragment") | .symbolicName' 2>/dev/null); do
    echo "  $n:"
    http "/system/console/bundles/$n.json" | jq -r '
        .data[0].props[]? | select(.key == "Imported Packages" or .key == "Manifest Headers")
        | .value | if type == "array" then .[] else . end | tostring
        | select(test("ERROR|Require-Capability|osgi.ee"))' 2>/dev/null | head -n 20 | sed 's/^/      /'
  done
}

# wait_stable NEED [MODE]
#   MODE=active  (default) login page answers and ALL bundles are active, NEED checks in a row with
#                the same bundle counts. If the counts stop changing but some bundles stay inactive
#                for SETTLE_FAIL seconds, fail and name them (instead of waiting for the full timeout).
#   MODE=settled login page answers and the bundle counts (any state) are unchanged NEED checks in a
#                row - used right after a package install, before the restart that finishes it.
wait_stable() {
  local need="${1:-6}" mode="${2:-active}" start now code="" counts="" prev="" good=0 last=0 same_since=0 ok
  start="$(date +%s)"
  while :; do
    alive || fail "AEM exited unexpectedly"
    now="$(date +%s)"
    [ $(( now - start )) -lt "$TIMEOUT" ] || fail "AEM not stable after ${TIMEOUT}s (last: http $code, bundles $counts)
$(not_active)"
    code="$(curl -s -o /dev/null --max-time 15 -w '%{http_code}' "http://localhost:$PORT/libs/granite/core/content/login.html" 2>/dev/null || true)"
    counts="$(bundle_counts)"   # web console answers even while the login page does not
    ok=false
    if [ "$code" = 200 ] && [ -n "$counts" ] && [ "$counts" = "$prev" ]; then
      [ "$same_since" -gt 0 ] || same_since="$now"
      if [ "$mode" = settled ] || bundles_ok "$counts"; then ok=true; fi
    else
      same_since=0
    fi
    if [ "$ok" = true ]; then good=$((good + 1)); else good=0; fi
    prev="$counts"
    if [ $(( now - last )) -ge 60 ]; then
      log "waiting ($mode): http ${code:-000}, bundles [total active fragment resolved installed] = [${counts:-?}], stable $good/$need ($(( now - start ))s)"
      [ -z "$counts" ] || bundles_ok "$counts" || not_active | head -n 5 | sed 's/^/        not active: /'
      last="$now"
    fi
    [ "$good" -lt "$need" ] || { log "stable ($mode) after $(( now - start ))s (bundles: $counts)"; return 0; }
    if [ "$mode" = active ] && [ "$same_since" -gt 0 ] && [ $(( now - same_since )) -ge "${SETTLE_FAIL:-900}" ]; then
      fail "bundles unchanged for $(( now - same_since ))s but not all active:
$(not_active)
Why (unresolved imports/requirements):
$(why_not_active)"
    fi
    sleep 15
  done
}

vprop() {  # ZIP KEY
  unzip -p "$1" META-INF/vault/properties.xml 2>/dev/null \
    | sed -nE "s/.*<entry key=\"$2\">([^<]*)<\/entry>.*/\1/p" | head -n1
}

# Every package in GROUP (the main package and its sub-packages) shows as unpacked.
group_unpacked() {  # group name version
  http /crx/packmgr/list.jsp | jq -e --arg g "$1" --arg n "$2" --arg v "$3" '
      [.results[]? | select(.group == $g)] as $all
      | ($all | map(select(.name == $n and .version == $v and (.lastUnpacked // 0) != 0)) | length) > 0
        and ($all | map(select((.lastUnpacked // 0) == 0)) | length) == 0' >/dev/null 2>&1
}

install_pkg() {
  local f="$1" name ver group out start now last=0
  name="$(vprop "$f" name)"; ver="$(vprop "$f" version)"; group="$(vprop "$f" group)"
  [ -n "$name" ] || fail "$(basename "$f") is not a content package (no META-INF/vault/properties.xml)"
  log "installing $group:$name:$ver ($(basename "$f"), $(du -h "$f" | cut -f1))"
  # The call can be cut while bundles restart; the polling below decides.
  out="$(curl -s --max-time 3600 -u "$CRED" -F "file=@$f" -F "name=$name" -F force=true -F install=true \
          "http://localhost:$PORT/crx/packmgr/service.jsp" 2>&1 || true)"
  if printf '%s' "$out" | grep -q 'code="200"'; then
    log "Package Manager accepted $name"
  else
    log "Package Manager response: $(printf '%s' "$out" | tr '\n' ' ' | sed -nE 's/.*<status code="([0-9]+)">([^<]*)<.*/\1 \2/p' | head -c 300) (checking the package state anyway)"
  fi
  start="$(date +%s)"
  until group_unpacked "$group" "$name" "$ver"; do
    alive || fail "AEM exited while installing $name"
    now="$(date +%s)"
    [ $(( now - start )) -lt "$TIMEOUT" ] || fail "$name $ver (or one of its sub-packages in $group) not installed after ${TIMEOUT}s"
    if [ $(( now - last )) -ge 60 ]; then log "waiting for $name and its sub-packages ($(( now - start ))s)"; last="$now"; fi
    sleep 15
  done
  log "$name $ver unpacked; waiting for bundles to settle"
  sleep 60
  wait_stable 8 settled
  local na
  na="$(not_active)"
  [ -z "$na" ] || log "not active before restart (normal after a service pack; the restart should fix it):
$(printf '%s\n' "$na" | head -n 20 | sed 's/^/        /')"
}

# Deserialization firewall: add sun.util.calendar to the allowlist, keeping the existing entries.
forms_deserfw() {
  local pid=com.adobe.cq.deserfw.impl.DeserializationFirewallImpl key=firewall.deserialization.whitelist json vals v
  json="$(curl -s --max-time 30 -u "$CRED" -X POST "http://localhost:$PORT/system/console/configMgr/$pid" 2>/dev/null || true)"
  vals="$(printf '%s' "$json" | jq -r --arg k "$key" '.properties[$k] | (.values // [.value]) | .[] | select(. != null and . != "")' 2>/dev/null || true)"
  if [ -z "$vals" ]; then
    log "WARNING: could not read the $key list of $pid - add 'sun.util.calendar' by hand in /system/console/configMgr"
    return 0
  fi
  if printf '%s\n' "$vals" | grep -qx 'sun.util.calendar'; then
    log "deserialization allowlist already has sun.util.calendar"; return 0
  fi
  set -- -X POST --data-urlencode apply=true --data-urlencode "propertylist=$key"
  while IFS= read -r v; do set -- "$@" --data-urlencode "$key=$v"; done <<EOF
$vals
sun.util.calendar
EOF
  curl -s -o /dev/null --max-time 30 -u "$CRED" "$@" "http://localhost:$PORT/system/console/configMgr/$pid" \
    || fail "could not update $pid"
  log "deserialization allowlist += sun.util.calendar"
}

forms_bootdelegation() {
  local f=crx-quickstart/conf/sling.properties line
  [ -f "$f" ] || fail "$f not found"
  for line in 'sling.bootdelegation.class.com.rsa.jsafe.provider.JsafeJCE=com.rsa.*' \
              'sling.bootdelegation.class.org.bouncycastle.jce.provider.BouncyCastleProvider=org.bouncycastle.*'; do
    grep -qxF "$line" "$f" || { echo "$line" >> "$f"; log "sling.properties += $line"; }
  done
}

# ------------------------------------------------------------------------- main
: > "$OUT"
pkgs="$(find "$DIR" -maxdepth 1 -type f -name '*.zip' 2>/dev/null | LC_ALL=C sort || true)"
case "$MODE" in
  base)
    start_aem
    log "first start: creating the $RUNMODE repository"
    wait_stable 6
    stop_aem
    for f in $pkgs; do
      start_aem; wait_stable 4
      install_pkg "$f"
      stop_aem
      # Restart: finishes bundle updates; all bundles must be active afterwards.
      start_aem; wait_stable 6
      stop_aem
    done ;;
  forms)
    [ -n "$pkgs" ] || fail "no Forms add-on package in $DIR"
    start_aem; wait_stable 4
    for f in $pkgs; do install_pkg "$f"; done
    wait_stable 4 settled
    forms_deserfw
    stop_aem
    forms_bootdelegation
    # Start once more so everything that "requires restart" finishes inside the image.
    start_aem; wait_stable 8
    stop_aem ;;
  *) fail "unknown mode $MODE" ;;
esac

# Logs belong to each environment's own volume; keep the image clean.
rm -rf crx-quickstart/logs/* crx-quickstart/conf/cq.pid "$OUT"
log "done"
