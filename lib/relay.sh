#!/usr/bin/env bash
# 3X-ui-vit — Lightweight L4 TCP/UDP Relay mode (no panel, no TLS certs required)
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

validate_relay_target() {
    local target="$1"
    # Accept valid IPv4, IPv6 (with or without brackets), or domain name
    local stripped="${target#[}"
    stripped="${stripped%]}"
    if [[ "$stripped" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        python3 -c 'import ipaddress, sys; ipaddress.IPv4Address(sys.argv[1])' "$stripped" 2>/dev/null
        return $?
    fi
    if [[ "$stripped" == *:* ]]; then
        python3 -c 'import ipaddress, sys; ipaddress.IPv6Address(sys.argv[1])' "$stripped" 2>/dev/null
        return $?
    fi
    validate_domain "$target"
}

validate_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]{1,5}$ ]] && (( p >= 1 && p <= 65535 ))
}

setup_ufw_relay() {
    local listen_port="$1" forward_udp="$2"
    log_info "$(t 'Configuring UFW for Relay mode with SSH lockout protection...' 'Настройка UFW для режима Relay с защитой от блокировки SSH...')"
    local status
    status="$(LC_ALL=C ufw status 2>/dev/null || true)"

    ufw allow "${listen_port}/tcp" comment "3X-ui-vit Relay TCP" >/dev/null
    if [[ "$forward_udp" == "y" ]]; then
        ufw allow "${listen_port}/udp" comment "3X-ui-vit Relay UDP" >/dev/null
    fi

    if [[ "$status" == Status:\ active* ]]; then
        log_ok "$(t 'UFW already active; relay port rules added.' 'UFW уже активен; правила для портов Relay добавлены.')"
        return 0
    fi

    local detected_ports=""
    if ! detected_ports="$(detect_ssh_ports)"; then
        log_warn "$(t 'Could not reliably detect active SSH port(s). Relay rules added, but UFW was NOT auto-enabled.' \
                      'Не удалось надёжно определить порт(ы) SSH. Правила добавлены, но UFW НЕ включён автоматически.')"
        return 0
    fi

    local p
    while IFS= read -r p; do
        [[ -n "$p" ]] || continue
        ufw allow "${p}/tcp" comment "SSH (3X-ui-vit)" >/dev/null
    done <<< "$detected_ports"

    ufw default deny incoming >/dev/null
    ufw default allow outgoing >/dev/null
    ufw --force enable >/dev/null
    log_ok "$(t "UFW enabled for Relay (port ${listen_port} + SSH)." "UFW включён для Relay (порт ${listen_port} + SSH).")"
}

show_relay_guide() {
    printf '\n%s------------------------------------------------------------%s\n' "${C_CYAN}" "${C_RESET}"
    printf '%s  %s%s\n' "${C_BOLD}" "$(t 'Relay Mode — Quick Guide & Commands' 'Режим Relay — инструкция и команды')" "${C_RESET}"
    printf '%s------------------------------------------------------------%s\n' "${C_CYAN}" "${C_RESET}"
    if [[ "${VIT_UI_LANG}" == "en" ]]; then
        cat <<'EOF'
What this does:
  Transparent L4 TCP/UDP forwarding via Nginx Stream to your foreign
  3x-ui VPS (no panel, no Let's Encrypt certificates needed).

If GitHub is blocked / times out on your Russian relay VPS:
  1) On your PC (PowerShell / Terminal), copy the repository:
       git clone https://github.com/Vitalosy/3X-ui-vit.git
       scp -r 3X-ui-vit root@<RELAY_IP>:/root/
     (Or download the ZIP in a browser and upload via WinSCP / FileZilla.)
  2) On the relay VPS, run locally (no GitHub access needed):
       cd /root/3X-ui-vit && chmod +x install.sh && sudo ./install.sh relay

After setup, in your foreign 3x-ui panel:
  Inbounds -> edit inbound -> External Proxy -> +
  Dest = <RELAY_IP>, Port = <listen port>, Force TLS = same (REALITY) / tls (XHTTP)
EOF
    else
        cat <<'EOF'
Что делает режим Relay:
  Прозрачный L4-проброс трафика (TCP + опционально UDP) через Nginx Stream
  на зарубежный VPS с 3x-ui — без панели и без SSL-сертификатов.

Если на российском VPS не открывается GitHub (Connection timed out):
  1) На своём ПК (или зарубежном VPS) скачайте репозиторий и отправьте по scp:
       git clone https://github.com/Vitalosy/3X-ui-vit.git
       scp -r 3X-ui-vit root@<IP_РФ_VPS>:/root/
     (Либо скачайте ZIP в браузере и залейте через WinSCP / FileZilla.)
  2) На российском VPS запустите локально (GitHub не потребуется):
       cd /root/3X-ui-vit && chmod +x install.sh && sudo ./install.sh relay

После установки, в панели 3x-ui на зарубежном сервере:
  Входящие -> нужный инбаунд -> External Proxy -> +
  Dest = <IP_РФ_VPS>, Port = <порт>, Force TLS = same (REALITY) / tls (XHTTP)
EOF
    fi
    printf '%s------------------------------------------------------------%s\n\n' "${C_CYAN}" "${C_RESET}"
}

run_relay_install() {
    require_root
    check_supported_os

    show_relay_guide
    if ! prompt_yn "$(t 'Continue installing Relay on this VPS?' 'Продолжить установку Relay на этом сервере?')" "y"; then
        log_info "$(t 'Relay installation cancelled.' 'Установка Relay отменена.')"
        return 0
    fi

    local relay_ip
    relay_ip="$(detect_public_ipv4)"
    [[ -n "$relay_ip" ]] && log_info "$(t "Detected Relay VPS IPv4: ${relay_ip}" "Обнаружен IPv4 релей-сервера: ${relay_ip}")"

    local target="" target_port="443" listen_port="443" forward_udp="y" do_upgrade="n" do_security="n"
    while true; do
        printf '%s: ' "$(t 'Target foreign VPS IPv4, IPv6, or domain' 'IPv4, IPv6 или домен зарубежного сервера')"
        IFS= read -r target
        target="${target,,}"
        target="${target#https://}"
        target="${target#http://}"
        target="${target%%/*}"
        target="${target#[}"
        target="${target%]}"
        if validate_relay_target "$target"; then
            break
        fi
        log_warn "$(t 'Invalid IPv4, IPv6 address, or domain name.' 'Некорректный IPv4, IPv6-адрес или домен.')"
    done

    printf '%s [443]: ' "$(t 'Target server port' 'Порт на зарубежном сервере')"
    local ans=""
    IFS= read -r ans || true
    if [[ -n "$ans" ]]; then
        validate_port "$ans" || die "Invalid target port: $ans"
        target_port="$ans"
    fi

    printf '%s [443]: ' "$(t 'Local relay listen port' 'Локальный порт проброса на этом VPS')"
    ans=""
    IFS= read -r ans || true
    if [[ -n "$ans" ]]; then
        validate_port "$ans" || die "Invalid listen port: $ans"
        listen_port="$ans"
    fi

    forward_udp="n"
    prompt_yn "$(t "Forward UDP ${listen_port} -> ${target}:${target_port} (for Hysteria2)?" "Пробрасывать также UDP ${listen_port} -> ${target}:${target_port} (для Hysteria2)?")" "y" && forward_udp="y"

    prompt_yn "$(t 'Upgrade OS packages before setup (apt upgrade)?' 'Обновить пакеты системы перед настройкой (apt upgrade)?')" "y" && do_upgrade="y"
    prompt_yn "$(t 'Enable VPS Security (UFW + Fail2ban + weekly Monday 04:00 reboot)?' 'Включить VPS Security (UFW + Fail2ban + ребут по понедельникам в 04:00)?')" "y" && do_security="y"

    if [[ "$do_upgrade" == "y" ]]; then
        apt_upgrade_system
    else
        apt-get -o DPkg::Lock::Timeout=300 update -qq
    fi

    log_info "$(t 'Installing Nginx Stream and dependencies...' 'Установка Nginx Stream и зависимостей...')"
    apt_install curl nginx-full ufw python3

    mkdir -p /etc/nginx/stream.d /etc/nginx/sites-enabled
    if ! grep -q 'include /etc/nginx/stream.d/\*\.conf;' /etc/nginx/nginx.conf; then
        cp -a /etc/nginx/nginx.conf /etc/nginx/nginx.conf.vit-bak
        cat >> /etc/nginx/nginx.conf <<'EOF'

# Managed by 3X-ui-vit
stream {
    include /etc/nginx/stream.d/*.conf;
}
EOF
    fi

    # Clean previous HTTP/stream configs so relay owns the listen port cleanly
    rm -f /etc/nginx/sites-enabled/default /etc/nginx/sites-enabled/vit-*.conf /etc/nginx/stream.d/vit-*.conf

    local v6_tcp="" v6_udp=""
    if has_public_ipv6; then
        v6_tcp="    listen [::]:${listen_port} reuseport;"
        v6_udp="    listen [::]:${listen_port} udp reuseport;"
    fi

    local is_domain="n" upstream_expr="${target}:${target_port}"
    if [[ "$target" == *:* ]]; then
        upstream_expr="[${target}]:${target_port}"
    elif [[ ! "$target" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
        is_domain="y"
        upstream_expr="\$vit_relay_upstream"
    fi

    {
        printf '# Managed by 3X-ui-vit — Transparent L4 Relay (no TLS termination)\n'
        if [[ "$is_domain" == "y" ]]; then
            printf 'map $remote_addr $vit_relay_upstream {\n    default %s:%s;\n}\n\n' "$target" "$target_port"
        fi
        printf 'server {\n'
        printf '    listen %s reuseport;\n' "$listen_port"
        [[ -n "$v6_tcp" ]] && printf '%s\n' "$v6_tcp"
        if [[ "$is_domain" == "y" ]]; then
            printf '    resolver 1.1.1.1 8.8.8.8 valid=60s ipv6=off;\n'
        fi
        printf '    proxy_connect_timeout 10s;\n'
        printf '    proxy_timeout 10m;\n'
        printf '    proxy_pass %s;\n' "$upstream_expr"
        printf '}\n'

        if [[ "$forward_udp" == "y" ]]; then
            printf '\nserver {\n'
            printf '    listen %s udp reuseport;\n' "$listen_port"
            [[ -n "$v6_udp" ]] && printf '%s\n' "$v6_udp"
            if [[ "$is_domain" == "y" ]]; then
                printf '    resolver 1.1.1.1 8.8.8.8 valid=60s ipv6=off;\n'
            fi
            printf '    proxy_timeout 5m;\n'
            printf '    proxy_pass %s;\n' "$upstream_expr"
            printf '}\n'
        fi
    } > /etc/nginx/stream.d/vit-relay.conf

    nginx -t || die "Nginx stream relay config failed validation."
    systemctl enable nginx
    systemctl restart nginx
    systemctl is-active --quiet nginx || die "Nginx failed to start in relay mode."

    if [[ "$do_security" == "y" ]]; then
        setup_ufw_relay "$listen_port" "$forward_udp"
        setup_fail2ban
        setup_auto_updates_weekly_reboot
    fi

    python3 - <<PY | state_write
import json
print(json.dumps({
    "version": "${VIT_VERSION}",
    "mode": "relay",
    "relay_ip": "${relay_ip}",
    "listen_port": ${listen_port},
    "target": "${target}",
    "target_port": ${target_port},
    "forward_udp": "${forward_udp}" == "y",
}, indent=2))
PY

    local info_file="/root/vit-relay-info.txt"
    umask 077
    cat > "$info_file" <<EOF
============================================================
3X-ui-vit ${VIT_VERSION} — L4 Relay Active
============================================================
Relay IP:       ${relay_ip:-<this-vps-ip>}
Listen Port:    ${listen_port}/tcp$( [[ "$forward_udp" == "y" ]] && printf ' + %s/udp' "$listen_port" )
Forward Target: ${target}:${target_port}

How to use with your foreign 3x-ui subscriptions:
  1. Open 3x-ui on your foreign VPS -> Inbounds -> Edit VLESS REALITY / XHTTP.
  2. Open "External Proxy" -> Add:
       Dest: ${relay_ip:-<relay-domain-or-ip>}   Port: ${listen_port}   Force TLS: same (REALITY) / tls (XHTTP)
  3. Refresh your subscription in your VPN client — the relay profile appears automatically!
============================================================
EOF
    chmod 0600 "$info_file"
    chown root:root "$info_file"

    printf '\n'
    cat "$info_file"
    printf '\n'
    log_ok "$(t "Relay configured and saved to ${info_file}." "Проброс трафика настроен и сохранён в ${info_file}.")"
}
