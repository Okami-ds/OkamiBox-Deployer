<#
.SYNOPSIS
    给 DJI GUI 打「设置 → 认证信息 = 启动 OkamiBox」补丁（或查询状态 / 回滚）。

.DESCRIPTION
    背景见 docs/33-DJI-GUI-设置入口补丁.md：
    /usr/bin/dji_gui_on_disp0 是未 strip 的 aarch64 ELF，设置页第 28 项的点击回调
    onPressRegulatory 在文件偏移 0x612220；把它改成
        bti c ; adrp x0,.rodata ; add x0,#0xc2e ; b <system>
    再在 0xac8c2e 写 "systemctl start okamibox\0"，就能在相机界面点进 OkamiBox。

    -Action status     只读：比对原始/补丁后 md5，并回读两处字节
    -Action apply      推送 payload + 执行 apply.sh（副本+dd+原子 mv，绕开 ETXTBSY）
    -Action rollback   用备份覆盖回去（同样走副本+mv，不原地写运行中的 ELF）

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File tools\patch-dji-gui.ps1 -Action status
    powershell -ExecutionPolicy Bypass -File tools\patch-dji-gui.ps1 -Action apply
    powershell -ExecutionPolicy Bypass -File tools\patch-dji-gui.ps1 -Action rollback
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'apply', 'rollback')]
    [string]$Action = 'status',

    [string]$Serial = '123456789ABCDEF',

    [string]$AdbPath = '',

    # apply 前是否要二次确认（默认要；CI/无人值守传 -Force）
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$script:OkExit = @{ Preflight = 10; Transfer = 11; Verify = 12; Failed = 13 }

$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$Payload = Join-Path $RepoRoot 'deploy\device\dji-gui-patch'
# adb 定位统一走 tools\adb-find.ps1（不再写死开发机路径）
. (Join-Path $PSScriptRoot 'adb-find.ps1')
if ([string]::IsNullOrWhiteSpace($AdbPath)) {
    $AdbPath = Find-OkAdbPath -Repo $Repo
    if (-not $AdbPath) {
        Write-Host (Get-OkAdbNotFoundHint -Repo $Repo) -ForegroundColor Yellow
        exit 2
    }
}
$RemoteDir = '/data/local/tmp/dji_patch'

# 注意：md5 只做记录。真机上这台机器的固件与 zip 作者那台不同
#   （实测 73dbf24b17b0a3e753cb533f5105e11f，zip 里是 2af58f5c…/ae7dfa…），
# 所以判定改用"偏移处不变量"：
#   原始   : 0x612220 首 4 字节 = paciasp (3f 23 03 d5)
#   已打补丁: 0x612220 首 4 字节 = bti c (5f 24 03 d5) 且 0xac8c2e 处 = "systemctl start okamibox"
$OrigMd5 = '2af58f5c204ae01b2ae288528cb81fe0'
$PatchedMd5 = 'ae7dfaafe77e1e64026d21495e188f49'
$Orig = '/usr/bin/dji_gui_on_disp0'
$Bak = '/blackbox/okamibox/backup/dji_gui_on_disp0.orig'

function Write-Step([string]$Text) { Write-Host "== $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "   $Text" -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host "   $Text" -ForegroundColor Yellow }

function Invoke-Adb {
    param([string[]]$Arguments, [switch]$NoThrow)
    # adb 会把 warning 写到 stderr；PS 5.1 在 Stop 模式下会把它当终止错误，
    # 所以这里临时切到 Continue，退出码自己判断。
    $oldPref = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $out = & $AdbPath @Arguments 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $oldPref
    if ($code -ne 0 -and -not $NoThrow) {
        throw ("adb {0} 失败（exit={1}）：{2}" -f ($Arguments -join ' '), $code, ($out -join "`n"))
    }
    return [pscustomobject]@{ Output = ($out -join "`n"); ExitCode = $code }
}

function Test-Preflight {
    Write-Step '前置检查'
    if (-not (Test-Path $AdbPath)) { throw "adb 不存在：$AdbPath" }
    $d = Invoke-Adb -Arguments @('devices')
    if ($d.Output -notmatch [regex]::Escape($Serial) + '\s+device') {
        throw "设备不在线：$Serial（先 adb devices 确认）"
    }
    foreach ($f in @('patch_str.bin', 'patch_code.bin', 'apply.sh')) {
        $p = Join-Path $Payload $f
        if (-not (Test-Path $p)) { throw "payload 缺失：$p" }
    }
    Write-Ok "设备 $Serial 在线；payload 齐全"
}

function Get-GuiState {
    $r = Invoke-Adb -Arguments @('shell', "md5sum $Orig")
    $md5 = ($r.Output -split '\s+')[0]
    $b = Invoke-Adb -Arguments @('shell', "ls -l '$Bak' 2>/dev/null") -NoThrow
    $hasBak = ($b.ExitCode -eq 0 -and $b.Output -match 'dji_gui_on_disp0\.orig')
    [pscustomobject]@{ Md5 = $md5; Backup = $hasBak }
}

function Get-Invariant {
    $c = Invoke-Adb -Arguments @('shell', "dd if=$Orig bs=1 skip=$((0x612220)) count=4 2>/dev/null | od -An -tx1 | tr -d ' \n'") -NoThrow
    $s = Invoke-Adb -Arguments @('shell', "dd if=$Orig bs=1 skip=$((0xac8c2e)) count=24 2>/dev/null") -NoThrow
    [pscustomobject]@{ Head = $c.Output.Trim(); Str = $s.Output.Trim() }
}

function Show-Status {
    Write-Step '当前状态'
    $st = Get-GuiState
    $inv = Get-Invariant
    Write-Ok "$Orig md5 = $($st.Md5)（记录用；不同固件版本会不同）"
    Write-Ok ("0x612220 首 4 字节 = " + $inv.Head + "（原始应为 3f2303d5=paciasp，补丁后为 5f2403d5=bti c）")
    if ($inv.Head -eq '5f2403d5' -and $inv.Str -like 'systemctl start okamibox*') {
        Write-Ok '判定：已打补丁（点「设置 → 认证信息」会 systemctl start okamibox）'
    } elseif ($inv.Head -eq '3f2303d5') {
        Write-Ok '判定：原始（未打补丁，偏移不变量匹配 → 可以安全 apply）'
    } else {
        Write-Warn2 '判定：偏移处不变量不匹配（固件布局不同）——拒绝自动处理，避免打坏 gui'
    }
    Write-Ok ("备份文件：" + $(if ($st.Backup) { "$Bak 存在" } else { '无' }))
    $s = Invoke-Adb -Arguments @('shell', "dd if=$Orig bs=1 skip=$((0xac8c2e)) count=25 2>/dev/null") -NoThrow
    Write-Ok ("0xac8c2e 处 25 字节：" + $s.Output.Trim())
    $c = Invoke-Adb -Arguments @('shell', "dd if=$Orig bs=1 skip=$((0x612220)) count=12 2>/dev/null | od -An -tx1 | tr -d '\n'") -NoThrow
    Write-Ok ("0x612220 处 12 字节：" + $c.Output.Trim())
}

function Invoke-Apply {
    if (-not $Force) {
        Write-Warn2 '这会修改 /usr/bin/dji_gui_on_disp0（系统分区）并重启 DJI gui。'
        $ans = Read-Host '确认继续？输入 yes'
        if ($ans -ne 'yes') { Write-Warn2 '已取消'; exit 0 }
    }
    Test-Preflight
    Show-Status
    Write-Step "推送 payload 到 $RemoteDir"
    (Invoke-Adb -Arguments @('shell', "mkdir -p $RemoteDir")) | Out-Null
    foreach ($f in @('patch_str.bin', 'patch_code.bin', 'apply.sh')) {
        (Invoke-Adb -Arguments @('push', (Join-Path $Payload $f), "$RemoteDir/$f")) | Out-Null
        Write-Ok "push $f"
    }
    Write-Step '先让 DJI gui 可重启（okbox deep 档会 mask/stop gui，补丁后必须由 gui 提供入口）'
    $prep = 'systemctl stop okamibox 2>/dev/null; systemctl unmask gui 2>/dev/null; systemctl start gui 2>/dev/null; systemctl is-active gui 2>/dev/null'
    $pr = Invoke-Adb -Arguments @('shell', $prep) -NoThrow
    Write-Ok ("gui 状态：" + $pr.Output.Trim())

    Write-Step '执行 apply.sh（备份 → 副本 → dd → 原子 mv → 重启 gui）'
    $cmd = "sed -i 's/\r$//' $RemoteDir/apply.sh; cd $RemoteDir && sh ./apply.sh"
    $r = Invoke-Adb -Arguments @('shell', $cmd) -NoThrow
    Write-Host $r.Output
    Write-Step '校验（偏移不变量，不依赖 md5）'
    $inv = Get-Invariant
    if ($inv.Head -eq '5f2403d5' -and $inv.Str -like 'systemctl start okamibox*') {
        Write-Ok ('0x612220 = bti c ✓ · 0xac8c2e = "' + $inv.Str + '" ✓')
        Write-Ok '现在：相机 设置 → 认证信息/法规信息 → 会启动 OkamiBox'
        exit 0
    }
    Write-Warn2 ("校验失败：0x612220=" + $inv.Head + " · 0xac8c2e='" + $inv.Str + "'")
    Write-Warn2 '回滚：-Action rollback'
    exit $script:OkExit.Verify
}

function Invoke-Rollback {
    Test-Preflight
    $st = Get-GuiState
    if (-not $st.Backup) { throw "没有备份（$Bak），无法自动回滚" }
    Write-Step '回滚（备份 → 副本 → 原子 mv → 重启 gui）'
    $cmd = @(
        'set -e',
        "mount -o remount,rw /",
        "rm -f /usr/bin/.dji_gui_restore",
        "cp -p '$Bak' /usr/bin/.dji_gui_restore",
        'chmod 755 /usr/bin/.dji_gui_restore',
        "mv -f /usr/bin/.dji_gui_restore '$Orig'",
        'sync',
        'mount -o remount,ro / || true',
        'systemctl restart gui',
        'sleep 3',
        'systemctl is-active gui || true',
        "md5sum '$Orig'"
    ) -join '; '
    $r = Invoke-Adb -Arguments @('shell', $cmd) -NoThrow
    Write-Host $r.Output
    $inv = Get-Invariant
    if ($inv.Head -eq '3f2303d5') {
        Write-Ok '已回滚到原始版本（0x612220 = paciasp）'
        exit 0
    }
    Write-Warn2 '回滚后 md5 与原始值不一致，请人工确认'
    exit $script:OkExit.Verify
}

Write-Host 'DJI GUI「设置入口」补丁工具' -ForegroundColor White
switch ($Action) {
    'status' { Test-Preflight; Show-Status }
    'apply' { Invoke-Apply }
    'rollback' { Invoke-Rollback }
}
