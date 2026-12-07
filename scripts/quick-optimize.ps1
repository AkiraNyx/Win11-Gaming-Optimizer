#Requires -Version 5.1
param([Parameter(Mandatory)][int]$OwnerProcessId, [string]$ReportPath, [switch]$IndependentRetry)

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
$mutationAuthorized = $false
$delegated = $false

function Write-QuickReportFile([string]$Path, $Value) {
    [IO.File]::WriteAllText("$Path.tmp", ($Value | ConvertTo-Json -Depth 4 -Compress))
    [IO.File]::Move("$Path.tmp", $Path)
}

function Write-QuickResult {
    if ($ReportPath) { Write-QuickReportFile $ReportPath $result }
    else { [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 4 -Compress)) }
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

function Restore-QuickTarget([int]$Index) {
    $entry = $targets[$Index]
    try {
        if (!$entry.Target.Restore()) { return }
        $entry.Target.Dispose()
        $targets.RemoveAt($Index)
    } catch { $entry.RestoreError = $_.Exception.Message }
}

function Restore-QuickProtectedTargets([hashtable]$Protection) {
    for ($i = $targets.Count - 1; $i -ge 0; $i--) {
        $entry = $targets[$i]
        if (!$entry.Target.Alive -or $Protection.ContainsKey($entry.Id)) { $entry.RestoreRequired = $true }
        if ($entry.RestoreRequired) { Restore-QuickTarget $i }
    }
}

function Complete-QuickRestoration {
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while ($targets.Count -gt 0) {
        for ($i = $targets.Count - 1; $i -ge 0; $i--) { Restore-QuickTarget $i }
        $remainingTime = 1000 - $deadline.ElapsedMilliseconds
        if ($targets.Count -eq 0 -or $remainingTime -le 0) { break }
        Start-Sleep -Milliseconds ([math]::Min(100, $remainingTime))
    }
    if ($targets.Count -gt 0) {
        foreach ($entry in $targets) {
            $detail = if ($entry.RestoreError) { ' ' + $entry.RestoreError } else { '' }
            Write-QuickDiagnostic "Unable to restore process priority for PID $($entry.Id).$detail"
            $entry.Target.Dispose()
        }
    }
    if ($ReportPath -and $script:mutationAuthorized) {
        Write-QuickReportFile "$ReportPath.restore" ([ordered]@{
            outcome = if ($targets.Count -gt 0) { 'restore-failed' } else { 'restored' }
            remaining = @($targets | ForEach-Object { [ordered]@{ name = $_.Name; pid = $_.Id } })
        })
    }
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
    $beforeLoad = Get-QuickOptimizationLoad
    $sample = [Diagnostics.Stopwatch]::StartNew()
    Start-Sleep -Milliseconds 1200
    $afterLoad = Get-QuickOptimizationLoad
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
    if (![Win11Optimizer.QuickNative]::CanRestoreAfterOwnerExit()) {
        $result.reason = 'independent-worker-unavailable'
        if ($IndependentRetry -or !$ReportPath) { throw 'An independent restore worker is unavailable' }

        # The replacement must acquire the same session lock and cancellation gate itself.
        $mutex.ReleaseMutex()
        $locked = $false
        if ($owner.HasExited -or [IO.File]::Exists("$ReportPath.gate")) {
            throw 'Quick optimization was cancelled before starting the restoration worker'
        }
        $scriptPath = $PSCommandPath.Replace("'", "''")
        $resultPath = $ReportPath.Replace("'", "''")
        $invocation = "& '$scriptPath' -OwnerProcessId $OwnerProcessId -ReportPath '$resultPath' -IndependentRetry"
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($invocation))
        [Win11Optimizer.QuickNative]::RunIndependentRestorationWorker($encoded)
        if (!$owner.HasExited -and ![IO.File]::Exists($ReportPath)) {
            throw 'The independent restoration worker exited without a result'
        }
        $delegated = $true
        return
    }

    $beforeMutation = [Action]{
        if ($owner.HasExited -or $startup.Elapsed.TotalSeconds -ge 15) { throw 'Quick optimization startup ended before scheduling' }
        if (!$script:mutationAuthorized) {
            if ($ReportPath -and !(Enter-QuickOptimizationGate $ReportPath)) { throw 'Quick optimization was cancelled before scheduling' }
            $script:mutationAuthorized = $true
            if ($owner.HasExited -or $startup.Elapsed.TotalSeconds -ge 15) { throw 'Quick optimization startup ended before scheduling' }
        }
    }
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
        if ($foreground -eq 0) { throw 'The active Windows desktop is unavailable' }
        if ($foreground -ne $lastForeground -or $lease.Elapsed.TotalMilliseconds -ge $nextProtectionAt) {
            if ($lease.Elapsed.TotalMilliseconds -ge $nextAudioAt) {
                $audioOwners = Get-QuickOptimizationActiveAudioProcessIds
                $nextAudioAt = $lease.Elapsed.TotalMilliseconds + 1500
            }
            $owners = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
            if ($null -eq $owners) { throw 'Active windows could not be verified' }
            $protection = Get-QuickActiveProtection @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid) $owners $audioOwners
            Restore-QuickProtectedTargets $protection
            $lastForeground = $foreground
            $nextProtectionAt = $lease.Elapsed.TotalMilliseconds + 500
        }
        if ($protection.ContainsKey($process.Id)) { continue }
        if ($owner.HasExited -or $startup.Elapsed.TotalSeconds -ge 15) { break }
        $target = [Win11Optimizer.QuickNative+Target]::Open($process.Id, $process.CreatedAt, $userSid)
        if (!$target) { continue }
        $targets.Add([pscustomobject]@{ Id = $process.Id; Name = $process.Name; Target = $target; RestoreRequired = $false; RestoreError = $null })
        $target.Apply($entry.Cpu, [int[]]$threads, $beforeMutation)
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
    while ($targets.Count -gt 0 -and !$owner.HasExited) {
        $remainingLease = $durationSeconds * 1000 - $lease.ElapsedMilliseconds
        # Leave time to start restoring before the lease expires if a query stalls.
        if ($remainingLease -le 1000) { break }
        Start-Sleep -Milliseconds ([math]::Min(500, $remainingLease - 1000))
        if ($lease.ElapsedMilliseconds -ge ($durationSeconds * 1000 - 1000) -or $owner.HasExited) { break }
        $refreshProtection = $false
        if ($lease.Elapsed.TotalMilliseconds -ge $nextLoadAt) {
            $currentLoad = Get-QuickOptimizationLoad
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
        Restore-QuickProtectedTargets $protection
    }
} catch {
    $result.outcome = 'failed'
    $result.adjustments = @()
    $result.durationSeconds = 0
    if ($result.Contains('reason')) {
        Write-QuickDiagnostic ('An independent restore worker is unavailable: ' + $_.Exception.Message)
    } else { Write-QuickDiagnostic $_.Exception.Message }
} finally {
    try {
        Complete-QuickRestoration
    } finally {
        if ($locked) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
        $ownerExited = $owner -and $owner.HasExited
        if ($owner) { $owner.Dispose() }
        if ($delegated) {
            # The replacement owns the reports and any diagnostics needed after owner exit.
        } elseif ($ownerExited -and $ReportPath -and $targets.Count -eq 0) {
            foreach ($suffix in @('', '.tmp', '.log', '.gate', '.active', '.active.tmp', '.restore', '.restore.tmp')) {
                Remove-Item -LiteralPath "$ReportPath$suffix" -ErrorAction SilentlyContinue
            }
        } elseif (!$reported) { Write-QuickResult }
    }
}
