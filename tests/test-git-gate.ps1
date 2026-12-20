[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$TestRoot = Join-Path $RepoRoot '_tmp\gate-test'
$RunRoot = Join-Path $TestRoot 'current'
$GatePs1 = Join-Path $RepoRoot 'host\git-only-gate.ps1'
$GatePy = Join-Path $RepoRoot 'host\git-only-gate.py'
$Git = (Get-Command git.exe -ErrorAction Stop).Source

function Quote-NativeArgument([string]$Value) {
    if ($Value -notmatch '[\s"]') { return $Value }
    return '"' + ($Value -replace '(\\*)"', '$1$1\"') + '"'
}
function Invoke-GitText([string]$Arguments, [string]$WorkingDirectory = '') {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Git
    $psi.Arguments = $Arguments
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEnd()
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) { throw ('git failed: ' + $Arguments + [Environment]::NewLine + $err) }
    return $out
}
function Invoke-GitBinary([string]$Arguments) {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Git
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $ms = [IO.MemoryStream]::new()
    $copy = $p.StandardOutput.BaseStream.CopyToAsync($ms)
    $err = $p.StandardError.ReadToEnd()
    if (-not $p.WaitForExit(30000)) { try { $p.Kill() } catch {}; throw 'git binary command timeout' }
    $null = $copy.GetAwaiter().GetResult()
    if ($p.ExitCode -ne 0) { throw ('git binary command failed: ' + $Arguments + [Environment]::NewLine + $err) }
    return $ms.ToArray()
}
function Pkt-Line([string]$Text) {
    $payload = [Text.Encoding]::UTF8.GetBytes($Text)
    $length = $payload.Length + 4
    $header = [Text.Encoding]::ASCII.GetBytes(('{0:x4}' -f $length))
    return [byte[]]($header + $payload)
}
function Join-Bytes([object[]]$Parts) {
    $ms = [IO.MemoryStream]::new()
    foreach ($part in $Parts) {
        if ($null -eq $part) { continue }
        $bytes = [byte[]]$part
        if ($bytes.Length -gt 0) { $ms.Write($bytes, 0, $bytes.Length) }
    }
    return $ms.ToArray()
}
function Start-Gate([string]$Implementation, [string]$ConfigFile, [string]$Command, [byte[]]$InputBytes) {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    if ($Implementation -eq 'ps1') {
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $GatePs1 + '"'
    } else {
        $psi.FileName = $script:PythonPath
        $psi.Arguments = '"' + $GatePy + '"'
    }
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.EnvironmentVariables['AGYGUARD_CONFIG'] = $ConfigFile
    $psi.EnvironmentVariables['SSH_ORIGINAL_COMMAND'] = $Command
    $psi.EnvironmentVariables['GIT_TERMINAL_PROMPT'] = '0'
    $p = [Diagnostics.Process]::Start($psi)
    $out = [IO.MemoryStream]::new()
    $err = [IO.MemoryStream]::new()
    $outTask = $p.StandardOutput.BaseStream.CopyToAsync($out)
    $errTask = $p.StandardError.BaseStream.CopyToAsync($err)
    if ($InputBytes -and $InputBytes.Length -gt 0) {
        $p.StandardInput.BaseStream.Write($InputBytes, 0, $InputBytes.Length)
    }
    $p.StandardInput.BaseStream.Flush()
    $p.StandardInput.BaseStream.Close()
    if (-not $p.WaitForExit(60000)) {
        try { $p.Kill() } catch {}
        throw "$Implementation gate timed out for $Command"
    }
    $null = $outTask.GetAwaiter().GetResult()
    $null = $errTask.GetAwaiter().GetResult()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output = $out.ToArray()
        Error = [Text.Encoding]::UTF8.GetString($err.ToArray())
    }
}
function Extract-SidebandPack([byte[]]$Bytes) {
    $ms = [IO.MemoryStream]::new()
    $offset = 0
    while ($offset + 4 -le $Bytes.Length) {
        $header = [Text.Encoding]::ASCII.GetString($Bytes, $offset, 4)
        $length = 0
        if (-not [int]::TryParse($header, [Globalization.NumberStyles]::HexNumber, [Globalization.CultureInfo]::InvariantCulture, [ref]$length)) { break }
        if ($length -eq 0) { $offset += 4; continue }
        if ($length -lt 5 -or $offset + $length -gt $Bytes.Length) { break }
        if ($Bytes[$offset + 4] -eq 1) {
            $payloadLength = $length - 5
            if ($payloadLength -gt 0) { $ms.Write($Bytes, $offset + 5, $payloadLength) }
        }
        $offset += $length
    }
    return $ms.ToArray()
}
function Test-Case([string]$Name, [bool]$Condition, [string]$Detail) {
    if ($Condition) {
        Write-Output "PASS $Name $Detail"
    } else {
        $script:Failures++
        Write-Output "FAIL $Name $Detail"
    }
}
function Sha256-Hex([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $sha.Dispose() }
}

$script:Failures = 0
$pythonCandidates = @()
$pythonCommand = Get-Command python.exe -ErrorAction SilentlyContinue
if ($pythonCommand -and $pythonCommand.Source -notmatch '\\WindowsApps\\') { $pythonCandidates += $pythonCommand.Source }
$pythonCandidates += @('D:\msys2\ucrt64\bin\python.exe', 'C:\Python312\python.exe', 'C:\Python311\python.exe')
$script:PythonPath = $pythonCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:PythonPath) { throw 'A runnable Python interpreter is required for the dual gate test.' }

if (Test-Path -LiteralPath $RunRoot) {
    $resolvedRun = [IO.Path]::GetFullPath($RunRoot)
    $resolvedParent = [IO.Path]::GetFullPath($TestRoot)
    if (-not $resolvedRun.StartsWith($resolvedParent + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) { throw 'Refusing to clean outside gate-test.' }
    Get-ChildItem -LiteralPath $resolvedRun -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.Attributes = [IO.FileAttributes]::Normal } catch {}
    }
    try { (Get-Item -LiteralPath $resolvedRun -Force).Attributes = [IO.FileAttributes]::Normal } catch {}
    [IO.Directory]::Delete($resolvedRun, $true)
}
New-Item -ItemType Directory -Force -Path $RunRoot | Out-Null

$source = Join-Path $RunRoot 'source'
New-Item -ItemType Directory -Force -Path $source | Out-Null
$null = Invoke-GitText ('init --quiet ' + (Quote-NativeArgument $source))
$null = Invoke-GitText ('-C ' + (Quote-NativeArgument $source) + ' config user.email gate-test.invalid')
$null = Invoke-GitText ('-C ' + (Quote-NativeArgument $source) + ' config user.name gate-test')
$blobBytes = New-Object byte[] 16384
for ($i = 0; $i -lt $blobBytes.Length; $i++) { $blobBytes[$i] = [byte](($i * 73 + 19) % 256) }
[IO.File]::WriteAllBytes((Join-Path $source 'binary.bin'), $blobBytes)
$expectedSha256 = Sha256-Hex $blobBytes
$null = Invoke-GitText ('-C ' + (Quote-NativeArgument $source) + ' add binary.bin')
$null = Invoke-GitText ('-C ' + (Quote-NativeArgument $source) + ' commit --quiet -m binary-seed')
$commit = (Invoke-GitText ('-C ' + (Quote-NativeArgument $source) + ' rev-parse HEAD')).Trim()
$blobId = (Invoke-GitText ('-C ' + (Quote-NativeArgument $source) + ' hash-object binary.bin')).Trim()

$packPsi = [Diagnostics.ProcessStartInfo]::new()
$packPsi.FileName = $Git
$packPsi.Arguments = '-C ' + (Quote-NativeArgument $source) + ' pack-objects --stdout --revs'
$packPsi.UseShellExecute = $false
$packPsi.CreateNoWindow = $true
$packPsi.RedirectStandardInput = $true
$packPsi.RedirectStandardOutput = $true
$packPsi.RedirectStandardError = $true
$packProc = [Diagnostics.Process]::Start($packPsi)
$packMs = [IO.MemoryStream]::new()
$packErrMs = [IO.MemoryStream]::new()
$packCopy = $packProc.StandardOutput.BaseStream.CopyToAsync($packMs)
$packErrCopy = $packProc.StandardError.BaseStream.CopyToAsync($packErrMs)
$commitLine = [Text.Encoding]::ASCII.GetBytes($commit + [char]10)
$packProc.StandardInput.BaseStream.Write($commitLine, 0, $commitLine.Length)
$packProc.StandardInput.BaseStream.Flush()
$packProc.StandardInput.BaseStream.Close()
if (-not $packProc.WaitForExit(30000)) { try { $packProc.Kill() } catch {}; throw 'pack-objects timeout' }
$null = $packCopy.GetAwaiter().GetResult()
$null = $packErrCopy.GetAwaiter().GetResult()
$packBytes = $packMs.ToArray()
$packErr = [Text.Encoding]::UTF8.GetString($packErrMs.ToArray())
if ($packProc.ExitCode -ne 0 -or $packBytes.Length -eq 0) { throw "pack-objects did not produce a pack (exit=$($packProc.ExitCode), bytes=$($packBytes.Length), err=$packErr)" }

$implementations = @('ps1', 'python')
foreach ($implementation in $implementations) {
    $implRoot = Join-Path $RunRoot $implementation
    $bare = Join-Path $implRoot 'bare.git'
    New-Item -ItemType Directory -Force -Path $implRoot | Out-Null
    $null = Invoke-GitText ('init --bare --quiet ' + (Quote-NativeArgument $bare))
    $configFile = Join-Path $implRoot 'config.json'
    $config = [ordered]@{ git_exe = $Git; bare_repo = $bare.Replace('\', '/') }
    [IO.File]::WriteAllText($configFile, ($config | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
    $bareText = $bare.Replace('\', '/')
    $denyCases = @(
        @{ Name = 'interactive-shell-denied'; Command = ''; Expected = 1 },
        @{ Name = 'wrong-repo-denied'; Command = "git-upload-pack '$bareText.wrong'"; Expected = 1 },
        @{ Name = 'rm-rf-denied'; Command = 'rm -rf /'; Expected = 1 }
    )
    foreach ($case in $denyCases) {
        $result = Start-Gate $implementation $configFile $case.Command ([byte[]]@())
        Test-Case "$implementation-$($case.Name)" ($result.ExitCode -eq $case.Expected) "exit=$($result.ExitCode)"
    }

    $receiveLine = ('0' * 40) + ' ' + $commit + ' refs/heads/main' + [char]0 + ' report-status side-band-64k' + [char]10
    $receiveInput = Join-Bytes @(
        (Pkt-Line $receiveLine),
        [Text.Encoding]::ASCII.GetBytes('0000'),
        $packBytes
    )
    $receive = Start-Gate $implementation $configFile ("git-receive-pack '$bareText'") $receiveInput
    Test-Case "$implementation-valid-receive-pack" ($receive.ExitCode -eq 0) "exit=$($receive.ExitCode)"
    $received = Invoke-GitBinary ('--git-dir ' + (Quote-NativeArgument $bare) + ' cat-file blob ' + $blobId)
    $receivedSha = Sha256-Hex $received
    Test-Case "$implementation-receive-binary-sha256" ($receivedSha -eq $expectedSha256) "sha256=$receivedSha"

    $uploadInput = Join-Bytes @(
        (Pkt-Line ('want ' + $commit + ' multi_ack_detailed side-band-64k ofs-delta' + [char]10)),
        [Text.Encoding]::ASCII.GetBytes('0000'),
        (Pkt-Line ('done' + [char]10))
    )
    $upload = Start-Gate $implementation $configFile ("git-upload-pack '$bareText'") $uploadInput
    Test-Case "$implementation-valid-upload-pack" ($upload.ExitCode -eq 0) "exit=$($upload.ExitCode)"
    $uploadPack = Extract-SidebandPack $upload.Output
    $uploadRepo = Join-Path $implRoot 'upload-repo'
    $null = Invoke-GitText ('init --quiet ' + (Quote-NativeArgument $uploadRepo))
    $indexPsi = [Diagnostics.ProcessStartInfo]::new()
    $indexPsi.FileName = $Git
    $indexPsi.Arguments = '-C ' + (Quote-NativeArgument $uploadRepo) + ' index-pack --stdin --fix-thin --keep=gate-test'
    $indexPsi.UseShellExecute = $false
    $indexPsi.CreateNoWindow = $true
    $indexPsi.RedirectStandardInput = $true
    $indexPsi.RedirectStandardOutput = $true
    $indexPsi.RedirectStandardError = $true
    $indexProc = [Diagnostics.Process]::Start($indexPsi)
    $indexProc.StandardInput.BaseStream.Write($uploadPack, 0, $uploadPack.Length)
    $indexProc.StandardInput.BaseStream.Flush()
    $indexProc.StandardInput.BaseStream.Close()
    $indexErr = $indexProc.StandardError.ReadToEnd()
    $indexProc.WaitForExit()
    Test-Case "$implementation-upload-pack-index" ($indexProc.ExitCode -eq 0 -and $uploadPack.Length -gt 0) "exit=$($indexProc.ExitCode) pack_bytes=$($uploadPack.Length)"
    if ($indexProc.ExitCode -eq 0) {
        $uploaded = Invoke-GitBinary ('--git-dir ' + (Quote-NativeArgument (Join-Path $uploadRepo '.git')) + ' cat-file blob ' + $blobId)
        $uploadedSha = Sha256-Hex $uploaded
        Test-Case "$implementation-upload-binary-sha256" ($uploadedSha -eq $expectedSha256) "sha256=$uploadedSha"
    }
}

# Multi-repository bare_root mode keeps the same binary gate for every repo name.
$multiRoot = Join-Path $RunRoot 'multi'
$multiBareRoot = Join-Path $multiRoot 'bare'
New-Item -ItemType Directory -Force -Path $multiBareRoot | Out-Null
foreach ($repoName in @('amalgam', 'vm-agent-guard', 'demo_1-a')) {
    $repoPath = Join-Path $multiBareRoot "$repoName.git"
    $null = Invoke-GitText ('init --bare --quiet ' + (Quote-NativeArgument $repoPath))
    $null = Invoke-GitText ('--git-dir ' + (Quote-NativeArgument $repoPath) + ' fetch --quiet ' + (Quote-NativeArgument $source) + ' ' + $commit + ':refs/heads/main')
}
$multiConfigFile = Join-Path $multiRoot 'config.json'
$multiConfig = [ordered]@{ git_exe = $Git; bare_root = $multiBareRoot.Replace('\', '/') }
[IO.File]::WriteAllText($multiConfigFile, ($multiConfig | ConvertTo-Json), [Text.UTF8Encoding]::new($false))
$multiBareText = $multiBareRoot.Replace('\', '/')
foreach ($implementation in $implementations) {
    foreach ($repoName in @('amalgam', 'vm-agent-guard', 'demo_1-a')) {
        $allowed = Start-Gate $implementation $multiConfigFile "git-upload-pack '$multiBareText/$repoName.git'" $uploadInput
        Test-Case "${implementation}-multi-$repoName-allowed" ($allowed.ExitCode -eq 0) "exit=$($allowed.ExitCode)"
    }
    foreach ($deniedCommand in @(
        "git-upload-pack '$multiBareText/../escape.git'",
        "git-upload-pack '$multiBareText/sub/a.git'",
        "git-upload-pack '$multiBareText/amalgam.git' extra",
        'rm -rf /'
    )) {
        $denied = Start-Gate $implementation $multiConfigFile $deniedCommand ([byte[]]@())
        Test-Case "$implementation-multi-denied-$($deniedCommand.GetHashCode())" ($denied.ExitCode -eq 1) "exit=$($denied.ExitCode)"
    }
}

Write-Output "EXPECTED_BINARY_SHA256=$expectedSha256"
Write-Output "EXPECTED_GIT_BLOB=$blobId"
Write-Output "GATE_TEST_FAILURES=$script:Failures"
if ($script:Failures -gt 0) { exit 1 }
exit 0
