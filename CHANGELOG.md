# Changelog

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
