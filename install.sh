#!/usr/bin/env bash
#
# centauri-obico-bridge installer
#
# Installs and starts the SDCP → Moonraker bridge (and, by default, the
# moonraker-obico agent) with Docker, Podman, or rootless Podman.
# No firmware modification, fully reversible.
#
# Usage:
#   ./install.sh                 interactive install (asks which runtime)
#   ./install.sh --runtime podman-rootless --printer-ip 192.168.1.50 --yes
#   ./install.sh --bridge-only   only run the bridge (moonraker-obico elsewhere)
#   ./install.sh --link          link/re-link the printer to Obico
#   ./install.sh --status        show container status and bridge health
#   ./install.sh --help
#
# Runtimes: docker | podman (rootful, via sudo) | podman-rootless
#
set -euo pipefail

# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if [ -t 1 ]; then
  C_RESET='\033[0m'; C_BOLD='\033[1m'; C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'; C_RED='\033[0;31m'; C_CYAN='\033[0;36m'
else
  C_RESET=''; C_BOLD=''; C_GREEN=''; C_YELLOW=''; C_RED=''; C_CYAN=''
fi

info()  { printf "${C_CYAN}==>${C_RESET} %s\n" "$*"; }
ok()    { printf "${C_GREEN}✓${C_RESET} %s\n" "$*"; }
warn()  { printf "${C_YELLOW}!${C_RESET} %s\n" "$*"; }
err()   { printf "${C_RED}✗${C_RESET} %s\n" "$*" >&2; }
die()   { err "$*"; exit 1; }

command_exists() { command -v "$1" >/dev/null 2>&1; }
is_root()        { [ "$(id -u)" -eq 0 ]; }

# Run a command as root (directly if already root, otherwise via sudo).
as_root() {
  if is_root; then "$@"; else
    command_exists sudo || die "sudo is required for: $*"
    sudo "$@"
  fi
}

# Ask a yes/no question; --yes answers "yes". Usage: confirm "Question?"
confirm() {
  [ "$ASSUME_YES" -eq 1 ] && return 0
  printf "%s [y/N] " "$1"
  local answer; read -r answer
  case "$answer" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

# --------------------------------------------------------------------------- #
# Container runtime abstraction
#
#   RUNTIME   docker | podman | podman-rootless
#   RT_BIN    absolute path of the container CLI (docker or podman)
#   RT_SUDO   1 = prefix container and compose commands with sudo
#   DC        compose command as an array (absolute paths, sudo-safe)
#
#   rt ...    run the container CLI      (replaces "docker ...")
#   dc ...    run the compose tool       (replaces "docker compose ...")
#   dc_hint   printable compose command for the "next steps" text
# --------------------------------------------------------------------------- #

RUNTIME=""
RT_BIN=""
RT_SUDO=0
DC=()

rt() {
  if [ "$RT_SUDO" -eq 1 ]; then sudo "$RT_BIN" "$@"; else "$RT_BIN" "$@"; fi
}

dc() {
  [ "${#DC[@]}" -gt 0 ] || die "No compose tool configured."
  if [ "$RT_SUDO" -eq 1 ]; then sudo "${DC[@]}" "$@"; else "${DC[@]}" "$@"; fi
}

dc_hint() {
  local prefix=""
  [ "$RT_SUDO" -eq 1 ] && prefix="sudo "
  case "$RUNTIME" in
    docker)
      if [ "${#DC[@]}" -eq 2 ]; then printf '%sdocker compose' "$prefix"
      else printf '%sdocker-compose' "$prefix"; fi ;;
    *)
      if [ "$(basename "${DC[0]}")" = "podman-compose" ]; then printf '%spodman-compose' "$prefix"
      else printf '%spodman compose' "$prefix"; fi ;;
  esac
}

normalize_runtime() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    docker|1)                                         echo docker ;;
    podman|podman-rootful|rootful|2)                  echo podman ;;
    podman-rootless|rootless|podman_rootless|3)       echo podman-rootless ;;
    *) return 1 ;;
  esac
}

# Best guess when the user doesn't choose: saved choice, then what's installed.
default_runtime() {
  if [ -n "${CONTAINER_RUNTIME:-}" ] && normalize_runtime "$CONTAINER_RUNTIME" >/dev/null; then
    normalize_runtime "$CONTAINER_RUNTIME"; return
  fi
  if command_exists docker; then echo docker
  elif command_exists podman; then
    if is_root; then echo podman; else echo podman-rootless; fi
  else echo docker
  fi
}

choose_runtime() {
  local interactive="$1" def choice
  if [ -n "$RUNTIME" ]; then
    RUNTIME="$(normalize_runtime "$RUNTIME")" || die "Unknown --runtime (use docker, podman or podman-rootless)."
    return
  fi
  def="$(default_runtime)"
  if [ "$interactive" -eq 0 ] || [ "$ASSUME_YES" -eq 1 ]; then
    RUNTIME="$def"; return
  fi
  printf "${C_BOLD}Container runtime${C_RESET}\n"
  printf "  1) Docker\n  2) Podman (rootful, uses sudo)\n  3) Podman (rootless)\n"
  while :; do
    printf "Choose [default: %s]: " "$def"
    read -r choice
    [ -z "$choice" ] && { RUNTIME="$def"; break; }
    RUNTIME="$(normalize_runtime "$choice")" && break
    warn "Please enter 1, 2 or 3."
  done
}

# ---- installation --------------------------------------------------------- #

install_docker() {
  confirm "Docker is not installed. Install it now using the official convenience script?" \
    || die "Docker is required. Aborting."
  command_exists curl || die "curl is required to install Docker."
  curl -fsSL https://get.docker.com | as_root sh
  if ! is_root; then
    as_root usermod -aG docker "$USER" || true
    warn "Docker installed. Log out/in for the docker group to apply (using sudo until then)."
  fi
  as_root systemctl enable --now docker >/dev/null 2>&1 || true
}

# Installs podman and a compose provider with the system package manager.
install_podman_pkgs() {
  local want_podman="$1"
  local pkgs=()
  [ "$want_podman" -eq 1 ] && pkgs+=(podman)
  pkgs+=(podman-compose)
  if command_exists dnf; then
    if ! as_root dnf install -y "${pkgs[@]}"; then
      # RHEL/Alma/Rocky ship podman-compose in EPEL.
      as_root dnf install -y epel-release && as_root dnf install -y "${pkgs[@]}"
    fi
  elif command_exists apt-get; then
    as_root apt-get update && as_root apt-get install -y "${pkgs[@]}"
  elif command_exists zypper; then
    as_root zypper --non-interactive install "${pkgs[@]}"
  elif command_exists pacman; then
    as_root pacman -S --noconfirm --needed "${pkgs[@]}"
  else
    return 1
  fi
}

install_podman() {
  confirm "Podman is not installed. Install podman and podman-compose with your package manager?" \
    || die "Podman is required. Aborting."
  install_podman_pkgs 1 || die "Could not install Podman automatically. Install podman and podman-compose, then re-run."
}

# ---- compose detection ---------------------------------------------------- #

find_docker_compose() {
  DC=()
  if rt compose version >/dev/null 2>&1; then
    DC=("$RT_BIN" compose)
  elif command_exists docker-compose; then
    DC=("$(command -v docker-compose)")
  fi
}

find_podman_compose() {
  DC=()
  # Prefer podman-compose: it talks to podman directly (no socket needed).
  if command_exists podman-compose; then
    DC=("$(command -v podman-compose)")
  elif rt compose version >/dev/null 2>&1; then
    DC=("$RT_BIN" compose)
  fi
}

ensure_podman_compose() {
  find_podman_compose
  [ "${#DC[@]}" -gt 0 ] && return
  warn "No compose tool for Podman found."
  if confirm "Install podman-compose?"; then
    install_podman_pkgs 0 || true
    if ! command_exists podman-compose && command_exists pip3; then
      # Last resort: per-user pip install.
      pip3 install --user podman-compose && export PATH="$HOME/.local/bin:$PATH"
    fi
  fi
  find_podman_compose
  [ "${#DC[@]}" -gt 0 ] || die "podman-compose (or 'podman compose') is required."
}

# ---- per-runtime setup ---------------------------------------------------- #

setup_docker() {
  command_exists docker || install_docker
  RT_BIN="$(command -v docker)"
  RT_SUDO=0
  if ! "$RT_BIN" info >/dev/null 2>&1; then
    # Not in the docker group yet (or no socket access): fall back to sudo.
    if ! is_root && command_exists sudo && sudo "$RT_BIN" info >/dev/null 2>&1; then
      RT_SUDO=1
      warn "Using sudo for Docker (your user cannot reach the Docker socket)."
    else
      die "Cannot talk to the Docker daemon. Is it running? (try: sudo systemctl start docker)"
    fi
  fi
  find_docker_compose
  [ "${#DC[@]}" -gt 0 ] || die "Docker Compose v2 is required (docker compose). Install the compose plugin."
  ok "Docker and Compose are available."
}

setup_podman_rootful() {
  command_exists podman || install_podman
  RT_BIN="$(command -v podman)"
  if is_root; then RT_SUDO=0; else
    command_exists sudo || die "Rootful Podman needs sudo (or run this script as root)."
    RT_SUDO=1
  fi
  rt info >/dev/null 2>&1 || die "Cannot run rootful Podman ($( [ "$RT_SUDO" -eq 1 ] && echo 'sudo ')podman info failed)."
  ensure_podman_compose
  ok "Podman (rootful) and $(dc_hint) are available."
}

setup_podman_rootless() {
  is_root && die "Rootless Podman must be run as a normal user, not root. Re-run without sudo, or choose rootful Podman."
  command_exists podman || install_podman
  RT_BIN="$(command -v podman)"
  RT_SUDO=0
  if ! grep -q "^${USER}:" /etc/subuid 2>/dev/null; then
    warn "No /etc/subuid entry for $USER; rootless containers need one."
    warn "Fix with: sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 $USER && podman system migrate"
  fi
  rt info >/dev/null 2>&1 || die "Rootless Podman is not working ('podman info' failed)."
  ensure_podman_compose
  ok "Podman (rootless) and $(dc_hint) are available."
}

setup_runtime() {
  case "$RUNTIME" in
    docker)          setup_docker ;;
    podman)          setup_podman_rootful ;;
    podman-rootless) setup_podman_rootless ;;
  esac
}

# ---- runtime-specific housekeeping --------------------------------------- #

# SELinux (Fedora/RHEL/Alma): let containers use the bind-mounted folders.
label_volumes() {
  case "$RUNTIME" in podman|podman-rootless) ;; *) return 0 ;; esac
  if command_exists selinuxenabled && selinuxenabled && command_exists chcon; then
    chcon -R -t container_file_t config data 2>/dev/null \
      || as_root chcon -R -t container_file_t config data \
      || warn "Could not set SELinux labels on config/ and data/."
  fi
}

# Docker restarts containers itself; Podman has no daemon, so containers
# with a restart policy come back after reboot only via podman-restart.service.
enable_autostart() {
  case "$RUNTIME" in
    docker) return 0 ;;
    podman)
      if confirm "Start the containers automatically at boot (enable podman-restart.service)?"; then
        as_root systemctl enable --now podman-restart.service >/dev/null 2>&1 \
          && ok "podman-restart.service enabled." \
          || warn "Could not enable podman-restart.service."
      fi ;;
    podman-rootless)
      if confirm "Keep the containers running after you log out and start them at boot (linger + podman-restart)?"; then
        loginctl enable-linger "$USER" 2>/dev/null || as_root loginctl enable-linger "$USER" \
          || warn "Could not enable linger for $USER."
        systemctl --user enable --now podman-restart.service >/dev/null 2>&1 \
          && ok "Linger and user podman-restart.service enabled." \
          || warn "Could not enable the user podman-restart.service."
      fi ;;
  esac
}

# --------------------------------------------------------------------------- #
# Arguments
# --------------------------------------------------------------------------- #

PRINTER_IP=""
OBICO_URL=""
BRIDGE_ONLY=""
ASSUME_YES=0
DO_LINK=0
DO_STATUS=0

while [ $# -gt 0 ]; do
  case "$1" in
    --runtime) RUNTIME="${2:-}"; shift 2 ;;
    --runtime=*) RUNTIME="${1#*=}"; shift ;;
    --printer-ip) PRINTER_IP="${2:-}"; shift 2 ;;
    --printer-ip=*) PRINTER_IP="${1#*=}"; shift ;;
    --obico-url) OBICO_URL="${2:-}"; shift 2 ;;
    --obico-url=*) OBICO_URL="${1#*=}"; shift ;;
    --bridge-only) BRIDGE_ONLY=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --link) DO_LINK=1; shift ;;
    --status) DO_STATUS=1; shift ;;
    --help|-h) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Unknown option: $1 (use --help)" ;;
  esac
done

# Load defaults (including the saved runtime) from an existing .env.
if [ -f .env ]; then
  # shellcheck disable=SC1091
  set -a; . ./.env; set +a
  PRINTER_IP="${PRINTER_IP:-${CENTAURI_HOST:-}}"
  OBICO_URL="${OBICO_URL:-${OBICO_SERVER_URL:-}}"
  BRIDGE_ONLY="${BRIDGE_ONLY:-${INSTALL_BRIDGE_ONLY:-}}"
fi
BRIDGE_ONLY="${BRIDGE_ONLY:-0}"

COMPOSE_FILE="docker-compose.yml"
[ "$BRIDGE_ONLY" -eq 1 ] && COMPOSE_FILE="docker-compose.bridge-only.yml"

# --------------------------------------------------------------------------- #
# Status
# --------------------------------------------------------------------------- #

show_status() {
  info "Container status ($RUNTIME)"
  dc -f "$COMPOSE_FILE" ps || true
  echo
  info "Bridge health (http://127.0.0.1:7125/health)"
  if command_exists curl; then
    curl -fsS http://127.0.0.1:7125/health && echo || warn "Bridge is not responding yet."
  else
    warn "curl not found, skipping health check."
  fi
}

# --------------------------------------------------------------------------- #
# Linking
# --------------------------------------------------------------------------- #

link_printer() {
  [ -f config/moonraker-obico.cfg ] || die "config/moonraker-obico.cfg not found. Run ./install.sh first."
  label_volumes
  info "Stopping moonraker-obico to free the discovery port..."
  dc -f "$COMPOSE_FILE" stop moonraker-obico >/dev/null 2>&1 || true
  info "Starting the interactive Obico linking. Open the Obico app/web UI,"
  info "add a Klipper printer and enter the 6-digit code when asked."
  rt run --rm -it --network host \
    -v "$SCRIPT_DIR/config:/opt/printer_data/config" \
    --entrypoint /opt/venv/bin/python \
    ghcr.io/thespaghettidetective/moonraker-obico:latest \
    -m moonraker_obico.link -c /opt/printer_data/config/moonraker-obico.cfg
  info "Restarting moonraker-obico..."
  dc -f "$COMPOSE_FILE" up -d moonraker-obico >/dev/null 2>&1 || true
  ok "Linking finished."
}

# --------------------------------------------------------------------------- #
# Main
# --------------------------------------------------------------------------- #

if [ "$DO_STATUS" -eq 1 ] || [ "$DO_LINK" -eq 1 ]; then
  choose_runtime 0          # saved/auto-detected runtime, no prompt
  setup_runtime
  if [ "$DO_STATUS" -eq 1 ]; then show_status; else link_printer; fi
  exit 0
fi

printf "${C_BOLD}\nElegoo Centauri Carbon → Obico bridge installer${C_RESET}\n\n"

choose_runtime 1
info "Using runtime: $RUNTIME"
setup_runtime

# Printer IP.
if [ -z "$PRINTER_IP" ]; then
  if [ "$ASSUME_YES" -eq 1 ]; then
    die "--printer-ip is required with --yes"
  fi
  printf "Printer IP address (e.g. 192.168.1.50): "
  read -r PRINTER_IP
fi
[ -n "$PRINTER_IP" ] || die "Printer IP is required."

# Obico URL (only relevant for the full stack).
if [ "$BRIDGE_ONLY" -eq 0 ] && [ -z "$OBICO_URL" ]; then
  if [ "$ASSUME_YES" -eq 1 ]; then
    OBICO_URL="https://app.obico.io"
  else
    printf "Obico server URL [https://app.obico.io]: "
    read -r OBICO_URL
    OBICO_URL="${OBICO_URL:-https://app.obico.io}"
  fi
fi

info "Writing .env (printer: $PRINTER_IP, runtime: $RUNTIME)"
cat > .env <<EOF
# Generated by install.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ)
CENTAURI_HOST=$PRINTER_IP
CENTAURI_SDCP_PORT=3030
CENTAURI_VIDEO_PORT=3031
START_CALIBRATION=1
OBICO_SERVER_URL=${OBICO_URL:-https://app.obico.io}
CONTAINER_RUNTIME=$RUNTIME
INSTALL_BRIDGE_ONLY=$BRIDGE_ONLY
EOF

mkdir -p config data/bridge data/logs

if [ "$BRIDGE_ONLY" -eq 0 ]; then
  if [ ! -f config/moonraker-obico.cfg ]; then
    info "Generating config/moonraker-obico.cfg"
    sed "s|__OBICO_SERVER_URL__|${OBICO_URL:-https://app.obico.io}|g" \
      config/moonraker-obico.cfg.template > config/moonraker-obico.cfg
  else
    info "Keeping existing config/moonraker-obico.cfg"
  fi
fi

# moonraker-obico runs as uid 1000 and needs to write the auth token / logs.
chmod -R a+rwX config data 2>/dev/null || true
label_volumes

info "Building and starting containers ($COMPOSE_FILE)..."
dc -f "$COMPOSE_FILE" up -d --build

enable_autostart

info "Waiting for the bridge to become healthy..."
for _ in $(seq 1 30); do
  if command_exists curl && curl -fsS http://127.0.0.1:7125/health >/dev/null 2>&1; then
    break
  fi
  sleep 2
done

DCH="$(dc_hint)"
echo
if command_exists curl; then
  if curl -fsS http://127.0.0.1:7125/health >/dev/null 2>&1; then
    ok "Bridge is up: http://127.0.0.1:7125"
  else
    warn "Bridge is not responding yet. Check: $DCH -f $COMPOSE_FILE logs -f"
  fi
fi

echo
printf "${C_BOLD}Next steps${C_RESET}\n"
if [ "$BRIDGE_ONLY" -eq 1 ]; then
  cat <<'EOF'
  • Point your existing moonraker-obico at this host on port 7125.
  • The camera is at http://<this-host>:7125/webcam/stream
    and http://<this-host>:7125/webcam/snapshot
EOF
else
  cat <<EOF
  • Open your Obico app/web UI and add a Klipper printer, then link it.
    If the printer is not discovered automatically, run:
        ./install.sh --link
    and enter the 6-digit code shown by Obico.

  • Useful commands:
        ./install.sh --status          show containers + bridge health
        $DCH logs -f         follow all logs
        $DCH logs -f centauri-bridge
        $DCH down            stop everything (reversible)
EOF
fi
if [ "$RUNTIME" = "podman-rootless" ]; then
  cat <<'EOF'

  • Rootless note: files the containers create in data/ belong to a
    sub-UID; to delete them use:  podman unshare rm -rf data
EOF
fi
echo
ok "Done."
