Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\WindowsPesterShardPlan.psm1') -Force

Describe 'Windows Pester shard plan' {
    BeforeAll {
        $heavyName = 'Windows.AppControl.Tests.ps1'
        $heavyPath = Join-Path $TestDrive $heavyName
        $remainingPaths = @(
            1..41 | ForEach-Object { Join-Path $TestDrive ("Windows.Suite{0:d2}.Tests.ps1" -f $_) }
        )
        $allPaths = @($heavyPath) + $remainingPaths

        $partitionTags = @(
            'AppControlShardA1',
            'AppControlShardA2',
            'AppControlShardB1',
            'AppControlShardB2'
        )

        # Real worst-case hosted seconds for the five heaviest suites plus the
        # AppControl partitions; filler suites use the default five seconds.
        $measuredNames = @(
            'Windows.Decommission.Tests.ps1',
            'Windows.Update.Tests.ps1',
            'Windows.Watchdog.Tests.ps1',
            'Windows.Installer.Tests.ps1',
            'Windows.Update.Recovery.Tests.ps1'
        )
        $measuredFixture = @(
            $heavyPath
            ($measuredNames | ForEach-Object { Join-Path $TestDrive $_ })
            (1..41 | ForEach-Object { Join-Path $TestDrive ("Windows.Filler{0:d2}.Tests.ps1" -f $_) })
        )

        function Get-AllPlannedPaths {
            param([object[]]$Plans)
            return @($Plans | ForEach-Object { @($_.SuitePaths) + @($_.ExtraSuitePaths) })
        }

        function Get-PlannedUnits {
            param([object[]]$Plans)
            $units = @()
            foreach ($plan in $Plans) { $units += @(Get-WindowsPesterRunUnits -Plan $plan) }
            return $units
        }
    }

    It 'runs the heavy suite as its four partitions and every other suite untagged when ShardCount is 1' {
        # A single shard (the direct runner lane) used to run the whole AppControl suite as one
        # file, which needs about four times the 240 s per-file budget and always timed out.
        $plan = Get-WindowsPesterShardPlan -AllSuitePaths $allPaths -ShardIndex 1 -ShardCount 1
        $plan.Tag | Should -BeNullOrEmpty
        $plan.ExcludeTag | Should -BeNullOrEmpty
        $units = @(Get-WindowsPesterRunUnits -Plan $plan)
        $units.Count | Should -Be 45
        @($units[0..3] | ForEach-Object { $_.Tag }) | Should -Be $partitionTags
        @($units[0..3] | ForEach-Object { $_.Path } | Select-Object -Unique) | Should -Be @($heavyPath)
        @($units[4..44] | Where-Object { $_.Tag }).Count | Should -Be 0
        @($units[4..44] | ForEach-Object { $_.Path }) | Should -Be $remainingPaths
    }

    It 'gives each AppControl partition the measured floor unless a per-file timeout is set' {
        $plan = Get-WindowsPesterShardPlan -AllSuitePaths $allPaths -ShardIndex 1 -ShardCount 1
        $units = @(Get-WindowsPesterRunUnits -Plan $plan)
        Get-WindowsPesterUnitTimeoutSeconds -Unit $units[0] -PerFileAutoSeconds 240 -FileTimeoutSeconds 0 | Should -Be 600
        Get-WindowsPesterUnitTimeoutSeconds -Unit $units[4] -PerFileAutoSeconds 240 -FileTimeoutSeconds 0 | Should -Be 240
        Get-WindowsPesterUnitTimeoutSeconds -Unit $units[0] -PerFileAutoSeconds 900 -FileTimeoutSeconds 0 | Should -Be 900
        # The hosted lane pins -FileTimeoutSeconds; an explicit value still wins.
        Get-WindowsPesterUnitTimeoutSeconds -Unit $units[0] -PerFileAutoSeconds 240 -FileTimeoutSeconds 360 | Should -Be 360
    }

    It 'keeps exactly one tagged unit for a six-shard AppControl shard' {
        $units = @(Get-WindowsPesterRunUnits -Plan (Get-WindowsPesterShardPlan -AllSuitePaths $allPaths -ShardIndex 2 -ShardCount 6))
        $units.Count | Should -Be 1
        $units[0].Path | Should -Be $heavyPath
        $units[0].Tag | Should -Be 'AppControlShardA2'
    }

    It 'keeps the measured six-shard split for the self-hosted lane' {
        $plans = @(
            1..6 | ForEach-Object {
                Get-WindowsPesterShardPlan -AllSuitePaths $allPaths -ShardIndex $_ -ShardCount 6
            }
        )
        $expectedTags = @(
            'AppControlShardA1',
            'AppControlShardA2',
            'AppControlShardB1',
            'AppControlShardB2'
        )
        for ($shard = 1; $shard -le 4; $shard++) {
            @($plans[$shard - 1].SuitePaths) | Should -Be @($heavyPath)
            $plans[$shard - 1].Tag | Should -Be $expectedTags[$shard - 1]
            $plans[$shard - 1].ExcludeTag | Should -BeNullOrEmpty
            @($plans[$shard - 1].ExtraSuitePaths).Count | Should -Be 0
        }

        for ($shard = 5; $shard -le 6; $shard++) {
            $plans[$shard - 1].Tag | Should -BeNullOrEmpty
            $plans[$shard - 1].ExcludeTag | Should -BeNullOrEmpty
            @($plans[$shard - 1].ExtraSuitePaths).Count | Should -Be 0
        }

        $remainder = @($plans[4..5] | ForEach-Object { $_.SuitePaths })
        $remainder.Count | Should -Be 41
        @($remainder | Sort-Object -Unique).Count | Should -Be 41
        foreach ($path in $remainingPaths) {
            @($remainder) | Should -Contain $path
        }
    }

    It 'covers every leaf suite exactly once on the hosted eight-shard plan' {
        $plans = @(
            1..8 | ForEach-Object {
                Get-WindowsPesterShardPlan -AllSuitePaths $allPaths -ShardIndex $_ -ShardCount 8
            }
        )
        $units = Get-PlannedUnits -Plans $plans
        $nonHeavy = @($units | Where-Object { $_.Path -ne $heavyPath })
        $nonHeavy.Count | Should -Be 41
        @($nonHeavy.Path | Sort-Object -Unique).Count | Should -Be 41
        foreach ($path in $remainingPaths) {
            @($nonHeavy.Path) | Should -Contain $path
        }

        $heavyUnits = @($units | Where-Object { $_.Path -eq $heavyPath })
        $heavyUnits.Count | Should -Be 4
        @($heavyUnits.Tag | Sort-Object) | Should -Be @($partitionTags | Sort-Object)
        foreach ($tag in $partitionTags) {
            @($heavyUnits | Where-Object { $_.Tag -eq $tag }).Count | Should -Be 1
        }
    }

    It 'seeds the four AppControl partitions on shards 1-4 and mixes light suites into those shards' {
        $plans = @(
            1..8 | ForEach-Object {
                Get-WindowsPesterShardPlan -AllSuitePaths $measuredFixture -ShardIndex $_ -ShardCount 8
            }
        )
        $extrasInSeededShards = 0
        for ($shard = 1; $shard -le 4; $shard++) {
            @($plans[$shard - 1].SuitePaths) | Should -Be @($heavyPath)
            $plans[$shard - 1].Tag | Should -Be $partitionTags[$shard - 1]
            foreach ($path in @($plans[$shard - 1].ExtraSuitePaths)) {
                $path | Should -Not -Be $heavyPath
                $extrasInSeededShards++
            }
        }
        $extrasInSeededShards | Should -BeGreaterThan 0

        for ($shard = 5; $shard -le 8; $shard++) {
            $plans[$shard - 1].Tag | Should -BeNullOrEmpty
            @($plans[$shard - 1].ExtraSuitePaths).Count | Should -Be 0
            @($plans[$shard - 1].SuitePaths).Count | Should -BeGreaterThan 0
        }
    }

    It 'balances the measured hosted weights with deterministic LPT ordering' {
        $fixture = $measuredFixture

        $plans = @(
            1..8 | ForEach-Object {
                Get-WindowsPesterShardPlan -AllSuitePaths $fixture -ShardIndex $_ -ShardCount 8
            }
        )
        $loads = @($plans | ForEach-Object { [int]$_.EstimatedSeconds })
        $loads.Count | Should -Be 8

        $maxLoad = ($loads | Measure-Object -Maximum).Maximum
        $minLoad = ($loads | Measure-Object -Minimum).Minimum
        $totalPlanSeconds = 68 + 71 + 42 + 62 + 139 + 130 + 90 + 81 + 71 + (41 * 5)
        $maxLoad | Should -BeLessThan ($totalPlanSeconds / 8 + 40)
        ($maxLoad / $minLoad) | Should -BeLessThan 1.5

        $heaviestShardOwners = @(
            $plans | Where-Object { @($_.SuitePaths) -contains (Join-Path $TestDrive 'Windows.Decommission.Tests.ps1') }
        )
        $heaviestShardOwners.Count | Should -Be 1
        $heaviestShardOwners[0].EstimatedSeconds | Should -BeLessThan ($totalPlanSeconds / 8 + 40)

        $repeated = @(
            1..8 | ForEach-Object {
                Get-WindowsPesterShardPlan -AllSuitePaths @($fixture | Sort-Object -Descending) -ShardIndex $_ -ShardCount 8
            }
        )
        for ($shard = 0; $shard -lt 8; $shard++) {
            ($repeated[$shard].EstimatedSeconds) | Should -Be $loads[$shard]
            @($repeated[$shard].SuitePaths) | Should -Be @($plans[$shard].SuitePaths)
            @($repeated[$shard].ExtraSuitePaths) | Should -Be @($plans[$shard].ExtraSuitePaths)
        }
    }

    It 'fails closed for shard counts that cannot bound the measured heavy suite' {
        foreach ($shardCount in 2..5) {
            { Get-WindowsPesterShardPlan -AllSuitePaths $allPaths -ShardIndex 1 -ShardCount $shardCount } |
                Should -Throw '*needs at least 6 shards*'
        }
    }

    It 'round-robins every suite when the heavy suite is absent' {
        $shard1 = Get-WindowsPesterShardPlan -AllSuitePaths $remainingPaths -ShardIndex 1 -ShardCount 2
        $shard2 = Get-WindowsPesterShardPlan -AllSuitePaths $remainingPaths -ShardIndex 2 -ShardCount 2
        @($shard1.SuitePaths).Count | Should -Be 21
        @($shard2.SuitePaths).Count | Should -Be 20
        $shard1.Tag | Should -BeNullOrEmpty
        $shard2.ExcludeTag | Should -BeNullOrEmpty
    }

    It 'fails closed when a shard selects no test files' {
        { Get-WindowsPesterShardPlan -AllSuitePaths @($heavyPath) -ShardIndex 6 -ShardCount 6 } |
            Should -Throw '*selected no test files*'
    }
}

Describe 'Windows AppControl partition coverage' {
    It 'puts every Windows.AppControl.Tests.ps1 test in one of the four CI partitions' {
        # CI runs this suite only through the partition tag filters, so a test
        # without a partition tag never runs in hosted or self-hosted CI.
        $partitionTags = @('AppControlShardA1', 'AppControlShardA2', 'AppControlShardB1', 'AppControlShardB2')
        $configuration = New-PesterConfiguration
        $configuration.Run.Path = Join-Path $PSScriptRoot 'Windows.AppControl.Tests.ps1'
        $configuration.Run.SkipRun = $true
        $configuration.Run.PassThru = $true
        $configuration.Output.Verbosity = 'None'
        $discovery = Invoke-Pester -Configuration $configuration

        $tests = @($discovery.Tests)
        $tests.Count | Should -BeGreaterThan 100
        $untagged = @($tests | Where-Object {
                $testTags = @($_.Tag)
                $block = $_.Block
                while ($null -ne $block) {
                    $testTags += @($block.Tag)
                    $block = $block.Parent
                }
                -not @($testTags | Where-Object { $partitionTags -contains $_ })
            } | ForEach-Object { $_.ExpandedPath })
        $untagged | Should -BeNullOrEmpty -Because ('these tests would never run in CI: ' + ($untagged -join '; '))
    }
}
