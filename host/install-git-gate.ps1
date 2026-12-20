[CmdletBinding()]
param(
    [string]$TargetDir = 'C:\ProgramData\AgyGuard',
    [string]$BareRoot = '',
    [string]$GitExe = 'git.exe',
    [switch]$SelfElevate,
    [switch]$WhatIfOnly
)
$ErrorActionPreference = 'Stop'

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $WhatIfOnly) {
    if ($SelfElevate) {
        $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"", '-TargetDir', "`"$TargetDir`"", '-GitExe', "`"$GitExe`"")
        if ($BareRoot) { $argList += @('-BareRoot', "`"$BareRoot`"") }
        $proc = Start-Process -FilePath 'powershell.exe' -ArgumentList $argList -Verb RunAs -Wait -PassThru
        exit $proc.ExitCode
    }
    throw 'Please run this script in an elevated (Administrator) PowerShell (or pass -SelfElevate).'
}

$sourceGate = Join-Path $PSScriptRoot 'git-only-gate.ps1'
if (-not (Test-Path -LiteralPath $sourceGate -PathType Leaf)) {
    throw "Source gate script not found: $sourceGate"
}

if (-not $BareRoot) {
    throw 'Please specify -BareRoot (for example: -BareRoot <VM_ROOT>\bare).'
}
$resolvedBareRoot = [IO.Path]::GetFullPath($BareRoot)
if (-not (Test-Path -LiteralPath $resolvedBareRoot -PathType Container)) {
    throw "BareRoot directory does not exist: $resolvedBareRoot"
}

$targetGate = Join-Path $TargetDir 'git-only-gate.ps1'
$targetCfg = Join-Path $TargetDir 'config.json'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

if ($WhatIfOnly) {
    Write-Output "WHATIF: would install $sourceGate -> $targetGate (BareRoot=$resolvedBareRoot, GitExe=$GitExe)"
    return
}

New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
if (Test-Path -LiteralPath $targetGate -PathType Leaf) {
    $backupGate = "$targetGate.bak-$stamp"
    Copy-Item -LiteralPath $targetGate -Destination $backupGate -Force
    Write-Output "BACKUP: $backupGate"
}

Copy-Item -LiteralPath $sourceGate -Destination $targetGate -Force

$cfg = [ordered]@{}
if (Test-Path -LiteralPath $targetCfg -PathType Leaf) {
    $backupCfg = "$targetCfg.bak-$stamp"
    Copy-Item -LiteralPath $targetCfg -Destination $backupCfg -Force
    Write-Output "BACKUP: $backupCfg"
    $existing = Get-Content -LiteralPath $targetCfg -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($prop in $existing.PSObject.Properties) {
        $cfg[$prop.Name] = $prop.Value
    }
}
$cfg['bare_root'] = $resolvedBareRoot
if (-not $cfg.Contains('git_exe') -or [string]::IsNullOrWhiteSpace([string]$cfg['git_exe'])) {
    $cfg['git_exe'] = $GitExe
}
$json = $cfg | ConvertTo-Json -Depth 10
[IO.File]::WriteAllText($targetCfg, $json + [Environment]::NewLine, [Text.UTF8Encoding]::new($false))
Write-Output "INSTALLED: $targetGate (bare_root=$resolvedBareRoot)"
