# STATE — AirPlay 2 Quad Bluetooth Surround Receiver (Raspberry Pi 5)

## Current Stage
**Ready for Physical Session 1 (Speaker Pairing & Sound Checks)**
All software subsystems (Stages 0, 1-prep, 2, 3, 5, 6-prep) are installed, running, and passing `selftest.sh` (`19 passed, 0 failed, 4 unpaired-speaker warnings`).

## Hardware & System (Verified on `enmatt@matt.local` / `192.168.0.135`)
- **OS:** Debian GNU/Linux 13 (trixie) — 64-bit Lite
- **Kernel:** `6.18.50+rpt-rpi-2712` (aarch64)
- **RAM:** 7.9 GiB total (7.6 GiB available)
- **Power / Thermal:** `throttled=0x0`, `40.0 °C` idle
- **Network:** 5 GHz Wi-Fi (`5540 MHz`, `-42 dBm`, `433 Mbit/s`) — cleanly separated from 2.4 GHz Bluetooth
- **Bluetooth:** Cypress Semiconductor (`hci0`, BT 5.0, `2C:CF:67:74:90:76`), WirePlumber `0.5.8` configured for A2DP source-only plain SBC (no SBC-XQ, no HFP/HSP) + custom 6-endpoint multi-SBC SPA plugin (`/usr/local/lib/airplay-surround-spa/bluez5/libspa-codec-bluez5-sbc.so` via `SPA_PLUGIN_DIR`) so 4+ SBC-only KALLSUP speakers connect concurrently on one adapter (verified live with 2 simultaneous KALLSUPs)
- **PipeWire:** `1.4.2` — `quad_eq_in` (6-stage KALLSUP Cinema biquad EQ, 105 Hz HPF, -3.5 dB preamp) → `quad_sink` (`FL FR RL RR`) + PSD stereo→quad upmix (`15 ms` rear delay)
- **AirPlay 2:** `nqptp` (system service) + `shairport-sync 5.6.3` (`AirPlay2` + native `pipewire` backend, user service), advertised via mDNS as **`Surround Speakers`** on `matt.local:7000` (same LAN as `Living Room` Apple TV HD at `192.168.0.48`)
- **Phone PWA:** Live at `http://matt.local:8080` (`http://192.168.0.135:8080`)
- **Reliability:** Unattended APT upgrades disabled, journald capped at 100 MB, all boot services enabled

## Waiting on User (Single Grouped Physical Session)
1. Pair & label the **4 × IKEA KALLSUP** speakers (`FL`, `FR`, `RL`, `RR`) — either directly in the phone PWA (`http://matt.local:8080` → **Pair** tab) or one-by-one with me over SSH.
2. Quick verification once paired:
   - 4-channel `speaker-test` & 2-min BT stress test ("Any crackles or dropouts?")
   - AirPlay music check from iPhone ("All 4 playing?")
   - Stage 4 alignment clicks & Apple TV lip-sync check (`Living Room` → `Surround Speakers`)
   - Stage 6 reboot approval & 30-min soak test

## Stage Checklist
- [x] **Stage 0:** Base system, PipeWire, UFW, deploy key (`stage-0`)
- [ ] **Stage 1:** BlueZ/WirePlumber/timer live; **waiting on user** to pair 4 × KALLSUP & run 2-min stress test
- [ ] **Stage 2:** `quad_sink`, 6-band KALLSUP EQ, PSD upmix live; **waiting on user** for 4-channel sound check once paired
- [ ] **Stage 3:** NQPTP + Shairport Sync 5.6.3 AirPlay 2 (`pipewire`) live & mDNS verified; **waiting on user** for iPhone AirPlay check once paired
- [ ] **Stage 4:** Per-speaker click alignment & Apple TV lip-sync tuning
- [x] **Stage 5:** Matte Surround PWA live on `http://matt.local:8080` (verified `GET /api/health` + `GET /api/status`)
- [ ] **Stage 6:** Reliability hardening applied; **waiting on user** for reboot approval & 30-min soak test
- [ ] **Stage 7:** Final `README.md` update with KALLSUP idle behaviour + measured offsets, final handover
