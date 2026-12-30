#!/usr/bin/env bash
# 3X-ui-vit — Optional Selectel CDN origin adapter & XHTTP integration
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

CDN_ADAPTER_DIR="/opt/vit-xui/cdn-adapter"
CDN_ADAPTER_BIN="${CDN_ADAPTER_DIR}/vit-cdn-adapter"
CDN_ADAPTER_ROUTES="${CDN_ADAPTER_DIR}/routes.inc"
CDN_ADAPTER_UNIT="/etc/systemd/system/vit-cdn-adapter.service"
CDN_TOKEN_FILE="/etc/vit-xui/selectel.token"
CDN_ASSET_ROOT="/var/www/vit-sites/cdn-origin"
CDN_ASSET_FILE="${CDN_ASSET_ROOT}/assets/player.js"

ensure_selectel_token() {
    mkdir -p -m 0750 /etc/vit-xui
    if [[ -f "$CDN_TOKEN_FILE" ]] && grep -qxE '[0-9a-f]{64}' "$CDN_TOKEN_FILE"; then
        chmod 0600 "$CDN_TOKEN_FILE"
        chown root:root "$CDN_TOKEN_FILE"
        return 0
    fi
    umask 077
    rand_hex 32 > "$CDN_TOKEN_FILE"
    chmod 0600 "$CDN_TOKEN_FILE"
    chown root:root "$CDN_TOKEN_FILE"
    log_ok "$(t "Generated X-Origin-Auth token at ${CDN_TOKEN_FILE}." \
                "Сгенерирован токен X-Origin-Auth: ${CDN_TOKEN_FILE}.")"
}

deploy_cdn_cover_asset() {
    mkdir -p -m 0755 "${CDN_ASSET_ROOT}/assets"
    cat > "$CDN_ASSET_FILE" <<'PLAYER'
/* Media player time display */
(() => {
  'use strict';
  function formatTime(value) {
    if (!Number.isFinite(value) || value < 0) return '--:--';
    const seconds = Math.floor(value);
    const minutes = Math.floor(seconds / 60);
    const pad = n => String(n).padStart(2, '0');
    const hours = Math.floor(minutes / 60);
    return (hours ? hours + ':' : '') + pad(minutes % 60) + ':' + pad(seconds % 60);
  }

  function init() {
    document.querySelectorAll('[data-player]').forEach(player => {
      const media = player.querySelector('audio, video');
      const display = player.querySelector('[data-time]');
      if (!media || !display) return;
      const update = () => {
        display.textContent = formatTime(media.currentTime) + ' / ' + formatTime(media.duration);
      };
      for (const event of ['timeupdate', 'durationchange', 'emptied']) {
        media.addEventListener(event, update);
      }
      update();
    });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init, { once: true });
  } else {
    init();
  }
})();
PLAYER
    chmod 0644 "$CDN_ASSET_FILE"
    log_ok "$(t "Deployed cover asset ${CDN_ASSET_FILE}." "Размещён файл маскировки ${CDN_ASSET_FILE}.")"
}

install_cdn_adapter_binary() {
    local arch asset_name release_base sums_tmp expected_sha
    arch="$(detect_arch)"
    case "$arch" in
        amd64|arm64) ;;
        *) die "$(t "CDN adapter supports amd64/arm64 only (got ${arch})." "CDN-адаптер поддерживает только amd64/arm64 (обнаружено: ${arch}).")" ;;
    esac

    mkdir -p -m 0750 "$CDN_ADAPTER_DIR"

    # Prefer building from local source when Go is available and user requested local build
    if [[ "${CDN_ADAPTER_BUILD_FROM_SOURCE:-n}" == "y" ]] && command -v go >/dev/null 2>&1 && [[ -d "${VIT_SRC_DIR}/tools/cdn_adapter" ]]; then
        log_info "$(t 'Building vit-cdn-adapter from local Go source...' 'Сборка vit-cdn-adapter из локальных исходников Go...')"
        (
            cd "${VIT_SRC_DIR}/tools/cdn_adapter"
            CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath -ldflags="-s -w" -o "$CDN_ADAPTER_BIN" .
        )
        chmod 0755 "$CDN_ADAPTER_BIN"
        return 0
    fi

    # Download prebuilt static binary + SHA256SUMS from GitHub Releases
    asset_name="vit-cdn-adapter-linux-${arch}"
    release_base="${CDN_ADAPTER_RELEASE_URL:-https://github.com/${VIT_REPO}/releases/download/${VIT_VERSION}}"
    sums_tmp="$(mktemp /tmp/vit-cdn-sums.XXXXXX)"
    trap 'rm -f -- "${sums_tmp:-}"' RETURN

    log_info "$(t "Downloading ${asset_name} from ${release_base}..." "Загрузка ${asset_name} из ${release_base}...")"
    if ! curl --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 60 "${release_base}/SHA256SUMS" -o "$sums_tmp"; then
        if command -v go >/dev/null 2>&1 && [[ -d "${VIT_SRC_DIR}/tools/cdn_adapter" ]]; then
            log_warn "$(t 'Release SHA256SUMS not found; falling back to local Go build...' \
                          'Release SHA256SUMS не найден; собираем локально из Go...')"
            (
                cd "${VIT_SRC_DIR}/tools/cdn_adapter"
                CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath -ldflags="-s -w" -o "$CDN_ADAPTER_BIN" .
            )
            chmod 0755 "$CDN_ADAPTER_BIN"
            return 0
        fi
        die "$(t "Cannot download ${release_base}/SHA256SUMS. Ensure a release with ${asset_name} exists or install Go." \
                 "Не удалось скачать ${release_base}/SHA256SUMS. Убедитесь, что релиз с ${asset_name} опубликован, или установите Go.")"
    fi

    expected_sha="$(awk -v f="$asset_name" '$2==f {print $1; exit}' "$sums_tmp")"
    [[ -n "$expected_sha" ]] || die "SHA-256 entry for ${asset_name} not found in SHA256SUMS."
    download_verified "${release_base}/${asset_name}" "$CDN_ADAPTER_BIN" "$expected_sha"
    chmod 0755 "$CDN_ADAPTER_BIN"
    log_ok "$(t "Installed verified ${CDN_ADAPTER_BIN}." "Установлен проверенный ${CDN_ADAPTER_BIN}.")"
}

write_cdn_adapter_routes() {
    local adapter_port="$1"
    mkdir -p -m 0750 "$CDN_ADAPTER_DIR"
    cat > "$CDN_ADAPTER_ROUTES" <<EOF
    location = /api/stream-v2 {
        if (\$vit_cdn_allowed = 0) { return 404; }
        add_header Cache-Control "no-store, no-cache, must-revalidate, private, no-transform" always;
        add_header Pragma "no-cache" always;
        rewrite ^/api/stream-v2\$ /api/stream/ break;
        proxy_pass http://127.0.0.1:${adapter_port};
        proxy_next_upstream off;
        proxy_cache off;
        proxy_hide_header Cache-Control;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP "";
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Origin-Auth "";
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1d;
        proxy_send_timeout 1d;
        gzip off;
    }

    location ^~ /api/stream-v2/ {
        if (\$vit_cdn_allowed = 0) { return 404; }
        add_header Cache-Control "no-store, no-cache, must-revalidate, private, no-transform" always;
        add_header Pragma "no-cache" always;
        rewrite ^/api/stream-v2/(.*)\$ /api/stream/\$1 break;
        proxy_pass http://127.0.0.1:${adapter_port};
        proxy_next_upstream off;
        proxy_cache off;
        proxy_hide_header Cache-Control;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP "";
        proxy_set_header X-Forwarded-For "";
        proxy_set_header X-Origin-Auth "";
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 1d;
        proxy_send_timeout 1d;
        gzip off;
    }
EOF
    chmod 0644 "$CDN_ADAPTER_ROUTES"
}

install_selectel_cdn_adapter() {
    local adapter_port="${CDN_ADAPTER_PORT:?CDN_ADAPTER_PORT is required}"
    local backend_port="${CDN_XHTTP_PORT:?CDN_XHTTP_PORT is required}"

    ensure_selectel_token
    deploy_cdn_cover_asset
    install_cdn_adapter_binary
    write_cdn_adapter_routes "$adapter_port"

    cat > "$CDN_ADAPTER_UNIT" <<EOF
[Unit]
Description=3X-ui-vit Selectel CDN gzip stream adapter
After=network.target
StartLimitIntervalSec=0

[Service]
Type=simple
DynamicUser=yes
Environment=GOMEMLIMIT=192MiB
ExecStart=${CDN_ADAPTER_BIN} -listen 127.0.0.1:${adapter_port} -backend 127.0.0.1:${backend_port} -force-client-gzip -ttl 0 -max-downlinks 128 -global-filler-rate 262144 -global-filler-burst 1048576 -stream-filler-rate 8192 -stream-filler-burst 16384
Restart=on-failure
RestartSec=2s
TimeoutStopSec=15s
KillMode=control-group
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictRealtime=yes
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_UNIX
SystemCallArchitectures=native
CapabilityBoundingSet=
AmbientCapabilities=
MemoryAccounting=yes
MemoryMax=256M
TasksMax=256
LimitNOFILE=16384
UMask=0077
StandardOutput=journal
StandardError=journal
SyslogIdentifier=vit-cdn-adapter

[Install]
WantedBy=multi-user.target
EOF
    chmod 0644 "$CDN_ADAPTER_UNIT"

    systemctl daemon-reload
    systemctl enable --now vit-cdn-adapter

    local code="" i
    for i in $(seq 1 10); do
        code="$(curl -sS --max-time 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${adapter_port}/__gzip_stream_health" 2>/dev/null || true)"
        [[ "$code" == "204" ]] && break
        sleep 0.5
    done
    [[ "$code" == "204" ]] || die "$(t "vit-cdn-adapter healthcheck failed (HTTP ${code:-000})." "Проверка vit-cdn-adapter не пройдена (HTTP ${code:-000}).")"
    log_ok "$(t "vit-cdn-adapter active on 127.0.0.1:${adapter_port} -> 127.0.0.1:${backend_port}." \
                "vit-cdn-adapter активен: 127.0.0.1:${adapter_port} -> 127.0.0.1:${backend_port}.")"
}

verify_selectel_cdn_local() {
    local origin_domain="$1" token code_no_auth code_auth code_js
    token="$(cat "$CDN_TOKEN_FILE")"
    code_no_auth="$(curl -sS --max-time 5 --resolve "${origin_domain}:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://${origin_domain}/healthz" || true)"
    code_auth="$(printf 'X-Origin-Auth: %s\n' "$token" | curl -sS --max-time 5 --resolve "${origin_domain}:443:127.0.0.1" -H @- -o /dev/null -w '%{http_code}' "https://${origin_domain}/healthz" || true)"
    code_js="$(curl -sS --max-time 5 --resolve "${origin_domain}:443:127.0.0.1" -o /dev/null -w '%{http_code}' "https://${origin_domain}/assets/player.js" || true)"
    if [[ "$code_no_auth" == "404" && "$code_auth" == "200" && "$code_js" == "200" ]]; then
        log_ok "$(t 'Local CDN origin checks passed (404 / 200 / 200).' 'Локальные проверки CDN origin пройдены (404 / 200 / 200).')"
    else
        log_warn "$(t "Local CDN origin check unexpected codes: no_auth=${code_no_auth}, auth=${code_auth}, js=${code_js}" \
                      "Неожиданные коды проверки CDN origin: без_токена=${code_no_auth}, с_токеном=${code_auth}, js=${code_js}")"
    fi
}

print_selectel_cdn_checklist() {
    local origin_domain="$1" cdn_domain="$2" token
    token="$(cat "$CDN_TOKEN_FILE")"
    cat <<EOF

--- Selectel CDN ---
Origin Domain:  ${origin_domain} (A-record -> this VPS, DNS only)
Public Domain:  ${cdn_domain} (CNAME -> Selectel tech domain, DNS only)
X-Origin-Auth:  ${token}
VLESS CDN URI:  ${VLESS_CDN_URI:-}

Selectel Panel Checklist:
  1. Origin: HTTPS :443, verify cert ON, SNI=${origin_domain}, Host=${origin_domain}
  2. Timeouts: connect=30s, send=9999s, read=9999s
  3. Caching: OFF | GZip compression: OFF
  4. Allowed HTTP methods: add POST
  5. Request header to origin: X-Origin-Auth = ${token}
  6. Issue Let's Encrypt cert for ${cdn_domain} & enable HTTPS delivery
  7. Click "Apply" ONCE at the very end (each apply takes ~1 hour).
EOF
}

enable_selectel_cdn() {
    require_root
    [[ -f "$VIT_STATE_FILE" ]] || die "$(t 'State file not found. Run full install first.' 'Файл state.json не найден. Сначала выполните полную установку.')"
    local mode
    mode="$(state_get mode || true)"
    [[ "$mode" != "relay" ]] || die "$(t 'Relay mode does not support Selectel CDN.' 'Режим Relay не поддерживает Selectel CDN.')"

    local panel_domain reality_domain acme_email=""
    panel_domain="$(state_get panel_domain)"
    reality_domain="$(state_get reality_domain)"

    log_warn "$(t 'Tip: use neutral domain names (e.g. static.*, assets.*), NOT vpn.* or panel.*' \
                  'Совет: используйте нейтральные имена доменов (static.*, assets.*), НЕ vpn.* и НЕ panel.*')"
    prompt_domain "$(t 'CDN origin domain (A-record -> this VPS, DNS only)' \
                       'Домен источника CDN (A-запись -> этот VPS, DNS only)')" CDN_ORIGIN_DOMAIN
    if [[ "$CDN_ORIGIN_DOMAIN" == "$panel_domain" || "$CDN_ORIGIN_DOMAIN" == "$reality_domain" ]]; then
        die "$(t 'CDN origin domain must differ from Panel and REALITY domains.' \
                 'Домен источника CDN должен отличаться от доменов панели и REALITY.')"
    fi
    prompt_domain "$(t 'CDN public domain (CNAME -> Selectel tech domain, DNS only)' \
                       'Публичный домен CDN (CNAME -> технический домен Selectel, DNS only)')" CDN_DOMAIN
    if [[ "$CDN_DOMAIN" == "$CDN_ORIGIN_DOMAIN" || "$CDN_DOMAIN" == "$panel_domain" || "$CDN_DOMAIN" == "$reality_domain" ]]; then
        die "$(t 'CDN public domain must be unique.' 'Публичный домен CDN должен быть уникальным.')"
    fi

    printf '%s: ' "$(t 'Email for Let'\''s Encrypt notices (optional, Enter to skip)' 'Email для Let'\''s Encrypt (необязательно, Enter чтобы пропустить)')"
    IFS= read -r acme_email || true

    local existing_xhttp existing_adapter
    existing_xhttp="$(state_get cdn_xhttp_port || true)"
    existing_adapter="$(state_get cdn_adapter_port || true)"
    CDN_XHTTP_PORT="${existing_xhttp:-$(pick_free_port 51001 52000)}"
    CDN_ADAPTER_PORT="${existing_adapter:-$(pick_free_port 52001 53000)}"
    export CDN_ORIGIN_DOMAIN CDN_DOMAIN CDN_XHTTP_PORT CDN_ADAPTER_PORT ENABLE_SELECTEL_CDN="y"

    create_backup
    issue_tls_certificate "$CDN_ORIGIN_DOMAIN" "$acme_email"
    install_selectel_cdn_adapter

    local xray_bin="/usr/local/x-ui/bin/xray-linux-$(detect_arch)"
    [[ -x "$xray_bin" ]] || die "Xray binary not found: ${xray_bin}"

    local out_json sub_id
    sub_id="$(python3 - <<'PY'
import sqlite3
conn = sqlite3.connect("/etc/x-ui/x-ui.db")
try:
    row = conn.execute("SELECT settings FROM inbounds WHERE tag='vit-vless-xhttp' LIMIT 1").fetchone()
    import json
    if row and row[0]:
        clients = json.loads(row[0]).get("clients") or []
        if clients:
            print(clients[0].get("subId", ""))
finally:
    conn.close()
PY
    )"

    out_json="$(python3 - "$xray_bin" "$sub_id" <<'PY' | python3 "${VIT_SRC_DIR}/tools/provision_xui.py"
import json, os, sys
print(json.dumps({
    "mode": "cdn-enable",
    "db_path": "/etc/x-ui/x-ui.db",
    "xray_bin": sys.argv[1],
    "cdn_domain": os.environ["CDN_DOMAIN"],
    "cdn_xhttp_port": int(os.environ["CDN_XHTTP_PORT"]),
    "sub_id": sys.argv[2],
}))
PY
    )"
    VLESS_CDN_URI="$(printf '%s' "$out_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("vless_cdn_uri",""))')"

    python3 - "$VIT_STATE_FILE" "$CDN_ORIGIN_DOMAIN" "$CDN_DOMAIN" "$CDN_XHTTP_PORT" "$CDN_ADAPTER_PORT" "$CDN_TOKEN_FILE" <<'PY'
import json, sys
path, origin_d, cdn_d, xhttp_p, adapter_p, token_f = sys.argv[1:7]
data = json.load(open(path))
data.update({
    "cdn_selectel": True,
    "cdn_origin_domain": origin_d,
    "cdn_domain": cdn_d,
    "cdn_xhttp_port": int(xhttp_p),
    "cdn_adapter_port": int(adapter_p),
    "cdn_token_file": token_f,
})
with open(path, "w") as f:
    json.dump(data, f, indent=2)
PY

    systemctl restart x-ui
    update_nginx_config
    verify_selectel_cdn_local "$CDN_ORIGIN_DOMAIN"
    print_selectel_cdn_checklist "$CDN_ORIGIN_DOMAIN" "$CDN_DOMAIN"
    log_ok "$(t 'Selectel CDN enabled without reinstalling 3x-ui.' 'Selectel CDN включён без переустановки 3x-ui.')"
}

disable_selectel_cdn() {
    require_root
    [[ -f "$VIT_STATE_FILE" ]] || die "$(t 'State file not found.' 'Файл state.json не найден.')"
    if ! prompt_yn "$(t 'Disable Selectel CDN inbound, adapter, and Nginx origin vhost?' \
                        'Отключить инбаунд Selectel CDN, адаптер и origin-хост Nginx?')" "n"; then
        log_info "$(t 'Cancelled.' 'Отменено.')"
        return 0
    fi

    create_backup
    systemctl disable --now vit-cdn-adapter 2>/dev/null || true
    rm -f /etc/nginx/sites-enabled/vit-cdn-origin.conf

    python3 - <<'PY' | python3 "${VIT_SRC_DIR}/tools/provision_xui.py" >/dev/null
import json
print(json.dumps({
    "mode": "cdn-disable",
    "db_path": "/etc/x-ui/x-ui.db",
}))
PY

    python3 - "$VIT_STATE_FILE" <<'PY'
import json, sys
path = sys.argv[1]
data = json.load(open(path))
data["cdn_selectel"] = False
with open(path, "w") as f:
    json.dump(data, f, indent=2)
PY

    systemctl restart x-ui
    update_nginx_config
    log_ok "$(t 'Selectel CDN disabled. Token and adapter files kept for easy re-enable.' \
                'Selectel CDN отключён. Токен и файлы адаптера сохранены для повторного включения.')"
}
