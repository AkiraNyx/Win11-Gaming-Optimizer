#Requires -Version 5.1

$ErrorActionPreference = "Stop"

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) { throw "$Message (expected: $Expected; actual: $Actual)" }
}

$modulePath = Join-Path (Split-Path -Parent $PSScriptRoot) "scripts\modules\PerformanceStatus.psm1"
$module = Import-Module -Name $modulePath -Force -PassThru

$snapshots = & $module {
    function Get-PerformanceMemory {
        return [PSCustomObject]@{
            TotalBytes = 16GB
            AvailableBytes = 4000MB
            CommitUsedBytes = 20GB
            CommitLimitBytes = 40GB
            NonpagedBytes = 128MB
            PagedBytes = 320MB
        }
    }
    function Get-PerformanceCounters {
        return [PSCustomObject]@{ CpuPercent = 25; PagefilePercent = $null; PagesPerSecond = 227.5; ModifiedBytes = 48MB }
    }
    function Get-Process {
        return @(
            [PSCustomObject]@{ ProcessName = "shell"; Id = 11; WorkingSet64 = 512MB },
            [PSCustomObject]@{ ProcessName = "game"; Id = 10; WorkingSet64 = 2GB; PrivateMemorySize64 = 1GB }
        )
    }
    $gpuCalls = [Collections.Generic.List[int]]::new()
    function Invoke-NvidiaSmi {
        $gpuCalls.Add(1)
        if ($gpuCalls.Count -eq 1) { return 'NVIDIA fixture, 8192, 1024, 20, 30.5, 7.25' }
        if ($gpuCalls.Count -eq 2) { return 'NVIDIA fixture, 8192, N/A, 0, N/A, 8.05' }
        return $null
    }
    return [PSCustomObject]@{
        initial = Get-PerformanceSnapshot
        cached = Get-PerformanceSnapshot
        refreshed = Get-PerformanceSnapshot -RefreshGpu
        noGpu = Get-PerformanceSnapshot -RefreshGpu
        gpuCalls = $gpuCalls.Count
    }
}

$snapshot = $snapshots.initial
Assert-Equal $snapshot.cpu.usagePercent 25 "CPU usage must preserve the sampled value"
Assert-Equal $snapshot.memory.totalMB 16384 "Memory total must be reported in MB"
Assert-Equal $snapshot.memory.availableMB 4000 "Available memory must be converted from bytes"
Assert-Equal $snapshot.commit.usedMB 20480 "Commit usage must use the system commit count"
Assert-Equal $snapshot.commit.usagePercent 50 "Commit percentage must use the system commit limit"
Assert-Equal $snapshot.paging.pagefileUsagePercent $null "Unavailable counters must remain null"
Assert-Equal $snapshot.paging.pagesPerSecond 227.5 "Page rates must not be limited to 100"
Assert-Equal $snapshot.paging.nonpagedPoolMB 128 "Nonpaged pool must be reported in MB"
Assert-Equal $snapshot.paging.pagedPoolMB 320 "Paged pool must use KernelPaged"
Assert-Equal $snapshot.paging.modifiedMB 48 "Modified pages must use their own byte counter"
Assert-Equal $snapshot.topProcesses[0].name "game" "Top processes must be ordered by working set"
Assert-Equal $snapshot.topProcesses.Count 2 "Top process sampling must preserve the available process list"
Assert-Equal $snapshot.topProcesses[1].privateMB $null "Unavailable process memory must remain null"
Assert-Equal $snapshot.gpu.memoryFreeMB 7168 "Available VRAM must be computed from valid GPU readings"
Assert-Equal $snapshots.cached.gpu.powerW 7.25 "Consecutive automatic samples must reuse GPU telemetry"
Assert-Equal $snapshots.refreshed.gpu.powerW 8.05 "Manual refresh must query GPU telemetry immediately"
Assert-Equal $snapshots.refreshed.gpu.memoryFreeMB $null "Incomplete GPU readings must remain null"
Assert-Equal $snapshots.refreshed.gpu.usagePercent 0 "Real zero readings must remain zero"
Assert-Equal $snapshots.noGpu.gpu $null "No NVIDIA telemetry must yield a valid snapshot with a null GPU"
Assert-Equal $snapshots.gpuCalls 3 "GPU polling must have one initial and two forced queries"

$pressureQuery = New-PerformanceMemoryPressureQuery
try {
    $first = $pressureQuery.Read()
    Assert-Equal $first.PagesInputPerSecond $null "Page input must remain unknown until the second collection"
    Assert-Equal $first.PagesOutputPerSecond $null "Page output must remain unknown until the second collection"
    if (($null -eq $first.CommitUsedBytes) -xor ($null -eq $first.CommitLimitBytes)) {
        throw 'System commit charge and limit must come from the same native snapshot'
    }
    Start-Sleep -Milliseconds 125
    $second = $pressureQuery.Read()
    if (($null -ne $second.PagesInputPerSecond -and $second.PagesInputPerSecond -lt 0) -or
        ($null -ne $second.PagesOutputPerSecond -and $second.PagesOutputPerSecond -lt 0)) {
        throw 'Quick memory telemetry returned a negative page rate'
    }
    foreach ($reading in @($first, $second)) {
        foreach ($metric in @('FileCacheResidentBytes', 'StandbyBytes', 'NonpagedBytes')) {
            $bytes = $reading.$metric
            if ($null -ne $bytes -and ($bytes -lt 0 -or $bytes -ne [math]::Floor($bytes))) {
                throw "Quick memory telemetry returned an invalid byte count for $metric"
            }
        }
    }
} finally {
    $pressureQuery.Dispose()
}
$closed = $pressureQuery.Read()
Assert-Equal $closed.LowMemory $null "Disposal must release the native memory notification"
Assert-Equal $closed.PagesInputPerSecond $null "Disposal must release the performance query"
Assert-Equal $closed.FileCacheResidentBytes $null "Disposal must release the file-cache counter"
Assert-Equal $closed.StandbyBytes $null "Disposal must release the standby counters"

$workerPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\performance-monitor.ps1'
$start = [Diagnostics.ProcessStartInfo]::new()
$start.FileName = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$start.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$workerPath`""
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
$start.StandardOutputEncoding = [Text.Encoding]::UTF8
$originalInputEncoding = [Console]::InputEncoding
try {
    # Process.Start constructs an autoflushing writer that can send a BOM before the first command.
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
    $child = [Diagnostics.Process]::Start($start)
} finally {
    [Console]::InputEncoding = $originalInputEncoding
}
$diagnostics = $child.StandardError.ReadToEndAsync()
try {
    # Exercise the same raw command bytes and pipe EOF as the production Node client.
    $inputPipe = $child.StandardInput.BaseStream
    foreach ($command in @('sample', 'sample-now')) {
        $commandBytes = [Text.Encoding]::ASCII.GetBytes($command + "`n")
        $inputPipe.Write($commandBytes, 0, $commandBytes.Length)
        $inputPipe.Flush()
        $response = $child.StandardOutput.ReadLineAsync()
        if (!$response.Wait(10000)) { throw "Timed out waiting for $command" }
        if (!$response.Result) { throw "No performance snapshot for $command" }
        $live = $response.Result | ConvertFrom-Json
        if ($live.memory.totalMB -le 0 -or $live.commit.limitMB -le 0 -or !$live.timestamp) {
            throw "Invalid Windows performance snapshot for $command"
        }
    }
    $inputPipe.Close()
    if (!$child.WaitForExit(5000) -or $child.ExitCode -ne 0) { throw 'Performance worker did not stop on EOF' }
    Assert-Equal $child.StandardOutput.ReadToEnd() '' "Worker stdout must only contain the requested snapshots"
    Assert-Equal $diagnostics.Result.Trim() '' "Successful performance sampling must not emit diagnostics"
} catch {
    $detail = ''
    if ($diagnostics.Wait(500)) {
        $stderr = $diagnostics.Result.Trim()
        if ($stderr) { $detail = ' stderr: ' + $stderr.Substring(0, [math]::Min($stderr.Length, 2048)) }
    }
    $state = if ($child.HasExited) { "exit $($child.ExitCode)" } else { 'still running' }
    throw "Performance worker ($state). $($_.Exception.Message)$detail"
} finally {
    if (!$child.HasExited) { $child.Kill() }
    $child.Dispose()
}

Write-Output "Performance status regression tests passed"
