# vm-agent-guard v0.1.0

Run autonomous AI coding agents inside headless, zero-leak Linux VMs on Windows without risking the host filesystem. The repository supports T3 Code, Claude Code, Codex, and Antigravity-style workflows through an explicit SSH boundary.

[![PowerShell](https://img.shields.io/badge/host-PowerShell-blue)](https://learn.microsoft.com/powershell/) [![Ubuntu](https://img.shields.io/badge/guest-Ubuntu%2024.04-orange)](https://ubuntu.com/) [![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)

<!-- TODO: add a real sanitized dashboard screenshot after an approved local run. -->

> Demo GIF placeholder: `docs/demo.gif` can be added by a maintainer after a real run. No live VM or image download is claimed by this repository snapshot.

## Architecture

```mermaid
flowchart LR
  H[Windows host\nCLI or WPF dashboard] -->|SSH stdin and tunnel| V[Headless Ubuntu VM slot]
  H -->|optional named pipe| M[Mihomo JS override]
  V --> K[sing-box TUN plus UFW killswitch]
  V --> T[T3 server on loopback:3773]
  H --> G[restricted bare Git gate]
  G --> R[bare relay repository]
```

The host owns orchestration and presentation. The guest owns the agent process and network policy. SSH tunnels expose the agent endpoint without publishing it on an untrusted interface.

## What is automated

| Area | Included | Boundary |
| --- | --- | --- |
| Host | one-time UAC setup registers OpenSSH, firewall, bare repo, and one restricted relay key | VMware installation remains an operator decision |
| Guest | packages, optional proxy, UFW policy, T3 service, Git relay helpers | Run inside a disposable template or cloned slot |
| Image | cloud-init examples and seed builder | Live OVA download is intentionally untested here |
| Proxy | JavaScript override template | Placeholder node names must be replaced locally |

## Quick start

1. Copy `config.example.json` to `config.json` and set the template and VMware paths.
2. Run `./install.ps1`, then run `host/setup-host-admin.ps1` once with elevation. This one UAC step registers OpenSSH, firewall rules, the bare repository, and `id_ed25519_relay`.
3. Clone Slot 1 and bootstrap it. Cloning Slots 2..N then requires zero further Administrator steps and zero VM passwords because the single restricted relay key is already registered.
4. Build an Ubuntu 24.04 template manually, or use the cloud-init examples. Copy `guest/` into the template and run `00-install-template-tools.sh`.
5. Run `host/clone-vm.ps1 -Slot 1`, then `host/bootstrap-vm.ps1 -Slot 1` to upload guest steps through SSH stdin.
6. Use `host/vm-guard.ps1 -Action status`, `start`, `stop`, or `tunnel`.

## Three frontends

- **T3 Code** uses the loopback tunnel created by `tunnel` and the default guest endpoint `127.0.0.1:3773`.
- **VS Code Remote-SSH** connects to the guest user and uses the same VMnet-only SSH boundary.
- **Terminal** uses the CLI for status and a regular SSH session for interactive work.

## Comparison

| Workflow | Best for | Network surface | Requires desktop UI |
| --- | --- | --- | --- |
| T3 Code | Agent-assisted editing | SSH tunnel to guest loopback | Yes |
| VS Code Remote-SSH | IDE plus shell tools | VMnet-only SSH | Optional |
| Terminal | Scripts and recovery | VMnet-only SSH | No |

## Security model

- The guest killswitch denies outbound traffic until the configured SOCKS5 path and TUN interface are ready. `--proxy=none` enables pure isolation with no proxy dependency.
- The T3 service binds to loopback, enables user lingering, sets `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS`, `AGY_ACP_FORCE_FILE_STORAGE=1`, and `DO_NOT_TRACK=1`.
- Passwords are never written by the bootstrap script. The optional remember checkbox stores a DPAPI CurrentUser value with a restrictive SID ACL.
- The Git gate accepts only the configured bare repository and the two Git pack verbs.
- The Mihomo override is JavaScript. A YAML `rules:` override can replace user rules, so this project deliberately ships no YAML override.

## Flagship WPF Dashboard

`host/agy-gui.ps1` is the flagship Antigravity-themed dashboard. It keeps the full three-view WPF XAML surface, five live slot pills, active exit-node labels and collision tags, dual Gemini and Claude/GPT quota pools, SSH tunnel controls, and an optional DPAPI password cache. The preview image is a documentation placeholder until a maintainer adds a real screenshot.

## Dogfood fixes

- Headless VMware boots use `vmrun getGuestIPAddress -wait`. If that call returns no address, the bootstrapper matches `ethernet0.generatedAddress` against `C:\ProgramData\VMware\vmnetdhcp.leases`.
- A cloned template with zero-byte `/etc/ssh/ssh_host_*` keys is repaired through `vmrun runScriptInGuest`. The repair writes base64-decoded content to `/tmp/_g.sh` before calling `sudo -S`, avoiding the stdin password/script collision from `echo b64 | base64 -d | sudo -S bash`.
- Authentication tries a pre-seeded SSH key, then non-interactive sudo, then an environment password, DPAPI `vm-cred.dpapi`, and a masked prompt. `-FullNoPasswd` is opt-in. The default cloud-init sudo rule removes itself at the end of first boot.

## Native cloud image workflow

`host/build-template-cloudinit.ps1` generates a `CIDATA` `seed.iso` with the Windows `IMAPI2FS.MsftFileSystemImage` COM API. It writes pure-LF `user-data` and `meta-data`, can add a minimal XFCE and Chromium package set, validates an optional OVA SHA-256, and supports `-Attach`, `-WaitSeal`, and `-Detach` for VMX CD-ROM lines. Live remote OVA download and the `-WaitSeal` full cloud-init boot remain untested in this release.

An optional Codex or local gateway bridge may be configured as a separate host integration. Keep Antigravity and Google OAuth credentials in their own client boundary and never mix them into third-party gateway configuration.

## Zero-touch cloud template pipeline

`host/build-template-cloudinit.ps1 -DiskSizeGB 40 -Attach -WaitSeal -VmxPath <template.vmx>` expands the VMDK with `vmware-vdiskmanager.exe` when the VMware tool is available, creates a native IMAPI2 `CIDATA` seed, boots the VM headlessly, waits up to `-SealTimeoutSec 600` for cloud-init to power it off, and removes the `ide1:0.*` seed attachment automatically. Attach and detach de-duplicate existing seed-drive lines. Without `-VmxPath`, disk expansion is skipped with a warning. The cloud image uses `growpart`, sets `multi-user.target`, deletes SSH host keys with `rm -f` instead of truncating them, cleans cloud-init logs, and powers off. HTTP proxy values can be passed with `-HttpProxy`.

The first host setup is one Administrator action. Additional slot cloning is designed for zero Administrator steps and zero passwords through the registered restricted relay key.

## Configuration

`config.example.json` is a generic template. It supports `frontend_mode` values `t3code`, `vscode-ssh`, and `terminal`, plus `proxy_mode` values `mihomo-pipe`, `socks5`, and `none`. `quota_provider` accepts `agy-usage` or `none`. Keep generated `config.json`, state, quotas, keys, images, and logs ignored by Git.

The canonical zero-dependency Git gate is `host/git-only-gate.ps1`. It forwards binary pack data with .NET `BaseStream.CopyToAsync`. `host/git-only-gate.py` is an optional Python alternative and is copied by `install.ps1` for installations that explicitly need it.

## Documentation

- [中文说明](README_zh.md)
- [VM template guide](docs/vm-template-guide.md)
- [Existing repository onboarding](docs/onboarding-existing-repo.md)
- [Architecture](docs/architecture.md)
- [Troubleshooting encyclopedia](docs/troubleshooting.md)
- [Adapter contract](adapters/README.md)
- [Contributing](CONTRIBUTING.md)
- [Security policy](SECURITY.md)
- [Changelog](CHANGELOG.md)
- [Cloud-init examples](cloud-init/)

## License

MIT. See [LICENSE](LICENSE).

Relay v2.2 guide: [docs/relay-v2.2.md](docs/relay-v2.2.md)
