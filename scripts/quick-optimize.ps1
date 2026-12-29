#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Optimize')]
param(
    [Parameter(Mandatory, ParameterSetName='Optimize')][int]$OwnerProcessId,
    [Parameter(Mandatory, ParameterSetName='Optimize')][string]$ReportPath,
    [Parameter(Mandatory, ParameterSetName='Recovery')][switch]$RecoverOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$durationSeconds = 45
$reclaimLimit = 3
$idleCpuShare = 0.05
$idleTransferLimit = 1MB
$reclaimSettleMs = 250
$reclaimFollowUpMs = 1200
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
$memoryQuery = $null
$memoryRelieved = $false
$recoveryStatus = [ordered]@{ outcome = 'restore-failed'; remaining = @() }
$reportNamePattern = '^quick-optimization-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.json$'
$maximumJournalBytes = 1MB
$requestedReportPath = $ReportPath
$ReportPath = ''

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

function Get-QuickDataDirectory {
    if ([string]::IsNullOrEmpty($env:WIN11OPTIMIZER_DATA_DIR) -or ![IO.Path]::IsPathRooted($env:WIN11OPTIMIZER_DATA_DIR)) {
        throw 'Win11 Optimizer protected data directory is required'
    }
    $directory = [IO.DirectoryInfo]::new($env:WIN11OPTIMIZER_DATA_DIR)
    if (!$directory.Exists -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw 'Win11 Optimizer protected data directory could not be verified'
    }
    return $directory.FullName.TrimEnd('\')
}

function Write-QuickRecoveryJournal([string]$Path, [string]$UserSid, [int]$SessionId, [object[]]$Rows) {
    if ($Rows.Count -eq 0) {
        [IO.File]::Delete($Path)
        return
    }
    $json = [ordered]@{ schemaVersion = 1; userSid = $UserSid; sessionId = $SessionId; rows = $Rows } | ConvertTo-Json -Depth 4 -Compress
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($json)
    if ($bytes.Length -gt $maximumJournalBytes) { throw 'Quick optimization recovery journal exceeds its limit' }
    $temporary = "$Path.$([Guid]::NewGuid().ToString('N')).tmp"
    try {
        $stream = [IO.FileStream]::new($temporary, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write,
            [IO.FileShare]::None, 4096, [IO.FileOptions]::WriteThrough)
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally { $stream.Dispose() }

        # A setter may run only after its complete preimage is committed to the journal.
        if ([IO.File]::Exists($Path)) { [IO.File]::Replace($temporary, $Path, [NullString]::Value) }
        else { [IO.File]::Move($temporary, $Path) }
    } finally {
        if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) }
    }
}

function Read-QuickRecoveryJournal([IO.FileInfo]$File) {
    if (($File.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $File.Length -le 0 -or $File.Length -gt $maximumJournalBytes) {
        throw 'Invalid quick optimization recovery file'
    }
    $data = [IO.File]::ReadAllText($File.FullName, [Text.UTF8Encoding]::new($false, $true)) | ConvertFrom-Json -ErrorAction Stop
    if ($data -isnot [pscustomobject] -or $data.schemaVersion -isnot [int] -or $data.schemaVersion -ne 1 -or
        $data.userSid -isnot [string] -or $data.userSid -notmatch '^S-1-\d+(?:-\d+)+$' -or
        $data.sessionId -isnot [int] -or $data.sessionId -le 0 -or $data.rows -isnot [array] -or $data.rows.Count -eq 0) {
        throw 'Invalid quick optimization recovery journal'
    }
    return $data
}

function Assert-QuickRecoveryRow($Row) {
    $processCreated = [long]0
    $threadCreated = [long]0
    if ($Row -isnot [pscustomobject] -or $Row.pid -isnot [int] -or $Row.pid -le 0 -or
        $Row.tid -isnot [int] -or $Row.tid -lt 0 -or $Row.processCreatedAt -isnot [string] -or
        $Row.processCreatedAt -notmatch '^\d{1,19}$' -or ![long]::TryParse($Row.processCreatedAt, [ref]$processCreated) -or $processCreated -le 0 -or
        $Row.threadCreatedAt -isnot [string] -or $Row.threadCreatedAt -notmatch '^\d{1,19}$' -or
        ![long]::TryParse($Row.threadCreatedAt, [ref]$threadCreated) -or
        ($Row.tid -eq 0 -and $threadCreated -ne 0) -or ($Row.tid -ne 0 -and $threadCreated -le 0) -or
        $Row.name -isnot [string] -or [string]::IsNullOrWhiteSpace($Row.name)) {
        throw 'Invalid process or thread identity in quick optimization recovery journal'
    }
}

function Invoke-QuickRecovery([string]$Directory, [string]$UserSid, [int]$SessionId) {
    $found = $false
    $failed = $false
    $remaining = [Collections.Generic.List[object]]::new()
    $pending = @(Get-ChildItem -LiteralPath $Directory -Filter 'quick-optimization-*.json.recovery' -Force -File -ErrorAction Stop)
    foreach ($file in @($pending | Sort-Object LastWriteTimeUtc -Descending)) {
        if ($file.Name -notmatch ($reportNamePattern.TrimEnd('$') + '\.recovery$')) { continue }
        try {
            $data = Read-QuickRecoveryJournal $file
            if ($data.userSid -ne $UserSid -or $data.sessionId -ne $SessionId) { continue }
            $found = $true
            # Validate the complete input before attempting any native restoration from it.
            foreach ($row in $data.rows) { Assert-QuickRecoveryRow $row }
            $unrestored = [Collections.Generic.List[object]]::new()
            for ($i = $data.rows.Count - 1; $i -ge 0; $i--) {
                $row = $data.rows[$i]
                try {
                    if ([Win11Optimizer.QuickNative]::RecoverAdjustment($row.pid, [long]$row.processCreatedAt, $UserSid, $row.tid, [long]$row.threadCreatedAt)) { continue }
                    Write-QuickDiagnostic "Unable to verify restoration of PID $($row.pid)."
                } catch { Write-QuickDiagnostic "Unable to recover PID $($row.pid): $($_.Exception.Message)" }
                $unrestored.Add($row)
                $remaining.Add([ordered]@{ name = $row.name; pid = $row.pid })
            }
            Write-QuickRecoveryJournal $file.FullName $UserSid $SessionId $unrestored.ToArray()
        } catch {
            $failed = $true
            Write-QuickDiagnostic "Unable to process recovery journal $($file.Name): $($_.Exception.Message)"
        }
    }
    return [ordered]@{
        outcome = if ($failed -or $remaining.Count -gt 0) { 'restore-failed' } elseif ($found) { 'restored' } else { 'nothing-to-restore' }
        remaining = @($remaining | Sort-Object { $_.pid } -Unique)
    }
}

function Test-QuickReleaseRequested {
    return $owner.HasExited -or ($ReportPath -and [IO.File]::Exists("$ReportPath.release"))
}

function Get-QuickActiveProtection($Processes, $Windows, $Audio) {
    Get-QuickOptimizationProtection $Processes (@($Windows) + @($Audio)) @($OwnerProcessId, $PID)
}

function Get-QuickReclaimSnapshot($Memory) {
    return [ordered]@{
        availableBytes = $Memory.availableBytes
        commitChargeBytes = $Memory.commitChargeBytes
        fileCacheResidentBytes = $Memory.fileCacheResidentBytes
    }
}

function Invoke-QuickMemoryReclaim($Plan, $InitialLoad, $InitialPressure, [Action]$BeforeMutation) {
    $reclaim = [ordered]@{
        trimAttempts = 0
        trimmed = @()
        fileCache = 'not-confirmed'
        before = Get-QuickReclaimSnapshot $InitialPressure.memoryDiagnostics
        after = $null
        followUp = $null
    }
    $result.memoryReclaim = $reclaim
    $load = $InitialLoad
    $pressure = $InitialPressure
    $sampleAge = [Diagnostics.Stopwatch]::StartNew()

    $initialForeground = [Win11Optimizer.QuickNative]::ForegroundWindowOwner()
    foreach ($entry in ($Plan | Where-Object {
        $_.Memory -and $_.CpuShare -ge 0 -and $_.CpuShare -le $idleCpuShare -and
        $_.Baseline.WorkingSet -ge 256MB -and $null -ne $_.Baseline.TransferBytes -and
        $null -ne $_.Process.TransferBytes -and $_.Process.TransferBytes -ge $_.Baseline.TransferBytes -and
        ($_.Process.TransferBytes - $_.Baseline.TransferBytes) -lt $idleTransferLimit
    } |
        Sort-Object -Property { $_.Process.WorkingSet } -Descending)) {
        if (!$pressure.memoryPressure -or $reclaim.trimAttempts -ge $reclaimLimit -or
            (Test-QuickReleaseRequested) -or $startup.Elapsed.TotalSeconds -ge 15) { break }

        $process = $entry.Process
        $audio = Get-QuickOptimizationActiveAudioProcessIds
        $fresh = @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid)
        $elapsed = $sampleAge.Elapsed.TotalSeconds
        $current = $fresh | Where-Object Id -eq $process.Id | Select-Object -First 1
        if (!$current -or $current.CreatedAt -ne $process.CreatedAt -or $current.WorkingSet -lt 256MB -or
            $null -eq $current.TransferBytes -or $current.TransferBytes -lt $process.TransferBytes -or
            ($current.TransferBytes - $process.TransferBytes) -ge $idleTransferLimit -or
            $current.Cpu -lt $process.Cpu -or ($current.Cpu - $process.Cpu) -gt ($idleCpuShare * $elapsed)) { continue }
        $foreground = [Win11Optimizer.QuickNative]::ForegroundWindowOwner()
        $windows = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
        if ($null -eq $windows -or $foreground -eq 0 -or $foreground -ne $initialForeground) {
            $initialForeground = 0
            break
        }
        $activity = Get-QuickActiveProtection $fresh $windows $audio
        if ($activity.ContainsKey($process.Id)) { continue }

        $latest = Get-QuickOptimizationLoad $memoryQuery
        $pressure = Get-QuickOptimizationPressure $load $latest
        $load = $latest
        if (!$pressure.memoryPressure) { break }
        if ([Win11Optimizer.QuickNative]::ForegroundWindowOwner() -ne $foreground) {
            $initialForeground = 0
            break
        }
        $reclaim.trimAttempts++
        if ([Win11Optimizer.QuickNative]::TryTrimWorkingSet($process.Id, $process.CreatedAt, $userSid, $foreground, $BeforeMutation)) {
            $reclaim.trimmed += [ordered]@{ pid = $process.Id; name = $process.Name }
        } else { Write-QuickDiagnostic "Unable to trim working set for PID $($process.Id)." }
        Start-Sleep -Milliseconds $reclaimSettleMs
        $latest = Get-QuickOptimizationLoad $memoryQuery
        $pressure = Get-QuickOptimizationPressure $load $latest
        $load = $latest
        $reclaim.after = Get-QuickReclaimSnapshot $pressure.memoryDiagnostics
    }

    if ($pressure.memorySampleAvailable -and !$pressure.memoryPressure) { $reclaim.fileCache = 'not-needed' }
    if ($initialForeground -gt 0 -and $pressure.memoryPressure -and (Test-QuickFileCachePressure $InitialPressure.memoryDiagnostics) -and
        !(Test-QuickReleaseRequested) -and $startup.Elapsed.TotalSeconds -lt 15) {
        $latest = Get-QuickOptimizationLoad $memoryQuery
        $pressure = Get-QuickOptimizationPressure $load $latest
        $load = $latest
        if ($pressure.memorySampleAvailable -and !$pressure.memoryPressure) { $reclaim.fileCache = 'not-needed' }
        if ((Test-QuickFileCachePressure $pressure.memoryDiagnostics) -and
            [Win11Optimizer.QuickNative]::ForegroundWindowOwner() -eq $initialForeground) {
            $reclaim.fileCache = 'failed'
            try {
                if ([Win11Optimizer.QuickNative]::TryFlushSystemFileCache($initialForeground, $BeforeMutation)) { $reclaim.fileCache = 'flushed' }
            } catch [System.ComponentModel.Win32Exception] {
                Write-QuickDiagnostic "Unable to flush the system file cache: $($_.Exception.Message)"
            }
            Start-Sleep -Milliseconds $reclaimSettleMs
            $latest = Get-QuickOptimizationLoad $memoryQuery
            $pressure = Get-QuickOptimizationPressure $load $latest
            $load = $latest
            $reclaim.after = Get-QuickReclaimSnapshot $pressure.memoryDiagnostics
        }
    }

    if ($reclaim.after -and !(Test-QuickReleaseRequested) -and $startup.Elapsed.TotalMilliseconds -lt (15000 - $reclaimFollowUpMs)) {
        Start-Sleep -Milliseconds $reclaimFollowUpMs
        $latest = Get-QuickOptimizationLoad $memoryQuery
        $pressure = Get-QuickOptimizationPressure $load $latest
        $load = $latest
        $reclaim.followUp = Get-QuickReclaimSnapshot $pressure.memoryDiagnostics
    }
    return @{ Load = $load; MemoryPressure = $pressure.memoryPressure }
}

function Write-QuickTargetPreimage($Entry, [int]$ThreadId, [long]$ThreadCreatedAt) {
    # Only this process's successfully changed handles and the pending setter need a preimage.
    $count = [int]$Entry.Target.CpuApplied + $Entry.Target.AppliedThreadCount
    $rows = @(if ($count) { $Entry.Rows[0..($count - 1)] })
    $rows += [ordered]@{
        pid = $Entry.Id; name = $Entry.Name; processCreatedAt = [string]$Entry.CreatedAt
        tid = $ThreadId; threadCreatedAt = [string]$ThreadCreatedAt
    }
    Write-QuickRecoveryJournal $Entry.Journal $userSid $session $rows
    $Entry.Rows = $rows
}

function Restore-QuickTarget([int]$Index, [bool]$Cpu = $true, [bool]$Memory = $true) {
    $entry = $targets[$Index]
    try {
        $cpuRestored = $Cpu -and $entry.CpuPending -and $entry.Target.RestoreCpuAdjustment()
        $memoryRestored = $Memory -and $entry.MemoryPending -and $entry.Target.RestoreMemoryAdjustment()
        if (!$cpuRestored -and !$memoryRestored) { return }
        if ($entry.Rows.Count) {
            $rows = @($entry.Rows | Where-Object { if ($_.tid -eq 0) { !$cpuRestored } else { !$memoryRestored } })
            if ($rows.Count -ne $entry.Rows.Count) {
                Write-QuickRecoveryJournal $entry.Journal $userSid $session $rows
                $entry.Rows = $rows
            }
        }
        if ($cpuRestored) { $entry.CpuPending = $false }
        if ($memoryRestored) { $entry.MemoryPending = $false }
        if (!$entry.CpuPending -and !$entry.MemoryPending) {
            $entry.Target.Dispose()
            $targets.RemoveAt($Index)
        }
    } catch { $entry.RestoreError = $_.Exception.Message }
}

function Restore-QuickProtectedTargets([hashtable]$Protection, [bool]$CpuRelieved = $false, [bool]$MemoryRelieved = $false) {
    $restoredAfterMemoryRelief = $false
    for ($i = $targets.Count - 1; $i -ge 0; $i--) {
        $entry = $targets[$i]
        if (!$entry.Target.Alive -or $Protection.ContainsKey($entry.Id)) { $entry.RestoreRequired = $true }
        if ($entry.RestoreRequired -or $CpuRelieved -or $MemoryRelieved) {
            $restoreForMemoryRelief = $MemoryRelieved -and !$entry.RestoreRequired -and $entry.MemoryPending -and $entry.Target.MemoryApplied
            Restore-QuickTarget $i ($entry.RestoreRequired -or $CpuRelieved) ($entry.RestoreRequired -or $MemoryRelieved)
            if ($restoreForMemoryRelief -and !$entry.MemoryPending) { $restoredAfterMemoryRelief = $true }
        }
    }
    if ($restoredAfterMemoryRelief -and !($targets | Where-Object MemoryPending)) { $script:memoryRelieved = $true }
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
        $restoration = [ordered]@{
            outcome = if ($targets.Count -gt 0) { 'restore-failed' } else { 'restored' }
            remaining = @($targets | ForEach-Object { [ordered]@{ name = $_.Name; pid = $_.Id } })
        }
        if ($memoryRelieved) { $restoration.memoryRelieved = $true }
        Write-QuickReportFile "$ReportPath.restore" $restoration
    }
}

try {
    $worker = [Diagnostics.Process]::GetCurrentProcess()
    try { $session = $worker.SessionId } finally { $worker.Dispose() }
    if ($session -eq 0) { throw 'An interactive Windows session is required' }
    if (!$RecoverOnly) {
        $owner = [Diagnostics.Process]::GetProcessById($OwnerProcessId)
        [void]$owner.Handle
        if ($owner.SessionId -ne $session) { throw 'An interactive Windows session is required' }
    }
    $dataDirectory = Get-QuickDataDirectory
    if ($requestedReportPath) {
        $candidate = [IO.Path]::GetFullPath($requestedReportPath)
        if ([IO.Path]::GetDirectoryName($candidate) -ne $dataDirectory -or [IO.Path]::GetFileName($candidate) -notmatch $reportNamePattern) {
            throw 'Quick optimization report must be in its protected data directory'
        }
        $ReportPath = $candidate
    }
    $mutex = [Threading.Mutex]::new($false, 'Local\Win11Optimizer.QuickOptimization')
    try { $locked = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
    if (!$locked) {
        if ($RecoverOnly) { $recoveryStatus.outcome = 'deferred'; return }
        throw 'A previous quick optimization is still active'
    }

    Import-Module -Name (Join-Path $PSScriptRoot 'modules\QuickOptimization.psm1') -Force
    $performanceSource = if (!$RecoverOnly) {
        try {
            Import-Module -Name (Join-Path $PSScriptRoot 'modules\PerformanceStatus.psm1')
            if (!('Win11Optimizer.PerformanceStatusNative' -as [type])) { Get-PerformanceStatusNativeSource }
        } catch {
            Write-QuickDiagnostic "Optional memory telemetry unavailable: $($_.Exception.Message)"
        }
    }
    try { Initialize-QuickOptimizationNative $performanceSource } catch {
        if (!$performanceSource) { throw }
        Write-QuickDiagnostic "Could not initialize memory telemetry together with scheduling: $($_.Exception.Message)"
        Initialize-QuickOptimizationNative
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try { $userSid = $identity.User.Value } finally { $identity.Dispose() }

    $recoveryStatus = Invoke-QuickRecovery $dataDirectory $userSid $session
    if ($RecoverOnly) { return }
    if ($recoveryStatus.outcome -eq 'restore-failed') {
        $result.reason = 'pending-restoration'
        $result.pendingRecovery = $recoveryStatus
        throw 'A previous quick optimization must be restored before scheduling new adjustments.'
    }
    if (Test-QuickReleaseRequested) { return }

    $initialWindows = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
    $beforeProcesses = @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid)
    $beforeLoad = Get-QuickOptimizationLoad
    $sample = [Diagnostics.Stopwatch]::StartNew()
    try {
        if ('Win11Optimizer.PerformanceStatusNative' -as [type]) {
            $memoryQuery = New-PerformanceMemoryPressureQuery
            [void]$memoryQuery.Read()
        }
    } catch {
        Write-QuickDiagnostic "Optional memory telemetry unavailable: $($_.Exception.Message)"
        if ($memoryQuery) { $memoryQuery.Dispose(); $memoryQuery = $null }
    }
    # A multi-group CPU reading uses the PDH interval. Single-group CPU time already has its baseline.
    $sampleDelay = if ($beforeLoad.UsesProcessorGroups) { 1200 } else { [math]::Max(0, 1200 - $sample.ElapsedMilliseconds) }
    if ($sampleDelay -gt 0) { Start-Sleep -Milliseconds $sampleDelay }
    $afterLoad = Get-QuickOptimizationLoad $memoryQuery
    $afterProcesses = @(Get-QuickOptimizationSnapshot -SessionId $session -UserSid $userSid)
    $sample.Stop()
    $pressure = Get-QuickOptimizationPressure $beforeLoad $afterLoad
    foreach ($key in @('cpuPercent', 'availableMB', 'cpuPressure', 'memoryPressure', 'memoryDiagnostics')) { $result[$key] = $pressure[$key] }

    if ($null -eq $result.cpuPercent -and $null -eq $result.availableMB) {
        $result.outcome = 'sample-unavailable'
        return
    }
    $underPressure = $result.cpuPressure -or $result.memoryPressure
    $result.outcome = if (!$underPressure -and $null -ne $pressure.cpuPercent -and $pressure.memorySampleAvailable) { 'no-pressure' } else { 'sample-unavailable' }
    try {
        Import-Module -Name (Join-Path $PSScriptRoot 'modules\QuickOptimizationAudio.psm1') -Force
        $audioOwners = Get-QuickOptimizationActiveAudioProcessIds
        $owners = [Win11Optimizer.QuickNative]::VisibleWindowOwners()
        if ($null -eq $owners -or $null -eq $initialWindows) { return }
    } catch {
        Write-QuickDiagnostic $_.Exception.Message
        return
    }
    $planResult = Get-QuickOptimizationPlan $beforeProcesses $afterProcesses $pressure $sample.Elapsed.TotalSeconds (Get-QuickActiveProtection $afterProcesses ($initialWindows + $owners) $audioOwners)
    $result.coverage = $planResult.Coverage
    if (!$underPressure) { return }

    $result.outcome = 'no-eligible-process'
    if ($result.memoryPressure) {
        $result.memoryDiagnostics.eligibleProcessCount = @($planResult.Entries | Where-Object Memory).Count
    }
    $plan = @($planResult.Entries | Sort-Object -Property @{ Expression = 'CpuShare'; Descending = $true }, @{ Expression = { $_.Process.WorkingSet }; Descending = $true })
    if ($plan.Count -gt 0) { $result.outcome = 'no-applicable-adjustment' }
    $beforeRecord = [Action[int,long]]{
        param([int]$threadId, [long]$threadCreatedAt)
        Write-QuickTargetPreimage $targets[$lastTarget] $threadId $threadCreatedAt
        if ((Test-QuickReleaseRequested) -or $startup.Elapsed.TotalSeconds -ge 15) {
            throw 'Quick optimization startup ended before scheduling'
        }
    }

    $beforeMutation = [Action]{
        if ((Test-QuickReleaseRequested) -or $startup.Elapsed.TotalSeconds -ge 15) { throw 'Quick optimization startup ended before scheduling' }
        if (!$script:mutationAuthorized) {
            if (!(Enter-QuickOptimizationGate $ReportPath)) { throw 'Quick optimization was cancelled before scheduling' }
            $script:mutationAuthorized = $true
            if ((Test-QuickReleaseRequested) -or $startup.Elapsed.TotalSeconds -ge 15) { throw 'Quick optimization startup ended before scheduling' }
        }
    }
    $memoryPressureAfterReclaim = $result.memoryPressure
    if ($result.memoryPressure) {
        $reclaimState = Invoke-QuickMemoryReclaim $plan $afterLoad $pressure $beforeMutation
        $afterLoad = $reclaimState.Load
        $memoryPressureAfterReclaim = $reclaimState.MemoryPressure
        if ($result.memoryReclaim.trimmed.Count -gt 0 -or $result.memoryReclaim.fileCache -eq 'flushed') {
            $result.outcome = 'reclaimed'
        }
    }
    if ($plan.Count -eq 0) { return }

    $lease = [Diagnostics.Stopwatch]::StartNew()
    $lastForeground = 0
    $nextProtectionAt = 0
    $nextAudioAt = if ($result.memoryPressure) { 0 } else { 1500 }
    foreach ($entry in $plan) {
        if ((Test-QuickReleaseRequested) -or $startup.Elapsed.TotalSeconds -ge 15) { break }
        $process = $entry.Process
        $scheduleMemory = $entry.Memory -and $memoryPressureAfterReclaim
        if (!$entry.Cpu -and !$scheduleMemory) { continue }
        $threads = @()
        if ($scheduleMemory) { $threads = @(Get-ActiveMemoryThreads $process.Id $process.CreatedAt) }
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
        if ((Test-QuickReleaseRequested) -or $startup.Elapsed.TotalSeconds -ge 15) { break }
        $target = [Win11Optimizer.QuickNative+Target]::Open($process.Id, $process.CreatedAt, $userSid)
        if (!$target) { continue }
        $lastTarget = $targets.Count
        $targets.Add([pscustomobject]@{
            Id = $process.Id; Name = $process.Name; CreatedAt = $process.CreatedAt; Target = $target
            Journal = Join-Path $dataDirectory "quick-optimization-$([guid]::NewGuid()).json.recovery"; Rows = @()
            CpuPending = $entry.Cpu; MemoryPending = $scheduleMemory; RestoreRequired = $false; RestoreError = $null
        })
        if (!$target.Apply($entry.Cpu, [int[]]$threads, $beforeMutation, $beforeRecord, $foreground)) {
            $targets[$lastTarget].RestoreRequired = $true
            Restore-QuickTarget $lastTarget
            if ($targets.Count -gt $lastTarget) { throw 'Unable to restore interrupted scheduling' }
            $lastForeground = 0
            continue
        }
        if ($entry.Cpu -ne $target.CpuApplied -or $scheduleMemory -ne $target.MemoryApplied) {
            Restore-QuickTarget $lastTarget (!$target.CpuApplied) (!$target.MemoryApplied)
        }
        if ($target.CpuApplied -or $target.MemoryApplied) {
            $result.adjustments += [ordered]@{
                name = $process.Name; pid = $process.Id; cpu = $target.CpuApplied; memory = $target.MemoryApplied
            }
        } elseif ($targets.Count -gt $lastTarget) {
            throw 'A priority change could not be verified or immediately restored'
        }
    }
    if ($result.adjustments.Count -eq 0) { return }
    $result.outcome = 'applied'
    $result.durationSeconds = $durationSeconds
    Write-QuickResult

    $lastLoad = $afterLoad
    $nextLoadAt = $lease.Elapsed.TotalMilliseconds + 1500
    $cpuReliefSamples = if ($result.adjustments | Where-Object { $_.cpu }) { 0 } else { 2 }
    $memoryReliefSamples = if ($result.adjustments | Where-Object { $_.memory }) { 0 } else { 2 }
    $lastWindows = $null
    while ($targets.Count -gt 0 -and !(Test-QuickReleaseRequested)) {
        $remainingLease = $durationSeconds * 1000 - $lease.ElapsedMilliseconds
        # Leave time to start restoring before the lease expires if a query stalls.
        if ($remainingLease -le 1000) { break }
        Start-Sleep -Milliseconds ([math]::Min(500, $remainingLease - 1000))
        if ($lease.ElapsedMilliseconds -ge ($durationSeconds * 1000 - 1000) -or (Test-QuickReleaseRequested)) { break }
        $refreshProtection = $false
        if ($lease.Elapsed.TotalMilliseconds -ge $nextLoadAt) {
            $currentLoad = Get-QuickOptimizationLoad $memoryQuery
            $currentPressure = Get-QuickOptimizationPressure $lastLoad $currentLoad
            if ($cpuReliefSamples -lt 2) {
                $cpuReliefSamples = if ($null -ne $currentPressure.cpuPercent -and $currentPressure.cpuPercent -lt 65) { $cpuReliefSamples + 1 } else { 0 }
            }
            if ($memoryReliefSamples -lt 2) {
                $memoryReliefSamples = if (Test-QuickMemoryRelief $currentPressure.memoryDiagnostics) { $memoryReliefSamples + 1 } else { 0 }
            }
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
        Restore-QuickProtectedTargets $protection ($cpuReliefSamples -ge 2) ($memoryReliefSamples -ge 2)
    }
} catch {
    $result.outcome = 'failed'
    $result.adjustments = @()
    $result.durationSeconds = 0
    if ($RecoverOnly) { $recoveryStatus.outcome = 'restore-failed' }
    Write-QuickDiagnostic $_.Exception.Message
} finally {
    try {
        if (!$RecoverOnly) { Complete-QuickRestoration }
    } finally {
        if ($memoryQuery) { $memoryQuery.Dispose() }
        if ($locked) { $mutex.ReleaseMutex() }
        if ($mutex) { $mutex.Dispose() }
        $ownerExited = $owner -and $owner.HasExited
        if ($owner) { $owner.Dispose() }
        if ($RecoverOnly) {
            [Console]::Out.WriteLine(($recoveryStatus | ConvertTo-Json -Depth 4 -Compress))
        } elseif ($ownerExited -and $ReportPath -and $targets.Count -eq 0) {
            foreach ($suffix in @('', '.tmp', '.log', '.gate', '.active', '.active.tmp', '.restore', '.restore.tmp', '.release')) {
                Remove-Item -LiteralPath "$ReportPath$suffix" -ErrorAction SilentlyContinue
            }
        } elseif (!$reported) { Write-QuickResult }
    }
}
