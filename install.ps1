param([string]$InstallDir = '')

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $InstallDir) { $InstallDir = Join-Path $RepoRoot 'runtime' }

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null

# 1) Copy host scripts & guest relay tools
foreach ($f in @('vm-guard.ps1','agy-gui.ps1','fetch-quota.ps1','git-only-gate.ps1','git-only-gate.py','sync-ssh-config.ps1','setup-host-admin.ps1','setup-host-relay.ps1','install-git-gate.ps1','connect-vm-relay.ps1','connect-agent-gateway.ps1','set-runner-preset.ps1','build-icon.ps1','clone-vm.ps1','bootstrap-vm.ps1','build-template-cloudinit.ps1')) {
    Copy-Item -Path (Join-Path "$RepoRoot\host" $f) -Destination (Join-Path $InstallDir $f) -Force
}
New-Item -ItemType Directory -Force -Path (Join-Path $InstallDir 'guest') | Out-Null
Copy-Item -Path (Join-Path $RepoRoot 'guest\*') -Destination (Join-Path $InstallDir 'guest') -Force
if (Test-Path -LiteralPath (Join-Path $RepoRoot 'assets\agyguard-icon.png')) {
    New-Item -ItemType Directory -Force -Path (Join-Path $InstallDir 'assets') | Out-Null
    Copy-Item -Path (Join-Path $RepoRoot 'assets\agyguard-icon.png') -Destination (Join-Path $InstallDir 'assets\agyguard-icon.png') -Force
}
New-Item -ItemType Directory -Force -Path (Join-Path $InstallDir 'adapters') | Out-Null
Copy-Item -Path (Join-Path $RepoRoot 'adapters\*.json') -Destination (Join-Path $InstallDir 'adapters') -Force

# 2) Generate config.json if absent (auto-detect installed paths)
$cfgPath = Join-Path $InstallDir 'config.json'
if (-not (Test-Path $cfgPath)) {
    $cfg = Get-Content (Join-Path $RepoRoot 'config.example.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    $vmrunCandidates = @(
        "C:\Program Files (x86)\VMware\VMware Workstation\vmrun.exe",
        "C:\Program Files\VMware\VMware Workstation\vmrun.exe"
    )
    $foundVmrun = $vmrunCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($foundVmrun) { $cfg.vmrun_path = $foundVmrun }

    $gitCmd = Get-Command git.exe -ErrorAction SilentlyContinue
    if ($gitCmd) { $cfg.git_exe = $gitCmd.Source }

    $t3Cand = Join-Path $env:LOCALAPPDATA "Programs\t3code\T3 Code (Beta).exe"
    if (Test-Path $t3Cand) { $cfg.t3_exe = $t3Cand }

    [System.IO.File]::WriteAllText($cfgPath, ($cfg | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    Write-Host "Created config: $cfgPath (please review paths before first launch)" -ForegroundColor Green
}

# Populate the marked SSH alias block without touching user content outside it.
$syncScript = Join-Path $InstallDir 'sync-ssh-config.ps1'
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $syncScript -ConfigPath $cfgPath
if ($LASTEXITCODE -ne 0) { throw "SSH config synchronization failed with exit code $LASTEXITCODE" }

# 3) Generate dedicated SSH keypair (never committed)
$keyPath = Join-Path $InstallDir "id_ed25519_agyguard"
if (-not (Test-Path $keyPath)) {
    cmd /c "ssh-keygen -q -t ed25519 -N `"`" -C `"agyguard-host@local`" -f `"$keyPath`""
    if ($LASTEXITCODE -ne 0) { throw "ssh-keygen failed" }
    Write-Host "Generated keypair: $keyPath" -ForegroundColor Green
}

$relayKeyPath = Join-Path $InstallDir "id_ed25519_relay"
if (-not (Test-Path $relayKeyPath)) {
    cmd /c "ssh-keygen -q -t ed25519 -N `"`" -C `"agyguard-relay@local`" -f `"$relayKeyPath`""
    if ($LASTEXITCODE -ne 0) { throw "relay ssh-keygen failed" }
    Write-Host "Generated relay keypair: $relayKeyPath" -ForegroundColor Green
}

# 4) Compile askpass.exe & windowless AgyGuard.exe launcher
$csc = "C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $csc)) { throw "csc.exe not found (.NET Framework 4.x required)" }

$askpassOut = Join-Path $InstallDir "askpass.exe"
$askpassSrc = Join-Path $RepoRoot "host\askpass.cs"
& $csc /nologo /target:exe /optimize+ "/out:$askpassOut" "$askpassSrc"
if ($LASTEXITCODE -ne 0) { throw "askpass.exe compile failed" }

$launcherCs = Join-Path $InstallDir "AgyGuardLauncher.cs"
$launcherCode = @"
using System;
using System.Diagnostics;
class AgyGuardLauncher {
    [STAThread]
    static void Main() {
        var psi = new ProcessStartInfo {
            FileName = "powershell.exe",
            Arguments = "-STA -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"$(($InstallDir -replace '\\','\\'))\\agy-gui.ps1\"",
            UseShellExecute = false,
            CreateNoWindow = true
        };
        Process.Start(psi);
    }
}
"@
[System.IO.File]::WriteAllText($launcherCs, $launcherCode, (New-Object System.Text.UTF8Encoding($false)))
$icoPath = Join-Path $InstallDir "AgyGuard.ico"
$icoV2Path = Join-Path $InstallDir "AgyGuard-v2.ico"
$srcPng = Join-Path $InstallDir "assets\agyguard-icon.png"
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir "build-icon.ps1") -OutputPath $icoPath -SourcePng $srcPng
if ($LASTEXITCODE -ne 0) { throw "AgyGuard.ico generation failed" }
Copy-Item -LiteralPath $icoPath -Destination $icoV2Path -Force

$exePath = Join-Path $InstallDir "AgyGuard.exe"
& $csc /nologo /target:winexe /optimize+ "/win32icon:$icoV2Path" "/out:$exePath" "$launcherCs"
if ($LASTEXITCODE -ne 0) { throw "AgyGuard.exe compile failed" }
Remove-Item $launcherCs -Force -ErrorAction SilentlyContinue

# 5) Create Desktop shortcut (update user Desktop + Public Desktop if present, versioned icon filename busts Windows Explorer icon cache)
$ws = New-Object -ComObject WScript.Shell
$desktopTargets = @((Join-Path ([Environment]::GetFolderPath("Desktop")) "AgyGuard.lnk"))
$publicDesktop = [Environment]::GetFolderPath("CommonDesktopDirectory")
if ($publicDesktop -and (Test-Path -LiteralPath $publicDesktop -PathType Container)) {
    $desktopTargets += (Join-Path $publicDesktop "AgyGuard.lnk")
}
foreach ($lnkPath in ($desktopTargets | Select-Object -Unique)) {
    $sc = $ws.CreateShortcut($lnkPath)
    $sc.TargetPath = $exePath
    $sc.WorkingDirectory = $InstallDir
    $sc.IconLocation = "$icoV2Path,0"
    $sc.Description = "AgyGuard Multi-Agent Isolated Workspace Console"
    $sc.Save()
}

# Notify Windows Shell to refresh desktop/taskbar icon immediately
try {
    Add-Type -Namespace AgyShell -Name Native -MemberDefinition '[System.Runtime.InteropServices.DllImport("shell32.dll")] public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);' -ErrorAction SilentlyContinue
    [AgyShell.Native]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)
} catch {}
try { & "$env:SystemRoot\System32\ie4uinit.exe" -show 2>$null | Out-Null } catch {}

Write-Host ""
Write-Host "=== AgyGuard Installed ===" -ForegroundColor Cyan
Write-Host "  Config  : $cfgPath"
Write-Host "  Launcher: $exePath"
Write-Host "  Shortcut: $lnkPath"
Write-Host "  Next    : Review config.json, then run setup-host-admin.ps1 as Administrator (one time)."
