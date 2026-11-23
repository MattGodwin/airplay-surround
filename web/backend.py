"""Hardware/PipeWire/BlueZ/config backend for the airplay-surround phone settings UI.

Separated from HTTP handling in server.py so all config parsing, validation, EQ presets,
Bluetooth pairing helpers, and live command execution can be tested cleanly without a Pi.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import importlib.util
import ipaddress
import json
import os
import pathlib
import re
import secrets
import socket
import subprocess
import sys
import threading
import time
from typing import Any, Callable, Dict, List, Optional, Tuple

CHANNELS = ("FL", "FR", "FC", "RL", "RR")
FC_MODES = ("center_sub", "sub_only", "center_only")
DEMO_DURATION_S = 85
DEMO_SEGMENTS = [
    (0, 10, "Corner chimes"),
    (10, 26, "Front vs Quad"),
    (26, 46, "360° panner"),
    (46, 53, "Sync clicks"),
    (53, 85, "Stereo upmix"),
]
REAR_PRESETS = ("quiet", "medium", "loud", "custom")
REAR_PRESET_DB = {"quiet": -6.0, "medium": 0.0, "loud": 4.0}
UPMIX_MODES = ("cinema_3d", "psd", "filter-chain")

# Curated EQ profiles grounded in IKEA KALLSUP acoustics:
#   - 1.8" (45 mm) 3W full-range mono driver in a 70 mm sealed plastic cube
#   - Steep bass roll-off below ~140 Hz (no sub-bass / no passive radiator)
#   - Bright, forward, occasionally harsh high-mids (~2.5-4 kHz) per RTINGS measurements
#   - Protective 2nd-order Butterworth high-pass prevents LFE excursion distortion
EQ_BAND_DEFS = [
    {"key": "160", "freq": 160, "q": 1.1, "type": "peaking", "label": "Upper Bass", "short": "160 Hz"},
    {"key": "350", "freq": 350, "q": 1.1, "type": "peaking", "label": "Warmth", "short": "350 Hz"},
    {"key": "1000", "freq": 1000, "q": 1.2, "type": "peaking", "label": "Boxiness", "short": "1 kHz"},
    {"key": "3200", "freq": 3200, "q": 1.15, "type": "peaking", "label": "De-Harsh", "short": "3.2 kHz"},
    {"key": "8000", "freq": 8000, "q": 0.707, "type": "highshelf", "label": "Air", "short": "8 kHz"},
]

EQ_PRESETS: Dict[str, Dict[str, Any]] = {
    "kallsup_cinema": {
        "name": "KALLSUP Cinema",
        "tag": "Recommended",
        "description": "24 dB/oct LR4 crossover hands bass cleanly to Boom 2, scoops the KALLSUP cube's boxy 1 kHz & harsh 3.2 kHz shout (-5 dB), warms lower mids, and restores crisp 8 kHz air.",
        "hpf_enabled": True,
        "hpf_hz": 105,
        "preamp_db": -3.0,
        "bands": {"160": 1.5, "350": 1.5, "1000": -2.0, "3200": -5.0, "8000": 3.0},
    },
    "kallsup_music": {
        "name": "Hi-Fi Music",
        "tag": "Smooth & Wide",
        "description": "Deep 3.2 kHz de-harshing (-5.5 dB) with warm 160-350 Hz body and open +3.5 dB treble sparkle so KALLSUP cubes disappear into a lush, fatigue-free stereo & surround stage.",
        "hpf_enabled": True,
        "hpf_hz": 95,
        "preamp_db": -3.5,
        "bands": {"160": 2.5, "350": 2.0, "1000": -2.5, "3200": -5.5, "8000": 3.5},
    },
    "kallsup_dialogue": {
        "name": "Clear Dialogue",
        "tag": "TV & Speech",
        "description": "Tighter 120 Hz HPF with focused 1 kHz speech lift, controlled 3.2 kHz sibilance, and clean vocal articulation.",
        "hpf_enabled": True,
        "hpf_hz": 120,
        "preamp_db": -1.5,
        "bands": {"160": 0.0, "350": -1.0, "1000": 1.5, "3200": -3.0, "8000": 1.5},
    },
    "kallsup_night": {
        "name": "Late Night",
        "tag": "Warm & Soft",
        "description": "Gentle 135 Hz bass roll-off with deep -6 dB upper-mid smoothing and relaxed treble for zero-fatigue evening listening.",
        "hpf_enabled": True,
        "hpf_hz": 135,
        "preamp_db": -1.5,
        "bands": {"160": -1.5, "350": 1.5, "1000": -2.0, "3200": -6.0, "8000": -1.5},
    },
    "kallsup_sub_ready": {
        "name": "Boom 2 Satellite",
        "tag": "Reference",
        "description": "Neutral satellite curve tuned to match Soundcore Boom 2's LR4 crossover: clean lower-mid body, -4.5 dB de-harsh scoop, and +2.5 dB top-end air.",
        "hpf_enabled": True,
        "hpf_hz": 130,
        "preamp_db": -2.5,
        "bands": {"160": 0.0, "350": 1.0, "1000": -1.5, "3200": -4.5, "8000": 2.5},
    },
    "flat": {
        "name": "Flat (Raw)",
        "tag": "A/B Reference",
        "description": "No tonal shaping — raw KALLSUP driver sound for instant live A/B comparison.",
        "hpf_enabled": False,
        "hpf_hz": 100,
        "preamp_db": 0.0,
        "bands": {"160": 0.0, "350": 0.0, "1000": 0.0, "3200": 0.0, "8000": 0.0},
    },
}

STABILITY_PROFILES: Dict[str, Dict[str, Any]] = {
    "low_latency": {
        "name": "Low Latency",
        "description": "512-sample quantum / 1024 headroom — snappy response on clean 2.4 GHz spectrum.",
        "quantum": 512,
        "min_quantum": 256,
        "max_quantum": 1024,
        "headroom": 1024,
    },
    "balanced": {
        "name": "Balanced",
        "description": "1024-sample quantum / 2048 headroom — recommended default for 4 simultaneous SBC streams.",
        "quantum": 1024,
        "min_quantum": 512,
        "max_quantum": 2048,
        "headroom": 2048,
    },
    "high_stability": {
        "name": "High Stability",
        "description": "2048-sample quantum / 4096 headroom — maximum anti-dropout buffering for congested Wi-Fi rooms.",
        "quantum": 2048,
        "min_quantum": 1024,
        "max_quantum": 4096,
        "headroom": 4096,
    },
}

KV_LINE_RE = re.compile(r'^\s*([A-Z0-9_]+)\s*=\s*(?:"([^"]*)"|\'([^\']*)\'|([^\s#]*))')
MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")
BT_DEVICE_LINE_RE = re.compile(r"^Device\s+((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})\s*(.*)$")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")


def summarize_error(out: str, err: str, fallback: str) -> str:
    """Strip ANSI codes and return the most relevant concise error line for mobile display."""
    combined = ANSI_RE.sub("", f"{err}\n{out}")
    lines = [ln.strip() for ln in combined.splitlines() if ln.strip()]
    for ln in reversed(lines):
        low = ln.lower()
        if any(tok in low for tok in ("failed", "error", "[err", "unavailable", "denied", "not available", "timeout")):
            return ln[:180]
    return (lines[-1][:180] if lines else fallback)


def parse_shell_kv(path: pathlib.Path) -> Dict[str, str]:
    """Parse simple KEY="VALUE" shell config files."""
    data: Dict[str, str] = {}
    if not path.exists():
        return data
    for line in path.read_text(encoding="utf-8").splitlines():
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        m = KV_LINE_RE.match(line)
        if m:
            val = m.group(2) if m.group(2) is not None else (
                m.group(3) if m.group(3) is not None else (m.group(4) or "")
            )
            data[m.group(1)] = val
    return data


def update_shell_kv(path: pathlib.Path, updates: Dict[str, str], template: Optional[pathlib.Path] = None) -> None:
    """Atomically update keys in a shell KEY="VALUE" config file while preserving comments."""
    if not path.exists() and template and template.exists():
        text = template.read_text(encoding="utf-8")
    elif path.exists():
        text = path.read_text(encoding="utf-8")
    else:
        text = ""

    for key, raw_val in updates.items():
        safe_val = str(raw_val).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")
        pattern = re.compile(rf"^{re.escape(key)}=.*$", re.M)
        replacement = f'{key}="{safe_val}"'
        if pattern.search(text):
            text = pattern.sub(lambda _m, r=replacement: r, text, count=1)
        else:
            if text and not text.endswith("\n"):
                text += "\n"
            text += replacement + "\n"

    tmp_path = path.with_suffix(path.suffix + ".tmp")
    tmp_path.write_text(text, encoding="utf-8")
    tmp_path.replace(path)


def is_lan_ip(addr: str) -> bool:
    """Return True if IP address is loopback, private (RFC1918 / ULA), or link-local."""
    try:
        clean = addr.split("%", 1)[0]
        ip = ipaddress.ip_address(clean)
        if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
            ip = ip.ipv4_mapped
        return bool(ip.is_private or ip.is_loopback or ip.is_link_local)
    except ValueError:
        return False


def hash_pin(pin: str, salt: Optional[bytes] = None) -> str:
    """Hash a numeric/alphanumeric PIN with PBKDF2-SHA256."""
    salt_bytes = salt if salt is not None else secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha256", pin.encode("utf-8"), salt_bytes, 120_000)
    return f"pbkdf2_sha256$120000${salt_bytes.hex()}${digest.hex()}"


def verify_pin(pin: str, stored_hash: str) -> bool:
    """Constant-time verification of a PIN against a stored PBKDF2 hash."""
    if not stored_hash:
        return True
    parts = stored_hash.split("$")
    if len(parts) != 4 or parts[0] != "pbkdf2_sha256":
        return False
    try:
        iterations = int(parts[1])
        salt = bytes.fromhex(parts[2])
        expected = bytes.fromhex(parts[3])
    except ValueError:
        return False
    actual = hashlib.pbkdf2_hmac("sha256", pin.encode("utf-8"), salt, iterations)
    return hmac.compare_digest(actual, expected)


CommandRunner = Callable[[List[str]], Tuple[int, str, str]]


def default_command_runner(cmd: List[str], timeout: int = 20) -> Tuple[int, str, str]:
    env = os.environ.copy()
    if hasattr(os, "getuid"):
        uid = os.getuid()
        env.setdefault("XDG_RUNTIME_DIR", f"/run/user/{uid}")
        env.setdefault("DBUS_SESSION_BUS_ADDRESS", f"unix:path=/run/user/{uid}/bus")
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=env,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except FileNotFoundError:
        return 127, "", f"command not found: {cmd[0]}"
    except subprocess.TimeoutExpired:
        return 124, "", f"command timed out: {' '.join(cmd)}"


class SurroundBackend:
    """Manages reading/writing config/*.local and querying/controlling the Pi audio stack."""

    def __init__(
        self,
        repo_dir: pathlib.Path,
        runner: Optional[CommandRunner] = None,
        runtime_dir: Optional[pathlib.Path] = None,
    ) -> None:
        self.repo_dir = repo_dir
        self.config_dir = repo_dir / "config"
        self._is_default_runner = runner is None
        self.runner: CommandRunner = runner or default_command_runner
        if runtime_dir is not None:
            self.runtime_dir = runtime_dir
        elif hasattr(os, "getuid"):
            self.runtime_dir = pathlib.Path(f"/run/user/{os.getuid()}/airplay-surround")
        else:
            self.runtime_dir = repo_dir / ".runtime"
        self._lock = threading.Lock()
        self._apply_lock = threading.Lock()
        self._bt_cache_ts: float = 0.0
        self._bt_cache_devices: List[Dict[str, Any]] = []
        state_home = pathlib.Path(os.environ.get("XDG_STATE_HOME") or (pathlib.Path.home() / ".local" / "state"))
        self.power_state_file = (
            (runtime_dir / "power.state") if runtime_dir is not None else (state_home / "airplay-surround" / "power.state")
        )

    def invalidate_bt_cache(self) -> None:
        self._bt_cache_ts = 0.0

    def get_power_status(self) -> Dict[str, Any]:
        """Return persistent power state ('on' | 'standby') and any active transition phase."""
        persisted = "on"
        try:
            if self.power_state_file.is_file():
                val = self.power_state_file.read_text(encoding="utf-8").strip().lower()
                if val == "standby":
                    persisted = "standby"
        except Exception:
            pass
        phase_file = self.runtime_dir / "power-phase.json"
        if phase_file.is_file():
            try:
                data = json.loads(phase_file.read_text(encoding="utf-8"))
                age = time.time() - float(data.get("updated_at", 0))
                st = str(data.get("state", persisted))
                # If a transition phase is recent (< 45s), report live progress; otherwise settle to persisted state
                if age < 45.0 and st in ("waking", "standby", "shutdown", "rebooting", "on"):
                    if st in ("on", "standby"):
                        st = persisted
                    return {
                        "state": st,
                        "phase": str(data.get("phase", "ready")),
                        "progress": int(data.get("progress", 100)),
                        "detail": str(data.get("detail", "")),
                    }
            except Exception:
                pass
        return {
            "state": persisted,
            "phase": "idle" if persisted == "standby" else "ready",
            "progress": 100,
            "detail": "System off — speakers disconnected" if persisted == "standby" else "System on",
        }

    def is_standby(self) -> bool:
        return self.get_power_status().get("state") == "standby"

    def set_power(self, mode: str) -> Dict[str, Any]:
        """Trigger standby, wake ('on'), shutdown, or reboot asynchronously via scripts/power.sh."""
        m = mode.strip().lower()
        if m not in ("standby", "on", "shutdown", "reboot"):
            raise ValueError("power mode must be one of standby, on, shutdown, reboot")
        self.invalidate_bt_cache()
        power_script = str(self.repo_dir / "scripts" / "power.sh")

        # Update persistent state immediately so UI polling sees the intended transition without lag
        try:
            self.power_state_file.parent.mkdir(parents=True, exist_ok=True)
            if m in ("standby", "shutdown"):
                self.power_state_file.write_text("standby\n", encoding="utf-8")
            elif m == "on":
                self.power_state_file.write_text("on\n", encoding="utf-8")
        except Exception:
            pass

        initial_state = {"standby": "standby", "on": "waking", "shutdown": "shutdown", "reboot": "rebooting"}[m]
        initial_detail = {
            "standby": "Turning off — disconnecting speakers...",
            "on": "Turning on — waking Bluetooth & speakers...",
            "shutdown": "Shutting down Raspberry Pi — safe to unplug in ~15 s",
            "reboot": "Rebooting Raspberry Pi...",
        }[m]
        try:
            self.runtime_dir.mkdir(parents=True, exist_ok=True)
            (self.runtime_dir / "power-phase.json").write_text(
                json.dumps({"state": initial_state, "phase": "starting", "progress": 10, "detail": initial_detail, "updated_at": time.time()}),
                encoding="utf-8",
            )
        except Exception:
            pass

        if self._is_default_runner:
            subprocess.Popen(
                [power_script, m],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            return {"ok": True, "mode": m, "power": self.get_power_status()}
        rc, out, err = self.runner([power_script, m])
        return {"ok": rc == 0, "mode": m, "output": (out + err).strip(), "power": self.get_power_status()}

    def _read_config(self, name: str) -> Dict[str, str]:
        base = parse_shell_kv(self.config_dir / f"{name}.example")
        local = parse_shell_kv(self.config_dir / f"{name}.local")
        base.update(local)
        return base

    def get_web_config(self) -> Dict[str, str]:
        return self._read_config("web")

    def get_audio_settings(self) -> Dict[str, Any]:
        cfg = self._read_config("audio")
        rear_preset = cfg.get("REAR_PRESET", "medium")
        rear_gain_db = round(
            float(cfg.get("REAR_GAIN_DB", str(REAR_PRESET_DB.get(rear_preset, 0.0)))),
            1,
        )
        return {
            "airplay_name": cfg.get("AIRPLAY_NAME", "Surround Speakers"),
            "shairport_backend": cfg.get("SHAIRPORT_BACKEND", "pw"),
            "master_volume": int(float(cfg.get("MASTER_VOLUME_PCT", "75"))),
            "master_muted": cfg.get("MASTER_MUTED", "0") == "1",
            "rear_preset": rear_preset,
            "rear_gain_db": rear_gain_db,
            "lipsync_offset_ms": int(float(cfg.get("LIPSYNC_OFFSET_MS", "-200"))),
            "upmix_mode": cfg.get("UPMIX_MODE", "psd"),
            "upmix_rear_delay_ms": int(float(cfg.get("UPMIX_REAR_DELAY_MS", "15"))),
            "fc_mode": cfg.get("FC_MODE", "center_sub"),
            "fc_crossover_hz": int(float(cfg.get("FC_CROSSOVER_HZ", "130"))),
            "fc_sub_db": round(float(cfg.get("FC_SUB_DB", "2.0")), 1),
            "fc_center_db": round(float(cfg.get("FC_CENTER_DB", "-5.0")), 1),
            "stability_profile": cfg.get("STABILITY_PROFILE", "balanced"),
            "eq": {
                "enabled": cfg.get("EQ_ENABLED", "1") == "1",
                "auto_boom": cfg.get("EQ_AUTO_BOOM", "1") == "1",
                "preset": cfg.get("EQ_PRESET", "kallsup_cinema"),
                "hpf_enabled": cfg.get("EQ_HPF_ENABLED", "1") == "1",
                "hpf_hz": int(float(cfg.get("EQ_HPF_HZ", "105"))),
                "preamp_db": round(float(cfg.get("EQ_PREAMP_DB", "-3.5")), 1),
                "bands": {
                    b["key"]: round(float(cfg.get(f"EQ_BAND_{b['key']}_DB", "0.0")), 1)
                    for b in EQ_BAND_DEFS
                },
            },
            "room": {
                "width_m": round(float(cfg.get("ROOM_WIDTH_M", "3.6")), 1),
                "length_m": round(float(cfg.get("ROOM_LENGTH_M", "4.2")), 1),
                "seat_depth_pct": int(float(cfg.get("SEAT_DEPTH_PCT", "58"))),
            },
            "speakers": {
                ch: {
                    "delay_ms": int(float(cfg.get(f"DELAY_{ch}_MS", "0"))),
                    "trim_db": round(float(cfg.get(f"TRIM_{ch}_DB", "0.0")), 1),
                }
                for ch in CHANNELS
            },
        }

    def _bt_info(self, mac: str, adapter: str = "hci0") -> Tuple[bool, bool, Optional[int]]:
        """Query BlueZ paired/connected/battery for a MAC on a specific adapter (hci0/hci1)."""
        mac_u = mac.strip().upper()
        # Try D-Bus on the specific adapter first (supports dual-adapter hci0 + hci1 accurately)
        obj = f"/org/bluez/{adapter}/dev_{mac_u.replace(':', '_')}"
        brc, bout, _ = self.runner(["busctl", "introspect", "org.bluez", obj, "org.bluez.Device1"])
        if brc == 0 and ".Connected" in bout:
            paired = bool(re.search(r"^\.Paired\s+property\s+b\s+true\b", bout, re.M))
            connected = bool(re.search(r"^\.Connected\s+property\s+b\s+true\b", bout, re.M))
            return paired, connected, None
        # Fallback to bluetoothctl info (single-adapter or mocked test runner)
        rc, out, _ = self.runner(["bluetoothctl", "info", mac_u])
        if rc == 0:
            paired = "Paired: yes" in out
            connected = "Connected: yes" in out
            bm = re.search(r"Battery Percentage:\s*0x[0-9a-fA-F]+\s*\((\d+)\)", out)
            battery = int(bm.group(1)) if bm else None
            return paired, connected, battery
        return False, False, None

    def get_speaker_status(self) -> Dict[str, Dict[str, Any]]:
        sp_cfg = self._read_config("speakers")
        audio_cfg = self.get_audio_settings()["speakers"]
        result: Dict[str, Dict[str, Any]] = {}
        for ch in CHANNELS:
            mac = sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip()
            adapter = sp_cfg.get(f"SPEAKER_{ch}_ADAPTER", "hci0").strip() or "hci0"
            connected = False
            paired = False
            battery: Optional[int] = None
            if mac:
                paired, connected, battery = self._bt_info(mac, adapter)
            result[ch] = {
                "channel": ch,
                "mac": mac,
                "adapter": adapter,
                "configured": bool(mac),
                "paired": paired,
                "connected": connected,
                "battery": battery,
                "delay_ms": audio_cfg[ch]["delay_ms"],
                "trim_db": audio_cfg[ch]["trim_db"],
            }
        return result

    def get_airplay_playing(self) -> Dict[str, Any]:
        state_file = self.runtime_dir / "airplay.state"
        state = "idle"
        updated = ""
        if state_file.exists():
            parts = state_file.read_text(encoding="utf-8").strip().split(None, 1)
            if parts:
                state = parts[0]
            if len(parts) > 1:
                updated = parts[1]

        rc, out, _ = self.runner(["systemctl", "--user", "is-active", "airplay-surround-shairport.service"])
        service_active = rc == 0 and out.strip() == "active"
        return {
            "playing": state == "active",
            "state": state,
            "updated_at": updated,
            "service_active": service_active,
        }

    def get_demo_status(self) -> Dict[str, Any]:
        state_file = self.runtime_dir / "demo.json"
        if state_file.is_file():
            try:
                data = json.loads(state_file.read_text(encoding="utf-8"))
                pid = int(data.get("pid", 0))
                started = float(data.get("started_at", 0))
                dur = int(data.get("duration_s", DEMO_DURATION_S))
                alive = False
                if pid > 1:
                    try:
                        os.kill(pid, 0)
                        alive = True
                    except OSError:
                        alive = False
                if alive:
                    elapsed = max(0, min(dur, int(time.time() - started)))
                    seg = DEMO_SEGMENTS[-1][2]
                    for s0, s1, label in DEMO_SEGMENTS:
                        if s0 <= elapsed < s1:
                            seg = label
                            break
                    return {"running": True, "elapsed_s": elapsed, "duration_s": dur, "segment": seg}
            except Exception:
                pass
        return {"running": False, "elapsed_s": 0, "duration_s": DEMO_DURATION_S, "segment": ""}

    def get_status(self) -> Dict[str, Any]:
        settings = self.get_audio_settings()
        speakers = self.get_speaker_status()
        fc_connected = bool(speakers.get("FC", {}).get("connected"))
        auto_boom = bool(settings["eq"].get("auto_boom", True))
        boom_eq_active = bool(settings["eq"]["enabled"] and auto_boom and fc_connected)
        settings["eq"]["boom_connected"] = fc_connected
        settings["eq"]["active_mode"] = "boom" if boom_eq_active else "solo"
        # Auto Boom Crossover ONLY tracks the matched LR4 HPF to FC_CROSSOVER_HZ while ALWAYS preserving user EQ bands!
        if boom_eq_active:
            fc_xover = max(60, min(200, int(settings.get("fc_crossover_hz", 130))))
            settings["eq"]["effective"] = {
                "hpf_enabled": True,
                "hpf_hz": fc_xover,
                "preamp_db": settings["eq"]["preamp_db"],
                "bands": dict(settings["eq"]["bands"]),
            }
        else:
            settings["eq"]["effective"] = {
                "hpf_enabled": settings["eq"]["hpf_enabled"],
                "hpf_hz": settings["eq"]["hpf_hz"],
                "preamp_db": settings["eq"]["preamp_db"],
                "bands": dict(settings["eq"]["bands"]),
            }
        return {
            "ok": True,
            "hostname": socket.gethostname(),
            "power": self.get_power_status(),
            "airplay": self.get_airplay_playing(),
            "demo": self.get_demo_status(),
            "speakers": speakers,
            "bluetooth_devices": self.list_bluetooth_devices(use_cache=True),
            "settings": settings,
            "eq_bands": EQ_BAND_DEFS,
            "eq_presets": EQ_PRESETS,
            "stability_profiles": STABILITY_PROFILES,
        }

    def update_settings(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        """Validate, persist to config/audio.local, and apply settings live where possible."""
        updates: Dict[str, str] = {}
        need_live_apply = False
        need_pw_restart = False
        need_sp_restart = False

        if "airplay_name" in payload:
            name = str(payload["airplay_name"]).strip()
            if not (1 <= len(name) <= 48):
                raise ValueError("airplay_name must be 1 to 48 characters")
            updates["AIRPLAY_NAME"] = name
            need_sp_restart = True

        if "master_volume" in payload:
            vol = int(round(float(payload["master_volume"])))
            if not (0 <= vol <= 100):
                raise ValueError("master_volume must be between 0 and 100")
            updates["MASTER_VOLUME_PCT"] = str(vol)
            need_live_apply = True

        if "master_muted" in payload:
            updates["MASTER_MUTED"] = "1" if bool(payload["master_muted"]) else "0"
            need_live_apply = True

        if "rear_preset" in payload:
            preset = str(payload["rear_preset"]).strip().lower()
            if preset not in REAR_PRESETS:
                raise ValueError(f"rear_preset must be one of {REAR_PRESETS}")
            updates["REAR_PRESET"] = preset
            if preset in REAR_PRESET_DB:
                updates["REAR_GAIN_DB"] = f"{REAR_PRESET_DB[preset]:.1f}"
            need_live_apply = True

        if "rear_gain_db" in payload:
            rdb = round(float(payload["rear_gain_db"]), 1)
            if not (-12.0 <= rdb <= 6.0):
                raise ValueError("rear_gain_db must be between -12.0 and +6.0")
            updates["REAR_GAIN_DB"] = f"{rdb:.1f}"
            if "rear_preset" not in payload:
                matched = next((k for k, v in REAR_PRESET_DB.items() if abs(v - rdb) < 0.05), "custom")
                updates["REAR_PRESET"] = matched
            need_live_apply = True

        if "lipsync_offset_ms" in payload:
            offset = int(round(float(payload["lipsync_offset_ms"]) / 10.0) * 10)
            if not (-300 <= offset <= 300):
                raise ValueError("lipsync_offset_ms must be between -300 and +300")
            updates["LIPSYNC_OFFSET_MS"] = str(offset)
            need_sp_restart = True

        if "upmix_mode" in payload:
            mode = str(payload["upmix_mode"]).strip().lower()
            if mode not in UPMIX_MODES:
                raise ValueError(f"upmix_mode must be one of {UPMIX_MODES}")
            updates["UPMIX_MODE"] = mode
            need_pw_restart = True
            need_sp_restart = True

        if "upmix_rear_delay_ms" in payload:
            rdel = int(round(float(payload["upmix_rear_delay_ms"])))
            if not (0 <= rdel <= 40):
                raise ValueError("upmix_rear_delay_ms must be between 0 and 40")
            updates["UPMIX_REAR_DELAY_MS"] = str(rdel)
            # Live-updated via pw-cli Props in cinema_3d / filter-chain (only PSD mode needs config reload)
            cur_mode = str(payload.get("upmix_mode") or self.get_audio_settings().get("upmix_mode", "cinema_3d"))
            if cur_mode == "psd":
                need_pw_restart = True
            else:
                need_live_apply = True

        if "fc_mode" in payload:
            fcm = str(payload["fc_mode"]).strip().lower()
            if fcm not in FC_MODES:
                raise ValueError(f"fc_mode must be one of {FC_MODES}")
            updates["FC_MODE"] = fcm
            need_live_apply = True

        if "fc_crossover_hz" in payload:
            fchz = int(round(float(payload["fc_crossover_hz"])))
            if not (60 <= fchz <= 200):
                raise ValueError("fc_crossover_hz must be between 60 and 200")
            updates["FC_CROSSOVER_HZ"] = str(fchz)
            need_live_apply = True

        if "fc_sub_db" in payload:
            sdb = round(float(payload["fc_sub_db"]), 1)
            if not (-12.0 <= sdb <= 9.0):
                raise ValueError("fc_sub_db must be between -12.0 and +9.0")
            updates["FC_SUB_DB"] = f"{sdb:.1f}"
            need_live_apply = True

        if "fc_center_db" in payload:
            cdb = round(float(payload["fc_center_db"]), 1)
            if not (-18.0 <= cdb <= 6.0):
                raise ValueError("fc_center_db must be between -18.0 and +6.0")
            updates["FC_CENTER_DB"] = f"{cdb:.1f}"
            need_live_apply = True

        if "stability_profile" in payload:
            prof = str(payload["stability_profile"]).strip().lower()
            if prof not in STABILITY_PROFILES:
                raise ValueError(f"stability_profile must be one of {tuple(STABILITY_PROFILES)}")
            spec = STABILITY_PROFILES[prof]
            updates["STABILITY_PROFILE"] = prof
            updates["PW_CLOCK_QUANTUM"] = str(spec["quantum"])
            updates["PW_CLOCK_MIN_QUANTUM"] = str(spec["min_quantum"])
            updates["PW_CLOCK_MAX_QUANTUM"] = str(spec["max_quantum"])
            updates["BT_HEADROOM_SAMPLES"] = str(spec["headroom"])
            need_pw_restart = True

        if "eq" in payload and isinstance(payload["eq"], dict):
            eq_in = payload["eq"]
            if "auto_boom" in eq_in:
                updates["EQ_AUTO_BOOM"] = "1" if bool(eq_in["auto_boom"]) else "0"
            if "preset" in eq_in and str(eq_in["preset"]).strip().lower() in EQ_PRESETS and "bands" not in eq_in:
                p_key = str(eq_in["preset"]).strip().lower()
                p = EQ_PRESETS[p_key]
                updates["EQ_PRESET"] = p_key
                updates["EQ_ENABLED"] = "0" if p_key == "flat" and eq_in.get("enabled") is False else (
                    "1" if eq_in.get("enabled", True) else "0"
                )
                updates["EQ_HPF_ENABLED"] = "1" if p["hpf_enabled"] else "0"
                updates["EQ_HPF_HZ"] = str(p["hpf_hz"])
                updates["EQ_PREAMP_DB"] = f"{p['preamp_db']:.1f}"
                for bk, bv in p["bands"].items():
                    updates[f"EQ_BAND_{bk}_DB"] = f"{bv:.1f}"
            else:
                if "enabled" in eq_in:
                    updates["EQ_ENABLED"] = "1" if bool(eq_in["enabled"]) else "0"
                if "preset" in eq_in:
                    p_key = str(eq_in["preset"]).strip().lower()
                    if p_key not in EQ_PRESETS and p_key != "custom":
                        raise ValueError(f"Unknown EQ preset: {p_key}")
                    updates["EQ_PRESET"] = p_key
                if "hpf_enabled" in eq_in:
                    updates["EQ_HPF_ENABLED"] = "1" if bool(eq_in["hpf_enabled"]) else "0"
                if "hpf_hz" in eq_in:
                    hz = int(round(float(eq_in["hpf_hz"])))
                    if not (60 <= hz <= 180):
                        raise ValueError("eq.hpf_hz must be between 60 and 180")
                    updates["EQ_HPF_HZ"] = str(hz)
                if "preamp_db" in eq_in:
                    pre = round(float(eq_in["preamp_db"]), 1)
                    if not (-12.0 <= pre <= 0.0):
                        raise ValueError("eq.preamp_db must be between -12.0 and 0.0")
                    updates["EQ_PREAMP_DB"] = f"{pre:.1f}"
                if "bands" in eq_in and isinstance(eq_in["bands"], dict):
                    valid_keys = {b["key"] for b in EQ_BAND_DEFS}
                    for bk, raw_g in eq_in["bands"].items():
                        if str(bk) not in valid_keys:
                            raise ValueError(f"Unknown EQ band: {bk}")
                        gain = round(float(raw_g), 1)
                        if not (-12.0 <= gain <= 12.0):
                            raise ValueError(f"EQ band {bk} Hz must be between -12.0 and +12.0 dB")
                        updates[f"EQ_BAND_{bk}_DB"] = f"{gain:.1f}"
                    if "preset" not in eq_in:
                        updates["EQ_PRESET"] = "custom"
            # Permanent LR4 + 5-band biquad EQ updates INSTANTLY LIVE via pw-cli Props (zero reload, zero drop!)
            need_live_apply = True

        if "room" in payload and isinstance(payload["room"], dict):
            rm = payload["room"]
            if "width_m" in rm:
                w = round(float(rm["width_m"]), 1)
                if not (1.5 <= w <= 12.0):
                    raise ValueError("room.width_m must be between 1.5 and 12.0")
                updates["ROOM_WIDTH_M"] = f"{w:.1f}"
            if "length_m" in rm:
                ln = round(float(rm["length_m"]), 1)
                if not (1.5 <= ln <= 15.0):
                    raise ValueError("room.length_m must be between 1.5 and 15.0")
                updates["ROOM_LENGTH_M"] = f"{ln:.1f}"
            if "seat_depth_pct" in rm:
                sd = int(round(float(rm["seat_depth_pct"])))
                if not (25 <= sd <= 85):
                    raise ValueError("room.seat_depth_pct must be between 25 and 85")
                updates["SEAT_DEPTH_PCT"] = str(sd)

        if "speakers" in payload and isinstance(payload["speakers"], dict):
            for ch, spec in payload["speakers"].items():
                ch_u = ch.upper()
                if ch_u not in CHANNELS or not isinstance(spec, dict):
                    raise ValueError(f"Invalid speaker channel: {ch}")
                if "delay_ms" in spec:
                    dms = int(round(float(spec["delay_ms"])))
                    if not (0 <= dms <= 250):
                        raise ValueError(f"{ch_u} delay_ms must be between 0 and 250")
                    updates[f"DELAY_{ch_u}_MS"] = str(dms)
                    need_live_apply = True
                if "trim_db" in spec:
                    tdb = round(float(spec["trim_db"]), 1)
                    if not (-12.0 <= tdb <= 6.0):
                        raise ValueError(f"{ch_u} trim_db must be between -12.0 and +6.0")
                    updates[f"TRIM_{ch_u}_DB"] = f"{tdb:.1f}"
                    need_live_apply = True

        if not updates:
            raise ValueError("No valid settings provided")

        with self._lock:
            update_shell_kv(
                self.config_dir / "audio.local",
                updates,
                template=self.config_dir / "audio.example",
            )

        apply_script = str(self.repo_dir / "scripts" / "apply-audio.sh")
        flags: List[str] = []
        if need_pw_restart:
            flags.extend(["--render-pipewire", "--restart-pipewire"])
        elif need_live_apply:
            flags.append("--apply-live")
        if need_sp_restart:
            flags.extend(["--render-shairport", "--restart-shairport"])

        applied_rc = 0
        apply_err = ""
        if flags:
            # Serialize apply-audio.sh executions so rapid live slider drags never race out of order (H6)
            with self._apply_lock:
                applied_rc, _, apply_err = self.runner([apply_script, *flags])

        return {
            "ok": True,
            "updated": updates,
            "applied_flags": flags,
            "apply_rc": applied_rc,
            "apply_warning": apply_err.strip() if applied_rc != 0 else "",
            "settings": self.get_audio_settings(),
        }

    def run_action(self, action: str) -> Dict[str, Any]:
        if action in ("standby", "power_off"):
            return self.set_power("standby")
        if action in ("wake", "power_on"):
            return self.set_power("on")
        if action == "shutdown":
            return self.set_power("shutdown")
        if action == "reboot":
            return self.set_power("reboot")

        if action == "reconnect":
            if self.is_standby():
                raise ValueError("System is off — tap Turn On first.")
            self.invalidate_bt_cache()
            rc, out, err = self.runner([str(self.repo_dir / "scripts" / "bt-reconnect.sh"), "--force"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip()}
        if action == "restart_audio":
            with self._apply_lock:
                rc, out, err = self.runner([str(self.repo_dir / "scripts" / "apply-audio.sh"), "--all"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip()}
        if action == "test_sweep":
            if self.is_standby():
                raise ValueError("System is off — tap Turn On first.")
            outputs: List[str] = []
            for ch in CHANNELS:
                rc, out, err = self.runner([str(self.repo_dir / "scripts" / "identify-speaker.sh"), ch])
                outputs.append(f"{ch}: {'ok' if rc == 0 else (err or out).strip()}")
            return {"ok": True, "action": action, "output": "; ".join(outputs)}
        if action == "demo_start":
            if self.is_standby():
                raise ValueError("System is off — tap Turn On first.")
            demo_script = str(self.repo_dir / "scripts" / "surround-demo.py")
            if self._is_default_runner:
                subprocess.Popen(
                    [sys.executable, demo_script, "--play"],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                return {"ok": True, "action": action, "demo": {"running": True, "elapsed_s": 0, "duration_s": DEMO_DURATION_S, "segment": DEMO_SEGMENTS[0][2]}}
            rc, out, err = self.runner([sys.executable, demo_script, "--play"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip(), "demo": self.get_demo_status()}
        if action == "demo_stop":
            demo_script = str(self.repo_dir / "scripts" / "surround-demo.py")
            rc, out, err = self.runner([sys.executable, demo_script, "--stop"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip(), "demo": {"running": False, "elapsed_s": 0, "duration_s": DEMO_DURATION_S, "segment": ""}}
        if action.startswith("sync_clicks:"):
            if self.is_standby():
                raise ValueError("System is off — tap Turn On first.")
            mode = action.split(":", 1)[1].strip().lower()
            if mode not in ("all", "fl-fc", "fl-fr", "fl-rl", "rl-rr"):
                raise ValueError(f"Unknown sync clicks mode: {mode}")
            sync_script = str(self.repo_dir / "scripts" / "sync-tools.py")
            if self._is_default_runner:
                subprocess.Popen(
                    [sys.executable, sync_script, "--clicks", mode],
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                )
                return {"ok": True, "action": action, "mode": mode}
            rc, out, err = self.runner([sys.executable, sync_script, "--clicks", mode])
            return {"ok": rc == 0, "action": action, "mode": mode, "output": (out + err).strip()}
        if action == "sync_clicks_stop":
            sync_script = str(self.repo_dir / "scripts" / "sync-tools.py")
            rc, out, err = self.runner([sys.executable, sync_script, "--stop"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip()}
        raise ValueError(f"Unknown action: {action}")

    def list_bluetooth_devices(self, use_cache: bool = False) -> List[Dict[str, Any]]:
        """List currently known BlueZ devices across hci0 & hci1 with live paired/connected state."""
        if use_cache and self._is_default_runner and (time.time() - self._bt_cache_ts) < 4.0:
            return list(self._bt_cache_devices)
        sp_cfg = self._read_config("speakers")
        assigned = {
            sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip().upper(): ch
            for ch in CHANNELS
            if sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip()
        }
        assigned_adapter = {
            sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip().upper(): (sp_cfg.get(f"SPEAKER_{ch}_ADAPTER", "hci0").strip() or "hci0")
            for ch in CHANNELS
            if sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip()
        }

        raw_entries: List[Tuple[str, str, str]] = []  # (mac, name, adapter)
        # Prefer D-Bus tree so BOTH hci0 and hci1 devices are discovered accurately
        trc, tout, _ = self.runner(["busctl", "tree", "--list", "org.bluez"])
        if trc == 0 and "/org/bluez/hci" in tout:
            for line in tout.splitlines():
                m = re.match(r"^(/org/bluez/(hci\d+)/dev_([0-9A-F_]{17}))$", line.strip())
                if not m:
                    continue
                obj, adapter, mac_under = m.group(1), m.group(2), m.group(3)
                mac = mac_under.replace("_", ":")
                nrc, nout, _ = self.runner(["busctl", "get-property", "org.bluez", obj, "org.bluez.Device1", "Alias"])
                name = mac
                if nrc == 0:
                    nm = re.search(r'"(.*)"', nout)
                    if nm and nm.group(1).strip():
                        name = nm.group(1).strip()
                raw_entries.append((mac, name, adapter))
        else:
            rc, out, _ = self.runner(["bluetoothctl", "devices"])
            if rc != 0:
                return []
            for line in out.splitlines():
                m = BT_DEVICE_LINE_RE.match(line.strip())
                if not m:
                    continue
                mac = m.group(1).upper()
                name = (m.group(2) or "").strip() or mac
                raw_entries.append((mac, name, assigned_adapter.get(mac, "hci0")))

        devices: List[Dict[str, Any]] = []
        seen: set[str] = set()
        for mac, name, adapter in raw_entries:
            if mac in seen:
                continue
            seen.add(mac)
            low = name.lower()
            is_known_spk = any(k in low for k in ("kallsup", "ikea", "soundcore", "boom", "anker"))
            paired = False
            connected = False
            if is_known_spk or mac in assigned:
                paired, connected, _ = self._bt_info(mac, adapter)
            short_id = mac[-5:]
            devices.append({
                "mac": mac,
                "short_id": short_id,
                "name": name,
                "adapter": adapter,
                "is_kallsup": is_known_spk,
                "paired": paired,
                "connected": connected,
                "assigned_channel": assigned.get(mac),
            })

        devices.sort(key=lambda d: (not d["is_kallsup"], not d["connected"], not d["paired"], d["mac"]))
        self._bt_cache_devices = list(devices)
        self._bt_cache_ts = time.time()
        return devices

    def _remove_bt_device_all_adapters(self, mac_u: str) -> None:
        """Remove a Bluetooth device cleanly across BOTH hci0 and hci1 via BlueZ D-Bus (H2)."""
        mac_under = mac_u.replace(":", "_")
        removed_via_dbus = False
        for adapter in ("hci0", "hci1"):
            obj = f"/org/bluez/{adapter}/dev_{mac_under}"
            rc, _, _ = self.runner(["busctl", "introspect", "org.bluez", obj, "org.bluez.Device1"])
            if rc == 0:
                self.runner(["busctl", "call", "org.bluez", obj, "org.bluez.Device1", "Disconnect"])
                self.runner(["busctl", "call", "org.bluez", f"/org/bluez/{adapter}", "org.bluez.Adapter1", "RemoveDevice", "o", obj])
                removed_via_dbus = True
        if not removed_via_dbus:
            self.runner(["bluetoothctl", "disconnect", mac_u])
            self.runner(["bluetoothctl", "remove", mac_u])

    def scan_bluetooth(self, duration_s: int = 8) -> Dict[str, Any]:
        """Run a bounded non-interactive Bluetooth scan (using hci1 when dual-adapter is present)."""
        if self.is_standby():
            raise ValueError("System is off — tap Turn On first.")
        self.invalidate_bt_cache()
        dur = max(3, min(20, int(duration_s)))
        with self._lock:
            if self._is_default_runner and pathlib.Path("/sys/class/bluetooth/hci1").exists():
                # Keep a single bluetoothctl D-Bus session open for the full scan duration on hci1
                # (one-shot `busctl call StartDiscovery` stops immediately when busctl exits).
                rc_m, out_m, _ = self.runner(["hciconfig", "hci1"])
                m = re.search(r"BD Address:\s*([0-9A-Fa-f:]{17})", out_m) if rc_m == 0 else None
                ctrl_mac = m.group(1).upper() if m else ""
                if ctrl_mac:
                    lock_file = f"/run/user/{os.getuid()}/airplay-surround-bt-reconnect.lock" if hasattr(os, "getuid") else "/tmp/airplay-surround-bt-reconnect.lock"
                    cmd_str = (
                        f"flock -w 10 {lock_file} bash -c "
                        f"\"(printf 'select {ctrl_mac}\\nscan on\\n'; sleep {dur}; "
                        f"printf 'scan off\\nquit\\n') | timeout {dur + 5} bluetoothctl\""
                    )
                    self.runner(["bash", "-c", cmd_str])
                else:
                    self.runner(["bluetoothctl", "--timeout", str(dur), "scan", "on"])
            else:
                self.runner(["bluetoothctl", "--timeout", str(dur), "scan", "on"])
        return {"ok": True, "devices": self.list_bluetooth_devices()}

    def connect_bluetooth(self, mac: str) -> Dict[str, Any]:
        """Pair, trust, connect, and chime a speaker by MAC (without requiring a channel yet)."""
        if self.is_standby():
            raise ValueError("System is off — tap Turn On first.")
        mac_u = mac.strip().upper()
        if not MAC_RE.match(mac_u):
            raise ValueError("Invalid Bluetooth MAC address")
        self.invalidate_bt_cache()

        with self._lock:
            pair_script = str(self.repo_dir / "scripts" / "pair-speaker.sh")
            rc, out, err = self.runner([pair_script, "--connect-only", mac_u])
            if rc != 0:
                return {"ok": False, "error": summarize_error(out, err, f"Connect failed (exit {rc})")}

        return {
            "ok": True,
            "mac": mac_u,
            "devices": self.list_bluetooth_devices(),
            "speakers": self.get_speaker_status(),
        }

    def assign_speaker(self, mac: str, channel: str) -> Dict[str, Any]:
        """Assign (or swap) an already-connected speaker MAC to FL/FR/RL/RR and reload PipeWire."""
        ch = channel.strip().upper()
        if ch not in CHANNELS:
            raise ValueError(f"channel must be one of {CHANNELS}")
        mac_u = mac.strip().upper()
        if not MAC_RE.match(mac_u):
            raise ValueError("Invalid Bluetooth MAC address")

        with self._lock:
            sp_cfg = self._read_config("speakers")
            node = f"bluez_output.{mac_u.replace(':', '_')}.1"
            updates: Dict[str, str] = {}
            # Swap cleanly if this MAC is already in another channel
            prev_ch = next((c for c in CHANNELS if sp_cfg.get(f"SPEAKER_{c}_MAC", "").strip().upper() == mac_u), None)
            existing_target_mac = sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip().upper()
            existing_target_node = sp_cfg.get(f"SPEAKER_{ch}_NODE", "").strip()
            if prev_ch and prev_ch != ch:
                updates[f"SPEAKER_{prev_ch}_MAC"] = existing_target_mac if existing_target_mac != mac_u else ""
                updates[f"SPEAKER_{prev_ch}_NODE"] = existing_target_node if existing_target_mac != mac_u else ""

            updates[f"SPEAKER_{ch}_MAC"] = mac_u
            updates[f"SPEAKER_{ch}_NODE"] = node
            # Detect which adapter currently hosts this MAC (hci1 vs hci0)
            mac_under = mac_u.replace(":", "_")
            rc1, _, _ = self.runner(["busctl", "introspect", "org.bluez", f"/org/bluez/hci1/dev_{mac_under}", "org.bluez.Device1"])
            if rc1 == 0:
                updates[f"SPEAKER_{ch}_ADAPTER"] = "hci1"
            else:
                updates[f"SPEAKER_{ch}_ADAPTER"] = "hci0"
            update_shell_kv(
                self.config_dir / "speakers.local",
                updates,
                template=self.config_dir / "speakers.example",
            )
            apply_script = str(self.repo_dir / "scripts" / "apply-audio.sh")
            arc, aout, aerr = self.runner([apply_script, "--render-pipewire", "--restart-pipewire"])

        return {
            "ok": True,
            "channel": ch,
            "mac": mac_u,
            "apply_rc": arc,
            "apply_warning": summarize_error(aout, aerr, "") if arc != 0 else "",
            "devices": self.list_bluetooth_devices(),
            "speakers": self.get_speaker_status(),
        }

    def pair_speaker(self, channel: str, mac: str) -> Dict[str, Any]:
        """Pair, trust, connect, identify-beep, save, and re-link a speaker to a quad channel."""
        ch = channel.strip().upper()
        if ch not in CHANNELS:
            raise ValueError(f"channel must be one of {CHANNELS}")
        mac_u = mac.strip().upper()
        if not MAC_RE.match(mac_u):
            raise ValueError("Invalid Bluetooth MAC address")

        with self._lock:
            pair_script = str(self.repo_dir / "scripts" / "pair-speaker.sh")
            rc, out, err = self.runner([pair_script, "--mac", mac_u, ch])
            if rc != 0:
                return {"ok": False, "error": summarize_error(out, err, f"Pairing failed (exit {rc})")}

            apply_script = str(self.repo_dir / "scripts" / "apply-audio.sh")
            arc, aout, aerr = self.runner([apply_script, "--render-pipewire", "--restart-pipewire"])

        return {
            "ok": True,
            "channel": ch,
            "mac": mac_u,
            "output": (out + err).strip(),
            "apply_rc": arc,
            "apply_warning": summarize_error(aout, aerr, "") if arc != 0 else "",
            "devices": self.list_bluetooth_devices(),
            "speakers": self.get_speaker_status(),
        }

    def forget_mac(self, mac: str) -> Dict[str, Any]:
        """Disconnect and remove a Bluetooth device by MAC across hci0 & hci1, clearing any assigned slot."""
        mac_u = mac.strip().upper()
        if not MAC_RE.match(mac_u):
            raise ValueError("Invalid Bluetooth MAC address")
        self.invalidate_bt_cache()

        with self._lock:
            self._remove_bt_device_all_adapters(mac_u)
            sp_cfg = self._read_config("speakers")
            updates: Dict[str, str] = {}
            for ch in CHANNELS:
                if sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip().upper() == mac_u:
                    updates[f"SPEAKER_{ch}_MAC"] = ""
                    updates[f"SPEAKER_{ch}_NODE"] = ""
            if updates:
                update_shell_kv(
                    self.config_dir / "speakers.local",
                    updates,
                    template=self.config_dir / "speakers.example",
                )
                apply_script = str(self.repo_dir / "scripts" / "apply-audio.sh")
                self.runner([apply_script, "--render-pipewire", "--restart-pipewire"])

        return {"ok": True, "removed_mac": mac_u, "devices": self.list_bluetooth_devices(), "speakers": self.get_speaker_status()}

    def unpair_speaker(self, channel: str) -> Dict[str, Any]:
        """Remove a speaker from config/speakers.local and BlueZ across hci0 & hci1, then reload PipeWire."""
        ch = channel.strip().upper()
        if ch not in CHANNELS:
            raise ValueError(f"channel must be one of {CHANNELS}")
        self.invalidate_bt_cache()

        with self._lock:
            sp_cfg = self._read_config("speakers")
            old_mac = sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip().upper()
            if old_mac:
                self._remove_bt_device_all_adapters(old_mac)

            update_shell_kv(
                self.config_dir / "speakers.local",
                {
                    f"SPEAKER_{ch}_MAC": "",
                    f"SPEAKER_{ch}_NODE": "",
                },
                template=self.config_dir / "speakers.example",
            )
            apply_script = str(self.repo_dir / "scripts" / "apply-audio.sh")
            self.runner([apply_script, "--render-pipewire", "--restart-pipewire"])

        return {"ok": True, "channel": ch, "removed_mac": old_mac, "speakers": self.get_speaker_status()}

    def identify_speaker(self, channel: str = "", mac: str = "") -> Dict[str, Any]:
        """Play a short identification chime ONLY to a single speaker (by channel OR by MAC)."""
        if self.is_standby():
            raise ValueError("System is off — tap Turn On first.")
        script = str(self.repo_dir / "scripts" / "identify-speaker.sh")
        if mac:
            mac_u = mac.strip().upper()
            if not MAC_RE.match(mac_u):
                raise ValueError("Invalid Bluetooth MAC address")
            rc, out, err = self.runner([script, "--mac", mac_u])
            if rc != 0:
                return {"ok": False, "error": summarize_error(out, err, f"Beep failed (exit {rc})")}
            return {"ok": True, "mac": mac_u}

        ch = channel.strip().upper()
        if ch not in CHANNELS:
            raise ValueError(f"channel must be one of {CHANNELS}")
        rc, out, err = self.runner([script, ch])
        if rc != 0:
            return {"ok": False, "error": summarize_error(out, err, f"Beep failed (exit {rc})")}
        return {"ok": True, "channel": ch}

    def _load_sync_tools(self) -> Any:
        sync_path = self.repo_dir / "scripts" / "sync-tools.py"
        spec = importlib.util.spec_from_file_location("airplay_sync_tools", str(sync_path))
        if spec is None or spec.loader is None:
            raise RuntimeError("sync-tools.py not available")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def play_sync_chirps(self) -> Dict[str, Any]:
        """Play the sample-locked 5-speaker acoustic calibration chirp sequence (FL, FR, RL, RR, FC)."""
        if self.is_standby():
            raise ValueError("System is off — tap Turn On first.")
        settings = self.get_audio_settings()
        if settings.get("master_muted") or int(settings.get("master_volume", 0)) < 10:
            raise ValueError("Unmute and raise Master Volume to at least 15% before Auto-Sync.")
        sync_script = str(self.repo_dir / "scripts" / "sync-tools.py")
        if self._is_default_runner:
            subprocess.Popen(
                [sys.executable, sync_script, "--chirp"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                start_new_session=True,
            )
            return {"ok": True, "duration_s": 5.5}
        rc, out, err = self.runner([sys.executable, sync_script, "--chirp"])
        return {"ok": rc == 0, "duration_s": 5.5, "output": (out + err).strip()}

    def analyze_sync_recording(self, pcm_b64: str, sample_rate: int, apply: bool = True) -> Dict[str, Any]:
        """Analyze a phone-mic 16-bit mono PCM recording and auto-apply tight per-speaker delays."""
        if not pcm_b64:
            raise ValueError("Missing audio recording data")
        sr = int(sample_rate)
        if not (16000 <= sr <= 96000):
            raise ValueError(f"Unsupported sample_rate: {sr}")
        try:
            pcm_bytes = base64.b64decode(pcm_b64)
        except Exception as exc:
            raise ValueError(f"Invalid base64 PCM payload: {exc}") from exc

        speakers = self.get_speaker_status()
        settings = self.get_audio_settings()
        active_channels = [ch for ch in CHANNELS if speakers.get(ch, {}).get("connected")]
        if len(active_channels) < 2:
            active_channels = [ch for ch in CHANNELS if speakers.get(ch, {}).get("configured")] or list(CHANNELS)
        current_delays = {ch: int(settings["speakers"][ch]["delay_ms"]) for ch in CHANNELS}

        # Run CPU-intensive correlation in a separate subprocess on Pi so web UI stays snappy (M6)
        if self._is_default_runner:
            req_path = self.runtime_dir / f"sync-analyze-{os.getpid()}-{int(time.time()*1000)}.json"
            self.runtime_dir.mkdir(parents=True, exist_ok=True)
            req_path.write_text(
                json.dumps({
                    "pcm_b64": pcm_b64,
                    "sample_rate": sr,
                    "active_channels": active_channels,
                    "current_delays": current_delays,
                }),
                encoding="utf-8",
            )
            try:
                proc = subprocess.run(
                    [sys.executable, str(self.repo_dir / "scripts" / "sync-tools.py"), "--analyze-json", str(req_path)],
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                if proc.returncode != 0:
                    msg = summarize_error(proc.stdout, proc.stderr, "Sync analysis failed")
                    # Extract clean ValueError text from Python traceback if present
                    m = re.search(r"ValueError:\s*(.+)$", proc.stderr, re.M)
                    raise ValueError(m.group(1).strip() if m else msg)
                result = json.loads(proc.stdout)
            finally:
                try:
                    req_path.unlink()
                except OSError:
                    pass
        else:
            mod = self._load_sync_tools()
            result = mod.analyze_phone_recording(pcm_bytes, sr, active_channels, current_delays)

        if apply and result.get("new_delays_ms"):
            payload = {"speakers": {ch: {"delay_ms": int(ms)} for ch, ms in result["new_delays_ms"].items()}}
            upd = self.update_settings(payload)
            result["applied"] = True
            result["settings"] = upd.get("settings")
        else:
            result["applied"] = False
        return result
