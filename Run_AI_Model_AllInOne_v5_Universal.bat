@echo off
setlocal
title AI Model All-in-One v5 - Universal Launcher
set "SCRIPT=%~dp0AI_Model_AllInOne_Abliterated_Uncensored_Unhinged_ONLY_v5_Universal.ps1"

if not exist "%SCRIPT%" (
    echo ERROR: PowerShell script not found:
    echo "%SCRIPT%"
    echo Keep this BAT file in the same folder as the PS1 file.
    pause
    exit /b 1
)

echo Starting the downloader with a process-only execution policy bypass...
echo This does not change the computer's permanent PowerShell policy.
echo.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%SCRIPT%"
set "EXITCODE=%ERRORLEVEL%"
echo.
if not "%EXITCODE%"=="0" echo Script exited with code %EXITCODE%.
pause
exit /b %EXITCODE%
