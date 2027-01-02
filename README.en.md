# 3X-ui-vit

Clean, modular, self-hosted proxy stack installer for Ubuntu 24.04 / 26.04 and Debian 13 VPS servers.

> **Russian documentation:** [README.md](README.md)  
> **License:** [MIT License](LICENSE) — **Copyright (c) 2026 Vitalosy**

---

## Architecture

Everything shares a single public `TCP 443` entry point using Nginx `ssl_preread` SNI routing (no double TLS overhead), alongside optional `UDP 443` for Hysteria2 and `TCP 853` for DNS-over-TLS.

```text
Internet
  │
  ├── TCP 443 ──► Nginx stream (ssl_preread SNI router)
  │                 ├── REALITY_DOMAIN ──► Xray VLESS REALITY (127.0.0.1)
  │                 │                        └── fallback ──► Decoy site (Alder & Foundry)
  │                 └── PANEL_DOMAIN ────► Nginx TLS/HTTP2 (127.0.0.1)
  │                                          ├── /<panel-path>/ ──► 3x-ui Panel
  │                                          ├── /<sub-path>/   ──► Subscriptions
  │                                          ├── XHTTP route    ──► Xray VLESS XHTTP
  │                                          ├── /api/          ──► Isolated MTR backend
  │                                          ├── /dns-query     ──► AdGuard Home DoH (optional)
  │                                          └── /              ──► Decoy site (Kestrel Cloud)
  │
  ├── UDP 443 ──► Hysteria2 (optional Salamander + port hopping 20000:50000 → 443)
  └── TCP 853 ──► AdGuard Home DoT (optional)
```

---

## Features

- **Nginx SNI Router (`lib/nginx_tls.sh`):** Single TCP 443 entry point with `ssl_preread` separating REALITY, 3x-ui panel, subscriptions, XHTTP, MTR diagnostics, and static decoy sites without double TLS.
- **3x-ui + Xray-core (`lib/panel_xui.sh`, `tools/provision_xui.py`):** Verifies official release binaries via SHA-256 and provisions **4 native inbounds right inside the 3x-ui panel**: **VLESS REALITY** (`xtls-rprx-vision` / optional `udp443`), **VLESS XHTTP** (`xPaddingBytes`, `xmux`, optional `packet-up` mode, optional post-quantum `VLESS Encryption` / `ML-KEM-768`), **Hysteria 2** (UDP 443 native in Xray; standalone service only when Salamander obfuscation is requested), and **AmneziaWG 3.1** (UDP 51820, embedded `amneziawg-go` + gVisor with `HeaderProtectionKey`), plus default server-side routing rules (`bittorrent`, `geoip:private`, optional `geosite:category-ads-all` ad blocking, and optional Cloudflare WARP outbound for `geosite:youtube`) and **Happ & INCY subscription defaults** (`subTitle: VPN`, identity shown on links, 12h auto-update, `subHappAutoConnect`, `subHappExcludeApns`, optional `subHappAlwaysHwid`, and embedded `RoscomVPN DEFAULT` routing for both Happ and INCY).
- **AdGuard Home (`lib/adguard.sh`, optional):** Verified via `checksums.txt`, bound to `127.0.0.1` behind a secret Nginx path, with DoH (`/dns-query`) and DoT (`853/tcp`).
- **Built-in Static Decoy Sites (`sites/`):** Zero external dependencies — **Kestrel Cloud** (panel domain) and **Alder & Foundry** (REALITY / Hysteria2 domain).
- **Isolated MTR Diagnostics (`tools/mtr_backend.py`):** Runs under a dedicated `vit-mtr` user, listens strictly on `127.0.0.1`, validates public IPs, limits count (`1–100`), rate-limits requests, and cleans stale entries.
- **Defensive VPS Hardening (`lib/security.sh`):**
  - TCP BBR (`fq` + `bbr`) and optional 2 GB swap.
  - UFW with SSH-lockout protection (detects active ports via `SSH_CONNECTION`, `ssh.socket`, and `sshd -T`; refuses to auto-enable when ambiguous).
  - Fail2ban aligned to detected SSH ports.
  - `unattended-upgrades` + conditional weekly reboot timer (`vit-weekly-reboot.timer`, Mondays 04:00 only if `/var/run/reboot-required` exists).
- **Lightweight L4 Relay Mode (`lib/relay.sh`):** `sudo ./install.sh relay` — pure Nginx Stream forwarding (`TCP 443` + optional `UDP 443`) to an **IPv4, IPv6, or domain** target with no panel and no SSL certificates. Shows an interactive quick-start guide and confirmation dialog before setup (including `scp` instructions if GitHub is blocked on the relay VPS).
- **Safe Reinstall Guard & In-Place Update:** Full install warns and asks `[y/N]` before overwriting an existing deployment. Use `sudo ./install.sh update` for a safe in-place update (automatic backup → SHA-256 verified `3x-ui`/`Xray` binaries → GeoIP/GeoSite → Nginx config & favicon reload → healthcheck) without touching clients, keys, or subscriptions, or `sudo ./install.sh update-nginx` to refresh Nginx alone.
- **Optional Selectel CDN Module (`lib/cdn_selectel.sh`, `tools/cdn_adapter/`):** Opt-in during install (`[y/N]`, default `n`) or later via `sudo ./install.sh enable-cdn` / `disable-cdn`. Adds a separate `vit-vless-xhttp-cdn` inbound with `VLESS Encryption` (`mlkem768x25519plus`), `packet-up` padding obfuscation, `X-Origin-Auth` origin guard, `/assets/player.js` cover asset, and a lightweight pure-Go `vit-cdn-adapter` (`amd64`/`arm64`, SHA-256 verified) sharing the same `subId` only when CDN is enabled.
- **Safe Backup & Restore (`lib/backup.sh`):** Hot SQLite snapshot + configs + certificates + decoy sites, verified with `SHA256SUMS` and automatic rollback if `nginx -t` fails.

---

## Quick Install

### From latest release (with SHA-256 verification)

```bash
curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh
curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh.sha256
sha256sum -c install.sh.sha256
chmod +x install.sh
sudo ./install.sh
```

### From `main`

```bash
curl -4 -fLSO https://raw.githubusercontent.com/Vitalosy/3X-ui-vit/main/install.sh
chmod +x install.sh
sudo ./install.sh
```

---

## Prerequisites

- Fresh **Ubuntu 24.04 / 26.04** or **Debian 13** VPS
- Two different domains (or subdomains) with **A records** pointing to your VPS IP
  - If using Cloudflare, set both records to **DNS only (grey cloud)** so Let's Encrypt and VLESS REALITY work correctly.

Credentials and generated connection links (`Panel URL`, subscriptions, `vless://`, `hysteria2://`) are saved to `/root/vit-xui-credentials.txt` (`chmod 600`).

### Telegram Bot Auto-Backup (recommended)
1. Create a bot in **`@BotFather`** (`/newbot`) and copy the **API Token**.
2. Send `/start` to your new bot (so it is allowed to message you).
3. Get your numeric **Chat ID** from **`@userinfobot`**.
4. In the 3x-ui panel, open **Panel Settings → Telegram Bot**: enable the toggle, paste the **Bot Token** and **Chat ID**, enable scheduled database backups (e.g., `@daily`), click **Save**, and **Restart Panel**.
5. Test immediately by sending `/backup` to your bot — it will reply with `x-ui.db`.

> **iOS Tip:** Apple limits VPN Network Extensions to **50 MB RAM**. If heavy `XHTTP` drops inside **Happ** on older iPhones, try **INCY** (it already receives the same subscription and `RoscomVPN DEFAULT` routing) or switch to `VLESS REALITY` / `Hysteria 2`.

> **Hysteria 2 & Salamander:**
> - **Without Salamander** (`N` during install): Hysteria 2 is created **natively inside 3x-ui inbounds** (`UDP 443`).
> - **With Salamander** (`y` during install): Hysteria 2 runs as a **standalone `vit-hysteria2` service** (not listed in the 3x-ui UI, link saved in `/root/vit-xui-credentials.txt`). Salamander obfuscates QUIC headers against DPI; modern clients (v2rayN, NekoBox, Happ, Mihomo, Shadowrocket) support it.
> - **Switch to native 3x-ui inbound later** (keeps all other inbounds untouched; always grab the latest `install.sh` first):
>   ```bash
>   rm -f install.sh install.sh.sha256
>   curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh
>   curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh.sha256
>   sha256sum -c install.sh.sha256 && chmod +x install.sh
>   sudo ./install.sh hy2-native
>   ```

> **Note about the `x-ui` CLI menu:** running the official `x-ui` menu (e.g. option `11`) may show `Warning: Panel is not secure with SSL` and ask `Generate SSL certificate for IP now? [y/N]`. Answer **`N`** — the panel intentionally binds to `127.0.0.1` without its own cert because Nginx already terminates Let's Encrypt TLS for `https://<PANEL_DOMAIN>/<path>/`.

---

## Repository Structure

```text
├── install.sh              # Main interactive entrypoint (full / relay / menus)
├── lib/
│   ├── common.sh           # Shared helpers & checks
│   ├── nginx_tls.sh        # Nginx SNI router, TLS, reverse proxy
│   ├── panel_xui.sh        # 3x-ui & Xray-core installation
│   ├── adguard.sh          # Optional AdGuard Home (DoH/DoT)
│   ├── security.sh         # BBR, UFW, Fail2ban, unattended-upgrades
│   ├── backup.sh           # Hot backup & restore with rollback
│   └── relay.sh            # L4 relay mode
├── tools/
│   ├── provision_xui.py    # Automated inbound/routing provisioning
│   ├── mtr_backend.py      # Isolated localhost MTR diagnostics API
│   └── verify_cover.py     # Decoy site verification helper
├── sites/                  # Static decoy sites (panel & reality)
└── tests/
    └── test_suite.py       # Automated tests
```
