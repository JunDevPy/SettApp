#!/usr/bin/env bash
# ============================================================
# settings-server-tools.sh v1.1 — Cockpit + аварийная графика
#
#   sudo ./settings-server-tools.sh --profile server-1c --print-profile
#   sudo ./settings-server-tools.sh --profile server-1c --dry-run
#   sudo ./settings-server-tools.sh --profile server-1c
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

CLI_PROFILE=""
O_COCKPIT_BIND=""
O_VNC_USER=""
PRINT_ONLY=0
SKIP_COCKPIT=0
SKIP_VNC=0
START_VNC=0
RESET_VNC_PASSWORD=0
RESET_COCKPIT_CERT=0
VNC_DISPLAY=1
VNC_USER=""
VNC_GROUP=""
VNC_HOME=""

usage() {
  cat <<'EOF'
settings-server-tools.sh — Cockpit и аварийная графика для серверного профиля.

  --profile <имя>            server-1c | remote-admin | ...
  --config <файл>            альтернативный profile.conf
  --cockpit-bind <режим>     lan | localhost | all
  --user <имя>               пользователь для VNC-сессии (по умолчанию SUDO_USER)
  --skip-cockpit             не настраивать Cockpit
  --skip-vnc                 не настраивать аварийную графику
  --start-vnc                сразу запустить VNC-сессию
  --reset-vnc-password       перегенерировать пароль VNC
  --reset-cockpit-cert       перегенерировать TLS-сертификат Cockpit
  --print-profile            показать план
  --dry-run                  показать действия, ничего не менять
  --yes                      без подтверждения
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile) shift; CLI_PROFILE="${1:-}" ;;
    --config) shift; SC_PROFILE_FILE="${1:-$SC_PROFILE_FILE}" ;;
    --cockpit-bind) shift; O_COCKPIT_BIND="${1:-}" ;;
    --user) shift; O_VNC_USER="${1:-}" ;;
    --skip-cockpit) SKIP_COCKPIT=1 ;;
    --skip-vnc) SKIP_VNC=1 ;;
    --start-vnc) START_VNC=1 ;;
    --reset-vnc-password) RESET_VNC_PASSWORD=1 ;;
    --reset-cockpit-cert) RESET_COCKPIT_CERT=1 ;;
    --print-profile) PRINT_ONLY=1 ;;
    --dry-run) SC_DRY_RUN=1 ;;
    --yes) SC_ASSUME_YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) sc_die "Неизвестная опция: $1 (--help)" ;;
  esac
  shift
done

sc_resolve_profile "$CLI_PROFILE"
if [[ -n "$O_COCKPIT_BIND" ]]; then COCKPIT_BIND="$O_COCKPIT_BIND"; fi
sc_normalize_choice COCKPIT
VNC_USER="${O_VNC_USER:-${SUDO_USER:-}}"
if [[ "$BOOT_TARGET" == multi-user ]]; then
  SC_APT_OPTS+=(--no-install-recommends)
fi

print_plan() {
  sc_print_profile
  cat <<EOF
Cockpit:             $COCKPIT (bind=$COCKPIT_BIND port=$COCKPIT_PORT)
Аварийная графика:   $REMOTE_GUI (port=$REMOTE_GUI_PORT, user=${VNC_USER:-<не задан>})
Запустить VNC сразу: $START_VNC
============================================================
EOF
}
print_plan
if (( PRINT_ONLY )); then exit 0; fi

sc_require_root
sc_init_log settings-server-tools
sc_confirm "Настроить серверные инструменты профиля '$PROFILE' на хосте '$(hostname -s)'?"
sc_init_backup settings-server-tools

# ------------------------------------------------------------
# Cockpit
# ------------------------------------------------------------
configure_cockpit() {
  if (( SKIP_COCKPIT )) || [[ "$COCKPIT" != yes ]]; then
    sc_log "Cockpit пропущен"
    return 0
  fi
  sc_section "Cockpit"
  sc_load_package_lists cockpit
  sc_apt_install "${SC_PACKAGES[@]}" openssl

  local iface ip bind_ip access_host port origins cgroup
  iface="$(sc_default_iface)"
  ip="$(sc_iface_ip "$iface")"
  port="$COCKPIT_PORT"

  case "$COCKPIT_BIND" in
    localhost) bind_ip="127.0.0.1"; access_host="127.0.0.1" ;;
    all)
      bind_ip="0.0.0.0"
      access_host="${ip:-$(hostname -s)}"
      sc_warn "COCKPIT_BIND=all: слушаем 0.0.0.0. Обязательно ограничьте UFW."
      ;;
    lan|*)
      if [[ -z "$ip" ]]; then
        sc_die "Не удалось определить LAN-адрес для Cockpit. Используйте --cockpit-bind localhost."
      fi
      bind_ip="$ip"; access_host="$ip"
      ;;
  esac

  origins="https://${access_host}:${port} https://$(hostname -s):${port}"
  sc_write_file /etc/cockpit/cockpit.conf 644 <<EOF
# Managed by settings-server-tools.sh
[WebService]
Origins = $origins
AllowUnencrypted = false

[Session]
IdleTimeout = 15
EOF

  local dis=/etc/cockpit/disallowed-users
  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: запрет root в $dis"
  else
    sc_backup "$dis"
    touch "$dis"
    if ! grep -qx 'root' "$dis"; then echo 'root' >> "$dis"; fi
    chmod 644 "$dis"
  fi

  local cert=/etc/cockpit/ws-certs.d/10-server-1c.cert
  local pub=/etc/cockpit/server-1c-public.crt
  if (( RESET_COCKPIT_CERT )) || [[ ! -s "$cert" ]]; then
    if (( SC_DRY_RUN )); then
      sc_log "DRY-RUN: генерация TLS-сертификата Cockpit для $access_host"
    else
      local tmpc tmpk tmpcert
      tmpc="$(mktemp)"; tmpk="$(mktemp)"; tmpcert="$(mktemp)"
      openssl req -x509 -newkey rsa:4096 -sha256 -days 825 -nodes \
        -keyout "$tmpk" -out "$tmpc" \
        -subj "/CN=$(hostname -s)" \
        -addext "subjectAltName=IP:${access_host},DNS:$(hostname -s)" \
        >/dev/null 2>&1
      cat "$tmpc" "$tmpk" > "$tmpcert"
      cgroup=root
      if getent group cockpit-ws >/dev/null 2>&1; then cgroup=cockpit-ws; fi
      install -d -m 755 /etc/cockpit/ws-certs.d
      sc_backup "$cert"
      install -o root -g "$cgroup" -m 640 "$tmpcert" "$cert"
      install -o root -g root -m 644 "$tmpc" "$pub"
      rm -f "$tmpc" "$tmpk" "$tmpcert"
      sc_log "TLS-сертификат: $cert (публичная копия: $pub)"
    fi
  else
    sc_log "TLS-сертификат уже существует: $cert"
  fi

  sc_write_file /etc/systemd/system/cockpit.socket.d/99-server-1c.conf 644 <<EOF
[Socket]
ListenStream=
ListenStream=${bind_ip}:${port}
FreeBind=yes
EOF
  sc_run systemctl daemon-reload
  sc_enable_now cockpit.socket
  sc_run systemctl restart cockpit.socket

  if command -v ufw >/dev/null 2>&1; then
    local cidr
    local -a nets=()
    if [[ -n "$SSH_ALLOW_FROM" ]]; then
      for cidr in $SSH_ALLOW_FROM; do nets+=("$cidr"); done
    else
      nets=(192.168.0.0/16 10.0.0.0/8 172.16.0.0/12)
    fi
    for cidr in "${nets[@]}"; do
      sc_run ufw allow from "$cidr" to any port "$port" proto tcp comment "Cockpit"
    done
  fi

  if (( ! SC_DRY_RUN )); then
    sleep 1
    if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "${bind_ip}:${port}\$|0\.0\.0\.0:${port}\$"; then
      sc_log "Cockpit слушает ${bind_ip}:${port} — OK"
    else
      sc_warn "Cockpit не слушает ${bind_ip}:${port}. Проверьте: systemctl status cockpit.socket"
    fi
  fi
  sc_log "Cockpit URL: https://${access_host}:${port}"
}

# ------------------------------------------------------------
# Аварийная графика: XFCE + TigerVNC на localhost
# ------------------------------------------------------------
find_bin() {
  local n
  for n in "$@"; do
    if command -v "$n" >/dev/null 2>&1; then command -v "$n"; return 0; fi
  done
  return 1
}

configure_vnc() {
  if (( SKIP_VNC )) || [[ "$REMOTE_GUI" != "vnc-xfce" ]]; then
    sc_log "Аварийная графика пропущена (REMOTE_GUI=$REMOTE_GUI)"
    return 0
  fi
  sc_section "Аварийная графика XFCE + TigerVNC"
  sc_load_package_lists remote-gui
  sc_apt_install "${SC_PACKAGES[@]}"

  if [[ -z "$VNC_USER" || "$VNC_USER" == root ]]; then
    sc_die "Задайте обычного пользователя для VNC: --user <имя>"
  fi
  local pwline uid gid home sh n
  pwline="$(getent passwd "$VNC_USER")" || sc_die "Пользователь $VNC_USER не найден"
  IFS=: read -r _ _ uid gid _ home sh <<< "$pwline"
  if (( uid < 1000 || uid >= 65534 )); then
    sc_die "VNC-пользователь должен быть обычным (uid 1000-65533)"
  fi
  case "$sh" in */nologin|*/false|"") sc_die "У $VNC_USER нет валидного шелла" ;; esac
  VNC_GROUP="$(getent group "$gid" | cut -d: -f1)"
  VNC_HOME="$home"
  VNC_DISPLAY=$((REMOTE_GUI_PORT - 5900))
  if (( VNC_DISPLAY < 1 || VNC_DISPLAY > 99 )); then
    sc_die "REMOTE_GUI_PORT=$REMOTE_GUI_PORT вне диапазона 5901-5999"
  fi

  # Имена бинарников в Debian могут быть с префиксом tiger-
  local server_bin passwd_bin
  server_bin="$(find_bin tigervncserver vncserver || true)"
  passwd_bin="$(find_bin tigervncpasswd vncpasswd || true)"
  if [[ -z "$server_bin" ]]; then
    if (( SC_DRY_RUN )); then
      server_bin="/usr/bin/tigervncserver"
      sc_log "DRY-RUN: путь к vncserver определится при применении (ожидается $server_bin)"
    else
      sc_die "Не найден tigervncserver/vncserver. Проверьте: dpkg -L tigervnc-standalone-server | grep bin"
    fi
  fi
  if [[ -z "$passwd_bin" ]]; then
    if (( SC_DRY_RUN )); then
      passwd_bin="/usr/bin/tigervncpasswd"
    else
      sc_die "Не найден tigervncpasswd/vncpasswd для генерации пароля"
    fi
  fi
  sc_log "VNC-сервер: $server_bin"

  local vncdir="$VNC_HOME/.vnc"
  local passfile="$vncdir/passwd"

  if (( SC_DRY_RUN )); then
    sc_log "DRY-RUN: каталог $vncdir (владелец $VNC_USER, 700)"
  else
    install -d -o "$VNC_USER" -g "$VNC_GROUP" -m 700 "$vncdir"
  fi

  sc_write_file "$vncdir/xstartup" 755 "$VNC_USER:$VNC_GROUP" <<'EOF'
#!/bin/sh
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS
export XDG_SESSION_TYPE=x11
exec dbus-launch --exit-with-session startxfce4
EOF

  if (( RESET_VNC_PASSWORD )) || [[ ! -s "$passfile" ]]; then
    if (( SC_DRY_RUN )); then
      sc_log "DRY-RUN: генерация VNC-пароля в $passfile"
    else
      local vnc_pass tmp
      vnc_pass="$(openssl rand -hex 4)"
      tmp="$(mktemp)"
      printf '%s\n' "$vnc_pass" | "$passwd_bin" -f > "$tmp"
      sc_backup "$passfile"
      install -o "$VNC_USER" -g "$VNC_GROUP" -m 600 "$tmp" "$passfile"
      rm -f "$tmp"
      printf '%s\n' "$vnc_pass" > /root/vnc-emergency-password.txt
      chmod 600 /root/vnc-emergency-password.txt
      sc_warn "VNC-пароль сохранён в /root/vnc-emergency-password.txt (только root)."
    fi
  else
    sc_log "VNC-пароль уже задан: $passfile"
  fi

  # Порт выводится из номера дисплея: :1 -> 5901. Штатные пути ~/.vnc.
  sc_write_file /etc/systemd/system/vncserver@.service 644 <<EOF
# Managed by settings-server-tools.sh
[Unit]
Description=TigerVNC emergency desktop on display %i (localhost only)
After=network.target

[Service]
Type=forking
User=$VNC_USER
Group=$VNC_GROUP
WorkingDirectory=$VNC_HOME
ExecStartPre=/bin/sh -c '$server_bin -kill :%i >/dev/null 2>&1 || :'
ExecStart=$server_bin :%i -localhost yes -geometry 1280x800 -depth 24 -SecurityTypes VncAuth
ExecStop=$server_bin -kill :%i
Restart=no

[Install]
WantedBy=multi-user.target
EOF

  # sc_write_file создаёт каталог от root — возвращаем владельца и режим
  if (( ! SC_DRY_RUN )); then
    install -d -o "$VNC_USER" -g "$VNC_GROUP" -m 700 "$vncdir"
  fi

  sc_run systemctl daemon-reload

  if (( START_VNC )); then
    sc_run systemctl start "vncserver@${VNC_DISPLAY}.service"
    if (( ! SC_DRY_RUN )); then
      sleep 2
      if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "127\.0\.0\.1:${REMOTE_GUI_PORT}\$"; then
        sc_log "VNC слушает 127.0.0.1:${REMOTE_GUI_PORT} — OK"
      else
        sc_warn "VNC не слушает 127.0.0.1:${REMOTE_GUI_PORT}. Проверьте: systemctl status vncserver@${VNC_DISPLAY}"
      fi
    fi
  else
    sc_log "VNC настроен, но не запущен (по требованию)."
  fi
}

configure_cockpit
configure_vnc

sc_section "Итог"
cat <<EOF
Профиль:   $PROFILE
Хост:      $(hostname -s)
Лог:       ${SC_LOG_FILE:-<нет>}
Бэкапы:    ${SC_BACKUP_DIR:-<нет>}
Предупреждений: $SC_WARNINGS
EOF

if [[ "$COCKPIT" == yes ]] && (( ! SKIP_COCKPIT )); then
  cat <<EOF

Cockpit:
  URL:      https://$(sc_iface_ip "$(sc_default_iface)"):${COCKPIT_PORT}
  Вход:     обычный пользователь с sudo (root запрещён)
  Сертификат: самоподписанный; публичная копия для импорта:
            /etc/cockpit/server-1c-public.crt
  Проверка: sudo ss -tlnp | grep ${COCKPIT_PORT}
EOF
fi

if [[ "$REMOTE_GUI" == "vnc-xfce" ]] && (( ! SKIP_VNC )); then
  cat <<EOF

Аварийная графика (только localhost, порт в сеть НЕ открыт):
  Запуск:    sudo systemctl start vncserver@${VNC_DISPLAY}
  Остановка: sudo systemctl stop vncserver@${VNC_DISPLAY}
  Пароль:    sudo cat /root/vnc-emergency-password.txt
  Логи:      journalctl -u vncserver@${VNC_DISPLAY} -n 50

  С рабочей машины:
    ssh -p ${SSH_PORT:-22} -L ${REMOTE_GUI_PORT}:127.0.0.1:${REMOTE_GUI_PORT} ${VNC_USER:-user}@$(sc_iface_ip "$(sc_default_iface)")
    vncviewer 127.0.0.1:${REMOTE_GUI_PORT}

  Полноценный KDE на HDMI:
    sudo systemctl isolate graphical.target
EOF
fi
