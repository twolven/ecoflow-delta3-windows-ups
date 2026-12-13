<#
.SYNOPSIS
  Set up an EcoFlow DELTA 3 Plus / RIVER 3 Plus (USB ID 3746:FFFF) as a monitored UPS on Windows using
  Network UPS Tools, with a taskbar battery icon. Works around the firmware HID-descriptor bug that makes
  Windows' native "HID UPS Battery" fail with Code 10.

.DESCRIPTION
  Steps (re-run freely; a re-run keeps the shutdown command and low-battery threshold you set, and an
  existing Bluetooth ups.conf from ble\Install-EcoFlowBLE.ps1 is kept):
    0. Check the EcoFlow is present on USB (skipped with -NoUsb).
    1. Download the NUT for Windows release and unpack it to -InstallDir (default C:\NUT).
    2. Write NUT config (standalone, upsd on 127.0.0.1 only, random upsmon password).
    3. Bind the WinUSB driver to the UPS's HID interface (Interface 0) with Zadig - ONE manual click
       (skipped with -NoUsb).
    4. Install + start the "Network UPS Tools" service and verify it reads the battery (verification is
       skipped with -NoUsb).
    5. Install the tray icon (tray\NutTray.cs, built with the csc.exe that ships in Windows) as a logon task
       and start it.

  Must be run elevated (service install, driver install).

.PARAMETER InstallDir
  Where NUT lives. Default C:\NUT.
.PARAMETER NutVersion
  NUT release tag to download. Default 2.8.5 (first release with the EcoFlow HID subdriver).
.PARAMETER LowBatteryPercent
  Charge % at which NUT declares LB and shuts the PC down. The EcoFlow reports its own LB threshold as 0,
  which would mean "never", so this is overridden. Default 15.
.PARAMETER SkipZadig
  Skip the driver step (already done, or you did it by hand).
.PARAMETER NoTray
  Don't install the tray icon.
.PARAMETER NoUsb
  For a unit whose USB link is dead and that will be monitored over Bluetooth instead: skip the USB
  detection and the Zadig driver step, and skip the upsc check (the USB driver has no device to read, so
  it reports no data). NUT, its config, the service and the tray are still installed. Next step:
  ble\Install-EcoFlowBLE.ps1, which switches the config to the Bluetooth bridge.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = 'C:\NUT',
    [string]$NutVersion = '2.8.5',
    [ValidateRange(5, 90)][int]$LowBatteryPercent = 15,
    [switch]$SkipZadig,
    [switch]$NoTray,
    [switch]$NoUsb
)
$ErrorActionPreference = 'Stop'
# Windows PowerShell 5.1 on older Windows 10 may default to TLS 1.0/1.1, which api.github.com rejects.
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
# 5.1's progress bar makes Invoke-WebRequest extremely slow.
$ProgressPreference = 'SilentlyContinue'
$VidPid = 'VID_3746&PID_FFFF'
$UpsName = 'ecoflow'

function Step($m) { Write-Host "`n==> $m" -ForegroundColor Cyan }
function Ok($m)   { Write-Host "    $m" -ForegroundColor Green }
function Warn($m) { Write-Host "    $m" -ForegroundColor Yellow }

# Random alphanumeric string from the OS CSPRNG (rejection sampling: 248 = 4 x 62, so no modulo bias).
function New-RandomPassword([int]$Length = 24) {
    $alphabet = [char[]]'0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz'
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $byte = New-Object byte[] 1
        $text = New-Object Text.StringBuilder
        while ($text.Length -lt $Length) {
            $rng.GetBytes($byte)
            if ($byte[0] -lt 248) { [void]$text.Append($alphabet[$byte[0] % 62]) }
        }
        return $text.ToString()
    } finally { $rng.Dispose() }
}

# Run a native command and return only its stdout lines. Under $ErrorActionPreference = 'Stop', Windows
# PowerShell 5.1 turns every redirected stderr line into a terminating error, and NUT 2.8.5's upsc.exe prints
# "Init SSL without certificate database" to stderr even on success. So run with 'Continue' and keep only strings.
# The redirection must sit on the native call itself: redirecting a script block that wraps it still lets 5.1
# print each stderr line as a red NativeCommandError.
function Invoke-Native([string]$Exe, [string[]]$Arguments = @()) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { @(& $Exe @Arguments 2>&1 | Where-Object { $_ -is [string] }) }
    finally { $ErrorActionPreference = $previous }
}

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

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole('Administrators')
if (-not $isAdmin) { throw 'Run this from an elevated PowerShell (service + driver install need it).' }
# Wait-NutStopped matches processes by their path: it needs an absolute folder (not a drive root) and 64-bit
# PowerShell (32-bit cannot read the paths of 64-bit processes).
if (-not [Environment]::Is64BitProcess) { throw 'Run this from 64-bit PowerShell (32-bit PowerShell cannot see the paths of 64-bit NUT processes).' }
$InstallDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallDir)
if (($InstallDir.TrimEnd('\') + '\') -eq [IO.Path]::GetPathRoot($InstallDir)) { throw "-InstallDir must be a folder, not a drive root ($InstallDir)." }
$InstallDir = $InstallDir.TrimEnd('\')

# Re-run settings. A Bluetooth ups.conf (dummy-ups -> ecoflow_ble@) from ble\Install-EcoFlowBLE.ps1 is kept as it is,
# and then there is no USB device to detect, bind or query, so behave as if -NoUsb was given.
$etc = "$InstallDir\etc"
$keepBleConfig = $false
$existingUpsConf = ''
if (Test-Path "$etc\ups.conf") {
    $existingUpsConf = [string](Get-Content "$etc\ups.conf" -Raw)
    if ($existingUpsConf -match '(?m)^\s*driver\s*=\s*dummy-ups' -and $existingUpsConf -match 'ecoflow_ble@') { $keepBleConfig = $true }
}
if ($keepBleConfig -and -not $NoUsb) {
    Warn 'ups.conf is the Bluetooth config from ble\Install-EcoFlowBLE.ps1: skipping USB detection, the driver step and the upsc check (as with -NoUsb).'
    $NoUsb = [switch]$true
}
# Keep the threshold of an existing USB config unless -LowBatteryPercent was passed explicitly.
if (-not $keepBleConfig -and -not $PSBoundParameters.ContainsKey('LowBatteryPercent') -and
    $existingUpsConf -match '(?m)^\s*override\.battery\.charge\.low\s*=\s*(\d+)') {
    $existingLow = [int]$Matches[1]
    if ($existingLow -ge 5 -and $existingLow -le 90) { $LowBatteryPercent = $existingLow; Ok "keeping the existing low-battery threshold ($existingLow%)" }
}

# ---------------------------------------------------------------- 0. is the UPS even here?
$desc = 'EcoFlow'
$iface = $null          # the device the driver is bound to: the MI_00 child if there is one, else the root device
if ($NoUsb) {
    if (-not $keepBleConfig) { Warn '-NoUsb: skipping USB detection and the driver step. Continue with ble\Install-EcoFlowBLE.ps1 afterwards.' }
} else {
    Step "Looking for the EcoFlow on USB ($VidPid)"
    $root = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like "USB\$VidPid\*" } | Select-Object -First 1
    if (-not $root) { throw "No EcoFlow (USB\$VidPid) present. Plug the USB-C 'HID' port into this PC with a DATA cable and re-run (or use -NoUsb to set up for Bluetooth)." }
    $hidIf = Get-PnpDevice -PresentOnly | Where-Object { $_.InstanceId -like "USB\$VidPid&MI_00\*" } | Select-Object -First 1
    $desc = (Get-PnpDeviceProperty -InstanceId $root.InstanceId -KeyName DEVPKEY_Device_BusReportedDeviceDesc).Data
    Ok "Found: $desc ($($root.InstanceId))"
    if ($hidIf) {
        $iface = $hidIf
        $svc = (Get-PnpDeviceProperty -InstanceId $iface.InstanceId -KeyName DEVPKEY_Device_Service).Data
        $prob = (Get-PnpDeviceProperty -InstanceId $iface.InstanceId -KeyName DEVPKEY_Device_ProblemCode).Data
        Ok "HID interface: driver=$svc problem=$prob"
        if ($svc -eq 'HidUsb' -and $prob -eq 0) {
            Warn "Interface 0 is running under Windows' own HID stack with no error - your firmware may not have the bug."
            Warn "Check Device Manager > Batteries for 'HID UPS Battery' before continuing; if it is there you don't need this."
        }
    } else {
        # Single-interface firmware: the root device itself is the HID interface, so that is what gets the driver.
        $rootService = (Get-PnpDeviceProperty -InstanceId $root.InstanceId -KeyName DEVPKEY_Device_Service).Data
        if ($rootService -eq 'usbccgp') {
            throw "The EcoFlow is a composite device (driver usbccgp) but has no MI_00 child, so there is no HID interface to bind. Binding WinUSB to the whole composite device would break it. Unplug and replug the cable and re-run; if it persists, run docs\Dump-UsbDescriptors.ps1 and open an issue."
        }
        $iface = $root
        Warn 'No MI_00 child found - single-interface firmware? Using the device itself as the HID interface.'
    }
}

# ---------------------------------------------------------------- 1. NUT
Step "NUT for Windows $NutVersion -> $InstallDir"
if (Test-Path "$InstallDir\bin\usbhid-ups.exe") {
    Ok "already installed: $(Invoke-Native "$InstallDir\bin\usbhid-ups.exe" @('-V') | Select-Object -First 1)"
} else {
    $rel = Invoke-RestMethod "https://api.github.com/repos/networkupstools/nut/releases/tags/v$NutVersion"
    $assets = @($rel.assets | Where-Object { $_.name -like 'NUT-for-Windows-x86_64-RELEASE-*.7z' })
    # Prefer the "-fixNSS" respin if the release has one, else the highest name.
    $asset = $assets | Where-Object { $_.name -like '*fixNSS*' } | Sort-Object { $_.name } -Descending | Select-Object -First 1
    if (-not $asset) { $asset = $assets | Sort-Object { $_.name } -Descending | Select-Object -First 1 }
    if (-not $asset) { throw "No NUT-for-Windows asset on release v$NutVersion" }
    $tmp = Join-Path $env:TEMP "nut-$NutVersion"
    New-Item -ItemType Directory -Force $tmp | Out-Null
    $7z = @("$env:ProgramFiles\7-Zip\7z.exe", "$env:LOCALAPPDATA\Programs\7-Zip\7z.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
    $tar = "$env:WINDIR\System32\tar.exe"     # Windows 11 23H2+ ships a libarchive tar that reads .7z
    Write-Host "    downloading $($asset.name) ($([math]::Round($asset.size/1MB)) MB)"
    Invoke-WebRequest $asset.browser_download_url -OutFile "$tmp\nut.7z"
    if (Test-Path "$tmp\x") { Remove-Item "$tmp\x" -Recurse -Force }
    $extracted = $false
    if ($7z) {
        & $7z x "$tmp\nut.7z" "-o$tmp\x" -y | Out-Null
        if ($LASTEXITCODE -eq 0) { $extracted = $true } else { Warn "7-Zip failed (exit $LASTEXITCODE)." }
    }
    if (-not $extracted -and (Test-Path $tar)) {
        New-Item -ItemType Directory -Force "$tmp\x" | Out-Null
        & $tar -xf "$tmp\nut.7z" -C "$tmp\x"
        if ($LASTEXITCODE -eq 0) { $extracted = $true } else { Warn "Windows tar failed (exit $LASTEXITCODE)." }
    }
    if (-not $extracted) { throw 'Could not unpack the NUT release: install 7-Zip (winget install 7zip.7zip), or use Windows 11 23H2+ whose built-in tar reads .7z.' }
    $mingw = Get-ChildItem "$tmp\x" -Recurse -Directory -Filter mingw64 | Select-Object -First 1
    if (-not $mingw) { throw 'mingw64 directory not found inside the NUT archive' }
    New-Item -ItemType Directory -Force $InstallDir | Out-Null
    Copy-Item "$($mingw.FullName)\*" $InstallDir -Recurse -Force
    Ok "installed: $(Invoke-Native "$InstallDir\bin\usbhid-ups.exe" @('-V') | Select-Object -First 1)"
}

# ---------------------------------------------------------------- 2. config
Step 'NUT configuration'
$pw = New-RandomPassword 24
# From here to the end of step 4 NUT may be stopped. If anything throws (or Ctrl+C) before step 4 has restarted it,
# the finally block below starts it again so a failed re-run does not leave monitoring off.
$nutStoppedByUs = $false
$serviceStepDone = $false
try {
# On a re-run the service holds files in etc\ and bin\ open: stop it (and only processes running from
# $InstallDir) before writing. Step 4 starts it again.
if (Test-Path "$InstallDir\bin\nut.exe") {
    Write-Host '    making sure NUT is stopped before writing its config'
    $nutService = Get-Service -Name 'Network UPS Tools' -ErrorAction SilentlyContinue
    if ($nutService -and $nutService.Status -ne 'Stopped') { $nutStoppedByUs = $true }
    [void](Invoke-Native "$InstallDir\bin\nut.exe" @('stop'))
    $left = @(Wait-NutStopped $InstallDir 30)
    if ($left.Count -gt 0) { throw "NUT processes still running from ${InstallDir}: $(($left | ForEach-Object { "$($_.Name) ($($_.Id))" }) -join ', ')" }
}
Set-Content "$etc\nut.conf" "MODE=standalone`n"
# A re-run after ble\Install-EcoFlowBLE.ps1 must not swap the Bluetooth config back to the USB driver.
if ($keepBleConfig) {
    Warn 'ups.conf is the Bluetooth (dummy-ups) config from ble\Install-EcoFlowBLE.ps1 - keeping it.'
    if ($PSBoundParameters.ContainsKey('LowBatteryPercent')) {
        $rx = '(?m)^(\s*override\.battery\.charge\.low\s*=\s*)\d+'
        if ($existingUpsConf -match $rx) {
            $updated = [regex]::Replace($existingUpsConf, $rx, { param($m) $m.Groups[1].Value + $LowBatteryPercent })
            # Exactly one trailing CRLF, no extra newline from Set-Content: repeated runs leave the file byte-identical.
            $updated = $updated.TrimEnd("`r", "`n") + "`r`n"
            Set-Content "$etc\ups.conf" $updated -NoNewline
            Ok "updated override.battery.charge.low to $LowBatteryPercent in the Bluetooth config (the bridge's own low-battery.txt is unchanged)"
        } else {
            Warn "no override.battery.charge.low line in the Bluetooth config to update; edit $etc\ups.conf by hand."
        }
    }
}
if (-not $keepBleConfig) { Set-Content "$etc\ups.conf" @"
[$UpsName]
    driver = usbhid-ups
    port = auto
    vendorid = 3746
    productid = ffff
    desc = "$desc"
    pollfreq = 10
    # The firmware reports battery.charge.low = 0, so NUT would never raise LB. Compute it ourselves.
    ignorelb
    override.battery.charge.low = $LowBatteryPercent
    override.battery.runtime.low = 0
"@ }
Set-Content "$etc\upsd.conf" "LISTEN 127.0.0.1 3493`n"
Set-Content "$etc\upsd.users" @"
[monuser]
    password = $pw
    upsmon primary
"@
# Keep the SHUTDOWNCMD line of an existing upsmon.conf: the tray's shutdown on/off and countdown live there.
$shutdownLine = 'SHUTDOWNCMD "C:\\Windows\\System32\\shutdown.exe /s /t 30 /c \"UPS battery low - NUT is shutting the PC down\""'
if (Test-Path "$etc\upsmon.conf") {
    $keptShutdown = [regex]::Match([string](Get-Content "$etc\upsmon.conf" -Raw), '(?m)^[ \t]*SHUTDOWNCMD[ \t]+[^\r\n]*')
    if ($keptShutdown.Success) { $shutdownLine = $keptShutdown.Value.Trim(); Ok 'keeping the existing SHUTDOWNCMD (shutdown setting and countdown)' }
}
Set-Content "$etc\upsmon.conf" @"
MONITOR $UpsName@127.0.0.1 1 monuser $pw primary
MINSUPPLIES 1
$shutdownLine
POLLFREQ 5
POLLFREQALERT 5
HOSTSYNC 15
DEADTIME 30
POWERDOWNFLAG "$($etc -replace '\\','\\')\\killpower"
RBWARNTIME 43200
NOCOMMWARNTIME 300
FINALDELAY 5
"@
if ($keepBleConfig) { Ok 'wrote nut.conf upsd.conf upsd.users upsmon.conf (ups.conf: Bluetooth config kept)' }
else { Ok "wrote nut.conf ups.conf upsd.conf upsd.users upsmon.conf (LB at $LowBatteryPercent%)" }

# ---------------------------------------------------------------- 3. WinUSB on Interface 0
Step 'Driver for the HID interface'
$svcNow = if ($iface) { (Get-PnpDeviceProperty -InstanceId $iface.InstanceId -KeyName DEVPKEY_Device_Service).Data } else { '' }
if ($NoUsb) {
    Warn '-NoUsb: driver step skipped.'
} elseif ($svcNow -in 'WinUSB', 'libusbK', 'libusb0') {
    Ok "already bound to $svcNow"
} elseif ($SkipZadig) {
    Warn "-SkipZadig given; interface is on '$svcNow'. usbhid-ups will not be able to open it until it is on WinUSB."
} else {
    $tmp = Join-Path $env:TEMP 'zadig'; New-Item -ItemType Directory -Force $tmp | Out-Null
    if (-not (Test-Path "$tmp\zadig.exe")) {
        $z = Invoke-RestMethod 'https://api.github.com/repos/pbatard/libwdi/releases/latest'
        $za = $z.assets | Where-Object { $_.name -like 'zadig-*.exe' } | Select-Object -First 1
        Invoke-WebRequest $za.browser_download_url -OutFile "$tmp\zadig.exe"
    }
    Set-Content "$tmp\zadig.ini" "[general]`nadvanced_mode = false`nexit_on_success = true`n[device]`nlist_all = true`ninclude_hubs = false`ntrim_whitespaces = true`n[driver]`ndefault_driver = 0`n"
    Write-Host ''
    Write-Host '    Zadig will open. In it:' -ForegroundColor Yellow
    if ($hidIf) {
        Write-Host "      1. Dropdown -> '$desc (Interface 0)'   (NOT Interface 1/2 - those are the serial port)" -ForegroundColor Yellow
    } else {
        Write-Host "      1. Dropdown -> '$desc'   (this firmware has a single interface)" -ForegroundColor Yellow
    }
    Write-Host '      2. Target driver should read WinUSB -> click "Replace Driver"' -ForegroundColor Yellow
    Write-Host '    It closes itself on success.' -ForegroundColor Yellow
    Start-Process "$tmp\zadig.exe" -WorkingDirectory $tmp -Wait
    $svcNow = (Get-PnpDeviceProperty -InstanceId $iface.InstanceId -KeyName DEVPKEY_Device_Service).Data
    $which = if ($hidIf) { 'Interface 0' } else { 'The device' }
    if ($svcNow -ne 'WinUSB') { throw "$which is on '$svcNow', not WinUSB. Re-run Zadig and pick the right entry." }
    Ok "$which -> WinUSB"
}

# ---------------------------------------------------------------- 4. service
Step 'NUT service'
[void](Invoke-Native "$InstallDir\bin\nut.exe" @('restart'))
$serviceStepDone = $true
if ($keepBleConfig) {
    Ok 'Bluetooth monitoring is already configured (ups.conf kept); NUT restarted. No USB detection, driver step or upsc check was done.'
} elseif ($NoUsb) {
    Warn '-NoUsb: not verifying with upsc. The USB driver has no device to read, so NUT reports no data until the'
    Warn "Bluetooth bridge is installed. Next step: ble\Install-EcoFlowBLE.ps1 (see ble\README.md; pass -NutDir '$InstallDir' if not C:\NUT)."
} else {
    Start-Sleep 8
    $vars = Invoke-Native "$InstallDir\bin\upsc.exe" @("$UpsName@127.0.0.1")
    if (-not ($vars -match '^ups\.status:')) {
        Write-Host ($vars -join "`n")
        throw 'upsd is up but the driver is not reporting. Check: usbhid-ups.exe -a ecoflow -DD'
    }
    $status = ($vars | Select-String '^ups\.status: (.*)').Matches[0].Groups[1].Value
    $charge = ($vars | Select-String '^battery\.charge: (.*)').Matches[0].Groups[1].Value
    Ok "service running - ups.status=$status battery.charge=$charge%"
}
} finally {
    if ($nutStoppedByUs -and -not $serviceStepDone) {
        Warn 'The install did not get as far as restarting NUT; starting it again so monitoring is not left off.'
        [void](Invoke-Native "$InstallDir\bin\nut.exe" @('start'))
    }
}

# ---------------------------------------------------------------- 5. tray
if (-not $NoTray) {
    Step 'Tray icon'
    $trayDir = "$InstallDir\tray"
    New-Item -ItemType Directory -Force $trayDir | Out-Null
    # Build NutTray.exe from source with the C# compiler that ships in every Windows install (no SDK needed).
    $csc = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    if (-not (Test-Path $csc)) { throw "csc.exe not found at $csc (needs .NET Framework 4.x, present on all supported Windows)." }
    Get-Process NutTray -ErrorAction SilentlyContinue | Stop-Process -Force
    & $csc /nologo /target:winexe "/out:$trayDir\NutTray.exe" /r:System.Drawing.dll /r:System.Windows.Forms.dll "$PSScriptRoot\tray\NutTray.cs"
    if ($LASTEXITCODE -ne 0) { throw 'NutTray.cs failed to compile' }
    Ok "built $trayDir\NutTray.exe"

    # Tray icons are per-session, so the task is registered for the console user (may differ from the elevated one).
    $user = (Get-CimInstance Win32_ComputerSystem).UserName
    if (-not $user) { $user = "$env:USERDOMAIN\$env:USERNAME" }
    $act = New-ScheduledTaskAction -Execute "$trayDir\NutTray.exe" -Argument "$UpsName 127.0.0.1 3493" -WorkingDirectory $trayDir
    $trig = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trig.Delay = 'PT10S'
    $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName 'NutTray' -Action $act -Trigger $trig -Settings $set -User $user -RunLevel Limited -Force | Out-Null
    Start-ScheduledTask -TaskName 'NutTray'
    Ok "logon task 'NutTray' registered for $user and started"

    # Windows 11 hides new tray icons in the overflow flyout by default. The per-app "always show" switch is
    # HKCU\Control Panel\NotifyIconSettings\<id>\IsPromoted; the key appears the first time the icon is shown.
    # This runs as the elevated user, so it can only flip it when that is also the console user.
    $promoted = $false
    for ($i = 0; $i -lt 10 -and -not $promoted; $i++) {
        Start-Sleep 1
        Get-ChildItem 'HKCU:\Control Panel\NotifyIconSettings' -ErrorAction SilentlyContinue | ForEach-Object {
            if ((Get-ItemProperty $_.PSPath).ExecutablePath -like '*\NutTray.exe') {
                Set-ItemProperty $_.PSPath -Name IsPromoted -Value 1 -Type DWord; $promoted = $true
            }
        }
    }
    if ($promoted) { Ok 'tray icon set to always-visible' }
    else { Warn 'could not auto-pin the icon: Settings > Personalization > Taskbar > Other system tray icons > NutTray = On' }
}

Write-Host ''
if ($keepBleConfig) {
    Write-Host 'Done. Bluetooth monitoring was already configured and has been kept.' -ForegroundColor Green
} elseif ($NoUsb) {
    Write-Host 'Done (no USB). Next: ble\Install-EcoFlowBLE.ps1 to monitor over Bluetooth.' -ForegroundColor Green
} else {
    Write-Host "Done. Query any time:  `"$InstallDir\bin\upsc.exe`" $UpsName@127.0.0.1" -ForegroundColor Green
}
