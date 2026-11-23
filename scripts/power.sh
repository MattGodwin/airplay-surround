#!/usr/bin/env bash
# Effortless system power controller for airplay-surround:
#   standby  - Stop AirPlay/demos/clicks, gently mute, disconnect all 5 BT speakers, power off BT adapters
#              so speakers auto-power-off to save battery while the phone PWA stays ready to wake.
#   on       - Power on BT adapters, apply RF tuning, reconnect all speakers in parallel per adapter
#              (Pi-initiated so every speaker negotiates 48 kHz mono), start AirPlay, restore audio.
#   shutdown - Run clean standby so speakers disconnect, then power off the Raspberry Pi cleanly.
#   reboot   - Run clean standby so speakers disconnect, then reboot the Raspberry Pi.
#   restore  - Boot-time helper: enforce saved standby state if Pi rebooted while in standby.
#   status   - Print JSON power state & phase.
#
# Usage:
#   ./scripts/power.sh standby|on|shutdown|reboot|restore|status

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

mkdir -p "$STATE_PERSIST_DIR" "$STATE_RUNTIME_DIR" 2>/dev/null || true
PHASE_FILE="${STATE_RUNTIME_DIR}/power-phase.json"
IDLE_SLEEP_FLAG="${STATE_RUNTIME_DIR}/idle_sleep.flag"
LAST_AUDIO_FILE="${STATE_RUNTIME_DIR}/last_audio.ts"
LOCK_FILE="/run/user/$(id -u)/airplay-surround-bt-reconnect.lock"

write_phase() {
  local st="$1" phase="$2" pct="$3" detail="$4"
  python3 - "$PHASE_FILE" "$st" "$phase" "$pct" "$detail" <<'PY'
import json, pathlib, sys, time
p = pathlib.Path(sys.argv[1])
tmp = p.with_suffix(".tmp")
tmp.write_text(json.dumps({
    "state": sys.argv[2],
    "phase": sys.argv[3],
    "progress": int(sys.argv[4]),
    "detail": sys.argv[5],
    "updated_at": time.time(),
}), encoding="utf-8")
tmp.replace(p)
PY
}

current_state() {
  if is_standby; then
    printf 'standby'
  else
    printf 'on'
  fi
}

set_adapter_power() {
  local adapter="$1" powered="$2"
  [[ -e "/sys/class/bluetooth/${adapter}" ]] || return 0
  busctl set-property org.bluez "/org/bluez/${adapter}" org.bluez.Adapter1 Powered b "$powered" >/dev/null 2>&1 || true
}

disconnect_all_speakers() {
  for ch in FL FR RL RR FC; do
    local mac_var="SPEAKER_${ch}_MAC"
    local adp_var="SPEAKER_${ch}_ADAPTER"
    local mac="${!mac_var:-}"
    local adapter="${!adp_var:-hci0}"
    [[ -n "$mac" ]] || continue
    local mac_up="${mac^^}"
    local obj="/org/bluez/${adapter}/dev_${mac_up//:/_}"
    timeout 5 busctl call org.bluez "$obj" org.bluez.Device1 Disconnect >/dev/null 2>&1 || true
  done
}

fade_and_mute_quad() {
  command -v wpctl >/dev/null 2>&1 || return 0
  local quad_id
  quad_id="$(pw-dump Node 2>/dev/null | python3 -c '
import json, sys
for o in json.load(sys.stdin):
    if ((o.get("info") or {}).get("props") or {}).get("node.name") == "quad_sink":
        print(o["id"]); sys.exit(0)
sys.exit(1)
' 2>/dev/null || true)"
  [[ -n "$quad_id" ]] || return 0
  # Gentle 240 ms ramp down before mute to prevent any click
  local cur_pct="${MASTER_VOLUME_PCT:-40}"
  for frac in 0.7 0.4 0.15; do
    local v
    v="$(python3 -c "import sys; print(f'{max(0.0, min(1.0, float(sys.argv[1])/100.0 * float(sys.argv[2]))):.3f}')" "$cur_pct" "$frac")"
    wpctl set-volume "$quad_id" "$v" >/dev/null 2>&1 || true
    sleep 0.08
  done
  wpctl set-mute "$quad_id" 1 >/dev/null 2>&1 || true
}

do_standby() {
  local reason="${1:-Standby}"
  rm -f "$IDLE_SLEEP_FLAG" 2>/dev/null || true
  printf 'standby\n' > "$POWER_STATE_FILE"
  write_phase "standby" "stopping" 20 "${reason}: stopping playback..."

  # Stop any demo or sync click tracks cleanly
  python3 "${REPO_DIR}/scripts/surround-demo.py" --stop >/dev/null 2>&1 || true
  python3 "${REPO_DIR}/scripts/sync-tools.py" --stop >/dev/null 2>&1 || true

  fade_and_mute_quad

  # Stop AirPlay 2 receiver so Surround Speakers cleanly disappears from iPhone/Apple TV
  write_phase "standby" "stopping_airplay" 45 "${reason}: stopping AirPlay..."
  systemctl --user stop airplay-surround-shairport.service >/dev/null 2>&1 || true
  printf 'idle %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${STATE_RUNTIME_DIR}/airplay.state" 2>/dev/null || true

  # Disconnect all Bluetooth speakers so they enter auto-sleep / power off
  write_phase "standby" "disconnecting" 70 "${reason}: disconnecting speakers..."
  disconnect_all_speakers
  sleep 0.5

  # Power off BT adapters over D-Bus so speakers can't auto-reconnect while off
  write_phase "standby" "adapters_off" 90 "${reason}: turning off Bluetooth radios..."
  set_adapter_power hci0 false
  set_adapter_power hci1 false

  write_phase "standby" "idle" 100 "System off — speakers disconnected"
  log_ok "System is now in standby (all speakers disconnected, AirPlay stopped)."
}

do_idle_sleep() {
  local mins="${IDLE_DISCONNECT_MIN:-5}"
  printf '%s\n' "$(date +%s)" > "$IDLE_SLEEP_FLAG"
  write_phase "idle_sleep" "disconnecting" 50 "No audio for ${mins} min — disconnecting speakers..."

  fade_and_mute_quad
  disconnect_all_speakers
  sleep 0.5

  # Power off BT radios so speakers cannot self-reconnect and can complete their built-in auto-power-off timer.
  # AirPlay stays advertised so starting playback auto-wakes the speakers!
  set_adapter_power hci0 false
  set_adapter_power hci1 false

  write_phase "idle_sleep" "idle" 100 "Disconnected after ${mins} min of silence — start AirPlay or tap Turn On to reconnect"
  log_ok "Auto-disconnected speakers after ${mins} min of silence (AirPlay stays ready to auto-wake)."
}

connect_adapter_speakers() {
  local target_adapter="$1"
  for ch in FL FR RL RR FC; do
    local mac_var="SPEAKER_${ch}_MAC"
    local adp_var="SPEAKER_${ch}_ADAPTER"
    local mac="${!mac_var:-}"
    local adapter="${!adp_var:-hci0}"
    [[ -n "$mac" && "$adapter" == "$target_adapter" ]] || continue
    if bt_device_connect "$mac" "$adapter"; then
      log_info "Woke speaker ${ch} (${mac} on ${adapter})"
      sleep 1
    else
      log_warn "Speaker ${ch} (${mac}) did not answer yet (if it powered off, turn it on and it will auto-connect)"
    fi
  done
}

do_on() {
  rm -f "$IDLE_SLEEP_FLAG" 2>/dev/null || true
  printf '%s\n' "$(date +%s)" > "$LAST_AUDIO_FILE" 2>/dev/null || true
  printf 'on\n' > "$POWER_STATE_FILE"
  # Clear exponential reconnect backoffs so all speakers reconnect promptly
  rm -f "${STATE_RUNTIME_DIR}"/backoff.* 2>/dev/null || true

  write_phase "waking" "adapters_on" 15 "Powering on Bluetooth radios..."
  sudo -n rfkill unblock bluetooth >/dev/null 2>&1 || true
  set_adapter_power hci0 true
  set_adapter_power hci1 true
  sleep 1

  write_phase "waking" "tuning" 30 "Applying RF tuning..."
  "${REPO_DIR}/scripts/bt-adapter-tune.sh" >/dev/null 2>&1 || true

  # Connect hci0 (FL, FR) and hci1 (RL, RR, FC) in parallel from the Pi side so all 5 lock onto 48 kHz mono!
  write_phase "waking" "connecting" 55 "Connecting speakers..."
  connect_adapter_speakers hci0 &
  local pid0=$!
  connect_adapter_speakers hci1 &
  local pid1=$!
  wait "$pid0" || true
  wait "$pid1" || true

  # Re-apply ACL 2-DH3 packet lock & AFH maps on newly formed links
  "${REPO_DIR}/scripts/bt-adapter-tune.sh" >/dev/null 2>&1 || true

  write_phase "waking" "starting_airplay" 80 "Starting AirPlay & restoring audio..."
  systemctl --user start airplay-surround-shairport.service >/dev/null 2>&1 || true
  "${REPO_DIR}/scripts/apply-audio.sh" --apply-live >/dev/null 2>&1 || true

  write_phase "on" "ready" 100 "System on"
  log_ok "System is awake and ready."
}

CMD="${1:-status}"

if [[ "$CMD" == "status" ]]; then
  if [[ -f "$PHASE_FILE" ]]; then
    cat "$PHASE_FILE"
  else
    printf '{"state":"%s","phase":"ready","progress":100,"detail":""}\n' "$(current_state)"
  fi
  exit 0
fi

# Serialize all power transitions with bt-reconnect.sh & pair-speaker.sh
exec 9>"$LOCK_FILE"
flock -w 20 9 || true

case "$CMD" in
  standby)
    do_standby "Turning off"
    ;;
  idle-sleep)
    do_idle_sleep
    ;;
  on|wake)
    do_on
    ;;
  restore)
    if is_standby; then
      log_info "Boot restore: saved power state is standby — enforcing standby mode."
      do_standby "Boot standby"
    else
      write_phase "on" "ready" 100 "System on"
    fi
    ;;
  shutdown)
    do_standby "Shutting down"
    write_phase "shutdown" "poweroff" 100 "Shutting down Raspberry Pi — safe to unplug in ~15 s"
    sudo -n systemctl poweroff || sudo -n shutdown -h +0 "Shutdown requested from AirPlay Surround Web UI"
    ;;
  reboot)
    do_standby "Rebooting"
    # Keep system set to wake cleanly after reboot unless user wanted standby
    printf 'on\n' > "$POWER_STATE_FILE"
    write_phase "rebooting" "reboot" 100 "Rebooting Raspberry Pi..."
    sudo -n systemctl reboot || sudo -n shutdown -r +0 "Reboot requested from AirPlay Surround Web UI"
    ;;
  *)
    die "Usage: $0 {standby|on|shutdown|reboot|restore|status}"
    ;;
esac
