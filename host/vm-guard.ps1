param(
    [Parameter(Mandatory)][ValidateSet('status','start','stop','tunnel')][string]$Action,
    [ValidateRange(1,5)][int]$Slot,
    [switch]$NoGui,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ConfigPath = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path (Split-Path $Root) 'config.json')) { Join-Path (Split-Path $Root) 'config.json' } else { Join-Path $Root 'config.json' }
if (-not (Test-Path $ConfigPath)) { throw "Missing config.json. Copy config.example.json first." }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$statePath = Join-Path (Split-Path $ConfigPath) 'state.json'
$vmrun = [string]$cfg.vmrun_path
$slots = [int]$cfg.slots
$vmRoot = [string]$cfg.vm_root
$prefix = [string]$cfg.subnet_prefix
$user = [string]$cfg.vm_user
$sshPort = if ($cfg.ssh_port) { [int]$cfg.ssh_port } else { 22 }
$baseTunnel = [int]$cfg.base_tunnel_port
$cooldownHours = [double]$cfg.cooldown_hours
$ipCheckUrl = if ($cfg.ip_check_url) { [string]$cfg.ip_check_url } else { '' }

function Get-State {
    if (Test-Path $statePath) { return (Get-Content $statePath -Raw -Encoding UTF8 | ConvertFrom-Json) }
    return [pscustomobject]@{ LastSlot=''; LastStopUtc=''; LastExitIp='' }
}
function Save-State([string]$lastSlot,[string]$lastStopUtc,[string]$lastExitIp) {
    $obj = [pscustomobject]@{ LastSlot=$lastSlot; LastStopUtc=$lastStopUtc; LastExitIp=$lastExitIp }
    [IO.File]::WriteAllText($statePath, ($obj | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
}
function Get-Meta([int]$value) {
    $dir = Join-Path $vmRoot "slot-$value"
    [pscustomobject]@{ Slot=$value; Dir=$dir; Vmx=(Join-Path $dir "slot-$value.vmx"); Ip="$prefix.$(10 + $value)"; Tunnel=($baseTunnel + $value) }
}
function Get-Running {
    if (-not (Test-Path $vmrun)) { return @() }
    @(& $vmrun list 2>$null | Select-Object -Skip 1 | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}
function Read-ExitIp([int]$value) {
    $meta = Get-Meta $value
    if (-not $cfg.host_vmnet_ip -or $cfg.proxy_mode -eq 'none' -or -not $ipCheckUrl) { return '' }
    try { return (& curl.exe -s --max-time 5 -x "socks5h://$($cfg.host_vmnet_ip):$([int]$cfg.base_proxy_port + $value)" $ipCheckUrl).Trim() } catch { return '' }
}
function Ensure-Slot([int]$value) { if ($value -lt 1 -or $value -gt $slots) { throw "Slot must be between 1 and $slots." } }

$state = Get-State
switch ($Action) {
    'status' {
        $running = Get-Running
        Write-Output ("running={0}" -f $running.Count)
        if ($state.LastStopUtc) {
            $last = [DateTimeOffset]::Parse([string]$state.LastStopUtc).UtcDateTime
            $hours = ((Get-Date).ToUniversalTime() - $last).TotalHours
            Write-Output ("cooldown_elapsed_hours={0:N2}" -f [math]::Max(0,$hours))
        } else { Write-Output 'cooldown_elapsed_hours=unknown' }
        Write-Output ("last_slot={0}" -f $state.LastSlot)
        Write-Output ("last_exit_ip={0}" -f $state.LastExitIp)
    }
    'start' {
        Ensure-Slot $Slot
        $meta = Get-Meta $Slot
        if (-not (Test-Path $meta.Vmx)) { throw "VMX not found: $($meta.Vmx)" }
        $running = @(Get-Running)
        $metaPath = [IO.Path]::GetFullPath($meta.Vmx)
        $other = @($running | Where-Object {
            try { [IO.Path]::GetFullPath($_) -ne $metaPath } catch { $true }
        })
        if ($other.Count -gt 0 -and -not $Force) { throw "Another VM is already running: $($other[0])" }
        if (-not $Force -and $state.LastStopUtc -and $state.LastSlot -and $state.LastSlot -ne "slot-$Slot") {
            $last = [DateTimeOffset]::Parse([string]$state.LastStopUtc).UtcDateTime
            if (((Get-Date).ToUniversalTime() - $last).TotalHours -lt $cooldownHours) { Write-Warning ('Cooldown notice: less than {0}h since last stop (continuing without blocking).' -f $cooldownHours) }
        }
        $mode = if ($NoGui) { 'nogui' } else { 'gui' }
        & $vmrun -T ws start $meta.Vmx $mode
        if ($LASTEXITCODE -ne 0) { throw "vmrun start failed with exit code $LASTEXITCODE" }
    }
    'stop' {
        Ensure-Slot $Slot
        $meta = Get-Meta $Slot
        & $vmrun -T ws stop $meta.Vmx soft
        if ($LASTEXITCODE -ne 0 -and -not $Force) { throw "vmrun stop failed with exit code $LASTEXITCODE" }
        Save-State "slot-$Slot" ((Get-Date).ToUniversalTime().ToString('o')) (Read-ExitIp $Slot)
    }
    'tunnel' {
        Ensure-Slot $Slot
        $meta = Get-Meta $Slot
        $key = Join-Path (Split-Path $ConfigPath) 'id_ed25519_agyguard'
        & ssh.exe -N -L "$($meta.Tunnel):127.0.0.1:3773" -i $key -p $sshPort "$user@$($meta.Ip)"
    }
}
