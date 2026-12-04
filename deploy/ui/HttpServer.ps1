# OkamiBox Deployer - local camera file manager
# Serves a small HTTP UI on 127.0.0.1 and proxies file operations to the camera over adb.
# Runs as a background job (own process). ASCII only on purpose.

param(
    [int]$Port,
    [string]$Adb,
    [string]$Serial,
    [string]$WebRoot,
    [string]$LogFile,
    [string]$Bind = '127.0.0.1'
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Write-SrvLog([string]$Text) {
    if (-not $LogFile) { return }
    try {
        [System.IO.File]::AppendAllText($LogFile, ("[" + (Get-Date).ToString('HH:mm:ss') + "] " + $Text + "`r`n"),
            (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Adb-Sh {
    param([string]$Command)
    $out = & $Adb -s $Serial shell $Command 2>&1
    return (($out | Out-String) -replace "`r", "")
}

function Test-Path-Q([string]$Path) {
    if (-not $Path) { return $false }
    if (-not $Path.StartsWith('/')) { return $false }
    if ($Path.Contains('..')) { return $false }
    if ($Path.Contains("'") -or $Path.Contains('"') -or $Path.Contains("`n")) { return $false }
    return $true
}

function Json-Esc([string]$Text) {
    if ($null -eq $Text) { return '' }
    $s = $Text
    $s = $s.Replace('\', '\\').Replace('"', '\"')
    $s = $s.Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t')
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        $c = [int]$ch
        if ($c -lt 32) { [void]$sb.Append(('\u{0:x4}' -f $c)) }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

function Parse-List([string]$Raw) {
    $items = New-Object System.Collections.ArrayList
    foreach ($line in ($Raw -split "`n")) {
        $l = $line.TrimEnd()
        if (-not $l) { continue }
        if ($l -match '^total\s') { continue }
        $name = $null; $size = 0; $isDir = $false; $date = ''
        $m = [regex]::Match($l, '^(?<p>[bcdlps-][rwxsStT-]{9})\s+\d+\s+\S+\s+\S+\s+(?<sz>\d+)\s+(?<dt>\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2}|\w{3}\s+\d{1,2}\s+[\d:]{4,5})\s+(?<nm>.+)$')
        if ($m.Success) {
            $name = $m.Groups['nm'].Value
            $size = [int64]$m.Groups['sz'].Value
            $date = $m.Groups['dt'].Value
            $isDir = ($m.Groups['p'].Value[0] -eq 'd')
        } else {
            $parts = $l -split '\s+'
            if ($parts.Count -ge 9 -and $parts[0].Length -eq 10) {
                $name = $parts[-1]
                $size = [int64]$parts[4]
                $date = "$($parts[5]) $($parts[6])"
                $isDir = ($parts[0][0] -eq 'd')
            } else { continue }
        }
        if ($name -eq '.' -or $name -eq '..') { continue }
        [void]$items.Add([pscustomobject]@{ name = $name; size = $size; isDir = $isDir; time = $date })
    }
    return ,$items
}

function Build-ListJson([string]$Path, $Items) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('{"path":"').Append((Json-Esc $Path)).Append('","entries":[')
    $first = $true
    foreach ($it in $Items) {
        if (-not $first) { [void]$sb.Append(',') }
        $first = $false
        [void]$sb.Append('{"name":"').Append((Json-Esc $it.name)).Append('",')
        [void]$sb.Append('"isDir":').Append($(if ($it.isDir) { 'true' } else { 'false' })).Append(',')
        [void]$sb.Append('"size":').Append($it.size).Append(',')
        [void]$sb.Append('"time":"').Append((Json-Esc $it.time)).Append('"}')
    }
    [void]$sb.Append(']}')
    return $sb.ToString()
}

# ---------------------------------------------------------------- HTTP plumbing

function Write-Resp($ns, [int]$Code, [string]$Reason, [string]$CType, [byte[]]$Body, [hashtable]$Extra) {
    if ($null -eq $Body) { $Body = New-Object byte[] 0 }
    $head = "HTTP/1.1 $Code $Reason`r`nContent-Type: $CType`r`nContent-Length: $($Body.Length)`r`nConnection: close`r`nCache-Control: no-store`r`n"
    if ($Extra) { foreach ($k in $Extra.Keys) { $head += "$k`: $($Extra[$k])`r`n" } }
    $head += "`r`n"
    $hb = [System.Text.Encoding]::UTF8.GetBytes($head)
    try {
        $ns.Write($hb, 0, $hb.Length)
        if ($Body.Length -gt 0) { $ns.Write($Body, 0, $Body.Length) }
        $ns.Flush()
    } catch { }
}

function Write-Text($ns, [int]$Code, [string]$Reason, [string]$CType, [string]$Text) {
    if ($null -eq $Text) { $Text = '' }
    Write-Resp $ns $Code $Reason $CType ([System.Text.Encoding]::UTF8.GetBytes($Text)) $null
}

function Get-QueryValue([string]$Qs, [string]$Name) {
    if (-not $Qs) { return $null }
    foreach ($kv in $Qs.Split('&')) {
        $i = $kv.IndexOf('=')
        if ($i -lt 0) { continue }
        if ([uri]::UnescapeDataString($kv.Substring(0, $i)) -eq $Name) {
            return [uri]::UnescapeDataString($kv.Substring($i + 1))
        }
    }
    return $null
}

# ---------------------------------------------------------------- main loop

$listener = $null
$indexHtml = ''
$indexPath = Join-Path $WebRoot 'index.html'
if (Test-Path -LiteralPath $indexPath) {
    $indexHtml = [System.IO.File]::ReadAllText($indexPath, [System.Text.Encoding]::UTF8)
} else {
    $indexHtml = '<!doctype html><meta charset="utf-8"><title>missing</title><p>index.html not found</p>'
}

try {
    # Bind may be a literal '0.0.0.0' for LAN mode or any explicit IPv4.
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($Bind, [ref]$ip)) { $ip = [System.Net.IPAddress]::Loopback }
    $listener = New-Object System.Net.Sockets.TcpListener($ip, $Port)
    $listener.Server.SetSocketOption([System.Net.Sockets.SocketOptionLevel]::Socket,
        [System.Net.Sockets.SocketOptionName]::ReuseAddress, $true)
    $listener.Start()
    Write-SrvLog ("LISTEN " + $Bind + ":" + $Port + " serial=" + $Serial)
} catch {
    Write-SrvLog ("BIND-FAIL " + $_.Exception.Message)
    Write-Output ("BIND-FAIL " + $_.Exception.Message)
    exit 2
}

$tmpRoot = Join-Path $env:TEMP ("okamibox-web-" + $PID)
New-Item -ItemType Directory -Path $tmpRoot -Force | Out-Null

while ($true) {
    $client = $null
    try { $client = $listener.AcceptTcpClient() } catch { break }
    if ($null -eq $client) { break }

    $ns = $null
    try {
        $client.NoDelay = $true
        $ns = $client.GetStream()
        $ns.ReadTimeout = 15000
        $ns.WriteTimeout = 15000

        # read headers
        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 8192
        $headerEnd = -1
        while ($headerEnd -lt 0) {
            $n = $ns.Read($buf, 0, $buf.Length)
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
            $arr = $ms.ToArray()
            for ($i = 3; $i -lt $arr.Length; $i++) {
                if ($arr[$i - 3] -eq 13 -and $arr[$i - 2] -eq 10 -and $arr[$i - 1] -eq 13 -and $arr[$i] -eq 10) {
                    $headerEnd = $i + 1; break
                }
            }
        }
        if ($headerEnd -lt 0) { continue }

        $all = $ms.ToArray()
        $headerText = [System.Text.Encoding]::ASCII.GetString($all, 0, $headerEnd)
        $lines = $headerText -split "`r`n"
        $reqLine = $lines[0]
        $contentLength = 0
        foreach ($h in $lines) {
            if ($h -match '^(?i)content-length:\s*(\d+)') { $contentLength = [int]$Matches[1] }
        }

        $parts = $reqLine.Split(' ')
        if ($parts.Count -lt 2) { continue }
        $method = $parts[0].ToUpperInvariant()
        $target = $parts[1]
        $qi = $target.IndexOf('?')
        if ($qi -ge 0) { $routePath = $target.Substring(0, $qi); $qs = $target.Substring($qi + 1) }
        else { $routePath = $target; $qs = '' }

        # body (if any)
        $bodyBytes = New-Object byte[] 0
        if ($contentLength -gt 0) {
            $bms = New-Object System.IO.MemoryStream
            $already = $all.Length - $headerEnd
            if ($already -gt 0) { $bms.Write($all, $headerEnd, [Math]::Min($already, $contentLength)) }
            while ($bms.Length -lt $contentLength) {
                $want = [int][Math]::Min(65536, $contentLength - $bms.Length)
                $got = $ns.Read($buf, 0, $want)
                if ($got -le 0) { break }
                $bms.Write($buf, 0, $got)
            }
            $bodyBytes = $bms.ToArray()
        }

        Write-SrvLog ($method + " " + $routePath + " (" + $bodyBytes.Length + "b)")

        # ---- routes
        if ($routePath -eq '/' -or $routePath -eq '/index.html') {
            Write-Text $ns 200 'OK' 'text/html; charset=utf-8' $indexHtml
        }
        elseif ($routePath -eq '/api/health') {
            $model = (Adb-Sh 'getprop ro.product.model').Trim()
            $json = '{"ok":true,"serial":"' + (Json-Esc $Serial) + '","model":"' + (Json-Esc $model) + '"}'
            Write-Text $ns 200 'OK' 'application/json; charset=utf-8' $json
        }
        elseif ($routePath -eq '/api/list') {
            $path = Get-QueryValue $qs 'path'
            if (-not (Test-Path-Q $path)) { Write-Text $ns 400 'Bad Request' 'text/plain; charset=utf-8' 'bad path'; continue }
            $raw = Adb-Sh ("ls -la '" + $path + "'")
            if ($raw -match 'No such file|Permission denied|Not a directory') {
                Write-Text $ns 404 'Not Found' 'text/plain; charset=utf-8' 'cannot list'
                continue
            }
            $items = Parse-List $raw
            Write-Text $ns 200 'OK' 'application/json; charset=utf-8' (Build-ListJson $path $items)
        }
        elseif ($routePath -eq '/api/read') {
            $path = Get-QueryValue $qs 'path'
            if (-not (Test-Path-Q $path)) { Write-Text $ns 400 'Bad Request' 'text/plain; charset=utf-8' 'bad path'; continue }
            $text = Adb-Sh ("head -c 262144 '" + $path + "'")
            if ($text -match 'No such file|Permission denied|Is a directory') {
                Write-Text $ns 404 'Not Found' 'text/plain; charset=utf-8' 'cannot read'
                continue
            }
            $trunc = 'false'
            $sizeRaw = (Adb-Sh ("stat -c %s '" + $path + "'")).Trim()
            if ($sizeRaw -match '^\d+$' -and [int64]$sizeRaw -gt 262144) { $trunc = 'true' }
            $json = '{"path":"' + (Json-Esc $path) + '","text":"' + (Json-Esc $text) + '","truncated":' + $trunc + '}'
            Write-Text $ns 200 'OK' 'application/json; charset=utf-8' $json
        }
        elseif ($routePath -eq '/api/download') {
            $path = Get-QueryValue $qs 'path'
            if (-not (Test-Path-Q $path)) { Write-Text $ns 400 'Bad Request' 'text/plain; charset=utf-8' 'bad path'; continue }
            $leaf = ($path -split '/')[-1]
            $local = Join-Path $tmpRoot ([guid]::NewGuid().ToString('N') + '.bin')
            & $Adb -s $Serial pull $path $local 2>&1 | Out-Null
            if (-not (Test-Path -LiteralPath $local)) {
                Write-Text $ns 404 'Not Found' 'text/plain; charset=utf-8' 'pull failed'
                continue
            }
            $bytes = [System.IO.File]::ReadAllBytes($local)
            Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue
            $fn = [uri]::EscapeDataString($leaf)
            Write-Resp $ns 200 'OK' 'application/octet-stream' $bytes @{ 'Content-Disposition' = "attachment; filename*=UTF-8''$fn" }
        }
        elseif ($routePath -eq '/api/upload' -and $method -eq 'POST') {
            $path = Get-QueryValue $qs 'path'
            $name = Get-QueryValue $qs 'name'
            if (-not (Test-Path-Q $path) -or -not $name -or $name.Contains('/') -or $name.Contains('..')) {
                Write-Text $ns 400 'Bad Request' 'text/plain; charset=utf-8' 'bad target'; continue
            }
            if ($bodyBytes.Length -gt 500MB) { Write-Text $ns 413 'Payload Too Large' 'text/plain; charset=utf-8' 'too large'; continue }
            $local = Join-Path $tmpRoot ([guid]::NewGuid().ToString('N') + '.up')
            [System.IO.File]::WriteAllBytes($local, $bodyBytes)
            $dest = $path.TrimEnd('/') + '/' + $name
            $push = & $Adb -s $Serial push $local $dest 2>&1 | Out-String
            Remove-Item -LiteralPath $local -Force -ErrorAction SilentlyContinue
            if ($push -match 'error|failed') {
                Write-Text $ns 500 'Internal Server Error' 'text/plain; charset=utf-8' (Json-Esc $push)
                continue
            }
            Write-Text $ns 200 'OK' 'application/json; charset=utf-8' '{"ok":true}'
        }
        elseif ($routePath -eq '/api/mkdir' -and $method -eq 'POST') {
            $path = Get-QueryValue $qs 'path'
            if (-not (Test-Path-Q $path)) { Write-Text $ns 400 'Bad Request' 'text/plain; charset=utf-8' 'bad path'; continue }
            $out = Adb-Sh ("mkdir -p '" + $path + "'")
            if ($out -match 'denied|Read-only|error') { Write-Text $ns 500 'Internal Server Error' 'text/plain; charset=utf-8' (Json-Esc $out); continue }
            Write-Text $ns 200 'OK' 'application/json; charset=utf-8' '{"ok":true}'
        }
        elseif ($routePath -eq '/api/delete' -and $method -eq 'POST') {
            $path = Get-QueryValue $qs 'path'
            if (-not (Test-Path-Q $path) -or $path -eq '/') { Write-Text $ns 400 'Bad Request' 'text/plain; charset=utf-8' 'bad path'; continue }
            $out = Adb-Sh ("rm -rf '" + $path + "'")
            if ($out -match 'denied|Read-only|error') { Write-Text $ns 500 'Internal Server Error' 'text/plain; charset=utf-8' (Json-Esc $out); continue }
            Write-Text $ns 200 'OK' 'application/json; charset=utf-8' '{"ok":true}'
        }
        else {
            Write-Text $ns 404 'Not Found' 'text/plain; charset=utf-8' 'not found'
        }
    } catch {
        Write-SrvLog ("REQ-FAIL " + $_.Exception.Message)
    } finally {
        if ($ns) { try { $ns.Close() } catch { } }
        if ($client) { try { $client.Close() } catch { } }
    }
}

try { $listener.Stop() } catch { }
Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue
Write-SrvLog 'STOP'
