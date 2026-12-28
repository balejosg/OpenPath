# AppControl posture: the single answer to whether this PC must apply the
# non-admin AppLocker boundary, whether the boundary is healthy, whether the
# committed state matches, and whether the active profile matches the
# configured one. Leaf helper, dot-sourced by the AppControl module and its
# readers; it holds no module state and never writes.
#
# Two pure functions:
#   Get-OpenPathAppControlIntent  - what data\config.json asks for, with defaults.
#   Get-OpenPathAppControlPosture - intent + observation -> one verdict.
#
# The observation is Get-OpenPathNonAdminAppControlHealth's object. Production
# callers let the posture resolve it by name; tests pass the object they built.

# Load the sibling leaf helpers when this file is dot-sourced directly (tests
# and standalone readers do that). In production AppControl.psm1 loads them in
# the same order; the command checks keep the load idempotent.
$catalogLeafPath = Join-Path $PSScriptRoot 'AppControl.Catalog.ps1'
if ((Test-Path $catalogLeafPath -PathType Leaf) -and
    -not (Get-Command -Name Select-OpenPathApprovableClassroomApplications -ErrorAction SilentlyContinue)) {
    . $catalogLeafPath
}
$classroomStateLeafPath = Join-Path $PSScriptRoot 'AppControl.ClassroomState.ps1'
if ((Test-Path $classroomStateLeafPath -PathType Leaf) -and
    -not (Get-Command -Name Read-OpenPathAppControlClassroomState -ErrorAction SilentlyContinue)) {
    . $classroomStateLeafPath
}

function Get-OpenPathAppControlIntent {
    <#
    .SYNOPSIS
        Reads what data\config.json asks for, applying the single set of defaults.
    .DESCRIPTION
        Pure and never throws. Accepts a PSCustomObject or any IDictionary (the
        installer passes an ordered dictionary). A missing
        enableNonAdminAppControl, or a null config, means the boundary is
        required: the readers that decide whether to apply it fail closed.
    .OUTPUTS
        PSCustomObject with ConfigAvailable, Required, Mode, Profile,
        ApprovedBrowsers, ApplicationCatalog, CommitState, ActiveProfile,
        ActiveProfileRecorded and InstallState.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [AllowNull()]
        [object]$ClassroomState = $null,

        [AllowNull()]
        [string]$OpenPathRoot = ''
    )

    $names = @(
        'enableNonAdminAppControl',
        'nonAdminAppControlMode',
        'appControlProfile',
        'approvedStudentBrowsers',
        'approvedApplicationCatalog',
        'classroomAppControl',
        'appControlCommitState',
        'activeAppControlProfile',
        'installState',
        'appControlMsiRulesEnabled',
        'appControlDllRulesEnabled'
    )
    $raw = @{}
    foreach ($name in $names) {
        $raw[$name] = @{ Present = $false; Value = $null }
    }
    if ($Config -is [System.Collections.IDictionary]) {
        # Keys are matched by name, not with Contains(): a generic Dictionary
        # only implements IDictionary.Contains explicitly.
        $configKeys = @($Config.Keys | ForEach-Object { [string]$_ })
        foreach ($name in $names) {
            if ($configKeys -contains $name) {
                $raw[$name] = @{ Present = $true; Value = $Config[$name] }
            }
        }
    }
    elseif ($null -ne $Config) {
        foreach ($name in $names) {
            $property = $Config.PSObject.Properties[$name]
            if ($property) {
                $raw[$name] = @{ Present = $true; Value = $property.Value }
            }
        }
    }

    $required = $true
    if ($raw['enableNonAdminAppControl'].Present) {
        $required = [bool]$raw['enableNonAdminAppControl'].Value
    }

    $mode = 'Enforced'
    if ($raw['nonAdminAppControlMode'].Present -and
        -not [string]::IsNullOrWhiteSpace([string]$raw['nonAdminAppControlMode'].Value)) {
        $mode = [string]$raw['nonAdminAppControlMode'].Value
    }

    $profile = 'ManagedBrowserCompatibility'
    if ($raw['appControlProfile'].Present -and
        -not [string]::IsNullOrWhiteSpace([string]$raw['appControlProfile'].Value)) {
        $profile = [string]$raw['appControlProfile'].Value
    }

    $approvedBrowsers = @('Firefox')
    if ($raw['approvedStudentBrowsers'].Present) {
        # Blank entries (a null value, '' or whitespace) name no browser; an
        # empty result keeps Firefox, as the repair always did.
        $configuredBrowsers = @(
            @($raw['approvedStudentBrowsers'].Value) |
                ForEach-Object { [string]$_ } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
        if ($configuredBrowsers.Count -gt 0) {
            $approvedBrowsers = @($configuredBrowsers)
        }
    }

    $applicationCatalog = $null
    if ($raw['approvedApplicationCatalog'].Present) {
        $applicationCatalog = $raw['approvedApplicationCatalog'].Value
    }

    $commitState = ''
    if ($raw['appControlCommitState'].Present) {
        $commitState = [string]$raw['appControlCommitState'].Value
    }

    $activeProfile = ''
    $activeProfileRecorded = [bool]$raw['activeAppControlProfile'].Present
    if ($activeProfileRecorded) {
        $activeProfile = [string]$raw['activeAppControlProfile'].Value
    }

    $installState = ''
    if ($raw['installState'].Present) {
        $installState = [string]$raw['installState'].Value
    }

    $operatorMode = [string]$mode
    $classroomAppControl = $raw['classroomAppControl'].Value
    $classroomAvailable = $false
    if ($null -ne $classroomAppControl) {
        if ($classroomAppControl -is [System.Collections.IDictionary]) {
            if ($classroomAppControl.Contains('available')) {
                $classroomAvailable = [bool]$classroomAppControl['available']
            }
        }
        elseif ($classroomAppControl.PSObject.Properties['available']) {
            $classroomAvailable = [bool]$classroomAppControl.available
        }
    }

    # The classroom list only refines a boundary the operator enabled: with
    # enableNonAdminAppControl = false the PC stays without AppLocker even when
    # the server sends appControl, and the strict profile ignores it entirely.
    $classroomFeatureActive = [bool]($required -and $profile -eq 'ManagedBrowserCompatibility' -and $classroomAvailable)
    $classroomStateValue = 'none'
    $classroomApplications = @()
    $effectiveMode = $operatorMode

    if ($classroomFeatureActive) {
        $rawApplications = @()
        if ($null -ne $classroomAppControl) {
            if ($classroomAppControl -is [System.Collections.IDictionary]) {
                if ($classroomAppControl.Contains('approvedApplications')) {
                    $rawApplications = @($classroomAppControl['approvedApplications'])
                }
            }
            elseif ($classroomAppControl.PSObject.Properties['approvedApplications']) {
                $rawApplications = @($classroomAppControl.approvedApplications)
            }
        }
        if (Get-Command -Name Select-OpenPathApprovableClassroomApplications -ErrorAction SilentlyContinue) {
            $classroomApplications = @(Select-OpenPathApprovableClassroomApplications -Applications $rawApplications)
        }
        else {
            $classroomApplications = @($rawApplications)
        }

        $stateRecord = $null
        if ($PSBoundParameters.ContainsKey('ClassroomState')) {
            $stateRecord = $ClassroomState
        }
        elseif (Get-Command -Name Read-OpenPathAppControlClassroomState -ErrorAction SilentlyContinue) {
            try {
                $stateRoot = $OpenPathRoot
                if ([string]::IsNullOrWhiteSpace($stateRoot)) {
                    if ($script:OpenPathRoot) {
                        $stateRoot = [string]$script:OpenPathRoot
                    }
                    elseif (Get-Command -Name Resolve-OpenPathWindowsRoot -ErrorAction SilentlyContinue) {
                        $stateRoot = Resolve-OpenPathWindowsRoot
                    }
                    else {
                        $stateRoot = 'C:\OpenPath'
                    }
                }
                $stateRecord = Read-OpenPathAppControlClassroomState -OpenPathRoot $stateRoot
            }
            catch {
                $stateRecord = $null
            }
        }

        $desiredState = 'class'
        if ($stateRecord -is [string]) {
            if ($stateRecord -in @('free', 'class')) {
                $desiredState = $stateRecord
            }
        }
        elseif ($null -ne $stateRecord) {
            if ($stateRecord -is [System.Collections.IDictionary]) {
                if ($stateRecord.Contains('DesiredState') -and [string]$stateRecord['DesiredState'] -in @('free', 'class')) {
                    $desiredState = [string]$stateRecord['DesiredState']
                }
            }
            elseif ($stateRecord.PSObject.Properties['DesiredState'] -and
                [string]$stateRecord.DesiredState -in @('free', 'class')) {
                $desiredState = [string]$stateRecord.DesiredState
            }
        }
        $classroomStateValue = $desiredState
        $effectiveMode = if ($operatorMode -eq 'AuditOnly' -or $desiredState -eq 'free') { 'AuditOnly' } else { 'Enforced' }
    }
    $classroomListHash = ''
    if (Get-Command -Name Get-OpenPathClassroomApplicationListHash -ErrorAction SilentlyContinue) {
        $classroomListHash = Get-OpenPathClassroomApplicationListHash -Applications $classroomApplications
    }

    $msiRulesEnabled = $false
    $dllRulesEnabled = $false
    foreach ($ruleFlagName in @('appControlMsiRulesEnabled', 'appControlDllRulesEnabled')) {
        $ruleFlagPresent = [bool]$raw[$ruleFlagName].Present
        $ruleFlagValue = $raw[$ruleFlagName].Value
        $ruleFlagEnabled = $false
        if ($ruleFlagPresent -and $null -ne $ruleFlagValue) {
            if ($ruleFlagValue -is [bool]) {
                $ruleFlagEnabled = [bool]$ruleFlagValue
            }
            elseif ($ruleFlagValue -is [string]) {
                $ruleFlagEnabled = ([string]$ruleFlagValue).Trim().ToLowerInvariant() -in @('true', '1', 'yes', 'on', 'enabled')
            }
            else {
                try { $ruleFlagEnabled = [bool]$ruleFlagValue } catch { $ruleFlagEnabled = $false }
            }
        }
        if ($ruleFlagName -eq 'appControlMsiRulesEnabled') { $msiRulesEnabled = $ruleFlagEnabled }
        else { $dllRulesEnabled = $ruleFlagEnabled }
    }
    if ($profile -eq 'StrictApplicationAllowlist') {
        $msiRulesEnabled = $true
        $dllRulesEnabled = $true
    }

    return [pscustomobject][ordered]@{
        ConfigAvailable        = [bool]($null -ne $Config)
        Required               = [bool]$required
        Mode                   = [string]$effectiveMode
        OperatorMode           = [string]$operatorMode
        Profile                = [string]$profile
        ApprovedBrowsers       = @($approvedBrowsers)
        ApplicationCatalog     = $applicationCatalog
        CommitState            = [string]$commitState
        ActiveProfile          = [string]$activeProfile
        ActiveProfileRecorded  = [bool]$activeProfileRecorded
        InstallState           = [string]$installState
        ClassroomFeatureActive = [bool]$classroomFeatureActive
        ClassroomState         = [string]$classroomStateValue
        ClassroomApplications  = @($classroomApplications)
        ClassroomListHash      = [string]$classroomListHash
        MsiRulesEnabled        = [bool]$msiRulesEnabled
        DllRulesEnabled        = [bool]$dllRulesEnabled
    }
}

function Get-OpenPathAppControlInformationalReasonCodes {
    <#
    .SYNOPSIS
        Returns reason codes that travel in reports without degrading health.
    .DESCRIPTION
        Informational codes explain a condition that does not make the boundary
        unhealthy, so the posture carries them in ReasonCodes without generating
        an Issue.
    .OUTPUTS
        string[]
    #>
    [CmdletBinding()]
    param()

    return @('appcontrol_running_apps_not_closed')
}

function Get-OpenPathAppControlPosture {
    <#
    .SYNOPSIS
        Turns the configured intent and one AppControl observation into a verdict.
    .DESCRIPTION
        Pure unless -Observation is omitted, in which case it resolves
        Get-OpenPathNonAdminAppControlHealth by name and calls it. Never throws:
        an unavailable or invalid observation is reported as
        appcontrol_health_check_unavailable. Reason codes are ordered as the
        observation's codes, the profile mismatch and the uncommitted state,
        without duplicates; Issues carries the text of each code.
    .OUTPUTS
        PSCustomObject with Required, ConfigAvailable, Intent, Observation,
        ObservationError, BoundaryHealthy, ProfileMismatch, Uncommitted,
        NeedsRepair, NeedsCommit, Healthy, ReasonCodes, Issues and
        RecoveryEligibleIssues.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [string]$OpenPathRoot = '',

        [AllowNull()]
        [object]$Observation
    )

    $intent = Get-OpenPathAppControlIntent -Config $Config -OpenPathRoot $OpenPathRoot
    $observationPassed = $PSBoundParameters.ContainsKey('Observation')
    $observed = $null
    $observationError = ''
    $observationValid = $false

    if ($intent.Required -and $intent.ConfigAvailable) {
        if ($observationPassed) {
            $observed = $Observation
        }
        elseif (Get-Command -Name 'Get-OpenPathNonAdminAppControlHealth' -ErrorAction SilentlyContinue) {
            try {
                $healthParameters = @{
                    Mode               = $intent.Mode
                    ApprovedBrowsers   = $intent.ApprovedBrowsers
                    Profile            = $intent.Profile
                    ApplicationCatalog = $intent.ApplicationCatalog
                }
                $healthParameters['ClassroomApplications'] = @($intent.ClassroomApplications)
                if (-not [string]::IsNullOrWhiteSpace($OpenPathRoot)) {
                    $healthParameters['OpenPathRoot'] = $OpenPathRoot
                }
                $healthCommand = Get-Command -Name 'Get-OpenPathNonAdminAppControlHealth' -ErrorAction SilentlyContinue
                if ($healthCommand -and $healthCommand.PSObject.Properties['Parameters'] -and
                    $null -ne $healthCommand.Parameters -and
                    $healthCommand.Parameters.ContainsKey('EnforceMsiRules')) {
                    $healthParameters['EnforceMsiRules'] = [bool]$intent.MsiRulesEnabled
                }
                if ($healthCommand -and $healthCommand.PSObject.Properties['Parameters'] -and
                    $null -ne $healthCommand.Parameters -and
                    $healthCommand.Parameters.ContainsKey('EnforceDllRules')) {
                    $healthParameters['EnforceDllRules'] = [bool]$intent.DllRulesEnabled
                }
                $observed = Get-OpenPathNonAdminAppControlHealth @healthParameters
            }
            catch {
                $observed = $null
                $observationError = [string]$_.Exception.Message
            }
        }
        else {
            $observationError = 'health_command_unavailable'
        }

        if ($null -ne $observed -and $observed.PSObject.Properties['Healthy']) {
            $observationValid = $true
        }
        elseif ([string]::IsNullOrWhiteSpace($observationError)) {
            $observationError = 'invalid_result'
        }
    }

    $observationCodes = @()
    if ($observationValid -and $observed.PSObject.Properties['ReasonCodes']) {
        $observationCodes = @(
            $observed.ReasonCodes |
                ForEach-Object { [string]$_ } |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        )
    }
    $informationalCodes = @(Get-OpenPathAppControlInformationalReasonCodes)
    $blockingObservationCodes = @($observationCodes | Where-Object { $informationalCodes -notcontains [string]$_ })
    $boundaryHealthy = [bool]($observationValid -and [bool]$observed.Healthy -and $blockingObservationCodes.Count -eq 0)

    $profileMismatch = $false
    if ($intent.Profile -eq 'StrictApplicationAllowlist' -and -not $intent.ActiveProfileRecorded) {
        $profileMismatch = $true
    }
    elseif ($intent.ActiveProfileRecorded) {
        $activeProfile = [string]$intent.ActiveProfile
        if ([string]::IsNullOrWhiteSpace($activeProfile) -or
            $activeProfile -eq 'none' -or
            -not $activeProfile.Equals([string]$intent.Profile, [System.StringComparison]::OrdinalIgnoreCase)) {
            $profileMismatch = $true
        }
    }

    $uncommitted = [bool](([string]$intent.CommitState) -ne 'committed')
    $requiredAndAvailable = [bool]($intent.Required -and $intent.ConfigAvailable)
    $needsRepair = [bool]($requiredAndAvailable -and (-not $boundaryHealthy -or $profileMismatch))
    $needsCommit = [bool]($requiredAndAvailable -and ($uncommitted -or $profileMismatch))
    $healthy = if (-not $intent.Required) {
        $true
    }
    else {
        [bool]($requiredAndAvailable -and $boundaryHealthy -and -not $uncommitted -and -not $profileMismatch)
    }

    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not [string]::IsNullOrWhiteSpace($Code) -and -not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    if (-not $intent.Required) {
        # Not required: no observation, no codes, healthy.
    }
    elseif (-not $intent.ConfigAvailable) {
        & $addReasonCode 'configuration_unavailable'
    }
    else {
        foreach ($code in @($observationCodes)) {
            & $addReasonCode ([string]$code)
        }
        if (-not $observationValid) {
            & $addReasonCode 'appcontrol_health_check_unavailable'
        }
        elseif (-not [bool]$observed.Healthy -and $observationCodes.Count -eq 0) {
            & $addReasonCode 'appcontrol_health_check_unavailable'
        }
        if ($profileMismatch) {
            & $addReasonCode 'appcontrol_profile_mismatch'
        }
        if ($uncommitted) {
            & $addReasonCode 'appcontrol_uncommitted'
        }
    }

    $issueTexts = @{
        'appcontrol_capability_unavailable'          = 'AppControl capability unavailable'
        'appcontrol_browser_inventory_degraded'      = 'Browser inventory is degraded'
        'appcontrol_restricted_target_missing'       = 'OpenPath-Restricted target is missing'
        'appcontrol_appidsvc_not_running'            = 'AppIDSvc is not running'
        'appcontrol_filter_driver_not_running'       = 'applockerfltr driver is not running'
        'appcontrol_local_policy_absent'             = 'AppControl local policy is absent'
        'appcontrol_local_policy_invalid'            = 'AppControl local policy is invalid'
        'appcontrol_effective_policy_absent'         = 'AppControl effective policy is absent'
        'appcontrol_effective_policy_invalid'        = 'AppControl effective policy invalid'
        'appcontrol_runtime_evaluation_unavailable'  = 'AppControl runtime evaluation unavailable'
        'appcontrol_runtime_evaluation_failed'       = 'AppControl runtime evaluation failed'
        'appcontrol_runtime_arbitrary_exe_allowed'   = 'AppControl arbitrary executable is allowed'
        'appcontrol_runtime_edge_allowed'            = 'AppControl Edge executable is allowed'
        'appcontrol_runtime_firefox_not_allowed'     = 'AppControl Firefox executable is not allowed'
        'appcontrol_probe_cleanup_failed'            = 'AppControl probe cleanup failed'
        'appcontrol_health_check_unavailable'        = 'AppControl structured health check unavailable'
        'strict_catalog_invalid'                     = 'Strict application approval catalog is invalid'
        'strict_required_rule_missing'               = 'Strict AppControl required rule is missing'
        'strict_effective_policy_mismatch'           = 'Strict AppControl effective policy does not match the configured profile'
        'strict_runtime_probe_failed'                = 'Strict AppControl runtime probe failed'
        'appcontrol_recovery_required'               = 'AppControl transition is incomplete; repair is deferred'
        'appcontrol_recovery_check_unavailable'      = 'AppControl recovery check unavailable'
        'appcontrol_windows_runtime_inventory_failed' = 'Windows runtime inventory for AppControl failed'
        'appcontrol_inbox_packaged_app_denied'       = 'AppControl denies an inbox Microsoft packaged app'
        'appcontrol_mdm_policy_absent'               = 'AppControl MDM policy is absent'
        'appcontrol_mdm_policy_mismatch'             = 'AppControl MDM policy does not match the desired policy'
        'appcontrol_mdm_write_failed'                = 'AppControl MDM policy write failed'
        'configuration_unavailable'                  = 'Configuration unavailable for AppControl checks'
    }

    $issues = [System.Collections.Generic.List[string]]::new()
    foreach ($code in $reasonCodes) {
        $text = ''
        if ($code -eq 'appcontrol_profile_mismatch') {
            $text = "AppControl active profile does not match configured profile ($($intent.Profile))"
        }
        elseif ($code -eq 'appcontrol_uncommitted') {
            if ([string]::IsNullOrWhiteSpace([string]$intent.CommitState)) {
                $text = 'AppControl commit state is uncommitted'
            }
            else {
                $text = "AppControl commit state is uncommitted ($($intent.CommitState))"
            }
        }
        elseif ($issueTexts.ContainsKey($code)) {
            $text = [string]$issueTexts[$code]
        }
        if (-not [string]::IsNullOrWhiteSpace($text) -and -not $issues.Contains($text)) {
            [void]$issues.Add($text)
        }
    }

    $recoveryEligibleIssues = [System.Collections.Generic.List[string]]::new()
    if ($requiredAndAvailable) {
        if ($profileMismatch) {
            [void]$recoveryEligibleIssues.Add('AppControl profile mismatch')
        }
        if ($uncommitted) {
            [void]$recoveryEligibleIssues.Add('AppControl uncommitted')
        }
    }

    return [pscustomobject][ordered]@{
        Required               = [bool]$intent.Required
        ConfigAvailable        = [bool]$intent.ConfigAvailable
        Intent                 = $intent
        Observation            = $observed
        ObservationError       = [string]$observationError
        BoundaryHealthy        = [bool]$boundaryHealthy
        ProfileMismatch        = [bool]$profileMismatch
        Uncommitted            = [bool]$uncommitted
        NeedsRepair            = [bool]$needsRepair
        NeedsCommit            = [bool]$needsCommit
        Healthy                = [bool]$healthy
        ReasonCodes            = @($reasonCodes.ToArray())
        Issues                 = @($issues.ToArray())
        RecoveryEligibleIssues = @($recoveryEligibleIssues.ToArray())
    }
}
