#!/usr/bin/env bash
set -euo pipefail

SLOT=''
PUBKEY=''
for arg in "$@"; do
  case "$arg" in
    [1-5]) SLOT="$arg" ;;
    --pubkey=*) PUBKEY="${arg#*=}" ;;
    *) echo "usage: $0 <1-5> [--pubkey=KEY]" >&2; exit 2 ;;
  esac
done
if [[ -z "$SLOT" ]]; then echo 'slot is required' >&2; exit 2; fi
DEV_USER="${DEV_USER:-dev}"
DEV_HOME=$(getent passwd "$DEV_USER" | cut -d: -f6)
DEV_UID=$(id -u "$DEV_USER")
T3_BIN=$(command -v t3 || true)
if [[ -z "$T3_BIN" ]]; then echo 't3 executable not found' >&2; exit 1; fi
loginctl enable-linger "$DEV_USER"
install -d -m 755 -o "$DEV_USER" -g "$DEV_USER" "$DEV_HOME/workdir"
install -d -m 700 -o "$DEV_USER" -g "$DEV_USER" "$DEV_HOME/.ssh"
touch "$DEV_HOME/.ssh/authorized_keys"
if [[ -n "$PUBKEY" ]] && ! grep -qxF "$PUBKEY" "$DEV_HOME/.ssh/authorized_keys"; then printf '%s\n' "$PUBKEY" >> "$DEV_HOME/.ssh/authorized_keys"; fi
cat > /etc/systemd/system/t3-server.service <<EOF
[Unit]
After=network-online.target
Wants=network-online.target
[Service]
Type=simple
User=$DEV_USER
WorkingDirectory=$DEV_HOME/workdir
Environment=XDG_RUNTIME_DIR=/run/user/$DEV_UID
Environment=DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$DEV_UID/bus
Environment=AGY_ACP_FORCE_FILE_STORAGE=1
Environment=DO_NOT_TRACK=1
ExecStart=$T3_BIN serve --host 127.0.0.1 --port 3773
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now t3-server.service
echo 'T3 server is bound to 127.0.0.1:3773'
