# wedu lab captive-portal evidence harness.
# runs against a physical lab network where only the dhcp-offered dns server
# resolves the portal host. the dns engine of the run (openpathd by default, acrylic
# with OPENPATH_WEDU_LAB_DNS_ENGINE=acrylic) must do split dns, with the dedicated
# network resolver as a third upstream while a stale public server stays first.
# it then exercises the watchdog and asserts that protected-mode resolution succeeds and
# that autonomous limited-mode entry never occurs under split dns.
# authentication is verified through the browser login path only; no gateway control endpoint.
# artifacts are written to the artifacts root for upload as ci evidence.
# invoke through npm run diagnostics:windows:direct -- --mode captive-portal-wedu-lab.
param(
    [ValidateSet('Run')]
    [string]$Mode = 'Run',
    [string]$ArtifactsRoot = $(Join-Path $PSScriptRoot '..\artifacts\windows-captive-portal-wedu-lab')
)

$ErrorActionPreference = 'Stop'

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$script:ArtifactsRoot = [System.IO.Path]::GetFullPath($ArtifactsRoot)
$script:ResultPath = Join-Path $script:ArtifactsRoot 'direct-captive-portal-wedu-lab-result.json'
$script:CompletionPath = Join-Path $script:ArtifactsRoot 'direct-captive-portal-wedu-lab-completion.json'
$script:NetworkBeforePath = Join-Path $script:ArtifactsRoot 'wedu-lab-network-before.json'
$script:DnsBeforePath = Join-Path $script:ArtifactsRoot 'wedu-lab-dns-before.json'
$script:BrowserBeforePath = Join-Path $script:ArtifactsRoot 'wedu-lab-browser-before.json'
$script:BrowserAfterAuthPath = Join-Path $script:ArtifactsRoot 'wedu-lab-browser-post-auth.json'
$script:DnsPostAuthPath = Join-Path $script:ArtifactsRoot 'wedu-lab-dns-post-auth.json'
$script:PortalScreenshotPath = Join-Path $script:ArtifactsRoot 'wedu-lab-portal-limited-mode.png'
$script:NetworkAfterPath = Join-Path $script:ArtifactsRoot 'wedu-lab-network-after.json'
$script:PostAuthNetworkFidelityPath = Join-Path $script:ArtifactsRoot 'wedu-lab-post-auth-network-fidelity.json'
$script:SplitDnsProtectedPath = Join-Path $script:ArtifactsRoot 'wedu-lab-split-dns-protected.json'
$script:OpenPathProtectionAfterPath = Join-Path $script:ArtifactsRoot 'wedu-lab-openpath-protection-after.json'
$script:RecoveryResultRoot = Join-Path $script:ArtifactsRoot 'captive-portal-recovery-result'
$script:RecoveryQueueRoot = Join-Path $script:ArtifactsRoot 'captive-portal-recovery-queue'
$script:RecoveryProgressRoot = Join-Path $script:ArtifactsRoot 'captive-portal-recovery-progress'
$script:RecoveryResultManifestPath = Join-Path $script:ArtifactsRoot 'captive-portal-recovery-result-manifest.json'
$script:RecoveryQueueManifestPath = Join-Path $script:ArtifactsRoot 'captive-portal-recovery-queue-manifest.json'
$script:RecoveryProgressManifestPath = Join-Path $script:ArtifactsRoot 'captive-portal-recovery-progress-manifest.json'
$script:WeduHost = 'nce.wedu.comunidad.madrid'
$script:WeduLoginHost = 'wlogin.wedu-lab.test'
$script:WeduAssetHost = 'assets.wedu-lab.test'
$script:WeduCdnHost = 'cdn.wedu-lab.test'
$script:WeduAuthHost = 'auth.wedu-lab.test'
$script:WeduLimitedHosts = @($script:WeduHost, $script:WeduLoginHost, $script:WeduAssetHost, $script:WeduCdnHost, $script:WeduAuthHost)
# Captive-portal domains the runner DECLARES in config.json. The autonomous
# watchdog reads these (Get-OpenPathConfiguredCaptivePortalDomains) to decide it
# may enter LIMITED mode; the declared portal host must be the lab portal host.
$script:WeduConfiguredPortalDomains = @($script:WeduHost, $script:WeduLoginHost, $script:WeduAssetHost, $script:WeduCdnHost, $script:WeduAuthHost)
# The DNS engine this run is on, chosen by the operator; checked on the machine.
$script:WeduDnsEngine = [string]$(if ($env:OPENPATH_WEDU_LAB_DNS_ENGINE) { $env:OPENPATH_WEDU_LAB_DNS_ENGINE } else { 'openpathd' })
# Stale/public upstream the runner's DNS engine forwards to (NOT the dedicated
# network DNS 10.77.0.53). It must NOT resolve the portal host, so protected-mode
# resolution fails and the watchdog must recover the network resolver itself.
$script:WeduStalePrimaryDns = '8.8.8.8'
$script:WeduStaleSecondaryDns = '8.8.4.4'
# The lab network's dedicated DNS (DHCP-offered) -- the ONLY resolver that knows
# the internal portal host. Permanent split DNS must place this on the engine's
# third upstream while the stale public primary above stays first.
$script:WeduExpectedNetworkDns = [string]$(if ($env:OPENPATH_WEDU_LAB_NETWORK_DNS) { $env:OPENPATH_WEDU_LAB_NETWORK_DNS } else { '10.77.0.53' })
$script:WatchdogTaskName = 'OpenPath-Watchdog'
$script:CaptiveMarkerPath = 'C:\OpenPath\data\captive-portal-active.json'
$script:CaptiveObservationPath = 'C:\OpenPath\data\captive-portal-observation.json'
$script:DetectionUrl = 'http://detectportal.firefox.com/success.txt'
$script:MsftConnectTestUrl = 'http://www.msftconnecttest.com/connecttest.txt'
$script:WeduCaptiveHostPattern = '10\.77\.0\.1|nce\.wedu\.comunidad\.madrid|wlogin\.wedu-lab\.test|assets\.wedu-lab\.test|cdn\.wedu-lab\.test|auth\.wedu-lab\.test|WEDU lab captive portal'
$script:InstalledOpenPathRoot = 'C:\OpenPath'
$script:InstalledRecoveryScriptPath = Join-Path $script:InstalledOpenPathRoot 'scripts\Recover-CaptivePortal.ps1'

. (Join-Path $PSScriptRoot 'windows-direct-runtime-staging.ps1')

function Ensure-ArtifactRoot {
    New-Item -ItemType Directory -Path $script:ArtifactsRoot -Force | Out-Null
    New-Item -ItemType Directory -Path $script:RecoveryResultRoot, $script:RecoveryQueueRoot, $script:RecoveryProgressRoot -Force | Out-Null
}

function Save-Json {
    param(
        [Parameter(Mandatory = $true)][object]$Value,
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$Depth = 12
    )

    $Value | ConvertTo-Json -Depth $Depth | Set-Content -LiteralPath $Path -Encoding UTF8
}

function Split-EnvList {
    param([string]$Value)

    if ([string]::IsNullOrWhiteSpace($Value)) {
        return @()
    }

    return @($Value.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function ConvertTo-WeduNativeStringArray {
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) {
        return @()
    }

    $items = @($Value)
    $normalized = [System.Collections.Generic.List[string]]::new()
    foreach ($item in $items) {
        if ($null -eq $item) {
            continue
        }
        if ($item -is [hashtable] -and $item.Count -eq 0) {
            continue
        }
        if ($item -is [pscustomobject] -and @($item.PSObject.Properties).Count -eq 0) {
            continue
        }

        $text = ([string]$item).Trim()
        if ([string]::IsNullOrWhiteSpace($text) -or $text -eq '@{}') {
            continue
        }
        if (-not $normalized.Contains($text)) {
            $normalized.Add($text)
        }
    }

    return @($normalized)
}

function Get-WeduLabConfig {
    $token = [string]$env:OPENPATH_WEDU_LAB_GATEWAY_TOKEN
    if ([string]::IsNullOrWhiteSpace($token)) {
        throw 'OPENPATH_WEDU_LAB_GATEWAY_TOKEN is required.'
    }

    $gatewayUrl = [string]$env:OPENPATH_WEDU_LAB_GATEWAY_URL
    if ([string]::IsNullOrWhiteSpace($gatewayUrl)) {
        $gatewayUrl = 'http://10.77.0.1'
    }

    $expectedDns = [string]$env:OPENPATH_WEDU_LAB_EXPECTED_DNS
    if ([string]::IsNullOrWhiteSpace($expectedDns)) {
        $expectedDns = '10.77.0.1'
    }

    $expectedSubnet = [string]$env:OPENPATH_WEDU_LAB_EXPECTED_SUBNET
    if ([string]::IsNullOrWhiteSpace($expectedSubnet)) {
        $expectedSubnet = '10.77.0.0/24'
    }

    $nativeHostTimeoutMs = 180000
    if (-not [string]::IsNullOrWhiteSpace([string]$env:OPENPATH_WEDU_LAB_NATIVE_HOST_TIMEOUT_MS)) {
        $nativeHostTimeoutMs = [int]$env:OPENPATH_WEDU_LAB_NATIVE_HOST_TIMEOUT_MS
    }

    return [pscustomobject]@{
        gatewayUrl = $gatewayUrl.TrimEnd('/')
        expectedDns = $expectedDns
        expectedSubnet = $expectedSubnet
        token = $token
        negativeControls = @(Split-EnvList -Value ([string]$env:OPENPATH_WEDU_LAB_NEGATIVE_CONTROLS))
        postconditionAssertions = @(Split-EnvList -Value ([string]$env:OPENPATH_WEDU_LAB_POSTCONDITION_ASSERTIONS))
        nativeHostTimeoutMs = $nativeHostTimeoutMs
    }
}

function ConvertTo-IPv4Number {
    param([Parameter(Mandatory = $true)][string]$Address)

    $bytes = [System.Net.IPAddress]::Parse($Address).GetAddressBytes()
    if ($bytes.Count -ne 4) {
        throw "Expected IPv4 address, got $Address"
    }

    return (([uint32]$bytes[0] -shl 24) -bor ([uint32]$bytes[1] -shl 16) -bor ([uint32]$bytes[2] -shl 8) -bor [uint32]$bytes[3])
}

function Test-IPv4InSubnet {
    param(
        [Parameter(Mandatory = $true)][string]$Address,
        [Parameter(Mandatory = $true)][string]$Subnet
    )

    $parts = $Subnet.Split('/')
    if ($parts.Count -ne 2) {
        throw "Expected CIDR subnet, got $Subnet"
    }

    $prefix = [int]$parts[1]
    if ($prefix -lt 0 -or $prefix -gt 32) {
        throw "Invalid CIDR prefix in $Subnet"
    }

    $mask = [uint32]0
    for ($bit = 0; $bit -lt $prefix; $bit++) {
        $mask = $mask -bor ([uint32]1 -shl (31 - $bit))
    }

    return ((ConvertTo-IPv4Number -Address $Address) -band $mask) -eq ((ConvertTo-IPv4Number -Address $parts[0]) -band $mask)
}

function Get-WeduAcrylicIniValue {
    param(
        [Parameter(Mandatory = $true)][string]$Content,
        [Parameter(Mandatory = $true)][string]$Key
    )

    $escapedKey = [regex]::Escape($Key)
    # Match only on the key's own line. \s would swallow the LF that the agent's
    # Set-AcrylicGlobalSetting writes after an empty value, so an empty
    # TertiaryServerAddress= would capture the next line ("TertiaryServerPort=53").
    $match = [regex]::Match($Content, "(?m)^[ \t]*$escapedKey[ \t]*=[ \t]*([^\r\n]*?)[ \t]*$")
    if (-not $match.Success) {
        return ''
    }

    return ([string]$match.Groups[1].Value).Trim()
}

function Get-WeduAcrylicDnsSnapshot {
    $configError = ''
    $candidateConfigPaths = [System.Collections.Generic.List[string]]::new()

    try {
        $openPathConfigPath = Join-Path $script:InstalledOpenPathRoot 'config.json'
        if (Test-Path -LiteralPath $openPathConfigPath) {
            $openPathConfig = Get-Content -LiteralPath $openPathConfigPath -Raw | ConvertFrom-Json
            if ($openPathConfig.PSObject.Properties['acrylicPath'] -and $openPathConfig.acrylicPath) {
                $candidateConfigPaths.Add((Join-Path ([string]$openPathConfig.acrylicPath) 'AcrylicConfiguration.ini'))
            }
        }
    }
    catch {
        $configError = [string]$_
    }

    $fallbackPaths = @(
        (Join-Path ${env:ProgramFiles(x86)} 'Acrylic DNS Proxy\AcrylicConfiguration.ini'),
        (Join-Path $env:ProgramFiles 'Acrylic DNS Proxy\AcrylicConfiguration.ini')
    )
    foreach ($path in $fallbackPaths) {
        if ($path -and -not $candidateConfigPaths.Contains($path)) {
            $candidateConfigPaths.Add($path)
        }
    }

    $configPath = ''
    foreach ($path in @($candidateConfigPaths)) {
        if ($path -and (Test-Path -LiteralPath $path)) {
            $configPath = $path
            break
        }
    }

    $primaryServerAddress = ''
    $secondaryServerAddress = ''
    if ($configPath) {
        try {
            $content = Get-Content -LiteralPath $configPath -Raw
            $primaryServerAddress = Get-WeduAcrylicIniValue -Content $content -Key 'PrimaryServerAddress'
            $secondaryServerAddress = Get-WeduAcrylicIniValue -Content $content -Key 'SecondaryServerAddress'
        }
        catch {
            $configError = [string]$_
        }
    }

    $serverAddresses = @($primaryServerAddress, $secondaryServerAddress) | Where-Object { $_ }
    return [pscustomobject]@{
        configPath = $configPath
        configRead = [bool]($configPath -and -not [string]::IsNullOrWhiteSpace($primaryServerAddress))
        primaryServerAddress = $primaryServerAddress
        secondaryServerAddress = $secondaryServerAddress
        serverAddresses = @($serverAddresses)
        error = $configError
    }
}

function Get-WeduDnsEngineSnapshot {
    # The engine of the machine and whether it proves that it serves now, with
    # the upstreams it serves with. A file on disk proves nothing by itself.
    param(
        [AllowNull()][object]$Acrylic,
        [string]$ExpectedEngine = '',
        [int]$TimeoutSeconds = 0
    )

    $status = Get-OpenPathE2EDnsEngineStatus -OpenPathRoot $script:InstalledOpenPathRoot -ExpectedEngine $ExpectedEngine -TimeoutSeconds $TimeoutSeconds
    if ($status.serving -and $status.engine -eq 'acrylic' -and $Acrylic) {
        $status.upstreams = @($Acrylic.serverAddresses)
    }
    return $status
}

function Get-WeduNetworkSnapshot {
    $adapters = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue |
        Where-Object { $_.InterfaceAlias } |
        Sort-Object InterfaceAlias |
        ForEach-Object {
            [pscustomobject]@{
                interfaceAlias = [string]$_.InterfaceAlias
                interfaceIndex = [int]$_.InterfaceIndex
                ipv4Addresses = @($_.IPv4Address | Where-Object { $_.IPAddress } | ForEach-Object { [string]$_.IPAddress })
                ipv4DefaultGateway = @($_.IPv4DefaultGateway | Where-Object { $_.NextHop } | ForEach-Object { [string]$_.NextHop })
                dnsServers = @($_.DNSServer.ServerAddresses | Where-Object { $_ } | ForEach-Object { [string]$_ })
            }
        })

    $acrylic = Get-WeduAcrylicDnsSnapshot
    return [pscustomobject]@{
        capturedAt = (Get-Date).ToString('o')
        adapters = $adapters
        acrylic = $acrylic
        dnsEngine = Get-WeduDnsEngineSnapshot -Acrylic $acrylic
    }
}

function Assert-WeduLabNetwork {
    param(
        [Parameter(Mandatory = $true)][object]$Snapshot,
        [Parameter(Mandatory = $true)][string]$ExpectedSubnet,
        [Parameter(Mandatory = $true)][string]$ExpectedDns
    )

    $addressesInSubnet = @()
    $adapterDnsMatches = @()
    $localResolverAdapters = @()
    foreach ($adapter in @($Snapshot.adapters)) {
        foreach ($address in @($adapter.ipv4Addresses)) {
            if ($address -and (Test-IPv4InSubnet -Address $address -Subnet $ExpectedSubnet)) {
                $addressesInSubnet += $address
            }
        }
        foreach ($server in @($adapter.dnsServers)) {
            if ($server -eq $ExpectedDns) {
                $adapterDnsMatches += $server
            }
            if ($server -eq '127.0.0.1') {
                $localResolverAdapters += [string]$adapter.interfaceAlias
            }
        }
    }

    $acrylic = if ($Snapshot.PSObject.Properties['acrylic']) { $Snapshot.acrylic } else { Get-WeduAcrylicDnsSnapshot }
    $engine = if ($Snapshot.PSObject.Properties['dnsEngine']) { $Snapshot.dnsEngine } else { Get-WeduDnsEngineSnapshot -Acrylic $acrylic }
    # Behind a local resolver, only the upstreams of the engine that serves count.
    $acrylicDnsMatches = @()
    $agentServiceDnsMatches = @()
    if ($localResolverAdapters.Count -gt 0 -and $engine.serving) {
        $matching = @($engine.upstreams | Where-Object { $_ -eq $ExpectedDns })
        if ($engine.engine -eq 'openpathd') { $agentServiceDnsMatches = $matching }
        else { $acrylicDnsMatches = $matching }
    }

    if ($addressesInSubnet.Count -eq 0) {
        throw "Fail-closed: this Windows VM is not on WEDU lab subnet $ExpectedSubnet."
    }
    if ($adapterDnsMatches.Count -eq 0 -and $acrylicDnsMatches.Count -eq 0 -and $agentServiceDnsMatches.Count -eq 0) {
        throw "Fail-closed: this Windows VM is not using WEDU lab DNS $ExpectedDns."
    }

    return [pscustomobject]@{
        labNetworkVerified = $true
        addressesInSubnet = @($addressesInSubnet)
        dnsMatches = @($adapterDnsMatches + $acrylicDnsMatches + $agentServiceDnsMatches)
        adapterDnsMatches = @($adapterDnsMatches)
        acrylicDnsMatches = @($acrylicDnsMatches)
        agentServiceDnsMatches = @($agentServiceDnsMatches)
        localResolverAdapters = @($localResolverAdapters)
        acrylic = $acrylic
        dnsEngine = $engine
        expectedSubnet = $ExpectedSubnet
        expectedDns = $ExpectedDns
    }
}

function Invoke-GatewayControl {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][string]$Operation,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $uri = "$($Config.gatewayUrl)$Path"
    $headers = @{ 'X-Lab-Token' = [string]$Config.token }
    $startedAt = Get-Date
    try {
        $response = Invoke-WebRequest -Uri $uri -Headers $headers -UseBasicParsing -TimeoutSec 20
        return [pscustomobject]@{
            operation = $Operation
            uri = $uri
            statusCode = [int]$response.StatusCode
            body = [string]$response.Content
            startedAt = $startedAt.ToString('o')
            finishedAt = (Get-Date).ToString('o')
            success = ([int]$response.StatusCode -ge 200 -and [int]$response.StatusCode -lt 300)
        }
    }
    catch {
        return [pscustomobject]@{
            operation = $Operation
            uri = $uri
            statusCode = 0
            body = ''
            startedAt = $startedAt.ToString('o')
            finishedAt = (Get-Date).ToString('o')
            success = $false
            error = [string]$_
        }
    }
}

function Invoke-GatewayMissingTokenControl {
    param([Parameter(Mandatory = $true)][object]$Config)

    $uri = "$($Config.gatewayUrl)/lab/authenticated"
    $startedAt = Get-Date
    try {
        $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
        $statusCode = [int]$response.StatusCode
        return [pscustomobject]@{
            control = 'gateway-missing-token'
            uri = $uri
            statusCode = $statusCode
            startedAt = $startedAt.ToString('o')
            finishedAt = (Get-Date).ToString('o')
            success = -not ($statusCode -ge 200 -and $statusCode -lt 300)
        }
    }
    catch {
        $response = $_.Exception.Response
        $statusCode = if ($response) { [int]$response.StatusCode } else { 0 }
        return [pscustomobject]@{
            control = 'gateway-missing-token'
            uri = $uri
            statusCode = $statusCode
            startedAt = $startedAt.ToString('o')
            finishedAt = (Get-Date).ToString('o')
            success = $true
            error = [string]$_
        }
    }
}

function Get-WeduDnsSnapshot {
    $domains = @($script:WeduHost, 'detectportal.firefox.com', 'www.msftconnecttest.com', 'www.msftncsi.com')
    $network = Get-WeduNetworkSnapshot
    $queries = foreach ($domain in $domains) {
        try {
            $answers = @(Resolve-DnsName -Name $domain -Server 127.0.0.1 -DnsOnly -Type A -ErrorAction Stop)
            [pscustomobject]@{
                domain = $domain
                success = $true
                addresses = @($answers | Where-Object { $_.IPAddress } | ForEach-Object { [string]$_.IPAddress })
                error = ''
            }
        }
        catch {
            [pscustomobject]@{
                domain = $domain
                success = $false
                addresses = @()
                error = [string]$_
            }
        }
    }

    return [pscustomobject]@{
        capturedAt = (Get-Date).ToString('o')
        resolverServer = '127.0.0.1'
        adapters = @($network.adapters)
        acrylic = $network.acrylic
        dnsEngine = $network.dnsEngine
        queries = @($queries)
    }
}

function Invoke-HttpProbe {
    param([Parameter(Mandatory = $true)][string]$Url)

    try {
        $response = Invoke-WebRequest -Uri $Url -MaximumRedirection 0 -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop
        $location = [string]$response.Headers['Location']
        return [pscustomobject]@{
            url = $Url
            statusCode = [int]$response.StatusCode
            contentType = [string]$response.Headers['Content-Type']
            location = $location
            bodySample = ([string]$response.Content).Substring(0, [Math]::Min(500, ([string]$response.Content).Length))
            error = ''
        }
    }
    catch {
        $response = $_.Exception.Response
        $location = if ($response) { [string]$response.Headers['Location'] } else { '' }
        $bodySample = ''
        if ($response) {
            try {
                $stream = $response.GetResponseStream()
                if ($stream) {
                    $reader = [System.IO.StreamReader]::new($stream)
                    $body = $reader.ReadToEnd()
                    $bodySample = $body.Substring(0, [Math]::Min(500, $body.Length))
                }
            }
            catch {
                $bodySample = ''
            }
        }
        return [pscustomobject]@{
            url = $Url
            statusCode = if ($response) { [int]$response.StatusCode } else { 0 }
            contentType = if ($response) { [string]$response.Headers['Content-Type'] } else { '' }
            location = $location
            bodySample = $bodySample
            error = [string]$_
        }
    }
}

function Get-HttpFailureKind {
    param([object]$Probe)

    $errorText = [string]$Probe.error
    if ($errorText -match 'timed out|timeout') {
        return 'external-timeout'
    }
    if ($errorText -match 'name could not be resolved|No such host|DNS|Resolve') {
        return 'dns-failure'
    }
    return 'unexpected-http-result'
}

function Test-CaptivePortalEvidence {
    param([object]$Probe)

    $body = [string]$Probe.bodySample
    $location = [string]$Probe.location
    return [bool]($body -match $script:WeduCaptiveHostPattern -or $location -match $script:WeduCaptiveHostPattern)
}

function Invoke-PreAuthExternalBlockedControl {
    $probe = Invoke-HttpProbe -Url $script:DetectionUrl
    $captiveEvidence = Test-CaptivePortalEvidence -Probe $probe
    $failureKind = if ($captiveEvidence) { 'none' } else { Get-HttpFailureKind -Probe $probe }

    return [pscustomobject]@{
        control = 'pre-auth-external-blocked'
        probe = $probe
        captiveEvidenceObserved = $captiveEvidence
        preAuthExternalNetworkFailure = [bool](-not $captiveEvidence -and $failureKind -in @('external-timeout', 'dns-failure'))
        failureKind = $failureKind
        success = $captiveEvidence
    }
}

function Invoke-WeduNegativeControls {
    param([Parameter(Mandatory = $true)][object]$Config)

    $results = foreach ($control in @($Config.negativeControls)) {
        switch ($control) {
            'gateway-missing-token' { Invoke-GatewayMissingTokenControl -Config $Config }
            'pre-auth-external-blocked' { Invoke-PreAuthExternalBlockedControl }
            default { throw "Unknown WEDU lab negative control: $control" }
        }
    }

    return [pscustomobject]@{
        requested = @($Config.negativeControls)
        results = @($results)
        success = [bool](@($results | Where-Object { -not $_.success }).Count -eq 0)
    }
}

function Find-FirefoxPath {
    return @(
        "$env:ProgramFiles\Mozilla Firefox\firefox.exe",
        "${env:ProgramFiles(x86)}\Mozilla Firefox\firefox.exe"
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
}

function Find-GeckoDriverPath {
    $command = Get-Command geckodriver.exe -ErrorAction SilentlyContinue
    if ($command) {
        return $command.Source
    }

    return @(
        (Join-Path $script:RepoRoot 'tools\geckodriver.exe'),
        (Join-Path $script:RepoRoot 'tests\e2e\bin\geckodriver.exe'),
        'C:\tools\geckodriver.exe'
    ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
}

function Get-FreeTcpPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return $listener.LocalEndpoint.Port
    }
    finally {
        $listener.Stop()
    }
}

function Invoke-WebDriverJson {
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [ValidateSet('Get', 'Post', 'Delete')]
        [string]$Method = 'Get',
        [AllowNull()][object]$Body = $null
    )

    $parameters = @{
        Uri = $Uri
        Method = $Method
        TimeoutSec = 20
    }
    if ($null -ne $Body) {
        $parameters.ContentType = 'application/json'
        $parameters.Body = ($Body | ConvertTo-Json -Depth 12 -Compress)
    }

    return Invoke-RestMethod @parameters
}

function Enter-WeduTestFirefoxRemoteAutomation {
    param(
        [Parameter(Mandatory = $true)][string]$FirefoxPath
    )

    $mozillaCfgPath = Join-Path (Split-Path -Parent $FirefoxPath) 'mozilla.cfg'
    $state = [pscustomobject]@{
        Path = $mozillaCfgPath
        Enabled = $false
        OriginalBytes = $null
    }
    if (-not (Test-Path -LiteralPath $mozillaCfgPath -PathType Leaf)) {
        return $state
    }

    $originalBytes = [System.IO.File]::ReadAllBytes($mozillaCfgPath)
    $originalText = [System.Text.Encoding]::UTF8.GetString($originalBytes)
    $filteredLines = @(
        $originalText -split "`r?`n" | Where-Object {
            $_ -notmatch '^\s*lockPref\("remote\.(policy\.disabled|active-protocols)"'
        }
    )
    $temporaryText = $filteredLines -join "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllBytes($mozillaCfgPath, $utf8NoBom.GetBytes($temporaryText))

    $state.Enabled = $true
    $state.OriginalBytes = $originalBytes
    return $state
}

function Exit-WeduTestFirefoxRemoteAutomation {
    param(
        [AllowNull()][object]$State
    )

    if ($null -eq $State -or -not $State.Enabled) {
        return
    }
    [System.IO.File]::WriteAllBytes($State.Path, $State.OriginalBytes)
}

function Invoke-WeduBrowserProbe {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [bool]$SubmitLogin = $true
    )

    $firefoxPath = Find-FirefoxPath
    $geckoDriverPath = Find-GeckoDriverPath
    if (-not $firefoxPath) {
        throw 'Firefox executable was not found; cannot capture WEDU lab portal evidence.'
    }
    if (-not $geckoDriverPath) {
        throw 'geckodriver.exe was not found; cannot capture WEDU lab portal evidence.'
    }

    $port = Get-FreeTcpPort
    $geckoOutPath = Join-Path $script:ArtifactsRoot 'wedu-lab-geckodriver.out.log'
    $geckoErrPath = Join-Path $script:ArtifactsRoot 'wedu-lab-geckodriver.err.log'
    $geckoProcess = Start-Process -FilePath $geckoDriverPath `
        -ArgumentList @('--host', '127.0.0.1', '--port', [string]$port) `
        -RedirectStandardOutput $geckoOutPath `
        -RedirectStandardError $geckoErrPath `
        -PassThru `
        -WindowStyle Hidden

    $sessionId = ''
    $remoteAutomationState = $null
    try {
        $remoteAutomationState = Enter-WeduTestFirefoxRemoteAutomation -FirefoxPath $firefoxPath
        $statusUri = "http://127.0.0.1:$port/status"
        $ready = $false
        for ($attempt = 1; $attempt -le 30; $attempt++) {
            try {
                Invoke-WebDriverJson -Uri $statusUri | Out-Null
                $ready = $true
                break
            }
            catch {
                Start-Sleep -Milliseconds 250
            }
        }
        if (-not $ready) {
            throw 'geckodriver did not become ready for WEDU lab portal capture.'
        }

        $session = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session" -Method Post -Body @{
            capabilities = @{
                alwaysMatch = @{
                    browserName = 'firefox'
                    pageLoadStrategy = 'eager'
                    'moz:firefoxOptions' = @{
                        binary = $firefoxPath
                        args = @('-headless')
                    }
                }
            }
        }
        $sessionId = if ($session.value -and $session.value.sessionId) { [string]$session.value.sessionId } else { [string]$session.sessionId }
        if (-not $sessionId) {
            throw 'geckodriver did not return a session id.'
        }

        Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/timeouts" -Method Post -Body @{
            implicit = 0
            pageLoad = 10000
            script = 5000
        } | Out-Null

        $targetUrl = "http://$script:WeduHost/"
        Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/url" -Method Post -Body @{ url = $targetUrl } | Out-Null
        Start-Sleep -Seconds 2

        $finalUrlResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/url"
        $titleResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/title"
        $sourceResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/source"
        $screenshotResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/screenshot"

        $screenshotBytes = [System.Convert]::FromBase64String([string]$screenshotResult.value)
        [System.IO.File]::WriteAllBytes($script:PortalScreenshotPath, $screenshotBytes)

        $finalUrl = if ($finalUrlResult.value) { [string]$finalUrlResult.value } else { '' }
        $title = if ($titleResult.value) { [string]$titleResult.value } else { '' }
        $pageSource = if ($sourceResult.value) { [string]$sourceResult.value } else { '' }
        $portalReadyResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/execute/sync" -Method Post -Body @{
            script = 'return window.__openPathWeduPortalReady === true;'
            args = @()
        }
        $loginClicked = $false
        if ($SubmitLogin) {
            $loginSubmittedResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/execute/sync" -Method Post -Body @{
                script = @'
const form = document.querySelector('form');
const button = document.querySelector('button[type="submit"], input[type="submit"]');
if (!form || !button || button.disabled) {
  return false;
}
button.click();
return true;
'@
                args = @()
            }
            $loginClicked = [bool]$loginSubmittedResult.value
        }
        $postSubmitFinalUrl = $finalUrl
        $postSubmitNavigationCompleted = $false
        if ($loginClicked) {
            for ($attempt = 1; $attempt -le 20; $attempt++) {
                Start-Sleep -Milliseconds 250
                $postSubmitUrlResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/url"
                $postSubmitFinalUrl = if ($postSubmitUrlResult.value) { [string]$postSubmitUrlResult.value } else { '' }
                if ($postSubmitFinalUrl -and $postSubmitFinalUrl -ne $finalUrl) {
                    $postSubmitNavigationCompleted = $true
                    break
                }
            }
        }
        $finalLoginHost = ''
        try {
            $finalLoginHost = ([System.Uri]$finalUrl).Host
        }
        catch { }

        return [pscustomobject]@{
            gatewayUrl = $Config.gatewayUrl
            targetUrl = $targetUrl
            finalUrl = $finalUrl
            finalLoginHost = $finalLoginHost
            title = $title
            portalDetected = ($pageSource -match 'WEDU lab captive portal')
            portalReady = [bool]$portalReadyResult.value
            loginSubmitted = [bool]($loginClicked -and $postSubmitNavigationCompleted)
            postSubmitFinalUrl = $postSubmitFinalUrl
            postSubmitNavigationCompleted = $postSubmitNavigationCompleted
            expectedLoginHost = $script:WeduLoginHost
            expectedAssetsHost = $script:WeduAssetHost
            expectedCdnHost = $script:WeduCdnHost
            expectedAuthHost = $script:WeduAuthHost
            screenshotPath = 'wedu-lab-portal-limited-mode.png'
            geckoDriverOutPath = 'wedu-lab-geckodriver.out.log'
            geckoDriverErrPath = 'wedu-lab-geckodriver.err.log'
        }
    }
    finally {
        if ($sessionId) {
            try {
                Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId" -Method Delete | Out-Null
            }
            catch { }
        }
        if ($geckoProcess -and -not $geckoProcess.HasExited) {
            Stop-Process -Id $geckoProcess.Id -Force -ErrorAction SilentlyContinue
        }
        Exit-WeduTestFirefoxRemoteAutomation -State $remoteAutomationState
    }
}

function Invoke-WeduWebDriverPageProbe {
    param(
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$SessionId,
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$ExpectedBody
    )

    $startedAt = Get-Date
    $failureKind = 'none'
    $navigationError = ''
    try {
        Invoke-WebDriverJson -Uri "http://127.0.0.1:$Port/session/$SessionId/url" -Method Post -Body @{ url = $Url } | Out-Null
        Start-Sleep -Seconds 2
    }
    catch {
        $navigationError = [string]$_
        if ($navigationError -match 'timed out|timeout') {
            $failureKind = 'external-timeout'
        }
        elseif ($navigationError -match 'name could not be resolved|No such host|DNS|Resolve') {
            $failureKind = 'dns-failure'
        }
        else {
            $failureKind = 'unexpected-http-result'
        }
    }

    $finalUrl = ''
    $title = ''
    $source = ''
    try {
        $finalUrlResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$Port/session/$SessionId/url"
        $titleResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$Port/session/$SessionId/title"
        $sourceResult = Invoke-WebDriverJson -Uri "http://127.0.0.1:$Port/session/$SessionId/source"
        $finalUrl = if ($finalUrlResult.value) { [string]$finalUrlResult.value } else { '' }
        $title = if ($titleResult.value) { [string]$titleResult.value } else { '' }
        $source = if ($sourceResult.value) { [string]$sourceResult.value } else { '' }
    }
    catch {
        if (-not $navigationError) {
            $navigationError = [string]$_
            $failureKind = 'unexpected-http-result'
        }
    }

    $bodySample = $source.Substring(0, [Math]::Min(500, $source.Length))
    $portalMarkerAbsent = -not (($source -match $script:WeduCaptiveHostPattern) -or ($finalUrl -match $script:WeduCaptiveHostPattern))
    $expectedBodyPresent = $source -match [regex]::Escape($ExpectedBody)
    if (-not $portalMarkerAbsent) {
        $failureKind = 'portal-marker-still-present'
    }
    elseif ($failureKind -eq 'none' -and -not $expectedBodyPresent) {
        $failureKind = 'unexpected-http-result'
    }

    return [pscustomobject]@{
        targetUrl = $Url
        finalUrl = $finalUrl
        title = $title
        bodySample = $bodySample
        portalMarkerAbsent = $portalMarkerAbsent
        externalNavigationFunctional = [bool]($portalMarkerAbsent -and $expectedBodyPresent)
        failureKind = $failureKind
        startedAt = $startedAt.ToString('o')
        finishedAt = (Get-Date).ToString('o')
        error = $navigationError
    }
}

function Invoke-WeduPostAuthBrowserProbeWithRetry {
    $firefoxPath = Find-FirefoxPath
    $geckoDriverPath = Find-GeckoDriverPath
    if (-not $firefoxPath) {
        throw 'Firefox executable was not found; cannot verify WEDU lab post-auth browser navigation.'
    }
    if (-not $geckoDriverPath) {
        throw 'geckodriver.exe was not found; cannot verify WEDU lab post-auth browser navigation.'
    }

    $startedAt = Get-Date
    $attempts = @()
    $verified = $false
    $postAuthFailureKind = 'unexpected-http-result'
    $portalMarkerAbsent = $false
    $port = Get-FreeTcpPort
    $geckoOutPath = Join-Path $script:ArtifactsRoot 'wedu-lab-geckodriver-after-auth.out.log'
    $geckoErrPath = Join-Path $script:ArtifactsRoot 'wedu-lab-geckodriver-after-auth.err.log'
    $geckoProcess = Start-Process -FilePath $geckoDriverPath `
        -ArgumentList @('--host', '127.0.0.1', '--port', [string]$port) `
        -RedirectStandardOutput $geckoOutPath `
        -RedirectStandardError $geckoErrPath `
        -PassThru `
        -WindowStyle Hidden

    $sessionId = ''
    $remoteAutomationState = $null
    try {
        $remoteAutomationState = Enter-WeduTestFirefoxRemoteAutomation -FirefoxPath $firefoxPath
        $statusUri = "http://127.0.0.1:$port/status"
        $ready = $false
        for ($readyAttempt = 1; $readyAttempt -le 30; $readyAttempt++) {
            try {
                Invoke-WebDriverJson -Uri $statusUri | Out-Null
                $ready = $true
                break
            }
            catch {
                Start-Sleep -Milliseconds 250
            }
        }
        if (-not $ready) {
            throw 'geckodriver did not become ready for WEDU lab post-auth browser probe.'
        }

        $session = Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session" -Method Post -Body @{
            capabilities = @{
                alwaysMatch = @{
                    browserName = 'firefox'
                    pageLoadStrategy = 'eager'
                    'moz:firefoxOptions' = @{
                        binary = $firefoxPath
                        args = @('-headless')
                    }
                }
            }
        }
        $sessionId = if ($session.value -and $session.value.sessionId) { [string]$session.value.sessionId } else { [string]$session.sessionId }
        if (-not $sessionId) {
            throw 'geckodriver did not return a session id for WEDU lab post-auth browser probe.'
        }

        Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId/timeouts" -Method Post -Body @{
            implicit = 0
            pageLoad = 15000
            script = 5000
        } | Out-Null

        foreach ($attempt in 1..3) {
            $attemptStartedAt = Get-Date
            $detectPortal = Invoke-WeduWebDriverPageProbe -Port $port -SessionId $sessionId -Url $script:DetectionUrl -ExpectedBody 'success'
            $msftConnectTest = Invoke-WeduWebDriverPageProbe -Port $port -SessionId $sessionId -Url $script:MsftConnectTestUrl -ExpectedBody 'Microsoft Connect Test'
            $attemptResult = [pscustomobject]@{
                attempt = $attempt
                detectPortal = $detectPortal
                msftConnectTest = $msftConnectTest
                startedAt = $attemptStartedAt.ToString('o')
                finishedAt = (Get-Date).ToString('o')
            }
            $attempts += $attemptResult

            $portalMarkerAbsent = [bool]($detectPortal.portalMarkerAbsent -and $msftConnectTest.portalMarkerAbsent)
            $verified = [bool]($detectPortal.externalNavigationFunctional -and $msftConnectTest.externalNavigationFunctional)
            if ($verified) {
                $postAuthFailureKind = 'none'
                break
            }

            $postAuthFailureKind = if (-not $detectPortal.portalMarkerAbsent -or -not $msftConnectTest.portalMarkerAbsent) {
                'portal-marker-still-present'
            }
            elseif ($detectPortal.failureKind -eq 'dns-failure' -or $msftConnectTest.failureKind -eq 'dns-failure') {
                'dns-failure'
            }
            elseif ($detectPortal.failureKind -eq 'external-timeout' -or $msftConnectTest.failureKind -eq 'external-timeout') {
                'external-timeout'
            }
            else {
                'unexpected-http-result'
            }

            Start-Sleep -Seconds ([Math]::Min(5, $attempt * 2))
        }

        return [pscustomobject]@{
            postAuthBrowserNavigationVerified = $verified
            postAuthFailureKind = $postAuthFailureKind
            portalMarkerAbsent = $portalMarkerAbsent
            externalNavigationFunctional = $verified
            failureKind = $postAuthFailureKind
            attempts = @($attempts)
            startedAt = $startedAt.ToString('o')
            finishedAt = (Get-Date).ToString('o')
            geckoDriverOutPath = 'wedu-lab-geckodriver-after-auth.out.log'
            geckoDriverErrPath = 'wedu-lab-geckodriver-after-auth.err.log'
        }
    }
    finally {
        if ($sessionId) {
            try {
                Invoke-WebDriverJson -Uri "http://127.0.0.1:$port/session/$sessionId" -Method Delete | Out-Null
            }
            catch { }
        }
        if ($geckoProcess -and -not $geckoProcess.HasExited) {
            Stop-Process -Id $geckoProcess.Id -Force -ErrorAction SilentlyContinue
        }
        Exit-WeduTestFirefoxRemoteAutomation -State $remoteAutomationState
    }
}

function Assert-WeduPostconditions {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][object]$BrowserPayload,
        [Parameter(Mandatory = $true)][object]$OpenPathProtectionAfter
    )

    $results = foreach ($assertion in @($Config.postconditionAssertions)) {
        switch ($assertion) {
            'portal-detected' {
                [pscustomobject]@{ assertion = $assertion; success = [bool]$BrowserPayload.portalDetected }
            }
            'post-auth-protection-restored' {
                [pscustomobject]@{ assertion = $assertion; success = [bool]$OpenPathProtectionAfter.protectedModeRestored }
            }
            default { throw "Unknown WEDU lab postcondition assertion: $assertion" }
        }
    }

    return [pscustomobject]@{
        requested = @($Config.postconditionAssertions)
        results = @($results)
        success = [bool](@($results | Where-Object { -not $_.success }).Count -eq 0)
    }
}

function Copy-RecoveryDirectoryArtifact {
    param(
        [Parameter(Mandatory = $true)][string]$SourceRoot,
        [Parameter(Mandatory = $true)][string]$TargetRoot,
        [Parameter(Mandatory = $true)][string]$ManifestPath,
        [Parameter(Mandatory = $true)][string]$ArtifactPrefix
    )

    $files = @()
    if (Test-Path -LiteralPath $SourceRoot) {
        foreach ($file in @(Get-ChildItem -LiteralPath $SourceRoot -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc, Name)) {
            if ($file.Name -notmatch '^[A-Za-z0-9_.-]+\.json$') {
                continue
            }
            Copy-Item -LiteralPath $file.FullName -Destination (Join-Path $TargetRoot $file.Name) -Force
            $files += "$ArtifactPrefix\$($file.Name)"
        }
    }

    Save-Json -Value ([pscustomobject]@{
        files = $files
        sourceRoot = $SourceRoot
    }) -Path $ManifestPath

    return $files
}

function Copy-WeduRecoveryArtifacts {
    $resultFiles = Copy-RecoveryDirectoryArtifact `
        -SourceRoot 'C:\OpenPath\data\captive-portal-recovery-result' `
        -TargetRoot $script:RecoveryResultRoot `
        -ManifestPath $script:RecoveryResultManifestPath `
        -ArtifactPrefix 'captive-portal-recovery-result'
    $queueFiles = Copy-RecoveryDirectoryArtifact `
        -SourceRoot 'C:\OpenPath\data\captive-portal-recovery-queue' `
        -TargetRoot $script:RecoveryQueueRoot `
        -ManifestPath $script:RecoveryQueueManifestPath `
        -ArtifactPrefix 'captive-portal-recovery-queue'
    $progressFiles = Copy-RecoveryDirectoryArtifact `
        -SourceRoot 'C:\OpenPath\data\captive-portal-recovery-progress' `
        -TargetRoot $script:RecoveryProgressRoot `
        -ManifestPath $script:RecoveryProgressManifestPath `
        -ArtifactPrefix 'captive-portal-recovery-progress'

    return [pscustomobject]@{
        resultFiles = @($resultFiles)
        queueFiles = @($queueFiles)
        progressFiles = @($progressFiles)
    }
}

function Test-WeduBlockedName {
    # Refused by the local resolver: a reply, with no address of any kind.
    param([Parameter(Mandatory = $true)][string]$Name)

    $answers = @()
    $resolveError = ''
    try {
        $answers = @(Resolve-DnsName -Name $Name -Server 127.0.0.1 -DnsOnly -ErrorAction SilentlyContinue)
    }
    catch {
        # NXDOMAIN lands here, and so does silence: the reply below tells them apart.
        $resolveError = [string]$_
    }
    $refusal = Get-OpenPathE2EDnsRefusal -Name $Name
    $blocked = [bool]($refusal.Refused -and $answers.Count -eq 0)
    return [pscustomobject]@{
        Blocked = $blocked
        Detail = if ($blocked) { $resolveError } else { "reply: $($refusal.Reply); answers=$($answers.Count) $resolveError".Trim() }
    }
}

function Get-WeduAgentServiceFirewallAddress {
    # the resolvers that the firewall lets openpathd reach
    $rule = Get-NetFirewallRule -DisplayName 'OpenPath-DNS-Allow-AgentService-UDP' -ErrorAction SilentlyContinue |
        Select-Object -First 1
    if (-not $rule) { return @() }
    $filter = $rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
    return @($filter.RemoteAddress | ForEach-Object { ([string]$_) -replace '/(32|255\.255\.255\.255)$', '' })
}

function Get-WeduSplitDnsTopology {
    # Split DNS as the engine of this run serves it: the public resolver stays
    # first and the network resolver is third. Limited mode would put the network
    # resolver first.
    $acrylic = Get-WeduAcrylicDnsSnapshot
    $engine = Get-WeduDnsEngineSnapshot -Acrylic $acrylic -ExpectedEngine $script:WeduDnsEngine
    $primary = ''
    $tertiary = ''
    $policyServes = $true
    if ($script:WeduDnsEngine -eq 'openpathd') {
        $upstreams = @($engine.upstreams)
        if ($upstreams.Count -gt 0) { $primary = [string]$upstreams[0] }
        if ($upstreams.Count -gt 2) { $tertiary = [string]$upstreams[2] }
        # Both serve the declared portal; the update task that would refresh an old
        # whitelist has no source here. A resolver that the firewall blocks is an
        # upstream in name only.
        $policyServes = [bool]($engine.policyMode -in 'Protected', 'StaleFailsafe' -and
            @(Get-WeduAgentServiceFirewallAddress) -contains $script:WeduExpectedNetworkDns)
    }
    elseif ($acrylic.configPath) {
        try {
            $content = Get-Content -LiteralPath $acrylic.configPath -Raw -ErrorAction Stop
            $primary = Get-WeduAcrylicIniValue -Content $content -Key 'PrimaryServerAddress'
            $tertiary = Get-WeduAcrylicIniValue -Content $content -Key 'TertiaryServerAddress'
        }
        catch {
            $engine.error = [string]$_
        }
    }

    return [pscustomobject]@{
        dnsEngine = $engine
        primaryServerAddress = $primary
        tertiaryServerAddress = $tertiary
        active = [bool]($engine.serving -and $policyServes -and
            $primary -eq $script:WeduStalePrimaryDns -and $tertiary -eq $script:WeduExpectedNetworkDns)
    }
}

function Test-OpenPathProtectionAfter {
    $blockedDomain = 'this-should-be-blocked-test-12345.com'
    $allowedDomain = 'www.msftconnecttest.com'
    $resolverServer = '127.0.0.1'
    $network = Get-WeduNetworkSnapshot
    $adaptersUsingLocalDns = @(
        @($network.adapters) |
            Where-Object { @($_.dnsServers) -contains $resolverServer } |
            ForEach-Object { [string]$_.interfaceAlias } |
            Where-Object { $_ }
    )
    $activeAdapters = @(
        @($network.adapters) |
            Where-Object { @($_.ipv4Addresses).Count -gt 0 -or @($_.ipv4DefaultGateway).Count -gt 0 }
    )
    $adapterLocalDnsRestored = ($activeAdapters.Count -gt 0 -and $adaptersUsingLocalDns.Count -eq $activeAdapters.Count)
    $acrylicPrimaryServerAddress = if ($network.acrylic) { [string]$network.acrylic.primaryServerAddress } else { '' }
    $acrylicSecondaryServerAddress = if ($network.acrylic) { [string]$network.acrylic.secondaryServerAddress } else { '' }
    $acrylicHostsPath = ''
    $acrylicHostsReadable = $false
    $acrylicHostsError = ''
    $acrylicNxWildcardPresent = $false
    $acrylicCaptivePortalSectionPresent = $false
    $blocked = $false
    $allowedFunctional = $false
    $blockedError = ''
    $allowedError = ''

    if ($network.acrylic -and $network.acrylic.configPath) {
        $acrylicHostsPath = Join-Path (Split-Path -Parent ([string]$network.acrylic.configPath)) 'AcrylicHosts.txt'
        if (Test-Path -LiteralPath $acrylicHostsPath) {
            try {
                $acrylicHostsContent = Get-Content -LiteralPath $acrylicHostsPath -Raw -ErrorAction Stop
                $acrylicHostsReadable = $true
                $acrylicNxWildcardPresent = [bool]($acrylicHostsContent -match '(?m)^NX \*$')
                $acrylicCaptivePortalSectionPresent = [bool]($acrylicHostsContent -match 'CAPTIVE PORTAL RECOVERY')
            }
            catch {
                $acrylicHostsError = [string]$_
            }
        }
    }

    $blockedName = Test-WeduBlockedName -Name $blockedDomain
    $blocked = $blockedName.Blocked
    $blockedError = $blockedName.Detail

    try {
        $allowedAnswers = @(Resolve-DnsName -Name $allowedDomain -Server $resolverServer -DnsOnly -Type A -ErrorAction Stop)
        $allowedFunctional = ($allowedAnswers.Count -gt 0)
    }
    catch {
        $allowedError = [string]$_
    }

    $engine = Get-WeduDnsEngineSnapshot -Acrylic $network.acrylic -ExpectedEngine $script:WeduDnsEngine -TimeoutSeconds 30
    # Each engine has its own proof of the normal policy: the files of the other
    # one stay on disk.
    $policyRestored = if ($script:WeduDnsEngine -eq 'openpathd') {
        $staleStatePath = Join-Path (Join-Path $script:InstalledOpenPathRoot 'data') 'stale-failsafe-state.json'
        $engine.policyMode -eq 'Protected' -or
        ($engine.policyMode -eq 'StaleFailsafe' -and (Test-Path -LiteralPath $staleStatePath))
    }
    else {
        $acrylicHostsReadable -and -not $acrylicCaptivePortalSectionPresent
    }

    return [pscustomobject]@{
        blockedDomain = $blockedDomain
        blockedByOpenPath = $blocked
        blockedError = $blockedError
        allowedDomain = $allowedDomain
        allowedDomainFunctional = $allowedFunctional
        allowedError = $allowedError
        server = $resolverServer
        resolverServer = $resolverServer
        adapterLocalDnsRestored = $adapterLocalDnsRestored
        adaptersUsingLocalDns = @($adaptersUsingLocalDns)
        networkSnapshot = $network
        dnsEngine = $engine.engine
        dnsEngineServing = $engine.serving
        dnsEnginePolicyMode = $engine.policyMode
        dnsEngineError = $engine.error
        acrylicPrimaryServerAddress = $acrylicPrimaryServerAddress
        acrylicSecondaryServerAddress = $acrylicSecondaryServerAddress
        acrylicHostsPath = $acrylicHostsPath
        acrylicHostsReadable = $acrylicHostsReadable
        acrylicHostsError = $acrylicHostsError
        acrylicNxWildcardPresent = $acrylicNxWildcardPresent
        acrylicCaptivePortalSectionPresent = $acrylicCaptivePortalSectionPresent
        # Enforcement, local DNS, a serving engine, and its normal policy: on
        # Acrylic a readable hosts file without the captive portal section.
        protectedModeRestored = [bool]($blocked -and $allowedFunctional -and $adapterLocalDnsRestored -and $engine.serving -and $policyRestored)
    }
}

function Set-WeduConfigProperty {
    param(
        [Parameter(Mandatory = $true)][object]$Config,
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowNull()][object]$Value
    )

    if ($Config.PSObject.Properties[$Name]) {
        $Config.$Name = $Value
    }
    else {
        $Config | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force
    }
}

function Ensure-WeduDirectRunnerConfig {
    # Declare the lab portal host as a captive-portal recovery domain and point
    # the engine at a stale/public upstream. The autonomous watchdog reads
    # captivePortalDomains to know it may enter LIMITED mode, and the stale
    # primaryDNS reproduces the production condition where the configured upstream
    # cannot resolve the portal host.
    param(
        [string]$PrimaryDns = $script:WeduStalePrimaryDns,
        [string]$SecondaryDns = $script:WeduStaleSecondaryDns
    )

    $configPath = Join-Path (Join-Path $script:InstalledOpenPathRoot 'data') 'config.json'
    New-Item -ItemType Directory -Path (Split-Path $configPath -Parent) -Force | Out-Null

    if (Test-Path -LiteralPath $configPath) {
        try {
            $config = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            throw "WEDU runner config is invalid JSON at ${configPath}: $_"
        }
    }
    else {
        $config = [pscustomobject]@{}
    }

    Set-WeduConfigProperty -Config $config -Name 'primaryDNS' -Value $PrimaryDns
    Set-WeduConfigProperty -Config $config -Name 'secondaryDNS' -Value $SecondaryDns
    Set-WeduConfigProperty -Config $config -Name 'captivePortalDomains' -Value @($script:WeduConfiguredPortalDomains)
    Set-WeduConfigProperty -Config $config -Name 'enableFirewall' -Value $true

    $config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $configPath -Encoding UTF8
    return [pscustomobject]@{
        path = $configPath
        primaryDNS = [string]$config.primaryDNS
        captivePortalDomains = @($config.captivePortalDomains)
    }
}

function Set-WeduAgentServiceFirewall {
    # openpathd settled with a firewall for the upstreams of that moment, and
    # nothing in this lab rebuilds a firewall that is already in place.
    $run = Invoke-OpenPathE2EInstalledScript -OpenPathRoot $script:InstalledOpenPathRoot -Module 'Common', 'DNS', 'Firewall' `
        -Argument $script:WeduStalePrimaryDns -TimeoutSeconds 300 -Script @'
$parameters = @{ UpstreamDNS = $Argument }
$acrylicPath = Get-AcrylicPath
if ($acrylicPath) { $parameters.AcrylicPath = $acrylicPath }
if (-not (Set-OpenPathFirewall @parameters)) { throw 'the firewall was not applied' }
'@
    if (-not $run.Completed -or $run.ExitCode -ne 0) {
        throw "The firewall for the stale upstreams was not applied (completed=$($run.Completed) exit=$($run.ExitCode)): $($run.ErrorOutput)"
    }
}

function Test-WeduConfiguredUpstreamPortalResolution {
    # Probe the portal host against the configured (stale/public) upstream.
    # In a production-faithful lab this must FAIL: the configured upstream does not
    # know the internal portal host, so the agent has to recover the network DNS.
    param([AllowNull()][string]$ConfiguredUpstream)

    if ([string]::IsNullOrWhiteSpace($ConfiguredUpstream)) {
        return [pscustomobject]@{ configuredUpstream = ''; resolves = $false; addresses = @(); error = 'no configured upstream' }
    }

    $resolves = $false
    $addresses = @()
    $errorText = ''
    try {
        $answers = @(Resolve-DnsName -Name $script:WeduHost -Server $ConfiguredUpstream -DnsOnly -Type A -ErrorAction Stop)
        $addresses = @($answers | Where-Object { $_.IPAddress } | ForEach-Object { [string]$_.IPAddress })
        $resolves = [bool]($addresses.Count -gt 0)
    }
    catch {
        $errorText = [string]$_
    }

    return [pscustomobject]@{
        configuredUpstream = $ConfiguredUpstream
        resolves = $resolves
        addresses = @($addresses)
        error = $errorText
    }
}

function Invoke-WeduSplitDnsProtectedCheck {
    # Stage C2: the agent SUPPRESSES autonomous captive-portal-mode entry when
    # permanent split DNS is active. With the watchdog ENABLED and running normally
    # the captive-portal marker must NEVER appear across multiple watchdog cycles
    # (markerNeverPresent), while the portal host resolves in protected mode via
    # the third upstream (the network DHCP DNS). The distinguishing split
    # signal: network DNS on TERTIARY, configured public resolver stays PRIMARY.
    # Two independent proofs, each in the environment it needs:
    #  Phase 1 (SUPPRESSION): watchdog ENABLED, driven past the legacy entry
    #    threshold -- the captive-portal marker must NEVER appear.
    #  Phase 2 (SPLIT DNS RESOLVES): watchdog AND update tasks DISABLED so nothing
    #    races the engine config or switches the engine (only the Update task
    #    does, and every phase names the engine it expects), then apply split DNS via the real product path
    #    (Test-DNSHealth.ps1 once) and confirm the portal resolves through the
    #    third upstream. The lab runs several engine-mutating tasks concurrently
    #    (the update task always fails here for lack of a whitelist URL, and the
    #    scheduled watchdog overlaps our triggered runs), which intermittently
    #    blanks the third upstream right after the drift refresh applies it; none
    #    of that happens in production, so phase 2 observes the topology with the
    #    contenders quiesced.
    param(
        [int]$SuppressionCycles = 3,
        [int]$ResolveAttempts = 10,
        [int]$ResolveDelaySeconds = 3
    )

    $runError = ''
    $applied = $false
    $primaryServerAddress = ''
    $tertiaryServerAddress = ''
    $splitTopologyActive = $false
    $engine = $null
    $portalAddresses = @()
    $portalResolveError = ''
    $resolvedAtLeastOnce = $false
    $blockedDomainStillBlocked = $false
    $blockedError = ''
    $markerNeverPresent = $true

    # === Phase 1: suppression (watchdog ENABLED) ===
    for ($cycle = 1; $cycle -le $SuppressionCycles; $cycle++) {
        try {
            $priorRun = Get-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction SilentlyContinue |
                Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
            $priorRunTime = if ($priorRun) { [datetime]$priorRun.LastRunTime } else { [datetime]::MinValue }
            Start-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction Stop
            $started = $false
            for ($wait = 1; $wait -le 280; $wait++) {
                Start-Sleep -Milliseconds 500
                $info = Get-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction SilentlyContinue |
                    Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
                if (-not $info) { continue }
                # 267009 (0x41301) == task running; LastTaskResult overflows [int].
                $running = ([long]$info.LastTaskResult -eq 267009)
                $ranThisCycle = ([datetime]$info.LastRunTime -gt $priorRunTime)
                if (-not $started) {
                    if ($running -or $ranThisCycle) { $started = $true }
                    continue
                }
                if (-not $running) { break }
            }
        }
        catch {
            $runError = ($runError + " | suppress cycle ${cycle}: $_").Trim(' |')
        }

        # The C2 keystone: the marker must NEVER appear after a watchdog run while
        # split DNS is active -- not on this cycle, not on any cycle.
        if (Test-Path -LiteralPath $script:CaptiveMarkerPath) {
            $markerNeverPresent = $false
        }
        if ($cycle -lt $SuppressionCycles) {
            Start-Sleep -Seconds $ResolveDelaySeconds
        }
    }

    # === Phase 2: split DNS resolves (deterministic, contenders quiesced) ===
    try {
        # Stop and drain every scheduled writer again after the suppression cycles.
        # A task can be recreated or an old child can survive while phase 1 runs;
        # split-DNS application must start from an empty writer set.
        Stop-WeduConcurrentOpenPathTasks
        # Let any in-flight run of those tasks finish so it cannot rewrite the
        # config after we apply split DNS below.
        Start-Sleep -Seconds 5
        Remove-Item -LiteralPath $script:CaptiveMarkerPath, $script:CaptiveObservationPath -Force -ErrorAction SilentlyContinue

        $watchdogScript = Join-Path $script:InstalledOpenPathRoot 'scripts\Test-DNSHealth.ps1'
        for ($attempt = 1; $attempt -le $ResolveAttempts; $attempt++) {
            try {
                if (Test-Path -LiteralPath $watchdogScript) {
                    $directOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $watchdogScript 2>&1 | Out-String
                    Set-Content -LiteralPath (Join-Path $script:ArtifactsRoot 'wedu-lab-watchdog-direct.txt') -Value ("attempt=$attempt exit=$LASTEXITCODE`n--- output ---`n$directOut") -Encoding UTF8 -ErrorAction SilentlyContinue
                    $applied = $true
                }
            }
            catch {
                $runError = ($runError + " | apply ${attempt}: $_").Trim(' |')
            }
            # A direct run must never enter portal mode either (suppression holds).
            if (Test-Path -LiteralPath $script:CaptiveMarkerPath) {
                $markerNeverPresent = $false
            }

            $topology = Get-WeduSplitDnsTopology
            $primaryServerAddress = $topology.primaryServerAddress
            $tertiaryServerAddress = $topology.tertiaryServerAddress
            $splitTopologyActive = $topology.active
            $engine = $topology.dnsEngine
            try {
                $answers = @(Resolve-DnsName -Name $script:WeduHost -Server 127.0.0.1 -DnsOnly -Type A -ErrorAction Stop)
                $cycleAddresses = @($answers | Where-Object { $_.IPAddress } | ForEach-Object { [string]$_.IPAddress })
                if ($cycleAddresses.Count -gt 0) {
                    $portalAddresses = $cycleAddresses
                    $resolvedAtLeastOnce = $true
                    $portalResolveError = ''
                }
            }
            catch {
                $portalResolveError = [string]$_
            }
            if ($splitTopologyActive -and $resolvedAtLeastOnce) {
                break
            }
            if ($attempt -lt $ResolveAttempts) {
                Start-Sleep -Seconds $ResolveDelaySeconds
            }
        }

        $blockedName = Test-WeduBlockedName -Name 'this-should-be-blocked-test-12345.com'
        $blockedDomainStillBlocked = $blockedName.Blocked
        $blockedError = $blockedName.Detail
    }
    finally {
        # Keep the update writer quiesced, but restore the product's watchdog and
        # SSE surfaces for the final protected-mode assertion. No competing task
        # can rewrite the engine config, and the controller rolls the VM back afterward.
        Stop-WeduConcurrentOpenPathTasks
        Enable-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction Stop | Out-Null
        Enable-ScheduledTask -TaskName 'OpenPath-SSE' -ErrorAction Stop | Out-Null
    }

    $portalResolvesInProtectedMode = [bool]$resolvedAtLeastOnce
    return [pscustomobject]@{
        portalHost = $script:WeduHost
        portalResolvesInProtectedMode = $portalResolvesInProtectedMode
        portalAddresses = @($portalAddresses)
        portalResolveError = $portalResolveError
        markerNeverPresent = $markerNeverPresent
        blockedDomainStillBlocked = $blockedDomainStillBlocked
        blockedError = $blockedError
        splitTopologyActive = $splitTopologyActive
        primaryServerAddress = $primaryServerAddress
        tertiaryServerAddress = $tertiaryServerAddress
        dnsEngine = $engine
        appliedViaProductPath = $applied
        watchdogRunError = $runError
    }
}

function Test-WeduPostAuthNetworkFidelity {
    # Production-faithful post-auth posture: once the user authenticates, the
    # network is OPEN (general egress works -- that is exactly why a stuck relaxed
    # mode shows up as fully unrestricted navigation in production), while the
    # portal host REMAINS resolvable only through the network's own DNS. Both must
    # hold or the exit phase would be proving the wrong thing (e.g. the portal host
    # suddenly becoming publicly resolvable would let the exit pass for the wrong
    # reason).
    $publicProbeDomain = 'www.msftconnecttest.com'
    $publicResolver = $script:WeduStalePrimaryDns

    $publicDnsResolves = $false
    $publicDnsError = ''
    try {
        $answers = @(Resolve-DnsName -Name $publicProbeDomain -Server $publicResolver -DnsOnly -Type A -ErrorAction Stop)
        $publicDnsResolves = (@($answers | Where-Object { $_.IPAddress }).Count -gt 0)
    }
    catch {
        $publicDnsError = [string]$_
    }

    # Fallback "network open" signal that does not depend on the local OpenPath
    # firewall allowing direct client DNS to the public resolver: the NCSI-style
    # probe must return its REAL content (no portal interception) post-auth.
    $detectionProbe = Invoke-HttpProbe -Url $script:DetectionUrl
    $externalHttpFunctional = [bool](
        $detectionProbe.statusCode -eq 200 -and
        -not (Test-CaptivePortalEvidence -Probe $detectionProbe)
    )
    $postAuthExternalNetworkOpen = [bool]($publicDnsResolves -or $externalHttpFunctional)

    $portalHostProbe = Test-WeduConfiguredUpstreamPortalResolution -ConfiguredUpstream $publicResolver
    $postAuthPortalHostStillNetworkOnly = [bool](
        $postAuthExternalNetworkOpen -and
        -not $portalHostProbe.resolves
    )

    return [pscustomobject]@{
        publicResolver = $publicResolver
        publicProbeDomain = $publicProbeDomain
        publicDnsResolves = $publicDnsResolves
        publicDnsError = $publicDnsError
        externalHttpFunctional = $externalHttpFunctional
        detectionProbe = $detectionProbe
        portalHostProbe = $portalHostProbe
        postAuthExternalNetworkOpen = $postAuthExternalNetworkOpen
        postAuthPortalHostStillNetworkOnly = $postAuthPortalHostStillNetworkOnly
    }
}

function Invoke-WeduSplitDnsPrime {
    <#
    .SYNOPSIS
    Runs one OpenPath watchdog cycle so Acrylic + the firewall pick up the lab
    network's DhcpNameServer as the split-DNS portal upstream before the fail-closed
    precondition is evaluated.
    .DESCRIPTION
    After the controller moves this VM onto the WEDU lab subnet, OpenPath has not yet
    had a scheduled watchdog cycle to reconfigure split DNS for the new DhcpNameServer
    (Get-OpenPathSplitDnsPortalUpstreams). The watchdog also re-pins the adapter DNS to
    127.0.0.1, so without a primed cycle Assert-WeduLabNetwork observes adapter=127.0.0.1
    with a stale Acrylic upstream and fail-closes. Priming one cycle makes the split-DNS
    state deterministic before the precondition snapshot. Non-fatal: Assert-WeduLabNetwork
    remains the real fail-closed gate.
    #>
    try {
        $prior = Get-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction SilentlyContinue |
            Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
        $priorRunTime = if ($prior) { [datetime]$prior.LastRunTime } else { [datetime]::MinValue }
        Start-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction Stop
        for ($wait = 1; $wait -le 240; $wait++) {
            Start-Sleep -Milliseconds 500
            $info = Get-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction SilentlyContinue |
                Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
            if (-not $info) { continue }
            # 267009 (0x41301) == task currently running; LastTaskResult overflows [int].
            $running = ([long]$info.LastTaskResult -eq 267009)
            $ranThisCycle = ([datetime]$info.LastRunTime -gt $priorRunTime)
            if ($ranThisCycle -and -not $running) { break }
        }
    }
    catch {
        # Swallow: a failed prime just leaves Assert-WeduLabNetwork to fail-close as before.
    }
}

function Stop-WeduConcurrentOpenPathTasks {
    <#
    Stops and disables OpenPath scheduled-task writers left by the runner's
    baseline installation. The WEDU harness owns the watchdog proof, but the
    update, SSE, startup, and agent-update tasks must not rewrite Acrylic while
    the lab is observing split DNS. The controller snapshot restores the VM
    after the run, so this isolation is scoped to the canary transaction.
    #>
    $taskNames = @(
        'OpenPath-Update',
        'OpenPath-RuntimeDependencyApply',
        'OpenPath-CaptivePortalRecovery',
        'OpenPath-Startup',
        'OpenPath-SSE',
        'OpenPath-AgentUpdate',
        $script:WatchdogTaskName
    )

    foreach ($taskName in $taskNames) {
        try { Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue } catch { }
        try { Disable-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue | Out-Null } catch { }
    }

    # Stop-ScheduledTask does not reliably terminate a PowerShell child that was
    # detached by a prior runner invocation. Find only the known OpenPath writer
    # scripts under the installed root; never match this WEDU harness or another
    # checkout. The staged watchdog is enabled only after this drain completes.
    $writerScriptNames = @(
        'Update-OpenPath.ps1',
        'Apply-RuntimeDependencyQueue.ps1',
        'Recover-CaptivePortal.ps1',
        'Start-SSEListener.ps1',
        'OpenPath.ps1'
    )
    $writerScriptNames += 'Test-DNSHealth.ps1'
    $writerScriptPaths = @(
        $writerScriptNames | ForEach-Object {
            Join-Path (Join-Path $script:InstalledOpenPathRoot 'scripts') $_
        }
    )

    $deadline = (Get-Date).AddSeconds(120)
    do {
        $runningTasks = @(
            Get-ScheduledTask -TaskName $taskNames -ErrorAction SilentlyContinue |
                Where-Object { $_.State -eq 'Running' } |
                Select-Object -ExpandProperty TaskName
        )

        $writerProcesses = @(
            Get-CimInstance -ClassName Win32_Process -ErrorAction Stop |
                Where-Object {
                    $commandLine = [string]$_.CommandLine
                    @(
                        $writerScriptPaths | Where-Object {
                            $commandLine.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
                        }
                    ).Count -gt 0
                }
        )
        foreach ($writerProcess in $writerProcesses) {
            try {
                Stop-Process -Id ([int]$writerProcess.ProcessId) -Force -ErrorAction Stop
            }
            catch {
                # Re-scan until the deadline; an already-exited process is harmless,
                # while a surviving writer causes the fail-closed throw below.
            }
        }

        if ($runningTasks.Count -eq 0 -and $writerProcesses.Count -eq 0) {
            return
        }
        Start-Sleep -Seconds 1
    } while ((Get-Date) -lt $deadline)

    $remainingWriters = @(
        Get-CimInstance -ClassName Win32_Process -ErrorAction SilentlyContinue |
            Where-Object {
                $commandLine = [string]$_.CommandLine
                @(
                    $writerScriptPaths | Where-Object {
                        $commandLine.IndexOf($_, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
                    }
                ).Count -gt 0
            } |
            ForEach-Object { "$($_.ProcessId):$($_.CommandLine)" }
    )
    throw "WEDU lab could not quiesce OpenPath writers: tasks=[$($runningTasks -join ', ')] processes=[$($remainingWriters -join ' | ')]"
}

function Invoke-WeduLabRun {
    if ($script:WeduDnsEngine -notin 'acrylic', 'openpathd') {
        throw "OPENPATH_WEDU_LAB_DNS_ENGINE must be acrylic or openpathd, got: $($script:WeduDnsEngine)"
    }
    Ensure-ArtifactRoot
    $config = Get-WeduLabConfig

    # A VM snapshot preserves the installed OpenPath tasks, and a previous
    # watchdog/update process can still be alive when the lab subnet comes up.
    # Quiesce that baseline before the first probe; otherwise the later staged
    # watchdog would race an unrelated writer and the evidence would be invalid.
    Stop-WeduConcurrentOpenPathTasks
    Invoke-WeduSplitDnsPrime

    $networkBefore = Get-WeduNetworkSnapshot
    Save-Json -Value $networkBefore -Path $script:NetworkBeforePath
    $labNetwork = Assert-WeduLabNetwork -Snapshot $networkBefore -ExpectedSubnet $config.expectedSubnet -ExpectedDns $config.expectedDns

    $gatewayReset = Invoke-GatewayControl -Config $config -Operation 'gateway-reset' -Path '/lab/reset'
    if (-not $gatewayReset.success) {
        throw "Gateway reset failed: $($gatewayReset.error)"
    }

    $negativeControls = Invoke-WeduNegativeControls -Config $config
    if (-not $negativeControls.success) {
        throw 'WEDU lab negative controls did not all pass.'
    }

    $successProbe = Invoke-HttpProbe -Url $script:DetectionUrl
    $portalProbe = Invoke-HttpProbe -Url "http://$script:WeduHost/"
    $passiveFinalUrl = if ($portalProbe.location) { [string]$portalProbe.location } else { "http://$script:WeduHost/" }
    $passiveFinalHost = ''
    try {
        $passiveFinalHost = ([System.Uri]$passiveFinalUrl).Host
    }
    catch { }
    $browserBefore = [pscustomobject]@{
        gatewayUrl = $config.gatewayUrl
        targetUrl = "http://$script:WeduHost/"
        finalUrl = $passiveFinalUrl
        finalLoginHost = $passiveFinalHost
        title = ''
        portalDetected = (Test-CaptivePortalEvidence -Probe $portalProbe)
        portalReady = $false
        loginSubmitted = $false
        postSubmitFinalUrl = $passiveFinalUrl
        postSubmitNavigationCompleted = $false
        expectedLoginHost = $script:WeduLoginHost
        expectedAssetsHost = $script:WeduAssetHost
        expectedCdnHost = $script:WeduCdnHost
        expectedAuthHost = $script:WeduAuthHost
        screenshotPath = ''
        geckoDriverOutPath = ''
        geckoDriverErrPath = ''
    }
    $browserPortalDetected = [bool]$browserBefore.portalDetected
    $weduHostPortalDetected = Test-CaptivePortalEvidence -Probe $portalProbe
    $detectPortalInterceptionObserved = Test-CaptivePortalEvidence -Probe $successProbe
    $browserBeforePayload = [pscustomobject]@{
        detectionProbe = $successProbe
        portalProbe = $portalProbe
        browser = $browserBefore
        expectedPortalContent = 'WEDU lab captive portal'
        browserPortalDetected = $browserPortalDetected
        weduHostPortalDetected = $weduHostPortalDetected
        detectPortalInterceptionObserved = $detectPortalInterceptionObserved
        portalDetected = [bool]($browserPortalDetected -and $weduHostPortalDetected)
    }
    Save-Json -Value $browserBeforePayload -Path $script:BrowserBeforePath

    # openpathd switches inside the staging, before authentication, when only the
    # network resolver answers. The stale upstreams follow.
    if ($script:WeduDnsEngine -eq 'openpathd') {
        $null = Ensure-WeduDirectRunnerConfig -PrimaryDns $script:WeduExpectedNetworkDns -SecondaryDns $script:WeduExpectedNetworkDns
        Initialize-OpenPathE2EWhitelist -OpenPathRoot $script:InstalledOpenPathRoot
    }
    Stage-OpenPathDirectRunnerRuntime `
        -RepoRoot $script:RepoRoot `
        -InstalledOpenPathRoot $script:InstalledOpenPathRoot `
        -InstalledRecoveryScriptPath $script:InstalledRecoveryScriptPath `
        -MissingArtifactContext 'WEDU direct-runner checkout' `
        -DnsEngine $script:WeduDnsEngine

    # Declare the portal host as a recovery domain and force a stale/public
    # upstream so the watchdog has captivePortalDomains declared and a configured
    # upstream that cannot resolve the portal host.
    $runnerConfig = Ensure-WeduDirectRunnerConfig

    # Register-OpenPathTask recreates all tasks enabled. Quiesce every writer,
    # including any watchdog left alive by that replacement, before enabling the
    # staged watchdog for its suppression proof.
    Stop-WeduConcurrentOpenPathTasks
    if ($script:WeduDnsEngine -eq 'openpathd') { Set-WeduAgentServiceFirewall }
    # Acrylic may still be stopped here; the watchdog starts it, and the checks
    # below require the engine to serve.
    $null = Get-OpenPathE2EDnsEngine -OpenPathRoot $script:InstalledOpenPathRoot -ExpectedEngine $script:WeduDnsEngine
    Enable-ScheduledTask -TaskName $script:WatchdogTaskName -ErrorAction Stop | Out-Null

    # Stage C2 invariant: with split DNS active the watchdog SUPPRESSES autonomous
    # captive-portal-mode entry. Drive the real scheduled task N cycles and assert
    # the marker NEVER appears while the portal host resolves via the third upstream.
    $splitDnsProtected = Invoke-WeduSplitDnsProtectedCheck
    Save-Json -Value $splitDnsProtected -Path $script:SplitDnsProtectedPath

    # Negative control: the configured (stale/public) upstream must NOT resolve the
    # portal host -- otherwise the lab is not reproducing the production condition.
    # Probe only after the split-DNS check applied the configured topology through
    # the real product path: while the captive portal is still active the agent
    # legitimately pins the network resolver as the primary upstream, so the
    # effective upstream only reads as the configured one once the product path has
    # applied it (phase 2 also leaves the rival engine writers quiesced, which
    # keeps this measurement deterministic).
    $networkForUpstream = Get-WeduNetworkSnapshot
    $configuredUpstream = ''
    if ($script:WeduDnsEngine -eq 'openpathd') {
        $configuredUpstream = [string](@($networkForUpstream.dnsEngine.upstreams) | Select-Object -First 1)
    }
    elseif ($networkForUpstream.acrylic -and $networkForUpstream.acrylic.primaryServerAddress) {
        $configuredUpstream = [string]$networkForUpstream.acrylic.primaryServerAddress
    }
    if ([string]::IsNullOrWhiteSpace($configuredUpstream)) {
        $configuredUpstream = [string]$runnerConfig.primaryDNS
    }
    $configuredUpstreamProbe = Test-WeduConfiguredUpstreamPortalResolution -ConfiguredUpstream $configuredUpstream
    $configuredUpstreamResolvesPortalHost = [bool]$configuredUpstreamProbe.resolves
    Save-Json -Value $configuredUpstreamProbe -Path (Join-Path $script:ArtifactsRoot 'wedu-lab-configured-upstream-probe.json')

    # Capture the agent log so a failure here (e.g. the drift refresh not applying
    # the third upstream via the scheduled watchdog task) is diagnosable.
    Copy-Item -LiteralPath 'C:\OpenPath\data\logs\openpath.log' -Destination (Join-Path $script:ArtifactsRoot 'wedu-lab-openpath.log') -ErrorAction SilentlyContinue

    $dnsBefore = Get-WeduDnsSnapshot
    Save-Json -Value $dnsBefore -Path $script:DnsBeforePath

    # The browser login is the ONLY authentication act: the portal's /session
    # handler flips the gateway firewall to authenticated mode, exactly as a real
    # user sign-in does. The harness must NEVER flip the gateway through the
    # control endpoint. With split DNS active the portal resolves in protected mode
    # (no limited-mode entry), so the browser reaches it via the third upstream.
    $browserLimited = Invoke-WeduBrowserProbe -Config $config

    # Diagnostic fields retained for the evidence contract (diagnostic-only,
    # not used in $success): split DNS replaces limited-mode host plumbing.
    $bootstrapHosts = @()
    $redirectHosts = @()
    $resourceHosts = @()
    $observedRuntimeHosts = @()
    $pendingRuntimeHosts = @()
    $discoveryTruncated = $false
    $fallbackMode = ''

    $postAuthNetworkFidelity = Test-WeduPostAuthNetworkFidelity
    Save-Json -Value $postAuthNetworkFidelity -Path $script:PostAuthNetworkFidelityPath
    $gatewayAuthenticated = [pscustomobject]@{
        via = 'browser-login'
        loginSubmitted = [bool]$browserLimited.loginSubmitted
        externalNetworkOpen = [bool]$postAuthNetworkFidelity.postAuthExternalNetworkOpen
        success = [bool]($browserLimited.loginSubmitted -and $postAuthNetworkFidelity.postAuthExternalNetworkOpen)
    }

    # Post-auth marker check: with split DNS suppression the marker must STILL never
    # have appeared -- not before auth, not after. Capture the live state.
    $postAuthMarkerNeverPresent = (-not (Test-Path -LiteralPath $script:CaptiveMarkerPath))

    $browserAfterAuth = Invoke-WeduPostAuthBrowserProbeWithRetry
    Save-Json -Value $browserAfterAuth -Path $script:BrowserAfterAuthPath
    $dnsPostAuth = Get-WeduDnsSnapshot
    Save-Json -Value $dnsPostAuth -Path $script:DnsPostAuthPath

    $networkAfter = Get-WeduNetworkSnapshot
    Save-Json -Value $networkAfter -Path $script:NetworkAfterPath

    $openPathProtectionAfter = Test-OpenPathProtectionAfter
    Save-Json -Value $openPathProtectionAfter -Path $script:OpenPathProtectionAfterPath
    $postconditionAssertions = Assert-WeduPostconditions -Config $config -BrowserPayload $browserBeforePayload -OpenPathProtectionAfter $openPathProtectionAfter
    if (-not $postconditionAssertions.success) {
        throw 'WEDU lab postcondition assertions did not all pass.'
    }
    $recoveryArtifacts = Copy-WeduRecoveryArtifacts

    $targetPlatformSymptomCleared = [bool]($browserAfterAuth.postAuthBrowserNavigationVerified)
    $success = [bool](
        $labNetwork.labNetworkVerified -and
        (-not $configuredUpstreamResolvesPortalHost) -and
        $splitDnsProtected.portalResolvesInProtectedMode -and
        $splitDnsProtected.markerNeverPresent -and
        $splitDnsProtected.splitTopologyActive -and
        $splitDnsProtected.blockedDomainStillBlocked -and
        $browserLimited.portalReady -and
        $browserLimited.finalLoginHost -eq $script:WeduLoginHost -and
        $browserLimited.loginSubmitted -and
        $gatewayAuthenticated.success -and
        $postAuthNetworkFidelity.postAuthExternalNetworkOpen -and
        $postAuthNetworkFidelity.postAuthPortalHostStillNetworkOnly -and
        $postAuthMarkerNeverPresent -and
        $openPathProtectionAfter.protectedModeRestored -and
        $targetPlatformSymptomCleared
    )

    return [pscustomobject]@{
        schemaVersion = 2
        profile = 'captive-portal-wedu-lab'
        # The engine found at the end of the run, not the one that was asked for.
        dnsEngine = [string]$openPathProtectionAfter.dnsEngine
        success = $success
        evidenceLevel = 'wedu-lab-direct-runner'
        targetPlatformSymptomCleared = [bool]$targetPlatformSymptomCleared
        configuredUpstreamResolvesPortalHost = [bool]$configuredUpstreamResolvesPortalHost
        configuredUpstreamProbe = $configuredUpstreamProbe
        gatewayAuthenticated = $gatewayAuthenticated
        postAuthMarkerNeverPresent = [bool]$postAuthMarkerNeverPresent
        postAuthExternalNetworkOpen = [bool]$postAuthNetworkFidelity.postAuthExternalNetworkOpen
        postAuthPortalHostStillNetworkOnly = [bool]$postAuthNetworkFidelity.postAuthPortalHostStillNetworkOnly
        postAuthNetworkFidelity = $postAuthNetworkFidelity
        splitDnsProtected = $splitDnsProtected
        splitDnsProtectedPath = 'wedu-lab-split-dns-protected.json'
        runnerConfig = $runnerConfig
        labNetwork = $labNetwork
        gatewayReset = $gatewayReset
        negativeControls = $negativeControls
        dnsBeforePath = 'wedu-lab-dns-before.json'
        browserBeforePath = 'wedu-lab-browser-before.json'
        browserAfterAuthPath = 'wedu-lab-browser-post-auth.json'
        dnsPostAuthPath = 'wedu-lab-dns-post-auth.json'
        portalScreenshotPath = 'wedu-lab-portal-limited-mode.png'
        networkAfterPath = 'wedu-lab-network-after.json'
        openPathProtectionAfterPath = 'wedu-lab-openpath-protection-after.json'
        browserBefore = $browserBeforePayload
        browserAfterAuth = $browserAfterAuth
        dnsPostAuth = $dnsPostAuth
        # Diagnostic-only fields retained for the evidence contract.
        bootstrapHosts = @($bootstrapHosts)
        redirectHosts = @($redirectHosts)
        resourceHosts = @($resourceHosts)
        observedRuntimeHosts = @($observedRuntimeHosts)
        pendingRuntimeHosts = @($pendingRuntimeHosts)
        discoveryTruncated = $discoveryTruncated
        fallbackMode = $fallbackMode
        postAuthBrowserNavigationVerified = [bool]$browserAfterAuth.postAuthBrowserNavigationVerified
        postAuthFailureKind = [string]$browserAfterAuth.postAuthFailureKind
        openPathProtectionAfter = $openPathProtectionAfter
        postconditionAssertions = $postconditionAssertions
        recoveryArtifacts = $recoveryArtifacts
        timestamp = (Get-Date).ToString('o')
    }
}

try {
    # Start from a clean slate so a stale result from a previous run can never be
    # mistaken for this run's evidence.
    Remove-Item -LiteralPath $script:ResultPath -Force -ErrorAction SilentlyContinue
    $result = Invoke-WeduLabRun
    Save-Json -Value $result -Path $script:ResultPath
    if (-not $result.success) {
        throw 'WEDU lab direct-runner checks did not all pass.'
    }
}
catch {
    # Never clobber a rich result written above: its per-phase evidence is exactly
    # what a failed run needs for diagnosis. The bare error payload is only for
    # runs that died before Invoke-WeduLabRun could produce a result.
    if (-not (Test-Path -LiteralPath $script:ResultPath)) {
        $errorPayload = [pscustomobject]@{
            schemaVersion = 2
            profile = 'captive-portal-wedu-lab'
            requestedDnsEngine = $script:WeduDnsEngine
            success = $false
            evidenceLevel = 'wedu-lab-direct-runner'
            targetPlatformSymptomCleared = $false
            error = [string]$_
            timestamp = (Get-Date).ToString('o')
        }
        Save-Json -Value $errorPayload -Path $script:ResultPath
    }
    throw
}
