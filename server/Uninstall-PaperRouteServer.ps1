<#
Removes the PaperRoute server pieces from this machine: the publish task and
the package share. The share account and staged files are kept unless you
ask for them to go too. Printers and their shares are never touched.

  .\server\Uninstall-PaperRouteServer.ps1 [-RemoveUser] [-RemoveFiles] [-DryRun]

This does not undo anything on the workstations. Run client\uninstall.ps1
on each of those (it is also staged in the share, so grab it first if you
plan to use -RemoveFiles).
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [switch]$RemoveUser,
    [switch]$RemoveFiles,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

function Write-Step {
    param([string]$Message)
    if ($DryRun) { Write-Host "[dry-run] would $Message" } else { Write-Host "* $Message" }
}

$shareName = 'PaperRoute'
$shareUser = 'paperroute'
$stagingPath = 'C:\PaperRoute'
if (-not $ConfigPath) {
    $primaryConfig = Join-Path $repoRoot 'paperroute.config.json'
    $legacyConfig = Join-Path $repoRoot 'defaults.json'
    if (Test-Path $primaryConfig) { $ConfigPath = $primaryConfig } else { $ConfigPath = $legacyConfig }
}
if (Test-Path $ConfigPath) {
    $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
    foreach ($pair in @(@('shareName', [ref]$shareName), @('shareUser', [ref]$shareUser), @('stagingPath', [ref]$stagingPath))) {
        $prop = $cfg.PSObject.Properties[$pair[0]]
        if ($null -ne $prop -and "$($prop.Value)" -ne '') { $pair[1].Value = [string]$prop.Value }
    }
}

Write-Step "remove scheduled task 'PaperRoute Publish Queues'"
if (-not $DryRun) {
    Unregister-ScheduledTask -TaskName 'PaperRoute Publish Queues' -Confirm:$false -ErrorAction SilentlyContinue
}

if (Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue) {
    Write-Step "remove share \\$env:COMPUTERNAME\$shareName"
    if (-not $DryRun) { Remove-SmbShare -Name $shareName -Force }
}

if ($RemoveUser -and (Get-LocalUser -Name $shareUser -ErrorAction SilentlyContinue)) {
    Write-Step "remove local account '$shareUser'"
    if (-not $DryRun) { Remove-LocalUser -Name $shareUser }
}

if ($RemoveFiles -and (Test-Path $stagingPath)) {
    Write-Step "delete staged files under $stagingPath"
    if (-not $DryRun) { Remove-Item $stagingPath -Recurse -Force }
}

Write-Host 'Done. Workstations still have their tasks and printer connections;'
Write-Host 'run client\uninstall.ps1 on each one to clean those up.'
