[CmdletBinding()]
param(
    [string]$ConfigPath = '',
    [switch]$DryRun,
    [switch]$Apply,
    [switch]$RemoveFirewall,
    [switch]$RemoveKeys
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if ($Apply -and $DryRun) { throw 'Use either -Apply or -DryRun, not both.' }
$DoApply = [bool]$Apply
$ConfigPath = if ($ConfigPath) {
    $ConfigPath
} elseif ($env:AGYGUARD_CONFIG) {
    $env:AGYGUARD_CONFIG
} elseif (Test-Path (Join-Path $Root 'config.json')) {
    Join-Path $Root 'config.json'
} else {
    Join-Path $Root 'config.example.json'
}
$ConfigPath = [IO.Path]::GetFullPath($ConfigPath)

$dataDir = Split-Path -Parent $ConfigPath
$desktopShortcut = Join-Path ([Environment]::GetFolderPath('Desktop')) 'AgyGuard.lnk'
$sshConfig = Join-Path $env:USERPROFILE '.ssh\config'
$startMarker = '# >>> vm-agent-guard managed >>>'
$endMarker = '# <<< vm-agent-guard managed <<<'
$managedPattern = '(?ms)^# >>> vm-agent-guard managed >>>\r?\n.*?^# <<< vm-agent-guard managed <<<\r?\n?'

function Show-Action([string]$Action) {
    if ($DoApply) { Write-Output "APPLY: $Action" } else { Write-Output "DRY-RUN: $Action" }
}
function Remove-ManagedSshBlock {
    if (-not (Test-Path -LiteralPath $sshConfig)) {
        Show-Action "managed SSH block absent at $sshConfig"
        return
    }
    $text = [IO.File]::ReadAllText($sshConfig)
    $updated = [regex]::Replace($text, $managedPattern, '')
    if ($updated -ceq $text) {
        Show-Action "managed SSH block absent at $sshConfig"
    } elseif ($DoApply) {
        [IO.File]::WriteAllText($sshConfig, $updated, [Text.UTF8Encoding]::new($false))
        Show-Action "removed managed SSH block from $sshConfig"
    } else {
        Show-Action "remove managed SSH block from $sshConfig"
    }
}
function Test-IsAdministrator {
    try {
        return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
            [Security.Principal.WindowsBuiltInRole]::Administrator
        )
    } catch { return $false }
}

if (Test-Path -LiteralPath $desktopShortcut) {
    if ($DoApply) { Remove-Item -LiteralPath $desktopShortcut -Force; Show-Action "removed desktop shortcut $desktopShortcut" }
    else { Show-Action "remove desktop shortcut $desktopShortcut" }
} else {
    Show-Action "desktop shortcut absent at $desktopShortcut"
}

Remove-ManagedSshBlock

if ($RemoveFirewall) {
    $firewallNames = @('AgyVM-OpenSSH-22', 'AgyVM-Proxy-Ports')
    if (-not $DoApply) {
        foreach ($name in $firewallNames) { Show-Action "remove firewall rule $name" }
        Show-Action 'remove configured Codex gateway portproxy entries if present'
    } elseif (-not (Test-IsAdministrator)) {
        Write-Output 'WARN: -RemoveFirewall requires an elevated PowerShell session. No firewall changes made.'
    } else {
        foreach ($name in $firewallNames) {
            Remove-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue
            Show-Action "removed firewall rule $name"
        }
        try {
            $cfg = if (Test-Path -LiteralPath $ConfigPath) { Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
            if ($cfg -and $cfg.codex_gateway -and $cfg.codex_gateway.enabled) {
                $gwPort = [int]$cfg.codex_gateway.port
                $hostIp = [string]$cfg.host_vmnet_ip
                if ($hostIp -and $gwPort) { netsh interface portproxy delete v4tov4 listenaddress=$hostIp listenport=$gwPort 2>$null | Out-Null }
                Remove-NetFirewallRule -DisplayName "AgyVM-Codex-Gateway-$gwPort" -ErrorAction SilentlyContinue
                Show-Action 'removed Codex gateway portproxy on configured port'
            }
        } catch { Write-Output 'WARN: configured Codex gateway cleanup could not be completed.' }
    }
}

if ($RemoveKeys) {
    $keyPaths = @(
        (Join-Path $dataDir 'id_ed25519_agyguard'),
        (Join-Path $dataDir 'id_ed25519_agyguard.pub'),
        (Join-Path $dataDir 'id_ed25519_relay'),
        (Join-Path $dataDir 'id_ed25519_relay.pub')
    )
    foreach ($keyPath in $keyPaths) {
        if ($DoApply -and (Test-Path -LiteralPath $keyPath)) {
            Remove-Item -LiteralPath $keyPath -Force
            Show-Action "removed key file $keyPath"
        } elseif (Test-Path -LiteralPath $keyPath) {
            Show-Action "remove key file $keyPath"
        } else {
            Show-Action "key file absent at $keyPath"
        }
    }
}

if (-not $DoApply) {
    Write-Output 'DRY-RUN complete. Re-run with -Apply to perform only explicitly selected cleanup.'
} else {
    Write-Output 'APPLY complete.'
}
exit 0
