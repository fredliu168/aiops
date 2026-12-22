@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -STA -ExecutionPolicy RemoteSigned -File "%~dp0Manage.ps1" -Action Uninstall
set "rc=%ERRORLEVEL%"
if not "%rc%"=="0" pause
exit /b %rc%
