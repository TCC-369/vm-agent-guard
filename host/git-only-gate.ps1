# Restricted SSH forced-command gate for Git relay repositories.
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ConfigFile = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path $PSScriptRoot 'config.json')) { Join-Path $PSScriptRoot 'config.json' } elseif (Test-Path (Join-Path $Root 'config.json')) { Join-Path $Root 'config.json' } else { throw 'Missing config.json.' }
$cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
$GitExe = if ($cfg.git_exe) { [string]$cfg.git_exe } else { 'git.exe' }
$OrigCmd = [string]$env:SSH_ORIGINAL_COMMAND

function Get-ConfigValue {
    param([string]$Name)
    if ($cfg.$Name) { return [string]$cfg.$Name }
    if ($cfg.relay -and $cfg.relay.$Name) { return [string]$cfg.relay.$Name }
    return ''
}
function Normalize-PathText([string]$Value) {
    return (($Value -replace '\\', '/') -replace '/+', '/').TrimEnd('/')
}
if ([string]::IsNullOrWhiteSpace($OrigCmd)) {
    [Console]::Error.WriteLine('DENIED: interactive shell disabled on relay key.')
    exit 1
}
$bareRoot = Get-ConfigValue 'bare_root'
$legacyRepo = Get-ConfigValue 'bare_repo'
$verb = $null
$repoPath = $null
if ($bareRoot) {
    $rootText = Normalize-PathText $bareRoot
    $rootPattern = [regex]::Escape($rootText)
    $pattern = '^git-(upload-pack|receive-pack)\s+["'']?/?' + $rootPattern + '/([a-zA-Z0-9_-]+)\.git["'']?$'
    $match = [regex]::Match($OrigCmd, $pattern)
    if (-not $match.Success) {
        [Console]::Error.WriteLine('DENIED: command or repository path is not allowed.')
        exit 1
    }
    $verb = $match.Groups[1].Value
    $repoPath = Join-Path $bareRoot ($match.Groups[2].Value + '.git')
} else {
    $allowRepo = Normalize-PathText $legacyRepo
    $legacyPattern = [regex]::Escape($allowRepo)
    $pattern = '^git-(upload-pack|receive-pack)\s+["'']?/?' + $legacyPattern + '["'']?$'
    $match = [regex]::Match($OrigCmd, $pattern)
    if (-not $match.Success) {
        [Console]::Error.WriteLine('DENIED: command or repository path is not allowed.')
        exit 1
    }
    $verb = $match.Groups[1].Value
    $repoPath = $legacyRepo
}
if (-not (Test-Path -LiteralPath (Join-Path $repoPath 'HEAD') -PathType Leaf)) {
    [Console]::Error.WriteLine('DENIED: repository does not exist.')
    exit 1
}
$env:GIT_LFS_SKIP_SMUDGE = '1'
$subCmd = if ($verb -eq 'upload-pack') { 'upload-pack' } else { 'receive-pack' }
$psi = [Diagnostics.ProcessStartInfo]::new()
$psi.FileName = $GitExe
$psi.Arguments = "$subCmd `"$repoPath`""
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $false
$psi.RedirectStandardOutput = $false
$psi.RedirectStandardError = $false
$proc = [Diagnostics.Process]::Start($psi)
$proc.WaitForExit()
exit $proc.ExitCode
