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

# PSScriptAnalyzer suppressions:
# - Write-Host is intentional for interactive uninstaller
# - BOM not required for UTF-8 (files are already UTF-8 without BOM)
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseBOMForUnicodeEncodedFile', '')]

#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Uninstalls the OpenPath DNS system for Windows
.DESCRIPTION
    Removes firewall rules, scheduled tasks, browser policies, 
    and restores original DNS settings.
.PARAMETER KeepAcrylic
    Keep Acrylic DNS Proxy installed
.PARAMETER KeepLogs
    Keep log files
.PARAMETER Decommission
    Non-interactive mode for the remote decommission runner. The agent is only
    retired once the PC's network works without OpenPath: its tasks are frozen
    (disabled, not deleted), the firewall rules are removed, every adapter goes
    back to the DNS of its DHCP lease and Acrylic is stopped; then the network's
    own DNS must answer for the API host and the Windows connectivity-check host
    within 60 s (any answer counts, captive-portal addresses included). If it
    does not, the agent's own functions put the protection back (Acrylic, local
    DNS 127.0.0.1, firewall), the tasks are re-enabled and the exit code is 3.
    If that restore fails too, the open network state is forced again and the
    exit code is 1. Otherwise the exit code is 0 when everything was removed, 1
    on a critical failure (DNS restore, firewall teardown or AppLocker removal
    failed; the install root is kept so a retry still has the complete
    installation) and 2 when only non-critical leftovers remain. Without this
    switch the same order applies but nothing is checked or rolled back, and a
    leftover exits 1.
#>

param(
    [switch]$KeepAcrylic,
    [switch]$KeepLogs,
    [switch]$Decommission
)

$ErrorActionPreference = "Stop"
if ($Decommission) {
    # Never block on a confirmation prompt: the runner has no console.
    $ConfirmPreference = 'None'
}
. (Join-Path $PSScriptRoot 'lib\internal\WindowsRoot.ps1')
# Shared reversion leaves: dependency-free, work with no OpenPath module loaded.
. (Join-Path $PSScriptRoot 'lib\internal\DNS.AdapterSnapshot.ps1')
. (Join-Path $PSScriptRoot 'lib\internal\Firewall.Teardown.ps1')
. (Join-Path $PSScriptRoot 'lib\internal\Cleanup.ProcessesAndTasks.ps1')
. (Join-Path $PSScriptRoot 'lib\internal\Cleanup.AppControl.ps1')
. (Join-Path $PSScriptRoot 'lib\internal\Cleanup.Artifacts.ps1')
. (Join-Path $PSScriptRoot 'lib\internal\EndpointLocks.ps1')
$OpenPathRoot = Resolve-OpenPathWindowsRoot
$script:OpenPathBrowserPolicyIssues = 0
# Failures after which the install root must be kept: a retry then still has the
# complete installation (modules, DNS snapshot, firewall state) to work from.
$script:OpenPathUninstallCriticalFailures = [System.Collections.Generic.List[string]]::new()
# Network check before the agent is retired (decommission only).
$script:OpenPathNetworkCheckTimeoutSeconds = 60
$script:OpenPathNetworkCheckIntervalSeconds = 5
# The host Windows' own connectivity check (NCSI) probes: answered by any working network DNS.
$script:OpenPathNetworkCheckConnectivityHost = 'www.msftconnecttest.com'
$script:OpenPathUninstallRolledBackExitCode = 3

function Add-OpenPathUninstallCriticalFailure {
    param([Parameter(Mandatory = $true)][string]$Message)

    $script:OpenPathUninstallCriticalFailures.Add($Message)
}

function Resolve-OpenPathUninstallModulePath {
    # Modules come from the directory this script runs from first (the
    # decommission runner copy, or the install root itself), then from the install
    # root. Returns $null when neither has the module.
    param([Parameter(Mandatory = $true)][string]$ModuleFileName)

    foreach ($libRoot in @((Join-Path $PSScriptRoot 'lib'), (Join-Path $OpenPathRoot 'lib'))) {
        $candidate = Join-Path $libRoot $ModuleFileName
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    return $null
}

function Convert-ToRegistryProviderPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegistryPath
    )

    if ($RegistryPath -match '^HKLM\\') {
        return "Registry::HKEY_LOCAL_MACHINE\\$($RegistryPath.Substring(5))"
    }
    if ($RegistryPath -match '^HKLM:\\') {
        return (ConvertTo-OpenPathCleanupRegistryProviderPath -RegistryPath $RegistryPath)
    }

    throw "Unsupported registry hive path: $RegistryPath"
}

function Remove-RegistryKeyIfPresent {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegistryPath
    )

    $providerPath = Convert-ToRegistryProviderPath -RegistryPath $RegistryPath
    if (Test-Path $providerPath) {
        Remove-Item -Path $providerPath -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Stop-OpenPathScheduledTask {
    $null = Remove-OpenPathAgentScheduledTasks -OnUnregisterError Continue
}

function Get-OpenPathUninstallAgentTask {
    # The agent's scheduled tasks (OpenPath-*, in any folder). \OpenPathDecommission and
    # \OpenPathDecommissionCleanup never match.
    return @(Get-ScheduledTask -TaskName 'OpenPath-*' -ErrorAction SilentlyContinue |
            Where-Object { $null -ne $_ -and ([string]$_.TaskName) -like 'OpenPath-*' })
}

function Suspend-OpenPathUninstallAgentTask {
    # Step 1: freezes the agent without deleting it. Every task is disabled first, so no
    # trigger can start the watchdog or an update cycle while the network is being changed
    # (the watchdog re-arming the local DNS is a known race), then the running ones are
    # stopped. Returns the tasks that were running, to start again on a rollback. A task that
    # cannot be disabled throws after re-enabling the ones this call disabled, unless
    # -ContinueOnError (manual uninstall: warn and go on).
    param(
        [AllowEmptyCollection()][object[]]$Tasks = @(),
        [switch]$ContinueOnError
    )

    $disabled = [System.Collections.Generic.List[object]]::new()
    foreach ($task in @($Tasks)) {
        try {
            Disable-ScheduledTask -TaskName ([string]$task.TaskName) -TaskPath ([string]$task.TaskPath) -ErrorAction Stop | Out-Null
            $disabled.Add($task)
        }
        catch {
            $message = "Could not freeze the agent: scheduled task $([string]$task.TaskName) could not be disabled: $_"
            if ($ContinueOnError) {
                Write-Warning $message
                continue
            }
            foreach ($done in @(Get-OpenPathUninstallEnabledAgentTask -Tasks @($disabled))) {
                try { Enable-ScheduledTask -TaskName ([string]$done.TaskName) -TaskPath ([string]$done.TaskPath) -ErrorAction Stop | Out-Null } catch { Write-Warning "Could not re-enable $([string]$done.TaskName): $_" }
            }
            throw $message
        }
    }

    $running = [System.Collections.Generic.List[object]]::new()
    foreach ($task in @($Tasks)) {
        # State comes from the listing taken before the tasks were disabled (an enum name,
        # never localized text).
        if ([string]$task.State -eq 'Running') { $running.Add($task) }
        Stop-ScheduledTask -TaskName ([string]$task.TaskName) -TaskPath ([string]$task.TaskPath) -ErrorAction SilentlyContinue
    }
    return @($running)
}

function Resume-OpenPathUninstallAgentTask {
    # Re-enables every agent task (a rollback to the protected state). Returns the errors.
    param([AllowEmptyCollection()][object[]]$Tasks = @())

    $errors = [System.Collections.Generic.List[string]]::new()
    foreach ($task in @($Tasks)) {
        try {
            Enable-ScheduledTask -TaskName ([string]$task.TaskName) -TaskPath ([string]$task.TaskPath) -ErrorAction Stop | Out-Null
        }
        catch {
            $errors.Add("scheduled task $([string]$task.TaskName) could not be re-enabled: $_")
        }
    }
    return [string[]]@($errors)
}

function Start-OpenPathUninstallAgentTask {
    # Starts again the tasks that were running when the agent was frozen (the resident ones).
    param([AllowEmptyCollection()][object[]]$Tasks = @())

    foreach ($task in @($Tasks)) {
        Start-ScheduledTask -TaskName ([string]$task.TaskName) -TaskPath ([string]$task.TaskPath) -ErrorAction SilentlyContinue
    }
}

function Get-OpenPathUninstallFrozenTaskRecordPath {
    # frozen-tasks.json in the decommission root (the parent of the runner directory this copy
    # runs from, recognised by its request.json). A manual uninstall has no such root and keeps
    # the list in memory only.
    if (-not $Decommission -or [string]::IsNullOrWhiteSpace($PSScriptRoot)) { return '' }
    $decommissionRoot = Split-Path -Parent $PSScriptRoot
    if (-not $decommissionRoot -or -not (Test-Path -LiteralPath (Join-Path $decommissionRoot 'request.json') -PathType Leaf)) { return '' }
    return (Join-Path $decommissionRoot 'frozen-tasks.json')
}

function Get-OpenPathUninstallEnabledAgentTask {
    # The tasks of a listing that are enabled now. State is an enum name, never localized text.
    param([AllowEmptyCollection()][object[]]$Tasks = @())
    return @($Tasks | Where-Object { $null -ne $_ -and [string]$_.State -ne 'Disabled' })
}

function Initialize-OpenPathUninstallFrozenTaskRecord {
    # The tasks a rollback re-enables: the ones that were enabled before the FIRST freeze. A
    # later attempt (after a forced open state left every task disabled) reads them back from
    # frozen-tasks.json instead of the current, all-disabled listing. Returns
    # {Tasks, Created, Path}; a task named in the record that no longer exists is skipped. The
    # set is never empty while agent tasks exist.
    param([AllowEmptyCollection()][object[]]$Tasks = @())

    $path = Get-OpenPathUninstallFrozenTaskRecordPath
    if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
        try {
            $record = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $names = @($record.tasks | ForEach-Object { [string]$_.name })
            $recorded = @($Tasks | Where-Object { $null -ne $_ -and $names -contains [string]$_.TaskName })
            if ($recorded.Count -eq 0) { $recorded = @($Tasks) }
            return [pscustomobject]@{ Tasks = $recorded; Created = $false; Path = $path }
        }
        catch {
            # An unreadable record must not leave the agent dead after a rollback: every agent
            # task comes back, including one that had been disabled on purpose.
            Write-Warning "Could not read $path; a rollback re-enables every OpenPath task: $_"
            return [pscustomobject]@{ Tasks = @($Tasks); Created = $false; Path = $path }
        }
    }

    $enabled = @(Get-OpenPathUninstallEnabledAgentTask -Tasks $Tasks)
    if ($enabled.Count -eq 0) {
        # Every task is already disabled and nothing says which were enabled (an earlier attempt
        # passed the check and dropped its record, or could not write one). A rollback must never
        # leave the protection without its agent: every agent task comes back.
        $enabled = @($Tasks)
    }
    $created = $false
    if ($path) {
        try {
            $body = @{ tasks = @($enabled | ForEach-Object { @{ name = [string]$_.TaskName; path = [string]$_.TaskPath } }) }
            Set-Content -LiteralPath $path -Value (ConvertTo-Json -InputObject $body -Depth 4) -Encoding ASCII -ErrorAction Stop
            $created = $true
        }
        catch {
            Write-Warning "Could not record the enabled OpenPath tasks in ${path}: $_"
        }
    }
    return [pscustomobject]@{ Tasks = $enabled; Created = $created; Path = $path }
}

function Remove-OpenPathUninstallFrozenTaskRecord {
    # The record is needed only while the PC may still have to go back to the protected state.
    param([AllowEmptyString()][string]$Path = '')
    if ($Path) { Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue }
}

function Undo-OpenPathUninstallFreeze {
    # The network was not touched yet: the agent gets back the tasks that were enabled, and
    # restarts the ones that were running, when this run started. A record this run created
    # goes too; one from an earlier attempt stays for that attempt's rollback.
    param(
        [AllowEmptyCollection()][object[]]$EnabledTasks = @(),
        [AllowEmptyCollection()][object[]]$RunningTasks = @(),
        [Parameter(Mandatory = $true)][object]$Record
    )

    $null = Resume-OpenPathUninstallAgentTask -Tasks $EnabledTasks
    Start-OpenPathUninstallAgentTask -Tasks @($RunningTasks | Where-Object { @($EnabledTasks) -contains $_ })
    if ($Record.Created) { Remove-OpenPathUninstallFrozenTaskRecord -Path ([string]$Record.Path) }
}

function Get-OpenPathUninstallAgentMode {
    # The mode the agent was in, as its startup reconcile (Invoke-OpenPathStartupLocalReconcile)
    # reads it: a disabled classroom (cached whitelist marked #DESACTIVADO) is never armed, and
    # an active captive-portal marker belongs to the watchdog reconcile. Otherwise Protected.
    $whitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
    if ((Test-Path -LiteralPath $whitelistPath -PathType Leaf) -and (Get-Command -Name Get-OpenPathWhitelistSectionsFromFile -ErrorAction SilentlyContinue)) {
        try {
            if ((Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath).IsDisabled) { return 'Disabled' }
        }
        catch {
            Write-Warning "Could not read the cached whitelist: $_"
        }
    }
    if (Test-Path -LiteralPath (Join-Path $OpenPathRoot 'data\captive-portal-active.json') -PathType Leaf) {
        return 'CaptivePortal'
    }
    $dnsFailureModePath = Join-Path $OpenPathRoot 'data\dns-failure-mode.json'
    if (Test-Path -LiteralPath $dnsFailureModePath -PathType Leaf) {
        try {
            $dnsFailureMode = Get-Content -LiteralPath $dnsFailureModePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($dnsFailureMode -and
                $dnsFailureMode.PSObject.Properties['mode'] -and
                [string]$dnsFailureMode.mode -eq 'open') {
                return 'DnsFailureOpen'
            }
        }
        catch {
            Write-Warning "Could not read the DNS failure-mode marker: $_"
        }
    }
    return 'Protected'
}

function Start-OpenPathUninstallAcrylic {
    # Starts Acrylic again (it was only stopped). Returns an error, or ''.
    if (Get-Command -Name Start-AcrylicService -ErrorAction SilentlyContinue) {
        try {
            if (Start-AcrylicService) { return '' }
        }
        catch { }
        return 'Acrylic could not be started'
    }
    $acrylicService = Get-Service -DisplayName "*Acrylic*" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $acrylicService) { return 'Acrylic is not installed' }
    try {
        Start-Service -Name $acrylicService.Name -ErrorAction Stop
        return ''
    }
    catch {
        return "Acrylic could not be started: $_"
    }
}

function Remove-OpenPathAcrylicService {
    # AcrylicService.exe /UNINSTALL only unregisters the service from the SCM, but it can
    # stay alive until the caller's timeout: the registration is deleted directly instead.
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    return (Remove-OpenPathWindowsService -ServiceName $ServiceName -ProcessName 'AcrylicService')
}

function Get-OpenPathUninstallDnsEngine {
    # The engine that serves DNS: from the engine record when the agent modules are loaded,
    # else the one set to start at boot. Read on every call: a rollback can change it.
    if (Get-Command -Name Get-OpenPathDnsEngineState -ErrorAction SilentlyContinue) {
        try {
            $state = Get-OpenPathDnsEngineState -OpenPathRoot $OpenPathRoot
            return [pscustomobject]@{ Name = [string]$state.ActiveEngine; Switching = ([string]$state.Phase -eq 'switching') }
        }
        catch {
            Write-Warning "Could not read the DNS engine record: $_"
        }
    }
    $agent = Get-Service -Name 'OpenPathAgentSvc' -ErrorAction SilentlyContinue
    $name = if ($agent -and [string]$agent.StartType -eq 'Automatic') { 'openpathd' } else { 'acrylic' }
    return [pscustomobject]@{ Name = $name; Switching = $false }
}

function Get-OpenPathUninstallDnsEngineLabel {
    param([Parameter(Mandatory = $true)][string]$Engine)

    if ($Engine -eq 'openpathd') { return 'openpathd' }
    return 'Acrylic'
}

function Get-OpenPathUninstallDnsEngineService {
    # The service of one engine, or nothing when it is not registered.
    param([Parameter(Mandatory = $true)][string]$Engine)

    if ($Engine -eq 'openpathd') { return (Get-Service -Name 'OpenPathAgentSvc' -ErrorAction SilentlyContinue) }
    return (Get-Service -DisplayName "*Acrylic*" -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Start-OpenPathUninstallDnsEngine {
    # Starts one engine again (it was only stopped). Returns an error, or ''.
    param([Parameter(Mandatory = $true)][string]$Engine)

    if ($Engine -ne 'openpathd') { return (Start-OpenPathUninstallAcrylic) }
    $record = Get-OpenPathUninstallDnsEngine
    try {
        # The agent's start waits for DNS to answer, but only starts the recorded, settled engine.
        if ((Get-Command -Name Start-OpenPathDnsEngine -ErrorAction SilentlyContinue) -and
            $record.Name -eq 'openpathd' -and -not $record.Switching) {
            if (Start-OpenPathDnsEngine) { return '' }
            return 'openpathd could not be started'
        }
        Start-Service -Name 'OpenPathAgentSvc' -ErrorAction Stop
        return ''
    }
    catch {
        return "openpathd could not be started: $_"
    }
}

function Restore-OpenPathUninstallResolver {
    # After a failure an adapter may still point at 127.0.0.1: keep the engine that was
    # active, or start it. Returns the name of the engine kept, or ''.
    param([Parameter(Mandatory = $true)][object]$Engine)

    $names = @($Engine.Name)
    # Acrylic always answers when it runs; openpathd only when the record hands it the port,
    # so it is no substitute for Acrylic outside a switch.
    if ($Engine.Name -eq 'openpathd') { $names += 'acrylic' }
    elseif ($Engine.Switching) { $names += 'openpathd' }
    $names = @($names | Where-Object { Get-OpenPathUninstallDnsEngineService -Engine $_ })
    if ($names.Count -eq 0) { return '' }
    # During a switch either engine may be the one that serves.
    $candidates = if ($Engine.Switching) { $names } else { @($names[0]) }
    foreach ($name in $candidates) {
        if ([string](Get-OpenPathUninstallDnsEngineService -Engine $name).Status -eq 'Running') { return $name }
    }
    foreach ($name in $names) {
        if ($name -eq 'openpathd') {
            $startError = Start-OpenPathUninstallDnsEngine -Engine 'openpathd'
            if (-not $startError) { return $name }
            # The next engine, if there is one, has to answer instead.
            Write-Host "  $startError" -ForegroundColor Red
        }
        else {
            $service = Get-OpenPathUninstallDnsEngineService -Engine 'acrylic'
            # A machine that switched engines has Acrylic disabled.
            if ([string]$service.StartType -eq 'Disabled') {
                Set-Service -Name $service.Name -StartupType Automatic -ErrorAction SilentlyContinue
            }
            Start-Service -Name $service.Name -ErrorAction SilentlyContinue
            return $name
        }
    }
    return ''
}

function Read-OpenPathUninstallConfig {
    # The agent's config.json, or $null when it is missing or unreadable.
    $configPath = Join-Path $OpenPathRoot 'data\config.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function Get-OpenPathUninstallNetworkCheckHostName {
    # The names the network's DNS must answer: the API host (the runner reports through it;
    # an IP literal needs no DNS) and Windows' connectivity-check host.
    param([AllowNull()][object]$Config)

    $names = [System.Collections.Generic.List[string]]::new()
    $apiUrl = ''
    if ($Config -and $Config.PSObject.Properties['apiUrl']) { $apiUrl = ([string]$Config.apiUrl).Trim() }
    if ($apiUrl) {
        $uri = $null
        if ([System.Uri]::TryCreate($apiUrl, [System.UriKind]::Absolute, [ref]$uri) -and $uri.Host) {
            $address = $null
            if (-not [System.Net.IPAddress]::TryParse($uri.Host.Trim('[', ']'), [ref]$address)) {
                $names.Add($uri.Host)
            }
        }
    }
    if (-not $names.Contains($script:OpenPathNetworkCheckConnectivityHost)) {
        $names.Add($script:OpenPathNetworkCheckConnectivityHost)
    }
    return [string[]]@($names)
}

function Test-OpenPathUninstallQueryableDnsServer {
    # False for the addresses Windows lists that are no resolver of the network: the
    # fec0:0:0:ffff::1-3 placeholders of an IPv6 adapter without DNS.
    param([Parameter(Mandatory = $true)][string]$Address)

    $parsed = $null
    if (-not [System.Net.IPAddress]::TryParse($Address, [ref]$parsed)) { return $true }
    if ($parsed.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetworkV6) { return $true }
    $bytes = $parsed.GetAddressBytes()
    $placeholderPrefix = [byte[]](0xfe, 0xc0, 0, 0, 0, 0, 0xff, 0xff)
    $isPlaceholder = $true
    for ($i = 0; $i -lt $placeholderPrefix.Length; $i++) {
        if ($bytes[$i] -ne $placeholderPrefix[$i]) { $isPlaceholder = $false; break }
    }
    return (-not $isPlaceholder)
}

function Get-OpenPathUninstallNetworkDnsServer {
    # The DNS servers Windows now uses on each Up adapter, as the adapter reports them: after
    # the DHCP reset, the ones the network's DHCP lease handed out (on a split-DNS network
    # such as a captive-portal network, the only ones that resolve the portal). Loopback and
    # unspecified addresses are never the network's, and no fixed resolver is ever added.
    $upIndexes = @(Get-NetAdapter -ErrorAction SilentlyContinue |
            Where-Object { $null -ne $_ -and [string]$_.Status -eq 'Up' } |
            ForEach-Object { [int]$_.ifIndex })

    $servers = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue)) {
        if ($null -eq $entry -or ([int]$entry.InterfaceIndex) -notin $upIndexes) { continue }
        foreach ($address in @($entry.ServerAddresses)) {
            $text = ([string]$address).Trim()
            if (-not $text -or $text -eq '::' -or (Test-OpenPathDnsLoopbackAddress -Address $text)) { continue }
            if (-not (Test-OpenPathUninstallQueryableDnsServer -Address $text)) { continue }
            # A link-local server is only reachable through its own adapter: give it that zone.
            $parsed = $null
            if ($text -notlike '*%*' -and [System.Net.IPAddress]::TryParse($text, [ref]$parsed) -and $parsed.IsIPv6LinkLocal) {
                $text = '{0}%{1}' -f $text, ([int]$entry.InterfaceIndex)
            }
            if ($servers.Contains($text)) { continue }
            $servers.Add($text)
        }
    }
    return [string[]]@($servers)
}

function Test-OpenPathUninstallDnsAnswer {
    # True when $Server answers $Name with an address. Any address counts (a captive portal's
    # included); NXDOMAIN, SERVFAIL or a timeout do not. Reads record objects, never text.
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Server
    )

    try {
        $records = @(Resolve-DnsName -Name $Name -Server $Server -DnsOnly -NoHostsFile -QuickTimeout -ErrorAction Stop)
    }
    catch {
        return $false
    }
    foreach ($record in $records) {
        if ($null -ne $record -and $record.PSObject.Properties['IPAddress'] -and -not [string]::IsNullOrWhiteSpace([string]$record.IPAddress)) {
            return $true
        }
    }
    return $false
}

function Test-OpenPathUninstallNetwork {
    # Step 3: polls (the DHCP lease may still be renewing) until the network's DNS answered
    # every name, for at most OpenPathNetworkCheckTimeoutSeconds. No HTTPS is required: with
    # an expired captive-portal session it would not get through, and the open state is still
    # the right one.
    param([Parameter(Mandatory = $true)][string[]]$HostNames)

    $pending = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $HostNames) { $pending.Add($name) }
    $servers = [string[]]@()
    if (-not (Get-Command -Name Resolve-DnsName -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Passed = $false; Pending = [string[]]@($pending); Servers = $servers; Detail = 'Resolve-DnsName is unavailable' }
    }

    $maxRounds = [Math]::Max(1, [int][Math]::Ceiling($script:OpenPathNetworkCheckTimeoutSeconds / [double][Math]::Max(1, $script:OpenPathNetworkCheckIntervalSeconds)))
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    for ($round = 1; $round -le $maxRounds; $round++) {
        $servers = [string[]]@(Get-OpenPathUninstallNetworkDnsServer)
        foreach ($name in @($pending)) {
            foreach ($server in $servers) {
                # Each query may take seconds (QuickTimeout): never run past the window.
                if ($watch.Elapsed.TotalSeconds -ge $script:OpenPathNetworkCheckTimeoutSeconds) { break }
                if (Test-OpenPathUninstallDnsAnswer -Name $name -Server $server) {
                    Write-Host "  $name answered by the network DNS $server" -ForegroundColor Green
                    $pending.Remove($name) | Out-Null
                    break
                }
            }
        }
        if ($pending.Count -eq 0) {
            return [pscustomobject]@{ Passed = $true; Pending = [string[]]@(); Servers = $servers; Detail = '' }
        }
        if ($round -ge $maxRounds -or $watch.Elapsed.TotalSeconds -ge $script:OpenPathNetworkCheckTimeoutSeconds) { break }
        Start-Sleep -Seconds $script:OpenPathNetworkCheckIntervalSeconds
    }

    $serverText = if ($servers.Count -gt 0) { $servers -join ', ' } else { 'none on the active adapters' }
    return [pscustomobject]@{
        Passed = $false
        Pending = [string[]]@($pending)
        Servers = $servers
        Detail = "no answer for $($pending -join ', ') from the network DNS ($serverText) within $($script:OpenPathNetworkCheckTimeoutSeconds) s"
    }
}

function Set-OpenPathUninstallDhcpDns {
    # Every Up adapter back to the DNS of its DHCP lease (IPv4 and IPv6), any adapter still on
    # a loopback resolver too, then the client cache flushed. Returns the errors.
    $errors = @(Reset-OpenPathDnsUpAdapters)
    Reset-OpenPathDnsLoopbackResolverAddresses | Out-Null
    if (Get-Command -Name Clear-DnsClientCache -ErrorAction SilentlyContinue) {
        try { Clear-DnsClientCache -ErrorAction SilentlyContinue } catch { }
    }
    return [string[]]@($errors)
}

function Enter-OpenPathUninstallOpenNetworkState {
    # Step 2, state B: no OpenPath firewall rules, the network's DNS on the adapters and the
    # DNS engine stopped (still installed, so a rollback can start it again). The firewall goes
    # first so DNS keeps working while the adapters change. Returns the failures. After a
    # failure the engine is kept running: an adapter may still point at it, and without it the
    # PC would have no resolver at all (nor a way to report the failure).
    param([switch]$DhcpDns)

    $failures = [System.Collections.Generic.List[string]]::new()
    foreach ($firewallFailure in @(Remove-OpenPathFirewallRules | Where-Object { $_ -is [string] })) {
        $failures.Add($firewallFailure)
    }
    if ($failures.Count -eq 0) {
        Write-Host "  Firewall rules removed" -ForegroundColor Green
    }
    else {
        Write-Host "  Firewall teardown FAILED" -ForegroundColor Red
    }

    if (Test-Path -LiteralPath $OpenPathRoot) {
        if ($DhcpDns) {
            $dnsErrors = @(Set-OpenPathUninstallDhcpDns | Where-Object { $_ -is [string] })
        }
        else {
            $dnsErrors = @(Restore-OpenPathOriginalDns | Where-Object { $_ -is [string] })
        }
    }
    else {
        # A previous run already removed the install root, so the DNS snapshot is gone
        # too and a full reset would overwrite DNS that was restored correctly. Only
        # sweep the adapters that still point at a loopback resolver.
        $dnsErrors = @()
        Reset-OpenPathDnsLoopbackResolverAddresses | Out-Null
    }
    foreach ($dnsRestoreError in $dnsErrors) {
        $failures.Add("DNS restore failed: $dnsRestoreError")
    }
    if ($dnsErrors.Count -eq 0) {
        Write-Host "  DNS restored" -ForegroundColor Green
    }
    else {
        Write-Host "  DNS restore FAILED" -ForegroundColor Red
    }

    $engine = Get-OpenPathUninstallDnsEngine
    if ($failures.Count -gt 0) {
        $kept = Restore-OpenPathUninstallResolver -Engine $engine
        if ($kept) {
            Write-Host "  $(Get-OpenPathUninstallDnsEngineLabel -Engine $kept) kept running because the removal above did not complete" -ForegroundColor Yellow
        }
    }
    else {
        # An interrupted switch can leave both engines running.
        $other = if ($engine.Name -eq 'openpathd') { 'acrylic' } else { 'openpathd' }
        $stopNames = if ($engine.Switching) { @($engine.Name, $other) } else { @($engine.Name) }
        foreach ($name in $stopNames) {
            $service = Get-OpenPathUninstallDnsEngineService -Engine $name
            if (-not $service) { continue }
            $label = Get-OpenPathUninstallDnsEngineLabel -Engine $name
            if (Stop-OpenPathServiceBounded -ServiceName $service.Name) {
                Write-Host "  $label stopped" -ForegroundColor Green
            }
            else {
                Write-Host "  $label did not stop in time" -ForegroundColor Yellow
            }
        }
    }
    return [string[]]@($failures)
}

function Restore-OpenPathUninstallProtectedState {
    # Back to state A in the mode the agent was in, with the agent's own functions (loaded from
    # the runner copy of lib first). Protected: Restore-OpenPathProtectedMode (the active DNS
    # engine started, every Up adapter on 127.0.0.1, the DNS firewall applied), and the firewall
    # must then verify as active: the restore's own flag says only that it tried. A disabled
    # classroom gets its agent and DNS engine back but is not armed; in captive-portal mode the
    # watchdog reconciles. Then the tasks are re-enabled. Returns {Errors, Mode}; no errors
    # means A.
    param([AllowEmptyCollection()][object[]]$Tasks = @())

    $errors = [System.Collections.Generic.List[string]]::new()
    $mode = Get-OpenPathUninstallAgentMode
    $engine = Get-OpenPathUninstallDnsEngine
    if ($engine.Switching) {
        # Only the switch may start or stop an engine until it is settled: undo it first.
        if (Get-Command -Name Invoke-OpenPathDnsEngineRecovery -ErrorAction SilentlyContinue) {
            try {
                Invoke-OpenPathDnsEngineRecovery -Config (Read-OpenPathUninstallConfig) -OpenPathRoot $OpenPathRoot | Out-Null
            }
            catch {
                Write-Warning "Could not undo the interrupted DNS engine switch: $_"
            }
            $engine = Get-OpenPathUninstallDnsEngine
        }
        if ($engine.Switching) {
            $errors.Add('the interrupted DNS engine switch could not be undone')
            return [pscustomobject]@{ Errors = [string[]]@($errors); Mode = $mode }
        }
    }
    $label = Get-OpenPathUninstallDnsEngineLabel -Engine $engine.Name
    if ($mode -eq 'Protected') {
        $config = Read-OpenPathUninstallConfig
        # An agent configured without its DNS firewall (enableFirewall=false) is complete without one.
        $firewallEnabled = -not ($config -and $config.PSObject.Properties['enableFirewall'] -and -not [bool]$config.enableFirewall)
        $required = @('Restore-OpenPathProtectedMode')
        if ($firewallEnabled) {
            $required += @('Set-OpenPathFirewall', 'Test-FirewallActive')
            if ($engine.Name -ne 'openpathd') { $required += 'Get-AcrylicPath' }
        }
        $missing = @($required | Where-Object { -not (Get-Command -Name $_ -ErrorAction SilentlyContinue) })
        if ($missing.Count -gt 0) {
            $errors.Add("the agent functions that restore the protection are unavailable: $($missing -join ', ')")
            return [pscustomobject]@{ Errors = [string[]]@($errors); Mode = $mode }
        }
        try {
            $restore = Restore-OpenPathProtectedMode -Config $config -PassThru
            if ($null -eq $restore -or $restore.Restarted -ne $true) { $errors.Add("$label could not be started") }
            if ($null -eq $restore -or $restore.Flushed -ne $true) { $errors.Add('the adapters could not be pointed at the local DNS') }
            if ($null -eq $restore -or $restore.FirewallConfigured -ne $true) { $errors.Add('the DNS firewall could not be applied') }
            if ($errors.Count -eq 0 -and $firewallEnabled -and -not (Test-FirewallActive)) {
                $errors.Add('the DNS firewall is not active after the restore')
            }
        }
        catch {
            $errors.Add("the protection could not be restored: $_")
        }
    }
    else {
        Write-Host "  The agent was in $mode mode: starting $label and leaving the network to the agent" -ForegroundColor Yellow
        $startError = Start-OpenPathUninstallDnsEngine -Engine $engine.Name
        if ($startError) { $errors.Add($startError) }
    }
    if ($errors.Count -gt 0) { return [pscustomobject]@{ Errors = [string[]]@($errors); Mode = $mode } }

    foreach ($taskError in @(Resume-OpenPathUninstallAgentTask -Tasks $Tasks)) {
        $errors.Add($taskError)
    }
    return [pscustomobject]@{ Errors = [string[]]@($errors); Mode = $mode }
}

function Get-OpenPathUninstallAncestorProcessIds {
    # Returns the ids of $ProcessId and its ancestors from Win32_Process-shaped
    # rows (ProcessId, ParentProcessId) via the shared cleanup leaf.
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [AllowEmptyCollection()][object[]]$Processes = @()
    )

    return [int[]]@(Get-OpenPathAncestorProcessIds -ProcessId $ProcessId -Processes $Processes)
}

function Stop-OpenPathRootedProcess {
    # Stops every process running from, or launched with, the install root and
    # waits for it to exit. Repeats a few rounds so children spawned by a
    # process while it was being stopped are caught too.
    param([int]$MaxRounds = 3, [int]$ExitWaitSeconds = 15)

    $result = Stop-OpenPathRootedProcesses -OpenPathRoot $OpenPathRoot -MaxRounds $MaxRounds -ExitWaitSeconds $ExitWaitSeconds
    if ($result.StillRunning) {
        Write-Warning "OpenPath processes were still starting after $MaxRounds stop rounds."
    }
}

function Enter-OpenPathUninstallUpdateLock {
    # Global\OpenPathUpdateLock serializes the whitelist update cycle and the
    # watchdog's DNS/firewall repair. The mutex is owned by
    # lib\internal\EndpointLocks.ps1. The caller takes it before freezing the
    # tasks so a cycle is never killed halfway through applying state; on a
    # manual uninstall a timeout falls back to stop-then-retry. It does NOT
    # cover the watchdog's restricted-group sync or AppControl repair, which
    # run outside this mutex: stopping the processes keeps those from racing.
    param([int]$TimeoutSeconds = 60)

    if (-not (Test-Path -LiteralPath $OpenPathRoot)) {
        # Never recreate data\locks under an install root that is already gone.
        return [PSCustomObject]@{
            Lock               = 'UpdateCycle'
            Name               = 'Global\OpenPathUpdateLock'
            Acquired           = $true
            Abandoned          = $false
            BusyReason         = ''
            Error              = ''
            WaitedMilliseconds = 0
            Mutex              = $null
            Released           = $true
        }
    }

    $lock = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds ($TimeoutSeconds * 1000) -OpenPathRoot $OpenPathRoot
    if ($lock.BusyReason -in @('open_failed', 'access_denied')) {
        $detail = if ($lock.Error) { $lock.Error } else { 'access denied' }
        Write-Warning "Could not open Global\OpenPathUpdateLock: $detail"
        return $null
    }

    if (-not $lock.Acquired) {
        throw "Timed out after ${TimeoutSeconds}s waiting for Global\OpenPathUpdateLock; a watchdog or whitelist update is still running."
    }
    return $lock
}

function Exit-OpenPathUninstallUpdateLock {
    param([AllowNull()][object]$Mutex)

    Exit-OpenPathEndpointLock -Handle $Mutex
}

function Get-OpenPathUninstallManagedAppLockerRuleCount {
    # Counts OpenPath-managed rules in the local AppLocker policy XML via the
    # shared cleanup leaf; -1 when AppLocker cannot be queried on this machine.
    param([AllowNull()][string]$PolicyXml)

    # An unbound [string] parameter is '' (never $null), so test whether it was
    # passed rather than whether it is null.
    if ($PSBoundParameters.ContainsKey('PolicyXml')) {
        return (Get-OpenPathManagedAppLockerRuleCount -PolicyXml $PolicyXml)
    }
    return (Get-OpenPathManagedAppLockerRuleCount)
}

function Remove-OpenPathFallbackAppLockerRules {
    return (Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $OpenPathRoot -ModuleCandidatePaths @((Join-Path $PSScriptRoot 'lib\AppControl.psm1'), (Join-Path $OpenPathRoot 'lib\AppControl.psm1')))
}

function Restore-OpenPathOriginalDns {
    # The restore rule lives in Invoke-OpenPathOriginalDnsRestore (lib\internal\DNS.AdapterSnapshot.ps1).
    # Uninstall policy: keep going past a failing adapter and report each snapshot failure.
    $snapshotPath = Join-Path $OpenPathRoot 'data\original-dns.json'
    $restore = Invoke-OpenPathOriginalDnsRestore -SnapshotPath $snapshotPath -OnAdapterError Continue
    if ($restore.UsedSnapshot) {
        foreach ($restoreError in @($restore.Errors)) {
            Write-Host "  Snapshot DNS restore failed: $restoreError" -ForegroundColor Yellow
        }
    }
    # The restore errors are the caller's failure signal (critical for a decommission).
    return [string[]]@($restore.Errors)
}

function Remove-OpenPathFirefoxExtensionSettingsEntries {
    # Direct registry removal of the OpenPath entries (matched by id or by the OpenPath XPI
    # install_url) from the Firefox ExtensionSettings value. Foreign entries are rewritten as they
    # were and are never resurrected: the value is read fresh, filtered and written back.
    param(
        [Parameter(Mandatory = $true)][string]$PolicyKey,
        [Parameter(Mandatory = $true)][string[]]$ExtensionIds
    )

    $settingsValue = $null
    try { $settingsValue = (Get-ItemProperty -Path $PolicyKey -Name 'ExtensionSettings' -ErrorAction Stop).ExtensionSettings } catch {}

    $remaining = [ordered]@{}
    $removedAny = $false
    foreach ($entry in @($settingsValue)) {
        if (-not $entry) { continue }
        try { $parsed = [string]$entry | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        foreach ($property in @($parsed.PSObject.Properties)) {
            $installUrl = if ($property.Value.PSObject.Properties['install_url']) { [string]$property.Value.install_url } else { '' }
            if ($property.Name -in $ExtensionIds -or $installUrl -match '/api/extensions/firefox/openpath\.xpi(?:[?#]|$)') {
                $removedAny = $true
            }
            else {
                $remaining[$property.Name] = $property.Value
            }
        }
    }

    if (-not $removedAny) { return }
    if ($remaining.Count -eq 0) {
        Remove-ItemProperty -Path $PolicyKey -Name 'ExtensionSettings' -ErrorAction SilentlyContinue
    }
    else {
        New-ItemProperty -Path $PolicyKey -Name 'ExtensionSettings' -Value @($remaining | ConvertTo-Json -Depth 10 -Compress) -PropertyType MultiString -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

function Test-OpenPathUninstallFirefoxPolicyExternallyManaged {
    # True only when the policy store positively reports a domain GPO or MDM as the owner of the
    # Firefox ExtensionSettings value. Unknown owners are treated as not external.
    if (-not (Get-Command -Name Get-OpenPathPolicyValueOwner -ErrorAction SilentlyContinue)) { return $false }
    try {
        $ownerInfo = Get-OpenPathPolicyValueOwner -Key 'Software\Policies\Mozilla\Firefox' -ValueName 'ExtensionSettings'
        return [bool]($ownerInfo -and ([string]$ownerInfo.Owner -eq 'DomainGpo' -or [string]$ownerInfo.Owner -eq 'Mdm'))
    }
    catch {
        return $false
    }
}

function Remove-OpenPathUninstallPolicyStoreLedger {
    # The policy store ledger (HKLM:\SOFTWARE\OpenPath\PolicyStore) tells OpenPath's own local GPO
    # entries apart from vendor ones. Delete it only when every browser and Windows Installer policy
    # removal succeeded; otherwise keep it so a later install still recognises the entries left behind.
    param(
        [AllowNull()][object]$BrowserPolicyRemoval,
        [AllowNull()][object]$WindowsInstallerPolicyRemoval = $null
    )

    if (-not $BrowserPolicyRemoval -or -not $BrowserPolicyRemoval.Complete -or $script:OpenPathBrowserPolicyIssues -gt 0) {
        Write-Host "  Policy store ledger kept (HKLM:\SOFTWARE\OpenPath\PolicyStore) because browser policy removal was incomplete" -ForegroundColor Yellow
        return $false
    }
    if ($null -ne $WindowsInstallerPolicyRemoval -and -not $WindowsInstallerPolicyRemoval.Complete) {
        Write-Host "  Policy store ledger kept (HKLM:\SOFTWARE\OpenPath\PolicyStore) because Windows Installer policy removal was incomplete" -ForegroundColor Yellow
        return $false
    }
    if (-not (Get-Command -Name Remove-OpenPathPolicyStoreLedger -ErrorAction SilentlyContinue)) { return $false }
    return [bool](Remove-OpenPathPolicyStoreLedger)
}

function Remove-OpenPathUninstallSafeBootKeys {
    # Fallback for when AppControl.psm1 did not remove SafeBoot Network keys:
    # removes only allowlisted keys recorded in HKLM:\SOFTWARE\OpenPath\SafeBoot.
    $ledgerPath = 'HKLM:\SOFTWARE\OpenPath\SafeBoot'
    $safeBootRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\SafeBoot\Network'
    $allowedKeys = @{
        'appid'             = 'AppID'
        'appid.sys'         = 'appid.sys'
        'applockerfltr'     = 'applockerfltr'
        'applockerfltr.sys' = 'applockerfltr.sys'
        'appidsvc'          = 'AppIDSvc'
        'fltmgr'            = 'FltMgr'
        'fltmgr.sys'        = 'fltmgr.sys'
        'profsvc_group'     = 'ProfSvc_Group'
    }
    if (-not (Test-Path -LiteralPath $ledgerPath)) { return }

    $props = $null
    try {
        $props = Get-ItemProperty -LiteralPath $ledgerPath -ErrorAction Stop
    }
    catch {
        Write-Host "  WARNING: Could not read SafeBoot AppControl ledger: $_" -ForegroundColor Yellow
        return
    }
    $createdKeys = @()
    if ($props -and $props.PSObject.Properties['CreatedKeys'] -and $null -ne $props.CreatedKeys) {
        $createdKeys = @($props.CreatedKeys | ForEach-Object { ([string]$_).Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    if ($createdKeys.Count -eq 0) {
        try { Remove-Item -LiteralPath $ledgerPath -Recurse -Force -ErrorAction Stop }
        catch { Write-Host "  WARNING: Could not remove empty SafeBoot AppControl ledger: $_" -ForegroundColor Yellow }
        return
    }

    $retained = @()
    foreach ($rawKey in $createdKeys) {
        $lookup = $rawKey.ToLowerInvariant()
        if (-not $allowedKeys.ContainsKey($lookup)) {
            $retained += $rawKey
            Write-Host "  WARNING: Refusing to remove non-allowlisted SafeBoot key from ledger: $rawKey" -ForegroundColor Yellow
            continue
        }
        $canonical = $allowedKeys[$lookup]
        $keyPath = "$safeBootRoot\$canonical"
        if (-not (Test-Path -LiteralPath $keyPath)) { continue }
        try {
            Remove-Item -LiteralPath $keyPath -Recurse -Force -ErrorAction Stop
        }
        catch {
            $retained += $canonical
            Write-Host "  WARNING: Could not remove SafeBoot key ${canonical}: $_" -ForegroundColor Yellow
        }
    }

    if ($retained.Count -gt 0) {
        try {
            New-ItemProperty -LiteralPath $ledgerPath -Name 'CreatedKeys' -Value ([string[]]$retained) -PropertyType MultiString -Force -ErrorAction Stop | Out-Null
        }
        catch {
            Write-Host "  WARNING: Could not update SafeBoot AppControl ledger: $_" -ForegroundColor Yellow
        }
    }
    else {
        try { Remove-Item -LiteralPath $ledgerPath -Recurse -Force -ErrorAction Stop }
        catch { Write-Host "  WARNING: Could not remove SafeBoot AppControl ledger: $_" -ForegroundColor Yellow }
    }
}

function Remove-OpenPathUninstallWindowsInstallerHardeningValues {
    # Fallback for when the policy store did not remove Windows Installer hardening values:
    # deletes only OpenPath-owned DisableUserInstalls, respecting DomainGpo/Mdm owners and
    # requiring a recorded PolicyStore original.
    $policyKey = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\Installer'
    $storeKey = 'Software\Policies\Microsoft\Windows\Installer'
    foreach ($valueName in @('DisableUserInstalls')) {
        try { Get-ItemProperty -Path $policyKey -Name $valueName -ErrorAction Stop | Out-Null }
        catch { continue }

        $owner = ''
        if (Get-Command -Name Get-OpenPathPolicyValueOwner -ErrorAction SilentlyContinue) {
            try { $owner = [string](Get-OpenPathPolicyValueOwner -Key $storeKey -ValueName $valueName).Owner }
            catch { $owner = '' }
        }
        if ($owner -eq 'DomainGpo' -or $owner -eq 'Mdm') {
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: The Windows Installer $valueName policy is managed by a domain GPO or MDM; it was left in place." -ForegroundColor Yellow
            continue
        }

        $original = $null
        if (Get-Command -Name Get-OpenPathPolicyStoreOriginal -ErrorAction SilentlyContinue) {
            try { $original = Get-OpenPathPolicyStoreOriginal -Key $storeKey -ValueName $valueName }
            catch { $original = $null }
        }
        if (-not $original) {
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: The Windows Installer $valueName policy was left in place: OpenPath cannot show that it wrote it." -ForegroundColor Yellow
            continue
        }

        try {
            Remove-ItemProperty -Path $policyKey -Name $valueName -Force -ErrorAction Stop
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: Removed the Windows Installer $valueName policy from the registry directly. The local GPO may re-apply it at the next Group Policy refresh." -ForegroundColor Yellow
        }
        catch {
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: Could not remove the Windows Installer $valueName policy: $_" -ForegroundColor Yellow
        }
    }
}

function Remove-OpenPathUninstallFirefoxHardeningValues {
    # Fallback for when the policy store did not remove the browser policies: deletes only the values
    # OpenPath writes under the Firefox policy key, never the key itself (administrators and other tools
    # keep their own values there). A value owned by a domain GPO or MDM is left alone, and so is an
    # opt-in DisableDeveloperTools that the policy store ledger does not record as OpenPath's.
    $policyKey = 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox'
    foreach ($valueName in @('DisableSafeMode', 'BlockAboutConfig', 'DisableDeveloperTools')) {
        try { Get-ItemProperty -Path $policyKey -Name $valueName -ErrorAction Stop | Out-Null }
        catch { continue }

        $owner = ''
        if (Get-Command -Name Get-OpenPathPolicyValueOwner -ErrorAction SilentlyContinue) {
            try { $owner = [string](Get-OpenPathPolicyValueOwner -Key 'Software\Policies\Mozilla\Firefox' -ValueName $valueName).Owner }
            catch { $owner = '' }
        }
        if ($owner -eq 'DomainGpo' -or $owner -eq 'Mdm') {
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: The Firefox $valueName policy is managed by a domain GPO or MDM; it was left in place." -ForegroundColor Yellow
            continue
        }

        if ($valueName -eq 'DisableDeveloperTools') {
            $original = $null
            if (Get-Command -Name Get-OpenPathPolicyStoreOriginal -ErrorAction SilentlyContinue) {
                try { $original = Get-OpenPathPolicyStoreOriginal -Key 'Software\Policies\Mozilla\Firefox' -ValueName $valueName }
                catch { $original = $null }
            }
            if (-not $original) {
                $script:OpenPathBrowserPolicyIssues++
                Write-Host "  WARNING: The Firefox $valueName policy was left in place: OpenPath cannot show that it wrote it." -ForegroundColor Yellow
                continue
            }
        }

        try {
            Remove-ItemProperty -Path $policyKey -Name $valueName -Force -ErrorAction Stop
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: Removed the Firefox $valueName policy from the registry directly. The local GPO may re-apply it at the next Group Policy refresh." -ForegroundColor Yellow
        }
        catch {
            $script:OpenPathBrowserPolicyIssues++
            Write-Host "  WARNING: Could not remove the Firefox $valueName policy: $_" -ForegroundColor Yellow
        }
    }
}

function Remove-OpenPathFirefoxManagedExtension {
    # With -EntryRemovedByStore the OpenPath entries in ExtensionSettings are removed through the
    # local GPO policy store (so they also leave Registry.pol, not only the registry). For any id the
    # store could not remove, the direct registry removal runs as a fallback unless a domain GPO or
    # MDM owns the value (then it is left untouched and a warning is printed). Without the flag only
    # the direct registry removal runs.
    param([switch]$EntryRemovedByStore)

    # Install force-installs the extension through the machine registry policy
    # (HKLM\SOFTWARE\Policies\Mozilla\Firefox\ExtensionSettings). Deleting only
    # distribution\policies.json leaves that registry policy in place, and dropping a
    # policy never removes an add-on that Firefox already installed: the extension has to
    # be uninstalled explicitly through the Extensions\Uninstall policy.
    $policyKey = 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox'
    $extensionIds = New-Object System.Collections.Generic.List[string]
    $extensionIds.Add('openpath-block-monitor@openpath')
    # Pre-2026-05-10 agents registered the extension under the previous id.
    $extensionIds.Add('monitor-bloqueos@openpath')

    $configPath = Join-Path $OpenPathRoot 'data\config.json'
    if (Test-Path $configPath) {
        try {
            $configuredId = [string](Get-Content $configPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop).firefoxExtensionId
            if ($configuredId.Trim()) { $extensionIds.Add($configuredId.Trim()) }
        }
        catch {
            Write-Warning "Ignoring unreadable OpenPath config at ${configPath}: $_"
        }
    }

    $settingsValue = $null
    try { $settingsValue = (Get-ItemProperty -Path $policyKey -Name 'ExtensionSettings' -ErrorAction Stop).ExtensionSettings } catch {}

    $hadManagedEntry = $false
    $presentIds = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($settingsValue)) {
        if (-not $entry) { continue }
        try { $parsed = [string]$entry | ConvertFrom-Json -ErrorAction Stop } catch { continue }
        foreach ($property in @($parsed.PSObject.Properties)) {
            $presentIds.Add([string]$property.Name)
            $installUrl = if ($property.Value.PSObject.Properties['install_url']) { [string]$property.Value.install_url } else { '' }
            if ($property.Name -in $extensionIds -or $installUrl -match '/api/extensions/firefox/openpath\.xpi(?:[?#]|$)') {
                $hadManagedEntry = $true
                if ($property.Name -notin $extensionIds) { $extensionIds.Add($property.Name) }
            }
        }
    }

    if ($EntryRemovedByStore) {
        # Legacy and renamed ids (matched by install_url above) are not covered by
        # Remove-BrowserPolicy, which only knows the current id. Each call is a no-op when the
        # id is absent and never touches entries it does not own.
        $storeFailedIds = New-Object System.Collections.Generic.List[string]
        $storeCommandAvailable = [bool](Get-Command -Name Remove-OpenPathFirefoxMachineExtensionPolicy -ErrorAction SilentlyContinue)
        foreach ($storeId in @($extensionIds | Select-Object -Unique)) {
            # The current and legacy ids are always tried; an id that is not in the value is not a failure.
            $storeIdPresent = ($storeId -in $presentIds)
            if (-not $storeCommandAvailable) {
                if ($storeIdPresent) { $storeFailedIds.Add($storeId) }
                continue
            }
            try {
                $removed = Remove-OpenPathFirefoxMachineExtensionPolicy -ManagedExtensionPolicy ([pscustomobject]@{ ExtensionId = $storeId })
                # $false also means "id not present", which is only a failure when the id was there.
                if (-not $removed -and $storeIdPresent) { $storeFailedIds.Add($storeId) }
            }
            catch {
                Write-Warning "Could not remove Firefox policy entry ${storeId} through the policy store: $_"
                if ($storeIdPresent) { $storeFailedIds.Add($storeId) }
            }
        }

        if ($storeFailedIds.Count -gt 0 -and $hadManagedEntry) {
            if (Test-OpenPathUninstallFirefoxPolicyExternallyManaged) {
                $script:OpenPathBrowserPolicyIssues++
                Write-Host "  WARNING: The Firefox ExtensionSettings policy is managed by a domain GPO or MDM; the OpenPath entry was left in place. Remove it from that policy." -ForegroundColor Yellow
            }
            else {
                Remove-OpenPathFirefoxExtensionSettingsEntries -PolicyKey $policyKey -ExtensionIds @($storeFailedIds)
                $script:OpenPathBrowserPolicyIssues++
                Write-Host "  WARNING: The policy store did not remove the Firefox OpenPath entry; it was removed from the registry directly. The local GPO may re-apply it at the next Group Policy refresh." -ForegroundColor Yellow
            }
        }
    }
    elseif ($hadManagedEntry) {
        Remove-OpenPathFirefoxExtensionSettingsEntries -PolicyKey $policyKey -ExtensionIds @($extensionIds)
    }

    $firefoxInstalled = @(
        "$env:ProgramFiles\Mozilla Firefox\firefox.exe",
        "${env:ProgramFiles(x86)}\Mozilla Firefox\firefox.exe"
    ) | Where-Object { $_ -and (Test-Path $_) }
    if (-not $hadManagedEntry -and -not $firefoxInstalled) { return }

    $uninstallKey = "$policyKey\Extensions\Uninstall"
    if (-not (Test-Path $uninstallKey)) {
        New-Item -Path $uninstallKey -Force -ErrorAction SilentlyContinue | Out-Null
    }
    $existing = @()
    try {
        $existing = @((Get-Item -Path $uninstallKey -ErrorAction Stop).Property | ForEach-Object {
                [string](Get-ItemProperty -Path $uninstallKey -Name $_).$_
            })
    }
    catch {}
    $slot = @($existing).Count
    foreach ($id in @($extensionIds | Select-Object -Unique)) {
        if ($id -in $existing) { continue }
        $slot++
        New-ItemProperty -Path $uninstallKey -Name ([string]$slot) -Value $id -PropertyType String -Force -ErrorAction SilentlyContinue | Out-Null
    }
}

function Remove-OpenPathFirewallRules {
    # The teardown (outbound default first, then the audit setting, then the rules) lives in
    # Invoke-OpenPathFirewallTeardown (lib\internal\Firewall.Teardown.ps1). The optional egress
    # floor flips each profile's DefaultOutboundAction to Block; deleting its Allow rules
    # without restoring the default would leave all egress blocked. Uninstall policy: without
    # usable state only profiles that are currently Block are set to Allow; failures warn.
    $outboundStatePath = Join-Path $OpenPathRoot 'data\egress-floor-prev-outbound.json'
    $auditStatePath = Join-Path $OpenPathRoot 'data\egress-floor-audit-prev.json'
    $manifestPath = Join-Path $OpenPathRoot 'data\firewall-rules.json'
    $teardown = Invoke-OpenPathFirewallTeardown -OutboundStatePath $outboundStatePath -AuditStatePath $auditStatePath -ManifestPath $manifestPath -WhenNoState OnlyBlocked -KeepRulesWhenOutboundFails

    foreach ($outboundError in @($teardown.Outbound.Errors)) {
        Write-Warning "Failed restoring $outboundError"
    }
    if ($teardown.RulesKept) {
        Write-Warning "OpenPath firewall rules were kept because a profile could not be restored from Block; restore it with Set-NetFirewallProfile -DefaultOutboundAction Allow, then remove the rules named OpenPath-DNS-*."
    }
    if ($teardown.Outbound.StateUnreadable) {
        Write-Warning "Ignoring unreadable egress-floor state at $outboundStatePath; restoring Allow. $($teardown.Outbound.StateError)"
    }
    if ($teardown.Audit.Error) {
        Write-Warning "Could not restore the Filtering Platform Connection audit setting from ${auditStatePath}: $($teardown.Audit.Error)"
    }
    if ($teardown.Rules.ManifestError) {
        Write-Warning "Ignoring unreadable firewall manifest at $manifestPath; falling back to OpenPath firewall rule discovery. $($teardown.Rules.ManifestError)"
    }

    # A profile left at Block or a rule that could not be removed is a failed teardown.
    $teardownFailures = @()
    $teardownFailures += @($teardown.Outbound.Errors | ForEach-Object { "Firewall outbound default not restored: $_" })
    if ($teardown.RulesKept -and @($teardown.Outbound.Errors).Count -eq 0) {
        $teardownFailures += 'Firewall rules were kept because an outbound profile could not be restored.'
    }
    $teardownFailures += @($teardown.Rules.Errors | ForEach-Object { "Firewall rule removal failed: $_" })
    return [string[]]@($teardownFailures)
}

function Remove-OpenPathUninstallDnsFailureArtifacts {
    # Removes the control-plane hosts valve, the DNS failure-mode state/cache files and the
    # DNS engine record via the shared cleanup leaves. Only reached once no engine of this
    # install has to run any more.
    $result = Remove-OpenPathDnsFailureCleanupArtifacts -OpenPathRoot $OpenPathRoot
    if ($result.HostsError) {
        Write-Host "  WARNING: Could not remove the control-plane hosts valve: $($result.HostsError)" -ForegroundColor Yellow
    }
    try {
        Remove-OpenPathDnsEngineRecord -OpenPathRoot $OpenPathRoot
    }
    catch {
        Write-Host "  WARNING: Could not remove the DNS engine record: $_" -ForegroundColor Yellow
    }
}

function Remove-OpenPathInstallRoot {
    param(
        [switch]$KeepLogs
    )

    if (-not (Test-Path $OpenPathRoot)) {
        return
    }

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            foreach ($pendingEnrollmentPath in @(
                    (Join-Path $OpenPathRoot 'data\pending-enrollment.json.dpapi'),
                    (Join-Path $OpenPathRoot 'data\pending-enrollment.json')
                )) {
                if (Test-Path $pendingEnrollmentPath) {
                    Remove-Item -LiteralPath $pendingEnrollmentPath -Force -ErrorAction SilentlyContinue
                }
            }

            if ($KeepLogs) {
                Get-ChildItem $OpenPathRoot -Exclude "data" -ErrorAction SilentlyContinue |
                    Remove-Item -Recurse -Force -ErrorAction Stop

                $dataPath = Join-Path $OpenPathRoot "data"
                if (Test-Path $dataPath) {
                    Get-ChildItem $dataPath -Exclude "logs" -ErrorAction SilentlyContinue |
                        Remove-Item -Recurse -Force -ErrorAction Stop
                }

                return
            }

            Remove-Item $OpenPathRoot -Recurse -Force -ErrorAction Stop
            if (-not (Test-Path $OpenPathRoot)) {
                return
            }
        }
        catch {
            if ($attempt -eq 5) {
                throw
            }
        }

        Stop-OpenPathRootedProcess
        Start-Sleep -Milliseconds (300 * $attempt)
    }

    if (Test-Path $OpenPathRoot) {
        throw "OpenPath install root still exists after cleanup: $OpenPathRoot"
    }
}

Write-Host "============================================" -ForegroundColor Cyan
Write-Host "  OpenPath DNS for Windows - Uninstaller" -ForegroundColor Cyan
Write-Host "============================================" -ForegroundColor Cyan
Write-Host ""

# Import modules if available: from the directory this script runs from first
# (the decommission runner copy), then from the install root. Browser.psm1
# re-imports AppControl and Firewall with -Force into its own scope, which on
# Windows PowerShell 5.1 drops the copies imported here (Remove-OpenPathNonAdminAppControl,
# Remove-OpenPathRestrictedGroup, Set-OpenPathFirewall undefined), so DNS, Firewall and
# AppControl go after it, AppControl last. The loop stays at script scope so the
# imports are visible to the steps below.
foreach ($uninstallModuleName in @('Common', 'Network', 'Browser', 'Services', 'DNS', 'Firewall', 'AppControl')) {
    $uninstallModulePath = Resolve-OpenPathUninstallModulePath -ModuleFileName "$uninstallModuleName.psm1"
    if ($uninstallModulePath) {
        Import-Module $uninstallModulePath -Force -ErrorAction SilentlyContinue
    }
}

# The network check and the rollback need an agent to roll back to: tasks that are still
# registered. Once a previous attempt retired them, the open state is the only one left.
$agentTasks = @(Get-OpenPathUninstallAgentTask)
$decommissionNetworkCheck = ($Decommission -and $agentTasks.Count -gt 0)
# The tasks enabled when this run started (what "nothing changed" gives back), and the ones
# enabled before the first freeze of the decommission (what a rollback re-enables).
$enabledAgentTasks = @(Get-OpenPathUninstallEnabledAgentTask -Tasks $agentTasks)
$frozenTaskRecord = [pscustomobject]@{ Tasks = $(if ($enabledAgentTasks.Count -gt 0) { $enabledAgentTasks } else { $agentTasks }); Created = $false; Path = '' }
if ($decommissionNetworkCheck) {
    $frozenTaskRecord = Initialize-OpenPathUninstallFrozenTaskRecord -Tasks $agentTasks
}

# Step 1: Freeze the agent (take the update cycle lock, then disable its tasks,
# do not delete them yet). The lock comes first so a whitelist cycle or a
# watchdog repair can never be killed halfway through applying state.
Write-Host "[1/6] Freezing the OpenPath agent..." -ForegroundColor Yellow
$uninstallUpdateLockTimeoutSeconds = if ($Decommission) { 120 } else { 60 }
$uninstallUpdateLock = $null
$updateLockDeferred = $false
try {
    $uninstallUpdateLock = Enter-OpenPathUninstallUpdateLock -TimeoutSeconds $uninstallUpdateLockTimeoutSeconds
}
catch {
    $lockMessage = [string]$_
    if ($Decommission) {
        # Nothing was frozen yet: give the agent nothing to undo and abort.
        if ($frozenTaskRecord.Created) { Remove-OpenPathUninstallFrozenTaskRecord -Path $frozenTaskRecord.Path }
        Write-Host ""
        Write-Host "UNINSTALL INCOMPLETE:" -ForegroundColor Red
        Write-Host "  Could not freeze the agent: $lockMessage" -ForegroundColor Red
        Write-Host "Nothing was changed; OpenPath still protects this PC." -ForegroundColor Red
        exit 1
    }
    Write-Warning "Could not take the update cycle lock before freezing the agent: $lockMessage; stopping the agent first and retrying"
    $updateLockDeferred = $true
}
if (-not $uninstallUpdateLock) {
    if ($Decommission) {
        if ($frozenTaskRecord.Created) { Remove-OpenPathUninstallFrozenTaskRecord -Path $frozenTaskRecord.Path }
        Write-Host ""
        Write-Host "UNINSTALL INCOMPLETE:" -ForegroundColor Red
        Write-Host "  Could not freeze the agent: could not open Global\OpenPathUpdateLock" -ForegroundColor Red
        Write-Host "Nothing was changed; OpenPath still protects this PC." -ForegroundColor Red
        exit 1
    }
    $updateLockDeferred = $true
}

try {
    $runningAgentTasks = @(Suspend-OpenPathUninstallAgentTask -Tasks $agentTasks -ContinueOnError:(-not $Decommission))
}
catch {
    # Nothing else was touched: the PC keeps its full protection and the agent.
    Write-Host ""
    Write-Host "UNINSTALL INCOMPLETE:" -ForegroundColor Red
    Write-Host "  $_" -ForegroundColor Red
    Write-Host "Nothing was changed; OpenPath still protects this PC." -ForegroundColor Red
    if ($frozenTaskRecord.Created) { Remove-OpenPathUninstallFrozenTaskRecord -Path $frozenTaskRecord.Path }
    Exit-OpenPathUninstallUpdateLock -Mutex $uninstallUpdateLock
    exit 1
}
Write-Host "  Scheduled tasks disabled" -ForegroundColor Green

# Stopping a task does not reliably end every process it started. A surviving
# watchdog recreates OpenPath-Restricted and repairs the AppLocker rules when it
# finds them missing, and holds Global\OpenPath-AppControl-v1 while it does, so
# Remove-OpenPathNonAdminAppControl could also give up on a busy lock. Both were
# observed as rollback-group-remains and rollback-openpath-rules-remain in the
# desktop-survival cleanup lane. Stop every rooted process before any removal;
# the tasks are disabled, so nothing restarts them.
Stop-OpenPathRootedProcess
Write-Host "  OpenPath processes stopped" -ForegroundColor Green

if ($updateLockDeferred) {
    try {
        $uninstallUpdateLock = Enter-OpenPathUninstallUpdateLock
    }
    catch {
        if (-not $decommissionNetworkCheck) { throw }
        # The network is untouched: give the agent its tasks back.
        $lockMessage = [string]$_
        Undo-OpenPathUninstallFreeze -EnabledTasks $enabledAgentTasks -RunningTasks $runningAgentTasks -Record $frozenTaskRecord
        Write-Host ""
        Write-Host "UNINSTALL INCOMPLETE:" -ForegroundColor Red
        Write-Host "  Could not freeze the agent: $lockMessage" -ForegroundColor Red
        exit 1
    }
}
$uninstallLeftovers = @()

# Step 2: Open the network: firewall rules, DNS, the DNS engine (state B)
Write-Host "[2/6] Opening the network without OpenPath..." -ForegroundColor Yellow
# A decommission returns every adapter to its DHCP DNS: on a split-DNS network that is the
# only resolver that knows the captive portal. A manual uninstall restores the snapshot.
$openNetworkFailures = @(Enter-OpenPathUninstallOpenNetworkState -DhcpDns:$Decommission)

# Step 3: Check the network works without OpenPath (decommission), or roll back
if ($decommissionNetworkCheck) {
    Write-Host "[3/6] Checking that the network works without OpenPath..." -ForegroundColor Yellow
    $networkCheckFailure = ''
    if ($openNetworkFailures.Count -gt 0) {
        $networkCheckFailure = "the network could not be opened: $($openNetworkFailures -join '; ')"
    }
    else {
        $networkCheck = Test-OpenPathUninstallNetwork -HostNames (Get-OpenPathUninstallNetworkCheckHostName -Config (Read-OpenPathUninstallConfig))
        if (-not $networkCheck.Passed) { $networkCheckFailure = [string]$networkCheck.Detail }
    }

    if ($networkCheckFailure) {
        Write-Host "  network-check-failed: $networkCheckFailure" -ForegroundColor Yellow
        Write-Host "  Restoring the OpenPath protection..." -ForegroundColor Yellow
        $rollback = Restore-OpenPathUninstallProtectedState -Tasks $frozenTaskRecord.Tasks
        $rollbackErrors = @($rollback.Errors)
        if ($rollbackErrors.Count -eq 0) {
            Exit-OpenPathUninstallUpdateLock -Mutex $uninstallUpdateLock
            Remove-OpenPathUninstallFrozenTaskRecord -Path $frozenTaskRecord.Path
            $tasksToStart = @($runningAgentTasks | Where-Object { @($frozenTaskRecord.Tasks) -contains $_ })
            if ($rollback.Mode -eq 'CaptivePortal') {
                # The watchdog reconciles the captive-portal state now rather than at its next run.
                $tasksToStart += @($frozenTaskRecord.Tasks | Where-Object { [string]$_.TaskName -eq 'OpenPath-Watchdog' -and $tasksToStart -notcontains $_ })
            }
            Start-OpenPathUninstallAgentTask -Tasks $tasksToStart
            Write-Host ""
            Write-Host "UNINSTALL ROLLED BACK: network-check-failed" -ForegroundColor Yellow
            Write-Host "  $networkCheckFailure" -ForegroundColor Yellow
            Write-Host "OpenPath protects this PC again and its agent is running; nothing was removed." -ForegroundColor Yellow
            exit $script:OpenPathUninstallRolledBackExitCode
        }

        # The protection could not come back: a filtered PC without its agent is the one
        # state that must never remain. Force the open state again and keep the agent frozen.
        Write-Host "  Restoring the protection FAILED; forcing the open network state" -ForegroundColor Red
        # Freeze again first: a task the rollback re-enabled (the watchdog, an update cycle)
        # would otherwise re-arm the local DNS or the firewall behind the open state.
        $null = Suspend-OpenPathUninstallAgentTask -Tasks $agentTasks -ContinueOnError
        Stop-OpenPathRootedProcess
        $forcedFailures = @(Enter-OpenPathUninstallOpenNetworkState -DhcpDns)
        Exit-OpenPathUninstallUpdateLock -Mutex $uninstallUpdateLock
        Write-Host ""
        Write-Host "UNINSTALL INCOMPLETE:" -ForegroundColor Red
        Write-Host "  network-check-failed and the protected state could not be restored: $($rollbackErrors -join '; ')" -ForegroundColor Red
        foreach ($forcedFailure in $forcedFailures) {
            Write-Host "  $forcedFailure" -ForegroundColor Red
        }
        Write-Host "The PC was left on its network DNS without OpenPath firewall rules; the agent tasks stay disabled and the install root was kept." -ForegroundColor Red
        exit 1
    }
    Write-Host "  The network works without OpenPath" -ForegroundColor Green
    # From here the agent is retired, never rolled back.
    Remove-OpenPathUninstallFrozenTaskRecord -Path $frozenTaskRecord.Path
}
else {
    foreach ($openNetworkFailure in $openNetworkFailures) {
        Add-OpenPathUninstallCriticalFailure $openNetworkFailure
    }
}

# Step 4: Retire the agent: scheduled tasks, bridge filters, AppLocker, browser policies
Write-Host "[4/6] Removing scheduled tasks, AppLocker rules and browser policies..." -ForegroundColor Yellow
Stop-OpenPathScheduledTask
Write-Host "  Scheduled tasks removed" -ForegroundColor Green

if (Get-Command -Name Restore-OpenPathOriginalBridgeFilters -ErrorAction SilentlyContinue) {
    Restore-OpenPathOriginalBridgeFilters
    Write-Host "  Bridged-adapter filters restored" -ForegroundColor Green
}

if (Get-Command -Name Restore-OpenPathVmInternet -ErrorAction SilentlyContinue) {
    Restore-OpenPathVmInternet -OpenPathRoot $OpenPathRoot
    Write-Host "  Virtual machine Internet and USB restored" -ForegroundColor Green
}

try {
    if (Get-Command -Name Remove-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue) {
        Remove-OpenPathNonAdminAppControl | Out-Null
    }
    else {
        Remove-OpenPathFallbackAppLockerRules | Out-Null
    }
}
catch {
    Add-OpenPathUninstallCriticalFailure "AppLocker removal failed: $_"
}

$windowsInstallerPolicyRemoval = $null
$windowsInstallerPolicyRemovedViaStore = $false
if (Get-Command -Name Remove-OpenPathWindowsInstallerPolicy -ErrorAction SilentlyContinue) {
    try {
        $windowsInstallerPolicyRemoval = Remove-OpenPathWindowsInstallerPolicy -PassThru
        $windowsInstallerPolicyRemovedViaStore = $true
        if ($windowsInstallerPolicyRemoval -and -not $windowsInstallerPolicyRemoval.Complete) {
            Write-Host "  WARNING: Could not remove Windows Installer hardening policy through the policy store: $(@($windowsInstallerPolicyRemoval.FailureCodes) -join ', ')" -ForegroundColor Yellow
        }
    }
    catch {
        $script:OpenPathBrowserPolicyIssues++
        Write-Host "  WARNING: Could not remove Windows Installer hardening policy through the policy store: $_" -ForegroundColor Yellow
    }
}

$safeBootPolicyRemovedViaModule = $false
if (Get-Command -Name Remove-OpenPathSafeBootAppControl -ErrorAction SilentlyContinue) {
    try {
        $safeBootRemoval = Remove-OpenPathSafeBootAppControl -PassThru
        $safeBootPolicyRemovedViaModule = $true
        if ($safeBootRemoval -and -not $safeBootRemoval.Complete) {
            Write-Host "  WARNING: Could not remove SafeBoot AppControl keys: $(@($safeBootRemoval.FailureCodes) -join ', ')" -ForegroundColor Yellow
        }
    }
    catch {
        Write-Host "  WARNING: Could not remove SafeBoot AppControl keys: $_" -ForegroundColor Yellow
    }
}
if (-not $safeBootPolicyRemovedViaModule) {
    Remove-OpenPathUninstallSafeBootKeys
}

if (Get-Command -Name Remove-OpenPathRestrictedGroup -ErrorAction SilentlyContinue) {
    Remove-OpenPathRestrictedGroup | Out-Null
}
else {
    Remove-OpenPathRestrictedLocalGroup | Out-Null
}

# Both removals swallow their own failures (the AppControl one also returns
# $false on a busy transaction lock). Record what survived and fail at the end,
# after the remaining steps ran, so a leftover cannot pass as success.
if (Test-OpenPathRestrictedLocalGroupPresent) {
    $uninstallLeftovers += 'OpenPath-Restricted group still exists after uninstall.'
}
try {
    if ((Get-OpenPathUninstallManagedAppLockerRuleCount) -gt 0) {
        Add-OpenPathUninstallCriticalFailure 'OpenPath AppLocker rules remain in the local policy after uninstall.'
    }
}
catch {
    Add-OpenPathUninstallCriticalFailure "AppLocker removal could not be verified: $_"
}
if (Get-Command -Name Test-OpenPathAppControlMdmPolicyPresent -ErrorAction SilentlyContinue) {
    try {
        if (Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot) {
            Add-OpenPathUninstallCriticalFailure 'OpenPath AppControl MDM policy remains in the MDM bridge after uninstall.'
        }
    }
    catch {
        Add-OpenPathUninstallCriticalFailure "AppControl MDM removal could not be verified: $_"
    }
}
elseif (Get-Command -Name Get-OpenPathManagedMdmAppLockerInstanceCount -ErrorAction SilentlyContinue) {
    try {
        if ((Get-OpenPathManagedMdmAppLockerInstanceCount -WhenCmdletUnavailable ReturnMinusOne) -gt 0) {
            Add-OpenPathUninstallCriticalFailure 'OpenPath MDM AppLocker instances remain in the MDM bridge after uninstall.'
        }
    }
    catch {
        Add-OpenPathUninstallCriticalFailure "AppControl MDM removal could not be verified: $_"
    }
}

# Browser policies (still step 4)

# Firefox
Remove-OpenPathFirefoxDistributionPolicies -OnError Continue | Out-Null

# Browser policies live in the registry and in the local GPO (Registry.pol): remove them through
# the policy store when Browser.psm1 loaded, otherwise fall back to the direct registry logic.
# The Firefox function runs first so it can still read the entries it has to hand to the store.
$browserPolicyStoreAvailable = [bool](Get-Command -Name Remove-BrowserPolicy -ErrorAction SilentlyContinue)
Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore:$browserPolicyStoreAvailable
if (Get-Command -Name Remove-OpenPathPolicySigningArtifacts -ErrorAction SilentlyContinue) {
    Remove-OpenPathPolicySigningArtifacts
}
if (Get-Command -Name Remove-OpenPathFirefoxNativeHostUserGuard -ErrorAction SilentlyContinue) {
    Remove-OpenPathFirefoxNativeHostUserGuard | Out-Null
}

$browserPolicyRemovedViaStore = $false
if ($browserPolicyStoreAvailable) {
    $browserPolicyRemoval = $null
    try {
        if ((Get-Command -Name Remove-BrowserPolicy).Parameters.ContainsKey('PassThru')) {
            $browserPolicyRemoval = Remove-BrowserPolicy -PassThru
        }
        else {
            Remove-BrowserPolicy | Out-Null
        }
        $browserPolicyRemovedViaStore = $true
    }
    catch {
        $script:OpenPathBrowserPolicyIssues++
        Write-Host "  WARNING: Could not remove browser policies through the policy store; removing the Chromium policy keys from the registry directly (the local GPO may re-apply them): $_" -ForegroundColor Yellow
    }
    if (-not $windowsInstallerPolicyRemovedViaStore) {
        Remove-OpenPathUninstallWindowsInstallerHardeningValues
    }
    Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval $browserPolicyRemoval -WindowsInstallerPolicyRemoval $windowsInstallerPolicyRemoval | Out-Null
}

foreach ($registryPath in @(Get-OpenPathFirefoxNativeHostRegistryPaths)) {
    Remove-RegistryKeyIfPresent -RegistryPath $registryPath
}

try {
    Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -Name 'OpenPathTray' -Force -ErrorAction SilentlyContinue
}
catch { }

$firefoxNativeHostArtifacts = @(
    "$OpenPathRoot\browser-extension\firefox\native\OpenPath-NativeHost.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\OpenPath-NativeHost.cmd",
    # Compiled host and the build manifest/diagnostics.
    "$OpenPathRoot\browser-extension\firefox\native\OpenPath-NativeHost.exe",
    "$OpenPathRoot\browser-extension\firefox\native\OpenPath-NativeHost.manifest.json",
    "$OpenPathRoot\browser-extension\firefox\native\OpenPath-NativeHost.build.json",
    # Staged prebuilt channels: Rust prebuilt and signed host (the recursive
    # native-host removal below covers them too; kept explicit so a layout
    # change cannot leave a stale binary behind).
    "$OpenPathRoot\native-host\prebuilt\OpenPath-NativeHost.exe",
    "$OpenPathRoot\native-host\prebuilt\OpenPath-NativeHost.prebuilt.json",
    "$OpenPathRoot\native-host\signed\OpenPath-NativeHost.exe",
    "$OpenPathRoot\native-host\signed\OpenPath-NativeHost.signing.json",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.State.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Protocol.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Actions.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Actions.Bootstrap.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Actions.Shared.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Actions.RuntimeDependency.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Actions.CaptivePortal.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\NativeHost.Actions.MessageDispatch.ps1",
    "$OpenPathRoot\browser-extension\firefox\native\whitelist_native_host.json",
    "$OpenPathRoot\browser-extension\firefox\native\native-state.json",
    "$OpenPathRoot\browser-extension\firefox\native\whitelist.txt"
)
foreach ($artifactPath in $firefoxNativeHostArtifacts) {
    if (Test-Path $artifactPath) {
        Remove-Item $artifactPath -Force -ErrorAction SilentlyContinue
    }
}

# Phase 5: the compiled-host source directory in the install root.
Remove-Item (Join-Path $OpenPathRoot 'native-host') -Recurse -Force -ErrorAction SilentlyContinue

# Phase 8: the offline payload manifest kept for the signed-host anchor.
Remove-Item (Join-Path $OpenPathRoot 'payload-manifest.json') -Force -ErrorAction SilentlyContinue

# Chrome/Edge registry
$regPaths = @(Get-OpenPathChromiumFallbackPolicyRegistryPaths)
if (-not $browserPolicyRemovedViaStore) {
    Remove-OpenPathUninstallFirefoxHardeningValues
    if (-not $windowsInstallerPolicyRemovedViaStore) {
        Remove-OpenPathUninstallWindowsInstallerHardeningValues
    }
    foreach ($path in $regPaths) {
        Remove-RegistryKeyIfPresent -RegistryPath $path
    }
}
if ($script:OpenPathBrowserPolicyIssues -gt 0) {
    Write-Host "  Browser policies removed with warnings (see above)" -ForegroundColor Yellow
}
else {
    Write-Host "  Browser policies removed" -ForegroundColor Green
}

# Step 5: Remove the DNS engines (the active one already stopped in step 2). openpathd is
# inside the install root and restarts when killed, so its service goes before the files.
Write-Host "[5/6] Removing the DNS services..." -ForegroundColor Yellow
$agentService = Get-OpenPathUninstallDnsEngineService -Engine 'openpathd'
$acrylicService = Get-OpenPathUninstallDnsEngineService -Engine 'acrylic'
if ($openNetworkFailures.Count -gt 0) {
    # Only reachable without a network check (manual uninstall, or an agent already retired
    # by an earlier attempt): the DNS restore or the firewall teardown did not complete, an
    # adapter may still point at the local resolver, and removing the engine could leave the
    # PC without any working resolver. Step 2 kept it running; the retry removes it.
    if ($agentService) {
        Write-Host "  openpathd kept installed because the network could not be fully opened" -ForegroundColor Yellow
    }
    if ($acrylicService) {
        Write-Host "  Acrylic kept installed because the network could not be fully opened" -ForegroundColor Yellow
    }
}
else {
    if ($agentService) {
        $agentRemoval = Remove-OpenPathAgentService
        if ($agentRemoval.Success) {
            Write-Host "  openpathd stopped and removed" -ForegroundColor Green
            # A record that names a removed service must not outlive it in a kept folder.
            try {
                Remove-OpenPathDnsEngineRecord -OpenPathRoot $OpenPathRoot
            }
            catch {
                Write-Host "  WARNING: Could not remove the DNS engine record: $_" -ForegroundColor Yellow
            }
        }
        else {
            # Its binary is in the install root: the root has to stay with it.
            Add-OpenPathUninstallCriticalFailure "The openpathd service could not be deleted: $($agentRemoval.Detail)"
        }
    }
    if ($acrylicService) {
        if (-not $KeepAcrylic) {
            # Do not invoke AcrylicService.exe /UNINSTALL: it only unregisters the SCM
            # service and can block for minutes; remove the registration directly.
            $acrylicRemoval = Remove-OpenPathAcrylicService -ServiceName $acrylicService.Name
            if ($acrylicRemoval.Success) {
                Write-Host "  Acrylic stopped and uninstalled" -ForegroundColor Green
            }
            else {
                Write-Host "  Acrylic service could not be deleted: $($acrylicRemoval.Detail)" -ForegroundColor Yellow
            }
        }
        else {
            Stop-OpenPathServiceBounded -ServiceName $acrylicService.Name | Out-Null
            # A machine that switched engines has it disabled: hand it back able to start.
            if ([string]$acrylicService.StartType -eq 'Disabled') {
                Set-Service -Name $acrylicService.Name -StartupType Automatic -ErrorAction SilentlyContinue
            }
            Write-Host "  Acrylic stopped (kept installed)" -ForegroundColor Green
        }
    }
}
if (-not $acrylicService) {
    Write-Host "  Acrylic not found" -ForegroundColor Yellow
}

# Step 6: Remove whitelist files
Write-Host "[6/6] Removing files..." -ForegroundColor Yellow
$criticalFailures = @($script:OpenPathUninstallCriticalFailures)
if ($criticalFailures.Count -gt 0) {
    # Keep the install root: a retry needs its modules, DNS snapshot and firewall
    # state, and deleting it would also destroy the uninstaller's own inputs.
    Write-Host "  Install root kept because the removal above did not complete" -ForegroundColor Yellow
}
elseif (Test-Path $OpenPathRoot) {
    # Catch anything started from the install root since Step 1 before the
    # files are deleted.
    Stop-OpenPathRootedProcess
    Exit-OpenPathUninstallUpdateLock -Mutex $uninstallUpdateLock
    Remove-OpenPathUninstallDnsFailureArtifacts

    try {
        if ($KeepLogs) {
            Remove-OpenPathInstallRoot -KeepLogs
            Write-Host "  Files removed (logs preserved)" -ForegroundColor Green
        }
        else {
            Remove-OpenPathInstallRoot
            Write-Host "  Files removed" -ForegroundColor Green
        }
    }
    catch {
        $uninstallLeftovers += "Install root could not be removed: $_"
    }
}

if ($criticalFailures.Count -gt 0 -or $uninstallLeftovers.Count -gt 0) {
    Exit-OpenPathUninstallUpdateLock -Mutex $uninstallUpdateLock
    Write-Host ""
    Write-Host "UNINSTALL INCOMPLETE:" -ForegroundColor Red
    foreach ($failure in @($criticalFailures) + @($uninstallLeftovers)) {
        Write-Host "  $failure" -ForegroundColor Red
    }
    if ($criticalFailures.Count -gt 0) {
        # The install root (and this script) is still there: fix the cause and re-run.
        Write-Host "The install root was kept. Fix the cause above and run this uninstaller again; it is safe to re-run." -ForegroundColor Red
        exit 1
    }
    # The install root (and this script) is already gone, so re-running is not
    # an option: name the manual fix instead.
    Write-Host "Remove them manually: Remove-LocalGroup -Name 'OpenPath-Restricted', and delete the 'OpenPath non-admin app control*' rules with secpol.msc or Set-AppLockerPolicy." -ForegroundColor Red
    if ($Decommission) { exit 2 }
    exit 1
}

Write-Host ""
Write-Host "============================================" -ForegroundColor Green
Write-Host "  UNINSTALL COMPLETED" -ForegroundColor Green
Write-Host "============================================" -ForegroundColor Green
Write-Host ""
Write-Host "The system has been restored to its original state."
Write-Host "A restart may be required to apply all changes."
Write-Host ""

# Release the watchdog/whitelist serialization mutex on every path that reached
# the end (the install root may already be absent, so the Step 6 release is not
# guaranteed to run). Releasing twice is harmless.
Exit-OpenPathUninstallUpdateLock -Mutex $uninstallUpdateLock

# Report success explicitly: without this the process exit code is inherited
# from the last native command (for example sc.exe deleting an already absent
# service), which made a successful uninstall look like a failure.
exit 0
