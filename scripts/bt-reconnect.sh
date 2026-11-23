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
HCI1_FAILED=0
HCI1_ANY_CONNECTED=0
for ch in FL FR RL RR FC; do
  mac_var="SPEAKER_${ch}_MAC"
  adp_var="SPEAKER_${ch}_ADAPTER"
  mac="${!mac_var:-}"
  adapter="${!adp_var:-hci0}"
  [[ -n "$mac" ]] || continue

  info="$(bt_device_info "$mac" "$adapter" 2>/dev/null || true)"
  if printf '%s\n' "$info" | grep -q 'Connected: yes'; then
    [[ "$adapter" == "hci1" ]] && HCI1_ANY_CONNECTED=1
    continue
  fi
  if ! printf '%s\n' "$info" | grep -q 'Trusted: yes'; then
    continue
  fi

  # Quiet reconnect attempt with bounded timeout on the speaker's assigned adapter
  if bt_device_connect "$mac" "$adapter"; then
    log_info "Reconnected speaker ${ch} (${mac} on ${adapter})"
    RECONNECTED=$((RECONNECTED + 1))
    [[ "$adapter" == "hci1" ]] && HCI1_ANY_CONNECTED=1
    # Brief pause between speakers to avoid Bluetooth paging collisions
    sleep 1
  else
    [[ "$adapter" == "hci1" ]] && HCI1_FAILED=$((HCI1_FAILED + 1))
  fi
done

# Self-heal wedged USB Bluetooth adapter (e.g. Broadcom BCM20702A1 USB Bulk OUT hang after link tx timeout)
if [[ -e /sys/class/bluetooth/hci1 && $HCI1_FAILED -ge 2 && $HCI1_ANY_CONNECTED -eq 0 ]]; then
  RESET_STAMP="${STATE_RUNTIME_DIR}/hci1_reset.ts"
  NOW_TS="$(date +%s)"
  LAST_TS="$(cat "$RESET_STAMP" 2>/dev/null || echo 0)"
  if (( NOW_TS - LAST_TS >= 120 )); then
    # Only reload btusb if dmesg recently logged an hci1 link tx timeout or stalled connection
    if dmesg 2>/dev/null | tail -n 80 | grep -qE 'hci1:.*(link tx timeout|killing stalled connection|tx timeout)'; then
      mkdir -p "${STATE_RUNTIME_DIR}" 2>/dev/null || true
      printf '%s\n' "$NOW_TS" > "$RESET_STAMP" 2>/dev/null || true
      log_warn "Detected wedged USB Bluetooth adapter (hci1); reloading btusb to recover..."
      if sudo -n modprobe -r btusb >/dev/null 2>&1; then
        sleep 1
        sudo -n modprobe btusb >/dev/null 2>&1 || true
        sleep 3
        sudo -n rfkill unblock bluetooth >/dev/null 2>&1 || true
        sudo -n hciconfig hci1 up >/dev/null 2>&1 || true
        sudo -n hciconfig hci1 lp NONE >/dev/null 2>&1 || true
        sudo -n hciconfig hci1 lm CENTRAL,ACCEPT >/dev/null 2>&1 || true
        sudo -n btmgmt -i hci1 fast-conn off >/dev/null 2>&1 || true
        sudo -n hcitool -i hci1 cmd 0x03 0x003f 0x00 0x00 0x00 0x00 0x00 0xfe 0xff 0xff 0xff 0x7f >/dev/null 2>&1 || true
        sleep 1
        for ch in RL RR FC; do
          mac_var="SPEAKER_${ch}_MAC"
          adp_var="SPEAKER_${ch}_ADAPTER"
          mac="${!mac_var:-}"
          adapter="${!adp_var:-hci0}"
          [[ -n "$mac" && "$adapter" == "hci1" ]] || continue
          if bt_device_connect "$mac" "hci1"; then
            log_info "Reconnected ${ch} (${mac}) on hci1 after USB BT recovery"
            RECONNECTED=$((RECONNECTED + 1))
            sleep 1
          fi
        done
      fi
    fi
  fi
fi

# Check if Boom 2 (FC) connection state changed so auto-EQ switches seamlessly (no BT drops!)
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

if [[ $RECONNECTED -gt 0 ]]; then
  # Maintain non-overlapping AFH channels across dual adapters + 3-slot 2-DH3 packets (0xfe1c, matches 353B SBC MTU 1:1)
  if [[ -e /sys/class/bluetooth/hci0 && -e /sys/class/bluetooth/hci1 ]]; then
    sudo -n hcitool -i hci0 cmd 0x03 0x003f 0xff 0xff 0xff 0xff 0x3f 0x00 0x00 0x00 0x00 0x00 >/dev/null 2>&1 || true
    sudo -n hcitool -i hci1 cmd 0x03 0x003f 0x00 0x00 0x00 0x00 0x00 0xfe 0xff 0xff 0xff 0x7f >/dev/null 2>&1 || true
  fi
  for hci_name in hci0 hci1; do
    [[ -e "/sys/class/bluetooth/${hci_name}" ]] || continue
    for h in $(hcitool -i "$hci_name" con 2>/dev/null | awk '/handle/ {for(i=1;i<=NF;i++) if($i=="handle") print $(i+1)}'); do
      hx="$(printf '0x%02x' "$h")"
      sudo -n hcitool -i "$hci_name" cmd 0x01 0x000f "$hx" 0x00 0x1c 0xfe >/dev/null 2>&1 || true
    done
  done
fi

if [[ $EQ_CHANGED -eq 1 ]]; then
  "${REPO_DIR}/scripts/apply-audio.sh" --render-pipewire --restart-pipewire >/dev/null 2>&1 || true
elif [[ $RECONNECTED -gt 0 ]]; then
  sleep 2
  systemctl --user restart filter-chain.service >/dev/null 2>&1 || true
  sleep 1
  "${REPO_DIR}/scripts/apply-audio.sh" --apply-live >/dev/null 2>&1 || true
fi
