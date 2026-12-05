#!/usr/bin/env bash
# ============================================================
# settings-find-host.sh v1.0 — поиск хоста в локальной сети
#   ./settings-find-host.sh
#   ./settings-find-host.sh --port 2222 --cidr 192.168.11.0/24
# ============================================================
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=settings-common.sh
source "$SCRIPT_DIR/settings-common.sh"

PORTS="2222 22022 22"
CIDR=""
TIMEOUT="0.4"
PARALLEL=64

usage() {
  cat <<'EOF'
settings-find-host.sh — поиск SSH-хостов в локальной сети (read-only).

  --port "2222 22"    порты для проверки (по умолчанию 2222 22022 22)
  --cidr A.B.C.D/NN   сканировать конкретную сеть
  --timeout <сек>     таймаут соединения (0.4)
  --parallel <N>      одновременных проверок (64)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) shift; PORTS="${1:-}" ;;
    --cidr) shift; CIDR="${1:-}" ;;
    --timeout) shift; TIMEOUT="${1:-0.4}" ;;
    --parallel) shift; PARALLEL="${1:-64}" ;;
    -h|--help) usage; exit 0 ;;
    *) sc_die "Неизвестная опция: $1" ;;
  esac
  shift
done

enum_ips() {
  local cidr="$1" ip="${1%%/*}" p="${1##*/}"
  local n mask net i base
  n="$(sc_ip2int "$ip")"; mask="$(sc_mask_int "$p")"; net=$(( n & mask ))
  if (( p < 24 )); then
    sc_warn "Сеть $cidr крупнее /24 — сканирую /24 вокруг вашего адреса"
    mask="$(sc_mask_int 24)"; net=$(( n & mask )); p=24
  fi
  for (( i=1; i<255; i++ )); do
    base=$(( net + i ))
    printf '%d.%d.%d.%d\n' \
      $(( (base>>24)&255 )) $(( (base>>16)&255 )) $(( (base>>8)&255 )) $(( base&255 ))
  done
}

scan_one() {
  local ip="$1" p
  for p in $PORTS; do
    if timeout "$TIMEOUT" bash -c "exec 3<>/dev/tcp/$ip/$p" 2>/dev/null; then
      printf '%s %s\n' "$ip" "$p"
    fi
  done
}
export -f scan_one
export PORTS TIMEOUT

TARGETS=()
if [[ -n "$CIDR" ]]; then
  TARGETS+=("$CIDR")
else
  while IFS= read -r c; do
    if [[ -n "$c" ]]; then TARGETS+=("$(sc_cidr_network "$c")"); fi
  done < <(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}')
fi
if (( ${#TARGETS[@]} == 0 )); then sc_die "Не удалось определить сеть. Задайте --cidr."; fi

sc_log "Сканирую: ${TARGETS[*]}  порты: $PORTS"
RESULTS=""
for c in "${TARGETS[@]}"; do
  out="$(enum_ips "$c" | xargs -P "$PARALLEL" -I{} bash -c 'scan_one "$@"' _ {} 2>/dev/null || true)"
  if [[ -n "$out" ]]; then RESULTS+="$out"$'\n'; fi
done

if [[ -z "$(sc_trim "$RESULTS")" ]]; then
  sc_warn "Ничего не найдено. Проверьте: кабель, та ли сеть, включён ли хост."
  exit 1
fi

echo ""
printf '%-18s %-7s %s\n' "АДРЕС" "ПОРТ" "ОТПЕЧАТОК HOST-КЛЮЧА"
while read -r ip port; do
  if [[ -z "$ip" ]]; then continue; fi
  fp=""
  if command -v ssh-keyscan >/dev/null 2>&1; then
    fp="$(ssh-keyscan -T 3 -t ed25519 -p "$port" "$ip" 2>/dev/null \
          | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' | head -n1 || true)"
  fi
  printf '%-18s %-7s %s\n' "$ip" "$port" "${fp:-—}"
done <<< "$RESULTS"

cat <<'EOF'

Порт 2222 = initramfs (dropbear), разблокировка:
  ssh -p 2222 root@АДРЕС   →   cryptroot-unlock
Порт 22022/22 = рабочая система.
EOF
