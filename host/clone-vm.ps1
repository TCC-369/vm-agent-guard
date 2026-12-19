param(
    [Parameter(Mandatory)][ValidateRange(1,5)] [int]$Slot,
    [int]$MemoryMB = 4096,
    [int]$CpuCount = 4
)

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$ConfigPath = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path (Split-Path $Root) 'config.json')) { Join-Path (Split-Path $Root) 'config.json' } else { Join-Path $Root 'config.json' }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json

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
