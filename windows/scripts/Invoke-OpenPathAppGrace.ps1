# OpenPath - classroom app grace enforcer
# SYSTEM on-demand task. Runs under Global\OpenPath-AppControl-v1 so it cannot
# race the update cycle's free/class transition.

#Requires -RunAsAdministrator
[CmdletBinding()]
param([string]$OpenPathRoot = '')

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\lib\internal\WindowsRoot.ps1')
if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
    $OpenPathRoot = Split-Path $PSScriptRoot -Parent
}
$OpenPathRoot = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot

try { & (Join-Path $OpenPathRoot 'scripts\Recover-OpenPathAgentUpdate.ps1') -OpenPathRoot $OpenPathRoot } catch { }

Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force
Initialize-OpenPathScriptSession `
    -OpenPathRoot $OpenPathRoot `
    -DependentModules @('AppControl') `
    -RequiredCommands @(
    'Write-OpenPathLog',
    'Set-OpenPathNonAdminAppControl'
) `
    -ScriptName 'Invoke-OpenPathAppGrace.ps1' | Out-Null

Import-Module "$OpenPathRoot\lib\AppControl.Transaction.psm1" -Force -Global
. (Join-Path $OpenPathRoot 'lib\internal\Common.Whitelist.Sections.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\EndpointPolicyState.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\CapabilityStorage.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\AppControl.Catalog.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\AppControl.ClassroomState.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\AppControl.Posture.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\AppControl.Grace.ps1')

$graceLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -TimeoutMilliseconds 15000
if (-not $graceLock.Acquired) {
    Write-OpenPathLog "App grace task skipped: AppControl transaction lock unavailable ($($graceLock.ReasonCode))" -Level WARN
    exit 0
}
try {
    Invoke-OpenPathAppGraceCycle -OpenPathRoot $OpenPathRoot
}
finally {
    Exit-OpenPathAppControlTransaction -Lock $graceLock
}
