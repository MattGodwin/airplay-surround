#!/usr/bin/env bash
# Play a loud, unmistakable identification chime ONLY to a single speaker (by channel OR by MAC).
#
# Usage:
#   ./scripts/identify-speaker.sh <FL|FR|RL|RR>
#   ./scripts/identify-speaker.sh --mac <AA:BB:CC:DD:EE:FF>

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

MAC=""
EXPLICIT_NODE=""
CH=""
BEEPS=2
FREQ=587

if [[ "${1:-}" == "--mac" ]]; then
  MAC="${2:?--mac requires a Bluetooth MAC address}"
  MAC="${MAC^^}"
  PW_NODE="$(mac_to_pw_node "$MAC")"
  LABEL="$MAC"
else
  CH="${1:?Usage: $0 <FL|FR|RL|RR|FC> | --mac <MAC>}"
  CH="${CH^^}"
  case "$CH" in
    FL) FREQ=440; BEEPS=1 ;;
    FR) FREQ=554; BEEPS=2 ;;
    RL) FREQ=659; BEEPS=3 ;;
    RR) FREQ=880; BEEPS=4 ;;
    FC) FREQ=165; BEEPS=2 ;;
    *) die "Channel must be FL, FR, RL, RR, or FC" ;;
  esac
  mac_var="SPEAKER_${CH}_MAC"
  node_var="SPEAKER_${CH}_NODE"
  MAC="${!mac_var:-}"
  EXPLICIT_NODE="${!node_var:-}"
  if [[ -z "$MAC" && -z "$EXPLICIT_NODE" ]]; then
    die "Speaker ${CH} is not configured"
  fi
  PW_NODE="$(mac_to_pw_node "$MAC" "$EXPLICIT_NODE")"
  LABEL="${CH} (${PW_NODE})"
fi

# Ensure Bluetooth sink exists in PipeWire
NODE_ID="$(pw-dump Node 2>/dev/null | python3 -c '
import json, sys
want = sys.argv[1]
for o in json.load(sys.stdin):
    if ((o.get("info") or {}).get("props") or {}).get("node.name") == want:
        print(o["id"]); sys.exit(0)
sys.exit(1)
' "$PW_NODE" 2>/dev/null || true)"

if [[ -z "$NODE_ID" ]]; then
  die "Speaker ${LABEL} is not connected in PipeWire"
fi

# Refuse to play chimes while system is turned off (standby)
if is_standby; then
  die "System is in standby — turn the system on first"
fi

# Respect Master Volume & Mute strictly — NEVER play louder than the current Master Volume
MASTER_PCT="${MASTER_VOLUME_PCT:-40}"
MASTER_IS_MUTED="${MASTER_MUTED:-0}"
if command -v wpctl >/dev/null 2>&1; then
  QUAD_ID="$(pw-dump Node 2>/dev/null | python3 -c '
import json, sys
for o in json.load(sys.stdin):
    if ((o.get("info") or {}).get("props") or {}).get("node.name") == "quad_sink":
        print(o["id"]); sys.exit(0)
sys.exit(1)
' 2>/dev/null || true)"
  if [[ -n "$QUAD_ID" ]]; then
    WP_OUT="$(wpctl get-volume "$QUAD_ID" 2>/dev/null || true)"
    if [[ "$WP_OUT" == *"[MUTED]"* ]]; then
      MASTER_IS_MUTED="1"
    fi
    if [[ "$WP_OUT" =~ Volume:\ ([0-9.]+) ]]; then
      MASTER_PCT="$(python3 -c "import sys; print(max(0.0, min(100.0, float(sys.argv[1]) * 100.0)))" "${BASH_REMATCH[1]}")"
    fi
  fi
fi

if [[ "$MASTER_IS_MUTED" == "1" ]] || python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) <= 0.5 else 1)" "$MASTER_PCT"; then
  log_info "Master volume is muted or 0% — skipping chime on ${LABEL}"
  exit 0
fi

# Keep speaker hardware volume at its normal matched level (never boost Boom 2 above 0.75)
HW_VOL="0.80"
if [[ "$CH" == "FC" ]] || [[ -n "${SPEAKER_FC_MAC:-}" && "${MAC^^}" == "${SPEAKER_FC_MAC^^}" ]]; then
  HW_VOL="0.75"
fi
if command -v wpctl >/dev/null 2>&1; then
  wpctl set-mute "$NODE_ID" 0 >/dev/null 2>&1 || true
  wpctl set-volume "$NODE_ID" "$HW_VOL" >/dev/null 2>&1 || true
fi

TONE_WAV="/tmp/airplay-surround-id-$$.wav"
trap 'rm -f "$TONE_WAV"' EXIT

python3 - "$TONE_WAV" "$FREQ" "$BEEPS" "$MASTER_PCT" <<'PY'
import array, math, sys, wave

path, base_freq, count, master_pct = sys.argv[1], float(sys.argv[2]), int(sys.argv[3]), float(sys.argv[4])
# Match PipeWire's exact cubic quad_sink volume curve so direct speaker chimes NEVER exceed Master Volume
master_gain = max(0.0, min(1.0, (master_pct / 100.0) ** 3))
sr = 48000
buf = array.array("h")
# Soft 220 Hz amp wake-up pre-tone (320 ms) so sleeping KALLSUP Class-D amps unmute cleanly before the first chime
wake_n = int(sr * 0.32)
for i in range(wake_n):
    env = min(1.0, i / (sr * 0.03)) * min(1.0, (wake_n - i) / (sr * 0.03))
    buf.append(int(round(3600 * master_gain * env * math.sin(2.0 * math.pi * 220.0 * i / sr))))
buf.extend([0] * int(sr * 0.04))
for b in range(count):
    f = base_freq * (1.25 if (b % 2 == 1 and count == 2) else 1.0)
    n = int(sr * 0.22)
    for i in range(n):
        env = min(1.0, i / (sr * 0.015)) * min(1.0, (n - i) / (sr * 0.04))
        # Fundamental + gentle 2nd harmonic scaled conservatively (-7.4 dBFS * cubic master) so pure tones never startle
        s = 0.72 * math.sin(2.0 * math.pi * f * i / sr) + 0.22 * math.sin(4.0 * math.pi * f * i / sr)
        buf.append(int(round(14000 * master_gain * env * s)))
    buf.extend([0] * int(sr * 0.12))
with wave.open(path, "wb") as wf:
    wf.setnchannels(1)
    wf.setsampwidth(2)
    wf.setframerate(sr)
    wf.writeframes(buf.tobytes())
PY

log_info "Playing identification chime (${BEEPS}x ${FREQ} Hz @ ${MASTER_PCT}% master) to ${LABEL}..."
pw-play --target="$PW_NODE" "$TONE_WAV"
