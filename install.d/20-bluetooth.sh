#!/usr/bin/env bash
# Stage 1: Disable Wi-Fi (only after verifying Ethernet), tune BlueZ, configure WirePlumber
# (0.4 Lua or 0.5+ .conf) for A2DP source-only plain SBC (no SBC-XQ, no HFP/HSP),
# and install the quiet user reconnect timer.

set -euo pipefail
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=00-common.sh
source "${REPO_DIR}/install.d/00-common.sh"

ensure_not_root
load_configs

log_section "Verifying Ethernet Before Disabling Wi-Fi"
if is_on_ethernet; then
  log_ok "Active route is over Ethernet; disabling Wi-Fi to eliminate 2.4 GHz BT radio contention."
  if command -v rfkill >/dev/null 2>&1; then
    sudo rfkill block wifi || true
  fi
  if command -v nmcli >/dev/null 2>&1; then
    sudo nmcli radio wifi off || true
  fi

  # Persist Wi-Fi off across reboots via config.txt dtoverlay=disable-wifi
  BOOT_CFG=""
  if [[ -f /boot/firmware/config.txt ]]; then
    BOOT_CFG="/boot/firmware/config.txt"
  elif [[ -f /boot/config.txt ]]; then
    BOOT_CFG="/boot/config.txt"
  fi
  if [[ -n "$BOOT_CFG" ]]; then
    backup_file "$BOOT_CFG" 1
    if ! sudo grep -qE '^\s*dtoverlay=disable-wifi\b' "$BOOT_CFG"; then
      printf '\n# Added by airplay-surround: eliminate 2.4 GHz radio sharing with Bluetooth\ndtoverlay=disable-wifi\n' | sudo tee -a "$BOOT_CFG" >/dev/null
      log_info "Added dtoverlay=disable-wifi to ${BOOT_CFG} (takes full effect after reboot)"
    fi
  fi
else
  log_warn "Active route is NOT Ethernet! Skipping Wi-Fi disable for network safety."
fi

log_section "Configuring BlueZ (/etc/bluetooth/main.conf)"
BT_MAIN="/etc/bluetooth/main.conf"
if sudo test -f "$BT_MAIN"; then
  backup_file "$BT_MAIN" 1
fi

# Apply targeted idempotent settings in /etc/bluetooth/main.conf
sudo python3 - "$BT_MAIN" <<'PY'
import pathlib, re, sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8") if path.exists() else "[General]\n"

def set_kv(content: str, section: str, key: str, value: str) -> str:
    sec_re = re.compile(rf'(^\[{re.escape(section)}\]\s*$)(.*?)(?=^\[|\Z)', re.M | re.S)
    m = sec_re.search(content)
    if not m:
        if content and not content.endswith("\n"):
            content += "\n"
        return content + f"\n[{section}]\n{key} = {value}\n"
    header, body = m.group(1), m.group(2)
    key_re = re.compile(rf'^[#\s]*{re.escape(key)}\s*=.*$', re.M)
    if key_re.search(body):
        body = key_re.sub(f"{key} = {value}", body, count=1)
    else:
        if body and not body.endswith("\n"):
            body += "\n"
        body += f"{key} = {value}\n"
    return content[:m.start()] + header + body + content[m.end():]

text = set_kv(text, "General", "ControllerMode", "bredr")
text = set_kv(text, "General", "FastConnectable", "true")
text = set_kv(text, "Policy", "AutoEnable", "true")
text = set_kv(text, "Policy", "ReconnectAttempts", "7")
text = set_kv(text, "Policy", "ReconnectIntervals", "1,2,4,8,16,32,64")
text = set_kv(text, "Policy", "ReconnectUUIDs", "0000110b-0000-1000-8000-00805f9b34fb")

path.write_text(text, encoding="utf-8")
PY

sudo systemctl restart bluetooth.service

log_section "Configuring WirePlumber Bluetooth Policy (A2DP source-only, plain SBC)"
WP_VER="$(detect_wireplumber_minor)"
WP_MINOR="${WP_VER#*.}"
log_info "Detected WirePlumber version: ${WP_VER}"

if [[ "${WP_VER%%.*}" -eq 0 && "${WP_MINOR:-5}" -lt 5 ]]; then
  # WirePlumber 0.4.x uses Lua
  WP_DIR="${HOME}/.config/wireplumber/bluetooth.lua.d"
  mkdir -p "$WP_DIR"
  cat > "${WP_DIR}/51-airplay-surround-bluez.lua" <<EOF
-- Managed by airplay-surround (WirePlumber 0.4 format)
-- A2DP source only (connect to remote a2dp_sink speakers), plain SBC only, no SBC-XQ, no HFP/HSP.
bluez_monitor.properties = {
  ["with-logind"] = false,
  ["bluez5.roles"] = "[ a2dp_source ]",
  ["bluez5.codecs"] = "[ sbc ]",
  ["bluez5.enable-sbc-xq"] = false,
  ["bluez5.enable-msbc"] = false,
  ["bluez5.enable-hw-volume"] = true,
  ["bluez5.hfphsp-backend"] = "none",
}

table.insert(bluez_monitor.rules, {
  matches = {
    { { "node.name", "matches", "bluez_output.*" } },
  },
  apply_properties = {
    ["api.alsa.headroom"] = ${BT_HEADROOM_SAMPLES:-2048},
    ["session.suspend-timeout-seconds"] = 0,
  },
})
EOF
  log_ok "Wrote WirePlumber 0.4 Lua config to ${WP_DIR}/51-airplay-surround-bluez.lua"
else
  # WirePlumber 0.5+ uses SPA-JSON .conf
  WP_DIR="${HOME}/.config/wireplumber/wireplumber.conf.d"
  mkdir -p "$WP_DIR"
  cat > "${WP_DIR}/51-airplay-surround-bluez.conf" <<EOF
# Managed by airplay-surround (WirePlumber 0.5+ format)
# Disable seat-monitoring so Bluetooth A2DP endpoints register on headless Pi (linger, no desktop seat).
wireplumber.profiles = {
  main = {
    monitor.bluez.seat-monitoring = disabled
  }
}

# A2DP source only (Pi streams out to remote speakers), plain SBC only, no SBC-XQ, no HFP/HSP.
monitor.bluez.properties = {
  bluez5.roles = [ a2dp_source ]
  bluez5.codecs = [ sbc ]
  bluez5.enable-sbc-xq = false
  bluez5.enable-msbc = false
  bluez5.enable-hw-volume = true
  bluez5.hfphsp-backend = "none"
}

monitor.bluez.rules = [
  {
    matches = [
      { node.name = "~bluez_output.*" }
    ]
    actions = {
      update-props = {
        api.alsa.headroom = ${BT_HEADROOM_SAMPLES:-2048}
        session.suspend-timeout-seconds = 0
      }
    }
  }
]
EOF
  log_ok "Wrote WirePlumber 0.5+ config to ${WP_DIR}/51-airplay-surround-bluez.conf"
fi

log_section "Installing Bluetooth Reconnect User Timer"
mkdir -p "${HOME}/.config/systemd/user"
sed "s|@REPO_DIR@|${REPO_DIR}|g" \
  "${REPO_DIR}/systemd/user/airplay-surround-bt-reconnect.service" \
  > "${HOME}/.config/systemd/user/airplay-surround-bt-reconnect.service"
cp "${REPO_DIR}/systemd/user/airplay-surround-bt-reconnect.timer" \
  "${HOME}/.config/systemd/user/airplay-surround-bt-reconnect.timer"

chmod +x "${REPO_DIR}/scripts/bt-reconnect.sh" "${REPO_DIR}/scripts/pair-speaker.sh" "${REPO_DIR}/scripts/identify-speaker.sh" "${REPO_DIR}/scripts/bt-stress-test.sh"

systemctl --user daemon-reload
systemctl --user restart pipewire wireplumber
systemctl --user enable --now airplay-surround-bt-reconnect.timer

log_ok "Stage 1 Bluetooth & WirePlumber configuration applied."
