function Get-OpenPathEndpointPolicyState {
    # derives the current endpoint policy flags from $WhitelistSections, the portal/stale-failsafe booleans, and the DNS failure-mode marker; returns a psobject with IsDisabled, PortalModeActive, StaleFailsafeActive, FailureModeOpenActive, and ProtectedModeEligible.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$WhitelistSections,

        [bool]$PortalModeActive = $false,

        [bool]$StaleFailsafeActive = $false,

        [AllowNull()]
        [object]$FailureModeState = $null
    )

    if ($null -eq $FailureModeState -and (Get-Command -Name Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue)) {
        try {
            $FailureModeState = Read-OpenPathDnsFailureModeState
        }
        catch {
            $FailureModeState = $null
        }
    }

    $isDisabled = $false
    if ($WhitelistSections -and $WhitelistSections.PSObject.Properties['IsDisabled']) {
        $isDisabled = [bool]$WhitelistSections.IsDisabled
    }

    $failureModeOpen = $false
    if ($FailureModeState -and $FailureModeState.PSObject.Properties['mode']) {
        $failureModeOpen = ([string]$FailureModeState.mode -eq 'open')
    }

    return [PSCustomObject]@{
        IsDisabled = $isDisabled
        FailOpenActive = $isDisabled
        PortalModeActive = [bool]$PortalModeActive
        StaleFailsafeActive = [bool]$StaleFailsafeActive
        FailureModeOpenActive = $failureModeOpen
        ProtectedModeEligible = (-not $PortalModeActive -and -not $isDisabled -and -not $failureModeOpen)
    }
}

function Get-OpenPathStaleFailsafeStatePath {
    # returns the stale-whitelist fail-safe marker path under the resolved OpenPath root.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$OpenPathRoot
    )

    $resolvedRoot = $OpenPathRoot
    if ([string]::IsNullOrWhiteSpace($resolvedRoot)) {
        if ($script:OpenPathRoot) {
            $resolvedRoot = [string]$script:OpenPathRoot
        }
        elseif (Get-Command -Name 'Resolve-OpenPathWindowsRoot' -ErrorAction SilentlyContinue) {
            $resolvedRoot = Resolve-OpenPathWindowsRoot
        }
        else {
            $resolvedRoot = 'C:\OpenPath'
        }
    }
    $resolvedRoot = ([string]$resolvedRoot).TrimEnd('\')
    return "$resolvedRoot\data\stale-failsafe-state.json"
}

function Read-OpenPathStaleFailsafeState {
    # reads the stale-whitelist fail-safe marker; never throws and reports unreadable content.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $active = $false
    try {
        $active = [bool](Test-Path -LiteralPath $Path)
    }
    catch {
        $active = $false
    }

    $state = [PSCustomObject]@{
        Active = $active
        Readable = $false
        EnteredAt = $null
        WhitelistAgeHours = $null
        ControlDomains = @()
    }
    if (-not $active) {
        return $state
    }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $state
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed) {
            return $state
        }

        $enteredAt = $null
        $whitelistAgeHours = $null
        $controlDomains = @()
        if ($parsed.PSObject.Properties['enteredAt']) {
            $enteredAt = $parsed.enteredAt
        }
        if ($parsed.PSObject.Properties['whitelistAgeHours']) {
            $whitelistAgeHours = [double]$parsed.whitelistAgeHours
        }
        if ($parsed.PSObject.Properties['controlDomains'] -and $parsed.controlDomains) {
            $controlDomains = @($parsed.controlDomains)
        }

        $state.Readable = $true
        $state.EnteredAt = $enteredAt
        $state.WhitelistAgeHours = $whitelistAgeHours
        $state.ControlDomains = $controlDomains
    }
    catch {
        $state.Readable = $false
    }

    return $state
}

function Get-OpenPathFailureModeSetting {
    # normalizes the configured failureMode; only a case-insensitive open selects the escape hatch.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config
    )

    if ($null -eq $Config -or -not $Config.PSObject.Properties['failureMode']) {
        return 'protected'
    }
    $value = [string]$Config.failureMode
    if ([string]::IsNullOrWhiteSpace($value)) {
        return 'protected'
    }
    if ($value.Trim().ToLowerInvariant() -eq 'open') {
        return 'open'
    }
    return 'protected'
}

function Test-OpenPathStaleFailsafeEntryDue {
    # returns true when the stale-whitelist fail-safe must be entered.
    [CmdletBinding()]
    param(
        [bool]$Enabled,

        [double]$MaxAgeHours,

        [double]$CachedAgeHours
    )

    if (-not $Enabled) {
        return $false
    }
    if ($MaxAgeHours -le 0) {
        return $false
    }
    return ($CachedAgeHours -ge $MaxAgeHours)
}

function Test-OpenPathDnsFailureModeExitDue {
    # returns true when the DNS failure mode can be closed: the proxy listens and resolution recovered.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$ModeState,

        [AllowNull()]
        [object]$ProxyState,

        [Nullable[bool]]$DnsResolutionHealthy = $null
    )

    $modeActive = $false
    if ($ModeState -and $ModeState.PSObject.Properties['mode']) {
        $modeActive = [string]$ModeState.mode -in @('protected', 'open')
    }
    if (-not $modeActive) {
        return $false
    }
    if (-not $ProxyState -or -not $ProxyState.PSObject.Properties['State']) {
        return $false
    }
    if ([string]$ProxyState.State -ne 'listening') {
        return $false
    }
    return ($DnsResolutionHealthy -eq $true)
}

function Resolve-OpenPathDnsFailureModeEntry {
    # resolves whether the watchdog enters the DNS failure mode and which variant to use.
    [CmdletBinding()]
    param(
        [string]$Status,

        [bool]$CheckpointRollbackFailed,

        [AllowNull()]
        [string]$DnsFailureClass,

        [bool]$PortalModeActive,

        [string]$FailureModeSetting
    )

    if ($Status -ne 'CRITICAL') {
        return 'none'
    }
    if (-not $CheckpointRollbackFailed) {
        return 'none'
    }
    if ([string]::IsNullOrWhiteSpace($DnsFailureClass)) {
        return 'none'
    }
    if ($PortalModeActive) {
        return 'none'
    }
    if ($FailureModeSetting -eq 'open') {
        return 'open'
    }
    return 'valve'
}

function Get-OpenPathEndpointModeState {
    # combines the whitelist, portal, stale fail-safe and DNS failure-mode signals into the
    # existing policy fields plus the DNS failure mode and the watchdog-reported status.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$OpenPathRoot,

        [AllowNull()]
        [object]$WhitelistSections,

        [bool]$PortalModeActive = $false,

        [AllowNull()]
        [string]$StaleFailsafeStatePath
    )

    if ([string]::IsNullOrWhiteSpace($StaleFailsafeStatePath)) {
        $StaleFailsafeStatePath = Get-OpenPathStaleFailsafeStatePath -OpenPathRoot $OpenPathRoot
    }
    $staleState = Read-OpenPathStaleFailsafeState -Path $StaleFailsafeStatePath

    $failureModeState = $null
    if (Get-Command -Name 'Read-OpenPathDnsFailureModeState' -ErrorAction SilentlyContinue) {
        try {
            $failureModeState = Read-OpenPathDnsFailureModeState -OpenPathRoot $OpenPathRoot
        }
        catch {
            $failureModeState = $null
        }
    }

    $dnsFailureMode = ''
    if ($failureModeState -and $failureModeState.PSObject.Properties['mode']) {
        $mode = [string]$failureModeState.mode
        if ($mode -in @('protected', 'open')) {
            $dnsFailureMode = $mode
        }
    }

    $policyState = Get-OpenPathEndpointPolicyState `
        -WhitelistSections $WhitelistSections `
        -PortalModeActive:$PortalModeActive `
        -StaleFailsafeActive:([bool]$staleState.Active) `
        -FailureModeState $failureModeState

    $reportedStatus = ''
    if ($policyState.IsDisabled -or $dnsFailureMode -eq 'open') {
        $reportedStatus = 'FAIL_OPEN'
    }
    elseif ($dnsFailureMode) {
        $reportedStatus = 'PROTECTED'
    }
    elseif ([bool]$staleState.Active) {
        $reportedStatus = 'STALE_FAILSAFE'
    }

    return [PSCustomObject]@{
        IsDisabled = $policyState.IsDisabled
        FailOpenActive = $policyState.FailOpenActive
        PortalModeActive = $policyState.PortalModeActive
        StaleFailsafeActive = $policyState.StaleFailsafeActive
        FailureModeOpenActive = $policyState.FailureModeOpenActive
        ProtectedModeEligible = $policyState.ProtectedModeEligible
        DnsFailureMode = $dnsFailureMode
        DnsFailureModeState = $failureModeState
        ReportedStatus = $reportedStatus
    }
}
