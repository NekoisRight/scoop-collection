@echo off
setlocal
where pwsh >nul 2>nul
if errorlevel 1 (
  echo PowerShell 7 is required. Install it with: scoop install main/pwsh
  exit /b 1
)
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0manifest-maker.ps1" %*
exit /b %ERRORLEVEL%
