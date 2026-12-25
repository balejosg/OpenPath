# Student-readable projections of two restricted agent states, read by the
# unelevated native host: whether a captive portal is in progress
# (data\captive-portal-public.json) and whether DNS filtering failed open
# (data\dns-failure-mode-public.json). The originals stay closed to students; each
# projection carries only what the host needs. Used by CaptivePortal.psm1,
# DNS.ControlPlaneValve.ps1, Watchdog.Runtime.ps1 and Browser.FirefoxNativeHost.psm1.
# A projection failure is logged and never fails the original write or removal.

# Common.psm1 exports only part of CapabilityStorage.ps1: Join-... is the one that tells a partial view apart.
if (-not (Get-Command -Name 'Join-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue) -or
    -not (Get-Command -Name 'Set-OpenPathCapabilityStorageAcl' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'CapabilityStorage.ps1')
}
if (-not (Get-Command -Name 'ConvertTo-OpenPathUtcTimestamp' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'CaptivePortal.StateFiles.ps1')
}
if (-not (Get-Command -Name 'Write-OpenPathAtomicTextFile' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'Common.Config.ps1')
}

function Write-OpenPathPublicStateFile {
    # writes a projection when its content differs and then applies the student read ACE (a rewrite can drop it);
    # an up-to-date one is only touched when that ACE is missing
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Content,
        [string]$OpenPathRoot = ''
    )

    try {
        $path = Get-OpenPathCapabilityStoragePath -Name $Name -OpenPathRoot $OpenPathRoot
        $parent = Split-Path $path -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
        }
        $current = if (Test-Path -LiteralPath $path) { [string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop) } else { $null }
        if ($current -cne $Content) {
            Write-OpenPathAtomicTextFile -Path $path -Content $Content -NoTrailingNewline
        }
        elseif (Test-OpenPathCapabilityStorageAcl -Path $path -Profile StudentStateRead) {
            return
        }
        Set-OpenPathCapabilityStorageAcl -Path $path -Profile StudentStateRead | Out-Null
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Could not publish the public state $Name`: $_" -Level WARN
        }
    }
}

function Remove-OpenPathPublicStateFile {
    # withdraws a projection; an absent file is not an error
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$OpenPathRoot = ''
    )

    try {
        $path = Get-OpenPathCapabilityStoragePath -Name $Name -OpenPathRoot $OpenPathRoot
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        }
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Could not withdraw the public state $Name`: $_" -Level WARN
        }
    }
}

function Set-OpenPathCaptivePortalPublicState {
    <#
    .SYNOPSIS
    Publishes that a captive portal is in progress until the marker's expiry.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][DateTime]$ExpiresAt,
        [string]$OpenPathRoot = ''
    )

    $content = [ordered]@{ active = $true; expiresAt = $ExpiresAt.ToUniversalTime().ToString('o') } | ConvertTo-Json -Compress
    Write-OpenPathPublicStateFile -Name CaptivePortalPublicState -Content $content -OpenPathRoot $OpenPathRoot
}

function Clear-OpenPathCaptivePortalPublicState {
    <#
    .SYNOPSIS
    Withdraws the public captive portal state.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    Remove-OpenPathPublicStateFile -Name CaptivePortalPublicState -OpenPathRoot $OpenPathRoot
}

function Set-OpenPathDnsFailureModePublicState {
    <#
    .SYNOPSIS
    Publishes that DNS filtering failed open, with an expiry.
    .DESCRIPTION
    A program that holds the file open stops the agent from deleting it, so the projection
    stops counting by itself. -KeepCurrent leaves the published expiry alone while at least
    half of the lifetime is left.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = '',
        [switch]$KeepCurrent
    )

    $lifetime = [TimeSpan]::FromMinutes(10)
    $now = (Get-Date).ToUniversalTime()
    $expiresAt = $now + $lifetime

    if ($KeepCurrent) {
        $path = Get-OpenPathCapabilityStoragePath -Name DnsFailureModePublicState -OpenPathRoot $OpenPathRoot
        $published = Read-OpenPathCaptivePortalStateJson -Path $path
        if ($published -and $published.PSObject.Properties['expiresAt']) {
            $current = ConvertTo-OpenPathUtcTimestamp -Value $published.expiresAt
            if ($null -ne $current -and ($current - $now).Ticks -ge ($lifetime.Ticks / 2) -and ($current - $now) -le $lifetime) {
                $expiresAt = $current
            }
        }
    }

    $content = [ordered]@{ mode = 'open'; expiresAt = $expiresAt.ToString('o') } | ConvertTo-Json -Compress
    Write-OpenPathPublicStateFile -Name DnsFailureModePublicState -Content $content -OpenPathRoot $OpenPathRoot
}

function Clear-OpenPathDnsFailureModePublicState {
    <#
    .SYNOPSIS
    Withdraws the public DNS failure mode state.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    Remove-OpenPathPublicStateFile -Name DnsFailureModePublicState -OpenPathRoot $OpenPathRoot
}

function Sync-OpenPathPublicStateProjections {
    <#
    .SYNOPSIS
    Reconciles both projections with their restricted originals: recreates a missing or different one, renews the
    DNS failure mode one before it expires and deletes a stale one.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    $dataRoot = Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot

    $marker = Read-OpenPathCaptivePortalStateJson -Path (Join-OpenPathCapabilityStoragePath -Parent $dataRoot -Child 'captive-portal-active.json')
    $expiresAt = $null
    if ($marker -and $marker.PSObject.Properties['expiresAt'] -and
        -not ($marker.PSObject.Properties['active'] -and $marker.active -is [bool] -and -not $marker.active)) {
        $expiresAt = ConvertTo-OpenPathUtcTimestamp -Value $marker.expiresAt
    }
    if ($null -ne $expiresAt -and $expiresAt -gt (Get-Date).ToUniversalTime()) {
        Set-OpenPathCaptivePortalPublicState -ExpiresAt $expiresAt -OpenPathRoot $OpenPathRoot
    }
    else {
        Clear-OpenPathCaptivePortalPublicState -OpenPathRoot $OpenPathRoot
    }

    $failureMode = Read-OpenPathCaptivePortalStateJson -Path (Join-OpenPathCapabilityStoragePath -Parent $dataRoot -Child 'dns-failure-mode.json')
    if ($failureMode -and $failureMode.PSObject.Properties['mode'] -and ([string]$failureMode.mode) -eq 'open') {
        Set-OpenPathDnsFailureModePublicState -OpenPathRoot $OpenPathRoot -KeepCurrent
    }
    else {
        Clear-OpenPathDnsFailureModePublicState -OpenPathRoot $OpenPathRoot
    }
}
