param(
    [Parameter(Mandatory)][ValidateRange(1,5)][int]$Slot,
    [switch]$InitCred,
    [switch]$ClearCred,
    [switch]$SaveCred,
    [switch]$FullNoPasswd,
    [string]$RelayHostUser = '<HOST_USER>',
    [string]$RelayHostIp = '',
    [int]$WaitSeconds = 120
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ConfigPath = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path $PSScriptRoot 'config.json')) { Join-Path $PSScriptRoot 'config.json' } elseif (Test-Path (Join-Path $Root 'config.json')) { Join-Path $Root 'config.json' } else { throw 'Missing config.json.' }
if (-not (Test-Path $ConfigPath)) { throw 'Missing config.json. Copy config.example.json first.' }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$DataDir = Split-Path $ConfigPath
$Vmrun = [string]$cfg.vmrun_path
$VmRoot = [string]$cfg.vm_root
$VmUser = if ($cfg.vm_user) { [string]$cfg.vm_user } else { 'dev' }
$SshPort = if ($cfg.ssh_port) { [int]$cfg.ssh_port } else { 22 }
$SubnetPrefix = [string]$cfg.subnet_prefix
$Vmx = Join-Path (Join-Path $VmRoot "slot-$Slot") "slot-$Slot.vmx"
$StaticIp = if ($SubnetPrefix -and $SubnetPrefix -notlike '<*>') { "$SubnetPrefix.$(10 + $Slot)" } else { '' }
$KeyPath = Join-Path $DataDir 'id_ed25519_agyguard'
$AskPassExe = Join-Path $DataDir 'askpass.exe'
$CredPath = Join-Path $DataDir 'vm-cred.dpapi'
$RelayKeyPath = Join-Path $DataDir 'id_ed25519_relay'
$RelayHostIp = if ($RelayHostIp) { $RelayHostIp } elseif ($cfg.host_vmnet_ip) { [string]$cfg.host_vmnet_ip } else { '<HOST_VMNET_IP>' }
$ProxyMode = if ($cfg.proxy_mode) { [string]$cfg.proxy_mode } else { 'socks5' }
$ProxyPort = if ($cfg.base_proxy_port) { [int]$cfg.base_proxy_port + $Slot } else { 0 }
$CodexPort = if ($cfg.codex_gateway -and $cfg.codex_gateway.enabled -and $cfg.codex_gateway.port) { [int]$cfg.codex_gateway.port } else { 0 }
$FrontendMode = if ($cfg.frontend_mode) { [string]$cfg.frontend_mode } else { 't3code' }
$GuestBootDir = '/tmp/agy-boot'

function Quote-NativeArgument([string]$Value) {
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $escaped = $Value -replace '(\\*)"', '$1$1\"'
    $escaped = $escaped -replace '(\\+)$', '$1$1'
    return '"' + $escaped + '"'
}

function Save-DpapiCredential([string]$Password) {
    $secure = ConvertTo-SecureString $Password -AsPlainText -Force
    $protected = ConvertFrom-SecureString -SecureString $secure
    [IO.File]::WriteAllText($CredPath, $protected, [Text.UTF8Encoding]::new($false))
    $acl = Get-Acl -LiteralPath $CredPath
    $acl.SetAccessRuleProtection($true, $false)
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'Read', 'Allow'))
    Set-Acl -LiteralPath $CredPath -AclObject $acl
}

function Read-DpapiCredential {
    if (-not (Test-Path $CredPath)) { return $null }
    try {
        $secure = ConvertTo-SecureString (Get-Content -LiteralPath $CredPath -Raw -Encoding UTF8) -ErrorAction Stop
        return (New-Object System.Net.NetworkCredential('', $secure)).Password
    } catch {
        if ($_.Exception.Message -match '(?i)permission denied|access denied') { Remove-Item -LiteralPath $CredPath -Force -ErrorAction SilentlyContinue }
        return $null
    }
}

function Get-Password {
    if ($env:AGY_TMP_PW) { return [string]$env:AGY_TMP_PW }
    $fromDpapi = Read-DpapiCredential
    if ($fromDpapi) { return $fromDpapi }
    $secure = Read-Host 'VM password' -AsSecureString
    $password = (New-Object System.Net.NetworkCredential('', $secure)).Password
    if ($SaveCred -or $InitCred) { Save-DpapiCredential $password }
    return $password
}

if ($ClearCred) { Remove-Item -LiteralPath $CredPath -Force -ErrorAction SilentlyContinue; exit 0 }
if ($InitCred) { $null = Get-Password; exit 0 }

function Invoke-Ssh([string]$Ip, [string]$Command, [string]$Password = '', [string]$InputText = '') {
    $args = @('-i', $KeyPath, '-p', "$SshPort", '-o', 'StrictHostKeyChecking=accept-new')
    if ($Password) { $args += @('-o', 'BatchMode=no', '-o', 'PreferredAuthentications=publickey,password') } else { $args += @('-o', 'BatchMode=yes') }
    $args += "$VmUser@$Ip"
    if ($Command) { $args += $Command }
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = 'ssh.exe'; $psi.Arguments = (($args | ForEach-Object { Quote-NativeArgument ([string]$_) }) -join ' ')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true; $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    if ($Password) { $psi.EnvironmentVariables['AGY_TMP_PW'] = $Password; $psi.EnvironmentVariables['SSH_ASKPASS'] = $AskPassExe; $psi.EnvironmentVariables['SSH_ASKPASS_REQUIRE'] = 'force'; $psi.EnvironmentVariables['DISPLAY'] = 'none' }
    $process = [Diagnostics.Process]::Start($psi)
    if ($InputText) { $process.StandardInput.Write($InputText) }
    $process.StandardInput.Close(); $stdout = $process.StandardOutput.ReadToEnd(); $stderr = $process.StandardError.ReadToEnd(); $process.WaitForExit()
    return [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $stdout; Error = $stderr }
}

function Get-VmxMac {
    $line = Get-Content -LiteralPath $Vmx -ErrorAction SilentlyContinue | Where-Object { $_ -match '^\s*ethernet0\.generatedAddress\s*=' } | Select-Object -First 1
    if ($line -match '"([0-9A-Fa-f:-]+)"') { return $Matches[1].ToLowerInvariant() }
    return ''
}
function Get-LeaseIp {
    $leasePath = 'C:\ProgramData\VMware\vmnetdhcp.leases'
    if (-not (Test-Path $leasePath)) { return '' }
    $mac = Get-VmxMac; if (-not $mac) { return '' }
    $normalizedMac = $mac -replace ':','-'
    $raw = Get-Content -LiteralPath $leasePath -Raw -ErrorAction SilentlyContinue
    $macPattern = "(?i)(?:$([regex]::Escape($mac))|$([regex]::Escape($normalizedMac)))"
    $blocks = [regex]::Matches($raw, '(?is)lease\s+((?:\d{1,3}\.){3}\d{1,3})\s*\{.*?\}')
    foreach ($block in $blocks) {
        if ($block.Value -match $macPattern) { return $block.Groups[1].Value }
    }
    foreach ($line in ($raw -split "`r?`n")) {
        if ($line -notmatch $macPattern) { continue }
        $ipMatch = [regex]::Match($line, '\b(?:\d{1,3}\.){3}\d{1,3}\b')
        if ($ipMatch.Success -and $ipMatch.Value -notmatch '\.0$|\.255$') { return $ipMatch.Value }
    }
    return ''
}
function Get-GuestIp {
    if (-not (Test-Path $Vmx)) { throw "VMX not found: $Vmx" }
    $result = @(& $Vmrun -T ws getGuestIPAddress $Vmx -wait 2>$null)
    $candidate = $result | Where-Object { $_ -match '^\s*(?:\d{1,3}\.){3}\d{1,3}\s*$' } | Select-Object -First 1
    if ($candidate) { return $candidate.Trim() }
    return Get-LeaseIp
}
function Test-SshBanner([string]$Ip) {
    $tcp = New-Object Net.Sockets.TcpClient
    try { $tcp.ReceiveTimeout = 1800; $tcp.SendTimeout = 1800; $tcp.Connect($Ip, $SshPort); $stream = $tcp.GetStream(); $buffer = New-Object byte[] 128; $count = $stream.Read($buffer, 0, $buffer.Length); return ($count -gt 0 -and ([Text.Encoding]::ASCII.GetString($buffer, 0, $count) -match '^SSH-')) } catch { return $false } finally { $tcp.Dispose() }
}
function Repair-SshHostKeys([string]$Ip, [string]$Password) {
    $repair = @'
rm -f /etc/ssh/ssh_host_*
ssh-keygen -A
systemctl reset-failed ssh ssh.socket || true
systemctl restart ssh.socket || systemctl restart ssh
'@
    $scriptB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($repair))
    $passwordB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Password))
    $remote = "printf '%s' '$scriptB64' | base64 -d > /tmp/_g.sh && chmod 700 /tmp/_g.sh && printf '%s' '$passwordB64' | base64 -d | sudo -S -p '' bash /tmp/_g.sh; code=\$?; rm -f /tmp/_g.sh; exit \$code"
    & $Vmrun -T ws -gu $VmUser -gp $Password runScriptInGuest $Vmx '/bin/bash' $remote 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "vmrun SSH host-key repair failed with exit code $LASTEXITCODE" }
    Start-Sleep -Seconds 2
}
function Upload-GuestFiles([string]$Ip, [string]$Password) {
    $files = @('01-init-vm.sh','02-setup-killswitch.sh','03-setup-t3server.sh','bootstrap-slot.sh','relay-functions.sh')
    $null = Invoke-Ssh $Ip "mkdir -p '$GuestBootDir'" $Password
    foreach ($file in $files) {
        $content = Get-Content (Join-Path $Root "guest\$file") -Raw -Encoding UTF8
        $result = Invoke-Ssh $Ip "cat > '$GuestBootDir/$file' && chmod 700 '$GuestBootDir/$file'" $Password $content
        if ($result.ExitCode -ne 0) { throw "SSH upload failed for $file`: $($result.Error.Trim())" }
    }
    if (Test-Path $RelayKeyPath) {
        $relayKey = Get-Content -LiteralPath $RelayKeyPath -Raw -Encoding ASCII
        $relayResult = Invoke-Ssh $Ip "cat > '$GuestBootDir/id_ed25519_relay' && chmod 600 '$GuestBootDir/id_ed25519_relay'" $Password $relayKey
        if ($relayResult.ExitCode -ne 0) { throw "SSH upload failed for id_ed25519_relay`: $($relayResult.Error.Trim())" }
    }
    $relayConfig = "RELAY_HOST_IP='$RelayHostIp'`nRELAY_HOST_USER='$RelayHostUser'`nHOST_VMNET_IP='$RelayHostIp'`nPROXY_MODE='$ProxyMode'`nPROXY_PORT='$ProxyPort'`nFRONTEND_MODE='$FrontendMode'`n"
    if ($CodexPort -gt 0) { $relayConfig += "CODEX_PORT='$CodexPort'`n" }
    $relayConfigB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($relayConfig))
    $configResult = Invoke-Ssh $Ip "printf '%s' '$relayConfigB64' | base64 -d > '$GuestBootDir/relay.env' && chmod 600 '$GuestBootDir/relay.env'" $Password
    if ($configResult.ExitCode -ne 0) { throw "SSH upload failed for relay.env`: $($configResult.Error.Trim())" }
}
function Remove-SshHostKey([string]$Ip) { if ($Ip) { & ssh-keygen -R $Ip 2>$null | Out-Null } }

try {
    $GuestIp = Get-GuestIp
    if (-not $GuestIp) { throw 'Unable to determine the guest DHCP address from vmrun or vmnetdhcp.leases.' }
    Write-Output "DHCP_IP=$GuestIp"
    $Password = ''
    if (-not (Test-SshBanner $GuestIp)) {
        $Password = Get-Password; Repair-SshHostKeys $GuestIp $Password
        if (-not (Test-SshBanner $GuestIp)) { throw "SSH banner remained empty or reset at ${GuestIp}:22 after host-key repair." }
    }
    $keyReady = $false
    if (Test-Path $KeyPath) { $keyProbe = Invoke-Ssh $GuestIp 'true'; $keyReady = ($keyProbe.ExitCode -eq 0) }
    if (-not $keyReady -and -not $Password) { $Password = Get-Password }
    if (-not $keyReady) { $passwordProbe = Invoke-Ssh $GuestIp 'true' $Password; if ($passwordProbe.ExitCode -ne 0) { throw "SSH authentication failed: $($passwordProbe.Error.Trim())" } }
    $uploadPassword = if ($keyReady) { '' } else { $Password }
    Upload-GuestFiles $GuestIp $uploadPassword
    $sudoTrue = Invoke-Ssh $GuestIp 'sudo -n true' $uploadPassword
    $sudoList = Invoke-Ssh $GuestIp "sudo -n -l /bin/bash $GuestBootDir/bootstrap-slot.sh" $uploadPassword
    $zeroBlock = ($sudoTrue.ExitCode -eq 0 -and $sudoList.ExitCode -eq 0)
    if (-not $zeroBlock -and -not $Password) { $Password = Get-Password }
    $fullPrefix = if ($FullNoPasswd) { 'FULL_NOPASSWD=1 ' } else { '' }
    $bootstrapArgs = "$Slot"
    if ($FullNoPasswd) { $bootstrapArgs += ' --full-nopasswd' }
    $command = "${fullPrefix}sudo -S -p '' /bin/bash $GuestBootDir/bootstrap-slot.sh $bootstrapArgs"
    if ($zeroBlock) { $command = "${fullPrefix}sudo -n /bin/bash $GuestBootDir/bootstrap-slot.sh $bootstrapArgs" }
    $stdin = if ($zeroBlock) { '' } else { "$Password`n" }
    $runPassword = ''
    if (-not $keyReady) { $runPassword = $Password }
    $run = Invoke-Ssh $GuestIp $command $runPassword $stdin
    if ($run.ExitCode -ne 0) { throw "Guest bootstrap failed: $($run.Error.Trim())" }
    Write-Output $run.Output
    $canRequestReboot = $FullNoPasswd -or $Password
    if ($canRequestReboot) {
        $rebootCommand = if ($FullNoPasswd) { 'sudo -n systemctl reboot' } else { "printf '%s`n' '$Password' | sudo -S -p '' systemctl reboot" }
        $reboot = Invoke-Ssh $GuestIp $rebootCommand $runPassword
        if ($reboot.ExitCode -ne 0 -and $reboot.Error -notmatch '(?i)broken pipe|connection reset|closed') { throw "Guest reboot request failed: $($reboot.Error.Trim())" }
        $deadline = (Get-Date).AddSeconds($WaitSeconds)
        while ((Get-Date) -lt $deadline -and (Test-SshBanner $GuestIp)) { Start-Sleep -Seconds 2 }
        while ((Get-Date) -lt $deadline -and -not (Test-SshBanner $GuestIp)) { Start-Sleep -Seconds 2 }
        Write-Output 'REBOOT_WAIT=COMPLETE'
    } else { Write-Output 'REBOOT_WAIT=SKIPPED_NO_PASSWORD_AFTER_ONE_TIME_SUDO_CLEANUP' }
    if ($StaticIp -and $canRequestReboot) { Remove-SshHostKey $StaticIp; Write-Output "STATIC_IP_EXPECTED=$StaticIp"; Write-Output "STATIC_IP_SSH_BANNER=$(if(Test-SshBanner $StaticIp){'OK'}else{'NOT_READY'})" }
    Write-Output "AUTH_TIER=$(if($keyReady -and $zeroBlock){'1+2'}elseif($keyReady){'1+3'}else{'3'})"
} finally { Remove-Item Env:AGY_TMP_PW -ErrorAction SilentlyContinue }
