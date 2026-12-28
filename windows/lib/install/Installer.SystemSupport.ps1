# Read-only installer system-support pre-check.
# Verifies whether this Windows installation can enforce application control
# when required, without writing files, stopping services, or using the network.

if (-not (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $appControlChannelPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\AppControl.Channel.ps1'
    if (Test-Path -LiteralPath $appControlChannelPath -PathType Leaf) {
        . $appControlChannelPath
    }
}

function Test-OpenPathInstallerSystemSupport {
    <#
    .SYNOPSIS
        Checks whether this Windows installation can satisfy the requested app-control posture.
    .DESCRIPTION
        Pure read-only pre-check executed before existing-install cleanup and before any
        mutation. Writes nothing, stops no services, and makes no network requests.
    #>
    [CmdletBinding()]
    param(
        [bool]$AppControlRequired = $false,

        [AllowNull()]
        [object]$Config = $null,

        [string]$OpenPathRoot = ''
    )

    if (-not $AppControlRequired) {
        return [PSCustomObject][ordered]@{
            Supported   = $true
            Channel     = 'None'
            ReasonCode  = ''
            WarningCode = ''
        }
    }

    # The installer creates a new configuration, so the pre-check must not let
    # the selector read a previous installation's config.json. Without a Config
    # argument it evaluates the selector with an empty configuration.
    $selectorConfig = if ($null -ne $Config) { $Config } else { [pscustomobject]@{} }
    $channelInfo = Get-OpenPathAppControlChannel -Config $selectorConfig -OpenPathRoot $OpenPathRoot
    $channel = if ($channelInfo -and $channelInfo.PSObject.Properties['Channel']) {
        [string]$channelInfo.Channel
    }
    else {
        'None'
    }
    $channelReason = if ($channelInfo -and $channelInfo.PSObject.Properties['ReasonCode']) {
        [string]$channelInfo.ReasonCode
    }
    else {
        ''
    }

    if ($channel -eq 'None') {
        return [PSCustomObject][ordered]@{
            Supported   = $false
            Channel     = 'None'
            ReasonCode  = 'install_unsupported_app_control'
            WarningCode = ''
        }
    }

    if ($channel -eq 'GroupPolicy' -and $channelReason -eq 'appcontrol_edition_not_enforced') {
        return [PSCustomObject][ordered]@{
            Supported   = $true
            Channel     = 'GroupPolicy'
            ReasonCode  = ''
            WarningCode = 'appcontrol_edition_not_enforced'
        }
    }

    return [PSCustomObject][ordered]@{
        Supported   = $true
        Channel     = $channel
        ReasonCode  = ''
        WarningCode = ''
    }
}
