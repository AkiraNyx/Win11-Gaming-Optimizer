Set-StrictMode -Version Latest

$script:memoryPressurePolicy = @{
    UsageThreshold = 0.50
    RecoveryMargin = 384MB
    CommitWarningRatio = 0.90
    CommitWarningHeadroom = 1GB
    CommitHighRatio = 0.95
    CommitHighHeadroom = 512MB
    MinimumResidentFileCache = 512MB
}

function Initialize-QuickOptimizationNative {
    param([string]$PerformanceSource)

    if ('Win11Optimizer.QuickNative' -as [type]) { return }
    $source = @'
namespace Win11Optimizer {
    using System;
    using System.Collections.Generic;
    using System.ComponentModel;
    using System.Runtime.InteropServices;
    using System.Security.Principal;
    using System.Text;
    using Microsoft.Win32.SafeHandles;

    public static class QuickNative {
        [StructLayout(LayoutKind.Sequential)]
        private struct MemoryStatus {
            public uint Length, Load;
            public ulong Total, Available, TotalPage, AvailablePage, TotalVirtual, AvailableVirtual, ExtendedVirtual;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct FileTime {
            public uint Low, High;
            public long Ticks { get { return ((long)High << 32) | Low; } }
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct PowerState {
            public uint Version, Control, State;
        }
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct ProcessEntry {
            public uint Size, Usage;
            public int Pid;
            public UIntPtr DefaultHeap;
            public uint Module, Threads;
            public int ParentId, BasePriority;
            public uint Flags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string Name;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessMemory {
            public uint Size, PageFaults;
            public UIntPtr PeakWorkingSet, WorkingSet, PeakPagedPool, PagedPool,
                PeakNonpagedPool, NonpagedPool, Pagefile, PeakPagefile;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct Luid {
            public uint Low;
            public int High;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct TokenPrivileges {
            public uint Count;
            public Luid Id;
            public uint Attributes;
        }

        private const int ThreadMemoryPriority = 0;
        private const int ProcessPowerThrottling = 4;
        private const int ProcessProtectionLevelInfo = 7;
        private const uint ProtectionLevelNone = 0xFFFFFFFE;
        private const uint ExecutionSpeed = 1;
        private const uint NormalMemory = 5;
        private const uint BelowNormalMemory = 4;
        private const uint QueryProcessAccess = 0x00100000 | 0x1000;
        private const uint ProcessAccess = 0x00100000 | 0x1000 | 0x0200;
        private const uint ProcessSetQuota = 0x0100;
        private const uint ThreadAccess = 0x00100000 | 0x0800 | 0x0020;
        private const uint TokenQuery = 0x0008;
        private const uint TokenAdjustPrivileges = 0x0020;
        private const uint PrivilegeEnabled = 0x0002;
        private const uint WaitSignaled = 0;
        private const uint WaitTimeout = 258;
        private const int NoMoreFiles = 18;
        private const int InvalidParameter = 87;
        private const uint ProcessSnapshot = 2;

        private delegate bool EnumWindow(IntPtr window, IntPtr parameter);
        [DllImport("user32.dll")] private static extern bool EnumWindows(EnumWindow callback, IntPtr parameter);
        [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, EnumWindow callback, IntPtr parameter);
        [DllImport("user32.dll")] private static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] private static extern bool IsIconic(IntPtr window);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr window, StringBuilder name, int size);
        [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out int pid);
        [DllImport("kernel32.dll")] private static extern bool GetSystemTimes(out FileTime idle, out FileTime kernel, out FileTime user);
        [DllImport("kernel32.dll")] private static extern ushort GetActiveProcessorGroupCount();
        [DllImport("kernel32.dll")] private static extern bool GlobalMemoryStatusEx(ref MemoryStatus status);
        [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] private static extern int GetCurrentProcessId();
        [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeFileHandle CreateToolhelp32Snapshot(uint flags, uint pid);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool Process32FirstW(SafeFileHandle snapshot, ref ProcessEntry entry);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool Process32NextW(SafeFileHandle snapshot, ref ProcessEntry entry);
        [DllImport("kernel32.dll")] private static extern bool ProcessIdToSessionId(int pid, out uint sessionId);
        [DllImport("kernel32.dll")] private static extern bool IsProcessCritical(SafeProcessHandle process, out bool critical);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] private static extern bool QueryFullProcessImageName(SafeProcessHandle process, uint flags, StringBuilder path, ref uint size);
        [DllImport("kernel32.dll")] private static extern bool K32GetProcessMemoryInfo(SafeProcessHandle process, ref ProcessMemory memory, uint size);
        [DllImport("kernel32.dll")] private static extern bool K32EmptyWorkingSet(SafeProcessHandle process);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetSystemFileCacheSize(UIntPtr minimum, UIntPtr maximum, uint flags);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeProcessHandle OpenProcess(uint access, bool inherit, int pid);
        [DllImport("kernel32.dll")] private static extern bool GetProcessTimes(SafeProcessHandle process, out FileTime created, out FileTime exited, out FileTime kernel, out FileTime user);
        [DllImport("kernel32.dll")] private static extern uint WaitForSingleObject(SafeHandle handle, uint milliseconds);
        [DllImport("advapi32.dll")] private static extern bool OpenProcessToken(SafeProcessHandle process, uint access, out IntPtr token);
        [DllImport("advapi32.dll", SetLastError = true)] private static extern bool OpenProcessToken(IntPtr process, uint access, out SafeAccessTokenHandle token);
        [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool LookupPrivilegeValue(string system, string name, out Luid id);
        [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(SafeAccessTokenHandle token, bool disableAll,
            ref TokenPrivileges state, uint size, out TokenPrivileges previous, out uint returnSize);
        [DllImport("advapi32.dll", SetLastError = true)] private static extern bool AdjustTokenPrivileges(SafeAccessTokenHandle token, bool disableAll,
            ref TokenPrivileges state, uint size, IntPtr previous, IntPtr returnSize);
        [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeWaitHandle OpenThread(uint access, bool inherit, int tid);
        [DllImport("kernel32.dll")] private static extern bool GetThreadTimes(SafeWaitHandle thread, out FileTime created, out FileTime exited, out FileTime kernel, out FileTime user);
        [DllImport("kernel32.dll")] private static extern int GetProcessIdOfThread(SafeWaitHandle thread);
        [DllImport("kernel32.dll")] private static extern bool GetThreadInformation(SafeWaitHandle thread, int information, out uint value, uint size);
        [DllImport("kernel32.dll")] private static extern bool SetThreadInformation(SafeWaitHandle thread, int information, ref uint value, uint size);
        [DllImport("kernel32.dll", EntryPoint = "GetProcessInformation")] private static extern bool ReadPower(SafeProcessHandle process, int information, ref PowerState value, uint size);
        [DllImport("kernel32.dll", EntryPoint = "GetProcessInformation")] private static extern bool ReadProtectionLevel(SafeProcessHandle process, int information, out uint level, uint size);
        [DllImport("kernel32.dll", EntryPoint = "SetProcessInformation")] private static extern bool WritePower(SafeProcessHandle process, int information, ref PowerState value, uint size);

        public static int ForegroundWindowOwner() {
            IntPtr foreground = GetForegroundWindow();
            int foregroundPid;
            return foreground != IntPtr.Zero && GetWindowThreadProcessId(foreground, out foregroundPid) != 0 ? foregroundPid : 0;
        }

        public static int[] VisibleWindowOwners() {
            int foregroundPid = ForegroundWindowOwner();
            if (foregroundPid == 0) return null;
            var owners = new HashSet<int> { foregroundPid };
            var windowClass = new StringBuilder(64);
            if (!EnumWindows(delegate(IntPtr window, IntPtr unused) {
                int pid;
                if (!IsWindowVisible(window) || IsIconic(window) || GetWindowThreadProcessId(window, out pid) == 0) return true;
                owners.Add(pid);
                if (GetClassName(window, windowClass, windowClass.Capacity) != 0 && windowClass.ToString() == "ApplicationFrameWindow") {
                    // The system frame can host a window owned by a separate application process.
                    EnumChildWindows(window, delegate(IntPtr child, IntPtr unusedChild) {
                        int appPid;
                        if (IsWindowVisible(child) && GetWindowThreadProcessId(child, out appPid) != 0) owners.Add(appPid);
                        return true;
                    }, IntPtr.Zero);
                }
                return true;
            }, IntPtr.Zero)) return null;
            var result = new int[owners.Count];
            owners.CopyTo(result);
            return result;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct IoCounters {
            public ulong Reads, Writes, Other, ReadBytes, WriteBytes, OtherBytes;
        }
        [DllImport("kernel32.dll")]
        private static extern bool GetProcessIoCounters(SafeProcessHandle process, out IoCounters counters);

        public sealed class ProcessSample {
            public ulong? TransferBytes;
            public int Id, ParentId;
            public long SessionId = -1;
            public string Name, ImagePath, Protection;
            public long CreatedAt;
            public ulong WorkingSet;
            public double Cpu;
        }

        public static ProcessSample[] SampleProcesses(uint session, string userSid) {
            var result = new List<ProcessSample>();
            long startedAt = DateTime.UtcNow.ToFileTimeUtc();
            using (var snapshot = CreateToolhelp32Snapshot(ProcessSnapshot, 0)) {
                if (snapshot.IsInvalid) throw new Win32Exception();
                var entry = new ProcessEntry { Size = (uint)Marshal.SizeOf(typeof(ProcessEntry)) };
                if (!Process32FirstW(snapshot, ref entry)) throw new Win32Exception();
                var image = new StringBuilder(32768);
                do {
                    var row = new ProcessSample { Id = entry.Pid, ParentId = entry.ParentId, Name = entry.Name, Protection = "unverified" };
                    result.Add(row);
                    uint actualSession;
                    if (entry.Pid <= 4) row.Protection = "system";
                    else if (ProcessIdToSessionId(entry.Pid, out actualSession)) {
                        row.SessionId = actualSession;
                        if (actualSession != session) row.Protection = "other-session";
                        else ReadInteractiveProcess(row, userSid, image, startedAt);
                    }
                } while (Process32NextW(snapshot, ref entry));
                int error = Marshal.GetLastWin32Error();
                if (error != NoMoreFiles) throw new Win32Exception(error);
            }
            return result.ToArray();
        }

        private static void ReadInteractiveProcess(ProcessSample row, string userSid, StringBuilder image, long startedAt) {
            using (var process = OpenProcess(QueryProcessAccess, false, row.Id)) {
                FileTime created, exited, kernel, user;
                if (process.IsInvalid || !GetProcessTimes(process, out created, out exited, out kernel, out user) || created.Ticks > startedAt) return;
                row.CreatedAt = created.Ticks;
                string actualUser = ReadOwnerSid(process);
                if (actualUser == null) return;
                if (actualUser != userSid) { row.Protection = "other-user"; return; }
                bool critical;
                if (!IsProcessCritical(process, out critical)) return;
                if (critical) { row.Protection = "system"; return; }
                uint protectionLevel;
                if (!ReadProtectionLevel(process, ProcessProtectionLevelInfo, out protectionLevel, 4)) return;
                if (protectionLevel != ProtectionLevelNone) { row.Protection = "protected-process"; return; }
                uint capacity = (uint)image.Capacity;
                if (!QueryFullProcessImageName(process, 0, image, ref capacity)) return;
                string imagePath = image.ToString();
                var memory = new ProcessMemory { Size = (uint)Marshal.SizeOf(typeof(ProcessMemory)) };
                if (!K32GetProcessMemoryInfo(process, ref memory, memory.Size) || WaitForSingleObject(process, 0) != WaitTimeout) return;
                row.ImagePath = imagePath;
                row.WorkingSet = memory.WorkingSet.ToUInt64();
                IoCounters io;
                if (GetProcessIoCounters(process, out io)) row.TransferBytes = io.ReadBytes + io.WriteBytes;
                row.Cpu = (kernel.Ticks + user.Ticks) / (double)TimeSpan.TicksPerSecond;
                row.Protection = null;
            }
        }

        private static string ReadOwnerSid(SafeProcessHandle process) {
            IntPtr token;
            if (!OpenProcessToken(process, TokenQuery, out token)) return null;
            try {
                using (var identity = new WindowsIdentity(token)) {
                    var sid = identity.User;
                    return sid == null ? null : sid.Value;
                }
            } catch (System.Security.SecurityException) { return null; }
            catch (UnauthorizedAccessException) { return null; }
            finally { CloseHandle(token); }
        }

        private static bool IsCurrentUser(string userSid) {
            using (var identity = WindowsIdentity.GetCurrent()) {
                return identity.User != null && identity.User.Value == userSid;
            }
        }

        private static bool IsUnprotectedProcess(SafeProcessHandle process) {
            bool critical;
            uint protectionLevel;
            return IsProcessCritical(process, out critical) && !critical
                && ReadProtectionLevel(process, ProcessProtectionLevelInfo, out protectionLevel, 4)
                && protectionLevel == ProtectionLevelNone;
        }

        public static bool TryTrimWorkingSet(int pid, long createdAt, string userSid, int expectedForeground, Action beforeMutation) {
            if (beforeMutation == null) throw new ArgumentNullException("beforeMutation");
            if (pid <= 4 || pid == GetCurrentProcessId() || createdAt <= 0 || !IsCurrentUser(userSid)
                || expectedForeground == 0 || expectedForeground == pid || ForegroundWindowOwner() != expectedForeground) return false;
            uint targetSession, workerSession;
            if (!ProcessIdToSessionId(GetCurrentProcessId(), out workerSession) || workerSession == 0
                || !ProcessIdToSessionId(pid, out targetSession) || targetSession != workerSession) return false;

            using (var process = OpenProcess(QueryProcessAccess | ProcessSetQuota, false, pid)) {
                FileTime created, exited, kernel, user;
                if (process.IsInvalid || WaitForSingleObject(process, 0) != WaitTimeout
                    || !GetProcessTimes(process, out created, out exited, out kernel, out user) || created.Ticks != createdAt
                    || ReadOwnerSid(process) != userSid || !IsUnprotectedProcess(process)) return false;
                beforeMutation();
                return ForegroundWindowOwner() == expectedForeground && WaitForSingleObject(process, 0) == WaitTimeout && K32EmptyWorkingSet(process);
            }
        }

        public static bool TryFlushSystemFileCache(int expectedForeground, Action beforeMutation) {
            if (beforeMutation == null) throw new ArgumentNullException("beforeMutation");
            if (expectedForeground <= 0 || ForegroundWindowOwner() != expectedForeground) return false;
            Luid quotaPrivilege;
            if (!LookupPrivilegeValue(null, "SeIncreaseQuotaPrivilege", out quotaPrivilege))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            SafeAccessTokenHandle token;
            if (!OpenProcessToken(GetCurrentProcess(), TokenQuery | TokenAdjustPrivileges, out token))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            using (token) {
                var enabled = new TokenPrivileges { Count = 1, Id = quotaPrivilege, Attributes = PrivilegeEnabled };
                TokenPrivileges previous;
                uint previousSize;
                bool adjusted = AdjustTokenPrivileges(token, false, ref enabled, (uint)Marshal.SizeOf(typeof(TokenPrivileges)), out previous, out previousSize);
                int error = Marshal.GetLastWin32Error();
                if (!adjusted) throw new Win32Exception(error);
                try {
                    if (error != 0) throw new Win32Exception(error);
                    beforeMutation();
                    var flush = new UIntPtr(UIntPtr.Size == 8 ? UInt64.MaxValue : UInt32.MaxValue);
                    if (ForegroundWindowOwner() != expectedForeground) return false;
                    if (!SetSystemFileCacheSize(flush, flush, 0)) throw new Win32Exception(Marshal.GetLastWin32Error());
                    return true;
                } finally {
                    if (previous.Count != 0) {
                        bool restored = AdjustTokenPrivileges(token, false, ref previous, 0, IntPtr.Zero, IntPtr.Zero);
                        int restoreError = Marshal.GetLastWin32Error();
                        if (!restored || restoreError != 0) throw new InvalidOperationException("Unable to restore the file cache privilege (Windows error " + restoreError + ").");
                    }
                }
            }
        }

        public sealed class LoadSample {
            public long CpuTotal, CpuIdle;
            public ulong? MemoryTotal, MemoryAvailable;
            public bool UsesProcessorGroups;
        }

        public static LoadSample SampleLoad() {
            var result = new LoadSample { UsesProcessorGroups = GetActiveProcessorGroupCount() > 1 };
            FileTime idle, kernel, user;
            if (!result.UsesProcessorGroups && GetSystemTimes(out idle, out kernel, out user)) {
                result.CpuIdle = idle.Ticks;
                result.CpuTotal = kernel.Ticks + user.Ticks;
            }
            var memory = new MemoryStatus { Length = (uint)Marshal.SizeOf(typeof(MemoryStatus)) };
            if (GlobalMemoryStatusEx(ref memory)) {
                result.MemoryTotal = memory.Total;
                result.MemoryAvailable = memory.Available;
            }
            return result;
        }

        private static bool IsExited(SafeHandle handle) {
            return WaitForSingleObject(handle, 0) == WaitSignaled;
        }

        private static uint ReadThreadMemory(SafeWaitHandle thread) {
            uint value;
            return GetThreadInformation(thread, ThreadMemoryPriority, out value, 4) ? value : 0;
        }

        private static bool ReadPowerState(SafeProcessHandle process, out PowerState value) {
            value = new PowerState { Version = 1 };
            return ReadPower(process, ProcessPowerThrottling, ref value, 12);
        }

        private static bool IsCpuSystemManaged(SafeProcessHandle process) {
            PowerState power;
            return ReadPowerState(process, out power) && power.Control == 0 && power.State == 0;
        }

        private static bool RestoreCpu(SafeProcessHandle process) {
            uint state = WaitForSingleObject(process, 0);
            if (state != WaitTimeout) return state == WaitSignaled;
            PowerState power;
            if (!ReadPowerState(process, out power)) return IsExited(process);
            // Leave policies that no longer match the adjustment alone.
            if (power.Control != ExecutionSpeed || power.State != ExecutionSpeed) return true;
            var automatic = new PowerState { Version = 1 };
            return (WritePower(process, ProcessPowerThrottling, ref automatic, 12) && IsCpuSystemManaged(process)) || IsExited(process);
        }

        private static bool RestoreThreadMemory(SafeWaitHandle thread) {
            uint state = WaitForSingleObject(thread, 0);
            if (state != WaitTimeout) return state == WaitSignaled;
            uint current = ReadThreadMemory(thread);
            if (current == 0) return IsExited(thread);
            if (current != BelowNormalMemory) return true;
            uint original = NormalMemory;
            return (SetThreadInformation(thread, ThreadMemoryPriority, ref original, 4) && ReadThreadMemory(thread) == original) || IsExited(thread);
        }

        public static bool RecoverAdjustment(int pid, long processCreatedAt, string userSid, int tid, long threadCreatedAt) {
            if (pid <= 4 || processCreatedAt <= 0 || tid < 0 || (tid == 0 ? threadCreatedAt != 0 : threadCreatedAt <= 0)
                || String.IsNullOrEmpty(userSid)) return false;
            if (!IsCurrentUser(userSid)) return false;

            using (var process = OpenProcess(tid == 0 ? ProcessAccess : QueryProcessAccess, false, pid)) {
                if (process.IsInvalid) return Marshal.GetLastWin32Error() == InvalidParameter;
                uint processState = WaitForSingleObject(process, 0);
                if (processState != WaitTimeout) return processState == WaitSignaled;
                FileTime created, exited, kernel, user;
                if (!GetProcessTimes(process, out created, out exited, out kernel, out user)) return IsExited(process);
                if (created.Ticks != processCreatedAt) return true;

                uint targetSession, workerSession;
                if (ReadOwnerSid(process) != userSid || !ProcessIdToSessionId(pid, out targetSession)
                    || !ProcessIdToSessionId(GetCurrentProcessId(), out workerSession) || targetSession != workerSession
                    || !IsUnprotectedProcess(process)) return IsExited(process);
                if (tid == 0) return RestoreCpu(process);

                using (var thread = OpenThread(ThreadAccess, false, tid)) {
                    if (thread.IsInvalid) return Marshal.GetLastWin32Error() == InvalidParameter;
                    if (IsExited(thread) || IsExited(process)) return true;
                    int threadPid = GetProcessIdOfThread(thread);
                    if (threadPid == 0) return IsExited(thread);
                    if (threadPid != pid) return true;
                    if (!GetThreadTimes(thread, out created, out exited, out kernel, out user)) return IsExited(thread);
                    if (created.Ticks != threadCreatedAt) return true;
                    return RestoreThreadMemory(thread);
                }
            }
        }

        public sealed class Target : IDisposable {
            private readonly SafeProcessHandle handle;
            private readonly List<SafeWaitHandle> memoryThreads = new List<SafeWaitHandle>();
            private readonly int pid;
            private bool changedCpu;
            public bool Alive { get { return WaitForSingleObject(handle, 0) == WaitTimeout; } }
            public bool CpuApplied { get; private set; }
            public bool MemoryApplied { get; private set; }
            public int AppliedThreadCount { get { return memoryThreads.Count; } }

            private Target(SafeProcessHandle handle, int pid) { this.handle = handle; this.pid = pid; }

            public static Target Open(int pid, long createdAt, string userSid) {
                SafeProcessHandle process = OpenProcess(ProcessAccess, false, pid);
                try {
                    FileTime created, exited, kernel, user;
                    if (process.IsInvalid || !GetProcessTimes(process, out created, out exited, out kernel, out user) || created.Ticks != createdAt) return null;
                    if (ReadOwnerSid(process) != userSid || !IsUnprotectedProcess(process)) return null;
                    var target = new Target(process, pid);
                    process = null;
                    return target;
                } finally { if (process != null) process.Dispose(); }
            }

            public uint ReadThreadMemoryPriority(int tid) {
                using (var thread = OpenThread(ThreadAccess, false, tid)) {
                    if (thread.IsInvalid || GetProcessIdOfThread(thread) != pid || !Alive) return 0;
                    return ReadThreadMemory(thread);
                }
            }

            public bool IsCpuSystemManaged() {
                return QuickNative.IsCpuSystemManaged(handle);
            }

            public void Apply(bool cpu, int[] threadIds, Action beforeMutation, Action<int, long> beforeRecord) {
                if (pid != GetCurrentProcessId()) throw new InvalidOperationException("External scheduling requires the current foreground owner.");
                Apply(cpu, threadIds, beforeMutation, beforeRecord, 0);
            }

            private bool CanAdjust(int expectedForeground) {
                if (expectedForeground == 0) return pid == GetCurrentProcessId();
                return ForegroundWindowOwner() == expectedForeground;
            }

            public bool Apply(bool cpu, int[] threadIds, Action beforeMutation, Action<int, long> beforeRecord, int expectedForeground) {
                if (!Alive || expectedForeground == pid) return false;
                PowerState power;
                if (cpu && IsCpuSystemManaged()) {
                    var eco = new PowerState { Version = 1, Control = ExecutionSpeed, State = ExecutionSpeed };
                    if (beforeMutation != null) beforeMutation();
                    if (beforeRecord != null) beforeRecord(0, 0);
                    if (Alive && IsCpuSystemManaged()) {
                        if (!CanAdjust(expectedForeground)) return false;
                        changedCpu = WritePower(handle, ProcessPowerThrottling, ref eco, 12);
                        CpuApplied = changedCpu && ReadPowerState(handle, out power) && power.Control == eco.Control && power.State == eco.State;
                        if (changedCpu && !CpuApplied) throw new InvalidOperationException("Unable to verify process EcoQoS");
                    }
                }
                // Process memory priority is inherited by new children. Live thread hints stay on their original threads.
                foreach (int tid in threadIds) {
                    if (memoryThreads.Count >= 8) break;
                    SafeWaitHandle thread = OpenThread(ThreadAccess, false, tid);
                    try {
                        uint value = BelowNormalMemory;
                        if (thread.IsInvalid || GetProcessIdOfThread(thread) != pid || !Alive
                            || ReadThreadMemory(thread) != NormalMemory) continue;
                        FileTime created = default(FileTime), exited, kernel, user;
                        if (beforeRecord != null && (!GetThreadTimes(thread, out created, out exited, out kernel, out user) || created.Ticks <= 0)) continue;
                        if (beforeMutation != null) beforeMutation();
                        if (beforeRecord != null) beforeRecord(tid, created.Ticks);
                        if (!Alive || ReadThreadMemory(thread) != NormalMemory) continue;
                        if (!CanAdjust(expectedForeground)) return false;
                        if (!SetThreadInformation(thread, ThreadMemoryPriority, ref value, 4)) continue;
                        memoryThreads.Add(thread);
                        MemoryApplied = ReadThreadMemory(thread) == value;
                        thread = null;
                        if (!MemoryApplied) throw new InvalidOperationException("Unable to verify thread memory priority");
                    } finally { if (thread != null) thread.Dispose(); }
                }
                return true;
            }

            public bool RestoreCpuAdjustment() {
                if (changedCpu) changedCpu = !RestoreCpu(handle);
                return !changedCpu;
            }

            public bool RestoreMemoryAdjustment() {
                for (int i = memoryThreads.Count - 1; i >= 0; i--) {
                    SafeWaitHandle thread = memoryThreads[i];
                    if (!RestoreThreadMemory(thread)) continue;
                    thread.Dispose();
                    memoryThreads.RemoveAt(i);
                }
                return memoryThreads.Count == 0;
            }

            public bool Restore() {
                bool cpuRestored = RestoreCpuAdjustment();
                return RestoreMemoryAdjustment() && cpuRestored;
            }

            public void Dispose() {
                foreach (var thread in memoryThreads) thread.Dispose();
                handle.Dispose();
            }
        }
    }
}
'@
    Add-Type -ErrorAction Stop -TypeDefinition ($PerformanceSource + [Environment]::NewLine + $source)
}

function Get-QuickMemoryDiagnostics($Before, $After) {
    $policy = $script:memoryPressurePolicy
    $total = if ($After['MemoryTotal'] -gt 0) { $After['MemoryTotal'] }
    $available = if ($null -ne $total -and $null -ne $After['MemoryAvailable'] -and
        $After['MemoryAvailable'] -ge 0 -and $After['MemoryAvailable'] -le $total) { $After['MemoryAvailable'] }
    $previousAvailable = if ($Before['MemoryTotal'] -gt 0 -and $null -ne $Before['MemoryAvailable'] -and
        $Before['MemoryAvailable'] -ge 0 -and $Before['MemoryAvailable'] -le $Before['MemoryTotal']) { $Before['MemoryAvailable'] }
    $threshold = if ($null -ne $total) { $total * (1 - $policy.UsageThreshold) }
    $recoveryThreshold = if ($null -ne $threshold) { $threshold + $policy.RecoveryMargin }
    $lowMemory = if ($After['LowMemory'] -is [bool]) { $After['LowMemory'] }
    $pagesIn = $After['PagesInputPerSecond']
    $pagesOut = $After['PagesOutputPerSecond']
    $paired = $null -ne $available -and $null -ne $previousAvailable -and $Before['MemoryTotal'] -eq $total

    $physicalLevel = 'warning'
    if (!$paired) {
        $physicalLevel = 'unknown'
        $physicalReason = 'sample-incomplete'
    } elseif ($available -lt $threshold) {
        $physicalLevel = 'high'
        $physicalReason = 'usage-above-half'
    } elseif ($lowMemory -eq $true) {
        $physicalReason = 'windows-low'
    } elseif ($available -lt $recoveryThreshold -and $previousAvailable -lt $recoveryThreshold -and
        $pagesIn -gt 0 -and $pagesOut -gt 0) {
        # Page transfers support a warning near the threshold, but can also come from file-backed activity.
        $physicalReason = 'near-threshold-page-activity'
    } else {
        $physicalLevel = 'normal'
        $physicalReason = 'available'
    }

    $charge = if ($null -ne $After['CommitCharge'] -and $After['CommitCharge'] -ge 0) { $After['CommitCharge'] }
    $limit = if ($After['CommitLimit'] -gt 0) { $After['CommitLimit'] }
    $headroom = $null
    $usage = $null
    $commitLevel = 'unknown'
    if ($null -ne $charge -and $charge -ge 0 -and $limit -gt 0) {
        $headroom = $limit - $charge
        $usage = $charge / $limit
        $commitLevel = if ($headroom -le 0 -or ($usage -ge $policy.CommitHighRatio -and $headroom -le $policy.CommitHighHeadroom)) { 'high' }
            elseif ($usage -ge $policy.CommitWarningRatio -or $headroom -le $policy.CommitWarningHeadroom) { 'warning' }
            else { 'normal' }
    }

    return [ordered]@{
        physicalLevel = $physicalLevel
        physicalReason = $physicalReason
        totalBytes = $total
        availableBytes = $available
        previousAvailableBytes = $previousAvailable
        availableRatio = if ($null -ne $available) { $available / $total } else { $null }
        thresholdBytes = $threshold
        recoveryThresholdBytes = $recoveryThreshold
        lowMemory = $lowMemory
        pagesInputPerSecond = $pagesIn
        pagesOutputPerSecond = $pagesOut
        fileCacheResidentBytes = $After['FileCacheResidentBytes']
        standbyBytes = $After['StandbyBytes']
        nonpagedBytes = $After['NonpagedBytes']
        commitLevel = $commitLevel
        commitChargeBytes = $charge
        commitLimitBytes = $limit
        commitHeadroomBytes = $headroom
        commitUsageRatio = $usage
        eligibleProcessCount = $null
    }
}

function Test-QuickMemoryRelief($Memory) {
    return $null -ne $Memory.availableBytes -and $Memory.availableBytes -ge $Memory.recoveryThresholdBytes -and $Memory.lowMemory -ne $true
}

function Test-QuickFileCachePressure($Memory) {
    return $Memory.physicalLevel -eq 'high' -and $Memory.lowMemory -eq $true -and
        $Memory.fileCacheResidentBytes -ge $script:memoryPressurePolicy.MinimumResidentFileCache
}

function Get-QuickOptimizationPressure {
    param([Collections.IDictionary]$Before, [Collections.IDictionary]$After)

    $cpu = $null
    if ($After['UsesProcessorGroups']) {
        if ($null -ne $After['CpuPercent'] -and $After['CpuPercent'] -ge 0 -and $After['CpuPercent'] -le 100) {
            $cpu = $After['CpuPercent']
        }
    } elseif ($null -ne $Before['CpuIdle'] -and $null -ne $After['CpuIdle']) {
        $total = $After['CpuTotal'] - $Before['CpuTotal']
        $idle = $After['CpuIdle'] - $Before['CpuIdle']
        if ($Before['CpuTotal'] -gt 0 -and $total -gt 0 -and $idle -ge 0 -and $idle -le $total) {
            $cpu = 100 * (1 - ($idle / $total))
        }
    }
    $memory = Get-QuickMemoryDiagnostics $Before $After

    return [ordered]@{
        cpuPercent = if ($null -eq $cpu) { $null } else { [math]::Round($cpu, 1) }
        availableMB = if ($null -ne $memory.availableBytes) { [int][math]::Floor($memory.availableBytes / 1MB) } else { $null }
        memorySampleAvailable = $memory.physicalLevel -ne 'unknown'
        cpuPressure = $null -ne $cpu -and $cpu -ge 80
        memoryPressure = $memory.physicalLevel -eq 'high'
        memoryDiagnostics = $memory
    }
}

function Get-QuickOptimizationLoad {
    param($MemoryQuery)

    $load = [Win11Optimizer.QuickNative]::SampleLoad()
    $metrics = if ($MemoryQuery) { $MemoryQuery.Read() }
    return [ordered]@{
        UsesProcessorGroups = $load.UsesProcessorGroups
        CpuTotal = $load.CpuTotal
        CpuIdle = $load.CpuIdle
        CpuPercent = if ($metrics) { $metrics.CpuPercent } else { $null }
        MemoryTotal = $load.MemoryTotal
        MemoryAvailable = $load.MemoryAvailable
        LowMemory = if ($metrics) { $metrics.LowMemory } else { $null }
        PagesInputPerSecond = if ($metrics) { $metrics.PagesInputPerSecond } else { $null }
        PagesOutputPerSecond = if ($metrics) { $metrics.PagesOutputPerSecond } else { $null }
        CommitCharge = if ($metrics) { $metrics.CommitUsedBytes } else { $null }
        CommitLimit = if ($metrics) { $metrics.CommitLimitBytes } else { $null }
        FileCacheResidentBytes = if ($metrics) { $metrics.FileCacheResidentBytes } else { $null }
        StandbyBytes = if ($metrics) { $metrics.StandbyBytes } else { $null }
        NonpagedBytes = if ($metrics) { $metrics.NonpagedBytes } else { $null }
    }
}

function Enter-QuickOptimizationGate {
    param([Parameter(Mandatory)][string]$ReportPath)

    $gatePath = "$ReportPath.gate"
    try {
        $gate = [IO.File]::Open($gatePath, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    } catch [IO.IOException] {
        if ([IO.File]::Exists($gatePath)) { return $false }
        throw
    }
    try {
        $claim = [Text.Encoding]::ASCII.GetBytes('apply')
        $gate.Write($claim, 0, $claim.Length)
        $gate.Flush($true)
    } finally { $gate.Dispose() }

    [IO.File]::WriteAllText("$ReportPath.active.tmp", 'apply')
    [IO.File]::Move("$ReportPath.active.tmp", "$ReportPath.active")
    return $true
}

function Get-QuickOptimizationSnapshot {
    param([uint32]$SessionId, [string]$UserSid)
    [Win11Optimizer.QuickNative]::SampleProcesses($SessionId, $UserSid)
}

function Add-QuickOptimizationTreeProtection {
    param([int[]]$Roots, [hashtable]$Children, [hashtable]$Protected, [string]$Reason)

    $pending = [Collections.Generic.Queue[int]]::new()
    $visited = [Collections.Generic.HashSet[int]]::new()
    foreach ($id in $Roots) { $pending.Enqueue($id) }
    while ($pending.Count -gt 0) {
        $id = $pending.Dequeue()
        if (!$visited.Add($id)) { continue }
        if (!$Protected.ContainsKey($id)) { $Protected[$id] = $Reason }
        if ($Children.ContainsKey($id)) {
            foreach ($child in $Children[$id]) { $pending.Enqueue($child) }
        }
    }
}

function Get-QuickOptimizationProtection {
    param($Processes, [int[]]$ActiveProcessIds, [int[]]$ToolProcessIds)

    $byId = @{}
    $protected = @{}
    $groupDirectory = @{}
    $directories = @{}
    $children = @{}
    $verifiedParents = @{}
    $infrastructure = [Collections.Generic.List[int]]::new()
    $windowsRoot = [Environment]::GetFolderPath('Windows').TrimEnd('\') + '\'
    $desktopLauncher = $windowsRoot + 'explorer.exe'
    $securityPath = '\\(?:Windows Defender(?: Advanced Threat Protection)?|Microsoft Defender|Microsoft\.SecHealthUI_[^\\]+|MicrosoftWindows\.Client\.[^\\]+|Microsoft\.Windows\.[^\\]+|Microsoft\.AAD\.BrokerPlugin_[^\\]+)\\'
    $securityVendor = '(?:^|[\\. _-])(?:mcafee|norton|avast|avg|eset|bitdefender|kaspersky|crowdstrike|sentinelone|malwarebytes|sophos|fortinet|cylance|trellix|palo alto networks|cisco secure client)(?:[\\. _-]|$)'
    $securityProcess = '^(?:mfe[a-z0-9]+|mcuicnt|mcshield|securityhealthsystray|msmpeng|nissrv|mssense)\.exe$'
    $proxyPath = '(?:^|[\\. _-])(?:clash(?:[ _-]?(?:party|verge|meta|nyanpasu))?|mihomo|sing[ _-]?box|tailscale(?:d|-ipn)?|wireguard|xray|v2ray|hysteria|tuic|trojan(?:-go)?|naiveproxy|openvpn|zerotier(?:-one)?)(?:[\\. _-]|$)'
    $shell = '^(?:cmd|powershell|pwsh|wscript|cscript|WindowsTerminal)\.exe$'

    foreach ($item in $Processes) {
        $id = $item.Id
        $byId[$id] = $item
        if ($item.Protection) { $protected[$id] = $item.Protection; continue }
        if ($item.CreatedAt -le 0 -or $item.ImagePath -notmatch '^[A-Za-z]:\\') {
            $protected[$id] = 'unverified'
            continue
        }
        if ($item.ImagePath.StartsWith($windowsRoot, [StringComparison]::OrdinalIgnoreCase) -or $item.ImagePath -match $securityPath) {
            $protected[$id] = 'system'
            continue
        }

        if ($item.Name -match $proxyPath -or $item.ImagePath -match $proxyPath -or
            $item.ImagePath -match $securityVendor -or $item.Name -match $securityProcess) { $infrastructure.Add($id) }
        $directory = [IO.Path]::GetDirectoryName($item.ImagePath)
        if (!$directory -or $directory.Length -le 3) { $directory = $item.ImagePath }
        $groupDirectory[$id] = $directory
        if (!$directories.ContainsKey($directory)) { $directories[$directory] = [Collections.Generic.List[int]]::new() }
        $directories[$directory].Add($id)
    }

    foreach ($item in $byId.Values) {
        $parentId = $item.ParentId
        if (!$byId.ContainsKey($parentId) -or $parentId -eq $item.Id) { continue }
        $parent = $byId[$parentId]
        if ($item.CreatedAt -gt 0 -and $parent.CreatedAt -gt $item.CreatedAt) { continue }
        if (!$children.ContainsKey($parentId)) { $children[$parentId] = [Collections.Generic.List[int]]::new() }
        $children[$parentId].Add($item.Id)
        if ($item.CreatedAt -gt 0 -and $parent.CreatedAt -gt 0) { $verifiedParents[$item.Id] = $parentId }
        if ($groupDirectory.ContainsKey($item.Id) -and
            ($parent.SessionId -eq 0 -or $parent.Protection -eq 'protected-process')) { $infrastructure.Add($item.Id) }
    }

    $toolRoots = foreach ($id in $ToolProcessIds) { if ($byId.ContainsKey($id)) { $id } }
    Add-QuickOptimizationTreeProtection @($toolRoots) $children $protected 'optimizer'

    # Group app launchers, visible/audio owners, and their companion processes without tying eligibility to executable names.
    foreach ($group in @(
        @{ Seeds = $infrastructure; Reason = 'infrastructure' },
        @{ Seeds = $ActiveProcessIds; Reason = 'active-app' }
    )) {
        $roots = [Collections.Generic.HashSet[int]]::new()
        $visited = [Collections.Generic.HashSet[int]]::new()
        foreach ($seed in $group.Seeds) {
            if (!$byId.ContainsKey($seed)) { continue }
            [void]$roots.Add($seed)
            $id = $seed
            while ($groupDirectory.ContainsKey($id) -and !$protected.ContainsKey($id) -and $visited.Add($id)) {
                foreach ($sibling in $directories[$groupDirectory[$id]]) {
                    if ($group.Reason -eq 'infrastructure' -or $byId[$sibling].ImagePath -eq $byId[$id].ImagePath) {
                        [void]$roots.Add($sibling)
                    }
                }
                if (!$verifiedParents.ContainsKey($id)) { break }
                $parentId = $verifiedParents[$id]
                if (!$groupDirectory.ContainsKey($parentId) -or $protected.ContainsKey($parentId) -or
                    $byId[$parentId].Name -match $shell) { break }
                [void]$roots.Add($parentId)
                $id = $parentId
            }
        }
        # Explorer launches unrelated apps across the desktop; other protected owners still protect their children.
        $groupRoots = foreach ($id in $roots) {
            if ($byId[$id].ImagePath -ne $desktopLauncher) { $id }
        }
        Add-QuickOptimizationTreeProtection @($groupRoots) $children $protected $group.Reason
    }
    return $protected
}

function Get-QuickOptimizationPlan {
    param($Before, $After, $Pressure, [double]$SampleSeconds, [hashtable]$Protection)

    $previous = @{}
    foreach ($item in $Before) { $previous[$item.Id] = $item }
    $protectedCount = 0
    $entries = [Collections.Generic.List[object]]::new()
    foreach ($item in $After) {
        $baseline = $previous[$item.Id]
        if ($Protection.ContainsKey($item.Id) -or !$baseline -or $baseline.CreatedAt -ne $item.CreatedAt -or $baseline.Protection) {
            $protectedCount++
            continue
        }
        $cpuShare = if ($SampleSeconds -gt 0) { ($item.Cpu - $baseline.Cpu) / $SampleSeconds } else { 0 }
        $cpu = $Pressure.cpuPressure -and $cpuShare -ge 0.35
        $memory = $Pressure.memoryPressure -and $item.WorkingSet -ge 256MB
        if ($cpu -or $memory) {
            $entries.Add([pscustomobject]@{ Process = $item; Baseline = $baseline; Cpu = $cpu; Memory = $memory; CpuShare = $cpuShare })
        }
    }
    return [pscustomobject]@{
        Entries = $entries.ToArray()
        Coverage = [ordered]@{ scanned = $After.Count; protected = $protectedCount; eligible = $entries.Count }
    }
}

function Get-ActiveMemoryThreads {
    param([int]$ProcessId, [long]$CreatedAt)

    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (!$process) { return }
    try {
        if ($process.StartTime.ToFileTimeUtc() -ne $CreatedAt) { return }
        $threads = foreach ($thread in $process.Threads) {
            try { [pscustomobject]@{ Id = $thread.Id; Cpu = $thread.TotalProcessorTime.TotalSeconds } }
            catch [System.ComponentModel.Win32Exception] { }
            catch [System.InvalidOperationException] { }
            finally { $thread.Dispose() }
        }
        # Only confirmed eligible threads count towards the native limit of eight.
        $threads | Sort-Object -Property Cpu -Descending | Select-Object -ExpandProperty Id
    } catch [System.ComponentModel.Win32Exception] { }
    catch [System.InvalidOperationException] { }
    finally { $process.Dispose() }
}

Export-ModuleMember -Function Initialize-QuickOptimizationNative, Get-QuickOptimizationLoad, Get-QuickOptimizationPressure, Test-QuickMemoryRelief, Test-QuickFileCachePressure, Get-QuickOptimizationSnapshot, Get-QuickOptimizationProtection, Get-QuickOptimizationPlan, Get-ActiveMemoryThreads, Enter-QuickOptimizationGate
