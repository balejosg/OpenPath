function Invoke-NativeHostCheckAction {
    # validates each domain in the message, checks whitelist membership, resolves allowed domains, and evaluates captive-portal recovery eligibility; returns a per-domain results array.
    param(
        [Parameter(Mandatory = $true)]
        [object]$Message,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Sections,

        [AllowNull()]
        [PSCustomObject]$State = $null
    )

    $validDomains = Get-NativeHostValidDomains -Domains @($Message.domains)

    Invoke-NativeHostAuthenticatedCaptivePortalRestoreIfNeeded

    $results = foreach ($domain in $validDomains) {
        $decision = Get-NativeHostPolicyDecision -Domain $domain -Sections $Sections -State $State
        $inWhitelist = $decision.InWhitelist -eq $true
        $portalRecoverySignal = Get-NativeHostPortalRecoverySignal -Domain $domain -Message $Message
        $resolvedIp = if ($inWhitelist -and $decision.Reason -ne 'loopback' -and -not (Test-NativeHostLoopbackHost -Hostname $domain)) { Resolve-DomainIp -Domain $domain } else { $null }
        @{
            domain = $domain
            in_whitelist = $inWhitelist
            resolved_ip = $resolvedIp
            policy_active = $decision.Active
            policy_decision = $decision.Decision
            policy_reason = $decision.Reason
            policy_version = $decision.Version
            portal_recovery_eligible = ($decision.Decision -eq 'blocked' -and $portalRecoverySignal -ne 'none')
            portal_recovery_signal = $portalRecoverySignal
        }
    }

    return @{
        success = -not (@($results | Where-Object { $_.policy_decision -eq 'unknown' }).Count -gt 0)
        action = 'check'
        results = @($results)
    }
}

function Invoke-NativeHostNavigationPolicyAction {
    # get-navigation-policy: says per domain whether it is allowed only because it was learned as a dependency of another page; reads local state only (no DNS, network, portal recovery or writes).
    param(
        [Parameter(Mandatory = $true)]
        [object]$Message,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Sections,

        [AllowNull()]
        [PSCustomObject]$State = $null
    )

    Initialize-NativeHostCaptivePortalSupportFiles -Only 'CaptivePortal.StateFiles.ps1'

    $suspended = (Test-NativeHostNavigationGuardDisabled -State $State) -or
        (Test-NativeHostPortalInProgress) -or
        (Test-NativeHostDnsFailureModeOpen)
    $portalDomains = @(Get-NativeHostDeclaredPortalDomains -State $State)

    # `check` answers from the native-state list; the guard asks the same decision
    # about the learned list, so every higher-precedence rule still wins.
    $learnedState = if ($State) { $State.PSObject.Copy() } else { [PSCustomObject]@{} }
    $learnedState | Add-Member -NotePropertyName runtimeDependencyDomains -NotePropertyValue @(Get-NativeHostLearnedDependencyDomains -State $State) -Force

    $results = foreach ($domain in @(Get-NativeHostValidDomains -Domains @($Message.domains))) {
        $decision = Get-NativeHostPolicyDecision -Domain $domain -Sections $Sections -State $learnedState
        $address = $null
        $isDeclaredPortal = @($portalDomains | Where-Object {
                $domain -eq $_ -or $domain.EndsWith(".$_", [System.StringComparison]::Ordinal)
            }).Count -gt 0
        @{
            domain = $domain
            embedded_only = [bool](-not $suspended -and
                $decision.Reason -eq 'runtime-dependency-exact' -and
                -not $isDeclaredPortal -and
                -not [System.Net.IPAddress]::TryParse($domain, [ref]$address))
            policy_version = [string]$decision.Version
        }
    }

    return @{
        success = $true
        action = 'get-navigation-policy'
        results = @($results)
    }
}

function Invoke-NativeHostMessageAction {
    # dispatches $Action to the appropriate handler and returns a response hashtable; handles ping, config retrieval, domain checks, whitelist updates, runtime-dependency actions, and captive-portal recovery.
    param(
        [Parameter(Mandatory = $true)]
        [object]$Message,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$State,

        [Parameter(Mandatory = $true)]
        [object]$Sections,

        [Parameter(Mandatory = $true)]
        [string]$Action
    )

    switch ($Action) {
        'ping' {
            return @{
                success = $true
                action = 'ping'
                message = 'pong'
                version = if ($State.PSObject.Properties['version']) { [string]$State.version } else { '' }
                protocolVersion = Get-NativeHostProtocolVersion
                capabilities = @(Get-NativeHostCapabilities)
            }
        }

        'get-hostname' {
            return @{
                success = $true
                action = 'get-hostname'
                hostname = (Get-NativeHostMachineName -State $State)
            }
        }

        'get-local-hosts' {
            return (Get-NativeHostLocalHosts -State $State)
        }

        'get-machine-token' {
            $token = Get-NativeHostMachineToken -State $State
            if (-not $token) {
                return @{
                    success = $false
                    action = 'get-machine-token'
                    error = 'Machine token not available'
                }
            }

            return @{
                success = $true
                action = 'get-machine-token'
                token = $token
            }
        }

        'get-config' {
            Initialize-NativeHostRequestSetupSupport
            $requestSetupState = Get-OpenPathRequestSetupState -Config $State
            $apiUrl = [string]$requestSetupState.RequestApiUrl

            if (-not $apiUrl) {
                return @{
                    success = $false
                    action = 'get-config'
                    error = 'API URL is not configured'
                }
            }

            return @{
                success = $true
                action = 'get-config'
                apiUrl = $apiUrl
                requestApiUrl = $apiUrl
                fallbackApiUrls = @()
                hostname = (Get-NativeHostMachineName -State $State)
                machineToken = [string]$requestSetupState.MachineToken
                whitelistUrl = [string]$requestSetupState.WhitelistUrl
            }
        }

        'get-blocked-paths' {
            return (Get-NativeHostBlockedPathResponse -Sections $sections)
        }

        'get-allowed-paths' {
            return (Get-NativeHostAllowedPathResponse -Sections $sections)
        }

        'get-blocked-subdomains' {
            return (Get-NativeHostBlockedSubdomainResponse -Sections $sections)
        }

        'check' {
            return (Invoke-NativeHostCheckAction -Message $Message -Sections $sections -State $State)
        }

        'get-navigation-policy' {
            return (Invoke-NativeHostNavigationPolicyAction -Message $Message -Sections $sections -State $State)
        }

        'get-policy-version' {
            $known = $sections.PSObject.Properties['PolicyKnown'] -and $sections.PolicyKnown -eq $true
            $version = if ($sections.PSObject.Properties['PolicyVersion']) { [string]$sections.PolicyVersion } else { '' }
            if (-not $known -or -not $version) {
                return @{ success = $false; action = 'get-policy-version'; error = 'policy-unavailable' }
            }
            return @{ success = $true; action = 'get-policy-version'; version = $version }
        }

        'get-local-content-policy' {
            return (Invoke-NativeHostLocalContentPolicyAction -Sections $sections)
        }

        'get-signed-policy' {
            return (Invoke-NativeHostSignedPolicyAction)
        }

        'update-whitelist' {
            $domains = Get-NativeHostValidDomains -Domains @($Message.domains)
            return (Invoke-UpdateTask -Domains $domains)
        }

        $script:OpenPathRuntimeDependencyActionAllowLocal {
            return (Invoke-NativeHostLocalRuntimeDependencyAction -Message $Message -State $State -Sections $sections)
        }

        $script:OpenPathRuntimeDependencyActionAllowLocalBatch {
            return (Invoke-NativeHostLocalRuntimeDependencyBatchAction -Message $Message -State $State -Sections $sections)
        }

        $script:OpenPathRuntimeDependencyActionCheckLocal {
            return (Invoke-NativeHostLocalRuntimeDependencyCheckAction -Message $Message)
        }

        'recover-captive-portal-navigation' {
            return (Invoke-NativeHostCaptivePortalRecoveryAction -Message $Message)
        }

        'report-extension-diagnostics' {
            return (Invoke-NativeHostReportExtensionDiagnostics -Message $Message)
        }

        'record-browser-activity' {
            return (Invoke-NativeHostRecordBrowserActivity)
        }

        default {
            return @{
                success = $false
                error = "Unknown action: $action"
            }
        }
    }
}

function Handle-Message {
    # reads native state and whitelist sections, dispatches the message to the action handler, logs the outcome with elapsed time, and returns the response.
    param(
        [AllowNull()]
        [object]$Message
    )

    if (-not ($Message -is [System.Collections.IDictionary]) -and -not $Message.PSObject) {
        return @{ success = $false; error = 'Invalid message format' }
    }

    $state = Read-NativeState
    $sections = Get-WhitelistSections
    $action = [string]$Message.action
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = $null

    try {
        $result = Invoke-NativeHostMessageAction -Message $Message -State $state -Sections $sections -Action $action
    }
    catch {
        $result = @{
            success = $false
            action = $action
            error = [string]$_
        }
    }
    finally {
        $stopwatch.Stop()
    }

    if ($action -ne 'update-whitelist') {
        $logMessage = ''
        if ($result -is [System.Collections.IDictionary] -and $result.ContainsKey('message')) {
            $logMessage = [string]$result.message
        }
        $logError = ''
        if ($result -is [System.Collections.IDictionary] -and $result.ContainsKey('error')) {
            $logError = [string]$result.error
        }
        $domains = @()
        if ($action -eq 'check') {
            $domains = @(Get-NativeHostValidDomains -Domains @($Message.domains))
        }
        elseif ($result -is [System.Collections.IDictionary] -and $result.ContainsKey('dependencyHost')) {
            $domains = @(Get-NativeHostValidDomains -Domains @($result.dependencyHost))
        }
        elseif ($result -is [System.Collections.IDictionary] -and $result.ContainsKey('results')) {
            $domains = @(Get-NativeHostValidDomains -Domains @($result.results | ForEach-Object { $_.dependencyHost }))
        }

        $extraFields = @{}
        if ($result -is [System.Collections.IDictionary]) {
            foreach ($key in @(
                    'queueWriteMs',
                    'updateTriggerMs',
                    'updateWaitMs',
                    'updateElapsedMs',
                    'runtimeDependencyFastPath',
                    'runtimeDependencyFallback',
                    'updateTaskName'
                )) {
                if ($result.ContainsKey($key)) {
                    $extraFields[$key] = $result[$key]
                }
            }
        }

        if (Test-NativeHostChattyAction -Action $action) {
            # Poll-style actions (checks, policy reads) are served continuously
            # over the persistent port: one line per message would flood the
            # per-user log, so only state transitions and aggregates are logged.
            Write-NativeHostChattyActionLog -Action $action
        }
        else {
            Write-NativeHostActionLog -Action $action `
                -Domains $domains `
                -Success ($result.success -eq $true) `
                -Message $logMessage `
                -ErrorMessage $logError `
                -ElapsedMs $stopwatch.ElapsedMilliseconds `
                -ExtraFields $extraFields
        }
    }

    # Echo the optional correlation id from the request so the extension can
    # relate responses per port/connection (persistent transport in Phase 2C).
    if ($result -is [System.Collections.IDictionary]) {
        $messageId = $null
        if ($Message -is [System.Collections.IDictionary]) {
            if ($Message.Contains('id')) { $messageId = $Message['id'] }
        }
        elseif ($Message.PSObject.Properties['id']) {
            $messageId = $Message.id
        }
        if ($null -ne $messageId -and -not [string]::IsNullOrWhiteSpace([string]$messageId)) {
            $result['id'] = $messageId
        }
    }

    return $result
}
