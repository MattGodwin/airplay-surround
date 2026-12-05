# AGENTS.md — Setting up airplay-surround for a new owner

This file is for an AI coding agent (Claude Code, Codex, etc.) that has been asked to build this system on **someone else's** Raspberry Pi and speakers. Humans should read `README.md` instead.

You run on the owner's computer and do the work on the Pi over SSH. The owner only does things that need hands, eyes, ears, a login, or approval.

---

## 1. What this system is (and what is fixed)

```
Apple TV / iPhone ──AirPlay 2 (stereo)──► shairport-sync (user service, PipeWire backend)
                                              │
                                              ▼
                 PipeWire quad_sink (FL FR RL RR) + stereo→quad upmix + EQ (filter-chain)
                                              │
                 4 loopbacks ──► 4 Bluetooth speakers (A2DP, SBC mono 48 kHz, one channel each)
                                              (+ optional 5th "FC" centre/sub speaker)
```

**Fixed by design (changing these is a code change, not configuration):**
- Speaker channels are `FL FR RL RR`, plus an optional `FC`. There is no 5.1 or 7.1 layout.
- Bluetooth uses SBC only, forced to **mono, 48 kHz, fixed bitpool 17**, via a patched PipeWire SPA plugin that `install.d/20-bluetooth.sh` builds. This is what makes 4+ speakers stable.
- At most **two** Bluetooth controllers are used: `hci0` (built-in) and `hci1` (one USB dongle). Several scripts loop over exactly `hci0 hci1`.
- Everything runs as the login user's **systemd user services** (kept alive by linger), except `nqptp`, which is a system service.

**Configurable per owner** (all in git-ignored `config/*.local`, created from `config/*.example` on first install):
- `config/speakers.local`: speaker MAC addresses and which adapter each one uses.
- `config/audio.local`: AirPlay name, lip-sync offset, upmix mode, rear level, per-speaker delay and trim, EQ, stability profile, idle auto-disconnect.
- `config/web.local`: web UI port, LAN-only flag, optional PIN hash.

## 2. Supported and tested

| Item | Status |
|---|---|
| Raspberry Pi 5, Raspberry Pi OS Lite **64-bit**, Debian 13 "Trixie" base, PipeWire 1.4.x | Tested end-to-end |
| Raspberry Pi 4 | Untested; likely works (same BT chip family) |
| Raspberry Pi OS based on Bookworm (PipeWire 0.3.x) | **Not supported**: the SBC plugin patch targets PipeWire 1.4 sources |
| Pi on **Ethernet** | Strongly recommended. On Ethernet, the installer turns the on-board Wi-Fi off (it shares the radio with Bluetooth) |
| Pi on Wi-Fi only | Works, but expect more Bluetooth dropouts. The installer leaves Wi-Fi on. Prefer 5 GHz |
| 4 speakers on the built-in adapter only | **Unreliable**: 4–35 % packet loss was measured. Use a second adapter |
| 2 speakers on `hci0` + 2 on a USB dongle (`hci1`) | Tested: 0 % packet loss over long sessions |
| IKEA KALLSUP speakers | Tested; EQ presets are tuned for them |
| Other A2DP speakers | Should work if they accept SBC mono at 48 kHz (A2DP requires sinks to support this, but some cheap speakers don't). Use the `flat` EQ preset |
| Apple TV HD / 4K, iPhone, iPad, Mac as AirPlay 2 senders | Apple TV HD + iPhone tested |

Tested USB Bluetooth dongles: **ASUS USB-BT400** (Broadcom BCM20702A1; the installer fetches its firmware). A **Realtek RTL8761B** dongle (e.g. TP-Link UB500) should also work, using the `rtl8761bu` firmware from `firmware-realtek`. Use a USB **2.0** port or a short extension lead, away from USB 3 ports (USB 3 radiates 2.4 GHz noise).

## 3. Working rules

- **Every command on the Pi runs over SSH and is non-interactive:** `ssh <user>@<host> '<command>'`.
  - Never open `bluetoothctl` (interactive), `alsamixer`, `raspi-config` or other TUIs. Use `bluetoothctl --timeout 15 scan on`, `raspi-config nonint …` and the repo scripts.
  - User-service commands need `export XDG_RUNTIME_DIR=/run/user/$(id -u)`, and `export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus` for `systemctl --user`, `wpctl`, `pactl` and `pw-*`.
  - From a Windows host, strip CR characters from any script you pipe over SSH (`bash: $'\r': command not found`).
- **Long jobs** (the installer builds nqptp, shairport-sync and the SBC plugin; 10–20 min on a Pi 5) run under `tmux` or `nohup`. Poll their log with follow-up SSH commands.
- **Passwordless sudo is required.** Check with `ssh … 'sudo -n true'`. Raspberry Pi Imager's first user normally has it already. If not, ask the owner once to create `/etc/sudoers.d/010-<user>-nopasswd` containing `<user> ALL=(ALL) NOPASSWD: ALL`.
- **Ask before any reboot**, or anything that could cut network access. After a reboot, retry SSH every 10 s for up to 3 min.
- **Change the system only through the repo scripts** (`install.sh`, `install.d/NN-*.sh`, `scripts/*`). If you fix something by hand, put the fix into a script and re-run it. Scripts must stay idempotent. Back up system files to `<file>.bak` before editing them.
- **Never commit** `config/*.local`, `STATE.local.md`, keys, tokens, logs, IP addresses, hostnames or Bluetooth MAC addresses. Keep per-machine progress notes in `STATE.local.md` (git-ignored), not in `STATE.md`.
- **Group the owner's tasks** into as few sessions as possible. Give short numbered steps and one clear yes/no question per check.
- **Run `./selftest.sh` after every stage.** It prints pass/fail per item and is the definition of "working".

## 4. Ask the owner these in ONE message, then don't ask again

1. Pi hostname or IP, and the SSH username (key-based SSH should already work).
2. The AirPlay name to show (default `Surround Speakers`).
3. Speaker make and model, and how many (4, or 4 + 1 centre/sub). Also whether they run on battery or USB power.
4. Do they have a **second Bluetooth adapter** (USB dongle)? If not, recommend a TP-Link UB500 or ASUS USB-BT400 (about £10) before going further with 4 speakers.
5. Is the Pi on Ethernet?
6. Do they have a cheap USB microphone, or an iPhone for the web UI's phone-mic Auto-Sync? (This is optional; without either, calibration is done by ear.)
7. Will they work from their own fork of this repo? (Recommended, so their changes are versioned.)

## 5. Setup procedure

### Stage A — Preflight (no owner involvement)
```bash
ssh $PI 'cat /etc/os-release | head -3; uname -r; free -h | head -2; vcgencmd get_throttled; sudo -n true && echo SUDO_OK; hciconfig -a 2>/dev/null | grep -E "^hci|BD Address"; lsusb; ip route get 1.1.1.1'
```
- `throttled` must be `0x0`. Anything else means a power-supply problem: tell the owner.
- The OS must be the 64-bit Trixie-based release (see §2). If it's Bookworm, stop and ask the owner to re-flash.
- Note which interface carries the default route (Ethernet or Wi-Fi) and whether `hci1` exists.

### Stage B — Get the repo onto the Pi and install
```bash
ssh $PI 'sudo apt-get update -qq && sudo apt-get install -y -qq git && git clone <repo-url> ~/airplay-surround'
ssh $PI 'cd ~/airplay-surround && cp -n config/audio.example config/audio.local && sed -i "s/^AIRPLAY_NAME=.*/AIRPLAY_NAME=\"<name>\"/" config/audio.local'
ssh $PI 'cd ~/airplay-surround && nohup ./install.sh > ~/install.log 2>&1 &'
ssh $PI 'tail -n 30 ~/install.log'     # poll until "post-install self-test" appears
```
- For a private repo, use a read-only deploy key generated on the Pi. Show the owner the public key and where to add it (repo → Settings → Deploy keys). Never ask for a token or password in chat.
- `install.sh` runs `install.d/10…60` in order. You can re-run a single stage with `./install.sh 20` or start from one with `./install.sh --from 40`.
- **Speaker self-test failures are expected at this point**, because no speakers are paired yet.
- If `20-bluetooth.sh` fails with `Unexpected a2dp-codec-sbc.c …`, the installed PipeWire version doesn't match the patch. See §7.
- `dtoverlay=disable-wifi` only fully takes effect after a reboot. Ask before rebooting.

### Stage C — Pair the speakers (one session with the owner)
Pair **one speaker at a time**, from the Pi side. Two ways:
- **Web UI (easiest for the owner):** `http://<host>.local:8080` → **Pair** tab → choose the slot → Scan → tap the speaker. It plays a chime on that speaker.
- **CLI:** `ssh $PI 'cd ~/airplay-surround && ./scripts/pair-speaker.sh FL 15'` (this scans for 15 s). Use `--mac <MAC> FL [hci0|hci1]` if you already know the MAC.

Steps for the owner:
1. Factory-reset each speaker and put it in pairing mode. For KALLSUP: hold the System button for ~3 s until it chimes and the LED blinks red, then wait for the LED to breathe white. If that doesn't work, try the other button.
2. After each pairing, the Pi plays a tone on that speaker only. The owner sticks on a label (FL / FR / RL / RR) and confirms.

**Adapter split** (with a second adapter): `FL` + `FR` on `hci0`, `RL` + `RR` (+ `FC`) on `hci1`. `pair-speaker.sh` picks `hci1` automatically for rear and centre slots when it exists. Check `SPEAKER_*_ADAPTER` in `config/speakers.local` afterwards.

Then apply the config and run the 4-channel check:
```bash
ssh $PI 'cd ~/airplay-surround && ./scripts/apply-audio.sh --all && ./selftest.sh'
ssh $PI 'export XDG_RUNTIME_DIR=/run/user/$(id -u); speaker-test -D pipewire -c 4 -t wav -l 1'
```
Ask: "Did each voice come from the matching labelled speaker?"

### Stage D — Stability check
```bash
ssh $PI 'cd ~/airplay-surround && ./scripts/bt-stress-test.sh 120'
```
Watch `journalctl --user -f`, `pw-top -b -n 5` (the ERR column should stay 0) and `dmesg | grep -i hci`. Ask the owner once: "Any crackles or dropouts?" If yes, see §7 before moving on.

### Stage E — AirPlay
`./selftest.sh` checks that the AirPlay name is advertised (`avahi-browse -rt _raop._tcp`). Have the owner AirPlay music from an iPhone (Control Centre → AirPlay → `<name>`) and confirm all 4 speakers play.

### Stage F — Tuning
1. **Start from the recommended values** (§6) for the owner's speaker model, written into `config/audio.local`. Or let the owner pick an EQ preset in the web UI's EQ tab.
2. **Speaker alignment**, best method first:
   - Phone-mic **Auto-Sync** in the web UI over HTTPS (`https://<host>.local:8443`; the owner accepts the self-signed cert, then sits in the listening seat).
   - A USB mic: `python3 scripts/calibrate-mic.py --apply`.
   - By ear: `./scripts/calibrate-clicks.sh all 15`, then `fl-rl 15` and similar.
3. **Lip-sync** on the Apple TV: the owner selects the Pi as audio output, plays a clip with clear speech and says early, late or in sync. Adjust `LIPSYNC_OFFSET_MS` in 20–50 ms steps (web UI → Sync tab) until it's right. Starting value is `-200`.

### Stage G — Reliability
- Ask to reboot, then confirm `./selftest.sh` passes with no manual action.
- Run a 30-min soak: `./scripts/soak-test.sh 30` while the owner AirPlays something. Report dropouts, xruns, temperature (`vcgencmd measure_temp`) and memory.

### Done when
- `./selftest.sh` reports 0 failures after a cold reboot.
- The owner confirms 4-speaker playback from the Apple TV with acceptable lip-sync.
- The owner knows the web UI URL (suggest Add to Home Screen) and has a copy of their `config/*.local` files (`scp` them off the Pi; they are the backup).

## 6. Recommended starting values

**IKEA KALLSUP (4 × mono cubes, quad 4.0)**, set in `config/audio.local`:
```bash
UPMIX_MODE="cinema_3d"          # phantom centre up front, decorrelated rear ambience
UPMIX_REAR_DELAY_MS="0"
REAR_PRESET="custom"
REAR_GAIN_DB="-3.0"             # below about -6 dB, KALLSUP amps auto-mute on quiet scenes (rears "drop out")
EQ_ENABLED="1"
EQ_PRESET="kallsup_cinema"      # the band values below are what this preset means; scripts read the EQ_* values
EQ_HPF_ENABLED="1"
EQ_HPF_HZ="90"
EQ_PREAMP_DB="-3.0"
EQ_BAND_160_DB="3.0"
EQ_BAND_350_DB="2.0"
EQ_BAND_1000_DB="-1.5"
EQ_BAND_3200_DB="-5.0"
EQ_BAND_8000_DB="3.0"
STABILITY_PROFILE="balanced"    # locked 512-sample quantum
PW_CLOCK_QUANTUM="512"
PW_CLOCK_MIN_QUANTUM="512"
PW_CLOCK_MAX_QUANTUM="512"
LIPSYNC_OFFSET_MS="-200"        # then tune by ear on the Apple TV
IDLE_DISCONNECT_MIN="5"         # 0 = never; see the chime note in §7
```
Apply with `./scripts/apply-audio.sh --all`. (Choosing a preset in the web UI's EQ tab writes these same `EQ_*` values for you.) With a USB dongle on the rears, the fronts typically need about **+12 ms** (`DELAY_FL_MS`, `DELAY_FR_MS`) to match. Measure rather than assume.

**Other speakers:** start with `EQ_PRESET="flat"` and `REAR_GAIN_DB="0.0"`, then let the owner adjust by ear.

## 7. Troubleshooting (lessons from the reference build)

| Symptom | Cause | Fix |
|---|---|---|
| Dropouts with 4 speakers on one adapter | Not enough airtime on one radio | Add a second adapter and split 2 + 2 |
| Rears drop out after a reboot | The USB adapter came up with SNIFF power-saving or as a scatternet (speaker-initiated connection) | Handled by `scripts/bt-adapter-tune.sh` and the scatternet self-healer in `bt-reconnect.sh`. Check `hciconfig hci1` shows `Link policy: NONE` and `hcitool -i hci1 con` shows `< ACL` (Pi-initiated) for every speaker |
| Rears go quiet in quiet scenes | Speaker amp auto-mute below a threshold | Raise `REAR_GAIN_DB` (KALLSUP: no lower than about -6 dB) |
| Slow rear lag creep or periodic glitches over long sessions | PipeWire's adaptive bitpool lowering SBC quality | The patched plugin locks bitpool 17. Check `/usr/local/lib/airplay-surround-spa/.pw-version` contains `mono17-fixed-48k-2dh3` |
| `20-bluetooth.sh`: `Unexpected a2dp-codec-sbc.c …` | Installed PipeWire version differs from the patched one | Read the PipeWire source for that version and update the Python patch in `20-bluetooth.sh` so it matches. Don't remove the patch: stock PipeWire registers only one SBC endpoint per adapter, which blocks multiple SBC-only speakers |
| Several "Surround Speakers" entries on the Apple TV | Stale tvOS cache after identity or interface changes | The ID is already pinned to the NIC MAC. Restart `shairport-sync` and the Apple TV (Settings → System → Restart) |
| A streaming app won't play over AirPlay | It's sending Dolby or multichannel | Apple TV → Settings → Video and Audio → Audio Format → Change Format → Stereo |
| Loud chime when speakers disconnect | Built into the speaker firmware at fixed volume; it ignores AVRCP volume | Can't be fixed in software. Set `IDLE_DISCONNECT_MIN=0` (stays connected; drains battery in about 16–24 h on KALLSUP) or run speakers on USB power |
| `btmgmt` hangs under systemd | It needs a TTY | Don't use `btmgmt` in services; use `hciconfig`, `busctl` or `bluetoothctl` |

## 8. Repo map

| Path | Purpose |
|---|---|
| `install.sh`, `install.d/NN-*.sh` | Idempotent installer: 10 base packages + linger, 15 UFW firewall, 20 Bluetooth/WirePlumber + SBC plugin, 30 PipeWire surround, 40 nqptp + shairport-sync (built from source if the package lacks AirPlay 2), 50 web UI, 60 reliability |
| `scripts/apply-audio.sh` | Renders all PipeWire, filter-chain and shairport-sync config from `config/*.local`. Run it after editing config |
| `scripts/pair-speaker.sh`, `identify-speaker.sh` | Pair or connect a speaker; play an identification tone |
| `scripts/bt-reconnect.sh` (+ timer) | Reconnects dropped speakers, re-applies RF tuning, idle auto-disconnect |
| `scripts/bt-adapter-tune.sh` | Per-adapter link policy, supervision timeout, AFH split, USB autosuspend off |
| `scripts/power.sh`, `shairport-hook.sh` | Standby/wake; AirPlay start wakes the speakers |
| `scripts/calibrate-mic.py`, `calibrate-clicks.sh`, `sync-tools.py` | Alignment and lip-sync calibration |
| `web/` | Phone settings PWA (`server.py` + `backend.py`, stdlib only), ports 8080 HTTP and 8443 HTTPS |
| `selftest.sh`, `status.sh`, `restart.sh`, `update.sh` | Health check, overview, restart, safe manual update |
| `tests/` | `python3 -m unittest discover -s tests` (runs anywhere; mocks the Pi) |
| `systemd/user/` | User service and timer units |

Firewall (UFW) opens: 22/tcp; 8080 and 8443/tcp from private ranges only; 5353/udp mDNS; 319–320/udp nqptp; 3689, 5000, 7000/tcp; 6000–6009/udp; 32768–60999 tcp+udp (AirPlay 2 ephemeral).
