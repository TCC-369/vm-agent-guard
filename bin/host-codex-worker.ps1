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
