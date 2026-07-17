<#
Exports an installed printer driver from this server into the package share
so client setup can pre-install it. Only needed for drivers that Point and
Print cannot deliver on its own (unsigned or oddball virtual drivers, custom
raster drivers, and similar). Standard vendor drivers flow to clients
automatically and do not need a package.

Examples, from an elevated prompt on the print server:
  .\server\Export-DriverPackage.ps1 -DriverName 'Custom Raster Printer'
  .\server\Export-DriverPackage.ps1 -DriverName 'Custom Raster Printer' -Raw

Modes:
  inf  (default when the driver has an INF in the driver store)
       Copies the driver store folder. Clients install it with pnputil,
       which handles signing checks properly.
  raw  (fallback for Type 3 drivers with no usable INF)
       Copies the driver files from the spool directory plus a registry
       export of the driver definition. Clients replay both with the
       spooler stopped. Blunt, but it is the only way to move a driver
       that never had a real driver package.

Existing clients pick up new packages the next time client setup runs, so
rerun the join command on machines that need the driver.
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$DriverName,
    [string]$ConfigPath,
    [string]$StagingPath,
    [switch]$Raw
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot

if (-not $StagingPath) {
    if (-not $ConfigPath) {
        $primaryConfig = Join-Path $repoRoot 'paperroute.config.json'
        $legacyConfig = Join-Path $repoRoot 'defaults.json'
        if (Test-Path $primaryConfig) { $ConfigPath = $primaryConfig } else { $ConfigPath = $legacyConfig }
    }
    if (Test-Path $ConfigPath) {
        $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json
        $prop = $cfg.PSObject.Properties['stagingPath']
        if ($null -ne $prop -and "$($prop.Value)" -ne '') { $StagingPath = [string]$prop.Value }
    }
    if (-not $StagingPath) { $StagingPath = 'C:\PaperRoute' }
}
if (-not (Test-Path $StagingPath)) {
    throw "Staging path $StagingPath does not exist. Run server\Install-PaperRouteServer.ps1 first."
}

$driver = Get-PrinterDriver -Name $DriverName
$slug = (($DriverName -replace '[^A-Za-z0-9 ._-]', '').Trim()) -replace '\s+', '-'
if (-not $slug) { throw "Driver name '$DriverName' produced an empty package name." }
$pkg = Join-Path (Join-Path $StagingPath 'drivers') $slug

Remove-Item $pkg -Recurse -Force -ErrorAction SilentlyContinue
New-Item $pkg -ItemType Directory -Force | Out-Null

$useInf = (-not $Raw) -and $driver.InfPath -and (Test-Path $driver.InfPath)

if ($useInf) {
    $srcDir = Split-Path -Parent $driver.InfPath
    Copy-Item $srcDir (Join-Path $pkg 'inf') -Recurse -Force
    $manifest = [pscustomobject]@{
        driverName = $DriverName
        mode       = 'inf'
        inf        = (Split-Path -Leaf $driver.InfPath)
    }
} else {
    if ($driver.MajorVersion -ne 3) {
        throw "Raw export only works for Type 3 drivers. '$DriverName' is Type $($driver.MajorVersion); use the INF package (default mode) instead."
    }
    $files = @(
        @($driver.Path, $driver.DataFile, $driver.ConfigFile, $driver.HelpFile) + @($driver.DependentFiles) |
            Where-Object { $_ } | Sort-Object -Unique
    )
    if ($files.Count -eq 0) { throw "Driver '$DriverName' reports no files to export." }
    $filesDir = Join-Path $pkg 'files'
    New-Item $filesDir -ItemType Directory -Force | Out-Null
    foreach ($f in $files) {
        if (Test-Path $f) {
            Copy-Item $f (Join-Path $filesDir (Split-Path -Leaf $f)) -Force
        } else {
            Write-Warning "Listed driver file not found, skipping: $f"
        }
    }
    $regKey = "HKLM\SYSTEM\CurrentControlSet\Control\Print\Environments\Windows x64\Drivers\Version-3\$DriverName"
    & reg.exe export $regKey (Join-Path $pkg 'driver.reg') /y | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "reg export failed for $regKey (exit $LASTEXITCODE)." }
    $manifest = [pscustomobject]@{
        driverName = $DriverName
        mode       = 'raw'
    }
}

$manifest | ConvertTo-Json | Set-Content (Join-Path $pkg 'manifest.json') -Encoding UTF8

$size = [math]::Round((@(Get-ChildItem $pkg -Recurse -File) | Measure-Object -Property Length -Sum).Sum / 1MB, 1)
Write-Output "exported '$DriverName' ($($manifest.mode) mode, $size MB) to $pkg"
Write-Output 'Clients install it on their next setup run. Rerun the join command on machines that need it now.'
