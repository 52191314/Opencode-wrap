@echo off
rem opencode-wrap: alias for opencode-warp (Cloudflare WARP wrapper + OVPN failover).
call "%~dp0opencode-warp.cmd" %*
exit /b %ERRORLEVEL%
