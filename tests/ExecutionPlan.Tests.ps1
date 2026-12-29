#Requires -Version 5.1
$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root "scripts\modules\Common.psm1") -Force

# Load only production planning functions. Never run the main script's mutation block.
$ast = [scriptblock]::Create((Get-Content (Join-Path $root "scripts\main.ps1") -Raw -Encoding UTF8)).Ast
foreach ($definition in $ast.FindAll({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst]
}, $true)) {
    . ([scriptblock]::Create($definition.Extent.Text))
}

$config = Read-OptimizationConfig -ConfigPath (Join-Path $root "config\presets\balanced.json")
foreach ($mode in 5, 6) {
    $config.categories.powerManagement.items.aggressiveBoost.target = $mode
    Assert-OptimizationConfig $config
}
$config.categories.powerManagement.items.aggressiveBoost.target = 7
$rejected = try { Assert-OptimizationConfig $config; $false } catch { $true }
if (-not $rejected) { throw "Unsupported Boost values must still fail validation" }
$config.categories.powerManagement.items.aggressiveBoost.target = 2
foreach ($value in @($true, $false, "true", "7", "SystemDefault", 0.5)) {
    $config.categories.windowsUpdate.items.deferQualityUpdates.target = $value
    $rejected = try { Assert-OptimizationConfig $config; $false } catch { $true }
    if (!$rejected) { throw "Invalid integer target accepted: $value" }
}
$config.categories.windowsUpdate.items.deferQualityUpdates.target = "systemDefault"
Assert-OptimizationConfig $config
$config.categories.storageOptimization.items.disableNtfsLog.diagnostic = "true"
$rejected = try { Assert-OptimizationConfig $config; $false } catch { $true }
if (!$rejected) { throw "String diagnostic accepted" }
$config.categories.storageOptimization.items.disableNtfsLog.diagnostic = $true

$config.categories.networkOptimization.items.optimizeDns.target = "cloudflare"
$config.categories.uiOptimization.items.disableTransparency.target = $false
$definitions = @("uiOptimization", "networkOptimization", "bootOptimization", "storageOptimization") | ForEach-Object { @{ Key = $_; Name = $_ } }
$status = @{
    uiOptimization = @{ disableTransparency = @{ currentValue = $true; available = $true } }
    networkOptimization = @{
        optimizeDns = @{ currentValue = "automatic"; available = $true; adapterGuids = @("11111111-2222-3333-4444-555555555555") }
        disableNagle = @{ currentValue = $null; available = $true; stateConsistent = $false; repairable = $true; adapterGuids = @("11111111-2222-3333-4444-555555555555") }
    }
    bootOptimization = @{ fastStartup = @{ currentValue = $false; available = $true } }
    storageOptimization = @{ disableHibernation = @{ currentValue = $true; available = $true } }
}
$config.categories.bootOptimization.items.fastStartup.target = $true
$config.categories.storageOptimization.items.disableHibernation.target = $true
$plan = @(New-OptimizationExecutionPlan $config $status $definitions $null)
if (-not ($plan | Where-Object { $_.Item -eq "optimizeDns" }).ShouldApply) { throw "Fixture must reproduce a newly actionable DNS target" }
$review = '[{"key":"uiOptimization.disableTransparency","current":true,"repair":false}]'
$scoped = @(Select-ReviewedPlan $plan $review)
Update-ExecutionPlanDependencies $scoped
if ($scoped.Count -ne 1 -or $scoped[0].Item -ne "disableTransparency" -or !$scoped[0].ShouldApply) { throw "Reconnection must not add new targets to the confirmed plan" }
$repair = '[{"key":"networkOptimization.disableNagle","current":null,"repair":true,"adapterGuids":["11111111-2222-3333-4444-555555555555"]}]'
if (-not (Select-ReviewedPlan $plan $repair).ShouldApply) { throw "Explicit repair should permit a known mixed state" }
foreach ($bad in @(
    $review.Replace("true", "false"),
    $review.Replace("disableTransparency", "unknown"),
    $repair.Replace("true", "false"),
    $repair.Replace("11111111", "22222222"),
    '[{"key":"networkOptimization.optimizeDns","current":"automatic","repair":false}]',
    '[{"key":"bootOptimization.fastStartup","current":false,"repair":false}]',
    '[]'
)) {
    $rejected = try { $null = Select-ReviewedPlan $plan $bad; $false } catch { $true }
    if (!$rejected) { throw "Invalid or stale review was accepted: $bad" }
}
($plan | Where-Object { $_.Item -eq "disableNagle" }).Repairable = $false
$rejected = try { $null = Select-ReviewedPlan $plan $repair; $false } catch { $true }
if (!$rejected) { throw "An unknown state cannot be force-repaired" }

$module = Import-Module (Join-Path $root "scripts\modules\SystemStatus.psm1") -Force -PassThru
& $module {
    $calls = @{ Services = @{}; Bcd = [Collections.ArrayList]::new() }
    function Get-RegistryValue {
        param($Path, $Name)
        if ($Name -in @("DeferQualityUpdates", "DeferFeatureUpdates", "EnableActivityFeed", "TcpAckFrequency")) { return 1 }
    }
    function Invoke-SystemStatusNativeProbe {
        param($FilePath, $ArgumentList)
        if ($FilePath -ne "bcdedit.exe") { return $null }
        [void]$calls.Bcd.Add($ArgumentList -join ' ')
        if ($ArgumentList[1] -eq "{current}") { return @{ Output = @("description numproc 2 useplatformclock Yes", "nx AlwaysOn", "bootlog Yes", "timeout 77") } }
        if ($ArgumentList[1] -eq "{bootmgr}") { return @{ Output = @("timeout 13", "nx AlwaysOff", "numproc 1") } }
    }
    function Get-Service {
        param($Name)
        $calls.Services[$Name]++
        [PSCustomObject]@{ Name = $Name; StartType = "Manual" }
    }
    function Get-NetAdapter { [PSCustomObject]@{ HardwareInterface = $true; Status = "Up"; InterfaceGuid = [guid]::NewGuid(); Name = "fixture" } }
    function Get-NetAdapterPowerManagement { throw "Unavailable" }
    function Get-CimInstance { param($ClassName) if ($ClassName -eq "Win32_ComputerSystem") { @{ TotalPhysicalMemory = 16GB; AutomaticManagedPagefile = $true } } }
    function Get-PhysicalDisk { return @() }
    function Get-ChildItem { return @() }
    function Get-MpPreference { return $null }
    function Get-MMAgent { return @{ MemoryCompression = $true } }
    $status = Get-SystemStatus
    if (($calls.Bcd -join ',') -ne "/enum {current},/enum {bootmgr}" -or $status.securityOptimization.optimizeDEP.currentValue -ne "AlwaysOn" -or
        $status.bootOptimization.reduceBootTimeout.currentValue -ne 13 -or !$status.bootOptimization.bootProcessorsFull.currentValue -or
        $status.cpuOptimization.disableHPET.currentValue -ne "systemDefault" -or !$status.bootOptimization.disableBootLog.currentValue) {
        throw "BCD probes must scope loader and manager separately and ignore descriptions"
    }
    if ($calls.Services.Count -ne 13 -or @($calls.Services.Values | Where-Object { $_ -ne 1 }).Count) { throw "Each service should be queried once" }
    foreach ($item in @($status.windowsUpdate.deferQualityUpdates, $status.windowsUpdate.deferFeatureUpdates,
        $status.privacyOptimization.disableActivityHistory, $status.networkOptimization.disableNagle)) {
        if (!$item.repairable -or $item.stateConsistent) { throw "Expected repairable status: $($item.description)" }
    }
    if ($status.networkOptimization.disableNicPowerSave.available -or $status.networkOptimization.disableNicPowerSave.repairable) {
        throw "A failed NIC probe must stay unknown"
    }
    if ($status.networkOptimization.optimizeDns.adapterGuids.Count -ne 1) { throw "No adapter identity in the review" }
    function Get-PhysicalDisk { return @{ MediaType='SSD' } }
    function Invoke-SystemStatusNativeProbe {
        param($FilePath,$ArgumentList)
        if ($FilePath -eq 'fsutil.exe' -and $ArgumentList[2] -eq 'DisableDeleteNotify') { return @{ Output = $fixture.Trim } }
    }
    function Get-CimInstance {
        param($ClassName)
        if ($ClassName -eq 'Win32_VideoController') { return @(@{Name='NVIDIA fixture'}, @{Name='AMD fixture'}) }
        if ($ClassName -eq 'Win32_ComputerSystem') { return @{ TotalPhysicalMemory = 16GB; AutomaticManagedPagefile = $true } }
    }
    function Get-ChildItem { return @(@{PSChildName='0000'},@{PSChildName='0001'}) }
    function Get-RegistryValue {
        param($Path, $Name)
        if ($Path -notmatch '\\000[01]$') { return $null }
        $vendor = if ($Path.EndsWith('0000')) { 'NVIDIA' } else { 'AMD' }
        if ($Name -eq 'DriverDesc') { return "$vendor mock" }
        if ($fixture.Fail) { throw 'Driver query failed' }
        if ($fixture.Partial -and $Name -eq 'EnableUlps') { return 1 }
        return (Get-OptimizerGpuPolicy $vendor)[$Name]
    }
    $fixture = @{ Trim=@('NTFS DisableDeleteNotify = 0','ReFS DisableDeleteNotify = 1'); Partial=$true }
    $mixed = Get-SystemStatus
    if (!$mixed.ssdOptimization.enableTrim.repairable -or $null -ne $mixed.ssdOptimization.enableTrim.currentValue) {
        throw 'Mixed TRIM must be offered for explicit repair only'
    }
    $fixture.Partial = $false
    $fixture.Trim = @('NTFS DisableDeleteNotify = 0','ReFS DisableDeleteNotify = 0')
    $complete = Get-SystemStatus
    if (!$complete.ssdOptimization.enableTrim.currentValue -or !$complete.ssdOptimization.enableTrim.stateConsistent) { throw 'Consistent TRIM status was lost' }
    $fixture.Fail = $true
    $fixture.Trim = @('NTFS DisableDeleteNotify = 0')
    $unknown = Get-SystemStatus
    if ($unknown.ssdOptimization.enableTrim.available) { throw 'Partial TRIM probe must remain unknown' }
    foreach ($key in 'nvidiaOptimize','amdOptimize') {
        if (!$mixed.gpuOptimization[$key].repairable -or $mixed.gpuOptimization[$key].currentValue -or
            !$complete.gpuOptimization[$key].currentValue -or $unknown.gpuOptimization[$key].available) {
            throw "Unexpected GPU status: $key"
        }
    }
}

# A failed scheme switch must not redirect a dependent CPU write to the old plan.
$source = Get-Content (Join-Path $root "scripts\main.ps1") -Raw -Encoding UTF8
$start = $source.IndexOf('$moduleMap = @{')
$end = $source.IndexOf('$verificationItems =', $start)
$categories = @(@{Key='powerManagement'}, @{Key='cpuOptimization'})
$plannedItems = @([pscustomobject]@{Category='powerManagement';Item='ultimatePerformancePlan'}, [pscustomobject]@{Category='cpuOptimization';Item='disableCoreParking'})
function Set-OptimizationChangeSession {}
function Test-OptimizationChangeJournalHealthy { return $true }
function Write-LogEntry {}
function Add-OptimizationSessionError {}
function Invoke-PowerManagementOptimization { throw 'fixture activation failed' }
function Invoke-CPUOptimization { $script:cpuRan = $true }
$script:cpuRan = $false
. ([scriptblock]::Create($source.Substring($start,$end-$start)))
if ($script:cpuRan -or $failures.Count -ne 1 -or $failures[0] -notmatch 'activation failed') { throw "Failed scheme switch must block dependent writes" }
Write-Output "Execution plan and status regression tests passed"
