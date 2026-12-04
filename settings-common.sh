#!/usr/bin/env bash
# ============================================================
# settings-common.sh — общая библиотека скриптов настройки
# Версия 1.2
#
# Подключение:
#   source "$(dirname "${BASH_SOURCE[0]}")/settings-common.sh"
#
# Библиотека НЕ включает set -e: режим строгости задаёт вызывающий скрипт.
# ============================================================

if [[ -n "${SC_LOADED:-}" ]]; then return 0; fi
SC_LOADED=1
SC_VERSION="1.2"

# Пробел в IFS обязателен: иначе `for x in $LIST` не разбивает список.
IFS=$' \n\t'

SC_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SC_CALLER="$(basename "${0:-unknown}" .sh)"

SC_CONFIG_DIR="${SC_CONFIG_DIR:-/etc/settings-hardening}"
SC_PROFILE_FILE="${SC_PROFILE_FILE:-$SC_CONFIG_DIR/profile.conf}"
SC_PROFILES_DIR="${SC_PROFILES_DIR:-$SC_SCRIPT_DIR/profiles.d}"
SC_PACKAGES_DIR="${SC_PACKAGES_DIR:-$SC_SCRIPT_DIR/packages.d}"
SC_LOG_DIR="${SC_LOG_DIR:-/var/log/settings}"
SC_BACKUP_ROOT="${SC_BACKUP_ROOT:-/var/backups/settings}"

SC_DRY_RUN=0
SC_ASSUME_YES=0
SC_LOG_FILE=""
SC_BACKUP_DIR=""
SC_WARNINGS=0
SC_PACKAGES=()

export DEBIAN_FRONTEND=noninteractive
export APT_LISTCHANGES_FRONTEND=none
export UCF_FORCE_CONFFOLD=1
# Вывод apt/dpkg парсится по английским меткам.
# Без этого на локализованной системе Candidate: -> Кандидат: и всё ломается.
export LC_ALL=C
export LANGUAGE=C
SC_APT_OPTS=(-y -o Dpkg::Options::=--force-confold -o Dpkg::Options::=--force-confdef)

# Канонический набор ключей профиля. Пустое значение в profile.conf
# НЕ перетирает значение пресета.
SC_PROFILE_KEYS=(
  PROFILE_DESC PKG_LISTS APP_HANDLERS
  SSH_MODE SSH_PORT SSH_PASSWORD_AUTH SSH_ALLOW_FROM SSH_ALLOW_USERS SSH_TCP_FORWARDING
  KDE_CONNECT USBGUARD MAC_RANDOM
  AUDITD FIREJAIL LYNIS RKHUNTER
  ALLOW_IP_FORWARD PTRACE_SCOPE SYSRQ
  AUTO_REBOOT APT_UPGRADE_MODE NEEDRESTART_MODE UNATTENDED_BLACKLIST
  BOOT_TARGET LID_ACTION MASK_SLEEP ALLOW_GRUB_EDIT DISABLE_PACKAGEKIT
  COCKPIT COCKPIT_PORT COCKPIT_BIND REMOTE_GUI REMOTE_GUI_PORT
  LOCALE_DEFAULT ENABLE_MSFONTS
  FW_LAN_ONLY FW_PORTS_TCP FW_PORTS_UDP
  SYSCTL_PROFILE LIMITS_PROFILE INSTALL_RECOMMENDS
)

# ------------------------------------------------------------
# Лог, бэкапы, dry-run
# ------------------------------------------------------------
_sc_file() {
  if [[ -n "$SC_LOG_FILE" ]]; then
    printf '%s\n' "$1" >> "$SC_LOG_FILE" 2>/dev/null || true
  fi
}
sc_log()     { local m="[*] $*"; printf '%s\n' "$m"; _sc_file "$m"; }
sc_warn()    { SC_WARNINGS=$((SC_WARNINGS+1)); local m="[!] $*"; printf '%s\n' "$m" >&2; _sc_file "$m"; }
sc_die()     { local m="[FATAL] $*"; printf '%s\n' "$m" >&2; _sc_file "$m"; exit 1; }
sc_section() { sc_log ""; sc_log "=== $* ==="; }

sc_init_log() {
  if [[ $EUID -eq 0 ]]; then
    install -d -m 750 "$SC_LOG_DIR" 2>/dev/null || true
    SC_LOG_FILE="$SC_LOG_DIR/${1:-$SC_CALLER}-$(date +%Y%m%d-%H%M%S).log"
    : > "$SC_LOG_FILE" 2>/dev/null || SC_LOG_FILE=""
  fi
}

sc_init_backup() {
  SC_BACKUP_DIR="$SC_BACKUP_ROOT/${1:-$SC_CALLER}/$(date +%Y%m%d-%H%M%S)"
  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: бэкап-каталог $SC_BACKUP_DIR"
    return 0
  fi
  install -d -m 750 "$SC_BACKUP_DIR"
  sc_log "Резервные копии: $SC_BACKUP_DIR"
}

sc_backup() {
  local f="$1"
  [[ -e "$f" ]] || return 0
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: backup $f"; return 0; fi
  if [[ -z "$SC_BACKUP_DIR" ]]; then sc_init_backup; fi
  cp -a "$f" "$SC_BACKUP_DIR/$(printf '%s' "$f" | tr '/' '_')" || sc_warn "Не скопирован $f"
}

sc_run() {
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: $*"; return 0; fi
  "$@"
}

# Запись конфига из stdin: бэкап, создание каталога, права.
sc_write_file() {
  local dest="$1" mode="${2:-644}" owner="${3:-root:root}" tmp
  tmp="$(mktemp)"
  cat > "$tmp"
  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: запись $dest ($mode)"
    rm -f "$tmp"
    return 0
  fi
  sc_backup "$dest"
  install -d -m 755 "$(dirname "$dest")"
  install -o "${owner%%:*}" -g "${owner##*:}" -m "$mode" "$tmp" "$dest"
  rm -f "$tmp"
  sc_log "Записан: $dest"
}

sc_confirm() {
  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: подтверждение не требуется, изменения не вносятся"
    return 0
  fi
  if (( SC_ASSUME_YES )); then return 0; fi
  [[ -t 0 ]] || sc_die "Нет терминала. Используйте --yes или --dry-run."
  local a
  read -rp "${1:-Применить?} [y/N] " a
  [[ "$a" =~ ^[Yy]$ ]] || sc_die "Отменено пользователем."
}

sc_require_root() {
  [[ $EUID -eq 0 ]] || sc_die "Нужен root: sudo $0"
}

# ------------------------------------------------------------
# Пакеты
# ------------------------------------------------------------
sc_pkg_installed() {
  local st
  st="$(LC_ALL=C LANGUAGE=C dpkg-query -W -f='${Status}' "$1" 2>/dev/null)" || return 1
  [[ "$st" == "install ok installed" ]]
}

sc_pkg_version() {
  LC_ALL=C LANGUAGE=C dpkg-query -W -f='${Version}' "$1" 2>/dev/null || true
}

sc_pkg_available() {
  local out cand
  out="$(LC_ALL=C LANGUAGE=C apt-cache policy "$1" 2>/dev/null)" || return 1
  cand="$(printf '%s\n' "$out" | awk '/^[ \t]*Candidate:/{print $2; exit}')"
  if [[ -n "$cand" ]]; then
    [[ "$cand" != "(none)" ]]
    return
  fi
  # Запасной путь: имена полей control-файла не переводятся никогда.
  LC_ALL=C LANGUAGE=C apt-cache show "$1" 2>/dev/null | grep -q '^Package:'
}

# Префиксы: ?pkg — опциональный (тихо пропустить), !pkg — обязательный (иначе abort)
sc_apt_install() {
  local -a want=() opt=() req=()
  local p mode
  for p in "$@"; do
    mode="normal"
    case "$p" in
      '?'*) mode="optional"; p="${p#\?}" ;;
      '!'*) mode="required"; p="${p#!}" ;;
    esac
    [[ -n "$p" ]] || continue
    if sc_pkg_installed "$p"; then continue; fi
    if sc_pkg_available "$p"; then
      want+=("$p")
    else
      case "$mode" in
        optional) opt+=("$p") ;;
        required) req+=("$p") ;;
        *) sc_warn "Пакет недоступен: $p" ;;
      esac
    fi
  done
  if (( ${#req[@]} )); then sc_die "Обязательные пакеты недоступны: ${req[*]}"; fi
  if (( ${#opt[@]} )); then sc_log "Пропущены опциональные: ${opt[*]}"; fi
  if (( ${#want[@]} == 0 )); then sc_log "Пакеты уже установлены — пропуск"; return 0; fi
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: apt-get install ${want[*]}"; return 0; fi
  sc_log "Установка: ${want[*]}"
  apt-get install "${SC_APT_OPTS[@]}" "${want[@]}"
}

sc_apt_update() { sc_run apt-get update; }

sc_apt_upgrade() {
  local mode="${1:-safe}"
  case "$mode" in
    none) sc_log "Обновление системы отключено профилем" ;;
    full) sc_run apt-get full-upgrade "${SC_APT_OPTS[@]}" ;;
    *)    sc_run apt-get upgrade "${SC_APT_OPTS[@]}" --no-remove ;;
  esac
}

# Добавляет компоненты APT (contrib non-free non-free-firmware).
# Понимает deb822 (.sources) и классический (.list). Идемпотентна.
sc_apt_enable_components() {
  local want=("$@") f tmp changed=0 ng=0
  if [[ ${#want[@]} -eq 0 ]]; then return 0; fi
  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: включить компоненты APT: ${want[*]}"
    return 0
  fi
  if shopt -q nullglob; then ng=1; fi
  shopt -s nullglob
  for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
    if [[ ! -f "$f" ]]; then continue; fi
    tmp="$(mktemp)"
    case "$f" in
      *.sources)
        awk -v want="${want[*]}" '
          BEGIN { n=split(want, w, " ") }
          /^[ \t]*Components:/ {
            line=$0
            for (i=1;i<=n;i++)
              if (line !~ ("[ \t]" w[i] "([ \t]|$)")) line = line " " w[i]
            print line; next
          }
          { print }' "$f" > "$tmp"
        ;;
      *)
        awk -v want="${want[*]}" '
          BEGIN { n=split(want, w, " ") }
          /^[ \t]*deb(-src)?[ \t]/ {
            line=$0
            for (i=1;i<=n;i++)
              if (line !~ ("[ \t]" w[i] "([ \t]|$)")) line = line " " w[i]
            print line; next
          }
          { print }' "$f" > "$tmp"
        ;;
    esac
    if ! cmp -s "$tmp" "$f"; then
      sc_backup "$f"
      install -o root -g root -m 644 "$tmp" "$f"
      changed=1
      sc_log "Обновлён источник: $f"
    fi
    rm -f "$tmp"
  done
  if (( ng == 0 )); then shopt -u nullglob; fi
  if [[ "$changed" -eq 1 ]]; then
    sc_log "Добавлены компоненты: ${want[*]}"
    sc_apt_update
  else
    sc_log "Компоненты уже подключены: ${want[*]}"
  fi
}

# ------------------------------------------------------------
# Сервисы
# ------------------------------------------------------------
sc_service_active()  { systemctl is-active --quiet "$1" 2>/dev/null; }
sc_service_enabled() { systemctl is-enabled --quiet "$1" 2>/dev/null; }
sc_service_exists()  { systemctl cat "$1" >/dev/null 2>&1; }
sc_enable_now()      { sc_run systemctl enable --now "$1"; }
sc_disable_now()     { sc_run systemctl disable --now "$1"; }
sc_mask()            { sc_run systemctl mask "$1"; }

# ------------------------------------------------------------
# Детект системы
# ------------------------------------------------------------
sc_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

sc_is_laptop() {
  if compgen -G '/sys/class/power_supply/BAT*' >/dev/null 2>&1; then return 0; fi
  local ch
  ch="$(hostnamectl --chassis 2>/dev/null || true)"
  [[ "$ch" == "laptop" || "$ch" == "handset" || "$ch" == "convertible" ]]
}

sc_is_vm() {
  local v
  v="$(systemd-detect-virt --vm 2>/dev/null || true)"
  [[ -n "$v" && "$v" != "none" ]]
}

sc_has_kde() {
  if [[ "${XDG_CURRENT_DESKTOP:-}" == *KDE* ]]; then return 0; fi
  if pgrep -x plasmashell >/dev/null 2>&1; then return 0; fi
  sc_pkg_installed plasma-desktop || sc_pkg_installed plasma-workspace
}

sc_has_docker_vm() {
  sc_pkg_installed docker.io || sc_pkg_installed docker-ce || sc_pkg_installed podman || \
  command -v docker >/dev/null 2>&1 || command -v podman >/dev/null 2>&1 || command -v virsh >/dev/null 2>&1
}

# Только обычные пользователи с валидным шеллом — root не считается.
sc_ssh_users_with_keys() {
  local u pw uid gid ge home sh
  while IFS=: read -r u pw uid gid ge home sh; do
    (( uid >= 1000 && uid < 65534 )) || continue
    case "$sh" in */nologin|*/false|"") continue ;; esac
    if [[ -s "$home/.ssh/authorized_keys" ]]; then printf '%s\n' "$u"; fi
  done < /etc/passwd
}

sc_has_nonroot_ssh_keys() { [[ -n "$(sc_ssh_users_with_keys)" ]]; }

# ------------------------------------------------------------
# Сеть и валидация адресов
# ------------------------------------------------------------
sc_default_iface() { ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}'; }
sc_default_gw()    { ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1);exit}}'; }
sc_iface_cidr()    { ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4;exit}'; }
sc_iface_ip()      { local c; c="$(sc_iface_cidr "$1")"; printf '%s' "${c%%/*}"; }

sc_is_ipv4() {
  local s="$1" o
  if [[ ! "$s" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]]; then return 1; fi
  local IFS=.
  for o in $s; do
    if (( 10#$o > 255 )); then return 1; fi
  done
  return 0
}

sc_ip2int() {
  local IFS=. a b c d
  read -r a b c d <<< "$1"
  a="${a:-0}"; b="${b:-0}"; c="${c:-0}"; d="${d:-0}"
  printf '%s' "$(( (10#$a<<24)|(10#$b<<16)|(10#$c<<8)|10#$d ))"
}

sc_mask_int() {
  local p="$1"
  if (( p <= 0 )); then
    printf '0'
  else
    printf '%s' "$(( (0xFFFFFFFF << (32-p)) & 0xFFFFFFFF ))"
  fi
}

# 192.168.1.5/24 -> 192.168.1.0/24
sc_cidr_network() {
  local cidr="$1" ip="${1%%/*}" p="${1##*/}"
  if [[ ! "$p" =~ ^[0-9]+$ ]]; then printf '%s\n' "$cidr"; return 0; fi
  local n m net
  n="$(sc_ip2int "$ip")"; m="$(sc_mask_int "$p")"
  net=$(( n & m ))
  printf '%d.%d.%d.%d/%d\n' \
    $(( (net>>24)&255 )) $(( (net>>16)&255 )) $(( (net>>8)&255 )) $(( net&255 )) "$p"
}

sc_ip_in_cidr() {
  local ip="$1" cidr="$2"
  if [[ "$cidr" != */* ]]; then
    [[ "$ip" == "$cidr" ]]
    return
  fi
  local n m mask
  n="$(sc_ip2int "$ip")"
  m="$(sc_ip2int "${cidr%%/*}")"
  mask="$(sc_mask_int "${cidr##*/}")"
  (( (n & mask) == (m & mask) ))
}

# IP клиента: env -> environ предков (sudo вырезает SSH_*) -> только валидный IPv4
sc_ssh_client_ip() {
  local v="" pid i
  if [[ -n "${SSH_CLIENT:-}" ]]; then
    v="${SSH_CLIENT%% *}"
  elif [[ -n "${SSH_CONNECTION:-}" ]]; then
    v="${SSH_CONNECTION%% *}"
  else
    pid=$PPID
    for i in 1 2 3 4 5; do
      if [[ -r "/proc/$pid/environ" ]]; then
        v="$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null \
             | awk -F= '/^SSH_CONNECTION=/{print $2; exit}' || true)"
        if [[ -n "$v" ]]; then v="${v%% *}"; break; fi
      fi
      pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
      if [[ ! "$pid" =~ ^[0-9]+$ ]] || (( pid <= 1 )); then break; fi
    done
  fi
  if sc_is_ipv4 "$v"; then printf '%s' "$v"; fi
}

# Авторитетный источник: кто реально подключён к портам sshd прямо сейчас
sc_ssh_peer_ips() {
  local p line peer
  for p in "$@"; do
    if [[ ! "$p" =~ ^[0-9]+$ ]]; then continue; fi
    while IFS= read -r line; do
      if [[ -z "$line" ]]; then continue; fi
      peer="$(awk '{print $NF}' <<< "$line")"
      peer="${peer%:*}"
      peer="${peer#[}"
      peer="${peer%]}"
      if sc_is_ipv4 "$peer"; then printf '%s\n' "$peer"; fi
    done < <(ss -tnH state established "( sport = :$p )" 2>/dev/null || true)
  done
}

# ------------------------------------------------------------
# GUARD-RAILS
# ------------------------------------------------------------
# Аргументы: строка портов, строка CIDR (обе через пробел)
sc_guard_ssh_access() {
  local ports="$1" cidrs="$2"
  local client peers all ip c ok
  client="$(sc_ssh_client_ip)"
  peers="$(sc_ssh_peer_ips $ports | sort -u | tr '\n' ' ')"
  all="$(sc_trim "$(printf '%s %s' "$client" "$peers" | tr -s ' ')")"
  if [[ -z "$all" ]]; then
    sc_warn "Активных SSH-соединений не обнаружено (локальный вход?). Проверьте правила UFW вручную."
    return 0
  fi
  sc_log "SSH-клиенты: $all"
  if [[ -z "$(sc_trim "$cidrs")" ]]; then
    sc_log "Guard SSH: ограничение источника не задано — доступ сохранится."
    return 0
  fi
  for ip in $all; do
    ok=0
    for c in $cidrs; do
      if sc_ip_in_cidr "$ip" "$c"; then ok=1; break; fi
    done
    if (( ok == 0 )); then
      sc_die "STOP: SSH-клиент $ip не входит в разрешённые сети ($cidrs).
Правила UFW оборвут доступ к машине. Исправьте SSH_ALLOW_FROM."
    fi
  done
  sc_log "Guard SSH: все клиенты в разрешённых сетях — OK"
}

sc_guard_password_auth() {
  if [[ "$1" == "no" ]] && ! sc_has_nonroot_ssh_keys; then
    sc_die "STOP: парольный вход отключается, но ни у одного обычного пользователя нет ключей.
Добавьте ключ (ssh-copy-id) или оставьте SSH_PASSWORD_AUTH=yes."
  fi
  sc_log "Guard SSH-ключи: OK"
}

sc_guard_mac_random() {
  if [[ "$1" != "yes" ]]; then return 0; fi
  local iface client
  iface="$(sc_default_iface)"
  client="$(sc_ssh_client_ip)"
  if [[ -n "$client" ]]; then
    sc_die "STOP: рандомизация MAC включена, а вы подключены по SSH ($client).
Смена MAC на $iface разорвёт связь и изменит адрес. Для сервера MAC_RANDOM=no."
  fi
  sc_warn "MAC_RANDOM=yes: на сервере это сломает привязку IP. Убедитесь, что это осознанно."
}

# ------------------------------------------------------------
# Профили
# ------------------------------------------------------------
sc_profile_defaults() {
  PROFILE_DESC=""; PKG_LISTS="base"; APP_HANDLERS=""
  SSH_MODE="auto"; SSH_PORT=""; SSH_PASSWORD_AUTH="auto"
  SSH_ALLOW_FROM=""; SSH_ALLOW_USERS=""; SSH_TCP_FORWARDING="no"
  KDE_CONNECT="auto"; USBGUARD="no"; MAC_RANDOM="no"
  AUDITD="yes"; FIREJAIL="yes"; LYNIS="yes"; RKHUNTER="no"
  ALLOW_IP_FORWARD="auto"; PTRACE_SCOPE="1"; SYSRQ="0"
  AUTO_REBOOT="no"; APT_UPGRADE_MODE="safe"; NEEDRESTART_MODE="list"; UNATTENDED_BLACKLIST=""
  BOOT_TARGET="graphical"; LID_ACTION="suspend"; MASK_SLEEP="no"
  ALLOW_GRUB_EDIT="no"; DISABLE_PACKAGEKIT="no"
  COCKPIT="no"; COCKPIT_PORT="9090"; COCKPIT_BIND="lan"
  REMOTE_GUI="no"; REMOTE_GUI_PORT="5901"
  LOCALE_DEFAULT=""; ENABLE_MSFONTS="no"
  FW_LAN_ONLY="yes"; FW_PORTS_TCP=""; FW_PORTS_UDP=""
  SYSCTL_PROFILE="security"; LIMITS_PROFILE=""; INSTALL_RECOMMENDS="no"
}

sc_autodetect_profile() {
  if sc_service_active ssh || sc_service_active sshd; then printf 'remote-admin'; return; fi
  if sc_has_docker_vm; then printf 'developer-containers'; return; fi
  if sc_is_laptop; then printf 'laptop-mobile'; return; fi
  printf 'balanced-home-desktop'
}

sc_conf_is_safe() {
  local f="$1" o m
  o="$(stat -c %u "$f" 2>/dev/null || echo 0)"
  m="$(stat -c %a "$f" 2>/dev/null || echo 000)"
  if [[ "$o" != "0" ]]; then sc_warn "$f принадлежит не root — игнорируется"; return 1; fi
  if [[ "$m" =~ [0-9][0-9][2367]$ ]]; then sc_warn "$f доступен на запись группе/другим — игнорируется"; return 1; fi
  return 0
}

sc_conf_get() {
  local f="$1" k="$2" l sq="'"
  l="$(grep -E "^[[:space:]]*${k}=" "$f" 2>/dev/null | tail -n1 || true)"
  l="${l#*=}"
  l="${l%\"}"; l="${l#\"}"
  l="${l%$sq}"; l="${l#$sq}"
  printf '%s' "$l"
}

sc_find_preset() {
  local n="$1" d
  for d in "$SC_PROFILES_DIR" "$SC_CONFIG_DIR/profiles.d"; do
    if [[ -r "$d/$n.conf" ]]; then printf '%s' "$d/$n.conf"; return 0; fi
  done
}

sc_find_list() {
  local n="$1" d
  for d in "$SC_PACKAGES_DIR" "$SC_CONFIG_DIR/packages.d"; do
    if [[ -r "$d/$n.list" ]]; then printf '%s' "$d/$n.list"; return 0; fi
  done
}

# Порядок: встроенные дефолты -> пресет -> profile.conf (ТОЛЬКО своего профиля)
# CLI-переопределения применяет вызывающий скрипт после этой функции.
sc_resolve_profile() {
  local cli="${1:-}" conf="${2:-$SC_PROFILE_FILE}"
  local conf_profile="" conf_ok=0 preset k

  if [[ -r "$conf" ]] && sc_conf_is_safe "$conf"; then
    conf_ok=1
    conf_profile="$(sc_conf_get "$conf" PROFILE)"
  fi

  PROFILE="${cli:-$conf_profile}"
  if [[ -z "$PROFILE" ]]; then
    PROFILE="$(sc_autodetect_profile)"
    sc_log "Профиль автоопределён: $PROFILE"
  fi

  sc_profile_defaults
  preset="$(sc_find_preset "$PROFILE")"
  if [[ -n "$preset" ]]; then
    sc_log "Пресет: $preset"
    # shellcheck disable=SC1090
    source "$preset"
  else
    sc_warn "Пресет '$PROFILE' не найден — остались встроенные дефолты"
  fi

  if (( conf_ok )); then
    if [[ -z "$conf_profile" ]]; then
      sc_warn "В $conf не задан PROFILE — конфиг игнорируется."
    elif [[ "$conf_profile" != "$PROFILE" ]]; then
      sc_warn "Конфиг $conf относится к профилю '$conf_profile', выбран '$PROFILE' — конфиг ИГНОРИРУЕТСЯ."
    else
      sc_log "Конфиг: $conf (профиль совпадает)"
      local -A keep=()
      for k in "${SC_PROFILE_KEYS[@]}"; do keep["$k"]="${!k:-}"; done
      # shellcheck disable=SC1090
      source "$conf"
      for k in "${SC_PROFILE_KEYS[@]}"; do
        if [[ -z "${!k:-}" && -n "${keep[$k]}" ]]; then
          printf -v "$k" '%s' "${keep[$k]}"
        fi
      done
    fi
  fi
  PROFILE="${cli:-$PROFILE}"
}

sc_load_package_lists() {
  local lists="${1:-${PKG_LISTS:-base}}" n f line key
  local -A seen=()
  SC_PACKAGES=()
  for n in $lists; do
    f="$(sc_find_list "$n")"
    if [[ -z "$f" ]]; then sc_warn "Список пакетов не найден: $n"; continue; fi
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="$(sc_trim "${line%%#*}")"
      if [[ -z "$line" ]]; then continue; fi
      key="${line#[?!]}"
      if [[ -n "${seen[$key]:-}" ]]; then continue; fi
      seen["$key"]=1
      SC_PACKAGES+=("$line")
    done < "$f"
  done
  sc_log "Пакетов к обработке: ${#SC_PACKAGES[@]} (списки: $lists)"
}

sc_normalize_choice() {
  local var="$1" val="${!1:-}"
  case "$val" in
    yes|Y|true|1|on)  printf -v "$var" 'yes' ;;
    no|N|false|0|off) printf -v "$var" 'no' ;;
    optional)         printf -v "$var" 'no'; sc_warn "$var=optional -> no" ;;
    auto|AUTO|"")     printf -v "$var" 'auto' ;;
    *) printf -v "$var" 'auto'; sc_warn "Некорректное $var='$val' -> auto" ;;
  esac
}

sc_print_profile() {
  cat <<EOF
============================================================
Профиль: $PROFILE   ${PROFILE_DESC:+— $PROFILE_DESC}
Конфиг:  ${SC_PROFILE_FILE}
------------------------------------------------------------
Пакеты:      $PKG_LISTS
Handlers:    ${APP_HANDLERS:-<нет>}
SSH:         mode=$SSH_MODE port=${SSH_PORT:-auto} pass=$SSH_PASSWORD_AUTH fwd=$SSH_TCP_FORWARDING
             from=${SSH_ALLOW_FROM:-<any>} users=${SSH_ALLOW_USERS:-<any>}
Firewall:    lan_only=$FW_LAN_ONLY tcp=${FW_PORTS_TCP:-<нет>} udp=${FW_PORTS_UDP:-<нет>}
Интеграции:  kde=$KDE_CONNECT usbguard=$USBGUARD mac_random=$MAC_RANDOM
Пакеты без.: auditd=$AUDITD firejail=$FIREJAIL lynis=$LYNIS rkhunter=$RKHUNTER
Ядро/сеть:   ip_forward=$ALLOW_IP_FORWARD ptrace=$PTRACE_SCOPE sysrq=$SYSRQ
Обновления:  upgrade=$APT_UPGRADE_MODE autoreboot=$AUTO_REBOOT needrestart=$NEEDRESTART_MODE
             blacklist=${UNATTENDED_BLACKLIST:-<нет>}
Режим:       boot=$BOOT_TARGET lid=$LID_ACTION mask_sleep=$MASK_SLEEP grub_edit=$ALLOW_GRUB_EDIT
Веб/графика: cockpit=$COCKPIT:$COCKPIT_PORT($COCKPIT_BIND) remote_gui=$REMOTE_GUI
Локализация: locale=${LOCALE_DEFAULT:-<системная>} msfonts=$ENABLE_MSFONTS
Тюнинг:      sysctl=$SYSCTL_PROFILE limits=${LIMITS_PROFILE:-<нет>}
============================================================
EOF
}
