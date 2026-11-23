#!/usr/bin/env bash
# Record AirPlay active/idle state for the web UI, silence auto-disconnect, and status.sh.
# Invoked by shairport-sync sessioncontrol hooks.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE="${1:-idle}"
STATE_DIR="/run/user/$(id -u)/airplay-surround"
mkdir -p "$STATE_DIR"
printf '%s %s\n' "$STATE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${STATE_DIR}/airplay.state"

if [[ "$STATE" == "active" ]]; then
  printf '%s\n' "$(date +%s)" > "${STATE_DIR}/last_audio.ts" 2>/dev/null || true
  # If speakers auto-disconnected after silence, automatically wake & reconnect them when AirPlay starts!
  if [[ -f "${STATE_DIR}/idle_sleep.flag" ]]; then
    rm -f "${STATE_DIR}/idle_sleep.flag" 2>/dev/null || true
    nohup "${REPO_DIR}/scripts/power.sh" on >/dev/null 2>&1 &
  fi
fi
