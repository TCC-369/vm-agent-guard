#!/usr/bin/env bash
set -euo pipefail

relay-default-remote() {
  printf '%s\n' "${RELAY_REMOTE:-agy-relay:project.git}"
}

relay-clone() {
  local remote="${1:-$(relay-default-remote)}"
  local target="${2:-project}"
  GIT_LFS_SKIP_SMUDGE=1 git clone "$remote" "$target"
}
relay-out() {
  GIT_LFS_SKIP_SMUDGE=1 git add -A
  git commit -m "relay handoff $(date -u +%Y%m%dT%H%M%SZ)" --allow-empty
  GIT_LFS_SKIP_SMUDGE=1 git push
}
relay-in() {
  GIT_LFS_SKIP_SMUDGE=1 git pull --ff-only
}
