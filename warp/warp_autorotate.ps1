#requires -Version 5.1
<#
.SYNOPSIS
    Automatically rotates Cloudflare WARP connection on a configurable interval.
.PARAMETER IntervalSeconds
    Seconds between rotations (default: 300 = 5 minutes). Use 0 for a single rotation and exit.
.PARAMETER ReRegister
    If set, deletes and recreates the WARP device registration on each rotation (slower, gets fresh WG keys).
.PARAMETER ProxyPort
    If WARP is in proxy mode, pass the SOCKS5 port (e.g. 40000) to check egress IP through the proxy.
.PARAMETER LogFile
    Path to rotation log file.
#>
param(
    [int]$IntervalSeconds = 300,
    [switch]$ReRegister,
    [int]$ProxyPort = 0,
    [string]$LogFile = ""
)

if ([string]::IsNullOrWhiteSpace($LogFile)) {
    $logDir = if ($PSScriptRoot) { $PSScriptRoot } else { "E:\03_Devops\CloudflareWARP" }
    $LogFile = Join-Path $logDir "warp_rotate.log"
}
$ErrorActionPreference = "Continue"

function Get-WarpCli {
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
    throw "warp-cli.exe not found. Run install.ps1 or warp\install_and_setup_warp.ps1 first."
}

function Write-Log([string]$Msg, [string]$Color = "Gray") {
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] $Msg"
    Write-Host $line -ForegroundColor $Color
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
}

function Get-WarpTrace {
    $curlArgs = @("-sS", "--max-time", "10", "https://cloudflare.com/cdn-cgi/trace")
    if ($ProxyPort -gt 0) {
        $curlArgs = @("--socks5-hostname", "127.0.0.1:$ProxyPort") + $curlArgs
    }
    $out = & curl.exe @curlArgs 2>&1
    if ($LASTEXITCODE -ne 0) { return @{ ip = "ERR"; colo = "?"; warp = "?" } }
    $map = @{}
    foreach ($l in ($out -split "`n")) {
        $kv = $l.Trim() -split "=", 2
        if ($kv.Count -eq 2) { $map[$kv[0]] = $kv[1] }
    }
    return $map
}

function Wait-WarpConnected([string]$WarpCli, [int]$TimeoutSec = 25) {
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $st = (& $WarpCli status 2>&1) -join " "
        if ($st -match "Status update:\s*Connected") { return $true }
        Start-Sleep -Seconds 1
    }
    return $false
}

function Rotate-Once([string]$WarpCli) {
    $before = Get-WarpTrace
    Write-Log "Before rotate -> IP=$($before['ip']) colo=$($before['colo']) warp=$($before['warp'])" "DarkGray"

    & $WarpCli disconnect 2>&1 | Out-Null
    Start-Sleep -Seconds 2

    if ($ReRegister) {
        Write-Log "Refreshing WARP registration..." "Yellow"
        & $WarpCli --accept-tos registration delete 2>&1 | Out-Null
        Start-Sleep -Seconds 1
        & $WarpCli --accept-tos registration new 2>&1 | Out-Null
        Start-Sleep -Seconds 2
    }

    & $WarpCli connect 2>&1 | Out-Null
    $ok = Wait-WarpConnected -WarpCli $WarpCli -TimeoutSec 25
    if (-not $ok) {
        Write-Log "WARNING: WARP did not report Connected within 25s." "Red"
        return
    }

    Start-Sleep -Seconds 2
    $after = Get-WarpTrace
    $changed = if ($after['ip'] -ne $before['ip']) { "CHANGED" } else { "SAME_POP_IP" }
    Write-Log "After  rotate -> IP=$($after['ip']) colo=$($after['colo']) warp=$($after['warp']) [$changed]" "Green"
}

$warpCli = Get-WarpCli
Write-Log "Starting Cloudflare WARP auto-rotate (Interval=${IntervalSeconds}s, ReRegister=$ReRegister, ProxyPort=$ProxyPort)" "Cyan"

do {
    Rotate-Once -WarpCli $warpCli
    if ($IntervalSeconds -le 0) { break }
    Start-Sleep -Seconds $IntervalSeconds
} while ($true)
