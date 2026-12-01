@echo off
setlocal
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0Copia-GitHub.ps1"
set "copia_resultado=%ERRORLEVEL%"
echo.
pause
exit /b %copia_resultado%
