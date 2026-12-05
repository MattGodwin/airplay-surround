# AirPlay Surround

Turn a **Raspberry Pi 5** into an **AirPlay 2** receiver that upmixes stereo into **4.0 quad surround** and plays each channel on its own **Bluetooth speaker**. Built and tuned around 4 × IKEA KALLSUP, but any A2DP speaker should work.

The Apple TV keeps lip-sync automatically, because it delays its video to match the AirPlay latency. An iPhone, iPad or Mac can AirPlay music to it too. A phone-friendly web page handles volume, EQ, rear level, lip-sync, speaker delays and pairing.

```text
Apple TV / iPhone ──AirPlay 2 (stereo)──► shairport-sync ──► PipeWire quad_sink + upmix + EQ
                                                                   │
                                     4 × Bluetooth (SBC mono, one channel each) ──► FL FR RL RR
```

---

## What you need

| Item | Notes |
|---|---|
| Raspberry Pi 5 + official PSU | Pi 4 untested |
| microSD card with **Raspberry Pi OS Lite (64-bit)**, the current Debian 13 "Trixie" release | The Bookworm-based release is **not** supported (its PipeWire is too old for the Bluetooth codec patch) |
| Ethernet cable to the router | Strongly recommended: the Pi then turns its Wi-Fi off so Bluetooth gets the radio to itself |
| 4 Bluetooth speakers | Tested with IKEA KALLSUP. Each one carries a single channel |
| **A USB Bluetooth dongle** (e.g. TP-Link UB500 or ASUS USB-BT400, about £10) | The built-in radio can't reliably drive 4 speakers on its own. Fronts go on the built-in radio, rears on the dongle. Use a USB 2.0 (black) port or a short extension lead |
| Optional: a USB mic or an iPhone | For automatic speaker alignment. Without one, you align by ear with a click track |

## Setting it up

### Option 1: let an AI coding agent do it (recommended)
1. Flash the SD card with Raspberry Pi Imager. In OS customisation, set a hostname and username, enable SSH with **public-key** authentication, and set your locale. Plug the Pi into Ethernet and power it on.
2. Fork or clone this repo on your computer, open it in your coding agent (Claude Code, Codex, …) and say:
   > Set up this system on my Raspberry Pi by following AGENTS.md.
3. The agent asks a few questions in one go, does the install over SSH, then walks you through the parts that need you: putting speakers in pairing mode, labelling them, listening checks, and approving a reboot.

[`AGENTS.md`](AGENTS.md) holds the full playbook: supported hardware, procedure, recommended settings and troubleshooting.

### Option 2: by hand
```bash
# on the Pi
sudo apt-get update && sudo apt-get install -y git
git clone <this-repo-url> ~/airplay-surround
cd ~/airplay-surround
./install.sh                         # 10–20 min; builds nqptp, shairport-sync and a patched Bluetooth codec
./scripts/pair-speaker.sh FL 15      # repeat for FR, RL, RR: one speaker in pairing mode at a time
./scripts/apply-audio.sh --all
./selftest.sh
```
Then open the web page (below) to tune it. Recommended starting values for KALLSUP are in [`AGENTS.md` §6](AGENTS.md#6-recommended-starting-values).

Your settings live in `config/speakers.local`, `config/audio.local` and `config/web.local`. They're created from the `*.example` templates and never committed. **Back them up**: they're all you need to restore.

---

## Using it

- **Apple TV:** hold the TV button → AirPlay audio icon → choose **Surround Speakers** (or your name). Or go to *Settings → Video and Audio → Audio Output*.
- **iPhone / iPad:** Control Centre → AirPlay → **Surround Speakers**.
- **If a streaming app won't play:** Apple TV → *Settings → Video and Audio → Audio Format → Change Format → Stereo*.

### Settings page
`http://<pi-hostname>.local:8080` (for phone-mic Auto-Sync, use `https://<pi-hostname>.local:8443` and accept the self-signed certificate). Add it to your home screen from Safari's Share menu.

| Tab | What's there |
|---|---|
| **Room** | Master volume and mute, rear level, room layout |
| **EQ** | Presets (KALLSUP Cinema, Clear Dialogue, Hi-Fi Music, Late Night, Flat, …), your own saved profiles, high-pass filter, 5-band EQ |
| **Sync** | Lip-sync offset (±300 ms), per-speaker delay and level, upmix mode, Bluetooth stability profile, Phone-Mic Auto-Sync |
| **Pair** | Scan, pair, replace or forget speakers; beep each one; reconnect; restart audio; auto-disconnect timer; reboot |

Optional PIN: `python3 ~/airplay-surround/web/server.py --set-pin` (and `--clear-pin`). The page only answers requests from your local network.

### Commands (on the Pi)
```bash
~/airplay-surround/status.sh      # overview: speakers, AirPlay, services
~/airplay-surround/selftest.sh    # pass/fail health check
~/airplay-surround/restart.sh     # re-render config and restart the audio stack
~/airplay-surround/update.sh      # apt upgrade, then self-test (automatic upgrades are off on purpose)
```

### Replacing a speaker
Web page → **Pair** → choose the slot → **Replace**. Then factory-reset the new speaker (KALLSUP: hold the System button about 3 s until it chimes and blinks red; the LED then breathes white), scan, and tap it. From SSH, run `./scripts/pair-speaker.sh RL 15`.

### Restoring on a fresh Pi
Flash the SD card, clone the repo, copy your three `config/*.local` files back into `config/`, run `./install.sh`, then re-pair the speakers. Pairing keys belong to the Bluetooth adapter, so speakers must be re-paired even with the same MACs.

---

## How the speakers behave (IKEA KALLSUP)

- **While connected**, the speakers stay on and the Pi keeps the stream open, so there's no warm-up delay or dropped first second.
- **After 5 minutes of silence** (adjustable, or Off, in the Pair tab), the Pi disconnects them so battery speakers can power down. On battery, KALLSUP switches itself off about 20 minutes after disconnecting.
- **Pressing play on AirPlay** reconnects any speaker that's still on. A speaker that has powered itself off needs its button pressed.
- **The disconnect and power-off chimes** are built into the speaker firmware at full volume. Software can't silence them. If they disturb you, set auto-disconnect to **Off**: connected-and-silent lasts about 16–24 h on a full KALLSUP battery. Or run the speakers on USB power, where they never auto-off.
- **Very quiet rear signals** can trip the speaker's amp auto-mute. Keep the rear level at -6 dB or higher (-3 dB recommended).

## Known limitations

- **Upmixed stereo, not true 5.1.** AirPlay 2 only delivers stereo PCM to third-party receivers, so the rears are synthesised.
- **Bluetooth is the weak link.** Keep the Pi in line of sight of the speakers, use two adapters, and keep the Pi off 2.4 GHz Wi-Fi.
- **Total latency is about 0.2 s.** That's fine for video (the Apple TV compensates) but not for games.
- **The Bluetooth codec is fixed at SBC mono 48 kHz.** That suits mono speakers; a stereo speaker would only get one channel.

**Best next upgrade:** a wired powered subwoofer on a USB DAC. It has zero Bluetooth latency and gets a proper LFE crossover in PipeWire.

## Credits

[shairport-sync](https://github.com/mikebrady/shairport-sync) and [nqptp](https://github.com/mikebrady/nqptp) by Mike Brady, [PipeWire](https://pipewire.org), [WirePlumber](https://gitlab.freedesktop.org/pipewire/wireplumber) and [BlueZ](https://www.bluez.org). The project's own code is MIT licensed (see `LICENSE`).
