@echo off
chcp 65001 >nul
setlocal
where pwsh >nul 2>nul
if %errorlevel%==0 (set "PS=pwsh.exe") else (set "PS=powershell.exe")
echo 正在检查久序 Supabase 后端...
"%PS%" -NoProfile -ExecutionPolicy Bypass -File "%~dp0keepalive.ps1"
echo.
pause
