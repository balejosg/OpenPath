if (-not (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $capabilityStoragePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\CapabilityStorage.ps1'
    if (Test-Path $capabilityStoragePath -ErrorAction SilentlyContinue) {
        . $capabilityStoragePath
    }
}
if (-not (Get-Command -Name 'Get-OpenPathNativeHostArtifactNames' -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $nativeHostArtifactCatalogPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\NativeHost.ArtifactCatalog.ps1'
    if (Test-Path $nativeHostArtifactCatalogPath -ErrorAction SilentlyContinue) {
        . $nativeHostArtifactCatalogPath
    }
}

function Initialize-OpenPathInstallDirectories {
    <#
    .SYNOPSIS
        Creates the OpenPath runtime directory tree and applies restrictive ACLs, including browser-extension and captive-portal subdirectories
    .PARAMETER OpenPathRoot
        Root installation directory, typically C:\OpenPath
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot
    )

    $dirs = @(
        "$OpenPathRoot\lib",
        "$OpenPathRoot\lib\internal",
        "$OpenPathRoot\lib\install",
        "$OpenPathRoot\scripts",
        "$OpenPathRoot\data\logs",
        "$OpenPathRoot\data\runtime-dependency-queue",
        "$OpenPathRoot\data\captive-portal-recovery-queue",
        "$OpenPathRoot\data\captive-portal-recovery-result",
        "$OpenPathRoot\data\captive-portal-recovery-progress",
        "$OpenPathRoot\browser-extension\firefox",
        "$OpenPathRoot\browser-extension\firefox-release",
        "$OpenPathRoot\browser-extension\chromium-managed",
        "$OpenPathRoot\browser-extension\chromium-unmanaged"
    )

    foreach ($dir in $dirs) {
        if (-not (Test-Path $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
    }
    Write-InstallerVerbose "  Estructura creada en $OpenPathRoot"

    Write-InstallerVerbose "  Applying restrictive permissions..."
    try {
        Set-OpenPathCapabilityStorageAcl -Path $OpenPathRoot -Profile RestrictedRoot
        Write-InstallerVerbose "  Permisos aplicados (solo SYSTEM y Administradores)"
    }
    catch {
        Write-InstallerWarning "  WARNING: Could not restrict permissions: $_"
    }

    $browserExtensionAclPath = "$OpenPathRoot\browser-extension"
    if (Test-Path $browserExtensionAclPath) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $browserExtensionAclPath -Profile BrowserExtensionRead
            Write-InstallerVerbose "  Read access granted for browser extension artifacts"
        }
        catch {
            Write-InstallerWarning "  WARNING: Could not enable read access for browser-extension: $_"
        }
    }

    $runtimeDependencyQueuePath = Get-OpenPathCapabilityStoragePath -Name RuntimeDependencyQueue -OpenPathRoot $OpenPathRoot
    if (Test-Path $runtimeDependencyQueuePath) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $runtimeDependencyQueuePath -Profile RuntimeDependencyQueue
            Write-InstallerVerbose "  Runtime dependency queue write access granted for browser users"
        }
        catch {
            Write-InstallerWarning "  WARNING: Could not enable write access for runtime-dependency-queue: $_"
        }
    }

    $captivePortalRecoveryQueuePath = Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryQueue -OpenPathRoot $OpenPathRoot
    if (Test-Path $captivePortalRecoveryQueuePath) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $captivePortalRecoveryQueuePath -Profile CaptivePortalRecoveryQueue
            Write-InstallerVerbose "  Captive portal recovery queue write access granted for browser users"
        }
        catch {
            Write-InstallerWarning "  WARNING: Could not enable write access for captive-portal-recovery-queue: $_"
        }
    }

    $captivePortalRecoveryResultPath = Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryResult -OpenPathRoot $OpenPathRoot
    if (Test-Path $captivePortalRecoveryResultPath) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $captivePortalRecoveryResultPath -Profile CaptivePortalRecoveryResultRead
            Write-InstallerVerbose "  Captive portal recovery result read access granted for browser users"
        }
        catch {
            Write-InstallerWarning "  WARNING: Could not enable read access for captive-portal-recovery-result: $_"
        }
    }

    $captivePortalRecoveryProgressPath = Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryProgress -OpenPathRoot $OpenPathRoot
    if (Test-Path $captivePortalRecoveryProgressPath) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $captivePortalRecoveryProgressPath -Profile CaptivePortalRecoveryResultRead
            Write-InstallerVerbose "  Captive portal recovery progress read access granted for browser users"
        }
        catch {
            Write-InstallerWarning "  WARNING: Could not enable read access for captive-portal-recovery-progress: $_"
        }
    }
}

function Copy-OpenPathInstallerRuntime {
    <#
    .SYNOPSIS
        Stages all runtime modules, scripts, and browser-extension artifacts from the installer package into the OpenPath install root
    .PARAMETER OpenPathRoot
        Root installation directory, typically C:\OpenPath
    .PARAMETER ScriptDir
        Directory containing the installer package layout
    .PARAMETER Unattended
        Skips interactive prompts during optional browser guidance steps
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$ScriptDir,

        [switch]$Unattended,

        [switch]$RequireCompleteStaging,

        [string]$ChromeExtensionStoreUrl = "",

        [string]$EdgeExtensionStoreUrl = "",

        [string]$FirefoxExtensionId = "",

        [string]$FirefoxExtensionInstallUrl = ""
    )

    $requiredScriptFiles = @(
        'Apply-RuntimeDependencyQueue.ps1',
        'Enroll-Machine.ps1',
        'Pre-Install-Validation.ps1',
        'Recover-CaptivePortal.ps1',
        'Recover-OpenPathAgentUpdate.ps1',
        'Start-RuntimeDependencyWorker.ps1',
        'Start-SSEListener.ps1',
        'Test-DNSHealth.ps1',
        'Test-OpenPathAgentUpdateHealth.ps1',
        'Update-OpenPath.ps1'
    )

    Get-ChildItem "$ScriptDir\lib\*.psm1" -ErrorAction Stop |
        Copy-Item -Destination "$OpenPathRoot\lib\" -Force -ErrorAction Stop
    Get-ChildItem "$ScriptDir\lib\internal\*.ps1" -ErrorAction Stop |
        Copy-Item -Destination "$OpenPathRoot\lib\internal\" -Force -ErrorAction Stop
    New-Item -ItemType Directory -Path "$OpenPathRoot\lib\install" -Force | Out-Null
    Get-ChildItem "$ScriptDir\lib\install\*.ps1" -ErrorAction Stop |
        Copy-Item -Destination "$OpenPathRoot\lib\install\" -Force -ErrorAction Stop
    if (-not (Test-Path (Join-Path $OpenPathRoot 'lib\install\Installer.Cleanup.ps1'))) {
        throw "Required installer helper was not staged into OpenPath runtime: Installer.Cleanup.ps1"
    }

    # The canary release verifier reads this data file; the extension-filtered copies
    # above skip it, and without it every signed canary release is rejected.
    $releasePublicKeySource = Join-Path $ScriptDir 'lib\agent-release-public-key.xml'
    if (-not (Test-Path -LiteralPath $releasePublicKeySource -PathType Leaf)) {
        throw "Agent release public key not found in installer package: $releasePublicKeySource"
    }
    Copy-Item -LiteralPath $releasePublicKeySource -Destination "$OpenPathRoot\lib\" -Force -ErrorAction Stop

    $browserPolicySpecCandidates = @(
        (Join-Path $ScriptDir 'runtime\browser-policy-spec.json'),
        [System.IO.Path]::GetFullPath((Join-Path $ScriptDir '..\runtime\browser-policy-spec.json'))
    )
    $browserPolicySpecInstalled = $false

    foreach ($browserPolicySpecSource in $browserPolicySpecCandidates) {
        if (Test-Path $browserPolicySpecSource) {
            Copy-Item $browserPolicySpecSource -Destination "$OpenPathRoot\lib\browser-policy-spec.json" -Force
            $browserPolicySpecInstalled = $true
            break
        }
    }
    if (-not $browserPolicySpecInstalled) {
        throw "Browser policy spec not found in installer runtime ($($browserPolicySpecCandidates -join ', '))"
    }

    foreach ($requiredScriptFile in $requiredScriptFiles) {
        $requiredScriptSource = Join-Path (Join-Path $ScriptDir 'scripts') $requiredScriptFile
        if (-not (Test-Path $requiredScriptSource)) {
            throw "Required installer script missing from bootstrap package: $requiredScriptSource"
        }
    }

    Get-ChildItem "$ScriptDir\scripts\*.ps1" -ErrorAction Stop |
        Copy-Item -Destination "$OpenPathRoot\scripts\" -Force -ErrorAction Stop
    Get-ChildItem "$ScriptDir\scripts\*.cmd" -ErrorAction SilentlyContinue |
        Copy-Item -Destination "$OpenPathRoot\scripts\" -Force -ErrorAction Stop

    foreach ($requiredScriptFile in $requiredScriptFiles) {
        $requiredScriptTarget = Join-Path (Join-Path $OpenPathRoot 'scripts') $requiredScriptFile
        if (-not (Test-Path $requiredScriptTarget)) {
            throw "Required installer script was not staged into OpenPath runtime: $requiredScriptTarget"
        }
    }

    # Keep the operator-facing lifecycle scripts together in the installed
    # root. The offline installer summary advertises the uninstaller and the
    # desktop-survival harness invokes it from C:\OpenPath after a successful
    # install; omitting it here makes rollback depend on the unpacked payload.
    $rootScripts = @('OpenPath.ps1', 'Rotate-Token.ps1', 'Uninstall-OpenPath.ps1')
    foreach ($rootScript in $rootScripts) {
        $sourcePath = Join-Path $ScriptDir $rootScript
        if (Test-Path $sourcePath) {
            Copy-Item $sourcePath -Destination (Join-Path $OpenPathRoot $rootScript) -Force
        }
    }

    $browserExtensionCandidates = @(
        (Join-Path $ScriptDir 'browser-extension\firefox'),
        (Join-Path $ScriptDir 'firefox-extension'),
        (Join-Path (Split-Path $ScriptDir -Parent) 'firefox-extension')
    )
    $browserExtensionSource = $browserExtensionCandidates |
        Where-Object { Test-Path (Join-Path $_ 'manifest.json') } |
        Select-Object -First 1

    if ($browserExtensionSource) {
        $browserExtensionTarget = "$OpenPathRoot\browser-extension\firefox"
        $requiredItems = @('manifest.json', 'dist', 'popup', 'icons', 'blocked')
        $missingItems = @(
            $requiredItems | Where-Object { -not (Test-Path (Join-Path $browserExtensionSource $_)) }
        )

        if ($missingItems.Count -eq 0) {
            Remove-Item $browserExtensionTarget -Recurse -Force -ErrorAction SilentlyContinue
            New-Item -ItemType Directory -Path $browserExtensionTarget -Force | Out-Null

            foreach ($item in $requiredItems) {
                Copy-Item (Join-Path $browserExtensionSource $item) -Destination $browserExtensionTarget -Recurse -Force
            }

            if (Test-Path (Join-Path $browserExtensionSource 'native')) {
                Copy-Item (Join-Path $browserExtensionSource 'native') -Destination $browserExtensionTarget -Recurse -Force
            }

            Write-InstallerVerbose "  Firefox development extension assets staged in $OpenPathRoot\browser-extension\firefox"
        }
        else {
            Write-InstallerWarning "  WARNING: Firefox development extension source incomplete ($($missingItems -join ', '))"
        }
    }
    else {
        Write-InstallerWarning "  WARNING: Firefox development extension source not found; local unsigned bundle staging skipped"
    }

    $firefoxNativeHostTarget = "$OpenPathRoot\browser-extension\firefox\native"
    $nativeHostSourceRoot = Join-Path $ScriptDir 'scripts'
    $nativeHostArtifacts = @(Get-OpenPathNativeHostArtifactNames)
    $nativeHostSourceRoots = @(Get-OpenPathNativeHostArtifactCandidateRoots -SourceRoot $nativeHostSourceRoot)
    $nativeHostArtifactResolution = Resolve-OpenPathNativeHostArtifactSources -ArtifactNames $nativeHostArtifacts -CandidateRoots $nativeHostSourceRoots
    $nativeHostArtifactSources = $nativeHostArtifactResolution.Sources
    $missingNativeHostArtifacts = @($nativeHostArtifactResolution.Missing)
    $missingRequiredNativeHostArtifacts = @($missingNativeHostArtifacts | Where-Object { -not (Test-OpenPathNativeHostBuildInput -Name $_) })

    if ($missingRequiredNativeHostArtifacts.Count -eq 0) {
        New-Item -ItemType Directory -Path $firefoxNativeHostTarget -Force | Out-Null
        foreach ($nativeHostArtifact in $nativeHostArtifacts) {
            if (-not $nativeHostArtifactSources.ContainsKey($nativeHostArtifact)) { continue }
            Copy-Item (Join-Path $nativeHostArtifactSources[$nativeHostArtifact] $nativeHostArtifact) `
                -Destination (Join-Path $firefoxNativeHostTarget $nativeHostArtifact) `
                -Force
        }

        Write-InstallerVerbose "  Firefox native host assets staged in $OpenPathRoot\browser-extension\firefox\native"
    }
    elseif ($RequireCompleteStaging) {
        throw "Offline installs require staged Firefox native host artifacts ($($missingRequiredNativeHostArtifacts -join ', ') missing)"
    }
    else {
        Write-InstallerWarning "  WARNING: Firefox native host artifacts missing ($($missingRequiredNativeHostArtifacts -join ', '))"
    }

    # Phase 5: stage the compiled-host source in its canonical install-root
    # directory so the build step and the native-host sync resolve it from the
    # installed tree (the reinstall snapshot includes it too). The .cs can live
    # only in native-host/, which is why it travels separately from the runtime
    # support files.
    $nativeHostSourceDir = Join-Path $ScriptDir 'native-host'
    $installedNativeHostDir = Join-Path $OpenPathRoot 'native-host'
    if (Test-Path -LiteralPath $nativeHostSourceDir -PathType Container) {
        New-Item -ItemType Directory -Path $installedNativeHostDir -Force | Out-Null
        Copy-Item -Path (Join-Path $nativeHostSourceDir '*') -Destination $installedNativeHostDir -Recurse -Force -ErrorAction Stop
        Write-InstallerVerbose "  Compiled native host source staged in $installedNativeHostDir"
    }
    elseif ($RequireCompleteStaging -and $nativeHostArtifacts -contains 'OpenPathNativeHost.cs' -and -not (Test-Path (Join-Path $installedNativeHostDir 'OpenPathNativeHost.cs'))) {
        throw 'Offline installs require the compiled native host source (native-host\OpenPathNativeHost.cs missing)'
    }

    # Phase 8: keep the payload manifest in the install root so the signed
    # native host verification can anchor on its sha256 entry (the primary
    # anchor). Offline installs already verify this manifest before
    # installation; the scripts-zip install has no manifest and the product
    # falls back to the signing metadata hash.
    $payloadManifestSource = Join-Path $ScriptDir 'payload-manifest.json'
    if (Test-Path -LiteralPath $payloadManifestSource -PathType Leaf) {
        Copy-Item -LiteralPath $payloadManifestSource -Destination (Join-Path $OpenPathRoot 'payload-manifest.json') -Force
        Write-InstallerVerbose "  Payload manifest staged in $OpenPathRoot\payload-manifest.json"
    }

    $firefoxReleaseCandidates = @(
        (Join-Path $ScriptDir 'firefox-release'),
        (Join-Path $ScriptDir 'browser-extension\firefox-release'),
        (Join-Path $ScriptDir 'firefox-extension\build\firefox-release'),
        (Join-Path (Split-Path $ScriptDir -Parent) 'firefox-extension\build\firefox-release')
    )
    $firefoxReleaseSource = $firefoxReleaseCandidates |
        Where-Object { Test-Path (Join-Path $_ 'metadata.json') } |
        Select-Object -First 1

    if ($firefoxReleaseSource) {
        $firefoxReleaseTarget = "$OpenPathRoot\browser-extension\firefox-release"
        Remove-Item $firefoxReleaseTarget -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $firefoxReleaseTarget -Force | Out-Null

        Copy-Item (Join-Path $firefoxReleaseSource 'metadata.json') -Destination (Join-Path $firefoxReleaseTarget 'metadata.json') -Force

        $firefoxReleaseXpiSource = Join-Path $firefoxReleaseSource 'openpath-firefox-extension.xpi'
        if (Test-Path $firefoxReleaseXpiSource) {
            Copy-Item $firefoxReleaseXpiSource -Destination (Join-Path $firefoxReleaseTarget 'openpath-firefox-extension.xpi') -Force
        }

        Write-InstallerVerbose "  Signed Firefox Release artifacts staged in $OpenPathRoot\browser-extension\firefox-release"
    }
    elseif ($RequireCompleteStaging) {
        throw "Offline installs require staged signed Firefox Release artifacts (metadata.json and openpath-firefox-extension.xpi); none found in $($firefoxReleaseCandidates -join ', ')"
    }
    elseif (-not ($FirefoxExtensionId -and $FirefoxExtensionInstallUrl)) {
        Write-InstallerWarning "  WARNING: Firefox Release extension auto-install requires a signed XPI distribution (AMO, HTTPS URL, or staged signed artifact)."
        Write-InstallerWarning "  Firefox browser policies will not be written until a signed extension distribution is configured."
    }

    $chromiumManagedCandidates = @(
        (Join-Path $ScriptDir 'chromium-managed'),
        (Join-Path $ScriptDir 'browser-extension\chromium-managed'),
        (Join-Path $ScriptDir 'firefox-extension\build\chromium-managed'),
        (Join-Path (Split-Path $ScriptDir -Parent) 'firefox-extension\build\chromium-managed')
    )
    $chromiumManagedSource = $chromiumManagedCandidates |
        Where-Object { Test-Path (Join-Path $_ 'metadata.json') } |
        Select-Object -First 1

    if ($chromiumManagedSource) {
        $chromiumManagedTarget = "$OpenPathRoot\browser-extension\chromium-managed"
        Remove-Item $chromiumManagedTarget -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path $chromiumManagedTarget -Force | Out-Null
        Copy-Item (Join-Path $chromiumManagedSource 'metadata.json') -Destination (Join-Path $chromiumManagedTarget 'metadata.json') -Force
        Write-InstallerVerbose "  Chromium managed rollout metadata staged in $OpenPathRoot\browser-extension\chromium-managed"
    }
    elseif ($RequireCompleteStaging) {
        throw "Offline installs require staged Chromium managed rollout metadata (metadata.json); none found in $($chromiumManagedCandidates -join ', ')"
    }
    else {
        Write-InstallerWarning "  WARNING: Chromium managed rollout metadata not found in browser-extension\chromium-managed or firefox-extension\build\chromium-managed; Edge/Chrome managed extension install skipped"
    }

    if (-not $chromiumManagedSource) {
        if (-not (Install-OpenPathChromiumUnmanagedGuidance `
            -ChromeStoreUrl $ChromeExtensionStoreUrl `
            -EdgeStoreUrl $EdgeExtensionStoreUrl `
            -Unattended:$Unattended)) {
            Write-InstallerWarning "  WARNING: No Chromium store URLs configured; non-managed Chrome/Edge installs require user-initiated store install."
        }
    }

    Write-InstallerWarning "  Chrome/Edge force-install is not available on unmanaged Windows; use store guidance, Firefox auto-install, or a managed CRX/update-manifest rollout."
    Write-InstallerVerbose "  Modulos copiados"
}
