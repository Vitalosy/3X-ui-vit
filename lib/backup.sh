#!/usr/bin/env bash
# 3X-ui-vit — Backup & Restore with integrity check and automatic rollback
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

BACKUP_DIR="/root/vit-xui-backups"

create_backup() {
    local dest_dir="${1:-$BACKUP_DIR}"
    mkdir -p -m 0700 "$dest_dir"
    local stamp archive tmp_dir
    stamp="$(date -u +%Y%m%d-%H%M%SZ)"
    archive="${dest_dir}/vit-xui-backup-${stamp}.tar.gz"
    tmp_dir="$(mktemp -d /tmp/vit-backup.XXXXXX)"
    chmod 0700 "$tmp_dir"
    trap 'rm -rf -- "${tmp_dir:-}"' RETURN

    log_info "$(t 'Creating backup archive...' 'Создание резервной копии...')"

    # Safe hot SQLite snapshot of x-ui.db
    mkdir -p "${tmp_dir}/snapshot/etc/x-ui"
    if [[ -f /etc/x-ui/x-ui.db ]]; then
        sqlite3 /etc/x-ui/x-ui.db ".backup '${tmp_dir}/snapshot/etc/x-ui/x-ui.db'"
    fi

    local -a paths=(
        /opt/vit-xui/state.json
        /etc/vit-xui/selectel.token
        /etc/nginx/conf.d/00-vit-cdn-map.conf
        /etc/nginx/sites-available
        /etc/nginx/sites-enabled
        /etc/nginx/stream.d
        /etc/letsencrypt
        /var/www/vit-sites
        /etc/hysteria2
        /etc/systemd/system/vit-cdn-adapter.service
        /opt/vit-xui/cdn-adapter
        /opt/AdGuardHome/AdGuardHome.yaml
    )

    local p
    for p in "${paths[@]}"; do
        if [[ -e "$p" ]]; then
            mkdir -p "${tmp_dir}/snapshot$(dirname "$p")"
            cp -a "$p" "${tmp_dir}/snapshot${p}"
        fi
    done

    # Generate internal SHA-256 manifest
    (
        cd "${tmp_dir}/snapshot"
        find . -type f -print0 | sort -z | xargs -0 sha256sum > "${tmp_dir}/SHA256SUMS"
    )

    tar -czf "$archive" -C "$tmp_dir" snapshot SHA256SUMS
    chmod 0600 "$archive"
    chown root:root "$archive"
    sha256sum "$archive" > "${archive}.sha256"
    chmod 0600 "${archive}.sha256"

    log_ok "$(t "Backup saved: ${archive}" "Резервная копия сохранена: ${archive}")"
}

restore_backup() {
    local archive="${1:-}"
    [[ -n "$archive" && -f "$archive" ]] || die "$(t 'Specify an existing backup .tar.gz file.' 'Укажите существующий файл резервной копии .tar.gz.')"

    local tmp_dir rollback_archive
    tmp_dir="$(mktemp -d /tmp/vit-restore.XXXXXX)"
    chmod 0700 "$tmp_dir"
    trap 'rm -rf -- "${tmp_dir:-}"' RETURN

    log_info "$(t "Extracting and verifying ${archive}..." "Распаковка и проверка ${archive}...")"
    tar -xzf "$archive" -C "$tmp_dir" || die "Failed to extract backup archive."
    [[ -d "${tmp_dir}/snapshot" && -f "${tmp_dir}/SHA256SUMS" ]] || die "Invalid backup structure."

    (
        cd "${tmp_dir}/snapshot"
        sha256sum -c "${tmp_dir}/SHA256SUMS" >/dev/null
    ) || die "Backup internal SHA-256 verification failed!"

    # Save rollback snapshot of current live state before modifying anything
    rollback_archive="${tmp_dir}/rollback.tar.gz"
    if [[ -f /etc/x-ui/x-ui.db || -f "$VIT_STATE_FILE" ]]; then
        create_backup "${tmp_dir}/pre-restore" >/dev/null 2>&1 || true
        rollback_archive="$(find "${tmp_dir}/pre-restore" -name '*.tar.gz' 2>/dev/null | head -n 1 || true)"
    fi

    systemctl stop x-ui vit-hysteria2 vit-adguard vit-cdn-adapter 2>/dev/null || true

    cp -a "${tmp_dir}/snapshot/." /

    if ! nginx -t >/dev/null 2>&1; then
        log_err "$(t 'Restored Nginx config failed nginx -t; rolling back...' 'Восстановленная конфигурация Nginx не прошла проверку; выполняем откат...')"
        if [[ -n "$rollback_archive" && -f "$rollback_archive" ]]; then
            local rb_tmp="${tmp_dir}/rb"
            mkdir -p "$rb_tmp"
            tar -xzf "$rollback_archive" -C "$rb_tmp"
            cp -a "${rb_tmp}/snapshot/." /
            systemctl reload nginx || true
            systemctl start x-ui 2>/dev/null || true
        fi
        die "Restore aborted; previous state restored."
    fi

    systemctl reload nginx || systemctl restart nginx
    systemctl start x-ui
    systemctl is-enabled --quiet vit-hysteria2 2>/dev/null && systemctl start vit-hysteria2 || true
    systemctl is-enabled --quiet vit-adguard 2>/dev/null && systemctl start vit-adguard || true
    systemctl is-enabled --quiet vit-cdn-adapter 2>/dev/null && systemctl start vit-cdn-adapter || true
    log_ok "$(t 'Backup restored and services restarted.' 'Резервная копия восстановлена, сервисы перезапущены.')"
}
