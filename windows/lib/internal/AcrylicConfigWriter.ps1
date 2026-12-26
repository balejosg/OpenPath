function Set-AcrylicGlobalSetting {
    # updates or inserts a key=value pair in the [GlobalSection] of an acrylic ini content string; returns the modified string.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory = $true)][string]$Key,
        [AllowEmptyString()][string]$Value
    )

    $escapedKey = [regex]::Escape($Key)
    $pattern = "(?m)^$escapedKey=.*$"
    $replacement = "$Key=$Value"
    if ($Content -match $pattern) { return ($Content -replace $pattern, $replacement) }

    $nextSection = [regex]::Match($Content, '(?m)^\[(?!GlobalSection\])[^]]+\]\s*$')
    if ($nextSection.Success) { return $Content.Insert($nextSection.Index, "$replacement`n") }

    return ($Content.TrimEnd() + "`n$replacement`n")
}

function Set-AcrylicAllowedAddress {
    # ensures [AllowedAddressesSection] exists, then sets or inserts a key=value entry; returns the modified string.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][string]$Value
    )

    if ($Content -notmatch '(?m)^\[AllowedAddressesSection\]\s*$') {
        $Content = $Content.TrimEnd() + "`n`n[AllowedAddressesSection]`n"
    }

    $escapedKey = [regex]::Escape($Key)
    $pattern = "(?m)^$escapedKey=.*$"
    $replacement = "$Key=$Value"
    if ($Content -match $pattern) { return ($Content -replace $pattern, $replacement) }

    $allowedSection = [regex]::Match($Content, '(?m)^\[AllowedAddressesSection\]\s*$')
    if ($allowedSection.Success) { return $Content.Insert($allowedSection.Index + $allowedSection.Length, "`n$replacement") }

    return ($Content.TrimEnd() + "`n`n[AllowedAddressesSection]`n$replacement`n")
}

function Invoke-AcrylicPolicyStateLocked {
    # acquires the privileged policy-state file lock via EndpointLocks then runs $Action.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$Action,
        [string]$MutexName = 'Global\OpenPathPolicyStateLock',
        # bounds the wait for the privileged policy-state lock before throwing a timeout error.
        [int]$TimeoutMilliseconds = 15000
    )

    $lockHandle = $null
    try {
        if (-not (Get-Command -Name 'Enter-OpenPathEndpointLock' -ErrorAction SilentlyContinue)) {
            $locksLeaf = Join-Path $PSScriptRoot 'EndpointLocks.ps1'
            if (Test-Path -LiteralPath $locksLeaf -PathType Leaf) {
                . $locksLeaf
            }
        }

        $lockHandle = Enter-OpenPathEndpointLock -Lock PolicyState -Name $MutexName -TimeoutMilliseconds $TimeoutMilliseconds
        if (-not $lockHandle.Acquired) {
            if ($lockHandle.BusyReason -eq 'open_failed' -and $lockHandle.Error) {
                throw $lockHandle.Error
            }
            throw "Timed out waiting for $MutexName"
        }

        return (& $Action)
    }
    finally {
        Exit-OpenPathEndpointLock -Handle $lockHandle
    }
}

function Write-AcrylicTextFile {
    # writes $Content atomically via a temp-then-rename to $Path; refuses to write blank or zero-byte output; returns false when -SkipIfUnchanged detected identical content.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory = $true)][string]$Description,
        [switch]$SkipIfUnchanged
    )

    if ([string]::IsNullOrWhiteSpace($Content)) {
        throw "Refusing to write blank $Description to $Path"
    }

    # Rewriting generated Acrylic files that already hold the identical content
    # costs seconds on large INIs (the affinity mask carries the whole whitelist)
    # and forces downstream reload heuristics; skip the write when nothing moved.
    if ($SkipIfUnchanged -and (Test-Path -LiteralPath $Path -ErrorAction SilentlyContinue)) {
        try {
            $existingContent = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
            if ([string]$existingContent -eq $Content) {
                return $false
            }
        }
        catch {
            # Fall through and rewrite when the existing file cannot be read.
        }
    }

    $directory = Split-Path -Path $Path -Parent
    if ([string]::IsNullOrWhiteSpace($directory)) {
        $directory = (Get-Location).Path
    }
    if (-not (Test-Path -LiteralPath $directory -ErrorAction SilentlyContinue)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }

    $leaf = Split-Path -Path $Path -Leaf
    if ([string]::IsNullOrWhiteSpace($leaf)) {
        $leaf = 'Acrylic.tmp'
    }
    $tempPath = Join-Path $directory (".$leaf.$([guid]::NewGuid().ToString('N')).tmp")

    try {
        [System.IO.File]::WriteAllText($tempPath, $Content, [System.Text.Encoding]::ASCII)
        $writtenFile = Get-Item -LiteralPath $tempPath -Force -ErrorAction Stop
        if ($writtenFile.Length -le 0) {
            throw "Refusing to replace $Description with a zero-byte temporary file at $tempPath"
        }

        Move-Item -LiteralPath $tempPath -Destination $Path -Force
    }
    finally {
        if (Test-Path -LiteralPath $tempPath -ErrorAction SilentlyContinue) {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }

    return $true
}

function Write-AcrylicConfigFile {
    # atomically writes an acrylic ini content string to the given path via the shared atomic text writer.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [switch]$SkipIfUnchanged
    )

    return (Write-AcrylicTextFile -Path $Path -Content $Content -Description 'AcrylicConfiguration.ini' -SkipIfUnchanged:$SkipIfUnchanged)
}

function Write-AcrylicHostsFile {
    # atomically writes an acrylic hosts content string to the given path via the shared atomic text writer.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content,
        [switch]$SkipIfUnchanged
    )

    return (Write-AcrylicTextFile -Path $Path -Content $Content -Description 'AcrylicHosts.txt' -SkipIfUnchanged:$SkipIfUnchanged)
}
