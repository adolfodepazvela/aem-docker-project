#!/usr/bin/env bash
# Shared helpers: paths, logging, container runtime detection.
# Written for bash 3.2+ (macOS) and 4.4+ (Oracle Linux 8).
# Variables here are used by the other libs and aemctl.
# shellcheck disable=SC2034

# Repo root = two levels up from this file.
AEMCTL_ROOT="${AEMCTL_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)}"
ENVS_DIR="${AEMCTL_ENVS_DIR:-$AEMCTL_ROOT/envs}"
BUILD_DIR="${AEMCTL_BUILD_DIR:-$AEMCTL_ROOT/.build}"
SDK_DIR="${AEMCTL_SDK_DIR:-$AEMCTL_ROOT/sdk}"
PACKAGES_DIR_DEFAULT="$AEMCTL_ROOT/packages"
DISPATCHER_SRC_DEFAULT="$AEMCTL_ROOT/dispatcher/src"
REGISTRY_FILE="$ENVS_DIR/registry.json"

AEM_ADMIN_USER="${AEM_ADMIN_USER:-admin}"
AEM_ADMIN_PASSWORD="${AEM_ADMIN_PASSWORD:-admin}"

if [ -t 2 ]; then
  _C_BOLD=$'\033[1m'; _C_RED=$'\033[31m'; _C_YEL=$'\033[33m'; _C_GRN=$'\033[32m'; _C_OFF=$'\033[0m'
else
  _C_BOLD=""; _C_RED=""; _C_YEL=""; _C_GRN=""; _C_OFF=""
fi

log()  { printf '%s==>%s %s\n' "$_C_BOLD" "$_C_OFF" "$*" >&2; }
ok()   { printf '%s ok%s  %s\n' "$_C_GRN" "$_C_OFF" "$*" >&2; }
warn() { printf '%swarn:%s %s\n' "$_C_YEL" "$_C_OFF" "$*" >&2; }
die()  { printf '%serror:%s %s\n' "$_C_RED" "$_C_OFF" "$*" >&2; exit 1; }

have() { command -v "$1" >/dev/null 2>&1; }

# Environment names: lowercase letters, digits, dashes; must start with a letter or digit.
valid_name() {
  case "$1" in
    ''|-*|*[!a-z0-9-]*) return 1 ;;
  esac
  [ "${#1}" -le 40 ]
}

# --- Container runtime ---------------------------------------------------
# AEMCTL_RUNTIME=docker|podman forces a runtime. Default: docker; podman only when asked
# or when docker is missing and `podman compose` works.
detect_runtime() {
  if [ -n "${DOCKER:-}" ]; then return 0; fi
  local want="${AEMCTL_RUNTIME:-}"
  if [ "$want" = "podman" ]; then
    have podman || die "AEMCTL_RUNTIME=podman but podman is not installed."
    DOCKER=podman
  elif have docker && docker version >/dev/null 2>&1 && ! docker version 2>/dev/null | grep -qi podman; then
    DOCKER=docker
  elif have podman; then
    cat >&2 <<'EOF'
error: Docker CE was not found, but Podman is installed (the Oracle Linux 8 default).
       This project targets Docker CE + Compose v2. Install Docker CE with:
         sudo ./scripts/setup-host.sh
       or try Podman anyway (best effort, needs `podman compose` to work):
         AEMCTL_RUNTIME=podman ./aemctl ...
EOF
    exit 1
  else
    die "Docker is not installed. Run: sudo ./scripts/setup-host.sh"
  fi
  # shellcheck disable=SC2086
  $DOCKER compose version >/dev/null 2>&1 || die "'$DOCKER compose' (Compose v2) is not available. Install the docker-compose-plugin."
  export DOCKER
}

# Docker engine CPU arch, normalised to Oracle JDK naming (x64 | aarch64).
engine_arch() {
  local a
  a="$($DOCKER info --format '{{.Architecture}}' 2>/dev/null || true)"
  [ -n "$a" ] || a="$($DOCKER info --format '{{.Host.Arch}}' 2>/dev/null || true)"
  [ -n "$a" ] || a="$(uname -m)"
  case "$a" in
    x86_64|amd64) echo x64 ;;
    aarch64|arm64) echo aarch64 ;;
    *) die "Unsupported CPU architecture: $a" ;;
  esac
}

# First existing file matching a glob, e.g. first_match "$dir"/*.jar
first_match() { local f; for f in "$@"; do [ -e "$f" ] && { echo "$f"; return 0; }; done; return 1; }

image_exists() { $DOCKER image inspect "$1" >/dev/null 2>&1; }

# Hard-link a file into a build context (fast, no copy); fall back to copy.
stage_file() { rm -f "$2"; ln "$1" "$2" 2>/dev/null || cp "$1" "$2"; }

# Run a command with the repo's compose file for an environment.
compose() {
  local name="$1"; shift
  $DOCKER compose --project-name "aem-$name" --project-directory "$ENVS_DIR/$name" \
    -f "$ENVS_DIR/$name/docker-compose.yml" --env-file "$ENVS_DIR/$name/.env" "$@"
}
