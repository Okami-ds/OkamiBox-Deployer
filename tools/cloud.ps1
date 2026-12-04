<#
.SYNOPSIS
    OkamiBox 云端通道（网盘 / 清单 / 分块下载）—— 照 BBUI README 第 2/5.4/7 章的做法实现。

.DESCRIPTION
    为什么这么写（每一条都来自 BBUI README 踩过的坑，别随手改）：
      1. 网盘 `/d/<路径>` **只是签名服务器**：302 到对象存储的签名 URL（实测现在是
         移动云 EOS `*.cmecloud.cn`，README 里旧记录是华为 OBS `cloudcube.wuxi.cn`，
         机制相同）。签名 URL 带 `X-Amz-Expires=900`，15 分钟有效。
      2. **禁止用自动重定向**：.NET 的 HttpClient 会规范化 URL，`X-Amz-Signature`
         对不上就 404。所以第一次 302 手动读 `Location`，之后所有分块**直连这个
         签名 URL**（不要每块都回去签名，签名机带宽很小）。
      3. 分块并发下载：签名 URL 里带 `x-obs-traffic-limit`（部分后端），单连接只有
         200–300 KB/s，但可以线性叠加。BBUI 实测：59 MB / 32 路 / 1 MB 块 = 17 秒。
      4. 网盘 `HEAD` 一律 403 —— 验大小要用 `GET + Range: bytes=0-15`。
      5. WebDAV 上传：`curl -u user:pass -T file →/dav/<路径>`，建目录用 MKCOL
         （201 成功、405 = 已存在）。

    凭据**不入库**：默认从 `%APPDATA%\OkamiBox\cloud.json` 读，其次环境变量
    `OKAMI_CLOUD_USER` / `OKAMI_CLOUD_PASS`。

.EXAMPLE
    # 1) 取云端清单（txt = 原始 JSON）
    powershell -ExecutionPolicy Bypass -File tools\cloud.ps1 -Action manifest

.EXAMPLE
    # 2) 下载一个文件（自动 302 + 分块）
    powershell -ExecutionPolicy Bypass -File tools\cloud.ps1 -Action get `
        -Remote '资源包/OKAMIBOX/热更新/okamibox.zip' -Out "$env:TEMP\okamibox.zip"

.EXAMPLE
    # 3) 上传（WebDAV）
    powershell -ExecutionPolicy Bypass -File tools\cloud.ps1 -Action put `
        -Local "$env:TEMP\okamibox.zip" -Remote '资源包/OKAMIBOX/热更新/okamibox.zip'
#>
[CmdletBinding()]
param(
    [ValidateSet('manifest', 'get', 'put', 'mkcol', 'probe', 'config')]
    [string]$Action = 'manifest',

    [string]$Local = '',
    [string]$Remote = '',
    [string]$Out = '',
    [string]$ManifestUrl = 'https://bbui.rovnb.xyz/json3',
    [string]$PanBase = 'https://pan.rovnb.xyz',
    [string]$DavUser = '',
    [string]$DavPass = '',
    [int]$Parts = 32,
    [int]$ChunkMb = 0,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 凭据 ----
$configPath = Join-Path $env:APPDATA 'OkamiBox\cloud.json'
$cfg = $null
if (Test-Path -LiteralPath $configPath) {
    try { $cfg = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $cfg = $null }
}
function Get-Cfg([string]$name, [string]$fallback = '') {
    if ($cfg -and $cfg.PSObject.Properties.Name -contains $name -and $cfg.$name) { return [string]$cfg.$name }
    return $fallback
}
if (-not $DavUser) { $DavUser = $env:OKAMI_CLOUD_USER; if (-not $DavUser) { $DavUser = Get-Cfg 'user' } }
if (-not $DavPass) { $DavPass = $env:OKAMI_CLOUD_PASS; if (-not $DavPass) { $DavPass = Get-Cfg 'pass' } }
if (-not $Parts -or $Parts -le 0) { $Parts = 32 }
if ($Parts -gt 64) { $Parts = 64 }
if ($env:OKAMI_DL_PARTS) { $Parts = [int]$env:OKAMI_DL_PARTS }
if (-not $PanBase) { $PanBase = Get-Cfg 'pan' 'https://pan.rovnb.xyz' }

function Write-Line([string]$s, [string]$c = 'Gray') { if (-not $Json) { Write-Host $s -ForegroundColor $c } }

# 路径里的中文要 URL 编码（逐段，保留 '/'）
function ConvertTo-PanUrl([string]$rel) {
    $segs = $rel -split '/'
    $enc = @()
    foreach ($s in $segs) {
        if ($s -eq '') { continue }
        $enc += [System.Uri]::EscapeDataString($s)
    }
    return ($PanBase.TrimEnd('/') + '/d/' + ($enc -join '/'))
}

# ----------------------------------------------------------------- 下载 ----
function Resolve-PanLocation([string]$url) {
    # 手动读一次 302 的 Location（AllowAutoRedirect=false，否则 .NET 会规范化 URL 破坏签名）
    # 实测（2026-12-04）：HttpWebRequest **不会**对 3xx 抛异常，而是正常返回带 Location 的响应，
    # 所以必须显式判断 StatusCode —— 之前只看异常，结果把 HTML 跳转页当成文件下了（712 字节）。
    for ($hop = 0; $hop -lt 4; $hop++) {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.AllowAutoRedirect = $false
        $req.Method = 'GET'
        $req.Timeout = 30000
        $req.ReadWriteTimeout = 30000
        $resp = $null
        try {
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -in 301, 302, 303, 307, 308) {
                $loc = $resp.Headers['Location']
                $resp.Close()
                if (-not $loc) { throw "302 但没给 Location：$url" }
                # 相对 Location 要拼成绝对地址
                if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$url, $loc)).AbsoluteUri }
                $url = $loc
                continue
            }
            $resp.Close()
            return $url
        } catch [System.Net.WebException] {
            $r = $_.Exception.Response
            if ($r) {
                $code = [int]$r.StatusCode
                if ($code -in 301, 302, 303, 307, 308) {
                    $loc = $r.Headers['Location']
                    $r.Close()
                    if (-not $loc) { throw "302 但没给 Location：$url" }
                    if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$url, $loc)).AbsoluteUri }
                    $url = $loc
                    continue
                }
            }
            throw
        } finally {
            if ($resp) { $resp.Close() }
        }
    }
    throw "重定向次数过多：$url"
}

function Get-RemoteSize([string]$url) {
    # 网盘 HEAD 一律 403，必须用 GET + Range: bytes=0-15 验大小（BBUI README §7.3）
    for ($hop = 0; $hop -lt 4; $hop++) {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.AllowAutoRedirect = $false
        $req.Method = 'GET'
        $req.AddRange(0, 15)
        $req.Timeout = 30000
        $resp = $null
        try {
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -in 301, 302, 303, 307, 308) {
                $loc = $resp.Headers['Location']
                $resp.Close()
                if (-not $loc) { throw "302 但没给 Location：$url" }
                if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$url, $loc)).AbsoluteUri }
                $url = $loc
                continue
            }
            $len = -1
            $cr = $resp.Headers['Content-Range']
            if ($cr -and ($cr -match '/(\d+)\s*$')) { $len = [int64]$Matches[1] }
            if ($len -lt 0) { $len = $resp.ContentLength }
            $resp.Close()
            return $len
        } catch [System.Net.WebException] {
            $r = $_.Exception.Response
            if ($r) {
                $code = [int]$r.StatusCode
                if ($code -in 301, 302, 303, 307, 308) {
                    $loc = $r.Headers['Location']
                    $r.Close()
                    if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$url, $loc)).AbsoluteUri }
                    $url = $loc
                    continue
                }
            }
            throw
        } finally {
            if ($resp) { $resp.Close() }
        }
    }
    throw "重定向次数过多：$url"
}


function Save-PanFile([string]$url, [string]$dest, [int]$partCount, [int]$chunkMb, [int]$forceChunks = 0) {
    $signed = Resolve-PanLocation $url
    $total = Get-RemoteSize $signed
    if ($total -le 0) { throw "远端大小读不到：$url" }

    $dir = Split-Path -Parent $dest
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    # 小文件（≤8 MB）单流下完就行：分块的开销比收益大，且少一处出错的地方。
    if ($total -le 8MB -and $forceChunks -eq 0) {
        Write-Line ("  远端 {0:N1} MB · 单流" -f ($total / 1MB)) 'Cyan'
        $req = [System.Net.HttpWebRequest]::Create($signed)
        $req.AllowAutoRedirect = $false          # ★ 关键：不能让 .NET 改写签名 URL
        $req.Timeout = 60000
        $req.ReadWriteTimeout = 60000
        $resp = $req.GetResponse()
        try {
            $fs = [System.IO.File]::Create($dest)
            try {
                $rs = $resp.GetResponseStream()
                $rs.CopyTo($fs)
            } finally { $fs.Close() }
        } finally { $resp.Close() }
        $sw.Stop()
        $got = (Get-Item -LiteralPath $dest).Length
        if ($got -ne $total) { throw ("大小不符：期望 {0} 实际 {1}" -f $total, $got) }
        Write-Line ("  完成：{0:N1} MB / {1:N1} 秒" -f ($total / 1MB), $sw.Elapsed.TotalSeconds) 'Green'
        return $dest
    }

    if ($chunkMb -le 0) {
        $chunkMb = [int][Math]::Max(1, [Math]::Min(8, [Math]::Floor($total / 1MB / 64)))
    }
    $chunk = [int64]$chunkMb * 1MB
    if ($forceChunks -gt 0) {
        # 测试用：把文件切成指定块数，强制走分块路径
        $chunk = [int64][Math]::Ceiling($total / [double]$forceChunks)
    }
    $nChunks = [int][Math]::Ceiling($total / [double]$chunk)
    $workers = [Math]::Max(1, [Math]::Min($partCount, $nChunks))

    Write-Line ("  远端 {0:N1} MB · {1} 块 × {2:N1} MB · 并发 {3}" -f ($total / 1MB), $nChunks, ($chunk / 1MB), $workers) 'Cyan'

    # 每块写自己的 part 文件，最后合并 —— 避免多线程争同一个 FileStream.Position
    $queue = [System.Collections.Concurrent.ConcurrentQueue[int]]::new()
    for ($i = 0; $i -lt $nChunks; $i++) { $queue.Enqueue($i) }
    $failed = [System.Collections.Concurrent.ConcurrentBag[int]]::new()
    $done = [ref]0

    $sb = {
        param($signedUrl, $queue, $chunk, $total, $dest, $failed)
        $idx = 0
        while ($queue.TryDequeue([ref]$idx)) {
            $start = [int64]$idx * $chunk
            $end = [Math]::Min($start + $chunk - 1, $total - 1)
            $part = '{0}.part{1:D5}' -f $dest, $idx
            $ok = $false
            for ($try = 1; $try -le 3 -and -not $ok; $try++) {
                try {
                    $req = [System.Net.HttpWebRequest]::Create($signedUrl)
                    $req.AllowAutoRedirect = $false
                    $req.AddRange([long]$start, [long]$end)
                    $req.Timeout = 120000
                    $req.ReadWriteTimeout = 120000
                    $resp = $req.GetResponse()
                    try {
                        $fs = [System.IO.File]::Create($part)
                        try { $resp.GetResponseStream().CopyTo($fs) } finally { $fs.Close() }
                    } finally { $resp.Close() }
                    $ok = $true
                } catch {
                    Start-Sleep -Milliseconds (300 * $try)
                }
            }
            if (-not $ok) { $failed.Add($idx) }
        }
    }

    $runspacePool = [runspacefactory]::CreateRunspacePool(1, $workers)
    $runspacePool.Open()
    $handles = @()
    for ($i = 0; $i -lt $workers; $i++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $runspacePool
        [void]$ps.AddScript($sb).AddArgument($signed).AddArgument($queue).AddArgument($chunk).AddArgument($total).AddArgument($dest).AddArgument($failed)
        $handles += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    }
    $last = -1
    while ($true) {
        $alive = @($handles | Where-Object { -not $_.Handle.IsCompleted }).Count
        $pending = 0; $null = $queue.Count
        foreach ($h in $handles) { if ($h.PS.Streams.Error.Count -gt 0) { $null = $h.PS.Streams.Error } }
        $parts = @(Get-ChildItem -LiteralPath $dir -Filter ((Split-Path -Leaf $dest) + '.part*') -ErrorAction SilentlyContinue).Count
        $pct = [int](100 * $parts / [Math]::Max(1, $nChunks))
        if ($pct -ne $last) { Write-Host ("`r  下载中 {0,3}%（{1}/{2} 块）" -f $pct, $parts, $nChunks) -NoNewline -ForegroundColor DarkGray; $last = $pct }
        if ($alive -eq 0) { break }
        Start-Sleep -Milliseconds 200
    }
    Write-Host ''
    foreach ($h in $handles) { $h.PS.Dispose() }
    $runspacePool.Close(); $runspacePool.Dispose()

    if ($failed.Count -gt 0) {
        throw ("有 {0} 块下载失败（块号：{1}）" -f $failed.Count, (($failed | Sort-Object | Select-Object -First 8) -join ','))
    }

    # 合并 part → 目标文件
    $out = [System.IO.File]::Create($dest)
    try {
        for ($i = 0; $i -lt $nChunks; $i++) {
            $part = '{0}.part{1:D5}' -f $dest, $i
            $in = [System.IO.File]::OpenRead($part)
            try { $in.CopyTo($out) } finally { $in.Close() }
        }
    } finally { $out.Close() }
    foreach ($i in 0..($nChunks - 1)) { Remove-Item -LiteralPath ('{0}.part{1:D5}' -f $dest, $i) -Force -ErrorAction SilentlyContinue }

    $sw.Stop()
    $got = (Get-Item -LiteralPath $dest).Length
    if ($got -ne $total) { throw ("合并后大小不符：期望 {0} 实际 {1}" -f $total, $got) }
    Write-Line ("  完成：{0:N1} MB / {1:N1} 秒（{2:N2} MB/s）" -f ($total / 1MB), $sw.Elapsed.TotalSeconds, ($total / 1MB / [Math]::Max(0.001, $sw.Elapsed.TotalSeconds))) 'Green'
    return $dest
}


# --------------------------------------------------------------- WebDAV ----
function Invoke-Dav([string]$method, [string]$rel, [string]$localFile = '') {
    if (-not $DavUser -or -not $DavPass) {
        throw "缺少 WebDAV 凭据：设置 `$env:OKAMI_CLOUD_USER/`$env:OKAMI_CLOUD_PASS，或写 $configPath（{`"user`":`"...`",`"pass`":`"...`"}）"
    }
    $segs = $rel -split '/'
    $enc = @()
    foreach ($s in $segs) { if ($s -ne '') { $enc += [System.Uri]::EscapeDataString($s) } }
    $uri = $PanBase.TrimEnd('/') + '/dav/' + ($enc -join '/')
    $args = @('-sS', '-o', 'NUL', '-w', '%{http_code}', '-u', "$DavUser`:$DavPass", '-X', $method, '--max-time', '600')
    if ($method -eq 'PUT' -and $localFile) { $args += @('-T', $localFile) }
    $args += $uri
    $code = & curl.exe @args 2>&1 | Select-Object -Last 1
    return [int]$code
}

# ----------------------------------------------------------------- 动作 ----
switch ($Action) {

    'config' {
        Write-Line ("配置文件: {0}{1}" -f $configPath, $(if (Test-Path -LiteralPath $configPath) { '（存在）' } else { '（不存在）' }))
        Write-Line ("  user = {0}" -f $(if ($DavUser) { $DavUser } else { '(未设置)' }))
        Write-Line ("  pass = {0}" -f $(if ($DavPass) { '******' } else { '(未设置)' }))
        Write-Line ("  pan  = {0}" -f $PanBase)
    }

    'manifest' {
        $req = [System.Net.HttpWebRequest]::Create($ManifestUrl)
        $req.AllowAutoRedirect = $true      # 清单是普通站点，可以自动跟随
        $req.Timeout = 20000
        try { $resp = $req.GetResponse() } catch { throw ("取清单失败：{0}（{1}）" -f $ManifestUrl, $_.Exception.Message) }
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $txt = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
        if ($Json) { $txt } else {
            Write-Line ("  清单 {0}  {1} 字节  seq={2}" -f $ManifestUrl, $txt.Length, $(
                try { ($txt | ConvertFrom-Json).seq } catch { '?' })) 'Green'
            $txt
        }
    }

    'probe' {
        $ok = 0; $bad = 0
        $r1 = Resolve-PanLocation "$PanBase/d/"
        Write-Line ("  网盘直链根: {0}" -f ($(if ($r1) { '可达' } else { '异常' })))
        foreach ($p in @($Remote)) {
            if (-not $p) { continue }
            try {
                $u = ConvertTo-PanUrl $p
                $sz = Get-RemoteSize $u
                Write-Line ("  ✓ {0}  {1:N0} 字节" -f $p, $sz) 'Green'; $ok++
            } catch {
                Write-Line ("  ✗ {0}  {1}" -f $p, $_.Exception.Message) 'Red'; $bad++
            }
        }
        Write-Line ("  结果：ok={0} bad={1}" -f $ok, $bad)
    }

    'get' {
        if (-not $Remote) { throw 'get 需要 -Remote（网盘相对路径，或完整 http(s) URL，如 GitHub Releases 直链）' }
        if (-not $Out) { $Out = Join-Path (Get-Location) (Split-Path -Leaf $Remote) }
        # 完整 URL 直接下载；否则按网盘相对路径编码成 /d/<路径>
        $u = if ($Remote -match '^https?://') { $Remote } else { ConvertTo-PanUrl $Remote }
        Write-Line ("  下载 {0}" -f $Remote)
        Write-Line ("  → {0}" -f $u) 'DarkGray'
        $null = Save-PanFile -url $u -dest $Out -partCount $Parts -chunkMb $ChunkMb
        Write-Line ("  保存到 {0}" -f $Out) 'Green'
    }

    'put' {
        if (-not $Remote) { throw 'put 需要 -Remote（网盘相对路径）' }
        if (-not (Test-Path -LiteralPath $Local -PathType Leaf)) { throw "本地文件不存在：$Local" }
        $dirRel = ($Remote -split '/')[0..(($Remote -split '/').Count - 2)] -join '/'
        if ($dirRel) {
            $code = Invoke-Dav 'MKCOL' $dirRel
            Write-Line ("  MKCOL {0} → {1}" -f $dirRel, $code) 'DarkGray'
        }
        $size = (Get-Item -LiteralPath $Local).Length
        Write-Line ("  上传 {0}（{1:N1} MB）" -f $Remote, ($size / 1MB))
        $t0 = Get-Date
        $code = Invoke-Dav 'PUT' $Remote $Local
        $dt = ((Get-Date) - $t0).TotalSeconds
        if ($code -in 200, 201, 204) {
            Write-Line ("  完成：HTTP {0} / {1:N1} 秒（{2:N2} MB/s）" -f $code, $dt, ($size / 1MB / [Math]::Max(0.001, $dt))) 'Green'
        } else {
            Write-Line ("  失败：HTTP {0}" -f $code) 'Red'
            exit 1
        }
    }

    'mkcol' {
        if (-not $Remote) { throw 'mkcol 需要 -Remote' }
        $code = Invoke-Dav 'MKCOL' $Remote
        Write-Line ("  MKCOL {0} → HTTP {1}（201 新建 / 405 已存在）" -f $Remote, $code) 'Green'
    }
}
