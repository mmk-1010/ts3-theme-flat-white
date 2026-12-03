@echo off
setlocal DisableDelayedExpansion
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0Update-Flat.ps1" %*
set "result=%errorlevel%"
if "%~1"=="" pause
exit /b %result%
