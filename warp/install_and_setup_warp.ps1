#requires -Version 5.1
<#
.SYNOPSIS
    Installs Cloudflare WARP (via winget) and initializes warp-cli registration.
    Must be run as Administrator (auto-elevates via UAC if needed).
.PARAMETER Mode
    WARP mode: "warp" (system-wide tunnel) or "proxy" (local SOCKS5 proxy on 127.0.0.1:40000).
.PARAMETER ProxyPort
    Local SOCKS5 port when Mode is "proxy" (default: 40000).
#>
param(
    [ValidateSet("warp", "proxy")]
    [string]$Mode = "warp",
    [int]$ProxyPort = 40000
)

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

if (-not $isAdmin) {
    Write-Host "Requesting Administrator privileges to install Cloudflare WARP (headless elevated run)..." -ForegroundColor Yellow
    Start-Process -FilePath "$env:SystemRoot\System32\conhost.exe" -Verb RunAs -ArgumentList @(
        "--headless",
        "powershell.exe",
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "`"$($MyInvocation.MyCommand.Path)`"",
        "-Mode", $Mode,
        "-ProxyPort", $ProxyPort
    )
    exit 0
}

function Find-WarpCli {
    $cmd = Get-Command warp-cli -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "C:\Program Files\Cloudflare\Cloudflare WARP\warp-cli.exe",
        "E:\03_Devops\CloudflareWARP\warp-cli.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

$warpCli = Find-WarpCli
if (-not $warpCli) {
    Write-Host "Installing Cloudflare WARP via winget..." -ForegroundColor Cyan
    winget install --id Cloudflare.Warp --exact --accept-package-agreements --accept-source-agreements
    Start-Sleep -Seconds 3
    $warpCli = Find-WarpCli
}

if (-not $warpCli) {
    Write-Error "warp-cli.exe not found after install. Check winget output or install manually from https://1.1.1.1/"
    exit 1
}

# Ensure Cloudflare WARP folder is in User PATH before WindowsApps
$warpDir = Split-Path -Parent $warpCli
$userPath = [Environment]::GetEnvironmentVariable("Path", "User")
if ($userPath -notlike "*$warpDir*") {
    [Environment]::SetEnvironmentVariable("Path", "$warpDir;$userPath", "User")
    Write-Host "Added $warpDir to persistent User PATH." -ForegroundColor Green
}

Write-Host "Checking WARP registration..." -ForegroundColor Cyan
$regStatus = & $warpCli --accept-tos registration show 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Host "Creating new WARP registration..." -ForegroundColor Cyan
    & $warpCli --accept-tos registration new
}

Write-Host "Setting WARP mode to '$Mode'..." -ForegroundColor Cyan
& $warpCli --accept-tos mode $Mode
if ($Mode -eq "proxy") {
    & $warpCli --accept-tos proxy port $ProxyPort
    Write-Host "WARP local SOCKS5 proxy configured at 127.0.0.1:$ProxyPort" -ForegroundColor Green
}

Write-Host "Connecting WARP..." -ForegroundColor Cyan
& $warpCli --accept-tos connect
Start-Sleep -Seconds 3
& $warpCli --accept-tos status

Write-Host ""
Write-Host "Setup complete! Start auto-rotation with:" -ForegroundColor Green
$rotateScript = Join-Path $PSScriptRoot "warp_autorotate.ps1"
Write-Host "  powershell -ExecutionPolicy Bypass -File `"$rotateScript`" -IntervalSeconds 300" -ForegroundColor White
