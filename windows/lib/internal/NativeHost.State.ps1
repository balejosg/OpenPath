# Guard on the function this file actually consumes: a context that already
# imported Common may expose FromFile without FromLines, and the old guard would
# then skip loading the parser and break Get-WhitelistSections at runtime.
if (-not (Get-Command -Name 'Get-OpenPathWhitelistSectionsFromLines' -ErrorAction SilentlyContinue)) {
    $whitelistSectionsCandidatePaths = @()
    if ($PSScriptRoot) {
        $whitelistSectionsCandidatePaths += (Join-Path $PSScriptRoot 'Common.Whitelist.Sections.ps1')
    }
    if (Get-Variable -Name OpenPathRoot -Scope Script -ErrorAction SilentlyContinue) {
        $whitelistSectionsCandidatePaths += (Join-Path $script:OpenPathRoot 'lib\internal\Common.Whitelist.Sections.ps1')
    }
    foreach ($whitelistSectionsCandidatePath in ($whitelistSectionsCandidatePaths | Where-Object { $_ } | Select-Object -Unique)) {
        if (Test-Path $whitelistSectionsCandidatePath -ErrorAction SilentlyContinue) {
            . $whitelistSectionsCandidatePath
            break
        }
    }
}

function Read-NativeState {
    # reads and parses the native host state json file; returns an empty object when the file is missing or unreadable.
    if (-not (Test-Path $script:StatePath)) {
        return [PSCustomObject]@{}
    }

    try {
        return Get-Content $script:StatePath -Raw | ConvertFrom-Json
    }
    catch {
        Write-NativeHostLog "Failed to parse native state: $_"
        return [PSCustomObject]@{}
    }
}

function Get-WhitelistSections {
    # returns the native whitelist mirror sections via the shared owner parser
    # (Common.Whitelist.Sections.ps1). Unlike the old inline copy this includes
    # IsDisabled (additive; the entry parsing is byte-identical because sentinel
    # lines start with '#' and were already skipped as comments).
    if (-not (Test-Path $script:WhitelistPath -PathType Leaf -ErrorAction SilentlyContinue)) {
        $missing = Get-OpenPathWhitelistSectionsFromLines -Lines @()
        $missing | Add-Member -NotePropertyName PolicyKnown -NotePropertyValue $false -Force
        $missing | Add-Member -NotePropertyName PolicyVersion -NotePropertyValue '' -Force
        return $missing
    }

    try {
        $whitelistBytes = [System.IO.File]::ReadAllBytes($script:WhitelistPath)
        $text = [System.Text.Encoding]::UTF8.GetString($whitelistBytes)
        $sections = Get-OpenPathWhitelistSectionsFromLines -Lines @($text -split "`r?`n")
        # Note: assigning an empty [byte[]] from an if-expression unrolls to
        # $null, which would make the Array.Copy below throw whenever the state
        # file is missing; keep the imperative form.
        $stateBytes = [byte[]]@()
        if (Test-Path $script:StatePath -PathType Leaf -ErrorAction SilentlyContinue) {
            $stateBytes = [System.IO.File]::ReadAllBytes($script:StatePath)
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $stream = [System.IO.MemoryStream]::new()
        try {
            $stream.Write($whitelistBytes, 0, $whitelistBytes.Length)
            $stream.WriteByte(0)
            $stream.Write($stateBytes, 0, $stateBytes.Length)
            if ((Get-Command -Name 'Initialize-NativeHostCaptivePortalSupportFiles' -ErrorAction SilentlyContinue) -and
                -not (Get-Command -Name 'Read-OpenPathCaptivePortalStateJson' -ErrorAction SilentlyContinue)) {
                try {
                    Initialize-NativeHostCaptivePortalSupportFiles -Only 'CaptivePortal.StateFiles.ps1'
                }
                catch {
                    Write-NativeHostLog "Could not load CaptivePortal.StateFiles.ps1 for policy version markers: $_"
                }
            }
            $markerHelpersReady =
                (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue) -and
                (Get-Command -Name 'Read-OpenPathCaptivePortalStateJson' -ErrorAction SilentlyContinue) -and
                (Get-Command -Name 'ConvertTo-OpenPathUtcTimestamp' -ErrorAction SilentlyContinue)
            if ($markerHelpersReady) {
                if ((Get-Command -Name 'Test-NativeHostPortalInProgress' -ErrorAction SilentlyContinue) -and (Test-NativeHostPortalInProgress)) {
                    $portalMarker = [System.Text.Encoding]::UTF8.GetBytes('@portal-active')
                    $stream.WriteByte(0)
                    $stream.Write($portalMarker, 0, $portalMarker.Length)
                }
                if ((Get-Command -Name 'Test-NativeHostDnsFailureModeOpen' -ErrorAction SilentlyContinue) -and (Test-NativeHostDnsFailureModeOpen)) {
                    $failOpenMarker = [System.Text.Encoding]::UTF8.GetBytes('@dns-fail-open')
                    $stream.WriteByte(0)
                    $stream.Write($failOpenMarker, 0, $failOpenMarker.Length)
                }
            }
            $version = -join ($sha.ComputeHash($stream.ToArray()) | ForEach-Object { $_.ToString('x2') })
        }
        finally {
            $stream.Dispose()
            $sha.Dispose()
        }
        $sections | Add-Member -NotePropertyName PolicyKnown -NotePropertyValue $true -Force
        $sections | Add-Member -NotePropertyName PolicyVersion -NotePropertyValue $version -Force
        return $sections
    }
    catch {
        $failed = Get-OpenPathWhitelistSectionsFromLines -Lines @()
        $failed | Add-Member -NotePropertyName PolicyKnown -NotePropertyValue $false -Force
        $failed | Add-Member -NotePropertyName PolicyVersion -NotePropertyValue '' -Force
        return $failed
    }
}

function Resolve-DomainIp {
    # returns the first IP address string from a DNS lookup of $Domain, or $null when resolution fails or returns no A record.
    param(
        [string]$Domain
    )

    try {
        $record = Resolve-DnsName -Name $Domain -DnsOnly -ErrorAction Stop |
            Where-Object { $_.IPAddress } |
            Select-Object -First 1
        if ($record -and $record.IPAddress) {
            return [string]$record.IPAddress
        }
    }
    catch {
        return $null
    }

    return $null
}
