<#
PaperRoute fleet deployment.

Pushes the client join to workstations you administer, so you do not have to
walk to each one. This is authenticated, agentless deployment: you supply a
local administrator credential that is valid on the targets, and PaperRoute
runs the same join command your RMM or a human would run, over WinRM if it
is available and Windows Management Instrumentation (DCOM) otherwise.

  AUTHORIZATION: only run this against machines you are authorized to manage.
  It requires admin credentials you already hold for those machines. It does
  not exploit anything, hide anything, or persist beyond the documented
  PaperRoute client (which client\uninstall.ps1 removes). Treat it like PDQ
  Deploy, PsExec, or a login script: a management tool for your own fleet.

Examples (from an elevated prompt on the print server or an admin box):

  # Discover candidate workstations on a /24 and print them, change nothing
  .\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -DiscoverOnly

  # Deploy to specific machines
  $cred = Get-Credential            # a local admin on the targets
  .\server\Deploy-Workstations.ps1 -ComputerName PC-01,PC-02 -Credential $cred

  # Discover the /24 and deploy to everything that answers (excludes the server)
  .\server\Deploy-Workstations.ps1 -Subnet 10.0.0.0/24 -Credential $cred

  # See what would happen without touching anything
  .\server\Deploy-Workstations.ps1 -ComputerName PC-01 -Credential $cred -WhatIf

The join command it pushes is read from <stagingPath>\JOIN-COMMAND.txt, which
the server installer writes. Run the installer first.

This file is also dot-sourceable: dot-source it to get the functions
(Find-PRWorkstations, Invoke-PRDeploy, etc.) without running anything, which
is how the GUI reuses this logic.
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string[]]$ComputerName,
    [string]$Subnet,
    [System.Management.Automation.PSCredential]$Credential,
    [string]$ConfigPath,
    [string]$StagingPath,
    [string]$JoinCommand,
    [ValidateSet('Auto', 'WinRM', 'WMI')]
    [string]$Method = 'Auto',
    [int]$TimeoutSec = 180,
    [switch]$DiscoverOnly,
    [switch]$WhatIf
)

$ErrorActionPreference = 'Stop'
$paperRouteVersion = '1.1.4'

# ---------------------------------------------------------------- helpers ---

function Get-PRConfig {
    param([string]$ConfigPath, [string]$RepoRoot)
    if (-not $ConfigPath) {
        $primary = Join-Path $RepoRoot 'paperroute.config.json'
        $legacy = Join-Path $RepoRoot 'defaults.json'
        if (Test-Path $primary) { $ConfigPath = $primary }
        elseif (Test-Path $legacy) { $ConfigPath = $legacy }
        else { $ConfigPath = $primary }
    }
    if (-not (Test-Path $ConfigPath)) {
        throw "No config at $ConfigPath. Copy paperroute.config.example.json to paperroute.config.json, edit it, then run again."
    }
    return Get-Content $ConfigPath -Raw | ConvertFrom-Json
}

function Resolve-PRJoinCommand {
    <#
    Returns the exact join command the installer generated. Reads it from
    <stagingPath>\JOIN-COMMAND.txt so the fleet push and a manual paste run
    byte-for-byte the same thing (single source of truth, correct escaping).
    #>
    [CmdletBinding()]
    param([string]$StagingPath, $Config)
    if (-not $StagingPath) {
        $StagingPath = 'C:\PaperRoute'
        if ($Config) {
            $prop = $Config.PSObject.Properties['stagingPath']
            if ($null -ne $prop -and "$($prop.Value)" -ne '') { $StagingPath = [string]$prop.Value }
        }
    }
    $joinFile = Join-Path $StagingPath 'JOIN-COMMAND.txt'
    if (-not (Test-Path $joinFile)) {
        throw "Join command not found at $joinFile. Run server\Install-PaperRouteServer.ps1 first (it writes JOIN-COMMAND.txt)."
    }
    $join = (Get-Content $joinFile -Raw).Trim()
    if (-not $join) { throw "$joinFile is empty. Re-run the server installer." }
    return $join
}

function Get-PRLocalIPv4 {
    # This machine's own IPv4 addresses, so discovery never targets the server.
    $ips = @()
    try {
        $ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -and $_.IPAddress -ne '127.0.0.1' } |
            ForEach-Object { $_.IPAddress })
    } catch { }
    return $ips
}

function Find-PRWorkstations {
    <#
    Ping-sweeps a /24 concurrently, then keeps responders that also have TCP
    445 open (i.e. reachable Windows file/print hosts). Returns objects with
    IPAddress and Name (best-effort reverse DNS). Excludes -ExcludeIp.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Subnet,
        [string[]]$ExcludeIp,
        [int]$PingTimeoutMs = 800,
        [int]$PortTimeoutMs = 500
    )
    if ($Subnet -notmatch '^(\d{1,3}\.\d{1,3}\.\d{1,3})\.\d{1,3}/24$') {
        throw "Subnet must be a /24 in CIDR form, e.g. 10.0.0.0/24. Got '$Subnet'."
    }
    $prefix = $Matches[1]

    # Fire all pings at once (async), then collect what answered.
    $pings = @()
    for ($i = 1; $i -le 254; $i++) {
        $ip = "$prefix.$i"
        if ($ExcludeIp -contains $ip) { continue }
        $p = New-Object System.Net.NetworkInformation.Ping
        $pings += [pscustomobject]@{ Ip = $ip; Task = $p.SendPingAsync($ip, $PingTimeoutMs); Ping = $p }
    }
    $alive = @()
    foreach ($entry in $pings) {
        try {
            if ($entry.Task.Result.Status -eq 'Success') { $alive += $entry.Ip }
        } catch { }
        finally { $entry.Ping.Dispose() }
    }

    # Keep the ones with 445 open (async connect with a short timeout).
    $found = @()
    foreach ($ip in $alive) {
        $client = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $client.BeginConnect($ip, 445, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne($PortTimeoutMs) -and $client.Connected) {
                $name = $ip
                try {
                    $entryDns = [System.Net.Dns]::GetHostEntry($ip)
                    if ($entryDns -and $entryDns.HostName) { $name = ($entryDns.HostName -split '\.')[0] }
                } catch { }
                $found += [pscustomobject]@{ IPAddress = $ip; Name = $name }
            }
        } catch { }
        finally { $client.Close() }
    }
    return $found
}

function Get-PRDeployStatus {
    <#
    Classifies a target's last output line. setup.ps1 emits either
    "<PC> : PaperRoute client vX ready. ..." on success or "<PC> : FAIL ..."
    on its failure paths, so match those sentinels instead of a bare 'FAIL'
    substring (a successful join with one failed optional driver package
    still contains the word FAILED in its notes).
    #>
    param([string]$Line)
    if (-not $Line) { return 'Unknown' }
    if ($Line -match '(?i):\s*FAIL\b') { return 'Failed' }
    if ($Line -match '(?i)PaperRoute client .* ready') { return 'Deployed' }
    return 'Unknown'
}

function Invoke-PRDeployOne {
    <#
    Runs the join command on a single target with the supplied credential.
    Tries WinRM first (clean output capture) unless -Method forces one path,
    then falls back to WMI (Win32_Process.Create over DCOM) with a best-effort
    result read-back. Returns a status object; never throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ComputerName,
        [Parameter(Mandatory = $true)][System.Management.Automation.PSCredential]$Credential,
        [Parameter(Mandatory = $true)][string]$JoinCommand,
        [ValidateSet('Auto', 'WinRM', 'WMI')][string]$Method = 'Auto',
        [int]$TimeoutSec = 180
    )
    $result = [pscustomobject]@{
        ComputerName = $ComputerName
        Status       = 'Unknown'
        Method       = ''
        Detail       = ''
        Time         = (Get-Date -Format s)
    }

    # Reachability first, so a dead host fails fast with a clear reason.
    $reachable = $false
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($ComputerName, 445, $null, $null)
        $reachable = ($iar.AsyncWaitHandle.WaitOne(1500) -and $client.Connected)
    } catch { } finally { $client.Close() }
    if (-not $reachable) {
        # 445 closed does not by itself rule out WinRM (5985); try that port too.
        $client2 = New-Object System.Net.Sockets.TcpClient
        try {
            $iar2 = $client2.BeginConnect($ComputerName, 5985, $null, $null)
            $reachable = ($iar2.AsyncWaitHandle.WaitOne(1500) -and $client2.Connected)
        } catch { } finally { $client2.Close() }
    }
    if (-not $reachable) {
        $result.Status = 'Unreachable'
        $result.Detail = 'No response on TCP 445 or 5985. Host is off, firewalled, or not a Windows target.'
        return $result
    }

    $tryWinRM = ($Method -eq 'Auto' -or $Method -eq 'WinRM')
    $tryWmi = ($Method -eq 'Auto' -or $Method -eq 'WMI')

    # --- WinRM path: best fidelity, native output capture --------------------
    if ($tryWinRM) {
        $trustAdded = $false
        try {
            $trustAdded = Add-PRTrustedHost -ComputerName $ComputerName
            $so = New-PSSessionOption -OperationTimeout ($TimeoutSec * 1000) -OpenTimeout 15000
            $out = Invoke-Command -ComputerName $ComputerName -Credential $Credential -Authentication Negotiate `
                -SessionOption $so -ErrorAction Stop -ScriptBlock {
                param($jc)
                $sb = [scriptblock]::Create($jc)
                & $sb 2>&1 | Out-String
            } -ArgumentList $JoinCommand
            $line = ($out -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
            $result.Method = 'WinRM'
            $result.Status = Get-PRDeployStatus -Line $line
            $result.Detail = if ($line) { $line.Trim() } else { 'completed (no output)' }
            return $result
        } catch {
            if ($Method -eq 'WinRM') {
                $result.Method = 'WinRM'
                $result.Status = 'Failed'
                $result.Detail = "WinRM error: $($_.Exception.Message)"
                return $result
            }
            # else fall through to WMI
        } finally {
            if ($trustAdded) { Remove-PRTrustedHost -ComputerName $ComputerName }
        }
    }

    # --- WMI path: Win32_Process.Create over DCOM ----------------------------
    if ($tryWmi) {
        $session = $null
        try {
            $opt = New-CimSessionOption -Protocol Dcom
            $session = New-CimSession -ComputerName $ComputerName -Credential $Credential -SessionOption $opt -OperationTimeoutSec 20 -ErrorAction Stop
            $resultFile = 'C:\Program Files\PaperRouteDeploy.result'      # where only administrators can write
            $inner = "& { $JoinCommand } *>&1 | Out-File -FilePath '$resultFile' -Encoding ascii -Force"
            $bytes = [System.Text.Encoding]::Unicode.GetBytes($inner)
            $enc = [Convert]::ToBase64String($bytes)
            $cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc"

            $invoke = Invoke-CimMethod -CimSession $session -ClassName Win32_Process -MethodName Create `
                -Arguments @{ CommandLine = $cmd } -ErrorAction Stop
            if ($invoke.ReturnValue -ne 0) {
                $result.Method = 'WMI'
                $result.Status = 'Failed'
                $result.Detail = "Win32_Process.Create returned $($invoke.ReturnValue) (0=OK, 2=access denied, 9=path not found, 21=invalid parameter)."
                return $result
            }
            $procId = $invoke.ProcessId

            # Wait for the launched process to exit (bounded by TimeoutSec). A
            # broken session mid-poll is not the same as "exited", so track it.
            $deadline = (Get-Date).AddSeconds($TimeoutSec)
            $running = $true
            $sessionLost = $false
            while ($running -and (Get-Date) -lt $deadline) {
                Start-Sleep -Seconds 3
                try {
                    $proc = Get-CimInstance -CimSession $session -ClassName Win32_Process -Filter "ProcessId=$procId" -ErrorAction Stop
                    $running = [bool]$proc
                } catch {
                    $sessionLost = $true
                    break
                }
            }
            $result.Method = 'WMI'
            if ($sessionLost) {
                $result.Status = 'Unknown'
                $result.Detail = 'launched, but the WMI session dropped before completion could be confirmed; check the workstation.'
                return $result
            }
            if ($running) {
                $result.Status = 'Timeout'
                $result.Detail = "Join still running after ${TimeoutSec}s. It may finish on its own; check the workstation."
                return $result
            }

            # Best-effort read-back of the result line over SMB (needs C$).
            $line = Read-PRRemoteResult -ComputerName $ComputerName -Credential $Credential
            if ($line) {
                $result.Status = Get-PRDeployStatus -Line $line
                $result.Detail = $line
            } else {
                # The process finished but we could not read its result, so we
                # cannot honestly call it deployed.
                $result.Status = 'Unknown'
                $result.Detail = 'join ran, but the result could not be read back (C$ not reachable); check the workstation.'
            }
            return $result
        } catch {
            $result.Method = 'WMI'
            $result.Status = 'Failed'
            $result.Detail = "WMI/DCOM error: $($_.Exception.Message). Enable remote WMI (or WinRM) on the target, or use the manual join command."
            return $result
        } finally {
            if ($session) { Remove-CimSession $session -ErrorAction SilentlyContinue }
        }
    }

    $result.Status = 'Failed'
    $result.Detail = 'No deployment method succeeded.'
    return $result
}

function Read-PRRemoteResult {
    param([string]$ComputerName, [System.Management.Automation.PSCredential]$Credential)
    $drive = 'PRRB' + (Get-Random -Maximum 99999)
    try {
        New-PSDrive -Name $drive -PSProvider FileSystem -Root "\\$ComputerName\C$" -Credential $Credential -ErrorAction Stop | Out-Null
        $path = "${drive}:\Program Files\PaperRouteDeploy.result"
        if (Test-Path $path) {
            $line = (Get-Content $path -ErrorAction SilentlyContinue | Where-Object { $_.Trim() } | Select-Object -Last 1)
            Remove-Item $path -Force -ErrorAction SilentlyContinue
            if ($line) { return $line.Trim() }
        }
    } catch {
        return $null
    } finally {
        Remove-PSDrive -Name $drive -ErrorAction SilentlyContinue
    }
    return $null
}

$script:PRTrustedHostsAdded = @{}

function Add-PRTrustedHost {
    <#
    Workgroup WinRM needs the target in the client's TrustedHosts. Append the
    single host if it is not already covered, remembering whether we added it
    so we can restore. Returns $true if we added it.
    #>
    param([string]$ComputerName)
    try {
        $cur = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value
    } catch {
        return $false
    }
    if ($cur -eq '*') { return $false }
    $list = @($cur -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($list -contains $ComputerName) { return $false }
    $newVal = if ($cur) { "$cur,$ComputerName" } else { $ComputerName }
    Set-Item WSMan:\localhost\Client\TrustedHosts -Value $newVal -Force -ErrorAction Stop
    $script:PRTrustedHostsAdded[$ComputerName] = $true
    return $true
}

function Remove-PRTrustedHost {
    param([string]$ComputerName)
    if (-not $script:PRTrustedHostsAdded[$ComputerName]) { return }
    try {
        $cur = (Get-Item WSMan:\localhost\Client\TrustedHosts -ErrorAction Stop).Value
        $list = @($cur -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ -and $_ -ne $ComputerName })
        Set-Item WSMan:\localhost\Client\TrustedHosts -Value ($list -join ',') -Force -ErrorAction Stop
    } catch { }
    $script:PRTrustedHostsAdded.Remove($ComputerName)
}

function Invoke-PRDeploy {
    <#
    Deploys to a list of targets sequentially, invoking -OnProgress (if given)
    with each per-host result as it completes so a UI can update live. Returns
    the full array of result objects.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string[]]$ComputerName,
        [Parameter(Mandatory = $true)][System.Management.Automation.PSCredential]$Credential,
        [Parameter(Mandatory = $true)][string]$JoinCommand,
        [ValidateSet('Auto', 'WinRM', 'WMI')][string]$Method = 'Auto',
        [int]$TimeoutSec = 180,
        [scriptblock]$OnProgress
    )
    $results = @()
    foreach ($target in $ComputerName) {
        if ($OnProgress) { & $OnProgress ([pscustomobject]@{ ComputerName = $target; Status = 'Working'; Detail = 'deploying...' }) }
        $r = Invoke-PRDeployOne -ComputerName $target -Credential $Credential -JoinCommand $JoinCommand -Method $Method -TimeoutSec $TimeoutSec
        $results += $r
        if ($OnProgress) { & $OnProgress $r }
    }
    return $results
}

# ---------------------------------------------------------- CLI entry point --
# Guard so dot-sourcing (the GUI) only loads the functions, runs nothing.
if ($MyInvocation.InvocationName -ne '.') {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $cfg = $null
    try { $cfg = Get-PRConfig -ConfigPath $ConfigPath -RepoRoot $repoRoot } catch { }

    Write-Host "PaperRoute fleet deploy v$paperRouteVersion"
    if (-not $Subnet -and -not $ComputerName) {
        throw 'Specify -ComputerName (one or more targets) and/or -Subnet (a /24 to discover).'
    }

    $excludeIp = @()
    if ($cfg) { $excludeIp += [string]$cfg.serverIp }
    $excludeIp = @($excludeIp + (Get-PRLocalIPv4) | Where-Object { $_ } | Sort-Object -Unique)

    $targets = @()
    if ($ComputerName) { $targets += $ComputerName }
    if ($Subnet) {
        Write-Host "Discovering Windows hosts on $Subnet ..."
        $discovered = Find-PRWorkstations -Subnet $Subnet -ExcludeIp $excludeIp
        Write-Host "Found $($discovered.Count) reachable host(s):"
        $discovered | ForEach-Object { Write-Host ("  {0}  ({1})" -f $_.IPAddress, $_.Name) }
        $targets += ($discovered | ForEach-Object { $_.IPAddress })
    }
    $targets = @($targets | Sort-Object -Unique)

    if ($DiscoverOnly) {
        Write-Host ''
        Write-Host "$($targets.Count) target(s). Re-run with -Credential to deploy."
        return
    }
    if ($targets.Count -eq 0) { Write-Host 'No targets to deploy to.'; return }
    if (-not $Credential) { $Credential = Get-Credential -Message 'Local administrator credential valid on the target workstations' }

    if (-not $JoinCommand) { $JoinCommand = Resolve-PRJoinCommand -StagingPath $StagingPath -Config $cfg }

    Write-Host ''
    Write-Host 'AUTHORIZATION: deploy only to machines you are authorized to administer.'
    Write-Host "About to deploy PaperRoute to $($targets.Count) target(s) via method '$Method'."
    Write-Host ''

    if ($WhatIf) {
        foreach ($t in $targets) { Write-Host "[what-if] would deploy to $t" }
        Write-Host ''
        Write-Host 'What-if finished. Nothing was changed.'
        return
    }

    $done = 0
    $results = Invoke-PRDeploy -ComputerName $targets -Credential $Credential -JoinCommand $JoinCommand -Method $Method -TimeoutSec $TimeoutSec -OnProgress {
        param($r)
        if ($r.Status -eq 'Working') { Write-Host ("-> {0} ..." -f $r.ComputerName); return }
        $script:done++
        Write-Host ("[{0}/{1}] {2} : {3} - {4}" -f $script:done, $targets.Count, $r.ComputerName, $r.Status, $r.Detail)
    }

    Write-Host ''
    $ok = @($results | Where-Object { $_.Status -eq 'Deployed' }).Count
    Write-Host "Done. $ok of $($targets.Count) deployed. Full results:"
    $results | Sort-Object Status, ComputerName | Format-Table ComputerName, Status, Method, Detail -AutoSize -Wrap
}
