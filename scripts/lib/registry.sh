#!/usr/bin/env bash
# Environment registry (envs/registry.json): name -> slot, ports, created, SDK version.
# All writes happen under a lock (flock when available, mkdir lock otherwise).
#
# Layout:
# { "envs": { "<name>": { "slot": 0, "ports": {"author":4502, ...},
#                          "created": "...", "sdk_version": "...", ... } } }

REGISTRY_LOCK_TIMEOUT="${AEMCTL_LOCK_TIMEOUT:-120}"

registry_init() {
  mkdir -p "$ENVS_DIR"
  [ -s "$REGISTRY_FILE" ] || echo '{"envs":{}}' > "$REGISTRY_FILE"
}

# Run "$@" while holding the registry lock.
with_registry_lock() {
  mkdir -p "$ENVS_DIR"
  if have flock && [ "${AEMCTL_FORCE_MKDIR_LOCK:-0}" != "1" ]; then
    (
      flock -w "$REGISTRY_LOCK_TIMEOUT" 9 || die "Timed out waiting for registry lock ($ENVS_DIR/.registry.lock)."
      "$@"
    ) 9>"$ENVS_DIR/.registry.lock"
  else
    (
      _mkdir_lock_acquire
      trap '_mkdir_lock_release' EXIT
      "$@"
    )
  fi
}

_mkdir_lock_acquire() {
  local d="$ENVS_DIR/.registry.lock.d" tries=0 max pid
  max=$(( REGISTRY_LOCK_TIMEOUT * 10 ))
  while ! mkdir "$d" 2>/dev/null; do
    pid="$(cat "$d/pid" 2>/dev/null || true)"
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      rm -rf "$d"   # stale lock left by a dead process
      continue
    fi
    tries=$((tries + 1))
    [ "$tries" -lt "$max" ] || die "Timed out waiting for registry lock ($d)."
    sleep 0.1
  done
  # Record the pid of this (sub)shell so stale locks can be detected.
  sh -c 'echo $PPID' > "$d/pid"
}

_mkdir_lock_release() { rm -rf "$ENVS_DIR/.registry.lock.d"; }

_registry_write() {  # stdin = new JSON
  local tmp="$REGISTRY_FILE.tmp.$$"
  cat > "$tmp" && mv -f "$tmp" "$REGISTRY_FILE"
}

registry_has() {
  [ -s "$REGISTRY_FILE" ] && jq -e --arg n "$1" '.envs[$n] != null' "$REGISTRY_FILE" >/dev/null
}

registry_get() {  # name [jq-path]  e.g. registry_get foo .ports.author
  jq -r --arg n "$1" ".envs[\$n]${2:-}" "$REGISTRY_FILE"
}

registry_names() {
  [ -s "$REGISTRY_FILE" ] || return 0
  jq -r '.envs | to_entries | sort_by(.value.slot // 9999, .key) | .[].key' "$REGISTRY_FILE"
}

# registry_allocate NAME SDK_VERSION [BASE_PORT]
# Reserves the lowest free slot (or the given base port) and prints:
#   "<slot|custom> <author> <publish> <dispatcher> <author_debug> <publish_debug>"
# Exit codes: 0 ok, 3 name exists, 4 no free slot / base port busy.
registry_allocate() {
  with_registry_lock _registry_allocate_locked "$@"
}

_ports_free() {  # "p1 p2 ..." reg_ports host_ports
  local p
  for p in $1; do
    if port_in_list "$p" "$2" || port_in_list "$p" "$3"; then return 1; fi
  done
  return 0
}

_registry_allocate_locked() {
  local name="$1" sdk="$2" base="${3:-}"
  local reg_ports reg_slots host ports slot="" n
  registry_init
  if registry_has "$name"; then
    echo "Environment '$name' already exists in $REGISTRY_FILE" >&2
    return 3
  fi
  reg_ports="$(jq -r '.envs[].ports[]' "$REGISTRY_FILE")"
  reg_slots="$(jq -r '.envs[].slot | select(. != null)' "$REGISTRY_FILE")"
  host="$(used_host_ports)"

  if [ -n "$base" ]; then
    ports="$(base_port_ports "$base")"
    if ! _ports_free "$ports" "$reg_ports" "$host"; then
      echo "One of the ports for --base-port $base is already in use: $ports" >&2
      return 4
    fi
    slot="custom"
  else
    n=0
    while [ "$n" -lt "$PORT_MAX_SLOTS" ]; do
      if ! port_in_list "$n" "$reg_slots"; then
        ports="$(slot_ports "$n")"
        if _ports_free "$ports" "$reg_ports" "$host"; then slot="$n"; break; fi
      fi
      n=$((n + 1))
    done
    if [ -z "$slot" ]; then
      echo "No free port slot found (checked $PORT_MAX_SLOTS slots)." >&2
      return 4
    fi
  fi

  # shellcheck disable=SC2086
  set -- $ports
  jq --arg n "$name" --arg sdk "$sdk" --arg slot "$slot" \
     --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
     --argjson a "$1" --argjson p "$2" --argjson d "$3" --argjson ad "$4" --argjson pd "$5" \
     '.envs[$n] = {
        slot: (if $slot == "custom" then null else ($slot | tonumber) end),
        ports: {author: $a, publish: $p, dispatcher: $d, author_debug: $ad, publish_debug: $pd},
        created: $created, sdk_version: $sdk }' "$REGISTRY_FILE" | _registry_write
  echo "$slot $ports"
}

# registry_set NAME KEY JSON_VALUE  (e.g. registry_set foo packages_dir '"/x"')
registry_set() {
  with_registry_lock _registry_set_locked "$@"
}
_registry_set_locked() {
  jq --arg n "$1" --arg k "$2" --argjson v "$3" '.envs[$n][$k] = $v' "$REGISTRY_FILE" | _registry_write
}

registry_free() {
  with_registry_lock _registry_free_locked "$1"
}
_registry_free_locked() {
  registry_init
  jq --arg n "$1" 'del(.envs[$n])' "$REGISTRY_FILE" | _registry_write
}
