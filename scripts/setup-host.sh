#!/usr/bin/env bash
# Host prerequisites for Oracle Linux 8+ (also works on RHEL/Rocky/Alma 8+).
#
#   sudo ./scripts/setup-host.sh [--check] [--open-firewall [--slots N]] [--yes]
#
#   --check          only report, install nothing
#   --open-firewall  open AEM/dispatcher/debug ports in firewalld for slots 0..N-1 (default N=2)
#   --yes            do not ask before installing packages
#
# Installs: Docker CE + Compose v2 plugin (from download.docker.com), jq, unzip, iproute (ss),
# util-linux (flock). Warns about RAM (~8 GB per environment) and disk.
set -euo pipefail

CHECK_ONLY=false
OPEN_FW=false
SLOTS=2
YES=false
while [ $# -gt 0 ]; do
  case "$1" in
    --check) CHECK_ONLY=true ;;
    --open-firewall) OPEN_FW=true ;;
    --slots) SLOTS="${2:?--slots needs a number}"; shift ;;
    --yes|-y) YES=true ;;
    -h|--help) sed -n '2,12p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
  shift
done

info() { printf '==> %s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }

confirm() {
  [ "$YES" = true ] && return 0
  printf '%s [y/N] ' "$1"; read -r a; [ "$a" = y ] || [ "$a" = Y ]
}

# --- OS check ----------------------------------------------------------------
if [ -r /etc/os-release ]; then
  # shellcheck source=/dev/null
  . /etc/os-release
  major="${VERSION_ID%%.*}"
  info "Host: ${PRETTY_NAME:-unknown}"
  case "${ID:-}" in
    ol|rhel|rocky|almalinux|centos) [ "${major:-0}" -ge 8 ] || warn "Oracle Linux 8 or higher is required (found $VERSION_ID)." ;;
    *) warn "This script targets Oracle Linux 8+; found '${ID:-?}'. Continuing with checks only."; CHECK_ONLY=true ;;
  esac
else
  warn "/etc/os-release not found - not a Linux host? Running checks only."
  CHECK_ONLY=true
fi

if [ "$CHECK_ONLY" = false ] && [ "$(id -u)" -ne 0 ]; then
  die "Run as root (sudo $0 $*) or use --check."
fi

# --- Podman / Docker -----------------------------------------------------------
if have podman && ! have docker; then
  cat <<'EOF'
Podman is installed (the Oracle Linux 8 default) but Docker CE is not.
  This project is built and tested on Docker CE + Compose v2. Podman's 'podman-docker'
  shim is NOT Docker; remove it before installing Docker CE:
      sudo dnf remove -y podman-docker buildah runc   # optional, avoids conflicts
  To try Podman anyway: AEMCTL_RUNTIME=podman ./aemctl ...  (needs 'podman compose')
EOF
fi

if have docker && docker version 2>/dev/null | grep -q 'Docker Engine'; then
  info "Docker CE found: $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"
elif [ "$CHECK_ONLY" = true ]; then
  warn "Docker CE is not installed."
else
  info "Installing Docker CE + Compose plugin from download.docker.com"
  confirm "Install Docker CE now?" || die "Aborted."
  dnf -y install dnf-plugins-core
  dnf config-manager --add-repo https://download.docker.com/linux/centos/docker-ce.repo
  # podman/buildah conflict with containerd.io on OL8
  dnf -y remove podman-docker buildah runc 2>/dev/null || true
  dnf -y install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
  if [ -n "${SUDO_USER:-}" ]; then
    usermod -aG docker "$SUDO_USER"
    info "Added $SUDO_USER to group 'docker' (log out and back in to use docker without sudo)."
  fi
fi

if have docker && docker compose version >/dev/null 2>&1; then
  info "Compose: $(docker compose version --short 2>/dev/null)"
elif [ "$CHECK_ONLY" = true ]; then
  warn "Docker Compose v2 plugin missing (dnf install docker-compose-plugin)."
else
  dnf -y install docker-compose-plugin
fi

# --- Tools -----------------------------------------------------------------------
missing=""
have jq || missing="$missing jq"
have unzip || missing="$missing unzip"
have ss || missing="$missing iproute"
have flock || missing="$missing util-linux"
have curl || missing="$missing curl"
if [ -n "$missing" ]; then
  if [ "$CHECK_ONLY" = true ]; then
    warn "Missing tools:$missing  (dnf install -y$missing; jq is in ol8_appstream / EPEL)"
  else
    # shellcheck disable=SC2086
    dnf -y install $missing || dnf -y install oracle-epel-release-el"${major:-8}" && dnf -y install $missing
  fi
else
  info "Tools present: jq unzip ss flock curl"
fi

# --- Resources ----------------------------------------------------------------------
if [ -r /proc/meminfo ]; then
  mem_gb=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
  envs=$(( mem_gb / 8 ))
  info "RAM: ${mem_gb} GB  (~8 GB per environment -> about $envs environment(s) at --memory 4g)"
  [ "$mem_gb" -ge 8 ] || warn "Less than 8 GB RAM: use './aemctl create <name> --memory 2g' and expect slow starts."
fi
disk_path=/var/lib/docker; [ -d "$disk_path" ] || disk_path=/
disk_gb=$(df -Pk "$disk_path" | awk 'NR==2{printf "%d", $4/1024/1024}')
info "Free disk at $disk_path: ${disk_gb} GB (images ~7 GB + ~3-5 GB per environment)"
[ "$disk_gb" -ge 20 ] || warn "Less than 20 GB free disk."

# --- SELinux --------------------------------------------------------------------------
if have getenforce; then
  se="$(getenforce)"
  info "SELinux: $se"
  if [ "$se" = Enforcing ]; then
    echo "    Bind mounts in the generated compose files use the ':z' label option (shared label,"
    echo "    because one packages/ or dispatcher/src folder can be mounted by several environments)."
    echo "    For a folder used by only ONE container you may use ':Z' (private label) instead."
  fi
fi

# --- Firewall ---------------------------------------------------------------------------
if [ "$OPEN_FW" = true ]; then
  have firewall-cmd || die "firewalld is not installed."
  [ "$CHECK_ONLY" = false ] || die "--open-firewall cannot be combined with --check."
  i=0
  while [ "$i" -lt "$SLOTS" ]; do
    off=$(( i * 100 ))
    for p in $((4502 + off)) $((4503 + off)) $((8080 + off)) $((5005 + off)) $((5006 + off)); do
      firewall-cmd --permanent --add-port="$p/tcp" >/dev/null
    done
    i=$((i + 1))
  done
  firewall-cmd --reload >/dev/null
  info "Opened firewalld ports for slots 0..$((SLOTS - 1))"
else
  echo "    firewalld unchanged (pass --open-firewall to open AEM ports for remote access)."
fi

info "Done."
