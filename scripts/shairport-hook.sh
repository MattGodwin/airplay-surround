#!/usr/bin/env bash
# Record AirPlay active/idle state for the web UI and status.sh.
# Invoked by shairport-sync sessioncontrol hooks.

set -euo pipefail
STATE="${1:-idle}"
STATE_DIR="/run/user/$(id -u)/airplay-surround"
mkdir -p "$STATE_DIR"
printf '%s %s\n' "$STATE" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "${STATE_DIR}/airplay.state"
