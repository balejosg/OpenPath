# Which DNS engine is active, how to talk to the openpathd service, and the DNS
# operations callers use without naming an engine.
#
# The engine record is read on every call: resident processes live for days and
# outlive an engine switch.

# The resident worker script dot-sources this file alone, before any module.
if ($PSScriptRoot) {
    if (-not (Get-Command -Name 'Get-OpenPathCapabilityStorageRoot' -ErrorAction SilentlyContinue)) {
        . (Join-Path $PSScriptRoot 'CapabilityStorage.ps1')
    }
    if (-not (Get-Command -Name 'Resolve-OpenPathWindowsRoot' -ErrorAction SilentlyContinue)) {
        . (Join-Path $PSScriptRoot 'WindowsRoot.ps1')
    }
}

$script:OpenPathAgentServiceName = 'OpenPathAgentSvc'
$script:OpenPathAgentServicePipeName = 'OpenPathAgentControl'
# The inputs of INPUTS in openpathd's policy_loader.rs, minus the runtime
# dependency overlay: the service rewrites that one when it seals it, so only
# its applied generation can confirm it.
$script:OpenPathAgentServiceInputs = @(
    'config.json',
    'whitelist.txt',
    'captive-portal-active.json',
    'stale-failsafe-state.json',
    'dns-failure-mode.json'
)

function ConvertTo-OpenPathIsoTimestamp {
    <#
    .SYNOPSIS
    Normalizes a JSON timestamp to invariant ISO-8601, including PowerShell 7 DateTime coercion.
    #>
    param([AllowNull()][object]$Value)

    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime().ToString('o') }
    return [string]$Value
}

function Get-OpenPathAgentServiceDataPath {
    # path of one file in the agent data directory
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$OpenPathRoot = ''
    )

    $dataRoot = Get-OpenPathCapabilityStorageRoot -OpenPathRoot (Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot)
    return [System.IO.Path]::Combine($dataRoot, $Name)
}

function Read-OpenPathAgentServiceFile {
    # bytes of a data file, $null when absent; throws when it exists but cannot be read
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [System.IO.File]::Exists($Path)) { return $null }

    # Delete sharing: these files are replaced by rename while they are read.
    $stream = [System.IO.FileStream]::new(
        $Path,
        [System.IO.FileMode]::Open,
        [System.IO.FileAccess]::Read,
        [System.IO.FileShare]'ReadWrite, Delete')
    try {
        $buffer = [System.IO.MemoryStream]::new()
        $stream.CopyTo($buffer)
        return , $buffer.ToArray()
    }
    finally {
        $stream.Dispose()
    }
}

function ConvertFrom-OpenPathAgentServiceJson {
    # the JSON object in a file's bytes, or $null; as strict as the service: UTF-8, optional BOM, object root
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)

    try {
        $text = [System.Text.UTF8Encoding]::new($false, $true).GetString($Bytes)
        if ($text.Length -gt 0 -and $text[0] -eq [char]0xFEFF) { $text = $text.Substring(1) }
        # ConvertFrom-Json would unwrap a one-element array into its object.
        if (-not $text.TrimStart([char[]]" `t`r`n").StartsWith('{')) { return $null }
        return ($text | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function Read-OpenPathAgentServiceJson {
    # the JSON object in a data file, or $null
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $bytes = Read-OpenPathAgentServiceFile -Path $Path
    }
    catch {
        return $null
    }
    if ($null -eq $bytes) { return $null }
    return (ConvertFrom-OpenPathAgentServiceJson -Bytes $bytes)
}

function Get-OpenPathAgentServiceBytesHash {
    # lowercase SHA-256 of bytes already read
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha256.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $sha256.Dispose()
    }
}

function Get-OpenPathAgentServiceRecordValue {
    # value of a property whose name matches exactly, as the service reads keys
    param(
        [AllowNull()][object]$Record,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($null -eq $Record) { return $null }
    $property = $Record.PSObject.Properties[$Name]
    if (-not $property -or $property.Name -cne $Name) { return $null }
    # The comma keeps a one-element array from passing as its element.
    return , $property.Value
}

function Get-OpenPathDnsEngineState {
    <#
    .SYNOPSIS
    Reads data\dns-engine.json: which DNS engine is active and whether a switch is in progress.
    .DESCRIPTION
    A missing or unreadable record means acrylic + stable. Follows serves_dns() in
    openpathd: the service owns port 53 when activeEngine=openpathd or phase=switching.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    $record = Read-OpenPathAgentServiceJson -Path (Get-OpenPathAgentServiceDataPath -Name 'dns-engine.json' -OpenPathRoot $OpenPathRoot)

    $activeEngine = 'acrylic'
    $value = Get-OpenPathAgentServiceRecordValue -Record $record -Name 'activeEngine'
    if ($value -is [string] -and $value -ceq 'openpathd') { $activeEngine = 'openpathd' }

    $phase = 'stable'
    $value = Get-OpenPathAgentServiceRecordValue -Record $record -Name 'phase'
    if ($value -is [string] -and $value -ceq 'switching') { $phase = 'switching' }

    $lastFailure = $null
    $failure = Get-OpenPathAgentServiceRecordValue -Record $record -Name 'lastFailure'
    if ($failure -is [System.Management.Automation.PSCustomObject]) {
        $lastFailure = [pscustomobject]@{
            binarySha256 = [string](Get-OpenPathAgentServiceRecordValue -Record $failure -Name 'binarySha256')
            reason       = [string](Get-OpenPathAgentServiceRecordValue -Record $failure -Name 'reason')
            at           = ConvertTo-OpenPathIsoTimestamp -Value (Get-OpenPathAgentServiceRecordValue -Record $failure -Name 'at')
        }
    }

    return [pscustomobject]@{
        ActiveEngine        = $activeEngine
        Phase               = $phase
        BinarySha256        = Get-OpenPathAgentServiceRecordValue -Record $record -Name 'binarySha256'
        LastFailure         = $lastFailure
        RecordPresent       = ($null -ne $record)
        PreviousSha256      = [string](Get-OpenPathAgentServiceRecordValue -Record $record -Name 'previousSha256')
        PostponedSince      = ConvertTo-OpenPathIsoTimestamp -Value (Get-OpenPathAgentServiceRecordValue -Record $record -Name 'postponedSince')
        PostponedReportedAt = ConvertTo-OpenPathIsoTimestamp -Value (Get-OpenPathAgentServiceRecordValue -Record $record -Name 'postponedReportedAt')
    }
}

function Test-OpenPathRuntimeDependencyWorkerWanted {
    <#
    .SYNOPSIS
    Whether the resident PowerShell worker has to run: openpathd does its job, and a
    switch must not have two processes on the queue.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$OpenPathRoot = '')

    $engine = Get-OpenPathDnsEngineState -OpenPathRoot $OpenPathRoot
    return ($engine.ActiveEngine -eq 'acrylic' -and $engine.Phase -eq 'stable')
}

function Get-OpenPathAgentServiceState {
    <#
    .SYNOPSIS
    Returns the state published by a running openpathd, or $null.
    .DESCRIPTION
    A stopped service leaves its file behind with hashes that may still match, so the
    file counts only while its pid is a live process named openpathd.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    $state = Read-OpenPathAgentServiceJson -Path (Get-OpenPathAgentServiceDataPath -Name 'openpathd-state.json' -OpenPathRoot $OpenPathRoot)
    if ($null -eq $state -or -not $state.PSObject.Properties['pid']) { return $null }

    try {
        $process = Get-Process -Id ([int]$state.pid) -ErrorAction Stop
    }
    catch {
        return $null
    }
    if (-not $process -or [string]$process.ProcessName -ne 'openpathd') { return $null }
    return $state
}

function Send-OpenPathAgentServiceReload {
    <#
    .SYNOPSIS
    Asks openpathd to reload its DNS inputs. The pipe never answers.
    .DESCRIPTION
    TimeoutMs limits the connection and the write. Any program can take the pipe
    name while openpathd is down, and one that never reads would hold the caller.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([int]$TimeoutMs = 50)

    $pipe = $null
    try {
        $pipe = [System.IO.Pipes.NamedPipeClientStream]::new(
            '.',
            $script:OpenPathAgentServicePipeName,
            [System.IO.Pipes.PipeDirection]::Out,
            [System.IO.Pipes.PipeOptions]::Asynchronous)
        $pipe.Connect($TimeoutMs)
        $line = [System.Text.UTF8Encoding]::new($false).GetBytes('{"event":"reload-dns"}' + "`n")
        return $pipe.WriteAsync($line, 0, $line.Length).Wait($TimeoutMs)
    }
    catch {
        return $false
    }
    finally {
        if ($pipe) { $pipe.Dispose() }
    }
}

function Get-OpenPathAgentServicePolicyCheck {
    # one comparison of the published state with the inputs on disk
    param(
        [AllowEmptyCollection()][string[]]$InputName,
        [long]$OverlayGeneration,
        [string]$OpenPathRoot = ''
    )

    $pending = [pscustomobject]@{ Confirmed = $false; Reason = '' }
    $state = Get-OpenPathAgentServiceState -OpenPathRoot $OpenPathRoot
    if ($null -eq $state) {
        $pending.Reason = 'service-state-unavailable'
        return $pending
    }
    if (-not [bool]$state.dnsListening) {
        $pending.Reason = 'dns-not-listening'
        return $pending
    }

    $applied = $state.appliedInputs
    $rejected = @($state.rejectedInputs)
    $rejectedNames = @()
    $staleNames = @()
    foreach ($name in $InputName) {
        if ($rejected -contains $name) {
            $rejectedNames += $name
            continue
        }
        $diskHash = ''
        try {
            $bytes = Read-OpenPathAgentServiceFile -Path (Get-OpenPathAgentServiceDataPath -Name $name -OpenPathRoot $OpenPathRoot)
            if ($null -ne $bytes) { $diskHash = Get-OpenPathAgentServiceBytesHash -Bytes $bytes }
        }
        catch {
            $diskHash = 'unreadable'
        }
        $property = if ($applied) { $applied.PSObject.Properties[$name] } else { $null }
        $appliedHash = if ($property) { [string]$property.Value } else { '' }
        if (-not $applied -or $diskHash -ne $appliedHash) { $staleNames += $name }
    }

    $overlayPending = [long]$state.appliedOverlayGeneration -lt $OverlayGeneration
    $reasons = @()
    if ($rejectedNames.Count -gt 0) { $reasons += "rejected-input:$($rejectedNames -join ',')" }
    if ($staleNames.Count -gt 0) { $reasons += "stale-input:$($staleNames -join ',')" }
    if ($overlayPending) { $reasons += 'overlay-not-applied' }

    if ($reasons.Count -eq 0) {
        return [pscustomobject]@{ Confirmed = $true; Reason = 'confirmed' }
    }
    $pending.Reason = $reasons -join '; '
    return $pending
}

function Wait-OpenPathAgentServicePolicy {
    <#
    .SYNOPSIS
    Waits until openpathd reports that it serves the inputs that are on disk.
    .DESCRIPTION
    A rejected input does not end the wait: the published rejection may be about the
    previous content of a file that has just been corrected.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('config.json', 'whitelist.txt', 'captive-portal-active.json', 'stale-failsafe-state.json', 'dns-failure-mode.json')]
        [string[]]$InputName = $script:OpenPathAgentServiceInputs,

        [long]$OverlayGeneration = 0,

        [int]$TimeoutMs = 2000,

        [string]$OpenPathRoot = ''
    )

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $check = Get-OpenPathAgentServicePolicyCheck -InputName $InputName -OverlayGeneration $OverlayGeneration -OpenPathRoot $OpenPathRoot
        if ($check.Confirmed -or $stopwatch.ElapsedMilliseconds -ge $TimeoutMs) {
            return [pscustomobject]@{
                Confirmed = $check.Confirmed
                Reason    = $check.Reason
                ElapsedMs = $stopwatch.ElapsedMilliseconds
            }
        }
        Start-Sleep -Milliseconds ([Math]::Max(1, [Math]::Min(50, $TimeoutMs - $stopwatch.ElapsedMilliseconds)))
    }
}

function Invoke-OpenPathAgentServicePolicyReload {
    <#
    .SYNOPSIS
    Sends the reload request and waits for openpathd to confirm the policy.
    #>
    [CmdletBinding()]
    param(
        [string[]]$InputName,
        [long]$OverlayGeneration,
        [int]$TimeoutMs,
        [string]$OpenPathRoot
    )

    # The service also watches the files, so an unreachable pipe still waits.
    $sent = Send-OpenPathAgentServiceReload
    $result = Wait-OpenPathAgentServicePolicy @PSBoundParameters
    if (-not $result.Confirmed) {
        Write-OpenPathLog "openpathd did not confirm the DNS policy reason=$($result.Reason) pipeReached=$sent ms=$($result.ElapsedMs)" -Level WARN
    }
    elseif ($result.ElapsedMs -gt 500) {
        Write-OpenPathLog "openpathd confirmed the DNS policy slowly ms=$($result.ElapsedMs)"
    }
    return $result
}

function Invoke-OpenPathDnsQuery {
    <#
    .SYNOPSIS
    Sends one query over UDP and returns the response code and answer count, or $null.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Server = '127.0.0.1',
        [int]$Port = 53,
        [int]$TimeoutSeconds = 3,
        [ValidateRange(1, 65535)][int]$QueryType = 1
    )

    $udp = $null
    try {
        $bytes = New-Object System.Collections.Generic.List[byte]
        # DNS header: id 0x4F50, flags RD=1, QDCOUNT=1, AN/NS/AR=0.
        $bytes.AddRange([byte[]]@(0x4F, 0x50, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00))
        foreach ($label in @($Name -split '\.')) {
            $bytes.Add([byte]$label.Length)
            $bytes.AddRange([System.Text.Encoding]::ASCII.GetBytes($label))
        }
        $bytes.Add(0x00)
        $bytes.AddRange([byte[]]@(($QueryType -shr 8), ($QueryType -band 0xFF), 0x00, 0x01))  # QTYPE, QCLASS IN

        $udp = [System.Net.Sockets.UdpClient]::new()
        $udp.Client.ReceiveTimeout = [Math]::Max(1, $TimeoutSeconds) * 1000
        $udp.Connect($Server, [int]$Port)
        $null = $udp.Send($bytes.ToArray(), $bytes.Count)
        $remote = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
        $reply = $udp.Receive([ref]$remote)
        if ($reply.Length -lt 12 -or $reply[0] -ne 0x4F -or $reply[1] -ne 0x50) { return $null }
        return [pscustomobject]@{
            Rcode   = $reply[3] -band 0x0F
            Answers = ([int]$reply[6] -shl 8) -bor [int]$reply[7]
        }
    }
    catch {
        return $null
    }
    finally {
        if ($udp) { $udp.Dispose() }
    }
}

function Test-OpenPathDnsControlQuery {
    <#
    .SYNOPSIS
        Sends one local UDP DNS query to the engine and reports whether it answered.
    .DESCRIPTION
        A DNS response - any rcode - proves the engine is accepting and processing
        control traffic; a stopped service (no listener) or a wedged process (no
        answer within the timeout) fails. Only used to decide whether a restart is
        needed, never as a resolution health gate: on a network with no reachable
        upstream Acrylic can exceed the timeout and is then restarted, which stays
        harmless because the restart is idempotent. Non-Windows platforms report
        responsive (the agent does not run there; decisions are exercised through
        test seams).
    #>
    [CmdletBinding()]
    param(
        [int]$TimeoutSeconds = 3,
        [string]$Server = '127.0.0.1',
        [int]$Port = 53
    )

    if ([System.Environment]::OSVersion.Platform -ne 'Win32NT') { return $true }

    return ($null -ne (Invoke-OpenPathDnsQuery -Name 'openpath-control.local' -Server $Server -Port $Port -TimeoutSeconds $TimeoutSeconds))
}

function Set-OpenPathServiceAutomaticStart {
    # sets a service to start at boot; compares the StartType enum, never localized text
    param(
        [AllowNull()][object]$Service,
        [Parameter(Mandatory = $true)][string]$Label
    )

    try {
        if (-not $Service) { return $false }
        if (([string]$Service.StartType) -eq 'Automatic') { return $true }

        $previousStartType = [string]$Service.StartType
        Set-Service -Name $Service.Name -StartupType Automatic -ErrorAction Stop
        Write-OpenPathLog "$Label start type changed from $previousStartType to Automatic"
        return $true
    }
    catch {
        Write-OpenPathLog "Failed to set $Label to start automatically: $_" -Level WARN
        return $false
    }
}

function Get-OpenPathDnsEngineService {
    <#
    .SYNOPSIS
    Returns the service object of the active DNS engine, or $null.
    #>
    [CmdletBinding()]
    param()

    if ((Get-OpenPathDnsEngineState).ActiveEngine -ne 'openpathd') { return (Get-AcrylicService) }
    return (Get-Service -Name $script:OpenPathAgentServiceName -ErrorAction SilentlyContinue)
}

function Test-OpenPathDnsEngineSwitching {
    # true, with a warning, while only the switch itself may start, stop or restart an engine
    param(
        [Parameter(Mandatory = $true)][object]$EngineState,
        [Parameter(Mandatory = $true)][string]$Operation
    )

    if ($EngineState.Phase -ne 'switching') { return $false }
    Write-OpenPathLog "DNS engine $Operation skipped reason=engine-switching" -Level WARN
    return $true
}

function Start-OpenPathAgentService {
    # starts openpathd if needed and waits until it runs and answers the control query
    param([int]$TimeoutSeconds = 20)

    try {
        $service = Get-Service -Name $script:OpenPathAgentServiceName -ErrorAction SilentlyContinue
        if (-not $service) {
            Write-OpenPathLog 'The openpathd service is not registered' -Level WARN
            return $false
        }

        $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        if ([string]$service.Status -ne 'Running') {
            if ($service.PSObject.Methods.Name -contains 'Start') {
                # Start-Service waits without limit for a service that stays starting.
                try { $service.Start() }
                catch {
                    # The service manager may have restarted it first.
                    $service = Get-Service -Name $script:OpenPathAgentServiceName -ErrorAction Stop
                    if ([string]$service.Status -notin 'Running', 'StartPending') { throw }
                }
            }
            else {
                Start-Service -Name $service.Name -ErrorAction Stop
            }
            $service = Wait-AcrylicServiceStatus -Name $service.Name -Status 'Running' -TimeoutSeconds $TimeoutSeconds
        }
        if (-not $service -or [string]$service.Status -ne 'Running') {
            Write-OpenPathLog 'The openpathd service did not reach Running' -Level WARN
            return $false
        }

        while (-not (Test-OpenPathDnsControlQuery -TimeoutSeconds 1)) {
            if ([DateTime]::UtcNow -ge $deadline) {
                Write-OpenPathLog 'openpathd is running but does not answer the control query' -Level WARN
                return $false
            }
            Start-Sleep -Milliseconds 100
        }
        return $true
    }
    catch {
        Write-OpenPathLog "Failed to start the openpathd service: $_" -Level WARN
        return $false
    }
}

function Stop-OpenPathAgentService {
    <#
    .SYNOPSIS
    Stops openpathd, ending its process if it hangs. Returns whether it stopped.
    .DESCRIPTION
    Stop-Service without -NoWait, and Restart-Service, wait without limit for a service
    that stays stopping. The callers hold the update locks, so that would also keep the
    watchdog from repairing DNS.
    #>
    [CmdletBinding()]
    param([int]$TimeoutSeconds = 20)

    $name = $script:OpenPathAgentServiceName
    $service = Get-Service -Name $name -ErrorAction SilentlyContinue
    if (-not $service -or [string]$service.Status -eq 'Stopped') { return $true }

    foreach ($attempt in 1..2) {
        try {
            Stop-Service -Name $name -Force -NoWait -ErrorAction Stop
        }
        catch {
            # Also when it is already stopping.
            Write-OpenPathLog "openpathd did not take the stop request: $_" -Level WARN
        }
        $service = Wait-AcrylicServiceStatus -Name $name -Status 'Stopped' -TimeoutSeconds $TimeoutSeconds
        if (-not $service -or [string]$service.Status -eq 'Stopped') { return $true }
        if ($attempt -eq 2) { break }

        try {
            $processId = [int](Get-CimInstance -ClassName Win32_Service -Filter "Name = '$name'" -ErrorAction Stop).ProcessId
            if ($processId -le 0) { continue }
            Write-OpenPathLog "openpathd does not stop; ending its process pid=$processId" -Level WARN
            Stop-Process -Id $processId -Force -ErrorAction Stop
        }
        catch {
            Write-OpenPathLog "Could not end the openpathd process: $_" -Level WARN
            return $false
        }
        # The service manager takes this for a crash and restarts it within 5 seconds.
        Start-Sleep -Seconds 6
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if (-not $service -or [string]$service.Status -eq 'Stopped') { return $true }
    }
    return $false
}

function Restart-OpenPathAgentService {
    <#
    .SYNOPSIS
    Restarts the openpathd process. Returns whether it runs and answers afterwards.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$TimeoutSeconds = 20)

    if (-not $PSCmdlet.ShouldProcess('openpathd service', 'Restart')) { return $false }
    if (-not (Stop-OpenPathAgentService -TimeoutSeconds $TimeoutSeconds)) { return $false }
    return (Start-OpenPathAgentService -TimeoutSeconds $TimeoutSeconds)
}

function Update-OpenPathDnsPolicy {
    <#
    .SYNOPSIS
    Hands a new policy to the active DNS engine.
    .DESCRIPTION
    openpathd reads whitelist.txt and the state markers itself, so there is nothing to write.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$WhitelistedDomains,
        [string[]]$BlockedSubdomains = @()
    )

    if ((Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') { return $true }
    return (Update-AcrylicHost @PSBoundParameters)
}

function Restart-OpenPathDnsEngine {
    <#
    .SYNOPSIS
    Makes the active DNS engine serve the policy that is on disk.
    .DESCRIPTION
    openpathd reloads in place and is restarted, once, only when it does not answer the
    local control query: a policy it rejects would be rejected again after a restart.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [int]$TimeoutSeconds = 20,
        [switch]$SkipBatchFallback,
        [switch]$ContentChanged
    )

    $engine = Get-OpenPathDnsEngineState
    if (Test-OpenPathDnsEngineSwitching -EngineState $engine -Operation 'restart') { return $false }
    if ($engine.ActiveEngine -ne 'openpathd') { return (Restart-AcrylicService @PSBoundParameters) }
    if (-not $PSCmdlet.ShouldProcess('openpathd service', 'Restart')) { return $false }

    # By name: the record is not read again once the engine is chosen.
    $service = Get-Service -Name $script:OpenPathAgentServiceName -ErrorAction SilentlyContinue
    if (-not $service) {
        Write-OpenPathLog 'The openpathd service is not registered' -Level WARN
        return $false
    }
    if ([string]$service.Status -ne 'Running') {
        $null = Start-OpenPathAgentService -TimeoutSeconds $TimeoutSeconds
    }

    $reload = Invoke-OpenPathAgentServicePolicyReload
    if (Test-OpenPathDnsControlQuery) { return [bool]$reload.Confirmed }

    Write-OpenPathLog 'openpathd does not answer the control query; restarting it' -Level WARN
    if (-not (Restart-OpenPathAgentService -TimeoutSeconds $TimeoutSeconds)) { return $false }
    return [bool](Invoke-OpenPathAgentServicePolicyReload).Confirmed
}

function Start-OpenPathDnsEngine {
    <#
    .SYNOPSIS
    Starts the active DNS engine.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$TimeoutSeconds = 20)

    $engine = Get-OpenPathDnsEngineState
    if (Test-OpenPathDnsEngineSwitching -EngineState $engine -Operation 'start') { return $false }
    if ($engine.ActiveEngine -ne 'openpathd') { return (Start-AcrylicService) }
    if (-not $PSCmdlet.ShouldProcess('openpathd service', 'Start')) { return $false }
    return (Start-OpenPathAgentService -TimeoutSeconds $TimeoutSeconds)
}

function Stop-OpenPathDnsEngine {
    <#
    .SYNOPSIS
    Stops the active DNS engine. Returns whether it stopped.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([int]$TimeoutSeconds = 20)

    $engine = Get-OpenPathDnsEngineState
    if (Test-OpenPathDnsEngineSwitching -EngineState $engine -Operation 'stop') { return $false }
    if (-not $PSCmdlet.ShouldProcess('DNS engine service', 'Stop')) { return $false }
    if ($engine.ActiveEngine -ne 'openpathd') { return (Stop-AcrylicService) }
    return (Stop-OpenPathAgentService -TimeoutSeconds $TimeoutSeconds)
}

function Set-OpenPathDnsEngineAutoStart {
    <#
    .SYNOPSIS
    Makes the active DNS engine start automatically at boot.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $engine = Get-OpenPathDnsEngineState
    if (Test-OpenPathDnsEngineSwitching -EngineState $engine -Operation 'auto-start change') { return $false }
    if (-not $PSCmdlet.ShouldProcess('DNS engine service', 'Set start type to Automatic')) { return $false }
    if ($engine.ActiveEngine -ne 'openpathd') { return (Set-AcrylicServiceAutoStart) }
    $service = Get-Service -Name $script:OpenPathAgentServiceName -ErrorAction SilentlyContinue
    return (Set-OpenPathServiceAutomaticStart -Service $service -Label 'openpathd service')
}
