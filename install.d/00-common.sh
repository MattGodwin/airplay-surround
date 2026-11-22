#!/usr/bin/env bash
# Shared helper library for airplay-surround scripts.
# Sourced by install.sh, install.d/*.sh, scripts/*.sh, selftest.sh, etc.

# Guard against double-sourcing
if [[ -n "${_AIRPLAY_SURROUND_COMMON_LOADED:-}" ]]; then
  return 0
fi
_AIRPLAY_SURROUND_COMMON_LOADED=1

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CONFIG_DIR="${REPO_DIR}/config"
STATE_RUNTIME_DIR="/run/user/$(id -u)/airplay-surround"

# Ensure /usr/sbin and /sbin are on PATH (Debian non-root SSH omits sbin for ufw/rfkill/hciconfig)
export PATH="${PATH}:/usr/local/sbin:/usr/sbin:/sbin"

# Ensure user systemd / PipeWire env vars work cleanly over non-interactive SSH
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR}/bus}"

log_info()    { printf '[INFO] %s\n' "$*"; }
log_ok()      { printf '[ OK ] %s\n' "$*"; }
log_warn()    { printf '[WARN] %s\n' "$*" >&2; }
log_err()     { printf '[ERR ] %s\n' "$*" >&2; }
log_section() { printf '\n=== %s ===\n' "$*"; }
die()         { log_err "$*"; exit 1; }

ensure_not_root() {
  if [[ "$(id -u)" -eq 0 ]]; then
    die "Run as your normal user (not root). Scripts invoke sudo only where needed."
  fi
}

# Back up a file to <file>.bak once (never overwrites an existing .bak)
backup_file() {
  local target="$1"
  local use_sudo="${2:-0}"
  if [[ "$use_sudo" == "1" ]]; then
    if sudo test -f "$target" && ! sudo test -f "${target}.bak"; then
      sudo cp -a "$target" "${target}.bak"
      log_info "Backed up ${target} -> ${target}.bak"
    fi
  else
    if [[ -f "$target" && ! -f "${target}.bak" ]]; then
      cp -a "$target" "${target}.bak"
      log_info "Backed up ${target} -> ${target}.bak"
    fi
  fi
}

# Seed git-ignored config/*.local from config/*.example if missing
ensure_local_configs() {
  local name
  for name in speakers audio web; do
    if [[ ! -f "${CONFIG_DIR}/${name}.local" && -f "${CONFIG_DIR}/${name}.example" ]]; then
      cp "${CONFIG_DIR}/${name}.example" "${CONFIG_DIR}/${name}.local"
      chmod 600 "${CONFIG_DIR}/${name}.local"
      log_info "Created config/${name}.local from template"
    fi
  done
}

load_configs() {
  ensure_local_configs
  # shellcheck disable=SC1090
  source "${CONFIG_DIR}/speakers.local"
  # shellcheck disable=SC1090
  source "${CONFIG_DIR}/audio.local"
  # shellcheck disable=SC1090
  source "${CONFIG_DIR}/web.local"
}

# Convert MAC AA:BB:CC:DD:EE:FF to PipeWire bluez_output node name
mac_to_pw_node() {
  local mac="$1"
  local explicit="${2:-}"
  if [[ -n "$explicit" ]]; then
    printf '%s' "$explicit"
    return 0
  fi
  if [[ -z "$mac" ]]; then
    printf ''
    return 0
  fi
  local norm="${mac^^}"
  norm="${norm//:/_}"
  # Auto-detect live node name suffix (.1 vs .a2dp-sink) if PipeWire is running
  if command -v pw-cli >/dev/null 2>&1; then
    local live
    live="$(pw-cli ls Node 2>/dev/null | awk -F'"' '/node\.name.*bluez_output\.'"$norm"'/ {print $2; exit}' || true)"
    if [[ -n "$live" ]]; then
      printf '%s' "$live"
      return 0
    fi
  fi
  printf 'bluez_output.%s.1' "$norm"
}

# Detect WirePlumber major.minor version (e.g. "0.4" or "0.5")
detect_wireplumber_minor() {
  if ! command -v wireplumber >/dev/null 2>&1; then
    printf '0.5'
    return 0
  fi
  local ver
  ver="$(wireplumber --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)"
  printf '%s' "${ver:-0.5}"
}

# Check whether an active Ethernet interface carries the default route (and SSH route if present)
is_on_ethernet() {
  local check_ip="1.1.1.1"
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    check_ip="${SSH_CONNECTION%% *}"
  fi
  local dev
  dev="$(ip -o route get "$check_ip" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)"
  [[ "$dev" == eth* || "$dev" == en* ]]
}

# Convert dB (float) to linear gain (0.00 to 2.00)
db_to_linear() {
  local db="$1"
  python3 -c "import math,sys; db=float(sys.argv[1]); print(f'{max(0.0, min(2.0, 10**(db/20.0))):.4f}')" "$db"
}

# Rear preset to dB offset
rear_preset_db() {
  case "${1:-medium}" in
    quiet)  printf -- '-6.0' ;;
    medium) printf -- '0.0'  ;;
    loud)   printf -- '4.0'  ;;
    *)      printf -- '0.0'  ;;
  esac
}
