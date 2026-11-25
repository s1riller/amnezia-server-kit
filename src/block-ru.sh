#!/bin/bash
# Запрет доступа к российским IP для клиентов VPN (Amnezia в Docker).
# Использование: block-ru.sh        — обновить список и включить блокировку
#                block-ru.sh stop   — снять блокировку
#
# Исключения (не блокировать, даже если IP в российском списке): ipset ru_allow —
# встроенные сети мессенджеров (Telegram, Meta) + пользовательский файл allow.txt.
# Нужно, чтобы не рвались звонки Telegram/Instagram через релеи на российских IP.
set -euo pipefail

SET=ru_v4
ALLOW_SET=ru_allow
CACHE=/var/lib/block-ru/ru_v4.txt
ALLOW_FILE=/var/lib/block-ru/allow.txt
URLS=(
  "https://www.ipdeny.com/ipblocks/data/aggregated/ru-aggregated.zone"
  "https://raw.githubusercontent.com/ipverse/rir-ip/master/country/ru/ipv4-aggregated.txt"
  "https://stat.ripe.net/data/country-resource-list/data.json?resource=RU&v4_format=prefix"
)
CIDR_RE='[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(/[0-9]+)?'

# Встроенные исключения: сети Telegram и Meta (Instagram/WhatsApp/Facebook).
# Через них идут звонки; блокировать их нельзя, иначе звонок сбрасывается.
ALLOW_BUILTIN='
91.108.4.0/22
91.108.8.0/22
91.108.12.0/22
91.108.16.0/22
91.108.20.0/22
91.108.56.0/22
95.161.64.0/20
149.154.160.0/20
31.13.24.0/21
31.13.64.0/18
157.240.0.0/16
69.63.176.0/20
66.220.144.0/20
173.252.64.0/18
179.60.192.0/22
185.60.216.0/22
129.134.0.0/16
204.15.20.0/22
45.64.40.0/22
'

WAN=$(ip -4 route show default | awk '{print $5; exit}')
[ -n "$WAN" ] || { echo "Не найден внешний интерфейс" >&2; exit 1; }
if iptables -n -L DOCKER-USER >/dev/null 2>&1; then CHAIN=DOCKER-USER; else CHAIN=FORWARD; fi
# Только НОВЫЕ исходящие соединения: ответы клиентам с российскими IP не трогаем
RULE=(-o "$WAN" -m conntrack --ctstate NEW -m set --match-set "$SET" dst -j REJECT)
# Исключения проверяются РАНЬШE блокировки: трафик к этим сетям пропускаем
ALLOW_RULE=(-o "$WAN" -m set --match-set "$ALLOW_SET" dst -j RETURN)

if [ "${1:-}" = "stop" ]; then
  while iptables -D "$CHAIN" "${ALLOW_RULE[@]}" 2>/dev/null; do :; done
  while iptables -D "$CHAIN" "${RULE[@]}" 2>/dev/null; do :; done
  ipset destroy "$SET" 2>/dev/null || true
  ipset destroy "$ALLOW_SET" 2>/dev/null || true
  echo "Блокировка снята"; exit 0
fi

# 1. Свежий список российских сетей (при неудаче — сохранённый)
mkdir -p "$(dirname "$CACHE")"
TMPF=$(mktemp)
for u in "${URLS[@]}"; do
  if curl -fsSL --max-time 90 "$u" | grep -oE "$CIDR_RE" > "$TMPF" \
     && [ "$(wc -l < "$TMPF")" -gt 1000 ]; then
    mv "$TMPF" "$CACHE"; echo "Источник: $u"; break
  fi
done
rm -f "$TMPF"
[ -s "$CACHE" ] || { echo "Нет списка российских сетей" >&2; exit 1; }

# 2. Атомарно обновляем ipset блокировки
ipset create -exist "$SET" hash:net family inet maxelem 131072
ipset create -exist "${SET}_new" hash:net family inet maxelem 131072
ipset flush "${SET}_new"
sed "s/^/add ${SET}_new /" "$CACHE" | ipset restore -exist
ipset swap "${SET}_new" "$SET"
ipset destroy "${SET}_new"

# 3. ipset исключений: встроенные + пользовательские (allow.txt)
ipset create -exist "$ALLOW_SET" hash:net family inet maxelem 65536
ipset create -exist "${ALLOW_SET}_new" hash:net family inet maxelem 65536
ipset flush "${ALLOW_SET}_new"
{ printf '%s\n' "$ALLOW_BUILTIN"; cat "$ALLOW_FILE" 2>/dev/null || true; } \
  | grep -oE "$CIDR_RE" | sort -u | sed "s/^/add ${ALLOW_SET}_new /" | ipset restore -exist
ipset swap "${ALLOW_SET}_new" "$ALLOW_SET"
ipset destroy "${ALLOW_SET}_new"

# 4. Правила: исключения (RETURN) ВЫШЕ блокировки (REJECT)
iptables -C "$CHAIN" "${RULE[@]}" 2>/dev/null || iptables -I "$CHAIN" 1 "${RULE[@]}"
while iptables -D "$CHAIN" "${ALLOW_RULE[@]}" 2>/dev/null; do :; done
iptables -I "$CHAIN" 1 "${ALLOW_RULE[@]}"

echo "OK: $(wc -l < "$CACHE") сетей RU, исключений $(ipset list "$ALLOW_SET" -t 2>/dev/null | awk '/entries/{print $NF}'), цепочка $CHAIN, интерфейс $WAN"
