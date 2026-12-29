#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

function Assert-That([bool]$Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}

$root = Split-Path $PSScriptRoot -Parent
$scriptPath = Join-Path $root 'scripts\quick-optimize.ps1'
$powerShell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
try { $sid = $identity.User.Value } finally { $identity.Dispose() }
$self = [Diagnostics.Process]::GetCurrentProcess()
$directory = Join-Path ([IO.Path]::GetTempPath()) "win11opt-recovery-fixture-$([Guid]::NewGuid().ToString('N'))"
$previousDataDirectory = $env:WIN11OPTIMIZER_DATA_DIR
[void][IO.Directory]::CreateDirectory($directory)
$env:WIN11OPTIMIZER_DATA_DIR = $directory

function Invoke-TestRecovery {
    # A failed replay deliberately emits diagnostics even though its response is valid JSON.
    $ErrorActionPreference = 'Continue'
    $lines = & $powerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scriptPath -RecoverOnly 2>$null
    if ($LASTEXITCODE -ne 0) { throw "Recovery worker exited with $LASTEXITCODE" }
    return ($lines -join "`n") | ConvertFrom-Json -ErrorAction Stop
}

try {
    $ast = [Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
    $writeFunction = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-QuickRecoveryJournal' }, $true)
    Assert-That ($null -ne $writeFunction) 'Could not find the production recovery journal writer'
    . ([scriptblock]::Create($writeFunction.Extent.Text))
    $maximumJournalBytes = 1MB

    foreach ($name in 'Write-QuickTargetPreimage','Restore-QuickTarget') {
        $definition = $ast.Find({ param($node) $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }
    $userSid = $sid
    $session = [math]::Max(1, $self.SessionId)
    $targets = [Collections.Generic.List[object]]::new()
    $rowsWritten = 0
    foreach ($index in 1..20) {
        $entry = [pscustomobject]@{
            Id = 10000 + $index; Name = 'fixture'; CreatedAt = 1
            CpuPending = $true; MemoryPending = $true; RestoreError = $null
            Target = [pscustomobject]@{ CpuApplied = $false; AppliedThreadCount = 0 }
            Journal = Join-Path $directory "quick-optimization-$([guid]::NewGuid()).json.recovery"
            Rows = @()
        }
        $entry.Target | Add-Member ScriptMethod RestoreCpuAdjustment { return $true }
        $entry.Target | Add-Member ScriptMethod RestoreMemoryAdjustment { return $true }
        $entry.Target | Add-Member ScriptMethod Dispose {}
        $targets.Add($entry)
        Write-QuickTargetPreimage $entry 0 0
        $entry.Target.CpuApplied = $true
        foreach ($tid in 1..8) {
            Write-QuickTargetPreimage $entry $tid 1
            $entry.Target.AppliedThreadCount++
            $rowsWritten += $entry.Rows.Count
            if ($entry.Rows.Count -ne ($tid + 1)) { throw 'Cross-process rows included in recovery journal' }
        }
    }
    Assert-That ($rowsWritten -eq 880) 'Preimage serialization must scale by target with at most nine rows per file'
    $other = [IO.File]::ReadAllText($targets[1].Journal)
    Restore-QuickTarget 0 $false $true
    $left = [IO.File]::ReadAllText($targets[0].Journal) | ConvertFrom-Json
    Assert-That ($left.rows.Count -eq 1 -and $left.rows[0].tid -eq 0 -and [IO.File]::ReadAllText($targets[1].Journal) -ceq $other) 'Memory relief must retain CPU and leave other targets intact'
    for ($index=$targets.Count - 1; $index -ge 0; $index--) { Restore-QuickTarget $index }
    Assert-That ($targets.Count -eq 0 -and @(Get-ChildItem -LiteralPath $directory -File).Count -eq 0) 'Final recovery must remove all per-process journals'

    if ($self.SessionId -eq 0) {
        $interactiveJournal = Join-Path $directory "quick-optimization-$([Guid]::NewGuid()).json.recovery"
        $fixtureRow = [ordered]@{ pid = $self.Id; name = 'isolated fixture'; processCreatedAt = '1'; tid = 0; threadCreatedAt = '0' }
        Write-QuickRecoveryJournal $interactiveJournal $sid 1 @($fixtureRow)
        Assert-That ((Invoke-TestRecovery).outcome -eq 'restore-failed' -and [IO.File]::Exists($interactiveJournal)) 'Session 0 must not replay an interactive recovery journal'
        Write-Output 'Quick optimization recovery journal rejects Session 0 and preserves the fixture'
        return
    }

    Assert-That ((Invoke-TestRecovery).outcome -eq 'nothing-to-restore') 'An empty directory must report no pending restore'

    $matchingJournal = Join-Path $directory "quick-optimization-$([Guid]::NewGuid()).json.recovery"
    $foreignJournal = Join-Path $directory "quick-optimization-$([Guid]::NewGuid()).json.recovery"
    $staleRow = [ordered]@{ pid = $self.Id; name = 'isolated fixture'; processCreatedAt = '1'; tid = 0; threadCreatedAt = '0' }
    Write-QuickRecoveryJournal $matchingJournal $sid $self.SessionId @($staleRow)
    # The same journal is rewritten for additional preimages before a second adjustment.
    $staleThread = [ordered]@{ pid = $self.Id; name = 'isolated fixture'; processCreatedAt = '1'; tid = 1; threadCreatedAt = '1' }
    Write-QuickRecoveryJournal $matchingJournal $sid $self.SessionId @($staleRow, $staleThread)
    $journalOnDisk = [IO.File]::ReadAllText($matchingJournal) | ConvertFrom-Json
    Assert-That ($journalOnDisk.rows.Count -eq 2) 'Atomic replacement must publish the complete updated recovery journal'
    Write-QuickRecoveryJournal $foreignJournal $sid ($self.SessionId + 1) @($staleRow)
    $outcome = Invoke-TestRecovery
    Assert-That ($outcome.outcome -eq 'restored' -and $outcome.remaining.Count -eq 0) 'A stale process identity must be safely skipped and cleared'
    Assert-That (![IO.File]::Exists($matchingJournal) -and [IO.File]::Exists($foreignJournal)) 'Current session records must clear without touching other sessions'

    Import-Module (Join-Path $root 'scripts\modules\QuickOptimization.psm1') -Force
    Initialize-QuickOptimizationNative
    $selfCreatedAt = $self.StartTime.ToFileTimeUtc()
    $target = [Win11Optimizer.QuickNative+Target]::Open($self.Id, $selfCreatedAt, $sid)
    if ($target) {
        try {
            $fixtureThread = $self.Threads | Where-Object { $target.ReadThreadMemoryPriority($_.Id) -eq 5 } | Select-Object -First 1
            if ($fixtureThread) {
                $beforeRecord = [Action[int,long]]{
                    param([int]$threadId, [long]$threadCreatedAt)
                    $row = [ordered]@{
                        pid = $self.Id; name = 'isolated fixture'; processCreatedAt = [string]$selfCreatedAt
                        tid = $threadId; threadCreatedAt = [string]$threadCreatedAt
                    }
                    Write-QuickRecoveryJournal $matchingJournal $sid $self.SessionId @($row)
                }
                $target.Apply($false, [int[]]@($fixtureThread.Id), $null, $beforeRecord)
                if ($target.MemoryApplied) {
                    Assert-That ([IO.File]::Exists($matchingJournal) -and $target.ReadThreadMemoryPriority($fixtureThread.Id) -eq 4) 'The isolated test thread must have a committed preimage before its temporary setting'
                    # A new worker recovers through the disk journal, without this target's in-memory restore state.
                    $outcome = Invoke-TestRecovery
                    Assert-That ($outcome.outcome -eq 'restored' -and ![IO.File]::Exists($matchingJournal) -and
                        $target.ReadThreadMemoryPriority($fixtureThread.Id) -eq 5) 'A later worker must restore the isolated live thread and clear its journal'
                    Write-Output 'A new recovery worker restored an isolated live thread from its journal'
                } elseif ([IO.File]::Exists($matchingJournal)) {
                    Assert-That ((Invoke-TestRecovery).outcome -eq 'restored') 'Preimages for setters that did not run must clear without changes'
                }
            }
        } finally {
            try { [void]$target.Restore() } finally { $target.Dispose() }
        }
    }

    # Bad identities must keep their journal and prevent another optimization from starting.
    $bad = [ordered]@{ pid = $self.Id; name = 'malformed fixture'; processCreatedAt = '1'; tid = 0; threadCreatedAt = '1' }
    Write-QuickRecoveryJournal $matchingJournal $sid $self.SessionId @($bad)
    $outcome = Invoke-TestRecovery
    Assert-That ($outcome.outcome -eq 'restore-failed' -and [IO.File]::Exists($matchingJournal)) 'Malformed current-session records must remain available for diagnosis'

    # PID 4 is rejected before opening a process, giving a valid record that cannot be restored.
    $unrestorable = [ordered]@{ pid = 4; name = 'unrestorable fixture'; processCreatedAt = '1'; tid = 0; threadCreatedAt = '0' }
    Write-QuickRecoveryJournal $matchingJournal $sid $self.SessionId @($unrestorable)
    $report = Join-Path $directory "quick-optimization-$([Guid]::NewGuid()).json"
    & $powerShell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $scriptPath -OwnerProcessId $self.Id -ReportPath $report
    if ($LASTEXITCODE -ne 0) { throw "Quick optimization worker exited with $LASTEXITCODE" }
    $blocked = [IO.File]::ReadAllText($report) | ConvertFrom-Json
    Assert-That ($blocked.outcome -eq 'failed' -and $blocked.reason -eq 'pending-restoration' -and ![IO.File]::Exists("$report.gate")) 'An unresolved journal must block mutation before the gate'
    Assert-That ($blocked.pendingRecovery.outcome -eq 'restore-failed' -and $blocked.pendingRecovery.remaining.Count -eq 1 -and
        $blocked.pendingRecovery.remaining[0].pid -eq 4) 'Quick optimization must report the current recovery attempt and its remaining PID'
} finally {
    $self.Dispose()
    $env:WIN11OPTIMIZER_DATA_DIR = $previousDataDirectory
    # Remove only the isolated fixture's known regular files.
    foreach ($file in @(Get-ChildItem -LiteralPath $directory -File -Force)) { [IO.File]::Delete($file.FullName) }
    [IO.Directory]::Delete($directory)
}

Write-Output 'Quick optimization recovery journal regression tests passed'
