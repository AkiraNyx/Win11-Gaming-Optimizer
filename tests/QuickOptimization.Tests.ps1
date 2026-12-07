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
$launchProbe = Join-Path ([IO.Path]::GetTempPath()) ('win11opt-restoration-probe-' + [Guid]::NewGuid().ToString('N') + '.txt')
try {
    $probeCommand = "[IO.File]::WriteAllText('" + $launchProbe.Replace("'", "''") + "', 'completed')"
    $encodedProbe = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($probeCommand))
    $alreadyIndependent = [Win11Optimizer.QuickNative]::CanRestoreAfterOwnerExit()
    $launchDenied = $false
    try {
        [Win11Optimizer.QuickNative]::RunIndependentRestorationWorker($encodedProbe)
    } catch {
        $reason = $_.Exception.GetBaseException()
        if ($alreadyIndependent -or !(
            $reason.Message -eq 'Windows kept the restoration worker in a job.' -or
            ($reason -is [System.ComponentModel.Win32Exception] -and $reason.NativeErrorCode -eq 5)
        )) { throw }
        $launchDenied = $true
    }
    if ($launchDenied) {
        Assert-That (![IO.File]::Exists($launchProbe)) 'A restoration worker still subject to job policy must not execute'
        Write-Output 'Independent restoration worker was refused before executing the fixture.'
    } else {
        Assert-That ([IO.File]::Exists($launchProbe) -and [IO.File]::ReadAllText($launchProbe) -eq 'completed') 'The detached restoration worker must execute and finish before the launcher returns'
        Write-Output 'Independent restoration worker executed and finished the fixture.'
    }
} finally {
    if ([IO.File]::Exists($launchProbe)) { [IO.File]::Delete($launchProbe) }
}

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
            $target.Apply($true, [int[]]@($threadId), [Action]{ throw 'fixture denied before mutation' })
        } catch { $cancelledBeforeWrite = $_.Exception.Message -like '*fixture denied before mutation*' }
        Assert-That ($cancelledBeforeWrite -and $target.ReadThreadMemoryPriority($threadId) -eq $originalMemory -and $target.IsCpuSystemManaged() -eq $originalCpuManaged) 'Without an apply gate the native callback must reject before changing the test process'
    }
    $baselineChild = Get-NewChildSchedulingBaseline
    $target.Apply($true, [int[]]@($threadId))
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
    Assert-That ($target.Restore() -and $target.ReadThreadMemoryPriority($threadId) -eq $originalMemory -and $target.IsCpuSystemManaged() -eq $originalCpuManaged) 'Both original values must be restored'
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
