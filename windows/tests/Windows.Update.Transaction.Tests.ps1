#Requires -Modules Pester

# The self-update decides what to do only after taking the agent update lock.
# These tests drive the pure decision function; disk and network stay in the
# caller.

BeforeAll {
    $modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
    Import-Module (Join-Path $modulePath "Common.psm1") -Force -Global -ErrorAction Stop
}

Describe "Resolve-OpenPathAgentUpdatePostLockDecision" {
    BeforeAll {
        function New-DecisionConfig {
            param([string]$Version = '9.9.8', [string]$Build = 'build-old')
            [PSCustomObject]@{ version = $Version; agentBuild = $Build }
        }

        function New-DecisionArgs {
            param(
                [AllowNull()][object]$PostLockConfig = (New-DecisionConfig),
                [AllowNull()][object]$PostLockJournal = $null,
                [bool]$PreLockJournalHadCommitEvidence = $false,
                [bool]$InstallPublishedBuild = $false,
                [bool]$PreLockRepairRequired = $false,
                [AllowNull()][object]$PostLockRecoveryState = $null,
                [AllowNull()][object]$FailureRecord = $null,
                [DateTimeOffset]$Now = [DateTimeOffset]::Parse('2026-12-11T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture)
            )
            @{
                PostLockConfig                  = $PostLockConfig
                PostLockJournal                 = $PostLockJournal
                PreLockJournalHadCommitEvidence = $PreLockJournalHadCommitEvidence
                TargetVersion                   = '9.9.9'
                TargetBuild                     = 'build-new'
                InstallPublishedBuild           = $InstallPublishedBuild
                PreLockRepairRequired            = $PreLockRepairRequired
                PostLockRecoveryState           = $PostLockRecoveryState
                FailureRecord                   = $FailureRecord
                Now                             = $Now
            }
        }
    }

    It "reports up-to-date when the post-lock config already has the target build" {
        $parameters = New-DecisionArgs -PostLockConfig (New-DecisionConfig -Version '9.9.9' -Build 'build-new')
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'up-to-date'
        $decision.CurrentVersion | Should -Be '9.9.9'
        $decision.CurrentBuild | Should -Be 'build-new'
        $decision.Message | Should -Match 'already up to date after acquiring the update lock'
    }

    It "accepts an empty target build from a version-only manifest" {
        $parameters = New-DecisionArgs -PostLockConfig (New-DecisionConfig -Version '9.9.9' -Build '')
        $parameters.TargetBuild = ''
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'up-to-date'
        $decision.CurrentVersion | Should -Be '9.9.9'
    }

    It "installs when the post-lock config is older" {
        $parameters = New-DecisionArgs
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'install'
        $decision.Message | Should -Be ''
    }

    It "leaves a commit that appeared after the previous read to its owner" {
        $journal = [PSCustomObject]@{ phase = 'committed'; targetVersion = '9.9.9'; targetBuild = 'build-new' }
        $parameters = New-DecisionArgs -PostLockJournal $journal -PreLockJournalHadCommitEvidence $false
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'leave-to-committer'
        $decision.Message | Should -Match 'Another self-update already committed 9.9.9 build build-new'
    }

    It "still installs a commit that was already known before the lock when the published build must be installed" {
        $journal = [PSCustomObject]@{ phase = 'committed'; targetVersion = '9.9.9'; targetBuild = 'build-new' }
        $parameters = New-DecisionArgs -PostLockJournal $journal -PreLockJournalHadCommitEvidence $true -InstallPublishedBuild $true
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'install'
    }

    It "reports up-to-date when a blocked repair was completed while waiting" {
        $parameters = New-DecisionArgs -PostLockConfig (New-DecisionConfig -Version '9.9.9' -Build 'build-new') -PreLockRepairRequired $true -PostLockRecoveryState $null
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'up-to-date'
        $decision.RepairRequired | Should -BeFalse
        $decision.TransitionMessage | Should -Match 'The blocked update recovery was repaired'
    }

    It "waits when a blocked repair appeared after the lock and is outside its bound" {
        $now = [DateTimeOffset]::Parse('2026-12-11T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture)
        $state = [PSCustomObject]@{
            state          = 'blocked'
            repairAttempts = 0
            lastRepairAt   = $now.AddMinutes(-1).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }
        $parameters = New-DecisionArgs -PostLockRecoveryState $state -PreLockRepairRequired $false -Now $now
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'repair-wait'
        $decision.RepairRequired | Should -BeTrue
        $decision.Message | Should -Match 'waiting for its next bound \(10 minutes\)'
    }

    It "decides with the previous values when the post-lock config is unreadable" {
        # The caller passes the pre-lock config as the fallback.
        $previousConfig = New-DecisionConfig -Version '9.9.8' -Build 'build-old'
        $parameters = New-DecisionArgs -PostLockConfig $previousConfig
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'install'
        $decision.CurrentVersion | Should -Be '9.9.8'
        $decision.CurrentBuild | Should -Be 'build-old'
    }

    It "respects a build failure recorded while waiting for the lock (C9)" {
        $now = [DateTimeOffset]::Parse('2026-12-11T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture)
        $record = [PSCustomObject]@{
            version  = '9.9.9'
            build    = 'build-new'
            failedAt = $now.AddMinutes(-5).ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }
        $parameters = New-DecisionArgs -FailureRecord $record -Now $now
        $decision = Resolve-OpenPathAgentUpdatePostLockDecision @parameters

        $decision.Action | Should -Be 'up-to-date'
        $decision.Message | Should -Match 'Skipping previously failed agent update: 9.9.9 build build-new'
    }
}
