param(
    [string]$OvaUrl = '<UBUNTU_24_04_CLOUD_IMAGE_OVA_URL>',
    [string]$Sha256 = '',
    [string]$PubKeyPath = '',
    [string]$VmUser = 'dev',
    [switch]$FullNoPasswd,
    [switch]$IncludeDesktop,
    [string]$HttpProxy = '',
    [ValidateRange(1,4096)][int]$DiskSizeGB = 40,
    [string]$OutputDir = '',
    [switch]$Attach,
    [switch]$WaitSeal,
    [ValidateRange(30,86400)][int]$SealTimeoutSec = 600,
    [switch]$Detach,
    [string]$VmxPath = ''
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$ConfigPath = if ($env:AGYGUARD_CONFIG) { $env:AGYGUARD_CONFIG } elseif (Test-Path (Join-Path $PSScriptRoot 'config.json')) { Join-Path $PSScriptRoot 'config.json' } elseif (Test-Path (Join-Path $Root 'config.json')) { Join-Path $Root 'config.json' } else { '' }
$cfg = if ($ConfigPath) { Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
$VmrunPath = if ($cfg -and $cfg.vmrun_path) { [string]$cfg.vmrun_path } else { '' }
if (-not $VmrunPath) { $vmrunCommand = Get-Command vmrun.exe -ErrorAction SilentlyContinue; if ($vmrunCommand) { $VmrunPath = $vmrunCommand.Source } }

function Write-LfFile([string]$Path, [string]$Text) {
    $normalized = ($Text -replace "`r`n", "`n") -replace "`r", "`n"
    if (-not $normalized.EndsWith("`n")) { $normalized += "`n" }
    [IO.File]::WriteAllText($Path, $normalized, [Text.UTF8Encoding]::new($false))
}
function ConvertTo-YamlSingleQuoted([string]$Value) { return "'" + ($Value -replace "'", "''") + "'" }
function Get-PublicKey {
    $candidate = $PubKeyPath
    if (-not $candidate) { $candidate = Join-Path $Root 'id_ed25519_agyguard.pub' }
    if (Test-Path $candidate) { return (Get-Content -LiteralPath $candidate -Raw -Encoding UTF8).Trim() }
    return '<SSH_PUBLIC_KEY>'
}
function Remove-SeedAttachment([string]$Path) {
    $lines = @(Get-Content -LiteralPath $Path -Encoding ASCII | Where-Object { $_ -notmatch '^\s*ide1:0\.' })
    [IO.File]::WriteAllLines($Path, $lines, [Text.Encoding]::ASCII)
    Write-Output "DETACHED_VMX=$Path"
}
function Expand-VirtualDisk {
    if (-not $VmxPath) { Write-Warning "Disk expansion skipped because -VmxPath was not provided (requested ${DiskSizeGB}GB)."; return }
    if (-not (Test-Path $VmxPath)) { throw "-VmxPath not found: $VmxPath" }
    $tool = ''
    if ($VmrunPath -and (Test-Path $VmrunPath)) { $tool = Join-Path (Split-Path $VmrunPath) 'vmware-vdiskmanager.exe' }
    if (-not $tool -or -not (Test-Path $tool)) { $found = Get-Command vmware-vdiskmanager.exe -ErrorAction SilentlyContinue; if ($found) { $tool = $found.Source } }
    if (-not $tool -or -not (Test-Path $tool)) { Write-Warning "Disk expansion skipped because vmware-vdiskmanager.exe was not found (requested ${DiskSizeGB}GB)."; return }
    $vmxDir = Split-Path $VmxPath
    $disks = @(Get-Content -LiteralPath $VmxPath -Encoding ASCII | ForEach-Object { if ($_ -match '^\s*(?:scsi|sata|ide)\d+:\d+\.fileName\s*=\s*"([^"]+\.vmdk)"') { $Matches[1] } } | Select-Object -Unique)
    if ($disks.Count -eq 0) { Write-Warning 'Disk expansion skipped because no VMDK fileName was found in the VMX.'; return }
    foreach ($disk in $disks) {
        $diskPath = if ([IO.Path]::IsPathRooted($disk)) { $disk } else { Join-Path $vmxDir $disk }
        & $tool -x "${DiskSizeGB}GB" $diskPath
        if ($LASTEXITCODE -ne 0) { throw "vmware-vdiskmanager failed for $diskPath with exit code $LASTEXITCODE" }
    }
    Write-Output "DISK_EXPANDED_GB=$DiskSizeGB"
}
function Wait-ForSeal {
    if (-not $WaitSeal) { return }
    if (-not $Attach -or -not $VmxPath) { throw '-WaitSeal requires -Attach and -VmxPath.' }
    if (-not $VmrunPath -or -not (Test-Path $VmrunPath)) { throw '-WaitSeal requires a usable vmrun_path in config.json.' }
    & $VmrunPath -T ws start $VmxPath nogui
    if ($LASTEXITCODE -ne 0) { throw "vmrun start failed with exit code $LASTEXITCODE" }
    $deadline = (Get-Date).AddSeconds($SealTimeoutSec)
    $sealed = $false
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 5
        $running = @(& $VmrunPath list 2>$null | Select-Object -Skip 1 | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not ($running | Where-Object { $_ -ieq $VmxPath })) { $sealed = $true; break }
    }
    if (-not $sealed) { throw "Cloud-init sealing timed out after ${SealTimeoutSec}s. Seed attachment was retained for inspection." }
    Remove-SeedAttachment $VmxPath
    Write-Output 'WAIT_SEAL=COMPLETE'
}
function Build-UserData {
    $desktopPackages = if ($IncludeDesktop) { "  - xfce4-minimal`n  - chromium-browser`n" } else { '' }
    $desktopNote = if ($IncludeDesktop) { "  - echo 'xfce4-minimal and chromium-browser requested; Chromium may be delivered by Snap' >/etc/vm-agent-guard-desktop-note`n" } else { '' }
    $sudoLines = if ($FullNoPasswd) {
        "  - path: /etc/sudoers.d/99-vm-agent-guard`n    permissions: '0440'`n    content: |`n      $VmUser ALL=(ALL) NOPASSWD:ALL`n"
    } else {
        "  - path: /run/agyguard-sudo`n    permissions: '0440'`n    content: |`n      $VmUser ALL=(ALL) NOPASSWD: /bin/bash /tmp/agy-boot/bootstrap-slot.sh`n"
    }
    $sudoInstall = if ($FullNoPasswd) { "  - chmod 440 /etc/sudoers.d/99-vm-agent-guard`n" } else { "  - |`n    visudo -cf /run/agyguard-sudo`n    install -m 0440 /run/agyguard-sudo /etc/sudoers.d/99-agyguard-bootstrap`n    rm -f /run/agyguard-sudo`n" }
    $proxyYaml = ''
    $proxyRun = ''
    if ($HttpProxy) {
        $proxy = ConvertTo-YamlSingleQuoted $HttpProxy
        $proxyYaml = "apt:`n  http_proxy: $proxy`n  https_proxy: $proxy`n"
        $proxyRun = "  - |`n    export http_proxy=$proxy`n    export https_proxy=$proxy`n    if command -v snap >/dev/null 2>&1; then snap set system proxy.http=$proxy proxy.https=$proxy || true; fi`n"
    }
    return @"
#cloud-config
users:
  - name: "$VmUser"
    shell: /bin/bash
    groups: [adm, sudo]
    lock_passwd: true
    ssh_authorized_keys:
      - "$(Get-PublicKey)"
    sudo: "ALL=(ALL) ALL"
package_update: true
$proxyYaml`npackages:
  - open-vm-tools
  - open-vm-tools-desktop
  - openssh-server
  - curl
  - git
  - git-lfs
  - jq
  - ca-certificates
  - ufw
  - sudo
  - nodejs
  - npm
  - cloud-guest-utils
$desktopPackages  # chromium-browser is optional and may be provided through Snap on Ubuntu 24.04.
# growpart is enabled so the root filesystem follows the expanded VMDK.
growpart:
  mode: auto
write_files:
$sudoLines  - path: /etc/ssh/sshd_config.d/99-vm-agent-guard.conf
    permissions: '0644'
    content: |
      PasswordAuthentication no
      PermitRootLogin no
  - path: /etc/vm-agent-guard-sing-box.note
    permissions: '0644'
    content: |
      Install sing-box from an operator-approved package source before selecting proxy mode.
runcmd:
  - systemctl enable --now ssh
  - systemctl enable --now open-vm-tools
  - systemctl set-default multi-user.target
  - mkdir -p /home/$VmUser/workdir
  - chown -R $VmUser`:$VmUser /home/$VmUser/workdir
$proxyRun$desktopNote$sudoInstall  - |
    set -eu
    truncate -s 0 /etc/machine-id
    rm -f /var/lib/dbus/machine-id
    # Delete host keys. Truncating them creates zero-byte keys, breaks sshd -t, and resets port 22.
    rm -f /etc/ssh/ssh_host_*
    # cloud-init clean and poweroff seal the template. -WaitSeal detaches seed.iso automatically.
    cloud-init clean --logs
    poweroff
power_state:
  mode: poweroff
  timeout: 30
  condition: true
"@
}
function Build-MetaData {
    return @"
instance-id: "vm-agent-guard-$VmUser"
local-hostname: "agent-template"
"@
}

if ($Detach) {
    if (-not $VmxPath -or -not (Test-Path $VmxPath)) { throw '-Detach requires an existing -VmxPath.' }
    Remove-SeedAttachment $VmxPath
    exit 0
}
if (-not $OutputDir) { $OutputDir = Join-Path $Root 'build\cloud-template' }
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
$staging = Join-Path $OutputDir 'cidata'
New-Item -ItemType Directory -Force -Path $staging | Out-Null
$seed = Join-Path $OutputDir 'seed.iso'
Write-LfFile (Join-Path $staging 'user-data') (Build-UserData)
Write-LfFile (Join-Path $staging 'meta-data') (Build-MetaData)

if ($OvaUrl -and $OvaUrl -notlike '<*>') {
    $ova = Join-Path $OutputDir 'ubuntu-24.04-template.ova'
    Invoke-WebRequest -Uri $OvaUrl -OutFile $ova
    if ($Sha256) { $actual = (Get-FileHash -LiteralPath $ova -Algorithm SHA256).Hash; if ($actual -ine $Sha256) { throw "OVA SHA-256 mismatch. Expected $Sha256, got $actual." } }
} else { Write-Warning 'Live OVA download is untested. Supply -OvaUrl and -Sha256 to enable it.' }

if (-not ('NativeSeedIsoWriter' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
public static class NativeSeedIsoWriter {
    public static void Save(object source, string path) {
        var stream = (IStream)source;
        IntPtr pRead = Marshal.AllocHGlobal(4);
        try {
            stream.Seek(0, 0, IntPtr.Zero);
            byte[] buffer = new byte[1024 * 1024];
            using (var output = new FileStream(path, FileMode.Create, FileAccess.Write, FileShare.None)) {
                for (int i = 0; i < 10000; i++) {
                    Marshal.WriteInt32(pRead, 0); stream.Read(buffer, buffer.Length, pRead); int count = Marshal.ReadInt32(pRead);
                    if (count <= 0) break; output.Write(buffer, 0, count);
                }
            }
        } finally { Marshal.FreeHGlobal(pRead); }
    }
}
'@
}
$builtNatively = $false
try {
    $image = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
    $image.FileSystemsToCreate = 3
    $image.VolumeName = 'CIDATA'
    $image.Root.AddTree($staging, $false)
    $result = $image.CreateResultImage()
    [NativeSeedIsoWriter]::Save($result.ImageStream, $seed)
    $builtNatively = $true
} catch {
    if (Get-Command xorriso -ErrorAction SilentlyContinue) { & xorriso -as mkisofs -V CIDATA -J -R -o $seed $staging; if ($LASTEXITCODE -ne 0) { throw } }
    else { throw "Native IMAPI2 build failed and xorriso is unavailable: $($_.Exception.Message)" }
}
if (-not (Test-Path $seed) -or (Get-Item $seed).Length -le 0) { throw 'seed.iso was not created or is empty.' }
$bytes = [IO.File]::ReadAllBytes($seed)
$label = if ($bytes.Length -ge 32800) { [Text.Encoding]::ASCII.GetString($bytes, 32808, 32).Trim() } else { '' }
Write-Output "SEED_ISO=$seed"
Write-Output "SEED_BYTES=$((Get-Item $seed).Length)"
Write-Output "CIDATA_LABEL=$label"
Write-Output "BUILDER=$([string]$(if($builtNatively){'IMAPI2'}else{'xorriso-fallback'}))"

Expand-VirtualDisk
if ($Attach) {
    if (-not $VmxPath -or -not (Test-Path $VmxPath)) { throw '-Attach requires an existing -VmxPath.' }
    $vmxLines = @(Get-Content -LiteralPath $VmxPath -Encoding ASCII | Where-Object { $_ -notmatch '^\s*ide1:0\.' })
    $vmxLines += "ide1:0.fileName = `"$seed`""
    $vmxLines += 'ide1:0.deviceType = "cdrom-image"'
    $vmxLines += 'ide1:0.present = "TRUE"'
    [IO.File]::WriteAllLines($VmxPath, $vmxLines, [Text.Encoding]::ASCII)
    Write-Output "ATTACHED_VMX=$VmxPath"
}
Wait-ForSeal
