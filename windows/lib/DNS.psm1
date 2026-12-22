# OpenPath DNS Module for Windows
# Manages the local DNS engine: Acrylic DNS Proxy configuration and service, or openpathd
$modulePath = Split-Path $PSScriptRoot -Parent
Import-Module "$modulePath\lib\Common.psm1" -ErrorAction SilentlyContinue
$script:InternalModulePath = Join-Path $PSScriptRoot 'internal'

. (Join-Path $script:InternalModulePath 'DNS.Acrylic.Install.ps1')
. (Join-Path $script:InternalModulePath 'RuntimeDependency.Policy.ps1')
. (Join-Path $script:InternalModulePath 'RuntimeDependency.Queue.ps1')
. (Join-Path $script:InternalModulePath 'RuntimeDependency.Overlay.ps1')
. (Join-Path $script:InternalModulePath 'AcrylicHostsModel.ps1')
. (Join-Path $script:InternalModulePath 'AcrylicHostsRenderer.ps1')
. (Join-Path $script:InternalModulePath 'AcrylicConfigWriter.ps1')
. (Join-Path $script:InternalModulePath 'DNS.Acrylic.Config.ps1')
. (Join-Path $script:InternalModulePath 'DNS.AdapterSnapshot.ps1')
. (Join-Path $script:InternalModulePath 'DNS.Acrylic.Service.ps1')
# Phase 8f F1-F4: single serialized restart entry point (must load after the
# service core it wraps).
. (Join-Path $script:InternalModulePath 'DNS.Acrylic.Restart.ps1')
. (Join-Path $script:InternalModulePath 'DNS.AgentService.ps1')
. (Join-Path $script:InternalModulePath 'AgentService.Build.ps1')
. (Join-Path $script:InternalModulePath 'DNS.Diagnostics.ps1')
. (Join-Path $script:InternalModulePath 'DNS.ProxyHealth.ps1')
. (Join-Path $script:InternalModulePath 'DNS.ControlPlaneValve.ps1')

Export-ModuleMember -Function @(
    'Get-AcrylicPath',
    'Test-AcrylicInstalled',
    'Assert-AcrylicDownloadHash',
    'Test-AcrylicPortableArchive',
    'Register-AcrylicServiceFromPath',
    'Install-AcrylicDNS',
    'Ensure-AcrylicService',
    'Set-AcrylicServiceAutoStart',
    'Update-AcrylicHost',
    'Set-AcrylicConfiguration',
    'Get-OpenPathDnsSettings',
    'Test-OpenPathSplitDnsActive',
    'Test-OpenPathSplitDnsTopologyDrift',
    'Clear-OpenPathRuntimeDependencyOverlay',
    'Invoke-OpenPathRuntimeDependencyQueue',
    'Get-OpenPathRuntimeDependencyDomains',
    'Get-OpenPathRuntimeDependencyOverlayState',
    'Set-OpenPathRuntimeDependencyOverlayApplied',
    'Set-LocalDNS',
    'Restore-OriginalDNS',
    'Test-OpenPathDnsLoopbackResolverPresent',
    'Restore-OpenPathCaptivePortalDNS',
    'Update-OpenPathOriginalDnsSnapshotForCurrentNetwork',
    'Restart-AcrylicService',
    'Invoke-OpenPathAcrylicRestart',
    'Invoke-OpenPathAcrylicRestartLockScope',
    'Test-OpenPathAcrylicControlQuery',
    'Get-OpenPathAcrylicRestartDecision',
    'Get-OpenPathAcrylicContentFingerprint',
    'Clear-OpenPathDnsClientCache',
    'Initialize-OpenPathDnsFlushType',
    'Initialize-OpenPathAcrylicHostRenderDryRun',
    'Start-AcrylicService',
    'Stop-AcrylicService',
    'Resolve-OpenPathDnsWithRetry',
    'Test-DNSResolution',
    'Test-DNSSinkhole',
    'Get-OpenPathDnsProxyState',
    'Get-OpenPathDnsFailureClass',
    'Test-OpenPathDnsProxyBlocksPortalDetection',
    'Get-OpenPathAcrylicArtifactSpec',
    'Get-OpenPathAcrylicCachePath',
    'Get-OpenPathAcrylicRepairStatePath',
    'Save-OpenPathAcrylicArtifactToCache',
    'Install-OpenPathAcrylicFromVerifiedArchive',
    'Invoke-OpenPathDnsProxyRepair',
    'Invoke-OpenPathAcrylicArtifactCacheSeed',
    'Get-OpenPathControlPlaneHostsPath',
    'Get-OpenPathControlPlaneDnsCachePath',
    'Get-OpenPathDnsFailureModeStatePath',
    'Read-OpenPathControlPlaneDnsCache',
    'Update-OpenPathControlPlaneDnsCache',
    'Read-OpenPathDnsFailureModeState',
    'Enable-OpenPathControlPlaneValve',
    'Disable-OpenPathControlPlaneValve',
    'Enable-OpenPathDnsFailureOpenMode',
    'Close-OpenPathDnsFailureMode',
    'Remove-OpenPathOrphanControlPlaneValve',
    'Get-AcrylicService',
    'Read-OpenPathRuntimeDependencyOverlay',
    'Get-OpenPathDnsEngineState',
    'Test-OpenPathRuntimeDependencyWorkerWanted',
    'Invoke-OpenPathDnsEngineEnsure',
    'Invoke-OpenPathDnsEngineRecovery',
    'Invoke-OpenPathDnsEngineFallback',
    'Invoke-OpenPathDnsEngineReturnToAcrylic',
    'Get-OpenPathAgentServiceCandidate',
    'Get-OpenPathAgentServiceScriptAnchor',
    'Get-OpenPathAgentServiceState',
    'Send-OpenPathAgentServiceReload',
    'Wait-OpenPathAgentServicePolicy',
    'Invoke-OpenPathAgentServicePolicyReload',
    'Update-OpenPathDnsPolicy',
    'Restart-OpenPathAgentService',
    'Restart-OpenPathDnsEngine',
    'Start-OpenPathDnsEngine',
    'Stop-OpenPathDnsEngine',
    'Set-OpenPathDnsEngineAutoStart',
    'Get-OpenPathDnsEngineService',
    'Test-OpenPathDnsControlQuery'
)
