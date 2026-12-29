#Requires -Version 5.1
$ErrorActionPreference = 'Stop'

function Assert-MemReductIdentity($Process, $Session, $Sid) {
    # Keep a handle to this instance across the graceful exit attempt.
    $null = $Process.Handle
    $image = $Process.MainModule
    $info = $image.FileVersionInfo
    $instance = Get-CimInstance Win32_Process -Filter "ProcessId=$($Process.Id)" -ErrorAction Stop
    $owner = Invoke-CimMethod -InputObject $instance -MethodName GetOwnerSid -ErrorAction Stop
    if ($owner.ReturnValue -ne 0 -or $owner.Sid -ne $Sid -or $instance.SessionId -ne $Session -or
        !$image.FileName -or $instance.ExecutablePath -ne $image.FileName -or
        [IO.Path]::GetFileName($image.FileName) -ne 'memreduct.exe' -or $info.OriginalFilename -ne 'memreduct.exe' -or
        $info.CompanyName -ne 'Henry++' -or $info.ProductName -ne 'Mem Reduct') {
        throw "Refusing to stop an unverified Mem Reduct process (PID $($Process.Id))."
    }

    # Portable installations have no uninstall entry.
    $locations = @(foreach ($root in 'HKLM:\SOFTWARE', 'HKLM:\SOFTWARE\WOW6432Node', 'HKCU:\Software') {
        $key = "$root\Microsoft\Windows\CurrentVersion\Uninstall\memreduct"
        if (Test-Path -LiteralPath $key) {
            $location = (Get-ItemProperty -LiteralPath $key -ErrorAction Stop).InstallLocation
            if ($location) { [IO.Path]::Combine($location.Trim().Trim('"'), 'memreduct.exe') }
        }
    })
    if ($locations.Count -and $locations -notcontains $image.FileName) {
        throw "Mem Reduct does not match the registered installation."
    }
}

$session = (Get-Process -Id $PID).SessionId
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
foreach ($process in @(Get-Process -Name 'MemReduct' -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session)) {
    try {
        if ($process.HasExited) { continue }
        Assert-MemReductIdentity $process $session $sid
        if ($process.CloseMainWindow() -and $process.WaitForExit(2000)) { continue }
        if ($process.HasExited) { continue }
        Assert-MemReductIdentity $process $session $sid
        Stop-Process -InputObject $process -Force -ErrorAction Stop
        if (!$process.WaitForExit(5000)) { throw 'Timed out waiting for Mem Reduct to stop.' }
    } catch {
        if (!$process.HasExited) { throw }
    } finally { $process.Dispose() }
}
if (@(Get-Process -Name 'MemReduct' -ErrorAction SilentlyContinue | Where-Object SessionId -eq $session).Count) {
    throw 'Mem Reduct is still running.'
}
Write-Output 'Mem Reduct stopped'
