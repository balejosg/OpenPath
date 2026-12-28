# Host-mutation guard for every block in this file. Many scenarios run the real
# Invoke-OpenPathWatchdogChecks; dot-sourcing Watchdog.Runtime.ps1 also defines the real
# reconciler next to the test, where it shadows `function global:` stubs, so a missed stub
# used to reach the host: local DNS set to 127.0.0.1, Acrylic re-registered and its start
# type changed (a hosted runner without Acrylic then loses DNS and the job hangs).
# Functions defined here sit between the tests and the global session state, so they win
# over the imported modules while a test's own stub or Pester Mock still wins over them.
BeforeAll {
    $global:OpenPathWatchdogTestHostMutations = [System.Collections.Generic.List[string]]::new()
    foreach ($mutatorName in @(
            'Set-LocalDNS', 'Restore-OriginalDNS', 'Restore-OpenPathCaptivePortalDNS',
            'Set-AcrylicServiceAutoStart', 'Ensure-AcrylicService', 'Start-AcrylicService',
            'Restart-AcrylicService', 'Stop-AcrylicService',
            'Start-OpenPathDnsEngine', 'Restart-OpenPathDnsEngine', 'Set-OpenPathDnsEngineAutoStart',
            'Update-OpenPathDnsPolicy',
            'Set-OpenPathFirewall', 'Remove-OpenPathFirewall', 'Restore-OpenPathProtectedMode',
            'Disable-OpenPathBridgeFilters', 'Set-AllBrowserPolicy'
        )) {
        $guardName = $mutatorName
        Set-Item -Path "Function:\$guardName" -Value ({
                $global:OpenPathWatchdogTestHostMutations.Add($guardName) | Out-Null
                return $true
            }.GetNewClosure())
    }
}

Describe "Watchdog Script" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

        # The aggregate suite imports DNS before this file. Keep the watchdog
        # scenarios hermetic so the local proxy probe does not read the host.
        function global:Get-OpenPathDnsProxyState {
            [PSCustomObject]@{
                State = 'listening'
                ServiceStatus = 'Running'
                ListenerPid = 0
                ListenerProcessName = 'AcrylicService'
                AcrylicInstalled = $true
            }
        }
        function global:Get-OpenPathDnsFailureClass {
            param($ProxyState, $LocalResolutionHealthy)
            return $null
        }
        if (-not (Get-Command -Name Start-ScheduledTask -ErrorAction SilentlyContinue)) {
            function global:Start-ScheduledTask { [CmdletBinding()] param($TaskName, $TaskPath) }
        }
    }

    BeforeEach {
        # The resident task stage starts stopped tasks: not on a real machine.
        Mock Start-ScheduledTask { }
    }

    Context "Module import resilience" {
        It "Uses the shared standalone bootstrap helper" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force',
                'Initialize-OpenPathScriptSession `',
                '-OpenPathRoot $OpenPathRoot',
                '-DependentModules @(''DNS'', ''Network'', ''Firewall'', ''Browser'', ''CaptivePortal'', ''AppControl'')',
                '-RequiredCommands @(',
                '-ScriptName ''Test-DNSHealth.ps1''',
                '''Sync-OpenPathFirefoxManagedExtensionPolicy''',
                '''Get-OpenPathWhitelistSectionsFromFile''',
                '''Restore-OpenPathCaptivePortalDNS'''
            )
        }

        It "accepts an explicit root and defaults relative to the script" {
            $content = Get-Content (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1") -Raw
            Assert-ContentContainsAll -Content $content -Needles @(
                'param([string]$OpenPathRoot',
                'if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {',
                '    $OpenPathRoot = Split-Path $PSScriptRoot -Parent',
                'Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot'
            )
        }

        It "preserves the script synopsis through Get-Help" {
            $help = Get-Help (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1")
            $help.Synopsis | Should -Be 'Watchdog script to verify DNS health and auto-recover'
        }
    }

    Context "Captive portal original DNS candidates" {
        BeforeAll {
            Import-OpenPathTestModules -ModuleNames @('Common')
        }

        It "Reads DNS addresses from a v3 snapshot" {
            $root = Join-Path $TestDrive 'openpath-captive-v3'
            $dataPath = Join-Path $root 'data'
            New-Item -ItemType Directory -Path $dataPath -Force | Out-Null
            ([pscustomobject]@{
                    version  = 3
                    adapters = @(
                        [pscustomobject]@{ InterfaceGuid = 'dhcp-guid'; InterfaceAlias = 'Ethernet'; InterfaceIndex = 12; Origin = 'dhcp'; ServerAddresses = @('10.0.0.53', '127.0.0.1') },
                        [pscustomobject]@{ InterfaceGuid = 'static-guid'; InterfaceAlias = 'Wi-Fi'; InterfaceIndex = 7; Origin = 'static'; ServerAddresses = @('10.0.0.54') }
                    )
                }) | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $dataPath 'original-dns.json') -Encoding UTF8

            $global:captiveSnapshotRoot = $root
            InModuleScope Common {
                $global:captiveSnapshotPreviousRoot = $script:OpenPathRoot
                $script:OpenPathRoot = $global:captiveSnapshotRoot
                $global:captiveSnapshotCandidates = @(Get-OpenPathCaptivePortalOriginalDnsCandidates)
                $script:OpenPathRoot = $global:captiveSnapshotPreviousRoot
            }

            $global:captiveSnapshotCandidates | Should -Contain '10.0.0.53'
            $global:captiveSnapshotCandidates | Should -Contain '10.0.0.54'
            $global:captiveSnapshotCandidates | Should -Not -Contain '127.0.0.1'
            Remove-Variable -Name captiveSnapshotRoot, captiveSnapshotPreviousRoot, captiveSnapshotCandidates -Scope Global -ErrorAction SilentlyContinue
        }
    }

    Context "Firefox managed extension refresh" {
        It "Refreshes only the Firefox managed extension policy without reading local blocked paths" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Sync-OpenPathFirefoxManagedExtensionPolicy',
                'Watchdog: refreshed Firefox managed extension policy'
            )
            $content | Should -Not -Match 'Set-FirefoxPolicy -BlockedPaths'
        }
    }

    Context "Watchdog task principal on localized Windows" {
        BeforeAll {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Watchdog.Runtime.ps1')
        }

        It "Accepts the invariant LocalSystem spellings without account lookup" {
            Mock ConvertTo-OpenPathWatchdogPrincipalSid { throw 'lookup not expected' }
            foreach ($userId in @('SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18', ' system ')) {
                Test-OpenPathWatchdogLocalSystemPrincipal -UserId $userId | Should -BeTrue
            }
        }

        It "Accepts a localized LocalSystem display name that resolves to S-1-5-18" {
            $script:LocalizedSystemName = 'AUTORITE NT\Syst{0}me' -f [char]0x00E8
            Mock ConvertTo-OpenPathWatchdogPrincipalSid { if ($UserId -eq $script:LocalizedSystemName) { 'S-1-5-18' } else { '' } }
            Test-OpenPathWatchdogLocalSystemPrincipal -UserId $script:LocalizedSystemName | Should -BeTrue
        }

        It "Rejects other principals" {
            Mock ConvertTo-OpenPathWatchdogPrincipalSid { 'S-1-5-21-1-2-3-1001' }
            Test-OpenPathWatchdogLocalSystemPrincipal -UserId 'alumno' | Should -BeFalse
            Test-OpenPathWatchdogLocalSystemPrincipal -UserId '' | Should -BeFalse
        }
    }

    Context "Firefox policy sync idempotence against the local GPO" {
        BeforeAll {
            $script:LibRoot = Join-Path (Join-Path $PSScriptRoot '..') 'lib'
            . (Join-Path (Join-Path $script:LibRoot 'internal') 'Watchdog.Runtime.ps1')
            Import-Module (Join-Path $script:LibRoot 'Common.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibRoot 'PolicyStore.psm1') -Force -ErrorAction Stop
            Import-Module (Join-Path $script:LibRoot 'Browser.FirefoxPolicy.psm1') -Force -ErrorAction Stop
            $script:WdKey = 'Software\Policies\Mozilla\Firefox'
            $script:WdRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-wd-" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:WdRoot -Force | Out-Null
            function script:Get-WdGptVersion {
                $text = [System.IO.File]::ReadAllText($global:WdPaths.GptIni)
                [int][regex]::Match($text, 'Version=(\d+)').Groups[1].Value
            }
        }

        AfterAll {
            Remove-Variable -Name WdPaths, WdOwner, WdLogs -Scope Global -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $script:WdRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        BeforeEach {
            $case = Join-Path $script:WdRoot ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $case 'Machine') -Force | Out-Null
            $global:WdPaths = [pscustomobject]@{
                RegistryPol = Join-Path (Join-Path $case 'Machine') 'Registry.pol'
                GptIni = Join-Path $case 'gpt.ini'
                Ledger = Join-Path $case 'policy-store-ledger.json'
            }
            $global:WdOwner = [pscustomobject]@{ Owner = 'None'; GpoName = ''; Evidence = @() }
            $global:WdLogs = New-Object System.Collections.ArrayList

            Mock Get-OpenPathLocalGpoPaths { [pscustomobject]@{ RegistryPol = $global:WdPaths.RegistryPol; GptIni = $global:WdPaths.GptIni } } -ModuleName PolicyStore
            Mock Read-OpenPathPolicyStoreLedgerText {
                if ([System.IO.File]::Exists($global:WdPaths.Ledger)) { return [System.IO.File]::ReadAllText($global:WdPaths.Ledger) }
                return $null
            } -ModuleName PolicyStore
            Mock Write-OpenPathPolicyStoreLedgerText { param([string]$Text) [System.IO.File]::WriteAllText($global:WdPaths.Ledger, $Text) } -ModuleName PolicyStore
            Mock Get-OpenPathPolicyStoreLegacyLedgerPath { Join-Path $script:WdRoot 'no-legacy-ledger.json' } -ModuleName PolicyStore
            Mock Write-OpenPathLog { } -ModuleName PolicyStore
            Mock Get-OpenPathPolicyValueOwner { $global:WdOwner } -ModuleName PolicyStore
            Mock Set-OpenPathPolicyRegistryValue { } -ModuleName PolicyStore
            Mock Get-OpenPathFirefoxManagedExtensionPolicy {
                [pscustomobject]@{ ExtensionId = 'openpath-block-monitor@openpath'; InstallUrl = 'https://openpath.example.invalid/firefox.xpi' }
            } -ModuleName Browser.FirefoxPolicy
            # The real builder creates the machine signing key in the restricted store of the test machine.
            Mock New-OpenPathFirefoxThirdPartyPolicyObject {
                [ordered]@{ schemaVersion = 1; managed = $true; killSwitch = $false; keyId = '0123456789abcdef'; publicKey = 'BAEC'; nativeHostExpected = $true; startupPolicy = [ordered]@{ policyActive = $true } }
            } -ModuleName Browser.FirefoxPolicy
            Mock Write-OpenPathLog { } -ModuleName Browser.FirefoxPolicy
            Mock Write-OpenPathLog { [void]$global:WdLogs.Add("$Level|$Message") }
            Mock Get-OpenPathPolicyValueOwner { $global:WdOwner }
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Sync-OpenPathFirefoxNetworkAutoconfig' }
            # The real guard writes to every loaded HKEY_USERS hive of the test machine.
            Mock Sync-OpenPathFirefoxNativeHostUserGuard { $true }
        }

        It "Pins the native host of every user from the modules the watchdog loads" {
            # Only Browser.psm1 is imported, as in Test-DNSHealth.ps1: a missing re-export
            # makes the Get-Command guard skip the pinning without any warning.
            Import-Module (Join-Path $script:LibRoot 'Browser.psm1') -Force -Global -ErrorAction Stop
            Mock Sync-OpenPathFirefoxManagedExtensionPolicy { [pscustomobject]@{ Changed = $false } }

            Invoke-OpenPathWatchdogFirefoxPolicySync

            Should -Invoke Sync-OpenPathFirefoxNativeHostUserGuard -Times 1 -Exactly -ParameterFilter {
                $ManifestPath -like '*whitelist_native_host.json'
            }
        }

        It "Only the first of two watchdog cycles bumps the GPO version" {
            Invoke-OpenPathWatchdogFirefoxPolicySync
            $versionAfterFirst = Get-WdGptVersion
            $bytesAfterFirst = [System.IO.File]::ReadAllBytes($global:WdPaths.RegistryPol)
            # One bump per managed value: ExtensionSettings, the 3rdparty signed-policy anchor,
            # DisableSafeMode and BlockAboutConfig.
            $versionAfterFirst | Should -Be 4

            Invoke-OpenPathWatchdogFirefoxPolicySync

            Get-WdGptVersion | Should -Be $versionAfterFirst
            ([System.IO.File]::ReadAllBytes($global:WdPaths.RegistryPol) -join ',') | Should -Be ($bytesAfterFirst -join ',')
        }

        It "Owner change to DomainGpo warns once" {
            Invoke-OpenPathWatchdogFirefoxPolicySync
            $global:WdLogs.Clear()
            $global:WdOwner = [pscustomobject]@{ Owner = 'DomainGpo'; GpoName = 'School Browser Policy'; Evidence = @() }

            Invoke-OpenPathWatchdogFirefoxPolicySync
            Invoke-OpenPathWatchdogFirefoxPolicySync

            $warns = @($global:WdLogs | Where-Object { $_ -like 'WARN|*DomainGpo*School Browser Policy*' })
            $warns.Count | Should -Be 1
            Get-OpenPathPolicyStoreLastOwner -Key $script:WdKey -ValueName 'ExtensionSettings' | Should -Be 'DomainGpo'
        }

        It "Logs a refresh only on cycles that rewrite something" {
            $programFiles = Join-Path $script:WdRoot ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $programFiles 'Mozilla Firefox') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path (Join-Path $programFiles 'Mozilla Firefox') 'firefox.exe'), '')
            # Built like the product path; .NET file APIs then resolve it identically on every platform.
            $policiesPath = "$programFiles\Mozilla Firefox\distribution\policies.json"
            $global:WdMirrorChanged = $false
            Mock Set-OpenPathPolicyRegistryValue { $global:WdMirrorChanged } -ModuleName PolicyStore
            $previousProgramFiles = $env:ProgramFiles
            $previousProgramFilesX86 = ${env:ProgramFiles(x86)}
            try {
                $env:ProgramFiles = $programFiles
                ${env:ProgramFiles(x86)} = Join-Path $script:WdRoot 'no-x86'
                $refreshed = { @($global:WdLogs | Where-Object { $_ -like '*Watchdog: refreshed Firefox managed extension policy*' }).Count }

                Invoke-OpenPathWatchdogFirefoxPolicySync
                (& $refreshed) | Should -Be 1
                $written = [System.IO.File]::ReadAllText($policiesPath)
                $old = [datetime]::new(2020, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
                [System.IO.File]::SetLastWriteTimeUtc($policiesPath, $old)

                Invoke-OpenPathWatchdogFirefoxPolicySync
                (& $refreshed) | Should -Be 1
                [System.IO.File]::GetLastWriteTimeUtc($policiesPath) | Should -Be $old

                [System.IO.File]::WriteAllText($policiesPath, '{"policies":{}}')
                Invoke-OpenPathWatchdogFirefoxPolicySync
                (& $refreshed) | Should -Be 2
                [System.IO.File]::ReadAllText($policiesPath) | Should -BeExactly $written

                $global:WdMirrorChanged = $true
                Invoke-OpenPathWatchdogFirefoxPolicySync
                (& $refreshed) | Should -Be 3
            }
            finally {
                $env:ProgramFiles = $previousProgramFiles
                ${env:ProgramFiles(x86)} = $previousProgramFilesX86
                Remove-Variable -Name WdMirrorChanged -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Does not throw out of the watchdog when the owner lookup fails" {
            Mock Get-OpenPathPolicyValueOwner { throw 'rsop unavailable' }
            { Invoke-OpenPathWatchdogFirefoxPolicySync } | Should -Not -Throw
        }
    }

    Context "SSE listener monitoring" {
        It "Checks and restarts SSE listener task" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'OpenPath-SSE',
                'Start-ScheduledTask -TaskName "OpenPath-SSE"'
            )
        }

        It "Checks and restarts the resident runtime dependency worker task" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'OpenPath-RuntimeDependencyWorker',
                '$issues += "Runtime dependency worker not running"',
                'Start-ScheduledTask -TaskName "OpenPath-RuntimeDependencyWorker"'
            )
        }
    }

    Context "AppControl repair" {
        It "Reconciles the restricted group with CreateIfMissing when AppControl is enabled" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "'Sync-OpenPathRestrictedGroup'",
                'Sync-OpenPathRestrictedGroup -CreateIfMissing $true'
            )
        }

        It "Repairs AppControl with the intent's mode, browsers, profile and catalog" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $global:opRepairArguments = $null
            function global:Write-OpenPathLog {}
            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth {
                [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
            }
            function global:Set-OpenPathNonAdminAppControl {
                param($OpenPathRoot, $Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog)
                $global:opRepairArguments = [pscustomobject]@{
                    Mode     = $Mode
                    Browsers = @($ApprovedBrowsers)
                    Profile  = $Profile
                    Catalog  = $ApplicationCatalog
                }
                return $false
            }

            try {
                $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
                $config = [pscustomobject]@{
                    enableNonAdminAppControl   = $true
                    nonAdminAppControlMode     = 'AuditOnly'
                    approvedStudentBrowsers    = @('Firefox', 'Edge')
                    appControlProfile          = 'StrictApplicationAllowlist'
                    approvedApplicationCatalog = $catalog
                    appControlCommitState      = 'committed'
                    activeAppControlProfile    = 'StrictApplicationAllowlist'
                }

                $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

                $global:opRepairArguments.Mode | Should -Be 'AuditOnly'
                @($global:opRepairArguments.Browsers) | Should -Be @('Firefox', 'Edge')
                $global:opRepairArguments.Profile | Should -Be 'StrictApplicationAllowlist'
                $global:opRepairArguments.Catalog | Should -Be $catalog
                $result.Issues | Should -Contain 'AppControl repair failed; policy is not active in AuditOnly mode'
            }
            finally {
                Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Variable -Name opRepairArguments -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Forwards opt-in MSI and DLL enforcement flags to AppControl repair (Msi=<Msi>, Dll=<Dll>)" -TestCases @(
            @{ Msi = $true; Dll = $false }
            @{ Msi = $false; Dll = $true }
        ) {
            param($Msi, $Dll)
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $global:opRepairEnforcement = $null
            function global:Write-OpenPathLog {}
            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth {
                [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
            }
            function global:Set-OpenPathNonAdminAppControl {
                param($OpenPathRoot, $Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications, [bool]$EnforceMsiRules, [bool]$EnforceDllRules)
                $global:opRepairEnforcement = [pscustomobject]@{
                    Msi   = [bool]$EnforceMsiRules
                    Dll   = [bool]$EnforceDllRules
                    Bound = $PSBoundParameters
                }
                return $false
            }

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl   = $true
                    nonAdminAppControlMode     = 'Enforced'
                    appControlProfile          = 'ManagedBrowserCompatibility'
                    appControlMsiRulesEnabled = $Msi
                    appControlDllRulesEnabled = $Dll
                    appControlCommitState      = 'committed'
                    activeAppControlProfile    = 'ManagedBrowserCompatibility'
                }

                $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

                $global:opRepairEnforcement | Should -Not -BeNullOrEmpty
                $global:opRepairEnforcement.Msi | Should -Be $Msi
                $global:opRepairEnforcement.Dll | Should -Be $Dll
                $global:opRepairEnforcement.Bound.ContainsKey('EnforceMsiRules') | Should -BeTrue
                $global:opRepairEnforcement.Bound.ContainsKey('EnforceDllRules') | Should -BeTrue
                $result.Issues | Should -Contain 'AppControl repair failed; policy is not active in Enforced mode'
            }
            finally {
                Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Variable -Name opRepairEnforcement -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Passes DiagnosticStatusPath to repair, logs sanitized failure diagnostics, and removes them after verified recovery" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $global:opDiagnosticLogs = [System.Collections.Generic.List[string]]::new()
            $global:opDiagnosticPath = ''
            $global:opDiagnosticHealthCalls = 0
            $global:opDiagnosticHealthyAfterRepair = $false
            function global:Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') [void]$global:opDiagnosticLogs.Add("$Level|$Message") }
            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth {
                $global:opDiagnosticHealthCalls++
                if ($global:opDiagnosticHealthCalls -eq 1 -or -not $global:opDiagnosticHealthyAfterRepair) {
                    return [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
                }
                return [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
            }
            function global:Set-OpenPathNonAdminAppControl {
                param($OpenPathRoot, $Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications, $DiagnosticStatusPath)
                $global:opDiagnosticPath = [string]$DiagnosticStatusPath
                if ($DiagnosticStatusPath) {
                    [IO.Directory]::CreateDirectory((Split-Path -Parent $DiagnosticStatusPath)) | Out-Null
                    [ordered]@{
                        Substep = 'validation'
                        ReasonCodes = @('appcontrol_effective_policy_absent')
                        RollbackAttempted = $true
                        RollbackSucceeded = $false
                    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $DiagnosticStatusPath -Encoding UTF8
                }
                return $global:opDiagnosticHealthyAfterRepair
            }

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    appControlProfile = 'ManagedBrowserCompatibility'
                    appControlCommitState = 'committed'
                    installState = 'complete'
                }
                $failureRoot = Join-Path $TestDrive ('repair-diagnostic-failure-' + [guid]::NewGuid().ToString('N'))
                $failure = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $failureRoot
                $failure.Healthy | Should -BeFalse
                $failure.ReasonCodes | Should -Contain 'appcontrol_repair_failed'
                $global:opDiagnosticPath | Should -Be (Join-Path (Join-Path $failureRoot 'data') 'appcontrol-watchdog-repair-diagnostic.json')
                Test-Path -LiteralPath $global:opDiagnosticPath -PathType Leaf | Should -BeTrue
                $diagnosticLog = @($global:opDiagnosticLogs | Where-Object { $_ -like 'ERROR|Watchdog: AppControl repair diagnostic*' })
                $diagnosticLog.Count | Should -Be 1
                $diagnosticLog[0] | Should -Match 'substep=validation'
                $diagnosticLog[0] | Should -Match 'reasonCodes=appcontrol_effective_policy_absent'
                $diagnosticLog[0] | Should -Match 'rollbackAttempted=True'
                $diagnosticLog[0] | Should -Match 'rollbackSucceeded=False'

                $global:opDiagnosticLogs.Clear()
                $global:opDiagnosticPath = ''
                $global:opDiagnosticHealthCalls = 0
                $global:opDiagnosticHealthyAfterRepair = $true
                $successRoot = Join-Path $TestDrive ('repair-diagnostic-success-' + [guid]::NewGuid().ToString('N'))
                $success = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $successRoot
                $success.Healthy | Should -BeTrue
                $global:opDiagnosticPath | Should -Not -BeNullOrEmpty
                Test-Path -LiteralPath $global:opDiagnosticPath -PathType Leaf | Should -BeFalse
                @($global:opDiagnosticLogs | Where-Object { $_ -like 'INFO|Watchdog: AppControl repair verified*' }).Count | Should -BeGreaterThan 0
            }
            finally {
                Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Variable -Name opDiagnosticLogs, opDiagnosticPath, opDiagnosticHealthCalls, opDiagnosticHealthyAfterRepair -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Logs pending recovery journal details without clearing the journal" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $global:opPendingRecoveryLogs = [System.Collections.Generic.List[string]]::new()
            $global:opPendingRecoveryArchiveCalled = $false
            function global:Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') [void]$global:opPendingRecoveryLogs.Add("$Level|$Message") }
            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') } }
            function global:Get-OpenPathAppControlPendingRecovery {
                param([string]$OpenPathRoot)
                return @([pscustomobject]@{
                        TransactionId = 'tx-123'
                        State = 'recovery-required'
                        ReasonCodes = @('appcontrol_recovery_required', 'appcontrol_rollback_verification_failed', 'bad code')
                    })
            }
            function global:Invoke-OpenPathAppControlRecovery { param([string]$OpenPathRoot) return $false }
            function global:Move-OpenPathAppControlPendingRecoveryToArchive {
                param($OpenPathRoot, $TransactionIds, $Reason)
                $global:opPendingRecoveryArchiveCalled = $true
                throw 'must not archive during watchdog health'
            }
            function global:Set-OpenPathNonAdminAppControl { throw 'must not repair while transition is blocked' }

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    appControlProfile = 'ManagedBrowserCompatibility'
                    appControlCommitState = 'committed'
                    installState = 'complete'
                }
                $root = Join-Path $TestDrive ('pending-recovery-log-' + [guid]::NewGuid().ToString('N'))
                $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $root

                $result.Healthy | Should -BeFalse
                $result.ReasonCodes | Should -Contain 'appcontrol_recovery_required'
                $result.Issues | Should -Contain 'AppControl transition is incomplete; repair is deferred'
                $global:opPendingRecoveryArchiveCalled | Should -BeFalse
                @($global:opPendingRecoveryLogs | Where-Object { $_ -match 'source=pending_recovery' }).Count | Should -BeGreaterThan 0
                $detailLogs = @($global:opPendingRecoveryLogs | Where-Object { $_ -like 'WARN|Watchdog: AppControl pending recovery*' })
                $detailLogs.Count | Should -Be 1
                $detailLogs[0] | Should -Match 'transaction=tx-123'
                $detailLogs[0] | Should -Match 'state=recovery-required'
                $detailLogs[0] | Should -Match 'appcontrol_recovery_required'
                $detailLogs[0] | Should -Match 'appcontrol_rollback_verification_failed'
                $detailLogs[0] | Should -Not -Match 'bad code'
            }
            finally {
                Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Get-OpenPathAppControlPendingRecovery, Function:\Invoke-OpenPathAppControlRecovery, Function:\Move-OpenPathAppControlPendingRecoveryToArchive, Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Variable -Name opPendingRecoveryLogs, opPendingRecoveryArchiveCalled -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Emits health issues and does not swallow failure when Set-OpenPathNonAdminAppControl returns false" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup {
                param([string]$Name)
                [pscustomobject]@{ Name = 'OpenPath-Restricted' }
            }
            function global:Test-OpenPathNonAdminAppControlActive {
                param($Mode, $ApprovedBrowsers)
                return $false
            }
            function global:Set-OpenPathNonAdminAppControl {
                param($OpenPathRoot, $Mode, $ApprovedBrowsers)
                return $false
            }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'AppControl repair failed; policy is not active in Enforced mode'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'AppControl repair failed'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-DNSResolution -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount -ErrorAction SilentlyContinue
                Remove-Item Function:\Reset-WatchdogFailCount -ErrorAction SilentlyContinue
                Remove-Item Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Surfaces health issue when required OpenPath-Restricted group is missing and cannot be recreated" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup {
                param([string]$Name)
                throw "Group not found"
            }
            function global:Sync-OpenPathRestrictedGroup {
                param([bool]$CreateIfMissing)
                return $false
            }
            function global:Test-OpenPathNonAdminAppControlActive {
                param($Mode, $ApprovedBrowsers)
                return $true
            }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'OpenPath-Restricted local group is absent'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'OpenPath-Restricted group missing'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
                Remove-Item Function:\Sync-OpenPathRestrictedGroup -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-DNSResolution -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount -ErrorAction SilentlyContinue
                Remove-Item Function:\Reset-WatchdogFailCount -ErrorAction SilentlyContinue
                Remove-Item Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Surfaces health issue and degraded status when group exists but membership sync returns false" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $false }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'OpenPath-Restricted group membership reconciliation failed'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'OpenPath-Restricted group membership reconciliation failed'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Surfaces health issue and degraded status when group exists but membership sync throws" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) throw 'access denied syncing group' }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'OpenPath-Restricted group membership reconciliation failed'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'OpenPath-Restricted group membership reconciliation failed'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Reports HEALTHY when membership sync succeeds and policy is valid" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            Mock Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Get-NetAdapter {
                [CmdletBinding()]
                param()
                [pscustomobject]@{
                    Name = 'OpenPath-test-adapter'
                    Status = 'Up'
                    ifIndex = 1
                }
            }
            function global:Get-DnsClientServerAddress {
                [CmdletBinding()]
                param(
                    [int]$AddressFamily,
                    [int]$InterfaceIndex
                )
                [pscustomobject]@{ ServerAddresses = @('127.0.0.1') }
            }
            function global:Get-Service { param($DisplayName) return [pscustomobject]@{ Status = 'Running' } }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                    enableIntegrityChecks = $false
                    appControlCommitState = 'committed'
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Not -Contain 'OpenPath-Restricted group membership reconciliation failed'
                $checkResult.Issues | Should -Not -Contain 'OpenPath-Restricted local group is absent'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'HEALTHY' -Because ($checkResult | ConvertTo-Json -Depth 5)
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Get-Service, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-NetAdapter, Function:\Get-DnsClientServerAddress -ErrorAction SilentlyContinue
            }
        }

        It "Surfaces the compiled native host reason code in the watchdog health result (Phase 8)" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            Mock Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Get-OpenPathFirefoxNativeHostCompiledHealth {
                param($Config)
                [pscustomobject]@{
                    BoundaryActive  = $true
                    ReasonCode      = 'native_host_smart_app_control_blocked'
                    UsesCompiledHost = $false
                    CompiledHealthy = $false
                }
            }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.ReasonCodes | Should -Contain 'native_host_smart_app_control_blocked'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathFirefoxNativeHostCompiledHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Reports smart_app_control_enforced even while the host works, only with the boundary active and SAC enforced (Phase 8e E3)" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            Mock Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Get-OpenPathFirefoxNativeHostCompiledHealth {
                param($Config)
                [pscustomobject]@{
                    BoundaryActive   = $true
                    ReasonCode       = ''
                    UsesCompiledHost = $true
                    CompiledHealthy  = $true
                }
            }
            function global:Get-OpenPathSmartAppControlState {
                [pscustomobject]@{ State = 'enforcement'; VerifiedAndReputableState = 1; ActiveIntegrityPolicyCount = 0; BlockingUnsignedBinaries = $true }
            }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'
                $checkResult.ReasonCodes | Should -Contain 'smart_app_control_enforced'

                # SAC evaluation is not enforcement: no code.
                function global:Get-OpenPathSmartAppControlState {
                    [pscustomobject]@{ State = 'evaluation'; VerifiedAndReputableState = 2; ActiveIntegrityPolicyCount = 0; BlockingUnsignedBinaries = $false }
                }
                $evaluationResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'
                $evaluationResult.ReasonCodes | Should -Not -Contain 'smart_app_control_enforced'

                # Without the classroom boundary the code is not reported.
                function global:Get-OpenPathSmartAppControlState {
                    [pscustomobject]@{ State = 'enforcement'; VerifiedAndReputableState = 1; ActiveIntegrityPolicyCount = 0; BlockingUnsignedBinaries = $true }
                }
                $openConfig = [pscustomobject]@{
                    enableNonAdminAppControl = $false
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $openResult = Invoke-OpenPathWatchdogChecks `
                    -Config $openConfig `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'
                $openResult.ReasonCodes | Should -Not -Contain 'smart_app_control_enforced'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathFirefoxNativeHostCompiledHealth, Function:\Get-OpenPathSmartAppControlState -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Surfaces AppControl effective policy invalid when repair returns true but effective verification returns false" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_invalid') } }
            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $false }
            function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'AppControl effective policy invalid'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'AppControl effective policy invalid'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Surfaces uncommitted issue when appControlCommitState is pending" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $false }
            function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers) return $false }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    appControlCommitState = 'pending'
                    approvedStudentBrowsers = @('Firefox')
                    enableIntegrityChecks = $false
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'AppControl commit state is uncommitted (pending)'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'AppControl uncommitted'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Pending commitState with successful repair commits commitState but leaves installState installing" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $testRoot = Join-Path $TestDrive "watchdog-commit-test-$([guid]::NewGuid().ToString('N'))"
            $dataDir = Join-Path $testRoot "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"

            $initialConfig = [ordered]@{
                enableNonAdminAppControl = $true
                nonAdminAppControlMode = 'Enforced'
                appControlCommitState = 'pending'
                installState = 'installing'
                approvedStudentBrowsers = @('Firefox')
                enableIntegrityChecks = $false
            }
            $initialConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathWatchdogTaskHealth { param($OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            $global:opWatchdogCommitCalls = 0
            function global:Set-OpenPathAppControlCommittedConfig {
                param($OpenPathRoot, $Profile, $Mode, $TransactionId, $Config)
                $global:opWatchdogCommitCalls++
                if ($Config) {
                    if ($Config.PSObject.Properties['appControlCommitState']) { $Config.appControlCommitState = 'committed' }
                    else { $Config | Add-Member -NotePropertyName appControlCommitState -NotePropertyValue 'committed' -Force }
                    if ($Config.PSObject.Properties['activeAppControlProfile']) { $Config.activeAppControlProfile = $Profile }
                    else { $Config | Add-Member -NotePropertyName activeAppControlProfile -NotePropertyValue $Profile -Force }
                }
            }

            try {
                $configObj = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $configObj `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot $testRoot `
                    -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')

                $configObj.appControlCommitState | Should -Be 'committed'
                $configObj.installState | Should -Be 'installing'
                $global:opWatchdogCommitCalls | Should -Be 1

                $checkResult.Issues | Should -Contain 'Installation incomplete (state: installing)'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Set-OpenPathNonAdminAppControl, Function:\Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue
                Remove-Variable -Name opWatchdogCommitCalls -Scope Global -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Committed appControl with installing installState reports degraded status" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    appControlCommitState = 'committed'
                    installState = 'installing'
                    approvedStudentBrowsers = @('Firefox')
                    enableIntegrityChecks = $false
                }
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $config `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot 'C:\OpenPath' `
                    -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                $checkResult.Issues | Should -Contain 'Installation incomplete (state: installing)'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $config `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails-degraded.txt') `
                    -OpenPathRoot 'C:\OpenPath'

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Legacy config without appControlCommitState migrates to committed when group and boundary are active" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $testRoot = Join-Path $TestDrive "watchdog-legacy-test-$([guid]::NewGuid().ToString('N'))"
            $dataDir = Join-Path $testRoot "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"

            $initialConfig = [ordered]@{
                enableNonAdminAppControl = $true
                nonAdminAppControlMode = 'Enforced'
                approvedStudentBrowsers = @('Firefox')
                enableIntegrityChecks = $false
            }
            $initialConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

            function global:Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Write-OpenPathLog {}

            $global:opWatchdogCommitCalls = 0
            function global:Set-OpenPathAppControlCommittedConfig {
                param($OpenPathRoot, $Profile, $Mode, $TransactionId, $Config)
                $global:opWatchdogCommitCalls++
                if ($Config) {
                    if ($Config.PSObject.Properties['appControlCommitState']) { $Config.appControlCommitState = 'committed' }
                    else { $Config | Add-Member -NotePropertyName appControlCommitState -NotePropertyValue 'committed' -Force }
                    if ($Config.PSObject.Properties['activeAppControlProfile']) { $Config.activeAppControlProfile = $Profile }
                    else { $Config | Add-Member -NotePropertyName activeAppControlProfile -NotePropertyValue $Profile -Force }
                }
            }

            try {
                $configObj = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $configObj `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot $testRoot `
                    -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')

                $configObj.appControlCommitState | Should -Be 'committed'
                $configObj.PSObject.Properties['installState'] | Should -BeNullOrEmpty
                $global:opWatchdogCommitCalls | Should -Be 1
            }
            finally {
                Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue
                Remove-Variable -Name opWatchdogCommitCalls -Scope Global -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It "Legacy config without appControlCommitState and missing boundary reports degraded status and remains uncommitted" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath

            $testRoot = Join-Path $TestDrive "watchdog-legacy-missing-boundary-$([guid]::NewGuid().ToString('N'))"
            $dataDir = Join-Path $testRoot "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"

            $initialConfig = [ordered]@{
                enableNonAdminAppControl = $true
                nonAdminAppControlMode = 'Enforced'
                approvedStudentBrowsers = @('Firefox')
                enableIntegrityChecks = $false
            }
            $initialConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

            function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
            function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $false }
            function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers) return $false }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $configObj = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config $configObj `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot $testRoot `
                    -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')

                $savedConfig = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
                $savedConfig.PSObject.Properties['appControlCommitState'] | Should -BeNullOrEmpty
                $savedConfig.PSObject.Properties['installState'] | Should -BeNullOrEmpty

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config $configObj `
                    -Issues $checkResult.Issues `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $testRoot 'data\fails.txt') `
                    -OpenPathRoot $testRoot

                $outcome.Status | Should -Be 'DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Open classroom posture repair" {
        It "repairs a disabled classroom from the fail-open branch, reports the reopen, and never for an enabled classroom, portal mode or a DNS failure mode" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath
            . (Join-Path (Split-Path $helperPath -Parent) 'Common.Whitelist.Sections.ps1')

            $testRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $testRoot 'data') -Force | Out-Null
            $whitelistPath = Join-Path $testRoot 'data\whitelist.txt'
            $global:OpenPathPostureRepairCalls = 0
            $global:OpenPathPostureRepairResult = [pscustomobject]@{ Repaired = $true; Skipped = $false; Reason = 'open_classroom_reopened' }
            $global:OpenPathPostureFailureMode = $null

            # Local, not global: the runtime dot-sourced above defines the real one in this scope.
            function Invoke-OpenPathOpenClassroomPostureRepair {
                param($Config, $OpenPathRoot)
                $global:OpenPathPostureRepairCalls++
                return $global:OpenPathPostureRepairResult
            }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot = '') return $global:OpenPathPostureFailureMode }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathCaptivePortalMarker { return $null }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $false }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{ enableNonAdminAppControl = $false }
                $invoke = {
                    param([bool]$Portal)
                    Invoke-OpenPathWatchdogChecks `
                        -Config $config `
                        -PortalModeActive $Portal `
                        -CaptiveState 'Direct' `
                        -OpenPathRoot $testRoot `
                        -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')
                }

                # Enabled classroom: the repair is never called.
                Set-Content -LiteralPath $whitelistPath -Value "## WHITELIST`nexample.org"
                $enabled = & $invoke $false
                $global:OpenPathPostureRepairCalls | Should -Be 0
                $enabled.ReasonCodes | Should -Not -Contain 'open_classroom_reopened'

                # Disabled classroom: the repair runs and its success is a reason code.
                Set-Content -LiteralPath $whitelistPath -Value "## WHITELIST`nexample.org`n#DESACTIVADO"
                $disabled = & $invoke $false
                $global:OpenPathPostureRepairCalls | Should -Be 1
                $disabled.FailOpenActive | Should -BeTrue
                $disabled.ReasonCodes | Should -Contain 'open_classroom_reopened'

                # A repair that did not happen adds no code.
                $global:OpenPathPostureRepairResult = [pscustomobject]@{ Repaired = $false; Skipped = $true; Reason = 'streak_recorded' }
                $skipped = & $invoke $false
                $global:OpenPathPostureRepairCalls | Should -Be 2
                $skipped.ReasonCodes | Should -Not -Contain 'open_classroom_reopened'

                # Portal mode and a DNS failure mode never reach the repair.
                $global:OpenPathPostureRepairResult = [pscustomobject]@{ Repaired = $true; Skipped = $false; Reason = 'open_classroom_reopened' }
                $portal = & $invoke $true
                $global:OpenPathPostureRepairCalls | Should -Be 2
                $portal.ReasonCodes | Should -Not -Contain 'open_classroom_reopened'

                $global:OpenPathPostureFailureMode = [pscustomobject]@{ mode = 'open' }
                $failureMode = & $invoke $false
                $global:OpenPathPostureRepairCalls | Should -Be 2
                $failureMode.ReasonCodes | Should -Not -Contain 'open_classroom_reopened'

                # The stale-whitelist fail-safe deliberately re-arms protection: no repair.
                $global:OpenPathPostureFailureMode = $null
                $staleMarker = Join-Path $testRoot 'data\stale-failsafe-state.json'
                Set-Content -LiteralPath $staleMarker -Value '{}'
                $stale = & $invoke $false
                $global:OpenPathPostureRepairCalls | Should -Be 2
                $stale.ReasonCodes | Should -Not -Contain 'open_classroom_reopened'
                Remove-Item -LiteralPath $staleMarker -Force

                # A repair that throws must not break the watchdog cycle.
                $global:OpenPathPostureFailureMode = $null
                function Invoke-OpenPathOpenClassroomPostureRepair { param($Config, $OpenPathRoot) throw 'boom' }
                { & $invoke $false } | Should -Not -Throw
            }
            finally {
                Remove-Item Function:\Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState, Function:\Get-OpenPathCaptivePortalMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
                Remove-Variable -Name OpenPathPostureRepairCalls, OpenPathPostureRepairResult, OpenPathPostureFailureMode -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "treats disabled, then enabled, then disabled again as a new streak and only records it" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath
            . (Join-Path (Split-Path $helperPath -Parent) 'Common.Whitelist.Sections.ps1')

            $testRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $testRoot 'data') -Force | Out-Null
            $whitelistPath = Join-Path $testRoot 'data\whitelist.txt'
            $streakPath = Join-Path $testRoot 'data\open-classroom-posture-streak.txt'
            $global:OpenPathPostureRepairPlanCalls = 0
            $global:OpenPathPostureWhitelistPath = $whitelistPath

            # Local (not global) so they override the real ones the runtime defined here.
            function Get-OpenPathOpenClassroomPosture {
                $sections = Get-OpenPathWhitelistSectionsFromFile -Path $global:OpenPathPostureWhitelistPath
                $disabled = [bool]$sections.IsDisabled
                [pscustomobject]@{
                    ClassroomDisabled = $disabled
                    PortalModeActive  = $false
                    FirewallActive    = $disabled
                    DnsPinned         = $false
                    Findings          = $(if ($disabled) { @('open_classroom_firewall_active') } else { @() })
                }
            }
            # counts only the reopen (FailOpen) plan; the watchdog runs other plans for an enabled classroom
            function Invoke-OpenPathEndpointStateRepairPlan { param($Plan, $Config, $BlockedPaths) if ([string]$Plan.Mode -eq 'FailOpen') { $global:OpenPathPostureRepairPlanCalls++ } }
            function Enter-OpenPathAgentUpdateLock { param([int]$TimeoutMilliseconds = 0) [pscustomobject]@{ Acquired = $true; Mutex = $null } }
            function Exit-OpenPathAgentUpdateLock { param($Lock) }
            # The real whitelist update mutex is machine-wide: a live agent on a self-hosted
            # runner could hold it, so this test never touches it.
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot = '') return $null }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathCaptivePortalMarker { return $null }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $false }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            try {
                $config = [pscustomobject]@{ enableNonAdminAppControl = $false }
                $invoke = {
                    Invoke-OpenPathWatchdogChecks `
                        -Config $config `
                        -PortalModeActive $false `
                        -CaptiveState 'Direct' `
                        -OpenPathRoot $testRoot `
                        -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')
                }

                Set-Content -LiteralPath $whitelistPath -Value "## WHITELIST`nexample.org`n#DESACTIVADO"
                $first = & $invoke
                $global:OpenPathPostureRepairPlanCalls | Should -Be 0
                Test-Path -LiteralPath $streakPath | Should -BeTrue

                # Re-enabled: the watchdog clears the streak even though it no longer
                # reaches the repair.
                Set-Content -LiteralPath $whitelistPath -Value "## WHITELIST`nexample.org"
                & $invoke | Out-Null
                Test-Path -LiteralPath $streakPath | Should -BeFalse

                # Disabled again: a new streak, not the continuation of the old one.
                Set-Content -LiteralPath $whitelistPath -Value "## WHITELIST`nexample.org`n#DESACTIVADO"
                $again = & $invoke
                $global:OpenPathPostureRepairPlanCalls | Should -Be 0
                $again.ReasonCodes | Should -Not -Contain 'open_classroom_reopened'
                Test-Path -LiteralPath $streakPath | Should -BeTrue

                # The next consecutive cycle does repair.
                $third = & $invoke
                $global:OpenPathPostureRepairPlanCalls | Should -Be 1
                $third.ReasonCodes | Should -Not -Contain 'open_classroom_firewall_active'
            }
            finally {
                Remove-Item Function:\Read-OpenPathDnsFailureModeState, Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathCaptivePortalMarker, Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
                Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
                Remove-Variable -Name OpenPathPostureRepairPlanCalls, OpenPathPostureWhitelistPath -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Captive portal detection" {
        It "Defines admin-only captive portal recovery script with bounded queue processing" {
            $scriptPath = (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Recover-CaptivePortal.ps1")
            $leafPath = (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            $content = Get-Content $scriptPath -Raw
            $leafContent = Get-Content $leafPath -Raw

            # Shim contract: admin task, standard bootstrap, harness-patchable
            # state probe, delegation to the runner leaf.
            Assert-ContentContainsAll -Content $content -Needles @(
                '#Requires -RunAsAdministrator',
                'Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force',
                "-DependentModules @('DNS', 'Firewall', 'CaptivePortal')",
                'CaptivePortal.RecoveryRunner.ps1',
                'function Get-OpenPathCaptivePortalRecoveryState',
                'Test-OpenPathCaptivePortalState -TimeoutSec 3',
                'Invoke-OpenPathCaptivePortalRecoveryQueue -OpenPathRoot $OpenPathRoot'
            )

            # Runner-leaf contract: everything that used to be pinned in the script body.
            Assert-ContentContainsAll -Content $leafContent -Needles @(
                'Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryQueue',
                'Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryResult',
                'Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryProgress',
                'Get-OpenPathCaptivePortalRecoveryRequests',
                'Invoke-OpenPathCaptivePortalAuthenticatedRestore',
                'Invoke-OpenPathCaptivePortalRecoveryRequest',
                'Write-OpenPathCaptivePortalRecoveryProgress',
                '$MaxRequestAgeSeconds = 60',
                '$RecentSuccessSeconds = 30',
                'createdAtUtc',
                '''request-read''',
                '''state-probe''',
                '''enable''',
                '''disable''',
                '''write-result''',
                '''error''',
                'Update-OpenPathCaptivePortalObservation -DetectedState Portal',
                'Enable-OpenPathCaptivePortalMode -State Portal -PortalRecoveryDomains',
                'Disable-OpenPathCaptivePortalMode',
                '$operation',
                '''open''',
                '''reconcile''',
                '''Authenticated''',
                'portalModeActive',
                'ConvertTo-Json -Depth 6'
            )

            foreach ($body in @($content, $leafContent)) {
                $body | Should -Not -Match 'captive-portal-recovery-fixture-state\.json'
                $body | Should -Not -Match 'direct-runner-captive-portal-navigation'
                $body | Should -Not -Match 'Get-OpenPathCaptivePortalRecoveryFixtureState'
            }
        }

        It "Orders recovery observation before enabling portal mode and never uses stale DNS rollback" {
            $leafPath = (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            $leafContent = Get-Content $leafPath -Raw
            $scriptContent = Get-Content ((Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Recover-CaptivePortal.ps1")) -Raw

            $leafContent.IndexOf('Update-OpenPathCaptivePortalObservation -DetectedState Portal') |
                Should -BeLessThan $leafContent.IndexOf('Enable-OpenPathCaptivePortalMode -State Portal')
            $leafContent | Should -Not -Match 'Restore-OriginalDNS'
            $scriptContent | Should -Not -Match 'Restore-OriginalDNS'
        }

        It "Behaviorally includes configured captive portal domains in recovery results" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryTransition.ps1")
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")

            $requestPath = Join-Path $TestDrive 'request.json'
            $resultPath = Join-Path $TestDrive 'result'
            $progressPath = Join-Path $TestDrive 'progress'
            @{
                requestId = 'configured-domain-request'
                triggerHost = 'detectportal.firefox.com'
            } | ConvertTo-Json -Depth 4 | Set-Content -Path $requestPath -Encoding UTF8
            (Get-Item $requestPath).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(5)

            function Get-OpenPathCaptivePortalRecoveryState { return 'Portal' }
            function Update-OpenPathCaptivePortalObservation { return $true }
            function Enable-OpenPathCaptivePortalMode { return $true }
            function Get-OpenPathCaptivePortalMarker {
                [PSCustomObject]@{
                    mode = 'limited'
                    allowedHosts = @('detectportal.firefox.com')
                    limitedModeReady = $true
                    discoveryTruncated = $false
                    fallbackMode = 'none'
                    pendingRuntimeHosts = @()
                }
            }
            function Get-OpenPathCaptivePortalAllowedHosts {
                param([string[]]$Hosts = @())

                @($Hosts | ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
            }
            function Get-OpenPathConfiguredCaptivePortalDomains {
                @('nce.wedu.comunidad.madrid')
            }
            function Select-OpenPathCaptivePortalAllowedRecoveryHosts {
                param([string[]]$RequestedHosts = @(), [string[]]$Allowlist = @())

                @($RequestedHosts | ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
            }
            function Get-OpenPathRecentCaptivePortalRecoverySuccess {
                return $null
            }

            $envelope = [PSCustomObject]@{
                File = Get-Item $requestPath
                Request = (Get-Content $requestPath -Raw | ConvertFrom-Json)
            }

            Invoke-OpenPathCaptivePortalRecoveryRequest -RequestEnvelope $envelope -ResultPath $resultPath -ProgressPath $progressPath -NowUtc ([DateTime]::UtcNow)

            $result = Get-Content (Join-Path $resultPath 'configured-domain-request.json') -Raw | ConvertFrom-Json
            @($result.effectiveExactHosts) | Should -Contain 'detectportal.firefox.com'
            @($result.effectiveExactHosts) | Should -Contain 'nce.wedu.comunidad.madrid'
            @($result.configuredCaptivePortalDomains) | Should -Be @('nce.wedu.comunidad.madrid')
            $result.configuredCaptivePortalDomainsApplied | Should -BeFalse
        }

        It "W-3: drops attacker-supplied recovery hosts not on the configured/detection allowlist" {
            $modulePath = (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1")
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryTransition.ps1")
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            $moduleContent = Get-Content $modulePath -Raw

            # Load the REAL allowlist filter + its helpers from the module (not a mock).
            foreach ($fnName in @(
                    'function Get-OpenPathCaptivePortalDetectionHosts',
                    'function Get-OpenPathCaptivePortalRecoveryHostAllowlist',
                    'function Select-OpenPathCaptivePortalAllowedRecoveryHosts'
                )) {
                $fnStart = $moduleContent.IndexOf($fnName)
                $fnEnd = $moduleContent.IndexOf("`nfunction ", $fnStart + 1)
                . ([scriptblock]::Create($moduleContent.Substring($fnStart, $fnEnd - $fnStart)))
            }

            $requestPath = Join-Path $TestDrive 'request-attacker.json'
            $resultPath = Join-Path $TestDrive 'result-attacker'
            $progressPath = Join-Path $TestDrive 'progress-attacker'
            @{
                requestId = 'attacker-host-request'
                triggerHost = 'detectportal.firefox.com'
                portalRecoveryHosts = @('attacker-exfil.example.com', 'nce.wedu.comunidad.madrid', 'login.nce.wedu.comunidad.madrid')
            } | ConvertTo-Json -Depth 4 | Set-Content -Path $requestPath -Encoding UTF8
            (Get-Item $requestPath).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(5)

            $script:CapturedRecoveryDomains = $null
            function Get-OpenPathCaptivePortalRecoveryState { return 'Portal' }
            function Update-OpenPathCaptivePortalObservation { return $true }
            function Enable-OpenPathCaptivePortalMode {
                param([string]$State, [string[]]$PortalRecoveryDomains = @(), [int]$TtlSeconds = 300)
                $script:CapturedRecoveryDomains = @($PortalRecoveryDomains)
                return $true
            }
            function Get-OpenPathCaptivePortalMarker {
                [PSCustomObject]@{ mode = 'limited'; allowedHosts = @('detectportal.firefox.com'); limitedModeReady = $true; discoveryTruncated = $false; fallbackMode = 'none'; pendingRuntimeHosts = @() }
            }
            function Get-OpenPathCaptivePortalAllowedHosts {
                param([string[]]$Hosts = @())
                @($Hosts | ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } |
                        Where-Object { $_ -and $_ -match '^[a-z0-9.-]+$' } | Select-Object -Unique)
            }
            function Get-OpenPathConfiguredCaptivePortalDomains { @('nce.wedu.comunidad.madrid') }
            function Get-OpenPathRecentCaptivePortalRecoverySuccess { return $null }
            function Write-OpenPathLog { param([Parameter(ValueFromPipeline = $true)]$Message, $Level) }

            $envelope = [PSCustomObject]@{
                File = Get-Item $requestPath
                Request = (Get-Content $requestPath -Raw | ConvertFrom-Json)
            }

            Invoke-OpenPathCaptivePortalRecoveryRequest -RequestEnvelope $envelope -ResultPath $resultPath -ProgressPath $progressPath -NowUtc ([DateTime]::UtcNow)

            # The attacker host is dropped; the detection host, the configured domain, and
            # a subdomain of the configured domain are kept.
            @($script:CapturedRecoveryDomains) | Should -Not -Contain 'attacker-exfil.example.com'
            @($script:CapturedRecoveryDomains) | Should -Contain 'detectportal.firefox.com'
            @($script:CapturedRecoveryDomains) | Should -Contain 'nce.wedu.comunidad.madrid'
            @($script:CapturedRecoveryDomains) | Should -Contain 'login.nce.wedu.comunidad.madrid'
        }

        It "W-3: recovery script intersects requested hosts with the allowlist before enabling portal mode" {
            $scriptPath = (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Select-OpenPathCaptivePortalAllowedRecoveryHosts -RequestedHosts $portalRecoveryHostCandidates'
            )
            # The unfiltered normalisation must not be what feeds Enable-OpenPathCaptivePortalMode.
            $content | Should -Not -Match '\$portalRecoveryHosts = @\(Get-OpenPathCaptivePortalAllowedHosts -Hosts \$portalRecoveryHostCandidates\)'
        }

        It "W-4: rejects a queue request whose requestId is a path-traversal string" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            function Write-OpenPathLog { param([Parameter(ValueFromPipeline = $true)]$Message, $Level) }

            $queueDir = Join-Path $TestDrive 'queue-traversal'
            New-Item -ItemType Directory -Path $queueDir -Force | Out-Null
            $badFile = Join-Path $queueDir 'bad.json'
            @{ requestId = '..\..\evil'; triggerHost = 'x' } |
                ConvertTo-Json -Depth 4 | Set-Content -Path $badFile -Encoding UTF8

            ConvertFrom-OpenPathRecoveryRequestFile -File (Get-Item $badFile) | Should -BeNullOrEmpty
        }

        It "W-4: recovery progress writer refuses to escape the progress directory" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")

            $progressPath = Join-Path $TestDrive 'progress-traversal'
            New-Item -ItemType Directory -Path $progressPath -Force | Out-Null
            $escaped = Join-Path (Split-Path $progressPath -Parent) 'evil.json'

            { Write-OpenPathCaptivePortalRecoveryProgress -ProgressPath $progressPath -RequestId '..\evil' -Phase 'request-read' } |
                Should -Throw
            Test-Path $escaped | Should -BeFalse
        }

        It "Restores protected mode when reconcile request reports authenticated state" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")

            $requestPath = Join-Path $TestDrive 'request-authenticated.json'
            $resultPath = Join-Path $TestDrive 'result-authenticated'
            $progressPath = Join-Path $TestDrive 'progress-authenticated'
            @{
                requestId = 'authenticated-reconcile-request'
                operation = 'reconcile'
                portalState = 'authenticated'
            } | ConvertTo-Json -Depth 4 | Set-Content -Path $requestPath -Encoding UTF8
            (Get-Item $requestPath).LastWriteTimeUtc = [DateTime]::UtcNow.AddMinutes(5)

            function Get-OpenPathCaptivePortalRecoveryState { return 'Portal' }
            function Update-OpenPathCaptivePortalObservation { return $true }
            function Disable-OpenPathCaptivePortalMode { return $true }
            function Test-OpenPathCaptivePortalModeActive { return $false }
            function Get-OpenPathCaptivePortalAllowedHosts {
                param([string[]]$Hosts = @())

                @($Hosts | ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
            }
            function Select-OpenPathCaptivePortalAllowedRecoveryHosts {
                param([string[]]$RequestedHosts = @(), [string[]]$Allowlist = @())

                @($RequestedHosts | ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } | Where-Object { $_ } | Select-Object -Unique)
            }
            function Get-OpenPathCaptivePortalProtectedModeExitEvidence {
                [PSCustomObject]@{
                    protectedModeRestored = $true
                    localDnsLoopbackRestored = $true
                    acrylicNormalRestored = $true
                    dnsResolutionHealthy = $true
                    sinkholeHealthy = $true
                    firewallExpectedActive = $false
                    firewallHealthy = $false
                    markerCleared = $true
                }
            }

            $envelope = [PSCustomObject]@{
                File = Get-Item $requestPath
                Request = (Get-Content $requestPath -Raw | ConvertFrom-Json)
            }

            Invoke-OpenPathCaptivePortalRecoveryRequest -RequestEnvelope $envelope -ResultPath $resultPath -ProgressPath $progressPath -NowUtc ([DateTime]::UtcNow)

            $result = Get-Content (Join-Path $resultPath 'authenticated-reconcile-request.json') -Raw | ConvertFrom-Json
            $result.success | Should -BeTrue
            $result.state | Should -Be 'Authenticated'
            $result.portalModeActive | Should -BeFalse
            $result.portalExitRoute | Should -Be 'reconcile-authenticated'
            $result.protectedModeRestored | Should -BeTrue
        }

        It "Detects captive portals and opens only exact recovery hosts without dropping protection" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $scriptContent = Get-Content $scriptPath -Raw
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $scriptContent -Needles @(
                '-DependentModules @(',
                '''DNS''',
                '''Firewall''',
                '''Browser''',
                '''CaptivePortal''',
                'Test-OpenPathCaptivePortalState',
                'Enable-OpenPathCaptivePortalMode'
            )

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'msftconnecttest.com',
                'detectportal.firefox.com',
                'firefox-portal-detection.com',
                'clients3.google.com',
                'captive-portal-active.json',
                'Captive portal detected',
                '-Mode limited',
                'allowedHosts',
                'expiresAt',
                'upstreamDns',
                'Get-PrimaryDNS',
                'New-AcrylicHostsDefinition',
                'Get-AcrylicExactForwardRule',
                'Test-FirewallActive',
                'Test-DNSResolution',
                'Test-DNSSinkhole'
            )

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalMode')
            $disableStart = $moduleContent.IndexOf('function Disable-OpenPathCaptivePortalMode')
            $enableBody = $moduleContent.Substring($enableStart, $disableStart - $enableStart)
            $enableBody | Should -Not -Match 'Disable-OpenPathFirewall'
            $enableBody | Should -Not -Match 'Restore-OpenPathCaptivePortalDNS'
            $enableBody | Should -Not -Match 'Restore-OriginalDNS'
        }

        It "Enters bounded passthrough instead of staying protected when watchdog has no exact host" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalMode')
            $disableStart = $moduleContent.IndexOf('function Disable-OpenPathCaptivePortalMode')
            $enableBody = $moduleContent.Substring($enableStart, $disableStart - $enableStart)

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'Enable-OpenPathCaptivePortalPassthroughMode',
                '-Mode passthrough',
                'Restore-OpenPathCaptivePortalDNS',
                'Test-OpenPathCaptivePortalPassthroughEgressUsable',
                'adapter DNS reset did not complete',
                'reset DNS did not expose DNS/HTTP/HTTPS egress',
                'upstreamUsableForLimited'
            )
            $enableBody | Should -Not -Match 'no exact recovery host was supplied; staying protected'
            $enableBody | Should -Not -Match '(?s)if \(\$allowedHosts\.Count -le 0\).*?return \$false'
        }

        It "Promotes an active passthrough marker with a new exact host into limited Acrylic recovery" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalMode')
            $disableStart = $moduleContent.IndexOf('function Disable-OpenPathCaptivePortalMode')
            $enableBody = $moduleContent.Substring($enableStart, $disableStart - $enableStart)

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                '$marker.mode -eq ''passthrough''',
                'New-OpenPathLimitedCaptivePortalHostsDefinition',
                'Write-AcrylicHostsFile -Path $hostsPath -Content $content',
                'Set-OpenPathCaptivePortalMarker -State $State -Mode limited',
                'CAPTIVE PORTAL RECOVERY'
            )
            $enableBody | Should -Not -Match '(?s)if \(Test-OpenPathCaptivePortalModeActive\).*?Set-OpenPathCaptivePortalMarker.*?return \$true'
        }

        It "Renders exact temporary portal hosts before the default NX block and clears them on exit" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'CAPTIVE PORTAL RECOVERY',
                '$PortalRecoveryDomains',
                '$portalRecoveryLines',
                '$sections += New-AcrylicHostsSection -Title ''CAPTIVE PORTAL RECOVERY',
                'Restore-OpenPathCaptivePortalAcrylicHostState',
                'Update-AcrylicHost -WhitelistedDomains $whitelistDomains -BlockedSubdomains $blockedSubdomains',
                'Clear-OpenPathCaptivePortalMarker'
            )

            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $definitionEnd = $moduleContent.IndexOf('function Test-OpenPathLimitedCaptivePortalProtection')
            $definitionBody = $moduleContent.Substring($definitionStart, $definitionEnd - $definitionStart)
            $recoverySectionIndex = $definitionBody.IndexOf('$sections += New-AcrylicHostsSection -Title ''CAPTIVE PORTAL RECOVERY')
            $recoverySectionIndex | Should -BeGreaterThan -1
            $definitionBody.IndexOf('$sections += $section') | Should -BeLessThan $recoverySectionIndex
            $definitionBody | Should -Match '(?s)foreach \(\$domain in @\(\$PortalRecoveryDomains\)\).*?Get-AcrylicExactForwardRule'
        }

        It "Discovers bounded exact captive portal hosts and rejects unsafe host candidates" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $diagnosticsModulePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.DiagnosticsDiscovery.ps1"
            $moduleContent = Get-Content $modulePath -Raw
            $diagnosticsModuleContent = Get-Content $diagnosticsModulePath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                "internal\CaptivePortal.DiagnosticsDiscovery.ps1",
                'Get-OpenPathCaptivePortalDynamicHosts',
                'discoveryTruncated',
                'bootstrapHosts',
                'observedRuntimeHosts',
                'pendingRuntimeHosts',
                'fallbackMode',
                'limitedModeReady'
            )

            Assert-ContentContainsAll -Content $diagnosticsModuleContent -Needles @(
                'function Get-OpenPathCaptivePortalDynamicHosts',
                'function Get-OpenPathCaptivePortalBootstrapSeedUrls',
                'function Invoke-OpenPathCaptivePortalBootstrapProbe',
                'Get-OpenPathCaptivePortalAllowedHosts -Hosts',
                'Normalize-OpenPathCaptivePortalDynamicHost',
                'Extract-OpenPathCaptivePortalHostsFromText',
                'Reject-OpenPathCaptivePortalDynamicHost',
                'AllowAutoRedirect = $false',
                '$request.UserAgent = ''OpenPath captive portal recovery''',
                'discoveryTruncated',
                'bootstrapHosts',
                'observedRuntimeHosts',
                'pendingRuntimeHosts',
                'fallbackMode',
                'limitedModeReady',
                'RuntimeDependencyOverlay',
                'Read-OpenPathRuntimeDependencyOverlay',
                'Test-OpenPathProtectedRuntimeDependencyHost'
            )

            Assert-ContentContainsAll -Content $diagnosticsModuleContent -Needles @(
                '.local',
                'single-label',
                'ip-address',
                'protected-host',
                'parent-wildcard',
                'invalid-host'
            )

            $moduleContent | Should -Not -Match 'cookies?'
            $moduleContent | Should -Not -Match 'authorization'
        }

        It "Behaviorally returns only exact safe dynamic hosts" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            Import-Module $modulePath -Force

            $result = Get-OpenPathCaptivePortalDynamicHosts -SeedUrls @(
                'https://Login.Wedu.Example/start',
                '<script src="https://cdn.wedu.example/app.js"></script>',
                '<form action="https://auth.wedu.example/login"></form>',
                'fetch("https://api.wedu.example/session")',
                'https://*.wedu.example/path',
                'https://10.77.0.1/login',
                'https://printer.local/setup',
                'https://intranet/',
                'https://detectportal.firefox.com/success.txt'
            )

            @($result.bootstrapHosts) | Should -Contain 'login.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'cdn.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'auth.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'api.wedu.example'
            @($result.resourceHosts) | Should -Contain 'cdn.wedu.example'
            @($result.resourceHosts) | Should -Contain 'auth.wedu.example'
            @($result.resourceHosts) | Should -Contain 'api.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain '*.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain '10.77.0.1'
            @($result.bootstrapHosts) | Should -Not -Contain 'printer.local'
            @($result.bootstrapHosts) | Should -Not -Contain 'intranet'
            @($result.bootstrapHosts) | Should -Not -Contain 'detectportal.firefox.com'
            $result.discoveryTruncated | Should -BeFalse
        }

        It "Behaviorally reads only safe configured captive portal domains from config" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $module = Import-Module $modulePath -Force -PassThru

            $result = & $module {
                function Get-OpenPathConfig {
                    [PSCustomObject]@{
                        captivePortalDomains = @(
                            ' NCE.WEDU.COMUNIDAD.MADRID. ',
                            'nce.wedu.comunidad.madrid',
                            'login.example.test',
                            'https://portal.example/login',
                            '*.example.test',
                            '10.77.0.1',
                            'printer.local',
                            'intranet'
                        )
                    }
                }

                Get-OpenPathConfiguredCaptivePortalDomains
            }

            @($result) | Should -Be @('nce.wedu.comunidad.madrid', 'login.example.test')
        }

        It "Verifies the normal Acrylic upstream against the configured DNS settings, not the 8.8.8.8 fallback" {
            # Regression: Get-OpenPathDnsSettings was not exported from DNS.psm1, so the
            # captive portal exit check silently fell back to 8.8.8.8/8.8.4.4 and never
            # verified on networks with any other upstream, looping protected-mode restores.
            $libRoot = Join-Path (Join-Path $PSScriptRoot "..") "lib"
            $dnsModule = Import-Module (Join-Path $libRoot 'DNS.psm1') -Force -Global -PassThru
            $captiveModule = Import-Module (Join-Path $libRoot 'CaptivePortal.psm1') -Force -PassThru

            try {
                $dnsModule.ExportedFunctions.Keys | Should -Contain 'Get-OpenPathDnsSettings'

                $acrylicRoot = Join-Path $TestDrive 'acrylic-normal-state'
                New-Item -ItemType Directory -Path $acrylicRoot -Force | Out-Null
                Set-Content -Path (Join-Path $acrylicRoot 'AcrylicHosts.txt') -Value 'NX >blocked.example'
                Set-Content -Path (Join-Path $acrylicRoot 'AcrylicConfiguration.ini') -NoNewline -Value "[GlobalSection]`nPrimaryServerAddress=10.20.30.40`nSecondaryServerAddress=10.20.30.41`n"

                & $dnsModule {
                    function script:Get-OpenPathConfig {
                        [PSCustomObject]@{ primaryDNS = '10.20.30.40'; secondaryDNS = '10.20.30.41' }
                    }
                }

                $result = & $captiveModule {
                    param([string]$AcrylicRoot)
                    $script:TestAcrylicRoot = $AcrylicRoot
                    function script:Get-AcrylicPath { $script:TestAcrylicRoot }
                    Test-OpenPathCaptivePortalAcrylicNormalState
                } $acrylicRoot

                $result | Should -BeTrue
            }
            finally {
                Import-Module (Join-Path $libRoot 'DNS.psm1') -Force -Global
                Import-Module (Join-Path $libRoot 'CaptivePortal.psm1') -Force
            }
        }

        It "Behaviorally separates bootstrap, redirect, and resource hosts without leaking URLs" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            Import-Module $modulePath -Force

            $result = Get-OpenPathCaptivePortalBootstrapHosts -SeedUrls @(
                'http://bootstrap.wedu.example/start?token=secret',
                'https://redirect.wedu.example/login?cookie=session',
                '<script src="https://static.wedu.example/app.js?auth=secret"></script>',
                '<form action="https://form.wedu.example/login" method="post"></form>',
                'https://10.77.0.1/login',
                'https://printer.local/setup',
                'https://intranet/',
                'https://detectportal.firefox.com/success.txt'
            )

            @($result.bootstrapHosts) | Should -Contain 'bootstrap.wedu.example'
            @($result.redirectHosts) | Should -Contain 'redirect.wedu.example'
            @($result.resourceHosts) | Should -Contain 'static.wedu.example'
            @($result.resourceHosts) | Should -Contain 'form.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'redirect.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'static.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'form.wedu.example'
            @($result.redirectHosts) | Should -Not -Contain 'static.wedu.example'
            @($result.redirectHosts) | Should -Not -Contain 'form.wedu.example'
            @($result.resourceHosts) | Should -Not -Contain 'bootstrap.wedu.example'
            @($result.resourceHosts) | Should -Not -Contain 'redirect.wedu.example'
            @($result.bootstrapHosts + $result.redirectHosts + $result.resourceHosts) | Should -Not -Contain '10.77.0.1'
            @($result.bootstrapHosts + $result.redirectHosts + $result.resourceHosts) | Should -Not -Contain 'printer.local'
            @($result.bootstrapHosts + $result.redirectHosts + $result.resourceHosts) | Should -Not -Contain 'intranet'
            @($result.bootstrapHosts + $result.redirectHosts + $result.resourceHosts) | Should -Not -Contain 'detectportal.firefox.com'
            (($result | ConvertTo-Json -Depth 8) -match 'secret|cookie|/login|/start|/app.js') | Should -BeFalse
            $result.truncated | Should -BeFalse
            @($result.errors).Count | Should -BeGreaterThan 0
        }

        It "Classifies fetched redirect-chain hosts by source bucket" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $module = Import-Module $modulePath -Force -PassThru
            $requestFactory = {
                param([System.Uri]$Uri)

                $headers = [System.Net.WebHeaderCollection]::new()
                $body = ''
                if ($Uri.Host -eq 'bootstrap.wedu.example') {
                    $headers['Location'] = 'http://redirect.wedu.example/login?ticket=secret'
                }
                elseif ($Uri.Host -eq 'redirect.wedu.example') {
                    $body = '<script src="https://assets.wedu.example/app.js?token=secret"></script>'
                }

                $response = [PSCustomObject]@{
                    Headers = $headers
                    Stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($body))
                }
                $response | Add-Member -MemberType ScriptMethod -Name GetResponseStream -Value { return $this.Stream }
                $response | Add-Member -MemberType ScriptMethod -Name Close -Value {
                    if ($this.Stream) { $this.Stream.Dispose() }
                }
                return $response
            }

            $result = & $module {
                param([scriptblock]$RequestFactory)
                Invoke-OpenPathCaptivePortalBootstrapProbe `
                    -SeedUrl 'http://bootstrap.wedu.example/start?seed=secret' `
                    -MaxRedirects 2 `
                    -RequestFactory $RequestFactory
            } $requestFactory

            @($result.bootstrapHosts) | Should -Contain 'bootstrap.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'redirect.wedu.example'
            @($result.bootstrapHosts) | Should -Not -Contain 'assets.wedu.example'
            @($result.redirectHosts) | Should -Contain 'redirect.wedu.example'
            @($result.redirectHosts) | Should -Not -Contain 'assets.wedu.example'
            @($result.resourceHosts) | Should -Contain 'assets.wedu.example'
            (($result | ConvertTo-Json -Depth 8) -match 'secret|/login|/app.js') | Should -BeFalse
        }

        It "Does not promote already-rendered secondary seed probes into bootstrap hosts" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $module = Import-Module $modulePath -Force -PassThru
            $requestFactory = {
                param([System.Uri]$Uri)

                $headers = [System.Net.WebHeaderCollection]::new()
                $body = '<link rel="stylesheet" href="http://assets.wedu-lab.test/portal.css"><script src="http://cdn.wedu-lab.test/portal.js"></script><a href="http://auth.wedu-lab.test/token">Auth</a>'
                if ($Uri.Host -eq 'nce.wedu.comunidad.madrid') {
                    $headers['Location'] = 'http://wlogin.wedu-lab.test/login?continue=http%3A%2F%2Fnce.wedu.comunidad.madrid%2F'
                    $body = ''
                }

                $response = [PSCustomObject]@{
                    Headers = $headers
                    Stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($body))
                }
                $response | Add-Member -MemberType ScriptMethod -Name GetResponseStream -Value { return $this.Stream }
                $response | Add-Member -MemberType ScriptMethod -Name Close -Value {
                    if ($this.Stream) { $this.Stream.Dispose() }
                }
                return $response
            }

            $result = & $module {
                param([scriptblock]$RequestFactory)
                Get-OpenPathCaptivePortalBootstrapHosts `
                    -SeedUrls @(
                        'http://nce.wedu.comunidad.madrid/',
                        'http://assets.wedu-lab.test/',
                        'http://cdn.wedu-lab.test/',
                        'http://wlogin.wedu-lab.test/',
                        'http://auth.wedu-lab.test/'
                    ) `
                    -FetchSeedUrls `
                    -MaxHttpRedirects 2 `
                    -RequestFactory $RequestFactory
            } $requestFactory

            @($result.bootstrapHosts) | Should -Contain 'nce.wedu.comunidad.madrid'
            @($result.bootstrapHosts) | Should -Not -Contain 'assets.wedu-lab.test'
            @($result.bootstrapHosts) | Should -Not -Contain 'cdn.wedu-lab.test'
            @($result.bootstrapHosts) | Should -Not -Contain 'wlogin.wedu-lab.test'
            @($result.bootstrapHosts) | Should -Not -Contain 'auth.wedu-lab.test'
            @($result.redirectHosts) | Should -Contain 'wlogin.wedu-lab.test'
            @($result.resourceHosts) | Should -Contain 'assets.wedu-lab.test'
            @($result.resourceHosts) | Should -Contain 'cdn.wedu-lab.test'
            @($result.resourceHosts) | Should -Contain 'auth.wedu-lab.test'
        }

        It "Keeps fetched redirect and resource bootstrap hosts in distinct result fields" {
            $modulePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.DiagnosticsDiscovery.ps1"
            $moduleContent = Get-Content $modulePath -Raw

            $probeStart = $moduleContent.IndexOf('function Invoke-OpenPathCaptivePortalBootstrapProbe')
            $runtimeStart = $moduleContent.IndexOf('function Get-OpenPathCaptivePortalRuntimeOverlayHosts')
            $probeBody = $moduleContent.Substring($probeStart, $runtimeStart - $probeStart)
            $helperStart = $moduleContent.IndexOf('function Get-OpenPathCaptivePortalBootstrapHosts')
            $seedStart = $moduleContent.IndexOf('function Get-OpenPathCaptivePortalBootstrapSeedUrls')
            $helperBody = $moduleContent.Substring($helperStart, $seedStart - $helperStart)

            Assert-ContentContainsAll -Content $probeBody -Needles @(
                '$redirectHosts = [System.Collections.Generic.List[string]]::new()',
                '$resourceHosts = [System.Collections.Generic.List[string]]::new()',
                '$isBootstrapRequest = ($attempt -eq 0)',
                '$redirectHosts.Add($redirectHost)',
                '$resourceHosts.Add($textHost)',
                'redirectHosts = @($redirectHosts)',
                'resourceHosts = @($resourceHosts)'
            )
            Assert-ContentContainsAll -Content $helperBody -Needles @(
                '$probe.redirectHosts',
                '$probe.resourceHosts',
                '-Kind ''resource'''
            )
        }

        It "Renders limited Acrylic from declared captive portal hosts before NX block" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody = $moduleContent.Substring($enableStart, $definitionStart - $enableStart)

            Assert-ContentContainsAll -Content $enableBody -Needles @(
                '$baseRecoveryHosts = @(Get-OpenPathCaptivePortalAllowedHosts -Hosts (@($existingHosts) + @($AllowedHosts) + @($configuredCaptivePortalDomains)))',
                '$renderedHosts = @($baseRecoveryHosts)',
                'New-OpenPathLimitedCaptivePortalHostsDefinition -PortalRecoveryDomains $renderedHosts',
                'Set-OpenPathCaptivePortalMarker -State $State -Mode limited',
                '-BootstrapHosts',
                '-RedirectHosts',
                '-ResourceHosts',
                '-ObservedRuntimeHosts',
                '-PendingRuntimeHosts',
                '-DiscoveryTruncated',
                '-FallbackMode'
            )

            $enableBody | Should -Not -Match 'Get-OpenPathCaptivePortalDynamicHosts'
            $enableBody | Should -Not -Match 'Get-OpenPathCaptivePortalBootstrapHosts'
            $enableBody.IndexOf('$baseRecoveryHosts = @(Get-OpenPathCaptivePortalAllowedHosts') |
                Should -BeLessThan $enableBody.IndexOf('New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody.IndexOf('$renderedHosts = @($baseRecoveryHosts)') |
                Should -BeLessThan $enableBody.IndexOf('New-OpenPathLimitedCaptivePortalHostsDefinition')
        }

        It "Behaviorally applies configured captive portal domains in limited mode markers" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $module = Import-Module $modulePath -Force -PassThru
            $statePath = Join-Path $TestDrive "captive-portal-active.json"
            $acrylicPath = Join-Path $TestDrive "Acrylic"
            New-Item -ItemType Directory -Path $acrylicPath -Force | Out-Null

            $marker = & $module {
                param([string]$StatePath, [string]$AcrylicPath)

                $script:CaptivePortalStatePath = $StatePath
                $script:TestAcrylicPath = $AcrylicPath

                function Get-OpenPathConfig {
                    [PSCustomObject]@{
                        captivePortalDomains = @('NCE.WEDU.COMUNIDAD.MADRID')
                    }
                }
                function Get-AcrylicPath { return $script:TestAcrylicPath }
                function Resolve-OpenPathCaptivePortalUpstreamDns {
                    [PSCustomObject]@{
                        Address = '192.0.2.53'
                        Source = 'test'
                        UsableForLimited = $true
                        Verified = $true
                    }
                }
                function Set-OpenPathLimitedCaptivePortalAcrylicConfiguration { return $true }
                function Set-LocalDNS { return $true }
                function Restart-AcrylicService { return $true }
                function Test-OpenPathLimitedCaptivePortalProtection { return $true }
                function Get-OpenPathCaptivePortalBootstrapHosts {
                    [PSCustomObject]@{
                        bootstrapHosts = @()
                        redirectHosts = @()
                        resourceHosts = @()
                        truncated = $false
                        errors = @()
                    }
                }

                Enable-OpenPathCaptivePortalLimitedMode -State Portal -AllowedHosts @('detectportal.firefox.com') -TtlSeconds 60 | Out-Null
                Get-OpenPathCaptivePortalMarker
            } $statePath $acrylicPath

            @($marker.allowedHosts) | Should -Be @('detectportal.firefox.com', 'nce.wedu.comunidad.madrid')
            @($marker.configuredCaptivePortalDomains) | Should -Be @('nce.wedu.comunidad.madrid')
            $marker.configuredCaptivePortalDomainsApplied | Should -BeTrue
        }

        It "Renders configured captive portal domains with subdomain coverage in limited mode while keeping discovered hosts exact" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $module = Import-Module $modulePath -Force -PassThru

            # 'redirect.example.test' is an auto-discovered recovery host (not admin-configured,
            # not an essential domain); 'nce.wedu.comunidad.madrid' is the admin-configured portal domain.
            $content = & $module {
                function Get-OpenPathConfiguredCaptivePortalDomains { @('nce.wedu.comunidad.madrid') }

                $definition = New-OpenPathLimitedCaptivePortalHostsDefinition `
                    -PortalRecoveryDomains @('redirect.example.test', 'nce.wedu.comunidad.madrid') `
                    -UpstreamDns '192.0.2.53'
                ConvertTo-AcrylicHostsContent -Definition $definition
            }

            # Admin-configured portal domain: must cover the host AND all subdomains.
            $content | Should -Match 'FW nce\.wedu\.comunidad\.madrid'
            $content | Should -Match 'FW >nce\.wedu\.comunidad\.madrid'
            # Auto-discovered recovery host: stays exact (no descendant forward).
            $content | Should -Match 'FW redirect\.example\.test'
            $content | Should -Not -Match 'FW >redirect\.example\.test'
            # No wildcard NXDOMAIN entry: Acrylic would stop resolving every mapping.
            $content | Should -Not -Match '(?m)^NX \*\s*$'
        }

        It "Performs one limited-mode render without bootstrap discovery promotion" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody = $moduleContent.Substring($enableStart, $definitionStart - $enableStart)

            Assert-ContentContainsAll -Content $enableBody -Needles @(
                '$renderedHosts = @($baseRecoveryHosts)',
                'New-OpenPathLimitedCaptivePortalHostsDefinition -PortalRecoveryDomains $renderedHosts',
                'Restart-AcrylicService -TimeoutSeconds $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds -SkipBatchFallback',
                'Test-OpenPathLimitedCaptivePortalProtection -PortalRecoveryDomains $renderedHosts',
                '$limitedModeReady = (',
                '-LimitedModeReady $limitedModeReady'
            )

            $enableBody | Should -Not -Match 'for \(\$bootstrapIteration = 0'
            $enableBody | Should -Not -Match 'Get-OpenPathCaptivePortalBootstrapHosts'
            $enableBody.IndexOf('New-OpenPathLimitedCaptivePortalHostsDefinition') |
                Should -BeLessThan $enableBody.IndexOf('Restart-AcrylicService -TimeoutSeconds $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds -SkipBatchFallback')
        }

        It "Marks limited mode ready only when declared recovery hosts are rendered" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody = $moduleContent.Substring($enableStart, $definitionStart - $enableStart)

            Assert-ContentContainsAll -Content $enableBody -Needles @(
                '$declaredRecoveryHostsApplied = ($baseRecoveryHosts.Count -gt 0)',
                'foreach ($hostName in @($baseRecoveryHosts))',
                '$allowedMarkerHosts = @($renderedHosts)',
                '$limitedModeReady = ($declaredRecoveryHostsApplied -and $configuredCaptivePortalDomainsApplied)'
            )
            $enableBody | Should -Not -Match 'pendingDiscoveredHostsAfterRender'
        }

        It "Bounds limited portal Acrylic restart and DNS protection verification inside native host budget" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                '$script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds',
                '$script:CaptivePortalLimitedModeDnsMaxAttempts',
                '$script:CaptivePortalLimitedModeDnsDelayMilliseconds',
                '$script:CaptivePortalLimitedModeDnsAttemptTimeoutSeconds',
                'Restart-AcrylicService -TimeoutSeconds $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds -SkipBatchFallback',
                'Test-OpenPathLimitedCaptivePortalProtection -PortalRecoveryDomains $renderedHosts -DnsMaxAttempts $script:CaptivePortalLimitedModeDnsMaxAttempts -DnsDelayMilliseconds $script:CaptivePortalLimitedModeDnsDelayMilliseconds -DnsAttemptTimeoutSeconds $script:CaptivePortalLimitedModeDnsAttemptTimeoutSeconds'
            )

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody = $moduleContent.Substring($enableStart, $definitionStart - $enableStart)

            $enableBody.IndexOf('Restart-AcrylicService -TimeoutSeconds $script:CaptivePortalLimitedModeServiceRestartTimeoutSeconds -SkipBatchFallback') |
                Should -BeLessThan $enableBody.IndexOf('Test-OpenPathLimitedCaptivePortalProtection -PortalRecoveryDomains $renderedHosts')
            $enableBody | Should -Match '(?s)if \(-not \(\[bool\]\$restartSucceeded\)\).*?Restore-OpenPathLimitedCaptivePortalAttempt.*?return \$false'
        }

        It "Stays fail-closed and retries instead of downgrading to passthrough when limited DNS verification fails" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody = $moduleContent.Substring($enableStart, $definitionStart - $enableStart)

            Assert-ContentContainsAll -Content $enableBody -Needles @(
                'captive portal limited mode verification failed; staying protected and retrying next cycle',
                'Restore-OpenPathLimitedCaptivePortalAttempt',
                '-LimitedModeReady $false'
            )
            # A failed limited verification must never open the machine: after the
            # verification call there is no passthrough downgrade left in the body.
            $limitedVerificationIndex = $enableBody.IndexOf('Test-OpenPathLimitedCaptivePortalProtection -PortalRecoveryDomains $renderedHosts')
            $limitedVerificationIndex | Should -BeGreaterThan 0
            $enableBody.Substring($limitedVerificationIndex) | Should -Not -Match 'Enable-OpenPathCaptivePortalPassthroughMode'
        }

        It "Reserves the passthrough fallback for the no-recovery-hosts case only" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $passthroughStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalPassthroughMode')
            $limitedStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $passthroughBody = $moduleContent.Substring($passthroughStart, $limitedStart - $passthroughStart)
            $limitedBody = $moduleContent.Substring($limitedStart, $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition') - $limitedStart)

            Assert-ContentContainsAll -Content $passthroughBody -Needles @(
                '[switch]$ForcePassthrough',
                'if (-not $ForcePassthrough -and $ExistingMarker -and (Get-OpenPathCaptivePortalMarkerMode -Marker $ExistingMarker) -eq ''limited'')'
            )
            # The only remaining passthrough call in limited mode is the
            # zero-recovery-hosts guard at the top of the function.
            $zeroHostsIndex = $limitedBody.IndexOf('if ($baseRecoveryHosts.Count -le 0)')
            $zeroHostsIndex | Should -BeGreaterThan 0
            $passthroughCallIndex = $limitedBody.IndexOf('Enable-OpenPathCaptivePortalPassthroughMode')
            $passthroughCallIndex | Should -BeGreaterThan $zeroHostsIndex
            $limitedBody.IndexOf('Enable-OpenPathCaptivePortalPassthroughMode', $passthroughCallIndex + 1) | Should -Be -1
        }

        It "Keeps connectivity-probe domains resolvable in the limited-mode affinity mask" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $domainsPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Common.Domains.ps1"
            $catalogPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Common.Domains.Catalog.ps1"
            $commonPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "Common.psm1"
            $moduleContent = Get-Content $modulePath -Raw
            $domainsContent = Get-Content $domainsPath -Raw
            $catalogContent = Get-Content $catalogPath -Raw
            $commonContent = Get-Content $commonPath -Raw

            # Without the probe domains in the limited-mode Acrylic mask the
            # watchdog can never observe 'Authenticated' (every probe
            # transport-fails against a portal-domains-only mask), so the
            # autonomous close after portal login is structurally impossible and
            # the marker survives authentication.
            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'Get-OpenPathCaptivePortalProbeDomains',
                '@(Get-AcrylicExactAffinityMaskEntries -Domains $probeDomains)'
            )
            Assert-ContentContainsAll -Content $catalogContent -Needles @(
                'function Get-OpenPathCaptivePortalProbeDomains'
            )
            Assert-ContentContainsAll -Content $domainsContent -Needles @(
                'Domains = @(Get-OpenPathCaptivePortalProbeDomains)'
            )
            $commonContent | Should -Match "'Get-OpenPathCaptivePortalProbeDomains',"
        }

        It "Routes limited portal Acrylic writes through the shared atomic writer under the policy lock" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $policyPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.AcrylicPolicyTransaction.ps1"
            $moduleContent = Get-Content $modulePath -Raw
            $policyContent = Get-Content $policyPath -Raw
            $enableStart = $moduleContent.IndexOf('function Enable-OpenPathCaptivePortalLimitedMode')
            $definitionStart = $moduleContent.IndexOf('function New-OpenPathLimitedCaptivePortalHostsDefinition')
            $enableBody = $moduleContent.Substring($enableStart, $definitionStart - $enableStart)

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                "internal\AcrylicConfigWriter.ps1",
                'Write-AcrylicConfigFile -Path $configPath -Content $iniContent'
            )
            Assert-ContentContainsAll -Content $enableBody -Needles @(
                'Invoke-OpenPathCaptivePortalAcrylicPolicyTransaction -State limitedRecovery',
                'Write-AcrylicHostsFile -Path $hostsPath -Content $content',
                'Set-OpenPathLimitedCaptivePortalAcrylicConfiguration -UpstreamDns ([string]$upstream.Address) -PortalRecoveryDomains $renderedHosts -SkipPolicyStateLock'
            )
            $policyContent | Should -Match 'Invoke-AcrylicPolicyStateLocked -Action'
            $enableBody | Should -Not -Match 'Set-Content -Path \$hostsPath'
        }

        It "Routes Acrylic captive portal changes through named policy transactions" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $policyPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.AcrylicPolicyTransaction.ps1"
            $moduleContent = Get-Content $modulePath -Raw
            $policyContent = Get-Content $policyPath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                "internal\CaptivePortal.AcrylicPolicyTransaction.ps1",
                'Invoke-OpenPathCaptivePortalAcrylicPolicyTransaction -State limitedRecovery',
                'Invoke-OpenPathCaptivePortalAcrylicPolicyTransaction -State restoredProtected',
                'Get-OpenPathCaptivePortalAcrylicPolicyState -State normalProtected'
            )
            Assert-ContentContainsAll -Content $policyContent -Needles @(
                "ValidateSet('normalProtected', 'limitedRecovery', 'restoredProtected')",
                'function Invoke-OpenPathCaptivePortalAcrylicPolicyTransaction',
                'Invoke-AcrylicPolicyStateLocked -Action',
                'function Get-OpenPathCaptivePortalAcrylicPolicyState',
                'normalProtected',
                'limitedRecovery',
                'restoredProtected'
            )
        }

        It "Uses EndpointLocks privileged file lock for Acrylic policy state" {
            $writerPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal\AcrylicConfigWriter.ps1"
            $writerContent = Get-Content $writerPath -Raw

            Assert-ContentContainsAll -Content $writerContent -Needles @(
                'Enter-OpenPathEndpointLock -Lock PolicyState',
                'Exit-OpenPathEndpointLock -Handle $lockHandle'
            )
            $writerContent | Should -Not -Match 'OpenPathPolicyStateLock\.fallback\.lock'
            $writerContent | Should -Not -Match 'Threading\.Mutex'
        }

        It "Rebuilds limited mode Acrylic configuration from an empty ini file" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $module = Import-Module $modulePath -Force -PassThru
            $acrylicPath = Join-Path $TestDrive "Acrylic-limited-empty"
            New-Item -ItemType Directory -Path $acrylicPath -Force | Out-Null
            $configPath = Join-Path $acrylicPath 'AcrylicConfiguration.ini'
            '' | Set-Content -Path $configPath -Encoding ASCII

            $configContent = & $module {
                param([string]$AcrylicPath)

                function Get-AcrylicPath { return $AcrylicPath }
                function Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') }

                Set-OpenPathLimitedCaptivePortalAcrylicConfiguration -UpstreamDns '192.0.2.53' -PortalRecoveryDomains @('nce.127.0.0.1.sslip.io') | Should -BeTrue
                Get-Content -Path (Join-Path $AcrylicPath 'AcrylicConfiguration.ini') -Raw
            } $acrylicPath

            Assert-ContentContainsAll -Content $configContent -Needles @(
                '[GlobalSection]',
                'PrimaryServerAddress=192.0.2.53',
                'SecondaryServerAddress=192.0.2.53',
                'PrimaryServerPort=53',
                'SecondaryServerPort=53',
                'LocalIPv4BindingAddress=127.0.0.1',
                'LocalIPv4BindingPort=53',
                'PrimaryServerDomainNameAffinityMask=nce.127.0.0.1.sslip.io',
                'SecondaryServerDomainNameAffinityMask=nce.127.0.0.1.sslip.io',
                'IgnoreNegativeResponsesFromPrimaryServer=No',
                'AddressCacheDisabled=No',
                '[AllowedAddressesSection]',
                'IP1=127.*',
                'IP2=::1'
            )
        }

        It "Treats transport failures as captive portal when local IPv4 network evidence exists" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'function Test-OpenPathPotentialCaptiveNetwork',
                'Get-NetAdapter -ErrorAction SilentlyContinue',
                'Get-NetRoute -DestinationPrefix ''0.0.0.0/0'' -ErrorAction SilentlyContinue',
                '$transportFail -ge $total',
                'Test-OpenPathPotentialCaptiveNetwork',
                'return ''Portal'''
            )
        }

        It "Restores DNS protection after captive portal is resolved" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $scriptContent = Get-Content $scriptPath -Raw
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $scriptContent -Needles @(
                'Disable-OpenPathCaptivePortalMode',
                'Test-OpenPathCaptivePortalModeActive'
            )

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'Captive portal resolved',
                'restoring DNS protection',
                'Restore-OpenPathProtectedMode -Config $Config',
                'keeping captive portal marker active',
                'Test-DNSResolution',
                'Test-DNSSinkhole -Domain ''this-should-be-blocked-test-12345.com''',
                '$firewallExpected = [bool]$Config.enableFirewall',
                'Test-FirewallActive',
                'Clear-OpenPathCaptivePortalMarker'
            )

            $moduleContent | Should -Not -Match 'Disable-OpenPathCaptivePortalMode[\\s\\S]*Restore-OpenPathProtectedMode -Config \\$Config -SkipAcrylicRestart'
        }

        It "Does not treat a missing marker as restored while Acrylic remains in portal recovery mode" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $disableStart = $moduleContent.IndexOf('function Disable-OpenPathCaptivePortalMode')
            $exportStart = $moduleContent.IndexOf('Export-ModuleMember')
            $disableBody = $moduleContent.Substring($disableStart, $exportStart - $disableStart)

            $disableBody | Should -Not -Match '(?s)if \(-not \(Test-Path \$script:CaptivePortalStatePath\)\)\s*\{\s*return \$true\s*\}'
            Assert-ContentContainsAll -Content $disableBody -Needles @(
                '$markerPresentAtStart = Test-Path $script:CaptivePortalStatePath',
                'no captive portal marker exists but protected mode is still not restored',
                'Get-OpenPathCaptivePortalProtectedModeExitEvidence',
                'Restore-OpenPathCaptivePortalAcrylicHostState',
                'Restore-OpenPathProtectedMode -Config $Config'
            )
        }

        It "Verifies limited portal recovery with exact temporary hosts instead of a generic DNS probe" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $protectionStart = $moduleContent.IndexOf('function Test-OpenPathLimitedCaptivePortalProtection')
            $restoreStart = $moduleContent.IndexOf('function Restore-OpenPathCaptivePortalAcrylicHostState')
            $protectionBody = $moduleContent.Substring($protectionStart, $restoreStart - $protectionStart)

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'function Test-OpenPathLimitedCaptivePortalDnsResolution',
                'function Test-OpenPathLimitedCaptivePortalRecoveryHost',
                'Test-OpenPathLimitedCaptivePortalRecoveryHost -Domain $recoveryHost',
                'Test-OpenPathLimitedCaptivePortalDnsResolution -Domain $Domain',
                'Test-OpenPathLimitedCaptivePortalProtection -PortalRecoveryDomains $renderedHosts',
                'Resolve-OpenPathDnsWithRetry -Domain $Domain -Server ''127.0.0.1''',
                'Get-AcrylicExactForwardRule -Domain $Domain'
            )
            Assert-ContentContainsAll -Content $protectionBody -Needles @(
                '[string[]]$PortalRecoveryDomains = @()',
                'Get-OpenPathCaptivePortalAllowedHosts -Hosts $PortalRecoveryDomains',
                '$recoveryHost',
                'CAPTIVE PORTAL RECOVERY',
                '-DnsMaxAttempts $DnsMaxAttempts',
                '-DnsAttemptTimeoutSeconds $DnsAttemptTimeoutSeconds'
            )
            Assert-ContentContainsAll -Content $protectionBody -Needles @(
                'Get-OpenPathCaptivePortalAllowedHosts -Hosts $PortalRecoveryDomains',
                'Test-OpenPathLimitedCaptivePortalRecoveryHost -Domain $recoveryHost'
            )
            $protectionBody | Should -Not -Match 'Test-DNSResolution'
            $protectionBody | Should -Not -Match 'Test-DNSSinkhole'
            $protectionBody | Should -Not -Match 'Test-FirewallActive'
            $protectionBody.Contains("if ((Get-Command -Name 'Test-FirewallActive' -ErrorAction SilentlyContinue) -and -not (Test-FirewallActive))") |
                Should -BeFalse
        }

        It "Verifies configured portal domains against the renderer's inclusive rules, not a hardcoded exact FW line" {
            # Regression: New-OpenPathLimitedCaptivePortalHostsDefinition renders configured
            # captive portal domains subdomain-inclusively (sslip hosts get a static mapping
            # plus 'FW >domain' and NO exact 'FW domain' line), so the recovery-host
            # verification must derive its expected lines from the same rule generator or
            # limited mode always rolls back for sslip-based portal fixtures.
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $recoveryHostStart = $moduleContent.IndexOf('function Test-OpenPathLimitedCaptivePortalRecoveryHost')
            $configurationStart = $moduleContent.IndexOf('function Set-OpenPathLimitedCaptivePortalAcrylicConfiguration')
            $recoveryHostBody = $moduleContent.Substring($recoveryHostStart, $configurationStart - $recoveryHostStart)

            Assert-ContentContainsAll -Content $recoveryHostBody -Needles @(
                'Get-OpenPathConfiguredCaptivePortalDomains',
                'Get-AcrylicForwardRules -Domain $Domain',
                'Get-AcrylicExactForwardRule -Domain $Domain',
                'foreach ($expectedRule in $expectedRules)'
            )
        }

        It "Bounds post-auth reconcile protected-mode evidence inside native host budget" {
            $scriptPath = (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            $modulePath = (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1")
            $scriptContent = Get-Content $scriptPath -Raw
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $scriptContent -Needles @(
                '$RecoveryDnsMaxAttempts',
                '$RecoveryDnsDelayMilliseconds',
                '$RecoveryDnsAttemptTimeoutSeconds',
                'Disable-OpenPathCaptivePortalMode -DnsMaxAttempts $RecoveryDnsMaxAttempts -DnsDelayMilliseconds $RecoveryDnsDelayMilliseconds -DnsAttemptTimeoutSeconds $RecoveryDnsAttemptTimeoutSeconds',
                'Get-OpenPathCaptivePortalProtectedModeExitEvidence -DnsMaxAttempts $RecoveryDnsMaxAttempts -DnsDelayMilliseconds $RecoveryDnsDelayMilliseconds -DnsAttemptTimeoutSeconds $RecoveryDnsAttemptTimeoutSeconds'
            )

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'function Get-OpenPathCaptivePortalProtectedModeExitEvidence',
                '[int]$DnsAttemptTimeoutSeconds = 0',
                'Test-DNSResolution -MaxAttempts $DnsMaxAttempts -DelayMilliseconds $DnsDelayMilliseconds -AttemptTimeoutSeconds $DnsAttemptTimeoutSeconds',
                'Test-DNSSinkhole -Domain ''this-should-be-blocked-test-12345.com'' -AttemptTimeoutSeconds $DnsAttemptTimeoutSeconds',
                'function Disable-OpenPathCaptivePortalMode',
                '[int]$DnsMaxAttempts = 12',
                '[int]$DnsDelayMilliseconds = 1000',
                '[int]$DnsAttemptTimeoutSeconds = 0'
            )
        }

        It "Writes post-auth reconcile success only when protected mode is fully restored" {
            $scriptPath = (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Invoke-OpenPathCaptivePortalAuthenticatedRestore',
                '$protectedModeRestored = ([bool]$disabled -and [bool]$postAuthEvidence.protectedModeRestored)',
                'success = $protectedModeRestored',
                'portalExitRoute = if ($protectedModeRestored) { "$Operation-authenticated" } else { "$Operation-authenticated-restore-failed" }',
                'protectedModeRestored = [bool]$postAuthEvidence.protectedModeRestored',
                'Invoke-OpenPathCaptivePortalAuthenticatedRestore -RequestId $requestId -Operation $operation -ResultPath $ResultPath -ProgressPath $ProgressPath',
                'Invoke-OpenPathCaptivePortalAuthenticatedRestore -RequestId $requestId -Operation $operation -ResultPath $ResultPath -ProgressPath $ProgressPath -TriggerHost $triggerHost'
            )
            $content | Should -Match 'if \(\$state -eq ''Authenticated''\)\s*\{\s*Invoke-OpenPathCaptivePortalAuthenticatedRestore -RequestId \$requestId -Operation \$operation -ResultPath \$ResultPath -ProgressPath \$ProgressPath -TriggerHost \$triggerHost'
            $content | Should -Not -Match 'if \(\$state -eq ''Authenticated'' -and \(Test-OpenPathCaptivePortalModeActive\)\)'
            $content | Should -Not -Match 'success = \$disabled\s+operation = \$operation'
        }

        It "Retries verified protected-mode restoration before clearing captive portal state" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $disableStart = $moduleContent.IndexOf('function Disable-OpenPathCaptivePortalMode')
            $exportStart = $moduleContent.IndexOf('Export-ModuleMember')
            $disableBody = $moduleContent.Substring($disableStart, $exportStart - $disableStart)

            Assert-ContentContainsAll -Content $disableBody -Needles @(
                '$maxRestoreAttempts = 3',
                'for ($attempt = 1; $attempt -le $maxRestoreAttempts; $attempt++)',
                'Restore-OpenPathCaptivePortalAcrylicHostState',
                'Restore-OpenPathProtectedMode -Config $Config',
                'Get-OpenPathCaptivePortalProtectedModeExitEvidence',
                '$restoreEvidence',
                '$restoreSucceeded = [bool]$restoreEvidence.localPostureRestored',
                '$postRestoreEvidence.localPostureRestored',
                'Clear-OpenPathCaptivePortalMarker',
                '$postClearEvidence.localPostureRestored'
            )

            $disableBody.IndexOf('$restoreSucceeded = [bool]$restoreEvidence.localPostureRestored') |
                Should -BeLessThan ($disableBody.IndexOf('Clear-OpenPathCaptivePortalMarker'))
            $disableBody.IndexOf('$postRestoreEvidence.localPostureRestored') |
                Should -BeLessThan ($disableBody.IndexOf('Clear-OpenPathCaptivePortalMarker'))
            $disableBody | Should -Match 'if \(-not \$restoreSucceeded\)[\s\S]*return \$false'
        }

        It "Never keeps a relaxed posture alive over upstream health when closing portal mode" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $disableStart = $moduleContent.IndexOf('function Disable-OpenPathCaptivePortalMode')
            $exportStart = $moduleContent.IndexOf('Export-ModuleMember')
            $disableBody = $moduleContent.Substring($disableStart, $exportStart - $disableStart)

            # The exit evidence separates the machine-local posture (loopback DNS,
            # normal Acrylic policy, sinkhole, firewall) from upstream resolution,
            # which is a network condition and must never gate the marker close.
            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                '$localPostureRestored = ($normalProtected -and $sinkholeHealthy -and ((-not $firewallExpected) -or $firewallHealthy))',
                'upstreamHealthy = $dnsResolutionHealthy',
                'localPostureRestored = $localPostureRestored'
            )
            Assert-ContentContainsAll -Content $disableBody -Needles @(
                'portal_closed_upstream_unhealthy'
            )
            $disableBody | Should -Not -Match '\$restoreSucceeded = \[bool\]\$restoreEvidence\.enforcementRestored'
            $disableBody | Should -Not -Match '\$restoreSucceeded = \[bool\]\$restoreEvidence\.dnsResolutionHealthy'
        }

        It "Closes expired captive portal markers from the per-minute watchdog cycle" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $helperContent = Get-Content $helperPath -Raw
            $moduleContent = Get-Content $modulePath -Raw
            $scriptContent = Get-Content $scriptPath -Raw

            # The per-cycle reads use -SkipExpiredRestore on purpose (no side
            # effects in a state read), so the prechecks must close an expired
            # marker explicitly instead of leaving it in limbo until a native-host
            # request or the update runtime happens to run.
            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'function Test-OpenPathCaptivePortalMarkerExpired',
                '''Test-OpenPathCaptivePortalMarkerExpired'','
            )
            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'Test-OpenPathCaptivePortalMarkerExpired -Marker $activeMarker',
                'failed to close expired captive portal marker; marker preserved'
            )
            Assert-ContentContainsAll -Content $scriptContent -Needles @(
                'Test-OpenPathCaptivePortalMarkerExpired'
            )
        }

        It "Closes any active captive portal marker immediately on authenticated detection and preserves the marker when restore fails" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $policyPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.CaptivePortalPolicy.ps1"
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $helperContent = Get-Content $helperPath -Raw
            $policyContent = Get-Content $policyPath -Raw
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                '$markerMode',
                '$captivityOutcome -eq ''closeAuthenticated''',
                'Disable-OpenPathCaptivePortalMode -Config $Config',
                'failed to close authenticated captive portal mode; marker preserved'
            )
            Assert-ContentContainsAll -Content $policyContent -Needles @(
                '$MarkerMode -ne ''''',
                '$CaptiveState -eq ''Authenticated''',
                'closeAuthenticated'
            )

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'keeping captive portal marker active',
                'protectedModeRestored',
                'markerCleared'
            )
        }

        It "Refreshes limited portal mode instead of restoring protected mode while the portal is still detected" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $policyPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.CaptivePortalPolicy.ps1"
            $helperContent = Get-Content $helperPath -Raw
            $moduleContent = Get-Content $modulePath -Raw
            $policyContent = Get-Content $policyPath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                '[switch]$SkipExpiredRestore',
                'if ($SkipExpiredRestore) { return $true }'
            )
            Assert-ContentContainsAll -Content $helperContent -Needles @(
                "Watchdog.CaptivePortalPolicy.ps1",
                'Get-OpenPathWatchdogCaptivePortalPolicyOutcome',
                'Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore',
                '$captivityOutcome -eq ''keepLimited''',
                '$portalRecoveryHosts = @($activeMarker.allowedHosts',
                'Enable-OpenPathCaptivePortalMode -State $captiveState -PortalRecoveryDomains $portalRecoveryHosts'
            )
            Assert-ContentContainsAll -Content $policyContent -Needles @(
                'function Get-OpenPathWatchdogCaptivePortalPolicyOutcome',
                'noAction',
                'keepLimited',
                'restoreProtected',
                'closeAuthenticated',
                'emergencyPassthrough',
                'unsafeMarker'
            )
            $helperContent.IndexOf('Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore') |
                Should -BeLessThan $helperContent.IndexOf('Test-OpenPathCaptivePortalState -TimeoutSec 3')
            $helperContent.IndexOf('$captivityOutcome = Get-OpenPathWatchdogCaptivePortalPolicyOutcome') |
                Should -BeLessThan $helperContent.IndexOf('$portalObservation.ShouldEnterPortal')
        }

        It "Runs passthrough emergency checks even when protected mode checks are otherwise skipped" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks',
                'Get-OpenPathCaptivePortalMarker',
                'Get-OpenPathActiveIpv4AdaptersMissingLocalDns',
                '$shouldRunProtectedModeChecks = [bool]$policyState.ProtectedModeEligible',
                'Disable-OpenPathCaptivePortalMode -Config $Config'
            )
        }

        It "Treats passthrough expiry as an emergency close and verifies full protected-mode restoration before clearing state" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'passthrough deadline expired',
                'failed to close expired captive portal $markerModeLabel marker',
                'Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue',
                '127.0.0.1',
                'CAPTIVE PORTAL RECOVERY',
                'acrylicNormalRestored',
                'localDnsLoopbackRestored',
                'markerCleared',
                'firewallExpectedActive',
                'firewallHealthy',
                'protectedModeRestored'
            )
            $content | Should -Not -Match 'Disable-OpenPathCaptivePortalMode[\s\S]*Restore-OriginalDNS'
        }

        It "Fails closed when expired marker restore fails: forces DNS to 127.0.0.1 and returns false" {
            # When Disable-OpenPathCaptivePortalMode fails on an expired marker,
            # Test-OpenPathCaptivePortalModeActive must NOT return true (which would
            # leave enforcement bypassed). It must force DNS back to 127.0.0.1 via
            # Set-LocalDNS and return false so the next cycle retries the full disable.
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'fail closed',
                'forcing DNS to 127.0.0.1',
                'Set-LocalDNS',
                'return $false'
            )
            # The fail-closed path must NOT return true when the disable fails
            $content | Should -Not -Match "failed to close expired captive portal \`$markerModeLabel marker[^`n]*`n[^`n]*return \`$true"
        }

        It "Uses hysteresis before entering or exiting captive portal mode" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $helperContent = Get-Content $helperPath -Raw
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'captive-portal-observation.json',
                'Update-OpenPathCaptivePortalObservation',
                '[int]$EnterPortalCount = 2',
                '[int]$ExitAuthenticatedCount = 1',
                '$DetectedState -eq ''Portal''',
                '$DetectedState -eq ''Authenticated''',
                'portalAgeSeconds',
                'minimumPortalElapsed',
                'shouldExitPortal',
                'PortalAgeSeconds',
                'AuthenticatedCount'
            )

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'Update-OpenPathCaptivePortalObservation -DetectedState $captiveState',
                '$portalObservation.ShouldEnterPortal',
                '$portalObservation.ShouldExitPortal',
                'PortalSince = $portalObservation.PortalSince',
                'PortalAgeSeconds = $portalObservation.PortalAgeSeconds',
                'AuthenticatedCount = $portalObservation.AuthenticatedCount',
                'MinimumPortalElapsed = $portalObservation.MinimumPortalElapsed',
                'ShouldExitPortal = $portalObservation.ShouldExitPortal'
            )

            $helperContent | Should -Not -Match "if \\(\\$captiveState -eq 'Portal'\\)"
            $helperContent | Should -Not -Match "\\$captiveState -eq 'NoNetwork'.*Enable-OpenPathCaptivePortalMode"
            $moduleContent | Should -Not -Match 'MinimumPortalSeconds\\s*=\\s*180'
            $moduleContent | Should -Not -Match 'authenticatedCount\\s+-ge\\s+\\$ExitAuthenticatedCount\\s+-and\\s+\\$minimumPortalElapsed'
        }

        It "Caps limited mode marker TTL to the bounded post-auth backstop" {
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                '$limitedModeTtlSeconds = [Math]::Min([Math]::Max(1, $TtlSeconds), 120)',
                '-TtlSeconds $limitedModeTtlSeconds'
            )
        }

        It "Clamps expiresAt to since + MaxLifetimeSeconds on re-arm and preserves normal TTL on first creation" {
            # Content assertions: the clamp logic and culture-safe parse must be present.
            $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "CaptivePortal.psm1"
            $moduleContent = Get-Content $modulePath -Raw

            $markerFnStart = $moduleContent.IndexOf('function Set-OpenPathCaptivePortalMarker')
            $markerFnEnd = $moduleContent.IndexOf("`nfunction ", $markerFnStart + 1)
            $markerFnBody = $moduleContent.Substring($markerFnStart, $markerFnEnd - $markerFnStart)

            Assert-ContentContainsAll -Content $markerFnBody -Needles @(
                '[int]$MaxLifetimeSeconds = 1800',
                '[DateTime]::Parse([string]$since, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()',
                '$hardDeadlineUtc = $sinceUtc.AddSeconds([Math]::Max(1, $MaxLifetimeSeconds))',
                '$expiresUtc = [DateTime]::UtcNow.AddSeconds([Math]::Max(1, $TtlSeconds))',
                'if ($expiresUtc -gt $hardDeadlineUtc)',
                '$expiresUtc = $hardDeadlineUtc',
                'expiresAt = $expiresUtc.ToString(''o'')'
            )

            # The clamp must come before the payload hashtable to avoid using the uncapped value.
            $markerFnBody.IndexOf('$hardDeadlineUtc = $sinceUtc.AddSeconds') |
                Should -BeLessThan $markerFnBody.IndexOf('expiresAt = $expiresUtc.ToString')

            # Behavioral assertion: re-arm with since far in the past is capped at the hard deadline.
            $module = Import-Module $modulePath -Force -PassThru
            $statePath = Join-Path $TestDrive "captive-portal-active-cap.json"

            $result = & $module {
                param([string]$StatePath)
                $script:CaptivePortalStatePath = $StatePath

                # Seed: write an initial marker whose 'since' is 31 minutes in the past,
                # simulating a marker that has been re-arming for longer than MaxLifetimeSeconds.
                $farPast = [DateTime]::UtcNow.AddSeconds(-1860).ToString('o')
                $initialJson = [ordered]@{
                    active = $true
                    state = 'Portal'
                    mode = 'limited'
                    allowedHosts = @()
                    configuredCaptivePortalDomains = @()
                    configuredCaptivePortalDomainsApplied = $false
                    bootstrapHosts = @()
                    redirectHosts = @()
                    resourceHosts = @()
                    observedRuntimeHosts = @()
                    pendingRuntimeHosts = @()
                    discoveryTruncated = $false
                    fallbackMode = 'none'
                    limitedModeReady = $false
                    expiresAt = [DateTime]::UtcNow.AddSeconds(300).ToString('o')
                    upstreamDns = ''
                    upstreamDnsSource = ''
                    upstreamUsableForLimited = $false
                    upstreamVerified = $false
                    dnsResetAt = ''
                    upstreamCapturedAt = ''
                    passthroughEgress = $null
                    since = $farPast
                    updatedAt = $farPast
                } | ConvertTo-Json -Depth 8
                $initialJson | Set-Content -Path $StatePath -Encoding UTF8 -Force

                # Re-arm with a normal TtlSeconds of 300 s.
                Set-OpenPathCaptivePortalMarker -State 'Portal' -TtlSeconds 300 -MaxLifetimeSeconds 1800 | Out-Null

                Get-OpenPathCaptivePortalMarker
            } $statePath

            # since must be preserved as the far-past timestamp.
            # ConvertFrom-Json deserializes ISO-8601 strings into [DateTime] objects with the
            # correct Kind (Utc for Z-suffix, Local for +offset). Use .ToUniversalTime() directly.
            $reArmedMarker = Get-Content $statePath -Raw | ConvertFrom-Json
            $reArmedMarker.since | Should -Not -BeNullOrEmpty
            $sinceBack = ([DateTime]$reArmedMarker.since).ToUniversalTime()
            $sinceBack | Should -BeLessThan ([DateTime]::UtcNow.AddSeconds(-1800))

            # expiresAt must be <= since + MaxLifetimeSeconds (hard deadline already passed).
            $expiresBack = ([DateTime]$reArmedMarker.expiresAt).ToUniversalTime()
            $hardDeadline = $sinceBack.AddSeconds(1800)
            $expiresBack | Should -BeLessOrEqual $hardDeadline

            # Separate check: a fresh marker (no existing state) with a normal TTL is NOT clamped.
            # Use a distinct state-path so there is no residual marker from the re-arm phase.
            $freshStatePath = Join-Path $TestDrive "captive-portal-active-fresh.json"

            $beforeFreshUtc = [DateTime]::UtcNow
            & $module {
                param([string]$StatePath)
                $script:CaptivePortalStatePath = $StatePath
                Set-OpenPathCaptivePortalMarker -State 'Portal' -TtlSeconds 300 -MaxLifetimeSeconds 1800 | Out-Null
            } $freshStatePath

            # ConvertFrom-Json preserves Kind from the ISO-8601 suffix; use ToUniversalTime() directly.
            $freshRaw = Get-Content $freshStatePath -Raw | ConvertFrom-Json
            $freshExpires = ([DateTime]$freshRaw.expiresAt).ToUniversalTime()
            $freshSince = ([DateTime]$freshRaw.since).ToUniversalTime()
            # For a fresh marker: expiresAt should be approximately since + 300 s (ttl),
            # well under the since + 1800 s hard deadline, so the clamp must NOT trigger.
            $freshExpires | Should -BeGreaterThan ($beforeFreshUtc.AddSeconds(290))
            $freshExpires | Should -BeLessOrEqual ($freshSince.AddSeconds(1800))
        }

        It "Suppresses autonomous captive-portal entry when split DNS is active" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            # Extract just the Invoke-OpenPathWatchdogPrechecks function body for precise assertions.
            $prechecksStart = $content.IndexOf('function Invoke-OpenPathWatchdogPrechecks')
            $prechecksEnd = $content.IndexOf("`nfunction ", $prechecksStart + 1)
            $prechecksBody = $content.Substring($prechecksStart, $prechecksEnd - $prechecksStart)

            Assert-ContentContainsAll -Content $prechecksBody -Needles @(
                'if ($splitDnsActive -and $captivityOutcome -eq ''keepLimited'')',
                'Test-OpenPathSplitDnsActive',
                'split DNS active; not entering captive portal mode'
            )

            # The split-DNS guard must appear before the first Enable-OpenPathCaptivePortalMode call
            # in the prechecks body, so autonomous entry is suppressed before it can happen.
            $guardIndex = $prechecksBody.IndexOf('if ($splitDnsActive -and $captivityOutcome -eq ''keepLimited'')')
            $firstEnableIndex = $prechecksBody.IndexOf('Enable-OpenPathCaptivePortalMode')
            $guardIndex | Should -BeGreaterThan -1
            $firstEnableIndex | Should -BeGreaterThan -1
            $guardIndex | Should -BeLessThan $firstEnableIndex
        }

        It "Emits a health event when a captive portal is detected with no declared domains" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'captive_portal_detected_no_declared_domains',
                'Get-OpenPathConfiguredCaptivePortalDomains'
            )
        }

        It "Recovery runner leaf dot-sources standalone and rejects traversal request ids" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1")
            Get-Command Invoke-OpenPathCaptivePortalRecoveryQueue -ErrorAction Stop | Out-Null
            Test-OpenPathRecoveryRequestId -RequestId '..\..\evil' | Should -BeFalse
            Test-OpenPathRecoveryRequestId -RequestId ([Guid]::NewGuid().ToString('N')) | Should -BeTrue
            $MaxRequestAgeSeconds | Should -Be 60
            $RecentSuccessSeconds | Should -Be 30
        }

        It "Recovery runner leaf never defines the harness-patched state probe" {
            $leafContent = Get-Content (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "CaptivePortal.RecoveryRunner.ps1") -Raw
            $leafContent | Should -Not -Match 'function Get-OpenPathCaptivePortalRecoveryState'
            $leafContent | Should -Not -Match 'captive-portal-recovery-fixture-state\.json'
            $leafContent | Should -Not -Match 'direct-runner-captive-portal-navigation'
        }

        It "W-4: recovery result writer refuses to escape the result directory" {
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "CaptivePortal.RecoveryRunner.ps1")

            $resultPath = Join-Path $TestDrive 'result-writer-traversal'
            New-Item -ItemType Directory -Path $resultPath -Force | Out-Null
            $escaped = Join-Path (Split-Path $resultPath -Parent) 'evil-result.json'

            { Write-OpenPathCaptivePortalRecoveryResult -ResultPath $resultPath -RequestId '..\evil-result' -Payload @{ success = $false } } |
                Should -Throw
            Test-Path $escaped | Should -BeFalse
        }

        It "Stamps requestId and ISO-8601 completedAt into recovery results" {
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "CaptivePortal.RecoveryRunner.ps1")

            $resultPath = Join-Path $TestDrive 'result-stamping'
            $written = Write-OpenPathCaptivePortalRecoveryResult -ResultPath $resultPath -RequestId 'stamp-check' -Payload @{ success = $true }
            $payload = Get-Content $written -Raw | ConvertFrom-Json
            $payload.requestId | Should -Be 'stamp-check'
            { [DateTimeOffset]::Parse([string]$payload.completedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind) } |
                Should -Not -Throw
        }

        It "Rejects requests older than MaxRequestAgeSeconds with a StaleRequest result and removes the request file" {
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "CaptivePortal.RecoveryRunner.ps1")
            function Write-OpenPathLog { param([Parameter(ValueFromPipeline = $true)]$Message, $Level) }
            function Select-OpenPathCaptivePortalAllowedRecoveryHosts { param([string[]]$RequestedHosts = @()) @() }

            $requestPath = Join-Path $TestDrive 'request-stale.json'
            $resultPath = Join-Path $TestDrive 'result-stale'
            $progressPath = Join-Path $TestDrive 'progress-stale'
            @{ requestId = 'stale-request'; createdAtUtc = ([DateTime]::UtcNow.AddSeconds(-120)).ToString('o') } |
                ConvertTo-Json -Depth 4 | Set-Content -Path $requestPath -Encoding UTF8

            $envelope = [PSCustomObject]@{
                File = Get-Item $requestPath
                Request = (Get-Content $requestPath -Raw | ConvertFrom-Json)
            }

            Invoke-OpenPathCaptivePortalRecoveryRequest -RequestEnvelope $envelope -ResultPath $resultPath -ProgressPath $progressPath -NowUtc ([DateTime]::UtcNow)

            $result = Get-Content (Join-Path $resultPath 'stale-request.json') -Raw | ConvertFrom-Json
            $result.success | Should -BeFalse
            $result.state | Should -Be 'StaleRequest'
            Test-Path $requestPath | Should -BeFalse
        }

        It "Logs a warning and returns when the recovery queue is empty" {
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "CaptivePortal.RecoveryRunner.ps1")
            $script:CapturedRecoveryLogs = @()
            function Write-OpenPathLog { param([Parameter(ValueFromPipeline = $true)]$Message, $Level) $script:CapturedRecoveryLogs += [string]$Message }
            function Get-OpenPathCapabilityStoragePath {
                param([string]$Name, [string]$OpenPathRoot)
                Join-Path $TestDrive "empty-queue-$Name"
            }

            Invoke-OpenPathCaptivePortalRecoveryQueue -OpenPathRoot $TestDrive

            @($script:CapturedRecoveryLogs) | Should -Contain 'Captive portal recovery: no pending request found'
        }
    }

    Context "Integrity checks" {
        It "Verifies baseline integrity and handles tampering" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $healthPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointHealth.ps1"
            $content = Get-Content $helperPath -Raw
            $healthContent = Get-Content $healthPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Test-OpenPathIntegrity',
                'Restore-OpenPathIntegrity'
            )
            Assert-ContentContainsAll -Content $healthContent -Needles @(
                'TAMPERED'
            )
        }

        It "defers when an update record appears while waiting for the lock" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
            $root = Join-Path $TestDrive ('integrity-recheck-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.IntegrityCycle.$([guid]::NewGuid().ToString('N'))"
            $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.IntegrityAgent.$([guid]::NewGuid().ToString('N'))"
            $script:intReasons = 0
            $script:intChecks = 0
            $script:intLogs = @()
            function Get-OpenPathWatchdogUnfinishedUpdateReason {
                param($OpenPathRoot)
                $script:intReasons++
                if ($script:intReasons -gt 1) { return 'journal' }
                return ''
            }
            function Test-OpenPathIntegrity {
                $script:intChecks++
                [pscustomobject]@{ BaselinePresent = $true; Healthy = $true }
            }
            function Read-OpenPathStaleFailsafeState { param($Path) [pscustomobject]@{ Active = $false } }
            function Write-OpenPathLog {
                param($Message, $Level)
                $script:intLogs += [string]$Message
            }

            $result = Invoke-OpenPathWatchdogIntegrityStage `
                -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) `
                -OpenPathRoot $root `
                -StaleFailsafeStatePath (Join-Path $root 'data/stale-failsafe-state.json')

            $script:intChecks | Should -Be 0
            $result.Facts.IntegrityTampered | Should -BeFalse
            ($script:intLogs -join "`n") | Should -Match 'integrity check deferred'
        }

        It "Protects runtime and native update helpers in the integrity baseline" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Common.Integrity.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$script:OpenPathRoot\lib\Update.Runtime.psm1',
                '$script:OpenPathRoot\lib\internal\CapabilityStorage.ps1',
                '$script:OpenPathRoot\lib\internal\NativeHost.Actions.ps1',
                '$script:OpenPathRoot\lib\internal\EndpointStateReconciler.ps1',
                '$script:OpenPathRoot\lib\internal\Watchdog.Runtime.ps1'
            )
        }

        It "Includes SYSTEM-task scripts in the integrity baseline to detect script tampering before execution" {
            # Finding #12: standard users have GRGX on the scheduled-task scripts
            # OpenPath-RuntimeDependencyApply and OpenPath-CaptivePortalRecovery.
            # Replacing either script yields SYSTEM execution. Both must be in the
            # integrity baseline so tampering is detected at the next watchdog cycle.
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Common.Integrity.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$script:OpenPathRoot\scripts\Apply-RuntimeDependencyQueue.ps1',
                '$script:OpenPathRoot\scripts\Recover-CaptivePortal.ps1',
                '$script:OpenPathRoot\lib\internal\CaptivePortal.RecoveryRunner.ps1'
            )
        }

        It "W-5: baselines the SYSTEM dot-sourced bootstrap, native-host, and install helpers" {
            # WindowsRoot.ps1 (resolves $OpenPathRoot for every SYSTEM script), the
            # native-messaging host, and the lib\install\*.ps1 helpers are all dot-sourced
            # under SYSTEM. Replacing any yields SYSTEM execution, so they must be in the
            # integrity baseline.
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Common.Integrity.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$script:OpenPathRoot\lib\internal\WindowsRoot.ps1',
                '$script:OpenPathRoot\scripts\OpenPath-NativeHost.ps1',
                '$script:OpenPathRoot\lib\install'
            )
        }

        It "<Name>" -ForEach @(
            @{ Name = 'Defers the integrity check while a self-update holds the agent update lock'; LockAcquired = $false; ExpectedChecks = 0 }
            @{ Name = 'Checks integrity under the agent update lock and releases it afterwards'; LockAcquired = $true; ExpectedChecks = 1 }
        ) {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            . $helperPath
            # The dot-source above defines the real reconciler in this scope, where it shadows
            # global stubs; without this local stub the watchdog repairs the host (local DNS,
            # Acrylic start type) and leaves a hosted runner without DNS.
            function Invoke-OpenPathEndpointStateRepairPlan { param($Plan, $Config, $BlockedPaths) }

            $global:OpenPathTestLockAcquired = $LockAcquired
            $global:OpenPathTestIntegrityChecks = 0
            $global:OpenPathTestIntegrityRestores = 0
            $global:OpenPathTestLockReleases = 0
            $mockNames = @(
                'Enter-OpenPathAgentUpdateLock', 'Exit-OpenPathAgentUpdateLock', 'Test-OpenPathIntegrity',
                'Restore-OpenPathIntegrity', 'Test-OpenPathCaptivePortalModeActive', 'Test-OpenPathCaptivePortalState',
                'Get-OpenPathConfiguredCaptivePortalDomains', 'Test-OpenPathStudentEgressFloorDrift',
                'Test-OpenPathRuntimeDependencyQueue', 'Test-FirewallActive', 'Test-DNSResolution', 'Test-DNSSinkhole',
                'Test-OpenPathDnsFailsafeState', 'Test-OpenPathPolicyFailOpenMarker', 'Increment-WatchdogFailCount',
                'Reset-WatchdogFailCount', 'Write-OpenPathLog'
            )
            function global:Test-OpenPathIntegrity {
                $global:OpenPathTestIntegrityChecks++
                [pscustomobject]@{ BaselinePresent = $true; Healthy = $false; TamperedFiles = @('C:\OpenPath\lib\DNS.psm1'); MissingFiles = @() }
            }
            function global:Restore-OpenPathIntegrity {
                param($IntegrityResult)
                $global:OpenPathTestIntegrityRestores++
                [pscustomobject]@{ Healthy = $true }
            }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
            function global:Test-OpenPathCaptivePortalState { return 'Direct' }
            function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
            function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
            function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
            function global:Test-FirewallActive { return $true }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { return $true }
            function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
            function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
            function global:Increment-WatchdogFailCount { return 1 }
            function global:Reset-WatchdogFailCount { return 0 }
            function global:Write-OpenPathLog {}

            $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.IntegrityChecksAgent.$([guid]::NewGuid().ToString('N'))"
            $holder = $null
            try {
                if (-not $LockAcquired) {
                    $lockPath = Get-OpenPathEndpointLockFilePath -Name $script:OpenPathAgentUpdateLockName
                    $ready = [System.Threading.ManualResetEventSlim]::new($false)
                    $release = [System.Threading.ManualResetEventSlim]::new($false)
                    $holder = [powershell]::Create()
                    $null = $holder.AddScript({
                            param($LockPath, $Ready, $Release)
                            $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                            $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                            $Ready.Set()
                            $null = $Release.Wait(15000)
                            try { $stream.SetLength(0); $stream.Flush() } catch { }
                            $stream.Dispose()
                        }).AddArgument($lockPath).AddArgument($ready).AddArgument($release)
                    $handle = $holder.BeginInvoke()
                    $ready.Wait(5000) | Should -BeTrue
                }

                $null = Invoke-OpenPathWatchdogChecks `
                    -Config ([pscustomobject]@{ enableNonAdminAppControl = $false }) `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot $TestDrive `
                    -StaleFailsafeStatePath (Join-Path $TestDrive 'stale-failsafe-state.json')

                $global:OpenPathTestIntegrityChecks | Should -Be $ExpectedChecks
                $global:OpenPathTestIntegrityRestores | Should -Be $ExpectedChecks

                if ($holder) {
                    $release.Set()
                    try { $null = $holder.EndInvoke($handle) } catch { }
                    $holder.Dispose()
                    $holder = $null
                }

                $probePath = Get-OpenPathEndpointLockFilePath -Name $script:OpenPathAgentUpdateLockName
                $probeStream = $null
                $free = $false
                try {
                    $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $probePath))
                    $probeStream = [System.IO.File]::Open($probePath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    $free = $true
                }
                catch { $free = $false }
                finally { if ($probeStream) { $probeStream.Dispose() } }
                $free | Should -BeTrue
            }
            finally {
                if ($holder) {
                    try { $release.Set() } catch { }
                    try { $null = $holder.EndInvoke($handle) } catch { }
                    $holder.Dispose()
                }
                foreach ($name in $mockNames) {
                    Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
                }
                Remove-Variable -Scope Global -Name OpenPathTestLockAcquired, OpenPathTestIntegrityChecks, OpenPathTestIntegrityRestores, OpenPathTestLockReleases -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Acrylic service start type" {
        It "Repairs a non-automatic Acrylic start type without reporting a health issue" {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointStateReconciler.ps1")
            $policyState = [pscustomobject]@{ ProtectedModeEligible = $true }

            $plan = New-OpenPathWatchdogProtectedModeRepairPlan -PolicyState $policyState -AcrylicServiceAutoStart:$false
            @($plan.Actions) | Should -Be @('SetAcrylicServiceAutoStart')
            @($plan.Issues).Count | Should -Be 0

            (New-OpenPathWatchdogProtectedModeRepairPlan -PolicyState $policyState).Actions.Count | Should -Be 0
            (New-OpenPathWatchdogProtectedModeRepairPlan -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $false }) -AcrylicServiceAutoStart:$false).Actions.Count | Should -Be 0

            $script:autoStartCalls = 0
            function Set-OpenPathDnsEngineAutoStart { $script:autoStartCalls++; return $true }
            function Write-OpenPathLog { param($Message, $Level) }
            $result = Invoke-OpenPathEndpointStateRepairPlan -Plan $plan -Config $null
            $script:autoStartCalls | Should -Be 1
            @($result.AppliedActions) | Should -Be @('SetAcrylicServiceAutoStart')
        }

        It "Feeds the Acrylic start type from the service into the watchdog plan" {
            $content = Get-Content (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1") -Raw
            $content | Should -Match "-AcrylicServiceAutoStart:\(-not \`$dnsService -or -not \`$dnsService\.PSObject\.Properties\['StartType'\] -or \(\[string\]\`$dnsService\.StartType\) -eq 'Automatic'\)"
        }
    }

    Context "Watchdog health states" {
        It "Uses the shared endpoint reconciler for protected DNS and firewall repair ordering" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $stateHelperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointPolicyState.ps1"
            $reconcilerPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointStateReconciler.ps1"
            $helperContent = Get-Content $helperPath -Raw
            $stateContent = Get-Content $stateHelperPath -Raw
            $reconcilerContent = Get-Content $reconcilerPath -Raw

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'EndpointPolicyState.ps1',
                'EndpointStateReconciler.ps1',
                'Get-OpenPathEndpointPolicyState',
                'New-OpenPathWatchdogProtectedModeRepairPlan',
                'Invoke-OpenPathEndpointStateRepairPlan'
            )

            Assert-ContentContainsAll -Content $stateContent -Needles @(
                'function Get-OpenPathEndpointPolicyState',
                'FailOpenActive',
                'ProtectedModeEligible'
            )

            Assert-ContentContainsAll -Content $reconcilerContent -Needles @(
                'function New-OpenPathWatchdogProtectedModeRepairPlan',
                'StartAcrylicService',
                'RestartAcrylicService',
                'SetOpenPathFirewall',
                'SetLocalDns'
            )
        }

        It "Reports FAIL_OPEN, STALE_FAILSAFE and CRITICAL states" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $helperContent = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Get-OpenPathWatchdogOutcome',
                'Send-OpenPathHealthReport'
            )

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'FAIL_OPEN',
                'STALE_FAILSAFE',
                'CRITICAL'
            )
        }

        It "Does not repair protected DNS or firewall while the local fail-open marker is active" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $helperContent = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '-FailOpenActive $checkResult.FailOpenActive'
            )

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                '$policyState = Get-OpenPathEndpointPolicyState',
                '$shouldRunProtectedModeChecks = [bool]$policyState.ProtectedModeEligible',
                'Watchdog: local fail-open whitelist marker active; skipping protected-mode DNS/firewall recovery',
                "FailOpenActive = [bool]`$facts['PolicyState'].FailOpenActive"
            )

            $healthPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointHealth.ps1"
            $healthContent = Get-Content $healthPath -Raw
            $healthContent | Should -Match "\`$status = 'FAIL_OPEN'"
            $healthContent | Should -Match 'fail_open_active'
        }

        It "Runs the egress floor invariant before the network-dependent watchdog prechecks" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $content = Get-Content $scriptPath -Raw

            $invariantIndex = $content.IndexOf('Invoke-OpenPathWatchdogEgressFloorInvariantCheck')
            $precheckIndex = $content.IndexOf('Invoke-OpenPathWatchdogPrechecks')
            $invariantIndex | Should -BeGreaterThan -1
            $precheckIndex | Should -BeGreaterThan -1
            $invariantIndex | Should -BeLessThan $precheckIndex
        }

        It "Repairs local DNS when any active IPv4 adapter is missing loopback DNS" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $reconcilerPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointStateReconciler.ps1"
            $helperContent = Get-Content $helperPath -Raw
            $reconcilerContent = Get-Content $reconcilerPath -Raw

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'function Get-OpenPathActiveIpv4AdaptersMissingLocalDns',
                'Get-NetAdapter -ErrorAction SilentlyContinue',
                'Get-DnsClientServerAddress -AddressFamily IPv4 -InterfaceIndex $interfaceIndex',
                'active IPv4 adapters missing local DNS',
                '-AffectedLocalDnsAdapterNames $affectedAdapterNames',
                '$shouldRunProtectedModeChecks'
            )

            Assert-ContentContainsAll -Content $reconcilerContent -Needles @(
                '[string[]]$AffectedLocalDnsAdapterNames = @()',
                '$adapterSuffix',
                '$actions += ''SetLocalDns'''
            )
        }

        It "Treats loopback behind another resolver as missing local DNS (primary-position check)" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $helperContent = Get-Content $helperPath -Raw
            $start = $helperContent.IndexOf('function Test-OpenPathAdapterDnsLoopbackPrimary')
            $end = $helperContent.IndexOf('function Get-OpenPathActiveIpv4AdaptersMissingLocalDns')
            . ([scriptblock]::Create($helperContent.Substring($start, $end - $start)))

            Test-OpenPathAdapterDnsLoopbackPrimary -ServerAddresses @('127.0.0.1') | Should -BeTrue
            Test-OpenPathAdapterDnsLoopbackPrimary -ServerAddresses @('127.0.0.1', '8.8.8.8') | Should -BeTrue
            Test-OpenPathAdapterDnsLoopbackPrimary -ServerAddresses @('8.8.8.8', '127.0.0.1') | Should -BeFalse
            Test-OpenPathAdapterDnsLoopbackPrimary -ServerAddresses @() | Should -BeFalse

            $helperContent | Should -Match 'Test-OpenPathAdapterDnsLoopbackPrimary -ServerAddresses \$serverAddresses'
            $helperContent | Should -Not -Match "serverAddresses -notcontains '127\.0\.0\.1'"
        }
    }

    Context "Split DNS topology drift" {
        It "Refreshes the split-DNS portal topology when the network resolvers drift" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Test-OpenPathSplitDnsTopologyDrift',
                'split-DNS portal upstreams drifted',
                'Update-OpenPathDnsPolicy -WhitelistedDomains @($WhitelistSections.Whitelist)',
                'Set-OpenPathFirewall @firewallParameters'
            )

            $shouldRunIndex = $content.IndexOf('$shouldRunProtectedModeChecks = [bool]$policyState.ProtectedModeEligible')
            $driftCallIndex = $content.IndexOf('Test-OpenPathSplitDnsTopologyDrift')
            $driftCallIndex | Should -BeGreaterThan $shouldRunIndex
        }
    }

    Context "DNS probe selection" {
        It "Relies on the shared DNS probe instead of a hard-coded public domain" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $helperContent = Get-Content $helperPath -Raw

            $content.Contains('Test-DNSResolution -Domain "google.com"') | Should -BeFalse
            Assert-ContentContainsAll -Content $content -Needles @(
                '. (Join-Path $OpenPathRoot ''lib\internal\Watchdog.Runtime.ps1'')',
                'Invoke-OpenPathWatchdogChecks'
            )
            $helperContent.Contains('(Test-DNSResolution)') | Should -BeTrue
        }
    }

    Context "Checkpoint recovery" {
        It "Attempts checkpoint recovery when watchdog reaches CRITICAL" {
            $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $helperContent = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Get-OpenPathWatchdogOutcome'
            )

            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'enableCheckpointRollback',
                'Restore-CheckpointFromWatchdog'
            )

            $healthPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointHealth.ps1"
            (Get-Content $healthPath -Raw) | Should -Match 'Checkpoint rollback restored DNS state'
        }

        Context "Checkpoint lock scope" {
            BeforeEach {
                . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
                $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Checkpoint.$([guid]::NewGuid().ToString('N'))"
                $script:cpSections = [pscustomobject]@{ IsDisabled = $false }
                $script:cpRestores = 0
                $script:cpAttempted = $null
                $script:cpLockBusyDuringRestore = $false

                function Get-OpenPathWhitelistSectionsFromFile {
                    param([string]$Path)
                    return $script:cpSections
                }
                function Resolve-OpenPathEndpointHealthStatus {
                    param($Issues, $ReasonCodes, $RecoveryEligibleIssues, $ModeReportedStatus, $IntegrityTampered, $PortalModeActive, $CurrentFailCount, $FailCountMode, $CheckpointRollbackEnabled, $InformationalReasonCodes)
                    [pscustomobject]@{
                        Status                = 'CRITICAL'
                        CheckpointRollbackDue = $true
                        FailCountAction       = 'none'
                        ResetFailCount        = $false
                    }
                }
                function Complete-OpenPathEndpointHealthStatus {
                    param($Resolved, $Issues, $ReasonCodes, $StaleFailsafeActive, $IntegrityTampered, $FailOpenActive, $FailureModeActive, $FailureModeOpenActive, $DnsFailureClass, $PortalModeActive, $CheckpointAttempted, $CheckpointRecovered)
                    $script:cpAttempted = $CheckpointAttempted
                    [pscustomobject]@{ ResetFailCount = $false; Status = 'CRITICAL' }
                }
                function Restore-CheckpointFromWatchdog {
                    param($Config, $OpenPathRoot)
                    $script:cpRestores++
                    $lockPath = Get-OpenPathEndpointLockFilePath -Name $script:OpenPathUpdateCycleLockName
                    $probe = [powershell]::Create()
                    $null = $probe.AddScript({
                            param($LockPath)
                            $s = $null
                            try {
                                $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                                $s = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                                return $false
                            }
                            catch { return $true }
                            finally { if ($s) { $s.Dispose() } }
                        }).AddArgument($lockPath)
                    $script:cpLockBusyDuringRestore = [bool]($probe.Invoke() | Select-Object -Last 1)
                    $probe.Dispose()
                    return $true
                }
                function Write-OpenPathLog { param($Message, $Level) }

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

            It "does not attempt checkpoint rollback while an update cycle holds the lock" {
                $holder = Start-TestMutexHolder -Name $script:OpenPathUpdateCycleLockName
                try {
                    $result = Get-OpenPathWatchdogOutcome `
                        -Config ([pscustomobject]@{ enableCheckpointRollback = $true }) `
                        -Issues @('issue') `
                        -RecoveryEligibleIssues @('issue') `
                        -StaleFailsafeActive $false `
                        -IntegrityTampered $false `
                        -FailOpenActive $false `
                        -PortalModeActive $false `
                        -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                        -OpenPathRoot $TestDrive

                    $script:cpRestores | Should -Be 0
                    $script:cpAttempted | Should -BeFalse
                    $result.Status | Should -Be 'CRITICAL'
                }
                finally {
                    Stop-TestMutexHolder -Holder $holder
                }
            }

            It "does not attempt checkpoint rollback for a classroom disabled under the lock" {
                $script:cpSections = [pscustomobject]@{ IsDisabled = $true }

                $result = Get-OpenPathWatchdogOutcome `
                    -Config ([pscustomobject]@{ enableCheckpointRollback = $true }) `
                    -Issues @('issue') `
                    -RecoveryEligibleIssues @('issue') `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot $TestDrive

                $script:cpRestores | Should -Be 0
                $script:cpAttempted | Should -BeFalse
            }

            It "runs checkpoint rollback under the update cycle lock" {
                $result = Get-OpenPathWatchdogOutcome `
                    -Config ([pscustomobject]@{ enableCheckpointRollback = $true }) `
                    -Issues @('issue') `
                    -RecoveryEligibleIssues @('issue') `
                    -StaleFailsafeActive $false `
                    -IntegrityTampered $false `
                    -FailOpenActive $false `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath (Join-Path $TestDrive 'fails.txt') `
                    -OpenPathRoot $TestDrive

                $script:cpRestores | Should -Be 1
                $script:cpLockBusyDuringRestore | Should -BeTrue
                $script:cpAttempted | Should -BeTrue
            }
        }

        It "Does not let SSE listener failures alone trigger checkpoint rollback" {
            $helperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
            $healthPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointHealth.ps1"
            $content = Get-Content $helperPath -Raw
            $healthContent = Get-Content $healthPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$recoveryEligibleIssues = @()',
                '$issues += "SSE listener not running"'
            )
            $healthContent | Should -Match '(?s)\$shouldIncrementFailCount = .*RecoveryEligibleIssues.*PortalModeActive'
            $content.Contains('$recoveryEligibleIssues += "SSE listener not running"') | Should -BeFalse
        }
    }
}

Describe "Bridged VM networking neutralization wiring" {
    It "Watchdog detects bridged adapters and routes them through the repair plan when blockBridgedAdapters is set" {
        $watchdogPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
        $content = Get-Content $watchdogPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            'blockBridgedAdapters',
            'Get-OpenPathAdaptersWithBridgeFilters',
            '-BridgeFiltersDetected:$true',
            'bridged VM networking detected on adapters'
        )
    }

    It "Reconciler maps the bridge-filter detection to the DisableBridgeFilters action and dispatch" {
        $reconcilerPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointStateReconciler.ps1"
        $content = Get-Content $reconcilerPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            '$BridgeFiltersDetected',
            'DisableBridgeFilters',
            'Disable-OpenPathBridgeFilters'
        )
    }

    It "Default installer config enables blockBridgedAdapters so bridge enforcement is active out of the box" {
        $firewallCatalogPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Firewall.Catalog.ps1"
        $configHelperPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "install") "Installer.Config.ps1"
        . $firewallCatalogPath
        . $configHelperPath

        $config = New-OpenPathInstallerConfig `
            -AgentVersion 'test-version' `
            -PrimaryDNS '8.8.8.8'

        $config.blockBridgedAdapters | Should -BeTrue
    }
}

Describe "AppControl and watchdog health contract" {
    BeforeAll {
        $script:watchdogRuntimePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
    }

    It "accepts a SYSTEM Highest recurring watchdog task only when its canonical action is exact" {
        . $script:watchdogRuntimePath
        $expectedAction = 'C:\OpenPath\scripts\Test-DNSHealth.ps1'

        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{
                Name = 'OpenPath-Watchdog'
                Script = 'scripts\Test-DNSHealth.ps1'
            }
        }
        function global:Get-ScheduledTask {
            param([string]$TaskName)
            [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Actions = @([pscustomobject]@{
                    Execute = 'PowerShell.exe'
                    Arguments = "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$expectedAction`""
                })
                Principal = [pscustomobject]@{ UserId = 'SYSTEM'; RunLevel = 'Highest' }
                Triggers = @([pscustomobject]@{
                    Enabled = $true
                    Repetition = [pscustomobject]@{ Interval = 'PT1M' }
                })
            }
        }
        function global:Test-Path {
            param([string]$LiteralPath, [string]$PathType)
            return $true
        }

        try {
            $result = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'

            $result.Healthy | Should -BeTrue
            $result.Present | Should -BeTrue
            $result.Enabled | Should -BeTrue
            $result.Runnable | Should -BeTrue
            $result.ReasonCodes | Should -BeNullOrEmpty
        }
        finally {
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask, Function:\Test-Path -ErrorAction SilentlyContinue
        }
    }

    It "rejects -File text embedded inside a -Command argument" {
        . $script:watchdogRuntimePath
        $expectedAction = 'C:\OpenPath\scripts\Test-DNSHealth.ps1'
        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{ Name = 'OpenPath-Watchdog'; Script = 'scripts\Test-DNSHealth.ps1' }
        }
        function global:Get-ScheduledTask {
            param([string]$TaskName)
            [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Actions = @([pscustomobject]@{
                    Execute = 'PowerShell.exe'
                    Arguments = "-Command `"Write-Output '-File $expectedAction'`""
                })
                Principal = [pscustomobject]@{ UserId = 'S-1-5-18'; RunLevel = 'Highest' }
                Triggers = @([pscustomobject]@{
                    Enabled = $true
                    Repetition = [pscustomobject]@{ Interval = 'PT1M' }
                })
            }
        }
        function global:Test-Path {
            param([string]$LiteralPath, [string]$PathType)
            return $true
        }

        try {
            $result = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'

            $result.Healthy | Should -BeFalse
            $result.ReasonCodes | Should -Contain 'watchdog_task_not_runnable'
        }
        finally {
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask, Function:\Test-Path -ErrorAction SilentlyContinue
        }
    }

    It "rejects a watchdog task whose canonical health script is missing" {
        . $script:watchdogRuntimePath
        $expectedAction = 'C:\OpenPath\scripts\Test-DNSHealth.ps1'
        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{ Name = 'OpenPath-Watchdog'; Script = 'scripts\Test-DNSHealth.ps1' }
        }
        function global:Get-ScheduledTask {
            param([string]$TaskName)
            [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Actions = @([pscustomobject]@{
                    Execute = 'PowerShell.exe'
                    Arguments = "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$expectedAction`""
                })
                Principal = [pscustomobject]@{ UserId = 'S-1-5-18'; RunLevel = 'Highest' }
                Triggers = @([pscustomobject]@{
                    Enabled = $true
                    Repetition = [pscustomobject]@{ Interval = 'PT1M' }
                })
            }
        }
        function global:Test-Path {
            param([string]$LiteralPath, [string]$PathType)
            return $false
        }

        try {
            $result = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'

            $result.Healthy | Should -BeFalse
            $result.ReasonCodes | Should -Contain 'watchdog_task_not_runnable'
        }
        finally {
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask, Function:\Test-Path -ErrorAction SilentlyContinue
        }
    }

    It "rejects an expired recurring watchdog trigger" {
        . $script:watchdogRuntimePath
        $expectedAction = 'C:\OpenPath\scripts\Test-DNSHealth.ps1'
        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{ Name = 'OpenPath-Watchdog'; Script = 'scripts\Test-DNSHealth.ps1' }
        }
        function global:Get-ScheduledTask {
            param([string]$TaskName)
            [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Actions = @([pscustomobject]@{
                    Execute = 'PowerShell.exe'
                    Arguments = "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$expectedAction`""
                })
                Principal = [pscustomobject]@{ UserId = 'SYSTEM'; RunLevel = 'Highest' }
                Triggers = @([pscustomobject]@{
                    Enabled = $true
                    StartBoundary = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
                    EndBoundary = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
                    Repetition = [pscustomobject]@{ Interval = 'PT1M' }
                })
            }
        }
        function global:Test-Path {
            param([string]$LiteralPath, [string]$PathType)
            return $true
        }

        try {
            $result = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'

            $result.Healthy | Should -BeFalse
            $result.ReasonCodes | Should -Contain 'watchdog_task_not_runnable'
        }
        finally {
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask, Function:\Test-Path -ErrorAction SilentlyContinue
        }
    }

    It "accepts the SYSTEM SID for a live recurring watchdog task" {
        . $script:watchdogRuntimePath
        $global:opWatchdogActionCount = 1
        $expectedAction = 'C:\OpenPath\scripts\Test-DNSHealth.ps1'
        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{ Name = 'OpenPath-Watchdog'; Script = 'scripts\Test-DNSHealth.ps1' }
        }
        function global:Get-ScheduledTask {
            param([string]$TaskName)
            [pscustomobject]@{
                TaskName = $TaskName
                State = 'Running'
                Actions = @([pscustomobject]@{
                    Execute = 'PowerShell.exe'
                    Arguments = "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$expectedAction`""
                }) * $global:opWatchdogActionCount
                Principal = [pscustomobject]@{ UserId = 'S-1-5-18'; RunLevel = 'Highest' }
                Triggers = @([pscustomobject]@{
                    Enabled = $true
                    Repetition = [pscustomobject]@{ Interval = 'PT1M' }
                })
            }
        }
        function global:Test-Path {
            param([string]$LiteralPath, [string]$PathType)
            return $true
        }

        try {
            $result = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'

            $result.Healthy | Should -BeTrue
            $result.Runnable | Should -BeTrue
            $global:opWatchdogActionCount = 2
            $extraActions = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'
            $extraActions.Healthy | Should -BeFalse
            $extraActions.Runnable | Should -BeFalse
        }
        finally {
            Remove-Variable -Name opWatchdogActionCount -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask, Function:\Test-Path -ErrorAction SilentlyContinue
        }
    }

    It "treats an empty commit state as uncommitted and durably commits after verification" {
        . $script:watchdogRuntimePath
        $testRoot = Join-Path $TestDrive "watchdog-empty-commit-$([guid]::NewGuid().ToString('N'))"
        $dataDir = Join-Path $testRoot 'data'
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        $configPath = Join-Path $dataDir 'config.json'
        [ordered]@{
            enableNonAdminAppControl = $true
            nonAdminAppControlMode = 'Enforced'
            appControlCommitState = ''
            activeAppControlProfile = 'StrictApplicationAllowlist'
            approvedStudentBrowsers = @('Firefox')
            enableIntegrityChecks = $false
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

        function global:Get-OpenPathWatchdogTaskHealth {
            param([string]$OpenPathRoot)
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = $Name } }
        function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers)
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers) return $true }
        function global:Test-OpenPathCaptivePortalModeActive { return $false }
        function global:Test-OpenPathCaptivePortalState { return 'Direct' }
        function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
        function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
        function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
        function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
        function global:Test-FirewallActive { return $true }
        function global:Test-DNSResolution { return $true }
        function global:Test-DNSSinkhole { return $true }
        function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
        function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
        function global:Increment-WatchdogFailCount { return 1 }
        function global:Reset-WatchdogFailCount { return 0 }
        function global:Write-OpenPathLog {}

        $global:opWatchdogCommitCalls = 0
        function global:Set-OpenPathAppControlCommittedConfig {
            param($OpenPathRoot, $Profile, $Mode, $TransactionId, $Config)
            $global:opWatchdogCommitCalls++
            if ($Config) {
                if ($Config.PSObject.Properties['appControlCommitState']) { $Config.appControlCommitState = 'committed' }
                else { $Config | Add-Member -NotePropertyName appControlCommitState -NotePropertyValue 'committed' -Force }
                if ($Config.PSObject.Properties['activeAppControlProfile']) { $Config.activeAppControlProfile = $Profile }
                else { $Config | Add-Member -NotePropertyName activeAppControlProfile -NotePropertyValue $Profile -Force }
            }
        }

        try {
            $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
            $result = Invoke-OpenPathWatchdogChecks `
                -Config $config `
                -PortalModeActive $false `
                -CaptiveState 'Direct' `
                -OpenPathRoot $testRoot `
                -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')

            $config.appControlCommitState | Should -Be 'committed'
            $config.activeAppControlProfile | Should -Be 'ManagedBrowserCompatibility'
            $global:opWatchdogCommitCalls | Should -Be 1
            $result.ReasonCodes | Should -Not -Contain 'appcontrol_uncommitted'
            $result.ReasonCodes | Should -Not -Contain 'appcontrol_profile_mismatch'
        }
        finally {
            Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl, Function:\Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue
            Remove-Variable -Name opWatchdogCommitCalls -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
            Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
        }
    }

    It "uses only the post-repair AppControl observation after a verified repair" {
        . $script:watchdogRuntimePath
        $testRoot = Join-Path $TestDrive "watchdog-post-repair-$([guid]::NewGuid().ToString('N'))"
        $dataDir = Join-Path $testRoot 'data'
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        $configPath = Join-Path $dataDir 'config.json'
        [ordered]@{
            enableNonAdminAppControl = $true
            nonAdminAppControlMode = 'Enforced'
            appControlCommitState = 'pending'
            approvedStudentBrowsers = @('Firefox')
            enableIntegrityChecks = $false
        } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8

        $script:appControlHealthCalls = 0
        function global:Get-OpenPathWatchdogTaskHealth {
            param([string]$OpenPathRoot)
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = $Name } }
        function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers)
            $script:appControlHealthCalls++
            if ($script:appControlHealthCalls -eq 1) {
                return [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
            }
            return [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers) return $true }
        function global:Test-OpenPathCaptivePortalModeActive { return $false }
        function global:Test-OpenPathCaptivePortalState { return 'Direct' }
        function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
        function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
        function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
        function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
        function global:Test-FirewallActive { return $true }
        function global:Test-DNSResolution { return $true }
        function global:Test-DNSSinkhole { return $true }
        function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
        function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
        function global:Increment-WatchdogFailCount { return 1 }
        function global:Reset-WatchdogFailCount { return 0 }
        function global:Write-OpenPathLog {}

        $global:opWatchdogCommitCalls = 0
        function global:Set-OpenPathAppControlCommittedConfig {
            param($OpenPathRoot, $Profile, $Mode, $TransactionId, $Config)
            $global:opWatchdogCommitCalls++
            if ($Config) {
                if ($Config.PSObject.Properties['appControlCommitState']) { $Config.appControlCommitState = 'committed' }
                else { $Config | Add-Member -NotePropertyName appControlCommitState -NotePropertyValue 'committed' -Force }
                if ($Config.PSObject.Properties['activeAppControlProfile']) { $Config.activeAppControlProfile = $Profile }
                else { $Config | Add-Member -NotePropertyName activeAppControlProfile -NotePropertyValue $Profile -Force }
            }
        }

        try {
            $config = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
            $result = Invoke-OpenPathWatchdogChecks `
                -Config $config `
                -PortalModeActive $false `
                -CaptiveState 'Direct' `
                -OpenPathRoot $testRoot `
                -StaleFailsafeStatePath (Join-Path $testRoot 'data\stale-failsafe-state.json')

            $result.ReasonCodes | Should -Not -Contain 'appcontrol_effective_policy_absent'
            $result.ReasonCodes | Should -Not -Contain 'appcontrol_repair_unverified'
            $config.appControlCommitState | Should -Be 'committed'
            $global:opWatchdogCommitCalls | Should -Be 1
            $script:appControlHealthCalls | Should -Be 2
        }
        finally {
            Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl, Function:\Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue
            Remove-Variable -Name opWatchdogCommitCalls -Scope Global -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
            Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            Remove-Variable -Scope Script -Name appControlHealthCalls -ErrorAction SilentlyContinue
        }
    }

    It "rejects a leaf-only watchdog action spoof and reports watchdog_task_not_runnable" {
        . $script:watchdogRuntimePath
        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{ Name = 'OpenPath-Watchdog'; Script = 'scripts\Test-DNSHealth.ps1' }
        }
        function global:Get-ScheduledTask {
            param([string]$TaskName)
            [pscustomobject]@{
                TaskName = $TaskName
                State = 'Ready'
                Actions = @([pscustomobject]@{
                    Execute = 'PowerShell.exe'
                    Arguments = '-File "C:\Attacker\scripts\Test-DNSHealth.ps1"'
                })
                Principal = [pscustomobject]@{ UserId = 'SYSTEM'; RunLevel = 'Highest' }
                Triggers = @([pscustomobject]@{
                    Enabled = $true
                    Repetition = [pscustomobject]@{ Interval = 'PT1M' }
                })
            }
        }

        try {
            $result = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'

            $result.Healthy | Should -BeFalse
            $result.ReasonCodes | Should -Contain 'watchdog_task_not_runnable'
        }
        finally {
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask -ErrorAction SilentlyContinue
        }
    }

    It "distinguishes missing and disabled watchdog tasks" {
        . $script:watchdogRuntimePath
        function global:Get-OpenPathScheduledTaskSpec {
            param([string]$TaskType)
            [pscustomobject]@{ Name = 'OpenPath-Watchdog'; Script = 'scripts\Test-DNSHealth.ps1' }
        }

        try {
            function global:Get-ScheduledTask { param([string]$TaskName) return $null }
            $missing = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'
            $missing.ReasonCodes | Should -Contain 'watchdog_task_missing'

            function global:Get-ScheduledTask {
                param([string]$TaskName)
                [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled' }
            }
            $disabled = Get-OpenPathWatchdogTaskHealth -OpenPathRoot 'C:\OpenPath'
            $disabled.ReasonCodes | Should -Contain 'watchdog_task_disabled'
        }
        finally {
            Remove-Item Function:\Get-OpenPathScheduledTaskSpec, Function:\Get-ScheduledTask -ErrorAction SilentlyContinue
        }
    }

    It "never returns HEALTHY when reason codes are unresolved" {
        . $script:watchdogRuntimePath
        function global:Reset-WatchdogFailCount { return 0 }
        try {
            $outcome = Get-OpenPathWatchdogOutcome `
                -Config ([pscustomobject]@{}) `
                -Issues @() `
                -ReasonCodes @('watchdog_task_missing') `
                -RecoveryEligibleIssues @() `
                -StaleFailsafeActive $false `
                -IntegrityTampered $false `
                -FailOpenActive $false `
                -PortalModeActive $false `
                -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt') `
                -OpenPathRoot 'C:\OpenPath'

            $outcome.Status | Should -Not -Be 'HEALTHY'
            $outcome.ReasonCodes | Should -Contain 'watchdog_task_missing'
        }
        finally {
            Remove-Item Function:\Reset-WatchdogFailCount -ErrorAction SilentlyContinue
        }
    }

    It "fails closed when structured AppControl health is unavailable" {
        . $script:watchdogRuntimePath
        function global:Get-OpenPathWatchdogTaskHealth {
            param([string]$OpenPathRoot)
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = $Name } }
        function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
        function global:Test-OpenPathNonAdminAppControlActive { param($Mode, $ApprovedBrowsers) return $true }
        function global:Test-OpenPathCaptivePortalModeActive { return $false }
        function global:Test-OpenPathCaptivePortalState { return 'Direct' }
        function global:Get-OpenPathConfiguredCaptivePortalDomains { return @() }
        function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
        function global:Test-OpenPathStudentEgressFloorDrift { return [pscustomobject]@{ Drifted = $false } }
        function global:Test-OpenPathRuntimeDependencyQueue { return [pscustomobject]@{ Issues = @() } }
        function global:Test-FirewallActive { return $true }
        function global:Test-DNSResolution { return $true }
        function global:Test-DNSSinkhole { return $true }
        function global:Test-OpenPathDnsFailsafeState { return [pscustomobject]@{ StaleFailsafeActive = $false } }
        function global:Test-OpenPathPolicyFailOpenMarker { return [pscustomobject]@{ FailOpenActive = $false } }
        function global:Increment-WatchdogFailCount { return 1 }
        function global:Reset-WatchdogFailCount { return 0 }
        function global:Write-OpenPathLog {}

        try {
            $result = Invoke-OpenPathWatchdogChecks `
                -Config ([pscustomobject]@{ enableNonAdminAppControl = $true; nonAdminAppControlMode = 'Enforced' }) `
                -PortalModeActive $false `
                -CaptiveState 'Direct' `
                -OpenPathRoot (Join-Path $TestDrive 'appcontrol-unavailable') `
                -StaleFailsafeStatePath (Join-Path $TestDrive 'stale.json')

            $result.ReasonCodes | Should -Contain 'appcontrol_health_check_unavailable'
            $result.Issues | Should -Not -BeNullOrEmpty
        }
        finally {
            Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-OpenPathNonAdminAppControlActive, Function:\Test-OpenPathCaptivePortalModeActive, Function:\Test-OpenPathCaptivePortalState -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathConfiguredCaptivePortalDomains, Function:\Test-OpenPathIntegrity, Function:\Test-OpenPathStudentEgressFloorDrift, Function:\Test-OpenPathRuntimeDependencyQueue -ErrorAction SilentlyContinue
            Remove-Item Function:\Test-FirewallActive, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-OpenPathDnsFailsafeState, Function:\Test-OpenPathPolicyFailOpenMarker -ErrorAction SilentlyContinue
            Remove-Item Function:\Increment-WatchdogFailCount, Function:\Reset-WatchdogFailCount, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
        }
    }

    It "passes aggregate reason codes from checks to outcome and the real health report" {
        $scriptPath = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "scripts") "Test-DNSHealth.ps1"
        $content = Get-Content $scriptPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            '-ReasonCodes @($checkResult.ReasonCodes + $earlyReasonCodes)',
            '-ReasonCodes @($outcome.ReasonCodes)'
        )
        $content.IndexOf('-ReasonCodes @($checkResult.ReasonCodes + $earlyReasonCodes)') | Should -BeGreaterThan -1
        $content.IndexOf('-ReasonCodes @($outcome.ReasonCodes)') | Should -BeGreaterThan -1
    }
}

Describe 'AppControl transaction final findings' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\lib\internal\Watchdog.Runtime.ps1')
    }
    BeforeEach {
        $global:opTransactionHealthCalls = 0
        $global:opTransactionRepairCalls = 0
        $global:opTransactionInitiallyHealthy = $true
        $global:opTransactionGroupMissing = $false
        function global:Write-OpenPathLog {}
        function global:Get-LocalGroup {
            if ($global:opTransactionGroupMissing) { throw 'missing group' }
            [pscustomobject]@{ Name = 'OpenPath-Restricted' }
        }
        function global:Sync-OpenPathRestrictedGroup { return (-not $global:opTransactionGroupMissing) }
        function global:Get-OpenPathNonAdminAppControlHealth {
            $global:opTransactionHealthCalls++
            if (-not $global:opTransactionInitiallyHealthy -and $global:opTransactionHealthCalls -eq 1) {
                return [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
            }
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        function global:Set-OpenPathNonAdminAppControl {
            $global:opTransactionRepairCalls++
            return $true
        }
        $global:opTransactionCommitCalls = 0
        function global:Set-OpenPathAppControlCommittedConfig {
            param($OpenPathRoot, $Profile, $Mode, $TransactionId, $Config)
            $global:opTransactionCommitCalls++
            if ($Config) {
                if ($Config.PSObject.Properties['appControlCommitState']) { $Config.appControlCommitState = 'committed' }
                else { $Config | Add-Member -NotePropertyName appControlCommitState -NotePropertyValue 'committed' -Force }
                if ($Config.PSObject.Properties['activeAppControlProfile']) { $Config.activeAppControlProfile = $Profile }
                else { $Config | Add-Member -NotePropertyName activeAppControlProfile -NotePropertyValue $Profile -Force }
            }
        }
    }
    AfterEach {
        Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl, Function:\Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue
        Remove-Variable -Name opTransactionHealthCalls, opTransactionRepairCalls, opTransactionInitiallyHealthy, opTransactionGroupMissing, opTransactionCommitCalls -Scope Global -ErrorAction SilentlyContinue
    }
    It 'preserves group sync failure after a successful policy repair' {
        $global:opTransactionInitiallyHealthy = $false
        $result = Invoke-OpenPathWatchdogAppControlHealth -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -OpenPathRoot $TestDrive -GroupSyncFailed $true
        $result.Healthy | Should -BeFalse
        $result.ReasonCodes | Should -Contain 'appcontrol_group_sync_failed'
    }
    It 'reports why the group sync failed next to the generic code' {
        function global:Get-OpenPathRestrictedGroupSyncReasonCode { 'appcontrol_administrator_inventory_failed' }
        try {
            $global:opTransactionInitiallyHealthy = $false
            $result = Invoke-OpenPathWatchdogAppControlHealth -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -OpenPathRoot $TestDrive -GroupSyncFailed $true
            $result.ReasonCodes | Should -Contain 'appcontrol_group_sync_failed'
            $result.ReasonCodes | Should -Contain 'appcontrol_administrator_inventory_failed'
        }
        finally { Remove-Item Function:\Get-OpenPathRestrictedGroupSyncReasonCode -ErrorAction SilentlyContinue }
    }
    It 'preserves a missing group after a successful policy repair' {
        $global:opTransactionInitiallyHealthy = $false
        $global:opTransactionGroupMissing = $true
        $result = Invoke-OpenPathWatchdogAppControlHealth -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -OpenPathRoot $TestDrive
        $result.Healthy | Should -BeFalse
        $result.ReasonCodes | Should -Contain 'appcontrol_restricted_target_missing'
    }
    It 'commits a verified legacy boundary without unnecessarily rewriting policy' {
        $root = Join-Path $TestDrive 'legacy'
        New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
        $config = [pscustomobject]@{ enableNonAdminAppControl = $true; installState = 'complete' }
        $path = Join-Path $root 'data\config.json'
        $config | ConvertTo-Json | Set-Content -LiteralPath $path
        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $root
        $result.Healthy | Should -BeTrue
        $config.appControlCommitState | Should -Be 'committed'
        $global:opTransactionCommitCalls | Should -Be 1
        $global:opTransactionRepairCalls | Should -Be 0
    }
    It 'does not mutate in-memory state when the durable configuration is missing' {
        function global:Set-OpenPathAppControlCommittedConfig { throw 'appcontrol_config_unavailable' }
        $config = [pscustomobject]@{ appControlCommitState = 'pending' }
        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot (Join-Path $TestDrive 'missing-config')
        $result.Healthy | Should -BeFalse
        $config.appControlCommitState | Should -Be 'pending'
        $result.ReasonCodes | Should -Contain 'appcontrol_commit_persist_failed'
    }
    It 'does not inspect or repair explicitly disabled AppControl' {
        $result = Invoke-OpenPathWatchdogAppControlHealth -Config ([pscustomobject]@{ enableNonAdminAppControl = $false }) -OpenPathRoot $TestDrive
        $result.Healthy | Should -BeTrue
        $global:opTransactionHealthCalls | Should -Be 0
        $global:opTransactionRepairCalls | Should -Be 0
    }
    It 'does not repair from an unknown configuration' {
        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $null -OpenPathRoot $TestDrive
        $result.Healthy | Should -BeFalse
        $result.ReasonCodes | Should -Contain 'configuration_unavailable'
        $global:opTransactionRepairCalls | Should -Be 0
    }

    It 'adopts through the commit writer and clears the findings' {
        $global:opTransactionCommitArguments = $null
        function global:Set-OpenPathAppControlCommittedConfig {
            param($OpenPathRoot, $Profile, $Mode, $TransactionId, $Config)
            $global:opTransactionCommitCalls++
            $global:opTransactionCommitArguments = [pscustomobject]@{
                OpenPathRoot     = $OpenPathRoot
                Profile          = $Profile
                Mode             = $Mode
                HasTransactionId = $PSBoundParameters.ContainsKey('TransactionId')
                Config           = $Config
            }
            if ($Config) {
                if ($Config.PSObject.Properties['appControlCommitState']) { $Config.appControlCommitState = 'committed' }
                else { $Config | Add-Member -NotePropertyName appControlCommitState -NotePropertyValue 'committed' -Force }
                if ($Config.PSObject.Properties['activeAppControlProfile']) { $Config.activeAppControlProfile = $Profile }
                else { $Config | Add-Member -NotePropertyName activeAppControlProfile -NotePropertyValue $Profile -Force }
            }
        }
        $config = [pscustomobject]@{ appControlCommitState = 'pending'; installState = 'complete' }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

        $result.Healthy | Should -BeTrue
        @($result.ReasonCodes).Count | Should -Be 0
        @($result.Issues).Count | Should -Be 0
        $global:opTransactionRepairCalls | Should -Be 0
        $global:opTransactionCommitCalls | Should -Be 1
        $global:opTransactionCommitArguments.Profile | Should -Be 'ManagedBrowserCompatibility'
        $global:opTransactionCommitArguments.Mode | Should -Be 'Enforced'
        $global:opTransactionCommitArguments.HasTransactionId | Should -BeFalse
        [object]::ReferenceEquals($global:opTransactionCommitArguments.Config, $config) | Should -BeTrue
        $config.appControlCommitState | Should -Be 'committed'
    }

    It 'reports appcontrol_commit_persist_failed when the commit writer throws' {
        function global:Set-OpenPathAppControlCommittedConfig { throw 'appcontrol_configuration_intent_changed' }
        $global:opAdoptionLogs = [System.Collections.Generic.List[string]]::new()
        function global:Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') [void]$global:opAdoptionLogs.Add("$Level|$Message") }
        $config = [pscustomobject]@{ appControlCommitState = 'pending'; installState = 'complete' }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

        @($global:opAdoptionLogs) | Should -Contain 'WARN|Watchdog: Failed to persist AppControl commit state'
        @($global:opAdoptionLogs | Where-Object { $_ -like 'WARN|Watchdog: AppControl adoption failed (reason=appcontrol_configuration_intent_changed)*' }).Count | Should -Be 1

        $result.Healthy | Should -BeFalse
        $result.ReasonCodes | Should -Contain 'appcontrol_uncommitted'
        $result.ReasonCodes | Should -Contain 'appcontrol_commit_persist_failed'
        $result.Issues | Should -Contain 'AppControl commit state persistence failed'
        $config.appControlCommitState | Should -Be 'pending'
    }

    It 'reports appcontrol_commit_persist_failed when the commit writer is unavailable' {
        Remove-Item Function:\Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue
        Remove-Module AppControl -Force -ErrorAction SilentlyContinue
        $config = [pscustomobject]@{ appControlCommitState = 'pending'; installState = 'complete' }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

        $result.ReasonCodes | Should -Contain 'appcontrol_commit_persist_failed'
        $config.appControlCommitState | Should -Be 'pending'
    }

    It 'keeps the commit findings after a verified repair until the writer confirms' {
        $global:opTransactionInitiallyHealthy = $false
        function global:Set-OpenPathAppControlCommittedConfig { throw 'appcontrol_configuration_intent_changed' }
        $config = [pscustomobject]@{ appControlCommitState = 'pending'; installState = 'complete' }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

        $result.ReasonCodes | Should -Contain 'appcontrol_uncommitted'
        $result.ReasonCodes | Should -Contain 'appcontrol_commit_persist_failed'
        $result.ReasonCodes | Should -Not -Contain 'appcontrol_effective_policy_absent'
    }

    It 'does not call the commit writer when the boundary is still unhealthy after repair' {
        function global:Get-OpenPathNonAdminAppControlHealth {
            [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
        }
        $config = [pscustomobject]@{ appControlCommitState = 'pending'; installState = 'complete' }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

        $result.ReasonCodes | Should -Contain 'appcontrol_repair_unverified'
        $global:opTransactionCommitCalls | Should -Be 0
    }

    It 'gives issue text to codes that had none' {
        $config = [pscustomobject]@{
            appControlCommitState   = 'committed'
            appControlProfile       = 'ManagedBrowserCompatibility'
            activeAppControlProfile = 'ManagedBrowserCompatibility'
        }
        function global:Get-OpenPathNonAdminAppControlHealth {
            [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_inbox_packaged_app_denied') }
        }
        function global:Set-OpenPathNonAdminAppControl { return $false }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $config -OpenPathRoot $TestDrive

        $result.Issues | Should -Contain 'AppControl denies an inbox Microsoft packaged app'
    }
}

Describe "Watchdog egress floor check" {
    BeforeAll {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
    }

    BeforeEach {
        $script:wfEvents = @()
        function global:Write-OpenPathLog { }
        function global:Get-OpenPathEgressFloorStudentProgramsFromConfig { param($Config, $OpenPathRoot) @('C:\Program Files\Mozilla Firefox\firefox.exe') }
        function global:Set-OpenPathStudentEgressFloor { param($StudentPrograms) $script:wfEvents += 'set'; 9 }
        function global:Remove-OpenPathEgressFloorRules { $script:wfEvents += 'remove' }
        function global:Get-OpenPathEgressFloorPreviousOutboundStatePath { Join-Path $TestDrive 'egress-floor-prev-outbound.json' }
    }

    AfterEach {
        foreach ($name in @('Write-OpenPathLog', 'Get-OpenPathEgressFloorStudentProgramsFromConfig', 'Set-OpenPathStudentEgressFloor',
                'Remove-OpenPathEgressFloorRules', 'Get-OpenPathEgressFloorPreviousOutboundStatePath', 'Test-OpenPathStudentEgressFloorDrift', 'Get-NetFirewallRule')) {
            Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
        }
    }

    It "reapplies the student egress floor when drift is reported" {
        function global:Test-OpenPathStudentEgressFloorDrift { param($StudentPrograms) [pscustomobject]@{ Drifted = $true; Reason = 'rule-set-mismatch' } }
        $result = Invoke-OpenPathWatchdogEgressFloorCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot 'C:\OpenPath'
        $result | Should -Be 'reapplied'
        $script:wfEvents | Should -Be @('set')
    }

    It "leaves an in-sync floor alone" {
        function global:Test-OpenPathStudentEgressFloorDrift { param($StudentPrograms) [pscustomobject]@{ Drifted = $false; Reason = 'in-sync' } }
        $result = Invoke-OpenPathWatchdogEgressFloorCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot 'C:\OpenPath'
        $result | Should -Be 'in-sync'
        @($script:wfEvents).Count | Should -Be 0
    }

    It "removes a leftover floor when the flag is off" {
        function global:Get-NetFirewallRule { param($DisplayName, $ErrorAction) [pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent' } }
        $result = Invoke-OpenPathWatchdogEgressFloorCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $false }) -OpenPathRoot 'C:\OpenPath'
        $result | Should -Be 'removed'
        $script:wfEvents | Should -Be @('remove')
    }

    It "removes a leftover pre-floor state file when the flag is off" {
        function global:Get-NetFirewallRule { param($DisplayName, $ErrorAction) @() }
        Set-Content -Path (Join-Path $TestDrive 'egress-floor-prev-outbound.json') -Value '{}'
        $result = Invoke-OpenPathWatchdogEgressFloorCheck -Config ([pscustomobject]@{}) -OpenPathRoot 'C:\OpenPath'
        $result | Should -Be 'removed'
    }

    It "does nothing when the flag is off and no floor is present" {
        function global:Get-NetFirewallRule { param($DisplayName, $ErrorAction) @() }
        Remove-Item (Join-Path $TestDrive 'egress-floor-prev-outbound.json') -ErrorAction SilentlyContinue
        $result = Invoke-OpenPathWatchdogEgressFloorCheck -Config ([pscustomobject]@{}) -OpenPathRoot 'C:\OpenPath'
        $result | Should -Be 'disabled'
        @($script:wfEvents).Count | Should -Be 0
    }
}

Describe "Watchdog egress floor invariant check" {
    BeforeAll {
        Import-Module (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "Firewall.psm1") -Force -Global -ErrorAction SilentlyContinue
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
        $global:wfiLatchPath = Join-Path (Join-Path $TestDrive 'data') 'egress-floor-invariant-latch.json'
    }

    BeforeEach {
        $global:wfiEvents = @()
        $global:wfiInvariantCalls = 0
        $global:wfiProfiles = @([pscustomobject]@{ Name = 'Domain'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Private'; DefaultOutboundAction = 'Block' }, [pscustomobject]@{ Name = 'Public'; DefaultOutboundAction = 'Block' })
        $global:wfiRules = @([pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent' })
        function global:Write-OpenPathLog { param($Message, $Level) }
        function global:Get-OpenPathEgressFloorStudentProgramsFromConfig { param($Config, $OpenPathRoot) @('C:\Program Files\Mozilla Firefox\firefox.exe') }
        function global:Set-OpenPathStudentEgressFloor { param($StudentPrograms) $global:wfiEvents += 'set'; 9 }
        function global:Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound, $ClearInvariantLatch) $global:wfiEvents += "remove:$RestoreDefaultOutbound/$ClearInvariantLatch" }
        function global:Get-OpenPathEgressFloorPreviousOutboundStatePath { param($OpenPathRoot) Join-Path $TestDrive 'egress-floor-prev-outbound.json' }
        function global:Get-OpenPathEgressFloorEffectiveProfileStates { $global:wfiProfiles }
        function global:Test-OpenPathStudentEgressFloorInvariant { $global:wfiInvariantCalls++; if ($global:wfiInvariantQueue.Count -gt 0) { $next = $global:wfiInvariantQueue[0]; $global:wfiInvariantQueue = @($global:wfiInvariantQueue | Select-Object -Skip 1); return $next } return $global:wfiInvariant }
        function global:Resolve-OpenPathEgressFloorRestrictedSid { 'S-1-5-21-1-2-3-1005' }
        function global:Get-NetFirewallRule { param($DisplayName, $ErrorAction) $global:wfiRules }
        $global:wfiInvariant = [pscustomobject]@{ Holds = $false; Reason = 'nonstudent-allow-disabled'; BlockProfiles = @('Domain', 'Private', 'Public') }
        $global:wfiInvariantQueue = @()
        Remove-Item -LiteralPath $global:wfiLatchPath -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath (Join-Path $TestDrive 'egress-floor-prev-outbound.json') -Force -ErrorAction SilentlyContinue
    }

    AfterEach {
        foreach ($name in @('Write-OpenPathLog', 'Get-OpenPathEgressFloorStudentProgramsFromConfig', 'Set-OpenPathStudentEgressFloor',
                'Remove-OpenPathEgressFloorRules', 'Get-OpenPathEgressFloorPreviousOutboundStatePath',
                'Get-OpenPathEgressFloorEffectiveProfileStates',
                'Test-OpenPathStudentEgressFloorInvariant', 'Resolve-OpenPathEgressFloorRestrictedSid', 'Get-NetFirewallRule')) {
            Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
        }
        Remove-Variable -Scope Global -Name wfiEvents, wfiInvariantCalls, wfiProfiles, wfiRules, wfiInvariant, wfiInvariantQueue -ErrorAction SilentlyContinue
    }

    It "reapplies once and leaves no latch when the invariant recovers" {
        $global:wfiInvariantQueue = @(
            [pscustomobject]@{ Holds = $false; Reason = 'nonstudent-allow-disabled'; BlockProfiles = @('Domain') },
            [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow'; BlockProfiles = @('Domain') }
        )
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'reapplied'
        $result.ReasonCode | Should -BeNullOrEmpty
        $global:wfiEvents | Should -Be @('set')
        Test-Path -LiteralPath $global:wfiLatchPath | Should -BeFalse
    }

    It "tears down and leaves a latch when the invariant fails again after reapply" {
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'torn-down'
        $result.ReasonCode | Should -Be 'egress_floor_invariant_failed'
        $result.Issue | Should -Match 'nonstudent-allow-disabled'
        $global:wfiEvents | Should -Be @('set', 'remove:True/False')
        $latch = Get-Content -LiteralPath $global:wfiLatchPath -Raw | ConvertFrom-Json
        $latch.reason | Should -Be 'nonstudent-allow-disabled'
    }

    It "does not reapply while the latch is present" {
        $global:wfiLatchPath | ForEach-Object { New-Item -ItemType Directory -Path (Split-Path -Parent $_) -Force | Out-Null }
        @{ reason = 'nonstudent-allow-disabled'; createdAtUtc = [DateTimeOffset]::UtcNow.ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath $global:wfiLatchPath -Encoding UTF8
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'latched'
        $result.ReasonCode | Should -Be 'egress_floor_invariant_failed'
        $global:wfiEvents | Should -Be @()
        $global:wfiInvariantCalls | Should -Be 0
    }

    It "keeps the latch when the configuration is unavailable" {
        New-Item -ItemType Directory -Path (Split-Path -Parent $global:wfiLatchPath) -Force | Out-Null
        @{ reason = 'nonstudent-allow-disabled'; createdAtUtc = [DateTimeOffset]::UtcNow.ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath $global:wfiLatchPath -Encoding UTF8
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config $null -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'latched'
        $result.ReasonCode | Should -Be 'egress_floor_invariant_failed'
        Test-Path -LiteralPath $global:wfiLatchPath | Should -BeTrue
    }

    It "removes leftovers and clears the latch when the flag is off" {
        New-Item -ItemType Directory -Path (Split-Path -Parent $global:wfiLatchPath) -Force | Out-Null
        @{ reason = 'nonstudent-allow-disabled'; createdAtUtc = [DateTimeOffset]::UtcNow.ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath $global:wfiLatchPath -Encoding UTF8
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $false }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'removed'
        $global:wfiEvents | Should -Be @('remove:True/')
        Test-Path -LiteralPath $global:wfiLatchPath | Should -BeFalse
    }

    It "clears a transient restricted-group latch once the group resolves" {
        New-Item -ItemType Directory -Path (Split-Path -Parent $global:wfiLatchPath) -Force | Out-Null
        @{ reason = 'restricted-group-unresolved'; createdAtUtc = [DateTimeOffset]::UtcNow.ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath $global:wfiLatchPath -Encoding UTF8
        $global:wfiProfiles = @([pscustomobject]@{ Name = 'Domain'; DefaultOutboundAction = 'Block' })
        $global:wfiInvariant = [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow'; BlockProfiles = @('Domain') }
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'in-sync'
        Test-Path -LiteralPath $global:wfiLatchPath | Should -BeFalse
    }

    It "reports a precondition-failed latch written during reapply" {
        function global:Set-OpenPathStudentEgressFloor {
            param($StudentPrograms)
            $global:wfiEvents += 'set'
            Set-OpenPathEgressFloorInvariantLatch -Reason 'nonstudent-allow-missing' -OpenPathRoot $TestDrive
            return 0
        }
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'precondition-failed'
        $result.ReasonCode | Should -Be 'egress_floor_invariant_failed'
        $result.Issue | Should -Match 'nonstudent-allow-missing'
    }

    It "leaves an absent floor to the gated drift check" {
        $global:wfiProfiles = @([pscustomobject]@{ Name = 'Domain'; DefaultOutboundAction = 'Allow' })
        $global:wfiRules = @()
        $result = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config ([pscustomobject]@{ outboundEgressFloorEnabled = $true }) -OpenPathRoot $TestDrive
        $result.Result | Should -Be 'absent'
        $global:wfiEvents | Should -Be @()
    }
}

Describe "Watchdog checks the egress floor invariant outside the protected-mode gate" {
    BeforeAll {
        Import-Module (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "Firewall.psm1") -Force -Global -ErrorAction SilentlyContinue
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
    }

    BeforeEach {
        $script:invariantGateRoot = Join-Path $TestDrive ('invariant-gate-' + [guid]::NewGuid().ToString('N'))
        $script:invariantGateLatch = Join-Path (Join-Path $script:invariantGateRoot 'data') 'egress-floor-invariant-latch.json'
        New-Item -ItemType Directory -Path (Split-Path -Parent $script:invariantGateLatch) -Force | Out-Null
        @{ reason = 'restricted-group-unresolved'; createdAtUtc = [DateTimeOffset]::UtcNow.ToString('o') } |
            ConvertTo-Json | Set-Content -LiteralPath $script:invariantGateLatch -Encoding UTF8
        function Get-OpenPathWatchdogTaskHealth { param($OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
        function global:Get-OpenPathWhitelistSectionsFromFile { param($Path) throw 'whitelist unreadable' }
        # The latch cause must still hold: never depend on whether this machine
        # really has an OpenPath-Restricted group (a CI runner may).
        function global:Resolve-OpenPathEgressFloorRestrictedSid { throw 'OpenPath-Restricted group could not be resolved' }
        function Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks { param($Config, $PortalModeActive, $CaptiveState) [pscustomobject]@{ Issues = @(); ReasonCodes = @() } }
        function global:Get-Service { param($DisplayName, $ErrorAction) return $null }
        function New-OpenPathWatchdogProtectedModeRepairPlan { param($PolicyState, $AcrylicServiceRunning, $AcrylicServiceAutoStart, $DnsResolutionHealthy, $DnsSinkholeHealthy, $FirewallActive, $LocalDnsConfigured, $AffectedLocalDnsAdapterNames, $BridgeFiltersDetected, $AffectedBridgeFilterAdapterNames) [pscustomobject]@{ Actions = @(); Issues = @(); RecoveryEligibleIssues = @() } }
        function Invoke-OpenPathEndpointStateRepairPlan { param($Plan, $Config) }
        function global:Test-DNSResolution { return $true }
        function global:Test-DNSSinkhole { param($Domain) return $true }
        function global:Test-FirewallActive { return $true }
        function Get-OpenPathActiveIpv4AdaptersMissingLocalDns { return @() }
        function global:Get-OpenPathAdaptersWithBridgeFilters { param($ExtraComponentIds, $Allowlist) return @() }
        function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
        function Invoke-OpenPathWatchdogAppControlHealth { param($Config, $OpenPathRoot, $GroupSyncFailed) [pscustomobject]@{ Issues = @(); ReasonCodes = @(); RecoveryEligibleIssues = @() } }
        function Invoke-OpenPathWatchdogFirefoxPolicySync { }
        function global:Test-OpenPathSplitDnsTopologyDrift { return [pscustomobject]@{ Drifted = $false; Reason = '' } }
        function global:Get-OpenPathFirefoxNativeHostCompiledHealth { param($Config) [pscustomobject]@{ BoundaryActive = $false; ReasonCode = '' } }
        function global:Get-OpenPathSmartAppControlState { return [pscustomobject]@{ State = 'off' } }
        function global:Write-OpenPathLog { param($Message, $Level) }
    }

    AfterEach {
        Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathWhitelistSectionsFromFile -ErrorAction SilentlyContinue
        Remove-Item Function:\Resolve-OpenPathEgressFloorRestrictedSid -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks, Function:\Get-Service -ErrorAction SilentlyContinue
        Remove-Item Function:\New-OpenPathWatchdogProtectedModeRepairPlan, Function:\Invoke-OpenPathEndpointStateRepairPlan -ErrorAction SilentlyContinue
        Remove-Item Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-FirewallActive -ErrorAction SilentlyContinue
        Remove-Item Function:\Get-OpenPathActiveIpv4AdaptersMissingLocalDns, Function:\Get-OpenPathAdaptersWithBridgeFilters -ErrorAction SilentlyContinue
        Remove-Item Function:\Test-OpenPathIntegrity, Function:\Invoke-OpenPathWatchdogAppControlHealth -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-OpenPathWatchdogFirefoxPolicySync, Function:\Test-OpenPathSplitDnsTopologyDrift -ErrorAction SilentlyContinue
        Remove-Item Function:\Get-OpenPathFirefoxNativeHostCompiledHealth, Function:\Get-OpenPathSmartAppControlState, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
        Remove-Variable -Scope Script -Name invariantGateRoot, invariantGateLatch -ErrorAction SilentlyContinue
    }

    It "evaluates the invariant in portal mode <Name> with an unreadable whitelist" -ForEach @(
        @{ Name = 'on'; PortalModeActive = $true }
        @{ Name = 'off'; PortalModeActive = $false }
    ) {
        $result = Invoke-OpenPathWatchdogChecks `
            -Config ([pscustomobject]@{ enableNonAdminAppControl = $false; outboundEgressFloorEnabled = $true }) `
            -PortalModeActive $PortalModeActive `
            -CaptiveState 'Direct' `
            -OpenPathRoot $script:invariantGateRoot `
            -StaleFailsafeStatePath (Join-Path $TestDrive 'stale.json')

        $result.ReasonCodes | Should -Contain 'egress_floor_invariant_failed'
        $result.Issues | Should -Contain 'Egress floor invariant latch is active (restricted-group-unresolved); the floor is not reapplied'
        Test-Path -LiteralPath $script:invariantGateLatch | Should -BeTrue
    }
}

Describe "Invoke-OpenPathWatchdogProtectedModeRepair" {
    # 2026-11-20: a watchdog cycle that began before a classroom disable restored
    # local DNS 3 s after the disable had restored the network DNS (no browsing for
    # 5-10 min), and another rebuilt the firewall in parallel with the enabling cycle.
    BeforeAll {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")

        function Get-OpenPathWhitelistSectionsFromFile {
            param([string]$Path)
            $script:wrWhitelistReads += @([string]$Path)
            return $script:wrSections
        }
        function Get-OpenPathEndpointPolicyState {
            param($WhitelistSections, $PortalModeActive, $StaleFailsafeActive, $FailureModeState)
            $script:wrPolicyArgs += [pscustomobject]@{
                WhitelistSections = $WhitelistSections
                PortalModeActive  = [bool]$PortalModeActive
                StaleFailsafe     = [bool]$StaleFailsafeActive
                FailureModeState  = $FailureModeState
            }
            [pscustomobject]@{
                ProtectedModeEligible = -not [bool]$WhitelistSections.IsDisabled
                FailOpenActive        = [bool]$WhitelistSections.IsDisabled
                StaleFailsafeActive   = [bool]$StaleFailsafeActive
            }
        }
        function Read-OpenPathStaleFailsafeState {
            param([string]$Path)
            [pscustomobject]@{ Active = [bool]$script:wrStaleFailsafeActive }
        }
        function Invoke-OpenPathEndpointStateRepairPlan {
            param($Plan, $Config)
            $script:wrRepairs += @($Plan.Actions)
        }
        function Write-OpenPathLog {
            param([string]$Message, [string]$Level)
            $script:wrLogs += [string]$Message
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
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.WatchdogRepair.$([guid]::NewGuid().ToString('N'))"
        $script:wrSections = [pscustomobject]@{ IsDisabled = $false; Whitelist = @('example.org'); BlockedSubdomains = @() }
        $script:wrStaleFailsafeActive = $false
        $script:wrWhitelistReads = @()
        $script:wrPolicyArgs = @()
        $script:wrRepairs = @()
        $script:wrLogs = @()
    }

    It "repairs while protection still applies" {
        $context = New-OpenPathWatchdogRepairContext -Config $null -LocalWhitelistPath 'C:\OpenPath\data\whitelist.txt' -PortalModeActive $false -StaleFailsafeStatePath 'C:\OpenPath\data\stale.json' -FailureModeState $null
        $plan = [pscustomobject]@{ Actions = @('SetLocalDns') }

        $result = Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $plan -Context $context

        $result.Ran | Should -BeTrue
        $result.Reason | Should -Be ''
        $script:wrRepairs | Should -Be @('SetLocalDns')
    }

    It "skips while an update cycle holds the lock" {
        $context = New-OpenPathWatchdogRepairContext -Config $null -LocalWhitelistPath 'C:\OpenPath\data\whitelist.txt' -PortalModeActive $false -StaleFailsafeStatePath 'C:\OpenPath\data\stale.json' -FailureModeState $null
        $plan = [pscustomobject]@{ Actions = @('SetLocalDns') }
        $holder = Start-TestMutexHolder -Name $script:OpenPathUpdateCycleLockName
        try {
            $result = Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $plan -Context $context

            $result.Ran | Should -BeFalse
            $script:wrRepairs.Count | Should -Be 0
            ($script:wrLogs -join "`n") | Should -Match 'an update cycle is running; skipping protected-mode repair'
        }
        finally {
            Stop-TestMutexHolder -Holder $holder
        }
    }

    It "skips when the classroom was disabled before the lock was taken" {
        $script:wrSections = [pscustomobject]@{ IsDisabled = $true; Whitelist = @(); BlockedSubdomains = @() }
        $context = New-OpenPathWatchdogRepairContext -Config $null -LocalWhitelistPath 'C:\OpenPath\data\whitelist.txt' -PortalModeActive $false -StaleFailsafeStatePath 'C:\OpenPath\data\stale.json' -FailureModeState $null
        $plan = [pscustomobject]@{ Actions = @('SetLocalDns') }

        $result = Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $plan -Context $context

        $result.Ran | Should -BeFalse
        $result.Reason | Should -Be 'protection_no_longer_applies'
        $script:wrRepairs.Count | Should -Be 0
        ($script:wrLogs -join "`n") | Should -Match 'protection no longer applies'
    }

    It "uses every fact of the context" {
        $failureMode = [pscustomobject]@{ mode = 'protected' }
        $context = New-OpenPathWatchdogRepairContext -Config ([pscustomobject]@{ name = 'ctx' }) -LocalWhitelistPath 'X:\whitelist.txt' -PortalModeActive $true -StaleFailsafeStatePath 'Y:\stale.json' -FailureModeState $failureMode
        $plan = [pscustomobject]@{ Actions = @('SetLocalDns') }

        Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $plan -Context $context | Out-Null

        $script:wrWhitelistReads | Should -Contain 'X:\whitelist.txt'
        $script:wrPolicyArgs.Count | Should -BeGreaterThan 0
        $script:wrPolicyArgs[-1].PortalModeActive | Should -BeTrue
        $script:wrPolicyArgs[-1].FailureModeState | Should -Be $failureMode
        $script:wrRepairs | Should -Be @('SetLocalDns')
    }
}

Describe "Watchdog captive portal close takes the update cycle lock" {
    # 2026-11-24 pc18: an update cycle and a watchdog closing captive portal recovery
    # ("marker is absent - verifying protected DNS mode") rebuilt the firewall at the
    # same time; both removed and re-added every rule, leaving each OpenPath rule twice.
    BeforeAll {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
        function Disable-OpenPathCaptivePortalMode { param($Config) $script:ccCloses++; return $script:ccCloseResult }
        function Write-OpenPathLog { param($Message, $Level) $script:ccLogs += $Message }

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
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.CaptiveClose.$([guid]::NewGuid().ToString('N'))"
        $script:ccCloses = 0
        $script:ccCloseResult = $true
        $script:ccLogs = @()
    }

    It "closes portal mode under the update cycle lock and releases it" {
        $result = Invoke-OpenPathWatchdogCaptivePortalClose -Config ([pscustomobject]@{})
        $result | Should -Be $true
        $script:ccCloses | Should -Be 1

        # The lock is free afterwards: another thread can take it at once.
        $holder = Start-TestMutexHolder -Name $script:OpenPathUpdateCycleLockName
        Stop-TestMutexHolder -Holder $holder
    }

    It "passes a failed close through so callers keep warning" {
        $script:ccCloseResult = $false
        Invoke-OpenPathWatchdogCaptivePortalClose -Config ([pscustomobject]@{}) | Should -Be $false
    }

    It "defers the close while an update cycle holds the lock" {
        $holder = Start-TestMutexHolder -Name $script:OpenPathUpdateCycleLockName
        try {
            $result = Invoke-OpenPathWatchdogCaptivePortalClose -Config ([pscustomobject]@{})
            $result | Should -BeNullOrEmpty
            $script:ccCloses | Should -Be 0
            ($script:ccLogs -join "`n") | Should -Match 'update cycle is running'
        }
        finally {
            Stop-TestMutexHolder -Holder $holder
        }
    }
}

Describe "Watchdog committed update journal" {
    BeforeAll {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")

        function New-WatchdogJournalRoot {
            param(
                [string]$Phase = 'committed',
                [DateTimeOffset]$UpdatedAt = [DateTimeOffset]::UtcNow.AddMinutes(-11),
                [int]$FinalizationAttempts = 0,
                [string]$RunId = 'run-test',
                [switch]$WithMarker
            )

            $root = Join-Path $TestDrive ('watchdog-journal-' + [guid]::NewGuid().ToString('N'))
            $updateRoot = Join-Path $root 'data/agent-update'
            New-Item -ItemType Directory -Path $updateRoot -Force | Out-Null
            $backupRoot = Join-Path $updateRoot 'backups/run-test'
            [PSCustomObject]@{
                schemaVersion        = 2
                phase                = $Phase
                runId                = $RunId
                durable              = $true
                targetVersion        = '9.9.9'
                targetBuild          = 'build-new'
                previousVersion      = '9.9.8'
                previousBuild        = 'build-old'
                backupRoot           = $backupRoot
                createdAt            = $UpdatedAt.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                updatedAt            = $UpdatedAt.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                finalizationAttempts = $FinalizationAttempts
                files                = @()
            } | ConvertTo-Json -Depth 10 |
                Set-Content -LiteralPath (Join-Path $updateRoot 'update-journal.json') -Encoding UTF8

            if ($WithMarker) {
                New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
                [PSCustomObject]@{
                    schemaVersion = 1
                    runId         = $RunId
                    targetVersion = '9.9.9'
                    targetBuild   = 'build-new'
                    committedAt   = $UpdatedAt.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                } | ConvertTo-Json -Depth 5 |
                    Set-Content -LiteralPath (Join-Path $backupRoot 'committed.marker') -Encoding UTF8
            }

            return $root
        }

        function Write-WatchdogRecoveryState {
            param(
                [Parameter(Mandatory = $true)][string]$Root,
                [int]$RepairAttempts = 0,
                [int]$MinutesAgo = -1,
                [string]$LastRepairAt = '',
                [string]$State = 'blocked'
            )

            $updateRoot = Join-Path $Root 'data/agent-update'
            New-Item -ItemType Directory -Path $updateRoot -Force | Out-Null
            $lastRepairAt = if (-not [string]::IsNullOrWhiteSpace($LastRepairAt)) {
                $LastRepairAt
            }
            elseif ($MinutesAgo -ge 0) {
                [DateTime]::UtcNow.AddMinutes(-$MinutesAgo).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
            }
            else { '' }
            [PSCustomObject]@{
                schemaVersion  = 1
                state          = $State
                reasonCode     = 'self_update_recovery_journal_unreadable'
                attempts       = 1
                firstSeenAt    = [DateTime]::UtcNow.AddHours(-1).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                lastAttemptAt  = [DateTime]::UtcNow.AddHours(-1).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                repairAttempts = $RepairAttempts
                lastRepairAt   = $lastRepairAt
                runId          = 'run-blocked'
            } | ConvertTo-Json -Depth 5 |
                Set-Content -LiteralPath (Join-Path $updateRoot 'recovery-state.json') -Encoding UTF8
        }
    }

    BeforeEach {
        $global:OpenPathTestLockAcquired = $true
        $global:OpenPathTestLockReleases = 0
        $global:OpenPathTestStartedTasks = @()
        $global:OpenPathTestStartFails = $false
        $global:OpenPathTestLogs = @()
        $global:OpenPathTestFinalized = 0
        $global:OpenPathTestFinalizedJournal = $null
        $global:OpenPathTestAgentLockName = "Global\OpenPathTest.WatchdogJournalAgent.$([guid]::NewGuid().ToString('N'))"
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.WatchdogJournalCycle.$([guid]::NewGuid().ToString('N'))"
        Remove-Item Function:\Complete-OpenPathAgentUpdateFinalization -ErrorAction SilentlyContinue
        # Existing cases assume the AgentUpdate task is runnable; the disabled
        # cases below replace this probe with State = Disabled.
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            return $null
        }
        function global:Enter-OpenPathAgentUpdateLock {
            param([int]$TimeoutMilliseconds)
            if (-not $global:OpenPathTestLockAcquired) {
                return [pscustomobject]@{ Acquired = $false; Abandoned = $false; Mutex = $null }
            }
            $lockPath = Get-OpenPathEndpointLockFilePath -Name $global:OpenPathTestAgentLockName
            $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $lockPath))
            $stream = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            [pscustomobject]@{ Acquired = $true; Abandoned = $false; Mutex = $stream }
        }
        function global:Exit-OpenPathAgentUpdateLock {
            param($Lock)
            $global:OpenPathTestLockReleases++
            if ($Lock -and $Lock.Mutex) {
                try { $Lock.Mutex.SetLength(0); $Lock.Mutex.Flush() } catch { }
                try { $Lock.Mutex.Dispose() } catch { }
            }
        }
        function global:Start-ScheduledTask {
            param($TaskName, $ErrorAction)
            if ($global:OpenPathTestStartFails) {
                throw 'task is disabled'
            }
            $global:OpenPathTestStartedTasks += [string]$TaskName
        }
        function global:Write-OpenPathLog {
            param($Message, $Level)
            $global:OpenPathTestLogs += [string]$Message
        }
        function global:Read-OpenPathAgentUpdateRecoveryState {
            param($OpenPathRoot)
            $path = Join-Path $OpenPathRoot 'data/agent-update/recovery-state.json'
            if (-not (Test-Path -LiteralPath $path)) { return $null }
            return (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json)
        }
        function global:Test-OpenPathAgentUpdateRecoveryBlocked {
            param($State)
            return ($null -ne $State -and [string]$State.state -eq 'blocked')
        }
        # The real helper comes from Common.Update; this Describe only
        # dot-sources Watchdog.Runtime, so mirror its commit-evidence rule.
        function global:Test-OpenPathAgentUpdateCommitEvidence {
            param($Journal)
            if (-not $Journal) { return $false }
            if ([string]$Journal.phase -eq 'committed') { return $true }
            $backupRoot = [string]$Journal.backupRoot
            if ([string]::IsNullOrWhiteSpace($backupRoot)) { return $false }
            $markerPath = Join-Path $backupRoot 'committed.marker'
            if (-not (Test-Path -LiteralPath $markerPath -PathType Leaf)) { return $false }
            try {
                $marker = Get-Content -LiteralPath $markerPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
                $runId = if ($Journal.PSObject.Properties['runId']) {
                    [string]$Journal.runId
                }
                else {
                    Split-Path -Path $backupRoot.TrimEnd([char[]]@('\', '/')) -Leaf
                }
                return ([int]$marker.schemaVersion -eq 1 -and
                    [string]::Equals([string]$marker.runId, $runId, [System.StringComparison]::OrdinalIgnoreCase))
            }
            catch {
                return $false
            }
        }
    }

    AfterEach {
        foreach ($name in @('Enter-OpenPathAgentUpdateLock', 'Exit-OpenPathAgentUpdateLock', 'Start-ScheduledTask', 'Write-OpenPathLog', 'Read-OpenPathAgentUpdateRecoveryState', 'Test-OpenPathAgentUpdateRecoveryBlocked', 'Test-OpenPathAgentUpdateCommitEvidence', 'Get-ScheduledTask', 'Complete-OpenPathAgentUpdateFinalization')) {
            Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
        }
        Remove-Variable -Scope Global -Name OpenPathTestLockAcquired, OpenPathTestLockReleases, OpenPathTestStartedTasks, OpenPathTestStartFails, OpenPathTestLogs, OpenPathTestFinalized, OpenPathTestFinalizedJournal, OpenPathTestAgentLockName, OpenPathTestBothLocksHeld -ErrorAction SilentlyContinue
    }

    It "Starts the update task when a committed journal has not been touched for ten minutes" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.JournalPresent | Should -BeTrue
        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Does not start the update task when the committed journal was touched two minutes ago" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-2))

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.JournalPresent | Should -BeTrue
        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Starts the update task after two attempts and eleven minutes" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11)) -FinalizationAttempts 2

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
    }

    It "Does not start the update task after three attempts and eleven minutes" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11)) -FinalizationAttempts 3

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Starts the update task after three attempts and twenty-five hours" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddHours(-25)) -FinalizationAttempts 3

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
    }

    It "Starts the update task named by the scheduled task catalog" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        Mock Get-OpenPathScheduledTaskCatalog {
            [PSCustomObject]@{
                Tasks = [PSCustomObject]@{
                    AgentUpdate = [PSCustomObject]@{ Name = 'OpenPath-CatalogAgentUpdate' }
                }
            }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-CatalogAgentUpdate'
        $global:OpenPathTestStartedTasks | Should -Not -Contain 'OpenPath-AgentUpdate'
    }

    It "Does not start the update task for a journal in another phase" {
        $root = New-WatchdogJournalRoot -Phase 'replacing' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.JournalPresent | Should -BeTrue
        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Does not start the update task while a live updater holds the update lock" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        $global:OpenPathTestLockAcquired = $false

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Reports a stable reason code when the update task cannot be started" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        $global:OpenPathTestStartFails = $true

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -Be 'self_update_finalization_retry_failed'
        $result.Message | Should -Match 'OpenPath-AgentUpdate'
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Finishes a committed journal itself when the AgentUpdate task is disabled" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            $global:OpenPathTestFinalized++
            $global:OpenPathTestFinalizedJournal = $Journal
            [pscustomobject]@{ Success = $true; Message = ''; FailureCode = '' }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.Finalized | Should -BeTrue
        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -BeNullOrEmpty
        $global:OpenPathTestFinalized | Should -Be 1
        $global:OpenPathTestFinalizedJournal.targetVersion | Should -Be '9.9.9'
        $global:OpenPathTestFinalizedJournal.targetBuild | Should -Be 'build-new'
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Does nothing when the journal disappeared while waiting for the lock" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        $journalPath = Join-Path $root 'data/agent-update/update-journal.json'
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            $global:OpenPathTestFinalized++
            [pscustomobject]@{ Success = $true; Message = ''; FailureCode = '' }
        }
        function global:Enter-OpenPathAgentUpdateLock {
            param([int]$TimeoutMilliseconds)
            Remove-Item -LiteralPath $journalPath -Force -ErrorAction SilentlyContinue
            [pscustomobject]@{ Acquired = $true; Abandoned = $false; Mutex = $null }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.Finalized | Should -BeFalse
        $result.RetryStarted | Should -BeFalse
        $global:OpenPathTestFinalized | Should -Be 0
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Starts the update task when the AgentUpdate task is enabled" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Ready'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            $global:OpenPathTestFinalized++
            [pscustomobject]@{ Success = $true; Message = ''; FailureCode = '' }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeTrue
        $result.Finalized | Should -BeFalse
        $global:OpenPathTestFinalized | Should -Be 0
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Does not finalize a disabled task while another updater holds the lock" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        $global:OpenPathTestLockAcquired = $false
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            $global:OpenPathTestFinalized++
            [pscustomobject]@{ Success = $true; Message = ''; FailureCode = '' }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.Finalized | Should -BeFalse
        $result.RetryStarted | Should -BeFalse
        $global:OpenPathTestFinalized | Should -Be 0
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
        $global:OpenPathTestLockReleases | Should -Be 0
    }

    It "Waits for neither lock when the update cycle is busy during disabled-task finalization" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        $journalPath = Join-Path $root 'data/agent-update/update-journal.json'
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            $global:OpenPathTestFinalized++
            [pscustomobject]@{ Success = $true; Message = ''; FailureCode = '' }
        }

        $lockPath = Get-OpenPathEndpointLockFilePath -Name $script:OpenPathUpdateCycleLockName
        $ready = [System.Threading.ManualResetEventSlim]::new($false)
        $release = [System.Threading.ManualResetEventSlim]::new($false)
        $holder = [powershell]::Create()
        $null = $holder.AddScript({
                param($LockPath, $Ready, $Release)
                $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                $Ready.Set()
                $null = $Release.Wait(15000)
                try { $stream.SetLength(0); $stream.Flush() } catch { }
                $stream.Dispose()
            }).AddArgument($lockPath).AddArgument($ready).AddArgument($release)
        $handle = $holder.BeginInvoke()
        try {
            $ready.Wait(5000) | Should -BeTrue
            $before = Get-Content -LiteralPath $journalPath -Raw | ConvertFrom-Json

            $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

            $result.Finalized | Should -BeFalse
            $result.ReasonCode | Should -BeNullOrEmpty
            $global:OpenPathTestFinalized | Should -Be 0
            $after = Get-Content -LiteralPath $journalPath -Raw | ConvertFrom-Json
            $after.finalizationAttempts | Should -Be $before.finalizationAttempts
        }
        finally {
            $release.Set()
            try { $null = $holder.EndInvoke($handle) } catch { }
            $holder.Dispose()
        }
    }

    It "Holds both locks during the disabled-task finalization" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            $agentLockPath = Get-OpenPathEndpointLockFilePath -Name $global:OpenPathTestAgentLockName
            $cycleLockPath = Get-OpenPathEndpointLockFilePath -Name $script:OpenPathUpdateCycleLockName
            $probe = [powershell]::Create()
            $null = $probe.AddScript({
                    param($AgentLockPath, $CycleLockPath)
                    $agentBusy = $false
                    $cycleBusy = $false
                    $a = $null; $c = $null
                    try {
                        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $AgentLockPath))
                        $a = [System.IO.File]::Open($AgentLockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    }
                    catch { $agentBusy = $true }
                    finally { if ($a) { $a.Dispose() } }
                    try {
                        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $CycleLockPath))
                        $c = [System.IO.File]::Open($CycleLockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    }
                    catch { $cycleBusy = $true }
                    finally { if ($c) { $c.Dispose() } }
                    return ($agentBusy -and $cycleBusy)
                }).AddArgument($agentLockPath).AddArgument($cycleLockPath)
            $global:OpenPathTestBothLocksHeld = [bool]($probe.Invoke() | Select-Object -Last 1)
            $probe.Dispose()
            $global:OpenPathTestFinalized++
            [pscustomobject]@{ Success = $true; Message = ''; FailureCode = '' }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.Finalized | Should -BeTrue
        $global:OpenPathTestBothLocksHeld | Should -BeTrue
        $global:OpenPathTestFinalized | Should -Be 1
    }

    It "Reports a stable code when the disabled task cannot be finalized here" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.Finalized | Should -BeFalse
        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -Be 'self_update_finalization_task_disabled'
        $result.Message | Should -Match 'OpenPath-AgentUpdate'
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Reports a finalization failure from the disabled task path and keeps the journal" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        function global:Get-ScheduledTask {
            param($TaskName, $ErrorAction)
            [pscustomobject]@{ TaskName = $TaskName; State = 'Disabled'; Settings = [pscustomobject]@{ Enabled = $true } }
        }
        function global:Complete-OpenPathAgentUpdateFinalization {
            param($OpenPathRoot, $Journal)
            [pscustomobject]@{ Success = $false; Message = 'target hash mismatch'; FailureCode = 'hash_mismatch' }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.Finalized | Should -BeFalse
        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -Be 'self_update_finalization_failed'
        $result.Message | Should -Match 'target hash mismatch'
        Test-Path -LiteralPath (Join-Path $root 'data/agent-update/update-journal.json') | Should -BeTrue
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Reports a stable reason code when the scheduled task catalog is unavailable" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        Mock Get-Command { $null } -ParameterFilter {
            $Name -eq 'Get-OpenPathScheduledTaskCatalog'
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -Be 'self_update_finalization_retry_failed'
        $result.Message | Should -Match 'task name'
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Reports a stable reason code when the catalog yields no AgentUpdate task name" {
        $root = New-WatchdogJournalRoot -Phase 'committed' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11))
        Mock Get-OpenPathScheduledTaskCatalog {
            [PSCustomObject]@{
                Tasks = [PSCustomObject]@{
                    AgentUpdate = [PSCustomObject]@{ Name = '' }
                }
            }
        }

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -Be 'self_update_finalization_retry_failed'
        $result.Message | Should -Match 'task name'
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Starts the update task when a replacing journal has a commit marker" {
        $root = New-WatchdogJournalRoot -Phase 'replacing' -UpdatedAt ([DateTimeOffset]::UtcNow.AddMinutes(-11)) -WithMarker

        $result = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $root

        $result.JournalPresent | Should -BeTrue
        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
    }

    It "Starts the AgentUpdate task for a blocked recovery state" {
        $root = Join-Path $TestDrive ('watchdog-blocked-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $root

        $result = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $root

        $result.StatePresent | Should -BeTrue
        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
        $global:OpenPathTestLockReleases | Should -Be 1
    }

    It "Does not start a blocked repair before its ten-minute bound" {
        $root = Join-Path $TestDrive ('watchdog-blocked-bound-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $root -RepairAttempts 1 -MinutesAgo 5

        $result = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Starts the blocked repair when lastRepairAt is ahead of this clock" {
        $root = Join-Path $TestDrive ('watchdog-blocked-future-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $root -RepairAttempts 1 `
            -LastRepairAt ([DateTime]::UtcNow.AddHours(1).ToString('o', [Globalization.CultureInfo]::InvariantCulture))

        $result = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $root

        $result.RetryStarted | Should -BeTrue
        $global:OpenPathTestStartedTasks | Should -Contain 'OpenPath-AgentUpdate'
    }

    It "Keeps the blocked repair wait for a timestamp only seconds in the future" {
        $root = Join-Path $TestDrive ('watchdog-blocked-rounding-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $root -RepairAttempts 1 `
            -LastRepairAt ([DateTime]::UtcNow.AddSeconds(2).ToString('o', [Globalization.CultureInfo]::InvariantCulture))

        $result = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Does not start a fourth blocked repair within a day" {
        $root = Join-Path $TestDrive ('watchdog-blocked-daily-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $root -RepairAttempts 3 -MinutesAgo 60

        $result = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        @($global:OpenPathTestStartedTasks).Count | Should -Be 0
    }

    It "Reports self_update_repair_failed when the repair task cannot be started" {
        $root = Join-Path $TestDrive ('watchdog-blocked-fail-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $root
        $global:OpenPathTestStartFails = $true

        $result = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $root

        $result.RetryStarted | Should -BeFalse
        $result.ReasonCode | Should -Be 'self_update_repair_failed'
    }

    It "Names the record that defers the integrity check" {
        $journalRoot = New-WatchdogJournalRoot -Phase 'replacing'
        Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $journalRoot | Should -Be 'journal'

        $blockedRoot = Join-Path $TestDrive ('watchdog-reason-blocked-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $blockedRoot
        Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $blockedRoot | Should -Be 'blocked'

        $intentRoot = Join-Path $TestDrive ('watchdog-reason-intent-' + [guid]::NewGuid().ToString('N'))
        $intentDir = Join-Path $intentRoot 'data/agent-update/backups/run-intent'
        New-Item -ItemType Directory -Path $intentDir -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $intentDir 'journal-intent.json') -Value '{}' -Encoding UTF8
        Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $intentRoot | Should -Be 'unfinished-run'

        $emptyRoot = Join-Path $TestDrive ('watchdog-reason-empty-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $emptyRoot -Force | Out-Null
        Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $emptyRoot | Should -Be ''
    }

    It "Defers integrity while a retrying recovery state exists, not only when blocked" {
        $retryingRoot = Join-Path $TestDrive ('watchdog-reason-retrying-' + [guid]::NewGuid().ToString('N'))
        Write-WatchdogRecoveryState -Root $retryingRoot -State 'retrying'

        Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $retryingRoot | Should -Be 'blocked'
    }

    It "Wires the blocked repair and the unfinished-run guard ahead of the integrity restore" {
        $content = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1") -Raw
        $reasonStart = $content.IndexOf('Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $OpenPathRoot')
        $repairStart = $content.IndexOf('Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $OpenPathRoot')
        $restoreStart = $content.IndexOf('Restore-OpenPathIntegrity -IntegrityResult')

        $content | Should -Match 'journal-intent\.json'
        $content | Should -Match 'recovery-state\.json'
        $content | Should -Match 'self_update_recovery_blocked'
        $content | Should -Match 'self_update_repair_failed'
        $reasonStart | Should -BeGreaterThan -1
        $repairStart | Should -BeGreaterThan $reasonStart
        $restoreStart | Should -BeGreaterThan $repairStart
    }

    It "Wires the resume attempt ahead of the integrity restore" {
        $content = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1") -Raw
        $resumeStart = $content.IndexOf('Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $OpenPathRoot')
        $restoreStart = $content.IndexOf('Restore-OpenPathIntegrity -IntegrityResult')

        $content | Should -Match 'Get-OpenPathScheduledTaskCatalog'
        $content | Should -Not -Match "Start-ScheduledTask -TaskName 'OpenPath-AgentUpdate'"
        $content | Should -Match 'self_update_finalization_retry_failed'
        $resumeStart | Should -BeGreaterThan -1
        $restoreStart | Should -BeGreaterThan $resumeStart
    }

    Context "Stale fail-safe watchdog behavior" {
        It "Does not count DNS failures or roll back while the stale fail-safe marker is active" {
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "Watchdog.Runtime.ps1")
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "Watchdog.FailCount.ps1")
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "EndpointPolicyState.ps1")

            $testRoot = Join-Path $TestDrive ("watchdog-stale-failsafe-" + [guid]::NewGuid().ToString('N'))
            $dataDir = Join-Path $testRoot 'data'
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $dataDir 'whitelist.txt') -Value "## WHITELIST`nblocked.example.org" -Encoding UTF8
            Set-Content -LiteralPath (Join-Path $dataDir 'stale-failsafe-state.json') -Value '{}' -Encoding UTF8
            $failCountPath = Join-Path $dataDir 'watchdog-fails.txt'
            Set-Content -LiteralPath $failCountPath -Value '2' -Encoding UTF8
            $global:OpenPathStaleFailsafeProbeDomain = ''
            $global:OpenPathStaleFailsafeRollbackAttempted = $false

            function global:Get-OpenPathWatchdogTaskHealth { param($OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathWhitelistSectionsFromFile {
                param([string]$Path)
                [pscustomobject]@{ IsDisabled = $false; Whitelist = @('blocked.example.org'); BlockedSubdomains = @() }
            }
            function Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks {
                param($Config, $PortalModeActive, $CaptiveState)
                [pscustomobject]@{ Issues = @(); ReasonCodes = @() }
            }
            function global:Get-Service { param($DisplayName, $ErrorAction) return $null }
            function New-OpenPathWatchdogProtectedModeRepairPlan {
                param($PolicyState, $AcrylicServiceRunning, $AcrylicServiceAutoStart, $DnsResolutionHealthy, $DnsSinkholeHealthy, $FirewallActive, $LocalDnsConfigured, $AffectedLocalDnsAdapterNames, $BridgeFiltersDetected, $AffectedBridgeFilterAdapterNames)
                $issues = @()
                $recovery = @()
                if (-not $DnsResolutionHealthy) {
                    $issues += 'DNS resolution failed for allowed domain'
                    $recovery += 'DNS resolution failed for allowed domain'
                }
                [pscustomobject]@{ Actions = @(); Issues = $issues; RecoveryEligibleIssues = $recovery }
            }
            function Invoke-OpenPathEndpointStateRepairPlan { param($Plan, $Config) }
            function global:Test-DNSResolution {
                $global:OpenPathStaleFailsafeProbeDomain = (Get-Content -LiteralPath (Join-Path $testRoot 'data\whitelist.txt') |
                        Where-Object { $_ -and -not $_.StartsWith('#') } |
                        Select-Object -First 1)
                return $false
            }
            function global:Test-DNSSinkhole { param($Domain) return $true }
            function global:Test-FirewallActive { return $true }
            function Get-OpenPathActiveIpv4AdaptersMissingLocalDns { return @() }
            function global:Get-OpenPathAdaptersWithBridgeFilters { param($ExtraComponentIds, $Allowlist) return @() }
            function global:Test-OpenPathIntegrity { return [pscustomobject]@{ Tampered = $false; BaselinePresent = $true; Healthy = $true } }
            function Invoke-OpenPathWatchdogAppControlHealth {
                param($Config, $OpenPathRoot, $GroupSyncFailed)
                [pscustomobject]@{ Issues = @(); ReasonCodes = @(); RecoveryEligibleIssues = @() }
            }
            function Invoke-OpenPathWatchdogFirefoxPolicySync { }
            function Invoke-OpenPathWatchdogEgressFloorCheck { param($Config, $OpenPathRoot) }
            function global:Test-OpenPathSplitDnsTopologyDrift { return [pscustomobject]@{ Drifted = $false; Reason = '' } }
            function global:Get-OpenPathFirefoxNativeHostCompiledHealth {
                param($Config)
                [pscustomobject]@{ BoundaryActive = $false; ReasonCode = ''; UsesCompiledHost = $false; CompiledHealthy = $true }
            }
            function global:Get-OpenPathSmartAppControlState { return [pscustomobject]@{ State = 'off' } }
            function Restore-CheckpointFromWatchdog {
                $global:OpenPathStaleFailsafeRollbackAttempted = $true
                return $false
            }
            function global:Write-OpenPathLog { param([string]$Message, [string]$Level) }

            try {
                $checkResult = Invoke-OpenPathWatchdogChecks `
                    -Config ([pscustomobject]@{}) `
                    -PortalModeActive $false `
                    -CaptiveState 'Direct' `
                    -OpenPathRoot $testRoot `
                    -StaleFailsafeStatePath (Join-Path $dataDir 'stale-failsafe-state.json')

                $checkResult.StaleFailsafeActive | Should -BeTrue
                $global:OpenPathStaleFailsafeProbeDomain | Should -Be 'blocked.example.org'
                $checkResult.Issues | Should -Contain 'DNS resolution failed for allowed domain'
                $checkResult.RecoveryEligibleIssues | Should -Contain 'DNS resolution failed for allowed domain'

                $outcome = Get-OpenPathWatchdogOutcome `
                    -Config ([pscustomobject]@{}) `
                    -Issues $checkResult.Issues `
                    -ReasonCodes $checkResult.ReasonCodes `
                    -RecoveryEligibleIssues $checkResult.RecoveryEligibleIssues `
                    -StaleFailsafeActive $checkResult.StaleFailsafeActive `
                    -IntegrityTampered $checkResult.IntegrityTampered `
                    -FailOpenActive $checkResult.FailOpenActive `
                    -PortalModeActive $false `
                    -WatchdogFailCountPath $failCountPath `
                    -OpenPathRoot $testRoot

                $outcome.Status | Should -Be 'STALE_FAILSAFE'
                $outcome.WatchdogFailCount | Should -Be 0
                (Get-Content -LiteralPath $failCountPath -Raw).Trim() | Should -Be '0'
                $global:OpenPathStaleFailsafeRollbackAttempted | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathWhitelistSectionsFromFile -ErrorAction SilentlyContinue
                Remove-Item Function:\Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks, Function:\Get-Service -ErrorAction SilentlyContinue
                Remove-Item Function:\New-OpenPathWatchdogProtectedModeRepairPlan, Function:\Invoke-OpenPathEndpointStateRepairPlan -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-FirewallActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathActiveIpv4AdaptersMissingLocalDns, Function:\Get-OpenPathAdaptersWithBridgeFilters -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathIntegrity, Function:\Invoke-OpenPathWatchdogAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Invoke-OpenPathWatchdogFirefoxPolicySync, Function:\Invoke-OpenPathWatchdogEgressFloorCheck -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathSplitDnsTopologyDrift, Function:\Get-OpenPathFirefoxNativeHostCompiledHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathSmartAppControlState, Function:\Restore-CheckpointFromWatchdog -ErrorAction SilentlyContinue
                Remove-Item Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
                Remove-Variable -Name OpenPathStaleFailsafeProbeDomain, OpenPathStaleFailsafeRollbackAttempted -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }
}


Describe "Watchdog blocked update wiring" {
    It "exports the recovery-state helpers the watchdog resolves by command name" {
        Import-Module (Join-Path (Join-Path $PSScriptRoot "..") "lib/Common.psm1") -Force -Global
        Get-Command -Name 'Read-OpenPathAgentUpdateRecoveryState' -ErrorAction SilentlyContinue |
            Should -Not -BeNullOrEmpty
        Get-Command -Name 'Test-OpenPathAgentUpdateRecoveryBlocked' -ErrorAction SilentlyContinue |
            Should -Not -BeNullOrEmpty
    }
}

Describe "Watchdog classroom AppControl" {
    BeforeEach {
        $script:WatchRoot = Join-Path $TestDrive ('watch-classroom-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:WatchRoot 'data') -Force | Out-Null
        $script:WatchConfig = [pscustomobject]@{
            enableNonAdminAppControl   = $true
            nonAdminAppControlMode     = 'Enforced'
            appControlProfile          = 'ManagedBrowserCompatibility'
            appControlCommitState      = 'committed'
            activeAppControlProfile    = 'ManagedBrowserCompatibility'
            approvedStudentBrowsers    = @('Firefox')
            classroomAppControl        = [pscustomobject]@{
                available = $true
                approvedApplications = @([pscustomobject]@{
                        publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                        productName   = 'VISUAL STUDIO CODE'
                    })
            }
        }
        $script:WatchApp = $script:WatchConfig.classroomAppControl.approvedApplications[0]
        if (-not (Get-Command Write-OpenPathAppControlClassroomState -ErrorAction SilentlyContinue)) {
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'AppControl.ClassroomState.ps1')
        }
        function global:Write-OpenPathLog { param($Message, $Level) }
        function global:Get-LocalGroup { param($Name) [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
        function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
        $script:WatchSetCalls = 0
        $script:WatchSetApps = $null
        $script:WatchHealthCalls = 0
        function global:Set-OpenPathNonAdminAppControl {
            param($OpenPathRoot, $Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications)
            $script:WatchSetCalls++
            $script:WatchSetApps = @($ClassroomApplications)
            return $true
        }
    }

    AfterEach {
        Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
    }

    It "does not repair a free classroom whose policy is already AuditOnly" {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Watchdog.Runtime.ps1')
        $hash = Get-OpenPathClassroomApplicationListHash -Applications @($script:WatchApp)
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:WatchRoot -DesiredState 'free' -ListHash $hash
        $script:WatchHealthParams = $null
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot, $ClassroomApplications)
            $script:WatchHealthParams = [pscustomobject]@{ Mode = $Mode; Apps = @($ClassroomApplications) }
            [pscustomobject]@{ Healthy = ($Mode -eq 'AuditOnly'); ReasonCodes = @() }
        }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $script:WatchConfig -OpenPathRoot $script:WatchRoot

        $result.Healthy | Should -BeTrue
        $script:WatchSetCalls | Should -Be 0
        $script:WatchHealthParams.Mode | Should -Be 'AuditOnly'
        @($script:WatchHealthParams.Apps).Count | Should -Be 1
    }

    It "repairs a class classroom toward Enforced with the classroom applications" {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Watchdog.Runtime.ps1')
        $hash = Get-OpenPathClassroomApplicationListHash -Applications @($script:WatchApp)
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:WatchRoot -DesiredState 'class' -ListHash $hash
        $script:WatchHealthCalls = 0
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot, $ClassroomApplications)
            $script:WatchHealthCalls++
            $healthy = $script:WatchHealthCalls -gt 1
            [pscustomobject]@{
                Healthy = $healthy
                ReasonCodes = if ($healthy) { @() } else { @('appcontrol_effective_policy_invalid') }
            }
        }

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $script:WatchConfig -OpenPathRoot $script:WatchRoot

        $script:WatchSetCalls | Should -Be 1
        @($script:WatchSetApps).Count | Should -Be 1
        $script:WatchSetApps[0].productName | Should -Be 'VISUAL STUDIO CODE'
        $result.Healthy | Should -BeTrue
    }

    It "syncs Windows Installer policy according to effective mode and removes it when disabled" {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Watchdog.Runtime.ps1')
        $script:msiSyncModes = [System.Collections.Generic.List[string]]::new()
        $script:msiRemoveCalls = 0
        function global:Sync-OpenPathWindowsInstallerPolicy {
            param([string]$Mode, [switch]$PassThru)
            $script:msiSyncModes.Add($Mode)
            [pscustomobject]@{ Applied = $true; Changed = $false; Mode = $Mode; FailureCode = '' }
        }
        function global:Remove-OpenPathWindowsInstallerPolicy {
            $script:msiRemoveCalls++
            [pscustomobject]@{ Complete = $true; Removed = $true; Restored = $false; Skipped = @(); FailureCodes = @() }
        }
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot, $ClassroomApplications)
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        try {
            $hash = Get-OpenPathClassroomApplicationListHash -Applications @($script:WatchApp)
            Write-OpenPathAppControlClassroomState -OpenPathRoot $script:WatchRoot -DesiredState 'class' -ListHash $hash
            Invoke-OpenPathWatchdogAppControlHealth -Config $script:WatchConfig -OpenPathRoot $script:WatchRoot | Out-Null

            Write-OpenPathAppControlClassroomState -OpenPathRoot $script:WatchRoot -DesiredState 'free' -ListHash $hash
            Invoke-OpenPathWatchdogAppControlHealth -Config $script:WatchConfig -OpenPathRoot $script:WatchRoot | Out-Null

            @($script:msiSyncModes) | Should -Be @('Enforced', 'AuditOnly')

            $disabledConfig = [pscustomobject]@{ enableNonAdminAppControl = $false }
            Invoke-OpenPathWatchdogAppControlHealth -Config $disabledConfig -OpenPathRoot $script:WatchRoot | Out-Null
            $script:msiRemoveCalls | Should -Be 1
        }
        finally {
            Remove-Item Function:\Sync-OpenPathWindowsInstallerPolicy, Function:\Remove-OpenPathWindowsInstallerPolicy -ErrorAction SilentlyContinue
        }
    }

    It "syncs SafeBoot AppControl keys when required and removes them when disabled" {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Watchdog.Runtime.ps1')
        $script:safeBootSyncCalls = 0
        $script:safeBootRemoveCalls = 0
        function global:Sync-OpenPathSafeBootAppControl {
            param([AllowNull()][object]$Config, [switch]$PassThru)
            $script:safeBootSyncCalls++
            [pscustomobject]@{ Applied = $true; Changed = $false; Skipped = $false; FailureCode = '' }
        }
        function global:Remove-OpenPathSafeBootAppControl {
            param([switch]$PassThru)
            $script:safeBootRemoveCalls++
            [pscustomobject]@{ Complete = $true; RemovedKeys = @('AppID'); SkippedKeys = @(); RefusedKeys = @(); RetainedKeys = @(); FailureCodes = @() }
        }
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot, $ClassroomApplications)
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        try {
            $hash = Get-OpenPathClassroomApplicationListHash -Applications @($script:WatchApp)
            Write-OpenPathAppControlClassroomState -OpenPathRoot $script:WatchRoot -DesiredState 'class' -ListHash $hash
            Invoke-OpenPathWatchdogAppControlHealth -Config $script:WatchConfig -OpenPathRoot $script:WatchRoot | Out-Null
            $script:safeBootSyncCalls | Should -Be 1
            $script:safeBootRemoveCalls | Should -Be 0

            $disabledConfig = [pscustomobject]@{ enableNonAdminAppControl = $false }
            Invoke-OpenPathWatchdogAppControlHealth -Config $disabledConfig -OpenPathRoot $script:WatchRoot | Out-Null
            $script:safeBootRemoveCalls | Should -Be 1
        }
        finally {
            Remove-Item Function:\Sync-OpenPathSafeBootAppControl, Function:\Remove-OpenPathSafeBootAppControl -ErrorAction SilentlyContinue
        }
    }
}

Describe "Watchdog AppControl MDM channel default" {
    BeforeEach {
        $script:WatchInternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:WatchInternalPath 'Watchdog.Runtime.ps1')
        . (Join-Path $script:WatchInternalPath 'AppControl.Channel.ps1')
        $script:mdmRemovalCalls = 0
        $script:mdmHealthCodes = @()
        function global:Write-OpenPathLog {}
        function global:Get-LocalGroup { param([string]$Name) [pscustomobject]@{ Name = [string]$Name } }
        function global:Sync-OpenPathRestrictedGroup { param([bool]$CreateIfMissing) return $true }
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications, $OpenPathRoot)
            [pscustomobject]@{
                Healthy     = $true
                ReasonCodes = @($script:mdmHealthCodes)
            }
        }
        function global:Test-OpenPathAppControlMdmPolicyPresent { param($OpenPathRoot) return $true }
        function global:Remove-OpenPathAppControlMdmPolicy {
            param($OpenPathRoot)
            $script:mdmRemovalCalls++
            return $true
        }
        function global:Reset-WatchdogFailCount { param($WatchdogFailCountPath) return 0 }
        function global:Increment-WatchdogFailCount { param($WatchdogFailCountPath) return 1 }
        Mock Test-OpenPathAppLockerCommandsAvailable { $false }
        Mock Test-OpenPathMdmAppLockerClassesAvailable { $true }
        Mock Get-OpenPathAppLockerEditionPosture {
            [pscustomobject]@{
                EditionId = 'Core'
                State     = 'not-enforced'
                Findings  = @('appcontrol_edition_not_enforced')
            }
        }
        $script:MdmHomeConfig = [pscustomobject]@{
            enableNonAdminAppControl = $true
            nonAdminAppControlMode   = 'Enforced'
            appControlProfile        = 'ManagedBrowserCompatibility'
            appControlCommitState    = 'committed'
            activeAppControlProfile  = 'ManagedBrowserCompatibility'
            installState             = 'complete'
        }
    }

    AfterEach {
        Remove-Item Function:\Write-OpenPathLog, Function:\Get-LocalGroup, Function:\Sync-OpenPathRestrictedGroup, Function:\Get-OpenPathNonAdminAppControlHealth, Function:\Test-OpenPathAppControlMdmPolicyPresent, Function:\Remove-OpenPathAppControlMdmPolicy, Function:\Reset-WatchdogFailCount, Function:\Increment-WatchdogFailCount -ErrorAction SilentlyContinue
        Remove-Variable -Name mdmRemovalCalls, mdmHealthCodes, MdmHomeConfig -Scope Script -ErrorAction SilentlyContinue
    }

    It "does not remove the MDM policy on a Home PC whose default channel is MDM and key is absent" {
        $root = Join-Path $TestDrive ('watch-mdm-default-' + [guid]::NewGuid().ToString('N'))

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $script:MdmHomeConfig -OpenPathRoot $root

        $script:mdmRemovalCalls | Should -Be 0
        $result.Healthy | Should -BeTrue
    }

    It "removes the MDM policy once on a Home PC with the key explicitly false" {
        $script:MdmHomeConfig | Add-Member -NotePropertyName appControlMdmChannelEnabled -NotePropertyValue $false
        $root = Join-Path $TestDrive ('watch-mdm-off-' + [guid]::NewGuid().ToString('N'))

        $result = Invoke-OpenPathWatchdogAppControlHealth -Config $script:MdmHomeConfig -OpenPathRoot $root

        $script:mdmRemovalCalls | Should -Be 1
        $result | Should -Not -BeNullOrEmpty
    }

    It "keeps a healthy Home MDM PC HEALTHY while preserving the informative running-apps code in the report" {
        $script:mdmHealthCodes = @('appcontrol_running_apps_not_closed')
        $root = Join-Path $TestDrive ('watch-mdm-healthy-' + [guid]::NewGuid().ToString('N'))

        $appControl = Invoke-OpenPathWatchdogAppControlHealth -Config $script:MdmHomeConfig -OpenPathRoot $root
        $outcome = Get-OpenPathWatchdogOutcome `
            -Config $script:MdmHomeConfig `
            -Issues @($appControl.Issues) `
            -ReasonCodes @($appControl.ReasonCodes) `
            -RecoveryEligibleIssues @($appControl.RecoveryEligibleIssues) `
            -StaleFailsafeActive $false `
            -IntegrityTampered $false `
            -FailOpenActive $false `
            -PortalModeActive $false `
            -WatchdogFailCountPath (Join-Path $root 'data\watchdog-fails.txt') `
            -OpenPathRoot $root

        $appControl.Healthy | Should -BeTrue
        @($appControl.Issues).Count | Should -Be 0
        $outcome.Status | Should -Be 'HEALTHY'
        $outcome.ReasonCodes | Should -Contain 'appcontrol_running_apps_not_closed'
    }
}
