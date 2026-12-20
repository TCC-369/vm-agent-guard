[CmdletBinding()]
param(
    [ValidateRange(0, 256)][int]$Slot = 0,
    [string]$TargetHost = '',
    [string]$TargetUser = '',
    [string]$SshKey = '',
    [string]$RelayHost = ''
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
$cfg = if ($ConfigPath) { Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
$DataDir = if ($ConfigPath) { Split-Path -Parent $ConfigPath } else { $PSScriptRoot }

$slotMode = [string]::IsNullOrWhiteSpace($TargetHost)
if ($slotMode) {
    if ($Slot -lt 1) { throw 'Specify -Slot <N> (local VM) or -TargetHost <IP/hostname> (physical/cloud machine).' }
    if (-not $cfg) { throw 'Missing config.json for -Slot mode.' }
    $TargetHost = "$($cfg.subnet_prefix).$((10 + $Slot))"
} elseif ($Slot -gt 0) {
    throw 'Use either -Slot or -TargetHost, not both.'
}
if (-not $TargetUser) {
    $TargetUser = if ($cfg -and $cfg.vm_user) { [string]$cfg.vm_user } else { 'dev' }
}
if (-not $RelayHost -and $slotMode -and $cfg -and $cfg.host_vmnet_ip) {
    $RelayHost = [string]$cfg.host_vmnet_ip
}
if (-not $SshKey) {
    $defaultKey = Join-Path $DataDir 'id_ed25519_agyguard'
    if (Test-Path -LiteralPath $defaultKey -PathType Leaf) { $SshKey = $defaultKey }
}
if ($SshKey -and -not (Test-Path -LiteralPath $SshKey -PathType Leaf)) {
    throw "SSH key not found: $SshKey"
}

$guestDirCandidates = @(
    (Join-Path $Root 'guest'),
    (Join-Path $DataDir 'guest')
) | Where-Object { Test-Path -LiteralPath $_ -PathType Container }
$GuestDir = $guestDirCandidates | Select-Object -First 1
if (-not $GuestDir) { throw 'Missing guest scripts directory.' }

$tools = @('relay-pick', 'relay-out', 'relay-log', 'relay-wait', 'relay-in', 'relay-run', 'relay-cancel', 'setup-vm-relay.sh')
foreach ($t in $tools) {
    $p = Join-Path $GuestDir $t
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        throw "Missing guest script: $p"
    }
}

function Invoke-RemoteSsh([string]$RemoteCmd) {
    $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($RemoteCmd))
    $sshArgs = @('-n', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8', '-o', 'StrictHostKeyChecking=accept-new')
    if ($SshKey) { $sshArgs += @('-i', $SshKey) }
    $sshArgs += @("${TargetUser}@${TargetHost}", "echo $b64 | base64 -d | bash")
    $old = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $out = & ssh.exe @sshArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $old
    }
    if ($code -ne 0) {
        throw "SSH command failed ($code) on ${TargetHost}: $($out -join ' ')"
    }
    return ($out -join "`n").Trim()
}

function ConvertTo-ShellSingleQuoted([string]$Value) {
    if ($null -eq $Value) { return "''" }
    return "'" + ($Value -replace "'", "'\''") + "'"
}

$null = Invoke-RemoteSsh 'mkdir -p /tmp/agy-relay-setup && chmod 700 /tmp/agy-relay-setup'

foreach ($t in $tools) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $GuestDir $t))
    $b64 = [Convert]::ToBase64String($bytes)
    $null = Invoke-RemoteSsh "printf '%s' '$b64' | base64 -d > '/tmp/agy-relay-setup/$t' && chmod 755 '/tmp/agy-relay-setup/$t'"
}

$relayKeyCandidates = @(
    (Join-Path $DataDir 'id_ed25519_relay'),
    (Join-Path $Root 'runtime\id_ed25519_relay')
) | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }
$RelayKey = $relayKeyCandidates | Select-Object -First 1
if ($RelayKey) {
    $rkB64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($RelayKey))
    $null = Invoke-RemoteSsh "mkdir -p ~/.ssh && chmod 700 ~/.ssh && printf '%s' '$rkB64' | base64 -d > ~/.ssh/id_ed25519_relay && chmod 600 ~/.ssh/id_ed25519_relay"
}

$setupCmd = "bash /tmp/agy-relay-setup/setup-vm-relay.sh --skip-check"
if ($RelayHost) {
    $setupCmd += " --ssh-host $(ConvertTo-ShellSingleQuoted $RelayHost)"
}
$setupCmd += "; rc=`$?; rm -rf /tmp/agy-relay-setup; exit `$rc"
$res = Invoke-RemoteSsh $setupCmd
$targetLabel = if ($Slot -gt 0) { "Slot $Slot ($TargetHost)" } else { "${TargetUser}@${TargetHost}" }
Write-Output "Relay tools installed on $targetLabel. $res"
exit 0
