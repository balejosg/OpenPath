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

    if (-not $PSBoundParameters.ContainsKey('FailureModeState') -and $null -eq $FailureModeState -and (Get-Command -Name Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue)) {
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

function Get-OpenPathStaleFailsafeControlDomains {
    # the only domains a stale-whitelist fail-safe leaves open: the hosts of the configured whitelist and API URLs.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config
    )

    $domains = @()
    foreach ($name in 'whitelistUrl', 'apiUrl') {
        if ($null -eq $Config -or -not $Config.PSObject.Properties[$name]) { continue }
        $hostName = Get-HostFromUrl -Url $Config.$name
        if ($hostName) { $domains += $hostName }
    }
    return @($domains | Sort-Object -Unique)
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

function Resolve-OpenPathProtectedModeRestoreEligibility {
    # pure decision rule for restoring protected mode, with explicit transitions for exits from portal or DNS failure-open mode.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$PolicyState = $null,

        [ValidateSet('Reconcile', 'ExitCaptivePortal', 'ExitDnsOpenMode')]
        [string]$Transition = 'Reconcile'
    )

    $isDisabled = $false
    $portalModeActive = $false
    $failureModeOpenActive = $false
    if ($PolicyState) {
        if ($PolicyState.PSObject.Properties['IsDisabled']) {
            $isDisabled = [bool]$PolicyState.IsDisabled
        }
        elseif ($PolicyState.PSObject.Properties['FailOpenActive']) {
            $isDisabled = [bool]$PolicyState.FailOpenActive
        }
        if ($PolicyState.PSObject.Properties['PortalModeActive']) {
            $portalModeActive = [bool]$PolicyState.PortalModeActive
        }
        if ($PolicyState.PSObject.Properties['FailureModeOpenActive']) {
            $failureModeOpenActive = [bool]$PolicyState.FailureModeOpenActive
        }
    }

    $blockingReasons = [System.Collections.Generic.List[string]]::new()
    if ($isDisabled) {
        $blockingReasons.Add('classroom_disabled')
    }
    if ($portalModeActive -and $Transition -ne 'ExitCaptivePortal') {
        $blockingReasons.Add('captive_portal_active')
    }
    if ($failureModeOpenActive -and $Transition -ne 'ExitDnsOpenMode') {
        $blockingReasons.Add('dns_failure_open_active')
    }
    if ($Transition -eq 'Reconcile' -and
        $blockingReasons.Count -eq 0 -and
        $PolicyState -and
        $PolicyState.PSObject.Properties['ProtectedModeEligible'] -and
        -not [bool]$PolicyState.ProtectedModeEligible) {
        $blockingReasons.Add('policy_ineligible')
    }

    return [PSCustomObject]@{
        Allowed         = ($blockingReasons.Count -eq 0)
        Transition      = $Transition
        Reason          = $(if ($blockingReasons.Count -eq 0) { '' } else { [string]$blockingReasons[0] })
        BlockingReasons = @($blockingReasons)
    }
}

function Get-OpenPathCurrentEndpointPolicyState {
    # safely reads the current endpoint policy state from disk without assuming optional modules are loaded.
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$OpenPathRoot = $null,

        [AllowNull()]
        [object]$WhitelistSections = $null,

        [AllowNull()]
        [Nullable[bool]]$PortalModeActive = $null,

        [AllowNull()]
        [object]$FailureModeState = $null
    )

    $explicitRoot = -not [string]::IsNullOrWhiteSpace($OpenPathRoot)
    $resolvedRoot = $OpenPathRoot
    if ([string]::IsNullOrWhiteSpace($resolvedRoot) -and -not [string]::IsNullOrWhiteSpace([string]$script:OpenPathRoot)) {
        $resolvedRoot = [string]$script:OpenPathRoot
    }
    if ([string]::IsNullOrWhiteSpace($resolvedRoot) -and (Get-Command -Name 'Resolve-OpenPathWindowsRoot' -ErrorAction SilentlyContinue)) {
        try {
            $resolvedRoot = Resolve-OpenPathWindowsRoot
        }
        catch {
            $resolvedRoot = $null
        }
    }
    if ([string]::IsNullOrWhiteSpace($resolvedRoot)) {
        $resolvedRoot = 'C:\OpenPath'
    }
    $resolvedRoot = ([string]$resolvedRoot).Trim().TrimEnd([char[]]@('\', '/'))
    if ([string]::IsNullOrWhiteSpace($resolvedRoot)) {
        $resolvedRoot = 'C:\OpenPath'
    }
    try {
        $dataDirectory = Join-Path $resolvedRoot 'data' -ErrorAction Stop
        $whitelistPath = Join-Path $dataDirectory 'whitelist.txt' -ErrorAction Stop
        $portalMarkerPath = Join-Path $dataDirectory 'captive-portal-active.json' -ErrorAction Stop
        $failureModePath = Join-Path $dataDirectory 'dns-failure-mode.json' -ErrorAction Stop
    }
    catch {
        $dataDirectory = "$resolvedRoot\data"
        $whitelistPath = "$dataDirectory\whitelist.txt"
        $portalMarkerPath = "$dataDirectory\captive-portal-active.json"
        $failureModePath = "$dataDirectory\dns-failure-mode.json"
    }

    if ($null -eq $WhitelistSections) {
        $whitelistSectionsCommand = Get-Command -Name 'Get-OpenPathWhitelistSectionsFromFile' -ErrorAction SilentlyContinue
        if ($whitelistSectionsCommand) {
            try {
                $WhitelistSections = Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath
            }
            catch {
                $WhitelistSections = $null
            }
        }
        else {
            $isDisabled = $false
            try {
                if (Test-Path -LiteralPath $whitelistPath -PathType Leaf -ErrorAction SilentlyContinue) {
                    $lines = @(Get-Content -LiteralPath $whitelistPath -ErrorAction Stop)
                    foreach ($line in $lines) {
                        if (([string]$line).Trim() -match '^#\s*DESACTIVADO\b') {
                            $isDisabled = $true
                            break
                        }
                    }
                }
            }
            catch {
                $isDisabled = $false
            }
            $WhitelistSections = [PSCustomObject]@{ IsDisabled = $isDisabled }
        }
        if ($null -eq $WhitelistSections -or -not $WhitelistSections.PSObject.Properties['IsDisabled']) {
            $WhitelistSections = [PSCustomObject]@{ IsDisabled = $false }
        }
    }

    $resolvedPortalMode = $false
    if ($null -ne $PortalModeActive) {
        $resolvedPortalMode = [bool]$PortalModeActive
    }
    else {
        if (Test-Path -LiteralPath $portalMarkerPath -PathType Leaf -ErrorAction SilentlyContinue) {
            $resolvedPortalMode = $true
        }
        elseif (-not $explicitRoot -and (Get-Command -Name 'Test-OpenPathCaptivePortalModeActive' -ErrorAction SilentlyContinue)) {
            try {
                $resolvedPortalMode = [bool](Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore)
            }
            catch {
                $resolvedPortalMode = $false
            }
        }
    }

    if ($null -eq $FailureModeState) {
        $failureModeStateCommand = Get-Command -Name 'Read-OpenPathDnsFailureModeState' -ErrorAction SilentlyContinue
        if ($failureModeStateCommand) {
            try {
                $FailureModeState = Read-OpenPathDnsFailureModeState -OpenPathRoot $resolvedRoot
            }
            catch {
                $FailureModeState = $null
            }
        }
        else {
            if (Test-Path -LiteralPath $failureModePath -PathType Leaf -ErrorAction SilentlyContinue) {
                try {
                    $parsed = Get-Content -LiteralPath $failureModePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    if ($parsed -and
                        $parsed.PSObject.Properties['mode'] -and
                        [string]$parsed.mode -in @('protected', 'open')) {
                        $FailureModeState = $parsed
                    }
                    else {
                        $FailureModeState = $null
                    }
                }
                catch {
                    $FailureModeState = $null
                }
            }
        }
    }

    return Get-OpenPathEndpointPolicyState `
        -WhitelistSections $WhitelistSections `
        -PortalModeActive:$resolvedPortalMode `
        -FailureModeState $FailureModeState
}
