#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-That([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

$root = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $root 'scripts\modules\QuickOptimization.psm1') -Force
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'scripts\quick-optimize.ps1'), [ref]$null, [ref]$null)
$constants = @('$reclaimLimit', '$idleCpuShare', '$idleTransferLimit', '$reclaimSettleMs', '$reclaimFollowUpMs')
$functions = @('Get-QuickActiveProtection', 'Get-QuickReclaimSnapshot', 'Invoke-QuickMemoryReclaim')
$fixtureCode = @($ast.EndBlock.Statements | Where-Object {
    ($_ -is [Management.Automation.Language.AssignmentStatementAst] -and $_.Left.Extent.Text -in $constants) -or
    ($_ -is [Management.Automation.Language.FunctionDefinitionAst] -and $_.Name -in $functions)
})
Assert-That ($fixtureCode.Count -eq ($constants.Count + $functions.Count)) 'The fixture must execute the worker reclaim code and constants'
. ([scriptblock]::Create(($fixtureCode.Extent.Text -join [Environment]::NewLine)))

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;

namespace Win11Optimizer {
    public static class QuickNative {
        public static int[] Windows;
        public static readonly List<int> TrimmedPids = new List<int>();
        public static int CacheCalls;
        public static bool CacheResult;

        public static int[] VisibleWindowOwners() { return Windows; }
        public static int ForegroundWindowOwner() { return Windows[0]; }

        public static bool TryTrimWorkingSet(int pid, long createdAt, string sid, int expectedForeground, Action beforeMutation) {
            beforeMutation();
            TrimmedPids.Add(pid);
            return true;
        }

        public static bool TryFlushSystemFileCache(int expectedForeground, Action beforeMutation) {
            beforeMutation();
            if (ForegroundWindowOwner() != expectedForeground) return false;
            CacheCalls++;
            return CacheResult;
        }
    }
}
'@

function New-Load($Available, $LowMemory, $FileCache, $CommitCharge = 20GB) {
    return @{
        MemoryTotal = 16GB; MemoryAvailable = $Available; LowMemory = $LowMemory
        FileCacheResidentBytes = $FileCache; CommitCharge = $CommitCharge; CommitLimit = 32GB
    }
}

function Get-QuickOptimizationLoad($Query) { $script:samples.Dequeue() }
function Get-QuickOptimizationSnapshot($SessionId, $UserSid) { $processes }
function Get-QuickOptimizationActiveAudioProcessIds {
    if ($SwitchForeground) { [Win11Optimizer.QuickNative]::Windows = [int[]]@(8888) }
    $script:audioOwners
}
function Test-QuickReleaseRequested { $false }
function Start-Sleep([int]$Milliseconds) { $script:waits.Add($Milliseconds) }
function Write-QuickDiagnostic([string]$Message) { $script:diagnostics.Add($Message) }

$processes = @(1..6 | ForEach-Object {
    [pscustomobject]@{
        Id = 1000 + $_; ParentId = 0; Name = "Fixture$_"; ImagePath = "D:\Fixture$_\Idle.exe"
        Protection = $null; SessionId = 1; WorkingSet = 1024MB - (64MB * $_); Cpu = 0; CreatedAt = $_; TransferBytes = 10MB
    }
})
$fixturePlan = @($processes | ForEach-Object { [pscustomobject]@{ Process = $_; Baseline = $_.PSObject.Copy(); Memory = $true; CpuShare = 0 } })
$high = New-Load 1536MB $true 512MB
$relieved = New-Load 8GB $false 320MB 21GB
$follow = New-Load 8704MB $false 384MB 22GB

function Invoke-TestReclaim($Initial, $Loads, $Plan = $fixturePlan, [int[]]$Visible = @(), [int[]]$Audio = @(), [bool]$CacheResult = $true, [switch]$SwitchForeground) {
    [Win11Optimizer.QuickNative]::Windows = [int[]](@(9999) + $Visible)
    [Win11Optimizer.QuickNative]::TrimmedPids.Clear()
    [Win11Optimizer.QuickNative]::CacheCalls = 0
    [Win11Optimizer.QuickNative]::CacheResult = $CacheResult
    $script:audioOwners = $Audio
    $script:samples = [Collections.Generic.Queue[object]]::new()
    $script:waits = [Collections.Generic.List[int]]::new()
    $script:diagnostics = [Collections.Generic.List[string]]::new()
    foreach ($load in $Loads) { $script:samples.Enqueue($load) }

    $result = @{}
    $memoryQuery = $null
    $OwnerProcessId = 9999
    $session = 1
    $userSid = 'S-1-5-21-111-222-333-1000'
    $startup = [Diagnostics.Stopwatch]::StartNew()
    $script:gateCalls = 0
    $state = Invoke-QuickMemoryReclaim $Plan $Initial (Get-QuickOptimizationPressure $Initial $Initial) ([Action]{ $script:gateCalls++ })
    Assert-That ($script:samples.Count -eq 0) 'The worker took an unexpected number of samples'
    Assert-That ($script:gateCalls -eq ([Win11Optimizer.QuickNative]::TrimmedPids.Count + [Win11Optimizer.QuickNative]::CacheCalls)) 'Each mutation must pass the gate'
    return @{
        Pressure = $state.MemoryPressure; Reclaim = $result.memoryReclaim
        Trims = [Win11Optimizer.QuickNative]::TrimmedPids.ToArray(); CacheCalls = [Win11Optimizer.QuickNative]::CacheCalls
        Waits = $script:waits.ToArray()
    }
}

$early = Invoke-TestReclaim $high @($high, $relieved, $follow)
Assert-That ($early.Trims.Count -eq 1 -and $early.Reclaim.trimAttempts -eq 1 -and $early.CacheCalls -eq 0 -and
    !$early.Pressure -and $early.Reclaim.fileCache -eq 'not-needed') 'Relief after a trim must stop subsequent trims and cache flushing'
Assert-That (($early.Waits -join ',') -eq '250,1200' -and $early.Reclaim.before.availableBytes -eq 1536MB -and
    $early.Reclaim.after.availableBytes -eq 8GB -and $early.Reclaim.after.commitChargeBytes -eq 21GB -and
    $early.Reclaim.followUp.availableBytes -eq 8704MB -and $early.Reclaim.followUp.commitChargeBytes -eq 22GB) 'Keep actual before, after and follow-up snapshots'

$bounded = Invoke-TestReclaim $high ((@($high) * 8) + $follow) -Visible @(1001) -Audio @(1002)
Assert-That (($bounded.Trims -join ',') -eq '1003,1004,1005' -and $bounded.Reclaim.trimAttempts -eq 3 -and
    $bounded.Reclaim.trimmed.Count -eq 3 -and $bounded.CacheCalls -eq 1 -and $bounded.Reclaim.fileCache -eq 'flushed') 'Trim at most three verified idle processes and flush a confirmed cache only once'

$noLow = New-Load 1536MB $false 512MB
$smallCache = New-Load 1536MB $true 511MB
$unknownCache = New-Load 1536MB $true $null
foreach ($unconfirmed in @($noLow, $smallCache, $unknownCache)) {
    $initiallyDenied = Invoke-TestReclaim $unconfirmed @() -Plan @()
    $currentlyDenied = Invoke-TestReclaim $high @($unconfirmed) -Plan @()
    foreach ($denied in @($initiallyDenied, $currentlyDenied)) {
        Assert-That ($denied.CacheCalls -eq 0 -and $denied.Reclaim.fileCache -eq 'not-confirmed' -and
            $null -eq $denied.Reclaim.after -and $null -eq $denied.Reclaim.followUp) 'Both snapshots must confirm low-memory status and substantial resident file cache'
    }
}

$cacheRelieved = Invoke-TestReclaim $high @($relieved) -Plan @()
Assert-That ($cacheRelieved.CacheCalls -eq 0 -and $cacheRelieved.Reclaim.fileCache -eq 'not-needed') 'A fresh pressure sample must prevent unnecessary cache flushing'
$cacheFailed = Invoke-TestReclaim $high @($high, $high, $follow) -Plan @() -CacheResult $false
Assert-That ($cacheFailed.CacheCalls -eq 1 -and $cacheFailed.Reclaim.fileCache -eq 'failed' -and
    $null -ne $cacheFailed.Reclaim.after -and $null -ne $cacheFailed.Reclaim.followUp) 'A reported cache failure must remain distinct from successful actions'

$switched = Invoke-TestReclaim $high @() -SwitchForeground
Assert-That ($switched.Trims.Count -eq 0 -and $switched.CacheCalls -eq 0) 'A foreground change must stop active reclamation'
$fixturePlan[0].Baseline.TransferBytes = 9MB
$fixturePlan[1].Baseline.TransferBytes = $null
$fixturePlan[2].Baseline.WorkingSet = 200MB
$fixturePlan[3].CpuShare = 0.2
$fixturePlan[4].Process = $processes[4].PSObject.Copy()
$processes[4].TransferBytes += 2MB
$idleOnly = Invoke-TestReclaim $high @($high, $relieved, $follow)
Assert-That (($idleOnly.Trims -join ',') -eq '1006') 'Skip missing I/O, new growth, active CPU, and reads or writes during either check'

Write-Output 'Quick memory reclaim orchestration tests passed'
