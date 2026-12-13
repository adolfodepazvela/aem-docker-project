#!/usr/bin/env bash
# Readiness / health checks. HTTP calls run inside the containers (curl is in the images),
# so the host needs nothing beyond docker.

AEM_LOGIN_PATH="/libs/granite/core/content/login.html"

ctr_name() { echo "aem-$1-$2"; }   # env service

ctr_state() {  # container -> running|exited|missing ...
  # Some Docker versions print an empty line before failing on a missing container.
  local s
  s="$($DOCKER inspect --format '{{.State.Status}}' "$1" 2>/dev/null)" && [ -n "$s" ] && { echo "$s"; return; }
  echo missing
}

ctr_health() {
  $DOCKER inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$1" 2>/dev/null || echo -
}

# aem_curl CONTAINER PORT PATH [curl args...] -> body on stdout
aem_curl() {
  local c="$1" port="$2" path="$3"; shift 3
  $DOCKER exec "$c" curl -s --max-time 20 -u "$AEM_ADMIN_USER:$AEM_ADMIN_PASSWORD" "$@" "http://localhost:$port$path" 2>/dev/null
}

aem_http_code() {  # CONTAINER PORT PATH
  local code
  code="$($DOCKER exec "$1" curl -s -o /dev/null --max-time 15 -w '%{http_code}' "http://localhost:$2$3" 2>/dev/null || true)"
  echo "${code:-000}"
}

# Prints "total active fragment resolved installed" or nothing.
aem_bundle_counts() {
  aem_curl "$1" "$2" /system/console/bundles.json | jq -r '.s | map(tostring) | join(" ")' 2>/dev/null || true
}

# bundles_ok "total active fragment resolved installed"
bundles_ok() {
  # shellcheck disable=SC2086
  set -- $1
  [ "$#" -ge 5 ] && [ "$1" -gt 0 ] && [ $(( $2 + $3 )) -eq "$1" ]
}

# Forms add-on readiness.
#   SDK:      add-on bundles = symbolic name contains "forms"; the add-on is present when its
#             forms foundation bundle is.
#   6.5/LTS:  the add-on is present when Package Manager shows adobe-aemfd-*-pkg as installed;
#             its bundles have "forms", "aemfd" or "aemds" in the symbolic name.
# forms_bundles_problems CONTAINER PORT [FLAVOR] -> prints "<symbolicName> <state>" for each add-on
# bundle that is not Active/Fragment, or "no-forms-addon" if the add-on is missing.
forms_bundles_problems() {
  local c="$1" port="$2" flavor="${3:-sdk}"
  if [ "$flavor" != "sdk" ]; then
    aem_curl "$c" "$port" /crx/packmgr/list.jsp \
      | jq -e '[.results[]? | select((.name | test("^adobe-aemfd-.*pkg$")) and (.lastUnpacked // 0) != 0)] | length > 0' \
        >/dev/null 2>&1 || { echo "no-forms-addon"; return 0; }
    aem_curl "$c" "$port" /system/console/bundles.json | jq -r '
      .data[]? | select(.symbolicName | test("forms|aemfd|aemds"; "i"))
      | select(.state != "Active" and .state != "Fragment") | "\(.symbolicName) \(.state)"' 2>/dev/null || true
    return 0
  fi
  aem_curl "$c" "$port" /system/console/bundles.json | jq -r '
    [.data[]? | select(.symbolicName | test("forms"; "i"))] as $f
    | if ($f | map(select(.symbolicName | test("forms.foundation"; "i"))) | length) == 0
      then "no-forms-addon"
      else ($f[] | select(.state != "Active" and .state != "Fragment") | "\(.symbolicName) \(.state)")
      end' 2>/dev/null || echo "no-forms-addon"
}

forms_bundle_count() {  # CONTAINER PORT [FLAVOR]
  local re="forms"
  [ "${3:-sdk}" = sdk ] || re="forms|aemfd|aemds"
  aem_curl "$1" "$2" /system/console/bundles.json \
    | jq --arg re "$re" '[.data[]? | select(.symbolicName | test($re; "i"))] | length' 2>/dev/null || echo 0
}

# Reads META-INF/vault/properties.xml of /packages/<file> inside the container.
# Prints "group<TAB>name<TAB>version".
pkg_identity() {
  local c="$1" f="$2" xml
  xml="$($DOCKER exec "$c" unzip -p "/packages/$f" META-INF/vault/properties.xml 2>/dev/null || true)"
  [ -n "$xml" ] || { printf '\t%s\t\n' "${f%.zip}"; return 0; }
  printf '%s\t%s\t%s\n' \
    "$(printf '%s' "$xml" | sed -nE 's/.*<entry key="group">([^<]*)<\/entry>.*/\1/p' | head -n1)" \
    "$(printf '%s' "$xml" | sed -nE 's/.*<entry key="name">([^<]*)<\/entry>.*/\1/p' | head -n1)" \
    "$(printf '%s' "$xml" | sed -nE 's/.*<entry key="version">([^<]*)<\/entry>.*/\1/p' | head -n1)"
}

# packages_missing CONTAINER PORT PACKAGES_DIR -> prints file names not (yet) installed.
packages_missing() {
  local c="$1" port="$2" dir="$3" list f id g n v
  [ -d "$dir" ] || return 0
  list="$(aem_curl "$c" "$port" /crx/packmgr/list.jsp)"
  for f in $(cd "$dir" && find . -maxdepth 1 -type f -name '*.zip' | sed 's#^\./##' | LC_ALL=C sort); do
    id="$(pkg_identity "$c" "$f")"
    g="$(printf '%s' "$id" | cut -f1)"; n="$(printf '%s' "$id" | cut -f2)"; v="$(printf '%s' "$id" | cut -f3)"
    if ! printf '%s' "$list" | jq -e --arg g "$g" --arg n "$n" --arg v "$v" \
        '[.results[]? | select(.name == $n and ($g == "" or .group == $g) and ($v == "" or .version == $v))
          | select(.lastUnpacked != null and .lastUnpacked != 0)] | length > 0' >/dev/null 2>&1; then
      echo "$f"
    fi
  done
}

# aem_service_state ENV SERVICE PORT PACKAGES_DIR [FORMS=true|false] [FLAVOR=sdk] -> one of:
#   missing | stopped | starting(http N) | bundles:<a>/<t> | forms-pending:<n> | packages-pending:<list> | ready
aem_service_state() {
  local env="$1" svc="$2" port="$3" pkgs="$4" forms="${5:-false}" flavor="${6:-sdk}" c st code counts miss fp
  c="$(ctr_name "$env" "$svc")"
  st="$(ctr_state "$c")"
  case "$st" in missing) echo missing; return ;; running) ;; *) echo stopped; return ;; esac
  code="$(aem_http_code "$c" "$port" "$AEM_LOGIN_PATH")"
  [ "$code" = "200" ] || { echo "starting(http $code)"; return; }
  counts="$(aem_bundle_counts "$c" "$port")"
  if ! bundles_ok "$counts"; then
    # shellcheck disable=SC2086
    set -- $counts
    echo "bundles:$(( ${2:-0} + ${3:-0} ))/${1:-?}"; return
  fi
  if [ "$forms" = "true" ]; then
    fp="$(forms_bundles_problems "$c" "$port" "$flavor")"
    if [ "$fp" = "no-forms-addon" ]; then echo "forms-pending:addon-not-installed"; return; fi
    if [ -n "$fp" ]; then echo "forms-pending:$(printf '%s\n' "$fp" | wc -l | tr -d ' ')-inactive"; return; fi
  fi
  miss="$(packages_missing "$c" "$port" "$pkgs" | tr '\n' ' ')"
  if [ -n "${miss// /}" ]; then echo "packages-pending:${miss% }"; return; fi
  echo ready
}

# Dispatcher is checked from the publish container over the env network.
dispatcher_state() {
  local env="$1" c st code
  c="$(ctr_name "$env" dispatcher)"
  st="$(ctr_state "$c")"
  case "$st" in missing) echo missing; return ;; running) ;; *) echo stopped; return ;; esac
  code="$($DOCKER exec "$(ctr_name "$env" publish)" curl -s -o /dev/null --max-time 15 -w '%{http_code}' \
          http://dispatcher:80/ 2>/dev/null || true)"
  case "$code" in
    ''|000|502|503|504) echo "starting(http ${code:-000})" ;;
    *) echo ready ;;
  esac
}
