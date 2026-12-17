#!/usr/bin/env python3
"""3X-ui-vit — Loopback MTR diagnostics HTTP service.

Binds strictly to 127.0.0.1. Accepts:
  GET  /api/ip   -> returns client IP observed via X-Real-IP
  POST /api/mtr  -> runs mtr against the caller's validated public IP (1..100 packets)

Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import logging
import os
import re
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from urllib.parse import parse_qs, urlparse

MIN_PACKETS = 1
MAX_PACKETS = 100
DEFAULT_PACKETS = 5
MTR_TIMEOUT_SEC = 360
RATE_WINDOW_SEC = 60
RATE_LIMIT_MAX = 3
MAX_RATE_STORE_KEYS = 256
MAX_BODY_BYTES = 256
MTR_BIN = "/usr/bin/mtr"

logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    stream=sys.stderr,
)
log = logging.getLogger("vit-mtr")

_rate_lock = Lock()
_rate_hits: dict[str, list[float]] = {}


def check_rate_limit(client_ip: str, now: float | None = None) -> bool:
    """Allow up to RATE_LIMIT_MAX requests per RATE_WINDOW_SEC per IP with bounded memory."""
    ts = time.monotonic() if now is None else now
    with _rate_lock:
        if len(_rate_hits) > MAX_RATE_STORE_KEYS:
            expired = [
                ip
                for ip, stamps in _rate_hits.items()
                if not any(ts - s < RATE_WINDOW_SEC for s in stamps)
            ]
            for ip in expired:
                del _rate_hits[ip]
        recent = [s for s in _rate_hits.get(client_ip, []) if ts - s < RATE_WINDOW_SEC]
        if len(recent) >= RATE_LIMIT_MAX:
            _rate_hits[client_ip] = recent
            return False
        recent.append(ts)
        _rate_hits[client_ip] = recent
    return True


def validate_public_ip(raw: str) -> str:
    """Ensure the IP is a globally routable unicast address (blocks SSRF / LAN probes)."""
    cleaned = raw.strip()
    if cleaned.startswith("[") and cleaned.endswith("]"):
        cleaned = cleaned[1:-1]
    if cleaned.lower().startswith("::ffff:"):
        cleaned = cleaned[7:]
    try:
        addr = ipaddress.ip_address(cleaned)
    except ValueError as exc:
        raise ValueError(f"Invalid IP address: {raw!r}") from exc

    if not addr.is_global:
        raise ValueError(f"Non-public IP address rejected: {addr}")
    return str(addr)


def parse_packet_count(raw: str) -> int:
    """Validate packet count in range 1..100."""
    text = raw.strip()
    if not re.fullmatch(r"[0-9]{1,3}", text):
        raise ValueError("Packet count must be an integer between 1 and 100")
    value = int(text)
    if not (MIN_PACKETS <= value <= MAX_PACKETS):
        raise ValueError(f"Packet count must be between {MIN_PACKETS} and {MAX_PACKETS}")
    return value


def parse_content_length(header_val: str | None) -> int:
    """Safely parse Content-Length header; raises ValueError on invalid/negative/oversized."""
    if header_val is None or header_val.strip() == "":
        return 0
    try:
        length = int(header_val.strip())
    except ValueError as exc:
        raise ValueError("Invalid Content-Length header") from exc
    if length < 0 or length > MAX_BODY_BYTES:
        raise ValueError("Request body size out of bounds")
    return length


def execute_mtr(target_ip: str, count: int) -> dict:
    if not os.path.isfile(MTR_BIN):
        return {"ok": False, "error": "mtr binary is not installed", "output": ""}
    cmd = [
        MTR_BIN,
        "--report",
        "--report-wide",
        "--no-dns",
        "--max-ttl",
        "30",
        "--report-cycles",
        str(count),
        "--",
        target_ip,
    ]
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=MTR_TIMEOUT_SEC,
            stdin=subprocess.DEVNULL,
            env={"PATH": "/usr/bin:/bin", "HOME": "/tmp"},
        )
        if proc.returncode != 0:
            return {
                "ok": False,
                "error": f"mtr exited {proc.returncode}: {(proc.stderr or '')[:400]}",
                "output": proc.stdout or "",
            }
        return {"ok": True, "output": proc.stdout or "", "error": ""}
    except subprocess.TimeoutExpired:
        return {"ok": False, "error": "mtr timed out", "output": ""}
    except Exception as exc:
        log.error("mtr error: %s", exc)
        return {"ok": False, "error": "internal diagnostics error", "output": ""}


class DiagnosticsHandler(BaseHTTPRequestHandler):
    def log_message(self, fmt: str, *args) -> None:
        log.debug("http: " + fmt, *args)

    def _client_ip(self) -> str:
        real_ip = self.headers.get("X-Real-IP", "").strip()
        if real_ip:
            return real_ip
        xff = self.headers.get("X-Forwarded-For", "").strip()
        if xff:
            return xff.split(",")[0].strip()
        return self.client_address[0]

    def _send_json(self, status: int, data: dict) -> None:
        payload = json.dumps(data).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(payload)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.wfile.write(payload)

    def do_GET(self) -> None:
        path = urlparse(self.path).path
        if path == "/api/ip" or path.endswith("/api/ip"):
            self._send_json(200, {"ip": self._client_ip()})
            return
        self._send_json(404, {"error": "not found"})

    def do_POST(self) -> None:
        path = urlparse(self.path).path
        if not (path == "/api/mtr" or path.endswith("/api/mtr")):
            self._send_json(404, {"error": "not found"})
            return

        raw_ip = self._client_ip()
        if not check_rate_limit(raw_ip):
            self._send_json(429, {"error": "Rate limit exceeded; retry in 60 seconds"})
            return

        try:
            target_ip = validate_public_ip(raw_ip)
            length = parse_content_length(self.headers.get("Content-Length"))
        except ValueError as exc:
            self._send_json(400, {"error": str(exc)})
            return

        body = self.rfile.read(length).decode("utf-8", errors="replace") if length else ""
        try:
            ctype = self.headers.get("Content-Type", "")
            if ctype.startswith("application/json"):
                parsed = json.loads(body) if body else {}
                raw_count = str(parsed.get("count", DEFAULT_PACKETS))
            else:
                params = parse_qs(body)
                raw_count = params.get("count", [str(DEFAULT_PACKETS)])[0]
            count = parse_packet_count(raw_count)
        except (ValueError, json.JSONDecodeError, AttributeError) as exc:
            self._send_json(400, {"error": f"Invalid parameters: {exc}"})
            return

        result = execute_mtr(target_ip, count)
        result["target"] = target_ip
        result["count"] = count
        self._send_json(200 if result["ok"] else 500, result)


def main() -> int:
    parser = argparse.ArgumentParser(description="3X-ui-vit loopback MTR diagnostics backend")
    parser.add_argument("--port", type=int, default=48080)
    args = parser.parse_args()
    if not (1024 <= args.port <= 65535):
        raise SystemExit("Port must be in range 1024..65535")
    srv = ThreadingHTTPServer(("127.0.0.1", args.port), DiagnosticsHandler)
    srv.daemon_threads = True
    log.info("Listening on 127.0.0.1:%d", args.port)
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
