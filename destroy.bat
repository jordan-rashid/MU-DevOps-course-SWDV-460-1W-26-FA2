@echo off
REM SWDV 460 - destroy the AWS environment. Settings come from swdv460.config.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\swdv460.ps1" destroy
echo.
pause
exit /b %ERRORLEVEL%
