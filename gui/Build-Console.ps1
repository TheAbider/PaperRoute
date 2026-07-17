<#
Compiles gui\PaperRouteConsole.ps1 into a single PaperRouteConsole.exe using
ps2exe. The EXE is a windowless (no console) GUI that requests elevation, and
it locates server\ and client\ next to itself at run time.

  Install ps2exe once:  Install-Module ps2exe -Scope CurrentUser
  Build:                .\gui\Build-Console.ps1

Output: builds\PaperRouteConsole.exe and builds\PaperRoute-<version>.zip.
builds\ is gitignored; attach both artifacts to the GitHub release by hand
(there is no release workflow; the script prints a reminder). The in-app
updater downloads the zip, so a release without it cannot self-update.

Ship the EXE alongside the server\ and client\ folders and your
paperroute.config.json, or just run gui\PaperRouteConsole.ps1 during
development.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$version = '1.1.1'
$repoRoot = Split-Path -Parent $PSScriptRoot
$source = Join-Path $PSScriptRoot 'PaperRouteConsole.ps1'
if (-not $OutDir) { $OutDir = Join-Path $repoRoot 'builds' }
New-Item $OutDir -ItemType Directory -Force | Out-Null
$outExe = Join-Path $OutDir 'PaperRouteConsole.exe'

if (-not (Get-Module -ListAvailable ps2exe)) {
    throw "ps2exe is not installed. Run: Install-Module ps2exe -Scope CurrentUser"
}
Import-Module ps2exe

if (-not (Test-Path $source)) { throw "Source not found: $source" }

Write-Host "Compiling PaperRoute Console v$version ..."
$params = @{
    inputFile   = $source
    outputFile  = $outExe
    noConsole   = $true
    STA         = $true
    requireAdmin = $true
    title       = 'PaperRoute Console'
    product     = 'PaperRoute'
    description = 'PaperRoute workgroup print server console'
    company     = 'PaperRoute'
    version     = $version
    copyright   = "PaperRoute contributors"
}
$iconPath = Join-Path $PSScriptRoot 'paperroute.ico'
if (Test-Path $iconPath) { $params.iconFile = $iconPath }

Invoke-ps2exe @params

if (-not (Test-Path $outExe)) { throw "Build did not produce $outExe" }
$size = [math]::Round((Get-Item $outExe).Length / 1MB, 2)
Write-Host "Built $outExe ($size MB)."

# ---- package the release zip (what the in-app updater downloads) ----------
# Contents sit at the zip root (EXE + server\ + client\ + docs\ + examples),
# so the updater and a manual unzip both drop straight into a folder.
$stage = Join-Path $OutDir "pkg-$version"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
New-Item $stage -ItemType Directory -Force | Out-Null
Copy-Item $outExe (Join-Path $stage 'PaperRouteConsole.exe') -Force
foreach ($d in 'server', 'client', 'docs') {
    Copy-Item (Join-Path $repoRoot $d) (Join-Path $stage $d) -Recurse -Force
}
foreach ($f in 'paperroute.config.example.json', 'README.md', 'LICENSE', 'CHANGELOG.md') {
    $p = Join-Path $repoRoot $f
    if (Test-Path $p) { Copy-Item $p (Join-Path $stage $f) -Force }
}
# Never ship a real config (it carries the share password); example only.
Remove-Item (Join-Path $stage 'paperroute.config.json'), (Join-Path $stage 'defaults.json') -Force -ErrorAction SilentlyContinue
$zip = Join-Path $OutDir "PaperRoute-$version.zip"
Remove-Item $zip -Force -ErrorAction SilentlyContinue
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zip)
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
$zsize = [math]::Round((Get-Item $zip).Length / 1MB, 2)
Write-Host "Packaged $zip ($zsize MB)."
Write-Host ''
Write-Host "Attach BOTH to the GitHub release:"
Write-Host "  - PaperRouteConsole.exe   (standalone EXE)"
Write-Host "  - PaperRoute-$version.zip  (full package; the in-app updater pulls this)"
