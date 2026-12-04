# ============================================================================
#  tools/enable-okbox-command.ps1 —— 让工厂模式命令行里直接敲 `okbox` 就能用
#
#  背景（2026-12-01 用户反馈「工厂模式输入 okbox 一点反应没有」）：
#    设备的 PATH 是 /usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin，
#    **不包含 /blackbox**。所以 `okbox` 是 command not found，程序本身没坏。
#    rootfs 默认只读挂载，必须 remount rw 才能放软链，所以这件事只能由部署侧做。
#
#  做的事（幂等，可重复执行）：
#    1) 把仓库里的 tools\okbox.sh 推到 /blackbox/okbox（部署后不会有旧脚本残留）
#    2) remount rw / → 建 3 个软链（/usr/local/bin、/sbin、/usr/bin）→ remount ro /
#    3) 用 `okbox status` 验证真的能跑
#
#  重刷固件、rootfs 恢复只读之后需要重跑一次。okbox.sh 自身也带同样的自愈逻辑
#  （用绝对路径 /blackbox/okbox 跑过一次就会把软链补回来）。
# ============================================================================
[CmdletBinding()]
param(
    [string]$AdbPath = '',
    [string]$Serial = '',
    [string]$Repo = ''
)

$ErrorActionPreference = 'Stop'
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
$src = Join-Path $Repo 'tools\okbox.sh'

function Say($msg) { Write-Host "[okbox] $msg" }
function Die($msg) { Write-Host "[okbox] 失败：$msg" -ForegroundColor Red; exit 1 }

if (-not (Test-Path -LiteralPath $AdbPath)) { Die "adb 不存在：$AdbPath" }
if (-not (Test-Path -LiteralPath $src)) { Die "缺脚本：$src" }

$adbBase = @()
if (-not [string]::IsNullOrWhiteSpace($Serial)) { $adbBase = @('-s', $Serial) }

function Adb([string]$cmd) {
    $out = & $AdbPath @adbBase shell $cmd 2>&1
    return ($out -join "`n")
}

$dev = (& $AdbPath @adbBase devices 2>&1) -join "`n"
if ($dev -notmatch '\tdevice') { Die "设备未连接`n$dev" }
Say "设备已连接"

Say "推送 okbox.sh → /blackbox/okbox"
& $AdbPath @adbBase push $src /blackbox/okbox 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { Die 'adb push 失败' }

$r = Adb 'chmod 0755 /blackbox/okbox; sh -n /blackbox/okbox && echo SYNTAX_OK'
if ($r -notmatch 'SYNTAX_OK') { Die "脚本语法检查未通过：$r" }
Say '脚本语法 OK'

Say '建 PATH 软链（remount rw → ln → remount ro）'
$linkCmd = 'mount -o remount,rw / 2>/dev/null || { echo NO_REMOUNT; exit 0; }; ' +
           'ln -sf /blackbox/okbox /usr/local/bin/okbox; ' +
           'ln -sf /blackbox/okbox /sbin/okbox; ' +
           'ln -sf /blackbox/okbox /usr/bin/okbox; ' +
           'sync; mount -o remount,ro / 2>/dev/null; echo LINKED'
$r = Adb $linkCmd
if ($r -match 'NO_REMOUNT' -and $r -notmatch 'LINKED') {
    Say '警告：rootfs 无法 remount rw，软链没建起来；用 /blackbox/okbox 绝对路径照样能跑' -ForegroundColor Yellow
}

$r = Adb 'command -v okbox; okbox status 2>&1 | head -8'
Say "验证输出：`n$r"
if ($r -match '/usr/local/bin/okbox' -or $r -match '/sbin/okbox' -or $r -match '/usr/bin/okbox') {
    Say '完成：现在工厂模式命令行里直接敲 okbox 就能用' -ForegroundColor Green
} else {
    Say '软链没生效，请把上面的输出发给维护者' -ForegroundColor Yellow
    exit 1
}
