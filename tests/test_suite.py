"""3X-ui-vit — Automated unit and static verification suite.

Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)
"""

from __future__ import annotations

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))

import mtr_backend  # noqa: E402
import provision_xui  # noqa: E402
import verify_cover  # noqa: E402


class TestCoverSites(unittest.TestCase):
    def test_panel_and_reality_sites_pass_validation(self) -> None:
        for name in ("panel", "reality"):
            errors = verify_cover.verify_site(ROOT / "sites" / name)
            self.assertEqual(errors, [], f"Cover site {name} errors: {errors}")


class TestMtrBackend(unittest.TestCase):
    def test_packet_count_range_1_to_100(self) -> None:
        self.assertEqual(mtr_backend.parse_packet_count("1"), 1)
        self.assertEqual(mtr_backend.parse_packet_count("50"), 50)
        self.assertEqual(mtr_backend.parse_packet_count("100"), 100)
        for bad in ("0", "101", "-5", "abc", "", "9999"):
            with self.assertRaises(ValueError):
                mtr_backend.parse_packet_count(bad)

    def test_public_ip_validation(self) -> None:
        self.assertEqual(mtr_backend.validate_public_ip("8.8.8.8"), "8.8.8.8")
        self.assertEqual(mtr_backend.validate_public_ip("::ffff:1.1.1.1"), "1.1.1.1")
        for blocked in ("127.0.0.1", "10.0.0.1", "192.168.1.5", "169.254.1.1", "::1", "not-an-ip"):
            with self.assertRaises(ValueError):
                mtr_backend.validate_public_ip(blocked)

    def test_content_length_validation(self) -> None:
        self.assertEqual(mtr_backend.parse_content_length(None), 0)
        self.assertEqual(mtr_backend.parse_content_length("64"), 64)
        for bad in ("-1", "999", "invalid"):
            with self.assertRaises(ValueError):
                mtr_backend.parse_content_length(bad)

    def test_rate_limiter_enforces_limit_and_evicts(self) -> None:
        mtr_backend._rate_hits.clear()
        self.assertTrue(mtr_backend.check_rate_limit("203.0.113.10", now=100.0))
        self.assertTrue(mtr_backend.check_rate_limit("203.0.113.10", now=101.0))
        self.assertTrue(mtr_backend.check_rate_limit("203.0.113.10", now=102.0))
        self.assertFalse(mtr_backend.check_rate_limit("203.0.113.10", now=103.0))
        # Allowed again after window expires
        self.assertTrue(mtr_backend.check_rate_limit("203.0.113.10", now=165.0))
        # Eviction check when store exceeds MAX_RATE_STORE_KEYS
        for i in range(mtr_backend.MAX_RATE_STORE_KEYS + 10):
            mtr_backend._rate_hits[f"198.51.100.{i}"] = [10.0]
        self.assertTrue(mtr_backend.check_rate_limit("203.0.113.20", now=500.0))
        self.assertLessEqual(len(mtr_backend._rate_hits), 5)


class TestProvisionXui(unittest.TestCase):
    def test_generate_x25519_parses_all_xray_formats(self) -> None:
        orig_run = provision_xui.subprocess.run
        samples = [
            "Private key: priv1\nPublic key: pub1\n",
            "PrivateKey: priv2\nPassword: pub2\nHash32: hash2\n",
            "PrivateKey: priv3\nPassword (PublicKey): pub3\nHash32: hash3\n",
        ]
        try:
            for sample, exp in zip(samples, [("priv1", "pub1"), ("priv2", "pub2"), ("priv3", "pub3")]):
                provision_xui.subprocess.run = lambda *a, _s=sample, **kw: type(
                    "Proc", (), {"stdout": _s}
                )()
                self.assertEqual(provision_xui.generate_x25519("/bin/true"), exp)
        finally:
            provision_xui.subprocess.run = orig_run

    def test_provision_creates_settings_and_inbounds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT, value TEXT)")
                    conn.execute(
                        """CREATE TABLE inbounds (
                            id INTEGER PRIMARY KEY AUTOINCREMENT,
                            user_id INTEGER, up INTEGER, down INTEGER, total INTEGER,
                            remark TEXT, enable INTEGER, expiry_time INTEGER,
                            listen TEXT, port INTEGER, protocol TEXT,
                            settings TEXT, stream_settings TEXT, tag TEXT, sniffing TEXT
                        )"""
                    )
            finally:
                conn.close()
            orig_gen = provision_xui.generate_x25519
            provision_xui.generate_x25519 = lambda _bin: ("mockPrivKey123", "mockPubKey456")
            try:
                res = provision_xui.provision(
                    {
                        "db_path": str(db),
                        "xray_bin": "/bin/true",
                        "panel_domain": "panel.example.com",
                        "reality_domain": "edge.example.com",
                        "panel_port": 25001,
                        "panel_path": "secretpanel",
                        "sub_port": 25002,
                        "sub_path": "secretsub",
                        "reality_port": 25003,
                        "reality_cover_port": 25004,
                        "xhttp_port": 25005,
                        "xhttp_path": "secretxhttp",
                    }
                )
            finally:
                provision_xui.generate_x25519 = orig_gen

            self.assertIn("vless://", res["vless_reality_uri"])
            self.assertIn("pbk=mockPubKey456", res["vless_reality_uri"])
            self.assertIn("type=xhttp", res["vless_xhttp_uri"])
            conn = sqlite3.connect(db)
            try:
                tags = [r[0] for r in conn.execute("SELECT tag FROM inbounds ORDER BY tag").fetchall()]
                self.assertEqual(tags, ["vit-vless-reality", "vit-vless-xhttp"])
                settings = dict(conn.execute("SELECT key, value FROM settings").fetchall())
                self.assertEqual(settings["webListen"], "127.0.0.1")
                self.assertEqual(settings["webBasePath"], "/secretpanel/")
                self.assertEqual(settings["subURI"], "https://panel.example.com/secretsub/")
                # XHTTP hardening (xPaddingBytes + xmux)
                xhttp_stream = json.loads(
                    conn.execute(
                        "SELECT stream_settings FROM inbounds WHERE tag = 'vit-vless-xhttp'"
                    ).fetchone()[0]
                )
                self.assertEqual(xhttp_stream["xhttpSettings"]["xPaddingBytes"], "100-1000")
                self.assertIn("xmux", xhttp_stream["xhttpSettings"])
                self.assertEqual(xhttp_stream["sockopt"]["trustedXForwardedFor"], ["127.0.0.1"])
                # Default routing block template (BitTorrent + geoip:private)
                tpl = json.loads(settings["xrayTemplateConfig"])
                rules = tpl["routing"]["rules"]
                self.assertTrue(any("bittorrent" in (r.get("protocol") or []) for r in rules))
                self.assertTrue(any("geoip:private" in (r.get("ip") or []) for r in rules))
                self.assertFalse(any("geosite:category-ads-all" in (r.get("domain") or []) for r in rules))
            finally:
                conn.close()

    def test_provision_packet_up_and_udp443_flow(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT, value TEXT)")
                    conn.execute(
                        """CREATE TABLE inbounds (
                            id INTEGER PRIMARY KEY AUTOINCREMENT,
                            user_id INTEGER, up INTEGER, down INTEGER, total INTEGER,
                            remark TEXT, enable INTEGER, expiry_time INTEGER,
                            listen TEXT, port INTEGER, protocol TEXT,
                            settings TEXT, stream_settings TEXT, tag TEXT, sniffing TEXT
                        )"""
                    )
            finally:
                conn.close()
            orig_gen = provision_xui.generate_x25519
            provision_xui.generate_x25519 = lambda _bin: ("mockPrivKey123", "mockPubKey456")
            try:
                res = provision_xui.provision(
                    {
                        "db_path": str(db),
                        "xray_bin": "/bin/true",
                        "panel_domain": "panel.example.com",
                        "reality_domain": "edge.example.com",
                        "panel_port": 25001,
                        "panel_path": "secretpanel",
                        "sub_port": 25002,
                        "sub_path": "secretsub",
                        "reality_port": 25003,
                        "reality_cover_port": 25004,
                        "xhttp_port": 25005,
                        "xhttp_path": "secretxhttp",
                        "reality_flow": "xtls-rprx-vision-udp443",
                        "xhttp_mode": "packet-up",
                    }
                )
            finally:
                provision_xui.generate_x25519 = orig_gen

            self.assertIn("flow=xtls-rprx-vision-udp443", res["vless_reality_uri"])
            self.assertIn("mode=packet-up", res["vless_xhttp_uri"])
            conn = sqlite3.connect(db)
            try:
                xhttp_stream = json.loads(
                    conn.execute(
                        "SELECT stream_settings FROM inbounds WHERE tag = 'vit-vless-xhttp'"
                    ).fetchone()[0]
                )
                xs = xhttp_stream["xhttpSettings"]
                self.assertEqual(xs["mode"], "packet-up")
                self.assertEqual(xs["scMaxEachPostBytes"], 500000)
                self.assertEqual(xs["scMinPostsIntervalMs"], "10-50")
                self.assertEqual(xs["scMaxBufferedPosts"], 30)
            finally:
                conn.close()

    def test_provision_native_hysteria2_and_amneziawg(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT, value TEXT)")
                    conn.execute(
                        """CREATE TABLE inbounds (
                            id INTEGER PRIMARY KEY AUTOINCREMENT,
                            user_id INTEGER, up INTEGER, down INTEGER, total INTEGER,
                            remark TEXT, enable INTEGER, expiry_time INTEGER,
                            listen TEXT, port INTEGER, protocol TEXT,
                            settings TEXT, stream_settings TEXT, tag TEXT, sniffing TEXT
                        )"""
                    )
            finally:
                conn.close()
            orig_gen = provision_xui.generate_x25519
            # 32-byte base64url keys (43 chars)
            provision_xui.generate_x25519 = lambda _bin: (
                "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
                "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB",
            )
            try:
                res = provision_xui.provision(
                    {
                        "db_path": str(db),
                        "xray_bin": "/bin/true",
                        "panel_domain": "panel.example.com",
                        "reality_domain": "edge.example.com",
                        "panel_port": 25001,
                        "panel_path": "secretpanel",
                        "sub_port": 25002,
                        "sub_path": "secretsub",
                        "reality_port": 25003,
                        "reality_cover_port": 25004,
                        "xhttp_port": 25005,
                        "xhttp_path": "secretxhttp",
                        "enable_hysteria2": True,
                        "hy2_port": 443,
                        "hy2_password": "TestHy2Password",
                        "enable_amneziawg": True,
                        "awg_port": 51820,
                        "block_ads": True,
                        "enable_happ_routing": True,
                        "happ_routing_deeplink": "happ://routing/onadd/TESTDATA",
                        "enable_incy_routing": True,
                        "incy_routing_deeplink": "incy://routing/onadd/TESTDATA",
                    }
                )
            finally:
                provision_xui.generate_x25519 = orig_gen

            self.assertIn("hysteria2://TestHy2Password@edge.example.com:443/", res["hysteria2_uri"])
            self.assertEqual(res["amneziawg_port"], 51820)
            self.assertTrue(res["amneziawg_public_key"].endswith("="))

            conn = sqlite3.connect(db)
            try:
                settings_map = dict(conn.execute("SELECT key, value FROM settings").fetchall())
                self.assertEqual(settings_map["subTitle"], "VPN")
                self.assertEqual(settings_map["subShowIdentityOnAllLinks"], "true")
                self.assertEqual(settings_map["subEnableRouting"], "true")
                self.assertEqual(settings_map["subRoutingRules"], "happ://routing/onadd/TESTDATA")
                self.assertEqual(settings_map["subIncyEnableRouting"], "true")
                self.assertEqual(settings_map["subIncyRoutingRules"], "incy://routing/onadd/TESTDATA")
                self.assertEqual(settings_map["subHappExcludeApns"], "true")
                tpl = json.loads(settings_map["xrayTemplateConfig"])
                self.assertTrue(
                    any("geosite:category-ads-all" in (r.get("domain") or []) for r in tpl["routing"]["rules"])
                )
                rows = dict(conn.execute("SELECT tag, protocol FROM inbounds").fetchall())
                self.assertEqual(
                    rows,
                    {
                        "vit-vless-reality": "vless",
                        "vit-vless-xhttp": "vless",
                        "vit-hysteria2": "hysteria",
                        "vit-amneziawg": "amneziawg",
                    },
                )
                hy2_stream = json.loads(
                    conn.execute("SELECT stream_settings FROM inbounds WHERE tag = 'vit-hysteria2'").fetchone()[0]
                )
                self.assertEqual(hy2_stream["network"], "hysteria")
                self.assertEqual(hy2_stream["security"], "tls")
                self.assertEqual(hy2_stream["tlsSettings"]["alpn"], ["h3"])

                awg_settings = json.loads(
                    conn.execute("SELECT settings FROM inbounds WHERE tag = 'vit-amneziawg'").fetchone()[0]
                )
                srv = awg_settings["server"]
                self.assertGreaterEqual(srv["s1"], 12)
                self.assertGreaterEqual(srv["s2"], 12)
                self.assertGreaterEqual(srv["s3"], 12)
                self.assertGreaterEqual(srv["s4"], 12)
                self.assertNotEqual((srv["s1"] + 148 - srv["s4"] - 32) % 16, 0)
                self.assertNotEqual((srv["s2"] + 92 - srv["s4"] - 32) % 16, 0)
                self.assertNotEqual((srv["s3"] + 64 - srv["s4"] - 32) % 16, 0)
                self.assertTrue(srv["headerProtectionKey"])
                self.assertEqual(len(awg_settings["clients"]), 1)
            finally:
                conn.close()

    def test_add_native_hysteria2_preserves_other_inbounds(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute(
                        """CREATE TABLE inbounds (
                            id INTEGER PRIMARY KEY AUTOINCREMENT,
                            user_id INTEGER, up INTEGER, down INTEGER, total INTEGER,
                            remark TEXT, enable INTEGER, expiry_time INTEGER,
                            listen TEXT, port INTEGER, protocol TEXT,
                            settings TEXT, stream_settings TEXT, tag TEXT, sniffing TEXT
                        )"""
                    )
                    conn.execute(
                        "INSERT INTO inbounds (user_id,up,down,total,remark,enable,expiry_time,listen,port,protocol,settings,stream_settings,tag,sniffing) "
                        "VALUES (1,0,0,0,'VLESS REALITY',1,0,'127.0.0.1',40001,'vless','{}','{}','vit-vless-reality','{}')"
                    )
            finally:
                conn.close()

            res = provision_xui.add_native_hysteria2_inbound(
                {
                    "db_path": str(db),
                    "reality_domain": "edge.example.com",
                    "reality_cover_port": 44000,
                    "hy2_port": 443,
                    "hy2_password": "KeepMePassword",
                    "sub_id": "sub123",
                }
            )
            self.assertIn("hysteria2://KeepMePassword@edge.example.com:443/", res["hysteria2_uri"])
            conn = sqlite3.connect(db)
            try:
                rows = dict(conn.execute("SELECT tag, protocol FROM inbounds").fetchall())
                self.assertEqual(rows, {"vit-vless-reality": "vless", "vit-hysteria2": "hysteria"})
            finally:
                conn.close()

    def test_add_warp_to_template_is_idempotent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT, value TEXT)")
                    cur = conn.cursor()
                    base = provision_xui._ensure_routing_template(cur, block_bittorrent=True, block_private=True)
                    provision_xui.upsert_setting(cur, "xrayTemplateConfig", base)
                    ob = {"tag": "warp", "protocol": "wireguard", "settings": {"secretKey": "k"}}
                    t1 = provision_xui.add_warp_to_template(cur, ob, ["geosite:youtube"])
                    provision_xui.upsert_setting(cur, "xrayTemplateConfig", t1)
                    t2 = provision_xui.add_warp_to_template(cur, ob, ["geosite:youtube"])
                    tpl = json.loads(t2)
                    self.assertEqual([o["tag"] for o in tpl["outbounds"]].count("warp"), 1)
                    warp_rules = [r for r in tpl["routing"]["rules"] if r.get("outboundTag") == "warp"]
                    self.assertEqual(len(warp_rules), 1)
                    self.assertEqual(warp_rules[0]["domain"], ["geosite:youtube"])
                    self.assertTrue(any("bittorrent" in (r.get("protocol") or []) for r in tpl["routing"]["rules"]))
            finally:
                conn.close()

    def test_block_ru_outbound_rules(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT, value TEXT)")
                    cur = conn.cursor()
                    tpl_off = json.loads(provision_xui._ensure_routing_template(cur, block_ru_outbound=False))
                    self.assertFalse(any("geoip:ru" in (r.get("ip") or []) for r in tpl_off["routing"]["rules"]))
                    tpl_on_raw = provision_xui._ensure_routing_template(cur, block_ru_outbound=True)
                    provision_xui.upsert_setting(cur, "xrayTemplateConfig", tpl_on_raw)
                    # Second call must be idempotent
                    tpl_on = json.loads(provision_xui._ensure_routing_template(cur, block_ru_outbound=True))
                    rules = tpl_on["routing"]["rules"]
                    self.assertEqual(sum(1 for r in rules if "geosite:category-gov-ru" in (r.get("domain") or [])), 1)
                    self.assertEqual(sum(1 for r in rules if "geoip:ru" in (r.get("ip") or [])), 1)
            finally:
                conn.close()

    def test_xhttp_vlessenc_and_happ_hwid(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            db = Path(tmp) / "x-ui.db"
            conn = sqlite3.connect(db)
            try:
                with conn:
                    conn.execute("CREATE TABLE settings (id INTEGER PRIMARY KEY AUTOINCREMENT, key TEXT, value TEXT)")
                    conn.execute(
                        """CREATE TABLE inbounds (
                            id INTEGER PRIMARY KEY AUTOINCREMENT,
                            user_id INTEGER, up INTEGER, down INTEGER, total INTEGER,
                            remark TEXT, enable INTEGER, expiry_time INTEGER,
                            listen TEXT, port INTEGER, protocol TEXT,
                            settings TEXT, stream_settings TEXT, tag TEXT, sniffing TEXT
                        )"""
                    )
            finally:
                conn.close()

            orig_gen = provision_xui.generate_x25519
            orig_enc = provision_xui.generate_vlessenc
            provision_xui.generate_x25519 = lambda _bin: ("mockPrivKey123", "mockPubKey456")
            provision_xui.generate_vlessenc = lambda _bin: (
                "mlkem768x25519plus.native.decTEST",
                "mlkem768x25519plus.native.encTEST",
            )
            try:
                res = provision_xui.provision(
                    {
                        "db_path": str(db),
                        "xray_bin": "/bin/true",
                        "panel_domain": "panel.example.com",
                        "reality_domain": "edge.example.com",
                        "panel_port": 25001,
                        "panel_path": "secretpanel",
                        "sub_port": 25002,
                        "sub_path": "secretsub",
                        "reality_port": 25003,
                        "reality_cover_port": 25004,
                        "xhttp_port": 25005,
                        "xhttp_path": "secretxhttp",
                        "enable_xhttp_vlessenc": True,
                        "happ_always_hwid": True,
                    }
                )
            finally:
                provision_xui.generate_x25519 = orig_gen
                provision_xui.generate_vlessenc = orig_enc

            self.assertIn("encryption=mlkem768x25519plus.native.encTEST", res["vless_xhttp_uri"])
            conn = sqlite3.connect(db)
            try:
                settings_map = dict(conn.execute("SELECT key, value FROM settings").fetchall())
                self.assertEqual(settings_map["subHappAlwaysHwid"], "true")
                xhttp_settings = json.loads(
                    conn.execute("SELECT settings FROM inbounds WHERE tag = 'vit-vless-xhttp'").fetchone()[0]
                )
                self.assertEqual(xhttp_settings["decryption"], "mlkem768x25519plus.native.decTEST")
            finally:
                conn.close()


class TestShellScripts(unittest.TestCase):
    def test_bash_syntax_and_lf_line_endings(self) -> None:
        bash = shutil.which("bash")
        git_bash = Path(r"C:\Program Files\Git\bin\bash.exe")
        if os.name == "nt" and git_bash.is_file():
            bash = str(git_bash)
        self.assertIsNotNone(bash, "bash executable not found")
        scripts = [ROOT / "install.sh", *sorted((ROOT / "lib").glob("*.sh"))]
        self.assertGreaterEqual(len(scripts), 6)
        for script in scripts:
            raw = script.read_bytes()
            self.assertNotIn(b"\r\n", raw, f"CRLF found in {script.name}")
            proc = subprocess.run([bash, "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, f"bash -n failed on {script.name}: {proc.stderr}")


if __name__ == "__main__":
    unittest.main()
