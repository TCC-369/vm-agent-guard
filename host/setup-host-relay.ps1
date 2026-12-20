[CmdletBinding()]
param(
    [string]$Repo = 'project',
    [ValidateRange(1, 100000)][int]$Slots = 3,
    [string]$RootDir = 'RelayWorkers',
    [string]$BareRoot = '',
    [string]$GitExe = 'git.exe',
    [string]$GatewayHost = '127.0.0.1',
    [ValidateRange(1, 65535)][int]$GatewayPort = 3425,
    [string]$WslDistro = 'Ubuntu-24.04',
    [switch]$SkipCodexSmoke,
    [switch]$SkipStart,
    [switch]$SkipWslCheck,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
if ($Repo -notmatch '^[a-zA-Z0-9_-]+$') {
    throw "Invalid -Repo name '$Repo' (allowed: letters, digits, underscore, hyphen)."
}
$script:Root = [IO.Path]::GetFullPath($RootDir)
$script:RepoRoot = Join-Path $script:Root $Repo
$script:Git = $GitExe

function Write-Ascii([string]$Text) { [Console]::WriteLine($Text) }
function Invoke-Git {
    param([string[]]$Arguments, [string]$WorkingDirectory = '', [switch]$AllowFailure)
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($WorkingDirectory) { $out = & $script:Git -C $WorkingDirectory @Arguments 2>&1 }
        else { $out = & $script:Git @Arguments 2>&1 }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    $text = ($out | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
    if ($code -ne 0 -and -not $AllowFailure) { throw "git $($Arguments -join ' ') failed ($code): $text" }
    return [pscustomobject]@{ Code = $code; Text = $text; Lines = @($out) }
}
function Read-RelayConfig {
    $candidates = @((Join-Path $PSScriptRoot 'config.json'), (Join-Path (Split-Path $PSScriptRoot -Parent) 'config.json'))
    $path = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $BareRoot -and $path) {
        $config = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($config.bare_root) { $script:BareRoot = [string]$config.bare_root }
        elseif ($config.relay -and $config.relay.bare_root) { $script:BareRoot = [string]$config.relay.bare_root }
        elseif ($config.bare_repo) { $script:BareRoot = Split-Path -Parent ([string]$config.bare_repo) }
    } else {
        $script:BareRoot = $BareRoot
    }
    if (-not $script:BareRoot) { $script:BareRoot = Join-Path $script:Root 'bare' }
    $script:BareRoot = [IO.Path]::GetFullPath($script:BareRoot)
}
function Find-Codex {
    $apps = Get-ChildItem 'C:\Program Files\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($apps) { return $apps[0].FullName }
    $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
    if ($pkg -and $pkg.InstallLocation) {
        $candidate = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    $cmds = @(Get-Command codex.exe -All -ErrorAction SilentlyContinue)
    foreach ($c in $cmds) {
        if ($c.Source -and $c.Source -notmatch 'CodexCLI-Isolated') { return $c.Source }
    }
    return $null
}
function Add-SafeDirectory([string]$Directory) {
    $norm = $Directory.Replace('\', '/')
    $existing = @(Invoke-Git @('config', '--global', '--get-all', 'safe.directory') -AllowFailure).Lines
    if ($existing -notcontains $norm -and $existing -notcontains $Directory) {
        $null = Invoke-Git @('config', '--global', '--add', 'safe.directory', $norm)
    }
}

# --- Stage A: Pre-flight Doctor ---
Read-RelayConfig
if (-not (Test-Path -LiteralPath $script:Root)) { New-Item -ItemType Directory -Force -Path $script:Root | Out-Null }
$driveName = [IO.Path]::GetPathRoot($script:Root).TrimEnd('\', ':')
$free = (Get-PSDrive -Name $driveName -ErrorAction Stop).Free
if ($free -lt 5GB) { throw "RootDir needs at least 5 GB free: $script:Root" }
$bare = Join-Path $script:BareRoot "$Repo.git"
if (-not (Test-Path -LiteralPath (Join-Path $bare 'HEAD') -PathType Leaf)) { throw "Bare repository is missing: $bare" }

if (-not $SkipWslCheck) {
    $tcp = [Net.Sockets.TcpClient]::new()
    try { $tcp.Connect($GatewayHost, $GatewayPort) } catch { throw "Gateway TCP probe failed for ${GatewayHost}:${GatewayPort}." } finally { $tcp.Dispose() }
    $ccacheOut = & wsl.exe -d $WslDistro -- command -v ccache 2>&1
    if ($LASTEXITCODE -ne 0) { Write-Ascii "WARNING: ccache not found in WSL ($WslDistro). Install with: sudo apt-get install -y ccache" }
    else { Write-Ascii "ccache=$($ccacheOut -join ' ')" }
}

$codex = Find-Codex
if (-not $SkipCodexSmoke) {
    if (-not $codex) { throw 'codex.exe was not found.' }
    $oldHome = $env:CODEX_HOME
    $env:CODEX_HOME = Join-Path $env:USERPROFILE '.codex'
    try {
        $smoke = & $codex -c model_provider=magpie -c model_reasoning_effort=xhigh exec --dangerously-bypass-approvals-and-sandbox 'echo ok' 2>&1
    } finally { $env:CODEX_HOME = $oldHome }
    $smokeText = ($smoke | ForEach-Object { [string]$_ }) -join "`n"
    if ($smokeText -notmatch '(?i)provider:\s*magpie' -or $smokeText -notmatch '(?m)^ok\s*$') {
        throw "Codex smoke test failed: $smokeText"
    }
    Write-Ascii "codex_smoke=PASS path=$codex"
}

if ($DryRun) {
    Write-Ascii "DRY-RUN repo=$Repo slots=$Slots bare=$bare root=$script:Root"
    return
}

# --- Stage B: Shared Object Store (git worktree) ---
$env:GIT_LFS_SKIP_SMUDGE = '1'
New-Item -ItemType Directory -Force -Path $script:RepoRoot | Out-Null
Add-SafeDirectory $bare
$slot1 = Join-Path $script:RepoRoot 'slot-1'
if (-not (Test-Path -LiteralPath (Join-Path $slot1 '.git'))) {
    $null = Invoke-Git @('clone', '-o', 'local-relay', $bare, $slot1)
}
Add-SafeDirectory $slot1
$remoteRes = Invoke-Git @('remote', 'get-url', 'local-relay') $slot1 -AllowFailure
if ($remoteRes.Code -ne 0) {
    $null = Invoke-Git @('remote', 'add', 'local-relay', $bare) $slot1
} elseif ($remoteRes.Text.Trim() -ne $bare -and $remoteRes.Text.Trim() -ne $bare.Replace('\', '/')) {
    $null = Invoke-Git @('remote', 'set-url', 'local-relay', $bare) $slot1
}
$headRes = Invoke-Git @('rev-parse', '--verify', 'HEAD') $slot1 -AllowFailure
$baseCommit = $headRes.Text.Trim()
if ($baseCommit -notmatch '^[0-9a-f]{40}$') {
    $null = Invoke-Git @('commit', '--allow-empty', '-m', 'chore: initialize relay base') $slot1
    $baseCommit = (Invoke-Git @('rev-parse', 'HEAD') $slot1).Text.Trim()
}
for ($n = 2; $n -le $Slots; $n++) {
    $slot = Join-Path $script:RepoRoot "slot-$n"
    if (-not (Test-Path -LiteralPath (Join-Path $slot '.git'))) {
        $null = Invoke-Git @('worktree', 'add', '--detach', $slot, $baseCommit) $slot1
    }
    Add-SafeDirectory $slot
}

$pool = [ordered]@{
    repo = $Repo
    slots = $Slots
    bare_root = $script:BareRoot
    root_dir = $script:Root
    git_exe = $GitExe
    gateway_host = $GatewayHost
    gateway_port = $GatewayPort
    wsl_distro = $WslDistro
}
[IO.File]::WriteAllText((Join-Path $script:RepoRoot 'pool.json'), ($pool | ConvertTo-Json -Depth 4) + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))

# --- Stage C: Generate runtime scripts & post-receive hook ---
$bin = Join-Path $script:Root 'bin'
New-Item -ItemType Directory -Force -Path $bin | Out-Null
$bom = [Text.UTF8Encoding]::new($true)

$workerCode = @'
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][ValidateRange(1, 100000)][int]$Slot,
    [switch]$Once,
    [ValidateRange(1, 60)][int]$PollSeconds = 5,
    [ValidateRange(5, 120)][int]$HeartbeatSeconds = 15,
    [ValidateRange(0, 1440)][int]$IdleExitMinutes = 30,
    [ValidateRange(1, 1440)][int]$DefaultTimeoutMinutes = 30
)
$ErrorActionPreference = 'Stop'
$RootDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Join-Path $RootDir $Repo
$WorkDir = Join-Path $RepoRoot "slot-$Slot"
$PoolPath = Join-Path $RepoRoot 'pool.json'
$LogDir = Join-Path $RepoRoot 'logs'
$LogPath = Join-Path $LogDir "worker-$Slot.log"
$PidPath = Join-Path $LogDir "worker-$Slot.pid"
$MetricsPath = Join-Path $LogDir 'metrics.jsonl'
$Branch = "relay/slot-$Slot"
$RemoteRef = "refs/remotes/local-relay/$Branch"
$StatusRef = "refs/heads/relay-status/slot-$Slot"
$ControlRef = "refs/heads/relay-control/slot-$Slot"
$LockRef = "refs/heads/relay-lock/slot-$Slot"
$env:GIT_LFS_SKIP_SMUDGE = '1'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

if (-not (Test-Path -LiteralPath $PoolPath -PathType Leaf)) {
    throw "Missing pool.json: $PoolPath"
}
$Pool = Get-Content -LiteralPath $PoolPath -Raw -Encoding UTF8 | ConvertFrom-Json
$GitExe = if ($Pool.git_exe) { [string]$Pool.git_exe } else { 'git.exe' }
$BarePath = Join-Path ([string]$Pool.bare_root) "$Repo.git"
if (-not (Test-Path -LiteralPath (Join-Path $BarePath 'HEAD') -PathType Leaf)) {
    throw "Missing bare repository: $BarePath"
}

function Rotate-LogIfNeeded {
    if (-not (Test-Path -LiteralPath $LogPath -PathType Leaf)) { return }
    try {
        if ((Get-Item -LiteralPath $LogPath).Length -gt 2MB) {
            $keep = @(Get-Content -LiteralPath $LogPath -Tail 2000 -ErrorAction SilentlyContinue)
            [IO.File]::WriteAllText($LogPath, ($keep -join [Environment]::NewLine) + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
        }
    } catch {}
}

function Write-WorkerLog([string]$Text) {
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $line = "[$stamp] [Slot-$Slot] $Text"
    [IO.File]::AppendAllText($LogPath, $line + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
    # Rotate during long-running tasks as soon as the log crosses 2 MB.
    Rotate-LogIfNeeded
}

function Append-Metric {
    param([string]$Mode, [double]$DurationSec, [int]$TokensUsed, [int]$FilesChanged, [string]$Status)
    $entry = [ordered]@{
        ts = (Get-Date).ToUniversalTime().ToString('o')
        repo = $Repo
        slot = $Slot
        mode = $Mode
        duration_sec = [math]::Round($DurationSec, 1)
        tokens_used = $TokensUsed
        files_changed = $FilesChanged
        status = $Status
    } | ConvertTo-Json -Compress
    [IO.File]::AppendAllText($MetricsPath, $entry + "`n", [Text.UTF8Encoding]::new($false))
}

function Invoke-GitBare {
    param([Parameter(Mandatory)][string[]]$Arguments, [string]$InputText = '')
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $GitExe
    $psi.Arguments = '--git-dir "' + $BarePath + '" ' + (($Arguments | ForEach-Object {
        if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
    }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    if ($InputText -ne '') {
        $bytes = [Text.Encoding]::UTF8.GetBytes($InputText)
        $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    }
    $p.StandardInput.BaseStream.Flush()
    $p.StandardInput.BaseStream.Close()
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) {
        throw "git --git-dir $BarePath $($Arguments -join ' ') failed ($($p.ExitCode)): $err $out"
    }
    return $out.Trim()
}

function Invoke-GitWork {
    param([Parameter(Mandatory)][string[]]$Arguments, [switch]$AllowFailure)
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $out = & $GitExe -C $WorkDir @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    $text = ($out | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
    if ($code -ne 0 -and -not $AllowFailure) {
        throw "git -C $WorkDir $($Arguments -join ' ') failed ($code): $text"
    }
    return [pscustomobject]@{ Code = $code; Text = $text }
}

function Publish-RelayStatus([string]$State) {
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $header = "SLOT-$Slot STATUS: $State | $stamp"
    $tail = @()
    if (Test-Path -LiteralPath $LogPath -PathType Leaf) {
        $tail = @(Get-Content -LiteralPath $LogPath -Tail 30 -ErrorAction SilentlyContinue)
    }
    $payload = (@($header, '---') + $tail) -join "`n"
    $payload += "`n"
    $blobHash = Invoke-GitBare -Arguments @('hash-object', '-w', '--stdin') -InputText $payload
    $treeEntry = "100644 blob $blobHash`tstatus.txt`n"
    $treeHash = Invoke-GitBare -Arguments @('mktree') -InputText $treeEntry
    # Orphan commit ONLY (never pass -p) so status refs never bloat bare repo objects.
    $commitHash = Invoke-GitBare -Arguments @('commit-tree', $treeHash) -InputText "relay-status slot-$Slot $State $stamp`n"
    $null = Invoke-GitBare -Arguments @('update-ref', $StatusRef, $commitHash)
}

function Get-SessionIdFromLines([string[]]$Lines) {
    foreach ($line in $Lines) {
        $m = [regex]::Match([string]$line, '(?i)session\s+id\s*:\s*([A-Za-z0-9_-]+)')
        if ($m.Success) { return $m.Groups[1].Value }
    }
    return ''
}

function Get-TokensUsedFromLines([string[]]$Lines) {
    for ($i = $Lines.Count - 1; $i -ge 0; $i--) {
        $l = ([string]$Lines[$i]).Trim()
        if ($l -match '(?i)(?:tokens[_ ]used|total[_ ]tokens)\s*[:=]?\s*([0-9][0-9,]*)') {
            return [int]($Matches[1] -replace ',', '')
        }
        if ($l -match '(?i)^tokens\s+used$' -and ($i + 1) -lt $Lines.Count) {
            $nxt = ([string]$Lines[$i + 1]).Trim()
            if ($nxt -match '^([0-9][0-9,]*)$') { return [int]($Matches[1] -replace ',', '') }
        }
    }
    return 0
}

function Get-TaskTimeoutSeconds([string]$TaskFile, [int]$DefaultMinutes) {
    $defaultSec = $DefaultMinutes * 60
    if (-not (Test-Path -LiteralPath $TaskFile -PathType Leaf)) { return $defaultSec }
    foreach ($line in @(Get-Content -LiteralPath $TaskFile -TotalCount 5 -ErrorAction SilentlyContinue)) {
        $m = [regex]::Match(([string]$line).Trim(), '(?i)^Timeout\s*:\s*([1-9][0-9]*)\s*([smh]?)$')
        if ($m.Success) {
            $n = [int]$m.Groups[1].Value
            $u = $m.Groups[2].Value.ToLowerInvariant()
            if ($u -eq 's') { return [math]::Max(1, $n) }
            if ($u -eq 'h') { return $n * 3600 }
            return $n * 60
        }
    }
    return $defaultSec
}

function Test-CancelRequested {
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $GitExe --git-dir $BarePath show-ref --verify --quiet $ControlRef 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    } finally { $ErrorActionPreference = $old }
}

function Clear-BareRef([string]$RefName) {
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        & $GitExe --git-dir $BarePath update-ref -d $RefName 2>&1 | Out-Null
    } finally { $ErrorActionPreference = $old }
}

function Get-RemoteBranchSha {
    # A post-receive wake-up can race the worktree's Git metadata becoming
    # visible. Treat a transient remote probe failure as idle and retry on the
    # next poll instead of terminating the worker.
    $res = Invoke-GitWork -Arguments @('ls-remote', '--heads', 'local-relay', "refs/heads/$Branch") -AllowFailure
    if ($res.Code -ne 0) {
        $direct = Invoke-GitBare -Arguments @('rev-parse', "refs/heads/$Branch") -InputText ''
        if ($direct -match '^[0-9a-f]{40}$') { return $direct.Trim() }
        return ''
    }
    if ([string]::IsNullOrWhiteSpace($res.Text)) { return '' }
    $first = ($res.Text -split '\r?\n' | Where-Object { $_ -match '\S' } | Select-Object -First 1)
    if ($first -match '^([0-9a-f]{40})\s+') { return $Matches[1] }
    return ''
}

# Stale-PID-safe single-instance lock
if (Test-Path -LiteralPath $PidPath -PathType Leaf) {
    $oldPid = 0
    [int]::TryParse((Get-Content -LiteralPath $PidPath -Raw -ErrorAction SilentlyContinue), [ref]$oldPid) | Out-Null
    if ($oldPid -gt 0 -and $oldPid -ne $PID) {
        $existing = Get-Process -Id $oldPid -ErrorAction SilentlyContinue
        if ($existing -and $existing.ProcessName -match 'powershell|pwsh') {
            exit 0
        }
    }
}
[IO.File]::WriteAllText($PidPath, "$PID`n", [Text.UTF8Encoding]::new($false))

$lastProcessedSha = ''
$lastHeartbeat = [DateTime]::UtcNow.AddSeconds(-$HeartbeatSeconds)
$lastActivity = [DateTime]::UtcNow
$stateFile = Join-Path $LogDir "worker-$Slot.sha"
# Do not trust a persisted SHA when a worker is woken after stop-pool. The
# receiving hook may have force-updated the slot branch while the old worker
# was being terminated. Re-probe the branch once at startup, then persist the
# resulting SHA after the task is handled.

try {
    Rotate-LogIfNeeded
    Write-WorkerLog "Worker started, listening on local-relay/$Branch"
    Publish-RelayStatus 'IDLE'
    $lastHeartbeat = [DateTime]::UtcNow

    while ($true) {
        $remoteSha = Get-RemoteBranchSha
        if ($remoteSha -and $remoteSha -ne $lastProcessedSha) {
            $fetch = Invoke-GitWork -Arguments @('fetch', 'local-relay', "+refs/heads/${Branch}:refs/remotes/local-relay/${Branch}")
            if ($fetch.Code -ne 0) { throw $fetch.Text }

            # Model-agnostic task detection: prefer .relay/TASK.md, fallback to legacy .relay/CODEX_TASK.md
            $taskRel = ''
            if ((Invoke-GitWork -Arguments @('cat-file', '-e', "${RemoteRef}:.relay/TASK.md") -AllowFailure).Code -eq 0) {
                $taskRel = '.relay/TASK.md'
            } elseif ((Invoke-GitWork -Arguments @('cat-file', '-e', "${RemoteRef}:.relay/CODEX_TASK.md") -AllowFailure).Code -eq 0) {
                $taskRel = '.relay/CODEX_TASK.md'
            }
            if (-not $taskRel) {
                $lastProcessedSha = $remoteSha
                [IO.File]::WriteAllText($stateFile, "$remoteSha`n", [Text.UTF8Encoding]::new($false))
                Publish-RelayStatus 'IDLE'
                $lastHeartbeat = [DateTime]::UtcNow
                if ($Once) { break }
                Start-Sleep -Seconds $PollSeconds
                continue
            }

            $taskStart = [DateTime]::UtcNow
            $lastActivity = $taskStart
            Rotate-LogIfNeeded

            $checkout = Invoke-GitWork -Arguments @('checkout', '-f', '-B', $Branch, $RemoteRef)
            if ($checkout.Code -ne 0) { throw $checkout.Text }

            $taskPath = Join-Path $WorkDir ($taskRel -replace '/', '\')
            $resultRel = if ($taskRel -eq '.relay/TASK.md') { '.relay/RESULT.md' } else { '.relay/CODEX_RESULT.md' }
            $sessionPath = Join-Path $WorkDir '.relay\LAST_SESSION_ID'
            $modeResume = $false
            if (Test-Path -LiteralPath $taskPath -PathType Leaf) {
                $firstLine = [string](Get-Content -LiteralPath $taskPath -TotalCount 1 -ErrorAction SilentlyContinue)
                $modeResume = ($firstLine -match '(?i)^Mode:\s*resume\s*$')
            }
            $sessionId = ''
            if ($modeResume -and (Test-Path -LiteralPath $sessionPath -PathType Leaf)) {
                $sessionId = (Get-Content -LiteralPath $sessionPath -Raw -ErrorAction SilentlyContinue).Trim()
            }
            $modeLabel = if ($modeResume -and $sessionId) { 'resume' } else { 'fresh' }

            $runnerConfig = Join-Path $RootDir 'bin\runner.config.ps1'
            if (-not (Test-Path -LiteralPath $runnerConfig -PathType Leaf)) {
                throw "Missing runner config: $runnerConfig"
            }

            $shortPrompt = "Read ${taskRel} and execute it. For any WSL2 C++/CMake/Ninja build, use native persistent path ~/${Repo}-build-${Slot} (never /tmp or /mnt/d) and wrap it with: flock /tmp/relay-wsl-build.lock ninja -C ~/${Repo}-build-${Slot} -j 4 (skip if no build graph). Ignore /backend-api/codex/models 401 noise. Write ${resultRel} strictly <= 500 chars with 4 sections: 改动文件列表, 核心变更点（3-5条）, 编译/测试命令与 Pass/Fail 结果, 未解决风险/阻塞点 (no big compile logs). Do NOT delete ${taskRel} yourself; the worker removes it automatically."

            $timeoutSec = Get-TaskTimeoutSeconds $taskPath $DefaultTimeoutMinutes
            Clear-BareRef $ControlRef
            Write-WorkerLog "Starting task ($taskRel) sha=$($remoteSha.Substring(0, 7)) mode=$modeLabel timeout=${timeoutSec}s"
            Publish-RelayStatus 'RUNNING'
            $lastHeartbeat = [DateTime]::UtcNow

            $job = Start-Job -ArgumentList $runnerConfig, $WorkDir, $shortPrompt, $sessionId -ScriptBlock {
                param($ConfigPath, $Directory, $Instruction, $PreviousSession)
                $env:GIT_LFS_SKIP_SMUDGE = '1'
                . $ConfigPath
                Push-Location $Directory
                try {
                    & $RunnerCmd $Directory $Instruction $PreviousSession 2>&1
                } finally {
                    Pop-Location
                }
            }

            $allLines = New-Object System.Collections.Generic.List[string]
            $abortReason = ''
            while ($job.State -eq 'Running') {
                Wait-Job -Job $job -Timeout ([math]::Min($HeartbeatSeconds, 5)) | Out-Null
                $chunk = @(Receive-Job -Job $job 2>&1)
                foreach ($item in $chunk) {
                    $s = [string]$item
                    if (-not [string]::IsNullOrWhiteSpace($s)) {
                        $allLines.Add($s)
                        Write-WorkerLog "[Runner] $s"
                    }
                }
                if ($job.State -eq 'Running') {
                    if (Test-CancelRequested) {
                        $abortReason = 'CANCELLED'
                        Write-WorkerLog "Remote CANCEL signal detected on $ControlRef; stopping runner"
                        Stop-Job -Job $job -ErrorAction SilentlyContinue
                        break
                    }
                    if (([DateTime]::UtcNow - $taskStart).TotalSeconds -ge $timeoutSec) {
                        $abortReason = 'TIMEOUT'
                        Write-WorkerLog "Hard timeout (${timeoutSec}s) exceeded; stopping runner"
                        Stop-Job -Job $job -ErrorAction SilentlyContinue
                        break
                    }
                    if (([DateTime]::UtcNow - $lastHeartbeat).TotalSeconds -ge $HeartbeatSeconds) {
                        Publish-RelayStatus 'RUNNING'
                        $lastHeartbeat = [DateTime]::UtcNow
                    }
                }
            }
            $finalChunk = @(Receive-Job -Job $job 2>&1)
            foreach ($item in $finalChunk) {
                $s = [string]$item
                if (-not [string]::IsNullOrWhiteSpace($s)) {
                    $allLines.Add($s)
                    Write-WorkerLog "[Runner] $s"
                }
            }
            $jobState = $job.State
            $jobError = $null
            if ($job.ChildJobs.Count -gt 0) { $jobError = $job.ChildJobs[0].JobStateInfo.Reason }
            Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
            $tokensUsed = Get-TokensUsedFromLines $allLines.ToArray()
            $elapsedSec = ([DateTime]::UtcNow - $taskStart).TotalSeconds

            if ($abortReason) {
                Clear-BareRef $ControlRef
                Clear-BareRef $LockRef
                $tailLines = @($allLines.ToArray() | Select-Object -Last 20) -join "`n"
                $abortMd = "## Status: $abortReason`n`n- Slot: $Slot`n- Elapsed: $([math]::Round($elapsedSec, 1))s (limit ${timeoutSec}s)`n- Tokens: $tokensUsed`n`n## Tail Log`n``````text`n$tailLines`n```````n"
                New-Item -ItemType Directory -Force -Path (Join-Path $WorkDir '.relay') | Out-Null
                [IO.File]::WriteAllText((Join-Path $WorkDir ($resultRel -replace '/', '\')), $abortMd, [Text.UTF8Encoding]::new($false))
                foreach ($tf in @((Join-Path $WorkDir '.relay\TASK.md'), (Join-Path $WorkDir '.relay\CODEX_TASK.md'))) {
                    if (Test-Path -LiteralPath $tf -PathType Leaf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
                }
                $null = Invoke-GitWork -Arguments @('add', '-A', '--', ':!.relay/LAST_SESSION_ID', ':!.relay/.last_slot')
                $null = Invoke-GitWork -Arguments @('commit', '--allow-empty', '-m', "relay: slot-$Slot $($abortReason.ToLowerInvariant())")
                $null = Invoke-GitWork -Arguments @('push', 'local-relay', "HEAD:refs/heads/$Branch")
                $pushedSha = (Invoke-GitWork -Arguments @('rev-parse', 'HEAD')).Text.Trim()
                Append-Metric -Mode $modeLabel -DurationSec $elapsedSec -TokensUsed $tokensUsed -FilesChanged 0 -Status $abortReason.ToLowerInvariant()
                $lastProcessedSha = $pushedSha
                $lastActivity = [DateTime]::UtcNow
                [IO.File]::WriteAllText($stateFile, "$pushedSha`n", [Text.UTF8Encoding]::new($false))
                Publish-RelayStatus 'IDLE'
                $lastHeartbeat = [DateTime]::UtcNow
                if ($Once) { break }
                continue
            }

            if ($jobState -eq 'Failed' -or $jobError) {
                Append-Metric -Mode $modeLabel -DurationSec $elapsedSec -TokensUsed $tokensUsed -FilesChanged 0 -Status 'error'
                throw "Runner failed: $jobError"
            }

            $newSession = Get-SessionIdFromLines $allLines.ToArray()
            if ($newSession) {
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $sessionPath) | Out-Null
                [IO.File]::WriteAllText($sessionPath, $newSession + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
            } elseif (-not $modeResume -and (Test-Path -LiteralPath $sessionPath -PathType Leaf)) {
                Remove-Item -LiteralPath $sessionPath -Force -ErrorAction SilentlyContinue
            }

            $resPrimary = Join-Path $WorkDir '.relay\RESULT.md'
            $resLegacy = Join-Path $WorkDir '.relay\CODEX_RESULT.md'
            if (-not (Test-Path -LiteralPath $resPrimary -PathType Leaf) -and -not (Test-Path -LiteralPath $resLegacy -PathType Leaf)) {
                Append-Metric -Mode $modeLabel -DurationSec $elapsedSec -TokensUsed $tokensUsed -FilesChanged 0 -Status 'error'
                throw 'Runner completed without writing .relay/RESULT.md or .relay/CODEX_RESULT.md'
            }
            # Worker always cleans up task files itself (saves agent retries)
            foreach ($tf in @((Join-Path $WorkDir '.relay\TASK.md'), (Join-Path $WorkDir '.relay\CODEX_TASK.md'))) {
                if (Test-Path -LiteralPath $tf -PathType Leaf) { Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue }
            }

            $null = Invoke-GitWork -Arguments @('add', '-A', '--', ':!.relay/LAST_SESSION_ID')
            $null = Invoke-GitWork -Arguments @('commit', '--allow-empty', '-m', "relay: slot-$Slot result")
            $null = Invoke-GitWork -Arguments @('push', 'local-relay', "HEAD:refs/heads/$Branch")
            $pushedSha = (Invoke-GitWork -Arguments @('rev-parse', 'HEAD')).Text.Trim()
            $changedFiles = @((Invoke-GitWork -Arguments @('diff', '--name-only', 'HEAD~1', 'HEAD') -AllowFailure).Text -split '\r?\n' | Where-Object { $_ -match '\S' }).Count
            Append-Metric -Mode $modeLabel -DurationSec $elapsedSec -TokensUsed $tokensUsed -FilesChanged $changedFiles -Status 'ok'
            $lastProcessedSha = $pushedSha
            $lastActivity = [DateTime]::UtcNow
            [IO.File]::WriteAllText($stateFile, "$pushedSha`n", [Text.UTF8Encoding]::new($false))
            Write-WorkerLog "Result pushed to $Branch ($($pushedSha.Substring(0, 7))) tokens=$tokensUsed dur=$([math]::Round($elapsedSec,1))s"
            Publish-RelayStatus 'IDLE'
            $lastHeartbeat = [DateTime]::UtcNow
            if ($Once) { break }
        }
        else {
            if ($Once) { break }
            if ($IdleExitMinutes -gt 0 -and (([DateTime]::UtcNow - $lastActivity).TotalMinutes -ge $IdleExitMinutes)) {
                Write-WorkerLog "Idle timeout (${IdleExitMinutes}m) reached; exiting to free RAM (post-receive will wake on next push)"
                Publish-RelayStatus 'IDLE'
                break
            }
            if (([DateTime]::UtcNow - $lastHeartbeat).TotalSeconds -ge $HeartbeatSeconds) {
                Publish-RelayStatus 'IDLE'
                $lastHeartbeat = [DateTime]::UtcNow
            }
            Start-Sleep -Seconds $PollSeconds
        }
    }
}
catch {
    $errMsg = $_.Exception.Message
    Write-WorkerLog "ERROR $errMsg"
    try { Publish-RelayStatus 'ERROR' } catch {}
    exit 1
}
finally {
    if (Test-Path -LiteralPath $PidPath -PathType Leaf) {
        $curPid = 0
        [int]::TryParse((Get-Content -LiteralPath $PidPath -Raw -ErrorAction SilentlyContinue), [ref]$curPid) | Out-Null
        if ($curPid -eq $PID) {
            Remove-Item -LiteralPath $PidPath -Force -ErrorAction SilentlyContinue
        }
    }
}
'@
$startCode = @'
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][int[]]$Slots
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$WorkerScript = Join-Path $Root 'bin\host-codex-worker.ps1'
if (-not (Test-Path -LiteralPath $WorkerScript -PathType Leaf)) {
    throw "Missing worker script: $WorkerScript"
}
foreach ($slot in ($Slots | Sort-Object -Unique)) {
    if ($slot -lt 1) { throw 'Slots must be positive integers.' }
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$WorkerScript`" -Repo `"$Repo`" -Slot $slot"
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden | Out-Null
}
'@
$stopCode = @'
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Repo)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$RepoRoot = Join-Path $Root $Repo
$LogDir = Join-Path $RepoRoot 'logs'
$PoolPath = Join-Path $RepoRoot 'pool.json'
$GitExe = 'git.exe'
$BarePath = ''
if (Test-Path -LiteralPath $PoolPath -PathType Leaf) {
    $pool = Get-Content -LiteralPath $PoolPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($pool.git_exe) { $GitExe = [string]$pool.git_exe }
    if ($pool.bare_root) { $BarePath = Join-Path ([string]$pool.bare_root) "$Repo.git" }
}

function Publish-Stopped([int]$SlotNumber) {
    if (-not $BarePath -or -not (Test-Path -LiteralPath (Join-Path $BarePath 'HEAD') -PathType Leaf)) { return }
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $payload = "SLOT-$SlotNumber STATUS: STOPPED | $stamp`n---`nStopped by stop-pool.ps1`n"
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $GitExe
    $psi.Arguments = "--git-dir `"$BarePath`" hash-object -w --stdin"
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $b = [Text.Encoding]::UTF8.GetBytes($payload)
    $p.StandardInput.BaseStream.Write($b, 0, $b.Length)
    $p.StandardInput.BaseStream.Flush(); $p.StandardInput.BaseStream.Close()
    $blob = $p.StandardOutput.ReadToEnd().Trim(); $null = $p.StandardError.ReadToEnd(); $p.WaitForExit()
    if ($p.ExitCode -ne 0 -or -not $blob) { return }
    $treeInput = "100644 blob $blob`tstatus.txt`n"
    $treePsi = [Diagnostics.ProcessStartInfo]::new()
    $treePsi.FileName = $GitExe
    $treePsi.Arguments = "--git-dir `"$BarePath`" mktree"
    $treePsi.UseShellExecute = $false; $treePsi.CreateNoWindow = $true
    $treePsi.RedirectStandardInput = $true; $treePsi.RedirectStandardOutput = $true; $treePsi.RedirectStandardError = $true
    $treeProc = [Diagnostics.Process]::Start($treePsi)
    $treeBytes = [Text.Encoding]::UTF8.GetBytes($treeInput)
    $treeProc.StandardInput.BaseStream.Write($treeBytes, 0, $treeBytes.Length)
    $treeProc.StandardInput.BaseStream.Close()
    $tree = $treeProc.StandardOutput.ReadToEnd().Trim(); $null = $treeProc.StandardError.ReadToEnd(); $treeProc.WaitForExit()
    if ($treeProc.ExitCode -ne 0 -or -not $tree) { return }
    $commitInput = "relay-status slot-$SlotNumber STOPPED $stamp`n"
    $commitPsi = [Diagnostics.ProcessStartInfo]::new()
    $commitPsi.FileName = $GitExe
    $commitPsi.Arguments = "--git-dir `"$BarePath`" commit-tree $tree"
    $commitPsi.UseShellExecute = $false; $commitPsi.CreateNoWindow = $true
    $commitPsi.RedirectStandardInput = $true; $commitPsi.RedirectStandardOutput = $true; $commitPsi.RedirectStandardError = $true
    $commitProc = [Diagnostics.Process]::Start($commitPsi)
    $commitBytes = [Text.Encoding]::UTF8.GetBytes($commitInput)
    $commitProc.StandardInput.BaseStream.Write($commitBytes, 0, $commitBytes.Length)
    $commitProc.StandardInput.BaseStream.Close()
    $commit = $commitProc.StandardOutput.ReadToEnd().Trim(); $null = $commitProc.StandardError.ReadToEnd(); $commitProc.WaitForExit()
    if ($commitProc.ExitCode -ne 0 -or -not $commit) { return }
    & $GitExe --git-dir $BarePath update-ref "refs/heads/relay-status/slot-$SlotNumber" $commit | Out-Null
}

foreach ($pidFile in (Get-ChildItem -LiteralPath $LogDir -Filter 'worker-*.pid' -File -ErrorAction SilentlyContinue)) {
    $pidValue = 0
    [int]::TryParse((Get-Content -LiteralPath $pidFile.FullName -Raw -ErrorAction SilentlyContinue), [ref]$pidValue) | Out-Null
    if ($pidValue -gt 0) {
        $proc = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
        if ($proc -and $proc.ProcessName -match 'powershell|pwsh') {
            Stop-Process -Id $pidValue -Force -ErrorAction SilentlyContinue
            for ($wait = 0; $wait -lt 20; $wait++) {
                if (-not (Get-Process -Id $pidValue -ErrorAction SilentlyContinue)) { break }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    Remove-Item -LiteralPath $pidFile.FullName -Force -ErrorAction SilentlyContinue
    $m = [regex]::Match($pidFile.BaseName, '^worker-([1-9][0-9]*)$')
    if ($m.Success) { Publish-Stopped ([int]$m.Groups[1].Value) }
}
'@
[IO.File]::WriteAllText((Join-Path $bin 'host-codex-worker.ps1'), $workerCode + "`r`n", $bom)
[IO.File]::WriteAllText((Join-Path $bin 'start-pool-hidden.ps1'), $startCode + "`r`n", $bom)
[IO.File]::WriteAllText((Join-Path $bin 'stop-pool.ps1'), $stopCode + "`r`n", $bom)

# Pluggable runner config: create ONLY if missing so user customizations persist.
$runner = Join-Path $bin 'runner.config.ps1'
if (-not (Test-Path -LiteralPath $runner -PathType Leaf)) {
    $runnerText = @'
# Default pluggable runner: dynamic native codex.exe + Magpie (replace freely).
function Find-CodexExecutable {
    $apps = Get-ChildItem 'C:\Program Files\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($apps) { return $apps[0].FullName }
    $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
    if ($pkg -and $pkg.InstallLocation) {
        $candidate = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    foreach ($c in @(Get-Command codex.exe -All -ErrorAction SilentlyContinue)) {
        if ($c.Source -and $c.Source -notmatch 'CodexCLI-Isolated') { return $c.Source }
    }
    throw 'codex.exe was not found.'
}

$RunnerCmd = {
    param($WorkDir, $Prompt, $SessionId)
    $realCodex = Find-CodexExecutable
    $env:CODEX_HOME = Join-Path $env:USERPROFILE '.codex'
    Push-Location $WorkDir
    try {
        if ([string]::IsNullOrWhiteSpace($SessionId)) {
            & $realCodex -c model_provider=magpie -c model_reasoning_effort=xhigh exec --dangerously-bypass-approvals-and-sandbox $Prompt
        } else {
            & $realCodex -c model_provider=magpie -c model_reasoning_effort=xhigh exec resume $SessionId --dangerously-bypass-approvals-and-sandbox $Prompt
        }
    } finally {
        Pop-Location
    }
}
'@
    [IO.File]::WriteAllText($runner, $runnerText + "`r`n", $bom)
}

$hook = Join-Path $bare 'hooks\post-receive'
New-Item -ItemType Directory -Force -Path (Split-Path -Parent $hook) | Out-Null
$hookText = @'
#!/usr/bin/env bash
set -eu
repo_name='__REPO__'
root_dir='__ROOT__'
# Git exports GIT_DIR=. while running receive hooks. Do not leak that
# repository-local context into the independently managed worker process.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
while read -r old new ref; do
  if [[ "$ref" =~ ^refs/heads/relay/slot-([1-9][0-9]*)$ ]]; then
    slot="${BASH_REMATCH[1]}"
    # Let the receiving Git process finish updating all refs before the
    # newly-woken worker probes its local-relay remote.
    sleep 1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "$root_dir/bin/start-pool-hidden.ps1" -Repo "$repo_name" -Slots "$slot" >/dev/null 2>&1 || true
  fi
done
'@
$hookText = $hookText.Replace('__REPO__', $Repo).Replace('__ROOT__', $script:Root.Replace('\', '/')).Replace("`r`n", "`n") + "`n"
[IO.File]::WriteAllText($hook, $hookText, [Text.UTF8Encoding]::new($false))

# --- Stage D: Launch & Self-Check ---
if (-not $SkipStart) {
    & (Join-Path $bin 'start-pool-hidden.ps1') -Repo $Repo -Slots ([int[]](1..$Slots))
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    $rows = @()
    do {
        Start-Sleep -Milliseconds 1000
        $rows = @()
        $allIdle = $true
        for ($n = 1; $n -le $Slots; $n++) {
            $ref = "refs/heads/relay-status/slot-$n"
            $st = Invoke-Git @('--git-dir', $bare, 'show', "${ref}:status.txt") -AllowFailure
            $first = ''
            if ($st.Code -eq 0 -and $st.Text) { $first = ($st.Text -split '\r?\n' | Select-Object -First 1).Trim() }
            if ($first -notmatch 'STATUS:\s*IDLE') { $allIdle = $false }
            $rows += [pscustomobject]@{ Slot = $n; Status = if ($first) { $first } else { '(pending)' } }
        }
        if ($allIdle) { break }
    } while ([DateTime]::UtcNow -lt $deadline)
    $rows | ForEach-Object { Write-Ascii "slot-$($_.Slot): $($_.Status)" }
    if (-not $allIdle) { throw "Not all slots reached IDLE within 15s for repo=$Repo" }
}
Write-Ascii "Relay setup complete repo=$Repo slots=$Slots"
