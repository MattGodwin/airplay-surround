#!/usr/bin/env bash
# Cleanly restart the audio stack, AirPlay 2 receiver, Bluetooth reconnect, and settings web UI.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

log_section "Restarting airplay-surround stack"
"${REPO_DIR}/scripts/apply-audio.sh" --all
"${REPO_DIR}/scripts/bt-reconnect.sh" || true
systemctl --user restart airplay-surround-web.service 2>/dev/null || true

log_ok "Stack restarted. Running self-test..."
"${REPO_DIR}/selftest.sh" || true
