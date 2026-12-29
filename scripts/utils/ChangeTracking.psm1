#Requires -Version 5.1

Import-Module (Join-Path $PSScriptRoot "NativeCommand.psm1")

$Script:TrackerDataKey = "Win11Optimizer.ChangeTracker.v3"

function New-OptimizationTrackerState {
    return [PSCustomObject]@{
        SchemaVersion = 3
        UserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Baseline = $null
        Tool = "Win11Optimizer"
        SessionId = $null
        CreatedAt = $null
        UpdatedAt = $null
        CompletedAt = $null
        RestoredAt = $null
        Status = "Uninitialized"
        JournalPath = $null
        JournalHealthy = $true
        JournalFailure = $null
        BackupPath = $null
        RestorePointSequenceNumber = $null
        RestorePointDescription = $null
        NextSequence = 1
        RegistryChanges = [System.Collections.ArrayList]::new()
        ServiceChanges = [System.Collections.ArrayList]::new()
        Operations = [System.Collections.ArrayList]::new()
        Errors = [System.Collections.ArrayList]::new()
    }
}

function Get-OptimizationTrackerState {
    $state = [AppDomain]::CurrentDomain.GetData($Script:TrackerDataKey)
    if ($null -eq $state -or $null -eq $state.PSObject.Properties["RegistryChanges"]) {
        $state = New-OptimizationTrackerState
        [AppDomain]::CurrentDomain.SetData($Script:TrackerDataKey, $state)
    } elseif ($null -eq $state.PSObject.Properties["JournalHealthy"]) {
        $state | Add-Member -NotePropertyName JournalHealthy -NotePropertyValue $true
        $state | Add-Member -NotePropertyName JournalFailure -NotePropertyValue $null
    }
    return $state
}

function Write-AtomicJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowNull()][AllowEmptyCollection()]$Value,
        [int]$Depth = 10
    )

    $fullPath = [IO.Path]::GetFullPath($Path)
    $directory = [IO.Path]::GetDirectoryName($fullPath)
    if (-not (Test-Path -LiteralPath $directory)) {
        New-Item -Path $directory -ItemType Directory -Force -ErrorAction Stop | Out-Null
    }

    $tempPath = "$fullPath.$PID.$([guid]::NewGuid().ToString('N')).tmp"
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes((ConvertTo-Json -InputObject $Value -Depth $Depth -ErrorAction Stop))
    try {
        $stream = [IO.FileStream]::new($tempPath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }
        # Windows PowerShell's Move-Item -Force can delete the old file before the move succeeds.
        if ([IO.File]::Exists($fullPath)) { [IO.File]::Replace($tempPath, $fullPath, [NullString]::Value) }
        else { [IO.File]::Move($tempPath, $fullPath) }
    } finally {
        if (Test-Path -LiteralPath $tempPath) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-OptimizationChangeManifest {
    $state = Get-OptimizationTrackerState
    $registryChanges = @($state.RegistryChanges.ToArray())
    $serviceChanges = @($state.ServiceChanges.ToArray())
    $operations = @($state.Operations.ToArray())

    return [PSCustomObject][ordered]@{
        SchemaVersion = $state.SchemaVersion
        UserSid = $state.UserSid
        Tool = $state.Tool
        SessionId = $state.SessionId
        CreatedAt = $state.CreatedAt
        UpdatedAt = $state.UpdatedAt
        CompletedAt = $state.CompletedAt
        RestoredAt = $state.RestoredAt
        Status = $state.Status
        BackupPath = $state.BackupPath
        RestorePointSequenceNumber = $state.RestorePointSequenceNumber
        RestorePointDescription = $state.RestorePointDescription
        ChangeCount = $registryChanges.Count + $serviceChanges.Count + $operations.Count
        RegistryChangeCount = $registryChanges.Count
        ServiceChangeCount = $serviceChanges.Count
        OperationCount = $operations.Count
        Changes = $registryChanges
        RegistryChanges = $registryChanges
        ServiceChanges = $serviceChanges
        Operations = $operations
        Errors = @($state.Errors.ToArray())
    }
}

function Save-OptimizationChangeJournal {
    [CmdletBinding()]
    param([string]$OutputPath)

    $state = Get-OptimizationTrackerState
    if ($OutputPath) { $state.JournalPath = [IO.Path]::GetFullPath($OutputPath) }
    if (-not $state.JournalPath) { return $null }
    if (-not [bool]$state.JournalHealthy) {
        throw "Change journal is unavailable after a prior write failure: $($state.JournalFailure)"
    }

    $state.UpdatedAt = [DateTime]::UtcNow.ToString("o")
    try {
        Write-AtomicJsonFile -Path $state.JournalPath -Value (Get-OptimizationChangeManifest)
    } catch {
        $state.JournalHealthy = $false
        $state.JournalFailure = $_.Exception.Message
        throw
    }
    return $state.JournalPath
}

function Test-OptimizationChangeJournalHealthy {
    return [bool](Get-OptimizationTrackerState).JournalHealthy
}

function Initialize-OptimizationChangeTracker {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [string]$SessionId = ([guid]::NewGuid().ToString("N")),
        [hashtable]$Baseline
    )

    $state = Get-OptimizationTrackerState
    $state.RegistryChanges.Clear()
    $state.ServiceChanges.Clear()
    $state.Operations.Clear()
    $state.Errors.Clear()
    $state.SessionId = $SessionId
    $state.Baseline = $Baseline
    $state.CreatedAt = [DateTime]::UtcNow.ToString("o")
    $state.UpdatedAt = $state.CreatedAt
    $state.CompletedAt = $null
    $state.RestoredAt = $null
    $state.Status = "Initializing"
    $state.JournalPath = [IO.Path]::GetFullPath($JournalPath)
    $state.JournalHealthy = $true
    $state.JournalFailure = $null
    $state.BackupPath = $null
    $state.RestorePointSequenceNumber = $null
    $state.RestorePointDescription = $null
    $state.NextSequence = 1
    Save-OptimizationChangeJournal | Out-Null
    return $state.SessionId
}

function Set-OptimizationChangeSession {
    [CmdletBinding()]
    param(
        [ValidateSet("Initializing","Ready","Applying","Completed","PartiallyFailed","BackupFailed","RestoreFailed","Restored")]
        [string]$Status,
        [AllowNull()][string]$BackupPath,
        [AllowNull()][Nullable[int]]$RestorePointSequenceNumber,
        [AllowNull()][string]$RestorePointDescription
    )

    $state = Get-OptimizationTrackerState
    if ($PSBoundParameters.ContainsKey("Status")) {
        $state.Status = $Status
        if ($Status -eq "Completed" -or $Status -eq "PartiallyFailed") {
            $state.CompletedAt = [DateTime]::UtcNow.ToString("o")
        }
        if ($Status -eq "Restored") { $state.RestoredAt = [DateTime]::UtcNow.ToString("o") }
    }
    if ($PSBoundParameters.ContainsKey("BackupPath")) { $state.BackupPath = $BackupPath }
    if ($PSBoundParameters.ContainsKey("RestorePointSequenceNumber")) { $state.RestorePointSequenceNumber = $RestorePointSequenceNumber }
    if ($PSBoundParameters.ContainsKey("RestorePointDescription")) { $state.RestorePointDescription = $RestorePointDescription }
    Save-OptimizationChangeJournal | Out-Null
}

function Clear-OptimizationTrackedChanges {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][ValidateSet("Registry","Service","Operation")][string]$Collection)

    $state = Get-OptimizationTrackerState
    switch ($Collection) {
        "Registry" { $state.RegistryChanges.Clear() }
        "Service" { $state.ServiceChanges.Clear() }
        "Operation" { $state.Operations.Clear() }
    }
    Save-OptimizationChangeJournal | Out-Null
}

function Add-OptimizationSessionError {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [string]$Source = "Unknown"
    )

    $state = Get-OptimizationTrackerState
    $state.Errors.Add([PSCustomObject]@{
        Source = $Source
        Message = $Message
        Timestamp = [DateTime]::UtcNow.ToString("o")
    }) | Out-Null
    Save-OptimizationChangeJournal | Out-Null
}

function Assert-TrackedBaseline {
    param([hashtable]$Baseline, $Kind, $Target, $OriginalValue, $Metadata)
    if ($null -eq $Baseline) { return }
    $key = "$Kind|$Target"
    $current = $OriginalValue
    switch ($Kind) {
        'RegistryValue' {
            $expected = $Baseline[$key]
            if (!$expected -or $expected.Type -ne $Metadata.OriginalType -or
                (ConvertTo-Json -InputObject $expected.Value -Compress) -cne (ConvertTo-Json -InputObject $OriginalValue -Compress)) {
                throw "System state changed before registry write: $Target"
            }
            return
        }
        'PowerActiveScheme' { $key = 'PowerActiveScheme' }
        'DnsServers' {
            $key = "DnsServers|$($Metadata.InterfaceGuid)"
            $current = if ($Metadata.WasAutomatic) { 'automatic' } else { $OriginalValue -join ',' }
            if (!$Baseline.ContainsKey($key)) { throw "Unreviewed DNS adapter: $Target" }
        }
        'NicPowerManagement' {
            $expected = $Baseline["NicPowerManagement|$($Metadata.InterfaceGuid)"]
            foreach ($setting in $OriginalValue.PSObject.Properties) {
                if (!$expected -or $expected[$setting.Name] -ne $setting.Value) { throw "Adapter power changed before write: $Target" }
            }
            return
        }
        'PowerSetting' {
            if ($Metadata.SchemeGuid -ne $Baseline.PowerActiveScheme) { throw "Active power scheme changed before write" }
            $key = "PowerSetting|$($Metadata.SettingGuid)"
            $current = $OriginalValue.AC
        }
        'PageFileConfiguration' {
            $current = if ($OriginalValue.AutomaticManagedPagefile) { 'systemManaged' } else {
                @($OriginalValue.Settings | Sort-Object Name | ForEach-Object { "$($_.Name)|$($_.InitialSize)|$($_.MaximumSize)" }) -join ','
            }
        }
    }
    if ($Baseline.ContainsKey($key) -and $Baseline[$key] -ne $current) {
        throw "System state changed before write: $Target"
    }
}

function Add-TrackedChange {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("Registry","Service","Operation")][string]$Collection,
        [Parameter(Mandatory = $true)][string]$Kind,
        [Parameter(Mandatory = $true)][string]$Target,
        [AllowNull()]$OriginalValue,
        [AllowNull()]$NewValue,
        [bool]$OriginalExists = $true,
        [string]$Description = "",
        [AllowNull()]$Metadata
    )

    $state = Get-OptimizationTrackerState
    if (-not $state.JournalPath) { throw "Change tracker has not been initialized with a journal path" }
    Assert-TrackedBaseline $state.Baseline $Kind $Target $OriginalValue $Metadata

    $record = [PSCustomObject][ordered]@{
        Id = [guid]::NewGuid().ToString("N")
        Sequence = $state.NextSequence
        Kind = $Kind
        Target = $Target
        OriginalExists = $OriginalExists
        OriginalValue = $OriginalValue
        NewValue = $NewValue
        Description = $Description
        Metadata = $Metadata
        Status = "Pending"
        Error = $null
        Timestamp = [DateTime]::UtcNow.ToString("o")
    }
    $state.NextSequence++

    switch ($Collection) {
        "Registry" { $state.RegistryChanges.Add($record) | Out-Null }
        "Service" { $state.ServiceChanges.Add($record) | Out-Null }
        "Operation" { $state.Operations.Add($record) | Out-Null }
    }
    Save-OptimizationChangeJournal | Out-Null
    return $record.Id
}

function Add-RegistryChangeRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()]$OriginalValue,
        [AllowNull()]$NewValue,
        [bool]$OriginalExists,
        [string]$Description = "",
        [AllowNull()]$Metadata
    )
    return Add-TrackedChange -Collection Registry -Kind "RegistryValue" -Target "$Path|$Name" -OriginalValue $OriginalValue -NewValue $NewValue -OriginalExists $OriginalExists -Description $Description -Metadata $Metadata
}

function Add-ServiceChangeRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [AllowNull()]$OriginalValue,
        [AllowNull()]$NewValue,
        [string]$Description = "",
        [AllowNull()]$Metadata
    )
    return Add-TrackedChange -Collection Service -Kind "ServiceStartup" -Target $ServiceName -OriginalValue $OriginalValue -NewValue $NewValue -OriginalExists $true -Description $Description -Metadata $Metadata
}

function Register-OptimizationChange {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidatePattern('^[A-Za-z][A-Za-z0-9]{0,63}$')][string]$Kind,
        [Parameter(Mandatory = $true)][string]$Target,
        [AllowNull()]$OriginalValue,
        [AllowNull()]$NewValue,
        [bool]$OriginalExists = $true,
        [string]$Description = "",
        [AllowNull()]$Metadata
    )
    return Add-TrackedChange -Collection Operation -Kind $Kind -Target $Target -OriginalValue $OriginalValue -NewValue $NewValue -OriginalExists $OriginalExists -Description $Description -Metadata $Metadata
}

function Set-OptimizationChangeResult {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][ValidateSet("Applied","Failed")][string]$Status,
        [string]$ErrorMessage
    )

    $state = Get-OptimizationTrackerState
    $record = @($state.RegistryChanges) + @($state.ServiceChanges) + @($state.Operations) |
        Where-Object { $_.Id -eq $Id } | Select-Object -First 1
    if (-not $record) { throw "Tracked change was not found: $Id" }
    $record.Status = $Status
    $record.Error = $ErrorMessage
    if ($Status -eq 'Applied' -and $record.Kind -eq 'PowerActiveScheme' -and $null -ne $state.Baseline) {
        $state.Baseline.PowerActiveScheme = if ($record.NewValue -eq 'SCHEME_BALANCED') { '381b4222-f694-41f0-9685-ff5bb260df2e' } else { $record.NewValue }
        # The approved scheme switch invalidates indexes read from the previous plan.
        foreach ($key in @($state.Baseline.Keys -like 'PowerSetting|*')) { $state.Baseline.Remove($key) }
    }
    Save-OptimizationChangeJournal | Out-Null
}

function Get-TrackedRegistryChanges { return @((Get-OptimizationTrackerState).RegistryChanges.ToArray()) }
function Get-TrackedServiceChanges { return @((Get-OptimizationTrackerState).ServiceChanges.ToArray()) }
function Get-TrackedOperations { return @((Get-OptimizationTrackerState).Operations.ToArray()) }

function Get-PagefileSettingSnapshot {
    [CmdletBinding()]
    param()

    return @(Get-CimInstance Win32_PageFileSetting -ErrorAction Stop | ForEach-Object {
        [PSCustomObject]@{
            Name = [string]$_.Name
            InitialSize = [uint32]$_.InitialSize
            MaximumSize = [uint32]$_.MaximumSize
        }
    })
}

function Test-OptimizationManifestOwner {
    param([Parameter(Mandatory = $true)]$Manifest)

    if (($Manifest.SchemaVersion -isnot [int] -and $Manifest.SchemaVersion -isnot [long]) -or
        $Manifest.SchemaVersion -notin @(2, 3)) { throw "Unsupported manifest schema version" }
    if ($null -ne $Manifest.PSObject.Properties["UserSid"]) {
        if ($Manifest.UserSid -isnot [string] -or $Manifest.UserSid -cnotmatch '^S-1-[0-9]+(?:-[0-9]+){1,15}$') {
            throw "Invalid Windows account SID in manifest"
        }
        $owner = [Security.Principal.SecurityIdentifier]::new($Manifest.UserSid)
        if ($owner.Value -cne $Manifest.UserSid) { throw "Invalid Windows account SID in manifest" }
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        if (!$sid) { throw "Cannot identify the current Windows account" }
        return $owner.Value -eq $sid
    }
    # Before v3 only machine-wide records can be safely replayed without an owner.
    if ([int]$Manifest.SchemaVersion -ne 2) { throw "Missing Windows account SID in manifest" }
    foreach ($entry in $Manifest.RegistryExports) {
        if ([string]$entry.RegistryPath -notmatch '^HKLM:\\') { return $false }
    }
    foreach ($entry in @($Manifest.RegistryChanges) + @($Manifest.Changes) + @($Manifest.RegistryValueSnapshots)) {
        if ($entry -and [string]$entry.Metadata.Path -notmatch '^HKLM:\\') { return $false }
    }
    return $true
}

function Read-OptimizationChangeManifest {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path, [switch]$SkipOtherUsers)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "Change manifest was not found: $Path" }
    $data = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    if ($data.Tool -ne "Win11Optimizer" -or [int]$data.SchemaVersion -lt 2 -or -not $data.SessionId) {
        throw "Unsupported or untrusted change manifest: $Path"
    }
    if (-not (Test-OptimizationManifestOwner $data)) {
        if ($SkipOtherUsers) { return $null }
        throw "Cannot verify change manifest ownership for the current Windows user: $Path"
    }
    return $data
}

function Set-OptimizationManifestStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet("RestoreFailed","Restored")][string]$Status,
        [string[]]$Errors = @()
    )

    $data = Read-OptimizationChangeManifest -Path $Path
    if ($Status -eq "Restored") {
        $restoreState = Get-OptimizationManifestRestoreState -Manifest $data
        if ($restoreState.UnrestoredCount -gt 0) {
            throw "Change manifest cannot be marked Restored while $($restoreState.UnrestoredCount) record(s) still require restore"
        }
    }
    $data.Status = $Status
    if ($Status -eq "Restored") {
        if ($null -eq $data.PSObject.Properties["RestoredAt"]) {
            $data | Add-Member -NotePropertyName RestoredAt -NotePropertyValue ([DateTime]::UtcNow.ToString("o"))
        } else {
            $data.RestoredAt = [DateTime]::UtcNow.ToString("o")
        }
    }
    if ($Errors.Count -gt 0) {
        $existing = @($data.Errors)
        $restoreErrors = @($Errors | ForEach-Object {
            [PSCustomObject]@{ Source = "Restore"; Message = $_; Timestamp = [DateTime]::UtcNow.ToString("o") }
        })
        $data.Errors = @($existing + $restoreErrors)
    }
    $data.UpdatedAt = [DateTime]::UtcNow.ToString("o")
    Write-AtomicJsonFile -Path $Path -Value $data
}

function Get-OptimizationManifestRecords {
    param(
        [Parameter(Mandatory = $true)]$Manifest,
        [Parameter(Mandatory = $true)][ValidateSet("Registry","Service","Operation")][string]$Collection
    )

    $property = switch ($Collection) {
        "Registry" {
            if ($null -ne $Manifest.PSObject.Properties["RegistryChanges"]) { $Manifest.PSObject.Properties["RegistryChanges"] }
            else { $Manifest.PSObject.Properties["Changes"] }
        }
        "Service" { $Manifest.PSObject.Properties["ServiceChanges"] }
        "Operation" { $Manifest.PSObject.Properties["Operations"] }
    }
    if ($null -eq $property) { return @() }
    if ($property.Value -isnot [array]) { throw "Manifest $Collection records must be a JSON array" }
    return @($property.Value)
}

function Get-OptimizationManifestRestoreState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)]$Manifest)

    $allowedSessionStatuses = @("Initializing", "Ready", "Applying", "Completed", "PartiallyFailed", "BackupFailed", "RestoreFailed", "Restored")
    if ($allowedSessionStatuses -notcontains [string]$Manifest.Status) { throw "Change manifest has an invalid session status" }
    if (-not $Manifest.CreatedAt) { throw "Change manifest has no creation time" }
    $createdAt = [DateTimeOffset]$Manifest.CreatedAt
    $unrestoredCount = @(Get-OptimizationManifestRestoreEntries -Manifest $Manifest).Count

    $state = if ([string]$Manifest.Status -eq "Restored") {
        if ($unrestoredCount -eq 0) { "Restored" } else { "Inconsistent" }
    } else {
        "Restorable"
    }
    return [PSCustomObject]@{
        State = $state
        UnrestoredCount = $unrestoredCount
        CreatedAt = $createdAt.UtcDateTime
    }
}

function Set-OptimizationChangeRecordRestored {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidateSet("Registry","Service","Operation")][string]$Collection,
        [Parameter(Mandatory = $true)][string]$Id
    )

    $data = Read-OptimizationChangeManifest -Path $Path
    $records = @(Get-OptimizationManifestRecords -Manifest $data -Collection $Collection)
    $matches = @($records | Where-Object { [string]$_.Id -eq $Id })
    if ($matches.Count -ne 1) {
        throw "Expected one $Collection change record with ID $Id, found $($matches.Count)"
    }

    $record = $matches[0]
    $restoredFromStatus = [string]$record.Status
    if (@("Pending", "Applied", "Failed") -notcontains $restoredFromStatus) {
        throw "$Collection change record $Id is not awaiting restore (status: $($record.Status))"
    }

    $record.Status = "Restored"
    $record.PSObject.Properties.Remove("RestoreStarted")
    $restoredAt = [DateTime]::UtcNow.ToString("o")
    if ($null -eq $record.PSObject.Properties["RestoredFromStatus"]) {
        $record | Add-Member -NotePropertyName RestoredFromStatus -NotePropertyValue $restoredFromStatus
    } else {
        $record.RestoredFromStatus = $restoredFromStatus
    }
    if ($null -eq $record.PSObject.Properties["RestoredAt"]) {
        $record | Add-Member -NotePropertyName RestoredAt -NotePropertyValue $restoredAt
    } else {
        $record.RestoredAt = $restoredAt
    }
    if ($null -eq $data.PSObject.Properties["UpdatedAt"]) {
        $data | Add-Member -NotePropertyName UpdatedAt -NotePropertyValue $restoredAt
    } else {
        $data.UpdatedAt = $restoredAt
    }

    if ($Collection -eq "Registry" -and
        $null -ne $data.PSObject.Properties["RegistryChanges"] -and
        $null -ne $data.PSObject.Properties["Changes"]) {
        $data.Changes = @($data.RegistryChanges)
    }

    Write-AtomicJsonFile -Path $Path -Value $data
}

function Invoke-TrackedRestoreRecords {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ChangesJsonPath,
        [Parameter(Mandatory = $true)][ValidateSet("Registry","Service","Operation")][string]$Collection,
        [Parameter(Mandatory = $true)][scriptblock]$RestoreAction,
        [string]$PriorityKind
    )

    $data = Read-OptimizationChangeManifest -Path $ChangesJsonPath
    $records = @(Get-OptimizationManifestRecords -Manifest $data -Collection $Collection)
    $candidates = @($records | Where-Object { @("Pending", "Applied", "Failed") -contains [string]$_.Status })

    $recordIds = @{}
    $allowedRecordStatuses = @("Pending", "Applied", "Failed", "Restored")
    foreach ($record in $records) {
        $recordId = [string]$record.Id
        if ([string]::IsNullOrWhiteSpace($recordId)) {
            throw "$Collection restore cannot start because a record has no ID"
        }
        if ($recordIds.ContainsKey($recordId)) {
            throw "$Collection restore cannot start because record ID $recordId is duplicated"
        }
        $recordIds[$recordId] = $true
        if ($allowedRecordStatuses -notcontains [string]$record.Status) {
            throw "$Collection restore cannot start because record $recordId has unsupported status $($record.Status)"
        }
    }

    $ordered = @()
    if ($PriorityKind) {
        $ordered += @($candidates | Where-Object { [string]$_.Kind -eq $PriorityKind } | Sort-Object Sequence -Descending)
        $ordered += @($candidates | Where-Object { [string]$_.Kind -ne $PriorityKind } | Sort-Object Sequence -Descending)
    } else {
        $ordered = @($candidates | Sort-Object Sequence -Descending)
    }

    $errors = [System.Collections.ArrayList]::new()
    $restoredCount = 0
    foreach ($record in $ordered) {
        $label = if ($Collection -eq "Operation") {
            "$([string]$record.Kind) [$([string]$record.Target)]"
        } else {
            [string]$record.Target
        }

        try {
            $null = & $RestoreAction $record
        } catch {
            $errors.Add("${label}: $($_.Exception.Message)") | Out-Null
            break
        }

        try {
            Set-OptimizationChangeRecordRestored -Path $ChangesJsonPath -Collection $Collection -Id ([string]$record.Id)
        } catch {
            throw "Restore journal update failed after ${label} was restored; remaining records were not processed: $($_.Exception.Message)"
        }
        $restoredCount++
    }

    return [PSCustomObject]@{
        Success = ($errors.Count -eq 0)
        Errors = @($errors.ToArray())
        RestoredCount = $restoredCount
    }
}

function Get-OptimizationManifestRestoreEntries {
    param([Parameter(Mandatory = $true)]$Manifest)

    $entries = [System.Collections.ArrayList]::new()
    $recordIds = @{}
    $sequences = @{}
    $countFields = @{ Registry = "RegistryChangeCount"; Service = "ServiceChangeCount"; Operation = "OperationCount" }
    $allowedStatuses = @("Pending", "Applied", "Failed", "Restored")
    foreach ($collection in @("Registry", "Service", "Operation")) {
        $records = @(Get-OptimizationManifestRecords -Manifest $Manifest -Collection $collection)
        $declaredCount = $Manifest.PSObject.Properties[$countFields[$collection]]
        if ($null -ne $declaredCount -and [string]$declaredCount.Value -ne [string]$records.Count) {
            throw "Change manifest $Collection record count does not match its declared count"
        }
        foreach ($record in $records) {
            $recordId = [string]$record.Id
            if ([string]::IsNullOrWhiteSpace($recordId)) {
                throw "Manifest restore cannot start because a $Collection record has no ID"
            }
            if ($recordIds.ContainsKey($recordId)) {
                throw "Manifest restore cannot start because record ID $recordId is duplicated"
            }
            $recordIds[$recordId] = $true
            if ($allowedStatuses -notcontains [string]$record.Status) {
                throw "Manifest restore cannot start because record $recordId has unsupported status $($record.Status)"
            }
            $sequence = 0
            if (-not [int]::TryParse([string]$record.Sequence, [ref]$sequence) -or $sequence -lt 1) {
                throw "Manifest restore cannot start because record $recordId has an invalid sequence"
            }
            if ($sequences.ContainsKey($sequence)) {
                throw "Manifest restore cannot start because sequence $sequence is duplicated"
            }
            $sequences[$sequence] = $true
            if ([string]$record.Status -ne "Restored") {
                $entries.Add([PSCustomObject]@{ Collection = $collection; Record = $record; Sequence = $sequence }) | Out-Null
            }
        }
    }
    $declaredTotal = $Manifest.PSObject.Properties["ChangeCount"]
    if ($null -ne $declaredTotal -and [string]$declaredTotal.Value -ne [string]$recordIds.Count) {
        throw "Change manifest record count does not match its declared total"
    }
    return $entries.ToArray()
}

function Invoke-OptimizationManifestRestore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ChangesJsonPath,
        [Parameter(Mandatory = $true)][scriptblock]$RegistryRestoreAction,
        [Parameter(Mandatory = $true)][scriptblock]$ServiceRestoreAction
    )

    $data = Read-OptimizationChangeManifest -Path $ChangesJsonPath
    $entries = @(Get-OptimizationManifestRestoreEntries -Manifest $data)
    $errors = [System.Collections.ArrayList]::new()
    $restoredCount = 0
    $ordered = @($entries | Sort-Object Sequence -Descending)
    foreach ($entry in $ordered) {
        $record = $entry.Record
        $label = if ($entry.Collection -eq "Operation") {
            "$([string]$record.Kind) [$([string]$record.Target)]"
        } else {
            [string]$record.Target
        }
        try {
            switch ($entry.Collection) {
                "Registry" { $null = & $RegistryRestoreAction $record }
                "Service" { $null = & $ServiceRestoreAction $record }
                "Operation" { $null = Invoke-OperationRestore -Operation $record -JournalPath $ChangesJsonPath }
            }
        } catch {
            $errors.Add("${label}: $($_.Exception.Message)") | Out-Null
            break
        }

        try {
            Set-OptimizationChangeRecordRestored -Path $ChangesJsonPath -Collection $entry.Collection -Id ([string]$record.Id)
        } catch {
            throw "Restore journal update failed after ${label} was restored; remaining records were not processed: $($_.Exception.Message)"
        }
        $restoredCount++
    }

    return [PSCustomObject]@{
        Success = ($errors.Count -eq 0)
        Errors = @($errors.ToArray())
        RestoredCount = $restoredCount
        DeferredCount = $ordered.Count - $restoredCount - $errors.Count
    }
}

function Get-OptimizerAdapterIpv4RegistryPath {
    param([Parameter(Mandatory = $true)]$Adapter)

    $interfaceGuid = [guid]$Adapter.InterfaceGuid
    if ($interfaceGuid -eq [guid]::Empty) { throw "A valid adapter GUID is required" }
    return "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($interfaceGuid.ToString('B'))"
}

function Get-OptimizerAdapterIpv4DnsState {
    param([Parameter(Mandatory = $true)]$Adapter)

    $path = Get-OptimizerAdapterIpv4RegistryPath -Adapter $Adapter
    $interfaceSettings = Get-ItemProperty -LiteralPath $path -ErrorAction Stop
    $nameServer = [string]$interfaceSettings.NameServer
    $ipv4 = @(Get-DnsClientServerAddress -InterfaceIndex $Adapter.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop)
    if ($ipv4.Count -ne 1 -or $ipv4[0].InterfaceAlias -ne $Adapter.Name) {
        throw "Could not verify the IPv4 DNS interface for $($Adapter.Name)"
    }

    $automatic = [string]::IsNullOrWhiteSpace($nameServer)
    $addresses = if ($automatic) { $ipv4[0].ServerAddresses } else { $nameServer -split '[,;\s]+' }
    return [PSCustomObject]@{
        Automatic = $automatic
        Addresses = [string[]]@($addresses | Where-Object { $_ })
        InputObject = $ipv4[0]
    }
}

function Get-OptimizerAdapterByGuid {
    param([Parameter(Mandatory = $true)][guid]$InterfaceGuid)

    if ($InterfaceGuid -eq [guid]::Empty) { throw "A valid adapter GUID is required" }
    $matching = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop | Where-Object {
        $candidate = [guid]::Empty
        [guid]::TryParse([string]$_.InterfaceGuid, [ref]$candidate) -and $candidate -eq $InterfaceGuid
    })
    if ($matching.Count -ne 1) { throw "Could not verify the network adapter recorded in the journal" }
    return $matching[0]
}

function Get-VerifiedAdapterPower {
    param([Parameter(Mandatory = $true)]$Adapter)

    $guid = [guid]$Adapter.InterfaceGuid
    $name = [WildcardPattern]::Escape($Adapter.Name)
    $power = @(Get-NetAdapterPowerManagement -Name $name -ErrorAction Stop)
    $verified = @(Get-NetAdapter -Name $name -ErrorAction Stop)
    if ($guid -eq [guid]::Empty -or $power.Count -ne 1 -or $verified.Count -ne 1 -or
        $verified[0].Name -ne $Adapter.Name -or [guid]$verified[0].InterfaceGuid -ne $guid) {
        throw "Could not verify adapter power management identity for $($Adapter.Name)"
    }
    return $power[0]
}

function Restore-OptimizerAdapterIpv4Dns {
    param([Parameter(Mandatory = $true)]$Operation)

    if ($Operation.Metadata.WasAutomatic -isnot [bool]) { throw "DNS journal does not record the original DNS mode" }
    $wasAutomatic = $Operation.Metadata.WasAutomatic
    $savedAddresses = [string[]]@($Operation.OriginalValue | Where-Object { $_ })
    if (-not $wasAutomatic) {
        if ($savedAddresses.Count -eq 0) { throw "DNS journal has no original static addresses" }
        foreach ($address in $savedAddresses) {
            [Net.IPAddress]$parsed = $null
            if (-not [Net.IPAddress]::TryParse($address, [ref]$parsed) -or $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
                throw "DNS journal contains an invalid IPv4 address"
            }
        }
    }

    $guidProperty = $Operation.Metadata.PSObject.Properties["InterfaceGuid"]
    # Older builds could record a static baseline as automatic by reading a double-braced registry path.
    if ($null -eq $guidProperty -and $wasAutomatic) {
        throw "Legacy DNS journal cannot verify the original DNS mode; select a verified backup or restore the adapter DNS manually"
    }
    if ($null -ne $guidProperty) {
        $adapter = Get-OptimizerAdapterByGuid $guidProperty.Value
    } else {
        $adapters = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop)
        $interfaceIndex = 0
        $interfaceName = [string]$Operation.Metadata.InterfaceName
        if (-not [int]::TryParse([string]$Operation.Target, [ref]$interfaceIndex) -or $interfaceIndex -le 0 -or [string]::IsNullOrWhiteSpace($interfaceName)) {
            throw "Legacy DNS journal has no verifiable adapter identity"
        }
        $matchingAdapters = @($adapters | Where-Object { $_.InterfaceIndex -eq $interfaceIndex -and $_.Name -eq $interfaceName })
        if ($matchingAdapters.Count -ne 1) { throw "Could not verify the network adapter recorded in the DNS journal" }
        $adapter = $matchingAdapters[0]
    }
    $current = Get-OptimizerAdapterIpv4DnsState -Adapter $adapter
    $addressesMatch = ($current.Addresses -join ',') -eq ($savedAddresses -join ',')
    if ($current.Automatic -eq $wasAutomatic -and ($addressesMatch -or $wasAutomatic)) { return }

    $appliedAutomatic = $Operation.NewValue -is [string] -and $Operation.NewValue -eq "automatic"
    $appliedAddressesMatch = ($current.Addresses -join ',') -eq (@($Operation.NewValue) -join ',')
    if ($current.Automatic -ne $appliedAutomatic -or (-not $appliedAutomatic -and -not $appliedAddressesMatch)) {
        throw "Restore conflict: the adapter does not match the applied DNS settings in the journal"
    }

    if ($wasAutomatic) {
        Set-DnsClientServerAddress -InputObject $current.InputObject -ResetServerAddresses -ErrorAction Stop
    } else {
        Set-DnsClientServerAddress -InputObject $current.InputObject -ServerAddresses $savedAddresses -ErrorAction Stop
    }
    $updated = Get-OptimizerAdapterIpv4DnsState -Adapter $adapter
    if ($updated.Automatic -ne $wasAutomatic -or (-not $wasAutomatic -and ($updated.Addresses -join ',') -ne ($savedAddresses -join ','))) {
        throw "IPv4 DNS verification failed after restore for $($adapter.Name)"
    }
}

function Wait-NetAdapterPowerManagementReady {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [guid]$InterfaceGuid = [guid]::Empty,
        [ValidateRange(0, 300)][int]$TimeoutSeconds = 30,
        [ValidateRange(1, 5000)][int]$PollIntervalMilliseconds = 250
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $lastStatus = $null
    $lastError = $null
    do {
        try {
            $adapter = Get-NetAdapter -Name ([WildcardPattern]::Escape($Name)) -ErrorAction Stop
            if ($InterfaceGuid -ne [guid]::Empty -and [guid]$adapter.InterfaceGuid -ne $InterfaceGuid) { throw "Adapter identity changed" }
            $lastStatus = [string]$adapter.Status
            if ($lastStatus -eq "Up") {
                if ($InterfaceGuid -ne [guid]::Empty) { return Get-VerifiedAdapterPower $adapter }
                return (Get-NetAdapterPowerManagement -Name ([WildcardPattern]::Escape($Name)) -ErrorAction Stop)
            }
        } catch {
            $lastError = $_.Exception.Message
        }

        if ([DateTime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Milliseconds $PollIntervalMilliseconds
    } while ($true)

    $details = if ($lastError) { " Last error: $lastError" } elseif ($lastStatus) { " Last status: $lastStatus" } else { "" }
    throw "Timed out waiting for network adapter '$Name' to return to Up with readable power-management settings after $TimeoutSeconds seconds.$details"
}

function Get-BcdElementSnapshot {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("{current}", "{bootmgr}")][string]$Identifier,
        [Parameter(Mandatory = $true)][string]$Element
    )

    $result = Invoke-CheckedNativeCommand -FilePath "bcdedit.exe" -ArgumentList @("/enum", $Identifier)
    foreach ($line in @($result.Output)) {
        if ($line.ToString() -match "^\s*$([regex]::Escape($Element))\s+(.+?)\s*$") {
            return [PSCustomObject]@{ Exists = $true; Value = $Matches[1] }
        }
    }
    return [PSCustomObject]@{ Exists = $false; Value = $null }
}

function Get-ActivePowerSchemeGuid {
    $result = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/getactivescheme")
    $guid = Get-GuidFromText -InputObject $result.Output
    if (-not $guid) { throw "Unable to determine the active power scheme" }
    return $guid
}

function Get-PowerSettingSnapshot {
    param(
        [Parameter(Mandatory = $true)][string]$SchemeGuid,
        [Parameter(Mandatory = $true)][string]$Subgroup,
        [Parameter(Mandatory = $true)][string]$Setting
    )

    $result = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/qh", $SchemeGuid, $Subgroup, $Setting)
    $text = (@($result.Output) | ForEach-Object { $_.ToString() }) -join "`n"
    $matches = [regex]::Matches($text, '(?i)0x([0-9a-f]{8})')
    if ($matches.Count -lt 2) { throw "Unable to read power setting $Setting" }
    return [PSCustomObject]@{
        AC = [Convert]::ToUInt32($matches[$matches.Count - 2].Groups[1].Value, 16)
        DC = [Convert]::ToUInt32($matches[$matches.Count - 1].Groups[1].Value, 16)
    }
}

function Test-OperationRestoreNeeded {
    param($Operation, $Current)
    if ($Current -eq $Operation.OriginalValue) { return $false }
    if ($Current -ne $Operation.NewValue) { throw "Restore conflict: $($Operation.Target) no longer matches the applied state" }
    return $true
}

function Get-OptimizerSchemeFingerprint {
    param([Parameter(Mandatory = $true)][guid]$Scheme)

    $query = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/qh", $Scheme.ToString())
    $text = ($query.Output -join "`n").Trim()
    if ((Get-GuidFromText $text) -ne $Scheme.ToString() -or $text -notmatch '(?i)0x[0-9a-f]{8}') {
        throw "Cannot verify power scheme contents: $Scheme"
    }
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))) }
    finally { $hash.Dispose() }
}

function Set-OperationRestoreStarted {
    param($Operation, [string]$JournalPath)

    if ($Operation.RestoreStarted -eq $true) { return }
    if ($JournalPath) {
        # Earlier entries may have been completed since this operation was read.
        $journal = Read-OptimizationChangeManifest -Path $JournalPath
        $match = @($journal.Operations | Where-Object { $_.Id -eq $Operation.Id })
        if ($match.Count -ne 1 -or $match[0].Status -eq 'Restored') { throw "Cannot checkpoint restore: $($Operation.Id)" }
        $match[0] | Add-Member -NotePropertyName RestoreStarted -NotePropertyValue $true -Force
        Write-AtomicJsonFile -Path $JournalPath -Value $journal
    }
    $Operation | Add-Member -NotePropertyName RestoreStarted -NotePropertyValue $true -Force
}

function Invoke-OperationRestore {
    param([Parameter(Mandatory = $true)]$Operation, [string]$JournalPath)

    switch ($Operation.Kind) {
        "PowerActiveScheme" {
            $guid = [string]$Operation.OriginalValue
            if ($guid -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { throw "Invalid saved power scheme GUID" }
            $active = Get-ActivePowerSchemeGuid
            if ($active -eq $guid) { return }
            $applied = if ($Operation.NewValue -eq "SCHEME_BALANCED") { "381b4222-f694-41f0-9685-ff5bb260df2e" } else { $Operation.NewValue }
            if ($active -ne $applied) { throw "Restore conflict: active power scheme changed after optimization" }
            Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/setactive", $guid) | Out-Null
            if ((Get-ActivePowerSchemeGuid) -ne $guid) {
                throw "Power scheme verification failed after restore: $guid"
            }
        }
        "PowerSchemeCreated" {
            if (-not [bool]$Operation.OriginalExists) {
                $guid = [string]$Operation.Target
                if ($guid -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { throw "Invalid created power scheme GUID" }
                $list = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/list")
                $listText = (@($list.Output) | ForEach-Object { $_.ToString() }) -join "`n"
                if ($listText -match [regex]::Escape($guid)) {
                    $active = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/getactivescheme")
                    if ((Get-GuidFromText -InputObject $active.Output) -eq $guid.ToLowerInvariant()) {
                        throw "Cannot delete the optimizer power scheme while it is active"
                    }
                    if (!$Operation.Metadata.CreatedFingerprint -or
                        (Get-OptimizerSchemeFingerprint $guid) -cne $Operation.Metadata.CreatedFingerprint) {
                        throw "Restore conflict: the created power scheme was customized or has no verified baseline. Kept $guid"
                    }
                    Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/delete", $guid) | Out-Null
                    $updatedList = Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/list")
                    $updatedText = (@($updatedList.Output) | ForEach-Object { $_.ToString() }) -join "`n"
                    if ($updatedText -match [regex]::Escape($guid)) {
                        throw "Power scheme still exists after restore deletion: $guid"
                    }
                }
            }
        }
        "PowerSetting" {
            $meta = $Operation.Metadata
            $scheme = [string]$meta.SchemeGuid
            $subgroup = [string]$meta.SubgroupGuid
            $setting = [string]$meta.SettingGuid
            foreach ($value in @($scheme, $subgroup, $setting)) {
                if ($value -notmatch '^[A-Za-z0-9_-]+$|^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$') { throw "Invalid power setting identifier" }
            }
            $current = Get-PowerSettingSnapshot $scheme $subgroup $setting
            $pending = @()
            foreach ($axis in @("AC", "DC")) {
                $before = $Operation.OriginalValue.$axis
                $after = $Operation.NewValue.$axis
                if ($null -eq $before -or $before -eq $after) { continue }
                if ($current.$axis -eq [uint32]$before) { continue }
                if ($null -eq $after -or $current.$axis -ne [uint32]$after) {
                    throw "Restore conflict: $axis power setting changed after optimization: $setting"
                }
                $pending += $axis
            }
            if (!$pending.Count -and !$Operation.RestoreStarted) { return }
            Set-OperationRestoreStarted $Operation $JournalPath
            foreach ($axis in $pending) {
                $command = if ($axis -eq "AC") { "/setacvalueindex" } else { "/setdcvalueindex" }
                Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @($command, $scheme, $subgroup, $setting, [string]$Operation.OriginalValue.$axis) | Out-Null
            }
            if ((Get-ActivePowerSchemeGuid) -eq $scheme) {
                Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/setactive", $scheme) | Out-Null
                if ((Get-ActivePowerSchemeGuid) -ne $scheme) { throw "Power scheme reactivation failed: $scheme" }
            }
            $updated = Get-PowerSettingSnapshot $scheme $subgroup $setting
            foreach ($axis in "AC", "DC") {
                if ($null -eq $Operation.OriginalValue.$axis -or $Operation.OriginalValue.$axis -eq $Operation.NewValue.$axis) { continue }
                if ($updated.$axis -ne [uint32]$Operation.OriginalValue.$axis) { throw "Power setting verification failed after restore: $setting ($axis)" }
            }
            $Operation.RestoreStarted = $false
        }
        "DnsServers" {
            Restore-OptimizerAdapterIpv4Dns -Operation $Operation
        }
        "DefenderExclusionPath" {
            if (-not [bool]$Operation.OriginalExists) {
                $target = [string]$Operation.Target
                $existing = @((Get-MpPreference -ErrorAction Stop).ExclusionPath)
                if (@($existing | Where-Object { $_ -and $_.TrimEnd('\') -ieq $target.TrimEnd('\') }).Count -gt 0) {
                    Remove-MpPreference -ExclusionPath $target -ErrorAction Stop
                }
                $updated = @((Get-MpPreference -ErrorAction Stop).ExclusionPath)
                if (@($updated | Where-Object { $_ -and $_.TrimEnd('\') -ieq $target.TrimEnd('\') }).Count -gt 0) {
                    throw "Defender exclusion path still exists after restore: $target"
                }
            }
        }
        "DefenderExclusionProcess" {
            if (-not [bool]$Operation.OriginalExists) {
                $target = [string]$Operation.Target
                $existing = @((Get-MpPreference -ErrorAction Stop).ExclusionProcess)
                if (@($existing | Where-Object { $_ -ieq $target }).Count -gt 0) {
                    Remove-MpPreference -ExclusionProcess $target -ErrorAction Stop
                }
                $updated = @((Get-MpPreference -ErrorAction Stop).ExclusionProcess)
                if (@($updated | Where-Object { $_ -ieq $target }).Count -gt 0) {
                    throw "Defender exclusion process still exists after restore: $target"
                }
            }
        }
        "DefenderPreference" {
            $current = (Get-MpPreference -ErrorAction Stop).PSObject.Properties[[string]$Operation.Target]
            if (!$current) { throw "Defender preference unavailable: $($Operation.Target)" }
            if (!(Test-OperationRestoreNeeded $Operation $current.Value)) { return }
            switch ([string]$Operation.Target) {
                "ScanScheduleDay" { Set-MpPreference -ScanScheduleDay ([int]$Operation.OriginalValue) -ErrorAction Stop }
                "ScanScheduleQuickScanTime" { Set-MpPreference -ScanScheduleQuickScanTime ([int]$Operation.OriginalValue) -ErrorAction Stop }
                "ScanOnlyIfIdleEnabled" { Set-MpPreference -ScanOnlyIfIdleEnabled ([bool]$Operation.OriginalValue) -ErrorAction Stop }
                default { throw "Unsupported Defender preference: $($Operation.Target)" }
            }
            $updated = Get-MpPreference -ErrorAction Stop
            $updatedProperty = $updated.PSObject.Properties[[string]$Operation.Target]
            if ($null -eq $updatedProperty -or $updatedProperty.Value -ne $Operation.OriginalValue) {
                throw "Defender preference verification failed after restore: $($Operation.Target)"
            }
        }
        "BcdElement" {
            $element = [string]$Operation.Target
            $identifier = [string]$Operation.Metadata.Identifier
            $allowedElements = @("bootlog","timeout","numproc","useplatformtick","disabledynamictick","useplatformclock","nx")
            if ($allowedElements -notcontains $element -or $identifier -notmatch '^\{(current|bootmgr)\}$') {
                throw "Unsupported BCD target: $identifier $element"
            }
            $current = Get-BcdElementSnapshot $identifier $element
            if (!(Test-OperationRestoreNeeded $Operation $current.Value)) { return }
            if ([bool]$Operation.OriginalExists) {
                Invoke-CheckedNativeCommand -FilePath "bcdedit.exe" -ArgumentList @("/set", $identifier, $element, [string]$Operation.OriginalValue) | Out-Null
            } else {
                Invoke-CheckedNativeCommand -FilePath "bcdedit.exe" -ArgumentList @("/deletevalue", $identifier, $element) | Out-Null
            }
            $updated = Get-BcdElementSnapshot $identifier $element
            if ($updated.Exists -ne $Operation.OriginalExists -or $updated.Value -ne $Operation.OriginalValue) {
                throw "BCD element verification failed after restore: $identifier $element"
            }
        }
        "FsutilBehavior" {
            $behavior = [string]$Operation.Target
            $fileSystem = [string]$Operation.Metadata.FileSystem
            if ($behavior -match '^(?i)DisableDeleteNotify:(NTFS|ReFS)$') {
                $behavior = "DisableDeleteNotify"
                $targetFileSystem = $Matches[1]
                if ($fileSystem -and -not [string]::Equals($fileSystem, $targetFileSystem, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "Fsutil target and metadata file-system qualifiers do not match"
                }
                $fileSystem = $targetFileSystem
            }
            if (@("disablelastaccess","disable8dot3","DisableDeleteNotify") -notcontains $behavior) {
                throw "Unsupported fsutil behavior: $behavior"
            }
            if ($fileSystem -and ($behavior -ine "DisableDeleteNotify" -or @("NTFS", "ReFS") -notcontains $fileSystem)) {
                throw "Unsupported fsutil file-system qualifier: $fileSystem"
            }
            $queryArguments = @("behavior", "query", $behavior)
            if ($fileSystem) { $queryArguments += $fileSystem }
            $current = Invoke-CheckedNativeCommand -FilePath "fsutil.exe" -ArgumentList $queryArguments
            if (($current.Output -join " ") -notmatch '=\s*(\d+)') { throw "Unable to read fsutil behavior: $behavior" }
            if (!(Test-OperationRestoreNeeded $Operation ([int]$Matches[1]))) { return }
            $arguments = @("behavior", "set", $behavior)
            if ($fileSystem) { $arguments += $fileSystem }
            $arguments += [string]$Operation.OriginalValue
            Invoke-CheckedNativeCommand -FilePath "fsutil.exe" -ArgumentList $arguments | Out-Null
            $queryResult = Invoke-CheckedNativeCommand -FilePath "fsutil.exe" -ArgumentList $queryArguments
            $queryText = (@($queryResult.Output) | ForEach-Object { $_.ToString() }) -join "`n"
            if ($queryText -notmatch '=\s*(\d+)' -or [int]$Matches[1] -ne [int]$Operation.OriginalValue) {
                throw "Fsutil behavior verification failed after restore: $($Operation.Target)"
            }
        }
        "Hibernation" {
            $current = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Control\Power" -Name "HibernateEnabled" -ErrorAction Stop
            if (!(Test-OperationRestoreNeeded $Operation ([int]$current.HibernateEnabled -ne 0))) { return }
            $mode = if ([bool]$Operation.OriginalValue) { "on" } else { "off" }
            Invoke-CheckedNativeCommand -FilePath "powercfg.exe" -ArgumentList @("/hibernate", $mode) | Out-Null
            $updated = Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Control\Power" -Name "HibernateEnabled" -ErrorAction Stop
            if (([int]$updated.HibernateEnabled -ne 0) -ne [bool]$Operation.OriginalValue) {
                throw "Hibernation verification failed after restore"
            }
        }
        "MemoryCompression" {
            $current = (Get-MMAgent -ErrorAction Stop).MemoryCompression
            if ($null -eq $current) { throw "Unable to read memory compression policy" }
            if (!(Test-OperationRestoreNeeded $Operation $current)) { return }
            if ([bool]$Operation.OriginalValue) { Enable-MMAgent -MemoryCompression -ErrorAction Stop }
            else { Disable-MMAgent -MemoryCompression -ErrorAction Stop }
            if ([bool](Get-MMAgent -ErrorAction Stop).MemoryCompression -ne [bool]$Operation.OriginalValue) {
                throw "Memory compression verification failed after restore"
            }
        }
        "NicPowerManagement" {
            $allowedProperties = @("ArpOffload", "D0PacketCoalescing", "DeviceSleepOnDisconnect", "NSOffload", "RsnRekeyOffload", "SelectiveSuspend", "WakeOnMagicPacket", "WakeOnPattern")
            if (-not $Operation.Metadata.InterfaceGuid) { throw "Cannot verify a legacy adapter power journal without a GUID" }
            $adapter = Get-OptimizerAdapterByGuid $Operation.Metadata.InterfaceGuid
            $power = Get-VerifiedAdapterPower $adapter
            $parameters = @{ InputObject = $power; ErrorAction = "Stop" }
            $recorded = $false
            foreach ($propertyName in $allowedProperties) {
                $original = [string]$Operation.OriginalValue.$propertyName
                if (@("Enabled", "Disabled") -notcontains $original -or $original -eq $Operation.NewValue) { continue }
                $recorded = $true
                if ([string]$power.$propertyName -eq $original) { continue }
                if ([string]$power.$propertyName -ne [string]$Operation.NewValue) { throw "Restore conflict: adapter power setting $propertyName changed" }
                $parameters[$propertyName] = $original
            }
            if (-not $recorded) { throw "No restorable adapter power settings were recorded" }
            if ($parameters.Count -eq 2) { return }
            Set-NetAdapterPowerManagement @parameters
            $updated = Wait-NetAdapterPowerManagementReady -Name $adapter.Name -InterfaceGuid $adapter.InterfaceGuid
            foreach ($propertyName in $allowedProperties) {
                if (-not $parameters.ContainsKey($propertyName)) { continue }
                if ([string]$updated.PSObject.Properties[$propertyName].Value -ne [string]$parameters[$propertyName]) {
                    throw "Adapter power setting verification failed after restore: $($Operation.Target) $propertyName"
                }
            }
        }
        "PageFileConfiguration" {
            $original = $Operation.OriginalValue
            $computerSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
            if ($computerSystem.AutomaticManagedPagefile -isnot [bool] -or $original.AutomaticManagedPagefile -isnot [bool]) {
                throw "Cannot verify page file management state"
            }
            $originalSettings = @($original.Settings)
            $originalByName = @{}
            $interruptedDisable = $Operation.NewValue -eq 'disabled' -and $Operation.Status -in 'Pending','Failed'
            if (!$original.AutomaticManagedPagefile -or $interruptedDisable) {
                foreach ($setting in $originalSettings) {
                    $name = [string]$setting.Name
                    if ([string]::IsNullOrWhiteSpace($name) -or $originalByName.ContainsKey($name)) {
                        throw "Page file snapshot contains a missing or duplicate setting name"
                    }
                    $originalByName[$name] = $setting
                }
            }
            if ($computerSystem.AutomaticManagedPagefile) {
                if ($original.AutomaticManagedPagefile) { return }
                if ($Operation.NewValue.AutomaticManagedPagefile -ne $true) { throw "Restore conflict: page file mode changed" }
            } else {
                $manual = @(Get-PagefileSettingSnapshot)
                foreach ($setting in $manual) {
                    $saved = $originalByName[$setting.Name]
                    if (!$saved -or $saved.InitialSize -ne $setting.InitialSize -or $saved.MaximumSize -ne $setting.MaximumSize) {
                        throw "Restore conflict: page file settings changed"
                    }
                }
                if (!$original.AutomaticManagedPagefile -and $manual.Count -eq $originalSettings.Count) { return }
                if (!$Operation.RestoreStarted -and !$interruptedDisable -and ($manual.Count -or $Operation.NewValue -ne "disabled")) {
                    throw "Restore conflict: page file settings changed"
                }
            }
            Set-OperationRestoreStarted $Operation $JournalPath
            if ($computerSystem.AutomaticManagedPagefile -ne $original.AutomaticManagedPagefile) {
                $computerSystem | Set-CimInstance -Property @{ AutomaticManagedPagefile = $original.AutomaticManagedPagefile } -ErrorAction Stop | Out-Null
            }
            if (-not $original.AutomaticManagedPagefile) {
                $currentSettings = @(Get-CimInstance Win32_PageFileSetting -ErrorAction Stop)
                foreach ($setting in $currentSettings) {
                    if (-not $originalByName.ContainsKey([string]$setting.Name)) {
                        $setting | Remove-CimInstance -ErrorAction Stop
                    }
                }
                foreach ($setting in $originalSettings) {
                    $existing = $currentSettings | Where-Object { $_.Name -eq [string]$setting.Name } | Select-Object -First 1
                    if ($existing -and $existing.InitialSize -eq $setting.InitialSize -and $existing.MaximumSize -eq $setting.MaximumSize) { continue }
                    if ($existing) {
                        $existing | Set-CimInstance -Property @{ InitialSize = [uint32]$setting.InitialSize; MaximumSize = [uint32]$setting.MaximumSize } -ErrorAction Stop | Out-Null
                    } else {
                        New-CimInstance Win32_PageFileSetting -Property @{ Name = [string]$setting.Name; InitialSize = [uint32]$setting.InitialSize; MaximumSize = [uint32]$setting.MaximumSize } -ErrorAction Stop | Out-Null
                    }
                }
            }
            $updatedSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
            if ([bool]$updatedSystem.AutomaticManagedPagefile -ne [bool]$original.AutomaticManagedPagefile) {
                throw "Page file management verification failed after restore"
            }
            if (-not [bool]$original.AutomaticManagedPagefile) {
                $updatedSettings = @(Get-CimInstance Win32_PageFileSetting -ErrorAction Stop)
                if ($updatedSettings.Count -ne $originalSettings.Count) {
                    throw "Page file setting count verification failed after restore"
                }
                foreach ($setting in $originalSettings) {
                    $matches = @($updatedSettings | Where-Object { $_.Name -eq [string]$setting.Name })
                    if ($matches.Count -ne 1 -or [uint32]$matches[0].InitialSize -ne [uint32]$setting.InitialSize -or [uint32]$matches[0].MaximumSize -ne [uint32]$setting.MaximumSize) {
                        throw "Page file setting verification failed after restore: $($setting.Name)"
                    }
                }
            }
        }
        default { throw "Unsupported tracked operation kind: $($Operation.Kind)" }
    }
}

function Restore-OptimizationStateChanges {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ChangesJsonPath)

    return Invoke-TrackedRestoreRecords -ChangesJsonPath $ChangesJsonPath -Collection Operation -PriorityKind "PowerActiveScheme" -RestoreAction {
        param($operation)
        Invoke-OperationRestore -Operation $operation -JournalPath $ChangesJsonPath
    }
}

Export-ModuleMember -Function Get-OptimizerSchemeFingerprint, Write-AtomicJsonFile, Test-OptimizationManifestOwner, Get-BcdElementSnapshot, Get-ActivePowerSchemeGuid, Get-PowerSettingSnapshot, Initialize-OptimizationChangeTracker, Set-OptimizationChangeSession, Clear-OptimizationTrackedChanges, Add-OptimizationSessionError, Save-OptimizationChangeJournal, Test-OptimizationChangeJournalHealthy, Get-OptimizationChangeManifest, Add-RegistryChangeRecord, Add-ServiceChangeRecord, Register-OptimizationChange, Set-OptimizationChangeResult, Get-TrackedRegistryChanges, Get-TrackedServiceChanges, Get-TrackedOperations, Get-PagefileSettingSnapshot, Read-OptimizationChangeManifest, Get-OptimizationManifestRestoreState, Set-OptimizationManifestStatus, Set-OptimizationChangeRecordRestored, Invoke-TrackedRestoreRecords, Invoke-OptimizationManifestRestore, Get-OptimizerAdapterIpv4RegistryPath, Get-OptimizerAdapterIpv4DnsState, Get-VerifiedAdapterPower, Wait-NetAdapterPowerManagementReady, Restore-OptimizationStateChanges
