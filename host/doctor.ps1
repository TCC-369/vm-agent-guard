[CmdletBinding()]
param(
    [string]$ConfigPath = ''
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ConfigPath = if ($ConfigPath) {
    $ConfigPath
} elseif ($env:AGYGUARD_CONFIG) {
    $env:AGYGUARD_CONFIG
} elseif (Test-Path (Join-Path $PSScriptRoot 'config.json')) {
    Join-Path $PSScriptRoot 'config.json'
} elseif (Test-Path 'C:\ProgramData\AgyGuard\config.json') {
    'C:\ProgramData\AgyGuard\config.json'
} elseif (Test-Path (Join-Path $Root 'config.json')) {
    Join-Path $Root 'config.json'
} else {
    Join-Path $Root 'config.example.json'
}
$ConfigPath = [IO.Path]::GetFullPath($ConfigPath)

$script:Checks = @()
function Add-Check([string]$Name, [ValidateSet('PASS','WARN','FAIL')][string]$Status, [string]$Detail) {
    $script:Checks += [pscustomobject]@{ Check = $Name; Status = $Status; Detail = $Detail }
}
function Is-Placeholder([object]$Value) {
    return ([string]$Value -match '<[^>]+>')
}
function Get-ExistingPath([string[]]$Candidates) {
    foreach ($candidate in $Candidates) {
        if ($candidate -and -not (Is-Placeholder $candidate) -and (Test-Path -LiteralPath $candidate)) { return $candidate }
    }
    return ''
}

$cfg = $null
try {
    if (-not (Test-Path -LiteralPath $ConfigPath)) { throw 'config file not found' }
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Add-Check 'config.json validation' 'PASS' 'JSON parsed successfully'
} catch {
    Add-Check 'config.json validation' 'FAIL' 'Unable to parse or read config'
}

$vmrun = if ($cfg) { [string]$cfg.vmrun_path } else { '' }
$vmwareDir = if ($vmrun -and -not (Is-Placeholder $vmrun)) { Split-Path -Parent $vmrun } else { '' }
$vmrunPath = Get-ExistingPath @($vmrun, 'C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe', 'C:\Program Files\VMware\VMware Workstation\vmrun.exe')
$vdiskCandidate = if ($vmwareDir) { Join-Path $vmwareDir 'vmware-vdiskmanager.exe' } else { '' }
$vdiskPath = Get-ExistingPath @(
    $vdiskCandidate,
    'C:\Program Files (x86)\VMware\VMware Workstation\vmware-vdiskmanager.exe',
    'C:\Program Files\VMware\VMware Workstation\vmware-vdiskmanager.exe'
)
if ($vmrunPath) { Add-Check 'VMware vmrun.exe' 'PASS' 'executable found' } else { Add-Check 'VMware vmrun.exe' 'WARN' 'executable not found' }
if ($vdiskPath) { Add-Check 'VMware vmware-vdiskmanager.exe' 'PASS' 'executable found' } else { Add-Check 'VMware vmware-vdiskmanager.exe' 'WARN' 'executable not found' }

$sshCfg = 'C:\ProgramData\ssh\sshd_config'
$hostIp = if ($cfg) { [string]$cfg.host_vmnet_ip } else { '' }
$sshdService = Get-Service -Name sshd -ErrorAction SilentlyContinue
if (-not $sshdService) {
    Add-Check 'OpenSSH sshd binding' 'WARN' 'sshd service not found'
} elseif ($sshdService.Status -ne 'Running') {
    Add-Check 'OpenSSH sshd binding' 'WARN' ('sshd service is ' + [string]$sshdService.Status)
} elseif (Test-Path -LiteralPath $sshCfg) {
    try {
        $listenAddresses = @(Select-String -LiteralPath $sshCfg -Pattern '^\s*ListenAddress\s+(\S+)' | ForEach-Object { $_.Matches[0].Groups[1].Value })
        if ($listenAddresses.Count -gt 0 -and $hostIp -and -not (Is-Placeholder $hostIp) -and $listenAddresses -contains $hostIp) {
            Add-Check 'OpenSSH sshd binding' 'PASS' 'configured VMnet binding found'
        } elseif ($listenAddresses.Count -gt 0) {
            Add-Check 'OpenSSH sshd binding' 'WARN' 'ListenAddress exists but does not match configured host address'
        } else {
            Add-Check 'OpenSSH sshd binding' 'WARN' 'no explicit ListenAddress found'
        }
    } catch { Add-Check 'OpenSSH sshd binding' 'WARN' 'sshd configuration could not be inspected' }
} else {
    Add-Check 'OpenSSH sshd binding' 'WARN' 'sshd_config not found'
}

try {
    $firewallNames = @('AgyVM-OpenSSH-22', 'AgyVM-Proxy-Ports')
    $present = @()
    foreach ($name in $firewallNames) {
        if (Get-Command Get-NetFirewallRule -ErrorAction SilentlyContinue) {
            if (Get-NetFirewallRule -DisplayName $name -ErrorAction SilentlyContinue) { $present += $name }
        }
    }
    if ($present.Count -eq $firewallNames.Count) {
        Add-Check 'Firewall rules' 'PASS' 'required AgyVM rules found'
    } elseif ($present.Count -gt 0) {
        Add-Check 'Firewall rules' 'WARN' 'some required AgyVM rules are missing'
    } else {
        Add-Check 'Firewall rules' 'WARN' 'required AgyVM rules not found'
    }
} catch { Add-Check 'Firewall rules' 'WARN' 'firewall rules could not be inspected' }

if ($cfg -and $cfg.codex_gateway -and $cfg.codex_gateway.enabled) {
    $gwPort = [int]$cfg.codex_gateway.port
    try {
        $proxyText = (& netsh interface portproxy show v4tov4 2>$null | Out-String)
        if ($proxyText -match "(?m)\b$gwPort\b") {
            Add-Check 'Codex gateway portproxy' 'PASS' 'configured portproxy entry found'
        } else {
            Add-Check 'Codex gateway portproxy' 'WARN' 'configured portproxy entry not found'
        }
    } catch { Add-Check 'Codex gateway portproxy' 'WARN' 'portproxy table could not be inspected' }
} else {
    Add-Check 'Codex gateway portproxy' 'WARN' 'optional gateway disabled'
}

$pipeName = if ($cfg) { [string]$cfg.mihomo_pipe_name } else { '' }
if (-not $pipeName -or (Is-Placeholder $pipeName)) {
    Add-Check 'Mihomo named pipe' 'WARN' 'pipe name is not configured'
} else {
    try {
        $pipe = [IO.Pipes.NamedPipeClientStream]::new('.', $pipeName, [IO.Pipes.PipeDirection]::InOut)
        $pipe.Connect(150)
        if ($pipe.IsConnected) {
            Add-Check 'Mihomo named pipe' 'PASS' 'named pipe is reachable'
            $pipe.Dispose()
        } else {
            Add-Check 'Mihomo named pipe' 'WARN' 'named pipe is not connected'
            $pipe.Dispose()
        }
    } catch { Add-Check 'Mihomo named pipe' 'WARN' 'named pipe is not reachable' }
}

$sshUserConfig = Join-Path $env:USERPROFILE '.ssh\config'
$managedPattern = '(?ms)^# >>> vm-agent-guard managed >>>\r?\n.*?^# <<< vm-agent-guard managed <<<\r?\n?'
if (Test-Path -LiteralPath $sshUserConfig) {
    try {
        $sshText = [IO.File]::ReadAllText($sshUserConfig)
        if ($sshText -match $managedPattern) {
            Add-Check 'Managed SSH config block' 'PASS' 'managed block found'
        } else {
            Add-Check 'Managed SSH config block' 'WARN' 'managed block not found'
        }
    } catch { Add-Check 'Managed SSH config block' 'WARN' 'SSH config could not be read' }
} else {
    Add-Check 'Managed SSH config block' 'WARN' 'user SSH config not found'
}

$dataDir = Split-Path -Parent $ConfigPath
$keyPaths = @(
    (Join-Path $dataDir 'id_ed25519_agyguard'),
    (Join-Path $dataDir 'id_ed25519_relay')
)
$keyMissing = 0
foreach ($keyPath in $keyPaths) {
    if (-not (Test-Path -LiteralPath $keyPath)) {
        $keyMissing++
        continue
    }
    try { $null = Get-Acl -LiteralPath $keyPath } catch { $keyMissing++ }
}
if ($keyMissing -eq 0) { Add-Check 'Key files and ACLs' 'PASS' 'private key files exist and ACLs are readable' }
else { Add-Check 'Key files and ACLs' 'WARN' "$keyMissing key file or ACL is unavailable" }

$dpapiPath = Join-Path $dataDir 'vm-cred.dpapi'
if (Test-Path -LiteralPath $dpapiPath) {
    Add-Check 'DPAPI cache' 'PASS' 'encrypted cache file exists'
} else {
    Add-Check 'DPAPI cache' 'WARN' 'encrypted cache file not present'
}

Write-Output ('{0,-34} {1,-6} {2}' -f 'CHECK', 'STATE', 'DETAIL')
Write-Output ('{0,-34} {1,-6} {2}' -f '-----', '-----', '------')
foreach ($check in $script:Checks) {
    Write-Output ('{0,-34} {1,-6} {2}' -f $check.Check, $check.Status, $check.Detail)
}
exit 0
