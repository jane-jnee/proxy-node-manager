#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
die(){ echo "ERROR: $*" >&2; exit 1; }
[[ $(id -u) == 0 ]] || die 'Run as root'
[[ ! -e /etc/sing-box/config.json && ! -e /etc/hysteria/config.yaml ]] || die 'Existing proxy configuration; refusing overwrite'
apt-get update
apt-get install -y curl openssl jq nginx ca-certificates iproute2
IP=$(curl -4fsS --max-time 15 https://api.ipify.org)
[[ $IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die 'IPv4 unavailable'
SNI=addons.mozilla.org
port(){ local p; while :; do p=$(shuf -i 20000-50000 -n1); if ! ss -H -lntu | awk '{print $5}' | grep -q ":$p$"; then echo "$p"; return; fi; done; }
VP=$(port); HP=$(port)
while [[ $VP == "$HP" ]]; do HP=$(port); done
UUID=$(cat /proc/sys/kernel/random/uuid)
PASS=$(openssl rand -hex 16)
TOKEN=$(openssl rand -hex 24)
SID=$(openssl rand -hex 8)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
curl -fsSL https://sing-box.app/install.sh -o "$TMP/sb.sh"
bash "$TMP/sb.sh"
KEYS=$(sing-box generate reality-keypair)
PRIV=$(echo "$KEYS" | awk '/PrivateKey|Private key/{print $NF}')
PUB=$(echo "$KEYS" | awk '/PublicKey|Public key/{print $NF}')
[[ -n $PRIV && -n $PUB ]] || die 'Reality key generation failed'
mkdir -p /etc/sing-box
jq -n --arg uuid "$UUID" --arg sni "$SNI" --arg key "$PRIV" --arg sid "$SID" --argjson port "$VP" '{inbounds:[{type:"vless",listen:"::",listen_port:$port,users:[{uuid:$uuid}],tls:{enabled:true,server_name:$sni,reality:{enabled:true,handshake:{server:$sni,server_port:443},private_key:$key,short_id:[$sid]}}}],outbounds:[{type:"direct"}]}' >/etc/sing-box/config.json
sing-box check -c /etc/sing-box/config.json
systemctl enable sing-box
systemctl restart sing-box
curl -fsSL https://get.hy2.sh/ -o "$TMP/hy.sh"
bash "$TMP/hy.sh"
mkdir -p /etc/hysteria
openssl req -x509 -nodes -newkey rsa:2048 -days 3650 -keyout /etc/hysteria/server.key -out /etc/hysteria/server.crt -subj "/CN=$IP" -addext "subjectAltName=IP:$IP" >/dev/null 2>&1
chown hysteria:hysteria /etc/hysteria/server.{key,crt}
chmod 640 /etc/hysteria/server.key
chmod 644 /etc/hysteria/server.crt
cat >/etc/hysteria/config.yaml <<EOF
listen: :$HP
tls:
  cert: /etc/hysteria/server.crt
  key: /etc/hysteria/server.key
auth:
  type: password
  password: $PASS
EOF
chown root:hysteria /etc/hysteria/config.yaml
chmod 640 /etc/hysteria/config.yaml
systemctl enable hysteria-server
systemctl restart hysteria-server
FP=$(openssl x509 -in /etc/hysteria/server.crt -noout -fingerprint -sha256 | cut -d= -f2)
FPURI=$(echo "$FP" | sed 's/:/%3A/g')
VLESS="vless://$UUID@$IP:$VP?encryption=none&security=reality&sni=$SNI&fp=chrome&pbk=$PUB&sid=$SID&type=tcp#VLESS-Reality"
HY2="hysteria2://$PASS@$IP:$HP/?insecure=1&pinSHA256=$FPURI#Hysteria2"
DIR="/var/www/html/$TOKEN"
install -d -m 755 "$DIR"
printf '%s\n%s\n' "$VLESS" "$HY2" | base64 -w0 >"$DIR/sub.txt"
cat >"$DIR/clash.yaml" <<EOF
mixed-port: 7890
mode: rule
proxies:
  - name: VLESS-Reality
    type: vless
    server: $IP
    port: $VP
    uuid: $UUID
    network: tcp
    tls: true
    udp: true
    servername: $SNI
    client-fingerprint: chrome
    reality-opts:
      public-key: "$PUB"
      short-id: "$SID"
  - name: Hysteria2
    type: hysteria2
    server: $IP
    port: $HP
    password: "$PASS"
    sni: "$IP"
    skip-cert-verify: true
    fingerprint: "$FP"
proxy-groups:
  - name: Proxy
    type: select
    proxies: [Auto, VLESS-Reality, Hysteria2, DIRECT]
  - name: Auto
    type: url-test
    proxies: [VLESS-Reality, Hysteria2]
    url: https://www.gstatic.com/generate_204
    interval: 600
rules:
  - GEOIP,CN,DIRECT
  - MATCH,Proxy
EOF
chmod 644 "$DIR/"*
nginx -t
systemctl enable --now nginx
if command -v ufw >/dev/null && ufw status | grep -q 'Status: active'; then
 ufw allow "$VP/tcp"
 ufw allow "$HP/udp"
 ufw allow 80/tcp
fi
for s in sing-box hysteria-server nginx; do systemctl is-active --quiet "$s"; done
curl -fsS "http://127.0.0.1/$TOKEN/sub.txt" | base64 -d >/dev/null
cat >/root/proxy-links.txt <<EOF
VLESS: $VLESS
Hysteria2: $HY2
Universal: http://$IP/$TOKEN/sub.txt
Clash: http://$IP/$TOKEN/clash.yaml
Cloud firewall: TCP $VP, UDP $HP, TCP 80
EOF
chmod 600 /root/proxy-links.txt
cat /root/proxy-links.txt
echo 'HTTP subscriptions expose credentials; configure HTTPS for production.'
