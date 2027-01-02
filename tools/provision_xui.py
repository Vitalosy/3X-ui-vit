#!/usr/bin/env python3
"""3X-ui-vit — Provision 3x-ui SQLite settings and VLESS REALITY / XHTTP inbounds.

Reads configuration JSON from stdin to avoid exposing secrets in argv/ps.
Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)
"""

from __future__ import annotations

import base64
import datetime
import json
import random
import re
import secrets
import sqlite3
import subprocess
import sys
import urllib.parse
import urllib.request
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


def generate_vlessenc(xray_bin: str) -> tuple[str, str]:
    """Generate a VLESS Encryption X25519 (native) keypair using `xray vlessenc`."""
    proc = subprocess.run([xray_bin, "vlessenc"], capture_output=True, text=True, check=True)
    text = proc.stdout + "\n" + proc.stderr
    dec_val = ""
    enc_val = ""
    in_x25519 = False
    for raw in text.splitlines():
        line = raw.strip()
        if "Authentication:" in line:
            in_x25519 = "X25519" in line
            continue
        if not in_x25519:
            continue
        if line.startswith('"decryption":') or line.startswith("decryption:"):
            candidate = line.split(":", 1)[1].strip().strip('",')
            if candidate.startswith("mlkem768x25519plus.native."):
                dec_val = candidate
        elif line.startswith('"encryption":') or line.startswith("encryption:"):
            candidate = line.split(":", 1)[1].strip().strip('",')
            if candidate.startswith("mlkem768x25519plus.native."):
                enc_val = candidate
        if dec_val and enc_val:
            return dec_val, enc_val
    raise RuntimeError(f"Failed to parse X25519 keys from `{xray_bin} vlessenc`:\n{text}")


def build_selectel_cdn_inbound(
    cdn_domain: str,
    cdn_xhttp_port: int,
    client_email: str,
    sub_id: str,
    xray_bin: str,
) -> tuple[str, str, str, str]:
    """Build (settings_json, stream_json, client_uuid, vless_cdn_uri) for Selectel CDN XHTTP."""
    dec_key, enc_key = generate_vlessenc(xray_bin)
    client_uuid = str(uuid.uuid4())

    settings_json = json.dumps(
        {
            "clients": [
                {
                    "id": client_uuid,
                    "flow": "",
                    "email": f"{client_email}-cdn",
                    "limitIp": 0,
                    "totalGB": 0,
                    "expiryTime": 0,
                    "enable": True,
                    "subId": sub_id,
                    "reset": 0,
                }
            ],
            "decryption": dec_key,
            "fallbacks": [],
        },
        separators=(",", ":"),
    )

    stream_json = json.dumps(
        {
            "network": "xhttp",
            "security": "none",
            "externalProxy": [
                {
                    "forceTls": "tls",
                    "dest": cdn_domain,
                    "port": 443,
                    "remark": "Selectel CDN",
                }
            ],
            "xhttpSettings": {
                "path": "/api/stream",
                "mode": "packet-up",
                "xPaddingBytes": "100-1000",
                "xPaddingHeader": "X-Request-Meta",
                "xPaddingMethod": "tokenish",
                "xPaddingObfsMode": True,
                "xPaddingPlacement": "header",
            },
        },
        separators=(",", ":"),
    )

    extra_json = json.dumps(
        {
            "host": cdn_domain,
            "mode": "packet-up",
            "path": "/assets/player.js",
            "xPaddingBytes": "100-1000",
            "xPaddingHeader": "X-Request-Meta",
            "xPaddingMethod": "tokenish",
            "xPaddingObfsMode": True,
            "xPaddingPlacement": "header",
        },
        separators=(",", ":"),
    )

    cdn_q = urllib.parse.urlencode(
        {
            "type": "xhttp",
            "encryption": enc_key,
            "security": "tls",
            "sni": cdn_domain,
            "host": cdn_domain,
            "path": "/assets/player.js",
            "mode": "packet-up",
            "fp": "firefox",
            "alpn": "h2",
            "extra": extra_json,
        }
    )
    cdn_uri = f"vless://{client_uuid}@{cdn_domain}:443?{cdn_q}#Selectel%20CDN"
    return settings_json, stream_json, client_uuid, cdn_uri


def generate_wg_keypair(xray_bin: str) -> tuple[str, str]:
    """Generate a WireGuard/AmneziaWG base64 X25519 keypair using `xray x25519`."""
    priv_raw, pub_raw = generate_x25519(xray_bin)

    def _to_std_b64(val: str) -> str:
        padded = val + "=" * (-len(val) % 4)
        return base64.b64encode(base64.urlsafe_b64decode(padded)).decode("ascii")

    return _to_std_b64(priv_raw), _to_std_b64(pub_raw)


def generate_awg31_obfuscation() -> dict:
    """Generate valid AmneziaWG 3.0/3.1 obfuscation parameters matching 3x-ui 3.13+ rules."""
    rng = random.SystemRandom()

    def _ok(s: int, hdr: int, s4: int) -> bool:
        return (s + hdr - s4 - 32) % 16 != 0

    while True:
        s4 = rng.randint(12, 27)
        s1 = rng.randint(15, 150)
        s2 = rng.randint(15, 150)
        if s1 + 56 == s2:
            continue
        if not (_ok(s1, 148, s4) and _ok(s2, 92, s4)):
            continue
        s3 = rng.randint(12, 55)
        if not _ok(s3, 64, s4) or s3 + 64 == s2 + 92:
            continue
        break

    jmin = rng.randint(40, 89)
    jmax = jmin + rng.randint(50, 250)
    jc = rng.randint(3, 6)

    base = 5
    span = 536870910
    h_vals = {}
    for i, key in enumerate(("h1", "h2", "h3", "h4")):
        lo = base + i * span
        hi = lo + span - 1
        width = rng.randint(span // 32, span // 4)
        start = rng.randint(lo, hi - width)
        h_vals[key] = f"{start}-{start + width}"

    return {
        "jc": jc,
        "jmin": jmin,
        "jmax": jmax,
        "s1": s1,
        "s2": s2,
        "s3": s3,
        "s4": s4,
        **h_vals,
        "i1": f"<r {rng.randint(32, 256)}>",
        "i2": "",
        "i3": "",
        "i4": "",
        "i5": "",
        "headerProtectionKey": base64.b64encode(secrets.token_bytes(32)).decode("ascii"),
        "contentPaddingAddition": "",
        "rekeyAfterTime": "",
        "rekeyTimeout": "",
        "rejectAfterTime": "",
        "keepaliveTimeout": "",
        "maxHandshakeAttempts": "",
        "randomTrailers": False,
        "disableCookies": False,
    }


def upsert_setting(cur: sqlite3.Cursor, key: str, value: str) -> None:
    cur.execute("SELECT id FROM settings WHERE key = ?", (key,))
    row = cur.fetchone()
    if row:
        cur.execute("UPDATE settings SET value = ? WHERE id = ?", (value, row[0]))
    else:
        cur.execute("INSERT INTO settings (key, value) VALUES (?, ?)", (key, value))


def _ensure_routing_template(
    cur: sqlite3.Cursor,
    *,
    block_bittorrent: bool = True,
    block_private: bool = True,
    block_ads: bool = False,
    block_ru_outbound: bool = False,
) -> str:
    """Return xrayTemplateConfig JSON with idempotent default server-side blocking rules."""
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

    if block_bittorrent and not any(
        isinstance(r, dict) and "bittorrent" in (r.get("protocol") or [])
        for r in rules
    ):
        rules.append(
            {
                "type": "field",
                "protocol": ["bittorrent"],
                "outboundTag": block_tag,
            }
        )

    if block_private and not any(
        isinstance(r, dict) and "geoip:private" in (r.get("ip") or [])
        for r in rules
    ):
        rules.append(
            {
                "type": "field",
                "ip": ["geoip:private"],
                "outboundTag": block_tag,
            }
        )

    if block_ads and not any(
        isinstance(r, dict) and "geosite:category-ads-all" in (r.get("domain") or [])
        for r in rules
    ):
        rules.append(
            {
                "type": "field",
                "domain": ["geosite:category-ads-all"],
                "outboundTag": block_tag,
            }
        )

    if block_ru_outbound and not any(
        isinstance(r, dict) and "geosite:category-gov-ru" in (r.get("domain") or [])
        for r in rules
    ):
        rules.append(
            {
                "type": "field",
                "domain": ["geosite:category-gov-ru"],
                "outboundTag": block_tag,
            }
        )

    if block_ru_outbound and not any(
        isinstance(r, dict) and "geoip:ru" in (r.get("ip") or [])
        for r in rules
    ):
        rules.append(
            {
                "type": "field",
                "ip": ["geoip:ru"],
                "outboundTag": block_tag,
            }
        )

    return json.dumps(tpl, indent=2)


def register_warp_outbound(xray_bin: str) -> tuple[dict, str]:
    """Register a free Cloudflare WARP WireGuard profile and return (outbound_dict, warp_meta_json)."""
    priv_b64, pub_b64 = generate_wg_keypair(xray_bin)
    tos = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
    payload = json.dumps(
        {
            "key": pub_b64,
            "install_id": "",
            "fcm_token": "",
            "tos": tos,
            "model": "PC",
            "serial_number": "",
            "locale": "en_US",
        }
    ).encode("utf-8")

    req = urllib.request.Request(
        "https://api.cloudflareclient.com/v0a2158/reg",
        data=payload,
        headers={
            "Content-Type": "application/json; charset=UTF-8",
            "User-Agent": "okhttp/3.12.1",
            "CF-Client-Version": "a-6.11-2223",
        },
        method="POST",
    )
    resp = json.loads(urllib.request.urlopen(req, timeout=20).read().decode("utf-8"))
    cfg = resp["config"]
    peer = cfg["peers"][0]
    addrs = cfg["interface"]["addresses"]
    cid = cfg.get("client_id", "")
    reserved = list(base64.b64decode(cid)) if cid else [0, 0, 0]
    endpoint = peer["endpoint"]["host"]
    if ":" in endpoint:
        endpoint = f"{endpoint.rsplit(':', 1)[0]}:2408"

    outbound = {
        "tag": "warp",
        "protocol": "wireguard",
        "settings": {
            "secretKey": priv_b64,
            "address": [f"{addrs['v4']}/32", f"{addrs['v6']}/128"],
            "peers": [
                {
                    "publicKey": peer["public_key"],
                    "allowedIPs": ["0.0.0.0/0", "::/0"],
                    "endpoint": endpoint,
                }
            ],
            "reserved": reserved,
            "mtu": 1280,
        },
    }
    warp_meta = json.dumps(
        {
            "access_token": resp.get("token", ""),
            "device_id": resp.get("id", ""),
            "license_key": resp.get("account", {}).get("license", ""),
            "private_key": priv_b64,
        }
    )
    return outbound, warp_meta


def add_warp_to_template(
    cur: sqlite3.Cursor,
    warp_outbound: dict,
    warp_domains: list[str] | None = None,
) -> str:
    """Idempotently add the `warp` outbound and domain routing rule to xrayTemplateConfig."""
    domains = list(warp_domains or ["geosite:youtube"])
    row = cur.execute("SELECT value FROM settings WHERE key = 'xrayTemplateConfig'").fetchone()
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
    outbounds = tpl.setdefault("outbounds", [])
    if not outbounds:
        outbounds.extend(
            [
                {"protocol": "freedom", "tag": "direct"},
                {"protocol": "blackhole", "tag": "blocked"},
            ]
        )
    outbounds = [ob for ob in outbounds if not (isinstance(ob, dict) and ob.get("tag") == "warp")]
    outbounds.append(warp_outbound)
    tpl["outbounds"] = outbounds

    routing = tpl.setdefault("routing", {})
    routing.setdefault("domainStrategy", "IPIfNonMatch")
    rules = routing.setdefault("rules", [])
    rules = [
        r
        for r in rules
        if not (isinstance(r, dict) and r.get("outboundTag") == "warp" and r.get("domain"))
    ]
    rules.append({"type": "field", "domain": domains, "outboundTag": "warp"})
    routing["rules"] = rules
    return json.dumps(tpl, indent=2)


def fetch_roscomvpn_deeplink(client: str = "HAPP") -> str:
    """Fetch official RoscomVPN DEFAULT routing deeplink for HAPP or INCY (best-effort)."""
    url = f"https://raw.githubusercontent.com/hydraponique/roscomvpn-routing/main/{client}/DEFAULT.DEEPLINK"
    try:
        return urllib.request.urlopen(url, timeout=15).read().decode("utf-8").strip()
    except Exception as exc:  # pragma: no cover - network dependent
        print(f"[WARN] Could not fetch RoscomVPN {client} deeplink, skipping: {exc}", file=sys.stderr)
        return ""


def fetch_happ_roscomvpn_deeplink() -> str:
    """Backward-compatible wrapper for Happ DEFAULT routing deeplink."""
    return fetch_roscomvpn_deeplink("HAPP")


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
    enable_xhttp_vlessenc = bool(cfg.get("enable_xhttp_vlessenc", False))
    block_bittorrent = bool(cfg.get("block_bittorrent", True))
    block_private = bool(cfg.get("block_private", True))
    block_ads = bool(cfg.get("block_ads", False))
    block_ru_outbound = bool(cfg.get("block_ru_outbound", False))
    enable_warp = bool(cfg.get("enable_warp", False))
    warp_domains = cfg.get("warp_domains") or ["geosite:youtube"]
    sub_title = cfg.get("sub_title", "VPN")
    enable_happ_routing = bool(cfg.get("enable_happ_routing", False))
    happ_always_hwid = bool(cfg.get("happ_always_hwid", False))
    happ_routing_deeplink = cfg.get("happ_routing_deeplink", "")
    if enable_happ_routing and not happ_routing_deeplink:
        happ_routing_deeplink = fetch_roscomvpn_deeplink("HAPP")
    enable_incy_routing = bool(cfg.get("enable_incy_routing", False))
    incy_routing_deeplink = cfg.get("incy_routing_deeplink", "")
    if enable_incy_routing and not incy_routing_deeplink:
        incy_routing_deeplink = fetch_roscomvpn_deeplink("INCY")
    enable_hysteria2 = bool(cfg.get("enable_hysteria2", False))
    hy2_port = int(cfg.get("hy2_port", 443))
    hy2_password = cfg.get("hy2_password") or secrets.token_urlsafe(18)
    enable_amneziawg = bool(cfg.get("enable_amneziawg", False))
    awg_port = int(cfg.get("awg_port", 51820))
    awg_subnet_ip = cfg.get("awg_subnet_ip", "10.8.1.0")
    awg_subnet_cidr = int(cfg.get("awg_subnet_cidr", 24))
    awg_public_host = cfg.get("awg_public_host", reality_domain)
    enable_selectel_cdn = bool(cfg.get("enable_selectel_cdn", False))
    cdn_domain = str(cfg.get("cdn_domain", "")).strip()
    cdn_xhttp_port = int(cfg.get("cdn_xhttp_port", 0))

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

    xhttp_dec_key = "none"
    xhttp_enc_key = ""
    if enable_xhttp_vlessenc:
        xhttp_dec_key, xhttp_enc_key = generate_vlessenc(xray_bin)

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
            "decryption": xhttp_dec_key,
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
            "sockopt": {
                "trustedXForwardedFor": ["127.0.0.1"],
            },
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

    awg_server_priv = awg_server_pub = awg_client_priv = awg_client_pub = ""
    awg_obfs: dict = {}
    if enable_amneziawg:
        awg_server_priv, awg_server_pub = generate_wg_keypair(xray_bin)
        awg_client_priv, awg_client_pub = generate_wg_keypair(xray_bin)
        awg_obfs = generate_awg31_obfuscation()

    warp_outbound: dict | None = None
    warp_meta: str | None = None
    if enable_warp:
        try:
            warp_outbound, warp_meta = register_warp_outbound(xray_bin)
        except Exception as exc:  # pragma: no cover - network dependent
            print(f"[WARN] WARP registration failed, skipping: {exc}", file=sys.stderr)

    hy2_settings_json = json.dumps(
        {
            "version": 2,
            "clients": [
                {
                    "auth": hy2_password,
                    "email": f"{client_email}-hy2",
                    "limitIp": 0,
                    "totalGB": 0,
                    "expiryTime": 0,
                    "enable": True,
                    "subId": sub_id,
                    "reset": 0,
                }
            ],
        },
        separators=(",", ":"),
    )

    hy2_stream_json = json.dumps(
        {
            "network": "hysteria",
            "security": "tls",
            "hysteriaSettings": {
                "version": 2,
                "auth": "",
                "udpIdleTimeout": 60,
                "masquerade": {
                    "type": "proxy",
                    "url": f"http://127.0.0.1:{reality_cover_port + 1}",
                    "rewriteHost": True,
                },
            },
            "tlsSettings": {
                "serverName": reality_domain,
                "alpn": ["h3"],
                "certificates": [
                    {
                        "certificateFile": f"/etc/letsencrypt/live/{reality_domain}/fullchain.pem",
                        "keyFile": f"/etc/letsencrypt/live/{reality_domain}/privkey.pem",
                        "ocspStapling": 3600,
                    }
                ],
            },
        },
        separators=(",", ":"),
    )

    awg_client_ip = ".".join(awg_subnet_ip.split(".")[:3] + ["2"]) + "/32"
    awg_settings_json = ""
    if enable_amneziawg:
        awg_settings_json = json.dumps(
            {
                "server": {
                    "privateKey": awg_server_priv,
                    "publicKey": awg_server_pub,
                    "subnetIp": awg_subnet_ip,
                    "subnetCidr": awg_subnet_cidr,
                    "primaryDns": "1.1.1.1",
                    "secondaryDns": "8.8.8.8",
                    "externalInterface": "",
                    "kernelMode": False,
                    "ipv6Enabled": False,
                    "ipv6Subnet": "",
                    "ipv6ExternalInterface": "",
                    "mtu": 1420,
                    **awg_obfs,
                },
                "clients": [
                    {
                        "privateKey": awg_client_priv,
                        "publicKey": awg_client_pub,
                        "preSharedKey": "",
                        "allowedIPs": [awg_client_ip],
                        "email": f"{client_email}-awg",
                        "subId": sub_id,
                        "limitIp": 0,
                        "totalGB": 0,
                        "expiryTime": 0,
                        "enable": True,
                        "reset": 0,
                    }
                ],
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
                "subTitle": sub_title,
                "subUpdates": "12",
                "subShowIdentityOnAllLinks": "true",
                "subHappAutoConnect": "true",
                "subHappNotificationExpire": "true",
                "subHappExcludeApns": "true",
                "subHappPingType": "proxy",
            }
            if happ_always_hwid:
                settings_map["subHappAlwaysHwid"] = "true"
            if enable_happ_routing and happ_routing_deeplink:
                settings_map["subEnableRouting"] = "true"
                settings_map["subRoutingRules"] = happ_routing_deeplink
            if enable_incy_routing and incy_routing_deeplink:
                settings_map["subIncyEnableRouting"] = "true"
                settings_map["subIncyRoutingRules"] = incy_routing_deeplink
            for k, v in settings_map.items():
                upsert_setting(cur, k, v)

            if block_bittorrent or block_private or block_ads or block_ru_outbound:
                upsert_setting(
                    cur,
                    "xrayTemplateConfig",
                    _ensure_routing_template(
                        cur,
                        block_bittorrent=block_bittorrent,
                        block_private=block_private,
                        block_ads=block_ads,
                        block_ru_outbound=block_ru_outbound,
                    ),
                )

            if warp_outbound and warp_meta:
                upsert_setting(cur, "warp", warp_meta)
                upsert_setting(
                    cur,
                    "xrayTemplateConfig",
                    add_warp_to_template(cur, warp_outbound, warp_domains),
                )

            # Remove previous vit-managed inbounds cleanly if re-provisioning
            cur.execute(
                "DELETE FROM inbounds WHERE tag IN ('vit-vless-reality', 'vit-vless-xhttp', 'vit-vless-xhttp-cdn', 'vit-hysteria2', 'vit-amneziawg')"
            )

            # Insert VLESS REALITY + VLESS XHTTP (+ optional native Hysteria 2 & AmneziaWG 3.1)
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
            if enable_selectel_cdn and cdn_domain and cdn_xhttp_port > 0:
                cdn_settings_json, cdn_stream_json, _cdn_uuid, vless_cdn_uri = build_selectel_cdn_inbound(
                    cdn_domain=cdn_domain,
                    cdn_xhttp_port=cdn_xhttp_port,
                    client_email=client_email,
                    sub_id=sub_id,
                    xray_bin=xray_bin,
                )
                base_rows.append(
                    (
                        "Selectel CDN XHTTP",
                        "127.0.0.1",
                        cdn_xhttp_port,
                        "vless",
                        cdn_settings_json,
                        cdn_stream_json,
                        "vit-vless-xhttp-cdn",
                        sniffing_json,
                    )
                )
            else:
                vless_cdn_uri = ""

            if enable_hysteria2:
                base_rows.append(
                    (
                        "Hysteria 2",
                        "",
                        hy2_port,
                        "hysteria",
                        hy2_settings_json,
                        hy2_stream_json,
                        "vit-hysteria2",
                        sniffing_json,
                    )
                )
            if enable_amneziawg:
                base_rows.append(
                    (
                        "AmneziaWG 3.1",
                        "",
                        awg_port,
                        "amneziawg",
                        awg_settings_json,
                        "",
                        "vit-amneziawg",
                        json.dumps({"enabled": False, "destOverride": [], "metadataOnly": False, "routeOnly": False}, separators=(",", ":")),
                    )
                )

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
    xhttp_params = {
        "type": "xhttp",
        "security": "tls",
        "sni": panel_domain,
        "host": panel_domain,
        "path": f"/{xhttp_path}",
        "mode": xhttp_mode,
        "fp": "chrome",
    }
    if xhttp_enc_key:
        xhttp_params["encryption"] = xhttp_enc_key
    xhttp_q = urllib.parse.urlencode(xhttp_params)

    out = {
        "sub_id": sub_id,
        "public_key": pub_key,
        "short_id": short_id,
        "reality_flow": reality_flow,
        "xhttp_mode": xhttp_mode,
        "vless_reality_uri": f"vless://{client_uuid_reality}@{reality_domain}:443?{reality_q}#vit-reality",
        "vless_xhttp_uri": f"vless://{client_uuid_xhttp}@{panel_domain}:443?{xhttp_q}#vit-xhttp",
    }
    if enable_hysteria2:
        out["hysteria2_uri"] = f"hysteria2://{hy2_password}@{reality_domain}:{hy2_port}/?sni={reality_domain}#vit-hysteria2"
    if enable_amneziawg:
        out["amneziawg_port"] = awg_port
        out["amneziawg_public_key"] = awg_server_pub
        out["amneziawg_endpoint"] = f"{awg_public_host}:{awg_port}"
    if enable_selectel_cdn and vless_cdn_uri:
        out["vless_cdn_uri"] = vless_cdn_uri
    out["warp_enabled"] = bool(warp_outbound)
    return out


def add_native_hysteria2_inbound(cfg: dict) -> dict:
    """Upsert only the native `vit-hysteria2` inbound without touching other inbounds."""
    db_path = cfg["db_path"]
    reality_domain = cfg["reality_domain"]
    reality_cover_port = int(cfg["reality_cover_port"])
    hy2_port = int(cfg.get("hy2_port", 443))
    hy2_password = cfg.get("hy2_password") or secrets.token_urlsafe(18)
    client_email = cfg.get("client_email", "vit-main")
    sub_id = cfg.get("sub_id") or secrets.token_hex(12)

    hy2_settings_json = json.dumps(
        {
            "version": 2,
            "clients": [
                {
                    "auth": hy2_password,
                    "email": f"{client_email}-hy2",
                    "limitIp": 0,
                    "totalGB": 0,
                    "expiryTime": 0,
                    "enable": True,
                    "subId": sub_id,
                    "reset": 0,
                }
            ],
        },
        separators=(",", ":"),
    )

    hy2_stream_json = json.dumps(
        {
            "network": "hysteria",
            "security": "tls",
            "hysteriaSettings": {
                "version": 2,
                "auth": "",
                "udpIdleTimeout": 60,
                "masquerade": {
                    "type": "proxy",
                    "url": f"http://127.0.0.1:{reality_cover_port + 1}",
                    "rewriteHost": True,
                },
            },
            "tlsSettings": {
                "serverName": reality_domain,
                "alpn": ["h3"],
                "certificates": [
                    {
                        "certificateFile": f"/etc/letsencrypt/live/{reality_domain}/fullchain.pem",
                        "keyFile": f"/etc/letsencrypt/live/{reality_domain}/privkey.pem",
                        "ocspStapling": 3600,
                    }
                ],
            },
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
            cur.execute("DELETE FROM inbounds WHERE tag = 'vit-hysteria2'")
            inbound_cols = {
                row[1] for row in cur.execute("PRAGMA table_info(inbounds)").fetchall()
            }
            row_data = {
                "user_id": 1,
                "up": 0,
                "down": 0,
                "total": 0,
                "remark": "Hysteria 2",
                "enable": 1,
                "expiry_time": 0,
                "listen": "",
                "port": hy2_port,
                "protocol": "hysteria",
                "settings": hy2_settings_json,
                "stream_settings": hy2_stream_json,
                "tag": "vit-hysteria2",
                "sniffing": sniffing_json,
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

    return {
        "hysteria2_uri": f"hysteria2://{hy2_password}@{reality_domain}:{hy2_port}/?sni={reality_domain}#vit-hysteria2",
    }


def add_selectel_cdn_inbound(cfg: dict) -> dict:
    """Upsert only the `vit-vless-xhttp-cdn` inbound without touching other inbounds."""
    db_path = cfg["db_path"]
    xray_bin = cfg["xray_bin"]
    cdn_domain = cfg["cdn_domain"]
    cdn_xhttp_port = int(cfg["cdn_xhttp_port"])
    client_email = cfg.get("client_email", "vit-main")
    sub_id = cfg.get("sub_id") or secrets.token_hex(12)

    cdn_settings_json, cdn_stream_json, _cdn_uuid, vless_cdn_uri = build_selectel_cdn_inbound(
        cdn_domain=cdn_domain,
        cdn_xhttp_port=cdn_xhttp_port,
        client_email=client_email,
        sub_id=sub_id,
        xray_bin=xray_bin,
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
            inbound_cols = {row[1] for row in cur.execute("PRAGMA table_info(inbounds)").fetchall()}
            cur.execute("DELETE FROM inbounds WHERE tag = 'vit-vless-xhttp-cdn'")
            row_data = {
                "user_id": 1,
                "up": 0,
                "down": 0,
                "total": 0,
                "remark": "Selectel CDN XHTTP",
                "enable": 1,
                "expiry_time": 0,
                "listen": "127.0.0.1",
                "port": cdn_xhttp_port,
                "protocol": "vless",
                "settings": cdn_settings_json,
                "stream_settings": cdn_stream_json,
                "tag": "vit-vless-xhttp-cdn",
                "sniffing": sniffing_json,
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

    return {"vless_cdn_uri": vless_cdn_uri, "sub_id": sub_id}


def remove_selectel_cdn_inbound(cfg: dict) -> dict:
    """Delete only the `vit-vless-xhttp-cdn` inbound."""
    conn = sqlite3.connect(cfg["db_path"])
    try:
        with conn:
            conn.execute("DELETE FROM inbounds WHERE tag = 'vit-vless-xhttp-cdn'")
    finally:
        conn.close()
    return {"removed": True}


def main() -> int:
    cfg = json.load(sys.stdin)
    mode = cfg.get("mode")
    if mode == "hy2-native":
        result = add_native_hysteria2_inbound(cfg)
    elif mode == "cdn-enable":
        result = add_selectel_cdn_inbound(cfg)
    elif mode == "cdn-disable":
        result = remove_selectel_cdn_inbound(cfg)
    else:
        result = provision(cfg)
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
