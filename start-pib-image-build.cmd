@echo off
setlocal

set "LAUNCHER=%~dp0start-pib-image-build.ps1"
if not exist "%LAUNCHER%" (
    echo ERROR: Image pipeline launcher was not found: "%LAUNCHER%"
    pause
    exit /b 2
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%LAUNCHER%" %*
set "PIPELINE_EXIT_CODE=%ERRORLEVEL%"
if not "%PIPELINE_EXIT_CODE%"=="0" (
    echo.
    echo ERROR: Image pipeline launcher exited with code %PIPELINE_EXIT_CODE%.
) else (
    echo.
    echo Image pipeline completed successfully.
)
echo Press any key to close this window.
pause >nul
exit /b %PIPELINE_EXIT_CODE%
