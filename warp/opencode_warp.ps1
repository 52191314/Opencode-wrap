#requires -Version 5.1
<#
.SYNOPSIS
    Launches OpenCode (GUI or CLI) routed EXCLUSIVELY through Cloudflare WARP's
    local HTTP CONNECT proxy (127.0.0.1:40000), leaving ProtonVPN untouched for Windows.
    Automatically ensures CloudflareWARP service, WARP proxy mode/port/connection, and
    CloudflareWARP_AutoRotate (with -ProxyPort) are running before forwarding args
    (-demon, run, etc.) straight to opencode_gateway.ps1.
    Use -stop (or --stop) to stop CloudflareWARP_AutoRotate, stray warp_autorotate.ps1
    processes, OpenCode (desktop/cli/pty), and disconnect WARP (leaving ProtonVPN intact).
#>

$warpDir = if ($PSScriptRoot) { $PSScriptRoot } else { "E:\03_Devops\CloudflareWARP" }
$repoRoot = Split-Path -Parent $warpDir
$proxyPort = if ($env:WARP_PROXY_PORT) { [int]$env:WARP_PROXY_PORT } else { 40000 }
$proxyHttp = "http://127.0.0.1:$proxyPort"
function Resolve-WarpCliPath {
    if ($env:WARP_CLI_PATH -and (Test-Path -LiteralPath $env:WARP_CLI_PATH)) { return $env:WARP_CLI_PATH }
    $cmd = Get-Command warp-cli -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return "C:\Program Files\Cloudflare\Cloudflare WARP\warp-cli.exe"
}
$warpCli = Resolve-WarpCliPath
$warpServiceName = "CloudflareWARP"
$markerFile = "$env:TEMP\opencode_warp_daemon.pid"
$proxyMarker = "$env:TEMP\opencode_active_proxy.json"
$ovpnDir = if ($env:OPENCODE_OVPN_DIR) { $env:OPENCODE_OVPN_DIR } else { Join-Path $repoRoot 'ovpn' }
if (-not (Test-Path -LiteralPath (Join-Path $ovpnDir 'opencode_ovpn.ps1'))) {
    $legacyOvpnDir = 'E:\03_Devops\OpenCodeOVPN'
    if (Test-Path -LiteralPath (Join-Path $legacyOvpnDir 'opencode_ovpn.ps1')) { $ovpnDir = $legacyOvpnDir }
}
$env:OPENCODE_OVPN_DIR = $ovpnDir
$pluginSrc = Join-Path $ovpnDir "ovpn-autorotate.ts"
$pluginDst = Join-Path ([Environment]::GetFolderPath("UserProfile")) ".config\opencode\plugins\ovpn-autorotate.ts"
$rotateTaskName = "CloudflareWARP_AutoRotate"
$rotateScript = Join-Path $warpDir "warp_autorotate.ps1"
if (-not (Test-Path -LiteralPath $rotateScript)) { $rotateScript = "E:\03_Devops\CloudflareWARP\warp_autorotate.ps1" }
$rotateIntervalSec = 300

function Test-LocalPortListening([int]$Port) {
    $tcp = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $tcp.BeginConnect("127.0.0.1", $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(1200, $false)
        return ($ok -and $tcp.Connected)
    } catch {
        return $false
    } finally {
        $tcp.Close()
    }
}

$isStop = ($args | Where-Object { $_ -in '-stop', '--stop' }).Count -gt 0
$isRotate = ($args | Where-Object { $_ -in '-rotate', '--rotate', '-rotate-ip', '--rotate-ip', '-switch-ip', '--switch-ip' }).Count -gt 0
$isStatus = ($args | Where-Object { $_ -in '-status', '--status', '-ip', '--ip' }).Count -gt 0
$isForceWarp = ($args | Where-Object { $_ -in '-force-warp', '--force-warp' }).Count -gt 0
$isDryRun = ($args | Where-Object { $_ -in '-dry-run', '--dry-run' }).Count -gt 0
$epochFile = Join-Path $ovpnDir "state\manual_epoch.json"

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

if ($isStatus) {
    $tr = (& curl.exe -sS --max-time 8 -x $proxyHttp https://cloudflare.com/cdn-cgi/trace 2>&1) -join "`n"
    $ip = if ($tr -match 'ip=([^\r\n]+)') { $Matches[1] } else { "OFFLINE" }
    $colo = if ($tr -match 'colo=([^\r\n]+)') { $Matches[1] } else { "?" }
    $warp = if ($tr -match 'warp=([^\r\n]+)') { $Matches[1] } else { "?" }
    Write-Host "[opencode-warp] proxy=$proxyHttp | exit_ip=$ip | colo=$colo | warp=$warp" -ForegroundColor Green
    exit 0
}

if ($isRotate) {
    Write-Host "[opencode-warp] Manual trigger: re-registering & rotating Cloudflare WARP proxy exit IP ($proxyHttp)..." -ForegroundColor Cyan
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $rotateScript -IntervalSeconds 0 -ReRegister -ProxyPort $proxyPort
    & $warpCli --accept-tos mode proxy 2>&1 | Out-Null
    & $warpCli --accept-tos proxy port $proxyPort 2>&1 | Out-Null
    & $warpCli --accept-tos connect 2>&1 | Out-Null
    $eDir = Split-Path -Parent $epochFile
    if (-not (Test-Path -LiteralPath $eDir)) { New-Item -ItemType Directory -Path $eDir -Force | Out-Null }
    $stamp = [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($epochFile, (@{ stamp = $stamp; reason = "manual-cli-warp-rotate"; at = (Get-Date).ToString("o") } | ConvertTo-Json -Compress), $utf8NoBom)
    Write-Host "[opencode-warp] Live quota epoch bumped." -ForegroundColor Green
    exit 0
}

if ($isStop) {
    $prefix = if ($isDryRun) { "[opencode-warp -stop --dry-run]" } else { "[opencode-warp -stop]" }
    Write-Host "$prefix Stopping OpenCode + WARP stack (ProtonVPN untouched)..." -ForegroundColor Cyan

    # 1. Stop scheduled auto-rotate task (avoids Task Scheduler RestartCount respawn)
    $task = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
    if ($task) {
        if ($task.State -eq 'Running') {
            if ($isDryRun) {
                Write-Host "  [DRY] Stop scheduled task: $rotateTaskName (currently $($task.State))" -ForegroundColor Yellow
            } else {
                Stop-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
                Write-Host "  [OK] Stopped scheduled task: $rotateTaskName" -ForegroundColor Green
            }
        } else {
            Write-Host "  [--] Scheduled task $rotateTaskName already $($task.State)" -ForegroundColor DarkGray
        }
    } else {
        Write-Host "  [--] Scheduled task $rotateTaskName not found" -ForegroundColor DarkGray
    }

    # 2. Stop any stray warp_autorotate.ps1 processes (excluding self)
    $rotProcs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
        ($_.ProcessId -ne $PID) -and ($_.CommandLine -match 'warp_autorotate\.ps1')
    })
    if ($rotProcs.Count -gt 0) {
        foreach ($rp in $rotProcs) {
            if ($isDryRun) {
                Write-Host "  [DRY] Stop process: $($rp.Name) (PID $($rp.ProcessId))" -ForegroundColor Yellow
            } else {
                Stop-Process -Id $rp.ProcessId -Force -ErrorAction SilentlyContinue
                Write-Host "  [OK] Stopped process: $($rp.Name) (PID $($rp.ProcessId))" -ForegroundColor Green
            }
        }
    } else {
        Write-Host "  [--] No stray warp_autorotate.ps1 processes" -ForegroundColor DarkGray
    }

    # 3. Stop OpenCode processes (desktop, cli, pty)
    $ocNames = @('opencode-desktop', 'opencode-cli', 'opencode-pty')
    $ocProcs = @(Get-Process -Name $ocNames -ErrorAction SilentlyContinue)
    if ($ocProcs.Count -gt 0) {
        foreach ($p in $ocProcs) {
            if ($isDryRun) {
                Write-Host "  [DRY] Stop process: $($p.ProcessName) (PID $($p.Id))" -ForegroundColor Yellow
            } else {
                Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
                Write-Host "  [OK] Stopped process: $($p.ProcessName) (PID $($p.Id))" -ForegroundColor Green
            }
        }
    } else {
        Write-Host "  [--] No OpenCode processes running" -ForegroundColor DarkGray
    }

    # 4. Remove daemon PID marker file
    if (Test-Path -LiteralPath $markerFile) {
        if ($isDryRun) {
            Write-Host "  [DRY] Remove marker file: $markerFile" -ForegroundColor Yellow
        } else {
            Remove-Item -LiteralPath $markerFile -Force -ErrorAction SilentlyContinue
            Write-Host "  [OK] Removed marker file: $markerFile" -ForegroundColor Green
        }
    } else {
        Write-Host "  [--] No PID marker file present" -ForegroundColor DarkGray
    }

    # 5. Disconnect Cloudflare WARP (leaves warp-svc running for next opencode-warp launch)
    if (Test-Path -LiteralPath $warpCli) {
        if ($isDryRun) {
            $curStatus = ((& $warpCli --accept-tos status 2>&1) | Select-Object -First 1) -join " "
            Write-Host "  [DRY] Disconnect WARP (current: $curStatus)" -ForegroundColor Yellow
        } else {
            & $warpCli --accept-tos disconnect 2>&1 | Out-Null
            Start-Sleep -Milliseconds 1500
            $curStatus = ((& $warpCli --accept-tos status 2>&1) | Select-Object -First 1) -join " "
            $stillListening = Test-LocalPortListening $proxyPort
            $portState = if ($stillListening) { "still listening" } else { "closed" }
            Write-Host "  [OK] WARP disconnect sent -> $curStatus | 127.0.0.1:$proxyPort $portState" -ForegroundColor Green
        }
    } else {
        Write-Host "  [--] warp-cli.exe not found at $warpCli" -ForegroundColor DarkGray
    }

    Write-Host "$prefix Done." -ForegroundColor Cyan
    exit 0
}

# Distinguish GUI launch vs CLI invocation vs quick meta flags (--version/--help/--dry-run)
# Meta/dry-run invocations skip WARP service, proxy, and scheduled-task mutations.
$metaFlags = @('-v','--version','-h','--help','-demon-status','--demon-status','-demon-help','--demon-help','-dry-run','--dry-run','--demon-dry-run')
$isMeta = ($args | Where-Object { $metaFlags -contains $_ }).Count -gt 0

$proxyListening = Test-LocalPortListening $proxyPort
if (-not $isMeta) {
    # 1. Ensure CloudflareWARP Windows service (warp-svc) is running
    $warpSvc = Get-Service -Name $warpServiceName -ErrorAction SilentlyContinue
    if ($warpSvc -and $warpSvc.Status -ne 'Running') {
        Write-Host "[opencode-warp] Starting Windows service '$warpServiceName'..." -ForegroundColor Cyan
        try {
            Start-Service -Name $warpServiceName -ErrorAction Stop
            $svcDeadline = (Get-Date).AddSeconds(10)
            while ((Get-Date) -lt $svcDeadline) {
                $warpSvc.Refresh()
                if ($warpSvc.Status -eq 'Running') { break }
                Start-Sleep -Milliseconds 500
            }
        } catch {
            Write-Warning "Failed to start '$warpServiceName' (may require an elevated shell): $($_.Exception.Message)"
        }
    }

    # 2. Ensure WARP local proxy port is listening (proxy mode + port + connect)
    if (-not $proxyListening) {
        Write-Host "[opencode-warp] Starting WARP proxy on 127.0.0.1:$proxyPort..." -ForegroundColor Cyan
        if (Test-Path -LiteralPath $warpCli) {
            & $warpCli --accept-tos mode proxy 2>&1 | Out-Null
            & $warpCli --accept-tos proxy port $proxyPort 2>&1 | Out-Null
            & $warpCli --accept-tos connect 2>&1 | Out-Null
            $proxyDeadline = (Get-Date).AddSeconds(15)
            while ((Get-Date) -lt $proxyDeadline) {
                if (Test-LocalPortListening $proxyPort) {
                    $proxyListening = $true
                    break
                }
                Start-Sleep -Seconds 1
            }
        } else {
            Write-Warning "warp-cli.exe not found at $warpCli"
        }
    }

    # 3. Ensure CloudflareWARP_AutoRotate scheduled task exists (with -ProxyPort) and is running
    if (Test-Path -LiteralPath $rotateScript) {
        $rotArgs = "--headless powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$rotateScript`" -IntervalSeconds $rotateIntervalSec -ProxyPort $proxyPort"
        $task = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
        if (-not $task) {
            try {
                $action = New-ScheduledTaskAction -Execute "C:\Windows\System32\conhost.exe" -Argument $rotArgs
                $trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
                $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1) -ExecutionTimeLimit (New-TimeSpan -Seconds 0)
                $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
                Register-ScheduledTask -TaskName $rotateTaskName -Action $action -Trigger $trigger -Settings $settings -Principal $principal -Force -ErrorAction Stop | Out-Null
                $task = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
                Write-Host "[opencode-warp] Registered scheduled task '$rotateTaskName' (-ProxyPort $proxyPort)" -ForegroundColor Cyan
            } catch {
                Write-Warning "Failed to register '$rotateTaskName': $($_.Exception.Message)"
            }
        } elseif ($task.Actions) {
            $curArgs = [string](($task.Actions | Select-Object -First 1).Arguments)
            $taskUsesRepoSchema = ($curArgs -match [regex]::Escape($rotateScript)) -and ($curArgs -match "-ProxyPort\s+\d+")
            if (($curArgs -match 'warp_autorotate\.ps1') -and (-not $taskUsesRepoSchema)) {
                $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
                if ($isAdmin) {
                    try {
                        $updatedAction = New-ScheduledTaskAction -Execute "C:\Windows\System32\conhost.exe" -Argument $rotArgs
                        Set-ScheduledTask -TaskName $rotateTaskName -Action $updatedAction -ErrorAction Stop | Out-Null
                        $task = Get-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
                        Write-Host "[opencode-warp] Updated '$rotateTaskName' action to this repo with -ProxyPort $proxyPort" -ForegroundColor Cyan
                    } catch {
                        Write-Warning "Failed to update '$rotateTaskName' action: $($_.Exception.Message)"
                    }
                } else {
                    Write-Host "[opencode-warp] Note: '$rotateTaskName' uses a different script/args (run opencode-warp once as Admin or run install.ps1 to update)." -ForegroundColor DarkGray
                }
            }
        }
        if ($task) {
            $taskArgsNow = [string](($task.Actions | Select-Object -First 1).Arguments)
            $taskHasProxy = $taskArgsNow -match "-ProxyPort\s+$proxyPort\b"
            $taskUsesRepo = $taskArgsNow -match [regex]::Escape($rotateScript)
            $needsTaskRestart = ($task.State -ne 'Running') -or (-not $taskUsesRepo) -or (-not $taskHasProxy)
            if ((-not $needsTaskRestart) -and $taskUsesRepo) {
                $staleRot = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
                    ($_.CommandLine -match 'warp_autorotate\.ps1') -and (
                        ($_.CommandLine -notmatch [regex]::Escape($rotateScript)) -or
                        ($_.CommandLine -notmatch "-ProxyPort\s+$proxyPort\b")
                    )
                })
                if ($staleRot.Count -gt 0) {
                    Write-Host "[opencode-warp] Restarting '$rotateTaskName' so running process picks up repo script/args..." -ForegroundColor Cyan
                    try {
                        Stop-ScheduledTask -TaskName $rotateTaskName -ErrorAction Stop
                        Start-Sleep -Milliseconds 700
                    } catch {
                        Write-Warning "Failed to stop stale '$rotateTaskName': $($_.Exception.Message)"
                    }
                    foreach ($sr in $staleRot) {
                        Stop-Process -Id $sr.ProcessId -Force -ErrorAction SilentlyContinue
                    }
                    $needsTaskRestart = $true
                }
            }
            if ($needsTaskRestart) {
                try {
                    Stop-ScheduledTask -TaskName $rotateTaskName -ErrorAction SilentlyContinue
                    Start-Sleep -Milliseconds 500
                    Start-ScheduledTask -TaskName $rotateTaskName -ErrorAction Stop
                    Write-Host "[opencode-warp] Started scheduled task '$rotateTaskName'" -ForegroundColor Green
                } catch {
                    Write-Warning "Failed to start '$rotateTaskName': $($_.Exception.Message)"
                }
            }
        }
    }
}

# If WARP's local Cloudflare PoP is currently 429-saturated on opencode.ai free models,
# automatically fail over to userspace OpenVPN (`opencode_ovpn.ps1`) unless `-force-warp` is passed.
$ovpnScript = Join-Path $ovpnDir "opencode_ovpn.ps1"
if (-not (Test-Path -LiteralPath $ovpnScript)) { $ovpnScript = "E:\03_Devops\OpenCodeOVPN\opencode_ovpn.ps1" }
$quotaChecker = Join-Path $warpDir "check_warp_quota.py"
if (-not (Test-Path -LiteralPath $quotaChecker)) { $quotaChecker = "E:\03_Devops\CloudflareWARP\check_warp_quota.py" }
$pythonCmd = Get-Command python.exe -ErrorAction SilentlyContinue
if ((-not $isMeta) -and (-not $isForceWarp) -and $proxyListening -and $pythonCmd -and (Test-Path -LiteralPath $ovpnScript) -and (Test-Path -LiteralPath $quotaChecker)) {
    $qOut = & $pythonCmd.Source $quotaChecker $proxyHttp 2>&1
    $qCode = $LASTEXITCODE
    if ($qCode -eq 42) {
        Write-Host "[opencode-warp] WARP PoP ($proxyHttp) is 429-limited on opencode.ai -> auto-failing over to OpenVPN (127.0.0.1:18981)..." -ForegroundColor Yellow
        $cleanArgs = @($args | Where-Object { $_ -notin @('-force-warp', '--force-warp') })
        & $ovpnScript @cleanArgs
        exit $LASTEXITCODE
    }
}

# Scope HTTP/HTTPS proxy env vars ONLY to this process & children.
# IMPORTANT: Do NOT set ALL_PROXY=socks5://... because OpenCode's embedded Rust hyper-util
# client expects HTTP proxy URLs; HTTP_PROXY/HTTPS_PROXY=http://127.0.0.1:40000 works cleanly
# across both Bun fetch (CONNECT opencode.ai:443) and Rust hyper.
# In warp mode there may be no local proxy port; then system-wide WARP routing is used
# instead of a non-listening local proxy URL.
if ($proxyListening) {
    $env:HTTP_PROXY  = $proxyHttp
    $env:HTTPS_PROXY = $proxyHttp
    $env:http_proxy  = $proxyHttp
    $env:https_proxy = $proxyHttp
    $env:OPENCODE_PROXY_MODE = "warp"
    $env:OPENCODE_OVPN_CONTROL = "http://127.0.0.1:0"
    Remove-Item Env:ALL_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:all_proxy -ErrorAction SilentlyContinue
} else {
    Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:http_proxy -ErrorAction SilentlyContinue
    Remove-Item Env:https_proxy -ErrorAction SilentlyContinue
    Remove-Item Env:ALL_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:all_proxy -ErrorAction SilentlyContinue
    Write-Host "[opencode-warp] WARNING: WARP proxy port $proxyPort is not listening; OpenCode will use the system network path without WARP. Run install.ps1 as Administrator or fix WARP to restore proxy routing." -ForegroundColor Yellow
}
$env:NO_PROXY    = "localhost,127.0.0.1,::1,100.64.0.0/10,100.103.67.68,100.73.48.99"
$env:no_proxy    = $env:NO_PROXY

if (Test-Path -LiteralPath $pluginSrc) {
    $pDir = Split-Path -Parent $pluginDst
    if (-not (Test-Path -LiteralPath $pDir)) { New-Item -ItemType Directory -Path $pDir -Force | Out-Null }
    Copy-Item -LiteralPath $pluginSrc -Destination $pluginDst -Force
}

$cliModeFlags = @('-p','--prompt','-cli','--cli','-no-launch','--no-launch')
$hasCliFlag = ($args | Where-Object { $cliModeFlags -contains $_ }).Count -gt 0
$nonFlagArgs = @($args | Where-Object { $_ -notmatch '^-' })
$hasSubcmd = ($nonFlagArgs.Count -gt 0) -and (-not (Test-Path -LiteralPath $nonFlagArgs[0] -PathType Container))
$isCliRun = (-not $isMeta) -and ($hasCliFlag -or $hasSubcmd)
$isGuiLaunch = (-not $isMeta) -and (-not $isCliRun)
$cliExe = Resolve-OpenCodeCli
$noProxyVal = "localhost,127.0.0.1,::1,100.64.0.0/10,100.103.67.68,100.73.48.99"
if ((-not $isMeta) -and $cliExe -and $proxyListening) {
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
        & $cliExe service set env OPENCODE_OVPN_CONTROL "http://127.0.0.1:0" 2>&1 | Out-Null
    }
    $existingCli = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
    $markerObj = $null
    if (Test-Path -LiteralPath $proxyMarker) {
        try { $markerObj = Get-Content -LiteralPath $proxyMarker -Raw | ConvertFrom-Json } catch {}
    }
    $serviceBoundToWarp = ($curSvcProxy -eq $proxyHttp) -and ($null -ne $existingCli) -and ($null -ne $markerObj) -and ($markerObj.pid -eq $existingCli.Id) -and ($markerObj.proxy -eq $proxyHttp)
    if (-not $serviceBoundToWarp) {
        Write-Host "[opencode-warp] Binding OpenCode background service onto WARP ($proxyHttp)..." -ForegroundColor Cyan
        & $cliExe service restart 2>&1 | Out-Null
        Start-Sleep -Milliseconds 1200
        $restartedCli = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
        if ($restartedCli) {
            Set-Content -LiteralPath $markerFile -Value "$($restartedCli.Id)" -NoNewline -Encoding ASCII
            (@{ pid = $restartedCli.Id; mode = "warp"; proxy = $proxyHttp; updated_at = (Get-Date).ToString("o") } | ConvertTo-Json -Compress) |
                Set-Content -LiteralPath $proxyMarker -NoNewline -Encoding ASCII
        }
    }
}

$forwardArgs = [System.Collections.Generic.List[string]]::new()
foreach ($a in $args) {
    if ($a -in '-force-warp', '--force-warp') { continue }
    $forwardArgs.Add([string]$a)
}

$gateway = if ($env:OPENCODE_GATEWAY_SCRIPT) { $env:OPENCODE_GATEWAY_SCRIPT } else { Join-Path $repoRoot "shim\opencode_gateway.ps1" }
if (-not (Test-Path -LiteralPath $gateway)) { $gateway = "E:\03_Devops\AntigravityManager\bin\opencode_gateway.ps1" }
if (-not (Test-Path -LiteralPath $gateway)) {
    throw "opencode_gateway.ps1 not found at $gateway"
}

if ($proxyListening) {
    Write-Host "[opencode-warp] Routing OpenCode outbound HTTPS via WARP ($proxyHttp) | System stays on ProtonVPN" -ForegroundColor Green
} else {
    Write-Host "[opencode-warp] Launching OpenCode via WARP system tunnel (local proxy not active)" -ForegroundColor Green
}
if ($isCliRun -or $isMeta) {
    Remove-Item Env:HTTP_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:HTTPS_PROXY -ErrorAction SilentlyContinue
    Remove-Item Env:http_proxy -ErrorAction SilentlyContinue
    Remove-Item Env:https_proxy -ErrorAction SilentlyContinue
}
$env:OPENCODE_GATEWAY_PROXIED = "1"
& $gateway @forwardArgs
$code = $LASTEXITCODE

if ($isGuiLaunch) {
    $cliDeadline = (Get-Date).AddSeconds(15)
    $newCli = $null
    while ((Get-Date) -lt $cliDeadline) {
        $newCli = Get-Process opencode-cli -ErrorAction SilentlyContinue | Sort-Object StartTime -Descending | Select-Object -First 1
        if ($newCli) { break }
        Start-Sleep -Milliseconds 250
    }
    if ($newCli) {
        Set-Content -LiteralPath $markerFile -Value "$($newCli.Id)" -NoNewline -Encoding ASCII
        (@{ pid = $newCli.Id; mode = "warp"; proxy = $proxyHttp; updated_at = (Get-Date).ToString("o") } | ConvertTo-Json -Compress) |
            Set-Content -LiteralPath $proxyMarker -NoNewline -Encoding ASCII
    }
}

exit $code
