# OpenPath Firewall Module for Windows
# Manages Windows Firewall rules to prevent DNS bypass

$modulePath = Split-Path $PSScriptRoot -Parent
Import-Module "$modulePath\lib\Common.psm1" -ErrorAction SilentlyContinue
Import-Module "$modulePath\lib\Browser.Inventory.psm1" -ErrorAction SilentlyContinue

$script:RulePrefix = 'OpenPath-DNS'
$script:FirewallHelperRoot = Join-Path $PSScriptRoot 'internal'

. (Join-Path $script:FirewallHelperRoot 'Firewall.Catalog.ps1')
. (Join-Path $script:FirewallHelperRoot 'Firewall.Teardown.ps1')
. (Join-Path $script:FirewallHelperRoot 'Firewall.Policy.ps1')
. (Join-Path $script:FirewallHelperRoot 'Firewall.State.ps1')
# Functions only: a rebuild needs the virtual machine rule descriptors even when
# Network.psm1 is not loaded.
. (Join-Path $script:FirewallHelperRoot 'Network.VmInternet.ps1')

Export-ModuleMember -Function @(
    'Get-DefaultDohResolverIps',
    'Get-DefaultResolverBypassClientPrograms',
    'Get-OpenPathEmbeddedInterpreterPrograms',
    'Get-DefaultVpnBlockRules',
    'Get-DefaultTorBlockPorts',
    'Set-OpenPathFirewall',
    'Get-OpenPathDnsEgressBlockRanges',
    'Get-OpenPathStudentEgressFloorRules',
    'Get-OpenPathStudentNetworkPrograms',
    'Set-OpenPathStudentEgressFloor',
    'Test-OpenPathStudentEgressFloorDrift',
    'Get-OpenPathEgressFloorEffectiveProfileStates',
    'Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow',
    'Test-OpenPathStudentEgressFloorInvariant',
    'Get-OpenPathEgressFloorInvariantLatchPath',
    'Read-OpenPathEgressFloorInvariantLatch',
    'Set-OpenPathEgressFloorInvariantLatch',
    'Clear-OpenPathEgressFloorInvariantLatch',
    'Get-OpenPathEgressFloorStudentProgramsFromConfig',
    'Enable-OpenPathEgressFloorAudit',
    'Disable-OpenPathEgressFloorAudit',
    'Get-OpenPathEgressFloorBlockedConnections',
    'Format-OpenPathEgressFloorReport',
    'Get-OpenPathEgressFloorProfileNames',
    'Get-OpenPathEgressFloorPreviousOutboundStatePath',
    'Save-OpenPathEgressFloorPreviousOutbound',
    'Restore-OpenPathEgressFloorPreviousOutbound',
    'Remove-OpenPathEgressFloorRules',
    'Add-OpenPathCaptivePortalUpstreamFirewallAllow',
    'Add-OpenPathAgentServiceFirewallAllow',
    'Get-OpenPathMissingClientDnsFirewallRules',
    'Add-OpenPathMissingClientDnsFirewallRules',
    'Get-OpenPathEmbeddedInterpreterFirewallRules',
    'Get-OpenPathMissingEmbeddedInterpreterFirewallRules',
    'Add-OpenPathMissingEmbeddedInterpreterFirewallRules',
    'Get-OpenPathAgentServiceFirewallAddress',
    'Remove-OpenPathFirewall',
    'Test-FirewallActive',
    'Get-FirewallStatus',
    'Disable-OpenPathFirewall',
    'Enable-OpenPathFirewall',
    'Resolve-OpenPathEgressFloorRestrictedSid'
)
