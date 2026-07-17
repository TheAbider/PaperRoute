<#
Writes queues.json (the list of shared printer queues on this machine) into
the package share so clients can discover queues without parsing net view
output. The server installer registers a scheduled task that runs this every
few minutes; run it by hand after adding or removing a shared printer if you
do not want to wait.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$StagingPath
)

$ErrorActionPreference = 'Stop'
if (-not $StagingPath) {
    # Two homes: the repo checkout (server\Publish-Queues.ps1), where the
    # target comes from the config, and the staged copy at the share root,
    # where the target is the script's own folder.
    $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
    if ((Split-Path -Leaf $scriptDir) -eq 'server') {
        $StagingPath = 'C:\PaperRoute'
        $repoRootDir = Split-Path -Parent $scriptDir
        $repoConfig = Join-Path $repoRootDir 'paperroute.config.json'
        if (-not (Test-Path $repoConfig)) { $repoConfig = Join-Path $repoRootDir 'defaults.json' }
        if (Test-Path $repoConfig) {
            $repoCfg = Get-Content $repoConfig -Raw | ConvertFrom-Json
            $prop = $repoCfg.PSObject.Properties['stagingPath']
            if ($null -ne $prop -and "$($prop.Value)" -ne '') { $StagingPath = [string]$prop.Value }
        }
    } else {
        $StagingPath = $scriptDir
    }
}
if (-not (Test-Path $StagingPath)) {
    throw "Staging path $StagingPath does not exist. Run server\Install-PaperRouteServer.ps1 first, or pass -StagingPath."
}

$queues = @(
    Get-Printer -ErrorAction SilentlyContinue |
        Where-Object { $_.Shared -and $_.ShareName } |
        ForEach-Object { $_.ShareName } |
        Sort-Object -Unique
)

$doc = [pscustomobject]@{
    server    = $env:COMPUTERNAME
    generated = (Get-Date -Format s)
    queues    = $queues
}

# Write to a temp file, then swap it in atomically (File.Replace on the
# same NTFS volume) so clients never read a half-written manifest.
$tmp = Join-Path $StagingPath 'queues.json.tmp'
$out = Join-Path $StagingPath 'queues.json'
$doc | ConvertTo-Json | Set-Content -Path $tmp -Encoding UTF8
# [NullString]::Value, not $null: PowerShell turns $null into '' when
# binding to a .NET string parameter, and Replace rejects '' as a path.
try {
    if (Test-Path $out) { [System.IO.File]::Replace($tmp, $out, [NullString]::Value) }
    else { [System.IO.File]::Move($tmp, $out) }
} catch [System.IO.IOException] {
    Start-Sleep -Milliseconds 500
    if (Test-Path $out) { [System.IO.File]::Replace($tmp, $out, [NullString]::Value) }
    else { [System.IO.File]::Move($tmp, $out) }
}

Write-Output "published $($queues.Count) queue(s) to $out"
