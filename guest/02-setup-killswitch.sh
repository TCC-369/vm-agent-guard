#!/usr/bin/env bash
set -euo pipefail

SLOT=''
PROXY_MODE='socks5'
HOST_VMNET_IP="${HOST_VMNET_IP:-}"
PROXY_PORT="${PROXY_PORT:-}"
CODEX_PORT="${CODEX_PORT:-}"

usage() {
  echo "usage: $0 <1-5> [--proxy=mihomo-pipe|socks5|none] [--host-ip=IP] [--proxy-port=PORT] [--codex-port=PORT]" >&2
}

for arg in "$@"; do
  case "$arg" in
    --proxy=socks5|--proxy=none) PROXY_MODE="${arg#*=}" ;;
    --proxy=mihomo-pipe) PROXY_MODE='socks5' ;;
    --host-ip=*) HOST_VMNET_IP="${arg#*=}" ;;
    --proxy-port=*) PROXY_PORT="${arg#*=}" ;;
    --codex-port=*) CODEX_PORT="${arg#*=}" ;;
    [1-5]) SLOT="$arg" ;;
    *) usage; exit 2 ;;
  esac
done
if [[ -z "$SLOT" ]]; then echo 'slot is required' >&2; usage; exit 2; fi

valid_ipv4() {
  local ip="$1" part
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  IFS=. read -r -a parts <<< "$ip"
  for part in "${parts[@]}"; do (( part <= 255 )) || return 1; done
}
valid_port() {
  [[ "$1" =~ ^[0-9]+$ ]] && (( 1 <= 10#$1 && 10#$1 <= 65535 ))
}

if ! valid_ipv4 "$HOST_VMNET_IP"; then
  echo 'a valid --host-ip (or HOST_VMNET_IP) is required.' >&2
  exit 2
fi
if [[ "$PROXY_MODE" == 'socks5' ]] && ! valid_port "$PROXY_PORT"; then
  echo 'socks5 mode requires a valid --proxy-port (or PROXY_PORT).' >&2
  exit 2
fi
if [[ -n "$CODEX_PORT" ]] && ! valid_port "$CODEX_PORT"; then
  echo 'codex port must be numeric in the range 1-65535.' >&2
  exit 2
fi

IFACE=$(ip -o -4 route show to default | awk '$5 != "tun0" { print $5; exit }')
if [[ -z "$IFACE" ]]; then echo 'default interface not found' >&2; exit 1; fi

ufw --force reset
ufw default deny incoming
ufw default deny outgoing
ufw allow in on "$IFACE" from "$HOST_VMNET_IP" to any port 22 proto tcp
ufw allow out on "$IFACE" to "$HOST_VMNET_IP" port 22 proto tcp
if [[ -n "$CODEX_PORT" ]]; then
  ufw allow out on "$IFACE" to "$HOST_VMNET_IP" port "$CODEX_PORT" proto tcp
fi
if [[ "$PROXY_MODE" == 'socks5' ]]; then
  install -d -m 755 /etc/sing-box
  cat > /etc/sing-box/config.json <<EOF
{"inbounds":[{"type":"tun","tag":"tun-in","interface_name":"tun0","address":["172.31.0.1/30"],"auto_route":true,"strict_route":true}],"outbounds":[{"type":"socks","tag":"host-proxy","server":"$HOST_VMNET_IP","server_port":$PROXY_PORT},{"type":"direct","tag":"direct"}],"route":{"final":"host-proxy"}}
EOF
  sing-box check -c /etc/sing-box/config.json
  systemctl enable --now sing-box
  ufw allow out on "$IFACE" to "$HOST_VMNET_IP" port "$PROXY_PORT" proto tcp
  ufw allow in on tun0
  ufw allow out on tun0
else
  systemctl disable --now sing-box 2>/dev/null || true
fi
ufw --force enable
sleep 2
echo "killswitch ready in $PROXY_MODE mode"
curl -s --max-time 8 https://api.ipify.org && echo "" || echo "(pending reboot DNS switch)"
