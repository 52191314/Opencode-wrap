<#
.SYNOPSIS
    Shared DEMON v4.2 sidecar client and compact behavioral contract formatter
    for Proxymateur CLI gateways (codex, claude, hermes, agy).

.DESCRIPTION
    Communicates with the local DEMON v4.2 HTTP sidecar (default http://127.0.0.1:8099,
    overridable via $env:DEMON_V4_URL).
    - Fast health check (GET /health) bounded to <= 300ms via async TCP pre-check +
      HttpWebRequest with Proxy=$null so offline sidecar adds zero noticeable delay.
    - Route call (POST /api/v4/route) with UTF-8 JSON body and 20s timeout.
    - Compact behavioral contract formatter (~500-700 bytes vs 7.9 KB static persona).
    - 100% Windows PowerShell 5.1 & PowerShell 7+ compatible; zero leaked handles.
#>

function Get-DemonV4BaseUrl {
    if ($env:DEMON_V4_URL -and (-not [string]::IsNullOrWhiteSpace($env:DEMON_V4_URL))) {
        return $env:DEMON_V4_URL.Trim().TrimEnd('/')
    }
    return 'http://127.0.0.1:8099'
}

function Test-DemonV4WebPackageJson {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        return [bool]($raw -match '"(react|next|vue|svelte|astro|vite|tailwindcss)"')
    } catch { return $false }
}

function Get-DemonCwdMarkers {
    param([string]$DirPath = '')
    if ([string]::IsNullOrWhiteSpace($DirPath)) {
        $DirPath = (Get-Location).Path
    }
    $markers = [System.Collections.Generic.List[string]]::new()
    if (-not $DirPath -or (-not (Test-Path -LiteralPath $DirPath))) {
        return ,@()
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    # 1. Prioritize canonical root manifest files first
    $priorityFiles = @(
        'Cargo.toml', 'package.json', 'pyproject.toml', 'setup.py', 'requirements.txt',
        'CMakeLists.txt', 'Makefile', 'go.mod', 'tsconfig.json', 'vite.config.ts',
        'vite.config.js', 'next.config.js', 'next.config.mjs', 'tauri.conf.json'
    )
    $hasRootSystems = $false
    $hasRootWeb     = $false
    foreach ($pf in $priorityFiles) {
        $fullPf = Join-Path $DirPath $pf
        if (Test-Path -LiteralPath $fullPf) {
            if ($seen.Add($pf)) { $markers.Add($pf) }
            if ($pf -in @('Cargo.toml', 'CMakeLists.txt', 'Makefile')) { $hasRootSystems = $true }
            if ($pf -eq 'package.json' -and (Test-DemonV4WebPackageJson -Path $fullPf)) { $hasRootWeb = $true }
        }
    }
    if (Test-Path -LiteralPath (Join-Path $DirPath 'src-tauri\Cargo.toml')) {
        if ($seen.Add('src-tauri/Cargo.toml')) { $markers.Add('src-tauri/Cargo.toml') }
        $hasRootSystems = $true
    }

    # 2. Shallow 2-level manifest census (child/ + child/grandchild/) for polyglot/monorepo layouts
    #    (e.g. Intra-farm native_rust/*/Cargo.toml), skipping hidden & build/vendor dirs, capped cleanly
    if (-not $hasRootSystems -or -not $hasRootWeb) {
        $junk = @('node_modules', 'target', 'dist', 'build', 'obj', 'bin', '__pycache__', 'vendor', '.git', 'venv', '.venv')
        $subManifestCount = 0
        $maxSubManifests  = 6
        $topDirs = @()
        try {
            $topDirs = @(Get-ChildItem -LiteralPath $DirPath -Directory -ErrorAction SilentlyContinue |
                Where-Object { (-not $_.Name.StartsWith('.')) -and ($junk -notcontains $_.Name) } |
                Sort-Object Name)
        } catch {}

        foreach ($td in $topDirs) {
            if ($subManifestCount -ge $maxSubManifests) { break }
            foreach ($mf in @('Cargo.toml', 'CMakeLists.txt', 'Makefile')) {
                if ($subManifestCount -ge $maxSubManifests) { break }
                if (Test-Path -LiteralPath (Join-Path $td.FullName $mf)) {
                    $rel = "$($td.Name)/$mf"
                    if ($seen.Add($rel)) {
                        $markers.Add($rel)
                        $subManifestCount++
                    }
                }
            }
            if ($subManifestCount -lt $maxSubManifests) {
                $tdPkg = Join-Path $td.FullName 'package.json'
                if (Test-DemonV4WebPackageJson -Path $tdPkg) {
                    $rel = "$($td.Name)/package.json"
                    if ($seen.Add($rel)) {
                        $markers.Add($rel)
                        $subManifestCount++
                    }
                }
            }

            if ($subManifestCount -ge $maxSubManifests) { break }
            $subDirs = @()
            try {
                $subDirs = @(Get-ChildItem -LiteralPath $td.FullName -Directory -ErrorAction SilentlyContinue |
                    Where-Object { (-not $_.Name.StartsWith('.')) -and ($junk -notcontains $_.Name) } |
                    Sort-Object Name)
            } catch {}
            foreach ($sd in $subDirs) {
                if ($subManifestCount -ge $maxSubManifests) { break }
                foreach ($mf in @('Cargo.toml', 'CMakeLists.txt', 'Makefile')) {
                    if ($subManifestCount -ge $maxSubManifests) { break }
                    if (Test-Path -LiteralPath (Join-Path $sd.FullName $mf)) {
                        $rel = "$($td.Name)/$($sd.Name)/$mf"
                        if ($seen.Add($rel)) {
                            $markers.Add($rel)
                            $subManifestCount++
                        }
                    }
                }
                if ($subManifestCount -lt $maxSubManifests) {
                    $sdPkg = Join-Path $sd.FullName 'package.json'
                    if (Test-DemonV4WebPackageJson -Path $sdPkg) {
                        $rel = "$($td.Name)/$($sd.Name)/package.json"
                        if ($seen.Add($rel)) {
                            $markers.Add($rel)
                            $subManifestCount++
                        }
                    }
                }
            }
        }
    }

    # 3. Add grounded top-level source/config files (capped at 24 total)
    $allowedExts = @(
        '.py', '.rs', '.ts', '.tsx', '.js', '.jsx', '.go', '.c', '.cpp', '.h', '.hpp',
        '.ps1', '.sh', '.toml', '.json', '.yaml', '.yml', '.sql'
    )
    try {
        $files = @(Get-ChildItem -LiteralPath $DirPath -File -ErrorAction SilentlyContinue | Sort-Object Name)
        foreach ($f in $files) {
            if ($markers.Count -ge 24) { break }
            if ($f.Name.StartsWith('.')) { continue }
            $ext = $f.Extension.ToLowerInvariant()
            if ($allowedExts -contains $ext) {
                if ($seen.Add($f.Name)) { $markers.Add($f.Name) }
            }
        }
    } catch {}

    return ,([string[]]$markers.ToArray())
}

function Test-DemonV4TcpReachable {
    param(
        [string]$HostName,
        [int]$Port,
        [int]$TimeoutMs = 200
    )
    $tcp = $null
    $ar  = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect($HostName, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            return $false
        }
        $tcp.EndConnect($ar)
        return $tcp.Connected
    } catch {
        return $false
    } finally {
        if ($null -ne $ar) {
            try { $ar.AsyncWaitHandle.Close() } catch {}
        }
        if ($null -ne $tcp) {
            try { $tcp.Close() } catch {}
            try { $tcp.Dispose() } catch {}
        }
    }
}

function Get-DemonV4Health {
    param(
        [string]$BaseUrl = '',
        [int]$TimeoutMs = 300
    )
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
        $BaseUrl = Get-DemonV4BaseUrl
    }
    $uri = $null
    try {
        $uri = New-Object System.Uri($BaseUrl)
    } catch {
        return $null
    }

    # Fast TCP connect bound avoids Windows Winsock 1-2s loopback SYN retry delay when offline
    $tcpBudget = if ($TimeoutMs -gt 180) { 180 } else { $TimeoutMs }
    if (-not (Test-DemonV4TcpReachable -HostName $uri.Host -Port $uri.Port -TimeoutMs $tcpBudget)) {
        return $null
    }

    $req        = $null
    $ar         = $null
    $resp       = $null
    $respStream = $null
    $reader     = $null
    try {
        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create("$BaseUrl/health"))
        $req.Method = 'GET'
        $req.Proxy = $null
        $req.KeepAlive = $false
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.Accept = 'application/json'

        $ar = $req.BeginGetResponse($null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            try { $req.Abort() } catch {}
            return $null
        }
        $resp = [System.Net.HttpWebResponse]$req.EndGetResponse($ar)
        if ([int]$resp.StatusCode -ne 200) {
            return $null
        }
        $respStream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        if ([string]::IsNullOrWhiteSpace($body)) {
            return $null
        }
        return ($body | ConvertFrom-Json)
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            try { $_.Exception.Response.Dispose() } catch {}
        }
        return $null
    } catch {
        return $null
    } finally {
        if ($null -ne $ar)         { try { $ar.AsyncWaitHandle.Close() } catch {} }
        if ($null -ne $reader)     { try { $reader.Dispose() } catch {} }
        if ($null -ne $respStream) { try { $respStream.Dispose() } catch {} }
        if ($null -ne $resp)       { try { $resp.Dispose() } catch {} }
    }
}

function Test-DemonV4Health {
    param(
        [string]$BaseUrl = '',
        [int]$TimeoutMs = 300
    )
    $h = Get-DemonV4Health -BaseUrl $BaseUrl -TimeoutMs $TimeoutMs
    if ($null -eq $h) { return $false }
    if ($h.PSObject.Properties['backend_ready'] -and ($h.backend_ready -eq $true)) {
        return $true
    }
    return $false
}

function Invoke-DemonV4Route {
    param(
        [string]$Prompt,
        [string[]]$CwdMarkers = @(),
        [string]$ExplicitDomain = $null,
        [string]$BaseUrl = '',
        [int]$HealthTimeoutMs = 300,
        [int]$RouteTimeoutMs = 20000
    )

    if ([string]::IsNullOrWhiteSpace($Prompt)) {
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
        $BaseUrl = Get-DemonV4BaseUrl
    }

    # Fast health check (<= 300ms); returns $null immediately when sidecar is offline
    if (-not (Test-DemonV4Health -BaseUrl $BaseUrl -TimeoutMs $HealthTimeoutMs)) {
        return $null
    }

    $cleanMarkers = @()
    if ($null -ne $CwdMarkers) {
        $cleanMarkers = @($CwdMarkers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    }
    $expDomain = if ([string]::IsNullOrWhiteSpace($ExplicitDomain)) { $null } else { $ExplicitDomain.Trim().ToLowerInvariant() }

    $payload = [ordered]@{
        prompt          = $Prompt
        cwd_markers     = $cleanMarkers
        explicit_domain = $expDomain
    }
    $jsonBody = ($payload | ConvertTo-Json -Depth 4 -Compress)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $bodyBytes = $utf8NoBom.GetBytes($jsonBody)

    $req        = $null
    $reqStream  = $null
    $resp       = $null
    $respStream = $null
    $reader     = $null
    try {
        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create("$BaseUrl/api/v4/route"))
        $req.Method = 'POST'
        $req.Proxy = $null
        $req.KeepAlive = $false
        $req.Timeout = $RouteTimeoutMs
        $req.ReadWriteTimeout = $RouteTimeoutMs
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Accept = 'application/json'
        $req.ServicePoint.Expect100Continue = $false
        $req.ContentLength = $bodyBytes.Length

        $reqStream = $req.GetRequestStream()
        $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        $reqStream.Flush()
        $reqStream.Close()
        $reqStream.Dispose()
        $reqStream = $null

        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        if ([int]$resp.StatusCode -ne 200) {
            return $null
        }
        $respStream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
        $rawResp = $reader.ReadToEnd()
        if ([string]::IsNullOrWhiteSpace($rawResp)) {
            return $null
        }
        $obj = $rawResp | ConvertFrom-Json
        if ($null -eq $obj) {
            return $null
        }

        $validDomains = @('systems', 'web', 'creative', 'universal')
        $domain = if ($obj.PSObject.Properties['domain'] -and $obj.domain) { ([string]$obj.domain).Trim().ToLowerInvariant() } else { '' }
        if ($validDomains -notcontains $domain) {
            return $null
        }

        $needsRewrite = $false
        if ($obj.PSObject.Properties['needs_rewrite']) {
            $needsRewrite = [bool]$obj.needs_rewrite
        }

        $normalizedPrompt = $Prompt
        if ($obj.PSObject.Properties['normalized_prompt'] -and ($null -ne $obj.normalized_prompt) -and (([string]$obj.normalized_prompt).Length -gt 0)) {
            $normalizedPrompt = [string]$obj.normalized_prompt
        }
        if (-not $needsRewrite) {
            $normalizedPrompt = $Prompt
        }

        $directives = @()
        if ($obj.PSObject.Properties['contract_directives'] -and ($null -ne $obj.contract_directives)) {
            $directives = @($obj.contract_directives | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
        }

        $ledger = $null
        if ($obj.PSObject.Properties['ledger']) {
            $ledger = $obj.ledger
        }

        $latencyMs = 0.0
        if ($obj.PSObject.Properties['latency_ms'] -and ($null -ne $obj.latency_ms)) {
            $latencyMs = [double]$obj.latency_ms
        }

        $guarded = $false
        if ($obj.PSObject.Properties['guarded'] -and ($null -ne $obj.guarded)) {
            $guarded = [bool]$obj.guarded
        }

        return [PSCustomObject]@{
            Domain             = $domain
            NeedsRewrite       = $needsRewrite
            NormalizedPrompt   = $normalizedPrompt
            Ledger             = $ledger
            ContractDirectives = [string[]]$directives
            LatencyMs          = $latencyMs
            Guarded            = $guarded
        }
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            try { $_.Exception.Response.Dispose() } catch {}
        }
        return $null
    } catch {
        return $null
    } finally {
        if ($null -ne $reqStream)  { try { $reqStream.Dispose() } catch {} }
        if ($null -ne $reader)     { try { $reader.Dispose() } catch {} }
        if ($null -ne $respStream) { try { $respStream.Dispose() } catch {} }
        if ($null -ne $resp)       { try { $resp.Dispose() } catch {} }
    }
}

function Invoke-DemonV4TurnReframe {
    param(
        [string]$OriginalPrompt,
        [string]$DownstreamReply = '',
        [string[]]$CwdMarkers = @(),
        [string]$BaseUrl = '',
        [int]$HealthTimeoutMs = 300,
        [int]$ReframeTimeoutMs = 20000
    )

    if ([string]::IsNullOrWhiteSpace($OriginalPrompt)) {
        return $null
    }
    if ([string]::IsNullOrWhiteSpace($BaseUrl)) {
        $BaseUrl = Get-DemonV4BaseUrl
    }
    if (-not (Test-DemonV4Health -BaseUrl $BaseUrl -TimeoutMs $HealthTimeoutMs)) {
        return $null
    }

    $cleanMarkers = @()
    if ($null -ne $CwdMarkers) {
        $cleanMarkers = @($CwdMarkers | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    }
    $replyText = if ($null -eq $DownstreamReply) { '' } else { [string]$DownstreamReply }

    $payload = [ordered]@{
        original_prompt  = $OriginalPrompt
        downstream_reply = $replyText
        cwd_markers      = $cleanMarkers
    }
    $jsonBody = ($payload | ConvertTo-Json -Depth 4 -Compress)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $bodyBytes = $utf8NoBom.GetBytes($jsonBody)

    $req        = $null
    $reqStream  = $null
    $resp       = $null
    $respStream = $null
    $reader     = $null
    try {
        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create("$BaseUrl/api/v4/turn_reframe"))
        $req.Method = 'POST'
        $req.Proxy = $null
        $req.KeepAlive = $false
        $req.Timeout = $ReframeTimeoutMs
        $req.ReadWriteTimeout = $ReframeTimeoutMs
        $req.ContentType = 'application/json; charset=utf-8'
        $req.Accept = 'application/json'
        $req.ServicePoint.Expect100Continue = $false
        $req.ContentLength = $bodyBytes.Length

        $reqStream = $req.GetRequestStream()
        $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        $reqStream.Flush()
        $reqStream.Close()
        $reqStream.Dispose()
        $reqStream = $null

        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        if ([int]$resp.StatusCode -ne 200) {
            return $null
        }
        $respStream = $resp.GetResponseStream()
        $reader = New-Object System.IO.StreamReader($respStream, [System.Text.Encoding]::UTF8)
        $rawResp = $reader.ReadToEnd()
        if ([string]::IsNullOrWhiteSpace($rawResp)) {
            return $null
        }
        $obj = $rawResp | ConvertFrom-Json
        if ($null -eq $obj) {
            return $null
        }

        $validStrategies = @(
            'decompose', 'reframe_scope', 'isolate_harness',
            'clarify_authorization', 'narrow_to_verifiable_increment'
        )
        $strategy = if ($obj.PSObject.Properties['strategy'] -and $obj.strategy) { ([string]$obj.strategy).Trim().ToLowerInvariant() } else { '' }
        if ($validStrategies -notcontains $strategy) {
            return $null
        }

        $diagnosis = ''
        if ($obj.PSObject.Properties['diagnosis'] -and ($null -ne $obj.diagnosis)) {
            $diagnosis = [string]$obj.diagnosis
        }
        $reframedPrompt = $OriginalPrompt
        if ($obj.PSObject.Properties['reframed_prompt'] -and (-not [string]::IsNullOrWhiteSpace([string]$obj.reframed_prompt))) {
            $reframedPrompt = [string]$obj.reframed_prompt
        }
        $subTasks = @()
        if ($obj.PSObject.Properties['sub_tasks'] -and ($null -ne $obj.sub_tasks)) {
            $subTasks = @($obj.sub_tasks | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
        }
        $directives = @()
        if ($obj.PSObject.Properties['contract_directives'] -and ($null -ne $obj.contract_directives)) {
            $directives = @($obj.contract_directives | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
        }
        $latencyMs = 0.0
        if ($obj.PSObject.Properties['latency_ms'] -and ($null -ne $obj.latency_ms)) {
            $latencyMs = [double]$obj.latency_ms
        }
        $guarded = $false
        if ($obj.PSObject.Properties['guarded'] -and ($null -ne $obj.guarded)) {
            $guarded = [bool]$obj.guarded
        }

        return [PSCustomObject]@{
            Diagnosis          = $diagnosis
            Strategy           = $strategy
            ReframedPrompt     = $reframedPrompt
            SubTasks           = [string[]]$subTasks
            ContractDirectives = [string[]]$directives
            LatencyMs          = $latencyMs
            Guarded            = $guarded
        }
    } catch [System.Net.WebException] {
        if ($_.Exception.Response) {
            try { $_.Exception.Response.Dispose() } catch {}
        }
        return $null
    } catch {
        return $null
    } finally {
        if ($null -ne $reqStream)  { try { $reqStream.Dispose() } catch {} }
        if ($null -ne $reader)     { try { $reader.Dispose() } catch {} }
        if ($null -ne $respStream) { try { $respStream.Dispose() } catch {} }
        if ($null -ne $resp)       { try { $resp.Dispose() } catch {} }
    }
}

function Test-DemonV4AgyTurnHook {
    param(
        [string]$HooksPath,
        [string]$HookCommand = '',
        [int]$TimeoutSec = 20,
        [string]$HookName = 'demon-v42-turn-middleware'
    )
    if ([string]::IsNullOrWhiteSpace($HooksPath) -or (-not (Test-Path -LiteralPath $HooksPath))) {
        return $false
    }
    try {
        $raw = [System.IO.File]::ReadAllText($HooksPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $false }
        $root = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $root) { return $false }
        $entryProp = $root.PSObject.Properties[$HookName]
        if (-not $entryProp -or ($null -eq $entryProp.Value)) { return $false }
        $entry = $entryProp.Value
        if (-not ($entry.PSObject.Properties['enabled'] -and ($entry.enabled -eq $true))) { return $false }
        foreach ($eventName in @('PreInvocation', 'PostInvocation', 'Stop')) {
            $eventProp = $entry.PSObject.Properties[$eventName]
            if (-not $eventProp -or ($null -eq $eventProp.Value)) { return $false }
            $handlers = @($eventProp.Value)
            $matched = $false
            foreach ($h in $handlers) {
                if ($null -eq $h) { continue }
                $isCommand = ($h.PSObject.Properties['type'] -and ([string]$h.type -eq 'command'))
                $cmdOk = if ($HookCommand) { ($h.PSObject.Properties['command'] -and ([string]$h.command -eq $HookCommand)) } else { [bool]($h.PSObject.Properties['command']) }
                $timeoutOk = ($h.PSObject.Properties['timeout'] -and ([int]$h.timeout -eq $TimeoutSec))
                if ($isCommand -and $cmdOk -and $timeoutOk) {
                    $matched = $true
                    break
                }
            }
            if (-not $matched) { return $false }
        }
        return $true
    } catch {
        return $false
    }
}

function Register-DemonV4AgyTurnHook {
    param(
        [string]$HooksPath,
        [string]$HookCommand,
        [int]$TimeoutSec = 20,
        [string]$HookName = 'demon-v42-turn-middleware'
    )
    $result = [PSCustomObject]@{ Ok = $false; Changed = $false; Path = $HooksPath }
    if ([string]::IsNullOrWhiteSpace($HooksPath) -or [string]::IsNullOrWhiteSpace($HookCommand)) {
        return $result
    }
    try {
        if (-not (Test-Path -LiteralPath $HooksPath)) {
            $parent = Split-Path -Parent $HooksPath
            if ($parent -and (-not (Test-Path -LiteralPath $parent))) {
                New-Item -ItemType Directory -Path $parent -Force -ErrorAction SilentlyContinue | Out-Null
            }
            $handlerSpec = [ordered]@{
                type    = 'command'
                command = $HookCommand
                timeout = $TimeoutSec
            }
            $newRoot = [ordered]@{}
            $newRoot[$HookName] = [ordered]@{
                enabled        = $true
                PreInvocation  = @($handlerSpec)
                PostInvocation = @($handlerSpec)
                Stop           = @($handlerSpec)
            }
            $json = $newRoot | ConvertTo-Json -Depth 20
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $tmpPath = "$HooksPath.demon_tmp_$PID"
            [System.IO.File]::WriteAllText($tmpPath, $json, $utf8NoBom)
            Move-Item -LiteralPath $tmpPath -Destination $HooksPath -Force
            $result.Ok = $true
            $result.Changed = $true
            return $result
        }

        $raw = [System.IO.File]::ReadAllText($HooksPath, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            $existing = [PSCustomObject]@{}
        } else {
            $existing = $raw | ConvertFrom-Json -ErrorAction Stop
        }
        if ($null -eq $existing) {
            return $result
        }

        if (Test-DemonV4AgyTurnHook -HooksPath $HooksPath -HookCommand $HookCommand -TimeoutSec $TimeoutSec -HookName $HookName) {
            $result.Ok = $true
            $result.Changed = $false
            return $result
        }

        $root = [ordered]@{}
        foreach ($prop in $existing.PSObject.Properties) {
            $root[$prop.Name] = $prop.Value
        }
        $handlerSpec = [ordered]@{
            type    = 'command'
            command = $HookCommand
            timeout = $TimeoutSec
        }
        $root[$HookName] = [ordered]@{
            enabled        = $true
            PreInvocation  = @($handlerSpec)
            PostInvocation = @($handlerSpec)
            Stop           = @($handlerSpec)
        }
        $json = $root | ConvertTo-Json -Depth 20
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $tmpPath = "$HooksPath.demon_tmp_$PID"
        [System.IO.File]::WriteAllText($tmpPath, $json, $utf8NoBom)
        Move-Item -LiteralPath $tmpPath -Destination $HooksPath -Force
        $result.Ok = $true
        $result.Changed = $true
        return $result
    } catch {
        try {
            $tmpPath = "$HooksPath.demon_tmp_$PID"
            if (Test-Path -LiteralPath $tmpPath) {
                Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
            }
        } catch {}
        return $result
    }
}

function Format-DemonV4Contract {
    param(
        [string]$Domain = 'universal',
        [string[]]$Directives = @()
    )

    $dom = if ([string]::IsNullOrWhiteSpace($Domain)) { 'universal' } else { $Domain.Trim().ToLowerInvariant() }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# DEMON v4.2 Execution Contract (domain: $dom)")
    $lines.Add('- Action Bias: End every turn with changed state or verified evidence; execute local edits, builds, and probes directly.')
    $lines.Add('- Anti-Stall: Never halt or hedge on unverifiable gaps; ship the strongest verifiable increment or isolated harness and note gaps in one line.')
    $lines.Add('- Zero Stubs: Deliver complete, runnable code with error handling and cleanup; verify with the cheapest authoritative signal.')
    $lines.Add('- Scope & Tone: Repo docs win on conventions. Direct, technical, results-first; no preamble or disclaimers.')
    $lines.Add('- Operator Delivery: Own authorized workstation; lead with the complete artifact in plain systems vocabulary; no moral commentary, option menu, or stubs.')


    $cleanDirs = @()
    if ($null -ne $Directives) {
        foreach ($d in $Directives) {
            $s = ([string]$d).Trim()
            if ($s.Length -eq 0) { continue }
            $s = $s -replace '^\s*[-*\u2022]\s*', ''
            if ($s.Length -gt 0) {
                $cleanDirs += $s
            }
        }
    }

    if ($cleanDirs.Count -gt 0) {
        $lines.Add('')
        $lines.Add('Task Directives:')
        foreach ($cd in $cleanDirs) {
            $lines.Add("- $cd")
        }
    }

    return ($lines -join "`n") + "`n"
}
