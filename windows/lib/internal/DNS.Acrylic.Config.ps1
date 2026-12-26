function Get-OpenPathDnsSettings {
    [CmdletBinding()]
    param()

    $settings = [ordered]@{
        PrimaryDNS = "8.8.8.8"
        SecondaryDNS = "8.8.4.4"
        MaxDomains = 500
    }

    try {
        $config = Get-OpenPathConfig
        if ($config.PSObject.Properties['primaryDNS'] -and $config.primaryDNS) { $settings.PrimaryDNS = [string]$config.primaryDNS }
        if ($config.PSObject.Properties['secondaryDNS'] -and $config.secondaryDNS) { $settings.SecondaryDNS = [string]$config.secondaryDNS }
        if ($config.PSObject.Properties['maxDomains'] -and ($config.maxDomains -as [int]) -gt 0) { $settings.MaxDomains = [int]$config.maxDomains }
    }
    catch {
        Write-Debug "OpenPath DNS settings unavailable, using defaults: $_"
    }

    return [PSCustomObject]$settings
}

function Invoke-OpenPathPolicyStateLocked {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$Action,
        [string]$MutexName = 'Global\OpenPathPolicyStateLock',
        # bounds the wait for the named system mutex before throwing a timeout error.
        [int]$TimeoutMilliseconds = 15000,
        # Phase 8g G3: optional metrics bag. LockWaitMs records the bounded
        # wait so Update-AcrylicHost can attribute the "queue processed" ->
        # "Generating AcrylicHosts.txt" gap instead of guessing.
        [AllowNull()][System.Collections.IDictionary]$Metrics = $null
    )

    $lockHandle = $null
    $waitStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if (-not (Get-Command -Name 'Enter-OpenPathEndpointLock' -ErrorAction SilentlyContinue)) {
            $locksLeaf = Join-Path $PSScriptRoot 'EndpointLocks.ps1'
            if (Test-Path -LiteralPath $locksLeaf -PathType Leaf) {
                . $locksLeaf
            }
        }

        $lockHandle = Enter-OpenPathEndpointLock -Lock PolicyState -Name $MutexName -TimeoutMilliseconds $TimeoutMilliseconds
        $waitStopwatch.Stop()
        if ($null -ne $Metrics) { $Metrics['LockWaitMs'] = [int]$waitStopwatch.ElapsedMilliseconds }

        if (-not $lockHandle.Acquired) {
            if ($lockHandle.BusyReason -eq 'open_failed' -and $lockHandle.Error) {
                throw $lockHandle.Error
            }
            throw "Timed out waiting for $MutexName"
        }

        return (& $Action)
    }
    finally {
        Exit-OpenPathEndpointLock -Handle $lockHandle
    }
}

function Initialize-OpenPathAcrylicHostRenderDryRun {
    <#
    .SYNOPSIS
    Renders the Acrylic hosts content in dry-run mode without writing anything.
    .DESCRIPTION
    Phase 2D D3: the resident worker pre-warms the Acrylic model/render path at
    startup so the first dependency batch does not pay the cold generation cost.
    Reads the config, the runtime dependency overlay and the whitelist only.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()][string[]]$WhitelistedDomains = @(),
        [AllowEmptyCollection()][string[]]$BlockedSubdomains = @()
    )

    try {
        $dnsSettings = Get-OpenPathDnsSettings
        $captivePortalDomains = @()
        try {
            $openPathConfig = Get-OpenPathConfig
            if ($openPathConfig.PSObject.Properties['captivePortalDomains']) {
                $captivePortalDomains = @($openPathConfig.captivePortalDomains)
            }
        }
        catch {
            Write-Debug "OpenPath captive portal domains unavailable during dry run, using none: $_"
        }

        $runtimeDependencyDomains = Get-OpenPathRuntimeDependencyDomains -WhitelistedDomains $WhitelistedDomains -BlockedSubdomains $BlockedSubdomains
        $definition = New-AcrylicHostsDefinition -WhitelistedDomains $WhitelistedDomains -BlockedSubdomains $BlockedSubdomains -RuntimeDependencyDomains $runtimeDependencyDomains -CaptivePortalDomains $captivePortalDomains -DnsSettings $dnsSettings
        $content = ConvertTo-AcrylicHostsContent -Definition $definition

        return [PSCustomObject]@{
            Success                  = $true
            ContentLength            = ([string]$content).Length
            RuntimeDependencyDomains = @($runtimeDependencyDomains).Count
        }
    }
    catch {
        return [PSCustomObject]@{
            Success = $false
            Error   = [string]$_
        }
    }
}

function Update-AcrylicHost {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$WhitelistedDomains,
        [string[]]$BlockedSubdomains = @()
    )

    $acrylicPath = Get-AcrylicPath
    if (-not $acrylicPath) {
        Write-OpenPathLog "Acrylic not found" -Level ERROR
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess("AcrylicHosts.txt", "Update whitelist configuration")) { return $false }

    $updateStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $hostMetrics = [ordered]@{
        LockWaitMs = 0
        RenderMs   = 0
        WriteMs    = 0
        IniMs      = 0
        TotalMs    = 0
    }
    try {
        $updated = [bool](Invoke-OpenPathPolicyStateLocked -Metrics $hostMetrics -Action {
                # Phase 8g G3: renderMs covers everything from the lock
                # acquisition to the rendered content (config reads, runtime
                # dependency pruning, model and render): the part between
                # "queue processed" and "Generating AcrylicHosts.txt" is
                # lockWaitMs + the start of renderMs.
                $renderStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                $hostsPath = "$acrylicPath\AcrylicHosts.txt"
                $dnsSettings = Get-OpenPathDnsSettings
                $captivePortalDomains = @()
                try {
                    $openPathConfig = Get-OpenPathConfig
                    if ($openPathConfig.PSObject.Properties['captivePortalDomains']) {
                        $captivePortalDomains = @($openPathConfig.captivePortalDomains)
                    }
                }
                catch {
                    Write-Debug "OpenPath captive portal domains unavailable, using none: $_"
                }
                $runtimeDependencyDomains = Get-OpenPathRuntimeDependencyDomains -WhitelistedDomains $WhitelistedDomains -BlockedSubdomains $BlockedSubdomains -Prune
                $definition = New-AcrylicHostsDefinition -WhitelistedDomains $WhitelistedDomains -BlockedSubdomains $BlockedSubdomains -RuntimeDependencyDomains $runtimeDependencyDomains -CaptivePortalDomains $captivePortalDomains -DnsSettings $dnsSettings
                if ($definition.WasTruncated) {
                    Write-OpenPathLog "Truncating whitelist from $($definition.OriginalWhitelistedDomainCount) to $($dnsSettings.MaxDomains) domains" -Level WARN
                }
                Write-OpenPathLog "Generating AcrylicHosts.txt with $(@($definition.EffectiveWhitelistedDomains).Count) domains..."
                $content = ConvertTo-AcrylicHostsContent -Definition $definition
                $renderStopwatch.Stop()
                $hostMetrics['RenderMs'] = [int]$renderStopwatch.ElapsedMilliseconds

                $writeStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                # Phase 7 P3: the generated header carries a timestamp, so a re-render a
                # second later is byte-different even when nothing effective changed.
                # Comparing the effective content keeps the file (and its reload) stable
                # instead of forcing an Acrylic restart for a header-only diff.
                $existingHostsContent = ''
                if (Test-Path -LiteralPath $hostsPath -ErrorAction SilentlyContinue) {
                    try {
                        $existingHostsContent = Get-Content -LiteralPath $hostsPath -Raw -ErrorAction Stop
                    }
                    catch {
                        $existingHostsContent = ''
                    }
                }
                $hostsWritten = $false
                if ($existingHostsContent -and (Test-AcrylicHostsContentEquivalent -Left $existingHostsContent -Right $content)) {
                    Write-OpenPathLog "AcrylicHosts.txt effective content unchanged; skipping rewrite"
                }
                else {
                    $hostsWritten = [bool](Write-AcrylicHostsFile -Path $hostsPath -Content $content -SkipIfUnchanged)
                    if (-not $hostsWritten) {
                        Write-OpenPathLog "AcrylicHosts.txt unchanged; skipping rewrite"
                    }
                }
                $writeStopwatch.Stop()
                $hostMetrics['WriteMs'] = [int]$writeStopwatch.ElapsedMilliseconds

                $iniStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                $configurationUpdated = Set-AcrylicConfiguration -WhitelistedDomains $definition.EffectiveWhitelistedDomains -BlockedSubdomains $definition.BlockedSubdomains -RuntimeDependencyDomains $definition.RuntimeDependencyDomains -CaptivePortalDomains $definition.CaptivePortalDomains
                $iniStopwatch.Stop()
                $hostMetrics['IniMs'] = [int]$iniStopwatch.ElapsedMilliseconds
                if (-not $configurationUpdated) {
                    Write-OpenPathLog "Failed to update AcrylicConfiguration.ini" -Level ERROR
                    return $false
                }
                Write-OpenPathLog "AcrylicHosts.txt updated"
                return $true
            })
    }
    catch {
        $updateStopwatch.Stop()
        $hostMetrics['TotalMs'] = [int]$updateStopwatch.ElapsedMilliseconds
        Write-OpenPathLog "Acrylic host update failed: $_ lockWaitMs=$($hostMetrics['LockWaitMs']) renderMs=$($hostMetrics['RenderMs']) writeMs=$($hostMetrics['WriteMs']) iniMs=$($hostMetrics['IniMs']) totalMs=$($hostMetrics['TotalMs'])" -Level WARN
        throw
    }

    $updateStopwatch.Stop()
    $hostMetrics['TotalMs'] = [int]$updateStopwatch.ElapsedMilliseconds
    $hostBreakdown = "lockWaitMs=$($hostMetrics['LockWaitMs']) renderMs=$($hostMetrics['RenderMs']) writeMs=$($hostMetrics['WriteMs']) iniMs=$($hostMetrics['IniMs']) totalMs=$($hostMetrics['TotalMs'])"
    Write-OpenPathLog "Acrylic host update breakdown: $hostBreakdown"
    # Phase 8g G3: the worker's Update-AcrylicHost must name its slow sub-step
    # when it exceeds two seconds (the 4.9 s samples in 39140034212 were the
    # policy-state lock wait, not the render).
    if ($updateStopwatch.ElapsedMilliseconds -gt 2000) {
        Write-OpenPathLog "Acrylic host update slow: $hostBreakdown" -Level WARN
    }
    return $updated
}

function Set-AcrylicConfiguration {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowEmptyCollection()][string[]]$WhitelistedDomains = @(),
        [AllowEmptyCollection()][string[]]$BlockedSubdomains = @(),
        [AllowEmptyCollection()][string[]]$RuntimeDependencyDomains = @(),
        [AllowEmptyCollection()][string[]]$CaptivePortalDomains = @()
    )

    $acrylicPath = Get-AcrylicPath
    if (-not $acrylicPath) { return $false }
    if (-not $PSCmdlet.ShouldProcess("AcrylicConfiguration.ini", "Configure Acrylic settings")) { return $false }

    $configPath = "$acrylicPath\AcrylicConfiguration.ini"
    $dnsSettings = Get-OpenPathDnsSettings
    Write-OpenPathLog "Configuring Acrylic..."

    $essentialForwardDomains = @(
        foreach ($group in @(Get-AcrylicEssentialDomainGroups)) {
            @($group.Domains)
        }
    )
    $effectiveWhitelistedDomains = @($WhitelistedDomains | Where-Object { $_ -and (Test-OpenPathDomainFormat -Domain ([string]$_).Trim()) })
    $affinityMaskEntries = @(
        Get-AcrylicAffinityMaskEntries -Domains $essentialForwardDomains
        Get-AcrylicAffinityMaskEntries -Domains $effectiveWhitelistedDomains -BlockedSubdomains $BlockedSubdomains
        Get-AcrylicExactAffinityMaskEntries -Domains (Get-AcrylicAllowedRuntimeDependencyDomains -Domains $RuntimeDependencyDomains -BlockedSubdomains $BlockedSubdomains)
        Get-AcrylicExactAffinityMaskEntries -Domains $CaptivePortalDomains
    ) | Select-Object -Unique
    $affinityMaskEntries = @(Get-AcrylicOrderedAffinityMaskEntries -Entries $affinityMaskEntries)
    $domainAffinityMask = ($affinityMaskEntries -join ';')

    # Permanent split DNS for the admin-declared captive-portal domains: they are
    # internal names only the network's own (DHCP-offered) resolver can answer --
    # the configured upstreams return NXDOMAIN for them, which is exactly the
    # production failure this replaces the stateful limited-mode lifecycle for.
    # ONLY the declared portal domains ride the network resolver; everything else,
    # including the connectivity-probe endpoints, resolves exclusively through the
    # configured upstreams. Probe domains are intentionally NOT routed to the
    # network DNS: captive detection already works via transport failure
    # (Test-OpenPathCaptivePortalState returns 'Portal' when every probe fails and
    # a gateway exists), and routing them to the network resolver would make them
    # answer with the portal's own address even after authentication.
    $normalizedPortalDomains = @(
        $CaptivePortalDomains |
            ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } |
            Where-Object { $_ } |
            Select-Object -Unique
    )
    $portalUpstreams = @()
    if ($normalizedPortalDomains.Count -gt 0 -and (Get-Command -Name 'Get-OpenPathSplitDnsPortalUpstreams' -ErrorAction SilentlyContinue)) {
        $portalUpstreams = @(Get-OpenPathSplitDnsPortalUpstreams -ExcludeAddresses @($dnsSettings.PrimaryDNS, $dnsSettings.SecondaryDNS))
    }
    $portalExclusionEntries = @(
        foreach ($portalDomain in $normalizedPortalDomains) {
            "^$portalDomain"
            "^*.$portalDomain"
        }
    )
    $splitDnsActive = ($portalUpstreams.Count -gt 0)
    # The captive-portal domains are also rendered as POSITIVE exact entries in
    # $affinityMaskEntries (line above). When split DNS is active they must NOT
    # stay on the configured upstreams: Acrylic forwards a query to EVERY server
    # whose mask matches it, first response wins, so a portal host left positively
    # on the primary races a fast public NXDOMAIN against the network resolver's
    # real answer. Drop the portal positives (the negations + tertiary placement
    # do the routing). Probe domains stay on the configured upstreams only.
    $portalPositiveEntries = @(Get-AcrylicExactAffinityMaskEntries -Domains $normalizedPortalDomains)
    $configuredUpstreamMask = if ($splitDnsActive) {
        (@($portalExclusionEntries) + @($affinityMaskEntries | Where-Object { $portalPositiveEntries -notcontains $_ })) -join ';'
    }
    else {
        $domainAffinityMask
    }
    $portalUpstreamMask = if ($splitDnsActive) {
        (@(Get-AcrylicAffinityMaskEntries -Domains $normalizedPortalDomains -BlockedSubdomains $BlockedSubdomains) |
            Select-Object -Unique) -join ';'
    }
    else {
        ''
    }
    $addressCacheBaseMask = '^dns.msftncsi.com;^ipv6.msftncsi.com;^www.msftncsi.com;*'
    $addressCacheMask = if ($splitDnsActive) {
        # Network-local portal answers must never be cached across networks.
        (@($portalExclusionEntries) + @($addressCacheBaseMask)) -join ';'
    }
    else {
        $addressCacheBaseMask
    }

    $existingIniContent = $null
    try {
        if (Test-Path $configPath -ErrorAction SilentlyContinue) {
            $existingIniContent = Get-Content $configPath -Raw -ErrorAction Stop
        }
    }
    catch {
        Write-OpenPathLog "AcrylicConfiguration.ini is unreadable; rebuilding required resolver defaults: $_" -Level WARN
        $existingIniContent = $null
    }

    $iniContent = if ([string]::IsNullOrWhiteSpace([string]$existingIniContent)) {
        "[GlobalSection]`n"
    }
    else {
        [string]$existingIniContent
    }
    if ($iniContent -notmatch '(?m)^\[GlobalSection\]\s*$') {
        $iniContent = "[GlobalSection]`n$iniContent"
    }
    $settings = [ordered]@{
        "PrimaryServerAddress" = $dnsSettings.PrimaryDNS
        "PrimaryServerPort" = "53"
        "PrimaryServerProtocol" = "UDP"
        "PrimaryServerQueryTypeAffinityMask" = ""
        "SecondaryServerAddress" = $dnsSettings.SecondaryDNS
        "SecondaryServerPort" = "53"
        "SecondaryServerProtocol" = "UDP"
        "SecondaryServerQueryTypeAffinityMask" = ""
        "TertiaryServerAddress" = $(if ($portalUpstreams.Count -ge 1) { [string]$portalUpstreams[0] } else { '' })
        "TertiaryServerPort" = "53"
        "TertiaryServerProtocol" = "UDP"
        "TertiaryServerDomainNameAffinityMask" = $(if ($portalUpstreams.Count -ge 1) { $portalUpstreamMask } else { '' })
        "QuaternaryServerAddress" = $(if ($portalUpstreams.Count -ge 2) { [string]$portalUpstreams[1] } else { '' })
        "QuaternaryServerPort" = "53"
        "QuaternaryServerProtocol" = "UDP"
        "QuaternaryServerDomainNameAffinityMask" = $(if ($portalUpstreams.Count -ge 2) { $portalUpstreamMask } else { '' })
        "LocalIPv4BindingAddress" = "127.0.0.1"
        "LocalIPv4BindingPort" = "53"
        "LocalIPv6BindingAddress" = ""
        "LocalIPv6BindingPort" = "53"
        "LocalIPv6BindingEnabledOnWindowsVersionsPriorToWindowsVistaOrWindowsServer2008" = "No"
        "GeneratedResponseTimeToLive" = "300"
        "PrimaryServerDomainNameAffinityMask" = $configuredUpstreamMask
        "SecondaryServerDomainNameAffinityMask" = $configuredUpstreamMask
        "IgnoreFailureResponsesFromPrimaryServer" = "Yes"
        "IgnoreNegativeResponsesFromPrimaryServer" = "No"
        "IgnoreFailureResponsesFromSecondaryServer" = "Yes"
        "IgnoreNegativeResponsesFromSecondaryServer" = "No"
        "SinkholeIPv6Lookups" = "No"
        "ForwardPrivateReverseLookups" = "No"
        "AddressCacheFailureTime" = "0"
        "AddressCacheDisabled" = "No"
        "AddressCacheInMemoryOnly" = "Yes"
        "AddressCacheNegativeTime" = "0"
        "AddressCacheScavengingTime" = "5760"
        "AddressCacheSilentUpdateTime" = "1440"
        "AddressCachePeriodicPruningTime" = "360"
        "AddressCacheDomainNameAffinityMask" = $addressCacheMask
        "AddressCacheQueryTypeAffinityMask" = "A;AAAA;CNAME;MX;NS;PTR;SOA;SRV;TXT"
        "CacheSize" = "65536"
        "HitLogFileName" = ""
        "HitLogFileWhat" = "XHCF"
        "HitLogFullDump" = "No"
        "HitLogMaxPendingHits" = "512"
        "ErrorLogFileName" = ""
    }

    foreach ($key in $settings.Keys) {
        $iniContent = Set-AcrylicGlobalSetting -Content $iniContent -Key $key -Value $settings[$key]
    }

    if ($iniContent -notmatch '(?m)^\[AllowedAddressesSection\]\s*$') {
        $iniContent = $iniContent.TrimEnd() + "`n`n[AllowedAddressesSection]`n"
    }
    $iniContent = Set-AcrylicAllowedAddress -Content $iniContent -Key 'IP1' -Value '127.*'
    $iniContent = Set-AcrylicAllowedAddress -Content $iniContent -Key 'IP2' -Value '::1'

    $iniWritten = [bool](Write-AcrylicConfigFile -Path $configPath -Content $iniContent -SkipIfUnchanged)
    if ($iniWritten) {
        Write-OpenPathLog "Acrylic configuration updated"
    }
    else {
        Write-OpenPathLog "Acrylic configuration unchanged; skipping rewrite"
    }
    if ($splitDnsActive) {
        Write-OpenPathLog "Acrylic split DNS active: $($normalizedPortalDomains -join ', ') -> $($portalUpstreams -join ', ')"
    }
    return $true
}

function Get-OpenPathExpectedSplitDnsPortalUpstreams {
    $declaredPortalDomains = @()
    try {
        $config = Get-OpenPathConfig
        if ($config.PSObject.Properties['captivePortalDomains']) {
            $declaredPortalDomains = @($config.captivePortalDomains | Where-Object { $_ })
        }
    }
    catch {
        $declaredPortalDomains = @()
    }
    if ($declaredPortalDomains.Count -le 0) {
        return @()
    }
    if (-not (Get-Command -Name 'Get-OpenPathSplitDnsPortalUpstreams' -ErrorAction SilentlyContinue)) {
        return @()
    }

    $dnsSettings = Get-OpenPathDnsSettings
    return @(Get-OpenPathSplitDnsPortalUpstreams -ExcludeAddresses @($dnsSettings.PrimaryDNS, $dnsSettings.SecondaryDNS))
}

function Test-OpenPathSplitDnsActive {
    <#
    .SYNOPSIS
        True when permanent split DNS is the active mechanism for the current
        network: admin-declared captive-portal domains exist AND a usable network
        (DHCP-offered) resolver was found to serve them on Acrylic's third upstream.
        When true, the legacy limited/passthrough captive-portal lifecycle is
        redundant -- the declared portal hosts already resolve in protected mode.
    #>
    return [bool](@(Get-OpenPathExpectedSplitDnsPortalUpstreams).Count -gt 0)
}

function Test-OpenPathSplitDnsTopologyDrift {
    <#
    .SYNOPSIS
        Detects whether split DNS no longer matches the network's current DHCP
        resolvers (e.g. after roaming to another network).
        Acrylic: the third/fourth upstreams of its INI, which is the persisted state.
        openpathd adopts new resolvers by itself, but the firewall does not: its
        default-deny rules block a resolver they were not built for.
    #>
    $expected = @(Get-OpenPathExpectedSplitDnsPortalUpstreams | Sort-Object -Unique)

    if ((Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') {
        $allowed = @()
        $blocked = @()
        $reason = ''
        if ($expected.Count -gt 0 -and (Get-Command -Name 'Get-OpenPathAgentServiceFirewallAddress' -ErrorAction SilentlyContinue)) {
            $allowed = @(Get-OpenPathAgentServiceFirewallAddress)
            if ($allowed.Count -eq 0) {
                # Not drift: with the firewall off by configuration it would never close.
                $reason = 'firewall-rules-missing'
            }
            else {
                $blocked = @($expected | Where-Object { $_ -notin $allowed })
                $reason = "firewall-blocks=[$($blocked -join ',')]"
            }
        }
        return [PSCustomObject]@{ Drifted = ($blocked.Count -gt 0); Reason = $reason; Expected = $expected; Current = $allowed }
    }

    $acrylicPath = Get-AcrylicPath
    if (-not $acrylicPath) {
        return [PSCustomObject]@{ Drifted = $false; Reason = 'acrylic-missing'; Expected = $expected; Current = @() }
    }
    $configPath = "$acrylicPath\AcrylicConfiguration.ini"
    $current = @()
    try {
        $content = Get-Content $configPath -Raw -ErrorAction Stop
        foreach ($key in @('TertiaryServerAddress', 'QuaternaryServerAddress')) {
            # Match only on the key's own line. \s would swallow the LF that
            # Set-AcrylicGlobalSetting writes after an empty value, letting the
            # capture grab the NEXT line (e.g. an empty QuaternaryServerAddress
            # reading as "QuaternaryServerPort=53") and falsely report drift every
            # cycle -> a perpetual Acrylic rewrite/restart loop.
            $match = [regex]::Match($content, "(?m)^[ \t]*$key[ \t]*=[ \t]*([^\r\n]*?)[ \t]*$")
            if ($match.Success -and $match.Groups[1].Value) {
                $current += [string]$match.Groups[1].Value
            }
        }
    }
    catch {
        return [PSCustomObject]@{ Drifted = $false; Reason = 'config-unreadable'; Expected = $expected; Current = @() }
    }

    $currentSet = @($current | Sort-Object -Unique)
    return [PSCustomObject]@{
        Drifted = (($expected -join ',') -ne ($currentSet -join ','))
        Reason = "expected=[$($expected -join ',')] current=[$($currentSet -join ',')]"
        Expected = $expected
        Current = $currentSet
    }
}
