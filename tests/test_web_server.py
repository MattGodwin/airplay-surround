"""Unit and HTTP API tests for web/backend.py and web/server.py."""

from __future__ import annotations

import json
import pathlib
import shutil
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from typing import List, Tuple

REPO_DIR = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_DIR / "web"))

from backend import (  # noqa: E402
    SurroundBackend,
    hash_pin,
    is_lan_ip,
    parse_shell_kv,
    update_shell_kv,
    verify_pin,
)
from server import SurroundHTTPServer  # noqa: E402


class TestBackendHelpers(unittest.TestCase):
    def test_is_lan_ip(self) -> None:
        self.assertTrue(is_lan_ip("127.0.0.1"))
        self.assertTrue(is_lan_ip("::1"))
        self.assertTrue(is_lan_ip("192.168.1.42"))
        self.assertTrue(is_lan_ip("10.0.0.5"))
        self.assertTrue(is_lan_ip("172.16.5.9"))
        self.assertTrue(is_lan_ip("fe80::1%eth0"))
        self.assertFalse(is_lan_ip("8.8.8.8"))
        self.assertFalse(is_lan_ip("1.1.1.1"))
        self.assertFalse(is_lan_ip("not-an-ip"))

    def test_pin_hash_and_verify(self) -> None:
        h = hash_pin("2468")
        self.assertTrue(verify_pin("2468", h))
        self.assertFalse(verify_pin("0000", h))
        self.assertTrue(verify_pin("anything", ""))  # Empty hash = PIN disabled


class TestHTTPServerAndAPI(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="airplay-web-test-"))
        shutil.copytree(REPO_DIR / "config", self.tmp / "config")
        (self.tmp / "runtime").mkdir()
        (self.tmp / "runtime" / "airplay.state").write_text("active 2026-11-22T18:00:00Z\n", encoding="utf-8")

        # Seed speakers.local with two speakers (FL connected, FR offline)
        update_shell_kv(
            self.tmp / "config" / "speakers.local",
            {
                "SPEAKER_FL_MAC": "AA:BB:CC:DD:EE:01",
                "SPEAKER_FR_MAC": "AA:BB:CC:DD:EE:02",
            },
            template=self.tmp / "config" / "speakers.example",
        )

        self.commands: List[List[str]] = []

        def fake_runner(cmd: List[str]) -> Tuple[int, str, str]:
            self.commands.append(cmd)
            if cmd[:2] == ["bluetoothctl", "info"]:
                if cmd[2] == "AA:BB:CC:DD:EE:01":
                    return 0, "Device AA:BB:CC:DD:EE:01\n\tPaired: yes\n\tConnected: yes\n\tBattery Percentage: 0x50 (80)\n", ""
                return 0, "Device AA:BB:CC:DD:EE:02\n\tPaired: yes\n\tConnected: no\n", ""
            if cmd[:3] == ["systemctl", "--user", "is-active"]:
                return 0, "active\n", ""
            if cmd == ["bluetoothctl", "devices"]:
                return 0, (
                    "Device 11:22:33:44:55:66 Random Phone\n"
                    "Device AA:BB:CC:DD:EE:03 KALLSUP\n"
                    "Device AA:BB:CC:DD:EE:01 KALLSUP\n"
                ), ""
            return 0, "ok\n", ""

        self.backend = SurroundBackend(self.tmp, runner=fake_runner, runtime_dir=self.tmp / "runtime")
        self.server = SurroundHTTPServer(("127.0.0.1", 0), self.backend, static_dir=REPO_DIR / "web" / "static")
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _req(self, path: str, method: str = "GET", body: dict | None = None, cookie: str | None = None):
        headers = {"Content-Type": "application/json"}
        if cookie:
            headers["Cookie"] = cookie
        data = json.dumps(body).encode("utf-8") if body is not None else None
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8")), resp.headers
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode("utf-8")), e.headers

    def test_health_and_static_index(self) -> None:
        code, data, _ = self._req("/api/health")
        self.assertEqual(code, 200)
        self.assertTrue(data["ok"])

        with urllib.request.urlopen(f"http://127.0.0.1:{self.port}/", timeout=5) as resp:
            html = resp.read().decode("utf-8")
            self.assertEqual(resp.status, 200)
            self.assertIn("Surround Speakers", html)

    def test_status_and_settings_update(self) -> None:
        code, status, _ = self._req("/api/status")
        self.assertEqual(code, 200)
        self.assertTrue(status["airplay"]["playing"])
        self.assertTrue(status["speakers"]["FL"]["connected"])
        self.assertEqual(status["speakers"]["FL"]["battery"], 80)
        self.assertFalse(status["speakers"]["FR"]["connected"])

        # Live-only update (volume + rear preset + trim) should not restart PipeWire or Shairport
        code, res, _ = self._req(
            "/api/settings",
            method="POST",
            body={
                "master_volume": 62,
                "rear_preset": "loud",
                "speakers": {"RL": {"trim_db": -2.5}},
            },
        )
        self.assertEqual(code, 200)
        self.assertEqual(res["applied_flags"], ["--apply-live"])
        saved = parse_shell_kv(self.tmp / "config" / "audio.local")
        self.assertEqual(saved["MASTER_VOLUME_PCT"], "62")
        self.assertEqual(saved["REAR_PRESET"], "loud")
        self.assertEqual(saved["TRIM_RL_DB"], "-2.5")

        # Lip-sync update should re-render and restart Shairport Sync
        code, res, _ = self._req("/api/settings", method="POST", body={"lipsync_offset_ms": -184})
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["lipsync_offset_ms"], -180)  # Rounded to 10 ms step
        self.assertIn("--render-shairport", res["applied_flags"])
        self.assertIn("--restart-shairport", res["applied_flags"])

        # Delay update should apply live via pw-cli (zero filter-chain reload / zero drop)
        code, res, _ = self._req("/api/settings", method="POST", body={"speakers": {"FL": {"delay_ms": 22}}})
        self.assertEqual(code, 200)
        self.assertIn("--apply-live", res["applied_flags"])
        self.assertNotIn("--restart-pipewire", res["applied_flags"])

        # Out-of-range validation
        code, err, _ = self._req("/api/settings", method="POST", body={"lipsync_offset_ms": 500})
        self.assertEqual(code, 400)
        self.assertFalse(err["ok"])

    def test_actions_and_pin_auth(self) -> None:
        # Enable PIN
        update_shell_kv(
            self.tmp / "config" / "web.local",
            {"WEB_PIN_HASH": hash_pin("4321")},
            template=self.tmp / "config" / "web.example",
        )

        # Unauthenticated status fails with 401
        code, data, _ = self._req("/api/status")
        self.assertEqual(code, 401)
        self.assertTrue(data["pin_required"])

        # Wrong PIN fails
        code, _, _ = self._req("/api/auth/login", method="POST", body={"pin": "9999"})
        self.assertEqual(code, 401)

        # Correct PIN succeeds and returns cookie
        code, _, hdrs = self._req("/api/auth/login", method="POST", body={"pin": "4321"})
        self.assertEqual(code, 200)
        cookie = hdrs.get("Set-Cookie", "").split(";", 1)[0]
        self.assertIn("airplay_surround_session=", cookie)

        # Authenticated action succeeds
        code, res, _ = self._req("/api/action", method="POST", body={"action": "reconnect"}, cookie=cookie)
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        self.assertTrue(any("bt-reconnect.sh" in c[0] for c in self.commands))

    def test_bluetooth_scan_pair_identify_unpair(self) -> None:
        # Scan prioritizes connected/paired KALLSUP devices first
        code, res, _ = self._req("/api/bluetooth/scan", method="POST", body={"duration": 5})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        devs = res["devices"]
        kallsup_macs = [d["mac"] for d in devs if d["is_kallsup"]]
        self.assertIn("AA:BB:CC:DD:EE:01", kallsup_macs)
        self.assertIn("AA:BB:CC:DD:EE:03", kallsup_macs)

        # Connect-only by MAC
        code, res, _ = self._req("/api/bluetooth/connect", method="POST", body={"mac": "AA:BB:CC:DD:EE:03"})
        self.assertEqual(code, 200)
        self.assertTrue(any("--connect-only" in c and "AA:BB:CC:DD:EE:03" in c for c in self.commands))

        # Identify chime by MAC (before assigning to a slot!)
        code, res, _ = self._req("/api/bluetooth/identify", method="POST", body={"mac": "AA:BB:CC:DD:EE:03"})
        self.assertEqual(code, 200)
        self.assertTrue(any("identify-speaker.sh" in c[0] and "--mac" in c for c in self.commands))

        # Assign connected speaker to RL, then swap FL <-> RL without duplicating MACs
        code, res, _ = self._req(
            "/api/bluetooth/assign",
            method="POST",
            body={"mac": "AA:BB:CC:DD:EE:03", "channel": "RL"},
        )
        self.assertEqual(code, 200)
        saved = parse_shell_kv(self.tmp / "config" / "speakers.local")
        self.assertEqual(saved["SPEAKER_RL_MAC"], "AA:BB:CC:DD:EE:03")

        code, res, _ = self._req(
            "/api/bluetooth/assign",
            method="POST",
            body={"mac": "AA:BB:CC:DD:EE:03", "channel": "FL"},
        )
        self.assertEqual(code, 200)
        saved = parse_shell_kv(self.tmp / "config" / "speakers.local")
        self.assertEqual(saved["SPEAKER_FL_MAC"], "AA:BB:CC:DD:EE:03")
        self.assertEqual(saved["SPEAKER_RL_MAC"], "AA:BB:CC:DD:EE:01")

        # Invalid MAC rejected
        code, err, _ = self._req(
            "/api/bluetooth/pair",
            method="POST",
            body={"channel": "RL", "mac": "not-a-mac"},
        )
        self.assertEqual(code, 400)
        self.assertFalse(err["ok"])

        # Forget by MAC clears slot
        code, res, _ = self._req("/api/bluetooth/forget", method="POST", body={"mac": "AA:BB:CC:DD:EE:03"})
        self.assertEqual(code, 200)
        saved = parse_shell_kv(self.tmp / "config" / "speakers.local")
        self.assertEqual(saved["SPEAKER_FL_MAC"], "")

    def test_eq_presets_custom_bands_and_engine_settings(self) -> None:
        # Status includes curated KALLSUP EQ presets and stability profiles
        code, status, _ = self._req("/api/status")
        self.assertEqual(code, 200)
        self.assertIn("kallsup_cinema", status["eq_presets"])
        self.assertIn("kallsup_dialogue", status["eq_presets"])
        self.assertIn("balanced", status["stability_profiles"])

        # Applying an EQ preset persists all band values + HPF + preamp and updates LIVE via pw-cli (zero reload, zero drop!)
        code, res, _ = self._req("/api/settings", method="POST", body={"eq": {"preset": "kallsup_music"}})
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["eq"]["preset"], "kallsup_music")
        self.assertEqual(res["settings"]["eq"]["hpf_hz"], 95)
        self.assertEqual(res["settings"]["eq"]["bands"]["160"], 2.5)
        self.assertIn("--apply-live", res["applied_flags"])
        self.assertNotIn("--restart-pipewire", res["applied_flags"])
        self.assertNotIn("--restart-shairport", res["applied_flags"])

        # Custom EQ bands switch preset to "custom"
        code, res, _ = self._req(
            "/api/settings",
            method="POST",
            body={"eq": {"hpf_hz": 115, "preamp_db": -2.5, "bands": {"3200": -4.0, "8000": 1.5}}},
        )
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["eq"]["preset"], "custom")
        self.assertEqual(res["settings"]["eq"]["hpf_hz"], 115)
        self.assertEqual(res["settings"]["eq"]["bands"]["3200"], -4.0)

        # Out-of-range EQ band rejected
        code, err, _ = self._req("/api/settings", method="POST", body={"eq": {"bands": {"160": 20.0}}})
        self.assertEqual(code, 400)
        self.assertFalse(err["ok"])

        # Mute, custom rear gain, room geometry, stability profile, and test_sweep
        code, res, _ = self._req(
            "/api/settings",
            method="POST",
            body={
                "master_muted": True,
                "rear_gain_db": -3.5,
                "room": {"width_m": 4.0, "length_m": 5.0, "seat_depth_pct": 62},
                "stability_profile": "high_stability",
            },
        )
        self.assertEqual(code, 200)
        self.assertTrue(res["settings"]["master_muted"])
        self.assertEqual(res["settings"]["rear_preset"], "custom")
        self.assertEqual(res["settings"]["rear_gain_db"], -3.5)
        self.assertEqual(res["settings"]["room"]["width_m"], 4.0)
        self.assertEqual(res["settings"]["stability_profile"], "high_stability")

        code, res, _ = self._req("/api/action", method="POST", body={"action": "test_sweep"})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])

        # Surround demo start & stop actions
        code, res, _ = self._req("/api/action", method="POST", body={"action": "demo_start"})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        self.assertTrue(any("surround-demo.py" in " ".join(c) and "--play" in c for c in self.commands))

        code, res, _ = self._req("/api/action", method="POST", body={"action": "demo_stop"})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        self.assertTrue(any("surround-demo.py" in " ".join(c) and "--stop" in c for c in self.commands))

        # Center Front / Sub (FC - Soundcore Boom 2) 2-way LR4 settings & assignment (all live!)
        code, res, _ = self._req(
            "/api/settings",
            method="POST",
            body={"fc_mode": "sub_only", "fc_crossover_hz": 120, "fc_sub_db": 3.5, "fc_center_db": -6.0, "speakers": {"FC": {"trim_db": 2.0, "delay_ms": 15}}},
        )
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["fc_mode"], "sub_only")
        self.assertEqual(res["settings"]["fc_crossover_hz"], 120)
        self.assertEqual(res["settings"]["fc_sub_db"], 3.5)
        self.assertEqual(res["settings"]["fc_center_db"], -6.0)
        self.assertEqual(res["settings"]["speakers"]["FC"]["trim_db"], 2.0)
        self.assertEqual(res["settings"]["speakers"]["FC"]["delay_ms"], 15)
        self.assertIn("--apply-live", res["applied_flags"])
        self.assertNotIn("--restart-pipewire", res["applied_flags"])

        # Save, recall, and delete custom EQ + Boom 2 profiles
        code, res, _ = self._req("/api/eq/profiles", method="POST", body={"name": "Movie Bass"})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        pid = res["profile"]["id"]
        self.assertEqual(res["profile"]["fc_sub_db"], 3.5)
        self.assertEqual(res["settings"]["eq"]["preset"], f"user:{pid}")

        # Switch away then recall custom profile in 1 tap (restores BOTH KALLSUP EQ and Boom 2 settings!)
        self._req("/api/settings", method="POST", body={"eq": {"preset": "flat"}, "fc_sub_db": 0.0})
        code, res, _ = self._req("/api/settings", method="POST", body={"eq": {"preset": f"user:{pid}"}})
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["eq"]["preset"], f"user:{pid}")
        self.assertEqual(res["settings"]["fc_sub_db"], 3.5)

        code, res, _ = self._req("/api/eq/profiles/delete", method="POST", body={"id": pid})
        self.assertEqual(code, 200)
        self.assertEqual(len(res["custom_eq_profiles"]), 0)

        code, res, _ = self._req(
            "/api/bluetooth/assign",
            method="POST",
            body={"mac": "AA:BB:CC:DD:EE:09", "channel": "FC"},
        )
        self.assertEqual(code, 200)
        saved = parse_shell_kv(self.tmp / "config" / "speakers.local")
        self.assertEqual(saved["SPEAKER_FC_MAC"], "AA:BB:CC:DD:EE:09")

        # Auto Boom 2 EQ toggle & Cinema 3D upmix mode persist cleanly
        code, res, _ = self._req("/api/settings", method="POST", body={"eq": {"auto_boom": False}})
        self.assertEqual(code, 200)
        self.assertFalse(res["settings"]["eq"]["auto_boom"])
        code, res, _ = self._req("/api/settings", method="POST", body={"eq": {"auto_boom": True}})
        self.assertEqual(code, 200)
        self.assertTrue(res["settings"]["eq"]["auto_boom"])
        code, res, _ = self._req("/api/settings", method="POST", body={"upmix_mode": "cinema_3d"})
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["upmix_mode"], "cinema_3d")
        self.assertIn("--render-pipewire", res["applied_flags"])
        self.assertIn("--render-shairport", res["applied_flags"])

        # Live speaker delay update uses --apply-live (zero reload, zero drop!) and accepts up to 250 ms
        code, res, _ = self._req("/api/settings", method="POST", body={"speakers": {"FC": {"delay_ms": 180}}})
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["speakers"]["FC"]["delay_ms"], 180)
        self.assertIn("--apply-live", res["applied_flags"])
        self.assertNotIn("--restart-pipewire", res["applied_flags"])

        # Live sync clicks action & phone-mic chirp analyzer
        code, res, _ = self._req("/api/action", method="POST", body={"action": "sync_clicks:fl-fc"})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        code, res, _ = self._req("/api/action", method="POST", body={"action": "sync_clicks_stop"})
        self.assertEqual(code, 200)

        # Synthetic 5-speaker phone-mic recording test with 220 Hz wake-up hum + double-chirp FL anchor (±1 ms)
        import array, importlib.util, math
        spec = importlib.util.spec_from_file_location("sync_tools", str(REPO_DIR / "scripts" / "sync-tools.py"))
        sync_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(sync_mod)
        for sr in (48000, 44100):
            chirp = sync_mod.generate_chirp(sr)
            total = int(sr * 7.2)
            rec = array.array("h", [int(400 * math.sin(2.0 * math.pi * 220.0 * i / sr)) for i in range(total)])
            # Simulate realistic 1.35s startup delay + FL=0ms, FR=+10ms, RL=+30ms, RR=+20ms, FC=-90ms (Boom 2 faster!)
            offsets = {"FL": 0, "FR": 10, "RL": 30, "RR": 20, "FC": -90}
            t_anchor = 1.350
            for dt_s in (0.0, sync_mod.ANCHOR_PAIR_GAP_S):
                start = int((t_anchor + dt_s) * sr)
                for j, val in enumerate(chirp):
                    rec[start + j] = max(-32767, min(32767, rec[start + j] + int(val * 22000)))
            for ch in ("FR", "RL", "RR", "FC"):
                start = int((t_anchor + sync_mod.CHIRP_OFFSETS_S[ch] + offsets[ch] / 1000.0) * sr)
                for j, val in enumerate(chirp):
                    rec[start + j] = max(-32767, min(32767, rec[start + j] + int(val * 22000)))
            res_sync = sync_mod.analyze_phone_recording(
                rec.tobytes(), sr, list(sync_mod.CHIRP_ORDER), {c: 0 for c in sync_mod.CHIRP_ORDER}
            )
            self.assertTrue(res_sync["ok"])
            self.assertEqual(res_sync["detected_count"], 5)
            nd = res_sync["new_delays_ms"]
            self.assertAlmostEqual(nd["RL"], 0, delta=2)
            self.assertAlmostEqual(nd["FL"], 30, delta=2)
            self.assertAlmostEqual(nd["FR"], 20, delta=2)
            self.assertAlmostEqual(nd["RR"], 10, delta=2)
            self.assertAlmostEqual(nd["FC"], 120, delta=2)

        # C2: Missing FC MUST raise ValueError instead of partially applying mixed reference delays!
        sr = 48000
        chirp = sync_mod.generate_chirp(sr)
        rec_miss = array.array("h", [0] * int(sr * 7.2))
        for dt_s in (0.0, sync_mod.ANCHOR_PAIR_GAP_S):
            start = int((1.35 + dt_s) * sr)
            for j, val in enumerate(chirp):
                rec_miss[start + j] = int(val * 22000)
        for ch in ("FR", "RL", "RR"):
            start = int((1.35 + sync_mod.CHIRP_OFFSETS_S[ch]) * sr)
            for j, val in enumerate(chirp):
                rec_miss[start + j] = int(val * 22000)
        with self.assertRaises(ValueError) as ctx:
            sync_mod.analyze_phone_recording(rec_miss.tobytes(), sr, list(sync_mod.CHIRP_ORDER))
        self.assertIn("FC", str(ctx.exception))

        # Silence auto-disconnect setting validation & persistence
        code, res, _ = self._req("/api/settings", method="POST", body={"idle_disconnect_min": 5})
        self.assertEqual(code, 200)
        self.assertEqual(res["settings"]["idle_disconnect_min"], 5)
        code, err, _ = self._req("/api/settings", method="POST", body={"idle_disconnect_min": 999})
        self.assertEqual(code, 400)
        self.assertFalse(err["ok"])

        # Power Standby / Wake API + Standby playback refusal + CSRF Content-Type guard (H3)
        code, res, _ = self._req("/api/power", method="POST", body={"mode": "standby"})
        self.assertEqual(code, 200)
        self.assertEqual(res["power"]["state"], "standby")
        code, err, _ = self._req("/api/action", method="POST", body={"action": "demo_start"})
        self.assertEqual(code, 400)
        self.assertIn("Turn On", err["error"])
        code, res, _ = self._req("/api/power", method="POST", body={"mode": "on"})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])

        req = urllib.request.Request(
            f"http://127.0.0.1:{self.port}/api/action",
            data=b'{"action":"reboot"}',
            method="POST",
            headers={"Content-Type": "text/plain"},
        )
        with self.assertRaises(urllib.error.HTTPError) as http_ctx:
            urllib.request.urlopen(req, timeout=5)
        self.assertEqual(http_ctx.exception.code, 415)


if __name__ == "__main__":
    unittest.main()
