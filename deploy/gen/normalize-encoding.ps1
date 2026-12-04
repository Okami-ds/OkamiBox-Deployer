# ============================================================================
# deploy/gen/normalize-encoding.ps1 —— 仓库编码归一（幂等）
#
#   * 所有 .ps1 / .psm1：UTF-8 **带 BOM**（Windows PowerShell 5.1 只有识别 BOM 才按 UTF-8 解析，
#     否则会把中文按 ANSI 读成乱码）。
#   * 所有 .sh / .json / .md / .cmd：UTF-8 **无 BOM**，且 .sh/.cmd 行尾统一 LF
#     （.sh 带 CRLF 在设备上会 `: not found`）。
#
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File deploy\gen\normalize-encoding.ps1 [-Check]
# ============================================================================
[CmdletBinding()]
param(
    [string[]]$Path,
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\common.ps1')

$repo = Get-OkRepoRoot
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

if (-not $Path -or $Path.Count -eq 0) {
    # 只归一部署器自己的作用域；svc/ tests/ 归各自成员（可在他们那边用 -Path 调用本脚本）
    $roots = @('deploy', 'tools')
    $Path = @()
    foreach ($r in $roots) {
        $p = Join-Path $repo $r
        if (Test-Path -LiteralPath $p) { $Path += (Get-ChildItem -LiteralPath $p -Recurse -File | Select-Object -ExpandProperty FullName) }
    }
}

$psExt = @('.ps1', '.psm1', '.psd1')
$textExt = @('.sh', '.cmd', '.bat', '.json', '.md', '.txt', '.conf', '.service', '.c', '.h')
$changed = New-Object System.Collections.Generic.List[string]
$problems = New-Object System.Collections.Generic.List[string]

# 第三方工具链（zig）与构建产物不归本脚本管：绝不改动，避免破坏下载下来的工具链
$excludePatterns = @('\tools\zig\', '\build\', '\.git\', '\tools\sysroot\', '\sysroot\')
foreach ($f in $Path) {
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { continue }
    $normFull = $f.Replace('/', '\')
    $skip = $false
    foreach ($pat in $excludePatterns) { if ($normFull -like "*$pat*") { $skip = $true; break } }
    if ($skip) { continue }
    $ext = [System.IO.Path]::GetExtension($f).ToLowerInvariant()
    if (($psExt -notcontains $ext) -and ($textExt -notcontains $ext)) { continue }
    $bytes = [System.IO.File]::ReadAllBytes($f)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $text = $null
    try { $text = [System.IO.File]::ReadAllText($f, (Get-OkUtf8NoBom)) } catch {
        $problems.Add("$f : 不是合法 UTF-8")
        continue
    }
    if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }

    if ($psExt -contains $ext) {
        if (-not $hasBom) {
            $changed.Add("$f : 补 UTF-8 BOM")
            if (-not $Check) { [System.IO.File]::WriteAllText($f, $text, $utf8Bom) }
        }
        continue
    }
    $norm = $text -replace "`r`n", "`n"
    $wantBom = $false
    $needWrite = $false
    if ($hasBom -ne $wantBom) { $needWrite = $true }
    if ($norm -cne $text) { $needWrite = $true }
    if ($needWrite) {
        $what = @()
        if ($hasBom -ne $wantBom) { $what += '去 BOM' }
        if ($norm -cne $text) { $what += '转 LF' }
        $changed.Add("$f : " + ($what -join ' + '))
        if (-not $Check) { [System.IO.File]::WriteAllText($f, $norm, $utf8NoBom) }
    }
}

if ($problems.Count -gt 0) {
    foreach ($p in $problems) { Write-OkLog error $p }
    exit $script:OkExit.Verify
}
if ($Check -and $changed.Count -gt 0) {
    Write-OkLog error ("需要归一（{0} 个文件）：" -f $changed.Count)
    foreach ($c in $changed) { Write-OkLog error ('  ' + $c) }
    exit $script:OkExit.Verify
}
if ($changed.Count -eq 0) { Write-OkLog info '编码归一：无需改动' }
else { foreach ($c in $changed) { Write-OkLog info $c } }
exit 0
