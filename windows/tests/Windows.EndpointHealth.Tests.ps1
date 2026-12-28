Describe "Endpoint health verdict" {
    BeforeAll {
        $script:leafPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointHealth.ps1"
    }

    Context "Leaf structure" {
        It "defines every OpenPath command it calls except the failure-mode and repair-plan owners" {
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:leafPath, [ref]$tokens, [ref]$parseErrors)
            @($parseErrors).Count | Should -Be 0

            $defined = @(
                $ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
                    }, $true) | ForEach-Object { $_.Name }
            )
            $called = @(
                $ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst]
                    }, $true) |
                    ForEach-Object { $_.GetCommandName() } |
                    Where-Object { $_ -and $_ -match 'OpenPath' } |
                    Sort-Object -Unique
            )

            foreach ($name in $called) {
                if ($name -in @('New-OpenPathWatchdogProtectedModeRepairPlan', 'Resolve-OpenPathDnsFailureModeEntry')) {
                    continue
                }
                $defined | Should -Contain $name -Because "the leaf must define $name"
            }
            $called | Should -Not -Contain 'Write-OpenPathLog'
        }
    }

    Context "Resolve-OpenPathEndpointHealthStatus Advance mode" {
        $advanceCases = @(
            @{ Name = 'healthy resets a stale count'; Issues = @(); ReasonCodes = @(); Recovery = @(); Mode = ''; Tampered = $false; Portal = $false; FailIn = 2; Status = 'HEALTHY'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'an issue degrades and resets without recovery eligibility'; Issues = @('issue'); ReasonCodes = @(); Recovery = @(); Mode = ''; Tampered = $false; Portal = $false; FailIn = 2; Status = 'DEGRADED'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'a reason code alone degrades'; Issues = @(); ReasonCodes = @('code'); Recovery = @(); Mode = ''; Tampered = $false; Portal = $false; FailIn = 0; Status = 'DEGRADED'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'a recovery-eligible issue increments'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = ''; Tampered = $false; Portal = $false; FailIn = 0; Status = 'DEGRADED'; Action = 'increment'; FailOut = 1 }
            @{ Name = 'the third consecutive failure is critical'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = ''; Tampered = $false; Portal = $false; FailIn = 2; Status = 'CRITICAL'; Action = 'increment'; FailOut = 3 }
            @{ Name = 'portal mode resets instead of incrementing'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = ''; Tampered = $false; Portal = $true; FailIn = 2; Status = 'DEGRADED'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'stale fail-safe wins over degraded'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = 'STALE_FAILSAFE'; Tampered = $false; Portal = $false; FailIn = 2; Status = 'STALE_FAILSAFE'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'protected mode wins over degraded'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = 'PROTECTED'; Tampered = $false; Portal = $false; FailIn = 2; Status = 'PROTECTED'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'tampering wins over protected mode'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = 'PROTECTED'; Tampered = $true; Portal = $false; FailIn = 2; Status = 'TAMPERED'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'fail-open wins over tampering'; Issues = @('issue'); ReasonCodes = @(); Recovery = @('issue'); Mode = 'FAIL_OPEN'; Tampered = $true; Portal = $false; FailIn = 2; Status = 'FAIL_OPEN'; Action = 'reset'; FailOut = 0 }
            @{ Name = 'tampering alone is not healthy'; Issues = @(); ReasonCodes = @(); Recovery = @(); Mode = ''; Tampered = $true; Portal = $false; FailIn = 0; Status = 'TAMPERED'; Action = 'reset'; FailOut = 0 }
        )

        It "resolves <Name>" -TestCases $advanceCases {
            param($Name, $Issues, $ReasonCodes, $Recovery, $Mode, $Tampered, $Portal, $FailIn, $Status, $Action, $FailOut)

            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -Issues $Issues `
                -ReasonCodes $ReasonCodes `
                -RecoveryEligibleIssues $Recovery `
                -ModeReportedStatus $Mode `
                -IntegrityTampered:$Tampered `
                -PortalModeActive:$Portal `
                -CurrentFailCount $FailIn `
                -FailCountMode 'Advance'

            $resolved.Status | Should -Be $Status
            $resolved.FailCountAction | Should -Be $Action
            $resolved.FailCount | Should -Be $FailOut
        }
    }

    Context "Resolve-OpenPathEndpointHealthStatus Observe mode" {
        It "is critical at the stored threshold without writing" {
            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -RecoveryEligibleIssues @('issue') `
                -CurrentFailCount 3 `
                -FailCountMode 'Observe'

            $resolved.Status | Should -Be 'CRITICAL'
            $resolved.FailCountAction | Should -Be 'none'
            $resolved.FailCount | Should -Be 3
        }

        It "is degraded below the stored threshold" {
            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -RecoveryEligibleIssues @('issue') `
                -CurrentFailCount 2 `
                -FailCountMode 'Observe'

            $resolved.Status | Should -Be 'DEGRADED'
            $resolved.FailCountAction | Should -Be 'none'
            $resolved.FailCount | Should -Be 2
        }
    }

    Context "Informational reason codes" {
        It "is healthy when only an informational reason code is present" {
            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -ReasonCodes @('appcontrol_running_apps_not_closed') `
                -InformationalReasonCodes @('appcontrol_running_apps_not_closed') `
                -CurrentFailCount 0 `
                -FailCountMode 'Advance'

            $resolved.Status | Should -Be 'HEALTHY'
            $resolved.FailCountAction | Should -Be 'reset'
            $resolved.FailCount | Should -Be 0
        }

        It "degrades when another reason code accompanies an informational one" {
            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -ReasonCodes @('appcontrol_running_apps_not_closed', 'watchdog_task_missing') `
                -InformationalReasonCodes @('appcontrol_running_apps_not_closed') `
                -CurrentFailCount 0 `
                -FailCountMode 'Advance'

            $resolved.Status | Should -Be 'DEGRADED'
        }

        It "degrades when an issue accompanies an informational reason code" {
            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -ReasonCodes @('appcontrol_running_apps_not_closed') `
                -InformationalReasonCodes @('appcontrol_running_apps_not_closed') `
                -CurrentFailCount 0 `
                -FailCountMode 'Advance'

            $resolved.Status | Should -Be 'DEGRADED'
        }

        It "treats the same code as blocking when no informational list is passed" {
            . $script:leafPath
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -ReasonCodes @('appcontrol_running_apps_not_closed') `
                -CurrentFailCount 0 `
                -FailCountMode 'Advance'

            $resolved.Status | Should -Be 'DEGRADED'
        }
    }

    Context "Complete-OpenPathEndpointHealthStatus" {
        BeforeAll {
            $script:policyStatePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointPolicyState.ps1"
        }

        BeforeEach {
            . $script:leafPath
            . $script:policyStatePath
        }

        It "reports watchdog_ok when there are no issues" {
            $resolved = Resolve-OpenPathEndpointHealthStatus -CurrentFailCount 0 -FailCountMode 'Advance'
            $completed = Complete-OpenPathEndpointHealthStatus -Resolved $resolved -Issues @() -ReasonCodes @()

            $completed.Actions | Should -Be 'watchdog_ok'
            $completed.Status | Should -Be 'HEALTHY'
            $completed.WatchdogFailCount | Should -Be 0
            $completed.ResetFailCount | Should -BeFalse
        }

        It "sorts and deduplicates the issue actions" {
            $resolved = Resolve-OpenPathEndpointHealthStatus -Issues @('b', 'a') -CurrentFailCount 0 -FailCountMode 'Advance'
            $completed = Complete-OpenPathEndpointHealthStatus -Resolved $resolved -Issues @('b', 'a', 'a') -ReasonCodes @()

            $completed.Actions | Should -Be 'a; b'
        }

        It "uses <Suffix> alone on watchdog_ok" -TestCases @(
            @{ Suffix = 'stale_failsafe_active'; Parameter = 'StaleFailsafeActive' }
            @{ Suffix = 'integrity_tampered'; Parameter = 'IntegrityTampered' }
            @{ Suffix = 'fail_open_active'; Parameter = 'FailOpenActive' }
            @{ Suffix = 'control_plane_valve_active'; Parameter = 'FailureModeActive' }
        ) {
            param($Suffix, $Parameter)

            $resolved = Resolve-OpenPathEndpointHealthStatus -CurrentFailCount 0 -FailCountMode 'Advance'
            $parameters = @{
                Resolved = $resolved
                Issues = @()
                ReasonCodes = @()
                StaleFailsafeActive = $false
                IntegrityTampered = $false
                FailOpenActive = $false
                FailureModeActive = $false
                FailureModeOpenActive = $false
                DnsFailureClass = ''
                PortalModeActive = $false
                CheckpointAttempted = $false
                CheckpointRecovered = $false
            }
            $parameters[$Parameter] = $true

            $completed = Complete-OpenPathEndpointHealthStatus @parameters
            $completed.Actions | Should -Be $Suffix
        }

        It "appends each suffix after the existing actions" -TestCases @(
            @{ Suffix = 'stale_failsafe_active'; Parameter = 'StaleFailsafeActive' }
            @{ Suffix = 'integrity_tampered'; Parameter = 'IntegrityTampered' }
            @{ Suffix = 'fail_open_active'; Parameter = 'FailOpenActive' }
            @{ Suffix = 'control_plane_valve_active'; Parameter = 'FailureModeActive' }
        ) {
            param($Suffix, $Parameter)

            $resolved = Resolve-OpenPathEndpointHealthStatus -Issues @('issue') -CurrentFailCount 0 -FailCountMode 'Advance'
            $parameters = @{
                Resolved = $resolved
                Issues = @('issue')
                ReasonCodes = @()
                StaleFailsafeActive = $false
                IntegrityTampered = $false
                FailOpenActive = $false
                FailureModeActive = $false
                FailureModeOpenActive = $false
                DnsFailureClass = ''
                PortalModeActive = $false
                CheckpointAttempted = $false
                CheckpointRecovered = $false
            }
            $parameters[$Parameter] = $true

            $completed = Complete-OpenPathEndpointHealthStatus @parameters
            $completed.Actions | Should -Be "issue; $Suffix"
        }

        It "adds fail-open activation reason codes once" {
            $resolved = Resolve-OpenPathEndpointHealthStatus -CurrentFailCount 0 -FailCountMode 'Advance'
            $completed = Complete-OpenPathEndpointHealthStatus `
                -Resolved $resolved `
                -Issues @() `
                -ReasonCodes @('fail_open_activated', 'dns_proxy_unresponsive') `
                -FailureModeOpenActive $true `
                -DnsFailureClass 'dns_proxy_unresponsive'

            $completed.ReasonCodes | Should -Contain 'fail_open_activated'
            @($completed.ReasonCodes | Where-Object { $_ -eq 'fail_open_activated' }).Count | Should -Be 1
            @($completed.ReasonCodes | Where-Object { $_ -eq 'dns_proxy_unresponsive' }).Count | Should -Be 1
            $completed.Actions | Should -Be 'fail_open_activated'
        }

        It "adds protected-mode valve reason codes once" {
            $resolved = Resolve-OpenPathEndpointHealthStatus -CurrentFailCount 0 -FailCountMode 'Advance'
            $completed = Complete-OpenPathEndpointHealthStatus `
                -Resolved $resolved `
                -Issues @() `
                -ReasonCodes @('control_plane_valve_active', 'dns_proxy_unresponsive') `
                -FailureModeActive $true `
                -DnsFailureClass 'dns_proxy_unresponsive'

            $completed.ReasonCodes | Should -Contain 'control_plane_valve_active'
            @($completed.ReasonCodes | Where-Object { $_ -eq 'control_plane_valve_active' }).Count | Should -Be 1
            @($completed.ReasonCodes | Where-Object { $_ -eq 'dns_proxy_unresponsive' }).Count | Should -Be 1
            $completed.Actions | Should -Be 'control_plane_valve_active'
        }

        It "ends a recovered checkpoint cycle degraded with a reset count" {
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -RecoveryEligibleIssues @('issue') `
                -CurrentFailCount 2 `
                -FailCountMode 'Advance' `
                -CheckpointRollbackEnabled $true
            $resolved.Status | Should -Be 'CRITICAL'

            $completed = Complete-OpenPathEndpointHealthStatus `
                -Resolved $resolved `
                -Issues @('issue') `
                -ReasonCodes @() `
                -CheckpointAttempted $true `
                -CheckpointRecovered $true

            $completed.Status | Should -Be 'DEGRADED'
            $completed.WatchdogFailCount | Should -Be 0
            $completed.ResetFailCount | Should -BeTrue
            $completed.Actions | Should -Match 'Checkpoint rollback restored DNS state'
        }

        It "keeps a failed checkpoint cycle critical" {
            $resolved = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -RecoveryEligibleIssues @('issue') `
                -CurrentFailCount 2 `
                -FailCountMode 'Advance' `
                -CheckpointRollbackEnabled $true

            $completed = Complete-OpenPathEndpointHealthStatus `
                -Resolved $resolved `
                -Issues @('issue') `
                -ReasonCodes @() `
                -CheckpointAttempted $true `
                -CheckpointRecovered $false

            $completed.Status | Should -Be 'CRITICAL'
            $completed.ResetFailCount | Should -BeFalse
            $completed.Actions | Should -Match 'Checkpoint rollback failed'
        }
    }

    Context "CLI findings" {
        BeforeAll {
            $script:reconcilerPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "EndpointStateReconciler.ps1"
        }

        BeforeEach {
            . $script:leafPath
            . $script:reconcilerPath
        }

        It "returns three empty lists when every fact is healthy" {
            $findings = Get-OpenPathEndpointHealthFindings -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true })

            @($findings.Issues).Count | Should -Be 0
            @($findings.ReasonCodes).Count | Should -Be 0
            @($findings.RecoveryEligibleIssues).Count | Should -Be 0
        }

        It "reports inactive firewall rules as a recovery-eligible issue" {
            $findings = Get-OpenPathEndpointHealthFindings -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) -FirewallActive $false

            $findings.Issues | Should -Contain 'Firewall rules not active'
            $findings.RecoveryEligibleIssues | Should -Contain 'Firewall rules not active'
        }

        It "does not report protected-mode issues when the policy is not eligible" {
            $findings = Get-OpenPathEndpointHealthFindings -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $false }) -FirewallActive $false -AcrylicServiceRunning $false

            @($findings.Issues).Count | Should -Be 0
            @($findings.RecoveryEligibleIssues).Count | Should -Be 0
        }

        It "passes watchdog, AppControl and configuration reason codes through without duplicates" {
            $findings = Get-OpenPathEndpointHealthFindings `
                -PolicyState ([pscustomobject]@{ ProtectedModeEligible = $true }) `
                -WatchdogTaskReasonCodes @('watchdog_task_missing', 'shared_code') `
                -AppControlHealth ([pscustomobject]@{ ReasonCodes = @('appcontrol_profile_mismatch', 'shared_code') }) `
                -ConfigurationReasonCodes @('configuration_unavailable', 'shared_code')

            @($findings.ReasonCodes) | Should -Be @('watchdog_task_missing', 'shared_code', 'appcontrol_profile_mismatch', 'configuration_unavailable')
        }
    }

    Context "Watchdog outcome writes the fail count" {
        BeforeAll {
            $script:runtimePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.Runtime.ps1"
        }

        It "stores one, two and three consecutive failures and promotes the third" {
            . $script:runtimePath
            . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "Watchdog.FailCount.ps1")
            function global:Restore-CheckpointFromWatchdog { param($Config, $OpenPathRoot) return $false }
            function global:Write-OpenPathLog { param($Message, $Level) }

            $failCountPath = Join-Path $TestDrive ('fail-count-' + [guid]::NewGuid().ToString('N') + '.txt')
            $config = [pscustomobject]@{ enableCheckpointRollback = $false }
            $statuses = @()
            try {
                1..3 | ForEach-Object {
                    $outcome = Get-OpenPathWatchdogOutcome `
                        -Config $config `
                        -Issues @('DNS proxy failure: dns_proxy_down') `
                        -ReasonCodes @() `
                        -RecoveryEligibleIssues @('DNS proxy failure: dns_proxy_down') `
                        -StaleFailsafeActive $false `
                        -IntegrityTampered $false `
                        -FailOpenActive $false `
                        -PortalModeActive $false `
                        -DnsFailureClass '' `
                        -FailureModeActive $false `
                        -WatchdogFailCountPath $failCountPath `
                        -OpenPathRoot $TestDrive
                    $statuses += $outcome.Status
                }

                (Get-Content -LiteralPath $failCountPath -Raw).Trim() | Should -Be '3'
                $statuses[0] | Should -Be 'DEGRADED'
                $statuses[1] | Should -Be 'DEGRADED'
                $statuses[2] | Should -Be 'CRITICAL'
            }
            finally {
                Remove-Item Function:\Restore-CheckpointFromWatchdog, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Checkpoint rollback due" {
        It "is due only for a critical status when rollback is enabled" {
            . $script:leafPath

            $enabled = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -RecoveryEligibleIssues @('issue') `
                -CurrentFailCount 2 `
                -FailCountMode 'Advance' `
                -CheckpointRollbackEnabled $true
            $enabled.Status | Should -Be 'CRITICAL'
            $enabled.CheckpointRollbackDue | Should -BeTrue

            $disabled = Resolve-OpenPathEndpointHealthStatus `
                -Issues @('issue') `
                -RecoveryEligibleIssues @('issue') `
                -CurrentFailCount 2 `
                -FailCountMode 'Advance' `
                -CheckpointRollbackEnabled $false
            $disabled.Status | Should -Be 'CRITICAL'
            $disabled.CheckpointRollbackDue | Should -BeFalse

            $healthy = Resolve-OpenPathEndpointHealthStatus `
                -CurrentFailCount 0 `
                -FailCountMode 'Advance' `
                -CheckpointRollbackEnabled $true
            $healthy.Status | Should -Be 'HEALTHY'
            $healthy.CheckpointRollbackDue | Should -BeFalse
        }
    }
}
