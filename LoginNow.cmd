@echo off
rem  Manual campus-network login. Double-click this when you want to force a login.
rem  (Setup wizard: run setup.ps1 once before using this.)
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0campus-net.ps1" -Login -Force
echo.
echo --- Log file: %~dp0campus-net.log
pause
