<#
.SYNOPSIS
  Remove the NUT service and tray icon installed by Install.ps1. Run elevated.
  NUT files in -InstallDir are kept unless -Purge. Use -RestoreHidDriver to drop the WinUSB binding so
  Windows tries its own HID stack again (useful after an EcoFlow firmware update to test native support).
#>
[CmdletBinding()]
param([string]$InstallDir = 'C:\NUT', [switch]$RestoreHidDriver, [switch]$Purge)
$ErrorActionPreference = 'Continue'
# Wait-NutStopped matches processes by their path: it needs an absolute folder (not a drive root) and 64-bit
# PowerShell (32-bit cannot read the paths of 64-bit processes).
if (-not [Environment]::Is64BitProcess) { throw 'Run this from 64-bit PowerShell (32-bit PowerShell cannot see the paths of 64-bit NUT processes).' }
$InstallDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallDir)
if (($InstallDir.TrimEnd('\') + '\') -eq [IO.Path]::GetPathRoot($InstallDir)) { throw "-InstallDir must be a folder, not a drive root ($InstallDir)." }
$InstallDir = $InstallDir.TrimEnd('\')

# Wait until no process runs from under $Dir (NutTray excluded: it holds nothing in bin\). After the timeout,
# stop only those specific PIDs. Returns whatever is still running afterwards.
function Wait-NutStopped([string]$Dir, [int]$Seconds = 30) {
    $prefix = [IO.Path]::GetFullPath($Dir).TrimEnd('\') + '\'
    $running = {
        $ErrorActionPreference = 'SilentlyContinue'
        @(Get-Process | Where-Object { $_.Name -ne 'NutTray' -and $_.Path -and $_.Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) })
    }
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        $left = & $running
        if ($left.Count -eq 0) { return @() }
        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $deadline)
    foreach ($p in $left) {
        Write-Host "    still running after $Seconds s, stopping PID $($p.Id) ($($p.Name))" -ForegroundColor Yellow
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Seconds 2
    return (& $running)
}

Get-Process NutTray -ErrorAction SilentlyContinue | Stop-Process -Force
Unregister-ScheduledTask -TaskName 'NutTray' -Confirm:$false -ErrorAction SilentlyContinue
Get-ChildItem 'HKCU:\Control Panel\NotifyIconSettings' -ErrorAction SilentlyContinue | Where-Object {
    (Get-ItemProperty $_.PSPath).ExecutablePath -like '*\NutTray.exe' } | Remove-Item -Recurse
Write-Host 'tray icon removed'

if (Test-Path "$InstallDir\bin\nut.exe") {
    & "$InstallDir\bin\nut.exe" stop 2>&1 | Out-Null   # nut.exe reports on stderr; 5.1 would show it as an error
    & "$InstallDir\bin\nut.exe" -U 2>&1 | Out-Null
    Write-Host 'NUT service removed'
}
# nut.exe stop returns before upsd/upsmon/the drivers have exited; they keep bin\*.dll open.
$stillRunning = @()
if (Test-Path $InstallDir) { $stillRunning = @(Wait-NutStopped $InstallDir 30) }

if ($RestoreHidDriver) {
    # Delete the Zadig-generated WinUSB driver package for Interface 0; Windows falls back to hidusb on rescan.
    # Single-interface firmware has no MI_00 child: the driver sits on the device itself (instance
    # USB\VID_3746&PID_FFFF\*). A composite parent (usbccgp) is never touched.
    $targets = @(Get-PnpDevice | Where-Object {
        $_.InstanceId -like 'USB\VID_3746&PID_FFFF&MI_00\*' -or
        ($_.InstanceId -like 'USB\VID_3746&PID_FFFF\*' -and
         (Get-PnpDeviceProperty -InstanceId $_.InstanceId -KeyName DEVPKEY_Device_Service -ErrorAction SilentlyContinue).Data -ne 'usbccgp') })
    # Only the driver packages actually bound to the EcoFlow, and only if Zadig (provider libwdi) made them.
    # Collect them before the devices are removed. Other libwdi packages on this PC are never touched.
    $boundInfs = @{}
    foreach ($d in $targets) {
        $inf = [string](Get-PnpDeviceProperty -InstanceId $d.InstanceId -KeyName DEVPKEY_Device_DriverInfPath -ErrorAction SilentlyContinue).Data
        if ($inf -match '^oem\d+\.inf$') { $boundInfs[$inf.ToLowerInvariant()] = $true }
    }
    foreach ($d in $targets) {
        pnputil /remove-device "$($d.InstanceId)" | Out-Null
    }
    # pnputil prints one block per package, separated by a blank line; labels are localized, so match by value.
    $blocks = ((pnputil /enum-drivers) -join "`n") -split "`n\s*`n"
    foreach ($inf in $boundInfs.Keys) {
        $block = $blocks | Where-Object { [regex]::Match($_, 'oem\d+\.inf', 'IgnoreCase').Value -eq $inf } | Select-Object -First 1
        if ($block -and $block -match '(?im)^[^:\r\n]+:\s*libwdi\s*$') {
            pnputil /delete-driver $inf /uninstall /force | Out-Null
            Write-Host "removed driver package $inf (provider libwdi)"
        } else {
            Write-Host "left driver package $inf alone: its provider is not libwdi (not made by Zadig)" -ForegroundColor Yellow
        }
    }
    pnputil /scan-devices | Out-Null
    Write-Host 'HID interface handed back to the Windows HID stack (expect Code 10 again unless the firmware is fixed)'
}

if ($Purge -and (Test-Path $InstallDir)) {
    $failure = $null
    try { Remove-Item $InstallDir -Recurse -Force -ErrorAction Stop } catch { $failure = $_.Exception.Message }
    if (-not (Test-Path $InstallDir)) {
        Write-Host "deleted $InstallDir"
    } else {
        $left = @(Get-ChildItem $InstallDir -Recurse -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })
        Write-Host "NOT fully deleted: $InstallDir ($($left.Count) files left)" -ForegroundColor Yellow
        if ($failure) { Write-Host "  reason: $failure" -ForegroundColor Yellow }
        foreach ($p in $stillRunning) { Write-Host "  process still running from there: $($p.Name) (PID $($p.Id))" -ForegroundColor Yellow }
        $left | Select-Object -First 5 | ForEach-Object { Write-Host "  left: $($_.FullName)" -ForegroundColor Yellow }
        Write-Host '  Close whatever holds them (or reboot) and run again with -Purge.' -ForegroundColor Yellow
    }
}
