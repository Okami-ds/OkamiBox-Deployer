# ============================================================================
# tools/rollback.ps1 —— OkamiBox 回滚（回到上一版目录，含回滚后自检）
#
# 默认回到「小于当前 seq 的最大备份」；也可以 -List 查看可用版本、-Seq 指定。
# 失败处理：设备侧脚本在自检失败时会自动把 current 复位到回滚前版本，然后非零退出。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\rollback.ps1
#   ... -List
#   ... -Seq 3
#   ... -Sim -SimDeviceRoot $env:TEMP\okamibox-sim\device   （演练）
# ============================================================================
[CmdletBinding()]
param(
    [string]$Serial = '',
    [string]$AdbPath = '',
    [string]$Root = '',
    [int]$Seq = 0,
    [string]$Manifest = '',
    [string]$OutDir = '',
    [string]$SimDeviceRoot = '',
    [switch]$List,
    [switch]$NoSelfCheck,
    [switch]$Force,
    [switch]$Sim,
    [switch]$VerboseLog
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\deploy\lib\common.ps1')
Set-OkVerbose -On:$VerboseLog
$exitCode = $script:OkExit.Ok
$repo = Get-OkRepoRoot

try {
    Set-OkStepTotal 5

    Enter-OkStep 'manifest' -Detail '落点表（用于取设备路径）'
    if (-not $Manifest) { $Manifest = Join-Path $repo 'deploy\manifest.json' }
    $null = Get-OkManifest -Path $Manifest
    $gen = Import-OkGenerated -RepoRoot $repo -OutDir $OutDir -ManifestPath $Manifest
    $paths = Get-OkProp $gen 'Paths'
    $genRoot = [string](Get-OkProp $paths 'Root' '/blackbox/okamibox')
    if (-not $Root) { $Root = $genRoot }
    $backupDir = [string](Get-OkProp $paths 'BackupDir' "$Root/backup")
    $seqFile = [string](Get-OkProp $paths 'SeqFile' "$Root/state/seq")
    $currentLink = [string](Get-OkProp $paths 'CurrentLink' "$Root/current")

    Enter-OkStep 'adb' -Detail '设备在线'
    if ($Sim) {
        if (-not $SimDeviceRoot) { $SimDeviceRoot = Join-Path $env:TEMP 'okamibox-sim\device' }
        New-Item -ItemType Directory -Force -Path $SimDeviceRoot | Out-Null
        $env:FAKE_ADB_DEVICE_ROOT = $SimDeviceRoot
        if (-not $env:FAKE_ADB_SCENARIO) { $env:FAKE_ADB_SCENARIO = 'ok' }
        if (-not $AdbPath) { $AdbPath = Join-Path $repo 'deploy\selftest\fake-adb.ps1' }
        $env:OKAMIBOX_SIM = '1'
        Write-OkLog warn '仿真模式（SIM 结果不等于真机结果）'
    }
    $AdbPath = Resolve-OkAdb -AdbPath $AdbPath
    $devOut = Invoke-OkAdb -AdbPath $AdbPath -Arguments @('devices') -What 'adb devices' -ExitCode $script:OkExit.Preflight
    $ready = @()
    foreach ($line in ($devOut.Output -split "`r?`n")) {
        if ($line -match '^\s*([^\s]+)\s+device\s*$') { $ready += $Matches[1] }
    }
    if ($Serial) {
        if ($ready -notcontains $Serial) {
            Fail -Message '指定设备不在线' -File $Serial -Expect 'device' -Actual ($(if ($ready.Count -eq 0) { '无设备' } else { $ready -join ', ' })) -ExitCode $script:OkExit.Preflight
        }
    } else {
        if ($ready.Count -eq 0) { Fail -Message '没有可用的设备' -File 'adb devices' -Expect '至少一个 device' -Actual '空' -ExitCode $script:OkExit.Preflight -Remedy '插好 USB / 开启 USB 调试' }
        if ($ready.Count -gt 1) { Fail -Message '多台设备，请用 -Serial 指定' -File 'adb devices' -Expect '唯一 device' -Actual ($ready -join ', ') -ExitCode $script:OkExit.Preflight }
        $Serial = $ready[0]
    }

    Enter-OkStep 'state' -Detail '当前版本与可用备份'
    $curSeq = (Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "cat $seqFile") -What '读 state/seq' -ExitCode $script:OkExit.Verify -NoAssert).Output.Trim()
    $lsOut = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "ls -1 $backupDir 2>/dev/null") -What '列备份目录' -ExitCode $script:OkExit.Verify -NoAssert
    $backups = @(($lsOut.Output -split "`r?`n") | Where-Object { $_ -match '^\d+$' } | ForEach-Object { [int]$_ } | Sort-Object)
    Write-OkLog info ("当前 seq={0}，可用备份: {1}" -f $(if ($curSeq) { $curSeq } else { '未知' }), $(if ($backups.Count) { ($backups -join ', ') } else { '无' }))
    if ($List) {
        Write-Host ''
        Write-Host ("当前 seq: {0}" -f $curSeq)
        Write-Host ("备份版本: {0}" -f $(if ($backups.Count) { $backups -join ', ' } else { '（无）' }))
        exit $script:OkExit.Ok
    }

    Enter-OkStep 'rollback' -Detail '调用设备侧 deploy-rollback.sh'
    $scriptCandidates = @(
        "$Root/current/deploy/deploy-rollback.sh",
        "$Root/deploy/deploy-rollback.sh",
        "$Root/upgrade/staging/payload/deploy/deploy-rollback.sh"
    )
    $rbScript = ''
    foreach ($c in $scriptCandidates) {
        $t = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "test -f $c") -What "test -f $c" -ExitCode $script:OkExit.Preflight -NoAssert
        if ($t.ExitCode -eq 0) { $rbScript = $c; break }
    }
    if (-not $rbScript) {
        Fail -Message '设备上找不到 deploy-rollback.sh' -File ($scriptCandidates -join ' | ') -Expect '至少一处存在' -Actual '都不存在' -ExitCode $script:OkExit.Switch -Remedy '重装一次（安装包会带上该脚本），或手工用安装包里的 staging 副本'
    }
    $rbArgs = @("sh '$rbScript'", '--root', "'$Root'")
    if ($Seq -gt 0) { $rbArgs += @('--seq', [string]$Seq) }
    if ($NoSelfCheck) { $rbArgs += '--no-selfcheck' }
    if ($Force) { $rbArgs += '--force' }
    if ($Sim) { $rbArgs += '--sim' }
    $cmd = ($rbArgs -join ' ')
    $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $cmd) -What 'deploy-rollback.sh' -TimeoutSec 300 -ExitCode $script:OkExit.Switch -NoAssert
    $text = $r.Combined
    $errStep = ''
    if ($text -match '(?m)^OK-ERR step=(\S+)') { $errStep = $Matches[1] }
    $resLine = ($text -split "`r?`n") | Where-Object { $_ -match '^OK-RESULT ' } | Select-Object -Last 1
    if ($r.ExitCode -ne 0 -or -not $resLine -or $resLine -notmatch 'status=ok') {
        $expect = ''; $actual = ''; $remedy = ''
        if ($text -match '(?m)^OK-EXPECT (.+)$') { $expect = $Matches[1].Trim() }
        if ($text -match '(?m)^OK-ACTUAL (.+)$') { $actual = $Matches[1].Trim() }
        if ($text -match '(?m)^OK-REMEDY (.+)$') { $remedy = $Matches[1].Trim() }
        if (-not $remedy) { $remedy = '看上面设备侧输出；备份损坏时只能重装旧版本安装包' }
        Fail -Message ('回滚失败（步骤 ' + $(if ($errStep) { $errStep } else { 'unknown' }) + '）') -File $rbScript -Expect $(if ($expect) { $expect } else { 'OK-RESULT status=ok' }) -Actual $(if ($actual) { $actual } else { "exit=$($r.ExitCode)" }) -ExitCode $script:OkExit.Switch -Remedy $remedy
    }
    $rolledTo = ''
    if ($resLine -match 'rolled_back_to=(\d+)') { $rolledTo = $Matches[1] }

    Enter-OkStep 'verify' -Detail '回读 seq / current（不信任自报）'
    $rbSeq = (Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "cat $seqFile") -What '回读 seq' -ExitCode $script:OkExit.Verify).Output.Trim()
    if ($rolledTo -and $rbSeq -ne $rolledTo) {
        Fail -Message '回滚后 seq 与自报不一致' -File $seqFile -Expect $rolledTo -Actual $rbSeq -ExitCode $script:OkExit.Verify
    }
    $linkOut = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "readlink $currentLink") -What '回读 current' -ExitCode $script:OkExit.Verify -NoAssert
    if ($linkOut.Output.Trim()) {
        Write-OkLog info ("current -> {0}" -f $linkOut.Output.Trim())
        # 注意：adb/桩输出在 Windows 上是 CRLF；正则 $ 不匹配 "\r\n"，先归一化再比较
        $linkText = ($linkOut.Output -replace "`r`n", "`n").Trim()
        if ($rbSeq -and $linkText -notmatch ("versions/" + [regex]::Escape($rbSeq) + '$')) {
            Fail -Message 'current 指向与 seq 不一致' -File $currentLink -Expect ("versions/" + $rbSeq) -Actual $linkText -ExitCode $script:OkExit.Verify
        }
    }

    $rbText = ($r.Combined -split "`r?`n")
    $selfOk = @($rbText | Where-Object { $_ -match '回滚后自检通过' }).Count -gt 0
    if (-not $selfOk) {
        # 设备侧没打印（例如 --no-selfcheck）时如实说，不要假装做过
        Write-OkLog warn '设备侧未输出"回滚后自检通过"（可能用了 -NoSelfCheck）；本次回滚未做自检'
    }
    Write-Host ''
    Write-Host ("回滚成功：seq={0}（原 {1}）" -f $rbSeq, $curSeq)
    if ($selfOk) { Write-Host '回滚后自检通过（设备侧 deploy-rollback.sh）' }
    Write-Host '提示：回滚后建议手工确认 UI 能起来（adb shell systemctl start okamibox.service）'
    Write-Host ("用时 {0}" -f (Get-OkElapsed))
} catch {
    $f = Get-OkFailureFromError $_
    Write-OkFailureReport $f
    $exitCode = $f.ExitCode
    if ($exitCode -eq 0) { $exitCode = 1 }
} finally {
    if ($Sim) { Remove-Item Env:\OKAMIBOX_SIM -ErrorAction SilentlyContinue }
}
exit $exitCode
