[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Repo,
    [Parameter(Mandatory)][int[]]$Slots
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$WorkerScript = Join-Path $Root 'bin\host-codex-worker.ps1'
if (-not (Test-Path -LiteralPath $WorkerScript -PathType Leaf)) {
    throw "Missing worker script: $WorkerScript"
}
foreach ($slot in ($Slots | Sort-Object -Unique)) {
    if ($slot -lt 1) { throw 'Slots must be positive integers.' }
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$WorkerScript`" -Repo `"$Repo`" -Slot $slot"
    Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden | Out-Null
}
