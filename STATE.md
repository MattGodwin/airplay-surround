# STATE — AirPlay 2 Quad Bluetooth Surround Receiver (Raspberry Pi 5)

## Current Stage
**Pre-Stage 0 (Offline Preparation Complete — Waiting on Raspberry Pi 5 & Startup Answers)**

## What's Done (Offline, Before Pi Arrival)
- Designed and built the complete idempotent repository structure locally:
  - `install.sh` + `install.d/` (`00-common.sh`, `10-base-system.sh`, `15-firewall.sh`, `20-bluetooth.sh`, `30-pipewire-surround.sh`, `40-airplay2.sh`, `50-web-ui.sh`, `60-reliability.sh`)
  - Templates: `config/speakers.example`, `config/audio.example`, `config/web.example`, `config/pipewire/30-upmix-filter-chain.conf.example`
  - Systemd user units: `airplay-surround-bt-reconnect.{service,timer}`, `airplay-surround-audio-apply.service`, `airplay-surround-shairport.service`, `airplay-surround-web.service`
  - Operational & calibration scripts: `scripts/pair-speaker.sh`, `scripts/bt-reconnect.sh`, `scripts/bt-stress-test.sh`, `scripts/apply-audio.sh`, `scripts/calibrate-mic.py`, `scripts/calibrate-clicks.sh`, `scripts/shairport-hook.sh`, `scripts/soak-test.sh`
  - Phone-friendly dark PWA web UI (`web/server.py`, `web/backend.py`, `web/static/*`) with LAN-only enforcement and optional PBKDF2-SHA256 PIN auth
  - Helper scripts: `selftest.sh`, `status.sh`, `restart.sh`, `update.sh`
  - Documentation: `README.md`, `STATE.md`, `CHANGES.md`
  - Automated validation: Bash syntax checks (`bash -n`), LF line-ending verification, and Python unit/API tests (`tests/test_web_server.py`, `tests/test_calibrate_mic.py`)

## Technical Decisions Made
- **Firewall:** UFW (`15-firewall.sh`) allowing SSH (22/tcp), LAN-only Web UI (8080/tcp), mDNS (5353/udp), NQPTP (319–320/udp), and AirPlay 2 / Shairport Sync ports (3689/tcp, 5000/tcp, 7000/tcp, 6000–6009/udp, 32768–60999/tcp+udp).
- **Bluetooth policy:** Wi-Fi disabled only after confirming Ethernet default/SSH route (`rfkill` + `dtoverlay=disable-wifi`). WirePlumber auto-detects 0.4 (Lua) vs 0.5+ (`.conf`) and enforces A2DP source-only (`bluez5.roles = [ a2dp_sink ]`), plain `sbc` only (no `sbc_xq`, no HFP/HSP).
- **Surround routing & EQ:** `quad_sink` (`support.null-audio-sink`, `[ FL FR RL RR ]`) + 4 `libpipewire-module-loopback` units capturing one channel (`stream.dont-remix = true`) to `[ MONO ]` with `node.dont-fallback = true` (waits & re-links on speaker reconnect without falling back). Preceded by a PipeWire 6-stage biquad `filter-chain` EQ (`quad_eq_in`, auto-duplicated across `FL FR RL RR`) tuned specifically for the IKEA KALLSUP 1.8" 3W cube (default `kallsup_cinema`: 105 Hz protective HPF, +4.0 dB @ 160 Hz, +1.5 dB @ 350 Hz, -1.0 dB @ 1 kHz, -3.0 dB @ 3.2 kHz, +1.0 dB @ 8 kHz, -3.5 dB headroom preamp).
- **Upmix:** PipeWire built-in `channelmix.upmix = true`, `channelmix.upmix-method = psd`, `channelmix.rear-delay = 15.0` by default, with a ready-to-flip `UPMIX_MODE="filter-chain"` fallback (`±(L-R)*0.5` + 15 ms delay).
- **Web UI:** Zero-dependency Python 3 stdlib `ThreadingHTTPServer` + 4-tab dark cinema PWA (`Room` SVG floorplan visualizer, `EQ` live Bode curve & 6 KALLSUP presets, `Sync` lip-sync/upmix/stability engine, `Pair` guided Bluetooth wizard).

## What's Blocked / Waiting on User
1. Raspberry Pi 5 to be powered on and reachable over Ethernet SSH.
2. User's 4 startup answers:
   - Pi hostname / IP address and username
   - AirPlay display name (default: `"Surround Speakers"`)
   - Whether a cheap USB microphone will be used for Stage 4 acoustic calibration
   - GitHub auth method (deploy key vs `gh auth login`) and private repo name (default: `MattGodwin/airplay-surround`)

## Stage Checklist
- [ ] **Stage 0:** Base system diagnostics, updates, passwordless sudo, PipeWire stack, UFW, GitHub repo push (`stage-0`)
- [ ] **Stage 1:** Wi-Fi off, WirePlumber SBC config, pair & label 4 × KALLSUP (FL/FR/RL/RR), 2-min stress test, reconnect timer, document idle behaviour (`stage-1`)
- [ ] **Stage 2:** `quad_sink`, 4 loopbacks, PSD/filter-chain upmix, `speaker-test` channel verification (`stage-2`)
- [ ] **Stage 3:** Build/verify NQPTP + Shairport Sync AirPlay 2 (`--with-pw`), user service, mDNS check, iPhone AirPlay test (`stage-3`)
- [ ] **Stage 4:** Per-speaker delay & level calibration (USB mic or clicks) + Apple TV lip-sync session (`stage-4`)
- [ ] **Stage 5:** Enable phone settings web UI, verify controls + LAN/PIN access (`stage-5`)
- [ ] **Stage 6:** Reliability hardening, reboot survival test, 30-minute soak test (`stage-6`)
- [ ] **Stage 7:** Final `README.md` update with measured values/KALLSUP notes, clean rebuild check, handover (`stage-7`)
