<#
Pester tests for PaperRoute's pure, dot-sourceable functions. These do not
touch the machine state; they exercise parsing, validation, roll-up, and
report generation. Run with:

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
