# Opencode-wrap

Unified OpenCode launcher repository combining:

- **opencode shim** (`bin/opencode.cmd` + `shim/opencode_gateway.ps1`): native OpenCode Desktop/CLI launcher with DEMON mode, per-turn middleware, prompt sanitization, and automatic forwarding through the repo's OpenVPN wrapper.
- **Opencode-wrap / opencode-warp** (`warp/opencode_warp.ps1`): Cloudflare WARP local-proxy launcher for OpenCode with WARP auto-rotation, quota probing, and automatic failover to userspace OpenVPN.
- **OpenCodeOVPN** (`ovpn/opencode_ovpn.ps1` + `ovpn/ovpn-autorotate.ts`): userspace OpenVPN (`ovpn_pool.exe`) launcher and OpenCode V2 quota/identity rotation plugin.

All components live in one tree and resolve their dependencies relative to the repository root, with legacy absolute paths kept only as fallbacks for existing installations.

## Download / public repo

- Repository: https://github.com/52191314/Opencode-wrap
- Release zip: https://github.com/52191314/Opencode-wrap/releases/download/v1.0.0/Opencode-wrap-v1.0.0.zip

Download and run the installer in one PowerShell command:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -Command "& { $z = Join-Path $env:TEMP 'Opencode-wrap-v1.0.0.zip'; $d = Join-Path $env:TEMP 'Opencode-wrap-install'; Invoke-WebRequest 'https://github.com/52191314/Opencode-wrap/releases/download/v1.0.0/Opencode-wrap-v1.0.0.zip' -OutFile $z -UseBasicParsing; if (Test-Path $d) { Remove-Item $d -Recurse -Force }; Expand-Archive $z $d -Force; & (Join-Path $d 'install.ps1') }"
```

Or clone and run:

```powershell
git clone https://github.com/52191314/Opencode-wrap.git
cd Opencode-wrap
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

## One-command install (Windows)

From the repo root (or double-click `install.cmd`):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1
```

The script requests UAC elevation automatically when WARP/OVPN setup is included. Run it from an elevated PowerShell prompt to avoid the second window.

What it configures for the current user:

- Prepends `<repo>\bin` to the User `PATH` (`opencode`, `opencode-ovpn`, `opencode-warp`, `opencode-wrap`).
- Copies `ovpn\ovpn-autorotate.ts` to `%USERPROFILE%\.config\opencode\plugins\ovpn-autorotate.ts` (or `DEMON_OPENCODE_CONFIG_DIR\plugins` when set) and sets User `OPENCODE_OVPN_DIR` to `<repo>\ovpn`.
- Installs Cloudflare WARP via `winget` when `warp-cli.exe` is missing, enables proxy mode on `127.0.0.1:40000`, connects, and registers/starts the `CloudflareWARP_AutoRotate` scheduled task pointing at this repo's `warp\warp_autorotate.ps1`. If WARP is already connected in the requested proxy mode and the task already points at this repo, the installer reuses them without elevation.
- When OVPN prerequisites are available, writes `ovpn\config.local.json` for the machine, persists `OPENCODE_OVPN_POOL_EXE` if the pool binary lives outside the repo, and registers/starts the `OpenCodeOVPN_Daemon` scheduled task.
- Writes an installation transcript to `install.log` (gitignored).

For OpenVPN routing, provide the external inputs explicitly:

```powershell
.\install.ps1 `
  -OvpnPoolExe "D:\vpn\ovpn_pool.exe" `
  -OvpnServersFile "D:\vpn\servers.json" `
  -OvpnEnvFile "D:\vpn\proton_openvpn.env"
```

Or place them at repo-local defaults: `ovpn\bin\ovpn_pool.exe`, `ovpn\servers.json`, and (for account `wg13`) `ovpn\wg13.env`. Without them the installer still configures the shim, plugin, PATH, and WARP, and reports that OVPN was skipped.

Options:

| Switch | Effect |
| --- | --- |
| `-SkipWarp` | Do not install/configure WARP or its scheduled task |
| `-SkipOvpn` | Do not configure OVPN or its scheduled task |
| `-SkipPath` | Do not modify User `PATH` |
| `-SkipOpenCodePlugin` | Do not copy `ovpn-autorotate.ts` |
| `-RestartOvpn` | Replace and restart a running `OpenCodeOVPN_Daemon` task that uses a different config (default leaves a running daemon untouched) |
| `-DryRun` | Print resolved paths and planned actions without changing anything |
| `-WarpProxyPort <n>` | WARP proxy port (default `40000`) |
| `-RotateIntervalSeconds <n>` | WARP rotation interval (default `300`) |
| `-OvpnAccount <name>` | Account key written into `ovpn\config.local.json` (default `wg13`) |

Verify after installation:

```powershell
opencode -demon-help
opencode-ovpn -status
opencode-warp -status
```

## Repository layout

```
bin/
  opencode.cmd          # opencode shim entrypoint (auto-routes via OVPN)
  opencode-ovpn.cmd     # OpenVPN-only entrypoint
  opencode-warp.cmd     # Cloudflare WARP wrapper entrypoint
  opencode-wrap.cmd     # alias for opencode-warp
install.ps1             # one-command installer for PATH, plugin, OVPN, and WARP
install.cmd             # cmd.exe wrapper for install.ps1
shim/
  opencode_gateway.ps1  # OpenCode GUI/CLI + DEMON launcher
  opencode_demon_plugin.ts  # DEMON v4.2 per-turn OpenCode plugin
  demon_v4_client.ps1   # DEMON sidecar client
  prompts/              # demon_{universal,systems,web,creative}.md
  scripts/demon_sanitizer.py
ovpn/
  opencode_ovpn.ps1     # userspace OpenVPN launcher / control CLI
  ovpn-autorotate.ts    # OpenCode V2 quota shield + IP rotation plugin
  config.json           # ovpn_pool runtime config (edit paths for your machine)
warp/
  opencode_warp.ps1     # WARP launcher + OVPN failover wrapper
  warp_autorotate.ps1   # WARP scheduled auto-rotation loop
  check_warp_quota.py   # 429 FreeUsageLimitError probe (exit 42 triggers OVPN failover)
  install_and_setup_warp.ps1
  setup_all_in_one.ps1  # backup + optional device spoofer + WARP install + auto-rotate task
  device_spoofer.ps1    # reversible Windows device-identity spoofer
```

## Usage

Add `bin\` to `PATH` (or call the `.cmd` files directly):

```powershell
# Stock OpenCode, routed through userspace OpenVPN by default
opencode

# OpenCode + DEMON v4.2 (GUI or CLI)
opencode -demon
opencode -demon run "inspect this repository"

# Force direct connection (skip automatic OVPN forwarding)
opencode -direct

# OpenVPN-only controls
opencode-ovpn
opencode-ovpn -demon
opencode-ovpn -rotate
opencode-ovpn -status
opencode-ovpn -stop

# Cloudflare WARP wrapper (auto-fails over to OpenVPN on quota 429)
opencode-warp
opencode-warp -demon
opencode-warp -rotate
opencode-warp -status
opencode-warp -stop
opencode-warp -force-warp
opencode-warp -dry-run

# Alias
opencode-wrap -demon
```

Inside an OpenCode session, the installed `ovpn-autorotate.ts` plugin adds `/rotate-ip` and `/ip`.

## Requirements

- Windows 10/11 with Windows PowerShell 5.1+ (PowerShell 7+ also works).
- OpenCode Desktop and/or `opencode-cli.exe` installed. Override paths with `OPENCODE_DESKTOP_PATH` / `OPENCODE_CLI_PATH`.
- For OpenVPN routing:
  - `ovpn_pool.exe` (default: `E:\02_Projects\Intra-farm\native_rust\ovpn_pool\target\release\ovpn_pool.exe`). Override with `OPENCODE_OVPN_POOL_EXE`.
  - `servers.json` and a ProtonVPN/gluetun-format `OPENVPN_USER` / `OPENVPN_PASSWORD` env file referenced by `ovpn/config.json`.
- For WARP routing:
  - Cloudflare WARP (`warp-cli.exe`) installed. Override with `WARP_CLI_PATH`.
  - Python 3 on `PATH` for `check_warp_quota.py` and the DEMON sanitizer.
- Optional: DEMON v4.2 sidecar at `http://127.0.0.1:8099` (override with `DEMON_V4_URL`). The shim falls back to static domain prompts when the sidecar is offline.

## Configuration

### `ovpn/config.json` and `ovpn/config.local.json`

`ovpn\config.json` is the tracked template/default. `.\install.ps1` writes `ovpn\config.local.json` (gitignored) when machine-specific paths differ; `ovpn\opencode_ovpn.ps1` prefers `OPENCODE_OVPN_CONFIG`, then `config.local.json`, then `config.json`.

Edit the machine-specific paths before first use (or pass them to `install.ps1`):

- `servers_file`: path to the gluetun-format `servers.json`.
- `state_dir`: relative path (`state`) resolved against the `ovpn/` directory when the daemon starts. Runtime state (`ovpn_pool_state.json`, `manual_epoch.json`) is written here and is gitignored.
- `accounts.<name>.env_file`: path to the OpenVPN credentials env file (kept outside the repo).
- `tunnels[].listen`: local proxy listener (`127.0.0.1:18981` by default).
- `control_listen`: local control API (`127.0.0.1:18980` by default).

### Environment overrides

| Variable | Purpose |
| --- | --- |
| `OPENCODE_OVPN_DIR` | OVPN data directory (defaults to repo `ovpn/`). Set automatically by the launchers; inherited by the installed plugin. |
| `OPENCODE_OVPN_CONFIG` | Override path to `config.json`. |
| `OPENCODE_OVPN_POOL_EXE` | Override path to `ovpn_pool.exe`. |
| `OPENCODE_OVPN_WRAPPER` | Override path to `opencode_ovpn.ps1` used by the shim. |
| `OPENCODE_GATEWAY_SCRIPT` | Override path to `opencode_gateway.ps1` used by the wrappers. |
| `OPENCODE_OVPN_CONTROL` / `OPENCODE_OVPN_CONTROL_PORT` | OVPN control API URL/port. |
| `OPENCODE_OVPN_PROXY_PORT` | OVPN proxy port (default `18981`). |
| `OPENCODE_PROXY_MODE` | `ovpn` or `warp` (set by the launchers). |
| `WARP_CLI_PATH` | Override path to `warp-cli.exe`. |
| `WARP_PROXY_PORT` | WARP local proxy port (default `40000`). |
| `OPENCODE_DB_PATH` | OpenCode SQLite database used by `check_warp_quota.py` (default `~/.local/share/opencode/opencode.db`). |
| `OPENCODE_DESKTOP_PATH` / `OPENCODE_CLI_PATH` | Override OpenCode Desktop / CLI executables. |
| `DEMON_V4_URL` | DEMON v4.2 sidecar base URL (default `http://127.0.0.1:8099`). |
| `DEMON_OPENCODE_CONFIG_DIR` | Override OpenCode config directory (default `~/.config/opencode`). |

## How the pieces connect

1. `bin/opencode.cmd` runs `shim/opencode_gateway.ps1`.
2. Unless `-direct` or a metadata-only flag is passed, `opencode_gateway.ps1` forwards to `ovpn/opencode_ovpn.ps1`.
3. `opencode_ovpn.ps1` starts/verifies the `ovpn_pool` daemon, installs `ovpn-autorotate.ts` into `~/.config/opencode/plugins/`, binds OpenCode's background service to the local OVPN proxy, and calls `opencode_gateway.ps1` with `OPENCODE_GATEWAY_PROXIED=1`.
4. `warp/opencode_warp.ps1` ensures the WARP service, local proxy, and `CloudflareWARP_AutoRotate` scheduled task are running. Before launching OpenCode it probes `opencode.ai` through the WARP proxy; a 429 free-limit response (exit 42) makes it hand off to `opencode_ovpn.ps1` automatically unless `-force-warp` is set.
5. Both launchers set `OPENCODE_OVPN_DIR` and the proxy environment, install `ovpn-autorotate.ts`, and forward arguments (`-demon`, `run`, etc.) to the gateway. For CLI subcommands, proxy env vars are cleared for loopback calls to the local OpenCode service.

## WARP setup

The recommended path is the repo-root one-command installer (`.\install.ps1`).

To run only the legacy WARP backup/spoofer/setup flow, run once from an elevated PowerShell prompt:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\warp\setup_all_in_one.ps1 -SkipBackup -SkipSpoofer
```

Or install/configure WARP only:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\warp\install_and_setup_warp.ps1 -Mode proxy -ProxyPort 40000
```

`setup_all_in_one.ps1` registers the `CloudflareWARP_AutoRotate` scheduled task. `install.ps1` registers the same task pointing at this repo and checks exit codes so a failed WARP install fails the command instead of printing success.

## State and secrets

Not tracked in git (see `.gitignore`):

- `ovpn/state/` — burned IPs, tunnel state, manual epoch stamp.
- `*.log` — rotation, spoofer, setup, and plugin logs.
- `warp/spoof_state.json` — original/spoofed hardware identifiers for rollback.
- OpenCode credentials (`~/.config/opencode/service.json`, `~/.local/share/opencode/opencode.db`) and VPN credential env files are never copied into this repository.

## Verification

PowerShell syntax check for every script:

```powershell
Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors.Count) { Write-Host "FAIL $($_.FullName): $($errors | ForEach-Object Message)" }
    else { Write-Host "OK   $($_.FullName)" }
}
```
