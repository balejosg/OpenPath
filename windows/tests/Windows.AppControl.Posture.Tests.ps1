# AppControl posture leaf and single commit writer tests.
# The leaf is loaded by dot-source, like its production callers; the writer
# tests import the AppControl module so its exported surface is exercised.

$global:PostureTestHealthCodeTexts = @(
    @{ Code = 'appcontrol_capability_unavailable'; Text = 'AppControl capability unavailable' },
    @{ Code = 'appcontrol_browser_inventory_degraded'; Text = 'Browser inventory is degraded' },
    @{ Code = 'appcontrol_restricted_target_missing'; Text = 'OpenPath-Restricted target is missing' },
    @{ Code = 'appcontrol_appidsvc_not_running'; Text = 'AppIDSvc is not running' },
    @{ Code = 'appcontrol_filter_driver_not_running'; Text = 'applockerfltr driver is not running' },
    @{ Code = 'appcontrol_local_policy_absent'; Text = 'AppControl local policy is absent' },
    @{ Code = 'appcontrol_local_policy_invalid'; Text = 'AppControl local policy is invalid' },
    @{ Code = 'appcontrol_effective_policy_absent'; Text = 'AppControl effective policy is absent' },
    @{ Code = 'appcontrol_effective_policy_invalid'; Text = 'AppControl effective policy invalid' },
    @{ Code = 'appcontrol_runtime_evaluation_unavailable'; Text = 'AppControl runtime evaluation unavailable' },
    @{ Code = 'appcontrol_runtime_evaluation_failed'; Text = 'AppControl runtime evaluation failed' },
    @{ Code = 'appcontrol_runtime_arbitrary_exe_allowed'; Text = 'AppControl arbitrary executable is allowed' },
    @{ Code = 'appcontrol_runtime_edge_allowed'; Text = 'AppControl Edge executable is allowed' },
    @{ Code = 'appcontrol_runtime_firefox_not_allowed'; Text = 'AppControl Firefox executable is not allowed' },
    @{ Code = 'appcontrol_probe_cleanup_failed'; Text = 'AppControl probe cleanup failed' },
    @{ Code = 'strict_catalog_invalid'; Text = 'Strict application approval catalog is invalid' },
    @{ Code = 'strict_required_rule_missing'; Text = 'Strict AppControl required rule is missing' },
    @{ Code = 'strict_effective_policy_mismatch'; Text = 'Strict AppControl effective policy does not match the configured profile' },
    @{ Code = 'strict_runtime_probe_failed'; Text = 'Strict AppControl runtime probe failed' },
    @{ Code = 'appcontrol_recovery_required'; Text = 'AppControl transition is incomplete; repair is deferred' },
    @{ Code = 'appcontrol_recovery_check_unavailable'; Text = 'AppControl recovery check unavailable' },
    @{ Code = 'appcontrol_windows_runtime_inventory_failed'; Text = 'Windows runtime inventory for AppControl failed' },
    @{ Code = 'appcontrol_inbox_packaged_app_denied'; Text = 'AppControl denies an inbox Microsoft packaged app' },
    @{ Code = 'appcontrol_mdm_policy_absent'; Text = 'AppControl MDM policy is absent' },
    @{ Code = 'appcontrol_mdm_policy_mismatch'; Text = 'AppControl MDM policy does not match the desired policy' }
)

Describe 'AppControl intent' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'AppControl.Posture.ps1')
    }

    It 'treats a missing enableNonAdminAppControl as required' {
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{})

        $intent.Required | Should -BeTrue
        $intent.ConfigAvailable | Should -BeTrue
    }

    It 'treats a null config as required and unavailable' {
        $intent = Get-OpenPathAppControlIntent -Config $null

        $intent.Required | Should -BeTrue
        $intent.ConfigAvailable | Should -BeFalse
    }

    It 'honours an explicit <Value> as <Expected>' -TestCases @(
        @{ Value = $false; Expected = $false },
        @{ Value = 0; Expected = $false },
        @{ Value = $true; Expected = $true },
        @{ Value = 1; Expected = $true }
    ) {
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{ enableNonAdminAppControl = $Value })

        $intent.Required | Should -Be $Expected
    }

    It 'reads an ordered dictionary like the installer config' {
        $disabled = Get-OpenPathAppControlIntent -Config ([ordered]@{
                enableNonAdminAppControl = $false
                appControlProfile       = 'StrictApplicationAllowlist'
            })
        $disabled.Required | Should -BeFalse
        $disabled.Profile | Should -Be 'StrictApplicationAllowlist'

        $missing = Get-OpenPathAppControlIntent -Config ([ordered]@{})
        $missing.Required | Should -BeTrue
    }

    It 'applies the defaults for mode, profile, browsers and catalog' {
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{})

        $intent.Mode | Should -Be 'Enforced'
        $intent.Profile | Should -Be 'ManagedBrowserCompatibility'
        @($intent.ApprovedBrowsers) | Should -Be @('Firefox')
        $intent.ApplicationCatalog | Should -BeNullOrEmpty

        $emptyBrowsers = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{ approvedStudentBrowsers = @() })
        @($emptyBrowsers.ApprovedBrowsers) | Should -Be @('Firefox')

        $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
        $explicit = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{
                nonAdminAppControlMode     = 'AuditOnly'
                appControlProfile          = 'StrictApplicationAllowlist'
                approvedStudentBrowsers    = @('Firefox', 'Edge')
                approvedApplicationCatalog = $catalog
            })
        $explicit.Mode | Should -Be 'AuditOnly'
        $explicit.Profile | Should -Be 'StrictApplicationAllowlist'
        @($explicit.ApprovedBrowsers) | Should -Be @('Firefox', 'Edge')
        $explicit.ApplicationCatalog | Should -Be $catalog
    }

    It 'falls back to Firefox when approvedStudentBrowsers holds only <Case>' -TestCases @(
        @{ Case = 'null'; Value = $null }
        @{ Case = 'an empty string'; Value = @('') }
        @{ Case = 'blank entries'; Value = @('', ' ', $null) }
    ) {
        param($Case, $Value)
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{ approvedStudentBrowsers = $Value })
        @($intent.ApprovedBrowsers) | Should -Be @('Firefox')
    }

    It 'drops blank entries from approvedStudentBrowsers' {
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{ approvedStudentBrowsers = @('', 'Firefox', ' ', 'Edge') })
        @($intent.ApprovedBrowsers) | Should -Be @('Firefox', 'Edge')
    }

    It 'reads a generic dictionary without throwing' {
        $config = [System.Collections.Generic.Dictionary[string, object]]::new()
        $config['enableNonAdminAppControl'] = $false
        $config['appControlProfile'] = 'StrictApplicationAllowlist'
        $intent = Get-OpenPathAppControlIntent -Config $config
        $intent.Required | Should -BeFalse
        $intent.Profile | Should -Be 'StrictApplicationAllowlist'
    }

    It 'reports commit state, active profile and install state verbatim' {
        $absent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{})

        $absent.CommitState | Should -Be ''
        $absent.ActiveProfile | Should -Be ''
        $absent.ActiveProfileRecorded | Should -BeFalse
        $absent.InstallState | Should -Be ''

        $recorded = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{
                activeAppControlProfile = 'none'
                appControlCommitState   = 'pending'
                installState            = 'installing'
            })
        $recorded.ActiveProfile | Should -Be 'none'
        $recorded.ActiveProfileRecorded | Should -BeTrue
        $recorded.CommitState | Should -Be 'pending'
        $recorded.InstallState | Should -Be 'installing'
    }

    It 'defaults opt-in MSI and DLL AppLocker flags to off in compatibility mode' {
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{})

        $intent.Profile | Should -Be 'ManagedBrowserCompatibility'
        $intent.MsiRulesEnabled | Should -BeFalse
        $intent.DllRulesEnabled | Should -BeFalse
    }

    It 'forces MSI and DLL AppLocker flags on in the strict profile' {
        $intent = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{
                appControlProfile          = 'StrictApplicationAllowlist'
                appControlMsiRulesEnabled = $false
                appControlDllRulesEnabled = $false
            })

        $intent.Profile | Should -Be 'StrictApplicationAllowlist'
        $intent.MsiRulesEnabled | Should -BeTrue
        $intent.DllRulesEnabled | Should -BeTrue
    }

    It 'parses explicit boolean and truthy string MSI and DLL flags' {
        $enabled = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{
                appControlMsiRulesEnabled = $true
                appControlDllRulesEnabled = ' YES '
            })
        $enabled.MsiRulesEnabled | Should -BeTrue
        $enabled.DllRulesEnabled | Should -BeTrue

        $disabled = Get-OpenPathAppControlIntent -Config ([pscustomobject]@{
                appControlMsiRulesEnabled = $false
                appControlDllRulesEnabled = 'off'
            })
        $disabled.MsiRulesEnabled | Should -BeFalse
        $disabled.DllRulesEnabled | Should -BeFalse

        $strings = Get-OpenPathAppControlIntent -Config ([ordered]@{
                appControlMsiRulesEnabled = 'enabled'
                appControlDllRulesEnabled = '1'
            })
        $strings.MsiRulesEnabled | Should -BeTrue
        $strings.DllRulesEnabled | Should -BeTrue
    }
}

Describe 'AppControl posture' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'AppControl.Posture.ps1')
    }

    BeforeEach {
        $script:ObserveCalls = 0
        Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
    }

    AfterEach {
        Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
    }

    It 'does not observe when AppControl is not required' {
        function global:Get-OpenPathNonAdminAppControlHealth {
            $script:ObserveCalls++
            throw 'must not observe'
        }

        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ enableNonAdminAppControl = $false })

        $script:ObserveCalls | Should -Be 0
        $posture.Healthy | Should -BeTrue
        @($posture.ReasonCodes).Count | Should -Be 0
        $posture.NeedsRepair | Should -BeFalse
        $posture.NeedsCommit | Should -BeFalse
    }

    It 'reports configuration_unavailable for a null config without observing' {
        function global:Get-OpenPathNonAdminAppControlHealth {
            $script:ObserveCalls++
            throw 'must not observe'
        }

        $posture = Get-OpenPathAppControlPosture -Config $null

        $script:ObserveCalls | Should -Be 0
        @($posture.ReasonCodes) | Should -Be @('configuration_unavailable')
        @($posture.Issues) | Should -Be @('Configuration unavailable for AppControl checks')
        $posture.Healthy | Should -BeFalse
        $posture.NeedsRepair | Should -BeFalse
    }

    It 'is healthy for a committed matching profile and a clean observation' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'committed'
                appControlProfile       = 'ManagedBrowserCompatibility'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            }) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })

        $posture.Healthy | Should -BeTrue
        $posture.BoundaryHealthy | Should -BeTrue
        $posture.ProfileMismatch | Should -BeFalse
        $posture.Uncommitted | Should -BeFalse
        @($posture.ReasonCodes).Count | Should -Be 0
        @($posture.Issues).Count | Should -Be 0
    }

    It 'maps <Code> to its issue text' -TestCases $global:PostureTestHealthCodeTexts {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'committed'
                appControlProfile       = 'ManagedBrowserCompatibility'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            }) -Observation ([pscustomobject]@{ Healthy = $false; ReasonCodes = @($Code) })

        $posture.ReasonCodes | Should -Contain $Code
        $posture.Issues | Should -Contain $Text
        $posture.NeedsRepair | Should -BeTrue
        @($posture.RecoveryEligibleIssues).Count | Should -Be 0
    }

    It 'has issue text for exactly the codes the health snapshot can emit' {
        $modulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'AppControl.psm1'
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($modulePath, [ref]$tokens, [ref]$parseErrors)
        $parseErrors | Should -BeNullOrEmpty

        $functionAst = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Get-OpenPathNonAdminAppControlHealth'
            }, $true)
        $functionAst | Should -Not -BeNullOrEmpty

        $emitted = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($command in @($functionAst.Body.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst]
                    }, $true))) {
            if ($command.CommandElements.Count -ge 2 -and
                $command.CommandElements[0].Extent.Text -eq '$addReasonCode' -and
                $command.CommandElements[1] -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                [void]$emitted.Add([string]$command.CommandElements[1].Value)
            }
        }
        foreach ($hashtable in @($functionAst.Body.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.HashtableAst]
                    }, $true))) {
            foreach ($pair in $hashtable.KeyValuePairs) {
                if ($pair.Item1 -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
                    $pair.Item1.Value -eq 'ReasonCodes') {
                    foreach ($string in @($pair.Item2.FindAll({
                                    param($node)
                                    $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
                                }, $true))) {
                        if ([string]$string.Value -cmatch '^[a-z][a-z0-9_-]{2,63}$') {
                            [void]$emitted.Add([string]$string.Value)
                        }
                    }
                }
            }
        }

        $informational = @(Get-OpenPathAppControlInformationalReasonCodes)
        $expected = @($global:PostureTestHealthCodeTexts | ForEach-Object { $_.Code } | Sort-Object)
        $actual = @($emitted | Where-Object { $informational -notcontains [string]$_ } | Sort-Object)
        ($actual -join ',') | Should -Be ($expected -join ',')
    }

    It 'uses wire-valid reason codes for every issue row' {
        foreach ($row in @($global:PostureTestHealthCodeTexts)) {
            $row.Code | Should -MatchExactly '^[a-z][a-z0-9_]{2,63}$'
        }
        foreach ($code in @('appcontrol_health_check_unavailable', 'appcontrol_profile_mismatch', 'appcontrol_uncommitted', 'configuration_unavailable')) {
            $code | Should -MatchExactly '^[a-z][a-z0-9_]{2,63}$'
        }
    }

    It 'reports appcontrol_health_check_unavailable when the observation is null' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -Observation $null

        $posture.ObservationError | Should -Be 'invalid_result'
        $posture.ReasonCodes | Should -Contain 'appcontrol_health_check_unavailable'
        $posture.Issues | Should -Contain 'AppControl structured health check unavailable'
    }

    It 'reports appcontrol_health_check_unavailable when the observation is invalid' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -Observation ([pscustomobject]@{ ReasonCodes = @() })

        $posture.ObservationError | Should -Be 'invalid_result'
        $posture.ReasonCodes | Should -Contain 'appcontrol_health_check_unavailable'
    }

    It 'reports appcontrol_health_check_unavailable when the observation throws' {
        function global:Get-OpenPathNonAdminAppControlHealth {
            throw 'probe failed'
        }

        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ appControlCommitState = 'committed' })

        $posture.ObservationError | Should -Not -BeNullOrEmpty
        $posture.ReasonCodes | Should -Contain 'appcontrol_health_check_unavailable'
    }

    It 'reports appcontrol_health_check_unavailable when the observation is unhealthy without codes' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -Observation ([pscustomobject]@{ Healthy = $false; ReasonCodes = @() })

        $posture.ReasonCodes | Should -Contain 'appcontrol_health_check_unavailable'
    }

    It 'treats a healthy observation that carries codes as not boundary healthy' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ appControlCommitState = 'committed' }) -Observation ([pscustomobject]@{
                Healthy     = $true
                ReasonCodes = @('appcontrol_browser_inventory_degraded')
            })

        $posture.BoundaryHealthy | Should -BeFalse
        $posture.NeedsRepair | Should -BeTrue
    }

    It 'returns only the running-apps informative reason code as informational' {
        @(Get-OpenPathAppControlInformationalReasonCodes) | Should -Be @('appcontrol_running_apps_not_closed')
    }

    It 'keeps the boundary healthy when only the running-apps informational code is present' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'committed'
                appControlProfile       = 'ManagedBrowserCompatibility'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            }) -Observation ([pscustomobject]@{
                Healthy     = $true
                ReasonCodes = @('appcontrol_running_apps_not_closed')
            })

        $posture.BoundaryHealthy | Should -BeTrue
        $posture.Healthy | Should -BeTrue
        $posture.ReasonCodes | Should -Contain 'appcontrol_running_apps_not_closed'
        @($posture.Issues).Count | Should -Be 0
    }

    It 'reports only the real issue when the running-apps informational code accompanies another reason code' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'committed'
                appControlProfile       = 'ManagedBrowserCompatibility'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            }) -Observation ([pscustomobject]@{
                Healthy     = $false
                ReasonCodes = @('appcontrol_running_apps_not_closed', 'appcontrol_effective_policy_absent')
            })

        $posture.Healthy | Should -BeFalse
        $posture.ReasonCodes | Should -Contain 'appcontrol_running_apps_not_closed'
        $posture.ReasonCodes | Should -Contain 'appcontrol_effective_policy_absent'
        @($posture.Issues) | Should -Be @('AppControl effective policy is absent')
    }

    It 'decides the profile mismatch for <Profile> and <Active>' -TestCases @(
        @{ Profile = $null; Active = $null; Expected = $false },
        @{ Profile = 'StrictApplicationAllowlist'; Active = $null; Expected = $true },
        @{ Profile = $null; Active = 'none'; Expected = $true },
        @{ Profile = $null; Active = ''; Expected = $true },
        @{ Profile = $null; Active = 'managedbrowsercompatibility'; Expected = $false },
        @{ Profile = 'StrictApplicationAllowlist'; Active = 'ManagedBrowserCompatibility'; Expected = $true }
    ) {
        $config = [ordered]@{ appControlCommitState = 'committed' }
        if ($null -ne $Profile) { $config['appControlProfile'] = $Profile }
        if ($null -ne $Active) { $config['activeAppControlProfile'] = $Active }

        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]$config) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })

        $posture.ProfileMismatch | Should -Be $Expected
    }

    It 'decides the commit state for <State>' -TestCases @(
        @{ State = $null; Uncommitted = $true; Text = 'AppControl commit state is uncommitted' },
        @{ State = ''; Uncommitted = $true; Text = 'AppControl commit state is uncommitted' },
        @{ State = 'pending'; Uncommitted = $true; Text = 'AppControl commit state is uncommitted (pending)' },
        @{ State = 'failed'; Uncommitted = $true; Text = 'AppControl commit state is uncommitted (failed)' },
        @{ State = 'none'; Uncommitted = $true; Text = 'AppControl commit state is uncommitted (none)' },
        @{ State = 'committed'; Uncommitted = $false; Text = '' },
        @{ State = 'Committed'; Uncommitted = $false; Text = '' }
    ) {
        $config = [ordered]@{}
        if ($null -ne $State) { $config['appControlCommitState'] = $State }

        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]$config) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })

        $posture.Uncommitted | Should -Be $Uncommitted
        if ($Text) {
            $posture.Issues | Should -Contain $Text
        }
    }

    It 'orders reason codes as observation, mismatch, uncommitted without duplicates' {
        $posture = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
            }) -Observation ([pscustomobject]@{
                Healthy     = $false
                ReasonCodes = @('appcontrol_effective_policy_absent', 'appcontrol_effective_policy_absent')
            })

        @($posture.ReasonCodes) | Should -Be @(
            'appcontrol_effective_policy_absent',
            'appcontrol_profile_mismatch',
            'appcontrol_uncommitted'
        )
    }

    It 'needs commit only for a required and available config that is uncommitted or mismatched' {
        $this = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                enableNonAdminAppControl = $false
                appControlCommitState    = 'pending'
            }) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })
        $this.NeedsCommit | Should -BeFalse

        $nullConfig = Get-OpenPathAppControlPosture -Config $null
        $nullConfig.NeedsCommit | Should -BeFalse

        $committed = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'committed'
                appControlProfile       = 'ManagedBrowserCompatibility'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            }) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })
        $committed.NeedsCommit | Should -BeFalse

        $pending = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{ appControlCommitState = 'pending' }) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })
        $pending.NeedsCommit | Should -BeTrue

        $mismatch = Get-OpenPathAppControlPosture -Config ([pscustomobject]@{
                appControlCommitState   = 'committed'
                activeAppControlProfile = 'none'
            }) -Observation ([pscustomobject]@{ Healthy = $true; ReasonCodes = @() })
        $mismatch.NeedsCommit | Should -BeTrue
    }

    It 'passes the intent to the health snapshot' {
        $global:PostureObservedArguments = $null
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot)
            $global:PostureObservedArguments = [pscustomobject]@{
                Mode     = $Mode
                Browsers = @($ApprovedBrowsers)
                Profile  = $Profile
                Catalog  = $ApplicationCatalog
                Root     = $OpenPathRoot
                Bound    = $PSBoundParameters
            }
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }
        $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
        $config = [pscustomobject]@{
            nonAdminAppControlMode     = 'AuditOnly'
            approvedStudentBrowsers    = @('Firefox', 'Edge')
            appControlProfile          = 'StrictApplicationAllowlist'
            approvedApplicationCatalog = $catalog
        }

        try {
            Get-OpenPathAppControlPosture -Config $config -OpenPathRoot 'D:\OpenPath' | Out-Null

            $global:PostureObservedArguments.Mode | Should -Be 'AuditOnly'
            @($global:PostureObservedArguments.Browsers) | Should -Be @('Firefox', 'Edge')
            $global:PostureObservedArguments.Profile | Should -Be 'StrictApplicationAllowlist'
            $global:PostureObservedArguments.Catalog | Should -Be $catalog
            $global:PostureObservedArguments.Root | Should -Be 'D:\OpenPath'
            $global:PostureObservedArguments.Bound.ContainsKey('OpenPathRoot') | Should -BeTrue

            Get-OpenPathAppControlPosture -Config $config | Out-Null
            $global:PostureObservedArguments.Bound.ContainsKey('OpenPathRoot') | Should -BeFalse
        }
        finally {
            Remove-Variable -Name PostureObservedArguments -Scope Global -ErrorAction SilentlyContinue
        }
    }

    It 'forwards opt-in MSI and DLL enforcement flags to a capable health command' {
        $global:PostureObservedEnforcement = $null
        function global:Get-OpenPathNonAdminAppControlHealth {
            param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot, [bool]$EnforceMsiRules, [bool]$EnforceDllRules)
            $global:PostureObservedEnforcement = [pscustomobject]@{
                Msi = [bool]$EnforceMsiRules
                Dll = [bool]$EnforceDllRules
                Bound = $PSBoundParameters
            }
            [pscustomobject]@{ Healthy = $true; ReasonCodes = @() }
        }

        try {
            $config = [pscustomobject]@{
                appControlCommitState     = 'committed'
                appControlProfile         = 'ManagedBrowserCompatibility'
                activeAppControlProfile   = 'ManagedBrowserCompatibility'
                appControlMsiRulesEnabled = $true
                appControlDllRulesEnabled = $false
            }
            Get-OpenPathAppControlPosture -Config $config | Out-Null

            $global:PostureObservedEnforcement.Msi | Should -BeTrue
            $global:PostureObservedEnforcement.Dll | Should -BeFalse
            $global:PostureObservedEnforcement.Bound.ContainsKey('EnforceMsiRules') | Should -BeTrue
            $global:PostureObservedEnforcement.Bound.ContainsKey('EnforceDllRules') | Should -BeTrue

            $strictConfig = [pscustomobject]@{
                appControlCommitState     = 'committed'
                appControlProfile         = 'StrictApplicationAllowlist'
                activeAppControlProfile   = 'StrictApplicationAllowlist'
                appControlMsiRulesEnabled = $false
                appControlDllRulesEnabled = $false
            }
            Get-OpenPathAppControlPosture -Config $strictConfig | Out-Null

            $global:PostureObservedEnforcement.Msi | Should -BeTrue
            $global:PostureObservedEnforcement.Dll | Should -BeTrue
        }
        finally {
            Remove-Variable -Name PostureObservedEnforcement -Scope Global -ErrorAction SilentlyContinue
        }
    }
}

function global:Write-OpenPathPostureTestConfig {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Values
    )
    ([pscustomobject]$Values) | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding UTF8
}

Describe 'AppControl commit writer' {
    BeforeAll {
        $script:ModulePath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'AppControl.psm1'
        Import-Module $script:ModulePath -Force -Global -ErrorAction Stop
    }

    BeforeEach {
        $script:WriterRoot = Join-Path $TestDrive ('writer-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:WriterRoot 'data') -Force | Out-Null
        $script:WriterConfigPath = Join-Path (Join-Path $script:WriterRoot 'data') 'config.json'
        $global:PostureWriterLock = [pscustomobject]@{
            Acquired  = $true
            Abandoned = $false
            ReasonCode = $null
            Mutex     = $null
            MutexName = 'Global\OpenPath-AppControl-v1'
        }
        Mock -ModuleName AppControl Enter-OpenPathAppControlTransaction { $global:PostureWriterLock }
        Mock -ModuleName AppControl Exit-OpenPathAppControlTransaction { }
        Mock -ModuleName AppControl Get-OpenPathAppControlPendingRecovery { @() }
    }

    AfterEach {
        Remove-Variable -Name PostureWriterLock -Scope Global -ErrorAction SilentlyContinue
    }

    It 'commits a transaction and records its id' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                appControlTransactionId = 'tx-prev'
            })

        Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' -TransactionId 'tx-1'

        $saved = Get-Content -LiteralPath $script:WriterConfigPath -Raw | ConvertFrom-Json
        $saved.appControlCommitState | Should -Be 'committed'
        $saved.activeAppControlProfile | Should -Be 'ManagedBrowserCompatibility'
        $saved.appControlTransactionId | Should -Be 'tx-1'
        Should -Invoke Enter-OpenPathAppControlTransaction -ModuleName AppControl -Times 0 -Exactly
    }

    It 'adopts a verified boundary without touching the transaction id' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                appControlTransactionId = 'tx-prev'
            })

        Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced'

        $saved = Get-Content -LiteralPath $script:WriterConfigPath -Raw | ConvertFrom-Json
        $saved.appControlCommitState | Should -Be 'committed'
        $saved.activeAppControlProfile | Should -Be 'ManagedBrowserCompatibility'
        $saved.appControlTransactionId | Should -Be 'tx-prev'
        Should -Invoke Enter-OpenPathAppControlTransaction -ModuleName AppControl -Times 1 -Exactly
        Should -Invoke Exit-OpenPathAppControlTransaction -ModuleName AppControl -Times 1 -Exactly
    }

    It 'adopts a legacy config with the default profile and mode' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                enableNonAdminAppControl = $true
                appControlCommitState    = 'pending'
                activeAppControlProfile  = 'none'
                appControlTransactionId  = 'tx-prev'
            })

        Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced'

        $saved = Get-Content -LiteralPath $script:WriterConfigPath -Raw | ConvertFrom-Json
        $saved.appControlCommitState | Should -Be 'committed'
        $saved.activeAppControlProfile | Should -Be 'ManagedBrowserCompatibility'
        $saved.appControlTransactionId | Should -Be 'tx-prev'
    }

    It 'refuses when the configured intent changed: <Case>' -TestCases @(
        @{ Case = 'profile'; Values = @{ appControlProfile = 'StrictApplicationAllowlist'; nonAdminAppControlMode = 'Enforced'; enableNonAdminAppControl = $true }; Profile = 'ManagedBrowserCompatibility'; Mode = 'Enforced' },
        @{ Case = 'mode'; Values = @{ appControlProfile = 'ManagedBrowserCompatibility'; nonAdminAppControlMode = 'AuditOnly'; enableNonAdminAppControl = $true }; Profile = 'ManagedBrowserCompatibility'; Mode = 'Enforced' },
        @{ Case = 'disabled'; Values = @{ appControlProfile = 'ManagedBrowserCompatibility'; nonAdminAppControlMode = 'Enforced'; enableNonAdminAppControl = $false }; Profile = 'ManagedBrowserCompatibility'; Mode = 'Enforced' }
    ) {
        $configValues = [ordered]@{ appControlCommitState = 'pending'; activeAppControlProfile = 'none'; appControlTransactionId = 'tx-prev' }
        foreach ($key in @($Values.Keys)) { $configValues[$key] = $Values[$key] }
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values $configValues
        $before = Get-Content -LiteralPath $script:WriterConfigPath -Raw
        $memory = [pscustomobject]@{ sentinel = 'keep' }

        { Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile $Profile -Mode $Mode -Config $memory } |
            Should -Throw '*appcontrol_configuration_intent_changed*'

        (Get-Content -LiteralPath $script:WriterConfigPath -Raw) | Should -Be $before
        $memory.PSObject.Properties['appControlCommitState'] | Should -BeNullOrEmpty
        $memory.sentinel | Should -Be 'keep'
    }

    It 'refuses while another AppControl transaction holds the lock' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile      = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode = 'Enforced'
                appControlCommitState  = 'pending'
            })
        $before = Get-Content -LiteralPath $script:WriterConfigPath -Raw
        Mock -ModuleName AppControl Enter-OpenPathAppControlTransaction { [pscustomobject]@{ Acquired = $false } }

        { Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' } |
            Should -Throw '*appcontrol_transaction_busy*'

        (Get-Content -LiteralPath $script:WriterConfigPath -Raw) | Should -Be $before
        Should -Invoke Exit-OpenPathAppControlTransaction -ModuleName AppControl -Times 0 -Exactly
    }

    It 'refuses while a transaction awaits recovery' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile      = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode = 'Enforced'
                appControlCommitState  = 'pending'
            })
        Mock -ModuleName AppControl Get-OpenPathAppControlPendingRecovery { @([pscustomobject]@{ TransactionId = 'tx-pending'; State = 'applied' }) }

        { Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' } |
            Should -Throw '*appcontrol_recovery_required*'

        Should -Invoke Exit-OpenPathAppControlTransaction -ModuleName AppControl -Times 1 -Exactly
    }

    It 'throws appcontrol_config_unavailable when config.json is missing' {
        $memory = [pscustomobject]@{ sentinel = 'keep' }

        { Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' -Config $memory } |
            Should -Throw '*appcontrol_config_unavailable*'

        $memory.sentinel | Should -Be 'keep'
        $memory.PSObject.Properties['appControlCommitState'] | Should -BeNullOrEmpty
        Should -Invoke Exit-OpenPathAppControlTransaction -ModuleName AppControl -Times 1 -Exactly
    }

    It 'fails when the readback does not show the commit' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                appControlTransactionId = 'tx-prev'
            })
        $memory = [pscustomobject]@{ sentinel = 'keep' }
        Mock -ModuleName AppControl Write-OpenPathAtomicJsonFile { }

        { Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' -Config $memory } |
            Should -Throw '*appcontrol_config_commit_readback_failed*'

        $memory.sentinel | Should -Be 'keep'
        $memory.PSObject.Properties['appControlCommitState'] | Should -BeNullOrEmpty
        Should -Invoke Exit-OpenPathAppControlTransaction -ModuleName AppControl -Times 1 -Exactly
    }

    It 'assigns existing committed fields in the in-memory config after readback' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                appControlTransactionId = 'tx-prev'
            })
        $memory = [pscustomobject]@{ appControlCommitState = 'pending'; activeAppControlProfile = 'none' }

        Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' -Config $memory

        $memory.appControlCommitState | Should -Be 'committed'
        $memory.activeAppControlProfile | Should -Be 'ManagedBrowserCompatibility'
    }

    It 'adds missing committed fields in the in-memory config after readback' {
        Write-OpenPathPostureTestConfig -Path $script:WriterConfigPath -Values ([ordered]@{
                appControlProfile      = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode = 'Enforced'
                appControlCommitState  = 'pending'
            })
        $memory = [pscustomobject]@{ sentinel = 'keep' }

        Set-OpenPathAppControlCommittedConfig -OpenPathRoot $script:WriterRoot -Profile 'ManagedBrowserCompatibility' -Mode 'Enforced' -Config $memory

        $memory.appControlCommitState | Should -Be 'committed'
        $memory.activeAppControlProfile | Should -Be 'ManagedBrowserCompatibility'
        $memory.sentinel | Should -Be 'keep'
    }

    It 'exports the writer' {
        Get-Command Set-OpenPathAppControlCommittedConfig -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
    }
}

Describe 'AppControl classroom state and effective intent' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'AppControl.Catalog.ps1')
        . (Join-Path $script:InternalPath 'AppControl.ClassroomState.ps1')
        . (Join-Path $script:InternalPath 'AppControl.Posture.ps1')
        if (-not (Get-Command Write-OpenPathLog -ErrorAction SilentlyContinue)) {
            function global:Write-OpenPathLog { param($Message, $Level) }
        }
    }

    function script:New-ClassroomIntentConfig {
        param(
            [string]$Mode = 'Enforced',
            [string]$Profile = 'ManagedBrowserCompatibility',
            [object]$ClassroomAppControl = $null
        )
        $config = [pscustomobject]@{
            nonAdminAppControlMode = $Mode
            appControlProfile      = $Profile
        }
        if ($null -ne $ClassroomAppControl) {
            $config | Add-Member -MemberType NoteProperty -Name classroomAppControl -Value $ClassroomAppControl
        }
        return $config
    }

    function script:New-ApprovedApp {
        param([string]$ProductName = 'VISUAL STUDIO CODE')
        return [pscustomobject]@{
            publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            productName   = $ProductName
        }
    }

    It 'resolves the desired classroom state only from IsDisabled and stale-failsafe' {
        Resolve-OpenPathClassroomDesiredState -WhitelistSections ([pscustomobject]@{ IsDisabled = $true }) -StaleFailsafeActive $false | Should -Be 'free'
        Resolve-OpenPathClassroomDesiredState -WhitelistSections ([pscustomobject]@{ IsDisabled = $true }) -StaleFailsafeActive $true | Should -Be 'class'
        Resolve-OpenPathClassroomDesiredState -WhitelistSections ([pscustomobject]@{ IsDisabled = $false }) -StaleFailsafeActive $false | Should -Be 'class'
        Resolve-OpenPathClassroomDesiredState -WhitelistSections ([pscustomobject]@{ IsDisabled = $false }) -StaleFailsafeActive $false | Should -Be 'class'
    }

    It 'writes and reads classroom state atomically' {
        $root = Join-Path $TestDrive ('classroom-state-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
        Write-OpenPathAppControlClassroomState -OpenPathRoot $root -DesiredState 'free' -ListHash 'abc123'
        $state = Read-OpenPathAppControlClassroomState -OpenPathRoot $root
        $state.DesiredState | Should -Be 'free'
        $state.ListHash | Should -Be 'abc123'
        $state.UpdatedAt | Should -Not -BeNullOrEmpty
    }

    It 'returns null for missing or corrupt state' {
        $root = Join-Path $TestDrive ('classroom-state-bad-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
        Read-OpenPathAppControlClassroomState -OpenPathRoot $root | Should -BeNullOrEmpty
        Set-Content -LiteralPath (Get-OpenPathAppControlClassroomStatePath -OpenPathRoot $root) -Value '{not-json' -Encoding UTF8
        Read-OpenPathAppControlClassroomState -OpenPathRoot $root | Should -BeNullOrEmpty
    }

    It 'uses AuditOnly when the operator is Enforced and the classroom is free' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'Enforced' -ClassroomAppControl ([pscustomobject]@{
                    available = $true
                    approvedApplications = @((New-ApprovedApp))
                })) -ClassroomState ([pscustomobject]@{ DesiredState = 'free'; ListHash = 'h'; UpdatedAt = 'now' })

        $intent.OperatorMode | Should -Be 'Enforced'
        $intent.Mode | Should -Be 'AuditOnly'
        $intent.ClassroomFeatureActive | Should -BeTrue
        $intent.ClassroomState | Should -Be 'free'
        @($intent.ClassroomApplications).Count | Should -Be 1
        $intent.ClassroomListHash | Should -Be (Get-OpenPathClassroomApplicationListHash -Applications @((New-ApprovedApp)))
    }

    It 'keeps Enforced in class when the operator is Enforced' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'Enforced' -ClassroomAppControl ([pscustomobject]@{
                    available = $true
                    approvedApplications = @((New-ApprovedApp))
                })) -ClassroomState ([pscustomobject]@{ DesiredState = 'class'; ListHash = 'h'; UpdatedAt = 'now' })

        $intent.OperatorMode | Should -Be 'Enforced'
        $intent.Mode | Should -Be 'Enforced'
        $intent.ClassroomState | Should -Be 'class'
    }

    It 'keeps AuditOnly in class when the operator chose AuditOnly' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'AuditOnly' -ClassroomAppControl ([pscustomobject]@{
                    available = $true
                    approvedApplications = @((New-ApprovedApp))
                })) -ClassroomState ([pscustomobject]@{ DesiredState = 'class'; ListHash = 'h'; UpdatedAt = 'now' })

        $intent.OperatorMode | Should -Be 'AuditOnly'
        $intent.Mode | Should -Be 'AuditOnly'
    }

    It 'stays inactive and keeps the operator mode without classroomAppControl' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'AuditOnly')

        $intent.Mode | Should -Be 'AuditOnly'
        $intent.OperatorMode | Should -Be 'AuditOnly'
        $intent.ClassroomFeatureActive | Should -BeFalse
        $intent.ClassroomState | Should -Be 'none'
        @($intent.ClassroomApplications).Count | Should -Be 0
    }

    It 'stays inactive when the operator disabled non-admin AppControl, even with a classroom list' {
        $config = New-ClassroomIntentConfig -Mode 'Enforced' -ClassroomAppControl ([pscustomobject]@{
                available = $true
                approvedApplications = @((New-ApprovedApp))
            })
        $config | Add-Member -MemberType NoteProperty -Name enableNonAdminAppControl -Value $false

        $intent = Get-OpenPathAppControlIntent -Config $config -ClassroomState ([pscustomobject]@{ DesiredState = 'free'; ListHash = 'h'; UpdatedAt = 'now' })

        $intent.Required | Should -BeFalse
        $intent.ClassroomFeatureActive | Should -BeFalse
        $intent.ClassroomState | Should -Be 'none'
        $intent.Mode | Should -Be 'Enforced'
        @($intent.ClassroomApplications).Count | Should -Be 0
    }

    It 'stays inactive in the strict profile even with a classroom list' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'Enforced' -Profile 'StrictApplicationAllowlist' -ClassroomAppControl ([pscustomobject]@{
                    available = $true
                    approvedApplications = @((New-ApprovedApp))
                })) -ClassroomState ([pscustomobject]@{ DesiredState = 'free'; ListHash = 'h'; UpdatedAt = 'now' })

        $intent.Mode | Should -Be 'Enforced'
        $intent.ClassroomFeatureActive | Should -BeFalse
        $intent.ClassroomState | Should -Be 'none'
        @($intent.ClassroomApplications).Count | Should -Be 0
    }

    It 'fails closed to class when the classroom state file is missing' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'Enforced' -ClassroomAppControl ([pscustomobject]@{
                    available = $true
                    approvedApplications = @((New-ApprovedApp))
                })) -ClassroomState $null

        $intent.ClassroomState | Should -Be 'class'
        $intent.Mode | Should -Be 'Enforced'
    }

    It 'filters never-approvable applications out of the effective intent' {
        $intent = Get-OpenPathAppControlIntent -Config (New-ClassroomIntentConfig -Mode 'Enforced' -ClassroomAppControl ([pscustomobject]@{
                    available = $true
                    approvedApplications = @(
                        (New-ApprovedApp -ProductName 'MICROSOFT® WINDOWS® OPERATING SYSTEM'),
                        (New-ApprovedApp)
                    )
                })) -ClassroomState ([pscustomobject]@{ DesiredState = 'class'; ListHash = 'h'; UpdatedAt = 'now' })

        @($intent.ClassroomApplications).Count | Should -Be 1
        $intent.ClassroomApplications[0].productName | Should -Be 'VISUAL STUDIO CODE'
    }
}
