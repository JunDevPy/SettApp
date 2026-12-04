#!/usr/bin/env bash
# ============================================================
# settings-install-apps.sh v2.1 — установка пакетов по профилю
#
#   sudo ./settings-install-apps.sh --profile server-1c --print-profile
#   sudo ./settings-install-apps.sh --profile server-1c --dry-run
#   sudo ./settings-install-apps.sh --profile server-1c
#   sudo ./settings-install-apps.sh --profile balanced-home-desktop --browser chromium
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

CLI_PROFILE=""; O_LISTS=""; O_HANDLERS=""; O_BROWSER=""
SKIP_BROWSER=0; NO_HANDLERS=0; PRINT_ONLY=0; ALLOW_REMOTE_SCRIPTS=0
TEMP_DIR=""
FAILED_HANDLERS=""
EXPRESS_VERSION="${EXPRESS_VERSION:-3.78.62}"

usage() {
  cat <<'EOF'
settings-install-apps.sh — установка пакетов и приложений по профилю.

  --profile <имя>          server-1c | balanced-home-desktop | ...
  --config <файл>          альтернативный profile.conf
  --lists "base server-base"   переопределить списки пакетов
  --handlers "keepassxc vlc"   переопределить обработчики приложений
  --no-handlers            только пакеты, без приложений
  --browser <имя>          chromium | librewolf | brave | atom | sputnik | skip
  --skip-browser           пропустить браузер
  --allow-remote-scripts   разрешить выполнение скачанных setup-скриптов (RDM)
  --print-profile          показать план и список пакетов
  --dry-run                показать действия, ничего не менять
  --yes                    без подтверждения

Обработчики: keepassxc obsidian mpv vlc telegram browser megasync rdm express
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) shift; CLI_PROFILE="${1:-}" ;;
    --config) shift; SC_PROFILE_FILE="${1:-$SC_PROFILE_FILE}" ;;
    --lists) shift; O_LISTS="${1:-}" ;;
    --handlers) shift; O_HANDLERS="${1:-}" ;;
    --no-handlers) NO_HANDLERS=1 ;;
    --browser) shift; O_BROWSER="${1:-}" ;;
    --skip-browser) SKIP_BROWSER=1 ;;
    --allow-remote-scripts) ALLOW_REMOTE_SCRIPTS=1 ;;
    --print-profile) PRINT_ONLY=1 ;;
    --dry-run) SC_DRY_RUN=1 ;;
    --yes) SC_ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) sc_die "Неизвестная опция: $1 (--help)" ;;
  esac
  shift
done

cleanup() {
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then rm -rf "$TEMP_DIR"; fi
}
trap cleanup EXIT
trap 'sc_warn "Ошибка на строке $LINENO"' ERR

sc_resolve_profile "$CLI_PROFILE"
if [[ -n "$O_LISTS" ]]; then PKG_LISTS="$O_LISTS"; fi
if [[ -n "$O_HANDLERS" ]]; then APP_HANDLERS="$O_HANDLERS"; fi
if (( NO_HANDLERS )); then APP_HANDLERS=""; fi
if [[ -n "$O_BROWSER" ]]; then CHOSEN_BROWSER="$O_BROWSER"; else CHOSEN_BROWSER=""; fi

sc_normalize_choice INSTALL_RECOMMENDS
if [[ "$INSTALL_RECOMMENDS" == auto ]]; then INSTALL_RECOMMENDS=no; fi

# Lean-установка только для серверных профилей.
if [[ "$INSTALL_RECOMMENDS" != yes && "$BOOT_TARGET" == multi-user ]]; then
  SC_APT_OPTS+=(--no-install-recommends)
  RECOMMENDS_MODE="БЕЗ recommends (lean, серверный режим)"
else
  RECOMMENDS_MODE="С recommends (обычный режим apt)"
fi

browser_plan() {
  if [[ " $APP_HANDLERS " != *" browser "* ]]; then
    printf '<не применяется>'
  elif (( SKIP_BROWSER )); then
    printf 'skip'
  else
    printf '%s' "${CHOSEN_BROWSER:-<спросить>}"
  fi
}

sc_load_package_lists "$PKG_LISTS"

print_plan() {
  sc_print_profile
  cat <<EOF
Установка пакетов:   ${#SC_PACKAGES[@]} шт.
Рекомендации apt:    $RECOMMENDS_MODE
Обработчики:         ${APP_HANDLERS:-<нет — серверный профиль>}
Браузер:             $(browser_plan)
============================================================
EOF
}
print_plan
if (( PRINT_ONLY )); then
  printf '%s\n' "${SC_PACKAGES[@]}"
  exit 0
fi

sc_require_root
sc_init_log settings-install-apps
sc_confirm "Установить пакеты профиля '$PROFILE' на хосте '$(hostname -s)'?"
sc_init_backup settings-install-apps
TEMP_DIR="$(mktemp -d)"

# ------------------------------------------------------------
# Хелперы установки
# ------------------------------------------------------------
install_deb() {
  local f="$1"
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: apt-get install $f"; return 0; fi
  if [[ ! -f "$f" ]]; then sc_warn "Файл не найден: $f"; return 1; fi
  sc_log "Установка .deb: $(basename "$f")"
  # apt сам разрешает зависимости — в отличие от dpkg -i
  if apt-get install "${SC_APT_OPTS[@]}" "$f"; then return 0; fi
  sc_warn "Не удалось установить $(basename "$f")"
  return 1
}

download_file() {
  local url="$1" out="$2"
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: download $url"; return 0; fi
  sc_log "Скачивание: $url"
  if ! curl -fL --max-time 300 --retry 2 -o "$out" "$url"; then
    sc_warn "Скачивание не удалось: $url"
    return 1
  fi
  if [[ ! -s "$out" ]]; then sc_warn "Получен пустой файл: $out"; return 1; fi
}

# Возвращает URL первого .deb, подходящего под regex, или ошибку.
github_latest_deb() {
  local repo="$1" pattern="$2" json url
  json="$(curl -fsSL --max-time 30 "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null || true)"
  if [[ -z "$json" ]]; then
    sc_warn "GitHub API недоступен или лимит запросов: $repo"
    return 1
  fi
  url="$(printf '%s' "$json" \
        | jq -r --arg re "$pattern" '.assets[]? | select(.name|test($re)) | .browser_download_url' 2>/dev/null \
        | head -n1)"
  if [[ -z "$url" || "$url" == "null" ]]; then
    sc_warn "В релизе $repo не найден .deb по шаблону '$pattern'"
    return 1
  fi
  printf '%s' "$url"
}

# ------------------------------------------------------------
# Обработчики приложений
# ------------------------------------------------------------
h_keepassxc() {
  sc_apt_install keepassxc
  sc_log "KeePassXC: $(sc_pkg_version keepassxc)"
}

h_obsidian() {
  if sc_pkg_installed obsidian; then sc_log "Obsidian уже установлен"; return 0; fi
  local url
  if ! url="$(github_latest_deb obsidianmd/obsidian-releases 'obsidian_.*_amd64\.deb$')"; then
    sc_warn "Obsidian пропущен. Вручную: https://obsidian.md/download"
    return 1
  fi
  if download_file "$url" "$TEMP_DIR/obsidian.deb"; then
    install_deb "$TEMP_DIR/obsidian.deb"
  fi
}

h_mpv()      { sc_apt_install mpv '?mpv-mpris'; }
h_vlc()      { sc_apt_install vlc '?vlc-plugin-base' '?vlc-plugin-access-extra' '?vlc-plugin-notify' '?vlc-plugin-skins2'; }
h_telegram() { sc_apt_install telegram-desktop; }

h_browser() {
  if (( SKIP_BROWSER )); then sc_log "Браузер пропущен (--skip-browser)"; return 0; fi
  local choice="$CHOSEN_BROWSER"
  if [[ -z "$choice" ]] && (( ! SC_ASSUME_YES )) && [[ -t 0 ]]; then
    cat <<'EOF'
Выбор браузера:
  1) chromium   — чистый Chromium
  2) librewolf  — форк Firefox с фокусом на приватность
  3) brave      — блокировка трекеров
  4) atom       — Атом (требует ручной установки)
  5) sputnik    — Спутник (требует ручной установки)
  6) skip
EOF
    local ans
    read -rp "Выберите [1]: " ans || ans=1
    case "$ans" in
      1|chromium) choice=chromium ;;
      2|librewolf) choice=librewolf ;;
      3|brave) choice=brave ;;
      4|atom) choice=atom ;;
      5|sputnik) choice=sputnik ;;
      6|skip) choice=skip ;;
      *) choice=chromium ;;
    esac
  fi
  choice="${choice:-chromium}"
  case "$choice" in
    chromium)  sc_apt_install chromium '?chromium-l10n' ;;
    librewolf) sc_apt_install '?librewolf' ;;
    brave)
      sc_apt_install curl gnupg
      if (( SC_DRY_RUN )); then sc_log "DRY-RUN: подключить репозиторий Brave"; return 0; fi
      local kr=/usr/share/keyrings/brave-browser-archive-keyring.gpg
      if curl -fsSLo "$kr" https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg; then
        sc_write_file /etc/apt/sources.list.d/brave-browser-release.list 644 <<EOF
deb [signed-by=$kr] https://brave-browser-apt-release.s3.brave.com/ stable main
EOF
        sc_apt_update
        sc_apt_install brave-browser
      else
        sc_warn "Не удалось скачать ключ репозитория Brave"
        return 1
      fi
      ;;
    atom)    sc_warn "Атом: скачайте .deb вручную — https://atombrowser.ru/" ;;
    sputnik) sc_warn "Спутник: скачайте .deb вручную — https://browser-sputnik.ru/" ;;
    skip)    sc_log "Браузер пропущен" ;;
    *)       sc_warn "Неизвестный браузер: $choice"; return 1 ;;
  esac
}

h_megasync() {
  if sc_pkg_installed megasync; then sc_log "MEGA уже установлена"; return 0; fi
  if sc_pkg_available megasync; then
    sc_apt_install megasync
    return 0
  fi
  sc_warn "megasync отсутствует в репозиториях Debian 13."
  sc_warn "Официальный репозиторий MEGA собран под Debian 12 и тянет Qt5-QML,"
  sc_warn "которых в trixie может не быть. Чужой репозиторий НЕ подключаю."
  sc_warn "Для сервера используйте megacmd, для десктопа — https://mega.io/desktop"
  return 1
}

h_rdm() {
  if sc_pkg_installed remotedesktopmanager; then sc_log "RDM уже установлен"; return 0; fi
  local s="$TEMP_DIR/rdm-setup.deb.sh"
  if ! download_file "https://dl.cloudsmith.io/public/devolutions/rdm/setup.deb.sh" "$s"; then
    sc_warn "RDM: setup-скрипт не скачан. Вручную: https://devolutions.net/remote-desktop-manager/"
    return 1
  fi
  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: setup-скрипт RDM был бы скачан для инспекции"
    return 0
  fi
  if (( ! ALLOW_REMOTE_SCRIPTS )); then
    sc_warn "Скачан setup-скрипт RDM. Он выполняется от root и подключает сторонний репозиторий."
    if [[ -f "$s" ]]; then
      cp -a "$s" /tmp/rdm-setup.deb.sh 2>/dev/null || true
      sc_warn "Копия для инспекции: /tmp/rdm-setup.deb.sh"
    fi
    sc_warn "Проверьте его и запустите с --allow-remote-scripts, если доверяете."
    return 1
  fi
  if bash "$s"; then
    sc_apt_update
    sc_apt_install remotedesktopmanager
  else
    sc_warn "setup-скрипт RDM завершился с ошибкой"
    return 1
  fi
}

h_express() {
  if sc_pkg_installed express; then sc_log "Express уже установлен"; return 0; fi
  local url="https://static.express.ms/desktop/${EXPRESS_VERSION}/linux/x64/express-${EXPRESS_VERSION}-linux-amd64.deb"
  sc_warn "Express: версия зафиксирована ($EXPRESS_VERSION), ссылка может устареть."
  sc_warn "Переопределить: EXPRESS_VERSION=<версия> sudo -E ./settings-install-apps.sh ..."
  if download_file "$url" "$TEMP_DIR/express.deb"; then
    install_deb "$TEMP_DIR/express.deb"
  else
    sc_warn "Вручную: https://express.ms/download/"
    return 1
  fi
}

run_handler() {
  case "$1" in
    keepassxc) h_keepassxc ;;
    obsidian)  h_obsidian ;;
    mpv)       h_mpv ;;
    vlc)       h_vlc ;;
    telegram)  h_telegram ;;
    browser)   h_browser ;;
    megasync)  h_megasync ;;
    rdm)       h_rdm ;;
    express)   h_express ;;
    *) sc_warn "Неизвестный обработчик: $1"; return 0 ;;
  esac
}

# ------------------------------------------------------------
# Основной поток
# ------------------------------------------------------------
sc_section "Обновление списков пакетов"
if [[ "$ENABLE_MSFONTS" == yes ]] && ! sc_pkg_available ttf-mscorefonts-installer; then
  sc_log "Шрифты MS требуют компонент contrib"
  sc_apt_enable_components contrib
fi
sc_apt_update

sc_section "Пакеты профиля ($PKG_LISTS)"
sc_apt_install "${SC_PACKAGES[@]}"

if [[ -z "$(sc_trim "$APP_HANDLERS")" ]]; then
  sc_section "Приложения"
  sc_log "Профиль '$PROFILE' не предполагает установку приложений — пропуск"
else
  for h in $APP_HANDLERS; do
    sc_section "Приложение: $h"
    # Вызов в условии отключает set -e внутри обработчика:
    # падение одного приложения не обрывает установку остальных.
    if ! run_handler "$h"; then
      sc_warn "Обработчик '$h' завершился с ошибкой — продолжаю"
      FAILED_HANDLERS+=" $h"
    fi
  done
fi

if (( ! SC_DRY_RUN )) && sc_pkg_installed fontconfig; then
  fc-cache -f >/dev/null 2>&1 || true
fi

sc_section "Итог"
cat <<EOF
Профиль:            $PROFILE
Хост:               $(hostname -s)
Пакетов обработано: ${#SC_PACKAGES[@]}
Рекомендации apt:   $RECOMMENDS_MODE
Лог:                ${SC_LOG_FILE:-<нет>}
Бэкапы:             ${SC_BACKUP_DIR:-<нет>}
Проблемные обработчики:${FAILED_HANDLERS:- <нет>}
Предупреждений:     $SC_WARNINGS
EOF

if sc_pkg_installed cockpit; then
  cat <<'EOF'

Cockpit установлен, но ещё НЕ настроен:
  - слушает 0.0.0.0:9090 с самоподписанным сертификатом
  - доступ ограничен UFW только из LAN (правило добавил hardening)
Конфигурация (bind на LAN-адрес, TLS, запрет root) — следующий этап.
EOF
fi

if [[ "$BOOT_TARGET" == multi-user ]]; then
  cat <<'EOF'

Профиль серверный: приложения с GUI не устанавливались.
Графика остаётся аварийным режимом:
  sudo systemctl isolate graphical.target
EOF
fi
