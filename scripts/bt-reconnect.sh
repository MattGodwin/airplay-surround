#!/usr/bin/env bash
# Quietly reconnect trusted KALLSUP / Boom 2 Bluetooth speakers that have dropped.
# Triggered every 15 s by airplay-surround-bt-reconnect.timer (or manually from the web UI).
#
# Hardened design:
#   - Exits immediately when system is in Standby mode (never wakes powered-off speakers).
#   - Per-speaker exponential backoff (15s -> 30s -> 60s -> 120s -> 300s) so an offline speaker
#     does not continuously page on 2.4 GHz and stutter active speakers.
#   - Never restarts filter-chain.service on reconnect (node.linger + target.object relinks cleanly
#     with zero audio drop and zero phase-offset randomization).
#   - Checks negotiated PipeWire codec/rate: if any speaker self-connected in 44.1 kHz stereo SBC
#     instead of 48 kHz mono, cleanly reconnects it from the Pi side.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

FORCE_NOW=0
if [[ "${1:-}" == "--force" ]]; then
  FORCE_NOW=1
fi

# Never reconnect speakers while the system is turned off (standby) or auto-disconnected from silence
if is_standby; then
  exit 0
fi

IDLE_SLEEP_FLAG="${STATE_RUNTIME_DIR}/idle_sleep.flag"
if [[ -f "$IDLE_SLEEP_FLAG" ]]; then
  if [[ $FORCE_NOW -eq 1 ]]; then
    exec "${REPO_DIR}/scripts/power.sh" on
  fi
  exit 0
fi

LOCK_FILE="/run/user/$(id -u)/airplay-surround-bt-reconnect.lock"
exec 9>"$LOCK_FILE"
flock -n 9 || exit 0

mkdir -p "$STATE_RUNTIME_DIR" 2>/dev/null || true
NOW_TS="$(date +%s)"

if [[ $FORCE_NOW -eq 1 ]]; then
  rm -f "${STATE_RUNTIME_DIR}"/backoff.* 2>/dev/null || true
fi

RECONNECTED=0
HCI1_FAILED=0
HCI1_ANY_CONNECTED=0

for ch in FL FR RL RR FC; do
  mac_var="SPEAKER_${ch}_MAC"
  adp_var="SPEAKER_${ch}_ADAPTER"
  mac="${!mac_var:-}"
  adapter="${!adp_var:-hci0}"
  [[ -n "$mac" ]] || continue

  mac_up="${mac^^}"
  mac_safe="${mac_up//:/_}"
  backoff_file="${STATE_RUNTIME_DIR}/backoff.${mac_safe}"

  info="$(bt_device_info "$mac_up" "$adapter" 2>/dev/null || true)"
  if printf '%s\n' "$info" | grep -q 'Connected: yes'; then
    rm -f "$backoff_file" 2>/dev/null || true
    [[ "$adapter" == "hci1" ]] && HCI1_ANY_CONNECTED=1
    continue
  fi
  if ! printf '%s\n' "$info" | grep -q 'Trusted: yes'; then
    continue
  fi

  # Check per-speaker exponential backoff so turned-off speakers don't cause continuous 2.4 GHz paging
  if [[ $FORCE_NOW -eq 0 && -f "$backoff_file" ]]; then
    read -r next_try cur_step < "$backoff_file" 2>/dev/null || { next_try=0; cur_step=15; }
    if (( NOW_TS < next_try )); then
      continue
    fi
  fi

  if bt_device_connect "$mac_up" "$adapter"; then
    log_info "Reconnected speaker ${ch} (${mac_up} on ${adapter})"
    rm -f "$backoff_file" 2>/dev/null || true
    RECONNECTED=$((RECONNECTED + 1))
    [[ "$adapter" == "hci1" ]] && HCI1_ANY_CONNECTED=1
    sleep 1
  else
    [[ "$adapter" == "hci1" ]] && HCI1_FAILED=$((HCI1_FAILED + 1))
    prev_step=15
    if [[ -f "$backoff_file" ]]; then
      read -r _ prev_step < "$backoff_file" 2>/dev/null || prev_step=15
    fi
    next_step=$(( prev_step * 2 ))
    (( next_step > 300 )) && next_step=300
    printf '%s %s\n' "$(( NOW_TS + prev_step ))" "$next_step" > "$backoff_file" 2>/dev/null || true
  fi
done

# Self-heal wedged USB Bluetooth adapter (Broadcom BCM20702A1 USB Bulk OUT hang after link tx timeout)
if [[ -e /sys/class/bluetooth/hci1 && $HCI1_FAILED -ge 2 && $HCI1_ANY_CONNECTED -eq 0 ]]; then
  RESET_STAMP="${STATE_RUNTIME_DIR}/hci1_reset.ts"
  LAST_TS="$(cat "$RESET_STAMP" 2>/dev/null || echo 0)"
  if (( NOW_TS - LAST_TS >= 120 )); then
    if dmesg 2>/dev/null | tail -n 80 | grep -qE 'hci1:.*(link tx timeout|killing stalled connection|tx timeout)'; then
      printf '%s\n' "$NOW_TS" > "$RESET_STAMP" 2>/dev/null || true
      log_warn "Detected wedged USB Bluetooth adapter (hci1); reloading btusb to recover..."
      if sudo -n modprobe -r btusb >/dev/null 2>&1; then
        sleep 1
        sudo -n modprobe btusb >/dev/null 2>&1 || true
        sleep 3
        sudo -n rfkill unblock bluetooth >/dev/null 2>&1 || true
        "${REPO_DIR}/scripts/bt-adapter-tune.sh" >/dev/null 2>&1 || true
        sleep 1
        for ch in RL RR FC; do
          mac_var="SPEAKER_${ch}_MAC"
          adp_var="SPEAKER_${ch}_ADAPTER"
          mac="${!mac_var:-}"
          adapter="${!adp_var:-hci0}"
          [[ -n "$mac" && "$adapter" == "hci1" ]] || continue
          if bt_device_connect "$mac" "hci1"; then
            log_info "Reconnected ${ch} (${mac}) on hci1 after USB BT recovery"
            mac_u="${mac^^}"
            rm -f "${STATE_RUNTIME_DIR}/backoff.${mac_u//:/_}" 2>/dev/null || true
            RECONNECTED=$((RECONNECTED + 1))
            sleep 1
          fi
        done
      fi
    fi
  fi
fi

# Guard against remote-initiated 44.1 kHz stereo SBC fallback (e.g. Boom 2 self-reconnecting):
# only check when idle (not playing AirPlay) so we never interrupt active music.
AIRPLAY_STATE="$(awk '{print $1}' "${STATE_RUNTIME_DIR}/airplay.state" 2>/dev/null || echo idle)"
if [[ "$AIRPLAY_STATE" != "active" ]] && command -v pw-dump >/dev/null 2>&1; then
  WRONG_MACS="$(pw-dump Node 2>/dev/null | python3 -c '
import json, sys
for o in json.load(sys.stdin):
    props = (o.get("info") or {}).get("props") or {}
    name = props.get("node.name", "")
    if not name.startswith("bluez_output."):
        continue
    fmts = ((o.get("info") or {}).get("params") or {}).get("Format") or []
    if not fmts:
        continue
    f = fmts[0]
    if f.get("channels") != 1 or f.get("rate") != 48000:
        mac = name.split(".")[1].replace("_", ":")
        print(mac)
' 2>/dev/null || true)"
  for wmac in $WRONG_MACS; do
    for ch in FL FR RL RR FC; do
      mac_var="SPEAKER_${ch}_MAC"
      adp_var="SPEAKER_${ch}_ADAPTER"
      if [[ "${!mac_var^^}" == "${wmac^^}" ]]; then
        adapter="${!adp_var:-hci0}"
        mac_u="${wmac^^}"
        obj="/org/bluez/${adapter}/dev_${mac_u//:/_}"
        log_info "Speaker ${ch} (${mac_u}) negotiated non-48kHz-mono codec; reconnecting from Pi side..."
        timeout 5 busctl call org.bluez "$obj" org.bluez.Device1 Disconnect >/dev/null 2>&1 || true
        sleep 1
        if bt_device_connect "$mac_u" "$adapter"; then
          RECONNECTED=$((RECONNECTED + 1))
          sleep 1
        fi
        break
      fi
    done
  done
fi

# Check if Boom 2 (FC) connection state changed so auto-EQ switches cleanly
EQ_CHANGED=0
if [[ "${EQ_AUTO_BOOM:-1}" == "1" && -n "${SPEAKER_FC_MAC:-}" ]]; then
  WANT_EQ="solo"
  if bt_device_info "${SPEAKER_FC_MAC}" "${SPEAKER_FC_ADAPTER:-hci1}" 2>/dev/null | grep -q 'Connected: yes'; then
    WANT_EQ="boom"
  fi
  CUR_EQ="$(cat "${STATE_RUNTIME_DIR}/eq_mode.state" 2>/dev/null || echo '')"
  if [[ "$CUR_EQ" != "$WANT_EQ" ]]; then
    log_info "Boom 2 (FC) state changed (${CUR_EQ:-init} -> ${WANT_EQ}); auto-switching KALLSUP EQ..."
    EQ_CHANGED=1
  fi
fi

# Guard against speaker-initiated "> ACL" dual-role scatternet & self-heal adapter tuning.
# Throttle HCI ioctls to once every 60 s (unless a speaker just reconnected) so we never poke
# active Bluetooth controllers unnecessarily during prolonged movie viewing!
TUNE_CHECK_STAMP="${STATE_RUNTIME_DIR}/bt_tune_check.ts"
LAST_TUNE_CHECK="$(cat "$TUNE_CHECK_STAMP" 2>/dev/null || echo 0)"
if [[ $RECONNECTED -gt 0 || $FORCE_NOW -eq 1 ]] || (( NOW_TS - LAST_TUNE_CHECK >= 60 )); then
  printf '%s\n' "$NOW_TS" > "$TUNE_CHECK_STAMP" 2>/dev/null || true

  for hci_name in hci0 hci1; do
    [[ -e "/sys/class/bluetooth/${hci_name}" ]] || continue
    con_out="$(timeout 3 hcitool -i "$hci_name" con 2>/dev/null || true)"
    total_acl="$(printf '%s\n' "$con_out" | grep -c 'ACL ' || true)"
    if (( total_acl >= 2 )); then
      while read -r in_mac; do
        [[ -n "$in_mac" ]] || continue
        mac_u="${in_mac^^}"
        obj="/org/bluez/${hci_name}/dev_${mac_u//:/_}"
        log_warn "Detected incoming (> ACL) scatternet link ${mac_u} on ${hci_name}; reconnecting as Pi-initiated CENTRAL..."
        timeout 5 busctl call org.bluez "$obj" org.bluez.Device1 Disconnect >/dev/null 2>&1 || true
        sleep 1.5
        if bt_device_connect "$mac_u" "$hci_name"; then
          RECONNECTED=$((RECONNECTED + 1))
          sleep 1
        fi
      done < <(printf '%s\n' "$con_out" | awk '$1==">" && $2=="ACL" {print $3}')
    fi
  done

  NEED_TUNE=0
  if [[ $RECONNECTED -gt 0 ]]; then
    NEED_TUNE=1
  else
    CUR_HANDLES="$(for a in hci0 hci1; do [[ -e "/sys/class/bluetooth/$a" ]] && timeout 3 hcitool -i "$a" con 2>/dev/null | awk -v a="$a" '/handle/ {for(i=1;i<=NF;i++) if($i=="handle") print a":"$(i+1)}'; done | sort | tr '\n' ' ')"
    PREV_HANDLES="$(cat "${STATE_RUNTIME_DIR}/bt_tuned_handles" 2>/dev/null || true)"
    if [[ "$CUR_HANDLES" != "$PREV_HANDLES" ]]; then
      NEED_TUNE=1
    elif timeout 3 hciconfig -a 2>/dev/null | grep -qE 'Link policy:.*(SNIFF|RSWITCH)|Link mode:.*PERIPHERAL'; then
      NEED_TUNE=1
    fi
  fi

  if [[ $NEED_TUNE -eq 1 ]]; then
    "${REPO_DIR}/scripts/bt-adapter-tune.sh" >/dev/null 2>&1 || true
    CUR_HANDLES="$(for a in hci0 hci1; do [[ -e "/sys/class/bluetooth/$a" ]] && timeout 3 hcitool -i "$a" con 2>/dev/null | awk -v a="$a" '/handle/ {for(i=1;i<=NF;i++) if($i=="handle") print a":"$(i+1)}'; done | sort | tr '\n' ' ')"
    printf '%s' "$CUR_HANDLES" > "${STATE_RUNTIME_DIR}/bt_tuned_handles" 2>/dev/null || true
  fi
fi

if [[ $EQ_CHANGED -eq 1 ]]; then
  "${REPO_DIR}/scripts/apply-audio.sh" --render-pipewire --restart-pipewire >/dev/null 2>&1 || true
elif [[ $RECONNECTED -gt 0 ]]; then
  # Do NOT restart filter-chain.service! node.linger + target.object relinks automatically
  # with zero audio gap on other speakers and zero clock-phase re-randomization.
  sleep 1
  "${REPO_DIR}/scripts/apply-audio.sh" --apply-live >/dev/null 2>&1 || true
fi

# Silence auto-disconnect (default 5 min): disconnect Bluetooth speakers when no real audio has
# played for IDLE_DISCONNECT_MIN minutes so IKEA KALLSUP speakers can run their built-in auto-power-off.
IDLE_MIN="${IDLE_DISCONNECT_MIN:-5}"
if [[ "$IDLE_MIN" =~ ^[0-9]+$ ]] && (( IDLE_MIN > 0 )); then
  LAST_AUDIO_FILE="${STATE_RUNTIME_DIR}/last_audio.ts"
  ANY_CONNECTED=0
  for ch in FL FR RL RR FC; do
    mac_var="SPEAKER_${ch}_MAC"
    adp_var="SPEAKER_${ch}_ADAPTER"
    mac="${!mac_var:-}"
    adapter="${!adp_var:-hci0}"
    [[ -n "$mac" ]] || continue
    if bt_device_info "${mac^^}" "$adapter" 2>/dev/null | grep -q 'Connected: yes'; then
      ANY_CONNECTED=1
      break
    fi
  done

  if (( ANY_CONNECTED == 1 )); then
    PROBE_STAMP="${STATE_RUNTIME_DIR}/last_silence_probe.ts"
    LAST_PROBE="$(cat "$PROBE_STAMP" 2>/dev/null || echo 0)"
    # Only sample quad_sink at most once every 60 s (and skip pw-record completely when AirPlay is idle!)
    # so we NEVER mutate the live PipeWire audio graph every 15 s during prolonged movie viewing.
    if [[ ! -f "$LAST_AUDIO_FILE" || $RECONNECTED -gt 0 ]]; then
      printf '%s\n' "$NOW_TS" > "$LAST_AUDIO_FILE" 2>/dev/null || true
    elif (( NOW_TS - LAST_PROBE >= 60 )); then
      printf '%s\n' "$NOW_TS" > "$PROBE_STAMP" 2>/dev/null || true
      AUDIO_LIVE="$(python3 - "${STATE_RUNTIME_DIR}" <<'PY'
import json, os, select, struct, subprocess, sys, time

state_dir = sys.argv[1]
# 1. Check demo / sync clicks
for fn in ("demo.json", "sync-clicks.json"):
    fp = os.path.join(state_dir, fn)
    if os.path.isfile(fp):
        try:
            pid = int(json.loads(open(fp).read()).get("pid", 0))
            if pid > 1:
                os.kill(pid, 0)
                print("1")
                sys.exit(0)
        except Exception:
            pass

# 2. If AirPlay is already idle, no need to attach pw-record to the PipeWire graph at all!
ap_file = os.path.join(state_dir, "airplay.state")
ap_state = open(ap_file).read().strip().split()[0] if os.path.isfile(ap_file) else "idle"
if ap_state != "active":
    print("0")
    sys.exit(0)

# 3. AirPlay is active: probe 160 ms of quad_sink once per minute to catch paused-on-zeros
try:
    proc = subprocess.Popen(
        ["pw-record", "--target", "quad_sink", "--rate", "48000", "--channels", "4", "--format", "s16", "-"],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    )
    need = int(48000 * 0.16) * 4 * 2
    buf = b""
    t0 = time.time()
    try:
        while len(buf) < need and time.time() - t0 < 0.7:
            r, _, _ = select.select([proc.stdout], [], [], 0.2)
            if r:
                chunk = proc.stdout.read(min(16384, need - len(buf)))
                if not chunk:
                    break
                buf += chunk
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=1)
        except Exception:
            proc.kill()
    n = len(buf) // 2
    if n > 0:
        samples = struct.unpack(f"<{n}h", buf[: n * 2])
        peak = max(abs(min(samples)), abs(max(samples)))
        if peak > 16:
            print("1")
            sys.exit(0)
except Exception:
    print("1")
    sys.exit(0)

print("0")
PY
)"
      if [[ "$AUDIO_LIVE" == "1" ]]; then
        printf '%s\n' "$NOW_TS" > "$LAST_AUDIO_FILE" 2>/dev/null || true
      else
        LAST_TS="$(cat "$LAST_AUDIO_FILE" 2>/dev/null || echo "$NOW_TS")"
        IDLE_LIMIT_SEC=$(( IDLE_MIN * 60 ))
        if (( NOW_TS - LAST_TS >= IDLE_LIMIT_SEC )); then
          log_info "No audio for ${IDLE_MIN} min (${IDLE_LIMIT_SEC}s) — auto-disconnecting speakers..."
          exec 9>&-
          exec "${REPO_DIR}/scripts/power.sh" idle-sleep
        fi
      fi
    fi
  fi
fi
