# Changelog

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
