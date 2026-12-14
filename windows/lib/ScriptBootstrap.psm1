# OpenPath Script Bootstrap Module for Windows
# Centralizes standalone script initialization for PowerShell entrypoints.

$script:OpenPathCanonicalModuleOrder = @(
    'PolicyStore',
    'RequestSetup.State',
    'DNS',
    'Network',
    'Services',
    'Browser',
    'CaptivePortal',
    'AppControl',
    'Firewall',
    'Update.Runtime'
)

function Get-OpenPathCanonicalModuleOrder {
    <#
    .SYNOPSIS
        Returns the canonical top-level module load order for OpenPath runtime scripts.
    #>
    [CmdletBinding()]
    param()

    return @($script:OpenPathCanonicalModuleOrder)
}

function Get-OpenPathScriptSessionProfile {
    <#
    .SYNOPSIS
        Resolves the module list for a named standalone script session profile.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Profile
    )

    $profiles = @{
        'Cli' = @('DNS', 'Services', 'Browser', 'CaptivePortal', 'AppControl', 'Firewall')
        'Watchdog' = @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal', 'AppControl')
        'Update' = @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal')
        'CaptivePortalRecovery' = @('DNS', 'Firewall', 'CaptivePortal')
        'Enrollment' = @('Browser')
        'TokenRotation' = @('Browser')
        'SseListener' = @()
        'HealthGate' = @('DNS', 'Network', 'Services', 'Browser', 'CaptivePortal', 'AppControl', 'Firewall', 'Update.Runtime')
    }

    if (-not $profiles.ContainsKey($Profile)) {
        throw "Unknown OpenPath script session profile: $Profile"
    }

    return @($profiles[$Profile])
}

function Initialize-OpenPathScriptSession {
    <#
    .SYNOPSIS
        Imports OpenPath modules for a standalone script session and validates required commands.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string[]]$DependentModules = @(),

        [string[]]$RequiredCommands = @(),

        [string]$ScriptName = 'OpenPath script',

        [string]$Profile = ''
    )

    $orderedModules = @($DependentModules)
    if (-not [string]::IsNullOrWhiteSpace($Profile)) {
        $orderedModules = @($orderedModules) + @(Get-OpenPathScriptSessionProfile -Profile $Profile)
    }

    $uniqueModules = @()
    $seenModules = @{}
    foreach ($moduleName in @($orderedModules)) {
        if (-not $moduleName) {
            continue
        }
        $moduleKey = [string]$moduleName
        if ($seenModules.ContainsKey($moduleKey)) {
            continue
        }
        $seenModules[$moduleKey] = $true
        $uniqueModules += $moduleKey
    }

    $canonicalModules = @()
    foreach ($canonicalName in $script:OpenPathCanonicalModuleOrder) {
        if ($seenModules.ContainsKey($canonicalName)) {
            $canonicalModules += $canonicalName
            $seenModules.Remove($canonicalName)
        }
    }
    foreach ($moduleName in $uniqueModules) {
        if ($seenModules.ContainsKey($moduleName)) {
            $canonicalModules += $moduleName
            $seenModules.Remove($moduleName)
        }
    }
    $orderedModules = @($canonicalModules)

    foreach ($moduleName in @($orderedModules)) {
        if (-not $moduleName -or $moduleName -in @('Common', 'ScriptBootstrap')) {
            continue
        }

        Import-Module (Join-Path $OpenPathRoot "lib\$moduleName.psm1") -Force -Global -ErrorAction Stop
    }

    # Import Common globally after dependent modules so exported helpers stay
    # visible in standalone script sessions. Avoid -Force here: reloading
    # Common unloads modules that depend on it in the same session.
    Import-Module (Join-Path $OpenPathRoot 'lib\Common.psm1') -Global -ErrorAction Stop

    $missingCommands = @(
        $RequiredCommands | Where-Object {
            -not (Get-Command -Name $_ -ErrorAction SilentlyContinue)
        }
    )

    if ($missingCommands.Count -gt 0) {
        throw "$ScriptName failed to import required commands: $($missingCommands -join ', ')"
    }

    return $true
}

Export-ModuleMember -Function @(
    'Initialize-OpenPathScriptSession',
    'Get-OpenPathCanonicalModuleOrder',
    'Get-OpenPathScriptSessionProfile'
)
