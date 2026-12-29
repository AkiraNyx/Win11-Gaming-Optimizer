#Requires -Version 5.1

$Script:UtilsPath = Join-Path $PSScriptRoot "..\utils"
Import-Module (Join-Path $Script:UtilsPath "NativeCommand.psm1") -Force

function Invoke-SystemStatusNativeProbe {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string[]]$ArgumentList = @()
    )

    try {
        $result = Invoke-CheckedNativeCommand -FilePath $FilePath -ArgumentList $ArgumentList -AllowMissingCommand
        if ($result.Success) { return $result }
    } catch {}
    return $null
}

Import-Module (Join-Path $Script:UtilsPath "Registry.psm1") -Function Get-OptimizerGpuPolicy, Get-RegistryValueState

function Get-RegistryValue {
    param([string]$Path, [string]$Name)
    if ($null -ne $Baseline) {
        $entry = Get-RegistryValueState -Path $Path -Name $Name
        $Baseline["RegistryValue|$Path|$Name"] = $entry
        return $entry.Value
    }
    if (-not (Test-Path -LiteralPath $Path -ErrorAction Stop)) { return $null }
    $item = Get-ItemProperty -LiteralPath $Path -ErrorAction Stop
    $property = $item.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-PowerSettingAcValue {
    param([string]$Subgroup, [string]$Setting)
    try {
        $result = Invoke-SystemStatusNativeProbe -FilePath "powercfg.exe" -ArgumentList @("/qh", "SCHEME_CURRENT", $Subgroup, $Setting)
        if ($null -eq $result) { return $null }
        $output = @($result.Output)
        $text = ($output | ForEach-Object { $_.ToString() }) -join "`n"
        $matches = [regex]::Matches($text, '(?i)0x([0-9a-f]{8})')
        if ($matches.Count -lt 2) { return $null }
        $ac = [Convert]::ToUInt32($matches[$matches.Count - 2].Groups[1].Value, 16)
        if ($null -ne $Baseline) { $Baseline["PowerSetting|$Setting"] = $ac }
        return $ac
    } catch { return $null }
}

function New-SystemItemStatus {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("boolean", "enum", "numeric", "command", "diagnostic")][string]$Kind,
        $CurrentValue,
        [bool]$Available = $true,
        [string]$Description = "",
        [string]$BlockedReason = "",
        [bool]$Applicable = $true,
        [bool]$StateConsistent = $true,
        [object[]]$BlockedTargets = @()
    )

    if (-not $Description) {
        if (-not $Applicable) {
            $Description = "当前状态：不适用"
        } elseif (-not $Available) {
            $Description = "无法读取当前状态"
        } elseif ($CurrentValue -is [bool]) {
            $Description = if ($CurrentValue) { "当前状态：启用" } else { "当前状态：关闭" }
        } elseif ($null -eq $CurrentValue) {
            $Description = "当前状态：不适用"
        } else {
            $Description = "当前值：$CurrentValue"
        }
    }

    $result = [ordered]@{
        kind = $Kind
        currentValue = $CurrentValue
        available = $Available
        applicable = $Applicable
        stateConsistent = $StateConsistent
        description = $Description
    }
    if ($BlockedReason) { $result.blockedReason = $BlockedReason }
    if ($BlockedTargets.Count -gt 0) { $result.blockedTargets = @($BlockedTargets) }
    return $result
}

function Get-SystemStatus {
    param([hashtable]$Baseline)
    $status = @{}

    # --- Windows Update ---
    $status.windowsUpdate = @{}

    $disableP2P = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DeliveryOptimization" "DODownloadMode"

    $deferQualityUpdatesEnabled = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" "DeferQualityUpdates"
    $deferQualityUpdates = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" "DeferQualityUpdatesPeriodInDays"

    $deferFeatureUpdatesEnabled = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" "DeferFeatureUpdates"
    $deferFeatureUpdates = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" "DeferFeatureUpdatesPeriodInDays"

    $disableAutoDriverUpdate = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate" "ExcludeWUDriversInQualityUpdate"

    $disableAutoUpdate = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU" "NoAutoUpdate"

    # --- Boot Optimization ---
    $status.bootOptimization = @{}

    $fastStartup = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Power" "HiberbootEnabled"
    $hibernateSupport = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Power" "HibernateEnabled"
    if ($null -eq $hibernateSupport) {
        $hibernateSupport = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Power" "HibernateEnabledDefault"
    }
    $fastStartupAvailable = ($null -ne $hibernateSupport)
    $isFastStartupEnabled = if ($fastStartupAvailable) { ($hibernateSupport -ne 0) -and ($null -eq $fastStartup -or $fastStartup -ne 0) } else { $null }

    $bcdResult = Invoke-SystemStatusNativeProbe -FilePath "bcdedit.exe" -ArgumentList @("/enum", "{current}")
    $manager = Invoke-SystemStatusNativeProbe -FilePath "bcdedit.exe" -ArgumentList @("/enum", "{bootmgr}")
    $bcdeditOutput = if ($null -eq $bcdResult) { @() } else { @($bcdResult.Output) }
    $bcdAccessible = ($null -ne $bcdResult)
    if ($null -ne $Baseline) {
        foreach ($element in 'bootlog','numproc','useplatformtick','disabledynamictick','useplatformclock','nx','timeout') {
            $source = if ($element -eq 'timeout') { $manager.Output } else { $bcdeditOutput }
            $value = $null
            foreach ($line in $source) {
                if ($line -match "^\s*$element\s+(.+?)\s*$") { $value = $Matches[1]; break }
            }
            $Baseline["BcdElement|$element"] = $value
        }
    }
    $bootLog = $bcdeditOutput | Where-Object { $_ -match '^\s*bootlog\s+(yes|no)\s*$' } | Select-Object -First 1

    $bootTimeout = if ($manager) { $manager.Output | Where-Object { $_ -match '^\s*timeout\s+\d+\s*$' } | Select-Object -First 1 }

    $numprocLine = $bcdeditOutput | Where-Object { $_ -match '^\s*numproc\s+' } | Select-Object -First 1
    $usesAllBootProcessors = $bcdAccessible -and (-not [bool]$numprocLine)

    $disableStartupSound = Get-RegistryValue "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI\BootAnimation" "DisableStartupSound"

    # --- Task Scheduling ---
    $status.taskScheduling = @{}

    $enableGameMode = Get-RegistryValue "HKCU:\Software\Microsoft\GameBar" "AllowAutoGameMode"
    $isGameModeEnabled = ($null -eq $enableGameMode -or $enableGameMode -ne 0)

    $fgPriority = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\PriorityControl" "Win32PrioritySeparation"

    $disableBackgroundApps = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\AppPrivacy" "LetAppsRunInBackground"

    $disableGameDVR = Get-RegistryValue "HKCU:\System\GameConfigStore" "GameDVR_Enabled"

    # --- Service Optimization ---
    $status.serviceOptimization = @{}
    $printerProbeAvailable = $false
    try {
        $printers = @(Get-CimInstance Win32_Printer -ErrorAction Stop | Where-Object { $_.Name -notmatch "Microsoft Print|OneNote|XPS" })
        $printerProbeAvailable = $true
    } catch { $printers = @() }

    # --- Power Management ---
    $status.powerManagement = @{}

    $activeSchemeResult = Invoke-SystemStatusNativeProbe -FilePath "powercfg.exe" -ArgumentList @("/getactivescheme")
    $activeScheme = if ($null -eq $activeSchemeResult) { @() } else { @($activeSchemeResult.Output) }
    $activeSchemeAvailable = ($null -ne $activeSchemeResult)

    $minProc = Get-PowerSettingAcValue -Subgroup "SUB_PROCESSOR" -Setting "PROCTHROTTLEMIN"

    $disablePowerThrottling = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Power" "PowerThrottlingOff"

    $usbSuspend = Get-PowerSettingAcValue -Subgroup "2a737441-1930-4402-8d77-b2bebba308a3" -Setting "48e6b7a6-50f5-4782-a5d4-53bb8f07e226"

    $pcieLpm = Get-PowerSettingAcValue -Subgroup "501a4d13-42af-4429-9fd1-a8218c268e20" -Setting "ee12f906-d277-404b-b6da-e5fa1a576df5"

    $diskAutoOff = Get-PowerSettingAcValue -Subgroup "0012ee47-9041-4b5d-9b77-535fba8b1442" -Setting "6738e2c4-e8a5-4a42-b16a-e040e769756e"

    $boostMode = Get-PowerSettingAcValue -Subgroup "SUB_PROCESSOR" -Setting "PERFBOOSTMODE"

    # --- Storage Optimization ---
    $status.storageOptimization = @{}

    $disableHibernation = $hibernateSupport

    $disableLastAccess = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem" "NtfsDisableLastAccessUpdate"

    $disableDot3Name = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem" "NtfsDisable8dot3NameCreation"

    $computerSystem = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    $isPagefileAutomatic = ($computerSystem -and [bool]$computerSystem.AutomaticManagedPagefile)

    $usnCommand = Invoke-SystemStatusNativeProbe -FilePath "fsutil.exe" -ArgumentList @("usn", "queryjournal", $env:SystemDrive)
    $usnAvailable = ($null -ne $usnCommand)

    # --- SSD Optimization ---
    $status.ssdOptimization = @{}

    $trimCommand = Invoke-SystemStatusNativeProbe -FilePath "fsutil.exe" -ArgumentList @("behavior", "query", "DisableDeleteNotify")
    $trimStatus = if ($null -eq $trimCommand) { @() } else { @($trimCommand.Output) }
    $trimAvailable = ($null -ne $trimCommand)

    $prefetcher = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters" "EnablePrefetcher"
    $superfetch = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management\PrefetchParameters" "EnableSuperfetch"

    $ahciController = Get-CimInstance Win32_IDEController -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "AHCI|SATA" } | Select-Object -First 1

    # --- Memory Optimization ---
    $status.memoryOptimization = @{}

    $crashDump = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\CrashControl" "CrashDumpEnabled"

    $largeCache = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" "LargeSystemCache"

    # --- CPU Optimization ---
    $status.cpuOptimization = @{}

    $usePlatformTick = $bcdeditOutput | Where-Object { $_ -match '^\s*useplatformtick\s+' } | Select-Object -First 1
    $isPlatformTick = $bcdAccessible -and ($usePlatformTick -match "(?i)Yes")
    $disableDynTick = $bcdeditOutput | Where-Object { $_ -match '^\s*disabledynamictick\s+' } | Select-Object -First 1
    $isDynTickDisabled = $bcdAccessible -and ($disableDynTick -match "(?i)Yes")

    $usePlatformClock = $bcdeditOutput | Where-Object { $_ -match '^\s*useplatformclock\s+' } | Select-Object -First 1
    $isHPET = $usePlatformClock -match "(?i)Yes"

    $coreParking = Get-PowerSettingAcValue -Subgroup "54533251-82be-4824-96c1-47b60b740d00" -Setting "0cc5b647-c1df-4637-891a-dec35c318583"

    # --- GPU Optimization ---
    $status.gpuOptimization = @{}

    $hwSchedule = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\GraphicsDrivers" "HwSchMode"

    $fseBehavior = Get-RegistryValue "HKCU:\System\GameConfigStore" "GameDVR_FSEBehaviorMode"
    $fseHonor = Get-RegistryValue "HKCU:\System\GameConfigStore" "GameDVR_HonorUserFSEBehaviorMode"
    $isFullscreenOptOff = ($fseBehavior -eq 2) -and ($fseHonor -eq 1)

    $gpuPriority = Get-RegistryValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games" "GPU Priority"

    $aeroPeekEnabled = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\Dwm" "EnableAeroPeek"

    $gpuInventoryAvailable = $true
    $gpuDriverStateAvailable = $true
    $gpuDrivers = @{ NVIDIA = @(); AMD = @() }
    try {
        $videoControllers = @(Get-CimInstance Win32_VideoController -ErrorAction Stop | Where-Object { $_.Name -notmatch "Microsoft|Basic|Remote" })
    } catch { $gpuInventoryAvailable = $false }
    $displayClassPath = "HKLM:\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}"
    try {
        $displayAdapters = @(Get-ChildItem -LiteralPath $displayClassPath -ErrorAction Stop | Where-Object { $_.PSChildName -match "^\d{4}$" })
        foreach ($adapter in $displayAdapters) {
            $adapterPath = Join-Path $displayClassPath $adapter.PSChildName
            $description = Get-RegistryValue $adapterPath "DriverDesc"
            if ($description -match "NVIDIA|GeForce") { $gpuDrivers.NVIDIA += $adapterPath }
            if ($description -match "AMD|Radeon") { $gpuDrivers.AMD += $adapterPath }
        }
    } catch { $gpuDriverStateAvailable = $false }

    foreach ($vendor in 'NVIDIA', 'AMD') {
        $pattern = if ($vendor -eq 'NVIDIA') { 'NVIDIA|GeForce|RTX|GTX' } else { 'AMD|Radeon|RX' }
        $key = $vendor.ToLowerInvariant() + 'Optimize'
        $status.gpuOptimization[$key] = if (!$gpuInventoryAvailable) {
            New-SystemItemStatus command $null $false "无法读取显示适配器状态"
        } elseif (!($videoControllers | Where-Object { $_.Name -match $pattern })) {
            New-SystemItemStatus -Kind command -CurrentValue $null -Description "未检测到 $vendor GPU，此项不适用" -Applicable $false
        } elseif (!$gpuDriverStateAvailable -or !$gpuDrivers[$vendor].Count) {
            New-SystemItemStatus command $null $false "无法核实 $vendor 驱动设置"
        } else {
            $policy = Get-OptimizerGpuPolicy $vendor
            $matching = 0
            try {
                foreach ($path in $gpuDrivers[$vendor]) {
                    foreach ($setting in $policy.GetEnumerator()) {
                        $value = Get-RegistryValue $path $setting.Key
                        if ($value -is [int] -and $value -eq $setting.Value) { $matching++ }
                    }
                }
                $applied = $matching -eq ($policy.Count * $gpuDrivers[$vendor].Count)
                $partial = $matching -gt 0 -and !$applied
                $label = if ($applied) { '已完整应用' } elseif ($partial) { '部分应用' } else { '未应用' }
                $gpuStatus = New-SystemItemStatus -Kind command -CurrentValue $applied -StateConsistent (!$partial) -Description "$vendor GPU 驱动性能设置$label"
                if ($partial) { $gpuStatus.repairable = $true }
                $gpuStatus
            } catch { New-SystemItemStatus command $null $false "无法核实 $vendor 驱动设置" }
        }
    }

    # --- Network Optimization ---
    $status.networkOptimization = @{}

    $nicInventoryAvailable = $true
    try {
        $nics = @(Get-NetAdapter -ErrorAction Stop | Where-Object {
            $_.Status -eq "Up" -and $_.HardwareInterface -and $_.InterfaceDescription -notmatch "Virtual|VPN|TAP"
        })
    } catch {
        $nicInventoryAvailable = $false
        $nics = @()
    }

    $nicCount = @($nics).Count
    $nagleAllDisabled = ($nicCount -gt 0)
    $nagleAllEnabled = ($nicCount -gt 0)
    foreach ($nic in $nics) {
        $guid = [guid]::Empty
        if (![guid]::TryParse([string]$nic.InterfaceGuid, [ref]$guid) -or $guid -eq [guid]::Empty) {
            $nicInventoryAvailable = $false
            break
        }
        $ifacePath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{$guid}"
        $tcpAck = Get-RegistryValue $ifacePath "TcpAckFrequency"
        $tcpNoDelay = Get-RegistryValue $ifacePath "TCPNoDelay"
        if ($tcpAck -ne 1 -or $tcpNoDelay -ne 1) { $nagleAllDisabled = $false }
        if ($null -ne $tcpAck -or $null -ne $tcpNoDelay) { $nagleAllEnabled = $false }
    }
    $nagleStateConsistent = if ($nicCount -eq 0) { $true } else { $nagleAllDisabled -or $nagleAllEnabled }
    $nagleValue = if ($nagleAllDisabled) { $false } elseif ($nagleAllEnabled) { $true } else { $null }

    $netThrottle = Get-RegistryValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile" "NetworkThrottlingIndex"
    $isThrottleOff = ($netThrottle -eq -1 -or $netThrottle -eq 4294967295)

    $disableBandwidthLimit = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched" "NonBestEffortLimit"

    $hasCustomDns = (@($nics).Count -gt 0)
    $dnsProbeAvailable = $nicInventoryAvailable -and ($nicCount -gt 0)
    $hasStaticDns = $false
    $cloudflareServers = @("1.0.0.1", "1.1.1.1")
    foreach ($nic in $nics) {
        $nicHasCustomDns = $false
        $serverAddresses = @()
        $guid = ([string]$nic.InterfaceGuid).Trim("{}")
        $ifacePath = if ($guid) { "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{$guid}" } else { $null }
        $nameServer = if ($ifacePath) { Get-RegistryValue $ifacePath "NameServer" } else { $null }
        $nicHasStaticDns = -not [string]::IsNullOrWhiteSpace([string]$nameServer)
        if ($null -ne $Baseline) {
            $Baseline["DnsServers|$guid"] = if ($nicHasStaticDns) {
                ($nameServer -split '[,;\s]+' | Where-Object { $_ }) -join ','
            } else { 'automatic' }
        }
        if ($nicHasStaticDns) { $hasStaticDns = $true }
        if ($nic.InterfaceIndex -and $nic.InterfaceIndex -gt 0) {
            try {
                $dnsServers = @(Get-DnsClientServerAddress -InterfaceIndex $nic.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop)
                $serverAddresses = @($dnsServers | ForEach-Object { @($_.ServerAddresses) } | Where-Object { $_ } | Select-Object -Unique | Sort-Object)
            } catch {
                $dnsProbeAvailable = $false
                $hasCustomDns = $false
                break
            }
        } elseif ($nic.InterfaceGuid) {
            $serverAddresses = @(([string]$nameServer -split '[,;\s]+' | Where-Object { $_ } | Select-Object -Unique | Sort-Object))
        } else {
            $dnsProbeAvailable = $false
            $hasCustomDns = $false
            break
        }
        $nicHasCustomDns = $nicHasStaticDns -and $serverAddresses.Count -eq $cloudflareServers.Count -and ($serverAddresses -join ',') -eq ($cloudflareServers -join ',')
        if (-not $nicHasCustomDns) { $hasCustomDns = $false }
    }

    $nicPowerProbeAvailable = $nicInventoryAvailable -and ($nicCount -gt 0)
    $allNicPowerDisabled = $nicPowerProbeAvailable
    $allNicPowerEnabled = $nicPowerProbeAvailable
    $hasNicPowerSetting = $false
    $nicPowerPropertyNames = @("ArpOffload", "D0PacketCoalescing", "DeviceSleepOnDisconnect", "NSOffload", "RsnRekeyOffload", "SelectiveSuspend", "WakeOnMagicPacket", "WakeOnPattern")
    foreach ($nic in $nics) {
        if ($nic.Name -and $nic.Name -ne $nic.InterfaceGuid) {
            try {
                $powerMgmt = Get-NetAdapterPowerManagement -Name ([WildcardPattern]::Escape($nic.Name)) -ErrorAction Stop
            } catch {
                $nicPowerProbeAvailable = $false
                break
            }
            $powerSettings = @{}
            foreach ($propertyName in $nicPowerPropertyNames) {
                $property = $powerMgmt.PSObject.Properties[$propertyName]
                if ($null -eq $property -or @("Enabled", "Disabled") -notcontains [string]$property.Value) { continue }
                $powerSettings[$propertyName] = [string]$property.Value
                $hasNicPowerSetting = $true
                if ([string]$property.Value -eq "Enabled") { $allNicPowerDisabled = $false }
                if ([string]$property.Value -eq "Disabled") { $allNicPowerEnabled = $false }
            }
            if ($null -ne $Baseline) { $Baseline["NicPowerManagement|$(([string]$nic.InterfaceGuid).Trim('{}'))"] = $powerSettings }
            if ($powerSettings.Count -eq 0) {
                $nicPowerProbeAvailable = $false
                break
            }
        } else {
            $nicPowerProbeAvailable = $false
            break
        }
    }
    if (-not $hasNicPowerSetting) { $nicPowerProbeAvailable = $false }
    $nicPowerValue = if (-not $nicPowerProbeAvailable) { $null } elseif ($allNicPowerDisabled) { "disabled" } elseif ($allNicPowerEnabled) { "enabled" } else { "mixed" }

    # --- UI Optimization ---
    $status.uiOptimization = @{}

    $disableTransparency = Get-RegistryValue "HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Themes\Personalize" "EnableTransparency"

    $minAnimate = Get-RegistryValue "HKCU:\Control Panel\Desktop\WindowMetrics" "MinAnimate"

    $disableShadows = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "ListviewShadow"

    $disableSnapAssist = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "SnapAssist"

    $disableWidgets = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" "TaskbarDa"

    $disableCopilot = Get-RegistryValue "HKCU:\Software\Policies\Microsoft\Windows\WindowsCopilot" "TurnOffWindowsCopilot"

    $disableNotificationCenter = Get-RegistryValue "HKCU:\Software\Policies\Microsoft\Windows\Explorer" "DisableNotificationCenter"

    $performanceVisualEffects = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\VisualEffects" "VisualFXSetting"

    # --- Privacy Optimization ---
    $status.privacyOptimization = @{}

    $telemetry = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection" "AllowTelemetry"

    $disableAdId = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\AdvertisingInfo" "Enabled"

    $disableActivityHistory = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System" "EnableActivityFeed"

    $disableLocation = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\LocationAndSensors" "DisableLocation"

    $diagViewer = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\DataCollection" "DiagnosticDataViewer"

    $disableSuggestions = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SubscribedContent-338389Enabled"

    $disableStartSuggestions = Get-RegistryValue "HKCU:\Software\Microsoft\Windows\CurrentVersion\ContentDeliveryManager" "SystemPaneSuggestionsEnabled"

    $disableCortana = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Windows Search" "AllowCortana"

    # --- Security Optimization ---
    $status.securityOptimization = @{}

    $exclusionPaths = @()
    try { $mpPref = Get-MpPreference -ErrorAction Stop; $exclusionPaths = $mpPref.ExclusionPath } catch {}

    $depNx = $bcdeditOutput | Where-Object { $_ -match '^\s*nx\s+' } | Select-Object -First 1

    $mitigations = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" "FeatureSettingsOverride"

    $status.windowsUpdate.disableP2P = New-SystemItemStatus boolean ($disableP2P -ne 0)
    $qualityDeferralConsistent = (($null -eq $deferQualityUpdatesEnabled -and $null -eq $deferQualityUpdates) -or ($deferQualityUpdatesEnabled -eq 1 -and $null -ne $deferQualityUpdates))
    $qualityDeferralValue = if ($null -eq $deferQualityUpdates) { "systemDefault" } else { [int]$deferQualityUpdates }
    $status.windowsUpdate.deferQualityUpdates = New-SystemItemStatus -Kind numeric -CurrentValue $qualityDeferralValue -StateConsistent $qualityDeferralConsistent
    $featureDeferralConsistent = (($null -eq $deferFeatureUpdatesEnabled -and $null -eq $deferFeatureUpdates) -or ($deferFeatureUpdatesEnabled -eq 1 -and $null -ne $deferFeatureUpdates))
    $featureDeferralValue = if ($null -eq $deferFeatureUpdates) { "systemDefault" } else { [int]$deferFeatureUpdates }
    $status.windowsUpdate.deferFeatureUpdates = New-SystemItemStatus -Kind numeric -CurrentValue $featureDeferralValue -StateConsistent $featureDeferralConsistent
    $status.windowsUpdate.disableAutoDriverUpdate = New-SystemItemStatus boolean ($disableAutoDriverUpdate -ne 1)
    $status.windowsUpdate.disableAutoUpdate = New-SystemItemStatus boolean ($disableAutoUpdate -ne 1)

    $status.bootOptimization.fastStartup = New-SystemItemStatus boolean $isFastStartupEnabled $fastStartupAvailable
    $bootLogValue = if (-not $bcdAccessible) { $null } elseif ($bootLog -match "(?i)yes\s*$") { $true } else { $false }
    $status.bootOptimization.disableBootLog = New-SystemItemStatus boolean $bootLogValue $bcdAccessible
    $bootTimeoutValue = if (!$manager) { $null } elseif ($bootTimeout -match "timeout\s+(\d+)") { [int]$Matches[1] } else { "systemDefault" }
    $status.bootOptimization.reduceBootTimeout = New-SystemItemStatus numeric $bootTimeoutValue ($null -ne $manager)
    $status.bootOptimization.disableStartupSound = New-SystemItemStatus boolean ($disableStartupSound -ne 1)
    $status.bootOptimization.bootProcessorsFull = New-SystemItemStatus command $usesAllBootProcessors $bcdAccessible "检查并移除引导处理器数量限制"

    $status.taskScheduling.enableGameMode = New-SystemItemStatus boolean $isGameModeEnabled
    $status.taskScheduling.foregroundPriority = New-SystemItemStatus numeric $(if ($null -eq $fgPriority) { "systemDefault" } else { [int]$fgPriority })
    $backgroundValue = if ($disableBackgroundApps -eq 2) { "forceDeny" } elseif ($disableBackgroundApps -eq 1) { "forceAllow" } else { "userControl" }
    $status.taskScheduling.disableBackgroundApps = New-SystemItemStatus enum $backgroundValue
    $gameDvrPolicy = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\GameDVR" "AllowGameDVR"
    $gameDvrEnabled = -not ($disableGameDVR -eq 0 -or $gameDvrPolicy -eq 0)
    $status.taskScheduling.disableGameDVR = New-SystemItemStatus boolean $gameDvrEnabled

    $allServiceMap = [ordered]@{
        telemetry = "DiagTrack"; fax = "Fax"; remoteRegistry = "RemoteRegistry"; errorReporting = "WerSvc"
        printSpooler = "Spooler"; sysMain = "SysMain"; windowsSearch = "WSearch"; xboxAuth = "XblAuthManager"
        xboxGameSave = "XblGameSave"; xboxNetwork = "XboxNetApiSvc"; xboxGip = "XboxGipSvc"
        diagHub = "diagnosticshub.standardcollector.service"; bluetooth = "bthserv"
    }
    $wsearchSvc = $null
    foreach ($entry in $allServiceMap.GetEnumerator()) {
        $serviceName = $entry.Value
        try {
            $service = Get-Service -Name $serviceName -ErrorAction Stop
            if ($serviceName -eq "WSearch") { $wsearchSvc = $service }
        } catch {
            if ($_.FullyQualifiedErrorId -like "NoServiceFoundForGivenName*") {
                $status.serviceOptimization[$entry.Key] = New-SystemItemStatus -Kind enum -CurrentValue $null -Description "$serviceName：服务未安装，此项不适用" -Applicable $false
            } else {
                $status.serviceOptimization[$entry.Key] = New-SystemItemStatus -Kind enum -CurrentValue $null -Available $false -Description "$serviceName：无法读取服务状态"
            }
            continue
        }
        $startupType = if ($service.StartType.ToString() -eq "Disabled") {
            "disabled"
        } elseif ($service.StartType.ToString() -eq "Manual") {
            "manual"
        } elseif ([int](Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName" "DelayedAutoStart") -eq 1) {
            "automaticDelayed"
        } else {
            "automatic"
        }
        $statusDescription = "$serviceName：$startupType"
        $blockedReasons = @()
        $blockedTargets = @()
        $serviceGroup = [string](Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Services\$serviceName" "Group")
        if (-not [string]::IsNullOrWhiteSpace($serviceGroup)) {
            $blockedReasons += "服务属于加载顺序组 [$serviceGroup]，Windows 不允许设置为自动（延迟启动）"
            $blockedTargets += "automaticDelayed"
        }
        if ($entry.Key -eq "printSpooler") {
            if (-not $printerProbeAvailable) {
                $statusDescription = "Spooler：无法确认实体打印机状态"
                $blockedReasons += "无法确认是否连接实体打印机，不能安全禁用打印服务"
                $blockedTargets += "disabled"
            } elseif ($printers.Count -gt 0) {
                $blockedReasons += "检测到实体打印机，不能禁用打印服务"
                $blockedTargets += "disabled"
            }
        }
        if ($entry.Key -eq "bluetooth") {
            $bluetoothDevice = $null
            try {
                $bluetoothDevice = Get-CimInstance Win32_PnPEntity -ErrorAction Stop | Where-Object {
                    $_.PNPClass -eq "Bluetooth" -or $_.ClassGuid -eq "{e0cbf06c-cd8b-4647-bb8a-263b43f0f974}" -or $_.Name -match "Bluetooth"
                } | Select-Object -First 1
            } catch {
                $statusDescription = "bthserv：无法确认蓝牙硬件状态"
                $blockedReasons += "无法确认是否存在蓝牙设备，不能安全禁用蓝牙支持服务"
                $blockedTargets += "disabled"
            }
            if ($bluetoothDevice) {
                $blockedReasons += "检测到蓝牙设备，不能禁用蓝牙支持服务"
                $blockedTargets += "disabled"
            }
        }
        $status.serviceOptimization[$entry.Key] = New-SystemItemStatus -Kind enum -CurrentValue $startupType -Description $statusDescription -BlockedReason ($blockedReasons -join "；") -BlockedTargets $blockedTargets
    }

    $activeSchemeOutput = @($activeScheme)
    $activeSchemeText = ($activeSchemeOutput | ForEach-Object { $_.ToString() }) -join " "
    $activeSchemeGuid = if ($activeSchemeText -match '(?i)([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})') { $Matches[1].ToLowerInvariant() } else { $null }
    $activeSchemeValue = if ($activeSchemeText -match '\(Win11 Gaming Ultimate Performance\)\s*\*?\s*$') { "ultimatePerformance" } elseif ($activeSchemeGuid -eq "381b4222-f694-41f0-9685-ff5bb260df2e") { "balanced" } else { $activeSchemeGuid }
    $status.powerManagement.ultimatePerformancePlan = New-SystemItemStatus enum $activeSchemeValue $activeSchemeAvailable
    $status.powerManagement.minProcessorState100 = New-SystemItemStatus numeric $minProc ($null -ne $minProc)
    $status.powerManagement.disablePowerThrottling = New-SystemItemStatus boolean ($disablePowerThrottling -ne 1)
    $status.powerManagement.disableUsbSuspend = New-SystemItemStatus boolean $(if ($null -eq $usbSuspend) { $null } else { $usbSuspend -ne 0 }) ($null -ne $usbSuspend)
    $status.powerManagement.disablePcieLpm = New-SystemItemStatus enum $pcieLpm ($null -ne $pcieLpm)
    $status.powerManagement.disableDiskAutoOff = New-SystemItemStatus numeric $diskAutoOff ($null -ne $diskAutoOff)
    $status.powerManagement.aggressiveBoost = New-SystemItemStatus enum $boostMode ($null -ne $boostMode)

    $hibernationAvailable = ($null -ne $disableHibernation)
    $hibernationValue = if ($hibernationAvailable) { $disableHibernation -ne 0 } else { $null }
    $status.storageOptimization.disableHibernation = New-SystemItemStatus boolean $hibernationValue $hibernationAvailable
    $status.storageOptimization.disableLastAccess = New-SystemItemStatus enum $(if ($null -eq $disableLastAccess) { $null } else { [int]([int64]$disableLastAccess -band 3) }) ($null -ne $disableLastAccess)
    $status.storageOptimization.disableDot3Name = New-SystemItemStatus enum $(if ($null -eq $disableDot3Name) { $null } else { [int]$disableDot3Name }) ($null -ne $disableDot3Name)
    $pagefileSettings = @(Get-CimInstance Win32_PageFileSetting -ErrorAction Stop)
    $pagefileValue = if (-not $computerSystem) { $null } elseif ($isPagefileAutomatic) { "systemManaged" } elseif ($pagefileSettings.Count -eq 0) { "disabled" } else { "custom" }
    $status.storageOptimization.optimizePagefile = New-SystemItemStatus enum $pagefileValue ($null -ne $computerSystem)
    $status.storageOptimization.disableSearchIndex = New-SystemItemStatus diagnostic $(if ($wsearchSvc) { $wsearchSvc.StartType.ToString() } else { $null }) ([bool]$wsearchSvc) "已合并到「Windows Search 索引」服务项"
    $status.storageOptimization.disableNtfsLog = New-SystemItemStatus diagnostic $(if ($usnAvailable) { $true } else { $null }) $usnAvailable "NTFS USN 日志仅供检查，不支持自动调整"

    $trimValues = @{}
    foreach ($line in $trimStatus) {
        if ($line -match '^\s*(NTFS|ReFS)\s+DisableDeleteNotify\s*=\s*([01])\b') {
            $trimValues[$Matches[1]] = [int]$Matches[2]
        }
    }
    $trimAvailable = $trimAvailable -and $trimValues.Count -eq 2
    $trimConsistent = !$trimAvailable -or $trimValues.NTFS -eq $trimValues.ReFS
    $trimEnabled = if ($trimAvailable -and $trimConsistent) { $trimValues.NTFS -eq 0 } else { $null }
    if ($null -ne $Baseline -and $trimAvailable) {
        foreach ($fs in 'NTFS', 'ReFS') { $Baseline["FsutilBehavior|DisableDeleteNotify:$fs"] = $trimValues[$fs] }
    }
    $diskInventoryAvailable = $true
    try {
        $physicalDisks = @(Get-PhysicalDisk -ErrorAction Stop)
    } catch {
        $diskInventoryAvailable = $false
        $physicalDisks = @()
    }
    $ssdDisks = @($physicalDisks | Where-Object { $_.MediaType -eq "SSD" })
    $hddDisks = @($physicalDisks | Where-Object { $_.MediaType -eq "HDD" })
    $unknownDisks = @($physicalDisks | Where-Object { $_.MediaType -notin @("SSD", "HDD") })
    $ssdApplicable = $diskInventoryAvailable -and $ssdDisks.Count -gt 0
    $status.ssdOptimization.enableTrim = New-SystemItemStatus -Kind boolean -CurrentValue $trimEnabled -Available ($trimAvailable -and $diskInventoryAvailable) -Applicable $(if ($diskInventoryAvailable) { $ssdApplicable } else { $true }) -StateConsistent $trimConsistent
    if (!$trimConsistent) { $status.ssdOptimization.enableTrim.description = "NTFS 与 ReFS 的 TRIM 设置不一致" }
    $status.ssdOptimization.disableDefrag = New-SystemItemStatus -Kind diagnostic -CurrentValue "windowsManaged" -Available $diskInventoryAvailable -Applicable $(if ($diskInventoryAvailable) { $ssdApplicable } else { $true }) -Description "Windows 会自动为 SSD 执行安全的重新 TRIM"
    $prefetchValue = if ($null -eq $prefetcher -and $null -eq $superfetch) { "systemDefault" } elseif ($prefetcher -eq 0 -and $superfetch -eq 0) { "disabled" } elseif ($prefetcher -eq 3 -and $superfetch -eq 3) { "enabled" } else { "custom" }
    $prefetchBlockedReason = ""
    if (-not $diskInventoryAvailable -or $physicalDisks.Count -eq 0 -or $unknownDisks.Count -gt 0) {
        $prefetchBlockedReason = "无法确认全部存储介质类型，不能安全关闭预取与 Superfetch"
    } elseif ($hddDisks.Count -gt 0) {
        $prefetchBlockedReason = "检测到 HDD 或混合存储，不能安全关闭预取与 Superfetch"
    }
    $status.ssdOptimization.disablePrefetch = New-SystemItemStatus -Kind enum -CurrentValue $prefetchValue -BlockedReason $prefetchBlockedReason -BlockedTargets $(if ($prefetchBlockedReason) { @("disabled") } else { @() })
    if (-not $diskInventoryAvailable) {
        $status.ssdOptimization.enableWriteCache = New-SystemItemStatus -Kind diagnostic -CurrentValue $null -Available $false -Description "无法读取 SSD 写入缓存能力"
    } elseif (-not $ssdApplicable) {
        $status.ssdOptimization.enableWriteCache = New-SystemItemStatus -Kind diagnostic -CurrentValue $null -Available $true -Applicable $false -Description "未检测到 SSD，此项不适用"
    } else {
        $status.ssdOptimization.enableWriteCache = New-SystemItemStatus -Kind diagnostic -CurrentValue "driverManaged" -Available $true -Description "检测到 $($ssdDisks.Count) 个 SSD；写入缓存由存储驱动管理"
    }
    $status.ssdOptimization.checkAhci = New-SystemItemStatus diagnostic ([bool]$ahciController) $true $(if ($ahciController) { "已检测到 AHCI/SATA 控制器" } else { "未检测到 AHCI 控制器" })

    try {
        $memoryCompression = [bool](Get-MMAgent -ErrorAction Stop).MemoryCompression
        $memoryCompressionBlockedReason = ""
        if ($memoryCompression) {
            if (-not $computerSystem) {
                $memoryCompressionBlockedReason = "无法验证物理内存容量，不能关闭内存压缩"
            } elseif (($computerSystem.TotalPhysicalMemory / 1GB) -lt 16) {
                $memoryCompressionBlockedReason = "物理内存不足 16 GB，不能关闭内存压缩"
            }
        }
        $status.memoryOptimization.disableMemoryCompression = New-SystemItemStatus boolean $memoryCompression $true "" $memoryCompressionBlockedReason
    } catch {
        $status.memoryOptimization.disableMemoryCompression = New-SystemItemStatus boolean $null $false
    }
    $status.memoryOptimization.disableCrashDump = New-SystemItemStatus enum $(if ($null -eq $crashDump) { "systemDefault" } else { [int]$crashDump })
    $status.memoryOptimization.largeSystemCache = New-SystemItemStatus enum $(if ($largeCache -eq 1) { "server" } else { "desktop" })

    $timerValue = if (-not $bcdAccessible) { $null } elseif ($isPlatformTick -and $isDynTickDisabled) { "platformTick" } elseif (-not $usePlatformTick -and -not $disableDynTick) { "systemDefault" } else { "custom" }
    $status.cpuOptimization.optimizeTimer = New-SystemItemStatus enum $timerValue $bcdAccessible
    $hpetValue = if (-not $bcdAccessible) { $null } elseif ($isHPET) { "forcedPlatformClock" } else { "systemDefault" }
    $status.cpuOptimization.disableHPET = New-SystemItemStatus command $hpetValue $bcdAccessible "一次性恢复 Windows 默认计时器选择"
    $status.cpuOptimization.disableCoreParking = New-SystemItemStatus numeric $coreParking ($null -ne $coreParking)

    $hwScheduleValue = if ($null -eq $hwSchedule) { "systemDefault" } elseif ($hwSchedule -eq 2) { "enabled" } elseif ($hwSchedule -eq 1) { "disabled" } else { "custom" }
    $status.gpuOptimization.hwSchedule = New-SystemItemStatus enum $hwScheduleValue
    $status.gpuOptimization.disableFullscreenOpt = New-SystemItemStatus boolean (-not $isFullscreenOptOff)
    $gamePriority = Get-RegistryValue "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile\Tasks\Games" "Priority"
    $gpuPriorityValue = if ($null -eq $gpuPriority -and $null -eq $gamePriority) {
        "systemDefault"
    } elseif ($null -ne $gpuPriority -and $gamePriority -eq 6) {
        [int]$gpuPriority
    } else {
        "custom"
    }
    $status.gpuOptimization.gpuPriority = New-SystemItemStatus -Kind numeric -CurrentValue $gpuPriorityValue
    $status.gpuOptimization.aeroPeek = New-SystemItemStatus boolean ($aeroPeekEnabled -ne 0)
    $nicAvailable = $nicInventoryAvailable -and ($nicCount -gt 0)
    $nicApplicable = if ($nicInventoryAvailable) { $nicCount -gt 0 } else { $true }
    $nagleDescription = if (-not $nicInventoryAvailable) { "无法读取活动物理网卡" } elseif (-not $nicApplicable) { "未检测到活动物理网卡" } elseif (-not $nagleStateConsistent) { "活动物理网卡的 Nagle 状态不一致" } elseif ($nagleValue) { "活动物理网卡已启用 Nagle 算法" } else { "活动物理网卡已关闭 Nagle 算法" }
    $status.networkOptimization.disableNagle = New-SystemItemStatus -Kind boolean -CurrentValue $nagleValue -Available $nicAvailable -Applicable $nicApplicable -StateConsistent $nagleStateConsistent -Description $nagleDescription
    $status.networkOptimization.disableThrottling = New-SystemItemStatus boolean (-not $isThrottleOff)
    $status.networkOptimization.optimizeTcp = New-SystemItemStatus diagnostic "windowsDefault" $true "保留 Windows 默认 TCP 协议栈设置"
    $bandwidthValue = if ($null -eq $disableBandwidthLimit) { "systemDefault" } else { [int]$disableBandwidthLimit }
    $status.networkOptimization.disableBandwidthLimit = New-SystemItemStatus numeric $bandwidthValue
    $dnsValue = if (-not $nicAvailable -or -not $dnsProbeAvailable) { $null } elseif ($hasCustomDns) { "cloudflare" } elseif ($hasStaticDns) { "custom" } else { "automatic" }
    $status.networkOptimization.optimizeDns = New-SystemItemStatus -Kind enum -CurrentValue $dnsValue -Available $dnsProbeAvailable -Applicable $nicApplicable
    $status.networkOptimization.disableDeliveryOpt = New-SystemItemStatus diagnostic ($disableP2P -ne 0) $true "已合并到「P2P 更新分发」项"
    $status.networkOptimization.disableNicPowerSave = New-SystemItemStatus -Kind enum -CurrentValue $nicPowerValue -Available $nicPowerProbeAvailable -Applicable $nicApplicable

    $status.uiOptimization.disableTransparency = New-SystemItemStatus boolean ($disableTransparency -ne 0)
    $status.uiOptimization.disableAnimations = New-SystemItemStatus boolean ([string]$minAnimate -ne "0")
    $status.uiOptimization.disableShadows = New-SystemItemStatus boolean ($disableShadows -ne 0)
    $status.uiOptimization.disableSnapAssist = New-SystemItemStatus boolean ($disableSnapAssist -ne 0)
    $status.uiOptimization.disableWidgets = New-SystemItemStatus boolean ($disableWidgets -ne 0)
    $status.uiOptimization.disableCopilot = New-SystemItemStatus boolean ($disableCopilot -ne 1)
    $status.uiOptimization.disableNotificationCenter = New-SystemItemStatus boolean ($disableNotificationCenter -ne 1)
    $visualValue = if ($null -eq $performanceVisualEffects) { "systemDefault" } else { @{ 0 = "systemDefault"; 1 = "appearance"; 2 = "performance"; 3 = "custom" }[[int]$performanceVisualEffects] }
    $status.uiOptimization.performanceVisualEffects = New-SystemItemStatus enum $visualValue

    $status.privacyOptimization.telemetryMinimal = New-SystemItemStatus enum $(if ($null -eq $telemetry) { "systemDefault" } else { [int]$telemetry })
    $status.privacyOptimization.disableAdId = New-SystemItemStatus boolean ($disableAdId -ne 0)
    $publishActivities = Get-RegistryValue "HKLM:\SOFTWARE\Policies\Microsoft\Windows\System" "PublishUserActivities"
    $activityHistoryValue = -not ($disableActivityHistory -eq 0 -or $publishActivities -eq 0)
    $activityHistoryConsistent = (($null -eq $disableActivityHistory -and $null -eq $publishActivities) -or ($disableActivityHistory -eq 0 -and $publishActivities -eq 0) -or ($disableActivityHistory -eq 1 -and $publishActivities -eq 1))
    $status.privacyOptimization.disableActivityHistory = New-SystemItemStatus -Kind boolean -CurrentValue $activityHistoryValue -StateConsistent $activityHistoryConsistent
    $status.privacyOptimization.disableLocation = New-SystemItemStatus boolean ($disableLocation -ne 1)
    $status.privacyOptimization.disableDiagViewer = New-SystemItemStatus boolean ($diagViewer -ne 0)
    $status.privacyOptimization.disableSuggestions = New-SystemItemStatus boolean ($disableSuggestions -ne 0)
    $status.privacyOptimization.disableStartSuggestions = New-SystemItemStatus boolean ($disableStartSuggestions -ne 0)
    $status.privacyOptimization.disableCortana = New-SystemItemStatus boolean ($disableCortana -ne 0)

    $status.securityOptimization.defenderExclusions = New-SystemItemStatus command ([int]@($exclusionPaths).Count) ([bool]$mpPref) "一次性添加已发现的游戏目录"
    $status.securityOptimization.optimizeScanSchedule = New-SystemItemStatus boolean $(if ($mpPref) { [bool]$mpPref.ScanOnlyIfIdleEnabled } else { $null }) ([bool]$mpPref)
    $depValue = if (!$bcdAccessible) { $null } elseif ($depNx -match "nx\s+(\S+)") { $Matches[1] } else { "systemDefault" }
    $status.securityOptimization.optimizeDEP = New-SystemItemStatus enum $depValue ($null -ne $depValue)
    $mitigationMask = Get-RegistryValue "HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Memory Management" "FeatureSettingsOverrideMask"
    $mitigationIsDefault = ($null -eq $mitigations -and $null -eq $mitigationMask)
    $mitigationIsReduced = ($mitigations -eq 3 -and $mitigationMask -eq 3)
    $mitigationValue = if ($mitigationIsDefault) { "systemDefault" } elseif ($mitigationIsReduced) { "reduced" } else { $null }
    $mitigationKnown = $mitigationIsDefault -or $mitigationIsReduced
    $mitigationDescription = if ($mitigationKnown) { "" } else { "检测到不受支持的自定义 CPU 缓解策略" }
    $status.securityOptimization.reduceMitigations = New-SystemItemStatus -Kind enum -CurrentValue $mitigationValue -Available $mitigationKnown -Description $mitigationDescription -StateConsistent $mitigationKnown

    if ($null -ne $Baseline) {
        $Baseline['PowerActiveScheme'] = $activeSchemeGuid
        $Baseline['FsutilBehavior|disablelastaccess'] = $status.storageOptimization.disableLastAccess.currentValue
        $Baseline['FsutilBehavior|disable8dot3'] = $status.storageOptimization.disableDot3Name.currentValue
        $Baseline['Hibernation|System'] = $hibernationValue
        $Baseline['MemoryCompression|MMAgent'] = $status.memoryOptimization.disableMemoryCompression.currentValue
        $Baseline['DefenderPreference|ScanOnlyIfIdleEnabled'] = $status.securityOptimization.optimizeScanSchedule.currentValue
        $Baseline['PageFileConfiguration|Win32_ComputerSystem'] = if ($isPagefileAutomatic) { 'systemManaged' } else {
            @($pagefileSettings | Sort-Object Name | ForEach-Object { "$($_.Name)|$($_.InitialSize)|$($_.MaximumSize)" }) -join ','
        }
        foreach ($entry in $allServiceMap.GetEnumerator()) {
            $mode = $status.serviceOptimization[$entry.Key].currentValue
            $Baseline["ServiceStartup|$($entry.Value)"] = if ($mode -eq 'automaticDelayed') { 'AutomaticDelayedStart' } else { $mode }
        }
    }
    if ($nicAvailable) {
        $guids = @($nics | ForEach-Object { ([guid]$_.InterfaceGuid).ToString() } | Sort-Object -Unique)
        foreach ($name in 'disableNagle', 'optimizeDns', 'disableNicPowerSave') {
            $status.networkOptimization[$name].adapterGuids = $guids
        }
    }
    foreach ($item in @($status.ssdOptimization.enableTrim, $status.windowsUpdate.deferQualityUpdates, $status.windowsUpdate.deferFeatureUpdates,
        $status.privacyOptimization.disableActivityHistory, $status.networkOptimization.disableNagle)) {
        if ($item.available -and $item.applicable -and !$item.stateConsistent) { $item.repairable = $true }
    }
    return $status
}

Export-ModuleMember -Function Get-SystemStatus
