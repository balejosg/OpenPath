Describe "Watchdog check stages" {
    BeforeAll {
        $script:runtimePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
        . $script:runtimePath
    }

    BeforeEach {
        function global:Write-OpenPathLog { param($Message, $Level) }
        function global:Read-OpenPathDnsFailureModeState { param($OpenPathRoot) $null }
        function global:Read-OpenPathStaleFailsafeState { param($Path) [pscustomobject]@{ Active = $false } }
        function global:Get-OpenPathWhitelistSectionsFromFile { param($Path) [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() } }
        function global:Clear-OpenPathOpenClassroomPostureState { param($OpenPathRoot) }
        function global:Get-Service { param($DisplayName) $null }
        function global:Test-DNSResolution { return $true }
        function global:Test-DNSSinkhole { param($Domain) return $true }
        function global:Test-FirewallActive { return $true }
        function global:Get-OpenPathAdaptersWithBridgeFilters { param($ExtraComponentIds, $Allowlist) @() }
        function global:Get-ScheduledTask { param($TaskName) [pscustomobject]@{ TaskName = $TaskName; State = 'Running' } }
        function global:Start-ScheduledTask { param($TaskName) }
        function global:Test-OpenPathSplitDnsTopologyDrift { [pscustomobject]@{ Drifted = $false; Reason = '' } }
        function global:Update-AcrylicHost { param($WhitelistedDomains, $BlockedSubdomains) return $true }
        function global:Restart-AcrylicService { }
        function global:Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = 'acrylic'; Phase = 'stable' } }
        function global:Restart-OpenPathAgentService { }
        function global:Get-OpenPathDnsEngineService { $null }
        function global:Start-OpenPathDnsEngine { return $true }
        function global:Set-OpenPathDnsEngineAutoStart { return $true }
        function global:Restart-OpenPathDnsEngine { return $true }
        function global:Update-OpenPathDnsPolicy { param($WhitelistedDomains, $BlockedSubdomains) return $true }
        function global:Get-AcrylicPath { return 'C:\Acrylic\AcrylicService.exe' }
        function global:Set-OpenPathFirewall { param($UpstreamDNS, $AcrylicPath) }
        function global:Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'listening' } }
        function global:Get-OpenPathDnsFailureClass { param($ProxyState, $LocalResolutionHealthy) return $null }
        function global:Invoke-OpenPathDnsProxyRepair { param($FailureClass, $Config) [pscustomobject]@{ ReasonCode = ''; Repaired = $true } }
        function global:Enter-OpenPathAgentUpdateLock { param($TimeoutMilliseconds) [pscustomobject]@{ Acquired = $true } }
        function global:Exit-OpenPathAgentUpdateLock { param($Lock) }
        function global:Test-OpenPathIntegrity { [pscustomobject]@{ BaselinePresent = $true; Healthy = $true } }
        function global:Restore-OpenPathIntegrity { param($IntegrityResult) [pscustomobject]@{ Healthy = $true } }
        function global:Get-OpenPathFirefoxNativeHostCompiledHealth { param($Config) [pscustomobject]@{ BoundaryActive = $false; ReasonCode = '' } }
        function global:Get-OpenPathSmartAppControlState { [pscustomobject]@{ State = 'off' } }
    }

    Context "Stage result" {
        It "keeps the four result fields" {
            $result = New-OpenPathWatchdogStageResult -Issues @('issue') -ReasonCodes @('code') -RecoveryEligibleIssues @('issue') -Facts @{ A = 1 }

            @($result.Issues) | Should -Be @('issue')
            @($result.ReasonCodes) | Should -Be @('code')
            @($result.RecoveryEligibleIssues) | Should -Be @('issue')
            $result.Facts.A | Should -Be 1
        }

        It "merges reason codes without duplicates" {
            $issues = [System.Collections.Generic.List[string]]::new()
            $reasonCodes = [System.Collections.Generic.List[string]]::new()
            $recovery = [System.Collections.Generic.List[string]]::new()
            $facts = @{}

            Add-OpenPathWatchdogStageResult -StageResult (New-OpenPathWatchdogStageResult -Issues @('a', 'a') -ReasonCodes @('one', 'one')) -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recovery -Facts $facts
            Add-OpenPathWatchdogStageResult -StageResult (New-OpenPathWatchdogStageResult -ReasonCodes @('one', 'two') -Facts @{ X = 2 }) -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recovery -Facts $facts

            @($issues) | Should -Be @('a', 'a')
            @($reasonCodes) | Should -Be @('one', 'two')
            $facts.X | Should -Be 2
        }
    }

    Context "Task health stage" {
        It "reports the missing task issue and reason code" {
            Mock Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $false; ReasonCodes = @('watchdog_task_missing') } }

            $result = Invoke-OpenPathWatchdogTaskHealthStage -OpenPathRoot 'C:\OpenPath'

            $result.Issues | Should -Contain 'OpenPath-Watchdog task is missing'
            $result.ReasonCodes | Should -Contain 'watchdog_task_missing'
        }

        It "is empty when the task is healthy" {
            Mock Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }

            $result = Invoke-OpenPathWatchdogTaskHealthStage -OpenPathRoot 'C:\OpenPath'

            @($result.Issues).Count | Should -Be 0
            @($result.ReasonCodes).Count | Should -Be 0
        }

        It "fails closed without throwing when the probe throws" {
            Mock Get-OpenPathWatchdogTaskHealth { throw 'probe failed' }

            $result = Invoke-OpenPathWatchdogTaskHealthStage -OpenPathRoot 'C:\OpenPath'

            $result.Issues | Should -Contain 'OpenPath-Watchdog task is not runnable'
            $result.ReasonCodes | Should -Contain 'watchdog_task_not_runnable'
        }
    }

    Context "Egress floor invariant stage" {
        It "passes the invariant result through" {
            Mock Invoke-OpenPathWatchdogEgressFloorInvariantCheck { [pscustomobject]@{ ReasonCode = 'egress_floor_invariant_broken'; Issue = 'Egress floor invariant broken' } }

            $result = Invoke-OpenPathWatchdogEgressFloorInvariantStage -Config $null -OpenPathRoot 'C:\OpenPath'

            $result.Issues | Should -Contain 'Egress floor invariant broken'
            $result.ReasonCodes | Should -Contain 'egress_floor_invariant_broken'
        }

        It "logs and returns empty when the invariant throws" {
            Mock Invoke-OpenPathWatchdogEgressFloorInvariantCheck { throw 'probe failed' }
            Mock Write-OpenPathLog { }

            $result = Invoke-OpenPathWatchdogEgressFloorInvariantStage -Config $null -OpenPathRoot 'C:\OpenPath'

            @($result.Issues).Count | Should -Be 0
            Should -Invoke Write-OpenPathLog -ParameterFilter { $Message -like 'Watchdog: Error checking the outbound egress floor invariant:*' } -Times 1
        }
    }

    Context "Policy state stage" {
        It "publishes the policy facts and the protected-mode gate" {
            Mock Read-OpenPathDnsFailureModeState { $null }
            Mock Read-OpenPathStaleFailsafeState { [pscustomobject]@{ Active = $false } }
            Mock Get-OpenPathEndpointPolicyState { [pscustomobject]@{ IsDisabled = $false; FailOpenActive = $false; PortalModeActive = $false; StaleFailsafeActive = $false; FailureModeOpenActive = $false; ProtectedModeEligible = $true } }
            function global:Get-OpenPathWhitelistSectionsFromFile { [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() } }
            function global:Clear-OpenPathOpenClassroomPostureState { }

            try {
                $root = Join-Path $TestDrive ('policy-facts-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
                $result = Invoke-OpenPathWatchdogPolicyStateStage -Config $null -PortalModeActive $false -OpenPathRoot $root -StaleFailsafeStatePath (Join-Path $root 'data/stale-failsafe-state.json')

                $result.Facts.ShouldRunProtectedModeChecks | Should -BeTrue
                $result.Facts.ShouldRunDnsProxyChecks | Should -BeTrue
                $result.Facts.PolicyState.ProtectedModeEligible | Should -BeTrue
                $result.Facts.RepairContext | Should -Not -BeNullOrEmpty
                $result.Facts.RepairContext.PortalModeActive | Should -BeFalse
                $result.Facts.RepairContext.LocalWhitelistPath | Should -Match 'whitelist\.txt'
                $result.Facts.ContainsKey('InvokeProtectedModeRepair') | Should -BeFalse
                $result.Facts.ContainsKey('LocalWhitelistPath') | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\Clear-OpenPathOpenClassroomPostureState -ErrorAction SilentlyContinue
            }
        }

        It "builds one repair context with the stage facts" {
            $script:policyStageRoot = Join-Path $TestDrive ('policy-stage-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $script:policyStageRoot 'data') -Force | Out-Null
            $script:policyStageFailureMode = [pscustomobject]@{ mode = 'protected' }
            function global:Read-OpenPathDnsFailureModeState { $script:policyStageFailureMode }
            function global:Read-OpenPathStaleFailsafeState { param($Path) [pscustomobject]@{ Active = $false } }
            function global:Get-OpenPathEndpointPolicyState {
                param($WhitelistSections, $PortalModeActive, $StaleFailsafeActive, $FailureModeState)
                [pscustomobject]@{
                    IsDisabled = $false
                    FailOpenActive = $false
                    PortalModeActive = $false
                    StaleFailsafeActive = $false
                    FailureModeOpenActive = $false
                    ProtectedModeEligible = $true
                }
            }
            function global:Get-OpenPathWhitelistSectionsFromFile {
                param($Path)
                return [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() }
            }
            function global:Clear-OpenPathOpenClassroomPostureState { }

            try {
                $stalePath = Join-Path $script:policyStageRoot 'data\stale-failsafe-state.json'
                $config = [pscustomobject]@{ enableNonAdminAppControl = $false }
                $result = Invoke-OpenPathWatchdogPolicyStateStage -Config $config -PortalModeActive $true -OpenPathRoot $script:policyStageRoot -StaleFailsafeStatePath $stalePath
                $context = $result.Facts.RepairContext

                $context.Config | Should -Be $config
                $context.LocalWhitelistPath | Should -Be (Join-Path $script:policyStageRoot 'data\whitelist.txt')
                $context.PortalModeActive | Should -BeTrue
                $context.StaleFailsafeStatePath | Should -Be $stalePath
                $context.FailureModeState | Should -Be $script:policyStageFailureMode
                @($context.PSObject.Properties.Name) | Should -Be @('Config', 'LocalWhitelistPath', 'PortalModeActive', 'StaleFailsafeStatePath', 'FailureModeState')
            }
            finally {
                Remove-Item Function:\Read-OpenPathDnsFailureModeState, Function:\Read-OpenPathStaleFailsafeState, Function:\Get-OpenPathEndpointPolicyState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\Clear-OpenPathOpenClassroomPostureState -ErrorAction SilentlyContinue
                Remove-Variable -Name policyStageRoot, policyStageFailureMode -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "keeps the protected-mode gate closed in portal mode" {
            Mock Read-OpenPathDnsFailureModeState { $null }
            Mock Read-OpenPathStaleFailsafeState { [pscustomobject]@{ Active = $false } }
            Mock Get-OpenPathEndpointPolicyState { [pscustomobject]@{ IsDisabled = $false; FailOpenActive = $false; PortalModeActive = $true; StaleFailsafeActive = $false; FailureModeOpenActive = $false; ProtectedModeEligible = $false } }
            function global:Get-OpenPathWhitelistSectionsFromFile { [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() } }
            function global:Clear-OpenPathOpenClassroomPostureState { }

            try {
                $root = Join-Path $TestDrive ('policy-portal-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
                $result = Invoke-OpenPathWatchdogPolicyStateStage -Config $null -PortalModeActive $true -OpenPathRoot $root -StaleFailsafeStatePath (Join-Path $root 'data/stale-failsafe-state.json')

                $result.Facts.ShouldRunProtectedModeChecks | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\Clear-OpenPathOpenClassroomPostureState -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Acrylic service stage" {
        It "repairs a stopped service once and reports the issue" {
            $script:acrylicRepairs = 0
            function global:Get-Service { [pscustomobject]@{ Status = 'Stopped'; StartType = 'Automatic' } }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @('StartAcrylicService'); Issues = @('Acrylic service not running'); RecoveryEligibleIssues = @('Acrylic service not running') } }
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:acrylicRepairs++ }

            try {
                $result = Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

                $result.Issues | Should -Contain 'Acrylic service not running'
                $result.RecoveryEligibleIssues | Should -Contain 'Acrylic service not running'
                $script:acrylicRepairs | Should -Be 1
            }
            finally {
                Remove-Item Function:\Get-Service -ErrorAction SilentlyContinue
                Remove-Variable -Name acrylicRepairs -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "does not repair while protected-mode checks are gated off" {
            Mock Get-Service { throw 'service probe must not run' }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @(); Issues = @(); RecoveryEligibleIssues = @() } }
            $script:acrylicRepairs = 0
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:acrylicRepairs++ }

            $result = Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $false }) -ShouldRunProtectedModeChecks $false -RepairContext ([pscustomobject]@{})

            @($result.Issues).Count | Should -Be 0
            $script:acrylicRepairs | Should -Be 0
        }

        It "logs and does not throw when the service probe throws" {
            Mock Get-Service { throw 'probe failed' }
            Mock Write-OpenPathLog { }
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { }

            $result = Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

            @($result.Issues).Count | Should -Be 0
            Should -Invoke Write-OpenPathLog -ParameterFilter { $Message -like 'Watchdog: Error checking Acrylic service:*' } -Times 1
        }
    }

    Context "DNS resolution stage" {
        It "reports and repairs failed resolution" {
            function global:Test-DNSResolution { return $false }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @('RestartAcrylicService'); Issues = @('DNS resolution failed for allowed domain'); RecoveryEligibleIssues = @('DNS resolution failed for allowed domain') } }
            $script:dnsRepairs = 0
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:dnsRepairs++ }

            try {
                $result = Invoke-OpenPathWatchdogDnsResolutionStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -ShouldRunDnsProxyChecks $true -RepairContext ([pscustomobject]@{})

                $result.Issues | Should -Contain 'DNS resolution failed for allowed domain'
                $result.RecoveryEligibleIssues | Should -Contain 'DNS resolution failed for allowed domain'
                $result.Facts.DnsResolutionHealthy | Should -BeFalse
                $script:dnsRepairs | Should -Be 1
            }
            finally {
                Remove-Item Function:\Test-DNSResolution -ErrorAction SilentlyContinue
                Remove-Variable -Name dnsRepairs -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "is empty and skips the probe when the DNS proxy gate is off" {
            function global:Test-DNSResolution { throw 'probe must not run' }
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { }

            try {
                $result = Invoke-OpenPathWatchdogDnsResolutionStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $false }) -ShouldRunProtectedModeChecks $false -ShouldRunDnsProxyChecks $false -RepairContext ([pscustomobject]@{})

                @($result.Issues).Count | Should -Be 0
                $result.Facts.DnsResolutionHealthy | Should -BeNullOrEmpty
            }
            finally {
                Remove-Item Function:\Test-DNSResolution -ErrorAction SilentlyContinue
            }
        }

        It "logs and does not throw when resolution throws" {
            function global:Test-DNSResolution { throw 'probe failed' }
            Mock Write-OpenPathLog { }
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { }

            try {
                $result = Invoke-OpenPathWatchdogDnsResolutionStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -ShouldRunDnsProxyChecks $true -RepairContext ([pscustomobject]@{})

                @($result.Issues).Count | Should -Be 0
                Should -Invoke Write-OpenPathLog -ParameterFilter { $Message -like 'Watchdog: Error checking DNS resolution:*' } -Times 1
            }
            finally {
                Remove-Item Function:\Test-DNSResolution -ErrorAction SilentlyContinue
            }
        }
    }

    Context "DNS proxy stage" {
        It "reports the failure class and a failed repair" {
            function global:Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'stopped' } }
            function global:Get-OpenPathDnsFailureClass { param($ProxyState, $LocalResolutionHealthy) return 'dns_proxy_down' }
            function global:Invoke-OpenPathDnsProxyRepair { param($FailureClass, $Config) [pscustomobject]@{ ReasonCode = 'dns_proxy_repair_failed'; Repaired = $false } }

            try {
                $result = Invoke-OpenPathWatchdogDnsProxyStage -Config $null -ShouldRunDnsProxyChecks $true -DnsResolutionHealthy $null

                $result.ReasonCodes | Should -Contain 'dns_proxy_down'
                $result.ReasonCodes | Should -Contain 'dns_proxy_repair_failed'
                $result.Issues | Should -Contain 'DNS proxy failure: dns_proxy_down'
                $result.Issues | Should -Contain 'DNS proxy repair: dns_proxy_repair_failed'
                $result.Facts.DnsFailureClass | Should -Be 'dns_proxy_down'
            }
            finally {
                Remove-Item Function:\Get-OpenPathDnsProxyState, Function:\Get-OpenPathDnsFailureClass, Function:\Invoke-OpenPathDnsProxyRepair -ErrorAction SilentlyContinue
            }
        }

        It "is empty when the proxy is healthy" {
            function global:Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'listening' } }
            function global:Get-OpenPathDnsFailureClass { param($ProxyState, $LocalResolutionHealthy) return $null }

            try {
                $result = Invoke-OpenPathWatchdogDnsProxyStage -Config $null -ShouldRunDnsProxyChecks $true -DnsResolutionHealthy $true

                @($result.Issues).Count | Should -Be 0
                @($result.ReasonCodes).Count | Should -Be 0
                $result.Facts.DnsProxyState.State | Should -Be 'listening'
            }
            finally {
                Remove-Item Function:\Get-OpenPathDnsProxyState, Function:\Get-OpenPathDnsFailureClass -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Sinkhole, firewall and local DNS stages" {
        It "reports the sinkhole issue without attempting a repair" {
            function global:Test-DNSSinkhole { param($Domain) return $false }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @(); Issues = @('DNS sinkhole not working'); RecoveryEligibleIssues = @('DNS sinkhole not working') } }

            try {
                $result = Invoke-OpenPathWatchdogSinkholeStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true

                $result.Issues | Should -Contain 'DNS sinkhole not working'
                $result.RecoveryEligibleIssues | Should -Contain 'DNS sinkhole not working'
            }
            finally {
                Remove-Item Function:\Test-DNSSinkhole -ErrorAction SilentlyContinue
            }
        }

        It "repairs inactive firewall rules" {
            function global:Test-FirewallActive { return $false }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @('SetOpenPathFirewall'); Issues = @('Firewall rules not active'); RecoveryEligibleIssues = @('Firewall rules not active') } }
            $script:firewallRepairs = 0
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:firewallRepairs++ }

            try {
                $result = Invoke-OpenPathWatchdogFirewallStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

                $result.Issues | Should -Contain 'Firewall rules not active'
                $script:firewallRepairs | Should -Be 1
            }
            finally {
                Remove-Item Function:\Test-FirewallActive -ErrorAction SilentlyContinue
                Remove-Variable -Name firewallRepairs -Scope Script -ErrorAction SilentlyContinue
            }
        }

        Context "student DNS rules missing from an active firewall" {
            BeforeEach {
                $script:addedDnsRules = 0
                $script:missingDnsRules = @('rule')
                $script:lockOutcome = 'ran'
                $script:lockReason = 'unset'
                $script:portalActive = $false
                function global:Test-FirewallActive { return $true }
                function global:Get-OpenPathMissingClientDnsFirewallRules { return $script:missingDnsRules }
                function global:Add-OpenPathMissingClientDnsFirewallRules { $script:addedDnsRules++; return $true }
                function global:Test-OpenPathCaptivePortalModeActive { param([switch]$SkipExpiredRestore) return $script:portalActive }
                Mock Invoke-OpenPathEndpointLockScope {
                    param($Lock, $TimeoutMilliseconds, $Recheck, $Action)
                    if ($script:lockOutcome -eq 'ran') {
                        $script:lockReason = [string](& $Recheck)
                        if (-not $script:lockReason) { $null = & $Action }
                    }
                }
                $script:invokeStage = {
                    param([bool]$ShouldRun = $true)
                    Invoke-OpenPathWatchdogFirewallStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $ShouldRun -RepairContext ([pscustomobject]@{})
                }
            }

            AfterEach {
                Remove-Item Function:\Get-OpenPathMissingClientDnsFirewallRules, Function:\Add-OpenPathMissingClientDnsFirewallRules, Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
            }

            It "adds them without reporting an issue" {
                $result = & $script:invokeStage
                $script:addedDnsRules | Should -Be 1
                @($result.Issues).Count | Should -Be 0
            }

            It "does nothing when none is missing" {
                $script:missingDnsRules = @()
                $null = & $script:invokeStage
                $script:addedDnsRules | Should -Be 0
                $script:lockReason | Should -Be 'unset'
            }

            It "does nothing outside protected mode" {
                $null = & $script:invokeStage $false
                $script:addedDnsRules | Should -Be 0
            }

            It "leaves it for the next cycle while an update runs" {
                $script:lockOutcome = 'lock_busy'
                $null = & $script:invokeStage
                $script:addedDnsRules | Should -Be 0
            }

            It "does nothing when protection ended before the lock was taken" {
                function global:Test-FirewallActive { $script:activeReads++; return ($script:activeReads -eq 1) }
                $script:activeReads = 0
                $null = & $script:invokeStage
                $script:addedDnsRules | Should -Be 0
            }

            It "does nothing when a captive portal opened before the lock was taken" {
                $script:portalActive = $true
                $null = & $script:invokeStage
                $script:addedDnsRules | Should -Be 0
            }
        }

        Context "embedded interpreter rules missing from an active firewall" {
            BeforeEach {
                $script:addedEiRules = 0
                $script:missingEiRules = @('rule')
                $script:lockOutcome = 'ran'
                $script:lockReason = 'unset'
                $script:portalActive = $false
                function global:Test-FirewallActive { return $true }
                function global:Get-OpenPathMissingClientDnsFirewallRules { return @() }
                function global:Get-OpenPathMissingEmbeddedInterpreterFirewallRules { return $script:missingEiRules }
                function global:Add-OpenPathMissingEmbeddedInterpreterFirewallRules { $script:addedEiRules++; return $true }
                function global:Test-OpenPathCaptivePortalModeActive { param([switch]$SkipExpiredRestore) return $script:portalActive }
                Mock Invoke-OpenPathEndpointLockScope {
                    param($Lock, $TimeoutMilliseconds, $Recheck, $Action)
                    if ($script:lockOutcome -eq 'ran') {
                        $script:lockReason = [string](& $Recheck)
                        if (-not $script:lockReason) { $null = & $Action }
                    }
                }
                $script:invokeEiStage = {
                    param([bool]$ShouldRun = $true)
                    Invoke-OpenPathWatchdogFirewallStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $ShouldRun -RepairContext ([pscustomobject]@{})
                }
            }

            AfterEach {
                Remove-Item Function:\Get-OpenPathMissingClientDnsFirewallRules, Function:\Get-OpenPathMissingEmbeddedInterpreterFirewallRules, Function:\Add-OpenPathMissingEmbeddedInterpreterFirewallRules, Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
            }

            It "adds them without reporting an issue" {
                $result = & $script:invokeEiStage
                $script:addedEiRules | Should -Be 1
                @($result.Issues).Count | Should -Be 0
            }

            It "does nothing when none is missing or outside protected mode" {
                $script:missingEiRules = @()
                $null = & $script:invokeEiStage
                $script:addedEiRules | Should -Be 0

                $script:missingEiRules = @('rule')
                $null = & $script:invokeEiStage $false
                $script:addedEiRules | Should -Be 0
            }

            It "skips while an update runs or a captive portal is active" {
                $script:lockOutcome = 'lock_busy'
                $null = & $script:invokeEiStage
                $script:addedEiRules | Should -Be 0

                $script:lockOutcome = 'ran'
                $script:portalActive = $true
                $null = & $script:invokeEiStage
                $script:addedEiRules | Should -Be 0
            }
        }

        It "repairs adapters missing local DNS" {
            Mock Get-OpenPathActiveIpv4AdaptersMissingLocalDns { @([pscustomobject]@{ Name = 'Ethernet' }) }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { param($PolicyState, $DnsResolutionHealthy, $DnsSinkholeHealthy, $FirewallActive, $LocalDnsConfigured, $AffectedLocalDnsAdapterNames, $BridgeFiltersDetected)
                [pscustomobject]@{ Actions = @('SetLocalDns'); Issues = @('Local DNS not configured: Ethernet'); RecoveryEligibleIssues = @('Local DNS not configured: Ethernet') }
            }
            $script:localDnsRepairs = 0
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:localDnsRepairs++ }

            $result = Invoke-OpenPathWatchdogLocalDnsStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

            $result.Issues | Should -Contain 'Local DNS not configured: Ethernet'
            $script:localDnsRepairs | Should -Be 1
        }

        It "does nothing for local DNS while gated off" {
            Mock Get-OpenPathActiveIpv4AdaptersMissingLocalDns { @([pscustomobject]@{ Name = 'Ethernet' }) }
            $script:localDnsRepairs = 0
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:localDnsRepairs++ }

            $result = Invoke-OpenPathWatchdogLocalDnsStage -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $false }) -ShouldRunProtectedModeChecks $false -RepairContext ([pscustomobject]@{})

            @($result.Issues).Count | Should -Be 0
            $script:localDnsRepairs | Should -Be 0
        }
    }

    Context "Bridge filter, split DNS and egress floor stages" {
        It "reports and repairs bridged networking" {
            Mock Get-OpenPathAdaptersWithBridgeFilters { @([pscustomobject]@{ Name = 'vEthernet' }) }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @('DisableBridgeFilters'); Issues = @('Bridged VM networking detected: vEthernet'); RecoveryEligibleIssues = @('Bridged VM networking detected: vEthernet') } }
            $script:bridgeRepairs = 0
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:bridgeRepairs++ }

            $result = Invoke-OpenPathWatchdogBridgeFilterStage -Config ([pscustomobject]@{ blockBridgedAdapters = $true }) -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

            $result.Issues | Should -Contain 'Bridged VM networking detected: vEthernet'
            $script:bridgeRepairs | Should -Be 1
        }

        It "refreshes a drifted split-DNS topology through the active engine" {
            Mock Test-OpenPathSplitDnsTopologyDrift { [pscustomobject]@{ Drifted = $true; Reason = 'dhcp changed' } }
            Mock Update-OpenPathDnsPolicy { $true }
            Mock Restart-OpenPathDnsEngine { $true }
            Mock Set-OpenPathFirewall { }

            $sections = [pscustomobject]@{ IsDisabled = $false; Whitelist = @('example.org'); BlockedSubdomains = @() }
            $result = Invoke-OpenPathWatchdogSplitDnsStage -Config ([pscustomobject]@{ enableFirewall = $true; primaryDNS = '1.1.1.1' }) -WhitelistSections $sections -ShouldRunProtectedModeChecks $true

            @($result.Issues).Count | Should -Be 0
            Should -Invoke Update-OpenPathDnsPolicy -Times 1 -Exactly
            Should -Invoke Restart-OpenPathDnsEngine -Times 1 -Exactly
            Should -Invoke Set-OpenPathFirewall -Times 1 -Exactly -ParameterFilter {
                $UpstreamDNS -eq '1.1.1.1' -and $AcrylicPath -eq 'C:\Acrylic\AcrylicService.exe'
            }
        }

        It "rebuilds the firewall after a split-DNS drift on a machine without Acrylic" {
            Mock Test-OpenPathSplitDnsTopologyDrift { [pscustomobject]@{ Drifted = $true; Reason = 'dhcp changed' } }
            Mock Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = 'openpathd'; Phase = 'stable' } }
            Mock Get-AcrylicPath { $null }
            Mock Set-OpenPathFirewall { }
            Mock Write-OpenPathLog { }

            $sections = [pscustomobject]@{ IsDisabled = $false; Whitelist = @('example.org'); BlockedSubdomains = @() }
            Invoke-OpenPathWatchdogSplitDnsStage -Config $null -WhitelistSections $sections -ShouldRunProtectedModeChecks $true | Out-Null

            Should -Invoke Set-OpenPathFirewall -Times 1 -Exactly -ParameterFilter { $UpstreamDNS -eq '8.8.8.8' -and -not $AcrylicPath }
            Should -Invoke Write-OpenPathLog -Times 1 -Exactly -ParameterFilter { $Message -like '*drifted (dhcp changed); refreshing openpathd topology' }
        }

        It "runs the egress floor only while protected mode applies" {
            Mock Invoke-OpenPathWatchdogEgressFloorCheck { }
            $sections = [pscustomobject]@{ IsDisabled = $false }

            Invoke-OpenPathWatchdogEgressFloorStage -Config $null -WhitelistSections $sections -ShouldRunProtectedModeChecks $true -OpenPathRoot 'C:\OpenPath' | Out-Null
            Should -Invoke Invoke-OpenPathWatchdogEgressFloorCheck -Times 1

            Invoke-OpenPathWatchdogEgressFloorStage -Config $null -WhitelistSections $sections -ShouldRunProtectedModeChecks $false -OpenPathRoot 'C:\OpenPath' | Out-Null
            Should -Invoke Invoke-OpenPathWatchdogEgressFloorCheck -Times 1
        }
    }

    Context "openpathd as the active engine" {
        BeforeEach {
            Mock Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = 'openpathd'; Phase = 'stable' } }
            $script:enginePlans = @()
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { $script:enginePlans += $RepairPlan }
            $script:eligible = [pscustomobject]@{ ProtectedModeEligible = $true }
        }

        It "reports and repairs the openpathd service, never Acrylic" {
            Mock Get-Service { throw 'the Acrylic service must not be inspected' }
            Mock Get-OpenPathDnsEngineService { [pscustomobject]@{ Status = 'Stopped'; StartType = 'Manual' } }

            $result = Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState $script:eligible -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

            @($result.Issues) | Should -Be @('openpathd service not running')
            @($result.RecoveryEligibleIssues) | Should -Be @('openpathd service not running')
            $script:enginePlans.Count | Should -Be 1
            @($script:enginePlans[0].Actions) | Should -Be @('StartAcrylicService', 'SetAcrylicServiceAutoStart')
        }

        It "stays quiet while the openpathd service runs" {
            Mock Get-OpenPathDnsEngineService { [pscustomobject]@{ Status = 'Running'; StartType = 'Automatic' } }

            $result = Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState $script:eligible -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})

            @($result.Issues).Count | Should -Be 0
            $script:enginePlans.Count | Should -Be 0
        }

        # The cached Acrylic archive is what keeps the way back possible.
        It "keeps seeding the Acrylic cache while openpathd is healthy" {
            function global:Invoke-OpenPathAcrylicArtifactCacheSeed { param($ProxyState, $LocalResolutionHealthy) }
            Mock Invoke-OpenPathAcrylicArtifactCacheSeed { }
            Mock Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'listening'; Engine = 'openpathd' } }
            Mock Get-OpenPathDnsFailureClass { $null }

            try {
                Invoke-OpenPathWatchdogDnsProxyStage -Config $null -ShouldRunDnsProxyChecks $true -DnsResolutionHealthy $true | Out-Null

                Should -Invoke Invoke-OpenPathAcrylicArtifactCacheSeed -Times 1 -Exactly
            }
            finally {
                Remove-Item Function:\Invoke-OpenPathAcrylicArtifactCacheSeed -ErrorAction SilentlyContinue
            }
        }

        It "applies the plan through the neutral operations and names openpathd" {
            Mock Start-OpenPathDnsEngine { $true }
            Mock Set-OpenPathDnsEngineAutoStart { $true }
            Mock Restart-OpenPathDnsEngine { $true }
            Mock Start-Sleep { }
            Mock Write-OpenPathLog { }

            $plan = [pscustomobject]@{ Actions = @('StartAcrylicService', 'SetAcrylicServiceAutoStart', 'RestartAcrylicService') }
            $result = Invoke-OpenPathEndpointStateRepairPlan -Plan $plan -Config $null

            $result.AcrylicRunning | Should -BeTrue
            Should -Invoke Start-OpenPathDnsEngine -Times 1 -Exactly
            Should -Invoke Set-OpenPathDnsEngineAutoStart -Times 1 -Exactly
            Should -Invoke Restart-OpenPathDnsEngine -Times 1 -Exactly
            Should -Invoke Start-Sleep -Times 0 -Exactly
            Should -Invoke Write-OpenPathLog -Times 3 -Exactly -ParameterFilter { $Message -like '*openpathd*' }
            Should -Invoke Write-OpenPathLog -Times 0 -Exactly -ParameterFilter { $Message -like '*Acrylic*' }
        }

        It "keeps the Acrylic log lines and settle time while Acrylic is the engine" {
            Mock Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = 'acrylic'; Phase = 'stable' } }
            Mock Restart-OpenPathDnsEngine { $true }
            Mock Start-Sleep { }
            Mock Write-OpenPathLog { }

            $plan = [pscustomobject]@{ Actions = @('StartAcrylicService', 'SetAcrylicServiceAutoStart', 'RestartAcrylicService') }
            Invoke-OpenPathEndpointStateRepairPlan -Plan $plan -Config $null | Out-Null

            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 3 }
            foreach ($line in @(
                    'Watchdog: Acrylic service not running, attempting restart...',
                    'Watchdog: Acrylic service is not set to start automatically, fixing...',
                    'Watchdog: DNS resolution failed, restarting Acrylic...')) {
                Should -Invoke Write-OpenPathLog -Times 1 -Exactly -ParameterFilter { $Message -eq $line }
            }
        }

        It "reconfigures the firewall without an Acrylic path when there is none" {
            Mock Get-AcrylicPath { $null }
            Mock Set-OpenPathFirewall { }

            $plan = [pscustomobject]@{ Actions = @('SetOpenPathFirewall') }
            Invoke-OpenPathEndpointStateRepairPlan -Plan $plan -Config ([pscustomobject]@{ primaryDNS = '9.9.9.9' }) | Out-Null

            Should -Invoke Set-OpenPathFirewall -Times 1 -Exactly -ParameterFilter { $UpstreamDNS -eq '9.9.9.9' -and -not $AcrylicPath }
        }
    }

    Context "Engine switch in progress" {
        BeforeEach {
            Mock Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = $script:switchingEngine; Phase = 'switching' } }
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { }
            $script:eligible = [pscustomobject]@{ ProtectedModeEligible = $true }
        }

        It "leaves the service, resolution, proxy and split-DNS stages idle with <Engine>" -TestCases @(
            @{ Engine = 'acrylic' }
            @{ Engine = 'openpathd' }
        ) {
            param($Engine)

            $script:switchingEngine = $Engine
            Mock Get-Service { [pscustomobject]@{ Status = 'Stopped'; StartType = 'Manual' } }
            Mock Get-OpenPathDnsEngineService { [pscustomobject]@{ Status = 'Stopped'; StartType = 'Manual' } }
            Mock Test-DNSResolution { $false }
            Mock Get-OpenPathDnsProxyState { [pscustomobject]@{ State = 'listening' } }
            Mock Get-OpenPathDnsFailureClass { 'dns_proxy_down' }
            Mock Invoke-OpenPathDnsProxyRepair { [pscustomobject]@{ ReasonCode = ''; Repaired = $true } }
            Mock Test-OpenPathSplitDnsTopologyDrift { [pscustomobject]@{ Drifted = $true; Reason = 'dhcp changed' } }
            Mock Update-OpenPathDnsPolicy { $true }
            Mock Set-OpenPathFirewall { }
            function global:Invoke-OpenPathDnsEngineRecovery { }
            Mock Invoke-OpenPathDnsEngineRecovery { }

            $stages = @(
                Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState $script:eligible -ShouldRunProtectedModeChecks $true -RepairContext ([pscustomobject]@{})
                Invoke-OpenPathWatchdogDnsResolutionStage -PolicyState $script:eligible -ShouldRunProtectedModeChecks $true -ShouldRunDnsProxyChecks $true -RepairContext ([pscustomobject]@{})
                Invoke-OpenPathWatchdogDnsProxyStage -Config $null -ShouldRunDnsProxyChecks $true -DnsResolutionHealthy $false
                Invoke-OpenPathWatchdogSplitDnsStage -Config $null -WhitelistSections ([pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() }) -ShouldRunProtectedModeChecks $true
            )

            foreach ($stage in $stages) {
                @($stage.Issues).Count | Should -Be 0
                @($stage.ReasonCodes).Count | Should -Be 0
                @($stage.RecoveryEligibleIssues).Count | Should -Be 0
            }
            Should -Invoke Invoke-OpenPathWatchdogProtectedModeRepair -Times 0 -Exactly
            Should -Invoke Test-DNSResolution -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathDnsProxyRepair -Times 0 -Exactly
            Should -Invoke Update-OpenPathDnsPolicy -Times 0 -Exactly
            Should -Invoke Set-OpenPathFirewall -Times 0 -Exactly
            # The service stage is the one that takes the machine out of it.
            Should -Invoke Invoke-OpenPathDnsEngineRecovery -Times 1 -Exactly
            Remove-Item Function:\Invoke-OpenPathDnsEngineRecovery
        }
    }

    Context "Resident task stage" {
        It "restarts stopped SSE and dependency worker tasks" {
            $script:startedTasks = @()
            function global:Get-ScheduledTask { param($TaskName) [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' } }
            function global:Start-ScheduledTask { param($TaskName) $script:startedTasks += $TaskName }

            try {
                $result = Invoke-OpenPathWatchdogResidentTaskStage

                $result.Issues | Should -Contain 'SSE listener not running'
                $result.Issues | Should -Contain 'Runtime dependency worker not running'
                $script:startedTasks | Should -Contain 'OpenPath-SSE'
                $script:startedTasks | Should -Contain 'OpenPath-RuntimeDependencyWorker'
            }
            finally {
                Remove-Item Function:\Get-ScheduledTask, Function:\Start-ScheduledTask -ErrorAction SilentlyContinue
                Remove-Variable -Name startedTasks -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "neither reports nor starts a dependency worker that is not wanted" {
            $script:startedTasks = @()
            function global:Get-ScheduledTask { param($TaskName) [pscustomobject]@{ TaskName = $TaskName; State = 'Ready' } }
            function global:Start-ScheduledTask { param($TaskName) $script:startedTasks += $TaskName }
            function global:Test-OpenPathRuntimeDependencyWorkerWanted { return $false }

            try {
                $result = Invoke-OpenPathWatchdogResidentTaskStage

                @($result.Issues) | Should -Be @('SSE listener not running')
                @($script:startedTasks) | Should -Be @('OpenPath-SSE')
            }
            finally {
                Remove-Item Function:\Get-ScheduledTask, Function:\Start-ScheduledTask, Function:\Test-OpenPathRuntimeDependencyWorkerWanted -ErrorAction SilentlyContinue
                Remove-Variable -Name startedTasks -Scope Script -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Integrity stage" {
        It "defers integrity when the update lock is held" {
            $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.IntegrityStageBusy.$([guid]::NewGuid().ToString('N'))"
            Mock Read-OpenPathStaleFailsafeState { [pscustomobject]@{ Active = $false } }
            Mock Get-OpenPathWatchdogUnfinishedUpdateReason { return '' }
            Mock Test-OpenPathIntegrity { $script:integrityChecks++ ; [pscustomobject]@{ BaselinePresent = $true; Healthy = $true } }
            $script:integrityChecks = 0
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
            try {
                $ready.Wait(5000) | Should -BeTrue
                $result = Invoke-OpenPathWatchdogIntegrityStage -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) -OpenPathRoot 'C:\OpenPath' -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

                @($result.Issues).Count | Should -Be 0
                $result.Facts.IntegrityTampered | Should -BeFalse
                $script:integrityChecks | Should -Be 0
            }
            finally {
                $release.Set()
                try { $null = $holder.EndInvoke($handle) } catch { }
                $holder.Dispose()
            }
        }

        It "reports tampering when the restore is incomplete" {
            $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.IntegrityStage.$([guid]::NewGuid().ToString('N'))"
            Mock Read-OpenPathStaleFailsafeState { [pscustomobject]@{ Active = $true } }
            Mock Get-OpenPathWatchdogUnfinishedUpdateReason { return '' }
            Mock Test-OpenPathIntegrity { [pscustomobject]@{ BaselinePresent = $true; Healthy = $false } }
            Mock Restore-OpenPathIntegrity { [pscustomobject]@{ Healthy = $false } }

            $result = Invoke-OpenPathWatchdogIntegrityStage -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) -OpenPathRoot 'C:\OpenPath' -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

            $result.Issues | Should -Contain 'Integrity tampering detected'
            $result.Facts.IntegrityTampered | Should -BeTrue
            $result.Facts.StaleFailsafeActive | Should -BeTrue
        }
    }

    Context "Integrity stage with openpathd" {
        BeforeEach {
            $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.IntegrityEngine.$([guid]::NewGuid().ToString('N'))"
            Mock Get-OpenPathWatchdogUnfinishedUpdateReason { return '' }
            Mock Test-OpenPathIntegrity { [pscustomobject]@{ BaselinePresent = $true; Healthy = $false } }
            Mock Restart-OpenPathAgentService { $true }
        }

        It "restarts openpathd <Times> time(s) with <Engine>/<Phase> after restoring <File>" -TestCases @(
            @{ Engine = 'openpathd'; Phase = 'stable'; File = 'C:\OpenPath\bin\openpathd.exe'; Times = 1 }
            @{ Engine = 'openpathd'; Phase = 'stable'; File = 'C:\OpenPath\lib\Common.psm1'; Times = 0 }
            @{ Engine = 'acrylic'; Phase = 'stable'; File = 'C:\OpenPath\bin\openpathd.exe'; Times = 0 }
            @{ Engine = 'openpathd'; Phase = 'switching'; File = 'C:\OpenPath\bin\openpathd.exe'; Times = 0 }
        ) {
            param($Engine, $Phase, $File, $Times)

            $script:restoredFile = $File
            $script:restoreEngine = $Engine
            $script:restorePhase = $Phase
            Mock Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = $script:restoreEngine; Phase = $script:restorePhase } }
            Mock Restore-OpenPathIntegrity { [pscustomobject]@{ Healthy = $true; RestoredFiles = @($script:restoredFile) } }

            Invoke-OpenPathWatchdogIntegrityStage -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) -OpenPathRoot $TestDrive -StaleFailsafeStatePath (Join-Path $TestDrive 'stale.json') | Out-Null

            Should -Invoke Restart-OpenPathAgentService -Times $Times -Exactly
        }
    }

    Context "Integrity stage findings" {
        BeforeEach {
            $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.IntegrityFindings.$([guid]::NewGuid().ToString('N'))"
        }

        It "reports a blocked agent update recovery and returns the stage result" {
            $updateDir = Join-Path (Join-Path $TestDrive 'data') 'agent-update'
            New-Item -ItemType Directory -Path $updateDir -Force | Out-Null
            $statePath = Join-Path $updateDir 'recovery-state.json'
            Set-Content -LiteralPath $statePath -Value '{"schemaVersion":1,"state":"blocked","reasonCode":"self_update_rollback_failed","attempts":3}'
            function global:Test-OpenPathAgentUpdateRecoveryBlocked { param($State) return ([string]$State.state -eq 'blocked') }
            Mock Invoke-OpenPathWatchdogBlockedUpdateRepair {
                [pscustomobject]@{ RetryStarted = $false; ReasonCode = 'self_update_repair_start_failed'; Message = 'Could not start the repair' }
            }

            try {
                $result = Invoke-OpenPathWatchdogIntegrityStage -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) -OpenPathRoot $TestDrive -StaleFailsafeStatePath (Join-Path $TestDrive 'stale.json')

                @($result.Issues) | Should -Be @('Agent update recovery is blocked', 'Could not start the repair')
                @($result.ReasonCodes) | Should -Be @('self_update_recovery_blocked', 'self_update_repair_start_failed')
            }
            finally {
                Remove-Item Function:\Test-OpenPathAgentUpdateRecoveryBlocked -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
            }
        }

        It "reports a committed update the watchdog could not finish and returns the stage result" {
            $journalDir = Join-Path (Join-Path $TestDrive 'data') 'agent-update'
            New-Item -ItemType Directory -Path $journalDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $journalDir 'update-journal.json') -Value '{}'
            Mock Get-OpenPathWatchdogUnfinishedUpdateReason { return 'journal' }
            Mock Invoke-OpenPathWatchdogPendingUpdateFinalization {
                [pscustomobject]@{ RetryStarted = $false; Finalized = $false; ReasonCode = 'self_update_finalization_failed'; Message = 'Finalization failed' }
            }

            $result = Invoke-OpenPathWatchdogIntegrityStage -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) -OpenPathRoot $TestDrive -StaleFailsafeStatePath (Join-Path $TestDrive 'stale.json')

            @($result.Issues) | Should -Be @('Finalization failed')
            @($result.ReasonCodes) | Should -Be @('self_update_finalization_failed')
        }

        It "reports an integrity check error and returns the stage result" {
            Mock Get-OpenPathWatchdogUnfinishedUpdateReason { return '' }
            Mock Test-OpenPathIntegrity { throw 'integrity probe failed' }

            $result = Invoke-OpenPathWatchdogIntegrityStage -Config ([pscustomobject]@{ enableIntegrityChecks = $true }) -OpenPathRoot $TestDrive -StaleFailsafeStatePath (Join-Path $TestDrive 'stale.json')

            @($result.Issues) | Should -Be @('Integrity check error')
            $result.Facts.IntegrityTampered | Should -BeFalse
        }
    }

    Context "AppControl, native host and SAC stages" {
        It "passes AppControl findings through" {
            Mock Invoke-OpenPathWatchdogAppControlHealth { [pscustomobject]@{ Issues = @('AppControl effective policy invalid'); ReasonCodes = @('appcontrol_effective_policy_invalid'); RecoveryEligibleIssues = @('AppControl effective policy invalid') } }

            $result = Invoke-OpenPathWatchdogAppControlStage -Config $null -OpenPathRoot 'C:\OpenPath'

            $result.Issues | Should -Contain 'AppControl effective policy invalid'
            $result.ReasonCodes | Should -Contain 'appcontrol_effective_policy_invalid'
            $result.RecoveryEligibleIssues | Should -Contain 'AppControl effective policy invalid'
        }

        It "fails closed when AppControl throws" {
            Mock Invoke-OpenPathWatchdogAppControlHealth { throw 'probe failed' }
            Mock Write-OpenPathLog { }

            $result = Invoke-OpenPathWatchdogAppControlStage -Config $null -OpenPathRoot 'C:\OpenPath'

            $result.ReasonCodes | Should -Contain 'appcontrol_health_check_unavailable'
            $result.Issues | Should -Contain 'AppControl watchdog check failed'
            Should -Invoke Write-OpenPathLog -ParameterFilter { $Message -like 'Watchdog: AppLocker non-admin app control refresh failed' } -Times 1
        }

        It "reports a boundary-active native host mismatch" {
            function global:Get-OpenPathFirefoxNativeHostCompiledHealth { param($Config) [pscustomobject]@{ BoundaryActive = $true; ReasonCode = 'native_host_smart_app_control_blocked' } }

            try {
                $result = Invoke-OpenPathWatchdogNativeHostStage -Config $null
                $result.ReasonCodes | Should -Contain 'native_host_smart_app_control_blocked'
            }
            finally {
                Remove-Item Function:\Get-OpenPathFirefoxNativeHostCompiledHealth -ErrorAction SilentlyContinue
            }
        }

        It "reports enforced Smart App Control only with the boundary active" {
            function global:Get-OpenPathSmartAppControlState { [pscustomobject]@{ State = 'enforcement' } }

            try {
                $enabled = Invoke-OpenPathWatchdogSmartAppControlStage -Config ([pscustomobject]@{ enableNonAdminAppControl = $true })
                $disabled = Invoke-OpenPathWatchdogSmartAppControlStage -Config ([pscustomobject]@{ enableNonAdminAppControl = $false })
                $missing = Invoke-OpenPathWatchdogSmartAppControlStage -Config ([pscustomobject]@{})
                $nullConfig = Invoke-OpenPathWatchdogSmartAppControlStage -Config $null

                $enabled.ReasonCodes | Should -Contain 'smart_app_control_enforced'
                $missing.ReasonCodes | Should -Contain 'smart_app_control_enforced'
                $nullConfig.ReasonCodes | Should -Contain 'smart_app_control_enforced'
                @($disabled.ReasonCodes).Count | Should -Be 0
            }
            finally {
                Remove-Item Function:\Get-OpenPathSmartAppControlState -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Repair context plumbing" {
        It "every repairing stage passes the context it received" {
            $context = [pscustomobject]@{
                Config                 = $null
                LocalWhitelistPath     = 'C:\OpenPath\data\whitelist.txt'
                PortalModeActive       = $false
                StaleFailsafeStatePath = 'C:\OpenPath\data\stale-failsafe-state.json'
                FailureModeState       = $null
            }
            Mock Invoke-OpenPathWatchdogProtectedModeRepair { }
            Mock New-OpenPathWatchdogProtectedModeRepairPlan { [pscustomobject]@{ Actions = @('Repair'); Issues = @(); RecoveryEligibleIssues = @() } }
            Mock Get-Service { [pscustomobject]@{ Status = 'Stopped'; StartType = 'Automatic' } }
            Mock Test-DNSResolution { $false }
            Mock Test-FirewallActive { $false }
            Mock Get-OpenPathActiveIpv4AdaptersMissingLocalDns { @([pscustomobject]@{ Name = 'Ethernet' }) }
            Mock Get-OpenPathAdaptersWithBridgeFilters { @([pscustomobject]@{ Name = 'vEthernet' }) }

            $policyState = [pscustomobject]@{ ProtectedModeEligible = $true }
            Invoke-OpenPathWatchdogAcrylicServiceStage -Config $null -PolicyState $policyState -ShouldRunProtectedModeChecks $true -RepairContext $context | Out-Null
            Invoke-OpenPathWatchdogDnsResolutionStage -Config $null -PolicyState $policyState -ShouldRunProtectedModeChecks $true -ShouldRunDnsProxyChecks $true -RepairContext $context | Out-Null
            Invoke-OpenPathWatchdogFirewallStage -Config $null -PolicyState $policyState -ShouldRunProtectedModeChecks $true -RepairContext $context | Out-Null
            Invoke-OpenPathWatchdogLocalDnsStage -Config $null -PolicyState $policyState -ShouldRunProtectedModeChecks $true -RepairContext $context | Out-Null
            Invoke-OpenPathWatchdogBridgeFilterStage -Config ([pscustomobject]@{ blockBridgedAdapters = $true }) -PolicyState $policyState -ShouldRunProtectedModeChecks $true -RepairContext $context | Out-Null

            Should -Invoke Invoke-OpenPathWatchdogProtectedModeRepair -Times 5 -Exactly -ParameterFilter {
                [object]::ReferenceEquals($Context, $context)
            }
        }
    }

    Context "Cycle orchestration" {
        It "calls the stages in order and merges their results" {
            $global:stageOrder = @()
            $global:policyRepairContext = [pscustomobject]@{
                Config                 = $null
                LocalWhitelistPath     = 'C:\OpenPath\data\whitelist.txt'
                PortalModeActive       = $false
                StaleFailsafeStatePath = 'C:\OpenPath\data\stale-failsafe-state.json'
                FailureModeState       = $null
            }
            foreach ($name in @(
                    'Invoke-OpenPathWatchdogEgressFloorInvariantStage',
                    'Invoke-OpenPathWatchdogTaskHealthStage',
                    'Invoke-OpenPathWatchdogPolicyStateStage',
                    'Invoke-OpenPathWatchdogInstallStateStage',
                    'Invoke-OpenPathWatchdogAcrylicServiceStage',
                    'Invoke-OpenPathWatchdogDnsResolutionStage',
                    'Invoke-OpenPathWatchdogDnsProxyStage',
                    'Invoke-OpenPathWatchdogSinkholeStage',
                    'Invoke-OpenPathWatchdogFirewallStage',
                    'Invoke-OpenPathWatchdogLocalDnsStage',
                    'Invoke-OpenPathWatchdogBridgeFilterStage',
                    'Invoke-OpenPathWatchdogVmInternetStage',
                    'Invoke-OpenPathWatchdogSplitDnsStage',
                    'Invoke-OpenPathWatchdogEgressFloorStage',
                    'Invoke-OpenPathWatchdogResidentTaskStage',
                    'Invoke-OpenPathWatchdogIntegrityStage',
                    'Invoke-OpenPathWatchdogAppControlStage',
                    'Invoke-OpenPathWatchdogNativeHostStage',
                    'Invoke-OpenPathWatchdogSmartAppControlStage'
                )) {
                $stageName = $name
                $mockBody = {
                    $global:stageOrder += $stageName
                    if ($stageName -eq 'Invoke-OpenPathWatchdogPolicyStateStage') {
                        [pscustomobject]@{
                            Issues = @()
                            ReasonCodes = @()
                            RecoveryEligibleIssues = @()
                            Facts = @{
                                PolicyState = [pscustomobject]@{ FailOpenActive = $false }
                                FailureModeActive = $false
                                FailureModeOpenActive = $false
                                ShouldRunProtectedModeChecks = $true
                                ShouldRunDnsProxyChecks = $true
                                RepairContext = $global:policyRepairContext
                            }
                        }
                    }
                    elseif ($stageName -eq 'Invoke-OpenPathWatchdogTaskHealthStage') {
                        [pscustomobject]@{
                            Issues = @('task issue')
                            ReasonCodes = @('task_code')
                            RecoveryEligibleIssues = @('task issue')
                            Facts = @{}
                        }
                    }
                    else {
                        [pscustomobject]@{
                            Issues = @()
                            ReasonCodes = @()
                            RecoveryEligibleIssues = @()
                            Facts = @{}
                        }
                    }
                }.GetNewClosure()
                Mock $stageName $mockBody
            }
            Mock Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks { [pscustomobject]@{ Issues = @() } }
            Mock Invoke-OpenPathWatchdogFirefoxPolicySync { }

            $result = Invoke-OpenPathWatchdogChecks `
                -Config $null `
                -PortalModeActive $false `
                -CaptiveState 'Direct' `
                -OpenPathRoot 'C:\OpenPath' `
                -StaleFailsafeStatePath 'C:\OpenPath\data\stale-failsafe-state.json'

            $expected = @(
                'Invoke-OpenPathWatchdogTaskHealthStage',
                'Invoke-OpenPathWatchdogPolicyStateStage',
                'Invoke-OpenPathWatchdogInstallStateStage',
                'Invoke-OpenPathWatchdogEgressFloorInvariantStage',
                'Invoke-OpenPathWatchdogAcrylicServiceStage',
                'Invoke-OpenPathWatchdogDnsResolutionStage',
                'Invoke-OpenPathWatchdogDnsProxyStage',
                'Invoke-OpenPathWatchdogSinkholeStage',
                'Invoke-OpenPathWatchdogFirewallStage',
                'Invoke-OpenPathWatchdogLocalDnsStage',
                'Invoke-OpenPathWatchdogBridgeFilterStage',
                'Invoke-OpenPathWatchdogVmInternetStage',
                'Invoke-OpenPathWatchdogSplitDnsStage',
                'Invoke-OpenPathWatchdogEgressFloorStage',
                'Invoke-OpenPathWatchdogResidentTaskStage',
                'Invoke-OpenPathWatchdogIntegrityStage',
                'Invoke-OpenPathWatchdogAppControlStage',
                'Invoke-OpenPathWatchdogNativeHostStage',
                'Invoke-OpenPathWatchdogSmartAppControlStage'
            )
            @($global:stageOrder) | Should -Be $expected
            foreach ($repairingStage in @(
                    'Invoke-OpenPathWatchdogAcrylicServiceStage',
                    'Invoke-OpenPathWatchdogDnsResolutionStage',
                    'Invoke-OpenPathWatchdogFirewallStage',
                    'Invoke-OpenPathWatchdogLocalDnsStage',
                    'Invoke-OpenPathWatchdogBridgeFilterStage'
                )) {
                Should -Invoke $repairingStage -Times 1 -Exactly -ParameterFilter {
                    [object]::ReferenceEquals($RepairContext, $global:policyRepairContext)
                }
            }
            $result.Issues | Should -Contain 'task issue'
            $result.ReasonCodes | Should -Contain 'task_code'
            $result.PSObject.Properties.Name | Should -Be @(
                'Issues',
                'ReasonCodes',
                'RecoveryEligibleIssues',
                'StaleFailsafeActive',
                'IntegrityTampered',
                'FailOpenActive',
                'DnsFailureClass',
                'DnsProxyState',
                'DnsResolutionHealthy',
                'FailureModeActive',
                'FailureModeOpenActive'
            )
        }
    }

    Context "Entry script" {
        It "undoes an interrupted DNS engine switch before anything that needs DNS" {
            $root = Join-Path $TestDrive ('watchdog-entry-' + [guid]::NewGuid().ToString('N'))
            $internal = Join-Path $root 'lib/internal'
            $scripts = Join-Path $root 'scripts'
            $null = New-Item -ItemType Directory -Path $internal, $scripts, (Join-Path $root 'data') -Force
            $windowsRoot = Split-Path $PSScriptRoot -Parent
            Copy-Item -LiteralPath (Join-Path $windowsRoot 'scripts/Test-DNSHealth.ps1') -Destination $scripts
            Copy-Item -LiteralPath (Join-Path $windowsRoot 'lib/internal/WindowsRoot.ps1') -Destination $internal
            Set-Content -LiteralPath (Join-Path $root 'lib/ScriptBootstrap.psm1') -Encoding ASCII -Value @(
                'function Initialize-OpenPathScriptSession { param($OpenPathRoot, $DependentModules, $RequiredCommands, $ScriptName) }'
            )
            Set-Content -LiteralPath (Join-Path $internal 'Watchdog.FailCount.ps1') -Encoding ASCII -Value ''
            $trace = Join-Path $root 'trace.log'
            # The prechecks probe the network; here they end the run, as any earlier failure would.
            Set-Content -LiteralPath (Join-Path $internal 'Watchdog.Runtime.ps1') -Encoding ASCII -Value @(
                'function Write-OpenPathLog { param($Message, $Level) }'
                'function Get-OpenPathStaleFailsafeStatePath { param($OpenPathRoot) Join-Path $OpenPathRoot ''data/stale.json'' }'
                'function Get-OpenPathConfig { [pscustomobject]@{ apiUrl = ''https://api.example'' } }'
                'function Invoke-OpenPathWatchdogEgressFloorInvariantCheck { param($Config, $OpenPathRoot) }'
                'function Remove-OpenPathOrphanControlPlaneValve { param($OpenPathRoot) }'
                "function Invoke-OpenPathDnsEngineRecovery { param(`$Config) Add-Content -LiteralPath '$trace' -Value `"recovery `$(`$Config.apiUrl)`" }"
                "function Invoke-OpenPathWatchdogPrechecks { param(`$Config, `$OpenPathRoot) Add-Content -LiteralPath '$trace' -Value 'prechecks'; throw 'precheck broke' }"
            )

            $previousErrorActionPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $null = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File (Join-Path $scripts 'Test-DNSHealth.ps1') -OpenPathRoot $root 2>&1
            }
            finally {
                $ErrorActionPreference = $previousErrorActionPreference
            }

            @(Get-Content -LiteralPath $trace) | Should -Be @('recovery https://api.example', 'prechecks')
        }
    }
}

Describe "Watchdog cycle public state reconcile" {
    BeforeAll {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1")
        if (-not (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue)) {
            function global:Write-OpenPathLog { param($Message, $Level) }
        }
    }

    BeforeEach {
        foreach ($name in @('OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH', 'OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH')) {
            Remove-Item "Env:$name" -ErrorAction SilentlyContinue
        }
        $script:cycleRoot = Join-Path $TestDrive ('cycle-' + [Guid]::NewGuid().ToString('N'))
        $script:cycleData = Join-Path $script:cycleRoot 'data'
        New-Item -ItemType Directory -Path $script:cycleData -Force | Out-Null
        $script:portalPublic = Join-Path $script:cycleData 'captive-portal-public.json'
        $script:modePublic = Join-Path $script:cycleData 'dns-failure-mode-public.json'

        foreach ($name in @(
                'TaskHealth', 'PolicyState', 'InstallState', 'EgressFloorInvariant', 'AcrylicService', 'DnsResolution',
                'DnsProxy', 'Sinkhole', 'Firewall', 'LocalDns', 'BridgeFilter', 'VmInternet', 'SplitDns', 'EgressFloor',
                'ResidentTask', 'Integrity', 'AppControl', 'AppGrace', 'NativeHost', 'SmartAppControl')) {
            Mock "Invoke-OpenPathWatchdog${name}Stage" {
                [pscustomobject]@{
                    Issues = @()
                    ReasonCodes = @()
                    RecoveryEligibleIssues = @()
                    Facts = @{
                        PolicyState = [pscustomobject]@{ FailOpenActive = $false }
                        ShouldRunProtectedModeChecks = $false
                        ShouldRunDnsProxyChecks = $false
                        DnsResolutionHealthy = $true
                        RepairContext = [pscustomobject]@{}
                    }
                }
            }
        }
        Mock Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks { [pscustomobject]@{ Issues = @('cycle marker') } }
        Mock Invoke-OpenPathWatchdogFirefoxPolicySync { }
        Mock Set-OpenPathCapabilityStorageAcl { }
        Mock Test-OpenPathCapabilityStorageAcl { $true }
        Mock Write-OpenPathLog { }

        $script:openProjection = {
            param([double]$SecondsLeft)
            '{"mode":"open","expiresAt":"' + [DateTime]::UtcNow.AddSeconds($SecondsLeft).ToString('o') + '"}'
        }

        $script:runCycle = {
            Invoke-OpenPathWatchdogChecks `
                -Config $null `
                -PortalModeActive $false `
                -OpenPathRoot $script:cycleRoot `
                -StaleFailsafeStatePath (Join-Path $script:cycleData 'stale-failsafe-state.json')
        }
    }

    It "removes a projection that no longer has its original" {
        [IO.File]::WriteAllText($script:modePublic, (& $script:openProjection 590))
        [IO.File]::WriteAllText($script:portalPublic, '{"active":true,"expiresAt":"2099-01-01T00:00:00.0000000Z"}')

        $null = & $script:runCycle

        Test-Path -LiteralPath $script:modePublic | Should -BeFalse
        Test-Path -LiteralPath $script:portalPublic | Should -BeFalse
    }

    It "writes nothing when the projections are up to date" {
        [IO.File]::WriteAllText((Join-Path $script:cycleData 'dns-failure-mode.json'), '{"mode":"open"}')
        [IO.File]::WriteAllText((Join-Path $script:cycleData 'captive-portal-active.json'), '{"active":true,"expiresAt":"2099-01-01T00:00:00.0000000Z"}')
        [IO.File]::WriteAllText($script:modePublic, (& $script:openProjection 330))
        [IO.File]::WriteAllText($script:portalPublic, '{"active":true,"expiresAt":"2099-01-01T00:00:00.0000000Z"}')
        $stamp = [DateTime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        foreach ($path in @($script:modePublic, $script:portalPublic)) { [IO.File]::SetLastWriteTimeUtc($path, $stamp) }

        $null = & $script:runCycle

        foreach ($path in @($script:modePublic, $script:portalPublic)) {
            [IO.File]::GetLastWriteTimeUtc($path) | Should -Be $stamp
        }
        Should -Invoke Set-OpenPathCapabilityStorageAcl -Times 0 -Exactly
    }

    It "restores a missing student read ACE without rewriting the projection" {
        [IO.File]::WriteAllText((Join-Path $script:cycleData 'dns-failure-mode.json'), '{"mode":"open"}')
        [IO.File]::WriteAllText($script:modePublic, (& $script:openProjection 590))
        $stamp = [DateTime]::new(2020, 1, 1, 0, 0, 0, [DateTimeKind]::Utc)
        [IO.File]::SetLastWriteTimeUtc($script:modePublic, $stamp)
        Mock Test-OpenPathCapabilityStorageAcl { $false }

        $null = & $script:runCycle

        [IO.File]::GetLastWriteTimeUtc($script:modePublic) | Should -Be $stamp
        Should -Invoke Set-OpenPathCapabilityStorageAcl -Times 1 -Exactly -ParameterFilter { $Profile -eq 'StudentStateRead' }
    }

    It "renews the DNS failure projection when <Case>" -TestCases @(
        @{ Case = 'it is missing'; Text = $null; SecondsLeft = $null }
        @{ Case = 'less than half of its lifetime is left'; Text = $null; SecondsLeft = 270 }
        @{ Case = 'it has expired'; Text = $null; SecondsLeft = -60 }
        @{ Case = 'it lasts longer than a lifetime'; Text = $null; SecondsLeft = 3600 }
        @{ Case = 'it has no expiry'; Text = '{"mode":"open"}'; SecondsLeft = $null }
        @{ Case = 'its expiry is not a date'; Text = '{"mode":"open","expiresAt":"soon"}'; SecondsLeft = $null }
        @{ Case = 'it is not JSON'; Text = '{"mode":'; SecondsLeft = $null }
    ) {
        param($Case, $Text, $SecondsLeft)
        [IO.File]::WriteAllText((Join-Path $script:cycleData 'dns-failure-mode.json'), '{"mode":"open"}')
        if ($Text) { [IO.File]::WriteAllText($script:modePublic, $Text) }
        elseif ($null -ne $SecondsLeft) { [IO.File]::WriteAllText($script:modePublic, (& $script:openProjection $SecondsLeft)) }

        $null = & $script:runCycle

        $published = [IO.File]::ReadAllText($script:modePublic)
        $published | Should -MatchExactly '^\{"mode":"open","expiresAt":"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}Z"\}$'
        $expiresAt = ConvertTo-OpenPathUtcTimestamp -Value ($published | ConvertFrom-Json).expiresAt
        ($expiresAt - [DateTime]::UtcNow).TotalSeconds | Should -BeGreaterThan 540
        ($expiresAt - [DateTime]::UtcNow).TotalSeconds | Should -BeLessOrEqual 600
    }

    It "logs a reconcile failure and still returns the cycle result" {
        Mock Sync-OpenPathPublicStateProjections { throw 'disk gone' }

        $result = & $script:runCycle

        $result.Issues | Should -Contain 'cycle marker'
        Should -Invoke Sync-OpenPathPublicStateProjections -Times 1 -Exactly -ParameterFilter { $OpenPathRoot -eq $script:cycleRoot }
        Should -Invoke Write-OpenPathLog -Times 1 -Exactly -ParameterFilter { $Level -eq 'WARN' -and $Message -like '*public state*disk gone*' }
    }
}
