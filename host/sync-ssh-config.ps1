param(
    [switch]$DryRun,
    [string]$ConfigPath = '',
    [string]$TargetFile = ''
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
if (-not $ConfigPath) {
    $candidates = @(
        $env:AGYGUARD_CONFIG,
        (Join-Path $PSScriptRoot 'config.json'),
        'C:\ProgramData\AgyGuard\config.json',
        (Join-Path $Root 'config.json'),
        (Join-Path $Root 'config.example.json')
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
    $ConfigPath = $candidates | Select-Object -First 1
}
if (-not (Test-Path -LiteralPath $ConfigPath)) { throw "Missing config: $ConfigPath" }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

$aliasPrefix = if ($cfg.ssh_alias_prefix) { [string]$cfg.ssh_alias_prefix } else { 'vm-slot-' }
$subnetPrefix = [string]$cfg.subnet_prefix
$slots = if ($cfg.slots) { [int]$cfg.slots } else { 5 }
$vmUser = if ($cfg.vm_user) { [string]$cfg.vm_user } else { 'dev' }
$sshPort = if ($cfg.ssh_port) { [int]$cfg.ssh_port } else { 22 }
$identity = if ($cfg.ssh_identity_file) { [string]$cfg.ssh_identity_file } else { 'C:/ProgramData/AgyGuard/id_ed25519_agyguard' }
$identity = $identity -replace '\\', '/'
$startMarker = '# >>> vm-agent-guard managed >>>'
$endMarker = '# <<< vm-agent-guard managed <<<'

$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add($startMarker)
for ($slot = 1; $slot -le $slots; $slot++) {
    $alias = "$aliasPrefix$slot"
    $ip = "$subnetPrefix.$(10 + $slot)"
    $lines.Add("Host $alias")
    $lines.Add("    HostName $ip")
    $lines.Add("    User $vmUser")
    $lines.Add("    Port $sshPort")
    $lines.Add("    IdentityFile $identity")
    $lines.Add('    IdentitiesOnly yes')
    $lines.Add('    StrictHostKeyChecking accept-new')
}
$lines.Add($endMarker)
$managed = ($lines -join "`r`n") + "`r`n"

$target = if ($TargetFile) { $TargetFile } else { Join-Path $env:USERPROFILE '.ssh\config' }
$existing = if (Test-Path -LiteralPath $target) { [IO.File]::ReadAllText($target) } else { '' }
$pattern = '(?ms)^# >>> vm-agent-guard managed >>>\r?\n.*?^# <<< vm-agent-guard managed <<<\r?\n?'
if ($existing -match $pattern) {
    $result = [regex]::Replace($existing, $pattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($m) $managed }, 1)
} elseif ($existing.Length -eq 0) {
    $result = $managed
} else {
    $separator = if ($existing -match '(\r?\n)$') { '' } else { "`r`n" }
    $result = $existing + $separator + $managed
}

if ($DryRun) {
    [Console]::Out.Write($result)
} else {
    $parent = Split-Path -Parent $target
    if ($parent) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [IO.File]::WriteAllText($target, $result, [Text.UTF8Encoding]::new($false))
}
