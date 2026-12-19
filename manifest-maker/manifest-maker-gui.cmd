@echo off
setlocal
where pwsh >nul 2>nul
if errorlevel 1 (
  echo PowerShell 7 is required. Install it with: scoop install main/pwsh
  pause
  exit /b 1
)
start "" conhost.exe --headless pwsh.exe -STA -NoProfile -ExecutionPolicy Bypass -File "%~dp0manifest-maker-gui.ps1"
exit /b 0
