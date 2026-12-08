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
            'Test-OpenPathNonAdminAppControlActive',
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
    }

    Context "AppControl health arguments" {
        It "evaluates health for every configured approved browser" {
            Import-Module (Join-Path $PSScriptRoot ".." "lib" "Browser.EnforcementStatus.psm1") -Force
            InModuleScope Browser.EnforcementStatus {
                Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ ApprovedBrowsers = @(); UnmanagedBrowsers = @(); PortableBrowserRisks = @() } }
                Mock Get-OpenPathBrowserRequestReadiness { [pscustomobject]@{} }
                Mock Get-OpenPathAppLockerStatus { 'Enforced' }
                Mock Get-OpenPathFirewallStatusSummary { [pscustomobject]@{} }
                Mock Get-OpenPathNonAdminAppControlHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } } -ModuleName AppControl

                $config = [pscustomobject]@{ approvedStudentBrowsers = @('Firefox', 'Edge') }
                Get-OpenPathBrowserEnforcementStatus -Config $config | Out-Null

                Should -Invoke Get-OpenPathNonAdminAppControlHealth -ModuleName AppControl -Times 1 -ParameterFilter {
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

        It "Returns Inactive when appControlCommitState is pending" {
            InModuleScope Browser.EnforcementStatus {
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'pending'
                    installState = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Returns Inactive when installState is installing or failed" {
            InModuleScope Browser.EnforcementStatus {
                $cfgInstalling = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'installing'
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $cfgInstalling | Should -Be 'Inactive'

                $cfgFailed = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'failed'
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $cfgFailed | Should -Be 'Inactive'
            }
        }

        It "Returns Inactive when Test-OpenPathNonAdminAppControlActive returns false" {
            InModuleScope Browser.EnforcementStatus {
                Mock Test-OpenPathNonAdminAppControlActive { return $false }
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
            }
        }

        It "Returns Enforced when committed, complete, and AppControl is active" {
            InModuleScope Browser.EnforcementStatus {
                Mock Test-OpenPathNonAdminAppControlActive { return $true }
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Enforced'
            }
        }

        It "Returns AuditOnly when configured for AuditOnly" {
            InModuleScope Browser.EnforcementStatus {
                Mock Test-OpenPathNonAdminAppControlActive { return $true }
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'complete'
                    nonAdminAppControlMode = 'AuditOnly'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'AuditOnly'
            }
        }

        It "Returns Inactive when the committed active profile differs from configuration" {
            InModuleScope Browser.EnforcementStatus {
                Mock Test-OpenPathNonAdminAppControlActive { $true }
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                    appControlProfile = 'StrictApplicationAllowlist'
                    activeAppControlProfile = 'ManagedBrowserCompatibility'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
                Should -Invoke Test-OpenPathNonAdminAppControlActive -Times 0 -Exactly
            }
        }

        It "Returns Inactive when strict mode has no committed active profile identity" {
            InModuleScope Browser.EnforcementStatus {
                Mock Test-OpenPathNonAdminAppControlActive { $true }
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                    appControlProfile = 'StrictApplicationAllowlist'
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Inactive'
                Should -Invoke Test-OpenPathNonAdminAppControlActive -Times 0 -Exactly
            }
        }

        It "Forwards the configured strict profile and catalog to active AppControl validation" {
            InModuleScope Browser.EnforcementStatus {
                $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
                Mock Test-OpenPathNonAdminAppControlActive { $true }
                $cfg = [pscustomobject]@{
                    appControlCommitState = 'committed'
                    installState = 'complete'
                    nonAdminAppControlMode = 'Enforced'
                    appControlProfile = 'StrictApplicationAllowlist'
                    activeAppControlProfile = 'StrictApplicationAllowlist'
                    approvedApplicationCatalog = $catalog
                }
                Get-OpenPathAppLockerStatus -Config $cfg | Should -Be 'Enforced'
                Should -Invoke Test-OpenPathNonAdminAppControlActive -Times 1 -Exactly -ParameterFilter {
                    $Profile -eq 'StrictApplicationAllowlist' -and $ApplicationCatalog.schemaVersion -eq 1
                }
            }
        }

        It "Legacy config without appControlCommitState returns Enforced when group exists and boundary active" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-LocalGroup { [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
                Mock Test-OpenPathNonAdminAppControlActive { return $true }
                $legacyCfg = [pscustomobject]@{
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $legacyCfg | Should -Be 'Enforced'
            }
        }

        It "Legacy config without appControlCommitState returns Inactive when OpenPath-Restricted group is missing" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-LocalGroup { throw 'Group not found' }
                Mock Test-OpenPathNonAdminAppControlActive { return $true }
                $legacyCfg = [pscustomobject]@{
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $legacyCfg | Should -Be 'Inactive'
            }
        }

        It "Legacy config without appControlCommitState returns Inactive when boundary is inactive" {
            InModuleScope Browser.EnforcementStatus {
                Mock Get-LocalGroup { [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
                Mock Test-OpenPathNonAdminAppControlActive { return $false }
                $legacyCfg = [pscustomobject]@{
                    nonAdminAppControlMode = 'Enforced'
                }
                Get-OpenPathAppLockerStatus -Config $legacyCfg | Should -Be 'Inactive'
            }
        }
    }
}
