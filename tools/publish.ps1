<#
.SYNOPSIS
    OkamiBox 发布到"自己的一套"云端通道 —— GitHub Releases（真直链、无签名过期、零服务器）。

.DESCRIPTION
    为什么不复用 BBUI 的 pan.rovnb.xyz（2026-12-04 实测结论）：
      · 下载通道（/d/ 302 签名）可用，但上传（WebDAV PUT）已 405 —— 后端被挂成只读；
      · 清单站点 bbui.rovnb.xyz/json3 是 BBUI 自己的版本号，混放会互相踩；
      · 那套要服务器权限才能加子域，而 GitHub Releases 用现有 repo 就能立刻跑通。

    GitHub Releases 的优点：
      · 稳定清单地址：https://github.com/<owner>/<repo>/releases/latest/download/okbox.json
      · 资产地址确定：https://github.com/<owner>/<repo>/releases/download/<tag>/<file>
      · 下载 302 到 objects.githubusercontent.com（支持 Range，分块下载照样能用）
      · 无需额外凭据：用已有的 git 凭据（token 只在内存里，不落盘、不打印）

    产物（每次发布）：
      okbox-payload-<build_id>.zip      安装载荷（deploy/ + tools/ + build/）
      okbox-payload-<build_id>.zip.sha256
      okbox.json                        清单（部署器读它决定装什么）

.EXAMPLE
    # 干跑：只打印将要发布什么，不动 GitHub
    powershell -ExecutionPolicy Bypass -File tools\publish.ps1 -Channel main -DryRun

.EXAMPLE
    # 真发布（会先跑 package.ps1 打包）
    powershell -ExecutionPolicy Bypass -File tools\publish.ps1 -Channel main -Notes "文件管理存储卷动态探测"

.EXAMPLE
    # 实验通道（标记 prerelease，不进 latest）
    powershell -ExecutionPolicy Bypass -File tools\publish.ps1 -Channel exp -Prerelease
#>
[CmdletBinding()]
param(
    [ValidateSet('main', 'exp')][string]$Channel = 'main',
    [string]$Notes = '',
    [string]$DistDir = '',
    [string]$BuildId = '',
    [switch]$SkipPackage,
    [switch]$Prerelease,
    [switch]$DryRun,
    [string]$Token = '',

    # 发布到哪个仓库：**必须是 public**，否则匿名下载会 404（实测：私有仓库的
    # releases/download/<tag>/<file> 匿名 404，带 token 也 404 —— 私有仓库只能走
    # api.github.com/repos/.../releases/assets/<id>）。所以默认发到 public 的部署器仓库。
    [string]$TargetRepo = 'Okami-ds/OkamiBox-Deployer'
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
if (-not $DistDir) { $DistDir = Join-Path $repoRoot 'dist' }

function Write-Step([string]$t) { Write-Host ("== " + $t) -ForegroundColor Cyan }
function Write-Ok([string]$t) { Write-Host ("   " + $t) -ForegroundColor Green }
function Write-Warn2([string]$t) { Write-Host ("   " + $t) -ForegroundColor Yellow }

# ---------------------------------------------------------- 仓库身份与凭据 ----
$remote = (& git -C $repoRoot remote get-url origin 2>$null)
if (-not $remote) { throw '取不到 git remote origin；请先配置远端仓库' }
if ($remote -notmatch 'github\.com[:/](?<owner>[^/]+)/(?<repo>[^/.]+)') {
    throw "origin 不是 GitHub 仓库：$remote"
}
$owner = $Matches['owner']
$repoName = $Matches['repo']
if ($TargetRepo -match '^(?<o>[^/]+)/(?<r>.+)$') { $owner = $Matches['o']; $repoName = $Matches['r'] }
Write-Step ("发布目标 {0}/{1}（{2} 通道）" -f $owner, $repoName, $Channel)

if (-not $Token) {
    $cred = "protocol=https`nhost=github.com`n`n" | git credential fill 2>$null
    $Token = (($cred | Select-String '^password=').Line -replace '^password=', '')
}
if (-not $Token) { throw '取不到 GitHub 凭据（git credential fill 为空）；可用 -Token 显式传入' }
$apiHeaders = @{
    Authorization          = "token $Token"
    'User-Agent'           = 'okami-publish'
    Accept                 = 'application/vnd.github+json'
    'X-GitHub-Api-Version' = '2022-11-28'
}

# ---------------------------------------------------------------- 打包 ----
if (-not $SkipPackage) {
    Write-Step '打包（tools\package.ps1）'
    $pkg = Join-Path $PSScriptRoot 'package.ps1'
    $pkgArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $pkg)
    if ($BuildId) { $pkgArgs += @('-BuildId', $BuildId) }
    $r = & powershell @pkgArgs 2>&1
    $r | Select-Object -Last 6 | ForEach-Object { Write-Host ("   " + $_) -ForegroundColor DarkGray }
    if ($LASTEXITCODE -ne 0) { throw ("package.ps1 失败（exit={0}）" -f $LASTEXITCODE) }
} else {
    Write-Step '跳过打包（-SkipPackage）'
}

# ------------------------------------------------------------ 找产物 ----
$zip = @(Get-ChildItem -LiteralPath $DistDir -Filter 'OkamiBox-*.zip' -File |
         Sort-Object LastWriteTime -Descending) | Select-Object -First 1
if (-not $zip) { throw "dist 里没有 OkamiBox-*.zip；先跑 tools\package.ps1" }
$shaFile = "$($zip.FullName).sha256"
if (-not (Test-Path -LiteralPath $shaFile)) { throw "缺少校验文件：$shaFile" }

$sha = (Get-Content -LiteralPath $shaFile -Raw).Trim().Split(' ')[0].ToLower()
$size = $zip.Length
$buildInfoPath = Join-Path $repoRoot 'build\BUILD_ID'
$realBuildId = if (Test-Path -LiteralPath $buildInfoPath) { (Get-Content -LiteralPath $buildInfoPath -Raw).Trim() } else { '' }
if (-not $realBuildId) { $realBuildId = ($zip.BaseName -replace '^OkamiBox-', '') }
$tag = "okbox-$realBuildId"
$assetName = "okbox-payload-$realBuildId.zip"

$zipUrl = "https://github.com/{0}/{1}/releases/download/{2}/{3}" -f $owner, $repoName, $tag, $assetName
$manifestUrl = "https://github.com/{0}/{1}/releases/latest/download/okbox.json" -f $owner, $repoName

Write-Ok ("产物 {0}（{1:N1} MB）" -f $zip.Name, ($size / 1MB))
Write-Ok ("sha256 {0}" -f $sha)
Write-Ok ("build_id {0}" -f $realBuildId)

# ------------------------------------------------------------- 清单内容 ----
$commit = (& git -C $repoRoot rev-parse --short HEAD 2>$null)
$date = Get-Date -Format 'yyyy-MM-dd'
$notesArray = @()
if ($Notes) { $notesArray = @($Notes -split "`n" | Where-Object { $_.Trim() } | ForEach-Object { $_.Trim() }) }
if ($notesArray.Count -eq 0) {
    $notesArray = @((& git -C $repoRoot log -1 --pretty=%s 2>$null))
}

$manifestObj = [ordered]@{
    schema      = 1
    app         = 'okamibox'
    channel     = $Channel
    build_id    = $realBuildId
    commit      = $commit
    date        = $date
    updated     = (Get-Date).ToString('yyyy-MM-dd HH:mm')
    notes       = $notesArray
    package     = [ordered]@{
        name   = $assetName
        size   = $size
        sha256 = $sha
        url    = $zipUrl
    }
    # 部署器（可选）：有 dist\OkamiBoxDeployer.exe 就带上，方便"先下部署器再装机"
    deployer    = $null
    manifest_url = $manifestUrl
}
$deployerExe = Join-Path $DistDir 'OkamiBoxDeployer.exe'
if (Test-Path -LiteralPath $deployerExe) {
    $manifestObj.deployer = [ordered]@{
        name   = 'OkamiBoxDeployer.exe'
        size   = (Get-Item -LiteralPath $deployerExe).Length
        sha256 = (Get-FileHash -LiteralPath $deployerExe -Algorithm SHA256).Hash.ToLower()
        url    = ("https://github.com/{0}/{1}/releases/download/{2}/OkamiBoxDeployer.exe" -f $owner, $repoName, $tag)
    }
}
$manifestPath = Join-Path $DistDir 'okbox.json'
($manifestObj | ConvertTo-Json -Depth 6) | Set-Content -LiteralPath $manifestPath -Encoding UTF8
Write-Ok ("清单 {0}" -f $manifestPath)

if ($DryRun) {
    Write-Step 'DRY-RUN：以下内容不会真的发到 GitHub'
    Write-Host ("   tag        : {0}" -f $tag)
    Write-Host ("   prerelease : {0}" -f [bool]$Prerelease)
    Write-Host ("   asset      : {0}（{1:N1} MB）" -f $assetName, ($size / 1MB))
    Write-Host ("   清单地址   : {0}" -f $manifestUrl)
    Write-Host ("   资产地址   : {0}" -f $zipUrl)
    Write-Host ''
    Get-Content -LiteralPath $manifestPath -Raw | ForEach-Object { Write-Host $_ -ForegroundColor DarkGray }
    exit 0
}

# --------------------------------------------------------- 建/复用 Release ---
Write-Step ("创建 release {0}" -f $tag)
$body = @{
    tag_name   = $tag
    name       = "OkamiBox {0}（{1}）" -f $realBuildId, $Channel
    body       = ("## OkamiBox {0}`n`n{1}`n`n- build_id: `{2}`n- commit: `{3}`n- sha256: `{4}`n" -f $realBuildId, (($notesArray | ForEach-Object { "- $_" }) -join "`n"), $realBuildId, $commit, $sha)
    draft      = $false
    prerelease = [bool]$Prerelease
} | ConvertTo-Json -Depth 4

$release = $null
try {
    $release = Invoke-RestMethod -Uri ("https://api.github.com/repos/{0}/{1}/releases/tags/{2}" -f $owner, $repoName, $tag) -Headers $apiHeaders -TimeoutSec 30
    Write-Warn2 ("release 已存在，复用（id={0}）" -f $release.id)
} catch {
    try {
        $release = Invoke-RestMethod -Uri ("https://api.github.com/repos/{0}/{1}/releases" -f $owner, $repoName) -Method Post -Headers $apiHeaders -Body $body -ContentType 'application/json' -TimeoutSec 60
        Write-Ok ("已创建 release id={0}" -f $release.id)
    } catch {
        throw ("创建 release 失败：{0}" -f $_.ErrorDetails.Message)
    }
}

# 已存在同名资产要先删（GitHub 不允许覆盖）
$existing = @()
try { $existing = @(Invoke-RestMethod -Uri ("https://api.github.com/repos/{0}/{1}/releases/{2}/assets" -f $owner, $repoName, $release.id) -Headers $apiHeaders -TimeoutSec 30) } catch { }
foreach ($a in $existing) {
    if ($a.name -in @($assetName, "$assetName.sha256", 'okbox.json', 'OkamiBoxDeployer.exe')) {
        try {
            Invoke-RestMethod -Uri ("https://api.github.com/repos/{0}/{1}/releases/assets/{2}" -f $owner, $repoName, $a.id) -Method Delete -Headers $apiHeaders -TimeoutSec 30 | Out-Null
            Write-Warn2 ("删除旧资产 {0}" -f $a.name)
        } catch { Write-Warn2 ("删旧资产失败 {0}：{1}" -f $a.name, $_.Exception.Message) }
    }
}

# --------------------------------------------------------------- 上传资产 ---
function Send-Asset([string]$file, [string]$name) {
    $uploadUrl = $release.upload_url -replace '\{.*\}$', ''
    $uri = "{0}?name={1}" -f $uploadUrl, [System.Uri]::EscapeDataString($name)
    $bytes = [System.IO.File]::ReadAllBytes($file)
    $uh = @{
        Authorization          = "token $Token"
        'User-Agent'           = 'okami-publish'
        Accept                 = 'application/vnd.github+json'
        'Content-Type'         = 'application/octet-stream'
    }
    $resp = Invoke-RestMethod -Uri $uri -Method Post -Headers $uh -Body $bytes -TimeoutSec 600
    Write-Ok ("上传 {0}（{1:N1} MB）→ {2}" -f $name, ($bytes.Length / 1MB), $resp.browser_download_url)
}

Send-Asset $zip.FullName $assetName
Send-Asset $shaFile "$assetName.sha256"
Send-Asset $manifestPath 'okbox.json'
if (Test-Path -LiteralPath $deployerExe) { Send-Asset $deployerExe 'OkamiBoxDeployer.exe' }

Write-Step '完成'
Write-Host ("   清单（部署器读这个）: {0}" -f $manifestUrl) -ForegroundColor Green
Write-Host ("   载荷直链              : {0}" -f $zipUrl) -ForegroundColor Green
Write-Host ''
Write-Host '   验证：' -ForegroundColor DarkGray
Write-Host ("     powershell -File tools\cloud.ps1 -Action manifest -ManifestUrl '{0}'" -f $manifestUrl) -ForegroundColor DarkGray
