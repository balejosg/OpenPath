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
