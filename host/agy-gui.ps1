Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing

$Root        = Split-Path -Parent $PSScriptRoot
$ConfigFile  = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path "C:\ProgramData\AgyGuard\config.json") { "C:\ProgramData\AgyGuard\config.json" } elseif (Test-Path (Join-Path $Root "config.json")) { Join-Path $Root "config.json" } else { Join-Path $Root "config.example.json" }
$cfg         = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
$DataDir     = Split-Path -Parent $ConfigFile

$GuardScript          = Join-Path $PSScriptRoot "vm-guard.ps1"
$CloneScript          = Join-Path $PSScriptRoot "clone-vm.ps1"
$FetchScript          = Join-Path $PSScriptRoot "fetch-quota.ps1"
$BootstrapScript      = Join-Path $PSScriptRoot "bootstrap-vm.ps1"
$ConnectRelayScript   = Join-Path $PSScriptRoot "connect-vm-relay.ps1"
$ConnectGatewayScript = Join-Path $PSScriptRoot "connect-agent-gateway.ps1"
$RunnerPresetScript   = Join-Path $PSScriptRoot "set-runner-preset.ps1"
$StateFile       = Join-Path $DataDir "state.json"
$QuotaFile       = Join-Path $DataDir "quota.json"
$CredFile        = Join-Path $DataDir "vm-cred.dpapi"
$IconPath        = Join-Path $DataDir "AgyGuard.ico"
$KeyPath         = Join-Path $DataDir "id_ed25519_agyguard"
$PubKeyPath      = Join-Path $DataDir "id_ed25519_agyguard.pub"
$AskPassExe      = Join-Path $DataDir "askpass.exe"

$Vmrun       = [string]$cfg.vmrun_path
$T3Exe       = [string]$cfg.t3_exe
$VmUser      = if ($cfg.vm_user) { [string]$cfg.vm_user } else { "dev" }
$FrontendMode = if ($cfg.frontend_mode) { [string]$cfg.frontend_mode } else { "t3code" }
$ProxyMode    = if ($cfg.proxy_mode) { [string]$cfg.proxy_mode } else { "mihomo-pipe" }
$QuotaProvider = if ($cfg.quota_provider) { [string]$cfg.quota_provider } else { "agy-usage" }
$WorkspaceDir = if ($cfg.workspace_dir) { [string]$cfg.workspace_dir } else { "/home/$VmUser/workspace" }
$SshAliasPrefix = if ($cfg.ssh_alias_prefix) { [string]$cfg.ssh_alias_prefix } else { "vm-slot-" }
$adapterCandidates = @(
    (Join-Path $DataDir "adapters\$FrontendMode.json"),
    (Join-Path $Root "adapters\$FrontendMode.json")
)
$adapterPath = $adapterCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
$FrontendAdapter = $null
if ($adapterPath) { try { $FrontendAdapter = Get-Content $adapterPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch {} }
if (-not $FrontendAdapter) {
    $FrontendAdapter = [pscustomobject]@{ id = "t3code"; label = "T3 Code"; guest_port = 3773; launch = '${t3_exe}' }
}
$script:FrontendAdapter = $FrontendAdapter
$script:FrontendAdapterId = [string]$FrontendAdapter.id
$script:FrontendLabel = [string]$FrontendAdapter.label
$PipeNameConfigured = [bool]$cfg.mihomo_pipe_name
$PipeName    = if ($PipeNameConfigured) { [string]$cfg.mihomo_pipe_name } else { "MihomoParty\mihomo" }
$DelayUrl    = if ($cfg.delay_test_url -and $cfg.delay_test_url -notlike "<*>") { [string]$cfg.delay_test_url } else { "http://www.gstatic.com/generate_204" }
$SlotCount   = if ($cfg.slots -and [int]$cfg.slots -gt 0) { [int]$cfg.slots } else { 5 }
$AutoProxyGroupDiscovery = -not [bool]$cfg.proxy_group_pattern
$CooldownHrs = if ($null -ne $cfg.cooldown_hours) { [double]$cfg.cooldown_hours } else { 6 }
$SubnetPrefix = if ($cfg.subnet_prefix) { [string]$cfg.subnet_prefix } else { "192.168.187" }
$BaseProxyPort = if ($cfg.base_proxy_port -and [int]$cfg.base_proxy_port -gt 0) { [int]$cfg.base_proxy_port } else { 17890 }
$BaseTunnelPort = if ($cfg.base_tunnel_port -and [int]$cfg.base_tunnel_port -gt 0) { [int]$cfg.base_tunnel_port } else { 13770 }

$SlotMeta = @{}
foreach ($i in 1..$SlotCount) {
    $grpPattern = if ($cfg.proxy_group_pattern) { [string]$cfg.proxy_group_pattern } else { "VM{slot}-Exit" }
    $ov = $null
    if ($cfg.slots_override) {
        $pOv = $cfg.slots_override.PSObject.Properties["$i"]
        if ($pOv) { $ov = $pOv.Value }
    }
    $isRemoteSlot = $false
    if ($ov -and (([string]$ov.mode) -eq "remote" -or -not [string]::IsNullOrWhiteSpace([string]$ov.target_host))) {
        $isRemoteSlot = $true
    } elseif ([string]::IsNullOrWhiteSpace([string]$cfg.vmrun_path) -or [string]::IsNullOrWhiteSpace([string]$cfg.vm_root)) {
        $isRemoteSlot = $true
    }
    $slotIp = if ($ov -and $ov.target_host) { [string]$ov.target_host } elseif ($ov -and $ov.ip) { [string]$ov.ip } else { "$SubnetPrefix.$((10 + $i))" }
    $slotLabel = if ($ov -and $ov.label) { [string]$ov.label } elseif ($isRemoteSlot) { "Slot $i · $slotIp" } else { "Slot $i · .$((10 + $i))" }
    $slotVmx = ""
    if (-not $isRemoteSlot) {
        if ($ov -and $ov.vmx) {
            $slotVmx = [string]$ov.vmx
        } elseif ($cfg.vm_root) {
            $slotVmx = Join-Path ([string]$cfg.vm_root) "agy-vm-$i\agy-vm-$i.vmx"
        }
    }
    $SlotMeta[$i] = @{
        Name     = $slotLabel
        Group    = $grpPattern.Replace("{slot}", "$i")
        Vmx      = $slotVmx
        Ip       = $slotIp
        Tunnel   = $BaseTunnelPort + $i
        Proxy    = $BaseProxyPort + $i
        IsRemote = $isRemoteSlot
    }
}
$script:ActiveProc = $null
$script:ActiveOut  = $null
$script:ActiveErr  = $null
$script:ActiveTag  = ""
$script:NextStep   = $null
$script:QuotaProc  = $null
$script:QuotaOut   = $null
$script:QuotaErr   = $null
$script:QuotaSlot  = 0
$script:QuotaStartedAt  = $null
$script:QuotaTimeoutSec = 45
$script:AutoQuotaFetched = @{}
$script:LastDetail = ""
$script:SuppressSlotChange = $false
$script:SlotNodes = @{}
$script:NodeDelays = @{}
$script:HeadlessTest = ($env:AGYGUARD_HEADLESS_TEST -eq '1')
$script:HeadlessDialogs = [System.Collections.Generic.List[string]]::new()

# ===== 色彩辅助 =====
$BrushConv = New-Object System.Windows.Media.BrushConverter
function New-Brush([string]$Hex) { return $BrushConv.ConvertFromString($Hex) }
$bText   = New-Brush "#ECEFF6"
$bMuted  = New-Brush "#8E96A8"
$bDim    = New-Brush "#5C6476"
$bGreen  = New-Brush "#34D399"
$bGreenBg= New-Brush "#152E28"
$bGreenBd= New-Brush "#2634D399"
$bAmber  = New-Brush "#FBBF24"
$bAmberBg= New-Brush "#2B2415"
$bAmberBd= New-Brush "#33FBBF24"
$bRed    = New-Brush "#F87171"
$bOffBg  = New-Brush "#181C26"
$bOffBd  = New-Brush "#262C3A"
$bCardBd = New-Brush "#1E2433"
$bCardBg = New-Brush "#141822"
$bCyan   = New-Brush "#38BDF8"

function New-GradBrush([string]$Hex1, [string]$Hex2) {
    $lg = New-Object System.Windows.Media.LinearGradientBrush
    $lg.StartPoint = New-Object System.Windows.Point(0, 0)
    $lg.EndPoint   = New-Object System.Windows.Point(1, 0)
    $lg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.ColorConverter]::ConvertFromString($Hex1)), 0.0))
    $lg.GradientStops.Add((New-Object System.Windows.Media.GradientStop ([System.Windows.Media.ColorConverter]::ConvertFromString($Hex2)), 1.0))
    return $lg
}

$bGem5hOk    = New-GradBrush "#3B82F6" "#22D3EE"
$bGemWkOk    = New-GradBrush "#4F46E5" "#60A5FA"
$b3pOk       = New-GradBrush "#8B5CF6" "#D946EF"
$bBarWarn    = New-GradBrush "#D97706" "#FBBF24"
$bBarCrit    = New-GradBrush "#DC2626" "#FB7185"

# ===== 底层工具函数 =====
function Read-QuotaMap {
    $map = @{}
    if (Test-Path $QuotaFile) {
        try {
            $obj = Get-Content $QuotaFile -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $obj.PSObject.Properties) { $map[$p.Name] = $p.Value }
        } catch {}
    }
    return $map
}

function Format-ResetHint([string]$ResetUtc, [double]$Percent = 100) {
    if (-not $ResetUtc) {
        if ($Percent -ge 99.5) { return "满额" }
        return ""
    }
    try {
        $rt = [DateTimeOffset]::Parse($ResetUtc).UtcDateTime
        $mins = ($rt - (Get-Date).ToUniversalTime()).TotalMinutes
        if ($mins -le 0) { return "已重置" }
        if ($mins -lt 60) { return ("{0:N0}m 后重置" -f $mins) }
        $hrs = $mins / 60.0
        if ($hrs -lt 48) { return ("{0:N1}h 后重置" -f $hrs) }
        return ("{0:N1}d 后重置" -f ($hrs / 24.0))
    } catch { return "" }
}

$script:PipeName = $PipeName
$script:PipeNameConfigured = $PipeNameConfigured
function Test-MihomoPipeAvailable([string]$Name) {
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    try {
        $entry = Get-ChildItem '\\.\pipe\' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -eq $Name } |
            Select-Object -First 1
        return ($null -ne $entry)
    } catch {
        return $false
    }
}
function Resolve-MihomoPipe {
    if ($script:PipeName -and (Test-MihomoPipeAvailable $script:PipeName)) { return $script:PipeName }
    if ($script:PipeNameConfigured) { return $script:PipeName }
    $candidates = @($script:PipeName, 'MihomoParty\mihomo', 'Sparkle\mihomo', 'verge-mihomo', 'mihomo') | Where-Object { $_ } | Select-Object -Unique
    foreach ($c in $candidates) {
        if (Test-MihomoPipeAvailable $c) { $script:PipeName = $c; return $c }
    }
    try {
        $found = Get-ChildItem '\\.\pipe\' -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)mihomo|verge-mihomo|clash' } | Select-Object -First 1
        if ($found) { $script:PipeName = $found.Name; return $found.Name }
    } catch {}
    return $script:PipeName
}

function Invoke-MihomoPipe([string]$Method, [string]$Path, [string]$Body = "") {
    try {
        $activePipe = Resolve-MihomoPipe
        $pipe = New-Object System.IO.Pipes.NamedPipeClientStream(".", $activePipe, [System.IO.Pipes.PipeDirection]::InOut)
        $pipe.Connect(1500)
        $bodyBytes = if ($Body) { [System.Text.Encoding]::UTF8.GetBytes($Body) } else { [byte[]]@() }
        $hdr = "$Method $Path HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`n"
        if ($bodyBytes.Length -gt 0) { $hdr += "Content-Type: application/json`r`nContent-Length: $($bodyBytes.Length)`r`n" }
        $hdr += "`r`n"
        $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($hdr)
        $pipe.Write($hdrBytes, 0, $hdrBytes.Length)
        if ($bodyBytes.Length -gt 0) { $pipe.Write($bodyBytes, 0, $bodyBytes.Length) }
        $pipe.Flush()
        $ms = New-Object System.IO.MemoryStream
        $pipe.CopyTo($ms)
        $pipe.Close()
        $raw = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
        $parts = $raw -split "`r`n`r`n", 2
        $status = ($parts[0] -split "`r`n")[0]
        $payload = if ($parts.Length -gt 1) { $parts[1].Trim() } else { "" }
        if ($parts[0] -match "Transfer-Encoding:\s*chunked") {
            $lines = $payload -split "`r`n"
            $sb = New-Object System.Text.StringBuilder
            for ($i = 1; $i -lt $lines.Length; $i += 2) { [void]$sb.Append($lines[$i]) }
            $payload = $sb.ToString().Trim()
        }
        return [pscustomobject]@{ Ok = ($status -match " 2\d\d "); Status = $status; Body = $payload }
    } catch {
        return [pscustomobject]@{ Ok = $false; Status = "PIPE_ERR"; Body = $_.Exception.Message }
    }
}

$script:SelectorGroups = $null
function Get-AllSelectorGroups {
    if ($null -ne $script:SelectorGroups) { return $script:SelectorGroups }
    $r = Invoke-MihomoPipe "GET" "/proxies"
    $list = @()
    if ($r.Ok -and $r.Body) {
        try {
            $obj = $r.Body | ConvertFrom-Json
            if ($obj -and $obj.proxies) {
                foreach ($p in $obj.proxies.PSObject.Properties) {
                    if ($p.Value.type -eq "Selector") { $list += [string]$p.Name }
                }
            }
        } catch {}
    }
    $script:SelectorGroups = $list
    return $list
}

function Get-SelectorGroupForSlot([int]$SlotHint) {
    if ($SlotHint -le 0) { return $null }
    $selectors = @(Get-AllSelectorGroups)
    if ($selectors.Count -eq 0) { return $null }

    $usable = @($selectors | Where-Object {
        $_ -and $_ -notmatch '(?i)^(GLOBAL|DIRECT|REJECT|PASS|FINAL)$'
    })
    if ($usable.Count -eq 0) { $usable = $selectors }

    $slotPattern = '(?i)(?:^|[^0-9])(?:vm|slot)[-_ ]*' + $SlotHint + '(?:$|[^0-9])'
    $matched = @($usable | Where-Object { $_ -match $slotPattern })
    if ($matched.Count -gt 0) { return [string]$matched[0] }

    $named = @()
    $namedSlots = @{}
    foreach ($name in $usable) {
        if ($name -match '(?i)(?:^|[^0-9])(?:vm|slot)[-_ ]*([0-9]+)(?:$|[^0-9])') {
            $named += [string]$name
            $namedSlots[[int]$Matches[1]] = $true
        }
    }
    $ordered = @($usable | Where-Object { $named -notcontains $_ })
    if ($ordered.Count -eq 0) { $ordered = $usable }

    # Configurations with arbitrary group names are mapped deterministically by
    # selector order after named slot groups have been removed from consideration.
    $ordinal = 0
    for ($slot = 1; $slot -le $SlotHint; $slot++) {
        if (-not $namedSlots.ContainsKey($slot)) { $ordinal++ }
    }
    $index = $ordinal - 1
    if ($index -ge 0 -and $index -lt $ordered.Count) { return [string]$ordered[$index] }
    return [string]$ordered[0]
}

function Get-GroupInfo([string]$GroupName, [int]$SlotHint = 0) {
    $names = [System.Collections.Generic.List[string]]::new()
    if ($SlotHint -gt 0) {
        $autoName = Get-SelectorGroupForSlot $SlotHint
        if ($AutoProxyGroupDiscovery -and $autoName) { [void]$names.Add($autoName) }
    }
    if ($GroupName -and -not $names.Contains($GroupName)) { [void]$names.Add($GroupName) }
    if ($SlotHint -gt 0 -and $autoName -and -not $names.Contains($autoName)) { [void]$names.Add($autoName) }
    foreach ($name in $names) {
        $r = Invoke-MihomoPipe "GET" ("/proxies/" + [System.Uri]::EscapeDataString($name))
        if ($r.Ok -and $r.Body) {
            try {
                $info = $r.Body | ConvertFrom-Json
                if ($SlotHint -gt 0 -and $SlotMeta[$SlotHint] -and $SlotMeta[$SlotHint].Group -ne $name) {
                    $SlotMeta[$SlotHint].Group = $name
                }
                return $info
            } catch {}
        }
    }
    return $null
}

function Get-TunnelProcs([int]$Slot) {
    $meta = $SlotMeta[$Slot]
    return @(Get-CimInstance Win32_Process -Filter "Name = 'ssh.exe'" -ErrorAction SilentlyContinue | Where-Object {
        $_.CommandLine -match [regex]::Escape($meta.Ip) -and $_.CommandLine -match [regex]::Escape("$($meta.Tunnel):127.0.0.1:3773")
    })
}

function Test-VmSshKey([string]$Ip) {
    if (-not (Test-Path $KeyPath)) { return $false }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = "ssh.exe"
        $psi.Arguments = "-i `"$KeyPath`" -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=accept-new ${VmUser}@$Ip `"echo KEY_OK`""
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $pr = [System.Diagnostics.Process]::Start($psi)
        $outTask = $pr.StandardOutput.ReadToEndAsync()
        $null = $pr.StandardError.ReadToEndAsync()
        if (-not $pr.WaitForExit(4500)) {
            try { $pr.Kill() } catch {}
            return $false
        }
        return ($pr.ExitCode -eq 0 -and $outTask.Result -match "KEY_OK")
    } catch { return $false }
}

function Test-TcpPort([string]$Ip, [int]$Port = 22, [int]$TimeoutMs = 1500) {
    $tc = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $tc.BeginConnect($Ip, $Port, $null, $null)
        return ($ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false) -and $tc.Connected)
    } catch { return $false } finally { $tc.Close() }
}

function Save-VmCredDpapi([string]$Plain) {
    try {
        $sec = ConvertTo-SecureString $Plain -AsPlainText -Force
        $enc = ConvertFrom-SecureString $sec
        [System.IO.File]::WriteAllText($CredFile, $enc, (New-Object System.Text.UTF8Encoding($false)))
        icacls $CredFile /inheritance:r /grant "${env:USERNAME}:F" /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" | Out-Null
    } catch {}
}

function Read-VmCredDpapi {
    if (-not (Test-Path $CredFile)) { return $null }
    try {
        $enc = (Get-Content $CredFile -Raw -Encoding UTF8).Trim()
        if (-not $enc) { return $null }
        $sec = ConvertTo-SecureString $enc
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { return [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    } catch { return $null }
}

# ===== WPF XAML 主界面（反重力极光深空风格） =====
[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AgyGuard"
        Width="560" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ResizeMode="CanMinimize" WindowStartupLocation="CenterScreen"
        FontFamily="Microsoft YaHei UI, Segoe UI" UseLayoutRounding="True" SnapsToDevicePixels="True">
    <Window.Resources>
        <!-- 深色圆角下拉框 -->
        <ControlTemplate x:Key="DarkComboToggle" TargetType="ToggleButton">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition />
                    <ColumnDefinition Width="32" />
                </Grid.ColumnDefinitions>
                <Border x:Name="Border" Grid.ColumnSpan="2" CornerRadius="10"
                        Background="#0F131C" BorderBrush="#262E40" BorderThickness="1" />
                <Path Grid.Column="1" HorizontalAlignment="Center" VerticalAlignment="Center"
                      Data="M 0 0 L 4.5 4.5 L 9 0" Stroke="#8E96A8" StrokeThickness="1.6"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round" />
            </Grid>
            <ControlTemplate.Triggers>
                <Trigger Property="IsMouseOver" Value="True">
                    <Setter TargetName="Border" Property="BorderBrush" Value="#4F7DF3" />
                    <Setter TargetName="Border" Property="Background" Value="#141A26" />
                </Trigger>
                <Trigger Property="IsChecked" Value="True">
                    <Setter TargetName="Border" Property="BorderBrush" Value="#6366F1" />
                </Trigger>
                <Trigger Property="IsEnabled" Value="False">
                    <Setter TargetName="Border" Property="Opacity" Value="0.5" />
                </Trigger>
            </ControlTemplate.Triggers>
        </ControlTemplate>

        <Style x:Key="DarkCombo" TargetType="ComboBox">
            <Setter Property="Foreground" Value="#ECEFF6" />
            <Setter Property="FontSize" Value="12.5" />
            <Setter Property="Height" Value="38" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton Template="{StaticResource DarkComboToggle}"
                                          Focusable="False" ClickMode="Press"
                                          IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}" />
                            <ContentPresenter IsHitTestVisible="False"
                                              Content="{TemplateBinding SelectionBoxItem}"
                                              ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                              Margin="13,0,34,0" VerticalAlignment="Center" HorizontalAlignment="Left" />
                            <Popup Name="Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}"
                                   AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                                <Border Margin="0,6,0,8" CornerRadius="10"
                                        Background="#121621" BorderBrush="#2C3549" BorderThickness="1"
                                        MinWidth="{TemplateBinding ActualWidth}" MaxHeight="260">
                                    <Border.Effect>
                                        <DropShadowEffect BlurRadius="18" ShadowDepth="6" Opacity="0.55" Color="#000000" />
                                    </Border.Effect>
                                    <ScrollViewer Margin="4" SnapsToDevicePixels="True" VerticalScrollBarVisibility="Auto">
                                        <StackPanel IsItemsHost="True" KeyboardNavigation.DirectionalNavigation="Contained" />
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Setter Property="ItemContainerStyle">
                <Setter.Value>
                    <Style TargetType="ComboBoxItem">
                        <Setter Property="Foreground" Value="#DDE3EE" />
                        <Setter Property="Padding" Value="10,8" />
                        <Setter Property="Cursor" Value="Hand" />
                        <Setter Property="Template">
                            <Setter.Value>
                                <ControlTemplate TargetType="ComboBoxItem">
                                    <Border x:Name="ItemBd" CornerRadius="7" Background="Transparent" Padding="{TemplateBinding Padding}">
                                        <ContentPresenter />
                                    </Border>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsHighlighted" Value="True">
                                            <Setter TargetName="ItemBd" Property="Background" Value="#21293C" />
                                            <Setter Property="Foreground" Value="#FFFFFF" />
                                        </Trigger>
                                        <Trigger Property="IsSelected" Value="True">
                                            <Setter TargetName="ItemBd" Property="Background" Value="#1E3156" />
                                            <Setter Property="Foreground" Value="#93C5FD" />
                                        </Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Setter.Value>
                        </Setter>
                    </Style>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- 极光主按钮 -->
        <Style x:Key="AuroraBtn" TargetType="Button">
            <Setter Property="Foreground" Value="#FFFFFF" />
            <Setter Property="FontSize" Value="13.5" />
            <Setter Property="FontWeight" Value="SemiBold" />
            <Setter Property="Height" Value="46" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" CornerRadius="12" BorderThickness="1" BorderBrush="#40FFFFFF">
                            <Border.Background>
                                <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                                    <GradientStop Color="#3B82F6" Offset="0" />
                                    <GradientStop Color="#6366F1" Offset="0.55" />
                                    <GradientStop Color="#8B5CF6" Offset="1" />
                                </LinearGradientBrush>
                            </Border.Background>
                            <Border.Effect>
                                <DropShadowEffect BlurRadius="16" ShadowDepth="0" Opacity="0.35" Color="#6366F1" />
                            </Border.Effect>
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#80FFFFFF" />
                                <Setter TargetName="Bd" Property="Opacity" Value="0.93" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.88" />
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.42" />
                                
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- 深色玻璃次级按钮 -->
        <Style x:Key="GlassBtn" TargetType="Button">
            <Setter Property="Foreground" Value="#DCE2EE" />
            <Setter Property="FontSize" Value="12" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" CornerRadius="10" Background="#191E2A" BorderBrush="#283043" BorderThickness="1">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#232A3B" />
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#3E4C6A" />
                                <Setter Property="Foreground" Value="#FFFFFF" />
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#141822" />
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.38" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- 关机玫瑰微光按钮 -->
        <Style x:Key="DangerGlassBtn" TargetType="Button" BasedOn="{StaticResource GlassBtn}">
            <Setter Property="FontSize" Value="13.5" />
            <Setter Property="FontWeight" Value="SemiBold" />
            <Setter Property="Height" Value="46" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" CornerRadius="12" Background="#191E2A" BorderBrush="#2D3548" BorderThickness="1">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#2C1C24" />
                                <Setter TargetName="Bd" Property="BorderBrush" Value="#66F87171" />
                                <Setter Property="Foreground" Value="#FCA5A5" />
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="Bd" Property="Opacity" Value="0.38" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- 现代拨动开关 -->
        <Style x:Key="TogglePill" TargetType="CheckBox">
            <Setter Property="Foreground" Value="#9CA4B5" />
            <Setter Property="FontSize" Value="11.5" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="CheckBox">
                        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <Border x:Name="Track" Width="34" Height="19" CornerRadius="9.5"
                                    Background="#1F2533" BorderBrush="#31394D" BorderThickness="1" Margin="0,0,7,0">
                                <Ellipse x:Name="Knob" Width="13" Height="13" Fill="#8E96A8"
                                         HorizontalAlignment="Left" Margin="2,0,0,0" />
                            </Border>
                            <ContentPresenter VerticalAlignment="Center" />
                        </StackPanel>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Track" Property="Background" Value="#4F6FF3" />
                                <Setter TargetName="Track" Property="BorderBrush" Value="#6366F1" />
                                <Setter TargetName="Knob" Property="Fill" Value="#FFFFFF" />
                                <Setter TargetName="Knob" Property="HorizontalAlignment" Value="Right" />
                                <Setter TargetName="Knob" Property="Margin" Value="0,0,2,0" />
                                <Setter Property="Foreground" Value="#DCE2EE" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- 标题栏圆角图标按钮 -->
        <Style x:Key="WinCtrlBtn" TargetType="Button">
            <Setter Property="Width" Value="28" />
            <Setter Property="Height" Value="28" />
            <Setter Property="Foreground" Value="#8E96A8" />
            <Setter Property="FontSize" Value="12" />
            <Setter Property="Cursor" Value="Hand" />
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" CornerRadius="8" Background="Transparent">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#1EFFFFFF" />
                                <Setter Property="Foreground" Value="#FFFFFF" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
        <Style x:Key="WinCloseBtn" TargetType="Button" BasedOn="{StaticResource WinCtrlBtn}">
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Bd" CornerRadius="8" Background="Transparent">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Bd" Property="Background" Value="#CCEF4444" />
                                <Setter Property="Foreground" Value="#FFFFFF" />
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>
    </Window.Resources>

    <!-- 外层阴影容器 -->
    <Border x:Name="RootBorder" Margin="18" CornerRadius="20" BorderThickness="1">
        <Border.BorderBrush>
            <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
                <GradientStop Color="#36FFFFFF" Offset="0" />
                <GradientStop Color="#14FFFFFF" Offset="0.5" />
                <GradientStop Color="#1EFFFFFF" Offset="1" />
            </LinearGradientBrush>
        </Border.BorderBrush>
        <Border.Background>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                <GradientStop Color="#0E1119" Offset="0" />
                <GradientStop Color="#0A0C12" Offset="1" />
            </LinearGradientBrush>
        </Border.Background>
        <Border.Effect>
            <DropShadowEffect BlurRadius="26" ShadowDepth="8" Opacity="0.65" Color="#000000" />
        </Border.Effect>

        <Grid>
            <!-- 顶部 Antigravity 极光氛围晕 -->
            <Border VerticalAlignment="Top" Height="130" CornerRadius="19,19,0,0" IsHitTestVisible="False">
                <Border.Background>
                    <RadialGradientBrush Center="0.22,0" GradientOrigin="0.22,0" RadiusX="0.65" RadiusY="1.05">
                        <GradientStop Color="#2B4F8EF7" Offset="0" />
                        <GradientStop Color="#148B5CF6" Offset="0.45" />
                        <GradientStop Color="#00000000" Offset="1" />
                    </RadialGradientBrush>
                </Border.Background>
            </Border>
            <Border VerticalAlignment="Top" Height="110" CornerRadius="19,19,0,0" IsHitTestVisible="False">
                <Border.Background>
                    <RadialGradientBrush Center="0.82,0" GradientOrigin="0.82,0" RadiusX="0.48" RadiusY="0.95">
                        <GradientStop Color="#1F22D3EE" Offset="0" />
                        <GradientStop Color="#0AEC4899" Offset="0.5" />
                        <GradientStop Color="#00000000" Offset="1" />
                    </RadialGradientBrush>
                </Border.Background>
            </Border>
            <!-- 极光细顶条 -->
            <Border VerticalAlignment="Top" Height="3" Margin="20,0,20,0" CornerRadius="0,0,2,2" IsHitTestVisible="False">
                <Border.Background>
                    <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
                        <GradientStop Color="#3B82F6" Offset="0" />
                        <GradientStop Color="#8B5CF6" Offset="0.35" />
                        <GradientStop Color="#EC4899" Offset="0.65" />
                        <GradientStop Color="#22D3EE" Offset="1" />
                    </LinearGradientBrush>
                </Border.Background>
            </Border>

            <StackPanel Margin="22,16,22,16">
                <!-- 可拖动标题栏 -->
                <Grid x:Name="DragBar" Background="Transparent" Margin="0,2,0,16">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto" />
                        <ColumnDefinition />
                        <ColumnDefinition Width="Auto" />
                        <ColumnDefinition Width="Auto" />
                    </Grid.ColumnDefinitions>

                    <!-- 反重力棱镜徽章 + 标题 -->
                    <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                        <Border Width="36" Height="36" CornerRadius="11" Margin="0,0,11,0"
                                BorderThickness="1" BorderBrush="#28FFFFFF">
                            <Border.Background>
                                <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                                    <GradientStop Color="#1A2236" Offset="0" />
                                    <GradientStop Color="#111520" Offset="1" />
                                </LinearGradientBrush>
                            </Border.Background>
                            <Canvas Width="20" Height="20">
                                <!-- Antigravity 风格彩虹棱镜 A 形轮廓 -->
                                <Path Data="M 10 2.2 L 17.6 17.4 L 14.3 17.4 L 12.2 13 L 7.8 13 L 5.7 17.4 L 2.4 17.4 Z M 10 7.6 L 8.5 10.9 L 11.5 10.9 Z">
                                    <Path.Fill>
                                        <LinearGradientBrush StartPoint="0,1" EndPoint="1,0">
                                            <GradientStop Color="#3B82F6" Offset="0" />
                                            <GradientStop Color="#8B5CF6" Offset="0.38" />
                                            <GradientStop Color="#F43F5E" Offset="0.72" />
                                            <GradientStop Color="#F59E0B" Offset="1" />
                                        </LinearGradientBrush>
                                    </Path.Fill>
                                </Path>
                            </Canvas>
                        </Border>
                        <StackPanel VerticalAlignment="Center">
                            <TextBlock Text="AgyGuard" FontSize="17" FontWeight="Bold" Foreground="#F1F5F9" />
                            <TextBlock Text="MULTI-AGENT ISOLATED WORKSPACE" FontSize="8.6" Foreground="#6C7589" Margin="0,-1,0,0" />
                        </StackPanel>
                    </StackPanel>

                    <!-- 状态胶囊 -->
                    <Border x:Name="BdStatusPill" Grid.Column="2" CornerRadius="12" Padding="10,4"
                            Margin="0,0,10,0" VerticalAlignment="Center"
                            Background="#181C26" BorderBrush="#262C3A" BorderThickness="1">
                        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                            <Ellipse x:Name="DotStatus" Width="7" Height="7" Fill="#8E96A8" Margin="0,0,6,0" />
                            <TextBlock x:Name="TxtStatus" Text="检测中" FontSize="11" FontWeight="SemiBold" Foreground="#9CA4B5" />
                        </StackPanel>
                    </Border>

                    <!-- 最小化 / 关闭 -->
                    <StackPanel Grid.Column="3" Orientation="Horizontal" VerticalAlignment="Center">
                        <Button x:Name="BtnMin" Content="—" Style="{StaticResource WinCtrlBtn}" Margin="0,0,2,0" />
                        <Button x:Name="BtnClose" Content="✕" Style="{StaticResource WinCloseBtn}" />
                    </StackPanel>
                </Grid>

                <!-- 卡片 1：工作槽位与出口节点 -->
                <Border CornerRadius="14" Background="#141822" BorderBrush="#1E2433" BorderThickness="1" Padding="14" Margin="0,0,0,12">
                    <StackPanel>
                        <Grid Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition />
                                <ColumnDefinition Width="Auto" />
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="工作槽位" FontSize="11" FontWeight="SemiBold" Foreground="#7A8396" VerticalAlignment="Center" />
                            <Border x:Name="BdCooldown" Grid.Column="1" CornerRadius="8" Padding="8,2.5"
                                    Background="#181C26" BorderBrush="#262C3A" BorderThickness="1">
                                <TextBlock x:Name="TxtCooldown" Text="未建记录" FontSize="10.5" Foreground="#8E96A8" />
                            </Border>
                        </Grid>

                        <!-- 5 槽位实时状态指示灯（可点击直接切换槽位） -->
                        <UniformGrid Columns="5" Margin="0,0,0,10">
                            <Button x:Name="BtnSlotPill1" Style="{StaticResource GlassBtn}" Height="26" Margin="0,0,4,0" FontSize="10.5" Content="1 · 关机" />
                            <Button x:Name="BtnSlotPill2" Style="{StaticResource GlassBtn}" Height="26" Margin="2,0,2,0" FontSize="10.5" Content="2 · 关机" />
                            <Button x:Name="BtnSlotPill3" Style="{StaticResource GlassBtn}" Height="26" Margin="2,0,2,0" FontSize="10.5" Content="3 · 未建" />
                            <Button x:Name="BtnSlotPill4" Style="{StaticResource GlassBtn}" Height="26" Margin="2,0,2,0" FontSize="10.5" Content="4 · 未建" />
                            <Button x:Name="BtnSlotPill5" Style="{StaticResource GlassBtn}" Height="26" Margin="4,0,0,0" FontSize="10.5" Content="5 · 未建" />
                        </UniformGrid>

                        <ComboBox x:Name="CmbSlot" Style="{StaticResource DarkCombo}" Margin="0,0,0,10" />

                        <Grid x:Name="PnlNodeRow">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition />
                                <ColumnDefinition Width="8" />
                                <ColumnDefinition Width="72" />
                                <ColumnDefinition Width="6" />
                                <ColumnDefinition Width="64" />
                            </Grid.ColumnDefinitions>
                            <ComboBox x:Name="CmbNode" Style="{StaticResource DarkCombo}" Height="36" FontSize="12" />
                            <Button x:Name="BtnSwitchNode" Grid.Column="2" Content="切节点" Style="{StaticResource GlassBtn}" Height="36" />
                            <Button x:Name="BtnPingNode" Grid.Column="4" Content="测速" Style="{StaticResource GlassBtn}" Height="36" Foreground="#9CA4B5" />
                        </Grid>
                    </StackPanel>
                </Border>

                <!-- 卡片 2：双模型池额度可视化 -->
                <Border x:Name="BdQuotaCard" CornerRadius="14" Background="#141822" BorderBrush="#1E2433" BorderThickness="1" Padding="14" Margin="0,0,0,14">
                    <StackPanel>
                        <Grid Margin="0,0,0,10">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto" />
                                <ColumnDefinition Width="Auto" />
                                <ColumnDefinition />
                                <ColumnDefinition Width="Auto" />
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="模型额度" FontSize="11" FontWeight="SemiBold" Foreground="#7A8396" VerticalAlignment="Center" />
                            <Border x:Name="BdQuotaSrc" Grid.Column="1" CornerRadius="7" Padding="8,1.5" Margin="8,0,0,0" VerticalAlignment="Center"
                                    Background="#1C2230" BorderBrush="#283146" BorderThickness="1" Visibility="Collapsed">
                                <TextBlock x:Name="TxtQuotaSrc" Text="" FontSize="9.8" Foreground="#93C5FD" />
                            </Border>
                            <TextBlock x:Name="TxtQuotaTime" Grid.Column="2" Text="" FontSize="10" Foreground="#5C6476"
                                       VerticalAlignment="Center" HorizontalAlignment="Right" Margin="0,0,10,0" />
                            <Button x:Name="BtnQuotaRefresh" Grid.Column="3" Content="↻ 读取" Style="{StaticResource GlassBtn}"
                                    Width="68" Height="26" FontSize="10.8" Foreground="#93C5FD" />
                        </Grid>

                        <!-- Gemini 组 -->
                        <Border CornerRadius="10" Background="#0F131C" BorderBrush="#1C2230" BorderThickness="1" Padding="11,9" Margin="0,0,0,8">
                            <StackPanel>
                                <Grid Margin="0,0,0,7">
                                    <TextBlock Text="Gemini" FontSize="12" FontWeight="SemiBold" Foreground="#E2E8F0" />
                                    <TextBlock Text="Neon · Carbon · Helium · Hydrogen" FontSize="9.8" Foreground="#5C6476"
                                               HorizontalAlignment="Right" VerticalAlignment="Center" />
                                </Grid>
                                <!-- 5h -->
                                <Grid Margin="0,0,0,6">
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="28" />
                                        <ColumnDefinition />
                                        <ColumnDefinition Width="42" />
                                        <ColumnDefinition Width="86" />
                                    </Grid.ColumnDefinitions>
                                    <TextBlock Text="5h" FontSize="10.5" Foreground="#7A8396" VerticalAlignment="Center" />
                                    <Grid Grid.Column="1" Height="7" VerticalAlignment="Center">
                                        <Border CornerRadius="3.5" Background="#1D2433" />
                                        <Border x:Name="BarGem5h" CornerRadius="3.5" HorizontalAlignment="Left" Width="0" />
                                    </Grid>
                                    <TextBlock x:Name="TxtGem5hPct" Grid.Column="2" Text="—" FontSize="11" FontWeight="Bold"
                                               Foreground="#ECEFF6" HorizontalAlignment="Right" VerticalAlignment="Center" />
                                    <TextBlock x:Name="TxtGem5hRst" Grid.Column="3" Text="" FontSize="10" Foreground="#6C7589"
                                               HorizontalAlignment="Right" VerticalAlignment="Center" />
                                </Grid>
                                <!-- Weekly -->
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="28" />
                                        <ColumnDefinition />
                                        <ColumnDefinition Width="42" />
                                        <ColumnDefinition Width="86" />
                                    </Grid.ColumnDefinitions>
                                    <TextBlock Text="周" FontSize="10.5" Foreground="#7A8396" VerticalAlignment="Center" />
                                    <Grid Grid.Column="1" Height="7" VerticalAlignment="Center">
                                        <Border CornerRadius="3.5" Background="#1D2433" />
                                        <Border x:Name="BarGemWk" CornerRadius="3.5" HorizontalAlignment="Left" Width="0" />
                                    </Grid>
                                    <TextBlock x:Name="TxtGemWkPct" Grid.Column="2" Text="—" FontSize="11" FontWeight="Bold"
                                               Foreground="#ECEFF6" HorizontalAlignment="Right" VerticalAlignment="Center" />
                                    <TextBlock x:Name="TxtGemWkRst" Grid.Column="3" Text="" FontSize="10" Foreground="#6C7589"
                                               HorizontalAlignment="Right" VerticalAlignment="Center" />
                                </Grid>
                            </StackPanel>
                        </Border>

                        <!-- Claude & GPT 组 -->
                        <Border CornerRadius="10" Background="#0F131C" BorderBrush="#1C2230" BorderThickness="1" Padding="11,9">
                            <StackPanel>
                                <Grid Margin="0,0,0,7">
                                    <TextBlock Text="Claude &amp; GPT" FontSize="12" FontWeight="SemiBold" Foreground="#E2E8F0" />
                                    <TextBlock Text="Opus · Sonnet" FontSize="9.8" Foreground="#5C6476"
                                               HorizontalAlignment="Right" VerticalAlignment="Center" />
                                </Grid>
                                <!-- 5h -->
                                <Grid Margin="0,0,0,6">
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="28" />
                                        <ColumnDefinition />
                                        <ColumnDefinition Width="42" />
                                        <ColumnDefinition Width="86" />
                                    </Grid.ColumnDefinitions>
                                    <TextBlock Text="5h" FontSize="10.5" Foreground="#7A8396" VerticalAlignment="Center" />
                                    <Grid Grid.Column="1" Height="7" VerticalAlignment="Center">
                                        <Border CornerRadius="3.5" Background="#1D2433" />
                                        <Border x:Name="Bar3p5h" CornerRadius="3.5" HorizontalAlignment="Left" Width="0" />
                                    </Grid>
                                    <TextBlock x:Name="Txt3p5hPct" Grid.Column="2" Text="—" FontSize="11" FontWeight="Bold"
                                               Foreground="#ECEFF6" HorizontalAlignment="Right" VerticalAlignment="Center" />
                                    <TextBlock x:Name="Txt3p5hRst" Grid.Column="3" Text="" FontSize="10" Foreground="#6C7589"
                                               HorizontalAlignment="Right" VerticalAlignment="Center" />
                                </Grid>
                                <!-- Weekly -->
                                <Grid>
                                    <Grid.ColumnDefinitions>
                                        <ColumnDefinition Width="28" />
                                        <ColumnDefinition />
                                        <ColumnDefinition Width="42" />
                                        <ColumnDefinition Width="86" />
                                    </Grid.ColumnDefinitions>
                                    <TextBlock Text="周" FontSize="10.5" Foreground="#7A8396" VerticalAlignment="Center" />
                                    <Grid Grid.Column="1" Height="7" VerticalAlignment="Center">
                                        <Border CornerRadius="3.5" Background="#1D2433" />
                                        <Border x:Name="Bar3pWk" CornerRadius="3.5" HorizontalAlignment="Left" Width="0" />
                                    </Grid>
                                    <TextBlock x:Name="Txt3pWkPct" Grid.Column="2" Text="—" FontSize="11" FontWeight="Bold"
                                               Foreground="#ECEFF6" HorizontalAlignment="Right" VerticalAlignment="Center" />
                                    <TextBlock x:Name="Txt3pWkRst" Grid.Column="3" Text="" FontSize="10" Foreground="#6C7589"
                                               HorizontalAlignment="Right" VerticalAlignment="Center" />
                                </Grid>
                            </StackPanel>
                        </Border>
                    </StackPanel>
                </Border>

                <!-- 主操作按钮 -->
                <Grid Margin="0,0,0,12">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition />
                        <ColumnDefinition Width="12" />
                        <ColumnDefinition />
                    </Grid.ColumnDefinitions>
                    <Button x:Name="BtnStart" Content="启动" Style="{StaticResource AuroraBtn}" />
                    <Button x:Name="BtnStop" Grid.Column="2" Content="关机" Style="{StaticResource DangerGlassBtn}" />
                </Grid>

                <!-- 拨动开关 + 辅助按钮 -->
                <Grid Margin="2,0,0,12">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto" />
                        <ColumnDefinition Width="12" />
                        <ColumnDefinition Width="Auto" />
                        <ColumnDefinition />
                        <ColumnDefinition Width="52" />
                        <ColumnDefinition Width="6" />
                        <ColumnDefinition Width="52" />
                        <ColumnDefinition Width="6" />
                        <ColumnDefinition Width="56" />
                        <ColumnDefinition Width="6" />
                        <ColumnDefinition Width="66" />
                    </Grid.ColumnDefinitions>
                    <CheckBox x:Name="ChkNoGui" Content="无头启动" IsChecked="True" Style="{StaticResource TogglePill}" />
                    <CheckBox x:Name="ChkForce" Grid.Column="2" Content="跳过冷却" IsChecked="False" Style="{StaticResource TogglePill}" />
                    <Button x:Name="BtnMetrics" Grid.Column="4" Content="账本" Style="{StaticResource GlassBtn}" Height="29" FontSize="11" Foreground="#93C5FD" />
                    <Button x:Name="BtnDoctor" Grid.Column="6" Content="体检" Style="{StaticResource GlassBtn}" Height="29" FontSize="11" Foreground="#34D399" />
                    <Button x:Name="BtnTerminal" Grid.Column="8" Content="终端" Style="{StaticResource GlassBtn}" Height="29" FontSize="11" Foreground="#9CA4B5" />
                    <Button x:Name="BtnSetupKey" Grid.Column="10" Content="配免密" Style="{StaticResource GlassBtn}" Height="29" FontSize="11" />
                </Grid>

                <!-- 通用 Agent 通道与一键接力打通 -->
                <Grid Margin="0,0,0,10">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition />
                        <ColumnDefinition Width="8" />
                        <ColumnDefinition Width="86" />
                        <ColumnDefinition Width="8" />
                        <ColumnDefinition Width="86" />
                    </Grid.ColumnDefinitions>
                    <ComboBox x:Name="CmbAgent" Style="{StaticResource DarkCombo}" Height="34" FontSize="12" SelectedIndex="0">
                        <ComboBoxItem Content="Codex / GPT" Tag="openai-codex" />
                        <ComboBoxItem Content="Claude Code" Tag="claude-code" />
                        <ComboBoxItem Content="Gemini / AGY" Tag="gemini-agy" />
                        <ComboBoxItem Content="自定义网关 / CLI (Magpie 等)" Tag="custom-cli" />
                    </ComboBox>
                    <Button x:Name="BtnConnectAgent" Grid.Column="2" Content="接入 Agent" Style="{StaticResource GlassBtn}" Height="34" FontSize="11.2" Foreground="#93C5FD" />
                    <Button x:Name="BtnRelaySetup" Grid.Column="4" Content="一键打通" Style="{StaticResource GlassBtn}" Height="34" FontSize="11.2" Foreground="#34D399" />
                </Grid>

                <!-- 底部快捷栏 -->
                <Grid Margin="0,0,0,12">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition />
                        <ColumnDefinition Width="10" />
                        <ColumnDefinition />
                        <ColumnDefinition Width="10" />
                        <ColumnDefinition />
                    </Grid.ColumnDefinitions>
                    <Button x:Name="BtnT3" Content="打开 T3 Code" Style="{StaticResource GlassBtn}" Height="36" />
                    <Button x:Name="BtnTunnel" Grid.Column="2" Content="SSH 隧道" Style="{StaticResource GlassBtn}" Height="36" />
                    <Button x:Name="BtnRefresh" Grid.Column="4" Content="刷新状态" Style="{StaticResource GlassBtn}" Height="36" Foreground="#9CA4B5" />
                </Grid>

                <!-- 状态底条（点击看详情） -->
                <Border x:Name="BdToast" CornerRadius="9" Background="#10141E" BorderBrush="#1C2230" BorderThickness="1"
                        Padding="11,7" Cursor="Hand">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto" />
                            <ColumnDefinition />
                            <ColumnDefinition Width="Auto" />
                        </Grid.ColumnDefinitions>
                        <Ellipse x:Name="DotToast" Width="6" Height="6" Fill="#5C6476" Margin="0,0,8,0" VerticalAlignment="Center" />
                        <TextBlock x:Name="TxtToast" Grid.Column="1" Text="就绪" FontSize="11" Foreground="#8E96A8"
                                   TextTrimming="CharacterEllipsis" VerticalAlignment="Center" />
                        <TextBlock Grid.Column="2" Text="详情" FontSize="10" Foreground="#4A5266" Margin="10,0,0,0" VerticalAlignment="Center" />
                    </Grid>
                </Border>
            </StackPanel>
        </Grid>
    </Border>
</Window>
'@

# Fix tiny typo in color "#0AEC4899" -> "#0AEC4899"
$xamlStr = $xaml.OuterXml.Replace("#0AEC4899", "#0AEC4899")
[xml]$xamlClean = $xamlStr
$reader = New-Object System.Xml.XmlNodeReader $xamlClean
$window = [Windows.Markup.XamlReader]::Load($reader)

$BuildIconScript = Join-Path $PSScriptRoot "build-icon.ps1"
if (-not (Test-Path $IconPath) -and (Test-Path $BuildIconScript)) {
    try { & $BuildIconScript -OutputPath $IconPath | Out-Null } catch {}
}
if (Test-Path $IconPath) {
    try { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($IconPath)) } catch {}
}

# 绑定控件
$names = @(
    "DragBar","BtnMin","BtnClose","BdStatusPill","DotStatus","TxtStatus",
    "BdCooldown","TxtCooldown","BtnSlotPill1","BtnSlotPill2","BtnSlotPill3","BtnSlotPill4","BtnSlotPill5","CmbSlot","PnlNodeRow","CmbNode","BtnSwitchNode","BtnPingNode",
    "BdQuotaCard",
    "BdQuotaSrc","TxtQuotaSrc","TxtQuotaTime","BtnQuotaRefresh",
    "BarGem5h","TxtGem5hPct","TxtGem5hRst","BarGemWk","TxtGemWkPct","TxtGemWkRst",
    "Bar3p5h","Txt3p5hPct","Txt3p5hRst","Bar3pWk","Txt3pWkPct","Txt3pWkRst",
    "BtnStart","BtnStop","ChkNoGui","ChkForce","BtnMetrics","BtnDoctor","BtnTerminal","BtnSetupKey",
    "CmbAgent","BtnConnectAgent","BtnRelaySetup",
    "BtnT3","BtnTunnel","BtnRefresh","BdToast","DotToast","TxtToast"
)
foreach ($n in $names) {
    Set-Variable -Name "ui$n" -Value ($window.FindName($n)) -Scope Script
}
$uiPnlNodeRow.Visibility = if ($ProxyMode -in @("socks5", "none")) { "Collapsed" } else { "Visible" }
$uiBdQuotaCard.Visibility = if ($QuotaProvider -eq "none") { "Collapsed" } else { "Visible" }
if ($script:FrontendAdapterId -eq "t3code") { $uiBtnT3.Content = "打开 T3 Code" } else { $uiBtnT3.Content = "打开 $($script:FrontendLabel)" }

function Set-Toast([string]$Msg, $Color = $bMuted) {
    $oneLine = ($Msg -replace "[\r\n]+", " ").Trim()
    $uiTxtToast.Text = $oneLine
    $uiTxtToast.Foreground = $Color
    $uiDotToast.Fill = $Color
}

function Show-DarkDialog([string]$Title, [string]$Body, [bool]$Confirm = $false) {
    if ($script:HeadlessTest) {
        [void]$script:HeadlessDialogs.Add([string]$Title)
        return $true
    }
    [xml]$dx = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="400" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        WindowStartupLocation="CenterOwner" FontFamily="Microsoft YaHei UI, Segoe UI">
    <Border Margin="14" CornerRadius="16" Background="#0F131C" BorderBrush="#2C3549" BorderThickness="1" Padding="20">
        <Border.Effect>
            <DropShadowEffect BlurRadius="22" ShadowDepth="6" Opacity="0.65" Color="#000000" />
        </Border.Effect>
        <StackPanel>
            <TextBlock x:Name="DlgTitle" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,10" />
            <TextBlock x:Name="DlgBody" FontSize="11.8" Foreground="#B4BCCB" TextWrapping="Wrap" Margin="0,0,0,18" LineHeight="19" />
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="DlgCancel" Content="取消" Width="76" Height="32" Margin="0,0,8,0"
                        Foreground="#9CA4B5" Background="#191E2A" BorderBrush="#2A3245" Cursor="Hand" />
                <Button x:Name="DlgOk" Content="确定" Width="88" Height="32" FontWeight="SemiBold"
                        Foreground="#FFFFFF" Background="#4F6FF3" BorderBrush="#6366F1" Cursor="Hand" />
            </StackPanel>
        </StackPanel>
    </Border>
</Window>
'@
    $d = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $dx))
    $d.Owner = $window
    $d.FindName("DlgTitle").Text = $Title
    $d.FindName("DlgBody").Text = $Body
    $bCancel = $d.FindName("DlgCancel")
    $bOk = $d.FindName("DlgOk")
    if (-not $Confirm) { $bCancel.Visibility = "Collapsed" }
    $script:dlgResult = $false
    $bOk.Add_Click({ $script:dlgResult = $true; $d.Close() })
    $bCancel.Add_Click({ $script:dlgResult = $false; $d.Close() })
    [void]$d.ShowDialog()
    return $script:dlgResult
}

function Show-VmPasswordDialog([int]$Slot, [string]$Ip) {
    [xml]$px = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="392" SizeToContent="Height"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        WindowStartupLocation="CenterOwner" FontFamily="Microsoft YaHei UI, Segoe UI">
    <Border Margin="14" CornerRadius="16" Background="#0F131C" BorderBrush="#2C3549" BorderThickness="1" Padding="20">
        <Border.Effect>
            <DropShadowEffect BlurRadius="22" ShadowDepth="6" Opacity="0.65" Color="#000000" />
        </Border.Effect>
        <StackPanel>
            <TextBlock x:Name="PwTitle" FontSize="14.5" FontWeight="SemiBold" Foreground="#F1F5F9" Margin="0,0,0,6" />
            <TextBlock x:Name="PwDesc" FontSize="11.2" Foreground="#8E96A8" TextWrapping="Wrap" Margin="0,0,0,12" />
            <Border CornerRadius="9" Background="#0A0D14" BorderBrush="#2C3549" BorderThickness="1" Padding="10,6" Margin="0,0,0,10">
                <PasswordBox x:Name="PwBox" FontSize="13" Background="Transparent" Foreground="#FFFFFF"
                             BorderThickness="0" CaretBrush="#6366F1" />
            </Border>
            <CheckBox x:Name="ChkSaveCred" Content="本机加密记住（Windows DPAPI，不进 Git）" IsChecked="True" FontSize="10.8" Foreground="#8E96A8" Margin="2,0,0,14" Cursor="Hand" />
            <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
                <Button x:Name="PwCancel" Content="取消" Width="76" Height="32" Margin="0,0,8,0"
                        Foreground="#9CA4B5" Background="#191E2A" BorderBrush="#2A3245" Cursor="Hand" />
                <Button x:Name="PwOk" Content="确定配对" Width="92" Height="32" FontWeight="SemiBold"
                        Foreground="#FFFFFF" Background="#4F6FF3" BorderBrush="#6366F1" Cursor="Hand" IsDefault="True" />
            </StackPanel>
        </StackPanel>
    </Border>
</Window>
'@
    $d = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $px))
    $d.Owner = $window
    $d.FindName("PwTitle").Text = "配免密 · Slot $Slot"
    $d.FindName("PwDesc").Text = "输入 $Ip 的 $VmUser 密码（仅内存传给本次 SSH 写入公钥，不保存密码）"
    $pb = $d.FindName("PwBox")
    $script:pwVal = $null
    $chkSave = $d.FindName("ChkSaveCred")
    $d.FindName("PwOk").Add_Click({
        if ($pb.Password.Length -gt 0) {
            $script:pwVal = $pb.Password
            if ($chkSave.IsChecked) { Save-VmCredDpapi $pb.Password }
        }
        $d.Close()
    })
    $d.FindName("PwCancel").Add_Click({ $script:pwVal = $null; $d.Close() })
    $d.Add_Loaded({ [void]$pb.Focus() })
    [void]$d.ShowDialog()
    $pb.Password = ""
    return $script:pwVal
}

function Do-UiFlush {
    $frame = New-Object System.Windows.Threading.DispatcherFrame
    [System.Windows.Threading.Dispatcher]::CurrentDispatcher.BeginInvoke(
        [System.Windows.Threading.DispatcherPriority]::Background,
        [Action]{ $frame.Continue = $false }
    ) | Out-Null
    [System.Windows.Threading.Dispatcher]::PushFrame($frame)
}

function Install-VmSshKey([int]$Slot) {
    $meta = $SlotMeta[$Slot]
    if (-not (Test-Path $KeyPath) -or -not (Test-Path $PubKeyPath) -or -not (Test-Path $AskPassExe)) {
        Set-Toast "缺少免密组件文件" $bRed
        $script:LastDetail = "请检查 $KeyPath / $PubKeyPath / $AskPassExe"
        return $false
    }
    Set-Toast "正在检测 Slot $Slot 免密状态…" $bAmber
    Do-UiFlush
    if (Test-VmSshKey $meta.Ip) {
        Set-Toast "Slot $Slot 免密已就绪" $bGreen
        return $true
    }
    $pw = Read-VmCredDpapi
    $fromDpapi = ($null -ne $pw)
    if (-not $fromDpapi) { $pw = Show-VmPasswordDialog $Slot $meta.Ip }
    if ($null -eq $pw) {
        Set-Toast "已取消配免密" $bMuted
        return $false
    }
    Set-Toast "正在写入免密公钥…" $bAmber
    Do-UiFlush
    $pub = (Get-Content $PubKeyPath -Raw -Encoding UTF8).Trim()
    $bash = "set -e`nmkdir -p `"`$HOME/.ssh`" && chmod 700 `"`$HOME/.ssh`"`nPUB='$pub'`ngrep -qxF `"`$PUB`" `"`$HOME/.ssh/authorized_keys`" 2>/dev/null || printf '%s\n' `"`$PUB`" >> `"`$HOME/.ssh/authorized_keys`"`nchmod 600 `"`$HOME/.ssh/authorized_keys`"`necho KEY_INSTALLED"
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($bash))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "ssh.exe"
    $psi.Arguments = "-T -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive -o NumberOfPasswordPrompts=1 -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new ${VmUser}@$($meta.Ip) `"echo $b64 | base64 -d | bash`""
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables["AGY_TMP_PW"] = $pw
    $psi.EnvironmentVariables["SSH_ASKPASS"] = $AskPassExe
    $psi.EnvironmentVariables["SSH_ASKPASS_REQUIRE"] = "force"
    $psi.EnvironmentVariables["DISPLAY"] = "dummy:0"
    $pw = ""
    try {
        $pr = [System.Diagnostics.Process]::Start($psi)
        $pr.StandardInput.Close()
        $outTask = $pr.StandardOutput.ReadToEndAsync()
        $errTask = $pr.StandardError.ReadToEndAsync()
        if (-not $pr.WaitForExit(14000)) {
            try { $pr.Kill() } catch {}
            Set-Toast "配免密超时（检查 VM 是否开机）" $bRed
            return $false
        }
        $out = $outTask.Result.Trim()
        $err = $errTask.Result.Trim()
        if ($pr.ExitCode -eq 0 -and $out -match "KEY_INSTALLED" -and (Test-VmSshKey $meta.Ip)) {
            $script:LastDetail = "Slot $Slot ($($meta.Ip)) 免密已配好，以后隧道与开关机查额度均无需输密码。"
            Set-Toast "Slot $Slot 免密已配好" $bGreen
            return $true
        }
        $script:LastDetail = "exit=$($pr.ExitCode)`r`n$err`r`n$out".Trim()
        if ($err -match "Permission denied") { if ($fromDpapi) { Remove-Item $CredFile -Force -ErrorAction SilentlyContinue; Set-Toast "已保存密码失效（已清除），请重试" $bRed } else { Set-Toast "密码错误，请重试" $bRed } }
        else { Set-Toast "配免密失败（点击查看详情）" $bRed }
        return $false
    } catch {
        $script:LastDetail = $_.Exception.Message
        Set-Toast "配免密异常（点击查看详情）" $bRed
        return $false
    } finally {
        $psi.EnvironmentVariables.Remove("AGY_TMP_PW")
    }
}

function Start-HiddenTunnel([int]$Slot) {
    $meta = $SlotMeta[$Slot]
    $sshArgs = "-N -i `"$KeyPath`" -o BatchMode=yes -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 -o StrictHostKeyChecking=accept-new -L $($meta.Tunnel):127.0.0.1:3773 ${VmUser}@$($meta.Ip)"
    $p = Start-Process -FilePath "ssh.exe" -ArgumentList $sshArgs -WindowStyle Hidden -PassThru
    Start-Sleep -Milliseconds 600
    if ($p -and -not $p.HasExited) {
        Set-Toast "静默隧道已开启 · 127.0.0.1:$($meta.Tunnel) -> $($meta.Ip)" $bGreen
        Update-TunnelBtn $Slot
    } else {
        $script:LastDetail = "SSH 隧道退出（可能本地端口 $($meta.Tunnel) 被占用，或 VM 3773 未监听）"
        Set-Toast "隧道启动失败（点击查看详情）" $bRed
    }
}

function Get-Slot {
    $idx = $uiCmbSlot.SelectedIndex
    if ($idx -lt 0) { return 1 }
    return ($idx + 1)
}

function Set-Busy([bool]$Busy) {
    $uiBtnStart.IsEnabled = -not $Busy
    $selSlot = Get-Slot
    $isRem = $SlotMeta[$selSlot] -and $SlotMeta[$selSlot].IsRemote
    $uiBtnStop.IsEnabled  = (-not $Busy) -and (-not $isRem)
    $uiCmbSlot.IsEnabled  = -not $Busy
}

function Set-BarState($Bar, $TxtPct, $TxtRst, $Bucket, $DefaultBrush) {
    $trackW = if ($Bar.Parent -and $Bar.Parent.ActualWidth -gt 40) { $Bar.Parent.ActualWidth } else { 290.0 }
    if (-not $Bucket) {
        $Bar.Width = 0
        $TxtPct.Text = "—"
        $TxtPct.Foreground = $bDim
        $TxtRst.Text = ""
        return
    }
    $pct = [double]$Bucket.Percent
    $frac = if ($null -ne $Bucket.Fraction) { [double]$Bucket.Fraction } else { $pct / 100.0 }
    $frac = [math]::Max(0.0, [math]::Min(1.0, $frac))
    $fillW = if ($frac -gt 0) { [math]::Max(5.0, [math]::Round($trackW * $frac, 1)) } else { 0.0 }
    $Bar.Width = $fillW
    if ($pct -lt 10) {
        $Bar.Background = $bBarCrit
        $TxtPct.Foreground = $bRed
    } elseif ($pct -lt 25) {
        $Bar.Background = $bBarWarn
        $TxtPct.Foreground = $bAmber
    } else {
        $Bar.Background = $DefaultBrush
        $TxtPct.Foreground = $bText
    }
    $TxtPct.Text = ("{0:N0}%" -f $pct)
    $rst = Format-ResetHint ([string]$Bucket.ResetUtc) $pct
    $TxtRst.Text = $rst
    if ($rst -eq "已重置" -or $rst -eq "满额") {
        $TxtRst.Foreground = $bGreen
    } elseif ($pct -lt 25 -and $rst) {
        $TxtRst.Foreground = $bAmber
    } else {
        $TxtRst.Foreground = $bDim
    }
}

function Update-QuotaView([int]$Slot) {
    $map = Read-QuotaMap
    $q = $map["$Slot"]
    if (-not $q) {
        $uiBdQuotaSrc.Visibility = "Collapsed"
        $uiTxtQuotaTime.Text = "暂无记录"
        Set-BarState $uiBarGem5h $uiTxtGem5hPct $uiTxtGem5hRst $null $bGem5hOk
        Set-BarState $uiBarGemWk $uiTxtGemWkPct $uiTxtGemWkRst $null $bGemWkOk
        Set-BarState $uiBar3p5h  $uiTxt3p5hPct  $uiTxt3p5hRst  $null $b3pOk
        Set-BarState $uiBar3pWk  $uiTxt3pWkPct  $uiTxt3pWkRst  $null $b3pOk
        return
    }
    $evKey = if ($q.Event) { ([string]$q.Event).ToLowerInvariant() } else { "" }
    if ($evKey -eq "shutdown") {
        $uiTxtQuotaSrc.Text = "关机前"
        $uiBdQuotaSrc.Visibility = "Visible"
    } else {
        $uiBdQuotaSrc.Visibility = "Collapsed"
    }
    if ($q.UpdatedUtc) {
        try {
            $localT = [DateTimeOffset]::Parse([string]$q.UpdatedUtc).ToLocalTime().ToString("HH:mm:ss 实时")
            $uiTxtQuotaTime.Text = $localT
        } catch { $uiTxtQuotaTime.Text = "" }
    } else { $uiTxtQuotaTime.Text = "" }

    $gGem5h = $null; $gGemWk = $null; $g3p5h = $null; $g3pWk = $null
    if ($q.Groups) {
        foreach ($g in $q.Groups) {
            $isGem = ([string]$g.Name -match "(?i)gemini")
            foreach ($b in $g.Buckets) {
                if ($isGem -and $b.Window -eq "5h")     { $gGem5h = $b }
                elseif ($isGem -and $b.Window -eq "weekly") { $gGemWk = $b }
                elseif (-not $isGem -and $b.Window -eq "5h")     { $g3p5h = $b }
                elseif (-not $isGem -and $b.Window -eq "weekly") { $g3pWk = $b }
            }
        }
    }
    Set-BarState $uiBarGem5h $uiTxtGem5hPct $uiTxtGem5hRst $gGem5h $bGem5hOk
    Set-BarState $uiBarGemWk $uiTxtGemWkPct $uiTxtGemWkRst $gGemWk $bGemWkOk
    Set-BarState $uiBar3p5h  $uiTxt3p5hPct  $uiTxt3p5hRst  $g3p5h  $b3pOk
    Set-BarState $uiBar3pWk  $uiTxt3pWkPct  $uiTxt3pWkRst  $g3pWk  $b3pOk
}

function Update-TunnelBtn([int]$Slot) {
    $t = Get-TunnelProcs $Slot
    if ($t.Count -gt 0) {
        $uiBtnTunnel.Content = "隧道运行中"
        $uiBtnTunnel.Foreground = $bGreen
    } else {
        $uiBtnTunnel.Content = "SSH 隧道"
        $uiBtnTunnel.Foreground = $bText
    }
}

function Get-SelectedNodeName {
    $item = $uiCmbNode.SelectedItem
    if ($null -eq $item) { return "" }
    if ($item -is [System.Windows.Controls.ComboBoxItem]) { return [string]$item.Tag }
    return [string]$item
}

function Refresh-SlotNodeMap {
    $script:SelectorGroups = $null
    $map = @{}
    foreach ($i in 1..$SlotCount) {
        $info = Get-GroupInfo $SlotMeta[$i].Group $i
        $map[$i] = if ($info -and $info.now) { [string]$info.now } else { "" }
    }
    $script:SlotNodes = $map
}

function Refresh-Nodes {
    $slot = Get-Slot
    $info = Get-GroupInfo $SlotMeta[$slot].Group $slot
    $uiCmbNode.Items.Clear()
    if ($info -and $info.all) {
        $selIdx = 0
        $idx = 0
        foreach ($n in $info.all) {
            $usedBy = @()
            foreach ($other in 1..$SlotCount) {
                if ($other -ne $slot -and $script:SlotNodes[$other] -eq $n) { $usedBy += "Slot $other" }
            }
            $cbi = New-Object System.Windows.Controls.ComboBoxItem
            $cbi.Tag = [string]$n
            $delaySuffix = ""
            $delayColor = $null
            if ($script:NodeDelays.ContainsKey([string]$n)) {
                $dVal = [int]$script:NodeDelays[[string]$n]
                if ($dVal -gt 0) {
                    $delaySuffix = "   · ${dVal} ms"
                    $delayColor = if ($dVal -lt 150) { $bGreen } elseif ($dVal -lt 350) { $bAmber } else { $bRed }
                } else {
                    $delaySuffix = "   · 超时"
                    $delayColor = $bRed
                }
            }
            if ($usedBy.Count -gt 0) {
                $cbi.Content = "$n$delaySuffix   [$($usedBy -join '/') 已用]"
                $cbi.Foreground = $bAmber
            } else {
                $cbi.Content = "$n$delaySuffix"
                if ($delayColor) { $cbi.Foreground = $delayColor }
            }
            [void]$uiCmbNode.Items.Add($cbi)
            if ($n -eq $info.now) { $selIdx = $idx }
            $idx++
        }
        $uiCmbNode.SelectedIndex = $selIdx
        $uiCmbNode.IsEnabled = $true
        $uiBtnSwitchNode.IsEnabled = ($uiCmbNode.Items.Count -gt 1)
        $uiBtnPingNode.IsEnabled = $true
    } else {
        $cbi = New-Object System.Windows.Controls.ComboBoxItem
        $cbi.Tag = ""
        $cbi.Content = "（未检测到 Mihomo · 其他梯子请在配置改 proxy_mode: socks5/none）"
        [void]$uiCmbNode.Items.Add($cbi)
        $uiCmbNode.SelectedIndex = 0
        $uiCmbNode.IsEnabled = $false
        $uiBtnSwitchNode.IsEnabled = $false
        $uiBtnPingNode.IsEnabled = $false
    }
}

function Update-UI {
    $script:SuppressSlotChange = $true
    $sel = $uiCmbSlot.SelectedIndex
    if ($sel -lt 0) { $sel = 0 }
    $running = @()
    if ($Vmrun -and ((Get-Command $Vmrun -ErrorAction SilentlyContinue) -or (Test-Path -LiteralPath $Vmrun -PathType Leaf))) {
        $running = @((& $Vmrun list 2>$null) | Select-Object -Skip 1 | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    }
    $runningSet = @{}
    foreach ($rv in $running) { $runningSet[$rv.ToLowerInvariant()] = $true }

    Refresh-SlotNodeMap
    $uiCmbSlot.Items.Clear()
    for ($i = 1; $i -le $SlotCount; $i++) {
        $isRemoteI = [bool]$SlotMeta[$i].IsRemote
        $vmx = $SlotMeta[$i].Vmx
        $existsI = (-not $isRemoteI) -and $vmx -and (Test-Path $vmx)
        $isRunI = $existsI -and $runningSet.ContainsKey($vmx.ToLowerInvariant())
        $nodeTxt = $script:SlotNodes[$i]

        $stateTag = if ($isRemoteI) { "● 远程主机" } elseif ($isRunI) { "● 运行中" } elseif ($existsI) { "● 已关机" } else { "○ 未创建" }
        $label = if ($nodeTxt) { "$stateTag  |  $($SlotMeta[$i].Name)  ·  $nodeTxt" } else { "$stateTag  |  $($SlotMeta[$i].Name)" }
        [void]$uiCmbSlot.Items.Add($label)

        $pill = Get-Variable -Name "uiBtnSlotPill$i" -ValueOnly -Scope Script
        $pill.Content = if ($isRemoteI) { "● $i 远程" } elseif ($isRunI) { "● $i 运行" } elseif ($existsI) { "$i 关机" } else { "$i 未建" }
        $pill.Foreground = if ($isRemoteI) { $bCyan } elseif ($isRunI) { $bGreen } elseif ($existsI) { $bMuted } else { $bDim }
        $pill.FontWeight = if ($i -eq ($sel + 1) -or $isRunI -or $isRemoteI) { "SemiBold" } else { "Normal" }
        $pill.Opacity = if ($i -eq ($sel + 1)) { 1.0 } elseif ($isRunI -or $isRemoteI) { 0.92 } else { 0.60 }
        $tipNode = if ($nodeTxt) { " · $nodeTxt" } else { "" }
        $tipState = if ($isRemoteI) { "远程主机（不支持电源控制）" } elseif ($isRunI) { "运行中" } elseif ($existsI) { "已关机" } else { "未创建" }
        $pill.ToolTip = "Slot $i ($($SlotMeta[$i].Ip)) · $tipState$tipNode"
    }
    $uiCmbSlot.SelectedIndex = $sel
    $script:SuppressSlotChange = $false

    $slot = Get-Slot
    $isSelRemote = [bool]$SlotMeta[$slot].IsRemote
    $exists = (-not $isSelRemote) -and $SlotMeta[$slot].Vmx -and (Test-Path $SlotMeta[$slot].Vmx)
    $isSelRun = $exists -and $runningSet.ContainsKey($SlotMeta[$slot].Vmx.ToLowerInvariant())
    if ($isSelRemote) {
        $uiBtnStart.Content = "连通检测"
        $uiBtnStart.ToolTip = "检测远程主机 $($SlotMeta[$slot].Ip) 的 SSH 连通性（不对实体机执行开关机）"
        $uiBtnStart.IsEnabled = ($null -eq $script:ActiveProc)
        $uiBtnStop.Content = "仅限 VM"
        $uiBtnStop.ToolTip = "远程物理机/云主机不支持电源开关机"
        $uiBtnStop.IsEnabled = $false
    } elseif ($exists) {
        $uiBtnStart.Content = if ($isSelRun) { "已运行" } else { "启动" }
        $uiBtnStart.ToolTip = $null
        $uiBtnStart.IsEnabled = ($null -eq $script:ActiveProc -and -not $isSelRun)
        $uiBtnStop.Content = "关机"
        $uiBtnStop.ToolTip = "先尝试软关机，若失败可确认强制断电"
        $uiBtnStop.IsEnabled = ($null -eq $script:ActiveProc -and $isSelRun)
    } else {
        $uiBtnStart.Content = "克隆创建"
        $uiBtnStart.ToolTip = $null
        $uiBtnStart.IsEnabled = ($null -eq $script:ActiveProc)
        $uiBtnStop.Content = "关机"
        $uiBtnStop.ToolTip = $null
        $uiBtnStop.IsEnabled = $false
    }

    if ($running.Count -gt 0) {
        $names = if ($running.Count -le 2) {
            ($running | ForEach-Object { [System.IO.Path]::GetFileNameWithoutExtension($_) }) -join ", "
        } else {
            "$($running.Count) 台 VM"
        }
        $uiTxtStatus.Text = "$names 运行中"
        $uiTxtStatus.Foreground = $bGreen
        $uiDotStatus.Fill = $bGreen
        $uiBdStatusPill.Background = $bGreenBg
        $uiBdStatusPill.BorderBrush = $bGreenBd
    } else {
        $uiTxtStatus.Text = "全部关机"
        $uiTxtStatus.Foreground = $bMuted
        $uiDotStatus.Fill = $bDim
        $uiBdStatusPill.Background = $bOffBg
        $uiBdStatusPill.BorderBrush = $bOffBd
    }

    # 冷却徽章（修复 UTC 时区计算）
    if (Test-Path $StateFile) {
        try {
            $st = Get-Content $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st.LastStopUtc) {
                $hrs = [math]::Max(0.0, ((Get-Date).ToUniversalTime() - [DateTimeOffset]::Parse([string]$st.LastStopUtc).UtcDateTime).TotalHours)
                if ($hrs -ge $CooldownHrs) {
                    $uiTxtCooldown.Text = ("{0} · 已冷却 {1:N1}h" -f $st.LastSlot, $hrs)
                    $uiTxtCooldown.Foreground = $bGreen
                    $uiBdCooldown.Background = $bGreenBg
                    $uiBdCooldown.BorderBrush = $bGreenBd
                } else {
                    $uiTxtCooldown.Text = ("{0} · 冷却 {1:N1}/{2}h" -f $st.LastSlot, $hrs, $CooldownHrs)
                    $uiTxtCooldown.Foreground = $bAmber
                    $uiBdCooldown.Background = $bAmberBg
                    $uiBdCooldown.BorderBrush = $bAmberBd
                }
            }
        } catch {}
    }

    Update-QuotaView $slot
    Update-TunnelBtn $slot
    Refresh-Nodes
}

function Run-Bg([string]$Tag, [string]$Script, [string[]]$ArgsArr, [scriptblock]$OnDone = $null) {
    if ($script:ActiveProc) { return }
    $script:ActiveOut = [System.IO.Path]::GetTempFileName()
    $script:ActiveErr = [System.IO.Path]::GetTempFileName()
    $script:ActiveTag = $Tag
    $script:NextStep  = $OnDone
    Set-Busy $true
    Set-Toast "$Tag 中…" $bAmber
    $escapedArgs = ($ArgsArr | ForEach-Object { if ($_ -match '\s') { "'" + ($_ -replace "'", "''") + "'" } else { $_ } }) -join " "
    $argStr = "-NoProfile -ExecutionPolicy Bypass -Command `"[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new(`$false); `$OutputEncoding=[System.Text.UTF8Encoding]::new(`$false); & '$($Script -replace "'","''")' $escapedArgs`""
    $script:ActiveProc = Start-Process -FilePath "powershell.exe" -ArgumentList $argStr -WindowStyle Hidden -PassThru -RedirectStandardOutput $script:ActiveOut -RedirectStandardError $script:ActiveErr
}

function Start-QuotaBg([int]$Slot, [string]$Event, [int]$WaitSeconds) {
    if ($QuotaProvider -eq "none") { return }
    if ($script:QuotaProc -and -not $script:QuotaProc.HasExited) { return }
    $script:QuotaOut = [System.IO.Path]::GetTempFileName()
    $script:QuotaErr = [System.IO.Path]::GetTempFileName()
    $script:QuotaSlot = $Slot
    $script:QuotaStartedAt = [DateTime]::UtcNow
    $script:QuotaTimeoutSec = [math]::Max(45, $WaitSeconds + 45)
    $argStr = "-NoProfile -ExecutionPolicy Bypass -Command `"[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new(`$false); `$OutputEncoding=[System.Text.UTF8Encoding]::new(`$false); & '$($FetchScript -replace "'","''")' -Slot $Slot -Event $Event -WaitSeconds $WaitSeconds`""
    $script:QuotaProc = Start-Process -FilePath "powershell.exe" -ArgumentList $argStr -WindowStyle Hidden -PassThru -RedirectStandardOutput $script:QuotaOut -RedirectStandardError $script:QuotaErr
    if ($WaitSeconds -gt 0) {
        Set-Toast "已开机，后台等待自动记录额度…" $bCyan
    } else {
        Set-Toast "正在读取 Slot $Slot 最新额度…" $bCyan
    }
}

function Try-AutoFetchQuota([int]$Slot) {
    if ($QuotaProvider -eq "none") { return }
    if ($script:AutoQuotaFetched.ContainsKey($Slot)) { return }
    $meta = $SlotMeta[$Slot]
    if (-not $meta -or [string]::IsNullOrWhiteSpace([string]$meta.Vmx) -or -not (Test-Path -LiteralPath $meta.Vmx)) { return }
    $running = @((& $Vmrun list 2>$null) | Select-Object -Skip 1 | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ -ne "" })
    if ($running -notcontains $meta.Vmx.ToLowerInvariant()) { return }
    if (-not (Test-Path $KeyPath) -or -not (Test-TcpPort $meta.Ip 22 1000)) { return }
    $script:AutoQuotaFetched[$Slot] = $true
    Start-QuotaBg $Slot "auto" 0
}

# 定时轮询后台任务（零阻塞）
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(400)
$timer.Add_Tick({
    if ($script:QuotaProc -and -not $script:QuotaProc.HasExited -and $script:QuotaStartedAt) {
        if (([DateTime]::UtcNow - $script:QuotaStartedAt).TotalSeconds -ge $script:QuotaTimeoutSec) {
            try { $script:QuotaProc.Kill() } catch {}
            Remove-Item $script:QuotaOut, $script:QuotaErr -Force -ErrorAction SilentlyContinue
            $qSlot = $script:QuotaSlot
            $script:QuotaProc = $null
            $script:QuotaStartedAt = $null
            Set-Toast "Slot $qSlot 额度读取超时（点击查看详情）" $bAmber
            $script:LastDetail = "fetch-quota.ps1 exceeded timeout ($($script:QuotaTimeoutSec)s) on Slot $qSlot."
        }
    }

    if ($script:QuotaProc -and $script:QuotaProc.HasExited) {
        $qrc  = $script:QuotaProc.ExitCode
        $qSlot = $script:QuotaSlot
        $rawOut = if (Test-Path $script:QuotaOut) { Get-Content $script:QuotaOut -Raw -Encoding UTF8 -ErrorAction SilentlyContinue } else { "" }
        $rawErr = if (Test-Path $script:QuotaErr) { Get-Content $script:QuotaErr -Raw -Encoding UTF8 -ErrorAction SilentlyContinue } else { "" }
        $qout = if ($null -ne $rawOut) { ([string]$rawOut).Trim() } else { "" }
        $qerr = if ($null -ne $rawErr) { ([string]$rawErr).Trim() } else { "" }
        Remove-Item $script:QuotaOut, $script:QuotaErr -Force -ErrorAction SilentlyContinue
        $script:QuotaProc = $null
        $script:QuotaStartedAt = $null
        Update-QuotaView (Get-Slot)
        if ($qrc -eq 0) {
            $okMsg = if ($qout) { $qout } else { "Slot $qSlot 额度已更新" }
            Set-Toast $okMsg $bGreen
            $script:LastDetail = $okMsg
        } elseif ($qerr -match "Permission denied") {
            Set-Toast "额度跳过：点「配免密」即可启用（只需一次）" $bAmber
            $script:LastDetail = $qerr
        } else {
            Set-Toast "Slot $qSlot 额度读取跳过（点击查看详情）" $bAmber
            $script:LastDetail = if ($qerr) { $qerr } else { "fetch-quota exited with code $qrc" }
        }
    }

    if ($script:ActiveProc -and $script:ActiveProc.HasExited) {
        $rc   = $script:ActiveProc.ExitCode
        $out  = if (Test-Path $script:ActiveOut) { Get-Content $script:ActiveOut -Raw -Encoding UTF8 } else { "" }
        $err  = if (Test-Path $script:ActiveErr) { Get-Content $script:ActiveErr -Raw -Encoding UTF8 } else { "" }
        $next = $script:NextStep
        $tag  = $script:ActiveTag
        $script:LastDetail = ($out + "`r`n" + $err).Trim()
        Remove-Item $script:ActiveOut, $script:ActiveErr -Force -ErrorAction SilentlyContinue
        $script:ActiveProc = $null
        $script:NextStep   = $null
        Set-Busy $false
        if ($rc -eq 0) {
            $warnLine = (($out + "`n" + $err) -split "`r?`n" | Where-Object { $_ -match '^WARNING:|^警告:|^提示：' } | Select-Object -First 1)
            if ($warnLine) { Set-Toast ("$tag 完成（" + ($warnLine -replace '^(WARNING:|警告:|提示：)\s*','').Trim() + "）") $bAmber } else { Set-Toast "$tag 完成" $bGreen }
        } else {
            $cleanLine = (($err -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -notmatch '^(At |所在位置|\+|CategoryInfo|FullyQualifiedErrorId)' } | Select-Object -First 1)
            $hint = if ($cleanLine) { $cleanLine } else { "$tag 失败（点击查看详情）" }
            Set-Toast $hint $bRed
        }
        Update-UI
        if ($next) { & $next $rc }
    }
})
$timer.Start()

# ===== 事件绑定 =====
$uiDragBar.Add_MouseLeftButtonDown({ try { $window.DragMove() } catch {} })
$uiBtnMin.Add_Click({ $window.WindowState = "Minimized" })
$uiBtnClose.Add_Click({ $timer.Stop(); $window.Close() })

$uiBdToast.Add_MouseLeftButtonDown({
    if ($script:LastDetail) { [void](Show-DarkDialog "AgyGuard 详情" $script:LastDetail $false) }
})

foreach ($pi in 1..$SlotCount) {
    $idxVal = $pi - 1
    $pb = Get-Variable -Name "uiBtnSlotPill$pi" -ValueOnly -Scope Script
    $pb.Add_Click({ $uiCmbSlot.SelectedIndex = $idxVal }.GetNewClosure())
}
$uiCmbSlot.Add_SelectionChanged({
    if (-not $script:SuppressSlotChange) {
        Update-UI
        Try-AutoFetchQuota (Get-Slot)
    }
})

$uiBtnRefresh.Add_Click({ Update-UI; Set-Toast "状态已刷新" $bMuted })
$uiBtnQuotaRefresh.Add_Click({ Start-QuotaBg (Get-Slot) "manual" 0 })

$uiBtnSwitchNode.Add_Click({
    $slot = Get-Slot
    $target = Get-SelectedNodeName
    if (-not $target) { return }
    $collisions = @()
    foreach ($i in 1..$SlotCount) {
        if ($i -eq $slot) { continue }
        $other = Get-GroupInfo $SlotMeta[$i].Group
        if ($other -and $other.now -eq $target) { $collisions += "Slot $i" }
    }
    if ($collisions.Count -gt 0) {
        if (-not (Show-DarkDialog "节点重叠提醒" "「$target」目前正被 $($collisions -join '、') 使用，确定仍要切换过去吗？" $true)) {
            return
        }
    }
    $grp = [System.Uri]::EscapeDataString($SlotMeta[$slot].Group)
    $body = (@{ name = $target } | ConvertTo-Json -Compress)
    $r = Invoke-MihomoPipe "PUT" "/proxies/$grp" $body
    if ($r.Ok) {
        Set-Toast "Slot $slot 已热切至：$target" $bGreen
        $script:LastDetail = "已热切换 $($SlotMeta[$slot].Group) -> $target（无需重启 VM）"
        Update-UI
    } else {
        Set-Toast "切换失败（点击查看详情）" $bRed
        $script:LastDetail = "$($r.Status)`r`n$($r.Body)"
    }
})

$uiBtnPingNode.Add_Click({
    $slot = Get-Slot
    $grpName = $SlotMeta[$slot].Group
    $info = Get-GroupInfo $grpName
    if (-not $info -or -not $info.all -or $info.all.Count -eq 0) {
        Set-Toast "未连上 Mihomo 或无可选节点" $bRed
        return
    }
    $curSelected = Get-SelectedNodeName
    $allNodes = @($info.all | ForEach-Object { [string]$_ })
    Set-Toast "正在并发测速 $($allNodes.Count) 个节点…" $bCyan
    $uiBtnPingNode.IsEnabled = $false
    Do-UiFlush
    try {
        $epGrp = "/group/" + [System.Uri]::EscapeDataString($grpName) + "/delay?timeout=3500&url=" + [System.Uri]::EscapeDataString($DelayUrl)
        $r = Invoke-MihomoPipe "GET" $epGrp
        $parsedMap = @{}
        if ($r.Ok -and $r.Body) {
            try {
                $obj = $r.Body | ConvertFrom-Json
                if ($obj) {
                    foreach ($prop in $obj.PSObject.Properties) {
                        $parsedMap[[string]$prop.Name] = [int]$prop.Value
                    }
                }
            } catch {}
        }
        if ($parsedMap.Count -gt 0) {
            foreach ($n in $allNodes) {
                $script:NodeDelays[$n] = if ($parsedMap.ContainsKey($n) -and $parsedMap[$n] -gt 0) { [int]$parsedMap[$n] } else { 0 }
            }
        } else {
            foreach ($n in $allNodes) {
                $ep = "/proxies/" + [System.Uri]::EscapeDataString($n) + "/delay?timeout=2500&url=" + [System.Uri]::EscapeDataString($DelayUrl)
                $rn = Invoke-MihomoPipe "GET" $ep
                $dv = 0
                if ($rn.Ok -and $rn.Body) {
                    try { $dv = [int](($rn.Body | ConvertFrom-Json).delay) } catch { $dv = 0 }
                }
                $script:NodeDelays[$n] = $dv
            }
        }

        Refresh-Nodes
        if ($curSelected) {
            for ($ci = 0; $ci -lt $uiCmbNode.Items.Count; $ci++) {
                if ([string]$uiCmbNode.Items[$ci].Tag -eq $curSelected) {
                    $uiCmbNode.SelectedIndex = $ci
                    break
                }
            }
        }

        $okCount = 0
        $bestNode = ""
        $bestDelay = [int]::MaxValue
        $detailLines = @()
        foreach ($n in $allNodes) {
            $d = [int]$script:NodeDelays[$n]
            if ($d -gt 0) {
                $okCount++
                $detailLines += "$n : ${d} ms"
                if ($d -lt $bestDelay) { $bestDelay = $d; $bestNode = $n }
            } else {
                $detailLines += "$n : timeout"
            }
        }
        $script:LastDetail = $detailLines -join "`r`n"
        if ($okCount -gt 0) {
            $col = if ($bestDelay -lt 150) { $bGreen } elseif ($bestDelay -lt 350) { $bAmber } else { $bRed }
            Set-Toast "测速完成（$okCount/$($allNodes.Count) 可用）· 最快 $bestNode · ${bestDelay} ms" $col
        } else {
            Set-Toast "测速完成：所有节点均超时/不可用" $bRed
        }
        $uiCmbNode.IsDropDownOpen = $true
    } finally {
        $uiBtnPingNode.IsEnabled = $true
    }
})

$uiBtnStart.Add_Click({
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    if ($meta.IsRemote) {
        $sshPort = if ($cfg.ssh_port) { [int]$cfg.ssh_port } else { 22 }
        if (Test-TcpPort $meta.Ip $sshPort 1500) {
            Set-Toast "远程主机 $($meta.Ip):$sshPort 连通正常" $bGreen
            Try-AutoFetchQuota $slot
        } else {
            $script:LastDetail = "远程主机 $($meta.Ip):$sshPort 无法连接（请确认对方主机在线且已开启 SSH）"
            Set-Toast "远程主机 $($meta.Ip) 不可达（点击查看详情）" $bRed
        }
        return
    }
    if (-not (Test-Path $meta.Vmx)) {
        Run-Bg "克隆 Slot $slot" $CloneScript @("-Slot", "$slot")
    } else {
        $a = @("-Action", "start", "-Slot", "$slot")
        if ($uiChkNoGui.IsChecked) { $a += "-NoGui" }
        if ($uiChkForce.IsChecked) { $a += "-Force" }
        $cb = { param($rc) if ($rc -eq 0) { Start-QuotaBg $slot "boot" 65 } }.GetNewClosure()
        Run-Bg "启动 Slot $slot" $GuardScript $a $cb
    }
})

# 关机（仅限本地 VM）：先弹 Warning 确认；软关机失败时再弹 Warning 询问是否强制断电
$uiBtnStop.Add_Click({
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    if ($meta.IsRemote) {
        Set-Toast "远程主机不支持电源开关机（仅限本地 VM）" $bAmber
        return
    }
    $okWarn = Show-DarkDialog "关机警告 · Slot $slot" "确认要关闭本地虚拟机 Slot $slot 吗？`r`n若 VM 内仍有 Agent 或 SSH 任务在运行，软关机可能较慢或超时。`r`n`r`n点击「确定」将先记录额度并尝试软关机（若失败可选择强制断电）。" $true
    if (-not $okWarn) { return }
    $stopCb = {
        param($stopRc)
        if ($stopRc -ne 0) {
            $forceHard = Show-DarkDialog "软关机失败 · 是否强制断电？" "Slot $slot 软关机失败（可能仍有 Agent/SSH 会话占用，或 VMware Tools 未响应）。`r`n`r`n是否立即强制断电关机（hard stop）？强制断电可能导致未保存的编辑丢失。" $true
            if ($forceHard) {
                Run-Bg "强制关机 Slot $slot" $GuardScript @("-Action", "stop", "-Slot", "$slot", "-Hard")
            }
        }
    }.GetNewClosure()
    $cb = {
        param($rc)
        Update-QuotaView $slot
        Run-Bg "关机 Slot $slot" $GuardScript @("-Action", "stop", "-Slot", "$slot") $stopCb
    }.GetNewClosure()
    Run-Bg "关机前记录 Slot $slot 额度" $FetchScript @("-Slot", "$slot", "-Event", "shutdown", "-WaitSeconds", "0") $cb
})

$uiBtnSetupKey.Add_Click({
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    if (-not (Test-Path $meta.Vmx)) {
        Set-Toast "请先点击「克隆创建」建立 Slot $slot" $bAmber
        return
    }
    if (Test-VmSshKey $meta.Ip) {
        Set-Toast "Slot $slot 免密已就绪，正在读取额度…" $bGreen
        Start-QuotaBg $slot "manual" 0
        return
    }
    if (Test-TcpPort $meta.Ip 22) {
        if (Install-VmSshKey $slot) { Start-QuotaBg $slot "manual" 0 }
        return
    }
    # 新克隆机器尚未初始化到静态 .1x：一键拉起 bootstrap-vm.ps1
    if (-not (Show-DarkDialog "一键初始化 Slot $slot" "检测到 Slot $slot 尚未初始化到 $($meta.Ip)。`r`n`r`n是否现在自动完成：无头开机 → 推脚本 → 防漏锁 → T3 服务 → 免密公钥 → 自动重启？" $true)) {
        return
    }
    $pw = Read-VmCredDpapi
    if (-not $pw) { $pw = Show-VmPasswordDialog $slot $meta.Ip }
    if (-not $pw) { Set-Toast "已取消初始化" $bMuted; return }
    $env:AGY_TMP_PW = $pw
    $pw = ""
    try {
        Run-Bg "一键初始化 Slot $slot" $BootstrapScript @("-Slot", "$slot")
    } finally {
        Start-Sleep -Milliseconds 300
        Remove-Item Env:AGY_TMP_PW -ErrorAction SilentlyContinue
    }
})

$uiBtnTerminal.Add_Click({
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    if (Test-VmSshKey $meta.Ip) {
        Start-Process -FilePath "ssh.exe" -ArgumentList "-i `"$KeyPath`" ${VmUser}@$($meta.Ip)" | Out-Null
        Set-Toast "已打开免密终端 · $($meta.Ip)" $bGreen
    } else {
        Start-Process -FilePath "ssh.exe" -ArgumentList "${VmUser}@$($meta.Ip)" | Out-Null
        Set-Toast "已打开终端（未配免密，需输密码）" $bMuted
    }
})

$uiBtnTunnel.Add_Click({
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    $existing = Get-TunnelProcs $slot
    if ($existing.Count -gt 0) {
        foreach ($p in $existing) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
        Set-Toast "已关闭隧道 :$($meta.Tunnel)" $bMuted
        Update-TunnelBtn $slot
    } else {
        Set-Toast "正在检查免密隧道…" $bAmber
        Do-UiFlush
        if (Test-VmSshKey $meta.Ip) {
            Start-HiddenTunnel $slot
        } elseif (Install-VmSshKey $slot) {
            Start-HiddenTunnel $slot
            Start-QuotaBg $slot "manual" 0
        }
    }
})

$uiBtnT3.Add_Click({
    $launchId = $script:FrontendAdapterId
    if ($launchId -eq 't3code') {
        if (Test-Path $T3Exe) {
            Start-Process -FilePath $T3Exe | Out-Null
            Set-Toast "已打开 T3 Code" $bGreen
        } else {
            Set-Toast "未找到 T3 Code" $bRed
        }
    } elseif ($launchId -eq 'vscode-ssh') {
        $slot = Get-Slot
        $alias = "$SshAliasPrefix$slot"
        $launchArgs = "--remote ssh-remote+$alias $WorkspaceDir"
        Start-Process -FilePath 'code' -ArgumentList $launchArgs | Out-Null
        Set-Toast "已打开 VS Code" $bGreen
    } elseif ($launchId -eq 'terminal') {
        $slot = Get-Slot
        $alias = "$SshAliasPrefix$slot"
        Start-Process -FilePath 'wt.exe' -ArgumentList "ssh $alias" | Out-Null
        Set-Toast "已打开 Terminal" $bGreen
    } else {
        Set-Toast "未知前端适配器：$launchId" $bRed
    }
})

$uiBtnRelaySetup.Add_Click({
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    if (-not (Test-Path $meta.Vmx)) {
        Set-Toast "请先创建并启动 Slot $slot" $bAmber
        return
    }
    if (-not (Test-TcpPort $meta.Ip 22)) {
        Set-Toast "Slot $slot 未开机或 SSH(22) 不可达" $bAmber
        return
    }
    if (-not (Test-VmSshKey $meta.Ip)) {
        if (-not (Install-VmSshKey $slot)) { return }
    }
    Run-Bg "一键打通 Slot $slot" $ConnectRelayScript @("-Slot", "$slot")
})

$uiBtnMetrics.Add_Click({
    $roots = @(
        $(if ($cfg.relay_root) { [string]$cfg.relay_root }),
        $(if ($cfg.relay -and $cfg.relay.root_dir) { [string]$cfg.relay.root_dir }),
        (Join-Path $Root "RelayWorkers"),
        "D:\RelayWorkers"
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) } | Select-Object -Unique
    $entries = @()
    foreach ($rDir in $roots) {
        foreach ($mf in (Get-ChildItem -LiteralPath $rDir -Filter "metrics.jsonl" -Recurse -File -ErrorAction SilentlyContinue)) {
            foreach ($line in @(Get-Content -LiteralPath $mf.FullName -Encoding UTF8 -ErrorAction SilentlyContinue)) {
                if (-not [string]::IsNullOrWhiteSpace($line)) {
                    try { $entries += ($line | ConvertFrom-Json) } catch {}
                }
            }
        }
    }
    if ($entries.Count -eq 0) {
        [void](Show-DarkDialog "任务账本 (metrics.jsonl)" "暂无任务记录。`r`n`r`n宿主机 Worker 完成任务后会自动写入 <RelayRoot>\<项目>\logs\metrics.jsonl。" $false)
        return
    }
    $okCnt = @($entries | Where-Object { $_.status -eq 'ok' }).Count
    $totTok = ($entries | Measure-Object -Property tokens_used -Sum).Sum
    $avgDur = [math]::Round((($entries | Measure-Object -Property duration_sec -Average).Average), 1)
    $rate = [math]::Round(($okCnt * 100.0 / $entries.Count), 1)
    $lines = @(
        "总任务：$($entries.Count) 单 · 成功率：${rate}% ($okCnt/$($entries.Count))",
        "累计 Token：$totTok · 平均耗时：${avgDur}s",
        ""
    )
    foreach ($grp in ($entries | Group-Object repo)) {
        $gTok = ($grp.Group | Measure-Object -Property tokens_used -Sum).Sum
        $lines += "• $($grp.Name)：$($grp.Count) 单 · $gTok tokens"
    }
    $lines += ""
    $lines += "最近 5 单："
    foreach ($e in ($entries | Select-Object -Last 5)) {
        $lines += "  [$($e.status)] $($e.repo)#$($e.slot) ($($e.mode)) · $($e.duration_sec)s · $($e.tokens_used) tok"
    }
    [void](Show-DarkDialog "任务账本 (metrics.jsonl)" ($lines -join "`r`n") $false)
})

$uiBtnDoctor.Add_Click({
    $lines = @()
    $bareRoot = if ($cfg.bare_root) { [string]$cfg.bare_root } elseif ($cfg.relay -and $cfg.relay.bare_root) { [string]$cfg.relay.bare_root } elseif ($cfg.bare_repo) { Split-Path -Parent ([string]$cfg.bare_repo) } else { "" }
    if ($bareRoot -and (Test-Path -LiteralPath $bareRoot -PathType Container)) {
        $repos = @(Get-ChildItem -LiteralPath $bareRoot -Directory -Filter "*.git" -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Name)
        $lines += "[OK] 裸仓目录：$bareRoot（$($repos -join ', ')）"
    } else {
        $lines += "[WARN] 裸仓目录未配置或不存在：$bareRoot"
    }
    $pipeNow = Resolve-MihomoPipe
    $pipeOk = if ($pipeNow) { Test-MihomoPipeAvailable $pipeNow } else { $false }
    $lines += if ($pipeOk) { "[OK] 代理管道：$pipeNow" } else { "[INFO] 代理模式：$ProxyMode（未检测到 Mihomo 管道）" }
    $gwPort = if ($cfg.codex_gateway -and $cfg.codex_gateway.port) { [int]$cfg.codex_gateway.port } else { 3425 }
    $gwOk = Test-TcpPort "127.0.0.1" $gwPort 800
    $lines += if ($gwOk) { "[OK] 本地网关 127.0.0.1:$gwPort 在线" } else { "[INFO] 本地网关 127.0.0.1:$gwPort 未监听" }
    $vmrunOk = ($Vmrun -and (Test-Path -LiteralPath $Vmrun -PathType Leaf))
    $lines += if ($vmrunOk) { "[OK] vmrun：$Vmrun" } else { "[INFO] 未检测到 vmrun（纯实体机模式可忽略）" }
    $gitCmd = (Get-Command git.exe -ErrorAction SilentlyContinue).Source
    $lines += if ($gitCmd) { "[OK] Git：$gitCmd" } else { "[WARN] 未在 PATH 找到 git.exe" }
    [void](Show-DarkDialog "环境一键体检" ($lines -join "`r`n") $false)
})

$uiBtnConnectAgent.Add_Click({
    $slot = Get-Slot
    $selItem = $uiCmbAgent.SelectedItem
    $agentId = if ($selItem -and $selItem.Tag) { [string]$selItem.Tag } else { "openai-codex" }
    $agentLabel = if ($selItem -and $selItem.Content) { [string]$selItem.Content } else { $agentId }
    $presetMap = @{ "openai-codex" = "codex"; "claude-code" = "claude"; "gemini-agy" = "gemini"; "custom-cli" = $(if ($cfg.codex_gateway -and $cfg.codex_gateway.enabled) { "magpie" } else { "custom" }) }
    if ((Test-Path -LiteralPath $RunnerPresetScript -PathType Leaf) -and $presetMap.ContainsKey($agentId)) {
        try { & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $RunnerPresetScript -Preset $presetMap[$agentId] | Out-Null } catch {}
    }
    $a = @("-Slot", "$slot", "-AgentProfile", $agentId)
    if ($agentId -eq "custom-cli") { $a += "-OpenRunnerConfig" }
    Run-Bg "接入 $agentLabel" $ConnectGatewayScript $a
})

$script:LiveQuotaTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:LiveQuotaTimer.Interval = [TimeSpan]::FromSeconds(60)
$script:LiveQuotaTimer.Add_Tick({
    if ($script:HeadlessTest -or $null -ne $script:QuotaProc -or $null -ne $script:ActiveProc) { return }
    $slot = Get-Slot
    $meta = $SlotMeta[$slot]
    if (-not $meta) { return }
    $sshPort = if ($cfg.ssh_port) { [int]$cfg.ssh_port } else { 22 }
    if (Test-TcpPort $meta.Ip $sshPort 600) {
        Start-QuotaBg $slot "auto" 0
    }
})

$window.Add_Loaded({
    $window.UpdateLayout()
    Update-UI
    Try-AutoFetchQuota (Get-Slot)
    if (-not $script:HeadlessTest) { $script:LiveQuotaTimer.Start() }
})
$window.Add_Closed({
    try { $script:LiveQuotaTimer.Stop() } catch {}
})
if ($script:HeadlessTest) {
    $window.UpdateLayout()
    Update-UI
} else {
    [void]$window.ShowDialog()
}
