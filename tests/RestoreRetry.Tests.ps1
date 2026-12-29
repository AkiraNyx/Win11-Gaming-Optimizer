#Requires -Version 5.1

$ErrorActionPreference = "Stop"

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message (expected: $Expected; actual: $Actual)"
    }
}

function Assert-Match {
    param([string]$Actual, [string]$Pattern, [string]$Message)
    if ($Actual -notmatch $Pattern) {
        throw "$Message (value: $Actual)"
    }
}

function New-TestRecord {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][int]$Sequence,
        [string]$Kind = "TestOperation",
        [string]$Target = "TestTarget",
        [Parameter(Mandatory = $true)][string]$Status,
        [bool]$OriginalExists = $true,
        [AllowNull()]$OriginalValue = "before",
        [AllowNull()]$Metadata = $null
    )

    return [PSCustomObject][ordered]@{
        Id = $Id
        Sequence = $Sequence
        Kind = $Kind
        Target = $Target
        OriginalExists = $OriginalExists
        OriginalValue = $OriginalValue
        NewValue = "after"
        Description = "Restore retry regression record"
        Metadata = $Metadata
        Status = $Status
        Error = $null
        Timestamp = [DateTime]::UtcNow.ToString("o")
    }
}

function New-TestManifest {
    param(
        [object[]]$RegistryChanges = @(),
        [object[]]$ServiceChanges = @(),
        [object[]]$Operations = @()
    )

    return [PSCustomObject][ordered]@{
        SchemaVersion = 2
        Tool = "Win11Optimizer"
        SessionId = [guid]::NewGuid().ToString("N")
        UserSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        CreatedAt = [DateTime]::UtcNow.ToString("o")
        UpdatedAt = [DateTime]::UtcNow.ToString("o")
        CompletedAt = [DateTime]::UtcNow.ToString("o")
        RestoredAt = $null
        Status = "Completed"
        BackupPath = $null
        RestorePointSequenceNumber = $null
        RestorePointDescription = $null
        ChangeCount = $RegistryChanges.Count + $ServiceChanges.Count + $Operations.Count
        RegistryChangeCount = $RegistryChanges.Count
        ServiceChangeCount = $ServiceChanges.Count
        OperationCount = $Operations.Count
        Changes = @($RegistryChanges)
        RegistryChanges = @($RegistryChanges)
        ServiceChanges = @($ServiceChanges)
        Operations = @($Operations)
        Errors = @()
    }
}

function Write-TestManifest {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)]$Manifest)
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($Path, ($Manifest | ConvertTo-Json -Depth 10), $encoding)
}

function Get-RecordStatus {
    param($Manifest, [Parameter(Mandatory = $true)][string]$Collection, [Parameter(Mandatory = $true)][string]$Id)
    return [string](@($Manifest.$Collection | Where-Object { [string]$_.Id -eq $Id })[0].Status)
}

function Get-RecordProperty {
    param(
        $Manifest,
        [Parameter(Mandatory = $true)][string]$Collection,
        [Parameter(Mandatory = $true)][string]$Id,
        [Parameter(Mandatory = $true)][string]$Property
    )
    return @($Manifest.$Collection | Where-Object { [string]$_.Id -eq $Id })[0].$Property
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$utilsPath = Join-Path $repositoryRoot "scripts\utils"
$changeTrackingSource = Get-Content -LiteralPath (Join-Path $utilsPath "ChangeTracking.psm1") -Raw
$storageSource = Get-Content -LiteralPath (Join-Path $repositoryRoot "scripts\modules\StorageOptimization.psm1") -Raw
$restoreSource = Get-Content -LiteralPath (Join-Path $repositoryRoot "scripts\restore.ps1") -Raw
$uninstallSource = Get-Content -LiteralPath (Join-Path $repositoryRoot "scripts\uninstall.ps1") -Raw
Assert-Match $changeTrackingSource 'Get-CimInstance Win32_PageFileSetting -ErrorAction Stop' "Page file restore must fail when page file inventory cannot be read"
Assert-Match $storageSource 'Get-PagefileSettingSnapshot' "Page file optimization must use the strict snapshot helper"
Assert-Match $restoreSource 'Automatic restore stopped before making changes' "Automatic restore discovery must stop on an invalid change manifest"
Assert-Match $restoreSource ([regex]::Escape('changes_\d{8}_\d{6}')) "Automatic restore discovery must ignore stray change filenames"
Assert-Match $uninstallSource ([regex]::Escape('changes_\d{8}_\d{6}')) "Uninstall discovery must ignore stray change filenames"
Import-Module -Name (Join-Path $utilsPath "ChangeTracking.psm1") -Force
Import-Module -Name (Join-Path $utilsPath "NativeCommand.psm1") -Force
Import-Module -Name (Join-Path $utilsPath "Registry.psm1") -Force
Import-Module -Name (Join-Path $utilsPath "RestorePoint.psm1") -Force
Import-Module -Name (Join-Path $utilsPath "Service.psm1") -Force
Import-Module -Name (Join-Path $utilsPath "Backup.psm1") -Force

$tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
$testRoot = [IO.Path]::GetFullPath((Join-Path $tempBase ("Win11OptRestoreTests_" + [guid]::NewGuid().ToString("N"))))
if (-not $testRoot.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Resolved test directory is outside the system temporary directory"
}
[IO.Directory]::CreateDirectory($testRoot) | Out-Null

try {
    $atomic = Join-Path $testRoot "atomic.json"
    Write-AtomicJsonFile -Path $atomic -Value @([PSCustomObject]@{ Version = 1 })
    $locked = [IO.File]::Open($atomic, 'Open', 'Read', 'Read')
    try {
        $refused = try { Write-AtomicJsonFile -Path $atomic -Value @{Version=2}; $false } catch { $true }
        if (!$refused -or [IO.File]::ReadAllText($atomic) -notmatch '^\[\s*\{[\s\S]*"Version":\s*1') {
            throw "Failed replacement must retain the previous valid journal, including single-element arrays"
        }
    } finally { $locked.Dispose() }
    Write-AtomicJsonFile -Path $atomic -Value @{ Version = 3 }
    Assert-Equal (([IO.File]::ReadAllText($atomic) | ConvertFrom-Json).Version) 3 "Replacement should succeed after unlock"
    Assert-Equal @(Get-ChildItem $testRoot -Filter "*.tmp").Count 0 "Atomic writes must not leak temporary files"
    $guardPath = Join-Path $testRoot "baseline.json"
    $policy = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
    $key = "DeferQualityUpdatesPeriodInDays"
    $before = @{ "RegistryValue|$policy|$key" = @{ Type = "DWord"; Value = 7 } }
    Initialize-OptimizationChangeTracker -JournalPath $guardPath -Baseline $before | Out-Null
    $unexpected = try { Add-RegistryChangeRecord -Path $policy -Name $key -OriginalValue 30 -NewValue 0 -OriginalExists $true -Metadata @{OriginalType="DWord"} } catch { $_.Exception.Message }
    Assert-Match $unexpected "state changed" "A change from 7 to 30 during backup must not be silently overwritten"
    Assert-Equal (Read-OptimizationChangeManifest $guardPath).ChangeCount 0 "A rejected stale value must not be journaled"
    $id = Add-RegistryChangeRecord -Path $policy -Name $key -OriginalValue 7 -NewValue 0 -OriginalExists $true -Metadata @{OriginalType="DWord"}
    if (!$id) { throw 'Unchanged baseline did not reach the normal journal' }
    $exportedServices = Join-Path $testRoot "export_services.json"
    Export-ServiceChanges $exportedServices | Out-Null
    Export-ServiceChanges $exportedServices | Out-Null
    Assert-Equal (Read-OptimizationChangeManifest $exportedServices).ChangeCount 0 "Atomic service-only export must exclude registry entries"

    $operationsPath = Join-Path $testRoot "operations.json"
    $operations = @(
        (New-TestRecord -Id "op-older" -Sequence 1 -Status "Applied"),
        (New-TestRecord -Id "op-fail" -Sequence 2 -Status "Applied"),
        (New-TestRecord -Id "op-newer-success" -Sequence 3 -Status "Applied"),
        (New-TestRecord -Id "op-already-restored" -Sequence 4 -Status "Restored")
    )
    Write-TestManifest -Path $operationsPath -Manifest (New-TestManifest -Operations $operations)

    $firstAttempts = [System.Collections.ArrayList]::new()
    $firstAction = {
        param($record)
        $firstAttempts.Add([string]$record.Id) | Out-Null
        if ([string]$record.Id -eq "op-fail") { throw "simulated restore failure" }
    }.GetNewClosure()
    $firstResult = Invoke-TrackedRestoreRecords -ChangesJsonPath $operationsPath -Collection Operation -RestoreAction $firstAction
    Assert-Equal $firstResult.Success $false "A failed record must make the restore result unsuccessful"
    Assert-Equal $firstResult.RestoredCount 1 "Exactly one operation should be restored and journaled"
    Assert-Equal $firstResult.Errors.Count 1 "Exactly one operation error should be returned"
    Assert-Equal (($firstAttempts.ToArray()) -join ",") "op-newer-success,op-fail" "Restore must stop at the first failure to preserve reverse sequence order"

    $afterFirst = Read-OptimizationChangeManifest -Path $operationsPath
    Assert-Equal (Get-RecordStatus $afterFirst "Operations" "op-newer-success") "Restored" "Successful operations must be persisted as Restored"
    Assert-Equal (Get-RecordStatus $afterFirst "Operations" "op-fail") "Applied" "Failed operations must remain Applied"
    Assert-Equal (Get-RecordStatus $afterFirst "Operations" "op-older") "Applied" "Older operations must remain Applied after a newer restore fails"
    Assert-Equal (Get-RecordStatus $afterFirst "Operations" "op-already-restored") "Restored" "Previously restored operations must remain Restored"

    $manifestGuardError = ""
    try { Set-OptimizationManifestStatus -Path $operationsPath -Status Restored } catch { $manifestGuardError = $_.Exception.Message }
    Assert-Match $manifestGuardError "still require restore" "A manifest with retryable records must not be marked Restored"

    $retryAttempts = [System.Collections.ArrayList]::new()
    $retryAction = { param($record) $retryAttempts.Add([string]$record.Id) | Out-Null }.GetNewClosure()
    $retryResult = Invoke-TrackedRestoreRecords -ChangesJsonPath $operationsPath -Collection Operation -RestoreAction $retryAction
    Assert-Equal $retryResult.Success $true "The retry should succeed"
    Assert-Equal $retryResult.RestoredCount 2 "The retry should restore the prior failure and then continue with older records"
    Assert-Equal (($retryAttempts.ToArray()) -join ",") "op-fail,op-older" "The retry must resume in reverse order without replaying restored operations"
    Set-OptimizationManifestStatus -Path $operationsPath -Status Restored
    Assert-Equal ([string](Read-OptimizationChangeManifest -Path $operationsPath).Status) "Restored" "The completed manifest should be marked Restored"

    $thirdAttempts = [System.Collections.ArrayList]::new()
    $thirdAction = { param($record) $thirdAttempts.Add([string]$record.Id) | Out-Null }.GetNewClosure()
    $thirdResult = Invoke-TrackedRestoreRecords -ChangesJsonPath $operationsPath -Collection Operation -RestoreAction $thirdAction
    Assert-Equal $thirdResult.RestoredCount 0 "A completed retry must be idempotent"
    Assert-Equal $thirdAttempts.Count 0 "No Restored operation may be replayed"

    $registryPath = Join-Path $testRoot "registry.json"
    $registryRecord = New-TestRecord -Id "registry-success" -Sequence 1 -Kind "RegistryValue" -Target "test|value" -Status "Applied"
    Write-TestManifest -Path $registryPath -Manifest (New-TestManifest -RegistryChanges @($registryRecord))
    $null = Invoke-TrackedRestoreRecords -ChangesJsonPath $registryPath -Collection Registry -RestoreAction { param($record) }
    $registryAfter = Read-OptimizationChangeManifest -Path $registryPath
    Assert-Equal (Get-RecordStatus $registryAfter "RegistryChanges" "registry-success") "Restored" "RegistryChanges must persist Restored status"
    Assert-Equal (Get-RecordStatus $registryAfter "Changes" "registry-success") "Restored" "The legacy Changes alias must stay synchronized"

    $servicePath = Join-Path $testRoot "service.json"
    $serviceRecord = New-TestRecord -Id "service-success" -Sequence 1 -Kind "ServiceStartup" -Target "test-service" -Status "Applied"
    Write-TestManifest -Path $servicePath -Manifest (New-TestManifest -ServiceChanges @($serviceRecord))
    $null = Invoke-TrackedRestoreRecords -ChangesJsonPath $servicePath -Collection Service -RestoreAction { param($record) }
    $serviceAfter = Read-OptimizationChangeManifest -Path $servicePath
    Assert-Equal (Get-RecordStatus $serviceAfter "ServiceChanges" "service-success") "Restored" "ServiceChanges must persist Restored status"

    $globalPath = Join-Path $testRoot "global-order.json"
    Write-TestManifest -Path $globalPath -Manifest (New-TestManifest `
        -RegistryChanges @((New-TestRecord -Id "global-registry" -Sequence 3 -Kind "RegistryValue" -Status "Pending")) `
        -ServiceChanges @((New-TestRecord -Id "global-service" -Sequence 1 -Kind "ServiceStartup" -Status "Applied")) `
        -Operations @((New-TestRecord -Id "global-operation" -Sequence 2 -Kind "PowerSchemeCreated" -Status "Failed")))
    $globalAttempts = [System.Collections.ArrayList]::new()
    $globalResult = Invoke-OptimizationManifestRestore -ChangesJsonPath $globalPath `
        -RegistryRestoreAction { param($record) $globalAttempts.Add("registry") | Out-Null } `
        -ServiceRestoreAction {
            param($record)
            $duringService = Read-OptimizationChangeManifest -Path $globalPath
            $globalAttempts.Add("service:$((Get-RecordStatus $duringService 'RegistryChanges' 'global-registry')):$((Get-RecordStatus $duringService 'Operations' 'global-operation'))") | Out-Null
        }
    Assert-Equal $globalResult.Success $true "A mixed manifest should restore successfully"
    Assert-Equal $globalResult.RestoredCount 3 "Every mixed-state record should be restored"
    Assert-Equal (($globalAttempts.ToArray()) -join ",") "registry,service:Restored:Restored" "Mixed collections must restore in global reverse sequence order"
    $globalAfter = Read-OptimizationChangeManifest -Path $globalPath
    Assert-Equal ([string](Get-RecordProperty $globalAfter "RegistryChanges" "global-registry" "RestoredFromStatus")) "Pending" "Pending provenance must be persisted"
    Assert-Equal ([string](Get-RecordProperty $globalAfter "Operations" "global-operation" "RestoredFromStatus")) "Failed" "Failed provenance must be persisted"
    Assert-Equal ([string](Get-RecordProperty $globalAfter "ServiceChanges" "global-service" "RestoredFromStatus")) "Applied" "Applied provenance must be persisted"

    $globalFailurePath = Join-Path $testRoot "global-failure.json"
    Write-TestManifest -Path $globalFailurePath -Manifest (New-TestManifest `
        -RegistryChanges @((New-TestRecord -Id "failure-registry" -Sequence 3 -Kind "RegistryValue" -Status "Pending")) `
        -ServiceChanges @((New-TestRecord -Id "failure-service" -Sequence 2 -Kind "ServiceStartup" -Status "Failed")) `
        -Operations @((New-TestRecord -Id "failure-operation" -Sequence 1 -Kind "PowerSchemeCreated" -Status "Applied")))
    $globalFailureAttempts = [System.Collections.ArrayList]::new()
    $globalFailureResult = Invoke-OptimizationManifestRestore -ChangesJsonPath $globalFailurePath `
        -RegistryRestoreAction { param($record) $globalFailureAttempts.Add("registry") | Out-Null } `
        -ServiceRestoreAction { param($record) $globalFailureAttempts.Add("service") | Out-Null; throw "simulated mixed restore failure" }
    Assert-Equal $globalFailureResult.Success $false "A cross-collection failure must fail the restore"
    Assert-Equal $globalFailureResult.RestoredCount 1 "Only newer cross-collection records may be restored before failure"
    Assert-Equal $globalFailureResult.DeferredCount 1 "Older cross-collection records must be deferred"
    Assert-Equal (($globalFailureAttempts.ToArray()) -join ",") "registry,service" "Restore must stop at the first cross-collection failure"
    $globalFailureAfter = Read-OptimizationChangeManifest -Path $globalFailurePath
    Assert-Equal (Get-RecordStatus $globalFailureAfter "RegistryChanges" "failure-registry") "Restored" "Newer records must remain journaled after a later failure"
    Assert-Equal (Get-RecordStatus $globalFailureAfter "ServiceChanges" "failure-service") "Failed" "The failed record must remain retryable"
    Assert-Equal (Get-RecordStatus $globalFailureAfter "Operations" "failure-operation") "Applied" "Older records must remain untouched after failure"
    $globalRetryAttempts = [System.Collections.ArrayList]::new()
    $globalRetryResult = Invoke-OptimizationManifestRestore -ChangesJsonPath $globalFailurePath `
        -RegistryRestoreAction { param($record) $globalRetryAttempts.Add("registry") | Out-Null } `
        -ServiceRestoreAction { param($record) $globalRetryAttempts.Add("service") | Out-Null }
    Assert-Equal $globalRetryResult.Success $true "A mixed restore should resume after the failing action succeeds"
    Assert-Equal $globalRetryResult.RestoredCount 2 "The retry should restore the failed record and all older records"
    Assert-Equal (($globalRetryAttempts.ToArray()) -join ",") "service" "The retry must not replay newer restored records"
    $globalRetryAfter = Read-OptimizationChangeManifest -Path $globalFailurePath
    Assert-Equal (Get-RecordStatus $globalRetryAfter "ServiceChanges" "failure-service") "Restored" "The failed cross-collection record must be journaled on retry"
    Assert-Equal (Get-RecordStatus $globalRetryAfter "Operations" "failure-operation") "Restored" "Older cross-collection records must resume on retry"

    $inconsistentManifest = New-TestManifest -Operations @((New-TestRecord -Id "legacy-applied" -Sequence 1 -Status "Applied"))
    $inconsistentManifest.Status = "Restored"
    $inconsistentState = Get-OptimizationManifestRestoreState -Manifest $inconsistentManifest
    Assert-Equal $inconsistentState.State "Inconsistent" "A Restored session with outstanding records must be identified as inconsistent"
    Assert-Equal $inconsistentState.UnrestoredCount 1 "The inconsistent state must report its outstanding record count"
    $completeManifest = New-TestManifest -Operations @((New-TestRecord -Id "fully-restored" -Sequence 1 -Status "Restored"))
    $completeManifest.Status = "Restored"
    Assert-Equal (Get-OptimizationManifestRestoreState -Manifest $completeManifest).State "Restored" "A fully restored manifest must remain terminal"

    $wrapperPath = Join-Path $testRoot "wrapper-failures.json"
    $invalidRegistry = New-TestRecord -Id "registry-failure" -Sequence 1 -Kind "RegistryValue" -Target "invalid-registry" -Status "Applied" -Metadata ([PSCustomObject]@{
        Path = "HKCU:\Software\Win11OptimizerRestoreRegression"
        Name = "TestValue"
        OriginalType = "DWord"
        OriginalKeyExists = $false
    })
    $invalidService = New-TestRecord -Id "service-failure" -Sequence 2 -Kind "ServiceStartup" -Target "NotAWin11OptimizerService" -Status "Applied" -Metadata ([PSCustomObject]@{ OriginalState = "Stopped" })
    Write-TestManifest -Path $wrapperPath -Manifest (New-TestManifest -RegistryChanges @($invalidRegistry) -ServiceChanges @($invalidService))
    $registryFailure = Restore-RegistryChanges -ChangesJsonPath $wrapperPath
    $serviceFailure = Restore-ServiceChanges -ChangesJsonPath $wrapperPath
    Assert-Match ([string]$registryFailure.Errors[0]) "not allowlisted" "Registry restore must execute inside its module scope"
    Assert-Match ([string]$serviceFailure.Errors[0]) "not allowlisted" "Service restore must execute inside its module scope"
    $wrapperAfter = Read-OptimizationChangeManifest -Path $wrapperPath
    Assert-Equal (Get-RecordStatus $wrapperAfter "RegistryChanges" "registry-failure") "Applied" "A failed registry restore must remain retryable"
    Assert-Equal (Get-RecordStatus $wrapperAfter "ServiceChanges" "service-failure") "Applied" "A failed service restore must remain retryable"

    $operationWrapperPath = Join-Path $testRoot "operation-wrapper-failure.json"
    $unsupportedOperation = New-TestRecord -Id "operation-failure" -Sequence 1 -Kind "UnsupportedSyntheticOperation" -Target "synthetic" -Status "Applied"
    Write-TestManifest -Path $operationWrapperPath -Manifest (New-TestManifest -Operations @($unsupportedOperation))
    $operationFailure = Restore-OptimizationStateChanges -ChangesJsonPath $operationWrapperPath
    Assert-Equal $operationFailure.Success $false "An unsupported tracked operation must fail"
    Assert-Match ([string]$operationFailure.Errors[0]) "Unsupported tracked operation kind" "The operation wrapper must report unsupported operation kinds"
    $operationWrapperAfter = Read-OptimizationChangeManifest -Path $operationWrapperPath
    Assert-Equal (Get-RecordStatus $operationWrapperAfter "Operations" "operation-failure") "Applied" "A failed operation restore must remain retryable"

    $duplicatePath = Join-Path $testRoot "duplicate-ids.json"
    Write-TestManifest -Path $duplicatePath -Manifest (New-TestManifest -Operations @(
        (New-TestRecord -Id "duplicate" -Sequence 1 -Status "Applied"),
        (New-TestRecord -Id "duplicate" -Sequence 2 -Status "Applied")
    ))
    $duplicateAttempts = [System.Collections.ArrayList]::new()
    $duplicateAction = { param($record) $duplicateAttempts.Add([string]$record.Id) | Out-Null }.GetNewClosure()
    $duplicateError = ""
    try { $null = Invoke-TrackedRestoreRecords -ChangesJsonPath $duplicatePath -Collection Operation -RestoreAction $duplicateAction } catch { $duplicateError = $_.Exception.Message }
    Assert-Match $duplicateError "duplicated" "Duplicate IDs must be rejected before restore starts"
    Assert-Equal $duplicateAttempts.Count 0 "Duplicate IDs must be rejected before any system action"

    $missingIdPath = Join-Path $testRoot "missing-id.json"
    $missingIdRecord = New-TestRecord -Id "placeholder" -Sequence 1 -Status "Applied"
    $missingIdRecord.Id = " "
    Write-TestManifest -Path $missingIdPath -Manifest (New-TestManifest -Operations @($missingIdRecord))
    $missingIdAttempts = [System.Collections.ArrayList]::new()
    $missingIdAction = { param($record) $missingIdAttempts.Add([string]$record.Target) | Out-Null }.GetNewClosure()
    $missingIdError = ""
    try { $null = Invoke-TrackedRestoreRecords -ChangesJsonPath $missingIdPath -Collection Operation -RestoreAction $missingIdAction } catch { $missingIdError = $_.Exception.Message }
    Assert-Match $missingIdError "no ID" "Missing IDs must be rejected before restore starts"
    Assert-Equal $missingIdAttempts.Count 0 "Missing IDs must be rejected before any system action"

    $unsupportedStatusPath = Join-Path $testRoot "unsupported-status.json"
    $unsupportedStatusRecord = New-TestRecord -Id "unsupported-status" -Sequence 1 -Status "Unexpected"
    Write-TestManifest -Path $unsupportedStatusPath -Manifest (New-TestManifest -Operations @($unsupportedStatusRecord))
    $unsupportedStatusAttempts = [System.Collections.ArrayList]::new()
    $unsupportedStatusAction = { param($record) $unsupportedStatusAttempts.Add([string]$record.Id) | Out-Null }.GetNewClosure()
    $unsupportedStatusError = ""
    try { $null = Invoke-TrackedRestoreRecords -ChangesJsonPath $unsupportedStatusPath -Collection Operation -RestoreAction $unsupportedStatusAction } catch { $unsupportedStatusError = $_.Exception.Message }
    Assert-Match $unsupportedStatusError "unsupported status" "Unsupported statuses must be rejected before restore starts"
    Assert-Equal $unsupportedStatusAttempts.Count 0 "Unsupported statuses must be rejected before any system action"

    $globalDuplicateIdPath = Join-Path $testRoot "global-duplicate-id.json"
    Write-TestManifest -Path $globalDuplicateIdPath -Manifest (New-TestManifest `
        -RegistryChanges @((New-TestRecord -Id "cross-duplicate" -Sequence 1 -Kind "RegistryValue" -Status "Applied")) `
        -ServiceChanges @((New-TestRecord -Id "cross-duplicate" -Sequence 2 -Kind "ServiceStartup" -Status "Applied")))
    $globalValidationAttempts = [System.Collections.ArrayList]::new()
    $globalDuplicateIdError = ""
    try {
        $null = Invoke-OptimizationManifestRestore -ChangesJsonPath $globalDuplicateIdPath `
            -RegistryRestoreAction { param($record) $globalValidationAttempts.Add("registry") | Out-Null } `
            -ServiceRestoreAction { param($record) $globalValidationAttempts.Add("service") | Out-Null }
    } catch { $globalDuplicateIdError = $_.Exception.Message }
    Assert-Match $globalDuplicateIdError "duplicated" "Duplicate IDs across collections must be rejected before restore starts"
    Assert-Equal $globalValidationAttempts.Count 0 "Duplicate cross-collection IDs must be rejected before any action"

    $globalDuplicateSequencePath = Join-Path $testRoot "global-duplicate-sequence.json"
    Write-TestManifest -Path $globalDuplicateSequencePath -Manifest (New-TestManifest `
        -RegistryChanges @((New-TestRecord -Id "sequence-registry" -Sequence 1 -Kind "RegistryValue" -Status "Applied")) `
        -ServiceChanges @((New-TestRecord -Id "sequence-service" -Sequence 1 -Kind "ServiceStartup" -Status "Applied")))
    $globalDuplicateSequenceError = ""
    try {
        $null = Invoke-OptimizationManifestRestore -ChangesJsonPath $globalDuplicateSequencePath `
            -RegistryRestoreAction { param($record) $globalValidationAttempts.Add("registry") | Out-Null } `
            -ServiceRestoreAction { param($record) $globalValidationAttempts.Add("service") | Out-Null }
    } catch { $globalDuplicateSequenceError = $_.Exception.Message }
    Assert-Match $globalDuplicateSequenceError "sequence 1 is duplicated" "Duplicate sequences across collections must be rejected before restore starts"
    Assert-Equal $globalValidationAttempts.Count 0 "Duplicate cross-collection sequences must be rejected before any action"

    $globalInvalidRecordPath = Join-Path $testRoot "global-invalid-record.json"
    $invalidGlobalRecord = New-TestRecord -Id "invalid-global" -Sequence 1 -Kind "ServiceStartup" -Status "Unexpected"
    Write-TestManifest -Path $globalInvalidRecordPath -Manifest (New-TestManifest -ServiceChanges @($invalidGlobalRecord))
    $globalInvalidRecordError = ""
    try {
        $null = Invoke-OptimizationManifestRestore -ChangesJsonPath $globalInvalidRecordPath `
            -RegistryRestoreAction { param($record) $globalValidationAttempts.Add("registry") | Out-Null } `
            -ServiceRestoreAction { param($record) $globalValidationAttempts.Add("service") | Out-Null }
    } catch { $globalInvalidRecordError = $_.Exception.Message }
    Assert-Match $globalInvalidRecordError "unsupported status" "Invalid global record statuses must be rejected before restore starts"
    Assert-Equal $globalValidationAttempts.Count 0 "Invalid global records must be rejected before any action"

    $journalFailurePath = Join-Path $testRoot "journal-failure.json"
    Write-TestManifest -Path $journalFailurePath -Manifest (New-TestManifest -Operations @(
        (New-TestRecord -Id "journal-second" -Sequence 1 -Status "Applied"),
        (New-TestRecord -Id "journal-first" -Sequence 2 -Status "Applied")
    ))
    $journalAttempts = [System.Collections.ArrayList]::new()
    $journalLockState = [PSCustomObject]@{ Handle = $null }
    $journalFailureAction = {
        param($record)
        $journalAttempts.Add([string]$record.Id) | Out-Null
        $journalLockState.Handle = [IO.File]::Open(
            $journalFailurePath,
            [IO.FileMode]::Open,
            [IO.FileAccess]::Read,
            [IO.FileShare]::ReadWrite
        )
    }.GetNewClosure()
    $journalFailureError = ""
    try {
        $null = Invoke-TrackedRestoreRecords -ChangesJsonPath $journalFailurePath -Collection Operation -RestoreAction $journalFailureAction
    } catch {
        $journalFailureError = $_.Exception.Message
    } finally {
        if ($null -ne $journalLockState.Handle) {
            $journalLockState.Handle.Dispose()
            $journalLockState.Handle = $null
        }
    }
    Assert-Match $journalFailureError "journal update failed" "A journal persistence failure must be reported"
    Assert-Equal (($journalAttempts.ToArray()) -join ",") "journal-first" "A journal persistence failure must stop remaining restore actions"
    $afterJournalFailure = Read-OptimizationChangeManifest -Path $journalFailurePath
    Assert-Equal (Get-RecordStatus $afterJournalFailure "Operations" "journal-first") "Applied" "A restored action must remain retryable when its journal update fails"
    Assert-Equal (Get-RecordStatus $afterJournalFailure "Operations" "journal-second") "Applied" "Remaining actions must stay retryable after a journal update fails"

    $journalRetryAttempts = [System.Collections.ArrayList]::new()
    $journalRetryAction = { param($record) $journalRetryAttempts.Add([string]$record.Id) | Out-Null }.GetNewClosure()
    $journalRetryResult = Invoke-TrackedRestoreRecords -ChangesJsonPath $journalFailurePath -Collection Operation -RestoreAction $journalRetryAction
    Assert-Equal $journalRetryResult.Success $true "A restore must be retryable after the journal lock is released"
    Assert-Equal $journalRetryResult.RestoredCount 2 "The retry must journal both outstanding actions"
    Assert-Equal (($journalRetryAttempts.ToArray()) -join ",") "journal-first,journal-second" "A journal failure retry must repeat the unjournaled action before older actions"
    $afterJournalRetry = Read-OptimizationChangeManifest -Path $journalFailurePath
    Assert-Equal (Get-RecordStatus $afterJournalRetry "Operations" "journal-first") "Restored" "The repeated action must be journaled after retry"
    Assert-Equal (Get-RecordStatus $afterJournalRetry "Operations" "journal-second") "Restored" "Older actions must resume after the repeated action is journaled"

    $pendingJournalPath = Join-Path $testRoot "pending-after-journal-failure.json"
    Initialize-OptimizationChangeTracker -JournalPath $pendingJournalPath | Out-Null
    $pendingChangeId = Register-OptimizationChange -Kind "PowerSchemeCreated" -Target "synthetic" -OriginalValue $null -NewValue $null -OriginalExists $true
    $pendingJournalHandle = [IO.File]::Open($pendingJournalPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    $pendingJournalError = ""
    try {
        Set-OptimizationChangeResult -Id $pendingChangeId -Status Applied
    } catch {
        $pendingJournalError = $_.Exception.Message
    } finally {
        $pendingJournalHandle.Dispose()
    }
    Assert-Match $pendingJournalError ".+" "An Applied journal write failure must be surfaced"
    $pendingAfterFailure = Read-OptimizationChangeManifest -Path $pendingJournalPath
    Assert-Equal (Get-RecordStatus $pendingAfterFailure "Operations" $pendingChangeId) "Pending" "The durable record must remain Pending when Applied cannot be persisted"
    $pendingRecoveryAttempts = [System.Collections.ArrayList]::new()
    $pendingRecovery = Invoke-TrackedRestoreRecords -ChangesJsonPath $pendingJournalPath -Collection Operation -RestoreAction {
        param($record)
        $pendingRecoveryAttempts.Add([string]$record.Id) | Out-Null
    }
    Assert-Equal $pendingRecovery.Success $true "A Pending record must remain recoverable after an Applied journal failure"
    Assert-Equal (($pendingRecoveryAttempts.ToArray()) -join ",") $pendingChangeId "Recovery must replay the unjournaled successful action"
    $pendingAfterRecovery = Read-OptimizationChangeManifest -Path $pendingJournalPath
    Assert-Equal ([string](Get-RecordProperty $pendingAfterRecovery "Operations" $pendingChangeId "RestoredFromStatus")) "Pending" "Pending recovery provenance must be persisted"

    $restorePointModule = Get-Module RestorePoint
    $limitedRestorePoint = & $restorePointModule {
        function Enable-ComputerRestore { throw "System Protection was changed" }
        function Get-ComputerRestorePoint { [CmdletBinding()] param() return @() }
        function Start-Sleep { [CmdletBinding()] param([int]$Milliseconds) }
        function Checkpoint-Computer {
            [CmdletBinding()]
            param([string]$Description, [string]$RestorePointType)
            Write-Warning "A new system restore point cannot be created because one was created within the past 1440 minutes."
        }
        New-OptimizationRestorePoint -Description "Win11Opt-RestorePointLimitTest"
    }
    Assert-Equal $limitedRestorePoint.Success $false "The Windows restore-point frequency limit must remain a warning result"
    Assert-Match $limitedRestorePoint.Message "last 24 hours" "The restore-point frequency warning must explain the 24-hour limit"
    $disabledPoint = & $restorePointModule {
        function Enable-ComputerRestore { throw "System Protection was changed" }
        function Get-ComputerRestorePoint { return @() }
        function Checkpoint-Computer { throw "System Protection disabled" }
        New-OptimizationRestorePoint
    }
    Assert-Equal $disabledPoint.Success $false "A disabled system drive cannot have a new checkpoint"
    Assert-Match $disabledPoint.Message "System Protection disabled.*$env:SystemDrive" "A disabled system drive must be reported without enabling it"

    $changeTrackingModule = Get-Module ChangeTracking
    & $changeTrackingModule {
        $state = @{ Bcd = "OptOut"; Fs = 2; Writes = 0 }
        function Invoke-CheckedNativeCommand {
            param($FilePath, $ArgumentList)
            if ($FilePath -eq "bcdedit.exe") {
                if ($ArgumentList[0] -eq "/enum") { return @{ Output = @("nx $($state.Bcd)") } }
                $state.Bcd = $ArgumentList[3]
            } elseif ($FilePath -eq "fsutil.exe") {
                if ($ArgumentList[1] -eq "query") { return @{ Output = @("disablelastaccess = $($state.Fs)") } }
                $state.Fs = [int]$ArgumentList[3]
            } else { throw "Unexpected native command" }
            $state.Writes++
        }
        $bcd = @{ Kind = "BcdElement"; Target = "nx"; Metadata = @{ Identifier = "{current}" }
            OriginalExists = $true; OriginalValue = "AlwaysOn"; NewValue = "OptIn" }
        $fs = @{ Kind = "FsutilBehavior"; Target = "disablelastaccess"; OriginalValue = 0; NewValue = 1 }
        foreach ($operation in $bcd, $fs) {
            $message = try { Invoke-OperationRestore $operation } catch { $_.Exception.Message }
            if ($message -notmatch "conflict" -or $state.Writes) { throw "Must preserve later changes to $($operation.Target)" }
        }
        $state.Bcd = "OptIn"
        $state.Fs = 1
        foreach ($operation in $bcd, $fs) { Invoke-OperationRestore $operation; Invoke-OperationRestore $operation }
        if ($state.Bcd -ne "AlwaysOn" -or $state.Fs -ne 0 -or $state.Writes -ne 2) { throw "Repeated native rollback must be idempotent" }
    }
    $pagefileState = @{ AutomaticManagedPagefile = $false; Settings = [System.Collections.ArrayList]::new() }
    $pagefileState.Settings.Add([PSCustomObject]@{ Name = "C:\pagefile.sys"; InitialSize = 1024; MaximumSize = 2048 }) | Out-Null
    $pagefileOperation = New-TestRecord -Id "pagefile-exact-restore" -Sequence 1 -Kind "PageFileConfiguration" -Status "Applied" -OriginalValue ([PSCustomObject]@{ AutomaticManagedPagefile = $false; Settings = @() })
    $pagefileOperation.NewValue = [PSCustomObject]@{ AutomaticManagedPagefile = $true; Settings = @() }
    $pagefileRemoveCalls = [System.Collections.ArrayList]::new()
    & $changeTrackingModule {
        param($State, $Operation, $RemoveCalls)
        function Get-CimInstance {
            [CmdletBinding()]
            param([Parameter(Position = 0)][string]$ClassName)
            switch ($ClassName) {
                "Win32_ComputerSystem" { return [PSCustomObject]@{ AutomaticManagedPagefile = $State.AutomaticManagedPagefile } }
                "Win32_PageFileSetting" { return @($State.Settings.ToArray()) }
                default { throw "Unexpected CIM class: $ClassName" }
            }
        }
        function Set-CimInstance {
            [CmdletBinding()]
            param(
                [Parameter(ValueFromPipeline = $true)]$InputObject,
                [hashtable]$Property
            )
            process {
                if ($Property.ContainsKey("AutomaticManagedPagefile")) { $State.AutomaticManagedPagefile = [bool]$Property.AutomaticManagedPagefile }
                if ($Property.ContainsKey("InitialSize")) {
                    $InputObject.InitialSize = [uint32]$Property.InitialSize
                    $InputObject.MaximumSize = [uint32]$Property.MaximumSize
                }
                return $InputObject
            }
        }
        function Remove-CimInstance {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline = $true)]$InputObject)
            process {
                $RemoveCalls.Add([string]$InputObject.Name) | Out-Null
                [void]$State.Settings.Remove($InputObject)
            }
        }
        function New-CimInstance {
            [CmdletBinding()]
            param([Parameter(Position = 0)][string]$ClassName, [hashtable]$Property)
            $newSetting = [PSCustomObject]@{ Name = [string]$Property.Name; InitialSize = [uint32]$Property.InitialSize; MaximumSize = [uint32]$Property.MaximumSize }
            $State.Settings.Add($newSetting) | Out-Null
            return $newSetting
        }
        $message = try { Invoke-OperationRestore -Operation $Operation } catch { $_.Exception.Message }
        if ($message -notmatch "conflict" -or $RemoveCalls.Count) { throw "A manual page file added after optimization must be retained" }
        $State.AutomaticManagedPagefile = $true
        try { Invoke-OperationRestore -Operation $Operation; Invoke-OperationRestore -Operation $Operation } finally {
            Remove-Item Function:\Get-CimInstance,Function:\Set-CimInstance,Function:\Remove-CimInstance,Function:\New-CimInstance -Force -ErrorAction SilentlyContinue
        }
    } $pagefileState $pagefileOperation $pagefileRemoveCalls
    Assert-Equal $pagefileState.Settings.Count 0 "Page file restore must remove settings that were not present in the original snapshot"
    Assert-Equal (($pagefileRemoveCalls.ToArray()) -join ",") "C:\pagefile.sys" "Page file restore must reconcile the current setting set"

    # Disabling automatic management can stop between switching modes and removing the last file.
    & $changeTrackingModule {
        $saved = @(
            [pscustomobject]@{ Name='C:\pagefile.sys'; InitialSize=1024; MaximumSize=2048 },
            [pscustomobject]@{ Name='D:\pagefile.sys'; InitialSize=2048; MaximumSize=4096 }
        )
        $machine = @{ Auto=$false; Files=@($saved[1].PSObject.Copy()); Writes=0 }
        function Get-CimInstance {
            param($Class)
            if ($Class -eq 'Win32_ComputerSystem') { return @{ AutomaticManagedPagefile=$machine.Auto } }
            return $machine.Files
        }
        function Set-CimInstance {
            param($Property)
            if ($Property.AutomaticManagedPagefile -ne $true) { throw 'Unexpected page file edit' }
            $machine.Auto = $true
            $machine.Writes++
        }
        function Remove-CimInstance { throw 'Unexpected page file removal' }
        function New-CimInstance { throw 'Unexpected page file creation' }
        foreach ($status in 'Applied','Pending','Failed') {
            $machine.Auto = $false
            $op = [pscustomobject]@{Kind='PageFileConfiguration'; Status=$status; NewValue='disabled'
                OriginalValue=@{AutomaticManagedPagefile=$true; Settings=$saved} }
            $before = $machine.Writes
            if ($status -ne 'Applied') { $machine.Files[0].MaximumSize++ }
            $conflict = try { Invoke-OperationRestore $op } catch { $_.Exception.Message }
            if ($conflict -notmatch 'conflict' -or $machine.Writes -ne $before) { throw 'Later page file changes must be preserved' }
            if ($status -eq 'Applied') { continue }
            $machine.Files[0].MaximumSize--
            Invoke-OperationRestore $op
            Invoke-OperationRestore $op
            if (!$machine.Auto -or $machine.Writes -ne ($before + 1)) { throw "Automatic management was not restored once for $status" }
        }
    }

    $resumePath = Join-Path $testRoot 'pagefile-restore.json'
    $pagefileOperation.OriginalValue.Settings = @(
        [pscustomobject]@{Name='C:\pagefile.sys'; InitialSize=1024; MaximumSize=2048},
        [pscustomobject]@{Name='D:\pagefile.sys'; InitialSize=2048; MaximumSize=4096}
    )
    $pagefileOperation.PSObject.Properties.Remove('RestoreStarted')
    Write-TestManifest $resumePath (New-TestManifest -Operations @($pagefileOperation))
    & $changeTrackingModule {
        param($Path)
        $machine = @{ Auto = $true; Files = [Collections.ArrayList]::new(); Creates = 0 }
        function Get-CimInstance {
            param($Class)
            if ($Class -eq 'Win32_ComputerSystem') { return @{ AutomaticManagedPagefile = $machine.Auto } }
            return $machine.Files.ToArray()
        }
        function Set-CimInstance {
            param($Property)
            if (!$Property.ContainsKey('AutomaticManagedPagefile')) { throw 'Repeated page file write' }
            $machine.Auto = $Property.AutomaticManagedPagefile
        }
        function Remove-CimInstance { throw 'Unexpected removal of existing file' }
        function New-CimInstance {
            param($Class, $Property)
            $machine.Creates++
            if ($machine.Creates -eq 2) { throw 'fixture interruption' }
            [void]$machine.Files.Add([pscustomobject]$Property)
        }
        $first = Invoke-OptimizationManifestRestore $Path {} {}
        if ($first.Success -or !$first.Errors[0].Contains('fixture interruption') -or !(Read-OptimizationChangeManifest $Path).Operations[0].RestoreStarted) { throw "Failed to checkpoint page file restore: $($first.Errors)" }
        $machine.Files[0].InitialSize++
        $conflict = Invoke-OptimizationManifestRestore $Path {} {}
        if ($conflict.Errors[0] -notmatch 'conflict' -or $machine.Creates -ne 2) { throw 'An edited page file must not be overwritten on retry' }
        $machine.Files[0].InitialSize--
        $retry = Invoke-OptimizationManifestRestore $Path {} {}
        if (!$retry.Success -or $machine.Creates -ne 3 -or $machine.Files.Count -ne 2) { throw "Retry must create only the missing file: $($retry.Errors)" }
    } $resumePath

    $originalPowerGuid = "381b4222-f694-41f0-9685-ff5bb260df2e"
    $createdPowerGuid = "11111111-2222-3333-4444-555555555555"

    $activeSchemeCalls = [System.Collections.ArrayList]::new()
    $activeSchemeOperation = New-TestRecord -Id "power-active" -Sequence 1 -Kind "PowerActiveScheme" -Status "Applied" -Target $createdPowerGuid -OriginalValue $originalPowerGuid
    $activeSchemeOperation.NewValue = $createdPowerGuid
    & $changeTrackingModule {
        param($Operation, $Calls)
        function Invoke-CheckedNativeCommand {
            param([string]$FilePath, [string[]]$ArgumentList)
            $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
            $output = if ($ArgumentList[0] -eq "/getactivescheme") {
                if ($Calls.Count -eq 1) { "Power Scheme GUID: $($Operation.NewValue)" } else { "Power Scheme GUID: $($Operation.OriginalValue)" }
            } else { @() }
            return [PSCustomObject]@{ Success = $true; ExitCode = 0; Output = $output; Command = $FilePath }
        }
        Invoke-OperationRestore -Operation $Operation
    } $activeSchemeOperation $activeSchemeCalls
    Assert-Equal (($activeSchemeCalls.ToArray()) -join ",") "powercfg.exe /getactivescheme,powercfg.exe /setactive $originalPowerGuid,powercfg.exe /getactivescheme" "Active power scheme restore must compare, set and verify the saved scheme"

    $deleteSchemeCalls = [System.Collections.ArrayList]::new()
    $deleteSchemeState = @{ ListCount = 0 }
    $deleteSchemeOperation = New-TestRecord -Id "power-created" -Sequence 2 -Kind "PowerSchemeCreated" -Status "Applied" -Target $createdPowerGuid -OriginalExists $false -OriginalValue $null
    $deleteSchemeOperation.Metadata = @{ CreatedFingerprint = "original" }
    & $changeTrackingModule {
        param($Operation, $Fallback)
        $state = @{ Name = "User plan"; Battery = 9; Deletes = 0 }
        function Invoke-CheckedNativeCommand {
            param($FilePath,$ArgumentList)
            switch ($ArgumentList[0]) {
                '/list' { return @{ Output = @($Operation.Target) } }
                '/getactivescheme' { return @{ Output = @($Fallback) } }
                '/qh' { return @{ Output = @("$($Operation.Target) ($($state.Name))","AC: 0x00000001",("DC: 0x{0:x8}" -f $state.Battery)) } }
                default { $state.Deletes++; throw 'Unexpected powercfg write' }
            }
        }
        $Operation.Metadata.CreatedFingerprint = Get-OptimizerSchemeFingerprint $Operation.Target
        $state.Name = 'Renamed'
        $renamed = try { Invoke-OperationRestore $Operation } catch { $_.Exception.Message }
        $state.Name = 'User plan'
        $state.Battery++
        $edited = try { Invoke-OperationRestore $Operation } catch { $_.Exception.Message }
        $Operation.Metadata.CreatedFingerprint = $null
        $legacy = try { Invoke-OperationRestore $Operation } catch { $_.Exception.Message }
        if ($renamed -notmatch 'conflict' -or $edited -notmatch 'conflict' -or $legacy -notmatch 'conflict' -or $state.Deletes) {
            throw "Customized and unverified schemes must never be deleted"
        }
        $Operation.Metadata.CreatedFingerprint = 'original'
    } $deleteSchemeOperation $originalPowerGuid
    & $changeTrackingModule {
        param($Operation, $Calls, $State, $FallbackGuid)
        function Get-OptimizerSchemeFingerprint { return "original" }
        function Invoke-CheckedNativeCommand {
            param([string]$FilePath, [string[]]$ArgumentList)
            $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
            $output = switch ($ArgumentList[0]) {
                "/list" {
                    $State.ListCount++
                    if ($State.ListCount -eq 1) { @("Power Scheme GUID: $($Operation.Target)") } else { @("Power Scheme GUID: $FallbackGuid") }
                }
                "/getactivescheme" { @("Power Scheme GUID: $FallbackGuid") }
                default { @() }
            }
            return [PSCustomObject]@{ Success = $true; ExitCode = 0; Output = $output; Command = $FilePath }
        }
        Invoke-OperationRestore -Operation $Operation
    } $deleteSchemeOperation $deleteSchemeCalls $deleteSchemeState $originalPowerGuid
    Assert-Equal (($deleteSchemeCalls.ToArray()) -join ",") "powercfg.exe /list,powercfg.exe /getactivescheme,powercfg.exe /delete $createdPowerGuid,powercfg.exe /list" "Created power scheme restore must verify, delete, and verify again"

    $activeCreatedCalls = [System.Collections.ArrayList]::new()
    $activeCreatedOperation = New-TestRecord -Id "power-created-active" -Sequence 3 -Kind "PowerSchemeCreated" -Status "Applied" -Target $createdPowerGuid -OriginalExists $false -OriginalValue $null
    $activeCreatedError = ""
    try {
        & $changeTrackingModule {
            param($Operation, $Calls)
            function Invoke-CheckedNativeCommand {
                param([string]$FilePath, [string[]]$ArgumentList)
                $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
                return [PSCustomObject]@{ Success = $true; ExitCode = 0; Output = @("Power Scheme GUID: $($Operation.Target)"); Command = $FilePath }
            }
            Invoke-OperationRestore -Operation $Operation
        } $activeCreatedOperation $activeCreatedCalls
    } catch {
        $activeCreatedError = $_.Exception.Message
    }
    Assert-Match $activeCreatedError "Cannot delete the optimizer power scheme while it is active" "An active optimizer power scheme must not be deleted"
    Assert-Equal (($activeCreatedCalls.ToArray()) -join ",") "powercfg.exe /list,powercfg.exe /getactivescheme" "Active created scheme refusal must stop before delete"
    Assert-Equal $activeCreatedOperation.Status "Applied" "A refused power scheme deletion must remain retryable"

    $serviceModule = Get-Module Service
    $automaticWithoutDelay = & $serviceModule {
        function Get-ItemProperty {
            [CmdletBinding()]
            param([string]$Path, [string]$Name)
            return $null
        }
        try {
            Get-ServiceStartupMode -Service ([PSCustomObject]@{ Name = "SysMain"; StartType = "Automatic" })
        } finally {
            Remove-Item Function:\Get-ItemProperty -Force -ErrorAction SilentlyContinue
        }
    }
    Assert-Equal $automaticWithoutDelay "Automatic" "A missing DelayedAutoStart value must mean ordinary automatic startup"

    $serviceStartupCalls = [System.Collections.ArrayList]::new()
    $serviceStartupCases = [ordered]@{
        AutomaticDelayedStart = "delayed-auto"
        Automatic = "auto"
        Manual = "demand"
        Disabled = "disabled"
    }
    & $serviceModule {
        param($Cases, $Calls)
        function Invoke-CheckedNativeCommand {
            param([string]$FilePath, [string[]]$ArgumentList)
            $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
            return [PSCustomObject]@{ Success = $true; ExitCode = 0; Output = @(); Command = $FilePath }
        }
        function Get-ItemProperty { return [PSCustomObject]@{ Group = "" } }
        function Set-Service { throw "Set-Service must not apply service startup modes" }
        function New-ItemProperty { throw "Registry writes must not apply delayed service startup" }
        try {
            foreach ($case in $Cases.GetEnumerator()) {
                Set-ServiceStartupMode -ServiceName "SysMain" -StartupType $case.Key
            }
        } finally {
            Remove-Item Function:\Invoke-CheckedNativeCommand -Force -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-ItemProperty -Force -ErrorAction SilentlyContinue
            Remove-Item Function:\Set-Service -Force -ErrorAction SilentlyContinue
            Remove-Item Function:\New-ItemProperty -Force -ErrorAction SilentlyContinue
        }
    } $serviceStartupCases $serviceStartupCalls
    Assert-Equal (($serviceStartupCalls.ToArray()) -join ",") "sc.exe config SysMain start= delayed-auto,sc.exe config SysMain start= auto,sc.exe config SysMain start= demand,sc.exe config SysMain start= disabled" "Every service startup mode must use the corresponding SCM configuration value"

    $groupedServiceCalls = [System.Collections.ArrayList]::new()
    $groupedServiceError = & $serviceModule {
        param($Calls)
        function Get-ItemProperty { return [PSCustomObject]@{ Group = "profsvc_group" } }
        function Invoke-CheckedNativeCommand {
            param([string]$FilePath, [string[]]$ArgumentList)
            $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
        }
        try {
            Set-ServiceStartupMode -ServiceName "SysMain" -StartupType "AutomaticDelayedStart"
            return ""
        } catch {
            return $_.Exception.Message
        } finally {
            Remove-Item Function:\Get-ItemProperty -Force -ErrorAction SilentlyContinue
            Remove-Item Function:\Invoke-CheckedNativeCommand -Force -ErrorAction SilentlyContinue
        }
    } $groupedServiceCalls
    Assert-Match $groupedServiceError "profsvc_group" "A service in a load-order group must reject delayed automatic startup with the group name"
    Assert-Equal $groupedServiceCalls.Count 0 "A blocked delayed startup target must not invoke sc.exe"

    $emptyRegistryFile = Join-Path $testRoot "empty.reg"
    [IO.File]::WriteAllText($emptyRegistryFile, "Windows Registry Editor Version 5.00`r`n`r`n", (New-Object Text.UnicodeEncoding($false, $true)))
    $nativeResult = Invoke-CheckedNativeCommand -FilePath "reg.exe" -ArgumentList @("import", $emptyRegistryFile)
    Assert-Equal $nativeResult.Success $true "Successful native commands that write to stderr must not become terminating PowerShell errors"
    Assert-Equal $nativeResult.ExitCode 0 "The native command exit code must remain authoritative"

    $catalogRoot = Join-Path $testRoot "restore_catalog"
    [void][IO.Directory]::CreateDirectory($catalogRoot)
    $earlierCatalogFile = Join-Path $catalogRoot "changes_20260101_010101.json"
    $latestCatalogFile = Join-Path $catalogRoot "changes_20260102_010101.json"
    $earlierCatalogEntry = New-TestManifest -Operations @((New-TestRecord -Id "earlier" -Sequence 1 -Kind "PowerSchemeCreated" -Status "Applied"))
    $earlierCatalogEntry.CreatedAt = "2026-01-01T01:01:01Z"
    Write-TestManifest -Path $earlierCatalogFile -Manifest $earlierCatalogEntry
    $discoveryFunction = [scriptblock]::Create($restoreSource).Ast.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq "Get-LatestChangeManifestPath"
    }, $true)
    . ([scriptblock]::Create($discoveryFunction.Extent.Text))
    $outputDirectory = $catalogRoot
    [IO.File]::WriteAllText((Join-Path $catalogRoot "changes_unofficial.json"), "invalid")
    Assert-Equal (Get-LatestChangeManifestPath) $earlierCatalogFile "Names outside the optimizer journal pattern are unrelated to replay order"
    $foreign = New-TestManifest -RegistryChanges @((New-TestRecord -Id "other" -Sequence 1 -Kind "RegistryValue" -Status "Applied" -Metadata @{ Path = "HKCU:\Software\Example" }))
    $foreign.UserSid = "S-1-5-21-1234-5678-9876-4321"
    Write-TestManifest -Path $latestCatalogFile -Manifest $foreign
    Assert-Equal (Get-LatestChangeManifestPath) $earlierCatalogFile "Automatic rollback must skip other Windows accounts"
    $foreignError = try { Invoke-OptimizationManifestRestore $latestCatalogFile { throw "unsafe registry write" } { throw "unsafe service write" } } catch { $_.Exception.Message }
    Assert-Match $foreignError "ownership" "Explicit rollback must reject a foreign session before any mutation"
    $foreign.PSObject.Properties.Remove("UserSid")
    Write-TestManifest -Path $latestCatalogFile -Manifest $foreign
    Assert-Equal (Get-LatestChangeManifestPath) $earlierCatalogFile "Legacy HKCU journals must not run in an unknown profile"
    $foreign.RegistryChanges[0].Metadata.Path = "HKLM:\Software\Example"
    Assert-Equal (Test-OptimizationManifestOwner $foreign) $true "Machine-only v2 records remain usable"
    $foreign.SchemaVersion = 3
    Write-TestManifest $latestCatalogFile $foreign
    $missingOwner = try { Get-LatestChangeManifestPath } catch { $_.Exception.Message }
    Assert-Match $missingOwner "Missing Windows account SID" "A broken modern session must not silently select an older one"
    $foreign | Add-Member -NotePropertyName UserSid -NotePropertyValue "invalid"
    Write-TestManifest $latestCatalogFile $foreign
    $badOwner = try { Get-LatestChangeManifestPath } catch { $_.Exception.Message }
    Assert-Match $badOwner "Invalid Windows account SID" "Invalid modern ownership must block automatic replay"
    [IO.File]::WriteAllText($latestCatalogFile, "invalid")
    $discoveryError = try { Get-LatestChangeManifestPath } catch { $_.Exception.Message }
    Assert-Match $discoveryError 'Automatic restore stopped.*changes_20260102_010101\.json' "Corrupt newest journal must block automatic rollback of an older valid session"
    $latestCatalogEntry = New-TestManifest -Operations @(
        (New-TestRecord -Id "latest" -Sequence 1 -Kind "PowerSchemeCreated" -Status "Applied"),
        (New-TestRecord -Id "duplicate" -Sequence 1 -Kind "PowerSchemeCreated" -Status "Applied")
    )
    Write-TestManifest -Path $latestCatalogFile -Manifest $latestCatalogEntry
    $discoveryError = try { Get-LatestChangeManifestPath } catch { $_.Exception.Message }
    Assert-Match $discoveryError 'sequence 1 is duplicated' "Automatic discovery must reject malformed records before picking any session"
    Assert-Equal (Get-OptimizationManifestRestoreState -Manifest (Read-OptimizationChangeManifest -Path $earlierCatalogFile)).State "Restorable" "An explicit source can validate independently of a separate malformed session"

    $serviceModule = Get-Module Service
    & $serviceModule {
        $state = @{ Mode = "Disabled"; Status = "StartPending"; Calls = [System.Collections.ArrayList]::new(); FailStart = $false }
        function Get-SafeService { [PSCustomObject]@{ Name = "SysMain"; Status = $state.Status; DisplayName = "fixture" } }
        function Get-Service { [CmdletBinding()] param([string]$Name) Get-SafeService }
        function Get-ServiceStartupMode { param($Service) $state.Mode }
        function Add-ServiceChangeRecord { throw "Unrestorable service baseline was journaled" }
        function Set-ServiceStartupMode {
            param([string]$ServiceName, [string]$StartupType)
            [void]$state.Calls.Add($StartupType)
            $state.Mode = $StartupType
        }
        function Start-Service {
            [CmdletBinding()] param([string]$Name)
            [void]$state.Calls.Add("Start")
            if ($state.Mode -eq "Disabled" -or $state.FailStart) { throw "Fixture start failed" }
            $state.Status = "Running"
        }
        $apply = Set-ServiceStartup -ServiceName "SysMain" -StartupType "Manual"
        if ($apply.Success -or $state.Calls.Count -gt 0) { throw "A transitional service cannot be written or journaled" }
        $change = [PSCustomObject]@{ Target = "SysMain"; OriginalValue = "Disabled"; Metadata = [PSCustomObject]@{ OriginalState = "Running" } }
        $state.Status = "Stopped"
        $state.FailStart = $true
        $startError = try { Restore-ServiceChangeRecord -Change $change } catch { $_.Exception.Message }
        if ($startError -ne "Fixture start failed" -or $state.Mode -ne "Disabled" -or ($state.Calls -join ',') -ne "Manual,Start,Disabled") { throw "A failed start must leave the startup mode disabled and retryable" }
        $state.Calls.Clear()
        $state.FailStart = $false
        Restore-ServiceChangeRecord -Change $change
        if ($state.Status -ne "Running" -or $state.Mode -ne "Disabled" -or ($state.Calls -join ',') -ne "Manual,Start,Disabled") { throw "Restoring disabled-but-running must start before the final disable" }
        $state.Calls.Clear()
        $change.OriginalValue = "Manual"
        $change.Metadata.OriginalState = "StartPending"
        Restore-ServiceChangeRecord -Change $change -WarningAction SilentlyContinue
        if ($state.Status -ne "Running" -or $state.Mode -ne "Manual" -or ($state.Calls -join ',') -ne "Manual") { throw "A legacy transient-state record should recover its startup setting without changing the running service" }
        $state.Calls.Clear()
        $change = [PSCustomObject]@{ Target = "SysMain"; OriginalValue = "Automatic"; NewValue = "Disabled"; Metadata = @{ OriginalState = "Stopped" } }
        $conflict = try { Restore-ServiceChangeRecord $change } catch { $_.Exception.Message }
        if ($conflict -notmatch "conflict" -or $state.Calls.Count) { throw "Startup changes made after optimization must be preserved" }
        $state.Mode = "Disabled"
        Restore-ServiceChangeRecord $change
        Restore-ServiceChangeRecord $change
        if ($state.Status -ne "Running" -or ($state.Calls -join ',') -ne "Automatic") { throw "Startup rollback must not stop the running service or replay twice" }
    }

    $backupDirectory = Join-Path $testRoot "backup_service_array"
    [IO.Directory]::CreateDirectory($backupDirectory) | Out-Null
    $backupManifest = [PSCustomObject][ordered]@{
        SchemaVersion = 2
        Tool = "Win11Optimizer"
        Kind = "PreApplyBackup"
        BackupId = "backup_service_array"
        ServicesSnapshot = "services_snapshot.json"
        RegistryExports = @()
        PowerScheme = $null
    }
    Write-TestManifest -Path (Join-Path $backupDirectory "backup_manifest.json") -Manifest $backupManifest
    $serviceSnapshot = @(
        [PSCustomObject]@{ Name = "TestAutomatic"; StartMode = "Auto" },
        [PSCustomObject]@{ Name = "TestManual"; StartMode = "Manual" }
    )
    [IO.File]::WriteAllText(
        (Join-Path $backupDirectory "services_snapshot.json"),
        (ConvertTo-Json -InputObject $serviceSnapshot -Depth 4),
        (New-Object Text.UTF8Encoding($false))
    )
    $serviceCalls = [System.Collections.ArrayList]::new()
    $backupModule = Get-Module Backup
    $backupValidationErrors = & $backupModule {
        param($BackupPath, $Manifest)
        function Assert-TrustedBackupStorage { return $true }
        function Invoke-CheckedNativeCommand { throw "Backup reached a native mutation before validation" }
        function Set-Service { throw "Backup reached a service mutation before validation" }
        foreach ($status in @("Creating", "Failed", "Completed")) {
            $Manifest | Add-Member -NotePropertyName Status -NotePropertyValue $status -Force
            $Manifest.ServicesSnapshot = if ($status -eq "Completed") { "missing_services.json" } else { "services_snapshot.json" }
            [IO.File]::WriteAllText((Join-Path $BackupPath "backup_manifest.json"), ($Manifest | ConvertTo-Json -Depth 8))
            try { Restore-OptimizationBackup -BackupPath $BackupPath -SkipRegistry -SkipPower } catch { $_.Exception.Message }
        }
        $Manifest.PSObject.Properties.Remove("Status")
        $Manifest.ServicesSnapshot = $null
        [IO.File]::WriteAllText((Join-Path $BackupPath "backup_manifest.json"), ($Manifest | ConvertTo-Json -Depth 8))
        try { Restore-OptimizationBackup -BackupPath $BackupPath } catch { $_.Exception.Message }
    } $backupDirectory $backupManifest
    Assert-Match $backupValidationErrors[0] 'not completed \(Creating\)' "A partially written backup manifest must block recovery"
    Assert-Match $backupValidationErrors[1] 'not completed \(Failed\)' "A backup whose capture failed must block recovery"
    Assert-Match $backupValidationErrors[2] 'Missing or empty backup artifact' "Modern backups must preflight referenced files"
    Assert-Match $backupValidationErrors[3] 'no verified restorable artifacts' "Legacy manifests require actual recovery evidence"
    $backupManifest.ServicesSnapshot = "services_snapshot.json"
    Write-TestManifest -Path (Join-Path $backupDirectory "backup_manifest.json") -Manifest $backupManifest
    $backupResult = & $backupModule {
        param($BackupPath, $Calls)
        function Set-Service {
            [CmdletBinding()]
            param([string]$Name, [string]$StartupType)
            $Calls.Add("$Name`:$StartupType") | Out-Null
        }
        function Assert-TrustedBackupStorage { return $true }
        try {
            Restore-OptimizationBackup -BackupPath $BackupPath -SkipRegistry -SkipPower
        } finally {
            Remove-Item Function:\Set-Service,Function:\Assert-TrustedBackupStorage -Force -ErrorAction SilentlyContinue
        }
    } $backupDirectory $serviceCalls
    Assert-Equal $backupResult.Success $true "A JSON service array must restore as individual service records"
    Assert-Equal $backupResult.RestoredCount 2 "Every service record in the snapshot must be restored"
    Assert-Equal (($serviceCalls.ToArray()) -join ",") "TestAutomatic:Automatic,TestManual:Manual" "Service names and startup modes must not be collapsed into arrays"

    $unknownServiceDirectory = Join-Path $testRoot "backup_unknown_service"
    [IO.Directory]::CreateDirectory($unknownServiceDirectory) | Out-Null
    $unknownServiceManifest = [PSCustomObject][ordered]@{
        SchemaVersion = 2
        Tool = "Win11Optimizer"
        Kind = "PreApplyBackup"
        BackupId = "backup_unknown_service"
        ServicesSnapshot = "services_snapshot.json"
        RegistryExports = @()
        PowerScheme = $null
    }
    Write-TestManifest -Path (Join-Path $unknownServiceDirectory "backup_manifest.json") -Manifest $unknownServiceManifest
    [IO.File]::WriteAllText(
        (Join-Path $unknownServiceDirectory "services_snapshot.json"),
        (ConvertTo-Json -InputObject @([PSCustomObject]@{
            Name = "TestUnknown"
            StartMode = "Unknown"
            StartValue = 0
            DelayedAutoStartExists = $false
            DelayedAutoStart = $false
        }) -Depth 4),
        (New-Object System.Text.UTF8Encoding($false))
    )
    $unknownServiceCalls = [System.Collections.ArrayList]::new()
    $unknownServiceState = @{ Start = 0 }
    $unknownServiceResult = & $backupModule {
        param($BackupPath, $Calls, $State)
        function Invoke-CheckedNativeCommand {
            [CmdletBinding()]
            param([string]$FilePath, [string[]]$ArgumentList)
            $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
            if ($ArgumentList[0] -eq "config") { $State.Start = switch ($ArgumentList[3]) { "boot" { 0 } "system" { 1 } "auto" { 2 } "demand" { 3 } "disabled" { 4 } } }
            return [PSCustomObject]@{ Success = $true; ExitCode = 0; Output = @(); Command = $FilePath }
        }
        function Get-ItemProperty {
            [CmdletBinding()]
            param([string]$LiteralPath)
            return [PSCustomObject]@{ Start = $State.Start }
        }
        function Assert-TrustedBackupStorage { return $true }
        try { Restore-OptimizationBackup -BackupPath $BackupPath -SkipRegistry -SkipPower } finally {
            Remove-Item Function:\Invoke-CheckedNativeCommand,Function:\Get-ItemProperty,Function:\Assert-TrustedBackupStorage -Force -ErrorAction SilentlyContinue
        }
    } $unknownServiceDirectory $unknownServiceCalls $unknownServiceState
    Assert-Equal $unknownServiceResult.Success $true "A new backup must restore a raw startup value even when Win32_Service reports Unknown"
    Assert-Equal (($unknownServiceCalls.ToArray()) -join ",") "sc.exe config TestUnknown start= boot" "Unknown service startup restore must use the raw SCM startup value"

    $savedPowerGuid = "457ef5b1-1387-4af3-aa84-d828d1e596f3"
    $powerFile = Join-Path $backupDirectory "active_power_scheme.pow"
    [IO.File]::WriteAllBytes($powerFile, [byte[]]@(0))
    $backupManifest.ServicesSnapshot = $null
    $backupManifest.PowerScheme = [PSCustomObject]@{ ActiveGuid = $savedPowerGuid; File = "active_power_scheme.pow" }
    Write-TestManifest -Path (Join-Path $backupDirectory "backup_manifest.json") -Manifest $backupManifest
    $powerCalls = [System.Collections.ArrayList]::new()
    $powerResult = & $backupModule {
        param($BackupPath, $Calls, $SavedGuid)
        $state = @{ AC = 99 }
        function Invoke-CheckedNativeCommand {
            [CmdletBinding()]
            param([string]$FilePath, [string[]]$ArgumentList)
            $Calls.Add("$FilePath $($ArgumentList -join ' ')") | Out-Null
            $output = switch ($ArgumentList[0]) {
                "/list" { @("Power Scheme GUID: $SavedGuid") }
                "/getactivescheme" { @("Power Scheme GUID: $SavedGuid") }
                "/import" { $state.Temp = $ArgumentList[2] }
                "/qh" {
                    $ac = if ($ArgumentList[1] -eq $state.Temp) { 5 } else { $state.AC }
                    @("Scheme: $($ArgumentList[1])", "  Subgroup: 11111111-2222-3333-4444-555555555555",
                        "    Setting: 77777777-2222-3333-4444-555555555555", "      Range: 0x00000064",
                        ("    AC: 0x{0:x8}" -f $ac), "    DC: 0x00000003")
                }
                "/setacvalueindex" { $state.AC = [int]$ArgumentList[4] }
                "/delete" { if ($ArgumentList[1] -ne $state.Temp -or $state.Temp -eq $SavedGuid) { throw "Unsafe scheme deletion" } }
                default { @() }
            }
            return [PSCustomObject]@{ Success = $true; ExitCode = 0; Output = $output; Command = $FilePath }
        }
        function Assert-TrustedBackupStorage { return $true }
        try {
            Restore-OptimizationBackup -BackupPath $BackupPath -SkipRegistry -SkipServices
        } finally {
            Remove-Item Function:\Invoke-CheckedNativeCommand,Function:\Assert-TrustedBackupStorage -Force -ErrorAction SilentlyContinue
        }
    } $backupDirectory $powerCalls $savedPowerGuid
    Assert-Equal $powerResult.Success $true "An existing saved power scheme must be reactivated"
    Assert-Equal $powerResult.RestoredCount 1 "The saved power scheme must count as one restored item"
    Assert-Equal (($powerCalls | ForEach-Object { $_.Split(" ")[1] }) -join ",") "/list,/import,/qh,/qh,/setacvalueindex,/setactive,/getactivescheme,/qh,/delete" "Only changed indexes should be copied from the temporary plan, verified and cleaned up"

    Write-Output "Restore retry regression tests passed"
} finally {
    if (Test-Path -LiteralPath $testRoot) {
        $resolvedTestRoot = [IO.Path]::GetFullPath($testRoot)
        if (-not $resolvedTestRoot.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Refusing to remove a test directory outside the system temporary directory"
        }
        Remove-Item -LiteralPath $resolvedTestRoot -Recurse -Force
    }
}
