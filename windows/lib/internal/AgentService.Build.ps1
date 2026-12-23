# The switch between the Acrylic and openpathd DNS engines, and whether the staged
# openpathd binary and the scripts that drive it may be trusted.
#
# Trust checks fail closed, and each file is read once: the bytes that are hashed
# are the bytes that are parsed.
#
# This file is the only owner of the switch: the DNS operations used by the rest of
# the agent refuse to start or restart an engine while the record says switching.

$script:OpenPathAgentServiceExecutableEntry = 'agent/prebuilt/openpathd.exe'
$script:OpenPathAgentServiceMetadataEntry = 'agent/prebuilt/openpathd.prebuilt.json'
$script:OpenPathAgentServiceScripts = @(
    'lib/internal/AgentService.Build.ps1',
    'lib/internal/DNS.AgentService.ps1'
)

# The engine this release wants. 'acrylic' makes the same step switch back.
$script:OpenPathDesiredDnsEngine = 'openpathd'
$script:OpenPathDnsEngineStartTimeoutSeconds = 20
$script:OpenPathDnsEngineRetryHours = 24
$script:OpenPathDnsEngineWorkerTask = 'OpenPath-RuntimeDependencyWorker'
# .invalid is reserved: nothing above this name can be in a whitelist.
$script:OpenPathDnsEngineUnlistedName = 'openpath-health-unlisted.invalid'

function Get-OpenPathAgentServiceFileHash {
    # hash of an installed file, '' when absent; throws when it cannot be read
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    $bytes = Read-OpenPathAgentServiceFile -Path ([System.IO.Path]::Combine($OpenPathRoot, $RelativePath))
    if ($null -eq $bytes) { return '' }
    return (Get-OpenPathAgentServiceBytesHash -Bytes $bytes)
}

function Get-OpenPathAgentServiceManifestHash {
    # the hash a payload or update manifest declares for a path: $null without an entry, '' when entries disagree
    param(
        [AllowNull()][object]$Entries,
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    $hashes = @(foreach ($entry in @($Entries)) {
            $path = [string](Get-OpenPathAgentServiceRecordValue -Record $entry -Name 'path')
            if (($path -replace '\\', '/') -ne $RelativePath) { continue }
            ([string](Get-OpenPathAgentServiceRecordValue -Record $entry -Name 'sha256')).Trim().ToLowerInvariant()
        })
    if ($hashes.Count -eq 0) { return $null }
    $distinct = @($hashes | Sort-Object -Unique)
    if ($distinct.Count -ne 1) { return '' }
    return $distinct[0]
}

function Get-OpenPathAgentServiceUpdateManifestPath {
    # manifest.json of every retained self-update run, newest first; throws when the backups cannot be listed
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $backupsRoot = Get-OpenPathAgentUpdateBackupsRoot -OpenPathRoot $OpenPathRoot
    try {
        $runs = @(Get-ChildItem -LiteralPath $backupsRoot -Directory -Force -ErrorAction Stop)
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        return @()
    }

    # The run name starts with its UTC creation time.
    return @($runs |
            Where-Object { $_.Name -like 'run-*' } |
            Sort-Object -Property Name -Descending |
            ForEach-Object { [System.IO.Path]::Combine($_.FullName, 'manifest.json') } |
            Where-Object { Test-Path -LiteralPath $_ })
}

function Find-OpenPathAgentServiceUpdateManifest {
    # the newest update manifest of the installed openpathd build, or $null; a rolled-back run leaves a newer one
    param(
        [AllowEmptyCollection()][string[]]$ManifestPath = @(),
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ExecutableSha256,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$MetadataSha256
    )

    if (-not $ExecutableSha256 -or -not $MetadataSha256) { return $null }
    foreach ($path in $ManifestPath) {
        $files = Get-OpenPathAgentServiceRecordValue -Record (Read-OpenPathAgentServiceJson -Path $path) -Name 'files'
        if ((Get-OpenPathAgentServiceManifestHash -Entries $files -RelativePath $script:OpenPathAgentServiceExecutableEntry) -eq $ExecutableSha256 -and
            (Get-OpenPathAgentServiceManifestHash -Entries $files -RelativePath $script:OpenPathAgentServiceMetadataEntry) -eq $MetadataSha256) {
            return [pscustomobject]@{ Files = $files }
        }
    }
    return $null
}

function Test-OpenPathAgentServicePayloadAnchor {
    # true when the offline payload manifest vouches for exactly this staged pair
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ExecutableSha256,
        [Parameter(Mandatory = $true)][string]$MetadataSha256,
        [Parameter(Mandatory = $true)][string]$SourceSha256
    )

    $payload = Read-OpenPathAgentServiceJson -Path $Path
    $declared = Get-OpenPathAgentServiceRecordValue -Record $payload -Name 'agentServicePrebuilt'
    if ($null -ne $declared -and -not [bool]$declared) { return $false }
    $source = [string](Get-OpenPathAgentServiceRecordValue -Record $payload -Name 'agentServicePrebuiltSourceSha256')
    if ($source -and $source -ne $SourceSha256) { return $false }

    $entries = Get-OpenPathAgentServiceRecordValue -Record $payload -Name 'payloads'
    if ((Get-OpenPathAgentServiceManifestHash -Entries $entries -RelativePath $script:OpenPathAgentServiceExecutableEntry) -ne $ExecutableSha256) {
        return $false
    }
    $metadataEntry = Get-OpenPathAgentServiceManifestHash -Entries $entries -RelativePath $script:OpenPathAgentServiceMetadataEntry
    return ($null -eq $metadataEntry -or $metadataEntry -eq $MetadataSha256)
}

function Get-OpenPathAgentServiceCandidate {
    <#
    .SYNOPSIS
    Reports whether the staged agent\prebuilt\openpathd.exe may run.
    .DESCRIPTION
    The executable must match its prebuilt metadata and an anchor. The first anchor
    that applies: the offline payload manifest; the manifest kept by the self-update
    that installed the pair; on a fresh online install, which has neither, the
    metadata itself. A caller that copies the binary must compare the copy with Sha256.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    $root = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
    $candidate = [ordered]@{
        Found          = $false
        Verified       = $false
        ExecutablePath = ''
        Sha256         = ''
        Version        = ''
        AnchorSource   = ''
        Reason         = 'agent-service-binary-missing'
    }
    $executablePath = [System.IO.Path]::Combine($root, 'agent', 'prebuilt', 'openpathd.exe')
    if (-not [System.IO.File]::Exists($executablePath)) { return [pscustomobject]$candidate }
    $candidate.Found = $true
    $candidate.ExecutablePath = $executablePath

    try {
        $candidate.Sha256 = Get-OpenPathAgentServiceFileHash -OpenPathRoot $root -RelativePath $script:OpenPathAgentServiceExecutableEntry
    }
    catch {
        $candidate.Sha256 = ''
    }
    if (-not $candidate.Sha256) {
        $candidate.Reason = 'agent-service-binary-unreadable'
        return [pscustomobject]$candidate
    }

    $metadataBytes = $null
    try {
        $metadataBytes = Read-OpenPathAgentServiceFile -Path ([System.IO.Path]::Combine($root, $script:OpenPathAgentServiceMetadataEntry))
    }
    catch {
        $candidate.Reason = 'agent-service-metadata-unreadable'
        return [pscustomobject]$candidate
    }
    if ($null -eq $metadataBytes) {
        $candidate.Reason = 'agent-service-metadata-missing'
        return [pscustomobject]$candidate
    }
    $metadata = ConvertFrom-OpenPathAgentServiceJson -Bytes $metadataBytes
    if ($null -eq $metadata) {
        $candidate.Reason = 'agent-service-metadata-unreadable'
        return [pscustomobject]$candidate
    }
    $schemaVersion = Get-OpenPathAgentServiceRecordValue -Record $metadata -Name 'schemaVersion'
    if (-not ($schemaVersion -is [int] -or $schemaVersion -is [long]) -or $schemaVersion -ne 1) {
        $candidate.Reason = 'agent-service-metadata-schema-invalid'
        return [pscustomobject]$candidate
    }
    $sourceSha256 = ([string](Get-OpenPathAgentServiceRecordValue -Record $metadata -Name 'sourceSha256')).Trim().ToLowerInvariant()
    $executableSha256 = ([string](Get-OpenPathAgentServiceRecordValue -Record $metadata -Name 'executableSha256')).Trim().ToLowerInvariant()
    $version = [string](Get-OpenPathAgentServiceRecordValue -Record $metadata -Name 'version')
    if ($sourceSha256 -notmatch '^[0-9a-f]{64}$' -or $executableSha256 -notmatch '^[0-9a-f]{64}$' -or -not $version) {
        $candidate.Reason = 'agent-service-metadata-incomplete'
        return [pscustomobject]$candidate
    }
    $candidate.Version = $version
    if ($executableSha256 -ne $candidate.Sha256) {
        $candidate.Reason = 'agent-service-sha256-mismatch'
        return [pscustomobject]$candidate
    }

    $metadataSha256 = Get-OpenPathAgentServiceBytesHash -Bytes $metadataBytes
    $payloadManifestPath = [System.IO.Path]::Combine($root, 'payload-manifest.json')
    $payloadManifestPresent = Test-Path -LiteralPath $payloadManifestPath
    if ($payloadManifestPresent -and (Test-OpenPathAgentServicePayloadAnchor -Path $payloadManifestPath `
                -ExecutableSha256 $candidate.Sha256 -MetadataSha256 $metadataSha256 -SourceSha256 $sourceSha256)) {
        $candidate.AnchorSource = 'payload-manifest'
    }
    else {
        try {
            $manifestPaths = @(Get-OpenPathAgentServiceUpdateManifestPath -OpenPathRoot $root)
            $update = Find-OpenPathAgentServiceUpdateManifest -ManifestPath $manifestPaths `
                -ExecutableSha256 $candidate.Sha256 -MetadataSha256 $metadataSha256
            if ($update) {
                $candidate.AnchorSource = 'update-manifest'
            }
            elseif (-not $payloadManifestPresent -and $manifestPaths.Count -eq 0) {
                $candidate.AnchorSource = 'prebuilt-metadata'
            }
        }
        catch {
            Write-OpenPathLog "Could not read the retained self-update manifests: $_" -Level WARN
        }
    }
    if (-not $candidate.AnchorSource) {
        $candidate.Reason = 'agent-service-anchor-missing'
        return [pscustomobject]$candidate
    }

    if ($candidate.AnchorSource -eq 'update-manifest' -and $payloadManifestPresent) {
        # The updater that installed this build may predate the service and have left the anchor stale.
        $refresh = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal ([pscustomobject]@{
                files = @(
                    [pscustomobject]@{ relativePath = $script:OpenPathAgentServiceExecutableEntry; sha256 = $candidate.Sha256 },
                    [pscustomobject]@{ relativePath = $script:OpenPathAgentServiceMetadataEntry; sha256 = $metadataSha256 }
                )
            })
        if (-not $refresh.AgentService.Updated) {
            Write-OpenPathLog "Agent service payload anchor was not refreshed: $($refresh.AgentService.Reason)" -Level WARN
        }
    }

    $candidate.Verified = $true
    $candidate.Reason = 'agent-service-verified'
    return [pscustomobject]$candidate
}

function Get-OpenPathAgentServiceScriptAnchor {
    <#
    .SYNOPSIS
    Returns the verified SHA-256 of an openpathd script, or an empty string.
    .DESCRIPTION
    Neither the payload manifest nor the prebuilt metadata covers scripts, so only the
    update manifest of the installed openpathd build can vouch for them.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$OpenPathRoot = '',
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    $relative = $RelativePath -replace '\\', '/'
    if ($script:OpenPathAgentServiceScripts -notcontains $relative) { return '' }

    try {
        $root = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
        $update = Find-OpenPathAgentServiceUpdateManifest `
            -ManifestPath @(Get-OpenPathAgentServiceUpdateManifestPath -OpenPathRoot $root) `
            -ExecutableSha256 (Get-OpenPathAgentServiceFileHash -OpenPathRoot $root -RelativePath $script:OpenPathAgentServiceExecutableEntry) `
            -MetadataSha256 (Get-OpenPathAgentServiceFileHash -OpenPathRoot $root -RelativePath $script:OpenPathAgentServiceMetadataEntry)
        if (-not $update) { return '' }

        $declared = Get-OpenPathAgentServiceManifestHash -Entries $update.Files -RelativePath $relative
        $installed = Get-OpenPathAgentServiceFileHash -OpenPathRoot $root -RelativePath $relative
        if ($declared -and $declared -eq $installed) { return $declared }
    }
    catch {
        Write-OpenPathLog "Could not verify ${relative}: $_" -Level WARN
    }
    return ''
}

function Invoke-OpenPathAgentServiceCommand {
    # runs openpathd.exe with a time limit and returns its exit code and output
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [int]$TimeoutSeconds = 60
    )

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $FilePath
    # Windows PowerShell has no ArgumentList.
    $startInfo.Arguments = @($Arguments | ForEach-Object {
            if ($_ -match '[\s"]') { '"' + ($_ -replace '"', '\"') + '"' } else { $_ }
        }) -join ' '
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $startInfo
    try {
        $null = $process.Start()
        $output = $process.StandardOutput.ReadToEndAsync()
        $errorOutput = $process.StandardError.ReadToEndAsync()
        if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
            try { $process.Kill() } catch { Write-Verbose "The process exited before it could be killed: $_" }
            return [pscustomobject]@{ Completed = $false; ExitCode = -1; Output = ''; ErrorOutput = '' }
        }
        $null = $output.Wait(5000)
        $null = $errorOutput.Wait(5000)
        return [pscustomobject]@{
            Completed   = $true
            ExitCode    = $process.ExitCode
            Output      = if ($output.IsCompleted) { [string]$output.Result } else { '' }
            ErrorOutput = if ($errorOutput.IsCompleted) { [string]$errorOutput.Result } else { '' }
        }
    }
    finally {
        $process.Dispose()
    }
}

function Get-OpenPathDnsEngineTimestamp {
    return [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
}

function Get-OpenPathDnsEngineAgeHours {
    # hours since an ISO-8601 timestamp; very large when there is none
    param([AllowNull()][AllowEmptyString()][string]$Timestamp)

    $at = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Timestamp, [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$at)) {
        return [double]::MaxValue
    }
    return ([DateTimeOffset]::UtcNow - $at).TotalHours
}

function New-OpenPathDnsEngineFailure {
    param(
        [AllowEmptyString()][string]$BinarySha256,
        [Parameter(Mandatory = $true)][string]$Reason
    )

    return [ordered]@{ binarySha256 = $BinarySha256; reason = $Reason; at = Get-OpenPathDnsEngineTimestamp }
}

function Set-OpenPathDnsEngineRecord {
    # writes data\dns-engine.json: the values of $State with $Change on top
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][object]$State,
        [Parameter(Mandatory = $true)][hashtable]$Change
    )

    $record = [ordered]@{
        activeEngine        = $State.ActiveEngine
        phase               = $State.Phase
        binarySha256        = $State.BinarySha256
        previousSha256      = $State.PreviousSha256
        lastFailure         = $State.LastFailure
        postponedSince      = $State.PostponedSince
        postponedReportedAt = $State.PostponedReportedAt
    }
    foreach ($key in $Change.Keys) { $record[$key] = $Change[$key] }
    Write-OpenPathAtomicJsonFile -Path (Get-OpenPathAgentServiceDataPath -Name 'dns-engine.json' -OpenPathRoot $Root) -Data $record -Depth 5
}

function Get-OpenPathDnsEngineBinaryPath {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [switch]$Previous
    )

    $name = if ($Previous) { 'openpathd.prev.exe' } else { 'openpathd.exe' }
    return (Join-Path (Join-Path $Root 'bin') $name)
}

function Get-OpenPathDnsEngineFileHash {
    # like Get-OpenPathAgentServiceFileHash, but '' also when the file cannot be read
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    try {
        return (Get-OpenPathAgentServiceFileHash -OpenPathRoot $Root -RelativePath $RelativePath)
    }
    catch {
        Write-OpenPathLog "Could not read ${RelativePath}: $_" -Level WARN
        return ''
    }
}

function Test-OpenPathDnsEngineOpenPosture {
    # a disabled classroom or the open DNS failure mode: nothing is filtered and
    # the adapters do not send their DNS to the local resolver
    param([Parameter(Mandatory = $true)][string]$Root)

    $policy = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $Root
    return [bool]($policy.IsDisabled -or $policy.FailureModeOpenActive)
}

function Get-OpenPathDnsEngineConfig {
    # the given configuration or the installed one; a broken file must not stop an undo
    param([AllowNull()][object]$Config)

    if ($null -ne $Config) { return $Config }
    try {
        return (Get-OpenPathConfig)
    }
    catch {
        Write-OpenPathLog "Could not read the configuration for the DNS engine step: $_" -Level WARN
        return $null
    }
}

function Get-OpenPathDnsEngineServiceObject {
    param([Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine)

    if ($Engine -eq 'openpathd') {
        return (Get-Service -Name $script:OpenPathAgentServiceName -ErrorAction SilentlyContinue)
    }
    return (Get-AcrylicService)
}

function Stop-OpenPathDnsEngineProcess {
    # true when the service of the engine is stopped or does not exist
    param([Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine)

    if ($Engine -eq 'openpathd') { return (Stop-OpenPathAgentService) }
    $service = Get-OpenPathDnsEngineServiceObject -Engine $Engine
    if (-not $service -or [string]$service.Status -eq 'Stopped') { return $true }
    try {
        # Without -NoWait it waits without limit for a service that stays stopping.
        Stop-Service -Name $service.Name -Force -NoWait -ErrorAction Stop
        $service = Wait-AcrylicServiceStatus -Name $service.Name -Status 'Stopped' -TimeoutSeconds 20
    }
    catch {
        Write-OpenPathLog "Failed to stop the $Engine DNS service: $_" -Level WARN
        return $false
    }
    return ([string]$service.Status -eq 'Stopped')
}

function Set-OpenPathDnsEngineStartType {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine,
        [Parameter(Mandatory = $true)][ValidateSet('Automatic', 'Manual', 'Disabled')][string]$StartupType
    )

    $service = Get-OpenPathDnsEngineServiceObject -Engine $Engine
    if (-not $service) { return $false }
    if ([string]$service.StartType -eq $StartupType) { return $true }
    try {
        Set-Service -Name $service.Name -StartupType $StartupType -ErrorAction Stop
        Write-OpenPathLog "$Engine DNS service start type set to $StartupType"
        return $true
    }
    catch {
        Write-OpenPathLog "Failed to set the $Engine DNS service to ${StartupType}: $_" -Level WARN
        return $false
    }
}

function Set-OpenPathDnsEngineBootState {
    # makes $Engine the one that takes port 53 at boot; the other one is only
    # demoted once this one is set to start, so there is never none
    param([Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine)

    if (-not (Set-OpenPathDnsEngineStartType -Engine $Engine -StartupType Automatic)) { return $false }
    $other = if ($Engine -eq 'openpathd') { 'acrylic' } else { 'openpathd' }
    if (-not (Get-OpenPathDnsEngineServiceObject -Engine $other)) { return $true }
    $stopped = Stop-OpenPathDnsEngineProcess -Engine $other
    $type = if ($other -eq 'acrylic') { 'Disabled' } else { 'Manual' }
    $null = Set-OpenPathDnsEngineStartType -Engine $other -StartupType $type
    return $stopped
}

function Start-OpenPathDnsEngineProcess {
    param([Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine)

    if ($Engine -eq 'openpathd') {
        return (Start-OpenPathAgentService -TimeoutSeconds $script:OpenPathDnsEngineStartTimeoutSeconds)
    }
    return (Ensure-AcrylicService -Start)
}

function Test-OpenPathDnsEngineDrift {
    # true when the services do not match a stable record
    param([Parameter(Mandatory = $true)][object]$State)

    if (-not $State.RecordPresent -and -not (Get-OpenPathDnsEngineServiceObject -Engine openpathd)) { return $false }
    $active = Get-OpenPathDnsEngineServiceObject -Engine $State.ActiveEngine
    if (-not $active) { return $false }
    if ([string]$active.StartType -ne 'Automatic' -or [string]$active.Status -ne 'Running') { return $true }

    $other = if ($State.ActiveEngine -eq 'openpathd') { 'acrylic' } else { 'openpathd' }
    $service = Get-OpenPathDnsEngineServiceObject -Engine $other
    if (-not $service) { return $false }
    $type = if ($other -eq 'acrylic') { 'Disabled' } else { 'Manual' }
    return ([string]$service.Status -ne 'Stopped' -or [string]$service.StartType -ne $type)
}

function Repair-OpenPathDnsEngineBootState {
    # a switch cut after its record was written leaves the start types behind
    param([Parameter(Mandatory = $true)][object]$State)

    $engine = $State.ActiveEngine
    $other = if ($engine -eq 'openpathd') { 'acrylic' } else { 'openpathd' }
    $service = Get-OpenPathDnsEngineServiceObject -Engine $other
    $otherRunning = [bool]($service -and [string]$service.Status -ne 'Stopped')
    if (-not (Set-OpenPathDnsEngineBootState -Engine $engine)) { return }
    # It may be running without port 53, which the other one held.
    if ($otherRunning) { $null = Stop-OpenPathDnsEngineProcess -Engine $engine }
    $active = Get-OpenPathDnsEngineServiceObject -Engine $engine
    if ([string]$active.Status -ne 'Running') { $null = Start-OpenPathDnsEngineProcess -Engine $engine }
}

function Test-OpenPathDnsEngineServing {
    # the local checks: '' when the engine serves DNS, else the check that failed
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine,
        [switch]$Unlisted,
        [switch]$Policy
    )

    $service = Get-OpenPathDnsEngineServiceObject -Engine $Engine
    if (-not $service -or [string]$service.Status -ne 'Running') { return 'service' }
    $processName = if ($Engine -eq 'openpathd') { 'openpathd' } else { 'AcrylicService' }
    # A service may report Running before its resolver holds port 53.
    $missing = 'port53'
    for ($attempt = 1; ; $attempt++) {
        $listener = Get-OpenPathDnsListenerProxyState -Engine $Engine -ProcessName $processName -ServiceStatus 'Running'
        if ($listener.State -eq 'listening') {
            if (Invoke-OpenPathDnsQuery -Name 'openpath-control.local') { break }
            $missing = 'control-query'
        }
        if ($attempt -ge 10) { return $missing }
        Start-Sleep -Milliseconds 500
    }
    if ($Unlisted) {
        $reply = Invoke-OpenPathDnsQuery -Name $script:OpenPathDnsEngineUnlistedName
        # openpathd answers NXDOMAIN; Acrylic may also answer NODATA.
        $refused = $reply -and $(if ($Engine -eq 'openpathd') { $reply.Rcode -eq 3 } else { $reply.Answers -eq 0 -and $reply.Rcode -in 0, 3 })
        if (-not $refused) { return 'unlisted' }
    }
    if ($Policy) {
        # The service also watches the files, and any local process can hold the pipe name.
        if (-not (Send-OpenPathAgentServiceReload -TimeoutMs 2000)) {
            Write-OpenPathLog 'The openpathd reload pipe is unreachable; waiting for the published policy' -Level WARN
        }
        if (-not (Wait-OpenPathAgentServicePolicy -TimeoutMs 10000 -OpenPathRoot $Root).Confirmed) { return 'policy' }
    }
    return ''
}

function Test-OpenPathDnsEngineUdpPortFree {
    param([int]$Port = 53)

    $udp = $null
    try {
        $udp = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, $Port))
        return $true
    }
    catch {
        return $false
    }
    finally {
        if ($udp) { $udp.Dispose() }
    }
}

function Get-OpenPathDnsEngineTcpPortHolder {
    # the program that keeps openpathd off TCP 127.0.0.1:53, or ''
    try {
        # Acrylic listens there too, and frees it when it stops. Windows raises when nothing listens.
        foreach ($listener in @(Get-NetTCPConnection -LocalAddress '127.0.0.1' -LocalPort 53 -State Listen -ErrorAction Stop)) {
            $name = [string](Get-Process -Id ([int]$listener.OwningProcess) -ErrorAction Stop).ProcessName
            if ($name -and $name -ne 'AcrylicService') { return $name }
        }
    }
    catch {
        # Only a holder that was seen stops the switch; the gate decides the rest.
        Write-Verbose "No other listener on TCP 127.0.0.1:53 was found: $_"
    }
    return ''
}

function Test-OpenPathDnsEngineNetwork {
    # true when one of the names resolves through 127.0.0.1, or the system resolver
    param(
        [Parameter(Mandatory = $true)][string[]]$Name,
        [switch]$SystemResolver,
        # Asks 127.0.0.1 for something that only the network can answer.
        [switch]$Uncached
    )

    # Acrylic serves cached names with the network down. It does not cache type 65
    # (HTTPS, see AddressCacheQueryTypeAffinityMask), which browsers ask for, so
    # school resolvers know it. Most names have no such record: no answer is needed.
    $type = if ($Uncached) { 65 } else { 1 }
    # The Windows client cache answers with the network down too.
    if ($SystemResolver) { $null = Clear-OpenPathDnsClientCache }

    for ($attempt = 1; $attempt -le 3; $attempt++) {
        foreach ($domain in $Name) {
            if ($SystemResolver) {
                try {
                    if (Resolve-DnsName -Name $domain -DnsOnly -ErrorAction Stop) { return $true }
                }
                catch {
                    Write-Verbose "The system resolver did not resolve ${domain}: $_"
                }
            }
            else {
                $reply = Invoke-OpenPathDnsQuery -Name $domain -QueryType $type
                if ($reply -and $reply.Rcode -eq 0 -and ($Uncached -or $reply.Answers -gt 0)) { return $true }
            }
        }
        if ($attempt -lt 3) { Start-Sleep -Seconds 1 }
    }
    return $false
}

function Get-OpenPathDnsEngineModeDomain {
    # names the current mode allows, to probe the network through an engine
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowNull()][object]$Config
    )

    $control = @(Get-OpenPathStaleFailsafeControlDomains -Config $Config)
    if ([System.IO.File]::Exists((Get-OpenPathAgentServiceDataPath -Name 'stale-failsafe-state.json' -OpenPathRoot $Root))) {
        return $control
    }
    $sections = Get-OpenPathWhitelistSectionsFromFile -Path (Get-OpenPathAgentServiceDataPath -Name 'whitelist.txt' -OpenPathRoot $Root)
    $allowed = @($sections.Whitelist | Where-Object { $_ } | Select-Object -First 4)
    return @($allowed + $control + 'www.msftconnecttest.com')
}

function Update-OpenPathDnsEngineAcrylicHost {
    # renders Acrylic for the mode the machine is in now, not always from whitelist.txt
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowNull()][object]$Config
    )

    if ([System.IO.File]::Exists((Get-OpenPathAgentServiceDataPath -Name 'stale-failsafe-state.json' -OpenPathRoot $Root))) {
        $null = Update-AcrylicHost -WhitelistedDomains @(Get-OpenPathStaleFailsafeControlDomains -Config $Config) -BlockedSubdomains @()
        return
    }
    $path = Get-OpenPathAgentServiceDataPath -Name 'whitelist.txt' -OpenPathRoot $Root
    if (-not [System.IO.File]::Exists($path)) { return }
    $sections = Get-OpenPathWhitelistSectionsFromFile -Path $path
    # A disabled classroom does not send its DNS to the local resolver.
    if ($sections.IsDisabled) { return }
    $null = Update-AcrylicHost -WhitelistedDomains @($sections.Whitelist) -BlockedSubdomains @($sections.BlockedSubdomains)
}

function Stop-OpenPathDnsEngineWorker {
    # openpathd does the worker's job; the running process would keep writing
    param([Parameter(Mandatory = $true)][string]$Root)

    if (Get-Command -Name 'Stop-ScheduledTask' -ErrorAction SilentlyContinue) {
        try { Stop-ScheduledTask -TaskName $script:OpenPathDnsEngineWorkerTask -ErrorAction Stop }
        catch { Write-OpenPathLog "Could not stop the runtime dependency worker task: $_" -Level WARN }
    }
    $null = Restart-OpenPathResidentAgentProcesses -OpenPathRoot $Root -ScriptNames @('Start-RuntimeDependencyWorker.ps1')
}

function Start-OpenPathDnsEngineWorker {
    # only once the record says acrylic/stable: the worker exits at once before that
    if (Get-Command -Name 'Start-ScheduledTask' -ErrorAction SilentlyContinue) {
        try { Start-ScheduledTask -TaskName $script:OpenPathDnsEngineWorkerTask -ErrorAction Stop }
        catch { Write-OpenPathLog "Could not start the runtime dependency worker task: $_" -Level WARN }
    }
}

function Enable-OpenPathDnsEngineAcrylic {
    # makes Acrylic serve DNS again: '' on success, else what failed
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowNull()][object]$Config
    )

    if (-not (Get-AcrylicService)) { $null = Ensure-AcrylicService }
    # Before openpathd is touched: a disabled Acrylic cannot take over.
    if (-not (Get-AcrylicService) -or -not (Set-AcrylicServiceAutoStart)) { return 'acrylic-unavailable' }
    # Failures to stop do not end this: the checks below say whether Acrylic serves.
    $null = Stop-OpenPathDnsEngineProcess -Engine openpathd
    $null = Set-OpenPathDnsEngineStartType -Engine openpathd -StartupType Manual
    try {
        Update-OpenPathDnsEngineAcrylicHost -Root $Root -Config $Config
    }
    catch {
        Write-OpenPathLog "Could not render the Acrylic configuration: $_" -Level WARN
    }
    # A running Acrylic may still hold an older configuration.
    $null = Stop-OpenPathDnsEngineProcess -Engine acrylic
    if (-not (Ensure-AcrylicService -Start)) { return 'service' }
    return (Test-OpenPathDnsEngineServing -Root $Root -Engine acrylic)
}

function Restore-OpenPathDnsEnginePreviousBinary {
    # puts bin\openpathd.prev.exe back, running that trusted binary itself
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$PreviousSha256
    )

    $previous = Get-OpenPathDnsEngineBinaryPath -Root $Root -Previous
    try {
        $run = Invoke-OpenPathAgentServiceCommand -FilePath $previous `
            -Arguments @('--swap-service-binary', '--restore', '--active', (Get-OpenPathDnsEngineBinaryPath -Root $Root))
    }
    catch {
        Write-OpenPathLog "The previous openpathd binary could not be restored: $_" -Level ERROR
        return $false
    }
    return ($run.Completed -and $run.ExitCode -eq 0 -and
        (Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe') -eq $PreviousSha256)
}

function Undo-OpenPathDnsEngineSwitch {
    <#
    .SYNOPSIS
    Returns to the engine the record names and writes it as stable, also when that fails.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][object]$State,
        [AllowNull()][object]$Config
    )

    $engine = $State.ActiveEngine
    $change = @{ phase = 'stable' }
    $undone = $false
    try {
        $known = @($State.BinarySha256, $State.PreviousSha256, $(if ($State.LastFailure) { $State.LastFailure.binarySha256 }))
        if ($engine -eq 'openpathd') {
            $null = Stop-OpenPathDnsEngineProcess -Engine openpathd
            $current = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe'
            $trusted = [bool]($current -and $current -eq $State.BinarySha256)
            if (-not $trusted) {
                $previous = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.prev.exe'
                if ($previous -and ($previous -eq $State.PreviousSha256 -or $previous -eq $State.BinarySha256)) {
                    $trusted = [bool](Restore-OpenPathDnsEnginePreviousBinary -Root $Root -PreviousSha256 $previous)
                    $current = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe'
                }
                elseif ($current -and $current -eq $State.PreviousSha256) {
                    # An interrupted fallback already restored it.
                    $trusted = $true
                }
                if ($trusted) {
                    $change.binarySha256 = $current
                    $change.previousSha256 = ''
                }
            }
            $null = Set-OpenPathDnsEngineBootState -Engine openpathd
            # A binary that was verified for the switch is better than no DNS.
            if ($trusted -or ($current -and $State.LastFailure -and $current -eq $State.LastFailure.binarySha256)) {
                $started = Start-OpenPathDnsEngineProcess -Engine openpathd
                $undone = [bool]($trusted -and $started -and -not (Test-OpenPathDnsEngineServing -Root $Root -Engine openpathd))
            }
        }
        else {
            $undone = -not (Enable-OpenPathDnsEngineAcrylic -Root $Root -Config $Config)
        }

        # The switch may already have vouched for the other binary.
        $hash = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe'
        if ($hash -and $hash -in $known) {
            $null = Update-OpenPathIntegrityEntry -Path (Get-OpenPathDnsEngineBinaryPath -Root $Root) -ExpectedSha256 $hash
        }
    }
    catch {
        Write-OpenPathLog "Undoing the DNS engine switch failed: $_" -Level ERROR
    }

    Set-OpenPathDnsEngineRecord -Root $Root -State $State -Change $change
    if ($undone -and $engine -eq 'acrylic') { Start-OpenPathDnsEngineWorker }
    if (-not $undone) {
        Write-OpenPathLog "Could not restore a working $engine DNS engine; the record says $engine so that it gets repaired" -Level ERROR
    }
    return $undone
}

function New-OpenPathDnsEngineOutcome {
    param(
        [Parameter(Mandatory = $true)][string]$Status,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [string]$Report = ''
    )

    return [pscustomobject]@{ Status = $Status; ReasonCode = $ReasonCode; Report = $Report }
}

function Complete-OpenPathDnsEngineOperation {
    # builds the public result and sends the health report, outside the locks
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][object]$Outcome
    )

    if ($Outcome.Status -ne 'Unchanged' -and $Outcome.Status -ne 'Skipped') {
        Write-OpenPathLog "DNS engine step status=$($Outcome.Status) reason=$($Outcome.ReasonCode)"
    }
    if ($Outcome.Report) {
        try {
            $health = Get-OpenPathRuntimeHealth
            $null = Send-OpenPathHealthReport -Status 'DEGRADED' `
                -DnsServiceRunning ([bool]$health.DnsServiceRunning) `
                -DnsResolving ([bool]$health.DnsResolving) `
                -FailCount 0 `
                -Actions 'dns_engine_switch' `
                -ReasonCodes @($Outcome.Report)
        }
        catch {
            Write-OpenPathLog "Could not report the DNS engine step: $_" -Level WARN
        }
    }
    return [pscustomobject]@{
        Status     = $Outcome.Status
        Engine     = (Get-OpenPathDnsEngineState -OpenPathRoot $Root).ActiveEngine
        ReasonCode = $Outcome.ReasonCode
    }
}

function Invoke-OpenPathDnsEngineLocked {
    # runs one switch operation under the update locks and reports afterwards
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][int]$TimeoutMilliseconds,
        [Parameter(Mandatory = $true)][scriptblock]$Action,
        [string[]]$Lock = @('AgentUpdate', 'UpdateCycle')
    )

    $scope = Invoke-OpenPathEndpointLockScope -Lock $Lock -TimeoutMilliseconds $TimeoutMilliseconds -Action $Action
    $outcome = if ($scope.Ran) {
        @($scope.Result)[-1]
    }
    else {
        New-OpenPathDnsEngineOutcome -Status Skipped -ReasonCode 'dns-engine-lock-busy'
    }
    return (Complete-OpenPathDnsEngineOperation -Root $Root -Outcome $outcome)
}

function Test-OpenPathDnsEngineUpdatePending {
    # a self-update that has not finished: replaced files already match its manifest
    param([Parameter(Mandatory = $true)][string]$Root)

    $backups = Get-OpenPathAgentUpdateBackupsRoot -OpenPathRoot $Root
    foreach ($name in 'update-journal.json', 'recovery-state.json') {
        if (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $backups) $name)) { return $true }
    }
    return [bool](Get-ChildItem -LiteralPath $backups -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'journal-intent.json') } |
            Select-Object -First 1)
}

function Get-OpenPathDnsEngineDecision {
    # why a stable machine is not switched now, or Status '' and the target hash
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][object]$State
    )

    $stay = { param($Status, $Reason) [pscustomobject]@{ Status = $Status; ReasonCode = $Reason; TargetSha256 = '' } }
    if (Test-OpenPathDnsEngineUpdatePending -Root $Root) { return (& $stay 'Skipped' 'dns-engine-update-pending') }
    if ((Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $Root).PortalModeActive) {
        return (& $stay 'Skipped' 'dns-engine-captive-portal')
    }
    # An unfinished installer owns the machine; its own last step applies the engine.
    $installed = Read-OpenPathAgentServiceJson -Path (Get-OpenPathAgentServiceDataPath -Name 'config.json' -OpenPathRoot $Root)
    if ($installed -and $installed.PSObject.Properties['installState'] -and $installed.installState -in @('installing', 'failed')) {
        return (& $stay 'Skipped' 'dns-engine-install-pending')
    }

    if ($script:OpenPathDesiredDnsEngine -eq 'openpathd') {
        $target = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath $script:OpenPathAgentServiceExecutableEntry
        if (-not $target) { return (& $stay 'Skipped' 'dns-engine-no-staged-binary') }
        if ($State.ActiveEngine -eq 'openpathd' -and $target -eq $State.BinarySha256) {
            return (& $stay 'Unchanged' 'dns-engine-current')
        }
        # No downloaded whitelist means no policy to serve: a first install or a pending enrollment.
        if ($State.ActiveEngine -eq 'acrylic' -and
            -not [System.IO.File]::Exists((Get-OpenPathAgentServiceDataPath -Name 'whitelist.txt' -OpenPathRoot $Root))) {
            return (& $stay 'Skipped' 'dns-engine-no-whitelist')
        }
    }
    else {
        if ($State.ActiveEngine -eq 'acrylic') { return (& $stay 'Unchanged' 'dns-engine-current') }
        $target = 'acrylic'
    }

    $failure = $State.LastFailure
    if ($failure -and $failure.binarySha256 -eq $target -and
        [Math]::Abs((Get-OpenPathDnsEngineAgeHours -Timestamp $failure.at)) -lt $script:OpenPathDnsEngineRetryHours) {
        return (& $stay 'Skipped' 'dns-engine-recent-failure')
    }
    return [pscustomobject]@{ Status = ''; ReasonCode = ''; TargetSha256 = $target }
}

function Register-OpenPathDnsEngineFailure {
    # records a failure so that the same target waits a day
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$TargetSha256,
        [Parameter(Mandatory = $true)][string]$Reason,
        [switch]$ReportOnce
    )

    $state = Get-OpenPathDnsEngineState -OpenPathRoot $Root
    $known = $ReportOnce -and $state.LastFailure -and
        $state.LastFailure.binarySha256 -eq $TargetSha256 -and $state.LastFailure.reason -eq $Reason
    Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change @{
        lastFailure         = New-OpenPathDnsEngineFailure -BinarySha256 $TargetSha256 -Reason $Reason
        postponedSince      = ''
        postponedReportedAt = ''
    }
    $report = if ($known) { '' } else { 'dns_engine_switch_failed' }
    return (New-OpenPathDnsEngineOutcome -Status Failed -ReasonCode $Reason -Report $report)
}

function Register-OpenPathDnsEngineRetry {
    # a condition of Windows, not of the binary: tried again next cycle, reported once
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Reason,
        [AllowNull()][object]$PreviousFailure
    )

    $state = Get-OpenPathDnsEngineState -OpenPathRoot $Root
    Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change @{
        lastFailure         = New-OpenPathDnsEngineFailure -BinarySha256 '' -Reason $Reason
        postponedSince      = ''
        postponedReportedAt = ''
    }
    $report = if ($PreviousFailure -and $PreviousFailure.reason -eq $Reason) { '' } else { 'dns_engine_switch_failed' }
    return (New-OpenPathDnsEngineOutcome -Status Failed -ReasonCode $Reason -Report $report)
}

function Test-OpenPathAgentServiceDeletePending {
    # a deleted service stays listed while a handle is open, and neither starts nor registers
    $key = "HKLM:\SYSTEM\CurrentControlSet\Services\$script:OpenPathAgentServiceName"
    $mark = Get-ItemProperty -Path $key -Name DeleteFlag -ErrorAction SilentlyContinue
    return [bool]($mark -and $mark.DeleteFlag -eq 1)
}

function Register-OpenPathDnsEnginePostponement {
    # the network, not the engine: nothing to hold against the target
    param([Parameter(Mandatory = $true)][string]$Root)

    $state = Get-OpenPathDnsEngineState -OpenPathRoot $Root
    $since = if ($state.PostponedSince) { $state.PostponedSince } else { Get-OpenPathDnsEngineTimestamp }
    $reportedAt = $state.PostponedReportedAt
    $report = ''
    if ((Get-OpenPathDnsEngineAgeHours -Timestamp $since) -ge 24 -and (Get-OpenPathDnsEngineAgeHours -Timestamp $reportedAt) -ge 24) {
        $report = 'dns_engine_switch_postponed'
        $reportedAt = Get-OpenPathDnsEngineTimestamp
    }
    Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change @{
        lastFailure         = $null
        postponedSince      = $since
        postponedReportedAt = $reportedAt
    }
    return (New-OpenPathDnsEngineOutcome -Status Postponed -ReasonCode 'dns-engine-network-unavailable' -Report $report)
}

function Protect-OpenPathDnsEngineScript {
    # true when the integrity baseline covers the scripts that drive the service
    param([Parameter(Mandatory = $true)][string]$Root)

    $baselinePath = Get-OpenPathAgentServiceDataPath -Name 'integrity-baseline.json' -OpenPathRoot $Root
    if (-not [System.IO.File]::Exists($baselinePath)) { return $true }
    $baseline = Read-OpenPathAgentServiceJson -Path $baselinePath
    $tracked = @(foreach ($entry in @($baseline.entries)) { ([string]$entry.path) -replace '\\', '/' })
    foreach ($relative in $script:OpenPathAgentServiceScripts) {
        $path = Join-Path $Root ($relative -replace '/', '\')
        if (($path -replace '\\', '/') -in $tracked) { continue }
        $anchor = Get-OpenPathAgentServiceScriptAnchor -OpenPathRoot $Root -RelativePath $relative
        if (-not $anchor -or -not (Update-OpenPathIntegrityEntry -Path $path -ExpectedSha256 $anchor)) { return $false }
    }
    return $true
}

function Test-OpenPathDnsEngineRehearsal {
    # runs the health check of the staged binary; NetworkName is set when only the network failed it
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$ExecutablePath
    )

    $result = [pscustomobject]@{ Passed = $false; AllowedDomain = ''; NetworkName = '' }
    $report = $null
    try {
        $run = Invoke-OpenPathAgentServiceCommand -FilePath $ExecutablePath -Arguments @('--health-check', '--root', $Root) -TimeoutSeconds 30
        if ($run.Completed) { $report = $run.Output | ConvertFrom-Json -ErrorAction Stop }
    }
    catch {
        Write-OpenPathLog "openpathd health check could not run: $_" -Level WARN
    }
    if ($null -eq $report) { return $result }

    $domain = [string]$report.allowedDomain
    if ($run.ExitCode -eq 0 -and $report.ok -and $domain) {
        $result.Passed = $true
        $result.AllowedDomain = $domain
        return $result
    }
    Write-OpenPathLog "openpathd health check failed: probe=$($report.probe) allowed=$($report.allowed) unlisted=$($report.unlisted) mode=$($report.mode) error=$($report.error)" -Level WARN
    if ($report.probe -and $report.unlisted -and -not $report.allowed -and $domain) { $result.NetworkName = $domain }
    return $result
}

function Start-OpenPathDnsEngineCandidate {
    # puts the verified binary in place and hands port 53 to it: '' or what failed
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$TargetSha256,
        [Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$OldEngine
    )

    $binary = Get-OpenPathDnsEngineBinaryPath -Root $Root
    if ((Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe') -ne $TargetSha256) {
        $staged = Join-Path $Root ($script:OpenPathAgentServiceExecutableEntry -replace '/', '\')
        $run = Invoke-OpenPathAgentServiceCommand -FilePath $staged `
            -Arguments @('--swap-service-binary', '--staged', $staged, '--active', $binary)
        # The candidate check is a point in time: what was copied is what counts.
        if (-not $run.Completed -or $run.ExitCode -ne 0 -or
            (Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe') -ne $TargetSha256) {
            return 'dns-engine-swap-failed'
        }
    }
    if (-not (Get-OpenPathDnsEngineServiceObject -Engine openpathd)) {
        # It registers the executable that runs.
        $run = Invoke-OpenPathAgentServiceCommand -FilePath $binary -Arguments @('--install-service', '--root', $Root)
        if (-not $run.Completed -or $run.ExitCode -ne 0 -or -not (Get-OpenPathDnsEngineServiceObject -Engine openpathd)) {
            # The number, not the message: Windows localizes the message.
            if ([string]$run.ErrorOutput -match 'os error 1072\b') { return 'dns-engine-service-delete-pending' }
            return 'dns-engine-install-failed'
        }
    }

    if ($OldEngine -eq 'acrylic') {
        Stop-OpenPathDnsEngineWorker -Root $Root
        if (-not (Stop-OpenPathDnsEngineProcess -Engine acrylic)) { return 'dns-engine-stop-failed' }
    }
    # The service reads the record only when it starts.
    if (-not (Stop-OpenPathDnsEngineProcess -Engine openpathd)) { return 'dns-engine-stop-failed' }
    if ([string](Get-OpenPathDnsEngineServiceObject -Engine openpathd).StartType -eq 'Disabled') {
        $null = Set-OpenPathDnsEngineStartType -Engine openpathd -StartupType Manual
    }
    # Without the port openpathd exits, and Windows would restart it again and again.
    # There is no DNS now, and asking for the owner of the port can take seconds.
    if (-not (Test-OpenPathDnsEngineUdpPortFree)) {
        $port = Get-OpenPathDnsListenerProxyState -Engine openpathd -ProcessName 'openpathd' -ServiceStatus 'Stopped'
        if ($port.State -eq 'port-conflict' -and $port.ListenerProcessName -ne 'AcrylicService') { return 'dns-engine-port53-taken' }
    }
    if (-not (Start-OpenPathDnsEngineProcess -Engine openpathd)) { return 'dns-engine-start-failed' }
    return ''
}

function Switch-OpenPathDnsEngine {
    # one switch, from the record that says switching to commit or undo
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][object]$State,
        [Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine,
        [Parameter(Mandatory = $true)][string]$TargetSha256,
        [string[]]$NetworkName = @(),
        [AllowNull()][object]$Config
    )

    $open = Test-OpenPathDnsEngineOpenPosture -Root $Root
    # Written as a failure already, so that a switch cut here is not retried for a day.
    Set-OpenPathDnsEngineRecord -Root $Root -State $State -Change @{
        phase       = 'switching'
        lastFailure = New-OpenPathDnsEngineFailure -BinarySha256 $TargetSha256 -Reason 'switch_interrupted'
    }

    $failure = ''
    $committed = $false
    try {
        if ($Engine -eq 'openpathd') {
            $failure = Start-OpenPathDnsEngineCandidate -Root $Root -TargetSha256 $TargetSha256 -OldEngine $State.ActiveEngine
            if (-not $failure) {
                Start-Sleep -Seconds 5
                $check = Test-OpenPathDnsEngineServing -Root $Root -Engine openpathd -Unlisted:(-not $open) -Policy
                if ($check) { $failure = "dns-engine-gate-$check" }
            }
        }
        else {
            $check = Enable-OpenPathDnsEngineAcrylic -Root $Root -Config $Config
            if (-not $check -and -not $open) { $check = Test-OpenPathDnsEngineServing -Root $Root -Engine acrylic -Unlisted }
            if ($check) { $failure = "dns-engine-gate-$check" }
        }
        # Acrylic is not filtering then, and its hosts may describe an earlier class.
        if (-not $failure -and $NetworkName.Count -gt 0 -and -not ($Engine -eq 'acrylic' -and $open) -and
            -not (Test-OpenPathDnsEngineNetwork -Name $NetworkName)) {
            $failure = 'dns-engine-gate-network'
        }
        # Before the committed record: the watchdog restores what the baseline says.
        if (-not $failure -and $Engine -eq 'openpathd' -and
            [System.IO.File]::Exists((Get-OpenPathAgentServiceDataPath -Name 'integrity-baseline.json' -OpenPathRoot $Root)) -and
            -not (Update-OpenPathIntegrityEntry -Path (Get-OpenPathDnsEngineBinaryPath -Root $Root) -ExpectedSha256 $TargetSha256)) {
            $failure = 'dns-engine-integrity-refused'
        }

        if (-not $failure) {
            $change = @{
                activeEngine        = $Engine
                phase               = 'stable'
                lastFailure         = $null
                postponedSince      = ''
                postponedReportedAt = ''
            }
            if ($Engine -eq 'openpathd') {
                $previous = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.prev.exe'
                $known = @($State.BinarySha256, $State.PreviousSha256) | Where-Object { $_ }
                $change.binarySha256 = $TargetSha256
                $change.previousSha256 = if ($previous -in $known) { $previous } else { '' }
            }
            Set-OpenPathDnsEngineRecord -Root $Root -State $State -Change $change
            $committed = $true
            $null = Set-OpenPathDnsEngineBootState -Engine $Engine
            $null = Clear-OpenPathDnsClientCache
            if ($Engine -eq 'acrylic') { Start-OpenPathDnsEngineWorker }
        }
    }
    catch {
        Write-OpenPathLog "The DNS engine switch to $Engine failed: $_" -Level ERROR
        $failure = 'dns-engine-switch-error'
    }

    if ($committed) {
        $report = if ($Engine -eq 'acrylic') { 'dns_engine_returned_to_acrylic' } else { '' }
        return (New-OpenPathDnsEngineOutcome -Status Switched -ReasonCode 'dns-engine-switched' -Report $report)
    }

    Write-OpenPathLog "Returning to the $($State.ActiveEngine) DNS engine reason=$failure" -Level WARN
    $null = Undo-OpenPathDnsEngineSwitch -Root $Root -State (Get-OpenPathDnsEngineState -OpenPathRoot $Root) -Config $Config
    if ($failure -eq 'dns-engine-service-delete-pending') {
        return (Register-OpenPathDnsEngineRetry -Root $Root -Reason $failure -PreviousFailure $State.LastFailure)
    }
    # The same names through the old engine tell an outage from an engine failure.
    if ($failure -eq 'dns-engine-gate-network' -and
        -not (Test-OpenPathDnsEngineNetwork -Name $NetworkName -SystemResolver:$open)) {
        return (Register-OpenPathDnsEnginePostponement -Root $Root)
    }
    return (Register-OpenPathDnsEngineFailure -Root $Root -TargetSha256 $TargetSha256 -Reason $failure)
}

function Invoke-OpenPathDnsEngineEnsureStep {
    # decides again with the locks held, then switches
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowNull()][object]$Config
    )

    $Config = Get-OpenPathDnsEngineConfig -Config $Config
    $state = Get-OpenPathDnsEngineState -OpenPathRoot $Root
    if ($state.Phase -eq 'switching') {
        # Nobody else holds the locks, so nobody is switching.
        $null = Undo-OpenPathDnsEngineSwitch -Root $Root -State $state -Config $Config
        return (New-OpenPathDnsEngineOutcome -Status Failed -ReasonCode 'dns-engine-switch-interrupted' -Report 'dns_engine_switch_failed')
    }
    if (Test-OpenPathDnsEngineDrift -State $state) {
        Repair-OpenPathDnsEngineBootState -State $state
        $state = Get-OpenPathDnsEngineState -OpenPathRoot $Root
    }
    $decision = Get-OpenPathDnsEngineDecision -Root $Root -State $state
    if ($decision.Status) { return (New-OpenPathDnsEngineOutcome -Status $decision.Status -ReasonCode $decision.ReasonCode) }

    if ($script:OpenPathDesiredDnsEngine -ne 'openpathd') {
        return (Switch-OpenPathDnsEngine -Root $Root -State $state -Engine acrylic -TargetSha256 $decision.TargetSha256 `
                -NetworkName @(Get-OpenPathDnsEngineModeDomain -Root $Root -Config $Config) -Config $Config)
    }

    # Seen before anything is stopped: Acrylic, or the running openpathd, keeps serving.
    if (Test-OpenPathAgentServiceDeletePending) {
        return (Register-OpenPathDnsEngineRetry -Root $Root -Reason 'dns-engine-service-delete-pending' -PreviousFailure $state.LastFailure)
    }
    if ($state.ActiveEngine -eq 'acrylic' -and ($holder = Get-OpenPathDnsEngineTcpPortHolder)) {
        Write-OpenPathLog "TCP 127.0.0.1:53 is held by $holder, so openpathd cannot start" -Level WARN
        return (Register-OpenPathDnsEngineRetry -Root $Root -Reason 'dns-engine-tcp53-busy' -PreviousFailure $state.LastFailure)
    }

    $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $Root
    if (-not $candidate.Verified) {
        return (Register-OpenPathDnsEngineFailure -Root $Root -TargetSha256 $decision.TargetSha256 -Reason $candidate.Reason -ReportOnce)
    }
    $target = $candidate.Sha256
    if (-not (Protect-OpenPathDnsEngineScript -Root $Root)) {
        return (Register-OpenPathDnsEngineFailure -Root $Root -TargetSha256 $target -Reason 'dns-engine-script-anchor-missing' -ReportOnce)
    }
    # A firewall built before openpathd blocks it; this adds only its rules.
    if ((Get-Command -Name 'Test-FirewallActive' -ErrorAction SilentlyContinue) -and
        (Get-Command -Name 'Add-OpenPathAgentServiceFirewallAllow' -ErrorAction SilentlyContinue) -and
        (Test-FirewallActive)) {
        $upstream = @{}
        if ($Config.PSObject.Properties['primaryDNS'] -and $Config.primaryDNS) { $upstream.UpstreamDNS = [string]$Config.primaryDNS }
        if (-not (Add-OpenPathAgentServiceFirewallAllow @upstream)) {
            Write-OpenPathLog 'The openpathd firewall rules could not be added' -Level WARN
        }
    }

    $rehearsal = Test-OpenPathDnsEngineRehearsal -Root $Root -ExecutablePath $candidate.ExecutablePath
    if (-not $rehearsal.Passed) {
        if ($rehearsal.NetworkName -and
            -not (Test-OpenPathDnsEngineNetwork -Name $rehearsal.NetworkName -Uncached -SystemResolver:(Test-OpenPathDnsEngineOpenPosture -Root $Root))) {
            return (Register-OpenPathDnsEnginePostponement -Root $Root)
        }
        return (Register-OpenPathDnsEngineFailure -Root $Root -TargetSha256 $target -Reason 'dns-engine-rehearsal-failed' -ReportOnce)
    }
    return (Switch-OpenPathDnsEngine -Root $Root -State $state -Engine openpathd -TargetSha256 $target `
            -NetworkName @($rehearsal.AllowedDomain) -Config $Config)
}

function Invoke-OpenPathDnsEngineEnsure {
    <#
    .SYNOPSIS
    Puts the machine on the DNS engine this release wants. Never throws.
    .OUTPUTS
    Status (Unchanged, Skipped, Postponed, Switched, Failed), Engine and ReasonCode.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config,
        [string]$OpenPathRoot = ''
    )

    try {
        $root = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
        # Runs every few minutes: take no lock when there is nothing to do.
        $state = Get-OpenPathDnsEngineState -OpenPathRoot $root
        if ($state.Phase -ne 'switching' -and -not (Test-OpenPathDnsEngineDrift -State $state)) {
            $decision = Get-OpenPathDnsEngineDecision -Root $root -State $state
            if ($decision.Status) {
                return [pscustomobject]@{ Status = $decision.Status; Engine = $state.ActiveEngine; ReasonCode = $decision.ReasonCode }
            }
        }
        return (Invoke-OpenPathDnsEngineLocked -Root $root -TimeoutMilliseconds 60000 -Action {
                Invoke-OpenPathDnsEngineEnsureStep -Root $root -Config $Config
            })
    }
    catch {
        Write-OpenPathLog "The DNS engine step failed: $_" -Level ERROR
        return [pscustomobject]@{ Status = 'Failed'; Engine = ''; ReasonCode = 'dns-engine-error' }
    }
}

function Invoke-OpenPathDnsEngineRecovery {
    <#
    .SYNOPSIS
    Undoes an interrupted switch. Never waits for a lock and never throws.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config,
        [string]$OpenPathRoot = ''
    )

    try {
        $root = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
        $state = Get-OpenPathDnsEngineState -OpenPathRoot $root
        if ($state.Phase -ne 'switching') {
            return [pscustomobject]@{ Status = 'Unchanged'; Engine = $state.ActiveEngine; ReasonCode = 'dns-engine-not-switching' }
        }
        return (Invoke-OpenPathDnsEngineLocked -Root $root -TimeoutMilliseconds 0 -Action {
                $state = Get-OpenPathDnsEngineState -OpenPathRoot $root
                if ($state.Phase -ne 'switching') {
                    return (New-OpenPathDnsEngineOutcome -Status Unchanged -ReasonCode 'dns-engine-not-switching')
                }
                $Config = Get-OpenPathDnsEngineConfig -Config $Config
                $null = Undo-OpenPathDnsEngineSwitch -Root $root -State $state -Config $Config
                return (New-OpenPathDnsEngineOutcome -Status Failed -ReasonCode 'dns-engine-switch-interrupted' -Report 'dns_engine_switch_failed')
            })
    }
    catch {
        Write-OpenPathLog "Recovering the DNS engine switch failed: $_" -Level ERROR
        return [pscustomobject]@{ Status = 'Failed'; Engine = ''; ReasonCode = 'dns-engine-error' }
    }
}

function Invoke-OpenPathDnsEngineReturnToAcrylic {
    <#
    .SYNOPSIS
    Puts Acrylic back before a build that does not know openpathd replaces this one. Never throws.
    .DESCRIPTION
    For a caller that already holds the AgentUpdate lock.
    .OUTPUTS
    Status (Unchanged, Skipped, Postponed, Switched, Failed), Engine and ReasonCode.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config,
        [string]$OpenPathRoot = ''
    )

    try {
        $root = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
        return (Invoke-OpenPathDnsEngineLocked -Root $root -Lock UpdateCycle -TimeoutMilliseconds 120000 -Action {
                $Config = Get-OpenPathDnsEngineConfig -Config $Config
                $state = Get-OpenPathDnsEngineState -OpenPathRoot $root
                if ($state.Phase -eq 'switching') {
                    $null = Undo-OpenPathDnsEngineSwitch -Root $root -State $state -Config $Config
                    $state = Get-OpenPathDnsEngineState -OpenPathRoot $root
                }
                if ($state.ActiveEngine -ne 'openpathd') {
                    return (New-OpenPathDnsEngineOutcome -Status Unchanged -ReasonCode 'dns-engine-current')
                }
                if ((Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $root).PortalModeActive) {
                    return (New-OpenPathDnsEngineOutcome -Status Skipped -ReasonCode 'dns-engine-captive-portal')
                }
                return (Switch-OpenPathDnsEngine -Root $root -State $state -Engine acrylic -TargetSha256 'acrylic' `
                        -NetworkName @(Get-OpenPathDnsEngineModeDomain -Root $root -Config $Config) -Config $Config)
            })
    }
    catch {
        Write-OpenPathLog "Returning to the Acrylic DNS engine failed: $_" -Level ERROR
        return [pscustomobject]@{ Status = 'Failed'; Engine = ''; ReasonCode = 'dns-engine-error' }
    }
}

function Invoke-OpenPathDnsEngineFallbackStep {
    # previous binary, then Acrylic, then give up and leave openpathd to be repaired
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Reason,
        [AllowNull()][object]$Config
    )

    $state = Get-OpenPathDnsEngineState -OpenPathRoot $Root
    if ($state.Phase -eq 'switching') { return (New-OpenPathDnsEngineOutcome -Status Skipped -ReasonCode 'dns-engine-switching') }
    if ($state.ActiveEngine -ne 'openpathd') { return (New-OpenPathDnsEngineOutcome -Status Skipped -ReasonCode 'dns-engine-not-openpathd') }
    # Another program on port 53 stops any engine, so it is no reason to change.
    $listener = Get-OpenPathDnsListenerProxyState -Engine openpathd -ProcessName 'openpathd' -ServiceStatus 'Running'
    if ($listener.State -eq 'port-conflict' -and $listener.ListenerProcessName -ne 'AcrylicService') {
        return (New-OpenPathDnsEngineOutcome -Status Skipped -ReasonCode 'dns-engine-port-conflict')
    }
    if (Test-OpenPathDnsEngineDrift -State $state) { Repair-OpenPathDnsEngineBootState -State $state }
    if (-not (Test-OpenPathDnsEngineServing -Root $Root -Engine openpathd)) {
        return (New-OpenPathDnsEngineOutcome -Status Unchanged -ReasonCode 'dns-engine-serving')
    }

    $Config = Get-OpenPathDnsEngineConfig -Config $Config
    $current = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.exe'
    $failed = if ($current) { $current } else { [string]$state.BinarySha256 }
    $failure = New-OpenPathDnsEngineFailure -BinarySha256 $failed -Reason $Reason
    Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change @{ phase = 'switching'; lastFailure = $failure }
    $settled = @{ phase = 'stable'; lastFailure = $failure }

    $previous = Get-OpenPathDnsEngineFileHash -Root $Root -RelativePath 'bin/openpathd.prev.exe'
    if ($previous -and $previous -eq $state.PreviousSha256 -and $previous -ne $current) {
        $null = Stop-OpenPathDnsEngineProcess -Engine openpathd
        if (Restore-OpenPathDnsEnginePreviousBinary -Root $Root -PreviousSha256 $previous) {
            $settled.binarySha256 = $previous
            $settled.previousSha256 = ''
            $null = Update-OpenPathIntegrityEntry -Path (Get-OpenPathDnsEngineBinaryPath -Root $Root) -ExpectedSha256 $previous
            if ((Start-OpenPathDnsEngineProcess -Engine openpathd) -and -not (Test-OpenPathDnsEngineServing -Root $Root -Engine openpathd)) {
                Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change $settled
                return (New-OpenPathDnsEngineOutcome -Status Switched -ReasonCode 'dns-engine-previous-binary' -Report 'dns_engine_switch_failed')
            }
        }
    }

    if (Get-AcrylicPath) {
        $check = Enable-OpenPathDnsEngineAcrylic -Root $Root -Config $Config
        if (-not $check) {
            $settled.activeEngine = 'acrylic'
            Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change $settled
            $null = Set-OpenPathDnsEngineBootState -Engine acrylic
            $null = Clear-OpenPathDnsClientCache
            Start-OpenPathDnsEngineWorker
            return (New-OpenPathDnsEngineOutcome -Status Switched -ReasonCode 'dns-engine-returned-to-acrylic' -Report 'dns_engine_returned_to_acrylic')
        }
        Write-OpenPathLog "Acrylic could not take over check=$check" -Level ERROR
    }

    Set-OpenPathDnsEngineRecord -Root $Root -State $state -Change $settled
    if (Set-OpenPathDnsEngineBootState -Engine openpathd) { $null = Start-OpenPathDnsEngineProcess -Engine openpathd }
    return (New-OpenPathDnsEngineOutcome -Status Failed -ReasonCode 'dns-engine-fallback-failed' -Report 'dns_engine_switch_failed')
}

function Invoke-OpenPathDnsEngineFallback {
    <#
    .SYNOPSIS
    Gets DNS back when openpathd does not run or does not answer. Never throws.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Reason,
        [AllowNull()][object]$Config,
        [string]$OpenPathRoot = ''
    )

    try {
        $root = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
        return (Invoke-OpenPathDnsEngineLocked -Root $root -TimeoutMilliseconds 60000 -Action {
                Invoke-OpenPathDnsEngineFallbackStep -Root $root -Reason $Reason -Config $Config
            })
    }
    catch {
        Write-OpenPathLog "The DNS engine fallback failed: $_" -Level ERROR
        return [pscustomobject]@{ Status = 'Failed'; Engine = ''; ReasonCode = 'dns-engine-error' }
    }
}
