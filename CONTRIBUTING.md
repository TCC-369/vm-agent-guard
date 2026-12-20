# Contributing

Keep changes narrow, reproducible, and offline by default.

## Before opening a pull request

1. Read the task scope and the repository `AGENTS.md` instructions.
2. Run `powershell -NoProfile -ExecutionPolicy Bypass -File tests/run-offline-tests.ps1` from the repository root.
3. Inspect `git diff --check` and remove credentials, private keys, generated VM files, and local configuration.
4. Explain which files changed and include the relevant command output.

Do not run live VMs, contact online services, or push a branch as part of an unattended test. Do not modify `host/agy-gui.ps1` for an unrelated change. Keep adapter additions limited to the documented JSON contract and mark unverified client templates as `community-template`.

## Pull requests

Use a focused branch and a focused commit. Describe compatibility, rollback considerations, and any known limitation. A maintainer may request a local reproduction before merging.
