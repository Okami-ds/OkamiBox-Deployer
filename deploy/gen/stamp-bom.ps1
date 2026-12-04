# ============================================================================
# deploy/gen/stamp-bom.ps1  (ASCII only on purpose: this file must be parseable
# by Windows PowerShell 5.1 even before it has a UTF-8 BOM.)
#
# Why: Windows PowerShell 5.1 decodes a script as ANSI unless the file starts
# with a UTF-8 BOM. Scripts in this repo contain Chinese text, so every .ps1
# must carry a BOM. This bootstrap file therefore stays pure ASCII and only
# rewrites the leading three bytes of other scripts.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File deploy\gen\stamp-bom.ps1
# ============================================================================
[CmdletBinding()]
param(
    [string[]]$Root = @('deploy', 'tools')
)

$ErrorActionPreference = 'Stop'
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
$changed = 0
$failed = 0

foreach ($r in $Root) {
    $base = Join-Path $repo $r
    if (-not (Test-Path -LiteralPath $base)) { continue }
    $files = Get-ChildItem -LiteralPath $base -Recurse -File -Filter '*.ps1'
    foreach ($f in $files) {
        try {
            $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
            $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
            if ($hasBom) { continue }
            $text = [System.IO.File]::ReadAllText($f.FullName, $utf8NoBom)
            [System.IO.File]::WriteAllText($f.FullName, $text, $utf8Bom)
            $changed++
            Write-Host ("stamped BOM: " + $f.FullName)
        } catch {
            $failed++
            [Console]::Error.WriteLine(("FAILED: " + $f.FullName + " : " + $_.Exception.Message))
        }
    }
}
Write-Host ("stamp-bom: changed=$changed failed=$failed")
if ($failed -gt 0) { exit 1 }
exit 0
