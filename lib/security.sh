#!/usr/bin/env bash
# 3X-ui-vit — VPS Security: safe UFW, Fail2ban, unattended-upgrades & weekly Monday reboot
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

detect_ssh_ports() {
    local sock_state="" sock_listen="" sshd_eff=""
    sock_state="$(systemctl is-active ssh.socket 2>/dev/null || true)"
    if [[ "$sock_state" == "active" ]]; then
        sock_listen="$(systemctl show ssh.socket -p Listen --value 2>/dev/null || true)"
    else
        sshd_eff="$(/usr/sbin/sshd -T 2>/dev/null || true)"
    fi

    python3 - "${SSH_CONNECTION:-}" "$sock_state" "$sock_listen" "$sshd_eff" <<'PY'
import re, sys

conn, sock_state, sock_listen, sshd_eff = sys.argv[1:]
ports = set()

fields = conn.split()
if len(fields) == 4 and fields[3].isdigit() and 1 <= int(fields[3]) <= 65535:
    ports.add(int(fields[3]))

if sock_state == "active":
    for ep in re.findall(r"(\S+)\s+\(Stream\)", sock_listen):
        m = re.search(r":?([0-9]{1,5})$", ep)
        if m and 1 <= int(m.group(1)) <= 65535:
            ports.add(int(m.group(1)))
else:
    for p in re.findall(r"^port\s+([0-9]{1,5})$", sshd_eff, re.M):
        if 1 <= int(p) <= 65535:
            ports.add(int(p))

if not ports:
    sys.exit(1)
print("\n".join(str(p) for p in sorted(ports)))
PY
}

setup_ufw_safe() {
    log_info "$(t 'Configuring UFW firewall with SSH lockout protection...' 'Настройка UFW с защитой от блокировки SSH...')"
    local status
    status="$(LC_ALL=C ufw status 2>/dev/null || true)"

    ufw allow 80/tcp >/dev/null
    ufw allow 443/tcp >/dev/null
    if [[ "${ENABLE_HYSTERIA2:-y}" == "y" ]]; then
        ufw allow 443/udp >/dev/null
    fi
    if [[ "${ENABLE_AMNEZIAWG:-n}" == "y" ]]; then
        ufw allow "${AWG_PORT:-51820}/udp" comment "AmneziaWG (3X-ui-vit)" >/dev/null
    fi
    if [[ "${ENABLE_ADGUARD:-n}" == "y" ]]; then
        ufw allow 853/tcp >/dev/null
    fi

    if [[ "$status" == Status:\ active* ]]; then
        log_ok "$(t 'UFW is already active; application rules updated.' 'UFW уже активен; правила для сервисов обновлены.')"
        return 0
    fi

    local detected_ports=""
    if ! detected_ports="$(detect_ssh_ports)"; then
        log_warn "$(t 'Could not reliably detect active SSH port(s). Rules added, but UFW was NOT auto-enabled to prevent lockout.' \
                      'Не удалось надёжно определить порт(ы) SSH. Правила добавлены, но UFW НЕ включён автоматически во избежание потери доступа.')"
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
    log_ok "$(t "UFW enabled (allowed SSH port(s): $(tr '\n' ',' <<< "$detected_ports" | sed 's/,$//'))." \
                "UFW включён (разрешённые SSH-порты: $(tr '\n' ',' <<< "$detected_ports" | sed 's/,$//')).")"
}

setup_fail2ban() {
    log_info "$(t 'Configuring Fail2ban SSH protection...' 'Настройка Fail2ban для защиты SSH...')"
    apt_install fail2ban python3-systemd >/dev/null

    local ports_csv="ssh"
    local detected
    if detected="$(detect_ssh_ports 2>/dev/null)"; then
        ports_csv="$(tr '\n' ',' <<< "$detected" | sed 's/,$//')"
    fi

    cat > /etc/fail2ban/jail.d/vit-sshd.local <<EOF
# Managed by 3X-ui-vit
[sshd]
enabled  = true
port     = ${ports_csv}
backend  = systemd
maxretry = 5
findtime = 1800
bantime  = 3600
EOF
    chmod 0644 /etc/fail2ban/jail.d/vit-sshd.local
    systemctl enable fail2ban
    systemctl restart fail2ban
    log_ok "$(t "Fail2ban active for SSH port(s): ${ports_csv}." "Fail2ban активен для SSH-портов: ${ports_csv}.")"
}

setup_auto_updates_weekly_reboot() {
    log_info "$(t 'Configuring security updates + weekly Monday 04:00 conditional reboot...' \
                  'Настройка обновлений безопасности + еженедельной перезагрузки по понедельникам в 04:00...')"
    apt_install unattended-upgrades >/dev/null

    local os_id="" origins=""
    # shellcheck disable=SC1091
    source /etc/os-release
    os_id="${ID:-}"
    case "$os_id" in
        ubuntu) origins='origin=Ubuntu,archive=${distro_codename}-security' ;;
        debian) origins='origin=Debian,label=Debian-Security,codename=${distro_codename}-security' ;;
        *) die "Unsupported OS for unattended-upgrades: ${os_id}" ;;
    esac

    # Security updates install automatically, but daily auto-reboot is disabled.
    cat > /etc/apt/apt.conf.d/99-vit-security <<EOF
// Managed by 3X-ui-vit
APT::Periodic::Enable "1";
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Origins-Pattern { "${origins}"; };
EOF
    chmod 0644 /etc/apt/apt.conf.d/99-vit-security

    # Weekly Monday 04:00 reboot ONLY when /var/run/reboot-required exists.
    cat > /etc/systemd/system/vit-weekly-reboot.service <<'EOF'
[Unit]
Description=3X-ui-vit Weekly Conditional Reboot (only when security updates require it)
ConditionPathExists=/var/run/reboot-required

[Service]
Type=oneshot
ExecStart=/sbin/shutdown -r +1 "3X-ui-vit weekly Monday security reboot"
EOF

    cat > /etc/systemd/system/vit-weekly-reboot.timer <<'EOF'
[Unit]
Description=3X-ui-vit Weekly Monday 04:00 Security Reboot Timer

[Timer]
OnCalendar=Mon *-*-* 04:00:00
RandomizedDelaySec=0
AccuracySec=1min
Persistent=false

[Install]
WantedBy=timers.target
EOF

    chmod 0644 /etc/systemd/system/vit-weekly-reboot.service /etc/systemd/system/vit-weekly-reboot.timer
    systemctl daemon-reload
    systemctl enable --now apt-daily.timer apt-daily-upgrade.timer vit-weekly-reboot.timer

    systemctl is-active --quiet vit-weekly-reboot.timer || die "vit-weekly-reboot.timer is not active."
    log_ok "$(t 'Security updates enabled; conditional reboot scheduled every Monday at 04:00.' \
                'Обновления безопасности включены; перезагрузка при необходимости — каждый понедельник в 04:00.')"
}

enable_tcp_bbr() {
    log_info "$(t 'Enabling TCP BBR congestion control...' 'Включение алгоритма TCP BBR...')"
    cat > /etc/sysctl.d/99-vit-bbr.conf <<'EOF'
# Managed by 3X-ui-vit
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
    chmod 0644 /etc/sysctl.d/99-vit-bbr.conf
    sysctl -p /etc/sysctl.d/99-vit-bbr.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1 || true
    log_ok "$(t 'TCP BBR enabled.' 'TCP BBR включён.')"
}

ensure_swap_file() {
    local swap_kb
    swap_kb="$(awk '/SwapTotal:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0)"
    if [[ "${swap_kb:-0}" -ge 524288 ]]; then
        log_ok "$(t 'Swap already configured, skipping.' 'Swap уже настроен, пропуск.')"
        return 0
    fi
    log_info "$(t 'Creating 2 GB swap file (/swapfile)...' 'Создание swap-файла 2 ГБ (/swapfile)...')"
    if [[ ! -f /swapfile ]]; then
        fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
        chmod 0600 /swapfile
        mkswap /swapfile >/dev/null
    fi
    swapon /swapfile 2>/dev/null || true
    grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
    log_ok "$(t '2 GB swap file active.' 'Swap-файл 2 ГБ активен.')"
}

setup_hysteria2_port_hopping() {
    log_info "$(t 'Configuring UDP Port Hopping (20000-50000 -> 443) for Hysteria2...' \
                  'Настройка UDP Port Hopping (20000-50000 -> 443) для Hysteria2...')"
    if command -v iptables >/dev/null 2>&1; then
        iptables -t nat -C PREROUTING -p udp --dport 20000:50000 -j REDIRECT --to-ports 443 2>/dev/null \
            || iptables -t nat -A PREROUTING -p udp --dport 20000:50000 -j REDIRECT --to-ports 443
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        ip6tables -t nat -C PREROUTING -p udp --dport 20000:50000 -j REDIRECT --to-ports 443 2>/dev/null \
            || ip6tables -t nat -A PREROUTING -p udp --dport 20000:50000 -j REDIRECT --to-ports 443 2>/dev/null || true
    fi
    if command -v ufw >/dev/null 2>&1; then
        ufw allow 20000:50000/udp comment "Hysteria2 Port Hopping (3X-ui-vit)" >/dev/null || true
    fi
    log_ok "$(t 'Hysteria2 UDP Port Hopping enabled (20000-50000 -> 443).' \
                'UDP Port Hopping для Hysteria2 включён (20000-50000 -> 443).')"
}

apply_vps_security() {
    enable_tcp_bbr
    setup_ufw_safe
    setup_fail2ban
    setup_auto_updates_weekly_reboot
}
