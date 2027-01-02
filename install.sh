#!/usr/bin/env bash
# 3X-ui-vit — Automated 3x-ui / Xray / Nginx / Hysteria2 / AdGuard / Security Installer
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

set -Eeuo pipefail

VIT_VERSION="${VIT_VERSION:-v2.12.0}"
VIT_REF="${VIT_REF:-main}"
VIT_REPO="Vitalosy/3X-ui-vit"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

bootstrap_source_tree() {
    # If running from a cloned repository, use local files directly.
    if [[ -f "${SCRIPT_DIR}/lib/common.sh" && -d "${SCRIPT_DIR}/tools" && -d "${SCRIPT_DIR}/sites" ]]; then
        VIT_SRC_DIR="${SCRIPT_DIR}"
        return 0
    fi

    # Standalone mode: fetch project tarball into /opt/vit-xui/src
    local stage="/opt/vit-xui/src" tmp_tar="" url
    mkdir -p -m 0750 /opt/vit-xui
    tmp_tar="$(mktemp /tmp/vit-src.XXXXXX.tar.gz)"
    trap 'rm -f -- "${tmp_tar:-}"' RETURN

    if [[ "${VIT_REF}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        url="https://github.com/${VIT_REPO}/archive/refs/tags/${VIT_REF}.tar.gz"
    else
        url="https://github.com/${VIT_REPO}/archive/refs/heads/${VIT_REF}.tar.gz"
    fi

    printf '[INFO] Fetching 3X-ui-vit modules (%s)...\n' "${VIT_REF}"
    if ! curl --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 60 "$url" -o "$tmp_tar"; then
        printf '[WARN] Default fetch failed, retrying over IPv4...\n' >&2
        curl -4 --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 60 "$url" -o "$tmp_tar" \
            || { printf '[ERR ] Cannot download %s — check VPS DNS (/etc/resolv.conf) and internet access.\n' "$url" >&2; exit 1; }
    fi
    rm -rf "$stage"
    mkdir -p -m 0750 "$stage"
    tar -xzf "$tmp_tar" --strip-components=1 -C "$stage"
    VIT_SRC_DIR="$stage"
}

bootstrap_source_tree
# shellcheck source=lib/common.sh
source "${VIT_SRC_DIR}/lib/common.sh"
# shellcheck source=lib/nginx_tls.sh
source "${VIT_SRC_DIR}/lib/nginx_tls.sh"
# shellcheck source=lib/panel_xui.sh
source "${VIT_SRC_DIR}/lib/panel_xui.sh"
# shellcheck source=lib/adguard.sh
source "${VIT_SRC_DIR}/lib/adguard.sh"
# shellcheck source=lib/security.sh
source "${VIT_SRC_DIR}/lib/security.sh"
# shellcheck source=lib/backup.sh
source "${VIT_SRC_DIR}/lib/backup.sh"
# shellcheck source=lib/relay.sh
source "${VIT_SRC_DIR}/lib/relay.sh"
# shellcheck source=lib/cdn_selectel.sh
source "${VIT_SRC_DIR}/lib/cdn_selectel.sh"

banner() {
    printf '\n%s============================================================%s\n' "${C_CYAN}" "${C_RESET}"
    printf '%s  3X-ui-vit %s — Self-Hosted Proxy & Nginx Stack%s\n' "${C_BOLD}" "${VIT_VERSION}" "${C_RESET}"
    printf '%s  Copyright (c) 2026 Vitalosy · github.com/Vitalosy/3X-ui-vit%s\n' "${C_DIM}" "${C_RESET}"
    printf '%s============================================================%s\n\n' "${C_CYAN}" "${C_RESET}"
}

prompt_domain() {
    local prompt_text="$1" var_name="$2" value=""
    while true; do
        printf '%s: ' "$prompt_text"
        IFS= read -r value
        value="${value,,}"
        value="${value#https://}"
        value="${value#http://}"
        value="${value%%/*}"
        if validate_domain "$value"; then
            printf -v "$var_name" '%s' "$value"
            return 0
        fi
        log_warn "$(t 'Invalid domain name, please try again.' 'Некорректное доменное имя, попробуйте снова.')"
    done
}

prompt_yn() {
    local prompt_text="$1" default="${2:-y}" answer=""
    local hint="[Y/n]"
    [[ "$default" == "n" ]] && hint="[y/N]"
    printf '%s %s: ' "$prompt_text" "$hint"
    IFS= read -r answer || true
    answer="${answer,,}"
    if [[ -z "$answer" ]]; then
        [[ "$default" == "y" ]]
    else
        [[ "$answer" == "y" || "$answer" == "yes" || "$answer" == "д" || "$answer" == "да" ]]
    fi
}

run_full_install() {
    require_root
    check_supported_os

    if [[ -f "$VIT_STATE_FILE" ]]; then
        log_warn "$(t 'Existing 3X-ui-vit installation detected (/opt/vit-xui/state.json). Full install overwrites inbounds and credentials!' \
                      'Обнаружена существующая установка 3X-ui-vit (/opt/vit-xui/state.json). Полная установка перезапишет инбаунды и ключи!')"
        log_info "$(t 'Tip: use `sudo ./install.sh update-nginx` to refresh Nginx config safely.' \
                      'Совет: для безопасного обновления Nginx используйте `sudo ./install.sh update-nginx`.')"
        if ! prompt_yn "$(t 'Proceed with FULL reinstall?' 'Продолжить ПОЛНУЮ переустановку?')" "n"; then
            log_info "$(t 'Installation cancelled.' 'Установка отменена.')"
            return 0
        fi
    fi

    local public_ip
    public_ip="$(detect_public_ipv4)"
    [[ -n "$public_ip" ]] && log_info "$(t "Detected VPS IPv4: ${public_ip}" "Обнаружен IPv4 сервера: ${public_ip}")"

    prompt_domain "$(t 'Panel domain (A-record -> this VPS)' 'Домен панели (A-запись -> этот VPS)')" PANEL_DOMAIN
    prompt_domain "$(t 'REALITY / Hysteria2 domain (different domain -> this VPS)' 'Домен REALITY / Hysteria2 (другой домен -> этот VPS)')" REALITY_DOMAIN
    if [[ "$PANEL_DOMAIN" == "$REALITY_DOMAIN" ]]; then
        die "$(t 'Panel domain and REALITY domain must be different.' 'Домен панели и домен REALITY должны различаться.')"
    fi

    printf '%s: ' "$(t 'Email for Let'\''s Encrypt notices (optional, press Enter to skip)' 'Email для уведомлений Let'\''s Encrypt (необязательно, Enter чтобы пропустить)')"
    IFS= read -r ACME_EMAIL || true

    ENABLE_OS_UPGRADE="n"
    prompt_yn "$(t 'Upgrade OS packages before installation (apt upgrade)?' 'Обновить пакеты системы перед установкой (apt upgrade)?')" "y" && ENABLE_OS_UPGRADE="y"

    ENABLE_HYSTERIA2="n"
    prompt_yn "$(t 'Enable Hysteria2 (UDP 443, inside 3x-ui inbounds)?' 'Включить Hysteria2 (UDP 443, внутри инбаундов 3x-ui)?')" "y" && ENABLE_HYSTERIA2="y"

    ENABLE_AMNEZIAWG="n"
    AWG_PORT="51820"
    prompt_yn "$(t 'Enable AmneziaWG 3.1 (UDP 51820, inside 3x-ui inbounds)?' 'Включить AmneziaWG 3.1 (UDP 51820, внутри инбаундов 3x-ui)?')" "y" && ENABLE_AMNEZIAWG="y"

    REALITY_FLOW="xtls-rprx-vision"
    if prompt_yn "$(t 'Allow UDP 443 (QUIC) through REALITY (xtls-rprx-vision-udp443)?' 'Разрешить UDP 443 (QUIC) через REALITY (xtls-rprx-vision-udp443)?')" "n"; then
        REALITY_FLOW="xtls-rprx-vision-udp443"
    fi

    XHTTP_MODE="auto"
    if prompt_yn "$(t 'Use XHTTP packet-up mode (better for mobile DPI)?' 'Включить режим XHTTP packet-up (лучше против мобильного DPI)?')" "n"; then
        XHTTP_MODE="packet-up"
    fi

    ENABLE_SELECTEL_CDN="n"
    CDN_ORIGIN_DOMAIN=""
    CDN_DOMAIN=""
    if prompt_yn "$(t 'Enable Selectel CDN (separate XHTTP + adapter for white-list bypass)?' \
                      'Включить Selectel CDN (отдельный XHTTP + адаптер для обхода белых списков)?')" "n"; then
        ENABLE_SELECTEL_CDN="y"
        log_warn "$(t 'Tip: use neutral domain names (e.g. static.*, assets.*), NOT vpn.* or panel.*' \
                      'Совет: используйте нейтральные имена доменов (static.*, assets.*), НЕ vpn.* и НЕ panel.*')"
        prompt_domain "$(t 'CDN origin domain (A-record -> this VPS, DNS only)' \
                           'Домен источника CDN (A-запись -> этот VPS, DNS only)')" CDN_ORIGIN_DOMAIN
        if [[ "$CDN_ORIGIN_DOMAIN" == "$PANEL_DOMAIN" || "$CDN_ORIGIN_DOMAIN" == "$REALITY_DOMAIN" ]]; then
            die "$(t 'CDN origin domain must differ from Panel and REALITY domains.' \
                     'Домен источника CDN должен отличаться от доменов панели и REALITY.')"
        fi
        prompt_domain "$(t 'CDN public domain (CNAME -> Selectel tech domain, DNS only)' \
                           'Публичный домен CDN (CNAME -> технический домен Selectel, DNS only)')" CDN_DOMAIN
        if [[ "$CDN_DOMAIN" == "$CDN_ORIGIN_DOMAIN" || "$CDN_DOMAIN" == "$PANEL_DOMAIN" || "$CDN_DOMAIN" == "$REALITY_DOMAIN" ]]; then
            die "$(t 'CDN public domain must be unique.' 'Публичный домен CDN должен быть уникальным.')"
        fi
    fi

    ENABLE_HY2_OBFS="n"
    ENABLE_HY2_PORT_HOPPING="n"
    if [[ "$ENABLE_HYSTERIA2" == "y" ]]; then
        prompt_yn "$(t 'Enable Hysteria2 Salamander obfuscation (uses standalone service)?' 'Включить обфускацию Salamander для Hysteria2 (отдельный сервис)?')" "n" && ENABLE_HY2_OBFS="y"
        prompt_yn "$(t 'Enable Hysteria2 UDP Port Hopping (20000-50000 -> 443)?' 'Включить UDP Port Hopping для Hysteria2 (20000-50000 -> 443)?')" "n" && ENABLE_HY2_PORT_HOPPING="y"
    fi

    ENABLE_ADGUARD="n"
    prompt_yn "$(t 'Install AdGuard Home (DoH + DoT)?' 'Установить AdGuard Home (DoH + DoT)?')" "n" && ENABLE_ADGUARD="y"

    BLOCK_ADS="n"
    prompt_yn "$(t 'Enable ad blocking in Xray routing (geosite:category-ads-all)?' 'Включить блокировку рекламы в маршрутизации Xray (geosite:category-ads-all)?')" "y" && BLOCK_ADS="y"

    BLOCK_RU_OUTBOUND="n"
    prompt_yn "$(t 'Block accidental outbound traffic to RU/gov-ru from foreign VPS (geosite:category-gov-ru, geoip:ru)?' 'Блокировать случайный выход с зарубежного VPS в РФ/госсайты (geosite:category-gov-ru, geoip:ru)?')" "n" && BLOCK_RU_OUTBOUND="y"

    ENABLE_WARP="n"
    prompt_yn "$(t 'Enable Cloudflare WARP outbound for YouTube (geosite:youtube -> warp)?' 'Включить Cloudflare WARP для YouTube (geosite:youtube -> warp)?')" "n" && ENABLE_WARP="y"

    ENABLE_XHTTP_VLESSENC="n"
    prompt_yn "$(t 'Enable post-quantum VLESS Encryption (ML-KEM-768) on main XHTTP?' 'Включить постквантовое шифрование VLESS (ML-KEM-768) на основном XHTTP?')" "n" && ENABLE_XHTTP_VLESSENC="y"

    HAPP_ALWAYS_HWID="n"
    prompt_yn "$(t 'Enable HWID device binding in Happ subscriptions (subHappAlwaysHwid)?' 'Включить привязку устройств по HWID в подписках Happ (subHappAlwaysHwid)?')" "n" && HAPP_ALWAYS_HWID="y"

    ENABLE_SWAP="n"
    prompt_yn "$(t 'Create 2 GB swap file if missing (good for small VPS)?' 'Создать swap-файл 2 ГБ, если его нет (для небольших VPS)?')" "n" && ENABLE_SWAP="y"

    ENABLE_SECURITY="n"
    prompt_yn "$(t 'Enable VPS Security (UFW + Fail2ban + BBR + weekly Monday 04:00 reboot)?' 'Включить VPS Security (UFW + Fail2ban + BBR + ребут по понедельникам в 04:00)?')" "y" && ENABLE_SECURITY="y"

    if [[ "$ENABLE_OS_UPGRADE" == "y" ]]; then
        apt_upgrade_system
    else
        apt-get -o DPkg::Lock::Timeout=300 update -qq
    fi
    log_info "$(t 'Installing base system packages...' 'Установка базовых системных пакетов...')"
    apt_install curl jq sqlite3 openssl ca-certificates gnupg nginx-full certbot ufw mtr-tiny python3 tar gzip

    # Allocate random loopback ports & secrets
    PANEL_PORT="$(pick_free_port 20000 29000)"
    SUB_PORT="$(pick_free_port 29001 34000)"
    XHTTP_PORT="$(pick_free_port 34001 39000)"
    REALITY_PORT="$(pick_free_port 39001 43000)"
    REALITY_COVER_PORT="$(pick_free_port 43001 46000)"
    HTTPS_INTERNAL_PORT="$(pick_free_port 46002 48000)"
    MTR_PORT="$(pick_free_port 48001 49500)"
    AGH_WEB_PORT="$(pick_free_port 49501 51000)"
    CDN_XHTTP_PORT="0"
    CDN_ADAPTER_PORT="0"
    if [[ "$ENABLE_SELECTEL_CDN" == "y" ]]; then
        CDN_XHTTP_PORT="$(pick_free_port 51001 52000)"
        CDN_ADAPTER_PORT="$(pick_free_port 52001 53000)"
    fi

    PANEL_USER="vit_$(rand_hex 3)"
    PANEL_PASS="$(rand_alnum 20)"
    PANEL_PATH="$(rand_hex 10)"
    SUB_PATH="$(rand_hex 10)"
    XHTTP_PATH="$(rand_hex 10)"
    DIAG_PATH="$(rand_hex 10)"
    HY2_PASSWORD="$(rand_alnum 24)"
    HY2_OBFS_PASSWORD=""
    [[ "$ENABLE_HY2_OBFS" == "y" ]] && HY2_OBFS_PASSWORD="$(rand_alnum 20)"
    AGH_USER="agh_$(rand_hex 3)"
    AGH_PASS="$(rand_alnum 18)"
    AGH_PATH="$(rand_hex 10)"
    HY2_URI=""
    AWG_PUBLIC_KEY=""
    VLESS_CDN_URI=""

    export PANEL_DOMAIN REALITY_DOMAIN PANEL_PORT PANEL_PATH PANEL_USER PANEL_PASS
    export SUB_PORT SUB_PATH REALITY_PORT REALITY_COVER_PORT XHTTP_PORT XHTTP_PATH
    export REALITY_FLOW XHTTP_MODE HY2_PASSWORD HY2_OBFS_PASSWORD
    export ENABLE_HYSTERIA2 ENABLE_AMNEZIAWG AWG_PORT
    export ENABLE_SELECTEL_CDN CDN_ORIGIN_DOMAIN CDN_DOMAIN CDN_XHTTP_PORT CDN_ADAPTER_PORT
    export XHTTP_XMUX="y" ENABLE_XHTTP_VLESSENC BLOCK_BITTORRENT="y" BLOCK_PRIVATE="y" BLOCK_ADS BLOCK_RU_OUTBOUND ENABLE_WARP
    export SUB_TITLE="VPN" ENABLE_HAPP_ROUTING="y" HAPP_ALWAYS_HWID ENABLE_INCY_ROUTING="y"

    deploy_cover_sites
    configure_nginx_base
    issue_tls_certificate "$PANEL_DOMAIN" "${ACME_EMAIL:-}"
    issue_tls_certificate "$REALITY_DOMAIN" "${ACME_EMAIL:-}"
    if [[ "$ENABLE_SELECTEL_CDN" == "y" ]]; then
        issue_tls_certificate "$CDN_ORIGIN_DOMAIN" "${ACME_EMAIL:-}"
    fi
    install_certbot_deploy_hook

    install_3x_ui_binaries
    provision_3x_ui
    install_hysteria2
    install_mtr_backend
    install_adguard_home
    if [[ "$ENABLE_SELECTEL_CDN" == "y" ]]; then
        install_selectel_cdn_adapter
    fi
    render_nginx_stack
    if [[ "$ENABLE_SELECTEL_CDN" == "y" ]]; then
        verify_selectel_cdn_local "$CDN_ORIGIN_DOMAIN"
    fi

    if [[ "$ENABLE_SWAP" == "y" ]]; then
        ensure_swap_file
    fi

    if [[ "$ENABLE_SECURITY" == "y" ]]; then
        apply_vps_security
    else
        enable_tcp_bbr
    fi

    if [[ "$ENABLE_HYSTERIA2" == "y" && "$ENABLE_HY2_PORT_HOPPING" == "y" ]]; then
        setup_hysteria2_port_hopping
    fi

    # Persist structured state
    python3 - <<PY | state_write
import json, os
print(json.dumps({
    "version": "${VIT_VERSION}",
    "panel_domain": "${PANEL_DOMAIN}",
    "reality_domain": "${REALITY_DOMAIN}",
    "panel_port": ${PANEL_PORT},
    "sub_port": ${SUB_PORT},
    "xhttp_port": ${XHTTP_PORT},
    "reality_port": ${REALITY_PORT},
    "reality_cover_port": ${REALITY_COVER_PORT},
    "https_internal_port": ${HTTPS_INTERNAL_PORT},
    "mtr_port": ${MTR_PORT},
    "panel_path": "${PANEL_PATH}",
    "sub_path": "${SUB_PATH}",
    "xhttp_path": "${XHTTP_PATH}",
    "diag_path": "${DIAG_PATH}",
    "reality_flow": "${REALITY_FLOW}",
    "xhttp_mode": "${XHTTP_MODE}",
    "xhttp_vlessenc": "${ENABLE_XHTTP_VLESSENC}" == "y",
    "happ_always_hwid": "${HAPP_ALWAYS_HWID}" == "y",
    "hysteria2": "${ENABLE_HYSTERIA2}" == "y",
    "hysteria2_obfs": "${ENABLE_HY2_OBFS}" == "y",
    "hysteria2_port_hopping": "${ENABLE_HY2_PORT_HOPPING}" == "y",
    "amneziawg": "${ENABLE_AMNEZIAWG}" == "y",
    "awg_port": ${AWG_PORT},
    "block_ads": "${BLOCK_ADS}" == "y",
    "block_ru_outbound": "${BLOCK_RU_OUTBOUND}" == "y",
    "warp": "${ENABLE_WARP}" == "y",
    "swap": "${ENABLE_SWAP}" == "y",
    "adguard": "${ENABLE_ADGUARD}" == "y",
    "agh_web_port": ${AGH_WEB_PORT},
    "agh_path": "${AGH_PATH}",
    "cdn_selectel": "${ENABLE_SELECTEL_CDN}" == "y",
    "cdn_origin_domain": "${CDN_ORIGIN_DOMAIN}",
    "cdn_domain": "${CDN_DOMAIN}",
    "cdn_xhttp_port": ${CDN_XHTTP_PORT},
    "cdn_adapter_port": ${CDN_ADAPTER_PORT},
    "cdn_token_file": "${CDN_TOKEN_FILE}",
}, indent=2))
PY

    # Save credentials (0600 root only)
    umask 077
    cat > "$VIT_CREDS_FILE" <<EOF
============================================================
3X-ui-vit ${VIT_VERSION} — Deployment Credentials
============================================================
Panel URL:      https://${PANEL_DOMAIN}/${PANEL_PATH}/
Panel Login:    ${PANEL_USER}
Panel Password: ${PANEL_PASS}
Subscription:   https://${PANEL_DOMAIN}/${SUB_PATH}/${CLIENT_SUB_ID}
Diagnostics:    https://${PANEL_DOMAIN}/${DIAG_PATH}/api/ip

--- Client Share URIs ---
VLESS REALITY:
${VLESS_REALITY_URI}

VLESS XHTTP:
${VLESS_XHTTP_URI}
EOF

    if [[ "$ENABLE_HYSTERIA2" == "y" ]]; then
        cat >> "$VIT_CREDS_FILE" <<EOF

Hysteria2 (UDP 443):
${HY2_URI}
EOF
    fi

    if [[ "$ENABLE_AMNEZIAWG" == "y" ]]; then
        cat >> "$VIT_CREDS_FILE" <<EOF

AmneziaWG 3.1 (UDP ${AWG_PORT}):
Endpoint:       ${REALITY_DOMAIN}:${AWG_PORT}
Public Key:     ${AWG_PUBLIC_KEY}
Client Config:  Download .conf from 3x-ui panel (Inbounds -> AmneziaWG 3.1)
EOF
    fi

    if [[ "$ENABLE_ADGUARD" == "y" ]]; then
        cat >> "$VIT_CREDS_FILE" <<EOF

--- AdGuard Home ---
Web UI:         https://${PANEL_DOMAIN}/${AGH_PATH}/
Login:          ${AGH_USER}
Password:       ${AGH_PASS}
DoH Endpoint:   https://${PANEL_DOMAIN}/dns-query
DoT Endpoint:   tls://${PANEL_DOMAIN}:853
EOF
    fi

    if [[ "$ENABLE_SELECTEL_CDN" == "y" ]]; then
        print_selectel_cdn_checklist "$CDN_ORIGIN_DOMAIN" "$CDN_DOMAIN" >> "$VIT_CREDS_FILE"
    fi

    chmod 0600 "$VIT_CREDS_FILE"
    chown root:root "$VIT_CREDS_FILE"

    printf '\n'
    cat "$VIT_CREDS_FILE"
    printf '\n'
    log_ok "$(t "Credentials saved to ${VIT_CREDS_FILE} (chmod 600)." "Учётные данные сохранены в ${VIT_CREDS_FILE} (chmod 600).")"
}

show_status() {
    local svc
    printf '\n'
    for svc in nginx x-ui vit-hysteria2 vit-mtr vit-adguard vit-cdn-adapter fail2ban vit-weekly-reboot.timer; do
        if systemctl list-unit-files "$svc" --no-legend 2>/dev/null | grep -q "$svc"; then
            printf '  %-28s : %s\n' "$svc" "$(systemctl is-active "$svc" 2>/dev/null || true)"
        fi
    done
    printf '\n'
}

run_in_place_update() {
    require_root
    [[ -f "$VIT_STATE_FILE" ]] || die "$(t 'State file not found (/opt/vit-xui/state.json). Run full install first.' \
                                           'Файл state.json не найден. Сначала выполните полную установку.')"
    local mode
    mode="$(state_get mode || true)"
    [[ "$mode" != "relay" ]] || die "$(t 'This VPS is in Relay mode; use `sudo ./install.sh relay` to update it.' \
                                         'Этот сервер в режиме Relay; используйте `sudo ./install.sh relay`.')"

    log_info "$(t 'In-place update: automatic backup -> 3x-ui/Xray binaries -> GeoIP/GeoSite -> Nginx config -> healthcheck.' \
                  'Обновление на месте: автобэкап -> 3x-ui/Xray -> GeoIP/GeoSite -> Nginx -> проверка сервисов.')"
    log_info "$(t 'Your clients, keys, subscriptions, routing, and WARP settings in x-ui.db will NOT be modified.' \
                  'Клиенты, ключи, подписки, маршрутизация и WARP в x-ui.db НЕ изменяются.')"
    if ! prompt_yn "$(t 'Proceed with in-place update?' 'Продолжить обновление?')" "y"; then
        log_info "$(t 'Update cancelled.' 'Обновление отменено.')"
        return 0
    fi

    # 1. Mandatory safety backup before touching anything
    create_backup
    local latest_backup=""
    latest_backup="$(ls -1t "${BACKUP_DIR}"/vit-xui-backup-*.tar.gz 2>/dev/null | head -n 1 || true)"

    # 2. Update 3x-ui + Xray-core binaries (SHA-256 verified, DB untouched)
    install_3x_ui_binaries

    # 3. Refresh GeoIP / GeoSite databases (best-effort)
    update_geo_databases || log_warn "$(t 'Geo database update failed; continuing.' 'Не удалось обновить Geo-базы; продолжаем.')"

    # 4. Restart x-ui with new binaries & geo DBs
    systemctl restart x-ui
    sleep 2

    # 5. Update Nginx configs and panel favicon (graceful reload)
    update_nginx_config

    # 6. Update recorded version in state.json
    python3 - "$VIT_STATE_FILE" "$VIT_VERSION" <<'PY'
import json, sys
path, ver = sys.argv[1], sys.argv[2]
data = json.load(open(path))
data["version"] = ver
with open(path, "w") as f:
    json.dump(data, f, indent=2)
PY

    # 7. Verify critical services
    if ! systemctl is-active --quiet x-ui || ! systemctl is-active --quiet nginx; then
        log_err "$(t 'Healthcheck failed after update!' 'Проверка сервисов после обновления не пройдена!')"
        if [[ -n "$latest_backup" ]]; then
            log_warn "$(t "Restore with: sudo ./install.sh restore ${latest_backup}" \
                          "Откатиться можно командой: sudo ./install.sh restore ${latest_backup}")"
        fi
        exit 1
    fi

    show_status
    log_ok "$(t "SUCCESS: updated to ${VIT_VERSION}. Backup saved: ${latest_backup}" \
                "ГОТОВО: обновлено до ${VIT_VERSION}. Бэкап сохранён: ${latest_backup}")"
}

interactive_menu() {
    require_root
    printf 'Language / Язык: [1] Русский  [2] English : '
    local lang_pick=""
    IFS= read -r lang_pick || true
    [[ "$lang_pick" == "2" ]] && VIT_UI_LANG="en" || VIT_UI_LANG="ru"

    while true; do
        banner
        printf '  1. %s\n' "$(t 'Full installation (3x-ui + Nginx + REALITY + XHTTP + Hysteria2 + Cover Sites)' 'Полная установка (3x-ui + Nginx + REALITY + XHTTP + Hysteria2 + Заглушки)')"
        printf '  2. %s\n' "$(t 'Relay mode (L4 TCP/UDP traffic forwarding, no panel / no SSL certs)' 'Режим Relay (проброс трафика TCP/UDP без панели и сертификатов)')"
        printf '  3. %s\n' "$(t 'Apply VPS Security (UFW + Fail2ban + Weekly Monday 04:00 Reboot)' 'Настроить VPS Security (UFW + Fail2ban + ребут по понедельникам в 04:00)')"
        printf '  4. %s\n' "$(t 'Create backup archive' 'Создать резервную копию (Backup)')"
        printf '  5. %s\n' "$(t 'Restore from backup archive' 'Восстановить из резервной копии (Restore)')"
        printf '  6. %s\n' "$(t 'Show saved credentials & relay info' 'Показать сохранённые доступы и настройки Relay')"
        printf '  7. %s\n' "$(t 'Check services status' 'Проверить статус сервисов')"
        printf '  8. %s\n' "$(t 'Update GeoIP / GeoSite databases' 'Обновить базы GeoIP / GeoSite')"
        printf '  9. %s\n' "$(t 'Switch Hysteria 2 to native 3x-ui inbound (no Salamander)' 'Перенести Hysteria 2 в инбаунд 3x-ui (без Salamander)')"
        printf ' 10. %s\n' "$(t 'Update Nginx config without reinstall (graceful reload)' 'Обновить конфиг Nginx без переустановки (reload)')"
        printf ' 11. %s\n' "$(t 'Update stack in-place (auto-backup + 3x-ui/Xray + Geo + Nginx)' 'Обновить всё на месте (бэкап + 3x-ui/Xray + Geo + Nginx)')"
        printf ' 12. %s\n' "$(t 'Enable Selectel CDN (add CDN XHTTP inbound + adapter)' 'Включить Selectel CDN (добавить CDN XHTTP + адаптер)')"
        printf ' 13. %s\n' "$(t 'Disable Selectel CDN (stop adapter & remove inbound)' 'Отключить Selectel CDN (остановить адаптер и удалить инбаунд)')"
        printf ' 14. %s\n' "$(t 'Check YouTube 1 MiB stream playback from this VPS' 'Проверить загрузку 1 МиБ видеопотока YouTube с VPS')"
        printf '  0. %s\n\n' "$(t 'Exit' 'Выход')"
        printf '%s: ' "$(t 'Select option' 'Выберите пункт')"
        local choice=""
        IFS= read -r choice || break
        case "$choice" in
            1) run_full_install ;;
            2) run_relay_install ;;
            3) apply_vps_security ;;
            4) create_backup ;;
            5)
                printf '%s: ' "$(t 'Path to backup .tar.gz' 'Путь к файлу бэкапа .tar.gz')"
                local bpath=""
                IFS= read -r bpath || true
                restore_backup "$bpath"
                ;;
            6)
                if [[ -f "$VIT_CREDS_FILE" ]]; then cat "$VIT_CREDS_FILE"; fi
                if [[ -f /root/vit-relay-info.txt ]]; then cat /root/vit-relay-info.txt; fi
                if [[ ! -f "$VIT_CREDS_FILE" && ! -f /root/vit-relay-info.txt ]]; then
                    log_warn "$(t 'No saved credentials or relay info found yet.' 'Файлы доступов пока не созданы.')"
                fi
                ;;
            7) show_status ;;
            8) update_geo_databases ;;
            9) switch_hy2_native ;;
            10) update_nginx_config ;;
            11) run_in_place_update ;;
            12) enable_selectel_cdn ;;
            13) disable_selectel_cdn ;;
            14) check_youtube_stream || true ;;
            0) exit 0 ;;
            *) log_warn "$(t 'Invalid option.' 'Неверный пункт.')" ;;
        esac
    done
}

main() {
    case "${1:-}" in
        install)  run_full_install ;;
        relay)    run_relay_install ;;
        security) require_root; apply_vps_security ;;
        backup)     require_root; create_backup "${2:-}" ;;
        restore)    require_root; restore_backup "${2:-}" ;;
        update-geo)   require_root; update_geo_databases ;;
        update-nginx) require_root; update_nginx_config ;;
        update)       run_in_place_update ;;
        hy2-native)   require_root; switch_hy2_native ;;
        enable-cdn)   enable_selectel_cdn ;;
        disable-cdn)  disable_selectel_cdn ;;
        check-yt)     check_youtube_stream ;;
        status)       show_status ;;
        --help|-h)
            printf 'Usage: %s [install|update|relay|security|update-geo|update-nginx|hy2-native|enable-cdn|disable-cdn|check-yt|backup [dir]|restore <file>|status]\n' "$0"
            ;;
        "") interactive_menu ;;
        *)  die "Unknown command: $1 (use --help)" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
