#!/usr/bin/env bash
set -euo pipefail

# One-click idempotent guest/client installer for vm-agent-guard v2.2 relay tools.
# Safe to run on any VM or remote physical Linux/macOS machine (no root required).

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
BIN_DIR="${HOME}/.local/bin"
SKILL_DIR="${HOME}/.gemini/config/skills/host-codex-relay"
REPO_DIR=""
REMOTE_URL=""
REMOTE_NAME="local-relay"
SSH_ALIAS="agy-relay"
SSH_HOST=""
SSH_USER=""
SKIP_SKILL=0
SKIP_CHECK=0

usage() {
  cat <<'USAGE'
Usage: setup-vm-relay.sh [options]
  --bin-dir DIR         Install directory for relay-* commands (default: ~/.local/bin)
  --repo-dir DIR        Optional Git repo directory to configure local-relay remote
  --remote-url URL      Optional bare Git remote URL to set on --repo-dir
  --remote-name NAME    Git remote name (default: local-relay)
  --ssh-alias NAME      SSH Host alias to configure timeouts for (default: agy-relay)
  --ssh-host HOST       Optional SSH HostName/IP to write into ~/.ssh/config
  --ssh-user USER       Optional SSH User to write into ~/.ssh/config
  --skip-skill          Do not write ~/.gemini/config/skills/host-codex-relay/SKILL.md
  --skip-check          Skip post-install relay-log all check
  -h, --help            Show this help
USAGE
}

while (($#)); do
  case "$1" in
    --bin-dir) BIN_DIR="${2:?missing --bin-dir}"; shift 2 ;;
    --repo-dir) REPO_DIR="${2:?missing --repo-dir}"; shift 2 ;;
    --remote-url) REMOTE_URL="${2:?missing --remote-url}"; shift 2 ;;
    --remote-name) REMOTE_NAME="${2:?missing --remote-name}"; shift 2 ;;
    --ssh-alias) SSH_ALIAS="${2:?missing --ssh-alias}"; shift 2 ;;
    --ssh-host) SSH_HOST="${2:?missing --ssh-host}"; shift 2 ;;
    --ssh-user) SSH_USER="${2:?missing --ssh-user}"; shift 2 ;;
    --skip-skill) SKIP_SKILL=1; shift ;;
    --skip-check) SKIP_CHECK=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

mkdir -p "$BIN_DIR"
for tool in relay-pick relay-out relay-log relay-wait relay-in relay-run relay-cancel; do
  src="$SCRIPT_DIR/$tool"
  if [[ ! -f "$src" ]]; then
    echo "[setup-vm-relay] missing source script: $src" >&2
    exit 1
  fi
  install -m 0755 "$src" "$BIN_DIR/.${tool}.tmp"
  mv -f "$BIN_DIR/.${tool}.tmp" "$BIN_DIR/$tool"
done
echo "[setup-vm-relay] installed relay-{pick,out,log,wait,in,run,cancel} -> $BIN_DIR"

# Ensure BIN_DIR is on PATH in ~/.bashrc (idempotent)
BASHRC="${HOME}/.bashrc"
touch "$BASHRC"
if ! grep -Fq "$BIN_DIR" "$BASHRC"; then
  printf '\n# vm-agent-guard relay CLI\nexport PATH="%s:$PATH"\n' "$BIN_DIR" >> "$BASHRC"
fi

# Configure non-hanging SSH timeouts for the relay alias when --ssh-host is given
if [[ -n "$SSH_HOST" ]]; then
  mkdir -p "${HOME}/.ssh"
  chmod 700 "${HOME}/.ssh"
  SSH_CFG="${HOME}/.ssh/config"
  touch "$SSH_CFG"
  chmod 600 "$SSH_CFG"
  awk -v alias="$SSH_ALIAS" '
    BEGIN { skip=0 }
    $1=="Host" && $2==alias { skip=1; next }
    skip && $1=="Host" { skip=0 }
    !skip { print }
  ' "$SSH_CFG" > "${SSH_CFG}.tmp"
  {
    printf 'Host %s\n' "$SSH_ALIAS"
    printf '  HostName %s\n' "$SSH_HOST"
    if [[ -n "$SSH_USER" ]]; then printf '  User %s\n' "$SSH_USER"; fi
    printf '  ConnectTimeout 8\n'
    printf '  ServerAliveInterval 15\n'
    printf '  ServerAliveCountMax 2\n'
    printf '  IdentitiesOnly yes\n'
  } >> "${SSH_CFG}.tmp"
  mv -f "${SSH_CFG}.tmp" "$SSH_CFG"
  chmod 600 "$SSH_CFG"
  echo "[setup-vm-relay] updated SSH alias '$SSH_ALIAS' -> $SSH_HOST"
fi

# Optionally configure repo remote and run smoke check
if [[ -n "$REPO_DIR" ]]; then
  if [[ ! -d "$REPO_DIR/.git" ]]; then
    echo "[setup-vm-relay] not a Git repository: $REPO_DIR" >&2
    exit 1
  fi
  if [[ -n "$REMOTE_URL" ]]; then
    if git -C "$REPO_DIR" remote get-url "$REMOTE_NAME" >/dev/null 2>&1; then
      git -C "$REPO_DIR" remote set-url "$REMOTE_NAME" "$REMOTE_URL"
    else
      git -C "$REPO_DIR" remote add "$REMOTE_NAME" "$REMOTE_URL"
    fi
  fi
  if (( ! SKIP_CHECK )); then
    (cd "$REPO_DIR" && PATH="$BIN_DIR:$PATH" relay-log all --remote "$REMOTE_NAME")
  fi
fi

if (( ! SKIP_SKILL )); then
  mkdir -p "$SKILL_DIR"
  cat > "$SKILL_DIR/SKILL.md" <<'SKILL'
---
name: host-codex-relay
description: >-
  VM-coordinator + Host-Codex (Magpie) dynamic-slot multi-repo relay workflow over local bare Git
  (relay/slot-1..N, atomic relay-lock/slot-1..N, and orphan-commit status bus relay-status/slot-1..N).
---
# Host Codex Relay Workflow (v2.2)

- Use `relay-log all` to inspect dynamic slots and `relay-pick` / `relay-out --slot auto` to atomically claim an `IDLE` slot.
- Write exact file paths, symbol/line ranges, and acceptance commands into `.relay/CODEX_TASK.md`. Use `Mode: resume` on line 1 to continue the slot's previous session (`.relay/LAST_SESSION_ID`).
- Run `relay-out --slot auto && relay-wait --slot <N>`. On `ERROR`, `relay-wait` aborts immediately; inspect with `relay-log <N> 50`.
- Use `relay-in --slot <N>` to sync `.relay/CODEX_RESULT.md` (<= 500 chars, 4 fixed sections) and review `git diff --stat`.
SKILL
  echo "[setup-vm-relay] wrote skill -> $SKILL_DIR/SKILL.md"
fi

echo "[setup-vm-relay] done"
