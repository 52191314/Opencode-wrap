@echo off
rem One-command installer wrapper: double-click or run `install.cmd [options]` from the repo root.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
exit /b %ERRORLEVEL%
