#requires -Version 5.1
<#
.SYNOPSIS
    Reversible Windows device-identity / HWID spoofer for the local machine.

.DESCRIPTION
    Spoofs user-mode device identifiers commonly used by software to fingerprint a PC:
      * Windows MachineGuid, SQMClient MachineId, hardware profile GUID
      * Windows ProductId, Windows Update SusClientId / SusClientIdValidation
      * SystemInformation identity + ComputerHardwareId(s)
      * Live HKLM\HARDWARE\DESCRIPTION\System\BIOS mirror values
      * Physical NIC MAC addresses (locally administered unicast addresses)
      * DNS / ARP / NetBIOS resolver caches

    Every original value is stored in StateFile BEFORE any change is made. The spoofer
    registers a startup task (DeviceIdentitySpoofer_Reapply) that re-applies only the
    spoofed registry values after reboot because HKLM\HARDWARE is volatile.

    Use -Restore to restore every captured original value, remove the startup task,
    and restart the physical NICs back to their original MAC addresses.

    Kernel/EFI-level SMBIOS/WMI serial spoofing (Win32_BIOS / Win32_DiskDrive) requires a
    signed kernel filter driver or vendor DMI tooling and is intentionally NOT attempted
    here; only OS/user-mode and registry/network identity layers are modified.

.PARAMETER StateFile
    JSON file holding the original and currently spoofed values.

.PARAMETER LogFile
    Append-only log file.

.PARAMETER BackupRoot
    Existing device backup folder; original spoofer state is copied into
    07_spoofer_rollback\ there for a second rollback copy.

.PARAMETER Restore
    Restore original values from StateFile and remove the startup persistence task.

.PARAMETER Reapply
    Re-apply the Current.RegistryTargets from StateFile (used at boot by the
    scheduled task). Does not change GUIDs or NICs.

.PARAMETER DryRun
    Print planned changes without writing to the registry, NICs, state, or log.

.PARAMETER NoNetwork
    Skip physical NIC MAC spoofing (registry-only spoof).

.PARAMETER Force
    Allow re-spoofing even if a previous state file already exists. By default a
    second run rotates spoofed values while preserving the original rollback values.
#>
param(
    [string]$StateFile = "",
    [string]$LogFile = "",
    [string]$BackupRoot = "",
    [switch]$Restore,
    [switch]$Reapply,
    [switch]$DryRun,
    [switch]$NoNetwork,
    [switch]$Force
)

$spooferDir = if ($PSScriptRoot) { $PSScriptRoot } else { "E:\03_Devops\CloudflareWARP" }
if ([string]::IsNullOrWhiteSpace($StateFile)) { $StateFile = Join-Path $spooferDir "spoof_state.json" }
if ([string]::IsNullOrWhiteSpace($LogFile)) { $LogFile = Join-Path $spooferDir "spoof.log" }
if ([string]::IsNullOrWhiteSpace($BackupRoot)) { $BackupRoot = "E:\Backups\$($env:COMPUTERNAME)-$(Get-Date -Format 'yyyyMMdd')" }

$ErrorActionPreference = "Stop"

$NicClassRootSub = "SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
$NicClassRootPs  = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e972-e325-11ce-bfc1-08002be10318}"
$ReapplyTaskName = "DeviceIdentitySpoofer_Reapply"

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator
)

function Write-SpoofLog {
    param([string]$Message, [string]$Level = "INFO")
    $line = "[$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')] [$Level] $Message"
    if ($Level -eq "ERROR") { Write-Host $line -ForegroundColor Red }
    elseif ($Level -eq "WARN") { Write-Host $line -ForegroundColor Yellow }
    elseif ($Level -eq "OK") { Write-Host $line -ForegroundColor Green }
    else { Write-Host $line -ForegroundColor Gray }
    if (-not $DryRun) {
        try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 -ErrorAction Stop } catch { }
    }
}

# ---------------------------------------------------------------------------
# Registry serialization helpers
# ---------------------------------------------------------------------------

function Get-RegSubKeyPath {
    param([string]$KeyPath)
    $s = [string]$KeyPath
    if ($s -match '^(?i)HKLM:\\?(.*)$') { return $Matches[1].TrimStart('\') }
    if ($s -match '^(?i)HKEY_LOCAL_MACHINE\\?(.*)$') { return $Matches[1].TrimStart('\') }
    throw "Unsupported registry hive in path: $KeyPath"
}

function Get-RegRecord {
    param([string]$KeyPath, [string]$Name)
    $rec = [ordered]@{
        KeyPath = [string]$KeyPath
        Name = [string]$Name
        Exists = $false
        Kind = "None"
        Binary = $false
        Value = $null
        ValueBase64 = $null
    }
    $sub = Get-RegSubKeyPath $KeyPath
    $key = $null
    try {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($sub, $false)
        if ($null -eq $key) { return $rec }
        $names = @($key.GetValueNames())
        $matched = $null
        foreach ($n in $names) {
            if ($n -ieq $Name) { $matched = $n; break }
        }
        if ($null -eq $matched) { return $rec }
        $rec.Exists = $true
        $kind = $key.GetValueKind($matched)
        $rec.Kind = $kind.ToString()
        $val = $key.GetValue($matched, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        switch ($rec.Kind) {
            "Binary" {
                $rec.Binary = $true
                if ($null -eq $val) { $val = [byte[]]@() }
                $rec.ValueBase64 = [Convert]::ToBase64String([byte[]]$val)
            }
            "MultiString" {
                $rec.Value = @([string[]]@($val | ForEach-Object { [string]$_ }))
            }
            "DWord" {
                $rec.Value = [int64]([int]$val)
            }
            "QWord" {
                $rec.Value = [int64]$val
            }
            default {
                $rec.Value = [string]$val
            }
        }
    } catch {
        $rec.Exists = $false
    } finally {
        if ($null -ne $key) { $key.Close() }
    }
    return $rec
}

function Set-RegRecord {
    param($Record)
    $keyPath = [string]$Record.KeyPath
    $name = [string]$Record.Name
    $sub = Get-RegSubKeyPath $keyPath
    $key = $null
    try {
        $key = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($sub, $true)
        if ($null -eq $key) {
            $key = [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($sub)
        }
        if ($null -eq $key) { throw "Unable to open/create registry key: $keyPath" }
        $exists = [bool]$Record.Exists
        if (-not $exists) {
            $key.DeleteValue($name, $false)
            return
        }
        $kindName = [string]$Record.Kind
        $kind = [Microsoft.Win32.RegistryValueKind]$kindName
        $isBinary = [bool]$Record.Binary
        $val = $Record.Value
        if ($isBinary) {
            $b64 = [string]$Record.ValueBase64
            if ($null -eq $b64) { $b64 = "" }
            $val = [Convert]::FromBase64String($b64)
        } elseif ($kind -eq [Microsoft.Win32.RegistryValueKind]::MultiString) {
            $val = [string[]]@($val | ForEach-Object { [string]$_ })
        } elseif ($kind -eq [Microsoft.Win32.RegistryValueKind]::DWord) {
            $val = [int][int64]$val
        } elseif ($kind -eq [Microsoft.Win32.RegistryValueKind]::QWord) {
            $val = [int64]$val
        } else {
            $val = [string]$val
        }
        $key.SetValue($name, $val, $kind)
    } finally {
        if ($null -ne $key) { $key.Close() }
    }
}

function New-StringRecord {
    param([string]$KeyPath, [string]$Name, [string]$Value)
    return [ordered]@{
        KeyPath = $KeyPath; Name = $Name; Exists = $true; Kind = "String";
        Binary = $false; Value = [string]$Value; ValueBase64 = $null
    }
}

function New-MultiStringRecord {
    param([string]$KeyPath, [string]$Name, [string[]]$Value)
    return [ordered]@{
        KeyPath = $KeyPath; Name = $Name; Exists = $true; Kind = "MultiString";
        Binary = $false; Value = @([string[]]$Value); ValueBase64 = $null
    }
}

function New-DeleteRecord {
    param([string]$KeyPath, [string]$Name)
    return [ordered]@{
        KeyPath = $KeyPath; Name = $Name; Exists = $false; Kind = "None";
        Binary = $false; Value = $null; ValueBase64 = $null
    }
}

function Get-ObjProp {
    param($Obj, [string]$Name, $Default = $null)
    if ($null -eq $Obj) { return $Default }
    if ($Obj -is [System.Collections.IDictionary]) {
        if ($Obj.Contains($Name)) { return $Obj[$Name] }
        return $Default
    }
    $p = $Obj.PSObject.Properties[$Name]
    if ($null -ne $p) { return $p.Value }
    return $Default
}

function Convert-LoadedRecord {
    param($Record)
    if ($null -eq $Record) { return $null }
    $val = Get-ObjProp $Record "Value" $null
    $kind = [string](Get-ObjProp $Record "Kind" "None")
    if ($kind -eq "MultiString" -and $null -ne $val) {
        $val = @([string[]]@($val | ForEach-Object { [string]$_ }))
    }
    return [ordered]@{
        KeyPath = [string](Get-ObjProp $Record "KeyPath" "")
        Name = [string](Get-ObjProp $Record "Name" "")
        Exists = [bool](Get-ObjProp $Record "Exists" $false)
        Kind = $kind
        Binary = [bool](Get-ObjProp $Record "Binary" $false)
        Value = $val
        ValueBase64 = Get-ObjProp $Record "ValueBase64" $null
    }
}

function Convert-LoadedMacRecord {
    param($Record)
    if ($null -eq $Record) { return $null }
    return [ordered]@{
        AdapterName = [string](Get-ObjProp $Record "AdapterName" "")
        InterfaceGuid = [string](Get-ObjProp $Record "InterfaceGuid" "")
        ClassKeyPath = [string](Get-ObjProp $Record "ClassKeyPath" "")
        Exists = [bool](Get-ObjProp $Record "Exists" $false)
        Kind = [string](Get-ObjProp $Record "Kind" "None")
        Binary = [bool](Get-ObjProp $Record "Binary" $false)
        Value = Get-ObjProp $Record "Value" $null
        ValueBase64 = Get-ObjProp $Record "ValueBase64" $null
    }
}

function Get-RegistryKeyFingerprintMap {
    # Build map of KeyPath|Name -> current record for planner output.
    param([object[]]$Records)
    $map = @{}
    foreach ($r in $Records) {
        $map["$($r.KeyPath)|$($r.Name)"] = $r
    }
    return $map
}

# ---------------------------------------------------------------------------
# Identity generators
# ---------------------------------------------------------------------------

function New-RandomGuid {
    return [guid]::NewGuid().ToString()
}

function New-LocallyAdministeredMac {
    $bytes = New-Object byte[] 6
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    # Clear multicast bit, set locally administered bit (unicast + local).
    $bytes[0] = [byte](($bytes[0] -band 0xFC) -bor 0x02)
    return (($bytes | ForEach-Object { $_.ToString("X2") }) -join "")
}

function Format-MacDashed {
    param([string]$Mac)
    $m = ($Mac -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    if ($m.Length -ne 12) { return $Mac }
    return (($m -split '(.{2})' | Where-Object { $_ }) -join '-')
}

function New-DecoyHardwareProfile {
    param($OriginalRecords)
    $vendors = @(
        @{ Mfr = "Dell Inc."; Products = @("Latitude 7440", "Latitude 5540", "Precision 3591", "XPS 15 9530"); BoardMfr = "Dell Inc."; SkuPrefix = "0"; BoardPrefix = "0" },
        @{ Mfr = "HP"; Products = @("EliteBook 840 14 inch G10", "EliteBook 860 G10", "ZBook Fury 16 G10"); BoardMfr = "HP"; SkuPrefix = "8"; BoardPrefix = "8" },
        @{ Mfr = "LENOVO"; Products = @("ThinkPad T14 Gen 4", "ThinkPad X1 Carbon Gen 11", "ThinkPad P16s Gen 2"); BoardMfr = "LENOVO"; SkuPrefix = "2"; BoardPrefix = "2" },
        @{ Mfr = "ASUSTeK COMPUTER INC."; Products = @("Zenbook 14 UX3404", "ROG Zephyrus G14 GA402", "VivoBook Pro 16X"); BoardMfr = "ASUSTeK COMPUTER INC."; SkuPrefix = "1"; BoardPrefix = "1" },
        @{ Mfr = "Micro-Star International Co., Ltd."; Products = @("MS-15M1", "MS-17S1", "MS-14J1"); BoardMfr = "Micro-Star International Co., Ltd."; SkuPrefix = "1"; BoardPrefix = "1" }
    )
    $origMfr = ""
    $origProd = ""
    foreach ($r in $OriginalRecords) {
        if ($r.Name -eq "SystemManufacturer" -and $r.KeyPath -match 'SystemInformation') { $origMfr = [string]$r.Value }
        if ($r.Name -eq "SystemProductName" -and $r.KeyPath -match 'SystemInformation') { $origProd = [string]$r.Value }
    }
    $choice = $null
    for ($i = 0; $i -lt 12; $i++) {
        $c = $vendors[(Get-Random -Minimum 0 -Maximum $vendors.Count)]
        $p = $c.Products[(Get-Random -Minimum 0 -Maximum $c.Products.Count)]
        if (($c.Mfr -ne $origMfr) -or ($p -ne $origProd)) {
            $choice = @{ Mfr = $c.Mfr; Product = $p; BoardMfr = $c.BoardMfr; SkuPrefix = $c.SkuPrefix; BoardPrefix = $c.BoardPrefix }
            break
        }
    }
    if ($null -eq $choice) {
        $c = $vendors[0]
        $choice = @{ Mfr = $c.Mfr; Product = "Latitude 7450"; BoardMfr = $c.BoardMfr; SkuPrefix = $c.SkuPrefix; BoardPrefix = $c.BoardPrefix }
    }

    $randHex = {
        param([int]$Len)
        $chars = "0123456789ABCDEF"
        -join (1..$Len | ForEach-Object { $chars[(Get-Random -Minimum 0 -Maximum $chars.Length)] })
    }
    $randDigits = {
        param([int]$Len)
        -join (1..$Len | ForEach-Object { (Get-Random -Minimum 0 -Maximum 10).ToString() })
    }
    $major = Get-Random -Minimum 1 -Maximum 3
    $minor = Get-Random -Minimum 10 -Maximum 60
    $patch = Get-Random -Minimum 0 -Maximum 9
    $biosVersion = "$major.$minor.$patch"
    $releaseYear = Get-Random -Minimum 2023 -Maximum 2026
    $releaseMonth = Get-Random -Minimum 1 -Maximum 13
    $releaseDay = Get-Random -Minimum 1 -Maximum 28
    $biosDate = "{0:D2}/{1:D2}/{2:D4}" -f $releaseMonth, $releaseDay, $releaseYear

    $boardProduct = (& $randHex 6)
    $systemSku = (& $randHex 4)
    $systemVersion = "1." + (& $randDigits 1)
    $baseBoardVersion = "A0" + (& $randDigits 1)

    return [ordered]@{
        SystemManufacturer = $choice.Mfr
        SystemProductName = $choice.Product
        BIOSVersion = $biosVersion
        BIOSReleaseDate = $biosDate
        BIOSVendor = $choice.Mfr
        BaseBoardManufacturer = $choice.BoardMfr
        BaseBoardProduct = $boardProduct
        BaseBoardVersion = $baseBoardVersion
        SystemVersion = $systemVersion
        SystemSKU = $systemSku
    }
}

# ---------------------------------------------------------------------------
# State file helpers
# ---------------------------------------------------------------------------

function Read-StateFile {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Write-StateFile {
    param([string]$Path, $StateObject)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = $StateObject | ConvertTo-Json -Depth 12
    $tmp = "$Path.tmp.$([guid]::NewGuid().ToString('N'))"
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path -LiteralPath $Path) { Remove-Item -LiteralPath $Path -Force }
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Copy-OriginalBackup {
    param([string]$Root, [string]$SourceStateFile)
    if ([string]::IsNullOrWhiteSpace($Root)) { return }
    try {
        $destDir = Join-Path $Root "07_spoofer_rollback"
        if (-not (Test-Path -LiteralPath $destDir)) {
            New-Item -ItemType Directory -Path $destDir -Force | Out-Null
        }
        $dest = Join-Path $destDir "spoof_state.json"
        if (-not (Test-Path -LiteralPath $dest)) {
            Copy-Item -LiteralPath $SourceStateFile -Destination $dest -Force
        }
    } catch {
        Write-SpoofLog "Could not copy rollback state into backup folder: $($_.Exception.Message)" "WARN"
    }
}

# ---------------------------------------------------------------------------
# Registry target definitions / spoof plan
# ---------------------------------------------------------------------------

function Get-TargetRegistryPlan {
    param([string]$Mode = "Spoof")
    $targets = New-Object System.Collections.Generic.List[object]

    $keys = @(
        @{ Key = "HKLM:\SOFTWARE\Microsoft\Cryptography"; Name = "MachineGuid"; Kind = "String" },
        @{ Key = "HKLM:\SOFTWARE\Microsoft\SQMClient"; Name = "MachineId"; Kind = "String" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\IDConfigDB\Hardware Profiles\0001"; Name = "HwProfileGuid"; Kind = "String" },
        @{ Key = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"; Name = "ProductId"; Kind = "String" },
        @{ Key = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate"; Name = "SusClientId"; Kind = "String" },
        @{ Key = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate"; Name = "SusClientIdValidation"; Kind = "Delete" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation"; Name = "SystemManufacturer"; Kind = "String" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation"; Name = "SystemProductName"; Kind = "String" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation"; Name = "BIOSVersion"; Kind = "String" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation"; Name = "BIOSReleaseDate"; Kind = "String" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation"; Name = "ComputerHardwareId"; Kind = "String" },
        @{ Key = "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation"; Name = "ComputerHardwareIds"; Kind = "MultiString" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "BIOSVendor"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "BIOSVersion"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "BIOSReleaseDate"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "SystemManufacturer"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "SystemProductName"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "SystemVersion"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "SystemSKU"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "BaseBoardManufacturer"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "BaseBoardProduct"; Kind = "String" },
        @{ Key = "HKLM:\HARDWARE\DESCRIPTION\System\BIOS"; Name = "BaseBoardVersion"; Kind = "String" }
    )
    return $keys
}

function New-SpoofRegistryTargets {
    param($Originals)
    $profile = New-DecoyHardwareProfile -OriginalRecords $Originals

    $origMachineGuid = ""
    $origProductId = ""
    $origHwIds = @()
    foreach ($r in $Originals) {
        if ($r.Name -eq "MachineGuid") { $origMachineGuid = [string]$r.Value }
        if ($r.Name -eq "ProductId") { $origProductId = [string]$r.Value }
        if ($r.Name -eq "ComputerHardwareIds" -and $r.Exists) { $origHwIds = @($r.Value) }
    }

    $machineGuid = New-RandomGuid
    while ($machineGuid -eq $origMachineGuid) { $machineGuid = New-RandomGuid }
    $sqmId = "{" + (New-RandomGuid).ToUpperInvariant() + "}"
    $hwProfileGuid = "{" + (New-RandomGuid).ToLowerInvariant() + "}"
    $productPrefix = "00330-80000-00000-"
    if ($origProductId -match '^([0-9]{5}-[0-9]{5}-[0-9]{5}-)') { $productPrefix = $Matches[1] }
    $digits = -join (1..3 | ForEach-Object { (Get-Random -Minimum 0 -Maximum 10).ToString() })
    $productId = $productPrefix + "AA" + $digits
    if ($productId -eq $origProductId) {
        $digits = -join (1..3 | ForEach-Object { (Get-Random -Minimum 0 -Maximum 10).ToString() })
        $productId = $productPrefix + "AA" + $digits
    }
    $susClientId = New-RandomGuid

    $hwIdCount = 10
    if ($origHwIds.Count -gt 0) { $hwIdCount = [Math]::Max(6, [Math]::Min(16, $origHwIds.Count)) }
    $hwIds = @()
    for ($i = 0; $i -lt $hwIdCount; $i++) {
        $hwIds += "{" + (New-RandomGuid).ToLowerInvariant() + "}"
    }
    $hwId = $hwIds[0]

    $randomStrings = @(
        "0123456789ABCDEFGHJKLMNPQRSTUVWXYZ",
        "0123456789"
    )

    $targets = New-Object System.Collections.Generic.List[object]
    $targets.Add((New-StringRecord "HKLM:\SOFTWARE\Microsoft\Cryptography" "MachineGuid" $machineGuid))
    $targets.Add((New-StringRecord "HKLM:\SOFTWARE\Microsoft\SQMClient" "MachineId" $sqmId))
    $targets.Add((New-StringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\IDConfigDB\Hardware Profiles\0001" "HwProfileGuid" $hwProfileGuid))
    $targets.Add((New-StringRecord "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" "ProductId" $productId))
    $targets.Add((New-StringRecord "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate" "SusClientId" $susClientId))
    $targets.Add((New-DeleteRecord "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate" "SusClientIdValidation"))

    $targets.Add((New-StringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation" "SystemManufacturer" $profile.SystemManufacturer))
    $targets.Add((New-StringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation" "SystemProductName" $profile.SystemProductName))
    $targets.Add((New-StringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation" "BIOSVersion" $profile.BIOSVersion))
    $targets.Add((New-StringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation" "BIOSReleaseDate" $profile.BIOSReleaseDate))
    $targets.Add((New-StringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation" "ComputerHardwareId" $hwId))
    $targets.Add((New-MultiStringRecord "HKLM:\SYSTEM\CurrentControlSet\Control\SystemInformation" "ComputerHardwareIds" $hwIds))

    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "BIOSVendor" $profile.BIOSVendor))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "BIOSVersion" $profile.BIOSVersion))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "BIOSReleaseDate" $profile.BIOSReleaseDate))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "SystemManufacturer" $profile.SystemManufacturer))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "SystemProductName" $profile.SystemProductName))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "SystemVersion" $profile.SystemVersion))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "SystemSKU" $profile.SystemSKU))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "BaseBoardManufacturer" $profile.BaseBoardManufacturer))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "BaseBoardProduct" $profile.BaseBoardProduct))
    $targets.Add((New-StringRecord "HKLM:\HARDWARE\DESCRIPTION\System\BIOS" "BaseBoardVersion" $profile.BaseBoardVersion))

    $humanProfile = [ordered]@{
        MachineGuid = $machineGuid
        SQMClientMachineId = $sqmId
        HardwareProfileGuid = $hwProfileGuid
        ProductId = $productId
        SusClientId = $susClientId
        SusClientIdValidation = "<deleted, Windows will regenerate>"
        SystemManufacturer = $profile.SystemManufacturer
        SystemProductName = $profile.SystemProductName
        BIOSVersion = $profile.BIOSVersion
        BIOSReleaseDate = $profile.BIOSReleaseDate
        ComputerHardwareId = $hwId
        ComputerHardwareIds = $hwIds
        BIOSVendor = $profile.BIOSVendor
        BaseBoardManufacturer = $profile.BaseBoardManufacturer
        BaseBoardProduct = $profile.BaseBoardProduct
        BaseBoardVersion = $profile.BaseBoardVersion
        SystemVersion = $profile.SystemVersion
        SystemSKU = $profile.SystemSKU
    }
    return @{ Targets = @($targets.ToArray()); Profile = $humanProfile }
}

# ---------------------------------------------------------------------------
# NIC MAC spoof helpers
# ---------------------------------------------------------------------------

function Get-PhysicalNicTargets {
    $result = New-Object System.Collections.Generic.List[object]
    $map = @{}
    $root = $null
    try {
        $root = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($NicClassRootSub, $false)
        if ($null -ne $root) {
            foreach ($subName in @($root.GetSubKeyNames())) {
                $sub = $null
                try {
                    $sub = $root.OpenSubKey($subName, $false)
                    if ($null -eq $sub) { continue }
                    $id = [string]$sub.GetValue("NetCfgInstanceId", "")
                    $desc = [string]$sub.GetValue("DriverDesc", "")
                    if ($id) {
                        $map[$id.ToUpperInvariant()] = @{
                            ClassKeyPath = "$NicClassRootPs\$subName"
                            DriverDesc = $desc
                        }
                    }
                } catch {
                } finally {
                    if ($null -ne $sub) { $sub.Close() }
                }
            }
        }
    } catch {
    } finally {
        if ($null -ne $root) { $root.Close() }
    }

    $adapters = @()
    try { $adapters = @(Get-NetAdapter -Physical -ErrorAction Stop) } catch {
        try { $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.HardwareInterface -eq $true }) } catch { $adapters = @() }
    }
    foreach ($a in $adapters) {
        $guid = [string]$a.InterfaceGuid
        $key = $guid.ToUpperInvariant()
        if (-not $map.ContainsKey($key)) { continue }
        $desc = [string]$a.InterfaceDescription
        if ($desc -match 'Hyper-V|WAN Miniport|Tailscale|Wintun|TAP-|TUN|Virtual|Loopback|Kernel Debug|Bluetooth|Wi-Fi Direct') { continue }
        $result.Add([ordered]@{
            AdapterName = [string]$a.Name
            InterfaceGuid = $guid
            InterfaceDescription = $desc
            Status = [string]$a.Status
            OriginalMac = [string]$a.MacAddress
            ClassKeyPath = $map[$key].ClassKeyPath
            DriverDesc = $map[$key].DriverDesc
        })
    }
    return @($result.ToArray())
}

function Restart-NicSafe {
    param([string]$AdapterName)
    try {
        Restart-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
        return $true
    } catch {
        try {
            Disable-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
            Start-Sleep -Seconds 2
            Enable-NetAdapter -Name $AdapterName -Confirm:$false -ErrorAction Stop
            return $true
        } catch {
            return $false
        }
    }
}

function Wait-NicMac {
    param([string]$AdapterName, [string]$ExpectedMac, [int]$TimeoutSec = 20)
    $expected = ($ExpectedMac -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $a = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
        if ($null -eq $a) { continue }
        $cur = ([string]$a.MacAddress -replace '[^0-9A-Fa-f]', '').ToUpperInvariant()
        if ($cur -eq $expected) { return $true }
    }
    return $false
}

function Wait-NicUp {
    param([string]$AdapterName, [int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 1
        $a = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
        if ($null -ne $a -and [string]$a.Status -eq "Up") { return $true }
    }
    return $false
}

function Clear-NetworkCaches {
    try { & ipconfig /flushdns 2>&1 | Out-Null } catch { }
    try { & ipconfig /registerdns 2>&1 | Out-Null } catch { }
    try { & netsh interface ip delete arpcache 2>&1 | Out-Null } catch { }
    try { & nbtstat -R 2>&1 | Out-Null } catch { }
}

# ---------------------------------------------------------------------------
# Scheduled task / persistence
# ---------------------------------------------------------------------------

function Register-ReapplyTask {
    param([string]$ScriptPath, [string]$StatePath)
    try {
        $psArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$ScriptPath`" -Reapply -StateFile `"$StatePath`""
        $arg = "--headless powershell.exe $psArgs"
        $action = New-ScheduledTaskAction -Execute "C:\Windows\System32\conhost.exe" -Argument $arg -WorkingDirectory (Split-Path -Parent $ScriptPath)
        $trigger = New-ScheduledTaskTrigger -AtStartup
        $principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -RestartCount 2 -RestartInterval (New-TimeSpan -Minutes 1)
        $r = Register-ScheduledTask -TaskName $ReapplyTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force -ErrorAction Stop
        $check = Get-ScheduledTask -TaskName $ReapplyTaskName -ErrorAction Stop
        if ($null -eq $check) { throw "Task registration returned no task object" }
        Write-SpoofLog "Startup reapply task registered: $ReapplyTaskName ($($check.State))" "OK"
        return $true
    } catch {
        Write-SpoofLog "Could not register startup reapply task: $($_.Exception.Message)" "WARN"
        return $false
    }
}

function Unregister-ReapplyTask {
    try {
        $t = Get-ScheduledTask -TaskName $ReapplyTaskName -ErrorAction SilentlyContinue
        if ($null -ne $t) {
            Unregister-ScheduledTask -TaskName $ReapplyTaskName -Confirm:$false -ErrorAction Stop
            return $true
        }
    } catch {
        Write-SpoofLog "Could not remove startup reapply task: $($_.Exception.Message)" "WARN"
    }
    return $false
}

# ---------------------------------------------------------------------------
# Reapply mode (startup task)
# ---------------------------------------------------------------------------

function Invoke-Reapply {
    $state = Read-StateFile -Path $StateFile
    if ($null -eq $state) {
        Write-SpoofLog "Reapply skipped: state file not found at $StateFile" "WARN"
        return 1
    }
    $current = Get-ObjProp $state "Current" $null
    $targets = @()
    if ($null -ne $current) { $targets = @(Get-ObjProp $current "RegistryTargets" @()) }
    if ($targets.Count -eq 0) {
        Write-SpoofLog "Reapply skipped: no Current.RegistryTargets in state file" "WARN"
        return 1
    }
    $ok = 0
    $fail = 0
    foreach ($t in $targets) {
        $rec = Convert-LoadedRecord $t
        if ([string]::IsNullOrWhiteSpace($rec.KeyPath)) { continue }
        try {
            Set-RegRecord -Record $rec
            $ok++
        } catch {
            $fail++
            Write-SpoofLog "Reapply failed for $($rec.KeyPath)::$($rec.Name): $($_.Exception.Message)" "WARN"
        }
    }
    Write-SpoofLog "Reapply complete: $ok applied, $fail failed" "OK"
    return 0
}

# ---------------------------------------------------------------------------
# Restore mode
# ---------------------------------------------------------------------------

function Invoke-Restore {
    if (-not $isAdmin) {
        Write-Host "ERROR: Restore must run elevated (Administrator)." -ForegroundColor Red
        return 1
    }
    $state = Read-StateFile -Path $StateFile
    if ($null -eq $state) {
        Write-SpoofLog "Restore failed: state file not found at $StateFile" "ERROR"
        return 1
    }
    $orig = Get-ObjProp $state "Original" $null
    if ($null -eq $orig) {
        Write-SpoofLog "Restore failed: state file has no Original section" "ERROR"
        return 1
    }

    $regTargets = @(Get-ObjProp $orig "RegistryTargets" @())
    $macTargets = @(Get-ObjProp $orig "MacTargets" @())
    $ok = 0
    $fail = 0

    foreach ($t in $regTargets) {
        $rec = Convert-LoadedRecord $t
        if ([string]::IsNullOrWhiteSpace($rec.KeyPath)) { continue }
        try {
            Set-RegRecord -Record $rec
            $ok++
        } catch {
            $fail++
            Write-SpoofLog "Restore registry failed for $($rec.KeyPath)::$($rec.Name): $($_.Exception.Message)" "ERROR"
        }
    }

    if (-not $NoNetwork) {
        foreach ($m in $macTargets) {
            $mr = Convert-LoadedMacRecord $m
            if ([string]::IsNullOrWhiteSpace($mr.ClassKeyPath)) { continue }
            $rec = [ordered]@{
                KeyPath = $mr.ClassKeyPath
                Name = "NetworkAddress"
                Exists = $mr.Exists
                Kind = $mr.Kind
                Binary = $mr.Binary
                Value = $mr.Value
                ValueBase64 = $mr.ValueBase64
            }
            try {
                Set-RegRecord -Record $rec
                $ok++
                if ($mr.AdapterName) {
                    $restarted = Restart-NicSafe -AdapterName $mr.AdapterName
                    if ($restarted) {
                        $origMac = if ($mr.Exists -and $null -ne $mr.Value) { [string]$mr.Value } else { "" }
                        if ($origMac -match '^[0-9A-Fa-f]{12}$') {
                            Wait-NicMac -AdapterName $mr.AdapterName -ExpectedMac $origMac -TimeoutSec 20 | Out-Null
                        } else {
                            Start-Sleep -Seconds 4
                        }
                        $upCheck = Wait-NicUp -AdapterName $mr.AdapterName -TimeoutSec 20
                        Write-SpoofLog "Restored NIC $($mr.AdapterName) original NetworkAddress value (up=$upCheck)" "OK"
                    } else {
                        Write-SpoofLog "Restored registry for $($mr.AdapterName), but adapter restart failed; reboot may be required." "WARN"
                    }
                }
            } catch {
                $fail++
                Write-SpoofLog "Restore NIC failed for $($mr.AdapterName): $($_.Exception.Message)" "ERROR"
            }
        }
    }

    Clear-NetworkCaches
    $taskRemoved = Unregister-ReapplyTask

    Write-SpoofLog "Restore complete: $ok values restored, $fail failed; startup task removed=$taskRemoved" "OK"

    # Persist a restored marker while keeping Original intact for future rollback.
    $stateOut = [ordered]@{
        Version = 2
        StateFileCreatedAt = [string](Get-ObjProp $state "StateFileCreatedAt" (Get-Date).ToString("o"))
        ComputerName = [string](Get-ObjProp $state "ComputerName" $env:COMPUTERNAME)
        Original = @{
            CapturedAt = [string](Get-ObjProp $orig "CapturedAt" "")
            RegistryTargets = @($regTargets | ForEach-Object { Convert-LoadedRecord $_ })
            MacTargets = @($macTargets | ForEach-Object { Convert-LoadedMacRecord $_ })
        }
        Current = @{
            AppliedAt = [string](Get-ObjProp (Get-ObjProp $state "Current" @{}) "AppliedAt" "")
            Profile = @{}
            RegistryTargets = @()
            MacTargets = @()
        }
        RestoredAt = (Get-Date).ToString("o")
    }
    try { Write-StateFile -Path $StateFile -StateObject $stateOut } catch { }
    return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

if ($Reapply) { exit (Invoke-Reapply) }
if ($Restore) { exit (Invoke-Restore) }

if (-not $DryRun -and -not $isAdmin) {
    Write-Host "ERROR: Device spoofer must run elevated (Administrator). Use -DryRun for a non-admin preview." -ForegroundColor Red
    exit 1
}

Write-SpoofLog "=== Device spoofer start (DryRun=$DryRun NoNetwork=$NoNetwork) ===" "INFO"

$existing = Read-StateFile -Path $StateFile
$origRegs = New-Object System.Collections.Generic.List[object]
$origMacs = New-Object System.Collections.Generic.List[object]
$origCapturedAt = ""
if ($null -ne $existing) {
    $origObj = Get-ObjProp $existing "Original" $null
    if ($null -ne $origObj) {
        $origCapturedAt = [string](Get-ObjProp $origObj "CapturedAt" "")
        foreach ($r in @(Get-ObjProp $origObj "RegistryTargets" @())) {
            $cr = Convert-LoadedRecord $r
            if ($cr -and $cr.KeyPath -and $cr.Name) { $origRegs.Add($cr) }
        }
        foreach ($m in @(Get-ObjProp $origObj "MacTargets" @())) {
            $cm = Convert-LoadedMacRecord $m
            if ($cm -and $cm.ClassKeyPath) { $origMacs.Add($cm) }
        }
    }
}

$plan = Get-TargetRegistryPlan
$needCapture = ($origRegs.Count -eq 0)
if ($needCapture) {
    foreach ($t in $plan) {
        $rec = Get-RegRecord -KeyPath $t.Key -Name $t.Name
        $origRegs.Add($rec)
    }
    $origCapturedAt = (Get-Date).ToString("o")
}

$nics = @()
if (-not $NoNetwork) {
    $nics = @(Get-PhysicalNicTargets)
    if ($origMacs.Count -eq 0) {
        foreach ($n in $nics) {
            $macRec = Get-RegRecord -KeyPath $n.ClassKeyPath -Name "NetworkAddress"
            $origMacs.Add([ordered]@{
                AdapterName = $n.AdapterName
                InterfaceGuid = $n.InterfaceGuid
                ClassKeyPath = $n.ClassKeyPath
                Exists = $macRec.Exists
                Kind = $macRec.Kind
                Binary = $macRec.Binary
                Value = $macRec.Value
                ValueBase64 = $macRec.ValueBase64
            })
        }
    }
}

$spoofPlan = New-SpoofRegistryTargets -Originals @($origRegs.ToArray())

if ($DryRun) {
    Write-Host ""
    Write-Host "=== DRY RUN: planned registry identity changes ===" -ForegroundColor Cyan
    $origMap = Get-RegistryKeyFingerprintMap -Records @($origRegs.ToArray())
    foreach ($r in $spoofPlan.Targets) {
        $fp = "$($r.KeyPath)|$($r.Name)"
        $old = $origMap[$fp]
        $oldTxt = if ($null -ne $old -and $old.Exists) { [string]$old.Value } else { "<not present>" }
        $newTxt = if ($r.Exists) { [string]$r.Value -replace "\r|\n", " " } else { "<delete value>" }
        if ($newTxt.Length -gt 90) { $newTxt = $newTxt.Substring(0, 90) + "..." }
        if ($oldTxt.Length -gt 70) { $oldTxt = $oldTxt.Substring(0, 70) + "..." }
        Write-Host ("  {0} :: {1}`n      old: {2}`n      new: {3}" -f $r.KeyPath, $r.Name, $oldTxt, $newTxt)
    }
    Write-Host ""
    Write-Host "=== DRY RUN: planned physical NIC MAC changes ===" -ForegroundColor Cyan
    foreach ($n in $nics) {
        $newMac = New-LocallyAdministeredMac
        Write-Host ("  {0} ({1}) [{2}] {3} (current {4}) -> {5} (dashed {6})" -f $n.AdapterName, $n.InterfaceDescription, $n.Status, $n.ClassKeyPath, $n.OriginalMac, $newMac, (Format-MacDashed $newMac))
    }
    if ($nics.Count -eq 0) { Write-Host "  (no physical NIC targets found)" }
    Write-Host ""
    Write-Host "DRY RUN complete: no state, registry, or NIC changes made." -ForegroundColor Green
    exit 0
}

# 1. Apply registry spoof values
$appliedReg = New-Object System.Collections.Generic.List[object]
$regOk = 0
$regFail = 0
foreach ($r in $spoofPlan.Targets) {
    try {
        Set-RegRecord -Record $r
        $verify = Get-RegRecord -KeyPath $r.KeyPath -Name $r.Name
        if ($r.Exists) {
            $isMatch = ($verify.Exists -and ([string]$verify.Value -eq [string]$r.Value) -and ($verify.Kind -eq $r.Kind))
        } else {
            $isMatch = (-not $verify.Exists)
        }
        if ($isMatch) {
            $appliedReg.Add($r)
            $regOk++
        } else {
            $appliedReg.Add($r)
            $regFail++
            Write-SpoofLog "Registry verification mismatch for $($r.KeyPath)::$($r.Name) (value may be protected/volatile)" "WARN"
        }
    } catch {
        $regFail++
        Write-SpoofLog "Registry spoof failed for $($r.KeyPath)::$($r.Name): $($_.Exception.Message)" "WARN"
    }
}
Write-SpoofLog "Registry spoof applied: $regOk verified/ok, $regFail issues" "OK"

# 2. Apply physical NIC MAC spoof values
$appliedMacs = New-Object System.Collections.Generic.List[object]
$macOk = 0
$macFail = 0
if (-not $NoNetwork) {
    foreach ($n in $nics) {
        $origEntry = $null
        foreach ($om in $origMacs) {
            if ($om.ClassKeyPath -ieq $n.ClassKeyPath) { $origEntry = $om; break }
        }
        $newMac = New-LocallyAdministeredMac
        $newMacDashed = Format-MacDashed $newMac
        $wasUp = ($n.Status -eq "Up")
        try {
            $rec = New-StringRecord -KeyPath $n.ClassKeyPath -Name "NetworkAddress" -Value $newMac
            Set-RegRecord -Record $rec
            $restarted = Restart-NicSafe -AdapterName $n.AdapterName
            if (-not $restarted) { throw "adapter restart failed" }
            $macApplied = Wait-NicMac -AdapterName $n.AdapterName -ExpectedMac $newMac -TimeoutSec 20
            $upOk = $true
            if ($macApplied -and $wasUp) {
                $upOk = Wait-NicUp -AdapterName $n.AdapterName -TimeoutSec 30
            }
            if ($macApplied -and $upOk) {
                $appliedMacs.Add([ordered]@{
                    AdapterName = $n.AdapterName
                    InterfaceGuid = $n.InterfaceGuid
                    ClassKeyPath = $n.ClassKeyPath
                    SpoofedMac = $newMac
                    MacDashed = $newMacDashed
                    AppliedAt = (Get-Date).ToString("o")
                })
                $macOk++
                Write-SpoofLog "NIC $($n.AdapterName): MAC $($n.OriginalMac) -> $newMacDashed applied" "OK"
            } else {
                $reason = if (-not $macApplied) { "new MAC did not take effect" } else { "adapter did not return to Up" }
                throw $reason
            }
        } catch {
            $errMsg = $_.Exception.Message
            $macFail++
            # Roll back this NIC to the captured original NetworkAddress value.
            try {
                if ($null -ne $origEntry) {
                    $origRec = [ordered]@{
                        KeyPath = $n.ClassKeyPath
                        Name = "NetworkAddress"
                        Exists = $origEntry.Exists
                        Kind = $origEntry.Kind
                        Binary = $origEntry.Binary
                        Value = $origEntry.Value
                        ValueBase64 = $origEntry.ValueBase64
                    }
                    Set-RegRecord -Record $origRec
                    Restart-NicSafe -AdapterName $n.AdapterName | Out-Null
                }
                $origMacTxt = if ($null -ne $origEntry -and $origEntry.Exists) { [string]$origEntry.Value } else { "<removed>" }
                Wait-NicMac -AdapterName $n.AdapterName -ExpectedMac $origMacTxt -TimeoutSec 15 | Out-Null
                if ($wasUp) { Wait-NicUp -AdapterName $n.AdapterName -TimeoutSec 25 | Out-Null }
            } catch { }
            Write-SpoofLog "NIC $($n.AdapterName): MAC spoof failed ($errMsg); rolled back to original value" "WARN"
        }
    }
}
if ($NoNetwork) { Write-SpoofLog "NIC spoof skipped (-NoNetwork)" "INFO" }

Clear-NetworkCaches

# 3. Persist state (Original kept from first capture; Current updated to new spoof)
$stateOut = [ordered]@{
    Version = 2
    StateFileCreatedAt = if ($null -ne $existing -and (Get-ObjProp $existing "StateFileCreatedAt")) { [string](Get-ObjProp $existing "StateFileCreatedAt") } else { (Get-Date).ToString("o") }
    ComputerName = $env:COMPUTERNAME
    Original = @{
        CapturedAt = $origCapturedAt
        RegistryTargets = @($origRegs.ToArray())
        MacTargets = @($origMacs.ToArray())
    }
    Current = @{
        AppliedAt = (Get-Date).ToString("o")
        Profile = $spoofPlan.Profile
        RegistryTargets = @($appliedReg.ToArray())
        MacTargets = @($appliedMacs.ToArray())
    }
    RestoredAt = $null
}
try {
    Write-StateFile -Path $StateFile -StateObject $stateOut
    Write-SpoofLog "State written -> $StateFile" "OK"
    Copy-OriginalBackup -Root $BackupRoot -SourceStateFile $StateFile
} catch {
    Write-SpoofLog "State write failed: $($_.Exception.Message)" "ERROR"
}

# 4. Register startup reapply task
$scriptPath = $PSCommandPath
if (-not $scriptPath) { $scriptPath = $MyInvocation.MyCommand.Path }
if (-not $scriptPath) { $scriptPath = Join-Path $spooferDir "device_spoofer.ps1" }
$taskOk = Register-ReapplyTask -ScriptPath $scriptPath -StatePath $StateFile

# 5. Final summary
Write-Host ""
Write-Host "=== Device spoofer summary ===" -ForegroundColor Cyan
Write-Host ("  MachineGuid       : {0}" -f $spoofPlan.Profile.MachineGuid)
Write-Host ("  System profile    : {0} {1}" -f $spoofPlan.Profile.SystemManufacturer, $spoofPlan.Profile.SystemProductName)
Write-Host ("  BIOS date/version : {0} / {1}" -f $spoofPlan.Profile.BIOSReleaseDate, $spoofPlan.Profile.BIOSVersion)
Write-Host ("  Registry values   : {0} ok, {1} issues" -f $regOk, $regFail)
Write-Host ("  Physical NIC MACs : {0} spoofed, {1} failed/reverted" -f $macOk, $macFail)
Write-Host ("  Startup reapply   : {0}" -f $taskOk)
Write-Host ("  Rollback state    : {0}" -f $StateFile)
Write-Host ("  Restore command   : powershell -ExecutionPolicy Bypass -File `"$scriptPath`" -Restore") -ForegroundColor Yellow
Write-Host "  Note: Win32_BIOS / Win32_DiskDrive firmware serials require a kernel driver or EFI DMI tool; registry/NIC layers are spoofed here." -ForegroundColor DarkGray
Write-SpoofLog "=== Device spoofer done (registry ok=$regOk issues=$regFail, NIC ok=$macOk failed=$macFail, reapply task=$taskOk) ===" "OK"
exit 0
