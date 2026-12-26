#requires -Version 5.1
<#
.SYNOPSIS
    Launches OpenCode (GUI or CLI) routed EXCLUSIVELY through the userspace OpenVPN proxy
    (ovpn_pool.exe -> 127.0.0.1:18981, control API 127.0.0.1:18980), leaving system-wide
    Windows ProtonVPN 100% untouched for every other app.

    Manual Triggers & Controls:
      opencode-ovpn                 Launch OpenCode Desktop GUI via OpenVPN
      opencode-ovpn -demon          Launch OpenCode Desktop GUI in DEMON mode via OpenVPN
      opencode-ovpn run "..."       Run OpenCode CLI prompt via OpenVPN
      opencode-ovpn -rotate         MANUAL TRIGGER: Switch OpenVPN exit IP (~3s) + bump live OpenCode quota epoch
      opencode-ovpn -status / -ip   Show current OpenVPN exit IP, server, country, burned IPs, and service attachment
      opencode-ovpn -stop           Stop OpenCode + userspace ovpn_pool daemon cleanly
      (Inside OpenCode Chat GUI/TUI: type `/rotate-ip` or `/ip`)
#>

$ovpnDir       = if ($env:OPENCODE_OVPN_DIR) { $env:OPENCODE_OVPN_DIR } else { $PSScriptRoot }
if (-not $ovpnDir) { $ovpnDir = "E:\03_Devops\OpenCodeOVPN" }
$repoRoot      = Split-Path -Parent $ovpnDir

function Resolve-OvpnPoolExe {
    if ($env:OPENCODE_OVPN_POOL_EXE -and (Test-Path -LiteralPath $env:OPENCODE_OVPN_POOL_EXE)) { return $env:OPENCODE_OVPN_POOL_EXE }
    $candidates = @(
        (Join-Path $ovpnDir "bin\ovpn_pool.exe"),
        (Join-Path $ovpnDir "ovpn_pool.exe"),
        (Join-Path $repoRoot "bin\ovpn_pool.exe"),
        "E:\02_Projects\Intra-farm\native_rust\ovpn_pool\target\release\ovpn_pool.exe"
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c -PathType Leaf) { return $c }
    }
    $cmd = Get-Command ovpn_pool.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    if ($env:OPENCODE_OVPN_POOL_EXE) { return $env:OPENCODE_OVPN_POOL_EXE }
    return $candidates[0]
}

function Resolve-OvpnConfigPath {
    if ($env:OPENCODE_OVPN_CONFIG) { return $env:OPENCODE_OVPN_CONFIG }
    $localCfg = Join-Path $ovpnDir "config.local.json"
    if (Test-Path -LiteralPath $localCfg -PathType Leaf) { return $localCfg }
    return (Join-Path $ovpnDir "config.json")
}

$ovpnExe       = Resolve-OvpnPoolExe
$ovpnConfig    = Resolve-OvpnConfigPath
$epochFile     = Join-Path $ovpnDir "state\manual_epoch.json"
$pluginSrc     = Join-Path $ovpnDir "ovpn-autorotate.ts"
$openCodeConfigDir = if ($env:DEMON_OPENCODE_CONFIG_DIR) { $env:DEMON_OPENCODE_CONFIG_DIR } else { Join-Path ([Environment]::GetFolderPath("UserProfile")) ".config\opencode" }
$pluginDst     = Join-Path $openCodeConfigDir "plugins\ovpn-autorotate.ts"
$env:OPENCODE_OVPN_DIR = $ovpnDir
$controlPort   = if ($env:OPENCODE_OVPN_CONTROL_PORT) { [int]$env:OPENCODE_OVPN_CONTROL_PORT } else { 18980 }
$proxyPort     = if ($env:OPENCODE_OVPN_PROXY_PORT) { [int]$env:OPENCODE_OVPN_PROXY_PORT } else { 18981 }
$controlUrl    = "http://127.0.0.1:$controlPort"
$proxyHttp     = "http://127.0.0.1:$proxyPort"
$proxyMarker   = "$env:TEMP\opencode_active_proxy.json"

function Resolve-OpenCodeCli {
    if ($env:OPENCODE_CLI_PATH -and (Test-Path -LiteralPath $env:OPENCODE_CLI_PATH)) { return $env:OPENCODE_CLI_PATH }
    $cliRoot = Join-Path $env:APPDATA "rune-opencode.stable\cli"
    if (Test-Path -LiteralPath $cliRoot) {
        $latest = Get-ChildItem -LiteralPath $cliRoot -Directory -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending |
            ForEach-Object { Join-Path $_.FullName "opencode-cli.exe" } |
            Where-Object { Test-Path -LiteralPath $_ } |
            Select-Object -First 1
        if ($latest) { return $latest }
    }
    $bundled = Join-Path $env:LOCALAPPDATA "Programs\ai.opencode.desktop\opencode-cli.exe"
    if (Test-Path -LiteralPath $bundled) { return $bundled }
    return $null
}

function Resolve-OpenCodeDesktop {
    if ($env:OPENCODE_DESKTOP_PATH -and (Test-Path -LiteralPath $env:OPENCODE_DESKTOP_PATH)) { return $env:OPENCODE_DESKTOP_PATH }
    $cand = Join-Path $env:LOCALAPPDATA "Programs\ai.opencode.desktop\opencode-desktop.exe"
    if (Test-Path -LiteralPath $cand) { return $cand }
    return $null
}

function Test-LocalPortListening([int]$Port) {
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

function Get-OvpnStatus {
    try {
        return Invoke-RestMethod -Uri "$controlUrl/status?tunnel=opencode" -TimeoutSec 2 -ErrorAction Stop
    } catch {
        return $null
    }
}

function Write-ManualEpochStamp([string]$Reason, [string]$NewIp = "") {
    $dir = Split-Path -Parent $epochFile
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $stamp = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    $json = (@{
        stamp  = $stamp
        reason = $Reason
        new_ip = $NewIp
        at     = (Get-Date).ToString("o")
    } | ConvertTo-Json -Compress)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($epochFile, $json, $utf8NoBom)
}

function Start-DetachedOvpnPool {
    if (-not (Test-Path -LiteralPath $ovpnExe)) { throw "ovpn_pool.exe not found at $ovpnExe" }
    if (-not (Test-Path -LiteralPath $ovpnConfig)) { throw "config.json not found at $ovpnConfig" }
    $stateDir = Join-Path $ovpnDir "state"
    if (-not (Test-Path -LiteralPath $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
    $cmdLine = "`"$ovpnExe`" run --config `"$ovpnConfig`""
    $startup = ([wmiclass]"Win32_ProcessStartup").CreateInstance()
    $startup.ShowWindow = 0
    $res = ([wmiclass]"Win32_Process").Create($cmdLine, $ovpnDir, $startup)
    if ($res.ReturnValue -ne 0) {
        Start-Process -FilePath $ovpnExe -ArgumentList @("run", "--config", $ovpnConfig) -WorkingDirectory $ovpnDir -WindowStyle Hidden | Out-Null
    }
}

function Ensure-OvpnPlugin {
    if (Test-Path -LiteralPath $pluginSrc) {
        $dstDir = Split-Path -Parent $pluginDst
        if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Path $dstDir -Force | Out-Null }
        $needCopy = (-not (Test-Path -LiteralPath $pluginDst))
        if (-not $needCopy) {
            $h1 = (Get-FileHash -LiteralPath $pluginSrc -Algorithm SHA256).Hash
            $h2 = (Get-FileHash -LiteralPath $pluginDst -Algorithm SHA256).Hash
            $needCopy = ($h1 -ne $h2)
        }
        if ($needCopy) {
            Copy-Item -LiteralPath $pluginSrc -Destination $pluginDst -Force
        }
    }
}

function Get-ProxyAttachmentLabel {
    $cliProc = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
    if (-not $cliProc) { return "service=stopped" }
    if (Test-Path -LiteralPath $proxyMarker) {
        try {
            $m = Get-Content -LiteralPath $proxyMarker -Raw | ConvertFrom-Json
            if ($m -and ($m.pid -eq $cliProc.Id)) {
                return "service_pid=$($cliProc.Id) attached=$($m.mode) ($($m.proxy))"
            }
        } catch {}
    }
    return "service_pid=$($cliProc.Id) attached=UNPROXIED (run opencode-ovpn to rebind)"
}

$isStop   = ($args | Where-Object { $_ -in '-stop', '--stop' }).Count -gt 0
$isStatus = ($args | Where-Object { $_ -in '-status', '--status', '-ovpn-status', '--ovpn-status', '-ip', '--ip' }).Count -gt 0
$isRotate = ($args | Where-Object { $_ -in '-rotate', '--rotate', '-rotate-ip', '--rotate-ip', '-switch-ip', '--switch-ip', '-burn', '--burn' }).Count -gt 0

if ($isStatus) {
    $st = Get-OvpnStatus
    $svcLabel = Get-ProxyAttachmentLabel
    if (-not $st) {
        Write-Host "[opencode-ovpn] ovpn_pool=OFFLINE ($controlUrl) | $svcLabel" -ForegroundColor Yellow
        exit 1
    }
    $t = $st.tunnels[0]
    $burned = @()
    try {
        $bObj = Invoke-RestMethod -Uri "$controlUrl/burned" -TimeoutSec 2 -ErrorAction SilentlyContinue
        if ($bObj) { $burned = @($bObj.PSObject.Properties.Name) }
    } catch {}
    Write-Host "[opencode-ovpn] state=$($t.state) | exit_ip=$($t.exit_ip) | server=$($t.host) ($($t.country) $($t.city)) | proxy=$proxyHttp | burned_ips=$($burned.Count) | $svcLabel" -ForegroundColor Green
    exit 0
}

if ($isRotate) {
    $stBefore = Get-OvpnStatus
    if (-not $stBefore) {
        Write-Host "[opencode-ovpn] Starting ovpn_pool daemon first..." -ForegroundColor Cyan
        Start-DetachedOvpnPool
        $dl = (Get-Date).AddSeconds(20)
        while ((Get-Date) -lt $dl) {
            Start-Sleep -Milliseconds 600
            $stBefore = Get-OvpnStatus
            if ($stBefore -and $stBefore.tunnels[0].state -eq "up" -and $stBefore.tunnels[0].exit_ip) { break }
        }
        if (-not $stBefore) {
            Write-Host "[opencode-ovpn] Failed to start ovpn_pool daemon." -ForegroundColor Red
            exit 1
        }
    }
    $oldIp = $stBefore.tunnels[0].exit_ip
    $oldHost = $stBefore.tunnels[0].host
    Write-Host "[opencode-ovpn] Manual trigger: burning $oldIp ($oldHost) and switching OpenVPN server..." -ForegroundColor Cyan
    Invoke-RestMethod -Method Post -Uri "$controlUrl/burn?tunnel=opencode&reason=manual_cli" -TimeoutSec 6 | Out-Null
    $deadline = (Get-Date).AddSeconds(22)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 650
        $stAfter = Get-OvpnStatus
        if ($stAfter -and $stAfter.tunnels[0].state -eq "up" -and $stAfter.tunnels[0].exit_ip -and ($stAfter.tunnels[0].exit_ip -ne $oldIp)) {
            $t = $stAfter.tunnels[0]
            Write-ManualEpochStamp -Reason "manual-cli-ovpn-rotate" -NewIp $t.exit_ip
            Write-Host "[opencode-ovpn] Switched IP: $oldIp -> $($t.exit_ip) ($($t.host), $($t.country)) | Live quota epoch bumped" -ForegroundColor Green
            exit 0
        }
    }
    Write-Warning "[opencode-ovpn] Timed out waiting for new exit IP."
    exit 1
}

if ($isStop) {
    Write-Host "[opencode-ovpn -stop] Unsetting service proxy + stopping OpenCode & userspace OpenVPN proxy (ProtonVPN untouched)..." -ForegroundColor Cyan
    $cliExeStop = Resolve-OpenCodeCli
    if ($cliExeStop) {
        & $cliExeStop service unset env HTTP_PROXY 2>&1 | Out-Null
        & $cliExeStop service unset env HTTPS_PROXY 2>&1 | Out-Null
        & $cliExeStop service unset env http_proxy 2>&1 | Out-Null
        & $cliExeStop service unset env https_proxy 2>&1 | Out-Null
    }
    Get-Process -Name @('opencode-desktop', 'opencode-cli', 'opencode-pty') -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    Get-CimInstance Win32_Process -Filter "Name='ovpn_pool.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -and (($_.CommandLine -match [regex]::Escape($ovpnConfig)) -or ($_.CommandLine -match 'OpenCodeOVPN|Opencode-wrap|opencode_ovpn')) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Remove-Item -LiteralPath $proxyMarker -Force -ErrorAction SilentlyContinue
    Write-Host "[opencode-ovpn -stop] Done." -ForegroundColor Green
    exit 0
}

Ensure-OvpnPlugin

$st = Get-OvpnStatus
if (-not $st) {
    Write-Host "[opencode-ovpn] Starting userspace OpenVPN daemon ($proxyHttp)..." -ForegroundColor Cyan
    Start-DetachedOvpnPool
    $deadline = (Get-Date).AddSeconds(22)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 600
        $st = Get-OvpnStatus
        if ($st -and $st.tunnels[0].state -eq "up" -and $st.tunnels[0].exit_ip) { break }
    }
} elseif ($st.tunnels[0].state -ne "up") {
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 600
        $st = Get-OvpnStatus
        if ($st -and $st.tunnels[0].state -eq "up") { break }
    }
}

$tInfo = if ($st -and $st.tunnels) { $st.tunnels[0] } else { $null }
if (-not (Test-LocalPortListening $proxyPort)) {
    throw "[opencode-ovpn] OpenVPN proxy port $proxyPort failed to come up."
}

$env:HTTP_PROXY            = $proxyHttp
$env:HTTPS_PROXY           = $proxyHttp
$env:http_proxy            = $proxyHttp
$env:https_proxy           = $proxyHttp
$env:OPENCODE_OVPN_CONTROL = $controlUrl
$env:OPENCODE_OVPN_TUNNEL  = "opencode"
$env:OPENCODE_PROXY_MODE   = "ovpn"
$env:NO_PROXY              = "localhost,127.0.0.1,::1,100.64.0.0/10,100.103.67.68,100.73.48.99"
$env:no_proxy              = $env:NO_PROXY
Remove-Item Env:ALL_PROXY -ErrorAction SilentlyContinue
Remove-Item Env:all_proxy -ErrorAction SilentlyContinue

$metaFlags = @('-v','--version','-h','--help','-demon-status','--demon-status','-demon-help','--demon-help','-dry-run','--dry-run','--demon-dry-run')
$isMeta = ($args | Where-Object { $metaFlags -contains $_ }).Count -gt 0
$cliModeFlags = @('-p','--prompt','-cli','--cli','-no-launch','--no-launch')
$hasCliFlag = ($args | Where-Object { $cliModeFlags -contains $_ }).Count -gt 0
$nonFlagArgs = @($args | Where-Object { $_ -notmatch '^-' })
$hasSubcmd = ($nonFlagArgs.Count -gt 0) -and (-not (Test-Path -LiteralPath $nonFlagArgs[0] -PathType Container))
$isCliRun = (-not $isMeta) -and ($hasCliFlag -or $hasSubcmd)
$isGuiLaunch = (-not $isMeta) -and (-not $isCliRun)

# Persist OpenVPN proxy directly into OpenCode's native service config (`service.json`) so even
# `opencode reload` or launching OpenCode Desktop from the Start Menu / taskbar inherits OpenVPN!
$cliExe = Resolve-OpenCodeCli
$noProxyVal = "localhost,127.0.0.1,::1,100.64.0.0/10,100.103.67.68,100.73.48.99"
if ((-not $isMeta) -and $cliExe) {
    $svcCfgPath = Join-Path ([Environment]::GetFolderPath("UserProfile")) ".config\opencode\service.json"
    $curSvcProxy = ""
    if (Test-Path -LiteralPath $svcCfgPath) {
        try {
            $svcCfg = Get-Content -LiteralPath $svcCfgPath -Raw | ConvertFrom-Json
            if ($svcCfg.env -and $svcCfg.env.HTTPS_PROXY) { $curSvcProxy = [string]$svcCfg.env.HTTPS_PROXY }
        } catch {}
    }
    if ($curSvcProxy -ne $proxyHttp) {
        & $cliExe service set env HTTP_PROXY $proxyHttp 2>&1 | Out-Null
        & $cliExe service set env HTTPS_PROXY $proxyHttp 2>&1 | Out-Null
        & $cliExe service set env http_proxy $proxyHttp 2>&1 | Out-Null
        & $cliExe service set env https_proxy $proxyHttp 2>&1 | Out-Null
        & $cliExe service set env NO_PROXY $noProxyVal 2>&1 | Out-Null
        & $cliExe service set env no_proxy $noProxyVal 2>&1 | Out-Null
        & $cliExe service set env OPENCODE_OVPN_CONTROL $controlUrl 2>&1 | Out-Null
        & $cliExe service set env OPENCODE_OVPN_TUNNEL "opencode" 2>&1 | Out-Null
    }
    $existingCli = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
    $markerObj = $null
    if (Test-Path -LiteralPath $proxyMarker) {
        try { $markerObj = Get-Content -LiteralPath $proxyMarker -Raw | ConvertFrom-Json } catch {}
    }
    $serviceBoundToOvpn = ($curSvcProxy -eq $proxyHttp) -and ($null -ne $existingCli) -and ($null -ne $markerObj) -and ($markerObj.pid -eq $existingCli.Id) -and ($markerObj.proxy -eq $proxyHttp)
    if (-not $serviceBoundToOvpn) {
        Write-Host "[opencode-ovpn] Binding OpenCode background service onto OpenVPN ($proxyHttp)..." -ForegroundColor Cyan
        & $cliExe service restart 2>&1 | Out-Null
        Start-Sleep -Milliseconds 1200
        $restartedCli = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
        if ($restartedCli) {
            (@{ pid = $restartedCli.Id; mode = "ovpn"; proxy = $proxyHttp; updated_at = (Get-Date).ToString("o") } | ConvertTo-Json -Compress) |
                Set-Content -LiteralPath $proxyMarker -NoNewline -Encoding ASCII
        }
    }
}

$gateway = if ($env:OPENCODE_GATEWAY_SCRIPT) { $env:OPENCODE_GATEWAY_SCRIPT } else { Join-Path (Split-Path -Parent $PSScriptRoot) 'shim\opencode_gateway.ps1' }
if (-not (Test-Path -LiteralPath $gateway)) {
    $legacyGateway = 'E:\03_Devops\AntigravityManager\bin\opencode_gateway.ps1'
    if (Test-Path -LiteralPath $legacyGateway) { $gateway = $legacyGateway }
}
$ipLabel = if ($tInfo -and $tInfo.exit_ip) { "$($tInfo.exit_ip) ($($tInfo.country))" } else { "connected" }
Write-Host "[opencode-ovpn] Routing OpenCode via OpenVPN ($proxyHttp -> $ipLabel) | ProtonVPN untouched" -ForegroundColor Green

# Thin CLI subcommands (`run`, `api`, `models`, `reload`, etc.) only talk over loopback HTTP to
# the local `serve --service` on 127.0.0.1:28894. Clear HTTP_PROXY/HTTPS_PROXY before invoking the
# thin CLI client so it never tries to tunnel 127.0.0.1:28894 through the remote OpenVPN server!
if ($isCliRun -or $isMeta) {
    Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:http_proxy -ErrorAction SilentlyContinue
    Remove-Item Env:https_proxy -ErrorAction SilentlyContinue
}

$env:OPENCODE_GATEWAY_PROXIED = "1"
& $gateway @args
$code = $LASTEXITCODE

if ($isGuiLaunch) {
    $newCli = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
    if ($newCli) {
        (@{ pid = $newCli.Id; mode = "ovpn"; proxy = $proxyHttp; updated_at = (Get-Date).ToString("o") } | ConvertTo-Json -Compress) |
            Set-Content -LiteralPath $proxyMarker -NoNewline -Encoding ASCII
    }
}

exit $code
