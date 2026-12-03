#Requires -Version 5.1
param([Parameter(Mandatory)][int]$OwnerProcessId, [string]$ReportPath)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$durationSeconds = 45
$startup = [Diagnostics.Stopwatch]::StartNew()
$result = [ordered]@{
    outcome = 'failed'
    cpuPercent = $null
    availableMB = $null
    cpuPressure = $false
    memoryPressure = $false
    adjustments = @()
    durationSeconds = 0
}
$targets = [System.Collections.Generic.List[object]]::new()
$owner = $null
$mutex = $null
$locked = $false
$reported = $false

function Write-QuickResult {
    $json = $result | ConvertTo-Json -Depth 4 -Compress
    if ($ReportPath) {
        [IO.File]::WriteAllText("$ReportPath.tmp", $json)
        [IO.File]::Move("$ReportPath.tmp", $ReportPath)
    } else { [Console]::Out.WriteLine($json) }
    $script:reported = $true
}

function Write-QuickDiagnostic([string]$Message) {
    try {
        if ($ReportPath) { [IO.File]::AppendAllText("$ReportPath.log", $Message + [Environment]::NewLine) }
        else { [Console]::Error.WriteLine($Message) }
    } catch [System.IO.IOException] { }
    catch [System.UnauthorizedAccessException] { }
}

function Get-QuickActiveProtection($Processes, $Windows, $Audio) {
    Get-QuickOptimizationProtection $Processes (@($Windows) + @($Audio)) @($OwnerProcessId, $PID)
}

try {
    $owner = [Diagnostics.Process]::GetProcessById($OwnerProcessId)
    [void]$owner.Handle
    $worker = [Diagnostics.Process]::GetCurrentProcess()
    try { $session = $worker.SessionId } finally { $worker.Dispose() }
    if ($session -eq 0 -or $owner.SessionId -ne $session) { throw 'An interactive Windows session is required' }
    $mutex = [Threading.Mutex]::new($false, 'Local\Win11Optimizer.QuickOptimization')
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) { throw 'A previous quick optimization is still active' }

    Import-Module -Name (Join-Path $PSScriptRoot 'modules\QuickOptimization.psm1') -Force
    Initialize-QuickOptimizationNative

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $userSid = $identity.User.Value } finally { $identity.Dispose() }

    $beforeProcesses = @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid)
    $beforeLoad = [Win11Optimizer.QuickNative]::SampleLoad()
    $sample = [Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Milliseconds 1200
    $afterLoad = [Win11Optimizer.QuickNative]::SampleLoad()
    $afterProcesses = @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid)
    $sample.Stop()
    $pressure = Get-QuickOptimizationPressure $beforeLoad $afterLoad
    foreach ($key in $pressure.Keys) { $result[$key] = $pressure[$key] }

    if ($null -eq $result.cpuPercent -and $null -eq $result.availableMB) {
        $result.outcome = 'sample-unavailable'
        return
    }
    $underPressure = $result.cpuPressure -or $result.memoryPressure
    $result.outcome = if ($underPressure) { 'sample-unavailable' } else { 'no-pressure' }
    try {
        Import-Module -Name (Join-Path $PSScriptRoot 'modules\QuickOptimizationAudio.psm1') -Force
        $audioOwners = Get-QuickOptimizationActiveAudioProcessIds
        $owners = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
        if ($null -eq $owners) { return }
    } catch {
        Write-QuickDiagnostic $_.Exception.Message
        return
    }
    $planResult = Get-QuickOptimizationPlan $beforeProcesses $afterProcesses $pressure $sample.Elapsed.TotalSeconds (Get-QuickActiveProtection $afterProcesses $owners $audioOwners)
    $result.coverage = $planResult.Coverage
    if (!$underPressure) { return }

    $result.outcome = 'no-eligible-process'
    $plan = @($planResult.Entries | Sort-Object -Property @{ Expression = 'CpuShare'; Descending = $true }, @{ Expression = { $_.Process.WorkingSet }; Descending = $true })
    if ($plan.Count -eq 0) { return }
    if (![Win11Optimizer.QuickNative]::CanRestoreAfterOwnerExit()) { throw 'An independent restore worker is unavailable' }

    $lease = [Diagnostics.Stopwatch]::StartNew()
    $lastForeground = 0
    $nextProtectionAt = 0
    $nextAudioAt = 1500
    foreach ($entry in $plan) {
        if ($owner.HasExited -or $startup.Elapsed.TotalSeconds -ge 15) { break }
        $process = $entry.Process
        $threads = @()
        if ($entry.Memory) { $threads = @(Get-ActiveMemoryThreads $process.Id $process.CreatedAt) }
        $foreground = [Win11Optimizer.QuickNative]::ForegroundWindowOwner()
        if ($foreground -eq 0) { break }
        if ($foreground -ne $lastForeground -or $lease.Elapsed.TotalMilliseconds -ge $nextProtectionAt) {
            if ($lease.Elapsed.TotalMilliseconds -ge $nextAudioAt) {
                $audioOwners = Get-QuickOptimizationActiveAudioProcessIds
                $nextAudioAt = $lease.Elapsed.TotalMilliseconds + 1500
            }
            $owners = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
            if ($null -eq $owners) { break }
            $protection = Get-QuickActiveProtection @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid) $owners $audioOwners
            $lastForeground = $foreground
            $nextProtectionAt = $lease.Elapsed.TotalMilliseconds + 500
        }
        if ($protection.ContainsKey($process.Id)) { continue }
        if ($owner.HasExited -or $startup.Elapsed.TotalSeconds -ge 15) { break }
        $target = [Win11Optimizer.QuickNative+Target]::Open($process.Id, $process.CreatedAt, $userSid)
        if (!$target) { continue }
        $targets.Add([pscustomobject]@{ Id = $process.Id; Target = $target })
        $target.Apply($entry.Cpu, [int[]]$threads)
        if ($target.CpuApplied -or $target.MemoryApplied) {
            $result.adjustments += [ordered]@{
                name = $process.Name; pid = $process.Id; cpu = $target.CpuApplied; memory = $target.MemoryApplied
            }
        } elseif (!$target.Restore()) {
            throw 'A priority change could not be verified or immediately restored'
        } else {
            $target.Dispose()
            $targets.RemoveAt($targets.Count - 1)
        }
    }
    if ($result.adjustments.Count -eq 0) { return }
    $result.outcome = 'applied'
    $result.durationSeconds = $durationSeconds
    Write-QuickResult

    $lastLoad = $afterLoad
    $nextLoadAt = $lease.Elapsed.TotalMilliseconds + 1500
    $reliefSamples = 0
    $lastWindows = $null
    while ($lease.Elapsed.TotalSeconds -lt $durationSeconds -and !$owner.HasExited) {
        Start-Sleep -Milliseconds 500
        $refreshProtection = $false
        if ($lease.Elapsed.TotalMilliseconds -ge $nextLoadAt) {
            $currentLoad = [Win11Optimizer.QuickNative]::SampleLoad()
            $currentPressure = Get-QuickOptimizationPressure $lastLoad $currentLoad
            $cpuSettled = !$pressure.cpuPressure -or ($null -ne $currentPressure.cpuPercent -and $currentPressure.cpuPercent -lt 65)
            $memoryReliefBytes = [math]::Min(4GB, $currentLoad.MemoryTotal * 0.15) + 384MB
            $memorySettled = !$pressure.memoryPressure -or ($currentLoad.MemoryTotal -gt 0 -and $currentLoad.MemoryAvailable -ge $memoryReliefBytes)
            $reliefSamples = if ($cpuSettled -and $memorySettled) { $reliefSamples + 1 } else { 0 }
            if ($reliefSamples -ge 2) { break }
            $audioOwners = Get-QuickOptimizationActiveAudioProcessIds
            $refreshProtection = $true
            $lastLoad = $currentLoad
            $nextLoadAt = $lease.Elapsed.TotalMilliseconds + 1500
        }
        $owners = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
        if ($null -eq $owners) { break }
        $windowKey = $owners -join ','
        if ($refreshProtection -or $windowKey -ne $lastWindows) {
            $protection = Get-QuickActiveProtection @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid) $owners $audioOwners
            $lastWindows = $windowKey
        }
        for ($i = $targets.Count - 1; $i -ge 0; $i--) {
            $entry = $targets[$i]
            if (!$entry.Target.Alive -or $protection.ContainsKey($entry.Id)) {
                if (!$entry.Target.Restore()) { continue }
                $entry.Target.Dispose()
                $targets.RemoveAt($i)
            }
        }
        if ($targets.Count -eq 0) { break }
    }
} catch {
    $result.outcome = 'failed'
    $result.adjustments = @()
    $result.durationSeconds = 0
    Write-QuickDiagnostic $_.Exception.Message
} finally {
    foreach ($entry in $targets) {
        try {
            if (!$entry.Target.Restore() -and !$entry.Target.Restore()) {
                Write-QuickDiagnostic "Unable to restore process priority for PID $($entry.Id)"
            }
        } catch {
            Write-QuickDiagnostic "Unable to restore process priority for PID $($entry.Id): $($_.Exception.Message)"
        } finally { $entry.Target.Dispose() }
    }
    if ($locked) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    $ownerExited = $owner -and $owner.HasExited
    if ($owner) { $owner.Dispose() }
    if ($ownerExited -and $ReportPath) {
        foreach ($file in @($ReportPath, "$ReportPath.tmp", "$ReportPath.log")) {
            Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue
        }
    } elseif (!$reported) { Write-QuickResult }
}
