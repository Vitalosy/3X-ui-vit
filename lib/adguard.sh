#!/usr/bin/env bash
# 3X-ui-vit — Optional AdGuard Home installer with DoH/DoT behind Nginx
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

install_adguard_home() {
    [[ "${ENABLE_ADGUARD:-n}" == "y" ]] || return 0
    local arch asset_name tmp_dir release_json tag download_url checksums_url expected_sha bcrypt_hash
    arch="$(detect_arch)"
    asset_name="AdGuardHome_linux_${arch}.tar.gz"
    tmp_dir="$(mktemp -d /tmp/vit-agh.XXXXXX)"
    chmod 0700 "$tmp_dir"
    trap 'rm -rf -- "${tmp_dir:-}"' RETURN

    log_info "$(t 'Installing official AdGuard Home...' 'Установка официального AdGuard Home...')"
    release_json="${tmp_dir}/release.json"
    curl --proto '=https' --tlsv1.2 -fLsS --retry 3 --connect-timeout 15 --max-time 60 \
        "https://api.github.com/repos/AdguardTeam/AdGuardHome/releases/latest" -o "$release_json" \
        || die "Cannot reach GitHub Releases API for AdGuardHome."

    read -r tag download_url checksums_url < <(python3 - "$release_json" "$asset_name" <<'PY'
import json, sys
rel = json.load(open(sys.argv[1]))
tag = rel["tag_name"]
asset = next((a for a in rel["assets"] if a["name"] == sys.argv[2]), None)
sums = next((a for a in rel["assets"] if a["name"] == "checksums.txt"), None)
if not asset or not sums:
    raise SystemExit("Missing AdGuardHome release asset or checksums.txt")
print(tag, asset["browser_download_url"], sums["browser_download_url"])
PY
    )

    curl --proto '=https' --tlsv1.2 -fLsS --retry 3 --connect-timeout 15 --max-time 30 \
        "$checksums_url" -o "${tmp_dir}/checksums.txt" || die "Cannot download AdGuardHome checksums.txt"

    expected_sha="$(awk -v target="$asset_name" '$2 ~ target"$" {print $1; exit}' "${tmp_dir}/checksums.txt")"
    [[ "$expected_sha" =~ ^[0-9a-fA-F]{64}$ ]] || die "Cannot find SHA-256 for ${asset_name} in checksums.txt"

    download_verified "$download_url" "${tmp_dir}/${asset_name}" "$expected_sha"

    systemctl stop vit-adguard 2>/dev/null || true
    mkdir -p /opt/AdGuardHome
    tar -xzf "${tmp_dir}/${asset_name}" -C "${tmp_dir}"
    install -m 0755 -o root -g root "${tmp_dir}/AdGuardHome/AdGuardHome" /opt/AdGuardHome/AdGuardHome

    # Generate bcrypt password hash using htpasswd (apache2-utils)
    apt_install apache2-utils >/dev/null
    bcrypt_hash="$(printf '%s' "${AGH_PASS}" | htpasswd -niB "${AGH_USER}" | cut -d: -f2)"

    cat > /opt/AdGuardHome/AdGuardHome.yaml <<EOF
# Managed by 3X-ui-vit — AdGuard Home (loopback web UI + DNS for DoH/DoT)
http:
  address: 127.0.0.1:${AGH_WEB_PORT}
users:
  - name: ${AGH_USER}
    password: ${bcrypt_hash}
dns:
  bind_hosts:
    - 127.0.0.1
  port: 5353
  upstream_dns:
    - https://dns.cloudflare.com/dns-query
    - https://dns.google/dns-query
  bootstrap_dns:
    - 1.1.1.1
    - 8.8.8.8
  trusted_proxies:
    - 127.0.0.0/8
    - ::1/128
tls:
  enabled: false
  allow_unencrypted_doh: true
filters:
  - enabled: true
    url: https://adguardteam.github.io/HostlistsRegistry/assets/filter_1.txt
    name: AdGuard DNS filter
    id: 1
schema_version: 28
EOF
    chmod 0600 /opt/AdGuardHome/AdGuardHome.yaml
    chown -R root:root /opt/AdGuardHome

    cat > /etc/systemd/system/vit-adguard.service <<'EOF'
[Unit]
Description=AdGuard Home DNS Server (managed by 3X-ui-vit)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/AdGuardHome
ExecStart=/opt/AdGuardHome/AdGuardHome -c /opt/AdGuardHome/AdGuardHome.yaml -w /opt/AdGuardHome/work
Restart=on-failure
RestartSec=5s

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable vit-adguard
    systemctl restart vit-adguard
    sleep 2
    systemctl is-active --quiet vit-adguard || die "vit-adguard service failed to start."
    log_ok "$(t "AdGuard Home ${tag} active (DoH + DoT ready)." "AdGuard Home ${tag} запущен (DoH и DoT готовы).")"
}
