# settapp — профильная настройка Debian 13

**settapp** — комплект bash-скриптов для профильной настройки Debian 13:
рабочие станции, ноутбуки и headless-серверы. Основной целевой сценарий —
сервер на ноутбуке/ПК с удалённым доступом, LUKS и разблокировкой по SSH.

> [!WARNING]
> Комплект изменяет сетевые настройки, фаервол, SSH, режим загрузки и
> автообновления. Всегда начинайте с `--dry-run` и держите открытой
> резервную SSH-сессию. Для headless-машины держите HDMI-монитор под рукой.

## Что умеет

- Профили как данные: `profiles.d/*.conf`, списки пакетов `packages.d/*.list`.
- Единая библиотека: логирование, бэкапы, dry-run, guard-rails.
- Сбор фактов о системе и мастер решений.
- Удалённая разблокировка LUKS через `dropbear-initramfs`.
- Безопасная смена SSH-порта: старый и новый порты живут одновременно,
  старый закрывается только после проверки нового.
- UFW, fail2ban, AppArmor, auditd, sysctl, лимиты, unattended-upgrades.
- Перевод сервера в `multi-user.target` без удаления KDE.
- Cockpit и аварийная графика XFCE + TigerVNC через SSH-туннель.
- Контроллер `settings-ctl.sh`: справка, статус, doctor, plan, up, finalize.

## Что НЕ делает

- Не устанавливает платформу 1С и PostgreSQL.
- Профиль `server-1c` готовит ОС под 1С, но этап установки СУБД и 1С
  пропущен: нет лицензий и дистрибутивов для проверки.
- Не трогает GRUB по умолчанию.
- Не открывает порты 1С/СУБД.

## Быстрый старт

```bash
git clone https://github.com/<your-user>/settapp-debian.git settapp
cd settapp
chmod +x *.sh

./settings-ctl.sh help
./settings-ctl.sh profiles
./settings-ctl.sh status
sudo ./settings-ctl.sh doctor
```

## Типовой порядок для сервера

```bash
tmux new -s setup

sudo ./settings-ctl.sh doctor
sudo ./settings-ctl.sh collect

# Если LUKS и headless: сначала разблокировка по SSH
sudo ./settings-ctl.sh luks --dry-run
sudo ./settings-ctl.sh luks
sudo ./settings-ctl.sh luks-verify

# Решения и план
sudo ./settings-ctl.sh wizard --profile server-1c --no-apply
sudo ./settings-ctl.sh plan --profile server-1c

# Применение
sudo ./settings-ctl.sh up --profile server-1c --dry-run
sudo ./settings-ctl.sh up --profile server-1c

# НЕ закрывая текущую сессию, проверить вход на новый порт SSH
sudo ./settings-ctl.sh finalize --profile server-1c
```

## Порты по умолчанию

| Порт | Назначение |
|---|---|
| `2222` | dropbear в initramfs, разблокировка LUKS |
| `22022` | рабочий SSH сервера |
| `9090` | Cockpit, только из разрешённых сетей |
| `5901` | аварийный VNC, только `127.0.0.1`, через SSH-туннель |
| `1540/1541/1560-1591` | порты 1С — **не открываются**, этап 5 пропущен |
| `5432` | PostgreSQL — **не открывается**, этап 5 пропущен |

## Профили

| Профиль | Назначение |
|---|---|
| `server-1c` | headless-сервер, только LAN, подготовка ОС под 1С |
| `remote-admin` | машина с удалённым доступом по SSH |
| `balanced-home-desktop` | домашний ПК, баланс безопасности и удобства |
| `laptop-mobile` | ноутбук, сети вне дома |
| `developer-containers` | Docker/Podman/libvirt |
| `media-kiosk` | медиацентр / ТВ / публичный режим |
| `gaming-compat` | игры, Wine/Proton, максимальная совместимость |
| `strict-security` | строгий режим, меньше удобств |

## Команды контроллера

| Команда | Действие |
|---|---|
| `help` | справка |
| `version` | версии скриптов |
| `profiles` | профили и списки пакетов |
| `status` | краткая сводка по системе |
| `doctor` | синтаксис, наличие файлов, selftest |
| `plan --profile X` | планы hardening / apps / tools |
| `collect` | факты → `system-facts.env` |
| `luks` | настроить разблокировку LUKS |
| `luks-verify` | проверить initramfs |
| `wizard --profile X` | решения → `/etc/settings-hardening/profile.conf` |
| `harden --profile X` | безопасность и режим сервера |
| `apps --profile X` | пакеты профиля |
| `tools --profile X` | Cockpit + аварийная графика |
| `finalize --profile X` | закрыть старый порт SSH |
| `up --profile X` | collect → wizard → harden → apps → tools |

## Поиск сервера в незнакомой сети

```bash
./settings-find-host.sh
./settings-find-host.sh --port 2222 --cidr 192.168.11.0/24
```

## Документация

- [`README_FULL.md`](README_FULL.md) — полное описание архитектуры и скриптов.
- [`docs/obsidian/Settapp - база знаний.md`](docs/obsidian/Settapp%20-%20база%20знаний.md) — развёрнутая база знаний.
- `.gitignore` — что не должно попасть в репозиторий.

## Безопасность

- `server-1c` не применять на рабочем ПК: он уберёт графику из автозагрузки,
  замаскирует сон и включит UFW deny incoming.
- `finalize` выполнять только после успешного входа на новый порт.
- LUKS + headless без dropbear — риск потерять доступ при перезагрузке.
- Все изменения логируются в `/var/log/settings`, бэкапы в `/var/backups/settings`.

## Статус проверки

- LUKS remote unlock проверен на реальном сервере.
- selftest / doctor / dry-run проверены на рабочей станции Debian 13.
- Полное боевое применение профиля выполнять по runbook из документации.
