"""Hardware/PipeWire/BlueZ/config backend for the airplay-surround phone settings UI.

Separated from HTTP handling in server.py so all config parsing, validation, and live
command execution can be tested cleanly without a Raspberry Pi.
"""

from __future__ import annotations

import hashlib
import hmac
import ipaddress
import os
import pathlib
import re
import secrets
import socket
import subprocess
import threading
from typing import Any, Callable, Dict, List, Optional, Tuple

CHANNELS = ("FL", "FR", "RL", "RR")
REAR_PRESETS = ("quiet", "medium", "loud")

KV_LINE_RE = re.compile(r'^\s*([A-Z0-9_]+)\s*=\s*(?:"([^"]*)"|\'([^\']*)\'|([^\s#]*))')
MAC_RE = re.compile(r"^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$")
BT_DEVICE_LINE_RE = re.compile(r"^Device\s+((?:[0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2})\s*(.*)$")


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
        # Strip IPv6 zone id if present (e.g. fe80::1%eth0)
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


def default_command_runner(cmd: List[str], timeout: int = 15) -> Tuple[int, str, str]:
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
        self.runner: CommandRunner = runner or default_command_runner
        if runtime_dir is not None:
            self.runtime_dir = runtime_dir
        elif hasattr(os, "getuid"):
            self.runtime_dir = pathlib.Path(f"/run/user/{os.getuid()}/airplay-surround")
        else:
            self.runtime_dir = repo_dir / ".runtime"
        self._lock = threading.Lock()

    def _read_config(self, name: str) -> Dict[str, str]:
        base = parse_shell_kv(self.config_dir / f"{name}.example")
        local = parse_shell_kv(self.config_dir / f"{name}.local")
        base.update(local)
        return base

    def get_web_config(self) -> Dict[str, str]:
        return self._read_config("web")

    def get_audio_settings(self) -> Dict[str, Any]:
        cfg = self._read_config("audio")
        return {
            "airplay_name": cfg.get("AIRPLAY_NAME", "Surround Speakers"),
            "master_volume": int(float(cfg.get("MASTER_VOLUME_PCT", "75"))),
            "rear_preset": cfg.get("REAR_PRESET", "medium"),
            "lipsync_offset_ms": int(float(cfg.get("LIPSYNC_OFFSET_MS", "-200"))),
            "upmix_mode": cfg.get("UPMIX_MODE", "psd"),
            "upmix_rear_delay_ms": int(float(cfg.get("UPMIX_REAR_DELAY_MS", "15"))),
            "speakers": {
                ch: {
                    "delay_ms": int(float(cfg.get(f"DELAY_{ch}_MS", "0"))),
                    "trim_db": round(float(cfg.get(f"TRIM_{ch}_DB", "0.0")), 1),
                }
                for ch in CHANNELS
            },
        }

    def get_speaker_status(self) -> Dict[str, Dict[str, Any]]:
        sp_cfg = self._read_config("speakers")
        audio_cfg = self.get_audio_settings()["speakers"]
        result: Dict[str, Dict[str, Any]] = {}
        for ch in CHANNELS:
            mac = sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip()
            connected = False
            paired = False
            battery: Optional[int] = None
            if mac:
                rc, out, _ = self.runner(["bluetoothctl", "info", mac])
                if rc == 0:
                    paired = "Paired: yes" in out
                    connected = "Connected: yes" in out
                    bm = re.search(r"Battery Percentage:\s*0x[0-9a-fA-F]+\s*\((\d+)\)", out)
                    if bm:
                        battery = int(bm.group(1))
            result[ch] = {
                "channel": ch,
                "mac": mac,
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

    def get_status(self) -> Dict[str, Any]:
        settings = self.get_audio_settings()
        return {
            "ok": True,
            "hostname": socket.gethostname(),
            "airplay": self.get_airplay_playing(),
            "speakers": self.get_speaker_status(),
            "settings": settings,
        }

    def update_settings(self, payload: Dict[str, Any]) -> Dict[str, Any]:
        """Validate, persist to config/audio.local, and apply settings live where possible."""
        updates: Dict[str, str] = {}
        need_live_apply = False
        need_pw_restart = False
        need_sp_restart = False

        if "master_volume" in payload:
            vol = int(round(float(payload["master_volume"])))
            if not (0 <= vol <= 100):
                raise ValueError("master_volume must be between 0 and 100")
            updates["MASTER_VOLUME_PCT"] = str(vol)
            need_live_apply = True

        if "rear_preset" in payload:
            preset = str(payload["rear_preset"]).strip().lower()
            if preset not in REAR_PRESETS:
                raise ValueError(f"rear_preset must be one of {REAR_PRESETS}")
            updates["REAR_PRESET"] = preset
            need_live_apply = True

        if "lipsync_offset_ms" in payload:
            offset = int(round(float(payload["lipsync_offset_ms"]) / 10.0) * 10)
            if not (-300 <= offset <= 300):
                raise ValueError("lipsync_offset_ms must be between -300 and +300")
            updates["LIPSYNC_OFFSET_MS"] = str(offset)
            need_sp_restart = True

        if "speakers" in payload and isinstance(payload["speakers"], dict):
            for ch, spec in payload["speakers"].items():
                ch_u = ch.upper()
                if ch_u not in CHANNELS or not isinstance(spec, dict):
                    raise ValueError(f"Invalid speaker channel: {ch}")
                if "delay_ms" in spec:
                    dms = int(round(float(spec["delay_ms"])))
                    if not (0 <= dms <= 150):
                        raise ValueError(f"{ch_u} delay_ms must be between 0 and 150")
                    updates[f"DELAY_{ch_u}_MS"] = str(dms)
                    need_pw_restart = True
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
        if action == "reconnect":
            rc, out, err = self.runner([str(self.repo_dir / "scripts" / "bt-reconnect.sh")])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip()}
        if action == "restart_audio":
            rc, out, err = self.runner([str(self.repo_dir / "scripts" / "apply-audio.sh"), "--all"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip()}
        if action == "reboot":
            # Schedule reboot in 2 seconds so the HTTP response returns cleanly first
            rc, out, err = self.runner(["sudo", "-n", "shutdown", "-r", "+0", "Reboot requested from AirPlay Surround Web UI"])
            return {"ok": rc == 0, "action": action, "output": (out + err).strip()}
        raise ValueError(f"Unknown action: {action}")

    def scan_bluetooth(self, duration_s: int = 8) -> Dict[str, Any]:
        """Run a bounded non-interactive Bluetooth scan and list discovered devices."""
        dur = max(3, min(20, int(duration_s)))
        with self._lock:
            self.runner(["bluetoothctl", "--timeout", str(dur), "scan", "on"])
            rc, out, err = self.runner(["bluetoothctl", "devices"])
        if rc != 0:
            raise RuntimeError(err.strip() or "Failed to list Bluetooth devices")

        sp_cfg = self._read_config("speakers")
        assigned = {
            sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip().upper(): ch
            for ch in CHANNELS
            if sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip()
        }

        devices: List[Dict[str, Any]] = []
        seen: set[str] = set()
        for line in out.splitlines():
            m = BT_DEVICE_LINE_RE.match(line.strip())
            if not m:
                continue
            mac = m.group(1).upper()
            if mac in seen:
                continue
            seen.add(mac)
            name = (m.group(2) or "").strip() or mac
            is_kallsup = ("kallsup" in name.lower()) or ("ikea" in name.lower())
            devices.append({
                "mac": mac,
                "name": name,
                "is_kallsup": is_kallsup,
                "assigned_channel": assigned.get(mac),
            })

        # Sort KALLSUP / IKEA devices first, then unassigned, then alphabetical
        devices.sort(key=lambda d: (not d["is_kallsup"], bool(d["assigned_channel"]), d["name"].lower()))
        return {"ok": True, "devices": devices}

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
                return {"ok": False, "error": (err or out).strip() or f"Pairing failed (exit {rc})"}

            apply_script = str(self.repo_dir / "scripts" / "apply-audio.sh")
            arc, aout, aerr = self.runner([apply_script, "--render-pipewire", "--restart-pipewire"])

        return {
            "ok": True,
            "channel": ch,
            "mac": mac_u,
            "output": (out + err).strip(),
            "apply_rc": arc,
            "apply_warning": (aerr or aout).strip() if arc != 0 else "",
            "speakers": self.get_speaker_status(),
        }

    def unpair_speaker(self, channel: str) -> Dict[str, Any]:
        """Remove a speaker from config/speakers.local and BlueZ, then reload PipeWire."""
        ch = channel.strip().upper()
        if ch not in CHANNELS:
            raise ValueError(f"channel must be one of {CHANNELS}")

        with self._lock:
            sp_cfg = self._read_config("speakers")
            old_mac = sp_cfg.get(f"SPEAKER_{ch}_MAC", "").strip()
            if old_mac:
                self.runner(["bluetoothctl", "disconnect", old_mac])
                self.runner(["bluetoothctl", "remove", old_mac])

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

    def identify_speaker(self, channel: str) -> Dict[str, Any]:
        """Play a short identification chime ONLY to the chosen speaker channel."""
        ch = channel.strip().upper()
        if ch not in CHANNELS:
            raise ValueError(f"channel must be one of {CHANNELS}")
        script = str(self.repo_dir / "scripts" / "identify-speaker.sh")
        rc, out, err = self.runner([script, ch])
        if rc != 0:
            return {"ok": False, "error": (err or out).strip() or f"Identify tone failed (exit {rc})"}
        return {"ok": True, "channel": ch}
