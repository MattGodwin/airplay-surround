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
text = set_kv(text, "General", "MultiProfile", "multiple")
# Disable FastConnectable so Bluetooth adapters do not interrupt active A2DP streams with high-duty-cycle page scans
text = set_kv(text, "General", "FastConnectable", "false")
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

# A2DP source only (Pi streams out to remote speakers), plain SBC Mono (KALLSUP is mono),
# no SBC-XQ, no HFP/HSP. Mono cuts Bluetooth airtime ~40% vs stereo with higher per-channel quality.
monitor.bluez.properties = {
  bluez5.roles = [ a2dp_source ]
  bluez5.codecs = [ sbc ]
  bluez5.default.channels = 1
  bluez5.default.rate = 48000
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
        resample.quality = 10
        dither.method = "triangular"
        session.suspend-timeout-seconds = 0
      }
    }
  }
]
EOF
  log_ok "Wrote WirePlumber 0.5+ config to ${WP_DIR}/51-airplay-surround-bluez.conf"
fi

log_section "Installing Multi-Endpoint PipeWire SBC Plugin (6 Concurrent SBC SEPs)"
# BlueZ 5.x allocates 1 local AVDTP SEP per registered MediaEndpoint, and upstream PipeWire
# registers only 1 /MediaEndpoint/A2DPSource/sbc per adapter — blocking >1 SBC-only speaker.
# Building a drop-in libspa-codec-bluez5-sbc.so with 6 endpoints (sbc, sbc_1..sbc_5) loaded via
# SPA_PLUGIN_DIR allows 4+ simultaneous KALLSUP speakers on a single adapter without touching /usr/lib.
PW_UPSTREAM_VER="$(dpkg-query -W -f='${Version}' pipewire 2>/dev/null | sed 's/^[0-9]*://; s/-.*//' || echo '1.4.2')"
SPA_ARCH_DIR="/usr/lib/$(dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || echo aarch64-linux-gnu)/spa-0.2"
SPA_OVERRIDE_DIR="/usr/local/lib/airplay-surround-spa"
SPA_SBC_SO="${SPA_OVERRIDE_DIR}/bluez5/libspa-codec-bluez5-sbc.so"
SPA_VER_STAMP="${SPA_OVERRIDE_DIR}/.pw-version"

if [[ ! -f "$SPA_SBC_SO" ]] || [[ "$(cat "$SPA_VER_STAMP" 2>/dev/null || true)" != "${PW_UPSTREAM_VER}-mono17-fixed-48k-2dh3" ]]; then
  log_info "Building multi-SBC SPA plugin for PipeWire ${PW_UPSTREAM_VER} (fixed 48kHz Mono bitpool 17, ABR off, 1:1 2-DH3)..."
  if ! dpkg -s libsbc-dev >/dev/null 2>&1 || ! dpkg -s libspa-0.2-dev >/dev/null 2>&1; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq libsbc-dev libspa-0.2-dev
  fi
  SBC_BUILD_DIR="$(mktemp -d /tmp/pw-sbc-multi.XXXXXX)"
  PW_RAW_BASE="https://gitlab.freedesktop.org/pipewire/pipewire/-/raw/${PW_UPSTREAM_VER}/spa/plugins/bluez5"
  for f in a2dp-codec-sbc.c media-codecs.c media-codecs.h defs.h a2dp-codec-caps.h bap-codec-caps.h rtp.h; do
    curl -fsSL "${PW_RAW_BASE}/${f}" -o "${SBC_BUILD_DIR}/${f}"
  done
  printf '#pragma once\n#define HAVE_DBUS 1\n' > "${SBC_BUILD_DIR}/config.h"
  python3 - "${SBC_BUILD_DIR}/a2dp-codec-sbc.c" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
src = p.read_text(encoding="utf-8")
# Lock mono bitpool to 17 (~126 kbps mono, 42 B/frame) and disable ABR bitpool reduction:
#   - 8 frames = 1024 samples = 21.33 ms = exact 2x512 PipeWire quantum in ONE 353 B 2-DH3 packet!
#   - ABR dropping bitpool 17->12 STILL uses 3 Bluetooth slots (zero RF savings!) while packing 10 frames
#     (26.67 ms = 1280 samples), adding +5.34 ms lag to rears and causing quantum-beating dropouts!
src = src.replace("return xq ? 39 : 29;", "return xq ? 39 : 17;")
src = src.replace("return xq ? 43 : 32;", "return xq ? 43 : 17;")
# Lock bitpool at 17 by making codec_reduce_bitpool a clean no-op (never NULL-deref abr_process!)
src = re.sub(
    r'(static int codec_reduce_bitpool\(void \*data\)\s*\{)',
    r'\1\n\t(void)data;\n\treturn -ENOTSUP;',
    src,
    count=1,
)
if "this->mtu = mtu;" not in src:
    raise SystemExit("Unexpected a2dp-codec-sbc.c mtu assignment")
src = src.replace("this->mtu = mtu;", "this->mtu = (mtu > 355) ? 355 : mtu;", 1)
# Lock advertised A2DP capabilities to 48 kHz + MONO only so remote-initiated reconnects
# can NEVER negotiate 44.1 kHz stereo SBC and break latency/airtime alignment!
src = re.sub(
    r'\.frequency\s*=\s*SBC_SAMPLING_FREQ_48000\s*\|\s*SBC_SAMPLING_FREQ_44100\s*\|\s*SBC_SAMPLING_FREQ_32000\s*\|\s*SBC_SAMPLING_FREQ_16000',
    '.frequency = SBC_SAMPLING_FREQ_48000',
    src,
)
src = re.sub(
    r'\.channel_mode\s*=\s*SBC_CHANNEL_MODE_MONO\s*\|\s*SBC_CHANNEL_MODE_DUAL_CHANNEL\s*\|\s*SBC_CHANNEL_MODE_STEREO\s*\|\s*SBC_CHANNEL_MODE_JOINT_STEREO',
    '.channel_mode = SBC_CHANNEL_MODE_MONO',
    src,
)
target = 'MEDIA_CODEC_EXPORT_DEF(\n\t"sbc",\n\t&a2dp_codec_sbc,\n\t&a2dp_codec_sbc_xq\n);'
if target not in src:
    raise SystemExit("Unexpected a2dp-codec-sbc.c export block")
extra = '''#define SBC_EXTRA_ENDPOINT(idx, ep) \\
const struct media_codec a2dp_codec_sbc_##idx = { \\
\t.id = SPA_BLUETOOTH_AUDIO_CODEC_SBC, \\
\t.codec_id = A2DP_CODEC_SBC, \\
\t.name = "sbc", \\
\t.description = "SBC", \\
\t.endpoint_name = ep, \\
\t.fill_caps = codec_fill_caps, \\
\t.select_config = codec_select_config, \\
\t.enum_config = codec_enum_config, \\
\t.validate_config = codec_validate_config, \\
\t.caps_preference_cmp = codec_caps_preference_cmp, \\
\t.init = codec_init, \\
\t.deinit = codec_deinit, \\
\t.get_block_size = codec_get_block_size, \\
\t.abr_process = codec_abr_process, \\
\t.start_encode = codec_start_encode, \\
\t.encode = codec_encode, \\
\t.start_decode = codec_start_decode, \\
\t.decode = codec_decode, \\
\t.reduce_bitpool = codec_reduce_bitpool, \\
\t.increase_bitpool = codec_increase_bitpool, \\
\t.get_delay = codec_get_delay, \\
};

SBC_EXTRA_ENDPOINT(1, "sbc_1")
SBC_EXTRA_ENDPOINT(2, "sbc_2")
SBC_EXTRA_ENDPOINT(3, "sbc_3")
SBC_EXTRA_ENDPOINT(4, "sbc_4")
SBC_EXTRA_ENDPOINT(5, "sbc_5")

MEDIA_CODEC_EXPORT_DEF(
\t"sbc",
\t&a2dp_codec_sbc,
\t&a2dp_codec_sbc_1,
\t&a2dp_codec_sbc_2,
\t&a2dp_codec_sbc_3,
\t&a2dp_codec_sbc_4,
\t&a2dp_codec_sbc_5,
\t&a2dp_codec_sbc_xq
);'''
p.write_text(src.replace(target, extra), encoding="utf-8")
PY
  # shellcheck disable=SC2046
  gcc -O2 -shared -fPIC -DCODEC_PLUGIN \
    -I"${SBC_BUILD_DIR}" \
    $(pkg-config --cflags libspa-0.2 sbc) \
    "${SBC_BUILD_DIR}/a2dp-codec-sbc.c" "${SBC_BUILD_DIR}/media-codecs.c" \
    -o "${SBC_BUILD_DIR}/libspa-codec-bluez5-sbc.so" \
    $(pkg-config --libs sbc) -lm
  sudo install -d "${SPA_OVERRIDE_DIR}/bluez5"
  sudo install -m 0644 "${SBC_BUILD_DIR}/libspa-codec-bluez5-sbc.so" "$SPA_SBC_SO"
  printf '%s\n' "${PW_UPSTREAM_VER}-mono17-fixed-48k-2dh3" | sudo tee "$SPA_VER_STAMP" >/dev/null
  rm -rf "$SBC_BUILD_DIR"
  log_ok "Built and installed ${SPA_SBC_SO} (PipeWire ${PW_UPSTREAM_VER}, fixed 48kHz mono17 1:1 2-DH3)"
else
  log_ok "Multi-SBC SPA plugin already installed for PipeWire ${PW_UPSTREAM_VER}"
fi

# Disable Wi-Fi power saving on BCM43455 combo chip (reduces BT/Wi-Fi coex stalls when on Wi-Fi)
if [[ -d /etc/NetworkManager/conf.d ]]; then
  sudo tee /etc/NetworkManager/conf.d/50-airplay-surround-wifi-powersave.conf >/dev/null <<'EOF'
# Managed by airplay-surround: prevent Wi-Fi power-save bursts from stalling Bluetooth A2DP
[connection]
wifi.powersave = 2
EOF
fi
if command -v iw >/dev/null 2>&1; then
  sudo iw dev wlan0 set power_save off 2>/dev/null || true
fi

# Support ASUS USB-BT400 (Broadcom BCM20702A1 0b05:17cb) if plugged in, unblock all BT radios,
# and disable SNIFF/RSWITCH link policy on all adapters so A2DP streams don't pause.
if lsusb 2>/dev/null | grep -qi '0b05:17cb'; then
  BCM_FW="/lib/firmware/brcm/BCM20702A1-0b05-17cb.hcd"
  if [[ ! -f "$BCM_FW" ]]; then
    log_info "Installing Broadcom BCM20702A1 firmware for ASUS USB-BT400..."
    sudo curl -fsSL "https://raw.githubusercontent.com/winterheart/broadcom-bt-firmware/master/brcm/BCM20702A1-0b05-17cb.hcd" -o "$BCM_FW"
    sudo chmod 0644 "$BCM_FW"
    sudo modprobe -r btusb 2>/dev/null || true
    sleep 1
    sudo modprobe btusb || true
    sleep 2
  fi
fi
sudo rfkill unblock bluetooth 2>/dev/null || true
chmod +x "${REPO_DIR}/scripts/bt-adapter-tune.sh" "${REPO_DIR}/scripts/power.sh" "${REPO_DIR}/scripts/bt-reconnect.sh" "${REPO_DIR}/scripts/pair-speaker.sh" "${REPO_DIR}/scripts/identify-speaker.sh" "${REPO_DIR}/scripts/bt-stress-test.sh"
"${REPO_DIR}/scripts/bt-adapter-tune.sh" || true

# Grant realtime scheduling priority to PipeWire / WirePlumber / filter-chain audio threads
sudo tee /etc/security/limits.d/95-airplay-surround-rt.conf >/dev/null <<EOF
# Managed by airplay-surround: realtime audio thread scheduling for tight multi-speaker sync
${USER} - rtprio 95
${USER} - memlock unlimited
${USER} - nice -19
EOF

for svc in pipewire wireplumber filter-chain; do
  mkdir -p "${HOME}/.config/systemd/user/${svc}.service.d"
  cat > "${HOME}/.config/systemd/user/${svc}.service.d/20-airplay-surround-rt.conf" <<'EOF'
# Managed by airplay-surround: allow SCHED_RR realtime priority for jitter-free Bluetooth A2DP pacing
[Service]
LimitRTPRIO=95
LimitMEMLOCK=infinity
Nice=-11
EOF
done

mkdir -p "${HOME}/.config/systemd/user/wireplumber.service.d"
cat > "${HOME}/.config/systemd/user/wireplumber.service.d/10-airplay-surround-multi-sbc.conf" <<EOF
# Managed by airplay-surround: load 6-endpoint SBC plugin ahead of system SPA plugins
[Service]
Environment=SPA_PLUGIN_DIR=${SPA_OVERRIDE_DIR}:${SPA_ARCH_DIR}
EOF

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
systemctl --user try-restart filter-chain.service >/dev/null 2>&1 || true
systemctl --user try-restart airplay-surround-shairport.service >/dev/null 2>&1 || true
systemctl --user enable --now airplay-surround-bt-reconnect.timer

log_ok "Stage 1 Bluetooth & WirePlumber configuration applied."
