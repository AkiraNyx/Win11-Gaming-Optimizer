#Requires -Version 5.1

$Script:UtilsPath = Join-Path $PSScriptRoot "..\utils"
Import-Module (Join-Path $Script:UtilsPath "Registry.psm1") -Force
Import-Module (Join-Path $Script:UtilsPath "ChangeTracking.psm1")

function Get-PhysicalConnectedAdapters {
    return @(Get-NetAdapter -ErrorAction Stop | Where-Object {
        $_.Status -eq "Up" -and $_.HardwareInterface -and $_.InterfaceDescription -notmatch "Virtual|VPN|TAP"
    })
}

function Set-TrackedDnsServers {
    param(
        [Parameter(Mandatory = $true)]$Adapter,
        [Parameter(Mandatory = $true)][string[]]$ServerAddresses
    )

    $current = Get-OptimizerAdapterIpv4DnsState -Adapter $Adapter
    if (-not $current.Automatic -and ($current.Addresses -join ",") -eq ($ServerAddresses -join ",")) { return $false }

    $metadata = @{ WasAutomatic = $current.Automatic; InterfaceName = [string]$Adapter.Name; InterfaceGuid = ([guid]$Adapter.InterfaceGuid).ToString() }
    $changeId = Register-OptimizationChange -Kind "DnsServers" -Target ([string]$Adapter.InterfaceIndex) -OriginalValue $current.Addresses -NewValue $ServerAddresses -Description "Set public DNS servers" -Metadata $metadata
    Complete-TrackedOperation -ChangeId $changeId -Action {
        Set-DnsClientServerAddress -InputObject $current.InputObject -ServerAddresses $ServerAddresses -ErrorAction Stop
        $updated = Get-OptimizerAdapterIpv4DnsState -Adapter $Adapter
        if ($updated.Automatic -or ($updated.Addresses -join ',') -ne ($ServerAddresses -join ',')) { throw "IPv4 DNS verification failed after apply for $($Adapter.Name)" }
    }
    return $true
}

function Reset-TrackedDnsServers {
    param([Parameter(Mandatory = $true)]$Adapter)

    $current = Get-OptimizerAdapterIpv4DnsState -Adapter $Adapter
    if ($current.Automatic) { return $false }
    $metadata = @{ WasAutomatic = $false; InterfaceName = [string]$Adapter.Name; InterfaceGuid = ([guid]$Adapter.InterfaceGuid).ToString() }
    $changeId = Register-OptimizationChange -Kind "DnsServers" -Target ([string]$Adapter.InterfaceIndex) -OriginalValue $current.Addresses -NewValue "automatic" -Description "Restore automatic DNS servers" -Metadata $metadata
    Complete-TrackedOperation -ChangeId $changeId -Action {
        Set-DnsClientServerAddress -InputObject $current.InputObject -ResetServerAddresses -ErrorAction Stop
        if (-not (Get-OptimizerAdapterIpv4DnsState -Adapter $Adapter).Automatic) { throw "IPv4 DNS verification failed after reset for $($Adapter.Name)" }
    }
    return $true
}

function Set-TrackedAdapterPowerManagement {
    param(
        [Parameter(Mandatory = $true)]$Adapter,
        [Parameter(Mandatory = $true)][ValidateSet("Enabled", "Disabled")][string]$Target
    )

    $power = Get-VerifiedAdapterPower $Adapter
    $original = [ordered]@{}
    $parameters = @{ InputObject = $power; ErrorAction = "Stop" }
    foreach ($name in @("ArpOffload", "D0PacketCoalescing", "DeviceSleepOnDisconnect", "NSOffload", "RsnRekeyOffload", "SelectiveSuspend", "WakeOnMagicPacket", "WakeOnPattern")) {
        $value = [string]$power.$name
        if (@("Enabled", "Disabled") -notcontains $value -or $value -eq $Target) { continue }
        $original[$name] = $value
        $parameters[$name] = $Target
    }
    if (-not $original.Count) { return $false }

    $metadata = @{ InterfaceGuid = ([guid]$Adapter.InterfaceGuid).ToString() }
    $changeId = Register-OptimizationChange -Kind "NicPowerManagement" -Target $Adapter.Name -OriginalValue ([PSCustomObject]$original) -NewValue $Target -Metadata $metadata -Description "Set adapter power management"
    Complete-TrackedOperation -ChangeId $changeId -Action {
        Set-NetAdapterPowerManagement @parameters
        $updated = Wait-NetAdapterPowerManagementReady -Name $Adapter.Name -InterfaceGuid $Adapter.InterfaceGuid
        foreach ($name in $original.Keys) {
            if ([string]$updated.$name -ne $Target) { throw "Adapter power setting verification failed: $name" }
        }
    }
    return $true
}

function Invoke-NetworkOptimization {
    param(
        [PSCustomObject]$Config,
        [string[]]$Items,
        [string[]]$ExpectedAdapterGuids
    )

    Write-LogSection "Network Optimization"
    $adapters = @()
    if ((Test-OptimizationItemPlanned -Items $Items -ItemName "disableNagle") -or
        (Test-OptimizationItemPlanned -Items $Items -ItemName "optimizeDns") -or
        (Test-OptimizationItemPlanned -Items $Items -ItemName "disableNicPowerSave")) {
        $adapters = @(Get-PhysicalConnectedAdapters)
        $actual = @($adapters | ForEach-Object { ([guid]$_.InterfaceGuid).ToString() } | Sort-Object)
        if (!$ExpectedAdapterGuids.Count -or ($actual -join ',') -ne ($ExpectedAdapterGuids -join ',')) {
            throw "Network adapters changed before write. Refresh and review the plan again."
        }
    }

    if (Test-OptimizationItemPlanned -Items $Items -ItemName "disableNagle") {
        $nagleEnabled = [bool](Get-ConfigItemTarget $Config "networkOptimization" "disableNagle")
        foreach ($adapter in $adapters) {
            $ifacePath = Get-OptimizerAdapterIpv4RegistryPath -Adapter $adapter
            if (Test-Path -LiteralPath $ifacePath) {
                if ($nagleEnabled) {
                    Remove-RegistryValue -Path $ifacePath -Name "TcpAckFrequency" -Description "Restore TCP acknowledgement behavior" | Out-Null
                    Remove-RegistryValue -Path $ifacePath -Name "TCPNoDelay" -Description "Restore Nagle buffering" | Out-Null
                } else {
                    Set-RegistryValue -Path $ifacePath -Name "TcpAckFrequency" -Value 1 -Type DWord -Description "Disable delayed TCP acknowledgements" | Out-Null
                    Set-RegistryValue -Path $ifacePath -Name "TCPNoDelay" -Value 1 -Type DWord -Description "Disable Nagle buffering" | Out-Null
                }
            }
        }
    }

    if (Test-OptimizationItemPlanned -Items $Items -ItemName "disableThrottling") {
        $throttlingEnabled = [bool](Get-ConfigItemTarget $Config "networkOptimization" "disableThrottling")
        $profilePath = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"
        if ($throttlingEnabled) {
            Remove-RegistryValue -Path $profilePath -Name "NetworkThrottlingIndex" -Description "Restore network throttling" | Out-Null
        } else {
            Set-RegistryValue -Path $profilePath -Name "NetworkThrottlingIndex" -Value -1 -Type DWord -Description "Disable multimedia network throttling" | Out-Null
        }
    }

    if (Test-OptimizationItemPlanned -Items $Items -ItemName "disableBandwidthLimit") {
        $bandwidthTarget = Get-ConfigItemTarget $Config "networkOptimization" "disableBandwidthLimit"
        $bandwidthPath = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\Psched"
        if ($bandwidthTarget -eq "systemDefault") {
            Remove-RegistryValue -Path $bandwidthPath -Name "NonBestEffortLimit" -Description "Restore default bandwidth reservation" | Out-Null
        } else {
            Set-RegistryValue -Path $bandwidthPath -Name "NonBestEffortLimit" -Value ([int]$bandwidthTarget) -Type DWord -Description "Set policy bandwidth reservation" | Out-Null
        }
    }

    if (Test-OptimizationItemPlanned -Items $Items -ItemName "optimizeDns") {
        $dnsTarget = Get-ConfigItemTarget $Config "networkOptimization" "optimizeDns"
        if ($dnsTarget -eq "cloudflare") {
            foreach ($adapter in $adapters) {
                if (Set-TrackedDnsServers -Adapter $adapter -ServerAddresses @("1.1.1.1", "1.0.0.1")) {
                    Write-LogItem -ItemName "DNS" -Description "$($adapter.Name) -> Cloudflare" -Status "SUCCESS"
                }
            }
        } elseif ($dnsTarget -eq "automatic") {
            foreach ($adapter in $adapters) { Reset-TrackedDnsServers -Adapter $adapter | Out-Null }
        }
    }

    if (Test-OptimizationItemPlanned -Items $Items -ItemName "disableNicPowerSave") {
        $nicPowerTarget = Get-ConfigItemTarget $Config "networkOptimization" "disableNicPowerSave"
        if ($nicPowerTarget -in @("enabled", "disabled")) {
            foreach ($adapter in $adapters) {
                Set-TrackedAdapterPowerManagement -Adapter $adapter -Target $nicPowerTarget | Out-Null
            }
        }
    }
}
