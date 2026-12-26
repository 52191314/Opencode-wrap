@echo off
rem opencode-ovpn: launch OpenCode routed through the userspace OpenVPN proxy (127.0.0.1:18981).
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\ovpn\opencode_ovpn.ps1" %*
exit /b %ERRORLEVEL%
