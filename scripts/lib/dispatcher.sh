#!/usr/bin/env bash
# shellcheck disable=SC2016  # jq filters use $vars on purpose
# Dispatcher config pipeline, like the Cloud Manager web tier config pipeline:
#
#   1 fetch     shallow, sparse git checkout of one folder (repo + branch/tag/commit + path)
#   2 validate  SDK validate.sh: validator, httpd -t in the dispatcher image, immutability check
#   3 deploy    point the env's DISPATCHER_SRC at the new release and recreate the dispatcher only
#   4 verify    the dispatcher must answer; otherwise the previous config is put back
#   5 record    history in envs/registry.json (.envs[name].dispatcher_deploy)
#
# Each deploy is an immutable folder envs/<env>/dispatcher/releases/<id>, id = <UTC time>-<commit>.
# Rollback = point DISPATCHER_SRC at an older release. The last AEMCTL_DISPATCHER_KEEP releases
# (default 5) plus the active one are kept.
#
# Git credentials: whatever git/ssh use on this machine (SSH agent, credential helper).
#   AEMCTL_GIT_CREDENTIALS=FILE  read-only git-credentials file: https://user:token@host[/org[/repo.git]]
#                                (default: .secrets/git-credentials, managed in the web UI)
#                                lines, most specific wins (see scripts/git-credential-file)
#   AEMCTL_GIT_SSH_ACCEPT_NEW=1  trust new SSH host keys on first use (set in the web UI container)
#   AEMCTL_GIT_ALLOW_PROTOCOL    git transports allowed (default https:ssh:file)

DISP_KEEP="${AEMCTL_DISPATCHER_KEEP:-5}"
DISP_VERIFY_TIMEOUT="${AEMCTL_DISPATCHER_VERIFY_TIMEOUT:-120}"
DISP_HISTORY_MAX=30
DISP_RELEASE_RE='^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{4,40}(-[0-9]+)?$'

disp_dir() { echo "$ENVS_DIR/$1/dispatcher"; }

# --- input checks (also used by the tests; the web UI applies the same rules) ----------------
# disp_valid_repo URL [ALLOW_LOCAL=1]: https://, ssh://, user@host:path, or (CLI) file:// / local dir.
disp_valid_repo() {
  local u="$1" local_ok="${2:-1}"
  case "$u" in ''|-*|*[[:space:]]*|*::*) return 1 ;; esac
  case "$u" in
    https://?*|ssh://?*) return 0 ;;
    file://?*) [ "$local_ok" = 1 ] ;;
    /*) [ "$local_ok" = 1 ] && [ -d "$u" ] ;;
    *) printf '%s' "$u" | grep -Eq '^[A-Za-z0-9._-]+@[A-Za-z0-9.-]+:[A-Za-z0-9._~/-]+$' ;;
  esac
}

# Branch, tag or commit.
disp_valid_ref() {
  case "$1" in ''|-*|/*|*/|*..*|*//*|*.lock|*@\{*) return 1 ;; esac
  printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._/+-]{1,200}$'
}

# Folder inside the repository ("." = repository root).
disp_valid_path() {
  [ "$1" = . ] && return 0
  case "$1" in ''|/*|-*) return 1 ;; esac
  case "/$1/" in */../*|*/./*|*/.git/*) return 1 ;; esac
  [ "${#1}" -le 300 ] && printf '%s' "$1" | grep -Eq '^[A-Za-z0-9._/@+-]+$'
}

# "./dispatcher/src/" -> "dispatcher/src"
disp_norm_path() {
  local p="$1"
  while :; do case "$p" in ./*) p="${p#./}" ;; */) p="${p%/}" ;; *) break ;; esac; done
  echo "${p:-.}"
}

# --- git -------------------------------------------------------------------------------------
_disp_git_env() {
  export GIT_ALLOW_PROTOCOL="${AEMCTL_GIT_ALLOW_PROTOCOL:-https:ssh:file}"
  # No terminal (web UI, CI): fail instead of waiting for a password prompt.
  if [ ! -t 0 ]; then
    export GIT_TERMINAL_PROMPT=0
    if [ -z "${GIT_SSH_COMMAND:-}" ]; then
      local o="ssh -o BatchMode=yes"
      if [ "${AEMCTL_GIT_SSH_ACCEPT_NEW:-0}" = 1 ]; then
        mkdir -p "$BUILD_DIR"
        o="$o -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile='$BUILD_DIR/ssh_known_hosts'"
      fi
      export GIT_SSH_COMMAND="$o"
    fi
  fi
}

_disp_git() {
  # Default: the file managed in the web UI (Git credentials), if there is one.
  if [ -z "${AEMCTL_GIT_CREDENTIALS:-}" ] && [ -f "$AEMCTL_ROOT/.secrets/git-credentials" ]; then
    AEMCTL_GIT_CREDENTIALS="$AEMCTL_ROOT/.secrets/git-credentials"
  fi
  if [ -n "${AEMCTL_GIT_CREDENTIALS:-}" ]; then
    export AEMCTL_GIT_CREDENTIALS
    # Read-only helper: answers "get" from the file (per repository, then per host), never writes.
    # useHttpPath sends the repository path to the helper so per-repository lines can match.
    git -c safe.directory='*' -c advice.detachedHead=false -c credential.helper= \
      -c credential.useHttpPath=true \
      -c "credential.helper=!'$AEMCTL_ROOT/scripts/git-credential-file'" "$@"
  else
    git -c safe.directory='*' -c advice.detachedHead=false "$@"
  fi
}

# disp_fetch URL REF PATH RELEASES_DIR [REQUIRED_FILE[|ALTERNATIVE...]]
# Checks out PATH of URL at REF and copies it to RELEASES_DIR/<id>. Sets DISP_RELEASE (id),
# DISP_COMMIT, DISP_SUBJECT, DISP_AUTHOR, DISP_DATE. Returns 1 (with a message) on failure.
disp_fetch() {
  local url="$1" ref="$2" path="$3" parent="$4" w filt="" wr sr id base n
  have git || { warn "git is not installed (macOS: xcode-select --install, Oracle Linux: sudo dnf install -y git)."; return 1; }
  _disp_git_env
  mkdir -p "$parent"
  w="$parent/.work.$$"
  rm -rf "$w" "$w.err"; mkdir -p "$w"
  case "$url" in https://*|ssh://*|*@*:*) filt="--filter=blob:none" ;; esac
  {
    _disp_git -C "$w" init -q &&
    _disp_git -C "$w" remote add origin "$url" &&
    { [ "$path" = . ] || _disp_git -C "$w" sparse-checkout set "$path"; }
  } >"$w.err" 2>&1 || { sed 's/^/    /' "$w.err" >&2; rm -rf "$w" "$w.err"; warn "Could not prepare the git checkout."; return 1; }
  log "Fetching '$ref' from $url"
  # shellcheck disable=SC2086
  if ! _disp_git -C "$w" fetch -q --depth 1 $filt origin "$ref" >"$w.err" 2>&1; then
    sed 's/^/    /' "$w.err" >&2
    rm -rf "$w" "$w.err"
    warn "git fetch failed. Check the repository URL and that '$ref' exists.
  Private repository? SSH: your key must be loaded in ssh-agent (ssh-add) and, for the web UI,
  started with './aemctl ui start --git-ssh'. HTTPS: use a token in a git-credentials file
  (AEMCTL_GIT_CREDENTIALS, or './aemctl ui start --git-credentials FILE')."
    return 1
  fi
  if ! _disp_git -C "$w" checkout -q FETCH_HEAD >"$w.err" 2>&1; then
    sed 's/^/    /' "$w.err" >&2; rm -rf "$w" "$w.err"; warn "git checkout failed."; return 1
  fi
  DISP_COMMIT="$(_disp_git -C "$w" rev-parse HEAD)"
  DISP_SUBJECT="$(_disp_git -C "$w" log -1 --format=%s)"
  DISP_AUTHOR="$(_disp_git -C "$w" log -1 --format=%an)"
  DISP_DATE="$(_disp_git -C "$w" log -1 --format=%cI)"
  if [ ! -d "$w/$path" ]; then
    rm -rf "$w" "$w.err"; warn "Folder '$path' does not exist in $url at '$ref'."; return 1
  fi
  wr="$(cd "$w" && pwd -P)"; sr="$(cd "$w/$path" && pwd -P)"
  case "$sr" in "$wr"|"$wr"/*) ;; *) rm -rf "$w" "$w.err"; warn "'$path' points outside the repository."; return 1 ;; esac
  # The folder must hold the expected file (alternatives separated by |).
  local req="${5:-conf.dispatcher.d/dispatcher.any}" r found=""
  for r in $(echo "$req" | tr '|' ' '); do [ -f "$sr/$r" ] && { found="$r"; break; }; done
  if [ -z "$found" ]; then
    rm -rf "$w" "$w.err"
    if [ -z "${5:-}" ]; then
      warn "No conf.dispatcher.d/dispatcher.any in '$path' at $(echo "$DISP_COMMIT" | cut -c1-10): is it the dispatcher src folder?"
    else
      warn "No $(echo "$req" | sed 's/|/ or /g') in '$path' at $(echo "$DISP_COMMIT" | cut -c1-10)."
    fi
    return 1
  fi
  base="$(date -u +%Y%m%dT%H%M%SZ)-$(echo "$DISP_COMMIT" | cut -c1-10)"; id="$base"; n=1
  while [ -e "$parent/$id" ]; do n=$((n + 1)); id="$base-$n"; done
  rm -rf "$parent/$id.tmp"; mkdir -p "$parent/$id.tmp"
  # cp -R keeps symlinks as links (enabled_vhosts -> ../available_vhosts).
  cp -R "$sr/." "$parent/$id.tmp/"
  rm -rf "$parent/$id.tmp/.git"
  chmod -R a+rX "$parent/$id.tmp" 2>/dev/null || true   # readable by the dispatcher container
  mv "$parent/$id.tmp" "$parent/$id"
  rm -rf "$w" "$w.err"
  DISP_RELEASE="$id"
}

# disp_releases DIR -> release ids, newest first
disp_releases() {
  [ -d "$1" ] || return 0
  local d
  for d in "$1"/*; do
    [ -d "$d" ] && printf '%s\n' "${d##*/}"
  done | grep -E "$DISP_RELEASE_RE" | LC_ALL=C sort -r || true
}

# disp_prune DIR KEEP [ID...]: delete all but the newest KEEP releases and the given ids.
disp_prune() {
  local dir="$1" keep="$2" n=0 d k skip; shift 2
  for d in $(disp_releases "$dir"); do
    n=$((n + 1))
    [ "$n" -le "$keep" ] && continue
    skip=0
    for k in "$@"; do [ "$k" = "$d" ] && skip=1; done
    [ "$skip" = 1 ] || rm -rf "${dir:?}/$d"
  done
}

# --- registry state --------------------------------------------------------------------------
disp_cfg() { registry_get "$1" '.dispatcher_deploy // {}'; }

# disp_cfg_update NAME JQ_FILTER [jq args...]: update .dispatcher_deploy with a jq filter.
disp_cfg_update() {
  local name="$1" f="$2" cur; shift 2
  cur="$(disp_cfg "$name" | jq -c "$@" "$f")" || die "Could not update the dispatcher deploy state."
  registry_set "$name" dispatcher_deploy "$cur"
}

# disp_record NAME ACTION STATUS [RELEASE] [MESSAGE]: add a history entry (uses DISP_* commit vars).
disp_record() {
  local e
  e="$(jq -cn --arg a "$2" --arg s "$3" --arg id "${4:-}" --arg msg "${5:-}" \
        --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg repo "${DISP_REPO:-}" --arg ref "${DISP_REF:-}" \
        --arg path "${DISP_PATH:-}" --arg c "${DISP_COMMIT:-}" --arg sub "${DISP_SUBJECT:-}" \
        --arg au "${DISP_AUTHOR:-}" --arg cd "${DISP_DATE:-}" --arg log "${DISP_LOG:-}" \
        '{time: $t, action: $a, status: $s, release: $id, repo: $repo, ref: $ref, path: $path,
          commit: $c, subject: $sub, author: $au, commit_date: $cd, message: $msg, log: $log}')"
  disp_cfg_update "$1" '.history = ([$e] + (.history // []))[:$max]' --argjson e "$e" --argjson max "$DISP_HISTORY_MAX"
}

# --- deploy helpers ----------------------------------------------------------------------------
_disp_lock() {
  local d pid
  d="$(disp_dir "$1")/.lock"
  mkdir -p "$(dirname "$d")"
  if ! mkdir "$d" 2>/dev/null; then
    pid="$(cat "$d/pid" 2>/dev/null || true)"
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      die "A dispatcher deploy is already running for '$1' (pid $pid)."
    fi
    rm -rf "$d"; mkdir "$d" || die "Could not lock $d"
  fi
  echo "$$" > "$d/pid"
  DISP_LOCK="$d"
  trap '[ -z "${DISP_LOCK:-}" ] || rm -rf "$DISP_LOCK"' EXIT
}

_disp_need() {
  need_env "$1"
  [ "$(env_get "$1" DISPATCHER_ENABLED)" = "true" ] || die "'$1' has no dispatcher (it was created with --no-dispatcher)."
}

# Point the env at a config folder (envs/<env>/.env + registry).
_disp_set_src() {
  env_set "$1" DISPATCHER_SRC "$2"
  registry_set "$1" extra "$(registry_get "$1" '.extra // {}' | jq -c --arg d "$2" '.dispatcher_src = $d')"
}

# Recreate the dispatcher with the env's current DISPATCHER_SRC. Returns 2 when the env is not
# running (the new config is then used on the next start).
_disp_apply() {
  [ "$(ctr_state "$(ctr_name "$1" publish)")" = running ] || return 2
  env_compose "$1" up -d --no-deps --force-recreate dispatcher
}

_disp_http_code() {
  $DOCKER exec "$(ctr_name "$1" publish)" curl -s -o /dev/null --max-time 10 -w '%{http_code}' \
    http://dispatcher:80/ 2>/dev/null || true
}

# disp_verify NAME: the new dispatcher container must keep running and answer HTTP.
# Returns 0 ok, 1 failed, 3 still waiting for publish (AEM not answering yet: config not tested live).
disp_verify() {
  local name="$1" c start el st rc rc0 code
  c="$(ctr_name "$name" dispatcher)"
  rc0="$($DOCKER inspect --format '{{.RestartCount}}' "$c" 2>/dev/null || echo 0)"
  start="$(date +%s)"
  while :; do
    sleep 3
    el=$(( $(date +%s) - start ))
    st="$(ctr_state "$c")"
    rc="$($DOCKER inspect --format '{{.RestartCount}}' "$c" 2>/dev/null || echo 0)"
    case "$st" in
      running|created|restarting) ;;
      *) warn "dispatcher container is $st"; break ;;
    esac
    if [ "$rc" != "$rc0" ]; then warn "dispatcher container restarted (config error?)"; break; fi
    if [ "$st" = running ]; then
      code="$(_disp_http_code "$name")"
      case "$code" in
        ''|000) ;;
        502|503|504) ok "dispatcher is up (HTTP $code: publish is not serving this page yet)"; return 0 ;;
        *) ok "dispatcher answers (HTTP $code after ${el}s)"; return 0 ;;
      esac
    fi
    if [ "$el" -ge "$DISP_VERIFY_TIMEOUT" ]; then
      # The SDK entrypoint starts httpd only once publish:4503 answers.
      if [ "$st" = running ] && $DOCKER logs --tail 3 "$c" 2>&1 | grep -q 'wait until port .* is available'; then
        warn "dispatcher is waiting for publish (AEM is not answering on 4503 yet): the config passed validation but was not tested live"
        return 3
      fi
      warn "dispatcher did not answer within ${DISP_VERIFY_TIMEOUT}s"; break
    fi
  done
  warn "last dispatcher log lines:"
  $DOCKER logs --tail 40 "$c" 2>&1 | sed 's/^/    /' >&2 || true
  return 1
}

# Validation with the SDK dispatcher tools (from the last ./aemctl build --aem sdk).
disp_validate() {
  local rel="$1" logf="$2" tools=""
  if [ "${AEMCTL_SKIP_DISPATCHER_VALIDATE:-0}" = 1 ]; then
    warn "Skipping validation (AEMCTL_SKIP_DISPATCHER_VALIDATE=1)"; return 0
  fi
  [ -f "$CURRENT_FILE" ] && tools="$(sed -nE 's/^DISPATCHER_TOOLS_DIR=(.*)$/\1/p' "$CURRENT_FILE" | tail -n1)"
  if [ -z "$tools" ] || [ ! -x "$tools/bin/validate.sh" ]; then
    warn "Validation needs the AEM SDK dispatcher tools: run './aemctl build --aem sdk'
  (or set AEMCTL_SKIP_DISPATCHER_VALIDATE=1 to deploy without validation)."
    return 1
  fi
  ( validate_dispatcher "$(dirname "$tools")" "$rel" "$logf" )
}

# --- commands ------------------------------------------------------------------------------------
disp_deploy() {
  local name="${1:-}"; shift || true
  local repo="" ref="" path="" vonly=false cfg rels prev rc=0 short logf
  while [ $# -gt 0 ]; do
    case "$1" in
      --repo) repo="${2:-}"; shift 2 ;;
      --ref|--branch) ref="${2:-}"; shift 2 ;;
      --path) path="${2:-}"; shift 2 ;;
      --validate-only) vonly=true; shift ;;
      *) die "Unknown option for dispatcher deploy: $1" ;;
    esac
  done
  _disp_need "$name"; detect_runtime
  cfg="$(disp_cfg "$name")"
  [ -n "$repo" ] || repo="$(printf '%s' "$cfg" | jq -r '.repo // ""')"
  [ -n "$ref" ] || ref="$(printf '%s' "$cfg" | jq -r '.ref // "main"')"
  [ -n "$path" ] || path="$(printf '%s' "$cfg" | jq -r '.path // "dispatcher/src"')"
  path="$(disp_norm_path "$path")"
  [ -n "$repo" ] || die "No repository configured for '$name'. Pass --repo URL [--ref BRANCH] [--path FOLDER] (saved for next time)."
  disp_valid_repo "$repo" || die "Invalid repository '$repo': use https://..., ssh://..., git@host:org/repo.git, file://... or a local folder."
  disp_valid_ref "$ref" || die "Invalid branch/tag/commit '$ref'."
  disp_valid_path "$path" || die "Invalid folder '$path': a relative path inside the repository, e.g. dispatcher/src."
  _disp_lock "$name"
  DISP_REPO="$repo"; DISP_REF="$ref"; DISP_PATH="$path"; DISP_COMMIT=""; DISP_LOG=""
  rels="$(disp_dir "$name")/releases"

  log "[1/5] Fetch: $repo @ $ref, folder $path"
  if ! disp_fetch "$repo" "$ref" "$path" "$rels"; then
    disp_record "$name" deploy fetch-failed "" "git fetch/checkout failed"
    die "Fetch failed - nothing changed on '$name'."
  fi
  disp_cfg_update "$name" '.repo = $r | .ref = $f | .path = $p' --arg r "$repo" --arg f "$ref" --arg p "$path"
  short="$(echo "$DISP_COMMIT" | cut -c1-10)"
  ok "commit $short \"$DISP_SUBJECT\" ($DISP_AUTHOR) -> release $DISP_RELEASE"

  log "[2/5] Validate"
  logf="$(disp_dir "$name")/logs/$DISP_RELEASE-validate.log"; DISP_LOG="$logf"
  if ! disp_validate "$rels/$DISP_RELEASE" "$logf"; then
    rm -rf "${rels:?}/$DISP_RELEASE"
    disp_record "$name" deploy validation-failed "$DISP_RELEASE" "validation failed"
    die "Validation failed - nothing changed on '$name'."
  fi
  if [ "$vonly" = true ]; then
    rm -rf "${rels:?}/$DISP_RELEASE"
    disp_record "$name" validate validated "$DISP_RELEASE" "validate only"
    ok "commit $short is valid (validate only: nothing deployed)"
    return 0
  fi

  log "[3/5] Deploy release $DISP_RELEASE"
  prev="$(env_get "$name" DISPATCHER_SRC)"
  if [ "$(printf '%s' "$cfg" | jq -r '.original_src // ""')" = "" ]; then
    disp_cfg_update "$name" '.original_src = $o' --arg o "$prev"
  fi
  _disp_set_src "$name" "$rels/$DISP_RELEASE"
  _disp_apply "$name" || rc=$?
  if [ "$rc" = 2 ]; then
    disp_cfg_update "$name" '.active = $a' --arg a "$DISP_RELEASE"
    disp_record "$name" deploy staged "$DISP_RELEASE" "environment not running: applies on next start"
    disp_prune "$rels" "$DISP_KEEP" "$DISP_RELEASE"
    ok "'$name' is not running: release $DISP_RELEASE is staged and used on the next start."
    return 0
  fi

  log "[4/5] Verify"
  local vrc=0
  [ "$rc" = 0 ] && { disp_verify "$name" || vrc=$?; }
  if [ "$rc" = 0 ] && [ "$vrc" = 3 ]; then
    disp_cfg_update "$name" '.active = $a' --arg a "$DISP_RELEASE"
    disp_record "$name" deploy deployed "$DISP_RELEASE" "not verified live: publish was not answering yet"
    disp_prune "$rels" "$DISP_KEEP" "$DISP_RELEASE" "$(basename "$prev")"
    ok "Dispatcher config $short deployed to '$name' (verify it once publish is up)"
    return 0
  fi
  if [ "$rc" != 0 ] || [ "$vrc" != 0 ]; then
    warn "New config did not start - rolling back to $prev"
    _disp_set_src "$name" "$prev"
    _disp_apply "$name" || true
    disp_verify "$name" || [ $? = 3 ] || warn "The previous config does not answer either - check './aemctl logs $name dispatcher'."
    rm -rf "${rels:?}/$DISP_RELEASE"
    disp_record "$name" deploy rolled-back "$DISP_RELEASE" "dispatcher did not start with the new config"
    die "Deploy failed - '$name' is back on the previous dispatcher config."
  fi

  log "[5/5] Record"
  disp_cfg_update "$name" '.active = $a' --arg a "$DISP_RELEASE"
  disp_record "$name" deploy deployed "$DISP_RELEASE"
  disp_prune "$rels" "$DISP_KEEP" "$DISP_RELEASE" "$(basename "$prev")"
  ok "Dispatcher config $short deployed to '$name' (http://localhost:$(env_get "$name" DISPATCHER_PORT))"
}

disp_rollback() {
  local name="${1:-}"; shift || true
  local to="" cfg rels target prev entry rc=0 active
  while [ $# -gt 0 ]; do
    case "$1" in
      --to) to="${2:-}"; shift 2 ;;
      *) die "Unknown option for dispatcher rollback: $1" ;;
    esac
  done
  _disp_need "$name"; detect_runtime
  _disp_lock "$name"
  cfg="$(disp_cfg "$name")"; rels="$(disp_dir "$name")/releases"
  active="$(printf '%s' "$cfg" | jq -r '.active // "original"')"
  if [ -z "$to" ]; then
    # Newest deployed release that is not the active one and still exists.
    for to in $(printf '%s' "$cfg" | jq -r '.history[]? | select(.status == "deployed" or .status == "staged") | .release'); do
      [ "$to" != "$active" ] && [ -d "$rels/$to" ] && break
      to=""
    done
    if [ -z "$to" ]; then
      [ "$active" != original ] && [ -n "$(printf '%s' "$cfg" | jq -r '.original_src // ""')" ] && to=original
    fi
    [ -n "$to" ] || die "Nothing to roll back to on '$name'."
  fi
  [ "$to" != "$active" ] || die "'$to' is already the active dispatcher config."
  if [ "$to" = original ]; then
    target="$(printf '%s' "$cfg" | jq -r '.original_src // ""')"
    [ -n "$target" ] && [ -d "$target" ] || die "The original dispatcher config folder is not available."
    DISP_REPO=""; DISP_REF=""; DISP_PATH="$target"; DISP_COMMIT=""; DISP_SUBJECT="original config"; DISP_AUTHOR=""; DISP_DATE=""
  else
    printf '%s' "$to" | grep -Eq "$DISP_RELEASE_RE" || die "Invalid release id '$to' (see ./aemctl dispatcher history $name)."
    [ -d "$rels/$to" ] || die "Release $to is no longer available (only the last $DISP_KEEP are kept)."
    target="$rels/$to"
    entry="$(printf '%s' "$cfg" | jq -c --arg id "$to" '[.history[]? | select(.release == $id and (.status == "deployed" or .status == "staged"))][0] // {}')"
    DISP_REPO="$(printf '%s' "$entry" | jq -r '.repo // ""')"; DISP_REF="$(printf '%s' "$entry" | jq -r '.ref // ""')"
    DISP_PATH="$(printf '%s' "$entry" | jq -r '.path // ""')"; DISP_COMMIT="$(printf '%s' "$entry" | jq -r '.commit // ""')"
    DISP_SUBJECT="$(printf '%s' "$entry" | jq -r '.subject // ""')"; DISP_AUTHOR="$(printf '%s' "$entry" | jq -r '.author // ""')"
    DISP_DATE="$(printf '%s' "$entry" | jq -r '.commit_date // ""')"
  fi
  DISP_LOG=""
  log "Rolling back '$name' dispatcher config to $to"
  prev="$(env_get "$name" DISPATCHER_SRC)"
  _disp_set_src "$name" "$target"
  _disp_apply "$name" || rc=$?
  if [ "$rc" = 2 ]; then
    disp_cfg_update "$name" '.active = $a' --arg a "$to"
    disp_record "$name" rollback staged "$to" "environment not running: applies on next start"
    ok "'$name' is not running: $to is used on the next start."
    return 0
  fi
  local vrc=0
  [ "$rc" = 0 ] && { disp_verify "$name" || vrc=$?; }
  if [ "$rc" != 0 ] || { [ "$vrc" != 0 ] && [ "$vrc" != 3 ]; }; then
    warn "Rollback target did not start - restoring $prev"
    _disp_set_src "$name" "$prev"; _disp_apply "$name" || true
    disp_record "$name" rollback failed "$to" "dispatcher did not start"
    die "Rollback failed - '$name' is back on the config it had before."
  fi
  disp_cfg_update "$name" '.active = $a' --arg a "$to"
  disp_record "$name" rollback deployed "$to"
  ok "'$name' dispatcher config is now $to"
}

disp_status_json() {
  local name="$1" rels
  _disp_need "$name"
  rels="$(disp_releases "$(disp_dir "$name")/releases" | jq -R . | jq -sc .)"
  # "original" (the folder the env was created with) is available while that folder exists.
  [ ! -d "$(disp_cfg "$name" | jq -r '.original_src // "/nonexistent"')" ] || rels="$(printf '%s' "$rels" | jq -c '. + ["original"]')"
  disp_cfg "$name" | jq --arg src "$(env_get "$name" DISPATCHER_SRC)" --argjson rels "$rels" --argjson keep "$DISP_KEEP" '
    {repo: (.repo // ""), ref: (.ref // ""), path: (.path // ""), active: (.active // "original"),
     active_src: $src, original_src: (.original_src // ""), keep: $keep, releases: ($rels - ["original"]),
     history: [(.history // [])[] | . + {available: (.release as $r | ($rels | index($r)) != null)}]}'
}

disp_status() {
  local name="${1:-}" json=false a
  for a in "$@"; do [ "$a" = --json ] && json=true; done
  [ "$name" != --json ] || name="${2:-}"
  if [ "$json" = true ]; then disp_status_json "$name"; return; fi
  disp_status_json "$name" | jq -r '
    "Source:   " + (if .repo == "" then "(none: ./aemctl dispatcher deploy <env> --repo URL)" else "\(.repo) @ \(.ref), folder \(.path)" end),
    "Active:   \(.active)   (\(.active_src))",
    "",
    "History (newest first):",
    (if (.history | length) == 0 then "  (no deploys yet)" else
      (.history[] | "  \(.time)  \(.action)  \(.status)  \(.release | if . == "" then "-" else . end)  \(.subject)\(if .message != "" then "  [" + .message + "]" else "" end)\(if .available then "" elif .status == "deployed" or .status == "staged" then "  (pruned)" else "" end)")
     end)'
}

# --- cache flush ---------------------------------------------------------------------------------
# disp_valid_flush_path PATH: absolute cache path such as /content/site/en (no .., no //).
disp_valid_flush_path() {
  printf '%s' "$1" | grep -Eq '^/[A-Za-z0-9._~@+/-]*$' || return 1
  case "$1/" in *//*|*/../*|*/./*) [ "$1" = / ] ;; *) return 0 ;; esac
}

# disp_flush NAME [--path /content/...]: delete cached files from the dispatcher docroot.
# Without --path the whole cache goes; with it, that path, its folder and its selector/extension
# variants (/content/site/en -> en/, en.html, en.model.json ...).
disp_flush() {
  local name="${1:-}" path="" c n
  [ -n "$name" ] && [ "${name#-}" = "$name" ] || die "Usage: ./aemctl dispatcher flush <name> [--path /content/...]"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --path) path="${2:-}"; shift 2 || die "--path needs a value" ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  _disp_need "$name"
  if [ -n "$path" ]; then
    [ "$path" = / ] || path="${path%/}"
    disp_valid_flush_path "$path" || die "Invalid --path '$path': use an absolute path like /content/site/en"
    [ "$path" != / ] || path=""
  fi
  detect_runtime
  c="$(ctr_name "$name" dispatcher)"
  [ "$(ctr_state "$c")" = running ] || die "The dispatcher of '$name' is not running."
  # shellcheck disable=SC2016  # expanded inside the container
  n="$($DOCKER exec "$c" sh -c '
    d="${DOCROOT:-/mnt/var/www/html}"; p="$1"
    [ -d "$d" ] || { echo 0; exit 0; }
    if [ -z "$p" ]; then
      n=$(find "$d" -mindepth 1 -type f | wc -l); find "$d" -mindepth 1 -delete
    else
      t="$d$p"; n=$(find "$t" "$t".* -type f 2>/dev/null | wc -l); rm -rf -- "$t" "$t".*
    fi
    echo $n' sh "$path")" || die "Could not flush the dispatcher cache of '$name'."
  n="$(printf '%s' "$n" | tr -d ' \n')"
  ok "Flushed the dispatcher cache of '$name'${path:+ under $path}: ${n:-0} file(s) removed"
}

cmd_dispatcher() {
  local sub="${1:-}"; shift || true
  case "$sub" in
    deploy) disp_deploy "$@" ;;
    flush) disp_flush "$@" ;;
    rollback) disp_rollback "$@" ;;
    status|history) disp_status "$@" ;;
    ''|help|-h|--help) usage_dispatcher ;;
    *) usage_dispatcher >&2; die "Unknown dispatcher command: $sub" ;;
  esac
}

usage_dispatcher() {
  cat <<'EOF'
Dispatcher config pipeline (fetch -> validate -> deploy -> verify, with automatic rollback):
  ./aemctl dispatcher deploy <name> [--repo URL] [--ref BRANCH|TAG|COMMIT] [--path FOLDER] [--validate-only]
        first run: --repo is required (--ref defaults to main, --path to dispatcher/src);
        the values are saved per environment, so later runs need only the name
  ./aemctl dispatcher rollback <name> [--to RELEASE|original]   previous deployed config by default
  ./aemctl dispatcher history <name> [--json]                   source, active release, history
  ./aemctl dispatcher flush <name> [--path /content/...]        delete cached files (all, or one path)
EOF
}
