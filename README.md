# 3X-ui-vit

Самостоятельный, чистый и модульный установщик прокси-стека для собственного VPS на **Ubuntu 24.04 / 26.04** и **Debian 13**.

> **Лицензия:** [MIT License](LICENSE) — **Copyright (c) 2026 Vitalosy**

---

## Возможности

* **Неинтерактивное обновление ОС при установке (`apt upgrade`):** по умолчанию (`[Y/n]`) обновляет пакеты Ubuntu/Debian перед установкой с `DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_MODE=a` и `--force-confold` (не зависает на интерактивных вопросах).
* **Nginx SNI-маршрутизатор (TCP 443):** единый порт 443 с `ssl_preread`, разделяющий трафик между REALITY, панелью 3x-ui, подписками, XHTTP и сайтами-заглушками без двойного TLS.
* **3x-ui + Xray-core (`MHSanaei/3x-ui`):** загрузка официального релиза с проверкой SHA-256, автоматическое создание inbound-ов **VLESS REALITY** (`xtls-rprx-vision`) и **VLESS XHTTP** с готовыми клиентскими ссылками и подпиской.
* **Hysteria2 (UDP 443, `apernet/hysteria`):** официальный бинарник с проверкой SHA-256, TLS-сертификатом Let's Encrypt и маскировкой (`masquerade`) под локальный сайт-заглушку.
* **AdGuard Home (опционально):** проверка по `checksums.txt`, привязка веб-интерфейса на `127.0.0.1` за секретным путём Nginx, поддержка **DNS-over-HTTPS (`/dns-query`)** и **DNS-over-TLS (`853/tcp`)**.
* **Два собственных статических сайта-заглушки (EN, без внешних зависимостей):**
  * Панель (`sites/panel/`) — **Kestrel Cloud** (SaaS / DevOps-платформа).
  * REALITY / Hysteria2 (`sites/reality/`) — **Alder & Foundry** (студия разработки и технический блог).
* **Изолированная диагностика MTR (`tools/mtr_backend.py`):** запускается под отдельным пользователем `vit-mtr`, слушает строго `127.0.0.1`, валидирует публичный IP, поддерживает `1–100` пакетов, ограничивает частоту запросов и очищает старые записи из памяти.
* **VPS Security (`lib/security.sh`):**
  * **UFW с защитой от блокировки SSH** (автоматически определяет активные порты через `SSH_CONNECTION`, `ssh.socket`, `sshd -T`; если не уверен — не включает фаервол автоматически).
  * **Fail2ban** для актуальных SSH-портов.
  * **Автообновления безопасности** (`unattended-upgrades`, `Automatic-Reboot "false"`) + **еженедельная условная перезагрузка по понедельникам в 04:00** (`vit-weekly-reboot.timer`, срабатывает только при наличии `/var/run/reboot-required`).
* **Backup & Restore (`lib/backup.sh`):** горячий снимок SQLite + конфиги + сертификаты + сайты с внутренней проверкой `SHA256SUMS` и автоматическим откатом при ошибке `nginx -t`.

---

## Быстрая установка на VPS

### Из релиза (с проверкой SHA-256)

```bash
curl -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh
curl -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh.sha256
sha256sum -c install.sh.sha256
chmod +x install.sh
sudo ./install.sh
```

### Из ветки `main`

```bash
curl -fLSO https://raw.githubusercontent.com/Vitalosy/3X-ui-vit/main/install.sh
chmod +x install.sh
sudo ./install.sh
```

### CLI-команды

```bash
sudo ./install.sh install           # Полная интерактивная установка
sudo ./install.sh security          # Применить UFW + Fail2ban + ребут по понедельникам в 04:00
sudo ./install.sh backup            # Создать резервную копию в /root/vit-xui-backups/
sudo ./install.sh restore <file>    # Восстановить из резервной копии
sudo ./install.sh status            # Проверить состояние сервисов
```

---

## Структура проекта

```text
3X-ui-vit/
├── install.sh              # Главный скрипт и интерактивное меню (RU/EN)
├── lib/
│   ├── common.sh           # Общие утилиты, проверка ОС, SHA-256, state.json
│   ├── nginx_tls.sh        # Nginx SNI-роутер, Certbot ACME, публикация заглушек
│   ├── panel_xui.sh        # 3x-ui, Hysteria2, MTR systemd-сервисы
│   ├── adguard.sh          # AdGuard Home + DoH / DoT
│   ├── security.sh         # UFW (защита SSH), Fail2ban, еженедельный ребут (Пн 04:00)
│   └── backup.sh           # Резервное копирование и восстановление с откатом
├── tools/
│   ├── provision_xui.py    # Конфигурация SQLite БД 3x-ui и генерация VLESS URI
│   ├── mtr_backend.py      # Локальный HTTP-сервис диагностики MTR (127.0.0.1)
│   └── verify_cover.py     # Валидатор статических сайтов-заглушек
├── sites/
│   ├── panel/              # Kestrel Cloud (EN SaaS / DevOps)
│   └── reality/            # Alder & Foundry (EN Studio / Tech Blog)
├── tests/
│   └── test_suite.py       # Автотесты Python + Bash + валидация заглушек
└── LICENSE                 # MIT License — Copyright (c) 2026 Vitalosy
```

## Запуск тестов

```bash
python3 -m unittest discover -s tests -v
```
