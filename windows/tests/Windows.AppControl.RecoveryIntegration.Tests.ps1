Import-Module (Join-Path $PSScriptRoot '..\lib\AppControl.psm1') -Force -Global
if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) } }
if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml, $ErrorAction); '<AppLockerPolicy Version="1" />' } }

Describe 'AppControl recovery integration' {
    BeforeAll {
        # AppControl.Tests reloads the module during its own execution; load
        # the public surface and its platform shims immediately before these
        # integration assertions run in a combined Pester shard.
        Import-Module (Join-Path $PSScriptRoot '..\lib\AppControl.psm1') -Force -Global -ErrorAction Stop
        if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) } }
        if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml, $ErrorAction); '<AppLockerPolicy Version="1" />' } }
    }

    It 'blocks a new public mutation while an incomplete journal is pending' {
        InModuleScope AppControl {
            $root = Join-Path $TestDrive 'openpath'
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            [ordered]@{
                installState = 'complete'
                appControlProfile = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode = 'Enforced'
                appControlCommitState = 'committed'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'data/config.json')
            $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml '<AppLockerPolicy Version="1" />' -EffectivePolicyXml '<AppLockerPolicy Version="1" />'
            Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml '<AppLockerPolicy Version="1" />' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'recovery-required' -ReasonCodes @('appcontrol_recovery_required') | Out-Null
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Set-AppLockerPolicy {}
            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Confirm:$false
            $result | Should -BeFalse
            Should -Invoke Set-AppLockerPolicy -Times 0 -Exactly
            @((Get-OpenPathAppControlPendingRecovery -OpenPathRoot $root)).Count | Should -Be 1
        }
    }

    It 'reports malformed journals as recovery-required rather than no pending work' {
        InModuleScope AppControl {
            $root = Join-Path $TestDrive 'malformed'
            $journal = Join-Path (Join-Path $root 'data') 'appcontrol-transactions/bad/state.json'
            New-Item -ItemType Directory -Path (Split-Path $journal -Parent) -Force | Out-Null
            [IO.File]::WriteAllText($journal, '{"State":"prepared"}')
            $pending = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $root)
            $pending.Count | Should -Be 1
            $pending[0].State | Should -Be 'recovery-required'
        }
    }
    It 'returns appcontrol_admin_required when not elevated' {
        InModuleScope AppControl {
            $root = Join-Path $TestDrive 'admin-required'
            Mock Test-AdminPrivileges { $false }
            $result = Reset-OpenPathAppControlPendingRecovery -OpenPathRoot $root -Confirm:$false
            $result.Cleared | Should -BeFalse
            $result.FailureCode | Should -Be 'appcontrol_admin_required'
            @($result.ArchivedTransactionIds).Count | Should -Be 0
        }
    }

    It 'returns appcontrol_transaction_busy when the machine lock is already held' {
        InModuleScope AppControl {
            $root = Join-Path $TestDrive 'busy-reset'
            Mock Test-AdminPrivileges { $true }
            $lock = Enter-OpenPathAppControlTransaction -OpenPathRoot $root
            try {
                $result = Reset-OpenPathAppControlPendingRecovery -OpenPathRoot $root -Confirm:$false
                $result.Cleared | Should -BeFalse
                $result.FailureCode | Should -Be 'appcontrol_transaction_busy'
            }
            finally {
                Exit-OpenPathAppControlTransaction -Lock $lock
            }
        }
    }

    It 'archives a stuck recovery-required journal under lock and allows Set to proceed' {
        InModuleScope AppControl {
            $root = Join-Path $TestDrive 'archive-unblocks-apply'
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            [ordered]@{
                installState = 'complete'
                appControlProfile = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode = 'Enforced'
                appControlCommitState = 'committed'
                activeAppControlProfile = 'ManagedBrowserCompatibility'
            } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $root 'data/config.json')
            $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml '<AppLockerPolicy Version="1" />' -EffectivePolicyXml '<AppLockerPolicy Version="1" />'
            Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml '<AppLockerPolicy Version="1" />' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'recovery-required' -ReasonCodes @('appcontrol_recovery_required') | Out-Null

            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-544' }
            Mock Set-AppLockerPolicy { $script:archiveUnblockApplyCalled = $true }
            $script:archiveUnblockApplyCalled = $false
            $reset = Reset-OpenPathAppControlPendingRecovery -OpenPathRoot $root -Confirm:$false
            $reset.Cleared | Should -BeTrue
            $reset.FailureCode | Should -Be ''
            @($reset.ArchivedTransactionIds) | Should -Be @([string]$transaction.TransactionId)
            @((Get-OpenPathAppControlPendingRecovery -OpenPathRoot $root)).Count | Should -Be 0

            $null = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Confirm:$false
            $script:archiveUnblockApplyCalled | Should -BeTrue
        }
    }

    It 'renders pending journals and sanitized watchdog repair diagnostics' {
        InModuleScope AppControl {
            $root = Join-Path $TestDrive 'doctor-report'
            $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml '<AppLockerPolicy Version="1" />' -EffectivePolicyXml '<AppLockerPolicy Version="1" />'
            Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml '<AppLockerPolicy Version="1" />' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'recovery-required' -ReasonCodes @('appcontrol_recovery_required') | Out-Null
            $diagnosticPath = Join-Path (Join-Path $root 'data') 'appcontrol-watchdog-repair-diagnostic.json'
            New-Item -ItemType Directory -Path (Split-Path -Parent $diagnosticPath) -Force | Out-Null
            [ordered]@{
                Substep = 'validation'
                ReasonCodes = @('appcontrol_effective_policy_absent', 'not a code!')
                RollbackAttempted = $true
                RollbackSucceeded = $false
                timestamp = '2026-01-02T03:04:05Z'
            } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $diagnosticPath -Encoding UTF8
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'GroupPolicy'; ReasonCode = '' } }
            Mock Get-OpenPathAppControlPosture {
                [pscustomobject][ordered]@{
                    Required = $true
                    BoundaryHealthy = $false
                    Healthy = $false
                    ReasonCodes = @('appcontrol_effective_policy_absent')
                    Intent = [pscustomobject][ordered]@{ Mode = 'Enforced'; Profile = 'ManagedBrowserCompatibility'; CommitState = 'committed' }
                    ObservationError = ''
                }
            }

            $report = Get-OpenPathAppControlDoctorReport -OpenPathRoot $root -Config ([pscustomobject]@{ enableNonAdminAppControl = $true })

            $report | Should -Match 'Channel: GroupPolicy'
            $report | Should -Match 'Pending recovery journals: 1'
            $report | Should -Match ([regex]::Escape("transaction=$($transaction.TransactionId) state=recovery-required"))
            $report | Should -Match 'appcontrol_recovery_required'
            $report | Should -Match 'substep=validation'
            $report | Should -Match 'appcontrol_effective_policy_absent'
            $report | Should -Match 'rollbackAttempted=True'
            $report | Should -Match 'rollbackSucceeded=False'
            $report | Should -Match '2026-01-02T03:04:05'
            $report | Should -Not -Match 'not a code'
        }
    }

}
