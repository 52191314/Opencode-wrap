@echo off
rem opencode-warp: launch OpenCode routed through the Cloudflare WARP local proxy (127.0.0.1:40000),
rem with automatic fallback to userspace OpenVPN when the WARP PoP is quota-limited.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\warp\opencode_warp.ps1" %*
exit /b %ERRORLEVEL%
