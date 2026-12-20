# Adapter contract

Each adapter is a small JSON launch template validated by `schemas/adapter.schema.json`.

Supported substitutions are `${slot}`, `${ssh_alias}`, `${local_port}`, `${guest_port}`, `${workdir}`, and `${t3_exe}`.

The three shipped core adapters are `t3code`, `vscode-ssh`, and `terminal`. `cursor-ssh` is a community template with the same SSH boundary and no extra runtime claim.

Community PRs can add Windsurf, Jupyter, or code-server in six lines:

1. Add one `adapters/<id>.json` file that follows the adapter schema.
2. Keep the launch command explicit and use only the documented substitutions.
3. Mark an unverified integration as `community-template`.
4. Include a short local reproduction and the tested client version.
5. Add the adapter to this table only after review and a real local check.
6. Keep credentials, network downloads, and speculative defaults out of the template.

| ID | Status | Launch boundary |
| --- | --- | --- |
| `t3code` | core | T3 endpoint through the local SSH tunnel |
| `vscode-ssh` | core | VS Code Remote-SSH to the VM alias |
| `terminal` | core | interactive SSH session |
| `cursor-ssh` | community-template | Cursor Remote-SSH to the VM alias |
