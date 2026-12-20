[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$Guid = [guid]::NewGuid().ToString('N')
$TestRoot = Join-Path $env:TEMP "agyguard-e2e-$Guid"
$Source = Join-Path $TestRoot 'source'
$BareRoot = Join-Path $TestRoot 'bare'
$Workers = Join-Path $TestRoot 'workers'
$GitConfig = Join-Path $TestRoot 'gitconfig'
$GuestDir = Join-Path $RepoRoot 'guest'
$BashCandidates = @((Join-Path ${env:ProgramFiles} 'Git\bin\bash.exe'), 'D:\Git\bin\bash.exe')
$Bash = $BashCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
$Failures = 0
$WorkerConfig = Join-Path $Workers 'bin\runner.config.ps1'
$StopScript = Join-Path $Workers 'bin\stop-pool.ps1'
$StartScript = Join-Path $Workers 'bin\start-pool-hidden.ps1'
$Bare = Join-Path $BareRoot 'sandbox.git'

function Write-Ascii([string]$Text) { [Console]::WriteLine($Text) }
function Fail([string]$Message) { throw $Message }
function Assert-True([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if (-not $Condition) { throw "$Name failed $Detail" }
    Write-Ascii "PASS $Name"
}
function Invoke-NativeCapture {
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$Arguments = @(), [string]$WorkingDirectory = '')
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        if ($WorkingDirectory) {
            Push-Location $WorkingDirectory
            try { $out = & $FilePath @Arguments 2>&1 } finally { Pop-Location }
        } else { $out = & $FilePath @Arguments 2>&1 }
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Code = [int]$code; Text = (($out | ForEach-Object { [string]$_ }) -join "`n") }
}
function Invoke-Git([string[]]$Arguments, [string]$WorkingDirectory = '') {
    $r = Invoke-NativeCapture 'git.exe' $Arguments $WorkingDirectory
    if ($r.Code -ne 0) { throw "git failed ($($r.Code)): $($r.Text)" }
    return $r.Text
}
function To-BashPath([string]$Path) {
    $p = $Path.Replace('\', '/')
    if ($p -match '^([A-Za-z]):/(.*)$') { return ('/' + $Matches[1].ToLowerInvariant() + '/' + $Matches[2]) }
    return $p
}
function Invoke-Bash {
    param([Parameter(Mandatory)][string]$Command, [Parameter(Mandatory)][string]$WorkingDirectory)
    $guest = To-BashPath $GuestDir
    $cwd = To-BashPath $WorkingDirectory
    $line = "export PATH='$guest':`$PATH; cd '$cwd'; $Command"
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $out = & $Bash -lc $line 2>&1
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Code = [int]$code; Text = (($out | ForEach-Object { [string]$_ }) -join "`n") }
}
function New-Client([string]$Name) {
    $path = Join-Path $TestRoot $Name
    Invoke-Git @('clone', '--quiet', $Bare, $path) | Out-Null
    Invoke-Git @('remote', 'add', 'local-relay', $Bare) $path | Out-Null
    Invoke-Git @('config', 'user.name', "client-$Name") $path | Out-Null
    Invoke-Git @('config', 'user.email', "$Name@example.invalid") $path | Out-Null
    return $path
}
function Write-Task([string]$Client, [string]$Body) {
    $relay = Join-Path $Client '.relay'
    New-Item -ItemType Directory -Force -Path $relay | Out-Null
    [IO.File]::WriteAllText((Join-Path $relay 'CODEX_TASK.md'), $Body + "`n", [Text.UTF8Encoding]::new($false))
}
function Start-Workers {
    & $StartScript -Repo sandbox -Slots ([int[]](1..2)) | Out-Null
    if ($LASTEXITCODE) { throw 'worker pool start failed' }
}
function Stop-Workers {
    if (Test-Path -LiteralPath $StopScript) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $StopScript -Repo sandbox | Out-Null
    }
}
function Get-Status([int]$Slot) {
    $ref = "refs/heads/relay-status/slot-$Slot"
    $r = Invoke-NativeCapture 'git.exe' @('--git-dir', $Bare, 'show', "${ref}:status.txt")
    if ($r.Code -ne 0) { return '' }
    return (($r.Text -split "`r?`n" | Select-Object -First 1).Trim())
}
function Wait-Status([int]$Slot, [string]$Needle, [int]$Seconds = 30) {
    $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
    do {
        if ((Get-Status $Slot) -like "*$Needle*") { return $true }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
}
function Dispatch-And-Wait([string]$Client, [string]$Task, [int]$Timeout = 60) {
    Write-Task $Client $Task
    Invoke-Git @('add', '.relay/CODEX_TASK.md') $Client | Out-Null
    Invoke-Git @('commit', '--quiet', '-m', "task $($Task.Split("`n")[0])") $Client | Out-Null
    return Invoke-Bash "relay-run --timeout $Timeout --remote origin" $Client
}
function Release-Lock([string]$Client, [int]$Slot) {
    $r = Invoke-Bash "relay-pick --release $Slot --force --remote origin" $Client
    if ($r.Code -ne 0) { throw "lock release failed: $($r.Text)" }
}
function Remove-SandboxProcesses {
    $needle = $TestRoot.Replace("'", "''")
    foreach ($p in @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        $_.Name -match '^(powershell|pwsh)(\.exe)?$' -and $_.CommandLine -and $_.CommandLine.IndexOf($needle, [StringComparison]::OrdinalIgnoreCase) -ge 0
    })) {
        try { Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction SilentlyContinue } catch {}
    }
}

try {
    if (-not $Bash) { throw 'Git Bash was not found' }
    New-Item -ItemType Directory -Force -Path $Source, $BareRoot, $Workers | Out-Null
    $env:GIT_CONFIG_GLOBAL = $GitConfig
    Invoke-Git @('config', '--global', 'user.name', 'relay-e2e') | Out-Null
    Invoke-Git @('config', '--global', 'user.email', 'relay-e2e@example.invalid') | Out-Null
    Invoke-Git @('init', '--quiet', '--initial-branch=main', $Source) | Out-Null
    Invoke-Git @('config', 'user.name', 'seed') $Source | Out-Null
    Invoke-Git @('config', 'user.email', 'seed@example.invalid') $Source | Out-Null
    [IO.File]::WriteAllText((Join-Path $Source 'seed.txt'), 'seed`n', [Text.UTF8Encoding]::new($false))
    Invoke-Git @('add', 'seed.txt') $Source | Out-Null
    Invoke-Git @('commit', '--quiet', '-m', 'seed') $Source | Out-Null
    Invoke-Git @('clone', '--bare', '--quiet', $Source, $Bare) | Out-Null

    $setup = Join-Path $RepoRoot 'host\setup-host-relay.ps1'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup -Repo sandbox -Slots 2 -RootDir $Workers -BareRoot $BareRoot -SkipCodexSmoke -SkipWslCheck | Out-Null
    if ($LASTEXITCODE) { throw 'first relay setup failed' }
    if (-not (Wait-Status 1 'STATUS: IDLE' 30) -or -not (Wait-Status 2 'STATUS: IDLE' 30)) { throw 'workers did not reach IDLE' }
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $setup -Repo sandbox -Slots 2 -RootDir $Workers -BareRoot $BareRoot -SkipCodexSmoke -SkipWslCheck | Out-Null
    if ($LASTEXITCODE) { throw 'second relay setup failed' }
    Assert-True 'setup-idempotent-worktrees' ((Test-Path (Join-Path $Workers 'sandbox\slot-1\.git')) -and (Test-Path (Join-Path $Workers 'sandbox\slot-2\.git')))

    Stop-Workers
    $mock = @'
[CmdletBinding()]
param()
$RunnerCmd = {
    param($WorkDir, $Prompt, $SessionId)
    $task = Get-Content (Join-Path $WorkDir '.relay\CODEX_TASK.md') -Raw -ErrorAction SilentlyContinue
    if ($task -match 'CASE:OK') {
        Write-Output 'session id: mock-sess-001'
        Write-Output 'tokens used'
        Write-Output '1234'
        [IO.File]::WriteAllText((Join-Path $WorkDir '.relay\CODEX_RESULT.md'), 'CASE OK', [Text.UTF8Encoding]::new($false))
    } elseif ($task -match 'CASE:FAIL') {
        Write-Output 'MOCK_RUNNER_FAIL'
        throw 'mock failure'
    } elseif ($task -match 'CASE:RESUME') {
        if ($SessionId -ne 'mock-sess-001') { throw "bad session id: $SessionId" }
        Write-Output 'tokens used 1234'
        [IO.File]::WriteAllText((Join-Path $WorkDir '.relay\CODEX_RESULT.md'), 'CASE RESUME', [Text.UTF8Encoding]::new($false))
    } elseif ($task -match 'CASE:SLEEP') {
        1..30 | ForEach-Object { Start-Sleep -Seconds 1 }
    } else { throw 'unknown mock case' }
}
'@
    [IO.File]::WriteAllText($WorkerConfig, $mock + "`r`n", [Text.UTF8Encoding]::new($true))
    Start-Workers
    if (-not (Wait-Status 1 'STATUS: IDLE' 30) -or -not (Wait-Status 2 'STATUS: IDLE' 30)) { throw 'mock workers did not reach IDLE' }

    $c1 = New-Client 'client-1'
    $c2 = New-Client 'client-2'
    $jobs = @($c1, $c2) | ForEach-Object {
        Start-Job -ArgumentList $_, $GuestDir, $Bash, $GitConfig -ScriptBlock {
            param($Client, $Guest, $BashExe, $GlobalConfig)
            $env:GIT_CONFIG_GLOBAL = $GlobalConfig
            $guestPath = $Guest.Replace('\', '/')
            if ($guestPath -match '^([A-Za-z]):/(.*)$') { $guestPath = '/' + $Matches[1].ToLowerInvariant() + '/' + $Matches[2] }
            $cwd = $Client.Replace('\', '/')
            if ($cwd -match '^([A-Za-z]):/(.*)$') { $cwd = '/' + $Matches[1].ToLowerInvariant() + '/' + $Matches[2] }
            $line = "export PATH='$guestPath':`$PATH; cd '$cwd'; relay-pick --claim --remote origin"
            $out = & $BashExe -lc $line 2>&1
            [pscustomobject]@{ Code = [int]$LASTEXITCODE; Text = (($out | ForEach-Object { [string]$_ }) -join "`n") }
        }
    }
    $jobs | Wait-Job -Timeout 30 | Out-Null
    $claims = @($jobs | Receive-Job -ErrorAction SilentlyContinue)
    $jobs | Remove-Job -Force -ErrorAction SilentlyContinue
    $claimed = @($claims | Where-Object { $_.Code -eq 0 } | ForEach-Object { $_.Text.Trim() })
    Assert-True 'parallel-pick-two-slots' ($claimed.Count -eq 2 -and ($claimed | Select-Object -Unique).Count -eq 2)
    foreach ($n in $claimed) { Release-Lock $c1 ([int]$n) }

    $okClient = New-Client 'case-ok'
    $ok = Dispatch-And-Wait $okClient 'CASE:OK' 60
    Assert-True 'relay-run-ok' ($ok.Code -eq 0 -and $ok.Text -match 'CASE OK')
    Assert-True 'relay-run-ok-cleanup' ((-not (Test-Path (Join-Path $okClient '.relay\CODEX_TASK.md'))) -and -not (Test-Path (Join-Path $okClient '.relay\TASK.md')))
    $okMetric = Get-Content (Join-Path $Workers 'sandbox\logs\metrics.jsonl') -Raw
    Assert-True 'relay-run-ok-metric' ($okMetric -match '"status":"ok"' -and $okMetric -match '"tokens_used":1234')

    $failClient = New-Client 'case-fail'
    Write-Task $failClient 'CASE:FAIL'
    Invoke-Git @('add', '.relay/CODEX_TASK.md') $failClient | Out-Null
    Invoke-Git @('commit', '--quiet', '-m', 'task fail') $failClient | Out-Null
    $failDispatch = Invoke-Bash 'relay-out --slot 2 --remote origin' $failClient
    $failWait = Invoke-Bash 'relay-wait --slot 2 --timeout 30 --remote origin' $failClient
    $fail = [pscustomobject]@{ Code = if ($failWait.Code -ne 0) { $failWait.Code } else { $failDispatch.Code }; Text = $failDispatch.Text + "`n" + $failWait.Text }
    Assert-True 'relay-fail-fast' ($fail.Code -ne 0 -and $fail.Text -match '(?i)ERROR')
    Release-Lock $failClient 2

    $resumeClient = New-Client 'case-resume'
    $resume1 = Dispatch-And-Wait $resumeClient 'CASE:OK' 60
    Assert-True 'resume-seed' ($resume1.Code -eq 0)
    $resume2 = Dispatch-And-Wait $resumeClient "Mode: resume`nCASE:RESUME" 60
    Assert-True 'resume-session-forward' ($resume2.Code -eq 0 -and $resume2.Text -match 'CASE RESUME')

    $timeoutClient = New-Client 'case-timeout'
    $timeout = Dispatch-And-Wait $timeoutClient "Timeout: 5s`nCASE:SLEEP" 30
    Assert-True 'hard-timeout' ($timeout.Code -eq 0 -and $timeout.Text -match 'TIMEOUT')
    Assert-True 'hard-timeout-metric' ((Get-Content (Join-Path $Workers 'sandbox\logs\metrics.jsonl') -Raw) -match '"status":"timeout"')
    Assert-True 'hard-timeout-idle' (Wait-Status 1 'STATUS: IDLE' 15)

    $cancelClient = New-Client 'case-cancel'
    Write-Task $cancelClient 'CASE:SLEEP'
    Invoke-Git @('add', '.relay/CODEX_TASK.md') $cancelClient | Out-Null
    Invoke-Git @('commit', '--quiet', '-m', 'task cancel') $cancelClient | Out-Null
    $dispatch = Invoke-Bash 'relay-out --slot auto --remote origin' $cancelClient
    Assert-True 'cancel-dispatch' ($dispatch.Code -eq 0)
    $running = $false
    for ($i = 0; $i -lt 20; $i++) {
        $log = Invoke-Bash 'relay-log all --remote origin' $cancelClient
        if ($log.Text -match 'RUNNING') { $running = $true; break }
        Start-Sleep -Milliseconds 500
    }
    Assert-True 'cancel-observes-running' $running
    $cancel = Invoke-Bash 'relay-cancel --remote origin' $cancelClient
    Assert-True 'cancel-signal' ($cancel.Code -eq 0)
    $waitCancel = Invoke-Bash 'relay-wait --timeout 30 --remote origin' $cancelClient
    Assert-True 'cancel-result' ($waitCancel.Code -eq 0 -and $waitCancel.Text -match 'CANCELLED')
    Assert-True 'cancel-idle' (Wait-Status 1 'STATUS: IDLE' 15)

    $count = Invoke-Git @('--git-dir', $Bare, 'rev-list', '--count', 'refs/heads/relay-status/slot-1')
    Assert-True 'orphan-status-history' ($count.Trim() -eq '1')

    Stop-Workers
    $wakeClient = New-Client 'case-wakeup'
    $wake = Dispatch-And-Wait $wakeClient 'CASE:OK' 60
    Assert-True 'post-receive-autowakeup' ($wake.Code -eq 0 -and $wake.Text -match 'CASE OK') ("code=$($wake.Code) output=$($wake.Text)")

    Write-Ascii 'RELAY_E2E_TESTS=PASS'
    exit 0
}
catch {
    Write-Ascii ("FAIL " + $_.Exception.Message)
    Write-Ascii 'RELAY_E2E_TESTS=FAIL'
    exit 1
}
finally {
    try { Stop-Workers } catch {}
    Remove-SandboxProcesses
    if (Test-Path -LiteralPath $TestRoot) {
        Get-ChildItem -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = [IO.FileAttributes]::Normal } catch {} }
        Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    Remove-Item Env:GIT_CONFIG_GLOBAL -ErrorAction SilentlyContinue
}
