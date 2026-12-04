@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0RoomControl.ps1" -ConfigPath "%~dp0config.local.json" -Action Status
set "room_exit=%errorlevel%"
pause
exit /b %room_exit%
