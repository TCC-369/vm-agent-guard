# Git relay v2.2

The host relay stores one bare repository per project below `bare_root`. Each
project has a worker directory with detached worktrees, one worker per positive
slot number, and a `pool.json` descriptor. The forced SSH gate accepts only
`git-upload-pack` and `git-receive-pack` for a single repository name.

Run `host/setup-host-relay.ps1 -Repo project -Slots 3` once as the operator.
Use `guest/relay-pick`, `guest/relay-out`, `guest/relay-log`, `guest/relay-wait`,
and `guest/relay-in` from a guest. A build worker uses the persistent WSL path
`~/<repo>-build-<slot>` with `flock /tmp/relay-wsl-build.lock` and Ninja concurrency `-j 4`.
Customize the execution backend in `<RootDir>/bin/runner.config.ps1` (preserved across re-runs).
Tasks use model-agnostic `.relay/TASK.md` and `.relay/RESULT.md` (with legacy `CODEX_TASK.md` / `CODEX_RESULT.md` fallback); the worker removes the task file automatically, logs token/duration metrics to `logs/metrics.jsonl`, rotates logs over 2 MB, and auto-exits after 30 minutes idle to free RAM (`post-receive` wakes it on the next push).
