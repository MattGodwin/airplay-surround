#!/usr/bin/env bash
# Stage 4 (no-mic fallback): Play a synchronized click track across selected speakers so you can
# check alignment by ear (e.g. FL+FR together, FL+RL together, or all 4 together).
#
# Usage:
#   ./scripts/calibrate-clicks.sh [all|front|rear|fl-rl|fr-rr] [seconds]

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

PAIR="${1:-all}"
SECONDS_TOTAL="${2:-15}"

if ! command -v sox >/dev/null 2>&1; then
  die "sox is required to generate click tracks."
fi

TMP_MONO="/tmp/airplay-surround-click-mono.wav"
TMP_QUAD="/tmp/airplay-surround-click-quad.wav"
trap 'rm -f "$TMP_MONO" "$TMP_QUAD"' EXIT

# Generate a sharp 15 ms click every 500 ms (2 clicks/sec)
python3 - "$TMP_MONO" "$SECONDS_TOTAL" <<'PY'
import array, math, sys, wave

out_path, secs = sys.argv[1], int(sys.argv[2])
sr = 48000
interval = sr // 2
click_len = int(sr * 0.015)
total = sr * secs
buf = array.array("h", [0] * total)
for start in range(0, total - click_len, interval):
    for i in range(click_len):
        env = math.exp(-i / (sr * 0.003))
        val = int(26000 * env * math.sin(2.0 * math.pi * 1800.0 * i / sr))
        buf[start + i] = val
with wave.open(out_path, "wb") as wf:
    wf.setnchannels(1)
    wf.setsampwidth(2)
    wf.setframerate(sr)
    wf.writeframes(buf.tobytes())
PY

case "$PAIR" in
  all)   REMIX="1 1 1 1" ;;
  front) REMIX="1 1 0 0" ;;
  rear)  REMIX="0 0 1 1" ;;
  fl-rl) REMIX="1 0 1 0" ;;
  fr-rr) REMIX="0 1 0 1" ;;
  *) die "Unknown mode '${PAIR}'. Choose: all, front, rear, fl-rl, fr-rr" ;;
esac

# shellcheck disable=SC2086
sox "$TMP_MONO" "$TMP_QUAD" remix $REMIX
log_info "Playing synchronized click track (${PAIR}) to quad_sink for ${SECONDS_TOTAL}s..."
pw-play --target=quad_sink "$TMP_QUAD"
