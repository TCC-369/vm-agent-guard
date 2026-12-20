[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('codex', 'claude', 'gemini', 'magpie', 'custom')][string]$Preset,
    [string]$RootDir = '',
    [string]$CustomCommand = ''
)
$ErrorActionPreference = 'Stop'

if (-not $RootDir) {
    $Root = Split-Path -Parent $PSScriptRoot
    $cfgCandidates = @($env:AGYGUARD_CONFIG, 'C:\ProgramData\AgyGuard\config.json', (Join-Path $PSScriptRoot 'config.json'), (Join-Path $Root 'config.json')) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    $cfgPath = $cfgCandidates | Select-Object -First 1
    if ($cfgPath) {
        $cfg = Get-Content -LiteralPath $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($cfg.relay_root) { $RootDir = [string]$cfg.relay_root }
        elseif ($cfg.relay -and $cfg.relay.root_dir) { $RootDir = [string]$cfg.relay.root_dir }
    }
    if (-not $RootDir) { $RootDir = Join-Path $Root 'RelayWorkers' }
}

$binDir = Join-Path ([IO.Path]::GetFullPath($RootDir)) 'bin'
New-Item -ItemType Directory -Force -Path $binDir | Out-Null
$runnerPath = Join-Path $binDir 'runner.config.ps1'

if (Test-Path -LiteralPath $runnerPath -PathType Leaf) {
    $bak = "$runnerPath.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -LiteralPath $runnerPath -Destination $bak -Force
}

$body = switch ($Preset) {
    'codex' {
@'
# Preset: OpenAI Codex CLI (direct)
$RunnerCmd = {
    param($WorkDir, $Prompt, $SessionId)
    $cmd = (Get-Command codex.exe -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch 'CodexCLI-Isolated' } | Select-Object -First 1).Source
    if (-not $cmd) { $cmd = 'codex' }
    Push-Location $WorkDir
    try {
        if ([string]::IsNullOrWhiteSpace($SessionId)) { & $cmd exec --dangerously-bypass-approvals-and-sandbox $Prompt }
        else { & $cmd exec resume $SessionId --dangerously-bypass-approvals-and-sandbox $Prompt }
    } finally { Pop-Location }
}
'@
    }
    'claude' {
@'
# Preset: Claude Code CLI
$RunnerCmd = {
    param($WorkDir, $Prompt, $SessionId)
    Push-Location $WorkDir
    try {
        if ([string]::IsNullOrWhiteSpace($SessionId)) { & claude -p $Prompt --dangerously-skip-permissions }
        else { & claude --resume $SessionId -p $Prompt --dangerously-skip-permissions }
    } finally { Pop-Location }
}
'@
    }
    'gemini' {
@'
# Preset: Gemini CLI
$RunnerCmd = {
    param($WorkDir, $Prompt, $SessionId)
    Push-Location $WorkDir
    try {
        & gemini -p $Prompt
    } finally { Pop-Location }
}
'@
    }
    'magpie' {
@'
# Preset: Native Codex + local Magpie gateway
function Find-CodexExecutable {
    $apps = Get-ChildItem 'C:\Program Files\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($apps) { return $apps[0].FullName }
    $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
    if ($pkg -and $pkg.InstallLocation) {
        $c = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    foreach ($cmd in @(Get-Command codex.exe -All -ErrorAction SilentlyContinue)) {
        if ($cmd.Source -and $cmd.Source -notmatch 'CodexCLI-Isolated') { return $cmd.Source }
    }
    throw 'codex.exe was not found.'
}
$RunnerCmd = {
    param($WorkDir, $Prompt, $SessionId)
    $realCodex = Find-CodexExecutable
    $env:CODEX_HOME = Join-Path $env:USERPROFILE '.codex'
    Push-Location $WorkDir
    try {
        if ([string]::IsNullOrWhiteSpace($SessionId)) { & $realCodex -c model_provider=magpie -c model_reasoning_effort=xhigh exec --dangerously-bypass-approvals-and-sandbox $Prompt }
        else { & $realCodex -c model_provider=magpie -c model_reasoning_effort=xhigh exec resume $SessionId --dangerously-bypass-approvals-and-sandbox $Prompt }
    } finally { Pop-Location }
}
'@
    }
    'custom' {
        $cmdExpr = if ($CustomCommand) { $CustomCommand } else { '& my-agent-cli --prompt $Prompt' }
@"
# Preset: Custom CLI Runner
`$RunnerCmd = {
    param(`$WorkDir, `$Prompt, `$SessionId)
    Push-Location `$WorkDir
    try {
        $cmdExpr
    } finally { Pop-Location }
}
"@
    }
}

[IO.File]::WriteAllText($runnerPath, ($body.Trim() + "`r`n"), [Text.UTF8Encoding]::new($true))
Write-Output "RUNNER_PRESET_APPLIED: preset=$Preset path=$runnerPath"
exit 0
