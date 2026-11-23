#!/usr/bin/env python3
"""Lightweight, zero-dependency HTTP server for the AirPlay Surround phone settings UI.

- Serves static PWA assets from web/static/
- Exposes JSON API under /api/*
- Restricts access to LAN IPs by default (RFC1918 + link-local + loopback)
- Supports optional PIN protection (PBKDF2-SHA256 hash in config/web.local)

Usage:
  python3 web/server.py
  python3 web/server.py --set-pin 1234
  python3 web/server.py --clear-pin
"""

from __future__ import annotations

import argparse
import getpass
import hashlib
import hmac
import http.cookies
import json
import mimetypes
import pathlib
import secrets
import socket
import ssl
import subprocess
import sys
import threading
import time
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, Optional, Tuple
from urllib.parse import urlparse

WEB_DIR = pathlib.Path(__file__).resolve().parent
REPO_DIR = WEB_DIR.parent
STATIC_DIR = WEB_DIR / "static"

if str(WEB_DIR) not in sys.path:
    sys.path.insert(0, str(WEB_DIR))

from backend import (  # noqa: E402
    SurroundBackend,
    hash_pin,
    is_lan_ip,
    update_shell_kv,
    verify_pin,
)

COOKIE_NAME = "airplay_surround_session"


class SurroundHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(
        self,
        server_address: Tuple[str, int],
        backend: SurroundBackend,
        static_dir: pathlib.Path = STATIC_DIR,
        ssl_context: Optional[ssl.SSLContext] = None,
    ) -> None:
        super().__init__(server_address, SurroundRequestHandler)
        self.backend = backend
        self.static_dir = static_dir
        self.ssl_context = ssl_context
        cfg = backend.get_web_config()
        self.lan_only = cfg.get("WEB_LAN_ONLY", "1") != "0"
        self.session_secret = cfg.get("WEB_SESSION_SECRET") or secrets.token_hex(32)
        self._login_failures: Dict[str, list[float]] = {}
        self._login_lock = threading.Lock()

    def finish_request(self, request: Any, client_address: Any) -> None:
        # Wrap TLS per-connection INSIDE the worker thread with a bounded timeout so a single
        # stalled iOS certificate warning can NEVER block the HTTPS accept loop (H8).
        request.settimeout(15.0)
        if self.ssl_context is not None:
            try:
                request = self.ssl_context.wrap_socket(request, server_side=True)
            except (ssl.SSLError, OSError):
                return
        super().finish_request(request, client_address)

    def check_login_rate_limit(self, ip: str) -> bool:
        now = time.time()
        with self._login_lock:
            hist = [t for t in self._login_failures.get(ip, []) if now - t < 60.0]
            self._login_failures[ip] = hist
            return len(hist) < 5

    def record_login_failure(self, ip: str) -> None:
        now = time.time()
        with self._login_lock:
            hist = [t for t in self._login_failures.get(ip, []) if now - t < 60.0]
            hist.append(now)
            self._login_failures[ip] = hist

    def pin_hash(self) -> str:
        return self.backend.get_web_config().get("WEB_PIN_HASH", "").strip()

    def make_session_token(self) -> str:
        nonce = secrets.token_hex(12)
        sig = hmac.new(
            self.session_secret.encode("utf-8"),
            nonce.encode("utf-8"),
            hashlib.sha256,
        ).hexdigest()
        return f"{nonce}.{sig}"

    def valid_session_token(self, token: str) -> bool:
        if "." not in token:
            return False
        nonce, sig = token.split(".", 1)
        expected = hmac.new(
            self.session_secret.encode("utf-8"),
            nonce.encode("utf-8"),
            hashlib.sha256,
        ).hexdigest()
        return hmac.compare_digest(sig, expected)


class SurroundRequestHandler(BaseHTTPRequestHandler):
    server: SurroundHTTPServer

    def log_message(self, fmt: str, *args: Any) -> None:
        # Compact structured log to stderr (captured by journald)
        sys.stderr.write(f"[web] {self.client_address[0]} - {fmt % args}\n")

    def _send_json(
        self,
        data: Dict[str, Any],
        status: int = HTTPStatus.OK,
        extra_headers: Optional[Dict[str, str]] = None,
    ) -> None:
        body = json.dumps(data).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _check_lan(self) -> bool:
        if not self.server.lan_only:
            return True
        client_ip = self.client_address[0]
        if not is_lan_ip(client_ip):
            self._send_json({"ok": False, "error": "LAN access only"}, HTTPStatus.FORBIDDEN)
            return False
        return True

    def _is_authenticated(self) -> bool:
        if not self.server.pin_hash():
            return True
        cookie_hdr = self.headers.get("Cookie", "")
        if not cookie_hdr:
            return False
        jar = http.cookies.SimpleCookie()
        try:
            jar.load(cookie_hdr)
        except http.cookies.CookieError:
            return False
        morsel = jar.get(COOKIE_NAME)
        return bool(morsel and self.server.valid_session_token(morsel.value))

    def _read_json_body(self, max_bytes: int = 65536) -> Dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0 or length > max_bytes:
            return {}
        raw = self.rfile.read(length)
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("JSON body must be an object")
        return data

    def _serve_static(self, rel_path: str) -> None:
        clean = "index.html" if rel_path in ("", "/") else rel_path.lstrip("/")
        static_root = self.server.static_dir.resolve()
        target = (static_root / clean).resolve()
        if not target.is_relative_to(static_root) or not target.is_file():
            self._send_json({"ok": False, "error": "Not found"}, HTTPStatus.NOT_FOUND)
            return
        mime, _ = mimetypes.guess_type(str(target))
        if target.suffix == ".webmanifest":
            mime = "application/manifest+json"
        content = target.read_bytes()
        self.send_response(HTTPStatus.OK)
        self.send_header("Content-Type", f"{mime or 'application/octet-stream'}")
        self.send_header("Content-Length", str(len(content)))
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        self.wfile.write(content)

    def do_GET(self) -> None:
        if not self._check_lan():
            return
        path = urlparse(self.path).path

        if path == "/api/health":
            self._send_json({"ok": True})
            return

        if path == "/api/auth/state":
            pin_required = bool(self.server.pin_hash())
            self._send_json({
                "ok": True,
                "pin_required": pin_required,
                "authenticated": self._is_authenticated(),
            })
            return

        if path == "/api/status":
            if not self._is_authenticated():
                self._send_json({"ok": False, "error": "PIN required", "pin_required": True}, HTTPStatus.UNAUTHORIZED)
                return
            self._send_json(self.server.backend.get_status())
            return

        if path.startswith("/api/"):
            self._send_json({"ok": False, "error": "Unknown endpoint"}, HTTPStatus.NOT_FOUND)
            return

        self._serve_static(path)

    def _check_csrf(self) -> bool:
        """Block cross-site form/text CSRF attacks by requiring JSON Content-Type and same-host/LAN Origin (H3)."""
        ctype = (self.headers.get("Content-Type") or "").split(";", 1)[0].strip().lower()
        if ctype != "application/json":
            self._send_json({"ok": False, "error": "Content-Type must be application/json"}, HTTPStatus.UNSUPPORTED_MEDIA_TYPE)
            return False
        origin = (self.headers.get("Origin") or "").strip()
        if origin:
            parsed = urlparse(origin)
            orig_host = (parsed.hostname or "").lower()
            req_host = (self.headers.get("Host") or "").split(":", 1)[0].strip().lower()
            if orig_host and req_host and orig_host != req_host and not is_lan_ip(orig_host):
                self._send_json({"ok": False, "error": "Cross-origin request blocked"}, HTTPStatus.FORBIDDEN)
                return False
        return True

    def do_POST(self) -> None:
        if not self._check_lan():
            return
        if not self._check_csrf():
            return
        path = urlparse(self.path).path

        try:
            max_len = 4_000_000 if path == "/api/sync/analyze" else 65536
            body = self._read_json_body(max_bytes=max_len)
        except Exception as exc:
            self._send_json({"ok": False, "error": f"Invalid JSON: {exc}"}, HTTPStatus.BAD_REQUEST)
            return

        secure_attr = "; Secure" if self.server.ssl_context is not None else ""

        if path == "/api/auth/login":
            client_ip = self.client_address[0]
            if not self.server.check_login_rate_limit(client_ip):
                self._send_json({"ok": False, "error": "Too many attempts — wait 60 seconds"}, HTTPStatus.TOO_MANY_REQUESTS)
                return
            pin = str(body.get("pin", ""))
            if not verify_pin(pin, self.server.pin_hash()):
                self.server.record_login_failure(client_ip)
                self._send_json({"ok": False, "error": "Incorrect PIN"}, HTTPStatus.UNAUTHORIZED)
                return
            token = self.server.make_session_token()
            cookie = f"{COOKIE_NAME}={token}; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000{secure_attr}"
            self._send_json({"ok": True, "authenticated": True}, extra_headers={"Set-Cookie": cookie})
            return

        if path == "/api/auth/logout":
            cookie = f"{COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0{secure_attr}"
            self._send_json({"ok": True, "authenticated": False}, extra_headers={"Set-Cookie": cookie})
            return

        if not self._is_authenticated():
            self._send_json({"ok": False, "error": "PIN required", "pin_required": True}, HTTPStatus.UNAUTHORIZED)
            return

        if path == "/api/power":
            try:
                res = self.server.backend.set_power(str(body.get("mode", "")))
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/eq/profiles":
            try:
                res = self.server.backend.save_custom_eq_profile(
                    name=str(body.get("name", "")),
                    profile_id=str(body.get("id", "")) or None,
                )
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/eq/profiles/delete":
            try:
                res = self.server.backend.delete_custom_eq_profile(profile_id=str(body.get("id", "")))
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/settings":
            try:
                res = self.server.backend.update_settings(body)
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/action":
            action = str(body.get("action", "")).strip()
            try:
                res = self.server.backend.run_action(action)
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/scan":
            duration = body.get("duration", 8)
            try:
                res = self.server.backend.scan_bluetooth(duration_s=int(duration))
                self._send_json(res)
            except (ValueError, RuntimeError) as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/pair":
            try:
                res = self.server.backend.pair_speaker(
                    channel=str(body.get("channel", "")),
                    mac=str(body.get("mac", "")),
                )
                status = HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_GATEWAY
                self._send_json(res, status)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/unpair":
            try:
                res = self.server.backend.unpair_speaker(channel=str(body.get("channel", "")))
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/connect":
            try:
                res = self.server.backend.connect_bluetooth(mac=str(body.get("mac", "")))
                status = HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_GATEWAY
                self._send_json(res, status)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/assign":
            try:
                res = self.server.backend.assign_speaker(
                    mac=str(body.get("mac", "")),
                    channel=str(body.get("channel", "")),
                )
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/forget":
            try:
                res = self.server.backend.forget_mac(mac=str(body.get("mac", "")))
                self._send_json(res)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/bluetooth/identify":
            try:
                res = self.server.backend.identify_speaker(
                    channel=str(body.get("channel", "")),
                    mac=str(body.get("mac", "")),
                )
                status = HTTPStatus.OK if res.get("ok") else HTTPStatus.BAD_GATEWAY
                self._send_json(res, status)
            except ValueError as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/sync/chirp":
            try:
                res = self.server.backend.play_sync_chirps()
                self._send_json(res)
            except (ValueError, RuntimeError) as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/sync/analyze":
            try:
                res = self.server.backend.analyze_sync_recording(
                    pcm_b64=str(body.get("pcm_b64", "")),
                    sample_rate=int(body.get("sample_rate", 48000)),
                    apply=bool(body.get("apply", True)),
                )
                self._send_json(res)
            except (ValueError, RuntimeError) as exc:
                self._send_json({"ok": False, "error": str(exc)}, HTTPStatus.BAD_REQUEST)
            return

        self._send_json({"ok": False, "error": "Unknown endpoint"}, HTTPStatus.NOT_FOUND)


def ensure_self_signed_cert(cert_dir: pathlib.Path) -> Optional[Tuple[pathlib.Path, pathlib.Path]]:
    """Generate a local self-signed TLS cert (SAN: hostname.local + LAN IP) for HTTPS phone-mic sync."""
    cert_path = cert_dir / "tls.crt"
    key_path = cert_dir / "tls.key"
    if cert_path.is_file() and key_path.is_file():
        return cert_path, key_path
    cert_dir.mkdir(parents=True, exist_ok=True)
    hostname = socket.gethostname()
    sans = [f"DNS:{hostname}.local", f"DNS:{hostname}", "DNS:localhost", "IP:127.0.0.1"]
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("192.168.0.1", 80))
        lan_ip = s.getsockname()[0]
        s.close()
        if lan_ip and f"IP:{lan_ip}" not in sans:
            sans.append(f"IP:{lan_ip}")
    except Exception:
        pass
    cmd = [
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(key_path), "-out", str(cert_path),
        "-days", "1825", "-subj", f"/CN={hostname}.local",
        "-addext", f"subjectAltName={','.join(sans)}",
    ]
    try:
        res = subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=15)
        if res.returncode == 0 and cert_path.is_file() and key_path.is_file():
            return cert_path, key_path
    except Exception:
        pass
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description="AirPlay Surround phone-friendly settings server.")
    parser.add_argument("--host", default=None, help="Override bind host from config/web.local")
    parser.add_argument("--port", type=int, default=None, help="Override bind port from config/web.local")
    parser.add_argument("--set-pin", nargs="?", const="__PROMPT__", default=None, help="Set or update the web UI PIN")
    parser.add_argument("--clear-pin", action="store_true", help="Disable PIN authentication")
    args = parser.parse_args()

    backend = SurroundBackend(REPO_DIR)

    if args.clear_pin:
        update_shell_kv(
            REPO_DIR / "config" / "web.local",
            {"WEB_PIN_HASH": ""},
            template=REPO_DIR / "config" / "web.example",
        )
        print("PIN cleared in config/web.local")
        return 0

    if args.set_pin is not None:
        pin = getpass.getpass("Enter new PIN: ") if args.set_pin == "__PROMPT__" else args.set_pin
        if len(pin.strip()) < 4:
            print("PIN must be at least 4 characters.", file=sys.stderr)
            return 1
        update_shell_kv(
            REPO_DIR / "config" / "web.local",
            {"WEB_PIN_HASH": hash_pin(pin.strip())},
            template=REPO_DIR / "config" / "web.example",
        )
        print("PIN hash saved to config/web.local")
        return 0

    cfg = backend.get_web_config()
    host = args.host or cfg.get("WEB_BIND", "0.0.0.0")
    port = args.port or int(cfg.get("WEB_PORT", "8080"))

    server = SurroundHTTPServer((host, port), backend)
    https_server: Optional[SurroundHTTPServer] = None
    https_port = int(cfg.get("WEB_HTTPS_PORT", "8443"))
    if https_port > 0:
        cert_pair = ensure_self_signed_cert(pathlib.Path.home() / ".config" / "airplay-surround")
        if cert_pair:
            try:
                ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
                ctx.load_cert_chain(certfile=str(cert_pair[0]), keyfile=str(cert_pair[1]))
                https_server = SurroundHTTPServer((host, https_port), backend, ssl_context=ctx)
                threading.Thread(target=https_server.serve_forever, daemon=True).start()
                sys.stderr.write(f"[web] Companion HTTPS UI (for phone-mic sync) listening on https://{host}:{https_port}\n")
            except Exception as exc:
                sys.stderr.write(f"[web] HTTPS listener skipped: {exc}\n")
                https_server = None

    sys.stderr.write(f"[web] AirPlay Surround UI listening on http://{host}:{port} (lan_only={server.lan_only})\n")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
        if https_server:
            https_server.shutdown()
            https_server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
