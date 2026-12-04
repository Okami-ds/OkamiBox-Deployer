# ============================================================================
# deploy/selftest/fake-adb.ps1 —— adb 仿真桩（仅用于自动化测试，不参与发布）
#
# 用法：由 tools\install.ps1 -Sim 自动调用（-AdbPath deploy\selftest\fake-adb.ps1）。
# 后端：$env:FAKE_ADB_DEVICE_ROOT 指向的本地目录充当设备根；
#       设备路径 /blackbox/x 映射为 <root>\blackbox\x。
# 场景：$env:FAKE_ADB_SCENARIO 控制故障注入
#   ok | offline | unauthorized | freespace-small | readonly | chmod-fail
#   md5-corrupt | apply-fail | perm-mismatch | missing-tool
# 日志：$env:FAKE_ADB_LOG 追加每次调用（含 verb 与参数），用于证明"没有写 crontab"。
#
# 诚实声明：仿真只覆盖「命令序列 + 失败传播 + 幂等」，不覆盖真实 USB 传输、
#           真正的 POSIX 权限位与 symlink 原子性（Windows 无此语义）。
# ============================================================================
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Argv
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { $null = $_ }

function Out-Line([string]$s) { [Console]::Out.WriteLine($s) }
function Out-Err([string]$s) { [Console]::Error.WriteLine($s) }

$devRoot = $env:FAKE_ADB_DEVICE_ROOT
if (-not $devRoot) {
    Out-Err 'fake-adb: 未设置 FAKE_ADB_DEVICE_ROOT'
    exit 2
}
if (-not (Test-Path -LiteralPath $devRoot)) { New-Item -ItemType Directory -Force -Path $devRoot | Out-Null }
$scenario = if ($env:FAKE_ADB_SCENARIO) { $env:FAKE_ADB_SCENARIO } else { 'ok' }
$serial = if ($env:FAKE_ADB_SERIAL) { $env:FAKE_ADB_SERIAL } else { 'FAKE0001' }
$simDir = Join-Path $devRoot '_sim'
if (-not (Test-Path -LiteralPath $simDir)) { New-Item -ItemType Directory -Force -Path $simDir | Out-Null }
$permFile = Join-Path $simDir 'perm.json'

$argvList = New-Object System.Collections.Generic.List[string]
if ($Argv) { foreach ($a in $Argv) { $argvList.Add([string]$a) } }

# 记录调用
$logPath = $env:FAKE_ADB_LOG
if ($logPath) {
    try { [System.IO.File]::AppendAllText($logPath, ("ARGS " + ($argvList -join ' ') + "`n"), (New-Object System.Text.UTF8Encoding($false))) } catch { $null = $_ }
}

$argvList.Remove('-s') | Out-Null
# -s <serial> 参数可能已被移除；再移除紧跟的第一个“像 serial”的值
if ($argvList.Count -gt 0 -and $argvList[0] -match '^[A-Za-z0-9]+$' -and $argvList.Count -gt 1 -and $argvList[1] -notmatch '^-') {
    $candidate = $argvList[0]
    if ($candidate -ne 'shell' -and $candidate -ne 'push' -and $candidate -ne 'pull' -and $candidate -ne 'devices' -and $candidate -ne 'start-server' -and $candidate -ne 'kill-server' -and $candidate -ne 'version' -and $candidate -ne 'wait-for-device') {
        $argvList.RemoveAt(0) | Out-Null
    }
}
if ($argvList.Count -eq 0) { Out-Err 'fake-adb: 无子命令'; exit 2 }
$verb = $argvList[0]
$rest = @()
if ($argvList.Count -gt 1) { $rest = $argvList.GetRange(1, $argvList.Count - 1).ToArray() }

function To-DevLocal([string]$devPath) {
    $p = $devPath
    if ($p -match '^[A-Za-z]:') { return $p }
    $rel = $p.TrimStart('/') -replace '/', '\'
    return (Join-Path $devRoot $rel)
}

function Unquote([string]$s) {
    if ($null -eq $s) { return '' }
    $t = $s.Trim()
    if ($t.Length -ge 2) {
        if (($t[0] -eq '"' -and $t[$t.Length - 1] -eq '"') -or ($t[0] -eq "'" -and $t[$t.Length - 1] -eq "'")) {
            return $t.Substring(1, $t.Length - 2)
        }
    }
    return $t
}

function To-MsysPath([string]$winPath) {
    $p = $winPath -replace '\\', '/'
    if ($p -match '^([A-Za-z]):/(.*)$') { return '/' + $Matches[1].ToLowerInvariant() + '/' + $Matches[2] }
    return $p
}

function Get-PermMap {
    if (Test-Path -LiteralPath $permFile) {
        try {
            $raw = [System.IO.File]::ReadAllText($permFile, (New-Object System.Text.UTF8Encoding($false)))
            if ($raw.Trim()) {
                $obj = $raw | ConvertFrom-Json
                $h = @{}
                foreach ($p in $obj.PSObject.Properties) { $h[$p.Name] = [string]$p.Value }
                return $h
            }
        } catch { $null = $_ }
    }
    return @{}
}

function Save-PermMap($map) {
    # 防御：设备根可能被测试脚本重建过，_sim 不在就建（Windows 的 WriteAllText 不建父目录）
    if (-not (Test-Path -LiteralPath $simDir)) { New-Item -ItemType Directory -Force -Path $simDir | Out-Null }
    $ordered = [ordered]@{}
    foreach ($k in ($map.Keys | Sort-Object)) { $ordered[$k] = [string]$map[$k] }
    [System.IO.File]::WriteAllText($permFile, ($ordered | ConvertTo-Json -Compress), (New-Object System.Text.UTF8Encoding($false)))
}

function Split-ShParts([string]$cmd) {
    $parts = New-Object System.Collections.Generic.List[string]
    $buf = New-Object System.Text.StringBuilder
    $quote = $null
    foreach ($ch in $cmd.ToCharArray()) {
        if ($quote) {
            [void]$buf.Append($ch)
            if ($ch -eq $quote) { $quote = $null }
            continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $quote = $ch; [void]$buf.Append($ch); continue }
        if ($ch -eq ';') { $parts.Add($buf.ToString()); [void]$buf.Clear(); continue }
        [void]$buf.Append($ch)
    }
    if ($buf.Length -gt 0) { $parts.Add($buf.ToString()) }
    return ($parts | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Get-Md5Local([string]$local) {
    if (-not (Test-Path -LiteralPath $local -PathType Leaf)) { return $null }
    return (Get-FileHash -LiteralPath $local -Algorithm MD5).Hash.ToLowerInvariant()
}

function Invoke-BashApply([string]$scriptDev, [string[]]$applyArgs) {
    $bash = $env:OKAMI_BASH
    if (-not $bash) {
        $c = Get-Command bash.exe -ErrorAction SilentlyContinue
        if ($c) { $bash = $c.Source }
    }
    if (-not $bash) {
        $cands = @('C:\Program Files\Git\bin\bash.exe', 'C:\Program Files\Git\usr\bin\bash.exe')
        foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $bash = $c; break } }
    }
    if (-not $bash) {
        Out-Err 'fake-adb: 找不到 bash（设备侧脚本仿真需要 Git for Windows 的 bash）'
        return 127
    }
    if ($scenario -eq 'apply-fail') {
        Out-Line 'OK-STEP begin step=stage'
        Out-Line 'OK-ERR step=stage file=bin/okamibox code=5'
        Out-Line 'OK-EXPECT 复制成功'
        Out-Line 'OK-ACTUAL 模拟的复制失败（apply-fail 场景）'
        Out-Line 'OK-REMEDY 检查磁盘空间'
        return 5
    }
    # 设备路径 -> MSYS 路径
    $localScript = To-DevLocal $scriptDev
    if (-not (Test-Path -LiteralPath $localScript)) {
        Out-Err ("fake-adb: 脚本不存在: " + $localScript)
        return 2
    }
    # 设备绝对路径（/blackbox/...）-> 本地设备根下的 MSYS 路径；其它参数原样保留
    $mapped = New-Object System.Collections.Generic.List[string]
    foreach ($rawArg in $applyArgs) {
        $u = Unquote $rawArg
        if ($u.StartsWith('/')) { $mapped.Add((To-MsysPath (To-DevLocal $u))) | Out-Null }
        else { $mapped.Add($u) | Out-Null }
    }
    if ($env:FAKE_ADB_DEBUG) { Out-Err ("APPLY-ARGV: " + ($mapped -join ' | ')) }
    $scriptMsys = To-MsysPath $localScript
    $argLine = ($mapped | ForEach-Object { if ($_ -match '\s') { "'" + ($_ -replace "'", "'\''") + "'" } else { $_ } }) -join ' '
    # 注意：不要用 Split-Path 处理 MSYS 路径（它会按 Windows 语义把 / 改成 \）。
    $cmdLine = "OKAMIBOX_SIM=1 sh '$scriptMsys' $argLine"
    if ($env:FAKE_ADB_DEBUG) { Out-Err ("CMDLINE: " + $cmdLine) }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $bash
    $psi.Arguments = '-lc ' + '"' + ($cmdLine -replace '"', '\"') + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($stdout) { [Console]::Out.Write($stdout) }
    if ($stderr) { [Console]::Error.Write($stderr) }
    return $p.ExitCode
}

function ConvertTo-SymbolicPerm([string]$Octal) {
    # "755" -> "-rwxr-xr-x"：给 stat-missing 场景用（模拟设备只有 ls、没有 stat -c %a）
    $m = $Octal.TrimStart('0')
    if ($m.Length -lt 3) { $m = $m.PadLeft(3, '0') }
    $out = '-'
    $bits = @{ 4 = 'r'; 2 = 'w'; 1 = 'x' }
    foreach ($d in $m.ToCharArray()) {
        $v = [int][string]$d
        $out += $(if ($v -band 4) { 'r' } else { '-' })
        $out += $(if ($v -band 2) { 'w' } else { '-' })
        $out += $(if ($v -band 1) { 'x' } else { '-' })
    }
    return $out
}

function Invoke-FakeVerifyTriple([string]$cmd) {
    # 真机 install.ps1 的回读命令是三行（chmod / PERM / MD5），这里按同样的**契约**模拟，
    # 而不是去实现一个 sh 解释器。契约：
    #   CHMOD=<码>   chmod 的退出码
    #   PERM=<值>    stat -c %a 的八进制；stat 不可用时退化为 ls -ld 的符号权限
    #   MD5=<值>     md5sum 的第一列
    if ($cmd -notmatch 'chmod\s+([0-7]{3,4})\s+"([^"]+)"') {
        Out-Err 'fake-adb: 无法解析回读命令（缺 chmod <mode> "<path>"）'
        return 9
    }
    $mode = $Matches[1]
    $p = $Matches[2]
    $local = To-DevLocal $p
    $exists = Test-Path -LiteralPath $local -PathType Leaf
    $map = Get-PermMap
    $current = if ($map.ContainsKey($p)) { [string]$map[$p] } else { '644' }

    if (-not $exists) {
        Out-Err ('chmod: ' + $p + ': No such file or directory')
        Out-Line 'CHMOD=1'
        Out-Line 'PERM='
        Out-Line 'MD5='
        return 0
    }

    if ($scenario -eq 'chmod-fail' -or $scenario -eq 'readonly') {
        Out-Err ('chmod: ' + $p + ': Read-only file system')
        Out-Line 'CHMOD=1'
        Out-Line ('PERM=' + $current)
        Out-Line ('MD5=' + (Get-Md5Local $local))
        return 0
    }

    $map[$p] = $mode
    Save-PermMap $map
    Out-Line 'CHMOD=0'

    $reported = $mode
    if ($scenario -eq 'perm-mismatch') { $reported = '644' }
    if ($scenario -eq 'stat-missing') { $reported = ConvertTo-SymbolicPerm $mode }
    Out-Line ('PERM=' + $reported)

    $md5 = Get-Md5Local $local
    if ($scenario -eq 'md5-corrupt') { $md5 = 'deadbeefdeadbeefdeadbeefdeadbeef' }
    Out-Line ('MD5=' + $md5)
    return 0
}

function Invoke-FakeShell([string]$cmd) {
    $lastExit = 0
    # 回读三行（chmod / PERM / MD5）整体识别：真机 install.ps1 用的就是这一串，
    # 其中有 $(...)、if [ -z ] 等 sh 语法，分段解释器不适用，按契约整体模拟。
    if ($cmd -match 'PERM=' -and $cmd -match 'MD5=') { return (Invoke-FakeVerifyTriple $cmd) }
    # 复合 for 探针（含分号，必须先整体识别）
    if ($cmd -match '^for\s+t\s+in\s+(.+?);\s*do\s+command\s+-v') {
        $tools = $Matches[1].Trim() -split '\s+'
        if ($scenario -eq 'missing-tool') {
            Out-Line ('MISSING:' + $tools[0])
        }
        Out-Line 'TOOLS_DONE'
        return 0
    }
    foreach ($segRaw in (Split-ShParts $cmd)) {
        $seg = $segRaw
        $rest = 0
        if ($seg -match '^echo\s+([A-Za-z_][A-Za-z0-9_]*)=\$\?$') { Out-Line ($Matches[1] + '=' + $lastExit); continue }
        if ($seg -match '^echo\s+(.+)$') { Out-Line (Unquote $Matches[1]); $lastExit = 0; continue }
        if ($seg -match '^getprop\s+(\S+)$') {
            $prop = $Matches[1]
            $values = @{
                'ro.product.model' = 'AC204'; 'ro.product.device' = 'wm160'; 'ro.product.name' = 'AC204'
                'ro.build.version.release' = '4.4.2'; 'ro.product.manufacturer' = 'DJI'
            }
            if ($values.ContainsKey($prop)) { Out-Line $values[$prop]; $lastExit = 0 } else { $lastExit = 0 }
            continue
        }
        if ($seg -match '^id$') { Out-Line 'uid=0(root) gid=0(root)'; $lastExit = 0; continue }
        if ($seg -match '^df\s+-kP\s+(.+)$') {
            $free = 2097152
            if ($scenario -eq 'freespace-small') { $free = 4096 }
            Out-Line 'Filesystem     1024-blocks    Used Available Capacity Mounted on'
            Out-Line ("/dev/sda11         3932160 1835008   {0}      47% /blackbox" -f $free)
            $lastExit = 0
            continue
        }
        if ($seg -match '^test\s+-([fderxs])\s+(.+)$') {
            $op = $Matches[1]
            $target = Unquote $Matches[2]
            $local = To-DevLocal $target
            $exists = Test-Path -LiteralPath $local
            $isFile = Test-Path -LiteralPath $local -PathType Leaf
            $isDir = Test-Path -LiteralPath $local -PathType Container
            switch ($op) {
                'f' { if ($isFile) { $lastExit = 0 } else { $lastExit = 1 } }
                'd' { if ($isDir) { $lastExit = 0 } else { $lastExit = 1 } }
                'e' { if ($exists) { $lastExit = 0 } else { $lastExit = 1 } }
                'r' { if ($exists) { $lastExit = 0 } else { $lastExit = 1 } }
                'x' { if ($exists) { $lastExit = 0 } else { $lastExit = 1 } }
                's' { if ($isFile -and (Get-Item -LiteralPath $local).Length -gt 0) { $lastExit = 0 } else { $lastExit = 1 } }
            }
            continue
        }
        if ($seg -match '^test\s+-w\s+(.+)$') {
            $target = Unquote $Matches[1]
            if ($scenario -eq 'readonly') { $lastExit = 1; continue }
            $local = To-DevLocal $target
            if (Test-Path -LiteralPath $local) { $lastExit = 0 } else { $lastExit = 1 }
            continue
        }
        if ($seg -match '^mkdir\s+-p\s+(.+)$') {
            if ($scenario -eq 'readonly') { Out-Err ('mkdir: ' + (Unquote $Matches[1]) + ': Read-only file system'); $lastExit = 1; continue }
            foreach ($p in (Split-Args (Unquote $Matches[1]))) {
                New-Item -ItemType Directory -Force -Path (To-DevLocal $p) | Out-Null
            }
            $lastExit = 0
            continue
        }
        if ($seg -match '^touch\s+(.+)$') {
            if ($scenario -eq 'readonly') { $lastExit = 1; continue }
            $local = To-DevLocal (Unquote $Matches[1])
            New-Item -ItemType File -Force -Path $local | Out-Null
            $lastExit = 0
            continue
        }
        if ($seg -match '^rm\s+-rf\s+(.+)$') {
            foreach ($p in (Split-Args (Unquote $Matches[1]))) {
                $local = To-DevLocal $p
                if (Test-Path -LiteralPath $local) { Remove-Item -LiteralPath $local -Recurse -Force -ErrorAction SilentlyContinue }
            }
            $lastExit = 0
            continue
        }
        if ($seg -match '^rm\s+-f\s+(.+)$') {
            foreach ($p in (Split-Args (Unquote $Matches[1]))) {
                $local = To-DevLocal $p
                if (Test-Path -LiteralPath $local) { Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue }
            }
            $lastExit = 0
            continue
        }
        if ($seg -match '^chmod\s+([0-7]{3,4})\s+(.+)$') {
            $mode = $Matches[1]
            $paths = Split-Args (Unquote $Matches[2])
            if ($scenario -eq 'chmod-fail' -or $scenario -eq 'readonly') {
                Out-Err ('chmod: ' + $paths[0] + ': Read-only file system')
                $lastExit = 1
                continue
            }
            $map = Get-PermMap
            foreach ($p in $paths) {
                $local = To-DevLocal $p
                if (-not (Test-Path -LiteralPath $local)) {
                    Out-Err ('chmod: ' + $p + ': No such file or directory')
                    $lastExit = 1
                    continue
                }
                $map[(Unquote $p)] = $mode
            }
            Save-PermMap $map
            $lastExit = 0
            continue
        }
        if ($seg -match '^stat\s+-c\s+%a\s+(.+)$') {
            if ($scenario -eq 'perm-mismatch') { Out-Line '644'; $lastExit = 0; continue }
            $p = Unquote $Matches[1]
            $map = Get-PermMap
            if ($map.ContainsKey($p)) { Out-Line ([string]$map[$p]); $lastExit = 0 }
            else { Out-Line '644'; $lastExit = 0 }
            continue
        }
        if ($seg -match '^md5sum\s+(.+)$') {
            if ($scenario -eq 'md5-corrupt') {
                Out-Line ('deadbeefdeadbeefdeadbeefdeadbeef  ' + (Unquote $Matches[1]))
                $lastExit = 0
                continue
            }
            $p = Unquote $Matches[1]
            $m = Get-Md5Local (To-DevLocal $p)
            if ($m) { Out-Line ($m + '  ' + $p); $lastExit = 0 }
            else { Out-Err ('md5sum: ' + $p + ': No such file or directory'); $lastExit = 1 }
            continue
        }
        if ($seg -match '^cat\s+(.+)$') {
            $p = Unquote $Matches[1]
            $local = To-DevLocal $p
            if (Test-Path -LiteralPath $local -PathType Leaf) {
                [Console]::Out.Write([System.IO.File]::ReadAllText($local, (New-Object System.Text.UTF8Encoding($false))))
                $lastExit = 0
            } else {
                Out-Err ('cat: ' + $p + ': No such file or directory')
                $lastExit = 1
            }
            continue
        }
        if ($seg -match '^readlink\s+(.+)$') {
            $p = Unquote $Matches[1]
            $root = Split-Path -Parent $p
            $ptr = Join-Path (To-DevLocal $root) '.sim\current'
            if (Test-Path -LiteralPath $ptr) {
                $t = ([System.IO.File]::ReadAllText($ptr, (New-Object System.Text.UTF8Encoding($false)))).Trim()
                Out-Line $t
                $lastExit = 0
            } else {
                $lastExit = 1
            }
            continue
        }
        if ($seg -match '^ls\s') { $lastExit = 0; continue }
        if ($seg -match '^sh\s+(.+)$') {
            $tokens = Split-Args $Matches[1]
            $script = Unquote $tokens[0]
            $rest = @()
            if ($tokens.Count -gt 1) { $rest = $tokens[1..($tokens.Count - 1)] }
            $lastExit = Invoke-BashApply $script $rest
            continue
        }
        if ($seg -match '^sleep\s+') { $lastExit = 0; continue }
        if ($seg -match '^cd\s+') { $lastExit = 0; continue }
        if ($seg -match '^true$') { $lastExit = 0; continue }
        Out-Err ('fake-adb: 未实现 shell 片段: ' + $seg)
        $lastExit = 127
    }
    return $lastExit
}

function Split-Args([string]$s) {
    $out = New-Object System.Collections.Generic.List[string]
    $buf = New-Object System.Text.StringBuilder
    $q = $null
    foreach ($ch in $s.ToCharArray()) {
        if ($q) {
            if ($ch -eq $q) { $q = $null; continue }
            [void]$buf.Append($ch); continue
        }
        if ($ch -eq "'" -or $ch -eq '"') { $q = $ch; continue }
        if ($ch -eq ' ' -or $ch -eq "`t") {
            if ($buf.Length -gt 0) { $out.Add($buf.ToString()); [void]$buf.Clear() }
            continue
        }
        [void]$buf.Append($ch)
    }
    if ($buf.Length -gt 0) { $out.Add($buf.ToString()) }
    return $out.ToArray()
}

# --- 主分派 ------------------------------------------------------------------
switch ($verb) {
    'start-server' { Out-Line 'daemon started successfully'; exit 0 }
    'kill-server' { exit 0 }
    'version' { Out-Line 'Android Debug Bridge version 1.0.41 (fake)'; exit 0 }
    'wait-for-device' { exit 0 }
    'get-state' {
        # 探活：与真机一致 —— offline 时非零退出且无 stdout
        if ($scenario -eq 'offline') { Out-Err 'error: device offline'; exit 1 }
        if ($scenario -eq 'unauthorized') { Out-Err ('error: device unauthorized (vendor keys not set)'); exit 1 }
        Out-Line 'device'
        exit 0
    }
    'devices' {
        Out-Line 'List of devices attached'
        if ($scenario -eq 'offline') { exit 0 }
        if ($scenario -eq 'unauthorized') { Out-Line ($serial + "`tunauthorized"); exit 0 }
        Out-Line ($serial + "`tdevice")
        exit 0
    }
    'push' {
        if ($rest.Count -lt 2) { Out-Err 'fake-adb: push 需要 <local> <remote>'; exit 2 }
        $local = Unquote $rest[0]
        $remote = Unquote $rest[1]
        if ($scenario -eq 'freespace-small') {
            $sz = 0
            if (Test-Path -LiteralPath $local) { $sz = (Get-Item -LiteralPath $local).Length }
            if ($sz -gt 4096) { Out-Err ('adb: failed to push ' + $local + ': No space left on device'); exit 1 }
        }
        if (-not (Test-Path -LiteralPath $local -PathType Leaf)) {
            Out-Err ('adb: error: failed to copy ''' + $local + ''': No such file or directory')
            exit 1
        }
        $target = To-DevLocal $remote
        $dir = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        Copy-Item -LiteralPath $local -Destination $target -Force
        Out-Line ('1 file pushed. (fake)')
        exit 0
    }
    'pull' {
        if ($rest.Count -lt 2) { exit 2 }
        $src = To-DevLocal (Unquote $rest[0])
        $dst = Unquote $rest[1]
        if (-not (Test-Path -LiteralPath $src)) { Out-Err 'adb: error: remote object does not exist'; exit 1 }
        Copy-Item -LiteralPath $src -Destination $dst -Force
        exit 0
    }
    'shell' {
        if ($rest.Count -eq 0) { exit 0 }
        $cmd = ($rest | ForEach-Object { Unquote $_ }) -join ' '
        $rc = Invoke-FakeShell $cmd
        exit $rc
    }
    default {
        Out-Err ('fake-adb: 未实现的 verb: ' + $verb)
        exit 2
    }
}
