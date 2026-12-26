#requires -Version 5.1
<#
.SYNOPSIS
    Installs Cloudflare WARP (via winget) and initializes warp-cli registration.

.DESCRIPTION
    Installs Cloudflare WARP when missing, ensures the Windows service is running,
    creates a registration if needed, applies the requested mode/port, connects,
    waits for warp-cli to report Connected, and exits non-zero on failure.

    Must be run as Administrator (auto-elevates via UAC if needed).

.PARAMETER Mode
    WARP mode: "proxy" (local proxy on 127.0.0.1:40000) or "warp" (system tunnel).

.PARAMETER ProxyPort
    Local proxy port when Mode is "proxy" (default: 40000).

.PARAMETER ConnectTimeoutSeconds
    Seconds to wait for warp-cli to report Connected (default: 30).

.PARAMETER SkipElevation
    Fail instead of requesting UAC elevation when not running as Administrator.

.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\warp\install_and_setup_warp.ps1 -Mode proxy -ProxyPort 40000
#>
param(
    [ValidateSet("warp", "proxy")]
    [string]$Mode = "proxy",
    [int]$ProxyPort = 40000,
    [int]$ConnectTimeoutSeconds = 30,
    [switch]$SkipElevation
)

$ErrorActionPreference = "Stop"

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

function Stop-WithMessage {
    param([string]$Message)
    Write-Host "[install_and_setup_warp] ERROR: $Message" -ForegroundColor Red
    exit 1
}

function Find-WarpCli {
    if ($env:WARP_CLI_PATH -and (Test-Path -LiteralPath $env:WARP_CLI_PATH -PathType Leaf)) { return $env:WARP_CLI_PATH }
    $cmd = Get-Command warp-cli.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "C:\Program Files\Cloudflare\Cloudflare WARP\warp-cli.exe",
        "E:\03_Devops\CloudflareWARP\warp-cli.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    return $null
}

function Get-WarpService {
    $svc = Get-Service -Name "CloudflareWARP" -ErrorAction SilentlyContinue
    if ($svc) { return $svc }
    return (Get-Service -Name "warp-svc" -ErrorAction SilentlyContinue)
}

if ((-not (Test-IsAdmin)) -and (-not $SkipElevation)) {
    $argLine = "-NoProfile -ExecutionPolicy Bypass -File " + (Quote-Arg $MyInvocation.MyCommand.Path) +
               " -Mode $Mode -ProxyPort $ProxyPort -ConnectTimeoutSeconds $ConnectTimeoutSeconds"
    Write-Host "Requesting Administrator privileges to install Cloudflare WARP..." -ForegroundColor Yellow
    try {
        $p = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Verb RunAs -ArgumentList $argLine -Wait -PassThru
        exit $p.ExitCode
    } catch {
        Write-Host "[install_and_setup_warp] ERROR: Elevation was cancelled or failed: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

if (-not (Test-IsAdmin)) {
    Stop-WithMessage "Administrator privileges are required. Re-run from an elevated PowerShell prompt."
}
if ($ProxyPort -lt 1 -or $ProxyPort -gt 65535) {
    Stop-WithMessage "Invalid ProxyPort: $ProxyPort"
}

$warpCli = Find-WarpCli
if (-not $warpCli) {
    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) {
        Stop-WithMessage "warp-cli.exe not found and winget is unavailable. Install Cloudflare WARP from https://1.1.1.1/ and rerun."
    }
    Write-Host "Installing Cloudflare WARP via winget..." -ForegroundColor Cyan
    & $winget.Source install --id Cloudflare.Warp --exact --accept-package-agreements --accept-source-agreements
    $wingetCode = $LASTEXITCODE
    if ($wingetCode -ne 0) {
        Write-Warning "winget exited with code $wingetCode; checking whether warp-cli.exe is now available..."
    }
    $deadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $deadline) {
        $warpCli = Find-WarpCli
        if ($warpCli) { break }
        Start-Sleep -Seconds 2
    }
    if (-not $warpCli) {
        Stop-WithMessage "warp-cli.exe not found after winget install (winget exit $wingetCode)."
    }
}

Write-Host "Using warp-cli: $warpCli" -ForegroundColor Gray

$svc = Get-WarpService
if (-not $svc) {
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        $svc = Get-WarpService
        if ($svc) { break }
        Start-Sleep -Seconds 1
    }
}
if ($svc) {
    if ($svc.Status -ne "Running") {
        Write-Host "Starting Windows service '$($svc.Name)'..." -ForegroundColor Cyan
        try {
            Start-Service -Name $svc.Name -ErrorAction Stop
        } catch {
            Stop-WithMessage "Failed to start service '$($svc.Name)': $($_.Exception.Message)"
        }
        $deadline = (Get-Date).AddSeconds(15)
        while ((Get-Date) -lt $deadline) {
            $svc.Refresh()
            if ($svc.Status -eq "Running") { break }
            Start-Sleep -Milliseconds 500
        }
        if ($svc.Status -ne "Running") {
            Stop-WithMessage "Service '$($svc.Name)' did not reach Running (current: $($svc.Status))."
        }
    }
    Write-Host "Service '$($svc.Name)' is Running." -ForegroundColor Green
} else {
    Write-Warning "Cloudflare WARP Windows service not found; continuing with warp-cli."
}

$warpDir = Split-Path -Parent $warpCli
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
$pathEntries = @()
if (-not [string]::IsNullOrWhiteSpace($userPath)) {
    $pathEntries = @($userPath -split ';' | Where-Object { $_.Trim() -ne '' })
}
$hasWarpDir = $false
foreach ($e in $pathEntries) {
    if ($e.Trim().TrimEnd('\') -ieq $warpDir.TrimEnd('\')) { $hasWarpDir = $true; break }
}
if (-not $hasWarpDir) {
    [Environment]::SetEnvironmentVariable("Path", ("$warpDir;" + ($pathEntries -join ';')), "User")
    Write-Host "Added $warpDir to persistent User PATH." -ForegroundColor Green
}

try {
    Write-Host "Checking WARP registration..." -ForegroundColor Cyan
    $regOut = (& $warpCli --accept-tos registration show 2>&1) -join "`n"
    $regExit = $LASTEXITCODE
    if ($regExit -ne 0) {
        Write-Host "Creating new WARP registration..." -ForegroundColor Cyan
        $newOut = (& $warpCli --accept-tos registration new 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            throw "warp-cli registration new failed (exit $LASTEXITCODE): $newOut"
        }
    } else {
        Write-Host "Existing WARP registration found." -ForegroundColor Gray
    }

    Write-Host "Setting WARP mode to '$Mode'..." -ForegroundColor Cyan
    $modeOut = (& $warpCli --accept-tos mode $Mode 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0) {
        throw "warp-cli mode $Mode failed (exit $LASTEXITCODE): $modeOut"
    }
    if ($Mode -eq "proxy") {
        $portOut = (& $warpCli --accept-tos proxy port $ProxyPort 2>&1) -join "`n"
        if ($LASTEXITCODE -ne 0) {
            throw "warp-cli proxy port $ProxyPort failed (exit $LASTEXITCODE): $portOut"
        }
        Write-Host "WARP local proxy configured at 127.0.0.1:$ProxyPort" -ForegroundColor Green
    }

    Write-Host "Connecting WARP..." -ForegroundColor Cyan
    $connOut = (& $warpCli --accept-tos connect 2>&1) -join "`n"
    $connExit = $LASTEXITCODE
    if ($connExit -ne 0) {
        Write-Warning "warp-cli connect exited $connExit ($connOut); checking connection status..."
    }

    $deadline = (Get-Date).AddSeconds($ConnectTimeoutSeconds)
    $statusText = ""
    $connected = $false
    while ((Get-Date) -lt $deadline) {
        try {
            $statusOut = (& $warpCli --accept-tos status 2>&1) -join "`n"
            if ($LASTEXITCODE -eq 0) { $statusText = $statusOut }
        } catch { }
        if ($statusText -match 'Status update:\s*Connected') { $connected = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $connected) {
        $flat = ($statusText -replace '\s+', ' ').Trim()
        throw "WARP did not report Connected within ${ConnectTimeoutSeconds}s. Last status: $flat"
    }
    Write-Host "WARP status: Connected" -ForegroundColor Green

    if ($Mode -eq "proxy") {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $tcp.BeginConnect("127.0.0.1", $ProxyPort, $null, $null)
            $ok = $iar.AsyncWaitHandle.WaitOne(5000, $false)
            if (-not ($ok -and $tcp.Connected)) {
                Write-Warning "WARP Connected but 127.0.0.1:$ProxyPort is not listening yet."
            } else {
                Write-Host "WARP proxy listening on 127.0.0.1:$ProxyPort" -ForegroundColor Green
            }
        } finally {
            $tcp.Close()
        }
    }
} catch {
    Stop-WithMessage $_.Exception.Message
}

$rotateScript = Join-Path $PSScriptRoot "warp_autorotate.ps1"
Write-Host ""
Write-Host "WARP setup complete! Start auto-rotation with:" -ForegroundColor Green
Write-Host "  powershell -ExecutionPolicy Bypass -File `"$rotateScript`" -IntervalSeconds 300 -ProxyPort $ProxyPort" -ForegroundColor White
exit 0
