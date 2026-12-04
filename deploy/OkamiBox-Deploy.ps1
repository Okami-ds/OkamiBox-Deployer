# ============================================================================
# deploy/OkamiBox-Deploy.ps1 —— 极简部署 GUI（P1，PowerShell + WinForms）
#
# 为什么是 WinForms：目标机器是 Windows 7/10/11 自带 PowerShell 5.1，
# 不引入 .NET 8 / WinUI3 / 任何安装器（BRIEF §0 的成本约束）。
#
# 四态：预检 -> 安装 -> 进度 -> 完成（失败时显示原因并给「回滚」按钮）。
# 真正的逻辑全部在 tools\install.ps1 / tools\rollback.ps1（GUI 只是壳，避免第二份实现）。
#
# 用法：powershell -NoProfile -ExecutionPolicy Bypass -File deploy\OkamiBox-Deploy.ps1
# ============================================================================
[CmdletBinding()]
param(
    [string]$AdbPath = '',
    [string]$Serial = '',
    [switch]$Sim
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. (Join-Path $PSScriptRoot 'lib\common.ps1')

$repo = Get-OkRepoRoot
$installScript = Join-Path $repo 'tools\install.ps1'
$rollbackScript = Join-Path $repo 'tools\rollback.ps1'
$script:Phase = 'preflight'
$script:Proc = $null

$form = New-Object System.Windows.Forms.Form
$form.Text = 'OkamiBox 安装器（阿神盒）'
$form.Size = New-Object System.Drawing.Size(760, 560)
$form.StartPosition = 'CenterScreen'
$form.BackColor = [System.Drawing.Color]::FromArgb(24, 24, 28)
$form.ForeColor = [System.Drawing.Color]::FromArgb(232, 232, 238)
$form.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)

$title = New-Object System.Windows.Forms.Label
$title.Text = 'OkamiBox · 阿神盒'
$title.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 16, [System.Drawing.FontStyle]::Bold)
$title.Location = New-Object System.Drawing.Point(16, 12)
$title.Size = New-Object System.Drawing.Size(400, 34)
$form.Controls.Add($title)

$subtitle = New-Object System.Windows.Forms.Label
$subtitle.Text = 'DJI Action 5 Pro（AC204）· 单一清单 manifest.json · 可回滚'
$subtitle.ForeColor = [System.Drawing.Color]::FromArgb(150, 150, 160)
$subtitle.Location = New-Object System.Drawing.Point(18, 48)
$subtitle.Size = New-Object System.Drawing.Size(720, 22)
$form.Controls.Add($subtitle)

# 四态指示
$phaseBox = New-Object System.Windows.Forms.FlowLayoutPanel
$phaseBox.Location = New-Object System.Drawing.Point(16, 80)
$phaseBox.Size = New-Object System.Drawing.Size(720, 34)
$phaseBox.WrapContents = $false
$form.Controls.Add($phaseBox)
$phaseLabels = @{}
foreach ($p in @(@('preflight', '① 预检'), @('install', '② 安装'), @('progress', '③ 进度'), @('done', '④ 完成'))) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = '  ' + $p[1] + '  '
    $l.AutoSize = $true
    $l.Padding = New-Object System.Windows.Forms.Padding(6, 6, 6, 6)
    $l.BackColor = [System.Drawing.Color]::FromArgb(40, 40, 46)
    $l.ForeColor = [System.Drawing.Color]::FromArgb(200, 200, 210)
    $phaseBox.Controls.Add($l)
    $phaseLabels[$p[0]] = $l
}

$detail = New-Object System.Windows.Forms.Label
$detail.Text = '点「开始安装」会先做预检（设备在线 / 型号 / 空间 / 可写），任何一步失败都会停下来并说明原因。'
$detail.Location = New-Object System.Drawing.Point(16, 122)
$detail.Size = New-Object System.Drawing.Size(720, 40)
$detail.ForeColor = [System.Drawing.Color]::FromArgb(190, 190, 200)
$form.Controls.Add($detail)

$logBox = New-Object System.Windows.Forms.TextBox
$logBox.Location = New-Object System.Drawing.Point(16, 168)
$logBox.Size = New-Object System.Drawing.Size(720, 300)
$logBox.Multiline = $true
$logBox.ScrollBars = 'Vertical'
$logBox.ReadOnly = $true
$logBox.BackColor = [System.Drawing.Color]::FromArgb(16, 16, 20)
$logBox.ForeColor = [System.Drawing.Color]::FromArgb(200, 220, 200)
$logBox.Font = New-Object System.Drawing.Font('Consolas', 9)
$form.Controls.Add($logBox)

$btnInstall = New-Object System.Windows.Forms.Button
$btnInstall.Text = '开始安装'
$btnInstall.Location = New-Object System.Drawing.Point(16, 482)
$btnInstall.Size = New-Object System.Drawing.Size(120, 32)
$form.Controls.Add($btnInstall)

$btnRollback = New-Object System.Windows.Forms.Button
$btnRollback.Text = '回滚到上一版'
$btnRollback.Location = New-Object System.Drawing.Point(148, 482)
$btnRollback.Size = New-Object System.Drawing.Size(130, 32)
$btnRollback.Enabled = $false
$form.Controls.Add($btnRollback)

$btnPreflight = New-Object System.Windows.Forms.Button
$btnPreflight.Text = '只预检'
$btnPreflight.Location = New-Object System.Drawing.Point(290, 482)
$btnPreflight.Size = New-Object System.Drawing.Size(100, 32)
$form.Controls.Add($btnPreflight)

$btnClose = New-Object System.Windows.Forms.Button
$btnClose.Text = '关闭'
$btnClose.Location = New-Object System.Drawing.Point(636, 482)
$btnClose.Size = New-Object System.Drawing.Size(100, 32)
$form.Controls.Add($btnClose)

function Set-Phase([string]$Name) {
    $script:Phase = $Name
    foreach ($k in $phaseLabels.Keys) {
        $lb = $phaseLabels[$k]
        if ($k -eq $Name) {
            $lb.BackColor = [System.Drawing.Color]::FromArgb(0, 120, 212)
            $lb.ForeColor = [System.Drawing.Color]::White
        } elseif ($k -eq 'rollback' -and $Name -eq 'rollback') {
            $lb.BackColor = [System.Drawing.Color]::FromArgb(180, 90, 0)
        } else {
            $lb.BackColor = [System.Drawing.Color]::FromArgb(40, 40, 46)
            $lb.ForeColor = [System.Drawing.Color]::FromArgb(200, 200, 210)
        }
    }
    $form.Refresh()
}

function Add-Log([string]$Line) {
    $logBox.AppendText($Line + "`r`n")
    $logBox.SelectionStart = $logBox.TextLength
    $logBox.ScrollToCaret()
}

function Set-Busy([bool]$Busy) {
    $btnInstall.Enabled = -not $Busy
    $btnPreflight.Enabled = -not $Busy
    $btnRollback.Enabled = (-not $Busy) -and ($script:Phase -eq 'done')
}

function Start-Child([string]$Script, [string[]]$ArgList) {
    $cli = New-Object System.Collections.Generic.List[string]
    foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)) { $cli.Add($a) }
    foreach ($a in $ArgList) { $cli.Add($a) }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Get-OkPowerShellHost
    $psi.Arguments = (($cli | ForEach-Object { Quote-WinArg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $script:Proc = [System.Diagnostics.Process]::Start($psi)
    return $script:Proc
}

function Invoke-UiRun {
    param([string]$Script, [string[]]$ArgList, [string]$PhaseName)
    Set-Busy $true
    Set-Phase $PhaseName
    Add-Log ''
    Add-Log ('=== ' + (Split-Path $Script -Leaf) + ' ' + ($ArgList -join ' ') + ' ===')
    $p = Start-Child -Script $Script -ArgList $ArgList
    while (-not $p.HasExited) {
        $line = $p.StandardOutput.ReadLine()
        if ($null -ne $line) { if ($line.Trim()) { Add-Log $line } }
        elseif ($p.HasExited) { break }
        else {
            $err = $p.StandardError.ReadLine()
            if ($null -ne $err) { if ($err.Trim()) { Add-Log ('! ' + $err) } } else { Start-Sleep -Milliseconds 60 }
        }
        [System.Windows.Forms.Application]::DoEvents()
    }
    foreach ($rest in ($p.StandardOutput.ReadToEnd() -split "`r?`n")) { if ($rest.Trim()) { Add-Log $rest } }
    foreach ($rest in ($p.StandardError.ReadToEnd() -split "`r?`n")) { if ($rest.Trim()) { Add-Log ('! ' + $rest) } }
    Set-Busy $false
    return $p.ExitCode
}

$commonArgs = New-Object System.Collections.Generic.List[string]
if ($AdbPath) { $commonArgs.Add('-AdbPath'); $commonArgs.Add($AdbPath) }
if ($Serial) { $commonArgs.Add('-Serial'); $commonArgs.Add($Serial) }
if ($Sim) { $commonArgs.Add('-Sim') }

$btnPreflight.Add_Click({
        $args = @($commonArgs) + @('-DryRun')
        $code = Invoke-UiRun -Script $installScript -ArgList $args -PhaseName 'preflight'
        if ($code -eq 0) {
            Set-Phase 'preflight'
            $detail.Text = '预检通过。点「开始安装」真正写入设备（会先备份上一版）。'
        } else {
            Set-Phase 'done'
            $detail.Text = ('预检失败（退出码 {0}）。看下方原因；修好后重试。' -f $code)
            $btnRollback.Enabled = $true
        }
    })

$btnInstall.Add_Click({
        $args = @($commonArgs)
        $code = Invoke-UiRun -Script $installScript -ArgList $args -PhaseName 'install'
        if ($code -eq 0) {
            Set-Phase 'done'
            $detail.Text = '安装完成。UI 没有自动启动（避免抢屏）：需要时运行 systemctl start okamibox.service。'
            $btnRollback.Enabled = $true
        } else {
            Set-Phase 'done'
            $detail.Text = ('安装失败（退出码 {0}）。已保留上一版：可以点「回滚到上一版」恢复。' -f $code)
            $btnRollback.Enabled = $true
        }
    })

$btnRollback.Add_Click({
        $args = @($commonArgs)
        $code = Invoke-UiRun -Script $rollbackScript -ArgList $args -PhaseName 'rollback'
        $phaseLabels['rollback'] = $phaseLabels['done']
        if ($code -eq 0) {
            $detail.Text = '回滚完成（已回到上一版并通过自检）。'
        } else {
            $detail.Text = ('回滚失败（退出码 {0}）。设备可能仍可用；看下方原因，必要时用新包重装。' -f $code)
        }
    })

$btnClose.Add_Click({ $form.Close() })

$form.Add_Shown({
        Add-Log 'OkamiBox 安装器（P1 骨架）'
        Add-Log ('仓库: ' + $repo)
        if ($Sim) { Add-Log '注意：SIM 模式（假 adb + 本地设备根），结果不代表真机。' }
        Add-Log '点「只预检」先看环境是否就绪。'
    })

[void]$form.ShowDialog()
