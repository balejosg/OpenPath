Get-Module AppControl.Transaction | Remove-Module -Force -ErrorAction SilentlyContinue
Import-Module (Join-Path $PSScriptRoot '..\lib\AppControl.Transaction.psm1') -Force -Global

Describe 'AppControl transaction journal' {
    BeforeEach {
        # AppControl imports this dependency privately during the combined suite;
        # restore the public test surface before each direct transaction assertion.
        Import-Module (Join-Path $PSScriptRoot '..\lib\AppControl.Transaction.psm1') -Force -Global
    }

    It 'writes immutable snapshots and a prepared journal before apply' {
        $root = Join-Path $TestDrive 'openpath'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml '<AppLockerPolicy Version="1" />' -EffectivePolicyXml '<AppLockerPolicy Version="1" />'
        $tx.State | Should -Be 'prepared'
        Test-Path -LiteralPath $tx.BeforeLocal -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $tx.BeforeEffective -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $tx.StateFile -PathType Leaf | Should -BeTrue
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" /></AppLockerPolicy>' | Out-Null
        (Get-Content -LiteralPath $tx.Candidate -Raw) | Should -Match 'RuleCollection'
    }

    It 'marks recovery-required when rollback readback differs' {
        $root = Join-Path $TestDrive 'openpath'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        $result = Invoke-OpenPathAppControlTransactionRollback -Transaction $tx -ApplyLocalPolicy { param($xml) } -ReadLocalPolicy { 'different' }
        $result | Should -BeFalse
        (Get-OpenPathAppControlTransaction -StateFile $tx.StateFile).State | Should -Be 'recovery-required'
    }

    It 'rejects a candidate write after apply-attempted without rewinding the journal' {
        $root = Join-Path $TestDrive 'openpath'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        { Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'different' } | Should -Throw 'appcontrol_recovery_required'
        (Get-OpenPathAppControlTransaction -StateFile $tx.StateFile).State | Should -Be 'apply-attempted'
    }

    It 'reconciles an interrupted candidate only through verified before-policy readback' {
        $root = Join-Path $TestDrive 'reconcile'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        $applyCalls = [ref]0
        $readCalls = [ref]0
        $result = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $root -ApplyLocalPolicy {
            param($snapshot)
            $applyCalls.Value++
        } -ReadLocalPolicy {
            $readCalls.Value++
            if ($readCalls.Value -eq 1) { 'candidate' } else { 'before' }
        } -ComparePolicy {
            param($expected, $actual)
            $expected -eq $actual
        }
        $result.Resolved | Should -BeTrue
        $result.Pending.Count | Should -Be 0
        $applyCalls.Value | Should -Be 1
        (Get-OpenPathAppControlTransaction -StateFile $tx.StateFile).State | Should -Be 'rolled-back'
    }

    It 'leaves an interrupted journal recovery-required when local policy drift is not attributable' {
        $root = Join-Path $TestDrive 'drift'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'applied' | Out-Null
        $result = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $root -ApplyLocalPolicy { param($snapshot) } -ReadLocalPolicy { 'unrelated-policy' } -ComparePolicy {
            param($expected, $actual)
            $expected -eq $actual
        }
        $result.Resolved | Should -BeFalse
        (Get-OpenPathAppControlTransaction -StateFile $tx.StateFile).State | Should -Be 'recovery-required'
    }

    It 'keeps the newest finished journals and never prunes one recovery still needs' {
        # Classroom free/class transitions open one journal each; without pruning the
        # directory grows by about 200 KB per transition for the life of the PC.
        $root = Join-Path $TestDrive 'history'
        $metadata = @{ profile = 'ManagedBrowserCompatibility'; mode = 'Enforced'; RequireConfigCommit = $true }
        $base = [DateTime]::UtcNow.AddHours(-2)
        $finish = {
            param($Transaction, [string]$Final, [int]$Minute, [bool]$Verify)
            Write-OpenPathAppControlTransactionCandidate -Transaction $Transaction -CandidateXml 'candidate' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $Transaction -State 'apply-attempted' | Out-Null
            if ($Final -eq 'committed') {
                foreach ($step in @('applied', 'validated', 'committed')) {
                    Set-OpenPathAppControlTransactionState -Transaction $Transaction -State $step | Out-Null
                }
                if ($Verify) { Confirm-OpenPathAppControlTransactionConfigurationCommit -Transaction $Transaction | Out-Null }
            }
            elseif ($Final -ne 'apply-attempted') {
                Set-OpenPathAppControlTransactionState -Transaction $Transaction -State $Final | Out-Null
            }
            (Get-Item -LiteralPath $Transaction.StateFile).LastWriteTimeUtc = $base.AddMinutes($Minute)
        }
        $keepForRecovery = @()
        foreach ($case in @(@('recovery-required', $true), @('apply-attempted', $true), @('committed', $false))) {
            $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective' -ConfigurationMetadata $metadata
            & $finish $tx $case[0] 0 $case[1]
            $keepForRecovery += Split-Path -Path $tx.StateFile -Parent
        }
        $stateless = Join-Path (Join-Path $root 'data\appcontrol-transactions') 'no-state'
        New-Item -ItemType Directory -Path $stateless -Force | Out-Null
        $keepForRecovery += $stateless
        $finished = @()
        for ($i = 1; $i -le 13; $i++) {
            $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective' -ConfigurationMetadata $metadata
            & $finish $tx 'committed' $i $true
            $finished += Split-Path -Path $tx.StateFile -Parent
        }
        $pendingBefore = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $root).Count

        $next = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective' -ConfigurationMetadata $metadata

        @($finished | Where-Object { Test-Path -LiteralPath $_ }) | Should -Be @($finished | Select-Object -Last 10)
        @($keepForRecovery | Where-Object { -not (Test-Path -LiteralPath $_) }).Count | Should -Be 0
        Test-Path -LiteralPath $next.StateFile -PathType Leaf | Should -BeTrue
        $pendingBefore | Should -Be 4
        @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $root).Count | Should -Be ($pendingBefore + 1)
    }

    It 'returns busy without applying when the same machine lock is held' {
        $root = Join-Path $TestDrive 'openpath'
        $first = Enter-OpenPathAppControlTransaction -OpenPathRoot $root -TimeoutMilliseconds 100
        try {
            $second = Enter-OpenPathAppControlTransaction -OpenPathRoot $root -TimeoutMilliseconds 1
            $second.Acquired | Should -BeFalse
            $second.ReasonCode | Should -Be 'appcontrol_transaction_busy'
        }
        finally { Exit-OpenPathAppControlTransaction -Lock $first }
    }

    It 'records the channel in the journal and treats a journal without it as GroupPolicy' {
        $root = Join-Path $TestDrive 'channels'
        $mdm = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml '<AppLockerPolicy Version="1" />' -EffectivePolicyXml '<AppLockerPolicy Version="1" />' -Channel Mdm
        (Get-OpenPathAppControlTransaction -StateFile $mdm.StateFile).Channel | Should -Be 'Mdm'
        (Get-Content -LiteralPath $mdm.StateFile -Raw | ConvertFrom-Json).Channel | Should -Be 'Mdm'

        $legacy = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml '<AppLockerPolicy Version="1" />' -EffectivePolicyXml '<AppLockerPolicy Version="1" />'
        $state = Get-Content -LiteralPath $legacy.StateFile -Raw | ConvertFrom-Json
        $state.PSObject.Properties.Remove('Channel')
        $state | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $legacy.StateFile -Encoding UTF8
        (Get-OpenPathAppControlTransaction -StateFile $legacy.StateFile).Channel | Should -Be 'GroupPolicy'
    }

    It 'recovers a partial MDM write only when the channel allows drift recovery' {
        $root = Join-Path $TestDrive 'partial-mdm'
        $before = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled" /></AppLockerPolicy>'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml $before -EffectivePolicyXml $before -Channel Mdm
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="1" Name="new" /></RuleCollection><RuleCollection Type="Script" EnforcementMode="Enabled" /></AppLockerPolicy>' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        $partial = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="1" Name="new" /></RuleCollection></AppLockerPolicy>'
        $applied = [ref]''
        $handlers = @{
            Mdm = @{
                ApplyLocalPolicy = { param($snapshot) $applied.Value = [string]$snapshot }
                ReadLocalPolicy = { if ($applied.Value) { $applied.Value } else { $partial } }
                ComparePolicy = { param($expected, $actual) [string]$expected -eq [string]$actual }
                AllowDriftRecovery = $true
            }
        }
        $result = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $root -ApplyLocalPolicy { param($snapshot) } -ReadLocalPolicy { 'unused' } -ComparePolicy { param($expected, $actual) $false } -ChannelHandlers $handlers
        $result.Resolved | Should -BeTrue
        $applied.Value | Should -Be $before
        (Get-OpenPathAppControlTransaction -StateFile $tx.StateFile).State | Should -Be 'rolled-back'
    }

    It 'preserves appcontrol_recovery_drift_detected alongside appcontrol_recovery_required' {
        $root = Join-Path $TestDrive 'drift-reason'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'applied' | Out-Null

        $result = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $root -ApplyLocalPolicy { param($snapshot) } -ReadLocalPolicy { 'unrelated-policy' } -ComparePolicy {
            param($expected, $actual)
            $expected -eq $actual
        }

        $result.Resolved | Should -BeFalse
        $result.Pending.Count | Should -Be 1
        $result.Pending[0].ReasonCodes | Should -Contain 'appcontrol_recovery_required'
        $result.Pending[0].ReasonCodes | Should -Contain 'appcontrol_recovery_drift_detected'
        $result.Pending[0].StateFile | Should -Be $tx.StateFile
        $state = Get-Content -LiteralPath $tx.StateFile -Raw | ConvertFrom-Json
        @($state.ReasonCodes) | Should -Contain 'appcontrol_recovery_required'
        @($state.ReasonCodes) | Should -Contain 'appcontrol_recovery_drift_detected'
    }

    It 'preserves appcontrol_rollback_verification_failed alongside appcontrol_recovery_required' {
        $root = Join-Path $TestDrive 'rollback-reason'
        $tx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $tx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $tx -State 'apply-attempted' | Out-Null
        $readCalls = [ref]0

        $result = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $root -ApplyLocalPolicy { param($snapshot) } -ReadLocalPolicy {
            $readCalls.Value++
            if ($readCalls.Value -eq 1) { 'candidate' } else { 'still-wrong' }
        } -ComparePolicy {
            param($expected, $actual)
            $expected -eq $actual
        }

        $result.Resolved | Should -BeFalse
        $result.Pending.Count | Should -Be 1
        $result.Pending[0].ReasonCodes | Should -Contain 'appcontrol_recovery_required'
        $result.Pending[0].ReasonCodes | Should -Contain 'appcontrol_rollback_verification_failed'
        $result.Pending[0].StateFile | Should -Be $tx.StateFile
        $state = Get-Content -LiteralPath $tx.StateFile -Raw | ConvertFrom-Json
        @($state.ReasonCodes) | Should -Contain 'appcontrol_recovery_required'
        @($state.ReasonCodes) | Should -Contain 'appcontrol_rollback_verification_failed'
    }

    It 'archives only pending recovery journals with a sanitized audit record' {
        $root = Join-Path $TestDrive 'archive'
        $pendingTx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective'
        Write-OpenPathAppControlTransactionCandidate -Transaction $pendingTx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $pendingTx -State 'apply-attempted' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $pendingTx -State 'recovery-required' -ReasonCodes @('appcontrol_recovery_required') | Out-Null

        $committedTx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective' -ConfigurationMetadata @{ RequireConfigCommit = $false }
        Write-OpenPathAppControlTransactionCandidate -Transaction $committedTx -CandidateXml 'candidate' | Out-Null
        foreach ($step in @('apply-attempted', 'applied', 'validated', 'committed')) {
            Set-OpenPathAppControlTransactionState -Transaction $committedTx -State $step | Out-Null
        }
        $rolledBackTx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective' -ConfigurationMetadata @{ RequireConfigCommit = $false }
        Write-OpenPathAppControlTransactionCandidate -Transaction $rolledBackTx -CandidateXml 'candidate' | Out-Null
        foreach ($step in @('apply-attempted', 'rollback-attempted', 'rolled-back')) {
            Set-OpenPathAppControlTransactionState -Transaction $rolledBackTx -State $step | Out-Null
        }
        $abortedTx = New-OpenPathAppControlTransaction -OpenPathRoot $root -LocalPolicyXml 'before' -EffectivePolicyXml 'effective' -ConfigurationMetadata @{ RequireConfigCommit = $false }
        Write-OpenPathAppControlTransactionCandidate -Transaction $abortedTx -CandidateXml 'candidate' | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $abortedTx -State 'aborted' | Out-Null

        $result = Move-OpenPathAppControlPendingRecoveryToArchive -OpenPathRoot $root -TransactionIds @([string]$pendingTx.TransactionId, '../escape') -Reason 'operator-quarantine'

        $result.Archived | Should -BeTrue
        @($result.ArchivedTransactionIds) | Should -Be @([string]$pendingTx.TransactionId)
        @($result.RefusedTransactionIds) | Should -Contain '../escape'
        $result.RemainingPendingCount | Should -Be 0
        $result.ArchivePath | Should -Not -BeNullOrEmpty
        Test-Path -LiteralPath (Join-Path $result.ArchivePath ([string]$pendingTx.TransactionId)) -PathType Container | Should -BeTrue
        Test-Path -LiteralPath $pendingTx.StateFile -PathType Leaf | Should -BeFalse
        Test-Path -LiteralPath $committedTx.StateFile -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $rolledBackTx.StateFile -PathType Leaf | Should -BeTrue
        Test-Path -LiteralPath $abortedTx.StateFile -PathType Leaf | Should -BeTrue
        $auditPath = Join-Path $result.ArchivePath 'quarantine-audit.json'
        Test-Path -LiteralPath $auditPath -PathType Leaf | Should -BeTrue
        $audit = Get-Content -LiteralPath $auditPath -Raw | ConvertFrom-Json
        $audit.reason | Should -Be 'operator-quarantine'
        @($audit.archivedTransactionIds) | Should -Be @([string]$pendingTx.TransactionId)
        @($audit.entries).Count | Should -Be 1
        $audit.entries[0].TransactionId | Should -Be ([string]$pendingTx.TransactionId)
        $audit.entries[0].PriorState | Should -Be 'recovery-required'
        @($audit.entries[0].PriorReasonCodes) | Should -Contain 'appcontrol_recovery_required'
    }

    It 'serializes two processes and reports an abandoned owner' {
        $childHost = (Get-Command pwsh -ErrorAction SilentlyContinue)
        if ($null -eq $childHost) { $childHost = Get-Command powershell.exe -ErrorAction SilentlyContinue }
        if ($null -eq $childHost) {
            Set-ItResult -Skipped -Because 'No second PowerShell host is available for the process boundary test.'
            return
        }

        $root = Join-Path $TestDrive 'root-one'
        $otherRoot = Join-Path $TestDrive 'root-two'
        $childScript = Join-Path $TestDrive 'hold-transaction.ps1'
        $signalPath = Join-Path $TestDrive 'child-ready.txt'
        @'
param([string]$ModulePath, [string]$Root, [string]$SignalPath)
$ErrorActionPreference = 'Stop'
$module = Import-Module -Name $ModulePath -Force -Global -PassThru
$lock = Enter-OpenPathAppControlTransaction -OpenPathRoot $Root -TimeoutMilliseconds 5000
if (-not $lock.Acquired) { [IO.File]::WriteAllText($SignalPath, 'failed'); exit 3 }
[IO.File]::WriteAllText($SignalPath, 'ready')
Start-Sleep -Milliseconds 3000
[Environment]::FailFast('OpenPath abandoned mutex test')
'@ | Set-Content -LiteralPath $childScript -Encoding UTF8

        $child = Start-Process -FilePath $childHost.Source -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-File', $childScript,
            (Join-Path $PSScriptRoot '..\lib\AppControl.Transaction.psm1'), $root, $signalPath
        ) -PassThru
        try {
            $deadline = [DateTime]::UtcNow.AddSeconds(5)
            while (-not (Test-Path -LiteralPath $signalPath -PathType Leaf) -and [DateTime]::UtcNow -lt $deadline) {
                Start-Sleep -Milliseconds 50
            }
            (Get-Content -LiteralPath $signalPath -Raw).Trim() | Should -Be 'ready'

            $busy = Enter-OpenPathAppControlTransaction -OpenPathRoot $otherRoot -TimeoutMilliseconds 100
            $busy.Acquired | Should -BeFalse
            $busy.ReasonCode | Should -Be 'appcontrol_transaction_busy'

            # Windows can take longer than five seconds to release the mutex of a
            # failed-fast process under load; keep the assertion deterministic.
            $abandoned = Enter-OpenPathAppControlTransaction -OpenPathRoot $otherRoot -TimeoutMilliseconds 15000
            try {
                $abandoned.Acquired | Should -BeTrue
                $hostIsWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
                if ($hostIsWindows) { $abandoned.Abandoned | Should -BeTrue }
                else { $abandoned.Abandoned | Should -BeIn @($false, $true) }
            }
            finally { Exit-OpenPathAppControlTransaction -Lock $abandoned }
        }
        finally {
            if (-not $child.HasExited) { Stop-Process -Id $child.Id -Force -ErrorAction SilentlyContinue }
        }
    }
}
