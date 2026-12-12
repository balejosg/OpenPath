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

Describe "AgentUpdate.Transaction core" {
    BeforeAll {
        $script:LeafPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "AgentUpdate.Transaction.ps1"
        . $script:LeafPath
    }

    It "loads without any OpenPath module" {
        $root = Join-Path $TestDrive 'core-child'
        $script = "& { . '$($script:LeafPath -replace "'", "''")'; Get-OpenPathAgentUpdateJournalPath -OpenPathRoot '$($root -replace "'", "''")' }"
        $result = & pwsh -NoProfile -Command $script | Select-Object -Last 1
        $result | Should -Be (Join-Path (Join-Path $root 'data') 'agent-update/update-journal.json')
    }

    It "calls no OpenPath function it does not define" {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:LeafPath, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty
        $defined = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) | ForEach-Object { $_.Name })
        $called = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        $undefined = @($called | Where-Object { $_ -match '-OpenPath' -and $defined -notcontains $_ } | Sort-Object -Unique)
        $undefined | Should -BeNullOrEmpty
    }

    It "has no dot-source, Import-Module, top-level exit or mutex constructor" {
        $tokens = $null; $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:LeafPath, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty
        $commands = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        $commands | Should -Not -Contain '.'
        $commands | Should -Not -Contain 'Import-Module'
        @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.ExitStatementAst] }, $true)).Count | Should -Be 0
        $text = Get-Content -LiteralPath $script:LeafPath -Raw
        $text | Should -Not -Match 'Mutex\]::new\(|New-Object\s+System\.Threading\.Mutex'
    }

    It "returns the documented paths" {
        $root = Join-Path $TestDrive 'core-root'
        Get-OpenPathAgentUpdateRoot -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update')
        Get-OpenPathAgentUpdateJournalPath -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update\update-journal.json')
        Get-OpenPathAgentUpdateSupersededJournalPath -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update\superseded-update-journal.json')
        Get-OpenPathAgentUpdateFailureRecordPath -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update\failed-update.json')
        Get-OpenPathAgentUpdateRecoveryReportPath -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update\recovery-report.json')
        Get-OpenPathAgentUpdateRecoveryStatePath -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update\recovery-state.json')
        Get-OpenPathAgentUpdateJournalIntentPath -BackupRoot (Join-Path $root 'data\agent-update\backups\run-1') | Should -Be (Join-Path $root 'data\agent-update\backups\run-1\journal-intent.json')
        Get-OpenPathAgentUpdateBackupsRoot -OpenPathRoot $root | Should -Be (Join-Path $root 'data\agent-update\backups')
        Get-OpenPathAgentUpdateCommittedMarkerPath -BackupRoot (Join-Path $root 'data\agent-update\backups\run-1') | Should -Be (Join-Path $root 'data\agent-update\backups\run-1\committed.marker')
    }

    It "writes JSON as UTF-8 without BOM and leaves no temporary sibling" {
        $path = Join-Path $TestDrive 'core/write.json'
        Write-OpenPathAgentUpdateJsonFile -Path $path -Object ([pscustomobject]@{ a = 1 })
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $bytes[0] | Should -Not -Be 0xEF
        [System.Text.Encoding]::UTF8.GetString($bytes) | ConvertFrom-Json | Select-Object -ExpandProperty a | Should -Be 1
        @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -Filter '*.tmp').Count | Should -Be 0
        @(Get-ChildItem -LiteralPath (Split-Path $path -Parent) -Filter '*.bak').Count | Should -Be 0
    }

    It "copies zero-byte and large files exactly" {
        $zero = Join-Path $TestDrive 'core/zero.bin'
        $large = Join-Path $TestDrive 'core/large.bin'
        New-Item -ItemType Directory -Path (Split-Path $zero -Parent) -Force | Out-Null
        [System.IO.File]::WriteAllBytes($zero, [byte[]]@())
        [System.IO.File]::WriteAllBytes($large, (New-Object byte[] 3145728))
        $zeroCopy = Join-Path $TestDrive 'core/zero.copy'
        $null = Copy-OpenPathAgentUpdateFileDurable -SourcePath $zero -DestinationPath $zeroCopy
        (Get-Item -LiteralPath $zeroCopy).Length | Should -Be 0
        $largeCopy = Join-Path $TestDrive 'core/large.copy'
        $null = Copy-OpenPathAgentUpdateFileDurable -SourcePath $large -DestinationPath $largeCopy
        Get-OpenPathAgentUpdateFileHash -Path $largeCopy | Should -Be (Get-OpenPathAgentUpdateFileHash -Path $large)
    }

    It "replaces an existing destination and creates a missing one" {
        $existing = Join-Path $TestDrive 'core/existing.txt'
        $new = Join-Path $TestDrive 'core/new.txt'
        Set-Content -LiteralPath $existing -Value 'old' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $TestDrive 'core/temp-existing') -Value 'replaced' -Encoding ASCII
        Move-OpenPathAgentUpdateFileIntoPlace -TempPath (Join-Path $TestDrive 'core/temp-existing') -DestinationPath $existing
        (Get-Content -LiteralPath $existing -Raw).Trim() | Should -Be 'replaced'
        Set-Content -LiteralPath (Join-Path $TestDrive 'core/temp-new') -Value 'created' -Encoding ASCII
        Move-OpenPathAgentUpdateFileIntoPlace -TempPath (Join-Path $TestDrive 'core/temp-new') -DestinationPath $new
        (Get-Content -LiteralPath $new -Raw).Trim() | Should -Be 'created'
    }

    It "reads the journal table without throwing" {
        $path = Join-Path $TestDrive 'core/journal.json'
        New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
        $cases = @(
            @{ Name = 'missing'; Write = $null; Present = $false; Readable = $false; Schema = $false; Reason = '' }
            @{ Name = 'zero'; Bytes = [byte[]]@(); Present = $true; Readable = $false; Schema = $false; Reason = 'self_update_recovery_journal_unreadable' }
            @{ Name = 'zeros'; Bytes = (New-Object byte[] 47241); Present = $true; Readable = $false; Schema = $false; Reason = 'self_update_recovery_journal_unreadable' }
            @{ Name = 'cut'; Text = '{"schemaVersion":2,"phase":"replacing","files":[]}' | ForEach-Object { $_.Substring(0, [Math]::Floor($_.Length / 2)) }; Present = $true; Readable = $false; Schema = $false; Reason = 'self_update_recovery_journal_unreadable' }
            @{ Name = 'valid'; Text = '{"schemaVersion":2,"phase":"replacing","files":[]}'; Present = $true; Readable = $true; Schema = $true; Reason = '' }
            @{ Name = 'schema-string'; Text = '{"schemaVersion":"2","phase":"committed","files":[]}'; Present = $true; Readable = $true; Schema = $true; Reason = '' }
            @{ Name = 'schema-1'; Text = '{"schemaVersion":1,"phase":"committed","files":[]}'; Present = $true; Readable = $true; Schema = $false; Reason = 'self_update_recovery_journal_schema_unsupported' }
            @{ Name = 'no-schema'; Text = '{"phase":"committed","files":[]}'; Present = $true; Readable = $true; Schema = $false; Reason = 'self_update_recovery_journal_schema_unsupported' }
        )
        foreach ($case in $cases) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            if ($case.ContainsKey('Bytes')) { [System.IO.File]::WriteAllBytes($path, [byte[]]$case.Bytes) }
            elseif ($case.ContainsKey('Text')) { Set-Content -LiteralPath $path -Value $case.Text -Encoding UTF8 }
            $read = Read-OpenPathAgentUpdateJournal -Path $path
            $read.Present | Should -Be $case.Present -Because $case.Name
            $read.Readable | Should -Be $case.Readable -Because $case.Name
            $read.SchemaSupported | Should -Be $case.Schema -Because $case.Name
            $read.ReasonCode | Should -Be $case.Reason -Because $case.Name
            if ($read.Readable) { $read.Journal | Should -Not -BeNullOrEmpty }
        }
    }
}

Describe "AgentUpdate.Transaction rollback and recovery state" {
    BeforeAll {
        $script:LeafPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "AgentUpdate.Transaction.ps1"
        . $script:LeafPath
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('tx-root-' + [guid]::NewGuid().ToString('N'))
        $script:UpdateRoot = Join-Path $script:Root 'data/agent-update'
        $script:BackupRoot = Join-Path $script:UpdateRoot 'backups/run-1'
        New-Item -ItemType Directory -Path (Join-Path $script:BackupRoot 'lib') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'lib') -Force | Out-Null
        $script:Target = Join-Path $script:Root 'lib/a.txt'
        Set-Content -LiteralPath $script:Target -Value 'new' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $script:BackupRoot 'lib/a.txt') -Value 'old' -Encoding ASCII
        $script:OldHash = (Get-FileHash -LiteralPath (Join-Path $script:BackupRoot 'lib/a.txt') -Algorithm SHA256).Hash
    }

    It "restores a changed file and completes" {
        $journal = [PSCustomObject]@{
            backupRoot = $script:BackupRoot
            files      = @([PSCustomObject]@{ relativePath = 'lib/a.txt'; existedBefore = $true; previousSha256 = $script:OldHash; sha256 = 'x' })
        }
        $result = Restore-OpenPathAgentUpdateJournalBackups -OpenPathRoot $script:Root -Journal $journal
        $result.Complete | Should -BeTrue
        (Get-Content -LiteralPath $script:Target -Raw).Trim() | Should -Be 'old'
    }

    It "reports a missing backup and keeps rollback incomplete" {
        Remove-Item -LiteralPath (Join-Path $script:BackupRoot 'lib/a.txt') -Force
        $journal = [PSCustomObject]@{
            backupRoot = $script:BackupRoot
            files      = @([PSCustomObject]@{ relativePath = 'lib/a.txt'; existedBefore = $true; previousSha256 = $script:OldHash; sha256 = 'x' })
        }
        $result = Restore-OpenPathAgentUpdateJournalBackups -OpenPathRoot $script:Root -Journal $journal
        $result.Complete | Should -BeFalse
        ($result.Errors -join ' ') | Should -Match 'Missing file and backup'
    }

    It "resolves mixed path separators to the same installed file" {
        Remove-Item -LiteralPath $script:Target -Force
        Set-Content -LiteralPath (Join-Path $script:BackupRoot 'lib/a.txt') -Value 'old' -Encoding ASCII
        $journal = [PSCustomObject]@{
            backupRoot = $script:BackupRoot
            files      = @([PSCustomObject]@{ relativePath = 'lib\a.txt'; existedBefore = $true; previousSha256 = $script:OldHash; sha256 = 'x' })
        }
        $result = Restore-OpenPathAgentUpdateJournalBackups -OpenPathRoot $script:Root -Journal $journal
        $result.Complete | Should -BeTrue
        (Get-Content -LiteralPath $script:Target -Raw).Trim() | Should -Be 'old'
    }

    It "quarantines a journal, writes the report and keeps three" {
        foreach ($i in 1..4) { Set-Content -LiteralPath (Join-Path $script:UpdateRoot ("update-journal.quarantine-2026010${i}T000000000Z-run.json")) -Value '{}' -Encoding ASCII }
        $source = Join-Path $script:UpdateRoot 'superseded-update-journal.json'
        Set-Content -LiteralPath $source -Value '{"schemaVersion":2}' -Encoding UTF8
        $result = Move-OpenPathAgentUpdateJournalToQuarantine -OpenPathRoot $script:Root -SourcePath $source -ReasonCode 'self_update_recovery_journal_unreadable' -Detail 'bad'
        $result.Quarantined | Should -BeTrue
        Test-Path -LiteralPath $source | Should -BeFalse
        $report = Get-Content -LiteralPath (Join-Path $script:UpdateRoot 'recovery-report.json') -Raw | ConvertFrom-Json
        $report.schemaVersion | Should -Be 1
        $report.actions | Should -Be 'self_update_recovery_journal_unreadable'
        $report.recordedAt | Should -Not -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $script:UpdateRoot -Filter 'update-journal.quarantine-*.json').Count | Should -BeLessOrEqual 3
    }

    It "completes the rollback settlement outcomes" {
        $journalPath = Get-OpenPathAgentUpdateJournalPath -OpenPathRoot $script:Root
        Set-Content -LiteralPath $journalPath -Value '{"schemaVersion":2,"phase":"replacing","files":[]}' -Encoding UTF8
        $removed = Complete-OpenPathAgentUpdateRollback -OpenPathRoot $script:Root
        $removed.Outcome | Should -Be 'journal-removed'
        Test-Path -LiteralPath $journalPath | Should -BeFalse

        $supersededPath = Get-OpenPathAgentUpdateSupersededJournalPath -OpenPathRoot $script:Root
        Set-Content -LiteralPath $supersededPath -Value '{"schemaVersion":2,"phase":"committed","files":[]}' -Encoding UTF8
        $restored = Complete-OpenPathAgentUpdateRollback -OpenPathRoot $script:Root
        $restored.Outcome | Should -Be 'superseded-restored'
        Test-Path -LiteralPath $journalPath | Should -BeTrue
        Test-Path -LiteralPath $supersededPath | Should -BeFalse

        Set-Content -LiteralPath $supersededPath -Value 'not-json' -Encoding UTF8
        Set-Content -LiteralPath $journalPath -Value '{"schemaVersion":2,"phase":"replacing","files":[]}' -Encoding UTF8
        $quarantined = Complete-OpenPathAgentUpdateRollback -OpenPathRoot $script:Root
        $quarantined.Outcome | Should -Be 'superseded-quarantined'
        Test-Path -LiteralPath $journalPath | Should -BeFalse
    }

    It "formats reason codes and keeps the two fallbacks" {
        Format-OpenPathAgentUpdateReasonCode -Candidate 'Hello world...__x' | Should -Be 'hello_world_x'
        Format-OpenPathAgentUpdateReasonCode -Candidate ('a' * 90) | Should -Match '^[a-z][a-z0-9_]{2,63}$'
        Format-OpenPathAgentUpdateReasonCode -Candidate '1bad' -Fallback 'fallback_code' | Should -Be 'fallback_code'
        ConvertTo-OpenPathAgentUpdateRecoveryReasonCode -Prefix 'self_update_recovery_failed' -Version '1' -Build 'b' | Should -Match '^self_update_recovery_failed'
    }

    It "reads, registers and removes recovery state" {
        $statePath = Get-OpenPathAgentUpdateRecoveryStatePath -OpenPathRoot $script:Root
        New-Item -ItemType Directory -Path (Split-Path $statePath -Parent) -Force | Out-Null
        Set-Content -LiteralPath $statePath -Value '{"schemaVersion":1,"state":"blocked","reasonCode":"x","repairAttempts":1,"lastRepairAt":"2026-01-01T00:00:00Z"}' -Encoding UTF8
        $state = Read-OpenPathAgentUpdateRecoveryState -OpenPathRoot $script:Root
        $state.state | Should -Be 'blocked'
        $registered = Register-OpenPathAgentUpdateRepairAttempt -OpenPathRoot $script:Root -State $state
        $registered.repairAttempts | Should -Be 2
        Remove-OpenPathAgentUpdateRecoveryState -OpenPathRoot $script:Root
        Test-Path -LiteralPath $statePath | Should -BeFalse
        Set-Content -LiteralPath $statePath -Value 'not-json' -Encoding UTF8
        $unreadable = Read-OpenPathAgentUpdateRecoveryState -OpenPathRoot $script:Root
        ($unreadable.PSObject.Properties['Unreadable'].Value) | Should -BeTrue
    }
}

Describe "Test-OpenPathAgentUpdateFinalizationRetryDue" {
    BeforeAll {
        . (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal") "AgentUpdate.Transaction.ps1")
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('retry-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $script:JournalPath = Join-Path $script:Root 'update-journal.json'
        $script:Now = [DateTimeOffset]::Parse('2026-12-11T10:00:00Z', [Globalization.CultureInfo]::InvariantCulture)
    }

    It "returns false without a journal" {
        Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $null -JournalPath $script:JournalPath -Now $script:Now | Should -BeFalse
    }

    It "applies the 10 and 1440 minute bounds" {
        $nine = [PSCustomObject]@{ phase = 'committed'; updatedAt = $script:Now.AddMinutes(-9).ToString('o', [Globalization.CultureInfo]::InvariantCulture); finalizationAttempts = 0 }
        $ten = [PSCustomObject]@{ phase = 'committed'; updatedAt = $script:Now.AddMinutes(-10).ToString('o', [Globalization.CultureInfo]::InvariantCulture); finalizationAttempts = 0 }
        $longNo = [PSCustomObject]@{ phase = 'committed'; updatedAt = $script:Now.AddMinutes(-1439).ToString('o', [Globalization.CultureInfo]::InvariantCulture); finalizationAttempts = 3 }
        $longYes = [PSCustomObject]@{ phase = 'committed'; updatedAt = $script:Now.AddMinutes(-1440).ToString('o', [Globalization.CultureInfo]::InvariantCulture); finalizationAttempts = 3 }
        Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $nine -JournalPath $script:JournalPath -Now $script:Now | Should -BeFalse
        Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $ten -JournalPath $script:JournalPath -Now $script:Now | Should -BeTrue
        Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $longNo -JournalPath $script:JournalPath -Now $script:Now | Should -BeFalse
        Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $longYes -JournalPath $script:JournalPath -Now $script:Now | Should -BeTrue
    }

    It "falls back to the file write time and treats a non-numeric attempt count as zero" {
        Set-Content -LiteralPath $script:JournalPath -Value '{}' -Encoding ASCII
        (Get-Item -LiteralPath $script:JournalPath).LastWriteTimeUtc = $script:Now.AddMinutes(-11).UtcDateTime
        $journal = [PSCustomObject]@{ phase = 'committed'; updatedAt = ''; finalizationAttempts = 'not-a-number' }
        Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $journal -JournalPath $script:JournalPath -Now $script:Now | Should -BeTrue
    }
}
