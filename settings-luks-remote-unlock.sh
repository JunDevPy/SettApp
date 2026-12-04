#!/usr/bin/env bash
# ============================================================
# settings-luks-remote-unlock.sh v2.0 — на базе settings-common.sh
# Удалённая разблокировка LUKS по SSH из initramfs (dropbear).
#
#   sudo ./settings-luks-remote-unlock.sh --dry-run
#   sudo ./settings-luks-remote-unlock.sh
#   sudo ./settings-luks-remote-unlock.sh --verify-only
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

VERSION="2.0"
VERIFY_ONLY=0
UNLOCK_PORT=2222
INIT_IP=""; INIT_GW=""; INIT_MASK=""; INIT_IFACE=""
KEY_FILE=""
CLI_PROFILE=""
LUKS_DEV=""; CRYPT_NAME=""; CRYPT_OPTS=""; BOOT_SRC=""; NET_MODULE=""
CURRENT_SSH_PORT=22; CURRENT_SSH_PORTS=""; PLANNED_SSH_PORT=""

usage() {
  cat <<'EOF'
settings-luks-remote-unlock.sh — разблокировка LUKS по SSH до загрузки ОС.

  --dry-run           показать план, ничего не менять
  --yes               применить без подтверждения
  --verify-only       только проверить содержимое initramfs
  --port <порт>       порт dropbear в initramfs (по умолчанию 2222)
  --ip <адрес>        статический IP в initramfs
  --gw <адрес>        шлюз
  --mask <маска>      маска
  --iface <имя>       проводной интерфейс
  --key-file <путь>   authorized_keys для доступа к initramfs
  --profile <имя>     профиль (для проверки конфликта портов)
  --config <файл>     альтернативный profile.conf
  -h, --help          справка
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) SC_DRY_RUN=1 ;;
    --yes) SC_ASSUME_YES=1 ;;
    --verify-only) VERIFY_ONLY=1 ;;
    --port) shift; UNLOCK_PORT="${1:-}" ;;
    --ip) shift; INIT_IP="${1:-}" ;;
    --gw) shift; INIT_GW="${1:-}" ;;
    --mask) shift; INIT_MASK="${1:-}" ;;
    --iface) shift; INIT_IFACE="${1:-}" ;;
    --key-file) shift; KEY_FILE="${1:-}" ;;
    --profile) shift; CLI_PROFILE="${1:-}" ;;
    --config) shift; SC_PROFILE_FILE="${1:-$SC_PROFILE_FILE}" ;;
    -h|--help) usage; exit 0 ;;
    *) sc_die "Неизвестная опция: $1 (--help)" ;;
  esac
  shift
done

sc_require_root
sc_init_log settings-luks-remote-unlock

mask_from_prefix() {
  local m i out=""
  m="$(sc_mask_int "$1")"
  for i in 24 16 8 0; do
    out+="$(( (m >> i) & 255 ))"
    if [[ "$i" != 0 ]]; then out+="."; fi
  done
  printf '%s' "$out"
}

current_ssh_ports() {
  local p=""
  if command -v sshd >/dev/null 2>&1; then
    p="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | sort -un | tr '\n' ' ' || true)"
  fi
  if [[ -z "$p" ]]; then
    p="$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
         | awk 'tolower($1)=="port"{print $2}' | sort -un | tr '\n' ' ' || true)"
  fi
  sc_trim "${p:-22}"
}

detect_luks() {
  [[ -s /etc/crypttab ]] || sc_die "/etc/crypttab пуст — шифрование не настроено."
  local line name src pass opts t
  line="$(grep -vE '^[[:space:]]*(#|$)' /etc/crypttab | head -n1)"
  read -r name src pass opts <<< "$line"
  CRYPT_NAME="$name"; CRYPT_OPTS="$opts"
  case "$src" in
    UUID=*) LUKS_DEV="$(blkid -U "${src#UUID=}" 2>/dev/null || true)" ;;
    /*)     LUKS_DEV="$src" ;;
    *)      LUKS_DEV="" ;;
  esac
  if [[ -z "$LUKS_DEV" || ! -b "$LUKS_DEV" ]]; then
    sc_die "Не удалось определить LUKS-устройство из '$src'."
  fi
  t="$(blkid -o value -s TYPE "$LUKS_DEV" 2>/dev/null || true)"
  [[ "$t" == "crypto_LUKS" ]] || sc_die "$LUKS_DEV не является LUKS (тип: $t)."
  if [[ "$opts" != *x-initrd.attach* ]]; then
    sc_warn "В crypttab нет x-initrd.attach — cryptroot-unlock может не увидеть том."
  fi
}

check_boot_unencrypted() {
  local boot_src root_src
  boot_src="$(findmnt -no SOURCE /boot 2>/dev/null || true)"
  root_src="$(findmnt -no SOURCE / 2>/dev/null || true)"
  if [[ -z "$boot_src" ]]; then
    case "$root_src" in
      /dev/mapper/*|/dev/dm-*)
        sc_die "/boot внутри шифрованного корня. Схема dropbear-initramfs невозможна." ;;
    esac
    sc_warn "/boot не выделен в отдельный раздел (лежит на корне)."
  else
    case "$boot_src" in
      /dev/mapper/*|/dev/dm-*)
        sc_die "/boot зашифрован ($boot_src). Схема dropbear-initramfs невозможна." ;;
    esac
  fi
  BOOT_SRC="${boot_src:-$root_src}"
}

detect_network() {
  if [[ -z "$INIT_IFACE" ]]; then INIT_IFACE="$(sc_default_iface)"; fi
  [[ -n "$INIT_IFACE" ]] || sc_die "Не удалось определить интерфейс. Задайте --iface."
  [[ -d "/sys/class/net/$INIT_IFACE" ]] || sc_die "Интерфейс $INIT_IFACE не существует."
  if [[ -d "/sys/class/net/$INIT_IFACE/wireless" ]]; then
    sc_die "$INIT_IFACE — Wi-Fi. В initramfs поддерживается только проводная сеть."
  fi
  if [[ -z "$INIT_GW" ]]; then INIT_GW="$(sc_default_gw)"; fi
  local cidr
  cidr="$(sc_iface_cidr "$INIT_IFACE")"
  [[ -n "$cidr" ]] || sc_die "У $INIT_IFACE нет IPv4-адреса."
  INIT_IP="${INIT_IP:-${cidr%%/*}}"
  INIT_MASK="${INIT_MASK:-$(mask_from_prefix "${cidr##*/}")}"
  [[ -n "$INIT_GW" ]] || sc_die "Не удалось определить шлюз. Задайте --gw."
  NET_MODULE="$(basename "$(readlink -f "/sys/class/net/$INIT_IFACE/device/driver")" 2>/dev/null || true)"
  [[ -n "$NET_MODULE" ]] || sc_die "Не удалось определить драйвер для $INIT_IFACE."
}

detect_keyfile() {
  if [[ -z "$KEY_FILE" ]]; then
    local u="${SUDO_USER:-}" home=""
    if [[ -n "$u" && "$u" != root ]]; then
      home="$(getent passwd "$u" | cut -d: -f6)"
      KEY_FILE="$home/.ssh/authorized_keys"
    fi
  fi
  if [[ -z "$KEY_FILE" || ! -s "$KEY_FILE" ]]; then
    if (( SC_DRY_RUN )); then
      sc_warn "authorized_keys не найден (${KEY_FILE:-путь не определён})."
      sc_warn "Это блокирующее условие: применять настройки без ключа НЕЛЬЗЯ."
      KEY_FILE="${KEY_FILE:-<не найден>}"
      return 0
    fi
    sc_die "Не найден непустой authorized_keys. Укажите --key-file <путь>.
Парольный вход в dropbear-initramfs отключён: без ключа войти будет нечем."
  fi
  if grep -qE '^(sk-ssh-|sk-ecdsa-)' "$KEY_FILE"; then
    sc_warn "В $KEY_FILE есть FIDO/аппаратные ключи (sk-*). Dropbear их не поддерживает — они будут исключены."
  fi
  if ! grep -vE '^(sk-ssh-|sk-ecdsa-)' "$KEY_FILE" \
       | grep -qE '^(ssh-(rsa|ed25519|dss)|ecdsa-sha2-)'; then
    sc_die "В $KEY_FILE нет ни одного поддерживаемого ключа (нужен ssh-ed25519 / ssh-rsa / ecdsa)."
  fi
  if grep -qE '^(command=|from=|restrict)' "$KEY_FILE"; then
    sc_warn "В ключах есть ограничения (command=/from=/restrict) — вход в initramfs может не сработать."
  fi
}

check_port_conflict() {
  if [[ ! "$UNLOCK_PORT" =~ ^[0-9]+$ ]] || (( UNLOCK_PORT < 1 || UNLOCK_PORT > 65535 )); then
    sc_die "Некорректный порт: $UNLOCK_PORT"
  fi
  CURRENT_SSH_PORTS="$(current_ssh_ports)"
  CURRENT_SSH_PORT="${CURRENT_SSH_PORTS%% *}"
  local p
  for p in $CURRENT_SSH_PORTS; do
    if [[ "$p" == "$UNLOCK_PORT" ]]; then
      sc_die "Порт $UNLOCK_PORT занят рабочим sshd. Разные host-ключи на одном порту
вызовут 'HOST KEY CHANGED'. Выберите другой порт для dropbear."
    fi
  done
  if [[ -n "$PLANNED_SSH_PORT" && "$PLANNED_SSH_PORT" == "$UNLOCK_PORT" ]]; then
    sc_die "Порт $UNLOCK_PORT совпадает с планируемым портом sshd из профиля ($PLANNED_SSH_PORT).
После применения hardening возникнет конфликт host-ключей. Выберите другой порт."
  fi
}

print_plan() {
  cat <<EOF
============================================================
План удалённой разблокировки LUKS  (v$VERSION)
============================================================
LUKS-устройство:       $LUKS_DEV  (mapper: $CRYPT_NAME)
Опции crypttab:        $CRYPT_OPTS
/boot:                 $BOOT_SRC  (не зашифрован — OK)
Интерфейс:             $INIT_IFACE   драйвер: $NET_MODULE
Адрес в initramfs:     $INIT_IP / $INIT_MASK
Шлюз:                  $INIT_GW
Порт dropbear:         $UNLOCK_PORT
sshd сейчас:           $CURRENT_SSH_PORTS
sshd по профилю:       ${PLANNED_SSH_PORT:-<не задан>}
Ключи доступа:         $KEY_FILE
Строка IP:             $INIT_IP::$INIT_GW:$INIT_MASK:$(hostname -s):$INIT_IFACE:none
============================================================
EOF
}

verify_one() {
  local img="$1" listing failed=0
  sc_log "Проверка образа: $img"
  listing="$(lsinitramfs "$img" 2>/dev/null || true)"
  if [[ -z "$listing" ]]; then sc_warn "Не удалось прочитать $img"; return 1; fi

  check_item() {
    local label="$1" pattern="$2" hard="$3"
    if grep -qE "$pattern" <<< "$listing"; then
      printf '  [OK]   %s\n' "$label"
    else
      printf '  [FAIL] %s\n' "$label"
      if [[ "$hard" == hard ]]; then failed=1; fi
    fi
  }
  check_item "dropbear (SSH-сервер initramfs)" '(^|/)s?bin/dropbear$|usr/sbin/dropbear' hard
  check_item "authorized_keys"                 'authorized_keys' hard
  check_item "cryptroot-unlock"                'cryptroot-unlock' hard
  check_item "Драйвер $NET_MODULE"             "${NET_MODULE}\.ko" hard
  check_item "Firmware сетевой карты"          'rtl_nic/|rtl816[89]|firmware/' soft
  check_item "cryptsetup"                      '(^|/)s?bin/cryptsetup' hard

  if command -v unmkinitramfs >/dev/null 2>&1; then
    local td ip_line db_opts
    td="$(mktemp -d)"
    if unmkinitramfs "$img" "$td" >/dev/null 2>&1; then
      ip_line="$(grep -rhs '^IP=' "$td" 2>/dev/null | head -n1 || true)"
      if [[ -n "$ip_line" ]]; then
        printf '  [OK]   Сеть в образе: %s\n' "$ip_line"
      else
        printf '  [FAIL] В образе не найдена строка IP=\n'; failed=1
      fi
      db_opts="$(grep -rhs 'DROPBEAR_OPTIONS' "$td" 2>/dev/null | head -n1 || true)"
      if [[ -n "$db_opts" ]]; then printf '  [OK]   %s\n' "$db_opts"; fi
    else
      sc_warn "unmkinitramfs не смог распаковать $img — глубокая проверка пропущена."
    fi
    rm -rf "$td"
  fi

  if (( failed )); then
    sc_warn "ПРОВЕРКА НЕ ПРОЙДЕНА для $img"
    return 1
  fi
  return 0
}

verify_images() {
  local img rc=0 found=0
  command -v lsinitramfs >/dev/null 2>&1 || sc_die "Нет lsinitramfs (initramfs-tools)."
  for img in /boot/initrd.img-*; do
    if [[ ! -f "$img" ]]; then continue; fi
    found=1
    if ! verify_one "$img"; then rc=1; fi
  done
  if (( ! found )); then sc_warn "Образы initrd не найдены в /boot"; return 1; fi
  if (( rc )); then
    sc_warn "НЕ перезагружайте машину, пока не устранены пункты [FAIL]."
    return 1
  fi
  sc_log "Все образы содержат необходимые компоненты."
  return 0
}

# ------------------------------------------------------------
# Основной поток
# ------------------------------------------------------------
sc_resolve_profile "$CLI_PROFILE"
PLANNED_SSH_PORT="${SSH_PORT:-}"

detect_luks
check_boot_unencrypted
detect_network
check_port_conflict

if (( VERIFY_ONLY )); then
  if verify_images; then exit 0; else exit 1; fi
fi

detect_keyfile
print_plan

sc_confirm "Настроить удалённую разблокировку на хосте '$(hostname -s)'?"
sc_init_backup settings-luks-remote-unlock

sc_section "Пакеты"
sc_apt_update
sc_apt_install '!dropbear-initramfs'

DB_DIR=""
for d in /etc/dropbear/initramfs /etc/dropbear-initramfs; do
  if [[ -d "$d" ]]; then DB_DIR="$d"; break; fi
done
if [[ -z "$DB_DIR" ]]; then
  DB_DIR="$(dpkg -L dropbear-initramfs 2>/dev/null \
            | grep -E '^/etc/.*(authorized_keys|dropbear\.conf|config)$' \
            | head -n1 | xargs -r dirname || true)"
fi
if [[ -z "$DB_DIR" ]]; then
  if (( SC_DRY_RUN )); then
    DB_DIR=/etc/dropbear/initramfs
    sc_log "DRY-RUN: каталог dropbear определится при применении (ожидается $DB_DIR)"
  else
    sc_die "Не удалось определить каталог конфигурации dropbear-initramfs."
  fi
fi
sc_log "Каталог конфигурации dropbear: $DB_DIR"

DB_CONF=""
for f in "$DB_DIR/dropbear.conf" "$DB_DIR/config"; do
  if [[ -f "$f" ]]; then DB_CONF="$f"; break; fi
done
DB_CONF="${DB_CONF:-$DB_DIR/dropbear.conf}"

sc_section "Ключи доступа"
tmp="$(mktemp)"
if [[ -s "$KEY_FILE" ]]; then
  grep -vE '^(sk-ssh-|sk-ecdsa-)' "$KEY_FILE" > "$tmp" || true
else
  echo "# ключи не найдены (dry-run)" > "$tmp"
fi
sc_write_file "$DB_DIR/authorized_keys" 600 < "$tmp"
rm -f "$tmp"

sc_section "Опции dropbear"
tmp="$(mktemp)"
if [[ -f "$DB_CONF" ]]; then
  grep -v '^[[:space:]]*DROPBEAR_OPTIONS=' "$DB_CONF" > "$tmp" || true
fi
echo "DROPBEAR_OPTIONS=\"-p $UNLOCK_PORT -s -j -k -I 300\"" >> "$tmp"
sc_write_file "$DB_CONF" 600 < "$tmp"
rm -f "$tmp"

sc_section "Сеть в initramfs"
sc_write_file /etc/initramfs-tools/conf.d/99-remote-unlock 644 <<EOF
# Managed by settings-luks-remote-unlock.sh
DEVICE=$INIT_IFACE
IP=$INIT_IP::$INIT_GW:$INIT_MASK:$(hostname -s):$INIT_IFACE:none
EOF

sc_section "Сетевые модули"
tmp="$(mktemp)"
if [[ -f /etc/initramfs-tools/modules ]]; then
  cat /etc/initramfs-tools/modules > "$tmp"
fi
for m in "$NET_MODULE" $(modinfo -F depends "$NET_MODULE" 2>/dev/null | tr ',' ' '); do
  if [[ -z "$m" ]]; then continue; fi
  if ! grep -qx "$m" "$tmp"; then
    echo "$m" >> "$tmp"
    sc_log "  + $m"
  fi
done
sc_write_file /etc/initramfs-tools/modules 644 < "$tmp"
rm -f "$tmp"

sc_section "Пересборка initramfs"
sc_run update-initramfs -u -k all

if (( SC_DRY_RUN )); then
  sc_log "DRY-RUN: проверка образов пропущена"
  exit 0
fi

echo ""
if ! verify_images; then
  sc_die "Настройка применена, но проверка не пройдена. Разберитесь ДО перезагрузки."
fi

cat <<EOF

============================================================
ГОТОВО. Разблокировка сервера после перезагрузки
============================================================
1. Подключение к initramfs (это ещё НЕ рабочая система):
     ssh -p $UNLOCK_PORT root@$INIT_IP

2. В открывшейся консоли:
     cryptroot-unlock
   Ввести пароль LUKS. Загрузка продолжится, сессия закроется сама.

3. Через ~20-40 секунд — рабочая система:
     ssh -p ${PLANNED_SSH_PORT:-$CURRENT_SSH_PORT} ${SUDO_USER:-user}@$INIT_IP

Удобный ~/.ssh/config на рабочей машине:

  Host $(hostname -s)-unlock
      HostName $INIT_IP
      Port $UNLOCK_PORT
      User root
      HostKeyAlias $(hostname -s)-initramfs

  Host $(hostname -s)
      HostName $INIT_IP
      Port ${PLANNED_SSH_PORT:-$CURRENT_SSH_PORT}
      User ${SUDO_USER:-user}

ВНИМАНИЕ:
 - В initramfs нет UFW: порт $UNLOCK_PORT доступен всей локальной сети.
   Вход только по ключу, парольный вход отключён.
 - Локальный запрос пароля на консоли сохраняется как запасной путь.
 - Перед первой перезагрузкой держите HDMI-кабель и монитор наготове.
 - Бэкапы: $SC_BACKUP_DIR
============================================================
EOF
