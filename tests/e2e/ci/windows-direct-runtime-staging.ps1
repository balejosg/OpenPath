function Copy-OpenPathDirectRunnerNativeArtifact {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$InstalledOpenPathRoot,
        [Parameter(Mandatory = $true)][string]$ArtifactName,
        [string]$MissingArtifactContext = 'direct-runner overlay'
    )

    $candidateRoots = @(
        (Join-Path $RepoRoot 'windows\scripts'),
        (Join-Path $RepoRoot 'windows\lib'),
        (Join-Path $RepoRoot 'windows\lib\internal'),
        (Join-Path $RepoRoot 'windows\native-host')
    )
    $sourcePath = $candidateRoots |
        ForEach-Object { Join-Path $_ $ArtifactName } |
        Where-Object { Test-Path -LiteralPath $_ } |
        Select-Object -First 1
    if (-not $sourcePath) {
        throw "Native host artifact was not found in ${MissingArtifactContext}: $ArtifactName"
    }

    $nativeRoot = Join-Path $InstalledOpenPathRoot 'browser-extension\firefox\native'
    New-Item -ItemType Directory -Path $nativeRoot -Force | Out-Null
    Copy-Item -LiteralPath $sourcePath -Destination (Join-Path $nativeRoot $ArtifactName) -Force
}

function Install-OpenPathDirectRunnerAcrylic {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot
    )

    # These lanes do not run the OpenPath installer, and other jobs on the shared
    # runner uninstall Acrylic when they clean up. Without it the product cannot
    # restore protected DNS and the lane fails looking like a product regression.
    Import-Module (Join-Path $RepoRoot 'windows\lib\DNS.psm1') -Force
    $alreadyInstalled = [bool](Test-AcrylicInstalled)
    if (-not $alreadyInstalled) {
        Write-Host 'Acrylic DNS Proxy is missing on this runner; installing it.'
        # The return value can carry Chocolatey output, so check the result instead.
        Install-AcrylicDNS | Out-Null
    }

    if (-not (Test-AcrylicInstalled) -or -not (Ensure-AcrylicService)) {
        throw 'Acrylic DNS Proxy could not be prepared on this runner; this is a runner setup failure, not a captive portal result.'
    }

    if (-not $alreadyInstalled) {
        # Same starting point as a runner that already had it: the runner reset
        # leaves the service stopped, and the product starts it with its own
        # configuration instead of the permissive one Acrylic ships with.
        Stop-AcrylicService | Out-Null
    }
}

function Stage-OpenPathDirectRunnerRuntime {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$InstalledOpenPathRoot = 'C:\OpenPath',
        [string]$InstalledRecoveryScriptPath = '',
        [string]$MissingArtifactContext = 'direct-runner overlay'
    )

    if ([string]::IsNullOrWhiteSpace($InstalledRecoveryScriptPath)) {
        $InstalledRecoveryScriptPath = Join-Path $InstalledOpenPathRoot 'scripts\Recover-CaptivePortal.ps1'
    }

    $installedLibRoot = Join-Path $InstalledOpenPathRoot 'lib'
    $installedScriptRoot = Join-Path $InstalledOpenPathRoot 'scripts'
    New-Item -ItemType Directory -Path $installedLibRoot, $installedScriptRoot -Force | Out-Null

    Copy-Item -Path (Join-Path $RepoRoot 'windows\lib\*') -Destination $installedLibRoot -Recurse -Force
    # Install ALL runtime scripts (Test-DNSHealth.ps1, Recover-CaptivePortal.ps1, etc.),
    # mirroring the production installer. Previously only Recover-CaptivePortal.ps1 was
    # staged, so the registered OpenPath-Watchdog task pointed at a missing
    # scripts\Test-DNSHealth.ps1 and exited 0xFFFD0000 without ever running portal
    # detection -- which is why autonomous detection never entered limited mode.
    Get-ChildItem -Path (Join-Path $RepoRoot 'windows\scripts\*.ps1') -ErrorAction SilentlyContinue |
        Copy-Item -Destination $installedScriptRoot -Force
    Get-ChildItem -Path (Join-Path $RepoRoot 'windows\scripts\*.cmd') -ErrorAction SilentlyContinue |
        Copy-Item -Destination $installedScriptRoot -Force
    Copy-Item `
        -LiteralPath (Join-Path $RepoRoot 'windows\scripts\Recover-CaptivePortal.ps1') `
        -Destination $InstalledRecoveryScriptPath `
        -Force

    $nativeHostArtifactCatalogPath = Join-Path $RepoRoot 'windows\lib\internal\NativeHost.ArtifactCatalog.ps1'
    if (-not (Test-Path -LiteralPath $nativeHostArtifactCatalogPath)) {
        throw "Native host artifact catalog was not found in ${MissingArtifactContext}: NativeHost.ArtifactCatalog.ps1"
    }
    . $nativeHostArtifactCatalogPath

    foreach ($artifactName in @(Get-OpenPathNativeHostArtifactNames)) {
        Copy-OpenPathDirectRunnerNativeArtifact `
            -RepoRoot $RepoRoot `
            -InstalledOpenPathRoot $InstalledOpenPathRoot `
            -ArtifactName $artifactName `
            -MissingArtifactContext $MissingArtifactContext
    }

    # Stage the unified Rust prebuilt native host under the same install-root
    # layout the installer uses so the ensure step can verify and swap it in.
    $prebuiltSource = Join-Path $RepoRoot 'windows\native-host\prebuilt'
    $prebuiltExecutable = Join-Path $prebuiltSource 'OpenPath-NativeHost.exe'
    $prebuiltMetadata = Join-Path $prebuiltSource 'OpenPath-NativeHost.prebuilt.json'
    if (-not (Test-Path -LiteralPath $prebuiltExecutable -PathType Leaf)) {
        throw "Rust prebuilt native host was not found in ${MissingArtifactContext}: $prebuiltExecutable"
    }
    if (-not (Test-Path -LiteralPath $prebuiltMetadata -PathType Leaf)) {
        throw "Rust prebuilt native host metadata was not found in ${MissingArtifactContext}: $prebuiltMetadata"
    }
    $prebuiltTarget = Join-Path $InstalledOpenPathRoot 'native-host\prebuilt'
    New-Item -ItemType Directory -Path $prebuiltTarget -Force | Out-Null
    Copy-Item -LiteralPath $prebuiltExecutable -Destination (Join-Path $prebuiltTarget 'OpenPath-NativeHost.exe') -Force
    Copy-Item -LiteralPath $prebuiltMetadata -Destination (Join-Path $prebuiltTarget 'OpenPath-NativeHost.prebuilt.json') -Force

    # Before the tasks: the watchdog runs every minute and must find it in place.
    Install-OpenPathDirectRunnerAcrylic -RepoRoot $RepoRoot

    Import-Module (Join-Path $RepoRoot 'windows\lib\Services.psm1') -Force
    Register-OpenPathTask -OpenPathRoot $InstalledOpenPathRoot | Out-Null
}
