# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseBOMForUnicodeEncodedFile', '')]

#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Unified operational command for OpenPath Windows agent.
.DESCRIPTION
    Provides a Linux-like command entrypoint for common operations:
    status, update, health, doctor, enroll, rotate-token, restart.
#>

param(
    [string]$Command = 'status',
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Arguments
)

$ErrorActionPreference = 'Stop'

function Resolve-OpenPathRoot {
    . (Join-Path $PSScriptRoot 'lib\internal\WindowsRoot.ps1')
    $installedRoot = Resolve-OpenPathWindowsRoot
    if (Test-Path "$installedRoot\lib\Common.psm1") {
        return $installedRoot
    }

    if (Test-Path "$PSScriptRoot\lib\Common.psm1") {
        return $PSScriptRoot
    }

    throw 'OpenPath installation not found (missing lib/Common.psm1)'
}

function Show-OpenPathHelp {
    Write-Host 'OpenPath Windows command'
    Write-Host ''
    Write-Host 'Usage:'
    Write-Host '  .\OpenPath.ps1 [command] [args]'
    Write-Host ''
    Write-Host 'Commands:'
    Write-Host '  status           Show runtime status summary'
    Write-Host '  update           Trigger immediate whitelist update'
    Write-Host '  health           Run watchdog health check now'
    Write-Host '  doctor [target]  Print focused diagnostics (browser, appcontrol)'
    Write-Host '  recover-appcontrol [--archive-stuck]  Resolve or archive stuck AppControl recovery journals'
    Write-Host '  domains [filter] List whitelisted domains (optional filter)'
    Write-Host '  check <domain>   Check whether a domain is allowed'
    Write-Host '  enable           Re-enable enforcement (DNS sinkhole + firewall)'
    Write-Host '  disable          Suspend enforcement until next enable'
    Write-Host '  self-update      Update Windows agent software from server'
    Write-Host '  enroll           Register machine in classroom mode'
    Write-Host '  rotate-token     Rotate tokenized whitelist URL'
    Write-Host '  restart          Restart the DNS engine + trigger update'
    Write-Host '  egress-report [hours]  Blocked student connections under the egress floor (default 24h)'
    Write-Host '  help             Show this help'
    Write-Host ''
    Write-Host 'Examples:'
    Write-Host '  .\OpenPath.ps1 status'
    Write-Host '  .\OpenPath.ps1 update'
    Write-Host '  .\OpenPath.ps1 doctor browser'
    Write-Host '  .\OpenPath.ps1 doctor appcontrol'
    Write-Host '  .\OpenPath.ps1 recover-appcontrol'
    Write-Host '  .\OpenPath.ps1 domains edu'
    Write-Host '  .\OpenPath.ps1 check youtube.com'
    Write-Host '  .\OpenPath.ps1 enable'
    Write-Host '  .\OpenPath.ps1 disable'
    Write-Host '  .\OpenPath.ps1 self-update --check'
    Write-Host '  .\OpenPath.ps1 enroll -Classroom Aula1 -ApiUrl https://api.example.com -RegistrationToken <token>'
    Write-Host '  .\OpenPath.ps1 enroll -ApiUrl https://api.example.com -ClassroomId <id> -EnrollmentToken <token> -Unattended'
    Write-Host '  .\OpenPath.ps1 rotate-token -Secret <shared-secret>'
}

function ConvertTo-OpenPathInvocationSplat {
    param(
        [string[]]$ArgumentTokens = @()
    )

    $namedArguments = @{}
    $positionalArguments = New-Object System.Collections.Generic.List[string]
    $tokenCount = if ($null -eq $ArgumentTokens) { 0 } else { $ArgumentTokens.Count }

    # ValueFromRemainingArguments yields raw strings, so convert them back into
    # named/switch parameters before forwarding to child scripts.
    for ($index = 0; $index -lt $tokenCount; $index++) {
        $token = [string]$ArgumentTokens[$index]

        if ($token.StartsWith('-') -and $token.Length -gt 1) {
            $parameterName = $token.TrimStart('-')
            $nextIndex = $index + 1
            $nextTokenIsValue = $nextIndex -lt $tokenCount -and -not ([string]$ArgumentTokens[$nextIndex]).StartsWith('-')

            if ($nextTokenIsValue) {
                $namedArguments[$parameterName] = [string]$ArgumentTokens[$nextIndex]
                $index = $nextIndex
            }
            else {
                $namedArguments[$parameterName] = $true
            }

            continue
        }

        $positionalArguments.Add($token) | Out-Null
    }

    return [PSCustomObject]@{
        NamedArguments = $namedArguments
        PositionalArguments = $positionalArguments.ToArray()
    }
}

function Invoke-OpenPathScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptPath,

        [string[]]$ScriptArguments = @()
    )

    if (-not (Test-Path $ScriptPath)) {
        throw "Script not found: $ScriptPath"
    }

    $invocationSplat = ConvertTo-OpenPathInvocationSplat -ArgumentTokens $ScriptArguments
    $namedArguments = $invocationSplat.NamedArguments
    $positionalArguments = @($invocationSplat.PositionalArguments)

    & $ScriptPath @namedArguments @positionalArguments
}

function Show-OpenPathStatus {
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $configPath = "$OpenPathRoot\data\config.json"
    $staleStatePath = Get-OpenPathStaleFailsafeStatePath -OpenPathRoot $OpenPathRoot
    $watchdogFailPath = "$OpenPathRoot\data\watchdog-fails.txt"

    $config = $null
    if (Test-Path $configPath) {
        try {
            $config = Get-OpenPathConfig
        }
        catch {
            Write-OpenPathLog "Unable to read config for status command: $_" -Level WARN
        }
    }

    $engine = Get-OpenPathDnsEngineState -OpenPathRoot $OpenPathRoot
    $engineName = if ($engine.ActiveEngine -eq 'openpathd') { 'openpathd' } else { 'Acrylic' }
    $engineService = Get-OpenPathDnsEngineService
    $engineServiceState = if ($engineService) { [string]$engineService.Status } else { 'NotInstalled' }

    $dnsResolving = $false
    $sinkholeWorking = $false
    $firewallActive = $false

    try {
        $dnsResolving = [bool](Test-DNSResolution)
    }
    catch {
        $dnsResolving = $false
    }

    try {
        $sinkholeWorking = [bool](Test-DNSSinkhole -Domain 'this-should-be-blocked-test-12345.com')
    }
    catch {
        $sinkholeWorking = $false
    }

    try {
        $firewallActive = [bool](Test-FirewallActive)
    }
    catch {
        $firewallActive = $false
    }

    $tasks = @()
    try {
        $tasks = @(Get-OpenPathTaskStatus)
    }
    catch {
        $tasks = @()
    }

    $watchdogFails = 0
    if (Test-Path $watchdogFailPath) {
        try {
            $watchdogFails = [int](Get-Content $watchdogFailPath -Raw)
        }
        catch {
            $watchdogFails = 0
        }
    }

    $staleFailsafe = [bool](Read-OpenPathStaleFailsafeState -Path $staleStatePath).Active
    $failureModeState = Read-OpenPathDnsFailureModeState -OpenPathRoot $OpenPathRoot

    $watchdogTaskHealth = $null
    try {
        $watchdogTaskHealth = Get-OpenPathWatchdogTaskHealth -OpenPathRoot $OpenPathRoot
    }
    catch {
        $watchdogTaskHealth = [pscustomobject]@{
            Healthy = $false
            ReasonCodes = @('watchdog_task_not_runnable')
        }
    }

    $appControlPosture = Get-OpenPathAppControlPosture -Config $config -OpenPathRoot $openPathRoot
    $appControlRequired = [bool]$appControlPosture.Required
    $configuredAppControlProfile = [string]$appControlPosture.Intent.Profile
    $appControlActiveProfile = if ($appControlPosture.Intent.ActiveProfileRecorded) {
        [string]$appControlPosture.Intent.ActiveProfile
    }
    else {
        'not-observed'
    }

    $configurationReasonCodes = @()
    if (-not $config) {
        $configurationReasonCodes += 'configuration_unavailable'
    }
    elseif ($config.PSObject.Properties['installState'] -and $config.installState -in @('installing', 'failed')) {
        $configurationReasonCodes += 'installation_incomplete'
    }

    $localWhitelistSections = $null
    try {
        $localWhitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
        if (Get-Command -Name 'Get-OpenPathWhitelistSectionsFromFile' -ErrorAction SilentlyContinue) {
            $localWhitelistSections = Get-OpenPathWhitelistSectionsFromFile -Path $localWhitelistPath
        }
    }
    catch {
        Write-OpenPathLog "Unable to read local whitelist sections for status: $_" -Level WARN
    }

    $portalModeActive = $false
    if (Get-Command -Name 'Test-OpenPathCaptivePortalModeActive' -ErrorAction SilentlyContinue) {
        try { $portalModeActive = [bool](Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore) } catch { $portalModeActive = $false }
    }

    $modeState = Get-OpenPathEndpointModeState `
        -OpenPathRoot $OpenPathRoot `
        -WhitelistSections $localWhitelistSections `
        -PortalModeActive:$portalModeActive `
        -StaleFailsafeStatePath $staleStatePath
    $healthFindings = Get-OpenPathEndpointHealthFindings `
        -PolicyState $modeState `
        -AcrylicServiceRunning:($engineServiceState -eq 'Running') `
        -DnsResolutionHealthy:$dnsResolving `
        -DnsSinkholeHealthy:$sinkholeWorking `
        -FirewallActive:$firewallActive `
        -WatchdogTaskReasonCodes @($watchdogTaskHealth.ReasonCodes) `
        -AppControlHealth $appControlPosture `
        -ConfigurationReasonCodes $configurationReasonCodes
    $overallStatus = (Resolve-OpenPathEndpointHealthStatus `
            -Issues $healthFindings.Issues `
            -ReasonCodes $healthFindings.ReasonCodes `
            -InformationalReasonCodes @(Get-OpenPathAppControlInformationalReasonCodes) `
            -RecoveryEligibleIssues $healthFindings.RecoveryEligibleIssues `
            -ModeReportedStatus $modeState.ReportedStatus `
            -IntegrityTampered $false `
            -PortalModeActive:$portalModeActive `
            -CurrentFailCount $watchdogFails `
            -FailCountMode 'Observe').Status

    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host '  OpenPath Windows Status' -ForegroundColor Cyan
    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host "Overall: $overallStatus"
    Write-Host "DNS engine: $engineName"
    Write-Host "DNS engine service: $engineServiceState"
    if ($engine.Phase -eq 'switching') {
        Write-Host 'DNS engine switch: in progress'
    }
    if ($engine.LastFailure) {
        Write-Host "Last failed engine switch: $($engine.LastFailure.reason) at $($engine.LastFailure.at)"
    }
    Write-Host "DNS resolving: $dnsResolving"
    Write-Host "Sinkhole active: $sinkholeWorking"
    Write-Host "Firewall active: $firewallActive"
    Write-Host "Watchdog task healthy: $($watchdogTaskHealth.Healthy)"
    Write-Host "AppControl health required: $appControlRequired"
    Write-Host "AppControl profile: $configuredAppControlProfile"
    Write-Host "Active AppControl profile: $appControlActiveProfile"
    Write-Host "AppControl healthy: $($appControlPosture.Healthy)"
    if ($appControlPosture.Observation -and $appControlPosture.Observation.PSObject.Properties['WindowsRuntimeValid']) {
        Write-Host "Windows runtime valid: $($appControlPosture.Observation.WindowsRuntimeValid)"
    }
    if ($appControlPosture.Observation -and $appControlPosture.Observation.PSObject.Properties['TransactionState']) {
        Write-Host "AppControl transaction state: $($appControlPosture.Observation.TransactionState)"
    }
    if (@($watchdogTaskHealth.ReasonCodes).Count -gt 0) {
        Write-Host "Watchdog reason codes: $(@($watchdogTaskHealth.ReasonCodes) -join ', ')"
    }
    if (@($appControlPosture.ReasonCodes).Count -gt 0) {
        Write-Host "AppControl reason codes: $(@($appControlPosture.ReasonCodes) -join ', ')"
    }
    if ($configurationReasonCodes.Count -gt 0) {
        Write-Host "Configuration reason codes: $($configurationReasonCodes -join ', ')"
    }
    Write-Host "Stale failsafe: $staleFailsafe"
    if ($failureModeState) {
        Write-Host "DNS failure mode: $($failureModeState.mode)"
        Write-Host "DNS failure reason: $($failureModeState.reason)"
        Write-Host "DNS failure since: $($failureModeState.enteredAt)"
    }
    else {
        Write-Host 'DNS failure mode: inactive'
    }
    Write-Host "Watchdog fail count: $watchdogFails"

    if ($config) {
        Write-Host "Agent version: $($config.version)"
        if ($config.PSObject.Properties['lastAgentUpdateAt'] -and $config.lastAgentUpdateAt) {
            Write-Host "Last agent update: $($config.lastAgentUpdateAt)"
        }
        Write-Host "Classroom: $($config.classroom)"
        Write-Host "API URL: $($config.apiUrl)"
        $redactedWhitelistUrl = ConvertTo-OpenPathRedactedValue -Value $config.whitelistUrl
        Write-Host "Whitelist URL: $redactedWhitelistUrl"
    }

    if ($tasks.Count -gt 0) {
        Write-Host ''
        Write-Host 'Scheduled tasks:'
        foreach ($task in $tasks | Sort-Object Name) {
            Write-Host "  - $($task.Name): $($task.State) (last result: $($task.LastResult))"
        }
    }
}

try {
    $openPathRoot = Resolve-OpenPathRoot

    # Repair a tree left mid-update before any module is imported.
    try { & (Join-Path $openPathRoot 'scripts\Recover-OpenPathAgentUpdate.ps1') -OpenPathRoot $openPathRoot } catch { }

    Import-Module (Join-Path $openPathRoot 'lib\ScriptBootstrap.psm1') -Force
    Initialize-OpenPathScriptSession `
        -OpenPathRoot $openPathRoot `
        -Profile 'Cli' `
        -RequiredCommands @(
            'Get-OpenPathConfig',
            'Get-OpenPathMachineTokenFromWhitelistUrl',
            'Invoke-OpenPathAgentSelfUpdate',
            'Test-FirewallActive',
            'Get-OpenPathNonAdminAppControlHealth',
            'Test-OpenPathCaptivePortalModeActive'
        ) `
        -ScriptName 'OpenPath.ps1' | Out-Null

    . "$openPathRoot\lib\internal\Common.Redaction.ps1"
    . "$openPathRoot\lib\internal\Watchdog.Runtime.ps1"

    $scriptsPath = "$openPathRoot\scripts"
    $commandName = $Command.ToLowerInvariant()

    # Dot-source the whitelist parser helper used by 'domains' and 'check'.
    . "$openPathRoot\lib\internal\Common.Whitelist.ps1"

    switch ($commandName) {
        'status' {
            Show-OpenPathStatus -OpenPathRoot $openPathRoot
        }
        'update' {
            # Operator-initiated update clears the egress-floor invariant latch: the
            # operator has seen the reported reason and asked for a fresh apply.
            if (Get-Command -Name 'Clear-OpenPathEgressFloorInvariantLatch' -ErrorAction SilentlyContinue) {
                Clear-OpenPathEgressFloorInvariantLatch -OpenPathRoot $openPathRoot
            }
            Invoke-OpenPathScript -ScriptPath "$scriptsPath\Update-OpenPath.ps1" -ScriptArguments $Arguments
        }
        'health' {
            Invoke-OpenPathScript -ScriptPath "$scriptsPath\Test-DNSHealth.ps1" -ScriptArguments $Arguments
        }
        'doctor' {
            $doctorTarget = if ($Arguments.Count -gt 0) { [string]$Arguments[0] } else { '' }

            switch ($doctorTarget.ToLowerInvariant()) {
                'browser' {
                    Write-Host (Get-OpenPathBrowserDoctorReport)
                }
                'appcontrol' {
                    Write-Host (Get-OpenPathAppControlDoctorReport -OpenPathRoot $openPathRoot)
                }
                default {
                    throw "Unknown doctor target: $doctorTarget. Supported targets: browser, appcontrol"
                }
            }
        }
        'recover-appcontrol' {
            $archiveStuck = ($Arguments -contains '--archive-stuck') -or ($Arguments -contains '-ArchiveStuck')
            $null = Invoke-OpenPathAppControlRecovery -OpenPathRoot $openPathRoot
            $remaining = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $openPathRoot)
            if ($remaining.Count -eq 0) {
                Write-Host 'AppControl recovery complete: no pending recovery journals.' -ForegroundColor Green
            }
            elseif (-not $archiveStuck) {
                Write-Host 'AppControl recovery is still required for pending journals:' -ForegroundColor Yellow
                foreach ($item in $remaining) {
                    $transactionId = [string]$item.TransactionId
                    if ($transactionId -notmatch '^[A-Za-z0-9._-]+$' -or $transactionId -in @('.', '..')) { $transactionId = 'invalid-id' }
                    $stateText = [string]$item.State
                    if ($stateText -notmatch '^[a-z-]+$') { $stateText = 'unknown' }
                    $reasonCodes = @()
                    if ($item.PSObject.Properties['ReasonCodes']) {
                        $reasonCodes = @($item.ReasonCodes | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
                    }
                    Write-Host "  transaction=$transactionId state=$stateText reasonCodes=$($reasonCodes -join ',')"
                }
                Write-Host 'Inspect .\OpenPath.ps1 doctor appcontrol and verify live AppLocker policy before archiving.'
                Write-Host 'Re-run .\OpenPath.ps1 recover-appcontrol --archive-stuck only after verifying live AppLocker policy.'
                exit 1
            }
            else {
                $reset = Reset-OpenPathAppControlPendingRecovery -OpenPathRoot $openPathRoot -Confirm:$false
                if (-not $reset.Cleared) {
                    Write-Host "AppControl recovery archive failed: code=$([string]$reset.FailureCode) remaining=$([int]$reset.RemainingPendingCount)" -ForegroundColor Red
                    if (@($reset.RefusedTransactionIds).Count -gt 0) {
                        Write-Host "Refused transaction ids: $(@($reset.RefusedTransactionIds) -join ', ')"
                    }
                    exit 1
                }
                Write-Host "Archived transaction ids: $(@($reset.ArchivedTransactionIds) -join ', ')"
                Write-Host "Archive path: $([string]$reset.ArchivePath)"
                Write-Host 'Run .\OpenPath.ps1 health and .\OpenPath.ps1 doctor appcontrol to verify live AppLocker policy.'
            }
        }
        'egress-report' {
            $hours = 24
            if ($Arguments.Count -gt 0) { [void][int]::TryParse(([string]$Arguments[0]).TrimStart('-'), [ref]$hours) }
            if ($hours -le 0) { $hours = 24 }
            $connections = @(Get-OpenPathEgressFloorBlockedConnections -Since (Get-Date).AddHours(-$hours))
            foreach ($line in @(Format-OpenPathEgressFloorReport -Connections $connections)) { Write-Host $line }
        }
        'self-update' {
            $checkOnly = $Arguments -contains '--check' -or $Arguments -contains '-check'
            $silent = $Arguments -contains '--silent' -or $Arguments -contains '-silent'
            $canaryOnly = $Arguments -contains '--canary-only' -or $Arguments -contains '-canary-only'
            $result = Invoke-OpenPathAgentSelfUpdate -CheckOnly:$checkOnly -Silent:$silent -CanaryOnly:$canaryOnly
            if (-not $result.Success) {
                throw $result.Message
            }
        }
        'enroll' {
            Invoke-OpenPathScript -ScriptPath "$scriptsPath\Enroll-Machine.ps1" -ScriptArguments $Arguments
        }
        'rotate-token' {
            Invoke-OpenPathScript -ScriptPath "$openPathRoot\Rotate-Token.ps1" -ScriptArguments $Arguments
        }
        'restart' {
            if (-not (Restart-OpenPathDnsEngine)) {
                Write-Host 'WARNING: Could not restart the DNS engine' -ForegroundColor Yellow
            }
            Start-OpenPathTask -TaskType SSE | Out-Null
            Invoke-OpenPathScript -ScriptPath "$scriptsPath\Update-OpenPath.ps1"
        }
        'domains' {
            $domainFilter = if ($Arguments.Count -gt 0) { [string]$Arguments[0] } else { '' }
            $whitelistPath = "$openPathRoot\data\whitelist.txt"

            if (-not (Test-Path $whitelistPath)) {
                Write-Host 'Whitelist not found' -ForegroundColor Red
                exit 1
            }

            $sections = Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath
            $domains = @($sections.Whitelist | Where-Object { $_ })

            if ($domainFilter) {
                $domains = @($domains | Where-Object { $_ -like "*$domainFilter*" })
            }

            $domains | Sort-Object | ForEach-Object { Write-Host $_ }
        }
        'check' {
            $checkDomain = if ($Arguments.Count -gt 0) { [string]$Arguments[0] } else { '' }

            if (-not $checkDomain) {
                Write-Host 'Usage: .\OpenPath.ps1 check <domain>' -ForegroundColor Red
                exit 1
            }

            # Normalize: strip scheme, query, fragment, path — keep host only
            $normalizedDomain = $checkDomain -replace '^https?://', ''
            $normalizedDomain = $normalizedDomain -replace '[?#].*$', ''
            $normalizedDomain = $normalizedDomain -replace '/.*$', ''
            $normalizedDomain = $normalizedDomain.Trim('.').ToLowerInvariant()

            Write-Host "Checking: $checkDomain" -ForegroundColor Cyan
            Write-Host ''

            $whitelistPath = "$openPathRoot\data\whitelist.txt"
            $inWhitelist = $false
            $blockedSubdomain = $false

            if (Test-Path $whitelistPath) {
                $sections = Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath
                $inWhitelist = @($sections.Whitelist | Where-Object { $_.ToLowerInvariant() -eq $normalizedDomain }).Count -gt 0
                $blockedSubdomain = @($sections.BlockedSubdomains | Where-Object { $_.ToLowerInvariant() -eq $normalizedDomain }).Count -gt 0
            }

            if ($inWhitelist) {
                Write-Host '  In whitelist: YES' -ForegroundColor Green
            }
            else {
                Write-Host '  In whitelist: NO' -ForegroundColor Yellow
            }

            if ($blockedSubdomain) {
                Write-Host '  Blocked by subdomain: YES' -ForegroundColor Green
            }
            else {
                Write-Host '  Blocked by subdomain: NO' -ForegroundColor Yellow
            }

            Write-Host -NoNewline '  Resolves: '
            $sinkholeBlocked = $false
            try {
                $sinkholeBlocked = [bool](Test-DNSSinkhole -Domain $normalizedDomain)
            }
            catch {
                $sinkholeBlocked = $false
            }

            if (-not $sinkholeBlocked) {
                $dnsResult = $false
                try {
                    $dnsResult = [bool](Test-DNSResolution -Domain $normalizedDomain -MaxAttempts 1)
                }
                catch {
                    $dnsResult = $false
                }

                if ($dnsResult) {
                    Write-Host 'YES' -ForegroundColor Green
                }
                else {
                    Write-Host 'NO' -ForegroundColor Red
                }
            }
            else {
                Write-Host 'NO (sinkholed)' -ForegroundColor Red
            }

            Write-Host ''
        }
        'enable' {
            Write-Host 'Enabling OpenPath enforcement...' -ForegroundColor Cyan

            # Operator-initiated enable clears the egress-floor invariant latch: the
            # operator has seen the reported reason and asked for a fresh apply.
            if (Get-Command -Name 'Clear-OpenPathEgressFloorInvariantLatch' -ErrorAction SilentlyContinue) {
                Clear-OpenPathEgressFloorInvariantLatch -OpenPathRoot $openPathRoot
            }

            $enabledFirewall = Enable-OpenPathFirewall
            if (-not $enabledFirewall) {
                Write-Host 'WARNING: Could not re-enable firewall rules' -ForegroundColor Yellow
            }

            if (-not (Start-OpenPathDnsEngine)) {
                Write-Host 'WARNING: Could not start the DNS engine' -ForegroundColor Yellow
            }

            Invoke-OpenPathScript -ScriptPath "$scriptsPath\Update-OpenPath.ps1"

            # disable tears the egress floor down and the update apply path does not
            # rebuild it; reconcile it now rather than on the next watchdog cycle.
            if (Get-Command -Name 'Invoke-OpenPathWatchdogEgressFloorCheck' -ErrorAction SilentlyContinue) {
                Invoke-OpenPathWatchdogEgressFloorCheck -Config (Get-OpenPathConfig) -OpenPathRoot $openPathRoot | Out-Null
            }

            Write-Host 'OpenPath enforcement enabled' -ForegroundColor Green
        }
        'disable' {
            Write-Host 'Suspending OpenPath enforcement...' -ForegroundColor Yellow

            $disabledFirewall = Disable-OpenPathFirewall
            if (-not $disabledFirewall) {
                Write-Host 'WARNING: Could not disable firewall rules' -ForegroundColor Yellow
            }

            # The adapters go back first: an engine is not stopped while one still points at it.
            Restore-OriginalDNS | Out-Null
            $adapterStillLocal = $true
            try { $adapterStillLocal = Test-OpenPathDnsLoopbackResolverPresent }
            catch { Write-Host "WARNING: The network adapters could not be read, so 127.0.0.1 counts as still in use: $_" -ForegroundColor Yellow }
            if ($adapterStillLocal) {
                Write-Host 'WARNING: An adapter still points at 127.0.0.1; the DNS engine was left running' -ForegroundColor Yellow
            }
            elseif (-not (Stop-OpenPathDnsEngine)) {
                Write-Host 'WARNING: Could not stop the DNS engine' -ForegroundColor Yellow
            }

            Write-Host 'OpenPath enforcement suspended' -ForegroundColor Green
        }
        'help' {
            Show-OpenPathHelp
        }
        default {
            Write-Host "Unknown command: $Command" -ForegroundColor Red
            Show-OpenPathHelp
            exit 1
        }
    }
}
catch {
    Write-Host "ERROR: $_" -ForegroundColor Red
    exit 1
}
