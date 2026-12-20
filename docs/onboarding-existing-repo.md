# Onboard an existing repository

`host/onboard-project.ps1` adds an existing Git worktree to the local relay workflow. It creates a bare relay beside the project, configures a `local-relay` remote, and copies the relay handoff templates without replacing files that already exist.

## Safe preview

```powershell
pwsh -NoProfile -File .\host\onboard-project.ps1 `
  -RepoPath C:\src\my-project `
  -BareRoot C:\agy-relays `
  -DryRun
```

`-DryRun` prints the planned operations and does not create the bare repository, remote, or `.relay` files.

## Apply onboarding

```powershell
pwsh -NoProfile -File .\host\onboard-project.ps1 `
  -RepoPath C:\src\my-project `
  -BareRoot C:\agy-relays
```

Use `-ProjectName` when the relay directory should use a name different from the worktree. Use `-Branch` for a repository whose current checkout is detached. Add `-SkipPush` when the initial branch must remain local.

The script preserves existing `.relay/SPEC.md`, `.relay/STATE.md`, and `.relay/PITFALLS.md`. It warns when `.gitattributes` uses `filter=lfs` because a local bare relay does not provide LFS object storage. Keep credentials, generated state, and VM artifacts outside the repository or in the existing Git ignore rules.

After onboarding, use `host/handoff-snapshot.ps1` on Windows or source `guest/relay-functions.sh` and call `relay-snapshot` in the guest. Both create a `relay/wip` snapshot with a local backup ref and scan staged content before an optional safe push.
