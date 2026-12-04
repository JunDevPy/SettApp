#!/usr/bin/env bash
# settings-selftest.sh v1.1 — проверка фундамента. Ничего не изменяет.
set -Eeuo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/settings-common.sh"

FAIL=0
ok()   { printf '  [OK]   %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; FAIL=1; }
info() { printf '  [!]    %s\n' "$*"; }

sc_section "1. Библиотека и детект пакетов"
if sc_pkg_installed dpkg; then
  ok "sc_pkg_installed dpkg = true"
else
  bad "dpkg должен быть установлен"
fi
if sc_pkg_installed nesushchestvuyushchiy-paket-xyz; then
  bad "ложное срабатывание на несуществующем пакете"
else
  ok "несуществующий пакет = false"
fi

sc_section "2. Сетевые вычисления"
if [[ "$(sc_cidr_network 192.168.1.5/24)" == "192.168.1.0/24" ]]; then
  ok "CIDR -> сеть"
else
  bad "CIDR -> сеть"
fi
if sc_ip_in_cidr 192.168.1.50 192.168.1.0/24; then
  ok "IP внутри сети"
else
  bad "IP внутри сети"
fi
if sc_ip_in_cidr 10.0.0.5 192.168.1.0/24; then
  bad "ложное вхождение IP"
else
  ok "IP вне сети"
fi

sc_section "3. Пресеты"
for p in balanced-home-desktop laptop-mobile developer-containers remote-admin \
         media-kiosk gaming-compat strict-security server-1c; do
  if [[ -n "$(sc_find_preset "$p")" ]]; then
    ok "$p"
  else
    bad "$p не найден"
  fi
done

sc_section "4. Доступность пакетов"
CANARY=0
if sc_pkg_available dpkg && sc_pkg_available less; then
  ok "канарейка: dpkg/less доступны"
  CANARY=1
else
  bad "sc_pkg_available сломан: все пакеты будут ложно недоступны"
  info "проверьте: LC_ALL=C apt-cache policy less | head -3"
fi

if [[ "$CANARY" -eq 1 ]]; then
  for f in "$SC_PACKAGES_DIR"/*.list; do
    name="$(basename "$f")"
    miss_req=""
    miss_opt=""
    while IFS= read -r line || [[ -n "$line" ]]; do
      line="$(sc_trim "${line%%#*}")"
      if [[ -z "$line" ]]; then continue; fi
      required=0
      case "$line" in
        '!'*) required=1; line="${line#!}" ;;
        '?'*) line="${line#\?}" ;;
      esac
      if ! sc_pkg_available "$line"; then
        if [[ "$required" -eq 1 ]]; then
          miss_req="$miss_req $line"
        else
          miss_opt="$miss_opt $line"
        fi
      fi
    done < "$f"
    if [[ -n "$miss_req" ]]; then
      bad "$name: ОБЯЗАТЕЛЬНЫЕ недоступны:$miss_req"
    fi
    if [[ -n "$miss_opt" ]]; then
      info "$name: опциональные пропущены:$miss_opt"
    fi
    if [[ -z "$miss_req" && -z "$miss_opt" ]]; then
      ok "$name"
    fi
  done
fi

sc_section "5. Разрешение профиля server-1c"
sc_resolve_profile server-1c
sc_print_profile
sc_load_package_lists

sc_section "6. Регресс: изоляция профилей"
regress_bad=""
if [[ "$SSH_MODE" != "yes" ]];    then regress_bad+=" SSH_MODE=$SSH_MODE"; fi
if [[ "$MAC_RANDOM" != "no" ]];   then regress_bad+=" MAC_RANDOM=$MAC_RANDOM"; fi
if [[ "$FIREJAIL" != "no" ]];     then regress_bad+=" FIREJAIL=$FIREJAIL"; fi
if [[ "$KDE_CONNECT" != "no" ]];  then regress_bad+=" KDE_CONNECT=$KDE_CONNECT"; fi
if [[ -z "$regress_bad" ]]; then
  ok "пресет server-1c не искажён чужим profile.conf"
else
  bad "пресет server-1c искажён:$regress_bad"
fi
if [[ ! -e "$SC_PROFILE_FILE" ]]; then
  info "profile.conf отсутствует — изоляция проверена на чистом пресете"
elif [[ -r "$SC_PROFILE_FILE" ]]; then
  info "profile.conf читается — проверка изоляции полноценная"
else
  info "profile.conf есть, но не читается (нужен sudo) — проверка частичная"
fi

sc_section "7. Валидация IP и детект SSH-клиента"
if sc_is_ipv4 192.168.1.5; then ok "192.168.1.5 распознан"; else bad "192.168.1.5 не распознан"; fi
if sc_is_ipv4 ":0"; then bad ":0 принят за IP"; else ok ":0 отклонён"; fi
if sc_is_ipv4 "(:0)"; then bad "(:0) принят за IP"; else ok "(:0) отклонён"; fi
if sc_is_ipv4 "999.1.1.1"; then bad "999.1.1.1 принят"; else ok "999.1.1.1 отклонён"; fi
cli_ip="$(sc_ssh_client_ip)"
if [[ -z "$cli_ip" ]] || sc_is_ipv4 "$cli_ip"; then
  ok "sc_ssh_client_ip: '${cli_ip:-<пусто>}'"
else
  bad "sc_ssh_client_ip вернул мусор: $cli_ip"
fi

echo ""
if [[ "$FAIL" -ne 0 ]]; then
  echo "ЕСТЬ ОШИБКИ — исправьте перед этапом 2"
  exit 1
fi
echo "Фундамент проверен. Можно строить этапы 2-4."
