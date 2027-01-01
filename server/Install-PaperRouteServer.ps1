<#
PaperRoute server installer.

Turns this machine into a workgroup print server package host:
  - creates a low-privilege local account that clients use to read the share
  - creates a read-only package share and stages the client payload into it
  - opens the File and Printer Sharing firewall rules (not on Public profiles)
  - registers a scheduled task that publishes the shared queue list
  - prints the one-line join command to run on each workstation

Run from an elevated PowerShell prompt on the print server:
  .\server\Install-PaperRouteServer.ps1

Re-running is safe: everything is updated in place. Use -RotatePassword to
mint a new share password (rerun the join command on every client after).
Use -DryRun to see what would change without changing anything.
#>
#Requires -Version 5.1
#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [string]$ConfigPath,
    [string]$SharePassword,
    [switch]$RotatePassword,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
$paperRouteVersion = '1.1.4'
$repoRoot = Split-Path -Parent $PSScriptRoot

function Get-ConfigValue {
    param($Object, [string]$Name, $Fallback)
    if ($null -ne $Object) {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne '') { return $prop.Value }
    }
    return $Fallback
}

function New-SharePassword {
    # Charset avoids quotes, spaces, and shell metacharacters because the
    # password gets embedded in the join command and passed to net use and
    # cmdkey. Ambiguous glyphs (I l O 0 1) are dropped too.
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnpqrstuvwxyz23456789!@#%^*-_=+.~'
    $rng = New-Object System.Security.Cryptography.RNGCryptoServiceProvider
    $buf = New-Object byte[] 1
    $sb = New-Object System.Text.StringBuilder
    $limit = 256 - (256 % $chars.Length)
    while ($sb.Length -lt 24) {
        $rng.GetBytes($buf)
        if ($buf[0] -lt $limit) { [void]$sb.Append($chars[$buf[0] % $chars.Length]) }
    }
    $rng.Dispose()
    return $sb.ToString()
}

function Write-Step {
    param([string]$Message)
    if ($DryRun) { Write-Host "[dry-run] would $Message" } else { Write-Host "* $Message" }
}

# ---------------------------------------------------------------- config ---
if (-not $ConfigPath) {
    $primaryConfig = Join-Path $repoRoot 'paperroute.config.json'
    $legacyConfig = Join-Path $repoRoot 'defaults.json'
    if (Test-Path $primaryConfig) { $ConfigPath = $primaryConfig }
    elseif (Test-Path $legacyConfig) { $ConfigPath = $legacyConfig }
    else { $ConfigPath = $primaryConfig }
}
if (-not (Test-Path $ConfigPath)) {
    throw "No config at $ConfigPath. Copy paperroute.config.example.json to paperroute.config.json, edit it, then run again."
}
$cfg = Get-Content $ConfigPath -Raw | ConvertFrom-Json

$serverName     = [string](Get-ConfigValue $cfg 'serverName' $env:COMPUTERNAME)
$serverIp       = [string](Get-ConfigValue $cfg 'serverIp' '')
$shareName      = [string](Get-ConfigValue $cfg 'shareName' 'PaperRoute')
$shareUser      = [string](Get-ConfigValue $cfg 'shareUser' 'paperroute')
$stagingPath    = [string](Get-ConfigValue $cfg 'stagingPath' 'C:\PaperRoute')
$reconcileHours = [int](Get-ConfigValue $cfg 'reconcileEveryHours' 10)
$publishMinutes = [int](Get-ConfigValue $cfg 'publishEveryMinutes' 30)
$retiredServers = @(Get-ConfigValue $cfg 'retiredServers' @() | Where-Object { $_ })
$dp             = Get-ConfigValue $cfg 'defaultPrinter' $null
$preferPattern  = [string](Get-ConfigValue $dp 'preferPattern' '')
$avoidPattern   = [string](Get-ConfigValue $dp 'avoidPattern' 'Microsoft Print to PDF|XPS|OneNote|Fax')

Write-Host "PaperRoute server installer v$paperRouteVersion"
if ($DryRun) { Write-Host '(dry run: nothing will be changed)' }

# --------------------------------------------------------- detect the IP ---
if (-not $serverIp) {
    $route = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
        Sort-Object -Property RouteMetric, InterfaceMetric | Select-Object -First 1
    $addr = $null
    if ($route) {
        $addr = Get-NetIPAddress -InterfaceIndex $route.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -ne '127.0.0.1' } | Select-Object -First 1
    }
    if (-not $addr) { throw "Could not detect this machine's IPv4 address. Set serverIp in $ConfigPath." }
    $serverIp = $addr.IPAddress
    Write-Host "Detected server IP $serverIp (set serverIp in the config to pin a different one)."
    if ($addr.PrefixOrigin -eq 'Dhcp') {
        Write-Warning "This address came from DHCP. Give the server a static IP or a DHCP reservation, or clients will lose the share when the lease moves."
    }
}

# ------------------------------------------------------ resolve password ---
$stagedClientConfig = Join-Path $stagingPath 'client\config.json'
$stagedCfg = $null
if (Test-Path $stagedClientConfig) {
    try { $stagedCfg = Get-Content $stagedClientConfig -Raw | ConvertFrom-Json } catch { $stagedCfg = $null }
}
$accountExists = $null -ne (Get-LocalUser -Name $shareUser -ErrorAction SilentlyContinue)
$password = $SharePassword
$passwordSource = 'provided'
if (-not $password -and -not $RotatePassword) {
    $password = [string](Get-ConfigValue $cfg 'sharePassword' '')
}
if (-not $password -and -not $RotatePassword -and $stagedCfg) {
    $password = [string](Get-ConfigValue $stagedCfg 'sharePassword' '')
    if ($password) { $passwordSource = 'kept from the existing install' }
}
if (-not $password) {
    $password = New-SharePassword
    $passwordSource = 'generated'
    if ($RotatePassword -and [string](Get-ConfigValue $cfg 'sharePassword' '')) {
        Write-Warning "sharePassword in $ConfigPath was ignored because -RotatePassword was given. That field is now stale; blank it or update it."
    }
    if ($accountExists -and -not $RotatePassword) {
        Write-Warning 'The account already existed but no previous password could be found, so a new one was generated. Any workstation joined earlier holds the old password; rerun the join command on those.'
    }
}

# ----------------------------------------------------- retired identities --
# A reinstall under a new name or IP retires the old identity automatically
# so clients drop connections that point at it. Retirements already staged
# are carried forward too, so a later rerun does not silently lose them.
if ($stagedCfg) {
    foreach ($oldId in @(Get-ConfigValue $stagedCfg 'retiredServers' @() | Where-Object { $_ })) {
        if ($oldId -ne $serverName -and $oldId -ne $serverIp -and ($retiredServers -notcontains $oldId)) {
            $retiredServers += $oldId
        }
    }
    foreach ($oldId in @([string](Get-ConfigValue $stagedCfg 'serverName' ''), [string](Get-ConfigValue $stagedCfg 'serverIp' ''))) {
        if ($oldId -and $oldId -ne $serverName -and $oldId -ne $serverIp -and ($retiredServers -notcontains $oldId)) {
            $retiredServers += $oldId
            Write-Host "Previous server identity '$oldId' added to retiredServers so clients clean up its connections."
        }
    }
}
$selfRetired = @($retiredServers | Where-Object { $_ -eq $serverName -or $_ -eq $serverIp })
if ($selfRetired.Count -gt 0) {
    throw "retiredServers contains this server's own identity ($($selfRetired -join ', ')). Clients would purge and re-add every printer on every run. Remove it from $ConfigPath."
}

# ------------------------------------------------------- share account -----
Write-Step "create or update local account '$shareUser' (read-only share access, no group memberships)"
if (-not $DryRun) {
    $securePw = ConvertTo-SecureString $password -AsPlainText -Force
    if ($accountExists) {
        Set-LocalUser -Name $shareUser -Password $securePw -PasswordNeverExpires $true -UserMayChangePassword $false -AccountNeverExpires
    } else {
        New-LocalUser -Name $shareUser -Password $securePw -PasswordNeverExpires -UserMayNotChangePassword -AccountNeverExpires `
            -Description 'PaperRoute package share access (read-only)' | Out-Null
    }
}

# ------------------------------------------------------------- staging -----
Write-Step "create staging folders under $stagingPath and lock down NTFS permissions"
if (-not $DryRun) {
    New-Item -Path $stagingPath, (Join-Path $stagingPath 'client'), (Join-Path $stagingPath 'drivers') -ItemType Directory -Force | Out-Null
    # SIDs, not names, so this works on any display language:
    # S-1-5-32-544 = Administrators, S-1-5-18 = SYSTEM.
    & icacls.exe $stagingPath /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' "${shareUser}:(OI)(CI)RX" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "icacls failed to set permissions on $stagingPath (exit $LASTEXITCODE)." }
}

# --------------------------------------------------------------- share -----
$adminsName = (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')).Translate([System.Security.Principal.NTAccount]).Value
Write-Step "share $stagingPath as \\$serverName\$shareName ($shareUser read, $adminsName full)"
if (-not $DryRun) {
    $existingShare = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue
    if ($existingShare -and $existingShare.Path -ne $stagingPath) {
        Remove-SmbShare -Name $shareName -Force
        $existingShare = $null
    }
    if (-not $existingShare) {
        New-SmbShare -Name $shareName -Path $stagingPath -ReadAccess $shareUser -FullAccess $adminsName -Description 'PaperRoute package share' | Out-Null
    } else {
        Revoke-SmbShareAccess -Name $shareName -AccountName 'Everyone' -Force -ErrorAction SilentlyContinue | Out-Null
        Grant-SmbShareAccess -Name $shareName -AccountName $shareUser -AccessRight Read -Force | Out-Null
        Grant-SmbShareAccess -Name $shareName -AccountName $adminsName -AccessRight Full -Force | Out-Null
    }
}

# ------------------------------------------------------------ firewall -----
Write-Step 'enable File and Printer Sharing firewall rules, scoped to the Domain and Private profiles'
if (-not $DryRun) {
    # '@FirewallAPI.dll,-28502' is the locale-independent id of the built-in
    # File and Printer Sharing rule group. Stock Windows ships these rules as
    # 'Domain' plus combined 'Private, Public' instances; the combined ones
    # are narrowed to Domain and Private before enabling, so nothing gets
    # opened on Public networks.
    $fpsRules = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28502' -ErrorAction SilentlyContinue |
        Where-Object { $_.Profile.ToString() -match 'Domain|Private' })
    foreach ($rule in $fpsRules) {
        if ($rule.Profile.ToString() -match 'Public') {
            $rule | Set-NetFirewallRule -Profile Domain, Private
        }
    }
    $fpsRules | Enable-NetFirewallRule
}
$publicNets = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' })
foreach ($net in $publicNets) {
    Write-Warning ("Network '{0}' is set to Public, so sharing stays blocked there. If that is actually the trusted LAN, run: Set-NetConnectionProfile -InterfaceIndex {1} -NetworkCategory Private" -f $net.Name, $net.InterfaceIndex)
}

# ------------------------------------------------------------ services -----
Write-Step 'set Spooler and Server services to automatic and start them'
if (-not $DryRun) {
    foreach ($svc in 'Spooler', 'LanmanServer') {
        Set-Service -Name $svc -StartupType Automatic
        Start-Service -Name $svc
    }
}

# ------------------------------------------------------ stage the payload --
Write-Step 'stage the client payload and server tools into the share'
if (-not $DryRun) {
    foreach ($f in 'setup.ps1', 'reconcile.ps1', 'uninstall.ps1') {
        Copy-Item (Join-Path $repoRoot "client\$f") (Join-Path $stagingPath "client\$f") -Force
    }
    Copy-Item (Join-Path $repoRoot 'server\Publish-Queues.ps1') (Join-Path $stagingPath 'Publish-Queues.ps1') -Force

    $clientConfig = [pscustomobject]@{
        serverName          = $serverName
        serverIp            = $serverIp
        shareName           = $shareName
        shareUser           = $shareUser
        sharePassword       = $password
        reconcileEveryHours = $reconcileHours
        retiredServers      = $retiredServers
        defaultPrinter      = [pscustomobject]@{
            preferPattern = $preferPattern
            avoidPattern  = $avoidPattern
        }
    }
    $clientConfig | ConvertTo-Json | Set-Content (Join-Path $stagingPath 'client\config.json') -Encoding UTF8
}

# ---------------------------------------------------- queue publisher ------
Write-Step "publish queues.json now and register the 'PaperRoute Publish Queues' task (every $publishMinutes min)"
if (-not $DryRun) {
    & (Join-Path $stagingPath 'Publish-Queues.ps1') -StagingPath $stagingPath | Out-Null
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -File `"$stagingPath\Publish-Queues.ps1`" -StagingPath `"$stagingPath`""
    $trigStartup = New-ScheduledTaskTrigger -AtStartup
    $trigRepeat = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Minutes $publishMinutes) -RepetitionDuration (New-TimeSpan -Days 3650)
    $systemName = (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')).Translate([System.Security.Principal.NTAccount]).Value
    $taskPrincipal = New-ScheduledTaskPrincipal -UserId $systemName -LogonType ServiceAccount -RunLevel Highest
    $taskSettings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 5) -Hidden
    Register-ScheduledTask -TaskName 'PaperRoute Publish Queues' -Action $action -Trigger $trigStartup, $trigRepeat -Principal $taskPrincipal -Settings $taskSettings -Force | Out-Null
}

# ------------------------------------------------------ sanity: queues -----
$sharedQueues = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Shared -and $_.ShareName })
if ($sharedQueues.Count -eq 0) {
    Write-Warning 'No shared printers found on this machine yet. Install and share your printers, then wait for the publish task (or rerun server\Publish-Queues.ps1).'
}

# ------------------------------------------------------- join command ------
# The files go through Program Files, because this often runs as SYSTEM. Everybody may create files in
# the temp folder of SYSTEM, so somebody signed in to that PC could swap setup.ps1 before it runs.
$joinTemplate = @'
$s='\\__IP__\__SHARE__'; $t="$env:ProgramFiles\PaperRouteSetup"; net use $s /user:__SERVER__\__USER__ '__PASSWORD__' 2>&1 | Out-Null; if (Test-Path "$s\client\setup.ps1") { Remove-Item $t -Recurse -Force -ErrorAction SilentlyContinue; New-Item $t -ItemType Directory -Force | Out-Null; Copy-Item "$s\client\*" $t -Force; net use $s /delete 2>&1 | Out-Null; powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$t\setup.ps1"; Remove-Item $t -Recurse -Force -ErrorAction SilentlyContinue } else { net use $s /delete 2>&1 | Out-Null; Write-Output "$env:COMPUTERNAME : FAIL cannot reach package share" }
'@
$joinPassword = $password -replace "'", "''"
if ($DryRun -and $passwordSource -eq 'generated') { $joinPassword = 'PASSWORD-GENERATED-AT-INSTALL' }
$join = $joinTemplate.Trim()
$join = $join.Replace('__IP__', $serverIp).Replace('__SHARE__', $shareName).Replace('__SERVER__', $serverName)
$join = $join.Replace('__USER__', $shareUser).Replace('__PASSWORD__', $joinPassword)

Write-Step "write the join command to $stagingPath\JOIN-COMMAND.txt"
if (-not $DryRun) {
    Set-Content -Path (Join-Path $stagingPath 'JOIN-COMMAND.txt') -Value $join -Encoding UTF8
}

# -------------------------------------------------------------- summary ----
Write-Host ''
Write-Host '================================================================'
Write-Host " Server        : $serverName ($serverIp)"
Write-Host " Package share : \\$serverName\$shareName  ->  $stagingPath"
Write-Host " Share account : $shareUser (password $passwordSource)"
Write-Host " Shared queues : $($sharedQueues.Count)"
Write-Host " Reconcile     : clients sync at logon and every $reconcileHours h"
Write-Host '================================================================'
Write-Host ''
Write-Host 'Run this on each workstation, in an elevated PowerShell prompt or'
Write-Host 'as SYSTEM through your RMM (also saved to JOIN-COMMAND.txt):'
Write-Host ''
Write-Host $join
Write-Host ''
if ($DryRun) {
    if ($passwordSource -eq 'generated') {
        Write-Host 'Note: the password above is a placeholder. The real install generates the actual one.'
        Write-Host ''
    }
    Write-Host 'Dry run finished. Nothing was changed.'
}
