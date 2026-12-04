# ============================================================================
#  okami-selftest.ps1 — 一键真机测试（陪测脚本）
#
#  用户插上设备后运行：
#      powershell -NoProfile -ExecutionPolicy Bypass -File tools\okami-selftest.ps1
#
#  会依次跑 5 组测试，每组打印【判据】和实测结果，最后汇总 PASS/FAIL/SKIP。
#  **不写设备系统分区、不 mask 服务、不改配置**；所有测试 90 秒内自动退出。
#  唯一副作用：push 三个二进制到 /data/local/tmp（临时目录）。
# ============================================================================
[CmdletBinding()]
param(
    [string]$AdbPath = '',
    [string]$Repo = '',
    [switch]$SkipPush,
    [switch]$Interactive   # 交互式：每组之间暂停，等用户按屏幕/按键
)

$ErrorActionPreference = 'Continue'
if ([string]::IsNullOrWhiteSpace($Repo)) {
    $Repo = Split-Path -Parent $PSScriptRoot
}
# adb 定位统一走 tools\adb-find.ps1（不再写死开发机路径）
. (Join-Path $PSScriptRoot 'adb-find.ps1')
if ([string]::IsNullOrWhiteSpace($AdbPath)) {
    $AdbPath = Find-OkAdbPath -Repo $Repo
    if (-not $AdbPath) {
        Write-Host (Get-OkAdbNotFoundHint -Repo $Repo) -ForegroundColor Yellow
        exit 2
    }
}
$script:results = New-Object System.Collections.Generic.List[object]

function Log { param([string]$lvl, [string]$msg)
    $color = switch ($lvl) { 'PASS' {'Green'} 'FAIL' {'Red'} 'WARN' {'Yellow'} 'INFO' {'Cyan'} default {'White'} }
    Write-Host ("[{0}] {1}" -f $lvl, $msg) -ForegroundColor $color
}
function Adb { param([string]$Command)
    $out = & $AdbPath shell $Command 2>&1
    return ($out -join "`n")
}
function Record { param([string]$id,[string]$desc,[bool]$ok,[string]$evidence)
    $script:results.Add([pscustomobject]@{Id=$id;Desc=$desc;Ok=$ok;Evidence=$evidence})
    Log $(if($ok){'PASS'}else{'FAIL'}) "$id $desc — $evidence"
}

# ---------- 0. 前置 ----------
Write-Host "`n========== OkamiBox 真机陪测 ==========" -ForegroundColor Magenta
Write-Host "仓库: $Repo"
if (-not (Test-Path -LiteralPath $AdbPath)) { Log 'FAIL' "adb 不存在: $AdbPath"; exit 1 }
$dev = & $AdbPath devices 2>&1
if (-not ($dev -match '\tdevice')) { Log 'FAIL' "设备未连接`n$dev"; exit 1 }
Log 'PASS' "设备: $(($dev | Where-Object {$_ -match '\tdevice'}) -join '')"

# 服务必须全 active（用户日常状态）
$svc = Adb 'systemctl is-active gui sub_gui dji_camera3 2>&1'
if ($svc -notmatch 'active') { Log 'WARN' "服务起始状态: $svc" } else { Log 'PASS' "服务起始状态: $svc" }

# push 二进制
if (-not $SkipPush) {
    foreach ($n in @('okamibox','okamid','oksleepd')) {
        $src = Join-Path $Repo "build\$n"
        if (-not (Test-Path $src)) { Log 'FAIL' "缺产物: $src"; continue }
        & $AdbPath push $src "/data/local/tmp/$n" 2>&1 | Out-Null
    }
    [void](Adb 'chmod 755 /data/local/tmp/okamibox /data/local/tmp/okamid /data/local/tmp/oksleepd')
    Log 'INFO' "已 push 三个二进制到 /data/local/tmp"
}

$ENVSET = 'cd /data/local/tmp; export XDG_RUNTIME_DIR=/run/user/root; export WAYLAND_DISPLAY=wayland-1; '

# 清掉上次残留状态（避免 recover 分支干扰）
[void](Adb 'rm -f /blackbox/okamibox/state/intent.journal 2>/dev/null')

# ---------- 1. --probe 退出码 ----------
Write-Host "`n--- T1: --probe 退出码（SIGSEGV 回归）---"
$r = Adb ($ENVSET + 'timeout -s TERM 12 ./okamibox --probe >/dev/null 2>&1; echo "RC=$?"')
Record 'T1' 'probe 不崩' ($r -match 'RC=0') $r

# ---------- 2. --self-check ----------
Write-Host "`n--- T2: --self-check（全部 5 组自检）---"
$r = Adb ($ENVSET + 'timeout -s TERM 60 ./okamibox --self-check 2>&1 | tail -14; echo "DONE"')
$rr = Adb ($ENVSET + 'timeout -s TERM 60 ./okamibox --self-check >/dev/null 2>&1; echo "RC=$?"')
Record 'T2' 'self-check 5 组全过且 exit 0' ($rr -match 'RC=0') "$r`n$rr"

# ---------- 3. 启动/8 屏/副屏/帧 ----------
Write-Host "`n--- T3: 启动 12 秒（quick 模式，不接管）---"
[void](Adb 'rm -f /blackbox/okamibox/state/intent.journal 2>/dev/null')
$r = Adb ($ENVSET + 'timeout -s TERM 18 ./okamibox --seconds 12 --mode quick 2>&1 | grep -e "DISP_" -e "APPS_INIT" -e "frames=" -e "ERROR" | head -12')
$okdisp = ($r -match 'DISP_MAIN.*400x712') -and ($r -match 'DISP_SUB.*342x342') -and ($r -match 'APPS_INIT.*sub=1')
$okframe = ($r -match 'frames=[1-9]')
$noerr = ($r -notmatch 'lvl=ERROR')
Record 'T3a' '双屏识别 + 副屏 sub=1' $okdisp $r
Record 'T3b' '有帧输出 + 零 ERROR' ($okframe -and $noerr) $r

# ---------- 4. status.json 运行时状态 ----------
Write-Host "`n--- T4: status.json 运行时状态（必须在运行中读，退出后是 off）---"
[void](Adb 'rm -f /blackbox/okamibox/state/intent.journal 2>/dev/null')
[void](Adb ($ENVSET + 'setsid nohup ./okamibox --seconds 20 --mode quick > /tmp/okami-run.log 2>&1 & echo started'))
Start-Sleep -Seconds 6
$r = Adb 'cat /blackbox/okamibox/state/status.json 2>&1 | grep -e "phase_name" -e "disp0_ok" -e "disp1_ok" -e "touch0_grabbed" -e "touch1_grabbed"'
$okst = ($r -match 'disp0_ok":\s*1') -and ($r -match 'disp1_ok":\s*1') -and ($r -match 'touch0_grabbed":\s*1') -and ($r -match 'touch1_grabbed":\s*1')
Record 'T4' '运行中 status.json 双屏+双触摸都 OK' $okst $r
if ($Interactive) { Read-Host "  现在看屏幕：是 OkamiBox 界面吗？看完按回车继续" }
[void](Adb 'pkill -x okamibox 2>/dev/null')
Start-Sleep -Seconds 2

# ---------- 5. oksleepd 画黑/唤醒/退出 ----------
Write-Host "`n--- T5: oksleepd 息屏守护（20 秒黑 + 点屏唤醒 + 安全退出）---"
if ($Interactive) {
    Write-Host "  脚本已启动 oksleepd --idle-sec 20。请等 20 秒屏幕变黑，然后【点一下屏幕】，看是否亮。" -ForegroundColor Yellow
}
[void](Adb 'pkill -x oksleepd 2>/dev/null')
$r = Adb ($ENVSET + 'setsid nohup ./oksleepd --idle-sec 20 --verbose > /tmp/okami-sleep.log 2>&1 & echo started')
Start-Sleep -Seconds 24
$mid = Adb 'for b in /sys/class/backlight/*; do echo "$b=$(cat $b/brightness) blp=$(cat $b/bl_power)"; done; echo "suboff=$(cat /mnt/media_rw/emulated/blackbox/state/suboff.txt 2>/dev/null)"'
$isblack = ($mid -match 'blp=4') -and ($mid -match 'suboff=1')
Record 'T5a' '20 秒后黑屏（bl_power=4 + suboff=1）' $isblack $mid
if ($Interactive) { Read-Host "  点完屏幕后按回车继续" }
[void](Adb 'pkill -x oksleepd')
Start-Sleep -Seconds 2
$after = Adb 'grep -v DEBUG /tmp/okami-sleep.log | tail -7; echo "--- 背光 ---"; for b in /sys/class/backlight/*; do echo "$b=$(cat $b/brightness) blp=$(cat $b/bl_power)"; done; echo "suboff=$(cat /mnt/media_rw/emulated/blackbox/state/suboff.txt 2>/dev/null)"'
$clean = ($after -match '清理完成') -and ($after -match 'suboff=0')
Record 'T5b' 'pkill 后清理完成 + 背光恢复' $clean $after

# ---------- 汇总 ----------
Write-Host "`n========== 汇总 ==========" -ForegroundColor Magenta
$p = @($script:results | Where-Object {$_.Ok}).Count
$f = @($script:results | Where-Object {-not $_.Ok}).Count
Write-Host "PASS=$p  FAIL=$f"

# 恢复服务（如果测试期间被停了）
Write-Host "`n恢复服务: " -NoNewline
$r = Adb 'systemctl start gui sub_gui dji_camera3 2>&1; systemctl is-active gui sub_gui dji_camera3'
Write-Host $r

if ($f -gt 0) {
    Write-Host "`n失败项明细：" -ForegroundColor Red
    $script:results | Where-Object {-not $_.Ok} | ForEach-Object {
        Write-Host ("  {0} {1}" -f $_.Id, $_.Desc) -ForegroundColor Red
        Write-Host ("    {0}" -f ($_.Evidence -replace "`n", " | ")) -ForegroundColor DarkGray
    }
}
