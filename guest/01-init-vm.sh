#!/usr/bin/env bash
set -euo pipefail

SLOT=''
DEFER_IP=0
for arg in "$@"; do
  case "$arg" in
    --defer-ip) DEFER_IP=1 ;;
    [1-5]) SLOT="$arg" ;;
    *) echo "usage: $0 <1-5> [--defer-ip]" >&2; exit 2 ;;
  esac
done
if [[ -z "$SLOT" ]]; then echo 'slot is required' >&2; exit 2; fi
DEV_USER="${DEV_USER:-dev}"
if ! id "$DEV_USER" >/dev/null 2>&1; then useradd --create-home --shell /bin/bash "$DEV_USER"; fi
install -d -m 700 -o "$DEV_USER" -g "$DEV_USER" "/home/$DEV_USER/.ssh"
ssh-keygen -A
systemctl enable ssh
if (( DEFER_IP == 0 )); then
  echo 'Static address configuration is operator-specific. Configure the VMnet address before the next step.'
else
  echo 'IP configuration deferred as requested.'
fi
echo 'Host key fingerprints were regenerated. If id_ed25519_relay is pre-installed by bootstrap-vm.ps1, no per-slot administrators_authorized_keys edit is needed.'
