if (-not (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $capabilityStoragePath = Join-Path $PSScriptRoot 'CapabilityStorage.ps1'
    if (Test-Path $capabilityStoragePath -ErrorAction SilentlyContinue) {
        . $capabilityStoragePath
    }
}

if (-not (Get-Variable -Name OpenPathRuntimeDependencyQueueVersion -Scope Script -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $runtimeDependencyProtocolPath = Join-Path $PSScriptRoot 'RuntimeDependency.Protocol.ps1'
    if (Test-Path $runtimeDependencyProtocolPath -ErrorAction SilentlyContinue) {
        . $runtimeDependencyProtocolPath
    }
}

function Get-OpenPathRuntimeDependencyQueuePath {
    # returns the capability storage directory used to hold per-request queue json files
    [CmdletBinding()]
    param()

    return (Get-OpenPathCapabilityStoragePath -Name RuntimeDependencyQueue)
}

function Find-OpenPathRuntimeDependencyQueueRequest {
    # scans queue json files for an existing entry matching the anchor/dependency/requestType triple; returns the file path or empty string
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$AnchorHost,
        [Parameter(Mandatory = $true)][string]$DependencyHost,
        [Parameter(Mandatory = $true)][string]$RequestType,
        [string]$QueuePath = (Get-OpenPathRuntimeDependencyQueuePath)
    )

    if (-not (Test-Path $QueuePath -ErrorAction SilentlyContinue)) { return '' }

    foreach ($requestFile in @(Get-ChildItem -Path $QueuePath -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)) {
        try {
            $request = Get-Content $requestFile.FullName -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $queuedAnchor = Normalize-OpenPathRuntimeDependencyHost -Value $request.anchorHost
            $queuedDependency = Normalize-OpenPathRuntimeDependencyHost -Value $request.dependencyHost
            $queuedRequestType = if ($request.requestType -is [string]) { ([string]$request.requestType).Trim().ToLowerInvariant() } else { '' }
            if ($queuedAnchor -eq $AnchorHost -and $queuedDependency -eq $DependencyHost -and $queuedRequestType -eq $RequestType) {
                return $requestFile.FullName
            }
        }
        catch {
            continue
        }
    }

    return ''
}

function Write-OpenPathRuntimeDependencyQueueRequest {
    # validates and normalizes the triple, deduplicates against existing queue files, then writes a new guid-named json request file; returns the path
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$AnchorHost,
        [Parameter(Mandatory = $true)][string]$DependencyHost,
        [Parameter(Mandatory = $true)][string]$RequestType,
        [string]$QueuePath = (Get-OpenPathRuntimeDependencyQueuePath)
    )

    $normalizedAnchor = Normalize-OpenPathRuntimeDependencyHost -Value $AnchorHost
    $normalizedDependency = Normalize-OpenPathRuntimeDependencyHost -Value $DependencyHost
    $normalizedRequestType = if ($RequestType -is [string]) { ([string]$RequestType).Trim().ToLowerInvariant() } else { '' }
    if (-not $normalizedAnchor -or -not $normalizedDependency -or -not $normalizedRequestType) {
        throw 'Invalid runtime dependency queue request'
    }

    Ensure-OpenPathCapabilityStorageDirectory -Path $QueuePath | Out-Null

    $existingRequestPath = Find-OpenPathRuntimeDependencyQueueRequest `
        -AnchorHost $normalizedAnchor `
        -DependencyHost $normalizedDependency `
        -RequestType $normalizedRequestType `
        -QueuePath $QueuePath
    if ($existingRequestPath) { return $existingRequestPath }

    $requestId = [Guid]::NewGuid().ToString('N')
    $requestPath = Join-Path $QueuePath "$requestId.json"
    @{
        version = $script:OpenPathRuntimeDependencyQueueVersion
        queuedAt = (Get-Date).ToUniversalTime().ToString('o')
        anchorHost = $normalizedAnchor
        dependencyHost = $normalizedDependency
        requestType = $normalizedRequestType
        source = $script:OpenPathRuntimeDependencySourceFirefoxWebRequestLocal
    } | ConvertTo-Json -Depth 6 | Set-Content $requestPath -Encoding UTF8 -Force

    return $requestPath
}

function Read-OpenPathRuntimeDependencyQueueRequestText {
    # returns the text of one queue file, or $null when it is larger than $MaxBytes; throws when the file cannot be read
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [int]$MaxBytes = 16384
    )

    # Write sharing is not granted, so a file somebody is still writing is not judged half written.
    $share = [System.IO.FileShare]::Read -bor [System.IO.FileShare]::Delete
    $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        if ($stream.Length -gt $MaxBytes) { return $null }

        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8, $true)
        $buffer = New-Object char[] $MaxBytes
        $length = $reader.ReadBlock($buffer, 0, $MaxBytes)
        return (New-Object string($buffer, 0, $length))
    }
    finally {
        $stream.Dispose()
    }
}

function Read-OpenPathRuntimeDependencyQueueRequests {
    # reads all json files from the queue directory sorted by write time; returns File/Request/RejectReason envelopes.
    # RejectReason is set (and Request is $null) for content that can never become valid; unreadable files are omitted and stay on disk.
    [CmdletBinding()]
    param([string]$QueuePath = (Get-OpenPathRuntimeDependencyQueuePath))

    if (-not (Test-Path $QueuePath -ErrorAction SilentlyContinue)) { return @() }

    return @(
        foreach ($requestFile in @(Get-ChildItem -Path $QueuePath -Filter '*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTimeUtc)) {
            try {
                $text = Read-OpenPathRuntimeDependencyQueueRequestText -Path $requestFile.FullName
            }
            catch {
                # Locked, denied or already gone: temporary, so a later batch retries it.
                continue
            }

            $request = $null
            $rejectReason = ''
            if ($null -eq $text) {
                $rejectReason = 'too-large'
            }
            elseif (-not $text.Trim().StartsWith('{')) {
                # Checked on the text because PowerShell 7 unrolls a one-element array into its object.
                $rejectReason = 'not-an-object'
            }
            else {
                try {
                    $request = $text | ConvertFrom-Json -ErrorAction Stop
                    if ($request -isnot [System.Management.Automation.PSCustomObject]) {
                        $request = $null
                        $rejectReason = 'not-an-object'
                    }
                }
                catch {
                    $rejectReason = 'invalid-json'
                }
            }

            [PSCustomObject]@{
                File = $requestFile.FullName
                Request = $request
                RejectReason = $rejectReason
            }
        }
    )
}

function Remove-OpenPathRuntimeDependencyQueueRequest {
    # deletes the queue json file at $Path; silently ignores errors
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

function Invoke-OpenPathRuntimeDependencyQueue {
    # drains all queue files, merges them into the overlay via update, and persists the overlay when changed; returns Changed, Processed, Rejected, LimitRejected, Rejections, OverlayWriteMs
    [CmdletBinding()]
    param(
        [string[]]$WhitelistedDomains = @(),
        [string[]]$BlockedSubdomains = @(),
        [AllowNull()][AllowEmptyCollection()][string[]]$ExplicitDomains = @(),
        [string]$QueuePath = (Get-OpenPathRuntimeDependencyQueuePath)
    )

    $result = [ordered]@{
        Changed = $false
        Processed = 0
        Rejected = 0
        LimitRejected = 0
        Rejections = @()
        OverlayWriteMs = 0
        QueuePath = $QueuePath
    }

    if (-not (Test-Path $QueuePath -ErrorAction SilentlyContinue)) {
        return [PSCustomObject]$result
    }

    $requests = @()
    foreach ($requestEnvelope in @(Read-OpenPathRuntimeDependencyQueueRequests -QueuePath $QueuePath)) {
        if ($requestEnvelope.RejectReason) {
            $result['Rejected'] = [int]$result['Rejected'] + 1
            # Neither the file name nor its content is logged: both are chosen by the user.
            Write-OpenPathLog "Rejected runtime dependency queue request: reason=$($requestEnvelope.RejectReason)" -Level WARN
        }
        else {
            $requests += $requestEnvelope.Request
        }
        Remove-OpenPathRuntimeDependencyQueueRequest -Path $requestEnvelope.File
    }

    $settings = Get-OpenPathRuntimeDependencyOverlaySettings
    $overlayResult = Update-OpenPathRuntimeDependencyOverlay `
        -Entries @(Read-OpenPathRuntimeDependencyOverlay) `
        -Requests $requests `
        -WhitelistedDomains $WhitelistedDomains `
        -BlockedSubdomains $BlockedSubdomains `
        -ExplicitDomains $ExplicitDomains `
        -Capacity $settings.Capacity `
        -TtlDays $settings.TtlDays `
        -MaxPerAnchor $settings.MaxPerAnchor `
        -RateLimit $settings.RateLimit `
        -RateWindowMinutes $settings.RateWindowMinutes `
        -AuditPath $settings.AuditPath

    $result['Processed'] = [int]$overlayResult.Processed
    $result['Rejected'] = [int]$result['Rejected'] + [int]$overlayResult.Rejected
    $result['LimitRejected'] = [int]$overlayResult.LimitRejected
    $result['Rejections'] = @($overlayResult.Rejections)
    $result['Changed'] = [bool]$overlayResult.Changed

    if ($result['Changed']) {
        $overlayStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        Write-OpenPathRuntimeDependencyOverlay -Entries @($overlayResult.Entries)
        $overlayStopwatch.Stop()
        $result['OverlayWriteMs'] = [int]$overlayStopwatch.ElapsedMilliseconds
    }

    return [PSCustomObject]$result
}
