#!/usr/bin/env bash
set -euo pipefail

SLOT="${1:?slot is required}"
FULL_NOPASSWD=0
[[ "${2:-}" == '--full-nopasswd' ]] && FULL_NOPASSWD=1
BOOT_DIR="$(dirname "$0")"
RUN_DIR="/tmp/agy-run"
DEV_USER="${DEV_USER:-dev}"
DEV_HOME="$(getent passwd "$DEV_USER" | cut -d: -f6)"
SUDOERS_ONCE="/etc/sudoers.d/99-agyguard-bootstrap"
RELAY_KEY="$BOOT_DIR/id_ed25519_relay"
RELAY_ENV="$BOOT_DIR/relay.env"
trap 'rm -f "$SUDOERS_ONCE"; rm -rf "$RUN_DIR"' EXIT
mkdir -p "$RUN_DIR"
cp "$BOOT_DIR"/*.sh "$RUN_DIR"/

if [[ -f "$RELAY_KEY" ]]; then
  install -d -m 700 -o "$DEV_USER" -g "$DEV_USER" "$DEV_HOME/.ssh"
  install -m 600 -o "$DEV_USER" -g "$DEV_USER" "$RELAY_KEY" "$DEV_HOME/.ssh/id_ed25519_relay"
else
  install -d -m 700 -o "$DEV_USER" -g "$DEV_USER" "$DEV_HOME/.ssh"
  if [[ ! -s "$DEV_HOME/.ssh/id_ed25519_relay" ]]; then
    su - "$DEV_USER" -c "ssh-keygen -q -t ed25519 -N '' -C 'agyguard-relay-slot' -f '$DEV_HOME/.ssh/id_ed25519_relay'"
    chmod 600 "$DEV_HOME/.ssh/id_ed25519_relay"
    echo "Generated fallback relay key: $DEV_HOME/.ssh/id_ed25519_relay.pub"
  fi
fi

if [[ -f "$RELAY_ENV" ]]; then
  # shellcheck disable=SC1090
  . "$RELAY_ENV"
fi
RELAY_HOST_IP="${RELAY_HOST_IP:-<HOST_VMNET_IP>}"
RELAY_HOST_USER="${RELAY_HOST_USER:-<HOST_USER>}"
SSH_CONFIG="$DEV_HOME/.ssh/config"
touch "$SSH_CONFIG"
chown "$DEV_USER:$DEV_USER" "$SSH_CONFIG"
chmod 600 "$SSH_CONFIG"
awk '
  BEGIN { skip=0 }
  /^Host[[:space:]]+agy-relay([[:space:]]|$)/ { skip=1; next }
  skip && /^Host[[:space:]]+/ { skip=0 }
  !skip { print }
' "$SSH_CONFIG" > "$SSH_CONFIG.tmp"
cat >> "$SSH_CONFIG.tmp" <<EOF
Host agy-relay
  HostName $RELAY_HOST_IP
  User $RELAY_HOST_USER
  IdentityFile ~/.ssh/id_ed25519_relay
  IdentitiesOnly yes
EOF
mv "$SSH_CONFIG.tmp" "$SSH_CONFIG"
chown "$DEV_USER:$DEV_USER" "$SSH_CONFIG"
chmod 600 "$SSH_CONFIG"

# The relay key is never retained in the upload staging directory.
rm -rf "$BOOT_DIR"
if (( FULL_NOPASSWD )); then
  printf '%s\n' "$DEV_USER ALL=(ALL) NOPASSWD:ALL" > "$SUDOERS_ONCE"
  chmod 440 "$SUDOERS_ONCE"
fi
bash -s -- "$SLOT" --defer-ip < "$RUN_DIR/01-init-vm.sh"
bash -s -- "$SLOT" --proxy="${PROXY_MODE:-socks5}" < "$RUN_DIR/02-setup-killswitch.sh"
bash -s -- "$SLOT" < "$RUN_DIR/03-setup-t3server.sh"
bash -s < "$RUN_DIR/relay-functions.sh"
echo 'bootstrap complete; reboot can be scheduled by the operator'
