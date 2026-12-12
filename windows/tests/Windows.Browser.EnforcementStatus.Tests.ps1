# OpenPath Windows browser enforcement status tests

Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Browser Module - Enforcement status" {
    It "Exports an operator-facing browser enforcement status helper" {
        $browserModulePath = Join-Path $PSScriptRoot ".." "lib" "Browser.psm1"
        $content = Get-Content $browserModulePath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            'Browser.EnforcementStatus.psm1',
            'function Get-OpenPathBrowserEnforcementStatus',
            'Browser.EnforcementStatus\Get-OpenPathBrowserEnforcementStatus',
            "'Get-OpenPathBrowserEnforcementStatus'"
        )
    }

    It "Builds status from inventory, readiness, AppControl, and firewall helpers" {
        $statusModulePath = Join-Path $PSScriptRoot ".." "lib" "Browser.EnforcementStatus.psm1"
        Test-Path $statusModulePath | Should -BeTrue
        $content = Get-Content $statusModulePath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            'function Get-OpenPathBrowserEnforcementStatus',
            'Get-OpenPathBrowserInventory',
            'Get-OpenPathBrowserRequestReadiness',
            'Get-OpenPathAppControlPosture',
            'function Get-OpenPathAppLockerStatus',
            "return 'Inactive'",
            "return 'AuditOnly'",
            "return 'Enforced'",
            'Get-FirewallStatus',
            'browserCleanupMode',
            'AppLocker',
            'ApprovedStudentBrowsers',
            'ApprovedBrowsers',
            'BlockedByAppLockerBrowsers',
            'UnmanagedBrowsers',
            'Firewall',
            'Overall'
        )
        $content | Should -Not -Match 'Test-OpenPathNonAdminAppControlActive'
    }

    Context "AppControl health arguments" {
        It "evaluates health for every configured approved browser" {
            Import-Module (Join-Path $PSScriptRoot ".." "lib" "Browser.EnforcementStatus.psm1") -Force
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ ApprovedBrowsers = @(); UnmanagedBrowsers = @(); PortableBrowserRisks = @(); Ready = $true } }
                Mock Get-OpenPathBrowserRequestReadiness { [pscustomobject]@{ Ready = $true } }
                Mock Get-OpenPathFirewallStatusSummary { [pscustomobject]@{ Active = $true } }
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }

                $config = [pscustomobject]@{ approvedStudentBrowsers = @('Firefox', 'Edge') }
                Get-OpenPathBrowserEnforcementStatus -Config $config | Out-Null

                Should -Invoke Get-OpenPathNonAdminAppControlHealth -Times 1 -Exactly -ParameterFilter {
                    (@($ApprovedBrowsers) -join ',') -eq 'Firefox,Edge'
                }
            }
        }
    }

    Context "Get-OpenPathAppLockerStatus lifecycle gating" {
        BeforeAll {
            if (-not (Get-Command Get-LocalGroup -ErrorAction SilentlyContinue)) {
                function global:Get-LocalGroup { param($Name) }
            }
            Import-Module (Join-Path $PSScriptRoot ".." "lib" "Browser.EnforcementStatus.psm1") -Force
        }

        It "runs one AppControl health observation per status" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ ApprovedBrowsers = @(); UnmanagedBrowsers = @(); PortableBrowserRisks = @(); Ready = $true } }
                Mock Get-OpenPathBrowserRequestReadiness { [pscustomobject]@{ Ready = $true } }
                Mock Get-OpenPathFirewallStatusSummary { [pscustomobject]@{ Active = $true } }
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                Mock Test-OpenPathNonAdminAppControlActive { $true }

                $cfg = [pscustomobject]@{ appControlCommitState = 'committed'; installState = 'complete'; nonAdminAppControlMode = 'Enforced' }
                Get-OpenPathBrowserEnforcementStatus -Config $cfg | Out-Null

                Should -Invoke Get-OpenPathNonAdminAppControlHealth -Times 1 -Exactly
                Should -Invoke Test-OpenPathNonAdminAppControlActive -Times 0 -Exactly
            }
        }

        It "Returns Inactive when appControlCommitState is pending" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{ appControlCommitState = 'pending'; installState = 'complete'; nonAdminAppControlMode = 'Enforced' }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Returns Inactive for a legacy config until the watchdog commits it" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{ nonAdminAppControlMode = 'Enforced'; installState = 'complete' }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Returns Inactive when installState is installing or failed" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfgInstalling = [pscustomobject]@{ appControlCommitState = 'committed'; installState = 'installing'; nonAdminAppControlMode = 'Enforced' }
                Get-OpenPathAppLockerStatus -Config $cfgInstalling | Should -Be 'Inactive'

                $cfgFailed = [pscustomobject]@{ appControlCommitState = 'committed'; installState = 'failed'; nonAdminAppControlMode = 'Enforced' }
                Get-OpenPathAppLockerStatus -Config $cfgFailed | Should -Be 'Inactive'
            }
        }

        It "Returns Inactive when the observation is not healthy" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') } }
                $cfg = [pscustomobject]@{ appControlCommitState = 'committed'; installState = 'complete'; nonAdminAppControlMode = 'Enforced' }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Returns Enforced when committed, complete, and the observation is clean" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{ appControlCommitState = 'committed'; installState = 'complete'; nonAdminAppControlMode = 'Enforced' }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Enforced'
            }
        }

        It "Returns AuditOnly when configured for AuditOnly" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{ appControlCommitState = 'committed'; installState = 'complete'; nonAdminAppControlMode = 'AuditOnly' }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'AuditOnly'
            }
        }

        It "Returns Inactive when the committed active profile differs from configuration" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{
                    appControlCommitState   = 'committed'
                    installState            = 'complete'
                    nonAdminAppControlMode  = 'Enforced'
                    appControlProfile       = 'StrictApplicationAllowlist'
                    activeAppControlProfile = 'ManagedBrowserCompatibility'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Returns Inactive when strict mode has no committed active profile identity" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{
                    appControlCommitState  = 'committed'
                    installState           = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                    appControlProfile      = 'StrictApplicationAllowlist'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Forwards the configured strict profile and catalog to the health observation" {
            InModuleScope Browser.EnforcementStatus {
                $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
                $cfg = [pscustomobject]@{
                    appControlCommitState      = 'committed'
                    installState               = 'complete'
                    nonAdminAppControlMode     = 'Enforced'
                    appControlProfile          = 'StrictApplicationAllowlist'
                    activeAppControlProfile    = 'StrictApplicationAllowlist'
                    approvedApplicationCatalog = $catalog
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Enforced'
                Should -Invoke Get-OpenPathNonAdminAppControlHealth -Times 1 -Exactly -ParameterFilter {
                    $Profile -eq 'StrictApplicationAllowlist' -and $ApplicationCatalog.schemaVersion -eq 1
                }
            }
        }

        It "does not observe AppControl when it is not required" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ ApprovedBrowsers = @(); UnmanagedBrowsers = @(); PortableBrowserRisks = @(); Ready = $true } }
                Mock Get-OpenPathBrowserRequestReadiness { [pscustomobject]@{ Ready = $true } }
                Mock Get-OpenPathFirewallStatusSummary { [pscustomobject]@{ Active = $true } }
                Mock Get-OpenPathNonAdminAppControlHealth { throw 'must not observe' }

                $status = Get-OpenPathBrowserEnforcementStatus -Config ([pscustomobject]@{ enableNonAdminAppControl = $false })

                $status.AppLocker | Should -Be 'Inactive'
                $status.TransactionState | Should -Be 'unknown'
                $status.WindowsRuntimeValid | Should -BeFalse
                @($status.AppControlReasonCodes).Count | Should -Be 0
                Should -Invoke Get-OpenPathNonAdminAppControlHealth -Times 0 -Exactly
            }
        }

        It "includes commit and profile findings in AppControlReasonCodes" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ ApprovedBrowsers = @(); UnmanagedBrowsers = @(); PortableBrowserRisks = @(); Ready = $true } }
                Mock Get-OpenPathBrowserRequestReadiness { [pscustomobject]@{ Ready = $true } }
                Mock Get-OpenPathFirewallStatusSummary { [pscustomobject]@{ Active = $true } }
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }

                $status = Get-OpenPathBrowserEnforcementStatus -Config ([pscustomobject]@{
                        appControlCommitState   = 'pending'
                        activeAppControlProfile = 'none'
                        installState            = 'complete'
                    })

                $status.AppControlReasonCodes | Should -Contain 'appcontrol_uncommitted'
                $status.AppControlReasonCodes | Should -Contain 'appcontrol_profile_mismatch'
            }
        }
    }
}
