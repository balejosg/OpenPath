# OpenPath Network Module for Windows
# Host network controls that complement the DNS sinkhole and firewall policy:
# neutralizing hypervisor "bridged" networking so guest VMs cannot become unfiltered LAN
# peers, and cutting the Internet and USB access of VirtualBox guests when the server
# asks for it.

$modulePath = Split-Path $PSScriptRoot -Parent
Import-Module "$modulePath\lib\Common.psm1" -ErrorAction SilentlyContinue

$script:NetworkHelperRoot = Join-Path $PSScriptRoot 'internal'

. (Join-Path $script:NetworkHelperRoot 'Network.BridgeFilters.ps1')
. (Join-Path $script:NetworkHelperRoot 'SessionProcess.ps1')
. (Join-Path $script:NetworkHelperRoot 'Network.VmInternet.ps1')

Export-ModuleMember -Function @(
    'Get-OpenPathBridgeFilterCatalog',
    'Get-OpenPathAdaptersWithBridgeFilters',
    'Save-OpenPathOriginalBridgeFilterSnapshot',
    'Disable-OpenPathBridgeFilters',
    'Restore-OpenPathOriginalBridgeFilters',
    'Get-OpenPathVirtualBoxInstallDir',
    'Get-OpenPathVmNetworkPrograms',
    'Get-OpenPathVmInternetDecision',
    'Get-OpenPathVmInternetFirewallRules',
    'Get-OpenPathVmUsbDriverState',
    'Set-OpenPathVmUsbState',
    'Get-OpenPathVmCapturedUsbDevice',
    'Remove-OpenPathVmUsbCapture',
    'Invoke-OpenPathSessionProcess',
    'Invoke-OpenPathVmInternetExclusive',
    'Sync-OpenPathVmInternetState',
    'Restore-OpenPathVmInternet'
)
