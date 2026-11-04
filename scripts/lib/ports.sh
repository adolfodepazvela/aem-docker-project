#!/usr/bin/env bash
# Port helpers: slot formula and "is this port taken on the host?" checks.

# shellcheck disable=SC2034  # used by registry.sh
PORT_SLOT_STEP=100
PORT_MAX_SLOTS="${AEMCTL_MAX_SLOTS:-50}"

# Ports for slot N, in this order: author publish dispatcher author_debug publish_debug
slot_ports() {
  local off=$(( $1 * PORT_SLOT_STEP ))
  echo "$((4502 + off)) $((4503 + off)) $((8080 + off)) $((5005 + off)) $((5006 + off))"
}

# Ports for a custom --base-port B (B = author HTTP; same layout as the slot formula).
base_port_ports() {
  local off=$(( $1 - 4502 ))
  echo "$1 $((4503 + off)) $((8080 + off)) $((5005 + off)) $((5006 + off))"
}

# Print every TCP port that is listening on the host (one per line).
# Uses ss (Linux), falls back to lsof (macOS), then netstat.
host_listening_ports() {
  if [ -n "${AEMCTL_LISTEN_CMD:-}" ]; then
    eval "$AEMCTL_LISTEN_CMD"
    return 0
  fi
  if have ss; then
    ss -Htln 2>/dev/null | awk '{print $4}' | sed -E 's/.*:([0-9]+)$/\1/'
  elif have lsof; then
    lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $9}' | sed -E 's/.*:([0-9]+)$/\1/'
  elif have netstat; then
    netstat -an 2>/dev/null | awk '/LISTEN/{print $4}' | sed -E 's/.*[:.]([0-9]+)$/\1/'
  fi
}

# Host ports published by any container (running or stopped), so we never collide
# with containers that are not managed by aemctl.
container_ports() {
  [ "${AEMCTL_NO_CONTAINER_PORTS:-0}" = "1" ] && return 0
  [ -n "${DOCKER:-}" ] || return 0
  local ids
  ids="$($DOCKER ps -aq 2>/dev/null || true)"
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086,SC2016  # $ids must split; Go template, not shell
  $DOCKER inspect --format '{{range $p, $b := .HostConfig.PortBindings}}{{range $b}}{{.HostPort}} {{end}}{{end}}' $ids 2>/dev/null \
    | tr ' ' '\n' | grep -E '^[0-9]+$' || true
}

# All ports considered "in use" outside the registry, sorted unique.
used_host_ports() {
  { host_listening_ports; container_ports; } | grep -E '^[0-9]+$' | sort -un
}

# port_in_list PORT LIST(newline separated)
port_in_list() {
  printf '%s\n' "$2" | grep -qx "$1"
}
