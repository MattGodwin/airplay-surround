# Changelog

## 2026-12 — Shareable release
- Added `AGENTS.md`: a setup playbook for AI coding agents installing on anyone's Pi and speakers (supported hardware, procedure, recommended values, troubleshooting).
- Rewrote `README.md` for new users: hardware list, setup options, speaker behaviour, limitations.
- Made `STATE.md` generic; per-machine notes now go in the git-ignored `STATE.local.md`.
- Added the MIT `LICENSE` and `CLAUDE.md`.

## 2026-11-27
- The AirPlay 2 device ID is pinned to the Pi's network-card MAC, so the Apple TV no longer shows duplicate receivers after restarts or interface changes.

## 2026-11-23 — Long-session stability and tuning
- Locked SBC to bitpool 17 by disabling PipeWire's adaptive bitpool, which removed the slow rear lag creep and periodic glitches during long films.
- Fixed rear dropouts on the USB adapter: SNIFF and role-switch disabled, Pi-initiated (central) connections enforced with a scatternet self-healer, 1.28 s page timeout, 5 s link supervision timeout, USB autosuspend off, CPU `performance` governor. Removed `btmgmt` (it hangs without a TTY) and stopped AFH resets.
- Locked the PipeWire quantum at 512 samples; SCHED_RR real-time priority on audio threads.
- Reduced background polling from 15 s to 60 s, with no audio-graph probes while AirPlay is idle.
- Auto-disconnect after N minutes of silence (default 5), with automatic wake when AirPlay starts; standby button in the web UI.
- "Cinema 3D" upmix (phantom centre, all-pass decorrelated rears); rear level raised to -3 dB to stay above the KALLSUP amp auto-mute threshold.
- Instant EQ sliders with custom saved profiles; LR4 high-pass; KALLSUP-tuned presets.
- Phone-mic Auto-Sync over HTTPS (port 8443); live click alignment.
- Optional 5th centre/sub (`FC`) channel with a 2-way crossover (later removed from the reference build).

## 2026-11-22 — Initial build
- Idempotent installer (`install.sh` + `install.d/`), UFW firewall, headless PipeWire user services with linger.
- WirePlumber restricted to A2DP source with plain SBC; on-board Wi-Fi disabled when on Ethernet.
- Patched PipeWire SBC plugin with 6 SBC endpoints (stock PipeWire allows only one SBC-only speaker per adapter), forced mono 48 kHz.
- Dual-adapter support (`hci0` + USB `hci1`), including ASUS USB-BT400 firmware.
- `quad_sink` with 4 non-fallback mono loopbacks, stereo→quad upmix, per-speaker delay and trim.
- nqptp and shairport-sync built from source with AirPlay 2 and the PipeWire backend, run as a user service.
- Phone PWA (Room, EQ, Sync, Pair tabs), `selftest.sh`, `status.sh`, `restart.sh`, `update.sh`, soak and stress tests, calibration tools.
