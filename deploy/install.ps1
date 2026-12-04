# ============================================================================
# deploy/install.ps1 —— 安装器兼容入口
#
# 正式实现是 tools/install.ps1（PC 侧安装器）。
# 这里存在的理由：
#   1. 打包后的安装包内层级是 deploy/ 与 tools/ 并列，用户可能直接跑 deploy\install.ps1；
#   2. tests/deploy/Accept-Deploy.ps1 约定"deploy/ 正式部署器交付后自动接管"，
#      它探测的就是本文件；-SelfTest 会跑部署器自测套件（与验收同一组断言）。
#
# 用法：
#   powershell -NoProfile -ExecutionPolicy Bypass -File deploy\install.ps1            # 等同 tools\install.ps1
#   ... -SelfTest                                                                     # 跑部署器自测（SIM，不需要真机）
#   ... -DryRun                                                                       # 只预检不落盘
# ============================================================================
[CmdletBinding()]
param(
    [switch]$SelfTest,
    [string]$Serial = '',
    [string]$AdbPath = '',
    [string]$Manifest = '',
    [string]$Root = '',
    [int]$Seq = 0,
    [string]$BuildId = '',
    [string]$OutDir = '',
    [string]$SimDeviceRoot = '',
    [switch]$NoSelfCheck,
    [switch]$NoVerify,
    [switch]$Start,
    [switch]$Force,
    [switch]$DryRun,
    [switch]$Sim,
    [switch]$SkipGenerate,
    [switch]$VerboseLog
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\common.ps1')
$repo = Get-OkRepoRoot
$hostExe = Get-OkPowerShellHost

$target = if ($SelfTest) { Join-Path $repo 'deploy\selftest\run-selftest.ps1' } else { Join-Path $repo 'tools\install.ps1' }
if (-not (Test-Path -LiteralPath $target)) {
    [Console]::Error.WriteLine("[deploy/install.ps1] 找不到目标脚本: $target")
    exit 3
}

# 透传参数（显式构造，避免 PS 5.1 的 splatting 与 switch 语义差异）
$cli = New-Object System.Collections.Generic.List[string]
$forward = [ordered]@{
    Serial = $Serial; AdbPath = $AdbPath; Manifest = $Manifest; Root = $Root
    BuildId = $BuildId; OutDir = $OutDir; SimDeviceRoot = $SimDeviceRoot
}
foreach ($k in $forward.Keys) {
    $v = $forward[$k]
    if ($null -ne $v -and [string]$v -ne '') { $cli.Add("-$k"); $cli.Add([string]$v) }
}
if ($Seq -gt 0) { $cli.Add('-Seq'); $cli.Add([string]$Seq) }
if (-not $SelfTest) {
    if ($NoSelfCheck) { $cli.Add('-NoSelfCheck') }
    if ($NoVerify) { $cli.Add('-NoVerify') }
    if ($Start) { $cli.Add('-Start') }
    if ($Force) { $cli.Add('-Force') }
    if ($DryRun) { $cli.Add('-DryRun') }
    if ($Sim) { $cli.Add('-Sim') }
    if ($SkipGenerate) { $cli.Add('-SkipGenerate') }
    if ($VerboseLog) { $cli.Add('-Verbose') }
} else {
    if ($Sim) { $cli.Add('-Sim') }
}

$argv = New-Object System.Collections.Generic.List[string]
foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $target)) { $argv.Add($a) }
foreach ($a in $cli) { $argv.Add($a) }

$r = Invoke-OkProcess -FilePath $hostExe -Arguments $argv.ToArray() -TimeoutSec 1800
if ($r.Output) { [Console]::Out.Write($r.Output) }
if ($r.Error) { [Console]::Error.Write($r.Error) }
exit $r.ExitCode
