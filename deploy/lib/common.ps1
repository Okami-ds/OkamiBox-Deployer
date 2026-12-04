# ============================================================================
# deploy/lib/common.ps1 —— OkamiBox 部署器共享库
# 依赖：Windows PowerShell 5.1（系统自带）。不引入 .NET 8 / NuGet / 外部模块。
#
# 硬规则（docs/00-BRIEF.md §6）：
#   * 任何失败必须 throw，由脚本顶层 catch 统一格式化后非零退出；
#   * 禁止 `exit 0` 出现在流程中间、禁止 `|| true`、禁止空 catch；
#   * 日志必须能回答"谁 / 哪一步 / 期望 / 实际 / 怎么自愈"。
# ============================================================================

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

# native 输出按 UTF-8 解码（adb / 桩脚本都输出 UTF-8）。失败不影响功能。
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }
try { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }

# --- 退出码（部署器自己的契约，与 okamibox 二进制的 CLI 退出码无关） -------------
$script:OkExit = [ordered]@{
    Ok          = 0
    Usage       = 2
    Manifest    = 3
    Preflight   = 4
    Source      = 5
    Transfer    = 6
    Verify      = 7
    Switch      = 8
    SelfCheck   = 9
    Interrupted = 130
}

$script:OkStepName = 'init'
$script:OkStepIndex = 0
$script:OkStepTotal = 0
$script:OkVerbose = $false
$script:OkStartedUtc = [DateTime]::Now

# --- 基础工具 ----------------------------------------------------------------
function Get-OkRepoRoot {
    # common.ps1 位于 <repo>/deploy/lib/common.ps1
    $here = $PSScriptRoot
    if (-not $here) { throw 'Get-OkRepoRoot: $PSScriptRoot 为空（请用 -File 方式运行脚本）' }
    return (Resolve-Path (Join-Path $here '..\..')).Path
}

function Get-OkUtf8NoBom { New-Object System.Text.UTF8Encoding($false) }

function Write-OkTextFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyString()][string]$Text, [switch]$Bom)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = if ($Bom) { New-Object System.Text.UTF8Encoding($true) } else { Get-OkUtf8NoBom }
    [System.IO.File]::WriteAllText($Path, $Text, $enc)
}

function Write-OkLog {
    param(
        [ValidateSet('debug', 'info', 'warn', 'error')][string]$Level = 'info',
        [Parameter(Mandatory)][string]$Message
    )
    if ($Level -eq 'debug' -and -not $script:OkVerbose) { return }
    $stamp = (Get-Date).ToString('HH:mm:ss')
    $step = $script:OkStepName
    $line = '[{0}][{1,-5}][{2}] {3}' -f $stamp, $Level.ToUpperInvariant(), $step, $Message
    switch ($Level) {
        'error' { [Console]::Error.WriteLine($line) }
        'warn' { [Console]::Error.WriteLine($line) }
        default { Write-Host $line }
    }
}

function Set-OkVerbose { param([switch]$On) $script:OkVerbose = [bool]$On }

function Enter-OkStep {
    param([Parameter(Mandatory)][string]$Name, [string]$Detail = '')
    $script:OkStepName = $Name
    $script:OkStepIndex++
    $prefix = if ($script:OkStepTotal -gt 0) { '({0}/{1}) ' -f $script:OkStepIndex, $script:OkStepTotal } else { '' }
    $suffix = if ($Detail) { " — $Detail" } else { '' }
    Write-OkLog info ('STEP ' + $prefix + $Name + $suffix)
}

function Set-OkStepTotal { param([int]$Total) $script:OkStepTotal = $Total }

# --- 失败对象 ----------------------------------------------------------------
function New-OkFailure {
    param(
        [string]$Step = $script:OkStepName,
        [Parameter(Mandatory)][string]$Message,
        [string]$File = '',
        [string]$Expect = '',
        [string]$Actual = '',
        [string]$Remedy = '',
        [int]$ExitCode = 1
    )
    return [pscustomobject]@{
        __okFailure  = $true
        Step         = $Step
        Message      = $Message
        File         = $File
        Expect       = $Expect
        Actual       = $Actual
        Remedy       = $Remedy
        ExitCode     = $ExitCode
    }
}

function Throw-OkFailure {
    param(
        [string]$Step = $script:OkStepName,
        [Parameter(Mandatory)][string]$Message,
        [string]$File = '',
        [string]$Expect = '',
        [string]$Actual = '',
        [string]$Remedy = '',
        [int]$ExitCode = 1
    )
    throw (New-OkFailure -Step $Step -Message $Message -File $File -Expect $Expect -Actual $Actual -Remedy $Remedy -ExitCode $ExitCode)
}

function Fail {
    # 便捷别名：失败并立即传播
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$File = '', [string]$Expect = '', [string]$Actual = '', [string]$Remedy = '',
        [int]$ExitCode = 1, [string]$Step = $script:OkStepName
    )
    Throw-OkFailure -Step $Step -Message $Message -File $File -Expect $Expect -Actual $Actual -Remedy $Remedy -ExitCode $ExitCode
}

function Get-OkFailureFromError {
    param([Parameter(Mandatory)]$ErrorRecord)
    $target = $null
    try { $target = $ErrorRecord.TargetObject } catch { $null = $_ }
    if ($target -and ($target -is [pscustomobject]) -and ($target.PSObject.Properties['__okFailure'])) { return $target }
    $msg = ''
    try { $msg = $ErrorRecord.Exception.Message } catch { $msg = [string]$ErrorRecord }
    return (New-OkFailure -Step $script:OkStepName -Message $msg -ExitCode $script:OkExit.SelfCheck)
}

function Write-OkFailureReport {
    param([Parameter(Mandatory)]$Failure)
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('')
    $lines.Add('==================== 失败 ====================')
    $lines.Add(('  步骤 : {0}' -f $Failure.Step))
    $lines.Add(('  原因 : {0}' -f $Failure.Message))
    if ($Failure.File)   { $lines.Add(('  文件 : {0}' -f $Failure.File)) }
    if ($Failure.Expect) { $lines.Add(('  期望 : {0}' -f $Failure.Expect)) }
    if ($Failure.Actual) { $lines.Add(('  实际 : {0}' -f $Failure.Actual)) }
    if ($Failure.Remedy) { $lines.Add(('  自愈 : {0}' -f $Failure.Remedy)) }
    $lines.Add(('  退出码: {0}' -f $Failure.ExitCode))
    $lines.Add('==============================================')
    foreach ($l in $lines) { [Console]::Error.WriteLine($l) }
}

# --- 进程调用（带超时、原始字节输出，避免编码往返） ---------------------------
function Quote-WinArg {
    param([AllowEmptyString()][string]$S)
    if ($null -eq $S) { return '""' }
    if ($S -eq '') { return '""' }
    if ($S -notmatch '[\s"]') { return $S }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $S.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') {
            [void]$sb.Append('\' * (($bs * 2) + 1))
            [void]$sb.Append('"')
            $bs = 0
            continue
        }
        if ($bs -gt 0) { [void]$sb.Append('\' * $bs); $bs = 0 }
        [void]$sb.Append($ch)
    }
    if ($bs -gt 0) { [void]$sb.Append('\' * ($bs * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Get-OkPowerShellHost {
    $c = Get-Command powershell.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $c = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return (Join-Path $PSHOME 'powershell.exe')
}

function Invoke-OkProcess {
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 0,
        [string]$WorkingDirectory = ''
    )
    $argLine = ($Arguments | ForEach-Object { Quote-WinArg $_ }) -join ' '
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $proc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $FilePath
        $psi.Arguments = $argLine
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
        $proc = [System.Diagnostics.Process]::Start($psi)
        # 用异步读取把原始字节落到临时文件，避免任何代码页转换
        $fsOut = [System.IO.File]::Open($outFile, 'Create', 'Write')
        $fsErr = [System.IO.File]::Open($errFile, 'Create', 'Write')
        $copyOut = $proc.StandardOutput.BaseStream.CopyToAsync($fsOut)
        $copyErr = $proc.StandardError.BaseStream.CopyToAsync($fsErr)
        $timedOut = $false
        if ($TimeoutSec -gt 0) {
            if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
                $timedOut = $true
                try { $proc.Kill() } catch { $null = $_ }
                [void]$proc.WaitForExit(5000)
            }
        } else {
            $proc.WaitForExit()
        }
        try { [void]$copyOut.Wait(5000) } catch { $null = $_ }
        try { [void]$copyErr.Wait(5000) } catch { $null = $_ }
        try { $fsOut.Flush(); $fsOut.Dispose() } catch { $null = $_ }
        try { $fsErr.Flush(); $fsErr.Dispose() } catch { $null = $_ }
        $sw.Stop()
        $outTxt = ''
        $errTxt = ''
        if (Test-Path -LiteralPath $outFile) { $outTxt = [System.IO.File]::ReadAllText($outFile, (Get-OkUtf8NoBom)) }
        if (Test-Path -LiteralPath $errFile) { $errTxt = [System.IO.File]::ReadAllText($errFile, (Get-OkUtf8NoBom)) }
        return [pscustomobject]@{
            ExitCode   = $(if ($timedOut) { -1 } else { $proc.ExitCode })
            TimedOut   = $timedOut
            Output     = $outTxt
            Error      = $errTxt
            Combined   = ($outTxt + $errTxt)
            DurationMs = [int]$sw.ElapsedMilliseconds
            CommandLine = ($FilePath + ' ' + $argLine)
        }
    } finally {
        if ($proc -and -not $proc.HasExited) { try { $proc.Kill() } catch { $null = $_ } }
        foreach ($f in @($outFile, $errFile)) { if (Test-Path -LiteralPath $f) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } }
    }
}

function Assert-OkProcess {
    param(
        [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)][string]$What,
        [int[]]$AcceptExit = @(0),
        [string]$File = '',
        [string]$Expect = '',
        [int]$ExitCode = 1,
        [string]$Remedy = ''
    )
    if ($Result.TimedOut) {
        Throw-OkFailure -Message ("$What 超时") -File $File -Expect $Expect -Actual '超时未返回' -Remedy $Remedy -ExitCode $ExitCode
    }
    if (-not ($AcceptExit -contains $Result.ExitCode)) {
        $actual = "exit=$($Result.ExitCode)"
        $tail = (($Result.Combined -split "`r?`n") | Where-Object { $_.Trim() } | Select-Object -Last 8) -join ' | '
        if ($tail) { $actual = $actual + '；输出末尾: ' + $tail }
        Throw-OkFailure -Message ("$What 失败") -File $File -Expect $Expect -Actual $actual -Remedy $Remedy -ExitCode $ExitCode
    }
}

# --- 文件与哈希 --------------------------------------------------------------
function Get-OkFileMd5 {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Throw-OkFailure -Message '文件不存在，无法计算 MD5' -File $Path -Expect '存在' -Actual '不存在' -ExitCode $script:OkExit.Source
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm MD5).Hash.ToLowerInvariant()
}

function Get-OkFileSha256 {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Throw-OkFailure -Message '文件不存在，无法计算 SHA256' -File $Path -Expect '存在' -Actual '不存在' -ExitCode $script:OkExit.Source
    }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-OkStringSha256 {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $bytes = (Get-OkUtf8NoBom).GetBytes($Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { return (($sha.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '') }
    finally { $sha.Dispose() }
}

function ConvertFrom-OkLsPerm {
    # ls -ld 的符号权限（-rwxr-xr-x / drwxr-xr-x）转成八进制（"755"）。
    # 为什么需要：设备上的 stat 可能是老 busybox（不认 -c %a），permission 回读要能退化到 ls。
    # 返回 '' 表示无法解析（调用方按"回读失败"处理）。
    param([Parameter(Mandatory)][string]$Symbolic)
    if ($Symbolic.Length -lt 10) { return '' }
    $bits = $Symbolic.Substring(1, 9)
    $map = @{ 'r' = 4; 'w' = 2; 'x' = 1; 's' = 1; 't' = 1 }
    $oct = ''
    for ($g = 0; $g -lt 3; $g++) {
        $v = 0
        foreach ($ch in $bits.Substring($g * 3, 3).ToCharArray()) {
            if ($map.ContainsKey([string]$ch)) { $v += $map[[string]$ch] }
        }
        $oct += [string]$v
    }
    return $oct
}

function Format-OkBytes {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GiB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N2} MiB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KiB' -f ($Bytes / 1KB)) }
    return "$Bytes B"
}

# --- JSON / 清单 -------------------------------------------------------------
function Read-OkJsonFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Throw-OkFailure -Message '清单文件不存在' -File $Path -Expect '存在' -Actual '不存在' -ExitCode $script:OkExit.Manifest -Remedy '检查 deploy\manifest.json 是否被移动'
    }
    $raw = [System.IO.File]::ReadAllText($Path, (Get-OkUtf8NoBom))
    if (-not $raw.Trim()) { Throw-OkFailure -Message '清单为空' -File $Path -ExitCode $script:OkExit.Manifest }
    try { $json = $raw | ConvertFrom-Json } catch {
        Throw-OkFailure -Message ('清单不是合法 JSON：' + $_.Exception.Message) -File $Path -ExitCode $script:OkExit.Manifest
    }
    return [pscustomobject]@{ Path = (Resolve-Path -LiteralPath $Path).Path; Raw = $raw; Json = $json; Sha256 = (Get-OkStringSha256 -Text $raw) }
}

function Get-OkProp {
    # 同时支持 PSCustomObject（JSON）与 Hashtable（生成物 $OkGenerated）
    param($Object, [Parameter(Mandatory)][string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            $v = $Object[$Name]
            if ($null -eq $v) { return $Default }
            return $v
        }
        return $Default
    }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p -or $null -eq $p.Value) { return $Default }
    return $p.Value
}

$script:OkAllowedKinds = @('elf', 'sh', 'text', 'systemd', 'config')

function Test-OkManifest {
    param([Parameter(Mandatory)]$Manifest)
    $j = $Manifest.Json
    $problems = New-Object System.Collections.Generic.List[string]

    if ((Get-OkProp $j 'schema' 0) -ne 1) { $problems.Add('schema 必须为 1') }
    $product = Get-OkProp $j 'product'
    if (-not $product) { $problems.Add('缺 product 段') }
    elseif (-not (Get-OkProp $product 'id')) { $problems.Add('product.id 缺失') }

    $paths = Get-OkProp $j 'paths'
    if (-not $paths) { $problems.Add('缺 paths 段') }
    else {
        foreach ($k in @('root', 'versionsDir', 'currentLink', 'incomingRoot', 'backupDir', 'seqFile', 'versionFile', 'deployLog')) {
            if (-not (Get-OkProp $paths $k)) { $problems.Add("paths.$k 缺失") }
        }
    }

    $device = Get-OkProp $j 'device'
    if (-not $device) { $problems.Add('缺 device 段') }
    elseif (-not (Get-OkProp $device 'models')) { $problems.Add('device.models 缺失') }

    $files = @(Get-OkProp $j 'files' @())
    if ($files.Count -eq 0) { $problems.Add('files 为空') }
    $ids = @{}
    $safety = Get-OkProp $j 'safety'
    $deny = @(Get-OkProp $safety 'denyAbsPrefixes' @())
    $hasPrimary = $false
    foreach ($f in $files) {
        $id = Get-OkProp $f 'id'
        if (-not $id) { $problems.Add('存在无 id 的文件条目'); continue }
        if ($ids.ContainsKey($id)) { $problems.Add("文件 id 重复: $id") } else { $ids[$id] = $true }
        $src = Get-OkProp $f 'src'
        $dst = Get-OkProp $f 'dst'
        $base = Get-OkProp $f 'base' 'root'
        $mode = Get-OkProp $f 'mode' ''
        $kind = Get-OkProp $f 'kind' ''
        if (-not $src) { $problems.Add("$id : src 缺失") }
        if (-not $dst) { $problems.Add("$id : dst 缺失") }
        if ($mode -notmatch '^0[0-7]{3}$') { $problems.Add("$id : mode 必须是 4 位八进制（如 0755），实际 '$mode'") }
        if ($script:OkAllowedKinds -notcontains $kind) { $problems.Add("$id : kind '$kind' 非法（允许: $($script:OkAllowedKinds -join '/'))") }
        if ($base -ne 'root' -and $base -ne 'abs') { $problems.Add("$id : base 必须是 root 或 abs，实际 '$base'") }
        if ($dst) {
            if ($dst -match '\.\.') { $problems.Add("$id : dst 含 '..'，危险") }
            if ($base -eq 'root' -and $dst.StartsWith('/')) { $problems.Add("$id : base=root 时 dst 不得以 / 开头") }
            if ($base -eq 'abs') {
                if (-not $dst.StartsWith('/')) { $problems.Add("$id : base=abs 时 dst 必须是绝对路径") }
                if ($dst -eq '/') { $problems.Add("$id : 禁止以 / 为目标（根分区只读且会生成 0 字节文件）") }
                foreach ($pfx in $deny) {
                    if ($pfx -and $dst.StartsWith($pfx)) { $problems.Add("$id : 目标 '$dst' 命中禁止前缀 '$pfx'") }
                }
            }
        }
        if ($id -eq 'bin.okamibox') { $hasPrimary = $true }
    }
    if (-not $hasPrimary) { $problems.Add('缺 bin.okamibox 条目（主二进制必须登记在清单里）') }

    $build = Get-OkProp $j 'build'
    if (-not $build) { $problems.Add('缺 build 段') }
    else {
        # primaryBinary 已改为从 files 派生；仅当有人手写了它才做一致性检查
        $primary = Get-OkProp $build 'primaryBinary'
        $entry = $files | Where-Object { (Get-OkProp $_ 'id') -eq 'bin.okamibox' } | Select-Object -First 1
        if ($primary -and $entry -and (Get-OkProp $entry 'src') -ne $primary) {
            $problems.Add("build.primaryBinary ('$primary') 与 bin.okamibox.src ('$(Get-OkProp $entry 'src')') 不一致")
        }
    }

    if ($problems.Count -gt 0) {
        $msg = "清单校验失败（$($problems.Count) 项）:`n  - " + ($problems -join "`n  - ")
        Throw-OkFailure -Message $msg -File $Manifest.Path -Expect '合法清单' -Actual "$($problems.Count) 项不合规" -ExitCode $script:OkExit.Manifest -Remedy '修正 deploy\manifest.json 后重试'
    }
    return $true
}

function Get-OkManifest {
    param([string]$Path)
    if (-not $Path) { $Path = Join-Path (Get-OkRepoRoot) 'deploy\manifest.json' }
    $m = Read-OkJsonFile -Path $Path
    Assert-OkManifest $m
    return $m
}

function Assert-OkManifest { param([Parameter(Mandatory)]$Manifest) [void](Test-OkManifest $Manifest) }

# --- 路径展开 ----------------------------------------------------------------
function Expand-OkTemplate {
    param([Parameter(Mandatory)][string]$Template, [Parameter(Mandatory)][string]$Root)
    return ($Template -replace '<root>', $Root)
}

function Get-OkDevicePath {
    # 把清单里的 dst 解析为设备上的绝对路径。
    # SIM 模式（$Sim = $true）下 abs 目标映射到 <root>/_abs/<abs>，便于在 PC 上演练而不写 /etc。
    param(
        [Parameter(Mandatory)][string]$Root,
        [Parameter(Mandatory)][string]$Base,
        [Parameter(Mandatory)][string]$Dst,
        [switch]$Sim
    )
    if ($Base -eq 'abs') {
        if ($Sim) { return ($Root.TrimEnd('/') + '/_abs' + $Dst) }
        return $Dst
    }
    return ($Root.TrimEnd('/') + '/' + $Dst.TrimStart('/'))
}

function ConvertTo-OkDevicePathRooted {
    # 设备返回的路径（SIM 下可能带 _abs 前缀）-> 展示用实际设备路径
    param([string]$Root, [string]$DevicePath)
    if (-not $DevicePath) { return $DevicePath }
    if ($DevicePath -like "$Root/_abs/*") { return $DevicePath.Substring("$Root/_abs".Length) }
    return $DevicePath
}

# --- 生成物（deploy/gen/generated） ------------------------------------------
function Get-OkGeneratedPaths {
    param([string]$RepoRoot, [string]$OutDir)
    if (-not $RepoRoot) { $RepoRoot = Get-OkRepoRoot }
    if (-not $OutDir) { $OutDir = Join-Path $RepoRoot 'deploy\gen\generated' }
    return [pscustomobject]@{
        Dir = $OutDir
        Ps1 = Join-Path $OutDir 'install-manifest.g.ps1'
        Sh  = Join-Path $OutDir 'install-manifest.g.sh'
    }
}

function Import-OkGenerated {
    param([string]$RepoRoot, [string]$OutDir, [string]$ManifestPath, [switch]$AllowStale)
    $p = (Get-OkGeneratedPaths -RepoRoot $RepoRoot -OutDir $OutDir).Ps1
    if (-not (Test-Path -LiteralPath $p)) {
        Throw-OkFailure -Message '落点表生成物不存在' -File $p -Expect '存在' -Actual '缺失' -ExitCode $script:OkExit.Manifest -Remedy '运行 deploy\gen\generate.ps1（或 tools\build.ps1）'
    }
    $gen = $null
    try {
        $gen = & {
            . $p
            return $OkGenerated
        }
    } catch {
        Throw-OkFailure -Message ('落点表生成物无法加载：' + $_.Exception.Message) -File $p -ExitCode $script:OkExit.Manifest -Remedy '重新运行 deploy\gen\generate.ps1'
    }
    if (-not $gen) { Throw-OkFailure -Message '落点表生成物没有产出 $OkGenerated' -File $p -ExitCode $script:OkExit.Manifest }
    if (-not (Get-OkProp $gen 'ManifestSha256') -or -not (Get-OkProp $gen 'Files')) {
        Throw-OkFailure -Message '落点表生成物结构不完整（缺 ManifestSha256 或 Files）' -File $p -ExitCode $script:OkExit.Manifest -Remedy '重新运行 deploy\gen\generate.ps1'
    }
    if (-not $AllowStale) {
        $m = Get-OkManifest -Path $ManifestPath
        if ($gen.ManifestSha256 -ne $m.Sha256) {
            $expect = '清单 sha256 ' + $m.Sha256.Substring(0, 12) + '…'
            $actual = '生成物 sha256 ' + ([string]$gen.ManifestSha256).Substring(0, 12) + '…'
            Throw-OkFailure -Message '落点表生成物与 deploy\manifest.json 不一致（清单已改但未重新生成）' -File $p -Expect $expect -Actual $actual -ExitCode $script:OkExit.Manifest -Remedy '运行 deploy\gen\generate.ps1'
        }
    }
    return $gen
}

# --- 设备交互 ----------------------------------------------------------------
function Resolve-OkAdb {
    param([string]$AdbPath)
    if (-not $AdbPath) { $AdbPath = $env:OKAMI_ADB }
    if (-not $AdbPath) { $AdbPath = 'adb' }
    if ($AdbPath -match '[\\/]') {
        if (-not (Test-Path -LiteralPath $AdbPath)) {
            Throw-OkFailure -Message 'adb 路径不存在' -File $AdbPath -Expect '存在的 adb(.exe)' -Actual '不存在' -ExitCode $script:OkExit.Preflight -Remedy '用 -AdbPath 指定 adb.exe，或把 adb 放进 PATH'
        }
        return (Resolve-Path -LiteralPath $AdbPath).Path
    }
    $cmd = Get-Command $AdbPath -ErrorAction SilentlyContinue
    if (-not $cmd) {
        Throw-OkFailure -Message '找不到 adb' -File $AdbPath -Expect 'PATH 中有 adb' -Actual '未找到' -ExitCode $script:OkExit.Preflight -Remedy '安装 platform-tools 并用 -AdbPath 指定，或设置 $env:OKAMI_ADB'
    }
    return $cmd.Source
}

function Invoke-OkAdb {
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [string]$Serial = '',
        [Parameter(Mandatory)][string[]]$Arguments,
        [int]$TimeoutSec = 120,
        [string]$What = 'adb',
        [int[]]$AcceptExit = @(0),
        [string]$File = '',
        [string]$Expect = '',
        [int]$ExitCode = $script:OkExit.Transfer,
        [string]$Remedy = '',
        [switch]$NoAssert
    )
    $argv = New-Object System.Collections.Generic.List[string]
    if ($Serial) { $argv.Add('-s'); $argv.Add($Serial) }
    foreach ($a in $Arguments) { $argv.Add($a) }
    $isPs1 = $AdbPath.ToLowerInvariant().EndsWith('.ps1')
    if ($isPs1) {
        # 测试桩用 PowerShell 实现：走子进程以保证退出码语义与真实 adb 一致
        $hostExe = Get-OkPowerShellHost
        $head = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $AdbPath)
        for ($i = $head.Count - 1; $i -ge 0; $i--) { $argv.Insert(0, $head[$i]) }
        $r = Invoke-OkProcess -FilePath $hostExe -Arguments $argv.ToArray() -TimeoutSec $TimeoutSec
    } else {
        $r = Invoke-OkProcess -FilePath $AdbPath -Arguments $argv.ToArray() -TimeoutSec $TimeoutSec
        # adb 连接瞬断：exit=255 且**完全没有输出**是 adb 自己的连接断开码（不是设备 shell 的退出码）。
        # 真机实测（2026-11-30 16:48）：预检的 test -w 第一次返回 255+空输出，紧接着手工执行 rc=0。
        # 这不是"吞失败"（|| true 被禁），而是"瞬断重试一次，两次都失败仍按失败传播"：
        #   - 只重试 255 + 空输出这一个明确的瞬断特征；
        #   - 如实记入日志（谁、哪一步、重试了），不静默。
        if ($r.ExitCode -eq 255 -and -not $r.Output.Trim() -and -not $r.Error.Trim()) {
            Write-OkLog warn ("adb 瞬断（exit=255，无输出），重试一次: " + $What)
            Start-Sleep -Milliseconds 400
            $r = Invoke-OkProcess -FilePath $AdbPath -Arguments $argv.ToArray() -TimeoutSec $TimeoutSec
        }
    }
    if (-not $NoAssert) {
        Assert-OkProcess -Result $r -What $What -AcceptExit $AcceptExit -File $File -Expect $Expect -ExitCode $ExitCode -Remedy $Remedy
    }
    $script:OkLastAdb = $r
    return $r
}

function Assert-OkDeviceAlive {
    # 装机过程中的"活着吗"探针：设备 USB 掉线时（本机真机实测会整块 PnP 消失）
    # adb push/shell 会各自等到超时才失败，人看到的是"卡住"。
    # 这里用极短的超时做一次 get-state，掉线就立刻给出可操作的失败，而不是干等。
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [string]$Serial = '',
        [string]$Stage = ''
    )
    $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('get-state') -What ('设备探活' + $(if ($Stage) { "（$Stage）" } else { '' })) -TimeoutSec 15 -NoAssert
    $state = ($r.Output -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if ($state -ne 'device') {
        $detail = if ($r.Combined.Trim()) { ($r.Combined -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -First 2) -join ' | ' } else { '无输出' }
        Fail -Message ('设备连接已断开' + $(if ($Stage) { "（$Stage 阶段）" } else { '' })) -File $Serial `
            -Expect 'adb get-state = device' -Actual ("state='$state' exit=$($r.ExitCode) $detail") `
            -ExitCode $script:OkExit.Transfer `
            -Remedy '相机 USB 会整块掉线（Windows PnP 里设备消失）：扣掉电池再装回、重插 USB，然后 adb devices 确认，再重跑安装'
    }
    return $true
}

function Invoke-OkShell {
    # adb shell 一条命令；返回去空白后的 stdout
    param(
        [Parameter(Mandatory)][string]$AdbPath,
        [string]$Serial = '',
        [Parameter(Mandatory)][string]$Command,
        [int]$TimeoutSec = 120,
        [string]$What = '',
        [int[]]$AcceptExit = @(0),
        [string]$File = '',
        [string]$Expect = '',
        [int]$ExitCode = $script:OkExit.Transfer,
        [string]$Remedy = '',
        [switch]$NoAssert
    )
    if (-not $What) { $What = "adb shell $Command" }
    $r = Invoke-OkAdb -AdbPath $AdbPath -Serial $Serial -Arguments @('shell', $Command) -TimeoutSec $TimeoutSec -What $What -AcceptExit $AcceptExit -File $File -Expect $Expect -ExitCode $ExitCode -Remedy $Remedy -NoAssert:$NoAssert
    return ($r.Output.TrimEnd())
}

# --- 二进制 / 脚本类型校验（防止把 Windows exe 推到 aarch64 设备） ------------
function Get-OkFileHead {
    param([Parameter(Mandatory)][string]$Path, [int]$Count = 64)
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        $len = [int][Math]::Min([long]$Count, $fs.Length)
        if ($len -le 0) { return ,(New-Object byte[] 0) }
        $buf = New-Object byte[] $len
        $n = $fs.Read($buf, 0, $len)
        if ($n -lt $len) {
            $trim = New-Object byte[] $n
            [Array]::Copy($buf, $trim, $n)
            return ,$trim
        }
        return ,$buf
    } finally { $fs.Dispose() }
}

function Get-OkElfInfo {
    param([Parameter(Mandatory)][string]$Path)
    $head = Get-OkFileHead -Path $Path -Count 24
    $isElf = ($head.Length -ge 20 -and $head[0] -eq 0x7F -and $head[1] -eq 0x45 -and $head[2] -eq 0x4C -and $head[3] -eq 0x46)
    if (-not $isElf) {
        return [pscustomobject]@{ IsElf = $false; Class = 0; Machine = 0; Describe = ('不是 ELF（首 4 字节: ' + (($head | Select-Object -First 4 | ForEach-Object { $_.ToString('x2') }) -join ' ') + '）') }
    }
    $class = [int]$head[4]
    $machine = [int]$head[18] -bor ([int]$head[19] -shl 8)
    $cls = if ($class -eq 2) { 'ELF64' } elseif ($class -eq 1) { 'ELF32' } else { "class=$class" }
    $machName = switch ($machine) {
        183 { 'aarch64' }
        62 { 'x86-64' }
        3 { 'x86' }
        40 { 'arm' }
        default { "machine=$machine" }
    }
    return [pscustomobject]@{ IsElf = $true; Class = $class; Machine = $machine; Describe = "$cls/$machName" }
}

function Assert-OkElfAarch64 {
    param([Parameter(Mandatory)][string]$Path, [string]$What = '')
    $info = Get-OkElfInfo -Path $Path
    $label = if ($What) { "$What ($Path)" } else { $Path }
    if (-not $info.IsElf) {
        Throw-OkFailure -Message '源文件不是 ELF（可能推上去了 Windows 产物）' -File $label -Expect 'ELF64 aarch64 (e_machine=183)' -Actual $info.Describe -ExitCode $script:OkExit.Source -Remedy '用 tools\build.ps1 重新交叉编译出 build\okamibox'
    }
    if ($info.Machine -ne 183 -or $info.Class -ne 2) {
        Throw-OkFailure -Message 'ELF 架构不是 aarch64' -File $label -Expect 'ELF64 aarch64 (e_machine=183)' -Actual $info.Describe -ExitCode $script:OkExit.Source -Remedy '检查 zig cc 的 -target aarch64-linux-gnu.2.35'
    }
    return $true
}

function Assert-OkShellScript {
    param([Parameter(Mandatory)][string]$Path, [string]$What = '')
    $label = if ($What) { "$What ($Path)" } else { $Path }
    $text = [System.IO.File]::ReadAllText($Path, (Get-OkUtf8NoBom))
    if ($text -match "`r`n") {
        Throw-OkFailure -Message 'shell 脚本含 CRLF 行尾（设备上会 : not found）' -File $label -Expect 'LF 行尾' -Actual 'CRLF' -ExitCode $script:OkExit.Source -Remedy '运行 deploy\gen\normalize-encoding.ps1'
    }
    $first = ($text -split "`n" | Select-Object -First 1)
    if ($first -notmatch '^#!\s*/') {
        Throw-OkFailure -Message 'shell 脚本缺少 shebang' -File $label -Expect '首行 #!/bin/sh 或 #!/usr/bin/env sh' -Actual $first -ExitCode $script:OkExit.Source
    }
    return $true
}

function Assert-OkFileContract {
    # 跨层契约断言：文件必须包含/禁止包含某些字面串（例如 okamid.service 必须 KillMode=process、禁止 MemoryMax）
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$What = '',
        [string[]]$AssertContains = @(),
        [string[]]$AssertNotContains = @()
    )
    if ($AssertContains.Count -eq 0 -and $AssertNotContains.Count -eq 0) { return $true }
    $label = if ($What) { "$What ($Path)" } else { $Path }
    $raw = [System.IO.File]::ReadAllText($Path, (Get-OkUtf8NoBom))
    # 只看有效行：systemd/INI/conf 的 # 或 ; 开头的注释不算内容
    # （否则 okamid.service 里那句“不要加 MemoryMax”的注释会被误判成违规）
    $txt = (($raw -split "`r?`n") | Where-Object { $_ -notmatch '^\s*[#;]' }) -join "`n"
    foreach ($needle in $AssertContains) {
        if ($txt -notmatch [regex]::Escape([string]$needle)) {
            Throw-OkFailure -Message '文件缺少清单要求的必备内容（跨层契约）' -File $label -Expect ("包含 '" + $needle + "'") -Actual '未找到' -ExitCode $script:OkExit.Source -Remedy '改上游文件（svc/architect）而不是改部署器'
        }
    }
    foreach ($bad in $AssertNotContains) {
        if ($txt -match [regex]::Escape([string]$bad)) {
            Throw-OkFailure -Message '文件含清单禁止的内容（跨层契约）' -File $label -Expect ("不含 '" + $bad + "'") -Actual '出现了' -ExitCode $script:OkExit.Source -Remedy '例如 okamid.service 禁止 MemoryMax（会把 MC 的 java 一起 OOM 掉）'
        }
    }
    return $true
}

# --- 展示 --------------------------------------------------------------------
function Write-OkTable {
    param([Parameter(Mandatory)][object[]]$Rows, [string[]]$Columns, [string]$Title = '')
    if ($Title) { Write-Host ''; Write-Host $Title }
    $widths = @{}
    foreach ($c in $Columns) {
        $widths[$c] = ([string]$c).Length
        foreach ($r in $Rows) {
            $v = [string](Get-OkProp $r $c '')
            if ($v.Length -gt $widths[$c]) { $widths[$c] = $v.Length }
        }
    }
    $head = ($Columns | ForEach-Object { ([string]$_).PadRight($widths[$_]) }) -join '  '
    Write-Host $head
    Write-Host (($Columns | ForEach-Object { '-' * $widths[$_] }) -join '  ')
    foreach ($r in $Rows) {
        $line = ($Columns | ForEach-Object { ([string](Get-OkProp $r $_ '')).PadRight($widths[$_]) }) -join '  '
        Write-Host $line
    }
}

function Get-OkElapsed { return ('{0:N1}s' -f (((Get-Date) - $script:OkStartedUtc).TotalSeconds)) }
