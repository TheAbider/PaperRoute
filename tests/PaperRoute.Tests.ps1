<#
Pester tests for PaperRoute's pure, dot-sourceable functions and for the
layout of the console's window. These do not touch the machine state; they
exercise parsing, validation, roll-up, and report generation. Run with:

  Install-Module Pester -MinimumVersion 5.0 -Scope CurrentUser -Force
  Invoke-Pester .\tests\PaperRoute.Tests.ps1
#>
#Requires -Version 5.1

BeforeAll {
    $repo = Split-Path -Parent $PSScriptRoot
    . (Join-Path $repo 'server\Deploy-Workstations.ps1')
    . (Join-Path $repo 'server\Test-PaperRoute.ps1')
    Add-Type -AssemblyName System.Web
}

Describe 'Deploy: subnet validation' {
    It 'rejects a non-/24 CIDR' {
        { Find-PRWorkstations -Subnet '10.0.0.0/16' } | Should -Throw
    }
    It 'rejects garbage' {
        { Find-PRWorkstations -Subnet 'not-a-subnet' } | Should -Throw
    }
}

Describe 'Deploy: Resolve-PRJoinCommand' {
    BeforeAll {
        $stage = Join-Path $TestDrive 'stage'
        New-Item $stage -ItemType Directory -Force | Out-Null
    }
    It 'reads the join command from JOIN-COMMAND.txt' {
        Set-Content (Join-Path $stage 'JOIN-COMMAND.txt') -Value 'JOIN-LINE-HERE' -Encoding UTF8
        (Resolve-PRJoinCommand -StagingPath $stage -Config $null) | Should -Be 'JOIN-LINE-HERE'
    }
    It 'throws when the join file is missing' {
        $empty = Join-Path $TestDrive 'empty'
        New-Item $empty -ItemType Directory -Force | Out-Null
        { Resolve-PRJoinCommand -StagingPath $empty -Config $null } | Should -Throw
    }
    It 'throws when the join file is empty' {
        $e2 = Join-Path $TestDrive 'e2'
        New-Item $e2 -ItemType Directory -Force | Out-Null
        Set-Content (Join-Path $e2 'JOIN-COMMAND.txt') -Value '   ' -Encoding UTF8
        { Resolve-PRJoinCommand -StagingPath $e2 -Config $null } | Should -Throw
    }
}

Describe 'Deploy: Get-PRDeployStatus' {
    It 'reports Deployed on the success sentinel' {
        Get-PRDeployStatus -Line 'PC-01 : PaperRoute client v1.1.0 ready. reconcile task: True' | Should -Be 'Deployed'
    }
    It 'reports Deployed even when an optional driver package FAILED' {
        # The word FAILED appears in the driver notes, but the line is a success.
        Get-PRDeployStatus -Line 'PC-01 : PaperRoute client v1.1.0 ready. drivers: Some Driver FAILED. reconcile task: True' | Should -Be 'Deployed'
    }
    It 'reports Failed on the setup FAIL sentinel' {
        Get-PRDeployStatus -Line 'PC-01 : FAIL setup must run elevated' | Should -Be 'Failed'
    }
    It 'reports Unknown on empty or unrecognized output' {
        Get-PRDeployStatus -Line '' | Should -Be 'Unknown'
        Get-PRDeployStatus -Line 'some unrelated output' | Should -Be 'Unknown'
    }
}

Describe 'Health: Get-PROverallStatus' {
    It 'is Pass when everything passes' {
        $r = @(
            (New-PRHealthResult 'a' 'Pass' 'x'),
            (New-PRHealthResult 'b' 'Pass' 'y')
        )
        Get-PROverallStatus -Results $r | Should -Be 'Pass'
    }
    It 'is Warn when a warning is present but no failure' {
        $r = @(
            (New-PRHealthResult 'a' 'Pass' 'x'),
            (New-PRHealthResult 'b' 'Warn' 'y')
        )
        Get-PROverallStatus -Results $r | Should -Be 'Warn'
    }
    It 'is Fail when any check fails, even alongside warnings' {
        $r = @(
            (New-PRHealthResult 'a' 'Warn' 'x'),
            (New-PRHealthResult 'b' 'Fail' 'y'),
            (New-PRHealthResult 'c' 'Pass' 'z')
        )
        Get-PROverallStatus -Results $r | Should -Be 'Fail'
    }
    It 'is Pass for an empty result set' {
        Get-PROverallStatus -Results @() | Should -Be 'Pass'
    }
}

Describe 'Health: ConvertTo-PRHealthHtml' {
    It 'produces HTML containing the overall status and each check' {
        $r = @(
            (New-PRHealthResult 'Package share' 'Fail' 'not found'),
            (New-PRHealthResult 'Firewall' 'Pass' 'enabled')
        )
        $html = ConvertTo-PRHealthHtml -Results $r -Server 'TEST-PS1' -Generated '2026-07-16T10:00:00' -Overall 'Fail'
        $html | Should -Match '<!doctype html>'
        $html | Should -Match 'TEST-PS1'
        $html | Should -Match 'Overall: Fail'
        $html | Should -Match 'Package share'
        $html | Should -Match 'Firewall'
    }
    It 'HTML-encodes detail text to avoid injection' {
        $r = @( (New-PRHealthResult 'x' 'Warn' '<script>alert(1)</script>') )
        $html = ConvertTo-PRHealthHtml -Results $r -Server 'S' -Generated 'now' -Overall 'Warn'
        $html | Should -Not -Match '<script>alert'
        $html | Should -Match '&lt;script&gt;'
    }
}

Describe 'Health: New-PRHealthResult' {
    It 'rejects an invalid status' {
        { New-PRHealthResult 'x' 'Bogus' 'y' } | Should -Throw
    }
    It 'carries name, status, and detail' {
        $res = New-PRHealthResult 'Check' 'Pass' 'all good'
        $res.Name | Should -Be 'Check'
        $res.Status | Should -Be 'Pass'
        $res.Detail | Should -Be 'all good'
    }
}

Describe 'Console: the smallest window' {
    BeforeAll {
        # Lays out every page of the window as small as it goes and returns what doesn't fit. The program isn't started, and
        # nothing comes onto the screen. WPF wants a thread of its own kind, which Pester's may not be.
        function Get-CutOff([string]$File) {
            $look = {
                param($File)
                $ErrorActionPreference = 'Stop'
                Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
                $tree = [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$null, [ref]$null)
                $xaml = $tree.Find({ $args[0] -is [System.Management.Automation.Language.AssignmentStatementAst] -and $args[0].Left.Extent.Text -eq '$xaml' }, $false)
                $win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](& ([scriptblock]::Create($xaml.Right.Extent.Text))))))
                $wide = $win.MinWidth - 16; $high = $win.MinHeight - 39          # without the frame and the title bar
                $pages = 'Dashboard', 'Health', 'Setup', 'Queues', 'Deploy', 'Drivers', 'Settings', 'About'
                $inner = 'DataGrid', 'TextBox', 'PasswordBox', 'ComboBox', 'ScrollBar'        # what's inside these may be longer than they are
                foreach ($page in $pages) {
                    foreach ($p in $pages) { $win.FindName("Panel$p").Visibility = $(if ($p -eq $page) { 'Visible' } else { 'Collapsed' }) }
                    $win.Content.Measure((New-Object Windows.Size $wide, $high))
                    $win.Content.Arrange((New-Object Windows.Rect 0, 0, $wide, $high))
                    $win.Content.UpdateLayout()
                    $todo = New-Object System.Collections.Stack
                    $todo.Push($win.FindName("Panel$page"))
                    while ($todo.Count) {
                        $e = $todo.Pop()
                        if ($e -isnot [Windows.Controls.ScrollContentPresenter] -and [Windows.Controls.Primitives.LayoutInformation]::GetLayoutClip($e)) { "${page}: $($e.GetType().Name) $($e.Name)$($e.Text)" }
                        if ($inner -contains $e.GetType().Name) { continue }
                        for ($i = 0; $i -lt [Windows.Media.VisualTreeHelper]::GetChildrenCount($e); $i++) { $todo.Push([Windows.Media.VisualTreeHelper]::GetChild($e, $i)) }
                    }
                    if ($page -eq 'Deploy' -and $win.FindName('GridDeploy').ActualHeight -lt 70) { 'Deploy: no room for a row in the table' }
                }
            }
            $own = [runspacefactory]::CreateRunspace(); $own.ApartmentState = 'STA'; $own.ThreadOptions = 'ReuseThread'; $own.Open()
            try { $ps = [powershell]::Create(); $ps.Runspace = $own; $ps.AddScript($look).AddArgument($File).Invoke() }
            finally { $own.Dispose() }
        }
        $script:console = Join-Path (Split-Path -Parent $PSScriptRoot) 'gui\PaperRouteConsole.ps1'
    }
    It 'cuts nothing off on any page' {
        Get-CutOff $script:console | Should -BeNullOrEmpty
    }
    It 'would see a button that does not fit' {
        $wide = Join-Path $TestDrive 'wide.ps1'
        $text = (Get-Content $script:console -Raw).Replace('<ColumnDefinition Width="*" MaxWidth="200"/>', '<ColumnDefinition Width="300"/>')
        Set-Content $wide $text -Encoding UTF8
        Get-CutOff $wide | Should -Not -BeNullOrEmpty
    }
}
