# STATE — AirPlay 2 Quad Bluetooth Surround Receiver (Raspberry Pi 5)

## Current Stage
**Stage 0 Complete (`stage-0` tagged) — Advancing autonomous parts of Stages 1, 2, 3, 5, 6 before first physical pairing session**

## Hardware & System (Verified on `enmatt@matt.local` / `192.168.0.135`)
- **OS:** Debian GNU/Linux 13 (trixie) — 64-bit Lite
- **Kernel:** `6.18.50+rpt-rpi-2712` (aarch64)
- **RAM:** 7.9 GiB total (7.6 GiB available)
- **Power / Thermal:** `throttled=0x0` (healthy), `40.0 °C` idle
- **Bluetooth Controller:** Cypress Semiconductor (`hci0`, Bluetooth 5.0, BD `2C:CF:67:74:90:76`)
- **PipeWire / WirePlumber:** PipeWire `1.4.2-1+rpt5`, WirePlumber `0.5.8-2` (uses `.conf` format)
- **Network note:** Currently on Wi-Fi (`wlan0`, `192.168.0.135`); `eth0` has `<NO-CARRIER>`. Wi-Fi will stay enabled until Ethernet is plugged in (script enforces safety check automatically).

## User Startup Choices
- **Pi SSH:** `enmatt@matt.local` (`192.168.0.135`)
- **AirPlay Name:** `Surround Speakers` (default)
- **USB Microphone:** Not for now (using PipeWire delay estimates + guided click track + Apple TV lip-sync session; `scripts/calibrate-mic.py` kept ready if added later)
- **GitHub:** Private repo `MattGodwin/airplay-surround` with Pi SSH deploy key (`enmatt@matt-deploy`, write-enabled)

## Stage Checklist
- [x] **Stage 0:** Base system diagnostics, updates, passwordless sudo, PipeWire 1.4 + WirePlumber 0.5.8 + BlueZ, UFW firewall, private GitHub repo + deploy key (`stage-0`)
- [ ] **Stage 1:** BlueZ + WirePlumber SBC config + reconnect timer (in progress); **waiting on user** for Ethernet cable (optional Wi-Fi disable), pairing/labelling 4 × KALLSUP (FL/FR/RL/RR), and 2-min stress test
- [ ] **Stage 2:** `quad_sink`, 6-stage KALLSUP biquad EQ, PSD upmix (installing now); channel verification once speakers paired
- [ ] **Stage 3:** Build & enable NQPTP + Shairport Sync AirPlay 2 (`--with-pw`) + verify mDNS (installing now); iPhone AirPlay check once speakers paired
- [ ] **Stage 4:** Per-speaker alignment (clicks) + Apple TV lip-sync session
- [ ] **Stage 5:** Surround Studio PWA live on `http://matt.local:8080` (installing now)
- [ ] **Stage 6:** Reliability hardening (installing now), reboot survival test (after approval), 30-min soak test
- [ ] **Stage 7:** Final `README.md` update with KALLSUP idle findings & measured offsets, clean handover
