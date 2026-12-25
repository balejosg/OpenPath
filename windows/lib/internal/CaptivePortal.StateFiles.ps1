# Single owner of the captive-portal state-file read (marker + observation JSON
# under data\). Used by CaptivePortal.psm1 (admin context) and by
# NativeHost.Actions.CaptivePortal.ps1 (unelevated native host; staged via
# NativeHost.ArtifactCatalog.ps1). Pure read-only helper: returns $null when the
# file is absent, empty, or unparseable. Path derivation deliberately stays with
# the callers (see the data/ state-store refactor plan). The same reader and the
# timestamp parser serve the native host's navigation-policy state reads.

function Read-OpenPathCaptivePortalStateJson {
    <#
    .SYNOPSIS
        Reads and deserializes a captive-portal state JSON file (marker or observation).
    .PARAMETER Path
        Full path to the JSON state file.
    .OUTPUTS
        PSCustomObject or $null
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path $Path -ErrorAction SilentlyContinue)) {
        return $null
    }

    try {
        $raw = Get-Content $Path -Raw -ErrorAction Stop
        if (-not $raw) {
            return $null
        }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function ConvertTo-OpenPathUtcTimestamp {
    <#
    .SYNOPSIS
        Reads a state-file timestamp as UTC, independently of culture and PowerShell edition.
    .DESCRIPTION
        ConvertFrom-Json returns [DateTime] on PowerShell 7 and a string on 5.1.
        A timestamp without an explicit offset is ambiguous and yields $null, as
        does anything that is not an ISO 8601 date-time.
    #>
    param([AllowNull()][object]$Value)

    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [System.DateTimeKind]::Unspecified) { return $null }
        return $Value.ToUniversalTime()
    }
    if ($Value -isnot [string] -or $Value -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})$') {
        return $null
    }

    $parsed = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $null
    }
    return $parsed.UtcDateTime
}
