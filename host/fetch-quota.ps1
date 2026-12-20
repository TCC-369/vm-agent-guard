param(
    [Parameter(Mandatory)][ValidateRange(1,256)][int]$Slot,
    [ValidateSet('boot','shutdown','manual','auto')][string]$Event = 'manual',
    [int]$WaitSeconds = 0
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$configCandidates = @(
    $env:AGYGUARD_CONFIG,
    (Join-Path $PSScriptRoot 'config.json'),
    'C:\ProgramData\AgyGuard\config.json',
    (Join-Path $Root 'config.json')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Leaf) }
$ConfigPath = $configCandidates | Select-Object -First 1
if (-not $ConfigPath) { throw "Missing config.json. Checked $PSScriptRoot and $Root." }
$cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$dir = Split-Path -Parent $ConfigPath
$quotaPath = Join-Path $dir 'quota.json'
$csvPath = Join-Path $dir 'quota-history.csv'
$keyPath = Join-Path $dir 'id_ed25519_agyguard'
$ov = $null
if ($cfg.slots_override) {
    $prop = $cfg.slots_override.PSObject.Properties["$Slot"]
    if ($prop) { $ov = $prop.Value }
}
$ip = if ($ov -and $ov.target_host) { [string]$ov.target_host } elseif ($ov -and $ov.ip) { [string]$ov.ip } else { "$($cfg.subnet_prefix).$(10 + $Slot)" }
if ($WaitSeconds -gt 0) { Start-Sleep -Seconds $WaitSeconds }

$remote = 'export PATH="$HOME/.local/bin:$PATH"; AGY_ACP_FORCE_FILE_STORAGE=1 agy usage --json'
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($remote))
$args = "-i `"$keyPath`" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=accept-new $($cfg.vm_user)@$ip `"echo $b64 | base64 -d | bash`""
$psi = [Diagnostics.ProcessStartInfo]::new('ssh.exe',$args)
$psi.UseShellExecute=$false; $psi.CreateNoWindow=$true; $psi.RedirectStandardOutput=$true; $psi.RedirectStandardError=$true
$process = [Diagnostics.Process]::Start($psi)
$out = $process.StandardOutput.ReadToEnd(); $err = $process.StandardError.ReadToEnd(); $process.WaitForExit()
if ($process.ExitCode -ne 0) { throw "agy usage failed: $err" }
$start = $out.IndexOf('{'); if ($start -lt 0) { throw 'agy usage returned no JSON object.' }; $obj = $out.Substring($start) | ConvertFrom-Json
$groups = if ($obj.groups) { @($obj.groups) } elseif ($obj.command.data.groups) { @($obj.command.data.groups) } else { @() }
$pools = [ordered]@{ Gemini=@(); 'Claude/GPT'=@() }
foreach ($group in $groups) {
    $name = [string]$group.name
    $pool = if ($name -match '(?i)gemini') { 'Gemini' } elseif ($name -match '(?i)claude|gpt') { 'Claude/GPT' } else { continue }
    foreach ($bucket in @($group.buckets)) {
        if ($null -eq $bucket.remaining_fraction) { continue }
        $fraction = [math]::Max(0,[math]::Min(1,[double]$bucket.remaining_fraction))
        $reset = ''
        if ($bucket.reset_time) { try { $reset = ([DateTimeOffset]::Parse([string]$bucket.reset_time).UtcDateTime).ToString('o') } catch {} }
        $id = if ($bucket.id) { [string]$bucket.id } elseif ($bucket.bucketId) { [string]$bucket.bucketId } else { 'unknown' }
        $window = if ([string]$bucket.window) { [string]$bucket.window } elseif ($id -match '(?i)week') { 'weekly' } else { '5h' }
        $pools[$pool] += [pscustomobject]@{ Id=$id; Window=$window; Fraction=$fraction; Percent=[math]::Round($fraction*100,1); ResetUtc=$reset }
    }
}
$nowUtc = (Get-Date).ToUniversalTime().ToString('o')
$groupList = @()
$summaryText = [ordered]@{}
foreach ($pool in $pools.Keys) {
    $items = @($pools[$pool])
    $groupList += [pscustomobject]@{ Name=$pool; Buckets=$items }
    $summaryText[$pool] = (($items | ForEach-Object { "$($_.Window) $($_.Percent)%" }) -join ', ')
}
$quotaMap = [ordered]@{}
if (Test-Path -LiteralPath $quotaPath) {
    try {
        $existing = Get-Content -LiteralPath $quotaPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($p in $existing.PSObject.Properties) {
            if ($p.Name -match '^\d+$') { $quotaMap[$p.Name] = $p.Value }
        }
    } catch {}
}
$quotaMap["$Slot"] = [pscustomobject]@{
    Slot       = $Slot
    Event      = $Event
    UpdatedUtc = $nowUtc
    Groups     = $groupList
}
[IO.File]::WriteAllText($quotaPath, ($quotaMap | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
if (-not (Test-Path $csvPath)) { [IO.File]::WriteAllText($csvPath, "timestamp_utc,event,slot,gemini,claude_gpt`n", [Text.UTF8Encoding]::new($false)) }
$line = "$nowUtc,$Event,$Slot,`"$($summaryText['Gemini'])`",`"$($summaryText['Claude/GPT'])`"`n"
[IO.File]::AppendAllText($csvPath,$line,[Text.UTF8Encoding]::new($false))
Write-Output "Slot $Slot quota updated from official agy usage --json."
