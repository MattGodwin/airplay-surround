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
    FL|FR|RL|RR) ;;
    *) die "Channel must be FL, FR, RL, or RR (got: ${CH})" ;;
  esac
fi

if [[ -z "$MAC" ]]; then
  log_info "Scanning for KALLSUP speakers for ${SCAN_SECS}s..."
  bluetoothctl --timeout "$SCAN_SECS" scan on >/dev/null 2>&1 || true

  EXISTING_MACS="${SPEAKER_FL_MAC:-} ${SPEAKER_FR_MAC:-} ${SPEAKER_RL_MAC:-} ${SPEAKER_RR_MAC:-}"
  CANDIDATES=()
  while IFS= read -r line; do
    dev_mac="$(awk '{print $2}' <<<"$line")"
    [[ " ${EXISTING_MACS^^} " == *" ${dev_mac^^} "* ]] && continue
    CANDIDATES+=("$line")
  done < <(bluetoothctl devices | grep -iE 'KALLSUP|IKEA' || true)

  if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
    die "No unassigned KALLSUP found. Hold System ~3 s until LED blinks red then breathes white, and retry."
  fi
  MAC="$(awk '{print $2}' <<<"${CANDIDATES[0]}")"
fi

MAC="${MAC^^}"
INFO="$(bluetoothctl info "$MAC" 2>/dev/null || true)"

# Ensure speaker is paired AND bonded (interactive piped session guarantees the NoInputNoOutput
# pairing agent stays registered through the full handshake instead of exiting early).
if ! printf '%s\n' "$INFO" | grep -q 'Paired: yes' || ! printf '%s\n' "$INFO" | grep -q 'Bonded: yes'; then
  log_info "Pairing & bonding ${MAC}..."
  # Pipe into bluetoothctl so agent stays registered while pair/trust run
  (
    printf 'agent NoInputNoOutput\n'
    printf 'default-agent\n'
    sleep 1
    printf 'pair %s\n' "$MAC"
    sleep 7
    printf 'trust %s\n' "$MAC"
    sleep 1
    printf 'quit\n'
  ) | timeout 18 bluetoothctl >/dev/null 2>&1 || true

  INFO="$(bluetoothctl info "$MAC" 2>/dev/null || true)"
  if ! printf '%s\n' "$INFO" | grep -q 'Paired: yes'; then
    die "Could not pair ${MAC}. Hold System until LED breathes white (if double-blinking white, hold Sound 2 s first to exit multi-speaker mode) and try again."
  fi
fi

bluetoothctl trust "$MAC" >/dev/null 2>&1 || true

# Connect if not already connected (retry once after brief pause if BlueZ is finishing service discovery)
if ! printf '%s\n' "$INFO" | grep -q 'Connected: yes'; then
  log_info "Connecting ${MAC}..."
  if ! timeout 15 bluetoothctl connect "$MAC" >/dev/null 2>&1; then
    sleep 2
    if ! timeout 15 bluetoothctl connect "$MAC" >/dev/null 2>&1; then
      die "Paired ${MAC} but could not connect. Make sure the speaker is powered on (not asleep) and try again."
    fi
  fi
  sleep 2
fi

PW_NODE="$(mac_to_pw_node "$MAC")"
log_info "Connected ${MAC} -> PipeWire node ${PW_NODE}"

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
for other in ("FL", "FR", "RL", "RR"):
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
  log_ok "Assigned ${CH} = ${MAC} (${PW_NODE})"
fi

# Play an unmistakable identification chime directly on THIS speaker so user hears which box it is
"${REPO_DIR}/scripts/identify-speaker.sh" --mac "$MAC" >/dev/null 2>&1 || true
