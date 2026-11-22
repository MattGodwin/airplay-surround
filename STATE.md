# STATE — AirPlay 2 Quad Bluetooth Surround Receiver (Raspberry Pi 5)

## Current Stage
**Stage 1 Paired & Benchmarked — Hardware Radio Bottleneck Identified**
All 4 IKEA KALLSUP speakers (`FL`, `FR`, `RL`, `RR`) are paired, bonded, connected simultaneously, and passing `selftest.sh` (`29 passed, 0 failed, 0 warnings`).

### Live 4-Speaker Bluetooth Benchmark (Onboard CYW43455 `hci0` + 5 GHz Wi-Fi)
- **4 speakers in SBC Stereo (bitpool 38, ~1,068 kbps):** ~23–35% L2CAP `EAGAIN` drops → audible cutouts.
- **4 speakers in SBC Mono (bitpool 18/12, ~374–528 kbps, independent PipeWire clock groups, Wi-Fi `power_save off`):** ~7–15% L2CAP `EAGAIN` drops → still cuts out because the single BCM43455 chip only has **8 ACL TX buffers (`ACL MTU: 1021:8`)** and time-shares its silicon/antenna with Wi-Fi.
- **2 speakers on onboard CYW43455 (`hci0`):** **0.00% `EAGAIN`** (251/251 packets succeeded at full Mono bitrate, rock-solid!).
- **Recommended Hardware Fix:** Add **1 × USB Bluetooth 5.x dongle** (Realtek `RTL8761B`, e.g. **TP-Link UB500**, ~£8–£10) on a short **USB 2.0** extension lead → split **2 speakers on `hci0` (`FL`, `FR`) + 2 speakers on `hci1` (`RL`, `RR`)**.

## Hardware & System (Verified on `enmatt@matt.local` / `192.168.0.135`)
- **OS:** Debian GNU/Linux 13 (trixie) — 64-bit Lite
- **Kernel:** `6.18.50+rpt-rpi-2712` (aarch64)
- **RAM:** 7.9 GiB total (7.6 GiB available)
- **Power / Thermal:** `throttled=0x0`, `48.8 °C` under 4-speaker load
- **Network:** 5 GHz Wi-Fi (`5540 MHz`, `-42 dBm`, `433 Mbit/s`, `power_save off`)
- **Speakers (`config/speakers.local`):**
  - `FL`: `42:09:DF:D0:19:34` (Delay `200.0 ms`, LQ `255/255`)
  - `FR`: `65:CD:EA:35:26:B9` (Delay `200.0 ms`, LQ `255/255`)
  - `RL`: `8E:6F:6F:5C:64:F6` (Delay `200.0 ms`, LQ `255/255`)
  - `RR`: `1B:48:19:B4:46:D2` (Delay `200.0 ms`, LQ `255/255`)
- **Bluetooth:** Cypress Semiconductor (`hci0`, BT 5.0, `2C:CF:67:74:90:76`), WirePlumber `0.5.8` configured for A2DP source-only plain **SBC Mono** (`48 kHz`, 1 ch, max bitpool `24`) + custom 6-endpoint multi-SBC SPA plugin (`/usr/local/lib/airplay-surround-spa/bluez5/libspa-codec-bluez5-sbc.so` via `SPA_PLUGIN_DIR`)
- **PipeWire:** `1.4.2` — `quad_eq_in` (6-stage KALLSUP Cinema biquad EQ, 105 Hz HPF, -3.5 dB preamp) → `quad_sink` (`FL FR RL RR`) + PSD stereo→quad upmix (`15 ms` rear delay) + 4 independent per-speaker clock-domain loopbacks (`quad_bt_{fl,fr,rl,rr}`)
- **AirPlay 2:** `nqptp` (system service) + `shairport-sync 5.6.3` (`AirPlay2` + native `pipewire` backend, user service), advertised via mDNS as **`Surround Speakers`** on `matt.local:7000` (same LAN as `Living Room` Apple TV HD at `192.168.0.48`)
- **Phone PWA:** Live at `http://matt.local:8080` (`http://192.168.0.135:8080`)
- **Reliability:** Unattended APT upgrades disabled, journald capped at 100 MB, all boot services enabled

## Waiting on User
- Decide whether to:
  1. Add a **USB Bluetooth 5.x dongle** (Realtek `RTL8761B`, e.g. TP-Link UB500, on a short USB 2.0 extension cable) so `hci0` drives `FL+FR` and `hci1` drives `RL+RR` at 0% packet loss (and/or test Ethernet to confirm Wi-Fi coex impact), OR
  2. Test **2-speaker stereo (`FL+FR`)** right now over AirPlay while waiting for the dongle.

## Stage Checklist
- [x] **Stage 0:** Base system, PipeWire, UFW, deploy key (`stage-0`)
- [ ] **Stage 1:** BlueZ/WirePlumber/timer live; **waiting on user** to pair 4 × KALLSUP & run 2-min stress test
- [ ] **Stage 2:** `quad_sink`, 6-band KALLSUP EQ, PSD upmix live; **waiting on user** for 4-channel sound check once paired
- [ ] **Stage 3:** NQPTP + Shairport Sync 5.6.3 AirPlay 2 (`pipewire`) live & mDNS verified; **waiting on user** for iPhone AirPlay check once paired
- [ ] **Stage 4:** Per-speaker click alignment & Apple TV lip-sync tuning
- [x] **Stage 5:** Matte Surround PWA live on `http://matt.local:8080` (verified `GET /api/health` + `GET /api/status`)
- [ ] **Stage 6:** Reliability hardening applied; **waiting on user** for reboot approval & 30-min soak test
- [ ] **Stage 7:** Final `README.md` update with KALLSUP idle behaviour + measured offsets, final handover
