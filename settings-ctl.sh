#!/usr/bin/env bash
# ============================================================
# settings-ctl.sh v1.0 — единая точка входа в комплект настройки
#
#   ./settings-ctl.sh help
#   ./settings-ctl.sh status
#   sudo ./settings-ctl.sh doctor
#   sudo ./settings-ctl.sh up --profile server-1c --dry-run
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

CTL_VERSION="1.0"
CMD=""
ARG_PROFILE=""
FORCE=0
EXTRA_ARGS=()

SCRIPTS=(
  settings-common.sh
  settings-selftest.sh
  settings-profile-collector.sh
  settings-security-wizard.sh
  settings-luks-remote-unlock.sh
  settings-hardening.sh
  settings-install-apps.sh
  settings-server-tools.sh
)

usage() {
  cat <<'EOF'
settings-ctl.sh — контроллер комплекта настройки Debian 13.

ИСПОЛЬЗОВАНИЕ
  ./settings-ctl.sh <команда> [--profile ИМЯ] [--dry-run] [--yes] [--force]

ИНФОРМАЦИЯ (root не нужен)
  help                 эта справка
  version              версии скриптов
  profiles             список доступных профилей с описанием
  status               краткая сводка по системе
  plan   --profile X   показать планы hardening / apps / tools

ПРОВЕРКА
  doctor               синтаксис всех скриптов + selftest + наличие файлов

ПОШАГОВО (порядок важен)
  collect              собрать факты            -> system-facts.env
  luks                 настроить разблокировку LUKS по SSH
  luks-verify          только проверить initramfs
  wizard --profile X   записать решения         -> profile.conf
  harden --profile X   применить безопасность и режим сервера
  apps   --profile X   установить пакеты профиля
  tools  --profile X   Cockpit + аварийная графика
  finalize --profile X закрыть СТАРЫЙ порт SSH (после проверки нового!)

ВСЁ СРАЗУ
  up --profile X       collect -> wizard -> harden -> apps -> tools
                       finalize НЕ выполняется автоматически

ФЛАГИ
  --profile ИМЯ        целевой профиль
  --dry-run            ничего не менять, показать действия
  --yes                без вопросов
  --force              обойти блокировку LUKS в up

ТИПОВОЙ ПОРЯДОК ДЛЯ СЕРВЕРА
  tmux new -s setup
  sudo ./settings-ctl.sh doctor
  sudo ./settings-ctl.sh collect
  sudo ./settings-ctl.sh luks-verify          # или luks, если не настроено
  sudo ./settings-ctl.sh up --profile server-1c --dry-run
  sudo ./settings-ctl.sh up --profile server-1c
  # проверить вход на НОВЫЙ порт в отдельной сессии, не закрывая текущую
  sudo ./settings-ctl.sh finalize --profile server-1c

БЕЗОПАСНОСТЬ
  - profile server-1c переводит машину в multi-user, маскирует сон,
    включает UFW deny incoming. НЕ применяйте его на рабочем ПК.
  - finalize требует подтверждения, что вход на новый порт проверен.
  - все изменения пишутся в /var/log/settings и /var/backups/settings.
EOF
}

# ---------- разбор аргументов ----------
if [[ $# -eq 0 ]]; then usage; exit 0; fi
CMD="$1"; shift
while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) shift; ARG_PROFILE="${1:-}" ;;
    --dry-run) SC_DRY_RUN=1 ;;
    --yes) SC_ASSUME_YES=1 ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) EXTRA_ARGS+=("$1") ;;
  esac
  shift
done

invoke() {
  local f="$SCRIPT_DIR/$1"; shift
  [[ -f "$f" ]] || sc_die "Не найден скрипт: $f"
  sc_log "→ $(basename "$f") $*"
  bash "$f" "$@"
}

need_profile() {
  if [[ -z "$ARG_PROFILE" ]]; then
    sc_die "Команда '$CMD' требует --profile ИМЯ. Список: $0 profiles"
  fi
}

gflags() {
  if (( SC_DRY_RUN )); then printf '%s\n' '--dry-run'; fi
  if (( SC_ASSUME_YES )); then printf '%s\n' '--yes'; fi
}

luks_present() { lsblk -o FSTYPE 2>/dev/null | grep -q crypto_LUKS; }
gui_active() {
  pgrep -x plasmashell >/dev/null 2>&1 || pgrep -x gnome-shell >/dev/null 2>&1
}

# ---------- информационные команды ----------
cmd_version() {
  printf '%-34s %s\n' "settings-ctl.sh" "$CTL_VERSION"
  local f v
  for f in "${SCRIPTS[@]}"; do
    if [[ ! -f "$SCRIPT_DIR/$f" ]]; then
      printf '%-34s ОТСУТСТВУЕТ\n' "$f"
      continue
    fi
    v="$(grep -m1 -oE '(^|[A-Z_])VERSION="[0-9.]+"' "$SCRIPT_DIR/$f" 2>/dev/null \
         | grep -oE '[0-9]+\.[0-9]+' | head -n1 || true)"
    if [[ -z "$v" ]]; then
      v="$(grep -m1 -oE '^#.*[[:space:]]v[0-9]+\.[0-9]+' "$SCRIPT_DIR/$f" 2>/dev/null \
           | grep -oE 'v[0-9]+\.[0-9]+' | head -n1 | tr -d 'v' || true)"
    fi
    printf '%-34s %s\n' "$f" "${v:-—}"
  done
}

cmd_profiles() {
  echo "Доступные профили ($SC_PROFILES_DIR):"
  local f n d
  for f in "$SC_PROFILES_DIR"/*.conf; do
    if [[ ! -f "$f" ]]; then continue; fi
    n="$(basename "$f" .conf)"
    d="$(sc_conf_get "$f" PROFILE_DESC)"
    printf '  %-26s %s\n' "$n" "${d:-—}"
  done
  echo ""
  echo "Списки пакетов ($SC_PACKAGES_DIR):"
  for f in "$SC_PACKAGES_DIR"/*.list; do
    if [[ ! -f "$f" ]]; then continue; fi
    printf '  %-26s %s строк\n' "$(basename "$f" .list)" "$(grep -cvE '^[[:space:]]*(#|$)' "$f" 2>/dev/null || echo 0)"
  done
}

cmd_status() {
  local p target sshports luks dropbear
  p="$(sc_conf_get "$SC_PROFILE_FILE" PROFILE 2>/dev/null || true)"
  target="$(systemctl get-default 2>/dev/null || echo '?')"
  sshports="$(ss -tlnH 2>/dev/null | awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ')"
  luks=no; if luks_present; then luks=yes; fi
  dropbear=no; if sc_pkg_installed dropbear-initramfs; then dropbear=yes; fi

  cat <<EOF
============================================================
Хост:            $(hostname -s)
OS:              $(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-?}")
Ядро:            $(uname -r)
Профиль в conf:  ${p:-<не задан>}
default.target:  $target
------------------------------------------------------------
LUKS:            $luks        dropbear-initramfs: $dropbear
Слушают порты:   ${sshports:-<нет>}
SSH-ключи у:     $(sc_ssh_users_with_keys | tr '\n' ' ')
SSH активен:     $(if sc_service_active ssh || sc_service_active sshd; then echo yes; else echo no; fi)
UFW активен:     $(if sc_service_active ufw; then echo yes; else echo no; fi)
fail2ban:        $(if sc_service_active fail2ban; then echo yes; else echo no; fi)
Cockpit:         $(if sc_service_active cockpit.socket; then echo active; else echo inactive; fi)
VNC unit:        $(if sc_service_exists vncserver@1.service; then echo exists; else echo no; fi)
Графика сейчас:  $(if gui_active; then echo yes; else echo no; fi)
============================================================
EOF
  if [[ "$luks" == yes && "$dropbear" == no ]] && ! gui_active; then
    sc_warn "LUKS без dropbear и без графики — перезагрузка заблокирует машину."
  fi
}

cmd_doctor() {
  local f rc=0
  sc_section "Синтаксис"
  for f in "${SCRIPTS[@]}" "$SCRIPT_DIR/settings-ctl.sh"; do
    if [[ ! -f "$f" ]]; then
      printf '  [FAIL] отсутствует %s\n' "$(basename "$f")"; rc=1; continue
    fi
    if bash -n "$f" 2>/dev/null; then
      printf '  [OK]   %s\n' "$(basename "$f")"
    else
      printf '  [FAIL] синтаксис %s\n' "$(basename "$f")"; rc=1
    fi
  done
  sc_section "Каталоги данных"
  local n
  n="$(ls -1 "$SC_PROFILES_DIR"/*.conf 2>/dev/null | wc -l)"
  printf '  profiles.d: %s пресетов\n' "$n"
  if (( n == 0 )); then rc=1; fi
  n="$(ls -1 "$SC_PACKAGES_DIR"/*.list 2>/dev/null | wc -l)"
  printf '  packages.d: %s списков\n' "$n"
  if (( n == 0 )); then rc=1; fi
  sc_section "Selftest"
  if [[ -f "$SCRIPT_DIR/settings-selftest.sh" ]]; then
    if bash "$SCRIPT_DIR/settings-selftest.sh"; then :; else rc=1; fi
  else
    sc_warn "settings-selftest.sh отсутствует"; rc=1
  fi
  echo ""
  if (( rc )); then
    echo "ЕСТЬ ПРОБЛЕМЫ — устраните перед применением."
    return 1
  fi
  echo "Комплект готов к работе."
}

cmd_plan() {
  need_profile
  invoke settings-hardening.sh --profile "$ARG_PROFILE" --print-profile
  invoke settings-install-apps.sh --profile "$ARG_PROFILE" --print-profile
  invoke settings-server-tools.sh --profile "$ARG_PROFILE" --print-profile
}

# ---------- пошаговые команды ----------
cmd_collect() {
  local -a a=(--auto)
  if [[ -n "$ARG_PROFILE" ]]; then a+=(--profile "$ARG_PROFILE"); fi
  invoke settings-profile-collector.sh "${a[@]}"
}

cmd_luks() {
  local -a a=()
  while IFS= read -r x; do a+=("$x"); done < <(gflags)
  if [[ -n "$ARG_PROFILE" ]]; then a+=(--profile "$ARG_PROFILE"); fi
  invoke settings-luks-remote-unlock.sh "${a[@]}" "${EXTRA_ARGS[@]}"
}

cmd_luks_verify() {
  invoke settings-luks-remote-unlock.sh --verify-only
}

cmd_wizard() {
  need_profile
  local -a a=(--profile "$ARG_PROFILE" --no-apply)
  if (( SC_DRY_RUN )); then a+=(--print); fi
  if (( SC_ASSUME_YES )); then a+=(--yes); fi
  if [[ -r "$SCRIPT_DIR/system-facts.env" ]]; then a+=(--facts "$SCRIPT_DIR/system-facts.env"); fi
  invoke settings-security-wizard.sh "${a[@]}" "${EXTRA_ARGS[@]}"
}

cmd_harden() {
  need_profile
  local -a a=(--profile "$ARG_PROFILE")
  while IFS= read -r x; do a+=("$x"); done < <(gflags)
  invoke settings-hardening.sh "${a[@]}" "${EXTRA_ARGS[@]}"
}

cmd_apps() {
  need_profile
  local -a a=(--profile "$ARG_PROFILE")
  while IFS= read -r x; do a+=("$x"); done < <(gflags)
  invoke settings-install-apps.sh "${a[@]}" "${EXTRA_ARGS[@]}"
}

cmd_tools() {
  need_profile
  local -a a=(--profile "$ARG_PROFILE")
  while IFS= read -r x; do a+=("$x"); done < <(gflags)
  invoke settings-server-tools.sh "${a[@]}" "${EXTRA_ARGS[@]}"
}

cmd_finalize() {
  need_profile
  if (( SC_DRY_RUN )); then
    invoke settings-hardening.sh --profile "$ARG_PROFILE" --finalize-ssh-port --dry-run
    return 0
  fi
  sc_warn "Финализация закроет СТАРЫЙ порт SSH. Текущая сессия уцелеет, новые подключения на старый порт — нет."
  if (( ! SC_ASSUME_YES )); then
    local a
    read -rp "Вы успешно вошли на НОВЫЙ порт в отдельной сессии? [y/N] " a
    if [[ ! "$a" =~ ^[Yy]$ ]]; then
      sc_die "Отменено. Сначала проверьте вход на новый порт."
    fi
  fi
  invoke settings-hardening.sh --profile "$ARG_PROFILE" --finalize-ssh-port --yes
}

cmd_up() {
  need_profile
  sc_section "Полный цикл для профиля '$ARG_PROFILE' на хосте '$(hostname -s)'"

  if luks_present && ! sc_pkg_installed dropbear-initramfs; then
    if gui_active; then
      sc_log "LUKS без dropbear, но графика активна — пароль вводится локально."
    else
      sc_warn "LUKS есть, dropbear-initramfs нет, графики нет."
      if (( ! FORCE )); then
        sc_die "Сначала: $0 luks. Обход: --force"
      fi
    fi
  fi

  sc_confirm "Выполнить полный цикл?"

  cmd_collect
  cmd_wizard
  cmd_harden
  cmd_apps
  if [[ "$ARG_PROFILE" == server-1c ]]; then
    cmd_tools
  fi

  sc_section "Цикл завершён"
  cat <<EOF
Профиль: $ARG_PROFILE
Хост:    $(hostname -s)

Осталось вручную:
  1. НЕ закрывая текущую сессию, проверить вход на новый порт SSH.
  2. Затем: sudo $0 finalize --profile $ARG_PROFILE
EOF
  if [[ "$ARG_PROFILE" == server-1c ]]; then
    cat <<EOF
  3. Проверить Cockpit и аварийную графику (см. вывод tools).
  4. Перезагрузиться и проверить разблокировку LUKS, если она настроена.
EOF
  fi
}

case "$CMD" in
  help|-h|--help) usage ;;
  version) cmd_version ;;
  profiles) cmd_profiles ;;
  status) cmd_status ;;
  doctor) cmd_doctor ;;
  plan) cmd_plan ;;
  collect) cmd_collect ;;
  luks) cmd_luks ;;
  luks-verify) cmd_luks_verify ;;
  wizard) cmd_wizard ;;
  harden) cmd_harden ;;
  apps) cmd_apps ;;
  tools) cmd_tools ;;
  finalize) cmd_finalize ;;
  up) cmd_up ;;
  *) sc_die "Неизвестная команда: $CMD. Справка: $0 help" ;;
esac
