#!/usr/bin/env bash
# Non-interactive single-speaker pairing & channel identification helper (Stage 1).
#
# Usage:
#   ./scripts/pair-speaker.sh FL [scan_seconds] [adapter_hci]
#   ./scripts/pair-speaker.sh --mac AA:BB:CC:DD:EE:FF FL [adapter_hci]
#
# Scans for a KALLSUP speaker in pairing mode (LED breathing white), pairs/trusts/connects it,
# plays a 3-second identification tone ONLY to that speaker, and saves its MAC + PipeWire node
# into config/speakers.local.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

MAC=""
if [[ "${1:-}" == "--mac" ]]; then
  MAC="${2:?--mac requires a Bluetooth MAC address}"
  shift 2
fi

CH="${1:?Usage: $0 [--mac AA:BB:CC:DD:EE:FF] <FL|FR|RL|RR> [scan_seconds] [adapter]}"
CH="${CH^^}"
case "$CH" in
  FL|FR|RL|RR) ;;
  *) die "Channel must be one of FL, FR, RL, RR (got: ${CH})" ;;
esac

SCAN_SECS="${2:-15}"
ADAPTER="${3:-hci0}"

if [[ -z "$MAC" ]]; then
  log_info "Scanning for KALLSUP speakers for ${SCAN_SECS}s..."
  bluetoothctl --timeout "$SCAN_SECS" scan on >/dev/null 2>&1 || true

  # Collect candidate KALLSUP devices not already assigned in speakers.local
  EXISTING_MACS="${SPEAKER_FL_MAC:-} ${SPEAKER_FR_MAC:-} ${SPEAKER_RL_MAC:-} ${SPEAKER_RR_MAC:-}"
  CANDIDATES=()
  while IFS= read -r line; do
    dev_mac="$(awk '{print $2}' <<<"$line")"
    if [[ " ${EXISTING_MACS^^} " == *" ${dev_mac^^} "* ]]; then
      continue
    fi
    CANDIDATES+=("$line")
  done < <(bluetoothctl devices | grep -iE 'KALLSUP|IKEA' || true)

  if [[ ${#CANDIDATES[@]} -eq 0 ]]; then
    log_warn "No unassigned KALLSUP devices found. All visible Bluetooth devices:"
    bluetoothctl devices
    die "Put the ${CH} speaker into pairing mode (hold System ~3s until red blink then breathing white) and retry, or pass --mac <MAC>."
  fi

  log_info "Found unassigned KALLSUP candidate(s):"
  printf '  %s\n' "${CANDIDATES[@]}"
  MAC="$(awk '{print $2}' <<<"${CANDIDATES[0]}")"
fi

log_info "Pairing, trusting, and connecting ${CH} -> ${MAC}..."
bluetoothctl pair "$MAC" || true
bluetoothctl trust "$MAC"
bluetoothctl connect "$MAC"
sleep 2

PW_NODE="$(mac_to_pw_node "$MAC")"
log_info "Detected PipeWire node for ${CH}: ${PW_NODE}"

# Save MAC, node, and adapter into config/speakers.local
python3 - "${CONFIG_DIR}/speakers.local" "$CH" "$MAC" "$PW_NODE" "$ADAPTER" <<'PY'
import pathlib, re, sys
p, ch, mac, node, adapter = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
txt = p.read_text(encoding="utf-8")
for k, v in [(f"SPEAKER_{ch}_MAC", mac), (f"SPEAKER_{ch}_NODE", node), (f"SPEAKER_{ch}_ADAPTER", adapter)]:
    if re.search(rf'^{k}=', txt, re.M):
        txt = re.sub(rf'^{k}=.*$', f'{k}="{v}"', txt, flags=re.M)
    else:
        txt += f'\n{k}="{v}"\n'
p.write_text(txt, encoding="utf-8")
PY

log_ok "Saved ${CH} = ${MAC} (${PW_NODE}) in config/speakers.local"

# Play a clean 3-second identification chime directly to THIS speaker only
TONE_WAV="/tmp/airplay-surround-id-${CH}.wav"
FREQ=440
case "$CH" in
  FL) FREQ=440 ;;
  FR) FREQ=554 ;;
  RL) FREQ=659 ;;
  RR) FREQ=880 ;;
esac

if command -v sox >/dev/null 2>&1; then
  sox -n -r 48000 -c 1 "$TONE_WAV" synth 0.6 sine "$FREQ" pad 0.2 synth 0.6 sine "$FREQ" pad 0.2 synth 0.6 sine "$FREQ" gain -6
  if command -v pw-play >/dev/null 2>&1; then
    log_info "Playing identification beeps (${FREQ} Hz) ONLY to ${CH} (${PW_NODE})..."
    pw-play --target="$PW_NODE" "$TONE_WAV" || true
  fi
  rm -f "$TONE_WAV"
fi
