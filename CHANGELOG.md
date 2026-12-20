# Changelog

## v0.2.3

- Fixed flat-install `config.json` path resolution in `host/fetch-quota.ps1`, `host/vm-guard.ps1`, `host/doctor.ps1`, and `host/sync-ssh-config.ps1` (check `$PSScriptRoot\config.json` and `C:\ProgramData\AgyGuard\config.json` first).
- Fixed `host/fetch-quota.ps1` `quota.json` output structure to merge per-slot `Groups/Buckets` with `Fraction`, `Percent`, and `ResetUtc` matching `host/agy-gui.ps1`, plus added 60-second live quota auto-refresh (`HH:mm:ss 实时`).
- Added dark-themed shutdown Warning confirmation and soft-stop failure -> optional force hard power-off (`vm-guard.ps1 -Hard` / `-Force`) for local VMs, plus `agy-vm-<slot>.vmx` path compatibility.
- Added remote physical/cloud host slot support (`slots_override.<slot>.mode = "remote"` / `target_host`): disables VM power buttons (`仅限 VM`) and switches the primary button to SSH reachability check (`连通检测`).

## v0.2.2

- Added remote emergency stop (`guest/relay-cancel`) via `refs/heads/relay-control/slot-<N>` — worker kills the running job, writes `CANCELLED` to `.relay/RESULT.md`, releases the slot lock, and returns to `IDLE`.
- Added `.relay/.last_slot` tracking in `relay-out` (auto-read by `relay-wait`, `relay-in`, and `relay-cancel`) plus one-command `guest/relay-run` (`auto-pick -> push -> wait -> sync`).
- Added hard timeout circuit breaker (`Timeout: <N>m|<N>s` in task header, default 30m) in `host-codex-worker.ps1` to prevent runaway token burn.
- Added preset runner template generator (`host/set-runner-preset.ps1`: `codex`, `claude`, `gemini`, `magpie`, `custom`) wired into the GUI `Connect Agent` selector.
- Added compact `账本` (`metrics.jsonl` summary dialog) and `体检` (one-click environment doctor dialog) buttons to `host/agy-gui.ps1`.
- Added 4 execution-level automated verification suites (`tests/test-relay-e2e.ps1`, `tests/test-gui-smoke.ps1`, `tests/test-integrations.ps1`, `tests/test-live-smoke.ps1`) covering 8 sandboxed relay E2E scenarios, headless STA WPF smoke, Mock Mihomo/Gateway external boundaries, and read-only live host probes.
- Fixed Mihomo Named Pipe probing (`Test-MihomoPipeAvailable` via `\\.\pipe\` enumeration instead of connection-stealing `Test-Path`), strict fast-fail when an explicitly configured `mihomo_pipe_name` is offline, `post-receive` `GIT_DIR` leak on auto-wake, `relay-pick` accepting `STOPPED` slots, and `stop-pool` / worker status races.

## v0.2.1

- Upgraded `host/agy-gui.ps1` into a multi-agent workspace console: mainstream Agent selector (`Codex / GPT`, `Claude Code`, `Gemini / AGY`, `Custom Gateway / CLI`), one-click `Connect Agent` (`host/connect-agent-gateway.ps1`), one-click `Setup Relay` (`host/connect-vm-relay.ps1`, supporting both local VMs via `-Slot` and non-VM physical/cloud machines via `-TargetHost`), auto-quota fetch on startup/slot switch with a 45s timeout watchdog, null-safe toast completion fix, and shutdown-only quota badge.
- Added automatic Mihomo/Clash named-pipe and Selector proxy-group discovery plus parallel all-node latency testing directly inside the node dropdown.
- Added configurable VM hardware specs (`vm_memory_mb`, `vm_cpu_count`, and per-slot `slots_override.<slot>.{memory_mb,cpu_count}`) in `host/clone-vm.ps1`, `config.example.json`, and `schemas/config.schema.json`.
- Added studio transparent-corner multi-size icon asset (`assets/agyguard-icon.png`) and 6-frame ICO generator (`host/build-icon.ps1`), with `csc.exe` `/win32icon` embedding, versioned `AgyGuard-v2.ico` cache busting, and `SHChangeNotify` refresh in `install.ps1`.
- De-branded relay task/result files to model-agnostic `.relay/TASK.md` / `.relay/RESULT.md` (with legacy `CODEX_*` fallback), moved task cleanup into the worker, and added `logs/metrics.jsonl` token/duration tracking, 2 MB log rotation, and 30-minute idle auto-exit.
- Added comprehensive architecture & feature documentation in `docs/architecture-v2.2.md`.

## v0.2.0

- Added multi-repo dynamic-slot Git relay engine (`host/setup-host-relay.ps1`, `bin/{host-codex-worker,start-pool-hidden,stop-pool}.ps1`) with shared `git worktree` object store, orphan-commit status bus (`relay-status/slot-*`), pluggable `runner.config.ps1`, `Mode: resume` session continuation, and `flock` WSL2 build locking.
- Upgraded restricted SSH gate (`host/git-only-gate.ps1`, `host/git-only-gate.py`) to support `bare_root` multi-repo regex allowlisting with raw OS pipe handle forwarding (eliminating OpenSSH EOF hangs) and legacy `bare_repo` compatibility, plus `-SelfElevate` UAC helpers (`host/install-git-gate.ps1`, `host/setup-host-admin.ps1`).
- Added dynamic-slot guest relay CLI tools (`guest/relay-{pick,out,log,wait,in}`) with atomic remote slot locking (`relay-lock/slot-*`), one-click guest setup (`guest/setup-vm-relay.sh`), and `.gitattributes` LF enforcement.
- Added a focused adapter contract with core T3 Code, VS Code Remote-SSH, Terminal, and a community Cursor template.
- Added configuration and adapter JSON schemas with a reserved nested v2 structure.
- Added offline configuration validation, onboarding, relay snapshot safety gates, SSH alias synchronization, and maintainer static checks.
- Added local CI workflow and community issue templates.

## v0.1.0

- Initial Windows host and headless Ubuntu VM workflow.
- Added VM slot lifecycle scripts, guest killswitch setup, T3 service bootstrap, restricted Git gate, quota display, and WPF dashboard.
