# Shared reversion leaves (2026-11-17 reversion owners). Loaded relative to this
# file so that any caller that dot-sources this helper alone gets a working file.
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\DNS.AdapterSnapshot.ps1')
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Firewall.Teardown.ps1')
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Cleanup.ProcessesAndTasks.ps1')
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Cleanup.AppControl.ps1')
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Cleanup.Artifacts.ps1')
# Virtual machine cut: a reinstall or a rollback must not leave the USB drivers disabled.
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Network.VmInternet.ps1')
# Decommission runner paths and task names (a reinstall cancels a pending decommission).
. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Decommission.ps1')

function ConvertTo-OpenPathInstallerRegistryProviderPath {
    <#
    .SYNOPSIS
        Converts an HKLM registry path string to the PowerShell Registry:: provider form accepted by path and item cmdlets
    .PARAMETER RegistryPath
        Registry path beginning with HKLM:\ or HKLM\
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$RegistryPath
    )

    if ($RegistryPath -match '^HKLM:\\') {
        return "Registry::HKEY_LOCAL_MACHINE\$($RegistryPath.Substring(6))"
    }
    if ($RegistryPath -match '^HKLM\\') {
        return "Registry::HKEY_LOCAL_MACHINE\$($RegistryPath.Substring(5))"
    }

    throw "Unsupported registry hive path: $RegistryPath"
}

function Test-OpenPathInstallerRegistryPath {
    <#
    .SYNOPSIS
        Returns true when the given registry path exists, converting it to the provider form first
    .PARAMETER RegistryPath
        Registry path to test
    #>
    param([Parameter(Mandatory = $true)][string]$RegistryPath)

    try {
        return (Test-Path (ConvertTo-OpenPathInstallerRegistryProviderPath -RegistryPath $RegistryPath))
    }
    catch {
        return $false
    }
}

function Remove-OpenPathInstallerRegistryKeyIfPresent {
    <#
    .SYNOPSIS
        Deletes a registry key and all subkeys if it exists; silently succeeds when the key is already absent
    .PARAMETER RegistryPath
        Registry path to remove
    #>
    param([Parameter(Mandatory = $true)][string]$RegistryPath)

    $providerPath = ConvertTo-OpenPathInstallerRegistryProviderPath -RegistryPath $RegistryPath
    if (Test-Path $providerPath) {
        Remove-Item -Path $providerPath -Recurse -Force -ErrorAction Stop
    }
}

function Test-OpenPathExistingInstallation {
    <#
    .SYNOPSIS
        Returns true when evidence of a previous OpenPath installation is found, including scheduled tasks, firewall rules, AppLocker rules, browser policies, or registry keys
    .PARAMETER OpenPathRoot
        Root directory to check for an existing installation
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    if (Test-Path $OpenPathRoot) {
        return $true
    }

    if (Get-Command -Name Get-ScheduledTask -ErrorAction SilentlyContinue) {
        $tasks = @(Get-ScheduledTask -TaskName 'OpenPath-*' -ErrorAction SilentlyContinue)
        if ($tasks.Count -gt 0) { return $true }
    }

    if (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue) {
        $rules = @(Get-NetFirewallRule -DisplayName 'OpenPath-DNS-*' -ErrorAction SilentlyContinue)
        if ($rules.Count -gt 0) { return $true }
    }

    try {
        if ((Get-OpenPathManagedAppLockerRuleCount) -gt 0) {
            return $true
        }
    }
    catch {
    }

    foreach ($artifactPath in @(Get-OpenPathFirefoxDistributionPolicyPaths)) {
        if ($artifactPath -and (Test-Path $artifactPath)) { return $true }
    }

    $registryArtifacts = @(Get-OpenPathFirefoxNativeHostRegistryPaths) + @(Get-OpenPathChromiumFallbackPolicyRegistryPaths)
    foreach ($registryPath in $registryArtifacts) {
        if (Test-OpenPathInstallerRegistryPath -RegistryPath $registryPath) { return $true }
    }

    return $false
}

function Copy-OpenPathInstallerSourceForReinstall {
    <#
    .SYNOPSIS
        Copies the installer source to a temporary directory when it lives inside the install root, so the reinstall can proceed after the root is removed
    .PARAMETER ScriptDir
        Directory containing the running installer package
    .PARAMETER OpenPathRoot
        Root installation directory; if ScriptDir is beneath this, a snapshot is created
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptDir,

        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $sourcePath = [System.IO.Path]::GetFullPath($ScriptDir).TrimEnd('\')
    $installRootPath = [System.IO.Path]::GetFullPath($OpenPathRoot).TrimEnd('\')
    if (-not $sourcePath.StartsWith($installRootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $ScriptDir
    }

    $snapshotRoot = Join-Path ([System.IO.Path]::GetTempPath()) "openpath-reinstall-source-$([guid]::NewGuid().ToString('N'))"
    New-Item -ItemType Directory -Path $snapshotRoot -Force | Out-Null

    foreach ($directoryName in @('lib', 'scripts', 'native-host', 'tray', 'browser-extension', 'runtime', 'agent')) {
        $sourceDirectory = Join-Path $ScriptDir $directoryName
        if (Test-Path $sourceDirectory) {
            Copy-Item $sourceDirectory -Destination $snapshotRoot -Recurse -Force -ErrorAction Stop
        }
    }

    foreach ($fileName in @('Install-OpenPath.ps1', 'Uninstall-OpenPath.ps1', 'OpenPath.ps1', 'Rotate-Token.ps1')) {
        $sourceFile = Join-Path $ScriptDir $fileName
        if (Test-Path $sourceFile) {
            Copy-Item $sourceFile -Destination (Join-Path $snapshotRoot $fileName) -Force -ErrorAction Stop
        }
    }

    $runtimePolicySpec = Join-Path $snapshotRoot 'runtime\browser-policy-spec.json'
    $installedPolicySpec = Join-Path $ScriptDir 'lib\browser-policy-spec.json'
    if ((-not (Test-Path $runtimePolicySpec)) -and (Test-Path $installedPolicySpec)) {
        $runtimeDirectory = Split-Path $runtimePolicySpec -Parent
        New-Item -ItemType Directory -Path $runtimeDirectory -Force | Out-Null
        Copy-Item $installedPolicySpec -Destination $runtimePolicySpec -Force -ErrorAction Stop
    }

    return $snapshotRoot
}

function Stop-OpenPathInstallerScheduledTasks {
    <#
    .SYNOPSIS
        Stops and unregisters all OpenPath scheduled tasks matching the OpenPath-* pattern
    #>
    $result = Remove-OpenPathAgentScheduledTasks -OnUnregisterError Stop
    if (@($result.Errors).Count -gt 0) {
        throw $result.Errors[0]
    }
}

function Stop-OpenPathInstallerRootedProcess {
    <#
    .SYNOPSIS
        Forcibly terminates any running process whose executable path starts with OpenPathRoot
    .PARAMETER OpenPathRoot
        Root directory; processes running from within it are stopped
    #>
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $null = Stop-OpenPathRootedProcesses -OpenPathRoot $OpenPathRoot -MaxRounds 1 -SkipWait
}

function Remove-OpenPathInstallerAppLockerRules {
    <#
    .SYNOPSIS
        Removes OpenPath-managed AppLocker rules and MDM bridge instances.
    #>
    param([string]$OpenPathRoot = 'C:\OpenPath')

    $moduleCandidates = @(
        (Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'AppControl.psm1'),
        (Join-Path $OpenPathRoot 'lib\AppControl.psm1')
    )
    $result = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $OpenPathRoot -ModuleCandidatePaths $moduleCandidates -WhenCmdletUnavailable Throw
    return $result
}

function Remove-OpenPathInstallerRestrictedGroup {
    <#
    .SYNOPSIS
        Removes the OpenPath-Restricted local group when it exists. No-op when absent or unavailable.
    #>
    $result = Remove-OpenPathRestrictedLocalGroup
    if ($result.Error) {
        Write-InstallerWarning "  Failed to remove OpenPath-Restricted group: $($result.Error)"
    }
}

function Write-OpenPathInstallerFirewallTeardownWarning {
    # Installer warning when the installer UI helper is loaded, plain Write-Warning otherwise.
    param([Parameter(Mandatory = $true)][string]$Message)

    if (Get-Command -Name Write-InstallerWarning -ErrorAction SilentlyContinue) {
        Write-InstallerWarning "  WARNING: $Message"
    }
    else {
        Write-Warning $Message
    }
}

function Remove-OpenPathInstallerFirewallRules {
    <#
    .SYNOPSIS
        Reverts OpenPath's firewall state for reinstall cleanup and install rollback: restores the outbound default and the audit setting left by the egress floor, then removes the OpenPath rules (manifest, OpenPath group, OpenPath-DNS-* wildcard)
    .DESCRIPTION
        The teardown lives in Invoke-OpenPathFirewallTeardown (lib\internal\Firewall.Teardown.ps1).
        Installer policy: without usable state only profiles that are currently Block are set to
        Allow, the manifest is deleted, and a failure of the final OpenPath-DNS-* removal is thrown.
        When a profile cannot be restored from Block the rules are kept and the failure is thrown,
        so the install rollback records it instead of leaving the machine without egress.
    #>
    if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) { return }
    if (-not (Get-Command -Name Remove-NetFirewallRule -ErrorAction SilentlyContinue)) { return }

    $outboundStatePath = Join-Path 'C:\OpenPath' 'data\egress-floor-prev-outbound.json'
    $auditStatePath = Join-Path 'C:\OpenPath' 'data\egress-floor-audit-prev.json'
    $manifestPath = Join-Path 'C:\OpenPath' 'data\firewall-rules.json'
    $teardown = Invoke-OpenPathFirewallTeardown -OutboundStatePath $outboundStatePath -AuditStatePath $auditStatePath -ManifestPath $manifestPath -WhenNoState OnlyBlocked -RemoveManifest -KeepRulesWhenOutboundFails

    if ($teardown.Outbound.StateUnreadable) {
        Write-OpenPathInstallerFirewallTeardownWarning "Ignoring unreadable egress-floor state at $outboundStatePath; restoring Allow. $($teardown.Outbound.StateError)"
    }
    foreach ($outboundError in @($teardown.Outbound.Errors)) {
        Write-OpenPathInstallerFirewallTeardownWarning "Failed restoring $outboundError"
    }
    if ($teardown.Audit.Error) {
        Write-OpenPathInstallerFirewallTeardownWarning "Could not restore the Filtering Platform Connection audit setting from ${auditStatePath}: $($teardown.Audit.Error)"
    }
    if ($teardown.Rules.ManifestError) {
        Write-OpenPathInstallerFirewallTeardownWarning "Ignoring unreadable firewall manifest at $manifestPath; falling back to OpenPath firewall rule discovery. $($teardown.Rules.ManifestError)"
    }
    if ($teardown.RulesKept) {
        throw "OpenPath firewall rules were kept because a profile could not be restored from Block: $(@($teardown.Outbound.Errors)[0])"
    }
    if (@($teardown.Rules.PrefixErrors).Count -gt 0) {
        throw @($teardown.Rules.PrefixErrors)[0]
    }
}

function Restore-OpenPathInstallerDnsSettings {
    <#
    .SYNOPSIS
        Restores adapter DNS settings from the original-dns.json snapshot, matching adapters by GUID then index then alias; resets DHCP-origin entries and loopback resolvers to DHCP
    .DESCRIPTION
        The restore rule lives in Invoke-OpenPathOriginalDnsRestore (lib\internal\DNS.AdapterSnapshot.ps1).
        Installer policy: the first failing adapter ends the restore and its error is thrown to the caller.
    #>
    # Availability guard: the leaf also returns an empty, error-free result when
    # Get-NetAdapter or the DNS client cmdlets are missing, so this stays a silent no-op.
    if (-not (Get-Command -Name Get-NetAdapter -ErrorAction SilentlyContinue)) { return }

    $snapshotPath = Join-Path 'C:\OpenPath' 'data\original-dns.json'
    $restore = Invoke-OpenPathOriginalDnsRestore -SnapshotPath $snapshotPath -OnAdapterError Stop
    if (@($restore.Errors).Count -gt 0) {
        throw @($restore.Errors)[0]
    }
}

function Remove-OpenPathInstallerBrowserArtifacts {
    <#
    .SYNOPSIS
        Removes Firefox distribution policy files and all OpenPath-related browser registry keys
    .DESCRIPTION
        Browser policy values live in the registry AND in the local GPO (Registry.pol), so deleting
        only the registry keys lets the next Group Policy refresh restore them. When Browser.psm1 is
        loaded, Remove-BrowserPolicy removes OpenPath's Firefox ExtensionSettings entry and the
        Chromium lists/scalars through the policy store. Before that module is imported (for example
        reinstall cleanup) the previous direct key removal is the fallback.
    #>
    $firefoxPolicyRemoval = Remove-OpenPathFirefoxDistributionPolicies -OnError Stop
    if (@($firefoxPolicyRemoval.Errors).Count -gt 0) {
        throw @($firefoxPolicyRemoval.Errors)[0]
    }

    # Covers the Firefox ExtensionSettings entry (it calls the Firefox removal itself) and the
    # Chromium lists/scalars; one failure must not abort the rest of the cleanup.
    $storeCleanup = Invoke-OpenPathBrowserPolicyStoreCleanup -AllowFirefoxOnlyFallback
    $storeRemovalDone = [bool]$storeCleanup.StoreSucceeded
    if ($storeCleanup.StoreAvailable -and -not $storeCleanup.StoreSucceeded) {
        Write-InstallerWarning "  Could not remove browser policies through the policy store: $($storeCleanup.StoreError)"
    }
    elseif (-not $storeCleanup.StoreAvailable) {
        if ($storeCleanup.FirefoxFallbackError) {
            Write-InstallerWarning "  Could not remove the Firefox machine extension policy: $($storeCleanup.FirefoxFallbackError)"
        }
        elseif ($storeCleanup.FirefoxFallbackUsed -and -not $storeCleanup.FirefoxFallbackRemoved) {
            Write-InstallerWarning '  The Firefox machine extension policy entry was not removed (absent, externally managed, or a store failure); see the OpenPath log.'
        }
    }

    $registryPaths = @(Get-OpenPathFirefoxNativeHostRegistryPaths)
    if (-not $storeRemovalDone) {
        # Fallback: direct key removal does not touch the local GPO, so say so.
        Write-InstallerWarning '  Browser policy store unavailable; removing Chromium policy keys directly. The local GPO may still hold OpenPath entries.'
        $registryPaths += @(Get-OpenPathChromiumFallbackPolicyRegistryPaths)
    }
    foreach ($registryPath in $registryPaths) {
        Remove-OpenPathInstallerRegistryKeyIfPresent -RegistryPath $registryPath
    }
}

function Stop-OpenPathInstallerAcrylicService {
    <#
    .SYNOPSIS
        Stops the Acrylic DNS proxy service; does not uninstall Acrylic regardless of the KeepAcrylic flag (removal is intentionally omitted from reinstall cleanup)
    .PARAMETER KeepAcrylic
        When set, suppresses the informational warning about intentional Acrylic preservation
    #>
    param([switch]$KeepAcrylic)

    if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) { return }
    if (-not (Get-Command -Name Stop-Service -ErrorAction SilentlyContinue)) { return }

    $acrylicService = Get-Service -DisplayName '*Acrylic*' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($acrylicService -and -not (Stop-OpenPathServiceBounded -ServiceName $acrylicService.Name)) {
        if (Get-Command -Name Write-InstallerWarning -ErrorAction SilentlyContinue) {
            Write-InstallerWarning '  Acrylic did not stop in time'
        }
    }

    if (-not $KeepAcrylic) {
        Write-InstallerWarning '  Acrylic removal is intentionally not performed by reinstall cleanup'
    }
}

function Remove-OpenPathInstallerAgentService {
    <#
    .SYNOPSIS
        Removes the openpathd service; throws when it stays registered or running
    #>
    $removal = Remove-OpenPathAgentService
    if (-not $removal.Success) {
        throw "The OpenPath DNS service (OpenPathAgentSvc) could not be removed: $($removal.Detail). Restart the computer and run the installer again."
    }
}

function Start-OpenPathInstallerDnsEngine {
    <#
    .SYNOPSIS
        Starts one DNS engine service when neither runs, preferring the one set to
        start at boot; throws when none starts
    #>
    if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) { return }

    $engines = @(
        @(Get-Service -DisplayName '*Acrylic*' -ErrorAction SilentlyContinue | Select-Object -First 1) +
        @(Get-Service -Name 'OpenPathAgentSvc' -ErrorAction SilentlyContinue) |
            Where-Object { $_ }
    )
    if (@($engines | Where-Object { [string]$_.Status -eq 'Running' }).Count -gt 0) { return }

    $startFailure = $null
    $ordered = @($engines | Where-Object { [string]$_.StartType -eq 'Automatic' }) +
    @($engines | Where-Object { [string]$_.StartType -ne 'Automatic' })
    foreach ($engine in $ordered) {
        try {
            # A machine that switched engines has Acrylic disabled.
            if ([string]$engine.StartType -eq 'Disabled') {
                Set-Service -Name $engine.Name -StartupType Automatic -ErrorAction Stop
            }
            Start-Service -Name $engine.Name -ErrorAction Stop
            return
        }
        catch {
            $startFailure = $_
        }
    }
    if ($startFailure) { throw $startFailure }
}

function Remove-OpenPathInstallerDnsFailureArtifacts {
    <#
    .SYNOPSIS
        Removes the control-plane hosts valve and the DNS failure-mode state/cache artifacts.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [string]$HostsPath = ''
    )

    $result = Remove-OpenPathDnsFailureCleanupArtifacts -OpenPathRoot $OpenPathRoot -HostsPath $HostsPath
    if ($result.HostsError -and (Get-Command -Name Write-InstallerWarning -ErrorAction SilentlyContinue)) {
        Write-InstallerWarning "  Could not remove the control-plane hosts valve: $($result.HostsError)"
    }
}

function Remove-OpenPathInstallerInstallRoot {
    <#
    .SYNOPSIS
        Removes the OpenPath install root directory, retrying up to five times; when KeepLogs is set, preserves the data\logs subtree
    .PARAMETER OpenPathRoot
        Root directory to remove
    .PARAMETER KeepLogs
        When set, removes all content except data\logs
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [switch]$KeepLogs
    )

    if (-not (Test-Path $OpenPathRoot)) { return }

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            Stop-OpenPathInstallerRootedProcess -OpenPathRoot $OpenPathRoot

            if ($KeepLogs) {
                Get-ChildItem $OpenPathRoot -Exclude 'data' -ErrorAction SilentlyContinue |
                    Remove-Item -Recurse -Force -ErrorAction Stop

                $dataPath = Join-Path $OpenPathRoot 'data'
                if (Test-Path $dataPath) {
                    Get-ChildItem $dataPath -Exclude 'logs' -ErrorAction SilentlyContinue |
                        Remove-Item -Recurse -Force -ErrorAction Stop
                }
                return
            }

            Remove-Item $OpenPathRoot -Recurse -Force -ErrorAction Stop
            if (-not (Test-Path $OpenPathRoot)) { return }
        }
        catch {
            if ($attempt -eq 5) { throw }
            Start-Sleep -Milliseconds (300 * $attempt)
        }
    }
}

function Invoke-OpenPathInstallerBrowserArtifactsCleanupWithOldModules {
    <#
    .SYNOPSIS
        Runs the browser artifact cleanup with the OLD install's Browser.psm1 so the policy store removes OpenPath's entries from the local GPO before the install root is wiped
    .DESCRIPTION
        Reinstall cleanup runs before the installer imports its modules. Without the old Browser
        module only the registry keys could be deleted, leaving OpenPath's entries in Registry.pol
        (the policy store ledger in HKLM:\SOFTWARE\OpenPath\PolicyStore still identifies them, but
        builds that kept it under data\ lose it with the install root). A missing old module is
        reported. The modules imported here are removed again so the installer imports the new code fresh.
    .PARAMETER OpenPathRoot
        Root directory of the existing installation
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $browserModulePath = Join-Path $OpenPathRoot 'lib\Browser.psm1'
    $loadedBefore = @(Get-Module -All -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.Path })
    $imported = $false
    if (Test-Path -LiteralPath $browserModulePath -PathType Leaf) {
        try {
            Import-Module $browserModulePath -Force -Global -ErrorAction Stop
            $imported = $true
        }
        catch {
            Write-InstallerWarning "  Could not load the existing Browser module to clean the local GPO policy store: $_"
        }
    }
    else {
        Write-InstallerWarning "  Existing Browser module not found at ${browserModulePath}; the local GPO may still hold OpenPath browser policy entries."
    }

    try {
        Remove-OpenPathInstallerBrowserArtifacts
    }
    finally {
        if ($imported) {
            # Remove everything this cleanup loaded from the old install (Browser and its nested
            # modules, PolicyStore, Common...) so no stale copy survives into the new install.
            $libPrefix = (Join-Path $OpenPathRoot 'lib') + [System.IO.Path]::DirectorySeparatorChar
            foreach ($module in @(Get-Module -All -ErrorAction SilentlyContinue)) {
                $modulePath = [string]$module.Path
                if (-not $modulePath -or $modulePath -in $loadedBefore) { continue }
                if ($modulePath.StartsWith($libPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                    Remove-Module -ModuleInfo $module -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }
}

function Invoke-OpenPathInstallerExistingInstallCleanup {
    <#
    .SYNOPSIS
        Orchestrates a full pre-reinstall cleanup: stops tasks and the Acrylic service, restores DNS, removes firewall and AppLocker rules, strips browser artifacts, and deletes the install root
    .PARAMETER OpenPathRoot
        Root directory of the existing installation to clean up
    .PARAMETER KeepAcrylic
        When set, preserves the Acrylic DNS proxy installation
    .PARAMETER KeepLogs
        When set, preserves the data\logs directory during install root removal
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [switch]$KeepAcrylic,

        [switch]$KeepLogs
    )

    # A decommission runner may outlive the install it removed (it waits to deliver its
    # result): reinstalling supersedes the decommission, so it must never run against the new
    # install. Done before the existing-install check because the root may already be gone.
    if ($PSCmdlet.ShouldProcess('Pending OpenPath decommission runner', 'Cancel before reinstall')) {
        Remove-OpenPathDecommissionRunner
    }

    if (-not (Test-OpenPathExistingInstallation -OpenPathRoot $OpenPathRoot)) {
        return $false
    }

    if (-not $PSCmdlet.ShouldProcess('Existing OpenPath installation', 'Remove before reinstall while keeping Acrylic and logs')) {
        return $false
    }

    Write-InstallerWarning '  Existing OpenPath installation detected; cleaning before reinstall'

    Stop-OpenPathInstallerScheduledTasks
    Restore-OpenPathInstallerDnsSettings
    # An adapter still on 127.0.0.1 needs the engine that answers there. openpathd lives in
    # the folder about to be emptied, so then nothing more can be removed.
    $adaptersStillLocal = $true
    try { $adaptersStillLocal = Test-OpenPathDnsLoopbackResolverPresent }
    catch { Write-InstallerWarning "  The network adapters could not be read, so 127.0.0.1 counts as still in use: $_" }
    if ($adaptersStillLocal -and (Get-Command -Name Get-Service -ErrorAction SilentlyContinue) -and
        (Get-Service -Name 'OpenPathAgentSvc' -ErrorAction SilentlyContinue)) {
        throw 'A network adapter still points at 127.0.0.1 after the DNS restore, so openpathd was left running. Set the adapter to the DNS of its network and run the installer again.'
    }
    Remove-OpenPathInstallerFirewallRules
    # Before the folder goes: it holds the original start type of each USB driver.
    Restore-OpenPathVmInternet -OpenPathRoot $OpenPathRoot
    Remove-OpenPathInstallerAppLockerRules -OpenPathRoot $OpenPathRoot
    Remove-OpenPathInstallerRestrictedGroup
    Invoke-OpenPathInstallerBrowserArtifactsCleanupWithOldModules -OpenPathRoot $OpenPathRoot
    if ($adaptersStillLocal) {
        Write-InstallerWarning '  A network adapter still points at 127.0.0.1; Acrylic was left running'
    }
    else {
        Stop-OpenPathInstallerAcrylicService -KeepAcrylic:$KeepAcrylic
    }
    Remove-OpenPathInstallerAgentService
    Remove-OpenPathInstallerDnsFailureArtifacts -OpenPathRoot $OpenPathRoot
    Remove-OpenPathInstallerInstallRoot -KeepLogs:$KeepLogs -OpenPathRoot $OpenPathRoot

    Write-InstallerVerbose '  Existing OpenPath installation cleaned'
    return $true
}

function Test-OpenPathInstallerFirewallRulesPresent {
    <#
    .SYNOPSIS
        Returns true when any OpenPath-DNS-* or OpenPath-VM-* firewall rule still exists,
        or when neither the firewall provider nor the registry can be queried.
    #>
    if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) { return $false }

    foreach ($prefix in @('OpenPath-DNS-*', 'OpenPath-VM-*')) {
        try {
            $remaining = @(Get-NetFirewallRule -DisplayName $prefix -ErrorAction Stop)
            if ($remaining.Count -gt 0) {
                return $true
            }
        }
        catch {
            $message = [string]$_
            if ($_.FullyQualifiedErrorId -like 'CmdletizationQuery_NotFound*' -or
                $message -match 'No MSFT_NetFirewallRule objects found') {
                continue
            }
            # A failed provider says nothing about the rules (see Remove-OpenPathFirewallOwnedRules).
            return (Test-OpenPathFirewallRegistryRulesPresent -RulePrefix 'OpenPath-DNS', 'OpenPath-VM')
        }
    }

    return $false
}

function Write-OpenPathInstallerRollbackLogLine {
    # Best-effort WARN line written to openpath.log when the log directory already exists.
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    if (Get-Command -Name Write-OpenPathInstallerLogEntry -ErrorAction SilentlyContinue) {
        Write-OpenPathInstallerLogEntry -OpenPathRoot $OpenPathRoot -Level WARN -Message $Message
        return
    }

    try {
        $logDir = Join-Path $OpenPathRoot 'data\logs'
        if (-not (Test-Path -LiteralPath $logDir)) { return }
        $logPath = Join-Path $logDir 'openpath.log'
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $entry = "$timestamp [WARN] [Installer.Cleanup.ps1] [PID:$PID] $Message$([Environment]::NewLine)"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($entry)
        $stream = [System.IO.File]::Open($logPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::Write, [System.IO.FileShare]::ReadWrite)
        try {
            $stream.Seek(0, [System.IO.SeekOrigin]::End) | Out-Null
            $stream.Write($bytes, 0, $bytes.Length)
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        # Best-effort rollback logging must never mask rollback results.
    }
}

function Invoke-OpenPathInstallRollback {
    <#
    .SYNOPSIS
        Rolls back OpenPath-owned changes after an installation failure and verifies non-operational state.
    .PARAMETER OpenPathRoot
        Root directory of the OpenPath installation.
    #>
    param(
        [Parameter(Mandatory = $false)]
        [string]$OpenPathRoot = 'C:\OpenPath'
    )

    if ($script:OpenPathInstallerRollingBack) { return $script:OpenPathInstallRollbackResult }
    $script:OpenPathInstallerRollingBack = $true

    if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) {
        Write-InstallerWarning 'Installation failed after mutations; rolling back OpenPath-owned changes.'
    }
    $rollbackErrors = @()
    try { Stop-OpenPathInstallerScheduledTasks } catch { $rollbackErrors += "tasks: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback task cleanup failed: $_" } }
    try { Restore-OpenPathInstallerDnsSettings } catch { $rollbackErrors += "dns: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback DNS restore failed: $_" } }
    try { Remove-OpenPathInstallerFirewallRules } catch { $rollbackErrors += "firewall: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback firewall cleanup failed: $_" } }
    try { Restore-OpenPathVmInternet -OpenPathRoot $OpenPathRoot } catch { $rollbackErrors += "vmInternet: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback virtual machine access restore failed: $_" } }
    # The removal returns a status object that must not become part of the rollback result.
    try { $null = Remove-OpenPathInstallerAppLockerRules -OpenPathRoot $OpenPathRoot } catch { $rollbackErrors += "applocker: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback AppLocker cleanup failed: $_" } }
    try { Remove-OpenPathInstallerRestrictedGroup } catch { $rollbackErrors += "restrictedGroup: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback restricted group cleanup failed: $_" } }
    try { Remove-OpenPathInstallerBrowserArtifacts } catch { $rollbackErrors += "browserArtifacts: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback browser artifacts cleanup failed: $_" } }
    # Check connectivity state (no active adapter on 127.0.0.1 and no OpenPath firewall rules).
    # Adapters or firewall rules that cannot be read count as not restored.
    $adaptersStillLocal = $true
    $dnsProbeError = ''
    try { $adaptersStillLocal = Test-OpenPathDnsLoopbackResolverPresent } catch { $dnsProbeError = [string]$_ }
    $firewallRulesRemain = Test-OpenPathInstallerFirewallRulesPresent
    $dnsRestored = (-not $adaptersStillLocal) -and (-not $firewallRulesRemain)
    $dnsRestoreRetryAttempted = $false

    if (-not $dnsRestored) {
        $dnsRestoreRetryAttempted = $true
        $reasons = @()
        if ($adaptersStillLocal) { $reasons += 'loopback-dns' }
        if ($firewallRulesRemain) { $reasons += 'firewall-rules' }
        $retryMessage = "Rollback connectivity check failed ($($reasons -join ', ')); retrying DNS/firewall restore once."
        if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  $retryMessage" }
        Write-OpenPathInstallerRollbackLogLine -OpenPathRoot $OpenPathRoot -Message $retryMessage

        if ($adaptersStillLocal) {
            try { Restore-OpenPathInstallerDnsSettings } catch { $rollbackErrors += "dns: retry failed: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback DNS retry failed: $_" } }
        }
        if ($firewallRulesRemain) {
            try { Remove-OpenPathInstallerFirewallRules } catch { $rollbackErrors += "firewall: retry failed: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback firewall retry failed: $_" } }
        }

        $adaptersStillLocal = $true
        $dnsProbeError = ''
        try { $adaptersStillLocal = Test-OpenPathDnsLoopbackResolverPresent } catch { $dnsProbeError = [string]$_ }
        $firewallRulesRemain = Test-OpenPathInstallerFirewallRulesPresent
        $dnsRestored = (-not $adaptersStillLocal) -and (-not $firewallRulesRemain)
        Write-OpenPathInstallerRollbackLogLine -OpenPathRoot $OpenPathRoot -Message "Rollback connectivity retry finished; dnsRestored=$dnsRestored adaptersStillLocal=$adaptersStillLocal firewallRulesRemain=$firewallRulesRemain."
    }

    if ($dnsProbeError) {
        $rollbackErrors += "dns: $dnsProbeError"
    }
    if ($adaptersStillLocal) {
        $rollbackErrors += 'dns: an adapter still points at 127.0.0.1; the DNS engine was left running'
        if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning '  Rollback left the DNS engine running: an adapter still points at 127.0.0.1' }
        try { Start-OpenPathInstallerDnsEngine } catch { $rollbackErrors += "agentService: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback could not start the DNS engine: $_" } }
    }
    else {
        try { Stop-OpenPathInstallerAcrylicService -KeepAcrylic } catch { $rollbackErrors += "acrylic: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback Acrylic stop failed: $_" } }
        # The folder stays, so the engine record must not outlive the service it names.
        try {
            Remove-OpenPathInstallerAgentService
            Remove-OpenPathDnsEngineRecord -OpenPathRoot $OpenPathRoot
        } catch { $rollbackErrors += "agentService: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback openpathd removal failed: $_" } }
    }
    try { Remove-OpenPathInstallerDnsFailureArtifacts -OpenPathRoot $OpenPathRoot } catch { $rollbackErrors += "dnsFailureArtifacts: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback DNS failure artifact cleanup failed: $_" } }
    try {
        $configPath = Join-Path $OpenPathRoot 'data\config.json'
        if (Test-Path -LiteralPath $configPath) {
            Remove-Item -LiteralPath $configPath -Force -ErrorAction Stop
        }
    } catch { $rollbackErrors += "config: $_"; if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback config removal failed: $_" } }

    $verifiedNonOperational = $true
    if (Test-Path -LiteralPath (Join-Path $OpenPathRoot 'data\config.json')) {
        $verifiedNonOperational = $false
        if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning '  Rollback verification warning: config.json is still present' }
    }
    if (Get-Command -Name Get-ScheduledTask -ErrorAction SilentlyContinue) {
        $remainingTasks = @(Get-ScheduledTask -TaskName 'OpenPath-*' -ErrorAction SilentlyContinue)
        if ($remainingTasks.Count -gt 0) {
            $verifiedNonOperational = $false
            if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback verification warning: $($remainingTasks.Count) OpenPath scheduled task(s) still present" }
        }
    }
    if (Test-OpenPathRestrictedLocalGroupPresent) {
        $verifiedNonOperational = $false
        if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning '  Rollback verification warning: OpenPath-Restricted group still present' }
    }
    try {
        $residualRuleCount = Get-OpenPathManagedAppLockerRuleCount
        if ($residualRuleCount -gt 0) {
            $verifiedNonOperational = $false
            if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning "  Rollback verification warning: $residualRuleCount OpenPath AppLocker rule(s) still present in local policy" }
        }
        if (Get-Command -Name 'Test-OpenPathAppControlMdmPolicyPresent' -ErrorAction SilentlyContinue) {
            if (Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot) {
                $verifiedNonOperational = $false
                if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning '  Rollback verification warning: OpenPath MDM AppLocker instances still present' }
            }
        }
    }
    catch {
        $rollbackErrors += "applockerVerify: $_"
    }

    if ($firewallRulesRemain) {
        $verifiedNonOperational = $false
        $rollbackErrors += 'firewall: OpenPath firewall rules are still present after rollback retry'
        if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) { Write-InstallerWarning '  Rollback verification warning: OpenPath firewall rules are still present' }
    }

    $script:OpenPathInstallRollbackResult = [pscustomobject]@{
        Attempted                = $true
        Success                  = ($rollbackErrors.Count -eq 0)
        VerifiedNonOperational   = $verifiedNonOperational
        DnsRestored              = [bool]$dnsRestored
        DnsRestoreRetryAttempted = [bool]$dnsRestoreRetryAttempted
        Errors                   = @($rollbackErrors)
    }

    if (Get-Command Write-InstallerWarning -ErrorAction SilentlyContinue) {
        Write-InstallerWarning "Rollback completed; verifiedNonOperational=$verifiedNonOperational dnsRestored=$dnsRestored errors=$($rollbackErrors.Count); OpenPath logs were left in place for diagnosis."
    }

    return $script:OpenPathInstallRollbackResult
}
