function New-OpenPathEndpointStateRepairPlan {
    # builds an ordered list of repair action names for the given $Mode and $PolicyState; used by the watchdog to drive endpoint remediation without calling actions directly.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [ValidateSet('ApplyWhitelist', 'FailOpen', 'FailOpenMarkerOnly', 'CachedWhitelist')]
        [string]$Mode = 'CachedWhitelist',

        [bool]$QueueChanged = $false,

        [bool]$EnableBrowserPolicies = $false
    )

    $actions = @()
    # Learned runtime dependencies survive a disabled classroom: they carry their
    # own TTL and are re-filtered against the current whitelist whenever Acrylic
    # hosts are generated, so clearing them here only forced every class to
    # relearn each first visit (Linux never clears them either).
    if ($Mode -eq 'FailOpen') {
        $actions += 'RestoreOriginalDns'
        $actions += 'RemoveFirewall'
        $actions += 'RemoveBrowserPolicy'
    }
    elseif ($Mode -eq 'FailOpenMarkerOnly') {
        # Marker-only fail-open has nothing to repair.
    }
    elseif ($Mode -eq 'ApplyWhitelist') {
        $restoreProtectedMode = [bool]($PolicyState.PSObject.Properties['ProtectedModeEligible'] -and $PolicyState.ProtectedModeEligible)
        if (Get-Command -Name 'Resolve-OpenPathProtectedModeRestoreEligibility' -ErrorAction SilentlyContinue) {
            $eligibility = Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $PolicyState -Transition Reconcile
            $restoreProtectedMode = [bool]$eligibility.Allowed
        }
        if ($restoreProtectedMode) {
            $actions += 'RestoreProtectedMode'
        }
        if ($EnableBrowserPolicies) {
            $actions += 'SetAllBrowserPolicy'
        }
        if ($restoreProtectedMode) {
            $actions += 'RestoreProtectedModeNoRestart'
        }
    }
    elseif ($QueueChanged -and $PolicyState.ProtectedModeEligible) {
        $actions += 'RestoreProtectedMode'
    }

    return [PSCustomObject]@{
        Mode = $Mode
        Actions = @($actions)
        QueueChanged = [bool]$QueueChanged
        ProtectedModeEligible = [bool]$PolicyState.ProtectedModeEligible
    }
}

function Get-OpenPathEndpointDnsEngine {
    # the DNS engine that repairs act on, named as it is logged, and whether a switch is in progress
    $state = if (Get-Command -Name 'Get-OpenPathDnsEngineState' -ErrorAction SilentlyContinue) { Get-OpenPathDnsEngineState } else { $null }
    return [PSCustomObject]@{
        Name = if ($state -and $state.ActiveEngine -eq 'openpathd') { 'openpathd' } else { 'Acrylic' }
        Switching = [bool]($state -and $state.Phase -eq 'switching')
    }
}

function New-OpenPathWatchdogProtectedModeRepairPlan {
    # inspects DNS engine, DNS, firewall, and local-DNS health flags and returns an action list and issue list needed to restore protected mode; returns empty actions when $PolicyState.ProtectedModeEligible is false.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$PolicyState,

        [bool]$AcrylicServiceRunning = $true,

        [bool]$AcrylicServiceAutoStart = $true,

        [bool]$DnsResolutionHealthy = $true,

        [bool]$DnsSinkholeHealthy = $true,

        [bool]$FirewallActive = $true,

        [bool]$LocalDnsConfigured = $true,

        [string[]]$AffectedLocalDnsAdapterNames = @(),

        [bool]$BridgeFiltersDetected = $false,

        [string[]]$AffectedBridgeFilterAdapterNames = @()
    )

    $issues = @()
    $recoveryEligibleIssues = @()
    $actions = @()

    if (-not $PolicyState.ProtectedModeEligible) {
        return [PSCustomObject]@{
            Actions = @()
            Issues = @()
            RecoveryEligibleIssues = @()
        }
    }

    # The Acrylic names in parameters and actions stand for the active engine.
    if (-not $AcrylicServiceRunning) {
        $serviceIssue = "$((Get-OpenPathEndpointDnsEngine).Name) service not running"
        $issues += $serviceIssue
        $recoveryEligibleIssues += $serviceIssue
        $actions += 'StartAcrylicService'
    }

    # Not a health issue on its own (the engine is running now), but a manual or
    # disabled start type leaves the next real boot without DNS until a task
    # starts it, so repair it quietly.
    if (-not $AcrylicServiceAutoStart) {
        $actions += 'SetAcrylicServiceAutoStart'
    }

    if (-not $DnsResolutionHealthy) {
        $issues += 'DNS resolution failed for allowed domain'
        $recoveryEligibleIssues += 'DNS resolution failed for allowed domain'
        $actions += 'RestartAcrylicService'
    }

    if (-not $DnsSinkholeHealthy) {
        $issues += 'DNS sinkhole not working'
        $recoveryEligibleIssues += 'DNS sinkhole not working'
    }

    if (-not $FirewallActive) {
        $issues += 'Firewall rules not active'
        $recoveryEligibleIssues += 'Firewall rules not active'
        $actions += 'SetOpenPathFirewall'
    }

    if (-not $LocalDnsConfigured) {
        $adapterSuffix = ''
        if (@($AffectedLocalDnsAdapterNames).Count -gt 0) {
            $adapterSuffix = ": $(@($AffectedLocalDnsAdapterNames) -join ', ')"
        }
        $issues += "Local DNS not configured$adapterSuffix"
        $recoveryEligibleIssues += "Local DNS not configured$adapterSuffix"
        $actions += 'SetLocalDns'
    }

    if ($BridgeFiltersDetected) {
        $adapterSuffix = ''
        if (@($AffectedBridgeFilterAdapterNames).Count -gt 0) {
            $adapterSuffix = ": $(@($AffectedBridgeFilterAdapterNames) -join ', ')"
        }
        $issues += "Bridged VM networking detected$adapterSuffix"
        $recoveryEligibleIssues += "Bridged VM networking detected$adapterSuffix"
        $actions += 'DisableBridgeFilters'
    }

    return [PSCustomObject]@{
        Actions = @($actions)
        Issues = @($issues)
        RecoveryEligibleIssues = @($recoveryEligibleIssues)
    }
}

function Invoke-OpenPathEndpointStateRepairPlan {
    # executes each action in $Plan.Actions in order, dispatching to the appropriate subsystem function; returns the list of actions that were applied.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Plan,

        [AllowNull()]
        [object]$Config,

        [AllowNull()]
        [string[]]$BlockedPaths = @()
    )

    $applied = @()
    # Phase 7 P2: per-step evidence for the runtime dependency stamp. A stamp is
    # only valid after a successful Acrylic restart and a DNS client flush, so
    # the caller must be able to observe both from the plan execution.
    $acrylicRunning = $null
    $dnsFlushed = $null
    foreach ($action in @($Plan.Actions)) {
        $suppressedAction = $false
        switch ($action) {
            'RestoreOriginalDns' {
                Restore-OriginalDNS
            }
            'RemoveFirewall' {
                Remove-OpenPathFirewall
            }
            'RemoveBrowserPolicy' {
                Remove-BrowserPolicy -PreserveFirefoxManagedExtension
            }
            'RestoreProtectedMode' {
                $protectedModeResult = Restore-OpenPathProtectedMode -Config $Config -PassThru
                if ($protectedModeResult -is [PSCustomObject] -and
                    $protectedModeResult.PSObject.Properties['Suppressed'] -and
                    [bool]$protectedModeResult.Suppressed) {
                    $suppressedAction = $true
                }
                elseif ($protectedModeResult -is [PSCustomObject]) {
                    if ($null -ne $protectedModeResult.Restarted) { $acrylicRunning = [bool]$protectedModeResult.Restarted }
                    if ($null -ne $protectedModeResult.Flushed) { $dnsFlushed = [bool]$protectedModeResult.Flushed }
                }
            }
            'RestoreProtectedModeNoRestart' {
                $protectedModeResult = Restore-OpenPathProtectedMode -Config $Config -SkipAcrylicRestart -PassThru
                if ($protectedModeResult -is [PSCustomObject] -and
                    $protectedModeResult.PSObject.Properties['Suppressed'] -and
                    [bool]$protectedModeResult.Suppressed) {
                    $suppressedAction = $true
                }
                elseif ($protectedModeResult -is [PSCustomObject]) {
                    if ($null -ne $protectedModeResult.Flushed) { $dnsFlushed = [bool]$protectedModeResult.Flushed }
                }
            }
            'SetAllBrowserPolicy' {
                Set-AllBrowserPolicy -BlockedPaths $BlockedPaths -Config $Config
            }
            'StartAcrylicService' {
                Write-OpenPathLog "Watchdog: $((Get-OpenPathEndpointDnsEngine).Name) service not running, attempting restart..." -Level WARN
                $acrylicRunning = [bool](Start-OpenPathDnsEngine)
            }
            'SetAcrylicServiceAutoStart' {
                Write-OpenPathLog "Watchdog: $((Get-OpenPathEndpointDnsEngine).Name) service is not set to start automatically, fixing..." -Level WARN
                $null = Set-OpenPathDnsEngineAutoStart
            }
            'RestartAcrylicService' {
                $engineName = (Get-OpenPathEndpointDnsEngine).Name
                Write-OpenPathLog "Watchdog: DNS resolution failed, restarting $engineName..." -Level WARN
                $acrylicRunning = [bool](Restart-OpenPathDnsEngine)
                # openpathd confirms its own reload; Acrylic needs time to settle.
                if ($engineName -eq 'Acrylic') { Start-Sleep -Seconds 3 }
            }
            'SetOpenPathFirewall' {
                Write-OpenPathLog "Watchdog: Firewall rules missing, reconfiguring..." -Level WARN
                if (-not $Config) {
                    $Config = Get-OpenPathConfig
                }
                $firewallParameters = @{ UpstreamDNS = $Config.primaryDNS }
                $acrylicPath = Get-AcrylicPath
                if ($acrylicPath) { $firewallParameters['AcrylicPath'] = $acrylicPath }
                Set-OpenPathFirewall @firewallParameters
            }
            'SetLocalDns' {
                Write-OpenPathLog "Watchdog: Local DNS not configured, fixing..." -Level WARN
                $null = Set-LocalDNS
                $dnsFlushed = $true
            }
            'DisableBridgeFilters' {
                Write-OpenPathLog "Watchdog: bridged VM networking detected, neutralizing bridge filters..." -Level WARN
                $bridgeExtraComponentIds = @()
                $bridgeAllowlist = @()
                if ($Config -and $Config.PSObject.Properties['bridgeFilterComponentIds']) {
                    $bridgeExtraComponentIds = @($Config.bridgeFilterComponentIds)
                }
                if ($Config -and $Config.PSObject.Properties['bridgeFilterAllowlist']) {
                    $bridgeAllowlist = @($Config.bridgeFilterAllowlist)
                }
                Disable-OpenPathBridgeFilters -ExtraComponentIds $bridgeExtraComponentIds -Allowlist $bridgeAllowlist
            }
        }

        if (-not $suppressedAction) {
            $applied += $action
        }
    }

    return [PSCustomObject]@{
        AppliedActions = @($applied)
        AcrylicRunning = $acrylicRunning
        DnsFlushed     = $dnsFlushed
    }
}
