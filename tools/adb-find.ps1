# ============================================================================
#  tools/adb-find.ps1 —— adb 定位的唯一实现（部署器与各诊断脚本共用）
#
#  为什么单独一个文件：以前三个脚本各自写死了开发机上的绝对路径
#      E:\桌面\刷机梦的开始\action5pro\DjiDeployer-...\adb\adb.exe
#      E:\桌面\DSbox\TOOL\bin\adb.exe
#  换盘/换机器之后这些路径全部失效，脚本起来就报"找不到 adb"，而错误信息又不告诉
#  用户该怎么办。现在统一按下面的顺序找，找到第一个就用，全找不到才报错并给出
#  两条可执行的补救路径。
#
#  用法：
#      . "$PSScriptRoot\adb-find.ps1"
#      $adb = Find-OkAdbPath -Explicit $AdbPath -Repo $Repo
#      if (-not $adb) { <打印 Adb-NotFoundHint> ; exit 2 }
# ============================================================================

function Get-OkAdbCandidates {
    param([string]$Explicit = '', [string]$Repo = '')
    $list = New-Object System.Collections.Generic.List[string]

    if ($Explicit) { [void]$list.Add($Explicit) }
    if ($env:OKAMI_ADB) { [void]$list.Add($env:OKAMI_ADB) }

    # 1) 随仓库携带的 platform-tools（clone 下来就能用，不需要额外安装）
    if ($Repo) {
        [void]$list.Add((Join-Path $Repo 'deploy\platform-tools\adb.exe'))
        [void]$list.Add((Join-Path $Repo 'tools\platform-tools\adb.exe'))
    }
    # 2) Android SDK 环境变量
    if ($env:ANDROID_HOME) { [void]$list.Add((Join-Path $env:ANDROID_HOME 'platform-tools\adb.exe')) }
    if ($env:ANDROID_SDK_ROOT) { [void]$list.Add((Join-Path $env:ANDROID_SDK_ROOT 'platform-tools\adb.exe')) }
    # 3) 常见安装位置（SDK 默认装法）
    if ($env:LOCALAPPDATA) {
        [void]$list.Add((Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'))
    }
    [void]$list.Add('C:\platform-tools\adb.exe')
    [void]$list.Add('C:\adb\adb.exe')
    return $list
}

function Find-OkAdbPath {
    <#
      返回 adb 的绝对路径；找不到返回 $null。
      只在真的存在（且是文件）时返回，不做"猜一个路径给你"。
    #>
    param([string]$Explicit = '', [string]$Repo = '')

    foreach ($c in (Get-OkAdbCandidates -Explicit $Explicit -Repo $Repo)) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        # 显式传进来的路径：存在就直接用（允许是包装脚本，不一定叫 adb.exe）
        if (Test-Path -LiteralPath $c -PathType Leaf) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    # 最后才看 PATH：PATH 里的 adb 可能是别的工具链带的旧版本
    $cmd = Get-Command 'adb' -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    return $null
}

function Get-OkAdbNotFoundHint {
    <#
      找不到 adb 时给用户看的两条路（可直接照做），而不是一句"找不到 adb"。
    #>
    param([string]$Repo = '')
    $lines = New-Object System.Collections.Generic.List[string]
    [void]$lines.Add('找不到 adb（Android Debug Bridge）。两种办法任选其一：')
    if ($Repo) {
        [void]$lines.Add(('  ① 把 platform-tools 放到仓库里：{0}\deploy\platform-tools\adb.exe' -f $Repo))
        [void]$lines.Add('     （网盘里的 platform-tools.zip 解压到 deploy\ 下即可，无需装 SDK）')
    } else {
        [void]$lines.Add('  ① 把 platform-tools 解压到 <仓库>\deploy\platform-tools\ 下')
    }
    [void]$lines.Add('  ② 装 Android SDK Platform-Tools 后重开终端，或设置环境变量：')
    [void]$lines.Add('     $env:OKAMI_ADB = "C:\path\to\adb.exe"')
    [void]$lines.Add('  ③ 也可以显式指定：-AdbPath "C:\path\to\adb.exe"')
    return ($lines -join "`n")
}
