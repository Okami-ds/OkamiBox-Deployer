<#
    tools/lib/cloud-dl.ps1 —— 云端下载的三块基石（被 cloud.ps1 / install.ps1 / doctor.ps1 共用）

    为什么单独抽出来：
      · 三个脚本都要"跟随 302 → 拿签名 URL → 分块下载 / 验大小"；
      · 复制三份必然走样（BBUI README §5.4 的教训：自动重定向会让签名失效）；
      · 这里只放**不依赖具体协议**的 HTTP 细节，谁调谁负责日志与失败语义。

    三条实测结论（2026-12-04，改之前先看）：
      1. `.NET HttpWebRequest` 对 3xx **不会抛异常**（除非 AllowAutoRedirect 触发跳转失败），
         必须显式判断 StatusCode —— 早前只看异常，把 712 字节的跳转 HTML 当文件下了。
      2. 必须 `AllowAutoRedirect = false`：.NET 会规范化 URL，对象存储的
         `X-Amz-Signature` 对不上 → 404。跳转自己跟，最多 4 跳。
      3. 网盘 HEAD 一律 403，验大小只能 `GET + Range: bytes=0-15`。
#>

function Resolve-OkRedirect {
    <# 手动跟随 3xx，返回最终 URL（最多 4 跳）。失败抛异常，调用方决定怎么报。 #>
    param([Parameter(Mandatory)][string]$Url)
    $cur = $Url
    for ($hop = 0; $hop -lt 4; $hop++) {
        $req = [System.Net.HttpWebRequest]::Create($cur)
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
                $resp.Close(); $resp = $null
                if (-not $loc) { throw "3xx 但没给 Location：$cur" }
                if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$cur, $loc)).AbsoluteUri }
                $cur = $loc
                continue
            }
            return $cur
        } catch [System.Net.WebException] {
            $r = $_.Exception.Response
            if ($r) {
                $code = [int]$r.StatusCode
                if ($code -in 301, 302, 303, 307, 308) {
                    $loc = $r.Headers['Location']
                    $r.Close()
                    if (-not $loc) { throw "3xx 但没给 Location：$cur" }
                    if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$cur, $loc)).AbsoluteUri }
                    $cur = $loc
                    continue
                }
            }
            throw
        } finally {
            if ($resp) { $resp.Close() }
        }
    }
    throw "重定向次数过多：$Url"
}

function Get-OkRemoteSize {
    <# 用 GET + Range 读真实大小（HEAD 在网盘上 403）。返回 -1 表示读不到。 #>
    param([Parameter(Mandatory)][string]$Url)
    $cur = Resolve-OkRedirect -Url $Url
    for ($hop = 0; $hop -lt 3; $hop++) {
        $req = [System.Net.HttpWebRequest]::Create($cur)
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
                $resp.Close(); $resp = $null
                if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$cur, $loc)).AbsoluteUri }
                $cur = $loc
                continue
            }
            $len = -1
            $cr = $resp.Headers['Content-Range']
            if ($cr -and ($cr -match '/(\d+)\s*$')) { $len = [int64]$Matches[1] }
            if ($len -lt 0) { $len = $resp.ContentLength }
            return $len
        } catch [System.Net.WebException] {
            $r = $_.Exception.Response
            if ($r -and ([int]$r.StatusCode -in 301, 302, 303, 307, 308)) {
                $loc = $r.Headers['Location']; $r.Close()
                if ($loc -notmatch '^https?://') { $loc = ([System.Uri]::new([System.Uri]$cur, $loc)).AbsoluteUri }
                $cur = $loc
                continue
            }
            throw
        } finally {
            if ($resp) { $resp.Close() }
        }
    }
    return -1
}

function Save-OkRemoteFile {
    <#
      下载到本地。小文件（≤8MB）单流；大文件分块并发（RunspacePool；PS 5.1 没有 Start-ThreadJob）。
      -OnProgress 可选回调：参数 (已下载块数, 总块数)。
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Dest,
        [int]$Parts = 32,
        [int]$ChunkMb = 0,
        [scriptblock]$OnProgress = $null
    )
    $signed = Resolve-OkRedirect -Url $Url
    $total = Get-OkRemoteSize -Url $signed
    if ($total -le 0) { throw "远端大小读不到：$Url" }

    $dir = Split-Path -Parent $Dest
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    if ($total -le 8MB) {
        $req = [System.Net.HttpWebRequest]::Create($signed)
        $req.AllowAutoRedirect = $false
        $req.Timeout = 60000
        $req.ReadWriteTimeout = 60000
        $resp = $req.GetResponse()
        try {
            $fs = [System.IO.File]::Create($Dest)
            try { $resp.GetResponseStream().CopyTo($fs) } finally { $fs.Close() }
        } finally { $resp.Close() }
        $got = (Get-Item -LiteralPath $Dest).Length
        if ($got -ne $total) { throw ("大小不符：期望 {0} 实际 {1}" -f $total, $got) }
        $sw.Stop()
        return [pscustomobject]@{ Path = $Dest; Size = $got; Seconds = $sw.Elapsed.TotalSeconds; Chunks = 1 }
    }

    if ($ChunkMb -le 0) { $ChunkMb = [int][Math]::Max(1, [Math]::Min(8, [Math]::Floor($total / 1MB / 64))) }
    $chunk = [int64]$ChunkMb * 1MB
    $nChunks = [int][Math]::Ceiling($total / [double]$chunk)
    if ($Parts -gt 64) { $Parts = 64 }
    $workers = [Math]::Max(1, [Math]::Min($Parts, $nChunks))

    $queue = [System.Collections.Concurrent.ConcurrentQueue[int]]::new()
    for ($i = 0; $i -lt $nChunks; $i++) { $queue.Enqueue($i) }
    $failed = [System.Collections.Concurrent.ConcurrentBag[int]]::new()

    $worker = {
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

    $pool = [runspacefactory]::CreateRunspacePool(1, $workers)
    $pool.Open()
    $handles = @()
    for ($i = 0; $i -lt $workers; $i++) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($worker).AddArgument($signed).AddArgument($queue).AddArgument($chunk).AddArgument($total).AddArgument($Dest).AddArgument($failed)
        $handles += [pscustomobject]@{ PS = $ps; Handle = $ps.BeginInvoke() }
    }
    while (@($handles | Where-Object { -not $_.Handle.IsCompleted }).Count -gt 0) {
        $partsDone = @(Get-ChildItem -LiteralPath $dir -Filter ((Split-Path -Leaf $Dest) + '.part*') -ErrorAction SilentlyContinue).Count
        if ($OnProgress) { & $OnProgress $partsDone $nChunks }
        Start-Sleep -Milliseconds 250
    }
    foreach ($h in $handles) { $h.PS.Dispose() }
    $pool.Close(); $pool.Dispose()

    if ($failed.Count -gt 0) {
        throw ("有 {0} 块下载失败（块号：{1}）" -f $failed.Count, (($failed | Sort-Object | Select-Object -First 8) -join ','))
    }

    $out = [System.IO.File]::Create($Dest)
    try {
        for ($i = 0; $i -lt $nChunks; $i++) {
            $part = '{0}.part{1:D5}' -f $Dest, $i
            $in = [System.IO.File]::OpenRead($part)
            try { $in.CopyTo($out) } finally { $in.Close() }
        }
    } finally { $out.Close() }
    for ($i = 0; $i -lt $nChunks; $i++) { Remove-Item -LiteralPath ('{0}.part{1:D5}' -f $Dest, $i) -Force -ErrorAction SilentlyContinue }

    $sw.Stop()
    $got = (Get-Item -LiteralPath $Dest).Length
    if ($got -ne $total) { throw ("合并后大小不符：期望 {0} 实际 {1}" -f $total, $got) }
    return [pscustomobject]@{ Path = $Dest; Size = $got; Seconds = $sw.Elapsed.TotalSeconds; Chunks = $nChunks }
}

function Get-OkCloudManifest {
    <# 取清单 JSON（普通站点，可自动重定向），返回对象。#>
    param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 20)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.AllowAutoRedirect = $true
    $req.Timeout = $TimeoutSec * 1000
    $resp = $req.GetResponse()
    try {
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $txt = $sr.ReadToEnd(); $sr.Close()
    } finally { $resp.Close() }
    if (-not $txt) { throw "清单为空：$Url" }
    return ($txt | ConvertFrom-Json)
}
