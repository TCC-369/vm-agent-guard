param(
    [Parameter(Mandatory)][ValidateRange(1,256)] [int]$Slot,
    [ValidateRange(0,262144)][int]$MemoryMB = 0,
    [ValidateRange(0,128)][int]$CpuCount = 0
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$configCandidates = @(
    $env:AGYGUARD_CONFIG,
    'C:\ProgramData\AgyGuard\config.json',
    (Join-Path $Root 'config.json')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
$ConfigPath = $configCandidates | Select-Object -First 1
if (-not $ConfigPath) { throw 'Missing config.json.' }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

$slotOv = if ($cfg.slots_override -and $cfg.slots_override.PSObject.Properties["$Slot"]) { $cfg.slots_override."$Slot" } else { $null }
if ($MemoryMB -le 0) {
    if ($slotOv -and $slotOv.memory_mb) { $MemoryMB = [int]$slotOv.memory_mb }
    elseif ($cfg.vm_memory_mb) { $MemoryMB = [int]$cfg.vm_memory_mb }
    else { $MemoryMB = 4096 }
}
if ($CpuCount -le 0) {
    if ($slotOv -and $slotOv.cpu_count) { $CpuCount = [int]$slotOv.cpu_count }
    elseif ($cfg.vm_cpu_count) { $CpuCount = [int]$cfg.vm_cpu_count }
    else { $CpuCount = 4 }
}
if ($MemoryMB -lt 1024 -or $MemoryMB -gt 262144) {
    throw "MemoryMB must be between 1024 and 262144 (got $MemoryMB)."
}
if ($CpuCount -lt 1 -or $CpuCount -gt 128) {
    throw "CpuCount must be between 1 and 128 (got $CpuCount)."
}

$VmRoot      = [string]$cfg.vm_root
$Vmrun       = [string]$cfg.vmrun_path
$TemplateVmx = [string]$cfg.template_vmx
$TargetDir   = Join-Path $VmRoot "slot-$Slot"
$TargetVmx   = Join-Path $TargetDir "slot-$Slot.vmx"

if (-not (Test-Path $TemplateVmx)) { throw "Template VMX not found: $TemplateVmx" }
if (Test-Path $TargetVmx) { throw "Slot $Slot already exists: $TargetVmx" }

$running = @((& $Vmrun list 2>$null) | Select-Object -Skip 1 | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
if ($running | Where-Object { $_ -ieq $TemplateVmx }) {
    throw "Template VM must be powered off before cloning."
}

New-Item -ItemType Directory -Force -Path $TargetDir | Out-Null
Write-Host "Cloning agy-vm-$Slot from template..." -ForegroundColor Cyan
& $Vmrun -T ws clone $TemplateVmx $TargetVmx full -cloneName="slot-$Slot"
if ($LASTEXITCODE -ne 0) { throw "vmrun clone failed (exit $LASTEXITCODE)" }

# Apply anti-freeze + persistent HGFS + unique UUID flags
$lines = Get-Content -Path $TargetVmx -Encoding ASCII
$overrides = [ordered]@{
    'memsize'                       = "$MemoryMB"
    'numvcpus'                      = "$CpuCount"
    'uuid.action'                   = 'create'
    'mks.enable3d'                  = 'FALSE'
    'mks.enableDX12Renderer'        = 'FALSE'
    'mks.enableDX12Presentation'    = 'FALSE'
    'mainMem.useNamedFile'          = 'FALSE'
    'isolation.tools.hgfs.disable'  = 'FALSE'
    'sharedFolder.option'           = 'alwaysEnabled'
}
foreach ($k in $overrides.Keys) {
    $lines = @($lines | Where-Object { $_ -notmatch "^\s*$([regex]::Escape($k))\s*=" })
    $lines += "$k = `"$($overrides[$k])`""
}
Set-Content -Path $TargetVmx -Value $lines -Encoding ASCII
Write-Host "Slot $Slot ready: $TargetVmx" -ForegroundColor Green
