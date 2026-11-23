#!/usr/bin/env bash
# Non-interactive KALLSUP speaker pairing, connecting, and channel assignment helper.
#
# Usage:
#   ./scripts/pair-speaker.sh --connect-only <MAC>
#   ./scripts/pair-speaker.sh --mac <MAC> <FL|FR|RL|RR> [adapter]
#   ./scripts/pair-speaker.sh <FL|FR|RL|RR> [scan_seconds] [adapter]

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

CONNECT_ONLY=0
MAC=""
CH=""
ADAPTER="hci0"
SCAN_SECS="15"

if [[ "${1:-}" == "--connect-only" ]]; then
  CONNECT_ONLY=1
  MAC="${2:?--connect-only requires a Bluetooth MAC address}"
elif [[ "${1:-}" == "--mac" ]]; then
  MAC="${2:?--mac requires a Bluetooth MAC address}"
  CH="${3:?Usage: $0 --mac <MAC> <FL|FR|RL|RR> [adapter]}"
  ADAPTER="${4:-hci0}"
else
  CH="${1:?Usage: $0 [--connect-only <MAC> | --mac <MAC> <CH> | <CH> [scan_secs]]}"
  SCAN_SECS="${2:-15}"
  ADAPTER="${3:-hci0}"
fi

if [[ -n "$CH" ]]; then
  CH="${CH^^}"
  case "$CH" in
    FL|FR|RL|RR|FC) ;;
    *) die "Channel must be FL, FR, RL, RR, or FC (got: ${CH})" ;;
  esac
fi

# Serialize with bt-reconnect.sh so periodic reconnects never collide with pairing/connecting on hci1
LOCK_FILE="/run/user/$(id -u)/airplay-surround-bt-reconnect.lock"
exec 9>"$LOCK_FILE"
flock -w 15 9 || true

# Auto-pick hci1 when dual-adapter is active and pairing rear/center speakers (or if device is on hci1)
MAC_UP="${MAC^^}"
MAC_UNDER="${MAC_UP//:/_}"
if [[ -e /sys/class/bluetooth/hci1 ]]; then
  if [[ "$CH" == "RL" || "$CH" == "RR" || "$CH" == "FC" ]]; then
    ADAPTER="hci1"
  elif [[ -n "$MAC_UP" ]] && busctl introspect org.bluez "/org/bluez/hci1/dev_${MAC_UNDER}" org.bluez.Device1 >/dev/null 2>&1; then
    ADAPTER="hci1"
  elif [[ $CONNECT_ONLY -eq 1 && -n "$MAC_UP" ]] && ! busctl introspect org.bluez "/org/bluez/hci0/dev_${MAC_UNDER}" org.bluez.Device1 >/dev/null 2>&1; then
    # Default new speakers to hci1 once hci0 already has 2 speakers
    ADAPTER="hci1"
  fi
fi
CTRL_MAC="$(bt_adapter_mac "$ADAPTER")"

if [[ -z "$MAC" ]]; then
  log_info "Scanning for speakers on ${ADAPTER} for ${SCAN_SECS}s..."
  if [[ -n "$CTRL_MAC" ]]; then
    (printf 'select %s\nscan on\n' "$CTRL_MAC"; sleep "$SCAN_SECS"; printf 'scan off\nquit\n') | timeout $((SCAN_SECS + 5)) bluetoothctl >/dev/null 2>&1 || true
  else
    bluetoothctl --timeout "$SCAN_SECS" scan on >/dev/null 2>&1 || true
  fi

  EXISTING_MACS="${SPEAKER_FL_MAC:-} ${SPEAKER_FR_MAC:-} ${SPEAKER_RL_MAC:-} ${SPEAKER_RR_MAC:-} ${SPEAKER_FC_MAC:-}"
  CANDIDATES=()
  while IFS= read -r line; do
    dev_mac="$(awk '{print $2}' <<<"$line")"
    [[ " ${EXISTING_MACS^^} " == *" ${dev_mac^^} "* ]] && continue
    CANDIDATES+=("$line")
  done < <(bluetoothctl devices | grep -iE 'KALLSUP|IKEA|Soundcore|Boom|Anker' || true)

  if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
    die "No unassigned speaker found. Put your KALLSUP or Soundcore Boom 2 into Bluetooth pairing mode and retry."
  fi
  MAC="$(awk '{print $2}' <<<"${CANDIDATES[0]}")"
fi

MAC="${MAC^^}"
INFO="$(bt_device_info "$MAC" "$ADAPTER" 2>/dev/null || true)"

# Ensure speaker is paired AND bonded on the selected adapter
if ! printf '%s\n' "$INFO" | grep -q 'Paired: yes' || ! printf '%s\n' "$INFO" | grep -q 'Bonded: yes'; then
  log_info "Pairing & bonding ${MAC} on ${ADAPTER}..."
  (
    if [[ -n "$CTRL_MAC" ]]; then printf 'select %s\n' "$CTRL_MAC"; fi
    printf 'agent NoInputNoOutput\n'
    printf 'default-agent\n'
    sleep 1
    printf 'pair %s\n' "$MAC"
    sleep 7
    printf 'trust %s\n' "$MAC"
    sleep 1
    printf 'quit\n'
  ) | timeout 20 bluetoothctl >/dev/null 2>&1 || true

  INFO="$(bt_device_info "$MAC" "$ADAPTER" 2>/dev/null || true)"
  if ! printf '%s\n' "$INFO" | grep -q 'Paired: yes'; then
    die "Could not pair ${MAC} on ${ADAPTER}. Put the speaker in Bluetooth pairing mode and try again."
  fi
fi

if [[ -n "$CTRL_MAC" ]]; then
  (printf 'select %s\ntrust %s\nquit\n' "$CTRL_MAC" "$MAC") | timeout 5 bluetoothctl >/dev/null 2>&1 || true
else
  bluetoothctl trust "$MAC" >/dev/null 2>&1 || true
fi

# Connect if not already connected (retry once; auto-recover wedged hci1 USB dongle if needed)
if ! printf '%s\n' "$INFO" | grep -q 'Connected: yes'; then
  log_info "Connecting ${MAC} on ${ADAPTER}..."
  if ! bt_device_connect "$MAC" "$ADAPTER"; then
    sleep 2
    if ! bt_device_connect "$MAC" "$ADAPTER"; then
      if [[ "$ADAPTER" == "hci1" ]] && dmesg 2>/dev/null | tail -n 80 | grep -qE 'hci1:.*(link tx timeout|killing stalled connection|tx timeout)'; then
        log_warn "hci1 USB Bluetooth pipe stalled; resetting btusb and retrying ${MAC}..."
        if sudo -n modprobe -r btusb >/dev/null 2>&1; then
          sleep 1
          sudo -n modprobe btusb >/dev/null 2>&1 || true
          sleep 3
          sudo -n rfkill unblock bluetooth >/dev/null 2>&1 || true
          sudo -n hciconfig hci1 up >/dev/null 2>&1 || true
          sudo -n hciconfig hci1 lp NONE >/dev/null 2>&1 || true
          sleep 1
        fi
      fi
      if ! bt_device_connect "$MAC" "$ADAPTER"; then
        die "Paired ${MAC} on ${ADAPTER} but could not connect. Make sure the speaker is powered on and try again."
      fi
    fi
  fi
  sleep 2
fi

PW_NODE="$(mac_to_pw_node "$MAC")"
log_info "Connected ${MAC} (${ADAPTER}) -> PipeWire node ${PW_NODE}"

# Save to config/speakers.local if a channel was requested (and deduplicate MAC across slots)
if [[ $CONNECT_ONLY -eq 0 && -n "$CH" ]]; then
  python3 - "${CONFIG_DIR}/speakers.local" "$CH" "$MAC" "$PW_NODE" "$ADAPTER" <<'PY'
import pathlib, re, sys
p, ch, mac, node, adapter = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3].upper(), sys.argv[4], sys.argv[5]
txt = p.read_text(encoding="utf-8")

def set_key(s: str, k: str, v: str) -> str:
    if re.search(rf'^{k}=', s, re.M):
        return re.sub(rf'^{k}=.*$', f'{k}="{v}"', s, flags=re.M)
    return s + f'\n{k}="{v}"\n'

# Remove this MAC from any other channel slot so one speaker is never duplicated
for other in ("FL", "FR", "RL", "RR", "FC"):
    if other == ch:
        continue
    m = re.search(rf'^SPEAKER_{other}_MAC="([^"]*)"', txt, re.M)
    if m and m.group(1).strip().upper() == mac:
        txt = set_key(txt, f"SPEAKER_{other}_MAC", "")
        txt = set_key(txt, f"SPEAKER_{other}_NODE", "")

txt = set_key(txt, f"SPEAKER_{ch}_MAC", mac)
txt = set_key(txt, f"SPEAKER_{ch}_NODE", node)
txt = set_key(txt, f"SPEAKER_{ch}_ADAPTER", adapter)
p.write_text(txt, encoding="utf-8")
PY
  log_ok "Assigned ${CH} = ${MAC} (${PW_NODE} on ${ADAPTER})"
fi

# Play an unmistakable identification chime directly on THIS speaker so user hears which box it is
"${REPO_DIR}/scripts/identify-speaker.sh" --mac "$MAC" >/dev/null 2>&1 || true
