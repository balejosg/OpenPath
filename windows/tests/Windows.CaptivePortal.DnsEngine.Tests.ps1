Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

# Captive portal entry and exit against a real engine record, real marker and a
# fake openpathd whose published state follows the files on disk. Only the
# service, the pipe and Windows are replaced.

Describe "Captive portal on the active DNS engine" {
    BeforeAll {
        # Windows-only commands the modules call; each test mocks what it needs.
        $global:portalTestStubs = @{
            'Get-Service'                                    = { param([string[]]$Name, [string[]]$DisplayName) }
            'Start-Service'                                  = { param([string[]]$Name) }
            'Stop-Service'                                   = { param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
            'Set-Service'                                    = { param($Name, $StartupType) }
            'Get-NetAdapter'                                 = { }
            'Get-DnsClientServerAddress'                     = { param($AddressFamily, $InterfaceIndex) }
            'Get-ScheduledTask'                              = { param($TaskName) }
            'Start-ScheduledTask'                            = { param($TaskName) }
            'Add-OpenPathCaptivePortalUpstreamFirewallAllow' = { param($Address) }
            'Test-FirewallActive'                            = { }
        }
        foreach ($name in @($global:portalTestStubs.Keys)) {
            if (Get-Command -Name $name -ErrorAction SilentlyContinue) {
                $global:portalTestStubs.Remove($name)
            }
            else {
                Set-Item -Path "Function:global:$name" -Value $global:portalTestStubs[$name]
            }
        }

        $script:libPath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $script:libPath "Common.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $script:libPath "DNS.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $script:libPath "CaptivePortal.psm1") -Force -Global -ErrorAction Stop

        function global:Get-PortalTestPath {
            param([string]$Name)
            return [System.IO.Path]::Combine($global:portalTest.Root, 'data', $Name)
        }

        function global:Set-PortalTestFile {
            param([string]$Name, [AllowEmptyString()][string]$Content)
            [System.IO.File]::WriteAllText((Get-PortalTestPath $Name), $Content)
        }

        function global:Get-PortalTestMarker {
            $path = Get-PortalTestPath 'captive-portal-active.json'
            if (-not [System.IO.File]::Exists($path)) { return $null }
            return ([System.IO.File]::ReadAllText($path) | ConvertFrom-Json)
        }

        function global:Set-PortalTestMarker {
            param([string]$Mode = 'limited', [bool]$Ready = $true, [int]$ExpiresInSeconds = 120, [int]$AgeSeconds = 0, [string[]]$AllowedHosts = @('portal.school.test'))
            Set-PortalTestFile 'captive-portal-active.json' (@{
                    active = $true; state = 'Portal'; mode = $Mode; limitedModeReady = $Ready
                    allowedHosts = @($AllowedHosts); upstreamDns = '10.0.0.1'; upstreamDnsSource = 'dhcp'
                    upstreamUsableForLimited = $true; upstreamVerified = $true
                    since = (Get-Date).AddSeconds(-$AgeSeconds).ToString('o')
                    expiresAt = [DateTime]::UtcNow.AddSeconds($ExpiresInSeconds).ToString('o')
                } | ConvertTo-Json -Depth 4)
        }

        # The mode openpathd derives from the files, in its order of precedence.
        function global:Get-PortalTestServiceMode {
            $marker = Get-PortalTestMarker
            $live = $false
            if ($marker) {
                $deadline = ([DateTimeOffset]$marker.expiresAt).UtcDateTime
                $cap = ([DateTimeOffset]$marker.since).UtcDateTime.AddSeconds(1800)
                if ($cap -lt $deadline) { $deadline = $cap }
                $live = [DateTime]::UtcNow -lt $deadline
            }
            $failureOpen = [System.IO.File]::Exists((Get-PortalTestPath 'dns-failure-mode.json')) -and
                [System.IO.File]::ReadAllText((Get-PortalTestPath 'dns-failure-mode.json')) -match '"open"'
            $disabled = [System.IO.File]::ReadAllText((Get-PortalTestPath 'whitelist.txt')) -match 'DESACTIVADO'
            if ($disabled -or $failureOpen -or ($live -and $marker.mode -eq 'passthrough')) { return 'FailOpen' }
            if ($live -and $marker.mode -eq 'limited') { return 'CaptivePortalLimited' }
            if ([System.IO.File]::Exists((Get-PortalTestPath 'stale-failsafe-state.json'))) { return 'StaleFailsafe' }
            return 'Protected'
        }

        # What a running openpathd publishes after it loaded the files on disk.
        function global:Publish-PortalTestServiceState {
            if ($global:portalTest.Service -eq 'dead') { return }
            $applied = [ordered]@{}
            foreach ($name in 'config.json', 'whitelist.txt', 'captive-portal-active.json', 'stale-failsafe-state.json', 'dns-failure-mode.json') {
                $path = Get-PortalTestPath $name
                $applied[$name] = $null
                if ([System.IO.File]::Exists($path)) {
                    $sha256 = [System.Security.Cryptography.SHA256]::Create()
                    $applied[$name] = [BitConverter]::ToString($sha256.ComputeHash([System.IO.File]::ReadAllBytes($path))).Replace('-', '').ToLowerInvariant()
                    $sha256.Dispose()
                }
            }
            if ($global:portalTest.Service -eq 'deaf') { $applied['captive-portal-active.json'] = '0' * 64 }
            $mode = Get-PortalTestServiceMode
            $global:portalTest.Modes.Add($mode)
            Set-PortalTestFile 'openpathd-state.json' (@{
                    pid = 4242; appliedInputs = $applied; rejectedInputs = @(); policyMode = $mode
                    upstreams = @($global:portalTest.Upstreams); appliedOverlayGeneration = 0; dnsListening = $true
                } | ConvertTo-Json -Depth 4)
        }

        # A name resolves only if the policy being served allows it.
        function global:Test-PortalTestResolves {
            param([string]$Name)
            if ($global:portalTest.DeadHosts -contains $Name) { return $false }
            $state = [System.IO.File]::ReadAllText((Get-PortalTestPath 'openpathd-state.json')) | ConvertFrom-Json
            if ($state.policyMode -eq 'CaptivePortalLimited') {
                return (@((Get-PortalTestMarker).allowedHosts) -contains $Name)
            }
            return $true
        }

        function global:Get-PortalTestLog {
            return @($global:portalTest.Logs)
        }

        function global:Set-PortalTestEngine {
            param([string]$Engine, [string]$Phase = 'stable')
            Set-PortalTestFile 'dns-engine.json' ('{"activeEngine":"' + $Engine + '","phase":"' + $Phase + '"}')
        }
    }

    BeforeEach {
        $global:portalTest = @{
            Root           = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
            Service        = 'alive'
            Upstreams      = @('8.8.8.8:53', '8.8.4.4:53')
            DeadHosts      = @()
            Adapter        = '127.0.0.1'
            Modes          = [System.Collections.Generic.List[string]]::new()
            Logs           = [System.Collections.Generic.List[string]]::new()
            FirewallAllows = [System.Collections.Generic.List[string]]::new()
            MarkerAtReload = [System.Collections.Generic.List[object]]::new()
            AcrylicPath    = $null
        }
        $null = New-Item -ItemType Directory -Path (Join-Path $global:portalTest.Root 'data') -Force
        $global:portalTestPreviousRoot = $env:OPENPATH_WINDOWS_ROOT
        $env:OPENPATH_WINDOWS_ROOT = $global:portalTest.Root
        InModuleScope CaptivePortal -Parameters @{ Root = $global:portalTest.Root } {
            param($Root)
            $script:savedRoot = $script:OpenPathRoot
            $script:savedMarker = $script:CaptivePortalStatePath
            $script:savedBudget = $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds
            $script:OpenPathRoot = $Root
            $script:CaptivePortalStatePath = [System.IO.Path]::Combine($Root, 'data', 'captive-portal-active.json')
            $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds = 1
        }
        Set-PortalTestFile 'whitelist.txt' "## WHITELIST`nallowed.example`n"

        foreach ($module in 'Common', 'DNS', 'CaptivePortal') {
            Mock Write-OpenPathLog { $global:portalTest.Logs.Add([string]$Message) } -ModuleName $module
        }
        Mock Get-Process {
            if ($global:portalTest.Service -eq 'dead') { throw 'no such process' }
            [pscustomobject]@{ ProcessName = 'openpathd' }
        } -ModuleName DNS -ParameterFilter { $Id -eq 4242 }
        Mock Get-Service {
            [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = $(if ($global:portalTest.Service -eq 'dead') { 'Stopped' } else { 'Running' }) }
        } -ModuleName DNS
        Mock Start-Service { } -ModuleName DNS
        Mock Wait-AcrylicServiceStatus { [pscustomobject]@{ Status = 'Stopped' } } -ModuleName DNS
        Mock Test-OpenPathDnsControlQuery { $global:portalTest.Service -ne 'dead' } -ModuleName DNS
        Mock Send-OpenPathAgentServiceReload {
            $global:portalTest.MarkerAtReload.Add((Get-PortalTestMarker))
            Publish-PortalTestServiceState
            $true
        } -ModuleName DNS
        Mock Restart-AcrylicService { $true } -ModuleName DNS
        Mock Update-AcrylicHost { $true } -ModuleName DNS
        Mock Restart-AcrylicService { $true } -ModuleName CaptivePortal

        Mock Get-OpenPathConfig { [pscustomobject]@{ captivePortalDomains = @('portal.school.test'); enableFirewall = $true } } -ModuleName CaptivePortal
        Set-PortalTestFile 'config.json' '{"captivePortalDomains":["portal.school.test"]}'
        Mock Get-AcrylicPath { $global:portalTest.AcrylicPath } -ModuleName CaptivePortal
        Mock Get-OpenPathCaptivePortalUpstreamDns {
            [pscustomobject]@{ Address = '10.0.0.1'; Source = 'dhcp'; Verified = $true; UsableForLimited = $true; PreReset = $false }
        } -ModuleName CaptivePortal
        Mock Set-LocalDNS { $global:portalTest.Adapter = '127.0.0.1'; $true } -ModuleName CaptivePortal
        Mock Set-LocalDNS { $global:portalTest.Adapter = '127.0.0.1'; $true } -ModuleName Common
        Mock Restore-OpenPathCaptivePortalDNS { $global:portalTest.Adapter = '10.0.0.1'; $true } -ModuleName CaptivePortal
        Mock Test-OpenPathCaptivePortalPassthroughEgress { [pscustomobject]@{ dns = $true; http = $true; https = $true } } -ModuleName CaptivePortal
        Mock Update-OpenPathOriginalDnsSnapshotForCurrentNetwork { $true } -ModuleName CaptivePortal
        Mock Get-NetAdapter { [pscustomobject]@{ ifIndex = 7; Status = 'Up' } } -ModuleName CaptivePortal
        Mock Get-DnsClientServerAddress { [pscustomobject]@{ InterfaceIndex = 7; ServerAddresses = @($global:portalTest.Adapter) } } -ModuleName CaptivePortal
        Mock Resolve-OpenPathDnsWithRetry { if (Test-PortalTestResolves -Name $Domain) { 'answer' } } -ModuleName CaptivePortal
        Mock Add-OpenPathCaptivePortalUpstreamFirewallAllow { $global:portalTest.FirewallAllows.Add([string]$Address); $true } -ModuleName CaptivePortal
        foreach ($module in 'Common', 'CaptivePortal') {
            Mock Test-FirewallActive { $true } -ModuleName $module
        }
        Mock Test-DNSResolution { $true } -ModuleName CaptivePortal
        Mock Test-DNSSinkhole { $true } -ModuleName CaptivePortal
    }

    AfterEach {
        InModuleScope CaptivePortal {
            $script:OpenPathRoot = $script:savedRoot
            $script:CaptivePortalStatePath = $script:savedMarker
            $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds = $script:savedBudget
        }
        $env:OPENPATH_WINDOWS_ROOT = $global:portalTestPreviousRoot
    }

    AfterAll {
        foreach ($name in @($global:portalTestStubs.Keys) + @('Get-PortalTestPath', 'Set-PortalTestFile', 'Get-PortalTestMarker',
                'Set-PortalTestMarker', 'Get-PortalTestServiceMode', 'Publish-PortalTestServiceState', 'Test-PortalTestResolves',
                'Get-PortalTestLog', 'Set-PortalTestEngine')) {
            Remove-Item -Path "Function:\$name" -ErrorAction SilentlyContinue
        }
        Remove-Variable -Name portalTest, portalTestPreviousRoot, portalTestStubs -Scope Global -ErrorAction SilentlyContinue
        Remove-Module CaptivePortal -Force -ErrorAction SilentlyContinue
    }

    Context "Marker file" {
        It "Keeps the previous marker whole when the write fails half way (<Engine>)" -TestCases @(
            @{ Engine = 'acrylic' }
            @{ Engine = 'openpathd' }
        ) {
            param($Engine)
            Set-PortalTestEngine $Engine
            Set-PortalTestMarker
            $before = [System.IO.File]::ReadAllText((Get-PortalTestPath 'captive-portal-active.json'))
            Mock Invoke-OpenPathAtomicFileReplace { throw [System.IO.IOException]::new('power cut') } -ModuleName Common

            Set-OpenPathCaptivePortalMarker -State 'Portal' -AllowedHosts 'other.school.test' | Should -BeFalse

            [System.IO.File]::ReadAllText((Get-PortalTestPath 'captive-portal-active.json')) | Should -BeExactly $before
            @(Get-ChildItem -LiteralPath (Join-Path $global:portalTest.Root 'data') | Where-Object { $_.Name -like 'captive-portal-active.json.*' }).Count | Should -Be 0
        }

        It "Writes JSON without a byte order mark and keeps the original since" {
            Set-PortalTestMarker -AgeSeconds 100

            Set-OpenPathCaptivePortalMarker -State 'Portal' -AllowedHosts 'portal.school.test' | Should -BeTrue

            [System.IO.File]::ReadAllBytes((Get-PortalTestPath 'captive-portal-active.json'))[0] | Should -Be ([byte][char]'{')
            $since = ([DateTimeOffset](Get-OpenPathCaptivePortalMarker).since).UtcDateTime
            ([DateTime]::UtcNow - $since).TotalSeconds | Should -BeGreaterThan 90
        }
    }

    Context "Entry with openpathd" {
        BeforeEach {
            Set-PortalTestEngine openpathd
            Publish-PortalTestServiceState
        }

        It "Serves limited mode from a not-ready marker, verifies it and marks it ready, without Acrylic" {
            $global:portalTest.Adapter = '10.0.0.1'

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeTrue

            $marker = Get-PortalTestMarker
            $marker.mode | Should -Be 'limited'
            $marker.limitedModeReady | Should -BeTrue
            @($marker.allowedHosts) | Should -Be @('portal.school.test')
            $marker.upstreamDns | Should -Be '10.0.0.1'
            Get-PortalTestServiceMode | Should -Be 'CaptivePortalLimited'
            $global:portalTest.MarkerAtReload[0].limitedModeReady | Should -BeFalse
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
            @($global:portalTest.FirewallAllows) | Should -Be @('10.0.0.1')
            Should -Invoke Get-AcrylicPath -ModuleName CaptivePortal -Times 0 -Exactly
            Should -Invoke Restart-AcrylicService -ModuleName CaptivePortal -Times 0 -Exactly
        }

        It "Enters limited mode from a passthrough marker" {
            Set-PortalTestMarker -Mode passthrough -Ready $false -AllowedHosts @()
            $global:portalTest.Adapter = '10.0.0.1'

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeTrue

            (Get-PortalTestMarker).mode | Should -Be 'limited'
            Get-PortalTestServiceMode | Should -Be 'CaptivePortalLimited'
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
        }

        # A failed entry goes back to the protected posture and leaves a short
        # not-ready marker, so the next cycle retries while the portal stays reachable.
        It "Returns to protected mode and leaves a short not-ready marker when <Case>" -TestCases @(
            @{ Case = 'a recovery host does not resolve' }
            @{ Case = 'openpathd does not confirm the marker' }
            @{ Case = 'openpathd is dead' }
            @{ Case = 'an adapter does not use the local resolver' }
            @{ Case = 'the ready marker cannot be written' }
        ) {
            param($Case)
            switch ($Case) {
                'a recovery host does not resolve' { $global:portalTest.DeadHosts = @('portal.school.test') }
                'openpathd does not confirm the marker' { $global:portalTest.Service = 'deaf' }
                'openpathd is dead' { $global:portalTest.Service = 'dead' }
                'an adapter does not use the local resolver' {
                    Mock Get-DnsClientServerAddress { [pscustomobject]@{ InterfaceIndex = 7; ServerAddresses = @('10.0.0.1') } } -ModuleName CaptivePortal
                }
                # The first write creates the file; the second one replaces it.
                'the ready marker cannot be written' { Mock Invoke-OpenPathAtomicFileReplace { throw [System.IO.IOException]::new('locked') } -ModuleName Common }
            }

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeFalse

            $marker = Get-PortalTestMarker
            $marker.mode | Should -Be 'limited'
            $marker.limitedModeReady | Should -BeFalse
            (([DateTimeOffset]$marker.expiresAt).UtcDateTime - [DateTime]::UtcNow).TotalSeconds | Should -BeLessOrEqual 60
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
            if ($global:portalTest.Service -ne 'dead') {
                $global:portalTest.Modes | Should -Contain 'Protected'
            }
        }

        It "Ends protected when the marker cannot be written at all" {
            Mock Write-OpenPathAtomicTextFile { throw [System.IO.IOException]::new('disk full') } -ModuleName CaptivePortal

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeFalse

            Get-PortalTestMarker | Should -BeNullOrEmpty
            Get-PortalTestServiceMode | Should -Be 'Protected'
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
        }

        It "Recovers in the following cycle from a marker past its absolute lifetime" {
            Set-PortalTestMarker -AgeSeconds 1900

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeFalse
            (Get-PortalTestMarker).limitedModeReady | Should -BeFalse
            Get-PortalTestServiceMode | Should -Be 'CaptivePortalLimited'

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeTrue
            (Get-PortalTestMarker).limitedModeReady | Should -BeTrue
        }

        It "Does nothing in a disabled classroom" {
            Set-PortalTestFile 'whitelist.txt' "# DESACTIVADO`n"
            $global:portalTest.Adapter = '10.0.0.1'

            Enable-OpenPathCaptivePortalMode -State Portal | Should -BeFalse

            Get-PortalTestMarker | Should -BeNullOrEmpty
            $global:portalTest.Adapter | Should -Be '10.0.0.1'
            @($global:portalTest.FirewallAllows).Count | Should -Be 0
        }
    }

    Context "Exit with openpathd" {
        BeforeEach {
            Set-PortalTestEngine openpathd
            Set-PortalTestMarker
            Publish-PortalTestServiceState
        }

        It "Removes the marker before it verifies the exit" {
            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue

            Get-PortalTestMarker | Should -BeNullOrEmpty
            Get-PortalTestServiceMode | Should -Be 'Protected'
            $global:portalTest.MarkerAtReload[0] | Should -BeNullOrEmpty
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
            (Get-OpenPathCaptivePortalProtectedModeExitEvidence -DnsMaxAttempts 1).acrylicNormalRestored | Should -BeTrue
            Should -Invoke Get-AcrylicPath -ModuleName CaptivePortal -Times 0 -Exactly
        }

        It "Restores the adapters when leaving passthrough" {
            Set-PortalTestMarker -Mode passthrough -Ready $false -AllowedHosts @()
            $global:portalTest.Adapter = '10.0.0.1'
            Publish-PortalTestServiceState

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue

            Get-PortalTestMarker | Should -BeNullOrEmpty
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
        }

        It "Leaves a stale fail-safe machine out of the portal" {
            Set-PortalTestFile 'stale-failsafe-state.json' '{"controlDomains":["api.school.test"]}'

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue

            Get-PortalTestMarker | Should -BeNullOrEmpty
            Get-PortalTestServiceMode | Should -Be 'StaleFailsafe'
        }

        # Once the marker is gone the machine is closed: the marker is not written
        # back, and the next cycle verifies the exit again.
        It "Stays out of the portal and succeeds later when <Case> after the marker is removed" -TestCases @(
            @{ Case = 'openpathd does not confirm'; Attempts = 3 }
            # Every attempt waits for the service to start; the engine repair owns that.
            @{ Case = 'openpathd is dead'; Attempts = 1 }
            @{ Case = 'the upstreams are not the configured ones'; Attempts = 3 }
        ) {
            param($Case, $Attempts)
            $global:portalTest.Adapter = '10.0.0.1'
            switch ($Case) {
                'openpathd does not confirm' { $global:portalTest.Service = 'deaf' }
                'openpathd is dead' { $global:portalTest.Service = 'dead' }
                'the upstreams are not the configured ones' { $global:portalTest.Upstreams = @('10.0.0.1:53') }
            }

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeFalse

            Should -Invoke Set-LocalDNS -ModuleName Common -Times $Attempts -Exactly
            Get-PortalTestMarker | Should -BeNullOrEmpty
            $global:portalTest.Adapter | Should -Be '127.0.0.1'
            Test-OpenPathCaptivePortalModeActive | Should -BeFalse

            $global:portalTest.Service = 'alive'
            $global:portalTest.Upstreams = @('8.8.8.8:53', '8.8.4.4:53')
            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue
            Get-PortalTestServiceMode | Should -Be 'Protected'
        }

        It "Stays in the portal when the marker cannot be removed, and leaves it in the next cycle" {
            $global:portalTest.FailRemove = $true
            Mock Remove-Item { throw [System.IO.IOException]::new('locked') } -ModuleName CaptivePortal -ParameterFilter { $global:portalTest.FailRemove }

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeFalse

            Get-PortalTestMarker | Should -Not -BeNullOrEmpty
            Get-PortalTestServiceMode | Should -Be 'CaptivePortalLimited'

            $global:portalTest.FailRemove = $false
            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue
            Get-PortalTestMarker | Should -BeNullOrEmpty
        }

        It "Closes an expired marker" {
            Set-PortalTestMarker -ExpiresInSeconds -5
            Publish-PortalTestServiceState

            Test-OpenPathCaptivePortalModeActive | Should -BeFalse

            Get-PortalTestMarker | Should -BeNullOrEmpty
            Get-PortalTestServiceMode | Should -Be 'Protected'
        }

        It "Only clears the marker in a disabled classroom" {
            Set-PortalTestFile 'whitelist.txt' "# DESACTIVADO`n"
            $global:portalTest.Adapter = '10.0.0.1'

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue

            Get-PortalTestMarker | Should -BeNullOrEmpty
            $global:portalTest.Adapter | Should -Be '10.0.0.1'
        }

        # DNS failure-open closes first (the watchdog's exit, which does not re-arm
        # protection while the portal is active); the portal exit follows.
        It "Waits for DNS failure-open to close and then leaves the portal" {
            . (Join-Path $PSScriptRoot '..' 'lib' 'internal' 'Watchdog.Runtime.ps1')
            function Reset-WatchdogFailCount { param($WatchdogFailCountPath) }
            Set-PortalTestFile 'dns-failure-mode.json' '{"mode":"open"}'
            Publish-PortalTestServiceState

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeFalse
            Get-PortalTestMarker | Should -Not -BeNullOrEmpty

            $exit = Invoke-OpenPathWatchdogDnsFailureModeExit `
                -CheckResult ([pscustomobject]@{ DnsProxyState = [pscustomobject]@{ State = 'listening' }; DnsResolutionHealthy = $true; FailOpenActive = $false }) `
                -Config ([pscustomobject]@{}) -OpenPathRoot $global:portalTest.Root -WatchdogFailCountPath (Get-PortalTestPath 'fail-count')
            $exit.Closed | Should -BeTrue
            Test-Path -LiteralPath (Get-PortalTestPath 'dns-failure-mode.json') | Should -BeFalse

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue
            Get-PortalTestMarker | Should -BeNullOrEmpty
            Get-PortalTestServiceMode | Should -Be 'Protected'
        }
    }

    Context "Exit evidence with openpathd" {
        BeforeEach {
            Set-PortalTestEngine openpathd
            Publish-PortalTestServiceState
        }

        It "Does not count <Case> as the normal policy" -TestCases @(
            @{ Case = 'limited mode' }
            @{ Case = 'a dead service' }
            @{ Case = 'an unconfirmed marker' }
            @{ Case = 'a stale fail-safe without its marker file' }
            @{ Case = 'a missing secondary upstream' }
        ) {
            param($Case)
            switch ($Case) {
                'limited mode' { Set-PortalTestMarker; Publish-PortalTestServiceState }
                'a dead service' { $global:portalTest.Service = 'dead' }
                'an unconfirmed marker' { Set-PortalTestMarker -ExpiresInSeconds -5 }
                'a stale fail-safe without its marker file' {
                    Set-PortalTestFile 'stale-failsafe-state.json' '{}'
                    Publish-PortalTestServiceState
                    Remove-Item -LiteralPath (Get-PortalTestPath 'stale-failsafe-state.json')
                }
                'a missing secondary upstream' { $global:portalTest.Upstreams = @('8.8.8.8:53'); Publish-PortalTestServiceState }
            }

            (Get-OpenPathCaptivePortalProtectedModeExitEvidence -DnsMaxAttempts 1).acrylicNormalRestored | Should -BeFalse
        }
    }

    Context "Exit with no engine record (Acrylic)" {
        BeforeEach {
            $global:portalTest.AcrylicPath = Join-Path $global:portalTest.Root 'acrylic'
            $null = New-Item -ItemType Directory -Path $global:portalTest.AcrylicPath -Force
            $global:portalTest.Hosts = Join-Path $global:portalTest.AcrylicPath 'AcrylicHosts.txt'
            # LF only, as the agent writes it. Set-Content would add CRLF on Windows.
            [System.IO.File]::WriteAllText((Join-Path $global:portalTest.AcrylicPath 'AcrylicConfiguration.ini'), "PrimaryServerAddress=8.8.8.8`nSecondaryServerAddress=8.8.4.4`n")
            Set-Content -LiteralPath $global:portalTest.Hosts -Value '# CAPTIVE PORTAL RECOVERY'
            Set-PortalTestMarker
        }

        # Acrylic's order: the marker goes only after the normal policy is verified.
        It "Keeps the marker until the Acrylic policy is verified" {
            Mock Update-AcrylicHost { $true } -ModuleName CaptivePortal

            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeFalse
            Get-PortalTestMarker | Should -Not -BeNullOrEmpty

            Mock Update-AcrylicHost { Set-Content -LiteralPath $global:portalTest.Hosts -Value 'NX *.invalid'; $true } -ModuleName CaptivePortal
            Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeTrue
            Get-PortalTestMarker | Should -BeNullOrEmpty
            Test-Path -LiteralPath (Get-PortalTestPath 'openpathd-state.json') | Should -BeFalse
        }
    }

    Context "While the engine is switching" {
        BeforeEach {
            Set-PortalTestEngine acrylic switching
        }

        It "Refuses <Operation> and touches nothing" -TestCases @(
            @{ Operation = 'entry' }
            @{ Operation = 'exit' }
            @{ Operation = 'the expired marker close' }
        ) {
            param($Operation)
            Set-PortalTestMarker -ExpiresInSeconds $(if ($Operation -eq 'the expired marker close') { -5 } else { 120 })
            $before = [System.IO.File]::ReadAllText((Get-PortalTestPath 'captive-portal-active.json'))
            $global:portalTest.Adapter = '10.0.0.1'

            switch ($Operation) {
                'entry' { Enable-OpenPathCaptivePortalMode -State Portal | Should -BeFalse }
                'exit' { Disable-OpenPathCaptivePortalMode -DnsMaxAttempts 1 | Should -BeFalse }
                'the expired marker close' { Test-OpenPathCaptivePortalModeActive | Should -BeTrue }
            }

            [System.IO.File]::ReadAllText((Get-PortalTestPath 'captive-portal-active.json')) | Should -BeExactly $before
            $global:portalTest.Adapter | Should -Be '10.0.0.1'
            @($global:portalTest.FirewallAllows).Count | Should -Be 0
            Should -Invoke Restart-AcrylicService -ModuleName CaptivePortal -Times 0 -Exactly
            Should -Invoke Update-AcrylicHost -ModuleName DNS -Times 0 -Exactly
            (Get-PortalTestLog) -join "`n" | Should -Match 'reason=engine-switching'
        }
    }

    # A switch can be undone, or openpathd abandoned, inside a portal window.
    Context "Back on Acrylic with a live portal marker" {
        BeforeEach {
            $global:portalTest.AcrylicPath = Join-Path $global:portalTest.Root 'acrylic'
            $null = New-Item -ItemType Directory -Path $global:portalTest.AcrylicPath -Force
            $global:portalTestHosts = Join-Path $global:portalTest.AcrylicPath 'AcrylicHosts.txt'
            Set-PortalTestMarker
            Mock Resolve-OpenPathDnsWithRetry { 'answer' } -ModuleName CaptivePortal
            Mock Update-AcrylicHost { Set-Content -LiteralPath $global:portalTestHosts -Value 'NX *.invalid'; $true } -ModuleName DNS
        }

        AfterAll {
            Remove-Variable -Name portalTestHosts -Scope Global -ErrorAction SilentlyContinue
        }

        It "Withdraws the public portal state when the DNS proxy check drops the marker" {
            . (Join-Path $PSScriptRoot '..' 'lib' 'internal' 'Watchdog.Runtime.ps1')
            function Get-OpenPathAppControlIntent { param($Config, $OpenPathRoot) [pscustomobject]@{ Required = $false } }
            Mock Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'service-down' } }
            Set-PortalTestFile 'captive-portal-public.json' '{"active":true,"expiresAt":"2099-01-01T00:00:00Z"}'

            $null = Invoke-OpenPathWatchdogPrechecks -Config ([pscustomobject]@{}) -OpenPathRoot $global:portalTest.Root

            Get-PortalTestMarker | Should -BeNullOrEmpty
            [System.IO.File]::Exists((Get-PortalTestPath 'captive-portal-public.json')) | Should -BeFalse
        }

        It "Renders the portal section again in the next watchdog cycle" {
            InModuleScope DNS -Parameters @{ Root = $global:portalTest.Root } {
                param($Root)
                function Get-OpenPathStaleFailsafeControlDomains { param($Config) @() }
                Update-OpenPathDnsEngineAcrylicHost -Root $Root -Config ([pscustomobject]@{})
            }
            Get-Content -LiteralPath $global:portalTestHosts -Raw | Should -Not -Match 'CAPTIVE PORTAL RECOVERY'

            . (Join-Path $PSScriptRoot '..' 'lib' 'internal' 'Watchdog.Runtime.ps1')
            function Get-OpenPathAppControlIntent { param($Config, $OpenPathRoot) [pscustomobject]@{ Required = $false } }
            Mock Test-OpenPathCaptivePortalState { 'Portal' }
            Mock Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'listening' } }
            Mock Test-OpenPathSplitDnsActive { $false }

            $result = Invoke-OpenPathWatchdogPrechecks -Config ([pscustomobject]@{}) -OpenPathRoot $global:portalTest.Root

            $result.PortalModeActive | Should -BeTrue
            $hosts = Get-Content -LiteralPath $global:portalTestHosts -Raw
            $hosts | Should -Match 'CAPTIVE PORTAL RECOVERY'
            $hosts | Should -Match 'portal\.school\.test'
            (Get-PortalTestMarker).limitedModeReady | Should -BeTrue
        }
    }
}
