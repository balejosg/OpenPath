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
    @{ Code = 'strict-catalog-invalid'; Text = 'Strict application approval catalog is invalid' },
    @{ Code = 'strict-required-rule-missing'; Text = 'Strict AppControl required rule is missing' },
    @{ Code = 'strict-effective-policy-mismatch'; Text = 'Strict AppControl effective policy does not match the configured profile' },
    @{ Code = 'strict-runtime-probe-failed'; Text = 'Strict AppControl runtime probe failed' },
    @{ Code = 'appcontrol_recovery_required'; Text = 'AppControl transition is incomplete; repair is deferred' },
    @{ Code = 'appcontrol_recovery_check_unavailable'; Text = 'AppControl recovery check unavailable' },
    @{ Code = 'appcontrol_windows_runtime_inventory_failed'; Text = 'Windows runtime inventory for AppControl failed' },
    @{ Code = 'appcontrol_inbox_packaged_app_denied'; Text = 'AppControl denies an inbox Microsoft packaged app' }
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

        $expected = @($global:PostureTestHealthCodeTexts | ForEach-Object { $_.Code } | Sort-Object)
        $actual = @($emitted | Sort-Object)
        ($actual -join ',') | Should -Be ($expected -join ',')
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
}
