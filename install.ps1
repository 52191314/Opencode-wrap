#requires -Version 5.1
<#
.SYNOPSIS
    One-command installer for Opencode-wrap on a fresh Windows workstation.

.DESCRIPTION
    Configures a cloned Opencode-wrap repo for the current user:
      * adds <repo>\bin to the front of the User PATH (opencode, opencode-ovpn,
        opencode-warp, opencode-wrap commands)
      * installs/updates the OpenCode plugin ovpn-autorotate.ts
      * registers the WARP proxy + CloudflareWARP_AutoRotate scheduled task
        pointing at this repo (WARP installed via winget when missing)
      * optionally configures userspace OpenVPN (pool exe, servers.json,
        credentials env file, ovpn\config.local.json) and registers/starts the
        OpenCodeOVPN_Daemon scheduled task
      * records a transcript at <repo>\install.log

    Run from an elevated PowerShell prompt, or let the script request UAC
    elevation automatically. Use -DryRun to print the plan without changes.

.PARAMETER OvpnPoolExe
    Path to ovpn_pool.exe for OVPN routing. Defaults to OPENCODE_OVPN_POOL_EXE,
    ovpn\bin\ovpn_pool.exe, ovpn\ovpn_pool.exe, bin\ovpn_pool.exe, ovpn_pool.exe
    on PATH, then the legacy Intra-farm release path.

.PARAMETER OvpnServersFile
    Path to the gluetun/ProtonVPN-format servers.json for ovpn_pool. Defaults
    to OPENCODE_OVPN_SERVERS_FILE, ovpn\servers.json, or the value already in
    ovpn\config.json when that file exists.

.PARAMETER OvpnEnvFile
    Path to the OpenVPN credentials env file (OPENVPN_USER / OPENVPN_PASSWORD).
    Defaults to OPENCODE_OVPN_ENV_FILE, the existing account entry in config,
    or ovpn\<account>.env.

.PARAMETER OvpnAccount
    Account name written into ovpn\config.local.json (default: wg13).

.PARAMETER WarpProxyPort
    Local WARP proxy port (default: 40000).

.PARAMETER RotateIntervalSeconds
    Seconds between WARP auto-rotations (default: 300).

.PARAMETER SkipWarp
    Do not install/configure Cloudflare WARP or its scheduled task.

.PARAMETER SkipOvpn
    Do not configure userspace OpenVPN or its scheduled task.

.PARAMETER SkipPath
    Do not modify the User PATH.

.PARAMETER SkipOpenCodePlugin
    Do not copy ovpn-autorotate.ts into the OpenCode plugins directory.

.PARAMETER RestartOvpn
    Replace and restart a running OpenCodeOVPN_Daemon task whose config path
    differs from this repo. By default a running task is left untouched to
    avoid interrupting an active session.

.PARAMETER DryRun
    Print resolved paths, current state, and planned actions without changing
    PATH, environment variables, files, tasks, services, or WARP.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\install.ps1

.EXAMPLE
    .\install.ps1 -OvpnPoolExe D:\vpn\ovpn_pool.exe -OvpnServersFile D:\vpn\servers.json -OvpnEnvFile D:\vpn\wg13.env
#>
[CmdletBinding()]
param(
    [string]$OvpnPoolExe = "",
    [string]$OvpnServersFile = "",
    [string]$OvpnEnvFile = "",
    [string]$OvpnAccount = "wg13",
    [int]$WarpProxyPort = 40000,
    [int]$RotateIntervalSeconds = 300,
    [switch]$SkipWarp,
    [switch]$SkipOvpn,
    [switch]$SkipPath,
    [switch]$SkipOpenCodePlugin,
    [switch]$RestartOvpn,
    [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$script:RepoRoot = $PSScriptRoot
if (-not $script:RepoRoot) { $script:RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }
$script:Warnings = New-Object System.Collections.Generic.List[string]
$script:Steps = New-Object System.Collections.Generic.List[string]
$script:TranscriptStarted = $false
$script:LogPath = Join-Path $script:RepoRoot "install.log"

function Write-Step {
    param([string]$Message)
    Write-Host "`n=== $Message ===" -ForegroundColor Cyan
}

function Write-Ok {
    param([string]$Message)
    Write-Host "  [OK] $Message" -ForegroundColor Green
    $script:Steps.Add("OK: $Message")
}

function Write-Info {
    param([string]$Message)
    Write-Host "  [--] $Message" -ForegroundColor DarkGray
}

function Write-Warn {
    param([string]$Message)
    Write-Warning $Message
    $script:Warnings.Add($Message)
}

function Write-Fail {
    param([string]$Message)
    Write-Host "  [FAIL] $Message" -ForegroundColor Red
    $script:Steps.Add("FAIL: $Message")
}

function Test-IsAdmin {
    return ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Quote-Arg {
    param([string]$Value)
    if ($Value -match '[\s"]') {
        return '"' + ($Value -replace '"', '\"') + '"'
    }
    return $Value
}

function Test-LocalPortListening {
    param([int]$Port)
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(1000, $false)
        return ($ok -and $tcp.Connected)
    } catch {
        return $false
    } finally {
        $tcp.Close()
    }
}

function Get-FileSha256 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return "" }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Get-UserPathEntries {
    $raw = [Environment]::GetEnvironmentVariable("Path", "User")
    if ([string]::IsNullOrWhiteSpace($raw)) { return @() }
    return @($raw -split ';' | Where-Object { $_.Trim() -ne '' })
}

function Resolve-OvpnPoolPath {
    param([string]$Explicit)
    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) { $candidates.Add($Explicit) }
    if (-not [string]::IsNullOrWhiteSpace($env:OPENCODE_OVPN_POOL_EXE)) { $candidates.Add($env:OPENCODE_OVPN_POOL_EXE) }
    $candidates.Add((Join-Path $ovpnDir "bin\ovpn_pool.exe"))
    $candidates.Add((Join-Path $ovpnDir "ovpn_pool.exe"))
    $candidates.Add((Join-Path $script:RepoRoot "bin\ovpn_pool.exe"))
    $candidates.Add("E:\02_Projects\Intra-farm\native_rust\ovpn_pool\target\release\ovpn_pool.exe")
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
            return @{ Path = [System.IO.Path]::GetFullPath($c); Source = "path"; Explicit = $Explicit }
        }
    }
    $cmd = Get-Command ovpn_pool.exe -ErrorAction SilentlyContinue
    if ($cmd) { return @{ Path = $cmd.Source; Source = "command"; Explicit = $Explicit } }
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        throw "OvpnPoolExe not found: $Explicit"
    }
    return $null
}

function Resolve-OvpnConfigValueFile {
    param(
        [string]$Explicit,
        [string]$EnvName,
        [string[]]$Fallbacks,
        [string]$Label
    )
    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Explicit)) {
        if (-not (Test-Path -LiteralPath $Explicit -PathType Leaf)) {
            throw "$Label not found: $Explicit"
        }
        $candidates.Add($Explicit)
    }
    $envVal = [Environment]::GetEnvironmentVariable($EnvName, "Process")
    if (-not [string]::IsNullOrWhiteSpace($envVal)) {
        if (-not (Test-Path -LiteralPath $envVal -PathType Leaf)) {
            throw "$Label not found (from $EnvName): $envVal"
        }
        $candidates.Add($envVal)
    }
    foreach ($f in $Fallbacks) {
        if (-not [string]::IsNullOrWhiteSpace($f)) { $candidates.Add($f) }
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) {
            return [System.IO.Path]::GetFullPath($c)
        }
    }
    return $null
}

function Get-WarpCliPath {
    if ($env:WARP_CLI_PATH -and (Test-Path -LiteralPath $env:WARP_CLI_PATH -PathType Leaf)) { return $env:WARP_CLI_PATH }
    $cmd = Get-Command warp-cli.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $default = "C:\Program Files\Cloudflare\Cloudflare WARP\warp-cli.exe"
    if (Test-Path -LiteralPath $default -PathType Leaf) { return $default }
    return $null
}

function Test-WarpProxyReady {
    param([int]$Port)
    $warpCli = Get-WarpCliPath
    if (-not $warpCli) { return $false }
    $svc = Get-Service -Name "CloudflareWARP" -ErrorAction SilentlyContinue
    if (-not $svc) { $svc = Get-Service -Name "warp-svc" -ErrorAction SilentlyContinue }
    if (-not $svc -or $svc.Status -ne "Running") { return $false }
    if (-not (Test-LocalPortListening $Port)) { return $false }
    try {
        $statusOut = (& $warpCli --accept-tos status 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0 -or $statusOut -notmatch 'Status update:\s*Connected') { return $false }
        $settingsOut = (& $warpCli --accept-tos settings 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) { return $false }
        if ($settingsOut -notmatch ("Mode:\s*WarpProxy\s+on\s+port\s+" + $Port + "\b")) { return $false }
    } catch {
        return $false
    }
    return $true
}

if ($WarpProxyPort -lt 1 -or $WarpProxyPort -gt 65535) {
    Write-Host "[opencode-wrap] Invalid -WarpProxyPort $WarpProxyPort" -ForegroundColor Red
    exit 1
}
if ($RotateIntervalSeconds -lt 1) {
    Write-Host "[opencode-wrap] Invalid -RotateIntervalSeconds $RotateIntervalSeconds" -ForegroundColor Red
    exit 1
}

# Elevate once only when WARP still needs administrator-only installation/configuration.
# PATH/plugin-only runs, and runs where WARP is already connected in the requested
# proxy mode, can complete without elevation (the scheduled task is a per-user task).
$script:WarpReadyAtStart = $false
if (-not $SkipWarp) {
    $script:WarpReadyAtStart = Test-WarpProxyReady -Port $WarpProxyPort
}
# Replacing an existing scheduled task (created by an earlier elevated installer) needs admin;
# creating a new per-user task or reusing a task that already points at this repo does not.
$script:TasksNeedAdmin = $false
if (-not $SkipWarp) {
    $desiredRotArgs = '--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' +
        (Join-Path $RepoRoot "warp\warp_autorotate.ps1") + '" -IntervalSeconds ' + $RotateIntervalSeconds + ' -ProxyPort ' + $WarpProxyPort
    $existingRotPre = Get-ScheduledTask -TaskName "CloudflareWARP_AutoRotate" -ErrorAction SilentlyContinue
    if ($existingRotPre -and $existingRotPre.Actions) {
        $existingRotArgsPre = [string](($existingRotPre.Actions | Select-Object -First 1).Arguments)
        if ($existingRotArgsPre -ne $desiredRotArgs) { $script:TasksNeedAdmin = $true }
    }
}
$needsAdmin = ((-not $SkipWarp) -and (-not $script:WarpReadyAtStart)) -or $script:TasksNeedAdmin
if ((-not $DryRun) -and $needsAdmin -and (-not (Test-IsAdmin))) {
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File " + (Quote-Arg $PSCommandPath)
    if (-not [string]::IsNullOrWhiteSpace($OvpnPoolExe)) { $argLine += " -OvpnPoolExe " + (Quote-Arg $OvpnPoolExe) }
    if (-not [string]::IsNullOrWhiteSpace($OvpnServersFile)) { $argLine += " -OvpnServersFile " + (Quote-Arg $OvpnServersFile) }
    if (-not [string]::IsNullOrWhiteSpace($OvpnEnvFile)) { $argLine += " -OvpnEnvFile " + (Quote-Arg $OvpnEnvFile) }
    if ($OvpnAccount -ne "wg13") { $argLine += " -OvpnAccount " + (Quote-Arg $OvpnAccount) }
    if ($WarpProxyPort -ne 40000) { $argLine += " -WarpProxyPort $WarpProxyPort" }
    if ($RotateIntervalSeconds -ne 300) { $argLine += " -RotateIntervalSeconds $RotateIntervalSeconds" }
    if ($SkipWarp) { $argLine += " -SkipWarp" }
    if ($SkipOvpn) { $argLine += " -SkipOvpn" }
    if ($SkipPath) { $argLine += " -SkipPath" }
    if ($SkipOpenCodePlugin) { $argLine += " -SkipOpenCodePlugin" }
    if ($RestartOvpn) { $argLine += " -RestartOvpn" }

    Write-Host "[opencode-wrap] Administrator privileges are required to install/configure WARP; requesting elevation..." -ForegroundColor Yellow
    try {
        $p = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Verb RunAs -ArgumentList $argLine -Wait -PassThru
        Write-Host "[opencode-wrap] Elevated installer exited with code $($p.ExitCode). Log: $script:LogPath" -ForegroundColor $(if ($p.ExitCode -eq 0) { "Green" } else { "Red" })
        exit $p.ExitCode
    } catch {
        Write-Host "[opencode-wrap] Elevation was cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

if (-not $DryRun) {
    try {
        Start-Transcript -Path $script:LogPath -Append -Force | Out-Null
        $script:TranscriptStarted = $true
    } catch {
        Write-Warning "Could not start transcript at $($script:LogPath): $($_.Exception.Message)"
    }
}

$exitCode = 0
$ovpnDir = Join-Path $script:RepoRoot "ovpn"
$warpDir = Join-Path $script:RepoRoot "warp"
$shimDir = Join-Path $script:RepoRoot "shim"
$binDir = Join-Path $script:RepoRoot "bin"

function Invoke-Main {
    Write-Host ""
    Write-Host "Opencode-wrap one-command installer" -ForegroundColor Green
    Write-Host "  Repo      : $script:RepoRoot"
    Write-Host "  Mode      : $(if ($DryRun) { 'DRY RUN (no changes)' } else { 'INSTALL' })"
    Write-Host "  Admin     : $(Test-IsAdmin)"
    Write-Host "  PowerShell: $($PSVersionTable.PSVersion)"

    if (-not $IsWindows -and ($PSVersionTable.PSVersion.Major -ge 6)) {
        throw "This installer targets Windows PowerShell 5.1+ on Windows."
    }
    if (-not (Test-Path -LiteralPath (Join-Path $binDir "opencode.cmd"))) {
        throw "Repo layout invalid: bin\opencode.cmd not found under $($script:RepoRoot)"
    }
    if (-not (Test-Path -LiteralPath (Join-Path $warpDir "install_and_setup_warp.ps1"))) {
        throw "Repo layout invalid: warp\install_and_setup_warp.ps1 not found"
    }

    # ---------------------------------------------------------------- OpenCode detection
    Write-Step "Checking OpenCode installation"
    $desktopExe = if ($env:OPENCODE_DESKTOP_PATH -and (Test-Path -LiteralPath $env:OPENCODE_DESKTOP_PATH)) {
        $env:OPENCODE_DESKTOP_PATH
    } else {
        Join-Path $env:LOCALAPPDATA "Programs\ai.opencode.desktop\opencode-desktop.exe"
    }
    $cliExe = $null
    if ($env:OPENCODE_CLI_PATH -and (Test-Path -LiteralPath $env:OPENCODE_CLI_PATH)) {
        $cliExe = $env:OPENCODE_CLI_PATH
    } else {
        $cliRoot = Join-Path $env:APPDATA "rune-opencode.stable\cli"
        if (Test-Path -LiteralPath $cliRoot) {
            $cliExe = Get-ChildItem -LiteralPath $cliRoot -Directory -ErrorAction SilentlyContinue |
                Sort-Object LastWriteTime -Descending |
                ForEach-Object { Join-Path $_.FullName "opencode-cli.exe" } |
                Where-Object { Test-Path -LiteralPath $_ } |
                Select-Object -First 1
        }
        if (-not $cliExe) {
            $bundledCli = Join-Path $env:LOCALAPPDATA "Programs\ai.opencode.desktop\opencode-cli.exe"
            if (Test-Path -LiteralPath $bundledCli) { $cliExe = $bundledCli }
        }
    }
    if (Test-Path -LiteralPath $desktopExe) { Write-Ok "OpenCode Desktop detected: $desktopExe" }
    else { Write-Warn "OpenCode Desktop not found at $desktopExe. Install OpenCode, or set OPENCODE_DESKTOP_PATH." }
    if ($cliExe) { Write-Ok "OpenCode CLI detected: $cliExe" }
    else { Write-Warn "OpenCode CLI not found. Install OpenCode, or set OPENCODE_CLI_PATH." }
    if (-not (Get-Command python.exe -ErrorAction SilentlyContinue)) {
        Write-Warn "python.exe not found on PATH; WARP quota failover probe will be skipped until Python 3 is installed."
    }

    # ---------------------------------------------------------------- PATH
    Write-Step "Configuring PATH"
    if ($SkipPath) {
        Write-Info "Skipped (-SkipPath)"
    } else {
        $normBin = $binDir.TrimEnd('\')
        $userEntries = @(Get-UserPathEntries)
        $first = if ($userEntries.Count -gt 0) { $userEntries[0].Trim().TrimEnd('\') } else { "" }
        if ($first -ieq $normBin) {
            Write-Ok "$binDir is already first in User PATH"
        } elseif ($DryRun) {
            Write-Info "Would prepend $binDir to User PATH"
            Write-Ok "Dry run: opencode/opencode-ovpn/opencode-warp/opencode-wrap would resolve from $binDir"
        } else {
            $newEntries = @($binDir) + @($userEntries | Where-Object { $_.Trim().TrimEnd('\') -ine $normBin })
            [Environment]::SetEnvironmentVariable("Path", ($newEntries -join ';'), "User")
            $verify = @(Get-UserPathEntries)
            if ($verify.Count -eq 0 -or $verify[0].Trim().TrimEnd('\') -ine $normBin) {
                throw "Failed to persist $binDir at the front of User PATH"
            }
            if (-not (($env:Path -split ';') -contains $binDir)) {
                $env:Path = "$binDir;$env:Path"
            }
            Write-Ok "Prepended $binDir to User PATH"
        }
    }

    # ---------------------------------------------------------------- OpenCode plugin
    Write-Step "Installing OpenCode plugin"
    $ovpnPluginSrc = Join-Path $ovpnDir "ovpn-autorotate.ts"
    $openCodeConfigDir = if ($env:DEMON_OPENCODE_CONFIG_DIR) { $env:DEMON_OPENCODE_CONFIG_DIR } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".config\opencode" }
    $ovpnPluginDst = Join-Path $openCodeConfigDir "plugins\ovpn-autorotate.ts"
    if ($SkipOpenCodePlugin) {
        Write-Info "Skipped (-SkipOpenCodePlugin)"
    } elseif (-not (Test-Path -LiteralPath $ovpnPluginSrc)) {
        throw "Plugin source missing: $ovpnPluginSrc"
    } else {
        $srcHash = Get-FileSha256 $ovpnPluginSrc
        $dstHash = Get-FileSha256 $ovpnPluginDst
        if ($srcHash -eq $dstHash) {
            Write-Ok "OpenCode plugin already up to date: $ovpnPluginDst"
        } elseif ($DryRun) {
            if (Test-Path -LiteralPath $ovpnPluginDst) {
                Write-Info "Would update $ovpnPluginDst (current SHA256 $($dstHash.Substring(0,12))... -> $($srcHash.Substring(0,12))...)"
            } else {
                Write-Info "Would install $ovpnPluginDst"
            }
            Write-Ok "Dry run: ovpn-autorotate.ts plugin would be synced to $ovpnPluginDst"
        } else {
            $pluginDir = Split-Path -Parent $ovpnPluginDst
            if (-not (Test-Path -LiteralPath $pluginDir)) { New-Item -ItemType Directory -Path $pluginDir -Force | Out-Null }
            Copy-Item -LiteralPath $ovpnPluginSrc -Destination $ovpnPluginDst -Force
            if ((Get-FileSha256 $ovpnPluginDst) -ne $srcHash) {
                throw "Plugin copy verification failed: $ovpnPluginDst"
            }
            Write-Ok "Installed OpenCode plugin: $ovpnPluginDst"
        }
    }

    # ---------------------------------------------------------------- OVPN env
    Write-Step "Configuring OpenCodeOVPN_DIR"
    if ($DryRun) {
        $curDir = [Environment]::GetEnvironmentVariable("OPENCODE_OVPN_DIR", "User")
        if ($curDir -ieq $ovpnDir) { Write-Ok "OPENCODE_OVPN_DIR already points to $ovpnDir" }
        else { Write-Info "Would set User OPENCODE_OVPN_DIR=$ovpnDir (currently: $(if ($curDir) { $curDir } else { '<unset>' }))" }
    } else {
        $curDir = [Environment]::GetEnvironmentVariable("OPENCODE_OVPN_DIR", "User")
        if ($curDir -ine $ovpnDir) {
            [Environment]::SetEnvironmentVariable("OPENCODE_OVPN_DIR", $ovpnDir, "User")
            Write-Ok "Set User OPENCODE_OVPN_DIR=$ovpnDir"
        } else {
            Write-Ok "OPENCODE_OVPN_DIR already points to $ovpnDir"
        }
        $env:OPENCODE_OVPN_DIR = $ovpnDir
    }

    # ---------------------------------------------------------------- OVPN setup
    if ($SkipOvpn) {
        Write-Step "OpenVPN setup skipped (-SkipOvpn)"
    } else {
        Write-Step "Configuring userspace OpenVPN"
        $poolInfo = Resolve-OvpnPoolPath -Explicit $OvpnPoolExe
        $baseConfigPath = Join-Path $ovpnDir "config.json"
        $localConfigPath = Join-Path $ovpnDir "config.local.json"
        if (Test-Path -LiteralPath $localConfigPath) { $baseConfigPath = $localConfigPath }
        if (-not (Test-Path -LiteralPath $baseConfigPath)) { throw "OVPN config template missing: $baseConfigPath" }
        $baseCfg = Get-Content -LiteralPath $baseConfigPath -Raw | ConvertFrom-Json

        $serversFallbacks = @()
        if (Test-Path -LiteralPath (Join-Path $ovpnDir "servers.json")) { $serversFallbacks += (Join-Path $ovpnDir "servers.json") }
        if ($baseCfg.servers_file) { $serversFallbacks += [string]$baseCfg.servers_file }
        $serversPath = Resolve-OvpnConfigValueFile -Explicit $OvpnServersFile -EnvName "OPENCODE_OVPN_SERVERS_FILE" -Fallbacks $serversFallbacks -Label "OvpnServersFile"

        $cfgEnvFile = ""
        if ($baseCfg.accounts) {
            $accProp = $baseCfg.accounts.PSObject.Properties[$OvpnAccount]
            if ($accProp -and $accProp.Value -and $accProp.Value.env_file) { $cfgEnvFile = [string]$accProp.Value.env_file }
        }
        $envFallbacks = @()
        if (Test-Path -LiteralPath (Join-Path $ovpnDir "$OvpnAccount.env")) { $envFallbacks += (Join-Path $ovpnDir "$OvpnAccount.env") }
        if ($cfgEnvFile) { $envFallbacks += $cfgEnvFile }
        $envPath = Resolve-OvpnConfigValueFile -Explicit $OvpnEnvFile -EnvName "OPENCODE_OVPN_ENV_FILE" -Fallbacks $envFallbacks -Label "OvpnEnvFile"

        if (-not $poolInfo) {
            Write-Warn "ovpn_pool.exe not found. Pass -OvpnPoolExe <path>, set OPENCODE_OVPN_POOL_EXE, or place it at ovpn\bin\ovpn_pool.exe. OVPN setup skipped."
        } elseif (-not $serversPath -or -not $envPath) {
            $missing = @()
            if (-not $serversPath) { $missing += "servers.json (pass -OvpnServersFile or place at ovpn\servers.json)" }
            if (-not $envPath) { $missing += "credentials env file (pass -OvpnEnvFile or set OPENCODE_OVPN_ENV_FILE)" }
            Write-Warn "OVPN prerequisites missing: $($missing -join '; '). OVPN setup skipped."
            Write-Info "WARP and the shim still work; rerun install.ps1 with the OVPN paths to enable OpenVPN routing."
        } else {
            $poolPath = $poolInfo.Path
            $configPath = $baseConfigPath
            $externalConfig = $env:OPENCODE_OVPN_CONFIG
            if (-not [string]::IsNullOrWhiteSpace($externalConfig)) {
                if (-not (Test-Path -LiteralPath $externalConfig -PathType Leaf)) {
                    throw "OPENCODE_OVPN_CONFIG not found: $externalConfig"
                }
                $configPath = [System.IO.Path]::GetFullPath($externalConfig)
                Write-Info "Using external config from OPENCODE_OVPN_CONFIG: $configPath"
            } else {
                $stateDir = if ($baseCfg.state_dir) { [string]$baseCfg.state_dir } else { "state" }
                if ([string]::IsNullOrWhiteSpace($stateDir)) { $stateDir = "state" }
                $needLocal = (-not [string]::IsNullOrWhiteSpace($OvpnServersFile)) -or
                             (-not [string]::IsNullOrWhiteSpace($OvpnEnvFile)) -or
                             ([string]$baseCfg.servers_file -ine $serversPath) -or
                             ($cfgEnvFile -ine $envPath) -or
                             (Test-Path -LiteralPath $localConfigPath)
                if ($needLocal) {
                    $baseCfg.servers_file = $serversPath
                    if (-not $baseCfg.state_dir) {
                        $baseCfg | Add-Member -NotePropertyName state_dir -NotePropertyValue $stateDir -Force
                    }
                    if (-not $baseCfg.accounts) {
                        $baseCfg | Add-Member -NotePropertyName accounts -NotePropertyValue ([pscustomobject]@{}) -Force
                    }
                    $accProp = $baseCfg.accounts.PSObject.Properties[$OvpnAccount]
                    if (-not $accProp) {
                        $baseCfg.accounts | Add-Member -NotePropertyName $OvpnAccount -NotePropertyValue ([pscustomobject]@{ env_file = $envPath }) -Force
                    } else {
                        $accObj = $accProp.Value
                        $accObj.env_file = $envPath
                    }
                    $configPath = $localConfigPath
                    if ($DryRun) {
                        Write-Info "Would write $localConfigPath (servers_file=$serversPath, accounts.$OvpnAccount.env_file=$envPath)"
                    } else {
                        $jsonText = $baseCfg | ConvertTo-Json -Depth 20
                        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                        [System.IO.File]::WriteAllText($configPath, $jsonText, $utf8NoBom)
                        Write-Ok "Wrote OVPN config: $configPath"
                    }
                } else {
                    Write-Ok "Using existing OVPN config: $configPath"
                }
                $statePath = if ([System.IO.Path]::IsPathRooted($stateDir)) { $stateDir } else { Join-Path $ovpnDir $stateDir }
                if (-not (Test-Path -LiteralPath $statePath)) {
                    if ($DryRun) { Write-Info "Would create OVPN state directory: $statePath" }
                    else { New-Item -ItemType Directory -Path $statePath -Force | Out-Null }
                }
            }

            # Persist pool exe override when it is not at a repo-local default location.
            $repoLocalPoolPaths = @(
                (Join-Path $ovpnDir "bin\ovpn_pool.exe"),
                (Join-Path $ovpnDir "ovpn_pool.exe"),
                (Join-Path $script:RepoRoot "bin\ovpn_pool.exe")
            ) | ForEach-Object { [System.IO.Path]::GetFullPath($_) }
            $isRepoLocalPool = $false
            foreach ($rlp in $repoLocalPoolPaths) {
                if ($poolPath -ieq $rlp) { $isRepoLocalPool = $true; break }
            }
            if ($DryRun) {
                if ($isRepoLocalPool) { Write-Info "ovpn_pool.exe: $poolPath (repo-local)" }
                else { Write-Info "Would set User OPENCODE_OVPN_POOL_EXE=$poolPath" }
            } else {
                if ($isRepoLocalPool) {
                    [Environment]::SetEnvironmentVariable("OPENCODE_OVPN_POOL_EXE", $null, "User")
                    Remove-Item Env:OPENCODE_OVPN_POOL_EXE -ErrorAction SilentlyContinue
                    Write-Ok "ovpn_pool.exe: $poolPath (repo-local)"
                } else {
                    [Environment]::SetEnvironmentVariable("OPENCODE_OVPN_POOL_EXE", $poolPath, "User")
                    $env:OPENCODE_OVPN_POOL_EXE = $poolPath
                    Write-Ok "Set User OPENCODE_OVPN_POOL_EXE=$poolPath"
                }
            }

            # Register / update the OVPN daemon scheduled task.
            $ovpnTaskName = "OpenCodeOVPN_Daemon"
            $taskActionArgs = '--headless "' + $poolPath + '" run --config "' + $configPath + '"'
            $existingTask = Get-ScheduledTask -TaskName $ovpnTaskName -ErrorAction SilentlyContinue
            $existingArgs = ""
            if ($existingTask -and $existingTask.Actions) { $existingArgs = [string](($existingTask.Actions | Select-Object -First 1).Arguments) }
            $taskMatches = ($existingTask -and ($existingArgs -eq $taskActionArgs))
            $shouldRestart = $false

            if ($DryRun) {
                if (-not $existingTask) {
                    Write-Info "Would register scheduled task '$ovpnTaskName': $taskActionArgs"
                    Write-Info "Would start '$ovpnTaskName'"
                } elseif ($taskMatches) {
                    Write-Ok "Scheduled task '$ovpnTaskName' already configured for this repo"
                } elseif ($existingTask.State -eq "Running" -and (-not $RestartOvpn)) {
                    Write-Warn "Scheduled task '$ovpnTaskName' is running with a different OVPN config; -RestartOvpn would replace and restart it."
                } else {
                    Write-Info "Would update scheduled task '$ovpnTaskName' -> $taskActionArgs"
                }
                Write-Ok "Dry run: OVPN configured (pool=$poolPath, config=$configPath)"
            } else {
                if (-not $existingTask) {
                    $shouldRestart = $true
                } elseif ($taskMatches) {
                    Write-Ok "Scheduled task '$ovpnTaskName' already configured for this repo"
                    if ($existingTask.State -ne "Running") { $shouldRestart = $true }
                } elseif ($existingTask.State -eq "Running" -and (-not $RestartOvpn)) {
                    Write-Warn "Scheduled task '$ovpnTaskName' is running with a different OVPN config. Leaving it untouched to avoid interrupting the active session; run install.ps1 -RestartOvpn or reboot/logon to switch to the repo config."
                } else {
                    $shouldRestart = $true
                }

                if ($shouldRestart) {
                    if ($existingTask) {
                        $oldConfigPath = ""
                        if ($existingArgs -match '--config\s+"([^"]+)"') { $oldConfigPath = $Matches[1] }
                        elseif ($existingArgs -match '--config\s+(\S+)') { $oldConfigPath = $Matches[1] }
                        try { Stop-ScheduledTask -TaskName $ovpnTaskName -ErrorAction SilentlyContinue } catch { }
                        if ($oldConfigPath) {
                            Get-CimInstance Win32_Process -Filter "Name='ovpn_pool.exe'" -ErrorAction SilentlyContinue |
                                Where-Object { $_.CommandLine -and ($_.CommandLine -match [regex]::Escape($oldConfigPath)) } |
                                ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
                        }
                        Start-Sleep -Milliseconds 700
                    }
                    $ovpnAction = New-ScheduledTaskAction -Execute "C:\Windows\System32\conhost.exe" -Argument $taskActionArgs
                    $ovpnTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
                    $ovpnSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
                    Register-ScheduledTask -TaskName $ovpnTaskName -Action $ovpnAction -Trigger $ovpnTrigger -Settings $ovpnSettings -Force -ErrorAction Stop | Out-Null
                    Start-ScheduledTask -TaskName $ovpnTaskName -ErrorAction Stop
                    Start-Sleep -Milliseconds 800
                    $checkTask = Get-ScheduledTask -TaskName $ovpnTaskName -ErrorAction Stop
                    Write-Ok "Scheduled task '$ovpnTaskName' registered and started (state=$($checkTask.State))"
                }

                if ($shouldRestart) {
                    $ovpnProxyPort = 18981
                    $ovpnControlPort = 18980
                    if ($baseCfg.tunnels -and $baseCfg.tunnels.Count -gt 0 -and $baseCfg.tunnels[0].listen -and $baseCfg.tunnels[0].listen.Count -gt 0) {
                        $listen = [string]$baseCfg.tunnels[0].listen[0]
                        if ($listen -match ':(\d+)$') { $ovpnProxyPort = [int]$Matches[1] }
                    }
                    if ($baseCfg.control_listen -and ([string]$baseCfg.control_listen -match ':(\d+)$')) { $ovpnControlPort = [int]$Matches[1] }
                    $deadline = (Get-Date).AddSeconds(20)
                    $up = $false
                    while ((Get-Date) -lt $deadline) {
                        if ((Test-LocalPortListening $ovpnControlPort) -and (Test-LocalPortListening $ovpnProxyPort)) { $up = $true; break }
                        Start-Sleep -Milliseconds 700
                    }
                    if ($up) { Write-Ok "OVPN listeners ready on 127.0.0.1:$ovpnProxyPort (proxy) and 127.0.0.1:$ovpnControlPort (control)" }
                    else { Write-Warn "OVPN daemon started but listeners 127.0.0.1:$ovpnProxyPort/$ovpnControlPort are not up yet; check OVPN logs or run opencode-ovpn -status." }
                }
            }
        }
    }

    # ---------------------------------------------------------------- WARP setup
    if ($SkipWarp) {
        Write-Step "Cloudflare WARP setup skipped (-SkipWarp)"
    } else {
        Write-Step "Configuring Cloudflare WARP"
        $warpInstallScript = Join-Path $warpDir "install_and_setup_warp.ps1"
        $warpRotateScript = Join-Path $warpDir "warp_autorotate.ps1"
        $rotateTaskName = "CloudflareWARP_AutoRotate"
        if (-not (Test-Path -LiteralPath $warpRotateScript)) { throw "Missing $warpRotateScript" }
        if ($DryRun) {
            $warpCli = Get-WarpCliPath
            if ($warpCli) { Write-Ok "warp-cli found: $warpCli" }
            elseif (Get-Command winget.exe -ErrorAction SilentlyContinue) { Write-Info "warp-cli missing; would install Cloudflare.Warp via winget" }
            else { Write-Warn "warp-cli missing and winget not found; WARP install would fail" }
            $warpSvc = Get-Service -Name "CloudflareWARP" -ErrorAction SilentlyContinue
            if (-not $warpSvc) { $warpSvc = Get-Service -Name "warp-svc" -ErrorAction SilentlyContinue }
            if ($warpSvc) { Write-Info "WARP service: $($warpSvc.Name) ($($warpSvc.Status))" }
            else { Write-Info "WARP service not installed yet" }
            if ($script:WarpReadyAtStart) { Write-Ok "WARP proxy already connected in proxy mode on 127.0.0.1:$WarpProxyPort" }
            elseif (Test-LocalPortListening $WarpProxyPort) { Write-Info "WARP proxy port listening on 127.0.0.1:$WarpProxyPort but WARP is not confirmed Connected in proxy mode; would reconfigure/connect" }
            else { Write-Info "Would configure WARP proxy mode on 127.0.0.1:$WarpProxyPort and connect" }
            $existingRot = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
            if ($existingRot) { Write-Info "Would replace scheduled task '$rotateTaskName' to use $warpRotateScript" }
            else { Write-Info "Would register scheduled task '$rotateTaskName' ($RotateIntervalSeconds s, proxy port $WarpProxyPort)" }
            if (($needsAdmin) -and (-not (Test-IsAdmin))) {
                Write-Info "Administrator privileges will be requested via UAC (WARP configuration or replacing an existing scheduled task requires elevation)."
            }
            Write-Ok "Dry run: WARP setup plan resolved"
        } else {
            if ($script:WarpReadyAtStart) {
                Write-Ok "Cloudflare WARP already connected in proxy mode on 127.0.0.1:$WarpProxyPort; reusing existing connection"
            } else {
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $warpInstallScript -Mode proxy -ProxyPort $WarpProxyPort -SkipElevation
                $warpInstallCode = $LASTEXITCODE
                if ($warpInstallCode -ne 0) {
                    throw "WARP install/connect failed (exit $warpInstallCode)"
                }
                Write-Ok "Cloudflare WARP installed/connected in proxy mode on 127.0.0.1:$WarpProxyPort"
            }

            $rotPowerShellArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $warpRotateScript + '" -IntervalSeconds ' + $RotateIntervalSeconds + ' -ProxyPort ' + $WarpProxyPort
            $rotArgs = '--headless powershell.exe ' + $rotPowerShellArgs
            $rotAction = New-ScheduledTaskAction -Execute "C:\Windows\System32\conhost.exe" -Argument $rotArgs
            $rotTrigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
            $rotSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)
            $existingRotTask = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
            $existingRotArgs = ""
            if ($existingRotTask -and $existingRotTask.Actions) {
                $existingRotArgs = [string](($existingRotTask.Actions | Select-Object -First 1).Arguments)
            }
            $reusedRotTask = $false
            if ($existingRotTask -and ($existingRotArgs -eq $rotArgs)) {
                $reusedRotTask = $true
                if ($existingRotTask.State -ne 'Running') {
                    Start-ScheduledTask -TaskName $rotateTaskName -ErrorAction Stop
                }
                Write-Ok "Scheduled task '$rotateTaskName' already configured for this repo (state=$($existingRotTask.State))"
            } else {
                try { Stop-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue } catch { }
                Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                    Where-Object { $_.CommandLine -and ($_.CommandLine -match 'warp_autorotate\.ps1') } |
                    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
                Start-Sleep -Milliseconds 700
                Register-ScheduledTask -TaskName $rotateTaskName -Action $rotAction -Trigger $rotTrigger -Settings $rotSettings -Force -ErrorAction Stop | Out-Null
                Start-ScheduledTask -TaskName $rotateTaskName -ErrorAction Stop
            }
            Start-Sleep -Milliseconds 1000
            $rotTask = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction Stop
            $rotActionArgs = [string](($rotTask.Actions | Select-Object -First 1).Arguments)
            if ($rotActionArgs -ne $rotArgs) {
                throw "Registered task '$rotateTaskName' does not match repo script/args: $rotActionArgs"
            }
            if (-not $reusedRotTask) {
                Write-Ok "Scheduled task '$rotateTaskName' registered (state=$($rotTask.State), interval=${RotateIntervalSeconds}s, port=$WarpProxyPort)"
            }

            $deadline = (Get-Date).AddSeconds(10)
            $listening = $false
            while ((Get-Date) -lt $deadline) {
                if (Test-LocalPortListening $WarpProxyPort) { $listening = $true; break }
                Start-Sleep -Milliseconds 500
            }
            if ($listening) { Write-Ok "WARP proxy listening on 127.0.0.1:$WarpProxyPort" }
            else { Write-Warn "WARP proxy port $WarpProxyPort is not listening yet; run opencode-warp -status or check WARP service." }
        }
    }
}

try {
    Invoke-Main
} catch {
    Write-Fail $_.Exception.Message
    if ($_.InvocationInfo -and $_.InvocationInfo.PositionMessage) {
        Write-Host $_.InvocationInfo.PositionMessage -ForegroundColor DarkRed
    }
    $exitCode = 1
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor $(if ($exitCode -eq 0) { "Green" } else { "Red" })
if ($exitCode -eq 0) {
    if ($DryRun) { Write-Host " DRY RUN COMPLETE - no changes were made" -ForegroundColor Green }
    else { Write-Host " Opencode-wrap install complete" -ForegroundColor Green }
} else {
    Write-Host " Opencode-wrap install FAILED" -ForegroundColor Red
}
Write-Host "  Repo    : $($script:RepoRoot)"
Write-Host "  Commands: opencode | opencode-ovpn | opencode-warp | opencode-wrap"
Write-Host "  Log     : $($script:LogPath)"
if ($script:Warnings.Count -gt 0) {
    Write-Host "  Warnings: $($script:Warnings.Count)" -ForegroundColor Yellow
    foreach ($w in $script:Warnings) { Write-Host "    - $w" -ForegroundColor Yellow }
}
Write-Host "============================================================" -ForegroundColor $(if ($exitCode -eq 0) { "Green" } else { "Red" })

if ($script:TranscriptStarted) {
    try { Stop-Transcript | Out-Null } catch { }
}
exit $exitCode
