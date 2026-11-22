# AirPlay Surround (Raspberry Pi 5 + 4 × IKEA KALLSUP)

Turns a headless **Raspberry Pi 5** (Ethernet) into an **AirPlay 2** receiver that upmixes stereo audio from an **Apple TV HD** (or iPhone) into **4.0 quad surround** and streams each channel over Bluetooth (A2DP SBC, mono) to its own IKEA KALLSUP speaker.

---

## How It Works

```text
Apple TV / iPhone ──AirPlay 2 (stereo)──► shairport-sync (user service, PipeWire backend)
                                              │
                                              ▼
                      PipeWire "quad_sink" (FL FR RL RR) + stereo→quad upmix
                                              │
                    4 loopbacks ──► 4 × KALLSUP via Bluetooth (A2DP SBC, one mono channel each)
```

- **Lip-sync:** AirPlay 2 uses `nqptp` clock sync plus `audio_backend_latency_offset_in_seconds` so the Apple TV delays its HDMI video to the projector automatically.
- **No fallback on disconnect:** Each loopback sets `node.dont-fallback = true` so if one speaker sleeps or disconnects, its audio never leaks into another speaker; it simply waits and re-links when the speaker returns.
- **Radio hygiene:** On-board Wi-Fi is disabled (Pi stays on Ethernet) and WirePlumber enforces plain SBC A2DP only (no SBC-XQ, no HFP/HSP) to maximize 4-speaker Bluetooth stability.

---

## Selecting It on Apple TV & iPhone

- **Apple TV HD:** Hold the TV/Control Centre button → select the **AirPlay audio** icon → pick your receiver name (default: **Surround Speakers**). Alternatively: *Settings → Video and Audio → Audio Output*.
- **iPhone / iPad:** Open Control Centre → tap the **AirPlay** icon in Now Playing → pick **Surround Speakers**.

---

## Phone Settings Page (Surround Studio PWA)

Open on any phone/tablet on your LAN:

```text
http://<pi-hostname>.local:8080
```

- **Install to Home Screen (iOS):** Open in Safari → Share → *Add to Home Screen*.
- **4-Tab Interface:**
  - **Room:** Live interactive SVG cinema floorplan (projector screen, sofa sweet spot, 4 KALLSUP cubes with animated dispersion cones & front/rear balance halo, tap-to-inspect/beep), Master Volume + Mute, Rear Surround Level presets + fine slider, and Room Geometry delay estimator.
  - **EQ:** Live SVG Bode frequency-response visualizer (with IKEA KALLSUP natural acoustic reference curve), 6 curated KALLSUP DSP presets (`KALLSUP Cinema`, `Clear Dialogue`, `Warm Music`, `Late Night`, `Subwoofer Ready`, `Flat`), protective High-Pass Filter (`60–180 Hz`), Preamp Auto-Headroom, and 5 parametric faders (`160 Hz`, `350 Hz`, `1 kHz`, `3.2 kHz`, `8 kHz`) running natively inside PipeWire's biquad `filter-chain`.
  - **Sync:** Lip-sync offset (`-300 ms` to `+300 ms` in `10 ms` steps + nudge buttons + visual timeline), Upmix engine (`PipeWire PSD` vs `L−R Matrix`), rear ambient delay, 4-speaker delay/trim matrix, Bluetooth buffer stability profiles, and AirPlay rename.
  - **Pair:** Guided KALLSUP Bluetooth scanner, one-tap pairing + chime, Beep All 4 sweep, Forget/Replace, Reconnect, Restart Audio, and Reboot Pi.
- **Optional PIN:**
  ```bash
  python3 ~/airplay-surround/web/server.py --set-pin
  python3 ~/airplay-surround/web/server.py --clear-pin
  ```

---

## Day-to-Day Commands (on the Pi)

```bash
~/airplay-surround/status.sh      # Quick system, speaker, and AirPlay overview
~/airplay-surround/selftest.sh    # Pass/fail health check of every subsystem
~/airplay-surround/restart.sh     # Re-render configs, restart PipeWire/AirPlay/Web UI
~/airplay-surround/update.sh      # Safe manual apt update/upgrade + selftest.sh
```

---

## Re-Pairing or Replacing a Speaker

**From your phone (no SSH needed):**
1. Open `http://<pi-hostname>.local:8080` and tap **Pair / Replace** (or tap **Pair** / **Replace** on a specific speaker tile).
2. Factory-reset the KALLSUP speaker: hold the **System** button for ~3 seconds until it plays a sound and blinks red, then enters pairing mode (LED breathing white). *(If the button doesn't respond, try the other button — IKEA's manual labels vary.)*
3. Choose the target slot (`FL`, `FR`, `RL`, `RR`), tap **Scan (8 s)**, then tap the KALLSUP speaker to pair, play an identification chime on that speaker alone, save its MAC, and reload PipeWire automatically.

**From SSH (CLI alternative):**
1. Remove the old pairing if replacing a speaker:
   ```bash
   bluetoothctl remove <OLD_MAC>
   ```
2. Pair, save to `config/speakers.local`, and play an identification tone to that speaker alone (replace `FL` with `FR`, `RL`, or `RR`):
   ```bash
   ~/airplay-surround/scripts/pair-speaker.sh FL
   ~/airplay-surround/scripts/apply-audio.sh --render-pipewire --restart-pipewire
   ```

---

## Adjusting Lip-Sync, Rear Level, and Speaker Delays

- **Quickest way:** Use the phone settings page (`http://<pi-hostname>.local:8080`). All changes persist in `config/audio.local`.
- **With a USB microphone (automatic calibration):**
  ```bash
  python3 ~/airplay-surround/scripts/calibrate-mic.py --list-mics
  python3 ~/airplay-surround/scripts/calibrate-mic.py --apply
  ```
- **Without a microphone (click track by ear):**
  ```bash
  ~/airplay-surround/scripts/calibrate-clicks.sh all 15
  ~/airplay-surround/scripts/calibrate-clicks.sh fl-rl 15
  ```
- **Switch upmix mode:** Edit `UPMIX_MODE` in `config/audio.local` (`"psd"` or `"filter-chain"`) and run `~/airplay-surround/scripts/apply-audio.sh --all`.

---

## Updating Safely

Automatic unattended upgrades are intentionally **disabled** so updates never break audio mid-film. When you want to update:

```bash
~/airplay-surround/update.sh
```

---

## Restoring on a Fresh Raspberry Pi

1. Flash **Raspberry Pi OS Lite (64-bit)** with SSH key auth enabled, connect via Ethernet, and configure passwordless sudo for your user.
2. Clone this repo into `~/airplay-surround`.
3. Copy your backed-up `config/speakers.local`, `config/audio.local`, and `config/web.local` into `~/airplay-surround/config/` (or let `install.sh` create defaults from `*.example`).
4. Run the idempotent installer:
   ```bash
   cd ~/airplay-surround
   ./install.sh
   ```
5. Re-pair the 4 speakers (`./scripts/pair-speaker.sh FL|FR|RL|RR`) since Bluetooth link keys are controller-specific, then run `./restart.sh`.

---

## Known Limitations

- **Stereo upmix, not discrete 5.1:** AirPlay 2 delivers 2.0 PCM to `shairport-sync`; rear channels are synthesized via PipeWire PSD upmixing (or `±(L−R)` filter-chain delay) rather than discrete Dolby Digital 5.1.
- **Bluetooth range & 2.4 GHz congestion:** Running 4 simultaneous A2DP streams on a single controller pushes 2.4 GHz airtime. Keep clear line-of-sight and keep Pi Wi-Fi off. If dropouts occur, add a Realtek RTL8761B USB Bluetooth dongle (e.g. TP-Link UB500) on a short USB extension lead and split 2 speakers per adapter.
- **KALLSUP auto-off behaviour:** *(To be verified and documented during Stage 1 on live hardware: whether KALLSUP speakers stay awake while A2DP-connected and whether they require a button press to wake after inactivity.)*
- **Best next upgrade:** A small **wired powered subwoofer** connected to a USB DAC / 3.5 mm audio interface on the Pi (zero Bluetooth latency, true LFE crossover via PipeWire `channelmix.mix-lfe = true`).
