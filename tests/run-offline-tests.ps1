[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$TmpRoot = Join-Path $RepoRoot '_tmp\tests'
$GuiPath = Join-Path $RepoRoot 'host\agy-gui.ps1'
$Failures = 0

function Remove-TestRoot {
    if (-not (Test-Path -LiteralPath $TmpRoot)) { return }
    $root = [IO.Path]::GetFullPath($TmpRoot)
    $parent = [IO.Path]::GetFullPath((Join-Path $RepoRoot '_tmp'))
    if (-not $root.StartsWith($parent + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to clean outside _tmp/tests: $root"
    }
    Get-ChildItem -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
        try { $_.Attributes = [IO.FileAttributes]::Normal } catch {}
    }
    [IO.Directory]::Delete($root, $true)
}

function Invoke-Native {
    param([Parameter(Mandatory)][string]$FilePath, [string[]]$Arguments = @(), [string]$WorkingDirectory = $RepoRoot)
    $oldErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $output = & $FilePath @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $oldErrorAction
    }
    if ($exitCode) {
        throw "$FilePath $($Arguments -join ' ') failed with exit $exitCode. $($output -join ' ')"
    }
    return @($output)
}

function Assert-Equal {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)]$Expected, [Parameter(Mandatory)]$Actual)
    if ($Expected -ne $Actual) { throw "$Name expected '$Expected' but got '$Actual'." }
    Write-Output "PASS $Name"
}

function Get-Sha256([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

function Get-RepoFiles {
    param([string]$Filter = '*')
    $skipDirs = @('_tmp', '.git', '_collab', '__pycache__')
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($RepoRoot)
    $results = [System.Collections.Generic.List[System.IO.FileInfo]]::new()
    while ($queue.Count -gt 0) {
        $dir = $queue.Dequeue()
        foreach ($sub in (Get-ChildItem -LiteralPath $dir -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($skipDirs -contains $sub.Name) { continue }
            $queue.Enqueue($sub.FullName)
        }
        foreach ($file in (Get-ChildItem -LiteralPath $dir -File -Filter $Filter -Force -ErrorAction SilentlyContinue)) {
            $results.Add($file)
        }
    }
    return $results
}

function Test-PowerShellAst {
    $files = Get-RepoFiles -Filter '*.ps1'
    foreach ($file in $files) {
        $tokens = $null
        $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors) | Out-Null
        if ($errors.Count) { throw "PowerShell AST errors in $($file.FullName): $($errors[0].Message)" }
    }
    Write-Output "PASS ps-ast count=$($files.Count)"
}

function Test-PowerShellBom {
    $files = Get-RepoFiles -Filter '*.ps1'
    foreach ($file in $files) {
        $text = [IO.File]::ReadAllText($file.FullName)
        if ($text -match '[^\x00-\x7F]') {
            $bytes = [IO.File]::ReadAllBytes($file.FullName)
            $hasBom = $bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191
            if (-not $hasBom) { throw "Chinese-content PowerShell file has no UTF-8 BOM: $($file.FullName)" }
        }
    }
    Write-Output 'PASS ps-bom'
}

function Test-BashScripts {
    $bashCandidates = @(
        (Join-Path ${env:ProgramFiles} 'Git\bin\bash.exe'),
        'D:\Git\bin\bash.exe'
    )
    $bash = $bashCandidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $bash) { throw 'Git Bash was not found.' }
    $files = @(
        Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'guest') -File -Filter *.sh
        Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'guest') -File | Where-Object { $_.Name -like 'relay-*' }
    )
    foreach ($file in $files) {
        Invoke-Native $bash @('-n', $file.FullName) | Out-Null
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        if ($bytes -contains 13) { throw "CRLF found in $($file.FullName)" }
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) { throw "UTF-8 BOM found in $($file.FullName)" }
    }
    Write-Output "PASS bash-n count=$($files.Count)"
}

function Test-Python {
    $candidates = @()
    $command = Get-Command python.exe -ErrorAction SilentlyContinue
    if ($command -and $command.Source -notmatch '\\WindowsApps\\') { $candidates += $command.Source }
    $candidates += @('D:\msys2\ucrt64\bin\python.exe', 'C:\Python312\python.exe', 'C:\Python311\python.exe')
    $python = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $python) { throw 'A runnable Python interpreter was not found.' }
    Invoke-Native $python @('-m', 'py_compile', (Join-Path $RepoRoot 'host\git-only-gate.py')) | Out-Null
    $cache = Join-Path $RepoRoot 'host\__pycache__'
    if (Test-Path -LiteralPath $cache) { [IO.Directory]::Delete($cache, $true) }
    Write-Output "PASS python-compile interpreter=$python"
}

function Test-Json {
    $files = @((Join-Path $RepoRoot 'config.example.json')) + @(
        (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'adapters') -File -Filter *.json).FullName
        (Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'schemas') -File -Filter *.json).FullName
    )
    foreach ($file in $files) { $null = [IO.File]::ReadAllText($file) | ConvertFrom-Json }
    Write-Output "PASS json count=$($files.Count)"
}

function Test-ConfigValidator {
    $script = Join-Path $RepoRoot 'host\validate-config.ps1'
    $output = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -ConfigPath (Join-Path $RepoRoot 'config.example.json') -AllowPlaceholders 2>&1
    if ($LASTEXITCODE) { throw "validate-config.ps1 failed: $($output -join ' ')" }
    if (($output -join "`n") -notmatch '^VALID ') { throw 'validate-config.ps1 did not emit VALID.' }
    Write-Output 'PASS config-validator'
}

function Test-Xaml {
    Add-Type -AssemblyName PresentationFramework
    $source = [IO.File]::ReadAllText($GuiPath)
    $xamlPattern = '(?ms)(?:\[xml\])?\s*\$(xaml|dx|px)\s*=\s*@''\r?\n(.*?)\r?\n''@'
    $blocks = [regex]::Matches($source, $xamlPattern)
    if ($blocks.Count -ne 3) { throw "Expected 3 XAML blocks, got $($blocks.Count)." }
    $number = 0
    foreach ($block in $blocks) {
        $number++
        $xml = [xml]$block.Groups[2].Value
        [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xml)) | Out-Null
    }
    Write-Output 'PASS xaml 3/3 OK'
}

function Test-SyncSshConfig {
    $target = Join-Path $TmpRoot 'ssh\config'
    $parent = Split-Path -Parent $target
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    [IO.File]::WriteAllText($target, "# operator content`r`n", [Text.UTF8Encoding]::new($false))
    $script = Join-Path $RepoRoot 'host\sync-ssh-config.ps1'
    $config = Join-Path $RepoRoot 'config.example.json'
    & $script -ConfigPath $config -TargetFile $target -DryRun | Out-Null
    & $script -ConfigPath $config -TargetFile $target
    $first = Get-Sha256 $target
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script -ConfigPath $config -TargetFile $target
    if ($LASTEXITCODE) { throw 'sync-ssh-config second run failed.' }
    $second = Get-Sha256 $target
    Assert-Equal 'sync-ssh-config-idempotent' $first $second
    if ((Get-Content -Raw $target) -notmatch '# operator content') { throw 'sync-ssh-config removed operator content.' }
}

function Test-OnboardDryRun {
    $source = Join-Path $TmpRoot 'onboard-source'
    New-Item -ItemType Directory -Force -Path $source | Out-Null
    Invoke-Native 'git.exe' @('init', '--quiet', '--initial-branch=main', $source) | Out-Null
    Invoke-Native 'git.exe' @('-C', $source, 'config', 'user.name', 'offline-test') | Out-Null
    Invoke-Native 'git.exe' @('-C', $source, 'config', 'user.email', 'offline@example.invalid') | Out-Null
    [IO.File]::WriteAllText((Join-Path $source 'seed.txt'), 'offline', [Text.UTF8Encoding]::new($false))
    Invoke-Native 'git.exe' @('-C', $source, 'add', 'seed.txt') | Out-Null
    Invoke-Native 'git.exe' @('-C', $source, 'commit', '--quiet', '-m', 'seed') | Out-Null
    $bareRoot = Join-Path $TmpRoot 'bare'
    $script = Join-Path $RepoRoot 'host\onboard-project.ps1'
    & $script -RepoPath $source -BareRoot $bareRoot -DryRun -SkipPush | Out-Null
    if (Test-Path -LiteralPath $bareRoot) { throw 'onboard-project DryRun created BareRoot.' }
    Write-Output 'PASS onboard-dry-run'
}

function Test-SecretScan {
    $patterns = @(
        'ya29\.[A-Za-z0-9._-]+', '1//[A-Za-z0-9._-]+', 'gh[pousr]_[A-Za-z0-9_]{20,}',
        'github_pat_[A-Za-z0-9_]{20,}', 'glpat-[A-Za-z0-9_-]{20,}', 'sk-ant-[A-Za-z0-9_-]{20,}',
        'sk-proj-[A-Za-z0-9_-]{20,}', 'AIza[0-9A-Za-z_-]{35}', 'AKIA[0-9A-Z]{16}',
        'xox[baprs]-[A-Za-z0-9-]{10,}', '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----',
        '(?i)Bearer\s+[A-Za-z0-9._\-+/=]{12,}',
        '(?i)eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}',
        '(?i)[a-z][a-z0-9+.-]*://[^/\s:@]+:[^/\s:@]+@'
    )
    $files = Get-RepoFiles
    foreach ($pattern in $patterns) {
        $hits = $files | Select-String -Pattern $pattern -ErrorAction SilentlyContinue
        if ($hits) { throw "PII/secret scan hit $pattern at $($hits[0].Path):$($hits[0].LineNumber)" }
    }
    Write-Output 'PASS pii-secret-scan hits=0'
}

$guiBefore = Get-Sha256 $GuiPath
try {
    Remove-TestRoot
    New-Item -ItemType Directory -Force -Path $TmpRoot | Out-Null
    Test-PowerShellAst
    Test-PowerShellBom
    Test-BashScripts
    Test-Python
    Test-Json
    Test-ConfigValidator
    Test-Xaml
    Test-SyncSshConfig
    Test-OnboardDryRun
    Test-SecretScan
    Assert-Equal 'agy-gui-unchanged' $guiBefore (Get-Sha256 $GuiPath)
    Write-Output 'OFFLINE_TESTS=PASS'
    exit 0
}
catch {
    Write-Error $_.Exception.Message
    Write-Output 'OFFLINE_TESTS=FAIL'
    exit 1
}
finally {
    Remove-TestRoot
    $cache = Join-Path $RepoRoot 'host\__pycache__'
    if (Test-Path -LiteralPath $cache) { [IO.Directory]::Delete($cache, $true) }
}
