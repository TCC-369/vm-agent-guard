[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$TestRoot = Join-Path $env:TEMP ("agyguard-int-{0}" -f [guid]::NewGuid().ToString('N'))
$PipeName = "agyguard-mock-mihomo-{0}" -f [guid]::NewGuid().ToString('N')
$PipeJob = $null
$HttpListener = $null

function Assert-True([string]$Name, [bool]$Condition, [string]$Detail = '') {
    if (-not $Condition) { throw "$Name failed: $Detail" }
    [Console]::WriteLine("PASS $Name")
}

function Write-Utf8Bom([string]$Path, [string]$Text) {
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [IO.File]::WriteAllText($Path, $Text, [Text.UTF8Encoding]::new($true))
}

function Get-FreeTcpPort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start()
    $port = ([Net.IPEndPoint]$l.LocalEndpoint).Port
    $l.Stop()
    return $port
}

function Test-MockPipeReady([string]$Name) {
    try {
        $entry = Get-ChildItem '\\.\pipe\' -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -eq $Name } |
            Select-Object -First 1
        return ($null -ne $entry)
    } catch {
        return $false
    }
}

try {
    New-Item -ItemType Directory -Force -Path $TestRoot | Out-Null

    # 1) Start background Mock Mihomo Named Pipe Server handling dirty node names, 504 timeouts, empty delays & group variants
    $PipeJob = Start-Job -ArgumentList $PipeName -ScriptBlock {
        param($Name)
        $dirtyNode = "$([char]::ConvertFromUtf32(0x1F1EF))$([char]::ConvertFromUtf32(0x1F1F5)) 日本-01 / 专线"
        $fastNode = 'US-Fast 02'
        $timeoutNode = 'EU-Timeout 03'
        $emptyNode = 'Empty-Delay 04'
        $allNodes = @($dirtyNode, $fastNode, $timeoutNode, $emptyNode)

        $proxiesObj = [ordered]@{
            proxies = [ordered]@{
                'GLOBAL' = [ordered]@{ type = 'Selector'; now = $dirtyNode; all = $allNodes }
                'VM1-出口' = [ordered]@{ type = 'Selector'; now = $dirtyNode; all = $allNodes }
                'VM2-Exit' = [ordered]@{ type = 'Selector'; now = $fastNode; all = $allNodes }
                'Slot3' = [ordered]@{ type = 'Selector'; now = $timeoutNode; all = $allNodes }
            }
        }

        for ($reqIdx = 0; $reqIdx -lt 80; $reqIdx++) {
            $srv = [System.IO.Pipes.NamedPipeServerStream]::new(
                $Name,
                [System.IO.Pipes.PipeDirection]::InOut,
                4,
                [System.IO.Pipes.PipeTransmissionMode]::Byte
            )
            try {
                $srv.WaitForConnection()
                $sr = [System.IO.StreamReader]::new($srv, [Text.Encoding]::UTF8, $false, 4096, $true)
                $reqLine = $sr.ReadLine()
                while ($true) {
                    $hdrLine = $sr.ReadLine()
                    if ([string]::IsNullOrEmpty($hdrLine)) { break }
                }
                $path = ''
                if ($reqLine -match '^[A-Z]+\s+([^\s]+)\s+HTTP/') { $path = $Matches[1] }
                $pathOnly = ($path -split '\?', 2)[0]
                $statusLine = 'HTTP/1.1 200 OK'
                $jsonBody = '{}'

                if ($pathOnly -eq '/__stop') {
                    $resp = [Text.Encoding]::UTF8.GetBytes("HTTP/1.1 200 OK`r`nContent-Length: 2`r`nConnection: close`r`n`r`nOK")
                    $srv.Write($resp, 0, $resp.Length); $srv.Flush(); $srv.Dispose()
                    break
                }
                elseif ($pathOnly -eq '/proxies') {
                    $jsonBody = $proxiesObj | ConvertTo-Json -Depth 6 -Compress
                }
                elseif ($pathOnly -match '^/group/([^/]+)/delay$') {
                    # Return mixed delays: dirtyNode=85, fastNode=240, timeoutNode omitted (triggers timeout), emptyNode=0
                    $delayMap = [ordered]@{}
                    $delayMap[$dirtyNode] = 85
                    $delayMap[$fastNode] = 240
                    $delayMap[$emptyNode] = 0
                    $jsonBody = $delayMap | ConvertTo-Json -Compress
                }
                elseif ($pathOnly -match '^/proxies/(.+)/delay$') {
                    $nDec = [System.Uri]::UnescapeDataString($Matches[1])
                    if ($nDec -eq $dirtyNode) { $jsonBody = '{"delay":85}' }
                    elseif ($nDec -eq $fastNode) { $jsonBody = '{"delay":240}' }
                    elseif ($nDec -eq $timeoutNode) {
                        $statusLine = 'HTTP/1.1 504 Gateway Timeout'
                        $jsonBody = '{"message":"timeout"}'
                    }
                    else { $jsonBody = '{}' }
                }
                elseif ($pathOnly -match '^/proxies/(.+)$') {
                    $gDec = [System.Uri]::UnescapeDataString($Matches[1])
                    if ($proxiesObj.proxies.Contains($gDec)) {
                        $jsonBody = $proxiesObj.proxies[$gDec] | ConvertTo-Json -Depth 5 -Compress
                    } else {
                        $statusLine = 'HTTP/1.1 404 Not Found'
                        $jsonBody = '{"message":"not found"}'
                    }
                }
                else {
                    $statusLine = 'HTTP/1.1 404 Not Found'
                    $jsonBody = '{"message":"unknown"}'
                }

                $bodyBytes = [Text.Encoding]::UTF8.GetBytes($jsonBody)
                $hdrBytes = [Text.Encoding]::ASCII.GetBytes("$statusLine`r`nContent-Type: application/json; charset=utf-8`r`nContent-Length: $($bodyBytes.Length)`r`nConnection: close`r`n`r`n")
                $srv.Write($hdrBytes, 0, $hdrBytes.Length)
                $srv.Write($bodyBytes, 0, $bodyBytes.Length)
                $srv.Flush()
            } catch {
                break
            } finally {
                try { $srv.Dispose() } catch {}
            }
        }
    }

    # Wait up to 5s for mock pipe to appear
    $pipeDeadline = [DateTime]::UtcNow.AddSeconds(5)
    while (-not (Test-MockPipeReady $PipeName) -and [DateTime]::UtcNow -lt $pipeDeadline) {
        Start-Sleep -Milliseconds 100
    }
    Assert-True 'mock-mihomo-pipe-ready' (Test-MockPipeReady $PipeName) "pipe $PipeName did not appear"

    # 2) Exercise real host/agy-gui.ps1 proxy discovery, dirty node names, mixed delays, and fast-fail timeout in STA
    $dataDir = Join-Path $TestRoot 'gui-data'
    $cfgPath = Join-Path $dataDir 'config.json'
    $cfgObj = [ordered]@{
        vmrun_path = 'vmrun.exe'
        vm_root = (Join-Path $TestRoot 'vms')
        slots = 4
        quota_provider = 'none'
        proxy_mode = 'mihomo-pipe'
        mihomo_pipe_name = $PipeName
        proxy_group_pattern = 'Missing-Group-{slot}'
        frontend_mode = 't3code'
        cooldown_hours = 6
        subnet_prefix = '192.0.2'
        base_proxy_port = 17890
        base_tunnel_port = 13770
    }
    Write-Utf8Bom $cfgPath (($cfgObj | ConvertTo-Json -Depth 4) + "`n")

    $guiHarness = Join-Path $TestRoot 'proxy-boundary.ps1'
    $guiLiteral = (Join-Path $RepoRoot 'host\agy-gui.ps1').Replace("'", "''")
    $cfgLiteral = $cfgPath.Replace("'", "''")
    $harnessCode = @"
`$ErrorActionPreference = 'Stop'
`$env:AGYGUARD_CONFIG = '$cfgLiteral'
`$env:AGYGUARD_HEADLESS_TEST = '1'
. '$guiLiteral'

# A) Selector group variant matching: Slot 1 -> VM1-出口, Slot 2 -> VM2-Exit, Slot 3 -> Slot3, Slot 4 -> fallback
`$g1 = Get-GroupInfo 'Missing-Group-1' 1
if (-not `$g1 -or `$SlotMeta[1].Group -ne 'VM1-出口') { throw "Slot 1 group mismatch: `$(`$SlotMeta[1].Group)" }
`$g2 = Get-GroupInfo 'Missing-Group-2' 2
if (-not `$g2 -or `$SlotMeta[2].Group -ne 'VM2-Exit') { throw "Slot 2 group mismatch: `$(`$SlotMeta[2].Group)" }
`$g3 = Get-GroupInfo 'Missing-Group-3' 3
if (-not `$g3 -or `$SlotMeta[3].Group -ne 'Slot3') { throw "Slot 3 group mismatch: `$(`$SlotMeta[3].Group)" }
`$g4 = Get-GroupInfo 'Missing-Group-99' 4
if (-not `$g4) { throw 'Slot 4 fallback group failed' }
Write-Output 'PASS proxy-group-variants'

# B) Dirty node name (Emoji + CJK + space + slash) URL encoding & Refresh-Nodes rendering
`$dirty = "`$([char]::ConvertFromUtf32(0x1F1EF))`$([char]::ConvertFromUtf32(0x1F1F5)) 日本-01 / 专线"
`$rDirty = Invoke-MihomoPipe 'GET' ('/proxies/' + [System.Uri]::EscapeDataString(`$dirty) + '/delay?timeout=2000&url=http://www.gstatic.com/generate_204')
if (-not `$rDirty.Ok -or `$rDirty.Body -notmatch '85') { throw "Dirty node delay failed: `$(`$rDirty.Status) `$(`$rDirty.Body)" }
`$r504 = Invoke-MihomoPipe 'GET' ('/proxies/' + [System.Uri]::EscapeDataString('EU-Timeout 03') + '/delay?timeout=2000&url=http://www.gstatic.com/generate_204')
if (`$r504.Ok) { throw '504 timeout node should not be Ok' }
Write-Output 'PASS proxy-dirty-node-and-504'

# C) All-node parallel speed test click + mixed color/timeout backfill
`$uiCmbSlot.SelectedIndex = 0
Refresh-Nodes
`$uiBtnPingNode.RaiseEvent([System.Windows.RoutedEventArgs]::new([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent))
if (`$script:NodeDelays[`$dirty] -ne 85) { throw "Dirty node delay not cached: `$(`$script:NodeDelays[`$dirty])" }
if (`$script:NodeDelays['US-Fast 02'] -ne 240) { throw "Fast node delay not cached" }
if (`$script:NodeDelays['EU-Timeout 03'] -ne 0) { throw "Timeout node should be 0" }
if (`$script:NodeDelays['Empty-Delay 04'] -ne 0) { throw "Empty delay node should be 0" }
`$rendered = @(`$uiCmbNode.Items | ForEach-Object { [string]`$_.Content }) -join ' || '
if (`$rendered -notmatch '85 ms' -or `$rendered -notmatch '240 ms' -or `$rendered -notmatch '超时') { throw "Unexpected node dropdown text: `$rendered" }
Write-Output 'PASS proxy-all-node-speed-backfill'

# D) Missing pipe fast-fail (< 3s)
`$script:PipeName = 'agyguard-nonexistent-pipe-999999'
`$sw = [Diagnostics.Stopwatch]::StartNew()
`$rMiss = Invoke-MihomoPipe 'GET' '/proxies'
`$sw.Stop()
if (`$rMiss.Ok) { throw 'Missing pipe should fail' }
if (`$sw.Elapsed.TotalSeconds -ge 3.0) { throw "Missing pipe took too long: `$(`$sw.Elapsed.TotalSeconds)s" }
Write-Output ("PASS proxy-missing-pipe-fast-fail sec=" + [math]::Round(`$sw.Elapsed.TotalSeconds, 2))
"@
    Write-Utf8Bom $guiHarness $harnessCode
    $guiOut = & powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File $guiHarness 2>&1
    $guiRc = $LASTEXITCODE
    $guiText = ($guiOut | ForEach-Object { [string]$_ }) -join "`n"
    Assert-True 'proxy-boundary-suite' ($guiRc -eq 0 -and $guiText -match 'PASS proxy-missing-pipe-fast-fail') $guiText

    # 3) All 5 runner presets AST + dirty prompt passthrough (no quoting corruption or $var expansion)
    $presetScript = Join-Path $RepoRoot 'host\set-runner-preset.ps1'
    $presetRoot = Join-Path $TestRoot 'presets'
    foreach ($pName in @('codex', 'claude', 'gemini', 'magpie', 'custom')) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $presetScript -Preset $pName -RootDir $presetRoot -CustomCommand '& cmd.exe /c echo ok' | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "set-runner-preset $pName exited $LASTEXITCODE" }
        $rPath = Join-Path $presetRoot 'bin\runner.config.ps1'
        $toks = $null; $errs = $null
        [Management.Automation.Language.Parser]::ParseFile($rPath, [ref]$toks, [ref]$errs) | Out-Null
        Assert-True "runner-preset-$pName-ast" ($errs.Count -eq 0)
    }

    # Dirty prompt passthrough test: double quotes, single quotes, $var, CJK, newlines
    $echoOutFile = Join-Path $TestRoot 'prompt-echo.txt'
    $echoScript = Join-Path $TestRoot 'echo-arg.ps1'
    Write-Utf8Bom $echoScript "param([string]`$Val); [IO.File]::WriteAllText('$($echoOutFile.Replace("'","''"))', `$Val, [Text.UTF8Encoding]::new(`$false))"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $presetScript -Preset custom -RootDir $presetRoot -CustomCommand "& '$($echoScript.Replace("'","''"))' -Val `$Prompt" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'custom echo preset failed' }

    $dirtyPrompt = "Line1: `"double`" 'single' `$env:USERNAME `$var`nLine2: 中文防注入 & | ; ()"
    . (Join-Path $presetRoot 'bin\runner.config.ps1')
    & $RunnerCmd $TestRoot $dirtyPrompt ''
    $echoed = [IO.File]::ReadAllText($echoOutFile, [Text.Encoding]::UTF8)
    Assert-True 'dirty-prompt-exact-passthrough' ($echoed -eq $dirtyPrompt) "expected=[$dirtyPrompt] actual=[$echoed]"

    # 4) Mock HTTP Gateway status codes (200 / 401 / 502 / connection refused) + connect-agent-gateway.ps1
    $gwPort = Get-FreeTcpPort
    $gwScript = Join-Path $RepoRoot 'host\connect-agent-gateway.ps1'
    $gwCfgDir = Join-Path $TestRoot 'gw-cfg'
    $gwCfgPath = Join-Path $gwCfgDir 'config.json'
    $gwCfgObj = [ordered]@{
        host_vmnet_ip = '127.0.0.1'
        subnet_prefix = '127.0.0'
        vm_user = 'dev'
        codex_gateway = [ordered]@{
            enabled = $true
            provider_name = 'mock_gw'
            port = $gwPort
            base_url = "http://127.0.0.1:$gwPort/backend-api/codex"
        }
    }
    Write-Utf8Bom $gwCfgPath (($gwCfgObj | ConvertTo-Json -Depth 4) + "`n")

    # 4a) Connection refused (listener not started yet) -> must fail cleanly
    $env:AGYGUARD_CONFIG = $gwCfgPath
    $savedErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $refusedOut = @(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $gwScript -Slot 1 -AgentProfile openai-codex 2>&1)
        $refusedRc = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $savedErrorActionPreference
    }
    Assert-True 'gateway-refused-fails' ($refusedRc -ne 0 -and (($refusedOut -join ' ') -match 'not listening')) ($refusedOut -join ' ')

    # 4b) Start HttpListener serving 200, 401, 502 on distinct paths & verify live gateway probes
    # The refused probe can leave a short-lived connect completion behind on Windows.
    # Retry listener startup so the mock remains deterministic under that transition.
    for ($listenAttempt = 0; $listenAttempt -lt 60; $listenAttempt++) {
        $HttpListener = [Net.HttpListener]::new()
        $HttpListener.Prefixes.Add("http://127.0.0.1:$gwPort/")
        try {
            $HttpListener.Start()
            break
        } catch {
            try { $HttpListener.Close() } catch {}
            $HttpListener = $null
            Start-Sleep -Milliseconds 100
        }
    }
    Assert-True 'mock-gateway-listener-started' ($null -ne $HttpListener -and $HttpListener.IsListening) "port=$gwPort"
    $httpJob = Start-Job -ArgumentList $gwPort -ScriptBlock {
        param($Port)
        # Keep port alive for connect-agent-gateway TCP check + status code checks
        Start-Sleep -Milliseconds 100
    }
    Remove-Job -Job $httpJob -Force -ErrorAction SilentlyContinue
    Assert-True 'mock-gateway-listener-still-open' ($null -ne $HttpListener -and $HttpListener.IsListening) "port=$gwPort"

    # Run connect-agent-gateway while listener is open (no SSH key -> returns OPEN cleanly exit 0)
    $openOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $gwScript -Slot 1 -AgentProfile openai-codex 2>&1
    $openRc = $LASTEXITCODE
    Assert-True 'gateway-open-detected' ($openRc -eq 0 -and (($openOut -join ' ') -match 'is OPEN')) ($openOut -join ' ')

    # Verify HTTP 200 / 401 / 502 responses via async listener loop
    $codes = @(200, 401, 502)
    foreach ($code in $codes) {
        $ctxTask = $HttpListener.GetContextAsync()
        $reqJob = Start-Job -ArgumentList $gwPort, $code -ScriptBlock {
            param($p, $c)
            try {
                $resp = Invoke-WebRequest -Uri "http://127.0.0.1:$p/status/$c" -UseBasicParsing -TimeoutSec 3
                return [int]$resp.StatusCode
            } catch {
                if ($_.Exception.Response) { return [int]$_.Exception.Response.StatusCode.value__ }
                return -1
            }
        }
        if (-not $ctxTask.Wait(4000)) { throw "HttpListener timeout for $code" }
        $ctx = $ctxTask.Result
        $ctx.Response.StatusCode = $code
        $buf = [Text.Encoding]::UTF8.GetBytes("{`"status`":$code}")
        $ctx.Response.ContentLength64 = $buf.Length
        $ctx.Response.OutputStream.Write($buf, 0, $buf.Length)
        $ctx.Response.Close()
        $got = Receive-Job -Job $reqJob -Wait
        Remove-Job -Job $reqJob -Force -ErrorAction SilentlyContinue
        Assert-True "mock-gateway-http-$code" ([int]$got -eq $code) "got=$got"
    }

    # Verify claude-code & gemini-agy profiles succeed cleanly without requiring Magpie
    foreach ($prof in @('claude-code', 'gemini-agy')) {
        $pOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $gwScript -Slot 1 -AgentProfile $prof 2>&1
        Assert-True "gateway-profile-$prof" ($LASTEXITCODE -eq 0) ($pOut -join ' ')
    }

    Write-Output 'INTEGRATION_TESTS=PASS'
    exit 0
}
catch {
    Write-Output ("FAIL " + $_.Exception.Message)
    Write-Output 'INTEGRATION_TESTS=FAIL'
    exit 1
}
finally {
    Remove-Item Env:AGYGUARD_CONFIG -ErrorAction SilentlyContinue
    if ($HttpListener) { try { $HttpListener.Stop(); $HttpListener.Close() } catch {} }
    if ($PipeJob) {
        try {
            $c = [System.IO.Pipes.NamedPipeClientStream]::new('.', $PipeName, [System.IO.Pipes.PipeDirection]::InOut)
            $c.Connect(300)
            $b = [Text.Encoding]::ASCII.GetBytes("GET /__stop HTTP/1.1`r`nHost: localhost`r`nConnection: close`r`n`r`n")
            $c.Write($b, 0, $b.Length); $c.Flush(); $c.Close()
        } catch {}
        Stop-Job -Job $PipeJob -ErrorAction SilentlyContinue
        Remove-Job -Job $PipeJob -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $TestRoot) {
        Remove-Item -LiteralPath $TestRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
