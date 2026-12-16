@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ClaudeSessionBridge.ps1" uninstall
echo.
pause
