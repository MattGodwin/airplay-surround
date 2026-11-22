#!/usr/bin/env bash
# Stage 0: Base system diagnostics, package installation, user linger, headless PipeWire stack.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root

log_section "System Diagnostics"
log_info "OS:     $(grep -E '^PRETTY_NAME=' /etc/os-release | cut -d= -f2- | tr -d '"')"
log_info "Kernel: $(uname -r) ($(uname -m))"
log_info "RAM:    $(free -h | awk '/^Mem:/ {print $2 " total, " $7 " available"}')"

if command -v vcgencmd >/dev/null 2>&1; then
  THROTTLED="$(vcgencmd get_throttled 2>/dev/null || echo 'unknown')"
  log_info "Power:  ${THROTTLED}"
  if [[ "$THROTTLED" != "throttled=0x0" ]]; then
    log_warn "Non-zero throttling state detected (${THROTTLED})! Check power supply/cable."
  fi
fi

if command -v hciconfig >/dev/null 2>&1; then
  log_info "Bluetooth adapters:"
  hciconfig -a 2>/dev/null | grep -E '^(hci[0-9]+|.*BD Address|.*Manufacturer)' || true
elif command -v bluetoothctl >/dev/null 2>&1; then
  log_info "Bluetooth controllers:"
  bluetoothctl list 2>/dev/null || true
fi

log_section "Updating APT & Installing Base Packages"
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get upgrade -y -qq

# Core utilities + headless PipeWire + BlueZ + diagnostics + Python3
sudo apt-get install -y --no-install-recommends \
  git \
  gh \
  tmux \
  jq \
  curl \
  ca-certificates \
  ufw \
  rfkill \
  alsa-utils \
  avahi-daemon \
  avahi-utils \
  bluez \
  pipewire \
  pipewire-audio \
  pipewire-pulse \
  pipewire-alsa \
  wireplumber \
  libspa-0.2-bluetooth \
  rtkit \
  python3 \
  sox \
  libsox-fmt-base

log_section "Enabling User Linger & Headless Audio Services"
sudo loginctl enable-linger "$USER"

# Ensure user is in audio and bluetooth groups for headless access
for grp in audio bluetooth; do
  if getent group "$grp" >/dev/null 2>&1; then
    if ! id -nG "$USER" | grep -qw "$grp"; then
      sudo usermod -aG "$grp" "$USER"
      log_info "Added ${USER} to group ${grp} (takes effect on next login/service restart)"
    fi
  fi
done

sudo systemctl enable --now bluetooth.service avahi-daemon.service

# Start and enable PipeWire user services
systemctl --user daemon-reload
systemctl --user enable --now pipewire.socket pipewire-pulse.socket pipewire.service pipewire-pulse.service wireplumber.service

log_ok "Stage 0 base system & PipeWire stack installed."
