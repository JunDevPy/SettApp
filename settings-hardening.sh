#!/usr/bin/env bash
# ============================================================
# settings-hardening.sh v2.1 — на базе settings-common.sh
#
#   sudo ./settings-hardening.sh --profile server-1c --print-profile
#   sudo ./settings-hardening.sh --profile server-1c --dry-run
#   sudo ./settings-hardening.sh --profile server-1c
#   sudo ./settings-hardening.sh --profile server-1c --finalize-ssh-port
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

CLI_PROFILE=""
O_SSH_MODE=""; O_SSH_PASS=""; O_SSH_PORT=""; O_ALLOW_FROM=""; O_ALLOW_USERS=""
O_KDE=""; O_USB=""; O_MAC=""; O_AUDITD=""; O_FIREJAIL=""; O_LYNIS=""; O_RKHUNTER=""
O_IPFWD=""; O_PTRACE=""; O_REBOOT=""
PRINT_ONLY=0; FINALIZE_SSH=0

usage() {
  cat <<'EOF'
settings-hardening.sh — профильное усиление безопасности.

  --profile <имя>            server-1c | remote-admin | laptop-mobile | ...
  --config <файл>            альтернативный profile.conf
  --ssh <yes|no|auto>
  --ssh-password-auth <yes|no|auto>
  --ssh-port <порт>
  --allow-ssh-from "CIDR ..."
  --allow-ssh-users "user ..."
  --kde-connect / --usbguard / --mac-random <yes|no>
  --auditd / --no-auditd
  --firejail / --no-firejail
  --lynis / --no-lynis
  --rkhunter / --no-rkhunter
  --allow-ip-forward / --no-ip-forward
  --ptrace-scope <0-3>
  --auto-reboot / --no-auto-reboot
  --finalize-ssh-port        закрыть старый порт SSH (после проверки нового!)
  --print-profile            только показать рассчитанный профиль
  --dry-run                  показать действия, ничего не менять
  --yes                      без подтверждения
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) shift; CLI_PROFILE="${1:-}" ;;
    --config) shift; SC_PROFILE_FILE="${1:-$SC_PROFILE_FILE}" ;;
    --ssh) shift; O_SSH_MODE="${1:-}" ;;
    --ssh-password-auth) shift; O_SSH_PASS="${1:-}" ;;
    --ssh-port) shift; O_SSH_PORT="${1:-}" ;;
    --allow-ssh-from) shift; O_ALLOW_FROM="${1:-}" ;;
    --allow-ssh-users) shift; O_ALLOW_USERS="${1:-}" ;;
    --kde-connect) shift; O_KDE="${1:-}" ;;
    --usbguard) shift; O_USB="${1:-}" ;;
    --mac-random) shift; O_MAC="${1:-}" ;;
    --auditd) O_AUDITD=yes ;; --no-auditd) O_AUDITD=no ;;
    --firejail) O_FIREJAIL=yes ;; --no-firejail) O_FIREJAIL=no ;;
    --lynis) O_LYNIS=yes ;; --no-lynis) O_LYNIS=no ;;
    --rkhunter) O_RKHUNTER=yes ;; --no-rkhunter) O_RKHUNTER=no ;;
    --allow-ip-forward) O_IPFWD=yes ;; --no-ip-forward) O_IPFWD=no ;;
    --ptrace-scope) shift; O_PTRACE="${1:-}" ;;
    --auto-reboot) O_REBOOT=yes ;; --no-auto-reboot) O_REBOOT=no ;;
    --finalize-ssh-port) FINALIZE_SSH=1 ;;
    --print-profile) PRINT_ONLY=1 ;;
    --dry-run) SC_DRY_RUN=1 ;;
    --yes) SC_ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) sc_die "Неизвестная опция: $1 (--help)" ;;
  esac
  shift
done

ovr() { if [[ -n "$2" ]]; then printf -v "$1" '%s' "$2"; fi; }

sc_resolve_profile "$CLI_PROFILE"
ovr SSH_MODE "$O_SSH_MODE"; ovr SSH_PASSWORD_AUTH "$O_SSH_PASS"; ovr SSH_PORT "$O_SSH_PORT"
ovr SSH_ALLOW_FROM "$O_ALLOW_FROM"; ovr SSH_ALLOW_USERS "$O_ALLOW_USERS"
ovr KDE_CONNECT "$O_KDE"; ovr USBGUARD "$O_USB"; ovr MAC_RANDOM "$O_MAC"
ovr AUDITD "$O_AUDITD"; ovr FIREJAIL "$O_FIREJAIL"; ovr LYNIS "$O_LYNIS"; ovr RKHUNTER "$O_RKHUNTER"
ovr ALLOW_IP_FORWARD "$O_IPFWD"; ovr PTRACE_SCOPE "$O_PTRACE"; ovr AUTO_REBOOT "$O_REBOOT"

for v in SSH_MODE SSH_PASSWORD_AUTH KDE_CONNECT USBGUARD MAC_RANDOM AUDITD FIREJAIL \
         LYNIS RKHUNTER ALLOW_IP_FORWARD AUTO_REBOOT COCKPIT MASK_SLEEP ALLOW_GRUB_EDIT \
         DISABLE_PACKAGEKIT ENABLE_MSFONTS FW_LAN_ONLY; do
  sc_normalize_choice "$v"
done
if [[ "$AUDITD" == auto ]]; then AUDITD=yes; fi
if [[ "$FIREJAIL" == auto ]]; then FIREJAIL=yes; fi
if [[ "$LYNIS" == auto ]]; then LYNIS=yes; fi
if [[ "$RKHUNTER" == auto ]]; then RKHUNTER=no; fi
if [[ "$USBGUARD" == auto ]]; then USBGUARD=no; fi
if [[ "$MAC_RANDOM" == auto ]]; then MAC_RANDOM=no; fi
if [[ "$AUTO_REBOOT" == auto ]]; then AUTO_REBOOT=no; fi
if [[ "$ALLOW_IP_FORWARD" == auto ]]; then
  if sc_has_docker_vm; then ALLOW_IP_FORWARD=yes; else ALLOW_IP_FORWARD=no; fi
fi
if [[ "$KDE_CONNECT" == auto ]]; then
  if sc_has_kde; then KDE_CONNECT=yes; else KDE_CONNECT=no; fi
fi
if ! [[ "$PTRACE_SCOPE" =~ ^[0-3]$ ]]; then PTRACE_SCOPE=1; fi

# ---------- план SSH ----------
detect_ssh_ports() {
  local p=""
  if [[ $EUID -eq 0 ]]; then
    p="$(sshd -T 2>/dev/null | awk '/^port /{print $2}' | sort -un || true)"
  fi
  if [[ -z "$p" ]]; then
    p="$(cat /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null \
         | awk 'tolower($1)=="port"{print $2}' | sort -un || true)"
  fi
  printf '%s\n' "${p:-22}"
}
SSH_LIVE=no
if sc_service_active ssh || sc_service_active sshd || sc_service_active ssh.socket; then
  SSH_LIVE=yes
fi
mapfile -t SSH_CUR_PORTS < <(detect_ssh_ports)
SSH_CURRENT_PORT="${SSH_CUR_PORTS[0]}"
if [[ -z "$SSH_PORT" || "$SSH_PORT" == auto ]]; then SSH_PORT="$SSH_CURRENT_PORT"; fi
if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]]; then
  sc_warn "Порт '$SSH_PORT' некорректен -> $SSH_CURRENT_PORT"
  SSH_PORT="$SSH_CURRENT_PORT"
fi

# Не гасим SSH, если мы сами подключены по SSH.
if [[ "$SSH_MODE" == no && -n "$(sc_ssh_client_ip)" ]]; then
  sc_warn "SSH_MODE=no, но вы подключены по SSH. Отключение пропущено (режим auto)."
  SSH_MODE=auto
fi

SSH_APPLY=no; SSH_ENABLE=no
case "$SSH_MODE" in
  yes)  SSH_APPLY=yes; SSH_ENABLE=yes ;;
  auto) if sc_pkg_installed openssh-server; then SSH_APPLY=yes; SSH_ENABLE=yes; fi ;;
  no)   if sc_pkg_installed openssh-server; then SSH_APPLY=yes; SSH_ENABLE=no; fi ;;
esac

SSH_PASS_EFFECTIVE=yes
if [[ "$SSH_APPLY" == yes ]]; then
  case "$SSH_PASSWORD_AUTH" in
    yes) SSH_PASS_EFFECTIVE=yes ;;
    no)  SSH_PASS_EFFECTIVE=no ;;
    *)
      if sc_has_nonroot_ssh_keys; then
        SSH_PASS_EFFECTIVE=no
      else
        SSH_PASS_EFFECTIVE=yes
        sc_warn "Ключей нет — парольный вход сохранён."
      fi ;;
  esac
fi

declare -a SSH_PORTS_ACTIVE=()
SSH_PORTS_ACTIVE=("$SSH_PORT")
if (( ! FINALIZE_SSH )) && [[ "$SSH_LIVE" == yes ]]; then
  for p in "${SSH_CUR_PORTS[@]}"; do
    if [[ "$p" != "$SSH_PORT" ]]; then SSH_PORTS_ACTIVE+=("$p"); fi
  done
fi

print_plan() {
  sc_print_profile
  cat <<EOF
SSH текущие порты:   $([[ "$SSH_LIVE" == yes ]] && echo "${SSH_CUR_PORTS[*]}" || echo "<sshd не запущен>")
SSH целевой порт:    $SSH_PORT
Порты в работе:      $([[ "$SSH_APPLY" == yes ]] && echo "${SSH_PORTS_ACTIVE[*]}" || echo "<SSH не применяется>")
SSH применить:       $SSH_APPLY / enable=$SSH_ENABLE / пароль=$SSH_PASS_EFFECTIVE
Пользователи с ключами: $(sc_ssh_users_with_keys | tr '\n' ' ')
Режим финализации:   $FINALIZE_SSH
============================================================
EOF
}
print_plan
if (( PRINT_ONLY )); then exit 0; fi

sc_require_root
sc_init_log settings-hardening

# ---------- GUARD-RAILS ----------
sc_section "Предполётные проверки"
if [[ "$SSH_APPLY" == yes ]]; then
  sc_guard_ssh_access "${SSH_PORTS_ACTIVE[*]}" "$SSH_ALLOW_FROM"
  sc_guard_password_auth "$SSH_PASS_EFFECTIVE"
  if [[ -n "$SSH_ALLOW_USERS" && -n "${SUDO_USER:-}" ]]; then
    found=0
    for u in $SSH_ALLOW_USERS; do
      if [[ "$u" == "$SUDO_USER" ]]; then found=1; fi
    done
    if (( ! found )); then
      sc_die "STOP: AllowUsers='$SSH_ALLOW_USERS' не содержит вашего пользователя '$SUDO_USER'."
    fi
  fi
fi
sc_guard_mac_random "$MAC_RANDOM"
if [[ "$ALLOW_GRUB_EDIT" == yes ]]; then
  sc_warn "Разрешена правка GRUB. На машине без рабочего экрана это риск незагрузки."
fi
sc_log "Все проверки пройдены."
if (( SC_DRY_RUN )); then sc_log "DRY-RUN: изменения не вносятся."; fi

sc_confirm "Применить профиль '$PROFILE' на хосте '$(hostname -s)'?"
sc_init_backup settings-hardening

# ---------- пакеты ----------
sc_section "Пакеты"
if [[ "$ENABLE_MSFONTS" == yes ]]; then sc_apt_enable_components contrib; fi
sc_apt_update
sc_apt_upgrade "$APT_UPGRADE_MODE"
sc_load_package_lists security
sc_apt_install "${SC_PACKAGES[@]}"
if [[ "$SSH_ENABLE" == yes ]]; then sc_apt_install '!openssh-server'; fi
if [[ "$AUDITD" == yes ]]; then sc_apt_install auditd; fi
if [[ "$FIREJAIL" == yes ]]; then sc_apt_install firejail; fi
if [[ "$LYNIS" == yes ]]; then sc_apt_install lynis; fi
if [[ "$RKHUNTER" == yes ]]; then sc_apt_install rkhunter; fi
if [[ "$USBGUARD" == yes ]]; then sc_apt_install usbguard; fi
if grep -q GenuineIntel /proc/cpuinfo 2>/dev/null; then sc_apt_install '?intel-microcode'; fi
if grep -q AuthenticAMD /proc/cpuinfo 2>/dev/null; then sc_apt_install '?amd64-microcode'; fi

# ---------- локаль и шрифты ----------
configure_locale() {
  if [[ -z "$LOCALE_DEFAULT" ]]; then return 0; fi
  sc_section "Локаль"
  sc_apt_install '!locales' '!fontconfig' fonts-liberation fonts-dejavu-core
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: locale-gen $LOCALE_DEFAULT"; return 0; fi
  sc_backup /etc/locale.gen
  if ! grep -qE "^${LOCALE_DEFAULT} UTF-8" /etc/locale.gen; then
    sed -i "s/^# *${LOCALE_DEFAULT} UTF-8/${LOCALE_DEFAULT} UTF-8/" /etc/locale.gen
    if ! grep -qE "^${LOCALE_DEFAULT} UTF-8" /etc/locale.gen; then
      echo "${LOCALE_DEFAULT} UTF-8" >> /etc/locale.gen
    fi
  fi
  locale-gen
  update-locale "LANG=$LOCALE_DEFAULT"
  sc_log "Локаль по умолчанию: $LOCALE_DEFAULT"
}

configure_msfonts() {
  if [[ "$ENABLE_MSFONTS" != yes ]]; then return 0; fi
  sc_section "Шрифты MS Core"
  sc_apt_install cabextract xfonts-utils
  if (( SC_DRY_RUN )); then sc_log "DRY-RUN: установка MS Core Fonts"; return 0; fi
  echo "ttf-mscorefonts-installer msttcorefonts/accepted-mscorefonts-eula select true" \
    | debconf-set-selections
  if sc_apt_install '?ttf-mscorefonts-installer'; then
    fc-cache -f >/dev/null 2>&1 || true
    sc_log "Шрифты MS Core обработаны"
  else
    sc_warn "MS Core Fonts не установлены — проверьте contrib и доступность SourceForge"
  fi
}
configure_locale
configure_msfonts

# ---------- обновления ----------
sc_section "Автоматические обновления"
sc_write_file /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::Download-Upgradeable-Packages "1";
APT::Periodic::AutocleanInterval "7";
EOF
reboot_flag=false
if [[ "$AUTO_REBOOT" == yes ]]; then reboot_flag=true; fi
purge_flag=true
if [[ "$BOOT_TARGET" == multi-user ]]; then purge_flag=false; fi
blacklist_block=""
for b in $UNATTENDED_BLACKLIST; do
  blacklist_block+="    \"$b\";"$'\n'
done
sc_write_file /etc/apt/apt.conf.d/99-hardening-unattended 644 <<EOF
Unattended-Upgrade::Automatic-Reboot "$reboot_flag";
Unattended-Upgrade::Remove-Unused-Dependencies "$purge_flag";
Unattended-Upgrade::OnlyOnACPower "false";
Unattended-Upgrade::Package-Blacklist {
$blacklist_block};
EOF
sc_enable_now apt-daily.timer
sc_enable_now apt-daily-upgrade.timer

nr_mode=l
if [[ "$NEEDRESTART_MODE" == auto ]]; then nr_mode=a; fi
sc_write_file /etc/needrestart/conf.d/99-hardening.conf 644 <<EOF
\$nrconf{restart} = '$nr_mode';
\$nrconf{override_rc}{qr(^postgres)} = 0;
\$nrconf{override_rc}{qr(^srv1cv8)} = 0;
EOF

# ---------- sysctl ----------
write_sysctl() {
  local dest="$1"; shift
  local tmp line key
  tmp="$(mktemp)"
  for line in "$@"; do
    key="${line%%=*}"
    if [[ -e "/proc/sys/${key//.//}" ]]; then
      printf '%s\n' "$line" >> "$tmp"
    else
      sc_log "sysctl: нет в ядре, пропущен $key"
    fi
  done
  sc_write_file "$dest" 644 < "$tmp"
  rm -f "$tmp"
}

sc_section "Параметры ядра"
ipf=0
if [[ "$ALLOW_IP_FORWARD" == yes ]]; then ipf=1; fi
tempaddr=2
if [[ "$SYSCTL_PROFILE" == server-1c ]]; then tempaddr=0; fi
if [[ -f /etc/sysctl.d/99-security-profile.conf ]]; then
  sc_backup /etc/sysctl.d/99-security-profile.conf
  sc_run mv /etc/sysctl.d/99-security-profile.conf /etc/sysctl.d/99-security-profile.conf.disabled
  sc_log "Легаси-файл sysctl отключён (перекрывал бы новые)"
fi
write_sysctl /etc/sysctl.d/60-hardening.conf \
  "kernel.kptr_restrict=2" "kernel.dmesg_restrict=1" \
  "kernel.yama.ptrace_scope=$PTRACE_SCOPE" "kernel.sysrq=$SYSRQ" \
  "kernel.randomize_va_space=2" "kernel.unprivileged_bpf_disabled=1" \
  "net.core.bpf_jit_harden=2" "kernel.perf_event_paranoid=3" \
  "kernel.kexec_load_disabled=1" "fs.suid_dumpable=0" \
  "fs.protected_symlinks=1" "fs.protected_hardlinks=1" \
  "fs.protected_fifos=2" "fs.protected_regular=2" \
  "net.ipv4.ip_forward=$ipf" "net.ipv6.conf.all.forwarding=$ipf" \
  "net.ipv4.conf.all.rp_filter=1" "net.ipv4.conf.default.rp_filter=1" \
  "net.ipv4.conf.all.accept_redirects=0" "net.ipv4.conf.default.accept_redirects=0" \
  "net.ipv6.conf.all.accept_redirects=0" "net.ipv6.conf.default.accept_redirects=0" \
  "net.ipv4.conf.all.secure_redirects=0" "net.ipv4.conf.default.secure_redirects=0" \
  "net.ipv4.conf.all.send_redirects=0" "net.ipv4.conf.default.send_redirects=0" \
  "net.ipv4.conf.all.accept_source_route=0" "net.ipv4.conf.default.accept_source_route=0" \
  "net.ipv4.conf.all.log_martians=1" "net.ipv4.tcp_syncookies=1" \
  "net.ipv4.icmp_echo_ignore_broadcasts=1" "net.ipv4.icmp_ignore_bogus_error_responses=1" \
  "net.ipv6.conf.all.use_tempaddr=$tempaddr" "net.ipv6.conf.default.use_tempaddr=$tempaddr"

if [[ "$SYSCTL_PROFILE" == server-1c ]]; then
  write_sysctl /etc/sysctl.d/70-server-1c.conf \
    "vm.swappiness=10" "vm.dirty_background_ratio=5" "vm.dirty_ratio=10" \
    "fs.file-max=1000000" "fs.aio-max-nr=1048576" \
    "net.core.somaxconn=1024" "net.ipv4.tcp_max_syn_backlog=4096" \
    "net.ipv4.tcp_fin_timeout=30" "net.ipv4.tcp_keepalive_time=300" \
    "net.ipv4.tcp_keepalive_intvl=30" "net.ipv4.tcp_keepalive_probes=5" \
    "kernel.sched_autogroup_enabled=0"
fi
sc_run sysctl --system >/dev/null || sc_warn "sysctl --system вернул ошибку"

sc_write_file /etc/modprobe.d/99-hardening.conf 644 <<'EOF'
install cramfs /bin/false
install freevxfs /bin/false
install jffs2 /bin/false
install hfs /bin/false
install hfsplus /bin/false
install dccp /bin/false
install sctp /bin/false
install rds /bin/false
install tipc /bin/false
EOF

# ---------- лимиты, THP ----------
if [[ "$LIMITS_PROFILE" == server-1c ]]; then
  sc_section "Лимиты и THP"
  sc_write_file /etc/systemd/system.conf.d/99-server-1c.conf 644 <<'EOF'
[Manager]
DefaultLimitNOFILE=65536:65536
DefaultLimitNPROC=65536:65536
EOF
  sc_write_file /etc/security/limits.d/99-server-1c.conf 644 <<'EOF'
*    soft nofile 65536
*    hard nofile 65536
root soft nofile 65536
root hard nofile 65536
EOF
  if [[ -d /sys/kernel/mm/transparent_hugepage ]]; then
    sc_write_file /etc/systemd/system/disable-thp.service 644 <<'EOF'
[Unit]
Description=Disable Transparent Huge Pages (PostgreSQL/1C)
DefaultDependencies=no
After=sysinit.target local-fs.target
Before=basic.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'echo never > /sys/kernel/mm/transparent_hugepage/enabled; echo never > /sys/kernel/mm/transparent_hugepage/defrag'
[Install]
WantedBy=basic.target
EOF
    sc_run systemctl daemon-reload
    sc_enable_now disable-thp.service
  fi
fi

# ---------- режим загрузки и питание ----------
sc_section "Режим загрузки и питание"
if [[ "$BOOT_TARGET" == multi-user ]]; then
  sc_run systemctl set-default multi-user.target
  sc_log "Загрузка по умолчанию: multi-user. Графика: systemctl isolate graphical.target"
fi
if [[ "$LID_ACTION" == ignore ]]; then
  sc_write_file /etc/systemd/logind.conf.d/99-server.conf 644 <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
HandleSuspendKey=ignore
HandleHibernateKey=ignore
IdleAction=ignore
EOF
fi
if [[ "$MASK_SLEEP" == yes ]]; then
  for t in sleep.target suspend.target hibernate.target hybrid-sleep.target; do
    sc_mask "$t"
  done
  sc_log "Сон/гибернация заблокированы (закрытие крышки безопасно)"
fi
if [[ "$DISABLE_PACKAGEKIT" == yes ]]; then
  for u in packagekit.service packagekit-offline-update.service; do
    if sc_service_exists "$u"; then sc_disable_now "$u"; sc_mask "$u"; fi
  done
fi

# ---------- UFW (до смены порта SSH!) ----------
configure_ufw() {
  sc_section "Фаервол UFW"
  if ! command -v ufw >/dev/null 2>&1; then sc_warn "ufw отсутствует"; return 0; fi
  sc_enable_now ufw
  sc_run ufw default deny incoming
  sc_run ufw default allow outgoing
  sc_run ufw logging low
  local p cidr net
  if [[ "$SSH_APPLY" == yes ]]; then
    for p in "${SSH_PORTS_ACTIVE[@]}"; do
      if [[ -n "$SSH_ALLOW_FROM" ]]; then
        for cidr in $SSH_ALLOW_FROM; do
          sc_run ufw allow from "$cidr" to any port "$p" proto tcp comment "SSH $p"
        done
      else
        sc_run ufw allow "$p/tcp" comment "SSH $p"
      fi
    done
  fi
  if [[ "$COCKPIT" == yes ]]; then
    for cidr in ${SSH_ALLOW_FROM:-192.168.0.0/16 10.0.0.0/8 172.16.0.0/12}; do
      sc_run ufw allow from "$cidr" to any port "$COCKPIT_PORT" proto tcp comment "Cockpit"
    done
  fi
  if [[ "$KDE_CONNECT" == yes ]]; then
    for net in 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12; do
      sc_run ufw allow from "$net" to any port 1714:1764 proto tcp comment "KDE Connect"
      sc_run ufw allow from "$net" to any port 1714:1764 proto udp comment "KDE Connect"
    done
  fi
  for p in $FW_PORTS_TCP; do
    for cidr in ${SSH_ALLOW_FROM:-0.0.0.0/0}; do
      sc_run ufw allow from "$cidr" to any port "${p//:/:}" proto tcp comment "profile tcp"
    done
  done
  sc_run ufw --force enable
}

# ---------- SSH ----------
ssh_listening() {
  local p="$1"
  ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${p}\$"
}

configure_ssh() {
  sc_section "OpenSSH"
  if [[ "$SSH_APPLY" != yes ]]; then sc_log "SSH не применяется"; return 0; fi
  if ! sc_pkg_installed openssh-server; then sc_warn "openssh-server не установлен"; return 0; fi
  local p tmp ov cfg

  if sc_service_active ssh.socket; then
    sc_log "Обнаружена socket-активация: порты задаются через ssh.socket"
    ov="/etc/systemd/system/ssh.socket.d/99-hardening.conf"
    tmp="$(mktemp)"
    printf '[Socket]\nListenStream=\n' > "$tmp"
    for p in "${SSH_PORTS_ACTIVE[@]}"; do printf 'ListenStream=%s\n' "$p" >> "$tmp"; done
    sc_write_file "$ov" 644 < "$tmp"
    rm -f "$tmp"
    sc_run systemctl daemon-reload
    sc_run systemctl restart ssh.socket
  else
    cfg="/etc/ssh/sshd_config.d/99-hardening.conf"
    tmp="$(mktemp)"
    {
      echo "# Managed by settings-hardening.sh"
      for p in "${SSH_PORTS_ACTIVE[@]}"; do echo "Port $p"; done
      echo "PermitRootLogin no"
      echo "PubkeyAuthentication yes"
      echo "PasswordAuthentication $SSH_PASS_EFFECTIVE"
      echo "KbdInteractiveAuthentication no"
      echo "PermitEmptyPasswords no"
      echo "X11Forwarding no"
      echo "AllowAgentForwarding no"
      echo "AllowTcpForwarding $SSH_TCP_FORWARDING"
      echo "PermitTunnel no"
      echo "MaxAuthTries 3"
      echo "LoginGraceTime 30"
      echo "ClientAliveInterval 300"
      echo "ClientAliveCountMax 2"
      echo "UsePAM yes"
      if [[ "$SSH_PASS_EFFECTIVE" == no ]]; then echo "AuthenticationMethods publickey"; fi
      if [[ -n "$SSH_ALLOW_USERS" ]]; then echo "AllowUsers $SSH_ALLOW_USERS"; fi
    } > "$tmp"
    if ! grep -Eq '^Include /etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config; then
      sc_backup /etc/ssh/sshd_config
      sc_run sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
    fi
    sc_write_file "$cfg" 600 < "$tmp"
    if (( SC_DRY_RUN )); then rm -f "$tmp"; return 0; fi
    if sshd -t; then
      rm -f "$tmp"
      if [[ "$SSH_ENABLE" == yes ]]; then
        sc_enable_now ssh.service
        sc_run systemctl restart ssh.service
      else
        sc_disable_now ssh.service
      fi
    else
      sc_warn "sshd -t провалился — удаляю новый drop-in, сервис не перезапускается."
      sc_warn "Предыдущая конфигурация сохранена в $SC_BACKUP_DIR"
      rm -f "$cfg" "$tmp"
      return 1
    fi
  fi

  if (( SC_DRY_RUN )); then return 0; fi
  sleep 1
  for p in "${SSH_PORTS_ACTIVE[@]}"; do
    if ssh_listening "$p"; then
      sc_log "SSH слушает порт $p — OK"
    else
      sc_warn "Порт $p НЕ слушается!"
    fi
  done
}

configure_fail2ban() {
  sc_section "fail2ban"
  if ! sc_pkg_installed fail2ban; then return 0; fi
  local ports ignore sshd_enabled=false
  ports="$(IFS=,; echo "${SSH_PORTS_ACTIVE[*]}")"
  ignore="127.0.0.1/8 ::1 ${SSH_ALLOW_FROM:-}"
  if [[ "$SSH_ENABLE" == yes ]]; then sshd_enabled=true; fi
  sc_write_file /etc/fail2ban/jail.d/99-hardening.conf 644 <<EOF
[DEFAULT]
ignoreip = $ignore
bantime = 1h
findtime = 10m
maxretry = 5
bantime.increment = true
bantime.maxtime = 1w
banaction = ufw

[sshd]
enabled = $sshd_enabled
port = $ports
backend = systemd
maxretry = 5
EOF
  sc_enable_now fail2ban
  sc_run systemctl restart fail2ban || sc_warn "fail2ban не перезапустился"
}

configure_rest() {
  sc_section "sudo / AppArmor / auditd / права"
  local tmp u
  if command -v visudo >/dev/null 2>&1; then
    tmp="$(mktemp)"
    cat > "$tmp" <<'EOF'
Defaults use_pty
Defaults logfile="/var/log/sudo.log"
Defaults timestamp_timeout=5
Defaults passwd_tries=3
EOF
    if visudo -cf "$tmp" >/dev/null 2>&1; then
      sc_write_file /etc/sudoers.d/99-hardening 440 < "$tmp"
    else
      sc_warn "sudoers не прошёл проверку"
    fi
    rm -f "$tmp"
  fi
  if [[ -f /etc/security/pwquality.conf ]]; then
    sc_backup /etc/security/pwquality.conf
    if ! grep -Eq '^[[:space:]]*minlen' /etc/security/pwquality.conf; then
      sc_run sh -c 'echo "minlen = 12" >> /etc/security/pwquality.conf'
    fi
    if ! grep -Eq '^[[:space:]]*minclass' /etc/security/pwquality.conf; then
      sc_run sh -c 'echo "minclass = 3" >> /etc/security/pwquality.conf'
    fi
  fi
  sc_enable_now apparmor
  if [[ "$ALLOW_GRUB_EDIT" == yes ]]; then
    sc_warn "Правка GRUB запрошена — скрипт её не делает осознанно, выполните вручную"
  else
    sc_log "GRUB не изменяется (AppArmor в Debian 13 включён по умолчанию)"
  fi
  if [[ "$AUDITD" == yes ]] && sc_pkg_installed auditd; then
    sc_write_file /etc/audit/rules.d/99-hardening.rules 640 <<'EOF'
-w /etc/passwd -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/sudoers -p wa -k sudoers
-w /etc/sudoers.d -p wa -k sudoers
-w /etc/ssh/sshd_config -p wa -k sshd
-w /etc/ssh/sshd_config.d -p wa -k sshd
-w /etc/fail2ban -p wa -k fail2ban
-w /etc/ufw -p wa -k firewall
-w /etc/sysctl.d -p wa -k sysctl
EOF
    sc_run augenrules --load || true
    sc_run systemctl enable auditd || true
    sc_run service auditd restart || sc_warn "auditd: перезапуск вручную 'service auditd restart'"
  fi
  sc_run chmod 700 /root
  sc_run chmod 640 /etc/shadow
  sc_run chmod 644 /etc/passwd /etc/group
}

verify_luks_unlock() {
  sc_section "Проверка удалённой разблокировки LUKS"
  if ! sc_pkg_installed dropbear-initramfs; then
    sc_log "dropbear-initramfs не установлен — пропуск"
    return 0
  fi
  local img="/boot/initrd.img-$(uname -r)"
  if [[ ! -f "$img" ]]; then sc_warn "Образ $img не найден"; return 0; fi
  if lsinitramfs "$img" 2>/dev/null | grep -q dropbear; then
    sc_log "dropbear присутствует в initramfs — разблокировка по SSH сохранена"
  else
    sc_warn "КРИТИЧНО: dropbear НЕ найден в initramfs!"
    sc_warn "НЕ перезагружайтесь. Запустите: settings-luks-remote-unlock.sh --verify-only"
  fi
}

# ---------- выполнение ----------
if (( FINALIZE_SSH )); then
  sc_section "Финализация порта SSH"
  if ! ssh_listening "$SSH_PORT"; then
    sc_die "STOP: порт $SSH_PORT не слушается. Сначала проверьте вход на новый порт."
  fi
  if ! configure_ssh; then
    sc_die "Конфигурация SSH отклонена sshd -t. Старый порт оставлен нетронутым."
  fi
  if ! ssh_listening "$SSH_PORT"; then
    sc_die "Порт $SSH_PORT пропал после финализации — проверьте вручную"
  fi
  for p in "${SSH_CUR_PORTS[@]}"; do
    if [[ "$p" != "$SSH_PORT" ]]; then
      sc_run ufw delete allow "$p/tcp" || true
      for cidr in $SSH_ALLOW_FROM; do
        sc_run ufw delete allow from "$cidr" to any port "$p" proto tcp || true
      done
      sc_log "Старый порт $p закрыт в UFW"
    fi
  done
  configure_fail2ban
  sc_log "Готово. SSH работает только на порту $SSH_PORT."
  exit 0
fi

configure_ufw
if ! configure_ssh; then
  sc_warn "SSH не применён (конфиг отклонён). Прежний доступ сохранён, продолжаю остальные шаги."
fi
configure_fail2ban
configure_rest
verify_luks_unlock

sc_section "Итог"
cat <<EOF
Профиль:        $PROFILE
Бэкапы:         $SC_BACKUP_DIR
Лог:            ${SC_LOG_FILE:-<нет>}
SSH порты:      $([[ "$SSH_APPLY" == yes ]] && echo "${SSH_PORTS_ACTIVE[*]}" || echo "<не применялся>")

Проверьте, НЕ закрывая текущую сессию:
  sudo ufw status verbose
  sudo fail2ban-client status sshd
  sudo ss -tlnp | grep ssh
  ssh -p $SSH_PORT ${SUDO_USER:-user}@$(sc_iface_ip "$(sc_default_iface)")

Когда убедились, что вход на $SSH_PORT работает:
  sudo ./settings-hardening.sh --profile $PROFILE --finalize-ssh-port

Аварийная графика:  sudo systemctl isolate graphical.target
Предупреждений:    $SC_WARNINGS
EOF
