#!/usr/bin/env bash
# Quick human-readable status overview for airplay-surround.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

log_section "System"
printf 'Host:      %s (%s)\n' "$(hostname)" "$(hostname -I 2>/dev/null | awk '{print $1}')"
printf 'Power:     %s\n' "$(is_standby && echo 'standby (off)' || echo 'on')"
printf 'Uptime:    %s\n' "$(uptime -p 2>/dev/null || uptime)"
if command -v vcgencmd >/dev/null 2>&1; then
  printf 'SoC:       %s, %s\n' "$(vcgencmd measure_temp 2>/dev/null || echo n/a)" "$(vcgencmd get_throttled 2>/dev/null || echo n/a)"
fi

log_section "Services"
for svc in bluetooth avahi-daemon nqptp; do
  printf '  [sys ] %-35s %s\n' "${svc}.service" "$(systemctl is-active "${svc}.service" 2>/dev/null || echo inactive)"
done
for usvc in pipewire pipewire-pulse wireplumber filter-chain airplay-surround-bt-reconnect.timer airplay-surround-shairport airplay-surround-web; do
  unit="$usvc"
  [[ "$unit" == *.* ]] || unit="${unit}.service"
  printf '  [user] %-35s %s\n' "$unit" "$(systemctl --user is-active "$unit" 2>/dev/null || echo inactive)"
done

log_section "Bluetooth Speakers"
for ch in FL FR FC RL RR; do
  mac_var="SPEAKER_${ch}_MAC"
  adp_var="SPEAKER_${ch}_ADAPTER"
  delay_var="DELAY_${ch}_MS"
  trim_var="TRIM_${ch}_DB"
  mac="${!mac_var:-}"
  adapter="${!adp_var:-hci0}"
  if [[ -z "$mac" ]]; then
    printf '  %-2s  (unconfigured)\n' "$ch"
    continue
  fi
  conn="disconnected"
  if bt_device_info "$mac" "$adapter" 2>/dev/null | grep -q 'Connected: yes'; then
    conn="connected"
  fi
  printf '  %-2s  %-17s  (%s)  %-12s  delay=%3sms  trim=%+5sdB\n' "$ch" "$mac" "$adapter" "$conn" "${!delay_var:-0}" "${!trim_var:-0.0}"
done

log_section "AirPlay & Audio"
AIRPLAY_STATE="idle"
if [[ -f "${STATE_RUNTIME_DIR}/airplay.state" ]]; then
  AIRPLAY_STATE="$(cat "${STATE_RUNTIME_DIR}/airplay.state")"
fi
printf 'AirPlay Name:   %s\n' "${AIRPLAY_NAME:-Surround Speakers}"
printf 'AirPlay State:  %s\n' "$AIRPLAY_STATE"
printf 'Lip-sync:       %s ms\n' "${LIPSYNC_OFFSET_MS:--200}"
printf 'Master Volume:  %s%%\n' "${MASTER_VOLUME_PCT:-75}"
printf 'Upmix:          %s (rear preset: %s, delay: %sms)\n' "${UPMIX_MODE:-psd}" "${REAR_PRESET:-medium}" "${UPMIX_REAR_DELAY_MS:-15}"
printf 'Web UI:         http://%s.local:%s\n' "$(hostname)" "${WEB_PORT:-8080}"
