# ============================================================================
# tools/uninstall.ps1 —— OkamiBox 卸载（设备侧 deploy-uninstall.sh 的 PC 入口）
#
# 默认保留 state/log/backup（便于复装与排障）；-Purge 连安装根一起删（不可逆）。
# 需要二次确认：交互输入 YES，或显式加 -Yes（CI/脚本）。
# ============================================================================
[CmdletBinding()]
param(
    [string]$Serial = '',
    [string]$AdbPath = '',
    [string]$Root = '',
    [string]$Manifest = '',
    [string]$OutDir = '',
    [string]$SimDeviceRoot = '',
    [switch]$Purge,
    [switch]$Yes,
    [switch]$Sim,
    [switch]$VerboseLog
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\deploy\lib\common.ps1')
Set-OkVerbose -On:$VerboseLog
$exitCode = $script:OkExit.Ok
$repo = Get-OkRepoRoot

try {
    Set-OkStepTotal 4
    Enter-OkStep 'manifest' -Detail '落点表'
    if (-not $Manifest) { $Manifest = Join-Path $repo 'deploy\manifest.json' }
    $null = Get-OkManifest -Path $Manifest
    $gen = Import-OkGenerated -RepoRoot $repo -OutDir $OutDir -ManifestPath $Manifest
    $paths = Get-OkProp $gen 'Paths'
    if (-not $Root) { $Root = [string](Get-OkProp $paths 'Root' '/blackbox/okamibox') }

    Enter-OkStep 'adb' -Detail '设备在线'
    if ($Sim) {
        if (-not $SimDeviceRoot) { $SimDeviceRoot = Join-Path $env:TEMP 'okamibox-sim\device' }
        New-Item -ItemType Directory -Force -Path $SimDeviceRoot | Out-Null
        $env:FAKE_ADB_DEVICE_ROOT = $SimDeviceRoot
        if (-not $env:FAKE_ADB_SCENARIO) { $env:FAKE_ADB_SCENARIO = 'ok' }
        if (-not $AdbPath) { $AdbPath = Join-Path $repo 'deploy\selftest\fake-adb.ps1' }
        $env:OKAMIBOX_SIM = '1'
    }
    $AdbPath = Resolve-OkAdb -AdbPath $AdbPath
    $devOut = Invoke-OkAdb -AdbPath $AdbPath -Arguments @('devices') -What 'adb devices' -ExitCode $script:OkExit.Preflight
    $ready = @()
    foreach ($line in ($devOut.Output -split "`r?`n")) { if ($line -match '^\s*([^\s]+)\s+device\s*$') { $ready += $Matches[1] } }
    if ($Serial) { if ($ready -notcontains $Serial) { Fail -Message '指定设备不在线' -File $Serial -Expect 'device' -Actual '未找到' -ExitCode $script:OkExit.Preflight } }
    else {
        if ($ready.Count -eq 0) { Fail -Message '没有可用设备' -File 'adb devices' -Expect '至少一个 device' -Actual '空' -ExitCode $script:OkExit.Preflight }
        if ($ready.Count -gt 1) { Fail -Message '多台设备，请 -Serial' -File 'adb devices' -Expect '唯一' -Actual ($ready -join ', ') -ExitCode $script:OkExit.Preflight }
        $Serial = $ready[0]
    }

    Enter-OkStep 'confirm' -Detail '确认卸载范围'
    $scope = if ($Purge) { '删除整个安装根（含备份/状态/日志，不可逆）' } else { '删除程序与 systemd unit，保留 backup/state/log' }
    Write-Host ''
    Write-Host ("卸载范围：{0}" -f $scope)
    Write-Host ("安装根   ：{0}" -f $Root)
    if (-not $Yes) {
        $ans = Read-Host '输入 YES 继续（其它任意键取消）'
        if ($ans -ne 'YES') {
            Write-Host '已取消（没有做任何改动）'
            exit $script:OkExit.Ok
        }
    }

    Enter-OkStep 'uninstall' -Detail '调用设备侧 deploy-uninstall.sh'
    $candidates = @("$Root/current/deploy/deploy-uninstall.sh", "$Root/deploy/deploy-uninstall.sh", "$Root/upgrade/staging/payload/deploy/deploy-uninstall.sh")
    $unScript = ''
    foreach ($c in $candidates) {
        $t = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', "test -f $c") -What "test -f $c" -ExitCode $script:OkExit.Preflight -NoAssert
        if ($t.ExitCode -eq 0) { $unScript = $c; break }
    }
    if (-not $unScript) {
        Fail -Message '设备上找不到 deploy-uninstall.sh' -File ($candidates -join ' | ') -Expect '至少一处存在' -Actual '都不存在' -ExitCode $script:OkExit.Switch -Remedy '手工删除 systemd unit 与安装根，或重装一次获得脚本'
    }
    $uArgs = @("sh '$unScript'", '--root', "'$Root'")
    if ($Purge) { $uArgs += '--purge' }
    if ($Sim) { $uArgs += '--sim' }
    $cmd = ($uArgs -join ' ')
    $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $cmd) -What 'deploy-uninstall.sh' -TimeoutSec 300 -ExitCode $script:OkExit.Switch -NoAssert
    $resLine = ($r.Combined -split "`r?`n") | Where-Object { $_ -match '^OK-RESULT ' } | Select-Object -Last 1
    if ($r.ExitCode -ne 0 -or -not $resLine -or $resLine -notmatch 'status=ok') {
        $expect = ''; $actual = ''; $remedy = ''
        if ($r.Combined -match '(?m)^OK-EXPECT (.+)$') { $expect = $Matches[1].Trim() }
        if ($r.Combined -match '(?m)^OK-ACTUAL (.+)$') { $actual = $Matches[1].Trim() }
        if ($r.Combined -match '(?m)^OK-REMEDY (.+)$') { $remedy = $Matches[1].Trim() }
        Fail -Message '卸载失败' -File $unScript -Expect $(if ($expect) { $expect } else { 'OK-RESULT status=ok' }) -Actual $(if ($actual) { $actual } else { "exit=$($r.ExitCode)" }) -ExitCode $script:OkExit.Switch -Remedy $(if ($remedy) { $remedy } else { '看上方设备侧输出' })
    }
    Write-Host ''
    Write-Host ("卸载完成（{0}）" -f $scope)
    Write-Host '提示：如果 UI 还在屏幕上，重启设备后即恢复原厂相机界面'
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
