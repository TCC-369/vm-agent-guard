#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y open-vm-tools open-vm-tools-desktop git ufw openssh-server curl ca-certificates python3 nodejs npm
if command -v snap >/dev/null 2>&1; then snap install chromium || true; fi
if command -v sing-box >/dev/null 2>&1; then exit 0; fi
echo 'Install sing-box from the distribution package or an operator-approved repository before enabling proxy mode.'
