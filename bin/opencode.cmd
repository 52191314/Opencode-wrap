@echo off
rem opencode shim: launches OpenCode GUI (or CLI subcommands) natively by default;
rem activates DEMON mode for OpenCode GUI & CLI when -demon is passed.
rem The gateway auto-routes through the repo's userspace OpenVPN wrapper unless -direct is passed.
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0..\shim\opencode_gateway.ps1" %*
exit /b %ERRORLEVEL%
