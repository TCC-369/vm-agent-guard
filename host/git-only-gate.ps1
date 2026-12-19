# Restricted SSH forced-command gate for bare Git relay only.
# Install via C:\ProgramData\ssh\administrators_authorized_keys:
#   restrict,command="powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:/ProgramData/AgyGuard/git-only-gate.ps1" ssh-ed25519 ...

$ErrorActionPreference = "Stop"
$Root = Split-Path -Parent $PSScriptRoot
$ConfigFile = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path $PSScriptRoot 'config.json')) { Join-Path $PSScriptRoot 'config.json' } elseif (Test-Path (Join-Path $Root 'config.json')) { Join-Path $Root 'config.json' } else { throw 'Missing config.json.' }
$cfg = Get-Content $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json

$GitExe   = [string]$cfg.git_exe
$BareRepo = ([string]$cfg.bare_repo).Replace("\", "/")
$OrigCmd  = [string]$env:SSH_ORIGINAL_COMMAND

if (-not $OrigCmd) {
    [Console]::Error.WriteLine("DENIED: interactive shell disabled on relay key.")
    exit 1
}

if ($OrigCmd -notmatch "^(git-upload-pack|git-receive-pack)\s+'?([^']+)'?$") {
    [Console]::Error.WriteLine("DENIED: only git-upload-pack / git-receive-pack permitted.")
    exit 1
}

$verb = $Matches[1]
$reqRepo = ($Matches[2] -replace "\\", "/").TrimEnd("/")
$allowRepo = $BareRepo.TrimEnd("/")

if ($reqRepo -ine $allowRepo) {
    [Console]::Error.WriteLine("DENIED: repository path mismatch ($reqRepo).")
    exit 1
}

$env:GIT_LFS_SKIP_SMUDGE = "1"
$subCmd = if ($verb -eq "git-upload-pack") { "upload-pack" } else { "receive-pack" }

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $GitExe
$psi.Arguments = "$subCmd `"$BareRepo`""
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true

$proc = [System.Diagnostics.Process]::Start($psi)

# Binary-safe pipe forwarding on main thread (safe for Windows PowerShell 5.1)
$inStream  = [Console]::OpenStandardInput()
$outStream = [Console]::OpenStandardOutput()
$errStream = [Console]::OpenStandardError()

$tOut = $proc.StandardOutput.BaseStream.CopyToAsync($outStream)
$tErr = $proc.StandardError.BaseStream.CopyToAsync($errStream)
try {
    $inStream.CopyTo($proc.StandardInput.BaseStream)
    $proc.StandardInput.BaseStream.Flush()
} catch {}
try { $proc.StandardInput.Close() } catch {}

$proc.WaitForExit()
[System.Threading.Tasks.Task]::WaitAll(@($tOut, $tErr), 5000) | Out-Null
exit $proc.ExitCode
