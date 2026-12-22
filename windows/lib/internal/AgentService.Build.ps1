# Whether the staged openpathd binary and the scripts that drive it may be trusted.
#
# Every check fails closed, and each file is read once: the bytes that are hashed
# are the bytes that are parsed.

$script:OpenPathAgentServiceExecutableEntry = 'agent/prebuilt/openpathd.exe'
$script:OpenPathAgentServiceMetadataEntry = 'agent/prebuilt/openpathd.prebuilt.json'
$script:OpenPathAgentServiceScripts = @(
    'lib/internal/AgentService.Build.ps1',
    'lib/internal/DNS.AgentService.ps1'
)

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
