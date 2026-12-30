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

    Context "Stale fail-safe entry rule" {
        It "does not enter while disabled" {
            Test-OpenPathStaleFailsafeEntryDue -Enabled $false -MaxAgeHours 24 -CachedAgeHours 100 |
                Should -BeFalse
        }

        It "does not enter with a zero limit" {
            Test-OpenPathStaleFailsafeEntryDue -Enabled $true -MaxAgeHours 0 -CachedAgeHours 100 |
                Should -BeFalse
        }

        It "does not enter below the limit" {
            Test-OpenPathStaleFailsafeEntryDue -Enabled $true -MaxAgeHours 24 -CachedAgeHours 23.99 |
                Should -BeFalse
        }

        It "enters at the limit" {
            Test-OpenPathStaleFailsafeEntryDue -Enabled $true -MaxAgeHours 24 -CachedAgeHours 24 |
                Should -BeTrue
        }

        It "enters above the limit" {
            Test-OpenPathStaleFailsafeEntryDue -Enabled $true -MaxAgeHours 24 -CachedAgeHours 100 |
                Should -BeTrue
        }
    }

    Context "DNS failure-mode exit rule" {
        It "does not exit without an active mode" {
            Test-OpenPathDnsFailureModeExitDue `
                -ModeState $null `
                -ProxyState ([pscustomobject]@{ State = 'listening' }) `
                -DnsResolutionHealthy $true | Should -BeFalse
        }

        It "exits when the proxy listens and resolution is healthy" {
            Test-OpenPathDnsFailureModeExitDue `
                -ModeState ([pscustomobject]@{ mode = 'protected' }) `
                -ProxyState ([pscustomobject]@{ State = 'listening' }) `
                -DnsResolutionHealthy $true | Should -BeTrue
        }

        It "does not exit while resolution is unhealthy" {
            Test-OpenPathDnsFailureModeExitDue `
                -ModeState ([pscustomobject]@{ mode = 'open' }) `
                -ProxyState ([pscustomobject]@{ State = 'listening' }) `
                -DnsResolutionHealthy $false | Should -BeFalse
        }

        It "does not exit while resolution is unknown" {
            Test-OpenPathDnsFailureModeExitDue `
                -ModeState ([pscustomobject]@{ mode = 'protected' }) `
                -ProxyState ([pscustomobject]@{ State = 'listening' }) `
                -DnsResolutionHealthy $null | Should -BeFalse
        }

        It "does not exit while the proxy is stopped" {
            Test-OpenPathDnsFailureModeExitDue `
                -ModeState ([pscustomobject]@{ mode = 'protected' }) `
                -ProxyState ([pscustomobject]@{ State = 'stopped' }) `
                -DnsResolutionHealthy $true | Should -BeFalse
        }

        It "does not exit without proxy state" {
            Test-OpenPathDnsFailureModeExitDue `
                -ModeState ([pscustomobject]@{ mode = 'protected' }) `
                -ProxyState $null `
                -DnsResolutionHealthy $true | Should -BeFalse
        }
    }

    Context "DNS failure-mode entry rule" {
        It "resolves '<Expected>' for status <Status>, rollback <RollbackFailed>, class '<FailureClass>', portal <Portal>, setting <Setting>" -TestCases @(
            @{ Status = 'CRITICAL'; RollbackFailed = $true; FailureClass = 'dns_proxy_down'; Portal = $false; Setting = 'protected'; Expected = 'valve' }
            @{ Status = 'CRITICAL'; RollbackFailed = $true; FailureClass = 'dns_proxy_down'; Portal = $false; Setting = 'open'; Expected = 'open' }
            @{ Status = 'CRITICAL'; RollbackFailed = $true; FailureClass = 'dns_proxy_down'; Portal = $true; Setting = 'protected'; Expected = 'none' }
            @{ Status = 'CRITICAL'; RollbackFailed = $true; FailureClass = ''; Portal = $false; Setting = 'protected'; Expected = 'none' }
            @{ Status = 'CRITICAL'; RollbackFailed = $false; FailureClass = 'dns_proxy_down'; Portal = $false; Setting = 'protected'; Expected = 'none' }
            @{ Status = 'DEGRADED'; RollbackFailed = $true; FailureClass = 'dns_proxy_down'; Portal = $false; Setting = 'protected'; Expected = 'none' }
        ) {
            param($Status, $RollbackFailed, $FailureClass, $Portal, $Setting, $Expected)

            Resolve-OpenPathDnsFailureModeEntry `
                -Status $Status `
                -CheckpointRollbackFailed $RollbackFailed `
                -DnsFailureClass $FailureClass `
                -PortalModeActive $Portal `
                -FailureModeSetting $Setting | Should -Be $Expected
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

Describe "Watchdog DNS failure-mode transitions" {
    BeforeAll {
        $script:internalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        . (Join-Path $script:internalPath "EndpointPolicyState.ps1")
        . (Join-Path $script:internalPath "Watchdog.Runtime.ps1")

        function Assert-ReasonCodesAreClean {
            param([string[]]$ReasonCodes)

            @($ReasonCodes | Where-Object { -not $_ }).Count | Should -Be 0
            @($ReasonCodes).Count | Should -Be @($ReasonCodes | Select-Object -Unique).Count
        }

        function Get-OpenPathWhitelistSectionsFromFile {
            param([string]$Path)
            return $script:modeSections
        }
        function Write-OpenPathLog {
            param($Message, $Level)
        }
        function Test-OpenPathCaptivePortalModeActive {
            param([switch]$SkipExpiredRestore)
            return [bool]$script:modePortal
        }

        function Start-TestMutexHolder {
            param([Parameter(Mandatory = $true)][string]$Name)
            $lockPath = Get-OpenPathEndpointLockFilePath -Name $Name
            $release = [System.Threading.ManualResetEventSlim]::new($false)
            $acquired = [System.Threading.ManualResetEventSlim]::new($false)
            $powerShell = [powershell]::Create()
            $null = $powerShell.AddScript({
                    param($LockPath, $Release, $Acquired)
                    $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                    $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    $Acquired.Set()
                    $null = $Release.Wait(15000)
                    try { $stream.SetLength(0); $stream.Flush() } catch { }
                    $stream.Dispose()
                }).AddArgument($lockPath).AddArgument($release).AddArgument($acquired)
            $handle = $powerShell.BeginInvoke()
            if (-not $acquired.Wait(5000)) { throw "The lock holder for $Name did not start" }
            return [pscustomobject]@{ Release = $release; PowerShell = $powerShell; Handle = $handle }
        }

        function Stop-TestMutexHolder {
            param([AllowNull()][object]$Holder)
            if (-not $Holder) { return }
            $Holder.Release.Set()
            try { $null = $Holder.PowerShell.EndInvoke($Holder.Handle) } catch { }
            $Holder.PowerShell.Dispose()
        }
    }

    BeforeEach {
        $script:dnsFailureModeStub = $null
        $script:closeCalls = 0
        $script:closeSuppressed = $null
        $script:resetCalls = 0
        $script:valveCalls = 0
        $script:valveActivated = $true
        $script:openCalls = 0
        $script:openActivated = $true
        $script:modeSections = [pscustomobject]@{ IsDisabled = $false }
        $script:modePortal = $false
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.ModeCycle.$([guid]::NewGuid().ToString('N'))"

        function Read-OpenPathDnsFailureModeState {
            param([string]$OpenPathRoot = '')
            return $script:dnsFailureModeStub
        }
        function Close-OpenPathDnsFailureMode {
            param($Config, $OpenPathRoot, $ProtectedModeSuppressed)
            $script:closeCalls++
            $script:closeSuppressed = $ProtectedModeSuppressed
            return $true
        }
        function Reset-WatchdogFailCount {
            param($WatchdogFailCountPath)
            $script:resetCalls++
            return 0
        }
        function Enable-OpenPathControlPlaneValve {
            param($Reason, $Config, $OpenPathRoot)
            $script:valveCalls++
            return [pscustomobject]@{ Activated = $script:valveActivated }
        }
        function Enable-OpenPathDnsFailureOpenMode {
            param($Reason, $Config, $OpenPathRoot)
            $script:openCalls++
            return [pscustomobject]@{ Activated = $script:openActivated }
        }
    }

    Context "Exit transition" {
        It "closes the failure mode when the proxy and resolution recovered" {
            $script:dnsFailureModeStub = [pscustomobject]@{ mode = 'protected' }
            $checkResult = [pscustomobject]@{
                FailOpenActive       = $true
                DnsProxyState        = [pscustomobject]@{ State = 'listening' }
                DnsResolutionHealthy = $true
            }

            $result = Invoke-OpenPathWatchdogDnsFailureModeExit `
                -CheckResult $checkResult `
                -Config ([pscustomobject]@{ failureMode = 'protected' }) `
                -OpenPathRoot $TestDrive `
                -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt')

            $result.Closed | Should -BeTrue
            $result.FailureModeActive | Should -BeFalse
            $result.FailureModeOpenActive | Should -BeFalse
            $script:closeCalls | Should -Be 1
            $script:closeSuppressed | Should -BeTrue
            $script:resetCalls | Should -Be 1
        }

        It "leaves the failure mode alone when it is not due" {
            $script:dnsFailureModeStub = [pscustomobject]@{ mode = 'open' }
            $checkResult = [pscustomobject]@{
                FailOpenActive       = $false
                DnsProxyState        = [pscustomobject]@{ State = 'stopped' }
                DnsResolutionHealthy = $false
            }

            $result = Invoke-OpenPathWatchdogDnsFailureModeExit `
                -CheckResult $checkResult `
                -Config $null `
                -OpenPathRoot $TestDrive `
                -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt')

            $result.Closed | Should -BeFalse
            $result.FailureModeActive | Should -BeTrue
            $result.FailureModeOpenActive | Should -BeTrue
            $script:closeCalls | Should -Be 0
            $script:resetCalls | Should -Be 0
        }

        It "recomputes protected-mode suppression under the lock for a disabled classroom" {
            $script:modeSections = [pscustomobject]@{ IsDisabled = $true }
            $script:dnsFailureModeStub = [pscustomobject]@{ mode = 'open' }
            $checkResult = [pscustomobject]@{
                FailOpenActive       = $false
                DnsProxyState        = [pscustomobject]@{ State = 'listening' }
                DnsResolutionHealthy = $true
            }

            $result = Invoke-OpenPathWatchdogDnsFailureModeExit `
                -CheckResult $checkResult `
                -Config $null `
                -OpenPathRoot $TestDrive `
                -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt')

            $result.Closed | Should -BeTrue
            $script:closeCalls | Should -Be 1
            $script:closeSuppressed | Should -BeTrue
        }

        It "suppresses protected-mode restore on exit while the captive portal is active" {
            $script:modePortal = $true
            $script:dnsFailureModeStub = [pscustomobject]@{ mode = 'open' }
            $checkResult = [pscustomobject]@{
                FailOpenActive       = $false
                DnsProxyState        = [pscustomobject]@{ State = 'listening' }
                DnsResolutionHealthy = $true
            }

            $result = Invoke-OpenPathWatchdogDnsFailureModeExit `
                -CheckResult $checkResult `
                -Config $null `
                -OpenPathRoot $TestDrive `
                -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt')

            $result.Closed | Should -BeTrue
            $script:closeCalls | Should -Be 1
            $script:closeSuppressed | Should -BeTrue
        }

        It "defers the exit while an update cycle holds the lock" {
            $script:dnsFailureModeStub = [pscustomobject]@{ mode = 'open' }
            $checkResult = [pscustomobject]@{
                FailOpenActive       = $false
                DnsProxyState        = [pscustomobject]@{ State = 'listening' }
                DnsResolutionHealthy = $true
            }
            $holder = Start-TestMutexHolder -Name $script:OpenPathUpdateCycleLockName
            try {
                $result = Invoke-OpenPathWatchdogDnsFailureModeExit `
                    -CheckResult $checkResult `
                    -Config $null `
                    -OpenPathRoot $TestDrive `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt')

                $result.Closed | Should -BeFalse
                $result.FailureModeActive | Should -BeTrue
                $result.FailureModeOpenActive | Should -BeTrue
                $script:closeCalls | Should -Be 0
                $script:resetCalls | Should -Be 0
            }
            finally {
                Stop-TestMutexHolder -Holder $holder
            }
        }
    }

    Context "Entry transition" {
        It "activates the valve and reports PROTECTED" {
            $outcome = [pscustomobject]@{
                Status              = 'CRITICAL'
                Actions             = 'watchdog_ok'
                ReasonCodes         = @('dns_proxy_down')
                EnterDnsFailureMode = $true
            }
            $checkResult = [pscustomobject]@{ DnsFailureClass = 'dns_proxy_down' }

            $result = Invoke-OpenPathWatchdogDnsFailureModeEntry `
                -Outcome $outcome `
                -CheckResult $checkResult `
                -Config ([pscustomobject]@{ failureMode = 'protected' }) `
                -OpenPathRoot $TestDrive

            $result.Status | Should -Be 'PROTECTED'
            $result.Actions | Should -Be 'control_plane_valve_active'
            $result.ReasonCodes | Should -Contain 'dns_proxy_down'
            $result.ReasonCodes | Should -Contain 'control_plane_valve_active'
            $script:valveCalls | Should -Be 1
            $script:openCalls | Should -Be 0
            Assert-ReasonCodesAreClean -ReasonCodes $result.ReasonCodes
        }

        It "reports the valve as unavailable without changing the status" {
            $script:valveActivated = $false
            $outcome = [pscustomobject]@{
                Status              = 'CRITICAL'
                Actions             = 'watchdog_ok'
                ReasonCodes         = @('dns_proxy_down')
                EnterDnsFailureMode = $true
            }
            $checkResult = [pscustomobject]@{ DnsFailureClass = 'dns_proxy_down' }

            $result = Invoke-OpenPathWatchdogDnsFailureModeEntry `
                -Outcome $outcome `
                -CheckResult $checkResult `
                -Config ([pscustomobject]@{ failureMode = 'protected' }) `
                -OpenPathRoot $TestDrive

            $result.Status | Should -Be 'CRITICAL'
            $result.Actions | Should -Be 'watchdog_ok'
            $result.ReasonCodes | Should -Contain 'dns_proxy_down'
            $result.ReasonCodes | Should -Contain 'control_plane_valve_unavailable'
            $result.ReasonCodes | Should -Not -Contain 'control_plane_valve_active'
            Assert-ReasonCodesAreClean -ReasonCodes $result.ReasonCodes
        }

        It "activates the escape hatch and reports FAIL_OPEN" {
            $outcome = [pscustomobject]@{
                Status              = 'CRITICAL'
                Actions             = 'download_failed'
                ReasonCodes         = @('dns_proxy_down')
                EnterDnsFailureMode = $true
            }
            $checkResult = [pscustomobject]@{ DnsFailureClass = 'dns_proxy_down' }

            $result = Invoke-OpenPathWatchdogDnsFailureModeEntry `
                -Outcome $outcome `
                -CheckResult $checkResult `
                -Config ([pscustomobject]@{ failureMode = ' Open ' }) `
                -OpenPathRoot $TestDrive

            $result.Status | Should -Be 'FAIL_OPEN'
            $result.Actions | Should -Be 'download_failed; fail_open_activated'
            $result.ReasonCodes | Should -Contain 'dns_proxy_down'
            $result.ReasonCodes | Should -Contain 'fail_open_activated'
            $script:valveCalls | Should -Be 0
            $script:openCalls | Should -Be 1
            Assert-ReasonCodesAreClean -ReasonCodes $result.ReasonCodes
        }

        It "returns the outcome unchanged when no entry is due" {
            $outcome = [pscustomobject]@{
                Status              = 'DEGRADED'
                Actions             = 'watchdog_ok'
                ReasonCodes         = @('dns_proxy_down')
                EnterDnsFailureMode = $false
            }
            $checkResult = [pscustomobject]@{ DnsFailureClass = 'dns_proxy_down' }

            $result = Invoke-OpenPathWatchdogDnsFailureModeEntry `
                -Outcome $outcome `
                -CheckResult $checkResult `
                -Config ([pscustomobject]@{ failureMode = 'open' }) `
                -OpenPathRoot $TestDrive

            $result.Status | Should -Be 'DEGRADED'
            $result.Actions | Should -Be 'watchdog_ok'
            @($result.ReasonCodes) | Should -Be @('dns_proxy_down')
            $script:valveCalls | Should -Be 0
            $script:openCalls | Should -Be 0
        }
        It "defers the entry while an update cycle holds the lock" {
            $outcome = [pscustomobject]@{
                Status              = 'CRITICAL'
                Actions             = 'watchdog_ok'
                ReasonCodes         = @('dns_proxy_down')
                EnterDnsFailureMode = $true
            }
            $checkResult = [pscustomobject]@{ DnsFailureClass = 'dns_proxy_down' }
            $holder = Start-TestMutexHolder -Name $script:OpenPathUpdateCycleLockName
            try {
                $result = Invoke-OpenPathWatchdogDnsFailureModeEntry `
                    -Outcome $outcome `
                    -CheckResult $checkResult `
                    -Config ([pscustomobject]@{ failureMode = 'protected' }) `
                    -OpenPathRoot $TestDrive

                $result.Status | Should -Be 'CRITICAL'
                $result.Actions | Should -Be 'watchdog_ok'
                @($result.ReasonCodes) | Should -Be @('dns_proxy_down')
                $script:valveCalls | Should -Be 0
                $script:openCalls | Should -Be 0
            }
            finally {
                Stop-TestMutexHolder -Holder $holder
            }
        }

        It "does not enter when the classroom was disabled under the lock" {
            $script:modeSections = [pscustomobject]@{ IsDisabled = $true }
            $outcome = [pscustomobject]@{
                Status              = 'CRITICAL'
                Actions             = 'watchdog_ok'
                ReasonCodes         = @('dns_proxy_down')
                EnterDnsFailureMode = $true
            }
            $checkResult = [pscustomobject]@{ DnsFailureClass = 'dns_proxy_down' }

            $result = Invoke-OpenPathWatchdogDnsFailureModeEntry `
                -Outcome $outcome `
                -CheckResult $checkResult `
                -Config ([pscustomobject]@{ failureMode = 'protected' }) `
                -OpenPathRoot $TestDrive

            $result.Status | Should -Be 'CRITICAL'
            $script:valveCalls | Should -Be 0
            $script:openCalls | Should -Be 0
        }
    }
}

Describe "Protected-mode restore eligibility rule" {
    BeforeAll {
        $script:internalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        . (Join-Path $script:internalPath "EndpointPolicyState.ps1")
    }

    Context "Exhaustive transition matrix" {
        It "transition=<Transition> disabled=<Disabled> portal=<Portal> failureOpen=<FailureOpen> -> allowed=<ExpectedAllowed> reason=<ExpectedReason>" -TestCases @(
            @{ Disabled = $false; Portal = $false; FailureOpen = $false; Transition = 'Reconcile'; ExpectedAllowed = $true; ExpectedReason = ''; ExpectedReasons = @() }
            @{ Disabled = $false; Portal = $false; FailureOpen = $true; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'dns_failure_open_active'; ExpectedReasons = @('dns_failure_open_active') }
            @{ Disabled = $false; Portal = $true; FailureOpen = $false; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'captive_portal_active'; ExpectedReasons = @('captive_portal_active') }
            @{ Disabled = $false; Portal = $true; FailureOpen = $true; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'captive_portal_active'; ExpectedReasons = @('captive_portal_active', 'dns_failure_open_active') }
            @{ Disabled = $true; Portal = $false; FailureOpen = $false; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled') }
            @{ Disabled = $true; Portal = $false; FailureOpen = $true; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'dns_failure_open_active') }
            @{ Disabled = $true; Portal = $true; FailureOpen = $false; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'captive_portal_active') }
            @{ Disabled = $true; Portal = $true; FailureOpen = $true; Transition = 'Reconcile'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'captive_portal_active', 'dns_failure_open_active') }

            @{ Disabled = $false; Portal = $false; FailureOpen = $false; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $true; ExpectedReason = ''; ExpectedReasons = @() }
            @{ Disabled = $false; Portal = $false; FailureOpen = $true; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $false; ExpectedReason = 'dns_failure_open_active'; ExpectedReasons = @('dns_failure_open_active') }
            @{ Disabled = $false; Portal = $true; FailureOpen = $false; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $true; ExpectedReason = ''; ExpectedReasons = @() }
            @{ Disabled = $false; Portal = $true; FailureOpen = $true; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $false; ExpectedReason = 'dns_failure_open_active'; ExpectedReasons = @('dns_failure_open_active') }
            @{ Disabled = $true; Portal = $false; FailureOpen = $false; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled') }
            @{ Disabled = $true; Portal = $false; FailureOpen = $true; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'dns_failure_open_active') }
            @{ Disabled = $true; Portal = $true; FailureOpen = $false; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled') }
            @{ Disabled = $true; Portal = $true; FailureOpen = $true; Transition = 'ExitCaptivePortal'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'dns_failure_open_active') }

            @{ Disabled = $false; Portal = $false; FailureOpen = $false; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $true; ExpectedReason = ''; ExpectedReasons = @() }
            @{ Disabled = $false; Portal = $false; FailureOpen = $true; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $true; ExpectedReason = ''; ExpectedReasons = @() }
            @{ Disabled = $false; Portal = $true; FailureOpen = $false; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $false; ExpectedReason = 'captive_portal_active'; ExpectedReasons = @('captive_portal_active') }
            @{ Disabled = $false; Portal = $true; FailureOpen = $true; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $false; ExpectedReason = 'captive_portal_active'; ExpectedReasons = @('captive_portal_active') }
            @{ Disabled = $true; Portal = $false; FailureOpen = $false; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled') }
            @{ Disabled = $true; Portal = $false; FailureOpen = $true; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled') }
            @{ Disabled = $true; Portal = $true; FailureOpen = $false; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'captive_portal_active') }
            @{ Disabled = $true; Portal = $true; FailureOpen = $true; Transition = 'ExitDnsOpenMode'; ExpectedAllowed = $false; ExpectedReason = 'classroom_disabled'; ExpectedReasons = @('classroom_disabled', 'captive_portal_active') }
        ) {
            param($Disabled, $Portal, $FailureOpen, $Transition, $ExpectedAllowed, $ExpectedReason, $ExpectedReasons)

            $state = [pscustomobject]@{
                IsDisabled            = $Disabled
                FailOpenActive        = $Disabled
                PortalModeActive      = $Portal
                StaleFailsafeActive   = $false
                FailureModeOpenActive = $FailureOpen
                ProtectedModeEligible = (-not ($Disabled -or $Portal -or $FailureOpen))
            }

            $result = Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $state -Transition $Transition

            [bool]$result.Allowed | Should -Be $ExpectedAllowed
            $result.Transition | Should -Be $Transition
            [string]$result.Reason | Should -Be $ExpectedReason
            (@($result.BlockingReasons) -join ',') | Should -Be (@($ExpectedReasons) -join ',')
        }
    }

    Context "Edge cases" {
        It "allows restore while a stale fail-safe marker is active" {
            $state = [pscustomobject]@{
                IsDisabled            = $false
                PortalModeActive      = $false
                StaleFailsafeActive   = $true
                FailureModeOpenActive = $false
                ProtectedModeEligible = $true
            }

            (Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $state -Transition Reconcile).Allowed | Should -BeTrue
        }

        It "allows restore while the DNS failure mode is the protected control-plane valve" {
            $state = Get-OpenPathEndpointPolicyState `
                -WhitelistSections ([pscustomobject]@{ IsDisabled = $false }) `
                -PortalModeActive:$false `
                -FailureModeState ([pscustomobject]@{ mode = 'protected' })

            $state.FailureModeOpenActive | Should -BeFalse
            (Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $state -Transition Reconcile).Allowed | Should -BeTrue
        }

        It "allows restore when the policy state is null" {
            $result = Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $null -Transition Reconcile

            $result.Allowed | Should -BeTrue
            $result.Reason | Should -Be ''
            @($result.BlockingReasons).Count | Should -Be 0
        }

        It "blocks reconcile for a minimal stub that is not protected-mode eligible" {
            $result = Resolve-OpenPathProtectedModeRestoreEligibility `
                -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $false }) `
                -Transition Reconcile

            $result.Allowed | Should -BeFalse
            $result.Reason | Should -Be 'policy_ineligible'
            @($result.BlockingReasons) | Should -Be @('policy_ineligible')
        }

        It "falls back to FailOpenActive when IsDisabled is absent" {
            $result = Resolve-OpenPathProtectedModeRestoreEligibility `
                -PolicyState ([pscustomobject]@{ FailOpenActive = $true }) `
                -Transition Reconcile

            $result.Allowed | Should -BeFalse
            $result.Reason | Should -Be 'classroom_disabled'
        }
    }
}

Describe "Current endpoint policy state reader" {
    BeforeAll {
        $script:internalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        . (Join-Path $script:internalPath "EndpointPolicyState.ps1")
        . (Join-Path $script:internalPath "Common.Whitelist.Sections.ps1")

        function New-CurrentPolicyFixtureRoot {
            $root = Join-Path $TestDrive ('current-policy-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            return $root
        }
    }

    BeforeEach {
        $script:previousCurrentPolicyRoot = $script:OpenPathRoot
        $script:OpenPathRoot = $null
    }

    AfterEach {
        $script:OpenPathRoot = $script:previousCurrentPolicyRoot
    }

    Context "Fallback reader without Read-OpenPathDnsFailureModeState" {
        BeforeAll {
            Remove-Item Function:\Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue
        }

        It "detects #DESACTIVADO in the explicit root whitelist" {
            $root = New-CurrentPolicyFixtureRoot
            Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'whitelist.txt') -Value '# DESACTIVADO' -Encoding UTF8

            $state = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $root

            $state.IsDisabled | Should -BeTrue
            $state.ProtectedModeEligible | Should -BeFalse
        }

        It "detects the captive portal marker in the explicit root" {
            $root = New-CurrentPolicyFixtureRoot
            Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'captive-portal-active.json') -Value '{}' -Encoding UTF8

            $state = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $root

            $state.PortalModeActive | Should -BeTrue
            $state.ProtectedModeEligible | Should -BeFalse
        }

        It "reads DNS failure-mode marker '<Name>' with FailureModeOpenActive=<ExpectedOpen>" -TestCases @(
            @{ Name = 'open'; Content = '{"mode":"open"}'; ExpectedOpen = $true; ExpectedEligible = $false }
            @{ Name = 'protected'; Content = '{"mode":"protected"}'; ExpectedOpen = $false; ExpectedEligible = $true }
            @{ Name = 'corrupt'; Content = '{"mode":'; ExpectedOpen = $false; ExpectedEligible = $true }
            @{ Name = 'invalid mode'; Content = '{"mode":"unknown"}'; ExpectedOpen = $false; ExpectedEligible = $true }
        ) {
            param($Name, $Content, $ExpectedOpen, $ExpectedEligible)

            $root = New-CurrentPolicyFixtureRoot
            Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'dns-failure-mode.json') -Value $Content -Encoding UTF8

            $state = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $root

            $state.FailureModeOpenActive | Should -Be $ExpectedOpen
            $state.ProtectedModeEligible | Should -Be $ExpectedEligible
        }

        It "does not leak host state into an explicit OpenPathRoot" {
            $hostRoot = New-CurrentPolicyFixtureRoot
            $targetRoot = New-CurrentPolicyFixtureRoot
            Set-Content -LiteralPath (Join-Path (Join-Path $hostRoot 'data') 'whitelist.txt') -Value '# DESACTIVADO' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path (Join-Path $hostRoot 'data') 'captive-portal-active.json') -Value '{}' -Encoding UTF8
            Set-Content -LiteralPath (Join-Path (Join-Path $hostRoot 'data') 'dns-failure-mode.json') -Value '{"mode":"open"}' -Encoding UTF8
            $script:OpenPathRoot = $hostRoot

            $state = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $targetRoot

            $state.IsDisabled | Should -BeFalse
            $state.PortalModeActive | Should -BeFalse
            $state.FailureModeOpenActive | Should -BeFalse
            $state.ProtectedModeEligible | Should -BeTrue
        }
    }

    Context "With Read-OpenPathDnsFailureModeState loaded" {
        BeforeAll {
            function Read-OpenPathDnsFailureModeState {
                param([string]$OpenPathRoot = '')
                $script:readerCalls++
                $script:readerRoots += [string]$OpenPathRoot
                if ($script:readerMode) {
                    return [pscustomobject]@{ mode = $script:readerMode }
                }
                $path = Join-Path (Join-Path $OpenPathRoot 'data') 'dns-failure-mode.json'
                if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
                try {
                    $state = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    if ($state.PSObject.Properties['mode'] -and [string]$state.mode -in @('protected', 'open')) {
                        return $state
                    }
                }
                catch {
                    return $null
                }
                return $null
            }
        }

        BeforeEach {
            $script:readerCalls = 0
            $script:readerRoots = @()
            $script:readerMode = $null
        }

        It "calls the loaded reader with the explicit root" {
            $root = New-CurrentPolicyFixtureRoot
            Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'dns-failure-mode.json') -Value '{"mode":"open"}' -Encoding UTF8

            $state = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $root

            $state.FailureModeOpenActive | Should -BeTrue
            $script:readerCalls | Should -Be 1
            @($script:readerRoots) | Should -Be @($root)
        }

        It "honors an explicitly bound null FailureModeState instead of auto-reading host state" {
            $script:readerMode = 'open'

            $explicit = Get-OpenPathEndpointPolicyState `
                -WhitelistSections ([pscustomobject]@{ IsDisabled = $false }) `
                -FailureModeState $null
            $explicit.FailureModeOpenActive | Should -BeFalse
            $script:readerCalls | Should -Be 0

            $auto = Get-OpenPathEndpointPolicyState -WhitelistSections ([pscustomobject]@{ IsDisabled = $false })
            $auto.FailureModeOpenActive | Should -BeTrue
            $script:readerCalls | Should -Be 1
        }
    }
}

Describe "Protected-mode restore AST contracts" {
    BeforeAll {
        $script:windowsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

        function Get-NormalizedCommandName {
            param($CommandAst)
            $name = [string]$CommandAst.GetCommandName()
            if (-not $name) { return '' }
            return ($name -replace '^.*\\', '')
        }

        function Get-CommandTransitionValue {
            param($CommandAst)
            $elements = @($CommandAst.CommandElements)
            for ($index = 1; $index -lt $elements.Count; $index++) {
                $element = $elements[$index]
                if ($element -is [System.Management.Automation.Language.CommandParameterAst] -and
                    $element.ParameterName -eq 'Transition') {
                    if ($element.Argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                        return [string]$element.Argument.Value
                    }
                    if (($index + 1) -lt $elements.Count -and
                        $elements[$index + 1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                        return [string]$elements[$index + 1].Value
                    }
                }
            }
            return ''
        }

        function Get-ProductionWindowsPowerShellFiles {
            Get-ChildItem -LiteralPath $script:windowsRoot -Recurse -File |
                Where-Object {
                    $_.Extension -in '.ps1', '.psm1' -and
                    $_.FullName -notmatch '[\\/]tests[\\/]'
                }
        }

        function Get-FileRelativeToWindowsRoot {
            param([string]$FullName)
            return $FullName.Substring($script:windowsRoot.Length).TrimStart('\', '/').Replace('\', '/')
        }
    }

    It "calls the restore eligibility rule before ShouldProcess and every protected-mode mutation" {
        $domainsPath = Join-Path (Join-Path (Join-Path $script:windowsRoot 'lib') 'internal') 'Common.Domains.ps1'
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($domainsPath, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty

        $restoreFunction = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Restore-OpenPathProtectedMode'
            }, $true)
        $restoreFunction | Should -Not -BeNullOrEmpty

        $commands = @($restoreFunction.Body.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst]
                }, $true))

        $resolveOffset = $null
        foreach ($command in $commands) {
            if ((Get-NormalizedCommandName -CommandAst $command) -eq 'Resolve-OpenPathProtectedModeRestoreEligibility') {
                if ($null -eq $resolveOffset -or $command.Extent.StartOffset -lt $resolveOffset) {
                    $resolveOffset = $command.Extent.StartOffset
                }
            }
        }
        $resolveOffset | Should -Not -BeNullOrEmpty

        foreach ($watched in @('ShouldProcess', 'Restart-OpenPathDnsEngine', 'Set-LocalDNS', 'Set-OpenPathFirewall', 'Enable-OpenPathFirewall')) {
            foreach ($command in $commands) {
                if ((Get-NormalizedCommandName -CommandAst $command) -ne $watched) { continue }
                [int]$command.Extent.StartOffset | Should -BeGreaterThan ([int]$resolveOffset) -Because "$watched must run after the eligibility gate"
            }
        }
    }

    It "restricts exit-transition overrides to their owning modules" {
        $violations = [System.Collections.Generic.List[string]]::new()
        $seenExitCaptivePortal = 0
        $seenExitDnsOpenMode = 0

        foreach ($file in Get-ProductionWindowsPowerShellFiles) {
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
            $errors | Should -BeNullOrEmpty
            $relative = Get-FileRelativeToWindowsRoot -FullName $file.FullName
            $commands = @($ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst]
                    }, $true))
            foreach ($command in $commands) {
                $transition = Get-CommandTransitionValue -CommandAst $command
                if ($transition -notin @('ExitCaptivePortal', 'ExitDnsOpenMode')) { continue }
                $commandName = Get-NormalizedCommandName -CommandAst $command
                if ($transition -eq 'ExitCaptivePortal') {
                    $seenExitCaptivePortal++
                    if ($relative -ne 'lib/CaptivePortal.psm1') {
                        $violations.Add("${relative}: $commandName -Transition $transition")
                    }
                }
                else {
                    $seenExitDnsOpenMode++
                    $allowed = ($relative -eq 'lib/internal/DNS.ControlPlaneValve.ps1' -and $commandName -eq 'Restore-OpenPathProtectedMode') -or
                        ($relative -eq 'lib/internal/Watchdog.Runtime.ps1' -and $commandName -eq 'Resolve-OpenPathProtectedModeRestoreEligibility')
                    if (-not $allowed) {
                        $violations.Add("${relative}: $commandName -Transition $transition")
                    }
                }
            }
        }

        $seenExitCaptivePortal | Should -BeGreaterThan 0
        $seenExitDnsOpenMode | Should -BeGreaterThan 0
        @($violations) | Should -BeNullOrEmpty
    }
}
