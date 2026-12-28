Import-Module (Join-Path $PSScriptRoot '..\lib\AppControl.psm1') -Force -Global
if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) } }
if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml, $ErrorAction); '<AppLockerPolicy Version="1" />' } }
if (-not (Get-Command Test-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Test-AppLockerPolicy { param($XmlPolicy, $Packages, $User, $ErrorAction); @([pscustomobject]@{ PolicyDecision = 'Allowed' }) } }
if (-not (Get-Command Get-AppLockerFileInformation -ErrorAction SilentlyContinue)) { function global:Get-AppLockerFileInformation { param($Packages, $Path, $ErrorAction); [pscustomobject]@{ AppX = $true; Publisher = [pscustomobject]@{ PublisherName = 'CN=Runtime'; ProductName = 'Runtime'; BinaryName = '*' } } } }
if (-not (Get-Command Start-Service -ErrorAction SilentlyContinue)) { function global:Start-Service { param($Name, $ErrorAction) } }
if (-not (Get-Command Set-Service -ErrorAction SilentlyContinue)) { function global:Set-Service { param($Name, $StartupType, $ErrorAction) } }

# Inbox AppX packages differ per machine (full client, LTSC, Server), and a test that
# re-imports AppControl drops the module mocks, so hide the real inventory globally.
BeforeAll {
    function global:Get-AppxPackage { param($Name, [switch]$AllUsers) }
}

AfterAll {
    Remove-Item Function:\Get-AppxPackage -ErrorAction SilentlyContinue
}

Describe 'AppControl recovery integration' {
    BeforeAll {
        # AppControl.Tests reloads the module during its own execution; load
        # the public surface and its platform shims immediately before these
        # integration assertions run in a combined Pester shard.
        Import-Module (Join-Path $PSScriptRoot '..\lib\AppControl.psm1') -Force -Global -ErrorAction Stop
        if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) } }
        if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml, $ErrorAction); '<AppLockerPolicy Version="1" />' } }
        if (-not (Get-Command Test-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Test-AppLockerPolicy { param($XmlPolicy, $Packages, $User, $ErrorAction); @([pscustomobject]@{ PolicyDecision = 'Allowed' }) } }
        if (-not (Get-Command Get-AppLockerFileInformation -ErrorAction SilentlyContinue)) { function global:Get-AppLockerFileInformation { param($Packages, $Path, $ErrorAction); [pscustomobject]@{ AppX = $true; Publisher = [pscustomobject]@{ PublisherName = 'CN=Runtime'; ProductName = 'Runtime'; BinaryName = '*' } } } }
        if (-not (Get-Command Start-Service -ErrorAction SilentlyContinue)) { function global:Start-Service { param($Name, $ErrorAction) } }
        if (-not (Get-Command Set-Service -ErrorAction SilentlyContinue)) { function global:Set-Service { param($Name, $StartupType, $ErrorAction) } }
        # Present on every platform so the restricted-group branch of the public
        # mutation always runs and must be mocked: on a real Windows runner it would
        # otherwise create OpenPath-Restricted and enroll the machine's local users.
        if (-not (Get-Command Get-LocalGroup -ErrorAction SilentlyContinue)) { function global:Get-LocalGroup { param($Name, $ErrorAction) } }
    }

    BeforeEach {
        Mock Sync-OpenPathRestrictedGroup { $true } -ModuleName AppControl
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
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'GroupPolicy'; ReasonCode = '' } }
            Mock Write-OpenPathLog {}
            Mock Set-AppLockerPolicy {}
            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Confirm:$false
            $result | Should -BeFalse
            Should -Invoke Set-AppLockerPolicy -Times 0 -Exactly
            Should -Invoke Sync-OpenPathRestrictedGroup -Times 0 -Exactly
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
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'GroupPolicy'; ReasonCode = '' } }
            Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
            Mock Get-OpenPathInboxPackagedAppProbePackages { @() }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory {
                [pscustomobject]@{
                    ExecutableIdentities = @()
                    DiscoveryStatus = 'Complete'
                    DiscoveryErrors = @()
                }
            }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-544' }
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Start-OpenPathAppLockerFilterDriver {}
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { [pscustomobject]@{ status = 'observed' } }
            Mock Test-OpenPathNonAdminAppControlActive { $true }
            Mock Test-OpenPathAppControlMdmPolicyPresent { $false }
            Mock Write-OpenPathLog {}
            Mock Set-AppLockerPolicy { $script:archiveUnblockApplyCalled = $true }
            $script:archiveUnblockApplyCalled = $false
            $reset = Reset-OpenPathAppControlPendingRecovery -OpenPathRoot $root -Confirm:$false
            $reset.Cleared | Should -BeTrue
            $reset.FailureCode | Should -Be ''
            @($reset.ArchivedTransactionIds) | Should -Be @([string]$transaction.TransactionId)
            @((Get-OpenPathAppControlPendingRecovery -OpenPathRoot $root)).Count | Should -Be 0

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Confirm:$false
            $result | Should -BeTrue
            $script:archiveUnblockApplyCalled | Should -BeTrue
            Should -Invoke Sync-OpenPathRestrictedGroup -Times 1 -Exactly
            Should -Invoke Set-AppLockerPolicy -Times 1 -Exactly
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
