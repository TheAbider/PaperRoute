<#
PaperRoute client setup. Runs once per workstation, elevated (or as SYSTEM
through your RMM). Normally launched by the join command, which copies this
folder from the package share to Program Files and runs it from there.

  - trusts the print server (and only it) for Point and Print driver installs
  - pre-installs any staged driver packages that Point and Print cannot deliver
  - installs the reconcile task that keeps printer connections in sync

Output is a single status line, so RMM job logs stay readable.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$paperRouteVersion = '1.1.4'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$winPrincipal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $winPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Output "$env:COMPUTERNAME : FAIL setup must run elevated"
    exit 1
}

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$cfgFile = Join-Path $here 'config.json'
if (-not (Test-Path $cfgFile)) {
    Write-Output "$env:COMPUTERNAME : FAIL config.json missing next to setup.ps1"
    exit 1
}
$cfg = Get-Content $cfgFile -Raw | ConvertFrom-Json

# --- 1. Point and Print policy -------------------------------------------
# Lets standard users install printer drivers, but only from the servers
# named in ServerList. See docs/SECURITY.md for what each value does.
$pp = 'HKLM:\Software\Policies\Microsoft\Windows NT\Printers\PointAndPrint'
New-Item $pp -Force | Out-Null
Set-ItemProperty $pp Restricted -Type DWord -Value 1
Set-ItemProperty $pp RestrictDriverInstallationToAdministrators -Type DWord -Value 0
Set-ItemProperty $pp NoWarningNoElevationOnInstall -Type DWord -Value 1
Set-ItemProperty $pp UpdatePromptSettings -Type DWord -Value 2
Set-ItemProperty $pp TrustedServers -Type DWord -Value 1
Set-ItemProperty $pp ServerList -Type String -Value "$($cfg.serverName);$($cfg.serverIp)"

# --- 2. staged driver packages --------------------------------------------
$driverNotes = @()
$shareRoot = "\\$($cfg.serverIp)\$($cfg.shareName)"
net use $shareRoot "$($cfg.sharePassword)" /user:"$($cfg.serverName)\$($cfg.shareUser)" 2>&1 | Out-Null
$shareOk = ($LASTEXITCODE -eq 0)
try {
    $packages = @()
    if (-not $shareOk) {
        $driverNotes += 'package share unreachable, driver packages skipped'
    } elseif (Test-Path "$shareRoot\drivers") {
        $packages = @(Get-ChildItem "$shareRoot\drivers" -Directory -ErrorAction SilentlyContinue)
    }
    foreach ($pkgDir in $packages) {
        $manifestFile = Join-Path $pkgDir.FullName 'manifest.json'
        if (-not (Test-Path $manifestFile)) { continue }
        $man = $null
        try { $man = Get-Content $manifestFile -Raw | ConvertFrom-Json } catch { $man = $null }
        if (-not $man -or -not $man.driverName) { $driverNotes += "$($pkgDir.Name) bad manifest"; continue }
        if (Get-PrinterDriver -Name $man.driverName -ErrorAction SilentlyContinue) {
            $driverNotes += "$($man.driverName) present"
            continue
        }

        # Not the temp folder: as SYSTEM, that's one where everybody may create files.
        $stage = Join-Path $env:ProgramFiles ('PaperRouteDriver-' + $pkgDir.Name)
        Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
        Copy-Item $pkgDir.FullName $stage -Recurse -Force

        if ($man.mode -eq 'inf') {
            $infFile = Join-Path (Join-Path $stage 'inf') $man.inf
            pnputil.exe /add-driver "$infFile" /install 2>&1 | Out-Null
            Add-PrinterDriver -Name $man.driverName -ErrorAction SilentlyContinue
        } elseif ($man.mode -eq 'raw') {
            # No INF to install from, so replay the driver the crude way:
            # files into the spool driver directory plus the registry export,
            # with the spooler stopped so nothing holds the files open.
            $spool = Join-Path $env:windir 'System32\spool\drivers\x64\3'
            $skippedFiles = 0
            try {
                Stop-Service -Name Spooler -Force
                foreach ($f in @(Get-ChildItem (Join-Path $stage 'files') -File -ErrorAction SilentlyContinue)) {
                    try { Copy-Item $f.FullName (Join-Path $spool $f.Name) -Force -ErrorAction Stop } catch { $skippedFiles++ }
                }
                reg.exe import (Join-Path $stage 'driver.reg') 2>&1 | Out-Null
            } finally {
                Start-Service -Name Spooler -ErrorAction SilentlyContinue
            }
            if ($skippedFiles -gt 0) { $driverNotes += "$($man.driverName) $skippedFiles file(s) not copied (in use)" }
            Start-Sleep -Seconds 3
        } else {
            $driverNotes += "$($man.driverName) unknown mode '$($man.mode)'"
            Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
            continue
        }

        if (Get-PrinterDriver -Name $man.driverName -ErrorAction SilentlyContinue) {
            $driverNotes += "$($man.driverName) installed"
        } else {
            $driverNotes += "$($man.driverName) FAILED"
        }
        Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
    }
} finally {
    net use $shareRoot /delete 2>&1 | Out-Null
}
if ($driverNotes.Count -eq 0) { $driverNotes = @('none staged') }

# --- 3. local install ------------------------------------------------------
# The folder is replaced wholesale and locked to admin-write (Users read
# only). ProgramData's default ACL would let any local user pre-create it
# and swap in their own payload for every other user's reconcile task.
$root = 'C:\ProgramData\PaperRoute'
Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue
if (Test-Path $root) {
    Write-Output "$env:COMPUTERNAME : FAIL cannot replace $root (check its ownership)"
    exit 1
}
New-Item $root -ItemType Directory -Force | Out-Null
# SIDs, not names, so this works on any display language:
# S-1-5-32-544 = Administrators, S-1-5-18 = SYSTEM, S-1-5-32-545 = Users.
# Ownership is forced first: a user who recreated the folder between the
# delete and New-Item above would otherwise keep implicit WRITE_DAC.
& icacls.exe $root /setowner '*S-1-5-32-544' | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Output "$env:COMPUTERNAME : FAIL could not take ownership of $root (icacls exit $LASTEXITCODE)"
    exit 1
}
& icacls.exe $root /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
if ($LASTEXITCODE -ne 0) {
    Write-Output "$env:COMPUTERNAME : FAIL could not set permissions on $root (icacls exit $LASTEXITCODE)"
    exit 1
}
# Nothing may be in it yet: whoever made a file before the rights were set still owns that file.
if (Get-ChildItem $root -Force) {
    Write-Output "$env:COMPUTERNAME : FAIL somebody else put files into $root"
    exit 1
}
Copy-Item (Join-Path $here 'reconcile.ps1') (Join-Path $root 'reconcile.ps1') -Force
Copy-Item (Join-Path $here 'uninstall.ps1') (Join-Path $root 'uninstall.ps1') -Force
Copy-Item $cfgFile (Join-Path $root 'config.json') -Force

# wscript launches the reconciler with no console flash for logged-on users.
@'
CreateObject("WScript.Shell").Run "powershell.exe -NoProfile -ExecutionPolicy Bypass -File ""C:\ProgramData\PaperRoute\reconcile.ps1""", 0, False
'@ | Set-Content (Join-Path $root 'launch.vbs') -Encoding ASCII

# --- 4. reconcile task -----------------------------------------------------
# Runs as the logged-on user (BUILTIN\Users principal): printer connections
# and default printer choice are per-user state.
$hours = 10
$parsedHours = 0
if ([int]::TryParse([string]$cfg.reconcileEveryHours, [ref]$parsedHours) -and $parsedHours -ge 1) { $hours = $parsedHours }
$action = New-ScheduledTaskAction -Execute 'wscript.exe' -Argument '//B //Nologo "C:\ProgramData\PaperRoute\launch.vbs"'
$trigRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Hours $hours) -RepetitionDuration (New-TimeSpan -Days 3650)
$trigLogon = New-ScheduledTaskTrigger -AtLogOn
$usersName = (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')).Translate([System.Security.Principal.NTAccount]).Value
$taskPrincipal = New-ScheduledTaskPrincipal -GroupId $usersName
$taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -Hidden
Register-ScheduledTask -TaskName 'PaperRoute Reconcile' -Action $action -Trigger $trigRepeat, $trigLogon -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null

$taskOk = $null -ne (Get-ScheduledTask -TaskName 'PaperRoute Reconcile' -ErrorAction SilentlyContinue)
if ($taskOk) { Start-ScheduledTask -TaskName 'PaperRoute Reconcile' -ErrorAction SilentlyContinue }

Write-Output ("{0} : PaperRoute client v{1} ready. drivers: {2}. reconcile task: {3}" -f $env:COMPUTERNAME, $paperRouteVersion, ($driverNotes -join '; '), $taskOk)
