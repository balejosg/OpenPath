# AppControl catalog contract tests (pure, cross-platform).

Describe 'AppControl catalog contract' {
    BeforeAll {
        $repoRoot = Resolve-Path (Join-Path $PSScriptRoot '..' '..')
        $contractPath = Join-Path (Join-Path (Join-Path $repoRoot 'shared') 'contracts') 'app-control-catalog.contract.json'
        $script:Contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json

        $internalPath = Join-Path (Join-Path $repoRoot 'windows') 'lib' | Join-Path -ChildPath 'internal'
        . (Join-Path $internalPath 'AppControl.Catalog.Generated.ps1')
        . (Join-Path $internalPath 'AppControl.Catalog.ps1')

        if (-not (Get-Command Write-OpenPathLog -ErrorAction SilentlyContinue)) {
            function global:Write-OpenPathLog { param($Message, $Level) }
        }
    }

    It 'normalizes every vector from the contract' {
        foreach ($vector in @($script:Contract.normalizationVectors)) {
            ConvertTo-OpenPathAppIdentityKey -Name ([string]$vector.input) | Should -BeExactly ([string]$vector.key)
        }
    }

    It 'normalizes the core edge vectors' {
        ConvertTo-OpenPathAppIdentityKey -Name 'MICROSOFT® WINDOWS® OPERATING SYSTEM' | Should -BeExactly 'MICROSOFTWINDOWSOPERATINGSYSTEM'
        ConvertTo-OpenPathAppIdentityKey -Name 'Visual Studio Code' | Should -BeExactly 'VISUALSTUDIOCODE'
        ConvertTo-OpenPathAppIdentityKey -Name 'Ｇｏｏｇｌｅ Ｃｈｒｏｍｅ' | Should -BeExactly 'GOOGLECHROME'
        ConvertTo-OpenPathAppIdentityKey -Name 'Microsoft™ Edge' | Should -BeExactly 'MICROSOFTTMEDGE'
        ConvertTo-OpenPathAppIdentityKey -Name 'Straße' | Should -BeExactly 'STRAßE'
        ConvertTo-OpenPathAppIdentityKey -Name 'Café' | Should -BeExactly 'CAFÉ'
        ConvertTo-OpenPathAppIdentityKey -Name "Cafe$([char]0x0301)" | Should -BeExactly 'CAFÉ'
        ConvertTo-OpenPathAppIdentityKey -Name 'GitHub Copilot' | Should -BeExactly 'GITHUBCOPILOT'
    }

    It 'classifies never-approvable products by exact normalized equality' {
        Test-OpenPathNeverApprovableProduct -ProductName 'GOOGLE CHROME' | Should -BeTrue
        Test-OpenPathNeverApprovableProduct -ProductName 'Google Chrome' | Should -BeTrue
        Test-OpenPathNeverApprovableProduct -ProductName 'MICROSOFT EDGE' | Should -BeTrue
        Test-OpenPathNeverApprovableProduct -ProductName 'MICROSOFT EDGE WEBVIEW2' | Should -BeFalse
        Test-OpenPathNeverApprovableProduct -ProductName 'MICROSOFT® WINDOWS® OPERATING SYSTEM' | Should -BeTrue
    }

    It 'vetoes other browsers and remote or transfer tools, not their unrelated neighbours' {
        foreach ($product in @('BRAVE BROWSER', 'Opera Internet Browser', 'OPERA GX', 'VIVALDI', 'TOR BROWSER',
                'CHROMIUM', 'FIREFOX', 'MOZILLA FIREFOX', 'LIBREWOLF', 'WATERFOX', 'INTERNET EXPLORER',
                'POWERSHELL', 'THE CURL EXECUTABLE', 'OPENSSH FOR WINDOWS', 'WINDOWS PACKAGE MANAGER',
                'FILEZILLA', 'WINSCP', 'PUTTY SUITE')) {
            Test-OpenPathNeverApprovableProduct -ProductName $product | Should -BeTrue -Because $product
        }
        foreach ($product in @('MICROSOFT EDGE WEBVIEW2', 'WINDOWS TERMINAL', 'VISUAL STUDIO CODE',
                'POWERSHELL EXTENSION', 'GIT', 'PYTHON')) {
            Test-OpenPathNeverApprovableProduct -ProductName $product | Should -BeFalse -Because $product
        }
    }

    It 'keeps Windows Terminal approvable with an interpreter warning' {
        Test-OpenPathNeverApprovableProduct -ProductName 'WINDOWS TERMINAL' | Should -BeFalse
        Test-OpenPathInterpreterWarningProduct -ProductName 'WINDOWS TERMINAL' | Should -BeTrue
        Test-OpenPathInterpreterWarningProduct -ProductName 'VISUAL STUDIO CODE' | Should -BeTrue
    }

    It 'selects only approvable classroom applications and logs discarded ones' {
        $applications = @(
            [pscustomobject]@{
                publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                productName   = 'MICROSOFT® WINDOWS® OPERATING SYSTEM'
            },
            [pscustomobject]@{
                publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                productName   = 'VISUAL STUDIO CODE'
            }
        )
        $selected = @(Select-OpenPathApprovableClassroomApplications -Applications $applications)
        $selected.Count | Should -Be 1
        $selected[0].productName | Should -BeExactly 'VISUAL STUDIO CODE'
    }

    It 'drops entries the policy builder would refuse, keeping the valid ones' {
        $publisher = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
        $applications = @(
            [pscustomobject]@{ publisherName = $publisher; productName = 'VISUAL*STUDIO' },
            [pscustomobject]@{ publisherName = $publisher; productName = 'CODE?' },
            [pscustomobject]@{ publisherName = $publisher; productName = 'C:\\TOOLS\\CODE' },
            [pscustomobject]@{ publisherName = $publisher; productName = "CODE$([char]0x0007)" },
            [pscustomobject]@{ publisherName = "O=EVIL$([char]0x000A)CORP"; productName = 'EDITOR' },
            [pscustomobject]@{ publisherName = 'CN=NO ORGANIZATION'; productName = 'EDITOR' },
            [pscustomobject]@{ publisherName = 'CN="Fake, O=SPOOF", C=US'; productName = 'EDITOR' },
            [pscustomobject]@{ publisherName = $publisher; productName = 'VISUAL STUDIO CODE' }
        )
        $selected = @(Select-OpenPathApprovableClassroomApplications -Applications $applications)
        $selected.Count | Should -Be 1
        $selected[0].productName | Should -BeExactly 'VISUAL STUDIO CODE'
    }

    It 'accepts slashes in classroom identities while still rejecting backslashes and wildcards' {
        $applications = @(
            [pscustomobject]@{
                publisherName = 'O=LEGO SYSTEM A/S, C=DK'
                productName   = 'PL/SQL DEVELOPER'
            }
        )
        $selected = @(Select-OpenPathApprovableClassroomApplications -Applications $applications)
        $selected.Count | Should -Be 1
        $selected[0].publisherName | Should -BeExactly 'O=LEGO SYSTEM A/S, C=DK'
        $selected[0].productName | Should -BeExactly 'PL/SQL DEVELOPER'
        foreach ($badProduct in @('C:\\TOOLS\\CODE', 'PL*SQL', 'PL?SQL')) {
            $bad = @([pscustomobject]@{ publisherName = 'O=LEGO SYSTEM A/S, C=DK'; productName = $badProduct })
            @(Select-OpenPathApprovableClassroomApplications -Applications $bad).Count | Should -Be 0
        }
    }

    It 'returns the same hash for the same list in a different order' {
        $applications = @(
            [pscustomobject]@{ publisherName = 'O=B CORP, C=US'; productName = 'Z PRODUCT' },
            [pscustomobject]@{ publisherName = 'O=A CORP, C=US'; productName = 'A PRODUCT' }
        )
        $reversed = @($applications[1], $applications[0])
        $hash = Get-OpenPathClassroomApplicationListHash -Applications $applications
        Get-OpenPathClassroomApplicationListHash -Applications $reversed | Should -BeExactly $hash
        $hash | Should -MatchExactly '^[0-9a-f]{64}$'
    }
}
