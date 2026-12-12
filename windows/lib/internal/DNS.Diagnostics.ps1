function Invoke-OpenPathDnsResolveName {
    # performs a DNS lookup of $Domain against $Server using dns-only mode; enables the quick-timeout flag when the parameter exists on the cmdlet and $QuickTimeout is set.
    param(
        [Parameter(Mandatory = $true)][string]$Domain,
        [string]$Server = "127.0.0.1",
        [switch]$QuickTimeout
    )

    $resolveParams = @{
        Name = $Domain
        Server = $Server
        DnsOnly = $true
        ErrorAction = 'Stop'
    }
    $resolveCommand = Get-Command -Name Resolve-DnsName -ErrorAction SilentlyContinue
    if ($QuickTimeout -and $resolveCommand -and $resolveCommand.Parameters.ContainsKey('QuickTimeout')) {
        $resolveParams['QuickTimeout'] = $true
    }

    return (Resolve-DnsName @resolveParams)
}

function Invoke-OpenPathDnsResolveNameWithTimeout {
    # runs a DNS lookup that gives up after $AttemptTimeoutSeconds seconds; zero means a direct lookup without that limit.
    param(
        [Parameter(Mandatory = $true)][string]$Domain,
        [string]$Server = "127.0.0.1",
        [int]$AttemptTimeoutSeconds = 0
    )

    if ($AttemptTimeoutSeconds -le 0) {
        return (Invoke-OpenPathDnsResolveName -Domain $Domain -Server $Server)
    }

    # The lookup gets its own runspace, and the clock starts once that is ready.
    # A background job would start a new powershell.exe, and on a busy PC that
    # alone used up the timeout: the query was never sent, DNS looked broken and
    # the sinkhole check passed without having checked anything.
    $shell = [powershell]::Create([System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2())
    $finished = $true
    try {
        $supportsQuickTimeout = $shell.AddScript('
            Import-Module DnsClient -ErrorAction Stop
            (Get-Command -Name Resolve-DnsName -ErrorAction Stop).Parameters.ContainsKey("QuickTimeout")
        ').Invoke()[0]
        $shell.Commands.Clear()

        $null = $shell.AddCommand('Resolve-DnsName').
            AddParameter('Name', $Domain).
            AddParameter('Server', $Server).
            AddParameter('DnsOnly', $true).
            AddParameter('ErrorAction', 'Stop')
        if ($supportsQuickTimeout) {
            $null = $shell.AddParameter('QuickTimeout', $true)
        }

        $lookup = $shell.BeginInvoke()
        $finished = $lookup.AsyncWaitHandle.WaitOne($AttemptTimeoutSeconds * 1000)
        if (-not $finished) {
            throw "DNS resolution attempt timed out after $AttemptTimeoutSeconds seconds for $Domain via $Server"
        }

        return $shell.EndInvoke($lookup)
    }
    finally {
        if ($finished) {
            $shell.Dispose()
        }
        else {
            # Dispose would wait for the lookup; ask it to stop and move on.
            $null = $shell.BeginStop($null, $null)
        }
    }
}

function Resolve-OpenPathDnsWithRetry {
    # retries DNS resolution up to $MaxAttempts times with $DelayMilliseconds between attempts; returns $null and logs a warning when all attempts fail.
    param(
        [Parameter(Mandatory = $true)][string]$Domain,
        [string]$Server = "127.0.0.1",
        [int]$MaxAttempts = 12,
        [int]$DelayMilliseconds = 1000,
        [int]$AttemptTimeoutSeconds = 0
    )

    $lastError = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $result = Invoke-OpenPathDnsResolveNameWithTimeout -Domain $Domain -Server $Server -AttemptTimeoutSeconds $AttemptTimeoutSeconds
            if ($result) { return $result }
        }
        catch { $lastError = $_ }
        if ($attempt -lt $MaxAttempts) { Start-Sleep -Milliseconds $DelayMilliseconds }
    }

    if ($lastError) {
        Write-OpenPathLog "DNS resolution failed for $Domain via $Server after $MaxAttempts attempts: $lastError" -Level WARN
    }
    return $null
}

function Test-DNSResolution {
    # returns $true when at least one DNS probe domain resolves successfully; uses the first configured probe domain when $Domain is empty.
    param(
        [string]$Domain = "",
        [int]$MaxAttempts = 12,
        [int]$DelayMilliseconds = 1000,
        [int]$AttemptTimeoutSeconds = 0
    )

    $probeDomain = ([string]$Domain).Trim()
    if (-not $probeDomain) {
        $probeDomain = @((Get-OpenPathDnsProbeDomains) | Select-Object -First 1)[0]
    }
    if (-not $probeDomain) {
        Write-OpenPathLog "DNS resolution probe skipped because no allowed probe domains are available" -Level WARN
        return $false
    }

    $result = Resolve-OpenPathDnsWithRetry -Domain $probeDomain -MaxAttempts $MaxAttempts -DelayMilliseconds $DelayMilliseconds -AttemptTimeoutSeconds $AttemptTimeoutSeconds
    return ($null -ne $result)
}

function Test-DNSSinkhole {
    # returns $true when resolving $Domain via the local DNS proxy fails or returns no result, confirming the sinkhole is active.
    param(
        [string]$Domain = "should-not-exist-test.com",
        [int]$AttemptTimeoutSeconds = 0
    )

    try {
        $result = Invoke-OpenPathDnsResolveNameWithTimeout -Domain $Domain -Server 127.0.0.1 -AttemptTimeoutSeconds $AttemptTimeoutSeconds
        return ($null -eq $result)
    }
    catch {
        return $true
    }
}
