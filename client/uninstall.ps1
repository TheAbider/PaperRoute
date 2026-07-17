<#
Removes PaperRoute from this workstation: the reconcile task, the installed
files, the Point and Print policy key, and the current user's printer
connections and stored credentials for the server.

Run elevated:
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ProgramData\PaperRoute\uninstall.ps1

Printer connections and stored credentials are per-user, so other user
profiles on this machine keep theirs; with the task gone they just stop
being managed. Remove them from those profiles by hand if they bother you.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$winPrincipal = New-Object Security.Principal.WindowsPrincipal($identity)
if (-not $winPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Output "$env:COMPUTERNAME : FAIL uninstall must run elevated"
    exit 1
}

$root = 'C:\ProgramData\PaperRoute'
$cfg = $null
if (Test-Path "$root\config.json") {
    try { $cfg = Get-Content "$root\config.json" -Raw | ConvertFrom-Json } catch { $cfg = $null }
}

Unregister-ScheduledTask -TaskName 'PaperRoute Reconcile' -Confirm:$false -ErrorAction SilentlyContinue

if ($cfg) {
    $ps = [string]$cfg.serverName
    $ip = [string]$cfg.serverIp
    Get-Printer -ErrorAction SilentlyContinue |
        Where-Object { $_.Type -eq 'Connection' -and ($_.Name -like "\\$ps\*" -or $_.Name -like "\\$ip\*") } |
        ForEach-Object { Remove-Printer $_.Name -ErrorAction SilentlyContinue }
    cmdkey /delete:$ps 2>$null | Out-Null
    cmdkey /delete:$ip 2>$null | Out-Null
}

Remove-Item 'HKLM:\Software\Policies\Microsoft\Windows NT\Printers\PointAndPrint' -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item $root -Recurse -Force -ErrorAction SilentlyContinue

Write-Output "$env:COMPUTERNAME : PaperRoute removed for this machine and the current user"
