function Get-HostFromUrl {
    <#
    .SYNOPSIS
        Returns host component from a URL string
    #>
    param(
        [string]$Url
    )

    if (-not $Url) {
        return $null
    }

    try {
        return ([System.Uri]$Url).Host
    }
    catch {
        return $null
    }
}

function Normalize-OpenPathAlwaysAllowedDomain {
    <#
    .SYNOPSIS
        Normalizes static always-allowed domain entries to root host form
    #>
    param(
        [AllowNull()][string]$Domain
    )

    if (-not $Domain) {
        return $null
    }

    $normalizedDomain = $Domain.Trim().Trim('.').ToLowerInvariant()
    if ($normalizedDomain.StartsWith('*.')) {
        $normalizedDomain = $normalizedDomain.Substring(2)
    }

    if ($normalizedDomain -and (Test-OpenPathDomainFormat -Domain $normalizedDomain)) {
        return $normalizedDomain
    }

    return $null
}

function Get-OpenPathProtectedDomains {
    <#
    .SYNOPSIS
        Returns OpenPath control-plane and bootstrap/download domains that must never be blocked
    #>
    $domains = [System.Collections.Generic.List[string]]::new()
    $seenDomains = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($domain in @(
            'raw.githubusercontent.com',
            'github.com',
            'githubusercontent.com',
            'api.github.com',
            'release-assets.githubusercontent.com',
            'objects.githubusercontent.com',
            'sourceforge.net',
            'downloads.sourceforge.net'
        )) {
        if ($domain -and $seenDomains.Add($domain)) {
            $domains.Add($domain) | Out-Null
        }
    }

    try {
        $config = Get-OpenPathConfig
        foreach ($urlProperty in @('whitelistUrl', 'apiUrl')) {
            if (-not $config.PSObject.Properties[$urlProperty]) {
                continue
            }

            $host = Get-HostFromUrl -Url ([string]$config.$urlProperty)
            if (-not $host) {
                continue
            }

            $normalizedHost = $host.Trim().Trim('.')
            if ($normalizedHost -and (Test-OpenPathDomainFormat -Domain $normalizedHost) -and $seenDomains.Add($normalizedHost)) {
                $domains.Add($normalizedHost) | Out-Null
            }
        }
    }
    catch {
        Write-Debug "Protected domains unavailable from config: $_"
    }

    return @($domains)
}

function Get-OpenPathAlwaysAllowedDomainGroups {
    <#
    .SYNOPSIS
        Returns grouped Windows domains that are always rendered before the default DNS block
    #>
    return @(
        [PSCustomObject]@{ Comment = '# Control plane and bootstrap/download'; Domains = @(Get-OpenPathProtectedDomains) },
        [PSCustomObject]@{ Comment = '# Captive portal detection'; Domains = @(Get-OpenPathCaptivePortalProbeDomains) },
        [PSCustomObject]@{ Comment = '# Microsoft system and component updates'; Domains = @(Get-OpenPathMicrosoftSystemDomains) },
        [PSCustomObject]@{ Comment = '# Firefox system and component updates'; Domains = @(Get-OpenPathFirefoxSystemDomains) },
        [PSCustomObject]@{ Comment = '# NTP'; Domains = @('time.windows.com', 'time.google.com') }
    )
}

function Get-OpenPathAlwaysAllowedDomains {
    <#
    .SYNOPSIS
        Returns normalized, de-duplicated always-allowed domain roots
    #>
    $domains = [System.Collections.Generic.List[string]]::new()
    $seenDomains = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($group in @(Get-OpenPathAlwaysAllowedDomainGroups)) {
        foreach ($domain in @($group.Domains)) {
            $normalizedDomain = Normalize-OpenPathAlwaysAllowedDomain -Domain $domain
            if ($normalizedDomain -and $seenDomains.Add($normalizedDomain)) {
                $domains.Add($normalizedDomain) | Out-Null
            }
        }
    }

    return @($domains)
}

function Get-OpenPathHostFromBlockedPathRule {
    <#
    .SYNOPSIS
        Extracts the host portion from a blocked path rule when one is present
    #>
    param(
        [string]$Rule
    )

    if (-not $Rule) {
        return $null
    }

    $candidate = $Rule.Trim()
    if (-not $candidate) {
        return $null
    }

    $candidate = $candidate -replace '^\*://', ''
    $candidate = $candidate -replace '^[a-zA-Z][a-zA-Z0-9+.-]*://', ''
    $candidate = $candidate.TrimStart('*').TrimStart('.')

    if (-not $candidate -or $candidate.StartsWith('/')) {
        return $null
    }

    $host = ($candidate -split '[/?#]')[0]
    $host = ($host -split ':')[0]
    $host = $host.Trim().Trim('*').Trim('.')

    if (-not $host) {
        return $null
    }

    if (Test-OpenPathDomainFormat -Domain $host) {
        return $host
    }

    return $null
}

function Test-OpenPathDomainFormat {
    <#
    .SYNOPSIS
        Validates a domain using OpenPath's shared allowlist domain format
    #>
    param(
        [string]$Domain
    )

    if (-not $Domain) {
        return $false
    }

    $trimmedDomain = $Domain.Trim()

    if ($trimmedDomain.Length -lt 4 -or $trimmedDomain.Length -gt 253) {
        return $false
    }

    if ($trimmedDomain.EndsWith('.local', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }

    return ($trimmedDomain -match $script:DomainPattern)
}

function Get-OpenPathRuntimeHealth {
    <#
    .SYNOPSIS
        Returns current DNS runtime health status
    .OUTPUTS
        PSCustomObject with DnsServiceRunning and DnsResolving booleans
    #>
    $acrylicRunning = $false
    $dnsResolving = $false

    try {
        if ((Get-Command -Name 'Get-OpenPathDnsEngineState' -ErrorAction SilentlyContinue) -and
            (Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') {
            $dnsService = Get-OpenPathDnsEngineService
        }
        else {
            $dnsService = Get-Service -DisplayName "*Acrylic*" -ErrorAction SilentlyContinue | Select-Object -First 1
        }
        $acrylicRunning = [bool]($dnsService -and $dnsService.Status -eq 'Running')
    }
    catch {
        $acrylicRunning = $false
    }

    if (Get-Command -Name 'Test-DNSResolution' -ErrorAction SilentlyContinue) {
        try {
            $dnsResolving = [bool](Test-DNSResolution)
        }
        catch {
            $dnsResolving = $false
        }
    }

    return [PSCustomObject]@{
        DnsServiceRunning = [bool]$acrylicRunning
        DnsResolving = [bool]$dnsResolving
    }
}

function Restore-OpenPathProtectedMode {
    <#
    .SYNOPSIS
        Restores protected DNS enforcement using the currently loaded OpenPath modules.
    .PARAMETER PassThru
        Returns the per-step evidence (restart, DNS flush, firewall) as an object
        instead of the historical boolean result. Callers that stamp the runtime
        dependency generation rely on it: the stamp is only valid after a
        successful DNS engine restart and a DNS client flush.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [PSCustomObject]$Config = $null,

        [switch]$SkipAcrylicRestart,

        [switch]$PassThru,

        [ValidateSet('Reconcile', 'ExitCaptivePortal', 'ExitDnsOpenMode')]
        [string]$Transition = 'Reconcile',

        [AllowNull()][object]$PolicyState = $null,

        [AllowNull()][object]$WhitelistSections = $null,

        [AllowNull()][string]$OpenPathRoot = $null
    )

    $result = [ordered]@{
        Executed           = $false
        Restarted          = $null
        Flushed            = $null
        FirewallConfigured = $null
        Suppressed         = $false
        SuppressedReason   = ''
    }

    $effectivePolicyState = $PolicyState
    if ($null -eq $effectivePolicyState) {
        $effectivePolicyState = Get-OpenPathCurrentEndpointPolicyState `
            -OpenPathRoot $OpenPathRoot `
            -WhitelistSections $WhitelistSections
    }
    $eligibility = Resolve-OpenPathProtectedModeRestoreEligibility `
        -PolicyState $effectivePolicyState `
        -Transition $Transition
    if (-not [bool]$eligibility.Allowed) {
        $result.Suppressed = $true
        $result.SuppressedReason = [string]$eligibility.Reason
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Restore-OpenPathProtectedMode: suppressed by endpoint policy (transition=$Transition reason=$($eligibility.Reason))" -Level WARN
        }
        if ($PassThru) { return [PSCustomObject]$result }
        return $false
    }

    if (-not $PSCmdlet.ShouldProcess('OpenPath', 'Restore protected DNS enforcement')) {
        if ($PassThru) { return [PSCustomObject]$result }
        return $false
    }
    $result.Executed = $true

    if (-not $SkipAcrylicRestart -and (Get-Command -Name 'Restart-OpenPathDnsEngine' -ErrorAction SilentlyContinue)) {
        $result.Restarted = [bool](Restart-OpenPathDnsEngine)
    }

    if (Get-Command -Name 'Set-LocalDNS' -ErrorAction SilentlyContinue) {
        # Set-LocalDNS throws when it cannot point the adapters or flush the
        # client cache; reaching the next line is the flush evidence.
        $null = Set-LocalDNS
        $result.Flushed = $true
    }

    $enableFirewall = $true
    if ($Config -and $Config.PSObject.Properties['enableFirewall']) {
        $enableFirewall = [bool]$Config.enableFirewall
    }

    if (-not $enableFirewall) {
        $result.FirewallConfigured = $true
        if ($PassThru) { return [PSCustomObject]$result }
        return $true
    }

    if (Get-Command -Name 'Test-FirewallActive' -ErrorAction SilentlyContinue) {
        try {
            if (Test-FirewallActive) {
                $result.FirewallConfigured = $true
                if ($PassThru) { return [PSCustomObject]$result }
                return $true
            }
        }
        catch {
            Write-Debug "Firewall active check failed during protected mode restore: $_"
        }
    }

    $upstream = '8.8.8.8'
    if ($Config -and $Config.PSObject.Properties['primaryDNS'] -and $Config.primaryDNS) {
        $upstream = [string]$Config.primaryDNS
    }

    if (Get-Command -Name 'Set-OpenPathFirewall' -ErrorAction SilentlyContinue) {
        # A machine without Acrylic still gets its firewall.
        $firewallParameters = @{ UpstreamDNS = $upstream }
        if (Get-Command -Name 'Get-AcrylicPath' -ErrorAction SilentlyContinue) {
            $acrylicPath = Get-AcrylicPath
            if ($acrylicPath) { $firewallParameters['AcrylicPath'] = $acrylicPath }
        }

        # Reflect the firewall apply result instead of always reporting success.
        # Set-OpenPathFirewall returns $false on a failed apply (e.g. an invalid rule
        # left enforcement only partially configured); returning $true regardless hid
        # that from callers. The watchdog re-attempts on its next cycle, but surfacing
        # the failure here keeps a partial firewall observable.
        $firewallConfigured = [bool](Set-OpenPathFirewall @firewallParameters)
        if (-not $firewallConfigured) {
            Write-OpenPathLog 'Restore-OpenPathProtectedMode: firewall configuration reported failure; rules may be partially applied' -Level WARN
        }
        $result.FirewallConfigured = $firewallConfigured
        if ($PassThru) { return [PSCustomObject]$result }
        return $firewallConfigured
    }

    if (Get-Command -Name 'Enable-OpenPathFirewall' -ErrorAction SilentlyContinue) {
        Enable-OpenPathFirewall | Out-Null
    }

    Write-OpenPathLog 'Restore-OpenPathProtectedMode: firewall module unavailable; the DNS firewall was not applied' -Level WARN
    $result.FirewallConfigured = $false
    if ($PassThru) { return [PSCustomObject]$result }
    return $false
}

function Get-OpenPathDnsProbeDomains {
    <#
    .SYNOPSIS
        Returns candidate domains for DNS health probes based on the effective allowlist
    #>
    $domains = [System.Collections.Generic.List[string]]::new()
    $seenDomains = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $whitelistPath = Join-Path $script:OpenPathRoot 'data\whitelist.txt'

    try {
        foreach ($domain in @(Get-ValidWhitelistDomainsFromFile -Path $whitelistPath)) {
            $normalizedDomain = ([string]$domain).Trim().Trim('.')
            if ($normalizedDomain -and (Test-OpenPathDomainFormat -Domain $normalizedDomain) -and $seenDomains.Add($normalizedDomain)) {
                $domains.Add($normalizedDomain) | Out-Null
            }
        }
    }
    catch {
        Write-Debug "DNS probe domains unavailable from whitelist: $_"
    }

    foreach ($domain in @(Get-OpenPathProtectedDomains)) {
        $normalizedDomain = ([string]$domain).Trim().Trim('.')
        if ($normalizedDomain -and (Test-OpenPathDomainFormat -Domain $normalizedDomain) -and $seenDomains.Add($normalizedDomain)) {
            $domains.Add($normalizedDomain) | Out-Null
        }
    }

    return @($domains)
}
