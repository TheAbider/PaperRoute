<#
PaperRoute reconciler. Runs hidden as the logged-on user (installed by
setup.ps1 as the 'PaperRoute Reconcile' scheduled task).

Each run makes this user's printer connections match the server's shared
queue list: new queues get added, queues that vanished get removed,
name-vs-IP duplicates get deduped, and connections to retired servers get
purged. If the server cannot be reached, or reports zero queues, no
printer connections are changed.

Log: %LOCALAPPDATA%\PaperRoute\last.log
#>
#Requires -Version 5.1

$paperRouteVersion = '1.1.1'
$cfgPath = 'C:\ProgramData\PaperRoute\config.json'
if (-not (Test-Path $cfgPath)) { return }
$cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json

$ps = [string]$cfg.serverName
$ip = [string]$cfg.serverIp
$share = [string]$cfg.shareName

$logd = Join-Path $env:LOCALAPPDATA 'PaperRoute'
New-Item $logd -ItemType Directory -Force | Out-Null
$logf = Join-Path $logd 'last.log'
$L = @()
$L += "reconcile v$paperRouteVersion $(Get-Date -Format s) as $env:USERNAME"

# Refresh stored credentials for both names the server answers to.
cmdkey /delete:$ps 2>$null | Out-Null
cmdkey /delete:$ip 2>$null | Out-Null
$pw = [string]$cfg.sharePassword
cmdkey /add:$ps /user:"$ps\$($cfg.shareUser)" /pass:$pw | Out-Null
cmdkey /add:$ip /user:"$ps\$($cfg.shareUser)" /pass:$pw | Out-Null
$pw = $null

$target = $ps
if (-not (Resolve-DnsName $ps -ErrorAction SilentlyContinue)) {
    $target = $ip
    $L += 'name does not resolve, using IP'
}

# Queue discovery: the queues.json manifest the server publishes is the
# preferred source (locale-proof). net view parsing is the fallback and
# only matches English output; see docs/TROUBLESHOOTING.md.
$queues = @()
$manifest = $null
try { $manifest = Get-Content "\\$target\$share\queues.json" -Raw -ErrorAction Stop | ConvertFrom-Json } catch { $manifest = $null }
if ($manifest) {
    $queues = @($manifest.queues | Where-Object { $_ })
    $L += "manifest lists $($queues.Count) queue(s), generated $($manifest.generated)"
} else {
    $raw = net view "\\$target" 2>&1
    if ($LASTEXITCODE -ne 0) {
        $L += 'server unreachable, no connection changes'
        $L | Set-Content $logf
        return
    }
    # Column-split so only rows whose Type column is exactly 'Print' count;
    # a Disk share with 'Print' in its comment must not match.
    $queues = @($raw | ForEach-Object {
        $cols = $_ -split '\s{2,}'
        if ($cols.Count -ge 2 -and $cols[0].Trim() -and $cols[1].Trim() -eq 'Print') { $cols[0].Trim() }
    } | Where-Object { $_ })
    $L += "net view fallback found $($queues.Count) queue(s)"
}
if ($queues.Count -eq 0) {
    # An empty list is far more likely to be a server-side hiccup than a
    # site that really unshared every printer, so treat it as unsafe.
    $L += 'zero queues found, aborting for safety'
    $L | Set-Content $logf
    return
}

# Purge connections to servers this one replaced. The current identity is
# skipped defensively even if it somehow ended up in the retired list.
$retired = @($cfg.retiredServers | Where-Object { $_ -and $_ -ne $ps -and $_ -ne $ip })
foreach ($old in $retired) {
    Get-Printer -ErrorAction SilentlyContinue |
        Where-Object { $_.Type -eq 'Connection' -and $_.Name -like "\\$old\*" } |
        ForEach-Object { Remove-Printer $_.Name -ErrorAction SilentlyContinue; $L += "purged $($_.Name)" }
}

# Remember the default printer so it can be migrated if the connection
# holding it gets deduped or replaced below.
$defBefore = (Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue | Where-Object { $_.Default }).Name

# Dedupe queues connected under both the server name and its IP.
$managed = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'Connection' -and ($_.Name -like "\\$ps\*" -or $_.Name -like "\\$ip\*") })
$managed | Group-Object { $_.Name.Split('\')[-1] } | Where-Object Count -gt 1 | ForEach-Object {
    $keep = @($_.Group | Sort-Object { if ($_.Name -like "\\$ps\*") { 0 } else { 1 } })[0]
    $_.Group | Where-Object { $_.Name -ne $keep.Name } | ForEach-Object {
        Remove-Printer $_.Name -ErrorAction SilentlyContinue
        $L += "deduped $($_.Name)"
    }
}

# Add what is missing, drop what the server no longer shares.
$managed = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'Connection' -and ($_.Name -like "\\$ps\*" -or $_.Name -like "\\$ip\*") })
$have = @($managed | ForEach-Object { $_.Name.Split('\')[-1] })
foreach ($q in $queues) {
    if ($have -notcontains $q) {
        try {
            Add-Printer -ConnectionName "\\$target\$q" -ErrorAction Stop
            $L += "added $q"
        } catch {
            $L += "add FAILED $q : $($_.Exception.Message)"
        }
    }
}
foreach ($c in $managed) {
    if ($queues -notcontains $c.Name.Split('\')[-1]) {
        Remove-Printer $c.Name -ErrorAction SilentlyContinue
        $L += "removed $($c.Name)"
    }
}

# If dedupe or removal took out the connection that was the default printer
# and the same queue still exists under the other server identity, move the
# default there instead of leaving the user with none.
if ($defBefore -and $defBefore.StartsWith('\\')) {
    $defStill = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $defBefore })
    if ($defStill.Count -eq 0) {
        $defLeaf = $defBefore.Split('\')[-1]
        $twin = Get-Printer -ErrorAction SilentlyContinue |
            Where-Object { $_.Type -eq 'Connection' -and ($_.Name -like "\\$ps\*" -or $_.Name -like "\\$ip\*") -and $_.Name.Split('\')[-1] -eq $defLeaf } |
            Select-Object -First 1
        if ($twin) {
            $twinCim = Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue | Where-Object { $_.Name -eq $twin.Name } | Select-Object -First 1
            if ($twinCim) {
                Invoke-CimMethod -InputObject $twinCim -MethodName SetDefaultPrinter | Out-Null
                $L += "default moved to $($twin.Name)"
            }
        }
    }
}

# Optional default printer rule.
$prefer = ''
$avoid = ''
if ($cfg.defaultPrinter) {
    $prefer = [string]$cfg.defaultPrinter.preferPattern
    $avoid = [string]$cfg.defaultPrinter.avoidPattern
}
if ($prefer) {
    $def = (Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue | Where-Object { $_.Default }).Name
    $needsChange = $false
    if (-not $def) { $needsChange = $true }
    elseif ($avoid -and $def -match $avoid) { $needsChange = $true }
    foreach ($old in $retired) {
        if ($def -like "\\$old\*") { $needsChange = $true }
    }
    if ($needsChange) {
        $candidate = Get-CimInstance Win32_Printer -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match $prefer } | Select-Object -First 1
        if ($candidate) {
            Invoke-CimMethod -InputObject $candidate -MethodName SetDefaultPrinter | Out-Null
            $L += "default set to $($candidate.Name)"
        }
    }
}

$L += "done: $(@(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Type -eq 'Connection' }).Count) connection(s)"
$L | Set-Content $logf
