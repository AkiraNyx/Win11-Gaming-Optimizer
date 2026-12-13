#Requires -Version 5.1

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

$module = $null
try {
    $module = Import-Module -Name (Join-Path $PSScriptRoot 'modules\PerformanceStatus.psm1') -PassThru
    while ($null -ne ($command = [Console]::In.ReadLine())) {
        if ($command -cne 'sample' -and $command -cne 'sample-now') { throw 'Invalid monitoring command.' }
        $snapshot = Get-PerformanceSnapshot -RefreshGpu:($command -ceq 'sample-now')
        [Console]::Out.WriteLine(($snapshot | ConvertTo-Json -Depth 5 -Compress))
    }
} catch {
    $detail = $_.Exception.Message -replace '[\r\n]+', ' '
    [Console]::Error.WriteLine($detail.Substring(0, [math]::Min($detail.Length, 500)))
    exit 1
} finally {
    if ($null -ne $module) { Remove-Module -ModuleInfo $module }
}
