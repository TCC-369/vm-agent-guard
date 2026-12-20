# VM template guide

This guide describes the two supported starting points and the three host frontends. Perform image creation in a disposable working directory and review every command before running it.

## Xubuntu Minimal template

1. Install an Ubuntu 24.04 minimal desktop image in VMware Workstation.
2. Create a non-root `dev` user and enable OpenSSH.
3. Install VMware tools, Git, UFW, Node.js, and the approved agent CLI.
4. Copy `guest/` into the VM and run `00-install-template-tools.sh`.
5. Keep the template powered off before cloning a slot.

The host bootstrapper uploads scripts over SSH standard input. VMware Shared Folders are optional and are not part of the bootstrap trust boundary. `install.ps1` generates one `id_ed25519_relay` key. The first elevated `host/setup-host-admin.ps1` run registers it with the forced-command Git gate. Slot 2 and later clones use that relay key with zero additional Administrator steps and zero passwords.

## Ubuntu cloud image

Use `cloud-init/meta-data.example` and `cloud-init/user-data.example` with a `CIDATA` volume. `host/build-template-cloudinit.ps1` creates `seed.iso` natively with the Windows `IMAPI2FS.MsftFileSystemImage` COM API. It writes pure-LF `user-data` and `meta-data`, sets the `CIDATA` volume label, checks an optional OVA SHA-256, supports `-DiskSizeGB 40`, `-HttpProxy`, `-Attach`, `-Detach`, and `-WaitSeal`, and automatically removes the seed CD-ROM after a sealed headless boot. `xorriso` is only an optional fallback. The live OVA download and the `-WaitSeal` full cloud-init boot were not tested against the public internet for this release.

The pipeline uses `vmware-vdiskmanager.exe -x 40GB` when a VMX and VMware tool are available. It enables `growpart`, defaults the guest to `multi-user.target`, deletes SSH host keys with `rm -f` rather than `truncate`, runs `cloud-init clean --logs`, and powers off. Attach and detach first remove existing `ide1:0.*` entries, so repeated runs do not duplicate the seed drive. `-WaitSeal` polls `vmrun list` every five seconds up to `-SealTimeoutSec 600` before detaching `seed.iso`.

`FULL_NOPASSWD=1` is an explicit one-time bootstrap option. The slot bootstrap trap removes `/etc/sudoers.d/99-agyguard-bootstrap` on exit. Avoid keeping a permanent broad sudo rule in a template.

## T3 Code frontend

Run `host/vm-guard.ps1 -Action tunnel -Slot 1`, then point the desktop client at the local tunnel port shown by the configuration. The guest service remains bound to `127.0.0.1:3773`, which keeps the endpoint inside the VM unless the operator creates an SSH tunnel.

## VS Code Remote-SSH frontend

Use the VM address and the configured `dev` user in a Remote-SSH host entry. Keep the host OpenSSH listener restricted to the VMnet interface and use a dedicated key. The workspace path is the guest user's `workdir` directory.

## Terminal frontend

Use `host/vm-guard.ps1 -Action status` to inspect slots, `start` and `stop` to control power, and a regular SSH command for an interactive shell. `-NoGui` starts a slot headlessly.

## Proxy and killswitch

The normal guest path is `02-setup-killswitch.sh <slot> --proxy=socks5`. It enables the TUN interface and retains both `ufw allow in on tun0` and `ufw allow out on tun0`. `--proxy=none` disables sing-box and retains default-deny firewall policy for pure isolation.

## VMware dogfood recovery

Headless VMware Workstation boots require `vmrun getGuestIPAddress -wait`. If VMware still returns no address, the bootstrapper reads `C:\ProgramData\VMware\vmnetdhcp.leases` and matches the VMX `ethernet0.generatedAddress` value.

Some cloned Ubuntu or Xubuntu templates contain zero-byte `/etc/ssh/ssh_host_*` files. OpenSSH then resets the connection before a banner is sent. The bootstrapper probes the raw TCP banner and repairs this state with `vmrun -T ws -gu <user> -gp <password> runScriptInGuest`. The repair writes base64-decoded commands to `/tmp/_g.sh` before running `sudo -S -p '' bash /tmp/_g.sh`. Do not pipe `echo b64 | base64 -d | sudo -S bash`, because `sudo -S` consumes the script lines as password attempts.

Bootstrap authentication has three zero-block tiers. A pre-seeded SSH key is tried first. The script then checks `sudo -n true` and `sudo -n -l` before using a password. The password path checks `AGY_TMP_PW`, the DPAPI `vm-cred.dpapi` cache with a current-user SID ACL, and finally masked `Read-Host`. The cloud-init default uses a one-time self-deleting `99-agyguard-bootstrap` rule. `-FullNoPasswd` is an explicit choice for a persistent `NOPASSWD:ALL` rule.

The bootstrapper places the relay private key only in `/tmp/agy-boot/`, installs it as `~/.ssh/id_ed25519_relay` with mode `0600`, writes an idempotent `Host agy-relay` SSH block, and removes the upload staging directory. Pass `-RelayHostUser <HOST_USER>` when the Windows SSH account is not the configured default. If no relay key is supplied, `bootstrap-slot.sh` generates a backwards-compatible per-slot key and prints its public-key path for manual registration.

An optional Codex or local gateway bridge belongs in a separate host integration. Never mix Antigravity or Google OAuth credentials into a third-party gateway configuration.

## Mihomo override

Copy `host/mihomo-override.example.js` into the local Mihomo override directory and replace the placeholder node names. It always includes a `REJECT` fallback. This project intentionally provides no YAML override because a YAML `rules:` block can wipe the user's existing rules.

## Adapter and proxy settings

The supported proxy modes are `mihomo-pipe`, `socks5`, and `none`. The canonical Git gate is `host/git-only-gate.ps1`, which is dependency-free and binary-safe. `host/git-only-gate.py` remains an optional Python alternative.
