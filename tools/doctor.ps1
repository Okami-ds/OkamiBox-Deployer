<#
.SYNOPSIS
    部署器环境自检（PC 端）：在装到相机之前，先把"能不能装"这件事查清楚。

.DESCRIPTION
    为什么需要它：装机失败最常见的原因不是代码，而是**环境**——
      没装 adb / adb 是别的工具链的旧版本 / 没有 .NET Framework 4.x（WPF 界面起不来）/
      仓库里的 payload 源文件不齐（clone 不全或被 .gitignore 挡掉）/ 启动器 exe 丢了。
    这些都能在插相机之前查出来，而且每条都给可执行的补救办法，不用猜。

    检查项：
      1. Windows / PowerShell 版本、是否 64 位
      2. .NET Framework 4.x（启动器与 WPF 界面依赖）
      3. adb：定位结果 + adb version
      4. 启动器 exe：dist\OkamiBoxDeployer.exe 是否存在、是不是 PE
      5. 清单完整性：deploy\manifest.json 能解析，且所有 required=true 的源文件都在
      6. 生成物新鲜度：install-manifest.g.ps1 记录的 manifest-sha256 与当前 manifest.json 一致
      7. 设备：adb devices（没设备只算警告 —— 自检可以在插相机之前跑）

    退出码：0 = 全部通过（可以有警告）；1 = 有失败项。

.EXAMPLE
    # 双击部署器前先跑一遍
    powershell -ExecutionPolicy Bypass -File tools\doctor.ps1

.EXAMPLE
    # 只看结果，不看细节；或给 GUI/CI 用的 JSON
    powershell -ExecutionPolicy Bypass -File tools\doctor.ps1 -Quiet
    powershell -ExecutionPolicy Bypass -File tools\doctor.ps1 -Json
#>
[CmdletBinding()]
param(
    [string]$Repo = '',
    [string]$AdbPath = '',
    [string]$Serial = '',
    [switch]$Quiet,
    [string]$CloudManifest = '',   # 默认指向 public 部署器仓库的 latest okbox.json
    [switch]$Json
)

$ErrorActionPreference = 'Continue'

if ([string]::IsNullOrWhiteSpace($Repo)) {
    $Repo = Split-Path -Parent $PSScriptRoot
    # 部署器仓库根目录下有 deploy\ 与 tools\;若脚本被放在别处，向上最多找两层
    if (-not (Test-Path -LiteralPath (Join-Path $Repo 'deploy\manifest.json'))) {
        $up = Split-Path -Parent $Repo
        if (Test-Path -LiteralPath (Join-Path $up 'deploy\manifest.json')) { $Repo = $up }
    }
}
. (Join-Path $PSScriptRoot 'adb-find.ps1')

$script:checks = New-Object System.Collections.Generic.List[object]

function Add-Check {
    param(
        [string]$Id,
        [string]$Title,
        [ValidateSet('ok', 'warn', 'fail')][string]$State,
        [string]$Detail = '',
        [string]$Fix = ''
    )
    $script:checks.Add([pscustomobject]@{ Id = $Id; Title = $Title; State = $State; Detail = $Detail; Fix = $Fix })
    if (-not $Quiet -and -not $Json) {
        $mark = switch ($State) { 'ok' { '[ OK ]' } 'warn' { '[WARN]' } default { '[FAIL]' } }
        $color = switch ($State) { 'ok' { 'Green' } 'warn' { 'Yellow' } default { 'Red' } }
        Write-Host ("{0} {1,-28} {2}" -f $mark, $Id, $Title) -ForegroundColor $color
        if ($Detail) { Write-Host ("       {0}" -f $Detail) -ForegroundColor DarkGray }
        if ($State -ne 'ok' -and $Fix) { Write-Host ("       补救: {0}" -f $Fix) -ForegroundColor Yellow }
    }
}

if (-not $Quiet -and -not $Json) {
    Write-Host ''
    Write-Host '============================================================' -ForegroundColor Cyan
    Write-Host ' OkamiBox 部署器 · 环境自检' -ForegroundColor Cyan
    Write-Host '============================================================' -ForegroundColor Cyan
    Write-Host ("  仓库: {0}" -f $Repo)
    Write-Host ''
}

# ---------------------------------------------------------------- 1. 系统 ----
$os = [System.Environment]::OSVersion.Version
$is64 = [Environment]::Is64BitOperatingSystem
$psv = $PSVersionTable.PSVersion
if ($os.Major -ge 10) {
    Add-Check 'SYS-OS' 'Windows 10/11' 'ok' ("{0} (build {1})" -f $os.VersionString, $os.Build)
} elseif ($os.Major -eq 6 -and $os.Minor -ge 2) {
    Add-Check 'SYS-OS' 'Windows 10/11' 'warn' ("检测到 {0}：.NET 与 WPF 可能不完整" -f $os.VersionString) '建议在 Windows 10/11 上运行部署器'
} else {
    Add-Check 'SYS-OS' 'Windows 10/11' 'fail' ("检测到 {0}" -f $os.VersionString) '部署器只支持 Windows 10/11'
}
Add-Check 'SYS-PS' 'PowerShell 5.1+' $(if ($psv.Major -ge 5) { 'ok' } else { 'fail' }) ("{0}" -f $psv) '用 Windows 自带的 powershell.exe（5.1）运行'
if (-not $is64) { Add-Check 'SYS-64' '64 位系统' 'warn' '32 位系统：大文件 push 会更慢' '' }

# ------------------------------------------------------------- 2. .NET 4.x ----
$rel = $null
try { $rel = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\NET Framework Setup\NDP\v4\Full' -ErrorAction Stop).Release } catch { $rel = $null }
if ($rel -and $rel -ge 528040) {
    Add-Check 'DOTNET' '.NET Framework 4.8+' 'ok' ("Release={0}" -f $rel)
} elseif ($rel) {
    Add-Check 'DOTNET' '.NET Framework 4.8+' 'warn' ("Release={0}（低于 4.8）" -f $rel) '启动器 exe 与 WPF 界面需要 .NET Framework 4.8；也可直接用 deploy\OkamiBoxDeployer.cmd'
} else {
    Add-Check 'DOTNET' '.NET Framework 4.8+' 'fail' '未检测到 .NET Framework 4.x' '安装 .NET Framework 4.8（Windows 10/11 一般自带）；或改用 deploy\OkamiBoxDeployer.cmd'
}

# ----------------------------------------------------------------- 3. adb ----
$adb = Find-OkAdbPath -Explicit $AdbPath -Repo $Repo
if ($adb) {
    $ver = ''
    try { $ver = ((& $adb version 2>&1) | Select-Object -First 1) } catch { $ver = '' }
    if ($ver -match 'Android Debug Bridge') {
        Add-Check 'ADB' 'adb 可用' 'ok' ("{0}`n       {1}" -f $adb, $ver)
    } else {
        Add-Check 'ADB' 'adb 可用' 'warn' ("{0}（版本信息读不到：{1}）" -f $adb, $ver) '确认这个 adb.exe 能正常运行：cmd 里执行 adb version'
    }
} else {
    Add-Check 'ADB' 'adb 可用' 'fail' '没找到 adb' (Get-OkAdbNotFoundHint -Repo $Repo)
}

# -------------------------------------------------------------- 4. 启动器 ----
$exe = Join-Path $Repo 'dist\OkamiBoxDeployer.exe'
if (Test-Path -LiteralPath $exe) {
    $len = (Get-Item -LiteralPath $exe).Length
    $head = ''
    try { $head = [System.Text.Encoding]::ASCII.GetString([System.IO.File]::ReadAllBytes($exe)[0..1]) } catch { $head = '' }
    if ($head -eq 'MZ') {
        Add-Check 'LAUNCHER' '启动器 exe' 'ok' ("{0}（{1} 字节）" -f $exe, $len)
    } else {
        Add-Check 'LAUNCHER' '启动器 exe' 'fail' ("{0} 不是有效 PE（头={1}）" -f $exe, $head) '用 README 里的 csc 命令重建：csc /target:winexe /out:dist\OkamiBoxDeployer.exe deploy\launcher\DeployerLauncher.cs'
    }
} else {
    Add-Check 'LAUNCHER' '启动器 exe' 'warn' '没有 dist\OkamiBoxDeployer.exe' '可直接用 deploy\OkamiBoxDeployer.cmd，或按 README 用 csc 生成 exe'
}

# ------------------------------------------------------------ 5. 清单完整性 ---
$manifestPath = Join-Path $Repo 'deploy\manifest.json'
$manifest = $null
if (Test-Path -LiteralPath $manifestPath) {
    try {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        Add-Check 'MANIFEST' '清单可解析' 'ok' ("revision={0}, files={1}" -f $manifest.manifestRevision, @($manifest.files).Count)
    } catch {
        Add-Check 'MANIFEST' '清单可解析' 'fail' ("解析失败：{0}" -f $_.Exception.Message) 'deploy\manifest.json 被改坏了；从 git 恢复：git checkout -- deploy/manifest.json'
    }
} else {
    Add-Check 'MANIFEST' '清单可解析' 'fail' '找不到 deploy\manifest.json' '确认在仓库根目录运行，或 clone 完整仓库（deploy\ 是必需目录）'
}

if ($manifest) {
    $missing = New-Object System.Collections.Generic.List[string]
    foreach ($f in @($manifest.files)) {
        if (-not $f.required) { continue }
        $src = Join-Path $Repo ($f.src -replace '/', '\')
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { $missing.Add(('{0} -> {1}' -f $f.id, $f.src)) }
    }
    if ($missing.Count -eq 0) {
        Add-Check 'PAYLOAD' '必需源文件齐全' 'ok' ("{0} 个 required 条目全部存在" -f @($manifest.files | Where-Object { $_.required }).Count)
    } else {
        Add-Check 'PAYLOAD' '必需源文件齐全' 'fail' (($missing -join "`n       ")) '缺的是构建产物或仓库文件：二进制用 tools\build.ps1 产出；仓库文件缺失说明 clone 不完整'
    }
}

# ------------------------------------------------------------ 6. 生成物新鲜度 --
$gen = Join-Path $Repo 'deploy\gen\generated\install-manifest.g.ps1'
if ((Test-Path -LiteralPath $gen) -and (Test-Path -LiteralPath $manifestPath)) {
    $recorded = ''
    foreach ($ln in (Get-Content -LiteralPath $gen -Encoding UTF8 -TotalCount 20)) {
        if ($ln -match 'manifest-sha256:\s*([0-9a-f]{64})') { $recorded = $Matches[1]; break }
    }
    $actual = (Get-FileHash -LiteralPath $manifestPath -Algorithm SHA256).Hash.ToLower()
    if ($recorded -eq $actual) {
        Add-Check 'GEN' '生成物与清单一致' 'ok' ('sha256=' + $actual.Substring(0, 16) + '…')
    } elseif (-not $recorded) {
        Add-Check 'GEN' '生成物与清单一致' 'warn' '生成物里找不到 manifest-sha256' '重新生成：powershell -File deploy\gen\generate.ps1'
    } else {
        Add-Check 'GEN' '生成物与清单一致' 'fail' ("清单 {0}… ≠ 生成物 {1}…" -f $actual.Substring(0, 16), $recorded.Substring(0, 16)) '清单改过但没重新生成：powershell -File deploy\gen\generate.ps1'
    }
} else {
    Add-Check 'GEN' '生成物与清单一致' 'warn' '没有 deploy\gen\generated\install-manifest.g.ps1' '运行 powershell -File deploy\gen\generate.ps1'
}

# ---------------------------------------------------------------- 7. 设备 ----
if ($adb) {
    $out = ''
    try { $out = ((& $adb devices 2>&1) -join "`n") } catch { $out = '' }
    $devs = @()
    foreach ($ln in ($out -split "`r?`n")) {
        if ($ln -match '^([A-Za-z0-9_\-]+)\s+(device|offline|unauthorized)$') {
            $devs += [pscustomobject]@{ Serial = $Matches[1]; State = $Matches[2] }
        }
    }
    $ready = @($devs | Where-Object { $_.State -eq 'device' })
    if ($ready.Count -eq 0) {
        Add-Check 'DEVICE' '相机已连接' 'warn' ($(if ($devs.Count -eq 0) { 'adb devices 为空' } else { '设备状态：' + (($devs | ForEach-Object { "$($_.Serial)($($_.State))" }) -join ', ') })) '插 USB → 相机上允许 USB 调试；掉线时扣电池再装回（这台机器实测会整块从 PnP 消失）'
    } else {
        $pick = $ready[0].Serial
        if ($Serial) { $pick = $Serial }
        $model = ''
        try { $model = ((& $adb -s $pick shell getprop ro.product.model 2>&1) -join '').Trim() } catch { $model = '' }
        Add-Check 'DEVICE' '相机已连接' 'ok' ("{0}{1}" -f $pick, $(if ($model) { "（$model）" } else { '' }))
    }
} else {
    Add-Check 'DEVICE' '相机已连接' 'warn' 'adb 不可用，跳过设备检查' ''
}
# ---------------------------------------------------------------- 8. 云端 ----
# 云端通道 = GitHub Releases（public 仓库）。这里查两件事：
#   ① 清单取得到、解析得出来（部署器靠它决定装哪一版）
#   ② 载荷 URL 的 Range 可用、大小与清单一致（分块下载的前提）
# 任一失败都不影响"本地装机"，所以状态是 warn/fail 里较轻的那个：
#   清单取不到 → warn（离线也能装本地包）；清单能取但载荷大小对不上 → fail（发布物坏了）
if (-not $CloudManifest) {
    $CloudManifest = 'https://github.com/Okami-ds/OkamiBox-Deployer/releases/latest/download/okbox.json'
}
$cloudDl = Join-Path $PSScriptRoot 'lib\cloud-dl.ps1'
if (Test-Path -LiteralPath $cloudDl) {
    . $cloudDl
    try {
        $cm = Get-OkCloudManifest -Url $CloudManifest
        $pkg = $cm.package
        if (-not $pkg -or -not $pkg.url) { throw '清单里没有 package.url' }
        Add-Check 'CLOUD' '云端清单' 'ok' ("build_id={0}  channel={1}  {2}" -f $cm.build_id, $cm.channel, $CloudManifest)
        try {
            $remoteSize = Get-OkRemoteSize -Url ([string]$pkg.url)
            if ($remoteSize -eq [int64]$pkg.size) {
                Add-Check 'CLOUD-ASSET' '载荷大小与清单一致' 'ok' ("{0:N0} 字节（Range 可用）" -f $remoteSize)
            } elseif ($remoteSize -lt 0) {
                Add-Check 'CLOUD-ASSET' '载荷大小与清单一致' 'warn' 'Range 读不到大小（可能被代理拦截）' '内网/代理环境可先用网盘直链或本地 build\ 目录装机'
            } else {
                Add-Check 'CLOUD-ASSET' '载荷大小与清单一致' 'fail' ("清单 {0} ≠ 实际 {1}" -f $pkg.size, $remoteSize) '发布物与清单不一致：重跑 tools\publish.ps1 重新上传'
            }
        } catch {
            Add-Check 'CLOUD-ASSET' '载荷大小与清单一致' 'warn' ("拿不到载荷大小：{0}" -f $_.Exception.Message) '检查网络；离线时用本地 build\ 目录装机'
        }
    } catch {
        Add-Check 'CLOUD' '云端清单' 'warn' ("取不到清单：{0}" -f $_.Exception.Message) '离线也能装本地包；要联网装就把 -CloudManifest 指到正确地址'
    }
} else {
    Add-Check 'CLOUD' '云端清单' 'warn' '没有 tools\lib\cloud-dl.ps1（老版本仓库）' '从 git 更新仓库后重试'
}


# ---------------------------------------------------------------- 汇总 ----
$fail = @($script:checks | Where-Object { $_.State -eq 'fail' }).Count
$warn = @($script:checks | Where-Object { $_.State -eq 'warn' }).Count
$ok = @($script:checks | Where-Object { $_.State -eq 'ok' }).Count

if ($Json) {
    [pscustomobject]@{
        repo    = $Repo
        adb     = $adb
        ok      = $ok
        warn    = $warn
        fail    = $fail
        checks  = $script:checks
    } | ConvertTo-Json -Depth 6
} elseif (-not $Quiet) {
    Write-Host ''
    Write-Host '---------------- 汇总 ----------------'
    Write-Host ("  通过 {0} · 警告 {1} · 失败 {2}" -f $ok, $warn, $fail) -ForegroundColor $(if ($fail -gt 0) { 'Red' } elseif ($warn -gt 0) { 'Yellow' } else { 'Green' })
    if ($fail -gt 0) {
        Write-Host ''
        Write-Host '必须先解决失败项才能装机：' -ForegroundColor Red
        foreach ($c in ($script:checks | Where-Object { $_.State -eq 'fail' })) {
            Write-Host ("  - {0}：{1}" -f $c.Id, $c.Title) -ForegroundColor Red
            if ($c.Fix) { Write-Host ("    补救: {0}" -f $c.Fix) -ForegroundColor Yellow }
        }
    } elseif ($warn -gt 0) {
        Write-Host '  警告项不阻塞装机（例如相机没插），需要时按提示处理。' -ForegroundColor Yellow
    } else {
        Write-Host '  环境就绪，可以双击部署器装机。' -ForegroundColor Green
    }
    Write-Host ''
}

if ($fail -gt 0) { exit 1 } else { exit 0 }
