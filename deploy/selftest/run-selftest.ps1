# ============================================================================
# deploy/selftest/run-selftest.ps1 —— 部署器自测套件（不需要真机）
#
# 覆盖 BRIEF §6 的可靠性铁律与 t8 验收：
#   ① 改一个文件只需改 manifest 一处
#   ② 五种失败（设备离线/空间不足/源文件缺失/md5 不符/目标只读）全部被拦下并明确报错
#   ③ rollback 能把上一版完整恢复
#   ④ 同一版本重复安装结果一致
#
# 运行：
#   powershell -NoProfile -ExecutionPolicy Bypass -File deploy\selftest\run-selftest.ps1
#   ... -Only SEL-09        # 只跑某个用例
#
# 诚实声明：本套件用 deploy/selftest/fake-adb.ps1 模拟 adb，并用 Git for Windows 的 bash
#   真实执行设备侧 deploy-apply.sh（SIM 模式）。Windows 没有 POSIX 权限位与 symlink，
#   所以权限/symlink 语义是"记录式模拟"——SIM 全绿**不等于**真机通过，真机还要跑一次
#   README-上机指南里的分步清单。
# ============================================================================
[CmdletBinding()]
param(
    [switch]$VerboseLog,
    [string]$Only = '',
    # 临时根：默认每次运行用唯一目录（并发安全、不依赖上次复位）；
    # 显式指定时视为"这块目录归本次测试所有"，入口会清空它。
    [string]$TempRoot = ''
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\common.ps1')
Set-OkVerbose -On:$VerboseLog

$repo = Get-OkRepoRoot
if ($TempRoot) {
    $work = $TempRoot
} else {
    # 唯一目录：别人正在跑同一套件时不会互相踩；也不依赖"上次跑完是否清理干净"
    $work = Join-Path $env:TEMP ('okamibox-selftest-' + $PID + '-' + (Get-Random -Minimum 10000 -Maximum 99999))
}
$fixtureManifest = Join-Path $repo 'deploy\selftest\fixtures\manifest.selftest.json'
$genDir = Join-Path $repo 'deploy\selftest\.gen'
$installScript = Join-Path $repo 'tools\install.ps1'
$rollbackScript = Join-Path $repo 'tools\rollback.ps1'
$results = New-Object System.Collections.Generic.List[object]
$script:CaseOutput = ''

function Invoke-Child {
    param([string]$Script, [string[]]$ArgList = @(), [int]$TimeoutSec = 900)
    $argv = New-Object System.Collections.Generic.List[string]
    foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)) { $argv.Add($a) }
    foreach ($a in $ArgList) { $argv.Add($a) }
    return Invoke-OkProcess -FilePath (Get-OkPowerShellHost) -Arguments $argv.ToArray() -TimeoutSec $TimeoutSec
}

function New-DeviceRoot {
    param([string]$Name = 'device')
    $d = Join-Path $work $Name
    if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $d | Out-Null
    return $d
}

function Get-DevPath {
    param([string]$DeviceRoot, [string]$Rel)
    return (Join-Path $DeviceRoot ('blackbox\okamibox\' + ($Rel -replace '/', '\')))
}

function Invoke-Install {
    param([string]$DeviceRoot, [string[]]$Extra = @(), [string]$Scenario = 'ok', [string]$ManifestPath = '')
    $env:FAKE_ADB_DEVICE_ROOT = $DeviceRoot
    $env:FAKE_ADB_SCENARIO = $Scenario
    $env:FAKE_ADB_LOG = (Join-Path (Split-Path -Parent $DeviceRoot) ('adb-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.log'))
    if (-not $ManifestPath) { $ManifestPath = $fixtureManifest }
    $args = @('-Sim', '-SimDeviceRoot', $DeviceRoot, '-Manifest', $ManifestPath, '-OutDir', $genDir)
    $args += $Extra
    $r = Invoke-Child -Script $installScript -ArgList $args
    $script:CaseOutput = $r.Combined
    return $r
}

function Invoke-Rollback {
    param([string]$DeviceRoot, [string[]]$Extra = @())
    $env:FAKE_ADB_DEVICE_ROOT = $DeviceRoot
    $env:FAKE_ADB_SCENARIO = 'ok'
    $args = @('-Sim', '-SimDeviceRoot', $DeviceRoot, '-Manifest', $fixtureManifest, '-OutDir', $genDir)
    $args += $Extra
    $r = Invoke-Child -Script $rollbackScript -ArgList $args
    $script:CaseOutput = $r.Combined
    return $r
}

function Assert-Equal {
    param($Actual, $Expect, [string]$Msg)
    if ("$Actual" -ne "$Expect") { throw ("$Msg（期望 '$Expect'，实际 '$Actual'）" + "`n--- 输出尾部 ---`n" + (($script:CaseOutput -split "`r?`n") | Select-Object -Last 12 | Out-String)) }
}

function Assert-Match {
    param([string]$Text, [string]$Pattern, [string]$Msg)
    if ($Text -notmatch $Pattern) { throw ("$Msg（输出里没有匹配 /$Pattern/）" + "`n--- 输出尾部 ---`n" + (($Text -split "`r?`n") | Select-Object -Last 12 | Out-String)) }
}

function Assert-True {
    param([bool]$Cond, [string]$Msg)
    if (-not $Cond) { throw ($Msg + "`n--- 输出尾部 ---`n" + (($script:CaseOutput -split "`r?`n") | Select-Object -Last 12 | Out-String)) }
}

function Write-CaseCheck {
    param([string]$Id, [string]$Title, [scriptblock]$Body)
    if ($Only -and $Id -ne $Only) { return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $ok = $true
    $why = ''
    try { & $Body } catch {
        $ok = $false
        $why = $_.Exception.Message
        try {
            $diag = Join-Path $work ("diag-" + $Id)
            New-Item -ItemType Directory -Force -Path $diag | Out-Null
            Get-ChildItem -LiteralPath $work -Filter 'adb-*.log' -File -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending | Select-Object -First 3 |
                ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $diag -Force }
            Get-ChildItem -LiteralPath $work -Directory -Filter 'dev-*' -ErrorAction SilentlyContinue | ForEach-Object {
                $pf = Join-Path $_.FullName '_sim\perm.json'
                if (Test-Path -LiteralPath $pf) { Copy-Item -LiteralPath $pf -Destination (Join-Path $diag ($_.Name + '-perm.json')) -Force }
            }
        } catch { $null = $_ }
    }
    $sw.Stop()
    $results.Add([pscustomobject]@{ Id = $Id; Title = $Title; Ok = $ok; Why = $why; Ms = [int]$sw.ElapsedMilliseconds }) | Out-Null
    if ($ok) { Write-Host ("[PASS] {0}  {1}  ({2} ms)" -f $Id, $Title, [int]$sw.ElapsedMilliseconds) -ForegroundColor Green }
    else {
        Write-Host ("[FAIL] {0}  {1}" -f $Id, $Title) -ForegroundColor Red
        foreach ($ln in ($why -split "`r?`n")) { Write-Host ("       " + $ln) -ForegroundColor DarkYellow }
    }
}

Write-Host ''
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host ' OkamiBox 部署器自测（SIM + 假 adb）' -ForegroundColor Cyan
Write-Host '============================================================' -ForegroundColor Cyan
Write-Host ("  仓库: {0}" -f $repo)
Write-Host ("  工作目录: {0}" -f $work)

if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
New-Item -ItemType Directory -Force -Path $work | Out-Null
Write-Host ("  临时根: {0}" -f $work)
Remove-Item Env:\OKAMIBOX_SIM -ErrorAction SilentlyContinue
if (-not $env:OKAMI_BASH) {
    foreach ($c in @('C:\Program Files\Git\bin\bash.exe', 'C:\Program Files\Git\usr\bin\bash.exe')) {
        if (Test-Path -LiteralPath $c) { $env:OKAMI_BASH = $c; break }
    }
}

# ---------------------------------------------------------------- 生成物 -----
Write-CaseCheck 'SEL-01' '真实清单 -> 生成物一致（-Check 通过）' {
    # 先正常生成（幂等），再用 -Check 验证"生成物 == 清单"
    $g = Invoke-Child -Script (Join-Path $repo 'deploy\gen\generate.ps1') -ArgList @()
    $script:CaseOutput = $g.Combined
    Assert-Equal $g.ExitCode 0 '生成应成功'
    $r = Invoke-Child -Script (Join-Path $repo 'deploy\gen\generate.ps1') -ArgList @('-Check')
    $script:CaseOutput = $r.Combined
    Assert-Equal $r.ExitCode 0 '生成物应与 deploy\manifest.json 同步'
}

Write-CaseCheck 'SEL-02' '改一个文件只需改 manifest 一处（生成物自动跟随）' {
    $tmpManifest = Join-Path $work 'manifest.dst-change.json'
    $raw = [System.IO.File]::ReadAllText($fixtureManifest, (Get-OkUtf8NoBom))
    $changed = $raw.Replace('"dst": "bin/okamibox"', '"dst": "bin/okamibox-renamed"')
    if ($changed -eq $raw) { throw 'fixture 清单里没有找到 "dst": "bin/okamibox"' }
    Write-OkTextFile -Path $tmpManifest -Text $changed
    $outDir = Join-Path $work 'gen2'
    $r = Invoke-Child -Script (Join-Path $repo 'deploy\gen\generate.ps1') -ArgList @('-ManifestPath', $tmpManifest, '-OutDir', $outDir)
    $script:CaseOutput = $r.Combined
    Assert-Equal $r.ExitCode 0 '变体清单应能生成落点表'
    $sh = [System.IO.File]::ReadAllText((Join-Path $outDir 'install-manifest.g.sh'), (Get-OkUtf8NoBom))
    Assert-Match $sh 'bin/okamibox-renamed' '生成物里必须出现新 dst（证明只改清单就够）'
    if ($sh -match 'bin/okamibox\|') { throw '生成物里仍出现旧 dst（清单不是唯一真相源）' }
}

# ------------------------------------------------- ② 五种失败必须被拦下 ------
Write-CaseCheck 'SEL-03' '源文件缺失 -> 非零退出并指出文件（失败①）' {
    $dev = New-DeviceRoot 'dev-src-missing'
    $tmpManifest = Join-Path $work 'manifest.missing.json'
    $raw = [System.IO.File]::ReadAllText($fixtureManifest, (Get-OkUtf8NoBom))
    $changed = $raw.Replace('"src": "deploy/selftest/fixtures/build/okamibox"', '"src": "deploy/selftest/fixtures/build/does-not-exist"')
    if ($changed -eq $raw) { throw 'fixture 清单里没有找到 build/okamibox 的 src' }
    Write-OkTextFile -Path $tmpManifest -Text $changed
    $outDir = Join-Path $work 'gen-missing'
    $null = Invoke-Child -Script (Join-Path $repo 'deploy\gen\generate.ps1') -ArgList @('-ManifestPath', $tmpManifest, '-OutDir', $outDir)
    $env:FAKE_ADB_DEVICE_ROOT = $dev
    $env:FAKE_ADB_SCENARIO = 'ok'
    $r = Invoke-Child -Script $installScript -ArgList @('-Sim', '-SimDeviceRoot', $dev, '-Manifest', $tmpManifest, '-OutDir', $outDir)
    $script:CaseOutput = $r.Combined
    Assert-Equal $r.ExitCode 5 '缺必需源文件必须 exit 5（Source）'
    Assert-Match $r.Combined '缺少必需源文件' '必须明确说缺什么'
    Assert-Match $r.Combined 'does-not-exist' '必须指出具体文件'
}

Write-CaseCheck 'SEL-04' '设备离线 -> 预检失败（失败②）' {
    $dev = New-DeviceRoot 'dev-offline'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'offline'
    Assert-Equal $r.ExitCode 4 '设备离线必须 exit 4（Preflight）'
    Assert-Match $r.Combined '没有可用的设备' '必须说明没有可用设备'
}

Write-CaseCheck 'SEL-05' '设备剩余空间不足 -> 预检失败（失败③）' {
    $dev = New-DeviceRoot 'dev-nospace'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'freespace-small'
    Assert-Equal $r.ExitCode 4 '空间不足必须 exit 4'
    Assert-Match $r.Combined '剩余空间不足' '必须说明空间不足'
}

Write-CaseCheck 'SEL-06' '目标目录只读 -> 预检失败（失败④）' {
    $dev = New-DeviceRoot 'dev-readonly'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'readonly'
    Assert-Equal $r.ExitCode 4 '只读挂载必须 exit 4'
    Assert-Match $r.Combined '不可写|无法创建|只读' '必须说明不可写'
}

Write-CaseCheck 'SEL-07' '预检通过但 chmod 失败（只读）-> 校验阶段失败' {
    $dev = New-DeviceRoot 'dev-chmodfail'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'chmod-fail'
    Assert-Equal $r.ExitCode 7 'chmod 失败必须 exit 7（Verify）'
    Assert-Match $r.Combined 'chmod 失败' '必须指出 chmod 失败'
    Assert-True (-not (Test-Path (Get-DevPath $dev 'state/seq'))) '失败时不得写 seq（不能留半死状态）'
}

Write-CaseCheck 'SEL-08' '传输后 md5 不符 -> 校验阶段失败（失败⑤）' {
    $dev = New-DeviceRoot 'dev-md5'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'md5-corrupt'
    Assert-Equal $r.ExitCode 7 'md5 不符必须 exit 7'
    Assert-Match $r.Combined 'md5 不符' '必须指出 md5 不符'
    Assert-True (-not (Test-Path (Get-DevPath $dev 'state/seq'))) '失败时不得写 seq'
}

# ------------------------------------------------------- ③④ 成功/幂等/回滚 ---
Write-CaseCheck 'SEL-09' '首次安装成功：版本目录 / current / VERSION / seq / 权限 / systemd' {
    $dev = New-DeviceRoot 'dev-ok'
    $r = Invoke-Install -DeviceRoot $dev
    Assert-Equal $r.ExitCode 0 '首次安装应成功'
    Assert-True (Test-Path (Get-DevPath $dev 'versions/1/bin/okamibox')) '必须落到 versions/1/bin/okamibox'
    Assert-Equal (([System.IO.File]::ReadAllText((Get-DevPath $dev 'state/seq'))).Trim()) '1' 'seq 必须是 1'
    Assert-Match ([System.IO.File]::ReadAllText((Get-DevPath $dev 'VERSION'))) 'build_id=20261130-1' 'VERSION 必须记录 build_id'
    Assert-Match ([System.IO.File]::ReadAllText((Get-DevPath $dev 'VERSION'))) 'seq=1' 'VERSION 必须记录 seq'
    $cur = ([System.IO.File]::ReadAllText((Get-DevPath $dev '.sim/current'))).Trim()
    Assert-Match $cur 'versions/1$' 'current 必须指向 versions/1'
    $permFiles = @(Get-ChildItem (Get-DevPath $dev '.sim') -Filter 'perm.*' -Force)
    $binPerm = $permFiles | Where-Object { $_.Name -match 'bin_okamibox$' } | Select-Object -First 1
    Assert-True ($null -ne $binPerm) '必须有 bin/okamibox 的权限回读记录'
    Assert-Equal ([System.IO.File]::ReadAllText($binPerm.FullName).Trim()) '0755' 'bin/okamibox 必须是 0755'
    $syslog = [System.IO.File]::ReadAllText((Get-DevPath $dev '.sim/systemctl.log'))
    Assert-Match $syslog 'enable okamibox.service' '必须 enable 主服务'
    Assert-Equal (Test-Path (Get-DevPath $dev '_abs/etc/systemd/system/okamibox.service')) $true 'systemd unit 必须落到 /etc（SIM 映射为 _abs）'
    Assert-Equal (Test-Path (Get-DevPath $dev '_abs/etc/okamibox/okamibox.conf')) $true '默认配置必须落到 /etc/okamibox'
}

Write-CaseCheck 'SEL-10' '同版本重复安装：结果一致（无新版本目录、seq 不变、无 .bak-2）' {
    # 自包含：本用例自己造前置，不依赖 SEL-09 的残留（残留状态会让"幂等"断言失真）
    $dev = New-DeviceRoot 'dev-idem'
    $pre = Invoke-Install -DeviceRoot $dev
    if ($pre.ExitCode -ne 0) { throw ("前置安装失败：exit=" + $pre.ExitCode) }
    $seqBefore = ([System.IO.File]::ReadAllText((Get-DevPath $dev 'state/seq'))).Trim()
    $r = Invoke-Install -DeviceRoot $dev
    Assert-Equal $r.ExitCode 0 '第二遍安装必须成功'
    $seqAfter = ([System.IO.File]::ReadAllText((Get-DevPath $dev 'state/seq'))).Trim()
    Assert-Equal $seqAfter $seqBefore '第二遍不得改变 seq'
    $versions = @(Get-ChildItem (Get-DevPath $dev 'versions') -Force)
    Assert-Equal $versions.Count 1 '第二遍不得新建版本目录'
    $bak = @(Get-ChildItem $dev -Recurse -Force | Where-Object { $_.Name -match '\.bak-?2$' })
    Assert-Equal $bak.Count 0 '不得出现 .bak-2'
    $adbLogs = @(Get-ChildItem (Split-Path -Parent $dev) -Filter 'adb-*.log' -Force)
    $all = ($adbLogs | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }) -join "`n"
    Assert-True ($all -notmatch 'crontab') '安装器不得写 crontab（BRIEF §9）'
}

Write-CaseCheck 'SEL-11' '升级到新 build_id：seq 递增并生成恢复点 backup/1' {
    $dev = New-DeviceRoot 'dev-up'
    $a = Invoke-Install -DeviceRoot $dev
    if ($a.ExitCode -ne 0) { throw ("装 v1 失败：exit=" + $a.ExitCode) }
    $r = Invoke-Install -DeviceRoot $dev -Extra @('-BuildId', '20261130-2')
    Assert-Equal $r.ExitCode 0 '升级应成功'
    Assert-Equal (([System.IO.File]::ReadAllText((Get-DevPath $dev 'state/seq'))).Trim()) '2' 'seq 必须变 2'
    Assert-True (Test-Path (Get-DevPath $dev 'backup/1/bin/okamibox')) '必须有 backup/1/bin/okamibox 恢复点'
    Assert-Match ([System.IO.File]::ReadAllText((Get-DevPath $dev 'backup/1/.build_id'))) '20261130-1' '恢复点里必须是上一版 build_id'
}

Write-CaseCheck 'SEL-12' '回滚：seq/current/VERSION 全部回到上一版，且回滚后自检' {
    $dev = Join-Path $work 'dev-up'
    if (-not (Test-Path (Get-DevPath $dev 'state/seq'))) { throw '前置 SEL-11 未跑（缺 dev-up）' }
    $sq = ([System.IO.File]::ReadAllText((Get-DevPath $dev 'state/seq'))).Trim()
    if ($sq -ne '2') { throw ("前置状态不对：dev-up 的 seq=$sq（期望 2）") }
    $r = Invoke-Rollback -DeviceRoot $dev
    Assert-Equal $r.ExitCode 0 '回滚应成功'
    Assert-Equal (([System.IO.File]::ReadAllText((Get-DevPath $dev 'state/seq'))).Trim()) '1' '回滚后 seq 必须是 1'
    Assert-Match ([System.IO.File]::ReadAllText((Get-DevPath $dev 'VERSION'))) 'build_id=20261130-1' 'VERSION 必须回到上一版'
    Assert-Match ([System.IO.File]::ReadAllText((Get-DevPath $dev 'VERSION'))) 'installer=deploy-rollback.sh' 'VERSION 必须标注由回滚写入'
    $cur = ([System.IO.File]::ReadAllText((Get-DevPath $dev '.sim/current'))).Trim()
    Assert-Match $cur 'versions/1$' 'current 必须指回 versions/1'
    Assert-Match $r.Combined '回滚后自检通过' '回滚必须做自检'
}

Write-CaseCheck 'SEL-13' '回滚到不存在的版本 -> 明确失败' {
    # 自包含：只需要"已装 v1"的设备根，不依赖 dev-up 的 seq=2（回滚会把它改回 1）
    $dev = New-DeviceRoot 'dev-gone'
    $a = Invoke-Install -DeviceRoot $dev
    if ($a.ExitCode -ne 0) { throw ("装 v1 失败：exit=" + $a.ExitCode) }
    $r = Invoke-Rollback -DeviceRoot $dev -Extra @('-Seq', '99')
    Assert-True ($r.ExitCode -ne 0) '回滚到不存在的版本必须非零退出'
    Assert-Match $r.Combined '不存在' '必须说明版本不存在'
}

# ------------------------------------------------- 校验函数单测（不跑安装） ---
Write-CaseCheck 'SEL-14' 'ELF 校验：aarch64 通过 / x86-64 与非 ELF 被拦' {
    $real = Join-Path $repo 'build\okamibox'
    if (-not (Test-Path -LiteralPath $real)) { throw 'build\okamibox 不存在（先跑 tools\build.ps1）' }
    [void](Assert-OkElfAarch64 -Path $real -What 'real')
    $pe = Join-Path $work 'not-elf.bin'
    [System.IO.File]::WriteAllBytes($pe, ([byte[]](0x4D, 0x5A, 0x90, 0x00, 0x03, 0x00, 0x00, 0x00)))
    $caught = $false
    try { [void](Assert-OkElfAarch64 -Path $pe -What 'pe') } catch { $caught = $true; $script:CaseOutput = $_.Exception.Message + "`n" + $_.TargetObject.Message }
    Assert-True $caught 'Windows PE（MZ）必须被拦下'
    $x86 = Join-Path $work 'x86-64.elf'
    $buf = New-Object byte[] 64
    $buf[0] = 0x7F; $buf[1] = 0x45; $buf[2] = 0x4C; $buf[3] = 0x46; $buf[4] = 2
    $buf[18] = 62
    [System.IO.File]::WriteAllBytes($x86, $buf)
    $caught2 = $false
    try { [void](Assert-OkElfAarch64 -Path $x86 -What 'x86') } catch { $caught2 = $true }
    Assert-True $caught2 'x86-64 ELF 必须被拦下'
}

Write-CaseCheck 'SEL-15' '契约断言：okamid.service 必须 KillMode=process 且禁止 MemoryMax' {
    $real = Join-Path $repo 'svc\systemd\okamid.service'
    if (-not (Test-Path -LiteralPath $real)) { throw 'svc\systemd\okamid.service 不存在' }
    [void](Assert-OkFileContract -Path $real -What 'okamid.service' -AssertContains @('KillMode=process') -AssertNotContains @('MemoryMax'))
    $bad1 = Join-Path $work 'bad-no-killmode.service'
    Write-OkTextFile -Path $bad1 -Text "[Service]`nType=simple`n"
    $caught = $false
    try { [void](Assert-OkFileContract -Path $bad1 -AssertContains @('KillMode=process')) } catch { $caught = $true }
    Assert-True $caught '缺 KillMode=process 必须被拦下'
    $bad2 = Join-Path $work 'bad-memorymax.service'
    Write-OkTextFile -Path $bad2 -Text "[Service]`nKillMode=process`nMemoryMax=256M`n"
    $caught2 = $false
    try { [void](Assert-OkFileContract -Path $bad2 -AssertContains @('KillMode=process') -AssertNotContains @('MemoryMax')) } catch { $caught2 = $true }
    Assert-True $caught2 '出现 MemoryMax 必须被拦下'
}

Write-CaseCheck 'SEL-16' 'deploy\install.ps1 兼容入口存在且能跑 -DryRun' {
    $entry = Join-Path $repo 'deploy\install.ps1'
    Assert-True (Test-Path -LiteralPath $entry) 'deploy\install.ps1 必须存在（Accept-Deploy 的接管点）'
    $dev = New-DeviceRoot 'dev-dryrun'
    $env:FAKE_ADB_DEVICE_ROOT = $dev
    $env:FAKE_ADB_SCENARIO = 'ok'
    $r = Invoke-Child -Script $entry -ArgList @('-Sim', '-SimDeviceRoot', $dev, '-Manifest', $fixtureManifest, '-OutDir', $genDir, '-DryRun')
    $script:CaseOutput = $r.Combined
    Assert-Equal $r.ExitCode 0 'DryRun 应 exit 0'
    Assert-Match $r.Combined 'DRY-RUN' '必须明确报告 DRY-RUN'
    Assert-True (-not (Test-Path (Get-DevPath $dev 'state/seq'))) 'DRY-RUN 不得写 seq'
}

Write-CaseCheck 'SEL-17' '生成物残缺时 source 立即中断（BRIEF §6.2 无静默失败）' {
    $genPath = Join-Path $genDir 'install-manifest.g.sh'
    $raw = [System.IO.File]::ReadAllText($genPath, (Get-OkUtf8NoBom))
    $broken = [regex]::Replace($raw, '(?m)^OK_GEN_ROOT=.*$', 'OK_GEN_ROOT=')
    $broken = [regex]::Replace($broken, "(?m)^OK_GEN_FILES='.*$", "OK_GEN_FILES='")
    $dir = Join-Path $work 'trunc'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Write-OkTextFile -Path (Join-Path $dir 'g.sh') -Text $broken
    $msysDir = '/' + ($dir.Substring(0, 2).TrimEnd(':').ToLowerInvariant()) + ($dir.Substring(2) -replace '\\', '/')
    $main = "#!/bin/sh`nset -u`n. '$msysDir/g.sh'`necho SHOULD_NOT_REACH`n"
    Write-OkTextFile -Path (Join-Path $dir 'main.sh') -Text $main
    $bash = $env:OKAMI_BASH
    if (-not $bash) { throw '需要 bash（Git for Windows）来验证 sh 行为' }
    $r = Invoke-OkProcess -FilePath $bash -Arguments @('-lc', "sh '$msysDir/main.sh'; echo rc=`$?") -TimeoutSec 60
    $script:CaseOutput = $r.Combined
    Assert-Match $r.Combined 'rc=3' '生成物残缺必须 exit 3（source 期中断）'
    Assert-True ($r.Combined -notmatch 'SHOULD_NOT_REACH') '残缺生成物后面的一行不得被执行'
}

# ------------------------------------------------------------------ 权限回读 ---
Write-CaseCheck 'SEL-18' 'stat 不可用时退化到 ls -ld 的符号权限（不得误报失败）' {
    # 真机历史上出现过"权限回读失败（stat 不可用）"卡住安装：设备上的 stat 可能是老 busybox，
    # 不认 -c %a。install.ps1 现在优先 stat、拿不到就退化读 ls -ld 的 -rwxr-xr-x 再转八进制。
    $dev = New-DeviceRoot 'dev-statmissing'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'stat-missing'
    Assert-Equal $r.ExitCode 0 '只有 stat 不可用、权限其实正确时必须装成功'
    Assert-Match $r.Combined '校验通过' '必须走到校验通过'
    Assert-True (Test-Path (Get-DevPath $dev 'state/seq')) '成功安装必须写 seq'
}

Write-CaseCheck 'SEL-19' '权限与清单不符（adb push 丢可执行位）-> 校验失败并指出' {
    $dev = New-DeviceRoot 'dev-permmismatch'
    $r = Invoke-Install -DeviceRoot $dev -Scenario 'perm-mismatch'
    Assert-Equal $r.ExitCode 7 '权限不符必须 exit 7（Verify）'
    Assert-Match $r.Combined '权限回读与清单不符' '必须指出权限回读不符'
    Assert-True (-not (Test-Path (Get-DevPath $dev 'state/seq'))) '失败时不得写 seq'
}

# ------------------------------------------------------------------ 报告 -----
$pass = @($results | Where-Object { $_.Ok }).Count
$fail = @($results | Where-Object { -not $_.Ok }).Count
Write-Host ''
Write-Host '---------------- 部署器自测汇总 ----------------'
foreach ($r in $results) {
    $mark = if ($r.Ok) { 'PASS' } else { 'FAIL' }
    Write-Host ("  [{0}] {1,-7} {2}" -f $mark, $r.Id, $r.Title)
}
Write-Host ("  合计: {0} 通过 / {1} 失败 / 共 {2}" -f $pass, $fail, $results.Count)
if ($fail -gt 0) {
    Write-Host ''
    Write-Host '失败详情：' -ForegroundColor Red
    foreach ($r in ($results | Where-Object { -not $_.Ok })) {
        Write-Host ("  {0}: {1}" -f $r.Id, $r.Why) -ForegroundColor Red
    }
    exit 1
}
Write-Host ''
Write-Host '全部通过（SIM）。真机仍需按 README-上机指南 再验证一次权限位与 symlink 切换。' -ForegroundColor Green
exit 0
