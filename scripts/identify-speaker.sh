#!/usr/bin/env bash
# Play a short identification chime ONLY to a single configured speaker (FL, FR, RL, or RR).
# Used by both CLI checks and the phone PWA settings page.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

CH="${1:?Usage: $0 <FL|FR|RL|RR>}"
CH="${CH^^}"
case "$CH" in
  FL) FREQ=440 ;;
  FR) FREQ=554 ;;
  RL) FREQ=659 ;;
  RR) FREQ=880 ;;
  *) die "Channel must be FL, FR, RL, or RR" ;;
esac

mac_var="SPEAKER_${CH}_MAC"
node_var="SPEAKER_${CH}_NODE"
MAC="${!mac_var:-}"
EXPLICIT_NODE="${!node_var:-}"

if [[ -z "$MAC" && -z "$EXPLICIT_NODE" ]]; then
  die "Speaker ${CH} is not configured in config/speakers.local"
fi

PW_NODE="$(mac_to_pw_node "$MAC" "$EXPLICIT_NODE")"
TONE_WAV="/tmp/airplay-surround-identify-${CH}.wav"
trap 'rm -f "$TONE_WAV"' EXIT

if command -v sox >/dev/null 2>&1; then
  sox -n -r 48000 -c 1 "$TONE_WAV" synth 0.45 sine "$FREQ" pad 0.15 synth 0.45 sine "$FREQ" gain -6
else
  python3 - "$TONE_WAV" "$FREQ" <<'PY'
import array, math, sys, wave
path, freq = sys.argv[1], float(sys.argv[2])
sr = 48000
buf = array.array("h")
for beep in range(2):
    for i in range(int(sr * 0.45)):
        buf.append(int(16000 * math.sin(2.0 * math.pi * freq * i / sr)))
    if beep == 0:
        buf.extend([0] * int(sr * 0.15))
with wave.open(path, "wb") as wf:
    wf.setnchannels(1)
    wf.setsampwidth(2)
    wf.setframerate(sr)
    wf.writeframes(buf.tobytes())
PY
fi

log_info "Playing identification chime (${FREQ} Hz) to ${CH} (${PW_NODE})..."
pw-play --target="$PW_NODE" "$TONE_WAV"
