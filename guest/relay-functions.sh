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

# Snapshot helpers run in the relay-snapshot subshell. No agent or model API.
_relay_prompt() {
  cat <<'PROMPT'
请接手当前任务，严格按以下步骤执行：
1. 先阅读 `.relay/STATE.md`、`.relay/SPEC.md` 和 `.relay/PITFALLS.md`。
2. 运行 `git status` 与 `git log -n 5 --stat` 核对磁盘真实状态（如与 STATE.md 不一致，以磁盘真实代码为准）。
3. 不要回滚或清空当前未完成/未提交的改动，除非已定位到它导致明确报错。
4. 先用 3 条要点复述你理解的当前断点与下一步修改计划，确认无误后再开始改代码。
PROMPT
}

# Scan the entire stream before tailing it. A PEM block may begin far above
# the displayed lines. In check mode no input (including secrets) is echoed.
_relay_filter() {
  local mode=$1 line inside=0 pending=0
  local begin='-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'
  local end='-----END [A-Z0-9 ]*PRIVATE KEY-----'
  local field='(api[_-]?key|client[_-]?secret|access[_-]?key|refresh[_-]?token|cookie|session[_-]?id|token|password)'
  local pattern='ya29\.[A-Za-z0-9._-]+|1//[A-Za-z0-9._-]+|(gh[pousr]_|github_pat_)[A-Za-z0-9_]{20,}'
  pattern+='|(glpat-|sk-ant-|sk-proj-|sk-)[A-Za-z0-9_-]{20,}|AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}'
  pattern+='|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
  pattern+='|[a-z][a-z0-9+.-]*://[^/[:space:]:@]+:[^/[:space:]:@]+@|Bearer[[:space:]]+[A-Za-z0-9._+/=-]{12,}'
  pattern+="|$field[[:space:]]*[:=][[:space:]]*['\"]?[^[:space:]'\",;]{8,}"
  local continued="(Bearer|$field[[:space:]]*[:=])[[:space:]]*$"
  shopt -s nocasematch
  while IFS= read -r line || [[ -n $line ]]; do
    if (( inside )) || [[ $line =~ $begin ]]; then
      inside=1
      if [[ $line =~ $end ]]; then inside=0; fi
    elif (( ! pending )) && [[ ! $line =~ $pattern && ! $line =~ $continued ]]; then
      if [[ $mode == redact ]]; then printf '%s\n' "$line"; fi
      continue
    fi
    if [[ $mode == check ]]; then
      echo 'BLOCKED: secret in git diff --cached. Remove it before taking a snapshot.' >&2
      return 2
    fi
    if [[ $line =~ $continued ]]; then pending=1
    elif [[ $line =~ [^[:space:]] ]]; then pending=0
    fi
    printf '%s\n' '[REDACTED]'
  done
}

_relay_cached_scan() {
  git diff --cached --text --no-ext-diff --no-textconv --no-color --no-renames |
    _relay_filter check
}

_relay_state() {
  local state=.relay/STATE.md
  if [[ -L .relay || -L $state ]]; then
    echo 'Refusing to write through a linked .relay or STATE.md.' >&2
    return 1
  fi
  mkdir -p .relay || return
  {
    printf '%s\n' '<!-- relay-snapshot -->' "Git state: $1" "HEAD: $head" '## Conflicts'
    git -c core.quotePath=false diff --name-only --diff-filter=U | sed -n '1,20p' || return
    echo '## git status --short'
    git -c core.quotePath=false status --short --untracked-files=all | sed -n '1,30p' || return
    echo '## Log tail'
    if [[ -n $log_path ]]; then
      _relay_filter redact < "$log_path" | tail -n 20 || return
    elif [[ -n $head ]]; then
      git log -5 --oneline | _relay_filter redact || return
    fi
    echo '<!-- /relay-snapshot -->'
    if [[ -f $state ]]; then
      sed '/^<!-- relay-snapshot -->$/,/^<!-- \/relay-snapshot -->$/d' "$state" || return
    fi
  } | _relay_filter redact | sed -n '1,80p' > "$scratch/state" || return
  mv -f -- "$scratch/state" "$state"
}

_relay_candidates() {
  local record path name size i blocked=0
  local -a staged=() files=()
  git status --short -z --no-renames --untracked-files=all > "$scratch/status" || return
  : > "$scratch/paths"
  while IFS= read -r -d '' record; do
    path=${record:3}
    name=${path##*/}
    case "${name,,}" in
      .env.example|.env.sample|.env.template) ;;
      .env|.env.*|*.pem|*.key|*.p12|*.pfx|id_ed25519*|*credential*|vm-cred.dpapi|state.json|quota.json|quota-history.csv|config.json)
        printf 'BLOCKED: restricted path %q\n' "$path" >&2
        blocked=1 ;;
    esac
    case "${record:0:1}" in ' '|'?'|D) ;; *) staged+=("$path") ;; esac
    if [[ ${record:1:1} != ' ' ]]; then
      if [[ -f $path || -L $path ]]; then files+=("$path"); fi
      printf '%s\0' "$path" >> "$scratch/paths"
    fi
  done < "$scratch/status"
  # Batch both sets of sizes. A staged blob can differ from the file on disk.
  if (( ${#staged[@]} )); then
    printf ':%s\0' "${staged[@]}" | git cat-file -z '--batch-check=%(objectsize)' > "$scratch/sizes" || return
  else
    : > "$scratch/sizes"
  fi
  if (( ${#files[@]} )); then
    printf '%s\0' "${files[@]}" | xargs -0 stat -c %s -- >> "$scratch/sizes" || return
  fi
  files=("${staged[@]}" "${files[@]}")
  i=0
  while IFS= read -r size; do
    if [[ ! $size =~ ^[0-9]+$ ]] || (( size > max_bytes )); then
      printf 'BLOCKED: invalid size or over %s MB: %q\n' "$max_mb" "${files[i]}" >&2
      blocked=1
    fi
    ((i+=1))
  done < "$scratch/sizes"
  if (( blocked )); then return 2; fi
  if (( ${#staged[@]} )); then _relay_cached_scan || return; fi
}

relay-snapshot() (
  set -euo pipefail
  export LC_ALL=C GIT_LFS_SKIP_SMUDGE=1 GIT_OPTIONAL_LOCKS=0 GIT_LITERAL_PATHSPECS=1
  local remote=local-relay log_path='' max_mb=10 skip_push=0 copy_prompt=0
  while (( $# )); do
    case "$1" in
      --remote|--log-path|--log|--max-file-mb)
        if (( $# < 2 )); then echo "Missing value for $1" >&2; return 2; fi
        case "$1" in
          --remote) remote=$2 ;;
          --log-path|--log) log_path=$2 ;;
          --max-file-mb) max_mb=$2 ;;
        esac
        shift ;;
      --remote=*) remote=${1#*=} ;;
      --log-path=*|--log=*) log_path=${1#*=} ;;
      --max-file-mb=*) max_mb=${1#*=} ;;
      --skip-push) skip_push=1 ;;
      --copy-prompt) copy_prompt=1 ;;
      *) echo 'Usage: relay-snapshot [--remote NAME] [--log-path FILE] [--max-file-mb N] [--skip-push] [--copy-prompt]' >&2; return 2 ;;
    esac
    shift
  done
  if [[ ! $max_mb =~ ^[1-9][0-9]{0,9}$ ]]; then echo 'Expected a positive size in MB.' >&2; return 2; fi
  local max_bytes=$((max_mb * 1048576))
  if [[ -n $log_path && $log_path != /* ]]; then log_path=$PWD/$log_path; fi
  local root git_dir head previous flag index tree commit backup
  local -a problems=() parent=()
  root=$(git rev-parse --show-toplevel) || return
  cd "$root" || return
  git_dir=$(git rev-parse --absolute-git-dir) || return
  head=$(git rev-parse -q --verify HEAD) || head=''
  previous=$(git rev-parse -q --verify refs/heads/relay/wip) || previous=''
  git symbolic-ref -q HEAD >/dev/null || problems+=('detached HEAD')
  for flag in rebase-merge rebase-apply MERGE_HEAD index.lock; do
    if [[ -e $git_dir/$flag ]]; then problems+=(".git/$flag"); fi
  done
  if [[ -n $(git ls-files -u) ]]; then problems+=('unmerged paths'); fi
  if git worktree list --porcelain | grep -Fx 'branch refs/heads/relay/wip' >/dev/null; then
    problems+=('relay/wip checked out')
  fi
  scratch=$(mktemp -d "$git_dir/relay.XXXXXXXX") || return
  trap 'rm -f -- "$scratch"/{index,index.lock,paths,state,status,sizes}; rmdir -- "$scratch"' EXIT
  if (( ${#problems[@]} )); then
    _relay_state "${problems[*]}" || return
    echo "Paused (${problems[*]}). Review .relay/STATE.md and git status. Finish the Git operation or switch to a work branch, then retry. No commit or push." >&2
  else
    _relay_candidates || return
    _relay_state snapshot || return
    printf '.relay/STATE.md\0' >> "$scratch/paths"
    index=$(git rev-parse --path-format=absolute --git-path index) || return
    export GIT_INDEX_FILE="$scratch/index"
    if [[ -f $index ]]; then cp -- "$index" "$GIT_INDEX_FILE" || return; fi
    git add --pathspec-from-file="$scratch/paths" --pathspec-file-nul || return
    _relay_cached_scan || return

    tree=$(git write-tree) || return
    if [[ -n $head ]]; then parent=(-p "$head"); fi
    commit=$(git commit-tree "$tree" "${parent[@]}" -m 'Relay work in progress') || return
    if [[ -n $head ]]; then
      while :; do
        backup=refs/relay-backup/$(date +%Y%m%d-%H%M%S)
        git show-ref --quiet --verify "$backup" || break
        sleep 0.25
      done
      git update-ref "$backup" "$head" '' || return
      echo "BACKUP=$backup"
    fi
    git update-ref refs/heads/relay/wip "$commit" "${previous:-0000000000000000000000000000000000000000}" || return
    echo "SNAPSHOT=relay/wip $commit"
    if (( ! skip_push )); then
      if [[ $remote == -* ]] || ! git remote get-url --push "$remote" >/dev/null; then
        echo 'Relay remote not configured. Local snapshot retained.' >&2
        return 1
      fi
      git push --force-with-lease "$remote" relay/wip || return
    fi
  fi
  _relay_prompt
  if (( copy_prompt )); then
    if command -v wl-copy >/dev/null; then _relay_prompt | wl-copy
    elif command -v xclip >/dev/null; then _relay_prompt | xclip -selection clipboard
    else echo 'No clipboard tool found. Copy the printed prompt.' >&2
    fi
  fi
)
