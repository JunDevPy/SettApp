#!/usr/bin/env bash
# ============================================================
# settings-profile-collector.sh v2.1 — сбор ФАКТОВ о системе
# Ничего не изменяет. Можно запускать без root.
# ============================================================
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

VERSION="2.1"
TS="$(date +%Y%m%d-%H%M%S)"
OUT_DIR="$PWD"
FACTS_ONLY=0
AUTO=0
CLI_PROFILE=""

usage() {
  cat <<'EOF'
settings-profile-collector.sh — сбор фактов и рекомендации (read-only).

  --auto                 без вопросов
  --profile <имя>        подсказка: какой профиль считать целевым
  --out-dir <каталог>    куда писать отчёт и факты
  --facts-only           только system-facts.env
  -h, --help             справка
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --auto|--yes) AUTO=1 ;;
    --profile) shift; CLI_PROFILE="${1:-}" ;;
    --out-dir) shift; OUT_DIR="${1:-$PWD}" ;;
    --facts-only) FACTS_ONLY=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Неизвестная опция: $1 (--help)" >&2; exit 1 ;;
  esac
  shift
done

if ! mkdir -p "$OUT_DIR" 2>/dev/null || ! touch "$OUT_DIR/.w" 2>/dev/null; then
  OUT_DIR="/tmp"
else
  rm -f "$OUT_DIR/.w"
fi
REPORT_FILE="$OUT_DIR/settings-report-${TS}.txt"
FACTS_FILE="$OUT_DIR/system-facts.env"
: > "$REPORT_FILE"
: > "$FACTS_FILE"

log()  { if (( ! FACTS_ONLY )); then printf '%s\n' "$*" | tee -a "$REPORT_FILE"; fi; }
sec()  { log ""; log "=== $* ==="; }
run()  { log ""; log "\$ $*"; "$@" 2>&1 | tee -a "$REPORT_FILE" || true; }
fact() { local v="${2:-}"; v="${v//\"/}"; printf '%s="%s"\n' "$1" "$v" >> "$FACTS_FILE"; }
yn()   { if "$@" >/dev/null 2>&1; then printf '1'; else printf '0'; fi; }

HAVE_ROOT="$(yn test "$EUID" -eq 0)"

sec "Базовая информация"
log "Версия профайлера: $VERSION"
log "Дата: $(date)"
log "Root: $HAVE_ROOT"
log "Отчёт: $REPORT_FILE"
log "Факты: $FACTS_FILE"

if [[ -r /etc/os-release ]]; then
  # shellcheck disable=SC1091
  . /etc/os-release
fi
OS_ID="${ID:-unknown}"
OS_VERSION_ID="${VERSION_ID:-unknown}"
OS_CODENAME="${VERSION_CODENAME:-unknown}"
OS_PRETTY="${PRETTY_NAME:-unknown}"
KERNEL="$(uname -r)"
ARCH="$(uname -m)"
log "OS: $OS_PRETTY ($OS_ID $OS_VERSION_ID $OS_CODENAME)"
log "Kernel: $KERNEL  Arch: $ARCH"
fact DISTRO_ID "$OS_ID"
fact DISTRO_VERSION_ID "$OS_VERSION_ID"
fact DISTRO_CODENAME "$OS_CODENAME"
fact DISTRO_PRETTY "$OS_PRETTY"
fact KERNEL "$KERNEL"
fact ARCH "$ARCH"
fact HAVE_ROOT "$HAVE_ROOT"
fact COLLECTOR_VERSION "$VERSION"

sec "Канарейка: парсинг APT"
APT_CANARY="$(yn sc_pkg_available less)"
if [[ "$APT_CANARY" == 1 ]]; then
  log "OK: apt-cache policy парсится корректно"
else
  log "ВНИМАНИЕ: sc_pkg_available не работает. Проверьте: LC_ALL=C apt-cache policy less"
fi
fact APT_CANARY "$APT_CANARY"

sec "CPU / память"
CPU_MODEL="$(awk -F: '/model name/{sub(/^ +/,"",$2); print $2; exit}' /proc/cpuinfo 2>/dev/null)"
CPU_THREADS="$(nproc 2>/dev/null || echo 1)"
RAM_MB="$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
SWAP_MB="$(awk '/SwapTotal/{printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
log "CPU: ${CPU_MODEL:-unknown}  потоков: $CPU_THREADS"
log "RAM: ${RAM_MB:-0} MiB   Swap: ${SWAP_MB:-0} MiB"
fact CPU_MODEL "$CPU_MODEL"
fact CPU_THREADS "$CPU_THREADS"
fact RAM_MB "${RAM_MB:-0}"
fact SWAP_MB "${SWAP_MB:-0}"

sec "Диски, шифрование, initramfs"
if (( ! FACTS_ONLY )); then run lsblk -o NAME,SIZE,FSTYPE,TYPE,MOUNTPOINT; fi
ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || true)"
BOOT_SRC="$(findmnt -no SOURCE /boot 2>/dev/null || true)"
BOOT_SEPARATE=0
if [[ -n "$BOOT_SRC" ]]; then BOOT_SEPARATE=1; fi
BOOT_ENCRYPTED=0
case "${BOOT_SRC:-$ROOT_SRC}" in /dev/mapper/*|/dev/dm-*) BOOT_ENCRYPTED=1 ;; esac
LUKS=0
if lsblk -o FSTYPE 2>/dev/null | grep -q crypto_LUKS; then LUKS=1; fi
if [[ -s /etc/crypttab ]]; then LUKS=1; fi
X_INITRD=0
if grep -qs 'x-initrd.attach' /etc/crypttab 2>/dev/null; then X_INITRD=1; fi
DROPBEAR_PKG="$(yn sc_pkg_installed dropbear-initramfs)"
DROPBEAR_IN_IMAGE=0
IMG="/boot/initrd.img-$KERNEL"
if [[ -r "$IMG" ]] && command -v lsinitramfs >/dev/null 2>&1; then
  if lsinitramfs "$IMG" 2>/dev/null | grep -q dropbear; then DROPBEAR_IN_IMAGE=1; fi
fi
log "root: ${ROOT_SRC:-?}   /boot: ${BOOT_SRC:-<на корне>}  отдельный=$BOOT_SEPARATE"
log "LUKS=$LUKS  /boot зашифрован=$BOOT_ENCRYPTED  x-initrd.attach=$X_INITRD"
log "dropbear-initramfs установлен=$DROPBEAR_PKG  в образе=$DROPBEAR_IN_IMAGE"
fact ROOT_SOURCE "$ROOT_SRC"
fact BOOT_SOURCE "$BOOT_SRC"
fact BOOT_SEPARATE "$BOOT_SEPARATE"
fact BOOT_ENCRYPTED "$BOOT_ENCRYPTED"
fact LUKS "$LUKS"
fact CRYPTTAB_X_INITRD "$X_INITRD"
fact DROPBEAR_PKG "$DROPBEAR_PKG"
fact DROPBEAR_IN_IMAGE "$DROPBEAR_IN_IMAGE"

sec "Сеть"
IFACE="$(sc_default_iface)"
GW="$(sc_default_gw)"
CIDR=""; NET=""; IP=""; DRIVER=""; WIFI=0
if [[ -n "$IFACE" ]]; then
  CIDR="$(sc_iface_cidr "$IFACE")"
  IP="${CIDR%%/*}"
  if [[ -n "$CIDR" ]]; then NET="$(sc_cidr_network "$CIDR")"; fi
  DRIVER="$(basename "$(readlink -f "/sys/class/net/$IFACE/device/driver" 2>/dev/null)" 2>/dev/null || true)"
  if [[ -d "/sys/class/net/$IFACE/wireless" ]]; then WIFI=1; fi
fi
NM_ACTIVE="$(yn sc_service_active NetworkManager)"
log "iface=${IFACE:-?} ip=${IP:-?} cidr=${CIDR:-?} сеть=${NET:-?} gw=${GW:-?}"
log "драйвер=${DRIVER:-?}  Wi-Fi=$WIFI  NetworkManager=$NM_ACTIVE"
fact NET_IFACE "$IFACE"
fact NET_IP "$IP"
fact NET_CIDR "$CIDR"
fact NET_NETWORK "$NET"
fact NET_GW "$GW"
fact NET_DRIVER "$DRIVER"
fact NET_IS_WIFI "$WIFI"
fact NETWORKMANAGER_ACTIVE "$NM_ACTIVE"
if (( ! FACTS_ONLY )); then run ip -brief addr; run ip route; fi

sec "Слушающие порты"
if (( ! FACTS_ONLY )); then
  if [[ "$HAVE_ROOT" == 1 ]]; then run ss -tlnp; else run ss -tln; fi
fi
LISTEN_PORTS="$(ss -tlnH 2>/dev/null | awk '{print $4}' | sed 's/.*://' | sort -un | tr '\n' ' ')"
log "порты: ${LISTEN_PORTS:-<нет>}"
fact LISTEN_PORTS "$LISTEN_PORTS"

sec "SSH"
SSH_INSTALLED="$(yn sc_pkg_installed openssh-server)"
SSH_ACTIVE=0
if sc_service_active ssh || sc_service_active sshd; then SSH_ACTIVE=1; fi
SSH_SOCKET=0
if sc_service_active ssh.socket; then SSH_SOCKET=1; fi
SSH_PORTS=""
if [[ "$HAVE_ROOT" == 1 ]] && command -v sshd >/dev/null 2>&1; then
  SSH_PORTS="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | sort -un | tr '\n' ' ')"
fi
if [[ -z "$SSH_PORTS" ]]; then
  SSH_PORTS="$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
              | awk 'tolower($1)=="port"{print $2}' | sort -un | tr '\n' ' ')"
fi
SSH_PORTS="$(sc_trim "${SSH_PORTS:-22}")"
KEY_USERS="$(sc_ssh_users_with_keys | tr '\n' ' ')"
HAS_KEYS="$(yn sc_has_nonroot_ssh_keys)"
CLIENT_IP="$(sc_ssh_client_ip)"
log "installed=$SSH_INSTALLED active=$SSH_ACTIVE socket-activation=$SSH_SOCKET"
log "порты: $SSH_PORTS"
log "пользователи с ключами: ${KEY_USERS:-<нет>}"
log "текущий SSH-клиент: ${CLIENT_IP:-<локальный вход>}"
fact SSH_INSTALLED "$SSH_INSTALLED"
fact SSH_ACTIVE "$SSH_ACTIVE"
fact SSH_SOCKET_ACTIVATION "$SSH_SOCKET"
fact SSH_PORTS "$SSH_PORTS"
fact SSH_KEY_USERS "$KEY_USERS"
fact SSH_HAS_NONROOT_KEYS "$HAS_KEYS"
fact SSH_CLIENT_IP "$CLIENT_IP"

sec "Безопасность"
UFW_INSTALLED="$(yn sc_pkg_installed ufw)"
UFW_ACTIVE="$(yn sc_service_active ufw)"
F2B_INSTALLED="$(yn sc_pkg_installed fail2ban)"
F2B_ACTIVE="$(yn sc_service_active fail2ban)"
PY_SYSTEMD="$(yn sc_pkg_installed python3-systemd)"
APPARMOR_ACTIVE="$(yn sc_service_active apparmor)"
AUDITD_INSTALLED="$(yn sc_pkg_installed auditd)"
UNATT_INSTALLED="$(yn sc_pkg_installed unattended-upgrades)"
UNATT_CONFIGURED=0
if [[ -f /etc/apt/apt.conf.d/20auto-upgrades ]]; then UNATT_CONFIGURED=1; fi
SECURE_BOOT="unknown"
if command -v mokutil >/dev/null 2>&1; then
  if mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then SECURE_BOOT="enabled"
  elif mokutil --sb-state 2>/dev/null | grep -qi 'disabled'; then SECURE_BOOT="disabled"; fi
fi
log "ufw: $UFW_INSTALLED/$UFW_ACTIVE  fail2ban: $F2B_INSTALLED/$F2B_ACTIVE  python3-systemd: $PY_SYSTEMD"
log "apparmor active: $APPARMOR_ACTIVE  auditd: $AUDITD_INSTALLED"
log "unattended: $UNATT_INSTALLED/$UNATT_CONFIGURED  Secure Boot: $SECURE_BOOT"
if [[ "$F2B_INSTALLED" == 1 && "$PY_SYSTEMD" == 0 ]]; then
  log "ВНИМАНИЕ: fail2ban без python3-systemd — backend=systemd работать не будет."
fi
fact UFW_INSTALLED "$UFW_INSTALLED"
fact UFW_ACTIVE "$UFW_ACTIVE"
fact FAIL2BAN_INSTALLED "$F2B_INSTALLED"
fact FAIL2BAN_ACTIVE "$F2B_ACTIVE"
fact PYTHON3_SYSTEMD "$PY_SYSTEMD"
fact APPARMOR_ACTIVE "$APPARMOR_ACTIVE"
fact AUDITD_INSTALLED "$AUDITD_INSTALLED"
fact UNATTENDED_INSTALLED "$UNATT_INSTALLED"
fact UNATTENDED_CONFIGURED "$UNATT_CONFIGURED"
fact SECURE_BOOT "$SECURE_BOOT"

sec "Графика и режим загрузки"
KDE_INSTALLED=0
if sc_pkg_installed plasma-desktop || sc_pkg_installed plasma-workspace; then KDE_INSTALLED=1; fi
GRAPHICAL_SESSION=0
if pgrep -x plasmashell >/dev/null 2>&1 || pgrep -x gnome-shell >/dev/null 2>&1; then GRAPHICAL_SESSION=1; fi
DM_ACTIVE="$(yn sc_service_active display-manager)"
BOOT_DEFAULT_TARGET="$(systemctl get-default 2>/dev/null || echo unknown)"
SDDM_AUTOLOGIN=0
if grep -RiEq '^[[:space:]]*autologin' /etc/sddm.conf /etc/sddm.conf.d 2>/dev/null; then SDDM_AUTOLOGIN=1; fi
COCKPIT_INSTALLED="$(yn sc_pkg_installed cockpit)"
COCKPIT_ACTIVE="$(yn sc_service_active cockpit.socket)"
log "KDE установлен=$KDE_INSTALLED  графическая сессия=$GRAPHICAL_SESSION  DM=$DM_ACTIVE"
log "default.target=$BOOT_DEFAULT_TARGET  SDDM autologin=$SDDM_AUTOLOGIN"
log "cockpit: $COCKPIT_INSTALLED/$COCKPIT_ACTIVE"
fact KDE_INSTALLED "$KDE_INSTALLED"
fact GRAPHICAL_SESSION "$GRAPHICAL_SESSION"
fact DISPLAY_MANAGER_ACTIVE "$DM_ACTIVE"
fact BOOT_DEFAULT_TARGET "$BOOT_DEFAULT_TARGET"
fact SDDM_AUTOLOGIN "$SDDM_AUTOLOGIN"
fact COCKPIT_INSTALLED "$COCKPIT_INSTALLED"
fact COCKPIT_ACTIVE "$COCKPIT_ACTIVE"

sec "Форм-фактор, виртуализация, контейнеры"
IS_LAPTOP="$(yn sc_is_laptop)"
CHASSIS="$(hostnamectl --chassis 2>/dev/null || true)"
# systemd-detect-virt печатает "none" и возвращает 1 — это НЕ ошибка.
VIRT="$(systemd-detect-virt 2>/dev/null || true)"
VIRT="${VIRT:-unknown}"
IS_VM="$(yn sc_is_vm)"
DOCKER=0
if sc_pkg_installed docker.io || sc_pkg_installed docker-ce || command -v docker >/dev/null 2>&1; then DOCKER=1; fi
PODMAN=0
if sc_pkg_installed podman || command -v podman >/dev/null 2>&1; then PODMAN=1; fi
LIBVIRT=0
if sc_pkg_installed libvirt-daemon-system || command -v virsh >/dev/null 2>&1; then LIBVIRT=1; fi
DOCKER_VM=0
if [[ "$DOCKER" == 1 || "$PODMAN" == 1 || "$LIBVIRT" == 1 ]]; then DOCKER_VM=1; fi
log "ноутбук=$IS_LAPTOP chassis=${CHASSIS:-<не задан>}  virt=$VIRT  IS_VM=$IS_VM"
log "docker=$DOCKER podman=$PODMAN libvirt=$LIBVIRT"
fact IS_LAPTOP "$IS_LAPTOP"
fact CHASSIS "$CHASSIS"
fact VIRT "$VIRT"
fact IS_VM "$IS_VM"
fact DOCKER "$DOCKER"
fact PODMAN "$PODMAN"
fact LIBVIRT "$LIBVIRT"
fact DOCKER_VM "$DOCKER_VM"

sec "APT: компоненты и стабильность"
APT_SOURCES="$(cat /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources 2>/dev/null || true)"
HAS_CONTRIB=0
if grep -qsE '(^|[[:space:]])contrib([[:space:]]|$)' <<< "$APT_SOURCES"; then HAS_CONTRIB=1; fi
HAS_NONFREE=0
if grep -qsE '(^|[[:space:]])non-free([[:space:]]|$)' <<< "$APT_SOURCES"; then HAS_NONFREE=1; fi
HAS_NFF=0
if grep -qs 'non-free-firmware' <<< "$APT_SOURCES"; then HAS_NFF=1; fi
TESTING_HINT=0
if [[ "$OS_ID" != "debian" || "$OS_VERSION_ID" != "13" ]]; then TESTING_HINT=1; fi
if grep -qsE '(testing|unstable|sid)' <<< "$APT_SOURCES"; then TESTING_HINT=1; fi
log "contrib=$HAS_CONTRIB non-free=$HAS_NONFREE non-free-firmware=$HAS_NFF"
if [[ "$TESTING_HINT" == 1 ]]; then
  log "TESTING_HINT=1 — система не похожа на чистый Debian 13 stable, проверьте Origins-Pattern"
else
  log "TESTING_HINT=0 — Debian 13 stable, сторонних веток не обнаружено"
fi
fact APT_CONTRIB "$HAS_CONTRIB"
fact APT_NONFREE "$HAS_NONFREE"
fact APT_NONFREE_FIRMWARE "$HAS_NFF"
fact TESTING_HINT "$TESTING_HINT"

sec "Рекомендация профиля"
RECOMMENDED_PROFILE="balanced-home-desktop"
if [[ "$BOOT_DEFAULT_TARGET" == "multi-user.target" && "$SSH_ACTIVE" == 1 ]]; then
  RECOMMENDED_PROFILE="server-1c"
elif [[ "$SSH_ACTIVE" == 1 ]]; then
  RECOMMENDED_PROFILE="remote-admin"
elif [[ "$DOCKER_VM" == 1 ]]; then
  RECOMMENDED_PROFILE="developer-containers"
elif [[ "$IS_LAPTOP" == 1 ]]; then
  RECOMMENDED_PROFILE="laptop-mobile"
fi
TARGET_PROFILE="${CLI_PROFILE:-$RECOMMENDED_PROFILE}"

# Нужен ли целевому профилю SSH — читает пресет, не применяя его
TARGET_SSH_MODE="auto"
TARGET_PRESET="$(sc_find_preset "$TARGET_PROFILE")"
if [[ -n "$TARGET_PRESET" ]]; then
  v="$(sc_conf_get "$TARGET_PRESET" SSH_MODE)"
  if [[ -n "$v" ]]; then TARGET_SSH_MODE="$v"; fi
fi
log "Автоопределение: $RECOMMENDED_PROFILE"
log "Целевой профиль:  $TARGET_PROFILE (SSH_MODE=$TARGET_SSH_MODE)"
fact RECOMMENDED_PROFILE "$RECOMMENDED_PROFILE"
fact TARGET_PROFILE "$TARGET_PROFILE"
fact TARGET_SSH_MODE "$TARGET_SSH_MODE"

WARNINGS=""
if [[ "$TARGET_PROFILE" == "server-1c" && "$GRAPHICAL_SESSION" == 1 ]]; then
  WARNINGS+="Профиль server-1c на машине с активной графикой: применение уберёт графику из автозагрузки, замаскирует сон и включит UFW deny incoming. Это профиль для сервера, не для рабочего ПК.
"
fi
if [[ "$IS_LAPTOP" == 1 && "$SSH_ACTIVE" == 1 && "$TARGET_PROFILE" != "server-1c" ]]; then
  WARNINGS+="Ноутбук с активным SSH: возможно это сервер. Профиль laptop-mobile отключит SSH и рандомизирует MAC — выберите server-1c.
"
fi
if [[ "$LUKS" == 1 && "$DROPBEAR_IN_IMAGE" == 0 ]]; then
  if [[ "$GRAPHICAL_SESSION" == 1 || "$DM_ACTIVE" == 1 ]]; then
    WARNINGS+="LUKS без dropbear: для машины с рабочим экраном это нормально, пароль вводится локально. Критично только для headless-сервера.
"
  else
    WARNINGS+="КРИТИЧНО: LUKS есть, dropbear в initramfs нет, активной графики нет. НЕ перезагружайтесь до настройки удалённой разблокировки.
"
  fi
fi
if [[ "$LUKS" == 1 && "$BOOT_ENCRYPTED" == 1 ]]; then
  WARNINGS+="КРИТИЧНО: /boot внутри шифрованного тома — удалённая разблокировка невозможна.
"
fi
if [[ "$F2B_INSTALLED" == 1 && "$PY_SYSTEMD" == 0 ]]; then
  WARNINGS+="fail2ban без python3-systemd: jail с backend=systemd не запустится.
"
fi
if [[ "$HAS_CONTRIB" == 0 ]]; then
  WARNINGS+="Компонент contrib не подключён: ttf-mscorefonts-installer недоступен (hardening включит сам, если профиль требует шрифты).
"
fi
if [[ "$TESTING_HINT" == 1 ]]; then
  WARNINGS+="Проверьте Origins-Pattern для unattended-upgrades: система не чистый Debian 13 stable.
"
fi
fact WARNINGS "$WARNINGS"

if (( ! FACTS_ONLY )); then
  sec "Предупреждения"
  if [[ -n "$WARNINGS" ]]; then
    while IFS= read -r line; do
      if [[ -n "$line" ]]; then log "[!] $line"; fi
    done <<< "$WARNINGS"
  else
    log "Критичных замечаний нет."
  fi

  sec "Рекомендуемая последовательность (реальные флаги)"
  H="$SCRIPT_DIR/settings-hardening.sh"
  A="$SCRIPT_DIR/settings-install-apps.sh"
  T="$SCRIPT_DIR/settings-server-tools.sh"
  L="$SCRIPT_DIR/settings-luks-remote-unlock.sh"
  {
    echo ""
    if [[ "$LUKS" == 1 && "$DROPBEAR_IN_IMAGE" == 0 && "$GRAPHICAL_SESSION" == 0 ]]; then
      echo "# 0) СНАЧАЛА удалённая разблокировка LUKS"
      echo "sudo $L --dry-run"
      echo "sudo $L"
      echo ""
    fi
    echo "# 1) факты и решения"
    echo "sudo $SCRIPT_DIR/settings-profile-collector.sh --auto"
    echo "sudo $SCRIPT_DIR/settings-security-wizard.sh --profile $TARGET_PROFILE --no-apply"
    echo ""
    echo "# 2) усиление безопасности"
    echo "sudo $H --profile $TARGET_PROFILE --print-profile"
    echo "sudo $H --profile $TARGET_PROFILE --dry-run"
    echo "sudo $H --profile $TARGET_PROFILE"
    echo ""
    echo "# 3) пакеты профиля"
    echo "sudo $A --profile $TARGET_PROFILE --dry-run"
    echo "sudo $A --profile $TARGET_PROFILE"
    echo ""
    if [[ "$TARGET_PROFILE" == "server-1c" ]]; then
      echo "# 4) Cockpit и аварийная графика"
      echo "sudo $T --profile $TARGET_PROFILE --dry-run"
      echo "sudo $T --profile $TARGET_PROFILE"
      echo ""
    fi
    if [[ "$TARGET_SSH_MODE" != "no" ]]; then
      echo "# 5) после проверки входа на новый порт"
      echo "sudo $H --profile $TARGET_PROFILE --finalize-ssh-port"
    else
      echo "# Шаг --finalize-ssh-port не нужен: профиль не включает SSH"
    fi
  } | tee -a "$REPORT_FILE"
fi

chmod 600 "$FACTS_FILE" 2>/dev/null || true
chmod 600 "$REPORT_FILE" 2>/dev/null || true

if (( ! FACTS_ONLY )); then
  sec "Итог"
  log "Отчёт: $REPORT_FILE"
  log "Факты: $FACTS_FILE"
  log "Далее: sudo ./settings-security-wizard.sh --profile $TARGET_PROFILE --facts $FACTS_FILE --no-apply"
else
  echo "$FACTS_FILE"
fi
