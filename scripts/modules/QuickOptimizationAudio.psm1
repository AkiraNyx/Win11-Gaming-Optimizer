Set-StrictMode -Version Latest

function Initialize-QuickOptimizationAudio {
    if ('Win11Optimizer.QuickOptimizationAudio' -as [type]) { return }
    Add-Type -ErrorAction Stop -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.ExceptionServices;
using System.Runtime.InteropServices;
using System.Threading;

namespace Win11Optimizer {
    public static class QuickOptimizationAudio {
        private const int AllDataFlows = 2;
        private const uint ActiveDevice = 1;
        private const int ActiveSession = 1;
        private const uint ClassContextAll = 23;
        private const int NoSingleProcess = 0x0889000D;

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        private class DeviceEnumeratorComClass { }

        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDeviceEnumerator {
            [PreserveSig] int EnumAudioEndpoints(int flow, uint stateMask, out IDeviceCollection devices);
        }

        [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDeviceCollection {
            [PreserveSig] int GetCount(out uint count);
            [PreserveSig] int Item(uint index, out IDevice device);
        }

        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IDevice {
            [PreserveSig] int Activate(ref Guid iid, uint context, IntPtr parameters, out ISessionManager manager);
        }

        [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISessionManager {
            // The inherited IAudioSessionManager methods occupy the first two COM slots.
            [PreserveSig] int GetAudioSessionControl(IntPtr sessionGuid, uint flags, out IntPtr session);
            [PreserveSig] int GetSimpleAudioVolume(IntPtr sessionGuid, uint flags, out IntPtr volume);
            [PreserveSig] int GetSessionEnumerator(out ISessionEnumerator sessions);
        }

        [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISessionEnumerator {
            [PreserveSig] int GetCount(out int count);
            [PreserveSig] int GetSession(int index, out ISessionControl session);
        }

        [ComImport, Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISessionControl {
            [PreserveSig] int GetState(out int state);
        }

        [ComImport, Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISessionControl2 {
            // Redeclare inherited slots so IAudioSessionControl2 calls land at the native offsets.
            [PreserveSig] int GetState(out int state);
            [PreserveSig] int GetDisplayName(out IntPtr name);
            [PreserveSig] int SetDisplayName(IntPtr name, IntPtr eventContext);
            [PreserveSig] int GetIconPath(out IntPtr path);
            [PreserveSig] int SetIconPath(IntPtr path, IntPtr eventContext);
            [PreserveSig] int GetGroupingParam(out Guid group);
            [PreserveSig] int SetGroupingParam(ref Guid group, IntPtr eventContext);
            [PreserveSig] int RegisterAudioSessionNotification(IntPtr callback);
            [PreserveSig] int UnregisterAudioSessionNotification(IntPtr callback);
            [PreserveSig] int GetSessionIdentifier(out IntPtr identifier);
            [PreserveSig] int GetSessionInstanceIdentifier(out IntPtr identifier);
            [PreserveSig] int GetProcessId(out uint pid);
            [PreserveSig] int IsSystemSoundsSession();
        }

        private static void Check(int result, string operation) {
            if (result != 0) {
                throw new COMException(operation + " returned HRESULT 0x" + result.ToString("X8"), result);
            }
        }

        private static void Release(object instance) {
            if (instance != null) Marshal.ReleaseComObject(instance);
        }

        public static int[] GetActiveProcessIds() {
            int[] processIds = null;
            ExceptionDispatchInfo failure = null;
            var query = new Thread(delegate() {
                try { processIds = ReadActiveProcessIds(); }
                catch (Exception error) { failure = ExceptionDispatchInfo.Capture(error); }
            });
            query.IsBackground = true;
            query.SetApartmentState(ApartmentState.MTA);
            query.Start();
            if (!query.Join(1000)) throw new TimeoutException("Reading Windows audio sessions exceeded one second.");
            if (failure != null) failure.Throw();
            return processIds;
        }

        private static int[] ReadActiveProcessIds() {
            var processIds = new HashSet<int>();
            IDeviceEnumerator enumerator = null;
            IDeviceCollection devices = null;
            try {
                enumerator = (IDeviceEnumerator)new DeviceEnumeratorComClass();
                Check(enumerator.EnumAudioEndpoints(AllDataFlows, ActiveDevice, out devices), "Enumerating audio endpoints");
                uint count;
                Check(devices.GetCount(out count), "Counting audio endpoints");
                for (uint index = 0; index < count; index++) {
                    IDevice device = null;
                    try {
                        Check(devices.Item(index, out device), "Reading an audio endpoint");
                        ReadDeviceSessions(device, processIds);
                    } finally { Release(device); }
                }
            } finally {
                Release(devices);
                Release(enumerator);
            }
            var result = new int[processIds.Count];
            processIds.CopyTo(result);
            return result;
        }

        private static void ReadDeviceSessions(IDevice device, HashSet<int> processIds) {
            ISessionManager manager = null;
            ISessionEnumerator sessions = null;
            try {
                var managerId = typeof(ISessionManager).GUID;
                Check(device.Activate(ref managerId, ClassContextAll, IntPtr.Zero, out manager), "Opening the audio session manager");
                Check(manager.GetSessionEnumerator(out sessions), "Enumerating audio sessions");
                int count;
                Check(sessions.GetCount(out count), "Counting audio sessions");
                for (int index = 0; index < count; index++) {
                    ISessionControl session = null;
                    try {
                        Check(sessions.GetSession(index, out session), "Reading an audio session");
                        int state;
                        Check(session.GetState(out state), "Reading the audio session state");
                        if (state != ActiveSession) continue;

                        var sessionWithProcess = (ISessionControl2)session;
                        uint pid;
                        int status = sessionWithProcess.GetProcessId(out pid);
                        if (status == NoSingleProcess || (status == 0 && pid == 0)) {
                            int systemSounds = sessionWithProcess.IsSystemSoundsSession();
                            if (systemSounds == 0) continue;
                            if (systemSounds != 1) Check(systemSounds, "Identifying the system sounds session");
                            throw new InvalidOperationException("An active audio session has no reliable process identifier.");
                        }
                        Check(status, "Identifying the audio session process");
                        processIds.Add(checked((int)pid));
                    } finally { Release(session); }
                }
            } finally {
                Release(sessions);
                Release(manager);
            }
        }
    }
}
'@
}

function Get-QuickOptimizationActiveAudioProcessIds {
    [OutputType([int[]])]
    param()

    $ErrorActionPreference = 'Stop'
    Initialize-QuickOptimizationAudio
    return ,([Win11Optimizer.QuickOptimizationAudio]::GetActiveProcessIds())
}

Export-ModuleMember -Function Initialize-QuickOptimizationAudio, Get-QuickOptimizationActiveAudioProcessIds
