<#
.SYNOPSIS
    由相机产品图生成 Windows 应用图标（.ico），供部署器 exe 与 WPF 窗口使用。

.DESCRIPTION
    为什么用脚本而不是手工存一个 ico：
      · 图标要 7 个尺寸（16/24/32/48/64/128/256），手工做必然漏；
      · 产品图是 620×412 的横图，直接缩放会被压扁 —— 必须先**裁掉透明边**再等比放进正方形；
      · exe 的图标（explorer/任务栏）来自 /win32icon，WPF 窗口图标要单独设，两者共用同一个 ico。

    产物：deploy\launcher\app.ico（多尺寸，PNG 压缩条目，Vista+ 支持）

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File deploy\launcher\make-icon.ps1
#>
[CmdletBinding()]
param(
    [string]$Source = '',
    [string]$Out = '',
    [int[]]$Sizes = @(16, 24, 32, 48, 64, 128, 256),
    [double]$PadRatio = 0.06
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

$deployDir = Split-Path -Parent $PSScriptRoot       # deploy\
if (-not $Source) { $Source = Join-Path $deployDir 'ui\assets\action5pro.png' }
if (-not $Out) { $Out = Join-Path $PSScriptRoot 'app.ico' }
if (-not (Test-Path -LiteralPath $Source)) { throw "找不到源图：$Source" }

$src = [System.Drawing.Bitmap]::FromFile((Resolve-Path -LiteralPath $Source).Path)
try {
    # ---- 1. 找非透明像素的外接矩形（产品图四周有透明留白，直接缩放会显得很小）
    $minX = $src.Width; $minY = $src.Height; $maxX = -1; $maxY = -1
    for ($y = 0; $y -lt $src.Height; $y++) {
        for ($x = 0; $x -lt $src.Width; $x++) {
            if ($src.GetPixel($x, $y).A -gt 8) {
                if ($x -lt $minX) { $minX = $x }
                if ($x -gt $maxX) { $maxX = $x }
                if ($y -lt $minY) { $minY = $y }
                if ($y -gt $maxY) { $maxY = $y }
            }
        }
    }
    if ($maxX -lt 0) { throw '源图是全透明的' }
    $cropW = $maxX - $minX + 1
    $cropH = $maxY - $minY + 1
    Write-Host ("  源图 {0}×{1}，有效区域 {2}×{3}（x={4},y={5}）" -f $src.Width, $src.Height, $cropW, $cropH, $minX, $minY)

    # ---- 2. 每个尺寸：正方形画布 + 等比缩放 + 居中 + 透明背景
    $pngs = @()
    foreach ($s in $Sizes) {
        $bmp = New-Object System.Drawing.Bitmap($s, $s, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        try {
            $g.Clear([System.Drawing.Color]::Transparent)
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::HighQuality
            $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality

            $pad = [int][Math]::Round($s * $PadRatio)
            $box = $s - 2 * $pad
            $scale = [Math]::Min($box / $cropW, $box / $cropH)
            $dw = [int][Math]::Round($cropW * $scale)
            $dh = [int][Math]::Round($cropH * $scale)
            $dx = [int](($s - $dw) / 2)
            $dy = [int](($s - $dh) / 2)

            $destRect = New-Object System.Drawing.Rectangle($dx, $dy, $dw, $dh)
            $srcRect = New-Object System.Drawing.Rectangle($minX, $minY, $cropW, $cropH)
            $g.DrawImage($src, $destRect, $srcRect, [System.Drawing.GraphicsUnit]::Pixel)
        } finally { $g.Dispose() }

        $ms = New-Object System.IO.MemoryStream
        $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
        $pngs += [pscustomobject]@{ Size = $s; Bytes = $ms.ToArray() }
        $ms.Dispose()
        $bmp.Dispose()
    }

    # ---- 3. 写 ICO（ICONDIR + ICONDIRENTRY[] + PNG 数据；256 用 0 表示）
    $fs = [System.IO.File]::Create($Out)
    $bw = New-Object System.IO.BinaryWriter($fs)
    try {
        $bw.Write([uint16]0)                 # reserved
        $bw.Write([uint16]1)                 # type = icon
        $bw.Write([uint16]$pngs.Count)
        $offset = 6 + 16 * $pngs.Count
        foreach ($p in $pngs) {
            $dim = if ($p.Size -ge 256) { 0 } else { $p.Size }
            $bw.Write([byte]$dim)            # width
            $bw.Write([byte]$dim)            # height
            $bw.Write([byte]0)               # palette
            $bw.Write([byte]0)               # reserved
            $bw.Write([uint16]1)             # planes
            $bw.Write([uint16]32)            # bpp
            $bw.Write([uint32]$p.Bytes.Length)
            $bw.Write([uint32]$offset)
            $offset += $p.Bytes.Length
        }
        foreach ($p in $pngs) { $bw.Write($p.Bytes) }
    } finally { $bw.Close(); $fs.Close() }
} finally { $src.Dispose() }

$ico = Get-Item -LiteralPath $Out
Write-Host ("  已生成 {0}（{1:N1} KB，{2} 个尺寸：{3}）" -f $ico.FullName, ($ico.Length / 1KB), $Sizes.Count, ($Sizes -join '/')) -ForegroundColor Green

# 自检：能被 System.Drawing 读回才算真的合法
$back = New-Object System.Drawing.Icon($Out)
Write-Host ("  回读校验：{0}×{1}" -f $back.Width, $back.Height) -ForegroundColor DarkGray
$back.Dispose()
