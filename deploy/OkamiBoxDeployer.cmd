@echo off
rem ---------------------------------------------------------------
rem  OkamiBox PC deployer launcher.
rem  Keep this file ASCII-only: cmd.exe owns the console encoding.
rem  The real UI lives in ui\Deployer.ps1 (WPF, PowerShell 5.1).
rem ---------------------------------------------------------------
setlocal
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
if not exist "%PS%" set "PS=powershell.exe"
start "" "%PS%" -NoProfile -STA -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0ui\Deployer.ps1"
exit /b 0
