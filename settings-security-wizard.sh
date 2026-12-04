#!/usr/bin/env bash
# ============================================================
# settings-security-wizard.sh v2.1 — мастер решений
# Пишет /etc/settings-hardening/profile.conf для выбранного профиля.
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

CLI_PROFILE=""
FACTS_FILE=""
AUTO=0
APPLY=0
PRINT_ONLY=0
FORCE=0
O_SSH=""; O_PORT=""; O_PASS=""; O_FROM=""; O_USERS=""
O_KDE=""; O_USB=""; O_MAC=""; O_IPFWD=""; O_COCKPIT=""; O_GUI=""

usage() {
  cat <<'EOF'
settings-security-wizard.sh — мастер профиля безопасности.

  --profile <имя>              ФИКСИРУЕТ профиль (вопрос не задаётся)
  --config <файл>              куда писать профиль
  --facts <файл>               system-facts.env от collector
  --auto                       без вопросов, значения из пресета
  --yes                        без вопросов
  --apply                      после записи применить hardening
  --no-apply                   только записать профиль (по умолчанию)
  --print | --dry-run          показать конфиг, не записывая
  --force                      обойти блокировку LUKS при --apply

Переопределения:
  --ssh <yes|no|auto>          --ssh-port <порт>
  --ssh-password-auth <yes|no|auto>
  --allow-ssh-from "CIDR ..."  --allow-ssh-users "user ..."
  --kde-connect <yes|no>       --usbguard <yes|no>
  --mac-random <yes|no>        --ip-forward <yes|no|auto>
  --cockpit <yes|no>           --remote-gui <vnc-xfce|no>
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) shift; CLI_PROFILE="${1:-}" ;;
    --config) shift; SC_PROFILE_FILE="${1:-$SC_PROFILE_FILE}" ;;
    --facts) shift; FACTS_FILE="${1:-}" ;;
    --auto) AUTO=1 ;;
    --yes) AUTO=1; SC_ASSUME_YES=1 ;;
    --apply) APPLY=1 ;;
    --no-apply) APPLY=0 ;;
    --print|--dry-run) PRINT_ONLY=1; SC_DRY_RUN=1 ;;
    --force) FORCE=1 ;;
    --ssh) shift; O_SSH="${1:-}" ;;
    --ssh-port) shift; O_PORT="${1:-}" ;;
    --ssh-password-auth) shift; O_PASS="${1:-}" ;;
    --allow-ssh-from) shift; O_FROM="${1:-}" ;;
    --allow-ssh-users) shift; O_USERS="${1:-}" ;;
    --kde-connect) shift; O_KDE="${1:-}" ;;
    --usbguard) shift; O_USB="${1:-}" ;;
    --mac-random) shift; O_MAC="${1:-}" ;;
    --ip-forward) shift; O_IPFWD="${1:-}" ;;
    --cockpit) shift; O_COCKPIT="${1:-}" ;;
    --remote-gui) shift; O_GUI="${1:-}" ;;
    -h|--help) usage; exit 0 ;;
    *) sc_die "Неизвестная опция: $1 (--help)" ;;
  esac
  shift
done

sc_require_root
sc_init_log settings-security-wizard

PROFILES="server-1c remote-admin balanced-home-desktop laptop-mobile developer-containers media-kiosk gaming-compat strict-security"

FACTS_TARGET=""
if [[ -n "$FACTS_FILE" && -r "$FACTS_FILE" ]]; then
  FACTS_TARGET="$(sc_conf_get "$FACTS_FILE" TARGET_PROFILE)"
  sc_log "Подсказки из фактов: $FACTS_FILE (TARGET_PROFILE=${FACTS_TARGET:-?})"
fi

ask() {
  local var="$1" prompt="$2" def="$3" choices="${4:-}" ans
  if (( AUTO )); then printf -v "$var" '%s' "$def"; return 0; fi
  while true; do
    read -rp "$prompt [$def]: " ans || ans="$def"
    ans="${ans:-$def}"
    if [[ -z "$choices" ]]; then printf -v "$var" '%s' "$ans"; return 0; fi
    if [[ " $choices " == *" $ans "* ]]; then printf -v "$var" '%s' "$ans"; return 0; fi
    echo "Допустимо: $choices"
  done
}

ovr() { if [[ -n "$2" ]]; then printf -v "$1" '%s' "$2"; fi; }

# ---------- профиль: явный флаг ФИКСИРУЕТ выбор ----------
if [[ -n "$CLI_PROFILE" ]]; then
  if [[ " $PROFILES " != *" $CLI_PROFILE "* ]]; then
    sc_die "Неизвестный профиль '$CLI_PROFILE'. Доступно: $PROFILES"
  fi
  PROFILE="$CLI_PROFILE"
  sc_log "Профиль задан флагом --profile: $PROFILE (вопрос пропущен)"
else
  DEF_PROFILE="${FACTS_TARGET:-$(sc_autodetect_profile)}"
  ask PROFILE "Основной профиль" "$DEF_PROFILE" "$PROFILES"
fi
sc_resolve_profile "$PROFILE"

ovr SSH_MODE "$O_SSH"; ovr SSH_PORT "$O_PORT"; ovr SSH_PASSWORD_AUTH "$O_PASS"
ovr SSH_ALLOW_FROM "$O_FROM"; ovr SSH_ALLOW_USERS "$O_USERS"
ovr KDE_CONNECT "$O_KDE"; ovr USBGUARD "$O_USB"; ovr MAC_RANDOM "$O_MAC"
ovr ALLOW_IP_FORWARD "$O_IPFWD"; ovr COCKPIT "$O_COCKPIT"; ovr REMOTE_GUI "$O_GUI"

CLIENT_IP="$(sc_ssh_client_ip)"
IFACE="$(sc_default_iface)"
DETECTED_NET=""
if [[ -n "$IFACE" ]]; then
  c="$(sc_iface_cidr "$IFACE")"
  if [[ -n "$c" ]]; then DETECTED_NET="$(sc_cidr_network "$c")"; fi
fi
KEY_USERS="$(sc_ssh_users_with_keys | tr '\n' ' ')"

sc_section "Обнаружено"
sc_log "Хост:            $(hostname -s)"
sc_log "Профиль:         $PROFILE — ${PROFILE_DESC:-}"
sc_log "Сеть:            ${DETECTED_NET:-<не определена>}"
sc_log "SSH-клиент:      ${CLIENT_IP:-<локальный вход>}"
sc_log "Ключи у:         ${KEY_USERS:-<нет>}"
sc_log "default.target:  $(systemctl get-default 2>/dev/null || echo '?')"

# ---------- вопросы ----------
sc_section "Решения"
DEF_FROM="$SSH_ALLOW_FROM"
if [[ -z "$DEF_FROM" && -n "$DETECTED_NET" ]]; then DEF_FROM="$DETECTED_NET"; fi
DEF_USERS="$SSH_ALLOW_USERS"
if [[ -z "$DEF_USERS" && -n "${SUDO_USER:-}" && "$SUDO_USER" != root ]]; then DEF_USERS="$SUDO_USER"; fi
DEF_PORT="$SSH_PORT"
if [[ -z "$DEF_PORT" ]]; then DEF_PORT=22; fi

ask SSH_MODE "SSH-сервер" "$SSH_MODE" "yes no auto"
if [[ "$SSH_MODE" == no ]]; then
  sc_log "SSH отключён — вопросы про порт, сети и пароли пропущены"
else
  ask SSH_PORT          "Порт SSH" "$DEF_PORT"
  ask SSH_ALLOW_FROM    "Разрешить SSH из сетей (через пробел, пусто=без ограничения)" "$DEF_FROM"
  ask SSH_ALLOW_USERS   "Разрешить SSH пользователям (пусто=всем)" "$DEF_USERS"
  ask SSH_PASSWORD_AUTH "Парольный вход SSH" "$SSH_PASSWORD_AUTH" "yes no auto"
fi
ask MAC_RANDOM        "Рандомизация MAC" "$MAC_RANDOM" "yes no"
ask KDE_CONNECT       "Порты KDE Connect" "$KDE_CONNECT" "yes no auto"
ask USBGUARD          "USBGuard" "$USBGUARD" "yes no"
ask ALLOW_IP_FORWARD  "Пересылка пакетов (Docker/VM)" "$ALLOW_IP_FORWARD" "yes no auto"
ask COCKPIT           "Cockpit" "$COCKPIT" "yes no"
ask REMOTE_GUI        "Аварийная графика" "$REMOTE_GUI" "vnc-xfce no"

for v in SSH_MODE SSH_PASSWORD_AUTH MAC_RANDOM KDE_CONNECT USBGUARD ALLOW_IP_FORWARD COCKPIT; do
  sc_normalize_choice "$v"
done
if [[ "$MAC_RANDOM" == auto ]]; then MAC_RANDOM=no; fi
if [[ "$USBGUARD" == auto ]]; then USBGUARD=no; fi
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]]; then
  sc_warn "Порт '$SSH_PORT' некорректен -> 22"
  SSH_PORT=22
fi

# ---------- GUARD-RAILS ----------
sc_section "Проверки"
if [[ "$SSH_MODE" == no && -n "$CLIENT_IP" ]]; then
  sc_warn "SSH_MODE=no, но вы подключены по SSH ($CLIENT_IP). Меняю на auto."
  SSH_MODE=auto
fi
if [[ "$MAC_RANDOM" == yes && -n "$CLIENT_IP" ]]; then
  sc_die "STOP: рандомизация MAC при активном SSH ($CLIENT_IP) оборвёт доступ. Для сервера MAC_RANDOM=no."
fi
if [[ -n "$CLIENT_IP" && -n "$SSH_ALLOW_FROM" ]]; then
  ok=0
  for c in $SSH_ALLOW_FROM; do
    if sc_ip_in_cidr "$CLIENT_IP" "$c"; then ok=1; break; fi
  done
  if (( ! ok )); then
    sc_die "STOP: ваш SSH-клиент $CLIENT_IP не входит в '$SSH_ALLOW_FROM'. Доступ будет потерян."
  fi
  sc_log "Guard: клиент $CLIENT_IP входит в разрешённые сети — OK"
fi
if [[ -n "$SSH_ALLOW_USERS" && -n "${SUDO_USER:-}" ]]; then
  found=0
  for u in $SSH_ALLOW_USERS; do
    if [[ "$u" == "$SUDO_USER" ]]; then found=1; fi
  done
  if (( ! found )); then
    sc_die "STOP: AllowUsers='$SSH_ALLOW_USERS' не содержит вашего пользователя '$SUDO_USER'."
  fi
fi
if [[ "$SSH_PASSWORD_AUTH" == no ]] && ! sc_has_nonroot_ssh_keys; then
  sc_warn "Ключей нет, а парольный вход отключается. Меняю на auto (пароль сохранится)."
  SSH_PASSWORD_AUTH=auto
fi
if [[ "$SSH_MODE" != no && -z "$SSH_ALLOW_FROM" ]]; then
  sc_warn "SSH без ограничения по источнику. Для LAN-сервера лучше указать подсеть."
fi
if [[ "$USBGUARD" == yes ]]; then
  sc_warn "USBGuard может заблокировать клавиатуру/мышь/флешку. На headless-сервере обычно не нужен."
fi

# ---------- блокировка LUKS для headless ----------
LUKS_PRESENT=0
if lsblk -o FSTYPE 2>/dev/null | grep -q crypto_LUKS; then LUKS_PRESENT=1; fi
HAS_GUI=0
if pgrep -x plasmashell >/dev/null 2>&1 || pgrep -x gnome-shell >/dev/null 2>&1; then HAS_GUI=1; fi
if [[ "$LUKS_PRESENT" == 1 ]] && ! sc_pkg_installed dropbear-initramfs; then
  if [[ "$HAS_GUI" == 1 ]]; then
    sc_log "LUKS без dropbear, но графика активна — пароль вводится локально, это нормально."
  else
    sc_warn "КРИТИЧНО: LUKS есть, dropbear-initramfs не установлен, графики нет."
    sc_warn "Сначала: sudo $SCRIPT_DIR/settings-luks-remote-unlock.sh"
    if (( APPLY )) && (( ! FORCE )); then
      sc_die "Применение заблокировано. Настройте разблокировку или укажите --force."
    fi
  fi
fi

# ---------- запись конфига ----------
render_conf() {
  cat <<EOF
# Generated by settings-security-wizard.sh v2.1
# Дата: $(date -Is)
# Хост: $(hostname -s)
# Не перечисленные значения берутся из profiles.d/$PROFILE.conf

PROFILE="$PROFILE"

SSH_MODE="$SSH_MODE"
SSH_PORT="$SSH_PORT"
SSH_PASSWORD_AUTH="$SSH_PASSWORD_AUTH"
SSH_ALLOW_FROM="$SSH_ALLOW_FROM"
SSH_ALLOW_USERS="$SSH_ALLOW_USERS"

MAC_RANDOM="$MAC_RANDOM"
KDE_CONNECT="$KDE_CONNECT"
USBGUARD="$USBGUARD"
ALLOW_IP_FORWARD="$ALLOW_IP_FORWARD"

COCKPIT="$COCKPIT"
REMOTE_GUI="$REMOTE_GUI"
EOF
}

if (( PRINT_ONLY )); then
  sc_section "Конфиг (не записан)"
  render_conf
  exit 0
fi

sc_confirm "Записать профиль '$PROFILE' на хосте '$(hostname -s)'?"
sc_init_backup settings-security-wizard
install -d -m 755 "$SC_CONFIG_DIR"
render_conf | sc_write_file "$SC_PROFILE_FILE" 600
sc_log "Профиль сохранён: $SC_PROFILE_FILE"

sc_section "Проверка расчёта"
H="$SCRIPT_DIR/settings-hardening.sh"
if [[ -f "$H" ]]; then
  if bash "$H" --config "$SC_PROFILE_FILE" --profile "$PROFILE" --print-profile; then
    :
  else
    sc_warn "Не удалось показать план. Проверьте $H"
  fi
else
  sc_warn "Не найден $H"
fi

print_pipeline() {
  cat <<EOF

Дальнейшая последовательность:
  sudo $SCRIPT_DIR/settings-hardening.sh --profile $PROFILE --dry-run
  sudo $SCRIPT_DIR/settings-hardening.sh --profile $PROFILE
  sudo $SCRIPT_DIR/settings-install-apps.sh --profile $PROFILE
EOF
  if [[ "$PROFILE" == "server-1c" ]]; then
    echo "  sudo $SCRIPT_DIR/settings-server-tools.sh --profile $PROFILE"
  fi
  if [[ "$SSH_MODE" != no ]]; then
    cat <<EOF
  # после проверки входа на порт $SSH_PORT:
  sudo $SCRIPT_DIR/settings-hardening.sh --profile $PROFILE --finalize-ssh-port
EOF
  fi
}

if (( APPLY )); then
  sc_confirm "Запустить hardening для '$PROFILE' на '$(hostname -s)'?"
  sc_log "Запуск применения..."
  exec bash "$H" --config "$SC_PROFILE_FILE" --profile "$PROFILE" --yes
else
  sc_log "Профиль записан, применение не выполнялось."
  print_pipeline
fi
