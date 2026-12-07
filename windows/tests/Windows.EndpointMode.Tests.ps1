Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Endpoint failure-mode owner" {
    BeforeAll {
        $script:internalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        . (Join-Path $script:internalPath "EndpointPolicyState.ps1")

        function Read-OpenPathDnsFailureModeState {
            param([string]$OpenPathRoot = '')
            return $script:dnsFailureModeStub
        }
    }

    BeforeEach {
        $script:dnsFailureModeStub = $null
        $script:previousOpenPathRoot = $script:OpenPathRoot
        $script:OpenPathRoot = $null
    }

    AfterEach {
        $script:OpenPathRoot = $script:previousOpenPathRoot
    }

    Context "Stale fail-safe marker path" {
        It "builds the path under an explicit root" {
            Get-OpenPathStaleFailsafeStatePath -OpenPathRoot 'D:\Agent' |
                Should -Be 'D:\Agent\data\stale-failsafe-state.json'
        }

        It "uses the script root when no explicit root is passed" {
            $script:OpenPathRoot = 'E:\OpenPath'

            Get-OpenPathStaleFailsafeStatePath |
                Should -Be 'E:\OpenPath\data\stale-failsafe-state.json'
        }

        It "falls back to C:\OpenPath when no root is configured" {
            $previousWindowsRoot = $env:OPENPATH_WINDOWS_ROOT
            $previousRoot = $env:OPENPATH_ROOT
            try {
                $env:OPENPATH_WINDOWS_ROOT = $null
                $env:OPENPATH_ROOT = $null

                Get-OpenPathStaleFailsafeStatePath |
                    Should -Be 'C:\OpenPath\data\stale-failsafe-state.json'
            }
            finally {
                $env:OPENPATH_WINDOWS_ROOT = $previousWindowsRoot
                $env:OPENPATH_ROOT = $previousRoot
            }
        }
    }

    Context "Stale fail-safe reader" {
        It "reads a missing marker as inactive" {
            $state = Read-OpenPathStaleFailsafeState -Path (Join-Path $TestDrive 'missing.json')

            $state.Active | Should -BeFalse
            $state.Readable | Should -BeFalse
        }

        It "reads a valid marker and its fields" {
            $path = Join-Path $TestDrive 'stale.json'
            [pscustomobject]@{
                enteredAt        = 'marker-entered'
                whitelistAgeHours = 26.5
                controlDomains   = @('api.example.invalid', 'whitelist.example.invalid')
            } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $path -Encoding UTF8

            $state = Read-OpenPathStaleFailsafeState -Path $path

            $state.Active | Should -BeTrue
            $state.Readable | Should -BeTrue
            $state.EnteredAt | Should -Be 'marker-entered'
            [double]$state.WhitelistAgeHours | Should -Be 26.5
            @($state.ControlDomains) | Should -Be @('api.example.invalid', 'whitelist.example.invalid')
        }

        It "reads an empty file as active but unreadable" {
            $path = Join-Path $TestDrive 'empty.json'
            Set-Content -LiteralPath $path -Value '' -NoNewline

            $state = Read-OpenPathStaleFailsafeState -Path $path

            $state.Active | Should -BeTrue
            $state.Readable | Should -BeFalse
        }

        It "reads a zero-filled file as active but unreadable" {
            $path = Join-Path $TestDrive 'zero-filled.json'
            [System.IO.File]::WriteAllBytes($path, [byte[]]@(0, 0, 0, 0))

            $state = Read-OpenPathStaleFailsafeState -Path $path

            $state.Active | Should -BeTrue
            $state.Readable | Should -BeFalse
        }
    }

    Context "Failure-mode setting" {
        It "resolves '<Expected>' for <Name>" -TestCases @(
            @{ Name = 'a null config'; Config = $null; Expected = 'protected' }
            @{ Name = 'a missing property'; Config = [pscustomobject]@{ other = 1 }; Expected = 'protected' }
            @{ Name = 'an empty value'; Config = [pscustomobject]@{ failureMode = '' }; Expected = 'protected' }
            @{ Name = 'open'; Config = [pscustomobject]@{ failureMode = 'open' }; Expected = 'open' }
            @{ Name = 'padded open'; Config = [pscustomobject]@{ failureMode = ' Open ' }; Expected = 'open' }
            @{ Name = 'upper-case open'; Config = [pscustomobject]@{ failureMode = 'OPEN' }; Expected = 'open' }
            @{ Name = 'protected'; Config = [pscustomobject]@{ failureMode = 'protected' }; Expected = 'protected' }
            @{ Name = 'garbage'; Config = [pscustomobject]@{ failureMode = 'garbage' }; Expected = 'protected' }
        ) {
            param($Name, $Config, $Expected)

            Get-OpenPathFailureModeSetting -Config $Config | Should -Be $Expected
        }
    }

    Context "Endpoint mode state" {
        It "reports '<ExpectedStatus>' for disabled=<Disabled> portal=<Portal> stale=<Stale> dns=<DnsMode>" -TestCases @(
            @{ Disabled = $false; Portal = $false; Stale = $false; DnsMode = ''; ExpectedStatus = ''; ExpectedEligible = $true }
            @{ Disabled = $true; Portal = $false; Stale = $false; DnsMode = ''; ExpectedStatus = 'FAIL_OPEN'; ExpectedEligible = $false }
            @{ Disabled = $false; Portal = $false; Stale = $false; DnsMode = 'open'; ExpectedStatus = 'FAIL_OPEN'; ExpectedEligible = $false }
            @{ Disabled = $false; Portal = $false; Stale = $false; DnsMode = 'protected'; ExpectedStatus = 'PROTECTED'; ExpectedEligible = $true }
            @{ Disabled = $false; Portal = $false; Stale = $true; DnsMode = ''; ExpectedStatus = 'STALE_FAILSAFE'; ExpectedEligible = $true }
            @{ Disabled = $false; Portal = $false; Stale = $true; DnsMode = 'protected'; ExpectedStatus = 'PROTECTED'; ExpectedEligible = $true }
            @{ Disabled = $true; Portal = $false; Stale = $true; DnsMode = 'protected'; ExpectedStatus = 'FAIL_OPEN'; ExpectedEligible = $false }
            @{ Disabled = $false; Portal = $true; Stale = $false; DnsMode = ''; ExpectedStatus = ''; ExpectedEligible = $false }
        ) {
            param($Disabled, $Portal, $Stale, $DnsMode, $ExpectedStatus, $ExpectedEligible)

            $root = Join-Path $TestDrive ('mode-' + [guid]::NewGuid().ToString('N'))
            $dataDir = Join-Path $root 'data'
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $stalePath = Join-Path $dataDir 'stale-failsafe-state.json'
            if ($Stale) {
                '{"enteredAt":"fixture"}' | Set-Content -LiteralPath $stalePath -Encoding UTF8
            }

            $script:dnsFailureModeStub = $null
            if ($DnsMode) {
                $script:dnsFailureModeStub = [pscustomobject]@{ mode = $DnsMode; reason = 'dns_proxy_down' }
            }
            $sections = [pscustomobject]@{ IsDisabled = $Disabled }

            $state = Get-OpenPathEndpointModeState `
                -OpenPathRoot $root `
                -WhitelistSections $sections `
                -PortalModeActive $Portal `
                -StaleFailsafeStatePath $stalePath

            $state.ReportedStatus | Should -Be $ExpectedStatus
            $state.ProtectedModeEligible | Should -Be $ExpectedEligible
            $state.DnsFailureMode | Should -Be $DnsMode
            if ($script:dnsFailureModeStub) {
                $state.DnsFailureModeState | Should -Be $script:dnsFailureModeStub
            }
            else {
                $state.DnsFailureModeState | Should -BeNullOrEmpty
            }

            $expected = Get-OpenPathEndpointPolicyState `
                -WhitelistSections $sections `
                -PortalModeActive $Portal `
                -StaleFailsafeActive $Stale `
                -FailureModeState $script:dnsFailureModeStub
            foreach ($field in @('IsDisabled', 'FailOpenActive', 'PortalModeActive', 'StaleFailsafeActive', 'FailureModeOpenActive', 'ProtectedModeEligible')) {
                $state.$field | Should -Be $expected.$field -Because "field $field must match Get-OpenPathEndpointPolicyState"
            }
        }
    }

}

Describe "DNS failure-mode marker reader" {
    BeforeAll {
        $script:internalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        if (-not (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue)) {
            function Write-OpenPathLog { param($Message, $Level) }
        }
        . (Join-Path $script:internalPath "EndpointPolicyState.ps1")
        . (Join-Path $script:internalPath "CapabilityStorage.ps1")
        . (Join-Path $script:internalPath "DNS.ControlPlaneValve.ps1")
        $script:realDnsFailureModeReader = Get-Command -Name Read-OpenPathDnsFailureModeState

        function New-EndpointModeFixtureRoot {
            $root = Join-Path $TestDrive ('reader-' + [guid]::NewGuid().ToString('N'))
            $dataDir = Join-Path $root 'data'
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            return $root
        }
    }

    BeforeEach {
        $script:previousOpenPathRoot = $script:OpenPathRoot
        $script:OpenPathRoot = $null
        function Read-OpenPathDnsFailureModeState {
            param([string]$OpenPathRoot = '')
            & $script:realDnsFailureModeReader -OpenPathRoot $OpenPathRoot
        }
    }

    AfterEach {
        $script:OpenPathRoot = $script:previousOpenPathRoot
    }

    It "reads an empty marker as no failure mode" {
        $root = New-EndpointModeFixtureRoot
        Set-Content -LiteralPath (Join-Path $root 'data\dns-failure-mode.json') -Value '' -NoNewline

        (Get-OpenPathEndpointModeState -OpenPathRoot $root).DnsFailureMode | Should -Be ''
    }

    It "reads a cut marker as no failure mode" {
        $root = New-EndpointModeFixtureRoot
        Set-Content -LiteralPath (Join-Path $root 'data\dns-failure-mode.json') -Value '{"mode":"pro' -NoNewline

        (Get-OpenPathEndpointModeState -OpenPathRoot $root).DnsFailureMode | Should -Be ''
    }

    It "reads a zero-filled marker as no failure mode" {
        $root = New-EndpointModeFixtureRoot
        [System.IO.File]::WriteAllBytes((Join-Path $root 'data\dns-failure-mode.json'), [byte[]]@(0, 0, 0, 0))

        (Get-OpenPathEndpointModeState -OpenPathRoot $root).DnsFailureMode | Should -Be ''
    }

    It "still reads a valid marker" {
        $root = New-EndpointModeFixtureRoot
        '{"mode":"protected"}' | Set-Content -LiteralPath (Join-Path $root 'data\dns-failure-mode.json') -Encoding UTF8

        (Get-OpenPathEndpointModeState -OpenPathRoot $root).DnsFailureMode | Should -Be 'protected'
    }
}

