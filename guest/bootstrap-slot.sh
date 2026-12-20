#!/usr/bin/env bash
set -euo pipefail

SLOT=''
FULL_NOPASSWD="${FULL_NOPASSWD:-0}"
HOST_VMNET_IP="${HOST_VMNET_IP:-}"
PROXY_PORT="${PROXY_PORT:-}"
CODEX_PORT="${CODEX_PORT:-}"
PROXY_MODE="${PROXY_MODE:-socks5}"
FRONTEND_MODE="${FRONTEND_MODE:-t3code}"
for arg in "$@"; do
  case "$arg" in
    [1-5]) SLOT="$arg" ;;
    --full-nopasswd) FULL_NOPASSWD=1 ;;
    --host-ip=*) HOST_VMNET_IP="${arg#*=}" ;;
    --proxy-port=*) PROXY_PORT="${arg#*=}" ;;
    --codex-port=*) CODEX_PORT="${arg#*=}" ;;
    --proxy=socks5|--proxy=mihomo-pipe|--proxy=none) PROXY_MODE="${arg#*=}" ;;
    --frontend-mode=*) FRONTEND_MODE="${arg#*=}" ;;
    *) echo "usage: $0 <1-5> [--full-nopasswd] [--host-ip=IP] [--proxy-port=PORT] [--codex-port=PORT] [--proxy=mihomo-pipe|socks5|none] [--frontend-mode=MODE]" >&2; exit 2 ;;
  esac
done
if [[ -z "$SLOT" ]]; then echo 'slot is required' >&2; exit 2; fi
BOOT_DIR="$(dirname "$0")"
RUN_DIR="/tmp/agy-run"
DEV_USER="${DEV_USER:-dev}"
DEV_HOME="$(getent passwd "$DEV_USER" | cut -d: -f6)"
SUDOERS_ONCE="/etc/sudoers.d/99-agyguard-bootstrap"
SUDOERS_FULL="/etc/sudoers.d/98-agyguard-nopasswd"
RELAY_KEY="$BOOT_DIR/id_ed25519_relay"
RELAY_ENV="$BOOT_DIR/relay.env"
trap 'rm -f "$SUDOERS_ONCE"; rm -rf "$RUN_DIR"' EXIT
mkdir -p "$RUN_DIR"
cp "$BOOT_DIR"/*.sh "$RUN_DIR"/

if [[ -f "$RELAY_ENV" ]]; then
  # shellcheck disable=SC1090
  . "$RELAY_ENV"
fi
HOST_VMNET_IP="${HOST_VMNET_IP:-${RELAY_HOST_IP:-}}"
PROXY_MODE="${PROXY_MODE:-socks5}"
FRONTEND_MODE="${FRONTEND_MODE:-t3code}"

# Keep the cloud-init bootstrap grant one-time and tied to this upload path.
printf '%s\n' "$DEV_USER ALL=(ALL) NOPASSWD: /bin/bash $BOOT_DIR/bootstrap-slot.sh" > "$SUDOERS_ONCE"
chmod 440 "$SUDOERS_ONCE"
visudo -cf "$SUDOERS_ONCE" >/dev/null
if (( FULL_NOPASSWD )); then
  printf '%s\n' "$DEV_USER ALL=(ALL) NOPASSWD:ALL" > "$SUDOERS_FULL"
  chmod 440 "$SUDOERS_FULL"
  visudo -cf "$SUDOERS_FULL" >/dev/null
fi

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

RELAY_HOST_IP="${RELAY_HOST_IP:-$HOST_VMNET_IP}"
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
  ConnectTimeout 8
  ServerAliveInterval 15
  ServerAliveCountMax 2
EOF
mv "$SSH_CONFIG.tmp" "$SSH_CONFIG"
chown "$DEV_USER:$DEV_USER" "$SSH_CONFIG"
chmod 600 "$SSH_CONFIG"

# Relay helpers are available to login and non-login shells for every user.
install -m 644 -o root -g root "$RUN_DIR/relay-functions.sh" /etc/profile.d/vm-agent-relay.sh
if [[ -f "$RUN_DIR/setup-vm-relay.sh" && -f "$RUN_DIR/relay-pick" ]]; then
  su - "$DEV_USER" -c "bash '$RUN_DIR/setup-vm-relay.sh' --skip-check" || true
fi
touch "$DEV_HOME/.bashrc"
if ! grep -Fq '/etc/profile.d/vm-agent-relay.sh' "$DEV_HOME/.bashrc"; then
  printf '\n# vm-agent-guard relay helpers\n[ -r /etc/profile.d/vm-agent-relay.sh ] && . /etc/profile.d/vm-agent-relay.sh\n' >> "$DEV_HOME/.bashrc"
fi
chown "$DEV_USER:$DEV_USER" "$DEV_HOME/.bashrc"

# The relay key is never retained in the upload staging directory.
rm -rf "$BOOT_DIR"
bash -s -- "$SLOT" --defer-ip < "$RUN_DIR/01-init-vm.sh"
KILL_ARGS=("$SLOT" "--proxy=$PROXY_MODE" "--host-ip=$HOST_VMNET_IP")
if [[ -n "$PROXY_PORT" ]]; then KILL_ARGS+=("--proxy-port=$PROXY_PORT"); fi
if [[ -n "$CODEX_PORT" ]]; then KILL_ARGS+=("--codex-port=$CODEX_PORT"); fi
bash -s -- "${KILL_ARGS[@]}" < "$RUN_DIR/02-setup-killswitch.sh"
if [[ "$FRONTEND_MODE" == 't3code' ]]; then
  bash -s -- "$SLOT" < "$RUN_DIR/03-setup-t3server.sh"
else
  echo "Skipping t3-server (FRONTEND_MODE=$FRONTEND_MODE)"
fi
echo 'bootstrap complete; reboot can be scheduled by the operator'
