#requires -Version 5.1
<#
.SYNOPSIS
    ProtonVPN-safe All-in-One Setup:
      1) Full Windows device-identity & system backup (skip with -SkipBackup)
      2) Windows device identity / HWID spoofer with reversible rollback
         (skip with -SkipSpoofer, restore original values with -RestoreSpoof)
      3) Installs & configures Cloudflare WARP in LOCAL PROXY MODE (127.0.0.1:40000)
         so it does NOT conflict with ProtonVPN or Tailscale system routes
      4) Registers background Scheduled Task 'CloudflareWARP_AutoRotate'
      5) Prints the 'opencode-warp' launch command (run repo-root install.ps1 to
         add <repo>\bin to PATH and install the OpenCode plugin)
.PARAMETER WarpMode
    Defaults to "proxy" (127.0.0.1:40000) so ProtonVPN stays active system-wide.
.PARAMETER ProxyPort
    Local proxy port for WARP (default: 40000; speaks both HTTP CONNECT & SOCKS5).
.PARAMETER RotateIntervalSeconds
    Seconds between WARP rotations (default: 300 = 5 minutes).
.PARAMETER ReRegisterOnRotate
    Refresh WARP registration keys on each rotation cycle.
.PARAMETER SkipBackup
    Skip Step 1 backup if already completed.
.PARAMETER SkipSpoofer
    Skip the device identity / HWID spoofer step.
.PARAMETER RestoreSpoof
    Restore original device identity values captured by the spoofer instead of
    applying a new spoof, and remove the startup reapply task.
#>
param(
    [ValidateSet("proxy", "warp")]
    [string]$WarpMode = "proxy",
    [int]$ProxyPort = 40000,
    [int]$RotateIntervalSeconds = 300,
    [switch]$ReRegisterOnRotate,
    [switch]$SkipBackup,
    [switch]$SkipSpoofer,
    [switch]$RestoreSpoof
)

$ErrorActionPreference = "Continue"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

if (-not $isAdmin) {
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File " + '"' + $MyInvocation.MyCommand.Path + '"' +
               " -WarpMode $WarpMode -ProxyPort $ProxyPort -RotateIntervalSeconds $RotateIntervalSeconds"
    if ($ReRegisterOnRotate) { $argLine += " -ReRegisterOnRotate" }
    if ($SkipBackup) { $argLine += " -SkipBackup" }
    if ($SkipSpoofer) { $argLine += " -SkipSpoofer" }
    if ($RestoreSpoof) { $argLine += " -RestoreSpoof" }

    Write-Host "Requesting Administrator privileges (elevated run)..." -ForegroundColor Yellow
    try {
        $elevated = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Verb RunAs -ArgumentList $argLine -Wait -PassThru
        exit $elevated.ExitCode
    } catch {
        Write-Host "[opencode-wrap] Elevation was cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

$baseDir = if ($PSScriptRoot) { $PSScriptRoot } else { "E:\03_Devops\CloudflareWARP" }
$backupScript = "E:\Backups\$($env:COMPUTERNAME)-$((Get-Date).ToString('yyyyMMdd'))\backup_device_identity.ps1"
$spooferScript = Join-Path $baseDir "device_spoofer.ps1"
$warpInstall  = Join-Path $baseDir "install_and_setup_warp.ps1"
$warpRotate   = Join-Path $baseDir "warp_autorotate.ps1"
$setupLog     = Join-Path $baseDir "setup.log"
try { Start-Transcript -Path $setupLog -Append -Force | Out-Null } catch { }

# --- STEP 1: BACKUP ---
if (-not $SkipBackup) {
    if (Test-Path -LiteralPath $backupScript) {
        $backupDir = "E:\Backups\$($env:COMPUTERNAME)-$(Get-Date -Format 'yyyyMMdd')"
        Write-Host "`n=== [1/4] Running Full System & Identity Backup -> $backupDir ===" -ForegroundColor Cyan
        & $backupScript -BackupRoot $backupDir
    } else {
        Write-Warning "Backup script not found at $backupScript; skipping."
    }
} else {
    Write-Host "`n=== [1/4] Backup skipped (-SkipBackup) ===" -ForegroundColor DarkGray
}

# --- STEP 2: DEVICE IDENTITY / HWID SPOOFER (REVERSIBLE) ---
if ($SkipSpoofer) {
    Write-Host "`n=== [2/4] Device identity spoofer skipped (-SkipSpoofer) ===" -ForegroundColor DarkGray
} elseif (-not (Test-Path -LiteralPath $spooferScript)) {
    Write-Warning "Device spoofer script not found at $spooferScript; skipping."
} else {
    if ($RestoreSpoof) {
        Write-Host "`n=== [2/4] Restoring original device identity values (-RestoreSpoof) ===" -ForegroundColor Cyan
        & powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File $spooferScript -Restore
    } else {
        Write-Host "`n=== [2/4] Applying Windows device identity / HWID spoof (with rollback state) ===" -ForegroundColor Cyan
        & powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File $spooferScript
    }
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Device spoofer exited with code $LASTEXITCODE."
    }
}

# --- STEP 3: CLOUDFLARE WARP IN LOCAL PROXY MODE (PROTONVPN-SAFE) ---
Write-Host "`n=== [3/4] Installing & Connecting Cloudflare WARP in '$WarpMode' mode (127.0.0.1:$ProxyPort) ===" -ForegroundColor Cyan
& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $warpInstall -Mode $WarpMode -ProxyPort $ProxyPort -SkipElevation
if ($LASTEXITCODE -ne 0) {
    Write-Host "[opencode-wrap] WARP installation/connection failed (exit $LASTEXITCODE). Aborting." -ForegroundColor Red
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

# --- STEP 4: BACKGROUND AUTO-ROTATE SCHEDULED TASK ---
Write-Host "`n=== [4/4] Registering Background WARP Auto-Rotate Task ===" -ForegroundColor Cyan
$taskName = "CloudflareWARP_AutoRotate"
$rotPowerShellArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$warpRotate`" -IntervalSeconds $RotateIntervalSeconds"
if ($ReRegisterOnRotate) { $rotPowerShellArgs += " -ReRegister" }
if ($WarpMode -eq "proxy") { $rotPowerShellArgs += " -ProxyPort $ProxyPort" }
$rotArgs = "--headless powershell.exe $rotPowerShellArgs"

$action   = New-ScheduledTaskAction -Execute "C:\Windows\System32\conhost.exe" -Argument $rotArgs
$trigger  = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Days 0) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

# Stop any previous rotator instance so the updated interval/mode/args take effect.
try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
try {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match 'warp_autorotate\.ps1' } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
} catch { }
Start-Sleep -Milliseconds 700

try {
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings -Force -ErrorAction Stop | Out-Null
    Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
} catch {
    Write-Host "[opencode-wrap] Failed to register/start scheduled task '$taskName': $($_.Exception.Message)" -ForegroundColor Red
    try { Stop-Transcript | Out-Null } catch { }
    exit 1
}

Write-Host ""
Write-Host "============================================================" -ForegroundColor Green
Write-Host " ALL DONE (Device Spoofer + ProtonVPN + OpenCode-only WARP Proxy Ready)" -ForegroundColor Green
Write-Host "  - Device spoofer : Reversible; state at $(Join-Path $baseDir 'spoof_state.json')" -ForegroundColor White
if (-not $SkipSpoofer) {
    if ($RestoreSpoof) {
        Write-Host "  - Device identity: Original values restored" -ForegroundColor White
    } else {
        Write-Host "  - Device identity: Spoofed (startup reapply task registered)" -ForegroundColor White
    }
}
Write-Host "  - System traffic : Stays on ProtonVPN (untouched in proxy mode)" -ForegroundColor White
Write-Host "  - WARP proxy     : 127.0.0.1:$ProxyPort ($WarpMode mode)" -ForegroundColor White
Write-Host "  - Auto-rotator   : Scheduled Task '$taskName' (every ${RotateIntervalSeconds}s)" -ForegroundColor White
Write-Host "  - Launch OpenCode: opencode-warp   (or: opencode-warp -demon)" -ForegroundColor Yellow
Write-Host "  - Rotation log   : $(Join-Path $baseDir 'warp_rotate.log')" -ForegroundColor White
Write-Host "  - Spoofer log    : $(Join-Path $baseDir 'spoof.log')" -ForegroundColor White
Write-Host "  - Restore spoof  : powershell -ExecutionPolicy Bypass -File `"$spooferScript`" -Restore" -ForegroundColor Yellow
Write-Host "  - Setup log      : $setupLog" -ForegroundColor White
Write-Host "============================================================" -ForegroundColor Green
try { Stop-Transcript | Out-Null } catch { }
