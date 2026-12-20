# Troubleshooting encyclopedia

Each entry gives the observable symptom, the underlying cause, and the smallest corrective action. Run recovery commands against a disposable slot and keep credentials out of logs.

## 1. `vmhgfs-fuse Error -107`

- **Symptom** VMware Shared Folders fail to mount with `vmhgfs-fuse Error -107`.
- **Root cause** The guest tools, kernel module, or shared-folder service is not compatible with the running kernel. Shared Folders are also outside the bootstrap trust boundary.
- **Fix** Install a matching VMware tools package, restart the guest tools service, and verify the mount manually. Use SSH stdin upload for bootstrap and do not make Shared Folders a prerequisite.

## 2. Zero-byte SSH host keys

- **Symptom** `/etc/ssh/ssh_host_*` exists but `kex_exchange_identification: Connection reset` appears before an SSH banner.
- **Root cause** A cloned template retained empty host-key files, so `sshd` cannot complete key exchange.
- **Fix** Regenerate the host keys inside the guest, restart `sshd`, and probe the raw TCP banner before retrying the bootstrap. Do not merely edit the host-side known-hosts file.

## 3. Base64 and `sudo -S` stdin collision

- **Symptom** `echo b64 | base64 -d | sudo -S bash` reports a password error or executes a truncated script.
- **Root cause** `sudo -S` consumes the same stdin stream as the decoded script. Script lines become password attempts.
- **Fix** Write the decoded script to a guest temporary file, then invoke `sudo -S -p '' bash /tmp/_g.sh` with the password as the only stdin input. Remove the temporary file after execution.

## 4. Headless IP discovery without `-wait`

- **Symptom** `vmrun getGuestIPAddress` returns empty during a `nogui` start even though the VM eventually gets an address.
- **Root cause** The query raced DHCP and VMware tools initialization.
- **Fix** Use `vmrun getGuestIPAddress -wait`. If it still returns nothing, match the VMX `ethernet0.generatedAddress` with the VMnet DHCP lease file.

## 5. Missing `ufw allow in on tun0`

- **Symptom** sing-box starts but traffic through its TUN interface cannot complete.
- **Root cause** UFW default-deny blocks the TUN interface path even though the proxy process is healthy.
- **Fix** Permit the TUN interface in both directions with `ufw allow in on tun0` and `ufw allow out on tun0`, then reload UFW and restart sing-box.

## 6. `--defer-ip` DNS timeout before reboot

- **Symptom** Bootstrap DNS checks time out after a deferred IP setup, before the planned reboot.
- **Root cause** The killswitch is active before the guest has the final address and resolver route.
- **Fix** Keep IP-dependent checks deferred until after reboot and interface discovery. Treat the pre-reboot curl check as non-fatal and verify the final route after the guest comes back.

## 7. Mihomo YAML `rules:` wipes user rules

- **Symptom** Adding a YAML override makes existing Mihomo rules disappear or changes unrelated routing.
- **Root cause** A YAML `rules:` replacement is a whole-list override, not an additive patch.
- **Fix** Use the JavaScript override hook, preserve the user's rule set, and append only the required slot selectors and a clear `REJECT` fallback. Replace placeholder node names locally.

## 8. T3 headless login drops

- **Symptom** T3 works interactively but disappears or cannot start in a headless session.
- **Root cause** The user session is not lingering and the service lacks `AGY_ACP_FORCE_FILE_STORAGE=1` or the required runtime environment.
- **Fix** Run `loginctl enable-linger <user>`, set `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS`, and set `AGY_ACP_FORCE_FILE_STORAGE=1` in the service environment. Keep the endpoint bound to guest loopback.

## 9. IMAPI2 `System.__ComObject` has no `.Read()` in PowerShell 5.1

- **Symptom** A seed ISO script fails when calling `.Read()` on an IMAPI2 stream object.
- **Root cause** PowerShell 5.1 exposes the COM stream as `System.__ComObject` rather than a managed stream with the expected method.
- **Fix** Use a small C# interop type implementing `ComTypes.IStream` and copy the bytes through the COM interface. Do not assume PowerShell 7 stream behavior on Windows PowerShell 5.1.

## 10. GBK mojibake from redirected child output

- **Symptom** PowerShell 5.1 displays garbled Chinese output from a redirected process.
- **Root cause** The child emits the local GBK code page while the parent decodes it as UTF-8.
- **Fix** Read native child output through a byte stream and decode it with the process code page, or force the child to UTF-8 before decoding. Keep the raw bytes when output is part of an evidence record.

## 11. TOML `model_provider` nested under the wrong table

- **Symptom** A T3 or Codex configuration ignores `model_provider` or reports an unknown field after a TOML edit.
- **Root cause** TOML table scope is sticky. A key placed after `[model_providers.<name>]` belongs to that nested table instead of the root configuration.
- **Fix** Put root-level `model_provider` before the model-provider table declarations. Parse the TOML and inspect the resulting object before restarting the service.

## 12. Negative cooldown duration

- **Symptom** Cooldown reporting shows a negative elapsed duration or incorrectly blocks a slot.
- **Root cause** A local `DateTime` was compared with a persisted UTC timestamp.
- **Fix** Parse persisted timestamps as `[DateTimeOffset]`, convert with `.UtcDateTime`, and compare against `(Get-Date).ToUniversalTime()`. Persist UTC in ISO 8601 form.
