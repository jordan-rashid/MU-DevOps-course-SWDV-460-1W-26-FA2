@echo off
REM SWDV 460 - status the AWS environment. Settings come from swdv460.config.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\swdv460.ps1" status
echo.
pause
exit /b %ERRORLEVEL%
