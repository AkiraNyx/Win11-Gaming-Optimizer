#Requires -Version 5.1

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts\modules\QuickOptimization.psm1') -Force

function Assert-That([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

$before = @{ UsesProcessorGroups = $false; CpuTotal = 100; CpuIdle = 10; MemoryTotal = 16GB; MemoryAvailable = 2GB }
$after = @{ UsesProcessorGroups = $false; CpuTotal = 200; CpuIdle = 25; MemoryTotal = 16GB; MemoryAvailable = 1GB }
$pressure = Get-QuickOptimizationPressure $before $after
Assert-That ($pressure.cpuPercent -eq 85 -and $pressure.cpuPressure -and $pressure.memoryPressure) 'High CPU and sustained low available memory should trigger independently'
$before.MemoryAvailable = 4GB
Assert-That (!(Get-QuickOptimizationPressure $before $after).memoryPressure) 'One brief low memory reading should not trigger scheduling'
$missingLoad = @{ UsesProcessorGroups = $false; CpuTotal = 0; CpuIdle = 0; MemoryTotal = 0 }
$unavailable = Get-QuickOptimizationPressure $missingLoad $missingLoad
Assert-That ($null -eq $unavailable.cpuPercent -and $null -eq $unavailable.availableMB -and !$unavailable.memoryPressure -and !$unavailable.cpuPressure) 'Missing readings should not be treated as pressure'
$partial = Get-QuickOptimizationPressure $missingLoad $after
Assert-That ($partial.availableMB -eq 1024 -and !$partial.memorySampleAvailable -and !$partial.memoryPressure) 'A displayable memory value is insufficient when the first memory sample failed'
Assert-That ($pressure.memorySampleAvailable -and $pressure.memoryPressure) 'The two valid memory samples must remain available to the worker'
$grouped = $after.Clone()
$grouped.UsesProcessorGroups = $true
$grouped.CpuPercent = 42
$groupPressure = Get-QuickOptimizationPressure $before $grouped
Assert-That ($groupPressure.cpuPercent -eq 42 -and !$groupPressure.cpuPressure) 'Multi-group pressure must use the combined sample even when the primary group is busy'
$grouped.CpuPercent = $null
Assert-That ($null -eq (Get-QuickOptimizationPressure $before $grouped).cpuPercent) 'A missing combined sample must not fall back to the primary group'

function New-ProcessSample([int]$Id, [string]$ImagePath, [int]$ParentId = 0, [string]$Protection, [double]$Cpu = 0.5, [long]$WorkingSet = 300MB, [int]$SessionId = 1) {
    @{
        Id = $Id; ParentId = $ParentId; Name = [IO.Path]::GetFileName($ImagePath); ImagePath = $ImagePath
        CreatedAt = 1000 + $Id; Cpu = $Cpu; WorkingSet = $WorkingSet; Protection = $Protection; SessionId = $SessionId
    }
}

$windowsRoot = [Environment]::GetFolderPath('Windows')
$newer = @(
    (New-ProcessSample 10 'D:\Apps\UnknownApp\NotInAList.exe' 17),
    (New-ProcessSample 11 'D:\Apps\Visible\Player.exe'),
    (New-ProcessSample 12 'D:\Apps\Visible\SeparateHelper.exe'),
    (New-ProcessSample 13 'D:\Other\WindowOwnedChild.exe' 11),
    (New-ProcessSample 14 'D:\Apps\Sound\AudioProcess.exe'),
    (New-ProcessSample 15 'D:\Apps\Sound\SoundHelper.exe'),
    (New-ProcessSample 16 'D:\Apps\OtherAccount\App.exe' -Protection 'other-user'),
    (New-ProcessSample 17 (Join-Path $windowsRoot 'explorer.exe')),
    (New-ProcessSample 18 'D:\Apps\Service\Daemon.exe' -Protection 'other-session' -SessionId 0),
    (New-ProcessSample 19 'D:\Cache\Clash Party\Mihomo.exe'),
    (New-ProcessSample 20 'D:\Other\ProxyChild.exe' 19),
    (New-ProcessSample 21 'D:\Optimizer\Win11 Optimizer.exe'),
    (New-ProcessSample 22 'D:\ToolHelpers\worker.exe' 21),
    (New-ProcessSample 23 'D:\Apps\NewProcess\Recycled.exe'),
    (New-ProcessSample 24 ''),
    (New-ProcessSample 25 'D:\Apps\LowLoad\Idle.exe' -Cpu 0.1 -WorkingSet 255MB),
    (New-ProcessSample 26 'D:\Apps\CpuOnly\CpuLoad.exe' -Cpu 0.35 -WorkingSet 100MB),
    (New-ProcessSample 27 'D:\Apps\MemoryOnly\MemoryLoad.exe' -Cpu 0.1 -WorkingSet 256MB),
    (New-ProcessSample 28 'D:\Apps\AnotherBackground\Extra.exe'),
    (New-ProcessSample 29 'C:\Program Files\WindowsApps\Microsoft.SecHealthUI_v1\SecurityUI.exe'),
    (New-ProcessSample 30 'D:\Apps\Service\UserCompanion.exe' 18),
    (New-ProcessSample 31 'D:\Apps\Security\ProtectedService.exe' -Protection 'protected-process'),
    (New-ProcessSample 32 'D:\Apps\Security\Helper.exe' 31),
    (New-ProcessSample 33 'C:\Program Files\McAfee\GenericTray.exe')
)
# Launch ordering for the child anchored at the visible Windows shell.
$newer[0].CreatedAt = 2000
$older = @($newer | ForEach-Object { $item = $_.Clone(); $item.Cpu = 0; if ($item.Id -eq 23) { $item.CreatedAt-- }; $item })
$protection = Get-QuickOptimizationProtection $newer @(11, 14, 17) @(21)
foreach ($id in @(11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 24, 29, 30, 31, 32, 33)) {
    Assert-That ($protection.ContainsKey($id)) "Process $id should be protected"
}
$plan = Get-QuickOptimizationPlan $older $newer $pressure 1 $protection
Assert-That (($plan.Entries.Process.Id -join ',') -eq '10,26,27,28') 'An arbitrary verified app should be eligible without a name allow-list, and the plan should have no three-process cap'
Assert-That ($plan.Entries[0].Cpu -and $plan.Entries[0].Memory -and $plan.Entries[1].Cpu -and !$plan.Entries[1].Memory -and !$plan.Entries[2].Cpu -and $plan.Entries[2].Memory) 'CPU and memory thresholds should select their actions independently'
Assert-That ($plan.Coverage.scanned -eq 24 -and $plan.Coverage.protected -eq 19 -and $plan.Coverage.eligible -eq 4) 'Coverage should distinguish protected, eligible, and inactive processes'

$activeHost = New-ProcessSample 51 (Join-Path $windowsRoot 'System32\WindowsPowerShell\v1.0\powershell.exe')
$buildChild = New-ProcessSample 52 'D:\Tools\Compiler.exe' 51
$activityGroup = Get-QuickOptimizationProtection @($activeHost, $buildChild) @(51) @()
Assert-That ($activityGroup[51] -eq 'system' -and $activityGroup[52] -eq 'active-app') 'An active protected host must still protect its own workload'

$gateDirectory = [IO.Path]::Combine([IO.Path]::GetTempPath(), 'win11opt-gate-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($gateDirectory)
try {
    $cancelled = Join-Path $gateDirectory 'cancelled'
    $apply = Join-Path $gateDirectory 'applied'
    $gate = [IO.File]::Open("$cancelled.gate", [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        Assert-That (!(Enter-QuickOptimizationGate $cancelled) -and ![IO.File]::Exists("$cancelled.active")) 'A cancellation claim must exclude an active marker even before the claim can be read'
    } finally { $gate.Dispose() }
    Assert-That (Enter-QuickOptimizationGate $apply) 'The first adjustment must be able to win an unclaimed gate'
    Assert-That ([IO.File]::ReadAllText("$apply.gate") -ceq 'apply' -and [IO.File]::ReadAllText("$apply.active") -ceq 'apply') 'The apply claim and active marker must be published before the first mutation'
    Assert-That (!(Enter-QuickOptimizationGate $apply)) 'A claimed gate may not be reused'
} finally {
    foreach ($filename in @('cancelled.gate', 'cancelled.active', 'cancelled.active.tmp', 'applied.gate', 'applied.active', 'applied.active.tmp')) {
        [IO.File]::Delete((Join-Path $gateDirectory $filename))
    }
    [IO.Directory]::Delete($gateDirectory)
}

Initialize-QuickOptimizationNative
$self = [Diagnostics.Process]::GetCurrentProcess()
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$sid = $identity.User.Value
$identity.Dispose()
$snapshot = @(Get-QuickOptimizationSnapshot -SessionId $self.SessionId -UserSid $sid)
$selfRow = $snapshot | Where-Object Id -eq $self.Id
Assert-That ($snapshot.Count -gt 10 -and $null -ne $selfRow -and !$selfRow.Protection -and $selfRow.CreatedAt -eq $self.StartTime.ToFileTimeUtc() -and $selfRow.WorkingSet -gt 0) 'Native process scan should find the test process with verifiable metadata and working set'
Assert-That (@($snapshot | Where-Object Protection -eq 'other-session').Count -gt 0) 'Native scan should count and protect processes outside the active session'
$target = [Win11Optimizer.QuickNative+Target]::Open($self.Id, $self.StartTime.ToFileTimeUtc(), $sid)
$threadId = $self.Threads[0].Id
$isClient = (Get-CimInstance Win32_OperatingSystem -Property ProductType).ProductType -eq 1
$children = [Collections.Generic.List[Diagnostics.Process]]::new()

function Get-NewChildSchedulingBaseline {
    $child = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList '-NoProfile','-Command','Start-Sleep -Seconds 15' -WindowStyle Hidden -PassThru
    $children.Add($child)
    $childTarget = [Win11Optimizer.QuickNative+Target]::Open($child.Id, $child.StartTime.ToFileTimeUtc(), $sid)
    Assert-That ($null -ne $childTarget) 'The isolated child process must be openable'
    try {
        return [pscustomobject]@{
            CpuSystemManaged = $childTarget.IsCpuSystemManaged()
            MemoryPriority = $childTarget.ReadThreadMemoryPriority($child.Threads[0].Id)
        }
    } finally { $childTarget.Dispose() }
}

try {
    Assert-That ($null -ne $target -and $target.Alive) 'The current test process must be openable by its exact identity'
    Assert-That ($null -eq [Win11Optimizer.QuickNative+Target]::Open($self.Id, ($self.StartTime.ToFileTimeUtc() - 1), $sid)) 'A stale process identity must be rejected'
    $originalMemory = $target.ReadThreadMemoryPriority($threadId)
    $originalCpuManaged = $target.IsCpuSystemManaged()
    if ($originalCpuManaged -or $originalMemory -eq 5) {
        $cancelledBeforeWrite = $false
        try {
            $target.Apply($true, [int[]]@($threadId), [Action]{ throw 'fixture denied before mutation' }, $null)
        } catch { $cancelledBeforeWrite = $_.Exception.Message -like '*fixture denied before mutation*' }
        Assert-That ($cancelledBeforeWrite -and $target.ReadThreadMemoryPriority($threadId) -eq $originalMemory -and $target.IsCpuSystemManaged() -eq $originalCpuManaged) 'Without an apply gate the native callback must reject before changing the test process'
        $journalRejected = $false
        try {
            $target.Apply($true, [int[]]@($threadId), [Action]{ }, [Action[int, long]]{ throw 'fixture could not preserve preimage' })
        } catch { $journalRejected = $_.Exception.Message -like '*fixture could not preserve preimage*' }
        Assert-That ($journalRejected -and $target.ReadThreadMemoryPriority($threadId) -eq $originalMemory -and $target.IsCpuSystemManaged() -eq $originalCpuManaged) 'Journal failure must prevent the native setter'
    }
    $baselineChild = Get-NewChildSchedulingBaseline
    $records = [Collections.Generic.List[object]]::new()
    $gateEvents = [Collections.Generic.List[object]]::new()
    $target.Apply($true, [int[]]@($threadId), [Action]{ $gateEvents.Add($true) }, [Action[int, long]]{
        param($recordedThread, $recordedCreation)
        Assert-That ($gateEvents.Count -eq ($records.Count + 1)) 'The gate must run before recording each setter'
        if ($recordedThread -eq 0) {
            Assert-That ($recordedCreation -eq 0 -and $target.IsCpuSystemManaged()) 'CPU must be journaled while it is still system-managed'
        } else {
            Assert-That ($recordedThread -eq $threadId -and $recordedCreation -gt 0 -and $target.ReadThreadMemoryPriority($threadId) -eq 5) 'Memory must be journaled with the original live thread identity and priority'
        }
        $records.Add([pscustomobject]@{ ThreadId = $recordedThread; ThreadCreation = $recordedCreation })
    })
    $expectedMemory = if ($target.MemoryApplied) { 4 } else { $originalMemory }
    $expectedCpuManaged = $originalCpuManaged -and !$target.CpuApplied
    Assert-That (!$target.CpuApplied -or $originalCpuManaged) 'CPU scheduling must preserve an existing policy'
    Assert-That (!$target.MemoryApplied -or $originalMemory -eq 5) 'Memory scheduling must preserve an existing policy'
    Assert-That ($target.ReadThreadMemoryPriority($threadId) -eq $expectedMemory -and $target.IsCpuSystemManaged() -eq $expectedCpuManaged) 'Each axis must reflect the applied adjustment or retain its original value'
    # The app supports Windows client. A Server runner may expose different native QoS defaults or capabilities.
    if ($isClient) {
        Assert-That ($originalMemory -eq 5 -and $originalCpuManaged -and $target.CpuApplied -and $target.MemoryApplied) 'Both native adjustments must succeed on Windows client with default scheduling'
    }
    $adjustedChild = Get-NewChildSchedulingBaseline
    Assert-That ($adjustedChild.CpuSystemManaged -eq $baselineChild.CpuSystemManaged -and $adjustedChild.MemoryPriority -eq $baselineChild.MemoryPriority) 'New children must not inherit the temporary adjustments'
    $processCreatedAt = $self.StartTime.ToFileTimeUtc()
    foreach ($record in $records) {
        Assert-That ([Win11Optimizer.QuickNative]::RecoverAdjustment($self.Id, ($processCreatedAt - 1), $sid, $record.ThreadId, $record.ThreadCreation)) 'A reused process identity must be skipped'
        if ($record.ThreadId -ne 0) {
            Assert-That ([Win11Optimizer.QuickNative]::RecoverAdjustment($self.Id, $processCreatedAt, $sid, $record.ThreadId, ($record.ThreadCreation - 1))) 'A reused thread identity must be skipped'
        }
    }
    Assert-That ($target.ReadThreadMemoryPriority($threadId) -eq $expectedMemory -and $target.IsCpuSystemManaged() -eq $expectedCpuManaged) 'Recovery must not change a target from a different lifetime'
    $otherSid = if ($sid -eq 'S-1-5-18') { 'S-1-5-19' } else { 'S-1-5-18' }
    Assert-That (![Win11Optimizer.QuickNative]::RecoverAdjustment($self.Id, $processCreatedAt, $otherSid, 0, 0)) 'Recovery must reject a different user SID'
    foreach ($record in $records) {
        Assert-That ([Win11Optimizer.QuickNative]::RecoverAdjustment($self.Id, $processCreatedAt, $sid, $record.ThreadId, $record.ThreadCreation)) 'Recovery must restore the exact recorded live target'
        Assert-That ([Win11Optimizer.QuickNative]::RecoverAdjustment($self.Id, $processCreatedAt, $sid, $record.ThreadId, $record.ThreadCreation)) 'Repeating recovery must be safe'
    }
    Assert-That ($target.ReadThreadMemoryPriority($threadId) -eq $originalMemory -and $target.IsCpuSystemManaged() -eq $originalCpuManaged) 'Crash recovery must restore both original values'
    Assert-That ($target.Restore()) 'Live cleanup must tolerate changes already recovered'

    $target.Apply($true, [int[]]@($threadId), $null, $null)
    Assert-That ($target.RestoreCpuAdjustment() -and $target.IsCpuSystemManaged() -eq $originalCpuManaged -and
        $target.ReadThreadMemoryPriority($threadId) -eq $expectedMemory) 'Restoring CPU must leave the memory adjustment in place'
    $target.Apply($true, [int[]]@(), $null, $null)
    Assert-That ($target.RestoreMemoryAdjustment() -and $target.ReadThreadMemoryPriority($threadId) -eq $originalMemory -and
        $target.IsCpuSystemManaged() -eq $expectedCpuManaged) 'Restoring memory must leave the CPU adjustment in place'
    Assert-That ($target.Restore()) 'Full cleanup must still succeed after separate restoration'
    Write-Output "Native scheduling verified (client=$isClient, CPU adjusted=$($target.CpuApplied), memory adjusted=$($target.MemoryApplied))"
} finally {
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill() }
        $child.Dispose()
    }
    if ($target) { [void]$target.Restore(); $target.Dispose() }
    $self.Dispose()
}

Write-Output 'Quick optimization regression tests passed'
