#!/usr/bin/env bash
# Stage 3: Install/build NQPTP (system service) and Shairport Sync with AirPlay 2 + PipeWire
# (user service, with any system-wide shairport-sync disabled to avoid duplicates).

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root
load_configs

BUILD_ROOT="${HOME}/.local/src/airplay-surround"
export DEBIAN_FRONTEND=noninteractive

has_airplay2_shairport() {
  command -v shairport-sync >/dev/null 2>&1 || return 1
  local ver
  ver="$(shairport-sync -V 2>&1 || true)"
  [[ "$ver" == *AirPlay2* ]]
}

has_pw_backend() {
  command -v shairport-sync >/dev/null 2>&1 || return 1
  local ver
  ver="$(shairport-sync -V 2>&1 || true)"
  [[ "${ver,,}" == *pipewire* || "${ver,,}" == *-pw-* ]]
}

log_section "Checking NQPTP and Shairport Sync (AirPlay 2)"
NEED_NQPTP=0
NEED_SHAIRPORT=0

if ! command -v nqptp >/dev/null 2>&1; then
  NEED_NQPTP=1
fi

if ! has_airplay2_shairport; then
  NEED_SHAIRPORT=1
elif ! has_pw_backend; then
  log_warn "Installed shairport-sync has AirPlay2 but no native pw backend; rebuilding with --with-pw."
  NEED_SHAIRPORT=1
fi

if [[ $NEED_NQPTP -eq 1 || $NEED_SHAIRPORT -eq 1 ]]; then
  log_info "Installing build dependencies for NQPTP / Shairport Sync..."
  sudo apt-get update -qq
  sudo apt-get install -y --no-install-recommends \
    build-essential \
    git \
    autoconf \
    automake \
    libtool \
    pkg-config \
    libpopt-dev \
    libconfig-dev \
    libasound2-dev \
    libavahi-client-dev \
    libssl-dev \
    libsoxr-dev \
    libplist-dev \
    libplist-utils \
    libsodium-dev \
    libavutil-dev \
    libavcodec-dev \
    libavformat-dev \
    uuid-dev \
    libgcrypt-dev \
    xxd \
    libpipewire-0.3-dev \
    libpulse-dev

  mkdir -p "$BUILD_ROOT"
fi

if [[ $NEED_NQPTP -eq 1 ]]; then
  log_section "Building NQPTP from Source"
  if [[ -d "${BUILD_ROOT}/nqptp/.git" ]]; then
    git -C "${BUILD_ROOT}/nqptp" pull --ff-only
  else
    git clone https://github.com/mikebrady/nqptp.git "${BUILD_ROOT}/nqptp"
  fi
  (
    cd "${BUILD_ROOT}/nqptp"
    autoreconf -fi
    ./configure --with-systemd-startup
    make -j"$(nproc)"
    sudo make install
  )
fi

log_section "Enabling NQPTP System Service"
sudo systemctl daemon-reload
sudo systemctl enable --now nqptp.service

if [[ $NEED_SHAIRPORT -eq 1 ]]; then
  log_section "Building Shairport Sync (AirPlay 2 + PipeWire + PulseAudio) from Source"
  if [[ -d "${BUILD_ROOT}/shairport-sync/.git" ]]; then
    git -C "${BUILD_ROOT}/shairport-sync" pull --ff-only
  else
    git clone https://github.com/mikebrady/shairport-sync.git "${BUILD_ROOT}/shairport-sync"
  fi
  (
    cd "${BUILD_ROOT}/shairport-sync"
    autoreconf -fi
    ./configure \
      --sysconfdir=/etc \
      --with-pipewire \
      --with-pulseaudio \
      --with-avahi \
      --with-ssl=openssl \
      --with-soxr \
      --with-metadata \
      --with-airplay-2
    make -j"$(nproc)"
    sudo make install
  )
fi

log_info "Shairport Sync version: $(shairport-sync -V 2>&1)"

# Disable any system-wide shairport-sync service to prevent duplicate AirPlay instances
if systemctl list-unit-files shairport-sync.service >/dev/null 2>&1; then
  sudo systemctl disable --now shairport-sync.service 2>/dev/null || true
  log_info "Disabled system-wide shairport-sync.service (using user service instead)."
fi

log_section "Configuring Shairport Sync User Service"
chmod +x "${REPO_DIR}/scripts/shairport-hook.sh" "${REPO_DIR}/scripts/apply-audio.sh"
"${REPO_DIR}/scripts/apply-audio.sh" --render-shairport

mkdir -p "${HOME}/.config/systemd/user"
SHAIRPORT_BIN="$(command -v shairport-sync)"
sed \
  -e "s|@SHAIRPORT_BIN@|${SHAIRPORT_BIN}|g" \
  -e "s|@HOME@|${HOME}|g" \
  -e "s|@REPO_DIR@|${REPO_DIR}|g" \
  "${REPO_DIR}/systemd/user/airplay-surround-shairport.service" \
  > "${HOME}/.config/systemd/user/airplay-surround-shairport.service"

systemctl --user daemon-reload
systemctl --user enable --now airplay-surround-shairport.service

log_ok "Stage 3 AirPlay 2 receiver installed and started."
