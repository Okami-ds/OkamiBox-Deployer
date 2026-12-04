<#
.SYNOPSIS
    检查云端是否有比本地更新的构建（读 okbox.json 清单，不下载载荷）。

.DESCRIPTION
    部署器 GUI 的"检查更新"按钮和命令行都用它。只做三件事：
      1. 取清单（默认 public 部署器仓库的 latest okbox.json）
      2. 读出云端 build_id / 大小 / sha256 / 说明
      3. 与本地 build\BUILD_ID 比对，给出结论

    退出码：0 = 已是最新（或本地更新）；10 = 有新版可下；1 = 取清单失败。
    为什么用 10 表示"有新版"：命令行里 `if ($LASTEXITCODE -eq 10)` 比解析文本稳。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\update-check.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\update-check.ps1 -Json
#>
[CmdletBinding()]
param(
    [string]$CloudManifest = 'https://github.com/Okami-ds/OkamiBox-Deployer/releases/latest/download/okbox.json',
    [string]$LocalBuildId = '',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot 'lib\cloud-dl.ps1')

if (-not $LocalBuildId) {
    $bid = Join-Path $repo 'build\BUILD_ID'
    if (Test-Path -LiteralPath $bid) { $LocalBuildId = (Get-Content -LiteralPath $bid -Raw).Trim() }
}

try {
    $cm = Get-OkCloudManifest -Url $CloudManifest
} catch {
    if ($Json) {
        [pscustomobject]@{ ok = $false; error = $_.Exception.Message; manifest = $CloudManifest } | ConvertTo-Json -Depth 4
    } else {
        Write-Host ("[失败] 取清单失败：{0}" -f $_.Exception.Message) -ForegroundColor Red
        Write-Host ("       {0}" -f $CloudManifest) -ForegroundColor DarkGray
    }
    exit 1
}

$remote = [string]$cm.build_id
$pkg = $cm.package

# build_id 形如 20261204-27（日期-序号），必须按数值比，不能只比字符串是否相等：
# 否则本地 20261204-29 会被判成"云端有新版"（曾经就是这么错的）。
function ConvertTo-BuildKey([string]$id) {
    if ($id -match '^(\d{8})-(\d+)$') { return [int64]$Matches[1] * 1000 + [int64]$Matches[2] }
    return [int64]-1
}
$kmLocal = ConvertTo-BuildKey $LocalBuildId
$kmRemote = ConvertTo-BuildKey $remote
$status = if (-not $LocalBuildId) { 'unknown' }
          elseif ($kmLocal -lt 0 -or $kmRemote -lt 0) { if ($remote -eq $LocalBuildId) { 'same' } else { 'differs' } }
          elseif ($kmRemote -gt $kmLocal) { 'newer' }
          elseif ($kmRemote -eq $kmLocal) { 'same' }
          else { 'local-newer' }

if ($Json) {
    [pscustomobject]@{
        ok        = $true
        status    = $status
        local     = $LocalBuildId
        remote    = $remote
        channel   = [string]$cm.channel
        updated   = [string]$cm.updated
        size      = $pkg.size
        sha256    = $pkg.sha256
        url       = $pkg.url
        notes     = @($cm.notes)
        manifest  = $CloudManifest
    } | ConvertTo-Json -Depth 5
} else {
    Write-Host ''
    Write-Host '== 云端版本' -ForegroundColor Cyan
    Write-Host ("   本地 build_id : {0}" -f $(if ($LocalBuildId) { $LocalBuildId } else { '(读不到 build\BUILD_ID)' }))
    Write-Host ("   云端 build_id : {0}  （{1} 通道，{2}）" -f $remote, $cm.channel, $cm.updated)
    if ($pkg) { Write-Host ("   载荷          : {0:N1} MB  sha256 {1}…" -f ($pkg.size / 1MB), ([string]$pkg.sha256).Substring(0, 16)) }
    if (@($cm.notes).Count -gt 0) {
        Write-Host '   更新说明 :'
        @($cm.notes) | ForEach-Object { Write-Host ("     - " + $_) -ForegroundColor DarkGray }
    }
    Write-Host ''
    switch ($status) {
        'same'        { Write-Host '   ✅ 已是最新（本地与云端 build_id 相同）' -ForegroundColor Green }
        'newer'       { Write-Host '   ⬆ 有新版可下：' -ForegroundColor Yellow; Write-Host ("      {0}" -f $pkg.url) -ForegroundColor Yellow }
        'local-newer' { Write-Host ("   ℹ 本地比云端新（本地 {0} > 云端 {1}）：要发布就跑 tools\publish.ps1" -f $LocalBuildId, $remote) -ForegroundColor DarkYellow }
        'differs'     { Write-Host ("   ? build_id 格式无法比较：本地 {0} / 云端 {1}" -f $LocalBuildId, $remote) -ForegroundColor Yellow }
        default       { Write-Host '   ? 本地没有 build\BUILD_ID，无法比较（仍可下载云端载荷安装）' -ForegroundColor Yellow }
    }
    Write-Host ''
}

if ($status -eq 'newer') { exit 10 } else { exit 0 }
