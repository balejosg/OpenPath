# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

<#
.SYNOPSIS
    Watchdog script to verify DNS health and auto-recover
.DESCRIPTION
    Runs periodically to ensure Acrylic DNS and firewall are working correctly.
    Attempts auto-recovery if problems are detected.
#>

#Requires -RunAsAdministrator
param([string]$OpenPathRoot = '')

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot '..\lib\internal\WindowsRoot.ps1')
if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
    $OpenPathRoot = Split-Path $PSScriptRoot -Parent
}
$OpenPathRoot = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot

# Repair a tree left mid-update before any module is imported.
try { & (Join-Path $OpenPathRoot 'scripts\Recover-OpenPathAgentUpdate.ps1') -OpenPathRoot $OpenPathRoot } catch { }

. (Join-Path $OpenPathRoot 'lib\internal\Watchdog.FailCount.ps1')
. (Join-Path $OpenPathRoot 'lib\internal\Watchdog.Runtime.ps1')

# Initialize standalone script session via the shared bootstrap helper.
Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force
Initialize-OpenPathScriptSession `
    -OpenPathRoot $OpenPathRoot `
    -DependentModules @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal', 'AppControl') `
    -RequiredCommands @(
    'Write-OpenPathLog',
    'Get-OpenPathConfig',
    'Get-OpenPathRuntimeHealth',
    'Get-OpenPathWhitelistSectionsFromFile',
    'Restore-OpenPathProtectedMode',
    'Send-OpenPathHealthReport',
    'Test-OpenPathIntegrity',
    'Restore-OpenPathIntegrity',
    'Test-OpenPathCaptivePortalModeActive',
    'Test-OpenPathCaptivePortalClassroomDisabled',
    'Close-OpenPathCaptivePortalForDisabledClassroom',
    'Test-OpenPathCaptivePortalMarkerExpired',
    'Test-OpenPathCaptivePortalState',
    'Test-DNSResolution',
    'Test-DNSSinkhole',
    'Test-FirewallActive',
    'Get-AcrylicPath',
    'Set-OpenPathFirewall',
    'Get-OpenPathMissingClientDnsFirewallRules',
    'Add-OpenPathMissingClientDnsFirewallRules',
    'Get-OpenPathMissingEmbeddedInterpreterFirewallRules',
    'Add-OpenPathMissingEmbeddedInterpreterFirewallRules',
    'Test-OpenPathStudentEgressFloorDrift',
    'Set-OpenPathStudentEgressFloor',
    'Get-OpenPathEgressFloorStudentProgramsFromConfig',
    'Sync-OpenPathFirefoxManagedExtensionPolicy',
    'Get-OpenPathFirefoxProfileExtensionWarning',
    'Set-LocalDNS',
    'Start-AcrylicService',
    'Restart-AcrylicService',
    'Set-AcrylicServiceAutoStart',
    'Restore-OpenPathCaptivePortalDNS',
    'Enable-OpenPathCaptivePortalMode',
    'Disable-OpenPathCaptivePortalMode',
    'Read-OpenPathDnsFailureModeState',
    'Enable-OpenPathControlPlaneValve',
    'Disable-OpenPathControlPlaneValve',
    'Enable-OpenPathDnsFailureOpenMode',
    'Close-OpenPathDnsFailureMode',
    'Remove-OpenPathOrphanControlPlaneValve',
    'Send-OpenPathAgentUpdateRecoveryReport'
) `
    -ScriptName 'Test-DNSHealth.ps1' | Out-Null

$issues = @()
$recoveryEligibleIssues = @()
$watchdogFailCountPath = "$OpenPathRoot\data\watchdog-fails.txt"
$staleFailsafeStatePath = Get-OpenPathStaleFailsafeStatePath -OpenPathRoot $OpenPathRoot
$config = $null

try {
    $config = Get-OpenPathConfig
}
catch {
    $issues += "Configuration load failed"
    $recoveryEligibleIssues += "Configuration load failed"
    Write-OpenPathLog "Watchdog: Error loading configuration: $_" -Level ERROR
}

# The egress-floor safety invariant runs before ANY network-dependent precheck:
# if a profile is at Block without an effective non-student Allow, the machine has
# no egress and a DNS/portal probe can block for minutes before the main checks.
# This only touches firewall/profile state and never DNS, Acrylic or whitelist policy.
$earlyReasonCodes = @()
try {
    $earlyFloorInvariant = Invoke-OpenPathWatchdogEgressFloorInvariantCheck -Config $config -OpenPathRoot $OpenPathRoot
    if ($earlyFloorInvariant -and $earlyFloorInvariant.PSObject.Properties['ReasonCode'] -and $earlyFloorInvariant.ReasonCode) {
        $earlyReasonCodes += [string]$earlyFloorInvariant.ReasonCode
        if ($earlyFloorInvariant.PSObject.Properties['Issue'] -and $earlyFloorInvariant.Issue) {
            $issues += [string]$earlyFloorInvariant.Issue
        }
    }
}
catch {
    $issues += 'Egress floor invariant check failed'
    $recoveryEligibleIssues += 'Egress floor invariant check failed'
    Write-OpenPathLog "Watchdog: Error checking the outbound egress floor invariant before prechecks: $_" -Level ERROR
}

try {
    Remove-OpenPathOrphanControlPlaneValve -OpenPathRoot $OpenPathRoot | Out-Null
}
catch {
    Write-OpenPathLog "Watchdog: Could not remove an orphaned control-plane valve block: $_" -Level WARN
}

# An interrupted DNS engine switch can leave nothing on port 53, so it is undone before
# anything that needs DNS, or that could end the run. A running switch holds the locks and
# recovery never waits for them.
if (Get-Command -Name 'Invoke-OpenPathDnsEngineRecovery' -ErrorAction SilentlyContinue) {
    $null = Invoke-OpenPathDnsEngineRecovery -Config $config
}

$precheckResult = Invoke-OpenPathWatchdogPrechecks -Config $config -OpenPathRoot $OpenPathRoot
$portalModeActive = $precheckResult.PortalModeActive
if ($portalModeActive) {
    $issues += 'Captive portal mode active'
}
if ($precheckResult.CaptiveState -eq 'Portal') {
    $declaredCount = 0
    if (Get-Command -Name 'Get-OpenPathConfiguredCaptivePortalDomains' -ErrorAction SilentlyContinue) {
        try { $declaredCount = @(Get-OpenPathConfiguredCaptivePortalDomains).Count } catch { $declaredCount = 0 }
    }
    if ($declaredCount -le 0) {
        $issues += 'captive_portal_detected_no_declared_domains'
    }
}

$checkResult = Invoke-OpenPathWatchdogChecks `
    -Config $config `
    -PortalModeActive $portalModeActive `
    -CaptiveState $precheckResult.CaptiveState `
    -OpenPathRoot $OpenPathRoot `
    -StaleFailsafeStatePath $staleFailsafeStatePath `
    -GroupSyncFailed ([bool]$precheckResult.GroupSyncFailed)
$issues += @($checkResult.Issues)
$recoveryEligibleIssues += @($checkResult.RecoveryEligibleIssues)

$failureModeExit = Invoke-OpenPathWatchdogDnsFailureModeExit `
    -CheckResult $checkResult `
    -Config $config `
    -OpenPathRoot $OpenPathRoot `
    -WatchdogFailCountPath $watchdogFailCountPath
$failureModeActive = $failureModeExit.FailureModeActive
$failureModeOpenActive = $failureModeExit.FailureModeOpenActive

$outcome = Get-OpenPathWatchdogOutcome `
    -Config $config `
    -Issues @($issues) `
    -ReasonCodes @($checkResult.ReasonCodes + $earlyReasonCodes) `
    -RecoveryEligibleIssues @($recoveryEligibleIssues) `
    -StaleFailsafeActive $checkResult.StaleFailsafeActive `
    -IntegrityTampered $checkResult.IntegrityTampered `
    -FailOpenActive $checkResult.FailOpenActive `
    -PortalModeActive $portalModeActive `
    -DnsFailureClass ([string]$checkResult.DnsFailureClass) `
    -FailureModeActive $failureModeActive `
    -FailureModeOpenActive $failureModeOpenActive `
    -WatchdogFailCountPath $watchdogFailCountPath `
    -OpenPathRoot $OpenPathRoot

$outcome = Invoke-OpenPathWatchdogDnsFailureModeEntry `
    -Outcome $outcome `
    -CheckResult $checkResult `
    -Config $config `
    -OpenPathRoot $OpenPathRoot

# An open classroom that still has protection active fails browsing silently,
# and a Windows edition/build that ignores AppLocker leaves students
# unrestricted while the boundary reports healthy; add reason codes only, the
# status above is left as computed.
$appControlEnabled = [bool](Get-OpenPathAppControlIntent -Config $config).Required
$outcome.ReasonCodes = @(Get-OpenPathOutcomeReasonCodesWithPosture -Outcome $outcome -AppControlEnabled $appControlEnabled)

# A recently used Firefox profile without the managed extension is a warning
# only: keep the computed status and actions untouched, add the reason code
# for the health report and log it.
try {
    $firefoxProfileWarning = Get-OpenPathFirefoxProfileExtensionWarning
    if ($firefoxProfileWarning -and $firefoxProfileWarning.ReasonCode -eq 'firefox_extension_missing_in_profile') {
        $outcome.ReasonCodes = @(@($outcome.ReasonCodes) + $firefoxProfileWarning.ReasonCode | Select-Object -Unique)
        Write-OpenPathLog "Watchdog: Firefox profile extension warning: $($firefoxProfileWarning.ReasonCode): $($firefoxProfileWarning.Message)" -Level WARN
    }
}
catch {
    Write-OpenPathLog "Watchdog: Firefox profile extension warning check failed: $_" -Level WARN
}

$runtimeHealth = Get-OpenPathRuntimeHealth
try { Send-OpenPathAgentUpdateRecoveryReport -OpenPathRoot $OpenPathRoot | Out-Null } catch { }
Send-OpenPathHealthReport -Status $outcome.Status `
    -DnsServiceRunning $runtimeHealth.DnsServiceRunning `
    -DnsResolving $runtimeHealth.DnsResolving `
    -FailCount $outcome.WatchdogFailCount `
    -Actions $outcome.Actions `
    -ReasonCodes @($outcome.ReasonCodes) | Out-Null

if ($outcome.Status -ne 'HEALTHY') {
    Write-OpenPathLog "Watchdog status=$($outcome.Status) failCount=$($outcome.WatchdogFailCount) actions=$($outcome.Actions)"
}

exit 0
