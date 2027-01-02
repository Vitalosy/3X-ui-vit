#!/usr/bin/env bash
# 3X-ui-vit — Official 3x-ui + Xray, standalone Hysteria2, and MTR diagnostics setup
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

install_3x_ui_binaries() {
    local arch tag release_json asset_name download_url api_sha sidecar_sha tmp_dir
    arch="$(detect_arch)"
    asset_name="x-ui-linux-${arch}.tar.gz"
    tmp_dir="$(mktemp -d /tmp/vit-xui-dl.XXXXXX)"
    chmod 0700 "$tmp_dir"
    trap 'rm -rf -- "${tmp_dir:-}"' RETURN

    log_info "$(t 'Fetching latest official MHSanaei/3x-ui release metadata...' 'Получение данных последнего официального релиза MHSanaei/3x-ui...')"
    release_json="${tmp_dir}/release.json"
    curl --proto '=https' --tlsv1.2 -fLsS --retry 3 --connect-timeout 15 --max-time 60 \
        "https://api.github.com/repos/MHSanaei/3x-ui/releases/latest" -o "$release_json" \
        || die "Cannot reach GitHub Releases API for MHSanaei/3x-ui."

    read -r tag download_url api_sha < <(python3 - "$release_json" "$asset_name" <<'PY'
import json, re, sys
rel = json.load(open(sys.argv[1]))
tag = rel["tag_name"]
if rel.get("draft") or rel.get("prerelease"):
    raise SystemExit("Latest release is draft/prerelease")
asset = next((a for a in rel["assets"] if a["name"] == sys.argv[2]), None)
if not asset:
    raise SystemExit("Missing asset: " + sys.argv[2])
digest = asset.get("digest", "")
if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    raise SystemExit("Release asset has no GitHub sha256 digest")
print(tag, asset["browser_download_url"], digest.split(":", 1)[1])
PY
    )

    log_info "$(t "Verifying 3x-ui ${tag} (${asset_name})..." "Проверка 3x-ui ${tag} (${asset_name})...")"
    # Verify official .sha256 sidecar if published, and always verify against GitHub API digest
    if curl --proto '=https' --tlsv1.2 -fLsS --connect-timeout 15 --max-time 30 \
        "${download_url}.sha256" -o "${tmp_dir}/asset.sha256" 2>/dev/null; then
        sidecar_sha="$(awk '{print $1}' "${tmp_dir}/asset.sha256" | tr -d '[:space:]')"
        if [[ -n "$sidecar_sha" && "${sidecar_sha,,}" != "${api_sha,,}" ]]; then
            die "3x-ui sidecar SHA-256 differs from GitHub API digest!"
        fi
    fi

    download_verified "$download_url" "${tmp_dir}/${asset_name}" "$api_sha"

    systemctl stop x-ui 2>/dev/null || true
    mkdir -p /usr/local /etc/x-ui
    rm -rf /usr/local/x-ui
    tar -xzf "${tmp_dir}/${asset_name}" -C /usr/local
    chmod +x /usr/local/x-ui/x-ui /usr/local/x-ui/x-ui.sh
    chmod +x /usr/local/x-ui/bin/xray-linux-* 2>/dev/null || true

    # Install CLI wrapper
    cp -f /usr/local/x-ui/x-ui.sh /usr/bin/x-ui
    chmod 0755 /usr/bin/x-ui

    # Install clean systemd unit
    cat > /etc/systemd/system/x-ui.service <<'EOF'
[Unit]
Description=3x-ui Panel Service (managed by 3X-ui-vit)
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/usr/local/x-ui
ExecStart=/usr/local/x-ui/x-ui
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable x-ui
    log_ok "$(t "3x-ui ${tag} installed and SHA-256 verified." "3x-ui ${tag} установлен и проверен по SHA-256.")"
}

provision_3x_ui() {
    # Start briefly once to let 3x-ui create its canonical SQLite schema if missing
    if [[ ! -f /etc/x-ui/x-ui.db ]]; then
        systemctl start x-ui
        for _ in $(seq 1 20); do
            [[ -f /etc/x-ui/x-ui.db ]] && break
            sleep 1
        done
        systemctl stop x-ui
    fi
    [[ -f /etc/x-ui/x-ui.db ]] || die "3x-ui failed to initialize /etc/x-ui/x-ui.db"

    # Set panel admin username/password via official x-ui CLI so password hashing stays native
    /usr/local/x-ui/x-ui setting -username "${PANEL_USER}" -password "${PANEL_PASS}" \
        -port "${PANEL_PORT}" -webBasePath "${PANEL_PATH}" >/dev/null

    local xray_bin
    xray_bin="$(find /usr/local/x-ui/bin -maxdepth 1 -type f -name 'xray-linux-*' | head -n 1)"
    [[ -x "$xray_bin" ]] || die "Cannot locate xray binary in /usr/local/x-ui/bin"

    local prov_json
    prov_json="$(python3 - "$xray_bin" <<PY | python3 "${VIT_SRC_DIR}/tools/provision_xui.py"
import json, os, sys
print(json.dumps({
    "db_path": "/etc/x-ui/x-ui.db",
    "xray_bin": sys.argv[1],
    "panel_domain": os.environ["PANEL_DOMAIN"],
    "reality_domain": os.environ["REALITY_DOMAIN"],
    "panel_port": int(os.environ["PANEL_PORT"]),
    "panel_path": os.environ["PANEL_PATH"],
    "panel_user": os.environ["PANEL_USER"],
    "panel_pass": os.environ["PANEL_PASS"],
    "sub_port": int(os.environ["SUB_PORT"]),
    "sub_path": os.environ["SUB_PATH"],
    "reality_port": int(os.environ["REALITY_PORT"]),
    "reality_cover_port": int(os.environ["REALITY_COVER_PORT"]),
    "xhttp_port": int(os.environ["XHTTP_PORT"]),
    "xhttp_path": os.environ["XHTTP_PATH"],
    "client_email": os.environ.get("CLIENT_NAME", "vit-main"),
    "reality_flow": os.environ.get("REALITY_FLOW", "xtls-rprx-vision"),
    "xhttp_mode": os.environ.get("XHTTP_MODE", "auto"),
    "xhttp_xmux": os.environ.get("XHTTP_XMUX", "y") == "y",
    "enable_xhttp_vlessenc": os.environ.get("ENABLE_XHTTP_VLESSENC", "n") == "y",
    "block_bittorrent": os.environ.get("BLOCK_BITTORRENT", "y") == "y",
    "block_private": os.environ.get("BLOCK_PRIVATE", "y") == "y",
    "block_ads": os.environ.get("BLOCK_ADS", "y") == "y",
    "block_ru_outbound": os.environ.get("BLOCK_RU_OUTBOUND", "n") == "y",
    "enable_warp": os.environ.get("ENABLE_WARP", "n") == "y",
    "sub_title": os.environ.get("SUB_TITLE", "VPN"),
    "enable_happ_routing": os.environ.get("ENABLE_HAPP_ROUTING", "y") == "y",
    "happ_always_hwid": os.environ.get("HAPP_ALWAYS_HWID", "n") == "y",
    "enable_incy_routing": os.environ.get("ENABLE_INCY_ROUTING", "y") == "y",
    "enable_hysteria2": os.environ.get("ENABLE_HYSTERIA2", "y") == "y" and not os.environ.get("HY2_OBFS_PASSWORD", ""),
    "hy2_port": 443,
    "hy2_password": os.environ.get("HY2_PASSWORD", ""),
    "enable_amneziawg": os.environ.get("ENABLE_AMNEZIAWG", "y") == "y",
    "awg_port": int(os.environ.get("AWG_PORT", "51820")),
    "awg_public_host": os.environ["REALITY_DOMAIN"],
    "enable_selectel_cdn": os.environ.get("ENABLE_SELECTEL_CDN", "n") == "y",
    "cdn_domain": os.environ.get("CDN_DOMAIN", ""),
    "cdn_xhttp_port": int(os.environ.get("CDN_XHTTP_PORT", "0") or 0),
}))
PY
    )"

    # Export generated URIs & IDs for final summary
    VLESS_REALITY_URI="$(printf '%s' "$prov_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["vless_reality_uri"])')"
    VLESS_XHTTP_URI="$(printf '%s' "$prov_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["vless_xhttp_uri"])')"
    CLIENT_SUB_ID="$(printf '%s' "$prov_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["sub_id"])')"
    HY2_URI="$(printf '%s' "$prov_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("hysteria2_uri", ""))')"
    AWG_PUBLIC_KEY="$(printf '%s' "$prov_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("amneziawg_public_key", ""))')"
    VLESS_CDN_URI="$(printf '%s' "$prov_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("vless_cdn_uri", ""))')"

    # If using native 3x-ui Hysteria 2 inbound, stop standalone vit-hysteria2 to free UDP 443
    if [[ -n "$HY2_URI" ]] && systemctl list-unit-files vit-hysteria2.service --no-legend 2>/dev/null | grep -q vit-hysteria2; then
        systemctl disable --now vit-hysteria2 2>/dev/null || true
    fi

    systemctl restart x-ui
    sleep 2
    systemctl is-active --quiet x-ui || die "x-ui service failed to start after provisioning."
    log_ok "$(t '3x-ui configured with native inbounds (REALITY, XHTTP, optional Hysteria 2 & AmneziaWG 3.1).' \
                '3x-ui настроен с нативными инбаундами (REALITY, XHTTP, опционально Hysteria 2 и AmneziaWG 3.1).')"
}

install_hysteria2() {
    [[ "${ENABLE_HYSTERIA2:-y}" == "y" ]] || return 0
    # When Salamander obfuscation is not requested, Hysteria 2 runs natively inside 3x-ui inbounds.
    if [[ -z "${HY2_OBFS_PASSWORD:-}" && -n "${HY2_URI:-}" ]]; then
        log_ok "$(t 'Hysteria 2 provisioned natively inside 3x-ui inbounds (UDP 443).' \
                    'Hysteria 2 добавлена нативным инбаундом внутрь 3x-ui (UDP 443).')"
        return 0
    fi
    local arch asset_name tmp_dir release_json tag download_url api_sha
    arch="$(detect_arch)"
    asset_name="hysteria-linux-${arch}"
    tmp_dir="$(mktemp -d /tmp/vit-hy2.XXXXXX)"
    chmod 0700 "$tmp_dir"
    trap 'rm -rf -- "${tmp_dir:-}"' RETURN

    log_info "$(t 'Installing official Hysteria2 (UDP 443)...' 'Установка официального Hysteria2 (UDP 443)...')"
    release_json="${tmp_dir}/release.json"
    curl --proto '=https' --tlsv1.2 -fLsS --retry 3 --connect-timeout 15 --max-time 60 \
        "https://api.github.com/repos/apernet/hysteria/releases/latest" -o "$release_json" \
        || die "Cannot reach GitHub Releases API for apernet/hysteria."

    read -r tag download_url api_sha < <(python3 - "$release_json" "$asset_name" <<'PY'
import json, re, sys
rel = json.load(open(sys.argv[1]))
tag = rel["tag_name"]
asset = next((a for a in rel["assets"] if a["name"] == sys.argv[2]), None)
if not asset:
    raise SystemExit("Missing hysteria asset: " + sys.argv[2])
digest = asset.get("digest", "")
if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest):
    raise SystemExit("Hysteria release asset has no sha256 digest")
print(tag, asset["browser_download_url"], digest.split(":", 1)[1])
PY
    )

    download_verified "$download_url" "${tmp_dir}/hysteria" "$api_sha"
    install -m 0755 -o root -g root "${tmp_dir}/hysteria" /usr/local/bin/hysteria

    local obfs_block="" obfs_query=""
    if [[ -n "${HY2_OBFS_PASSWORD:-}" ]]; then
        obfs_block="$(cat <<OBFS

obfs:
  type: salamander
  salamander:
    password: ${HY2_OBFS_PASSWORD}
OBFS
)"
        obfs_query="&obfs=salamander&obfs-password=${HY2_OBFS_PASSWORD}"
    fi

    mkdir -p -m 0750 /etc/hysteria2
    cat > /etc/hysteria2/config.yaml <<EOF
# Managed by 3X-ui-vit — Hysteria2 server (UDP 443)
listen: :443

tls:
  cert: /etc/letsencrypt/live/${REALITY_DOMAIN}/fullchain.pem
  key: /etc/letsencrypt/live/${REALITY_DOMAIN}/privkey.pem
  sniGuard: dns-san

auth:
  type: password
  password: ${HY2_PASSWORD}${obfs_block}

masquerade:
  type: proxy
  proxy:
    url: http://127.0.0.1:$((REALITY_COVER_PORT + 1))
    rewriteHost: true
EOF
    chmod 0600 /etc/hysteria2/config.yaml
    chown root:root /etc/hysteria2/config.yaml

    cat > /etc/systemd/system/vit-hysteria2.service <<'EOF'
[Unit]
Description=Hysteria2 Server (managed by 3X-ui-vit)
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/hysteria server -c /etc/hysteria2/config.yaml
Restart=on-failure
RestartSec=5s
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable vit-hysteria2
    systemctl restart vit-hysteria2
    sleep 2
    systemctl is-active --quiet vit-hysteria2 || die "vit-hysteria2 failed to start."
    HY2_URI="hysteria2://${HY2_PASSWORD}@${REALITY_DOMAIN}:443/?sni=${REALITY_DOMAIN}${obfs_query}#vit-hysteria2"
    log_ok "$(t "Hysteria2 ${tag} active on UDP 443." "Hysteria2 ${tag} запущен на UDP 443.")"
}

update_geo_databases() {
    local bin_dir="/usr/local/x-ui/bin" tmp_dir
    [[ -d "$bin_dir" ]] || die "$(t '3x-ui bin directory not found.' 'Каталог /usr/local/x-ui/bin не найден.')"
    tmp_dir="$(mktemp -d /tmp/vit-geo.XXXXXX)"
    chmod 0700 "$tmp_dir"
    trap 'rm -rf -- "${tmp_dir:-}"' RETURN

    log_info "$(t 'Updating GeoIP and GeoSite databases (Loyalsoldier/v2ray-rules-dat)...' \
                  'Обновление баз GeoIP и GeoSite (Loyalsoldier/v2ray-rules-dat)...')"
    curl --proto '=https' --tlsv1.2 -fLsS --retry 3 --connect-timeout 15 --max-time 120 \
        "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" \
        -o "${tmp_dir}/geoip.dat" || die "Failed to download geoip.dat"
    curl --proto '=https' --tlsv1.2 -fLsS --retry 3 --connect-timeout 15 --max-time 120 \
        "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geosite.dat" \
        -o "${tmp_dir}/geosite.dat" || die "Failed to download geosite.dat"

    install -m 0644 "${tmp_dir}/geoip.dat" "${bin_dir}/geoip.dat"
    install -m 0644 "${tmp_dir}/geosite.dat" "${bin_dir}/geosite.dat"

    if systemctl is-active --quiet x-ui; then
        systemctl restart x-ui
    fi
    log_ok "$(t 'GeoIP / GeoSite updated.' 'Базы GeoIP / GeoSite обновлены.')"
}

switch_hy2_native() {
    [[ -f "$VIT_STATE_FILE" ]] || die "$(t 'State file not found. Run install first.' 'Файл state.json не найден. Сначала выполните установку.')"
    [[ -f /etc/x-ui/x-ui.db ]] || die "$(t '/etc/x-ui/x-ui.db not found.' 'База /etc/x-ui/x-ui.db не найдена.')"

    log_info "$(t 'Switching Hysteria 2 to native 3x-ui inbound (without Salamander)...' \
                  'Перенос Hysteria 2 в нативный инбаунд 3x-ui (без Salamander)...')"

    if systemctl list-unit-files vit-hysteria2.service --no-legend 2>/dev/null | grep -q vit-hysteria2; then
        systemctl disable --now vit-hysteria2 2>/dev/null || true
    fi

    local hy2_pass=""
    if [[ -f /etc/hysteria2/config.yaml ]]; then
        hy2_pass="$(awk '/^auth:/{f=1;next} f && /^  password:/{print $2; exit}' /etc/hysteria2/config.yaml 2>/dev/null || true)"
    fi
    [[ -n "$hy2_pass" ]] || hy2_pass="$(rand_alnum 24)"

    local out_json hy2_uri
    out_json="$(python3 - "$VIT_STATE_FILE" "$hy2_pass" <<'PY' | python3 "${VIT_SRC_DIR}/tools/provision_xui.py"
import json, sqlite3, sys
state = json.load(open(sys.argv[1]))
sub_id = ""
conn = sqlite3.connect("/etc/x-ui/x-ui.db")
try:
    row = conn.execute("SELECT settings FROM inbounds WHERE tag = 'vit-vless-reality' LIMIT 1").fetchone()
    if row and row[0]:
        clients = json.loads(row[0]).get("clients") or []
        if clients:
            sub_id = clients[0].get("subId", "")
finally:
    conn.close()
print(json.dumps({
    "mode": "hy2-native",
    "db_path": "/etc/x-ui/x-ui.db",
    "reality_domain": state["reality_domain"],
    "reality_cover_port": state["reality_cover_port"],
    "hy2_port": 443,
    "hy2_password": sys.argv[2],
    "sub_id": sub_id,
}))
PY
    )"

    hy2_uri="$(printf '%s' "$out_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["hysteria2_uri"])')"

    python3 - "$VIT_STATE_FILE" <<'PY'
import json, sys
path = sys.argv[1]
d = json.load(open(path))
d["hysteria2"] = True
d["hysteria2_obfs"] = False
with open(path, "w") as f:
    json.dump(d, f, indent=2)
PY

    systemctl restart x-ui
    sleep 2
    systemctl is-active --quiet x-ui || die "x-ui failed to restart after adding native Hysteria 2 inbound."
    log_ok "$(t 'Hysteria 2 is now active inside 3x-ui inbounds (UDP 443).' \
                'Hysteria 2 теперь активна прямо внутри инбаундов 3x-ui (UDP 443).')"
    printf '\nHysteria2 URI:\n%s\n\n' "$hy2_uri"
}

install_mtr_backend() {
    log_info "$(t 'Setting up isolated MTR diagnostics backend...' 'Настройка изолированного MTR-бэкенда диагностики...')"
    if ! id -u vit-mtr >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin vit-mtr
    fi
    # Ensure parent dir is traversable (0711) without exposing directory listing; state.json stays 0600 root:root.
    install -d -m 0711 -o root -g root /opt/vit-xui
    chmod 0711 /opt/vit-xui
    install -d -m 0755 -o root -g root /opt/vit-xui/bin
    install -m 0755 -o root -g root "${VIT_SRC_DIR}/tools/mtr_backend.py" /opt/vit-xui/bin/mtr_backend.py

    cat > /etc/systemd/system/vit-mtr.service <<EOF
[Unit]
Description=3X-ui-vit Loopback MTR Diagnostics Service
After=network-online.target

[Service]
Type=simple
User=vit-mtr
Group=vit-mtr
ExecStart=/usr/bin/python3 /opt/vit-xui/bin/mtr_backend.py --port ${MTR_PORT}
Restart=on-failure
RestartSec=3s
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable vit-mtr
    systemctl restart vit-mtr
    sleep 1
    systemctl is-active --quiet vit-mtr || die "vit-mtr service failed to start."
    log_ok "$(t "MTR backend active on 127.0.0.1:${MTR_PORT}." "MTR-бэкенд запущен на 127.0.0.1:${MTR_PORT}.")"
}

check_youtube_stream() {
    log_info "$(t 'Checking YouTube 1 MiB video stream download from this VPS...' \
                  'Проверка загрузки 1 МиБ видеопотока YouTube с этого VPS...')"
    local ua='Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15'
    local visitor="" player="" stream_url="" result=""
    visitor="$(curl -4 -fsSL -m 30 --connect-timeout 10 -A "$ua" 'https://www.youtube.com/watch?v=YE7VzlLtp-4' 2>/dev/null \
        | sed -n 's/.*"VISITOR_DATA" *: *"\([^"]*\)".*/\1/p' | head -n 1 || true)"
    if [[ -z "$visitor" ]]; then
        log_err "$(t 'Failed to fetch YouTube watch page / VISITOR_DATA.' 'Не удалось получить страницу YouTube / VISITOR_DATA.')"
        return 1
    fi
    player="$(curl -4 -fsSL -m 30 --connect-timeout 10 -A "$ua" \
        -H 'Content-Type: application/json' \
        -H "X-Goog-Visitor-Id: ${visitor}" \
        -d "{\"context\":{\"client\":{\"clientName\":\"VISIONOS\",\"clientVersion\":\"1.02\",\"visitorData\":\"${visitor}\"}},\"videoId\":\"YE7VzlLtp-4\"}" \
        'https://www.youtube.com/youtubei/v1/player?prettyPrint=false' 2>/dev/null || true)"
    stream_url="$(printf '%s' "$player" \
        | grep -oE '"url" *: *"https://[^"]*googlevideo\.com/videoplayback[^"]*"' \
        | head -n 1 | cut -d '"' -f 4 | sed 's/\\u0026/\&/g;s#\\/#/#g' || true)"
    if [[ -z "$stream_url" ]]; then
        log_err "$(t 'No playable googlevideo.com stream URL returned.' 'Не удалось получить ссылку на поток googlevideo.com.')"
        return 1
    fi
    result="$(curl -4 -fsSL -m 30 --connect-timeout 10 -A "$ua" -r 0-1048575 -o /dev/null -w 'HTTP %{http_code}; bytes %{size_download}' "$stream_url" 2>/dev/null || true)"
    printf '  %s\n' "$result"
    if [[ "$result" == "HTTP 206; bytes 1048576" ]]; then
        log_ok "$(t 'YouTube video stream check PASSED (1 MiB downloaded).' 'Проверка YouTube пройдена (1 МиБ видеопотока загружен).')"
        return 0
    fi
    log_warn "$(t 'YouTube video stream check did not return full 1 MiB chunk.' 'YouTube вернул неполный фрагмент видеопотока.')"
    return 1
}
