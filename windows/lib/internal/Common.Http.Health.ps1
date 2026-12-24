function Test-InternetConnection {
    <#
    .SYNOPSIS
        Tests if there is an active internet connection
    #>
    $testServer = '8.8.8.8'
    try {
        $result = Test-NetConnection -ComputerName $testServer -Port 53 -WarningAction SilentlyContinue
        return $result.TcpTestSucceeded
    }
    catch {
        return $false
    }
}

function Get-OpenPathVmInternetPostureStatePath {
    # Written by Sync-OpenPathVmInternetState (Network.VmInternet.ps1).
    return Join-Path $script:OpenPathRoot 'data\vm-internet-state.json'
}

function Get-OpenPathConfigPosture {
    <#
    .SYNOPSIS
        Builds the allowlisted effective flag-posture map for health reports.
    .DESCRIPTION
        Windows reports only the posture keys that exist on this platform.
        Values are canonical posture strings ('true'/'false'), matching the
        ConfigPosture schema in @openpath/shared. vmInternet (blocked, allowed,
        none, pending or failed) is omitted while there is no state.
    #>
    param(
        [PSCustomObject]$Config
    )

    $egressFloorEnabled = $false
    if ($Config -and $Config.PSObject.Properties['outboundEgressFloorEnabled']) {
        $egressFloorEnabled = [bool]$Config.outboundEgressFloorEnabled
    }

    $failureMode = 'protected'
    if ($Config -and $Config.PSObject.Properties['failureMode'] -and $Config.failureMode) {
        $failureMode = ([string]$Config.failureMode).Trim().ToLowerInvariant()
        if ($failureMode -notin @('protected', 'open')) { $failureMode = 'protected' }
    }

    $posture = @{}
    if ($egressFloorEnabled) {
        $posture['outboundEgressFloorEnabled'] = 'true'
    }
    else {
        $posture['outboundEgressFloorEnabled'] = 'false'
    }
    $posture['failureMode'] = $failureMode

    try {
        $statePath = Get-OpenPathVmInternetPostureStatePath
        if (Test-Path -LiteralPath $statePath) {
            $vmInternet = [string](Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop | ConvertFrom-Json).posture
            if ($vmInternet -cin @('blocked', 'allowed', 'none', 'pending', 'failed')) {
                $posture['vmInternet'] = $vmInternet
            }
        }
    }
    catch {
        Write-Verbose "Virtual machine Internet state is not readable: $_"
    }
    return $posture
}

function Get-OpenPathHealthReportFailStreakPath {
    return Join-Path $script:OpenPathRoot 'data\health-report-fail-streak.txt'
}

function Get-OpenPathHealthReportFailStreak {
    $path = Get-OpenPathHealthReportFailStreakPath
    if (-not (Test-Path $path)) {
        return 0
    }
    $raw = Get-Content $path -Raw -ErrorAction SilentlyContinue
    $value = 0
    if ([int]::TryParse(("$raw").Trim(), [ref]$value) -and $value -ge 0) {
        return $value
    }
    return 0
}

function Set-OpenPathHealthReportFailStreak {
    param(
        [Parameter(Mandatory = $true)]
        [int]$Value
    )
    $path = Get-OpenPathHealthReportFailStreakPath
    $dir = Split-Path $path -Parent
    if (-not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    Set-Content -Path $path -Value ([string]$Value) -Encoding ASCII
}

function Send-OpenPathHealthReport {
    <#
    .SYNOPSIS
        Sends machine health status to central API via tRPC
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Status,

        [bool]$DnsServiceRunning = $false,

        [bool]$DnsResolving = $false,

        [int]$FailCount = 0,

        [string]$Actions = '',

        [string]$Version = 'unknown',

        [string[]]$ReasonCodes = @()
    )

    $config = $null
    try {
        $config = Get-OpenPathConfig
    }
    catch {
        return $false
    }

    if (-not ($config.PSObject.Properties['apiUrl']) -or -not $config.apiUrl) {
        return $false
    }

    $versionToSend = $Version
    if ($versionToSend -eq 'unknown' -and $config.PSObject.Properties['version'] -and $config.version) {
        $versionToSend = [string]$config.version
    }

    $authToken = ''
    if ($config.PSObject.Properties['whitelistUrl'] -and $config.whitelistUrl) {
        $authToken = Get-OpenPathMachineTokenFromWhitelistUrl -WhitelistUrl ([string]$config.whitelistUrl)
    }

    if (-not $authToken -and $config.PSObject.Properties['healthApiSecret'] -and $config.healthApiSecret) {
        $authToken = [string]$config.healthApiSecret
    }
    elseif (-not $authToken -and $env:OPENPATH_HEALTH_API_SECRET) {
        $authToken = [string]$env:OPENPATH_HEALTH_API_SECRET
    }

    # Canonical field names (v1.3+): agentVersion and platform are added alongside
    # the legacy version field so old API versions also accept the payload.
    # dnsState mirrors dnsResolving for the canonical schema.
    $failStreak = Get-OpenPathHealthReportFailStreak
    $normalizedReasonCodes = @()
    $seenReasonCodes = @{}
    foreach ($reasonCode in @($ReasonCodes)) {
        $candidate = [string]$reasonCode
        if ($candidate -cmatch '^[a-z][a-z0-9_]{2,63}$' -and -not $seenReasonCodes.ContainsKey($candidate)) {
            $seenReasonCodes[$candidate] = $true
            if ($normalizedReasonCodes.Count -lt 32) {
                $normalizedReasonCodes += $candidate
            }
        }
    }
    $reportBody = @{
        hostname       = Get-OpenPathMachineName
        status         = $Status
        dnsmasqRunning = [bool]$DnsServiceRunning
        dnsResolving   = [bool]$DnsResolving
        dnsState       = [bool]$DnsResolving
        failCount      = [int]$FailCount
        actions        = [string]$Actions
        version        = [string]$versionToSend
        agentVersion   = [string]$versionToSend
        platform       = 'windows'
        configPosture  = Get-OpenPathConfigPosture -Config $config
    }
    if ($normalizedReasonCodes.Count -gt 0) {
        $reportBody['reasonCodes'] = $normalizedReasonCodes
    }
    if ($failStreak -gt 0) {
        $reportBody['healthReportFailStreak'] = [int]$failStreak
    }
    # tRPC mutations expect the raw input object as the JSON body (no `json`
    # envelope: the API has no transformer). The earlier `@{ json = ... }`
    # wrapper made hostname/status invisible to the schema and every Windows
    # health report returned 400 (Phase 5.2 D3).
    $payload = $reportBody | ConvertTo-Json -Depth 8

    $healthUrl = "$($config.apiUrl.TrimEnd('/'))/trpc/healthReports.submit"
    $headers = @{ 'Content-Type' = 'application/json' }
    if ($authToken) {
        $headers['Authorization'] = "Bearer $authToken"
    }

    # Delivery success/failure is decided SOLELY by Invoke-RestMethod. Local
    # streak-file persistence is best-effort telemetry and must never flip
    # this result nor escape the function (DELIVERY NON-BLOCKING contract).
    $delivered = $false
    $nextFailStreak = $failStreak + 1
    try {
        Invoke-RestMethod -Uri $healthUrl -Method Post -Headers $headers -Body $payload `
            -TimeoutSec 10 -ErrorAction Stop | Out-Null
        $delivered = $true
    }
    catch {
        Write-OpenPathLog "Health report failed (non-critical, streak=$nextFailStreak): $_" -Level WARN
    }

    try {
        if ($delivered) {
            Set-OpenPathHealthReportFailStreak -Value 0
        }
        else {
            Set-OpenPathHealthReportFailStreak -Value $nextFailStreak
        }
    }
    catch {
        Write-OpenPathLog "Health report fail-streak persistence failed (non-fatal): $_" -Level WARN
    }

    return $delivered
}
