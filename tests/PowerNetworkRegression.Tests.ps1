#Requires -Version 5.1

$ErrorActionPreference = "Stop"

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message (expected: $Expected; actual: $Actual)"
    }
}

function Assert-Match {
    param([string]$Actual, [string]$Pattern, [string]$Message)
    if ($Actual -notmatch $Pattern) {
        throw "$Message"
    }
}

$repositoryRoot = Split-Path -Parent $PSScriptRoot
$commonPath = Join-Path $repositoryRoot "scripts\modules\Common.psm1"
$networkPath = Join-Path $repositoryRoot "scripts\modules\NetworkOptimization.psm1"
$changeTrackingPath = Join-Path $repositoryRoot "scripts\utils\ChangeTracking.psm1"
$commonSource = Get-Content -LiteralPath $commonPath -Raw
$networkSource = Get-Content -LiteralPath $networkPath -Raw
$changeTrackingSource = Get-Content -LiteralPath $changeTrackingPath -Raw

Assert-Match $commonSource 'ArgumentList @\("/qh", \$SchemeGuid, \$Subgroup, \$Setting\)' "Power snapshots must query hidden settings"
Assert-Match $changeTrackingSource 'ArgumentList @\("/qh", \$scheme, \$subgroup, \$setting\)' "Power restore verification must query hidden settings"
Assert-Match $networkSource '(?s)Disable-NetAdapterPowerManagement[^}]+Wait-NetAdapterPowerManagementReady' "Disabling adapter power management must wait for restart completion"
Assert-Match $networkSource '(?s)Enable-NetAdapterPowerManagement[^}]+Wait-NetAdapterPowerManagementReady' "Enabling adapter power management must wait for restart completion"
Assert-Match $changeTrackingSource '(?s)Set-NetAdapterPowerManagement @parameters\s+\$updated = Wait-NetAdapterPowerManagementReady' "Adapter power restore must wait before verification"

# Match main.ps1: load optimization modules, then republish the global utility module.
Import-Module -Name $commonPath -Force
Import-Module -Name $networkPath -Force
$changeTrackingModule = Import-Module -Name $changeTrackingPath -Force -PassThru
$networkModule = Get-Module NetworkOptimization
$resolvedWaitSource = & $networkModule { (Get-Command Wait-NetAdapterPowerManagementReady -ErrorAction Stop).Source }
Assert-Equal $resolvedWaitSource "ChangeTracking" "The network module must resolve the republished readiness wait"

$waitState = @{ AdapterChecks = 0; PowerChecks = 0; Sleeps = 0 }
$readyPower = & $changeTrackingModule {
    param($State)
    function Get-NetAdapter {
        param([string]$Name)
        $State.AdapterChecks++
        return [PSCustomObject]@{ Status = if ($State.AdapterChecks -eq 1) { "Disconnected" } else { "Up" } }
    }
    function Get-NetAdapterPowerManagement {
        param([string]$Name)
        $State.PowerChecks++
        if ($State.PowerChecks -eq 1) { throw "Adapter is restarting" }
        return [PSCustomObject]@{ ArpOffload = "Disabled" }
    }
    function Start-Sleep {
        param([int]$Milliseconds)
        $State.Sleeps++
    }
    try {
        Wait-NetAdapterPowerManagementReady -Name "Ethernet" -PollIntervalMilliseconds 1
    } finally {
        Remove-Item Function:\Get-NetAdapter -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\Get-NetAdapterPowerManagement -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -Force -ErrorAction SilentlyContinue
    }
} $waitState
Assert-Equal $readyPower.ArpOffload "Disabled" "The readiness wait must return readable power-management state"
Assert-Equal $waitState.AdapterChecks 3 "The readiness wait must poll until the adapter is Up and readable"
Assert-Equal $waitState.PowerChecks 2 "The readiness wait must retry transient power-query failures"
Assert-Equal $waitState.Sleeps 2 "The readiness wait must pause between failed probes"

$timeoutError = & $changeTrackingModule {
    function Get-NetAdapter { return [PSCustomObject]@{ Status = "Disconnected" } }
    function Start-Sleep { throw "A zero-second timeout must not sleep" }
    try {
        Wait-NetAdapterPowerManagementReady -Name "Ethernet" -TimeoutSeconds 0
        return ""
    } catch {
        return $_.Exception.Message
    } finally {
        Remove-Item Function:\Get-NetAdapter -Force -ErrorAction SilentlyContinue
        Remove-Item Function:\Start-Sleep -Force -ErrorAction SilentlyContinue
    }
}
Assert-Match $timeoutError "Timed out waiting for network adapter 'Ethernet'.*Up.*readable power-management settings" "A readiness timeout must identify the adapter and required state"

$adapterGuid = "132aeb61-cc2d-4c1b-ba34-6f16a421d8ed"
$dnsBehavior = & $changeTrackingModule {
    param($AdapterGuid)
    $state = @{ Static = "1.1.1.1,1.0.0.1"; Writes = [System.Collections.ArrayList]::new() }
    $adapter = [PSCustomObject]@{ InterfaceIndex = 23; Name = "Renamed adapter"; InterfaceGuid = "{$AdapterGuid}" }
    $other = [PSCustomObject]@{ InterfaceIndex = 11; Name = "Old adapter"; InterfaceGuid = "{24052bb9-01c4-445b-928a-b1d5800874a3}" }
    function Get-NetAdapter { [CmdletBinding()] param([switch]$IncludeHidden) return @($adapter, $other) }
    function Get-ItemProperty {
        [CmdletBinding()] param([string]$LiteralPath)
        if (-not $LiteralPath.EndsWith("\{$AdapterGuid}")) { throw "Incorrect registry identity: $LiteralPath" }
        [PSCustomObject]@{ NameServer = $state.Static }
    }
    function Get-DnsClientServerAddress {
        [CmdletBinding()] param([int]$InterfaceIndex, [string]$AddressFamily)
        if ($InterfaceIndex -ne 23 -or $AddressFamily -ne "IPv4") { throw "Unexpected DNS interface or family" }
        [PSCustomObject]@{ InterfaceAlias = $adapter.Name; AddressFamily = $AddressFamily; ServerAddresses = @($state.Static -split ',') }
    }
    function Set-DnsClientServerAddress {
        [CmdletBinding()] param($InputObject, [string[]]$ServerAddresses, [switch]$ResetServerAddresses)
        if ($InputObject.InterfaceAlias -ne $adapter.Name -or $InputObject.AddressFamily -ne "IPv4") { throw "Unexpected DNS mutation target" }
        $state.Static = if ($ResetServerAddresses) { "" } else { $ServerAddresses -join ',' }
        [void]$state.Writes.Add($state.Static)
    }
    $bracedPath = Get-OptimizerAdapterIpv4RegistryPath -Adapter $adapter
    $barePath = Get-OptimizerAdapterIpv4RegistryPath -Adapter ([PSCustomObject]@{ InterfaceGuid = $AdapterGuid })
    $operation = [PSCustomObject]@{
        Kind = "DnsServers"; Target = "11"; NewValue = @("1.1.1.1", "1.0.0.1"); OriginalValue = @("9.9.9.9", "149.112.112.112")
        Metadata = [PSCustomObject]@{ InterfaceGuid = $AdapterGuid; InterfaceName = "Old adapter"; WasAutomatic = $false }
    }
    Invoke-OperationRestore -Operation $operation
    $guidResult = $state.Static
    Invoke-OperationRestore -Operation $operation
    $guidWrites = $state.Writes.Count

    $operation.Metadata.PSObject.Properties.Remove("InterfaceGuid")
    $operation.Metadata.InterfaceName = "No matching adapter"
    $legacyMismatch = try { Invoke-OperationRestore -Operation $operation } catch { $_.Exception.Message }
    $operation.Target = "23"
    $operation.Metadata.InterfaceName = $adapter.Name
    $state.Static = "8.8.8.8"
    $legacyDrift = try { Invoke-OperationRestore -Operation $operation } catch { $_.Exception.Message }
    $operation.Metadata.WasAutomatic = $true
    $legacyUnknown = try { Invoke-OperationRestore -Operation $operation } catch { $_.Exception.Message }
    $guardedWrites = $state.Writes.Count
    $operation.Metadata.WasAutomatic = $false
    $state.Static = "1.1.1.1,1.0.0.1"
    Invoke-OperationRestore -Operation $operation
    [PSCustomObject]@{ BracedPath = $bracedPath; BarePath = $barePath; GuidResult = $guidResult; GuidWrites = $guidWrites; LegacyMismatch = $legacyMismatch; LegacyDrift = $legacyDrift; LegacyUnknown = $legacyUnknown; GuardedWrites = $guardedWrites; LegacyResult = $state.Static }
} $adapterGuid
Assert-Equal $dnsBehavior.BracedPath $dnsBehavior.BarePath "Registry path must normalize both net adapter GUID forms"
Assert-Equal $dnsBehavior.GuidResult "9.9.9.9,149.112.112.112" "DNS restore must follow the stable GUID after rename and reindex"
Assert-Equal $dnsBehavior.GuidWrites 1 "Verified DNS replay must be idempotent"
Assert-Match $dnsBehavior.LegacyMismatch 'Could not verify the network adapter' "Legacy identity drift must fail closed"
Assert-Match $dnsBehavior.LegacyDrift 'does not match the applied DNS settings' "Legacy DNS must verify the expected state before changing it"
Assert-Match $dnsBehavior.LegacyUnknown 'cannot verify the original DNS mode' "An ambiguous legacy automatic flag cannot authorize a DHCP reset"
Assert-Equal $dnsBehavior.GuardedWrites 1 "Rejected legacy restores must not write DNS values"
Assert-Equal $dnsBehavior.LegacyResult "9.9.9.9,149.112.112.112" "Verified legacy static DNS must remain recoverable"

$registryModule = Import-Module -Name (Join-Path $repositoryRoot "scripts\utils\Registry.psm1") -PassThru
$dwordValue = & $registryModule {
    $state = @{ Value = 10 }
    function Get-RegistryValueState { param($Path, $Name) [PSCustomObject]@{ KeyExists = $true; ValueExists = $true; Type = "DWord"; Value = [int]$state.Value } }
    function Add-RegistryChangeRecord { return "mock-change" }
    function Set-OptimizationChangeResult { }
    function Test-Path { return $true }
    function New-ItemProperty { param($Path, $Name, $Value, $PropertyType, [switch]$Force, $ErrorAction) $state.Value = $Value }
    $path = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Multimedia\SystemProfile"
    Set-RegistryValue -Path $path -Name "NetworkThrottlingIndex" -Value 4294967295 -Type DWord | Out-Null
    if ($state.Value -isnot [int] -or $state.Value -ne -1) { throw "Registry writes must normalize the DWORD bit pattern before verification" }
    $state.Value = 10
    $change = [PSCustomObject]@{ OriginalExists = $true; OriginalValue = 4294967295; Metadata = [PSCustomObject]@{ Path = $path; Name = "NetworkThrottlingIndex"; OriginalType = "DWord" } }
    Restore-RegistryChangeRecord -Change $change
    $state.Value
}
Assert-Equal $dwordValue -1 "Legacy DWORD snapshots must restore the same bit pattern"

Write-Output "Power and network regression tests passed"
