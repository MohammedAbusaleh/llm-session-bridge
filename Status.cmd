@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0ClaudeSessionBridge.ps1" status
echo.
pause
