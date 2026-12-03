#!/bin/bash
# =====================================================================
#  Amnezia Server Kit — надстройки для сервера Amnezia (AmneziaWG)
#
#  Ставит: блокировку российских IP для клиентов VPN, AdGuard Home
#  (свой DNS, статистика по клиентам, детский режим), запрет SMTP,
#  межсетевой экран, fail2ban, автообновления, BBR и Telegram-бота
#  для управления сервером.
#
#  Нужно: Ubuntu 22.04+ / Debian 12+, AmneziaWG, установленный на этот
#  сервер через приложение Amnezia.
#
#  Запуск (на сервере, от root):
#    bash install-vpn-kit.sh --token <токен бота от @BotFather>
#  Повторный запуск безопасен: обновляет файлы, настройки сохраняются.
#  Удаление:  bash install-vpn-kit.sh --uninstall
# =====================================================================
set -Eeuo pipefail
KIT_VERSION="1.4.1"
AG_IP=172.29.172.253
OPTIONS_FILE=/etc/vpn-kit/options

TOKEN=""; RU_BLOCK=1; RU_DNS=1; ADGUARD=1; AUTO_REBOOT=1; BOT=1; UNINSTALL=0; YES=0; RESTORE=""; RESTORE_PASS=""
NO_AWG_INSTALL=0   # по умолчанию: если контейнера AmneziaWG нет — установить его

# Параметры прошлой установки: повторный запуск (обновление) их не сбрасывает
if [ -r "$OPTIONS_FILE" ]; then
  while IFS='=' read -r k v; do
    case "$k" in
      RU_BLOCK|RU_DNS|ADGUARD|AUTO_REBOOT|BOT|NO_AWG_INSTALL) if [[ "$v" =~ ^[01]$ ]]; then printf -v "$k" '%s' "$v"; fi ;;
    esac
  done < "$OPTIONS_FILE"
fi

usage() { cat <<'EOF'
Использование: bash install-vpn-kit.sh [параметры]

  --token <токен>     токен Telegram-бота от @BotFather
                      (можно задать позже командой: vpn-bot-token <токен>)
  --no-ru-block       не блокировать российские IP-адреса для клиентов VPN
  --no-ru-dns         не блокировать домены .ru/.рф/.su в AdGuard — нужно, если
                      пользователи включат «российские сайты без VPN»
  --no-adguard        не ставить AdGuard Home (свой DNS, фильтрация, детский режим)
  --no-auto-reboot    не перезагружать сервер ночью после обновлений ядра
  --no-bot            не ставить Telegram-бота
  --no-install-awg    не устанавливать AmneziaWG автоматически, если его нет
                      (по умолчанию: при отсутствии контейнера набор ставит AmneziaWG сам)
  --uninstall         удалить Amnezia Server Kit (AmneziaWG и клиенты остаются)
  --restore <файл>    восстановить из зашифрованного бэкапа бота (переезд на новый сервер)
  --pass <пароль>     пароль бэкапа для --restore (иначе спросит)
  -y, --yes           не спрашивать подтверждение (для --uninstall)
  -h, --help          эта справка

Параметры --no-… запоминаются: повторный запуск (обновление) их учитывает.
Включить компонент обратно: --ru-block, --ru-dns, --adguard, --auto-reboot, --bot.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --token)          TOKEN="${2:-}"; shift 2 ;;
    --no-ru-block)    RU_BLOCK=0; shift ;;
    --no-ru-dns)      RU_DNS=0; shift ;;
    --no-adguard)     ADGUARD=0; shift ;;
    --no-auto-reboot) AUTO_REBOOT=0; shift ;;
    --no-bot)         BOT=0; shift ;;
    --no-install-awg) NO_AWG_INSTALL=1; shift ;;
    --install-awg)    NO_AWG_INSTALL=0; shift ;;
    --ru-block)       RU_BLOCK=1; shift ;;
    --ru-dns)         RU_DNS=1; shift ;;
    --adguard)        ADGUARD=1; shift ;;
    --auto-reboot)    AUTO_REBOOT=1; shift ;;
    --bot)            BOT=1; shift ;;
    --uninstall)      UNINSTALL=1; shift ;;
    --restore)        RESTORE="${2:-}"; shift 2 ;;
    --pass)           RESTORE_PASS="${2:-}"; shift 2 ;;
    -y|--yes)         YES=1; shift ;;
    -h|--help)        usage; exit 0 ;;
    *) echo "Неизвестный параметр: $1"; echo; usage; exit 1 ;;
  esac
done

say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '   \033[32m✔\033[0m %s\n' "$*"; }
warn() { printf '   \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1;31m✖ %s\033[0m\n' "$*" >&2; exit 1; }
trap 'die "Ошибка в строке $LINENO: $BASH_COMMAND"' ERR

put() {   # put <путь> <права>  < содержимое
  local dst=$1 mode=$2 tmp
  mkdir -p "$(dirname "$dst")"
  tmp="$dst.vpnkit-tmp"
  cat > "$tmp"
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$dst"
}

# ---------------- встроенные файлы (сгенерировано build.py) ----------------
file_block_ru_sh() {
put /usr/local/sbin/block-ru.sh 755 <<'VPNKIT_EOF_FILE_BLOCK_RU_SH'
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
VPNKIT_EOF_FILE_BLOCK_RU_SH
}

file_block_ru_service() {
put /etc/systemd/system/block-ru.service 644 <<'VPNKIT_EOF_FILE_BLOCK_RU_SERVICE'
[Unit]
Description=Block Russian IPs for VPN clients
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/block-ru.sh

[Install]
WantedBy=multi-user.target docker.service
VPNKIT_EOF_FILE_BLOCK_RU_SERVICE
}

file_block_ru_timer() {
put /etc/systemd/system/block-ru.timer 644 <<'VPNKIT_EOF_FILE_BLOCK_RU_TIMER'
[Unit]
Description=Weekly update of Russian IP list

[Timer]
OnCalendar=weekly
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
VPNKIT_EOF_FILE_BLOCK_RU_TIMER
}

file_vpn_net_sh() {
put /usr/local/sbin/vpn-net.sh 755 <<'VPNKIT_EOF_FILE_VPN_NET_SH'
#!/bin/bash
# Сетевые правила для VPN-клиентов Amnezia (идемпотентно, запускается раз в минуту):
#  1) запрет исходящего SMTP (порт 25) — защита от спама через VPN
#  2) BBR (приложение Amnezia при установке протоколов может включить hybla)
#  3) DNS клиентов -> AdGuard Home; если AdGuard недоступен — перенаправление снимается
#  4) AdGuard видит реальный IP каждого клиента (без маскарада для DNS + обратные маршруты),
#     синхронизация клиентов VPN -> «Клиенты» AdGuard
#  5) детский режим: клиентам из kids-ips.txt закрыт DNS-over-TLS (853), чтобы не обходили фильтр
#  6) клиенты, отключённые в боте (blocked-ips.txt): весь трафик DROP
set -uo pipefail
ADGUARD_IP=172.29.172.253
ADGUARD_NAME=adguardhome
NET=amnezia-dns-net
SYNC=/usr/local/sbin/adguard-sync-clients
KIDS_FILE=/var/lib/vpn-bot/kids-ips.txt

WAN=$(ip -4 route show default | awk '{print $5; exit}')
[ -n "$WAN" ] || { echo "Не найден внешний интерфейс" >&2; exit 1; }

# 1. SMTP
if iptables -n -L DOCKER-USER >/dev/null 2>&1; then CHAIN=DOCKER-USER; else CHAIN=FORWARD; fi
SMTP=(-o "$WAN" -p tcp --dport 25 -j REJECT --reject-with tcp-reset)
iptables -C "$CHAIN" "${SMTP[@]}" 2>/dev/null || iptables -I "$CHAIN" 1 "${SMTP[@]}"

# 2. BBR
[ "$(sysctl -n net.ipv4.tcp_congestion_control)" = bbr ] || sysctl -q -w net.ipv4.tcp_congestion_control=bbr

# 3. Жив ли AdGuard
ag_ok=0
if [ "$(docker inspect -f '{{.State.Running}}' "$ADGUARD_NAME" 2>/dev/null)" = true ] \
   && timeout 2 bash -c "</dev/tcp/$ADGUARD_IP/53" 2>/dev/null; then ag_ok=1; fi
AG_PID=$(docker inspect -f '{{.State.Pid}}' "$ADGUARD_NAME" 2>/dev/null || echo 0)
BRIDGE=$(docker network inspect -f '{{index .Options "com.docker.network.bridge.name"}}' "$NET" 2>/dev/null)
[ -n "$BRIDGE" ] || BRIDGE=amn0

# Синхронизация клиентов с AdGuard (обновляет и список детского режима)
if [ "$ag_ok" = 1 ] && [ -x "$SYNC" ]; then "$SYNC" || true; fi
KIDS=$(grep -E '^[0-9.]+$' "$KIDS_FILE" 2>/dev/null | tr '\n' ' ')
BLOCKED=$(grep -E '^[0-9.]+$' /var/lib/vpn-bot/blocked-ips.txt 2>/dev/null | tr '\n' ' ')

# Собираем VPN-интерфейсы: контейнер, интерфейс, подсеть клиентов, IP контейнера в сети Amnezia
ENTRIES=()
for c in $(docker ps --format '{{.Names}}' | grep '^amnezia-' | grep -v '^amnezia-dns'); do
  CIP=$(docker inspect -f "{{with index .NetworkSettings.Networks \"$NET\"}}{{.IPAddress}}{{end}}" "$c" 2>/dev/null)
  for ifc in $(docker exec "$c" ls /sys/class/net 2>/dev/null | grep -E '^(awg|wg|tun)[0-9]+$'); do
    SUBNET=$(docker exec "$c" ip -4 route show dev "$ifc" proto kernel 2>/dev/null | awk '{print $1; exit}')
    ENTRIES+=("$c|$ifc|$SUBNET|$CIP")
  done
done
DUPS=$(printf '%s\n' "${ENTRIES[@]}" | cut -d'|' -f3 | grep . | sort | uniq -d)

for e in "${ENTRIES[@]}"; do
  IFS='|' read -r c ifc SUBNET CIP <<< "$e"

  # 3. DNS -> AdGuard
  for p in udp tcp; do
    R=(PREROUTING -i "$ifc" -p "$p" --dport 53 -j DNAT --to-destination "$ADGUARD_IP:53")
    if [ "$ag_ok" = 1 ]; then
      docker exec "$c" iptables -t nat -C "${R[@]}" 2>/dev/null || {
        docker exec "$c" iptables -t nat -I "${R[@]}" && echo "DNS-редирект включён: $c/$ifc/$p"; }
    else
      while docker exec "$c" iptables -t nat -D "${R[@]}" 2>/dev/null; do echo "DNS-редирект снят (AdGuard недоступен): $c/$ifc/$p"; done
    fi
  done

  # 4. Реальные IP клиентов в AdGuard (если подсеть уникальна и контейнер в сети Amnezia)
  if [ -n "$SUBNET" ] && [ -n "$CIP" ] && ! grep -qxF "$SUBNET" <<< "$DUPS"; then
    ip route replace "$SUBNET" via "$CIP" dev "$BRIDGE"                       # запасной путь через хост
    [ "$AG_PID" -gt 0 ] 2>/dev/null && nsenter -t "$AG_PID" -n ip route replace "$SUBNET" via "$CIP"
    X=(POSTROUTING -s "$SUBNET" -d "$ADGUARD_IP" -j RETURN)
    docker exec "$c" iptables -t nat -C "${X[@]}" 2>/dev/null || {
      docker exec "$c" iptables -t nat -I "${X[@]}" && echo "AdGuard видит IP клиентов: $c/$SUBNET"; }
  fi

  # 5. Детский режим: запрет DNS-over-TLS/QUIC (853); 6. отключённые в боте клиенты: DROP
  docker exec "$c" sh -c '
    iptables -N VPN-KIDS 2>/dev/null
    iptables -C FORWARD -i '"$ifc"' -j VPN-KIDS 2>/dev/null || iptables -I FORWARD -i '"$ifc"' -j VPN-KIDS
    iptables -F VPN-KIDS
    for ip in '"$KIDS"'; do
      iptables -A VPN-KIDS -s "$ip" -p tcp --dport 853 -j REJECT --reject-with tcp-reset
      iptables -A VPN-KIDS -s "$ip" -p udp --dport 853 -j REJECT
    done
    iptables -N VPN-BLOCK 2>/dev/null
    iptables -C FORWARD -i '"$ifc"' -j VPN-BLOCK 2>/dev/null || iptables -I FORWARD -i '"$ifc"' -j VPN-BLOCK
    iptables -F VPN-BLOCK
    for ip in '"$BLOCKED"'; do iptables -A VPN-BLOCK -s "$ip" -j DROP; done' 2>/dev/null
done
exit 0
VPNKIT_EOF_FILE_VPN_NET_SH
}

file_vpn_net_service() {
put /etc/systemd/system/vpn-net.service 644 <<'VPNKIT_EOF_FILE_VPN_NET_SERVICE'
[Unit]
Description=VPN network rules (SMTP block, DNS->AdGuard, BBR)
After=docker.service network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/vpn-net.sh
LogLevelMax=notice

[Install]
WantedBy=multi-user.target docker.service
VPNKIT_EOF_FILE_VPN_NET_SERVICE
}

file_vpn_net_timer() {
put /etc/systemd/system/vpn-net.timer 644 <<'VPNKIT_EOF_FILE_VPN_NET_TIMER'
[Unit]
Description=Re-apply VPN network rules every minute

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
AccuracySec=5s

[Install]
WantedBy=timers.target
VPNKIT_EOF_FILE_VPN_NET_TIMER
}

file_adguard_sync_clients() {
put /usr/local/sbin/adguard-sync-clients 700 <<'VPNKIT_EOF_FILE_ADGUARD_SYNC_CLIENTS'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Синхронизация клиентов VPN (AmneziaWG / WireGuard) с «Постоянными клиентами» AdGuard Home.

Каждый VPN-клиент становится клиентом AdGuard со своим IP (10.8.1.x) и именем из приложения Amnezia,
поэтому в AdGuard видна статистика и можно задавать настройки для каждого отдельно.
 - новый клиент VPN      -> добавляется в AdGuard (обычный режим)
 - клиент удалён          -> удаляется из AdGuard
 - IP отдан другому ключу -> старые настройки сбрасываются (детский режим не «переезжает» к другому человеку)
 - переименован в Amnezia -> переименовывается, если имя не меняли вручную в AdGuard
Также пишет IP клиентов в детском режиме в /var/lib/vpn-bot/kids-ips.txt (для vpn-net.sh).
"""
import base64
import fcntl
import json
import os
import subprocess
import sys
import urllib.request

ADGUARD = "http://172.29.172.253"
CRED = "/root/adguard-admin.txt"
STATE = "/var/lib/vpn-bot/adguard-clients.json"
KIDS = "/var/lib/vpn-bot/kids-ips.txt"
LOCK = "/run/adguard-sync.lock"
PROBES = [("/opt/amnezia/awg", "awg0.conf"), ("/opt/amnezia/wireguard", "wg0.conf")]
SAFESEARCH_OFF = {"enabled": False, "bing": True, "duckduckgo": True, "ecosia": True, "google": True,
                  "pixabay": True, "yandex": True, "youtube": True}


def sh(*cmd):
    p = subprocess.run(cmd, capture_output=True, text=True, timeout=30, stdin=subprocess.DEVNULL)
    return p.returncode, p.stdout


def ag(method, path, data=None):
    creds = {}
    with open(CRED, encoding="utf-8") as f:
        for line in f:
            if ":" in line:
                k, v = line.split(":", 1)
                creds[k.strip()] = v.strip()
    auth = base64.b64encode(("%s:%s" % (creds.get("Login", "admin"), creds.get("Password", ""))).encode()).decode()
    req = urllib.request.Request(ADGUARD + path, method=method,
                                 data=json.dumps(data).encode() if data is not None else None,
                                 headers={"Content-Type": "application/json", "Authorization": "Basic " + auth})
    with urllib.request.urlopen(req, timeout=10) as r:
        body = r.read()
    try:
        return json.loads(body) if body else {}
    except ValueError:
        return {}


def vpn_peers():
    """-> {ip: (public_key, name)} по всем VPN-контейнерам Amnezia"""
    _, out = sh("docker", "ps", "--format", "{{.Names}}")
    peers = {}
    for c in out.split():
        if not c.startswith("amnezia-") or c.startswith("amnezia-dns"):
            continue
        for d, f in PROBES:
            rc, conf = sh("docker", "exec", c, "cat", "%s/%s" % (d, f))
            if rc != 0:
                continue
            rc, tbl = sh("docker", "exec", c, "cat", d + "/clientsTable")
            names = {}
            if rc == 0 and tbl.strip():
                try:
                    names = {x.get("clientId"): (x.get("userData") or {}).get("clientName")
                             for x in json.loads(tbl)}
                except ValueError:
                    pass
            pub = None
            for line in conf.splitlines():
                s = line.strip()
                if s.startswith("["):
                    pub = None
                    continue
                k, _, v = s.partition("=")
                k, v = k.strip(), v.strip()
                if k == "PublicKey":
                    pub = v
                elif k == "AllowedIPs" and pub:
                    ip = v.split(",")[0].strip().split("/")[0]
                    name = " ".join((names.get(pub) or "VPN %s" % ip).split())[:60]
                    peers[ip] = (pub, name)
    return peers


def new_client(name, ip):
    return {"name": name, "ids": [ip], "tags": [], "use_global_settings": True,
            "use_global_blocked_services": True, "filtering_enabled": True, "parental_enabled": False,
            "safebrowsing_enabled": False, "safe_search": dict(SAFESEARCH_OFF), "blocked_services": [],
            "upstreams": [], "ignore_querylog": False, "ignore_statistics": False}


def write_if_changed(path, text):
    try:
        with open(path, encoding="utf-8") as f:
            if f.read() == text:
                return
    except FileNotFoundError:
        pass
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def main():
    os.makedirs(os.path.dirname(STATE), exist_ok=True)
    with open(LOCK, "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        peers = vpn_peers()
        try:
            with open(STATE, encoding="utf-8") as f:
                state = json.load(f)
        except (FileNotFoundError, ValueError):
            state = {}
        clients = ag("GET", "/control/clients").get("clients") or []

        def by_ip(ip):
            return next((c for c in clients if ip in (c.get("ids") or [])), None)

        used = {c["name"] for c in clients}

        # 1. клиенты, которых больше нет в VPN (или IP достался другому ключу)
        for ip, st in list(state.items()):
            if ip not in peers or peers[ip][0] != st.get("pub"):
                c = by_ip(ip)
                if c:
                    ag("POST", "/control/clients/delete", {"name": c["name"]})
                    clients.remove(c)
                    used.discard(c["name"])
                    print("removed:", c["name"], ip)
                del state[ip]

        # 2. новые и переименованные
        for ip, (pub, want) in sorted(peers.items()):
            c = by_ip(ip)
            st = state.get(ip)
            if c is None:
                name = want if want not in used else "%s (%s)" % (want, ip)
                obj = new_client(name, ip)
                ag("POST", "/control/clients/add", obj)
                clients.append(obj)
                used.add(name)
                state[ip] = {"pub": pub, "name": name}
                print("added:", name, ip)
            elif st is None:
                state[ip] = {"pub": pub, "name": c["name"]}          # уже был в AdGuard — берём под управление
            elif c["name"] != st["name"]:
                st["name"] = c["name"]                                 # переименован вручную в AdGuard — не трогаем
            elif want != c["name"] and want not in used:
                data = dict(c)
                data["name"] = want
                ag("POST", "/control/clients/update", {"name": c["name"], "data": data})
                used.discard(c["name"])
                used.add(want)
                st["name"] = want
                print("renamed:", c["name"], "->", want)

        write_if_changed(STATE, json.dumps(state, indent=2, ensure_ascii=False, sort_keys=True))
        kids = sorted(ip for ip in peers
                      if (by_ip(ip) or {}).get("parental_enabled") and not (by_ip(ip) or {}).get("use_global_settings", True))
        write_if_changed(KIDS, "".join(ip + "\n" for ip in kids))


if __name__ == "__main__":
    try:
        main()
    except Exception as ex:
        print("adguard-sync-clients:", ex, file=sys.stderr)
        sys.exit(1)
VPNKIT_EOF_FILE_ADGUARD_SYNC_CLIENTS
}

file_bot_py() {
put /opt/vpn-bot/bot.py 644 <<'VPNKIT_EOF_FILE_BOT_PY'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
Telegram-панель управления VPN-сервером (Amnezia / AmneziaWG 2).

Только стандартная библиотека Python.
Конфиг:  /etc/vpn-bot/config.json  {"token": "...", "admins": [id, ...], "setup_code": "..."}
Данные:  /var/lib/vpn-bot/  (конфиги созданных клиентов, резервные копии)
"""
import base64
import collections
import fcntl
import html
import http.server
import ipaddress
import json
import math
import os
import re
import shutil
import socket
import struct
import subprocess
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
import uuid
import zlib

CONFIG_PATH = os.environ.get("VPN_BOT_CONFIG", "/etc/vpn-bot/config.json")
KIT_OPTIONS = "/etc/vpn-kit/options"   # параметры установки (их учитывает повторный запуск установщика)
DATA_DIR = "/var/lib/vpn-bot"
CLIENTS_DIR = os.path.join(DATA_DIR, "clients")
BACKUP_DIR = os.path.join(DATA_DIR, "backup")
TRAFFIC_PATH = os.path.join(DATA_DIR, "traffic.json")   # помесячный учёт, пишется часто — отдельно от config.json

GB = 1024 ** 3

AWG_CONTAINER = "amnezia-awg2"
AWG_DIR = "/opt/amnezia/awg"
AWG_CONF = AWG_DIR + "/awg0.conf"
AWG_TABLE = AWG_DIR + "/clientsTable"
AWG_PSK = AWG_DIR + "/wireguard_psk.key"
AWG_SERVER_PUB = AWG_DIR + "/wireguard_server_public_key.key"
AWG_IF = "awg0"
CLIENT_DNS = "1.1.1.1, 1.0.0.1"   # всё равно перенаправляется в AdGuard на сервере
CLIENT_MTU = "1376"
ONLINE_SEC = 180                   # «онлайн», если рукопожатие было не раньше N секунд назад
XRAY_ONLINE_SEC = 120              # окно «онлайн» для XRay короче: нет постоянного туннеля,
                                   # сигнал — свежий трафик, поэтому состояние чуть запаздывает
REPORT_HOUR = 9                    # час отправки регулярного отчёта (время сервера)

ADGUARD_CONTAINER = "adguardhome"
ADGUARD_IP = "172.29.172.253"
ADGUARD_CRED = "/root/adguard-admin.txt"
RU_DNS_RULES = ["||ru^", "||xn--p1ai^", "||su^"]
RU_DNS_COMMENT = "! Российские доменные зоны (дополнение к блокировке по IP)"

RU_SCRIPT = "/usr/local/sbin/block-ru.sh"
RU_CACHE = "/var/lib/block-ru/ru_v4.txt"
RU_ALLOW_FILE = "/var/lib/block-ru/allow.txt"   # пользовательские исключения из блокировки RU
VPN_NET_SCRIPT = "/usr/local/sbin/vpn-net.sh"
SYNC_SCRIPT = "/usr/local/sbin/adguard-sync-clients"
SAFESEARCH_ALL = {"bing": True, "duckduckgo": True, "ecosia": True, "google": True,
                  "pixabay": True, "yandex": True, "youtube": True}
AG_STATE = os.path.join(DATA_DIR, "adguard-clients.json")
AG_LOCK = "/run/adguard-sync.lock"
BLOCKED_FILE = os.path.join(DATA_DIR, "blocked-ips.txt")   # читает vpn-net.sh

# Обнаружение одного конфига на нескольких устройствах
SHARE_POLL = 3            # опрос состояния клиентов, сек
SHARE_WINDOW = 300        # окно анализа, сек
# Эксперимент (за 5 мин): 1 устройство — 0 смен адреса / 3 рукопожатия;
# 2 устройства — от 4 / 10 (одно активно, другое в фоне) до 38 / 14 (оба активны).
SHARE_MIN_EP_CHANGES = 3  # смен адреса за окно И …
SHARE_MIN_HANDSHAKES = 7  # … рукопожатий за окно
SHARE_EP_ALONE = 10       # или столько смен адреса без учёта рукопожатий
SHARE_REALERT = 3600      # повторное уведомление по тому же клиенту — не чаще раза в час
SHARE_MUTE = 86400        # «Игнорировать» — на сутки

e = html.escape


def log(*a):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), *a, flush=True)


# ====================== конфиг ======================
def load_cfg():
    with open(CONFIG_PATH, encoding="utf-8") as f:
        return json.load(f)


CFG = load_cfg()
ADMINS = set(int(x) for x in CFG.get("admins", []))
API = "https://api.telegram.org/bot%s/" % CFG.get("token", "")

# Параметры AmneziaWG определяет установщик (install-vpn-kit.sh) и пишет в конфиг
AWG_CONTAINER = CFG.get("awg_container", AWG_CONTAINER)
AWG_DIR = CFG.get("awg_dir", AWG_DIR)
AWG_IF = CFG.get("awg_if", AWG_IF)
AWG_CONF = "%s/%s.conf" % (AWG_DIR, AWG_IF)
AWG_TABLE = AWG_DIR + "/clientsTable"
AWG_PSK = AWG_DIR + "/wireguard_psk.key"
AWG_SERVER_PUB = AWG_DIR + "/wireguard_server_public_key.key"


def save_cfg():
    CFG["admins"] = sorted(ADMINS)
    tmp = CONFIG_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(CFG, f, indent=2, ensure_ascii=False)
    os.chmod(tmp, 0o600)
    os.replace(tmp, CONFIG_PATH)


def set_kit_option(key, value):
    """Запомнить выбор из меню бота, чтобы обновление установщиком его не сбросило."""
    try:
        with open(KIT_OPTIONS, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return   # установка версии 1.0 — файла параметров ещё нет
    out, found = [], False
    for line in lines:
        if line.split("=", 1)[0] == key:
            line, found = "%s=%s" % (key, value), True
        out.append(line)
    if not found:
        out.append("%s=%s" % (key, value))
    tmp = KIT_OPTIONS + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("\n".join(out) + "\n")
    os.chmod(tmp, 0o644)
    os.replace(tmp, KIT_OPTIONS)


# ====================== данные по клиентам (срок, лимит) ======================
# В config.json под ключом "clients": {pub: {"expires": "YYYY-MM-DD"|None,
#   "limit_gb": число|None, "auto_off": "expired"|"limit"|None, "warned": "YYYY-MM-DD"|None}}
def cdata(pub):
    return CFG.get("clients", {}).get(pub, {})


def set_cdata(pub, **kw):
    c = CFG.setdefault("clients", {}).setdefault(pub, {})
    for k, v in kw.items():
        if v is None and k in c:
            del c[k]
        elif v is not None:
            c[k] = v
    if not c:
        CFG["clients"].pop(pub, None)
    save_cfg()


def client_proto(pub):
    """Тип подключения клиента: 'xray' (самостоятельный XRay-клиент) или 'awg' (AmneziaWG-пир)."""
    return "xray" if cdata(pub).get("proto") == "xray" else "awg"


# ====================== помесячный учёт трафика ======================
def cur_month():
    return time.strftime("%Y-%m")


def load_traffic():
    try:
        with open(TRAFFIC_PATH, encoding="utf-8") as f:
            t = json.load(f)
        return t if isinstance(t, dict) else {}
    except (FileNotFoundError, ValueError):
        return {}


def save_traffic(t):
    tmp = TRAFFIC_PATH + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(t, f, ensure_ascii=False)
    os.chmod(tmp, 0o600)
    os.replace(tmp, TRAFFIC_PATH)


def account_delta(prev_raw, cur_raw):
    """Прирост счётчика с учётом обнуления (перезапуск контейнера сбрасывает счётчики awg в 0)."""
    return cur_raw - prev_raw if cur_raw >= prev_raw else cur_raw


def roll_month(entry, month, cur_rx, cur_tx):
    """Обновить запись трафика одного клиента (AmneziaWG). Новый месяц (или первая запись) — с нуля.
    Счётчики XRay (last_xr_*) переносятся как есть — их обновляет account_xray()."""
    if not entry or entry.get("month") != month:
        return {"month": month, "rx": 0, "tx": 0, "last_rx": cur_rx, "last_tx": cur_tx}
    out = {"month": month,
           "rx": entry["rx"] + account_delta(entry["last_rx"], cur_rx),
           "tx": entry["tx"] + account_delta(entry["last_tx"], cur_tx),
           "last_rx": cur_rx, "last_tx": cur_tx}
    for k in ("last_xr_up", "last_xr_dn"):
        if k in entry:
            out[k] = entry[k]
    return out


def used_bytes(pub, traffic=None):
    """Трафик клиента за текущий месяц (rx+tx), байт."""
    t = (traffic if traffic is not None else load_traffic()).get(pub)
    if not t or t.get("month") != cur_month():
        return 0
    return t.get("rx", 0) + t.get("tx", 0)


_xray_active = {}   # pub -> unix ts последней активности по XRay (для онлайна/последнего подключения)


def account_xray(traffic, month, stats):
    """Добавить прирост трафика XRay (per-user StatsService) в помесячный учёт traffic (на месте).
    stats: {email: {'up','down'}}. -> (set активных pub, был_ли_изменён_traffic)."""
    active, changed = set(), False
    for pub in CFG.get("clients", {}):
        if not cdata(pub).get("xray_uuid"):
            continue
        st = stats.get(xray_email(pub))
        if not st:
            continue
        up, dn = st.get("up", 0), st.get("down", 0)
        e = traffic.get(pub)
        if not e or e.get("month") != month:
            e = {"month": month, "rx": 0, "tx": 0, "last_rx": 0, "last_tx": 0}
            traffic[pub] = e
        if "last_xr_up" not in e:        # первая фиксация — только база, без прироста
            e["last_xr_up"], e["last_xr_dn"] = up, dn
            changed = True
            continue
        d_up = account_delta(e["last_xr_up"], up)
        d_dn = account_delta(e["last_xr_dn"], dn)
        if d_up or d_dn:
            e["rx"] += d_up
            e["tx"] += d_dn
            active.add(pub)
        if e["last_xr_up"] != up or e["last_xr_dn"] != dn:
            e["last_xr_up"], e["last_xr_dn"] = up, dn
            changed = True
    return active, changed


def account_traffic():
    """Снять счётчики (AmneziaWG + XRay) и обновить помесячный учёт. -> {pub: использовано_байт}."""
    dump = awg_dump()
    traffic = load_traffic()
    month = cur_month()
    changed = False
    for pub, d in dump.items():
        new = roll_month(traffic.get(pub), month, d.get("rx", 0), d.get("tx", 0))
        if new != traffic.get(pub):
            traffic[pub] = new
            changed = True
    if xray_installed():
        try:
            active, xr_changed = account_xray(traffic, month, xray_stats())
            changed = changed or xr_changed
            now = time.time()
            for pub in active:
                _xray_active[pub] = now
        except Exception:
            log("account_xray:", traceback.format_exc())
    if changed:
        save_traffic(traffic)
    return {pub: (t.get("rx", 0) + t.get("tx", 0)) for pub, t in traffic.items() if t.get("month") == month}


# ====================== Telegram API ======================
def tg(method, params=None, files=None, timeout=30):
    url = API + method
    params = {k: v for k, v in (params or {}).items() if v is not None}
    if files:
        boundary = uuid.uuid4().hex
        body = bytearray()
        for k, v in params.items():
            if isinstance(v, (dict, list)):
                v = json.dumps(v, ensure_ascii=False)
            body += ('--%s\r\nContent-Disposition: form-data; name="%s"\r\n\r\n%s\r\n'
                     % (boundary, k, v)).encode()
        for k, (fname, data, ctype) in files.items():
            body += ('--%s\r\nContent-Disposition: form-data; name="%s"; filename="%s"\r\n'
                     'Content-Type: %s\r\n\r\n' % (boundary, k, fname, ctype)).encode()
            body += data + b"\r\n"
        body += ("--%s--\r\n" % boundary).encode()
        req = urllib.request.Request(url, data=bytes(body), headers={
            "Content-Type": "multipart/form-data; boundary=" + boundary})
    else:
        req = urllib.request.Request(url, data=json.dumps(params).encode(),
                                     headers={"Content-Type": "application/json"})
    for attempt in range(3):   # обрывы связи с Telegram бывают — повторяем
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.loads(r.read())
        except urllib.error.HTTPError as ex:
            try:
                return json.loads(ex.read())
            except Exception:
                return {"ok": False, "description": str(ex)}
        except (urllib.error.URLError, OSError) as ex:
            if attempt == 2:
                return {"ok": False, "description": "network: %s" % ex}
            time.sleep(1 + attempt)


def kb_markup(kb):
    return {"inline_keyboard": kb} if kb else None


def send(chat, text, kb=None):
    r = tg("sendMessage", {"chat_id": chat, "text": text, "parse_mode": "HTML",
                           "disable_web_page_preview": True, "reply_markup": kb_markup(kb)})
    if not r.get("ok"):
        log("sendMessage failed:", r.get("description"))
    return r


def edit(chat, mid, text, kb=None):
    r = tg("editMessageText", {"chat_id": chat, "message_id": mid, "text": text,
                               "parse_mode": "HTML", "disable_web_page_preview": True,
                               "reply_markup": kb_markup(kb)})
    if not r.get("ok") and "not modified" not in r.get("description", ""):
        send(chat, text, kb)


def send_file(chat, fname, data, caption=None, ctype="text/plain"):
    return tg("sendDocument", {"chat_id": chat, "caption": caption, "parse_mode": "HTML"},
              files={"document": (fname, data, ctype)}, timeout=60)


def send_photo(chat, data, caption=None):
    return tg("sendPhoto", {"chat_id": chat, "caption": caption, "parse_mode": "HTML"},
              files={"photo": ("qr.png", data, "image/png")}, timeout=60)


def notify_admins(text):
    for a in ADMINS:
        send(a, text)


# ====================== shell ======================
def run(cmd, inp=None, timeout=60, env=None):
    kw = {"input": inp} if inp is not None else {"stdin": subprocess.DEVNULL}
    if env is not None:
        kw["env"] = env
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, **kw)
        return p.returncode, p.stdout, p.stderr
    except subprocess.TimeoutExpired:
        return 124, "", "timeout"
    except FileNotFoundError as ex:
        return 127, "", str(ex)


def dexec(*args, inp=None, timeout=30):
    cmd = ["docker", "exec"] + (["-i"] if inp is not None else []) + [AWG_CONTAINER] + list(args)
    return run(cmd, inp=inp, timeout=timeout)


# ====================== форматирование ======================
def hb(n):
    n = float(n or 0)
    for u in ("Б", "КБ", "МБ", "ГБ", "ТБ"):
        if n < 1024 or u == "ТБ":
            return ("%.0f %s" if u == "Б" else "%.1f %s") % (n, u)
        n /= 1024


def ago(ts):
    if not ts:
        return "не подключался"
    d = int(time.time() - ts)
    if d < 60:
        return "%d сек назад" % d
    if d < 3600:
        return "%d мин назад" % (d // 60)
    if d < 86400:
        return "%d ч %d мин назад" % (d // 3600, d % 3600 // 60)
    return "%d дн назад" % (d // 86400)


def dur(sec):
    sec = int(sec)
    d, h, m = sec // 86400, sec % 86400 // 3600, sec % 3600 // 60
    return ("%d д %d ч" % (d, h)) if d else ("%d ч %d мин" % (h, m)) if h else ("%d мин" % m)


TR = dict(zip("абвгдеёжзийклмнопрстуфхцчшщъыьэюя",
              ["a", "b", "v", "g", "d", "e", "e", "zh", "z", "i", "y", "k", "l", "m", "n", "o", "p",
               "r", "s", "t", "u", "f", "h", "ts", "ch", "sh", "sch", "", "y", "", "e", "yu", "ya"]))


def conf_filename(name, ip):
    s = "".join(TR.get(ch.lower(), ch) for ch in name)
    s = re.sub(r"[^A-Za-z0-9_-]+", "", s)[:11]   # имя туннеля в клиентах WG — до 15 символов
    return "awg-%s.conf" % (s or ip.split(".")[-1])


# ====================== AmneziaWG ======================
_awg_lock = threading.Lock()


_container_pid = 0


def container_pid():
    """PID контейнера VPN (кешируется). Через него файлы контейнера видны на хосте как /proc/<pid>/root/…"""
    global _container_pid
    if not _container_pid:
        rc, out, _ = run(["docker", "inspect", "-f", "{{.State.Pid}}", AWG_CONTAINER])
        _container_pid = int(out.strip() or 0) if rc == 0 else 0
    return _container_pid


def container_pid_reset():
    global _container_pid
    _container_pid = 0


def read_file(path):
    # быстрый путь: файл контейнера читаем прямо с хоста через /proc/<pid>/root (без docker exec)
    pid = container_pid()
    if pid:
        try:
            with open("/proc/%d/root%s" % (pid, path), encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            container_pid_reset()   # контейнер перезапущен — PID устарел, уйдём на docker exec
    rc, out, err = dexec("cat", path)
    if rc != 0:
        raise RuntimeError("не удалось прочитать %s: %s" % (path, err.strip()))
    return out


def write_file(path, content):
    rc, _, err = dexec("sh", "-c", 'cat > "%s"' % path, inp=content)
    if rc != 0:
        raise RuntimeError("не удалось записать %s: %s" % (path, err.strip()))


def split_blocks(text):
    blocks, cur = [], []
    for line in text.splitlines(keepends=True):
        if line.strip().startswith("[") and cur:
            blocks.append("".join(cur))
            cur = []
        cur.append(line)
    if cur:
        blocks.append("".join(cur))
    return blocks


def block_name(b):
    first = b.strip().splitlines()[0].strip() if b.strip() else ""
    return first[1:-1] if first.startswith("[") and first.endswith("]") else ""


def block_items(b):
    items = []
    for line in b.splitlines()[1:]:
        s = line.strip()
        if s and not s.startswith("#") and "=" in s:
            k, v = s.split("=", 1)
            items.append((k.strip(), v.strip()))
    return items


def awg_conf():
    conf = read_file(AWG_CONF)
    iface, peers = [], []
    for b in split_blocks(conf):
        n = block_name(b)
        if n == "Interface":
            iface = block_items(b)
        elif n == "Peer":
            peers.append(dict(block_items(b)))
    return conf, iface, peers


def load_table():
    try:
        t = json.loads(read_file(AWG_TABLE) or "[]")
        return t if isinstance(t, list) else []
    except (json.JSONDecodeError, RuntimeError):
        return []


def save_table(t):
    write_file(AWG_TABLE, json.dumps(t, indent=4, ensure_ascii=False) + "\n")


def awg_dump():
    rc, out, _ = dexec("awg", "show", AWG_IF, "dump")
    peers = {}
    for line in out.strip().splitlines()[1:]:
        f = line.split("\t")
        if len(f) >= 8:
            peers[f[0]] = {"endpoint": f[2], "hs": int(f[4] or 0), "rx": int(f[5] or 0), "tx": int(f[6] or 0)}
    return peers


def uapi_peers():
    """Состояние клиентов напрямую из управляющего сокета amneziawg-go (дёшево, без docker exec).
    -> {pub_base64: {"endpoint": "ip:port", "hs": unix_time, "rx": байт, "tx": байт}}"""
    buf = b""
    for attempt in range(2):
        pid = container_pid()
        # в Alpine /var/run -> /run (абсолютная ссылка), поэтому путь через /run
        path = "/proc/%d/root/run/amneziawg/%s.sock" % (pid, AWG_IF)
        try:
            s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            s.settimeout(3)
            s.connect(path)
            s.sendall(b"get=1\n\n")
            while not buf.endswith(b"\n\n"):
                chunk = s.recv(65536)
                if not chunk:
                    break
                buf += chunk
            s.close()
            break
        except OSError:
            container_pid_reset()
            buf = b""
            if attempt:
                raise
    peers, cur = {}, None
    for line in buf.decode(errors="replace").splitlines():
        k, _, v = line.partition("=")
        if k == "public_key":
            cur = {"endpoint": "", "hs": 0, "rx": 0, "tx": 0}
            peers[base64.b64encode(bytes.fromhex(v)).decode()] = cur
        elif cur is not None:
            if k == "endpoint":
                cur["endpoint"] = v
            elif k == "last_handshake_time_sec":
                cur["hs"] = int(v or 0)
            elif k == "rx_bytes":
                cur["rx"] = int(v or 0)
            elif k == "tx_bytes":
                cur["tx"] = int(v or 0)
    return peers


def conf_path(pub):
    return os.path.join(CLIENTS_DIR, pub.replace("/", "_").replace("+", "-").rstrip("=") + ".conf")


def get_clients():
    _, _, peers = awg_conf()
    table = {c.get("clientId"): c.get("userData", {}) for c in load_table()}
    try:
        dump = uapi_peers()           # дёшево, без docker exec
    except Exception:
        dump = awg_dump()             # запасной путь (нет сокета — например, модуль ядра)
    res = []
    for p in peers:
        pub = p.get("PublicKey", "")
        ud, d = table.get(pub, {}), dump.get(pub, {})
        ip = p.get("AllowedIPs", "").split(",")[0].strip().split("/")[0]
        try:
            ip_sort = int(ipaddress.ip_address(ip))
        except ValueError:
            ip_sort = 0
        hs = max(d.get("hs", 0), int(_xray_active.get(pub, 0)))   # активность по AmneziaWG или XRay
        res.append({"pub": pub, "name": ud.get("clientName") or "без имени", "ip": ip, "ip_sort": ip_sort,
                    "created": ud.get("creationDate", ""), "hs": hs, "rx": d.get("rx", 0),
                    "tx": d.get("tx", 0), "endpoint": d.get("endpoint") or "(none)",
                    "proto": "awg", "has_conf": os.path.exists(conf_path(pub))})
    awg_keys = {c["pub"] for c in res}
    for key, cd in CFG.get("clients", {}).items():   # самостоятельные XRay-клиенты (без AWG-пира)
        if cd.get("proto") == "xray" and key not in awg_keys:
            res.append({"pub": key, "name": cd.get("name") or "без имени", "ip": "—", "ip_sort": 2 ** 32,
                        "created": cd.get("created", ""), "hs": int(_xray_active.get(key, 0)),
                        "rx": 0, "tx": 0, "endpoint": "(none)", "proto": "xray", "has_conf": False})
    return sorted(res, key=lambda c: c["ip_sort"])


def is_online(c, now=None):
    """Онлайн ли клиент: для XRay окно короче (нет рукопожатий, как у WireGuard)."""
    now = now or time.time()
    win = XRAY_ONLINE_SEC if c.get("proto") == "xray" else ONLINE_SEC
    return bool(c.get("hs")) and now - c["hs"] < win


def backup_awg():
    os.makedirs(BACKUP_DIR, exist_ok=True)
    ts = time.strftime("%Y%m%d-%H%M%S")
    for src, name in ((AWG_CONF, "awg0.conf"), (AWG_TABLE, "clientsTable")):
        try:
            data = read_file(src)
        except RuntimeError:
            continue
        p = os.path.join(BACKUP_DIR, "%s.%s" % (name, ts))
        with open(p, "w", encoding="utf-8") as f:
            f.write(data)
        os.chmod(p, 0o600)
    files = sorted(os.listdir(BACKUP_DIR))
    for old in files[:-40]:   # храним последние ~20 пар
        os.remove(os.path.join(BACKUP_DIR, old))


def server_ip():
    if CFG.get("server_ip"):
        return CFG["server_ip"]
    _, out, _ = run(["ip", "-4", "-o", "route", "get", "1.1.1.1"])
    m = re.search(r"\bsrc (\S+)", out)
    if not m:
        raise RuntimeError("не удалось определить внешний IP сервера")
    return m.group(1)


def create_client(name):
    with _awg_lock:
        conf, iface_items, peers = awg_conf()
        iface = dict(iface_items)
        addr = iface["Address"].split(",")[0].strip()
        net = ipaddress.ip_network(addr, strict=False)
        used = {str(ipaddress.ip_interface(addr).ip)}
        for p in peers:
            for a in p.get("AllowedIPs", "").split(","):
                if a.strip():
                    used.add(str(ipaddress.ip_interface(a.strip()).ip))
        ip = next((str(h) for h in net.hosts() if str(h) not in used), None)
        if not ip:
            raise RuntimeError("в подсети %s нет свободных адресов" % net)

        priv, pub = gen_keys()
        psk = read_file(AWG_PSK).strip()
        spub = read_file(AWG_SERVER_PUB).strip()

        backup_awg()
        peer_block = "[Peer]\nPublicKey = %s\nPresharedKey = %s\nAllowedIPs = %s/32\n" % (pub, psk, ip)
        write_file(AWG_CONF, conf.rstrip("\n") + "\n\n" + peer_block + "\n")
        rc, _, err = dexec("awg", "set", AWG_IF, "peer", pub, "preshared-key", AWG_PSK,
                           "allowed-ips", ip + "/32")
        if rc:
            write_file(AWG_CONF, conf)   # откат
            raise RuntimeError("awg set: " + err.strip())

        table = load_table()
        table.append({"clientId": pub, "userData": {
            "allowed_ips": ip + "/32", "clientName": name,
            "creationDate": time.strftime("%a %b %d %H:%M:%S %Y")}})
        save_table(table)

        text = build_client_conf(priv, ip, iface_items, spub, psk)
        save_client_conf(pub, text)
        return {"pub": pub, "ip": ip, "conf": text}


def create_xray_client(name):
    """Создать самостоятельного XRay-клиента (без AmneziaWG-пира). -> ключ (uuid)."""
    if not xray_installed():
        raise RuntimeError("XRay не установлен (⚙️ Сервис → 🧅 XRay)")
    uid = str(uuid.uuid4())
    set_cdata(uid, proto="xray", name=name.strip()[:40] or "без имени", xray_uuid=uid,
              created=time.strftime("%a %b %d %H:%M:%S %Y"))
    xray_write_config()
    xray_restart()
    return uid


def rekey_xray(pub):
    """Новый UUID XRay-клиенту (старая vless://-ссылка и подписка перестают работать; имя/срок/лимит/статистика сохраняются)."""
    new = str(uuid.uuid4())
    set_cdata(pub, xray_uuid=new)
    xray_write_config()
    xray_restart()
    return new


def gen_keys():
    rc, priv, err = dexec("awg", "genkey")
    priv = priv.strip()
    if rc or not priv:
        raise RuntimeError("awg genkey: " + err.strip())
    rc, pub, err = dexec("awg", "pubkey", inp=priv + "\n")
    pub = pub.strip()
    if rc or not pub:
        raise RuntimeError("awg pubkey: " + err.strip())
    return priv, pub


_ipv6_cache = {"ts": 0.0, "ok": None}


def server_ipv6_ok():
    """Есть ли у сервера рабочий ГЛОБАЛЬНЫЙ IPv6 (маршрут по умолчанию + глобальный адрес). Кэш ~5 мин."""
    now = time.time()
    if _ipv6_cache["ok"] is not None and now - _ipv6_cache["ts"] < 300:
        return _ipv6_cache["ok"]
    ok = False
    rc, out, _ = run(["ip", "-6", "-o", "route", "get", "2001:4860:4860::8888"], timeout=6)
    if rc == 0:
        m = re.search(r"\bsrc (\S+)", out)
        if m:
            try:
                ok = ipaddress.ip_address(m.group(1)).is_global
            except ValueError:
                ok = False
    _ipv6_cache.update(ts=now, ok=ok)
    return ok


def ipv6_enabled():
    """Заворачивать ли IPv6 (::/0) в туннель. По умолчанию ВЫКЛ: без сквозного IPv6 на сервере
    маршрут ::/0 создаёт «чёрную дыру» — приложения, предпочитающие IPv6 (Gemini, сервисы Google,
    Samsung), зависают или показывают «нет сети». Включать только при настроенном IPv6 на сервере."""
    return bool(CFG.get("route_ipv6"))


def client_allowed_ips():
    return "0.0.0.0/0, ::/0" if ipv6_enabled() else "0.0.0.0/0"


def client_mtu():
    """MTU для клиентских конфигов: подобранный (CFG['client_mtu']) или значение по умолчанию."""
    return str(CFG.get("client_mtu") or CLIENT_MTU)


def awg_endpoint_ip():
    """IP, который попадает в Endpoint клиентских конфигов AmneziaWG (или внешний IP сервера)."""
    return (CFG.get("awg_ip") or "").strip() or server_ip()


def xray_ip():
    """IP, который попадает в vless://-ссылки XRay (или внешний IP сервера)."""
    return (CFG.get("xray_ip") or "").strip() or server_ip()


def build_client_conf(priv, ip, iface_items, spub, psk):
    iface = dict(iface_items)
    skip = {"PrivateKey", "Address", "ListenPort", "MTU", "DNS", "PreUp", "PostUp", "PreDown",
            "PostDown", "SaveConfig", "Table", "FwMark"}
    lines = ["[Interface]", "PrivateKey = " + priv, "Address = %s/32" % ip,
             "DNS = " + CLIENT_DNS, "MTU = " + client_mtu()]
    lines += ["%s = %s" % (k, v) for k, v in iface_items if k not in skip]
    lines += ["", "[Peer]", "PublicKey = " + spub, "PresharedKey = " + psk,
              "AllowedIPs = " + client_allowed_ips(),
              "Endpoint = %s:%s" % (awg_endpoint_ip(), iface.get("ListenPort")),
              "PersistentKeepalive = 25", ""]
    return "\n".join(lines)


def save_client_conf(pub, text):
    os.makedirs(CLIENTS_DIR, mode=0o700, exist_ok=True)
    with open(conf_path(pub), "w", encoding="utf-8") as f:
        f.write(text)
    os.chmod(conf_path(pub), 0o600)


# ---------- родной конфиг AmneziaVPN (vpn://), с именем сервера ----------
# Формат: "vpn://" + base64url(4 байта длины JSON (big-endian) + zlib(JSON)).
# Имя, которое видит пользователь в приложении, — верхнее поле "description".
SRV_NAME_DEFAULT = "AmneziaWG"
# базовые ключи [Interface] WireGuard — у них в vpn:// свои поля (client_priv_key/client_ip/mtu/dns),
# поэтому их НЕ дублируем; всё остальное (параметры AmneziaWG) переносим как есть
IFACE_STD_KEYS = {"PrivateKey", "Address", "DNS", "MTU", "ListenPort"}


def srv_name():
    return (CFG.get("server_name") or "").strip() or SRV_NAME_DEFAULT


def _conf_sections(conf_text):
    iface, peer = {}, {}
    for b in split_blocks(conf_text):
        n = block_name(b)
        if n == "Interface":
            iface = dict(block_items(b))
        elif n == "Peer":
            peer = dict(block_items(b))
    return iface, peer


def build_vpn_uri(conf_text, name):
    """Собрать vpn://-ссылку AmneziaVPN из текста клиентского .conf, с именем сервера name."""
    iface, peer = _conf_sections(conf_text)
    host, _, port = peer.get("Endpoint", "").rpartition(":")
    dns = [d.strip() for d in iface.get("DNS", CLIENT_DNS).split(",") if d.strip()]
    allowed = [a.strip() for a in peer.get("AllowedIPs", client_allowed_ips()).split(",") if a.strip()]
    last = {
        "allowed_ips": allowed,
        "client_ip": iface.get("Address", "").split(",")[0].strip(),
        "client_priv_key": iface.get("PrivateKey", ""),
        "config": conf_text,
        "hostName": host,
        "mtu": iface.get("MTU", client_mtu()),
        "persistent_keep_alive": peer.get("PersistentKeepalive", "25"),
        "port": int(port) if port.isdigit() else port,
        "psk_key": peer.get("PresharedKey", ""),
        "server_pub_key": peer.get("PublicKey", ""),
    }
    # Все параметры AmneziaWG из [Interface] (кроме базовых WG) — отдельными полями,
    # как делает само приложение: иначе оно пересобирает туннель без обфускации AWG 2.0
    # (S3/S4, H1–H4, HeaderProtectionKey, Rekey*, RandomTrailers, DisableCookies …) и не подключается.
    for k, v in iface.items():
        if k not in IFACE_STD_KEYS:
            last[k] = v
    awg = {"isThirdPartyConfig": True, "last_config": json.dumps(last, ensure_ascii=False),
           "port": str(port), "transport_proto": "udp"}
    outer = {
        "containers": [{"awg": awg, "container": "amnezia-awg"}],
        "defaultContainer": "amnezia-awg",
        "description": name,
        "dns1": dns[0] if dns else "1.1.1.1",
        "dns2": dns[1] if len(dns) > 1 else "1.0.0.1",
        "format_version": 1,
        "hostName": host,
    }
    js = json.dumps(outer, ensure_ascii=False).encode()
    blob = struct.pack(">I", len(js)) + zlib.compress(js, 9)
    return "vpn://" + base64.urlsafe_b64encode(blob).decode().rstrip("=")


def decode_vpn_uri(uri):
    """Обратное преобразование (для тестов и самопроверки)."""
    raw = uri[len("vpn://"):]
    raw += "=" * (-len(raw) % 4)
    blob = base64.urlsafe_b64decode(raw)
    return json.loads(zlib.decompress(blob[4:]).decode())


def peer_ip(peer):
    return peer.get("AllowedIPs", "").split(",")[0].strip().split("/")[0]


def rekey_client(pub):
    """Новый ключ тому же клиенту (имя и IP сохраняются). Все копии старого конфига перестают работать."""
    with _awg_lock:
        conf, iface_items, peers = awg_conf()
        peer = next((p for p in peers if p.get("PublicKey") == pub), None)
        if not peer:
            raise RuntimeError("клиент не найден в конфигурации")
        ip = peer_ip(peer)
        priv, newpub = gen_keys()
        psk = read_file(AWG_PSK).strip()
        spub = read_file(AWG_SERVER_PUB).strip()
        backup_awg()
        out = []
        for b in split_blocks(conf):
            if block_name(b) == "Peer" and dict(block_items(b)).get("PublicKey") == pub:
                b = re.sub(r"(?m)^(\s*PublicKey\s*=\s*).*$", lambda m: m.group(1) + newpub, b)
            out.append(b)
        write_file(AWG_CONF, "".join(out))
        dexec("awg", "set", AWG_IF, "peer", pub, "remove")
        blocked = pub in CFG.get("blocked", [])
        if not blocked:
            rc, _, err = dexec("awg", "set", AWG_IF, "peer", newpub, "preshared-key", AWG_PSK,
                               "allowed-ips", ip + "/32")
            if rc:
                raise RuntimeError("awg set: " + err.strip())
        table = load_table()
        for t in table:
            if t.get("clientId") == pub:
                t["clientId"] = newpub
        save_table(table)
        try:
            os.remove(conf_path(pub))
        except FileNotFoundError:
            pass
        text = build_client_conf(priv, ip, iface_items, spub, psk)
        save_client_conf(newpub, text)
    # перенос состояния на новый ключ
    if blocked:
        CFG["blocked"] = [newpub if p == pub else p for p in CFG.get("blocked", [])]
    CFG.get("share_mute", {}).pop(pub, None)
    cd = CFG.get("clients", {}).pop(pub, None)       # срок и лимит переносим на новый ключ
    if cd:
        CFG.setdefault("clients", {})[newpub] = cd
    save_cfg()
    tr = load_traffic()                              # и накопленный за месяц трафик
    if pub in tr:
        tr[newpub] = tr.pop(pub)
        save_traffic(tr)
    ag_state_repub(ip, newpub)   # чтобы синхронизация AdGuard не сбросила настройки (детский режим)
    return {"pub": newpub, "ip": ip, "conf": text}


def ag_state_repub(ip, newpub):
    try:
        with open(AG_LOCK, "a") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            with open(AG_STATE, encoding="utf-8") as f:
                st = json.load(f)
            if ip in st:
                st[ip]["pub"] = newpub
                tmp = AG_STATE + ".tmp"
                with open(tmp, "w", encoding="utf-8") as f:
                    json.dump(st, f, indent=2, ensure_ascii=False, sort_keys=True)
                os.chmod(tmp, 0o600)
                os.replace(tmp, AG_STATE)
    except (FileNotFoundError, ValueError):
        pass


# ---------- отключение клиентов ----------
def is_blocked(pub):
    return pub in CFG.get("blocked", [])


def write_blocked_file():
    """IP отключённых клиентов -> файл для vpn-net.sh (DROP в контейнере VPN)"""
    bl = set(CFG.get("blocked", []))
    ips = []
    if bl:
        _, _, peers = awg_conf()
        ips = sorted(peer_ip(p) for p in peers if p.get("PublicKey") in bl)
    text = "".join(ip + "\n" for ip in ips)
    try:
        with open(BLOCKED_FILE, encoding="utf-8") as f:
            if f.read() == text:
                return
    except FileNotFoundError:
        pass
    with open(BLOCKED_FILE + ".tmp", "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(BLOCKED_FILE + ".tmp", BLOCKED_FILE)


def enforce_blocked():
    """Отключённые клиенты не должны быть в живом интерфейсе (например, после перезапуска контейнера)"""
    bl = set(CFG.get("blocked", []))
    if not bl:
        return
    for pub in awg_dump():
        if pub in bl:
            dexec("awg", "set", AWG_IF, "peer", pub, "remove")


def set_blocked(pub, on):
    bl = set(CFG.get("blocked", []))
    if on:
        bl.add(pub)
    else:
        bl.discard(pub)
    CFG["blocked"] = sorted(bl)
    save_cfg()
    if client_proto(pub) == "xray":
        xray_write_config()   # заблокированный клиент исключается из конфига XRay
        xray_restart()
        return
    write_blocked_file()
    if on:
        dexec("awg", "set", AWG_IF, "peer", pub, "remove")
    else:
        c = find_client(pub)
        if c:
            dexec("awg", "set", AWG_IF, "peer", pub, "preshared-key", AWG_PSK, "allowed-ips", c["ip"] + "/32")
    run([VPN_NET_SCRIPT], timeout=60)


# ====================== срок действия и лимит трафика ======================
def today_str():
    return time.strftime("%Y-%m-%d")


def is_expired(cd, today=None):
    exp = cd.get("expires")
    return bool(exp) and (today or today_str()) > exp


def is_over_limit(cd, used):
    lim = cd.get("limit_gb")
    return bool(lim) and used >= lim * GB


def days_until(datestr, today=None):
    """Сколько суток до даты YYYY-MM-DD (может быть отрицательным). 999 при ошибке разбора."""
    try:
        a = time.mktime(time.strptime(datestr, "%Y-%m-%d"))
        b = time.mktime(time.strptime(today or today_str(), "%Y-%m-%d"))
    except (ValueError, OverflowError):
        return 999
    return int(round((a - b) / 86400))


def auto_disable(pub, reason):
    """Отключить клиента автоматически (истёк срок/лимит) и уведомить админов и владельца."""
    set_cdata(pub, auto_off=reason)
    if pub not in CFG.get("blocked", []):
        set_blocked(pub, True)
    c = find_client(pub)
    name = e(c["name"]) if c else pub[:8]
    if reason == "expired":
        txt = "⛔ Клиент <b>%s</b> отключён: истёк срок действия." % name
        kb = [[btn("➕ Продлить 30 дней", "cext:" + pub), btn("👤 Клиент", "c:" + pub)]]
    else:
        txt = "⛔ Клиент <b>%s</b> отключён: исчерпан месячный лимит трафика." % name
        kb = [[btn("♻️ Сбросить лимит", "clrst:" + pub), btn("👤 Клиент", "c:" + pub)]]
    log("auto-disable:", reason, c["name"] if c else pub[:8])
    for a in ADMINS:
        send(a, txt, kb)
    owner = cdata(pub).get("owner")
    if owner:
        ukb = [[btn("💳 Продлить", "buy")]] if tariffs_enabled() else None
        if reason == "expired":
            send(owner, "⛔ Ваш доступ к VPN приостановлен: истёк срок действия." +
                 (" Продлите кнопкой ниже." if ukb else " Обратитесь к администратору."), ukb)
        else:
            send(owner, "⛔ Ваш доступ к VPN приостановлен: исчерпан месячный лимит трафика. "
                        "Он возобновится в начале следующего месяца.", ukb)


def send_user_reminders(pub, cd, used, today):
    """Проактивные напоминания владельцу кабинета: скоро истекает срок / близок лимит трафика.
    Дедуп по полям rem_exp ('<дней>@<дата>') и rem_lim ('YYYY-MM'), чтобы не слать каждую минуту."""
    owner = cd.get("owner")
    if not owner:
        return
    kb = ([[btn("💳 Продлить", "buy")], [btn("👤 Мой VPN", "my")]] if tariffs_enabled()
          else [[btn("👤 Мой VPN", "my")]])
    exp = cd.get("expires")
    if exp:
        dl = days_until(exp, today)
        if dl in (3, 1):
            tag = "%d@%s" % (dl, exp)
            if cd.get("rem_exp") != tag:
                set_cdata(pub, rem_exp=tag)
                send(owner, "⏳ Ваш доступ к VPN истекает <b>%s</b> (%s). Продлите заранее, чтобы связь "
                            "не прерывалась." % ("завтра" if dl == 1 else "через 3 дня", exp), kb)
    lim = cd.get("limit_gb")
    if lim:
        frac = used / float(lim * GB)
        if 0.9 <= frac < 1.0 and cd.get("rem_lim") != today[:7]:
            set_cdata(pub, rem_lim=today[:7])
            send(owner, "📊 Израсходовано %d%% месячного лимита трафика (%s из %d ГБ). При достижении "
                        "лимита доступ приостановится до начала месяца." % (int(frac * 100), hb(used), lim), kb)


def check_access(used):
    """Проверка сроков и лимитов. used: {pub: байт за текущий месяц}. Вызывается раз в минуту."""
    today = today_str()
    tomorrow = time.strftime("%Y-%m-%d", time.localtime(time.time() + 86400))
    blocked = set(CFG.get("blocked", []))
    for pub, cd in list(CFG.get("clients", {}).items()):
        u = used.get(pub, 0)
        expired, over = is_expired(cd, today), is_over_limit(cd, u)
        off = cd.get("auto_off")
        if off:
            if not expired and not over:   # срок продлили или начался новый месяц — вернуть доступ
                set_cdata(pub, auto_off=None)
                if pub in blocked:
                    set_blocked(pub, False)
                c = find_client(pub)
                notify_admins("✅ Клиент <b>%s</b>: доступ восстановлен (%s)." % (
                    e(c["name"]) if c else pub[:8], "срок продлён" if off == "expired" else "новый месяц"))
            continue
        if pub in blocked:
            continue                        # отключён вручную админом — автоматику не применяем
        if expired:
            auto_disable(pub, "expired")
        elif over:
            auto_disable(pub, "limit")
        else:
            if cd.get("expires") == tomorrow and cd.get("warned") != tomorrow:
                set_cdata(pub, warned=tomorrow)
                c = find_client(pub)
                notify_admins("⏳ У клиента <b>%s</b> завтра (%s) истекает срок действия." % (
                    e(c["name"]) if c else pub[:8], tomorrow))
            send_user_reminders(pub, cd, u, today)


# ====================== бэкап и обновление ======================
REPO = "s1riller/amnezia-server-kit"
INSTALLER_URL = "https://github.com/%s/releases/latest/download/install-vpn-kit.sh" % REPO
UPDATE_SENTINEL = os.path.join(DATA_DIR, "updated-to")   # версия, о которой нужно сообщить после перезапуска
# что кладём в бэкап (пути относительно /, только существующие)
BACKUP_PATHS = ["etc/vpn-bot", "etc/vpn-kit", "var/lib/vpn-bot", "opt/adguardhome/conf",
                "root/adguard-admin.txt", "etc/xray"]


def kit_option(key, default=""):
    try:
        with open(KIT_OPTIONS, encoding="utf-8") as f:
            for line in f:
                if line.split("=", 1)[0] == key and "=" in line:
                    return line.split("=", 1)[1].strip()
    except FileNotFoundError:
        pass
    return default


def backup_passphrase():
    """Пароль шифрования бэкапа: генерируем один раз и храним, чтобы последующие бэкапы шли тем же паролем."""
    p = CFG.get("backup_pass")
    new = not p
    if new:
        import secrets
        p = secrets.token_urlsafe(18)
        CFG["backup_pass"] = p
        save_cfg()
    return p, new


def set_backup_pass(value):
    """Задать свой пароль бэкапа (или сгенерировать, если value пуст). -> новый пароль."""
    import secrets
    CFG["backup_pass"] = (value or "").strip() or secrets.token_urlsafe(18)
    save_cfg()
    return CFG["backup_pass"]


def view_bpass():
    p = CFG.get("backup_pass")
    if p:
        text = ("🔑 <b>Пароль шифрования бэкапа</b>\n\n"
                "Текущий пароль (нажмите, чтобы увидеть):\n<tg-spoiler><code>%s</code></tg-spoiler>\n\n"
                "Им открываются зашифрованные бэкапы. Сохраните его отдельно: если потеряете "
                "и сервер, и пароль одновременно — старый бэкап восстановить будет нельзя." % e(p))
    else:
        text = ("🔑 <b>Пароль шифрования бэкапа</b>\n\n"
                "Пароль ещё не создан — он появится при первом бэкапе (💾 Бэкап в Telegram) и будет показан.")
    kb = [[btn("🔁 Новый случайный", "bpgen"), btn("✏️ Задать свой", "bpset")],
          [btn("⬅️ Сервис", "service")]]
    return text, kb


def make_backup():
    """-> (имя_файла, зашифрованные_байты, пароль, пароль_новый). Шифрование openssl AES-256 + PBKDF2.
    Пароль передаётся openssl через окружение (env:), а данные tar — через pipe."""
    paths = [p for p in BACKUP_PATHS if os.path.exists("/" + p)]
    if not paths:
        raise RuntimeError("нечего сохранять")
    pw, new = backup_passphrase()
    env = dict(os.environ, VPNKIT_BACKUP_PW=pw)
    tar = subprocess.Popen(["tar", "czf", "-", "-C", "/"] + paths,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    enc = subprocess.run(["openssl", "enc", "-aes-256-cbc", "-pbkdf2", "-salt", "-pass", "env:VPNKIT_BACKUP_PW"],
                         stdin=tar.stdout, capture_output=True, env=env)
    tar.stdout.close()
    tar.wait()
    if tar.returncode not in (0, None) or enc.returncode != 0:
        raise RuntimeError("tar/openssl: " + (enc.stderr.decode(errors="replace")[:200] or "ошибка"))
    return "vpn-kit-backup-%s.tar.gz.enc" % time.strftime("%Y%m%d-%H%M%S"), enc.stdout, pw, new


def do_backup(chat):
    send(chat, "⏳ Готовлю зашифрованный бэкап…")
    try:
        fname, data, pw, new = make_backup()
    except Exception as ex:
        log("backup:", traceback.format_exc())
        send(chat, "❌ Не удалось сделать бэкап: %s" % e(str(ex)), [BACK])
        return
    cap = ("💾 Зашифрованный бэкап (клиенты, ключи, настройки AdGuard и бота).\n"
           "Восстановление на новом сервере:\n"
           "<code>bash install-vpn-kit.sh --restore %s</code>") % fname
    send_file(chat, fname, data, cap, "application/octet-stream")
    if new:
        send(chat, "🔑 <b>Пароль для восстановления</b> (сохраните — показывается один раз):\n"
                   "<code>%s</code>\n\nБез него восстановить бэкап нельзя." % e(pw))
    else:
        send(chat, "Пароль для восстановления — тот же, что был показан при первом бэкапе.")


def auto_backup():
    """Плановый бэкап всем админам (вызывается из monitor по расписанию)."""
    fname, data, pw, new = make_backup()
    cap = ("💾 Плановый зашифрованный бэкап.\nВосстановление: "
           "<code>bash install-vpn-kit.sh --restore %s</code>") % fname
    for a in ADMINS:
        send_file(a, fname, data, cap, "application/octet-stream")
    if new:
        for a in ADMINS:
            send(a, "🔑 <b>Пароль для восстановления</b> (сохраните — показывается один раз):\n"
                    "<code>%s</code>" % e(pw))


def ver_tuple(s):
    return tuple(int(x) for x in re.findall(r"\d+", s or "0"))


def latest_release():
    """Тег последнего релиза на GitHub без 'v'. Ошибка сети -> исключение."""
    req = urllib.request.Request("https://api.github.com/repos/%s/releases/latest" % REPO,
                                 headers={"Accept": "application/vnd.github+json", "User-Agent": "vpn-kit"})
    with urllib.request.urlopen(req, timeout=15) as r:
        return (json.loads(r.read()).get("tag_name") or "").lstrip("v")


def check_update():
    """Записать CFG['update_available'] = тег, если на GitHub версия новее установленной. -> тег|None."""
    try:
        latest = latest_release()
    except Exception:
        return CFG.get("update_available")
    nv = latest if latest and ver_tuple(latest) > ver_tuple(kit_option("KIT_VERSION", "0")) else None
    if CFG.get("update_available") != nv:
        CFG["update_available"] = nv
        save_cfg()
    return nv


def http_bytes(url):
    req = urllib.request.Request(url, headers={"User-Agent": "vpn-kit"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return r.read()


def do_update(chat):
    import hashlib
    send(chat, "⏳ Скачиваю последнюю версию установщика…")
    try:
        script = http_bytes(INSTALLER_URL)
        want = http_bytes(INSTALLER_URL + ".sha256").decode().split()[0]
    except Exception as ex:
        send(chat, "❌ Не удалось скачать: %s" % e(str(ex)), [BACK])
        return
    got = hashlib.sha256(script).hexdigest()
    if got != want:
        send(chat, "❌ Контрольная сумма не совпала — обновление отменено.\nОжидалось %s, получено %s"
             % (want[:16], got[:16]), [BACK])
        return
    tmp = "/tmp/vpn-kit-update.sh"
    with open(tmp, "wb") as f:
        f.write(script)
    cur = kit_option("KIT_VERSION", "")           # куда откатываться, если новая версия сломается
    if cur:
        CFG["rollback_to"] = cur
        save_cfg()
    ver = CFG.get("update_available") or "?"
    with open(UPDATE_SENTINEL, "w", encoding="utf-8") as f:
        f.write(ver)
    send(chat, "✅ Контрольная сумма верна. Запускаю обновление до <b>%s</b>.\n"
               "Бот перезапустится, я пришлю подтверждение." % e(str(ver)))
    # отдельный транзиентный юнит, чтобы обновление пережило перезапуск самого бота
    rc, _, err = run(["systemd-run", "--unit=vpn-kit-update", "--collect", "bash", tmp])
    if rc != 0:
        os.remove(UPDATE_SENTINEL)
        send(chat, "❌ Не удалось запустить обновление: %s" % e(err.strip()), [BACK])


ROLLBACK_DEFAULT = "1.3.1"   # последняя стабильная до v1.4


def rollback_target():
    return (CFG.get("rollback_to") or ROLLBACK_DEFAULT).lstrip("v")


def do_rollback(chat):
    """Переустановить предыдущую версию набора (откат). Клиенты, ключи и подключения сохраняются —
    меняется только код бота/скриптов."""
    import hashlib
    target = rollback_target()
    url = "https://github.com/%s/releases/download/v%s/install-vpn-kit.sh" % (REPO, target)
    send(chat, "⏳ Скачиваю установщик версии %s для отката…" % e(target))
    try:
        script = http_bytes(url)
        want = http_bytes(url + ".sha256").decode().split()[0]
    except Exception as ex:
        send(chat, "❌ Не удалось скачать версию %s: %s" % (e(target), e(str(ex))), [BACK])
        return
    if hashlib.sha256(script).hexdigest() != want:
        send(chat, "❌ Контрольная сумма не совпала — откат отменён.", [BACK])
        return
    tmp = "/tmp/vpn-kit-rollback.sh"
    with open(tmp, "wb") as f:
        f.write(script)
    with open(UPDATE_SENTINEL, "w", encoding="utf-8") as f:
        f.write(target)
    send(chat, "✅ Откатываю набор до <b>%s</b>. Клиенты, ключи и все подключения сохранятся "
               "(конфиги на устройствах продолжат работать). Бот перезапустится." % e(target))
    rc, _, err = run(["systemd-run", "--unit=vpn-kit-rollback", "--collect", "bash", tmp])
    if rc != 0:
        os.remove(UPDATE_SENTINEL)
        send(chat, "❌ Не удалось запустить откат: %s" % e(err.strip()), [BACK])


def delete_client(pub):
    if client_proto(pub) == "xray":
        CFG["blocked"] = [p for p in CFG.get("blocked", []) if p != pub]
        CFG.get("share_mute", {}).pop(pub, None)
        CFG.get("clients", {}).pop(pub, None)
        save_cfg()
        tr = load_traffic()
        if tr.pop(pub, None) is not None:
            save_traffic(tr)
        xray_write_config()
        xray_restart()
        return
    with _awg_lock:
        conf = read_file(AWG_CONF)
        blocks = split_blocks(conf)
        keep = [b for b in blocks
                if not (block_name(b) == "Peer" and dict(block_items(b)).get("PublicKey") == pub)]
        if len(keep) == len(blocks):
            raise RuntimeError("клиент не найден в конфигурации")
        backup_awg()
        write_file(AWG_CONF, "".join(keep))
        dexec("awg", "set", AWG_IF, "peer", pub, "remove")
        save_table([c for c in load_table() if c.get("clientId") != pub])
        try:
            os.remove(conf_path(pub))
        except FileNotFoundError:
            pass
    if pub in CFG.get("blocked", []) or pub in CFG.get("share_mute", {}) or pub in CFG.get("clients", {}):
        CFG["blocked"] = [p for p in CFG.get("blocked", []) if p != pub]
        CFG.get("share_mute", {}).pop(pub, None)
        CFG.get("clients", {}).pop(pub, None)
        save_cfg()
    tr = load_traffic()
    if tr.pop(pub, None) is not None:
        save_traffic(tr)
        write_blocked_file()


def qr_png(text):
    try:
        p = subprocess.run(["qrencode", "-t", "PNG", "-o", "-", "-s", "5", "-m", "2", "-l", "L"],
                           input=text.encode(), capture_output=True, timeout=20)
        return p.stdout if p.returncode == 0 and p.stdout else None
    except Exception:
        return None


# ====================== система ======================
_cstate_cache = {}   # name -> (ts, (running, started))


def container_state(name):
    c = _cstate_cache.get(name)
    if c and time.time() - c[0] < 2.5:
        return c[1]
    rc, out, _ = run(["docker", "inspect", "-f", "{{.State.Running}}|{{.State.StartedAt}}", name])
    st = (False, "absent") if rc != 0 else (out.strip().split("|", 1)[0] == "true", out.strip().split("|", 1)[1])
    _cstate_cache[name] = (time.time(), st)
    return st


_cpu_prev = None


def cpu_percent():
    """Загрузка CPU без блокировки: дельта между этим и предыдущим вызовом (sleep только при самом первом)."""
    global _cpu_prev

    def snap():
        with open("/proc/stat") as f:
            v = [int(x) for x in f.readline().split()[1:]]
        return v[3] + v[4], sum(v)
    idle, total = snap()
    if _cpu_prev is None:
        _cpu_prev = (idle, total)
        time.sleep(0.08)
        idle, total = snap()
    i0, t0 = _cpu_prev
    _cpu_prev = (idle, total)
    dt = total - t0
    return 100.0 * (1 - (idle - i0) / dt) if dt > 0 else 0.0


def meminfo():
    m = {}
    with open("/proc/meminfo") as f:
        for line in f:
            k, v = line.split(":", 1)
            m[k] = int(v.split()[0]) * 1024
    return m["MemTotal"], m["MemAvailable"]


def list_ifaces():
    """Сетевые интерфейсы с адресами по `ip -j addr`. -> [{name, up, v4, v6, global_v4}] (без lo)."""
    rc, out, _ = run(["ip", "-j", "addr", "show"], timeout=10)
    try:
        data = json.loads(out) if rc == 0 and out.strip() else []
    except ValueError:
        data = []
    res = []
    for it in data:
        name = it.get("ifname")
        if not name or name == "lo":
            continue
        ai = it.get("addr_info", [])
        v4 = [a["local"] for a in ai if a.get("family") == "inet"]
        gv4 = [a["local"] for a in ai if a.get("family") == "inet" and a.get("scope") == "global"]
        v6 = [a["local"] for a in ai if a.get("family") == "inet6" and a.get("scope") == "global"]
        up = it.get("operstate") == "UP" or "UP" in it.get("flags", [])
        res.append({"name": name, "up": up, "v4": v4, "global_v4": gv4, "v6": v6})
    return res


def public_ips():
    """Публичные (global scope) IPv4 сервера, без повторов, в стабильном порядке."""
    seen, out = set(), []
    for it in list_ifaces():
        for ip in it["global_v4"]:
            if ip not in seen:
                seen.add(ip)
                out.append(ip)
    return out


# ---------- история нагрузки и текстовые графики ----------
HIST_LEN = 60          # точек истории (monitor тикает раз в минуту → ~1 час)
_hist = {"cpu": collections.deque(maxlen=HIST_LEN),   # % CPU
         "mem": collections.deque(maxlen=HIST_LEN),   # % занятой RAM
         "net": collections.deque(maxlen=HIST_LEN)}   # байт/с на WAN (rx+tx)
_net_prev = None       # (всего_байт, ts) для расчёта скорости
SPARK = "▁▂▃▄▅▆▇█"


def net_total_bytes():
    """Суммарно rx+tx байт на WAN-интерфейсе из /proc/net/dev (0, если не найден)."""
    iface = wan_iface()
    if not iface:
        return 0
    try:
        with open("/proc/net/dev") as f:
            for line in f:
                if ":" in line and line.split(":", 1)[0].strip() == iface:
                    v = line.split(":", 1)[1].split()
                    return int(v[0]) + int(v[8])   # rx bytes + tx bytes
    except (OSError, ValueError, IndexError):
        pass
    return 0


def record_load():
    """Снять точку истории нагрузки (CPU%, RAM%, скорость WAN). Вызывается из monitor раз в минуту."""
    global _net_prev
    try:
        _hist["cpu"].append(cpu_percent())
        total, avail = meminfo()
        _hist["mem"].append(100.0 * (total - avail) / total if total else 0.0)
        now, nb = time.time(), net_total_bytes()
        if _net_prev and now > _net_prev[1] and nb >= _net_prev[0]:
            _hist["net"].append((nb - _net_prev[0]) / (now - _net_prev[1]))
        _net_prev = (nb, now)
    except Exception:
        log("record_load:", traceback.format_exc())


def sparkline(values, lo=0.0, hi=None):
    """Строка из блочных символов по значениям. hi=None → масштаб по максимуму ряда."""
    vals = list(values)
    if not vals:
        return "—"
    top = hi if hi is not None else max(vals)
    rng = (top - lo) or 1.0
    out = []
    for v in vals:
        idx = int(round((min(max(v, lo), top) - lo) / rng * (len(SPARK) - 1)))
        out.append(SPARK[max(0, min(len(SPARK) - 1, idx))])
    return "".join(out)


def wan_iface():
    _, out, _ = run(["ip", "-4", "route", "show", "default"])
    m = re.search(r"\bdev (\S+)", out)
    return m.group(1) if m else None


def f2b_banned():
    rc, out, _ = run(["fail2ban-client", "status", "sshd"], timeout=10)
    m = re.search(r"Currently banned:\s*(\d+)", out)
    return int(m.group(1)) if rc == 0 and m else None


def ru_ipset_count():
    rc, out, _ = run(["ipset", "list", "ru_v4", "-t"])
    m = re.search(r"Number of entries:\s*(\d+)", out)
    return int(m.group(1)) if rc == 0 and m else None


def ru_rejected():
    _, out, _ = run(["iptables", "-L", "DOCKER-USER", "-v", "-n", "-x"])
    for line in out.splitlines():
        if "match-set ru_v4" in line:
            return int(line.split()[0])
    return None


# ====================== AdGuard ======================
def ag_creds():
    d = {}
    try:
        with open(ADGUARD_CRED, encoding="utf-8") as f:
            for line in f:
                if ":" in line:
                    k, v = line.split(":", 1)
                    d[k.strip()] = v.strip()
    except FileNotFoundError:   # AdGuard не установлен (--no-adguard)
        pass
    return d.get("Login", "admin"), d.get("Password", "")


def ag(method, path, data=None):
    user, pw = ag_creds()
    req = urllib.request.Request(
        "http://%s%s" % (ADGUARD_IP, path), method=method,
        data=json.dumps(data).encode() if data is not None else None,
        headers={"Content-Type": "application/json",
                 "Authorization": "Basic " + base64.b64encode(("%s:%s" % (user, pw)).encode()).decode()})
    with urllib.request.urlopen(req, timeout=10) as r:
        body = r.read()
    try:
        return json.loads(body) if body else {}
    except json.JSONDecodeError:
        return {}


def ag_user_rules():
    return ag("GET", "/control/filtering/status").get("user_rules") or []


def ru_dns_enabled():
    try:
        rules = ag_user_rules()
        return all(r in rules for r in RU_DNS_RULES)
    except Exception:
        return None


def set_ru_dns(enable):
    rules = [r for r in ag_user_rules() if r not in RU_DNS_RULES and r != RU_DNS_COMMENT]
    if enable:
        rules += [RU_DNS_COMMENT] + RU_DNS_RULES
    ag("POST", "/control/filtering/set_rules", {"rules": rules})


# ---------- файл раздельного туннелирования для приложения AmneziaVPN ----------
SPLIT_LOCAL = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16", "100.64.0.0/10", "224.0.0.0/4"]
SPLIT_KEEP_IN_VPN = ["172.29.172.0/24"]   # внутренняя сеть сервера (AdGuard) — должна идти через VPN

SPLIT_HOWTO = (
    "📲 <b>Российские сайты без VPN — настройка AmneziaVPN</b>\n\n"
    "1. Обновите AmneziaVPN до последней версии.\n"
    "2. Сохраните файл <code>ip-list.json</code> из этого чата на устройство.\n"
    "3. Настройки → Раздельное туннелирование → <b>Сайты</b>.\n"
    "4. Режим: <b>«Адреса из списка не должны открываться через VPN»</b>.\n"
    "5. ⋮ (три точки) → Импорт → <b>«Заменить список с сайтами»</b> → выберите файл.\n"
    "6. Включите раздельное туннелирование и переподключитесь к VPN.\n\n"
    "На Android дополнительно: Раздельное туннелирование → <b>Приложения</b> → добавьте банки, "
    "Госуслуги, Яндекс, VK, маркетплейсы — они будут работать без VPN.\n\n"
    "Список обновляется редко; если какой-то российский сайт перестал открываться — попросите новый файл.")


def split_file():
    import ipaddress as ia
    nets = []
    if os.path.exists(RU_CACHE):
        with open(RU_CACHE) as f:
            nets = [ia.ip_network(l.strip()) for l in f if l.strip()]
    if not nets:
        raise RuntimeError("список российских сетей пуст — обновите его в разделе «Блокировка RU»")
    for n in SPLIT_LOCAL:
        n = ia.ip_network(n)
        parts = [n]
        for keep in map(ia.ip_network, SPLIT_KEEP_IN_VPN):
            parts = [q for p in parts for q in (p.address_exclude(keep) if keep.subnet_of(p) else [p])]
        nets += parts
    nets = list(ia.collapse_addresses(nets))
    data = json.dumps([{"hostname": str(n), "ip": ""} for n in nets], ensure_ascii=False, indent=1)
    return data.encode(), len(nets)


# ---------- AdGuard: настройки по клиентам ----------
def ag_sync():
    """VPN-клиенты -> «Клиенты» AdGuard, затем правила (детский режим -> запрет DoT)"""
    run([SYNC_SCRIPT], timeout=60)


def ag_client_by_ip(ip):
    for c in ag("GET", "/control/clients").get("clients") or []:
        if ip in (c.get("ids") or []):
            return c
    return None


def ag_is_kids(c):
    return bool(c and not c.get("use_global_settings") and c.get("parental_enabled")
                and ((c.get("safe_search") or {}).get("enabled") or c.get("safesearch_enabled")))


def ag_mode(c):
    if not c:
        return "нет в AdGuard"
    if c.get("use_global_settings"):
        return "обычный"
    if ag_is_kids(c):
        return "👶 детский"
    if not c.get("filtering_enabled"):
        return "без фильтрации"
    return "особые настройки (заданы в веб-панели)"


def ag_set_kids(ip, on):
    c = ag_client_by_ip(ip)
    if not c:
        ag_sync()
        c = ag_client_by_ip(ip)
    if not c:
        raise RuntimeError("клиент %s не найден в AdGuard" % ip)
    data = dict(c)
    data.pop("safesearch_enabled", None)       # устаревшее поле, актуальное — safe_search
    if on:
        data.update(use_global_settings=False, filtering_enabled=True, parental_enabled=True,
                    safebrowsing_enabled=True, safe_search=dict(SAFESEARCH_ALL, enabled=True))
    else:
        data.update(use_global_settings=True, filtering_enabled=True, parental_enabled=False,
                    safebrowsing_enabled=False, safe_search=dict(SAFESEARCH_ALL, enabled=False))
    ag("POST", "/control/clients/update", {"name": c["name"], "data": data})
    ag_sync()                                  # обновит список детского режима
    run([VPN_NET_SCRIPT], timeout=60)          # и сразу применит запрет DoT


def ag_client_queries(ip, limit=25):
    d = ag("GET", "/control/querylog?search=%s&limit=300" % ip)
    res, seen = [], set()
    for it in d.get("data") or []:
        if it.get("client") != ip:
            continue
        dom = ((it.get("question") or {}).get("name") or "?").rstrip(".")
        blocked = (it.get("reason") or "").startswith("Filtered")
        if (dom, blocked) in seen:
            continue
        seen.add((dom, blocked))
        res.append((it.get("time", "")[11:16], dom, blocked))
        if len(res) >= limit:
            break
    return res


def ag_top_clients():
    s = ag("GET", "/control/stats")
    return [(k, v) for d in (s.get("top_clients") or []) for k, v in d.items()]


# ====================== экраны ======================
def btn(t, d):
    return {"text": t, "callback_data": d}


BACK = [btn("⬅️ Меню", "menu")]
MAIN_KB = [[btn("📊 Статус", "status"), btn("👥 Клиенты", "clients")],
           [btn("➕ Новый клиент", "add"), btn("🛡 AdGuard", "adguard")],
           [btn("🇷🇺 Блокировка RU", "ru"), btn("💳 Оплата", "pay")],
           [btn("⚙️ Сервис", "service")]]


def view_menu():
    kb = [row[:] for row in MAIN_KB]
    n = len(CFG.get("requests", {}))
    if n:
        kb = [[btn("📨 Заявки на доступ (%d)" % n, "reqs")]] + kb
    return "<b>🛡 Панель VPN-сервера</b>\nВыберите раздел:", kb


def ok_icon(b):
    return "🟢" if b else "🔴"


def build_report():
    """Короткая сводка для админов: сервер, клиенты, трафик за месяц, AdGuard."""
    total, avail = meminfo()
    disk = shutil.disk_usage("/")
    with open("/proc/uptime") as f:
        uptime = float(f.read().split()[0])
    lines = ["<b>📈 Ежедневный отчёт</b> · %s" % today_str(),
             "⏱ Аптайм %s · 💾 RAM %.0f%% · 💿 Диск %.0f%%" % (
                 dur(uptime), 100.0 * (total - avail) / total, 100.0 * disk.used / disk.total)]
    try:
        cl = get_clients()
        online = sum(1 for c in cl if is_online(c))
        blocked = sum(1 for c in cl if is_blocked(c["pub"]))
        lines.append("👥 Клиентов: %d (онлайн %d, отключены %d)" % (len(cl), online, blocked))
        tr = load_traffic()
        top = sorted(cl, key=lambda c: used_bytes(c["pub"], tr), reverse=True)
        top = [c for c in top if used_bytes(c["pub"], tr) > 0][:5]
        if top:
            lines.append("\n<b>Трафик за месяц (топ):</b>")
            for c in top:
                cd = cdata(c["pub"])
                lim = " / %d ГБ" % cd["limit_gb"] if cd.get("limit_gb") else ""
                lines.append("  • %s — %s%s" % (e(c["name"]), hb(used_bytes(c["pub"], tr)), lim))
        soon = [c for c in cl if cdata(c["pub"]).get("expires")
                and cdata(c["pub"])["expires"] <= time.strftime("%Y-%m-%d", time.localtime(time.time() + 3 * 86400))]
        if soon:
            lines.append("\n<b>⏳ Скоро истекает срок:</b>")
            for c in soon:
                lines.append("  • %s — до %s" % (e(c["name"]), cdata(c["pub"])["expires"]))
    except Exception as ex:
        lines.append("👥 Клиенты: ошибка (%s)" % e(str(ex)))
    try:
        s = ag("GET", "/control/stats")
        q, bl = s.get("num_dns_queries", 0), s.get("num_blocked_filtering", 0)
        lines.append("\n🛡 AdGuard за 7 дней: запросов %d, заблокировано %d (%.0f%%)" % (
            q, bl, 100.0 * bl / q if q else 0))
    except Exception:
        pass
    return "\n".join(lines)


def view_status():
    with open("/proc/uptime") as f:
        uptime = float(f.read().split()[0])
    with open("/proc/loadavg") as f:
        load = " ".join(f.read().split()[:3])
    total, avail = meminfo()
    disk = shutil.disk_usage("/")
    wan = wan_iface()
    rx = tx = 0
    if wan:
        with open("/sys/class/net/%s/statistics/rx_bytes" % wan) as f:
            rx = int(f.read())
        with open("/sys/class/net/%s/statistics/tx_bytes" % wan) as f:
            tx = int(f.read())
    _, host, _ = run(["hostname"])
    _, cc, _ = run(["sysctl", "-n", "net.ipv4.tcp_congestion_control"])
    awg_run = container_state(AWG_CONTAINER)[0]
    ag_run = container_state(ADGUARD_CONTAINER)[0]
    lines = ["<b>📊 Сервер</b> <code>%s</code>" % e(host.strip()),
             "⏱ Аптайм: %s" % dur(uptime),
             "🧠 CPU: %.0f%% · нагрузка %s" % (cpu_percent(), load),
             "💾 RAM: %s из %s (%.0f%%)" % (hb(total - avail), hb(total), 100.0 * (total - avail) / total),
             "💿 Диск: %s из %s (%.0f%%)" % (hb(disk.used), hb(disk.total), 100.0 * disk.used / disk.total),
             "🌐 Трафик с момента загрузки: ⬇️ %s ⬆️ %s" % (hb(rx), hb(tx)),
             "", "<b>🔐 VPN</b>",
             "%s AmneziaWG" % ok_icon(awg_run)]
    if awg_run:
        try:
            cl = get_clients()
            online = sum(1 for c in cl if is_online(c))
            lines.append("👥 Клиентов: %d, онлайн: %d" % (len(cl), online))
        except Exception as ex:
            lines.append("👥 Клиенты: ошибка (%s)" % e(str(ex)))
    lines.append("%s AdGuard Home (DNS)" % ok_icon(ag_run))
    n = ru_ipset_count()
    lines.append("%s Блокировка RU по IP%s" % (ok_icon(n), (": %d сетей" % n) if n else " выключена"))
    lines.append("⚡️ TCP: %s" % e(cc.strip()))
    b = f2b_banned()
    if b is not None:
        lines.append("🚫 fail2ban: заблокировано IP — %d" % b)
    if os.path.exists("/var/run/reboot-required"):
        lines.append("\n⚠️ После обновлений нужна перезагрузка — выполнится автоматически в 04:00")
    return "\n".join(lines), [[btn("📈 Нагрузка", "load"), btn("🩺 Проверка доступности", "vpncheck")],
                              [btn("🔄 Обновить", "status")], BACK]


def view_load():
    cpu, mem, net = _hist["cpu"], _hist["mem"], _hist["net"]
    if not cpu:
        return ("<b>📈 Нагрузка</b>\n\nИстория ещё собирается (точка раз в минуту). "
                "Загляните через несколько минут.", [[btn("🔄 Обновить", "load")], [btn("⬅️ Статус", "status")]])
    peak_net = max(net) if net else 0.0
    lines = ["<b>📈 Нагрузка</b> (точка в минуту, последние %d мин)" % len(cpu),
             "",
             "🧠 CPU %3.0f%%  <code>%s</code>" % (cpu[-1], sparkline(cpu, 0, 100)),
             "💾 RAM %3.0f%%  <code>%s</code>" % (mem[-1], sparkline(mem, 0, 100))]
    if net:
        lines.append("🌐 Сеть %s/с  <code>%s</code>" % (hb(net[-1]), sparkline(net)))
        lines.append("   пик за период: %s/с" % hb(peak_net))
    lines.append("\nПики: CPU %.0f%%, RAM %.0f%%." % (max(cpu), max(mem)))
    return "\n".join(lines), [[btn("🔄 Обновить", "load")], [btn("⬅️ Статус", "status")]]


def view_vpncheck():
    if not container_state(AWG_CONTAINER)[0]:
        return "<b>🩺 Проверка доступности VPN</b>\n🔴 Контейнер AmneziaWG не запущен.", \
               [[btn("🔄 Ещё раз", "vpncheck")], BACK]
    eg = server_egress_ok()
    cl = get_clients()
    now = time.time()
    online = sum(1 for c in cl if is_online(c, now))
    active = sum(1 for c in cl if c["hs"] and now - c["hs"] < BLOCK_HS_RECENT)
    lines = ["<b>🩺 Проверка доступности VPN</b>",
             "%s Выход сервера в интернет" % ok_icon(eg),
             "👥 Клиентов: %d · онлайн: %d · активны за 5 мин: %d" % (len(cl), online, active)]
    if not eg:
        lines.append("\n🔴 Сам сервер не выходит в интернет — это проблема сервера/хостера, "
                     "а не блокировка у провайдера клиента.")
    elif len(cl) > 0 and active == 0:
        lines.append("\n⚠️ Сервер исправен и в сети, но активных клиентов нет. Если пользователи "
                     "жалуются — возможна блокировка провайдером (режут IP или порт).")
    else:
        lines.append("\n🟢 Сервер исправен, выходит в интернет, клиенты подключаются.")
    return "\n".join(lines), [[btn("🔬 Анализ трафика (DPI)", "traffic"), btn("🔄 Ещё раз", "vpncheck")], BACK]


# ---------- анализатор «зашифрованности» трафика (взгляд DPI) ----------
HI_ENTROPY = 7.5          # байт/байт: выше — «похоже на шифр/случайность»


def byte_entropy(data):
    """Энтропия Шеннона полезной нагрузки, 0..8 бит/байт."""
    if not data:
        return 0.0
    freq = collections.Counter(data)
    n = len(data)
    return -sum((c / n) * math.log2(c / n) for c in freq.values())


def classify_header(p):
    """Грубая классификация первых байт полезной нагрузки."""
    if len(p) >= 4 and p[0] in (1, 2, 3, 4) and p[1] == 0 and p[2] == 0 and p[3] == 0:
        return "wg"       # ванильный заголовок WireGuard (тип 1..4 + нулевые reserved)
    if len(p) >= 3 and p[0] == 0x16 and p[1] == 0x03:
        return "tls"      # TLS-запись
    if len(p) >= 1 and (p[0] & 0xC0) == 0xC0:
        return "quic"     # QUIC long header (грубо)
    return "other"


def awg_listen_port():
    try:
        _, iface, _ = awg_conf()
        p = dict(iface).get("ListenPort", "")
        return int(p) if str(p).isdigit() else 0
    except Exception:
        return 0


def capture_awg_udp(port, seconds=6, max_pkts=600):
    """Сырой захват UDP-пакетов на порту AmneziaWG (AF_PACKET, нужен root/Linux).
    -> list[payload_bytes]. Анализируем нагрузку так, как её видит наблюдатель в сети."""
    wan = wan_iface()
    try:
        s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(0x0003))
    except (AttributeError, PermissionError, OSError) as ex:
        raise RuntimeError("захват недоступен (нужен root/Linux): %s" % ex)
    out = []
    try:
        if wan:
            s.bind((wan, 0))
        s.settimeout(1.0)
        end = time.time() + seconds
        while time.time() < end and len(out) < max_pkts:
            try:
                frame = s.recv(65535)
            except socket.timeout:
                continue
            if len(frame) < 14:
                continue
            eth = struct.unpack("!H", frame[12:14])[0]
            off = 14
            if eth == 0x8100 and len(frame) >= 18:      # VLAN-метка
                eth = struct.unpack("!H", frame[16:18])[0]
                off = 18
            if eth != 0x0800:                            # только IPv4
                continue
            ip = frame[off:]
            if len(ip) < 20 or ip[9] != 17:              # только UDP
                continue
            ihl = (ip[0] & 0x0F) * 4
            udp = ip[ihl:]
            if len(udp) < 8:
                continue
            sport, dport = struct.unpack("!HH", udp[:4])
            if port not in (sport, dport):
                continue
            out.append(udp[8:])
    finally:
        s.close()
    return out


def view_traffic():
    port = awg_listen_port()
    if not port:
        return "<b>🔬 Анализ трафика</b>\n🔴 Не удалось определить порт AmneziaWG.", [[btn("⬅️ Назад", "status")]]
    try:
        pkts = capture_awg_udp(port)
    except Exception as ex:
        return "<b>🔬 Анализ трафика</b>\n🔴 %s" % e(str(ex)), [[btn("🔄 Ещё раз", "traffic")], BACK]
    kb = [[btn("🔄 Ещё раз", "traffic")], BACK]
    if not pkts:
        return ("<b>🔬 Анализ трафика VPN</b>\nЗа 6 c на порту %d пакетов не поймано. "
                "Нужен активный клиент (попросите кого-то пользоваться VPN в момент анализа)." % port, kb)
    ent = [byte_entropy(p) for p in pkts if p]
    sizes = [len(p) for p in pkts]
    hdr = collections.Counter(classify_header(p) for p in pkts)
    mean_ent = sum(ent) / len(ent) if ent else 0.0
    hi = sum(1 for h in ent if h >= HI_ENTROPY)
    hi_pct = 100.0 * hi / len(ent) if ent else 0
    small = sum(1 for z in sizes if z < 120)
    mid = sum(1 for z in sizes if 120 <= z <= 300)
    big = sum(1 for z in sizes if z > 1000)
    uniq = len(set(sizes))
    lines = ["<b>🔬 Анализ трафика VPN</b> (взгляд наблюдателя в сети)",
             "Порт AmneziaWG: %d · поймано пакетов: %d за ~6 c" % (port, len(pkts)),
             "Средняя энтропия: %.2f бит/байт (шифр ≈ 8.0)" % mean_ent,
             "Высокоэнтропийных (≥%.1f): %.0f%%" % (HI_ENTROPY, hi_pct),
             "Размеры: мелкие&lt;120: %d · 120–300: %d · &gt;1000: %d · разных размеров: %d" % (small, mid, big, uniq),
             "Заголовки: WG-ванильный %d · TLS %d · QUIC %d · прочее %d"
             % (hdr["wg"], hdr["tls"], hdr["quic"], hdr["other"])]
    # вердикт: важна НЕ высокая энтропия (она ожидаема у шифра), а отпечаток
    if hdr["wg"]:
        lines.append("\n🔴 В %d пакетах — <b>ванильный заголовок WireGuard</b>. Обфускация не маскирует "
                     "тип сообщения, такой трафик DPI распознаёт. Проверьте H1–H4 в настройках сервера "
                     "(приложение Amnezia) и перевыпустите конфиги." % hdr["wg"])
    elif mean_ent >= 7.8 and hi_pct >= 90 and uniq <= 3:
        lines.append("\n🟠 Трафик — почти однородный высокоэнтропийный UDP без узнаваемого рукопожатия и "
                     "с малой вариативностью размеров. Для DPI это типичный признак VPN. Помогает добавление "
                     "мусорных пакетов и разброса размеров (Jc/Jmin/Jmax, S1/S2 в AmneziaWG).")
    else:
        lines.append("\n🟢 Ванильного WG-заголовка нет, есть вариативность — трафик выделяется слабее. "
                     "Высокая энтропия сама по себе нормальна (данные шифрованы); DPI ловит именно "
                     "фиксированные заголовки/размеры, а их здесь не видно.")
    lines.append("\n<i>Оценка приблизительная: на коротких пакетах энтропия шумит, сжатые данные похожи "
                 "на шифрованные. Анализируется только трафик вашего сервера.</i>")
    return "\n".join(lines), kb


# ---------- смена маскировки (магические заголовки H1–H4 AmneziaWG) ----------
def _set_conf_param(text, key, val):
    """Заменить значение параметра key в тексте конфига (строки `key = …`)."""
    return re.sub(r"(?mi)^(\s*%s\s*=\s*).*$" % re.escape(key), lambda m: m.group(1) + str(val), text)


def obfs_headers():
    """Текущие H1–H4 из [Interface] сервера."""
    try:
        _, iface, _ = awg_conf()
    except Exception:
        return {}
    d = dict(iface)
    return {k: d[k] for k in ("H1", "H2", "H3", "H4") if k in d}


def gen_headers():
    """Четыре различных случайных значения ≥5 (1–4 заняты типами WireGuard)."""
    import secrets
    vals = set()
    while len(vals) < 4:
        vals.add(5 + secrets.randbelow(2_000_000_000))
    v = list(vals)
    return {"H1": str(v[0]), "H2": str(v[1]), "H3": str(v[2]), "H4": str(v[3])}


def set_obfs_headers(newvals):
    """Сменить H1–H4 на сервере с бэкапом, перезапуском и автооткатом. -> (ok, сообщение)."""
    with _awg_lock:
        old = read_file(AWG_CONF)
        if not all(k in old for k in ("H1", "H2", "H3", "H4")):
            return False, "в конфиге нет H1–H4 (эта версия AmneziaWG их не использует)"
        backup_awg()
        conf = old
        for k, val in newvals.items():
            conf = _set_conf_param(conf, k, val)
        write_file(AWG_CONF, conf)
    run(["docker", "restart", AWG_CONTAINER], timeout=120)
    container_pid_reset()
    time.sleep(4)
    up = container_state(AWG_CONTAINER)[0]
    rc = dexec("awg", "show", AWG_IF)[0] if up else 1
    egress = server_egress_ok() if up else False
    if not (up and rc == 0 and egress):
        with _awg_lock:
            write_file(AWG_CONF, old)                    # автооткат
        run(["docker", "restart", AWG_CONTAINER], timeout=120)
        container_pid_reset()
        time.sleep(3)
        run([VPN_NET_SCRIPT], timeout=60)
        return False, "VPN не поднялся с новыми параметрами (up=%s awg=%s egress=%s) — выполнен откат" % (up, rc == 0, egress)
    run([VPN_NET_SCRIPT], timeout=60)
    enforce_blocked()
    return True, "ok"


def reissue_after_rotation(newvals):
    """Переписать H1–H4 в сохранённых конфигах клиентов и разослать владельцам. -> (отправлено, без_кабинета, из_приложения)."""
    reissued, unowned, appmade = [], [], 0
    for c in get_clients():
        pub = c["pub"]
        if not c["has_conf"]:
            appmade += 1
            continue
        try:
            with open(conf_path(pub), encoding="utf-8") as f:
                text = f.read()
        except OSError:
            continue
        for k, val in newvals.items():
            text = _set_conf_param(text, k, val)
        save_client_conf(pub, text)
        owner = cdata(pub).get("owner")
        if owner:
            send(owner, "🔄 Параметры VPN обновлены — вот новая конфигурация. Старая больше не подключится.")
            send_client_conf(owner, c["name"], c["ip"], text)
            reissued.append(c["name"])
        else:
            unowned.append(c["name"])
    return reissued, unowned, appmade


def _reissue_configs(transform):
    """Перезаписать сохранённые конфиги клиентов (transform(text)->text) и разослать владельцам
    кабинета тем, у кого конфиг изменился. -> (отправлено, без_кабинета, из_приложения)."""
    reissued, unowned, appmade = [], [], 0
    for c in get_clients():
        pub = c["pub"]
        if not c["has_conf"]:
            appmade += 1
            continue
        try:
            with open(conf_path(pub), encoding="utf-8") as f:
                text = f.read()
        except OSError:
            continue
        new = transform(text)
        if new == text:
            continue   # уже в нужном виде — не трогаем и не спамим
        save_client_conf(pub, new)
        owner = cdata(pub).get("owner")
        if owner:
            send(owner, "🔄 Обновлены сетевые настройки VPN — вот новая конфигурация. Старую можно удалить.")
            send_client_conf(owner, c["name"], c["ip"], new)
            reissued.append(c["name"])
        else:
            unowned.append(c["name"])
    return reissued, unowned, appmade


def reissue_allowed_ips():
    """Переписать AllowedIPs под текущий режим IPv6 и разослать владельцам кабинета."""
    return _reissue_configs(lambda t: _set_conf_param(t, "AllowedIPs", client_allowed_ips()))


def reissue_mtu():
    """Переписать MTU под текущее значение client_mtu() и разослать владельцам кабинета."""
    return _reissue_configs(lambda t: _set_conf_param(t, "MTU", client_mtu()))


def _set_endpoint_ip(text, ip):
    """Заменить IP в строке Endpoint (порт сохранить)."""
    return re.sub(r"(?mi)^(\s*Endpoint\s*=\s*)[^:\s]+(:\d+.*)$",
                  lambda m: m.group(1) + ip + m.group(2), text)


def reissue_awg_endpoint():
    """Переписать Endpoint-IP в конфигах AmneziaWG под awg_endpoint_ip() и разослать."""
    return _reissue_configs(lambda t: _set_endpoint_ip(t, awg_endpoint_ip()))


def do_rotate_obfs(chat):
    send(chat, "⏳ Меняю маскировку (H1–H4) и перезапускаю VPN (~10 c, клиенты переподключатся)…")
    newvals = gen_headers()
    try:
        ok, msg = set_obfs_headers(newvals)
    except Exception as ex:
        log("rotate_obfs:", traceback.format_exc())
        send(chat, "❌ Ошибка при смене маскировки: %s. Параметры могли не измениться — проверьте 📊 Статус." % e(str(ex)),
             [[btn("⬅️ Назад", "obfs")]])
        return
    if not ok:
        send(chat, "❌ Не удалось: %s. Клиенты не затронуты." % e(msg), [[btn("⬅️ Назад", "obfs")]])
        return
    reissued, unowned, appmade = reissue_after_rotation(newvals)
    txt = ["✅ Маскировка обновлена, VPN поднялся. Новые заголовки: <code>%s</code>"
           % e(" ".join("%s=%s" % (k, newvals[k]) for k in ("H1", "H2", "H3", "H4"))),
           "Перевыпущено и отправлено клиентам с кабинетом: %d" % len(reissued)]
    if unowned:
        txt.append("Без кабинета — раздайте конфиг вручную (карточка клиента → «Конфиг + QR»): %d" % len(unowned))
    if appmade:
        txt.append("Созданы в приложении Amnezia — переимпортируйте из приложения: %d" % appmade)
    send(chat, "\n".join(txt), [[btn("⬅️ Назад", "obfs")]])


def view_obfs():
    h = obfs_headers()
    if not h:
        return ("<b>🕵️ Маскировка</b>\n\nВ конфиге сервера нет H1–H4 — эта версия AmneziaWG их не "
                "использует, менять нечего.", [[btn("⬅️ Сервис", "service")]])
    vanilla = all(h.get(k) == str(i) for i, k in enumerate(("H1", "H2", "H3", "H4"), 1))
    lines = ["<b>🕵️ Маскировка трафика</b> (заголовки AmneziaWG H1–H4)",
             "Текущие: <code>%s</code>" % e(" ".join("%s=%s" % (k, h[k]) for k in ("H1", "H2", "H3", "H4") if k in h))]
    if vanilla:
        lines.append("\n🔴 Заголовки = 1,2,3,4 — как у ванильного WireGuard, который DPI распознаёт. "
                     "Рекомендую сменить.")
    lines.append("\nСмена даёт серверу уникальную подпись и ломает сигнатуры DPI.\n"
                 "⚠️ VPN перезапустится (~10 c), и всем клиентам нужен новый конфиг — "
                 "бот перевышлет тем, у кого есть кабинет; остальных нужно раздать вручную.")
    auto = CFG.get("auto_rotate")
    lines.append("\n🤖 Автосмена при подозрении на блок: <b>%s</b>." % ("включена" if auto else "выключена"))
    if auto:
        lines.append("Если сервер исправен, но все активные клиенты разом отвалились, бот сам сменит "
                     "маскировку (не чаще раза в 6 ч). Это серверная эвристика, не канарейка — возможны "
                     "ложные срабатывания и лишние переподключения. Включайте после проверки кнопки вручную.")
    kb = [[btn("🎲 Сменить маскировку", "obfsrot")],
          [btn("🤖 Автосмена: ВКЛ (выключить)" if auto else "🤖 Автосмена: выкл (включить)", "obfsauto")],
          [btn("⬅️ Сервис", "service")]]
    return "\n".join(lines), kb


# ---------- XRay (VLESS + Reality) — запасной протокол против DPI ----------
XRAY_CONTAINER = "xray"
XRAY_DIR = "/etc/xray"
XRAY_CONF = XRAY_DIR + "/config.json"
XRAY_IMAGE = "teddysun/xray"
XRAY_SNI_DEFAULT = "www.microsoft.com"
XRAY_DNS_PATH = os.path.join(DATA_DIR, "xray_dns.json")   # постоянный per-client лог доменов XRay
XRAY_DNS_MAX = 400                                        # записей на клиента (кольцевой буфер)
_xray_dns = None           # {email: [[ts, host], ...]}
_xray_dns_since = 0        # unix ts последнего инкрементального сбора из access-лога


def xray_cfg():
    return CFG.setdefault("xray", {})


def xray_installed():
    return bool(xray_cfg().get("privkey"))


def xray_sni():
    return (xray_cfg().get("sni") or "").strip() or XRAY_SNI_DEFAULT


def xray_gen_keys():
    """Пара ключей Reality через `xray x25519`. -> (private, public)."""
    rc, out, err = run(["docker", "run", "--rm", XRAY_IMAGE, "xray", "x25519"], timeout=120)
    if rc != 0:
        raise RuntimeError("xray x25519: " + (err.strip() or out.strip())[:200])
    vals = re.findall(r":\s*([A-Za-z0-9_-]{43,44})", out)
    if len(vals) < 2:
        raise RuntimeError("не удалось разобрать ключи x25519")
    return vals[0], vals[1]


XRAY_API_PORT = 10085


def xray_email(pub):
    """Идентификатор клиента в статистике XRay (ключ per-user stats)."""
    return pub


def xray_build_config():
    """Собрать dict config.json: VLESS Reality + StatsService API (онлайн/трафик по клиентам)."""
    c = xray_cfg()
    clients = [{"id": cdata(pub).get("xray_uuid"), "flow": "xtls-rprx-vision", "email": xray_email(pub)}
               for pub in CFG.get("clients", {})
               if cdata(pub).get("xray_uuid") and not is_blocked(pub)]   # заблокированных не впускаем
    return {
        "log": {"loglevel": "warning"},
        "stats": {},
        "api": {"tag": "api", "services": ["StatsService"]},
        "policy": {"levels": {"0": {"statsUserUplink": True, "statsUserDownlink": True}},
                   "system": {"statsInboundUplink": True, "statsInboundDownlink": True}},
        # DNS через AdGuard: рекламные/трекерные домены он резолвит в 0.0.0.0 → соединение не
        # устанавливается, реклама режется теми же фильтрами, что и у AmneziaWG. Фолбэк 1.1.1.1,
        # если AdGuard недоступен (тогда без фильтрации, но интернет работает).
        "dns": {"servers": [ADGUARD_IP, "1.1.1.1"]},
        "inbounds": [{
            "listen": "0.0.0.0", "port": c.get("port", 443), "protocol": "vless",
            "settings": {"clients": clients, "decryption": "none"},
            "streamSettings": {"network": "tcp", "security": "reality", "realitySettings": {
                "dest": xray_sni() + ":443", "serverNames": [xray_sni()],
                "privateKey": c.get("privkey", ""), "shortIds": [c.get("sid", "")]}},
            "sniffing": {"enabled": True, "destOverride": ["http", "tls", "quic"]}}, {
            "listen": "127.0.0.1", "port": XRAY_API_PORT, "protocol": "dokodemo-door",
            "settings": {"address": "127.0.0.1"}, "tag": "api"}],
        # UseIPv4: freedom резолвит домен (из sniffing) через AdGuard и применяет фильтр; только IPv4,
        # чтобы на IPv4-only сервере не было «чёрной дыры» IPv6
        "outbounds": [{"protocol": "freedom", "settings": {"domainStrategy": "UseIPv4"}}],
        "routing": {"rules": [{"type": "field", "inboundTag": ["api"], "outboundTag": "api"}]},
    }


def xray_write_config():
    """Записать config.json на хост (смонтирован в контейнер)."""
    os.makedirs(XRAY_DIR, exist_ok=True)
    tmp = XRAY_CONF + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(xray_build_config(), f, indent=2, ensure_ascii=False)
    os.replace(tmp, XRAY_CONF)


def xray_stats():
    """Трафик по клиентам XRay через StatsService. -> {email: {'up':байт,'down':байт}} или {}."""
    rc, out, _ = run(["docker", "exec", XRAY_CONTAINER, "xray", "api", "statsquery",
                      "--server=127.0.0.1:%d" % XRAY_API_PORT], timeout=15)
    res = {}
    if rc != 0:
        return res
    try:
        data = json.loads(out)
    except ValueError:
        return res
    for s in data.get("stat") or []:
        parts = (s.get("name") or "").split(">>>")
        if len(parts) == 4 and parts[0] == "user" and parts[2] == "traffic":
            d = res.setdefault(parts[1], {"up": 0, "down": 0})
            try:
                val = int(s.get("value") or 0)
            except (TypeError, ValueError):
                val = 0
            if parts[3] == "uplink":
                d["up"] = val
            elif parts[3] == "downlink":
                d["down"] = val
    return res


def xray_online(pub):
    """Сколько онлайн-соединений у клиента XRay сейчас (best-effort). -> int или None, если недоступно."""
    rc, out, _ = run(["docker", "exec", XRAY_CONTAINER, "xray", "api", "statsonline",
                      "--server=127.0.0.1:%d" % XRAY_API_PORT, "-email", xray_email(pub)], timeout=10)
    if rc != 0:
        return None
    m = re.search(r"(\d+)", out)
    return int(m.group(1)) if m else None


def xray_requests(pub, tail=4000, limit=25):
    """Недавние назначения XRay-клиента (host) из access-логов контейнера.
    -> [(host, count)], свежие — первыми. (Аналог «Запросов» AdGuard, но для XRay.)"""
    rc, out, err = run(["docker", "logs", "--tail", str(tail), XRAY_CONTAINER], timeout=25)
    marker = "email: " + xray_email(pub)
    counts = collections.OrderedDict()
    for line in (out + err).splitlines():
        if marker not in line:
            continue
        m = re.search(r"accepted\s+\S+?:(.+?):\d+\s+email:", line)
        if not m:
            continue
        host = m.group(1).strip()
        counts[host] = counts.get(host, 0) + 1
        counts.move_to_end(host)
    return list(counts.items())[::-1][:limit]


def xray_src_ips(pub, tail=1500):
    """IP-адреса, с которых подключался XRay-клиент (из логов). -> (последний_ip, множество_ip)."""
    rc, out, err = run(["docker", "logs", "--tail", str(tail), XRAY_CONTAINER], timeout=20)
    marker = "email: " + xray_email(pub)
    last, ips = "", set()
    for line in (out + err).splitlines():
        if marker not in line:
            continue
        m = re.search(r"from\s+([0-9.]+):\d+\s+accepted", line)
        if m:
            last = m.group(1)
            ips.add(last)
    return last, ips


def _xray_dns_load():
    global _xray_dns
    if _xray_dns is None:
        try:
            with open(XRAY_DNS_PATH, encoding="utf-8") as f:
                _xray_dns = json.load(f)
            if not isinstance(_xray_dns, dict):
                _xray_dns = {}
        except (OSError, ValueError):
            _xray_dns = {}
    return _xray_dns


def _xray_dns_save():
    try:
        with open(XRAY_DNS_PATH + ".tmp", "w", encoding="utf-8") as f:
            json.dump(_xray_dns, f, ensure_ascii=False)
        os.chmod(XRAY_DNS_PATH + ".tmp", 0o600)
        os.replace(XRAY_DNS_PATH + ".tmp", XRAY_DNS_PATH)
    except OSError:
        log("xray_dns save failed")


def _parse_xray_ts(line):
    m = re.match(r"(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})", line)
    if m:
        try:
            return int(time.mktime(time.strptime(m.group(1), "%Y/%m/%d %H:%M:%S")))
        except (ValueError, OverflowError):
            pass
    return int(time.time())


def harvest_xray_dns():
    """Инкрементально перенести новые домены из access-лога XRay в постоянный per-client лог.
    Вызывается из monitor раз в минуту; переживает ротацию docker-логов."""
    global _xray_dns_since
    store = _xray_dns_load()
    since = _xray_dns_since or (int(time.time()) - 300)
    rc, out, err = run(["docker", "logs", "--since", str(since), XRAY_CONTAINER], timeout=25)
    if rc not in (0, None):
        return
    _xray_dns_since = int(time.time())
    changed = False
    for line in (out + err).splitlines():
        m = re.search(r"accepted\s+\S+?:(.+?):\d+\s+email:\s*(\S+)", line)
        if not m:
            continue
        host, email = m.group(1).strip(), m.group(2).strip()
        lst = store.setdefault(email, [])
        lst.append([_parse_xray_ts(line), host])
        if len(lst) > XRAY_DNS_MAX:
            del lst[:-XRAY_DNS_MAX]
        changed = True
    if changed:
        _xray_dns_save()


def xray_restart():
    run(["docker", "restart", XRAY_CONTAINER], timeout=60)


def install_xray():
    """Поднять контейнер XRay с Reality. -> (ok, сообщение)."""
    rc, _, err = run(["docker", "pull", "-q", XRAY_IMAGE], timeout=300)
    if rc != 0:
        return False, "не удалось скачать образ XRay: " + err.strip()[:200]
    c = xray_cfg()
    if not c.get("privkey"):
        import secrets
        priv, pub = xray_gen_keys()
        c.update(privkey=priv, pubkey=pub, sid=secrets.token_hex(4), port=443)
        c.setdefault("sni", XRAY_SNI_DEFAULT)
        save_cfg()
    xray_write_config()
    run(["docker", "rm", "-f", XRAY_CONTAINER], timeout=60)
    rc, _, err = run(["docker", "run", "-d", "--name", XRAY_CONTAINER, "--restart", "unless-stopped",
                      "-p", "%d:%d" % (c.get("port", 443), c.get("port", 443)),
                      "-v", XRAY_DIR + ":/etc/xray", XRAY_IMAGE], timeout=120)
    if rc != 0:
        return False, "не удалось запустить контейнер: " + err.strip()[:200]
    # в сеть AdGuard — чтобы XRay мог резолвить через него (блокировка рекламы)
    run(["docker", "network", "connect", "amnezia-dns-net", XRAY_CONTAINER], timeout=30)
    run(["ufw", "allow", "%d/tcp" % c.get("port", 443)], timeout=30)
    time.sleep(2)
    if not container_state(XRAY_CONTAINER)[0]:
        rc2, logs, _ = run(["docker", "logs", "--tail", "15", XRAY_CONTAINER], timeout=20)
        return False, "контейнер не запустился:\n" + e(logs.strip()[-400:])
    return True, "ok"


def vless_url(pub):
    c = xray_cfg()
    uid = cdata(pub).get("xray_uuid")
    cl = find_client(pub)
    name = urllib.parse.quote((cl["name"] if cl else "xray")[:40])
    return ("vless://%s@%s:%d?encryption=none&flow=xtls-rprx-vision&security=reality"
            "&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp#%s"
            % (uid, xray_ip(), c.get("port", 443), urllib.parse.quote(xray_sni()),
               c.get("pubkey", ""), c.get("sid", ""), name))


def ensure_xray(pub):
    """Выдать клиенту XRay (создать uuid и перезаписать конфиг XRay), если ещё не выдан."""
    if not cdata(pub).get("xray_uuid"):
        set_cdata(pub, xray_uuid=str(uuid.uuid4()))
        xray_write_config()
        xray_restart()


def give_xray(chat, pub):
    c = find_client(pub)
    ensure_xray(pub)
    url = vless_url(pub)
    send(chat, "🧅 <b>XRay (VLESS Reality)</b> для <b>%s</b> — запасной вход, если AmneziaWG заблокируют.\n"
               "Импортируйте в v2rayNG / NekoBox / Hiddify по ссылке или QR:\n<code>%s</code>" % (e(c["name"] if c else "?"), e(url)))
    png = qr_png(url)
    if png:
        send_photo(chat, png, "QR XRay для «%s»" % e(c["name"] if c else "?"))


def remove_xray(pub):
    if cdata(pub).get("xray_uuid"):
        set_cdata(pub, xray_uuid=None)
        xray_write_config()
        xray_restart()


# ====================== подписка для Happ (HTTP, MVP) ======================
# Бот поднимает лёгкий HTTP-сервер на SUB_PORT и по токену отдаёт клиенту base64-список
# его ссылок (VLESS из XRay) + заголовки Happ (profile-title, subscription-userinfo).
# По HTTP (без TLS): доступ ограничен токеном в ссылке. Для TLS нужен домен (отдельный шаг).
SUB_PORT = 8880
_sub_httpd = None
_sub_lock = threading.Lock()


def sub_enabled():
    return bool(CFG.get("sub_enabled"))


def sub_host():
    """Хост для ссылки-подписки: заданный админом или внешний IP сервера."""
    return (CFG.get("sub_host") or "").strip() or server_ip()


def sub_token(pub, create=True):
    tok = cdata(pub).get("sub_token")
    if not tok and create:
        tok = base64.urlsafe_b64encode(os.urandom(12)).decode().rstrip("=")
        set_cdata(pub, sub_token=tok)
    return tok


def client_by_sub_token(tok):
    if not tok:
        return None
    for pub, cd in CFG.get("clients", {}).items():
        if cd.get("sub_token") == tok:
            return pub
    return None


def sub_url(pub):
    return "http://%s:%d/sub/%s" % (sub_host(), SUB_PORT, sub_token(pub))


def _title_header(name):
    """profile-title: ASCII — как есть; иначе base64 (заголовки HTTP не любят не-ASCII)."""
    name = name[:25]
    try:
        name.encode("ascii")
        return name
    except UnicodeEncodeError:
        return "base64:" + base64.b64encode(name.encode()).decode()


def sub_payload(pub):
    """(тело base64, заголовки Happ) для клиента, или (None, {}), если отдавать нечего."""
    cd = cdata(pub)
    links = []
    if cd.get("xray_uuid") and xray_installed():
        links.append(vless_url(pub))
    if not links:
        return None, {}
    body = base64.b64encode("\n".join(links).encode()).decode()
    used = used_bytes(pub)
    total = (cd.get("limit_gb") or 0) * GB
    expire = 0
    if cd.get("expires"):
        try:
            expire = int(time.mktime(time.strptime(cd["expires"], "%Y-%m-%d"))) + 86400
        except (ValueError, OverflowError):
            expire = 0
    headers = {
        "Profile-Title": _title_header(srv_name()),
        "Subscription-Userinfo": "upload=0; download=%d; total=%d; expire=%d" % (used, total, expire),
        "Profile-Update-Interval": "12",
        "Content-Type": "text/plain; charset=utf-8",
    }
    return body, headers


# Определение клиентского приложения по User-Agent запроса подписки
SUB_CLIENTS = [("happ", "Happ"), ("hiddify", "Hiddify"), ("v2rayng", "v2rayNG"),
               ("nekobox", "NekoBox"), ("nekoray", "NekoRay"), ("streisand", "Streisand"),
               ("shadowrocket", "Shadowrocket"), ("sing-box", "sing-box"), ("clash", "Clash"),
               ("foxray", "FoXray"), ("v2box", "V2Box")]


def client_app_label(ua):
    u = (ua or "").lower()
    for key, name in SUB_CLIENTS:
        if key in u:
            return name
    return ((ua or "").strip() or "неизвестно")[:40]


def sub_record_fetch(pub, ua):
    """Запомнить, что подписку клиента загрузили (каким приложением и когда) — детект Happ и т.п."""
    set_cdata(pub, sub_seen={"ts": int(time.time()), "app": client_app_label(ua)})


class _SubHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def _deny(self, code=404):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        try:
            if not sub_enabled():
                return self._deny(503)
            path = self.path.split("?", 1)[0]
            if not path.startswith("/sub/"):
                return self._deny()
            pub = client_by_sub_token(path[len("/sub/"):].strip("/"))
            if not pub:
                return self._deny()
            cd = cdata(pub)
            if is_blocked(pub) or cd.get("auto_off") or is_expired(cd):
                return self._deny(403)
            body, headers = sub_payload(pub)
            if not body:
                return self._deny()
            data = body.encode()
            self.send_response(200)
            for k, v in headers.items():
                self.send_header(k, v)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            try:
                sub_record_fetch(pub, self.headers.get("User-Agent", ""))
            except Exception:
                pass
        except Exception:
            log("sub handler:", traceback.format_exc())
            try:
                self._deny(500)
            except Exception:
                pass


def start_sub_server():
    global _sub_httpd
    with _sub_lock:
        if _sub_httpd is not None:
            return True
        try:
            httpd = http.server.ThreadingHTTPServer(("0.0.0.0", SUB_PORT), _SubHandler)
        except OSError as ex:
            log("sub server bind:", ex)
            return False
        _sub_httpd = httpd
        threading.Thread(target=httpd.serve_forever, daemon=True).start()
        log("sub server on :%d" % SUB_PORT)
        return True


def stop_sub_server():
    global _sub_httpd
    with _sub_lock:
        if _sub_httpd is not None:
            try:
                _sub_httpd.shutdown()
                _sub_httpd.server_close()
            except Exception:
                pass
            _sub_httpd = None


def sub_firewall(open_):
    """Открыть/закрыть порт подписки в ufw, если он активен (best-effort)."""
    rc, out, _ = run(["ufw", "status"], timeout=10)
    if rc != 0 or "Status: active" not in out:
        return
    if open_:
        run(["ufw", "allow", "%d/tcp" % SUB_PORT], timeout=15)
    else:
        run(["ufw", "delete", "allow", "%d/tcp" % SUB_PORT], timeout=15)


def set_sub_enabled(on):
    CFG["sub_enabled"] = bool(on)
    save_cfg()
    if on:
        start_sub_server()
        sub_firewall(True)
    else:
        stop_sub_server()
        sub_firewall(False)


def view_sub():
    on = sub_enabled()
    lines = ["<b>🔗 Подписки для Happ</b>",
             "Статус: <b>%s</b>" % ("включены" if on else "выключены"),
             "Адрес подписки: <code>http://%s:%d/sub/…</code>" % (e(sub_host()), SUB_PORT)]
    if not xray_installed():
        lines.append("\n⚠️ Подписка отдаёт VLESS (XRay). Сначала установите XRay (⚙️ Сервис → 🧅 XRay) и "
                     "выдайте его клиентам — иначе подписка будет пустой.")
    lines.append("\nКак выдать клиенту: его карточка → «🔗 Подписка (Happ)». Пользователь добавляет ссылку в "
                 "Happ как подписку — она обновляется сама и показывает срок и остаток трафика.")
    lines.append("\n⚠️ По HTTP список конфигов идёт без шифрования (доступ ограничен токеном в ссылке). "
                 "Порт <b>%d</b> должен быть открыт у хостера." % SUB_PORT)
    kb = [[btn("🔴 Выключить" if on else "🟢 Включить", "subtgl")],
          [btn("✏️ Хост в ссылке", "subhost")],
          [btn("⬅️ Сервис", "service")]]
    return "\n".join(lines), kb


def give_sub(chat, pub):
    c = find_client(pub)
    if not sub_enabled():
        send(chat, "🔗 Подписки выключены. Включите: ⚙️ Сервис → «🔗 Подписки для Happ».",
             [[btn("🔗 Подписки", "sub")], [btn("👤 Клиент", "c:" + pub)]])
        return
    if not (cdata(pub).get("xray_uuid") and xray_installed()):
        send(chat, "Сначала выдайте этому клиенту XRay (кнопка «🧅 Дать XRay») — подписка несёт VLESS.",
             [[btn("👤 Клиент", "c:" + pub)]])
        return
    url = sub_url(pub)
    send(chat, "🔗 <b>Подписка Happ</b> для <b>%s</b>.\nДобавьте ссылку в Happ как подписку (Subscription) — "
               "она сама обновляется и показывает срок/трафик:\n<code>%s</code>" % (e(c["name"] if c else "?"), e(url)),
         [[btn("🗑 Сбросить ссылку", "subrst:" + pub), btn("👤 Клиент", "c:" + pub)]])
    png = qr_png(url)
    if png:
        send_photo(chat, png, "QR подписки Happ для «%s»" % e(c["name"] if c else "?"))


def view_xray():
    c = xray_cfg()
    if not xray_installed():
        return ("<b>🧅 XRay (VLESS + Reality)</b>\n\nЗапасной протокол, стойкий к DPI: когда AmneziaWG "
                "режут, клиент переключается на него. Слушает порт 443, маскируется под обычный HTTPS-сайт.\n\n"
                "⚠️ Займёт порт 443 и ресурсы. После установки выдавайте клиентам кнопкой в их карточке.",
                [[btn("⬇️ Установить XRay", "xrinstall")], [btn("⬅️ Сервис", "service")]])
    running = container_state(XRAY_CONTAINER)[0]
    n = sum(1 for pub in CFG.get("clients", {}) if cdata(pub).get("xray_uuid"))
    lines = ["<b>🧅 XRay (VLESS + Reality)</b>",
             "%s Контейнер: %s" % (ok_icon(running), "работает" if running else "не запущен"),
             "Маскировка (SNI): <b>%s</b>" % e(xray_sni()),
             "Порт: %d · клиентов с XRay: %d" % (c.get("port", 443), n),
             "\nВыдавайте XRay клиентам в их карточке («🧅 Дать XRay»)."]
    kb = [[btn("✏️ Сайт маскировки (SNI)", "xrsni"), btn("🔁 Перезапустить", "xrrestart")],
          [btn("♻️ Переустановить", "xrinstall"), btn("🗑 Удалить XRay", "xrremove")],
          [btn("⬅️ Сервис", "service")]]
    return "\n".join(lines), kb


# ---------- канарейка: установка на хост в РФ ----------
CANARY_NAME = "canary"
# ставим канарейку из ветки main (не зависит от канала релиза — работает и с предрелизом)
CANARY_INSTALLER = "https://raw.githubusercontent.com/%s/main/canary/install-canary.sh" % REPO


def canary_conf_b64():
    """Конфиг канареечного клиента (создаётся при необходимости) в base64."""
    c = next((c for c in get_clients() if c["name"] == CANARY_NAME and c["has_conf"]), None)
    if c:
        with open(conf_path(c["pub"]), encoding="utf-8") as f:
            text = f.read()
    else:
        r = create_client(CANARY_NAME)
        ag_sync()
        text = r["conf"]
    return base64.b64encode(text.encode()).decode()


def canary_install_cmd(admin_chat):
    """Готовая команда для запуска на Linux-хосте в России."""
    label = re.sub(r"[^\w .-]", "", srv_name())[:30] or "canary"
    return ("curl -fsSL %s | bash -s -- --token %s --chat %s --label '%s' --conf-b64 %s"
            % (CANARY_INSTALLER, CFG.get("token", ""), admin_chat, label, canary_conf_b64()))


def view_canary():
    text = ("<b>🩺 Канарейка</b>\n\n"
            "Проверяет доступность VPN из сети пользователя (нужен отдельный Linux-хост "
            "<b>в России</b>) и шлёт тревогу при блокировке.\n\n"
            "• <b>Команда установки</b> — пришлю строку, вставьте её на хосте (от root). "
            "Скрипт поставит канарейку и защитит хост (ufw, fail2ban, автообновления, BBR).\n"
            "• <b>Установить по SSH</b> — бот сам зайдёт и поставит (нужны логин и пароль хоста).\n\n"
            "⚠️ В обоих случаях токен бота окажется на хосте канарейки.")
    kb = [[btn("📋 Команда установки", "caninstall")],
          [btn("🔐 Установить по SSH", "canssh")],
          BACK]
    return text, kb


def do_canary_ssh(chat, line):
    parts = line.split()
    if len(parts) < 2 or "@" not in parts[0]:
        send(chat, "Формат: <code>root@IP[:порт] пароль [метка]</code>. /cancel — отмена")
        return
    dest, password = parts[0], parts[1]
    label = re.sub(r"[^\w .-]", "", " ".join(parts[2:]))[:30] or "canary"
    user_host, _, port = dest.partition(":")
    port = port or "22"
    if not shutil.which("sshpass") or not shutil.which("ssh"):
        send(chat, "На сервере нет <code>sshpass</code>/<code>ssh</code>. Обновите набор "
                   "(⚙️ Сервис → «Обновить набор») — он их поставит — и повторите.", [[btn("⬅️ Канарейка", "canary")]])
        return
    send(chat, "⏳ Подключаюсь к <code>%s</code> и ставлю канарейку. Это может занять несколько минут…" % e(user_host))
    try:
        b64 = canary_conf_b64()
    except Exception as ex:
        send(chat, "❌ Не удалось подготовить конфиг канарейки: %s" % e(str(ex)), [[btn("⬅️ Канарейка", "canary")]])
        return
    remote = ("curl -fsSL %s | bash -s -- --token %s --chat %s --label '%s' --conf-b64 %s"
              % (CANARY_INSTALLER, CFG.get("token", ""), chat, label, b64))
    env = dict(os.environ, SSHPASS=password)
    rc, out, err = run(["sshpass", "-e", "ssh", "-o", "StrictHostKeyChecking=accept-new",
                        "-o", "ConnectTimeout=20", "-p", port, user_host, remote], env=env, timeout=600)
    tail = e((out + err).strip()[-1200:] or "нет вывода")
    if rc == 0:
        send(chat, "✅ Канарейка установлена на <code>%s</code>.\n\n<pre>%s</pre>" % (e(user_host), tail),
             [[btn("⬅️ Канарейка", "canary")]])
    else:
        hint = "неверные логин/пароль/хост или нет SSH" if rc in (5, 255) else "см. вывод"
        send(chat, "❌ Не удалось (код %d, %s):\n\n<pre>%s</pre>" % (rc, hint, tail),
             [[btn("⬅️ Канарейка", "canary")]])


# ====================== несколько серверов (управление по SSH) ======================
# Фундамент: реестр серверов + собственный SSH-ключ бота + регистрация по одноразовому
# паролю (пароль НЕ сохраняется) + проверка связи. Выдача конфигов/статистика по
# удалённым серверам будут добавлены отдельными шагами поверх этого слоя.
SSH_KEY = os.path.join(DATA_DIR, "ssh_id_ed25519")


def ssh_key_ready():
    """Сгенерировать ключ бота (один раз). -> путь к приватному ключу или None."""
    if os.path.exists(SSH_KEY):
        return SSH_KEY
    if not shutil.which("ssh-keygen"):
        return None
    os.makedirs(DATA_DIR, exist_ok=True)
    rc, _, _ = run(["ssh-keygen", "-t", "ed25519", "-N", "", "-q", "-f", SSH_KEY, "-C", "vpn-kit-bot"],
                   timeout=30)
    return SSH_KEY if rc == 0 and os.path.exists(SSH_KEY) else None


def ssh_pubkey():
    try:
        with open(SSH_KEY + ".pub", encoding="utf-8") as f:
            return f.read().strip()
    except OSError:
        return ""


def servers():
    return CFG.setdefault("servers", [])


def server_by_id(sid):
    return next((s for s in servers() if s.get("id") == sid), None)


def ssh_argv(srv, connect_timeout=12):
    return ["ssh", "-i", SSH_KEY, "-p", str(srv.get("port", 22)),
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ConnectTimeout=%d" % connect_timeout,
            "%s@%s" % (srv.get("user", "root"), srv["host"])]


def ssh_run(srv, remote_cmd, timeout=30):
    """Выполнить команду на удалённом сервере по ключу. -> (rc, out, err)."""
    return run(ssh_argv(srv) + [remote_cmd], timeout=timeout)


def parse_ssh_line(line):
    """'root@IP[:порт] пароль [метка]' -> (user, host, port, password, label) или None."""
    parts = line.split()
    if len(parts) < 2 or "@" not in parts[0]:
        return None
    dest, password = parts[0], parts[1]
    label = re.sub(r"[^\w .-]", "", " ".join(parts[2:]))[:30]
    user, _, hp = dest.partition("@")
    host, _, port = hp.partition(":")
    if not user or not host:
        return None
    return user, host, (int(port) if port.isdigit() else 22), password, label


def server_probe(srv):
    """Проверить вход по ключу и окружение удалённого сервера. -> (ok, инфо)."""
    rc, out, _ = ssh_run(srv, "docker ps --format '{{.Names}}' 2>/dev/null; echo '---'; uname -sr", timeout=25)
    if rc != 0:
        return False, "нет входа по ключу (код %d)" % rc
    names = out.split("---")[0].split()
    awg = AWG_CONTAINER in names
    return True, "docker: %s; AmneziaWG: %s" % (
        ("контейнеров %d" % len(names)) if names else "нет контейнеров",
        "найден" if awg else "НЕ найден")


def server_register(name, host, port, user, password):
    """Поставить публичный ключ бота на сервер одноразовым паролем и проверить вход по ключу.
    Пароль НЕ сохраняется. -> (ok, сообщение)."""
    if not (shutil.which("ssh") and shutil.which("sshpass")):
        return False, "на сервере бота нет ssh/sshpass — обновите набор и повторите"
    if not ssh_key_ready():
        return False, "не удалось создать SSH-ключ бота"
    pub = ssh_pubkey()
    if not pub:
        return False, "нет публичного ключа бота"
    srv = {"id": "s%d" % int(time.time()), "name": name or host, "host": host,
           "port": int(port), "user": user}
    install = ("mkdir -p ~/.ssh && chmod 700 ~/.ssh && touch ~/.ssh/authorized_keys && "
               "grep -qxF '%s' ~/.ssh/authorized_keys || echo '%s' >> ~/.ssh/authorized_keys; "
               "chmod 600 ~/.ssh/authorized_keys" % (pub, pub))
    env = dict(os.environ, SSHPASS=password)
    rc, _, err = run(["sshpass", "-e", "ssh", "-o", "StrictHostKeyChecking=accept-new",
                      "-o", "ConnectTimeout=20", "-p", str(port), "%s@%s" % (user, host), install],
                     env=env, timeout=60)
    if rc != 0:
        hint = "проверьте логин/пароль/хост/порт" if rc in (5, 255) else "см. код"
        return False, "не удалось установить ключ (код %d, %s)" % (rc, hint)
    ok, info = server_probe(srv)
    if not ok:
        return False, "ключ установлен, но проверка не прошла: " + info
    servers().append(srv)
    save_cfg()
    return True, info


def view_proto_ip():
    ips = public_ips()
    awg = (CFG.get("awg_ip") or "").strip()
    xr = (CFG.get("xray_ip") or "").strip()
    try:
        auto = server_ip()
    except Exception:
        auto = "?"
    lines = ["<b>🔀 Протоколы по адресам</b>",
             "Разводит протоколы по разным публичным IP: клиентам выдаются ссылки с выбранным адресом.",
             "",
             "AmneziaWG → <code>%s</code>" % e(awg or ("авто (%s)" % auto)),
             "XRay → <code>%s</code>" % e(xr or ("авто (%s)" % auto))]
    if len(ips) < 2:
        lines.append("\n⚠️ На сервере найден только один публичный IPv4 — разводить не по чему. "
                     "Список: <code>%s</code>" % e(", ".join(ips) or "—"))
    lines.append("\nℹ️ Сервисы по-прежнему слушают на всех адресах; это направляет клиентов на нужный IP. "
                 "Если IP с одним протоколом заблокируют, второй протокол на другом IP не пострадает.")
    kb = [[btn("📡 AmneziaWG: адрес", "pip:awg")],
          [btn("🧅 XRay: адрес", "pip:xray")],
          [btn("⬅️ Интерфейсы", "ifaces")]]
    return "\n".join(lines), kb


def view_proto_pick(proto):
    ips = public_ips()
    title = "AmneziaWG" if proto == "awg" else "XRay"
    kb = [[btn("🔁 Авто (внешний IP)", "pipset:%s:-" % proto)]]
    for ip in ips:
        kb.append([btn(ip, "pipset:%s:%s" % (proto, ip))])
    kb.append([btn("⬅️ Назад", "proto")])
    return ("🔀 Выберите публичный IP для <b>%s</b>:" % title, kb)


def do_proto_ip_set(chat, proto, ip):
    key = "awg_ip" if proto == "awg" else "xray_ip"
    if ip == "-":
        CFG.pop(key, None)
    else:
        CFG[key] = ip
    save_cfg()
    if proto == "awg":
        send(chat, "⏳ Обновляю Endpoint в конфигах AmneziaWG и рассылаю клиентам с кабинетом…")
        _reissue_report(chat, *reissue_awg_endpoint())
    else:
        send(chat, "✅ XRay теперь выдаётся с адресом <code>%s</code>. Перевыдайте XRay-ссылки/подписки "
                   "клиентам (в карточке), старые со старым адресом перестанут подключаться."
                   % e(xray_ip()), [[btn("⬅️ Протоколы", "proto")]])


def view_ifaces():
    ifs = list_ifaces()
    wan = wan_iface()
    try:
        myip = server_ip()
    except Exception:
        myip = "?"
    lines = ["<b>🧩 Интерфейсы и адреса</b>"]
    pub = []
    for it in ifs:
        tag = " · WAN" if it["name"] == wan else ""
        v4 = ", ".join(it["global_v4"] or it["v4"]) or "—"
        lines.append("%s <b>%s</b>%s: <code>%s</code>" % ("🟢" if it["up"] else "⚪️", e(it["name"]), tag, e(v4)))
        if it["v6"]:
            lines.append("   IPv6: <code>%s</code>" % e(", ".join(it["v6"][:3])))
        pub += it["global_v4"]
    if not ifs:
        lines.append("Не удалось получить список интерфейсов.")
    lines += ["", "Внешний IP (egress): <code>%s</code>" % e(myip),
              "Публичных IPv4 на сервере: <b>%d</b>" % len(set(pub))]
    lines.append("\nМожно развести протоколы по разным публичным IP — кнопка ниже.")
    kb = [[btn("🔀 Протоколы по адресам", "proto")],
          [btn("🔄 Обновить", "ifaces")], [btn("⬅️ Сервис", "service")]]
    return "\n".join(lines), kb


def view_servers():
    lines = ["<b>🖥 Серверы</b>",
             "Управление несколькими VPN-серверами из одного бота по SSH.", "",
             "🏠 <b>Этот сервер</b> — где работает бот (локальный)."]
    for s in servers():
        lines.append("• <b>%s</b> — <code>%s@%s:%d</code>" % (
            e(s["name"]), e(s.get("user", "root")), e(s["host"]), s.get("port", 22)))
    if not servers():
        lines.append("\nУдалённые серверы ещё не добавлены.")
    lines.append("\n⚠️ Сейчас доступны добавление сервера и проверка связи. Выдача конфигов и "
                 "статистика по удалённым серверам появятся в следующих шагах.")
    kb = [[btn("➕ Добавить сервер", "srvadd")]]
    for s in servers():
        kb.append([btn("🔌 %s — проверить" % s["name"], "srvtest:%s" % s["id"]),
                   btn("🗑", "srvdel:%s" % s["id"])])
    kb.append([btn("⬅️ Сервис", "service")])
    return "\n".join(lines), kb


client_filter = {}   # chat -> (поисковый запрос, режим)
CLIENT_MODES = ["all", "online", "off", "soon"]
MODE_LABEL = {"all": "все", "online": "онлайн", "off": "отключённые", "soon": "истекает ≤3д"}


def get_filter(chat):
    return client_filter.get(chat, ("", "all"))


def set_filter(chat, q=None, mode=None):
    oq, om = get_filter(chat)
    nq = oq if q is None else q
    nm = om if mode is None else mode
    if not nq and nm == "all":
        client_filter.pop(chat, None)
    else:
        client_filter[chat] = (nq, nm)


def client_matches(c, q, mode, now, soon_date):
    if q and q.lower() not in c["name"].lower() and q not in c["ip"]:
        return False
    if mode == "online":
        return is_online(c, now)
    if mode == "off":
        return is_blocked(c["pub"])
    if mode == "soon":
        exp = cdata(c["pub"]).get("expires")
        return bool(exp) and exp <= soon_date
    return True


def view_clients(chat=None):
    q, mode = get_filter(chat)
    now = time.time()
    soon_date = time.strftime("%Y-%m-%d", time.localtime(now + 3 * 86400))
    allcl = get_clients()
    cl = [c for c in allcl if client_matches(c, q, mode, now, soon_date)]
    lines = ["<b>👥 Клиенты</b> — показано %d из %d" % (len(cl), len(allcl))]
    filt = ([("поиск: «%s»" % e(q)) if q else ""] if q else []) + \
           ([("фильтр: %s" % MODE_LABEL[mode])] if mode != "all" else [])
    if filt:
        lines.append("  " + " · ".join(x for x in filt if x))
    lines += ["🟢 онлайн · ⚪️ нет 3 мин · ⛔ отключён · 🧅 XRay", ""]
    tr = load_traffic()
    kb = []
    shown = 0
    for c in cl:
        online = is_online(c, now)
        dot = "⛔" if is_blocked(c["pub"]) else "🟢" if online else "⚪️"
        if sum(len(x) for x in lines) < 3300:
            if c.get("proto") == "xray":
                lines.append("%s 🧅 <b>%s</b> · XRay · %s · %s/мес" % (
                    dot, e(c["name"]), ago(c["hs"]), hb(used_bytes(c["pub"], tr))))
            else:
                lines.append("%s <b>%s</b> · %s · %s · ⬇️%s ⬆️%s" % (
                    dot, e(c["name"]), c["ip"], ago(c["hs"]), hb(c["tx"]), hb(c["rx"])))
        if shown < 60:
            kb.append([btn("%s %s" % (dot, c["name"][:40]), "c:" + c["pub"])])
            shown += 1
    if len(cl) > 60:
        lines.append("\n…показаны первые 60 кнопок. Уточните поиск или фильтр.")
    if not cl:
        lines.append("Ничего не найдено." if (q or mode != "all") else "Клиентов пока нет.")
    ctl = [btn("🔍 Поиск", "csearch"), btn("Фильтр: %s" % MODE_LABEL[mode], "clmode")]
    if q or mode != "all":
        ctl.append(btn("✖ Сброс", "clrfilt"))
    kb.append(ctl)
    kb.append([btn("➕ Новый клиент", "add"), btn("🔄 Обновить", "clients")])
    kb.append(BACK)
    return "\n".join(lines), kb


def find_client(pub):
    for c in get_clients():
        if c["pub"] == pub:
            return c
    return None


def view_xray_requests(pub, limit=30):
    c = find_client(pub)
    name = c["name"] if c else "?"
    agg = {}   # host -> [count, last_ts]
    try:
        for ts, host in _xray_dns_load().get(xray_email(pub), []):
            a = agg.setdefault(host, [0, 0])
            a[0] += 1
            a[1] = max(a[1], ts)
    except Exception:
        log("xray_dns read:", traceback.format_exc())
    lines = ["<b>🔍 Домены XRay</b> — %s" % e(name), "Куда ходил клиент (лог XRay, копится ботом):", ""]
    if agg:
        for host, (cnt, ts) in sorted(agg.items(), key=lambda kv: kv[1][1], reverse=True)[:limit]:
            lines.append("• <code>%s</code> × %d · %s" % (e(host), cnt, ago(ts)))
    else:
        try:   # лог ещё не накопился — показать «живьём» из docker logs
            live = xray_requests(pub)
            for host, cnt in live:
                lines.append("• <code>%s</code> × %d" % (e(host), cnt))
            if not live:
                lines.append("Пока пусто — клиент ещё не ходил через XRay.")
        except Exception:
            lines.append("Лог XRay недоступен.")
    lines.append("\n⚠️ Это домены назначения (по логам XRay), не DNS-запросы. "
                 "Per-client DNS через AdGuard для XRay невозможен (общий IP).")
    return "\n".join(lines), [[btn("🔄 Обновить", "cxq:" + pub)], [btn("👤 Клиент", "c:" + pub)]]


def view_client(pub):
    c = find_client(pub)
    if not c:
        return "Клиент не найден (возможно, уже удалён).", [[btn("⬅️ К списку", "clients")]]
    ep = c["endpoint"]
    blocked = is_blocked(pub)
    cd = cdata(pub)
    off = cd.get("auto_off")
    status = {"expired": "  ⛔ <b>СРОК ИСТЁК</b>", "limit": "  ⛔ <b>ЛИМИТ ИСЧЕРПАН</b>"}.get(
        off, "  ⛔ <b>ОТКЛЮЧЁН</b>" if blocked else "")
    used = used_bytes(pub)
    lim = cd.get("limit_gb")
    if lim:
        left = max(0, lim * GB - used)
        traf = "Трафик за месяц: %s из %d ГБ (осталось %s)" % (hb(used), lim, hb(left))
    else:
        traf = "Трафик за месяц: %s (лимит не задан)" % hb(used)
    exp = cd.get("expires")
    srok = ("Срок действия: до %s%s" % (exp, " ⚠️" if is_expired(cd) else "")) if exp else "Срок действия: бессрочно"
    proto = c.get("proto") or "awg"
    lines = ["<b>👤 %s</b>%s" % (e(c["name"]), status)]
    xr_last_src, xr_ips = "", set()
    if proto == "xray":
        lines.append("Тип: <b>🧅 XRay (VLESS Reality / Happ)</b>")
    else:
        lines.append("Тип: <b>📡 AmneziaWG</b>")
        lines.append("IP в VPN: <code>%s</code>" % c["ip"])
    lines.append("Создан: %s" % e(c["created"] or "—"))
    lines.append("Последнее подключение: %s" % ago(c["hs"]))
    if proto == "awg":
        lines.append("Откуда: <code>%s</code>" % e(ep.rsplit(":", 1)[0]) if ep and ep != "(none)" else "Откуда: —")
    elif cd.get("xray_uuid"):
        try:
            xr_last_src, xr_ips = xray_src_ips(pub)
        except Exception:
            pass
        lines.append("Откуда: <code>%s</code>" % e(xr_last_src) if xr_last_src else "Откуда: —")
        if len(xr_ips) > 1:
            lines.append("📱 Разных IP за последнее: <b>%d</b> — возможно, несколько устройств" % len(xr_ips))
    lines += [traf, srok, "Ключ: <code>%s</code>" % e(c["pub"])]
    seen = cd.get("sub_seen")
    if seen:
        lines.append("🔗 Подписка: загружена %s, %s" % (e(seen.get("app", "?")), ago(seen.get("ts"))))
    if cd.get("xray_uuid") and xray_installed():
        try:
            st = xray_stats().get(xray_email(pub))
            if st and (st["up"] or st["down"]):
                lines.append("🧅 XRay трафик: ↓ %s ↑ %s" % (hb(st["down"]), hb(st["up"])))
            xr = _xray_active.get(pub, 0)
            if xr and time.time() - xr < XRAY_ONLINE_SEC:
                lines.append("🟢 XRay: активность %s" % ago(xr))
            elif xr:
                lines.append("🧅 XRay: последняя активность %s" % ago(xr))
        except Exception:
            pass
    kb = []
    if proto == "awg":
        try:
            agc = ag_client_by_ip(c["ip"])
            q7 = dict(ag_top_clients()).get(c["ip"], 0)
            lines += ["", "<b>🛡 AdGuard</b>: режим — %s" % ag_mode(agc),
                      "DNS-запросов за 7 дней: %d" % q7]
            kids = ag_is_kids(agc)
            kb.append([btn("🔍 Запросы", "cq:" + pub),
                       btn("👶 Выключить детский режим" if kids else "👶 Детский режим", "ckids:" + pub)])
        except Exception as ex:
            lines.append("\n🛡 AdGuard недоступен: %s" % e(str(ex)))
        if not c["has_conf"]:
            lines.append("\n<i>Конфиг этого клиента создан в приложении Amnezia — у бота его нет.</i>")
        if c["has_conf"]:
            kb.append([btn("📄 Конфиг + QR", "cconf:" + pub)])
    kb.append([btn("⏳ Срок", "cexp:" + pub), btn("📊 Лимит", "clim:" + pub)])
    if off == "expired":
        kb.append([btn("➕ Продлить 30 дней", "cext:" + pub)])
    if off == "limit":
        kb.append([btn("♻️ Сбросить лимит", "clrst:" + pub)])
    if proto == "xray":
        kb.append([btn("🧅 XRay-ссылка + QR", "cxray:" + pub)])
        if sub_enabled():
            kb.append([btn("🔗 Подписка (Happ)", "csub:" + pub)])
    else:
        if xray_installed():
            if cd.get("xray_uuid"):
                kb.append([btn("🧅 XRay-ссылка", "cxray:" + pub), btn("🧅 Убрать XRay", "cxroff:" + pub)])
            else:
                kb.append([btn("🧅 Дать XRay (запасной вход)", "cxray:" + pub)])
        if sub_enabled() and cd.get("xray_uuid"):
            kb.append([btn("🔗 Подписка (Happ)", "csub:" + pub)])
    if cd.get("xray_uuid"):   # история назначений XRay — у любого клиента с XRay (в т.ч. гибрида)
        kb.append([btn("🔍 Запросы XRay", "cxq:" + pub)])
    toggle = btn("✅ Включить" if blocked else "⛔ Отключить", ("cunb:" if blocked else "cblk:") + pub)
    kb.append([btn("🔑 Новый ключ", "crk:" + pub), toggle] if proto == "awg"
              else [btn("🔑 Новый ключ XRay", "crkx:" + pub), toggle])
    kb.append([btn("🗑 Удалить", "cdel:" + pub)])
    kb.append([btn("⬅️ К списку", "clients"), btn("🔄", "c:" + pub)])
    return "\n".join(lines), kb


def view_adguard():
    _, pw = ag_creds()
    lines = ["<b>🛡 AdGuard Home</b>"]
    kb = []
    try:
        st = ag("GET", "/control/status")
        s = ag("GET", "/control/stats")
        q, bl = s.get("num_dns_queries", 0), s.get("num_blocked_filtering", 0)
        prot = st.get("protection_enabled")
        lines += ["%s Защита: %s · версия %s" % (ok_icon(prot), "включена" if prot else "ВЫКЛЮЧЕНА",
                                                   e(st.get("version", "?"))),
                  "Запросов за 7 дней: %d" % q,
                  "Заблокировано: %d (%.1f%%)" % (bl, 100.0 * bl / q if q else 0),
                  "Среднее время ответа: %.0f мс" % (1000 * (s.get("avg_processing_time") or 0))]
        top = s.get("top_blocked_domains") or []
        if top:
            lines.append("\nЧаще всего блокируется:")
            for d in top[:5]:
                for dom, cnt in d.items():
                    lines.append("  • %s — %d" % (e(dom), cnt))
        tc = [(k, v) for d in (s.get("top_clients") or []) for k, v in d.items()]
        if tc:
            names = {c["ip"]: c["name"] for c in get_clients()}
            lines.append("\nАктивнее всего (DNS-запросы):")
            for ip, cnt in tc[:5]:
                lines.append("  • %s — %d" % (e(names.get(ip, ip)), cnt))
        kb.append([btn("⏸ Выключить защиту" if prot else "▶️ Включить защиту",
                       "agoff" if prot else "agon")])
    except Exception as ex:
        lines.append("🔴 AdGuard недоступен: %s" % e(str(ex)))
    lines += ["", "Веб-панель (открывается только при включённом VPN):",
              "http://%s" % ADGUARD_IP, "Логин: <code>admin</code>",
              "Пароль: <tg-spoiler><code>%s</code></tg-spoiler>" % e(pw)]
    kb.append([btn("🔄 Перезапустить AdGuard", "ask:rag"), btn("🔄", "adguard")])
    kb.append(BACK)
    return "\n".join(lines), kb


def view_ru():
    n = ru_ipset_count()
    rej = ru_rejected()
    _, en, _ = run(["systemctl", "is-enabled", "block-ru.timer"])
    ip_on = n is not None
    dns_on = ru_dns_enabled()
    upd = "—"
    if os.path.exists(RU_CACHE):
        upd = time.strftime("%d.%m.%Y %H:%M", time.localtime(os.path.getmtime(RU_CACHE)))
    lines = ["<b>🇷🇺 Блокировка российских ресурсов</b>", "",
             "%s По IP-адресам: %s" % (ok_icon(ip_on), ("%d сетей" % n) if ip_on else "выключена"),
             "   Список обновлён: %s (автообновление: %s)" % (upd, "еженедельно" if en.strip() == "enabled" else "выкл"),
             "   Отклонено соединений: %s" % (rej if rej is not None else "—"),
             "%s По доменам .ru / .рф / .su (DNS): %s" % (
                 ok_icon(dns_on), "включена" if dns_on else ("выключена" if dns_on is False else "AdGuard недоступен"))]
    if dns_on:
        lines.append("\n⚠️ Если пользователи включат раздельное туннелирование (российские сайты без VPN), "
                     "блок доменов нужно выключить: DNS идёт через VPN, и домены .ru не будут открываться.")
    lines.append("\nИсключения (не блокируются, даже если IP российский): встроены сети Telegram и "
                 "Meta — чтобы не рвались звонки. Свои сети — кнопкой ниже.")
    kb = [[btn("📲 Файл «российские сайты без VPN»", "rusplit")],
          [btn("🔄 Обновить список IP", "ruupd")],
          [btn("✅ Исключения (звонки)", "ruallow")],
          [btn("Выключить блок по IP" if ip_on else "Включить блок по IP", "ruipoff" if ip_on else "ruipon")],
          [btn("Выключить блок доменов" if dns_on else "Включить блок доменов", "rudnsoff" if dns_on else "rudnson")],
          BACK]
    return "\n".join(lines), kb


def valid_cidr(v):
    """IPv4-адрес или сеть (CIDR): '203.0.113.7' или '203.0.113.0/24'."""
    m = re.fullmatch(r"(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})(?:/(\d{1,2}))?", (v or "").strip())
    if not m or any(int(m.group(i)) > 255 for i in (1, 2, 3, 4)):
        return False
    return not (m.group(5) and int(m.group(5)) > 32)


def ru_allow_entries():
    try:
        with open(RU_ALLOW_FILE, encoding="utf-8") as f:
            return [l.strip() for l in f if l.strip()]
    except FileNotFoundError:
        return []


def view_ru_allow():
    items = ru_allow_entries()
    lines = ["<b>✅ Исключения из блокировки RU</b>",
             "Эти IP/сети не блокируются, даже если попадают в российский список.",
             "Встроены: сети Telegram и Meta (для звонков). Ваши добавления:"]
    lines += ["• <code>%s</code>" % e(x) for x in items] or ["— пока нет —"]
    lines.append("\nДобавьте IP или сеть (CIDR), если какой-то звонок/сервис режется блокировкой RU. "
                 "Найти нужный адрес можно в журнале (при включённом логировании) — спросите меня.")
    kb = [[btn("➕ Добавить исключение", "ruallowadd")]]
    if items:
        kb.append([btn("🗑 Очистить мои исключения", "ruallowclr")])
    kb += [[btn("⬅️ Блокировка RU", "ru")], BACK]
    return "\n".join(lines), kb


REPORT_LABELS = {"daily": "ежедневно", "weekly": "еженедельно (пн)", "off": "выключен"}


# ---------- диагностика «почему не работает приложение» ----------
def _dns_skip_name(data, off):
    while off < len(data):
        l = data[off]
        if l == 0:
            return off + 1
        if (l & 0xC0) == 0xC0:
            return off + 2
        off += l + 1
    return off


def _dns_label(p):
    try:
        b = p.encode("idna")
    except Exception:
        b = p.encode("ascii", "ignore")
    return bytes([len(b)]) + b


def dns_a(domain, server, timeout=3):
    """A-записи домена от конкретного DNS-сервера (UDP, stdlib). -> список IPv4
    ('0.0.0.0'/'127.0.0.1' = ответ-заглушка, т.е. AdGuard домен блокирует)."""
    labels = [p for p in domain.strip().strip(".").split(".") if p]
    if not labels or any(len(p) > 63 for p in labels):
        return []
    qname = b"".join(_dns_label(p) for p in labels) + b"\x00"
    q = struct.pack(">HHHHHH", 0x1234, 0x0100, 1, 0, 0, 0) + qname + struct.pack(">HH", 1, 1)
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.sendto(q, (server, 53))
        data, _ = s.recvfrom(2048)
    except OSError:
        return []
    finally:
        s.close()
    if len(data) < 12:
        return []
    ancount = struct.unpack(">H", data[6:8])[0]
    off = _dns_skip_name(data, 12) + 4   # пропустить вопрос (qname + qtype + qclass)
    ips = []
    for _ in range(ancount):
        off = _dns_skip_name(data, off)
        if off + 10 > len(data):
            break
        rtype, _rclass, _ttl, rdlen = struct.unpack(">HHIH", data[off:off + 10])
        off += 10
        rdata = data[off:off + rdlen]
        off += rdlen
        if rtype == 1 and rdlen == 4:
            ips.append(".".join(str(b) for b in rdata))
    return ips


def ipset_member(setname, ip):
    """Входит ли IP в ipset (ru_v4 / ru_allow). ipset test: rc 0 = да, 1 = нет."""
    rc, _, _ = run(["ipset", "test", setname, ip], timeout=8)
    return rc == 0


def diagnose_domain(domain):
    domain = domain.strip().lower().rstrip(".")
    real = dns_a(domain, "1.1.1.1")
    viaag = dns_a(domain, ADGUARD_IP)
    lines = ["<b>🔎 Диагностика: %s</b>" % e(domain)]
    if not real:
        lines.append("🔴 Домен не разрешается даже через 1.1.1.1 — проверьте написание (это должен быть "
                     "домен, а не ссылка или IP).")
        return "\n".join(lines), [[btn("🔁 Другой домен", "diagask")], [btn("⬅️ Назад", "diag")]]
    lines.append("🌐 Реальные IP: <code>%s</code>" % e(", ".join(real[:4])))
    ag_blocked = (not viaag) or all(x in ("0.0.0.0", "127.0.0.1") for x in viaag)
    if ag_blocked:
        lines.append("⛔️ AdGuard блокирует этот домен — клиентам он не разрешается. Если домен нужен "
                     "приложению, снимите блок в AdGuard (🛡️ AdGuard → веб-интерфейс).")
    else:
        lines.append("🟢 AdGuard домен не блокирует.")
    blocked = [ip for ip in real if ipset_member("ru_v4", ip) and not ipset_member("ru_allow", ip)]
    allowed = [ip for ip in real if ipset_member("ru_allow", ip)]
    kb = []
    if blocked:
        lines.append("🚧 Часть IP в списке блокировки RU и не в исключениях: <code>%s</code> — соединения "
                     "к ним сбрасываются, из-за этого приложение может не работать." % e(", ".join(blocked)))
        kb.append([btn("➕ Добавить эти IP в исключения RU", "diagallow:%s" % ",".join(blocked))])
    elif allowed:
        lines.append("🟢 IP в исключениях RU — блокировка их не трогает.")
    elif ru_ipset_count():
        lines.append("🟢 IP не попадают под блокировку RU.")
    if ipv6_enabled() and not server_ipv6_ok():
        lines.append("🔴 В туннель заворачивается IPv6, но у сервера его нет — IPv6-приложения (Gemini, "
                     "Google) зависают. Выключите IPv6 на экране «Сеть».")
    if not ag_blocked and not blocked:
        lines.append("\n✅ Со стороны сервера домен доступен. Если приложение всё равно не работает — "
                     "причина в самом приложении/устройстве (часто IPv6 или QUIC). Проверьте, что IPv6 "
                     "в туннель не заворачивается («Сеть»), и при проблемах уменьшите MTU.")
    kb.append([btn("🔁 Другой домен", "diagask"), btn("⬅️ Назад", "diag")])
    return "\n".join(lines), kb


DIAG_HINTS = ("Примеры доменов приложений: Gemini — <code>generativelanguage.googleapis.com</code>; "
              "Google — <code>www.google.com</code>; YouTube — <code>youtubei.googleapis.com</code>; "
              "Samsung — <code>samsungapps.com</code>.")


def view_diag():
    eg = server_egress_ok()
    ag = container_state(ADGUARD_CONTAINER)[0]
    lines = ["<b>🔎 Диагностика «почему не работает приложение»</b>",
             "%s Выход сервера в интернет" % ok_icon(eg),
             "%s AdGuard (DNS)" % ok_icon(ag)]
    if ipv6_enabled() and not server_ipv6_ok():
        lines.append("🔴 IPv6 заворачивается в туннель, но у сервера IPv6 нет — приложения, "
                     "предпочитающие IPv6 (Gemini, Google), зависают. Выключите IPv6 на экране «Сеть».")
    else:
        lines.append("🟢 Режим IPv6 без «чёрной дыры»")
    n = ru_ipset_count()
    lines.append("🚧 Блокировка RU: %s" % (("%d сетей" % n) if n else "выключена"))
    lines.append("\nВведите домен приложения — проверю, не блокирует ли его AdGuard и не попадают ли "
                 "его IP под блокировку RU.\n" + DIAG_HINTS)
    return "\n".join(lines), [[btn("🔎 Проверить домен", "diagask")], [btn("⬅️ Сеть", "net")], BACK]


def do_diag_allow(chat, ips):
    cidrs = [ip for ip in ips.split(",") if valid_cidr(ip)]
    if not cidrs:
        send(chat, "Нет корректных IP для добавления.", [[btn("⬅️ Назад", "diag")]])
        return
    existing = set(ru_allow_entries())
    new = [c for c in cidrs if c not in existing]
    if new:
        os.makedirs(os.path.dirname(RU_ALLOW_FILE), exist_ok=True)
        with open(RU_ALLOW_FILE, "a", encoding="utf-8") as f:
            f.write("".join(c + "\n" for c in new))
    send(chat, "⏳ Добавляю в исключения RU (%s) и применяю…" % e(", ".join(cidrs)))
    rc, _, err = run([RU_SCRIPT], timeout=240)
    send(chat, "✅ Готово — эти IP больше не блокируются." if rc == 0
         else "❌ Не удалось применить: %s" % e(err.strip()[:200]), [[btn("⬅️ Назад", "diag")]])


def view_net():
    srv6 = server_ipv6_ok()
    on = ipv6_enabled()
    lines = ["<b>🌐 Сеть и связность</b>",
             "IPv6 у сервера: <b>%s</b>" % ("есть" if srv6 else "нет"),
             "Маршрут IPv6 в туннель (<code>::/0</code>): <b>%s</b>" % ("включён" if on else "выключен")]
    if not on:
        lines.append("\nСейчас в туннель заворачивается только IPv4. Это чинит приложения, которые "
                     "предпочитают IPv6 (Gemini, сервисы Google, Samsung/Galaxy Wearable): без сквозного "
                     "IPv6 маршрут <code>::/0</code> создаёт «чёрную дыру» — такие приложения зависают "
                     "или пишут «нет сети».")
    else:
        lines.append("\n⚠️ IPv6 заворачивается в туннель. Если на сервере нет рабочего IPv6 или клиентам "
                     "не выдаётся IPv6-адрес, часть приложений (Gemini, Google) будет зависать. Включайте "
                     "только при настроенном сквозном IPv6.")
    lines.append("MTU клиентов: <b>%s</b>" % client_mtu())
    lines.append("\n«Перевыпустить» перепишет сохранённые конфиги под текущий режим и разошлёт их "
                 "клиентам с кабинетом; остальных раздайте вручную. Новые конфиги и так выдаются в этом режиме.")
    kb = [[btn("🔎 Почему не работает приложение", "diag")],
          [btn("📏 Подобрать MTU", "mtuprobe")],
          [btn("📤 Перевыпустить конфиги клиентам", "netreiss")],
          [btn("🔸 Выключить IPv6 в туннеле" if on else "🔹 Включить IPv6 в туннеле", "net6tgl")],
          [btn("⬅️ Сервис", "service")]]
    return "\n".join(lines), kb


def _reissue_report(chat, reissued, unowned, appmade):
    if not reissued and not unowned:
        send(chat, "✅ Все конфиги с кабинетом уже в нужном виде — менять нечего." + (
            "\nСозданных в приложении Amnezia: %d — их переимпортируйте вручную." % appmade if appmade else ""),
             [[btn("⬅️ Сеть", "net")]])
        return
    txt = ["✅ Готово.", "Перевыпущено и отправлено клиентам с кабинетом: %d" % len(reissued)]
    if unowned:
        txt.append("Без кабинета — раздайте вручную (карточка клиента → «Конфиг + QR»): %d" % len(unowned))
    if appmade:
        txt.append("Созданы в приложении Amnezia — переимпортируйте: %d" % appmade)
    send(chat, "\n".join(txt), [[btn("⬅️ Сеть", "net")]])


def do_reissue_net(chat):
    send(chat, "⏳ Перевыпускаю конфиги под текущий режим сети…")
    _reissue_report(chat, *reissue_allowed_ips())


# ---------- автоподбор MTU (DF-пинг сервер→интернет) ----------
WG_OVERHEAD = 80          # запас под инкапсуляцию AmneziaWG/WireGuard (IPv4 UDP ~60 + запас)
MTU_MIN, MTU_MAX = 1280, 1420


def _ping_df(target, payload):
    """Пройдёт ли пакет payload байт до target без фрагментации (бит DF). rc 0 = да."""
    rc, _, _ = run(["ping", "-4", "-n", "-c", "1", "-W", "1", "-M", "do", "-s", str(payload), target],
                   timeout=6)
    return rc == 0


def measure_path_mtu(target):
    """Максимальный MTU пути до target бинпоиском по размеру DF-пакета. -> байты или 0 (недоступно)."""
    if not _ping_df(target, MTU_MIN - 28):        # базовая проверка связи и прохождения ICMP
        return 0
    if _ping_df(target, 1500 - 28):
        return 1500
    lo, hi = MTU_MIN - 28, 1500 - 28              # payload = MTU - 28 (IP 20 + ICMP 8)
    while lo + 1 < hi:
        mid = (lo + hi) // 2
        if _ping_df(target, mid):
            lo = mid
        else:
            hi = mid
    return lo + 28


def recommend_mtu():
    """-> (путь, рекомендуемый MTU туннеля). (0, 0), если измерить не удалось."""
    paths = [m for m in (measure_path_mtu("1.1.1.1"), measure_path_mtu("8.8.8.8")) if m]
    if not paths:
        return 0, 0
    path = min(paths)
    return path, max(MTU_MIN, min(MTU_MAX, path - WG_OVERHEAD))


def do_mtu_probe(chat):
    send(chat, "⏳ Измеряю путь сервер→интернет (DF-пинг, несколько секунд)…")
    path, mtu = recommend_mtu()
    manual = [[btn("1280", "mtuset:1280"), btn("1376", "mtuset:1376"), btn("1420", "mtuset:1420")],
              [btn("⬅️ Сеть", "net")]]
    if not path:
        send(chat, "❌ Не удалось измерить (у хостера может быть закрыт ICMP). Задайте MTU вручную:", manual)
        return
    txt = ("📏 Путь сервер→интернет: <b>%d</b>\nРекомендуемый MTU туннеля: <b>%d</b>\nСейчас: <b>%s</b>\n\n"
           "Меньший MTU надёжнее, но чуть медленнее. Если у кого-то рвётся на мобильной сети — 1280."
           % (path, mtu, client_mtu()))
    kb = [[btn("✅ Применить %d" % mtu, "mtuset:%d" % mtu)],
          [btn("1280", "mtuset:1280"), btn("1420", "mtuset:1420")],
          [btn("⬅️ Сеть", "net")]]
    send(chat, txt, kb)


def do_mtu_set(chat, val):
    try:
        v = str(max(MTU_MIN, min(1500, int(val))))
    except ValueError:
        return
    CFG["client_mtu"] = v
    save_cfg()
    send(chat, "⏳ Ставлю MTU=%s и перевыпускаю конфиги…" % v)
    _reissue_report(chat, *reissue_mtu())


AB_LABELS = {"off": "выключен", "daily": "ежедневно", "weekly": "еженедельно (пн)"}


def view_service():
    mode = CFG.get("report", "daily")
    ab = CFG.get("autobackup", "off")
    ver = kit_option("KIT_VERSION", "?")
    nv = CFG.get("update_available")
    text = ("<b>⚙️ Сервис</b>\n\n"
            "Версия набора: <b>%s</b>%s\n"
            "Имя сервера (для AmneziaVPN): <b>%s</b>\n"
            "Ежедневный отчёт: <b>%s</b>\n"
            "Автобэкап: <b>%s</b>\n\n"
            "• Перезапуск VPN — клиенты переподключатся автоматически (~10 сек).\n"
            "• Перезагрузка сервера — VPN недоступен ~1 мин." % (
                e(str(ver)), ("\n⬆️ Доступна версия <b>%s</b>" % e(str(nv)) if nv else ""),
                e(srv_name()), REPORT_LABELS[mode], AB_LABELS[ab]))
    kb = [[btn("✏️ Имя сервера", "srvname")],
          [btn("💾 Бэкап в Telegram", "backup"), btn("🔑 Пароль бэкапа", "bpass")],
          [btn("🗓 Автобэкап: %s" % AB_LABELS[ab], "abtgl")],
          [btn("🩺 Канарейка", "canary"), btn("🕵️ Маскировка", "obfs")],
          [btn("🧅 XRay (запасной протокол)", "xray"), btn("🔗 Подписки (Happ)", "sub")],
          [btn("🌐 Сеть (связность, IPv6)", "net"), btn("🖥 Серверы", "servers")],
          [btn("🧩 Интерфейсы и адреса", "ifaces")],
          [btn("⬆️ Обновить набор" if nv else "⬆️ Проверить обновления", "update")],
          [btn("↩️ Откатить набор (до %s)" % rollback_target(), "rollback")],
          [btn("📈 Отчёт: %s" % REPORT_LABELS[mode], "reptgl")],
          [btn("🔄 Перезапустить VPN", "ask:rvpn")],
          [btn("🔄 Перезапустить AdGuard", "ask:rag")],
          [btn("♻️ Перезагрузить сервер", "ask:reboot")],
          BACK]
    return text, kb


CONFIRM = {"rvpn": "Перезапустить контейнер VPN?",
           "rag": "Перезапустить AdGuard Home?",
           "reboot": "Перезагрузить сервер? VPN будет недоступен около минуты."}


# ====================== заявки на доступ и кабинет пользователя ======================
REQ_REALERT = 3600   # не чаще раза в час напоминать админам об одной и той же заявке


def client_owned_by(uid):
    for c in get_clients():
        if cdata(c["pub"]).get("owner") == uid:
            return c
    return None


def add_request(uid, name, username, proto="awg"):
    reqs = CFG.setdefault("requests", {})
    r = reqs.get(str(uid))
    now = int(time.time())
    if r and now - r.get("ts", 0) < REQ_REALERT:
        return False   # уже есть свежая заявка — не спамим админов
    reqs[str(uid)] = {"name": name, "username": username, "ts": now, "proto": proto}
    save_cfg()
    return True


def notify_request(uid):
    r = CFG.get("requests", {}).get(str(uid), {})
    who = e(r.get("name") or "без имени")
    un = (" (@%s)" % e(r["username"])) if r.get("username") else ""
    txt = "📨 <b>Заявка на доступ к VPN</b>\nОт: %s%s\nID: <code>%s</code>" % (who, un, uid)
    kb = [[btn("✅ Одобрить", "ap:%s" % uid), btn("🚫 Отклонить", "rej:%s" % uid)]]
    for a in ADMINS:
        send(a, txt, kb)


def view_reqs():
    reqs = CFG.get("requests", {})
    if not reqs:
        return "📨 <b>Заявки на доступ</b>\n\nНовых заявок нет.", [BACK]
    lines = ["📨 <b>Заявки на доступ (%d)</b>" % len(reqs), ""]
    kb = []
    for uid, r in sorted(reqs.items(), key=lambda kv: kv[1].get("ts", 0)):
        un = (" @%s" % r["username"]) if r.get("username") else ""
        lines.append("• %s%s — <code>%s</code>" % (e(r.get("name") or "без имени"), e(un), uid))
        kb.append([btn("✅ %s" % (r.get("name") or uid)[:30], "ap:%s" % uid),
                   btn("🚫", "rej:%s" % uid)])
    kb.append(BACK)
    return "\n".join(lines), kb


APPROVE_TERMS = [("♾ Бессрочно", 0), ("30 дней", 30), ("90 дней", 90)]
APPROVE_LIMITS = [("∞ Без лимита", 0), ("50 ГБ", 50), ("100 ГБ", 100)]


def do_approve(uid, days, gb):
    """Создать клиента по заявке (тип — как выбрал пользователь), привязать к нему, выдать доступ в личку."""
    r = CFG.get("requests", {}).get(str(uid), {})
    name = (r.get("name") or ("user%s" % uid)).strip()[:40]
    proto = r.get("proto", "awg")
    xray_new = proto == "xray" and xray_installed()
    if xray_new:
        pub = create_xray_client(name)
        ip = "—"
    else:
        res = create_client(name)
        pub, ip = res["pub"], res["ip"]
    kw = {"owner": uid}
    if days:
        kw["expires"] = time.strftime("%Y-%m-%d", time.localtime(time.time() + days * 86400))
    if gb:
        kw["limit_gb"] = gb
    set_cdata(pub, **kw)
    CFG.get("requests", {}).pop(str(uid), None)
    save_cfg()
    if xray_new:
        send(uid, "✅ Вам одобрен доступ к VPN (XRay). Ниже — ссылка для подключения.")
        give_xray(uid, pub)
        if sub_enabled():
            give_sub(uid, pub)
    else:
        ag_sync()
        send(uid, "✅ Вам одобрен доступ к VPN. Ниже — конфигурация для подключения.")
        send_client_conf(uid, name, ip, res["conf"], created=False)
    send(uid, *view_cabinet(uid))
    return name, ip


# ---------- онбординг пользователя «как подключить» ----------
AMNEZIA_DL = ("• Все платформы (официально): https://amnezia.org/downloads\n"
              "• Зеркало, если сайт недоступен: https://storage.googleapis.com/amnezia/amnezia.org\n"
              "• GitHub (apk/exe/dmg): https://github.com/amnezia-vpn/amnezia-client/releases/latest")


def onboarding_text():
    return ("<b>❓ Как подключить VPN</b>\n\n"
            "1. Установите приложение <b>AmneziaVPN</b> (Android 9+, iOS 16+, Windows 10/11, macOS, Linux):\n"
            + AMNEZIA_DL + "\n\n"
            "2. Откройте приложение и нажмите <b>«+»</b> (добавить конфигурацию).\n"
            "3. Импортируйте полученные от бота данные любым способом:\n"
            "   — <b>«Файл с настройками»</b> → выберите файл <code>.conf</code>;\n"
            "   — или <b>QR-код</b> → отсканируйте присланный QR;\n"
            "   — или <b>«Ввести вручную»/«Вставить»</b> → вставьте ссылку <code>vpn://…</code>.\n"
            "4. Дождитесь импорта и нажмите кнопку подключения.\n\n"
            "Если какое-то приложение не работает под VPN — напишите администратору.")


def view_howto(is_user):
    return onboarding_text(), [[btn("⬅️ Назад", "my" if is_user else "menu")]]


def view_cabinet(uid):
    c = client_owned_by(uid)
    if not c:
        kb = []
        if tariffs_enabled():
            kb.append([btn("💳 Купить доступ", "buy")])
        pending_req = str(uid) in CFG.get("requests", {})
        if pending_req:
            kb.append([btn("🔄 Обновить", "my")])
            return ("⏳ Ваша заявка на доступ к VPN отправлена администратору. "
                    "Как только её одобрят, я пришлю конфигурацию сюда." +
                    ("\n\nИли оформите доступ сразу — кнопкой ниже." if tariffs_enabled() else ""),
                    kb or None)
        kb.append([btn("📨 Запросить доступ (бесплатно)", "req")])
        return ("👋 Здравствуйте! Этот бот выдаёт доступ к VPN. Выберите вариант ниже.", kb)
    pub = c["pub"]
    cd = cdata(pub)
    blocked = is_blocked(pub)
    off = cd.get("auto_off")
    used = used_bytes(pub)
    lim = cd.get("limit_gb")
    lines = ["<b>👤 Ваш VPN</b>"]
    if off == "expired" or (not blocked and cd.get("expires") and is_expired(cd)):
        lines.append("⛔ Срок действия истёк. Обратитесь к администратору.")
    elif off == "limit":
        lines.append("⛔ Исчерпан месячный лимит трафика. Возобновится в начале месяца.")
    elif blocked:
        lines.append("⛔ Доступ временно отключён администратором.")
    else:
        lines.append("🟢 Активен.")
    if cd.get("expires"):
        lines.append("Действует до: <b>%s</b>" % cd["expires"])
    else:
        lines.append("Срок: бессрочно")
    if lim:
        lines.append("Трафик за месяц: %s из %d ГБ (осталось %s)" % (hb(used), lim, hb(max(0, lim * GB - used))))
    else:
        lines.append("Трафик за месяц: %s" % hb(used))
    sub = cd.get("sub")
    if sub and not sub.get("canceled"):
        until = time.strftime("%Y-%m-%d", time.localtime(sub["until"])) if sub.get("until") else "?"
        lines.append("🔁 Подписка активна, следующее списание ~%s" % until)
    elif sub and sub.get("canceled"):
        lines.append("🔁 Подписка отменена — автосписаний больше не будет.")
    seen = cd.get("sub_seen")
    if seen:
        lines.append("🔗 Подписка загружена (%s), %s" % (e(seen.get("app", "?")), ago(seen.get("ts"))))
    kb = [[btn("🔌 Способ подключения", "connect")]]
    if tariffs_enabled():
        kb.append([btn("💳 Купить / продлить", "buy")])
    if sub and not sub.get("canceled"):
        kb.append([btn("✖️ Отменить подписку", "subask")])
    kb.append([btn("❓ Как подключить", "howto"), btn("🔄 Обновить", "my")])
    return "\n".join(lines), kb


def view_connect(uid):
    c = client_owned_by(uid)
    if not c:
        return view_cabinet(uid)
    lines = ["<b>🔌 Способ подключения</b>",
             "Выберите протокол. Можно пользоваться несколькими одновременно — если один заблокируют, "
             "переключитесь на другой."]
    kb = []
    if c["has_conf"]:
        lines.append("\n• <b>AmneziaWG</b> — основной протокол (приложение AmneziaVPN).")
        kb.append([btn("📄 AmneziaWG: конфиг + QR", "myconf")])
    if xray_installed():
        lines.append("• <b>XRay (VLESS Reality)</b> — запасной вход, стойкий к DPI "
                     "(v2rayNG / NekoBox / Hiddify / Happ).")
        kb.append([btn("🧅 XRay (VLESS): ссылка + QR", "myxray")])
    if sub_enabled() and xray_installed():
        lines.append("• <b>Happ-подписка</b> — авто-обновляемая ссылка для приложения Happ "
                     "(показывает срок и остаток трафика).")
        kb.append([btn("🔗 Happ-подписка", "mysub")])
    if len(kb) == 0:
        lines.append("\nПока доступен только базовый конфиг — обратитесь к администратору.")
    kb.append([btn("❓ Как подключить", "howto"), btn("⬅️ Назад", "my")])
    return "\n".join(lines), kb


def cancel_subscription(uid):
    """Отменить Stars-подписку пользователя. Доступ сохраняется до конца оплаченного периода."""
    c = client_owned_by(uid)
    sub = cdata(c["pub"]).get("sub") if c else None
    if not sub or sub.get("canceled"):
        return "Активной подписки нет."
    r = tg("editUserStarSubscription", {"user_id": uid,
            "telegram_payment_charge_id": sub.get("charge_id"), "is_canceled": True})
    if r.get("ok"):
        sub["canceled"] = True
        set_cdata(c["pub"], sub=sub)
        until = time.strftime("%Y-%m-%d", time.localtime(sub["until"])) if sub.get("until") else "конца периода"
        notify_admins("🔁 Пользователь ID %s отменил подписку. Доступ сохранится до %s." % (uid, until))
        return "Подписка отменена. Автосписаний больше не будет; доступ сохранится до %s." % until
    return "Не удалось отменить подписку: %s" % (r.get("description") or "ошибка")


# ====================== оплата Telegram Stars ======================
# Тариф: {"id","label","stars","days","gb"} — даёт days суток доступа и месячный лимит gb ГБ (0 = безлимит).
DEFAULT_TARIFFS = [
    {"id": "m1", "label": "30 дней · безлимит", "stars": 100, "days": 30, "gb": 0, "on": True},
    {"id": "m3", "label": "90 дней · безлимит", "stars": 250, "days": 90, "gb": 0, "on": True},
    {"id": "m1g", "label": "30 дней · 100 ГБ/мес", "stars": 60, "days": 30, "gb": 100, "on": True},
]
MAX_PAYMENTS_LOG = 200


def tariffs():
    if "tariffs" not in CFG:
        CFG["tariffs"] = [dict(t) for t in DEFAULT_TARIFFS]
        save_cfg()
    return CFG["tariffs"]


def tariff_by_id(tid):
    return next((t for t in tariffs() if t.get("id") == tid), None)


def tariffs_enabled():
    return any(t.get("on", True) for t in tariffs())


SUB_PERIOD = 2592000   # Telegram Stars: период подписки может быть только 30 дней (сек)


def send_invoice(chat, t, proto=""):
    """Выставить счёт в Telegram Stars (XTR). provider_token для звёзд не нужен.
    proto — тип подключения для нового клиента (кладётся в payload: buy:<id>:<proto>).
    Для тарифа-подписки (t['sub']) добавляем subscription_period — Telegram будет
    списывать звёзды автоматически раз в 30 дней."""
    if t.get("sub"):
        desc = "Подписка на VPN: автосписание раз в 30 дней" + ((", до %d ГБ/мес" % t["gb"]) if t["gb"] else ", без лимита")
    else:
        desc = "Доступ к VPN: %d дн." % t["days"] + ((", до %d ГБ/мес" % t["gb"]) if t["gb"] else ", без лимита")
    params = {
        "chat_id": chat, "title": t["label"], "description": desc,
        "payload": "buy:%s%s" % (t["id"], (":" + proto) if proto else ""), "currency": "XTR",
        "prices": [{"label": t["label"], "amount": int(t["stars"])}]}
    if t.get("sub"):
        params["subscription_period"] = SUB_PERIOD
    r = tg("sendInvoice", params)
    if not r.get("ok"):
        log("sendInvoice failed:", r.get("description"))
        send(chat, "❌ Не удалось выставить счёт: %s" % e(r.get("description", "ошибка")))
    return r


def apply_purchase(uid, t, charge_id=None, stars=None, sub_until=None, renewal=False, proto="awg"):
    """Выдать/продлить доступ после успешной оплаты (самообслуживание, без одобрения).
    sub_until — unix-срок подписки (если платёж подписочный); renewal — автосписание (не первое);
    proto — тип для НОВОГО клиента (awg/xray), если у пользователя ещё нет доступа."""
    c = client_owned_by(uid)
    created = False
    conf = None
    xray_new = False
    if not c:
        name = (CFG.get("requests", {}).get(str(uid), {}).get("name") or ("user%s" % uid)).strip()[:40]
        if proto == "xray" and xray_installed():
            pubnew = create_xray_client(name)
            set_cdata(pubnew, owner=uid)
            xray_new = True
        else:
            res = create_client(name)
            set_cdata(res["pub"], owner=uid)
            conf = res["conf"]
            pubnew = res["pub"]
            ag_sync()
        CFG.get("requests", {}).pop(str(uid), None)
        save_cfg()
        c = find_client(pubnew)
        created = True
    pub = c["pub"]
    cd = cdata(pub)
    kw = {}
    if t["days"]:
        base = max(today_str(), cd.get("expires") or today_str())
        bt = time.mktime(time.strptime(base, "%Y-%m-%d"))
        kw["expires"] = time.strftime("%Y-%m-%d", time.localtime(bt + t["days"] * 86400))
    kw["limit_gb"] = t["gb"] or None
    kw["auto_off"] = None
    kw["warned"] = None
    if sub_until:
        kw["sub"] = {"charge_id": charge_id, "until": sub_until, "tariff": t["id"],
                     "stars": stars or t["stars"]}
    set_cdata(pub, **kw)
    tr = load_traffic()                       # оплаченный план — чистый счётчик трафика
    if tr.pop(pub, None) is not None:
        save_traffic(tr)
    if is_blocked(pub):
        set_blocked(pub, False)
    # лог платежа
    pay = CFG.setdefault("payments", [])
    pay.append({"uid": uid, "tariff": t["id"], "stars": stars or t["stars"],
                "charge_id": charge_id, "ts": int(time.time()), "sub": bool(sub_until)})
    del pay[:-MAX_PAYMENTS_LOG]
    save_cfg()
    # уведомления
    exp = cdata(pub).get("expires")
    tail = (" до %s" % exp) if exp else ""
    if renewal:                               # автосписание по подписке — коротко
        send(uid, "🔁 Подписка продлена автоматически. Доступ активен%s." % tail)
        notify_admins("🔁 Автопродление подписки %s⭐ от <b>%s</b> (ID %s): «%s»%s." % (
            stars or t["stars"], e(c["name"]), uid, e(t["label"]), tail))
        return
    msg = "✅ Оплата получена. Доступ активен%s." % tail
    if sub_until:
        msg += "\n🔁 Это подписка — Telegram будет продлевать её раз в 30 дней. Отменить можно в кабинете."
    if created and xray_new:
        send(uid, msg + "\nНиже — ваша ссылка для подключения.")
        give_xray(uid, pub)
        if sub_enabled():
            give_sub(uid, pub)
    elif created:
        send(uid, msg + "\nНиже — ваша конфигурация.")
        send_client_conf(uid, c["name"], c["ip"], conf, created=False)
    else:
        send(uid, msg)
    send(uid, *view_cabinet(uid))
    notify_admins("💳 Оплата %s⭐ от <b>%s</b> (ID %s): тариф «%s»%s. Доступ выдан%s." % (
        stars or t["stars"], e(c["name"]), uid, e(t["label"]), " (подписка)" if sub_until else "", tail))


def view_buy(uid):
    ts = [t for t in tariffs() if t.get("on", True)]
    if not ts:
        return "💳 Оплата временно недоступна.", [[btn("⬅️ Назад", "my")]]
    lines = ["💳 <b>Купить доступ к VPN</b>", "Оплата звёздами Telegram. Выберите тариф:"]
    kb = [[btn("%s — %d%s" % (t["label"], t["stars"], "⭐/мес 🔁" if t.get("sub") else "⭐"),
               "buytar:%s" % t["id"])] for t in ts]
    c = client_owned_by(uid)
    kb.append([btn("⬅️ Назад", "my" if c else "umenu")])
    return "\n".join(lines), kb


# ---------- админ: тарифы и платежи ----------
def view_pay_admin():
    ts = tariffs()
    pays = CFG.get("payments", [])
    income = sum(p.get("stars", 0) for p in pays if not p.get("refunded"))
    lines = ["💳 <b>Оплата звёздами</b>",
             "Тарифов: %d · платежей: %d · получено: %d⭐" % (len(ts), len(pays), income), ""]
    kb = []
    for t in ts:
        mark = "✅" if t.get("on", True) else "🚫"
        kb.append([btn("%s %s — %d⭐" % (mark, t["label"], t["stars"]), "tedit:%s" % t["id"])])
    kb.append([btn("➕ Добавить тариф", "tadd"), btn("🧾 Платежи", "pays")])
    kb.append(BACK)
    return "\n".join(lines), kb


def view_tariff(tid):
    t = tariff_by_id(tid)
    if not t:
        return "Тариф не найден.", [[btn("⬅️ Оплата", "pay")]]
    lines = ["💳 <b>Тариф</b>", "Название: <b>%s</b>" % e(t["label"]),
             "Цена: <b>%d⭐</b>%s" % (t["stars"], "/мес" if t.get("sub") else ""),
             "Срок: <b>%d дн.</b>" % t["days"],
             "Лимит: <b>%s</b>" % (("%d ГБ/мес" % t["gb"]) if t["gb"] else "без лимита"),
             "Тип: <b>%s</b>" % ("🔁 подписка (автосписание раз в 30 дней)" if t.get("sub") else "разовая оплата"),
             "Показывается пользователям: <b>%s</b>" % ("да" if t.get("on", True) else "нет")]
    kb = [[btn("💲 Цена", "tset:%s:stars" % tid), btn("📅 Срок", "tset:%s:days" % tid)],
          [btn("📊 ГБ/мес", "tset:%s:gb" % tid), btn("✏️ Название", "tset:%s:label" % tid)],
          [btn("🔁 Сделать разовым" if t.get("sub") else "🔁 Сделать подпиской", "tsub:%s" % tid)],
          [btn("🚫 Скрыть" if t.get("on", True) else "✅ Показать", "ttog:%s" % tid),
           btn("🗑 Удалить", "tdel:%s" % tid)],
          [btn("⬅️ Оплата", "pay")]]
    return "\n".join(lines), kb


def do_tariff_set(chat, tid, field, text):
    t = tariff_by_id(tid)
    if not t:
        send(chat, "Тариф не найден."); return
    text = text.strip()
    if field == "label":
        t["label"] = re.sub(r"\s+", " ", text)[:40]
    else:
        if not re.fullmatch(r"\d{1,6}", text):
            send(chat, "Нужно целое число. Попробуйте ещё раз или /cancel."); return
        v = int(text)
        if field == "stars" and not (1 <= v <= 10000):
            send(chat, "Цена в звёздах — от 1 до 10000."); return
        t[field] = v
    save_cfg()
    send(chat, "✅ Сохранено.")
    send(chat, *view_tariff(tid))


def view_payments():
    pays = CFG.get("payments", [])
    if not pays:
        return "🧾 Платежей пока нет.", [[btn("⬅️ Оплата", "pay")]]
    lines = ["🧾 <b>Последние платежи</b>", ""]
    kb = []
    for i in range(len(pays) - 1, max(-1, len(pays) - 11), -1):
        p = pays[i]
        when = time.strftime("%d.%m %H:%M", time.localtime(p.get("ts", 0)))
        ref = " · возврат" if p.get("refunded") else ""
        lines.append("%s — %d⭐ · ID %s · %s%s" % (when, p.get("stars", 0), p.get("uid"),
                                                   e(p.get("tariff", "")), ref))
        if not p.get("refunded") and p.get("charge_id"):
            kb.append([btn("↩️ Возврат %d⭐ (ID %s)" % (p.get("stars", 0), p.get("uid")), "ref:%d" % i)])
    kb.append([btn("⬅️ Оплата", "pay")])
    return "\n".join(lines), kb


def do_refund(i):
    pays = CFG.get("payments", [])
    if not (0 <= i < len(pays)):
        return "Платёж не найден."
    p = pays[i]
    if p.get("refunded"):
        return "Этот платёж уже возвращён."
    r = tg("refundStarPayment", {"user_id": p["uid"], "telegram_payment_charge_id": p["charge_id"]})
    if r.get("ok"):
        p["refunded"] = True
        save_cfg()
        try:
            send(p["uid"], "↩️ Вам возвращены %d⭐ за VPN. Доступ может быть ограничен администратором." % p.get("stars", 0))
        except Exception:
            pass
        return "✅ Возврат %d⭐ выполнен (ID %s). Доступ не отзывается автоматически — при необходимости отключите клиента вручную." % (p.get("stars", 0), p["uid"])
    return "❌ Возврат не удался: %s" % (r.get("description") or "ошибка")


# ====================== действия ======================
pending = {}   # chat_id -> "add_name"


def do_add(chat, name, proto="awg"):
    name = re.sub(r"\s+", " ", name).strip()[:40]
    if not name:
        send(chat, "Имя не может быть пустым. Попробуйте ещё раз: ➕ Новый клиент")
        return
    send(chat, "⏳ Создаю клиента «%s» (%s)…" % (e(name), "XRay" if proto == "xray" else "AmneziaWG"))
    try:
        if proto == "xray":
            pub = create_xray_client(name)
        else:
            r = create_client(name)
    except Exception as ex:
        log("create_client:", traceback.format_exc())
        send(chat, "❌ Не удалось создать клиента: %s" % e(str(ex)), [BACK])
        return
    if proto == "xray":
        c = find_client(pub)
        send(chat, "✅ XRay-клиент «%s» создан." % e(name))
        give_xray(chat, pub)
        if sub_enabled():
            give_sub(chat, pub)
        send(chat, *view_client(pub))
    else:
        ag_sync()
        send_client_conf(chat, name, r["ip"], r["conf"], created=True)
        send(chat, *view_menu())


def parse_date(s):
    """'ГГГГ-ММ-ДД', 'ДД.ММ.ГГГГ', 'ДД.ММ.ГГ' или '+N' (дней) -> 'ГГГГ-ММ-ДД'. Ошибка -> ValueError."""
    s = s.strip()
    if re.fullmatch(r"\+?\d{1,4}", s) and s.startswith("+"):
        return time.strftime("%Y-%m-%d", time.localtime(time.time() + int(s[1:]) * 86400))
    for fmt in ("%Y-%m-%d", "%d.%m.%Y", "%d.%m.%y"):
        try:
            return time.strftime("%Y-%m-%d", time.strptime(s, fmt))
        except ValueError:
            continue
    raise ValueError("не дата")


def do_set_limit(chat, kind, pub, text):
    c = find_client(pub)
    if not c:
        send(chat, "Клиент не найден (возможно, удалён).", [[btn("⬅️ К списку", "clients")]])
        return
    try:
        if kind == "exp":
            if text.strip() == "0":
                set_cdata(pub, expires=None, warned=None)
                msg = "✅ Срок действия снят — клиент бессрочный."
            else:
                d = parse_date(text)
                if d <= today_str():
                    send(chat, "Дата уже прошла. Отправьте будущую дату или /cancel."); return
                set_cdata(pub, expires=d, warned=None)
                msg = "✅ Срок действия: до <b>%s</b>." % d
        else:
            gb = int(re.sub(r"[^\d]", "", text) or "-1")
            if gb < 0:
                send(chat, "Нужно число гигабайт (например 50) или 0. /cancel — отмена."); return
            set_cdata(pub, limit_gb=gb or None)
            msg = "✅ Лимит снят." if gb == 0 else "✅ Месячный лимит: <b>%d ГБ</b>." % gb
    except ValueError:
        send(chat, "Не понял. Срок: <code>ГГГГ-ММ-ДД</code> или <code>+30</code>. "
                   "Лимит: число ГБ. <code>0</code> — снять. /cancel — отмена."); return
    # если ограничение сняли/ослабили и клиент был отключён автоматически — вернуть доступ
    cd = cdata(pub)
    if cd.get("auto_off") and not is_expired(cd) and not is_over_limit(cd, used_bytes(pub)):
        set_cdata(pub, auto_off=None)
        if is_blocked(pub):
            set_blocked(pub, False)
        msg += " Доступ восстановлен."
    send(chat, msg)
    send(chat, *view_client(pub))


def send_client_conf(chat, name, ip, conf, created=False):
    sn = srv_name()
    cap = ("✅ Клиент <b>%s</b> создан, IP %s\n\n" % (e(name), ip) if created else "📄 <b>%s</b>\n\n" % e(name)) + \
          ("Как подключиться: установите <b>AmneziaVPN</b> (или AmneziaWG) → «+» → "
           "«Файл с настройками» и выберите этот файл, либо отсканируйте QR-код ниже.")
    send_file(chat, conf_filename(name, ip), conf.encode(), cap)
    png = qr_png(conf)
    if png:
        send_photo(chat, png, "QR-код (AmneziaWG / ручной импорт) — «%s»" % e(name))
    # Ссылка/QR для AmneziaVPN: сервер отобразится под именем sn
    try:
        uri = build_vpn_uri(conf, sn)
        png2 = qr_png(uri)
        if png2:
            send_photo(chat, png2, "QR для AmneziaVPN — сервер «%s»" % e(sn))
        send(chat, "Ссылка для <b>AmneziaVPN</b> (сервер «%s») — скопировать и в приложении «+» → "
                   "«Ввести вручную»/«Вставить»:\n<code>%s</code>" % (e(sn), e(uri)),
             [[btn("❓ Как подключить", "howto")]])
    except Exception:
        log("vpn_uri:", traceback.format_exc())


def handle_callback(cq):
    uid = cq["from"]["id"]
    data = cq.get("data", "")
    msg = cq.get("message") or {}
    chat, mid = msg.get("chat", {}).get("id"), msg.get("message_id")
    tg("answerCallbackQuery", {"callback_query_id": cq["id"]})
    if chat is None:
        return

    def show(view):
        edit(chat, mid, *view)

    def wait(text):
        edit(chat, mid, "⏳ " + text)

    if data == "howto":
        show(view_howto(uid not in ADMINS))
        return

    if uid not in ADMINS:
        # кабинет обычного пользователя — только свои кнопки
        try:
            if data == "req":
                if client_owned_by(uid):
                    show(view_cabinet(uid))
                elif xray_installed():
                    show(("Какой протокол вам нужен? (у вас будет один тип подключения)", [
                        [btn("📡 AmneziaWG", "reqp:awg"), btn("🧅 XRay (Happ)", "reqp:xray")],
                        [btn("⬅️ Назад", "my")]]))
                else:
                    name = cq["from"].get("first_name") or cq["from"].get("username") or "без имени"
                    if add_request(uid, name, cq["from"].get("username")):
                        notify_request(uid)
                    show(("✅ Заявка отправлена администратору. Я пришлю конфигурацию, как только её одобрят.", None))
            elif data.startswith("reqp:"):
                if client_owned_by(uid):
                    show(view_cabinet(uid))
                else:
                    proto = "xray" if data.endswith(":xray") else "awg"
                    name = cq["from"].get("first_name") or cq["from"].get("username") or "без имени"
                    if add_request(uid, name, cq["from"].get("username"), proto):
                        notify_request(uid)
                    show(("✅ Заявка отправлена администратору (%s). Пришлю доступ, как только одобрят."
                          % ("XRay" if proto == "xray" else "AmneziaWG"), None))
            elif data == "my":
                show(view_cabinet(uid))
            elif data == "umenu":
                show(view_cabinet(uid))
            elif data == "connect":
                show(view_connect(uid))
            elif data == "myconf":
                c = client_owned_by(uid)
                if c and os.path.exists(conf_path(c["pub"])):
                    with open(conf_path(c["pub"]), encoding="utf-8") as f:
                        send_client_conf(uid, c["name"], c["ip"], f.read())
                else:
                    send(uid, "Конфигурация недоступна, обратитесь к администратору.")
            elif data == "myxray":
                c = client_owned_by(uid)
                if c and xray_installed():
                    give_xray(uid, c["pub"])
                else:
                    send(uid, "XRay сейчас недоступен. Обратитесь к администратору.")
            elif data == "mysub":
                c = client_owned_by(uid)
                if c and sub_enabled() and xray_installed():
                    ensure_xray(c["pub"])   # подписка несёт VLESS — нужен XRay у клиента
                    give_sub(uid, c["pub"])
                else:
                    send(uid, "Подписка сейчас недоступна. Обратитесь к администратору.")
            elif data == "buy":
                show(view_buy(uid))
            elif data == "subask":
                show(("Отменить подписку? Автосписания прекратятся, доступ сохранится до конца "
                      "оплаченного периода.", [[btn("✖️ Да, отменить", "subcancel")], [btn("⬅️ Назад", "my")]]))
            elif data == "subcancel":
                send(uid, cancel_subscription(uid))
                show(view_cabinet(uid))
            elif data.startswith("buytar:"):
                t = tariff_by_id(data[7:])
                if not t or not t.get("on", True):
                    show(("Тариф недоступен.", [[btn("⬅️ Назад", "buy")]]))
                elif client_owned_by(uid) or not xray_installed():
                    send_invoice(chat, t)          # есть доступ (продление) или только AmneziaWG
                else:
                    show(("Протокол для подключения (у вас будет один тип):", [
                        [btn("📡 AmneziaWG", "buyp:%s:awg" % t["id"]),
                         btn("🧅 XRay (Happ)", "buyp:%s:xray" % t["id"])], [btn("⬅️ Назад", "buy")]]))
            elif data.startswith("buyp:"):
                _, tid, proto = data.split(":")
                t = tariff_by_id(tid)
                if not t or not t.get("on", True):
                    show(("Тариф недоступен.", [[btn("⬅️ Назад", "buy")]]))
                else:
                    send_invoice(chat, t, proto)
        except Exception:
            log("user callback %s: %s" % (data, traceback.format_exc()))
        return

    try:
        if data == "menu":
            pending.pop(chat, None)
            show(view_menu())
        elif data == "status":
            show(view_status())
        elif data == "load":
            show(view_load())
        elif data == "vpncheck":
            wait("Проверяю доступность…")
            show(view_vpncheck())
        elif data == "traffic":
            wait("Снимаю трафик ~6 секунд…")
            show(view_traffic())
        elif data == "clients":
            show(view_clients(chat))
        elif data == "csearch":
            pending[chat] = "csearch"
            show(("🔍 Отправьте имя или IP (часть) для поиска клиента. "
                  "Пустое сообщение не сбрасывает — используйте «✖ Сброс». /cancel — отмена",
                  [[btn("⬅️ К списку", "clients")]]))
        elif data == "clmode":
            _, m = get_filter(chat)
            set_filter(chat, mode=CLIENT_MODES[(CLIENT_MODES.index(m) + 1) % len(CLIENT_MODES)])
            show(view_clients(chat))
        elif data == "clrfilt":
            client_filter.pop(chat, None)
            show(view_clients(chat))
        elif data.startswith("c:"):
            show(view_client(data[2:]))
        elif data.startswith("cconf:"):
            pub = data[6:]
            c = find_client(pub)
            if c and os.path.exists(conf_path(pub)):
                with open(conf_path(pub), encoding="utf-8") as f:
                    send_client_conf(chat, c["name"], c["ip"], f.read())
            else:
                send(chat, "Конфиг не найден.")
        elif data.startswith("crk:"):
            pub = data[4:]
            c = find_client(pub)
            if not c:
                show(("Клиент не найден (возможно, ключ уже заменён).", [[btn("⬅️ К списку", "clients")]]))
            else:
                show(("🔑 Выдать клиенту <b>%s</b> новый ключ?\n\nТекущий конфиг перестанет работать на "
                      "<b>всех</b> устройствах, где он установлен. Бот пришлёт новый конфиг — отправьте его "
                      "только настоящему владельцу. Имя, IP и настройки AdGuard сохранятся." % e(c["name"]),
                      [[btn("✅ Да, новый ключ", "crkok:" + pub), btn("❌ Отмена", "c:" + pub)]]))
        elif data.startswith("crkok:"):
            pub = data[6:]
            c = find_client(pub)
            if not c:
                show(("Клиент не найден (возможно, ключ уже заменён).", [[btn("⬅️ К списку", "clients")]]))
            else:
                wait("Выпускаю новый ключ…")
                r = rekey_client(pub)
                send_client_conf(chat, c["name"], r["ip"], r["conf"])
                send(chat, "✅ Ключ клиента <b>%s</b> заменён. Старые копии конфига больше не работают." % e(c["name"]))
                send(chat, *view_client(r["pub"]))
        elif data.startswith("crkx:"):
            pub = data[5:]
            c = find_client(pub)
            if not c:
                show(("Клиент не найден.", [[btn("⬅️ К списку", "clients")]]))
            else:
                show(("🔑 Выдать клиенту <b>%s</b> новый ключ XRay?\n\nСтарая <code>vless://</code>-ссылка и "
                      "Happ-подписка перестанут работать — бот пришлёт новые. Имя, срок, лимит и статистика "
                      "сохранятся." % e(c["name"]),
                      [[btn("✅ Да, новый ключ", "crkxok:" + pub), btn("❌ Отмена", "c:" + pub)]]))
        elif data.startswith("crkxok:"):
            pub = data[6:]
            c = find_client(pub)
            if not c:
                show(("Клиент не найден.", [[btn("⬅️ К списку", "clients")]]))
            else:
                wait("Выпускаю новый ключ XRay…")
                rekey_xray(pub)
                send(chat, "✅ Новый ключ XRay для <b>%s</b>. Старая ссылка/подписка больше не работают." % e(c["name"]))
                give_xray(chat, pub)
                if sub_enabled():
                    give_sub(chat, pub)
                send(chat, *view_client(pub))
        elif data.startswith("cblk:"):
            pub = data[5:]
            c = find_client(pub)
            show(("⛔ Отключить клиента <b>%s</b>?\nVPN перестанет работать на всех его устройствах, "
                  "пока вы не включите его обратно. Конфиг сохранится." % e(c["name"] if c else "?"),
                  [[btn("✅ Да, отключить", "cblkok:" + pub), btn("❌ Отмена", "c:" + pub)]]))
        elif data.startswith("cblkok:"):
            pub = data[7:]
            wait("Отключаю…")
            set_cdata(pub, auto_off=None)       # ручное отключение «берёт верх» над автоматикой
            set_blocked(pub, True)
            show(view_client(pub))
        elif data.startswith("cunb:"):
            pub = data[5:]
            wait("Включаю…")
            set_cdata(pub, auto_off=None, warned=None)
            set_blocked(pub, False)
            show(view_client(pub))
        elif data.startswith("cexp:"):      # задать срок действия (текстом)
            pub = data[5:]
            pending[chat] = "exp:" + pub
            c = find_client(pub)
            cur = cdata(pub).get("expires")
            show(("⏳ Срок действия для <b>%s</b>\n\nОтправьте дату в формате <code>ГГГГ-ММ-ДД</code> "
                  "или число дней (<code>+30</code>). Сейчас: %s\n<code>0</code> — сделать бессрочным. /cancel — отмена"
                  % (e(c["name"] if c else "?"), cur or "бессрочно"), [[btn("⬅️ Отмена", "c:" + pub)]]))
        elif data.startswith("clim:"):      # задать месячный лимит (текстом)
            pub = data[5:]
            pending[chat] = "lim:" + pub
            c = find_client(pub)
            cur = cdata(pub).get("limit_gb")
            show(("📊 Месячный лимит трафика для <b>%s</b>\n\nОтправьте число гигабайт (например <code>50</code>). "
                  "Сейчас: %s\n<code>0</code> — без лимита. /cancel — отмена"
                  % (e(c["name"] if c else "?"), ("%d ГБ" % cur) if cur else "без лимита"),
                  [[btn("⬅️ Отмена", "c:" + pub)]]))
        elif data.startswith("cext:"):      # продлить на 30 дней от сегодня/текущего срока
            pub = data[5:]
            wait("Продлеваю…")
            base = max(today_str(), cdata(pub).get("expires") or today_str())
            bt = time.strptime(base, "%Y-%m-%d")
            new = time.strftime("%Y-%m-%d", time.localtime(time.mktime(bt) + 30 * 86400))
            set_cdata(pub, expires=new, warned=None)
            send(chat, "✅ Срок продлён до <b>%s</b>." % new)
            show(view_client(pub))
        elif data.startswith("clrst:"):     # сбросить месячный лимит
            pub = data[6:]
            wait("Сбрасываю лимит…")
            tr = load_traffic()
            if tr.pop(pub, None) is not None:
                save_traffic(tr)
            set_cdata(pub, auto_off=None)
            if is_blocked(pub):
                set_blocked(pub, False)
            send(chat, "✅ Счётчик трафика за месяц сброшен, доступ восстановлен.")
            show(view_client(pub))
        elif data == "reqs":
            show(view_reqs())
        elif data.startswith("ap:"):        # одобрение заявки: шаг 1 — срок
            u = data[3:]
            if str(u) not in CFG.get("requests", {}):
                show(("Заявка уже обработана или отозвана.", [[btn("📨 Заявки", "reqs")], BACK]))
            else:
                r = CFG["requests"][str(u)]
                show(("✅ Одобрить <b>%s</b> (ID <code>%s</code>)\n\nШаг 1 — срок действия:" % (
                    e(r.get("name") or "без имени"), u),
                    [[btn(t, "apt:%s:%d" % (u, d))] for t, d in APPROVE_TERMS] +
                    [[btn("🚫 Отклонить", "rej:%s" % u), btn("⬅️ Заявки", "reqs")]]))
        elif data.startswith("apt:"):       # шаг 2 — лимит
            u, days = data[4:].split(":")
            show(("✅ Одобрение <b>ID %s</b>, срок: %s.\n\nШаг 2 — месячный лимит трафика:" % (
                u, dict((d, t) for t, d in APPROVE_TERMS).get(int(days), "?")),
                [[btn(t, "apl:%s:%s:%d" % (u, days, g))] for t, g in APPROVE_LIMITS] +
                [[btn("⬅️ Заявки", "reqs")]]))
        elif data.startswith("apl:"):       # создать клиента и выдать конфиг
            u, days, gb = data[4:].split(":")
            if str(u) not in CFG.get("requests", {}):
                show(("Заявка уже обработана.", [[btn("📨 Заявки", "reqs")], BACK]))
            else:
                wait("Создаю клиента и отправляю конфиг пользователю…")
                try:
                    name, ip = do_approve(int(u), int(days), int(gb))
                    send(chat, "✅ Клиент <b>%s</b> создан (IP %s) и конфиг отправлен пользователю." % (e(name), ip))
                except Exception as ex:
                    log("approve:", traceback.format_exc())
                    send(chat, "❌ Не удалось одобрить: %s" % e(str(ex)))
                show(view_reqs())
        elif data.startswith("rej:"):       # отклонить заявку
            u = data[4:]
            CFG.get("requests", {}).pop(str(u), None)
            save_cfg()
            try:
                send(int(u), "🚫 Ваша заявка на доступ к VPN отклонена.")
            except Exception:
                pass
            show(view_reqs())
        elif data == "pay":
            show(view_pay_admin())
        elif data.startswith("tedit:"):
            show(view_tariff(data[6:]))
        elif data.startswith("tset:"):
            _, tid, field = data.split(":")
            pending[chat] = "tset:%s:%s" % (tid, field)
            labels = {"stars": "цену в звёздах (1–10000)", "days": "срок в днях (0 — без срока)",
                      "gb": "месячный лимит в ГБ (0 — без лимита)", "label": "название тарифа"}
            show(("Отправьте %s. /cancel — отмена" % labels[field], [[btn("⬅️ Назад", "tedit:" + tid)]]))
        elif data.startswith("ttog:"):
            t = tariff_by_id(data[5:])
            if t:
                t["on"] = not t.get("on", True)
                save_cfg()
            show(view_tariff(data[5:]))
        elif data.startswith("tsub:"):
            t = tariff_by_id(data[5:])
            if t:
                t["sub"] = not t.get("sub")
                if t["sub"]:
                    t["days"] = 30   # подписка Telegram — ровно 30 дней на период
                save_cfg()
            show(view_tariff(data[5:]))
        elif data.startswith("tdel:"):
            tid = data[5:]
            CFG["tariffs"] = [t for t in tariffs() if t.get("id") != tid]
            save_cfg()
            show(view_pay_admin())
        elif data == "tadd":
            tid = "t%d" % int(time.time())
            tariffs().append({"id": tid, "label": "Новый тариф", "stars": 100, "days": 30, "gb": 0, "on": False})
            save_cfg()
            show(view_tariff(tid))
        elif data == "pays":
            show(view_payments())
        elif data.startswith("ref:"):
            show((do_refund(int(data[4:])), [[btn("🧾 Платежи", "pays"), btn("⬅️ Оплата", "pay")]]))
        elif data.startswith("shign:"):
            pub = data[6:]
            CFG.setdefault("share_mute", {})[pub] = int(time.time()) + SHARE_MUTE
            save_cfg()
            c = find_client(pub)
            show(("🔕 Уведомления о нескольких устройствах для <b>%s</b> отключены на сутки." % e(c["name"] if c else "?"),
                  [[btn("👤 Клиент", "c:" + pub)], BACK]))
        elif data.startswith("ckids:"):
            pub = data[6:]
            c = find_client(pub)
            if c:
                on = not ag_is_kids(ag_client_by_ip(c["ip"]))
                wait("Включаю детский режим…" if on else "Выключаю детский режим…")
                ag_set_kids(c["ip"], on)
                send(chat, ("👶 Детский режим для <b>%s</b> включён: фильтр сайтов для взрослых, "
                            "безопасный поиск Google/Яндекс/YouTube, защита от фишинга, запрет обхода "
                            "через «Частный DNS»." if on else "Детский режим для <b>%s</b> выключен.") % e(c["name"]))
            show(view_client(pub))
        elif data.startswith("cxq:"):
            wait("Читаю логи XRay…")
            show(view_xray_requests(data[4:]))
        elif data.startswith("cq:"):
            pub = data[3:]
            c = find_client(pub)
            if not c:
                show(("Клиент не найден.", [[btn("⬅️ К списку", "clients")]]))
            else:
                q = ag_client_queries(c["ip"])
                lines = ["<b>🔍 %s — последние DNS-запросы</b>" % e(c["name"]),
                         "⛔ заблокировано · журнал хранится 24 ч", ""]
                lines += ["%s %s %s" % (t, "⛔" if b else "▫️", e(dom)) for t, dom, b in q] or ["Запросов пока нет."]
                show(("\n".join(lines)[:4000], [[btn("🔄", "cq:" + pub), btn("⬅️ Назад", "c:" + pub)]]))
        elif data.startswith("cdel:"):
            pub = data[5:]
            c = find_client(pub)
            name = c["name"] if c else "?"
            show(("🗑 Удалить клиента <b>%s</b>?\nОн сразу потеряет доступ к VPN." % e(name),
                  [[btn("✅ Да, удалить", "cdelok:" + pub), btn("❌ Отмена", "c:" + pub)]]))
        elif data.startswith("cdelok:"):
            pub = data[7:]
            c = find_client(pub)
            had_xray = bool(cdata(pub).get("xray_uuid"))
            delete_client(pub)
            ag_sync()
            if had_xray and xray_installed():      # отозвать XRay-доступ удалённого клиента
                xray_write_config(); xray_restart()
            send(chat, "✅ Клиент <b>%s</b> удалён." % e(c["name"] if c else pub))
            show(view_clients(chat))
        elif data == "add":
            if xray_installed():
                show(("➕ <b>Новый клиент</b>\n\nВыберите протокол для этого пользователя "
                      "(у клиента будет только один тип):", [
                          [btn("📡 AmneziaWG", "addawg"), btn("🧅 XRay (Happ/VLESS)", "addxray")], BACK]))
            else:
                pending[chat] = "add_name:awg"
                show(("➕ <b>Новый клиент</b>\n\nОтправьте имя (например: <i>Мама iPhone</i>).\n/cancel — отмена", [BACK]))
        elif data in ("addawg", "addxray"):
            pending[chat] = "add_name:" + ("xray" if data == "addxray" else "awg")
            show(("➕ <b>Новый клиент</b> (%s)\n\nОтправьте имя (например: <i>Мама iPhone</i>).\n/cancel — отмена"
                  % ("XRay" if data == "addxray" else "AmneziaWG"), [BACK]))
        elif data == "adguard":
            show(view_adguard())
        elif data in ("agon", "agoff"):
            ag("POST", "/control/protection", {"enabled": data == "agon"})
            show(view_adguard())
        elif data == "ru":
            show(view_ru())
        elif data == "ruallow":
            show(view_ru_allow())
        elif data == "ruallowadd":
            pending[chat] = "ruallow"
            show(("➕ Отправьте IP или сеть (CIDR), которую НЕ блокировать, например "
                  "<code>203.0.113.7</code> или <code>203.0.113.0/24</code>. /cancel — отмена",
                  [[btn("⬅️ Назад", "ruallow")]]))
        elif data == "ruallowclr":
            try:
                os.remove(RU_ALLOW_FILE)
            except FileNotFoundError:
                pass
            run([RU_SCRIPT], timeout=240)
            send(chat, "✅ Ваши исключения очищены (встроенные Telegram/Meta остаются).")
            show(view_ru_allow())
        elif data == "rusplit":
            payload, n = split_file()
            send_file(chat, "ip-list.json", payload,
                      "Список для AmneziaVPN: %d подсетей (российские + локальные сети)." % n, "application/json")
            send(chat, SPLIT_HOWTO)
            send(chat, "☝️ Перешлите файл и инструкцию пользователям.", [[btn("⬅️ Блокировка RU", "ru")], BACK])
        elif data == "ruupd":
            wait("Обновляю список российских сетей…")
            rc, out, err = run([RU_SCRIPT], timeout=240)
            res = (out.strip().splitlines() or [""])[-1] if rc == 0 else "ошибка: " + (err.strip() or out.strip())
            send(chat, ("✅ " if rc == 0 else "❌ ") + e(res))
            show(view_ru())
        elif data == "ruipoff":
            wait("Выключаю…")
            run(["systemctl", "disable", "--now", "block-ru.timer", "block-ru.service"])
            run([RU_SCRIPT, "stop"])
            set_kit_option("RU_BLOCK", 0)
            show(view_ru())
        elif data == "ruipon":
            wait("Включаю…")
            run(["systemctl", "enable", "block-ru.timer", "block-ru.service"])
            run(["systemctl", "start", "block-ru.timer"])
            run(["systemctl", "start", "block-ru.service"], timeout=240)
            set_kit_option("RU_BLOCK", 1)
            show(view_ru())
        elif data in ("rudnson", "rudnsoff"):
            set_ru_dns(data == "rudnson")
            set_kit_option("RU_DNS", 1 if data == "rudnson" else 0)
            show(view_ru())
        elif data == "service":
            show(view_service())
        elif data == "reptgl":
            order = ["daily", "weekly", "off"]
            cur = CFG.get("report", "daily")
            CFG["report"] = order[(order.index(cur) + 1) % 3]
            save_cfg()
            show(view_service())
        elif data == "abtgl":
            order = ["off", "daily", "weekly"]
            cur = CFG.get("autobackup", "off")
            CFG["autobackup"] = order[(order.index(cur) + 1) % 3]
            save_cfg()
            show(view_service())
        elif data == "srvname":
            pending[chat] = "srvname"
            show(("✏️ <b>Имя сервера</b>\n\nЭто название пользователи увидят в приложении AmneziaVPN "
                  "(в новых выданных конфигах). Сейчас: <b>%s</b>\n\nОтправьте новое имя. /cancel — отмена"
                  % e(srv_name()), [[btn("⬅️ Сервис", "service")]]))
        elif data == "backup":
            do_backup(chat)
            show(view_service())
        elif data == "bpass":
            show(view_bpass())
        elif data == "canary":
            show(view_canary())
        elif data == "sub":
            show(view_sub())
        elif data == "subtgl":
            set_sub_enabled(not sub_enabled())
            show(view_sub())
        elif data == "subhost":
            pending[chat] = "subhost"
            show(("✏️ Отправьте хост (домен или IP) для ссылок-подписок, или <code>-</code> чтобы "
                  "вернуть внешний IP сервера. Сейчас: <code>%s</code>. /cancel — отмена" % e(sub_host()),
                  [[btn("⬅️ Подписки", "sub")]]))
        elif data.startswith("csub:"):
            give_sub(chat, data[5:])
        elif data.startswith("subrst:"):
            pub = data[7:]
            set_cdata(pub, sub_token=None)
            sub_token(pub)   # выдать новый
            send(chat, "🗑 Ссылка-подписка сброшена — старая больше не работает.")
            give_sub(chat, pub)
        elif data == "ifaces":
            show(view_ifaces())
        elif data == "proto":
            show(view_proto_ip())
        elif data.startswith("pip:"):
            show(view_proto_pick(data[4:]))
        elif data.startswith("pipset:"):
            _, proto, ip = data.split(":", 2)
            do_proto_ip_set(chat, proto, ip)
        elif data == "servers":
            show(view_servers())
        elif data == "srvadd":
            pending[chat] = "srvadd"
            show(("➕ <b>Добавить сервер</b>\n\nПришлите строку: <code>root@IP[:порт] пароль [имя]</code>\n"
                  "Бот установит на сервер свой SSH-ключ по этому паролю (пароль не сохраняется) и "
                  "проверит связь. На сервере уже должен стоять этот набор (AmneziaWG).\n/cancel — отмена",
                  [[btn("⬅️ Серверы", "servers")]]))
        elif data.startswith("srvtest:"):
            s = server_by_id(data[8:])
            if not s:
                show(view_servers())
            else:
                wait("Проверяю связь с «%s»…" % s["name"])
                ok, info = server_probe(s)
                show(("%s <b>%s</b>: %s" % (ok_icon(ok), e(s["name"]), e(info)),
                      [[btn("⬅️ Серверы", "servers")]]))
        elif data.startswith("srvdel:"):
            CFG["servers"] = [s for s in servers() if s.get("id") != data[7:]]
            save_cfg()
            show(view_servers())
        elif data == "net":
            show(view_net())
        elif data == "net6tgl":
            CFG["route_ipv6"] = not CFG.get("route_ipv6")
            save_cfg()
            show(view_net())
        elif data == "netreiss":
            do_reissue_net(chat)
        elif data == "mtuprobe":
            do_mtu_probe(chat)
        elif data.startswith("mtuset:"):
            do_mtu_set(chat, data.split(":", 1)[1])
        elif data == "diag":
            show(view_diag())
        elif data == "diagask":
            pending[chat] = "diag"
            show(("🔎 Отправьте домен приложения (например, <code>generativelanguage.googleapis.com</code>). "
                  "/cancel — отмена", [[btn("⬅️ Назад", "diag")]]))
        elif data.startswith("diagallow:"):
            do_diag_allow(chat, data.split(":", 1)[1])
        elif data == "obfs":
            show(view_obfs())
        elif data == "obfsrot":
            show(("🎲 Сменить маскировку (H1–H4)?\n\nVPN перезапустится, все текущие конфиги перестанут "
                  "подключаться — бот перевышлет новые клиентам с кабинетом, остальных раздадите вручную.\n"
                  "Перед сменой делается бэкап; если VPN не поднимется — автоматический откат.",
                  [[btn("✅ Да, сменить", "obfsok"), btn("❌ Отмена", "obfs")]]))
        elif data == "obfsok":
            do_rotate_obfs(chat)
        elif data == "obfsauto":
            CFG["auto_rotate"] = not CFG.get("auto_rotate")
            save_cfg()
            show(view_obfs())
        elif data == "xray":
            show(view_xray())
        elif data == "xrinstall":
            wait("Устанавливаю XRay (может занять минуту)…")
            try:
                ok, msg = install_xray()
            except Exception as ex:
                log("install_xray:", traceback.format_exc())
                ok, msg = False, str(ex)
            if ok:
                show(("✅ XRay установлен и запущен. Теперь выдавайте его клиентам в их карточке "
                      "(«🧅 Дать XRay»).", [[btn("⬅️ XRay", "xray")]]))
            else:
                show(("❌ Не удалось установить XRay: %s" % e(msg), [[btn("🔄 Ещё раз", "xrinstall")], [btn("⬅️ XRay", "xray")]]))
        elif data == "xrrestart":
            wait("Перезапускаю XRay…")
            xray_restart()
            show(view_xray())
        elif data == "xrsni":
            pending[chat] = "xrsni"
            show(("✏️ Отправьте домен для маскировки (SNI) — сайт с поддержкой TLS 1.3, "
                  "например <code>www.microsoft.com</code> или <code>dl.google.com</code>. Сейчас: <b>%s</b>\n"
                  "После смены выданные XRay-ссылки нужно перевыдать. /cancel — отмена" % e(xray_sni()),
                  [[btn("⬅️ XRay", "xray")]]))
        elif data == "xrremove":
            show(("🗑 Удалить XRay? Контейнер будет остановлен и удалён, XRay-доступ у клиентов перестанет "
                  "работать (AmneziaWG не затрагивается).",
                  [[btn("✅ Да, удалить", "xrremok"), btn("❌ Отмена", "xray")]]))
        elif data == "xrremok":
            wait("Удаляю XRay…")
            run(["docker", "rm", "-f", XRAY_CONTAINER], timeout=60)
            run(["ufw", "delete", "allow", "%d/tcp" % xray_cfg().get("port", 443)], timeout=30)
            for pub in list(CFG.get("clients", {})):
                if cdata(pub).get("xray_uuid"):
                    set_cdata(pub, xray_uuid=None)
            CFG.pop("xray", None)
            save_cfg()
            show(("✅ XRay удалён.", [[btn("⬅️ Сервис", "service")]]))
        elif data.startswith("cxray:"):
            pub = data[6:]
            give_xray(chat, pub)
            show(view_client(pub))
        elif data.startswith("cxroff:"):
            pub = data[7:]
            remove_xray(pub)
            send(chat, "🧅 XRay у клиента убран.")
            show(view_client(pub))
        elif data == "caninstall":
            wait("Готовлю команду установки…")
            try:
                cmd = canary_install_cmd(chat)
            except Exception as ex:
                show(("❌ Не удалось подготовить: %s" % e(str(ex)), [[btn("⬅️ Канарейка", "canary")]]))
            else:
                send(chat, "📋 Запустите это на Linux-хосте <b>в России</b> (от root):")
                send_file(chat, "install-canary.command.sh", cmd.encode(),
                          "Команда установки канарейки. Запуск: <code>bash install-canary.command.sh</code>")
                send(chat, "⚠️ Токен бота окажется на этом хосте. Хост должен быть в РФ (иначе проверка "
                           "бессмысленна). После установки канарейка сама пришлёт статус в этот чат.",
                     [[btn("⬅️ Канарейка", "canary")]])
        elif data == "canssh":
            pending[chat] = "canssh"
            show(("🔐 Отправьте данные SSH хоста канарейки одной строкой:\n"
                  "<code>root@IP пароль [метка]</code>\n"
                  "например: <code>root@203.0.113.9 S3cret МТС-Москва</code>\n\n"
                  "Пароль используется один раз и не сохраняется. После установки "
                  "удалите это сообщение с паролем. /cancel — отмена", [[btn("⬅️ Канарейка", "canary")]]))
        elif data == "bpgen":
            new = set_backup_pass("")
            send(chat, "✅ Новый случайный пароль бэкапа создан:\n<tg-spoiler><code>%s</code></tg-spoiler>\n\n"
                       "⚠️ Бэкапы, сделанные со старым паролем, теперь открываются только старым паролем." % e(new))
            show(view_bpass())
        elif data == "bpset":
            pending[chat] = "bpass"
            show(("✏️ Отправьте новый пароль бэкапа (минимум 6 символов). /cancel — отмена.\n\n"
                  "⚠️ Прежние бэкапы останутся на старом пароле.", [[btn("⬅️ Назад", "bpass")]]))
        elif data == "update":
            wait("Проверяю обновления…")
            nv = check_update()
            if not nv:
                show(("✅ Установлена последняя версия (%s)." % e(kit_option("KIT_VERSION", "?")),
                      [[btn("⬅️ Сервис", "service")], BACK]))
            else:
                show(("⬆️ Доступна версия <b>%s</b> (у вас %s).\n\nОбновление скачает установщик, проверит "
                      "контрольную сумму и перезапустит сервисы. Клиенты, настройки и параметры сохранятся."
                      % (e(str(nv)), e(kit_option("KIT_VERSION", "?"))),
                      [[btn("⬆️ Обновить сейчас", "doupd"), btn("❌ Отмена", "service")]]))
        elif data == "doupd":
            do_update(chat)
        elif data == "rollback":
            rb = rollback_target()
            show(("↩️ Откатить набор до <b>%s</b> (текущая %s)?\n\n"
                  "Вернётся предыдущая версия бота и скриптов. <b>Клиенты, ключи и все подключения "
                  "сохранятся</b> — конфиги на устройствах продолжат работать.\n"
                  "⚠️ Возможности, которых не было в %s (напр. XRay), в старом боте будут недоступны для "
                  "управления, но уже выданные подключения продолжат работать." % (
                      e(rb), e(kit_option("KIT_VERSION", "?")), e(rb)),
                  [[btn("✅ Да, откатить", "dorollback"), btn("❌ Отмена", "service")]]))
        elif data == "dorollback":
            do_rollback(chat)
        elif data.startswith("ask:"):
            act = data[4:]
            back = "adguard" if act == "rag" else "service"
            show((CONFIRM.get(act, "Подтвердите действие"),
                  [[btn("✅ Да", "do:" + act), btn("❌ Отмена", back)]]))
        elif data == "do:rvpn":
            wait("Перезапускаю VPN…")
            rc, _, err = run(["docker", "restart", AWG_CONTAINER], timeout=120)
            container_pid_reset()
            time.sleep(3)
            run([VPN_NET_SCRIPT], timeout=60)
            send(chat, "✅ VPN перезапущен" if rc == 0 else "❌ Ошибка: " + e(err.strip()))
            show(view_status())
        elif data == "do:rag":
            wait("Перезапускаю AdGuard…")
            rc, _, err = run(["docker", "restart", ADGUARD_CONTAINER], timeout=120)
            time.sleep(5)
            run([VPN_NET_SCRIPT], timeout=60)
            send(chat, "✅ AdGuard перезапущен" if rc == 0 else "❌ Ошибка: " + e(err.strip()))
            show(view_adguard())
        elif data == "do:reboot":
            edit(chat, mid, "♻️ Перезагружаюсь… Напишу, когда сервер поднимется.")
            threading.Timer(2, lambda: run(["systemctl", "reboot"])).start()
    except Exception as ex:
        log("callback %s: %s" % (data, traceback.format_exc()))
        send(chat, "❌ Ошибка: %s" % e(str(ex)), [BACK])


def handle_precheckout(pcq):
    """Подтвердить предоплату в течение 10 сек, иначе Telegram отменит платёж."""
    pl = pcq.get("invoice_payload", "")
    ok = pl.startswith("buy:") and tariff_by_id(pl[4:].split(":")[0]) is not None
    params = {"pre_checkout_query_id": pcq["id"], "ok": ok}
    if not ok:
        params["error_message"] = "Тариф больше недоступен. Средства не списаны."
    tg("answerPreCheckoutQuery", params)


def handle_payment(uid, sp):
    """Начислить доступ после успешной оплаты (successful_payment)."""
    payload = (sp.get("invoice_payload") or "")[4:]
    tid = payload.split(":")[0]
    proto = payload.split(":")[1] if ":" in payload else "awg"
    t = tariff_by_id(tid)
    charge = sp.get("telegram_payment_charge_id")
    stars = sp.get("total_amount")
    log("payment:", uid, sp.get("invoice_payload"), stars, charge)
    if not t:
        notify_admins("💳 Оплата %s⭐ от ID %s по неизвестному тарифу (%s). Разберитесь вручную; "
                      "charge_id: <code>%s</code>" % (stars, uid, e(sp.get("invoice_payload", "")), e(charge or "")))
        send(uid, "✅ Оплата получена. Администратор свяжется с вами по поводу доступа.")
        return
    sub_until = sp.get("subscription_expiration_date") if sp.get("is_recurring") else None
    renewal = bool(sp.get("is_recurring")) and not sp.get("is_first_recurring")
    try:
        apply_purchase(uid, t, charge_id=charge, stars=stars, sub_until=sub_until, renewal=renewal, proto=proto)
    except Exception:
        log("apply_purchase:", traceback.format_exc())
        notify_admins("⚠️ Оплата %s⭐ от ID %s прошла, но выдача доступа дала сбой. "
                      "charge_id: <code>%s</code>" % (stars, uid, e(charge or "")))
        send(uid, "✅ Оплата получена, но при выдаче доступа возникла ошибка. Администратор уже уведомлён.")


def handle_message(m):
    chat = m["chat"]["id"]
    uid = m.get("from", {}).get("id")
    if m.get("successful_payment"):
        handle_payment(uid, m["successful_payment"])
        return
    text = (m.get("text") or "").strip()
    if uid not in ADMINS:
        code = CFG.get("setup_code")
        parts = text.split()
        if not ADMINS and code and len(parts) == 2 and parts[0].startswith("/start") and parts[1] == code:
            ADMINS.add(uid)
            save_cfg()
            log("admin registered:", uid)
            send(chat, "✅ Вы зарегистрированы как администратор.")
            send(chat, *view_menu())
            return
        # обычный пользователь: личный кабинет / покупка / заявка на доступ
        send(chat, *view_cabinet(uid))
        return

    if pending.get(chat, "").startswith("add_name") and text and not text.startswith("/"):
        proto = "xray" if pending.get(chat, "").endswith(":xray") else "awg"
        pending.pop(chat, None)
        do_add(chat, text, proto)
        return

    pend = pending.get(chat, "")
    if pend.startswith(("exp:", "lim:")) and text and not text.startswith("/"):
        pending.pop(chat, None)
        do_set_limit(chat, pend[:3], pend[4:], text)
        return
    if pend == "srvname" and text and not text.startswith("/"):
        pending.pop(chat, None)
        CFG["server_name"] = re.sub(r"\s+", " ", text).strip()[:64]
        save_cfg()
        send(chat, "✅ Имя сервера: <b>%s</b>. Оно попадёт в новые выданные конфиги "
                   "(AmneziaVPN). Выданные ранее не меняются — при необходимости перевыдайте." % e(srv_name()))
        send(chat, *view_service())
        return
    if pend == "bpass" and text and not text.startswith("/"):
        if len(text.strip()) < 6:
            send(chat, "Пароль слишком короткий (нужно ≥ 6 символов). Попробуйте ещё раз или /cancel.")
            return
        pending.pop(chat, None)
        set_backup_pass(text)
        send(chat, "✅ Пароль бэкапа установлен. ⚠️ Прежние бэкапы открываются старым паролем.")
        send(chat, *view_service())
        return
    if pend.startswith("tset:") and text and not text.startswith("/"):
        pending.pop(chat, None)
        _, tid, field = pend.split(":")
        do_tariff_set(chat, tid, field, text)
        return
    if pend == "canssh" and text and not text.startswith("/"):
        pending.pop(chat, None)
        do_canary_ssh(chat, text)
        return
    if pend == "csearch" and text and not text.startswith("/"):
        pending.pop(chat, None)
        set_filter(chat, q=re.sub(r"\s+", " ", text).strip()[:40])
        send(chat, *view_clients(chat))
        return
    if pend == "ruallow" and text and not text.startswith("/"):
        v = text.strip()
        if not valid_cidr(v):
            send(chat, "Это не похоже на IP или сеть. Пример: <code>203.0.113.7</code> или "
                       "<code>203.0.113.0/24</code>. Повторите или /cancel.")
            return
        pending.pop(chat, None)
        existing = set(ru_allow_entries())
        if v not in existing:
            os.makedirs(os.path.dirname(RU_ALLOW_FILE), exist_ok=True)
            with open(RU_ALLOW_FILE, "a", encoding="utf-8") as f:
                f.write(v + "\n")
        send(chat, "⏳ Добавляю исключение <code>%s</code> и применяю…" % e(v))
        rc, _, err = run([RU_SCRIPT], timeout=240)
        send(chat, "✅ Готово. <code>%s</code> больше не блокируется." % e(v) if rc == 0
             else "❌ Не удалось применить: %s" % e(err.strip()[:200]))
        send(chat, *view_ru_allow())
        return
    if pend == "subhost" and text and not text.startswith("/"):
        pending.pop(chat, None)
        v = text.strip()
        if v == "-":
            CFG.pop("sub_host", None)
            save_cfg()
            send(chat, "✅ Хост сброшен — в ссылках будет внешний IP сервера.")
        elif re.fullmatch(r"[A-Za-z0-9.\-:]{1,100}", v):
            CFG["sub_host"] = v
            save_cfg()
            send(chat, "✅ Хост для подписок: <code>%s</code>" % e(v))
        else:
            send(chat, "Это не похоже на домен/IP. Повторите или /cancel.")
            pending[chat] = "subhost"
            return
        send(chat, *view_sub())
        return
    if pend == "srvadd" and text and not text.startswith("/"):
        parsed = parse_ssh_line(text.strip())
        if not parsed:
            send(chat, "Формат: <code>root@IP[:порт] пароль [имя]</code>. Повторите или /cancel.")
            return
        pending.pop(chat, None)
        user, host, port, password, label = parsed
        send(chat, "⏳ Устанавливаю ключ на <code>%s</code> и проверяю связь…" % e(host))
        try:
            ok, info = server_register(label, host, port, user, password)
        except Exception:
            log("server_register:", traceback.format_exc())
            ok, info = False, "внутренняя ошибка"
        send(chat, ("✅ Сервер «%s» добавлен. %s" % (e(label or host), e(info))) if ok
             else "❌ Не удалось добавить сервер: %s" % e(info))
        send(chat, *view_servers())
        return
    if pend == "diag" and text and not text.startswith("/"):
        d = text.strip().lower().rstrip(".")
        d = re.sub(r"^[a-z]+://", "", d).split("/")[0].split(":")[0]   # из ссылки — только хост
        if "." not in d or re.search(r"[^a-z0-9.\-]", d):
            send(chat, "Похоже, это не домен. Пример: <code>www.google.com</code>. Повторите или /cancel.")
            return
        pending.pop(chat, None)
        send(chat, "⏳ Проверяю <code>%s</code>…" % e(d))
        try:
            send(chat, *diagnose_domain(d))
        except Exception:
            log("diagnose:", traceback.format_exc())
            send(chat, "❌ Не удалось проверить домен.", [[btn("⬅️ Назад", "diag")]])
        return
    if pend == "xrsni" and text and not text.startswith("/"):
        sni = re.sub(r"[^A-Za-z0-9.-]", "", text.strip())[:80]
        if "." not in sni:
            send(chat, "Похоже, это не домен. Пример: www.microsoft.com. Повторите или /cancel.")
            return
        pending.pop(chat, None)
        xray_cfg()["sni"] = sni
        save_cfg()
        if xray_installed():
            xray_write_config()
            xray_restart()
        send(chat, "✅ Маскировка (SNI): <b>%s</b>. Перевыдайте XRay-ссылки клиентам (в карточке), "
                   "старые со старым SNI перестанут работать." % e(sni))
        send(chat, *view_xray())
        return

    cmd = text.split()[0].split("@")[0].lower() if text else ""
    arg = text.split(maxsplit=1)[1] if len(text.split(maxsplit=1)) > 1 else ""
    try:
        if cmd == "/status":
            send(chat, *view_status())
        elif cmd == "/clients":
            send(chat, *view_clients(chat))
        elif cmd == "/add":
            if arg:
                do_add(chat, arg)   # /add Имя — всегда AmneziaWG; XRay создаётся кнопкой
            else:
                pending[chat] = "add_name:awg"
                send(chat, "Отправьте имя нового клиента. /cancel — отмена")
        elif cmd == "/cancel":
            pending.pop(chat, None)
            send(chat, "Отменено.", MAIN_KB)
        elif cmd == "/addadmin" and arg.strip().lstrip("-").isdigit():
            ADMINS.add(int(arg.strip()))
            save_cfg()
            send(chat, "✅ Администратор %s добавлен." % e(arg.strip()))
        elif cmd == "/deladmin" and arg.strip().lstrip("-").isdigit():
            if int(arg.strip()) == uid:
                send(chat, "Нельзя удалить самого себя.")
            else:
                ADMINS.discard(int(arg.strip()))
                save_cfg()
                send(chat, "✅ Администратор %s удалён." % e(arg.strip()))
        elif cmd == "/admins":
            send(chat, "Администраторы: " + ", ".join("<code>%s</code>" % a for a in sorted(ADMINS)))
        else:
            send(chat, *view_menu())
    except Exception as ex:
        log("message %s: %s" % (cmd, traceback.format_exc()))
        send(chat, "❌ Ошибка: %s" % e(str(ex)), [BACK])


# ====================== мониторинг ======================
EGRESS_EVERY = 300        # как часто проверять выход сервера в интернет, сек
BLOCK_HS_RECENT = 300     # клиент «активен», если рукопожатие было за последние N сек
BLOCK_MIN_ACTIVE = 3      # минимум одновременно активных, чтобы массовый отвал был значимым
BLOCK_WINDOW = 900        # окно для пикового числа активных, сек
BLOCK_REALERT = 3600      # не чаще раза в час повторять тревогу о блокировке


def server_egress_ok():
    """Выходит ли сам сервер в интернет: TCP 443 к публичным IP (минуя DNS/AdGuard)."""
    for ip in ("1.1.1.1", "8.8.8.8"):
        rc, _, _ = dexec("nc", "-z", "-w", "4", ip, "443", timeout=12)
        if rc == 0:
            return True
    return False


def block_suspected(active_now, peak_active, egress_ok, secs_since_awg_change):
    """Похоже ли на блокировку: сервер исправен и в сети, но все недавно активные клиенты разом исчезли."""
    return bool(egress_ok) and active_now == 0 and peak_active >= BLOCK_MIN_ACTIVE and secs_since_awg_change > 180


def monitor():
    with open("/proc/uptime") as f:
        uptime = float(f.read().split()[0])
    if uptime < 600:
        time.sleep(20)
        notify_admins("🔌 Сервер загрузился (аптайм %s).\nVPN: %s · AdGuard: %s" % (
            dur(uptime), ok_icon(container_state(AWG_CONTAINER)[0]),
            ok_icon(container_state(ADGUARD_CONTAINER)[0])))
    cont = {}
    flags = {"disk": False, "mem": False, "reboot": False, "cpu": False}
    cpu_hi = 0    # сколько минут подряд CPU выше порога
    seen = None   # pub -> был ли когда-либо handshake
    last_report = today_str()   # при старте не слать отчёт за «сегодня»
    active_hist = collections.deque()     # (ts, число активных клиентов)
    last_egress = 0.0; egress_ok = True; egress_alerted = False
    block_alerted = 0.0; awg_changed_at = time.time(); last_auto_rotate = 0.0
    titles = {AWG_CONTAINER: "VPN (AmneziaWG)", ADGUARD_CONTAINER: "AdGuard Home"}
    while True:
        alerts = []
        try:
            for name, title in titles.items():
                st = container_state(name)
                prev = cont.get(name)
                if prev is not None:
                    if prev[0] and not st[0]:
                        alerts.append("🔴 %s: контейнер остановлен!" % title)
                    elif not prev[0] and st[0]:
                        alerts.append("🟢 %s: снова работает" % title)
                    elif st[0] and prev[1] != st[1]:
                        alerts.append("🔄 %s: контейнер перезапустился" % title)
                    if name == AWG_CONTAINER and st != prev:
                        awg_changed_at = time.time()   # после перезапуска VPN рукопожатия сбрасываются
                cont[name] = st

            d = shutil.disk_usage("/")
            pct = 100.0 * d.used / d.total
            if pct > 90 and not flags["disk"]:
                alerts.append("💿 Диск заполнен на %.0f%%!" % pct)
                flags["disk"] = True
            elif pct < 85:
                flags["disk"] = False

            total, avail = meminfo()
            if avail < total * 0.08 and not flags["mem"]:
                alerts.append("💾 Мало свободной памяти: %s" % hb(avail))
                flags["mem"] = True
            elif avail > total * 0.15:
                flags["mem"] = False

            record_load()
            if xray_installed():
                try:
                    harvest_xray_dns()
                except Exception:
                    log("harvest_xray_dns:", traceback.format_exc())
            cpu_now = _hist["cpu"][-1] if _hist["cpu"] else 0.0
            cpu_hi = cpu_hi + 1 if cpu_now > 90 else 0   # устойчиво высокий CPU, не разовый всплеск
            if cpu_hi >= 3 and not flags["cpu"]:
                alerts.append("🧠 Высокая загрузка CPU: %.0f%% уже ~%d мин." % (cpu_now, cpu_hi))
                flags["cpu"] = True
            elif cpu_now < 70:
                flags["cpu"] = False

            rr = os.path.exists("/var/run/reboot-required")
            if rr and not flags["reboot"]:
                alerts.append("⚠️ Установлены обновления, требующие перезагрузки. "
                              "Сервер перезагрузится автоматически в 04:00.")
            flags["reboot"] = rr

            if container_state(AWG_CONTAINER)[0]:
                write_blocked_file()
                enforce_blocked()
                check_access(account_traffic())   # сроки и лимиты
                cl = get_clients()
                if seen is not None:
                    for c in cl:
                        if c["hs"] and not seen.get(c["pub"]):
                            alerts.append("🆕 Клиент <b>%s</b> подключился впервые" % e(c["name"]))
                seen = {c["pub"]: bool(c["hs"]) or (seen or {}).get(c["pub"], False) for c in cl}

                # автопроверка доступности: выход сервера в интернет + массовый отвал клиентов
                now_ts = time.time()
                active = sum(1 for c in cl if c["hs"] and now_ts - c["hs"] < BLOCK_HS_RECENT)
                active_hist.append((now_ts, active))
                while active_hist and now_ts - active_hist[0][0] > BLOCK_WINDOW:
                    active_hist.popleft()
                peak = max((a for _, a in active_hist), default=0)
                if now_ts - last_egress >= EGRESS_EVERY:
                    last_egress = now_ts
                    egress_ok = server_egress_ok()
                    if not egress_ok and not egress_alerted:
                        alerts.append("🔴 Сервер не выходит в интернет — у клиентов VPN не работает. "
                                      "Проверьте сеть сервера/хостера.")
                        egress_alerted = True
                    elif egress_ok and egress_alerted:
                        alerts.append("🟢 Выход сервера в интернет восстановлен.")
                        egress_alerted = False
                if (block_suspected(active, peak, egress_ok, now_ts - awg_changed_at)
                        and now_ts - block_alerted > BLOCK_REALERT):
                    block_alerted = now_ts
                    alerts.append("⚠️ Возможно, VPN заблокирован провайдером: сервер исправен и выходит "
                                  "в интернет, но все недавно активные клиенты (до %d) разом отключились. "
                                  "Проверьте доступность у пользователей — возможно, режут IP или порт." % peak)
                    # опциональная авто-смена маскировки (по умолчанию выключена), не чаще раза в 6 ч
                    if CFG.get("auto_rotate") and now_ts - last_auto_rotate > 21600:
                        last_auto_rotate = now_ts
                        try:
                            nv = gen_headers()
                            ok, msg = set_obfs_headers(nv)
                            if ok:
                                r, _, _ = reissue_after_rotation(nv)
                                awg_changed_at = time.time()
                                notify_admins("🔄 Авто-смена маскировки из-за подозрения на блок. "
                                              "Новые конфиги отправлены клиентам с кабинетом: %d. "
                                              "Проверьте доступность (и канарейку, если есть)." % len(r))
                            else:
                                notify_admins("⚠️ Авто-смена маскировки не удалась: %s" % e(msg))
                        except Exception:
                            log("auto_rotate:", traceback.format_exc())

            # раз в день в REPORT_HOUR: отчёт (если включён) и проверка обновлений
            now = time.localtime()
            if now.tm_hour >= REPORT_HOUR and today_str() != last_report:
                last_report = today_str()
                mode = CFG.get("report", "daily")
                if mode != "off" and (mode == "daily" or now.tm_wday == 0):
                    try:
                        notify_admins(build_report())
                    except Exception:
                        log("report:", traceback.format_exc())
                ab = CFG.get("autobackup", "off")
                if ab != "off" and (ab == "daily" or now.tm_wday == 0):
                    try:
                        auto_backup()
                    except Exception:
                        log("autobackup:", traceback.format_exc())
                        notify_admins("⚠️ Плановый бэкап не удался — сделайте вручную "
                                      "(⚙️ Сервис → «Бэкап в Telegram»).")
                prev_nv = CFG.get("update_available")
                nv = check_update()
                if nv and nv != prev_nv:
                    notify_admins("⬆️ Доступна новая версия набора: <b>%s</b> (у вас %s). "
                                  "Обновить: ⚙️ Сервис → «Обновить набор»." % (
                                      e(str(nv)), e(kit_option("KIT_VERSION", "?"))))
        except Exception:
            log("monitor:", traceback.format_exc())
        if alerts:
            notify_admins("\n".join(alerts))
        time.sleep(60)


# ====================== один конфиг на нескольких устройствах ======================
def alert_shared(pub, eps, nchg, nhs):
    c = find_client(pub)
    name = c["name"] if c else pub[:8]
    ips = sorted({x.rsplit(":", 1)[0] for x in eps})
    where = ", ".join("<code>%s</code>" % e(i) for i in ips) or "—"
    if len(ips) == 1 and len(eps) > 1:
        where += " (один IP, разные порты — устройства, вероятно, в одной сети)"
    text = ("⚠️ Похоже, конфиг <b>%s</b> используется на нескольких устройствах одновременно.\n\n"
            "За последние 5 минут: смен адреса — %d, переподключений — %d "
            "(у одного устройства обычно 0–3).\nАдреса: %s\n\n"
            "🔑 <b>Новый ключ</b> — все копии конфига перестанут работать, бот пришлёт новый для владельца.\n"
            "⛔ <b>Отключить</b> — доступ закрыт, пока вы не включите его обратно.") % (e(name), nchg, nhs, where)
    kb = [[btn("🔑 Новый ключ", "crk:" + pub), btn("⛔ Отключить", "cblk:" + pub)],
          [btn("🔕 Игнорировать сутки", "shign:" + pub)]]
    log("shared config suspected:", name, nchg, nhs, ips)
    for a in ADMINS:
        send(a, text, kb)


def share_suspected(n_endpoints, n_changes, n_handshakes):
    """Похоже ли, что один ключ одновременно используют несколько устройств (за окно SHARE_WINDOW)."""
    return n_endpoints >= 2 and (
        (n_changes >= SHARE_MIN_EP_CHANGES and n_handshakes >= SHARE_MIN_HANDSHAKES)
        or n_changes >= SHARE_EP_ALONE)


def share_watch():
    """Один ключ на двух устройствах: сервер «перескакивает» между их адресами и часто
    повторяет рукопожатие. Считаем смены адреса и рукопожатия в скользящем окне."""
    hist, alerted = {}, {}
    while True:
        try:
            try:
                peers = uapi_peers()
            except Exception:
                peers = {p: {"endpoint": "" if d["endpoint"] == "(none)" else d["endpoint"], "hs": d["hs"]}
                         for p, d in awg_dump().items()}
            now = time.time()
            for pub, p in peers.items():
                h = hist.get(pub)
                if h is None:
                    hist[pub] = {"ep": p["endpoint"], "hs": p["hs"],
                                 "chg": collections.deque(), "hss": collections.deque()}
                    continue
                if p["endpoint"] and p["endpoint"] != h["ep"]:
                    h["chg"].append((now, h["ep"], p["endpoint"]))
                    h["ep"] = p["endpoint"]
                if p["hs"] and p["hs"] != h["hs"]:
                    h["hss"].append(now)
                    h["hs"] = p["hs"]
                while h["chg"] and now - h["chg"][0][0] > SHARE_WINDOW:
                    h["chg"].popleft()
                while h["hss"] and now - h["hss"][0] > SHARE_WINDOW:
                    h["hss"].popleft()
                eps = {x for _, a, b in h["chg"] for x in (a, b) if x}
                nchg, nhs = len(h["chg"]), len(h["hss"])
                if (share_suspected(len(eps), nchg, nhs)
                        and now - alerted.get(pub, 0) > SHARE_REALERT
                        and now > CFG.get("share_mute", {}).get(pub, 0)
                        and not is_blocked(pub)):
                    alerted[pub] = now
                    alert_shared(pub, eps, len(h["chg"]), len(h["hss"]))
            for pub in list(hist):
                if pub not in peers:
                    del hist[pub]
        except Exception:
            log("share_watch:", traceback.format_exc())
        time.sleep(SHARE_POLL)


# ====================== main ======================
def dispatch_update(u):
    try:
        if "callback_query" in u:
            handle_callback(u["callback_query"])
        elif "pre_checkout_query" in u:
            handle_precheckout(u["pre_checkout_query"])
        elif "message" in u:
            handle_message(u["message"])
    except Exception:
        log("update:", traceback.format_exc())


def main():
    if not CFG.get("token"):
        log("Токен не задан в", CONFIG_PATH)
        raise SystemExit(1)
    me = tg("getMe")
    if not me.get("ok"):
        log("getMe failed:", me)
        time.sleep(60)
        raise SystemExit(1)
    log("started as @%s, admins: %s" % (me["result"]["username"], sorted(ADMINS) or "нет (ожидается /start <код>)"))
    # сообщить об успешном обновлении (установщик перезапустил бота)
    if os.path.exists(UPDATE_SENTINEL):
        try:
            with open(UPDATE_SENTINEL, encoding="utf-8") as f:
                ver = f.read().strip()
            os.remove(UPDATE_SENTINEL)
            CFG["update_available"] = None
            save_cfg()
            notify_admins("✅ Набор обновлён. Текущая версия: <b>%s</b>." % e(kit_option("KIT_VERSION", ver)))
        except Exception:
            log("update sentinel:", traceback.format_exc())
    tg("setMyCommands", {"commands": [
        {"command": "menu", "description": "Главное меню"},
        {"command": "status", "description": "Состояние сервера"},
        {"command": "clients", "description": "Клиенты VPN"},
        {"command": "add", "description": "Создать клиента: /add Имя"},
    ]})
    threading.Thread(target=monitor, daemon=True).start()
    threading.Thread(target=share_watch, daemon=True).start()
    if sub_enabled():
        start_sub_server()
    if xray_installed():
        try:
            if not container_state(XRAY_CONTAINER)[0]:
                # после миграции/восстановления бэкапа контейнера XRay нет — поднять его
                # (ключи Reality и UUID клиентов есть в config.json → ссылки остаются валидными)
                ok, msg = install_xray()
                log("xray auto-recreated:" if ok else "xray auto-recreate failed:", msg)
            else:
                with open(XRAY_CONF, encoding="utf-8") as f:
                    conf_txt = f.read()
                if '"api"' not in conf_txt or '"dns"' not in conf_txt:   # миграция: статистика + DNS в AdGuard
                    run(["docker", "network", "connect", "amnezia-dns-net", XRAY_CONTAINER], timeout=30)
                    xray_write_config()
                    xray_restart()
                    log("xray config migrated (stats + AdGuard DNS)")
        except Exception:
            log("xray startup:", traceback.format_exc())
    offset = None
    while True:
        try:
            r = tg("getUpdates", {"timeout": 50, "offset": offset,
                                  "allowed_updates": ["message", "callback_query", "pre_checkout_query"]}, timeout=70)
            if not r.get("ok"):
                log("getUpdates:", r.get("description"))
                time.sleep(10)
                continue
            for u in r["result"]:
                offset = u["update_id"] + 1
                # каждое обновление — в своём потоке, чтобы долгая операция
                # (проверка сети, анализ трафика, смена маскировки, установка по SSH)
                # не блокировала ответы на остальные нажатия
                threading.Thread(target=dispatch_update, args=(u,), daemon=True).start()
        except Exception as ex:
            log("poll error:", ex)
            time.sleep(5)


if __name__ == "__main__":
    main()
VPNKIT_EOF_FILE_BOT_PY
}

file_vpn_bot_service() {
put /etc/systemd/system/vpn-bot.service 644 <<'VPNKIT_EOF_FILE_VPN_BOT_SERVICE'
[Unit]
Description=Telegram panel for VPN server
After=network-online.target docker.service
Wants=network-online.target

[Service]
ExecStart=/usr/bin/python3 -u /opt/vpn-bot/bot.py
Restart=always
RestartSec=10
Environment=LC_ALL=C.UTF-8

[Install]
WantedBy=multi-user.target
VPNKIT_EOF_FILE_VPN_BOT_SERVICE
}

file_vpn_bot_token() {
put /usr/local/sbin/vpn-bot-token 755 <<'VPNKIT_EOF_FILE_VPN_BOT_TOKEN'
#!/bin/bash
# Задать токен Telegram-бота и запустить его:  vpn-bot-token 123456:ABC-DEF...
set -euo pipefail
T="${1:-}"
[ -n "$T" ] || { echo "Использование: vpn-bot-token <токен от @BotFather>"; exit 1; }
ME=$(curl -fsS --max-time 15 "https://api.telegram.org/bot$T/getMe") || { echo "Telegram не принял токен"; exit 1; }
python3 - "$T" <<'PY'
import json, sys, secrets, os
p = "/etc/vpn-bot/config.json"
c = json.load(open(p)) if os.path.exists(p) else {}
c["token"] = sys.argv[1]
c.setdefault("admins", [])
c.setdefault("setup_code", secrets.token_hex(4))
json.dump(c, open(p, "w"), indent=2)
PY
chmod 600 /etc/vpn-bot/config.json
systemctl enable vpn-bot.service >/dev/null 2>&1
systemctl restart vpn-bot.service
U=$(echo "$ME" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["username"])')
CODE=$(python3 -c 'import json; print(json.load(open("/etc/vpn-bot/config.json"))["setup_code"])')
ADM=$(python3 -c 'import json; print(len(json.load(open("/etc/vpn-bot/config.json"))["admins"]))')
echo "Бот @$U запущен."
[ "$ADM" = 0 ] && echo "Откройте его в Telegram и отправьте:  /start $CODE" || true
VPNKIT_EOF_FILE_VPN_BOT_TOKEN
}


# ---------------------------------------------------------------------
# Установка AmneziaWG «с нуля» — точная реплика серверного развёртывания
# приложения Amnezia (образ amneziavpn/amneziawg-go, сеть amnezia-dns-net,
# контейнер amnezia-awg2, ключи и awg0.conf внутри контейнера, NAT в start.sh).
install_awg() {
  say "Установка AmneziaWG (контейнер, совместимый с приложением Amnezia)"
  export DEBIAN_FRONTEND=noninteractive
  if ! command -v docker >/dev/null; then
    apt-get -o DPkg::Lock::Timeout=1800 update -q >/dev/null
    apt-get -o DPkg::Lock::Timeout=1800 install -y -q docker.io >>/tmp/vpnkit-awg.log 2>&1 \
      || { tail -15 /tmp/vpnkit-awg.log; die "не удалось установить Docker"; }
    systemctl enable --now docker >/dev/null 2>&1 || true
    sleep 3
  fi
  command -v docker >/dev/null || die "Docker недоступен после установки"
  sysctl -qw net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

  # Сеть amnezia-dns-net (как создаёт приложение Amnezia)
  if ! docker network ls --format '{{.Name}}' | grep -qx amnezia-dns-net; then
    docker network create --driver bridge --subnet=172.29.172.0/24 \
      --opt com.docker.network.bridge.name=amn0 amnezia-dns-net >/dev/null
    ok "сеть amnezia-dns-net (172.29.172.0/24)"
  fi

  # Образ на базе amneziavpn/amneziawg-go (userspace — работает и без модуля ядра)
  local build; build=$(mktemp -d)
  cat > "$build/Dockerfile" <<'DOCKER'
FROM amneziavpn/amneziawg-go:latest
RUN apk add --no-cache bash curl dumb-init && apk --update upgrade --no-cache
RUN mkdir -p /opt/amnezia && printf '#!/bin/bash\ntail -f /dev/null\n' > /opt/amnezia/start.sh && chmod a+x /opt/amnezia/start.sh
ENTRYPOINT [ "dumb-init", "/opt/amnezia/start.sh" ]
CMD [ "" ]
DOCKER
  ok "собираю образ amnezia-awg2 (может занять пару минут)…"
  docker build --pull -q -t amnezia-awg2 "$build" >>/tmp/vpnkit-awg.log 2>&1 \
    || { tail -20 /tmp/vpnkit-awg.log; rm -rf "$build"; die "не удалось собрать образ AmneziaWG"; }
  rm -rf "$build"

  # Порт AmneziaWG (случайный, чтобы не светить стандартный)
  local port=${AWG_PORT:-}
  [ -n "$port" ] || port=$(( (RANDOM % 20000) + 40000 ))

  docker rm -f amnezia-awg2 >/dev/null 2>&1 || true
  docker run -d --log-driver none --restart always --privileged \
    --cap-add=NET_ADMIN --cap-add=SYS_MODULE \
    -p "$port:$port/udp" -v /lib/modules:/lib/modules \
    --sysctl net.ipv4.conf.all.src_valid_mark=1 \
    --name amnezia-awg2 amnezia-awg2 >/dev/null || die "не удалось запустить контейнер AmneziaWG"
  docker network connect amnezia-dns-net amnezia-awg2 >/dev/null 2>&1 || true

  # Ключи и серверный awg0.conf внутри контейнера (базовая обфускация;
  # AWG 2.0-параметры опущены — amneziawg-go возьмёт значения по умолчанию,
  # а бот переносит обфускацию в клиентские конфиги как есть)
  local subnet_ip=10.8.1.1 cidr=24 priv pub psk h1 h2 h3 h4 s1 s2
  docker exec amnezia-awg2 mkdir -p /opt/amnezia/awg
  priv=$(docker exec amnezia-awg2 awg genkey)
  pub=$(printf '%s\n' "$priv" | docker exec -i amnezia-awg2 awg pubkey)
  psk=$(docker exec amnezia-awg2 awg genpsk)
  if [ -z "$priv" ] || [ -z "$pub" ] || [ -z "$psk" ]; then die "не удалось сгенерировать ключи AmneziaWG"; fi
  printf '%s\n' "$priv" | docker exec -i amnezia-awg2 sh -c 'cat > /opt/amnezia/awg/wireguard_server_private_key.key'
  printf '%s\n' "$pub"  | docker exec -i amnezia-awg2 sh -c 'cat > /opt/amnezia/awg/wireguard_server_public_key.key'
  printf '%s\n' "$psk"  | docker exec -i amnezia-awg2 sh -c 'cat > /opt/amnezia/awg/wireguard_psk.key'
  h1=$(( (RANDOM << 15 | RANDOM) % 2000000000 + 5 )); h2=$(( (RANDOM << 15 | RANDOM) % 2000000000 + 5 ))
  h3=$(( (RANDOM << 15 | RANDOM) % 2000000000 + 5 )); h4=$(( (RANDOM << 15 | RANDOM) % 2000000000 + 5 ))
  s1=$(( RANDOM % 100 + 15 )); s2=$(( RANDOM % 100 + 15 ))
  docker exec -i amnezia-awg2 sh -c 'cat > /opt/amnezia/awg/awg0.conf' <<EOF
[Interface]
PrivateKey = $priv
Address = $subnet_ip/$cidr
ListenPort = $port
Jc = 4
Jmin = 40
Jmax = 70
S1 = $s1
S2 = $s2
H1 = $h1
H2 = $h2
H3 = $h3
H4 = $h4
EOF
  printf '[]\n' | docker exec -i amnezia-awg2 sh -c 'cat > /opt/amnezia/awg/clientsTable'

  # Стартовый скрипт контейнера: поднять awg0 и настроить NAT (как у приложения Amnezia)
  docker exec -i amnezia-awg2 sh -c 'cat > /opt/amnezia/start.sh' <<EOF
#!/bin/bash
awg-quick down /opt/amnezia/awg/awg0.conf 2>/dev/null
[ -f /opt/amnezia/awg/awg0.conf ] && awg-quick up /opt/amnezia/awg/awg0.conf
iptables -A INPUT -i awg0 -j ACCEPT
iptables -A FORWARD -i awg0 -j ACCEPT
iptables -A FORWARD -m state --state ESTABLISHED,RELATED -j ACCEPT
iptables -t nat -A POSTROUTING -s $subnet_ip/$cidr -o eth0 -j MASQUERADE
iptables -t nat -A POSTROUTING -s $subnet_ip/$cidr -o eth1 -j MASQUERADE 2>/dev/null || true
tail -f /dev/null
EOF
  docker exec amnezia-awg2 chmod +x /opt/amnezia/start.sh
  docker restart amnezia-awg2 >/dev/null
  sleep 3
  if docker exec amnezia-awg2 awg show awg0 >/dev/null 2>&1; then
    ok "AmneziaWG установлен: контейнер amnezia-awg2, порт $port/udp"
  else
    warn "контейнер создан, но интерфейс awg0 не поднялся сразу — проверьте: docker logs amnezia-awg2"
  fi
  AWG_PORT=$port
}

# ---------------------------------------------------------------------
detect() {
  say "Проверка сервера"
  [ "$(id -u)" = 0 ] || die "Запустите от root (sudo -i)"
  command -v apt-get >/dev/null || die "Поддерживаются только Ubuntu/Debian"
  if ! command -v docker >/dev/null; then
    [ "$NO_AWG_INSTALL" = 1 ] && die "Docker не найден. Установите AmneziaWG через приложение Amnezia или запустите без --no-install-awg."
    install_awg
  fi
  AWG_CONTAINER=$(docker ps --format '{{.Names}}' | grep -E '^amnezia-awg' | head -n1 || true)
  if [ -z "$AWG_CONTAINER" ]; then
    [ "$NO_AWG_INSTALL" = 1 ] && die "Не найден работающий контейнер AmneziaWG. Установите его через приложение Amnezia или запустите без --no-install-awg."
    install_awg
    AWG_CONTAINER=$(docker ps --format '{{.Names}}' | grep -E '^amnezia-awg' | head -n1 || true)
  fi
  [ -n "$AWG_CONTAINER" ] || die "AmneziaWG не поднялся. Логи: docker logs amnezia-awg2"
  AWG_CONF=$(docker exec "$AWG_CONTAINER" sh -c 'ls /opt/amnezia/awg/*.conf 2>/dev/null' | head -n1 || true)
  [ -n "$AWG_CONF" ] || die "В контейнере $AWG_CONTAINER нет конфига /opt/amnezia/awg/*.conf"
  AWG_DIR=$(dirname "$AWG_CONF")
  AWG_IF=$(basename "$AWG_CONF" .conf)
  AWG_PORT=$(docker exec "$AWG_CONTAINER" cat "$AWG_CONF" | awk -F'=' '/^[[:space:]]*ListenPort/ {gsub(/[[:space:]]/, "", $2); print $2; exit}' || true)
  local subnet
  subnet=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' amnezia-dns-net 2>/dev/null || true)
  [ "$subnet" = "172.29.172.0/24" ] || die "Сеть Docker amnezia-dns-net не найдена или нестандартная (${subnet:-нет}). Её создаёт приложение Amnezia."
  WAN=$(ip -4 route show default | awk '{print $5; exit}')
  [ -n "$WAN" ] || die "Не найден внешний сетевой интерфейс"
  ok "AmneziaWG: контейнер $AWG_CONTAINER, интерфейс $AWG_IF, порт ${AWG_PORT:-?}/udp"
  ok "Внешний интерфейс: $WAN"
}

save_options() {
  put "$OPTIONS_FILE" 644 <<EOF
# Amnezia Server Kit: параметры установки. Повторный запуск установщика их учитывает,
# бот меняет RU_BLOCK и RU_DNS, когда вы переключаете блокировку в его меню.
KIT_VERSION=$KIT_VERSION
RU_BLOCK=$RU_BLOCK
RU_DNS=$RU_DNS
ADGUARD=$ADGUARD
AUTO_REBOOT=$AUTO_REBOOT
BOT=$BOT
NO_AWG_INSTALL=$NO_AWG_INSTALL
EOF
}

install_packages() {
  say "Установка пакетов (может занять несколько минут)"
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o DPkg::Lock::Timeout=1800 update -q >/dev/null
  apt-get -o DPkg::Lock::Timeout=1800 install -y -q ipset curl ufw fail2ban unattended-upgrades \
    qrencode python3 iproute2 util-linux openssh-client sshpass >/tmp/vpnkit-apt.log 2>&1 \
    || { tail -15 /tmp/vpnkit-apt.log; die "Не удалось установить пакеты"; }
  ok "ipset, ufw, fail2ban, unattended-upgrades, qrencode, ssh/sshpass"
}

setup_bbr() {
  say "BBR (ускорение TCP)"
  echo tcp_bbr > /etc/modules-load.d/bbr.conf
  modprobe tcp_bbr 2>/dev/null || true
  put /etc/sysctl.d/99-bbr.conf 644 <<'EOF'
# BBR congestion control (fq qdisc)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl -q -p /etc/sysctl.d/99-bbr.conf || warn "не удалось применить BBR сейчас — применится после перезагрузки"
  tc qdisc replace dev "$WAN" root fq 2>/dev/null || true
  ok "TCP: $(sysctl -n net.ipv4.tcp_congestion_control)"
}

setup_updates() {
  say "Автоматические обновления безопасности"
  put /etc/apt/apt.conf.d/20auto-upgrades 644 <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
  local reboot=false; [ "$AUTO_REBOOT" = 1 ] && reboot=true
  put /etc/apt/apt.conf.d/52unattended-upgrades-local 644 <<EOF
// Amnezia Server Kit: перезагрузка, если обновление ядра/библиотек её требует — ночью
Unattended-Upgrade::Automatic-Reboot "$reboot";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
  systemctl enable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true
  if [ "$AUTO_REBOOT" = 1 ]; then ok "включены, перезагрузка при необходимости — в 04:00"; else ok "включены, без автоперезагрузки"; fi
}

setup_ru_block() {
  say "Блокировка российских IP-адресов для клиентов VPN"
  file_block_ru_sh; file_block_ru_service; file_block_ru_timer
  systemctl daemon-reload
  if [ "$RU_BLOCK" = 1 ]; then
    systemctl enable block-ru.service block-ru.timer >/dev/null 2>&1
    systemctl start block-ru.timer
    systemctl restart block-ru.service || warn "не удалось скачать список — повторю при следующем запуске таймера"
    ok "$(ipset list ru_v4 -t 2>/dev/null | awk '/entries/ {print $4}' || true) сетей, обновление — еженедельно"
  else
    systemctl disable --now block-ru.timer block-ru.service >/dev/null 2>&1 || true
    /usr/local/sbin/block-ru.sh stop >/dev/null 2>&1 || true
    ok "пропущено (--no-ru-block)"
  fi
}

ag_api() {   # ag_api <метод> <путь> [json]
  local pass
  pass=$(sed -n 's/^Password: //p' /root/adguard-admin.txt)
  curl -fsS -o /dev/null -u "admin:$pass" -X "$1" "http://$AG_IP$2" -H 'Content-Type: application/json' ${3:+-d "$3"}
}

setup_adguard() {
  say "AdGuard Home (свой DNS для клиентов VPN)"
  if [ "$ADGUARD" != 1 ]; then ok "пропущено (--no-adguard)"; return 0; fi
  if docker inspect adguardhome >/dev/null 2>&1; then
    docker start adguardhome >/dev/null 2>&1 || true
    ok "уже установлен — настройки не трогаю"
    return 0
  fi
  docker pull -q adguard/adguardhome:latest >/dev/null
  mkdir -p /opt/adguardhome/work /opt/adguardhome/conf
  docker run -d --name adguardhome --restart unless-stopped \
    --network amnezia-dns-net --ip "$AG_IP" --memory 300m \
    -v /opt/adguardhome/work:/opt/adguardhome/work \
    -v /opt/adguardhome/conf:/opt/adguardhome/conf \
    adguard/adguardhome:latest >/dev/null
  # восстановленный из бэкапа AdGuard уже настроен — не трогаем конфигурацию
  if [ -f /opt/adguardhome/conf/AdGuardHome.yaml ] && [ -f /root/adguard-admin.txt ]; then
    for _ in $(seq 1 60); do curl -fs -o /dev/null -u "admin:$(sed -n 's/^Password: //p' /root/adguard-admin.txt)" "http://$AG_IP/control/status" && break; sleep 1; done
    ok "восстановлен из бэкапа — настройки и пароль сохранены"
    return 0
  fi
  local pass
  for _ in $(seq 1 60); do curl -fs -o /dev/null "http://$AG_IP:3000/control/install/get_addresses" && break; sleep 1; done
  pass=$(python3 -c 'import secrets, string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(20)))')
  (umask 077; printf 'AdGuard Home\nURL (только через VPN): http://%s\nLogin: admin\nPassword: %s\n' "$AG_IP" "$pass" > /root/adguard-admin.txt)
  curl -fsS -o /dev/null -X POST "http://$AG_IP:3000/control/install/configure" -H 'Content-Type: application/json' \
    -d "{\"web\":{\"ip\":\"0.0.0.0\",\"port\":80},\"dns\":{\"ip\":\"0.0.0.0\",\"port\":53},\"username\":\"admin\",\"password\":\"$pass\"}"
  for _ in $(seq 1 60); do curl -fs -o /dev/null -u "admin:$pass" "http://$AG_IP/control/status" && break; sleep 1; done
  # DNS-over-HTTPS наружу; без лимита запросов (все клиенты VPN могут прийти с одного адреса)
  ag_api POST /control/dns_config '{"upstream_dns":["https://dns.cloudflare.com/dns-query","https://dns.quad9.net/dns-query"],"bootstrap_dns":["1.1.1.1","9.9.9.9"],"fallback_dns":["1.1.1.1","9.9.9.9"],"upstream_mode":"parallel","ratelimit":0,"cache_size":8388608,"cache_optimistic":true,"dnssec_enabled":true}'
  ag_api PUT /control/querylog/config/update '{"enabled":true,"interval":86400000,"anonymize_client_ip":false,"ignored":[]}'
  ag_api PUT /control/stats/config/update '{"enabled":true,"interval":604800000,"ignored":[]}'
  if [ "$RU_DNS" = 1 ]; then
    ag_api POST /control/filtering/set_rules '{"rules":["! Российские доменные зоны (дополнение к блокировке по IP)","||ru^","||xn--p1ai^","||su^"]}'
  fi
  ok "установлен: http://$AG_IP (открывается только через VPN), логин и пароль — в /root/adguard-admin.txt"
}

setup_vpn_net() {
  say "Правила для клиентов VPN (SMTP, DNS → AdGuard, статистика по клиентам)"
  mkdir -p /var/lib/vpn-bot && chmod 700 /var/lib/vpn-bot
  file_adguard_sync_clients; file_vpn_net_sh; file_vpn_net_service; file_vpn_net_timer
  systemctl daemon-reload
  systemctl enable vpn-net.service vpn-net.timer >/dev/null 2>&1
  systemctl start vpn-net.timer
  /usr/local/sbin/vpn-net.sh >/dev/null || true
  ok "исходящий порт 25 закрыт, DNS клиентов идёт в AdGuard, правила проверяются каждую минуту"
}

setup_ufw() {
  say "Межсетевой экран (входящие)"
  local ports p
  ports=$( { echo "${SSH_CONNECTION:-}" | awk '{print $4}'
             sshd -T 2>/dev/null | awk '$1 == "port" {print $2}'
             ss -tlnpH 2>/dev/null | awk '/"sshd"/ {n = split($4, a, ":"); print a[n]}'
           } | grep -E '^[0-9]+$' | sort -un || true)
  [ -n "$ports" ] || ports=22
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  for p in $ports; do ufw allow "$p/tcp" comment 'SSH' >/dev/null; done
  if [ -n "${AWG_PORT:-}" ]; then ufw allow "$AWG_PORT/udp" comment 'AmneziaWG' >/dev/null; fi
  ufw deny out 25/tcp comment 'no SMTP' >/dev/null
  sed -i 's/^\(-A ufw-before-input -p icmp --icmp-type echo-request -j\) ACCEPT/\1 DROP/' /etc/ufw/before.rules
  ufw --force enable >/dev/null
  iptables -D INPUT -p icmp -m icmp --icmp-type 8 -j DROP 2>/dev/null || true
  ok "открыты: SSH ($(printf '%s\n' "$ports" | paste -sd, -)/tcp), AmneziaWG (${AWG_PORT:-?}/udp); ping скрыт"
  ok "новые протоколы, добавленные через приложение Amnezia, будут работать без настройки (Docker)"
}

setup_fail2ban() {
  say "fail2ban (защита SSH от перебора пароля)"
  put /etc/fail2ban/jail.d/sshd-local.conf 644 <<'EOF'
[sshd]
enabled  = true
backend  = systemd
maxretry = 5
findtime = 10m
bantime  = 1h
EOF
  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban
  ok "5 неудачных попыток входа → блокировка IP на 1 час"
}

setup_bot() {
  say "Telegram-бот для управления сервером"
  if [ "$BOT" != 1 ]; then ok "пропущено (--no-bot)"; return 0; fi
  mkdir -p /opt/vpn-bot /etc/vpn-bot /var/lib/vpn-bot/clients
  chmod 700 /etc/vpn-bot /var/lib/vpn-bot /var/lib/vpn-bot/clients
  file_bot_py; file_vpn_bot_service; file_vpn_bot_token
  python3 -m py_compile /opt/vpn-bot/bot.py
  AWG_CONTAINER="$AWG_CONTAINER" AWG_DIR="$AWG_DIR" AWG_IF="$AWG_IF" python3 - <<'PY'
import json, os, secrets
p = "/etc/vpn-bot/config.json"
c = json.load(open(p)) if os.path.exists(p) else {}
c.setdefault("token", "")
c.setdefault("admins", [])
c.setdefault("setup_code", secrets.token_hex(4))
c.update(awg_container=os.environ["AWG_CONTAINER"], awg_dir=os.environ["AWG_DIR"], awg_if=os.environ["AWG_IF"])
tmp = p + ".tmp"
json.dump(c, open(tmp, "w"), indent=2, ensure_ascii=False)
os.chmod(tmp, 0o600)
os.replace(tmp, p)
PY
  systemctl daemon-reload
  if [ -n "$TOKEN" ]; then
    /usr/local/sbin/vpn-bot-token "$TOKEN" >/dev/null || die "Telegram не принял токен бота"
  elif python3 -c 'import json, sys; sys.exit(0 if json.load(open("/etc/vpn-bot/config.json"))["token"] else 1)'; then
    systemctl enable vpn-bot.service >/dev/null 2>&1
    systemctl restart vpn-bot.service
  fi
  if systemctl is-active -q vpn-bot.service; then ok "бот запущен"; else warn "бот установлен, но не запущен — нужен токен (см. ниже)"; fi
}

selftest() {
  say "Проверка"
  sleep 3
  if docker exec "$AWG_CONTAINER" nc -z -w 5 google.com 443 2>/dev/null; then ok "google.com открывается из VPN"
  else warn "google.com не открывается из VPN — проверьте сеть сервера"; fi
  if [ "$RU_BLOCK" = 1 ]; then
    if docker exec "$AWG_CONTAINER" nc -z -w 5 ya.ru 443 2>/dev/null; then warn "ya.ru открывается из VPN — блокировка RU не сработала"
    else ok "ya.ru заблокирован для клиентов VPN"; fi
  fi
  if [ "$ADGUARD" = 1 ]; then
    if docker exec "$AWG_CONTAINER" iptables -t nat -S PREROUTING 2>/dev/null | grep -q "$AG_IP"; then ok "DNS клиентов перенаправлен в AdGuard"
    else warn "DNS-перенаправление ещё не включено (проверьте через минуту: vpn-net.sh)"; fi
  fi
  for u in ufw fail2ban unattended-upgrades vpn-net.timer; do
    if systemctl is-active -q "$u"; then ok "$u работает"; else warn "$u не работает"; fi
  done
}

summary() {
  say "Готово (Amnezia Server Kit $KIT_VERSION)"
  if [ "$BOT" = 1 ]; then
    local tok adm code
    tok=$(python3 -c 'import json; print("1" if json.load(open("/etc/vpn-bot/config.json"))["token"] else "")')
    adm=$(python3 -c 'import json; print(len(json.load(open("/etc/vpn-bot/config.json"))["admins"]))')
    code=$(python3 -c 'import json; print(json.load(open("/etc/vpn-bot/config.json"))["setup_code"])')
    if [ -z "$tok" ]; then
      echo
      echo "  Бот ждёт токен. В Telegram: @BotFather → /newbot → скопируйте токен и выполните:"
      echo "      vpn-bot-token <токен>"
      echo "  Для каждого сервера нужен свой бот (один токен нельзя запустить на двух серверах)."
    fi
    if [ "$adm" = 0 ]; then
      echo
      echo "  Чтобы стать администратором бота, отправьте ему:   /start $code"
    fi
  fi
  if [ "$ADGUARD" = 1 ] && [ -f /root/adguard-admin.txt ]; then
    echo
    echo "  Веб-панель AdGuard (только при включённом VPN): http://$AG_IP"
    echo "  Логин и пароль: cat /root/adguard-admin.txt   (также показываются в боте)"
  fi
  echo
}

uninstall() {
  [ "$(id -u)" = 0 ] || die "Запустите от root (sudo -i)"
  say "Удаление Amnezia Server Kit"
  cat <<'EOF'
   Будут удалены: Telegram-бот, AdGuard Home (с настройками и статистикой), блокировка RU,
   правила для клиентов VPN (SMTP, DNS → AdGuard, детский режим, отключённые клиенты).
   Останутся: AmneziaWG и все клиенты (в том числе созданные ботом), ufw, fail2ban,
   автообновления и BBR. Контейнер VPN перезапустится, клиенты переподключатся за ~10 секунд.
EOF
  local nblocked
  nblocked=$(python3 -c 'import json; print(len(json.load(open("/etc/vpn-bot/config.json")).get("blocked", [])))' 2>/dev/null || echo 0)
  if [ "${nblocked:-0}" -gt 0 ]; then
    warn "клиентов, отключённых в боте: $nblocked — после удаления они снова получат доступ."
    warn "Если это не нужно, сначала удалите их в боте или в приложении Amnezia."
  fi
  if [ "$YES" != 1 ]; then
    local ans=""
    { read -r -p "   Удалить? [y/N] " ans </dev/tty; } 2>/dev/null || true
    case "$ans" in
      y|Y|yes|д|Д|да|Да) ;;
      *) echo "   Отменено. Без вопросов: bash install-vpn-kit.sh --uninstall --yes"; exit 0 ;;
    esac
  fi

  systemctl disable --now vpn-bot.service vpn-net.timer vpn-net.service block-ru.timer block-ru.service >/dev/null 2>&1 || true
  if [ -x /usr/local/sbin/block-ru.sh ]; then /usr/local/sbin/block-ru.sh stop >/dev/null 2>&1 || true; fi
  ok "сервисы остановлены, блокировка RU снята"

  local wan chain bridge net c
  wan=$(ip -4 route show default | awk '{print $5; exit}')
  if iptables -n -L DOCKER-USER >/dev/null 2>&1; then chain=DOCKER-USER; else chain=FORWARD; fi
  if [ -n "$wan" ]; then
    while iptables -D "$chain" -o "$wan" -p tcp --dport 25 -j REJECT --reject-with tcp-reset 2>/dev/null; do :; done
  fi
  bridge=$(docker network inspect -f '{{index .Options "com.docker.network.bridge.name"}}' amnezia-dns-net 2>/dev/null || true)
  [ -n "$bridge" ] || bridge=amn0
  for net in $(ip -4 route show dev "$bridge" 2>/dev/null | awk '/ via / {print $1}'); do
    ip route del "$net" dev "$bridge" 2>/dev/null || true
  done
  docker rm -f adguardhome >/dev/null 2>&1 || true
  ok "AdGuard Home удалён, правила SMTP и маршруты сняты"

  rm -rf /opt/vpn-bot /etc/vpn-bot /var/lib/vpn-bot /var/lib/block-ru /opt/adguardhome /etc/vpn-kit \
         /root/adguard-admin.txt /run/adguard-sync.lock \
         /usr/local/sbin/{block-ru.sh,vpn-net.sh,adguard-sync-clients,vpn-bot-token} \
         /etc/systemd/system/{vpn-bot.service,vpn-net.service,vpn-net.timer,block-ru.service,block-ru.timer}
  systemctl daemon-reload
  ok "файлы удалены"

  # Правила внутри контейнеров VPN (DNS → AdGuard, детский режим, отключённые) сбрасываются перезапуском.
  # Без этого DNS клиентов уходил бы на удалённый AdGuard.
  for c in $(docker ps --format '{{.Names}}' | grep '^amnezia-' | grep -v '^amnezia-dns' || true); do
    docker restart "$c" >/dev/null && ok "перезапущен $c"
  done
  say "Amnezia Server Kit удалён"
  echo "   ufw, fail2ban, автообновления и BBR остались. Отключить межсетевой экран: ufw disable"
  echo
}

restore() {
  say "Восстановление из бэкапа"
  [ "$(id -u)" = 0 ] || die "Запустите от root (sudo -i)"
  [ -f "$RESTORE" ] || die "Файл бэкапа не найден: $RESTORE"
  command -v openssl >/dev/null || { apt-get update -q >/dev/null 2>&1; apt-get install -y -q openssl >/dev/null 2>&1; }
  command -v openssl >/dev/null || die "Не найден openssl для расшифровки"
  local pass="$RESTORE_PASS"
  if [ -z "$pass" ]; then
    printf '   Пароль бэкапа (его показал бот при первом бэкапе): '
    read -rs pass </dev/tty 2>/dev/null || die "Пароль не задан. Повторите с --pass <пароль>"
    echo
  fi
  [ -n "$pass" ] || die "Пустой пароль"
  # проверяем пароль и распаковываем во временную папку, затем переносим в /
  local tmp; tmp=$(mktemp -d)
  if ! VPNKIT_P="$pass" openssl enc -d -aes-256-cbc -pbkdf2 -pass env:VPNKIT_P -in "$RESTORE" 2>/dev/null \
       | tar xzf - -C "$tmp" 2>/dev/null; then
    rm -rf "$tmp"; die "Не удалось расшифровать — неверный пароль или повреждённый файл"
  fi
  [ -d "$tmp/etc/vpn-bot" ] || { rm -rf "$tmp"; die "В архиве нет данных бота — это не бэкап Amnezia Server Kit"; }
  cp -a "$tmp/." / 2>/dev/null || true
  rm -rf "$tmp"
  ok "файлы бэкапа восстановлены (клиенты, ключи, настройки AdGuard и бота)"
  # восстановленные параметры установки учитываем дальше
  if [ -r "$OPTIONS_FILE" ]; then
    local k v
    while IFS='=' read -r k v; do
      case "$k" in RU_BLOCK|RU_DNS|ADGUARD|AUTO_REBOOT|BOT) [[ "$v" =~ ^[01]$ ]] && printf -v "$k" '%s' "$v" ;; esac
    done < "$OPTIONS_FILE"
  fi
}

if [ "$UNINSTALL" = 1 ]; then
  uninstall
  exit 0
fi

if [ -n "$RESTORE" ]; then
  restore
fi

detect
install_packages
setup_bbr
setup_updates
setup_ru_block
setup_adguard
setup_vpn_net
setup_ufw
setup_fail2ban
setup_bot
selftest
save_options
summary
