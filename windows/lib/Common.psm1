# OpenPath DNS Common Module for Windows
# Provides shared functions for all openpath components

param()

# Configuration paths
$script:InternalModulePath = Join-Path $PSScriptRoot 'internal'
. (Join-Path $script:InternalModulePath 'WindowsRoot.ps1')
. (Join-Path $script:InternalModulePath 'EndpointLocks.ps1')
. (Join-Path $script:InternalModulePath 'EndpointPolicyState.ps1')
$script:OpenPathRoot = Resolve-OpenPathWindowsRoot
$script:ConfigPath = "$script:OpenPathRoot\data\config.json"
$script:LogPath = "$script:OpenPathRoot\data\logs\openpath.log"
$script:IntegrityBaselinePath = "$script:OpenPathRoot\data\integrity-baseline.json"
$script:IntegrityBackupPath = "$script:OpenPathRoot\data\integrity-backup"
$script:CheckpointPath = "$script:OpenPathRoot\data\checkpoints"
$script:DomainPattern = '^(?:[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$'
. (Join-Path $script:InternalModulePath 'Common.System.ps1')
. (Join-Path $script:InternalModulePath 'CapabilityStorage.ps1')
. (Join-Path $script:InternalModulePath 'Common.Redaction.ps1')
. (Join-Path $script:InternalModulePath 'Common.Config.ps1')
. (Join-Path $script:InternalModulePath 'Common.MachineToken.ps1')
. (Join-Path $script:InternalModulePath 'Common.Domains.Catalog.ps1')
. (Join-Path $script:InternalModulePath 'Common.Domains.ps1')
. (Join-Path $script:InternalModulePath 'Common.Http.ps1')
. (Join-Path $script:InternalModulePath 'Common.Whitelist.Sections.ps1')
. (Join-Path $script:InternalModulePath 'Common.Whitelist.ps1')
. (Join-Path $script:InternalModulePath 'Common.Integrity.ps1')
. (Join-Path $script:InternalModulePath 'Common.Network.ps1')
. (Join-Path $script:InternalModulePath 'AgentReleaseSignature.ps1')
. (Join-Path $script:InternalModulePath 'AgentUpdate.Transaction.ps1')
. (Join-Path $script:InternalModulePath 'Common.Update.ps1')

Export-ModuleMember -Function @(
    'Test-AdminPrivileges',
    'Write-OpenPathLog',
    'Resolve-OpenPathWindowsRoot',
    'Get-OpenPathCapabilityStorageRoot',
    'Get-OpenPathCapabilityStoragePath',
    'Set-OpenPathCapabilityStorageAcl',
    'Test-OpenPathCapabilityStorageAcl',
    'Ensure-OpenPathCapabilityStorageDirectory',
    'Get-OpenPathConfig',
    'Test-OpenPathProgramFilesCatalogPath',
    'Set-OpenPathConfig',
    'Write-OpenPathAtomicJsonFile',
    'Write-OpenPathAtomicTextFile',
    'Set-OpenPathConfigValue',
    'Get-OpenPathConfigValue',
    'ConvertTo-OpenPathBrandName',
    'Get-OpenPathBrandName',
    'ConvertTo-OpenPathBrandIconPath',
    'Get-OpenPathBrandIconPath',
    'ConvertTo-OpenPathNormalizedConfig',
    'Test-OpenPathConfig',
    'ConvertTo-OpenPathRedactedValue',
    'ConvertTo-OpenPathRedactedObject',
    'Get-OpenPathFileAgeHours',
    'Get-HostFromUrl',
    'Normalize-OpenPathAlwaysAllowedDomain',
    'Get-OpenPathProtectedDomains',
    'Get-OpenPathMicrosoftSystemDomains',
    'Get-OpenPathFirefoxSystemDomains',
    'Get-OpenPathAlwaysAllowedDomainGroups',
    'Get-OpenPathCaptivePortalProbeDomains',
    'Get-OpenPathAlwaysAllowedDomains',
    'ConvertTo-OpenPathMachineName',
    'Get-OpenPathMachineName',
    'Test-OpenPathDomainFormat',
    'Get-OpenPathRuntimeHealth',
    'Restore-OpenPathProtectedMode',
    'Resolve-OpenPathProtectedModeRestoreEligibility',
    'Get-OpenPathCurrentEndpointPolicyState',
    'Get-OpenPathStaleFailsafeControlDomains',
    'Get-OpenPathDnsProbeDomains',
    'Get-ValidWhitelistDomainsFromFile',
    'Get-OpenPathWhitelistSectionsFromFile',
    'ConvertTo-OpenPathWhitelistFileContent',
    'Save-OpenPathWhitelistCheckpoint',
    'Get-OpenPathLatestCheckpoint',
    'Restore-OpenPathLatestCheckpoint',
    'Get-OpenPathCriticalFiles',
    'Save-OpenPathIntegrityBackup',
    'New-OpenPathIntegrityBaseline',
    'Update-OpenPathIntegrityEntry',
    'Test-OpenPathIntegrity',
    'Restore-OpenPathIntegrity',
    'Enter-OpenPathAgentUpdateLock',
    'Exit-OpenPathAgentUpdateLock',
    'Get-OpenPathEndpointLockName',
    'Get-OpenPathEndpointLockFilePath',
    'Resolve-OpenPathEndpointLockDirectory',
    'Enter-OpenPathEndpointLock',
    'Exit-OpenPathEndpointLock',
    'Invoke-OpenPathEndpointLockScope',
    'Get-PrimaryDNS',
    'Get-OpenPathCaptivePortalUpstreamDns',
    'Get-OpenPathSplitDnsPortalUpstreams',
    'Get-OpenPathFromUrl',
    'Test-InternetConnection',
    'Send-OpenPathHealthReport',
    'Get-OpenPathMachineTokenFromWhitelistUrl',
    'New-OpenPathScopedMachineName',
    'New-OpenPathMachineRegistrationBody',
    'Resolve-OpenPathMachineRegistration',
    'Set-OpenPathMachineName',
    'Compare-OpenPathVersion',
    'Test-OpenPathAgentUpdateNeeded',
    'Resolve-OpenPathAgentUpdatePostLockDecision',
    'Invoke-OpenPathAgentSelfUpdate',
    'Restart-OpenPathResidentAgentProcesses',
    'Update-OpenPathNativeHostPayloadAnchor',
    'Get-OpenPathAgentUpdateBackupsRoot',
    'Read-OpenPathAgentUpdateJournal',
    'Test-OpenPathAgentUpdateFinalizationRetryDue',
    'Read-OpenPathAgentUpdateRecoveryState',
    'Test-OpenPathAgentUpdateRecoveryBlocked',
    'Send-OpenPathAgentUpdateRecoveryReport',
    'Complete-OpenPathAgentUpdateFinalization'
)
