# ============================================================================
# deploy/gen/generate.ps1 —— 从 deploy/manifest.json 生成落点表
#
#   生成：deploy/gen/generated/install-manifest.g.ps1   （install.ps1 / rollback.ps1 读）
#         deploy/gen/generated/install-manifest.g.sh    （设备侧脚本读，也会被推到设备）
#
# 规则：生成物内容只依赖清单内容（不写时间戳），因此重复运行是幂等的；
#       内容相同则不落盘（不改 mtime），-Check 模式只校验不写。
# ============================================================================
[CmdletBinding()]
param(
    [string]$ManifestPath,
    [string]$OutDir,
    [switch]$Check,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\common.ps1')

$GEN_HEADER_PS1 = @'
# ============================================================================
# 自动生成，勿手改。
# 来源：deploy/manifest.json（唯一清单源）+ deploy/gen/generate.ps1
# 改文件列表/目标路径/权限：只改 manifest.json，然后重新生成：
#     powershell -NoProfile -ExecutionPolicy Bypass -File deploy\gen\generate.ps1
# ============================================================================
'@

$GEN_HEADER_SH = @'
# ============================================================================
# 自动生成，勿手改。
# 来源：deploy/manifest.json（唯一清单源）+ deploy/gen/generate.ps1
# 设备侧脚本（deploy-apply.sh / deploy-rollback.sh）source 本文件取落点表。
# ============================================================================
'@

function ConvertTo-PsLiteral {
    param([AllowEmptyString()][string]$S)
    if ($null -eq $S) { return "''" }
    return "'" + ($S -replace "'", "''") + "'"
}

function ConvertTo-PsBool { param([bool]$B) if ($B) { return '$true' } else { return '$false' } }

function ConvertTo-PsArray {
    param([object[]]$Items)
    if (-not $Items -or $Items.Count -eq 0) { return '@()' }
    $parts = foreach ($i in $Items) { ConvertTo-PsLiteral ([string]$i) }
    return '@(' + ($parts -join ', ') + ')'
}

function ConvertTo-PsNestedArray {
    param([object[]]$Items)
    if (-not $Items -or $Items.Count -eq 0) { return '@()' }
    $parts = foreach ($i in $Items) { ConvertTo-PsArray @($i) }
    return '@(' + ($parts -join ', ') + ')'
}

function ConvertTo-ShLiteral {
    param([AllowEmptyString()][string]$S)
    if ($null -eq $S) { return "''" }
    return "'" + ($S -replace "'", "'\''") + "'"
}

function ConvertTo-ShVarSuffix {
    param([Parameter(Mandatory)][string]$S)
    return (($S -creplace '([a-z0-9])([A-Z])', '$1_$2').ToUpperInvariant())
}

function New-OkGeneratedPs1 {
    param([Parameter(Mandatory)]$Manifest, [string]$Sha)

    $j = $Manifest.Json
    $product = Get-OkProp $j 'product'
    $build = Get-OkProp $j 'build'
    $device = Get-OkProp $j 'device'
    $paths = Get-OkProp $j 'paths'
    $services = Get-OkProp $j 'services'
    $selfCheck = Get-OkProp $j 'selfCheck'
    $idem = Get-OkProp $j 'idempotency'
    $root = [string](Get-OkProp $paths 'root' '/blackbox/okamibox')

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine($GEN_HEADER_PS1.TrimEnd())
    [void]$sb.AppendLine('# manifest-sha256: ' + $Sha)
    [void]$sb.AppendLine('# manifest-revision: ' + [string](Get-OkProp $j 'manifestRevision' 0))
    [void]$sb.AppendLine('$OkGenerated = @{')
    [void]$sb.AppendLine('    Schema = 1')
    [void]$sb.AppendLine('    ManifestSha256 = ' + (ConvertTo-PsLiteral $Sha))
    [void]$sb.AppendLine('    ManifestRevision = ' + [string](Get-OkProp $j 'manifestRevision' 0))
    [void]$sb.AppendLine('    GeneratedBy = ''deploy/gen/generate.ps1''')
    [void]$sb.AppendLine('    Product = @{')
    foreach ($k in @('id', 'name', 'displayName', 'author', 'channel', 'productVersion')) {
        [void]$sb.AppendLine(('        {0} = {1}' -f (ConvertTo-OkKey $k), (ConvertTo-PsLiteral ([string](Get-OkProp $product $k '')))))
    }
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    Build = @{')
    foreach ($k in @('target', 'buildIdSource', 'artifactDir')) {
        [void]$sb.AppendLine(('        {0} = {1}' -f (ConvertTo-OkKey $k), (ConvertTo-PsLiteral ([string](Get-OkProp $build $k '')))))
    }
    $primaryEntry = @(Get-OkProp $j 'files' @()) | Where-Object { (Get-OkProp $_ 'id') -eq 'bin.okamibox' } | Select-Object -First 1
    $primarySrc = [string](Get-OkProp $primaryEntry 'src' '')
    [void]$sb.AppendLine('        PrimaryBinary = ' + (ConvertTo-PsLiteral $primarySrc))
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    Device = @{')
    [void]$sb.AppendLine('        Models = ' + (ConvertTo-PsArray @(Get-OkProp $device 'models' @())))
    [void]$sb.AppendLine('        ModelProps = ' + (ConvertTo-PsArray @(Get-OkProp $device 'modelProps' @())))
    [void]$sb.AppendLine('        Abi = ' + (ConvertTo-PsLiteral ([string](Get-OkProp $device 'abi' 'aarch64'))))
    [void]$sb.AppendLine('        MinFreeBytes = ' + [string](Get-OkProp $device 'minFreeBytes' 16777216))
    [void]$sb.AppendLine('        RequiredTools = ' + (ConvertTo-PsArray @(Get-OkProp $device 'requiredTools' @())))
    [void]$sb.AppendLine('        OptionalTools = ' + (ConvertTo-PsArray @(Get-OkProp $device 'optionalTools' @())))
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    Paths = @{')
    [void]$sb.AppendLine('        Root = ' + (ConvertTo-PsLiteral $root))
    foreach ($p in $paths.PSObject.Properties) {
        if ($p.Name -eq 'root' -or $p.Name -eq 'mirrorCandidates' -or $p.Name -eq 'mirrorSubdir') { continue }
        $v = Expand-OkTemplate -Template ([string]$p.Value) -Root $root
        [void]$sb.AppendLine(('        {0} = {1}' -f (ConvertTo-OkKey $p.Name), (ConvertTo-PsLiteral $v)))
    }
    [void]$sb.AppendLine('        MirrorCandidates = ' + (ConvertTo-PsArray @(Get-OkProp $paths 'mirrorCandidates' @())))
    [void]$sb.AppendLine('        MirrorSubdir = ' + (ConvertTo-PsLiteral ([string](Get-OkProp $paths 'mirrorSubdir' 'okamibox'))))
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    Services = @{')
    foreach ($svcKey in @('main', 'watchdog')) {
        $s = Get-OkProp $services $svcKey
        if (-not $s) { continue }
        [void]$sb.AppendLine(('        {0} = @{{' -f (ConvertTo-OkKey $svcKey)))
        [void]$sb.AppendLine('            Unit = ' + (ConvertTo-PsLiteral ([string](Get-OkProp $s 'unit' ''))))
        [void]$sb.AppendLine('            Optional = ' + (ConvertTo-PsBool ([bool](Get-OkProp $s 'optional' $false))))
        [void]$sb.AppendLine('            StopBeforeSwitch = ' + (ConvertTo-PsBool ([bool](Get-OkProp $s 'stopBeforeSwitch' $false))))
        [void]$sb.AppendLine('            StartAfterSwitch = ' + (ConvertTo-PsBool ([bool](Get-OkProp $s 'startAfterSwitch' $false))))
        [void]$sb.AppendLine('            ProbeArgv = ' + (ConvertTo-PsArray @(Get-OkProp $s 'probeArgv' @())))
        [void]$sb.AppendLine('            ProbeTimeoutSec = ' + [string](Get-OkProp $s 'probeTimeoutSec' 10))
        [void]$sb.AppendLine('        }')
    }
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    SelfCheck = @{')
    [void]$sb.AppendLine('        Argv = ' + (ConvertTo-PsArray @(Get-OkProp $selfCheck 'argv' @('--self-check'))))
    [void]$sb.AppendLine('        FallbackArgv = ' + (ConvertTo-PsNestedArray @(Get-OkProp $selfCheck 'fallbackArgv' @())))
    [void]$sb.AppendLine('        TimeoutSec = ' + [string](Get-OkProp $selfCheck 'timeoutSec' 20))
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    Idempotency = @{')
    [void]$sb.AppendLine('        CronAllowed = ' + (ConvertTo-PsBool ([bool](Get-OkProp $idem 'cronAllowed' $false))))
    [void]$sb.AppendLine('        BackupNaming = ' + (ConvertTo-PsLiteral ([string](Get-OkProp $idem 'backupNaming' '<prevSeq>'))))
    [void]$sb.AppendLine('    }')
    [void]$sb.AppendLine('    Files = @(')
    foreach ($f in @(Get-OkProp $j 'files' @())) {
        [void]$sb.AppendLine('        @{')
        foreach ($k in @('id', 'src', 'dst', 'base', 'mode', 'kind')) {
            [void]$sb.AppendLine(('            {0} = {1}' -f (ConvertTo-OkKey $k), (ConvertTo-PsLiteral ([string](Get-OkProp $f $k '')))))
        }
        [void]$sb.AppendLine('            Mirror = ' + (ConvertTo-PsBool ([bool](Get-OkProp $f 'mirror' $false))))
        [void]$sb.AppendLine('            Required = ' + (ConvertTo-PsBool ([bool](Get-OkProp $f 'required' $true))))
        [void]$sb.AppendLine('            Overwrite = ' + (ConvertTo-PsBool ([bool](Get-OkProp $f 'overwrite' $true))))
        [void]$sb.AppendLine('            PostActions = ' + (ConvertTo-PsArray @(Get-OkProp $f 'postActions' @())))
        [void]$sb.AppendLine('            AssertContains = ' + (ConvertTo-PsArray @(Get-OkProp $f 'assertContains' @())))
        [void]$sb.AppendLine('            AssertNotContains = ' + (ConvertTo-PsArray @(Get-OkProp $f 'assertNotContains' @())))
        [void]$sb.AppendLine('            Owner = ' + (ConvertTo-PsLiteral ([string](Get-OkProp $f 'owner' ''))))
        [void]$sb.AppendLine('        }')
    }
    [void]$sb.AppendLine('    )')
    [void]$sb.AppendLine('}')
    # 统一 LF：生成物在 git 与设备上都必须是 LF，且保证重复生成逐字节一致（幂等）
    return ($sb.ToString() -replace "`r`n", "`n")
}

function ConvertTo-OkKey {
    # camelCase -> PascalCase 键名（生成物里的 hashtable 键统一风格）
    param([Parameter(Mandatory)][string]$S)
    if ($S.Length -le 1) { return $S.ToUpperInvariant() }
    return $S.Substring(0, 1).ToUpperInvariant() + $S.Substring(1)
}

function New-OkGeneratedSh {
    param([Parameter(Mandatory)]$Manifest, [string]$Sha)

    $j = $Manifest.Json
    $product = Get-OkProp $j 'product'
    $build = Get-OkProp $j 'build'
    $device = Get-OkProp $j 'device'
    $paths = Get-OkProp $j 'paths'
    $services = Get-OkProp $j 'services'
    $selfCheck = Get-OkProp $j 'selfCheck'
    $idem = Get-OkProp $j 'idempotency'
    $root = [string](Get-OkProp $paths 'root' '/blackbox/okamibox')
    $primaryEntry = @(Get-OkProp $j 'files' @()) | Where-Object { (Get-OkProp $_ 'id') -eq 'bin.okamibox' } | Select-Object -First 1

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('#!/bin/sh')
    [void]$sb.AppendLine($GEN_HEADER_SH.TrimEnd())
    [void]$sb.AppendLine('set -eu')
    [void]$sb.AppendLine('OK_GEN_SCHEMA=1')
    [void]$sb.AppendLine('OK_GEN_MANIFEST_SHA256=' + (ConvertTo-ShLiteral $Sha))
    [void]$sb.AppendLine('OK_GEN_MANIFEST_REVISION=' + [string](Get-OkProp $j 'manifestRevision' 0))
    [void]$sb.AppendLine('OK_GEN_PRODUCT_ID=' + (ConvertTo-ShLiteral ([string](Get-OkProp $product 'id' 'okamibox'))))
    [void]$sb.AppendLine('OK_GEN_PRODUCT_NAME=' + (ConvertTo-ShLiteral ([string](Get-OkProp $product 'name' 'OkamiBox'))))
    [void]$sb.AppendLine('OK_GEN_CHANNEL=' + (ConvertTo-ShLiteral ([string](Get-OkProp $product 'channel' 'dev'))))
    [void]$sb.AppendLine('OK_GEN_BUILD_ID_SOURCE=' + (ConvertTo-ShLiteral ([string](Get-OkProp $build 'buildIdSource' 'build/BUILD_ID'))))
    [void]$sb.AppendLine('OK_GEN_PRIMARY_BINARY=' + (ConvertTo-ShLiteral ([string](Get-OkProp $primaryEntry 'src' 'build/okamibox'))))
    [void]$sb.AppendLine('OK_GEN_ROOT=' + (ConvertTo-ShLiteral $root))
    foreach ($p in $paths.PSObject.Properties) {
        if ($p.Name -eq 'root') { continue }
        if ($p.Name -eq 'mirrorCandidates') { continue }
        if ($p.Name -eq 'mirrorSubdir') { continue }
        $v = Expand-OkTemplate -Template ([string]$p.Value) -Root $root
        [void]$sb.AppendLine('OK_GEN_' + (ConvertTo-ShVarSuffix $p.Name) + '=' + (ConvertTo-ShLiteral $v))
    }
    [void]$sb.AppendLine('OK_GEN_MIRROR_SUBDIR=' + (ConvertTo-ShLiteral ([string](Get-OkProp $paths 'mirrorSubdir' 'okamibox'))))
    [void]$sb.AppendLine('OK_GEN_MIRROR_CANDIDATES=' + (ConvertTo-ShLiteral ((@(Get-OkProp $paths 'mirrorCandidates' @())) -join ' ')))
    [void]$sb.AppendLine('OK_GEN_DEVICE_MODELS=' + (ConvertTo-ShLiteral ((@(Get-OkProp $device 'models' @())) -join ' ')))
    [void]$sb.AppendLine('OK_GEN_MIN_FREE_BYTES=' + [string](Get-OkProp $device 'minFreeBytes' 16777216))
    [void]$sb.AppendLine('OK_GEN_WAYLAND_ENV=' + (ConvertTo-ShLiteral ([string](Get-OkProp $device 'waylandEnv' ''))))
    foreach ($svcKey in @('main', 'watchdog')) {
        $s = Get-OkProp $services $svcKey
        if (-not $s) { continue }
        $up = 'OK_GEN_SVC_' + (ConvertTo-ShVarSuffix $svcKey) + '_'
        [void]$sb.AppendLine($up + 'UNIT=' + (ConvertTo-ShLiteral ([string](Get-OkProp $s 'unit' ''))))
        [void]$sb.AppendLine($up + 'OPTIONAL=' + $(if ([bool](Get-OkProp $s 'optional' $false)) { '1' } else { '0' }))
        [void]$sb.AppendLine($up + 'STOP=' + $(if ([bool](Get-OkProp $s 'stopBeforeSwitch' $false)) { '1' } else { '0' }))
        [void]$sb.AppendLine($up + 'START=' + $(if ([bool](Get-OkProp $s 'startAfterSwitch' $false)) { '1' } else { '0' }))
        [void]$sb.AppendLine($up + 'PROBE=' + (ConvertTo-ShLiteral ((@(Get-OkProp $s 'probeArgv' @())) -join ' ')))
        [void]$sb.AppendLine($up + 'PROBE_TIMEOUT=' + [string](Get-OkProp $s 'probeTimeoutSec' 10))
    }
    [void]$sb.AppendLine('OK_GEN_SELFCHECK_ARGV=' + (ConvertTo-ShLiteral ((@(Get-OkProp $selfCheck 'argv' @('--self-check'))) -join ' ')))
    [void]$sb.AppendLine('OK_GEN_SELFCHECK_TIMEOUT=' + [string](Get-OkProp $selfCheck 'timeoutSec' 20))
    [void]$sb.AppendLine('OK_GEN_SELFCHECK_CRASH_WARN=' + $(if ([bool](Get-OkProp $selfCheck 'crashIsWarn' $false)) { '1' } else { '0' }))
    [void]$sb.AppendLine('OK_GEN_SELFCHECK_CRASH_SIGNALS=' + (ConvertTo-ShLiteral ((@(Get-OkProp $selfCheck 'crashSignals' @())) -join ' ')))
    [void]$sb.AppendLine('OK_GEN_SELFCHECK_CRASH_REQUIRES=' + (ConvertTo-ShLiteral ([string](Get-OkProp $selfCheck 'crashWarnRequires' ''))))
    [void]$sb.AppendLine('OK_GEN_CRON_ALLOWED=' + $(if ([bool](Get-OkProp $idem 'cronAllowed' $false)) { '1' } else { '0' }))
    [void]$sb.AppendLine('# 文件表（顺序即安装顺序）：id|dst|base|mode|kind|mirror|required|overwrite|postActions')
    [void]$sb.AppendLine("OK_GEN_FILES='")
    foreach ($f in @(Get-OkProp $j 'files' @())) {
        $post = (@(Get-OkProp $f 'postActions' @())) -join ','
        $line = '{0}|{1}|{2}|{3}|{4}|{5}|{6}|{7}|{8}' -f `
            (Get-OkProp $f 'id'), (Get-OkProp $f 'dst'), (Get-OkProp $f 'base'), (Get-OkProp $f 'mode'), (Get-OkProp $f 'kind'), `
            $(if ([bool](Get-OkProp $f 'mirror' $false)) { '1' } else { '0' }), `
            $(if ([bool](Get-OkProp $f 'required' $true)) { '1' } else { '0' }), `
            $(if ([bool](Get-OkProp $f 'overwrite' $true)) { '1' } else { '0' }), `
            $post
        [void]$sb.AppendLine($line)
    }
    [void]$sb.Append("'" + "`n")
    [void]$sb.AppendLine('# 自检：生成物残缺时立即中断（BRIEF §6.2 静默失败分解）')
    [void]$sb.AppendLine('if [ -z "${OK_GEN_SCHEMA:-}" ] || [ "$OK_GEN_SCHEMA" != "1" ] || [ -z "${OK_GEN_ROOT:-}" ] || [ -z "${OK_GEN_FILES:-}" ]; then')
    [void]$sb.AppendLine('    echo "install-manifest: 生成物损坏（schema/root/files 缺失），拒绝继续" >&2')
    [void]$sb.AppendLine('    exit 3')
    [void]$sb.AppendLine('fi')
    return ($sb.ToString() -replace "`r`n", "`n")
}
function Write-OkGeneratedFile {
    param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Content, [switch]$Bom)
    $exists = Test-Path -LiteralPath $Path -PathType Leaf
    if ($exists) {
        $old = [System.IO.File]::ReadAllText($Path, (Get-OkUtf8NoBom))
        $old = $old.TrimStart([char]0xFEFF)
        if ($old -ceq $Content) { return 'unchanged' }
        if ($Check) { return 'stale' }
    } elseif ($Check) {
        return 'missing'
    }
    if (-not $Check) {
        Write-OkTextFile -Path $Path -Text $Content -Bom:$Bom
    }
    if ($exists) { return 'updated' } else { return 'created' }
}

# --- main --------------------------------------------------------------------
$exitCode = 0
try {
    Set-OkStepTotal 3
    Enter-OkStep 'gen.load' -Detail '读取并校验 deploy\manifest.json'
    $manifest = Get-OkManifest -Path $ManifestPath
    $sha = $manifest.Sha256
    $json = $manifest.Json
    $fileCount = @(Get-OkProp $json 'files' @()).Count
    Write-OkLog info ("清单 OK：{0} 个文件条目，sha256={1}…" -f $fileCount, $sha.Substring(0, 12))

    Enter-OkStep 'gen.render' -Detail '渲染落点表（PS1 + SH）'
    $ps1Text = New-OkGeneratedPs1 -Manifest $manifest -Sha $sha
    $shText = New-OkGeneratedSh -Manifest $manifest -Sha $sha

    Enter-OkStep 'gen.write' -Detail '写入 deploy\gen\generated\（内容相同则不动）'
    $targets = Get-OkGeneratedPaths -RepoRoot (Get-OkRepoRoot) -OutDir $OutDir
    $st1 = Write-OkGeneratedFile -Path $targets.Ps1 -Content $ps1Text -Bom
    $st2 = Write-OkGeneratedFile -Path $targets.Sh -Content $shText
    Write-OkLog info ("{0} : {1}" -f (Split-Path $targets.Ps1 -Leaf), $st1)
    Write-OkLog info ("{0} : {1}" -f (Split-Path $targets.Sh -Leaf), $st2)

    if ($Check) {
        $bad = @()
        if ($st1 -ne 'unchanged') { $bad += "$($targets.Ps1) : $st1" }
        if ($st2 -ne 'unchanged') { $bad += "$($targets.Sh) : $st2" }
        if ($bad.Count -gt 0) {
            Throw-OkFailure -Message ('落点表与清单不一致：' + ($bad -join '; ')) -File $targets.Ps1 -Expect '生成物与 manifest.json 同步' -Actual ($bad -join '; ') -ExitCode $script:OkExit.Manifest -Remedy '运行 deploy\gen\generate.ps1 重新生成'
        }
        Write-OkLog info 'Check 通过：生成物与清单一致'
    }
} catch {
    $f = Get-OkFailureFromError $_
    Write-OkFailureReport $f
    $exitCode = $f.ExitCode
}
exit $exitCode
