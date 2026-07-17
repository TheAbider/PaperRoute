<#
PaperRoute health check ("the doctor").

Read-only. Verifies every moving part of the server in one pass and tells you
what is wrong in plain language: the share, its permissions, the share
account, the firewall rules, the services, the publish task, the manifest
freshness, whether the IP is static, and whether the join command exists.

  .\server\Test-PaperRoute.ps1                 # print a report
  .\server\Test-PaperRoute.ps1 -Html report.html   # also write an HTML report
  .\server\Test-PaperRoute.ps1 -Quiet          # exit code only (0 ok, 1 issues)

Exit code is 0 when nothing failed, 1 when any check failed. Warnings do not
fail the run. Run elevated for the fullest picture; a few checks are limited
without admin and say so.

Dot-sourceable: dot-source it to get the functions without running anything.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$Html,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$paperRouteVersion = '1.1.1'

function Get-PRHealthConfigValue {
    param($Object, [string]$Name, $Fallback)
    if ($null -ne $Object) {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne '') { return $prop.Value }
    }
    return $Fallback
}

function New-PRHealthResult {
    param([string]$Name, [ValidateSet('Pass', 'Warn', 'Fail')][string]$Status, [string]$Detail)
    [pscustomobject]@{ Name = $Name; Status = $Status; Detail = $Detail }
}

function Get-PROverallStatus {
    # Fail beats Warn beats Pass. Empty set is a Pass.
    param([object[]]$Results)
    if (@($Results | Where-Object { $_.Status -eq 'Fail' }).Count -gt 0) { return 'Fail' }
    if (@($Results | Where-Object { $_.Status -eq 'Warn' }).Count -gt 0) { return 'Warn' }
    return 'Pass'
}

function ConvertTo-PRHealthHtml {
    param([object[]]$Results, [string]$Server, [string]$Generated, [string]$Overall)
    $rowColor = @{ Pass = '#1f7a4d'; Warn = '#8a6d1a'; Fail = '#8a2a2a' }
    $rows = ''
    foreach ($r in $Results) {
        $c = $rowColor[$r.Status]
        $detail = [System.Web.HttpUtility]::HtmlEncode([string]$r.Detail)
        $name = [System.Web.HttpUtility]::HtmlEncode([string]$r.Name)
        $rows += "<tr><td><span class='pill' style='background:$c'>$($r.Status)</span></td><td>$name</td><td>$detail</td></tr>`n"
    }
    $bannerColor = $rowColor[$Overall]
    $serverEnc = [System.Web.HttpUtility]::HtmlEncode($Server)
    return @"
<!doctype html>
<html><head><meta charset="utf-8"><title>PaperRoute health - $serverEnc</title>
<style>
 body{font-family:Segoe UI,Arial,sans-serif;background:#0f1116;color:#e7e9ee;margin:0;padding:32px}
 h1{margin:0 0 4px 0} .muted{color:#9aa1ae}
 .banner{display:inline-block;padding:8px 16px;border-radius:8px;background:$bannerColor;font-weight:600;margin:16px 0}
 table{border-collapse:collapse;width:100%;margin-top:12px;background:#1b1f29;border-radius:10px;overflow:hidden}
 th,td{text-align:left;padding:10px 14px;border-bottom:1px solid #2a2f3c}
 th{background:#12151d;color:#9aa1ae;font-weight:600} tr:last-child td{border-bottom:none}
 .pill{color:#fff;padding:2px 10px;border-radius:20px;font-size:12px}
</style></head><body>
<h1>PaperRoute health check</h1>
<div class="muted">$serverEnc &middot; generated $Generated</div>
<div class="banner">Overall: $Overall</div>
<table><tr><th>Status</th><th>Check</th><th>Detail</th></tr>
$rows
</table>
</body></html>
"@
}

function Invoke-PRHealthChecks {
    [CmdletBinding()]
    param($Config)
    $results = @()
    $shareName = [string](Get-PRHealthConfigValue $Config 'shareName' 'PaperRoute')
    $shareUser = [string](Get-PRHealthConfigValue $Config 'shareUser' 'paperroute')
    $serverName = [string](Get-PRHealthConfigValue $Config 'serverName' $env:COMPUTERNAME)
    $serverIp = [string](Get-PRHealthConfigValue $Config 'serverIp' '')
    $stagingPath = [string](Get-PRHealthConfigValue $Config 'stagingPath' 'C:\PaperRoute')
    $publishMin = [int](Get-PRHealthConfigValue $Config 'publishEveryMinutes' 30)

    # Elevation
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) { $results += New-PRHealthResult 'Elevation' 'Pass' 'running as administrator' }
    else { $results += New-PRHealthResult 'Elevation' 'Warn' 'not elevated; some checks are limited' }

    # Share
    $share = $null
    try { $share = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue } catch { }
    if ($share) {
        if ($share.Path -eq $stagingPath) { $results += New-PRHealthResult 'Package share' 'Pass' "\\$serverName\$shareName -> $stagingPath" }
        else { $results += New-PRHealthResult 'Package share' 'Warn' "shared, but path $($share.Path) != configured staging $stagingPath" }
        # Share ACL should not expose Everyone
        try {
            # Allow vs deny lives in AccessControlType, not AccessRight.
            $access = Get-SmbShareAccess -Name $shareName -ErrorAction SilentlyContinue
            if (@($access | Where-Object { $_.AccountName -match '(?i)Everyone$' -and $_.AccessControlType -ne 'Deny' }).Count -gt 0) {
                $results += New-PRHealthResult 'Share access' 'Warn' 'Everyone has share access; expected only the share account + admins'
            } else {
                $results += New-PRHealthResult 'Share access' 'Pass' 'no Everyone grant'
            }
        } catch { }
    } else {
        $results += New-PRHealthResult 'Package share' 'Fail' "share '$shareName' not found; run the installer"
    }

    # NTFS lockdown on staging (best-effort read of icacls)
    if (Test-Path $stagingPath) {
        try {
            $acl = & icacls.exe $stagingPath 2>$null
            if ($LASTEXITCODE -ne 0) { throw "icacls exit $LASTEXITCODE" }
            $joined = ($acl -join "`n")
            if ($joined -match '(?i)Everyone' -or $joined -match '(?i)\bUsers:\(') {
                $results += New-PRHealthResult 'Staging NTFS' 'Warn' 'broad principal (Everyone/Users) on staging folder; expected Admins+SYSTEM full, share account read'
            } else {
                $results += New-PRHealthResult 'Staging NTFS' 'Pass' 'no broad principals on staging folder'
            }
        } catch {
            $results += New-PRHealthResult 'Staging NTFS' 'Warn' 'could not read the staging ACL (run elevated for this check)'
        }
    } else {
        $results += New-PRHealthResult 'Staging folder' 'Fail' "$stagingPath does not exist"
    }

    # Share account
    $acct = $null
    try { $acct = Get-LocalUser -Name $shareUser -ErrorAction SilentlyContinue } catch { }
    if ($acct) {
        $inGroups = @()
        try {
            foreach ($g in Get-LocalGroup -ErrorAction SilentlyContinue) {
                $members = Get-LocalGroupMember -Group $g.Name -ErrorAction SilentlyContinue
                if ($members | Where-Object { $_.Name -match "\\$shareUser$" }) { $inGroups += $g.Name }
            }
        } catch { }
        if ($inGroups.Count -eq 0) { $results += New-PRHealthResult 'Share account' 'Pass' "$shareUser exists, no group memberships" }
        else { $results += New-PRHealthResult 'Share account' 'Warn' "$shareUser is a member of: $($inGroups -join ', '); it should belong to no groups" }
    } else {
        $results += New-PRHealthResult 'Share account' 'Fail' "local account '$shareUser' not found"
    }

    # Firewall
    try {
        $fps = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28502' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq $true -and $_.Profile.ToString() -match 'Domain|Private' })
        if ($fps.Count -gt 0) { $results += New-PRHealthResult 'Firewall' 'Pass' "$($fps.Count) File and Printer Sharing rule(s) enabled on Domain/Private" }
        else { $results += New-PRHealthResult 'Firewall' 'Fail' 'no File and Printer Sharing rules enabled on Domain/Private; clients cannot reach the share' }
    } catch { }

    # Network profile
    try {
        $pub = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' })
        if ($pub.Count -gt 0) { $results += New-PRHealthResult 'Network profile' 'Warn' "$($pub.Count) network(s) set to Public; sharing stays blocked there" }
        else { $results += New-PRHealthResult 'Network profile' 'Pass' 'no active network is Public' }
    } catch { }

    # Services
    foreach ($svc in 'Spooler', 'LanmanServer') {
        try {
            $s = Get-Service -Name $svc -ErrorAction SilentlyContinue
            if ($s -and $s.Status -eq 'Running') { $results += New-PRHealthResult "Service: $svc" 'Pass' 'running' }
            elseif ($s) { $results += New-PRHealthResult "Service: $svc" 'Fail' "not running (status $($s.Status))" }
        } catch { }
    }

    # Publish task
    try {
        $task = Get-ScheduledTask -TaskName 'PaperRoute Publish Queues' -ErrorAction SilentlyContinue
        if ($task) {
            if ($task.State -eq 'Disabled') { $results += New-PRHealthResult 'Publish task' 'Warn' 'registered but disabled' }
            else { $results += New-PRHealthResult 'Publish task' 'Pass' "registered (state $($task.State))" }
        } else {
            $results += New-PRHealthResult 'Publish task' 'Fail' 'PaperRoute Publish Queues task not registered'
        }
    } catch { }

    # Shared queues
    $sharedCount = 0
    try { $sharedCount = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Shared -and $_.ShareName }).Count } catch { }
    if ($sharedCount -gt 0) { $results += New-PRHealthResult 'Shared queues' 'Pass' "$sharedCount printer(s) shared" }
    else { $results += New-PRHealthResult 'Shared queues' 'Warn' 'no shared printers; clients will have nothing to receive' }

    # Manifest
    $qj = Join-Path $stagingPath 'queues.json'
    if (Test-Path $qj) {
        try {
            $m = Get-Content $qj -Raw | ConvertFrom-Json
            $gen = $null
            if ($m.generated) { $gen = [datetime]::Parse($m.generated) }
            $ageMin = if ($gen) { ((Get-Date) - $gen).TotalMinutes } else { $null }
            $stale = ($publishMin * 3)
            if ($null -ne $ageMin -and $ageMin -gt $stale) {
                $results += New-PRHealthResult 'Manifest' 'Warn' ("queues.json is {0:n0} min old (publish interval {1} min); publish task may be stuck" -f $ageMin, $publishMin)
            } else {
                $results += New-PRHealthResult 'Manifest' 'Pass' "queues.json lists $(@($m.queues).Count) queue(s), generated $($m.generated)"
            }
        } catch {
            $results += New-PRHealthResult 'Manifest' 'Warn' 'queues.json present but could not be parsed'
        }
    } else {
        $results += New-PRHealthResult 'Manifest' 'Warn' 'queues.json not published yet; run Publish-Queues.ps1'
    }

    # Static IP
    if ($serverIp) {
        $addr = Get-NetIPAddress -IPAddress $serverIp -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $addr) {
            $results += New-PRHealthResult 'Server IP' 'Fail' "configured serverIp $serverIp is not bound to any interface on this machine"
        } elseif ($addr.PrefixOrigin -eq 'Dhcp') {
            $results += New-PRHealthResult 'Server IP' 'Warn' "$serverIp is DHCP-assigned; use a static IP or reservation"
        } else {
            $results += New-PRHealthResult 'Server IP' 'Pass' "$serverIp ($($addr.PrefixOrigin))"
        }
    }

    # Join command
    $joinFile = Join-Path $stagingPath 'JOIN-COMMAND.txt'
    if (Test-Path $joinFile) { $results += New-PRHealthResult 'Join command' 'Pass' 'JOIN-COMMAND.txt present' }
    else { $results += New-PRHealthResult 'Join command' 'Warn' 'JOIN-COMMAND.txt missing; re-run the installer to regenerate it' }

    return $results
}

# ---------------------------------------------------------- CLI entry point --
if ($MyInvocation.InvocationName -ne '.') {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    if (-not $ConfigPath) {
        $primary = Join-Path $repoRoot 'paperroute.config.json'
        $legacy = Join-Path $repoRoot 'defaults.json'
        if (Test-Path $primary) { $ConfigPath = $primary } elseif (Test-Path $legacy) { $ConfigPath = $legacy } else { $ConfigPath = $primary }
    }
    $cfg = $null
    if (Test-Path $ConfigPath) {
        try { $cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json } catch { }
    }

    $results = Invoke-PRHealthChecks -Config $cfg
    $overall = Get-PROverallStatus -Results $results

    if ($Html) {
        Add-Type -AssemblyName System.Web
        $htmlText = ConvertTo-PRHealthHtml -Results $results -Server $env:COMPUTERNAME -Generated (Get-Date -Format s) -Overall $overall
        Set-Content -Path $Html -Value $htmlText -Encoding UTF8
    }

    if (-not $Quiet) {
        Write-Host "PaperRoute health check v$paperRouteVersion"
        Write-Host ''
        foreach ($r in $results) {
            $tag = switch ($r.Status) { 'Pass' { '[ OK ]' } 'Warn' { '[WARN]' } 'Fail' { '[FAIL]' } }
            Write-Host ("{0}  {1,-16} {2}" -f $tag, $r.Name, $r.Detail)
        }
        Write-Host ''
        Write-Host "Overall: $overall"
        if ($Html) { Write-Host "HTML report: $Html" }
    }

    if ($overall -eq 'Fail') { exit 1 } else { exit 0 }
}
