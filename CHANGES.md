# Changelog

All notable changes and architectural decisions for `airplay-surround` are recorded here.

## Unreleased (Pre-Stage 0 — Offline Build)
- Created idempotent installer (`install.sh`, `install.d/00-common.sh` through `60-reliability.sh`) targeting Raspberry Pi 5 on Raspberry Pi OS Lite (64-bit).
- Added dual-version WirePlumber Bluetooth config generator (0.4 Lua and 0.5+ SPA-JSON `.conf`) restricted to A2DP source-only plain SBC (`bluez5.roles = [ a2dp_sink ]`, `bluez5.codecs = [ sbc ]`, `bluez5.enable-sbc-xq = false`, `bluez5.hfphsp-backend = "none"`).
- Added PipeWire `quad_sink` (`[ FL FR RL RR ]`), 4 non-fallback mono loopbacks (`node.dont-fallback = true`), built-in PSD stereo→quad upmix with `filter-chain` fallback, rear level presets (`quiet`/`medium`/`loud`), and per-speaker delay/trim persistence via `scripts/apply-audio.sh`.
- Added source-build fallback for `nqptp` and `shairport-sync` with `--with-airplay-2 --with-pw --with-pa` and user-level systemd unit (`airplay-surround-shairport.service`).
- Added Stage 4 acoustic calibration script (`scripts/calibrate-mic.py`) using stdlib-only chirp cross-correlation plus ears-only click fallback (`scripts/calibrate-clicks.sh`).
- Upgraded the PWA into a 4-tab dark cinema Surround Studio (`Room`, `EQ`, `Sync`, `Pair`) with an interactive SVG room surround visualizer (projector screen, sofa sweet spot, animated speaker dispersion cones, balance halo, tap-to-inspect/beep, room-geometry delay estimator) and a real-time digital biquad SVG Bode plot.
- Added PipeWire 6-stage biquad parametric EQ (`25-airplay-surround-eq.conf`, auto-duplicated across `FL FR RL RR`) and 6 researched IKEA KALLSUP acoustic profiles (`KALLSUP Cinema`, `Clear Dialogue`, `Warm Music`, `Late Night`, `Subwoofer Ready`, `Flat`) addressing the 1.8" 3W cube's <140 Hz roll-off and bright ~3.2 kHz high-mid peak.
- Added Bluetooth buffer stability profiles (`Low Latency`, `Balanced`, `High Stability`), live master mute, custom rear gain dB, AirPlay rename, and 4-channel speaker sweep to the PWA & backend.
- Added `selftest.sh`, `status.sh`, `restart.sh`, `update.sh`, `scripts/soak-test.sh`, and local Python test suites (`tests/`).
