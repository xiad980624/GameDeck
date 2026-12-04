@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0RoomControl.ps1" -ConfigPath "%~dp0config.local.json" -Action Enter
set "room_exit=%errorlevel%"
if not "%room_exit%"=="0" pause
exit /b %room_exit%
