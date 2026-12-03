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
        }
    }
    function Get-PerformanceCounters {
        return [PSCustomObject]@{ CpuPercent = 25; PagefilePercent = $null; PagesPerSecond = 227.5 }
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
        return 'NVIDIA fixture, 8192, N/A, 0, N/A, 8.05'
    }
    return [PSCustomObject]@{
        initial = Get-PerformanceSnapshot
        cached = Get-PerformanceSnapshot
        refreshed = Get-PerformanceSnapshot -RefreshGpu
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
Assert-Equal $snapshot.topProcesses[0].name "game" "Top processes must be ordered by working set"
Assert-Equal $snapshot.topProcesses.Count 2 "Top process sampling must preserve the available process list"
Assert-Equal $snapshot.topProcesses[1].privateMB $null "Unavailable process memory must remain null"
Assert-Equal $snapshot.gpu.memoryFreeMB 7168 "Available VRAM must be computed from valid GPU readings"
Assert-Equal $snapshots.cached.gpu.powerW 7.25 "Consecutive automatic samples must reuse GPU telemetry"
Assert-Equal $snapshots.refreshed.gpu.powerW 8.05 "Manual refresh must query GPU telemetry immediately"
Assert-Equal $snapshots.refreshed.gpu.memoryFreeMB $null "Incomplete GPU readings must remain null"
Assert-Equal $snapshots.refreshed.gpu.usagePercent 0 "Real zero readings must remain zero"
Assert-Equal $snapshots.gpuCalls 2 "GPU polling must have one initial and one forced query"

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
$child = [Diagnostics.Process]::Start($start)
try {
    $diagnostics = $child.StandardError.ReadToEndAsync()
    $child.StandardInput.AutoFlush = $true
    foreach ($command in @('sample', 'sample-now')) {
        $child.StandardInput.WriteLine($command)
        $response = $child.StandardOutput.ReadLineAsync()
        if (!$response.Wait(10000) -or !$response.Result) { throw "No performance snapshot for $command" }
        $live = $response.Result | ConvertFrom-Json
        if ($live.memory.totalMB -le 0 -or $live.commit.limitMB -le 0 -or !$live.timestamp) {
            throw "Invalid Windows performance snapshot for $command"
        }
    }
    $child.StandardInput.Close()
    if (!$child.WaitForExit(5000) -or $child.ExitCode -ne 0) { throw 'Performance worker did not stop on EOF' }
    Assert-Equal $child.StandardOutput.ReadToEnd() '' "Worker stdout must only contain the requested snapshots"
    Assert-Equal $diagnostics.Result.Trim() '' "Successful performance sampling must not emit diagnostics"
} finally {
    if (!$child.HasExited) { $child.Kill() }
    $child.Dispose()
}

Write-Output "Performance status regression tests passed"
