param(
    [Parameter(Mandatory)][ValidateRange(1,256)][int]$Slot,
    [ValidateSet('boot','shutdown','manual','auto')][string]$Event = 'manual',
    [int]$WaitSeconds = 0
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ConfigPath = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path (Split-Path $Root) 'config.json')) { Join-Path (Split-Path $Root) 'config.json' } else { Join-Path $Root 'config.json' }
$cfg = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
$dir = Split-Path $ConfigPath
$quotaPath = Join-Path $dir 'quota.json'
$csvPath = Join-Path $dir 'quota-history.csv'
$keyPath = Join-Path $dir 'id_ed25519_agyguard'
$ip = "$($cfg.subnet_prefix).$(10 + $Slot)"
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
        $pools[$pool] += [pscustomobject]@{ Id=$id; Window=$window; Percent=[math]::Round($fraction*100,1); ResetUtc=$reset }
    }
}
$summary = [ordered]@{}
foreach ($pool in $pools.Keys) {
    $items = @($pools[$pool]); $reset = ($items | Where-Object { $_.ResetUtc } | Sort-Object { [DateTimeOffset]::Parse($_.ResetUtc).UtcDateTime } | Select-Object -First 1).ResetUtc
    $summary[$pool] = [pscustomobject]@{ Summary=(($items | ForEach-Object { "$($_.Window) $($_.Percent)%" }) -join ', '); Buckets=$items; ResetUtc=$reset; UpdatedUtc=(Get-Date).ToUniversalTime().ToString('o'); Event=$Event; Slot=$Slot }
}
[IO.File]::WriteAllText($quotaPath, ($summary | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
if (-not (Test-Path $csvPath)) { [IO.File]::WriteAllText($csvPath, "timestamp_utc,event,slot,gemini,claude_gpt`n", [Text.UTF8Encoding]::new($false)) }
$timestamp = (Get-Date).ToUniversalTime().ToString('o')
$line = "$timestamp,$Event,$Slot,`"$($summary.Gemini.Summary)`",`"$($summary.'Claude/GPT'.Summary)`"`n"
[IO.File]::AppendAllText($csvPath,$line,[Text.UTF8Encoding]::new($false))
Write-Output "Slot $Slot quota updated from official agy usage --json."
