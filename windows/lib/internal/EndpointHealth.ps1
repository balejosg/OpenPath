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
        [string[]]$InformationalReasonCodes = @(),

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

    $informationalCodes = @($InformationalReasonCodes | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $blockingReasonCodes = @(@($ReasonCodes) | Where-Object { $informationalCodes -notcontains [string]$_ })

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
    elseif (@($Issues).Count -gt 0 -or $blockingReasonCodes.Count -gt 0) {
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

function Update-OpenPathEndpointHealthStatusFromFailCount {
    # Applies the fail count the watchdog actually stored to a resolved verdict.
    # The caller owns the file write; this keeps the status literals out of the
    # watchdog outcome function.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Resolved,

        [int]$ObservedFailCount = 0,

        [bool]$CheckpointRollbackEnabled = $false
    )

    $Resolved.FailCount = $ObservedFailCount
    if ($ObservedFailCount -ge 3) {
        $Resolved.Status = 'CRITICAL'
    }
    elseif ($Resolved.Status -eq 'CRITICAL') {
        $Resolved.Status = 'DEGRADED'
    }
    $Resolved.CheckpointRollbackDue = [bool]($Resolved.Status -eq 'CRITICAL' -and $CheckpointRollbackEnabled)

    return $Resolved
}

function Get-OpenPathEndpointHealthFindings {
    # Builds the CLI findings from the observed facts. The protected-mode issue
    # strings come from the same repair planner the watchdog uses; this function
    # never repairs anything.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [bool]$AcrylicServiceRunning = $true,

        [bool]$DnsResolutionHealthy = $true,

        [bool]$DnsSinkholeHealthy = $true,

        [bool]$FirewallActive = $true,

        [AllowEmptyCollection()]
        [string[]]$WatchdogTaskReasonCodes = @(),

        [AllowNull()]
        [object]$AppControlHealth = $null,

        [AllowEmptyCollection()]
        [string[]]$ConfigurationReasonCodes = @()
    )

    $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
        -PolicyState $PolicyState `
        -AcrylicServiceRunning:$AcrylicServiceRunning `
        -DnsResolutionHealthy:$DnsResolutionHealthy `
        -DnsSinkholeHealthy:$DnsSinkholeHealthy `
        -FirewallActive:$FirewallActive

    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $candidates = @()
    $candidates += @($WatchdogTaskReasonCodes)
    if ($AppControlHealth -and $AppControlHealth.PSObject.Properties['ReasonCodes']) {
        $candidates += @($AppControlHealth.ReasonCodes)
    }
    $candidates += @($ConfigurationReasonCodes)
    foreach ($code in $candidates) {
        $text = [string]$code
        if (-not [string]::IsNullOrWhiteSpace($text) -and -not $reasonCodes.Contains($text)) {
            [void]$reasonCodes.Add($text)
        }
    }

    return [PSCustomObject]@{
        Issues = @($repairPlan.Issues)
        ReasonCodes = @($reasonCodes.ToArray())
        RecoveryEligibleIssues = @($repairPlan.RecoveryEligibleIssues)
    }
}

function Complete-OpenPathEndpointHealthStatus {
    # Completes a resolved verdict with the report fields, action suffixes and
    # failure-mode transition. It applies no fail-count or checkpoint effect:
    # the caller owns those.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Resolved,

        [AllowEmptyCollection()]
        [string[]]$Issues = @(),

        [AllowEmptyCollection()]
        [string[]]$ReasonCodes = @(),

        [bool]$StaleFailsafeActive = $false,

        [bool]$IntegrityTampered = $false,

        [bool]$FailOpenActive = $false,

        [bool]$FailureModeActive = $false,

        [bool]$FailureModeOpenActive = $false,

        [string]$DnsFailureClass = '',

        [bool]$PortalModeActive = $false,

        [bool]$CheckpointAttempted = $false,

        [bool]$CheckpointRecovered = $false
    )

    $reasonCodesList = [System.Collections.Generic.List[string]]::new()
    foreach ($code in @($ReasonCodes)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$code) -and -not $reasonCodesList.Contains([string]$code)) {
            [void]$reasonCodesList.Add([string]$code)
        }
    }

    $status = [string]$Resolved.Status
    $watchdogFailCount = [int]$Resolved.FailCount
    $resetFailCount = $false
    $issuesList = @($Issues)
    if ($CheckpointRecovered) {
        $status = 'DEGRADED'
        $watchdogFailCount = 0
        $resetFailCount = $true
        $issuesList += 'Checkpoint rollback restored DNS state'
    }
    elseif ($CheckpointAttempted) {
        $issuesList += 'Checkpoint rollback failed'
    }

    $checkpointRollbackFailed = [bool]($CheckpointAttempted -and -not $CheckpointRecovered)
    $enterDnsFailureMode = (Resolve-OpenPathDnsFailureModeEntry `
            -Status $status `
            -CheckpointRollbackFailed $checkpointRollbackFailed `
            -DnsFailureClass $DnsFailureClass `
            -PortalModeActive $PortalModeActive `
            -FailureModeSetting 'protected') -ne 'none'

    $actions = if ($issuesList.Count -gt 0) {
        ($issuesList | Sort-Object -Unique) -join '; '
    }
    else {
        'watchdog_ok'
    }

    if ($StaleFailsafeActive) {
        $actions = if ($actions -eq 'watchdog_ok') { 'stale_failsafe_active' } else { "$actions; stale_failsafe_active" }
    }

    if ($IntegrityTampered) {
        $actions = if ($actions -eq 'watchdog_ok') { 'integrity_tampered' } else { "$actions; integrity_tampered" }
    }

    if ($FailOpenActive) {
        $actions = if ($actions -eq 'watchdog_ok') { 'fail_open_active' } else { "$actions; fail_open_active" }
    }

    if ($FailureModeOpenActive) {
        if (-not $reasonCodesList.Contains('fail_open_activated')) {
            [void]$reasonCodesList.Add('fail_open_activated')
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$DnsFailureClass) -and -not $reasonCodesList.Contains([string]$DnsFailureClass)) {
            [void]$reasonCodesList.Add([string]$DnsFailureClass)
        }
        $actions = if ($actions -eq 'watchdog_ok') { 'fail_open_activated' } else { "$actions; fail_open_activated" }
    }
    elseif ($FailureModeActive) {
        if (-not $reasonCodesList.Contains('control_plane_valve_active')) {
            [void]$reasonCodesList.Add('control_plane_valve_active')
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$DnsFailureClass) -and -not $reasonCodesList.Contains([string]$DnsFailureClass)) {
            [void]$reasonCodesList.Add([string]$DnsFailureClass)
        }
        $actions = if ($actions -eq 'watchdog_ok') { 'control_plane_valve_active' } else { "$actions; control_plane_valve_active" }
    }

    if ($CheckpointRecovered) {
        $actions = if ($actions -eq 'watchdog_ok') { 'checkpoint_recovery_applied' } else { "$actions; checkpoint_recovery_applied" }
    }

    return [PSCustomObject]@{
        Status = $status
        WatchdogFailCount = $watchdogFailCount
        Actions = $actions
        ReasonCodes = @($reasonCodesList.ToArray())
        EnterDnsFailureMode = $enterDnsFailureMode
        DnsFailureClass = [string]$DnsFailureClass
        FailureModeActive = $FailureModeActive
        FailureModeOpenActive = $FailureModeOpenActive
        ResetFailCount = $resetFailCount
    }
}
