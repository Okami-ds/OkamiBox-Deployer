#requires -Version 5.1
<#
  OkamiBox Deployer - WPF shell (Windows PowerShell 5.1, no compile step)

  Design notes
  ------------
  * This file is the UI shell only. All device work lives in tools\install.ps1,
    tools\rollback.ps1 and tools\uninstall.ps1 driven by deploy\manifest.json.
  * ASCII only: PS 5.1 reads BOM-less files as ANSI, so every Chinese string is
    loaded from strings.json (read with -Encoding UTF8) or comes from child
    process stdout which we decode as UTF-8 ourselves.
  * Never fake success: the progress bar only advances on parsed OK-PROGRESS
    lines, and the result banner uses the child exit code.
#>

[CmdletBinding()]
param(
    [string]$AdbPath = '',
    [string]$Serial = '',
    [switch]$NoSplash,
    # CI/self-check helper: open the window, wait, close it, return an exit code.
    [int]$SmokeTest = 0
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

# ---------------------------------------------------------------- crash guard
# The launcher starts us with -WindowStyle Hidden, so a startup failure would be
# invisible. Trap everything, write a log next to the UI logs and tell the user.
# Kept ASCII-only for the reason in the header comment.
trap {
    $msg = $_.Exception.Message
    $crash = Join-Path $env:TEMP 'okamibox-deployer-crash.log'
    try {
        $txt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + "`r`n" + $msg + "`r`n`r`n" + ($_ | Out-String)
        [System.IO.File]::WriteAllText($crash, $txt, (New-Object System.Text.UTF8Encoding($true)))
    } catch { }
    try {
        Add-Type -AssemblyName PresentationFramework -ErrorAction SilentlyContinue
        $body = (T 'app.crash.body' 'OkamiBox Deployer failed to start.') + "`r`n`r`n" + $msg + "`r`n`r`n" + $crash
        [void][System.Windows.MessageBox]::Show($body, (T 'app.crash.title' 'OkamiBox Deployer'), 'OK', 'Error')
    } catch { }
    exit 9
}

# ---------------------------------------------------------------- assemblies
Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Xaml

if (-not ('System.Windows.Application' -as [type])) { throw 'WPF is unavailable.' }

# ---------------------------------------------------------------- paths
$script:UiDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$script:DeployDir = Split-Path -Parent $script:UiDir
$script:RepoRoot = Split-Path -Parent $script:DeployDir
$script:ManifestPath = Join-Path $script:DeployDir 'manifest.json'
$script:InstallPs1 = Join-Path $script:RepoRoot 'tools\install.ps1'
$script:RollbackPs1 = Join-Path $script:RepoRoot 'tools\rollback.ps1'
$script:UninstallPs1 = Join-Path $script:RepoRoot 'tools\uninstall.ps1'
$script:HttpServerPs1 = Join-Path $script:UiDir 'HttpServer.ps1'
$script:WebRoot = Join-Path $script:UiDir 'web'
$script:LogRoot = Join-Path $script:RepoRoot 'logs'
$script:SettingsFile = Join-Path (Join-Path $env:LOCALAPPDATA 'OkamiBox') 'settings.json'
$script:ThemeName = 'dark'
$script:NavSyncing = $false
$script:PsExe = (Get-Process -Id $PID).Path
if (-not $script:PsExe) { $script:PsExe = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" }

# The package may live on a read-only medium (or a locked-down Program Files
# folder). Never let log plumbing abort the UI: fall back to %TEMP%.
function Initialize-LogRoot {
    try {
        if (-not (Test-Path -LiteralPath $script:LogRoot)) {
            New-Item -ItemType Directory -Path $script:LogRoot -Force -ErrorAction Stop | Out-Null
        }
        $probe = Join-Path $script:LogRoot ('.w-' + $PID)
        [System.IO.File]::WriteAllText($probe, 'ok')
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
        return
    } catch {
        $fallback = Join-Path $env:TEMP 'okamibox-logs'
        try {
            if (-not (Test-Path -LiteralPath $fallback)) {
                New-Item -ItemType Directory -Path $fallback -Force -ErrorAction Stop | Out-Null
            }
        } catch { return }
        $script:LogRoot = $fallback
    }
}
Initialize-LogRoot

$script:UiLogFile = Join-Path $script:LogRoot ('ui-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log')
$script:WebLogFile = Join-Path $script:LogRoot ('web-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '.log')

# ---------------------------------------------------------------- strings
$script:S = $null
$stringsPath = Join-Path $script:UiDir 'strings.json'
if (Test-Path -LiteralPath $stringsPath) {
    $script:S = Get-Content -LiteralPath $stringsPath -Raw -Encoding UTF8 | ConvertFrom-Json
}
function T([string]$Key, [string]$Fallback = '') {
    if ($null -eq $script:S) { return $Fallback }
    $v = $script:S.PSObject.Properties[$Key]
    if ($null -eq $v) { return $Fallback }
    return [string]$v.Value
}

# ---------------------------------------------------------------- state
$script:Adb = ''
$script:SerialSel = $Serial
$script:DevReady = $false
$script:Deploying = $false
$script:WebJob = $null
$script:WebPort = 0
$script:WebUrl = ''
$script:Busy = $false
$script:Brushes = @{}
$script:PumpCounter = 0

# ---------------------------------------------------------------- XAML
$parserCtx = New-Object System.Windows.Markup.ParserContext
$parserCtx.BaseUri = New-Object System.Uri(([System.IO.Path]::GetFullPath($script:UiDir + [System.IO.Path]::DirectorySeparatorChar)))
# Load from the raw byte stream: XamlReader.Parse(string) re-encodes the text and
# chokes on non-ASCII titles ("Invalid character in the given encoding"), while a
# FileStream lets XmlReader honour the UTF-8 bytes directly.
$mainSm = [System.IO.File]::OpenRead((Join-Path $script:UiDir 'main.xaml'))
try {
    $script:Win = [System.Windows.Markup.XamlReader]::Load($mainSm, $parserCtx)
} finally {
    $mainSm.Close()
}

# 窗口图标（标题栏 + 任务栏）：与 exe 的 /win32icon 共用同一个 ico
# 为什么还要单独设：exe 的图标只影响资源管理器显示；WPF 窗口的标题栏/任务栏
# 用的是 Window.Icon，不设就还是默认白框。
$appIco = Join-Path $script:DeployDir 'launcher\app.ico'
if (Test-Path -LiteralPath $appIco) {
    try {
        $dec = New-Object System.Windows.Media.Imaging.IconBitmapDecoder(
            [Uri]::new($appIco),
            [System.Windows.Media.Imaging.BitmapCreateOptions]::PreservePixelFormat,
            [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad)
        if ($dec.Frames.Count -gt 0) { $script:Win.Icon = $dec.Frames[0] }
    } catch {
        # 图标缺失不该影响部署器启动：记一行日志继续
        Write-Host ('[warn] 窗口图标载入失败：' + $_.Exception.Message) -ForegroundColor Yellow
    }
}

# ---------------------------------------------------------------- element refs
$names = @(
    'NavPanel','NavDevice','NavDeploy','NavManage','NavAndroid','NavWoa','NavTools','NavLog','NavAbout',
    'SideDot','SideStatus','TxtSideVersion',
    'TitleBar','TxtPageTitle','TxtPageCrumb','ChipDev','ChipDot','TxtChip','BtnTheme','IcoMoon','IcoSun','BtnMin','BtnMax','BtnClose',
    'PageDevice','DevBadge','DevModel','DevSub','DevSerial','DevAndroid','DevInstalled','DevService',
    'HeroArt','BtnGoDeploy','BtnGoManage',
    'KpiSpace','KpiSpaceSub','KpiFiles','KpiFilesSub','KpiSize','KpiSizeSub','KpiBuild','KpiBuildSub',
    'BtnQuickPreflight','BtnQuickRollback','BtnRefresh','TxtAdbPath','TxtRepoPath',
    'PageDeploy','TgtCam','TgtAndroid','TgtWoa','ChkStart','ChkDry',
    'ProgTitle','ProgSub','ProgTrack','ProgFill','BtnPreflight','BtnDeploy','BtnRollback','BtnUninstall',
    'LogHint','BtnClearLog','BtnOpenLogDir','LogBox',
    'PageManage','WebDot','WebState','WebPort','ChkLan','BtnWebStart','BtnWebStop','BtnWebOpen','BtnWebCopy',
    'WebUrl','WebHint','DevPanelDot','DevPanelState','BtnDevPanelCheck','BtnDevPanelOpen',
    'PageAndroid','AndroidStatus','BtnAndroidDeploy',
    'PageWoa','WoaStatus','BtnWoaDeploy',
    'PageTools','BtnSvcStart','BtnSvcStop','BtnSvcRestart','BtnSvcStatus','BtnDisk','BtnDevLog','BtnCleanLog',
    'BtnClearToolOut','ToolOut','BtnToolsUninstall',
    'PageLog','LogDirText','BtnLogRefresh','BtnLogOpen','BtnLogSave','LogFiles','LogView','LogPlaceholder',
    'PageAbout','AboutVer','AboutChannel','AboutBuild','AboutManifest','AboutRepo','AboutCredit',
    'BtnCheckUpdate','AboutCloud',
    'BtnOpenDocs','BtnOpenDeployDir'
)
$script:UI = @{}
$missing = @()
foreach ($n in $names) {
    $el = $script:Win.FindName($n)
    if ($null -eq $el) { $missing += $n } else { $script:UI[$n] = $el }
}
if ($missing.Count -gt 0) {
    throw ('main.xaml is missing named elements: ' + ($missing -join ', '))
}

function C([string]$Name) { return $script:UI[$Name] }

# ---------------------------------------------------------------- brushes
$hex = @{
    ok = '#7BD88F'; warn = '#FFC85A'; err = '#FF7B72'; step = '#8FD3FF'
    info = '#B9C4D6'; dim = '#6B7689'; fg = '#E8EDF5'; amber = '#F3A93C'
}
foreach ($k in $hex.Keys) {
    $c = New-Object System.Windows.Media.BrushConverter
    $script:Brushes[$k] = $c.ConvertFromString($hex[$k])
}

# ---------------------------------------------------------------- logging
function Write-UiLog([string]$Text) {
    try {
        [System.IO.File]::AppendAllText($script:UiLogFile, $Text + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Add-Line {
    param([string]$Text, [string]$Level = 'info', [string]$Target = 'main')
    if ([string]::IsNullOrEmpty($Text)) { return }
    $box = if ($Target -eq 'tool') { C 'ToolOut' } else { C 'LogBox' }
    try {
        $para = New-Object System.Windows.Documents.Paragraph
        $para.Margin = New-Object System.Windows.Thickness(0)
        $para.LineHeight = 17
        $run = New-Object System.Windows.Documents.Run($Text)
        if ($script:Brushes.ContainsKey($Level)) { $run.Foreground = $script:Brushes[$Level] }
        $run.FontSize = 11.5
        $para.Inlines.Add($run)
        $box.Document.Blocks.Add($para)
        while ($box.Document.Blocks.Count -gt 2000) {
            $box.Document.Blocks.Remove($box.Document.Blocks.FirstBlock)
        }
        $box.ScrollToEnd()
    } catch { }
    Write-UiLog ("[" + $Level + "] " + $Text)
}

# ---------------------------------------------------------------- dispatcher pump
function Pump {
    try {
        $d = [System.Windows.Threading.Dispatcher]::CurrentDispatcher
        if ($d.CheckAccess()) {
            $null = $d.Invoke([System.Windows.Threading.DispatcherPriority]::Background, [System.Action] { })
        }
    } catch { }
}

# ---------------------------------------------------------------- small helpers
function Quote-Arg([string]$a) {
    if ($null -eq $a) { return '""' }
    if ($a -notmatch '[\s"]') { return $a }
    $b = $a -replace '(\\*)"', '$1$1\"'
    $b = $b -replace '(\\+)$', '$1$1'
    return '"' + $b + '"'
}

function Format-Bytes([double]$n) {
    if ($n -lt 1024) { return ('{0:N0} B' -f $n) }
    $u = @('KB','MB','GB','TB')
    $i = -1
    do { $n /= 1024; $i++ } while ($n -ge 1024 -and $i -lt 3)
    return [string]::Format('{0:N1} {1}', $n, $u[$i])
}

function Test-PortFree([int]$Port) {
    try {
        $l = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
        $l.Start(); $l.Stop()
        return $true
    } catch { return $false }
}

function Set-Chip([string]$Text, [string]$Color) {
    (C 'TxtChip').Text = $Text
    if ($script:Brushes.ContainsKey($Color)) {
        (C 'ChipDot').Fill = $script:Brushes[$Color]
    }
}

function New-Image([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.UriSource = New-Object System.Uri($Path)
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.EndInit()
        $bmp.Freeze()
        return $bmp
    } catch { return $null }
}

function Open-Url([string]$Url) {
    try { Start-Process $Url | Out-Null; return $true } catch { return $false }
}

# ---------------------------------------------------------------- theme
function Get-ThemeFile([string]$Name) {
    if ($Name -eq 'light') { return (Join-Path $script:UiDir 'theme-light.xaml') }
    return (Join-Path $script:UiDir 'theme.xaml')
}

function Load-ResourceDict([string]$Path) {
    $stream = [System.IO.File]::OpenRead($Path)
    try {
        $pc = New-Object System.Windows.Markup.ParserContext
        $pc.BaseUri = New-Object System.Uri(([System.IO.Path]::GetFullPath($script:UiDir + [System.IO.Path]::DirectorySeparatorChar)))
        return [System.Windows.Markup.XamlReader]::Load($stream, $pc)
    } finally { $stream.Close() }
}

function Get-SavedTheme {
    try {
        if (Test-Path -LiteralPath $script:SettingsFile) {
            $raw = [System.IO.File]::ReadAllText($script:SettingsFile)
            if ($raw -match '"theme"\s*:\s*"([a-z]+)"') { return $Matches[1] }
        }
    } catch { }
    return 'dark'
}

function Save-Theme([string]$Name) {
    try {
        $dir = Split-Path -Parent $script:SettingsFile
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $json = '{"theme":"' + $Name + '","savedAt":"' + (Get-Date -Format 'yyyy-MM-ddTHH:mm:ss') + '"}'
        [System.IO.File]::WriteAllText($script:SettingsFile, $json, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Apply-Theme([string]$Name) {
    if ($Name -ne 'light') { $Name = 'dark' }
    $file = Get-ThemeFile $Name
    if (-not (Test-Path -LiteralPath $file)) { $Name = 'dark'; $file = Get-ThemeFile 'dark' }
    $dict = Load-ResourceDict $file
    $merged = $script:Win.Resources.MergedDictionaries
    if ($merged.Count -gt 0) { $merged[0] = $dict } else { $merged.Add($dict) | Out-Null }
    $script:ThemeName = $Name
    $tip = T 'theme.toLight' 'Switch to light'
    $moon = 'Visible'
    $sun = 'Collapsed'
    if ($Name -eq 'light') {
        $tip = T 'theme.toDark' 'Switch to dark'
        $moon = 'Collapsed'
        $sun = 'Visible'
    }
    (C 'BtnTheme').ToolTip = $tip
    (C 'IcoMoon').Visibility = $moon
    (C 'IcoSun').Visibility = $sun
    # hand-drawn line art: readable, but clearly behind the copy
    $heroOpacity = 0.45
    if ($Name -eq 'light') { $heroOpacity = 0.42 }
    $hero = C 'HeroArt'
    if ($hero) { $hero.Opacity = $heroOpacity }
}

function Toggle-Theme {
    $next = 'light'
    if ($script:ThemeName -eq 'light') { $next = 'dark' }
    Apply-Theme $next
    Save-Theme $script:ThemeName
    Write-UiLog ('theme ' + $script:ThemeName)
}

# ---------------------------------------------------------------- adb
function Resolve-Adb {
    if ($script:Adb) { return $script:Adb }
    $candidates = New-Object System.Collections.ArrayList
    if ($AdbPath) { [void]$candidates.Add($AdbPath) }
    [void]$candidates.Add((Join-Path $script:DeployDir 'adb\adb.exe'))
    [void]$candidates.Add((Join-Path $script:DeployDir 'platform-tools\adb.exe'))
    if ($env:ANDROID_HOME) { [void]$candidates.Add((Join-Path $env:ANDROID_HOME 'platform-tools\adb.exe')) }
    if ($env:ANDROID_SDK_ROOT) { [void]$candidates.Add((Join-Path $env:ANDROID_SDK_ROOT 'platform-tools\adb.exe')) }
    [void]$candidates.Add((Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'))
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { [void]$candidates.Add($cmd.Source) }
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) { $script:Adb = $c; return $c }
    }
    $script:Adb = ''
    return ''
}

function Adb-Run {
    param([string[]]$Args, [switch]$Raw)
    if (-not $script:Adb) { return '' }
    $all = @($Args)
    if ($script:SerialSel) { $all = @('-s', $script:SerialSel) + $all }
    try {
        $out = & $script:Adb @all 2>&1
        if ($Raw) { return $out }
        return (($out | Out-String) -replace "`r", '')
    } catch { return '' }
}

function Adb-Shell([string]$Cmd) { return (Adb-Run @('shell', $Cmd)) }

# ---------------------------------------------------------------- navigation
$script:PageKeys = @('device','deploy','manage','android','woa','tools','log','about')
$script:PageMap = @{
    device  = 'PageDevice';  deploy = 'PageDeploy'; manage = 'PageManage'; android = 'PageAndroid'
    woa     = 'PageWoa';     tools  = 'PageTools';  log    = 'PageLog';   about   = 'PageAbout'
}
$script:NavMap = @{
    device = 'NavDevice'; deploy = 'NavDeploy'; manage = 'NavManage'; android = 'NavAndroid'
    woa = 'NavWoa'; tools = 'NavTools'; log = 'NavLog'; about = 'NavAbout'
}

function Show-Page([string]$Key) {
    foreach ($k in $script:PageKeys) {
        $page = C $script:PageMap[$k]
        if ($k -eq $Key) { $page.Visibility = 'Visible' } else { $page.Visibility = 'Collapsed' }
    }
    # keep the sidebar in sync when a page is opened from code (buttons, smoke shots)
    $navKey = $script:NavMap[$Key]
    if ($navKey) {
        $navBtn = C $navKey
        if (-not $navBtn.IsChecked) {
            $script:NavSyncing = $true
            $navBtn.IsChecked = $true
            $script:NavSyncing = $false
        }
    }
    (C 'TxtPageTitle').Text = (T ("nav.$Key.title") $Key)
    (C 'TxtPageCrumb').Text = (T ("nav.$Key.crumb") '')
    if ($Key -eq 'log') { Refresh-LogList }
    if ($Key -eq 'manage') { Update-WebUi }
    Pump
}

foreach ($k in $script:PageKeys) {
    $navBtn = C $script:NavMap[$k]
    $keyCopy = $k
    $navBtn.Add_Checked({ if ($script:NavSyncing) { return }; Show-Page $keyCopy }.GetNewClosure())
}

# ---------------------------------------------------------------- window chrome
(C 'BtnClose').Add_Click({
    try {
        if ($script:WebJob) { Stop-Job $script:WebJob -ErrorAction SilentlyContinue; Remove-Job $script:WebJob -Force -ErrorAction SilentlyContinue }
    } catch { }
    $script:Win.Close()
})
(C 'BtnTheme').Add_Click({ Toggle-Theme })
(C 'BtnMin').Add_Click({ $script:Win.WindowState = 'Minimized' })
(C 'BtnMax').Add_Click({
    if ($script:Win.WindowState -eq 'Maximized') { $script:Win.WindowState = 'Normal' }
    else { $script:Win.WindowState = 'Maximized' }
})
(C 'TitleBar').Add_MouseLeftButtonDown({
    param($s, $e)
    if ($e.ClickCount -eq 2) {
        if ($script:Win.WindowState -eq 'Maximized') { $script:Win.WindowState = 'Normal' }
        else { $script:Win.WindowState = 'Maximized' }
        return
    }
    try { $script:Win.DragMove() } catch { }
})

# ---------------------------------------------------------------- device page
function Set-DeviceOffline([string]$Reason) {
    $script:DevReady = $false
    $script:SerialSel = ''
    (C 'DevBadge').Text = (T 'dev.none' 'NONE')
    (C 'DevBadge').Foreground = $script:Brushes['warn']
    (C 'DevModel').Text = (T 'dev.waiting' 'WAITING')
    (C 'DevSub').Text = (T 'dev.hint.none' '')
    (C 'DevSerial').Text = (T 'dev.unknown' '-')
    (C 'DevAndroid').Text = (T 'dev.unknown' '-')
    (C 'DevInstalled').Text = (T 'dev.notInstalled' 'N/A')
    (C 'DevService').Text = (T 'dev.unknown' '-')
    (C 'KpiSpace').Text = (T 'dev.noSpace' '-')
    (C 'SideDot').Fill = $script:Brushes['dim']
    (C 'SideStatus').Text = (T 'side.none' 'no device')
    Set-Chip (T 'chip.none' 'no device') 'dim'
    if ($Reason) { Write-UiLog ('device offline: ' + $Reason) }
    if (-not $script:Adb) {
        (C 'SideStatus').Text = (T 'side.adbMissing' 'adb missing')
        Set-Chip (T 'chip.err' 'error') 'warn'
    }
    (C 'BtnGoDeploy').IsEnabled = $false
    (C 'BtnGoManage').IsEnabled = $false
    (C 'BtnDeploy').IsEnabled = $false
    (C 'BtnPreflight').IsEnabled = $false
    (C 'BtnRollback').IsEnabled = $false
    (C 'BtnUninstall').IsEnabled = $false
    (C 'BtnQuickRollback').IsEnabled = $false
    (C 'BtnDevPanelOpen').IsEnabled = $false
    Pump
}

function Refresh-Device {
    $adb = Resolve-Adb
    (C 'TxtAdbPath').Text = if ($adb) { $adb } else { '(not found)' }
    (C 'TxtRepoPath').Text = $script:RepoRoot
    (C 'TxtSideVersion').Text = (T 'app.version' 'dev')

    if (-not $adb) {
        Set-DeviceOffline 'adb-not-found'
        Add-Line (T 'err.adb' 'adb not found') 'err'
        return
    }

    $raw = ''
    try { $raw = (& $adb devices -l 2>&1 | Out-String) } catch { $raw = '' }
    $serials = @()
    foreach ($line in ($raw -split "`n")) {
        $l = $line.Trim()
        if (-not $l) { continue }
        if ($l -match '^List of devices') { continue }
        if ($l -match '^(?<sn>\S+)\s+device\b') { $serials += $Matches['sn'] }
    }

    if ($serials.Count -eq 0) {
        Set-DeviceOffline 'no-device'
        return
    }
    if ($serials.Count -gt 1 -and -not $script:SerialSel) {
        Set-DeviceOffline 'multiple-devices'
        Add-Line (T 'err.multi' 'multiple devices') 'warn'
        return
    }
    $script:SerialSel = if ($serials.Count -eq 1) { $serials[0] } else { $script:SerialSel }

    $model = (Adb-Shell 'getprop ro.product.model').Trim()
    $android = (Adb-Shell 'getprop ro.build.version.release').Trim()
    $sn = (Adb-Shell 'getprop ro.serialno').Trim()
    if (-not $sn) { $sn = $script:SerialSel }

    $script:DevReady = $true
    (C 'DevBadge').Text = (T 'dev.connected' 'CONNECTED')
    (C 'DevBadge').Foreground = $script:Brushes['ok']
    (C 'DevModel').Text = if ($model) { $model } else { 'DJI Osmo Action' }
    (C 'DevSub').Text = (T 'dev.hint.ready' '')
    (C 'DevSerial').Text = if ($sn) { $sn } else { (T 'dev.unknown' '-') }
    (C 'DevAndroid').Text = if ($android) { $android } else { (T 'dev.unknown' '-') }

    # installed version + service state
    $ver = (Adb-Shell 'cat /blackbox/okamibox/state/version 2>/dev/null').Trim()
    if (-not $ver) { $ver = (Adb-Shell 'cat /blackbox/okamibox/VERSION 2>/dev/null').Trim() }
    (C 'DevInstalled').Text = if ($ver) { $ver } else { (T 'dev.notInstalled' 'not installed') }

    $svc = (Adb-Shell 'systemctl is-active okamibox.service 2>/dev/null').Trim()
    if ($svc -eq 'active') {
        (C 'DevService').Text = (T 'dev.svc.up' 'active')
        (C 'DevService').Foreground = $script:Brushes['ok']
    } elseif ($svc) {
        (C 'DevService').Text = $svc
        (C 'DevService').Foreground = $script:Brushes['warn']
    } else {
        (C 'DevService').Text = (T 'dev.svc.down' 'inactive')
        (C 'DevService').Foreground = $script:Brushes['dim']
    }

    # free space on the install root
    $df = Adb-Shell "df -k /blackbox 2>/dev/null | tail -n 1"
    if ($df -match '\s(?<avail>\d+)\s+\d+%\s') {
        $availKb = [double]$Matches['avail']
        (C 'KpiSpace').Text = (Format-Bytes ($availKb * 1024))
        (C 'KpiSpaceSub').Text = '/blackbox'
    } else {
        (C 'KpiSpace').Text = (T 'dev.noSpace' '-')
    }

    (C 'SideDot').Fill = $script:Brushes['ok']
    (C 'SideStatus').Text = (T 'side.ok' 'connected')
    Set-Chip (T 'chip.ok' 'connected') 'ok'

    (C 'BtnGoDeploy').IsEnabled = $true
    (C 'BtnGoManage').IsEnabled = $true
    (C 'BtnDeploy').IsEnabled = -not $script:Deploying
    (C 'BtnPreflight').IsEnabled = -not $script:Deploying
    (C 'BtnUninstall').IsEnabled = -not $script:Deploying
    (C 'BtnRollback').IsEnabled = (-not $script:Deploying) -and (Test-Path -LiteralPath $script:RollbackPs1)
    (C 'BtnQuickRollback').IsEnabled = (C 'BtnRollback').IsEnabled
    Pump
}

# ---------------------------------------------------------------- manifest summary
function Load-ManifestSummary {
    if (-not (Test-Path -LiteralPath $script:ManifestPath)) { return }
    try {
        $m = Get-Content -LiteralPath $script:ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $files = @()
        if ($m.PSObject.Properties['files']) { $files = @($m.files) }
        $total = 0
        $missing = 0
        foreach ($f in $files) {
            if ($null -ne $f.size) { $total += [double]$f.size; continue }
            # manifest usually omits size; measure the real artefact instead of
            # printing a fake "0 B".
            if (-not $f.src) { $missing++; continue }
            try {
                $srcPath = Join-Path $script:RepoRoot ([string]$f.src -replace '/', '\')
                if (Test-Path -LiteralPath $srcPath) { $total += (Get-Item -LiteralPath $srcPath).Length }
                else { $missing++ }
            } catch { $missing++ }
        }
        (C 'KpiFiles').Text = [string]$files.Count
        if ($total -gt 0) { (C 'KpiSize').Text = (Format-Bytes $total) } else { (C 'KpiSize').Text = (T 'dev.none' '-') }
        (C 'KpiFilesSub').Text = $(if ($missing -gt 0) { (T 'kpi.files.missing' 'some artefacts not built') } else { (T 'kpi.files.sub' 'required + optional') })
        $bt = ''
        $buildIdFile = Join-Path $script:RepoRoot 'build\BUILD_ID'
        if (Test-Path -LiteralPath $buildIdFile) {
            $bt = (Get-Content -LiteralPath $buildIdFile -TotalCount 1 -Encoding UTF8).Trim()
        }
        if ($bt) { (C 'KpiBuild').Text = $bt; (C 'AboutBuild').Text = $bt }
        else { (C 'KpiBuild').Text = (T 'app.version' 'dev') }

        # payload availability for the future targets
        $kinds = @()
        if ($m.PSObject.Properties['payloads']) { foreach ($p in @($m.payloads)) { if ($p.kind) { $kinds += $p.kind } } }
        if ($kinds -contains 'android') {
            (C 'BtnAndroidDeploy').IsEnabled = $true
            (C 'AndroidStatus').Text = (T 'android.payload' 'payload found')
        }
        if ($kinds -contains 'woa') {
            (C 'BtnWoaDeploy').IsEnabled = $true
            (C 'WoaStatus').Text = (T 'woa.payload' 'payload found')
        }
        (C 'AboutManifest').Text = $script:ManifestPath
        (C 'AboutRepo').Text = $script:RepoRoot
        (C 'AboutVer').Text = (T 'app.version' 'dev')
        (C 'AboutChannel').Text = (T 'about.channel' 'dev')
    } catch {
        Write-UiLog ('manifest-summary-fail: ' + $_.Exception.Message)
    }
}

# ---------------------------------------------------------------- process runner
function Invoke-OkProcess {
    param(
        [string]$FilePath,
        [string[]]$ArgList,
        [string]$Label = 'run'
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = (($ArgList | ForEach-Object { Quote-Arg $_ }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $script:RepoRoot
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    Add-Line ('$ ' + [System.IO.Path]::GetFileName($FilePath) + ' ' + $psi.Arguments) 'dim'
    try { [void]$proc.Start() } catch {
        Add-Line ('spawn failed: ' + $_.Exception.Message) 'err'
        return -1
    }
    $script:ActiveProc = $proc

    $errTask = $proc.StandardError.ReadToEndAsync()
    while (-not $proc.StandardOutput.EndOfStream) {
        $line = $proc.StandardOutput.ReadLine()
        if ($null -ne $line) { Receive-Line $line }
        $script:PumpCounter++
        if (($script:PumpCounter % 4) -eq 0) { Pump }
    }
    $proc.WaitForExit()
    $errText = ''
    try { $errText = $errTask.Result } catch { }
    if ($errText) {
        foreach ($el in ($errText -split "`r?`n")) {
            if ($el.Trim()) { Receive-Line $el }
        }
    }
    $script:ActiveProc = $null
    Pump
    return $proc.ExitCode
}

function Receive-Line([string]$Line) {
    if ([string]::IsNullOrWhiteSpace($Line)) { return }

    # structured progress emitted by common.ps1 / install.ps1
    if ($Line -match '^OK-PROGRESS\s+step=(?<s>\S+)\s+index=(?<i>\d+)\s+total=(?<t>\d+)') {
        $idx = [int]$Matches['i']; $tot = [int]$Matches['t']
        Update-Progress $Matches['s'] $idx $tot
        return
    }
    if ($Line -match '^STEP\s+\((?<i>\d+)/(?<t>\d+)\)\s+(?<s>\S+)') {
        Update-Progress $Matches['s'] ([int]$Matches['i']) ([int]$Matches['t'])
        Add-Line $Line 'step'
        return
    }

    # standard log line: [HH:mm:ss][LEVEL][step] message
    $m = [regex]::Match($Line, '^\[(?<t>\d\d:\d\d:\d\d)\]\[(?<l>[A-Za-z]+)\s*\]\[(?<s>[^\]]+)\]\s?(?<msg>.*)$')
    if ($m.Success) {
        $lvl = $m.Groups['l'].Value.ToLowerInvariant()
        $map = @{ 'error' = 'err'; 'warn' = 'warn'; 'warning' = 'warn'; 'ok' = 'ok'; 'debug' = 'dim'; 'info' = 'info'; 'verbose' = 'dim' }
        $color = 'info'
        if ($map.ContainsKey($lvl)) { $color = $map[$lvl] }
        $stepName = $m.Groups['s'].Value
        $msg = $m.Groups['msg'].Value
        Add-Line ('[' + $stepName + '] ' + $msg) $color
        return
    }

    if ($Line -match '^(?i)(error|fatal|exception|failed)') { Add-Line $Line 'err'; return }
    if ($Line -match '^(?i)(warn)') { Add-Line $Line 'warn'; return }
    Add-Line $Line 'info'
}

function Update-Progress([string]$Step, [int]$Index, [int]$Total) {
    if ($Total -le 0) { return }
    $pct = [Math]::Max(0.0, [Math]::Min(1.0, $Index / $Total))
    $w = (C 'ProgTrack').ActualWidth
    if ($w -le 0) { $w = 720 }
    (C 'ProgFill').Width = [Math]::Round($w * $pct)
    (C 'ProgTitle').Text = ('{0} {1}/{2}' -f $Step, $Index, $Total)
    (C 'ProgSub').Text = (T 'deploy.sub.running' '')
}

function Set-Busy([bool]$On) {
    $script:Deploying = $On
    if ($On) {
        (C 'BtnDeploy').Content = (T 'deploy.btn.running' 'running')
        (C 'ChipDev').Opacity = 1
        Set-Chip (T 'chip.busy' 'busy') 'warn'
    } else {
        (C 'BtnDeploy').Content = (T 'deploy.btn.start' 'Deploy')
        Set-Chip (T 'chip.ok' 'ok') 'ok'
    }
    (C 'BtnDeploy').IsEnabled = (-not $On) -and $script:DevReady
    (C 'BtnPreflight').IsEnabled = (-not $On) -and $script:DevReady
    (C 'BtnQuickPreflight').IsEnabled = -not $On
    (C 'BtnUninstall').IsEnabled = (-not $On) -and $script:DevReady
    (C 'BtnToolsUninstall').IsEnabled = -not $On
    (C 'BtnRefresh').IsEnabled = -not $On
    (C 'BtnRollback').IsEnabled = (-not $On) -and $script:DevReady -and (Test-Path -LiteralPath $script:RollbackPs1)
    (C 'BtnQuickRollback').IsEnabled = (C 'BtnRollback').IsEnabled
    (C 'NavDevice').IsEnabled = -not $On
    (C 'NavManage').IsEnabled = -not $On
    Pump
}

function Finish-Progress([bool]$Ok, [int]$Code) {
    (C 'ProgFill').Width = (C 'ProgTrack').ActualWidth
    if ($Ok) {
        (C 'ProgTitle').Text = (T 'deploy.ok' 'done')
        (C 'ProgSub').Text = (T 'deploy.sub.ok' '')
        (C 'ProgFill').Background = $script:Brushes['ok']
    } else {
        (C 'ProgTitle').Text = (T 'deploy.fail' 'failed')
        (C 'ProgSub').Text = ((T 'deploy.sub.fail' '') + ' (' + (T 'deploy.exit' 'exit') + ' ' + $Code + ')')
        $c = New-Object System.Windows.Media.BrushConverter
        (C 'ProgFill').Background = $c.ConvertFromString('#FF7B72')
    }
}

function Reset-Progress {
    (C 'ProgFill').Width = 0
    (C 'ProgTitle').Text = (T 'deploy.idle' 'idle')
    (C 'ProgSub').Text = (T 'deploy.sub.idle' '')
    try {
        (C 'ProgFill').Background = $script:Win.Resources['GradAmber']
    } catch { }
}

# ---------------------------------------------------------------- deploy actions
function Start-Deploy {
    param([switch]$DryRun, [switch]$Start, [switch]$Rollback, [switch]$Uninstall)

    if ($script:Deploying) { return }
    if (-not $script:DevReady) { Add-Line (T 'err.noDevice' 'no device') 'warn'; return }
    if (-not (Test-Path -LiteralPath $script:InstallPs1)) { Add-Line ('missing ' + $script:InstallPs1) 'err'; return }

    Show-Page 'deploy'
    Set-Busy $true
    Reset-Progress
    (C 'ChipDev').Opacity = 1

    $base = @('-NoProfile', '-ExecutionPolicy', 'Bypass')
    $runArgs = @()
    $label = 'install'

    if ($Uninstall) {
        $runArgs = $base + @('-File', $script:UninstallPs1, '-AdbPath', $script:Adb,
            '-Serial', $script:SerialSel, '-Manifest', $script:ManifestPath, '-Yes')
        $label = 'uninstall'
    } elseif ($Rollback) {
        if (-not (Test-Path -LiteralPath $script:RollbackPs1)) { Add-Line 'rollback.ps1 missing' 'err'; Set-Busy $false; return }
        $runArgs = $base + @('-File', $script:RollbackPs1, '-AdbPath', $script:Adb,
            '-Serial', $script:SerialSel, '-Manifest', $script:ManifestPath)
        $label = 'rollback'
    } else {
        $runArgs = $base + @('-File', $script:InstallPs1, '-AdbPath', $script:Adb,
            '-Serial', $script:SerialSel, '-Manifest', $script:ManifestPath)
        if ($DryRun) { $runArgs += '-DryRun' }
        if ($Start -and -not $DryRun) { $runArgs += '-Start' }
    }

    Add-Line ('=== ' + $label + ' ===') 'step'
    Write-UiLog ('RUN ' + $label + ' ' + ($runArgs -join ' '))
    $code = Invoke-OkProcess -FilePath $script:PsExe -ArgList $runArgs -Label $label

    $ok = ($code -eq 0)
    Finish-Progress $ok $code
    Add-Line (('=== {0} {1} ({2}) ===') -f $label, $(if ($ok) { 'OK' } else { 'FAILED' }), $code) $(if ($ok) { 'ok' } else { 'err' })
    Set-Busy $false
    Refresh-Device
}

# ---------------------------------------------------------------- web console
function Get-LanIp {
    # best-effort first non-loopback IPv4 of the machine, for the LAN mode URL.
    try {
        $cands = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                 Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.InterfaceAlias -notmatch 'Loopback|vEthernet' }
        if ($cands) {
            # 'Wi-Fi' wins, then the localized Ethernet alias (\u4ee5\u592a\u7f51).
            $pick = @($cands) | Sort-Object -Property @{ Expression = { if ($_.InterfaceAlias -match 'Wi-?Fi|\u4ee5\u592a\u7f51|Ethernet') { 0 } else { 1 } } } |
                    Select-Object -First 1
            return [string]$pick.IPAddress
        }
    } catch { }
    return '127.0.0.1'
}

function Update-WebUi {
    $running = $false
    if ($script:WebJob) {
        try { $running = ($script:WebJob.State -eq 'Running') } catch { $running = $false }
    }
    if ($running) {
        (C 'WebDot').Fill = $script:Brushes['ok']
        (C 'WebState').Text = (T 'manage.running' 'running')
        if (-not $script:WebUrl) { $script:WebUrl = ('http://127.0.0.1:' + $script:WebPort + '/') }
        (C 'WebUrl').Text = $script:WebUrl
        (C 'WebHint').Text = $(if ((C 'ChkLan').IsChecked -eq $true) { (T 'web.hint.lan' 'lan mode') } else { (T 'web.hint.local' 'local only') })
        (C 'BtnWebStart').IsEnabled = $false
        (C 'BtnWebStop').IsEnabled = $true
        (C 'BtnWebOpen').IsEnabled = $true
        (C 'BtnWebCopy').IsEnabled = $true
        (C 'WebPort').IsEnabled = $false
        (C 'ChkLan').IsEnabled = $false
    } else {
        (C 'WebDot').Fill = $script:Brushes['dim']
        (C 'WebState').Text = (T 'manage.stopped' 'stopped')
        (C 'WebUrl').Text = (T 'manage.url' '-')
        (C 'WebHint').Text = (T 'web.hint.local' 'local only')
        (C 'BtnWebStart').IsEnabled = $true
        (C 'BtnWebStop').IsEnabled = $false
        (C 'BtnWebOpen').IsEnabled = $false
        (C 'BtnWebCopy').IsEnabled = $false
        (C 'WebPort').IsEnabled = $true
        (C 'ChkLan').IsEnabled = $true
        $script:WebUrl = ''
    }
}

function Start-Web {
    $portText = (C 'WebPort').Text.Trim()
    $port = 0
    if (-not [int]::TryParse($portText, [ref]$port) -or $port -lt 1024 -or $port -gt 65535) {
        (C 'WebHint').Text = (T 'manage.port.bad' 'bad port')
        return
    }
    if (-not (Test-PortFree $port)) {
        (C 'WebHint').Text = (T 'err.port' 'port busy')
        return
    }
    $adb = Resolve-Adb
    if (-not $adb) { (C 'WebHint').Text = (T 'err.adb' 'adb missing'); return }
    if (-not $script:SerialSel) { (C 'WebHint').Text = (T 'err.noDevice' 'no device'); return }

    (C 'WebHint').Text = (T 'manage.starting' 'starting')
    $lan = ((C 'ChkLan').IsChecked -eq $true)
    $bind = $(if ($lan) { '0.0.0.0' } else { '127.0.0.1' })
    $job = Start-Job -FilePath $script:HttpServerPs1 -ArgumentList @($port, $adb, $script:SerialSel, $script:WebRoot, $script:WebLogFile, $bind)
    $script:WebJob = $job
    $script:WebPort = $port
    $script:WebUrl = ('http://' + $(if ($lan) { Get-LanIp } else { '127.0.0.1' }) + ':' + $port + '/')
    Start-Sleep -Milliseconds 900
    $state = ''
    try { $state = $job.State } catch { }
    if ($state -eq 'Running') {
        Add-Line (('web console started on ' + $bind + ':' + $port + ' over adb')) 'ok'
    } else {
        $msg = ''
        try {
            $out = Receive-Job -Job $job -ErrorAction SilentlyContinue | Out-String
            $msg = $out.Trim()
        } catch { }
        (C 'WebHint').Text = ((T 'manage.job.fail' 'job failed') + ' ' + $msg)
        Add-Line ('web console failed: ' + $msg) 'err'
        try { Remove-Job $job -Force } catch { }
        $script:WebJob = $null
        $script:WebPort = 0
    }
    Update-WebUi
}

function Stop-Web {
    if ($script:WebJob) {
        try { Stop-Job $script:WebJob -ErrorAction SilentlyContinue } catch { }
        try { Remove-Job $script:WebJob -Force -ErrorAction SilentlyContinue } catch { }
    }
    $script:WebJob = $null
    $script:WebPort = 0
    Add-Line 'web console stopped' 'dim'
    Update-WebUi
}

# ---------------------------------------------------------------- dashbox bridge
function Test-DevPanel {
    $script:PumpCounter++
    if (-not $script:DevReady) {
        (C 'DevPanelDot').Fill = $script:Brushes['dim']
        (C 'DevPanelState').Text = (T 'manage.panel.none' 'n/a')
        (C 'BtnDevPanelOpen').IsEnabled = $false
        return
    }
    $procs = Adb-Shell "ps -A -o ARGS 2>/dev/null | grep -i -e dashbox -e dashboard | grep -v grep"
    $found = -not [string]::IsNullOrWhiteSpace($procs)
    if ($found) {
        (C 'DevPanelDot').Fill = $script:Brushes['ok']
        (C 'DevPanelState').Text = (T 'manage.panel.found' 'found')
        (C 'BtnDevPanelOpen').IsEnabled = $true
    } else {
        (C 'DevPanelDot').Fill = $script:Brushes['dim']
        (C 'DevPanelState').Text = (T 'manage.panel.none' 'none')
        (C 'BtnDevPanelOpen').IsEnabled = $false
    }
}

function Open-DevPanel {
    if (-not $script:DevReady) { return }
    $r = Adb-Run @('forward', 'tcp:18080', 'tcp:8080')
    if ($r -match 'error|failed') {
        (C 'WebHint').Text = (T 'manage.panel.wrong' 'forward failed')
        Add-Line $r 'err'
        return
    }
    Add-Line 'adb forward tcp:18080 -> device 8080' 'ok'
    $null = Open-Url 'http://127.0.0.1:18080/'
}

# ---------------------------------------------------------------- maintenance
function Read-DeviceStatus {
    $script:PumpCounter++
    $lines = @()
    if (-not $script:DevReady) { Add-Line (T 'tools.noDevice' 'no device') 'warn' 'tool'; return }
    $lines += '--- systemctl ---'
    $lines += (Adb-Shell 'systemctl is-active okamibox.service okamibox-watchdog.service 2>&1')
    $lines += '--- uptime ---'
    $lines += (Adb-Shell 'systemctl show okamibox.service -p ActiveEnterTimestamp -p ExecMainStatus 2>&1')
    $lines += '--- disk ---'
    $lines += (Adb-Shell 'df -h /blackbox 2>&1')
    foreach ($l in ($lines -join "`n" -split "`n")) { if ($l.Trim()) { Add-Line $l 'info' 'tool' } }
}

function Invoke-DeviceService([string]$Verb) {
    if (-not $script:DevReady) { Add-Line (T 'tools.noDevice' 'no device') 'warn' 'tool'; return }
    if ($Verb -eq 'restart') {
        $out = Adb-Shell 'systemctl restart okamibox.service; systemctl is-active okamibox.service'
    } elseif ($Verb -eq 'status') {
        $out = Adb-Shell 'systemctl is-active okamibox.service; echo ---; systemctl status okamibox.service --no-pager 2>&1 | head -n 12'
    } else {
        $out = Adb-Shell ("systemctl " + $Verb + " okamibox.service; sleep 1; systemctl is-active okamibox.service")
    }
    foreach ($l in ($out -split "`n")) { if ($l.Trim()) { Add-Line $l 'info' 'tool' } }
    Add-Line ('[' + $Verb + '] ' + (T 'tools.done' 'done')) 'ok' 'tool'
}

# ---------------------------------------------------------------- log page
function Refresh-LogList {
    $files = @()
    try {
        $files = @(Get-ChildItem -LiteralPath $script:LogRoot -Filter '*.log' -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 200)
    } catch { }
    (C 'LogDirText').Text = $script:LogRoot
    (C 'LogFiles').ItemsSource = $files
    (C 'LogFiles').DisplayMemberPath = 'Name'
    if ($files.Count -eq 0) {
        (C 'LogView').Document.Blocks.Clear()
        $p = New-Object System.Windows.Documents.Paragraph
        $p.Inlines.Add((New-Object System.Windows.Documents.Run((T 'log.empty' 'no logs'))))
        (C 'LogView').Document.Blocks.Add($p)
        (C 'LogPlaceholder').Visibility = 'Collapsed'
    } else {
        (C 'LogPlaceholder').Visibility = 'Visible'
    }
}

function Show-LogFile($File) {
    if ($null -eq $File) { return }
    (C 'LogPlaceholder').Visibility = 'Collapsed'
    (C 'LogView').Document.Blocks.Clear()
    try {
        $text = Get-Content -LiteralPath $File.FullName -Raw -Encoding UTF8
        $para = New-Object System.Windows.Documents.Paragraph
        $para.Margin = New-Object System.Windows.Thickness(0)
        $run = New-Object System.Windows.Documents.Run($text)
        $run.FontFamily = New-Object System.Windows.Media.FontFamily('Consolas')
        $run.FontSize = 11.5
        $run.Foreground = [System.Windows.Media.Brushes]::LightSteelBlue
        $para.Inlines.Add($run)
        (C 'LogView').Document.Blocks.Add($para)
        (C 'LogView').ScrollToHome()
    } catch { }
}

# ---------------------------------------------------------------- wiring
(C 'BtnRefresh').Add_Click({ Refresh-Device })

# 云端更新检查（2026-12-04）：只读清单做比对，不下载、不安装。
# 为什么不在 GUI 里直接下载：下载 + 校验 + 解压由 tools\install.ps1 -PayloadUrl 负责，
# GUI 只负责"告诉你有没有新版"，避免两套下载逻辑各写一遍。
(C 'BtnCheckUpdate').Add_Click({
    $el = (C 'AboutCloud')
    $el.Text = '正在检查云端…'
    $script:Win.Dispatcher.Invoke([action] { }, 'Background') | Out-Null
    $check = Join-Path $script:RepoRoot 'tools\update-check.ps1'
    if (-not (Test-Path -LiteralPath $check)) {
        $el.Text = '没找到 tools\update-check.ps1（仓库不完整？）'
    } else {
        try {
            $raw = & (Get-OkPowerShellHost) -NoProfile -ExecutionPolicy Bypass -File $check -Json 2>&1 | Out-String
            $o = $raw | ConvertFrom-Json
            if (-not $o.ok) {
                $el.Text = '云端不可达：' + $o.error
            } else {
                switch ($o.status) {
                    'same'        { $el.Text = ('已是最新（{0}）' -f $o.remote) }
                    'newer'       { $el.Text = ('有新版：{0}（本地 {1}）{2}{2}{3}' -f $o.remote, $o.local, [Environment]::NewLine, $o.url) }
                    'local-newer' { $el.Text = ('本地比云端新：{0} > {1}（要发布就跑 tools\publish.ps1）' -f $o.local, $o.remote) }
                    default       { $el.Text = ('无法比较：本地 {0} / 云端 {1}' -f $o.local, $o.remote) }
                }
            }
        } catch {
            $el.Text = '检查失败：' + $_.Exception.Message
        }
    }
})

(C 'BtnQuickPreflight').Add_Click({ Start-Deploy -DryRun })
(C 'BtnQuickRollback').Add_Click({ Start-Deploy -Rollback })
(C 'BtnPreflight').Add_Click({ Start-Deploy -DryRun })
(C 'BtnDeploy').Add_Click({ Start-Deploy -Start:((C 'ChkStart').IsChecked -eq $true) })
(C 'BtnRollback').Add_Click({ Start-Deploy -Rollback })
(C 'BtnUninstall').Add_Click({
    $r = [System.Windows.MessageBox]::Show((T 'deploy.confirm.uninstall' 'uninstall?'), 'OkamiBox',
        [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Warning)
    if ($r -eq 'Yes') { Start-Deploy -Uninstall }
})
(C 'BtnToolsUninstall').Add_Click({
    $r = [System.Windows.MessageBox]::Show((T 'deploy.confirm.uninstall' 'uninstall?'), 'OkamiBox',
        [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Warning)
    if ($r -eq 'Yes') { Start-Deploy -Uninstall }
})
(C 'BtnGoDeploy').Add_Click({ Show-Page 'deploy' })
(C 'BtnGoManage').Add_Click({ Show-Page 'manage' })
(C 'BtnClearLog').Add_Click({ (C 'LogBox').Document.Blocks.Clear() })
(C 'BtnClearToolOut').Add_Click({ (C 'ToolOut').Document.Blocks.Clear() })
(C 'BtnOpenLogDir').Add_Click({ Start-Process explorer.exe $script:LogRoot })
(C 'BtnLogOpen').Add_Click({ Start-Process explorer.exe $script:LogRoot })
(C 'BtnLogRefresh').Add_Click({ Refresh-LogList })
(C 'BtnLogSave').Add_Click({
    try {
        $cur = (C 'LogFiles').SelectedItem
        if ($cur) {
            $body = (Get-Content -LiteralPath $cur.FullName -Raw -Encoding UTF8)
            [System.Windows.Clipboard]::SetText($body)
            Add-Line ((T 'log.saved' 'copied') + ' ' + $cur.Name) 'ok'
        }
    } catch { }
})
(C 'LogFiles').Add_SelectionChanged({ Show-LogFile (C 'LogFiles').SelectedItem })

(C 'BtnWebStart').Add_Click({ Start-Web })
(C 'BtnWebStop').Add_Click({ Stop-Web })
(C 'BtnWebOpen').Add_Click({ $u = (C 'WebUrl').Text; if ($u -and $u -ne '-') { $null = Open-Url $u } })
(C 'BtnWebCopy').Add_Click({
    try {
        $u = (C 'WebUrl').Text
        if ($u -and $u -ne '-') { [System.Windows.Clipboard]::SetText($u); Add-Line ('copied ' + $u) 'ok' }
    } catch { }
})
(C 'BtnDevPanelCheck').Add_Click({ Test-DevPanel })
(C 'BtnDevPanelOpen').Add_Click({ Open-DevPanel })

(C 'BtnSvcStart').Add_Click({ Invoke-DeviceService 'start' })
(C 'BtnSvcStop').Add_Click({ Invoke-DeviceService 'stop' })
(C 'BtnSvcRestart').Add_Click({ Invoke-DeviceService 'restart' })
(C 'BtnSvcStatus').Add_Click({ Read-DeviceStatus })
(C 'BtnDisk').Add_Click({
    if (-not $script:DevReady) { Add-Line (T 'tools.noDevice' 'no device') 'warn' 'tool'; return }
    $out = Adb-Shell 'df -h /blackbox /sdcard 2>&1; echo ---; du -sh /blackbox/okamibox 2>&1'
    foreach ($l in ($out -split "`n")) { if ($l.Trim()) { Add-Line $l 'info' 'tool' } }
})
(C 'BtnDevLog').Add_Click({
    if (-not $script:DevReady) { Add-Line (T 'tools.noDevice' 'no device') 'warn' 'tool'; return }
    $out = Adb-Shell 'tail -n 40 /blackbox/okamibox/log/okamibox.log 2>&1'
    foreach ($l in ($out -split "`n")) { if ($l.Trim()) { Add-Line $l 'info' 'tool' } }
})
(C 'BtnCleanLog').Add_Click({
    if (-not $script:DevReady) { Add-Line (T 'tools.noDevice' 'no device') 'warn' 'tool'; return }
    $r = [System.Windows.MessageBox]::Show('truncate device logs?', 'OkamiBox',
        [System.Windows.MessageBoxButton]::YesNo, [System.Windows.MessageBoxImage]::Question)
    if ($r -ne 'Yes') { return }
    $out = Adb-Shell ': > /blackbox/okamibox/log/okamibox.log 2>&1; ls -la /blackbox/okamibox/log 2>&1'
    foreach ($l in ($out -split "`n")) { if ($l.Trim()) { Add-Line $l 'info' 'tool' } }
})

(C 'ChkDry').Add_Checked({
    $dry = (C 'ChkDry').IsChecked -eq $true
    (C 'BtnDeploy').Content = if ($dry) { 'Preflight only' } else { (T 'deploy.btn.start' 'Deploy') }
    (C 'ChkStart').IsEnabled = -not $dry
})

(C 'BtnOpenDocs').Add_Click({
    $d = Join-Path $script:RepoRoot 'docs'
    if (Test-Path -LiteralPath $d) { Start-Process explorer.exe $d }
    else { Add-Line ('docs not found: ' + $d) 'warn' 'tool' }
})
(C 'BtnOpenDeployDir').Add_Click({ Start-Process explorer.exe $script:DeployDir })

# ---------------------------------------------------------------- boot
function Init-Ui {
    (C 'TxtSideVersion').Text = (T 'app.version' 'dev')
    (C 'AboutVer').Text = (T 'app.version' 'dev')
    (C 'AboutChannel').Text = (T 'about.channel' 'dev')
    (C 'AboutManifest').Text = $script:ManifestPath
    (C 'AboutRepo').Text = $script:RepoRoot
    (C 'LogDirText').Text = $script:LogRoot
    (C 'WebHint').Text = (T 'web.hint' 'Loopback only. Closing the window stops the server.')

    Apply-Theme (Get-SavedTheme)

    (C 'DevModel').Text = (T 'dev.waiting' 'detecting')
    (C 'DevSub').Text = (T 'dev.hint.none' '')
    (C 'SideStatus').Text = (T 'side.checking' 'checking')
    Set-Chip (T 'chip.checking' 'checking') 'warn'

    Load-ManifestSummary
    Reset-Progress
    Refresh-LogList
    Show-Page 'device'
    Write-UiLog ('ui start ' + (Get-Date).ToString('s'))
}

$app = $null
try { $app = New-Object System.Windows.Application } catch { $app = [System.Windows.Application]::Current }
if ($null -eq $app) { $app = New-Object System.Windows.Application }
$app.ShutdownMode = 'OnMainWindowClose'

$bootTimer = New-Object System.Windows.Threading.DispatcherTimer
$bootTimer.Interval = [TimeSpan]::FromMilliseconds(260)
$bootTimer.Add_Tick({
    $script:BootTimer.Stop()
    Init-Ui
    Refresh-Device
    Test-DevPanel
})
$script:BootTimer = $bootTimer

(C 'PageDevice').Add_Loaded({
    if ($script:Booted) { return }
    $script:Booted = $true
    $script:BootTimer.Start()
})

$script:Win.Add_Closing({
    try {
        if ($script:ActiveProc -and -not $script:ActiveProc.HasExited) { $script:ActiveProc.Kill() }
    } catch { }
    try {
        if ($script:WebJob) { Stop-Job $script:WebJob -ErrorAction SilentlyContinue }
    } catch { }
    Write-UiLog 'ui stop'
})

if ($SmokeTest -gt 0) {
    # Off-screen so nobody is disturbed; the layout pass still runs and we can
    # grab the fully initialised visual tree before the process exits.
    $script:Win.WindowStartupLocation = 'Manual'
    $script:Win.ShowInTaskbar = $false
    $script:Win.Left = -6000
    $script:Win.Top = -6000

    $smoke = New-Object System.Windows.Threading.DispatcherTimer
    $smoke.Interval = [TimeSpan]::FromMilliseconds($SmokeTest)
    $smoke.Add_Tick({
        $lines = New-Object System.Collections.ArrayList
        try {
            $script:SmokeTimer.Stop()
            $w = [int]$script:Win.ActualWidth
            $h = [int]$script:Win.ActualHeight
            if ($w -le 0) { $w = 1280 }
            if ($h -le 0) { $h = 820 }
            [void]$lines.Add('SMOKE-SIZE ' + $w + 'x' + $h)
            [void]$lines.Add('SMOKE-CONTROLS ' + $script:UI.Count)
            [void]$lines.Add('SMOKE-LOGROOT ' + $script:LogRoot)
            [void]$lines.Add('SMOKE-STRINGS ' + $(if ($null -ne $script:S) { 'loaded' } else { 'missing' }))
            [void]$lines.Add('SMOKE-ADB ' + $(if ($script:AdbExe) { $script:AdbExe } else { 'none' }))

            $order = @('device', 'deploy', 'manage', 'android', 'woa', 'tools', 'log', 'about')
            $idx = 0
            foreach ($key in $order) {
                Show-Page $key
                $script:Win.UpdateLayout()
                $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32))
                $rtb.Render($script:Win.Content)
                $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $shot = Join-Path $env:TEMP ('okamibox-p{0}-{1}.png' -f $idx, $key)
                $f = [System.IO.File]::Create($shot)
                try { $enc.Save($f) } finally { $f.Close() }
                [void]$lines.Add('SMOKE-SHOT ' + $shot)
                $idx++
            }

            Apply-Theme 'light'
            foreach ($key in @('device', 'deploy', 'tools', 'manage')) {
                Show-Page $key
                $script:Win.UpdateLayout()
                $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, ([System.Windows.Media.PixelFormats]::Pbgra32))
                $rtb.Render($script:Win.Content)
                $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
                $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
                $shot = Join-Path $env:TEMP ('okamibox-light-{0}.png' -f $key)
                $f = [System.IO.File]::Create($shot)
                try { $enc.Save($f) } finally { $f.Close() }
                [void]$lines.Add('SMOKE-SHOT ' + $shot)
            }
        } catch {
            [void]$lines.Add('SMOKE-ERR ' + $_.Exception.Message)
            [void]$lines.Add('SMOKE-TRACE ' + $_.ScriptStackTrace)
        } finally {
            try { $script:Win.Close() } catch { }
        }
        $text = ($lines -join "`r`n")
        try { [System.IO.File]::WriteAllText((Join-Path $env:TEMP 'okamibox-smoke.txt'), $text) } catch { }
        try { [Console]::Out.WriteLine($text) } catch { }
    })
    $script:SmokeTimer = $smoke
    $script:Win.Add_Loaded({ $script:SmokeTimer.Start() })
}

[void]$app.Run($script:Win)
