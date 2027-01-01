<#
PaperRoute Console - a graphical front end for the PaperRoute workgroup print
server tool. It drives the same audited scripts the command line uses:

  - Dashboard : live status of the server, share, account, firewall, task
  - Health    : read-only doctor with an optional HTML report
  - Setup     : install / repair / rotate password / uninstall (with a preview)
  - Queues    : share or unshare printers, republish the manifest
  - Deploy    : push the client join to workstations you administer
  - Drivers   : export driver packages Point and Print cannot deliver
  - Settings  : edit paperroute.config.json in place
  - About     : version and links

Read-only status is gathered in process; anything that changes the machine is
run through the vetted server\*.ps1 scripts so there is one implementation to
trust. Run elevated (the compiled EXE requests elevation automatically).

Runs on Windows PowerShell 5.1 (the shipped EXE) and PowerShell 7+.
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:PRVersion = '1.1.4'

# ---------------------------------------------------------- locate ourselves --
# The build embeds every server\ and client\ script into $PREmbedded (relative
# path -> base64). When that is populated (the compiled EXE), the console is
# fully self-contained: it extracts the scripts to a per-user working folder on
# launch and runs from there, so it works from any location with nothing beside
# it. Run loosely as a .ps1 (dev), $PREmbedded is empty and it uses the repo.

# PR_EMBED_BEGIN (build injects the payload here; do not edit by hand)
$script:PREmbedded = @{}
# PR_EMBED_END

function Get-PRRoot {
    # Loose .ps1 (including ISE): $PSScriptRoot is gui\, repo root is its parent.
    if ($PSScriptRoot) { return (Split-Path -Parent $PSScriptRoot) }
    $selfExe = $null
    try { $selfExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
    if ($selfExe -and $selfExe -match '(?i)\\PaperRouteConsole\.exe$') { return (Split-Path -Parent $selfExe) }
    if ($MyInvocation.MyCommand.Path) { return (Split-Path -Parent $MyInvocation.MyCommand.Path) }
    return (Get-Location).Path
}

function Expand-PREmbedded {
    # Write the embedded scripts to $Dest, mirroring their relative paths.
    param([string]$Dest)
    New-Item $Dest -ItemType Directory -Force | Out-Null
    foreach ($rel in $script:PREmbedded.Keys) {
        $target = Join-Path $Dest $rel
        $dir = Split-Path -Parent $target
        if ($dir -and -not (Test-Path $dir)) { New-Item $dir -ItemType Directory -Force | Out-Null }
        [System.IO.File]::WriteAllBytes($target, [Convert]::FromBase64String($script:PREmbedded[$rel]))
    }
}

if ($script:PREmbedded.Count -gt 0) {
    # Self-contained EXE: extract to a writable per-user folder and run there.
    $script:PRRoot = Join-Path $env:LOCALAPPDATA 'PaperRoute'
    try { Expand-PREmbedded $script:PRRoot } catch { }
} else {
    $script:PRRoot = Get-PRRoot
}
$script:PRServerDir = Join-Path $script:PRRoot 'server'
$script:PRConfigName = 'paperroute.config.json'
$script:PRConfigPath = Join-Path $script:PRRoot $script:PRConfigName
$script:PRLegacyConfigPath = Join-Path $script:PRRoot 'defaults.json'
$script:PRExamplePath = Join-Path $script:PRRoot 'paperroute.config.example.json'
$script:PRDeployScript = Join-Path $script:PRServerDir 'Deploy-Workstations.ps1'

# Self-test hook: resolve/extract, report, and exit without showing the window.
if ($env:PR_SELFTEST) {
    $r = @()
    $r += "PREmbedded count = $($script:PREmbedded.Count)"
    $r += "PRRoot           = $script:PRRoot"
    $r += "PRServerDir      = $script:PRServerDir"
    $r += "Deploy exists    = $(Test-Path $script:PRDeployScript)"
    $r += "Install exists   = $(Test-Path (Join-Path $script:PRServerDir 'Install-PaperRouteServer.ps1'))"
    $r += "client\setup     = $(Test-Path (Join-Path $script:PRRoot 'client\setup.ps1'))"
    $r += "example config   = $(Test-Path $script:PRExamplePath)"
    Set-Content -Path (Join-Path $env:TEMP 'pr-selftest.txt') -Value $r -Encoding ASCII
    return
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms

# ------------------------------------------------------------------ config ----
function Get-PRConfigValue {
    param($Object, [string]$Name, $Fallback)
    if ($null -ne $Object) {
        $prop = $Object.PSObject.Properties[$Name]
        if ($null -ne $prop -and $null -ne $prop.Value -and "$($prop.Value)" -ne '') { return $prop.Value }
    }
    return $Fallback
}

function Read-PRConfig {
    # Prefer paperroute.config.json, then a legacy defaults.json (from an older
    # install), then the example so a first run has something to show/edit.
    $path = $null
    foreach ($candidate in @($script:PRConfigPath, $script:PRLegacyConfigPath, $script:PRExamplePath)) {
        if (Test-Path $candidate) { $path = $candidate; break }
    }
    if ($path) {
        try { return Get-Content $path -Raw | ConvertFrom-Json } catch { return $null }
    }
    return $null
}

function New-PRSharePassword {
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

function Save-PRConfig {
    <#
    Atomic write-then-replace of paperroute.config.json from the Settings fields.
    Returns $null on success or an error string.
    #>
    param([hashtable]$Values)
    try {
        $retired = @()
        if ($Values.retiredServers) {
            $retired = @($Values.retiredServers -split '[,;\r\n]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        }
        # TryParse zeroes its out-param on failure, so only accept it on
        # success and with a sane floor; otherwise keep the default.
        $hours = 10; $ph = 0; if ([int]::TryParse([string]$Values.reconcileEveryHours, [ref]$ph) -and $ph -ge 1) { $hours = $ph }
        $mins = 30;  $pm = 0; if ([int]::TryParse([string]$Values.publishEveryMinutes, [ref]$pm) -and $pm -ge 1) { $mins = $pm }
        $obj = [ordered]@{
            serverName          = [string]$Values.serverName
            serverIp            = [string]$Values.serverIp
            shareName           = [string]$Values.shareName
            shareUser           = [string]$Values.shareUser
            sharePassword       = [string]$Values.sharePassword
            stagingPath         = [string]$Values.stagingPath
            reconcileEveryHours = $hours
            publishEveryMinutes = $mins
            retiredServers      = $retired
            defaultPrinter      = [ordered]@{
                preferPattern = [string]$Values.preferPattern
                avoidPattern  = [string]$Values.avoidPattern
            }
        }
        $json = ($obj | ConvertTo-Json -Depth 5)
        $tmp = "$($script:PRConfigPath).tmp"
        Set-Content -Path $tmp -Value $json -Encoding UTF8
        if (Test-Path $script:PRConfigPath) { [System.IO.File]::Replace($tmp, $script:PRConfigPath, [NullString]::Value) }
        else { [System.IO.File]::Move($tmp, $script:PRConfigPath) }
        return $null
    } catch {
        return $_.Exception.Message
    }
}

# -------------------------------------------------------- updates / install --
$script:PRRepo = 'TheAbider/PaperRoute'

function ConvertTo-PRCmdArg {
    # Quote a value for a child command line, doubling a trailing backslash so
    # it does not escape the closing quote (matters for drive-root paths).
    param([string]$Value)
    if ($Value.EndsWith('\')) { $Value = $Value + '\' }
    return '"' + $Value + '"'
}

function Get-PRSelfExe {
    # Returns the compiled EXE path when running as the packaged app, else $null.
    # As a loose .ps1 (including the ISE) $PSScriptRoot is set, so bail early.
    if ($PSScriptRoot) { return $null }
    $p = $null
    try { $p = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName } catch { }
    if ($p -and $p -match '(?i)\\PaperRouteConsole\.exe$') { return $p }
    return $null
}

function ConvertTo-PRVersion {
    param([string]$Text)
    if (-not $Text) { return $null }
    $m = [regex]::Match($Text, '(\d+)\.(\d+)\.(\d+)')
    if (-not $m.Success) { return $null }
    return [version]$m.Value
}

function Get-PRLatestRelease {
    # Queries the GitHub releases API. Returns a small object or throws.
    $uri = "https://api.github.com/repos/$($script:PRRepo)/releases/latest"
    $headers = @{ 'User-Agent' = 'PaperRoute-Console'; 'Accept' = 'application/vnd.github+json' }
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $rel = Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 20
    $zip = $rel.assets | Where-Object { $_.name -match '(?i)^PaperRoute.*\.zip$' } | Select-Object -First 1
    $exe = $rel.assets | Where-Object { $_.name -match '(?i)PaperRouteConsole\.exe$' } | Select-Object -First 1
    return [pscustomobject]@{
        Version  = (ConvertTo-PRVersion $rel.tag_name)
        Tag      = $rel.tag_name
        ZipUrl   = if ($zip) { $zip.browser_download_url } else { $null }
        ExeUrl   = if ($exe) { $exe.browser_download_url } else { $null }
        HtmlUrl  = $rel.html_url
    }
}

function Invoke-PRSelfUpdate {
    <#
    EXE mode only. Downloads the release zip, extracts it, and hands off to a
    detached updater that waits for us to exit, copies the new files over the
    install folder (keeping your config file), and relaunches. Returns an error
    string, or $null when the handoff started (the app then closes).
    #>
    param($Release)
    $selfExe = Get-PRSelfExe
    if (-not $selfExe) { return 'Self-update is only available in the packaged app. Use git pull for the source checkout.' }
    if (-not $Release.ZipUrl) { return 'This release has no packaged zip to update from.' }
    $installDir = Split-Path -Parent $selfExe
    $work = Join-Path $env:TEMP ('PaperRouteUpdate-' + [guid]::NewGuid().ToString('N'))
    $zipPath = Join-Path $work 'update.zip'
    $extract = Join-Path $work 'extract'
    try {
        New-Item $work -ItemType Directory -Force | Out-Null
        New-Item $extract -ItemType Directory -Force | Out-Null
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $Release.ZipUrl -OutFile $zipPath -Headers @{ 'User-Agent' = 'PaperRoute-Console' } -TimeoutSec 120
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extract)
        # If the zip has a single top-level folder, descend into it.
        $srcRoot = $extract
        $top = @(Get-ChildItem $extract)
        if ($top.Count -eq 1 -and $top[0].PSIsContainer) { $srcRoot = $top[0].FullName }

        $updater = Join-Path $work 'apply-update.ps1'
        # The updater waits for us to actually exit, copies the new files over
        # the install dir (keeping the operator's config), and only relaunches
        # if robocopy succeeded. On failure it keeps the download and drops a
        # note beside the EXE instead of leaving a half-updated install.
        $updaterBody = @"
param([int]`$WaitPid, [string]`$Src, [string]`$Dst, [string]`$Exe)
`$deadline = (Get-Date).AddSeconds(90)
while ((Get-Process -Id `$WaitPid -ErrorAction SilentlyContinue) -and (Get-Date) -lt `$deadline) { Start-Sleep -Milliseconds 500 }
Start-Sleep -Seconds 1
# Copy everything except the operator's own config, do not purge extras.
& robocopy.exe `$Src `$Dst /E /XF paperroute.config.json defaults.json /R:2 /W:1 /NFL /NDL /NJH /NJS /NP | Out-Null
`$rc = `$LASTEXITCODE
if (`$rc -ge 8) {
    Set-Content -Path (Join-Path `$Dst 'update-failed.log') -Value "robocopy exit `$rc updating from `$Src on `$(Get-Date -Format s). Your existing install is unchanged; the download is kept at `$Src." -Encoding UTF8
    exit 1
}
Start-Process -FilePath `$Exe
Start-Sleep -Seconds 2
Remove-Item (Split-Path -Parent `$Src) -Recurse -Force -ErrorAction SilentlyContinue
"@
        Set-Content -Path $updater -Value $updaterBody -Encoding UTF8
        # 5.1's Start-Process -ArgumentList space-joins without quoting, so any
        # path with a space (a user profile, an install dir) would split. Build
        # one pre-quoted argument string instead.
        $argLine = ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File {0} -WaitPid {1} -Src {2} -Dst {3} -Exe {4}' -f (ConvertTo-PRCmdArg $updater), $PID, (ConvertTo-PRCmdArg $srcRoot), (ConvertTo-PRCmdArg $installDir), (ConvertTo-PRCmdArg $selfExe))
        Start-Process -FilePath 'powershell.exe' -ArgumentList $argLine -WindowStyle Hidden
        return $null
    } catch {
        Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
        return "Update failed: $($_.Exception.Message)"
    }
}

function Install-PRToPC {
    <#
    Puts the app in a stable per-user location with a Start Menu shortcut.
    The compiled EXE is self-contained, so this just copies the single EXE and
    makes a shortcut. Returns @{ Path; ShortcutCreated } or throws.
    #>
    $target = Join-Path $env:LOCALAPPDATA 'Programs\PaperRoute'
    New-Item $target -ItemType Directory -Force | Out-Null
    $selfExe = Get-PRSelfExe
    $shortcutCreated = $false
    $launch = $null
    if ($selfExe) {
        Copy-Item $selfExe (Join-Path $target 'PaperRouteConsole.exe') -Force
        $launch = Join-Path $target 'PaperRouteConsole.exe'
    }
    if ($launch -and (Test-Path $launch)) {
        $startMenu = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
        $lnk = Join-Path $startMenu 'PaperRoute Console.lnk'
        $ws = New-Object -ComObject WScript.Shell
        $sc = $ws.CreateShortcut($lnk)
        $sc.TargetPath = $launch
        $sc.WorkingDirectory = $target
        $sc.Description = 'PaperRoute print server console'
        $sc.Save()
        $shortcutCreated = $true
    }
    return @{ Path = $target; ShortcutCreated = $shortcutCreated }
}

# ------------------------------------------------------------------ status ----
function Test-PRAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-PRStatus {
    # All read-only. Never throws; unknown pieces come back as such.
    $cfg = Read-PRConfig
    $shareName = [string](Get-PRConfigValue $cfg 'shareName' 'PaperRoute')
    $shareUser = [string](Get-PRConfigValue $cfg 'shareUser' 'paperroute')
    $serverName = [string](Get-PRConfigValue $cfg 'serverName' $env:COMPUTERNAME)
    $serverIp = [string](Get-PRConfigValue $cfg 'serverIp' '')
    $stagingPath = [string](Get-PRConfigValue $cfg 'stagingPath' 'C:\PaperRoute')

    $s = [ordered]@{
        ServerName = $serverName; ServerIp = $serverIp
        ShareOk = $false; ShareText = 'not shared'
        AccountOk = $false; AccountText = 'missing'
        FirewallOk = $false; FirewallText = 'unknown'
        TaskOk = $false; TaskText = 'not registered'
        QueueCount = 0
        PublishedText = 'never'
    }
    try { $sh = Get-SmbShare -Name $shareName -ErrorAction SilentlyContinue; if ($sh) { $s.ShareOk = $true; $s.ShareText = "\\$serverName\$shareName" } } catch { }
    try { if (Get-LocalUser -Name $shareUser -ErrorAction SilentlyContinue) { $s.AccountOk = $true; $s.AccountText = $shareUser } } catch { }
    try {
        $fps = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28502' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq $true -and $_.Profile.ToString() -match 'Domain|Private' })
        if ($fps.Count -gt 0) { $s.FirewallOk = $true; $s.FirewallText = "$($fps.Count) rules on" } else { $s.FirewallText = 'not enabled' }
    } catch { }
    try { if (Get-ScheduledTask -TaskName 'PaperRoute Publish Queues' -ErrorAction SilentlyContinue) { $s.TaskOk = $true; $s.TaskText = 'registered' } } catch { }
    try { $s.QueueCount = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Shared -and $_.ShareName }).Count } catch { }
    try {
        $qj = Join-Path $stagingPath 'queues.json'
        if (Test-Path $qj) { $m = Get-Content $qj -Raw | ConvertFrom-Json; if ($m.generated) { $s.PublishedText = $m.generated } }
    } catch { }
    return $s
}

function Get-PRSharedPrinters {
    $rows = @()
    try {
        $rows = Get-Printer -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Shared = [bool]$_.Shared; ShareName = [string]$_.ShareName; Driver = $_.DriverName }
        }
    } catch { }
    return @($rows)
}

function Get-PRDrivers {
    $rows = @()
    try {
        $rows = Get-PrinterDriver -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
            [pscustomobject]@{ Name = $_.Name; Version = "Type $($_.MajorVersion)"; Environment = $_.PrinterEnvironment }
        }
    } catch { }
    return @($rows)
}

# ------------------------------------------------------- background work bag ---
# A synchronized bag carries data into a background runspace and log/progress
# lines back out. The UI drains it on a DispatcherTimer, so the window never
# blocks while a script runs.
function New-PRBag {
    $bag = [hashtable]::Synchronized(@{})
    $bag.Lines = New-Object System.Collections.Concurrent.ConcurrentQueue[string]
    $bag.Progress = New-Object System.Collections.Concurrent.ConcurrentQueue[object]
    $bag.Running = $true
    $bag.PS = $null
    $bag.RS = $null
    $bag.Handle = $null
    return $bag
}

function Start-PRWork {
    param([hashtable]$Bag, [scriptblock]$Work)
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.ThreadOptions = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('Bag', $Bag)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Work)
    $Bag.PS = $ps
    $Bag.RS = $rs
    $Bag.Handle = $ps.BeginInvoke()
}

# Scriptblock body used inside the runspace to stream a child script's output.
$script:PRRunScriptBody = {
    try {
        $prArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Bag.Script) + $Bag.ScriptArgs
        & powershell.exe @prArgs 2>&1 | ForEach-Object { $Bag.Lines.Enqueue([string]$_) }
        $Bag.Lines.Enqueue("[finished, exit $LASTEXITCODE]")
    } catch {
        $Bag.Lines.Enqueue("ERROR: $($_.Exception.Message)")
    } finally {
        $Bag.Running = $false
    }
}

# =============================================================================
#  XAML
# =============================================================================
$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PaperRoute Console" Height="720" Width="1080" MinHeight="560" MinWidth="900"
        WindowStartupLocation="CenterScreen" Background="#0E1116" FontFamily="Segoe UI" TextOptions.TextFormattingMode="Ideal" UseLayoutRounding="True">
  <Window.Resources>
    <SolidColorBrush x:Key="Bg" Color="#0E1116"/>
    <SolidColorBrush x:Key="Side" Color="#14171E"/>
    <SolidColorBrush x:Key="Card" Color="#191D27"/>
    <SolidColorBrush x:Key="CardHi" Color="#1F2430"/>
    <SolidColorBrush x:Key="Border" Color="#272D3B"/>
    <SolidColorBrush x:Key="Text" Color="#ECEEF3"/>
    <SolidColorBrush x:Key="Muted" Color="#8B93A3"/>
    <SolidColorBrush x:Key="Faint" Color="#616A7B"/>
    <SolidColorBrush x:Key="Accent" Color="#5B8CFA"/>
    <SolidColorBrush x:Key="AccentSoft" Color="#1B2740"/>
    <SolidColorBrush x:Key="AccentText" Color="#A9C2FF"/>
    <SolidColorBrush x:Key="Good" Color="#3ECF8E"/>
    <SolidColorBrush x:Key="Bad" Color="#F0736F"/>
    <SolidColorBrush x:Key="Warn" Color="#F2B84B"/>

    <Style TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
    </Style>

    <Style x:Key="H1" TargetType="TextBlock">
      <Setter Property="FontSize" Value="23"/>
      <Setter Property="FontWeight" Value="Bold"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Margin" Value="0,0,0,3"/>
    </Style>
    <Style x:Key="Sub" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Muted}"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
      <Setter Property="Margin" Value="0,0,0,18"/>
    </Style>
    <Style x:Key="SectionLabel" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Faint}"/>
      <Setter Property="FontSize" Value="11"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style x:Key="CardBox" TargetType="Border">
      <Setter Property="Background" Value="{StaticResource Card}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Border}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="CornerRadius" Value="12"/>
    </Style>
    <Style x:Key="Tile" TargetType="Border" BasedOn="{StaticResource CardBox}">
      <Setter Property="Padding" Value="18,15,18,15"/>
      <Setter Property="Margin" Value="0,0,14,14"/>
    </Style>
    <Style x:Key="ActionCard" TargetType="Button">
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,14,0"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="VerticalContentAlignment" Value="Top"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{StaticResource Card}" BorderBrush="{StaticResource Border}" BorderThickness="1" CornerRadius="12" Padding="16,15,16,15">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="{StaticResource CardHi}"/>
                <Setter TargetName="b" Property="BorderBrush" Value="{StaticResource Accent}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Nav" TargetType="Button">
      <Setter Property="Height" Value="40"/>
      <Setter Property="Foreground" Value="{StaticResource Muted}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Padding" Value="13,0,0,0"/>
      <Setter Property="FontSize" Value="13.5"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid Margin="10,2,12,2">
              <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="8"/>
              <Border x:Name="bar" Width="3" Height="17" HorizontalAlignment="Left" Background="{StaticResource Accent}" CornerRadius="2" Margin="0,0,0,0" Visibility="Collapsed"/>
              <ContentPresenter VerticalAlignment="Center" HorizontalAlignment="Left" Margin="{TemplateBinding Padding}"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="b" Property="Background" Value="#1B2130"/>
                <Setter Property="Foreground" Value="{StaticResource Text}"/>
              </Trigger>
              <Trigger Property="Tag" Value="active">
                <Setter TargetName="b" Property="Background" Value="{StaticResource AccentSoft}"/>
                <Setter TargetName="bar" Property="Visibility" Value="Visible"/>
                <Setter Property="Foreground" Value="{StaticResource AccentText}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="NavIcon" TargetType="TextBlock">
      <Setter Property="FontFamily" Value="Segoe MDL2 Assets"/>
      <Setter Property="FontSize" Value="15"/>
      <Setter Property="Width" Value="27"/>
      <Setter Property="TextWrapping" Value="NoWrap"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Foreground" Value="{Binding Foreground, RelativeSource={RelativeSource AncestorType={x:Type Button}}}"/>
    </Style>
    <Style x:Key="NavText" TargetType="TextBlock">
      <Setter Property="TextWrapping" Value="NoWrap"/>
      <Setter Property="VerticalAlignment" Value="Center"/>
      <Setter Property="Foreground" Value="{Binding Foreground, RelativeSource={RelativeSource AncestorType={x:Type Button}}}"/>
    </Style>

    <Style x:Key="Primary" TargetType="Button">
      <Setter Property="Height" Value="36"/>
      <Setter Property="Padding" Value="16,0,16,0"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Background" Value="{StaticResource Accent}"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,10,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="8">
              <ContentPresenter VerticalAlignment="Center" HorizontalAlignment="Center" Margin="{TemplateBinding Padding}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#5F9BF7"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter TargetName="b" Property="Background" Value="#33384A"/><Setter Property="Foreground" Value="#7A828F"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Ghost" TargetType="Button" BasedOn="{StaticResource Primary}">
      <Setter Property="Background" Value="#252A38"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="b" Background="{TemplateBinding Background}" CornerRadius="8" BorderBrush="{StaticResource Border}" BorderThickness="1">
              <ContentPresenter VerticalAlignment="Center" HorizontalAlignment="Center" Margin="{TemplateBinding Padding}"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="b" Property="Background" Value="#2E3446"/></Trigger>
              <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="#6B7280"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="Danger" TargetType="Button" BasedOn="{StaticResource Primary}">
      <Setter Property="Background" Value="#7F2A2A"/>
    </Style>

    <Style x:Key="Field" TargetType="TextBox">
      <Setter Property="Height" Value="32"/>
      <Setter Property="Background" Value="#12151D"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="CaretBrush" Value="{StaticResource Text}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Border}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Padding" Value="8,6,8,6"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
    </Style>

    <Style x:Key="Log" TargetType="TextBox">
      <Setter Property="Background" Value="#0B0D12"/>
      <Setter Property="Foreground" Value="#C7D0DC"/>
      <Setter Property="FontFamily" Value="Consolas"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="BorderBrush" Value="{StaticResource Border}"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="VerticalScrollBarVisibility" Value="Auto"/>
      <Setter Property="TextWrapping" Value="NoWrap"/>
      <Setter Property="Padding" Value="8"/>
    </Style>

    <Style x:Key="FieldLabel" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{StaticResource Muted}"/>
      <Setter Property="FontSize" Value="12"/>
      <Setter Property="Margin" Value="0,10,0,3"/>
      <Setter Property="TextWrapping" Value="Wrap"/>
    </Style>

    <Style x:Key="ScrollThumb" TargetType="Thumb">
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Thumb"><Border Background="#3A4257" CornerRadius="4" Margin="2"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ScrollPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Width" Value="12"/>
      <Setter Property="MinWidth" Value="12"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource ScrollThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Width" Value="Auto"/>
          <Setter Property="MinWidth" Value="0"/>
          <Setter Property="Height" Value="12"/>
          <Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template">
            <Setter.Value>
              <ControlTemplate TargetType="ScrollBar">
                <Grid Background="Transparent">
                  <Track x:Name="PART_Track">
                    <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                    <Track.Thumb><Thumb Style="{StaticResource ScrollThumb}"/></Track.Thumb>
                    <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource ScrollPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
                  </Track>
                </Grid>
              </ControlTemplate>
            </Setter.Value>
          </Setter>
        </Trigger>
      </Style.Triggers>
    </Style>

    <Style TargetType="DataGrid">
      <Setter Property="Background" Value="{StaticResource Card}"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="BorderBrush" Value="{StaticResource Border}"/>
      <Setter Property="RowBackground" Value="#1B1F29"/>
      <Setter Property="AlternatingRowBackground" Value="#1E232E"/>
      <Setter Property="GridLinesVisibility" Value="None"/>
      <Setter Property="HeadersVisibility" Value="Column"/>
      <Setter Property="IsReadOnly" Value="True"/>
      <Setter Property="AutoGenerateColumns" Value="True"/>
      <Setter Property="CanUserAddRows" Value="False"/>
      <Setter Property="RowHeight" Value="28"/>
    </Style>
    <Style TargetType="DataGridColumnHeader">
      <Setter Property="Background" Value="#12151D"/>
      <Setter Property="Foreground" Value="{StaticResource Muted}"/>
      <Setter Property="Padding" Value="8,6,8,6"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
    </Style>
    <Style TargetType="DataGridCell">
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="8,0,8,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="DataGridCell">
            <Border Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
      <Style.Triggers>
        <Trigger Property="IsSelected" Value="True">
          <Setter Property="Background" Value="#2B3550"/>
          <Setter Property="Foreground" Value="{StaticResource Text}"/>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Height" Value="32"/>
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Background" Value="#12151D"/>
      <Setter Property="BorderBrush" Value="{StaticResource Border}"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBox">
            <Grid>
              <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6"/>
              <ToggleButton Focusable="False" IsChecked="{Binding Path=IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}">
                <ToggleButton.Template>
                  <ControlTemplate TargetType="ToggleButton"><Border Background="Transparent"/></ControlTemplate>
                </ToggleButton.Template>
              </ToggleButton>
              <ContentPresenter IsHitTestVisible="False" Content="{TemplateBinding SelectionBoxItem}" ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}" Margin="10,0,26,0" VerticalAlignment="Center" HorizontalAlignment="Left"/>
              <Path IsHitTestVisible="False" Data="M0,0 L4,4 L8,0 Z" Fill="{StaticResource Muted}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
              <Popup x:Name="PART_Popup" Placement="Bottom" IsOpen="{TemplateBinding IsDropDownOpen}" AllowsTransparency="True" Focusable="False" PopupAnimation="Slide">
                <Border Background="#161A24" BorderBrush="{StaticResource Border}" BorderThickness="1" CornerRadius="6" MinWidth="{TemplateBinding ActualWidth}" Margin="0,4,0,0">
                  <ScrollViewer><StackPanel IsItemsHost="True"/></ScrollViewer>
                </Border>
              </Popup>
            </Grid>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{StaticResource Text}"/>
      <Setter Property="Padding" Value="10,6,10,6"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ComboBoxItem">
            <Border x:Name="ib" Background="{TemplateBinding Background}" Padding="{TemplateBinding Padding}">
              <ContentPresenter/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="ib" Property="Background" Value="#26304A"/></Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid>
    <Grid.ColumnDefinitions>
      <ColumnDefinition Width="220"/>
      <ColumnDefinition Width="*"/>
    </Grid.ColumnDefinitions>

    <!-- Sidebar -->
    <Border Grid.Column="0" Background="{StaticResource Side}" BorderBrush="{StaticResource Border}" BorderThickness="0,0,1,0">
      <Grid>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/>
          <RowDefinition Height="*"/>
          <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Orientation="Horizontal" Margin="20,22,18,20">
          <Border Width="34" Height="34" CornerRadius="9" Background="{StaticResource Accent}" Margin="0,0,11,0">
            <TextBlock Text="&#xE749;" FontFamily="Segoe MDL2 Assets" FontSize="17" Foreground="White" HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <StackPanel VerticalAlignment="Center">
            <TextBlock Text="PaperRoute" FontSize="16" FontWeight="Bold"/>
            <TextBlock Text="print server console" Foreground="{StaticResource Faint}" FontSize="11"/>
          </StackPanel>
        </StackPanel>
        <StackPanel Grid.Row="1" Margin="0,4,0,0">
          <Button x:Name="NavDashboard" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE80F;"/><TextBlock Style="{StaticResource NavText}" Text="Dashboard"/></StackPanel></Button>
          <Button x:Name="NavHealth" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE95E;"/><TextBlock Style="{StaticResource NavText}" Text="Health check"/></StackPanel></Button>
          <Button x:Name="NavSetup" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE90F;"/><TextBlock Style="{StaticResource NavText}" Text="Setup"/></StackPanel></Button>
          <Button x:Name="NavQueues" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE749;"/><TextBlock Style="{StaticResource NavText}" Text="Queues"/></StackPanel></Button>
          <Button x:Name="NavDeploy" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE968;"/><TextBlock Style="{StaticResource NavText}" Text="Deploy to workstations"/></StackPanel></Button>
          <Button x:Name="NavDrivers" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE950;"/><TextBlock Style="{StaticResource NavText}" Text="Drivers"/></StackPanel></Button>
          <Button x:Name="NavSettings" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE713;"/><TextBlock Style="{StaticResource NavText}" Text="Settings"/></StackPanel></Button>
          <Button x:Name="NavAbout" Style="{StaticResource Nav}"><StackPanel Orientation="Horizontal"><TextBlock Style="{StaticResource NavIcon}" Text="&#xE946;"/><TextBlock Style="{StaticResource NavText}" Text="About"/></StackPanel></Button>
        </StackPanel>
        <StackPanel Grid.Row="2" Margin="18,0,18,16">
          <Border x:Name="UpdateBadge" Background="#12261C" CornerRadius="8" Padding="11,8,11,8" Margin="0,0,0,10" Visibility="Collapsed" Cursor="Hand">
            <StackPanel Orientation="Horizontal">
              <TextBlock Text="&#xE895;" FontFamily="Segoe MDL2 Assets" FontSize="12" Foreground="{StaticResource Good}" Margin="0,0,8,0" VerticalAlignment="Center"/>
              <TextBlock x:Name="UpdateBadgeText" Foreground="{StaticResource Good}" FontSize="11.5" Text="Update available" VerticalAlignment="Center"/>
            </StackPanel>
          </Border>
          <Border x:Name="AdminBadge" Background="#2E2413" CornerRadius="8" Padding="11,8,11,8" Margin="0,0,0,10" Visibility="Collapsed">
            <StackPanel Orientation="Horizontal">
              <TextBlock Text="&#xE7BA;" FontFamily="Segoe MDL2 Assets" FontSize="12" Foreground="{StaticResource Warn}" Margin="0,0,8,0" VerticalAlignment="Center"/>
              <TextBlock x:Name="AdminBadgeText" Foreground="{StaticResource Warn}" FontSize="11.5" Text="Not elevated" VerticalAlignment="Center"/>
            </StackPanel>
          </Border>
          <TextBlock x:Name="VersionText" Foreground="{StaticResource Faint}" FontSize="11" Text="v1.1.0" Margin="4,0,0,0"/>
        </StackPanel>
      </Grid>
    </Border>

    <!-- Content -->
    <Grid Grid.Column="1" Margin="28,24,28,24">

      <!-- Dashboard -->
      <ScrollViewer x:Name="PanelDashboard" VerticalScrollBarVisibility="Auto">
        <Grid>
          <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
          <Grid Grid.Row="0" Margin="0,0,0,20">
            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0">
              <TextBlock Style="{StaticResource H1}" Text="Dashboard"/>
              <TextBlock Foreground="{StaticResource Muted}" FontSize="13" Text="Live state of this print server."/>
            </StackPanel>
            <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
              <Border x:Name="HeaderStatusPill" CornerRadius="20" Background="{StaticResource AccentSoft}" Padding="12,6,14,6" Margin="0,0,12,0" VerticalAlignment="Center">
                <StackPanel Orientation="Horizontal">
                  <Ellipse x:Name="HeaderStatusDot" Width="8" Height="8" Fill="{StaticResource Muted}" Margin="0,0,8,0" VerticalAlignment="Center"/>
                  <TextBlock x:Name="HeaderStatusText" Text="checking..." FontSize="12.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
                </StackPanel>
              </Border>
              <Button x:Name="BtnRefresh" Style="{StaticResource Ghost}" Margin="0"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE72C;" FontFamily="Segoe MDL2 Assets" FontSize="13" Margin="0,0,7,0" VerticalAlignment="Center"/><TextBlock Text="Refresh" VerticalAlignment="Center"/></StackPanel></Button>
            </StackPanel>
          </Grid>

          <UniformGrid Grid.Row="1" Columns="3" Margin="0,0,-14,0">
            <Border Style="{StaticResource Tile}">
              <StackPanel>
                <TextBlock Style="{StaticResource SectionLabel}" Text="SERVER"/>
                <TextBlock x:Name="ValServer" Text="-" FontSize="19" FontWeight="SemiBold" Margin="0,9,0,0" TextTrimming="CharacterEllipsis"/>
                <TextBlock x:Name="ValServerIp" Text="" Foreground="{StaticResource Muted}" FontSize="12.5" Margin="0,2,0,0"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Tile}">
              <StackPanel>
                <DockPanel LastChildFill="False"><TextBlock DockPanel.Dock="Left" Style="{StaticResource SectionLabel}" Text="PACKAGE SHARE"/><Ellipse DockPanel.Dock="Right" x:Name="DotShare" Width="9" Height="9" Fill="{StaticResource Muted}" VerticalAlignment="Center"/></DockPanel>
                <TextBlock x:Name="ValShare" Text="-" FontSize="16" FontWeight="SemiBold" Margin="0,9,0,0" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Tile}">
              <StackPanel>
                <DockPanel LastChildFill="False"><TextBlock DockPanel.Dock="Left" Style="{StaticResource SectionLabel}" Text="SHARE ACCOUNT"/><Ellipse DockPanel.Dock="Right" x:Name="DotAccount" Width="9" Height="9" Fill="{StaticResource Muted}" VerticalAlignment="Center"/></DockPanel>
                <TextBlock x:Name="ValAccount" Text="-" FontSize="16" FontWeight="SemiBold" Margin="0,9,0,0" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Tile}">
              <StackPanel>
                <DockPanel LastChildFill="False"><TextBlock DockPanel.Dock="Left" Style="{StaticResource SectionLabel}" Text="FIREWALL"/><Ellipse DockPanel.Dock="Right" x:Name="DotFirewall" Width="9" Height="9" Fill="{StaticResource Muted}" VerticalAlignment="Center"/></DockPanel>
                <TextBlock x:Name="ValFirewall" Text="-" FontSize="16" FontWeight="SemiBold" Margin="0,9,0,0" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Tile}">
              <StackPanel>
                <DockPanel LastChildFill="False"><TextBlock DockPanel.Dock="Left" Style="{StaticResource SectionLabel}" Text="PUBLISH TASK"/><Ellipse DockPanel.Dock="Right" x:Name="DotTask" Width="9" Height="9" Fill="{StaticResource Muted}" VerticalAlignment="Center"/></DockPanel>
                <TextBlock x:Name="ValTask" Text="-" FontSize="16" FontWeight="SemiBold" Margin="0,9,0,0" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
            </Border>
            <Border Style="{StaticResource Tile}">
              <StackPanel>
                <TextBlock Style="{StaticResource SectionLabel}" Text="SHARED QUEUES"/>
                <TextBlock x:Name="ValQueues" Text="-" FontSize="19" FontWeight="SemiBold" Margin="0,9,0,0"/>
                <TextBlock x:Name="ValPublished" Text="" Foreground="{StaticResource Muted}" FontSize="11.5" Margin="0,2,0,0" TextTrimming="CharacterEllipsis"/>
              </StackPanel>
            </Border>
          </UniformGrid>

          <TextBlock Grid.Row="2" Style="{StaticResource SectionLabel}" Text="QUICK ACTIONS" Margin="0,6,0,12"/>
          <StackPanel Grid.Row="3">
            <UniformGrid Columns="4" Margin="0,0,-14,0">
              <Button x:Name="BtnGoHealth" Style="{StaticResource ActionCard}"><StackPanel><TextBlock Text="&#xE95E;" FontFamily="Segoe MDL2 Assets" FontSize="19" Foreground="{StaticResource Accent}"/><TextBlock Text="Health check" FontWeight="SemiBold" Margin="0,11,0,3"/><TextBlock Text="Verify the whole server" Foreground="{StaticResource Muted}" FontSize="12"/></StackPanel></Button>
              <Button x:Name="BtnGoSetup" Style="{StaticResource ActionCard}"><StackPanel><TextBlock Text="&#xE90F;" FontFamily="Segoe MDL2 Assets" FontSize="19" Foreground="{StaticResource Accent}"/><TextBlock Text="Set up / repair" FontWeight="SemiBold" Margin="0,11,0,3"/><TextBlock Text="Install or repair the server" Foreground="{StaticResource Muted}" FontSize="12"/></StackPanel></Button>
              <Button x:Name="BtnQuickPublish" Style="{StaticResource ActionCard}"><StackPanel><TextBlock Text="&#xE898;" FontFamily="Segoe MDL2 Assets" FontSize="19" Foreground="{StaticResource Accent}"/><TextBlock Text="Publish queues" FontWeight="SemiBold" Margin="0,11,0,3"/><TextBlock Text="Push the queue list to clients" Foreground="{StaticResource Muted}" FontSize="12"/></StackPanel></Button>
              <Button x:Name="BtnGoDeploy" Style="{StaticResource ActionCard}"><StackPanel><TextBlock Text="&#xE968;" FontFamily="Segoe MDL2 Assets" FontSize="19" Foreground="{StaticResource Accent}"/><TextBlock Text="Deploy to fleet" FontWeight="SemiBold" Margin="0,11,0,3"/><TextBlock Text="Push the client to workstations" Foreground="{StaticResource Muted}" FontSize="12"/></StackPanel></Button>
            </UniformGrid>
            <Border Style="{StaticResource CardBox}" Padding="18,15,18,16" Margin="0,18,0,0">
              <StackPanel>
                <DockPanel LastChildFill="False">
                  <TextBlock DockPanel.Dock="Left" Style="{StaticResource SectionLabel}" Text="ONE-LINE JOIN COMMAND" VerticalAlignment="Center"/>
                  <Button DockPanel.Dock="Right" x:Name="BtnCopyJoin" Style="{StaticResource Ghost}" Margin="0"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE8C8;" FontFamily="Segoe MDL2 Assets" FontSize="12" Margin="0,0,7,0" VerticalAlignment="Center"/><TextBlock Text="Copy" VerticalAlignment="Center"/></StackPanel></Button>
                </DockPanel>
                <TextBox x:Name="TxtJoinCmd" IsReadOnly="True" Background="#0B0D12" Foreground="#C7D0DC" FontFamily="Consolas" FontSize="11.5" BorderBrush="{StaticResource Border}" BorderThickness="1" Padding="10" Margin="0,11,0,0" TextWrapping="Wrap" Height="63" VerticalScrollBarVisibility="Auto" Text="Run Setup to generate the join command."/>
              </StackPanel>
            </Border>
          </StackPanel>
        </Grid>
      </ScrollViewer>

      <!-- Health -->
      <Grid x:Name="PanelHealth" Visibility="Collapsed">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <Grid Grid.Row="0" Margin="0,0,0,16">
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <StackPanel Grid.Column="0">
            <TextBlock Style="{StaticResource H1}" Text="Health check"/>
            <TextBlock Foreground="{StaticResource Muted}" FontSize="13" Text="Read-only. Checks every part of the server and says in plain words what's wrong."/>
          </StackPanel>
          <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
            <Button x:Name="BtnHealthRun" Style="{StaticResource Primary}"><StackPanel Orientation="Horizontal"><TextBlock Text="&#xE9D9;" FontFamily="Segoe MDL2 Assets" FontSize="13" Margin="0,0,7,0" VerticalAlignment="Center"/><TextBlock Text="Run check" VerticalAlignment="Center"/></StackPanel></Button>
            <Button x:Name="BtnHealthHtml" Style="{StaticResource Ghost}" Content="Save HTML report" Margin="0"/>
          </StackPanel>
        </Grid>
        <Border Grid.Row="1" x:Name="HealthOverall" CornerRadius="10" Padding="16,12,16,12" Margin="0,0,0,14" Visibility="Collapsed">
          <StackPanel Orientation="Horizontal">
            <TextBlock x:Name="HealthOverallIcon" FontFamily="Segoe MDL2 Assets" FontSize="17" Margin="0,0,11,0" VerticalAlignment="Center"/>
            <TextBlock x:Name="HealthOverallText" FontSize="14.5" FontWeight="SemiBold" VerticalAlignment="Center"/>
          </StackPanel>
        </Border>
        <TextBlock Grid.Row="2" x:Name="HealthHint" Foreground="{StaticResource Muted}" FontSize="13" Text="Click Run check to inspect this server." Margin="2,4,0,0"/>
        <Border Grid.Row="3" Style="{StaticResource CardBox}" Margin="0,8,0,0">
          <ScrollViewer VerticalScrollBarVisibility="Auto">
            <StackPanel x:Name="HealthRows" Margin="2"/>
          </ScrollViewer>
        </Border>
      </Grid>

      <!-- Setup -->
      <Grid x:Name="PanelSetup" Visibility="Collapsed">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <StackPanel Grid.Row="0">
          <TextBlock Style="{StaticResource H1}" Text="Setup"/>
          <TextBlock Style="{StaticResource Sub}" Text="Install or repair the server from the current settings. Preview first if you want to see every change before it happens."/>
        </StackPanel>
        <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,14">
          <Button x:Name="BtnPreview" Style="{StaticResource Ghost}" Content="Preview (dry run)"/>
          <Button x:Name="BtnInstall" Style="{StaticResource Primary}" Content="Install / repair"/>
          <Button x:Name="BtnRotate" Style="{StaticResource Ghost}" Content="Rotate share password"/>
          <Button x:Name="BtnUninstall" Style="{StaticResource Danger}" Content="Uninstall server"/>
        </StackPanel>
        <TextBox Grid.Row="2" x:Name="SetupLog" Style="{StaticResource Log}"/>
      </Grid>

      <!-- Queues -->
      <Grid x:Name="PanelQueues" Visibility="Collapsed">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="150"/></Grid.RowDefinitions>
        <StackPanel Grid.Row="0">
          <TextBlock Style="{StaticResource H1}" Text="Queues"/>
          <TextBlock Style="{StaticResource Sub}" Text="Printers on this machine. Share the ones clients should get, then publish so they pick it up."/>
        </StackPanel>
        <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,10">
          <Button x:Name="BtnQueueRefresh" Style="{StaticResource Ghost}" Content="Refresh"/>
          <Button x:Name="BtnShareSel" Style="{StaticResource Primary}" Content="Share selected"/>
          <Button x:Name="BtnUnshareSel" Style="{StaticResource Ghost}" Content="Unshare selected"/>
          <Button x:Name="BtnPublishNow" Style="{StaticResource Primary}" Content="Publish now"/>
        </StackPanel>
        <DataGrid Grid.Row="2" x:Name="GridQueues"/>
        <TextBox Grid.Row="3" x:Name="QueueLog" Style="{StaticResource Log}" Margin="0,12,0,0"/>
      </Grid>

      <!-- Deploy -->
      <Grid x:Name="PanelDeploy" Visibility="Collapsed">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <StackPanel Grid.Row="0">
          <TextBlock Style="{StaticResource H1}" Text="Deploy to workstations"/>
          <TextBlock Style="{StaticResource Sub}" Text="Push the client join to machines you administer, using a local admin credential valid on them. Only deploy to machines you are authorized to manage."/>
        </StackPanel>
        <Grid Grid.Row="1">
          <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="360"/></Grid.ColumnDefinitions>
          <StackPanel Grid.Column="0" Margin="0,0,18,0">
            <TextBlock Style="{StaticResource FieldLabel}" Text="Discover a /24 (e.g. 10.0.0.0/24)"/>
            <Grid>
              <Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="200"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
              <TextBox x:Name="TxtSubnet" Grid.Column="0" Style="{StaticResource Field}"/>
              <Button x:Name="BtnDiscover" Grid.Column="1" Style="{StaticResource Ghost}" Content="Discover" Margin="10,0,0,0"/>
            </Grid>
            <TextBlock Style="{StaticResource FieldLabel}" Text="Targets (one host or IP per line - Discover fills this in)"/>
            <TextBox x:Name="TxtTargets" Style="{StaticResource Field}" Height="120" AcceptsReturn="True" TextWrapping="NoWrap" VerticalContentAlignment="Top" VerticalScrollBarVisibility="Auto"/>
          </StackPanel>
          <StackPanel Grid.Column="1">
            <TextBlock Style="{StaticResource FieldLabel}" Text="Local admin username (on the targets)"/>
            <TextBox x:Name="TxtUser" Style="{StaticResource Field}"/>
            <TextBlock Style="{StaticResource FieldLabel}" Text="Password"/>
            <PasswordBox x:Name="PwdPass" Height="32" Background="#12151D" Foreground="#E7E9EE" BorderBrush="#2A2F3C" BorderThickness="1" Padding="8,6,8,6"/>
            <TextBlock Style="{StaticResource FieldLabel}" Text="Method"/>
            <ComboBox x:Name="CmbMethod"/>
            <Button x:Name="BtnDeploy" Style="{StaticResource Primary}" Content="Deploy to targets" Margin="0,14,0,0" HorizontalAlignment="Left"/>
          </StackPanel>
        </Grid>
        <Grid Grid.Row="2" Margin="0,12,0,0">
          <Grid.RowDefinitions><RowDefinition Height="*"/><RowDefinition Height="0.7*" MaxHeight="128"/></Grid.RowDefinitions>
          <DataGrid Grid.Row="0" x:Name="GridDeploy"/>
          <TextBox Grid.Row="1" x:Name="DeployLog" Style="{StaticResource Log}" Margin="0,12,0,0"/>
        </Grid>
      </Grid>

      <!-- Drivers -->
      <Grid x:Name="PanelDrivers" Visibility="Collapsed">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="150"/></Grid.RowDefinitions>
        <StackPanel Grid.Row="0">
          <TextBlock Style="{StaticResource H1}" Text="Drivers"/>
          <TextBlock Style="{StaticResource Sub}" Text="Most drivers reach clients through Point and Print automatically. Export a package only for the ones that will not - unsigned or custom raster drivers."/>
        </StackPanel>
        <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="0,0,0,10">
          <Button x:Name="BtnDriverRefresh" Style="{StaticResource Ghost}" Content="Refresh"/>
          <Button x:Name="BtnExportInf" Style="{StaticResource Primary}" Content="Export selected (INF)"/>
          <Button x:Name="BtnExportRaw" Style="{StaticResource Ghost}" Content="Export selected (raw)"/>
        </StackPanel>
        <DataGrid Grid.Row="2" x:Name="GridDrivers"/>
        <TextBox Grid.Row="3" x:Name="DriverLog" Style="{StaticResource Log}" Margin="0,12,0,0"/>
      </Grid>

      <!-- Settings -->
      <ScrollViewer x:Name="PanelSettings" Visibility="Collapsed" VerticalScrollBarVisibility="Auto">
        <StackPanel>
          <TextBlock Style="{StaticResource H1}" Text="Settings"/>
          <TextBlock Style="{StaticResource Sub}" Text="These are the values in paperroute.config.json. Save writes the file; the installer and deploy read it."/>
          <Grid>
            <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="24"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
            <StackPanel Grid.Column="0">
              <TextBlock Style="{StaticResource FieldLabel}" Text="Server name (leave blank = this computer)"/>
              <TextBox x:Name="SetServerName" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Server IP (leave blank = auto-detect)"/>
              <TextBox x:Name="SetServerIp" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Share name"/>
              <TextBox x:Name="SetShareName" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Share account"/>
              <TextBox x:Name="SetShareUser" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Share password (low-value by design; blank = generate on install)"/>
              <Grid>
                <Grid.ColumnDefinitions><ColumnDefinition Width="*" MaxWidth="270"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
                <TextBox x:Name="SetSharePassword" Grid.Column="0" Style="{StaticResource Field}"/>
                <Button x:Name="BtnGenPass" Grid.Column="1" Style="{StaticResource Ghost}" Content="Generate" Margin="10,0,0,0"/>
              </Grid>
            </StackPanel>
            <StackPanel Grid.Column="2">
              <TextBlock Style="{StaticResource FieldLabel}" Text="Staging path (backs the share)"/>
              <TextBox x:Name="SetStagingPath" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Reconcile interval (hours)"/>
              <TextBox x:Name="SetReconcileHours" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Publish interval (minutes)"/>
              <TextBox x:Name="SetPublishMinutes" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Retired servers (comma separated)"/>
              <TextBox x:Name="SetRetired" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Default printer: prefer pattern (regex, blank = off)"/>
              <TextBox x:Name="SetPreferPattern" Style="{StaticResource Field}"/>
              <TextBlock Style="{StaticResource FieldLabel}" Text="Default printer: avoid pattern (regex)"/>
              <TextBox x:Name="SetAvoidPattern" Style="{StaticResource Field}"/>
            </StackPanel>
          </Grid>
          <StackPanel Orientation="Horizontal" Margin="0,20,0,0">
            <Button x:Name="BtnSaveConfig" Style="{StaticResource Primary}" Content="Save settings"/>
            <Button x:Name="BtnReloadConfig" Style="{StaticResource Ghost}" Content="Reload from file"/>
            <TextBlock x:Name="SettingsStatus" VerticalAlignment="Center" Margin="8,0,0,0" Foreground="{StaticResource Muted}"/>
          </StackPanel>
        </StackPanel>
      </ScrollViewer>

      <!-- About -->
      <StackPanel x:Name="PanelAbout" Visibility="Collapsed">
        <TextBlock Style="{StaticResource H1}" Text="About PaperRoute"/>
        <TextBlock Style="{StaticResource Sub}" Text="A print server for Windows networks that never got a domain."/>
        <Border Background="{StaticResource Card}" CornerRadius="10" Padding="18" Margin="0,0,0,14">
          <StackPanel>
            <TextBlock x:Name="AboutVersion" FontSize="15" FontWeight="SemiBold" Text="Version 1.1.0"/>
            <TextBlock Foreground="{StaticResource Muted}" Margin="0,6,0,0" Text="One script sets up the server, one command joins each workstation, and a background task keeps every machine's printers matching the server. This console drives the same scripts you can run by hand."/>
            <StackPanel Orientation="Horizontal" Margin="0,16,0,0">
              <Button x:Name="BtnOpenGitHub" Style="{StaticResource Primary}" Content="Open on GitHub"/>
              <Button x:Name="BtnOpenDeployDocs" Style="{StaticResource Ghost}" Content="Deployment guide"/>
              <Button x:Name="BtnOpenFolder" Style="{StaticResource Ghost}" Content="Open install folder"/>
            </StackPanel>
          </StackPanel>
        </Border>
        <Border Background="{StaticResource Card}" CornerRadius="10" Padding="18" Margin="0,0,0,14">
          <StackPanel>
            <TextBlock FontSize="14" FontWeight="SemiBold" Text="Updates and install"/>
            <TextBlock x:Name="UpdateStatus" Foreground="{StaticResource Muted}" Margin="0,6,0,0" Text="Checking for updates..."/>
            <StackPanel Orientation="Horizontal" Margin="0,14,0,0">
              <Button x:Name="BtnCheckUpdate" Style="{StaticResource Ghost}" Content="Check for updates"/>
              <Button x:Name="BtnUpdateNow" Style="{StaticResource Primary}" Content="Update now" Visibility="Collapsed"/>
              <Button x:Name="BtnInstallPC" Style="{StaticResource Ghost}" Content="Install to this PC"/>
            </StackPanel>
          </StackPanel>
        </Border>
        <TextBlock Foreground="{StaticResource Muted}" FontSize="12" Text="MIT licensed. Apart from the Deploy tab (which contacts the workstations you point it at), the only network calls the console makes are to your own print server and, for update checks, to GitHub."/>
      </StackPanel>

    </Grid>
  </Grid>
</Window>
'@

# =============================================================================
#  Load window + wire up
# =============================================================================
$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
$win = [Windows.Markup.XamlReader]::Load($reader)

function C($name) { return $win.FindName($name) }

# Panels + nav map
$panels = @{
    Dashboard = C 'PanelDashboard'; Health = C 'PanelHealth'; Setup = C 'PanelSetup'; Queues = C 'PanelQueues'
    Deploy = C 'PanelDeploy'; Drivers = C 'PanelDrivers'; Settings = C 'PanelSettings'; About = C 'PanelAbout'
}
$navButtons = @{
    Dashboard = C 'NavDashboard'; Health = C 'NavHealth'; Setup = C 'NavSetup'; Queues = C 'NavQueues'
    Deploy = C 'NavDeploy'; Drivers = C 'NavDrivers'; Settings = C 'NavSettings'; About = C 'NavAbout'
}

function Show-PRPanel {
    param([string]$Name)
    foreach ($k in $panels.Keys) {
        $panels[$k].Visibility = if ($k -eq $Name) { 'Visible' } else { 'Collapsed' }
        $navButtons[$k].Tag = if ($k -eq $Name) { 'active' } else { '' }
    }
    if ($Name -eq 'Queues') { Update-PRQueueGrid }
    if ($Name -eq 'Drivers') { Update-PRDriverGrid }
    if ($Name -eq 'Dashboard') { Update-PRDashboard; Update-PRJoinCommand }
}

function Update-PRJoinCommand {
    $cfg = Read-PRConfig
    $staging = [string](Get-PRConfigValue $cfg 'stagingPath' 'C:\PaperRoute')
    $jf = Join-Path $staging 'JOIN-COMMAND.txt'
    if (Test-Path $jf) {
        try { (C 'TxtJoinCmd').Text = (Get-Content $jf -Raw).Trim() } catch { }
    } else {
        (C 'TxtJoinCmd').Text = 'Run Setup to generate the join command. It is saved to JOIN-COMMAND.txt in the package share, ready to paste on a workstation or push through your RMM.'
    }
}

foreach ($k in $navButtons.Keys) {
    $target = $k
    $navButtons[$k].Add_Click([System.Windows.RoutedEventHandler]{ Show-PRPanel $target }.GetNewClosure())
}

(C 'VersionText').Text = "v$($script:PRVersion)"
(C 'AboutVersion').Text = "Version $($script:PRVersion)"

# ------------------------------------------------------------ status/tiles ----
# Status probing (Get-SmbShare/Get-Printer/Get-NetFirewallRule/...) can take
# several seconds on the first call while their modules autoload, so it runs
# in a background runspace and the tiles fill in when it returns. The UI never
# blocks on it, which is what keeps opening and navigating instant.
$script:PRStatusBody = {
    $s = @{
        ServerName = $Bag.ServerName; ServerIp = $Bag.ServerIp
        ShareOk = $false; ShareText = 'not shared'
        AccountOk = $false; AccountText = 'missing'
        FirewallOk = $false; FirewallText = 'not enabled'
        TaskOk = $false; TaskText = 'not registered'
        QueueCount = 0; PublishedText = 'never'
    }
    try { $sh = Get-SmbShare -Name $Bag.ShareName -ErrorAction SilentlyContinue; if ($sh) { $s.ShareOk = $true; $s.ShareText = "\\$($Bag.ServerName)\$($Bag.ShareName)" } } catch { }
    try { if (Get-LocalUser -Name $Bag.ShareUser -ErrorAction SilentlyContinue) { $s.AccountOk = $true; $s.AccountText = $Bag.ShareUser } } catch { }
    try { $fps = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28502' -ErrorAction SilentlyContinue | Where-Object { $_.Enabled -eq $true -and $_.Profile.ToString() -match 'Domain|Private' }); if ($fps.Count -gt 0) { $s.FirewallOk = $true; $s.FirewallText = "$($fps.Count) rules on" } } catch { }
    try { if (Get-ScheduledTask -TaskName 'PaperRoute Publish Queues' -ErrorAction SilentlyContinue) { $s.TaskOk = $true; $s.TaskText = 'registered' } } catch { }
    try { $s.QueueCount = @(Get-Printer -ErrorAction SilentlyContinue | Where-Object { $_.Shared -and $_.ShareName }).Count } catch { }
    try { $qj = Join-Path $Bag.StagingPath 'queues.json'; if (Test-Path $qj) { $m = Get-Content $qj -Raw | ConvertFrom-Json; if ($m.generated) { $s.PublishedText = $m.generated } } } catch { }
    $Bag.Result = $s
}

function Set-PRStatusTiles {
    param($s)
    (C 'ValServer').Text = $s.ServerName
    (C 'ValServerIp').Text = $s.ServerIp
    (C 'ValShare').Text = $s.ShareText
    (C 'ValAccount').Text = $s.AccountText
    (C 'ValFirewall').Text = $s.FirewallText
    (C 'ValTask').Text = $s.TaskText
    (C 'ValQueues').Text = [string]$s.QueueCount
    (C 'ValPublished').Text = "published: $($s.PublishedText)"
    $good = $win.FindResource('Good'); $bad = $win.FindResource('Bad')
    (C 'DotShare').Fill = if ($s.ShareOk) { $good } else { $bad }
    (C 'DotAccount').Fill = if ($s.AccountOk) { $good } else { $bad }
    (C 'DotFirewall').Fill = if ($s.FirewallOk) { $good } else { $bad }
    (C 'DotTask').Fill = if ($s.TaskOk) { $good } else { $bad }
    $allOk = $s.ShareOk -and $s.AccountOk -and $s.FirewallOk -and $s.TaskOk
    if ($allOk) {
        (C 'HeaderStatusText').Text = 'All systems go'
        (C 'HeaderStatusDot').Fill = $good
        (C 'HeaderStatusPill').Background = (New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#12261C')))
        (C 'HeaderStatusText').Foreground = $good
    } else {
        (C 'HeaderStatusText').Text = 'Needs setup'
        (C 'HeaderStatusDot').Fill = $win.FindResource('Warn')
        (C 'HeaderStatusPill').Background = (New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#2E2413')))
        (C 'HeaderStatusText').Foreground = $win.FindResource('Warn')
    }
}

$script:PRStatusBag = $null
$script:PRStatusTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PRStatusTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:PRStatusTimer.Add_Tick({
    if (-not $script:PRStatusBag) { $script:PRStatusTimer.Stop(); return }
    if ($script:PRStatusBag.Handle.IsCompleted) {
        try { $script:PRStatusBag.PS.EndInvoke($script:PRStatusBag.Handle) } catch { }
        $s = $script:PRStatusBag.Result
        try { $script:PRStatusBag.PS.Dispose() } catch { }
        try { $script:PRStatusBag.RS.Close(); $script:PRStatusBag.RS.Dispose() } catch { }
        $script:PRStatusTimer.Stop()
        $script:PRStatusBag = $null
        if ($s) { Set-PRStatusTiles $s }
    }
})

function Update-PRDashboard {
    if ($script:PRStatusBag) { return }  # a refresh is already in flight
    (C 'HeaderStatusText').Text = 'checking...'
    (C 'HeaderStatusText').Foreground = $win.FindResource('Muted')
    (C 'HeaderStatusDot').Fill = $win.FindResource('Muted')
    $cfg = Read-PRConfig
    $bag = [hashtable]::Synchronized(@{})
    $bag.ShareName = [string](Get-PRConfigValue $cfg 'shareName' 'PaperRoute')
    $bag.ShareUser = [string](Get-PRConfigValue $cfg 'shareUser' 'paperroute')
    $bag.ServerName = [string](Get-PRConfigValue $cfg 'serverName' $env:COMPUTERNAME)
    $bag.ServerIp = [string](Get-PRConfigValue $cfg 'serverIp' '')
    $bag.StagingPath = [string](Get-PRConfigValue $cfg 'stagingPath' 'C:\PaperRoute')
    $bag.Result = $null
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'MTA'; $rs.Open()
    $rs.SessionStateProxy.SetVariable('Bag', $bag)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($script:PRStatusBody)
    $bag.PS = $ps; $bag.RS = $rs; $bag.Handle = $ps.BeginInvoke()
    $script:PRStatusBag = $bag
    $script:PRStatusTimer.Start()
}

# ---------------------------------------------------------- health (rows) -----
# The health check is read-only, so it runs in process (dot-sourcing the same
# Test-PaperRoute.ps1 the CLI uses) in a background runspace, and renders as
# coloured status rows instead of a raw log dump.
$script:PRHealthBody = {
    . $Bag.HealthScript
    $cfg = $null
    if ($Bag.ConfigPath -and (Test-Path $Bag.ConfigPath)) { try { $cfg = Get-Content $Bag.ConfigPath -Raw | ConvertFrom-Json } catch { $cfg = $null } }
    $results = @(Invoke-PRHealthChecks -Config $cfg)
    $Bag.Results = $results
    $Bag.Overall = Get-PROverallStatus -Results $results
    $Bag.HtmlWritten = $false
    if ($Bag.HtmlPath) {
        try {
            Add-Type -AssemblyName System.Web
            $html = ConvertTo-PRHealthHtml -Results $results -Server $env:COMPUTERNAME -Generated (Get-Date -Format s) -Overall $Bag.Overall
            Set-Content -Path $Bag.HtmlPath -Value $html -Encoding UTF8
            $Bag.HtmlWritten = $true
        } catch { $Bag.HtmlWritten = $false }
    }
}

function New-PRHealthRow {
    param($r)
    $spec = switch ($r.Status) {
        'Pass' { @('OK', $win.FindResource('Good'), '#12261C') }
        'Warn' { @('WARN', $win.FindResource('Warn'), '#2E2413') }
        default { @('FAIL', $win.FindResource('Bad'), '#2E1618') }
    }
    $row = New-Object System.Windows.Controls.Border
    $row.Padding = New-Object System.Windows.Thickness(4, 11, 8, 11)
    $row.BorderThickness = New-Object System.Windows.Thickness(0, 0, 0, 1)
    $row.BorderBrush = $win.FindResource('Border')
    $grid = New-Object System.Windows.Controls.Grid
    $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = New-Object System.Windows.GridLength(64)
    $c1 = New-Object System.Windows.Controls.ColumnDefinition
    $grid.ColumnDefinitions.Add($c0); $grid.ColumnDefinitions.Add($c1)
    $pill = New-Object System.Windows.Controls.Border
    $pill.CornerRadius = New-Object System.Windows.CornerRadius(6)
    $pill.Background = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString($spec[2]))
    $pill.Width = 50; $pill.Padding = New-Object System.Windows.Thickness(0, 3, 0, 3)
    $pill.HorizontalAlignment = 'Left'; $pill.VerticalAlignment = 'Top'; $pill.Margin = New-Object System.Windows.Thickness(0, 1, 0, 0)
    $pt = New-Object System.Windows.Controls.TextBlock
    $pt.Text = $spec[0]; $pt.Foreground = $spec[1]; $pt.FontSize = 10.5; $pt.FontWeight = 'SemiBold'; $pt.TextAlignment = 'Center'
    $pill.Child = $pt
    [System.Windows.Controls.Grid]::SetColumn($pill, 0); [void]$grid.Children.Add($pill)
    $sp = New-Object System.Windows.Controls.StackPanel
    $nm = New-Object System.Windows.Controls.TextBlock
    $nm.Text = [string]$r.Name; $nm.FontSize = 13.5; $nm.FontWeight = 'SemiBold'; $nm.Foreground = $win.FindResource('Text')
    $dt = New-Object System.Windows.Controls.TextBlock
    $dt.Text = [string]$r.Detail; $dt.Foreground = $win.FindResource('Muted'); $dt.FontSize = 12.5; $dt.TextWrapping = 'Wrap'; $dt.Margin = New-Object System.Windows.Thickness(0, 2, 0, 0)
    [void]$sp.Children.Add($nm); [void]$sp.Children.Add($dt)
    [System.Windows.Controls.Grid]::SetColumn($sp, 1); [void]$grid.Children.Add($sp)
    $row.Child = $grid
    return $row
}

function Set-PRHealthResults {
    param($results, $overall)
    $host2 = C 'HealthRows'; $host2.Children.Clear()
    foreach ($r in $results) { [void]$host2.Children.Add((New-PRHealthRow $r)) }
    (C 'HealthHint').Visibility = 'Collapsed'
    $ob = C 'HealthOverall'; $ob.Visibility = 'Visible'
    $oi = C 'HealthOverallIcon'; $ot = C 'HealthOverallText'
    switch ($overall) {
        'Pass' { $ob.Background = (New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#12261C'))); $oi.Text = [char]0xE930; $oi.Foreground = $win.FindResource('Good'); $ot.Text = 'Everything looks good'; $ot.Foreground = $win.FindResource('Good') }
        'Warn' { $ob.Background = (New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#2E2413'))); $oi.Text = [char]0xE7BA; $oi.Foreground = $win.FindResource('Warn'); $ot.Text = 'Some warnings - review below'; $ot.Foreground = $win.FindResource('Warn') }
        default { $ob.Background = (New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#2E1618'))); $oi.Text = [char]0xEA39; $oi.Foreground = $win.FindResource('Bad'); $ot.Text = 'Problems found - see below'; $ot.Foreground = $win.FindResource('Bad') }
    }
}

$script:PRHealthBag = $null
$script:PRHealthTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PRHealthTimer.Interval = [TimeSpan]::FromMilliseconds(200)
$script:PRHealthTimer.Add_Tick({
    if (-not $script:PRHealthBag) { $script:PRHealthTimer.Stop(); return }
    if ($script:PRHealthBag.Handle.IsCompleted) {
        try { $script:PRHealthBag.PS.EndInvoke($script:PRHealthBag.Handle) } catch { }
        $results = $script:PRHealthBag.Results; $overall = $script:PRHealthBag.Overall
        $htmlPath = $script:PRHealthBag.HtmlPath; $htmlWritten = $script:PRHealthBag.HtmlWritten
        try { $script:PRHealthBag.PS.Dispose() } catch { }
        try { $script:PRHealthBag.RS.Close(); $script:PRHealthBag.RS.Dispose() } catch { }
        $script:PRHealthTimer.Stop()
        $script:PRHealthBag = $null
        (C 'BtnHealthRun').IsEnabled = $true; (C 'BtnHealthHtml').IsEnabled = $true
        if ($results) { Set-PRHealthResults $results $overall }
        else { (C 'HealthHint').Text = 'Health check did not return.'; (C 'HealthHint').Visibility = 'Visible' }
        if ($htmlPath -and $htmlWritten) { Start-Process $htmlPath }
    }
})

function Start-PRHealthCheck {
    param([string]$HtmlPath)
    if ($script:PRHealthBag) { return }
    (C 'HealthHint').Text = 'Running health check...'; (C 'HealthHint').Visibility = 'Visible'
    (C 'HealthRows').Children.Clear()
    (C 'HealthOverall').Visibility = 'Collapsed'
    (C 'BtnHealthRun').IsEnabled = $false; (C 'BtnHealthHtml').IsEnabled = $false
    $cfgPath = ''
    foreach ($cand in @($script:PRConfigPath, $script:PRLegacyConfigPath)) { if (Test-Path $cand) { $cfgPath = $cand; break } }
    $bag = [hashtable]::Synchronized(@{})
    $bag.HealthScript = Join-Path $script:PRServerDir 'Test-PaperRoute.ps1'
    $bag.ConfigPath = $cfgPath
    $bag.HtmlPath = $HtmlPath
    $bag.Results = $null; $bag.Overall = 'Pass'; $bag.HtmlWritten = $false
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'MTA'; $rs.Open()
    $rs.SessionStateProxy.SetVariable('Bag', $bag)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($script:PRHealthBody)
    $bag.PS = $ps; $bag.RS = $rs; $bag.Handle = $ps.BeginInvoke()
    $script:PRHealthBag = $bag
    $script:PRHealthTimer.Start()
}

function Update-PRQueueGrid {
    $dt = New-Object System.Data.DataTable
    [void]$dt.Columns.Add('Name'); [void]$dt.Columns.Add('Shared'); [void]$dt.Columns.Add('ShareName'); [void]$dt.Columns.Add('Driver')
    foreach ($p in Get-PRSharedPrinters) {
        $row = $dt.NewRow(); $row.Name = $p.Name; $row.Shared = if ($p.Shared) { 'yes' } else { '' }; $row.ShareName = $p.ShareName; $row.Driver = $p.Driver; $dt.Rows.Add($row)
    }
    (C 'GridQueues').ItemsSource = $dt.DefaultView
}

function Update-PRDriverGrid {
    $dt = New-Object System.Data.DataTable
    [void]$dt.Columns.Add('Name'); [void]$dt.Columns.Add('Version'); [void]$dt.Columns.Add('Environment')
    foreach ($d in Get-PRDrivers) {
        $row = $dt.NewRow(); $row.Name = $d.Name; $row.Version = $d.Version; $row.Environment = $d.Environment; $dt.Rows.Add($row)
    }
    (C 'GridDrivers').ItemsSource = $dt.DefaultView
}

# ------------------------------------------------------------ settings form ---
function Update-PRSettingsForm {
    $cfg = Read-PRConfig
    (C 'SetServerName').Text = [string](Get-PRConfigValue $cfg 'serverName' '')
    (C 'SetServerIp').Text = [string](Get-PRConfigValue $cfg 'serverIp' '')
    (C 'SetShareName').Text = [string](Get-PRConfigValue $cfg 'shareName' 'PaperRoute')
    (C 'SetShareUser').Text = [string](Get-PRConfigValue $cfg 'shareUser' 'paperroute')
    (C 'SetSharePassword').Text = [string](Get-PRConfigValue $cfg 'sharePassword' '')
    (C 'SetStagingPath').Text = [string](Get-PRConfigValue $cfg 'stagingPath' 'C:\PaperRoute')
    (C 'SetReconcileHours').Text = [string](Get-PRConfigValue $cfg 'reconcileEveryHours' 10)
    (C 'SetPublishMinutes').Text = [string](Get-PRConfigValue $cfg 'publishEveryMinutes' 30)
    $retired = @(Get-PRConfigValue $cfg 'retiredServers' @() | Where-Object { $_ })
    (C 'SetRetired').Text = ($retired -join ', ')
    $dp = Get-PRConfigValue $cfg 'defaultPrinter' $null
    (C 'SetPreferPattern').Text = [string](Get-PRConfigValue $dp 'preferPattern' '')
    (C 'SetAvoidPattern').Text = [string](Get-PRConfigValue $dp 'avoidPattern' 'Microsoft Print to PDF|XPS|OneNote|Fax')
}

# ------------------------------------------------------------- work runner ----
$script:PRBag = $null
$script:PRLastBag = $null
$script:PRActiveLog = $null
$script:PRAfterWork = $null

$script:PRTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PRTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$script:PRTimer.Add_Tick({
    if (-not $script:PRBag) { return }
    $line = ''
    while ($script:PRBag.Lines.TryDequeue([ref]$line)) {
        if ($script:PRActiveLog) {
            $script:PRActiveLog.AppendText($line + "`r`n")
            $script:PRActiveLog.ScrollToEnd()
        }
    }
    $item = $null
    while ($script:PRBag.Progress.TryDequeue([ref]$item)) {
        Add-PRDeployRow $item
    }
    if (-not $script:PRBag.Running -and ($script:PRBag.Handle -and $script:PRBag.Handle.IsCompleted)) {
        # Drain anything left, then finalize.
        while ($script:PRBag.Lines.TryDequeue([ref]$line)) { if ($script:PRActiveLog) { $script:PRActiveLog.AppendText($line + "`r`n") } }
        while ($script:PRBag.Progress.TryDequeue([ref]$item)) { Add-PRDeployRow $item }
        try { $script:PRBag.PS.EndInvoke($script:PRBag.Handle) } catch { }
        try { $script:PRBag.PS.Dispose() } catch { }
        try { $script:PRBag.RS.Close(); $script:PRBag.RS.Dispose() } catch { }
        $script:PRTimer.Stop()
        Set-PRBusy $false
        $after = $script:PRAfterWork
        $script:PRLastBag = $script:PRBag
        $script:PRBag = $null; $script:PRAfterWork = $null
        if ($after) { try { & $after } catch { if ($script:PRActiveLog) { $script:PRActiveLog.AppendText("after-hook error: $($_.Exception.Message)`r`n") } } }
    }
})

$script:PRBusyButtons = @('BtnPreview','BtnInstall','BtnRotate','BtnUninstall','BtnPublishNow','BtnShareSel','BtnUnshareSel','BtnQuickPublish','BtnExportInf','BtnExportRaw','BtnDeploy','BtnDiscover')
function Set-PRBusy {
    param([bool]$Busy)
    foreach ($b in $script:PRBusyButtons) { $ctl = C $b; if ($ctl) { $ctl.IsEnabled = -not $Busy } }
}

function Start-PRScript {
    <#
    Runs a server\*.ps1 via a child powershell, streaming output into $Log.
    #>
    param([string]$ScriptName, [string[]]$Arguments, $Log, [scriptblock]$After)
    if ($script:PRBag) { return }  # one op at a time
    $scriptPath = Join-Path $script:PRServerDir $ScriptName
    if (-not (Test-Path $scriptPath)) {
        $Log.AppendText("ERROR: cannot find $scriptPath`r`n"); return
    }
    $Log.Clear()
    $Log.AppendText("> $ScriptName $($Arguments -join ' ')`r`n`r`n")
    $script:PRActiveLog = $Log
    $script:PRAfterWork = $After
    $bag = New-PRBag
    $bag.Script = $scriptPath
    $bag.ScriptArgs = $Arguments
    $script:PRBag = $bag
    Set-PRBusy $true
    Start-PRWork -Bag $bag -Work $script:PRRunScriptBody
    $script:PRTimer.Start()
}

# ----------------------------------------------------------------- deploy -----
$script:PRDeployTable = $null
function Reset-PRDeployGrid {
    $script:PRDeployTable = New-Object System.Data.DataTable
    [void]$script:PRDeployTable.Columns.Add('ComputerName')
    [void]$script:PRDeployTable.Columns.Add('Status')
    [void]$script:PRDeployTable.Columns.Add('Method')
    [void]$script:PRDeployTable.Columns.Add('Detail')
    (C 'GridDeploy').ItemsSource = $script:PRDeployTable.DefaultView
}
function Add-PRDeployRow {
    param($item)
    if (-not $script:PRDeployTable) { Reset-PRDeployGrid }
    # Update an existing row for this host if present, else add.
    $existing = $null
    foreach ($r in $script:PRDeployTable.Rows) { if ($r.ComputerName -eq $item.ComputerName) { $existing = $r; break } }
    if (-not $existing) { $existing = $script:PRDeployTable.NewRow(); $existing.ComputerName = [string]$item.ComputerName; $script:PRDeployTable.Rows.Add($existing) }
    $existing.Status = [string]$item.Status
    if ($item.PSObject.Properties['Method']) { $existing.Method = [string]$item.Method }
    if ($item.PSObject.Properties['Detail']) { $existing.Detail = [string]$item.Detail }
    try { (C 'GridDeploy').Items.Refresh() } catch { }
}

$script:PRDeployBody = {
    try {
        . $Bag.DeployScript
        $sec = ConvertTo-SecureString $Bag.Pass -AsPlainText -Force
        $cred = New-Object System.Management.Automation.PSCredential($Bag.User, $sec)
        $Bag.Pass = $null
        $join = Resolve-PRJoinCommand -StagingPath $Bag.StagingPath -Config $null
        $Bag.Lines.Enqueue("Deploying to $($Bag.Targets.Count) target(s) via '$($Bag.Method)'...")
        $prog = { param($r) $Bag.Progress.Enqueue($r) }
        $results = Invoke-PRDeploy -ComputerName $Bag.Targets -Credential $cred -JoinCommand $join -Method $Bag.Method -TimeoutSec 180 -OnProgress $prog
        $ok = @($results | Where-Object { $_.Status -eq 'Deployed' }).Count
        $Bag.Lines.Enqueue("Done. $ok of $($Bag.Targets.Count) deployed.")
    } catch {
        $Bag.Lines.Enqueue("ERROR: $($_.Exception.Message)")
    } finally {
        $Bag.Running = $false
    }
}

$script:PRDiscoverBody = {
    try {
        . $Bag.DeployScript
        $Bag.Lines.Enqueue("Scanning $($Bag.Subnet) ...")
        $exclude = @(@($Bag.ExcludeIp) + @(Get-PRLocalIPv4) | Where-Object { $_ } | Sort-Object -Unique)
        $found = Find-PRWorkstations -Subnet $Bag.Subnet -ExcludeIp $exclude
        $Bag.Lines.Enqueue("Found $($found.Count) reachable host(s).")
        foreach ($f in $found) { $Bag.Progress.Enqueue([pscustomobject]@{ ComputerName = $f.IPAddress; Status = 'discovered'; Method = ''; Detail = $f.Name }) }
        $Bag.FoundList = ($found | ForEach-Object { $_.IPAddress })
    } catch {
        $Bag.Lines.Enqueue("ERROR: $($_.Exception.Message)")
    } finally {
        $Bag.Running = $false
    }
}

# --------------------------------------------------------- update checking ----
$script:PRUpdateInfo = $null
$script:PRUpdateBag = $null
$script:PRUpdateTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:PRUpdateTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$script:PRUpdateTimer.Add_Tick({
    if (-not $script:PRUpdateBag) { $script:PRUpdateTimer.Stop(); return }
    if ($script:PRUpdateBag.Handle.IsCompleted) {
        try { $script:PRUpdateBag.PS.EndInvoke($script:PRUpdateBag.Handle) } catch { }
        $res = $script:PRUpdateBag.Result
        try { $script:PRUpdateBag.PS.Dispose() } catch { }
        try { $script:PRUpdateBag.RS.Close(); $script:PRUpdateBag.RS.Dispose() } catch { }
        $script:PRUpdateTimer.Stop()
        $script:PRUpdateBag = $null
        Show-PRUpdateResult $res
    }
})

function Show-PRUpdateResult {
    param($res)
    if (-not $res) { (C 'UpdateStatus').Text = 'Update check did not complete.'; return }
    if (-not $res.ok) { (C 'UpdateStatus').Text = "Update check failed: $($res.error)"; return }
    $latest = ConvertTo-PRVersion $res.tag
    $cur = [version]$script:PRVersion
    if ($latest -and $latest -gt $cur) {
        $script:PRUpdateInfo = [pscustomobject]@{ Version = $latest; Tag = $res.tag; ZipUrl = $res.zipurl; HtmlUrl = $res.html }
        (C 'UpdateStatus').Text = "Update available: v$cur to $($res.tag)."
        (C 'UpdateStatus').Foreground = $win.FindResource('Good')
        (C 'BtnUpdateNow').Visibility = 'Visible'
        (C 'UpdateBadge').Visibility = 'Visible'
        (C 'UpdateBadgeText').Text = "Update to $($res.tag)"
    } else {
        (C 'UpdateStatus').Text = "You are on the latest version (v$cur)."
        (C 'UpdateStatus').Foreground = $win.FindResource('Muted')
    }
}

function Start-PRUpdateCheck {
    if ($script:PRUpdateBag) { return }
    (C 'UpdateStatus').Text = 'Checking for updates...'
    (C 'UpdateStatus').Foreground = $win.FindResource('Muted')
    $bag = [hashtable]::Synchronized(@{})
    $bag.Repo = $script:PRRepo
    $bag.Result = $null
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('Bag', $bag)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        try {
            $uri = "https://api.github.com/repos/$($Bag.Repo)/releases/latest"
            $headers = @{ 'User-Agent' = 'PaperRoute-Console'; 'Accept' = 'application/vnd.github+json' }
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
            $rel = Invoke-RestMethod -Uri $uri -Headers $headers -TimeoutSec 20
            $zip = $rel.assets | Where-Object { $_.name -match '(?i)^PaperRoute.*\.zip$' } | Select-Object -First 1
            $zipUrl = $null; if ($zip) { $zipUrl = $zip.browser_download_url }
            $Bag.Result = [pscustomobject]@{ ok = $true; tag = $rel.tag_name; zipurl = $zipUrl; html = $rel.html_url }
        } catch {
            $Bag.Result = [pscustomobject]@{ ok = $false; error = $_.Exception.Message }
        }
    })
    $bag.PS = $ps
    $bag.RS = $rs
    $bag.Handle = $ps.BeginInvoke()
    $script:PRUpdateBag = $bag
    $script:PRUpdateTimer.Start()
}

# =============================================================================
#  Event wiring
# =============================================================================

# Dashboard
(C 'BtnRefresh').Add_Click({ Update-PRDashboard })
(C 'BtnGoSetup').Add_Click({ Show-PRPanel 'Setup' })
(C 'BtnGoHealth').Add_Click({ Show-PRPanel 'Health' })
(C 'BtnGoDeploy').Add_Click({ Show-PRPanel 'Deploy' })
(C 'BtnCopyJoin').Add_Click({
    try {
        [System.Windows.Clipboard]::SetText((C 'TxtJoinCmd').Text)
        (C 'BtnCopyJoin').IsEnabled = $false
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds(900)
        $t.Add_Tick({ (C 'BtnCopyJoin').IsEnabled = $true; $t.Stop() }.GetNewClosure())
        $t.Start()
    } catch { }
})
(C 'BtnQuickPublish').Add_Click({
    Show-PRPanel 'Setup'
    Start-PRScript -ScriptName 'Publish-Queues.ps1' -Arguments @() -Log (C 'SetupLog') -After { Update-PRDashboard }
})

# Health
(C 'BtnHealthRun').Add_Click({ Start-PRHealthCheck })
(C 'BtnHealthHtml').Add_Click({ Start-PRHealthCheck -HtmlPath (Join-Path $env:TEMP 'PaperRoute-health.html') })

# Setup
(C 'BtnPreview').Add_Click({ Start-PRScript -ScriptName 'Install-PaperRouteServer.ps1' -Arguments @('-DryRun') -Log (C 'SetupLog') })
(C 'BtnInstall').Add_Click({
    Start-PRScript -ScriptName 'Install-PaperRouteServer.ps1' -Arguments @() -Log (C 'SetupLog') -After { Update-PRDashboard }
})
(C 'BtnRotate').Add_Click({
    $r = [System.Windows.MessageBox]::Show('Rotate the share password? Every workstation must rerun the join command afterward (their access, printing included, uses the old password until then).','Rotate password','YesNo','Warning')
    if ($r -eq 'Yes') { Start-PRScript -ScriptName 'Install-PaperRouteServer.ps1' -Arguments @('-RotatePassword') -Log (C 'SetupLog') -After { Update-PRSettingsForm } }
})
(C 'BtnUninstall').Add_Click({
    $r = [System.Windows.MessageBox]::Show('Remove the PaperRoute server from this machine? This removes the publish task and the share. Printers and their shares are not touched. Workstations keep their tasks until you run client\uninstall.ps1 on each.','Uninstall server','YesNo','Warning')
    if ($r -eq 'Yes') { Start-PRScript -ScriptName 'Uninstall-PaperRouteServer.ps1' -Arguments @() -Log (C 'SetupLog') -After { Update-PRDashboard } }
})

# Queues
(C 'BtnQueueRefresh').Add_Click({ Update-PRQueueGrid })
(C 'BtnPublishNow').Add_Click({ Start-PRScript -ScriptName 'Publish-Queues.ps1' -Arguments @() -Log (C 'QueueLog') -After { Update-PRQueueGrid; Update-PRDashboard } })
function Get-PRSelectedPrinter {
    $grid = C 'GridQueues'
    if ($grid.SelectedItem) { return [string]$grid.SelectedItem['Name'] }
    return $null
}
(C 'BtnShareSel').Add_Click({
    $name = Get-PRSelectedPrinter
    if (-not $name) { (C 'QueueLog').AppendText("Select a printer first.`r`n"); return }
    try {
        $share = ($name -replace '[^A-Za-z0-9 ._-]', '').Trim()
        Set-Printer -Name $name -Shared $true -ShareName $share -ErrorAction Stop
        (C 'QueueLog').AppendText("Shared '$name' as '$share'. Publish to push it to clients.`r`n")
        Update-PRQueueGrid
    } catch { (C 'QueueLog').AppendText("ERROR: $($_.Exception.Message)`r`n") }
})
(C 'BtnUnshareSel').Add_Click({
    $name = Get-PRSelectedPrinter
    if (-not $name) { (C 'QueueLog').AppendText("Select a printer first.`r`n"); return }
    try {
        Set-Printer -Name $name -Shared $false -ErrorAction Stop
        (C 'QueueLog').AppendText("Unshared '$name'. Publish so clients drop it.`r`n")
        Update-PRQueueGrid
    } catch { (C 'QueueLog').AppendText("ERROR: $($_.Exception.Message)`r`n") }
})

# Drivers
(C 'BtnDriverRefresh').Add_Click({ Update-PRDriverGrid })
function Get-PRSelectedDriver {
    $grid = C 'GridDrivers'
    if ($grid.SelectedItem) { return [string]$grid.SelectedItem['Name'] }
    return $null
}
(C 'BtnExportInf').Add_Click({
    $name = Get-PRSelectedDriver
    if (-not $name) { (C 'DriverLog').AppendText("Select a driver first.`r`n"); return }
    Start-PRScript -ScriptName 'Export-DriverPackage.ps1' -Arguments @('-DriverName', $name) -Log (C 'DriverLog')
})
(C 'BtnExportRaw').Add_Click({
    $name = Get-PRSelectedDriver
    if (-not $name) { (C 'DriverLog').AppendText("Select a driver first.`r`n"); return }
    Start-PRScript -ScriptName 'Export-DriverPackage.ps1' -Arguments @('-DriverName', $name, '-Raw') -Log (C 'DriverLog')
})

# Settings
(C 'BtnGenPass').Add_Click({ (C 'SetSharePassword').Text = New-PRSharePassword })
(C 'BtnReloadConfig').Add_Click({ Update-PRSettingsForm; (C 'SettingsStatus').Text = 'Reloaded from file.' })
(C 'BtnSaveConfig').Add_Click({
    $vals = @{
        serverName = (C 'SetServerName').Text; serverIp = (C 'SetServerIp').Text
        shareName = (C 'SetShareName').Text; shareUser = (C 'SetShareUser').Text
        sharePassword = (C 'SetSharePassword').Text; stagingPath = (C 'SetStagingPath').Text
        reconcileEveryHours = (C 'SetReconcileHours').Text; publishEveryMinutes = (C 'SetPublishMinutes').Text
        retiredServers = (C 'SetRetired').Text; preferPattern = (C 'SetPreferPattern').Text; avoidPattern = (C 'SetAvoidPattern').Text
    }
    $err = Save-PRConfig -Values $vals
    if ($err) { (C 'SettingsStatus').Text = "Save failed: $err"; (C 'SettingsStatus').Foreground = $win.FindResource('Bad') }
    else { (C 'SettingsStatus').Text = "Saved to $($script:PRConfigPath)."; (C 'SettingsStatus').Foreground = $win.FindResource('Good'); Update-PRDashboard }
})

# Deploy
$cmb = C 'CmbMethod'
[void]$cmb.Items.Add('Auto'); [void]$cmb.Items.Add('WinRM'); [void]$cmb.Items.Add('WMI')
$cmb.SelectedIndex = 0
Reset-PRDeployGrid
(C 'BtnDiscover').Add_Click({
    if ($script:PRBag) { return }
    $subnet = (C 'TxtSubnet').Text.Trim()
    if (-not $subnet) { (C 'DeployLog').AppendText("Enter a subnet like 10.0.0.0/24 first.`r`n"); return }
    if (-not (Test-Path $script:PRDeployScript)) { (C 'DeployLog').AppendText("ERROR: Deploy-Workstations.ps1 not found.`r`n"); return }
    (C 'DeployLog').Clear()
    Reset-PRDeployGrid
    $script:PRActiveLog = C 'DeployLog'
    $cfg = Read-PRConfig
    $bag = New-PRBag
    $bag.DeployScript = $script:PRDeployScript
    $bag.Subnet = $subnet
    # Wrap the whole pipeline so this is always an array, never a scalar that
    # would string-concatenate with the local IPs in the discover runspace.
    $bag.ExcludeIp = @(@([string](Get-PRConfigValue $cfg 'serverIp' '')) | Where-Object { $_ })
    $bag.FoundList = @()
    $script:PRBag = $bag
    $script:PRAfterWork = {
        if ($script:PRLastBag -and $script:PRLastBag.FoundList) {
            $ips = @($script:PRLastBag.FoundList)
            if ($ips.Count -gt 0) { (C 'TxtTargets').Text = ($ips -join "`r`n") }
        }
    }
    Set-PRBusy $true
    Start-PRWork -Bag $bag -Work $script:PRDiscoverBody
    $script:PRTimer.Start()
})
(C 'BtnDeploy').Add_Click({
    if ($script:PRBag) { return }
    $raw = (C 'TxtTargets').Text
    $targets = @($raw -split '[\r\n,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($targets.Count -eq 0) { (C 'DeployLog').AppendText("Add at least one target (or Discover a subnet).`r`n"); return }
    $user = (C 'TxtUser').Text.Trim()
    $pass = (C 'PwdPass').Password
    if (-not $user -or -not $pass) { (C 'DeployLog').AppendText("Enter the local admin username and password for the targets.`r`n"); return }
    $confirm = [System.Windows.MessageBox]::Show("Deploy PaperRoute to $($targets.Count) machine(s)? Only proceed for machines you are authorized to administer.", 'Confirm deploy', 'YesNo', 'Question')
    if ($confirm -ne 'Yes') { return }
    (C 'DeployLog').Clear()
    Reset-PRDeployGrid
    $script:PRActiveLog = C 'DeployLog'
    $cfg = Read-PRConfig
    $bag = New-PRBag
    $bag.DeployScript = $script:PRDeployScript
    $bag.Targets = $targets
    $bag.User = $user
    $bag.Pass = $pass
    $bag.Method = $cmb.SelectedItem
    $bag.StagingPath = [string](Get-PRConfigValue $cfg 'stagingPath' 'C:\PaperRoute')
    $script:PRBag = $bag
    $script:PRAfterWork = { (C 'PwdPass').Clear() }
    Set-PRBusy $true
    Start-PRWork -Bag $bag -Work $script:PRDeployBody
    $script:PRTimer.Start()
})

# About
(C 'BtnOpenGitHub').Add_Click({ Start-Process 'https://github.com/TheAbider/PaperRoute' })
(C 'BtnOpenDeployDocs').Add_Click({ Start-Process 'https://github.com/TheAbider/PaperRoute/blob/main/docs/DEPLOYMENT.md' })
(C 'BtnOpenFolder').Add_Click({ Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $script:PRRoot) })
(C 'BtnCheckUpdate').Add_Click({ Start-PRUpdateCheck })
(C 'BtnInstallPC').Add_Click({
    try {
        $r = Install-PRToPC
        $msg = "Installed to:`n$($r.Path)"
        if ($r.ShortcutCreated) { $msg += "`n`nA Start Menu shortcut was created. Future updates land here." }
        else { $msg += "`n`n(Running from source, so no Start Menu shortcut was created. The packaged EXE adds one.)" }
        [System.Windows.MessageBox]::Show($msg, 'Install', 'OK', 'Information') | Out-Null
    } catch {
        [System.Windows.MessageBox]::Show("Install failed: $($_.Exception.Message)", 'Install', 'OK', 'Error') | Out-Null
    }
})
(C 'BtnUpdateNow').Add_Click({
    if (-not $script:PRUpdateInfo) { return }
    if (-not (Get-PRSelfExe)) {
        [System.Windows.MessageBox]::Show('Self-update runs from the packaged app (the EXE). For a source checkout, use git pull.', 'Update', 'OK', 'Information') | Out-Null
        return
    }
    $r = [System.Windows.MessageBox]::Show("Download and install $($script:PRUpdateInfo.Tag)? The app will close and reopen when done.", 'Update PaperRoute', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    (C 'UpdateStatus').Text = 'Downloading update...'
    # Flush the status to screen before the synchronous download blocks the UI.
    $win.Dispatcher.Invoke([action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
    $err = Invoke-PRSelfUpdate -Release $script:PRUpdateInfo
    if ($err) {
        (C 'UpdateStatus').Text = $err
        (C 'UpdateStatus').Foreground = $win.FindResource('Bad')
    } else {
        $win.Close()
    }
})
(C 'UpdateBadge').Add_MouseLeftButtonUp({ Show-PRPanel 'About' })

# Admin badge
if (-not (Test-PRAdmin)) {
    (C 'AdminBadge').Visibility = 'Visible'
    (C 'AdminBadgeText').Text = 'Not elevated - setup actions need admin'
}

# Initial load
Update-PRSettingsForm
Update-PRDashboard
Show-PRPanel 'Dashboard'
Start-PRUpdateCheck

[void]$win.ShowDialog()
