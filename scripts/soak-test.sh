#!/usr/bin/env bash
# Stage 6: 30-minute soak test monitor.
# Watches Bluetooth speaker connectivity, PipeWire xruns, SoC temperature, throttling state,
# and memory usage every 60 seconds and prints a final health summary.
#
# Usage:
#   ./scripts/soak-test.sh [minutes]   # default: 30

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

MINUTES="${1:-30}"
START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
DROP_EVENTS=0
MAX_TEMP="0.0"

log_section "Starting ${MINUTES}-Minute Soak Test (${START_TS})"
log_info "Tip: Start AirPlay playback from your iPhone or Apple TV now."

for ((m=1; m<=MINUTES; m++)); do
  CONNECTED=0
  CONFIGURED=0
  for ch in FL FR RL RR; do
    mac_var="SPEAKER_${ch}_MAC"
    mac="${!mac_var:-}"
    [[ -n "$mac" ]] || continue
    CONFIGURED=$((CONFIGURED + 1))
    if bluetoothctl info "$mac" 2>/dev/null | grep -q 'Connected: yes'; then
      CONNECTED=$((CONNECTED + 1))
    else
      DROP_EVENTS=$((DROP_EVENTS + 1))
      log_warn "Minute ${m}: Speaker ${ch} (${mac}) disconnected!"
    fi
  done

  TEMP="n/a"
  if command -v vcgencmd >/dev/null 2>&1; then
    TEMP="$(vcgencmd measure_temp 2>/dev/null | sed 's/temp=//;s/'"'"'C//' || echo 'n/a')"
    THROT="$(vcgencmd get_throttled 2>/dev/null || echo 'n/a')"
  else
    THROT="n/a"
  fi

  MEM_AVAIL="$(free -m | awk '/^Mem:/ {print $7 "MB"}')"
  XRUNS="$(pw-top -b -n 1 2>/dev/null | awk '/bluez_output/ {sum += $9} END {print sum+0}' || echo 0)"

  log_info "[${m}/${MINUTES}m] speakers=${CONNECTED}/${CONFIGURED} xruns=${XRUNS} temp=${TEMP}C ${THROT} mem_avail=${MEM_AVAIL}"

  if [[ "$TEMP" != "n/a" ]]; then
    MAX_TEMP="$(python3 -c "import sys; print(f'{max(float(sys.argv[1]), float(sys.argv[2])):.1f}')" "$MAX_TEMP" "$TEMP" 2>/dev/null || echo "$MAX_TEMP")"
  fi

  if [[ $m -lt $MINUTES ]]; then
    sleep 60
  fi
done

log_section "Soak Test Complete"
log_info "Duration:          ${MINUTES} minutes"
log_info "Disconnect checks: ${DROP_EVENTS}"
log_info "Peak SoC temp:     ${MAX_TEMP} C"
log_info "Throttled state:   $(vcgencmd get_throttled 2>/dev/null || echo 'n/a')"
log_info "Recent PipeWire/BlueZ warnings since ${START_TS}:"
journalctl --user -u pipewire -u wireplumber -u airplay-surround-shairport --since "$START_TS" -p warning --no-pager 2>/dev/null | tail -n 25 || true
