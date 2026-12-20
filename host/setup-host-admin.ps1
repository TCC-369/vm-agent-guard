[CmdletBinding()]
param([switch]$SelfElevate)
$ErrorActionPreference = "Stop"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    if ($SelfElevate) {
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"") -Verb RunAs -Wait -PassThru
        exit $proc.ExitCode
    }
    throw "Please run this script as Administrator (or pass -SelfElevate)."
}

$Root = Split-Path -Parent $PSScriptRoot
$configCandidates = @((Join-Path $PSScriptRoot 'config.json'), (Join-Path $Root 'config.json'), (Join-Path $Root 'runtime\config.json'))
$ConfigPath = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } else { $configCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1 }
if (-not $ConfigPath) { throw 'Missing config.json.' }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$HostIp    = [string]$cfg.host_vmnet_ip
$BareRoot  = if ($cfg.bare_root) { [string]$cfg.bare_root } elseif ($cfg.relay -and $cfg.relay.bare_root) { [string]$cfg.relay.bare_root } else { Split-Path -Parent ([string]$cfg.bare_repo) }
$Subnet    = "$($cfg.subnet_prefix).0/24"
$BasePort  = [int]$cfg.base_proxy_port
$PortEnd   = $BasePort + [int]$cfg.slots
$BareRepo  = if ($cfg.bare_repo) { [string]$cfg.bare_repo } else { Join-Path $BareRoot 'project.git' }
$VmRoot    = [string]$cfg.vm_root

# 1) Ensure OpenSSH Server is installed
$sshdSvc = Get-Service sshd -ErrorAction SilentlyContinue
if (-not $sshdSvc) {
    try {
        Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 -ErrorAction Stop | Out-Null
    } catch {
        Write-Host "Falling back to winget Microsoft.OpenSSH.Preview..." -ForegroundColor Yellow
        winget install --id Microsoft.OpenSSH.Preview -e --override "ADDLOCAL=Server /qn /norestart" --accept-source-agreements --accept-package-agreements
    }
}

Start-Service sshd -ErrorAction SilentlyContinue
Set-Service -Name sshd -StartupType Automatic

# 2) Bind sshd STRICTLY to VMnet8 host IP (prepend before any Match block, no BOM)
$sshdCfg = "C:\ProgramData\ssh\sshd_config"
if (Test-Path $sshdCfg) {
    $content = [System.IO.File]::ReadAllText($sshdCfg, [System.Text.Encoding]::UTF8)
    $content = [regex]::Replace($content, "(?m)^ListenAddress\s+.*$\r?\n?", "")
    $content = "ListenAddress $HostIp`r`n" + $content
    [System.IO.File]::WriteAllText($sshdCfg, $content, (New-Object System.Text.UTF8Encoding($false)))
    $sshdExe = (Get-Command sshd.exe -ErrorAction SilentlyContinue).Source
    if ($sshdExe) { & $sshdExe -t -f $sshdCfg }
    Restart-Service sshd
}

# 3) Prepare administrators_authorized_keys with strict language-neutral SID ACLs
$authFile = "C:\ProgramData\ssh\administrators_authorized_keys"
if (-not (Test-Path $authFile)) { New-Item -ItemType File -Path $authFile -Force | Out-Null }
icacls $authFile /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" | Out-Null

$relayCandidates = @((Join-Path $PSScriptRoot 'id_ed25519_relay.pub'), (Join-Path $Root 'runtime\id_ed25519_relay.pub'))
$relayPubPath = $relayCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $relayPubPath) { throw 'Missing relay public key. Run install.ps1 first.' }
$relayPub = (Get-Content -LiteralPath $relayPubPath -Raw -Encoding ASCII).Trim()
$gatePath = ((Join-Path (Split-Path $relayPubPath) 'git-only-gate.ps1') -replace '\\','/')
$relayLine = "restrict,command=`"powershell.exe -NoProfile -ExecutionPolicy Bypass -File $gatePath`" $relayPub"
$authLines = @(Get-Content -LiteralPath $authFile -Encoding ASCII -ErrorAction SilentlyContinue | Where-Object { $_ -notmatch [regex]::Escape($relayPub) })
$authLines += $relayLine
[IO.File]::WriteAllLines($authFile, $authLines, [Text.Encoding]::ASCII)
Write-Host 'Relay key registered once - cloning additional slots requires ZERO further Administrator steps.' -ForegroundColor Green

# 4) Scoped firewall rules (VMnet8 subnet only)
$rules = @(
    @{ Name = "AgyVM-Proxy-Ports"; Port = "$($BasePort + 1)-$PortEnd" },
    @{ Name = "AgyVM-OpenSSH-22";  Port = "22" }
)
foreach ($r in $rules) {
    Remove-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Action Allow -Protocol TCP -LocalPort $r.Port -RemoteAddress $Subnet -Profile Any | Out-Null
}

# 5) Create directories, persist bare_root for multi-repo gate & initialize bare Git relay
foreach ($d in @($VmRoot, $BareRoot, (Split-Path $BareRepo), (Join-Path $VmRoot "shared_ro"), (Join-Path $VmRoot "drop"))) {
    New-Item -ItemType Directory -Force -Path $d | Out-Null
}
if (-not $cfg.bare_root -and $BareRoot) {
    $cfg | Add-Member -NotePropertyName 'bare_root' -NotePropertyValue $BareRoot -Force
    [IO.File]::WriteAllText($ConfigPath, (($cfg | ConvertTo-Json -Depth 10) + [Environment]::NewLine), [Text.UTF8Encoding]::new($false))
}
$srcGate = Join-Path $PSScriptRoot 'git-only-gate.ps1'
$dstGate = Join-Path (Split-Path $relayPubPath) 'git-only-gate.ps1'
if ((Test-Path -LiteralPath $srcGate -PathType Leaf) -and ([IO.Path]::GetFullPath($srcGate) -ine [IO.Path]::GetFullPath($dstGate))) {
    Copy-Item -LiteralPath $srcGate -Destination $dstGate -Force
}
if (-not (Test-Path (Join-Path $BareRepo "HEAD"))) {
    & ([string]$cfg.git_exe) init --bare $BareRepo | Out-Null
}

# Optional: bridge a local OpenAI/Codex-compatible gateway (e.g. Magpie) ONLY onto VMnet8.
# Never route Google/Antigravity OAuth accounts through third-party gateways.
if ($cfg.codex_gateway -and $cfg.codex_gateway.enabled) {
    $gwPort = [int]$cfg.codex_gateway.port
    netsh interface portproxy delete v4tov4 listenaddress=$HostIp listenport=$gwPort 2>$null | Out-Null
    netsh interface portproxy add v4tov4 listenaddress=$HostIp listenport=$gwPort connectaddress=127.0.0.1 connectport=$gwPort | Out-Null
    Remove-NetFirewallRule -DisplayName "AgyVM-Codex-Gateway-$gwPort" -ErrorAction SilentlyContinue
    New-NetFirewallRule -DisplayName "AgyVM-Codex-Gateway-$gwPort" -Direction Inbound -Action Allow -Protocol TCP -LocalPort $gwPort -RemoteAddress $Subnet -Profile Any | Out-Null
    Write-Host "Optional Codex gateway bridged on ${HostIp}:${gwPort} -> 127.0.0.1:${gwPort}" -ForegroundColor Cyan
}
Write-Host "Host admin setup complete (sshd bound strictly to ${HostIp}:22)." -ForegroundColor Green
