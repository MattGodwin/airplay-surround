#!/usr/bin/env bash
# Comprehensive automated self-test for airplay-surround.
# Checks power/throttling, system & user services, Bluetooth speakers, PipeWire quad_sink &
# non-fallback loopbacks, Shairport Sync AirPlay 2 advertisement, and the phone settings web UI.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=install.d/00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

load_configs

PASS=0
FAIL=0
WARN=0

pass() { printf '[PASS] %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf '[FAIL] %s\n' "$*"; FAIL=$((FAIL + 1)); }
warn() { printf '[WARN] %s\n' "$*"; WARN=$((WARN + 1)); }

log_section "airplay-surround Self-Test"

# 1. Power & throttling
if command -v vcgencmd >/dev/null 2>&1; then
  THROT="$(vcgencmd get_throttled 2>/dev/null || echo 'unknown')"
  if [[ "$THROT" == "throttled=0x0" ]]; then
    pass "Power / throttling state healthy (${THROT})"
  else
    fail "Non-zero throttling detected (${THROT}) — check power supply"
  fi
else
  warn "vcgencmd not available (skipping Pi power check)"
fi

# 2. Linger enabled
if loginctl show-user "$USER" -p Linger 2>/dev/null | grep -q 'Linger=yes'; then
  pass "systemd user linger enabled for ${USER}"
else
  fail "systemd user linger NOT enabled for ${USER}"
fi

# 3. Network & 2.4 GHz radio hygiene
if is_on_ethernet; then
  pass "Active network route is Ethernet"
  if command -v rfkill >/dev/null 2>&1; then
    if rfkill list wifi 2>/dev/null | grep -q 'Soft blocked: yes\|Hard blocked: yes' || [[ -z "$(rfkill list wifi 2>/dev/null)" ]]; then
      pass "Wi-Fi radio disabled (no 2.4 GHz BT contention)"
    else
      warn "Wi-Fi radio is still enabled (recommend disabling once on Ethernet)"
    fi
  fi
else
  WIFI_FREQ="$(iw dev wlan0 link 2>/dev/null | awk '/freq:/ {print int($2); exit}' || true)"
  if [[ -n "$WIFI_FREQ" && "$WIFI_FREQ" -ge 5000 ]]; then
    pass "Wi-Fi connected on 5 GHz (${WIFI_FREQ} MHz — avoids 2.4 GHz BT band)"
  else
    warn "Active network is 2.4 GHz Wi-Fi (${WIFI_FREQ:-unknown} MHz) — switch to 5 GHz Wi-Fi or Ethernet if BT dropouts occur"
  fi
fi

# 4. System services
for svc in bluetooth.service avahi-daemon.service nqptp.service; do
  if systemctl is-active --quiet "$svc" 2>/dev/null; then
    pass "System service active: ${svc}"
  else
    fail "System service NOT active: ${svc}"
  fi
done

if systemctl is-active --quiet shairport-sync.service 2>/dev/null; then
  fail "System-wide shairport-sync.service is active (conflicts with user service!)"
else
  pass "No duplicate system-wide shairport-sync.service running"
fi

# 5. User services
for usvc in pipewire.service pipewire-pulse.service wireplumber.service filter-chain.service airplay-surround-bt-reconnect.timer airplay-surround-shairport.service airplay-surround-web.service; do
  if systemctl --user is-active --quiet "$usvc" 2>/dev/null; then
    pass "User service active: ${usvc}"
  else
    fail "User service NOT active: ${usvc}"
  fi
done

# 5b. Multi-endpoint SBC SPA plugin loaded in WirePlumber (required for >1 SBC-only speaker)
WP_PID="$(pidof wireplumber 2>/dev/null | awk '{print $1}' || true)"
if [[ -n "$WP_PID" ]] && grep -q '/usr/local/lib/airplay-surround-spa/bluez5/libspa-codec-bluez5-sbc.so' "/proc/${WP_PID}/maps" 2>/dev/null; then
  pass "Multi-SBC PipeWire plugin loaded (6 concurrent SBC endpoints)"
else
  fail "Multi-SBC PipeWire plugin NOT loaded in WirePlumber (only 1 SBC speaker will connect)"
fi

# 6. Firewall
if command -v ufw >/dev/null 2>&1; then
  if sudo -n ufw status 2>/dev/null | grep -q 'Status: active'; then
    pass "UFW firewall is active"
  else
    warn "UFW firewall status inactive or requires sudo"
  fi
fi

# 7. PipeWire quad_sink & loopbacks
if command -v pw-dump >/dev/null 2>&1; then
  PW_JSON="$(pw-dump 2>/dev/null || echo '[]')"
  if printf '%s' "$PW_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if any(((o.get("info") or {}).get("props") or {}).get("node.name")=="quad_sink" for o in d) else 1)'; then
    pass "PipeWire virtual sink quad_sink is present"
  else
    fail "PipeWire virtual sink quad_sink is missing"
  fi

  for ch in FL FR RL RR FC; do
    ch_lc="${ch,,}"
    mac_var="SPEAKER_${ch}_MAC"
    mac="${!mac_var:-}"
    if [[ -z "$mac" ]]; then
      if [[ "$ch" != "FC" ]]; then
        warn "Speaker ${ch} not yet configured in config/speakers.local"
      fi
      continue
    fi

    # Check Bluetooth connection on the speaker's assigned adapter (hci0 or hci1)
    adp_var="SPEAKER_${ch}_ADAPTER"
    adapter="${!adp_var:-hci0}"
    if bt_device_info "$mac" "$adapter" 2>/dev/null | grep -q 'Connected: yes'; then
      pass "Speaker ${ch} (${mac} on ${adapter}) Bluetooth connected"
    else
      fail "Speaker ${ch} (${mac} on ${adapter}) Bluetooth disconnected"
    fi

    # Check loopback node exists and is linked to speaker's bluez_output node
    if printf '%s' "$PW_JSON" | python3 -c '
import json, sys
ch_lc, mac = sys.argv[1], sys.argv[2].upper().replace(":", "_")
objs = json.load(sys.stdin)
lb_ids = set()
bt_ids = set()
for o in objs:
    props = (o.get("info") or {}).get("props") or {}
    name = props.get("node.name", "")
    if name == f"quad_loopback_{ch_lc}.out":
        lb_ids.add(o["id"])
    if name.startswith(f"bluez_output.{mac}"):
        bt_ids.add(o["id"])
if not lb_ids:
    sys.exit(2)
if not bt_ids:
    sys.exit(3)
linked = any(
    o.get("type") == "PipeWire:Interface:Link"
    and (o.get("info") or {}).get("output-node-id") in lb_ids
    and (o.get("info") or {}).get("input-node-id") in bt_ids
    for o in objs
)
sys.exit(0 if linked else 4)
' "$ch_lc" "$mac"; then
      pass "Loopback quad_loopback_${ch_lc}.out linked to speaker ${ch}"
    else
      rc=$?
      case "$rc" in
        2) fail "Loopback node quad_loopback_${ch_lc}.out missing" ;;
        3) fail "PipeWire bluez_output node missing for ${ch} (${mac})" ;;
        *) fail "Loopback quad_loopback_${ch_lc}.out NOT linked to ${ch} (${mac})" ;;
      esac
    fi
  done
else
  fail "pw-dump not available"
fi

# 8. Shairport Sync AirPlay 2 capability & mDNS advertisement
if command -v shairport-sync >/dev/null 2>&1; then
  if shairport-sync -V 2>&1 | grep -q 'AirPlay2'; then
    pass "shairport-sync supports AirPlay 2"
  else
    fail "shairport-sync binary lacks AirPlay2 support"
  fi
else
  fail "shairport-sync not installed"
fi

if command -v avahi-browse >/dev/null 2>&1; then
  AVAHI_OUT="$(avahi-browse -rt _raop._tcp 2>/dev/null || true)"
  if printf '%s\n' "$AVAHI_OUT" | grep -qi "${AIRPLAY_NAME:-Surround Speakers}"; then
    pass "AirPlay service \"${AIRPLAY_NAME:-Surround Speakers}\" advertised via mDNS"
  else
    fail "AirPlay service \"${AIRPLAY_NAME:-Surround Speakers}\" NOT seen in avahi-browse -rt _raop._tcp"
  fi
fi

# 9. Settings web UI
WEB_PORT="${WEB_PORT:-8080}"
if curl -fsS --max-time 3 "http://127.0.0.1:${WEB_PORT}/api/health" 2>/dev/null | grep -q '"ok"'; then
  pass "Settings web UI responding on http://127.0.0.1:${WEB_PORT}"
else
  fail "Settings web UI NOT responding on port ${WEB_PORT}"
fi

# 10. Automatic upgrades disabled
if systemctl is-active --quiet apt-daily-upgrade.timer 2>/dev/null; then
  warn "apt-daily-upgrade.timer is still active (Stage 6 disables unattended upgrades)"
else
  pass "Automatic APT upgrades disabled"
fi

printf '\nSummary: %d passed, %d failed, %d warnings\n' "$PASS" "$FAIL" "$WARN"
[[ $FAIL -eq 0 ]]
