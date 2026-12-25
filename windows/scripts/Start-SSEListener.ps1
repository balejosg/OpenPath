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

#Requires -RunAsAdministrator
<#
.SYNOPSIS
    SSE listener daemon for instant rule updates on Windows
.DESCRIPTION
    Maintains a persistent connection to the API's Server-Sent Events (SSE)
    endpoint. When a whitelist rule change is detected, immediately triggers
    Update-OpenPath.ps1 to apply the new rules without waiting for the
    5-minute fallback timer.

    Reconnects automatically with exponential backoff on connection failure.
#>

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot '..\lib\internal\WindowsRoot.ps1')
$OpenPathRoot = Resolve-OpenPathWindowsRoot

# Repair a tree left mid-update before any module is imported.
try { & (Join-Path $OpenPathRoot 'scripts\Recover-OpenPathAgentUpdate.ps1') -OpenPathRoot $OpenPathRoot } catch { }

# Initialize standalone script session via the shared bootstrap helper.
Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force
Initialize-OpenPathScriptSession `
    -OpenPathRoot $OpenPathRoot `
    -RequiredCommands @(
    'Write-OpenPathLog',
    'Get-OpenPathConfig'
) `
    -ScriptName 'Start-SSEListener.ps1' | Out-Null
Import-Module "$OpenPathRoot\lib\Update.Runtime.psm1" -Force
Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $OpenPathRoot

# Load the SSE coalescer helper (pure, testable debounce logic).
. (Join-Path $OpenPathRoot 'lib\internal\Sse.Coalescer.ps1')

# =============================================================================
# Configuration
# =============================================================================

$script:SseCoalescerState = New-SseCoalescerState
$script:SseAgentUpdateCoalescerState = New-SseCoalescerState

function Get-SSEConfig {
    <#
    .SYNOPSIS
        Reads SSE configuration from config.json with defaults
    #>
    $config = Get-OpenPathConfig

    return @{
        WhitelistUrl    = $config.whitelistUrl
        ReconnectMin    = if ($config.PSObject.Properties['sseReconnectMin']) { $config.sseReconnectMin } else { 5 }
        ReconnectMax    = if ($config.PSObject.Properties['sseReconnectMax']) { $config.sseReconnectMax } else { 60 }
        UpdateCooldown  = Get-SseUpdateCooldownFromConfig -Config $config
    }
}

function Get-MachineToken {
    <#
    .SYNOPSIS
        Extracts machine token from the whitelist URL
    .DESCRIPTION
        URL format: https://server:3000/w/<TOKEN>/whitelist.txt
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$WhitelistUrl
    )

    if ($WhitelistUrl -match '/w/([^/]+)/') {
        return $Matches[1]
    }

    Write-OpenPathLog "Cannot extract machine token from whitelist URL" -Level ERROR
    throw "Invalid whitelist URL format - cannot extract machine token"
}

function Get-SSEUrl {
    <#
    .SYNOPSIS
        Derives the SSE endpoint URL from the whitelist URL (without token)
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$WhitelistUrl
    )

    # Extract base URL (scheme + host)
    if ($WhitelistUrl -match '^(https?://[^/]+)') {
        $baseUrl = $Matches[1]
    }
    else {
        throw "Cannot extract base URL from whitelist URL"
    }

    return "$baseUrl/api/machines/events"
}

# =============================================================================
# Update Trigger (delegates to Sse.Coalescer.ps1)
# =============================================================================

function Invoke-DebouncedUpdate {
    <#
    .SYNOPSIS
        Triggers an OpenPath update with cooldown debounce.
        Delegates to Invoke-SseCoalescerUpdate from Sse.Coalescer.ps1.
    #>
    param(
        [int]$CooldownSeconds = 10
    )

    # DeferAction: in-process deferred update - sleep the remaining cooldown
    # window then run the update cycle inline. This blocks the listener loop
    # for the remainder of the cooldown window, which is intentional: it
    # absorbs any burst of events without spawning detached processes.
    $deferAction = {
        param([int]$DelaySeconds, [scriptblock]$UpdateAction)
        Write-OpenPathLog "SSE: Queuing delayed update in ${DelaySeconds}s"
        Start-OpenPathSseUpdateProcess -DelaySeconds $DelaySeconds
    }

    $script:SseCoalescerState = Invoke-SseCoalescerUpdate `
        -State $script:SseCoalescerState `
        -UpdateAction { Start-OpenPathSseUpdateProcess } `
        -CooldownSeconds $CooldownSeconds `
        -DeferAction $deferAction
}

function Start-OpenPathSseUpdateProcess {
    <#
    .SYNOPSIS
        Runs an in-process OpenPath update cycle, optionally after a delay.
    #>
    param(
        [int]$DelaySeconds = 0
    )

    if ($DelaySeconds -gt 0) {
        Write-OpenPathLog "SSE: Waiting ${DelaySeconds}s before starting in-process OpenPath update"
        Start-Sleep -Seconds $DelaySeconds
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        Write-OpenPathLog "SSE: Starting in-process OpenPath update"
        # A cycle that turns the filter on holds the lock for over a minute. Skipping this
        # one would lose the change that triggered it, so wait well past the 45 s default.
        [int]$exitCode = Invoke-OpenPathUpdateCycle -OpenPathRoot $OpenPathRoot -TriggerSource SSE -LockWaitTimeoutSeconds 300
        $stopwatch.Stop()
        if ($exitCode -ne 0) {
            Write-OpenPathLog "SSE: In-process OpenPath update failed with exit code $exitCode after $($stopwatch.ElapsedMilliseconds)ms" -Level WARN
            return
        }
        Write-OpenPathLog "SSE: In-process OpenPath update completed in $($stopwatch.ElapsedMilliseconds)ms"
    }
    catch {
        $stopwatch.Stop()
        Write-OpenPathLog "SSE: In-process OpenPath update failed after $($stopwatch.ElapsedMilliseconds)ms: $_" -Level WARN
    }
}

function Get-OpenPathSseAgentUpdateJitterMilliseconds {
    <#
    .SYNOPSIS
        Returns a short jitter so a classroom does not start every update at once
    #>
    param([int]$MaximumMilliseconds = 5000)

    if ($MaximumMilliseconds -le 0) {
        return 0
    }
    return Get-Random -Minimum 0 -Maximum ($MaximumMilliseconds + 1)
}

function Start-OpenPathSseSelfUpdateProcess {
    <#
    .SYNOPSIS
        Runs a canary-only agent self-update, optionally after a delay.
    .DESCRIPTION
        The CLI runs in its own process and acts only on a canary machine: one
        served a canary manifest, or one whose installed build came from a
        canary release (so a retired release or a return to stable converges
        at once). Every other machine returns before any other work. Every file
        it downloads is pinned to the manifest build by the update code.
    #>
    param(
        [int]$DelaySeconds = 0,
        [switch]$Jitter,
        [int]$JitterMilliseconds = -1
    )

    if ($DelaySeconds -gt 0) {
        Write-OpenPathLog "SSE: Waiting ${DelaySeconds}s before starting canary self-update"
        Start-Sleep -Seconds $DelaySeconds
    }

    if ($Jitter -or $JitterMilliseconds -ge 0) {
        $jitterMilliseconds = if ($JitterMilliseconds -ge 0) {
            $JitterMilliseconds
        }
        else {
            Get-OpenPathSseAgentUpdateJitterMilliseconds
        }
        if ($jitterMilliseconds -gt 0) {
            Write-OpenPathLog "SSE: Waiting ${jitterMilliseconds}ms of update jitter"
            Start-Sleep -Milliseconds $jitterMilliseconds
        }
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    Write-OpenPathLog "SSE: Starting canary self-update check"
    $result = Invoke-SseCanarySelfUpdateProcess -OpenPathRoot $OpenPathRoot
    $stopwatch.Stop()
    if (-not $result.Success) {
        Write-OpenPathLog "SSE: Canary self-update check failed after $($stopwatch.ElapsedMilliseconds)ms: $($result.Message)" -Level WARN
        return
    }
    Write-OpenPathLog "SSE: Canary self-update check completed in $($stopwatch.ElapsedMilliseconds)ms"
}

function Invoke-DebouncedAgentUpdate {
    <#
    .SYNOPSIS
        Triggers one coalesced canary self-update for a burst of events.
    #>
    param(
        [int]$CooldownSeconds = 10
    )

    $deferAction = {
        param([int]$DelaySeconds, [scriptblock]$UpdateAction)
        Write-OpenPathLog "SSE: Queuing canary self-update in ${DelaySeconds}s"
        Start-OpenPathSseSelfUpdateProcess -DelaySeconds $DelaySeconds -Jitter
    }

    $script:SseAgentUpdateCoalescerState = Invoke-SseCoalescerUpdate `
        -State $script:SseAgentUpdateCoalescerState `
        -UpdateAction { Start-OpenPathSseSelfUpdateProcess -Jitter } `
        -CooldownSeconds $CooldownSeconds `
        -DeferAction $deferAction
}

# =============================================================================
# SSE Connection Loop
# =============================================================================

function Start-SSEConnection {
    <#
    .SYNOPSIS
        Maintains a persistent SSE connection with automatic reconnection
    #>
    $sseConfig = Get-SSEConfig

    if (-not $sseConfig.WhitelistUrl) {
        Write-OpenPathLog "SSE: No whitelist URL configured - cannot start SSE listener" -Level ERROR
        exit 1
    }

    $sseUrl = Get-SSEUrl -WhitelistUrl $sseConfig.WhitelistUrl
    $machineToken = Get-MachineToken -WhitelistUrl $sseConfig.WhitelistUrl
    $backoff = $sseConfig.ReconnectMin
    # Raised whenever there is no connection: rule changes published meanwhile (startup,
    # sleep, Wi-Fi down) were never delivered, so the next successful connect must catch
    # up explicitly. That includes the first one: the startup canary check runs before it
    # and can take minutes, and an approval given then would wait for the periodic cycle.
    $missedEventsPossible = $true
    # Canary releases need it only after a drop: the startup check covers the first connect.
    $reconnecting = $false

    Write-OpenPathLog "SSE listener starting (endpoint: $sseUrl)"

    while ($true) {
        Write-OpenPathLog "SSE: Connecting..."

        $client = $null
        $response = $null
        $stream = $null
        $reader = $null

        try {
            if (-not ('System.Net.Http.HttpClientHandler' -as [type])) {
                try {
                    Add-Type -AssemblyName 'System.Net.Http' -ErrorAction Stop
                }
                catch {
                    [void][System.Reflection.Assembly]::Load('System.Net.Http')
                }
            }

            # Use HttpClient for streaming SSE (Invoke-WebRequest buffers the whole response)
            $handler = [System.Net.Http.HttpClientHandler]::new()
            $client = [System.Net.Http.HttpClient]::new($handler)
            $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan

            $request = [System.Net.Http.HttpRequestMessage]::new(
                [System.Net.Http.HttpMethod]::Get,
                $sseUrl
            )
            $request.Headers.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new(
                "Bearer", $machineToken
            )
            $request.Headers.Accept.Add(
                [System.Net.Http.Headers.MediaTypeWithQualityHeaderValue]::new("text/event-stream")
            )

            # ResponseHeadersRead allows streaming without buffering the entire body
            $response = $client.SendAsync(
                $request,
                [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
            ).GetAwaiter().GetResult()

            $response.EnsureSuccessStatusCode()

            $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
            $reader = [System.IO.StreamReader]::new($stream)

            # Reset backoff on successful connection
            $backoff = $sseConfig.ReconnectMin

            while ($null -ne ($line = Read-SseStreamLine -Reader $reader)) {
                if (-not $line) { continue }

                # SSE format: "data: {json}"
                if ($line -match '^data:\s*(.+)$') {
                    $payload = $Matches[1]

                    if ($payload -match '"whitelist-changed"') {
                        Invoke-DebouncedUpdate -CooldownSeconds $sseConfig.UpdateCooldown
                    }
                    elseif ($payload -match '"agent-update-available"') {
                        Write-OpenPathLog "SSE: Canary agent update available"
                        Invoke-DebouncedAgentUpdate -CooldownSeconds $sseConfig.UpdateCooldown
                    }
                    elseif ($payload -match '"connected"') {
                        Write-OpenPathLog "SSE: Connected to API - listening for rule changes"
                        if ($missedEventsPossible) {
                            $missedEventsPossible = $false
                            Write-OpenPathLog "SSE: Changes may have been missed while disconnected - triggering catch-up update"
                            Invoke-DebouncedUpdate -CooldownSeconds $sseConfig.UpdateCooldown
                            if ($reconnecting) {
                                Invoke-DebouncedAgentUpdate -CooldownSeconds $sseConfig.UpdateCooldown
                            }
                        }
                    }
                }
            }
        }
        catch {
            Write-OpenPathLog "SSE: Connection error: $_" -Level WARN
        }
        finally {
            # Clean up resources
            if ($reader) { $reader.Dispose() }
            if ($stream) { $stream.Dispose() }
            if ($response) { $response.Dispose() }
            if ($client) { $client.Dispose() }
        }

        # Reconnect with exponential backoff
        $missedEventsPossible = $true
        $reconnecting = $true
        Write-OpenPathLog "SSE: Connection lost - reconnecting in ${backoff}s"
        Start-Sleep -Seconds $backoff

        $backoff = [Math]::Min($backoff * 2, $sseConfig.ReconnectMax)
    }
}

# =============================================================================
# Main
# =============================================================================

# A canary machine checks once at startup so a release published (or retired)
# while it was off is applied without waiting for the scheduled task. The CLI is
# canary-only: on every other machine it returns after the ring check.
Start-OpenPathSseSelfUpdateProcess

Start-SSEConnection
