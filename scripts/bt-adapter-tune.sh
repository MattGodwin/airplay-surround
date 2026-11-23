#!/usr/bin/env bash
# Shared Bluetooth adapter & ACL link RF tuning for dual-adapter (hci0 + hci1) A2DP stability.
# Safe to call repeatedly (idempotent) on boot, wake, or after speaker reconnect / btusb reload.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

for hci in /sys/class/bluetooth/hci*; do
  [[ -e "$hci" ]] || continue
  hci_name="$(basename "$hci")"
  sudo -n hciconfig "$hci_name" up >/dev/null 2>&1 || true
  sudo -n hciconfig "$hci_name" lp NONE >/dev/null 2>&1 || true
  sudo -n hciconfig "$hci_name" lm CENTRAL,ACCEPT >/dev/null 2>&1 || true
  # Short 1.28 s page timeout (2048 slots * 0.625 ms; hciconfig expects decimal!) so offline speakers never stall streams
  sudo -n hciconfig "$hci_name" pageto 2048 >/dev/null 2>&1 || true
  sudo -n btmgmt -i "$hci_name" fast-conn off >/dev/null 2>&1 || true
  # Disable USB autosuspend on any USB Bluetooth adapter (e.g. ASUS BT400 / BCM20702A1 on hci1)
  usb_dev="$(readlink -f "${hci}/device/.." 2>/dev/null || true)"
  if [[ -n "$usb_dev" && -w "${usb_dev}/power/control" || -f "${usb_dev}/power/control" ]]; then
    printf 'on\n' | sudo -n tee "${usb_dev}/power/control" >/dev/null 2>&1 || true
    printf '%s\n' '-1' | sudo -n tee "${usb_dev}/power/autosuspend" >/dev/null 2>&1 || true
  fi
done

# Pin Pi 5 CPU governor to performance (eliminates CPU frequency-step scheduling jitter on USB/BT transfers)
for gov in /sys/devices/system/cpu/cpu*/cpufreq/scaling_governor; do
  [[ -f "$gov" ]] || continue
  printf 'performance\n' | sudo -n tee "$gov" >/dev/null 2>&1 || true
done

# Partition 2.4 GHz Bluetooth channels across co-located dual adapters with a 4 MHz guard band
# (hci0: ch 0-37, hci1: ch 41-78) so the two radios never blind each other during multi-speaker streaming.
if [[ -e /sys/class/bluetooth/hci0 && -e /sys/class/bluetooth/hci1 ]]; then
  sudo -n hcitool -i hci0 cmd 0x03 0x003f 0xff 0xff 0xff 0xff 0x3f 0x00 0x00 0x00 0x00 0x00 >/dev/null 2>&1 || true
  sudo -n hcitool -i hci1 cmd 0x03 0x003f 0x00 0x00 0x00 0x00 0x00 0xfe 0xff 0xff 0xff 0x7f >/dev/null 2>&1 || true
fi

# Per-connection ACL hardening on every active speaker handle:
#   1) 2-DH3 packet lock (0xfe1c, matches 48 kHz mono SBC MTU 1:1 without 5-slot interference vulnerability)
#   2) Disable SNIFF/HOLD/PARK/RSWITCH on active ACL handles (0x0000) so rear speakers never enter power-save gaps
#   3) 5.0 s Link Supervision Timeout (0x1f40 = 8000 slots) so brief 2.4 GHz fades ride through cleanly
for hci_name in hci0 hci1; do
  [[ -e "/sys/class/bluetooth/${hci_name}" ]] || continue
  for h in $(hcitool -i "$hci_name" con 2>/dev/null | awk '/handle/ {for(i=1;i<=NF;i++) if($i=="handle") print $(i+1)}'); do
    hx="$(printf '0x%02x' "$h")"
    sudo -n hcitool -i "$hci_name" cmd 0x01 0x000f "$hx" 0x00 0x1c 0xfe >/dev/null 2>&1 || true
    sudo -n hcitool -i "$hci_name" cmd 0x02 0x000d "$hx" 0x00 0x00 0x00 >/dev/null 2>&1 || true
    sudo -n hcitool -i "$hci_name" cmd 0x03 0x0037 "$hx" 0x00 0x40 0x1f >/dev/null 2>&1 || true
  done
done
