#!/bin/bash
set -euo pipefail
WORKDIR="/tmp/warp-pro"
mkdir -p "$WORKDIR"

echo "=== WARP PRO++ Smart Split-Tunnel Installer ==="

# ----------------------------
# Проверка root
# ----------------------------
if [ "$(id -u)" -ne 0 ]; then
    echo "Run as root!" >&2
    exit 1
fi

# ----------------------------
# Установка зависимостей
# ----------------------------
apt update
apt install -y curl jq iproute2 qrencode wireguard-tools dnsutils whois

# ----------------------------
# Установка WARP
# ----------------------------
if ! command -v warp-cli >/dev/null 2>&1; then
    curl -fsSL https://pkg.cloudflareclient.com/pubkey.gpg | gpg --dearmor -o /usr/share/keyrings/cloudflare-warp.gpg
    echo "deb [signed-by=/usr/share/keyrings/cloudflare-warp.gpg] https://pkg.cloudflareclient.com/ $(lsb_release -cs) main" > /etc/apt/sources.list.d/cloudflare-client.list
    apt update
    apt install -y cloudflare-warp
fi

warp-cli --accept-tos register || true
warp-cli --accept-tos set-mode warp
warp-cli --accept-tos connect
sleep 5

# ----------------------------
# Таблица маршрутизации WARP
# ----------------------------
grep -qxF "200 warp" /etc/iproute2/rt_tables || echo "200 warp" >> /etc/iproute2/rt_tables

# ----------------------------
# Скрипт авто-обновления маршрутов
# ----------------------------
cat >/usr/local/bin/warp-update-routes.sh <<'EOF'
#!/bin/bash
set -euo pipefail
TMP=/tmp/warp-routes
mkdir -p $TMP

echo "Fetching YouTube / GoogleVideo IPs..."
curl -s https://www.gstatic.com/ipranges/goog.json | jq -r '.prefixes[].ipv4Prefix' | grep -v null > $TMP/google.txt

echo "Resolving Telegram & WhatsApp..."
dig +short telegram.org | grep -Eo '^[0-9.]+$' > $TMP/telegram.txt || true
dig +short whatsapp.com | grep -Eo '^[0-9.]+$' > $TMP/whatsapp.txt || true

echo "Fetching Russian IP ranges..."
RU_ASNS=$(whois -h whois.radb.net -- '-i origin ASNN,AS,ASN' | grep -i "AS" | awk '{print $1}' | sort -u)
RU_RANGES=""
for asn in $RU_ASNS; do
  ranges=$(whois -h whois.radb.net -- "-i origin $asn" | grep -Eo '([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]+')
  RU_RANGES="$RU_RANGES $ranges"
done
echo $RU_RANGES > $TMP/ru.txt

echo "Flushing old routes..."
ip route flush table warp || true

WARP_IF="CloudflareWARP"

echo "Adding WARP routes..."
for file in $TMP/google.txt $TMP/telegram.txt $TMP/whatsapp.txt; do
  while read ip; do
    ip route add $ip dev $WARP_IF table warp 2>/dev/null || true
  done < $file
done

echo "Excluding Russian IPs..."
DEFAULT_GW=$(ip route | grep default | awk '{print $3}')
for ip in $RU_RANGES; do
  ip route add $ip via $DEFAULT_GW table main 2>/dev/null || true
done

echo "Policy routing..."
ip rule add fwmark 0x1 table warp 2>/dev/null || true

echo "Routes updated."
EOF

chmod +x /usr/local/bin/warp-update-routes.sh
/usr/local/bin/warp-update-routes.sh

# ----------------------------
# iptables маркировка пакетов
# ----------------------------
cat >/usr/local/bin/warp-iptables.sh <<'EOF'
#!/bin/bash
iptables -t mangle -F

# YouTube / GoogleVideo
iptables -t mangle -A OUTPUT -p tcp -m string --string "youtube" --algo bm -j MARK --set-mark 1
iptables -t mangle -A OUTPUT -p tcp -m string --string "googlevideo" --algo bm -j MARK --set-mark 1

# Telegram
iptables -t mangle -A OUTPUT -p tcp -m string --string "telegram" --algo bm -j MARK --set-mark 1

# WhatsApp
iptables -t mangle -A OUTPUT -p tcp -m string --string "whatsapp" --algo bm -j MARK --set-mark 1
EOF

chmod +x /usr/local/bin/warp-iptables.sh
/usr/local/bin/warp-iptables.sh

# ----------------------------
# Systemd таймер на авто-обновление
# ----------------------------
cat >/etc/systemd/system/warp-route-update.service <<EOF
[Unit]
Description=WARP route update

[Service]
Type=oneshot
ExecStart=/usr/local/bin/warp-update-routes.sh
EOF

cat >/etc/systemd/system/warp-route-update.timer <<EOF
[Unit]
Description=Run WARP route update every 6h

[Timer]
OnBootSec=5min
OnUnitActiveSec=6h
Unit=warp-route-update.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable warp-route-update.timer
systemctl start warp-route-update.timer

# ----------------------------
# Генерация WireGuard клиента + QR-код
# ----------------------------
CLIENT_CONF=/tmp/warp-client.conf
warp-cli generate-wireguard-config > "$CLIENT_CONF" 2>/dev/null || echo "# Config generation failed, check warp-cli"

if command -v qrencode >/dev/null 2>&1 && [ -s "$CLIENT_CONF" ]; then
    echo "QR code for WARP client:"
    qrencode -t ANSIUTF8 < "$CLIENT_CONF"
    echo "WireGuard config saved at $CLIENT_CONF"
else
    echo "Install qrencode to see QR code or check warp-cli output"
fi

echo "=== WARP PRO++ Smart Split-Tunnel setup completed! ==="
