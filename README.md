# SettApp

Профильный комплект скриптов для настройки и усиления безопасности **Debian 13** — от чистого нетинста до готового к работе сервера. Изначально создан для развёртывания **сервера 1С** на ноутбуке со сломанным экраном и настройки его **полностью по SSH**.

[![Debian](https://img.shields.io/badge/Debian-13%20(trixie)-A81D33?logo=debian)](https://www.debian.org)
[![Bash](https://img.shields.io/badge/Bash-5.x-4EAA25?logo=gnubash)](https://www.gnu.org/software/bash/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

## Что это

Единый контроллер `settings-ctl.sh` и набор скриптов, которые настраивают Debian 13 по **профилям**. Каждый профиль — это файл с решениями, каждый список пакетов — данные, а не хардкод. Всё проверяется на «сухом прогоне», все изменения логируются и бэкапятся.

## Возможности

- 🔐 **Удалённая разблокировка LUKS по SSH** из `initramfs` (dropbear) — сервер с шифрованием перезагружается без локального ввода пароля.
- 🛡️ **Профильное усиление**: `ufw`, `fail2ban`, `apparmor`, `auditd`, `sysctl`, `limits`, `unattended-upgrades`, безопасный `sshd`.
- 📦 **Установка пакетов по профилю** с учётом доступности в репозиториях.
- 🖥️ **Cockpit** (веб-админка, только из локальной сети) и **аварийная графика** через VNC по туннелю.
- 🧯 **Безопасная смена порта SSH** с сохранением старого до проверки.
- 🛟 **Страховки**: откат из бэкапов, проверка `initramfs`, предупреждение перед блокирующими действиями.

## Быстрый старт

```bash
git clone https://github.com/<ваш-аккаунт>/SettApp.git
cd deb1c-forge
chmod +x *.sh

./settings-ctl.sh help                       # справка
sudo ./settings-ctl.sh doctor                # проверка комплекта
sudo ./settings-ctl.sh collect               # сбор фактов о системе
sudo ./settings-ctl.sh up --profile server-1c --dry-run   # план без изменений
sudo ./settings-ctl.sh up --profile server-1c             # применение
```

| Профиль | Назначение |
|---|---|
| server-1c | Сервер 1С: multi-user, только LAN, подготовка ОС под платформу |
| remote-admin | Машина с удалённым доступом по SSH |
| balanced-home-desktop | Домашний ПК |
| laptop-mobile | Ноутбук, сети вне дома |
| developer-containers | Docker / Podman / libvirt |
| media-kiosk | Медиацентр / ТВ |
| gaming-compat | Игры, максимальная совместимость |
| strict-security | Строгий режим |
|---|---|

## Структура

```text
SettApp/
├── settings-ctl.sh                 # единая точка входа
├── settings-common.sh              # общая библиотека
├── settings-selftest.sh            # тесты фундамента
├── settings-profile-collector.sh   # сбор фактов
├── settings-security-wizard.sh     # решения -> profile.conf
├── settings-luks-remote-unlock.sh  # удалённая разблокировка LUKS
├── settings-hardening.sh           # усиление безопасности
├── settings-install-apps.sh        # установка пакетов
├── settings-server-tools.sh        # Cockpit + аварийная графика
├── profiles.d/                     # пресеты профилей
├── packages.d/                     # списки пакетов
├── README.md
├── README_FULL.md                  # полное описание
└── LICENSE
```

## Важно

    Комплект готовит операционную систему под 1С. Сама платформа 1С и СУБД не устанавливаются — на момент публикации нет лицензий; это отдельный ручной этап (см. README_FULL.md, раздел «Этап 5»).
    Все действия выполняются с бэкапами в /var/backups/settings и логами в /var/log/settings.
    Перед применением на боевой машине читайте README_FULL.md.

## Требования

    ОС: Debian 13 (trixie), amd64.
    Права: root для применения (sudo).
    Пакеты базово: bash, coreutils, grep, sed, awk, iproute2, apt.
    Для удалённой разблокировки: активный проводной интерфейс и ключи в authorized_keys.

## Лицензия
'MIT'
