#!/usr/bin/env python3
"""3X-ui-vit — Provision 3x-ui SQLite settings and VLESS REALITY / XHTTP inbounds.

Reads configuration JSON from stdin to avoid exposing secrets in argv/ps.
Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)
"""

from __future__ import annotations

import json
import re
import secrets
import sqlite3
import subprocess
import sys
import urllib.parse
import uuid


def generate_x25519(xray_bin: str) -> tuple[str, str]:
    """Run `xray x25519` and parse both legacy (Private/Public key) and Xray 25+ (PrivateKey/Password) output."""
    proc = subprocess.run(
        [xray_bin, "x25519"],
        capture_output=True,
        text=True,
        timeout=15,
        check=True,
        stdin=subprocess.DEVNULL,
    )
    out = proc.stdout
    priv = re.search(r"Private\s*key:\s*(\S+)", out, re.I)
    pub = re.search(r"(?:Public\s*key|Password(?:\s*\(Public\s*Key\))?):\s*(\S+)", out, re.I)
    if not priv or not pub:
        raise RuntimeError(f"Unable to parse xray x25519 output: {out!r}")
    return priv.group(1), pub.group(1)


def upsert_setting(cur: sqlite3.Cursor, key: str, value: str) -> None:
    cur.execute("SELECT id FROM settings WHERE key = ?", (key,))
    row = cur.fetchone()
    if row:
        cur.execute("UPDATE settings SET value = ? WHERE id = ?", (value, row[0]))
    else:
        cur.execute("INSERT INTO settings (key, value) VALUES (?, ?)", (key, value))


def _ensure_bt_block_template(cur: sqlite3.Cursor) -> str:
    """Return xrayTemplateConfig JSON with a BitTorrent -> blackhole routing rule."""
    cur.execute("SELECT value FROM settings WHERE key = 'xrayTemplateConfig'")
    row = cur.fetchone()
    tpl: dict
    if row and row[0]:
        try:
            parsed = json.loads(row[0])
            tpl = parsed if isinstance(parsed, dict) else {}
        except json.JSONDecodeError:
            tpl = {}
    else:
        tpl = {}

    if "log" not in tpl:
        tpl["log"] = {"loglevel": "warning"}
    if not tpl.get("outbounds"):
        tpl["outbounds"] = [
            {"protocol": "freedom", "tag": "direct"},
            {"protocol": "blackhole", "tag": "blocked"},
        ]

    # Reuse existing blackhole outbound tag if present
    block_tag = "blocked"
    for ob in tpl["outbounds"]:
        if isinstance(ob, dict) and ob.get("protocol") == "blackhole" and ob.get("tag"):
            block_tag = ob["tag"]
            break
    else:
        tpl["outbounds"].append({"protocol": "blackhole", "tag": block_tag})

    routing = tpl.setdefault("routing", {})
    routing.setdefault("domainStrategy", "IPIfNonMatch")
    rules = routing.setdefault("rules", [])
    has_bt = any(
        isinstance(r, dict) and "bittorrent" in (r.get("protocol") or [])
        for r in rules
    )
    if not has_bt:
        rules.append(
            {
                "type": "field",
                "protocol": ["bittorrent"],
                "outboundTag": block_tag,
            }
        )
    return json.dumps(tpl, indent=2)


def provision(cfg: dict) -> dict:
    db_path = cfg["db_path"]
    xray_bin = cfg["xray_bin"]
    panel_domain = cfg["panel_domain"]
    reality_domain = cfg["reality_domain"]
    panel_port = int(cfg["panel_port"])
    panel_path = cfg["panel_path"].strip("/")
    sub_port = int(cfg["sub_port"])
    sub_path = cfg["sub_path"].strip("/")
    reality_port = int(cfg["reality_port"])
    reality_cover_port = int(cfg["reality_cover_port"])
    xhttp_port = int(cfg["xhttp_port"])
    xhttp_path = cfg["xhttp_path"].strip("/")
    client_email = cfg.get("client_email", "vit-main")
    reality_flow = cfg.get("reality_flow", "xtls-rprx-vision")
    if reality_flow not in ("xtls-rprx-vision", "xtls-rprx-vision-udp443"):
        raise ValueError(f"Unsupported reality_flow: {reality_flow!r}")
    xhttp_mode = cfg.get("xhttp_mode", "auto")
    if xhttp_mode not in ("auto", "packet-up", "stream-up", "stream-one"):
        raise ValueError(f"Unsupported xhttp_mode: {xhttp_mode!r}")
    xhttp_xmux = bool(cfg.get("xhttp_xmux", True))
    block_bittorrent = bool(cfg.get("block_bittorrent", True))

    priv_key, pub_key = generate_x25519(xray_bin)
    client_uuid_reality = str(uuid.uuid4())
    client_uuid_xhttp = str(uuid.uuid4())
    sub_id = secrets.token_hex(12)
    short_id = secrets.token_hex(4)

    reality_settings_json = json.dumps(
        {
            "clients": [
                {
                    "id": client_uuid_reality,
                    "flow": reality_flow,
                    "email": f"{client_email}-reality",
                    "limitIp": 0,
                    "totalGB": 0,
                    "expiryTime": 0,
                    "enable": True,
                    "subId": sub_id,
                    "reset": 0,
                }
            ],
            "decryption": "none",
            "fallbacks": [],
        },
        separators=(",", ":"),
    )

    reality_stream_json = json.dumps(
        {
            "network": "tcp",
            "security": "reality",
            "externalProxy": [
                {
                    "forceTls": "same",
                    "dest": reality_domain,
                    "port": 443,
                    "remark": "REALITY",
                }
            ],
            "realitySettings": {
                "show": False,
                "xver": 1,
                "target": f"127.0.0.1:{reality_cover_port}",
                "serverNames": [reality_domain],
                "privateKey": priv_key,
                "minClientVer": "",
                "maxClientVer": "",
                "maxTimediff": 0,
                "shortIds": [short_id],
                "settings": {
                    "publicKey": pub_key,
                    "fingerprint": "chrome",
                    "serverName": reality_domain,
                    "spiderX": "/",
                },
            },
            "tcpSettings": {
                "acceptProxyProtocol": True,
                "header": {"type": "none"},
            },
        },
        separators=(",", ":"),
    )

    xhttp_settings_json = json.dumps(
        {
            "clients": [
                {
                    "id": client_uuid_xhttp,
                    "flow": "",
                    "email": f"{client_email}-xhttp",
                    "limitIp": 0,
                    "totalGB": 0,
                    "expiryTime": 0,
                    "enable": True,
                    "subId": sub_id,
                    "reset": 0,
                }
            ],
            "decryption": "none",
            "fallbacks": [],
        },
        separators=(",", ":"),
    )

    xhttp_settings_obj: dict = {
        "path": f"/{xhttp_path}",
        "host": panel_domain,
        "mode": xhttp_mode,
        "xPaddingBytes": "100-1000",
    }
    if xhttp_mode == "packet-up":
        xhttp_settings_obj.update(
            {
                "scMaxEachPostBytes": 500000,
                "scMinPostsIntervalMs": "10-50",
                "scMaxBufferedPosts": 30,
            }
        )
    if xhttp_xmux:
        xhttp_settings_obj["xmux"] = {
            "maxConcurrency": "16-32",
            "maxConnections": 0,
            "cMaxReuseTimes": "64-128",
            "hMaxRequestTimes": "600-900",
            "hMaxReusableSecs": "1800-3000",
        }

    xhttp_stream_json = json.dumps(
        {
            "network": "xhttp",
            "security": "none",
            "externalProxy": [
                {
                    "forceTls": "tls",
                    "dest": panel_domain,
                    "port": 443,
                    "remark": "XHTTP",
                }
            ],
            "xhttpSettings": xhttp_settings_obj,
        },
        separators=(",", ":"),
    )

    sniffing_json = json.dumps(
        {
            "enabled": True,
            "destOverride": ["http", "tls", "quic", "fakedns"],
            "metadataOnly": False,
            "routeOnly": False,
        },
        separators=(",", ":"),
    )

    conn = sqlite3.connect(db_path)
    try:
        with conn:
            cur = conn.cursor()
            # Panel loopback binding & subscription settings
            settings_map = {
                "webListen": "127.0.0.1",
                "webPort": str(panel_port),
                "webBasePath": f"/{panel_path}/",
                "subEnable": "true",
                "subListen": "127.0.0.1",
                "subPort": str(sub_port),
                "subPath": f"/{sub_path}/",
                "subURI": f"https://{panel_domain}/{sub_path}/",
                "subDomain": panel_domain,
            }
            for k, v in settings_map.items():
                upsert_setting(cur, k, v)

            if block_bittorrent:
                upsert_setting(cur, "xrayTemplateConfig", _ensure_bt_block_template(cur))

            # Remove previous vit-managed inbounds cleanly if re-provisioning
            cur.execute(
                "DELETE FROM inbounds WHERE tag IN ('vit-vless-reality', 'vit-vless-xhttp')"
            )

            # Insert VLESS REALITY + VLESS XHTTP inbounds
            inbound_cols = {
                row[1] for row in cur.execute("PRAGMA table_info(inbounds)").fetchall()
            }
            base_rows = [
                (
                    "VLESS REALITY",
                    "127.0.0.1",
                    reality_port,
                    "vless",
                    reality_settings_json,
                    reality_stream_json,
                    "vit-vless-reality",
                    sniffing_json,
                ),
                (
                    "VLESS XHTTP",
                    "127.0.0.1",
                    xhttp_port,
                    "vless",
                    xhttp_settings_json,
                    xhttp_stream_json,
                    "vit-vless-xhttp",
                    sniffing_json,
                ),
            ]

            for remark, listen, port, proto, settings_j, stream_j, tag, sniff_j in base_rows:
                row_data = {
                    "user_id": 1,
                    "up": 0,
                    "down": 0,
                    "total": 0,
                    "remark": remark,
                    "enable": 1,
                    "expiry_time": 0,
                    "listen": listen,
                    "port": port,
                    "protocol": proto,
                    "settings": settings_j,
                    "stream_settings": stream_j,
                    "tag": tag,
                    "sniffing": sniff_j,
                }
                if "allocate" in inbound_cols:
                    row_data["allocate"] = json.dumps(
                        {"strategy": "always", "refresh": 5, "concurrency": 3},
                        separators=(",", ":"),
                    )
                cols = [c for c in row_data if c in inbound_cols]
                placeholders = ",".join("?" for _ in cols)
                cur.execute(
                    f"INSERT INTO inbounds ({','.join(cols)}) VALUES ({placeholders})",
                    [row_data[c] for c in cols],
                )
    finally:
        conn.close()

    reality_q = urllib.parse.urlencode(
        {
            "type": "tcp",
            "security": "reality",
            "pbk": pub_key,
            "fp": "chrome",
            "sni": reality_domain,
            "sid": short_id,
            "spx": "/",
            "flow": reality_flow,
        }
    )
    xhttp_q = urllib.parse.urlencode(
        {
            "type": "xhttp",
            "security": "tls",
            "sni": panel_domain,
            "host": panel_domain,
            "path": f"/{xhttp_path}",
            "mode": xhttp_mode,
            "fp": "chrome",
        }
    )

    return {
        "sub_id": sub_id,
        "public_key": pub_key,
        "short_id": short_id,
        "reality_flow": reality_flow,
        "xhttp_mode": xhttp_mode,
        "vless_reality_uri": f"vless://{client_uuid_reality}@{reality_domain}:443?{reality_q}#vit-reality",
        "vless_xhttp_uri": f"vless://{client_uuid_xhttp}@{panel_domain}:443?{xhttp_q}#vit-xhttp",
    }


def main() -> int:
    cfg = json.load(sys.stdin)
    result = provision(cfg)
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
