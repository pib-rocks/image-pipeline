@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0delete-pib-image.ps1" "%~1" "%~2" "%~3"
set "RESULT=%ERRORLEVEL%"
echo Press any key to close this window.
pause >nul
exit /b %RESULT%
