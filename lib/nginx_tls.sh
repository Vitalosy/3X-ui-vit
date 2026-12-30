#!/usr/bin/env bash
# 3X-ui-vit — Nginx SNI router, ACME/Certbot TLS, and static cover site publishing
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

deploy_cover_sites() {
    local src_root="${VIT_SRC_DIR}/sites"
    [[ -d "${src_root}/panel" && -d "${src_root}/reality" ]] \
        || die "Cover site templates missing under ${src_root}"

    log_info "$(t 'Validating static cover sites...' 'Проверка статических сайтов-заглушек...')"
    python3 "${VIT_SRC_DIR}/tools/verify_cover.py" "${src_root}/panel" "${src_root}/reality" \
        || die "Static cover site verification failed."

    install -d -m 0755 -o root -g root /var/www/vit-sites /var/www/acme
    rm -rf /var/www/vit-sites/panel /var/www/vit-sites/reality
    cp -a "${src_root}/panel" /var/www/vit-sites/panel
    cp -a "${src_root}/reality" /var/www/vit-sites/reality
    cat > /var/www/vit-sites/xui-favicon.svg <<'EOF'
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
  <rect width="64" height="64" rx="14" fill="#0f172a"/>
  <rect x="3" y="3" width="58" height="58" rx="11" fill="none" stroke="#10b981" stroke-width="3"/>
  <text x="32" y="42" text-anchor="middle" font-family="system-ui,Segoe UI,Arial,sans-serif" font-size="28" font-weight="800" fill="#10b981">3X</text>
</svg>
EOF
    chown -R root:root /var/www/vit-sites
    find /var/www/vit-sites -type d -exec chmod 0755 {} +
    find /var/www/vit-sites -type f -exec chmod 0644 {} +
    log_ok "$(t 'Cover sites published to /var/www/vit-sites.' 'Сайты-заглушки развёрнуты в /var/www/vit-sites.')"
}

configure_nginx_base() {
    mkdir -p /etc/nginx/stream.d /etc/nginx/sites-available /etc/nginx/sites-enabled /var/www/acme

    # Ensure main nginx.conf includes /etc/nginx/stream.d/*.conf
    if ! grep -q 'include /etc/nginx/stream.d/\*\.conf;' /etc/nginx/nginx.conf; then
        cp -a /etc/nginx/nginx.conf /etc/nginx/nginx.conf.vit-bak
        cat >> /etc/nginx/nginx.conf <<'EOF'

# Managed by 3X-ui-vit
stream {
    include /etc/nginx/stream.d/*.conf;
}
EOF
    fi

    # Remove stock default site so port 80/443 belong cleanly to our configs
    rm -f /etc/nginx/sites-enabled/default

    # HTTP port 80: ACME webroot + HTTPS redirect
    local listen_v6=""
    if has_public_ipv6; then
        listen_v6="    listen [::]:80 default_server;"
    fi

    cat > /etc/nginx/sites-available/vit-acme.conf <<EOF
# Managed by 3X-ui-vit — ACME webroot and HTTPS redirect
server {
    listen 80 default_server;
${listen_v6}
    server_name _;

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
        default_type "text/plain";
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    ln -sf /etc/nginx/sites-available/vit-acme.conf /etc/nginx/sites-enabled/vit-acme.conf
    nginx -t
    systemctl enable nginx
    systemctl reload nginx || systemctl restart nginx
}

issue_tls_certificate() {
    local domain="$1" email="$2"
    if [[ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" && -f "/etc/letsencrypt/live/${domain}/privkey.pem" ]]; then
        log_ok "$(t "Existing certificate found for ${domain}." "Найден существующий сертификат для ${domain}.")"
        return 0
    fi
    log_info "$(t "Issuing Let's Encrypt certificate for ${domain}..." "Выпуск сертификата Let's Encrypt для ${domain}...")"
    local -a email_arg=(--register-unsafely-without-email)
    if [[ -n "$email" ]]; then
        email_arg=(--email "$email")
    fi
    certbot certonly --webroot -w /var/www/acme \
        -d "$domain" --non-interactive --agree-tos "${email_arg[@]}" --key-type ecdsa \
        || die "$(t "Certbot failed for ${domain}. Verify DNS A/AAAA records and port 80." \
                    "Certbot не смог выпустить сертификат для ${domain}. Проверьте DNS и порт 80.")"
    log_ok "$(t "TLS certificate issued for ${domain}." "TLS-сертификат выпущен для ${domain}.")"
}

install_certbot_deploy_hook() {
    mkdir -p /etc/letsencrypt/renewal-hooks/deploy
    cat > /etc/letsencrypt/renewal-hooks/deploy/vit-xui-reload <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
systemctl reload nginx || true
if systemctl is-active --quiet x-ui; then
    systemctl restart x-ui || true
fi
if systemctl is-active --quiet vit-hysteria2; then
    systemctl restart vit-hysteria2 || true
fi
EOF
    chmod 0755 /etc/letsencrypt/renewal-hooks/deploy/vit-xui-reload
    chown root:root /etc/letsencrypt/renewal-hooks/deploy/vit-xui-reload
}

render_nginx_stack() {
    # Expects globals:
    # PANEL_DOMAIN, REALITY_DOMAIN, PANEL_PORT, SUB_PORT, XHTTP_PORT,
    # REALITY_PORT, REALITY_COVER_PORT, HTTPS_INTERNAL_PORT, MTR_PORT,
    # PANEL_PATH, SUB_PATH, XHTTP_PATH, DIAG_PATH,
    # ENABLE_ADGUARD (y/n), AGH_WEB_PORT, AGH_PATH
    local v6_443="" v6_853=""
    if has_public_ipv6; then
        v6_443="    listen [::]:443 reuseport;"
        v6_853="    listen [::]:853 ssl;"
    fi

    # 1. Stream SNI router on TCP 443
    local cdn_sni_line="" stream_timeout="10m"
    if [[ "${ENABLE_SELECTEL_CDN:-n}" == "y" && -n "${CDN_ORIGIN_DOMAIN:-}" ]]; then
        cdn_sni_line="    ${CDN_ORIGIN_DOMAIN}  127.0.0.1:${HTTPS_INTERNAL_PORT};"
        stream_timeout="1d"
    fi

    cat > /etc/nginx/stream.d/vit-sni-router.conf <<EOF
# Managed by 3X-ui-vit — Layer-4 SNI Router
map \$ssl_preread_server_name \$vit_sni_backend {
    ${REALITY_DOMAIN}  127.0.0.1:${REALITY_PORT};
    ${PANEL_DOMAIN}    127.0.0.1:${HTTPS_INTERNAL_PORT};
${cdn_sni_line}
    default            127.0.0.1:${HTTPS_INTERNAL_PORT};
}

server {
    listen 443 reuseport;
${v6_443}
    ssl_preread on;
    proxy_connect_timeout 10s;
    proxy_timeout ${stream_timeout};
    proxy_protocol on;
    proxy_pass \$vit_sni_backend;
}
EOF

    # Optional DNS-over-TLS (port 853) when AdGuard Home is enabled
    if [[ "${ENABLE_ADGUARD:-n}" == "y" ]]; then
        cat > /etc/nginx/stream.d/vit-dot.conf <<EOF
# Managed by 3X-ui-vit — DNS-over-TLS (port 853 -> AdGuard Home)
server {
    listen 853 ssl;
${v6_853}
    ssl_certificate     /etc/letsencrypt/live/${PANEL_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${PANEL_DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:VIT_DOT:10m;
    proxy_pass          127.0.0.1:5353;
}
EOF
    else
        rm -f /etc/nginx/stream.d/vit-dot.conf
    fi

    # 2. REALITY fallback local HTTPS/HTTP cover server (loopback only)
    cat > /etc/nginx/sites-available/vit-reality-cover.conf <<EOF
# Managed by 3X-ui-vit — Cover site for REALITY fallback & Hysteria2 masquerade
server {
    listen 127.0.0.1:${REALITY_COVER_PORT} ssl proxy_protocol;
    http2 on;
    server_name ${REALITY_DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${REALITY_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${REALITY_DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;

    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;

    root /var/www/vit-sites/reality;
    index index.html;
    server_tokens off;
    absolute_redirect off;

    error_page 404 /404.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
}

server {
    listen 127.0.0.1:$((REALITY_COVER_PORT + 1));
    server_name ${REALITY_DOMAIN} _;

    root /var/www/vit-sites/reality;
    index index.html;
    server_tokens off;
    absolute_redirect off;

    error_page 404 /404.html;
    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

    # Optional AdGuard Home web UI + DoH locations
    local agh_locations=""
    if [[ "${ENABLE_ADGUARD:-n}" == "y" ]]; then
        agh_locations=$(cat <<EOF

    location /${AGH_PATH}/ {
        proxy_pass http://127.0.0.1:${AGH_WEB_PORT}/;
        proxy_redirect / /${AGH_PATH}/;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }

    location = /dns-query {
        proxy_pass http://127.0.0.1:${AGH_WEB_PORT}/dns-query;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }
EOF
)
    fi

    # 3. Panel domain HTTPS reverse proxy + XHTTP + Diagnostics + Cover site
    cat > /etc/nginx/sites-available/vit-panel.conf <<EOF
# Managed by 3X-ui-vit — Panel, Subscription, XHTTP, Diagnostics, and Cover Site
server {
    listen 127.0.0.1:${HTTPS_INTERNAL_PORT} ssl proxy_protocol default_server;
    http2 on;
    server_name ${PANEL_DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${PANEL_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${PANEL_DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_session_cache   shared:VIT_TLS:10m;
    ssl_session_timeout 1d;

    set_real_ip_from 127.0.0.1;
    real_ip_header proxy_protocol;

    server_tokens off;
    absolute_redirect off;
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-Frame-Options "SAMEORIGIN" always;

    # 3x-ui Web Panel Favicon (served only inside secret panel path)
    location = /${PANEL_PATH}/vit-favicon.svg {
        alias /var/www/vit-sites/xui-favicon.svg;
        default_type image/svg+xml;
        add_header Cache-Control "public, max-age=86400";
    }

    # 3x-ui Web Panel
    location ^~ /${PANEL_PATH}/ {
        proxy_pass http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Accept-Encoding "";
        sub_filter '</head>' '<link rel="icon" type="image/svg+xml" href="/${PANEL_PATH}/vit-favicon.svg"><link rel="shortcut icon" href="/${PANEL_PATH}/vit-favicon.svg"></head>';
        sub_filter_once on;
        proxy_read_timeout 300s;
    }

    # 3x-ui Subscription endpoint
    location ^~ /${SUB_PATH}/ {
        proxy_pass http://127.0.0.1:${SUB_PORT}/${SUB_PATH}/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
    }

    # VLESS XHTTP transport
    location ^~ /${XHTTP_PATH} {
        proxy_pass http://127.0.0.1:${XHTTP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_buffering off;
        proxy_request_buffering off;
        grpc_read_timeout 1h;
        proxy_read_timeout 1h;
        client_max_body_size 0;
    }

    # MTR Diagnostics API (loopback backend)
    location ^~ /${DIAG_PATH}/api/ {
        proxy_pass http://127.0.0.1:${MTR_PORT}/api/;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_read_timeout 370s;
    }
${agh_locations}

    # Static SaaS/DevOps cover site
    root /var/www/vit-sites/panel;
    index index.html;
    error_page 404 /404.html;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF

    ln -sf /etc/nginx/sites-available/vit-reality-cover.conf /etc/nginx/sites-enabled/vit-reality-cover.conf
    ln -sf /etc/nginx/sites-available/vit-panel.conf /etc/nginx/sites-enabled/vit-panel.conf

    # 4. Optional Selectel CDN origin virtual host
    if [[ "${ENABLE_SELECTEL_CDN:-n}" == "y" && -n "${CDN_ORIGIN_DOMAIN:-}" && -f "${CDN_TOKEN_FILE:-/etc/vit-xui/selectel.token}" && -s "${CDN_ADAPTER_ROUTES:-/opt/vit-xui/cdn-adapter/routes.inc}" ]]; then
        local cdn_token nginx_ver http2_listen="ssl proxy_protocol" http2_dir="    http2 on;"
        cdn_token="$(cat "${CDN_TOKEN_FILE:-/etc/vit-xui/selectel.token}")"
        [[ "$cdn_token" =~ ^[0-9a-f]{64}$ ]] || die "Invalid X-Origin-Auth token format."

        nginx_ver="$(nginx -v 2>&1 | sed -n 's/.*nginx\/\([0-9.]*\).*/\1/p')"
        if [[ -n "$nginx_ver" ]] && printf '%s\n%s\n' "$nginx_ver" "1.25.0" | sort -V | head -n1 | grep -qx "$nginx_ver"; then
            http2_listen="ssl http2 proxy_protocol"
            http2_dir=""
        fi

        if ! nginx -T 2>/dev/null | grep -qE '^[[:space:]]*map_hash_bucket_size[[:space:]]'; then
            printf 'map_hash_bucket_size 128;\n' > /etc/nginx/conf.d/00-vit-cdn-map.conf
        fi

        cat > /etc/nginx/sites-available/vit-cdn-origin.conf <<EOF
# Managed by 3X-ui-vit — Selectel CDN Origin (XHTTP + gzip stream adapter)
log_format vit_cdn_xhttp '\$time_iso8601 method=\$request_method protocol=\$server_protocol status=\$status bytes=\$body_bytes_sent upstream=\$upstream_status request_time=\$request_time upstream_time=\$upstream_response_time';

map \$http_x_origin_auth \$vit_cdn_allowed {
    default 0;
    "${cdn_token}" 1;
}

server {
    listen 127.0.0.1:${HTTPS_INTERNAL_PORT} ${http2_listen};
${http2_dir}
    server_name ${CDN_ORIGIN_DOMAIN};

    ssl_certificate     /etc/letsencrypt/live/${CDN_ORIGIN_DOMAIN}/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/${CDN_ORIGIN_DOMAIN}/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;

    client_max_body_size 2m;
    access_log /var/log/nginx/vit-cdn-access.log vit_cdn_xhttp;
    add_header Strict-Transport-Security "max-age=31536000" always;

    include ${CDN_ADAPTER_ROUTES:-/opt/vit-xui/cdn-adapter/routes.inc};

    location = /assets/player.js {
        root ${CDN_ASSET_ROOT:-/var/www/vit-sites/cdn-origin};
        types { text/javascript js; }
        gzip off;
    }

    location ^~ /assets/player.js/ {
        rewrite ^/assets/player[.]js/(.*)\$ /api/stream-v2/\$1 last;
    }

    location = /healthz {
        if (\$vit_cdn_allowed = 0) { return 404; }
        default_type text/plain;
        add_header Cache-Control "no-store, private" always;
        return 200 "ready \$request_id\n";
    }

    location / { return 404; }
}
EOF
        ln -sf /etc/nginx/sites-available/vit-cdn-origin.conf /etc/nginx/sites-enabled/vit-cdn-origin.conf
    else
        rm -f /etc/nginx/sites-enabled/vit-cdn-origin.conf
    fi

    nginx -t || die "Nginx configuration test failed."
    systemctl reload nginx || systemctl restart nginx
    log_ok "$(t 'Nginx SNI router and HTTPS virtual hosts configured.' 'Nginx SNI-маршрутизатор и HTTPS-хосты настроены.')"
}

update_nginx_config() {
    [[ -f "$VIT_STATE_FILE" ]] || die "$(t 'State file not found. Run install first.' 'Файл state.json не найден. Сначала выполните установку.')"
    local mode
    mode="$(state_get mode || true)"
    [[ "$mode" != "relay" ]] || die "$(t 'This VPS is in Relay mode; use `sudo ./install.sh relay` to update it.' 'Этот сервер в режиме Relay; используйте `sudo ./install.sh relay`.')"

    log_info "$(t 'Updating Nginx configuration from state.json (no reinstall)...' \
                  'Обновление конфигурации Nginx по state.json (без переустановки)...')"

    eval "$(python3 - "$VIT_STATE_FILE" <<'PY'
import json, shlex, sys
s = json.load(open(sys.argv[1]))
fields = {
    "PANEL_DOMAIN": s["panel_domain"],
    "REALITY_DOMAIN": s["reality_domain"],
    "PANEL_PORT": str(s["panel_port"]),
    "SUB_PORT": str(s["sub_port"]),
    "XHTTP_PORT": str(s["xhttp_port"]),
    "REALITY_PORT": str(s["reality_port"]),
    "REALITY_COVER_PORT": str(s["reality_cover_port"]),
    "HTTPS_INTERNAL_PORT": str(s["https_internal_port"]),
    "MTR_PORT": str(s["mtr_port"]),
    "PANEL_PATH": s["panel_path"],
    "SUB_PATH": s["sub_path"],
    "XHTTP_PATH": s["xhttp_path"],
    "DIAG_PATH": s["diag_path"],
    "ENABLE_ADGUARD": "y" if s.get("adguard") else "n",
    "AGH_WEB_PORT": str(s.get("agh_web_port", 0)),
    "AGH_PATH": str(s.get("agh_path", "")),
    "ENABLE_SELECTEL_CDN": "y" if s.get("cdn_selectel") else "n",
    "CDN_ORIGIN_DOMAIN": str(s.get("cdn_origin_domain", "")),
    "CDN_DOMAIN": str(s.get("cdn_domain", "")),
    "CDN_XHTTP_PORT": str(s.get("cdn_xhttp_port", 0)),
    "CDN_ADAPTER_PORT": str(s.get("cdn_adapter_port", 0)),
    "CDN_TOKEN_FILE": str(s.get("cdn_token_file", "/etc/vit-xui/selectel.token")),
}
for k, v in fields.items():
    print(f"{k}={shlex.quote(v)}")
PY
    )"

    deploy_cover_sites
    render_nginx_stack
    log_ok "$(t 'Nginx configuration updated and gracefully reloaded.' 'Конфигурация Nginx обновлена и плавно перечитана.')"
}
