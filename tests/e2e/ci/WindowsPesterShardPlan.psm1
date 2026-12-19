<##
.SYNOPSIS
    Shard planning for the isolated Windows Pester runner.
.DESCRIPTION
    Pure helper for run-windows-pester-isolated.ps1. Given the discovered leaf
    test files and a shard index/count it returns the tagged suite, the extra
    untagged suites and the Pester tag filter that belong to that shard. It
    lives in its own module so the plan can be unit-tested without executing
    the full runner.

    Phase 8 C1: the heavy AppControl suite is split into four measured
    partitions. The previous two tag halves exceeded the 70 % budget target on
    the self-hosted runner (tag half: 507-827 s; remainder half: 424-676 s
    against an 825 s single-file budget; progress artifacts of runs
    37772525981 and 37886766064). The four partitions measured 243 s and 258 s
    for the two health-contract halves and 211 s and 207 s for the
    probe/policy-converter and policy-spec/regression groups on a normal day,
    so every partition stays below half of the 577 s target even at the worst
    observed slowdown.

    Phase 9 C1: the six-shard self-hosted lane keeps that measured split (four
    AppControl partitions on shards 1-4 plus two round-robin remainder shards)
    because it is the canary gate on a physical VM. The eight-shard hosted lane
    does not: round-robin leaves shard 5 with ~440 s of the heaviest remainder
    suites while shards 1-4 finish the AppControl partitions in 41-71 s
    (hosted progress artifacts of runs 49251684621 and 49256022353), a ~4.5x
    spread. Shard counts of seven or more therefore schedule the measured
    weights with Longest Processing Time first (LPT): the four AppControl
    partitions seed shards 1-4, and every remaining leaf suite is assigned, in
    descending measured weight and ascending file name, to the shard with the
    lowest accumulated load. A shard can therefore carry one AppControl
    partition plus untagged suites, which is why the plan exposes
    ExtraSuitePaths next to SuitePaths/Tag.

    Weights are the measured worst case (seconds) of two consecutive hosted CI
    runs. Anything not measured yet defaults to five seconds, so the plan stays
    deterministic for new suites instead of guessing.
#>

$script:HeavySuiteName = 'Windows.AppControl.Tests.ps1'

$script:HeavyPartitionTags = @(
    'AppControlShardA1',
    'AppControlShardA2',
    'AppControlShardB1',
    'AppControlShardB2'
)

# Measured hosted wall-clock seconds (worst of runs 49251684621 and
# 49256022353, windows-2025). Keep in sync with the measurement table in
# docs/ci-cd-runner-measurement.md.
$script:MeasuredSuiteWeightSeconds = @{
    'Windows.Decommission.Tests.ps1'                = 139
    'Windows.Update.Tests.ps1'                      = 130
    'Windows.Watchdog.Tests.ps1'                    = 90
    'Windows.Installer.Tests.ps1'                   = 81
    'Windows.Update.Recovery.Tests.ps1'             = 71
    'Windows.BrowserBoundaryProbe.Tests.ps1'        = 55
    'Windows.NativeHostParityProducers.Tests.ps1'   = 49
    'Windows.Browser.NativeHost.Tests.ps1'          = 42
    'Windows.FirstVisitLane.Tests.ps1'              = 37
    'Windows.Common.Core.Tests.ps1'                 = 35
    'Windows.DNS.Restart.Tests.ps1'                 = 33
    'Windows.DisposableWindowsTarget.Tests.ps1'     = 25
    'Windows.NativeHostBuild.Tests.ps1'             = 25
    'Windows.DNS.Core.Tests.ps1'                    = 24
    'Windows.NativeHostParity.Tests.ps1'            = 18
    'Windows.PolicyStore.Tests.ps1'                 = 15
    'Windows.Browser.RequestReadiness.Tests.ps1'    = 14
    'Windows.DisposableTarget.Tests.ps1'            = 14
    'Windows.Firewall.Tests.ps1'                    = 14
    'Windows.Common.Mocked.Tests.ps1'               = 11
    'Windows.EndpointLocks.Tests.ps1'               = 11
    'Windows.EndpointPosture.Tests.ps1'             = 11
    'Windows.Installer.Cleanup.Tests.ps1'           = 11
    'Windows.AppControl.RuntimeIntegration.Tests.ps1' = 10
    'Windows.Browser.ChromiumPolicy.Tests.ps1'      = 10
    'Windows.Browser.FirefoxPolicy.Tests.ps1'       = 10
}

# Measured hosted wall-clock seconds per AppControl partition (worst of the
# same two runs). The partitions seed shards 1-4.
$script:MeasuredPartitionWeightSeconds = @{
    'AppControlShardA1' = 68
    'AppControlShardA2' = 71
    'AppControlShardB1' = 42
    'AppControlShardB2' = 62
}

$script:DefaultSuiteWeightSeconds = 5

# Floor for each AppControl partition's own timeout when no per-file timeout
# is pinned. A single shard (the direct runner lane) gives every file
# max(240 s, 3 x fair share), but the partitions measured 207-258 s on the
# self-hosted runner (see above) and about 160 s each on VM 105 on
# 2026-12-19, so 240 s leaves no margin and the whole file never fitted.
$script:PartitionTimeoutFloorSeconds = 600

function Get-WindowsPesterSuiteWeightSeconds {
    param(
        [Parameter(Mandatory = $true)]
        [string]$SuitePath
    )

    $leaf = Split-Path $SuitePath -Leaf
    if ($script:MeasuredSuiteWeightSeconds.ContainsKey($leaf)) {
        return [int]$script:MeasuredSuiteWeightSeconds[$leaf]
    }

    return [int]$script:DefaultSuiteWeightSeconds
}

function Get-WindowsPesterPartitionWeightSeconds {
    param(
        [Parameter(Mandatory = $true)]
        [string]$PartitionTag
    )

    if ($script:MeasuredPartitionWeightSeconds.ContainsKey($PartitionTag)) {
        return [int]$script:MeasuredPartitionWeightSeconds[$PartitionTag]
    }

    return [int]$script:DefaultSuiteWeightSeconds
}

function New-WindowsPesterShardResult {
    param(
        [AllowEmptyCollection()][string[]]$SuitePaths = @(),
        [AllowNull()][object]$Tag = $null,
        [AllowEmptyCollection()][string[]]$ExtraSuitePaths = @(),
        [AllowNull()][object]$PartitionSuitePath = $null,
        [AllowEmptyCollection()][string[]]$PartitionTags = @(),
        [int]$EstimatedSeconds = 0
    )

    return [pscustomobject]@{
        SuitePaths         = @($SuitePaths)
        Tag                = $Tag
        ExcludeTag         = $null
        ExtraSuitePaths    = @($ExtraSuitePaths)
        PartitionSuitePath = $PartitionSuitePath
        PartitionTags      = @($PartitionTags)
        EstimatedSeconds   = [int]$EstimatedSeconds
    }
}

function New-WindowsPesterRunUnit {
    param([string]$Path, [string]$Tag = '')

    $minimum = 0
    if ($Tag -and (Split-Path $Path -Leaf) -eq $script:HeavySuiteName) {
        $minimum = $script:PartitionTimeoutFloorSeconds
    }
    return [pscustomobject]@{ Path = $Path; Tag = $Tag; MinimumTimeoutSeconds = [int]$minimum }
}

function Get-WindowsPesterRunUnits {
    # Ordered child runs of one shard: the AppControl partitions a single shard
    # carries, then the tagged suite or the untagged suites, then the extra
    # untagged suites of a hosted LPT shard.
    param(
        [Parameter(Mandatory = $true)]
        [object]$Plan
    )

    $units = New-Object System.Collections.ArrayList
    foreach ($tag in @($Plan.PartitionTags)) {
        [void]$units.Add((New-WindowsPesterRunUnit -Path ([string]$Plan.PartitionSuitePath) -Tag ([string]$tag)))
    }
    $suitePaths = @($Plan.SuitePaths)
    if ($Plan.Tag) {
        if ($suitePaths.Count -ne 1) {
            throw "A tagged Pester shard must select exactly one suite; selected $($suitePaths.Count)."
        }
        [void]$units.Add((New-WindowsPesterRunUnit -Path $suitePaths[0] -Tag ([string]$Plan.Tag)))
    }
    else {
        foreach ($path in $suitePaths) { [void]$units.Add((New-WindowsPesterRunUnit -Path $path)) }
    }
    foreach ($path in @($Plan.ExtraSuitePaths)) { [void]$units.Add((New-WindowsPesterRunUnit -Path $path)) }
    return @($units)
}

function Get-WindowsPesterUnitTimeoutSeconds {
    # A pinned per-file timeout wins; otherwise the automatic per-file budget,
    # raised to the unit's measured floor.
    param(
        [Parameter(Mandatory = $true)]
        [object]$Unit,

        [Parameter(Mandatory = $true)]
        [int]$PerFileAutoSeconds,

        [int]$FileTimeoutSeconds = 0
    )

    if ($FileTimeoutSeconds -gt 0) { return [int]$FileTimeoutSeconds }
    return [int][Math]::Max($PerFileAutoSeconds, [int]$Unit.MinimumTimeoutSeconds)
}

function Get-WindowsPesterLongestProcessingTimePlan {
    # Deterministic LPT: heaviest remainder suite first, assigned to the least
    # loaded shard; ties break on the lowest shard index and on the file name.
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()][string[]]$RemainingSuitePaths,

        [Parameter(Mandatory = $true)]
        [int]$ShardCount
    )

    $loads = New-Object 'int[]' ($ShardCount + 1)
    $assignments = @{}
    for ($shard = 1; $shard -le $ShardCount; $shard++) {
        $assignments[$shard] = New-Object System.Collections.ArrayList
        $loads[$shard] = 0
    }

    for ($index = 0; $index -lt $script:HeavyPartitionTags.Count; $index++) {
        $tag = $script:HeavyPartitionTags[$index]
        $loads[$index + 1] = Get-WindowsPesterPartitionWeightSeconds -PartitionTag $tag
    }

    $scheduled = @(
        $RemainingSuitePaths |
            ForEach-Object {
                [pscustomobject]@{
                    Path   = $_
                    Leaf   = (Split-Path $_ -Leaf)
                    Weight = (Get-WindowsPesterSuiteWeightSeconds -SuitePath $_)
                }
            } |
            Sort-Object -Property @{ Expression = 'Weight'; Descending = $true }, @{ Expression = 'Leaf'; Descending = $false }
    )

    foreach ($suite in $scheduled) {
        $targetShard = 1
        for ($shard = 2; $shard -le $ShardCount; $shard++) {
            if ($loads[$shard] -lt $loads[$targetShard]) {
                $targetShard = $shard
            }
        }
        [void]$assignments[$targetShard].Add($suite.Path)
        $loads[$targetShard] += $suite.Weight
    }

    return [pscustomobject]@{
        Loads       = $loads
        Assignments = $assignments
    }
}

function Get-WindowsPesterShardPlan {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$AllSuitePaths,

        [Parameter(Mandatory = $true)]
        [int]$ShardIndex,

        [Parameter(Mandatory = $true)]
        [int]$ShardCount
    )

    $heavySuiteName = $script:HeavySuiteName
    $heavyPartitionTags = @($script:HeavyPartitionTags)
    $minimumShardCount = $heavyPartitionTags.Count + 2
    $legacyShardCount = $heavyPartitionTags.Count + 2
    $heavySuitePath = @($AllSuitePaths | Where-Object { (Split-Path $_ -Leaf) -eq $heavySuiteName })
    $remainingSuitePaths = @($AllSuitePaths | Where-Object { (Split-Path $_ -Leaf) -ne $heavySuiteName })

    if ($heavySuitePath.Count -eq 1 -and $ShardCount -eq 1) {
        # One shard runs everything: the heavy suite still runs as its four
        # measured partitions, each with its own child run and timeout.
        $estimated = 0
        foreach ($tag in $heavyPartitionTags) { $estimated += Get-WindowsPesterPartitionWeightSeconds -PartitionTag $tag }
        foreach ($path in $remainingSuitePaths) { $estimated += Get-WindowsPesterSuiteWeightSeconds -SuitePath $path }
        return New-WindowsPesterShardResult `
            -SuitePaths @($remainingSuitePaths) `
            -PartitionSuitePath $heavySuitePath[0] `
            -PartitionTags @($heavyPartitionTags) `
            -EstimatedSeconds $estimated
    }

    if ($heavySuitePath.Count -eq 1 -and $ShardCount -gt 1) {
        if ($ShardCount -lt $minimumShardCount) {
            throw "The measured Windows AppControl suite needs at least $minimumShardCount shards (four AppControl partitions plus two remainder shards); ShardCount=$ShardCount cannot bound its per-file budget."
        }

        if ($ShardCount -eq $legacyShardCount) {
            # Six shards is the pinned self-hosted lane; keep its measured split.
            if ($ShardIndex -le $heavyPartitionTags.Count) {
                $tag = $heavyPartitionTags[$ShardIndex - 1]
                return New-WindowsPesterShardResult `
                    -SuitePaths @($heavySuitePath) `
                    -Tag $tag `
                    -EstimatedSeconds (Get-WindowsPesterPartitionWeightSeconds -PartitionTag $tag)
            }

            $remainderCount = $ShardCount - $heavyPartitionTags.Count
            $remainderIndex = $ShardIndex - $heavyPartitionTags.Count - 1
            $suitePaths = @(
                for ($index = 0; $index -lt $remainingSuitePaths.Count; $index++) {
                    if (($index % $remainderCount) -eq $remainderIndex) {
                        $remainingSuitePaths[$index]
                    }
                }
            )
            if ($suitePaths.Count -eq 0) {
                throw "Pester shard $ShardIndex of $ShardCount selected no test files."
            }

            $estimated = 0
            foreach ($path in $suitePaths) {
                $estimated += Get-WindowsPesterSuiteWeightSeconds -SuitePath $path
            }

            return New-WindowsPesterShardResult -SuitePaths @($suitePaths) -EstimatedSeconds $estimated
        }

        $plan = Get-WindowsPesterLongestProcessingTimePlan `
            -RemainingSuitePaths $remainingSuitePaths `
            -ShardCount $ShardCount

        if ($ShardIndex -le $heavyPartitionTags.Count) {
            $tag = $heavyPartitionTags[$ShardIndex - 1]
            return New-WindowsPesterShardResult `
                -SuitePaths @($heavySuitePath) `
                -Tag $tag `
                -ExtraSuitePaths @($plan.Assignments[$ShardIndex]) `
                -EstimatedSeconds ([int]$plan.Loads[$ShardIndex])
        }

        $suitePaths = @($plan.Assignments[$ShardIndex])
        if ($suitePaths.Count -eq 0) {
            throw "Pester shard $ShardIndex of $ShardCount selected no test files."
        }

        return New-WindowsPesterShardResult `
            -SuitePaths @($suitePaths) `
            -EstimatedSeconds ([int]$plan.Loads[$ShardIndex])
    }

    $suitePaths = @(
        for ($index = 0; $index -lt $AllSuitePaths.Count; $index++) {
            if (($index % $ShardCount) -eq ($ShardIndex - 1)) {
                $AllSuitePaths[$index]
            }
        }
    )
    if ($suitePaths.Count -eq 0) {
        throw "Pester shard $ShardIndex of $ShardCount selected no test files."
    }

    $estimated = 0
    foreach ($path in $suitePaths) {
        $estimated += Get-WindowsPesterSuiteWeightSeconds -SuitePath $path
    }

    return New-WindowsPesterShardResult -SuitePaths @($suitePaths) -EstimatedSeconds $estimated
}

Export-ModuleMember -Function Get-WindowsPesterShardPlan, Get-WindowsPesterRunUnits, Get-WindowsPesterUnitTimeoutSeconds
