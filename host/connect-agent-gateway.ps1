[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateRange(1, 256)][int]$Slot,
    [ValidateSet('openai-codex', 'claude-code', 'gemini-agy', 'custom-cli', 'magpie-codex')][string]$AgentProfile = 'openai-codex',
    [switch]$OpenRunnerConfig
)
$ErrorActionPreference = 'Stop'

$Root = Split-Path -Parent $PSScriptRoot
$configCandidates = @(
    $env:AGYGUARD_CONFIG,
    'C:\ProgramData\AgyGuard\config.json',
    (Join-Path $PSScriptRoot 'config.json'),
    (Join-Path $Root 'config.json')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
$ConfigPath = $configCandidates | Select-Object -First 1
if (-not $ConfigPath) { throw 'Missing config.json.' }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$DataDir = Split-Path -Parent $ConfigPath

$VmUser = if ($cfg.vm_user) { [string]$cfg.vm_user } else { 'dev' }
$HostIp = [string]$cfg.host_vmnet_ip
$VmIp = "$($cfg.subnet_prefix).$((10 + $Slot))"
$KeyPath = Join-Path $DataDir 'id_ed25519_agyguard'
$GwEnabled = ($cfg.codex_gateway -and $cfg.codex_gateway.enabled)
$GwPort = if ($cfg.codex_gateway -and $cfg.codex_gateway.port) { [int]$cfg.codex_gateway.port } else { 3425 }
$GwProvider = if ($cfg.codex_gateway -and $cfg.codex_gateway.provider_name) { [string]$cfg.codex_gateway.provider_name } else { 'local_gateway' }
$GwModel = if ($cfg.codex_gateway -and $cfg.codex_gateway.model) { [string]$cfg.codex_gateway.model } else { 'gpt-6.3-astra' }
$GwReasoning = if ($cfg.codex_gateway -and $cfg.codex_gateway.reasoning) { [string]$cfg.codex_gateway.reasoning } else { 'xhigh' }

$RelayRoot = if ($cfg.relay_root) { [string]$cfg.relay_root } elseif ($cfg.relay -and $cfg.relay.root_dir) { [string]$cfg.relay.root_dir } else { '' }
$RunnerCfgPath = if ($RelayRoot) { Join-Path $RelayRoot 'bin\runner.config.ps1' } else { '' }

function Test-Tcp([string]$TargetHost, [int]$Port) {
    $tc = [Net.Sockets.TcpClient]::new()
    try {
        $ar = $tc.BeginConnect($TargetHost, $Port, $null, $null)
        return ($ar.AsyncWaitHandle.WaitOne(1500, $false) -and $tc.Connected)
    } catch { return $false } finally { $tc.Close() }
}

if ($AgentProfile -eq 'claude-code' -or $AgentProfile -eq 'gemini-agy') {
    $label = if ($AgentProfile -eq 'claude-code') { 'Claude Code' } else { 'Gemini / AGY' }
    Write-Output "Slot $Slot ready for $label (isolated VM login; never route Google/Antigravity OAuth through third-party gateways)."
    exit 0
}

if ($AgentProfile -eq 'custom-cli') {
    if ($OpenRunnerConfig -and $RunnerCfgPath -and (Test-Path -LiteralPath $RunnerCfgPath -PathType Leaf)) {
        Start-Process -FilePath 'notepad.exe' -ArgumentList "`"$RunnerCfgPath`"" | Out-Null
    }
    if (-not $GwEnabled) {
        $hint = if ($RunnerCfgPath) { $RunnerCfgPath } else { '<RelayRoot>\bin\runner.config.ps1' }
        Write-Output "Custom gateway / CLI ready. Edit $hint to plug in any host CLI agent."
        exit 0
    }
}

if ($AgentProfile -eq 'openai-codex' -and -not $GwEnabled) {
    Write-Output "Slot $Slot ready for Codex / GPT (direct isolated VM login; enable codex_gateway in config.json for local gateway bridging)."
    exit 0
}

# Local gateway bridge check (e.g. Magpie or any OpenAI-compatible local gateway)
$localOpen = Test-Tcp '127.0.0.1' $GwPort
$bridgeOpen = if ($HostIp) { Test-Tcp $HostIp $GwPort } else { $false }
if (-not $localOpen) {
    throw "Host gateway 127.0.0.1:$GwPort is not listening."
}
if (-not $bridgeOpen) {
    throw "VMnet bridge ${HostIp}:${GwPort} is not reachable. Run setup-host-admin.ps1 with codex_gateway.enabled=true."
}

if (-not (Test-Path -LiteralPath $KeyPath -PathType Leaf)) {
    Write-Output "Host gateway ${HostIp}:${GwPort} is OPEN. Click Setup Key on Slot $Slot to sync guest config."
    exit 0
}
if (-not (Test-Tcp $VmIp 22)) {
    Write-Output "Host gateway ${HostIp}:${GwPort} is OPEN (Slot $Slot VM is offline)."
    exit 0
}

$baseUrl = if ($cfg.codex_gateway -and $cfg.codex_gateway.base_url -and $cfg.codex_gateway.base_url -notlike '*<*>*') {
    [string]$cfg.codex_gateway.base_url
} else {
    "http://${HostIp}:${GwPort}/backend-api/codex"
}

$toml = @"
model_provider = "$GwProvider"
model = "$GwModel"
model_reasoning_effort = "$GwReasoning"

[model_providers.$GwProvider]
name = "$GwProvider"
base_url = "$baseUrl"
wire_api = "responses"
"@

$tomlB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($toml -replace "`r`n", "`n")))
$remoteScript = "mkdir -p ~/.codex && printf '%s' '$tomlB64' | base64 -d > ~/.codex/config.toml && code=`$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 'http://${HostIp}:${GwPort}/' || true); echo GATEWAY_HTTP=`$code"
$cmdB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($remoteScript))
$sshArgs = @('-n', '-i', $KeyPath, '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', '-o', 'StrictHostKeyChecking=accept-new', "${VmUser}@${VmIp}", "echo $cmdB64 | base64 -d | bash")
$old = $ErrorActionPreference
try {
    $ErrorActionPreference = 'Continue'
    $rawOut = @(& ssh.exe @sshArgs 2>&1)
    $code = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $old
}
$outText = ($rawOut | ForEach-Object { [string]$_ }) -join ' '
if ($code -ne 0) {
    throw "Failed to sync gateway config to Slot $Slot ($VmIp): $outText"
}
Write-Output "Slot $Slot connected to $GwProvider (${HostIp}:${GwPort}, $outText)."
exit 0
