#!/usr/bin/env bash
set -euo pipefail

SLOT=''
PROXY_MODE='socks5'
for arg in "$@"; do
  case "$arg" in
    --proxy=socks5|--proxy=none) PROXY_MODE="${arg#*=}" ;;
    [1-5]) SLOT="$arg" ;;
    *) echo "usage: $0 <1-5> --proxy=socks5|--proxy=none" >&2; exit 2 ;;
  esac
done
if [[ -z "$SLOT" ]]; then echo 'slot is required' >&2; exit 2; fi
IFACE=$(ip -o -4 route show to default | awk '$5 != "tun0" { print $5; exit }')
if [[ -z "$IFACE" ]]; then echo 'default interface not found' >&2; exit 1; fi

ufw --force reset
ufw default deny incoming
ufw default deny outgoing
ufw allow in on "$IFACE" to any port 22 proto tcp
if [[ "$PROXY_MODE" == 'socks5' ]]; then
  install -d -m 755 /etc/sing-box
  cat > /etc/sing-box/config.json <<EOF
{"inbounds":[{"type":"tun","tag":"tun-in","interface_name":"tun0","address":["172.31.0.1/30"],"auto_route":true,"strict_route":true}],"outbounds":[{"type":"socks","tag":"host-proxy","server":"<VMNET_HOST_IP>","server_port":<PROXY_PORT>},{"type":"direct","tag":"direct"}],"route":{"final":"host-proxy"}}
EOF
  sing-box check -c /etc/sing-box/config.json
  systemctl enable --now sing-box
  ufw allow in on tun0
  ufw allow out on tun0
else
  systemctl disable --now sing-box 2>/dev/null || true
fi
ufw --force enable
sleep 2
echo "killswitch ready in $PROXY_MODE mode"
curl -s --max-time 8 https://api.ipify.org && echo "" || echo "(pending reboot DNS switch)"
