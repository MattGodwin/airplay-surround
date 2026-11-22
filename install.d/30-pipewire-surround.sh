#!/usr/bin/env bash
# Stage 2: PipeWire quad_sink (FL FR RL RR), 4 non-fallback mono loopbacks, stereo->quad upmix,
# default sink assignment, and live volume/trim/delay application.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root
load_configs

log_section "Rendering PipeWire Surround & Upmix Configuration"
chmod +x "${REPO_DIR}/scripts/apply-audio.sh"
"${REPO_DIR}/scripts/apply-audio.sh" --render-pipewire --restart-pipewire

# Install boot-time audio-apply user service so default sink, master volume, and trims persist
mkdir -p "${HOME}/.config/systemd/user"
sed "s|@REPO_DIR@|${REPO_DIR}|g" \
  "${REPO_DIR}/systemd/user/airplay-surround-audio-apply.service" \
  > "${HOME}/.config/systemd/user/airplay-surround-audio-apply.service"

systemctl --user daemon-reload
systemctl --user enable --now airplay-surround-audio-apply.service

log_ok "Stage 2 PipeWire surround routing and upmix installed."
