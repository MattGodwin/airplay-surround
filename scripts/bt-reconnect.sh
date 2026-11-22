#!/usr/bin/env bash
# Quietly reconnect trusted KALLSUP Bluetooth speakers that have dropped.
# Triggered every 45 s by airplay-surround-bt-reconnect.timer (or manually from the web UI).

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

LOCK_FILE="/run/user/$(id -u)/airplay-surround-bt-reconnect.lock"
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

RECONNECTED=0
for ch in FL FR RL RR; do
  mac_var="SPEAKER_${ch}_MAC"
  mac="${!mac_var:-}"
  [[ -n "$mac" ]] || continue

  info="$(bluetoothctl info "$mac" 2>/dev/null || true)"
  if printf '%s\n' "$info" | grep -q 'Connected: yes'; then
    continue
  fi
  if ! printf '%s\n' "$info" | grep -q 'Trusted: yes'; then
    continue
  fi

  # Quiet reconnect attempt with bounded timeout so a sleeping speaker never stalls the loop
  if timeout 10 bluetoothctl connect "$mac" >/dev/null 2>&1; then
    log_info "Reconnected speaker ${ch} (${mac})"
    RECONNECTED=$((RECONNECTED + 1))
    # Brief pause between speakers to avoid Bluetooth paging collisions
    sleep 1
  fi
done

if [[ $RECONNECTED -gt 0 ]]; then
  sleep 2
  "${REPO_DIR}/scripts/apply-audio.sh" --apply-live >/dev/null 2>&1 || true
fi
