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

# Ensure speaker isn't muted / too quiet for the identification chime
if command -v wpctl >/dev/null 2>&1; then
  wpctl set-mute "$NODE_ID" 0 >/dev/null 2>&1 || true
  wpctl set-volume "$NODE_ID" 0.80 >/dev/null 2>&1 || true
fi

TONE_WAV="/tmp/airplay-surround-id-$$.wav"
trap 'rm -f "$TONE_WAV"' EXIT

python3 - "$TONE_WAV" "$FREQ" "$BEEPS" <<'PY'
import array, math, sys, wave

path, base_freq, count = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
sr = 48000
buf = array.array("h")
# Soft 220 Hz amp wake-up pre-tone (320 ms) so sleeping KALLSUP Class-D amps unmute cleanly before the first chime
wake_n = int(sr * 0.32)
for i in range(wake_n):
    env = min(1.0, i / (sr * 0.03)) * min(1.0, (wake_n - i) / (sr * 0.03))
    buf.append(int(2600 * env * math.sin(2.0 * math.pi * 220.0 * i / sr)))
buf.extend([0] * int(sr * 0.04))
for b in range(count):
    f = base_freq * (1.25 if (b % 2 == 1 and count == 2) else 1.0)
    n = int(sr * 0.22)
    for i in range(n):
        env = min(1.0, i / (sr * 0.015)) * min(1.0, (n - i) / (sr * 0.04))
        # Fundamental + gentle 2nd harmonic so small 1.8" KALLSUP cubes project clearly
        s = 0.72 * math.sin(2.0 * math.pi * f * i / sr) + 0.22 * math.sin(4.0 * math.pi * f * i / sr)
        buf.append(int(24000 * env * s))
    buf.extend([0] * int(sr * 0.12))
with wave.open(path, "wb") as wf:
    wf.setnchannels(1)
    wf.setsampwidth(2)
    wf.setframerate(sr)
    wf.writeframes(buf.tobytes())
PY

log_info "Playing identification chime (${BEEPS}x ${FREQ} Hz) to ${LABEL}..."
pw-play --target="$PW_NODE" "$TONE_WAV"
