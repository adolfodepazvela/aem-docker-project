#!/usr/bin/env bash
# One shared OpenFaaS for all AEM environments: OpenFaaS CE on k3s in Docker (k3d).
#
#   ./aemctl faas up        create/start the cluster and install OpenFaaS (helm chart)
#   ./aemctl faas deploy    functions from git: repo + ref + folder with a stack.yml
#                           fetch -> build (faas-cli) -> import images -> deploy -> verify
#                           (redeploys the previous release if the new one does not start)
#
# AEM reaches the gateway as http://openfaas:31112 (the k3s node joins every environment's
# network with the alias "openfaas"); this machine as http://127.0.0.1:8080 (AEMCTL_FAAS_PORT)
# or http://gateway.openfaas.local with local domains on.
#
# The tools (k3d, helm, faas-cli) run in the aem-faas-tools image (docker/faas/Dockerfile).
# Licence: OpenFaaS Community Edition is for personal use or a limited commercial trial; check
# https://github.com/openfaas/faas/blob/master/EULA.md before using it at a company.

FAAS_CLUSTER="aem-openfaas"
FAAS_NODE="k3d-$FAAS_CLUSTER-server-0"
FAAS_NETWORK="k3d-$FAAS_CLUSTER"
FAAS_NODEPORT=31112
FAAS_GW="http://$FAAS_NODE:$FAAS_NODEPORT"   # from containers on the cluster network
FAAS_TOOLS_IMAGE="aem-faas-tools:local"
FAAS_K3S_IMAGE="${AEMCTL_FAAS_K3S_IMAGE:-}"   # default: the k3s version k3d picks
FAAS_KEEP="${AEMCTL_FAAS_KEEP:-5}"
FAAS_VERIFY_TIMEOUT="${AEMCTL_FAAS_VERIFY_TIMEOUT:-180}"
FAAS_FN_RE='^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$'

faas_dir() { echo "$BUILD_DIR/faas"; }
faas_state_file() { echo "$(faas_dir)/state.json"; }
faas_port() { jq -r '.port // empty' "$(faas_state_file)" 2>/dev/null | grep . || echo "${AEMCTL_FAAS_PORT:-8080}"; }
faas_exists() { [ "$(ctr_state "$FAAS_NODE")" != missing ]; }
faas_running() { [ "$(ctr_state "$FAAS_NODE")" = running ]; }
faas_kubectl() { $DOCKER exec "$FAAS_NODE" kubectl "$@"; }

faas_state() { cat "$(faas_state_file)" 2>/dev/null || echo '{}'; }
faas_state_update() {  # faas_state_update FILTER [jq args...]
  local f; f="$(faas_state_file)"
  mkdir -p "$(faas_dir)"
  faas_state | jq "${@:2}" "$1" > "$f.tmp" && mv "$f.tmp" "$f"
}

# faas_tools CMD...: run a command in the tools image (Docker socket, repo at the same path,
# on the cluster network when it exists). Env vars named in FAAS_TOOLS_ENV are passed through.
faas_tools() {
  local args=(--rm -i --security-opt label=disable -v /var/run/docker.sock:/var/run/docker.sock
              -v "$AEMCTL_ROOT:$AEMCTL_ROOT" -w "${FAAS_WORKDIR:-$AEMCTL_ROOT}" -e HOME=/tmp)
  local v
  [ "$(dirname "$BUILD_DIR")" = "$AEMCTL_ROOT" ] || args+=(-v "$BUILD_DIR:$BUILD_DIR")
  # Not for cluster delete: a container on the network would keep k3d from removing it.
  if [ "${FAAS_TOOLS_NONET:-0}" != 1 ] && $DOCKER network inspect "$FAAS_NETWORK" >/dev/null 2>&1; then
    args+=(--network "$FAAS_NETWORK")
  fi
  if [ "${AEMCTL_HOST_OS:-$(uname -s)}" = Linux ]; then
    # Files written in the repo stay owned by the user (Docker Desktop maps owners by itself).
    args+=(--user "$(id -u):$(id -g)" --group-add "$(stat -c %g /var/run/docker.sock 2>/dev/null || echo 0)")
  fi
  for v in ${FAAS_TOOLS_ENV:-}; do args+=(-e "$v"); done
  $DOCKER run "${args[@]}" "$FAAS_TOOLS_IMAGE" "$@"
}

faas_build_tools() {
  if [ "${1:-}" != --force ] && $DOCKER image inspect "$FAAS_TOOLS_IMAGE" >/dev/null 2>&1; then return 0; fi
  log "Building $FAAS_TOOLS_IMAGE (k3d, helm, faas-cli)"
  $DOCKER build -q -t "$FAAS_TOOLS_IMAGE" -f "$AEMCTL_ROOT/docker/faas/Dockerfile" "$AEMCTL_ROOT/docker/faas" >/dev/null \
    || die "Could not build $FAAS_TOOLS_IMAGE"
}

faas_password() {
  faas_kubectl -n openfaas get secret basic-auth -o jsonpath='{.data.basic-auth-password}' 2>/dev/null | base64 -d 2>/dev/null
}

# faas_attach NAME: the node joins the environment's network as "openfaas".
faas_attach() {
  faas_running || return 0
  $DOCKER network inspect "aem-$1" >/dev/null 2>&1 || return 0
  $DOCKER network connect --alias openfaas "aem-$1" "$FAAS_NODE" >/dev/null 2>&1 || true
}

faas_gateway_ready() {
  faas_running && [ "$(faas_kubectl -n openfaas get deploy gateway -o jsonpath='{.status.readyReplicas}' 2>/dev/null)" -ge 1 ] 2>/dev/null
}

# --- lifecycle --------------------------------------------------------------------------------
faas_up() {
  local port="${1:-}"
  detect_runtime
  [ -n "$port" ] || port="$(faas_port)"
  echo "$port" | grep -Eq '^[0-9]+$' || die "--port needs a number"
  faas_build_tools
  mkdir -p "$(faas_dir)"
  if ! faas_exists; then
    log "Creating the OpenFaaS cluster ($FAAS_CLUSTER, k3s in Docker) - gateway on 127.0.0.1:$port"
    local img=()
    [ -z "$FAAS_K3S_IMAGE" ] || img=(--image "$FAAS_K3S_IMAGE")
    faas_tools k3d cluster create "$FAAS_CLUSTER" --servers 1 --agents 0 --no-lb --wait --timeout 300s \
      "${img[@]+"${img[@]}"}" \
      -p "127.0.0.1:$port:$FAAS_NODEPORT@server:0:direct" \
      --k3s-arg "--disable=traefik@server:0" \
      --k3s-arg "--tls-san=$FAAS_NODE@server:0" \
      --kubeconfig-update-default=false --kubeconfig-switch-context=false \
      || die "Could not create the cluster. Is port $port in use? Try: ./aemctl faas up --port 8081"
    faas_state_update '.port = ($p | tonumber)' --arg p "$port"
  elif ! faas_running; then
    log "Starting the OpenFaaS cluster"
    faas_tools k3d cluster start "$FAAS_CLUSTER" --wait --timeout 300s || die "Could not start the cluster"
  fi
  # Wait for the API.
  for _ in $(seq 1 60); do faas_kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 2; done
  # Helm keeps each release as a labelled secret: install unless a release is deployed.
  if [ -z "$(faas_kubectl -n openfaas get secret -l owner=helm,name=openfaas,status=deployed -o name 2>/dev/null)" ] \
     || [ "${FAAS_UPGRADE:-0}" = 1 ]; then
    log "Installing OpenFaaS CE (helm chart openfaas/openfaas${AEMCTL_FAAS_CHART_VERSION:+ $AEMCTL_FAAS_CHART_VERSION})"
    warn "OpenFaaS Community Edition is licensed for personal use or a limited commercial trial.
  Check https://github.com/openfaas/faas/blob/master/EULA.md before using it at a company."
    faas_kubectl create namespace openfaas-fn >/dev/null 2>&1 || true   # the chart expects it
    FAAS_TOOLS_ENV="CHART_VERSION" CHART_VERSION="${AEMCTL_FAAS_CHART_VERSION:-}" faas_tools bash -c '
      set -e
      k3d kubeconfig get '"$FAAS_CLUSTER"' > /tmp/kubeconfig
      sed -i "s#server: .*#server: https://'"$FAAS_NODE"':6443#" /tmp/kubeconfig
      export KUBECONFIG=/tmp/kubeconfig
      helm repo add openfaas https://openfaas.github.io/faas-netes/ >/dev/null
      helm repo update >/dev/null
      helm upgrade --install openfaas openfaas/openfaas ${CHART_VERSION:+--version "$CHART_VERSION"} \
        --namespace openfaas --create-namespace \
        --set functionNamespace=openfaas-fn --set generateBasicAuth=true \
        --set functions.imagePullPolicy=IfNotPresent --set openfaasImagePullPolicy=IfNotPresent \
        --wait --timeout 10m >/dev/null' || die "OpenFaaS install failed (see above)"
  fi
  log "Waiting for the OpenFaaS gateway"
  faas_kubectl -n openfaas rollout status deploy/gateway --timeout=300s >/dev/null || die "The gateway did not become ready"
  local n
  for n in $(registry_names); do faas_attach "$n"; done
  if declare -F domains_refresh >/dev/null; then domains_refresh; fi
  ok "OpenFaaS is ready"
  faas_summary
}

faas_summary() {
  local port; port="$(faas_port)"
  echo "  Gateway (this machine):  http://127.0.0.1:$port/ui/   user admin, password: ./aemctl faas password"
  if declare -F domains_enabled >/dev/null && domains_enabled; then
    echo "  Gateway (local domain):  $(domains_url "gateway.openfaas.$DOMAIN_SUFFIX")/ui/"
  fi
  echo "  From AEM (any env):      http://openfaas:$FAAS_NODEPORT/function/<name>"
  echo "  Deploy functions:        ./aemctl faas deploy --repo URL --ref main --path functions"
}

faas_stop() {
  detect_runtime
  faas_exists || { echo "OpenFaaS is not installed."; return 0; }
  faas_build_tools
  faas_tools k3d cluster stop "$FAAS_CLUSTER" >/dev/null || die "Could not stop the cluster"
  ok "OpenFaaS stopped (functions are kept; start again with ./aemctl faas up)"
}

faas_delete() {
  detect_runtime
  local n
  for n in $(registry_names); do
    $DOCKER network disconnect -f "aem-$n" "$FAAS_NODE" >/dev/null 2>&1 || true
  done
  if faas_exists; then
    faas_build_tools
    FAAS_TOOLS_NONET=1 faas_tools k3d cluster delete "$FAAS_CLUSTER" || die "Could not delete the cluster"
  fi
  rm -rf "$(faas_dir)/releases"
  faas_state_update 'del(.active)'
  if declare -F domains_refresh >/dev/null; then domains_refresh; fi
  ok "OpenFaaS removed (deploy settings and history are kept in $(faas_state_file))"
}

# --- functions from git ---------------------------------------------------------------------
_faas_lock() {
  local l; l="$(faas_dir)/.lock"
  mkdir -p "$(faas_dir)"
  if ! mkdir "$l" 2>/dev/null; then
    local pid; pid="$(cat "$l/pid" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then die "Another OpenFaaS deploy is running (pid $pid)."; fi
    rm -rf "$l"; mkdir "$l" || die "Could not lock $l"
  fi
  echo $$ > "$l/pid"
  # shellcheck disable=SC2064
  trap "rm -rf '$l'" EXIT
}

faas_record() {  # faas_record ACTION STATUS RELEASE MESSAGE
  faas_state_update '
    .history = ([{time: (now | todate), action: $a, status: $s, release: $r, repo: .settings.repo,
                  ref: .settings.ref, path: .settings.path, commit: $c, subject: $subj, author: $au,
                  functions: $fns, message: $m}] + (.history // []))[:30]' \
    --arg a "$1" --arg s "$2" --arg r "${3:-}" --arg m "${4:-}" --arg c "${DISP_COMMIT:-}" \
    --arg subj "${DISP_SUBJECT:-}" --arg au "${DISP_AUTHOR:-}" --arg fns "${FAAS_FNS:-}"
}

# faas_deploy_file REL FILE: deploy REL/FILE through the gateway and wait for every function.
faas_deploy_file() {
  local rel="$1" file="$2" pw fn
  pw="$(faas_password)"; [ -n "$pw" ] || { warn "Could not read the gateway password"; return 1; }
  local out rc=0
  out="$(FAAS_WORKDIR="$rel" FAAS_TOOLS_ENV="FAAS_PW" FAAS_PW="$pw" faas_tools bash -c '
    set -e
    printf "%s" "$FAAS_PW" | faas-cli login -g '"$FAAS_GW"' -u admin --password-stdin >/dev/null
    faas-cli deploy -f '"$file"' -g '"$FAAS_GW"'' 2>&1)" || rc=$?
  printf '%s\n' "$out" | grep -v "not using an encrypted connection" >&2
  if printf '%s' "$out" | grep -q "only allows public images"; then
    FAAS_FAIL_REASON="OpenFaaS CE runs only public images"
    warn "OpenFaaS Community Edition only runs images that anyone can pull (e.g. public on ghcr.io or Docker Hub).
  Publish the function images from your CI and name them in stack.yml, or use a licensed OpenFaaS
  (Standard) to run private or locally built images."
    return 1
  fi
  if [ "$rc" -ne 0 ] || printf '%s' "$out" | grep -q "failed to deploy"; then return 1; fi
  for fn in $(FAAS_WORKDIR="$rel" faas_tools yq '.functions | keys | .[]' "$file"); do
    log "Waiting for function $fn"
    faas_kubectl -n openfaas-fn rollout status "deploy/$fn" --timeout="${FAAS_VERIFY_TIMEOUT}s" || return 1
  done
}

faas_deploy() {
  local repo="" ref="" path="" file="" build_only=false build=false
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --ref) ref="${2:-}"; shift 2 ;;
      --path) path="${2:-}"; shift 2 ;;
      --file) file="${2:-}"; shift 2 ;;
      --build) build=true; shift ;;
      --build-only) build_only=true; build=true; shift ;;
      *) die "Unknown option for faas deploy: $1" ;;
    esac
  done
  local cur; cur="$(faas_state)"
  [ -n "$repo" ] || repo="$(jq -r '.settings.repo // empty' <<<"$cur")"
  [ -n "$ref" ] || ref="$(jq -r '.settings.ref // "main"' <<<"$cur")"
  [ -n "$path" ] || path="$(jq -r '.settings.path // "."' <<<"$cur")"
  [ -n "$file" ] || file="$(jq -r '.settings.file // empty' <<<"$cur")"
  [ -n "$repo" ] || die "No repository yet: ./aemctl faas deploy --repo URL [--ref main] [--path folder-with-stack.yml]"
  disp_valid_repo "$repo" || die "Invalid repository URL: $repo"
  disp_valid_ref "$ref" || die "Invalid branch/tag/commit: $ref"
  disp_valid_path "$path" || die "Invalid folder: $path"
  path="$(disp_norm_path "$path")"
  [ -z "$file" ] || printf '%s' "$file" | grep -Eq '^[A-Za-z0-9._-]+\.ya?ml$' || die "--file must be a .yml file name in the folder"
  detect_runtime
  if [ "$build_only" = false ]; then faas_gateway_ready || die "OpenFaaS is not running. Start it with: ./aemctl faas up"; fi
  faas_build_tools
  _faas_lock
  local rels; rels="$(faas_dir)/releases"

  log "[1/5] Fetch: $repo @ $ref, folder $path"
  if ! disp_fetch "$repo" "$ref" "$path" "$rels" "${file:-stack.yml|stack.yaml}"; then
    faas_record deploy fetch-failed "" "git fetch/checkout failed"; die "Fetch failed; nothing changed."
  fi
  faas_state_update '.settings = {repo: $r, ref: $f, path: $p, file: $fl}' \
    --arg r "$repo" --arg f "$ref" --arg p "$path" --arg fl "$file"
  local id="$DISP_RELEASE" rel="$rels/$DISP_RELEASE"
  [ -n "$file" ] || { file=stack.yml; [ -f "$rel/$file" ] || file=stack.yaml; }
  ok "Commit $(echo "$DISP_COMMIT" | cut -c1-10): $DISP_SUBJECT ($DISP_AUTHOR)"

  local fns
  fns="$(FAAS_WORKDIR="$rel" faas_tools yq '.functions | to_entries | .[] | .key + " " + (.value.lang // "-") + " " + .value.image + " " + ((.value.skip_build // false) | tostring)' "$file")" \
    || { faas_record deploy build-failed "$id" "invalid $file"; rm -rf "$rel"; die "Could not read $file"; }
  [ -n "$fns" ] || { faas_record deploy build-failed "$id" "no functions in $file"; rm -rf "$rel"; die "No functions in $file"; }
  local fn image skip bad=""
  while read -r fn _; do
    [[ "$fn" =~ $FAAS_FN_RE ]] || bad="$bad $fn"
  done <<<"$fns"
  [ -z "$bad" ] || { faas_record deploy build-failed "$id" "invalid function names:$bad"; rm -rf "$rel"; die "Invalid function names (lowercase letters, digits, -):$bad"; }
  FAAS_FNS="$(awk '{print $1}' <<<"$fns" | tr '\n' ' ' | sed 's/ $//')"
  if [ "$build" = false ]; then
    # Default: deploy the images named in the stack file (published by your CI). OpenFaaS CE
    # only runs public images; building from source (--build) needs a licensed OpenFaaS.
    log "[2/5] Build: skipped, using the images named in $file (--build to build from source)"
    fns="$(awk '{print $1, $2, $3, "true"}' <<<"$fns")"
  else
    log "[2/5] Build (faas-cli build)"
  fi
  if [ "$build" = true ] && ! FAAS_WORKDIR="$rel" faas_tools bash -c '
      set -e
      f='"$file"'
      if yq -e ".configuration.templates" "$f" >/dev/null 2>&1; then faas-cli template pull stack -f "$f"; fi
      for lang in $(yq ".functions[] | select((.skip_build // false) != true) | .lang" "$f" | sort -u); do
        [ -d "template/$lang" ] || faas-cli template store pull "$lang" || faas-cli template pull
      done
      faas-cli build -f "$f"'; then
    faas_record deploy build-failed "$id" "faas-cli build failed"; rm -rf "$rel"
    die "Build failed; nothing was deployed."
  fi

  # Images get a unique tag per release, so k3s runs exactly what was built.
  local tag deploy_file="deploy.yml" expr=""
  tag="$(echo "$id" | tr 'A-Z' 'a-z')"
  local imported=()
  while read -r fn _ image skip; do
    [ "$skip" = true ] && continue
    $DOCKER tag "$image" "aem-faas/$fn:$tag" || { faas_record deploy build-failed "$id" "image $image missing"; die "Image $image was not built"; }
    imported+=("aem-faas/$fn:$tag")
    expr="$expr | .functions.\"$fn\".image = \"aem-faas/$fn:$tag\""
  done <<<"$fns"
  FAAS_WORKDIR="$rel" faas_tools yq "del(.provider.gateway)${expr}" "$file" > "$rel/$deploy_file" \
    || die "Could not write $deploy_file"
  echo "${imported[*]+"${imported[*]}"}" > "$rel/.images"

  if [ "$build_only" = true ]; then
    ok "Build passed (--build-only): nothing was deployed"
    faas_record build validated "$id" "build only"
    for image in "${imported[@]+"${imported[@]}"}"; do $DOCKER rmi "$image" >/dev/null 2>&1 || true; done
    rm -rf "$rel"
    return 0
  fi

  if [ ${#imported[@]} -eq 0 ]; then
    log "[3/5] Import: nothing to import (images are pulled by the cluster)"
  else
    log "[3/5] Import images into the cluster"
    faas_tools k3d image import -c "$FAAS_CLUSTER" "${imported[@]}" || { faas_record deploy failed "$id" "image import failed"; die "Image import failed"; }
  fi

  log "[4/5] Deploy: $FAAS_FNS"
  FAAS_FAIL_REASON=""
  local prev; prev="$(faas_state | jq -r '.active // empty')"
  if faas_deploy_file "$rel" "$deploy_file"; then
    log "[5/5] Verify: all functions are running"
    faas_state_update '.active = $r' --arg r "$id"
    faas_record deploy deployed "$id" ""
    faas_prune
    ok "Deployed $id"
    echo "  From AEM: http://openfaas:$FAAS_NODEPORT/function/<name>   ($FAAS_FNS)"
    return 0
  fi
  if [ -n "$prev" ] && [ -f "$rels/$prev/$deploy_file" ]; then
    warn "The new functions did not start: redeploying the previous release $prev"
    faas_deploy_file "$rels/$prev" "$deploy_file" || warn "The previous release did not start either."
    faas_record deploy rolled-back "$id" "${FAAS_FAIL_REASON:-functions did not start}; previous release $prev redeployed"
    die "Deploy failed and was rolled back. Logs: ./aemctl faas logs <function>"
  fi
  faas_record deploy failed "$id" "${FAAS_FAIL_REASON:-functions did not start}"
  die "Deploy failed. Logs: ./aemctl faas logs <function>"
}

faas_prune() {
  local rels keep active n=0 r
  rels="$(faas_dir)/releases"; keep="$FAAS_KEEP"; active="$(faas_state | jq -r '.active // empty')"
  for r in $(disp_releases "$rels"); do
    n=$((n + 1))
    [ "$n" -le "$keep" ] || [ "$r" = "$active" ] && continue
    local img
    for img in $(cat "$rels/$r/.images" 2>/dev/null); do $DOCKER rmi "$img" >/dev/null 2>&1 || true; done
    rm -rf "${rels:?}/$r"
  done
}

faas_remove() {
  local fn="${1:-}" pw
  [[ "$fn" =~ $FAAS_FN_RE ]] || die "Usage: ./aemctl faas remove <function>"
  detect_runtime
  faas_gateway_ready || die "OpenFaaS is not running."
  faas_build_tools
  pw="$(faas_password)"
  FAAS_TOOLS_ENV="FAAS_PW" FAAS_PW="$pw" faas_tools bash -c '
    set -e
    printf "%s" "$FAAS_PW" | faas-cli login -g '"$FAAS_GW"' -u admin --password-stdin >/dev/null
    faas-cli remove '"$fn"' -g '"$FAAS_GW"'' || die "Could not remove $fn"
  FAAS_FNS="$fn" faas_record remove removed "" ""
  ok "Removed function $fn"
}

# --- status -------------------------------------------------------------------------------------
faas_status_json() {
  detect_runtime
  local st fns='[]' ready=false
  st="$(ctr_state "$FAAS_NODE")"
  if [ "$st" = running ]; then
    faas_gateway_ready && ready=true
    fns="$(faas_kubectl -n openfaas-fn get deploy -o json 2>/dev/null | jq -c '[.items[] | {
      name: .metadata.name, image: .spec.template.spec.containers[0].image,
      replicas: (.spec.replicas // 0), available: (.status.availableReplicas // 0)}]' 2>/dev/null || echo '[]')"
  fi
  local dom=""
  if declare -F domains_enabled >/dev/null && domains_enabled; then dom="$(domains_url "gateway.openfaas.$DOMAIN_SUFFIX")"; fi
  faas_state | jq --arg st "$st" --argjson ready "$ready" --argjson fns "$fns" --arg port "$(faas_port)" \
    --arg aem "http://openfaas:$FAAS_NODEPORT" --arg dom "$dom" --arg rels "$(disp_releases "$(faas_dir)/releases" | tr '\n' ' ')" '
    {state: $st, gateway_ready: $ready, port: ($port | tonumber), url: ("http://127.0.0.1:" + $port),
     domain_url: (if $dom == "" then null else $dom end), aem_url: $aem, functions: $fns,
     settings: (.settings // {}), active: (.active // null),
     history: [(.history // [])[] | . as $h | . + {available: ($h.release != "" and (($rels | split(" ")) | index($h.release)) != null)}]}'
}

faas_status() {
  local j; j="$(faas_status_json)"
  jq -r '
    "OpenFaaS: \(.state)\(if .gateway_ready then " (gateway ready)" else "" end)",
    (if .state == "running" then
      "  Gateway: \(.url)/ui/\(if .domain_url then "  or  " + .domain_url + "/ui/" else "" end)   (user admin, ./aemctl faas password)",
      "  From AEM: \(.aem_url)/function/<name>" else empty end),
    (if .settings.repo then "  Source: \(.settings.repo) @ \(.settings.ref) · \(.settings.path)" else empty end),
    (if (.functions | length) > 0 then "  Functions:", (.functions[] | "    \(.name)  \(.available)/\(.replicas) ready  \(.image)") else empty end),
    (if (.history | length) > 0 then "  History:", (.history[:10][] | "    \(.time)  \(.action) \(.status)  \(.commit[0:7] // "")  \(.functions // "")  \(.message // "")") else empty end)' <<<"$j"
}

cmd_faas() {
  local sub="${1:-status}"; shift || true
  case "$sub" in
    up|start)
      local port=""
      while [ $# -gt 0 ]; do
        case "$1" in
          --port) port="${2:-}"; shift 2 ;;
          --upgrade) export FAAS_UPGRADE=1; shift ;;
          *) die "Unknown option for faas up: $1" ;;
        esac
      done
      faas_up "$port" ;;
    stop) faas_stop ;;
    delete|destroy) faas_delete ;;
    deploy) faas_deploy "$@" ;;
    remove|rm) faas_remove "$@" ;;
    logs)
      local fn="${1:-}" tail=200
      [[ "$fn" =~ $FAAS_FN_RE ]] || die "Usage: ./aemctl faas logs <function> [--tail N]"
      [ "${2:-}" != --tail ] || tail="${3:-200}"
      echo "$tail" | grep -Eq '^[0-9]+$' || die "--tail needs a number"
      detect_runtime; faas_running || die "OpenFaaS is not running."
      faas_kubectl -n openfaas-fn logs "deploy/$fn" --tail "$tail" --all-containers ;;
    password) detect_runtime; faas_running || die "OpenFaaS is not running."; faas_password; echo ;;
    status|history)
      if [ "${1:-}" = --json ]; then faas_status_json; else faas_status; fi ;;
    *) die "Usage: ./aemctl faas up [--port 8080] | stop | delete | status [--json] | password
       | deploy [--repo URL] [--ref REF] [--path FOLDER] [--file stack.yml] [--build | --build-only]
       | remove <function> | logs <function> [--tail N]" ;;
  esac
}
