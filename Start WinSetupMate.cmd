@echo off
setlocal
cd /d "%~dp0"
title WinSetupMate launcher
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0WinSetupMate.ps1"
set "WINSETUPMATE_EXIT=%ERRORLEVEL%"
if not "%WINSETUPMATE_EXIT%"=="0" (
    echo.
    echo WinSetupMate finished with error code %WINSETUPMATE_EXIT%.
    echo Check the log in %%ProgramData%%\WinSetupMate\Logs.
    pause
)
exit /b %WINSETUPMATE_EXIT%
