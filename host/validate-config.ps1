[CmdletBinding()]
param(
    [string]$ConfigPath = '.\config.json',
    [switch]$AllowPlaceholders
)

$ErrorActionPreference = 'Stop'
$required = @(
    'frontend_mode', 'proxy_mode', 'quota_provider', 'vm_root', 'template_vmx',
    'vmrun_path', 'bare_repo', 'host_vmnet_ip', 'subnet_prefix', 'vm_user',
    'base_proxy_port', 'base_tunnel_port', 'cooldown_hours', 'slots',
    'proxy_group_pattern', 'ssh_port', 'delay_test_url', 'ip_check_url',
    'codex_gateway'
)
$frontendModes = @('t3code', 'vscode-ssh', 'terminal')
$proxyModes = @('mihomo-pipe', 'socks5', 'none')
$quotaProviders = @('agy-usage', 'none')

function Get-ConfigProperty {
    param([Parameter(Mandatory)]$Object, [Parameter(Mandatory)][string]$Name)
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Test-Placeholder {
    param($Value)
    return ($Value -is [string] -and $Value -match '<[^>\r\n]+>')
}

function Assert-Port {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Value)
    if ($Value -isnot [int] -and $Value -isnot [long] -and $Value -isnot [double] -and $Value -isnot [decimal]) {
        throw "$Name must be an integer port."
    }
    if ([int64]$Value -lt 1 -or [int64]$Value -gt 65535 -or [int64]$Value -ne [math]::Truncate([double]$Value)) {
        throw "$Name must be between 1 and 65535."
    }
}

function Add-Port {
    param([Parameter(Mandatory)][hashtable]$Ports, [Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Value)
    Assert-Port $Name $Value
    $port = [int]$Value
    if ($Ports.ContainsKey($port)) { throw "Port overlap on $port between $($Ports[$port]) and $Name." }
    $Ports[$port] = $Name
}

try {
    $resolved = (Get-Item -LiteralPath $ConfigPath -ErrorAction Stop).FullName
    $raw = [IO.File]::ReadAllText($resolved)
    if (-not $AllowPlaceholders -and $raw -match '<[^>\r\n]+>') {
        throw 'Configuration contains placeholders. Use -AllowPlaceholders only for CI or replace them first.'
    }
    try { $cfg = $raw | ConvertFrom-Json } catch { throw "Invalid JSON: $($_.Exception.Message)" }
    if ($null -eq $cfg -or $cfg -is [array]) { throw 'Configuration root must be a JSON object.' }

    foreach ($name in $required) {
        $value = Get-ConfigProperty $cfg $name
        if ($null -eq $value -or ([string]$value).Length -eq 0) {
            throw "Missing required field: $name"
        }
    }

    $frontend = [string](Get-ConfigProperty $cfg 'frontend_mode')
    $proxy = [string](Get-ConfigProperty $cfg 'proxy_mode')
    $quota = [string](Get-ConfigProperty $cfg 'quota_provider')
    if ($frontendModes -notcontains $frontend) { throw "Invalid frontend_mode: $frontend" }
    if ($proxyModes -notcontains $proxy) { throw "Invalid proxy_mode: $proxy" }
    if ($quotaProviders -notcontains $quota) { throw "Invalid quota_provider: $quota" }

    $slots = Get-ConfigProperty $cfg 'slots'
    if ($slots -isnot [int] -and $slots -isnot [long] -or [int]$slots -lt 1 -or [int]$slots -gt 256) {
        throw 'slots must be an integer between 1 and 256.'
    }
    $cooldown = Get-ConfigProperty $cfg 'cooldown_hours'
    if ($cooldown -isnot [int] -and $cooldown -isnot [long] -and $cooldown -isnot [double] -and $cooldown -isnot [decimal]) { throw 'cooldown_hours must be numeric.' }
    if ([double]$cooldown -lt 0) { throw 'cooldown_hours cannot be negative.' }

    $ports = @{}
    Add-Port $ports 'ssh_port' (Get-ConfigProperty $cfg 'ssh_port')
    $baseProxy = Get-ConfigProperty $cfg 'base_proxy_port'
    $baseTunnel = Get-ConfigProperty $cfg 'base_tunnel_port'
    Assert-Port 'base_proxy_port' $baseProxy
    Assert-Port 'base_tunnel_port' $baseTunnel
    for ($slot = 1; $slot -le [int]$slots; $slot++) {
        Add-Port $ports "slot $slot proxy" ([int]$baseProxy + $slot)
        Add-Port $ports "slot $slot tunnel" ([int]$baseTunnel + $slot)
    }

    $gateway = Get-ConfigProperty $cfg 'codex_gateway'
    if ($null -eq $gateway) { throw 'codex_gateway must be an object.' }
    $enabled = Get-ConfigProperty $gateway 'enabled'
    if ($enabled -isnot [bool]) { throw 'codex_gateway.enabled must be boolean.' }
    $gatewayPort = Get-ConfigProperty $gateway 'port'
    Assert-Port 'codex_gateway.port' $gatewayPort
    if ($enabled) { Add-Port $ports 'codex_gateway.port' $gatewayPort }

    foreach ($nested in @('compute', 'relay', 'frontend', 'proxy', 'quota', 'guard', 'slots_override')) {
        $value = Get-ConfigProperty $cfg $nested
        if ($null -ne $value -and $value -is [string]) { throw "$nested must be an object when provided." }
    }
    $nestedCompute = Get-ConfigProperty $cfg 'compute'
    if ($nestedCompute) {
        $provider = Get-ConfigProperty $nestedCompute 'provider'
        if ($provider -and @('local-vm', 'cloud-ssh') -notcontains [string]$provider) { throw "Invalid compute.provider: $provider" }
    }
    $nestedRelay = Get-ConfigProperty $cfg 'relay'
    if ($nestedRelay) {
        $remoteGit = Get-ConfigProperty $nestedRelay 'remote_git'
        if ($remoteGit -and @('local', 'remote') -notcontains [string]$remoteGit) { throw "Invalid relay.remote_git: $remoteGit" }
    }
    $nestedFrontend = Get-ConfigProperty $cfg 'frontend'
    if ($nestedFrontend) {
        $mode = Get-ConfigProperty $nestedFrontend 'mode'
        if ($mode -and $frontendModes -notcontains [string]$mode) { throw "Invalid frontend.mode: $mode" }
    }
    $nestedProxy = Get-ConfigProperty $cfg 'proxy'
    if ($nestedProxy) {
        $mode = Get-ConfigProperty $nestedProxy 'mode'
        if ($mode -and $proxyModes -notcontains [string]$mode) { throw "Invalid proxy.mode: $mode" }
    }
    $nestedQuota = Get-ConfigProperty $cfg 'quota'
    if ($nestedQuota) {
        $provider = Get-ConfigProperty $nestedQuota 'provider'
        if ($provider -and $quotaProviders -notcontains [string]$provider) { throw "Invalid quota.provider: $provider" }
    }
    $version = Get-ConfigProperty $cfg 'config_version'
    if ($null -ne $version -and @([int]1, [int]2) -notcontains [int]$version) { throw 'config_version must be 1 or 2.' }

    Write-Output ("VALID config={0} slots={1} ports={2}" -f $resolved, $slots, $ports.Count)
}
catch {
    Write-Error $_.Exception.Message
    exit 1
}
