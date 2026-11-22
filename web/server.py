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
import sys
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

    def __init__(
        self,
        server_address: Tuple[str, int],
        backend: SurroundBackend,
        static_dir: pathlib.Path = STATIC_DIR,
    ) -> None:
        super().__init__(server_address, SurroundRequestHandler)
        self.backend = backend
        self.static_dir = static_dir
        cfg = backend.get_web_config()
        self.lan_only = cfg.get("WEB_LAN_ONLY", "1") != "0"
        self.session_secret = cfg.get("WEB_SESSION_SECRET") or secrets.token_hex(32)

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

    def _read_json_body(self) -> Dict[str, Any]:
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0 or length > 65536:
            return {}
        raw = self.rfile.read(length)
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            raise ValueError("JSON body must be an object")
        return data

    def _serve_static(self, rel_path: str) -> None:
        clean = "index.html" if rel_path in ("", "/") else rel_path.lstrip("/")
        target = (self.server.static_dir / clean).resolve()
        if not str(target).startswith(str(self.server.static_dir.resolve())) or not target.is_file():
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

    def do_POST(self) -> None:
        if not self._check_lan():
            return
        path = urlparse(self.path).path

        try:
            body = self._read_json_body()
        except Exception as exc:
            self._send_json({"ok": False, "error": f"Invalid JSON: {exc}"}, HTTPStatus.BAD_REQUEST)
            return

        if path == "/api/auth/login":
            pin = str(body.get("pin", ""))
            if not verify_pin(pin, self.server.pin_hash()):
                self._send_json({"ok": False, "error": "Incorrect PIN"}, HTTPStatus.UNAUTHORIZED)
                return
            token = self.server.make_session_token()
            cookie = f"{COOKIE_NAME}={token}; Path=/; HttpOnly; SameSite=Strict; Max-Age=2592000"
            self._send_json({"ok": True, "authenticated": True}, extra_headers={"Set-Cookie": cookie})
            return

        if path == "/api/auth/logout":
            cookie = f"{COOKIE_NAME}=; Path=/; HttpOnly; SameSite=Strict; Max-Age=0"
            self._send_json({"ok": True, "authenticated": False}, extra_headers={"Set-Cookie": cookie})
            return

        if not self._is_authenticated():
            self._send_json({"ok": False, "error": "PIN required", "pin_required": True}, HTTPStatus.UNAUTHORIZED)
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

        self._send_json({"ok": False, "error": "Unknown endpoint"}, HTTPStatus.NOT_FOUND)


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
    sys.stderr.write(f"[web] AirPlay Surround UI listening on http://{host}:{port} (lan_only={server.lan_only})\n")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
