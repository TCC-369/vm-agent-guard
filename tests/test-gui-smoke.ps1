[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$TestRoot = Join-Path $env:TEMP ("agyguard-gui-smoke-{0}" -f [guid]::NewGuid().ToString('N'))
$DataDir = Join-Path $TestRoot 'data'
$RelayRoot = Join-Path $TestRoot 'RelayWorkers'
$ConfigPath = Join-Path $DataDir 'config.json'
$Launcher = Join-Path $TestRoot 'headless-launch.ps1'

function Assert-True([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if (-not $Condition) { throw "$Name failed $Detail" }
    [Console]::WriteLine("PASS $Name")
}
function Write-Utf8Bom([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($true))
}

try {
    New-Item -ItemType Directory -Force -Path $DataDir, $RelayRoot, (Join-Path $RelayRoot 'sandbox\logs'), (Join-Path $RelayRoot 'sandbox\bin') | Out-Null
    $cfg = [ordered]@{
        vmrun_path = 'vmrun.exe'
        vm_root = (Join-Path $TestRoot 'vms')
        slots = 3
        quota_provider = 'mock'
        proxy_mode = 'none'
        relay_root = $RelayRoot
        frontend_mode = 't3code'
        cooldown_hours = 6
        subnet_prefix = '192.0.2'
        base_proxy_port = 17890
        base_tunnel_port = 13770
        slots_override = [ordered]@{
            '2' = [ordered]@{
                mode = 'remote'
                target_host = '192.0.2.50'
                label = 'Remote Box'
            }
        }
    }
    Write-Utf8Bom $ConfigPath (($cfg | ConvertTo-Json -Depth 4) + "`n")
    Write-Utf8Bom (Join-Path $DataDir 'metrics.jsonl') (([ordered]@{ repo = 'sandbox'; slot = 1; mode = 'fresh'; duration_sec = 2.5; tokens_used = 1234; files_changed = 2; status = 'ok' } | ConvertTo-Json -Compress) + "`n" + ([ordered]@{ repo = 'sandbox'; slot = 2; mode = 'resume'; duration_sec = 3; tokens_used = 100; files_changed = 1; status = 'timeout' } | ConvertTo-Json -Compress) + "`n")
    $quota = [ordered]@{ '1' = [ordered]@{ Event = 'boot'; UpdatedUtc = [DateTime]::UtcNow.ToString('o'); Groups = @(
        [ordered]@{ Name = 'Gemini'; Buckets = @(
            [ordered]@{ Window = '5h'; Percent = 75; Fraction = .75; ResetUtc = [DateTime]::UtcNow.AddHours(1).ToString('o') },
            [ordered]@{ Window = 'weekly'; Percent = 55; Fraction = .55; ResetUtc = [DateTime]::UtcNow.AddDays(2).ToString('o') }
        ) },
        [ordered]@{ Name = '3p'; Buckets = @(
            [ordered]@{ Window = '5h'; Percent = 25; Fraction = .25 },
            [ordered]@{ Window = 'weekly'; Percent = 10; Fraction = .1 }
        ) }
    ) } }
    Write-Utf8Bom (Join-Path $DataDir 'quota.json') ($quota | ConvertTo-Json -Depth 10)
    Write-Utf8Bom (Join-Path $DataDir 'state.json') (@{ LastSlot = 1; LastStopUtc = [DateTime]::UtcNow.AddHours(-7).ToString('o') } | ConvertTo-Json)
    New-Item -ItemType Directory -Force -Path (Join-Path $RelayRoot 'sandbox\logs') | Out-Null
    Write-Utf8Bom (Join-Path $RelayRoot 'sandbox\logs\metrics.jsonl') (Get-Content (Join-Path $DataDir 'metrics.jsonl') -Raw)

    $gui = Join-Path $RepoRoot 'host\agy-gui.ps1'
    $preset = Join-Path $RepoRoot 'host\set-runner-preset.ps1'
    $configLiteral = $ConfigPath.Replace("'", "''")
    $guiLiteral = $gui.Replace("'", "''")
    $launcherText = @"
`$ErrorActionPreference = 'Stop'
`$env:AGYGUARD_CONFIG = '$configLiteral'
`$env:AGYGUARD_HEADLESS_TEST = '1'
. '$guiLiteral'
`$script:HeadlessCheck = @()
Update-UI
`$uiCmbSlot.SelectedIndex = 1
Update-UI
Refresh-Nodes
`$script:NodeDelays['mock-node'] = 220
Refresh-Nodes
Update-QuotaView 1
`$null = Show-DarkDialog 'smoke-dialog' 'headless body' `$true
if (`$script:HeadlessDialogs.Count -lt 1) { throw 'headless dialog was not recorded' }
if (`$uiCmbSlot.SelectedIndex -ne 1) { throw 'slot selection did not persist' }
if (`$uiBtnStop.IsEnabled) { throw 'remote slot must keep BtnStop disabled' }
if (`$uiBtnStart.Content -ne '连通检测') { throw ('remote slot BtnStart mismatch: ' + `$uiBtnStart.Content) }
if (`$null -eq `$script:LiveQuotaTimer -or `$script:LiveQuotaTimer.Interval.TotalSeconds -ne 60) { throw 'LiveQuotaTimer not configured' }
if (`$uiTxtGem5hPct.Text -ne '75%') { throw 'quota rendering failed' }
Write-Output ('GUI_HEADLESS_DIALOGS=' + `$script:HeadlessDialogs.Count)
Write-Output 'GUI_HEADLESS_OK'
"@
    Write-Utf8Bom $Launcher $launcherText
    $env:AGYGUARD_CONFIG = $ConfigPath
    $env:AGYGUARD_HEADLESS_TEST = '1'
    $out = & powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File $Launcher 2>&1
    $rc = $LASTEXITCODE
    $text = ($out | ForEach-Object { [string]$_ }) -join "`n"
    Assert-True 'headless-gui-load' ($rc -eq 0 -and $text -match 'GUI_HEADLESS_OK') $text
    Assert-True 'headless-dialog-return' ($text -match 'GUI_HEADLESS_DIALOGS=1')

    $presetRoot = Join-Path $TestRoot 'preset-root'
    foreach ($name in @('codex', 'claude', 'gemini', 'magpie', 'custom')) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset $name -RootDir $presetRoot -CustomCommand '& echo custom' | Out-Null
        if ($LASTEXITCODE) { throw "preset $name failed" }
        $runner = Join-Path $presetRoot 'bin\runner.config.ps1'
        $tokens = $null; $errors = $null
        [Management.Automation.Language.Parser]::ParseFile($runner, [ref]$tokens, [ref]$errors) | Out-Null
        Assert-True "preset-$name-ast" ($errors.Count -eq 0)
    }
    Assert-True 'quota-mock-present' (Test-Path (Join-Path $DataDir 'quota.json'))
    Assert-True 'metrics-mock-present' (Test-Path (Join-Path $RelayRoot 'sandbox\logs\metrics.jsonl'))
    Write-Output 'GUI_SMOKE_TESTS=PASS'
    exit 0
}
catch {
    Write-Output ("FAIL " + $_.Exception.Message)
    Write-Output 'GUI_SMOKE_TESTS=FAIL'
    exit 1
}
finally {
    Remove-Item Env:AGYGUARD_CONFIG -ErrorAction SilentlyContinue
    Remove-Item Env:AGYGUARD_HEADLESS_TEST -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $TestRoot) {
        Get-ChildItem -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object { try { $_.Attributes = [IO.FileAttributes]::Normal } catch {} }
        Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
