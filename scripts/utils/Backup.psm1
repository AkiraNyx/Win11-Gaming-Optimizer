#Requires -Version 5.1

Import-Module (Join-Path $PSScriptRoot "NativeCommand.psm1")
Import-Module (Join-Path $PSScriptRoot "ChangeTracking.psm1")
Import-Module (Join-Path $PSScriptRoot "Registry.psm1")
Import-Module (Join-Path $PSScriptRoot "RestorePoint.psm1")

function Save-BackupManifest {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Manifest)
    try {
        $Manifest.UpdatedAt = [DateTime]::UtcNow.ToString("o")
        Write-AtomicJsonFile -Path $Path -Value $Manifest
    } catch {
        throw "Backup manifest write failed for $Path`: $($_.Exception.Message)"
    }
}

function Resolve-BackupChildPath {
    param([Parameter(Mandatory = $true)][string]$BackupDirectory, [Parameter(Mandatory = $true)][string]$RelativePath)

    $root = [IO.Path]::GetFullPath($BackupDirectory).TrimEnd('\') + '\'
    $candidate = [IO.Path]::GetFullPath((Join-Path $BackupDirectory $RelativePath))
    if (-not $candidate.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Backup manifest contains a path outside its directory: $RelativePath"
    }
    return $candidate
}

function Get-IdentitySid {
    param([Parameter(Mandatory = $true)]$IdentityReference)

    try {
        if ($IdentityReference -is [string]) {
            if ($IdentityReference -match '^S-\d-(?:\d+-)*\d+$') { return $IdentityReference }
            $IdentityReference = [Security.Principal.NTAccount]::new($IdentityReference)
        }
        return $IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value
    }
    catch { return [string]$IdentityReference }
}

function Assert-TrustedBackupStorage {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$BackupPath)

    $fullPath = [IO.Path]::GetFullPath($BackupPath)
    $backupDirectory = if (Test-Path -LiteralPath $fullPath -PathType Container) {
        $fullPath
    } else {
        [IO.Path]::GetDirectoryName($fullPath)
    }
    if ([string]::IsNullOrWhiteSpace($backupDirectory) -or -not (Test-Path -LiteralPath $backupDirectory -PathType Container)) {
        throw "Backup storage directory was not found: $backupDirectory"
    }

    $backupAcl = Get-Acl -LiteralPath $backupDirectory -ErrorAction Stop
    $trustedSids = @("S-1-5-18", "S-1-5-32-544")
    $parentDirectory = [IO.Directory]::GetParent($backupDirectory)
    if ($null -eq $parentDirectory) { throw "Backup storage has no parent directory: $backupDirectory" }
    $writeRights = [int][System.Security.AccessControl.FileSystemRights]::Write -bor
        [int][System.Security.AccessControl.FileSystemRights]::Delete -bor
        [int][System.Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [int][System.Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [int][System.Security.AccessControl.FileSystemRights]::TakeOwnership

    foreach ($directory in @($backupDirectory, $parentDirectory.FullName)) {
        $acl = if ($directory -eq $backupDirectory) { $backupAcl } else { Get-Acl -LiteralPath $directory -ErrorAction Stop }
        if ($trustedSids -notcontains (Get-IdentitySid -IdentityReference $acl.Owner)) {
            # An effective OWNER RIGHTS ACE replaces the owner's implicit permission to rewrite the ACL.
            $ownerRead = @($acl.Access | Where-Object {
                [string]$_.AccessControlType -eq "Allow" -and (Get-IdentitySid -IdentityReference $_.IdentityReference) -eq "S-1-3-4" -and
                ([int]$_.PropagationFlags -band [int][Security.AccessControl.PropagationFlags]::InheritOnly) -eq 0 -and
                [int]$_.FileSystemRights -eq [int][Security.AccessControl.FileSystemRights]::ReadPermissions
            })
            if ($ownerRead.Count -eq 0) { throw "Backup storage is not owned by a trusted system principal: $directory" }
        }
        foreach ($rule in @($acl.Access)) {
            if ([string]$rule.AccessControlType -ne "Allow") { continue }
            $sid = Get-IdentitySid -IdentityReference $rule.IdentityReference
            if ($trustedSids -notcontains $sid -and (([int]$rule.FileSystemRights -band $writeRights) -ne 0)) {
                throw "Backup storage grants write access to an untrusted principal: $directory"
            }
        }
    }
    return $true
}

function Get-RegistryValueInventory {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$RegistryPath)

    $root = Get-Item -LiteralPath $RegistryPath -ErrorAction Stop
    $rootName = [string]$root.Name
    $keys = @($root) + @(Get-ChildItem -LiteralPath $RegistryPath -Recurse -ErrorAction Stop)
    return @($keys | ForEach-Object {
        [PSCustomObject]@{
            Key = ([string]$_.Name).Substring($rootName.Length).TrimStart('\')
            Values = @($_.GetValueNames())
        }
    })
}

function Get-BackupRegistryValue {
    param([string]$Path, [string]$Name)

    $value = Get-RegistryValueState -Path $Path -Name $Name
    return [PSCustomObject]@{
        OriginalExists = $value.ValueExists
        OriginalValue = $value.Value
        Metadata = [PSCustomObject]@{
            Path = $Path; Name = $Name; OriginalType = $value.Type; OriginalKeyExists = $value.KeyExists
        }
    }
}

function Get-UnexportedRegistrySnapshots {
    param([object[]]$Exports)

    $targets = Get-OptimizerRegistryTargets
    foreach ($path in $targets.Keys) {
        $covered = $false
        foreach ($entry in $Exports) {
            if (($path + '\').StartsWith($entry.RegistryPath + '\', [StringComparison]::OrdinalIgnoreCase)) {
                $covered = $true
                break
            }
        }
        if (!$covered) {
            foreach ($name in $targets[$path]) { Get-BackupRegistryValue $path $name }
        }
    }
}

function Get-GpuRegistryValueSnapshotsForPlan {
    [CmdletBinding()]
    param(
        [object[]]$PlannedItems = @(),
        [string]$ClassPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}",
        [switch]$FullBackup
    )

    $gpuItems = if ($FullBackup) {
        @("nvidiaOptimize", "amdOptimize")
    } else {
        @($PlannedItems | Where-Object {
            $_.Category -eq "gpuOptimization" -and @("nvidiaOptimize", "amdOptimize") -contains $_.Item
        } | ForEach-Object { [string]$_.Item } | Select-Object -Unique)
    }
    if ($gpuItems.Count -eq 0) { return @() }
    if (-not (Test-Path -LiteralPath $ClassPath -ErrorAction Stop)) { return @() }

    $snapshots = [System.Collections.ArrayList]::new()
    $adapters = @(Get-ChildItem -LiteralPath $ClassPath -ErrorAction Stop | Where-Object { $_.PSChildName -match "^\d{4}$" })
    foreach ($adapter in $adapters) {
        $adapterPath = Join-Path $ClassPath $adapter.PSChildName
        $description = (Get-ItemProperty -LiteralPath $adapterPath -Name "DriverDesc" -ErrorAction SilentlyContinue).DriverDesc
        if (-not $description) { continue }

        $valueNames = @()
        if ($gpuItems -contains "nvidiaOptimize" -and $description -match "NVIDIA|GeForce") {
            $valueNames += (Get-OptimizerGpuPolicy NVIDIA).Keys
        }
        if ($gpuItems -contains "amdOptimize" -and $description -match "AMD|Radeon") {
            $valueNames += (Get-OptimizerGpuPolicy AMD).Keys
        }
        if ($valueNames.Count -eq 0) { continue }

        foreach ($valueName in @($valueNames | Select-Object -Unique)) {
            $snapshots.Add((Get-BackupRegistryValue $adapterPath $valueName)) | Out-Null
        }
    }
    return @($snapshots.ToArray())
}

function Remove-RegistryValuesNotInInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RegistryPath,
        [Parameter(Mandatory = $true)]$ValueInventory
    )

    $inventoryByKey = @{}
    foreach ($keyInventory in @($ValueInventory)) {
        $savedValues = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($valueName in @($keyInventory.Values)) { $savedValues.Add([string]$valueName) | Out-Null }
        $inventoryByKey[[string]$keyInventory.Key] = $savedValues
    }
    if (-not $inventoryByKey.ContainsKey("")) { throw "Registry value inventory is missing its root key: $RegistryPath" }

    foreach ($currentKey in @(Get-RegistryValueInventory -RegistryPath $RegistryPath)) {
        $relativePath = [string]$currentKey.Key
        if ($inventoryByKey.ContainsKey($relativePath)) {
            $savedValues = $inventoryByKey[$relativePath]
        } else {
            $savedValues = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        }
        $keyPath = if ([string]::IsNullOrEmpty($relativePath)) { $RegistryPath } else { Join-Path $RegistryPath $relativePath }
        $nativePath = $keyPath -replace '^HKLM:\\', 'HKLM\' -replace '^HKCU:\\', 'HKCU\'
        foreach ($valueName in @($currentKey.Values)) {
            $valueName = [string]$valueName
            if ($savedValues.Contains($valueName)) { continue }
            $arguments = if ([string]::IsNullOrEmpty($valueName)) {
                @("delete", $nativePath, "/ve", "/f")
            } else {
                @("delete", $nativePath, "/v", $valueName, "/f")
            }
            Invoke-CheckedNativeCommand -FilePath "reg.exe" -ArgumentList $arguments | Out-Null
        }
    }
}

function Get-ServiceRegistryStartupSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $servicePath = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $key = Get-Item -LiteralPath $servicePath -ErrorAction Stop
    $valueNames = @($key.GetValueNames())
    if ($valueNames -notcontains "Start") { throw "Service startup value was not found: $ServiceName" }

    $startValue = $key.GetValue("Start", $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($null -eq $startValue) { throw "Service startup value was empty: $ServiceName" }
    $delayedExists = $valueNames -contains "DelayedAutoStart"
    $delayedValue = if ($delayedExists) {
        [int]$key.GetValue("DelayedAutoStart", 0, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    } else {
        0
    }
    return [PSCustomObject]@{
        StartValue = [int]$startValue
        DelayedAutoStartExists = $delayedExists
        DelayedAutoStart = ($delayedValue -ne 0)
    }
}

function Get-ServiceStartupConfiguration {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Service)

    $startValueProperty = $Service.PSObject.Properties["StartValue"]
    if ($null -ne $startValueProperty) {
        $startValue = 0
        if (-not [int]::TryParse([string]$startValueProperty.Value, [ref]$startValue)) {
            throw "Invalid saved service startup value for $($Service.Name): $($startValueProperty.Value)"
        }
        $startType = switch ($startValue) {
            0 { "boot" }
            1 { "system" }
            2 { "auto" }
            3 { "demand" }
            4 { "disabled" }
            default { throw "Unsupported saved service startup value $startValue for $($Service.Name)" }
        }
        return [PSCustomObject]@{ ScStartType = $startType; StartValue = $startValue; UsesRawValue = $true }
    }

    $legacy = switch ([string]$Service.StartMode) {
        "Boot" { [PSCustomObject]@{ ScStartType = "boot"; StartValue = 0; UsesRawValue = $true } }
        "System" { [PSCustomObject]@{ ScStartType = "system"; StartValue = 1; UsesRawValue = $true } }
        "Auto" { [PSCustomObject]@{ ScStartType = "auto"; StartValue = 2; UsesRawValue = $false } }
        "Manual" { [PSCustomObject]@{ ScStartType = "demand"; StartValue = 3; UsesRawValue = $false } }
        "Disabled" { [PSCustomObject]@{ ScStartType = "disabled"; StartValue = 4; UsesRawValue = $false } }
        default { throw "Unsupported startup mode $($Service.StartMode)" }
    }
    return $legacy
}

function Restore-ServiceStartupSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Service)

    $configuration = Get-ServiceStartupConfiguration -Service $Service
    if (-not $configuration.UsesRawValue) {
        $startupType = switch ([string]$Service.StartMode) {
            "Auto" { "Automatic" }
            "Manual" { "Manual" }
            "Disabled" { "Disabled" }
            default { throw "Unsupported startup mode $($Service.StartMode)" }
        }
        Set-Service -Name ([string]$Service.Name) -StartupType $startupType -ErrorAction Stop
        return
    }

    Invoke-CheckedNativeCommand -FilePath "sc.exe" -ArgumentList @("config", [string]$Service.Name, "start=", $configuration.ScStartType) | Out-Null
    $delayedExistsProperty = $Service.PSObject.Properties["DelayedAutoStartExists"]
    if ($null -ne $delayedExistsProperty) {
        $servicePath = "HKLM:\SYSTEM\CurrentControlSet\Services\$($Service.Name)"
        $current = Get-ItemProperty -LiteralPath $servicePath -ErrorAction Stop
        $currentDelayed = $current.PSObject.Properties["DelayedAutoStart"]
        if ([bool]$delayedExistsProperty.Value) {
            $delayedValue = [int][bool]$Service.DelayedAutoStart
            if ($null -ne $currentDelayed) {
                Set-ItemProperty -LiteralPath $servicePath -Name "DelayedAutoStart" -Value $delayedValue -ErrorAction Stop | Out-Null
            } else {
                New-ItemProperty -LiteralPath $servicePath -Name "DelayedAutoStart" -Value $delayedValue -PropertyType DWord -ErrorAction Stop | Out-Null
            }
        } elseif ($null -ne $currentDelayed) {
            Remove-ItemProperty -LiteralPath $servicePath -Name "DelayedAutoStart" -Force -ErrorAction Stop
        }
    }

    $updated = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$($Service.Name)" -ErrorAction Stop
    if ($null -eq $updated.PSObject.Properties["Start"] -or [int]$updated.Start -ne [int]$configuration.StartValue) {
        throw "Service startup value verification failed after restore: $($Service.Name)"
    }
    if ($null -ne $delayedExistsProperty) {
        $updatedDelayed = $updated.PSObject.Properties["DelayedAutoStart"]
        $expectedDelayedExists = [bool]$delayedExistsProperty.Value
        if (($null -ne $updatedDelayed) -ne $expectedDelayedExists) {
            throw "Service delayed-start presence verification failed after restore: $($Service.Name)"
        }
        if ($expectedDelayedExists -and [int]$updatedDelayed.Value -ne [int][bool]$Service.DelayedAutoStart) {
            throw "Service delayed-start verification failed after restore: $($Service.Name)"
        }
    }
}

function New-OptimizationBackup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OutputDirectory,
        [string]$RestorePointDescription,
        [AllowEmptyCollection()][object[]]$PlannedItems
    )

    $outputFullPath = [IO.Path]::GetFullPath($OutputDirectory)
    if (-not (Test-Path -LiteralPath $outputFullPath)) {
        New-Item -Path $outputFullPath -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $backupId = "backup_$timestamp"
    $backupDirectory = Join-Path $outputFullPath $backupId
    if (Test-Path -LiteralPath $backupDirectory) {
        $backupId = "$backupId`_$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $backupDirectory = Join-Path $outputFullPath $backupId
    }
    New-Item -Path $backupDirectory -ItemType Directory -ErrorAction Stop | Out-Null

    if (-not $RestorePointDescription) { $RestorePointDescription = "Win11Opt-PreApply-$timestamp" }
    $manifestPath = Join-Path $backupDirectory "backup_manifest.json"
    $errors = [System.Collections.ArrayList]::new()
    $warnings = [System.Collections.ArrayList]::new()
    $manifest = [PSCustomObject][ordered]@{
        SchemaVersion = 3
        UserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Tool = "Win11Optimizer"
        Kind = "PreApplyBackup"
        BackupId = $backupId
        CreatedAt = [DateTime]::UtcNow.ToString("o")
        UpdatedAt = $null
        Status = "Creating"
        RestorePointSequenceNumber = $null
        RestorePointDescription = $RestorePointDescription
        RegistryExports = @()
        RegistryValueSnapshots = @()
        ServicesSnapshot = $null
        PowerScheme = $null
        DiagnosticSnapshots = @()
        Errors = @()
        Warnings = @()
    }
    Save-BackupManifest -Path $manifestPath -Manifest $manifest

    $restoreResult = New-OptimizationRestorePoint -Description $RestorePointDescription
    if ($restoreResult.Success) {
        $manifest.RestorePointSequenceNumber = $restoreResult.SequenceNumber
        $manifest.RestorePointDescription = $restoreResult.Description
    } else {
        $warnings.Add($restoreResult.Message) | Out-Null
    }
    Save-BackupManifest -Path $manifestPath -Manifest $manifest

    $registryPaths = @(
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\DeliveryOptimization",
        "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings",
        "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate",
        "HKLM:\SOFTWARE\Policies\Microsoft\Windows",
        "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile",
        "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power",
        "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management",
        "HKLM:\SYSTEM\CurrentControlSet\Control\Power",
        "HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl",
        "HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl",
        "HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers",
        "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces",
        "HKCU:\Control Panel\Desktop\WindowMetrics",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize",
        "HKCU:\Software\Microsoft\GameBar",
        "HKCU:\System\GameConfigStore",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo",
        "HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager"
    )

    $registryExports = [System.Collections.ArrayList]::new()
    $registryIndex = 0
    foreach ($path in $registryPaths) {
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $registryIndex++
        $fileName = "registry_{0:D2}.reg" -f $registryIndex
        $exportPath = Join-Path $backupDirectory $fileName
        $nativePath = $path -replace '^HKLM:\\', 'HKLM\' -replace '^HKCU:\\', 'HKCU\'
        try {
            $valueInventory = @(Get-RegistryValueInventory -RegistryPath $path)
        } catch {
            $errors.Add("Registry inventory failed for $path`: $($_.Exception.Message)") | Out-Null
            continue
        }
        try {
            Invoke-CheckedNativeCommand -FilePath "reg.exe" -ArgumentList @("export", $nativePath, $exportPath, "/y") | Out-Null
            $registryExports.Add([PSCustomObject]@{ RegistryPath = $path; File = $fileName; ValueInventory = $valueInventory }) | Out-Null
        } catch {
            $errors.Add("Registry export failed for $path`: $($_.Exception.Message)") | Out-Null
        }
    }
    $manifest.RegistryExports = @($registryExports.ToArray())
    try {
        $manifest.RegistryValueSnapshots = @(Get-UnexportedRegistrySnapshots $manifest.RegistryExports)
    } catch {
        $errors.Add("Registry value snapshot failed for uncovered settings: $($_.Exception.Message)") | Out-Null
    }
    try {
        if ($PSBoundParameters.ContainsKey("PlannedItems")) {
            $manifest.RegistryValueSnapshots += @(Get-GpuRegistryValueSnapshotsForPlan -PlannedItems $PlannedItems)
        } else {
            $manifest.RegistryValueSnapshots += @(Get-GpuRegistryValueSnapshotsForPlan -FullBackup)
        }
    } catch {
        $errors.Add("Registry value snapshot failed for display adapters: $($_.Exception.Message)") | Out-Null
    }
    Save-BackupManifest -Path $manifestPath -Manifest $manifest

    try {
        $serviceFile = "services_snapshot.json"
        $services = Get-CimInstance Win32_Service -ErrorAction Stop | ForEach-Object {
            $startupSnapshot = Get-ServiceRegistryStartupSnapshot -ServiceName ([string]$_.Name)
            [PSCustomObject]@{
                Name = $_.Name
                DisplayName = $_.DisplayName
                State = $_.State
                StartMode = $_.StartMode
                StartValue = $startupSnapshot.StartValue
                DelayedAutoStartExists = $startupSnapshot.DelayedAutoStartExists
                DelayedAutoStart = $startupSnapshot.DelayedAutoStart
            }
        }
        Write-AtomicJsonFile -Path (Join-Path $backupDirectory $serviceFile) -Value @($services) -Depth 4
        $manifest.ServicesSnapshot = $serviceFile
    } catch {
        $errors.Add("Service snapshot failed: $($_.Exception.Message)") | Out-Null
    }
    Save-BackupManifest -Path $manifestPath -Manifest $manifest

    try {
        $activeResult = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/getactivescheme")
        $activeGuid = Get-GuidFromText -InputObject $activeResult.Output
        if (-not $activeGuid) { throw "The active power scheme GUID could not be parsed" }
        $powerFile = "active_power_scheme.pow"
        Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/export", (Join-Path $backupDirectory $powerFile), $activeGuid) | Out-Null
        $manifest.PowerScheme = [PSCustomObject]@{ ActiveGuid = $activeGuid; File = $powerFile }
    } catch {
        $errors.Add("Power scheme snapshot failed: $($_.Exception.Message)") | Out-Null
    }
    Save-BackupManifest -Path $manifestPath -Manifest $manifest

    $diagnosticSnapshots = [System.Collections.ArrayList]::new()
    $diagnostics = @(
        @{ File = "dns_snapshot.json"; Script = { Get-DnsClientServerAddress -ErrorAction Stop | Select-Object InterfaceIndex, InterfaceAlias, AddressFamily, ServerAddresses } },
        @{ File = "defender_snapshot.json"; Script = { Get-MpPreference -ErrorAction Stop | Select-Object ExclusionPath, ExclusionProcess, ScanScheduleDay, ScanScheduleQuickScanTime } },
        @{ File = "pagefile_snapshot.json"; Script = {
            [PSCustomObject]@{
                AutomaticManagedPagefile = (Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).AutomaticManagedPagefile
                Settings = @(Get-CimInstance Win32_PageFileSetting -ErrorAction Stop | Select-Object Name, InitialSize, MaximumSize)
            }
        } },
        @{ File = "memory_snapshot.json"; Script = { Get-MMAgent -ErrorAction Stop | Select-Object MemoryCompression } }
    )
    foreach ($diagnostic in $diagnostics) {
        try {
            $value = & $diagnostic.Script
            Write-AtomicJsonFile -Path (Join-Path $backupDirectory $diagnostic.File) -Value $value -Depth 6
            $diagnosticSnapshots.Add($diagnostic.File) | Out-Null
        } catch {
            $warnings.Add("Optional snapshot $($diagnostic.File) failed: $($_.Exception.Message)") | Out-Null
        }
    }
    try {
        $bcd = Invoke-CheckedNativeCommand -FilePath "bcdedit.exe" -ArgumentList @("/enum", "{current}")
        $bcd.Output | Out-File -LiteralPath (Join-Path $backupDirectory "bcd_current.txt") -Encoding UTF8
        $diagnosticSnapshots.Add("bcd_current.txt") | Out-Null
    } catch {
        $warnings.Add("Optional BCD snapshot failed: $($_.Exception.Message)") | Out-Null
    }

    $manifest.DiagnosticSnapshots = @($diagnosticSnapshots.ToArray())
    $manifest.Errors = @($errors.ToArray())
    $manifest.Warnings = @($warnings.ToArray())
    $manifest.Status = if ($errors.Count -eq 0) { "Completed" } else { "Failed" }
    Save-BackupManifest -Path $manifestPath -Manifest $manifest

    return [PSCustomObject]@{
        Success = ($errors.Count -eq 0)
        BackupId = $backupId
        BackupDirectory = $backupDirectory
        ManifestPath = $manifestPath
        RestorePointSequenceNumber = $manifest.RestorePointSequenceNumber
        RestorePointDescription = $manifest.RestorePointDescription
        Errors = @($errors.ToArray())
        Warnings = @($warnings.ToArray())
    }
}

function Read-OptimizationBackupManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$BackupPath, [switch]$SkipOtherUsers)

    $backupDirectory = if (Test-Path -LiteralPath $BackupPath -PathType Container) {
        [IO.Path]::GetFullPath($BackupPath)
    } else {
        [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($BackupPath))
    }
    $manifestPath = if (Test-Path -LiteralPath $BackupPath -PathType Container) {
        Join-Path $backupDirectory "backup_manifest.json"
    } else {
        [IO.Path]::GetFullPath($BackupPath)
    }
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { throw "Backup manifest was not found: $manifestPath" }

    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    if ($manifest.Tool -ne "Win11Optimizer" -or [int]$manifest.SchemaVersion -lt 2 -or $manifest.Kind -ne "PreApplyBackup") {
        throw "Unsupported or untrusted backup manifest: $manifestPath"
    }
    if (-not (Test-OptimizationManifestOwner $manifest)) {
        if ($SkipOtherUsers) { return $null }
        throw "Cannot verify backup ownership for the current Windows user: $manifestPath"
    }
    if ((Split-Path -Leaf $backupDirectory) -ne $manifest.BackupId) {
        throw "Backup directory does not match the manifest backup ID"
    }
    $status = $manifest.PSObject.Properties["Status"]
    if ($null -ne $status -and [string]$status.Value -ne "Completed") {
        throw "The backup was not completed ($($status.Value)): $manifestPath"
    }
    if (@($manifest.Errors | Where-Object { $_ }).Count -gt 0) { throw "The backup recorded capture errors: $manifestPath" }
    return [PSCustomObject]@{ Directory = $backupDirectory; Path = $manifestPath; Manifest = $manifest }
}

function Get-BackupRestoreFile {
    param($Backup, [string]$RelativePath)

    $file = Resolve-BackupChildPath -BackupDirectory $Backup.Directory -RelativePath $RelativePath
    if (-not (Test-Path -LiteralPath $file -PathType Leaf -ErrorAction Stop) -or (Get-Item -LiteralPath $file -ErrorAction Stop).Length -eq 0) {
        throw "Missing or empty backup artifact: $RelativePath"
    }
    return $file
}

function Get-BackupPowerIndexes {
    param([string]$Scheme)

    $result = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/qh", $Scheme)
    if ((Get-GuidFromText $result.Output) -ne $Scheme) { throw "Unexpected power scheme in query result" }
    $settings = @{}
    $subgroup = $null
    $key = $null
    # /qh localizes labels. Only the four-space index rows belong to AC/DC, not the six-space range rows.
    foreach ($line in $result.Output) {
        if ($line -match '^(  |    )\S.*?\b([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\b') {
            if ($key -and $settings[$key].Count -ne 2) { throw "Incomplete power setting: $key" }
            if ($Matches[1].Length -eq 2) {
                $subgroup = $Matches[2]
                $key = $null
            } else {
                $key = "$subgroup|$($Matches[2])"
                if (-not $subgroup -or $settings.ContainsKey($key)) { throw "Invalid power setting: $key" }
                $settings[$key] = @()
            }
        } elseif ($line -match '^    \S.*?0x([0-9a-f]{8})\s*$') {
            if (-not $key) { throw "Unidentified power setting" }
            $settings[$key] += [Convert]::ToUInt32($Matches[1], 16)
        }
    }
    if (-not $settings.Count -or ($key -and $settings[$key].Count -ne 2)) { throw "Incomplete power scheme: $Scheme" }
    return $settings
}

function Restore-BackupPowerScheme {
    param([string]$SavedGuid, [string]$PowerFile)

    $list = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/list")
    $exists = ($list.Output -join " ") -match "\b$([regex]::Escape($SavedGuid))\b"
    # Never delete an existing plan. Read the exported settings through a temporary import.
    $importGuid = if ($exists) { [guid]::NewGuid().ToString() } else { $SavedGuid }
    Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/import", $PowerFile, $importGuid) | Out-Null
    try {
        $saved = Get-BackupPowerIndexes $importGuid
        if ($exists) {
            $current = Get-BackupPowerIndexes $SavedGuid
            foreach ($key in $saved.Keys) {
                if (-not $current.ContainsKey($key)) { throw "Power setting unavailable: $key" }
            }
            foreach ($key in $saved.Keys) {
                $subgroup, $setting = $key.Split('|')
                foreach ($index in 0, 1) {
                    if ($current[$key][$index] -eq $saved[$key][$index]) { continue }
                    $command = @("/setacvalueindex", "/setdcvalueindex")[$index]
                    Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @($command, $SavedGuid, $subgroup, $setting, [string]$saved[$key][$index]) | Out-Null
                }
            }
        }
        Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/setactive", $SavedGuid) | Out-Null
        $active = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/getactivescheme")
        if ((Get-GuidFromText $active.Output) -ne $SavedGuid) { throw "The saved power scheme was not activated" }
        $updated = Get-BackupPowerIndexes $SavedGuid
        foreach ($key in $saved.Keys) {
            if (($updated[$key] -join ',') -ne ($saved[$key] -join ',')) { throw "Power setting not restored: $key" }
        }
    } finally {
        if ($exists) { Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/delete", $importGuid) | Out-Null }
    }
}

function Restore-OptimizationBackup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$BackupPath,
        [switch]$SkipRegistry,
        [switch]$SkipServices,
        [switch]$SkipPower
    )

    Assert-TrustedBackupStorage -BackupPath $BackupPath | Out-Null
    $backup = Read-OptimizationBackupManifest -BackupPath $BackupPath
    $registryInputs = @()
    $registrySnapshots = @()
    $services = @()
    $savedGuid = $null
    $powerFile = $null
    if (-not $SkipRegistry) {
        $registryInputs = @(foreach ($entry in $backup.Manifest.RegistryExports) {
            if ([string]::IsNullOrWhiteSpace([string]$entry.RegistryPath)) { throw "Backup registry export has no registry path" }
            [PSCustomObject]@{ Entry = $entry; File = (Get-BackupRestoreFile -Backup $backup -RelativePath $entry.File) }
        })
        $registrySnapshots = @($backup.Manifest.RegistryValueSnapshots | Where-Object { $_ })
        foreach ($snapshot in $registrySnapshots) {
            if (-not $snapshot.Metadata.Path -or -not $snapshot.Metadata.Name) { throw "Backup registry value snapshot has no target" }
        }
    }
    if (-not $SkipServices -and $backup.Manifest.ServicesSnapshot) {
        $servicePath = Get-BackupRestoreFile -Backup $backup -RelativePath $backup.Manifest.ServicesSnapshot
        $serviceSnapshot = Get-Content -LiteralPath $servicePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $services = @($serviceSnapshot)
        $serviceNames = @{}
        foreach ($service in $services) {
            $name = [string]$service.Name
            if ([string]::IsNullOrWhiteSpace($name) -or $serviceNames.ContainsKey($name)) { throw "Backup service snapshot has a missing or duplicate service name" }
            $serviceNames[$name] = $true
            $null = Get-ServiceStartupConfiguration -Service $service
        }
        if ($services.Count -eq 0) { throw "Backup service snapshot contains no services" }
    }
    if (-not $SkipPower -and $backup.Manifest.PowerScheme) {
        $powerFile = Get-BackupRestoreFile -Backup $backup -RelativePath $backup.Manifest.PowerScheme.File
        $savedGuid = ([guid]([string]$backup.Manifest.PowerScheme.ActiveGuid)).ToString()
        if ($savedGuid -eq ([guid]::Empty).ToString()) { throw "Backup has no valid active power scheme" }
    }
    if ($registryInputs.Count + $registrySnapshots.Count + $services.Count -eq 0 -and -not $savedGuid) {
        throw "Backup contains no verified restorable artifacts"
    }
    if ([string]$backup.Manifest.Status -eq "Completed" -and
        ((-not $SkipRegistry -and $registryInputs.Count + $registrySnapshots.Count -eq 0) -or
         (-not $SkipServices -and $services.Count -eq 0) -or (-not $SkipPower -and -not $savedGuid))) {
        throw "Completed backup is missing a required restore section"
    }

    $errors = [System.Collections.ArrayList]::new()
    $restored = 0

    foreach ($registryInput in $registryInputs) {
        $entry = $registryInput.Entry
        try {
            Invoke-CheckedNativeCommand -FilePath "reg.exe" -ArgumentList @("import", $registryInput.File) | Out-Null
            if ($entry.PSObject.Properties.Name -contains "ValueInventory") {
                Remove-RegistryValuesNotInInventory -RegistryPath ([string]$entry.RegistryPath) -ValueInventory $entry.ValueInventory
            }
            $restored++
        } catch {
            $errors.Add($_.Exception.Message) | Out-Null
        }
    }
    foreach ($snapshot in $registrySnapshots) {
        try {
            Restore-RegistryChangeRecord -Change $snapshot -BackupSnapshot
            $restored++
        } catch {
            $errors.Add("Registry value snapshot restore failed for $($snapshot.Metadata.Path)\$($snapshot.Metadata.Name): $($_.Exception.Message)") | Out-Null
        }
    }

    foreach ($service in $services) {
        try {
            Restore-ServiceStartupSnapshot -Service $service
            $restored++
        } catch {
            $errors.Add("Service $($service.Name): $($_.Exception.Message)") | Out-Null
        }
    }

    if ($savedGuid) {
        try {
            Restore-BackupPowerScheme $savedGuid $powerFile
            $restored++
        } catch {
            $errors.Add("Power scheme restore failed: $($_.Exception.Message)") | Out-Null
        }
    }

    return [PSCustomObject]@{ Success = ($errors.Count -eq 0); Errors = @($errors.ToArray()); RestoredCount = $restored }
}

Export-ModuleMember -Function New-OptimizationBackup, Read-OptimizationBackupManifest, Restore-OptimizationBackup, Assert-TrustedBackupStorage
