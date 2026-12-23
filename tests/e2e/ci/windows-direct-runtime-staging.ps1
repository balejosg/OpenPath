. (Join-Path $PSScriptRoot 'windows-dns-engine.ps1')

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

function Copy-OpenPathDirectRunnerAgentPrebuilt {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [Parameter(Mandatory = $true)][string]$InstalledOpenPathRoot,
        [string]$MissingArtifactContext = 'direct-runner overlay'
    )

    $agentTarget = Join-Path $InstalledOpenPathRoot 'agent\prebuilt'
    foreach ($agentFile in @('openpathd.exe', 'openpathd.prebuilt.json')) {
        $agentFilePath = Join-Path (Join-Path $RepoRoot 'windows\agent\prebuilt') $agentFile
        if (-not (Test-Path -LiteralPath $agentFilePath -PathType Leaf)) {
            throw "Rust prebuilt openpathd was not found in ${MissingArtifactContext}: $agentFilePath"
        }
        New-Item -ItemType Directory -Path $agentTarget -Force | Out-Null
        Copy-Item -LiteralPath $agentFilePath -Destination (Join-Path $agentTarget $agentFile) -Force
    }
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
    # A switch to openpathd leaves Acrylic Disabled; the next lane must be able to start it.
    if (-not (Set-AcrylicServiceAutoStart)) {
        throw 'Acrylic DNS Proxy could not be set to start automatically on this runner; this is a runner setup failure.'
    }

    if (-not $alreadyInstalled) {
        # Same starting point as a runner that already had it: the runner reset
        # leaves the service stopped, and the product starts it with its own
        # configuration instead of the permissive one Acrylic ships with.
        Stop-AcrylicService | Out-Null
    }
}

function Remove-OpenPathDirectRunnerAgent {
    # Leaves nothing that could switch the machine to openpathd: no service, no
    # engine record and no binary to switch to.
    param([Parameter(Mandatory = $true)][string]$InstalledOpenPathRoot)

    $dataRoot = Join-Path $InstalledOpenPathRoot 'data'
    $record = Get-OpenPathE2EDnsEngineRecord -OpenPathRoot $InstalledOpenPathRoot
    if ($record.ActiveEngine -eq 'openpathd' -or (Get-OpenPathE2EDnsEngineService -Engine openpathd)) {
        $failures = @(Remove-OpenPathE2EDnsEngineService)
        if ($failures.Count -gt 0) {
            throw "openpathd could not be removed: $($failures -join '; ')"
        }
    }

    $agentRoot = Join-Path (Join-Path $InstalledOpenPathRoot 'agent') 'prebuilt'
    $leftovers = @(
        (Join-Path $dataRoot 'dns-engine.json'),
        (Join-Path $dataRoot 'openpathd-state.json'),
        (Join-Path $agentRoot 'openpathd.exe'),
        (Join-Path $agentRoot 'openpathd.prebuilt.json')
    )
    foreach ($path in $leftovers) {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
    }
}

function Update-OpenPathDirectRunnerPayloadAnchor {
    <#
    .SYNOPSIS
    Makes the manifest of an offline install vouch for the staged binaries.
    .DESCRIPTION
    The product runs no prebuilt binary that the manifest of its installer does not
    list, and an image with an older install has the manifest of that installer.
    #>
    param([Parameter(Mandatory = $true)][string]$InstalledOpenPathRoot)

    if (-not (Test-Path -LiteralPath (Join-Path $InstalledOpenPathRoot 'payload-manifest.json'))) { return }

    $run = Invoke-OpenPathE2EInstalledScript -OpenPathRoot $InstalledOpenPathRoot -Module 'Common' -TimeoutSeconds 300 -Script @'
$staged = [ordered]@{ NativeHost = 'native-host/prebuilt/OpenPath-NativeHost'; AgentService = 'agent/prebuilt/openpathd' }
$keys = @($staged.Keys | Where-Object { Test-Path -LiteralPath (Join-Path $Root "$($staged[$_]).exe") })
$files = @(foreach ($key in $keys) {
        foreach ($path in "$($staged[$key]).exe", "$($staged[$key]).prebuilt.json") {
            [pscustomobject]@{
                relativePath = $path
                sha256       = (Get-FileHash -LiteralPath (Join-Path $Root $path) -Algorithm SHA256).Hash.ToLowerInvariant()
            }
        }
    })
$refresh = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $Root -Journal ([pscustomobject]@{ files = $files })
foreach ($key in $keys) {
    if (-not $refresh.$key.Updated) { throw "the payload manifest does not vouch for ${key}: $($refresh.$key.Reason)" }
}
'@
    if (-not $run.Completed -or $run.ExitCode -ne 0) {
        throw "The staged binaries could not be added to the payload manifest (completed=$($run.Completed) exit=$($run.ExitCode)): $($run.ErrorOutput)"
    }
}

function Update-OpenPathDirectRunnerIntegrityBaseline {
    <#
    .SYNOPSIS
    Records the staged tree as the installed one on a machine that keeps an
    integrity baseline.
    .DESCRIPTION
    These lanes stage instead of installing, so the checkout is their trusted
    source. With the old baseline the watchdog would restore the previous files,
    and the DNS engine step refuses a script that no anchor covers.
    #>
    param([Parameter(Mandatory = $true)][string]$InstalledOpenPathRoot)

    $baselinePath = Join-Path (Join-Path $InstalledOpenPathRoot 'data') 'integrity-baseline.json'
    if (-not (Test-Path -LiteralPath $baselinePath)) { return }

    $run = Invoke-OpenPathE2EInstalledScript -OpenPathRoot $InstalledOpenPathRoot -Module 'Common' -TimeoutSeconds 300 -Script @'
if (-not (Save-OpenPathIntegrityBackup)) { throw 'the integrity backup was not saved' }
if (-not (New-OpenPathIntegrityBaseline)) { throw 'the integrity baseline was not generated' }
'@
    if (-not $run.Completed -or $run.ExitCode -ne 0) {
        throw "The integrity baseline of the staged tree could not be recorded (completed=$($run.Completed) exit=$($run.ExitCode)): $($run.ErrorOutput)"
    }
}

function Stage-OpenPathDirectRunnerRuntime {
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$InstalledOpenPathRoot = 'C:\OpenPath',
        [string]$InstalledRecoveryScriptPath = '',
        [string]$MissingArtifactContext = 'direct-runner overlay',
        # acrylic stages no openpathd, so the machine stays on Acrylic.
        [ValidateSet('openpathd', 'acrylic')][string]$DnsEngine = 'openpathd'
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

    if ($DnsEngine -eq 'openpathd') {
        Copy-OpenPathDirectRunnerAgentPrebuilt `
            -RepoRoot $RepoRoot `
            -InstalledOpenPathRoot $InstalledOpenPathRoot `
            -MissingArtifactContext $MissingArtifactContext
    }
    else {
        Remove-OpenPathDirectRunnerAgent -InstalledOpenPathRoot $InstalledOpenPathRoot
    }

    Update-OpenPathDirectRunnerPayloadAnchor -InstalledOpenPathRoot $InstalledOpenPathRoot

    # Before the tasks: the watchdog runs every minute and must find it in place.
    Install-OpenPathDirectRunnerAcrylic -RepoRoot $RepoRoot

    Update-OpenPathDirectRunnerIntegrityBaseline -InstalledOpenPathRoot $InstalledOpenPathRoot

    Import-Module (Join-Path $RepoRoot 'windows\lib\Services.psm1') -Force
    Register-OpenPathTask -OpenPathRoot $InstalledOpenPathRoot | Out-Null

    if ($DnsEngine -eq 'acrylic') {
        Write-Host 'Staged without openpathd: the machine stays on Acrylic.'
        return
    }

    # A staged machine serves DNS with Acrylic until something runs the engine
    # step, and the Update task does so after a successful cycle. Run it now so
    # the engine does not change in the middle of the lane.
    Write-Host 'Staged openpathd: the machine is on Acrylic until the DNS engine settles.'
    Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $InstalledOpenPathRoot | Out-Null
}
