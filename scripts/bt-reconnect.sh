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
for ch in FL FR RL RR FC; do
  mac_var="SPEAKER_${ch}_MAC"
  adp_var="SPEAKER_${ch}_ADAPTER"
  mac="${!mac_var:-}"
  adapter="${!adp_var:-hci0}"
  [[ -n "$mac" ]] || continue

  info="$(bt_device_info "$mac" "$adapter" 2>/dev/null || true)"
  if printf '%s\n' "$info" | grep -q 'Connected: yes'; then
    continue
  fi
  if ! printf '%s\n' "$info" | grep -q 'Trusted: yes'; then
    continue
  fi

  # Quiet reconnect attempt with bounded timeout on the speaker's assigned adapter
  if bt_device_connect "$mac" "$adapter"; then
    log_info "Reconnected speaker ${ch} (${mac} on ${adapter})"
    RECONNECTED=$((RECONNECTED + 1))
    # Brief pause between speakers to avoid Bluetooth paging collisions
    sleep 1
  fi
done

if [[ $RECONNECTED -gt 0 ]]; then
  sleep 2
  systemctl --user restart filter-chain.service >/dev/null 2>&1 || true
  sleep 1
  "${REPO_DIR}/scripts/apply-audio.sh" --apply-live >/dev/null 2>&1 || true
fi
