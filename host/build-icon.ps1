[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutputPath,
    [string]$SourcePng = ''
)
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName System.Drawing

if (-not $SourcePng) {
    $candidates = @(
        (Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\agyguard-icon.png'),
        (Join-Path $PSScriptRoot 'assets\agyguard-icon.png')
    )
    $SourcePng = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
}

function Resize-PngBytes([System.Drawing.Image]$SrcImg, [int]$Size) {
    $bmp = [System.Drawing.Bitmap]::new($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $g.Clear([System.Drawing.Color]::Transparent)
        $g.DrawImage($SrcImg, 0, 0, $Size, $Size)
        $ms = [System.IO.MemoryStream]::new()
        try {
            $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            return ,$ms.ToArray()
        } finally { $ms.Dispose() }
    } finally {
        $g.Dispose()
        $bmp.Dispose()
    }
}

$sizes = @(16, 32, 48, 64, 128, 256)
$frames = @()

if ($SourcePng -and (Test-Path -LiteralPath $SourcePng -PathType Leaf)) {
    $srcImg = [System.Drawing.Image]::FromFile($SourcePng)
    try {
        foreach ($sz in $sizes) {
            $frames += [pscustomobject]@{ Size = $sz; Data = (Resize-PngBytes $srcImg $sz) }
        }
    } finally { $srcImg.Dispose() }
} else {
    throw "Source icon PNG not found. Expected assets\agyguard-icon.png."
}

$outDir = Split-Path -Parent $OutputPath
if ($outDir -and -not (Test-Path -LiteralPath $outDir)) {
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
}

$fs = [System.IO.File]::Open($OutputPath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write)
$bw = [System.IO.BinaryWriter]::new($fs)
try {
    $bw.Write([uint16]0)
    $bw.Write([uint16]1)
    $bw.Write([uint16]$frames.Count)
    $offset = 6 + (16 * $frames.Count)
    foreach ($f in $frames) {
        $dim = if ($f.Size -ge 256) { [byte]0 } else { [byte]$f.Size }
        $bw.Write($dim)
        $bw.Write($dim)
        $bw.Write([byte]0)
        $bw.Write([byte]0)
        $bw.Write([uint16]1)
        $bw.Write([uint16]32)
        $bw.Write([uint32]$f.Data.Length)
        $bw.Write([uint32]$offset)
        $offset += $f.Data.Length
    }
    foreach ($f in $frames) {
        $bw.Write($f.Data)
    }
} finally {
    $bw.Dispose()
    $fs.Dispose()
}
Write-Output "ICON_BUILT: $OutputPath (sizes=$($sizes -join ','))"
