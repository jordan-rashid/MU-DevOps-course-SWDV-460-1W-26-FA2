@echo off
REM SWDV 460 - collect proof and screenshots again into the proof folder.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\swdv460.ps1" proof
echo.
pause
