[CmdletBinding()]
param(
    [string]$RepoPath = '.',
    [Alias('Remote')][string]$RemoteName = 'local-relay',
    [Alias('LogFile')][string]$LogPath,
    [string[]]$LogTail,
    [ValidateRange(1,2147483647)][int]$MaxFileMB = 10,
    [switch]$SkipPush,
    [switch]$CopyPrompt
)

$ErrorActionPreference = 'Stop'
$promptText = @'
请接手当前任务，严格按以下步骤执行：
1. 先阅读 `.relay/STATE.md`、`.relay/SPEC.md` 和 `.relay/PITFALLS.md`。
2. 运行 `git status` 与 `git log -n 5 --stat` 核对磁盘真实状态（如与 STATE.md 不一致，以磁盘真实代码为准）。
3. 不要回滚或清空当前未完成/未提交的改动，除非已定位到它导致明确报错。
4. 先用 3 条要点复述你理解的当前断点与下一步修改计划，确认无误后再开始改代码。
'@

# Redact before taking the tail, so a key crossing the line limit stays hidden.
$secret = [regex](@(
    '(?s:-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----.*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|\z))'
    'ya29\.[A-Za-z0-9._-]+|1//[A-Za-z0-9._-]+'
    '(?:gh[pousr]_|github_pat_)[A-Za-z0-9_]{20,}'
    '(?:glpat-|sk-ant-|sk-proj-|sk-)[A-Za-z0-9_-]{20,}'
    'AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9-]{10,}'
    'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'
    '(?i:(?<![a-z0-9+.-])[0-9+.-]*[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s:@]+@)'
    '(?i:Bearer\s+[A-Za-z0-9._+/=-]{12,})'
    '(?i:(?:api[_-]?key|client[_-]?secret|access[_-]?key|refresh[_-]?token|cookie|session[_-]?id|token|password)\s*[:=]\s*[''"]?[^\s''",;]{8,})'
) -join '|')
$blockedName = '^(?:\.env(?:\..*)?|.*\.(?:pem|key|p12|pfx)|id_ed25519.*|.*credential.*|vm-cred\.dpapi|state\.json|quota\.json|quota-history\.csv|config\.json)$'

function Invoke-RelayGit {
    & git --no-optional-locks --literal-pathspecs -c core.quotePath=false -C $repo @args
    if ($LASTEXITCODE) { throw "Git $($args[0]) failed (exit $LASTEXITCODE)." }
}

# Windows PowerShell adds CRLF to native pipelines. Git expects exact NUL or LF records.
function Invoke-GitRecords([string]$arguments, [string]$records) {
    $info = [Diagnostics.ProcessStartInfo]::new('git.exe', $arguments)
    $info.WorkingDirectory = $repo
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $process = [Diagnostics.Process]::Start($info)
    try {
        $result = $process.StandardOutput.ReadToEndAsync()
        $bytes = $utf8.GetBytes($records)
        try { $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length) }
        finally { $process.StandardInput.Close() }
        $process.WaitForExit()
        if ($process.ExitCode) { throw "Git $arguments failed (exit $($process.ExitCode))." }
        $result.GetAwaiter().GetResult()
    } finally { $process.Dispose() }
}

function Show-Continuation {
    Write-Output $promptText
    if ($CopyPrompt) { Set-Clipboard -Value $promptText }
}

function Write-RelayState([string]$condition) {
    $dir = Join-Path $repo '.relay'
    $file = Join-Path $dir 'STATE.md'
    foreach ($path in $dir,$file) {
        if ((Get-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Refusing to write through a linked .relay or STATE.md.'
        }
    }
    $notes = if ([IO.File]::Exists($file)) {
        [regex]::Replace([IO.File]::ReadAllText($file), '(?ms)^<!-- relay-snapshot -->\r?\n.*?^<!-- /relay-snapshot -->\r?\n?', '')
    }
    $log = if ($LogPath) { [IO.File]::ReadAllText((Get-Item -LiteralPath $LogPath).FullName) }
           elseif ($LogTail) { $LogTail -join "`n" }
           elseif ($head) { (Invoke-RelayGit log -5 --oneline) -join "`n" }
    $status = @(Invoke-RelayGit status --short --untracked-files=all)
    $conflicts = @(Invoke-RelayGit diff --name-only --diff-filter=U)
    $lines = @('<!-- relay-snapshot -->', "Git state: $condition", "HEAD: $head", '## Conflicts')
    $lines += @($conflicts | Select-Object -First 20)
    $lines += '## git status --short'
    $lines += @($status | Select-Object -First 30)
    $lines += '## Log tail'
    $safeLog = if ([string]::IsNullOrEmpty([string]$log)) { '' } else { $secret.Replace([string]$log,'[REDACTED]') }
    $lines += @($safeLog -split '\r\n?|\n' | Select-Object -Last 20)
    $lines += '<!-- /relay-snapshot -->'
    if ($notes) {
        $lines += @($secret.Replace($notes.TrimEnd(),'[REDACTED]') -split '\r\n?|\n' | Select-Object -First (80 - $lines.Count))
    }
    $null = [IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText($file, $secret.Replace(($lines -join "`n"),'[REDACTED]') + "`n", $utf8)
}

function Test-CachedSecrets {
    # Include binary-marked paths, and never pass the diff through a textconv filter.
    $patch = (Invoke-RelayGit diff --cached --text --no-ext-diff --no-textconv --no-color --no-renames) -join "`n"
    if ($secret.IsMatch($patch)) { throw 'BLOCKED: secret in git diff --cached. Remove it before taking a snapshot.' }
}

function Get-SnapshotPaths {
    $records = (Invoke-RelayGit status --short -z --untracked-files=all --no-renames) -join "`n"
    $staged = [Collections.Generic.List[string]]::new()
    $blocked = [Collections.Generic.HashSet[string]]::new()
    $restaging = $false
    foreach ($entry in $records.Split([char]0)) {
        if (-not $entry) { continue }
        $path = $entry.Substring(3)
        $name = [IO.Path]::GetFileName($path)
        if ($name -match $blockedName -and $name -notin '.env.example','.env.sample','.env.template') {
            $null = $blocked.Add($path)
        }
        if ($entry[0] -notin ' ','?','D') {
            $staged.Add($path)
            if ($entry[1] -ne ' ' -or $path -eq '.relay/STATE.md') { $restaging = $true }
        }
        if ($entry[1] -ne ' ') {
            $item = Get-Item -Force -LiteralPath (Join-Path $repo $path) -ErrorAction SilentlyContinue
            if ($item.Length -gt $maxBytes) { $null = $blocked.Add($path) }
            $path
        }
    }
    if ($staged.Count) {
        # A partially staged file can be larger than its working copy.
        $requests = ($staged | ForEach-Object { ":$_" }) -join [char]0
        $sizes = (Invoke-GitRecords 'cat-file -z --batch-check=%(objectsize)' ($requests + [char]0)).Split([char]10)
        for ($i=0; $i -lt $staged.Count; $i++) {
            if ([long]$sizes[$i] -gt $maxBytes) { $null = $blocked.Add($staged[$i]) }
        }
    }
    if ($blocked.Count) {
        throw ('BLOCKED: restricted path or file over ' + $MaxFileMB + ' MB: ' + ($blocked -join ', '))
    }
    if ($restaging) { Test-CachedSecrets }
}

$repo = (Get-Item -LiteralPath $RepoPath).FullName
$maxBytes = [long]$MaxFileMB * 1MB
$utf8 = [Text.UTF8Encoding]::new($false)
$oldEncoding = [Console]::OutputEncoding
$oldSmudge = $env:GIT_LFS_SKIP_SMUDGE
$originalIndex = $env:GIT_INDEX_FILE
$scratch = $null
try {
    [Console]::OutputEncoding = $utf8
    $env:GIT_LFS_SKIP_SMUDGE = '1'
    $repo = [IO.Path]::GetFullPath((Invoke-RelayGit rev-parse --show-toplevel))
    $gitDir = Invoke-RelayGit rev-parse --absolute-git-dir
    $head = & git -C $repo rev-parse -q --verify HEAD
    $branch = & git -C $repo symbolic-ref -q HEAD
    $problems = @(
        if (-not $branch) { 'detached HEAD' }
        foreach ($flag in 'rebase-merge','rebase-apply','MERGE_HEAD','index.lock') {
            if (Test-Path -LiteralPath (Join-Path $gitDir $flag)) { ".git/$flag" }
        }
        if (Invoke-RelayGit ls-files -u) { 'unmerged paths' }
        if ((Invoke-RelayGit worktree list --porcelain) -contains 'branch refs/heads/relay/wip') {
            'relay/wip checked out'
        }
    )
    if ($problems) {
        $condition = $problems -join ', '
        Write-RelayState $condition
        Write-Warning "Paused ($condition). Review .relay/STATE.md and git status. Finish the Git operation or switch to a work branch, then retry. No commit or push."
        Show-Continuation
        return
    }

    # Seed a private index from the operator's index. Never stage into their real one.
    $previous = & git -C $repo rev-parse -q --verify refs/heads/relay/wip
    $index = Invoke-RelayGit rev-parse --path-format=absolute --git-path index
    $scratch = Join-Path $gitDir ('relay-' + [guid]::NewGuid().ToString('N'))
    $env:GIT_INDEX_FILE = "$scratch.index"
    if ([IO.File]::Exists($index)) { [IO.File]::Copy($index, $env:GIT_INDEX_FILE) }
    $paths = @(Get-SnapshotPaths)
    Write-RelayState 'snapshot'
    if ($paths -cnotcontains '.relay/STATE.md') { $paths += '.relay/STATE.md' }
    [IO.File]::WriteAllText("$scratch.paths", ($paths -join [char]0) + [char]0, $utf8)
    Invoke-RelayGit add "--pathspec-from-file=$scratch.paths" --pathspec-file-nul
    Test-CachedSecrets

    $tree = Invoke-RelayGit write-tree
    $parent = @()
    if ($head) { $parent = @('-p',$head) }
    $commit = Invoke-RelayGit commit-tree $tree @parent -m 'Relay work in progress'
    $zero = '0' * $commit.Length
    if (-not $previous) { $previous = $zero }
    $transaction = @()
    if ($head) {
        do {
            $backup = 'refs/relay-backup/' + (Get-Date -Format 'yyyyMMdd-HHmmss')
            & git -C $repo show-ref --quiet --verify $backup
            $taken = $LASTEXITCODE -eq 0
            if ($taken) { Start-Sleep -Milliseconds 250 }
        } while ($taken)
        $transaction += "verify HEAD $head", "create $backup $head"
    } else { $transaction += "verify HEAD $zero" }
    $transaction += "update refs/heads/relay/wip $commit $previous"
    $null = Invoke-GitRecords 'update-ref --stdin' (($transaction -join "`n") + "`n")
    if ($head) { "BACKUP=$backup" }
    "SNAPSHOT=relay/wip $commit"
    if (-not $SkipPush) {
        if ($RemoteName.StartsWith('-') -or @(Invoke-RelayGit remote) -cnotcontains $RemoteName) {
            throw 'Relay remote not configured. Local snapshot retained.'
        }
        Invoke-RelayGit push --force-with-lease $RemoteName relay/wip
    }
    Show-Continuation
} finally {
    $env:GIT_INDEX_FILE = $originalIndex
    $env:GIT_LFS_SKIP_SMUDGE = $oldSmudge
    [Console]::OutputEncoding = $oldEncoding
    if ($scratch) {
        foreach ($suffix in '.paths','.index','.index.lock') { [IO.File]::Delete($scratch + $suffix) }
    }
}
