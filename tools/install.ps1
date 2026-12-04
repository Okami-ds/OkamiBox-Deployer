# ============================================================================
# tools/install.ps1 —— OkamiBox PC 侧安装器（走 adb，Windows PowerShell 5.1）
#
# 流程：预检 -> 组装 staging -> adb push -> 逐个 chmod 755 回读 -> md5 比对
#        -> 设备侧原子切换（deploy-apply.sh）-> 回读 VERSION/seq -> 自检 -> 结果表
#
# 硬规则：任一步失败立即非零退出，并打印「哪一步 / 哪个文件 / 期望 / 实际 / 怎么自愈」。
#         本脚本没有顶层 exit 0，只有全部成功后才返回 0。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\install.ps1
#   powershell ... -File tools\install.ps1 -Serial <sn> -Start
#   powershell ... -File tools\install.ps1 -Sim -SimDeviceRoot $env:TEMP\okamibox-sim   （演练）
# ============================================================================
[CmdletBinding()]
param(
    [string]$Serial = '',
    [string]$AdbPath = '',
    [string]$Manifest = '',
    [string]$Root = '',
    [int]$Seq = 0,
    [string]$BuildId = '',
    [string]$RemoteStaging = '',
    [string]$OutDir = '',
    [string]$SimDeviceRoot = '',
    [switch]$NoSelfCheck,
    [switch]$NoVerify,
    [switch]$Start,
    [switch]$Force,
    [switch]$DryRun,
    [switch]$Sim,
    [switch]$SkipGenerate,
    [string]$PayloadUrl = '',   # 云端清单(okbox.json)或 zip 直链；给了就从云端拉载荷
    [switch]$VerboseLog
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\deploy\lib\common.ps1')
Set-OkVerbose -On:$VerboseLog

$exitCode = $script:OkExit.Ok
$repo = Get-OkRepoRoot
# ---- 云端载荷（2026-12-04 新增）：payload 不在本地时，从清单下载 + 校验 + 解压，
# 再用解压出来的目录当安装源（这样部署器不必自带二进制，也不用整仓 clone）。
if (-not $PayloadUrl) { $PayloadUrl = $env:OKAMI_PAYLOAD_URL }
if ($PayloadUrl) {
    . (Join-Path $PSScriptRoot 'lib\cloud-dl.ps1')
    $cloudLabel = ''
    $zipUrl = ''
    $sha = ''
    if ($PayloadUrl -match '\.json($|\?)') {
        $cm = Get-OkCloudManifest -Url $PayloadUrl
        if (-not $cm.package -or -not $cm.package.url) { Fail -Message '清单里没有 package.url' -File $PayloadUrl -Expect 'package{url,sha256,size}' -Actual ($cm | ConvertTo-Json -Depth 3) -ExitCode $script:OkExit.Preflight -Remedy '清单格式不对；检查发布脚本 publish.ps1 产出的 okbox.json' }
        $zipUrl = [string]$cm.package.url
        $sha = ([string]$cm.package.sha256).ToLower()
        $cloudLabel = ("清单 {0}（build={1}）" -f $PayloadUrl, $cm.build_id)
    } else {
        $zipUrl = $PayloadUrl
        $cloudLabel = ("直链 {0}" -f $PayloadUrl)
    }
    Write-OkLog info ("云端载荷：{0}" -f $cloudLabel)

    $cacheKey = if ($sha) { $sha.Substring(0, 16) } else { 'adhoc' }
    $cacheDir = Join-Path ([System.IO.Path]::GetTempPath()) ("okamibox-payload-" + $cacheKey)
    $zipPath = Join-Path $cacheDir 'payload.zip'
    $rootDir = Join-Path $cacheDir 'root'
    if (-not (Test-Path -LiteralPath $cacheDir)) { New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null }

    $needDownload = $true
    if ((Test-Path -LiteralPath $zipPath) -and $sha) {
        $cached = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLower()
        if ($cached -eq $sha) {
            Write-OkLog info ("命中本地缓存：{0}" -f $zipPath)
            $needDownload = $false
        }
    }
    if ($needDownload) {
        Write-OkLog info ("开始下载：{0}" -f $zipUrl)
        $dl = Save-OkRemoteFile -Url $zipUrl -Dest $zipPath -Parts 32
        Write-OkLog info ("下载完成：{0:N1} MB / {1:N1} 秒" -f ($dl.Size / 1MB), $dl.Seconds)
    }

    if ($sha) {
        $got = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLower()
        if ($got -ne $sha) {
            Fail -Message '云端载荷 sha256 不符' -File $zipPath -Expect $sha -Actual $got -ExitCode $script:OkExit.Source -Remedy '删掉缓存目录重下；反复不符说明发布物损坏或被改动'
        }
        Write-OkLog info ("sha256 校验通过：{0}…" -f $sha.Substring(0, 16))
    }

    if (Test-Path -LiteralPath $rootDir) { Remove-Item -LiteralPath $rootDir -Recurse -Force }
    Expand-Archive -LiteralPath $zipPath -DestinationPath $rootDir -Force
    if (-not (Test-Path -LiteralPath (Join-Path $rootDir 'deploy\manifest.json'))) {
        Fail -Message '载荷解压后缺少 deploy\manifest.json' -File $rootDir -Expect 'payload 内是仓库布局（build/ deploy/ svc/）' -Actual '缺少 deploy\manifest.json' -ExitCode $script:OkExit.Source -Remedy '重新打包：tools\package.ps1'
    }
    $repo = $rootDir
    Write-OkLog info ("安装源切换为云端载荷：{0}" -f $repo)
}

$reportRows = New-Object System.Collections.Generic.List[object]

try {
    Set-OkStepTotal 10

    # ---------------------------------------------------------------- 1. 清单
    Enter-OkStep 'manifest' -Detail '清单校验 + 落点表（唯一真相源）'
    if (-not $Manifest) { $Manifest = Join-Path $repo 'deploy\manifest.json' }
    $null = Get-OkManifest -Path $Manifest
    if (-not $OutDir) { $OutDir = (Get-OkGeneratedPaths -RepoRoot $repo).Dir }
    if (-not $SkipGenerate) {
        $genArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $repo 'deploy\gen\generate.ps1'), '-ManifestPath', $Manifest)
        if ($OutDir -ne (Get-OkGeneratedPaths -RepoRoot $repo).Dir) { $genArgs += @('-OutDir', $OutDir) }
        $g = Invoke-OkProcess -FilePath (Get-OkPowerShellHost) -Arguments $genArgs -TimeoutSec 120
        Assert-OkProcess -Result $g -What 'deploy/gen/generate.ps1' -File $Manifest -Expect '生成落点表成功' -ExitCode $script:OkExit.Manifest
    } else {
        Write-OkLog warn '跳过生成（-SkipGenerate），将校验现有生成物是否与清单一致'
    }
    $gen = Import-OkGenerated -RepoRoot $repo -OutDir $OutDir -ManifestPath $Manifest
    $genRoot = [string](Get-OkProp (Get-OkProp $gen 'Paths') 'Root' '/blackbox/okamibox')
    if (-not $Root) { $Root = $genRoot }
    if ($Root -match '\s') {
        Fail -Message '安装根不能含空格（设备侧 shell 会截断）' -File $Root -Expect '无空格的路径' -Actual $Root -ExitCode $script:OkExit.Preflight
    }
    $files = @(Get-OkProp $gen 'Files' @())
    Write-OkLog info ("清单 OK：{0} 个文件条目，{1}" -f $files.Count, $Manifest)

    # ------------------------------------------------------------------ 2. 来源
    Enter-OkStep 'source' -Detail '本地源文件存在性 / 类型 / ELF 架构'
    $plan = New-Object System.Collections.Generic.List[object]
    $missingRequired = New-Object System.Collections.Generic.List[string]
    $skippedOptional = New-Object System.Collections.Generic.List[string]
    $totalBytes = 0
    foreach ($f in $files) {
        $id = [string](Get-OkProp $f 'Id')
        $srcRel = [string](Get-OkProp $f 'Src')
        $dst = [string](Get-OkProp $f 'Dst')
        $base = [string](Get-OkProp $f 'Base' 'root')
        $mode = [string](Get-OkProp $f 'Mode')
        $kind = [string](Get-OkProp $f 'Kind')
        $required = [bool](Get-OkProp $f 'Required' $true)
        $overwrite = [bool](Get-OkProp $f 'Overwrite' $true)
        $mirror = [bool](Get-OkProp $f 'Mirror' $false)
        $post = @(Get-OkProp $f 'PostActions' @())
        $src = Join-Path $repo ($srcRel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) {
            if ($required) {
                $missingRequired.Add($id) | Out-Null
                Write-OkLog error ("缺少必需源文件: {0} -> {1}" -f $id, $src)
                continue
            }
            $skippedOptional.Add($id) | Out-Null
            Write-OkLog warn ("可选源文件缺失，跳过: {0} ({1})" -f $id, $src)
            continue
        }
        $size = (Get-Item -LiteralPath $src).Length
        if ($size -le 0) {
            if ($required) {
                $missingRequired.Add("$id（0 字节）") | Out-Null
                Write-OkLog error ("源文件是 0 字节: {0}" -f $src)
                continue
            }
            $skippedOptional.Add($id) | Out-Null
            Write-OkLog warn ("可选源文件 0 字节，跳过: {0}" -f $src)
            continue
        }
        $assertIn = @(Get-OkProp $f 'AssertContains' @())
        $assertNot = @(Get-OkProp $f 'AssertNotContains' @())
        if ($assertIn.Count -gt 0 -or $assertNot.Count -gt 0) {
            [void](Assert-OkFileContract -Path $src -What $id -AssertContains $assertIn -AssertNotContains $assertNot)
            Write-OkLog info ("契约断言通过: {0}（{1} 项必含 / {2} 项禁含）" -f $id, $assertIn.Count, $assertNot.Count)
        }
        if ($kind -eq 'elf') {
            [void](Assert-OkElfAarch64 -Path $src -What $id)
        } elseif ($kind -eq 'sh') {
            [void](Assert-OkShellScript -Path $src -What $id)
        }
        $md5 = Get-OkFileMd5 -Path $src
        $totalBytes += $size
        $plan.Add([pscustomobject]@{
                Id = $id; Src = $src; SrcRel = $srcRel; Dst = $dst; Base = $base; Mode = $mode
                Kind = $kind; Required = $required; Overwrite = $overwrite; Mirror = $mirror
                PostActions = $post; Size = $size; Md5 = $md5
            }) | Out-Null
    }
    if ($missingRequired.Count -gt 0) {
        Fail -Message ('缺少必需源文件（' + $missingRequired.Count + ' 个）：' + ($missingRequired -join ', ')) -Expect '清单里 required=true 的文件都存在且非空' -Actual ('缺失: ' + ($missingRequired -join ', ')) -ExitCode $script:OkExit.Source -Remedy '先跑 tools\build.ps1 产出 build\okamibox；svc/units 等由对应成员产出'
    }
    Write-OkLog info ("待安装 {0} 个文件，共 {1}（跳过可选 {2} 个）" -f $plan.Count, (Format-OkBytes $totalBytes), $skippedOptional.Count)

    # 构建 ID
    if (-not $BuildId) {
        $buildIdSrc = [string](Get-OkProp (Get-OkProp $gen 'Build') 'BuildIdSource' 'build/BUILD_ID')
        $buildIdPath = Join-Path $repo ($buildIdSrc -replace '/', '\')
        if (Test-Path -LiteralPath $buildIdPath) {
            $BuildId = ([System.IO.File]::ReadAllText($buildIdPath, (Get-OkUtf8NoBom))).Trim()
        } elseif (Test-Path -LiteralPath (Join-Path $repo 'build\BUILD_ID')) {
            $BuildId = ([System.IO.File]::ReadAllText((Join-Path $repo 'build\BUILD_ID'), (Get-OkUtf8NoBom))).Trim()
        }
    }
    if (-not $BuildId) {
        Fail -Message '拿不到 build_id' -File 'build/BUILD_ID' -Expect '存在 build_id' -Actual '缺失' -ExitCode $script:OkExit.Source -Remedy '运行 tools\build.ps1（会写 build/BUILD_ID），或用 -BuildId 指定'
    }
    if ($BuildId -notmatch '^[A-Za-z0-9._-]+$') {
        Fail -Message 'build_id 含非法字符' -File 'build/BUILD_ID' -Expect '[A-Za-z0-9._-]+' -Actual $BuildId -ExitCode $script:OkExit.Source
    }
    Write-OkLog info ("build_id=$BuildId")

    # -------------------------------------------------------------------- 3. adb
    Enter-OkStep 'adb' -Detail 'adb 可用性 + 设备在线'
    if ($Sim) {
        if (-not $SimDeviceRoot) { $SimDeviceRoot = Join-Path $env:TEMP 'okamibox-sim\device' }
        New-Item -ItemType Directory -Force -Path $SimDeviceRoot | Out-Null
        $env:FAKE_ADB_DEVICE_ROOT = $SimDeviceRoot
        if (-not $env:FAKE_ADB_SCENARIO) { $env:FAKE_ADB_SCENARIO = 'ok' }
        if (-not $AdbPath) { $AdbPath = Join-Path $repo 'deploy\selftest\fake-adb.ps1' }
        $env:OKAMIBOX_SIM = '1'
        Write-OkLog warn ("仿真模式：设备根={0}（SIM 结果不等于真机结果）" -f $SimDeviceRoot)
    }
    $AdbPath = Resolve-OkAdb -AdbPath $AdbPath
    Write-OkLog info ("adb = {0}" -f $AdbPath)
    $devOut = Invoke-OkAdb -AdbPath $AdbPath -Arguments @('devices') -What 'adb devices' -ExitCode $script:OkExit.Preflight -Remedy '检查 USB 线 / 开发者模式 / adb 驱动'
    $devices = @()
    foreach ($line in ($devOut.Output -split "`r?`n")) {
        if ($line -match '^\s*([^\s]+)\s+(device|offline|unauthorized|recovery|sideload)\s*$') {
            $devices += [pscustomobject]@{ Serial = $Matches[1]; State = $Matches[2] }
        }
    }
    if ($Serial) {
        $match = $devices | Where-Object { $_.Serial -eq $Serial } | Select-Object -First 1
        if (-not $match) {
            Fail -Message '指定的设备不在线' -File $Serial -Expect "adb devices 中存在 $Serial 且状态为 device" -Actual ($(if ($devices.Count -eq 0) { '没有任何设备' } else { ($devices | ForEach-Object { "$($_.Serial)($($_.State))" }) -join ', ' })) -ExitCode $script:OkExit.Preflight -Remedy '重新插拔 / 授权 adb RSA 指纹'
        }
        if ($match.State -ne 'device') {
            Fail -Message "设备状态不是 device" -File $Serial -Expect 'device' -Actual $match.State -ExitCode $script:OkExit.Preflight -Remedy '在设备上点“允许 USB 调试”，或 adb kill-server 重连'
        }
    } else {
        $ready = @($devices | Where-Object { $_.State -eq 'device' })
        if ($ready.Count -eq 0) {
            $actual = if ($devices.Count -eq 0) { 'adb devices 为空' } else { ($devices | ForEach-Object { "$($_.Serial)($($_.State))" }) -join ', ' }
            Fail -Message '没有可用的设备（device 状态）' -File 'adb devices' -Expect '至少一个 device' -Actual $actual -ExitCode $script:OkExit.Preflight -Remedy '插好 USB、开启开发者选项与 USB 调试、确认 adb 版本'
        }
        if ($ready.Count -gt 1) {
            Fail -Message '检测到多台设备，必须用 -Serial 指定' -File 'adb devices' -Expect '唯一 device' -Actual (($ready | ForEach-Object { $_.Serial }) -join ', ') -ExitCode $script:OkExit.Preflight
        }
        $Serial = $ready[0].Serial
    }
    Write-OkLog info ("使用设备 serial={0}" -f $Serial)
    [void](Assert-OkDeviceAlive -AdbPath $AdbPath -Serial $Serial -Stage 'preflight')

    # ----------------------------------------------------------------- 4. 设备
    Enter-OkStep 'device' -Detail '型号与必备工具探针'
    $models = @(Get-OkProp (Get-OkProp $gen 'Device') 'Models' @())
    $props = @(Get-OkProp (Get-OkProp $gen 'Device') 'ModelProps' @('ro.product.model'))
    $modelVals = New-Object System.Collections.Generic.List[string]
    foreach ($p in $props) {
        $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "getprop $p") -What "getprop $p" -ExitCode $script:OkExit.Preflight -NoAssert
        if ($r.ExitCode -eq 0) {
            $v = $r.Output.Trim()
            if ($v) { $modelVals.Add("$p=$v") | Out-Null }
        }
    }
    if ($modelVals.Count -eq 0) {
        Fail -Message '读不到设备型号（getprop 全部失败）' -File 'getprop' -Expect ('能读到 ' + ($props -join '/')) -Actual '无输出' -ExitCode $script:OkExit.Preflight -Remedy '确认设备 shell 可用：adb shell id'
    }
    $modelStr = $modelVals -join ' '
    $modelOk = $false
    foreach ($m in $models) {
        if ($modelStr -match [regex]::Escape($m)) { $modelOk = $true }
    }
    if (-not $modelOk) {
        if ($Force) {
            Write-OkLog warn ("型号不匹配但 -Force 继续：实际 {0}，清单期望 {1}" -f $modelStr, ($models -join '/'))
        } else {
            Fail -Message '设备型号不在清单白名单' -File 'device.models' -Expect ($models -join '/') -Actual $modelStr -ExitCode $script:OkExit.Preflight -Remedy '确认连的是 Action 5 Pro（AC204）；确实要装就加 -Force'
        }
    } else {
        Write-OkLog info ("型号 OK：{0}" -f $modelStr)
    }
    $requiredTools = @(Get-OkProp (Get-OkProp $gen 'Device') 'RequiredTools' @('sh', 'md5sum'))
    $toolCmd = 'for t in ' + ($requiredTools -join ' ') + '; do command -v $t >/dev/null 2>&1 || echo MISSING:$t; done; echo TOOLS_DONE'
    $toolOut = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $toolCmd) -What 'command -v 工具探针' -ExitCode $script:OkExit.Preflight
    $missingTools = @(($toolOut.Output -split "`r?`n") | Where-Object { $_ -match '^MISSING:(.+)$' } | ForEach-Object { $Matches[1] })
    if ($missingTools.Count -gt 0) {
        Fail -Message ('设备缺少必需命令：' + ($missingTools -join ', ')) -File 'device.requiredTools' -Expect ($requiredTools -join ' ') -Actual ('缺失 ' + ($missingTools -join ', ')) -ExitCode $script:OkExit.Preflight -Remedy '系统被裁剪或 PATH 不含 busybox applet；先确认 adb shell 里能跑 sh/md5sum/stat'
    }

    # ------------------------------------------------------------------ 5. 空间
    Enter-OkStep 'space' -Detail '安装根剩余空间'
    $minFree = [long](Get-OkProp (Get-OkProp $gen 'Device') 'MinFreeBytes' 16777216)
    $needBytes = ($totalBytes * 2) + $minFree
    $dfOut = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "df -kP $Root") -What "df -kP $Root" -ExitCode $script:OkExit.Preflight -NoAssert
    $freeKb = -1
    if ($dfOut.ExitCode -eq 0) {
        foreach ($line in ($dfOut.Output -split "`r?`n")) {
            $cols = @($line -split '\s+' | Where-Object { $_ })
            if ($cols.Count -ge 6 -and $cols[3] -match '^\d+$' -and $cols[0] -notmatch '^Filesystem$') {
                $freeKb = [long]$cols[3]
                break
            }
        }
    }
    if ($freeKb -lt 0) {
        # ★ 2026-12-01 修：原来写成 `Select-Object -First 3 -join ' | '`，而 Select-Object
        #   没有 -join 参数 —— 这行只在 df 解析失败时执行，平时不暴露；安装根尚未创建
        #   （首次部署）时 df 必然失败，于是每次都崩在 space 步骤（exit 9）。
        Write-OkLog warn ("df 解析失败（输出：{0}），改为询问父目录" -f ((($dfOut.Output -split "`r?`n") | Select-Object -First 3) -join ' | '))
        $parent = $Root
        while ($parent -match '/' -and $parent -ne '/') { $parent = $parent.Substring(0, $parent.LastIndexOf('/')); if ($parent -eq '') { $parent = '/' } }
        $df2 = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "df -kP $parent") -What "df -kP $parent" -ExitCode $script:OkExit.Preflight -NoAssert
        foreach ($line in ($df2.Output -split "`r?`n")) {
            $cols = @($line -split '\s+' | Where-Object { $_ })
            if ($cols.Count -ge 6 -and $cols[3] -match '^\d+$' -and $cols[0] -notmatch '^Filesystem$') { $freeKb = [long]$cols[3]; break }
        }
    }
    if ($freeKb -lt 0) {
        Fail -Message '读不到剩余空间' -File $Root -Expect 'df -kP 有可用值' -Actual (($dfOut.Output -split "`r?`n") | Select-Object -First 3 | Out-String).Trim() -ExitCode $script:OkExit.Preflight -Remedy '确认 df -kP 在设备上可用；或加 -Force 跳过空间检查'
    }
    $needKb = [long]([math]::Ceiling($needBytes / 1024.0))
    if ($freeKb -lt $needKb) {
        if ($Force) {
            Write-OkLog warn ("空间不足但 -Force 继续：剩余 {0}，需要 {1}" -f (Format-OkBytes ($freeKb * 1024)), (Format-OkBytes $needBytes))
        } else {
            Fail -Message '剩余空间不足' -File $Root -Expect ("至少 " + (Format-OkBytes $needBytes) + "（载荷×2 + 安全余量 " + (Format-OkBytes $minFree) + "）") -Actual ((Format-OkBytes ($freeKb * 1024)) + ' 可用') -ExitCode $script:OkExit.Preflight -Remedy '清理 /blackbox（旧版本/日志/备份）或换更大分区'
        }
    } else {
        Write-OkLog info ("空间 OK：剩余 {0}，需要 {1}" -f (Format-OkBytes ($freeKb * 1024)), (Format-OkBytes $needBytes))
    }

    # ---------------------------------------------------------------- 6. 可写
    Enter-OkStep 'writable' -Detail '目标目录可写（mkdir + test -w + touch 探针）'
    $mk = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "mkdir -p $Root") -What "mkdir -p $Root" -ExitCode $script:OkExit.Preflight -NoAssert
    if ($mk.ExitCode -ne 0) {
        Fail -Message '无法创建安装根目录' -File $Root -Expect 'mkdir -p 成功' -Actual ("exit=$($mk.ExitCode) " + ($mk.Combined.Trim())) -ExitCode $script:OkExit.Preflight -Remedy '确认以 root 运行 adb shell（该机型默认 shell 已是 root）；检查分区是否 ro'
    }
    $tw = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "test -w $Root") -What "test -w $Root" -ExitCode $script:OkExit.Preflight -NoAssert
    if ($tw.ExitCode -ne 0) {
        Fail -Message '安装根不可写' -File $Root -Expect 'test -w 返回 0' -Actual ("test -w 返回 $($tw.ExitCode)（只读挂载或权限不足）") -ExitCode $script:OkExit.Preflight -Remedy 'mount | grep blackbox 确认非 ro；或以 root 执行'
    }
    $probePath = "$Root/.ok-write-probe"
    $tp = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "touch $probePath; echo PROBE=`$?; rm -f $probePath") -What '写探针' -ExitCode $script:OkExit.Preflight -NoAssert
    if ($tp.Combined -notmatch 'PROBE=0') {
        Fail -Message '写探针失败' -File $probePath -Expect 'touch 返回 0' -Actual (($tp.Combined -split "`r?`n") | Select-Object -First 2 | Out-String).Trim() -ExitCode $script:OkExit.Preflight -Remedy '文件系统只读或空间满（写满时 touch 会失败）'
    }

    # ---------------------------------------------------------------- 7. staging
    Enter-OkStep 'staging' -Detail '本地组装 payload 与校验清单'
    # 每次安装用独立的本地暂存目录，放在 TEMP 而不是 build\ 下：
    # 1) 不与 build.ps1 / package.ps1 争抢 build\staging（2026-11-30 实测会 push 失败）；
    # 2) 并发两次安装在两个目录里各玩各的；3) 不弄脏仓库。
    $localStaging = Join-Path $env:TEMP ('okamibox-staging-' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    if (Test-Path -LiteralPath $localStaging) { Remove-Item -LiteralPath $localStaging -Recurse -Force }
    New-Item -ItemType Directory -Force -Path (Join-Path $localStaging 'payload') | Out-Null
    Write-OkTextFile -Path (Join-Path $localStaging 'BUILD_ID') -Text $BuildId
    $payloadMd5Lines = New-Object System.Collections.Generic.List[string]
    foreach ($e in $plan) {
        $rel = if ($e.Base -eq 'abs') { "payload/_abs$($e.Dst)" } else { "payload/$($e.Dst)" }
        $localDst = Join-Path $localStaging ($rel -replace '/', '\')
        $dir = Split-Path -Parent $localDst
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Copy-Item -LiteralPath $e.Src -Destination $localDst -Force
        $copyMd5 = Get-OkFileMd5 -Path $localDst
        if ($copyMd5 -ne $e.Md5) {
            Fail -Message '本地组装时内容变化（复制损坏）' -File $e.Src -Expect $e.Md5 -Actual $copyMd5 -ExitCode $script:OkExit.Source
        }
        $relForMd5 = if ($e.Base -eq 'abs') { "_abs$($e.Dst)" } else { $e.Dst }
        $payloadMd5Lines.Add(("{0}  {1}" -f $e.Md5, $relForMd5)) | Out-Null
    }
    Write-OkTextFile -Path (Join-Path $localStaging 'payload\PAYLOAD.md5') -Text (($payloadMd5Lines -join "`n") + "`n")
    Write-OkTextFile -Path (Join-Path $localStaging 'PAYLOAD.md5') -Text (($payloadMd5Lines -join "`n") + "`n")
    Write-OkLog info ("本地 staging 就绪：{0}（{1} 个文件）" -f $localStaging, $plan.Count)

    if ($DryRun) {
        Write-OkLog warn 'DRY-RUN：预检全部通过，未推送任何文件'
        Write-OkTable -Rows @($plan | ForEach-Object { [pscustomobject]@{ Id = $_.Id; Dst = $_.Dst; Mode = $_.Mode; Size = (Format-OkBytes $_.Size); Md5 = $_.Md5.Substring(0, 8) } }) -Columns @('Id', 'Dst', 'Mode', 'Size', 'Md5') -Title '待安装文件'
        Write-OkLog info ("DRY-RUN 完成，用时 {0}" -f (Get-OkElapsed))
        exit $script:OkExit.Ok
    }

    # 设备暂存目录（固定名，先清空 -> 幂等且不积累垃圾）
    if (-not $RemoteStaging) {
        $incoming = [string](Get-OkProp (Get-OkProp $gen 'Paths') 'IncomingRoot' "$Root/upgrade")
        $RemoteStaging = "$incoming/staging"
    }
    if ($RemoteStaging -match '\s') {
        Fail -Message '暂存目录不能含空格' -File $RemoteStaging -Expect '无空格' -Actual $RemoteStaging -ExitCode $script:OkExit.Preflight
    }
    $rc = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "rm -rf $RemoteStaging; mkdir -p $RemoteStaging/payload") -What "清理并创建暂存目录 $RemoteStaging" -ExitCode $script:OkExit.Transfer
    $dirs = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($e in $plan) {
        $rel = if ($e.Base -eq 'abs') { "payload/_abs$($e.Dst)" } else { "payload/$($e.Dst)" }
        $d = $rel.Substring(0, $rel.LastIndexOf('/'))
        [void]$dirs.Add($d)
    }
    [void]$dirs.Add('payload/deploy')
    $mkCmd = ($dirs | ForEach-Object { "mkdir -p '$RemoteStaging/$_'" }) -join '; '
    Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $mkCmd) -What "创建设备暂存子目录（$($dirs.Count) 个）" -ExitCode $script:OkExit.Transfer | Out-Null

    # ------------------------------------------------------------------- 8. push
    Enter-OkStep 'push' -Detail '逐文件 adb push（先自检暂存完整性）'
    [void](Assert-OkDeviceAlive -AdbPath $AdbPath -Serial $Serial -Stage 'push')
    $missingLocal = New-Object System.Collections.Generic.List[string]
    foreach ($e in $plan) {
        $rel = if ($e.Base -eq 'abs') { "payload/_abs$($e.Dst)" } else { "payload/$($e.Dst)" }
        $lf = Join-Path $localStaging ($rel -replace '/', '\')
        if (-not (Test-Path -LiteralPath $lf -PathType Leaf)) { $missingLocal.Add("$($e.Id) -> $lf") | Out-Null }
    }
    if ($missingLocal.Count -gt 0) {
        Fail -Message ('本地暂存缺文件（组装阶段漏了，拒绝推送半成品）：' + ($missingLocal -join '; ')) -File $localStaging -Expect '所有清单文件都在暂存里' -Actual ($missingLocal -join '; ') -ExitCode $script:OkExit.Source -Remedy '这是部署器缺陷，请带 deploy.log 反馈；不要跳过继续装'
    }
    foreach ($e in $plan) {
        $rel = if ($e.Base -eq 'abs') { "payload/_abs$($e.Dst)" } else { "payload/$($e.Dst)" }
        $localFile = Join-Path $localStaging ($rel -replace '/', '\')
        $remoteFile = "$RemoteStaging/$rel"
        $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('push', $localFile, $remoteFile) -What ("push {0}" -f $e.Id) -File $e.Id -Expect ("推送到 {0}" -f $remoteFile) -ExitCode $script:OkExit.Transfer -NoAssert -TimeoutSec 300
        if ($r.ExitCode -ne 0) {
            $tail = (($r.Combined -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 3) -join ' | '
            Fail -Message 'adb push 失败' -File $e.Src -Expect ("推送到 {0}" -f $remoteFile) -Actual ("exit=$($r.ExitCode) $tail") -ExitCode $script:OkExit.Transfer -Remedy '检查设备存储空间、USB 连接稳定性；大文件可改用网盘载荷（$env:OKAMI_PAYLOAD_URL）'
        }
    }
    # 推 BUILD_ID 与校验清单
    foreach ($pair in @(@('BUILD_ID', 'BUILD_ID'), @('PAYLOAD.md5', 'PAYLOAD.md5'), @('payload\PAYLOAD.md5', 'payload/PAYLOAD.md5'))) {
        $lp = Join-Path $localStaging $pair[0]
        if (Test-Path -LiteralPath $lp) {
            $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('push', $lp, "$RemoteStaging/$($pair[1])") -What "push $($pair[1])" -File $pair[1] -Expect '推送成功' -ExitCode $script:OkExit.Transfer -NoAssert
            if ($r.ExitCode -ne 0) {
                Fail -Message 'adb push 元数据失败' -File $lp -Expect ("推送到 $RemoteStaging/$($pair[1])") -Actual ("exit=$($r.ExitCode)") -ExitCode $script:OkExit.Transfer
            }
        }
    }
    # 设备脚本本身要在暂存里可执行
    Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "chmod 0755 '$RemoteStaging/payload/deploy/deploy-apply.sh' '$RemoteStaging/payload/deploy/deploy-rollback.sh' '$RemoteStaging/payload/deploy/deploy-uninstall.sh'; echo DONE") -What 'chmod 设备脚本' -ExitCode $script:OkExit.Transfer | Out-Null

    # ----------------------------------------------------------------- 9. verify
    Enter-OkStep 'verify' -Detail '逐个 chmod 回读 + md5 比对'
    [void](Assert-OkDeviceAlive -AdbPath $AdbPath -Serial $Serial -Stage 'verify')
    $verified = 0
    foreach ($e in $plan) {
        $rel = if ($e.Base -eq 'abs') { "payload/_abs$($e.Dst)" } else { "payload/$($e.Dst)" }
        $remoteFile = "$RemoteStaging/$rel"
        # 回读用"一条命令三种退路"，不依赖单一 applet 的输出格式：
        #   CHMOD=<码>           chmod 退出码（$? 由设备 sh 展开）
        #   PERM=<值>            stat -c %a 优先；不支持则退化到 ls -ld 的符号权限（-rwxr-xr-x）
        #   MD5=<值>             md5sum 只取第一列，避免路径干扰
        # 这样即使设备上的 stat 是老 busybox（不认 -c %a）、或 ls 别名化，也能回读到权限。
        $cmd = @(
            ('chmod {0} "{1}" 2>&1; echo "CHMOD=$?"' -f $e.Mode, $remoteFile)
            ('p=$(stat -c %a "{1}" 2>/dev/null); if [ -z "$p" ]; then p=$(ls -ld "{1}" 2>/dev/null | cut -c1-10); fi; echo "PERM=$p"' -f $e.Mode, $remoteFile)
            ('m=$(md5sum "{1}" 2>/dev/null | cut -d" " -f1); echo "MD5=$m"' -f $e.Mode, $remoteFile)
        ) -join '; '
        $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $cmd) -What ("chmod/md5 {0}" -f $e.Id) -File $e.Id -Expect ("回读 {0}" -f $remoteFile) -ExitCode $script:OkExit.Verify -NoAssert -TimeoutSec 60
        $text = $r.Combined
        $chmodRc = $null
        $perm = ''
        $md5 = ''
        if ($text -match '(?m)^CHMOD=(\d+)\s*$') { $chmodRc = $Matches[1] }
        foreach ($ln in ($text -split "`r?`n")) {
            if ($ln -match '^PERM=([0-7]{3,4})\s*$') { $perm = $Matches[1] }
            elseif ($ln -match '^PERM=([-dlbcps][rwxsStT-]{9})') { $perm = ConvertFrom-OkLsPerm $Matches[1] }
        }
        # md5：只认 32 位十六进制，兼容 "hash  path" 与 "hash *path" 两种形式
        if ($text -match '(?m)^MD5=([0-9a-fA-F]{32})\s*$') {
            $md5 = $Matches[1].ToLowerInvariant()
        } else {
            foreach ($ln in ($text -split "`r?`n")) {
                if ($ln -match '^\s*([0-9a-fA-F]{32})\s') { $md5 = $Matches[1].ToLowerInvariant() }
            }
        }
        if ($null -eq $chmodRc) {
            $head = (($text -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -First 4) -join ' | '
            Fail -Message ('chmod 阶段没有回显 CHMOD=（adb exit=' + $r.ExitCode + '）') -File $e.Id -Expect 'CHMOD=<码>' -Actual $(if ($head) { $head } else { '无任何输出（设备可能已断连）' }) -ExitCode $script:OkExit.Verify -Remedy '若文件不存在会先报 No such file；若是"无任何输出"，先确认 adb devices 仍在线（USB 掉线时先重插电池）'
        }
        if ($chmodRc -ne '0') {
            Fail -Message 'chmod 失败（常见原因：只读挂载 / 权限不足）' -File ("{0} -> {1}" -f $e.Id, $remoteFile) -Expect ("chmod {0} 成功" -f $e.Mode) -Actual ("chmod exit=$chmodRc；输出: " + (($text -split "`r?`n" | Where-Object { $_ -match 'chmod:' } | Select-Object -First 2) -join ' | ')) -ExitCode $script:OkExit.Verify -Remedy '确认目标分区非 ro；mount | grep blackbox'
        }
        if (-not $perm) {
            Fail -Message '权限回读失败（stat 与 ls 都读不到）' -File $remoteFile -Expect 'stat -c %a 或 ls -ld 能回读' -Actual (($text -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 4) -join ' | ') -ExitCode $script:OkExit.Verify -Remedy '先手工执行：adb shell "ls -ld <文件>; stat <文件>"，把输出反馈；若两者都缺失说明设备 shell 被裁剪'
        }
        $expectPerm = $e.Mode.TrimStart('0')
        $gotPerm = $perm.TrimStart('0')
        if ($expectPerm -ne $gotPerm) {
            Fail -Message '权限回读与清单不符（adb push 丢可执行位）' -File ("{0} -> {1}" -f $e.Id, $remoteFile) -Expect $e.Mode -Actual $perm -ExitCode $script:OkExit.Verify -Remedy '重新 chmod 或检查文件系统是否忽略权限位（如 vfat）'
        }
        if (-not $NoVerify) {
            if (-not $md5) {
                Fail -Message 'md5 回读失败' -File $remoteFile -Expect 'md5sum 有输出' -Actual (($text -split "`r?`n" | Select-Object -Last 2) -join ' | ') -ExitCode $script:OkExit.Verify
            }
            if ($md5 -ne $e.Md5) {
                Fail -Message '传输后内容不一致（md5 不符）' -File ("{0} -> {1}" -f $e.Id, $remoteFile) -Expect $e.Md5 -Actual $md5 -ExitCode $script:OkExit.Verify -Remedy '重新安装；反复失败说明 USB 线/存储有问题，检查 dmesg'
            }
        } else {
            Write-OkLog warn ("跳过 md5 校验（-NoVerify）: {0}" -f $e.Id)
        }
        $verified++
        $reportRows.Add([pscustomobject]@{ Id = $e.Id; Dst = $e.Dst; Mode = $perm; Md5 = $md5.Substring(0, [Math]::Min(8, $md5.Length)); State = 'pushed' }) | Out-Null
    }
    Write-OkLog info ("校验通过：{0}/{1} 个文件" -f $verified, $plan.Count)

    # --------------------------------------------------------------- 10. switch
    Enter-OkStep 'switch' -Detail '设备侧原子切换 + 写 VERSION/seq + 自检'
    # 始终显式传 --root：既是幂等要求（同一根重装），也让 SIM 演练时设备路径能被正确映射
    $applyArgs = @('--staging', $RemoteStaging, '--build-id', $BuildId, '--root', $Root)
    if ($Seq -gt 0) { $applyArgs += @('--seq', [string]$Seq) }
    if ($NoSelfCheck) { $applyArgs += '--no-selfcheck' }
    if ($NoVerify) { $applyArgs += '--no-verify' }
    if ($Start) { $applyArgs += '--start' }
    if ($Force) { $applyArgs += '--force' }
    if ($Sim) { $applyArgs += '--sim' }
    $applyCmd = "sh '$RemoteStaging/payload/deploy/deploy-apply.sh' " + (($applyArgs | ForEach-Object { if ($_ -match '\s') { "'$_'" } else { $_ } }) -join ' ')
    $ar = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $applyCmd) -What 'deploy-apply.sh' -TimeoutSec 300 -ExitCode $script:OkExit.Switch -NoAssert
    $applyText = $ar.Combined
    if ($applyText) {
        foreach ($ln in ($applyText -split "`r?`n")) {
            if ($ln -match '^OK-STEP ok step=') { Write-OkLog debug $ln }
        }
    }
    $resLine = ($applyText -split "`r?`n") | Where-Object { $_ -match '^OK-RESULT ' } | Select-Object -Last 1
    if ($ar.ExitCode -ne 0 -or -not $resLine -or $resLine -notmatch 'status=ok') {
        Write-OkLog error '—— 设备侧输出（最后 25 行）——'
        foreach ($ln in (($applyText -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 25)) { [Console]::Error.WriteLine('  | ' + $ln) }
        Write-OkLog error '—— 设备侧输出结束 ——'
        $errStep = 'switch'
        if ($applyText -match '(?m)^OK-ERR step=(\S+)') { $errStep = $Matches[1] }
        $expect = ''; $actual = ''; $remedy = ''
        if ($applyText -match '(?m)^OK-EXPECT (.+)$') { $expect = $Matches[1].Trim() }
        if ($applyText -match '(?m)^OK-ACTUAL (.+)$') { $actual = $Matches[1].Trim() }
        if ($applyText -match '(?m)^OK-REMEDY (.+)$') { $remedy = $Matches[1].Trim() }
        if (-not $remedy) { $remedy = '查看上方设备侧输出；必要时 tools\rollback.ps1 回到上一版' }
        Fail -Message ("设备侧安装失败（步骤 $errStep）") -File 'deploy-apply.sh' -Expect ($(if ($expect) { $expect } else { 'apply 成功（OK-RESULT status=ok）' })) -Actual ($(if ($actual) { $actual } else { "exit=$($ar.ExitCode)" })) -ExitCode $script:OkExit.Switch -Remedy $remedy
    }
    $finalSeq = ''
    if ($resLine -match 'seq=(\d+)') { $finalSeq = $Matches[1] }

    # 回读校验（不信任设备侧自报）
    $seqFile = [string](Get-OkProp (Get-OkProp $gen 'Paths') 'SeqFile' "$Root/state/seq")
    $verFile = [string](Get-OkProp (Get-OkProp $gen 'Paths') 'VersionFile' "$Root/VERSION")
    $currentLink = [string](Get-OkProp (Get-OkProp $gen 'Paths') 'CurrentLink' "$Root/current")
    $rb = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "cat $seqFile; echo '===VERSION==='; cat $verFile; echo '===LINK==='; readlink $currentLink") -What '回读 VERSION/seq/current' -ExitCode $script:OkExit.Verify -NoAssert
    $rbSeq = ($rb.Output -split "`r?`n") | Where-Object { $_ -match '^\d+$' } | Select-Object -First 1
    if (-not $rbSeq) {
        Fail -Message '回读不到 state/seq' -File $seqFile -Expect '十进制版本号' -Actual (($rb.Output -split "`r?`n" | Select-Object -First 3) -join ' | ') -ExitCode $script:OkExit.Verify
    }
    if ($finalSeq -and $rbSeq -ne $finalSeq) {
        Fail -Message '设备侧自报 seq 与回读不一致' -File $seqFile -Expect ("seq=$finalSeq") -Actual ("seq=$rbSeq") -ExitCode $script:OkExit.Verify -Remedy '状态文件写入被覆盖（overlay/多实例）'
    }
    if ($rb.Output -notmatch [regex]::Escape("build_id=$BuildId")) {
        Fail -Message 'VERSION 里的 build_id 与本次不一致' -File $verFile -Expect ("build_id=$BuildId") -Actual (($rb.Output -split "`r?`n" | Where-Object { $_ -match '^build_id=' } | Select-Object -First 1)) -ExitCode $script:OkExit.Verify
    }
    $linkTarget = ($rb.Output -split "`r?`n") | Where-Object { $_ -match 'versions/\d+' } | Select-Object -Last 1
    if (-not $linkTarget) {
        Write-OkLog warn 'readlink 没有输出（SIM 或设备不支持 symlink？）——已由设备侧切换步骤校验'
    } elseif ($linkTarget -notmatch ("versions/" + $rbSeq.Trim() + '$')) {
        Fail -Message 'current 指向的版本与 seq 不一致' -File $currentLink -Expect ("versions/" + $rbSeq.Trim()) -Actual $linkTarget -ExitCode $script:OkExit.Verify -Remedy '重跑安装；若反复出现请贴 deploy.log'
    }

    # 结果
    Write-Host ''
    Write-Host ('安装成功：seq={0} build_id={1} root={2}' -f $rbSeq, $BuildId, $Root)
    Write-OkTable -Rows $reportRows.ToArray() -Columns @('Id', 'Dst', 'Mode', 'Md5', 'State') -Title '已安装文件'
    if ($skippedOptional.Count -gt 0) {
        Write-Host ''
        Write-Host ('跳过的可选文件（清单 required=false）：' + ($skippedOptional -join ', '))
    }
    Write-Host ''
    Write-Host ("用时 {0}。下一步：" -f (Get-OkElapsed))
    Write-Host '  * 启动 UI（安装时不自动启动，避免抢屏）：adb shell systemctl start okamibox.service'
    Write-Host '  * 看状态：adb shell cat /blackbox/okamibox/state/status.json'
    Write-Host '  * 回到上一版：powershell -NoProfile -ExecutionPolicy Bypass -File tools\rollback.ps1'
    $exitCode = $script:OkExit.Ok
} catch {
    $f = Get-OkFailureFromError $_
    Write-OkFailureReport $f
    $exitCode = $f.ExitCode
    if ($exitCode -eq 0) { $exitCode = 1 }
} finally {
    if ($Sim) {
        # 仿真环境变量不泄漏到后续进程
        Remove-Item Env:\OKAMIBOX_SIM -ErrorAction SilentlyContinue
    }
}
exit $exitCode
