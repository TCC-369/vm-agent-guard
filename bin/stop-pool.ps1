[CmdletBinding()]
param([Parameter(Mandatory)][string]$Repo)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$RepoRoot = Join-Path $Root $Repo
$LogDir = Join-Path $RepoRoot 'logs'
$PoolPath = Join-Path $RepoRoot 'pool.json'
$GitExe = 'git.exe'
$BarePath = ''
if (Test-Path -LiteralPath $PoolPath -PathType Leaf) {
    $pool = Get-Content -LiteralPath $PoolPath -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($pool.git_exe) { $GitExe = [string]$pool.git_exe }
    if ($pool.bare_root) { $BarePath = Join-Path ([string]$pool.bare_root) "$Repo.git" }
}

function Publish-Stopped([int]$SlotNumber) {
    if (-not $BarePath -or -not (Test-Path -LiteralPath (Join-Path $BarePath 'HEAD') -PathType Leaf)) { return }
    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $payload = "SLOT-$SlotNumber STATUS: STOPPED | $stamp`n---`nStopped by stop-pool.ps1`n"
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $GitExe
    $psi.Arguments = "--git-dir `"$BarePath`" hash-object -w --stdin"
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $b = [Text.Encoding]::UTF8.GetBytes($payload)
    $p.StandardInput.BaseStream.Write($b, 0, $b.Length)
    $p.StandardInput.BaseStream.Flush(); $p.StandardInput.BaseStream.Close()
    $blob = $p.StandardOutput.ReadToEnd().Trim(); $null = $p.StandardError.ReadToEnd(); $p.WaitForExit()
    if ($p.ExitCode -ne 0 -or -not $blob) { return }
    $treeInput = "100644 blob $blob`tstatus.txt`n"
    $treePsi = [Diagnostics.ProcessStartInfo]::new()
    $treePsi.FileName = $GitExe
    $treePsi.Arguments = "--git-dir `"$BarePath`" mktree"
    $treePsi.UseShellExecute = $false; $treePsi.CreateNoWindow = $true
    $treePsi.RedirectStandardInput = $true; $treePsi.RedirectStandardOutput = $true; $treePsi.RedirectStandardError = $true
    $treeProc = [Diagnostics.Process]::Start($treePsi)
    $treeBytes = [Text.Encoding]::UTF8.GetBytes($treeInput)
    $treeProc.StandardInput.BaseStream.Write($treeBytes, 0, $treeBytes.Length)
    $treeProc.StandardInput.BaseStream.Close()
    $tree = $treeProc.StandardOutput.ReadToEnd().Trim(); $null = $treeProc.StandardError.ReadToEnd(); $treeProc.WaitForExit()
    if ($treeProc.ExitCode -ne 0 -or -not $tree) { return }
    $commitInput = "relay-status slot-$SlotNumber STOPPED $stamp`n"
    $commitPsi = [Diagnostics.ProcessStartInfo]::new()
    $commitPsi.FileName = $GitExe
    $commitPsi.Arguments = "--git-dir `"$BarePath`" commit-tree $tree"
    $commitPsi.UseShellExecute = $false; $commitPsi.CreateNoWindow = $true
    $commitPsi.RedirectStandardInput = $true; $commitPsi.RedirectStandardOutput = $true; $commitPsi.RedirectStandardError = $true
    $commitProc = [Diagnostics.Process]::Start($commitPsi)
    $commitBytes = [Text.Encoding]::UTF8.GetBytes($commitInput)
    $commitProc.StandardInput.BaseStream.Write($commitBytes, 0, $commitBytes.Length)
    $commitProc.StandardInput.BaseStream.Close()
    $commit = $commitProc.StandardOutput.ReadToEnd().Trim(); $null = $commitProc.StandardError.ReadToEnd(); $commitProc.WaitForExit()
    if ($commitProc.ExitCode -ne 0 -or -not $commit) { return }
    & $GitExe --git-dir $BarePath update-ref "refs/heads/relay-status/slot-$SlotNumber" $commit | Out-Null
}

foreach ($pidFile in (Get-ChildItem -LiteralPath $LogDir -Filter 'worker-*.pid' -File -ErrorAction SilentlyContinue)) {
    $pidValue = 0
    [int]::TryParse((Get-Content -LiteralPath $pidFile.FullName -Raw -ErrorAction SilentlyContinue), [ref]$pidValue) | Out-Null
    if ($pidValue -gt 0) {
        $proc = Get-Process -Id $pidValue -ErrorAction SilentlyContinue
        if ($proc -and $proc.ProcessName -match 'powershell|pwsh') {
            Stop-Process -Id $pidValue -Force -ErrorAction SilentlyContinue
            for ($wait = 0; $wait -lt 20; $wait++) {
                if (-not (Get-Process -Id $pidValue -ErrorAction SilentlyContinue)) { break }
                Start-Sleep -Milliseconds 100
            }
        }
    }
    Remove-Item -LiteralPath $pidFile.FullName -Force -ErrorAction SilentlyContinue
    $m = [regex]::Match($pidFile.BaseName, '^worker-([1-9][0-9]*)$')
    if ($m.Success) { Publish-Stopped ([int]$m.Groups[1].Value) }
}
