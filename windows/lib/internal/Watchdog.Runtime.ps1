if (-not (Get-Command -Name 'Write-OpenPathAtomicJsonFile' -ErrorAction SilentlyContinue)) {
    $configHelperPath = Join-Path $PSScriptRoot 'Common.Config.ps1'
    if (Test-Path -LiteralPath $configHelperPath) {
        . $configHelperPath
    }
}


function Invoke-OpenPathWatchdogFirefoxPolicySync {
    # Per-minute Firefox policy sync. Unchanged targets are not rewritten (Registry.pol, gpt.ini,
    # the registry mirror and policies.json), and only a cycle that actually repaired something logs.
    # Also tracks the owner of Firefox ExtensionSettings and warns once per owner change to a
    # domain GPO or MDM, which OpenPath cannot override. Never throws.
    $firefoxKey = 'Software\Policies\Mozilla\Firefox'
    if (Get-Command -Name 'Sync-OpenPathSignedPolicyEnvelope' -ErrorAction SilentlyContinue) {
        try {
            Sync-OpenPathSignedPolicyEnvelope | Out-Null
        }
        catch {
            Write-OpenPathLog "Watchdog: signed policy envelope refresh failed: $_" -Level WARN
        }
    }
    try {
        $firefoxPolicySync = Sync-OpenPathFirefoxManagedExtensionPolicy -PassThru
        if ($firefoxPolicySync.Changed) {
            Write-OpenPathLog "Watchdog: refreshed Firefox managed extension policy"
        }
        if (Get-Command -Name 'Sync-OpenPathFirefoxNetworkAutoconfig' -ErrorAction SilentlyContinue) {
            Sync-OpenPathFirefoxNetworkAutoconfig | Out-Null
        }
        if ((Get-Command -Name 'Sync-OpenPathFirefoxNativeHostUserGuard' -ErrorAction SilentlyContinue) -and
            (Get-Command -Name 'Get-OpenPathFirefoxNativeHostManifestPath' -ErrorAction SilentlyContinue)) {
            $manifestPath = Get-OpenPathFirefoxNativeHostManifestPath
            if ($manifestPath) {
                Sync-OpenPathFirefoxNativeHostUserGuard -ManifestPath $manifestPath | Out-Null
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Firefox managed extension policy refresh failed: $_" -Level WARN
    }

    try {
        $owner = Get-OpenPathPolicyValueOwner -Key $firefoxKey -ValueName 'ExtensionSettings'
        $ownerName = [string]$owner.Owner
        $lastOwner = [string](Get-OpenPathPolicyStoreLastOwner -Key $firefoxKey -ValueName 'ExtensionSettings')
        if ($ownerName -and $ownerName -ne $lastOwner) {
            Set-OpenPathPolicyStoreLastOwner -Key $firefoxKey -ValueName 'ExtensionSettings' -Owner $ownerName | Out-Null
            if ($ownerName -eq 'DomainGpo' -or $ownerName -eq 'Mdm') {
                Write-OpenPathLog "Watchdog: Firefox ExtensionSettings is now managed by $ownerName ($($owner.GpoName)); OpenPath cannot enforce the Firefox extension until the administrator adds the OpenPath entry to that policy" -Level WARN
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Firefox ExtensionSettings owner check failed: $_" -Level WARN
    }
}

function Restore-CheckpointFromWatchdog {
    # rolls back to the most recent stored checkpoint when dns verification fails
    # after rollback: waits for acrylic to settle, then re-verifies resolution and sinkhole
    # returns true only when both checks pass after the rollback
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config,

        [string]$OpenPathRoot = 'C:\OpenPath'
    )

    $whitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'

    $restoreResult = Restore-OpenPathLatestCheckpoint -Config $Config -WhitelistPath $whitelistPath
    if (-not $restoreResult.Success) {
        if ($restoreResult.Error) {
            Write-OpenPathLog "Watchdog: $($restoreResult.Error)" -Level WARN
        }
        else {
            Write-OpenPathLog 'Watchdog: Checkpoint recovery failed for unknown reason' -Level WARN
        }
        return $false
    }

    try {
        Start-Sleep -Seconds 2

        if ((Test-DNSResolution) -and (Test-DNSSinkhole -Domain "this-should-be-blocked-test-12345.com")) {
            Write-OpenPathLog "Watchdog: Checkpoint recovery succeeded from $($restoreResult.CheckpointPath)" -Level WARN
            return $true
        }

        Write-OpenPathLog "Watchdog: Checkpoint recovery did not fully restore DNS behavior" -Level WARN
        return $false
    }
    catch {
        Write-OpenPathLog "Watchdog: Checkpoint recovery failed: $_" -Level ERROR
        return $false
    }
}

. (Join-Path $PSScriptRoot 'EndpointLocks.ps1')
. (Join-Path $PSScriptRoot 'AgentUpdate.Transaction.ps1')
. (Join-Path $PSScriptRoot 'EndpointPolicyState.ps1')
. (Join-Path $PSScriptRoot 'AgentPublicState.ps1')
. (Join-Path $PSScriptRoot 'EndpointHealth.ps1')
. (Join-Path $PSScriptRoot 'EndpointStateReconciler.ps1')
. (Join-Path $PSScriptRoot 'EndpointPosture.ps1')
. (Join-Path $PSScriptRoot 'AppControl.Posture.ps1')
$watchdogGraceLeafPath = Join-Path $PSScriptRoot 'AppControl.Grace.ps1'
if ((Test-Path -LiteralPath $watchdogGraceLeafPath -PathType Leaf) -and
    -not (Get-Command -Name 'Invoke-OpenPathAppGraceEnforcement' -ErrorAction SilentlyContinue)) {
    . $watchdogGraceLeafPath
}
$watchdogPolicySigningPath = Join-Path $PSScriptRoot 'PolicySigning.ps1'
if ((Test-Path -LiteralPath $watchdogPolicySigningPath -PathType Leaf) -and
    -not (Get-Command -Name 'Sync-OpenPathSignedPolicyEnvelope' -ErrorAction SilentlyContinue)) {
    . $watchdogPolicySigningPath
}
$watchdogUserGuardPath = Join-Path $PSScriptRoot 'Browser.NativeHostUserGuard.ps1'
if ((Test-Path -LiteralPath $watchdogUserGuardPath -PathType Leaf) -and
    -not (Get-Command -Name 'Sync-OpenPathFirefoxNativeHostUserGuard' -ErrorAction SilentlyContinue)) {
    . $watchdogUserGuardPath
}
. (Join-Path $PSScriptRoot 'Watchdog.CaptivePortalPolicy.ps1')

if (-not (Get-Command -Name 'Get-OpenPathScheduledTaskCatalog' -ErrorAction SilentlyContinue)) {
    $scheduledTaskCatalogPath = Join-Path $PSScriptRoot 'ScheduledTaskCatalog.ps1'
    if (Test-Path -LiteralPath $scheduledTaskCatalogPath) {
        . $scheduledTaskCatalogPath
    }
}

function ConvertTo-OpenPathWatchdogCanonicalPath {
    # Canonical task-builder paths are compared as full paths. Do not collapse
    # dot segments here: accepting a path that only becomes equal after
    # resolving .. would allow an action outside the installed OpenPath root.
    param(
        [AllowNull()]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return ''
    }

    $normalized = $Path.Trim().Trim('"').Trim("'").Replace('/', '\')
    return $normalized.TrimEnd('\').ToLowerInvariant()
}

function ConvertTo-OpenPathWatchdogPrincipalSid {
    # Resolves a task principal account name to its SID string, or '' when it cannot be resolved.
    param([string]$UserId)

    try {
        return ([System.Security.Principal.NTAccount]$UserId).Translate([System.Security.Principal.SecurityIdentifier]).Value
    }
    catch {
        return ''
    }
}

function Test-OpenPathWatchdogLocalSystemPrincipal {
    # Task Scheduler reports the LocalSystem principal by its display name, which is
    # localized on some Windows languages, so fall back to resolving it to S-1-5-18.
    param([string]$UserId)

    $normalizedUserId = ([string]$UserId).Trim().ToUpperInvariant()
    if ($normalizedUserId -in @('SYSTEM', 'NT AUTHORITY\SYSTEM', 'S-1-5-18')) {
        return $true
    }
    if ([string]::IsNullOrWhiteSpace($normalizedUserId)) {
        return $false
    }

    return ((ConvertTo-OpenPathWatchdogPrincipalSid -UserId ([string]$UserId).Trim()) -eq 'S-1-5-18')
}

function Get-OpenPathWatchdogTaskHealth {
    <#
    .SYNOPSIS
        Observes whether the installed OpenPath watchdog task is runnable.
    .DESCRIPTION
        This helper is deliberately read-only. A task is healthy only when the
        catalog name, exact absolute script path, SYSTEM/Highest principal,
        enabled recurring trigger, and Ready/Running state all agree.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = 'C:\OpenPath'
    )

    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    $present = $false
    $enabled = $false
    $runnable = $false
    $state = ''
    $actionPath = ''
    $expectedActionPath = ''

    $spec = $null
    try {
        if (-not (Get-Command -Name 'Get-OpenPathScheduledTaskSpec' -ErrorAction SilentlyContinue)) {
            throw 'OpenPath scheduled-task catalog is unavailable'
        }
        $spec = Get-OpenPathScheduledTaskSpec -TaskType Watchdog
        if (-not $spec -or [string]::IsNullOrWhiteSpace([string]$spec.Name) -or [string]::IsNullOrWhiteSpace([string]$spec.Script)) {
            throw 'OpenPath watchdog task descriptor is invalid'
        }

        if ($OpenPathRoot -match '^[A-Za-z]:\\|^\\\\') {
            $expectedActionPath = "{0}\{1}" -f $OpenPathRoot.TrimEnd('\'), ([string]$spec.Script).TrimStart('\')
        }
        else {
            $expectedActionPath = Join-Path $OpenPathRoot ([string]$spec.Script)
        }
    }
    catch {
        & $addReasonCode 'watchdog_task_not_runnable'
        return [PSCustomObject][ordered]@{
            Healthy = $false
            ReasonCodes = @($reasonCodes.ToArray())
            Present = $false
            Enabled = $false
            Runnable = $false
            State = $state
            ActionPath = $actionPath
            ExpectedActionPath = $expectedActionPath
        }
    }

    if (-not (Get-Command -Name 'Get-ScheduledTask' -ErrorAction SilentlyContinue)) {
        & $addReasonCode 'watchdog_task_not_runnable'
        return [PSCustomObject][ordered]@{
            Healthy = $false
            ReasonCodes = @($reasonCodes.ToArray())
            Present = $false
            Enabled = $false
            Runnable = $false
            State = $state
            ActionPath = $actionPath
            ExpectedActionPath = $expectedActionPath
        }
    }

    $task = $null
    try {
        $task = Get-ScheduledTask -TaskName ([string]$spec.Name) -ErrorAction SilentlyContinue
    }
    catch {
        $task = $null
    }

    if (-not $task) {
        & $addReasonCode 'watchdog_task_missing'
        return [PSCustomObject][ordered]@{
            Healthy = $false
            ReasonCodes = @($reasonCodes.ToArray())
            Present = $false
            Enabled = $false
            Runnable = $false
            State = $state
            ActionPath = $actionPath
            ExpectedActionPath = $expectedActionPath
        }
    }

    $present = $true
    $state = if ($task.PSObject.Properties['State']) { [string]$task.State } else { '' }
    $taskEnabled = $true
    if ($task.PSObject.Properties['Enabled']) {
        $taskEnabled = [bool]$task.Enabled
    }
    if ($task.PSObject.Properties['Settings'] -and $task.Settings -and $task.Settings.PSObject.Properties['Enabled']) {
        $taskEnabled = $taskEnabled -and [bool]$task.Settings.Enabled
    }

    if ($state -eq 'Disabled' -or -not $taskEnabled) {
        & $addReasonCode 'watchdog_task_disabled'
    }
    $enabled = [bool]($taskEnabled -and $state -ne 'Disabled')

    if ($state -notin @('Ready', 'Running')) {
        if ($state -ne 'Disabled') {
            & $addReasonCode 'watchdog_task_not_runnable'
        }
    }

    $scriptExists = $false
    try {
        $scriptExists = [bool](Test-Path -LiteralPath $expectedActionPath -PathType Leaf)
    }
    catch {
        $scriptExists = $false
    }
    if (-not $scriptExists) {
        & $addReasonCode 'watchdog_task_not_runnable'
    }

    $expectedCanonicalPath = ConvertTo-OpenPathWatchdogCanonicalPath -Path $expectedActionPath
    $actionMatches = $false
    $actions = @()
    if ($task.PSObject.Properties['Actions']) {
        $actions = @($task.Actions)
    }
    elseif ($task.PSObject.Properties['Action']) {
        $actions = @($task.Action)
    }

    foreach ($action in $actions) {
        if (-not $action) { continue }
        $execute = if ($action.PSObject.Properties['Execute']) { [string]$action.Execute } else { '' }
        $arguments = if ($action.PSObject.Properties['Arguments']) {
            [string]$action.Arguments
        }
        elseif ($action.PSObject.Properties['Argument']) {
            [string]$action.Argument
        }
        else {
            ''
        }

        # This is the exact action shape emitted by New-OpenPathTaskAction.
        # Anchoring the expression is important: a string such as
        # `-Command "... -File C:\attacker\..."` is not a -File action.
        $canonicalArgumentMatch = [regex]::Match(
            $arguments,
            '(?is)^\s*-ExecutionPolicy\s+Bypass\s+-WindowStyle\s+Hidden\s+-File\s+(?:"(?<quoted>[^"]+)"|(?<bare>\S+))\s*$'
        )
        $candidate = if ($canonicalArgumentMatch.Success) {
            if ($canonicalArgumentMatch.Groups['quoted'].Success) {
                $canonicalArgumentMatch.Groups['quoted'].Value
            }
            else {
                $canonicalArgumentMatch.Groups['bare'].Value
            }
        }
        else {
            ''
        }

        $actionPath = if ($candidate) { $candidate } else { $actionPath }
        $executeCanonical = ConvertTo-OpenPathWatchdogCanonicalPath -Path $execute
        $trustedExecutables = @('powershell.exe')
        $systemRoots = @(
            [Environment]::GetEnvironmentVariable('SystemRoot'),
            [Environment]::GetEnvironmentVariable('WINDIR')
        ) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Select-Object -Unique
        foreach ($systemRoot in $systemRoots) {
            $trustedExecutables += @(
                "$(([string]$systemRoot).TrimEnd('\'))\System32\WindowsPowerShell\v1.0\powershell.exe",
                "$(([string]$systemRoot).TrimEnd('\'))\SysWOW64\WindowsPowerShell\v1.0\powershell.exe"
            )
        }
        $trustedExecutable = $false
        foreach ($trustedExecutablePath in @($trustedExecutables)) {
            if ($executeCanonical -eq (ConvertTo-OpenPathWatchdogCanonicalPath -Path $trustedExecutablePath)) {
                $trustedExecutable = $true
                break
            }
        }
        if ($trustedExecutable -and $canonicalArgumentMatch.Success -and
            (ConvertTo-OpenPathWatchdogCanonicalPath -Path $candidate) -eq $expectedCanonicalPath) {
            $actionMatches = $true
            break
        }
    }
    if ($actions.Count -ne 1) {
        $actionMatches = $false
    }
    if (-not $actionMatches) {
        & $addReasonCode 'watchdog_task_not_runnable'
    }

    $principalValid = $false
    if ($task.PSObject.Properties['Principal'] -and $task.Principal) {
        $userId = if ($task.Principal.PSObject.Properties['UserId']) { [string]$task.Principal.UserId } else { '' }
        $runLevel = if ($task.Principal.PSObject.Properties['RunLevel']) { [string]$task.Principal.RunLevel } else { '' }
        $principalValid = (Test-OpenPathWatchdogLocalSystemPrincipal -UserId $userId) -and
            $runLevel.Trim().ToLowerInvariant() -eq 'highest'
    }
    if (-not $principalValid) {
        & $addReasonCode 'watchdog_task_not_runnable'
    }

    $recurringTriggerValid = $false
    $triggers = @()
    if ($task.PSObject.Properties['Triggers']) {
        $triggers = @($task.Triggers)
    }
    elseif ($task.PSObject.Properties['Trigger']) {
        $triggers = @($task.Trigger)
    }
    foreach ($trigger in $triggers) {
        if (-not $trigger) { continue }
        if (-not $trigger.PSObject.Properties['Enabled'] -or -not [bool]$trigger.Enabled) { continue }
        $interval = $null
        if ($trigger.PSObject.Properties['Repetition'] -and $trigger.Repetition) {
            if ($trigger.Repetition.PSObject.Properties['Interval']) {
                $interval = $trigger.Repetition.Interval
            }
        }
        if ($null -eq $interval -and $trigger.PSObject.Properties['RepetitionInterval']) {
            $interval = $trigger.RepetitionInterval
        }
        if ($null -eq $interval -or [string]::IsNullOrWhiteSpace([string]$interval)) { continue }
        try {
            $duration = if ($interval -is [TimeSpan]) { $interval } else { [System.Xml.XmlConvert]::ToTimeSpan([string]$interval) }
            if ($duration -gt [TimeSpan]::Zero) {
                $recurringTriggerValid = $true
            }
        }
        catch {
            try {
                if ([TimeSpan]::Parse([string]$interval, [System.Globalization.CultureInfo]::InvariantCulture) -gt [TimeSpan]::Zero) {
                    $recurringTriggerValid = $true
                }
            }
            catch {}
        }
        if (-not $recurringTriggerValid) { continue }

        $endBoundary = if ($trigger.PSObject.Properties['EndBoundary']) { [string]$trigger.EndBoundary } else { '' }
        if (-not [string]::IsNullOrWhiteSpace($endBoundary)) {
            try {
                $parsedEndBoundary = [DateTimeOffset]::Parse($endBoundary, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)
                if ($parsedEndBoundary -le [DateTimeOffset]::UtcNow) {
                    $recurringTriggerValid = $false
                }
            }
            catch {
                $recurringTriggerValid = $false
            }
        }
        if ($recurringTriggerValid) { break }
    }
    if (-not $recurringTriggerValid) {
        & $addReasonCode 'watchdog_task_not_runnable'
    }

    $runnable = $scriptExists -and $actionMatches -and $principalValid -and $recurringTriggerValid -and $enabled -and $state -in @('Ready', 'Running')
    [PSCustomObject][ordered]@{
        Healthy = ($reasonCodes.Count -eq 0)
        ReasonCodes = @($reasonCodes.ToArray())
        Present = $present
        Enabled = $enabled
        Runnable = $runnable
        State = $state
        ActionPath = $actionPath
        ExpectedActionPath = $expectedActionPath
    }
}

function Invoke-OpenPathWatchdogCaptivePortalClose {
    # Closes captive portal mode from the watchdog only while the whitelist update
    # cycle lock is free (taken without waiting and held through the close).
    # Closing restores protected mode, which rebuilds the firewall: on 2026-11-24
    # (pc18) a watchdog close ran in parallel with an update cycle and both removed
    # and re-added every rule, leaving each OpenPath firewall rule twice.
    # Returns the close result, or $null when deferred to the next cycle (the
    # marker is untouched, so the close is retried).
    [CmdletBinding()]
    param(
        [AllowNull()]
        [PSCustomObject]$Config
    )

    $scope = Invoke-OpenPathEndpointLockScope `
        -Lock UpdateCycle `
        -TimeoutMilliseconds 0 `
        -Action { return [bool](Disable-OpenPathCaptivePortalMode -Config $Config) }
    if (-not $scope.Ran) {
        Write-OpenPathLog 'Watchdog: an update cycle is running; deferring the captive portal close to the next cycle' -Level WARN
        return $null
    }
    return $scope.Result
}

function Invoke-OpenPathWatchdogPrechecks {
    # runs before every main watchdog cycle
    # probes the captive portal state and decides whether to enter, refresh, or exit portal mode
    # returns a summary of the current portal observation for use by the caller
    param(
        [AllowNull()]
        [PSCustomObject]$Config,

        [string]$OpenPathRoot = ''
    )

    $enableNonAdminAppControl = [bool](Get-OpenPathAppControlIntent -Config $Config -OpenPathRoot $OpenPathRoot).Required

    $appControlTransitionBlocked = [bool]($Config -and $Config.PSObject.Properties['installState'] -and $Config.installState -eq 'installing')
    if (-not $appControlTransitionBlocked -and $OpenPathRoot -and (Get-Command -Name 'Get-OpenPathAppControlPendingRecovery' -ErrorAction SilentlyContinue)) {
        try { $appControlTransitionBlocked = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot).Count -gt 0 } catch { $appControlTransitionBlocked = $true }
    }
    $groupSyncFailed = $false
    if ($appControlTransitionBlocked) {
        $groupSyncFailed = $true
        Write-OpenPathLog 'Watchdog: AppControl transition is installing or awaiting recovery; group sync is deferred' -Level WARN
    }
    elseif ($enableNonAdminAppControl -and -not (Get-Command -Name 'Sync-OpenPathRestrictedGroup' -ErrorAction SilentlyContinue)) {
        $groupSyncFailed = $true
        Write-OpenPathLog 'Watchdog: OpenPath-Restricted group sync command unavailable' -Level WARN
    }
    elseif ($enableNonAdminAppControl -and (Get-Command -Name 'Sync-OpenPathRestrictedGroup' -ErrorAction SilentlyContinue)) {
        try {
            $groupSynced = [bool](Sync-OpenPathRestrictedGroup -CreateIfMissing $true)
            if (-not $groupSynced) {
                $groupSyncFailed = $true
                Write-OpenPathLog "Watchdog: OpenPath-Restricted group sync failed" -Level WARN
            }
        }
        catch {
            $groupSyncFailed = $true
            Write-OpenPathLog "Watchdog: OpenPath-Restricted group sync failed: $_" -Level WARN
        }
    }

    $portalModeActive = Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore
    $classroomDisabled = $false
    if (Get-Command -Name 'Test-OpenPathCaptivePortalClassroomDisabled' -ErrorAction SilentlyContinue) {
        try { $classroomDisabled = [bool](Test-OpenPathCaptivePortalClassroomDisabled) } catch { $classroomDisabled = $false }
    }
    if ($classroomDisabled) {
        # A disabled classroom is intentionally open. Portal detection, entry and
        # refresh would only re-arm 127.0.0.1 or the firewall, so stop here and
        # clear any marker left by an earlier cycle without restoring protection.
        if ($portalModeActive -and (Get-Command -Name 'Close-OpenPathCaptivePortalForDisabledClassroom' -ErrorAction SilentlyContinue)) {
            try {
                Write-OpenPathLog 'Watchdog: classroom is disabled; closing the captive portal marker without re-arming protection' -Level WARN
                Close-OpenPathCaptivePortalForDisabledClassroom | Out-Null
            }
            catch {
                Write-OpenPathLog "Watchdog: could not close the captive portal marker for a disabled classroom: $_" -Level WARN
            }
        }
        return [PSCustomObject]@{
            PortalModeActive   = $false
            CaptiveState       = 'NoNetwork'
            PortalSince        = $null
            PortalAgeSeconds   = 0
            AuthenticatedCount = 0
            MinimumPortalElapsed = $false
            ShouldExitPortal   = $false
            GroupSyncFailed    = $groupSyncFailed
        }
    }

    $captiveState = 'NoNetwork'
    $proxyState = $null
    if (Get-Command -Name Get-OpenPathDnsProxyState -ErrorAction SilentlyContinue) {
        try { $proxyState = Get-OpenPathDnsProxyState } catch { $proxyState = $null }
    }
    $proxyBlocksPortalDetection = [bool]($proxyState -and [string]$proxyState.State -in @('missing', 'service-down', 'port-conflict'))
    if (Get-Command -Name Test-OpenPathDnsProxyBlocksPortalDetection -ErrorAction SilentlyContinue) {
        $proxyBlocksPortalDetection = [bool](Test-OpenPathDnsProxyBlocksPortalDetection -ProxyState $proxyState)
    }
    if ($proxyBlocksPortalDetection) {
        if ($portalModeActive) {
            Remove-Item -LiteralPath (Join-Path $OpenPathRoot 'data\captive-portal-active.json') -Force -ErrorAction SilentlyContinue
            Clear-OpenPathCaptivePortalPublicState -OpenPathRoot $OpenPathRoot
            Remove-Item -LiteralPath (Join-Path $OpenPathRoot 'data\captive-portal-observation.json') -Force -ErrorAction SilentlyContinue
            $portalModeActive = $false
        }
        $captiveState = 'NoNetwork'
        Write-OpenPathLog "Watchdog: DNS proxy is $($proxyState.State); skipping captive portal detection" -Level WARN
    }
    else {
        try {
            $captiveState = Test-OpenPathCaptivePortalState -TimeoutSec 3
        }
        catch {
            $captiveState = 'NoNetwork'
        }
    }

    $portalObservation = Update-OpenPathCaptivePortalObservation -DetectedState $captiveState
    $activeMarker = if ($portalModeActive) { Get-OpenPathCaptivePortalMarker } else { $null }
    $markerMode = Get-OpenPathCaptivePortalMarkerMode -Marker $activeMarker
    $captivityOutcome = Get-OpenPathWatchdogCaptivePortalPolicyOutcome `
        -PortalModeActive $portalModeActive `
        -MarkerPresent ($null -ne $activeMarker) `
        -MarkerMode $markerMode `
        -CaptiveState $captiveState `
        -ShouldEnterPortal ([bool]$portalObservation.ShouldEnterPortal) `
        -ShouldExitPortal ([bool]$portalObservation.ShouldExitPortal)

    $splitDnsActive = $false
    if (Get-Command -Name 'Test-OpenPathSplitDnsActive' -ErrorAction SilentlyContinue) {
        try { $splitDnsActive = [bool](Test-OpenPathSplitDnsActive) }
        catch { $splitDnsActive = $false }
    }

    if ($splitDnsActive -and $captivityOutcome -eq 'keepLimited') {
        # Stage C2: permanent split DNS already resolves the declared portal
        # domains in protected mode, so autonomous entry into the legacy
        # limited/passthrough lifecycle is redundant (and was the source of the
        # post-auth "stuck unrestricted navigation" bug). Do NOT enter portal
        # mode. If a legacy marker is somehow still active, close it so split DNS
        # owns the portal -- the drift refresh in Invoke-OpenPathWatchdogChecks
        # keeps the third upstream applied.
        if ($portalModeActive) {
            $disabled = Invoke-OpenPathWatchdogCaptivePortalClose -Config $Config
            if ($disabled -eq $false) {
                Write-OpenPathLog 'Watchdog: split DNS active; failed to close a legacy captive portal marker' -Level WARN
            }
        }
        else {
            Write-OpenPathLog 'Watchdog: split DNS active; not entering captive portal mode (declared domains resolve in protected mode)'
        }
    }
    elseif ($captivityOutcome -eq 'closeAuthenticated') {
        $disabled = Invoke-OpenPathWatchdogCaptivePortalClose -Config $Config
        if ($disabled -eq $false) {
            Write-OpenPathLog 'Watchdog: failed to close authenticated captive portal mode; marker preserved' -Level WARN
        }
    }
    elseif ($captivityOutcome -eq 'keepLimited' -and $portalModeActive -and $markerMode -eq 'limited' -and $captiveState -eq 'Portal') {
        $portalRecoveryHosts = @()
        if ($activeMarker -and $activeMarker.PSObject.Properties['allowedHosts']) {
            $portalRecoveryHosts = @($activeMarker.allowedHosts | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
        if ($portalRecoveryHosts.Count -gt 0) {
            Enable-OpenPathCaptivePortalMode -State $captiveState -PortalRecoveryDomains $portalRecoveryHosts | Out-Null
        }
    }
    elseif ($captivityOutcome -eq 'keepLimited') {
        Enable-OpenPathCaptivePortalMode -State $captiveState | Out-Null
    }
    elseif ($captivityOutcome -eq 'restoreProtected') {
        $disabled = Invoke-OpenPathWatchdogCaptivePortalClose -Config $Config
        if ($disabled -eq $false) {
            Write-OpenPathLog 'Watchdog: failed to close authenticated captive portal mode; marker preserved' -Level WARN
        }
    }
    elseif ($captivityOutcome -eq 'unsafeMarker') {
        Write-OpenPathLog 'Watchdog: captive portal mode is active without a readable marker; leaving protected-mode state unchanged' -Level WARN
    }
    elseif ($captivityOutcome -eq 'noAction' -and $portalModeActive -and (Test-OpenPathCaptivePortalMarkerExpired -Marker $activeMarker)) {
        # The per-cycle reads above intentionally use -SkipExpiredRestore (a state
        # read must not have side effects), so without this branch an expired
        # marker would sit in limbo until a native-host request or the update
        # runtime happened to run. Disable is gated by local-posture evidence and
        # is safe to retry every cycle.
        $disabled = Invoke-OpenPathWatchdogCaptivePortalClose -Config $Config
        if ($disabled -eq $false) {
            Write-OpenPathLog 'Watchdog: failed to close expired captive portal marker; marker preserved' -Level WARN
        }
    }

    return [PSCustomObject]@{
        PortalModeActive = (Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore)
        CaptiveState = $captiveState
        PortalSince = $portalObservation.PortalSince
        PortalAgeSeconds = $portalObservation.PortalAgeSeconds
        AuthenticatedCount = $portalObservation.AuthenticatedCount
        MinimumPortalElapsed = $portalObservation.MinimumPortalElapsed
        ShouldExitPortal = $portalObservation.ShouldExitPortal
        GroupSyncFailed = $groupSyncFailed
    }
}

function Test-OpenPathAdapterDnsLoopbackPrimary {
    # returns true only when 127.0.0.1 (the local Acrylic proxy) is the PRIMARY IPv4 DNS
    # server. A loopback entry sitting behind another resolver (e.g. '8.8.8.8','127.0.0.1')
    # lets Windows prefer the non-loopback server and bypass the filter, so it is not primary.
    [CmdletBinding()]
    param([string[]]$ServerAddresses = @())

    $servers = @($ServerAddresses | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($servers.Count -eq 0) { return $false }
    return ($servers[0] -eq '127.0.0.1')
}

function Get-OpenPathActiveIpv4AdaptersMissingLocalDns {
    # returns a list of active ipv4 adapters whose primary ipv4 dns server is not 127.0.0.1
    # used to detect adapters that bypass or deprioritize the local acrylic proxy
    [CmdletBinding()]
    param()

    $activeAdapters = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' })
    $missingAdapters = @()

    foreach ($adapter in $activeAdapters) {
        $interfaceIndex = if ($adapter.PSObject.Properties['ifIndex']) { $adapter.ifIndex } else { $adapter.InterfaceIndex }
        if ($null -eq $interfaceIndex) {
            continue
        }

        $address = Get-DnsClientServerAddress -AddressFamily IPv4 -InterfaceIndex $interfaceIndex -ErrorAction SilentlyContinue
        $serverAddresses = @()
        foreach ($entry in @($address)) {
            $serverAddresses += @($entry.ServerAddresses)
        }

        if (-not (Test-OpenPathAdapterDnsLoopbackPrimary -ServerAddresses $serverAddresses)) {
            $missingAdapters += [PSCustomObject]@{
                Name = [string]$adapter.Name
                InterfaceIndex = $interfaceIndex
            }
        }
    }

    return @($missingAdapters)
}

function Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks {
    # runs every cycle regardless of whether protected-mode checks are skipped
    # when portal mode is active in passthrough, verifies that local dns is still configured
    # closes passthrough automatically when the emergency policy outcome requires it
    param(
        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [bool]$PortalModeActive,

        [string]$CaptiveState = 'Unknown'
    )

    $issues = @()
    $classroomDisabled = $false
    if (Get-Command -Name 'Test-OpenPathCaptivePortalClassroomDisabled' -ErrorAction SilentlyContinue) {
        try { $classroomDisabled = [bool](Test-OpenPathCaptivePortalClassroomDisabled) } catch { $classroomDisabled = $false }
    }
    if ($classroomDisabled) {
        # Nothing to verify or close in an intentionally open classroom beyond
        # clearing the marker; never restore protected mode from this path.
        if ($PortalModeActive -and (Get-Command -Name 'Close-OpenPathCaptivePortalForDisabledClassroom' -ErrorAction SilentlyContinue)) {
            try { Close-OpenPathCaptivePortalForDisabledClassroom | Out-Null } catch { }
        }
        return [PSCustomObject]@{
            Issues = @()
            MarkerMode = ''
            LocalDnsConfigured = $null
        }
    }

    if (-not $PortalModeActive) {
        return [PSCustomObject]@{
            Issues = @()
            MarkerMode = ''
            LocalDnsConfigured = $null
        }
    }

    $marker = Get-OpenPathCaptivePortalMarker
    if (-not $marker) {
        return [PSCustomObject]@{
            Issues = @('Captive portal marker missing while portal mode is active')
            MarkerMode = ''
            LocalDnsConfigured = $null
        }
    }

    $markerMode = Get-OpenPathCaptivePortalMarkerMode -Marker $marker
    if ($markerMode -ne 'passthrough') {
        return [PSCustomObject]@{
            Issues = @()
            MarkerMode = $markerMode
            LocalDnsConfigured = $null
        }
    }

    $adaptersMissingLocalDns = @(Get-OpenPathActiveIpv4AdaptersMissingLocalDns)
    $localDnsConfigured = ($adaptersMissingLocalDns.Count -eq 0)
    $passthroughOutcome = Get-OpenPathWatchdogCaptivePortalPolicyOutcome `
        -PortalModeActive $PortalModeActive `
        -MarkerPresent $true `
        -MarkerMode $markerMode `
        -CaptiveState $CaptiveState `
        -PassthroughLocalDnsConfigured $localDnsConfigured
    if ($passthroughOutcome -eq 'emergencyPassthrough') {
        $disabled = Invoke-OpenPathWatchdogCaptivePortalClose -Config $Config
        if ($disabled -eq $false) {
            Write-OpenPathLog 'Watchdog: failed to close authenticated captive portal mode; marker preserved' -Level WARN
        }
    }

    return [PSCustomObject]@{
        Issues = @($issues)
        MarkerMode = $markerMode
        LocalDnsConfigured = $localDnsConfigured
    }
}

function Invoke-OpenPathWatchdogAppControlHealth {
    <#
        Runs the AppControl/group observation and repair transaction. Findings
        remain local until the final post-repair observation is selected so a
        stale initial reason code cannot make a verified repair look unhealthy.
        The posture leaf owns the intent defaults, the reason-code texts and the
        profile/commit rules; this function only decides whether to repair or
        adopt, and keeps the group findings policy repair cannot fix.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [bool]$GroupSyncFailed = $false
    )

    $intent = Get-OpenPathAppControlIntent -Config $Config -OpenPathRoot $OpenPathRoot
    if (-not $intent.ConfigAvailable) {
        return [pscustomobject]@{
            Healthy = $false
            ReasonCodes = @('configuration_unavailable')
            Issues = @('Configuration unavailable for AppControl checks')
            RecoveryEligibleIssues = @()
        }
    }

    # The channel switch is a rollback mechanism: when it is off (or the PC
    # selected another channel), remove OpenPath's own MDM instances on the
    # next cycle even if no repair is needed. Disabling the boundary retires
    # both channels.
    if (Get-Command -Name 'Test-OpenPathAppControlMdmPolicyPresent' -ErrorAction SilentlyContinue) {
        try {
            $channelDecision = $null
            if (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue) {
                $channelDecision = Get-OpenPathAppControlChannel -Config $Config -OpenPathRoot $OpenPathRoot
            }
            $channelNotMdm = $null -eq $channelDecision -or [string]$channelDecision.Channel -ne 'Mdm'
            if (((-not $intent.Required) -or $channelNotMdm) -and
                [bool](Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot)) {
                if ($intent.Required) {
                    if (Get-Command -Name 'Remove-OpenPathAppControlMdmPolicy' -ErrorAction SilentlyContinue) {
                        Remove-OpenPathAppControlMdmPolicy -OpenPathRoot $OpenPathRoot | Out-Null
                    }
                }
                elseif (Get-Command -Name 'Remove-OpenPathNonAdminAppControl' -ErrorAction SilentlyContinue) {
                    Remove-OpenPathNonAdminAppControl -OpenPathRoot $OpenPathRoot -Confirm:$false | Out-Null
                }
            }
        }
        catch {
            Write-OpenPathLog "Watchdog: could not reconcile the OpenPath AppControl MDM policy with the selected channel: $_" -Level WARN
        }
    }
    if (-not $intent.Required) {
        if (Get-Command -Name 'Remove-OpenPathWindowsInstallerPolicy' -ErrorAction SilentlyContinue) {
            try {
                $msiRemoval = Remove-OpenPathWindowsInstallerPolicy
                if ($msiRemoval -and ($msiRemoval.Removed -or $msiRemoval.Restored)) {
                    Write-OpenPathLog 'Watchdog: removed Windows Installer hardening policy because AppControl is disabled'
                }
            }
            catch {
                Write-OpenPathLog "Watchdog: could not remove Windows Installer hardening policy: $_" -Level WARN
            }
        }
        if (Get-Command -Name 'Remove-OpenPathSafeBootAppControl' -ErrorAction SilentlyContinue) {
            try {
                $safeBootRemoval = Remove-OpenPathSafeBootAppControl -PassThru
                if ($safeBootRemoval -and @($safeBootRemoval.RemovedKeys).Count -gt 0) {
                    Write-OpenPathLog 'Watchdog: removed SafeBoot AppControl keys because AppControl is disabled'
                }
            }
            catch {
                Write-OpenPathLog "Watchdog: could not remove SafeBoot AppControl keys: $_" -Level WARN
            }
        }
        return [pscustomobject]@{
            Healthy = $true
            ReasonCodes = @()
            Issues = @()
            RecoveryEligibleIssues = @()
        }
    }

    $issues = [System.Collections.Generic.List[string]]::new()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $recoveryEligibleIssues = [System.Collections.Generic.List[string]]::new()
    $addCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }
    $addIssue = {
        param([string]$Issue)
        if (-not [string]::IsNullOrWhiteSpace($Issue) -and -not $issues.Contains($Issue)) {
            [void]$issues.Add($Issue)
        }
    }
    $addRecoveryIssue = {
        param([string]$Issue)
        if (-not [string]::IsNullOrWhiteSpace($Issue) -and -not $recoveryEligibleIssues.Contains($Issue)) {
            [void]$recoveryEligibleIssues.Add($Issue)
        }
    }
    $addPosture = {
        param($Posture)
        foreach ($code in @($Posture.ReasonCodes)) { & $addCode ([string]$code) }
        foreach ($issue in @($Posture.Issues)) { & $addIssue ([string]$issue) }
        foreach ($issue in @($Posture.RecoveryEligibleIssues)) { & $addRecoveryIssue ([string]$issue) }
    }

    $groupReconciliationFailed = [bool]$GroupSyncFailed
    $groupExists = $false
    $syncAvailable = [bool](Get-Command -Name 'Sync-OpenPathRestrictedGroup' -ErrorAction SilentlyContinue)
    $transitionBlocked = $false
    $transitionBlockSource = ''
    $pendingRecoveryItems = @()
    if ($intent.InstallState -eq 'installing') {
        $transitionBlocked = $true
        $transitionBlockSource = 'install_in_progress'
    }
    if (-not $transitionBlocked -and (Get-Command -Name 'Get-OpenPathAppControlPendingRecovery' -ErrorAction SilentlyContinue)) {
        try {
            $pendingRecoveryItems = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot)
            if ($pendingRecoveryItems.Count -gt 0 -and
                (Get-Command -Name 'Invoke-OpenPathAppControlRecovery' -ErrorAction SilentlyContinue)) {
                $recovered = [bool](Invoke-OpenPathAppControlRecovery -OpenPathRoot $OpenPathRoot)
                if ($recovered) {
                    $pendingRecoveryItems = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot)
                }
            }
            if ($pendingRecoveryItems.Count -gt 0) {
                $transitionBlocked = $true
                $transitionBlockSource = 'pending_recovery'
            }
        }
        catch {
            $transitionBlocked = $true
            $transitionBlockSource = 'recovery_check_exception'
        }
    }
    if (-not $transitionBlocked -and $intent.Required -and
        (Get-Command -Name 'Test-OpenPathAppControlPendingAgentUpdate' -ErrorAction SilentlyContinue) -and
        (Test-OpenPathAppControlPendingAgentUpdate -OpenPathRoot $OpenPathRoot)) {
        $transitionBlocked = $true
        $transitionBlockSource = 'pending_agent_update'
    }
    if ($transitionBlocked) {
        Write-OpenPathLog "Watchdog: AppControl transition is incomplete (source=$transitionBlockSource)" -Level WARN
        if (@($pendingRecoveryItems).Count -gt 0) {
            foreach ($pendingItem in @($pendingRecoveryItems)) {
                $pendingTransactionId = ''
                $pendingState = ''
                $pendingReasonCodes = @()
                if ($null -ne $pendingItem) {
                    if ($pendingItem.PSObject.Properties['TransactionId']) { $pendingTransactionId = [string]$pendingItem.TransactionId }
                    if ($pendingItem.PSObject.Properties['State']) { $pendingState = [string]$pendingItem.State }
                    if ($pendingItem.PSObject.Properties['ReasonCodes']) {
                        $pendingReasonCodes = @($pendingItem.ReasonCodes | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
                    }
                }
                if ($pendingTransactionId -notmatch '^[A-Za-z0-9._-]+$' -or $pendingTransactionId -in @('.', '..')) { $pendingTransactionId = 'invalid-id' }
                if ($pendingState -notmatch '^[a-z-]+$') { $pendingState = 'unknown' }
                Write-OpenPathLog "Watchdog: AppControl pending recovery transaction=$pendingTransactionId state=$pendingState reasonCodes=$($pendingReasonCodes -join ',')" -Level WARN
            }
        }
        & $addCode 'appcontrol_recovery_required'
        & $addIssue 'AppControl transition is incomplete; repair is deferred'
        & $addRecoveryIssue 'AppControl transition is incomplete'
    }
    if (-not $syncAvailable -or $GroupSyncFailed) {
        $groupReconciliationFailed = $true
        & $addCode 'appcontrol_group_sync_failed'
        & $addIssue 'OpenPath-Restricted group membership reconciliation failed'
        & $addRecoveryIssue 'OpenPath-Restricted group membership reconciliation failed'
    }

    if (Get-Command -Name 'Get-LocalGroup' -ErrorAction SilentlyContinue) {
        try {
            $null = Get-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction Stop
            $groupExists = $true
        }
        catch {
            Write-OpenPathLog 'Watchdog: Required OpenPath-Restricted group missing; attempting recreation' -Level WARN
            $recreated = $false
            if ($syncAvailable -and -not $GroupSyncFailed -and -not $transitionBlocked) {
                try {
                    $recreated = [bool](Sync-OpenPathRestrictedGroup -CreateIfMissing $true)
                }
                catch {
                    $recreated = $false
                }
            }
            if ($recreated) {
                $groupExists = $true
            }
            else {
                & $addCode 'appcontrol_restricted_target_missing'
                & $addIssue 'OpenPath-Restricted local group is absent'
                & $addRecoveryIssue 'OpenPath-Restricted group missing'
                Write-OpenPathLog 'Watchdog: Failed to recreate required OpenPath-Restricted local group' -Level ERROR
            }
        }
    }
    else {
        $groupReconciliationFailed = $true
        & $addCode 'appcontrol_group_sync_failed'
        & $addIssue 'OpenPath-Restricted group membership reconciliation failed'
        & $addRecoveryIssue 'OpenPath-Restricted group membership reconciliation failed'
    }

    if ($groupExists -and $syncAvailable -and -not $GroupSyncFailed -and -not $transitionBlocked) {
        try {
            if (-not [bool](Sync-OpenPathRestrictedGroup -CreateIfMissing $false)) {
                throw 'group synchronization returned false'
            }
        }
        catch {
            $groupReconciliationFailed = $true
            & $addCode 'appcontrol_group_sync_failed'
            & $addIssue 'OpenPath-Restricted group membership reconciliation failed'
            & $addRecoveryIssue 'OpenPath-Restricted group membership reconciliation failed'
            Write-OpenPathLog 'Watchdog: OpenPath-Restricted group membership reconciliation failed' -Level ERROR
        }
    }

    $initialPosture = Get-OpenPathAppControlPosture -Config $Config -OpenPathRoot $OpenPathRoot
    if (-not [string]::IsNullOrWhiteSpace([string]$initialPosture.ObservationError)) {
        Write-OpenPathLog 'Watchdog: structured AppControl health check unavailable' -Level WARN
    }
    & $addPosture $initialPosture
    if ($initialPosture.ProfileMismatch) {
        Write-OpenPathLog "Watchdog: AppControl active profile '$($intent.ActiveProfile)' does not match configured profile '$($intent.Profile)'" -Level WARN
    }
    if ($initialPosture.Uncommitted) {
        Write-OpenPathLog 'Watchdog: AppControl commit state is not durably committed' -Level WARN
    }

    $postRepairPosture = $null
    if ($initialPosture.NeedsRepair -and -not $transitionBlocked) {
        Write-OpenPathLog "Watchdog: AppControl is not active or uncommitted in $($intent.Mode) mode; attempting repair" -Level WARN
        if ($OpenPathRoot -match '^[A-Za-z]:' -or $OpenPathRoot -match '^[\\/]{2}') {
            $repairDiagnosticPath = $OpenPathRoot.TrimEnd('\', '/') + '\data\appcontrol-watchdog-repair-diagnostic.json'
        }
        else {
            $repairDiagnosticPath = Join-Path (Join-Path $OpenPathRoot 'data') 'appcontrol-watchdog-repair-diagnostic.json'
        }
        Remove-Item -LiteralPath $repairDiagnosticPath -Force -ErrorAction SilentlyContinue
        $repairResult = $false
        $repairCommand = Get-Command -Name 'Set-OpenPathNonAdminAppControl' -ErrorAction SilentlyContinue
        if ($repairCommand) {
            try {
                $repairParams = @{
                    OpenPathRoot        = $OpenPathRoot
                    Mode                = $intent.Mode
                    ApprovedBrowsers    = $intent.ApprovedBrowsers
                    Profile             = $intent.Profile
                    ApplicationCatalog  = $intent.ApplicationCatalog
                    ClassroomApplications = @($intent.ClassroomApplications)
                }
                if ($repairCommand.Parameters -and $repairCommand.Parameters.ContainsKey('DiagnosticStatusPath')) {
                    $repairParams['DiagnosticStatusPath'] = $repairDiagnosticPath
                }
                if ($repairCommand.Parameters -and $repairCommand.Parameters.ContainsKey('EnforceMsiRules')) {
                    $repairParams['EnforceMsiRules'] = [bool]$intent.MsiRulesEnabled
                }
                if ($repairCommand.Parameters -and $repairCommand.Parameters.ContainsKey('EnforceDllRules')) {
                    $repairParams['EnforceDllRules'] = [bool]$intent.DllRulesEnabled
                }
                $repairResult = [bool](Set-OpenPathNonAdminAppControl @repairParams)
            }
            catch {
                $repairResult = $false
                Write-OpenPathLog 'Watchdog: Exception during AppControl repair' -Level ERROR
            }
        }

        if (-not $repairResult) {
            & $addCode 'appcontrol_repair_failed'
            & $addIssue "AppControl repair failed; policy is not active in $($intent.Mode) mode"
            & $addRecoveryIssue 'AppControl repair failed'
            Write-OpenPathLog "Watchdog: AppControl repair failed; effective policy is not active in $($intent.Mode) mode" -Level ERROR
            if (Test-Path -LiteralPath $repairDiagnosticPath -PathType Leaf) {
                try {
                    $repairDiagnostic = Get-Content -LiteralPath $repairDiagnosticPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    $repairSubstep = ''
                    $repairReasonCodes = @()
                    $rollbackAttemptedValue = $null
                    $rollbackSucceededValue = $null
                    foreach ($property in @($repairDiagnostic.PSObject.Properties)) {
                        switch -Regex ($property.Name) {
                            '^(?i)Substep$' { $repairSubstep = [string]$property.Value }
                            '^(?i)ReasonCodes$' { $repairReasonCodes = @($property.Value) }
                            '^(?i)(Internal)?RollbackAttempted$' { $rollbackAttemptedValue = $property.Value }
                            '^(?i)(Internal)?RollbackSucceeded$' { $rollbackSucceededValue = $property.Value }
                        }
                    }
                    if ($repairSubstep -notmatch '^[A-Za-z0-9._-]+$') { $repairSubstep = 'not-observed' }
                    $repairReasonCodes = @($repairReasonCodes | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
                    $normalizeRollbackFlag = {
                        param($Value)
                        if ($null -eq $Value) { return 'not-observed' }
                        if ($Value -is [bool]) { return [string]$Value }
                        $text = [string]$Value
                        if ($text -eq 'not-observed') { return $text }
                        if ($text -match '^(?i)(true|false)$') { return [string]([bool]::Parse($text)) }
                        return 'not-observed'
                    }
                    $rollbackAttemptedText = & $normalizeRollbackFlag $rollbackAttemptedValue
                    $rollbackSucceededText = & $normalizeRollbackFlag $rollbackSucceededValue
                    Write-OpenPathLog "Watchdog: AppControl repair diagnostic substep=$repairSubstep reasonCodes=$($repairReasonCodes -join ',') rollbackAttempted=$rollbackAttemptedText rollbackSucceeded=$rollbackSucceededText" -Level ERROR
                }
                catch { }
            }
        }
        else {
            $postRepairPosture = Get-OpenPathAppControlPosture -Config $Config -OpenPathRoot $OpenPathRoot

            # A successful repair changes the authoritative observation. Clear
            # the initial AppControl findings as a collection, then retain only
            # the post-repair result; the in-memory config still carries the
            # pre-commit state, so mismatch and uncommitted survive here.
            $reasonCodes.Clear()
            $issues.Clear()
            $recoveryEligibleIssues.Clear()
            & $addPosture $postRepairPosture
            if (-not $postRepairPosture.BoundaryHealthy) {
                & $addCode 'appcontrol_repair_unverified'
                & $addIssue 'AppControl effective policy could not be verified after repair'
                & $addRecoveryIssue 'AppControl effective policy invalid'
                Write-OpenPathLog "Watchdog: AppControl repair reported success but effective policy is invalid in $($intent.Mode) mode" -Level ERROR
            }
            else {
                Remove-Item -LiteralPath $repairDiagnosticPath -Force -ErrorAction SilentlyContinue
                Write-OpenPathLog "Watchdog: AppControl repair verified in $($intent.Mode) mode"
            }
        }
    }

    $finalPosture = if ($initialPosture.NeedsRepair) { $postRepairPosture } else { $initialPosture }
    $finalBoundaryHealthy = [bool]($null -ne $finalPosture -and $finalPosture.BoundaryHealthy)
    $finalObservationPresent = [bool]($null -ne $finalPosture -and $null -ne $finalPosture.Observation)
    if ($finalBoundaryHealthy -and $finalObservationPresent -and $groupExists -and -not $groupReconciliationFailed -and $initialPosture.NeedsCommit) {
        try {
            if (-not (Get-Command -Name 'Set-OpenPathAppControlCommittedConfig' -ErrorAction SilentlyContinue)) {
                throw 'appcontrol_commit_writer_unavailable'
            }
            Set-OpenPathAppControlCommittedConfig -OpenPathRoot $OpenPathRoot -Profile $intent.Profile -Mode $intent.Mode -Config $Config
            $reasonCodes.Clear()
            $issues.Clear()
            $recoveryEligibleIssues.Clear()
            Write-OpenPathLog 'Watchdog: AppControl converged and committed to config.json'
        }
        catch {
            $adoptionFailure = [string]$_.Exception.Message
            Write-OpenPathLog 'Watchdog: Failed to persist AppControl commit state' -Level WARN
            Write-OpenPathLog "Watchdog: AppControl adoption failed (reason=$adoptionFailure)" -Level WARN
            & $addCode 'appcontrol_commit_persist_failed'
            & $addIssue 'AppControl commit state persistence failed'
            & $addRecoveryIssue 'AppControl commit state persistence failed'
        }
    }

    # Policy repair cannot repair or erase a failed membership reconciliation.
    # Add these independent findings after selecting the final policy snapshot.
    if ($groupReconciliationFailed) {
        & $addCode 'appcontrol_group_sync_failed'
        if (Get-Command -Name 'Get-OpenPathRestrictedGroupSyncReasonCode' -ErrorAction SilentlyContinue) {
            $groupSyncReasonCode = [string](Get-OpenPathRestrictedGroupSyncReasonCode)
            if ($groupSyncReasonCode) { & $addCode $groupSyncReasonCode }
        }
        & $addIssue 'OpenPath-Restricted group membership reconciliation failed'
        & $addRecoveryIssue 'OpenPath-Restricted group membership reconciliation failed'
    }
    if (-not $groupExists) {
        & $addCode 'appcontrol_restricted_target_missing'
        & $addIssue 'OpenPath-Restricted local group is absent'
        & $addRecoveryIssue 'OpenPath-Restricted group missing'
    }
    if (-not $transitionBlocked -and (Get-Command -Name 'Sync-OpenPathWindowsInstallerPolicy' -ErrorAction SilentlyContinue)) {
        try {
            $msiSync = Sync-OpenPathWindowsInstallerPolicy -Mode $intent.Mode -PassThru
            if ($msiSync -and $msiSync.Changed) {
                Write-OpenPathLog "Watchdog: synchronized Windows Installer hardening policy in $($intent.Mode) mode"
            }
        }
        catch {
            Write-OpenPathLog "Watchdog: Windows Installer hardening policy sync failed: $_" -Level WARN
        }
    }
    if (-not $transitionBlocked -and (Get-Command -Name 'Sync-OpenPathSafeBootAppControl' -ErrorAction SilentlyContinue)) {
        try {
            $safeBootSync = Sync-OpenPathSafeBootAppControl -Config $Config -PassThru
            if ($safeBootSync -and $safeBootSync.Changed) {
                Write-OpenPathLog 'Watchdog: synchronized SafeBoot AppControl keys'
            }
        }
        catch {
            Write-OpenPathLog "Watchdog: SafeBoot AppControl sync failed: $_" -Level WARN
        }
    }
    $informationalCodes = @(Get-OpenPathAppControlInformationalReasonCodes)
    $blockingReasonCodeCount = @($reasonCodes | Where-Object { $informationalCodes -notcontains [string]$_ }).Count
    return [PSCustomObject]@{
        Issues = @($issues.ToArray())
        ReasonCodes = @($reasonCodes.ToArray())
        RecoveryEligibleIssues = @($recoveryEligibleIssues.ToArray())
        Healthy = [bool]($finalBoundaryHealthy -and $groupExists -and -not $groupReconciliationFailed -and $blockingReasonCodeCount -eq 0)
    }
}

function Invoke-OpenPathWatchdogPendingUpdateFinalization {
    <#
    .SYNOPSIS
        Finishes a committed journal, or starts the updater that owns it
    .DESCRIPTION
        Finalization re-registers the scheduled tasks, including this watchdog.
        Normally it runs in the AgentUpdate task process. When an operator has
        disabled that task (for example, updates arrive over SSE), the watchdog
        runs the same Complete-OpenPathAgentUpdateFinalization path itself under
        the shared update lock, so a committed journal does not wait for an SSE
        reconnect. The task state is only read, never enabled or changed. A
        committed journal is retried after ten minutes while it has fewer than
        three finalization attempts; from the third attempt on it is retried
        once a day. A free update lock means the update task should finish it.
        A start or finalization failure is reported with one stable reason code.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow,
        [int]$StaleMinutes = 10,
        [int]$LongRetryMinutes = 1440
    )

    $journalPath = [System.IO.Path]::Combine($OpenPathRoot, 'data', 'agent-update', 'update-journal.json')
    $result = [PSCustomObject]@{
        JournalPresent = $false
        RetryStarted   = $false
        Finalized      = $false
        ReasonCode     = ''
        Message        = ''
    }

    $journalRead = Read-OpenPathAgentUpdateJournal -Path $journalPath
    if (-not $journalRead.Present) {
        return $result
    }
    $result.JournalPresent = $true
    if (-not $journalRead.Readable) {
        return $result
    }
    $journal = $journalRead.Journal
    $hasMarker = [bool](Test-OpenPathAgentUpdateCommitEvidence -Journal $journal)
    if ($journalRead.Phase -ne 'committed' -and -not $hasMarker) {
        return $result
    }
    if (-not (Test-OpenPathAgentUpdateFinalizationRetryDue -Journal $journal -JournalPath $journalPath -Now $Now -StaleMinutes $StaleMinutes -LongRetryMinutes $LongRetryMinutes)) {
        return $result
    }

    if (-not (Get-Command -Name 'Enter-OpenPathAgentUpdateLock' -ErrorAction SilentlyContinue)) {
        return $result
    }
    if (-not (Get-Command -Name 'Get-OpenPathScheduledTaskCatalog' -ErrorAction SilentlyContinue)) {
        $result.ReasonCode = 'self_update_finalization_retry_failed'
        $result.Message = 'Could not resolve the AgentUpdate task name: the scheduled task catalog is unavailable'
        return $result
    }

    $taskName = ''
    try {
        $taskName = [string](Get-OpenPathScheduledTaskCatalog).Tasks.AgentUpdate.Name
    }
    catch {
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($taskName)) {
        $result.ReasonCode = 'self_update_finalization_retry_failed'
        $result.Message = 'Could not resolve the AgentUpdate task name from the scheduled task catalog'
        return $result
    }

    $lock = Enter-OpenPathAgentUpdateLock -TimeoutMilliseconds 0
    if (-not $lock.Acquired) {
        return $result
    }

    try {
        # Another process may have finished or replaced the journal while this
        # pass waited for the lock. Re-read it under the lock and finalize only
        # a journal that still has commit evidence.
        $journalRead = Read-OpenPathAgentUpdateJournal -Path $journalPath
        $journal = if ($journalRead.Readable) { $journalRead.Journal } else { $null }
        $journalStillCommitted = $false
        if ($journal) {
            $journalStillCommitted = [bool](Test-OpenPathAgentUpdateCommitEvidence -Journal $journal)
        }
        if (-not $journalStillCommitted) {
            return $result
        }

        # An operator may disable the AgentUpdate task while updates arrive
        # over SSE. Starting a disabled task fails on every pass, so read its
        # state (never change it) and run the same finalization helper here when
        # that is the case. Holding the lock is safe: the helper does not take
        # it again, and it is reentrant in this same thread anyway.
        $taskDisabled = $false
        if (Get-Command -Name 'Get-ScheduledTask' -ErrorAction SilentlyContinue) {
            $task = $null
            try {
                $task = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
            }
            catch {
                $task = $null
            }
            if ($task) {
                $taskState = if ($task.PSObject.Properties['State']) { [string]$task.State } else { '' }
                $taskEnabled = $true
                if ($task.PSObject.Properties['Enabled']) {
                    $taskEnabled = [bool]$task.Enabled
                }
                if ($task.PSObject.Properties['Settings'] -and
                    $task.Settings -and
                    $task.Settings.PSObject.Properties['Enabled']) {
                    $taskEnabled = $taskEnabled -and [bool]$task.Settings.Enabled
                }
                $taskDisabled = ($taskState -eq 'Disabled' -or -not $taskEnabled)
            }
        }

        if ($taskDisabled) {
            if (-not (Get-Command -Name 'Complete-OpenPathAgentUpdateFinalization' -ErrorAction SilentlyContinue)) {
                $result.ReasonCode = 'self_update_finalization_task_disabled'
                $result.Message = "The $taskName task is disabled and this process cannot finish the committed update"
                return $result
            }
            try {
                # The finalization restores protected mode and restarts resident
                # processes, so it needs the update cycle lock too. If a cycle owns
                # it, leave the journal untouched and retry on the next pass.
                $finalizationScope = Invoke-OpenPathEndpointLockScope `
                    -Lock UpdateCycle `
                    -TimeoutMilliseconds 0 `
                    -Action {
                        return Complete-OpenPathAgentUpdateFinalization -OpenPathRoot $OpenPathRoot -Journal $journal -UpdateCycleLockTimeoutMilliseconds 0
                    }
                if (-not $finalizationScope.Ran) {
                    return $result
                }
                $finalization = $finalizationScope.Result
            }
            catch {
                $result.ReasonCode = 'self_update_finalization_failed'
                $result.Message = "The disabled $taskName task left finalization to the watchdog, which failed: $_"
                return $result
            }
            if (-not $finalization -or -not $finalization.Success) {
                $detail = if ($finalization -and $finalization.Message) {
                    [string]$finalization.Message
                }
                else {
                    'finalization did not report success'
                }
                $result.ReasonCode = 'self_update_finalization_failed'
                $result.Message = "The disabled $taskName task left finalization to the watchdog, which failed: $detail"
                return $result
            }
            $result.Finalized = $true
            return $result
        }

        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        $result.RetryStarted = $true
        return $result
    }
    catch {
        $result.ReasonCode = 'self_update_finalization_retry_failed'
        $result.Message = "Could not start $taskName to finish a committed update: $_"
        return $result
    }
    finally {
        Exit-OpenPathAgentUpdateLock -Lock $lock
    }
}

function Get-OpenPathWatchdogUnfinishedUpdateReason {
    <#
    .SYNOPSIS
        Names the record that makes the installed tree untrusted, if any
    #>
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $updateRoot = [System.IO.Path]::Combine($OpenPathRoot, 'data', 'agent-update')
    $journalPath = [System.IO.Path]::Combine($updateRoot, 'update-journal.json')
    if (Test-Path -LiteralPath $journalPath) {
        return 'journal'
    }

    $statePath = [System.IO.Path]::Combine($updateRoot, 'recovery-state.json')
    if (Test-Path -LiteralPath $statePath) {
        return 'blocked'
    }

    $backupsRoot = [System.IO.Path]::Combine($updateRoot, 'backups')
    if (Test-Path -LiteralPath $backupsRoot) {
        $intent = Get-ChildItem -LiteralPath $backupsRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'journal-intent.json') -PathType Leaf } |
            Select-Object -First 1
        if ($intent) {
            return 'unfinished-run'
        }
    }

    return ''
}

function Invoke-OpenPathWatchdogBlockedUpdateRepair {
    <#
    .SYNOPSIS
        Starts the AgentUpdate task for a blocked recovery state under its bound
    .DESCRIPTION
        The watchdog never repairs the tree itself. It only starts the updater
        process, which owns the repair bound and the manifest convergence. A
        start failure is reported with one stable reason code.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow,
        [int]$RetryMinutes = 10,
        [int]$LongRetryMinutes = 1440
    )

    $result = [PSCustomObject]@{
        StatePresent = $false
        RetryStarted = $false
        ReasonCode   = ''
        Message      = ''
    }

    if (-not (Get-Command -Name 'Read-OpenPathAgentUpdateRecoveryState' -ErrorAction SilentlyContinue) -or
        -not (Get-Command -Name 'Test-OpenPathAgentUpdateRecoveryBlocked' -ErrorAction SilentlyContinue)) {
        return $result
    }

    $state = Read-OpenPathAgentUpdateRecoveryState -OpenPathRoot $OpenPathRoot
    if (-not $state) {
        return $result
    }
    $result.StatePresent = $true
    if (-not (Test-OpenPathAgentUpdateRecoveryBlocked -State $state)) {
        return $result
    }

    $attempts = 0
    if ($state.PSObject.Properties['repairAttempts']) {
        try { $attempts = [int]$state.repairAttempts } catch { $attempts = 0 }
    }
    $lastRepairAt = [DateTimeOffset]::MinValue
    if ($state.PSObject.Properties['lastRepairAt'] -and $null -ne $state.lastRepairAt) {
        $value = $state.lastRepairAt
        if ($value -is [DateTimeOffset]) {
            $lastRepairAt = [DateTimeOffset]$value
        }
        elseif ($value -is [DateTime]) {
            $lastRepairAt = [DateTimeOffset]$value
        }
        elseif (-not [string]::IsNullOrWhiteSpace([string]$value)) {
            $parsed = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse(
                    [string]$value,
                    [Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::RoundtripKind,
                    [ref]$parsed)) {
                $lastRepairAt = $parsed
            }
        }
    }

    $requiredMinutes = if ($attempts -ge 3) { $LongRetryMinutes } else { $RetryMinutes }
    if ($lastRepairAt -ne [DateTimeOffset]::MinValue) {
        $toleranceSeconds = 5
        if ($null -ne $script:OpenPathAgentUpdateRepairClockSkewToleranceSeconds) {
            $toleranceSeconds = [double]$script:OpenPathAgentUpdateRepairClockSkewToleranceSeconds
        }
        $waitedMinutes = ($Now - $lastRepairAt).TotalMinutes
        if ($waitedMinutes -lt 0) {
            if ($waitedMinutes -lt -($toleranceSeconds / 60)) {
                # The last repair is ahead of this clock: the clock moved
                # backwards. Treat the wait as elapsed, as the updater does.
                $waitedMinutes = [double]::PositiveInfinity
            }
            else {
                # Small timestamp rounding or clock slew starts the wait now.
                $waitedMinutes = 0
            }
        }
        if ($waitedMinutes -lt $requiredMinutes) {
            return $result
        }
    }

    if (-not (Get-Command -Name 'Enter-OpenPathAgentUpdateLock' -ErrorAction SilentlyContinue)) {
        return $result
    }
    if (-not (Get-Command -Name 'Get-OpenPathScheduledTaskCatalog' -ErrorAction SilentlyContinue)) {
        $result.ReasonCode = 'self_update_repair_failed'
        $result.Message = 'Could not resolve the AgentUpdate task name: the scheduled task catalog is unavailable'
        return $result
    }

    $taskName = ''
    try {
        $taskName = [string](Get-OpenPathScheduledTaskCatalog).Tasks.AgentUpdate.Name
    }
    catch {
        return $result
    }
    if ([string]::IsNullOrWhiteSpace($taskName)) {
        $result.ReasonCode = 'self_update_repair_failed'
        $result.Message = 'Could not resolve the AgentUpdate task name from the scheduled task catalog'
        return $result
    }

    $lock = Enter-OpenPathAgentUpdateLock -TimeoutMilliseconds 0
    if (-not $lock.Acquired) {
        return $result
    }

    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        $result.RetryStarted = $true
        return $result
    }
    catch {
        $result.ReasonCode = 'self_update_repair_failed'
        $result.Message = "Could not start $taskName to repair a blocked update: $_"
        return $result
    }
    finally {
        Exit-OpenPathAgentUpdateLock -Lock $lock
    }
}

function New-OpenPathWatchdogStageResult {
    # one result shape for every watchdog check stage
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]]$Issues = @(),

        [AllowEmptyCollection()]
        [string[]]$ReasonCodes = @(),

        [AllowEmptyCollection()]
        [string[]]$RecoveryEligibleIssues = @(),

        [AllowNull()]
        [hashtable]$Facts = @{}
    )

    return [PSCustomObject]@{
        Issues = @($Issues)
        ReasonCodes = @($ReasonCodes)
        RecoveryEligibleIssues = @($RecoveryEligibleIssues)
        Facts = $Facts
    }
}

function Add-OpenPathWatchdogStageResult {
    # merges a stage result into the cycle accumulators; reason codes stay unique
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$StageResult,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$Issues,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$ReasonCodes,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[string]]$RecoveryEligibleIssues,

        [Parameter(Mandatory = $true)]
        [hashtable]$Facts
    )

    foreach ($issue in @($StageResult.Issues)) {
        [void]$Issues.Add([string]$issue)
    }
    foreach ($code in @($StageResult.ReasonCodes)) {
        $text = [string]$code
        if (-not [string]::IsNullOrWhiteSpace($text) -and -not $ReasonCodes.Contains($text)) {
            [void]$ReasonCodes.Add($text)
        }
    }
    foreach ($issue in @($StageResult.RecoveryEligibleIssues)) {
        [void]$RecoveryEligibleIssues.Add([string]$issue)
    }
    foreach ($key in @($StageResult.Facts.Keys)) {
        $Facts[$key] = $StageResult.Facts[$key]
    }
}

function Invoke-OpenPathWatchdogEgressFloorInvariantStage {
    # safety invariant, deliberately outside the protected-mode and whitelist gates
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $issues = @()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    try {
        # Safety invariant, deliberately OUTSIDE the protected-mode/whitelist gate and
        # before the network-dependent DNS/repair checks: the floor does not depend on
        # the whitelist, and Block without an effective non-student Allow cuts every
        # user's egress (portal mode and DNS fail-open included). Running it first also
        # repairs the floor before a DNS repair path can block on missing connectivity.
        # It never calls DNS, Acrylic or whitelist policy code.
        $egressFloorInvariant = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config $Config -OpenPathRoot $OpenPathRoot
        if ($egressFloorInvariant -and $egressFloorInvariant.PSObject.Properties['ReasonCode'] -and $egressFloorInvariant.ReasonCode) {
            & $addReasonCode ([string]$egressFloorInvariant.ReasonCode)
            if ($egressFloorInvariant.PSObject.Properties['Issue'] -and $egressFloorInvariant.Issue) {
                $issues += [string]$egressFloorInvariant.Issue
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking the outbound egress floor invariant: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -ReasonCodes $reasonCodes.ToArray()
}

function Invoke-OpenPathWatchdogTaskHealthStage {
    # reports the scheduled watchdog task's own readiness
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $issues = @()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    try {
        $watchdogTaskHealth = Get-OpenPathWatchdogTaskHealth -OpenPathRoot $OpenPathRoot
    }
    catch {
        $watchdogTaskHealth = [PSCustomObject]@{
            Healthy = $false
            ReasonCodes = @('watchdog_task_not_runnable')
            Present = $false
            Enabled = $false
            Runnable = $false
        }
    }
    foreach ($code in @($watchdogTaskHealth.ReasonCodes)) {
        & $addReasonCode ([string]$code)
        $issues += switch ([string]$code) {
            'watchdog_task_missing' { 'OpenPath-Watchdog task is missing'; break }
            'watchdog_task_disabled' { 'OpenPath-Watchdog task is disabled'; break }
            'watchdog_task_not_runnable' { 'OpenPath-Watchdog task is not runnable'; break }
            default { 'OpenPath-Watchdog task health is unavailable'; break }
        }
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -ReasonCodes $reasonCodes.ToArray()
}

function New-OpenPathWatchdogRepairContext {
    # One immutable set of facts the protected-mode repair uses both for its
    # first decision and for the re-check under the update cycle lock.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$LocalWhitelistPath,

        [Parameter(Mandatory = $true)]
        [bool]$PortalModeActive,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$StaleFailsafeStatePath,

        [AllowNull()]
        [object]$FailureModeState
    )

    return [PSCustomObject]@{
        Config                 = $Config
        LocalWhitelistPath     = $LocalWhitelistPath
        PortalModeActive       = $PortalModeActive
        StaleFailsafeStatePath = $StaleFailsafeStatePath
        FailureModeState       = $FailureModeState
    }
}

function Invoke-OpenPathWatchdogProtectedModeRepair {
    # Runs one protected-mode repair plan only while the update cycle lock is
    # free. Re-reads the whitelist and policy under the lock so a classroom
    # disabled while the watchdog checks ran never gets protection restored.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$RepairPlan,

        [Parameter(Mandatory = $true)]
        [object]$Context
    )

    $scope = Invoke-OpenPathEndpointLockScope `
        -Lock UpdateCycle `
        -TimeoutMilliseconds 0 `
        -Recheck {
            $currentSections = Get-OpenPathWhitelistSectionsFromFile -Path $Context.LocalWhitelistPath
            $currentPolicy = Get-OpenPathEndpointPolicyState `
                -WhitelistSections $currentSections `
                -PortalModeActive:$Context.PortalModeActive `
                -StaleFailsafeActive:([bool](Read-OpenPathStaleFailsafeState -Path $Context.StaleFailsafeStatePath).Active) `
                -FailureModeState $Context.FailureModeState
            if (-not $currentPolicy.ProtectedModeEligible) {
                return 'protection_no_longer_applies'
            }
            return ''
        } `
        -Action {
            Invoke-OpenPathEndpointStateRepairPlan -Plan $RepairPlan -Config $Context.Config | Out-Null
        }

    if (-not $scope.Ran) {
        $actions = @($RepairPlan.Actions) -join ', '
        if ($scope.Outcome -eq 'ineligible') {
            Write-OpenPathLog "Watchdog: protection no longer applies (classroom disabled or portal mode since this cycle began); skipping protected-mode repair ($actions)" -Level WARN
        }
        else {
            Write-OpenPathLog "Watchdog: an update cycle is running; skipping protected-mode repair ($actions) this cycle" -Level WARN
        }
    }

    return [PSCustomObject]@{
        Ran    = [bool]$scope.Ran
        Reason = [string]$scope.Reason
    }
}

function Invoke-OpenPathWatchdogPolicyStateStage {
    # reads the failure-mode marker, the local whitelist and the fail-open posture,
    # and publishes the policy facts every later stage depends on
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [bool]$PortalModeActive,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$StaleFailsafeStatePath
    )

    $issues = @()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    $failureModeState = $null
    if (Get-Command -Name Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue) {
        try {
            $failureModeState = Read-OpenPathDnsFailureModeState -OpenPathRoot $OpenPathRoot
        }
        catch {
            $failureModeState = $null
        }
    }
    $failureModeActive = [bool]($failureModeState -and [string]$failureModeState.mode -in @('protected', 'open'))
    $failureModeOpenActive = [bool]($failureModeState -and [string]$failureModeState.mode -eq 'open')
    $localWhitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
    $localWhitelistSections = $null
    $policyState = Get-OpenPathEndpointPolicyState -PortalModeActive:$PortalModeActive -FailureModeState $failureModeState

    try {
        $localWhitelistSections = Get-OpenPathWhitelistSectionsFromFile -Path $localWhitelistPath
        $staleFailsafeCurrentlyActive = [bool](Read-OpenPathStaleFailsafeState -Path $StaleFailsafeStatePath).Active
        $policyState = Get-OpenPathEndpointPolicyState `
            -WhitelistSections $localWhitelistSections `
            -PortalModeActive:$PortalModeActive `
            -StaleFailsafeActive:$staleFailsafeCurrentlyActive `
            -FailureModeState $failureModeState
        if ($policyState.FailOpenActive) {
            Write-OpenPathLog "Watchdog: local fail-open whitelist marker active; skipping protected-mode DNS/firewall recovery" -Level WARN
            # An open classroom must not stay protected: repair it after two
            # consecutive cycles with findings. Never during portal mode, a DNS
            # failure mode or the stale-whitelist fail-safe (which re-arms protection
            # on purpose).
            if (-not $PortalModeActive -and -not $failureModeActive -and -not $policyState.StaleFailsafeActive) {
                try {
                    $reopen = Invoke-OpenPathOpenClassroomPostureRepair -Config $Config -OpenPathRoot $OpenPathRoot
                    if ($reopen -and $reopen.Repaired) {
                        & $addReasonCode 'open_classroom_reopened'
                    }
                }
                catch {
                    Write-OpenPathLog "Watchdog: Open-classroom posture repair failed: $_" -Level WARN
                }
            }
            else {
                try { Clear-OpenPathOpenClassroomPostureState -OpenPathRoot $OpenPathRoot } catch { }
            }
        }
        else {
            # Not an open classroom: a streak recorded earlier must not carry over.
            try { Clear-OpenPathOpenClassroomPostureState -OpenPathRoot $OpenPathRoot } catch { }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error reading local whitelist state: $_" -Level WARN
    }

    $shouldRunProtectedModeChecks = [bool]$policyState.ProtectedModeEligible

    # The checks below take tens of seconds, and the protected-mode decision above is
    # from the start of this cycle. If the classroom was disabled meanwhile, or an
    # update cycle is applying a new whitelist right now, a repair would undo it:
    # on 2026-11-20 a watchdog restored local DNS 3 s after a disable had restored
    # the network DNS, leaving open-classroom PCs without browsing for 5-10 min, and
    # rebuilt the firewall in parallel with the enabling cycle (duplicate rules).
    # Every repairing stage gets this context, and the repair re-reads the whitelist
    # and policy under the update cycle lock before it acts.
    $repairContext = New-OpenPathWatchdogRepairContext `
        -Config $Config `
        -LocalWhitelistPath $localWhitelistPath `
        -PortalModeActive $PortalModeActive `
        -StaleFailsafeStatePath $StaleFailsafeStatePath `
        -FailureModeState $failureModeState
    $shouldRunDnsProxyChecks = [bool]($shouldRunProtectedModeChecks -or $failureModeActive)

    return New-OpenPathWatchdogStageResult `
        -Issues $issues `
        -ReasonCodes $reasonCodes.ToArray() `
        -Facts @{
            PolicyState = $policyState
            WhitelistSections = $localWhitelistSections
            FailureModeState = $failureModeState
            FailureModeActive = $failureModeActive
            FailureModeOpenActive = $failureModeOpenActive
            ShouldRunProtectedModeChecks = $shouldRunProtectedModeChecks
            ShouldRunDnsProxyChecks = $shouldRunDnsProxyChecks
            RepairContext = $repairContext
        }
}

function Invoke-OpenPathWatchdogInstallStateStage {
    # reports an installer that did not reach the complete state
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config
    )

    $issues = @()
    if ($Config -and $Config.PSObject.Properties['installState'] -and $Config.installState -in @('installing', 'failed')) {
        $issues += "Installation incomplete (state: $($Config.installState))"
        Write-OpenPathLog "Watchdog: OpenPath installation is incomplete (state: $($Config.installState))" -Level WARN
    }

    return New-OpenPathWatchdogStageResult -Issues $issues
}

function Invoke-OpenPathWatchdogAcrylicServiceStage {
    # reports and repairs a stopped or manual-start service of the active DNS engine
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks,

        [Parameter(Mandatory = $true)]
        [object]$RepairContext
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    $engineName = 'Acrylic'
    try {
        $engine = Get-OpenPathEndpointDnsEngine
        if ($engine.Switching) {
            # Only an interrupted switch is left here: recovery takes no lock that a running one holds.
            if (Get-Command -Name 'Invoke-OpenPathDnsEngineRecovery' -ErrorAction SilentlyContinue) {
                $null = Invoke-OpenPathDnsEngineRecovery -Config $Config
            }
            return New-OpenPathWatchdogStageResult
        }
        $engineName = $engine.Name
        $dnsService = $null
        if ($ShouldRunProtectedModeChecks) {
            $dnsService = if ($engineName -eq 'openpathd') {
                Get-OpenPathDnsEngineService
            }
            else {
                Get-Service -DisplayName "*Acrylic*" -ErrorAction SilentlyContinue | Select-Object -First 1
            }
        }
        $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
            -PolicyState $PolicyState `
            -AcrylicServiceRunning:(-not $ShouldRunProtectedModeChecks -or ($dnsService -and $dnsService.Status -eq 'Running')) `
            -AcrylicServiceAutoStart:(-not $dnsService -or -not $dnsService.PSObject.Properties['StartType'] -or ([string]$dnsService.StartType) -eq 'Automatic')
        if ($repairPlan.Actions.Count -gt 0) {
            $issues += @($repairPlan.Issues)
            $recoveryEligibleIssues += @($repairPlan.RecoveryEligibleIssues)
            Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $repairPlan -Context $RepairContext | Out-Null
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking $engineName service: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -RecoveryEligibleIssues $recoveryEligibleIssues
}

function Invoke-OpenPathWatchdogDnsResolutionStage {
    # probes DNS resolution and repairs it when protected mode applies
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [AllowNull()]
        [object]$PolicyState,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunDnsProxyChecks,

        [Parameter(Mandatory = $true)]
        [object]$RepairContext
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    $dnsResolutionHealthy = $null
    try {
        if ((Get-OpenPathEndpointDnsEngine).Switching) {
            return New-OpenPathWatchdogStageResult -Facts @{ DnsResolutionHealthy = $null }
        }
        if ($ShouldRunDnsProxyChecks) {
            $dnsResolutionHealthy = [bool](Test-DNSResolution)
        }
        if ($ShouldRunProtectedModeChecks -and -not $dnsResolutionHealthy) {
            $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
                -PolicyState $PolicyState `
                -DnsResolutionHealthy:$false
            $issues += @($repairPlan.Issues)
            $recoveryEligibleIssues += @($repairPlan.RecoveryEligibleIssues)
            Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $repairPlan -Context $RepairContext | Out-Null
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking DNS resolution: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult `
        -Issues $issues `
        -RecoveryEligibleIssues $recoveryEligibleIssues `
        -Facts @{ DnsResolutionHealthy = $dnsResolutionHealthy }
}

function Invoke-OpenPathWatchdogDnsProxyStage {
    # classifies and repairs the DNS proxy failure when the proxy checks run
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunDnsProxyChecks,

        [AllowNull()]
        [object]$DnsResolutionHealthy
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $dnsProxyState = $null
    $dnsFailureClass = $null
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    try {
        if ($ShouldRunDnsProxyChecks -and
            -not (Get-OpenPathEndpointDnsEngine).Switching -and
            (Get-Command -Name Get-OpenPathDnsProxyState -ErrorAction SilentlyContinue)) {
            $dnsProxyState = Get-OpenPathDnsProxyState
            $dnsFailureClass = Get-OpenPathDnsFailureClass `
                -ProxyState $dnsProxyState `
                -LocalResolutionHealthy $DnsResolutionHealthy
            if ($dnsFailureClass) {
                & $addReasonCode $dnsFailureClass
                $dnsFailureIssue = "DNS proxy failure: $dnsFailureClass"
                $issues += $dnsFailureIssue
                $recoveryEligibleIssues += $dnsFailureIssue

                if (Get-Command -Name Invoke-OpenPathDnsProxyRepair -ErrorAction SilentlyContinue) {
                    $dnsRepairResult = Invoke-OpenPathDnsProxyRepair -FailureClass $dnsFailureClass -Config $Config
                    if ($dnsRepairResult.ReasonCode) {
                        & $addReasonCode ([string]$dnsRepairResult.ReasonCode)
                        if (-not $dnsRepairResult.Repaired) {
                            $dnsRepairIssue = "DNS proxy repair: $($dnsRepairResult.ReasonCode)"
                            $issues += $dnsRepairIssue
                            $recoveryEligibleIssues += $dnsRepairIssue
                        }
                    }
                }
            }
            elseif ($dnsProxyState -and $dnsProxyState.State -eq 'listening' -and $DnsResolutionHealthy -eq $true) {
                if (Get-Command -Name Update-OpenPathControlPlaneDnsCache -ErrorAction SilentlyContinue) {
                    Update-OpenPathControlPlaneDnsCache -Config $Config | Out-Null
                }
                if (Get-Command -Name Invoke-OpenPathAcrylicArtifactCacheSeed -ErrorAction SilentlyContinue) {
                    Invoke-OpenPathAcrylicArtifactCacheSeed `
                        -ProxyState $dnsProxyState `
                        -LocalResolutionHealthy $DnsResolutionHealthy | Out-Null
                }
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking DNS proxy state: $_" -Level WARN
    }

    return New-OpenPathWatchdogStageResult `
        -Issues $issues `
        -ReasonCodes $reasonCodes.ToArray() `
        -RecoveryEligibleIssues $recoveryEligibleIssues `
        -Facts @{
            DnsProxyState = $dnsProxyState
            DnsFailureClass = $dnsFailureClass
        }
}

function Invoke-OpenPathWatchdogSinkholeStage {
    # probes the blocked-domain sinkhole
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    try {
        if ($ShouldRunProtectedModeChecks -and -not (Test-DNSSinkhole -Domain "this-should-be-blocked-test-12345.com")) {
            $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
                -PolicyState $PolicyState `
                -DnsSinkholeHealthy:$false
            $issues += @($repairPlan.Issues)
            $recoveryEligibleIssues += @($repairPlan.RecoveryEligibleIssues)
            Write-OpenPathLog "Watchdog: Sinkhole not working properly" -Level WARN
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking DNS sinkhole: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -RecoveryEligibleIssues $recoveryEligibleIssues
}

function Repair-OpenPathWatchdogClientDnsRules {
    # A firewall built before the client DNS block rules existed still counts as active, so
    # nothing would rebuild it. Adds only them, and never while an update cycle runs: that
    # cycle may be removing the firewall.
    if (-not (Get-Command -Name 'Get-OpenPathMissingClientDnsFirewallRules' -ErrorAction SilentlyContinue)) { return }
    if (@(Get-OpenPathMissingClientDnsFirewallRules).Count -eq 0) { return }

    $null = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -TimeoutMilliseconds 0 -Recheck {
        if ((Get-Command -Name 'Test-OpenPathCaptivePortalModeActive' -ErrorAction SilentlyContinue) -and
            (Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore)) { return 'protection_no_longer_applies' }
        if (-not (Test-FirewallActive)) { return 'protection_no_longer_applies' }
        return ''
    } -Action {
        if (Add-OpenPathMissingClientDnsFirewallRules) {
            Write-OpenPathLog 'Watchdog: added the missing client DNS block rules'
        }
    }
}

function Repair-OpenPathWatchdogEmbeddedInterpreterRules {
    # A firewall built before the embedded interpreter block rules existed (or before
    # GIMP/Inkscape/LibreOffice were installed) still counts as active. Adds only the
    # missing rules without rebuilding the firewall, and never while an update cycle runs.
    if (-not (Get-Command -Name 'Get-OpenPathMissingEmbeddedInterpreterFirewallRules' -ErrorAction SilentlyContinue)) { return }
    if (@(Get-OpenPathMissingEmbeddedInterpreterFirewallRules).Count -eq 0) { return }

    $null = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -TimeoutMilliseconds 0 -Recheck {
        if ((Get-Command -Name 'Test-OpenPathCaptivePortalModeActive' -ErrorAction SilentlyContinue) -and
            (Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore)) { return 'protection_no_longer_applies' }
        if (-not (Test-FirewallActive)) { return 'protection_no_longer_applies' }
        return ''
    } -Action {
        if (Add-OpenPathMissingEmbeddedInterpreterFirewallRules) {
            Write-OpenPathLog 'Watchdog: added the missing embedded interpreter block rules'
        }
    }
}

function Invoke-OpenPathWatchdogFirewallStage {
    # probes and repairs the OpenPath firewall rules
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks,

        [Parameter(Mandatory = $true)]
        [object]$RepairContext
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    try {
        if ($ShouldRunProtectedModeChecks -and -not (Test-FirewallActive)) {
            $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
                -PolicyState $PolicyState `
                -FirewallActive:$false
            $issues += @($repairPlan.Issues)
            $recoveryEligibleIssues += @($repairPlan.RecoveryEligibleIssues)
            Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $repairPlan -Context $RepairContext | Out-Null
        }
        elseif ($ShouldRunProtectedModeChecks) {
            Repair-OpenPathWatchdogClientDnsRules
            Repair-OpenPathWatchdogEmbeddedInterpreterRules
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking/reconfiguring firewall: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -RecoveryEligibleIssues $recoveryEligibleIssues
}

function Invoke-OpenPathWatchdogLocalDnsStage {
    # probes and repairs adapter DNS pointed away from loopback
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks,

        [Parameter(Mandatory = $true)]
        [object]$RepairContext
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    try {
        $adaptersMissingLocalDns = @(Get-OpenPathActiveIpv4AdaptersMissingLocalDns)

        if ($ShouldRunProtectedModeChecks -and $adaptersMissingLocalDns.Count -gt 0) {
            $affectedAdapterNames = @($adaptersMissingLocalDns | ForEach-Object { $_.Name })
            Write-OpenPathLog "Watchdog: active IPv4 adapters missing local DNS: $($affectedAdapterNames -join ', ')" -Level WARN
            $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
                -PolicyState $PolicyState `
                -LocalDnsConfigured:$false `
                -AffectedLocalDnsAdapterNames $affectedAdapterNames
            $issues += @($repairPlan.Issues)
            $recoveryEligibleIssues += @($repairPlan.RecoveryEligibleIssues)
            Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $repairPlan -Context $RepairContext | Out-Null
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking local DNS: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -RecoveryEligibleIssues $recoveryEligibleIssues
}

function Invoke-OpenPathWatchdogBridgeFilterStage {
    # probes and neutralizes bridged VM networking filters
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks,

        [Parameter(Mandatory = $true)]
        [object]$RepairContext
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    try {
        $blockBridgedAdapters = $false
        if ($Config -and $Config.PSObject.Properties['blockBridgedAdapters']) {
            $blockBridgedAdapters = [bool]$Config.blockBridgedAdapters
        }

        if ($ShouldRunProtectedModeChecks -and $blockBridgedAdapters) {
            $bridgeExtraComponentIds = @()
            $bridgeAllowlist = @()
            if ($Config -and $Config.PSObject.Properties['bridgeFilterComponentIds']) {
                $bridgeExtraComponentIds = @($Config.bridgeFilterComponentIds)
            }
            if ($Config -and $Config.PSObject.Properties['bridgeFilterAllowlist']) {
                $bridgeAllowlist = @($Config.bridgeFilterAllowlist)
            }

            $adaptersWithBridgeFilters = @(Get-OpenPathAdaptersWithBridgeFilters -ExtraComponentIds $bridgeExtraComponentIds -Allowlist $bridgeAllowlist)
            if ($adaptersWithBridgeFilters.Count -gt 0) {
                $affectedBridgeAdapterNames = @($adaptersWithBridgeFilters | ForEach-Object { $_.Name })
                Write-OpenPathLog "Watchdog: bridged VM networking detected on adapters: $($affectedBridgeAdapterNames -join ', ')" -Level WARN
                $repairPlan = New-OpenPathWatchdogProtectedModeRepairPlan `
                    -PolicyState $PolicyState `
                    -BridgeFiltersDetected:$true `
                    -AffectedBridgeFilterAdapterNames $affectedBridgeAdapterNames
                $issues += @($repairPlan.Issues)
                $recoveryEligibleIssues += @($repairPlan.RecoveryEligibleIssues)
                Invoke-OpenPathWatchdogProtectedModeRepair -RepairPlan $repairPlan -Context $RepairContext | Out-Null
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking bridged adapter filters: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues -RecoveryEligibleIssues $recoveryEligibleIssues
}

function Sync-OpenPathWatchdogVmInternet {
    # Call it inside a lock: the setting is read here because another process may have just
    # stored a new one. -OnlyCut never opens; it leaves that to the update cycle.
    param(
        [string]$OpenPathRoot,
        [switch]$OnlyCut
    )

    $currentConfig = Get-OpenPathConfig
    # Captive portal mode counts as protected, unlike the DNS repair stages.
    $policyState = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $OpenPathRoot
    $protectionActive = -not [bool]$policyState.IsDisabled -and -not [bool]$policyState.FailureModeOpenActive
    if ($OnlyCut -and -not (Get-OpenPathVmInternetDecision -Config $currentConfig -ProtectionActive $protectionActive).Blocked) {
        return
    }
    Sync-OpenPathVmInternetState -Config $currentConfig -ProtectionActive $protectionActive
}

function Invoke-OpenPathWatchdogVmInternetStage {
    # Runs every minute so that a permission expires without the server and a computer
    # that boots with an expired one starts cut. Without the server an update cycle holds
    # its lock for minutes of retries, so meanwhile this stage still cuts, but never opens.
    param(
        [AllowNull()][object]$Config,
        [string]$OpenPathRoot
    )

    $reasonCodes = @()
    if (Get-Command -Name Sync-OpenPathVmInternetState -ErrorAction SilentlyContinue) {
        try {
            $run = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -TimeoutMilliseconds 0 -Action {
                Sync-OpenPathWatchdogVmInternet -OpenPathRoot $OpenPathRoot
            }
            $result = $run.Result
            if (-not $run.Ran) {
                $result = Invoke-OpenPathVmInternetExclusive -Action {
                    Sync-OpenPathWatchdogVmInternet -OpenPathRoot $OpenPathRoot -OnlyCut
                }
            }
            if ($result -and [string]$result.Posture -eq 'failed') {
                $reasonCodes += 'vm_internet_block_failed'
            }
        }
        catch {
            Write-OpenPathLog "Watchdog: virtual machine Internet check failed: $_" -Level WARN
        }
    }

    return New-OpenPathWatchdogStageResult -Issues @() -ReasonCodes @($reasonCodes) -RecoveryEligibleIssues @() -Facts @{}
}

function Invoke-OpenPathWatchdogSplitDnsStage {
    # refreshes the split-DNS topology of the active engine when DHCP resolvers drift
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [AllowNull()]
        [object]$WhitelistSections,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks
    )

    $issues = @()
    try {
        # Roaming: when the network's DHCP resolvers change, the upstreams that
        # answer the declared captive-portal domains go stale in the engine and
        # in the firewall; refresh both from the current network. Skipped while
        # portal mode is active (ProtectedModeEligible gates it) and when the
        # local whitelist could not be read -- a refresh must never render from
        # an unknown whitelist.
        if ($ShouldRunProtectedModeChecks -and
            $null -ne $WhitelistSections -and
            -not $WhitelistSections.IsDisabled -and
            -not (Get-OpenPathEndpointDnsEngine).Switching -and
            (Get-Command -Name 'Test-OpenPathSplitDnsTopologyDrift' -ErrorAction SilentlyContinue)) {
            $splitDnsDrift = Test-OpenPathSplitDnsTopologyDrift
            if ([bool]$splitDnsDrift.Drifted) {
                $engineName = (Get-OpenPathEndpointDnsEngine).Name
                Write-OpenPathLog "Watchdog: split-DNS portal upstreams drifted ($($splitDnsDrift.Reason)); refreshing $engineName topology" -Level WARN
                if (Update-OpenPathDnsPolicy -WhitelistedDomains @($WhitelistSections.Whitelist) -BlockedSubdomains @($WhitelistSections.BlockedSubdomains)) {
                    Restart-OpenPathDnsEngine | Out-Null
                    $enableFirewallForSplitDns = $true
                    if ($Config -and $Config.PSObject.Properties['enableFirewall']) {
                        $enableFirewallForSplitDns = [bool]$Config.enableFirewall
                    }
                    if ($enableFirewallForSplitDns) {
                        $splitDnsUpstream = '8.8.8.8'
                        if ($Config -and $Config.PSObject.Properties['primaryDNS'] -and $Config.primaryDNS) {
                            $splitDnsUpstream = [string]$Config.primaryDNS
                        }
                        $firewallParameters = @{ UpstreamDNS = $splitDnsUpstream }
                        $acrylicPathForSplitDns = Get-AcrylicPath
                        if ($acrylicPathForSplitDns) { $firewallParameters['AcrylicPath'] = $acrylicPathForSplitDns }
                        Set-OpenPathFirewall @firewallParameters | Out-Null
                    }
                }
                else {
                    Write-OpenPathLog 'Watchdog: split-DNS topology refresh failed to rewrite Acrylic configuration' -Level WARN
                }
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error refreshing split-DNS topology: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues
}

function Invoke-OpenPathWatchdogEgressFloorStage {
    # reapplies the user-scoped egress floor only while enforcement applies
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [AllowNull()]
        [object]$WhitelistSections,

        [Parameter(Mandatory = $true)]
        [bool]$ShouldRunProtectedModeChecks,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    try {
        # User-scoped outbound egress floor: reapply on drift, remove leftovers when the
        # flag is off. Never touched while OpenPath enforcement is disabled or in an
        # unknown whitelist state (the firewall itself is not enforced then).
        if ($ShouldRunProtectedModeChecks -and
            $null -ne $WhitelistSections -and
            -not $WhitelistSections.IsDisabled) {
            Invoke-OpenPathWatchdogEgressFloorCheck -Config $Config -OpenPathRoot $OpenPathRoot | Out-Null
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking outbound egress floor: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult
}

function Invoke-OpenPathWatchdogResidentTaskStage {
    # restarts the SSE listener and the resident runtime dependency worker
    [CmdletBinding()]
    param()

    $issues = @()
    try {
        $sseTask = Get-ScheduledTask -TaskName "OpenPath-SSE" -ErrorAction SilentlyContinue
        if ($sseTask -and $sseTask.State -ne 'Running') {
            $issues += "SSE listener not running"
            Write-OpenPathLog "Watchdog: SSE listener not running, restarting..." -Level WARN
            Start-ScheduledTask -TaskName "OpenPath-SSE" -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking SSE listener: $_" -Level ERROR
    }

    try {
        # The resident runtime dependency worker removes the per-batch cold start
        # from the dependency readiness path. If the process died (or was killed),
        # the task leaves Running and the fallback schtasks trigger pays a cold
        # start for every batch, so the watchdog restarts it like the SSE listener.
        # With openpathd, or during a switch, the worker is meant to be stopped.
        $workerWanted = -not (Get-Command -Name 'Test-OpenPathRuntimeDependencyWorkerWanted' -ErrorAction SilentlyContinue) -or
            (Test-OpenPathRuntimeDependencyWorkerWanted)
        $runtimeDependencyWorkerTask = if ($workerWanted) {
            Get-ScheduledTask -TaskName "OpenPath-RuntimeDependencyWorker" -ErrorAction SilentlyContinue
        }
        if ($runtimeDependencyWorkerTask -and $runtimeDependencyWorkerTask.State -ne 'Running') {
            $issues += "Runtime dependency worker not running"
            Write-OpenPathLog "Watchdog: runtime dependency worker not running, restarting..." -Level WARN
            Start-ScheduledTask -TaskName "OpenPath-RuntimeDependencyWorker" -ErrorAction SilentlyContinue
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Error checking runtime dependency worker: $_" -Level ERROR
    }

    return New-OpenPathWatchdogStageResult -Issues $issues
}

function Restart-OpenPathWatchdogRestoredService {
    # a running openpathd still executes the image the integrity restore replaced
    param([Parameter(Mandatory = $true)][object]$RestoreResult)

    if (-not $RestoreResult.PSObject.Properties['RestoredFiles'] -or
        -not (@($RestoreResult.RestoredFiles) -match '[\\/]bin[\\/]openpathd\.exe$')) {
        return
    }
    try {
        if (-not (Get-Command -Name 'Get-OpenPathDnsEngineState' -ErrorAction SilentlyContinue)) { return }
        $engine = Get-OpenPathDnsEngineState
        if ($engine.ActiveEngine -ne 'openpathd' -or $engine.Phase -ne 'stable') { return }
        $restarted = [bool](Restart-OpenPathAgentService)
        Write-OpenPathLog "Watchdog: restarted openpathd after restoring its binary running=$restarted" -Level WARN
    }
    catch {
        Write-OpenPathLog "Watchdog: could not restart openpathd after restoring its binary: $_" -Level ERROR
    }
}

function Invoke-OpenPathWatchdogIntegrityStage {
    # defers, verifies and restores the agent tree under the update lock
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$StaleFailsafeStatePath
    )

    $issues = [System.Collections.Generic.List[string]]::new()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    $staleFailsafeActive = $false
    if ((Read-OpenPathStaleFailsafeState -Path $StaleFailsafeStatePath).Active) {
        $staleFailsafeActive = $true
        Write-OpenPathLog "Watchdog: stale whitelist fail-safe mode is currently active" -Level WARN
    }

    try {
        $integrityChecksEnabled = $true
        if ($Config -and $Config.PSObject.Properties['enableIntegrityChecks']) {
            $integrityChecksEnabled = [bool]$Config.enableIntegrityChecks
        }

        # A self-update rewrites agent files and only then refreshes the
        # integrity backup and baseline, all under the agent update lock.
        # Checking in that window would "restore" the old files over the new
        # version, so skip this cycle while the lock is held and hold it
        # ourselves while checking and restoring.
        #
        # A journal left on disk means the previous update did not finish and
        # the entry script could not complete recovery. Restoring from the
        # integrity backup then would restore only the critical subset over a
        # mixed tree, so defer to the recovery script. A recovery-state.json
        # means recovery is retrying or blocked; the standalone recovery script
        # owns the 30-second/5-minute retry ladder, and the tree stays
        # untrusted while the record exists.
        $updateJournalPath = [System.IO.Path]::Combine($OpenPathRoot, 'data', 'agent-update', 'update-journal.json')
        $unfinishedUpdateReason = Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $OpenPathRoot
        if ($unfinishedUpdateReason) {
            $integrityChecksEnabled = $false
            if (Test-Path $updateJournalPath) {
                Write-OpenPathLog "Watchdog: agent update journal present, integrity check deferred to recovery" -Level WARN

                # A committed journal belongs to the updater process, which must
                # re-register this watchdog task itself. Start that process; if
                # an operator disabled the AgentUpdate task, the helper runs the
                # same finalization path here under the shared update lock.
                try {
                    $pendingFinalization = Invoke-OpenPathWatchdogPendingUpdateFinalization -OpenPathRoot $OpenPathRoot
                    if ($pendingFinalization.RetryStarted) {
                        Write-OpenPathLog 'Watchdog: started the update task to finish the committed update' -Level WARN
                    }
                    elseif ($pendingFinalization.Finalized) {
                        Write-OpenPathLog 'Watchdog: finished the committed update itself because the AgentUpdate task is disabled' -Level WARN
                    }
                    elseif ($pendingFinalization.ReasonCode) {
                        & $addReasonCode ([string]$pendingFinalization.ReasonCode)
                        [void]$issues.Add([string]$pendingFinalization.Message)
                        Write-OpenPathLog "Watchdog: $($pendingFinalization.Message)" -Level ERROR
                    }
                }
                catch {
                    Write-OpenPathLog "Watchdog: could not resume a committed agent update: $_" -Level ERROR
                }
            }
            else {
                Write-OpenPathLog "Watchdog: agent update $unfinishedUpdateReason present, integrity check deferred to recovery" -Level WARN
            }

            try {
                if (Get-Command -Name 'Read-OpenPathAgentUpdateRecoveryState' -ErrorAction SilentlyContinue) {
                    $blockedState = Read-OpenPathAgentUpdateRecoveryState -OpenPathRoot $OpenPathRoot
                    if ($blockedState -and
                        (Get-Command -Name 'Test-OpenPathAgentUpdateRecoveryBlocked' -ErrorAction SilentlyContinue) -and
                        (Test-OpenPathAgentUpdateRecoveryBlocked -State $blockedState)) {
                        & $addReasonCode 'self_update_recovery_blocked'
                        [void]$issues.Add('Agent update recovery is blocked')
                        $repairNudge = Invoke-OpenPathWatchdogBlockedUpdateRepair -OpenPathRoot $OpenPathRoot
                        if ($repairNudge.RetryStarted) {
                            Write-OpenPathLog 'Watchdog: started the update task to repair a blocked agent update' -Level WARN
                        }
                        elseif ($repairNudge.ReasonCode) {
                            & $addReasonCode ([string]$repairNudge.ReasonCode)
                            [void]$issues.Add([string]$repairNudge.Message)
                            Write-OpenPathLog "Watchdog: $($repairNudge.Message)" -Level ERROR
                        }
                    }
                }
            }
            catch {
                Write-OpenPathLog "Watchdog: could not start a blocked update repair: $_" -Level ERROR
            }
        }

        if ($integrityChecksEnabled) {
            $integrityState = @{ Tampered = $false }
            # Re-check under the lock: a journal, intent or recovery state that
            # appeared while this pass decided "no update in progress" means the
            # tree is no longer trusted and must not be restored from the backup.
            $integrityScope = Invoke-OpenPathEndpointLockScope `
                -Lock AgentUpdate `
                -TimeoutMilliseconds 0 `
                -Recheck {
                    $reason = Get-OpenPathWatchdogUnfinishedUpdateReason -OpenPathRoot $OpenPathRoot
                    if ($reason) { return "unfinished_update_$reason" }
                    return ''
                } `
                -Action {
                    $integrityResult = Test-OpenPathIntegrity

                    if (-not $integrityResult.BaselinePresent) {
                        Write-OpenPathLog "Watchdog: Integrity baseline missing, creating baseline" -Level WARN
                        Save-OpenPathIntegrityBackup | Out-Null
                        New-OpenPathIntegrityBaseline | Out-Null
                    }
                    elseif (-not $integrityResult.Healthy) {
                        Write-OpenPathLog "Watchdog: Integrity mismatch detected, attempting restore" -Level WARN
                        $restoreResult = Restore-OpenPathIntegrity -IntegrityResult $integrityResult
                        Restart-OpenPathWatchdogRestoredService -RestoreResult $restoreResult
                        if (-not $restoreResult.Healthy) {
                            $integrityState.Tampered = $true
                            [void]$issues.Add('Integrity tampering detected')
                            Write-OpenPathLog "Watchdog: Integrity restore incomplete" -Level ERROR
                        }
                        else {
                            Write-OpenPathLog "Watchdog: Integrity restored from backup" -Level WARN
                        }
                    }
                }

            if (-not $integrityScope.Ran) {
                if ($integrityScope.Outcome -eq 'lock_busy') {
                    Write-OpenPathLog "Watchdog: agent self-update in progress, integrity check deferred to the next cycle"
                }
                else {
                    Write-OpenPathLog "Watchdog: $($integrityScope.Reason) appeared while taking the integrity lock; integrity check deferred to recovery" -Level WARN
                }
            }
        }
    }
    catch {
        [void]$issues.Add("Integrity check error")
        Write-OpenPathLog "Watchdog: Error during integrity checks: $_" -Level ERROR
    }

    if ($null -eq $integrityState) { $integrityState = @{ Tampered = $false } }
    return New-OpenPathWatchdogStageResult `
        -Issues @($issues.ToArray()) `
        -ReasonCodes $reasonCodes.ToArray() `
        -Facts @{
            StaleFailsafeActive = $staleFailsafeActive
            IntegrityTampered = [bool]$integrityState.Tampered
        }
}

function Invoke-OpenPathWatchdogAppControlStage {
    # runs the AppControl observation and repair transaction
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [bool]$GroupSyncFailed = $false
    )

    $issues = @()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $recoveryEligibleIssues = @()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    try {
        $appControlResult = Invoke-OpenPathWatchdogAppControlHealth `
            -Config $Config `
            -OpenPathRoot $OpenPathRoot `
            -GroupSyncFailed:$GroupSyncFailed
        $issues += @($appControlResult.Issues)
        $recoveryEligibleIssues += @($appControlResult.RecoveryEligibleIssues)
        foreach ($code in @($appControlResult.ReasonCodes)) {
            & $addReasonCode ([string]$code)
        }
    }
    catch {
        & $addReasonCode 'appcontrol_health_check_unavailable'
        $issues += 'AppControl watchdog check failed'
        $recoveryEligibleIssues += 'AppControl watchdog check failed'
        Write-OpenPathLog 'Watchdog: AppLocker non-admin app control refresh failed' -Level ERROR
    }

    return New-OpenPathWatchdogStageResult `
        -Issues $issues `
        -ReasonCodes $reasonCodes.ToArray() `
        -RecoveryEligibleIssues $recoveryEligibleIssues
}

function Invoke-OpenPathWatchdogAppGraceStage {
    # Backup path for the OpenPath-AppGrace scheduled task. When an entry has
    # been overdue by more than 60 seconds, run the same PID-verified
    # enforcement pass under the AppControl lock.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][object]$NowUtc = $null
    )

    $issues = @()
    try {
        if (-not (Get-Command -Name 'Read-OpenPathAppGraceLedger' -ErrorAction SilentlyContinue)) {
            return New-OpenPathWatchdogStageResult
        }
        $now = if ($null -eq $NowUtc) { [DateTimeOffset]::UtcNow } else { ConvertTo-OpenPathAppGraceUtc -Value $NowUtc }
        $ledger = Read-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot
        if ($null -eq $ledger -or @($ledger.entries).Count -eq 0) {
            return New-OpenPathWatchdogStageResult
        }
        $overdue = $false
        foreach ($entry in @($ledger.entries)) {
            if ($null -eq $entry) { continue }
            $deadline = ConvertTo-OpenPathAppGraceUtc -Value ([string]$entry.deadlineUtc)
            if (($now - $deadline).TotalSeconds -gt 60) {
                $overdue = $true
                break
            }
        }
        if (-not $overdue) {
            return New-OpenPathWatchdogStageResult
        }
        if (-not (Get-Command -Name 'Invoke-OpenPathAppGraceEnforcement' -ErrorAction SilentlyContinue)) {
            return New-OpenPathWatchdogStageResult
        }
        # AppControl.psm1 re-exports the lock of its nested transaction module.
        # Without it the pass could race an approval being applied and close a
        # program that was just allowed, so the backup waits for a later run.
        if (-not (Get-Command -Name 'Enter-OpenPathAppControlTransaction' -ErrorAction SilentlyContinue)) {
            Write-OpenPathLog 'Watchdog: classroom app grace backup skipped: AppControl lock helper unavailable' -Level WARN
            return New-OpenPathWatchdogStageResult
        }
        $graceLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -TimeoutMilliseconds 2000
        if (-not $graceLock.Acquired) {
            Write-OpenPathLog "Watchdog: classroom app grace backup deferred: AppControl lock busy ($($graceLock.ReasonCode))" -Level INFO
            return New-OpenPathWatchdogStageResult
        }
        try {
            $null = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $OpenPathRoot -NowUtc $now)
            if (Get-Command -Name 'Update-OpenPathAppGraceTriggerFromLedger' -ErrorAction SilentlyContinue) {
                try { Update-OpenPathAppGraceTriggerFromLedger -OpenPathRoot $OpenPathRoot | Out-Null } catch { }
            }
        }
        finally {
            Exit-OpenPathAppControlTransaction -Lock $graceLock
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: classroom app grace backup failed: $_" -Level WARN
    }
    return New-OpenPathWatchdogStageResult -Issues $issues
}

function Invoke-OpenPathWatchdogNativeHostStage {
    # reports a boundary-active native host that is not the compiled executable
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config
    )

    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    # Phase 5.2 D3: with the boundary active, a registered host that is not the
    # healthy compiled executable means the Firefox path rules fail open. The
    # reason code alone turns the report DEGRADED; it is not recovery-eligible
    # (the watchdog repairs state, it never compiles the host).
    try {
        if (Get-Command -Name 'Get-OpenPathFirefoxNativeHostCompiledHealth' -ErrorAction SilentlyContinue) {
            $nativeHostHealth = Get-OpenPathFirefoxNativeHostCompiledHealth -Config $Config
            if ($nativeHostHealth.BoundaryActive -and $nativeHostHealth.ReasonCode) {
                & $addReasonCode ([string]$nativeHostHealth.ReasonCode)
            }
        }
        if (Get-Command -Name 'Get-OpenPathFirefoxNativeHostUserGuardTamperActive' -ErrorAction SilentlyContinue) {
            if (Get-OpenPathFirefoxNativeHostUserGuardTamperActive) {
                & $addReasonCode 'native_host_user_override_detected'
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: compiled native host health check failed: $_" -Level WARN
    }

    return New-OpenPathWatchdogStageResult -ReasonCodes $reasonCodes.ToArray()
}

function Invoke-OpenPathWatchdogSmartAppControlStage {
    # reports enforced Smart App Control while the classroom boundary is active
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config
    )

    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    # Phase 8e E3: Smart App Control enforcement is a health fact of its own.
    # Windows can enforce SAC after the install (the evaluation state ends on
    # its own; managed images switch it off within 48 hours), and an enforced
    # machine can block the unsigned native host at any time. The code is
    # reported with the classroom boundary active even while the host still
    # works, so the administrator can see those machines.
    try {
        $sacBoundaryActive = [bool](Get-OpenPathAppControlIntent -Config $Config).Required
        if ($sacBoundaryActive -and (Get-Command -Name 'Get-OpenPathSmartAppControlState' -ErrorAction SilentlyContinue)) {
            $sacState = Get-OpenPathSmartAppControlState
            if ($sacState -and $sacState.State -eq 'enforcement') {
                & $addReasonCode 'smart_app_control_enforced'
            }
        }
    }
    catch {
        Write-OpenPathLog "Watchdog: Smart App Control state check failed: $_" -Level WARN
    }

    return New-OpenPathWatchdogStageResult -ReasonCodes $reasonCodes.ToArray()
}

function Invoke-OpenPathWatchdogChecks {
    # main body of the per-minute watchdog cycle
    # checks acrylic, dns resolution, sinkhole, firewall, local dns adapters, virtual machine internet, split-dns drift,
    # sse listener, integrity, firefox extension policy, and applocker app control
    # protected-mode checks are gated on the policy state so portal mode and fail-open are respected
    param(
        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [bool]$PortalModeActive,

        [string]$CaptiveState = 'Unknown',

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$StaleFailsafeStatePath,

        [bool]$GroupSyncFailed = $false
    )

    $issues = [System.Collections.Generic.List[string]]::new()
    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $recoveryEligibleIssues = [System.Collections.Generic.List[string]]::new()
    $facts = @{}

    $stage = Invoke-OpenPathWatchdogTaskHealthStage -OpenPathRoot $OpenPathRoot
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogPolicyStateStage -Config $Config -PortalModeActive:$PortalModeActive -OpenPathRoot $OpenPathRoot -StaleFailsafeStatePath $StaleFailsafeStatePath
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogInstallStateStage -Config $Config
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $passthroughEmergency = Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks `
        -Config $Config `
        -PortalModeActive:$PortalModeActive `
        -CaptiveState $CaptiveState
    $stage = New-OpenPathWatchdogStageResult -Issues $passthroughEmergency.Issues
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogEgressFloorInvariantStage -Config $Config -OpenPathRoot $OpenPathRoot
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogAcrylicServiceStage -Config $Config -PolicyState $facts['PolicyState'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks'] -RepairContext $facts['RepairContext']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogDnsResolutionStage -Config $Config -PolicyState $facts['PolicyState'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks'] -ShouldRunDnsProxyChecks $facts['ShouldRunDnsProxyChecks'] -RepairContext $facts['RepairContext']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogDnsProxyStage -Config $Config -ShouldRunDnsProxyChecks $facts['ShouldRunDnsProxyChecks'] -DnsResolutionHealthy $facts['DnsResolutionHealthy']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogSinkholeStage -PolicyState $facts['PolicyState'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogFirewallStage -Config $Config -PolicyState $facts['PolicyState'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks'] -RepairContext $facts['RepairContext']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogLocalDnsStage -Config $Config -PolicyState $facts['PolicyState'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks'] -RepairContext $facts['RepairContext']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogBridgeFilterStage -Config $Config -PolicyState $facts['PolicyState'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks'] -RepairContext $facts['RepairContext']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogVmInternetStage -Config $Config -OpenPathRoot $OpenPathRoot
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogSplitDnsStage -Config $Config -WhitelistSections $facts['WhitelistSections'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks']
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogEgressFloorStage -Config $Config -WhitelistSections $facts['WhitelistSections'] -ShouldRunProtectedModeChecks $facts['ShouldRunProtectedModeChecks'] -OpenPathRoot $OpenPathRoot
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogResidentTaskStage
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogIntegrityStage -Config $Config -OpenPathRoot $OpenPathRoot -StaleFailsafeStatePath $StaleFailsafeStatePath
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    Invoke-OpenPathWatchdogFirefoxPolicySync

    $stage = Invoke-OpenPathWatchdogAppControlStage -Config $Config -OpenPathRoot $OpenPathRoot -GroupSyncFailed:$GroupSyncFailed
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogAppGraceStage -OpenPathRoot $OpenPathRoot
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogNativeHostStage -Config $Config
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    $stage = Invoke-OpenPathWatchdogSmartAppControlStage -Config $Config
    Add-OpenPathWatchdogStageResult -StageResult $stage -Issues $issues -ReasonCodes $reasonCodes -RecoveryEligibleIssues $recoveryEligibleIssues -Facts $facts

    # A sync racing the DNS valve can leave a projection behind, and the DNS failure mode one has to
    # be renewed before it expires: reconcile every cycle, last, so it never holds back the checks above.
    try {
        Sync-OpenPathPublicStateProjections -OpenPathRoot $OpenPathRoot
    }
    catch {
        Write-OpenPathLog "Watchdog: public state reconcile failed: $_" -Level WARN
    }

    return [PSCustomObject]@{
        Issues = @($issues.ToArray())
        ReasonCodes = @($reasonCodes.ToArray())
        RecoveryEligibleIssues = @($recoveryEligibleIssues.ToArray())
        StaleFailsafeActive = [bool]$facts['StaleFailsafeActive']
        IntegrityTampered = [bool]$facts['IntegrityTampered']
        FailOpenActive = [bool]$facts['PolicyState'].FailOpenActive
        DnsFailureClass = $facts['DnsFailureClass']
        DnsProxyState = $facts['DnsProxyState']
        DnsResolutionHealthy = $facts['DnsResolutionHealthy']
        FailureModeActive = [bool]$facts['FailureModeActive']
        FailureModeOpenActive = [bool]$facts['FailureModeOpenActive']
    }
}

function Get-OpenPathWatchdogOutcome {
    # combines the issues from the cycle into a status string and a fail-count decision
    # promotes degraded to critical after three consecutive recovery-eligible failures
    # triggers checkpoint rollback at critical and resets the counter on success
    param(
        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]]$Issues,

        [AllowEmptyCollection()]
        [string[]]$ReasonCodes = @(),

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]]$RecoveryEligibleIssues,

        [Parameter(Mandatory = $true)]
        [bool]$StaleFailsafeActive,

        [Parameter(Mandatory = $true)]
        [bool]$IntegrityTampered,

        [Parameter(Mandatory = $true)]
        [bool]$FailOpenActive,

        [Parameter(Mandatory = $true)]
        [bool]$PortalModeActive,

        [string]$DnsFailureClass = '',

        [bool]$FailureModeActive = $false,

        [bool]$FailureModeOpenActive = $false,

        [Parameter(Mandatory = $true)]
        [string]$WatchdogFailCountPath,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $modeReportedStatus = ''
    if ($FailOpenActive -or $FailureModeOpenActive) {
        $modeReportedStatus = 'FAIL_OPEN'
    }
    elseif ($FailureModeActive) {
        $modeReportedStatus = 'PROTECTED'
    }
    elseif ($StaleFailsafeActive) {
        $modeReportedStatus = 'STALE_FAILSAFE'
    }

    $checkpointRollbackEnabled = [bool]$Config
    if ($Config -and $Config.PSObject.Properties['enableCheckpointRollback']) {
        $checkpointRollbackEnabled = [bool]$Config.enableCheckpointRollback
    }

    $currentFailCount = 0
    if (Get-Command -Name 'Get-WatchdogFailCount' -ErrorAction SilentlyContinue) {
        $currentFailCount = [int](Get-WatchdogFailCount -WatchdogFailCountPath $WatchdogFailCountPath)
    }

    $resolved = Resolve-OpenPathEndpointHealthStatus `
        -Issues $Issues `
        -ReasonCodes $ReasonCodes `
        -InformationalReasonCodes @(Get-OpenPathAppControlInformationalReasonCodes) `
        -RecoveryEligibleIssues $RecoveryEligibleIssues `
        -ModeReportedStatus $modeReportedStatus `
        -IntegrityTampered:$IntegrityTampered `
        -PortalModeActive:$PortalModeActive `
        -CurrentFailCount $currentFailCount `
        -FailCountMode 'Advance' `
        -CheckpointRollbackEnabled:$checkpointRollbackEnabled

    if ($resolved.FailCountAction -eq 'reset') {
        Reset-WatchdogFailCount -WatchdogFailCountPath $WatchdogFailCountPath
    }
    elseif ($resolved.FailCountAction -eq 'increment') {
        # Plan 3 D2 preferred Set-WatchdogFailCount with the resolved value.
        # Keep Increment- here: the twelve existing outcome tests stub
        # Increment/Reset and share one TestDrive fail-count path. Get- plus
        # Set- turned a stale file into spurious CRITICAL cycles in those
        # tests. The 1/2/3 file-content test covers the plan's section 8 risk.
        $watchdogFailCount = [int](Increment-WatchdogFailCount -WatchdogFailCountPath $WatchdogFailCountPath)
        $resolved = Update-OpenPathEndpointHealthStatusFromFailCount `
            -Resolved $resolved `
            -ObservedFailCount $watchdogFailCount `
            -CheckpointRollbackEnabled:$checkpointRollbackEnabled
    }

    $checkpointAttempted = $false
    $checkpointRecovered = $false
    if ($resolved.CheckpointRollbackDue) {
        Write-OpenPathLog "Watchdog: CRITICAL state reached, attempting checkpoint recovery" -Level WARN
        # The checkpoint rewrites whitelist.txt, the Acrylic hosts file and
        # protected mode; never do that while a whitelist update cycle owns them.
        $checkpointScope = Invoke-OpenPathEndpointLockScope `
            -Lock UpdateCycle `
            -TimeoutMilliseconds 0 `
            -Recheck {
                $disabled = $false
                try {
                    $sections = Get-OpenPathWhitelistSectionsFromFile -Path (Join-Path $OpenPathRoot 'data\whitelist.txt')
                    $disabled = [bool]($sections -and $sections.IsDisabled)
                }
                catch { $disabled = $false }
                if ($disabled) { return 'classroom_disabled' }
                return ''
            } `
            -Action {
                return [bool](Restore-CheckpointFromWatchdog -Config $Config -OpenPathRoot $OpenPathRoot)
            }
        if ($checkpointScope.Ran) {
            $checkpointAttempted = $true
            $checkpointRecovered = [bool]$checkpointScope.Result
        }
        elseif ($checkpointScope.Outcome -eq 'lock_busy') {
            Write-OpenPathLog 'Watchdog: an update cycle is running; skipping checkpoint recovery this cycle' -Level WARN
        }
        else {
            Write-OpenPathLog "Watchdog: protection no longer applies ($($checkpointScope.Reason)); skipping checkpoint recovery" -Level WARN
        }
    }

    $completed = Complete-OpenPathEndpointHealthStatus `
        -Resolved $resolved `
        -Issues $Issues `
        -ReasonCodes $ReasonCodes `
        -StaleFailsafeActive:$StaleFailsafeActive `
        -IntegrityTampered:$IntegrityTampered `
        -FailOpenActive:$FailOpenActive `
        -FailureModeActive:$FailureModeActive `
        -FailureModeOpenActive:$FailureModeOpenActive `
        -DnsFailureClass $DnsFailureClass `
        -PortalModeActive:$PortalModeActive `
        -CheckpointAttempted:$checkpointAttempted `
        -CheckpointRecovered:$checkpointRecovered

    if ($completed.ResetFailCount) {
        Reset-WatchdogFailCount -WatchdogFailCountPath $WatchdogFailCountPath
    }

    return $completed
}

function Invoke-OpenPathWatchdogDnsFailureModeExit {
    # closes the DNS failure mode when the proxy listens and resolution recovered; returns the
    # failure-mode flags the watchdog still has to report.
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$CheckResult,

        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$WatchdogFailCountPath
    )

    $failureModeState = $null
    if (Get-Command -Name 'Read-OpenPathDnsFailureModeState' -ErrorAction SilentlyContinue) {
        try {
            $failureModeState = Read-OpenPathDnsFailureModeState -OpenPathRoot $OpenPathRoot
        }
        catch {
            $failureModeState = $null
        }
    }
    $failureModeActive = [bool]($failureModeState -and [string]$failureModeState.mode -in @('protected', 'open'))
    $failureModeOpenActive = [bool]($failureModeState -and [string]$failureModeState.mode -eq 'open')
    $closed = $false

    if (Test-OpenPathDnsFailureModeExitDue `
            -ModeState $failureModeState `
            -ProxyState $CheckResult.DnsProxyState `
            -DnsResolutionHealthy $CheckResult.DnsResolutionHealthy) {
        # Exiting can restore protected mode. Recompute while holding the update
        # cycle lock, and never re-arm protection over a classroom that is now
        # disabled: the earlier FailOpenActive value is from the cycle start.
        $exitScope = Invoke-OpenPathEndpointLockScope `
            -Lock UpdateCycle `
            -TimeoutMilliseconds 0 `
            -Action {
                $suppressed = [bool]$CheckResult.FailOpenActive
                $sections = $null
                try {
                    $sections = Get-OpenPathWhitelistSectionsFromFile -Path (Join-Path $OpenPathRoot 'data\whitelist.txt')
                }
                catch { }
                $portalActive = $false
                if (Get-Command -Name 'Test-OpenPathCaptivePortalModeActive' -ErrorAction SilentlyContinue) {
                    try { $portalActive = [bool](Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore) } catch { $portalActive = $false }
                }
                $exitPolicyState = Get-OpenPathEndpointPolicyState -WhitelistSections $sections -PortalModeActive:$portalActive
                $suppressed = [bool]$CheckResult.FailOpenActive -or (-not [bool](Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $exitPolicyState -Transition ExitDnsOpenMode).Allowed)
                Close-OpenPathDnsFailureMode `
                    -Config $Config `
                    -OpenPathRoot $OpenPathRoot `
                    -ProtectedModeSuppressed $suppressed | Out-Null
                Reset-WatchdogFailCount -WatchdogFailCountPath $WatchdogFailCountPath | Out-Null
            }
        if ($exitScope.Ran) {
            $failureModeActive = $false
            $failureModeOpenActive = $false
            $closed = $true
        }
        elseif ($exitScope.Outcome -eq 'lock_busy') {
            Write-OpenPathLog 'Watchdog: an update cycle is running; deferring the DNS failure-mode exit to the next cycle' -Level WARN
        }
    }

    return [PSCustomObject]@{
        Closed = $closed
        FailureModeActive = $failureModeActive
        FailureModeOpenActive = $failureModeOpenActive
    }
}

function Invoke-OpenPathWatchdogDnsFailureModeEntry {
    # enters the configured DNS failure mode and updates the outcome status, actions and reason codes.
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Outcome,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$CheckResult,

        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    if (-not $Outcome.EnterDnsFailureMode) {
        return $Outcome
    }

    # Entering the failure mode changes DNS and the firewall. Do it only while
    # the update cycle lock is free and the classroom is still protected: a
    # cycle that disabled the classroom while the checks ran must not be undone.
    $entryScope = Invoke-OpenPathEndpointLockScope `
        -Lock UpdateCycle `
        -TimeoutMilliseconds 0 `
        -Recheck {
            $disabled = $false
            try {
                $sections = Get-OpenPathWhitelistSectionsFromFile -Path (Join-Path $OpenPathRoot 'data\whitelist.txt')
                $disabled = [bool]($sections -and $sections.IsDisabled)
            }
            catch { $disabled = $false }
            if ($disabled) { return 'protection_no_longer_applies' }
            $portalActive = $false
            if (Get-Command -Name 'Test-OpenPathCaptivePortalModeActive' -ErrorAction SilentlyContinue) {
                try { $portalActive = [bool](Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore) } catch { $portalActive = $false }
            }
            if ($portalActive) { return 'protection_no_longer_applies' }
            return ''
        } `
        -Action {
            $entryReasonCodes = @($Outcome.ReasonCodes)
            if ($CheckResult.DnsFailureClass) {
                $entryReasonCodes += [string]$CheckResult.DnsFailureClass
            }

            if ((Get-OpenPathFailureModeSetting -Config $Config) -eq 'open') {
                $openResult = Enable-OpenPathDnsFailureOpenMode `
                    -Reason ([string]$CheckResult.DnsFailureClass) `
                    -Config $Config `
                    -OpenPathRoot $OpenPathRoot
                if ($openResult.Activated) {
                    $Outcome.Status = 'FAIL_OPEN'
                    $entryReasonCodes += 'fail_open_activated'
                    $Outcome.Actions = if ($Outcome.Actions -eq 'watchdog_ok') {
                        'fail_open_activated'
                    }
                    else {
                        "$($Outcome.Actions); fail_open_activated"
                    }
                }
            }
            else {
                $valveResult = Enable-OpenPathControlPlaneValve `
                    -Reason ([string]$CheckResult.DnsFailureClass) `
                    -Config $Config `
                    -OpenPathRoot $OpenPathRoot
                if ($valveResult.Activated) {
                    $Outcome.Status = 'PROTECTED'
                    $entryReasonCodes += 'control_plane_valve_active'
                    $Outcome.Actions = if ($Outcome.Actions -eq 'watchdog_ok') {
                        'control_plane_valve_active'
                    }
                    else {
                        "$($Outcome.Actions); control_plane_valve_active"
                    }
                }
                else {
                    $entryReasonCodes += 'control_plane_valve_unavailable'
                }
            }

            $Outcome.ReasonCodes = @($entryReasonCodes | Where-Object { $_ } | Select-Object -Unique)
        }

    if (-not $entryScope.Ran) {
        if ($entryScope.Outcome -eq 'lock_busy') {
            Write-OpenPathLog 'Watchdog: an update cycle is running; deferring the DNS failure-mode entry to the next cycle' -Level WARN
        }
        else {
            Write-OpenPathLog "Watchdog: protection no longer applies ($($entryScope.Reason)); deferring the DNS failure-mode entry" -Level WARN
        }
        return $Outcome
    }
    return $Outcome
}

function Test-OpenPathWatchdogEgressFloorLatchRelease {
    # A latch left by a transient cause (unresolved restricted group or an
    # unavailable active-store query) is released once that cause is gone.
    # Rule-level causes stay latched until an operator enable/update or flag off.
    param(
        [AllowNull()][object]$Latch,
        [string]$OpenPathRoot
    )

    if (-not $Latch) { return $false }
    switch ([string]$Latch.Reason) {
        'restricted-group-unresolved' {
            try {
                $null = Resolve-OpenPathEgressFloorRestrictedSid
                return $true
            }
            catch {
                return $false
            }
        }
        'firewall-rule-query-unavailable' {
            return [bool](Get-Command -Name 'Get-NetFirewallRule' -ErrorAction SilentlyContinue)
        }
        default {
            return $false
        }
    }
}

function Invoke-OpenPathWatchdogEgressFloorInvariantCheck {
    <#
    .SYNOPSIS
        One watchdog pass over the egress-floor safety invariant.
    .DESCRIPTION
        Runs outside the protected-mode/whitelist gate. When the flag is on, or a
        governed profile is at Block with floor leftovers, it checks that Block is
        accompanied by an effective non-student Allow. On failure it reapplies the
        floor once; if the failure persists it tears the floor down (fail-open) and
        writes the invariant latch so the next cycles do not flap.
    .OUTPUTS
        PSCustomObject -- Result (string), ReasonCode (string), Issue (string).
    #>
    param(
        [AllowNull()]
        [object]$Config,

        [string]$OpenPathRoot
    )

    $result = {
        param([string]$Result, [string]$ReasonCode = '', [string]$Issue = '')
        [PSCustomObject]@{ Result = $Result; ReasonCode = $ReasonCode; Issue = $Issue }
    }

    $configAvailable = [bool]$Config
    $enabled = [bool]($configAvailable -and $Config.PSObject.Properties['outboundEgressFloorEnabled'] -and [bool]$Config.outboundEgressFloorEnabled)
    $latch = Read-OpenPathEgressFloorInvariantLatch -OpenPathRoot $OpenPathRoot

    $profileStates = @(Get-OpenPathEgressFloorEffectiveProfileStates)
    $blockProfiles = @($profileStates | Where-Object { [string]$_.DefaultOutboundAction -eq 'Block' } | ForEach-Object { [string]$_.Name })

    $floorRules = @()
    if (Get-Command -Name 'Get-NetFirewallRule' -ErrorAction SilentlyContinue) {
        $floorRules = @(Get-NetFirewallRule -DisplayName 'OpenPath-DNS-*-EgressFloor-*' -ErrorAction SilentlyContinue)
    }
    $statePath = if (Get-Command -Name 'Get-OpenPathEgressFloorPreviousOutboundStatePath' -ErrorAction SilentlyContinue) {
        Get-OpenPathEgressFloorPreviousOutboundStatePath -OpenPathRoot $OpenPathRoot
    }
    else {
        $null
    }
    $stateExists = [bool]($statePath -and (Test-Path -LiteralPath $statePath))
    $floorEvidence = [bool](($floorRules.Count -gt 0) -or $stateExists -or ($blockProfiles.Count -gt 0))

    if (-not $configAvailable) {
        # Unknown flag is not "flag off": never clear a latch or restore defaults on
        # a configuration read failure. Keep protecting any Block evidence.
        if ($latch) {
            $issue = "Egress floor invariant latch is active ($($latch.Reason)); the floor is not reapplied"
            Write-OpenPathLog "Watchdog: $issue (configuration unavailable)" -Level WARN
            return (& $result 'latched' 'egress_floor_invariant_failed' $issue)
        }
        if (-not $floorEvidence) {
            return (& $result 'configuration-unavailable')
        }
    }
    elseif (-not $enabled) {
        if ($floorRules.Count -gt 0 -or $stateExists) {
            Write-OpenPathLog 'Watchdog: egress floor disabled but leftovers found; removing and restoring the pre-floor outbound default' -Level WARN
            Remove-OpenPathEgressFloorRules -RestoreDefaultOutbound $true
            Clear-OpenPathEgressFloorInvariantLatch -OpenPathRoot $OpenPathRoot
            return (& $result 'removed')
        }
        if ($latch) {
            Clear-OpenPathEgressFloorInvariantLatch -OpenPathRoot $OpenPathRoot
            return (& $result 'removed-latch')
        }
        return (& $result 'disabled')
    }

    $forceReapply = $false
    if ($latch) {
        if (Test-OpenPathWatchdogEgressFloorLatchRelease -Latch $latch -OpenPathRoot $OpenPathRoot) {
            Write-OpenPathLog "Watchdog: egress floor invariant latch cause recovered ($($latch.Reason)); clearing the latch" -Level WARN
            Clear-OpenPathEgressFloorInvariantLatch -OpenPathRoot $OpenPathRoot
            $latch = $null
            $forceReapply = $true
        }
        else {
            $issue = "Egress floor invariant latch is active ($($latch.Reason)); the floor is not reapplied"
            Write-OpenPathLog "Watchdog: $issue" -Level WARN
            return (& $result 'latched' 'egress_floor_invariant_failed' $issue)
        }
    }

    if (-not $floorEvidence -and -not $forceReapply) {
        return (& $result 'absent')
    }

    $invariant = Test-OpenPathStudentEgressFloorInvariant
    if ([bool]$invariant.Holds) {
        return (& $result 'in-sync')
    }

    Write-OpenPathLog "Watchdog: egress floor invariant failed ($($invariant.Reason)); reapplying once" -Level WARN
    $programs = @(Get-OpenPathEgressFloorStudentProgramsFromConfig -Config $Config -OpenPathRoot $OpenPathRoot)
    $applied = Set-OpenPathStudentEgressFloor -StudentPrograms $programs

    $latchAfterApply = Read-OpenPathEgressFloorInvariantLatch -OpenPathRoot $OpenPathRoot
    if ($latchAfterApply) {
        $issue = "Egress floor invariant precondition failed ($($latchAfterApply.Reason)); the floor was not applied"
        return (& $result 'precondition-failed' 'egress_floor_invariant_failed' $issue)
    }
    if ([int]$applied -le 0) {
        Write-OpenPathLog "Watchdog: egress floor reapply did not apply any rules ($($invariant.Reason)); tearing down to restore egress" -Level ERROR
        Remove-OpenPathEgressFloorRules -RestoreDefaultOutbound $true -ClearInvariantLatch:$false
        Set-OpenPathEgressFloorInvariantLatch -Reason ([string]$invariant.Reason) -OpenPathRoot $OpenPathRoot
        $issue = "Egress floor invariant failed ($($invariant.Reason)); floor torn down to restore egress"
        return (& $result 'torn-down' 'egress_floor_invariant_failed' $issue)
    }

    $after = Test-OpenPathStudentEgressFloorInvariant
    if ([bool]$after.Holds) {
        return (& $result 'reapplied')
    }

    Write-OpenPathLog "Watchdog: egress floor invariant still fails after reapply ($($after.Reason)); tearing down (fail-open)" -Level ERROR
    Remove-OpenPathEgressFloorRules -RestoreDefaultOutbound $true -ClearInvariantLatch:$false
    Set-OpenPathEgressFloorInvariantLatch -Reason ([string]$after.Reason) -OpenPathRoot $OpenPathRoot
    $issue = "Egress floor invariant failed ($($after.Reason)); floor torn down to restore egress"
    return (& $result 'torn-down' 'egress_floor_invariant_failed' $issue)
}

function Invoke-OpenPathWatchdogEgressFloorCheck {
    <#
    .SYNOPSIS
        One watchdog pass over the user-scoped egress floor.
    .OUTPUTS
        string -- 'reapplied', 'in-sync', 'removed' or 'disabled'.
    #>
    param(
        [AllowNull()]
        [object]$Config,

        [string]$OpenPathRoot
    )

    $enabled = [bool]($Config -and $Config.PSObject.Properties['outboundEgressFloorEnabled'] -and [bool]$Config.outboundEgressFloorEnabled)
    if (-not $enabled) {
        $leftoverRules = @()
        if (Get-Command -Name 'Get-NetFirewallRule' -ErrorAction SilentlyContinue) {
            $leftoverRules = @(Get-NetFirewallRule -DisplayName 'OpenPath-DNS-*-EgressFloor-*' -ErrorAction SilentlyContinue)
        }
        $statePath = if (Get-Command -Name 'Get-OpenPathEgressFloorPreviousOutboundStatePath' -ErrorAction SilentlyContinue) { Get-OpenPathEgressFloorPreviousOutboundStatePath } else { $null }
        $stateLeftover = [bool]($statePath -and (Test-Path -LiteralPath $statePath))
        if ($leftoverRules.Count -gt 0 -or $stateLeftover) {
            Write-OpenPathLog 'Watchdog: egress floor disabled but leftovers found; removing and restoring the pre-floor outbound default' -Level WARN
            Remove-OpenPathEgressFloorRules
            return 'removed'
        }
        return 'disabled'
    }

    $programs = @(Get-OpenPathEgressFloorStudentProgramsFromConfig -Config $Config -OpenPathRoot $OpenPathRoot)
    $drift = Test-OpenPathStudentEgressFloorDrift -StudentPrograms $programs
    if ([bool]$drift.Drifted) {
        Write-OpenPathLog "Watchdog: egress floor drifted ($($drift.Reason)); reapplying" -Level WARN
        Set-OpenPathStudentEgressFloor -StudentPrograms $programs | Out-Null
        return 'reapplied'
    }
    return 'in-sync'
}
