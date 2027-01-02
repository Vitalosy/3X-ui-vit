# 3X-ui-vit

Самостоятельный, чистый и модульный установщик прокси-стека для собственного VPS на **Ubuntu 24.04 / 26.04** и **Debian 13**.

> **English documentation:** [README.en.md](README.en.md)  
> **Лицензия:** [MIT License](LICENSE) — **Copyright (c) 2026 Vitalosy**

---

## Возможности

* **Неинтерактивное обновление ОС при установке (`apt upgrade`):** по умолчанию (`[Y/n]`) обновляет пакеты Ubuntu/Debian перед установкой с `DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_MODE=a` и `--force-confold` (не зависает на интерактивных вопросах).
* **Nginx SNI-маршрутизатор (TCP 443):** единый порт 443 с `ssl_preread`, разделяющий трафик между REALITY, панелью 3x-ui, подписками, XHTTP и сайтами-заглушками без двойного TLS.
* **3x-ui + Xray-core (`MHSanaei/3x-ui`):** загрузка официального релиза с проверкой SHA-256, автоматическое создание **4 нативных inbound-ов прямо внутри панели 3x-ui**:
  * **VLESS REALITY** (`xtls-rprx-vision` или опционально `xtls-rprx-vision-udp443`);
  * **VLESS XHTTP** (`xPaddingBytes: "100-1000"`, `xmux`, опциональный режим `packet-up` для мобильного DPI, опциональное постквантовое **`VLESS Encryption` (`ML-KEM-768`)**);
  * **Hysteria 2** (UDP `443`, нативно внутри Xray с TLS Let's Encrypt и `masquerade`; при включении **Salamander** используется отдельный сервис `vit-hysteria2`);
  * **AmneziaWG 3.1** (UDP `51820`, встроенный `amneziawg-go` + gVisor прямо внутри `3x-ui`, с `HeaderProtectionKey`, `s1–s4`, `h1–h4`, `i1` — скачать клиентский `.conf` можно прямо из панели);
  * плюс **готовые настройки подписки для Happ и INCY** из коробки: заголовок **`VPN`**, отображение `email`/имени клиента, автообновление раз в `12 ч`, `subHappAutoConnect`, `subHappExcludeApns` (push на iOS), `subHappNotificationExpire`, опциональная привязка устройств по **`HWID`** (`subHappAlwaysHwid`) и встроенная маршрутизация **`RoscomVPN DEFAULT`** (`hydraponique/roscomvpn-routing`) для **Happ** и **INCY**;
  * плюс **автонастройка серверной маршрутизации** (`xrayTemplateConfig`): блокировка **BitTorrent** (защита от DMCA), **`geoip:private`** (защита локальной сети и metadata cloud), опциональная блокировка рекламы **`geosite:category-ads-all`**, опциональная защита от случайного выхода в РФ (`geosite:category-gov-ru`, `geoip:ru`) и опциональный **Cloudflare WARP для YouTube** (`geosite:youtube → warp`).
* **AdGuard Home (опционально):** проверка по `checksums.txt`, привязка веб-интерфейса на `127.0.0.1` за секретным путём Nginx, поддержка **DNS-over-HTTPS (`/dns-query`)** и **DNS-over-TLS (`853/tcp`)**.
* **Два собственных статических сайта-заглушки (EN, без внешних зависимостей):**
  * Панель (`sites/panel/`) — **Kestrel Cloud** (SaaS / DevOps-платформа).
  * REALITY / Hysteria2 (`sites/reality/`) — **Alder & Foundry** (студия разработки и технический блог).
* **Изолированная диагностика MTR (`tools/mtr_backend.py`):** запускается под отдельным пользователем `vit-mtr`, слушает строго `127.0.0.1`, валидирует публичный IP, поддерживает `1–100` пакетов, ограничивает частоту запросов и очищает старые записи из памяти.
* **VPS Security & Tuning (`lib/security.sh`):**
  * **TCP BBR (`fq` + `bbr`)** через `/etc/sysctl.d/99-vit-bbr.conf` и опциональный **Swap 2 ГБ**.
  * **UFW с защитой от блокировки SSH** (автоматически определяет активные порты через `SSH_CONNECTION`, `ssh.socket`, `sshd -T`; если не уверен — не включает фаервол автоматически).
  * **Fail2ban** для актуальных SSH-портов.
  * **Автообновления безопасности** (`unattended-upgrades`, `Automatic-Reboot "false"`) + **еженедельная условная перезагрузка по понедельникам в 04:00** (`vit-weekly-reboot.timer`, срабатывает только при наличии `/var/run/reboot-required`).
* **Режим Relay (`sudo ./install.sh relay`):** лёгкий L4-проброс трафика (`TCP 443` + опционально `UDP 443` для Hysteria2) через Nginx Stream на зарубежный сервер (поддерживаются **IPv4, IPv6 и домены**) **без панели 3x-ui и без SSL-сертификатов** — идеально для входного VPS в РФ.
* **Selectel CDN (`lib/cdn_selectel.sh`, `tools/cdn_adapter/`, опционально):** собственный MIT Go-адаптер (`amd64`/`arm64`, `vit-cdn-adapter.service`), отдельный инбаунд **`vit-vless-xhttp-cdn`** с **`VLESS Encryption`** (`mlkem768x25519plus`) и общим `subId`, маскировка через `player.js` и защита origin заголовком `X-Origin-Auth`. Включается только по запросу (`sudo ./install.sh enable-cdn` / `disable-cdn`).
* **Backup & Restore (`lib/backup.sh`):** горячий снимок SQLite + конфиги + сертификаты + сайты с внутренней проверкой `SHA256SUMS` и автоматическим откатом при ошибке `nginx -t`.

---

## Быстрая установка на VPS

### Из релиза (с проверкой SHA-256)

```bash
curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh
curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh.sha256
sha256sum -c install.sh.sha256
chmod +x install.sh
sudo ./install.sh
```

### Из ветки `main`

```bash
curl -4 -fLSO https://raw.githubusercontent.com/Vitalosy/3X-ui-vit/main/install.sh
chmod +x install.sh
sudo ./install.sh
```

---

## Пошаговый процесс установки (что отвечать)

### Подготовка DNS (обязательно до запуска)
Подготовьте **2 разных домена** (или 2 поддомена, например `panel.example.com` и `blog.example.com`), у обоих в DNS должна стоять **A-запись на IP вашего VPS**.
* Если домены подключены через **Cloudflare** — отключите проксирование (**серое облако / DNS only**), иначе Let's Encrypt не выпустит сертификаты и VLESS REALITY не заработает.
* Если на VPS тормозит DNS или сломан IPv6, перед скачиванием используйте флаг `curl -4` и при необходимости пропишите быстрые DNS:
  ```bash
  printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /etc/resolv.conf
  ```

### Ответы на вопросы установщика
1. **`Language / Язык: [1] Русский  [2] English :`** → введите **`1`** (Русский).
2. **Главное меню:** → введите **`1`** (*Полная установка*).
3. **`Домен панели (A-запись -> этот VPS):`** → первый домен (без `https://`, например `panel.example.com`). На нём работают панель 3x-ui, подписка, VLESS XHTTP и сайт-заглушка *Kestrel Cloud*.
4. **`Домен REALITY / Hysteria2 (другой домен -> этот VPS):`** → второй, отличный от первого домен (например `blog.example.com`). На нём работают VLESS REALITY, Hysteria2 и сайт-заглушка *Alder & Foundry*.
5. **`Email для уведомлений Let's Encrypt (необязательно, Enter чтобы пропустить):`** → нажмите **`Enter`** (пропустить) или введите свой email.
6. **`Обновить пакеты системы перед установкой (apt upgrade)? [Y/n]:`** → **`Enter`** (да, неинтерактивное обновление системы).
7. **`Включить Hysteria2 (UDP 443, внутри инбаундов 3x-ui)? [Y/n]:`** → **`Enter`** (да).
8. **`Включить AmneziaWG 3.1 (UDP 51820, внутри инбаундов 3x-ui)? [Y/n]:`** → **`Enter`** (да).
9. **`Разрешить UDP 443 (QUIC) через REALITY (xtls-rprx-vision-udp443)? [y/N]:`** → **`Enter`** (нет, стандартный `xtls-rprx-vision`) или **`y`**, если нужен пропуск QUIC/HTTP3 внутри REALITY.
10. **`Включить режим XHTTP packet-up (лучше против мобильного DPI)? [y/N]:`** → **`Enter`** (`auto` — по умолчанию) или **`y`**, если основной сценарий — мобильный интернет с жёстким DPI.
11. **`Включить Selectel CDN (отдельный XHTTP + VLESS Encryption + адаптер)? [y/N]:`** → **`Enter`** (нет) или **`y`**, если хотите настроить резервный канал через Selectel CDN (дополнительно спросит origin-домен и публичный CDN-домен).
12. *(Если включили Hysteria2)* **`Включить обфускацию Salamander для Hysteria2 (отдельный сервис)? [y/N]:`** → **`Enter`** (нет, нативно внутри `3x-ui`) или **`y`**, если провайдер режет обычный QUIC/UDP.
    * **Что даёт Salamander:** перемешивает/шифрует заголовки QUIC паролем (`obfs-password`), превращая трафик в случайный UDP-шум против DPI. Требует поддержки на клиенте (v2rayN, NekoBox, Happ, Clash Meta / Mihomo, Shadowrocket). Если он включён, Hysteria 2 работает отдельным сервисом `vit-hysteria2` (ссылка в `/root/vit-xui-credentials.txt`). Если позже решите перенести её внутрь инбаундов `3x-ui` — выполните `sudo ./install.sh hy2-native`.
13. *(Если включили Hysteria2)* **`Включить UDP Port Hopping для Hysteria2 (20000-50000 -> 443)? [y/N]:`** → **`Enter`** (нет) или **`y`** (включит перенаправление диапазона портов `20000:50000/udp → 443`).
14. **`Установить AdGuard Home (DoH + DoT)? [y/N]:`** → **`Enter`** (нет) или **`y`**, если нужен собственный DNS-блокировщик рекламы.
15. **`Включить блокировку рекламы в маршрутизации Xray (geosite:category-ads-all)? [Y/n]:`** → **`Enter`** (да, сразу добавит правило блокировки рекламы в `3x-ui`).
16. **`Блокировать случайный выход с зарубежного VPS в РФ/госсайты (geosite:category-gov-ru, geoip:ru)? [y/N]:`** → **`Enter`** (нет) или **`y`**, чтобы зарубежный сервер не светил запросами к российским госсайтам, если на клиенте не включён роутинг.
17. **`Включить Cloudflare WARP для YouTube (geosite:youtube -> warp)? [y/N]:`** → **`Enter`** (нет) или **`y`** (автоматически зарегистрирует бесплатный профиль Cloudflare WARP, добавит outbound `warp` и правило для `geosite:youtube`).
18. **`Включить постквантовое шифрование VLESS (ML-KEM-768) на основном XHTTP? [y/N]:`** → **`Enter`** (нет, совместимость со всеми клиентами) или **`y`** (включит `mlkem768x25519plus` на основном `VLESS XHTTP`).
19. **`Включить привязку устройств по HWID в подписках Happ (subHappAlwaysHwid)? [y/N]:`** → **`Enter`** (нет) или **`y`** (передача `HWID` в подписках Happ для ограничения числа реальных устройств).
20. **`Создать swap-файл 2 ГБ, если его нет (для небольших VPS)? [y/N]:`** → **`Enter`** (нет) или **`y`** на VPS с 1 ГБ ОЗУ.
21. **`Включить VPS Security (UFW + Fail2ban + BBR + ребут по понедельникам в 04:00)? [Y/n]:`** → **`Enter`** (да).

### Итог установки
Через 2–5 минут скрипт сам выпустит SSL-сертификаты, проверит и установит бинарники по SHA-256, включит TCP BBR, настроит Nginx, Xray (с автоблокировкой BitTorrent, `xPaddingBytes` и `xmux` для XHTTP), Hysteria2 (`sniGuard: dns-san`), UFW, Fail2ban и таймер еженедельной перезагрузки. Все готовые доступы и ссылки для подключения (`Panel URL`, логин/пароль, `Subscription`, `vless://` REALITY, `vless://` XHTTP, `hysteria2://`) выведутся на экран и сохранятся в `/root/vit-xui-credentials.txt` (`chmod 600`).

> **Важно про Hysteria 2 и Salamander:**
> - **Без Salamander** (ответ **`N`** при установке) Hysteria 2 создаётся **сразу внутри инбаундов `3x-ui`** (`UDP 443`).
> - **С Salamander** (ответ **`y`**) Hysteria 2 работает **отдельным сервисом `vit-hysteria2`** — её не будет в списке «Входящие» внутри панели, но готовая ссылка `hysteria2://...&obfs=salamander...` сохраняется в `/root/vit-xui-credentials.txt`.
> - **Зачем нужен Salamander:** шифрует заголовки QUIC паролем, маскируя трафик под случайный UDP-шум против DPI. Поддерживается современными клиентами (v2rayN, NekoBox, Happ, Clash Meta / Mihomo, Shadowrocket). Если обычный QUIC у вашего провайдера не режут — Salamander не обязателен.
> - **Если передумали и хотите Hysteria 2 прямо внутри панели `3x-ui`** (без переустановки и с сохранением остальных инбаундов):
>   ```bash
>   rm -f install.sh install.sh.sha256
>   curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh
>   curl -4 -fLSO https://github.com/Vitalosy/3X-ui-vit/releases/latest/download/install.sh.sha256
>   sha256sum -c install.sh.sha256 && chmod +x install.sh
>   sudo ./install.sh hy2-native
>   ```

> **Важно про меню `x-ui`:** при запуске официального CLI `x-ui` (например, пункт `11`) может появиться предупреждение `Warning: Panel is not secure with SSL` и вопрос `Generate SSL certificate for IP now? [y/N]`. Отвечайте **`N`** — это штатная проверка самого `x-ui`, он не знает, что снаружи стоит Nginx. Сама панель слушает только `127.0.0.1`, а HTTPS (Let's Encrypt) уже настроен на Nginx для `https://<PANEL_DOMAIN>/<путь>/`.

### Режим Relay (входной VPS в РФ без панели и без сертификатов)

Если нужно пробрасывать трафик на ваш зарубежный VPS с `3x-ui`:

```bash
sudo ./install.sh relay
```

Скрипт спросит IP/домен зарубежного сервера, порты (`443` по умолчанию), нужно ли пробрасывать UDP (для Hysteria2), настроит Nginx Stream + UFW + Fail2ban + ребут по понедельникам в 04:00.

Чтобы релей автоматически появлялся в подписках:
1. В панели `3x-ui` на **зарубежном** сервере откройте нужный inbound (`VLESS REALITY` / `VLESS XHTTP`) → **External Proxy** → **`+`**.
2. Укажите `Dest` = IP/домен вашего входного релей-сервера, `Port` = `443`, `Force TLS` = `same` (для REALITY) или `tls` (для XHTTP).
3. Обновите подписку в клиенте — профиль через релей подтянется автоматически.

#### Если на РФ-VPS не открывается GitHub (`Connection timed out`)
GitHub на самом российском сервере для Relay **не нужен** — скопируйте репозиторий со своего ПК (или с зарубежного VPS) и запустите локально:

```bash
# На вашем ПК (PowerShell / терминал) или на зарубежном VPS:
git clone https://github.com/Vitalosy/3X-ui-vit.git
scp -r 3X-ui-vit root@<IP_РФ_VPS>:/root/

# На российском VPS:
cd /root/3X-ui-vit
chmod +x install.sh
sudo ./install.sh relay
```
*(Можно также скачать ZIP-архив в браузере и загрузить через WinSCP / FileZilla.)*

### Режим Selectel CDN (опционально)

Позволяет пускать **VLESS XHTTP** через **Selectel CDN** (устойчивость к блокировкам IP/подсетей) без вмешательства в остальные инбаунды:

```bash
sudo ./install.sh enable-cdn    # Включить Selectel CDN (скачает Go-адаптер с проверкой SHA-256)
sudo ./install.sh disable-cdn   # Полностью отключить Selectel CDN и убрать инбаунд
```

* Используется собственный Go-адаптер `vit-cdn-adapter` (`tools/cdn_adapter/`, MIT, сборки `amd64`/`arm64` из GitHub Releases).
* Создаётся отдельный инбаунд **`vit-vless-xhttp-cdn`** с **`VLESS Encryption`** (`mlkem768x25519plus`) и общим `subId` — автоматически попадает в ту же подписку.
* Origin защищён заголовком `X-Origin-Auth`, клиентские запросы маскируются под `player.js`.
* По умолчанию при обычной установке **выключен** (`[y/N]`).

### CLI-команды

*(Если на сервере старый файл `./install.sh`, сначала обновите его командой из раздела «Из релиза» выше — иначе новые команды вроде `hy2-native` вернут `Unknown command`.)*

```bash
sudo ./install.sh install           # Полная интерактивная установка
sudo ./install.sh update            # Безопасное обновление на месте (автобэкап + 3x-ui/Xray + Geo + Nginx)
sudo ./install.sh relay             # Режим Relay (проброс TCP/UDP без панели и сертификатов)
sudo ./install.sh security          # Применить UFW + Fail2ban + BBR + ребут по понедельникам в 04:00
sudo ./install.sh update-geo        # Обновить базы GeoIP / GeoSite (Loyalsoldier)
sudo ./install.sh update-nginx      # Обновить конфиг Nginx и фавикон без переустановки (graceful reload)
sudo ./install.sh hy2-native        # Перенести Hysteria 2 из vit-hysteria2 внутрь инбаундов 3x-ui (без Salamander)
sudo ./install.sh enable-cdn        # Включить опциональный Selectel CDN (отдельный XHTTP + VLESS Encryption + адаптер)
sudo ./install.sh disable-cdn       # Отключить Selectel CDN (остановить адаптер и убрать инбаунд)
sudo ./install.sh check-yt          # Проверить загрузку 1 МиБ видеопотока YouTube с VPS (HTTP 206)
sudo ./install.sh backup            # Создать резервную копию в /root/vit-xui-backups/
sudo ./install.sh restore <file>    # Восстановить из резервной копии
sudo ./install.sh status            # Проверить состояние сервисов
```

> **Совет для iPhone (iOS):** у VPN-расширений в iOS жёсткий лимит **50 МБ ОЗУ**. Если тяжёлый `XHTTP` в **Happ** иногда вылетает по памяти — переключитесь на **INCY** (он легче по ОЗУ и уже получает ту же подписку с `RoscomVPN DEFAULT`), либо выберите `VLESS REALITY` / `Hysteria 2`.

### Полезные настройки после установки (в панели 3x-ui)
* **Cloudflare CDN (резервный канал):** если нужно скрыть IP VPS за «оранжевым облаком», добавьте отдельный inbound (WS / XHTTP / gRPC + TLS) на одном из HTTPS-портов Cloudflare (`2053`, `2083`, `2087`, `2096`, `8443`).
* **Точечный выход через внешний `SOCKS5`-прокси** (например, для отдельной страны/доменной зоны или YouTube без рекламы):
  1. В панели `3x-ui` откройте **Настройки Xray → Outbounds → Добавить**.
  2. Выберите протокол **`socks`**, задайте **Tag** (например, `ext-proxy`), укажите адрес, порт, логин и пароль прокси.
  3. Перейдите в **Маршрутизация → Добавить правило**: укажите **Domain** (например, `domain:uz` или `geosite:youtube`) и **Outbound Tag:** `ext-proxy`.
  4. Нажмите **Сохранить → Перезапустить Xray** — остальной трафик продолжит идти напрямую через ваш основной VPS.
* **Встроенный WARP (анти-капча для ChatGPT / Google / Netflix):** *Xray Configs → Basics → WARP → Create*, затем направьте нужные `geosite:*` в outbound `warp`.
* **Автобэкап в Telegram-бота (рекомендуется):**
  1. Создайте бота в **`@BotFather`** (`/newbot`) и скопируйте **API Token**.
  2. Напишите своему новому боту `/start` (иначе он не сможет прислать вам первый файл).
  3. Узнайте свой числовой **Chat ID** через **`@userinfobot`**.
  4. В панели `3x-ui` откройте **Настройки панели → Telegram Bot** (*Panel Settings → Telegram Bot*):
     * включите тумблер **Telegram Bot**;
     * вставьте **Bot Token** и **Chat ID**;
     * включите **Резервное копирование базы данных** (*Database Backup*) и задайте расписание (например, `@daily` или каждые 24 ч);
     * нажмите **Сохранить** → **Перезапустить панель**.
  5. Проверить сразу можно командой `/backup` в чате с ботом — он пришлёт актуальный файл `x-ui.db`.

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
│   ├── relay.sh            # Режим Relay: L4 TCP/UDP проброс через Nginx Stream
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
