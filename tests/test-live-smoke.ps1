[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot

function Assert-True([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if (-not $Condition) { throw "$Name failed: $Detail" }
    [Console]::WriteLine("PASS $Name $Detail")
}

function Invoke-PipeGet([string]$PipeName, [string]$Path) {
    $pipe = [System.IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
    try {
        $pipe.Connect(1500)
        $req = [Text.Encoding]::ASCII.GetBytes("GET $Path HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`n`r`n")
        $pipe.Write($req, 0, $req.Length)
        $pipe.Flush()
        $ms = [System.IO.MemoryStream]::new()
        try {
            $pipe.CopyTo($ms)
            $raw = [Text.Encoding]::UTF8.GetString($ms.ToArray())
        } finally { $ms.Dispose() }
        $parts = $raw -split "`r`n`r`n", 2
        $status = ($parts[0] -split "`r`n")[0]
        $body = if ($parts.Length -gt 1) { $parts[1].Trim() } else { '' }
        if ($parts[0] -match 'Transfer-Encoding:\s*chunked') {
            $lines = $body -split "`r`n"
            $sb = [Text.StringBuilder]::new()
            for ($i = 1; $i -lt $lines.Length; $i += 2) { [void]$sb.Append($lines[$i]) }
            $body = $sb.ToString().Trim()
        }
        return [pscustomobject]@{ Ok = ($status -match ' 2\d\d '); Status = $status; Body = $body }
    } finally { $pipe.Close() }
}

try {
    # 1) Live Proxy Read-Only Probe (NEVER switch active node!)
    $pipeCandidates = @('MihomoParty\mihomo', 'Sparkle\mihomo', 'verge-mihomo', 'mihomo')
    $activePipe = $pipeCandidates | Where-Object { Test-Path "\\.\pipe\$_" } | Select-Object -First 1
    if (-not $activePipe) {
        $found = Get-ChildItem '\\.\pipe\' -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '(?i)mihomo|verge-mihomo|clash' } | Select-Object -First 1
        if ($found) { $activePipe = $found.Name }
    }
    Assert-True 'live-proxy-pipe-found' (-not [string]::IsNullOrWhiteSpace($activePipe)) "pipe=$activePipe"

    $rProxies = Invoke-PipeGet $activePipe '/proxies'
    Assert-True 'live-proxy-list' ($rProxies.Ok -and $rProxies.Body) "status=$($rProxies.Status)"
    $pObj = $rProxies.Body | ConvertFrom-Json
    $selectors = @($pObj.proxies.PSObject.Properties | Where-Object { $_.Value.type -eq 'Selector' })
    Assert-True 'live-selector-groups' ($selectors.Count -gt 0) "count=$($selectors.Count)"

    $targetSel = ($selectors | Where-Object { $_.Name -match '(?i)(?:vm|slot)[-_ ]*1' } | Select-Object -First 1)
    if (-not $targetSel) { $targetSel = ($selectors | Where-Object { $_.Name -ne 'GLOBAL' } | Select-Object -First 1) }
    if (-not $targetSel) { $targetSel = $selectors[0] }
    $probeNode = @($targetSel.Value.all | Where-Object { $_ -and $_ -ne 'REJECT' -and $_ -ne 'DIRECT' } | Select-Object -First 1)
    Assert-True 'live-selector-group-hit' ($null -ne $targetSel -and $probeNode.Count -gt 0) "group=$($targetSel.Name) nodes=$($targetSel.Value.all.Count)"

    $delayEp = '/proxies/' + [System.Uri]::EscapeDataString([string]$probeNode[0]) + '/delay?timeout=4000&url=' + [System.Uri]::EscapeDataString('http://www.gstatic.com/generate_204')
    $rDelay = Invoke-PipeGet $activePipe $delayEp
    Assert-True 'live-node-delay-readonly' ($rDelay.Status -match 'HTTP/1\.1\s+[245]\d\d') "status=$($rDelay.Status)"

    # 2) Live Agent CLI & Gateway Read-Only Probe
    $codexExe = $null
    $apps = Get-ChildItem 'C:\Program Files\WindowsApps\OpenAI.Codex_*\app\resources\codex.exe' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending
    if ($apps) { $codexExe = $apps[0].FullName }
    if (-not $codexExe) {
        $pkg = Get-AppxPackage -Name 'OpenAI.Codex' -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation) {
            $cand = Join-Path $pkg.InstallLocation 'app\resources\codex.exe'
            if (Test-Path -LiteralPath $cand -PathType Leaf) { $codexExe = $cand }
        }
    }
    if (-not $codexExe) {
        $c = Get-Command codex.exe -All -ErrorAction SilentlyContinue | Where-Object { $_.Source -notmatch 'CodexCLI-Isolated' } | Select-Object -First 1
        if ($c) { $codexExe = $c.Source }
    }
    Assert-True 'live-agent-cli-located' (-not [string]::IsNullOrWhiteSpace($codexExe)) "path=$codexExe"

    $verOut = & $codexExe --version 2>&1
    Assert-True 'live-agent-cli-version' ($LASTEXITCODE -eq 0) "ver=$($verOut -join ' ')"

    $gwPort = 3425
    $tc = [Net.Sockets.TcpClient]::new()
    try {
        $ar = $tc.BeginConnect('127.0.0.1', $gwPort, $null, $null)
        $gwUp = ($ar.AsyncWaitHandle.WaitOne(1500, $false) -and $tc.Connected)
    } finally { $tc.Close() }
    Assert-True 'live-gateway-tcp-open' $gwUp "127.0.0.1:$gwPort"

    # 3) Live SSH Gate Read-Only Probe (invoke installed git-only-gate.ps1 directly with read-only commands)
    $liveGate = 'C:\ProgramData\AgyGuard\git-only-gate.ps1'
    $liveCfg = 'C:\ProgramData\AgyGuard\config.json'
    Assert-True 'live-gate-present' ((Test-Path -LiteralPath $liveGate) -and (Test-Path -LiteralPath $liveCfg)) $liveGate

    function Invoke-LiveGate([string]$SshCmd, [byte[]]$StdinBytes) {
        $psi = [Diagnostics.ProcessStartInfo]::new()
        $psi.FileName = 'powershell.exe'
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$liveGate`""
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.EnvironmentVariables['AGYGUARD_CONFIG'] = $liveCfg
        $psi.EnvironmentVariables['SSH_ORIGINAL_COMMAND'] = $SshCmd
        $p = [Diagnostics.Process]::Start($psi)
        $msOut = [IO.MemoryStream]::new()
        $msErr = [IO.MemoryStream]::new()
        $tOut = $p.StandardOutput.BaseStream.CopyToAsync($msOut)
        $tErr = $p.StandardError.BaseStream.CopyToAsync($msErr)
        if ($StdinBytes -and $StdinBytes.Length -gt 0) {
            $p.StandardInput.BaseStream.Write($StdinBytes, 0, $StdinBytes.Length)
        }
        $p.StandardInput.BaseStream.Flush()
        $p.StandardInput.BaseStream.Close()
        if (-not $p.WaitForExit(15000)) { try { $p.Kill() } catch {}; throw "Live gate timeout for $SshCmd" }
        $null = $tOut.GetAwaiter().GetResult()
        $null = $tErr.GetAwaiter().GetResult()
        return [pscustomobject]@{
            Code = $p.ExitCode
            Out = [Text.Encoding]::UTF8.GetString($msOut.ToArray())
            Err = [Text.Encoding]::UTF8.GetString($msErr.ToArray())
        }
    }

    $cfgData = Get-Content -LiteralPath $liveCfg -Raw -Encoding UTF8 | ConvertFrom-Json
    $bareRoot = if ($cfgData.bare_root) { ([string]$cfgData.bare_root).Replace('\', '/').TrimEnd('/') } else { '' }
    Assert-True 'live-gate-bare-root' (-not [string]::IsNullOrWhiteSpace($bareRoot)) "bare_root=$bareRoot"

    $rTrav = Invoke-LiveGate "git-upload-pack '/$bareRoot/../escape.git'" ([byte[]]@())
    Assert-True 'live-gate-blocks-traversal' ($rTrav.Code -ne 0 -and $rTrav.Err -match 'DENIED|Blocked') $rTrav.Err.Trim()

    $rShell = Invoke-LiveGate 'whoami' ([byte[]]@())
    Assert-True 'live-gate-blocks-shell' ($rShell.Code -ne 0 -and $rShell.Err -match 'DENIED|Blocked') $rShell.Err.Trim()

    $firstBare = Get-ChildItem -LiteralPath $bareRoot -Directory -Filter '*.git' -ErrorAction SilentlyContinue | Select-Object -First 1
    Assert-True 'live-bare-repo-exists' ($null -ne $firstBare) "repo=$($firstBare.Name)"

    $flushPkt = [Text.Encoding]::ASCII.GetBytes('0000')
    $rAllow = Invoke-LiveGate "git-upload-pack '/$bareRoot/$($firstBare.Name)'" $flushPkt
    Assert-True 'live-gate-allows-upload-pack' ($rAllow.Code -eq 0 -and $rAllow.Out -match 'refs/') "repo=$($firstBare.Name) bytes=$($rAllow.Out.Length)"

    Write-Output 'LIVE_SMOKE_TESTS=PASS'
    exit 0
}
catch {
    Write-Output ("FAIL " + $_.Exception.Message)
    Write-Output 'LIVE_SMOKE_TESTS=FAIL'
    exit 1
}
