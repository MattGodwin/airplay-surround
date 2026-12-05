# STATE — project status

This file records the state of the **project**, so it must not contain anything machine- or person-specific. Agents keep per-installation progress (hostnames, IPs, MAC addresses, what's waiting on the owner) in **`STATE.local.md`**, which is git-ignored. Create it from the template at the bottom of this file.

On resuming work: read `AGENTS.md`, this file, `STATE.local.md` (if present) and `git log --oneline -20`, then run `./selftest.sh` on the Pi.

## Verified on the reference build
- Raspberry Pi 5, Raspberry Pi OS Lite 64-bit (Debian 13 "Trixie"), PipeWire 1.4.2, shairport-sync 5.x (AirPlay 2, native PipeWire backend), nqptp.
- 4 × IKEA KALLSUP: `FL` + `FR` on the built-in adapter (`hci0`), `RL` + `RR` on an ASUS USB-BT400 (`hci1`). 0 % packet loss over 70+ min sessions; `selftest.sh` 29/29 passed.
- Apple TV HD and iPhone over AirPlay 2, with Apple TV lip-sync compensation.
- Phone web UI: EQ presets and custom profiles, rear level, lip-sync, per-speaker delay and trim, phone-mic Auto-Sync, pairing, standby and auto-disconnect.

## Not yet verified
- A clean install from scratch on a second Pi (`install.sh` has only been run incrementally on the reference Pi).
- Bluetooth dongles other than the ASUS USB-BT400 (e.g. Realtek RTL8761B / TP-Link UB500).
- Speakers other than IKEA KALLSUP.
- Fewer than 4 speakers.
- Raspberry Pi 4.

## Known open items
- The `20-bluetooth.sh` SBC plugin patch is tied to PipeWire 1.4.x source and fails loudly on other versions (by design).
- The optional 5th `FC` (centre/sub) channel is still supported in code but is unused on the reference build.

---

## `STATE.local.md` template
```markdown
# STATE (local, never committed)
- Pi: <user>@<host> (<IP>), OS <…>, throttled=<…>
- Adapters: hci0 = <chip>, hci1 = <dongle or none>
- Speakers: FL=<MAC>@hciN, FR=…, RL=…, RR=…
- Current stage (AGENTS.md §5): <A–G>
- Done: …
- Waiting on owner: …
- Decisions: …
```
