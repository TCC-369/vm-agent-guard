[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$RepoPath,
    [string]$ProjectName,
    [Parameter(Mandatory)][string]$BareRoot,
    [string]$RemoteName = 'local-relay',
    [string]$Branch,
    [switch]$SkipPush,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $PSScriptRoot
$templateRoot = Join-Path $scriptRoot 'templates\.relay'
$oldSmudge = $env:GIT_LFS_SKIP_SMUDGE
$oldEncoding = [Console]::OutputEncoding

function Invoke-RepoGit {
    param([Parameter(Mandatory)][string[]]$Arguments)
    $output = & git --no-optional-locks -C $script:repo @Arguments 2>&1
    if ($LASTEXITCODE) {
        throw "git $($Arguments -join ' ') failed with exit $LASTEXITCODE. $($output -join ' ')"
    }
    return $output
}

function Convert-ToComparablePath {
    param([Parameter(Mandatory)][string]$Path)
    return $Path.Replace('/', '\').TrimEnd('\').ToLowerInvariant()
}

try {
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $env:GIT_LFS_SKIP_SMUDGE = '1'

    $repoItem = Get-Item -LiteralPath $RepoPath -ErrorAction Stop
    $script:repo = [IO.Path]::GetFullPath($repoItem.FullName)
    $script:repo = [IO.Path]::GetFullPath((Invoke-RepoGit -Arguments @('rev-parse', '--show-toplevel')))

    if ([string]::IsNullOrWhiteSpace($ProjectName)) {
        $ProjectName = Split-Path -Leaf $script:repo
    }
    if ($ProjectName -match '[/\\:]|^\.\.?$') {
        throw 'ProjectName must be a single directory name.'
    }

    $bareRootPath = $null
    if (Test-Path -LiteralPath $BareRoot) {
        $bareRootPath = [IO.Path]::GetFullPath((Get-Item -LiteralPath $BareRoot).FullName)
    }
    else {
        $bareRootPath = [IO.Path]::GetFullPath($BareRoot)
    }
    $bare = Join-Path $bareRootPath "$ProjectName.git"
    if ((Convert-ToComparablePath $bare).StartsWith((Convert-ToComparablePath $script:repo) + '\', [StringComparison]::Ordinal)) {
        throw 'Place the bare relay outside the project worktree.'
    }

    if ([string]::IsNullOrWhiteSpace($Branch)) {
        $Branch = (& git -C $script:repo symbolic-ref -q --short HEAD 2>$null)
        if ($LASTEXITCODE -or [string]::IsNullOrWhiteSpace($Branch)) {
            throw 'Detached HEAD. Specify a local branch with -Branch.'
        }
        $Branch = ([string]$Branch).Trim()
    }
    $null = Invoke-RepoGit -Arguments @('check-ref-format', '--branch', $Branch)
    if (-not $SkipPush) {
        $null = Invoke-RepoGit -Arguments @('rev-parse', '--verify', "refs/heads/${Branch}^{commit}")
    }

    $attributes = Join-Path $script:repo '.gitattributes'
    if ((Test-Path -LiteralPath $attributes) -and
        (Select-String -LiteralPath $attributes -Pattern '^\s*[^#\s].*\bfilter=lfs(?:\s|$)' -Quiet)) {
        Write-Warning 'Found filter=lfs. The bare relay does not provide LFS storage. Arrange object transfer separately.'
    }

    if ($RemoteName -match '^[-]') {
        throw 'RemoteName cannot start with a dash.'
    }
    $remoteNames = @(Invoke-RepoGit -Arguments @('remote')) | ForEach-Object { ([string]$_).Trim() }
    $remoteExists = $remoteNames -contains $RemoteName
    if ($remoteExists) {
        $remoteUrls = @(
            (Invoke-RepoGit -Arguments @('remote', 'get-url', '--all', $RemoteName))
            (Invoke-RepoGit -Arguments @('remote', 'get-url', '--push', '--all', $RemoteName))
        ) | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }
        $expected = Convert-ToComparablePath $bare
        $conflict = @($remoteUrls | Where-Object { (Convert-ToComparablePath $_) -ne $expected })
        if ($conflict -or @($remoteUrls | Select-Object -Unique).Count -ne 1) {
            Write-Warning "Remote '$RemoteName' conflicts with the requested relay. Nothing changed or pushed. Choose another -RemoteName."
            return
        }
    }

    $mode = if ($DryRun) { 'DRY-RUN' } else { 'ONBOARD' }
    if (Test-Path -LiteralPath $bare) {
        $bareCheck = & git --no-optional-locks --git-dir=$bare rev-parse --is-bare-repository 2>&1
        if ($LASTEXITCODE -or ([string]$bareCheck).Trim() -ne 'true') {
            throw "The relay destination exists and is not a bare repository: $bare"
        }
        Write-Output "$mode reuse bare $bare"
    }
    else {
        Write-Output "$mode init bare $bare"
        if (-not $DryRun) {
            $null = [IO.Directory]::CreateDirectory($bareRootPath)
            & git init --bare --quiet "--initial-branch=$Branch" -- $bare 2>&1 | Out-Null
            if ($LASTEXITCODE) { throw "git init --bare failed with exit $LASTEXITCODE." }
        }
    }

    if ($remoteExists) {
        Write-Output "$mode keep remote $RemoteName"
    }
    else {
        Write-Output "$mode add remote $RemoteName"
        if (-not $DryRun) {
            $null = Invoke-RepoGit -Arguments @('remote', 'add', '--', $RemoteName, $bare)
        }
    }

    $relay = Join-Path $script:repo '.relay'
    $relayItem = Get-Item -LiteralPath $relay -Force -ErrorAction SilentlyContinue
    if ($relayItem -and ($relayItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Refusing to copy through a linked .relay directory.'
    }
    if (-not $DryRun) { $null = [IO.Directory]::CreateDirectory($relay) }
    foreach ($file in 'SPEC.md', 'STATE.md', 'PITFALLS.md') {
        $source = Join-Path $templateRoot $file
        $destination = Join-Path $relay $file
        if (Test-Path -LiteralPath $destination) {
            Write-Output "$mode preserve .relay/$file"
        }
        else {
            Write-Output "$mode copy .relay/$file"
            if (-not $DryRun) { [IO.File]::Copy($source, $destination, $false) }
        }
    }

    if ($SkipPush) {
        Write-Output "$mode skip push ($Branch)"
    }
    else {
        Write-Output "$mode push $RemoteName $Branch"
        if (-not $DryRun) {
            & git --no-optional-locks -C $script:repo push -- $RemoteName "refs/heads/${Branch}:refs/heads/${Branch}" 2>&1
            if ($LASTEXITCODE) { throw "git push failed with exit $LASTEXITCODE." }
        }
    }
}
finally {
    $env:GIT_LFS_SKIP_SMUDGE = $oldSmudge
    [Console]::OutputEncoding = $oldEncoding
}
