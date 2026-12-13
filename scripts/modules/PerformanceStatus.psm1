Set-StrictMode -Version Latest

$script:counterQuery = $null
$script:gpuCache = $null
$script:gpuCacheAge = [Diagnostics.Stopwatch]::new()

function Initialize-PerformanceStatusNative {
    if ('Win11Optimizer.PerformanceStatusNative' -as [type]) { return }
    Add-Type -ErrorAction Stop -TypeDefinition (Get-PerformanceStatusNativeSource)
}

function Get-PerformanceStatusNativeSource {
    return @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Threading;

[assembly: DefaultDllImportSearchPaths(DllImportSearchPath.System32)]

namespace Win11Optimizer {
    public static class PerformanceStatusNative {
        [StructLayout(LayoutKind.Sequential)]
        private struct PerformanceInfo {
            public uint Size;
            public UIntPtr CommitTotal, CommitLimit, CommitPeak, PhysicalTotal, PhysicalAvailable;
            public UIntPtr SystemCache, KernelTotal, KernelPaged, KernelNonpaged, PageSize;
            public uint HandleCount, ProcessCount, ThreadCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FormattedCounter {
            public uint Status;
            public double Value;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FileTime {
            public uint Low, High;
            public long Ticks { get { return ((long)High << 32) | Low; } }
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool K32GetPerformanceInfo(out PerformanceInfo sample, uint size);
        [DllImport("kernel32.dll")]
        private static extern bool GetSystemTimes(out FileTime idle, out FileTime kernel, out FileTime user);
        [DllImport("kernel32.dll")]
        private static extern ushort GetActiveProcessorGroupCount();
        [DllImport("kernel32.dll")]
        private static extern IntPtr CreateMemoryResourceNotification(int notificationType);
        [DllImport("kernel32.dll")]
        private static extern bool QueryMemoryResourceNotification(IntPtr notification, [MarshalAs(UnmanagedType.Bool)] out bool lowMemory);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint PdhOpenQueryW(string dataSource, UIntPtr userData, out IntPtr query);
        [DllImport("pdh.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern uint PdhAddEnglishCounterW(IntPtr query, string path, UIntPtr userData, out IntPtr counter);
        [DllImport("pdh.dll")]
        private static extern uint PdhCollectQueryData(IntPtr query);
        [DllImport("pdh.dll")]
        private static extern uint PdhGetFormattedCounterValue(IntPtr counter, uint format, IntPtr type, out FormattedCounter value);
        [DllImport("pdh.dll")]
        private static extern uint PdhCloseQuery(IntPtr query);

        public sealed class MemorySample {
            public double TotalBytes, AvailableBytes, CommitUsedBytes, CommitLimitBytes, PagedBytes, NonpagedBytes;
        }

        public static MemorySample ReadMemory() {
            PerformanceInfo sample;
            if (!K32GetPerformanceInfo(out sample, (uint)Marshal.SizeOf(typeof(PerformanceInfo)))) {
                throw new Win32Exception(Marshal.GetLastWin32Error());
            }
            double pageSize = sample.PageSize.ToUInt64();
            return new MemorySample {
                TotalBytes = sample.PhysicalTotal.ToUInt64() * pageSize,
                AvailableBytes = sample.PhysicalAvailable.ToUInt64() * pageSize,
                CommitUsedBytes = sample.CommitTotal.ToUInt64() * pageSize,
                CommitLimitBytes = sample.CommitLimit.ToUInt64() * pageSize,
                PagedBytes = sample.KernelPaged.ToUInt64() * pageSize,
                NonpagedBytes = sample.KernelNonpaged.ToUInt64() * pageSize
            };
        }

        public sealed class CounterSample {
            public double? CpuPercent, PagefilePercent, PagesPerSecond;
            public double? CommitUsedBytes, CommitLimitBytes;
            public double? PagesInputPerSecond, PagesOutputPerSecond;
            public double? FileCacheResidentBytes, StandbyBytes, NonpagedBytes, ModifiedBytes;
            public bool? LowMemory;
        }

        public sealed class CounterQuery : IDisposable {
            private IntPtr query, lowMemoryNotification;
            private readonly IntPtr cpu, pagefile, pages, pagesInput, pagesOutput, modified;
            private readonly IntPtr fileCacheResident, standbyReserve, standbyNormal, standbyCore;
            private readonly bool singleGroup = GetActiveProcessorGroupCount() == 1;
            private readonly bool memoryPressure;
            private bool hasRateBaseline;
            private long previousTotal, previousIdle;

            public CounterQuery(bool memoryPressure) {
                this.memoryPressure = memoryPressure;
                if (!memoryPressure && singleGroup) ReadCpuTime();
                try {
                    const int lowMemoryResourceNotification = 0;
                    if (memoryPressure) lowMemoryNotification = CreateMemoryResourceNotification(lowMemoryResourceNotification);
                    if (PdhOpenQueryW(null, UIntPtr.Zero, out query) == 0) {
                        if (!singleGroup) cpu = AddCounter(@"\Processor Information(_Total)\% Processor Time");
                        if (memoryPressure) {
                            pagesInput = AddCounter(@"\Memory\Pages Input/sec");
                            pagesOutput = AddCounter(@"\Memory\Pages Output/sec");
                            fileCacheResident = AddCounter(@"\Memory\System Cache Resident Bytes");
                            standbyReserve = AddCounter(@"\Memory\Standby Cache Reserve Bytes");
                            standbyNormal = AddCounter(@"\Memory\Standby Cache Normal Priority Bytes");
                            standbyCore = AddCounter(@"\Memory\Standby Cache Core Bytes");
                        } else {
                            modified = AddCounter(@"\Memory\Modified Page List Bytes");
                            pagefile = AddCounter(@"\Paging File(_Total)\% Usage");
                            pages = AddCounter(@"\Memory\Pages/sec");
                            PdhCollectQueryData(query);
                        }
                    } else {
                        query = IntPtr.Zero;
                    }
                    // One-click optimization already waits between its two samples.
                    if (!memoryPressure && (singleGroup || cpu != IntPtr.Zero || pages != IntPtr.Zero)) Thread.Sleep(125);
                } catch {
                    Dispose();
                    throw;
                }
            }

            private IntPtr AddCounter(string path) {
                IntPtr counter;
                return PdhAddEnglishCounterW(query, path, UIntPtr.Zero, out counter) == 0 ? counter : IntPtr.Zero;
            }

            private static double? ReadCounter(IntPtr counter) {
                const uint doubleWithoutCap = 0x0200 | 0x8000;
                FormattedCounter data;
                if (counter == IntPtr.Zero || PdhGetFormattedCounterValue(counter, doubleWithoutCap, IntPtr.Zero, out data) != 0
                    || data.Status > 1 || data.Value < 0 || Double.IsNaN(data.Value) || Double.IsInfinity(data.Value)) return null;
                return Math.Round(data.Value, 2);
            }

            private double? ReadCpuTime() {
                FileTime idle, kernel, user;
                if (!GetSystemTimes(out idle, out kernel, out user)) return null;
                long total = kernel.Ticks + user.Ticks;
                long totalDelta = total - previousTotal;
                long idleDelta = idle.Ticks - previousIdle;
                bool hasPrevious = previousTotal > 0;
                previousTotal = total;
                previousIdle = idle.Ticks;
                if (!hasPrevious || totalDelta <= 0 || idleDelta < 0 || idleDelta > totalDelta) return null;
                // Kernel time includes idle time.
                return Math.Round(100 * (1 - (double)idleDelta / totalDelta), 2);
            }

            public CounterSample Read() {
                var result = new CounterSample();
                if (memoryPressure) {
                    bool lowMemory;
                    if (lowMemoryNotification != IntPtr.Zero && QueryMemoryResourceNotification(lowMemoryNotification, out lowMemory)) {
                        result.LowMemory = lowMemory;
                    }
                    try {
                        MemorySample memory = ReadMemory();
                        result.NonpagedBytes = memory.NonpagedBytes;
                        if (memory.CommitLimitBytes > 0) {
                            result.CommitUsedBytes = memory.CommitUsedBytes;
                            result.CommitLimitBytes = memory.CommitLimitBytes;
                        }
                    } catch (Win32Exception) { }
                } else if (singleGroup) {
                    result.CpuPercent = ReadCpuTime();
                }
                bool collected = query != IntPtr.Zero && PdhCollectQueryData(query) == 0;
                if (collected && memoryPressure) {
                    result.FileCacheResidentBytes = ReadCounter(fileCacheResident);
                    result.StandbyBytes = ReadCounter(standbyReserve) + ReadCounter(standbyNormal) + ReadCounter(standbyCore);
                }
                if (collected && (!memoryPressure || hasRateBaseline)) {
                    if (!singleGroup) result.CpuPercent = ReadCounter(cpu);
                    if (memoryPressure) {
                        result.PagesInputPerSecond = ReadCounter(pagesInput);
                        result.PagesOutputPerSecond = ReadCounter(pagesOutput);
                    } else {
                        result.PagefilePercent = ReadCounter(pagefile);
                        result.ModifiedBytes = ReadCounter(modified);
                        result.PagesPerSecond = ReadCounter(pages);
                    }
                }
                hasRateBaseline = collected;
                return result;
            }

            public void Dispose() {
                if (query != IntPtr.Zero) {
                    PdhCloseQuery(query);
                    query = IntPtr.Zero;
                }
                if (lowMemoryNotification != IntPtr.Zero) {
                    CloseHandle(lowMemoryNotification);
                    lowMemoryNotification = IntPtr.Zero;
                }
            }
        }
    }
}
'@
}

function Get-PerformanceMemory {
    Initialize-PerformanceStatusNative
    return [Win11Optimizer.PerformanceStatusNative]::ReadMemory()
}

function Get-PerformanceCounters {
    if ($null -eq $script:counterQuery) {
        Initialize-PerformanceStatusNative
        $script:counterQuery = [Win11Optimizer.PerformanceStatusNative+CounterQuery]::new($false)
    }
    return $script:counterQuery.Read()
}

function New-PerformanceMemoryPressureQuery {
    Initialize-PerformanceStatusNative
    return [Win11Optimizer.PerformanceStatusNative+CounterQuery]::new($true)
}

$ExecutionContext.SessionState.Module.OnRemove = {
    if ($null -ne $script:counterQuery) { $script:counterQuery.Dispose() }
}

function Convert-ToNullableNumber {
    param([string]$Value)

    $number = 0.0
    if ([double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$number) -and
        ![double]::IsNaN($number) -and ![double]::IsInfinity($number)) {
        return [math]::Round($number, 2)
    }
    return $null
}

function Invoke-NvidiaSmi {
    $systemDirectory = [Environment]::SystemDirectory
    $programFiles = [Environment]::GetFolderPath([Environment+SpecialFolder]::ProgramFiles)
    $candidates = @([IO.Path]::Combine($systemDirectory, 'nvidia-smi.exe'))
    if ($programFiles) { $candidates += [IO.Path]::Combine($programFiles, 'NVIDIA Corporation\NVSMI\nvidia-smi.exe') }
    $executable = $candidates | Where-Object { [IO.File]::Exists($_) } | Select-Object -First 1
    if (!$executable) { return $null }

    $child = [Diagnostics.Process]::new()
    try {
        $start = $child.StartInfo
        $start.FileName = $executable
        $start.Arguments = '--query-gpu=name,memory.total,memory.used,utilization.gpu,temperature.gpu,power.draw --format=csv,noheader,nounits'
        $start.WorkingDirectory = $systemDirectory
        $start.UseShellExecute = $false
        $start.CreateNoWindow = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        if (!$child.Start()) { return $null }
        $stdout = $child.StandardOutput.ReadToEndAsync()
        $null = $child.StandardError.ReadToEndAsync()
        if (!$child.WaitForExit(750)) {
            try { $child.Kill() } catch { }
            return $null
        }
        if ($child.ExitCode -eq 0 -and $stdout.Wait(100)) {
            return $stdout.Result -split '\r?\n' | Where-Object { $_.Trim() } | Select-Object -First 1
        }
    } catch { }
    finally { $child.Dispose() }
    return $null
}

function Get-NvidiaPerformance {
    param([switch]$Refresh)

    if (!$Refresh -and $script:gpuCacheAge.IsRunning -and $script:gpuCacheAge.Elapsed.TotalSeconds -lt 10) {
        return $script:gpuCache
    }

    $script:gpuCache = $null
    $row = Invoke-NvidiaSmi
    $script:gpuCacheAge.Restart()
    if (!$row) { return $null }
    $parts = $row -split '\s*,\s*'
    if ($parts.Count -lt 6) { return $null }
    $total = Convert-ToNullableNumber $parts[1]
    $used = Convert-ToNullableNumber $parts[2]
    $script:gpuCache = [ordered]@{
        name = $parts[0].Trim()
        memoryTotalMB = $total
        memoryUsedMB = $used
        memoryFreeMB = if ($null -ne $total -and $null -ne $used) { [math]::Round($total - $used, 2) } else { $null }
        usagePercent = Convert-ToNullableNumber $parts[3]
        temperatureC = Convert-ToNullableNumber $parts[4]
        powerW = Convert-ToNullableNumber $parts[5]
    }
    return $script:gpuCache
}

function Get-TopProcessSnapshot {
    $processes = @(Get-Process -ErrorAction SilentlyContinue)
    try {
        foreach ($process in @($processes | Sort-Object -Property WorkingSet64 -Descending | Select-Object -First 8)) {
            try {
                $privateMB = $null
                try { $privateMB = [math]::Round(([double]$process.PrivateMemorySize64 / 1MB), 1) } catch { }
                [ordered]@{
                    name = $process.ProcessName
                    id = $process.Id
                    workingSetMB = [math]::Round(([double]$process.WorkingSet64 / 1MB), 1)
                    privateMB = $privateMB
                }
            } catch { }
        }
    } finally {
        foreach ($process in $processes) { if ($process -is [IDisposable]) { $process.Dispose() } }
    }
}

function Get-PerformanceSnapshot {
    param([switch]$RefreshGpu)

    $counters = Get-PerformanceCounters
    $memory = Get-PerformanceMemory
    if ($memory.TotalBytes -le 0 -or $memory.CommitLimitBytes -le 0 -or $memory.AvailableBytes -gt $memory.TotalBytes) {
        throw 'Windows returned invalid physical memory or commit totals.'
    }
    $usedBytes = $memory.TotalBytes - $memory.AvailableBytes

    return [ordered]@{
        timestamp = [DateTime]::UtcNow.ToString('o')
        cpu = [ordered]@{
            usagePercent = $counters.CpuPercent
            logicalProcessors = [Environment]::ProcessorCount
        }
        memory = [ordered]@{
            totalMB = [math]::Round($memory.TotalBytes / 1MB)
            availableMB = [math]::Round($memory.AvailableBytes / 1MB)
            usedMB = [math]::Round($usedBytes / 1MB)
            usagePercent = [math]::Round(($usedBytes / $memory.TotalBytes) * 100, 1)
        }
        commit = [ordered]@{
            usedMB = [math]::Round($memory.CommitUsedBytes / 1MB)
            limitMB = [math]::Round($memory.CommitLimitBytes / 1MB)
            usagePercent = [math]::Round(($memory.CommitUsedBytes / $memory.CommitLimitBytes) * 100, 1)
        }
        paging = [ordered]@{
            pagefileUsagePercent = $counters.PagefilePercent
            pagesPerSecond = $counters.PagesPerSecond
            modifiedMB = if ($null -ne $counters.ModifiedBytes) { [math]::Round($counters.ModifiedBytes / 1MB, 1) } else { $null }
            pagedPoolMB = [math]::Round($memory.PagedBytes / 1MB, 1)
            nonpagedPoolMB = [math]::Round($memory.NonpagedBytes / 1MB, 1)
        }
        gpu = Get-NvidiaPerformance -Refresh:$RefreshGpu
        topProcesses = @(Get-TopProcessSnapshot)
    }
}

Export-ModuleMember -Function Get-PerformanceSnapshot, Get-PerformanceStatusNativeSource, New-PerformanceMemoryPressureQuery
