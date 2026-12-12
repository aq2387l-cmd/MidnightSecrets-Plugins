@echo off
setlocal
where pwsh.exe >nul 2>nul
if errorlevel 1 (
    echo PowerShell 7.4 or newer is required.
    if "%~1"=="" pause
    exit /b 1
)
pwsh.exe -NoProfile -File "%~dp0scripts\PublishUpdate.ps1" %*
set "PUBLISH_EXIT=%ERRORLEVEL%"
if "%~1"=="" pause
exit /b %PUBLISH_EXIT%
