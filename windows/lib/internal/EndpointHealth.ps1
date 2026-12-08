function Resolve-OpenPathEndpointHealthStatus {
    # Resolves the single endpoint health verdict from observations only.
    # $FailCountMode 'Advance' models the watchdog cycle, which decides whether
    # to increment or reset the consecutive-failure count. 'Observe' models the
    # CLI, which reads the stored count and never writes it.
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]]$Issues = @(),

        [AllowEmptyCollection()]
        [string[]]$ReasonCodes = @(),

        [AllowEmptyCollection()]
        [string[]]$RecoveryEligibleIssues = @(),

        [ValidateSet('', 'FAIL_OPEN', 'PROTECTED', 'STALE_FAILSAFE')]
        [string]$ModeReportedStatus = '',

        [bool]$IntegrityTampered = $false,

        [bool]$PortalModeActive = $false,

        [int]$CurrentFailCount = 0,

        [ValidateSet('Advance', 'Observe')]
        [string]$FailCountMode = 'Advance',

        [bool]$CheckpointRollbackEnabled = $false
    )

    $status = 'HEALTHY'
    if ($ModeReportedStatus -eq 'FAIL_OPEN') {
        $status = 'FAIL_OPEN'
    }
    elseif ($IntegrityTampered) {
        $status = 'TAMPERED'
    }
    elseif ($ModeReportedStatus -eq 'PROTECTED') {
        $status = 'PROTECTED'
    }
    elseif ($ModeReportedStatus -eq 'STALE_FAILSAFE') {
        $status = 'STALE_FAILSAFE'
    }
    elseif (@($Issues).Count -gt 0 -or @($ReasonCodes).Count -gt 0) {
        $status = 'DEGRADED'
    }

    $failCountAction = 'none'
    $failCount = $CurrentFailCount
    if ($FailCountMode -eq 'Advance') {
        $shouldIncrementFailCount = $status -eq 'DEGRADED' -and
            @($RecoveryEligibleIssues).Count -gt 0 -and
            -not $PortalModeActive
        if ($shouldIncrementFailCount) {
            $failCountAction = 'increment'
            $failCount = $CurrentFailCount + 1
            if ($failCount -ge 3) {
                $status = 'CRITICAL'
            }
        }
        else {
            $failCountAction = 'reset'
            $failCount = 0
        }
    }
    elseif ($status -eq 'DEGRADED' -and
        @($RecoveryEligibleIssues).Count -gt 0 -and
        -not $PortalModeActive -and
        $CurrentFailCount -ge 3) {
        $status = 'CRITICAL'
    }

    $checkpointRollbackDue = [bool]($status -eq 'CRITICAL' -and $CheckpointRollbackEnabled)

    return [PSCustomObject]@{
        Status = $status
        FailCountAction = $failCountAction
        FailCount = $failCount
        CheckpointRollbackDue = $checkpointRollbackDue
    }
}
