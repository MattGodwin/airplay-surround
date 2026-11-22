# STATE — AirPlay 2 Quad Bluetooth Surround Receiver (Raspberry Pi 5)

## Current Stage
**Dual-Adapter 4.0 Surround VERIFIED (0.00% Packet Drops, 29/29 Self-Test Pass!)**
All 4 IKEA KALLSUP speakers (`FL` + `FR` on onboard `hci0`, `RL` + `RR` on **ASUS USB-BT400 `hci1`**) are connected simultaneously, streaming 48 kHz SBC Mono at full bitrate with **0.00% packet loss (`1,772/1,772` packets OK, `0 EAGAIN`)**, and passing `selftest.sh` (`29 passed, 0 failed, 0 warnings`).

### Live 4-Speaker Bluetooth Benchmark
- **Single onboard CYW43455 (`hci0` only, 4 speakers):** 23–35% `EAGAIN` drops in Stereo, 4–18% in Mono → cutouts.
- **Dual-Adapter (`hci0` = FL + FR, `hci1` ASUS USB-BT400 BCM20702A1 on USB 2.0 = RL + RR):**
  - `FL` (`42:09` on `hci0`): **443 / 443 packets OK (`0 EAGAIN`, 0.00% drops)**
  - `FR` (`65:CD` on `hci0`): **443 / 443 packets OK (`0 EAGAIN`, 0.00% drops)**
  - `RL` (`8E:6F` on `hci1`): **443 / 443 packets OK (`0 EAGAIN`, 0.00% drops)**
  - `RR` (`1B:48` on `hci1`): **443 / 443 packets OK (`0 EAGAIN`, 0.00% drops)**
  - All 4 report identical `200.0 ms` BlueZ A2DP transport delay (`Delay: 0x07d0`).

## Hardware & System (Verified on `enmatt@matt.local` / `192.168.0.135`)
- **OS:** Debian GNU/Linux 13 (trixie) — 64-bit Lite
- **Kernel:** `6.18.50+rpt-rpi-2712` (aarch64)
- **RAM:** 7.9 GiB total (7.6 GiB available)
- **Power / Thermal:** `throttled=0x0`, `48.8 °C` under 4-speaker load
- **Network:** 5 GHz Wi-Fi (`5540 MHz`, `-42 dBm`, `433 Mbit/s`, `power_save off`)
- **Bluetooth Controllers:**
  - `hci0` (`2C:CF:67:74:90:76`): Onboard Cypress BCM4345C0 (BT 5.0) → `FL` + `FR`
  - `hci1` (`5C:F3:70:75:82:A3`): ASUS USB-BT400 Broadcom BCM20702A1 (`0b05:17cb`, USB 2.0, `BCM20702A1-0b05-17cb.hcd` build 1467) → `RL` + `RR`
- **Speakers (`config/speakers.local`, `DUAL_ADAPTER="1"`):**
  - `FL`: `42:09:DF:D0:19:34` on `hci0` (Delay `200.0 ms`, LQ `255/255`)
  - `FR`: `65:CD:EA:35:26:B9` on `hci0` (Delay `200.0 ms`, LQ `255/255`)
  - `RL`: `8E:6F:6F:5C:64:F6` on `hci1` (Delay `200.0 ms`, LQ `255/255`)
  - `RR`: `1B:48:19:B4:46:D2` on `hci1` (Delay `200.0 ms`, LQ `255/255`)
- **PipeWire:** `1.4.2` — `quad_eq_in` (6-stage KALLSUP Cinema biquad EQ, 105 Hz HPF, -3.5 dB preamp) → `quad_sink` (`FL FR RL RR`) + PSD stereo→quad upmix (`15 ms` rear delay) + 4 independent per-speaker clock-domain loopbacks (`quad_bt_{fl,fr,rl,rr}`, `node.dont-fallback = true`, `node.linger = true`) + custom 6-endpoint multi-SBC SPA plugin (48 kHz Mono, bitpool 24)
- **AirPlay 2:** `nqptp` (system service) + `shairport-sync 5.6.3` (`AirPlay2` + native `pipewire` backend, user service), advertised via mDNS as **`Surround Speakers`** on `matt.local:7000` (same LAN as `Living Room` Apple TV HD at `192.168.0.48`)
- **Phone PWA:** Live at `http://matt.local:8080` (`http://192.168.0.135:8080`)
- **Reliability:** Unattended APT upgrades disabled, journald capped at 100 MB, all boot services enabled

## Waiting on User
1. Confirm the dual-adapter 4-speaker test sounded clean (no dropouts!) and all 4 corners matched.
2. **Stage 3 check:** AirPlay a song from iPhone to **Surround Speakers** and confirm all 4 speakers play cleanly + PWA shows `Playing`.
3. **Stage 4 check:** Play a dialogue clip on Apple TV HD (`Living Room` → `Surround Speakers`) to fine-tune lip-sync (`LIPSYNC_OFFSET_MS`, currently `-200 ms`).
4. **Stage 6 check:** Approve a quick reboot test + 30-min soak test.

## Stage Checklist
- [x] **Stage 0:** Base system, PipeWire, UFW, deploy key (`stage-0`)
- [ ] **Stage 1:** BlueZ/WirePlumber/timer live; **waiting on user** to pair 4 × KALLSUP & run 2-min stress test
- [ ] **Stage 2:** `quad_sink`, 6-band KALLSUP EQ, PSD upmix live; **waiting on user** for 4-channel sound check once paired
- [ ] **Stage 3:** NQPTP + Shairport Sync 5.6.3 AirPlay 2 (`pipewire`) live & mDNS verified; **waiting on user** for iPhone AirPlay check once paired
- [ ] **Stage 4:** Per-speaker click alignment & Apple TV lip-sync tuning
- [x] **Stage 5:** Matte Surround PWA live on `http://matt.local:8080` (verified `GET /api/health` + `GET /api/status`)
- [ ] **Stage 6:** Reliability hardening applied; **waiting on user** for reboot approval & 30-min soak test
- [ ] **Stage 7:** Final `README.md` update with KALLSUP idle behaviour + measured offsets, final handover
