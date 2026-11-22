#!/usr/bin/env bash
# Stage 1: 2-minute 4-speaker Bluetooth stress test.
# Plays continuous pink noise to all 4 speakers simultaneously while capturing PipeWire xruns
# and BlueZ/PipeWire error logs.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

DURATION="${1:-120}"
GAIN_DB="${2:--22}"
START_TS="$(date '+%Y-%m-%d %H:%M:%S')"
TMP_WAV="/tmp/airplay-surround-stress.wav"

log_section "Bluetooth 4-Speaker Stress Test (${DURATION}s, gain ${GAIN_DB} dB)"
for ch in FL FR RL RR; do
  mac_var="SPEAKER_${ch}_MAC"
  mac="${!mac_var:-}"
  if [[ -z "$mac" ]]; then
    log_warn "Speaker ${ch} is not configured in config/speakers.local"
  elif bluetoothctl info "$mac" 2>/dev/null | grep -q 'Connected: yes'; then
    log_ok "Speaker ${ch} (${mac}) connected"
  else
    log_warn "Speaker ${ch} (${mac}) is NOT connected"
  fi
done

if ! command -v sox >/dev/null 2>&1; then
  die "sox is required to generate the stress-test signal."
fi

sox -n -r 48000 -c 4 "$TMP_WAV" synth "$DURATION" pinknoise fade 0.5 "$DURATION" 0.5 gain "$GAIN_DB"
trap 'rm -f "$TMP_WAV"' EXIT

log_info "Playing 4-channel pink noise to quad_eq_in / quad_sink for ${DURATION}s..."
if command -v pw-play >/dev/null 2>&1; then
  if pw-dump Node 2>/dev/null | grep -q '"quad_eq_in"'; then
    pw-play --target=quad_eq_in "$TMP_WAV" &
  elif pw-dump Node 2>/dev/null | grep -q '"quad_sink"'; then
    pw-play --target=quad_sink "$TMP_WAV" &
  else
    pw-play "$TMP_WAV" &
  fi
else
  aplay -D pipewire "$TMP_WAV" &
fi
PLAY_PID=$!

# Sample pw-top xruns periodically while playing
XRUN_LOG="/tmp/airplay-surround-xruns.log"
: > "$XRUN_LOG"
elapsed=0
while kill -0 "$PLAY_PID" 2>/dev/null; do
  if command -v pw-top >/dev/null 2>&1; then
    pw-top -b -n 1 2>/dev/null | grep -E 'bluez_output|quad_sink|ERR' >> "$XRUN_LOG" || true
  fi
  sleep 10
  elapsed=$((elapsed + 10))
  log_info "Progress: ${elapsed}/${DURATION}s"
done
wait "$PLAY_PID" || true

log_section "Stress Test Summary"
log_info "PipeWire / BlueZ errors since ${START_TS}:"
journalctl --user -u pipewire -u wireplumber --since "$START_TS" -p warning --no-pager 2>/dev/null | tail -n 30 || true
sudo journalctl -u bluetooth --since "$START_TS" -p warning --no-pager 2>/dev/null | tail -n 30 || true

log_info "Latest pw-top bluez snapshot:"
tail -n 15 "$XRUN_LOG" || true
rm -f "$XRUN_LOG"
log_ok "Stress test complete."
