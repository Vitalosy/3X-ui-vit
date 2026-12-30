#!/usr/bin/env bash
# 3X-ui-vit — Common helpers, validation, and cryptographic utilities
# Copyright (c) 2026 Vitalosy — MIT License (https://github.com/Vitalosy/3X-ui-vit)

set -Eeuo pipefail

VIT_REPO="Vitalosy/3X-ui-vit"
VIT_VERSION="${VIT_VERSION:-v2.10.0}"
VIT_HOME="/opt/vit-xui"
VIT_STATE_FILE="${VIT_HOME}/state.json"
VIT_CREDS_FILE="/root/vit-xui-credentials.txt"
VIT_UI_LANG="${VIT_UI_LANG:-ru}"

# Colors (disabled cleanly when stdout is not a TTY or NO_COLOR is set)
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    C_RESET=$'\033[0m'
    C_BOLD=$'\033[1m'
    C_RED=$'\033[1;31m'
    C_GREEN=$'\033[1;32m'
    C_YELLOW=$'\033[1;33m'
    C_CYAN=$'\033[1;36m'
    C_DIM=$'\033[2m'
else
    C_RESET="" C_BOLD="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN="" C_DIM=""
fi

t() {
    # Usage: t "English text" "Русский текст"
    if [[ "${VIT_UI_LANG}" == "en" ]]; then
        printf '%s' "$1"
    else
        printf '%s' "$2"
    fi
}

log_info() { printf '%s[INFO]%s %s\n' "${C_CYAN}" "${C_RESET}" "$*"; }
log_ok()   { printf '%s[ OK ]%s %s\n' "${C_GREEN}" "${C_RESET}" "$*"; }
log_warn() { printf '%s[WARN]%s %s\n' "${C_YELLOW}" "${C_RESET}" "$*" >&2; }
log_err()  { printf '%s[ERR ]%s %s\n' "${C_RED}" "${C_RESET}" "$*" >&2; }
die()      { log_err "$*"; exit 1; }

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "$(t 'Run this installer as root (sudo).' 'Запустите установщик от имени root (sudo).')"
    fi
}

check_supported_os() {
    [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release."
    local id="" ver=""
    # shellcheck disable=SC1091
    source /etc/os-release
    id="${ID:-}"
    ver="${VERSION_ID:-}"
    case "${id}:${ver}" in
        ubuntu:24.04|ubuntu:26.04|debian:13)
            log_ok "$(t "Supported OS detected: ${id} ${ver}" "Поддерживаемая ОС: ${id} ${ver}")"
            ;;
        *)
            die "$(t "Unsupported OS (${id} ${ver}). Supported: Ubuntu 24.04, 26.04, Debian 13." \
                     "Неподдерживаемая ОС (${id} ${ver}). Поддерживаются: Ubuntu 24.04, 26.04, Debian 13.")"
            ;;
    esac
}

detect_arch() {
    case "$(uname -m)" in
        x86_64|amd64)   printf 'amd64' ;;
        aarch64|arm64)  printf 'arm64' ;;
        armv7l|armv7)   printf 'armv7' ;;
        *) die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
}

validate_domain() {
    local d="$1"
    [[ -n "$d" && ${#d} -le 253 ]] || return 1
    [[ "$d" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]] || return 1
}

rand_alnum() {
    local length="${1:-16}"
    python3 -c 'import secrets, string, sys; a=string.ascii_letters+string.digits; print("".join(secrets.choice(a) for _ in range(int(sys.argv[1]))))' "$length"
}

rand_hex() {
    local bytes="${1:-8}"
    openssl rand -hex "$bytes"
}

pick_free_port() {
    local low="${1:-20000}" high="${2:-49000}"
    python3 - "$low" "$high" <<'PY'
import secrets, socket, sys
low, high = int(sys.argv[1]), int(sys.argv[2])
for _ in range(200):
    port = low + secrets.randbelow(high - low + 1)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            s.bind(("127.0.0.1", port))
            print(port)
            sys.exit(0)
        except OSError:
            continue
sys.exit(1)
PY
}

detect_public_ipv4() {
    curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 5 --max-time 10 https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]' || true
}

has_public_ipv6() {
    local ip6
    ip6="$(curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 5 --max-time 10 https://ipv6.icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)"
    [[ -n "$ip6" && "$ip6" == *:* ]]
}

download_verified() {
    # Usage: download_verified <url> <dest_file> <expected_sha256>
    local url="$1" dest="$2" expected="$3" actual
    [[ "$expected" =~ ^[0-9a-fA-F]{64}$ ]] || die "Invalid SHA-256 format for $url"
    if ! curl --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 180 "$url" -o "$dest"; then
        log_warn "Default download failed for $url, retrying over IPv4..."
        curl -4 --proto '=https' --tlsv1.2 -fLsS --retry 2 --connect-timeout 15 --max-time 180 "$url" -o "$dest" \
            || die "Failed to download: $url"
    fi
    actual="$(sha256sum "$dest" | awk '{print $1}')"
    if [[ "${actual,,}" != "${expected,,}" ]]; then
        rm -f -- "$dest"
        die "SHA-256 verification failed for $url (expected ${expected,,}, got ${actual,,})"
    fi
}

apt_install() {
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        install -y --no-install-recommends "$@"
}

apt_upgrade_system() {
    log_info "$(t 'Updating package lists and upgrading OS packages (non-interactive)...' \
                  'Обновление списка пакетов и системы (в неинтерактивном режиме)...')"
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a UCF_FORCE_CONFFOLD=1 \
        apt-get -o DPkg::Lock::Timeout=300 \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
        upgrade -y
    log_ok "$(t 'OS packages upgraded.' 'Пакеты системы обновлены.')"
}

state_write() {
    # Usage: state_write <json_payload_on_stdin>
    mkdir -p -m 0750 "$VIT_HOME"
    local tmp
    tmp="$(mktemp "${VIT_HOME}/.state.XXXXXX")"
    chmod 0600 "$tmp"
    cat > "$tmp"
    mv -f "$tmp" "$VIT_STATE_FILE"
    chown root:root "$VIT_STATE_FILE"
    chmod 0600 "$VIT_STATE_FILE"
}

state_get() {
    local key="$1"
    [[ -f "$VIT_STATE_FILE" ]] || return 1
    python3 -c 'import json, sys; d=json.load(open(sys.argv[1])); v=d.get(sys.argv[2], ""); print(v if v is not None else "")' "$VIT_STATE_FILE" "$key"
}
