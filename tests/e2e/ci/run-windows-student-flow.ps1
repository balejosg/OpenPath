# windows student-policy end-to-end runner.
# sets up a local api, postgres, and selenium environment on the windows runner, installs
# the agent, then drives the full student-policy scenario suite with both sse and fallback
# coverage profiles. firefox binary resolution and unsigned-addon support are configured
# automatically. timing evidence is collected per phase and written to the artifacts directory.
# browser enforcement probes run only when explicitly opted in.
# the runner tears down the installed agent and restores firefox state in a finally block.
# invoke through npm run diagnostics:windows:direct -- --mode browser-boundary for the
# combined student-policy plus boundary check flow.
param(
    [switch]$RunBrowserEnforcementProbes,
    [ValidateSet('full', 'fallback-propagation', 'dns-discovery-spike', 'dns-evidence-matrix', 'dns-evidence-matrix-v2', 'browser-dependency-observability-spike')][string]$CoverageProfile = 'full'
)

$ErrorActionPreference = 'Stop'

# Which DNS engine is active and what proves that it serves.
. (Join-Path $PSScriptRoot 'windows-dns-engine.ps1')

$script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$script:OpenPathRoot = 'C:\OpenPath'
# Settled after the first update of the installed client.
$script:DnsEngine = ''
$script:ArtifactsRoot = if ($env:OPENPATH_STUDENT_ARTIFACTS_DIR) {
    [System.IO.Path]::GetFullPath($env:OPENPATH_STUDENT_ARTIFACTS_DIR)
}
else {
    [System.IO.Path]::GetFullPath((Join-Path $script:RepoRoot 'tests\e2e\artifacts\windows-student-policy'))
}
$script:WindowsProfileEvidencePath = if ($env:OPENPATH_WINDOWS_PROFILE_EVIDENCE_PATH) {
    [System.IO.Path]::GetFullPath($env:OPENPATH_WINDOWS_PROFILE_EVIDENCE_PATH)
}
else {
    Join-Path $script:ArtifactsRoot 'windows-user-profile-evidence.json'
}

$script:ApiPort = if ($env:OPENPATH_STUDENT_API_PORT) { [int]$env:OPENPATH_STUDENT_API_PORT } else { 3201 }
$script:FixturePort = if ($env:OPENPATH_STUDENT_FIXTURE_PORT) { [int]$env:OPENPATH_STUDENT_FIXTURE_PORT } else { 18082 }
$script:MachineName = if ($env:OPENPATH_STUDENT_MACHINE_NAME) { [string]$env:OPENPATH_STUDENT_MACHINE_NAME } else { 'windows-student-e2e' }

$script:ApiProcess = $null
$script:FixtureProcess = $null
$script:LabDnsGuardJob = $null
$script:DatabaseMode = $null
$script:PostgresServiceName = $null
$script:PostgresBinDir = $null
$script:PostgresDataDir = $null
$script:PostgresLogPath = $null
$script:PostgresPort = 5432
$script:FirefoxBinaryPath = $null
$script:FirefoxUnsignedAddonSupportState = $null
$script:PrimaryFailure = $null
$script:RunSucceeded = $false
$script:Timings = @()
$script:ProfilelessInstallTargetSid = $null
$script:ProfilelessInstallTargetUserName = $null
$script:ProfilelessInstallTargetUserCreated = $false
# Phase 8d D3: install start (the CodeIntegrity/Defender event query starts one
# minute before it).
$script:InstallStartedAtUtc = $null

function Resolve-WindowsStudentSseGroup {
    param(
        [ValidateSet('full', 'request-lifecycle', 'path-blocking', 'exemptions')][string]$ScenarioGroup = 'full'
    )

    return $ScenarioGroup
}

function Write-Step {
    param(
        [Parameter(Mandatory = $true)][string]$Message
    )

    Write-Host ""
    Write-Host $Message -ForegroundColor Cyan
}

function Protect-OpenPathDiagnosticText {
    # redacts the per-machine whitelist token, token query parameters and
    # machineToken JSON values from diagnostic text before it is persisted.
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrEmpty($Text)) { return $Text }
    $redacted = $Text -replace '/w/[^/\s?#]+/whitelist\.txt', '/w/[redacted]/whitelist.txt'
    $redacted = $redacted -replace '(?i)(token=)[^&\s"'']+', '$1[redacted]'
    $redacted = $redacted -replace '(?i)("machineToken"\s*:\s*")[^"]+', '$1[redacted]'
    # Phase 8c T3: the reconciled scenario also carries the per-run test-API
    # session tokens; they are redacted with the same finally step.
    $redacted = $redacted -replace '(?i)("accessToken"\s*:\s*")[^"]+', '$1[redacted]'
    return $redacted
}

function Protect-OpenPathStudentScenarioArtifact {
    # R3: the reconciled scenario file carries the per-machine token (the
    # machineToken value and the /w/<token>/ whitelist URL) and the whole
    # artifact directory is uploaded. Redact it in place only after every suite
    # has run, so the raw token never leaves the runner.
    param([string]$ArtifactsRoot = $script:ArtifactsRoot)

    $scenarioPath = Join-Path $ArtifactsRoot 'student-scenario.json'
    if (-not (Test-Path -LiteralPath $scenarioPath -PathType Leaf)) { return }
    $raw = Get-Content -LiteralPath $scenarioPath -Raw
    $redacted = Protect-OpenPathDiagnosticText -Text $raw
    if ($redacted -ne $raw) {
        [System.IO.File]::WriteAllText($scenarioPath, $redacted, [System.Text.UTF8Encoding]::new($false))
    }
}

function Get-OpenPathNativeHostLogNoHostCount {
    # Phase 8d D3: counts the availability ERROR across the complete product log
    # and its numbered rotations (openpath.log.N), never just the 200-line
    # diagnostics tail (the Phase 8c count only saw ~1 minute of the run).
    param([string]$LogPath)

    if ([string]::IsNullOrWhiteSpace($LogPath)) { return 0 }
    $count = 0
    foreach ($candidate in @($LogPath) + @(1..10 | ForEach-Object { "$LogPath.$_" })) {
        if (-not (Test-Path -LiteralPath $candidate -PathType Leaf)) { continue }
        try {
            $count += @(Select-String -LiteralPath $candidate -Pattern 'Restricted student users have no native host' -SimpleMatch -ErrorAction SilentlyContinue).Count
        }
        catch { }
    }
    return $count
}

function Get-OpenPathNativeHostManifestDestination {
    # Phase 8d D3: exe | cmd | missing | unreadable | empty | other:<leaf> for
    # the registered Firefox messaging manifest.
    param([string]$ManifestPath)

    if (-not $ManifestPath -or -not (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) { return 'missing' }
    $target = ''
    try {
        $target = [string](Get-Content -LiteralPath $ManifestPath -Raw -ErrorAction Stop | ConvertFrom-Json).path
    }
    catch {
        return 'unreadable'
    }
    if (-not $target) { return 'empty' }
    $leaf = Split-Path -Leaf $target
    if ($leaf -ieq 'OpenPath-NativeHost.exe') { return 'exe' }
    if ($leaf -ieq 'OpenPath-NativeHost.cmd') { return 'cmd' }
    return "other:$leaf"
}

function Get-OpenPathHarnessFileSha256 {
    # Lowercase SHA256 hex without Get-FileHash (the child 5.1 sessions may not
    # resolve it; see the Phase 8c finding).
    param([string]$Path)

    $stream = $null
    $algorithm = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        $algorithm = [System.Security.Cryptography.SHA256]::Create()
        $digest = $algorithm.ComputeHash($stream)
        return ([System.BitConverter]::ToString($digest).Replace('-', '')).ToLowerInvariant()
    }
    finally {
        if ($algorithm) { $algorithm.Dispose() }
        if ($stream) { $stream.Dispose() }
    }
}

function Get-OpenPathNativeHostHealthFileFallback {
    # Phase 8d D3: reads the same files Get-OpenPathFirefoxNativeHostCompiledHealth
    # reads when the child probe cannot run.
    param(
        [string]$NativeRoot,
        [string]$OpenPathRoot,
        [string]$ManifestPath
    )

    $health = [ordered]@{
        BoundaryActive   = $false
        RegisteredPath   = ''
        UsesCompiledHost = $false
        CompiledHealthy  = $false
        ReasonCode       = ''
    }
    if ($ManifestPath -and (Test-Path -LiteralPath $ManifestPath -PathType Leaf)) {
        try { $health.RegisteredPath = [string](Get-Content -LiteralPath $ManifestPath -Raw | ConvertFrom-Json).path } catch { }
    }
    $leaf = if ($health.RegisteredPath) { Split-Path -Leaf $health.RegisteredPath } else { '' }
    $health.UsesCompiledHost = [bool]($leaf -ieq 'OpenPath-NativeHost.exe')
    $status = ''
    try {
        $buildJsonPath = Join-Path $NativeRoot 'OpenPath-NativeHost.build.json'
        if (Test-Path -LiteralPath $buildJsonPath -PathType Leaf) {
            $status = [string](Get-Content -LiteralPath $buildJsonPath -Raw | ConvertFrom-Json).status
        }
    }
    catch { }
    $executablePath = Join-Path $NativeRoot 'OpenPath-NativeHost.exe'
    $buildManifestPath = Join-Path $NativeRoot 'OpenPath-NativeHost.manifest.json'
    if ((Test-Path -LiteralPath $executablePath -PathType Leaf) -and (Test-Path -LiteralPath $buildManifestPath -PathType Leaf)) {
        try {
            $buildManifest = Get-Content -LiteralPath $buildManifestPath -Raw | ConvertFrom-Json
            $healthy = ([string]$buildManifest.healthStatus -eq 'healthy')
            if ($healthy) {
                $healthy = ([string]$buildManifest.executableSha256 -eq (Get-OpenPathHarnessFileSha256 -Path $executablePath))
            }
            $health.CompiledHealthy = $healthy
        }
        catch { $health.CompiledHealthy = $false }
    }
    $health.ReasonCode = if (-not ($health.UsesCompiledHost -and $health.CompiledHealthy)) {
        if ($status -in @('CompilationFailed', 'SourceMissing', 'Failed')) { 'native_host_compile_failed' }
        elseif ($status -eq 'HealthCheckFailed') { 'native_host_health_ping_failed' }
        else { 'native_host_compiled_unavailable' }
    }
    else { '' }
    return $health
}

function Get-OpenPathNativeHostE2eSummaryState {
    # Phase 8d D3: assembles the final host state from the complete product log,
    # the Firefox messaging manifest, build.json (incl. lastPings), the
    # fallback-state file and the product's own health (child, with a file
    # fallback). Read-only and best-effort; a missing file is reported as
    # missing.
    param(
        [string]$BuildJsonPath = 'C:\OpenPath\browser-extension\firefox\native\OpenPath-NativeHost.build.json',
        [string]$LogPath = 'C:\OpenPath\data\logs\openpath.log',
        [string]$ManifestPath = 'C:\OpenPath\browser-extension\firefox\native\whitelist_native_host.json',
        [string]$NativeRoot = 'C:\OpenPath\browser-extension\firefox\native',
        [string]$OpenPathRoot = 'C:\OpenPath',
        [string]$FallbackStatePath = '',
        [string]$ConfigPath = 'C:\OpenPath\data\config.json',
        [scriptblock]$HealthProbe = $null
    )

    if (-not $FallbackStatePath) { $FallbackStatePath = Join-Path $NativeRoot 'fallback-state.json' }
    $state = [ordered]@{
        Status            = 'missing'
        Error             = ''
        Attempts          = ''
        PingAttempts      = ''
        LastPingsCount    = 0
        LastPingError     = ''
        ManifestTarget    = 'missing'
        UsesCompiledHost  = $false
        CompiledHealthy   = $false
        ReasonCode        = ''
        BoundaryActive    = $false
        FallbackState     = 'missing'
        NoHostLines       = 0
    }

    try {
        if (Test-Path -LiteralPath $BuildJsonPath -PathType Leaf) {
            $build = Get-Content -LiteralPath $BuildJsonPath -Raw -ErrorAction Stop | ConvertFrom-Json
            $state.Status = [string]$build.status
            $state.Error = [string]$build.error
            $state.Attempts = [string]$build.attempts
            $state.PingAttempts = [string]$build.pingAttempts
            $pings = @($build.lastPings)
            $state.LastPingsCount = @($pings | Where-Object { $null -ne $_ }).Count
            if ($state.LastPingsCount -gt 0 -and $pings[0].PSObject.Properties['error']) {
                $state.LastPingError = [string]$pings[0].error
            }
        }
    }
    catch {
        $state.Status = "unreadable: $($_.Exception.Message)"
    }
    $state.Error = ($state.Error -replace '\s+', ' ').Trim()

    $state.ManifestTarget = Get-OpenPathNativeHostManifestDestination -ManifestPath $ManifestPath
    $state.NoHostLines = Get-OpenPathNativeHostLogNoHostCount -LogPath $LogPath

    $health = $null
    if ($HealthProbe) {
        try { $health = & $HealthProbe } catch { $health = $null }
    }
    if (-not $health) {
        $health = Get-OpenPathNativeHostHealthFileFallback -NativeRoot $NativeRoot -OpenPathRoot $OpenPathRoot -ManifestPath $ManifestPath
    }
    $state.UsesCompiledHost = [bool]$health.UsesCompiledHost
    $state.CompiledHealthy = [bool]$health.CompiledHealthy
    $state.ReasonCode = [string]$health.ReasonCode
    $state.BoundaryActive = [bool]$health.BoundaryActive
    if (-not $state.BoundaryActive -and $ConfigPath -and (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        try {
            $config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
            if ($config.PSObject.Properties['enableNonAdminAppControl']) {
                $state.BoundaryActive = [bool]$config.enableNonAdminAppControl
            }
        }
        catch { }
    }

    if (Test-Path -LiteralPath $FallbackStatePath -PathType Leaf) {
        try {
            $fallback = Get-Content -LiteralPath $FallbackStatePath -Raw | ConvertFrom-Json
            $state.FallbackState = [string]$fallback.reason
            if (-not $state.FallbackState) { $state.FallbackState = 'present' }
        }
        catch { $state.FallbackState = 'unreadable' }
    }
    return [pscustomobject]$state
}

function Get-OpenPathNativeHostHealthChildProbe {
    # Phase 8d D3: runs Get-OpenPathFirefoxNativeHostCompiledHealth in a child
    # powershell.exe with the machine+user PSModulePath (the production
    # environment) so the summary reports the product's own health. Returns
    # $null when the child cannot run; the caller falls back to reading the
    # same files.
    param(
        [string]$NativeRoot = 'C:\OpenPath\browser-extension\firefox\native',
        [string]$OpenPathRoot = 'C:\OpenPath',
        [string]$ManifestPath = 'C:\OpenPath\browser-extension\firefox\native\whitelist_native_host.json',
        [string]$ConfigPath = 'C:\OpenPath\data\config.json',
        [string]$ProductModulePath = 'C:\OpenPath\lib\Browser.FirefoxNativeHost.psm1'
    )

    try {
        if (-not (Test-Path -LiteralPath $ProductModulePath -PathType Leaf)) { return $null }
        $powerShellExe = Get-Command -Name 'powershell.exe' -ErrorAction SilentlyContinue
        if (-not $powerShellExe) { return $null }
        $machineModulePath = (@(
                [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine')
                [Environment]::GetEnvironmentVariable('PSModulePath', 'User')
            ) | Where-Object { $_ }) -join ';'
        $childScript = @(
            "`$ErrorActionPreference = 'Stop'"
            "if ('$machineModulePath') { `$env:PSModulePath = '$machineModulePath' }"
            "Import-Module '$ProductModulePath' -Force -ErrorAction Stop"
            "`$config = `$null"
            "try { `$config = Get-Content -LiteralPath '$ConfigPath' -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }"
            "`$health = Get-OpenPathFirefoxNativeHostCompiledHealth -Config `$config -NativeRoot '$NativeRoot' -OpenPathRoot '$OpenPathRoot' -ManifestPath '$ManifestPath'"
            "`$health | ConvertTo-Json -Depth 6 -Compress"
        ) -join "`n"
        $childScriptPath = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-host-health-$([guid]::NewGuid().ToString('N')).ps1")
        [IO.File]::WriteAllText($childScriptPath, $childScript, [Text.UTF8Encoding]::new($false))
        try {
            $output = @(& $powerShellExe.Source -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $childScriptPath 2>&1)
        }
        finally {
            Remove-Item -LiteralPath $childScriptPath -Force -ErrorAction SilentlyContinue
        }
        $jsonLine = @($output | ForEach-Object { [string]$_ } | Where-Object { $_.Trim().StartsWith('{') }) | Select-Object -Last 1
        if (-not $jsonLine) { return $null }
        $parsed = $jsonLine | ConvertFrom-Json
        if ($null -eq $parsed.PSObject.Properties['UsesCompiledHost']) { return $null }
        return [ordered]@{
            BoundaryActive   = [bool]$parsed.BoundaryActive
            RegisteredPath   = [string]$parsed.RegisteredPath
            UsesCompiledHost = [bool]$parsed.UsesCompiledHost
            CompiledHealthy  = [bool]$parsed.CompiledHealthy
            ReasonCode       = [string]$parsed.ReasonCode
        }
    }
    catch {
        return $null
    }
}

function Write-OpenPathNativeHostE2eSummary {
    # Phase 8d D3: one visible line with the final compiled-host state computed
    # from the complete product log (with rotations), the Firefox messaging
    # manifest destination, the product health (child probe with a file
    # fallback), build.json (incl. lastPings) and fallback-state.json. When the
    # classroom boundary is active and the student ends without the compiled
    # host it also emits a visible ::warning (evidence, not a gate: every read
    # is best-effort and a missing file is reported as missing).
    param(
        [string]$BuildJsonPath = 'C:\OpenPath\browser-extension\firefox\native\OpenPath-NativeHost.build.json',
        [string]$LogPath = 'C:\OpenPath\data\logs\openpath.log',
        [string]$ManifestPath = 'C:\OpenPath\browser-extension\firefox\native\whitelist_native_host.json',
        [string]$NativeRoot = 'C:\OpenPath\browser-extension\firefox\native',
        [string]$OpenPathRoot = 'C:\OpenPath',
        [string]$FallbackStatePath = '',
        [string]$ConfigPath = 'C:\OpenPath\data\config.json',
        [scriptblock]$HealthProbe = $null,
        [string]$SummaryPath = $env:GITHUB_STEP_SUMMARY
    )

    if (-not $HealthProbe) { $HealthProbe = { Get-OpenPathNativeHostHealthChildProbe -NativeRoot $NativeRoot -OpenPathRoot $OpenPathRoot -ManifestPath $ManifestPath -ConfigPath $ConfigPath } }
    $state = Get-OpenPathNativeHostE2eSummaryState -BuildJsonPath $BuildJsonPath -LogPath $LogPath -ManifestPath $ManifestPath -NativeRoot $NativeRoot -OpenPathRoot $OpenPathRoot -FallbackStatePath $FallbackStatePath -ConfigPath $ConfigPath -HealthProbe $HealthProbe

    $line = "Native host (final E2E state): status=$($state.Status) error='$($state.Error)' attempts=$($state.Attempts) pingAttempts=$($state.PingAttempts) lastPings=$($state.LastPingsCount) lastPingError='$($state.LastPingError)' manifest=$($state.ManifestTarget) usesCompiledHost=$($state.UsesCompiledHost) compiledHealthy=$($state.CompiledHealthy) reasonCode='$($state.ReasonCode)' fallbackState='$($state.FallbackState)' | 'Restricted student users have no native host' lines: $($state.NoHostLines)"
    Write-Host $line -ForegroundColor Cyan
    if ($state.BoundaryActive -and -not ($state.UsesCompiledHost -and $state.CompiledHealthy)) {
        Write-Host "::warning title=Student has no compiled native host::$line"
    }
    if ($SummaryPath) {
        try { Add-Content -Path $SummaryPath -Value "- $line" } catch { }
    }
    return $line
}

function Save-OpenPathNativeHostFirstRunProbe {
    # Persists the probe result next to the native host artifacts (redacted).
    param([object]$Probe)

    $probe.endedAt = [DateTime]::UtcNow.ToString('o')
    try {
        $probeDir = Join-Path $script:ArtifactsRoot 'native-host'
        New-Item -ItemType Directory -Path $probeDir -Force | Out-Null
        $probePath = Join-Path $probeDir 'first-run-probe.json'
        $probeJson = $Probe | ConvertTo-Json -Depth 10
        [IO.File]::WriteAllText($probePath, (Protect-OpenPathDiagnosticText -Text $probeJson), [Text.UTF8Encoding]::new($false))
    }
    catch { }
    return $Probe
}

function Invoke-OpenPathNativeHostFirstRunProbe {
    # Phase 8d D3: best-effort first-execution probe (harness only, never a
    # gate, bounded by 180 s + 30 s). Stages a fresh copy of the installed Rust
    # prebuilt executable (or the staged prebuilt when install did not swap it
    # yet) with a unique name, pings it with 180 s and then 30 s, records the
    # time to pong and the Phase 8d D2 ping fields, kills the process and
    # removes the copy. It never touches build.json or the product manifests.
    param(
        [string]$NativeRoot = 'C:\OpenPath\browser-extension\firefox\native',
        [string]$OpenPathRoot = 'C:\OpenPath',
        [scriptblock]$ProcessInvoker = $null
    )

    $probe = [ordered]@{
        schemaVersion      = 1
        startedAt          = [DateTime]::UtcNow.ToString('o')
        status             = 'skipped'
        skipReason         = ''
        sourcePath         = ''
        staged             = $false
        compiled           = $false
        executable         = ''
        pingFirst          = $null
        pingSecond         = $null
        timeToPongFirstMs  = -1
        timeToPongSecondMs = -1
        error              = ''
        endedAt            = ''
    }
    $probeExecutable = ''
    try {
        . (Join-Path $script:RepoRoot 'windows\lib\internal\NativeHost.Build.ps1')
        $installedExecutable = Join-Path $NativeRoot 'OpenPath-NativeHost.exe'
        $prebuiltExecutable = Join-Path $OpenPathRoot 'native-host\prebuilt\OpenPath-NativeHost.exe'
        $sourceExecutable = if (Test-Path -LiteralPath $installedExecutable -PathType Leaf) {
            $installedExecutable
        }
        elseif (Test-Path -LiteralPath $prebuiltExecutable -PathType Leaf) {
            $prebuiltExecutable
        }
        else {
            ''
        }
        $probe.sourcePath = $sourceExecutable
        if (-not $sourceExecutable) {
            $probe.skipReason = 'installed-executable-missing'
            return (Save-OpenPathNativeHostFirstRunProbe -Probe $probe)
        }
        if (-not (Test-Path -LiteralPath $NativeRoot)) { New-Item -ItemType Directory -Path $NativeRoot -Force | Out-Null }
        $probeExecutable = Join-Path $NativeRoot ("OpenPath-NativeHost.probe-$([guid]::NewGuid().ToString('N')).exe")
        Copy-Item -LiteralPath $sourceExecutable -Destination $probeExecutable -Force -ErrorAction Stop
        $probe.staged = $true
        $probe.executable = $probeExecutable
        $first = if ($ProcessInvoker) { & $ProcessInvoker $probeExecutable 180 } else { Test-OpenPathNativeHostExecutable -ExecutablePath $probeExecutable -TimeoutSeconds 180 }
        $probe.pingFirst = $first
        if ($first.Healthy) { $probe.timeToPongFirstMs = [int]$first.ElapsedMs }
        $second = if ($ProcessInvoker) { & $ProcessInvoker $probeExecutable 30 } else { Test-OpenPathNativeHostExecutable -ExecutablePath $probeExecutable -TimeoutSeconds 30 }
        $probe.pingSecond = $second
        if ($second.Healthy) { $probe.timeToPongSecondMs = [int]$second.ElapsedMs }
        $probe.status = if ($first.Healthy -or $second.Healthy) { 'healthy' } else { 'unhealthy' }
    }
    catch {
        $probe.status = 'error'
        $probe.error = [string]$_
    }
    finally {
        if ($probeExecutable) {
            try { Remove-Item -LiteralPath $probeExecutable -Force -ErrorAction SilentlyContinue } catch { }
            try {
                Get-ChildItem -LiteralPath $NativeRoot -Filter 'OpenPath-NativeHost.probe-*' -File -ErrorAction SilentlyContinue |
                    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }
            }
            catch { }
        }
    }
    return (Save-OpenPathNativeHostFirstRunProbe -Probe $probe)
}

function Write-DiagnosticNote {
    param(
        [Parameter(Mandatory = $true)][string]$Message
    )

    $diagnosticTracePath = Join-Path $script:ArtifactsRoot 'windows-student-policy-trace.log'
    $timestamp = (Get-Date).ToString('o')
    Add-Content -Path $diagnosticTracePath -Value "$timestamp $(Protect-OpenPathDiagnosticText -Text $Message)"
}

function Write-TimingEvidence {
    if (-not (Test-Path $script:ArtifactsRoot)) {
        New-Item -ItemType Directory -Path $script:ArtifactsRoot -Force | Out-Null
    }

    $timingsPath = Join-Path $script:ArtifactsRoot 'windows-student-policy-timings.json'
    ConvertTo-Json -InputObject @($script:Timings) -Depth 4 | Set-Content -Path $timingsPath -Encoding UTF8
}

function Invoke-TimedStep {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock
    )

    $startedAt = Get-Date
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    $status = 'success'
    $errorMessage = $null

    Write-Host "::group::$Name"
    try {
        & $ScriptBlock
    }
    catch {
        $status = 'failure'
        $errorMessage = $_.Exception.Message
        throw
    }
    finally {
        $timer.Stop()
        $endedAt = Get-Date
        $script:Timings += [pscustomobject]@{
            name            = $Name
            status          = $status
            startedAt       = $startedAt.ToString('o')
            endedAt         = $endedAt.ToString('o')
            durationMs      = [math]::Round($timer.Elapsed.TotalMilliseconds, 0)
            durationSeconds = [math]::Round($timer.Elapsed.TotalSeconds, 3)
            error           = $errorMessage
        }
        Write-TimingEvidence
        Write-Host "::notice title=Windows Student Policy Timing::$Name $status in $([math]::Round($timer.Elapsed.TotalSeconds, 3))s"
        Write-Host '::endgroup::'
    }
}

function Publish-GitHubTimingSummary {
    if (-not $env:GITHUB_STEP_SUMMARY -or $script:Timings.Count -eq 0) {
        return
    }

    $lines = @(
        ''
        '## Windows Student Policy Timing'
        ''
        '| Phase | Status | Seconds |'
        '| --- | --- | ---: |'
    )

    foreach ($timing in $script:Timings) {
        $lines += "| $($timing.name) | $($timing.status) | $($timing.durationSeconds) |"
    }

    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value ($lines -join [Environment]::NewLine)
}

function Get-OpenPathUninstallArgs {
    $uninstallPath = Join-Path $script:RepoRoot 'windows\Uninstall-OpenPath.ps1'
    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $uninstallPath)
    if ($env:RUNNER_ENVIRONMENT -eq 'self-hosted') {
        $arguments += '-KeepAcrylic'
    }

    return $arguments
}

function Publish-GitHubStepSummary {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('failure', 'success')][string]$Mode
    )

    try {
        if ($env:GITHUB_STEP_SUMMARY) {
            $nodeCommand = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
            if (-not $nodeCommand) {
                Write-DiagnosticNote 'Skipping diagnostic GITHUB_STEP_SUMMARY publish because node.exe was not found on PATH.'
            }
            else {
                $summary = & $nodeCommand --import tsx tests/e2e/student-flow/windows-student-summary.ts `
                    --artifacts-dir $script:ArtifactsRoot `
                    --mode $Mode

                if ($LASTEXITCODE -ne 0) {
                    Write-DiagnosticNote "Failed to build GitHub step summary (exit $LASTEXITCODE)."
                }
                else {
                    Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $summary
                }
            }
        }

        Publish-GitHubTimingSummary
    }
    catch {
        Write-DiagnosticNote "Skipping GITHUB_STEP_SUMMARY publish: $_"
    }
}

function Publish-GitHubFailureAnnotations {
    try {
        $nodeCommand = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
        if (-not $nodeCommand) {
            Write-DiagnosticNote 'Skipping GitHub failure annotations because node.exe was not found on PATH.'
            return
        }

        $annotations = & $nodeCommand --import tsx -e "import { buildWindowsStudentAnnotations } from './tests/e2e/student-flow/windows-student-summary.ts'; const annotations = buildWindowsStudentAnnotations({ artifactsDir: process.argv[1], mode: 'failure' }); process.stdout.write(annotations.join('\n'));" $script:ArtifactsRoot
        if ($LASTEXITCODE -ne 0) {
            Write-DiagnosticNote "Failed to build GitHub failure annotations (exit $LASTEXITCODE)."
            return
        }

        if ($annotations) {
            $annotations | Out-Host
        }
    }
    catch {
        Write-DiagnosticNote "Skipping GitHub failure annotations: $_"
    }
}

function Get-FreeTcpPort {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    try {
        $listener.Start()
        return $listener.LocalEndpoint.Port
    }
    finally {
        $listener.Stop()
    }
}

function Clear-TcpListenerPort {
    param(
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$Context
    )

    # The API (3201) and fixture (18082) servers bind fixed ports. On a persistent
    # self-hosted runner a prior run that was terminated abnormally (GitHub step
    # timeout, runner interruption, or a dropped detached execution) can leave a
    # node.exe still holding the port. reset-self-hosted-windows-runner.ps1 does not
    # reap it (its node.exe command-line filters do not match api/src/server.ts or
    # fixture-server.ts), and Stop-BackgroundJobs only runs on a graceful exit, so the
    # next run's server fails to bind and exits before becoming ready. Free the port
    # deterministically before binding instead of racing a leftover listener.
    for ($attempt = 1; $attempt -le 10; $attempt += 1) {
        $owners = @(
            Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
                ForEach-Object { $_.OwningProcess } |
                Where-Object { $_ -and $_ -ne $PID } |
                Sort-Object -Unique
        )

        if ($owners.Count -eq 0) {
            return
        }

        foreach ($owningPid in $owners) {
            $ownerName = try { (Get-Process -Id $owningPid -ErrorAction Stop).ProcessName } catch { 'unknown' }
            Write-DiagnosticNote "Clearing stale listener on port $Port for ${Context}: stopping pid=$owningPid name=$ownerName"
            Stop-Process -Id $owningPid -Force -ErrorAction SilentlyContinue
        }

        Start-Sleep -Milliseconds 500
    }

    $remaining = @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue)
    if ($remaining.Count -gt 0) {
        throw "Port $Port for $Context is still held by another listener after cleanup (owners: $(($remaining | ForEach-Object { $_.OwningProcess }) -join ', '))."
    }
}

function Assert-LastExitCode {
    param(
        [Parameter(Mandatory = $true)][string]$Context
    )

    if ($LASTEXITCODE -ne 0) {
        throw "$Context failed with exit code $LASTEXITCODE"
    }
}

function Write-Utf8NoBomLfFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Lines
    )

    $parent = Split-Path $Path -Parent
    if ($parent -and -not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }

    $content = ($Lines -join "`n") + "`n"
    [System.IO.File]::WriteAllText($Path, $content, [System.Text.UTF8Encoding]::new($false))
}

function Quote-Argument {
    param(
        [Parameter(Mandatory = $true)][string]$Value
    )

    '"' + $Value.Replace('"', '""') + '"'
}

function Get-FirefoxCandidateRoots {
    @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:LOCALAPPDATA
    ) | Where-Object { $_ }
}

function Get-FirefoxBinaryPath {
    param(
        [switch]$AllowRelease
    )

    if ($script:FirefoxBinaryPath) {
        return $script:FirefoxBinaryPath
    }

    if ($env:OPENPATH_FIREFOX_BINARY) {
        $overridePath = [System.IO.Path]::GetFullPath($env:OPENPATH_FIREFOX_BINARY)
        if ((Test-Path $overridePath -PathType Leaf) -and ([System.IO.Path]::GetFileName($overridePath) -ieq 'firefox.exe')) {
            $script:FirefoxBinaryPath = $overridePath
            return $overridePath
        }

        throw "OPENPATH_FIREFOX_BINARY must point to firefox.exe: $overridePath"
    }

    $candidateRoots = Get-FirefoxCandidateRoots

    $candidateRelativePaths = @(
        'Firefox Nightly\firefox.exe',
        'Firefox Developer Edition\firefox.exe',
        'Programs\Firefox Nightly\firefox.exe',
        'Programs\Firefox Developer Edition\firefox.exe'
    )

    if ($AllowRelease) {
        $candidateRelativePaths += @(
            'Mozilla Firefox\firefox.exe',
            'Programs\Mozilla Firefox\firefox.exe'
        )
    }

    foreach ($root in $candidateRoots) {
        foreach ($relativePath in $candidateRelativePaths) {
            $candidate = Join-Path $root $relativePath
            if (Test-Path $candidate) {
                if (-not $AllowRelease) {
                    $script:FirefoxBinaryPath = $candidate
                }
                return $candidate
            }
        }
    }

    return $null
}

function Backup-FirefoxConfigFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )

    if (Test-Path $Path) {
        return [pscustomobject]@{
            Path = $Path
            Existed = $true
            Content = [System.IO.File]::ReadAllBytes($Path)
        }
    }

    return [pscustomobject]@{
        Path = $Path
        Existed = $false
        Content = $null
    }
}

function Restore-FirefoxConfigFile {
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Snapshot
    )

    if ($Snapshot.Existed) {
        $parent = Split-Path $Snapshot.Path -Parent
        if ($parent -and -not (Test-Path $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }

        [System.IO.File]::WriteAllBytes($Snapshot.Path, $Snapshot.Content)
        return
    }

    if (Test-Path $Snapshot.Path) {
        Remove-Item $Snapshot.Path -Force
    }
}

function Invoke-ProcessWithTimeout {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$ArgumentList,
        [Parameter(Mandatory = $true)][int]$TimeoutMs,
        [Parameter(Mandatory = $true)][string]$Context,
        [Parameter(Mandatory = $true)][string]$OutputPath,
        [string]$WorkingDirectory = $script:RepoRoot
    )

    $errorPath = "$OutputPath.err"

    $process = Start-Process -FilePath $FilePath `
        -ArgumentList $ArgumentList `
        -WorkingDirectory $WorkingDirectory `
        -NoNewWindow `
        -RedirectStandardOutput $OutputPath `
        -RedirectStandardError $errorPath `
        -PassThru

    if (-not $process.WaitForExit($TimeoutMs)) {
        try {
            $process.Kill($true)
        }
        catch {
            Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        }

        $stdout = if (Test-Path $OutputPath) { Get-Content $OutputPath -Raw } else { '' }
        $stderr = if (Test-Path $errorPath) { Get-Content $errorPath -Raw } else { '' }
        throw "$Context timed out after $TimeoutMs ms. STDOUT:`n$stdout`nSTDERR:`n$stderr"
    }
    $process.Refresh()

    if (Test-Path $OutputPath) {
        Get-Content $OutputPath -Raw | Out-Host
    }

    if (Test-Path $errorPath) {
        $stderrContent = Get-Content $errorPath -Raw
        if ($stderrContent) {
            $stderrContent | Out-Host
        }
    }

    $exitCode = $process.ExitCode
    if ($null -eq $exitCode) {
        $exitCode = 0
    }
    if ($exitCode -ne 0) {
        throw "$Context failed with exit code $exitCode"
    }
}

function Invoke-WebProbe {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [hashtable]$Headers = @{},
        [int]$TimeoutSec = 3
    )

    Invoke-WebRequest -Uri $Url -Headers $Headers -UseBasicParsing -TimeoutSec $TimeoutSec | Out-Null
}

function Wait-ForHttp {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [hashtable]$Headers = @{},
        [int]$Attempts = 40,
        [object]$Process = $null,
        [string]$ProcessName = 'background process',
        [string]$LogPath = ''
    )

    for ($attempt = 1; $attempt -le $Attempts; $attempt += 1) {
        if ($null -ne $Process) {
            if ($Process.HasExited) {
                $logOutput = if ($LogPath -and (Test-Path $LogPath)) { Get-Content $LogPath -Raw } else { '' }
                throw "$ProcessName exited before becoming ready. ExitCode=$($Process.ExitCode). Log:`n$logOutput"
            }
        }

        try {
            Invoke-WebProbe -Url $Url -Headers $Headers -TimeoutSec 3
            return
        }
        catch {
            Start-Sleep -Seconds 1
        }
    }

    throw "Timed out waiting for HTTP endpoint: $Url"
}

function Ensure-ArtifactsDirectory {
    if (-not (Test-Path $script:ArtifactsRoot)) {
        New-Item -ItemType Directory -Path $script:ArtifactsRoot -Force | Out-Null
    }
}

function Prepare-WindowsUserProfile {
    $helperPath = Join-Path $script:RepoRoot 'tests\e2e\ci\prepare-windows-user-profile.ps1'
    if (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) {
        throw "Windows profile preparation helper was not found: $helperPath"
    }

    $env:OPENPATH_WINDOWS_PROFILE_EVIDENCE_PATH = $script:WindowsProfileEvidencePath
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $helperPath `
        -EvidencePath $script:WindowsProfileEvidencePath `
        -TargetSid $script:ProfilelessInstallTargetSid
    if ($LASTEXITCODE -ne 0) {
        throw "Windows profile preparation failed with exit code $LASTEXITCODE"
    }

    if (-not (Test-Path -LiteralPath $script:WindowsProfileEvidencePath -PathType Leaf)) {
        throw "Windows profile preparation did not write evidence: $script:WindowsProfileEvidencePath"
    }

    $evidence = Get-Content -LiteralPath $script:WindowsProfileEvidencePath -Raw | ConvertFrom-Json
    foreach ($propertyName in @('SID', 'UserName', 'LocalPath', 'createdByHarness')) {
        if (-not $evidence.PSObject.Properties[$propertyName]) {
            throw "Windows profile preparation evidence is missing '$propertyName'"
        }
    }
    foreach ($propertyName in @('SID', 'UserName', 'LocalPath')) {
        if ([string]::IsNullOrWhiteSpace([string]$evidence.$propertyName)) {
            throw "Windows profile preparation evidence has an empty '$propertyName'"
        }
    }
    if ([string]$evidence.SID -ne $script:ProfilelessInstallTargetSid) {
        throw "Windows profile preparation selected $($evidence.SID), expected $($script:ProfilelessInstallTargetSid)"
    }

    Write-DiagnosticNote "Windows profile prepared for $($evidence.UserName) ($($evidence.SID)) at $($evidence.LocalPath); createdByHarness=$($evidence.createdByHarness)"
    if ($env:GITHUB_ENV) {
        Add-Content -LiteralPath $env:GITHUB_ENV -Value "OPENPATH_WINDOWS_PROFILE_EVIDENCE_PATH=$script:WindowsProfileEvidencePath"
    }
}

function Assert-WindowsProfilelessInstallPrecondition {
    $userName = "opprof$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    $plainPassword = "$([guid]::NewGuid().ToString('N'))aA1!"
    $securePassword = ConvertTo-SecureString $plainPassword -AsPlainText -Force
    $createdUser = New-LocalUser -Name $userName -Password $securePassword -PasswordNeverExpires `
        -UserMayNotChangePassword -Description 'OpenPath profileless install CI student' -ErrorAction Stop
    $script:ProfilelessInstallTargetUserName = $userName
    $script:ProfilelessInstallTargetSid = [string]$createdUser.SID.Value
    $script:ProfilelessInstallTargetUserCreated = $true

    $adminGroup = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
    $adminSids = @(Get-LocalGroupMember -Group $adminGroup.Name -ErrorAction Stop | ForEach-Object { [string]$_.SID.Value })
    $resolvedUser = Get-LocalUser -SID $script:ProfilelessInstallTargetSid -ErrorAction Stop
    if (-not $resolvedUser.Enabled) {
        throw 'Precondition violated: profileless student account is disabled'
    }
    if ($script:ProfilelessInstallTargetSid -in $adminSids) {
        throw 'Precondition violated: profileless student account is an administrator'
    }
    if (@(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop |
            Where-Object { [string]$_.SID -eq $script:ProfilelessInstallTargetSid }).Count -ne 0) {
        throw 'Precondition violated: student profile already exists'
    }
    Write-DiagnosticNote "Created enabled standard profileless install target $userName ($($script:ProfilelessInstallTargetSid))"
}

function Remove-WindowsProfilelessInstallTarget {
    if (-not $script:ProfilelessInstallTargetUserCreated) { return }

    $profiles = @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop |
        Where-Object { [string]$_.SID -eq $script:ProfilelessInstallTargetSid })
    foreach ($profile in $profiles) {
        if ([bool]$profile.Loaded) {
            throw "Cannot remove loaded CI profile for $($script:ProfilelessInstallTargetSid)"
        }
        $profile | Remove-CimInstance -ErrorAction Stop
    }
    Remove-LocalUser -Name $script:ProfilelessInstallTargetUserName -ErrorAction Stop
    $script:ProfilelessInstallTargetUserCreated = $false
}

function Assert-WindowsProfilelessAppControlCommitted {
    $configPath = 'C:\OpenPath\data\config.json'
    $config = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    if ([string]$config.appControlCommitState -ne 'committed') {
        throw "Direct PowerShell install did not commit AppControl: $($config.appControlCommitState)"
    }
    # Evaluate health under Windows PowerShell: the product's scheduled tasks run
    # under PowerShell.exe, and under pwsh the AppX cmdlets load via implicit
    # remoting, which deserializes package objects and breaks the AppLocker
    # identity binding used by the strict runtime baseline.
    $healthRunnerPath = Join-Path $script:ArtifactsRoot 'windows-appcontrol-health-runner.ps1'
    $healthJsonPath = Join-Path $script:ArtifactsRoot 'windows-appcontrol-health.json'
    $healthRunner = @"
`$ErrorActionPreference = 'Stop'
Import-Module 'C:\OpenPath\lib\AppControl.psm1' -Force -Global
`$config = Get-Content '$configPath' -Raw | ConvertFrom-Json
`$health = AppControl\Get-OpenPathNonAdminAppControlHealth -Mode ([string]`$config.nonAdminAppControlMode) -ApprovedBrowsers @(`$config.approvedStudentBrowsers) -Profile ([string]`$config.appControlProfile) -ApplicationCatalog `$config.approvedApplicationCatalog -TargetSid '$($script:ProfilelessInstallTargetSid)'
`$health | ConvertTo-Json -Depth 12 | Set-Content -LiteralPath '$healthJsonPath' -Encoding UTF8
"@
    Set-Content -LiteralPath $healthRunnerPath -Value $healthRunner -Encoding UTF8
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $healthRunnerPath | Out-Host
    if ($LASTEXITCODE -ne 0) {
        throw "AppControl health evaluation failed under Windows PowerShell (exit $LASTEXITCODE)"
    }
    if (-not (Test-Path -LiteralPath $healthJsonPath)) {
        throw 'AppControl health evaluation produced no JSON evidence'
    }
    $health = Get-Content -LiteralPath $healthJsonPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    $acceptanceFailures = @()
    if (-not $health.Healthy) { $acceptanceFailures += 'health-unhealthy' }
    if (-not $health.IdentityResolved) { $acceptanceFailures += 'identity-unresolved' }
    if ([string]$health.TargetSid -ne $script:ProfilelessInstallTargetSid) { $acceptanceFailures += 'target-sid-mismatch' }
    if ($health.ProfileAvailable) { $acceptanceFailures += 'profile-unexpectedly-available' }
    if ([string]$health.ValidationMode -ne 'profileless') { $acceptanceFailures += 'validation-mode-not-profileless' }
    if (@($health.Observed.RuntimeDecisions).Count -eq 0) { $acceptanceFailures += 'runtime-decisions-empty' }
    $evidence = [ordered]@{
        sourceCommitSha = if ($env:GITHUB_SHA) { $env:GITHUB_SHA } else { [string](& git -C $script:RepoRoot rev-parse HEAD) }
        installerSha256 = (Get-FileHash -LiteralPath (Join-Path $script:RepoRoot 'windows\Install-OpenPath.ps1') -Algorithm SHA256).Hash
        windowsVersion = [Environment]::OSVersion.VersionString
        powerShellArchitecture = "$(8 * [IntPtr]::Size)-bit"
        appControlProfile = [string]$config.appControlProfile
        restrictedUserSid = $script:ProfilelessInstallTargetSid
        evaluatedTargetSid = [string]$health.TargetSid
        profileExistedBeforeInstall = $false
        localPolicyValid = [bool]$health.LocalPolicyValid
        effectivePolicyValid = [bool]$health.EffectivePolicyValid
        runtimeDecisions = @($health.Observed.RuntimeDecisions)
        appIdentityServiceRunning = [bool]$health.AppIdentityServiceRunning
        appControlCommitState = [string]$config.appControlCommitState
        validationMode = [string]$health.ValidationMode
        identityResolved = [bool]$health.IdentityResolved
        profileAvailable = [bool]$health.ProfileAvailable
        reasonCodes = @($health.ReasonCodes)
        acceptanceFailures = @($acceptanceFailures)
    }
    $evidence | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $script:ArtifactsRoot 'windows-profileless-powershell-install-evidence.json') -Encoding UTF8
    if ($acceptanceFailures.Count -ne 0) {
        throw "Direct PowerShell profileless AppControl acceptance failed: $($acceptanceFailures -join ', '); reasons=$(@($health.ReasonCodes) -join ', ')"
    }
}

function Ensure-SeleniumDependencies {
    Write-Step 'Ensuring Selenium package dependencies...'
    Push-Location (Join-Path $script:RepoRoot 'tests\selenium')
    try {
        # The persistent self-hosted runner keeps tests/selenium/node_modules between
        # runs (checkout clean:false plus the git clean excludes), so reinstate it only
        # when the lockfile or the Node.js runtime changed. A fresh hosted checkout has
        # no marker and still runs npm ci.
        $lockfilePath = Join-Path (Get-Location).Path 'package-lock.json'
        $markerPath = Join-Path (Get-Location).Path 'node_modules\.openpath-lock-hash'
        $installKey = ''
        if (Test-Path -LiteralPath $lockfilePath -PathType Leaf) {
            $lockfileHash = (Get-FileHash -LiteralPath $lockfilePath -Algorithm SHA256).Hash.ToLowerInvariant()
            $installKey = '{0} {1}' -f (node -v), $lockfileHash
        }

        $reuseInstalled = (
            [bool]$installKey -and
            (Test-Path -LiteralPath $markerPath -PathType Leaf) -and
            ([string](Get-Content -LiteralPath $markerPath -Raw -ErrorAction SilentlyContinue) -eq $installKey)
        )
        if ($reuseInstalled) {
            Write-Step 'Selenium dependencies match tests/selenium/package-lock.json and the Node.js runtime; skipping npm ci'
        }
        else {
            npm ci --prefer-offline --no-audit --fund=false | Out-Host
            Assert-LastExitCode 'npm ci (tests/selenium)'
            if ($installKey) {
                [System.IO.File]::WriteAllText($markerPath, $installKey)
            }
        }
    }
    finally {
        Pop-Location
    }
}

function Build-RequiredWorkspaces {
    Write-Step 'Building shared, domain-db and Firefox extension workspaces...'
    Push-Location $script:RepoRoot
    try {
        npm run build --workspace=@openpath/shared | Out-Host
        Assert-LastExitCode 'npm run build --workspace=@openpath/shared'
        npm run build --workspace=@openpath/domain-db | Out-Host
        Assert-LastExitCode 'npm run build --workspace=@openpath/domain-db'
        npm run build:cached --workspace=@openpath/firefox-extension | Out-Host
        Assert-LastExitCode 'npm run build:cached --workspace=@openpath/firefox-extension'
    }
    finally {
        Pop-Location
    }
}

function Start-TestPostgresDocker {
    Write-Step 'Starting PostgreSQL via Docker Compose...'
    docker compose -f "$script:RepoRoot\docker-compose.test.yml" up -d | Out-Host
    Assert-LastExitCode 'docker compose up -d'

    for ($attempt = 1; $attempt -le 30; $attempt += 1) {
        try {
            docker exec openpath-test-db pg_isready -U openpath -d openpath_test | Out-Null
            if ($LASTEXITCODE -eq 0) {
                $script:DatabaseMode = 'docker'
                return
            }
        }
        catch {
            Start-Sleep -Seconds 1
        }
    }

    throw 'Docker-based PostgreSQL did not become ready in time.'
}

function Get-PostgresBinDir {
    $command = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($command) {
        return Split-Path -Parent $command.Source
    }

    $candidate = Get-ChildItem 'C:\Program Files\PostgreSQL\*\bin\psql.exe' -ErrorAction SilentlyContinue |
        Sort-Object FullName |
        Select-Object -Last 1
    if ($candidate) {
        return Split-Path -Parent $candidate.FullName
    }

    return $null
}

function Invoke-PostgresSql {
    param(
        [Parameter(Mandatory = $true)][string]$Sql
    )

    if (-not $script:PostgresBinDir) {
        throw 'PostgreSQL bin directory is not configured.'
    }

    $psql = Join-Path $script:PostgresBinDir 'psql.exe'
    $outputPath = Join-Path $script:ArtifactsRoot 'psql-last.log'
    $sqlPath = Join-Path $script:ArtifactsRoot 'psql-last.sql'

    [System.IO.File]::WriteAllText($sqlPath, "$Sql`n", [System.Text.UTF8Encoding]::new($false))

    Invoke-ProcessWithTimeout -FilePath $psql `
        -ArgumentList @('-w', '-h', '127.0.0.1', '-p', [string]$script:PostgresPort, '-U', 'postgres', '-d', 'postgres', '-v', 'ON_ERROR_STOP=1', '-f', $sqlPath) `
        -TimeoutMs 30000 `
        -Context 'psql' `
        -OutputPath $outputPath
}

function Start-TestPostgresProcess {
    Write-Step 'Starting PostgreSQL via local process...'

    if (-not (Get-Command choco.exe -ErrorAction SilentlyContinue)) {
        throw 'Chocolatey is required to install PostgreSQL on the Windows runner.'
    }

    $script:PostgresBinDir = Get-PostgresBinDir
    if (-not $script:PostgresBinDir) {
        choco install postgresql16 --params '"/Password:openpath_test"' --no-progress -y | Out-Host
        Assert-LastExitCode 'choco install postgresql16'
        $script:PostgresBinDir = Get-PostgresBinDir
    }

    if (-not $script:PostgresBinDir) {
        throw 'Could not locate PostgreSQL binaries after installation.'
    }

    $tempRoot = if ($env:RUNNER_TEMP) {
        $env:RUNNER_TEMP
    }
    else {
        [System.IO.Path]::GetTempPath()
    }

    $script:PostgresDataDir = Join-Path $tempRoot ("openpath-postgres-" + [System.Guid]::NewGuid().ToString('N'))
    $script:PostgresLogPath = Join-Path $script:ArtifactsRoot 'postgres.log'

    $initdb = Join-Path $script:PostgresBinDir 'initdb.exe'
    $pgCtl = Join-Path $script:PostgresBinDir 'pg_ctl.exe'
    $pgIsReady = Join-Path $script:PostgresBinDir 'pg_isready.exe'

    Invoke-ProcessWithTimeout -FilePath $initdb `
        -ArgumentList @('-D', $script:PostgresDataDir, '-U', 'postgres', '-A', 'trust', '-E', 'UTF8') `
        -TimeoutMs 120000 `
        -Context 'initdb' `
        -OutputPath (Join-Path $script:ArtifactsRoot 'postgres-initdb.log')

    Invoke-ProcessWithTimeout -FilePath $pgCtl `
        -ArgumentList @(
            'start',
            '-D',
            (Quote-Argument -Value $script:PostgresDataDir),
            '-l',
            (Quote-Argument -Value $script:PostgresLogPath),
            '-o',
            (Quote-Argument -Value "-p $($script:PostgresPort)"),
            '-w'
        ) `
        -TimeoutMs 120000 `
        -Context 'pg_ctl start' `
        -OutputPath (Join-Path $script:ArtifactsRoot 'postgres-start.log')

    Write-Step 'Verifying PostgreSQL readiness and bootstrap SQL...'
    for ($attempt = 1; $attempt -le 30; $attempt += 1) {
        try {
            & $pgIsReady -h 127.0.0.1 -p $script:PostgresPort -U postgres -d postgres | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Write-Host "PostgreSQL ready on attempt $attempt" -ForegroundColor DarkGray
                Invoke-PostgresSql -Sql "DO `$`$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'openpath') THEN CREATE ROLE openpath LOGIN PASSWORD 'openpath_test'; ELSE ALTER ROLE openpath WITH LOGIN PASSWORD 'openpath_test'; END IF; END `$`$;"
                Invoke-PostgresSql -Sql "DROP DATABASE IF EXISTS openpath_test WITH (FORCE);"
                Invoke-PostgresSql -Sql "CREATE DATABASE openpath_test OWNER openpath;"
                $script:DatabaseMode = 'local'
                return
            }
        }
        catch {
            Write-Host "PostgreSQL not ready yet (attempt $attempt): $_" -ForegroundColor DarkGray
            Start-Sleep -Seconds 1
        }
    }

    throw 'Local PostgreSQL process did not become ready in time.'
}

function Ensure-TestPostgres {
    try {
        if (Get-Command docker.exe -ErrorAction SilentlyContinue) {
            docker info | Out-Null
            if ($LASTEXITCODE -eq 0) {
                Start-TestPostgresDocker
                return
            }
        }
    }
    catch {
        Write-Host 'WARN: Docker PostgreSQL bootstrap unavailable; falling back to local PostgreSQL.' -ForegroundColor Yellow
    }

    Start-TestPostgresProcess
}

function Initialize-TestDatabase {
    Write-Step 'Running API E2E database setup...'
    Push-Location $script:RepoRoot
    try {
        $env:DB_HOST = '127.0.0.1'
        $env:DB_PORT = '5433'
        $env:DB_NAME = 'openpath_test'
        $env:DB_USER = 'openpath'
        $env:DB_PASSWORD = 'openpath_test'

        if ($script:DatabaseMode -eq 'local') {
            $env:DB_PORT = [string]$script:PostgresPort
        }

        npm run db:setup:e2e --workspace=@openpath/api | Out-Host
        Assert-LastExitCode 'npm run db:setup:e2e --workspace=@openpath/api'
    }
    finally {
        Pop-Location
    }
}

function Start-ApiServer {
    Write-Step "Starting API on port $($script:ApiPort)..."
    Clear-TcpListenerPort -Port $script:ApiPort -Context 'API server'
    $apiLog = Join-Path $script:ArtifactsRoot 'api.log'
    $apiErrLog = Join-Path $script:ArtifactsRoot 'api.err.log'
    $dataDir = Join-Path $script:ArtifactsRoot 'api-data'
    New-Item -ItemType Directory -Path $dataDir -Force | Out-Null

    $nodeCommand = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
    if (-not $nodeCommand) {
        throw 'node.exe was not found on PATH.'
    }

    $originalEnv = @{}
    foreach ($name in 'NODE_ENV','JWT_SECRET','SHARED_SECRET','DB_HOST','DB_PORT','DB_NAME','DB_USER','DB_PASSWORD','PORT','PUBLIC_URL','DATA_DIR','OPENPATH_FORCE_SERVER_START','OPENPATH_FIREFOX_RELEASE_ROOT') {
        $originalEnv[$name] = (Get-Item "Env:$name" -ErrorAction SilentlyContinue).Value
    }

    try {
        $env:NODE_ENV = 'test'
        $env:JWT_SECRET = 'openpath-student-policy-secret'
        $env:SHARED_SECRET = 'openpath-student-policy-shared'
        $env:DB_HOST = '127.0.0.1'
        $env:DB_PORT = if ($script:DatabaseMode -eq 'local') { [string]$script:PostgresPort } else { '5433' }
        $env:DB_NAME = 'openpath_test'
        $env:DB_USER = 'openpath'
        $env:DB_PASSWORD = 'openpath_test'
        $env:PORT = [string]$script:ApiPort
        $env:PUBLIC_URL = "http://127.0.0.1:$($script:ApiPort)"
        $env:DATA_DIR = $dataDir
        $env:OPENPATH_FORCE_SERVER_START = 'true'
        # The API serves the signed Firefox release XPI to the managed browser
        # boundary; point it at the staged copy because the Selenium XPI
        # packaging removes firefox-extension/build before Firefox fetches it.
        $env:OPENPATH_FIREFOX_RELEASE_ROOT = Join-Path $script:RepoRoot 'windows\browser-extension\firefox-release'

        $script:ApiProcess = Start-Process -FilePath $nodeCommand `
            -ArgumentList @('--import', 'tsx', 'api/src/server.ts') `
            -WorkingDirectory $script:RepoRoot `
            -RedirectStandardOutput $apiLog `
            -RedirectStandardError $apiErrLog `
            -PassThru
    }
    finally {
        foreach ($name in $originalEnv.Keys) {
            if ($null -eq $originalEnv[$name]) {
                Remove-Item "Env:$name" -ErrorAction SilentlyContinue
            }
            else {
                Set-Item "Env:$name" -Value $originalEnv[$name]
            }
        }
    }

    Wait-ForHttp -Url "http://127.0.0.1:$($script:ApiPort)/trpc/healthcheck.ready" -Process $script:ApiProcess -ProcessName 'API server process' -LogPath $apiLog
}

function Start-FixtureServer {
    Write-Step "Starting fixture server on port $($script:FixturePort)..."
    Clear-TcpListenerPort -Port $script:FixturePort -Context 'fixture server'
    $fixtureLog = Join-Path $script:ArtifactsRoot 'fixture-server.log'
    $fixtureErrLog = Join-Path $script:ArtifactsRoot 'fixture-server.err.log'
    $nodeCommand = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
    if (-not $nodeCommand) {
        throw 'node.exe was not found on PATH.'
    }

    $script:FixtureProcess = Start-Process -FilePath $nodeCommand `
        -ArgumentList @('--import', 'tsx', 'tests/e2e/student-flow/fixture-server.ts', '--host', '0.0.0.0', '--port', [string]$script:FixturePort) `
        -WorkingDirectory $script:RepoRoot `
        -RedirectStandardOutput $fixtureLog `
        -RedirectStandardError $fixtureErrLog `
        -PassThru

    $studentHostSuffix = if ([string]::IsNullOrWhiteSpace($env:OPENPATH_STUDENT_HOST_SUFFIX)) {
        '127.0.0.1.sslip.io'
    }
    else {
        [string]$env:OPENPATH_STUDENT_HOST_SUFFIX
    }
    Wait-ForHttp -Url "http://127.0.0.1:$($script:FixturePort)/ok" -Headers @{ Host = "portal.${studentHostSuffix}:$($script:FixturePort)" } -Process $script:FixtureProcess -ProcessName 'fixture server process' -LogPath $fixtureLog
}

function Invoke-BackendHarnessBootstrap {
    param(
        [string]$ScenarioName = 'Windows Student Policy'
    )

    Write-Step 'Bootstrapping student-policy scenario...'
    $scenarioPath = Join-Path $script:ArtifactsRoot 'student-scenario.json'
    Push-Location $script:RepoRoot
    try {
        $scenarioJson = node --import tsx tests/e2e/student-flow/backend-harness.ts bootstrap `
            --api-url "http://127.0.0.1:$($script:ApiPort)" `
            --scenario-name $ScenarioName `
            --machine-hostname $script:MachineName
        Assert-LastExitCode 'backend harness bootstrap'

        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllText($scenarioPath, ($scenarioJson -join [Environment]::NewLine), $utf8NoBom)
    }
    finally {
        Pop-Location
    }

    return Get-Content $scenarioPath -Raw | ConvertFrom-Json
}

function New-FirefoxExtensionArchive {
    Write-Step 'Packaging Firefox extension XPI for Selenium...'
    $packagePath = Join-Path $script:ArtifactsRoot 'openpath-firefox-extension.xpi'
    if (Test-Path $packagePath) {
        Remove-Item $packagePath -Force
    }

    $bashCommand = (Get-Command bash.exe -ErrorAction SilentlyContinue).Source
    if (-not $bashCommand) {
        throw 'bash.exe is required to package the Firefox extension XPI on the Windows runner.'
    }

    $extensionDir = Join-Path $script:RepoRoot 'firefox-extension'
    $manifest = Get-Content (Join-Path $extensionDir 'manifest.json') -Raw | ConvertFrom-Json
    $expectedName = "monitor-bloqueos-red-$($manifest.version).xpi"
    $builtXpiPath = Join-Path $extensionDir $expectedName
    if (Test-Path $builtXpiPath) {
        Remove-Item $builtXpiPath -Force
    }

    & $bashCommand (Join-Path $extensionDir 'build-xpi.sh') | Out-Host
    Assert-LastExitCode 'firefox-extension/build-xpi.sh'

    if (-not (Test-Path $builtXpiPath)) {
        throw "Firefox extension packaging did not produce $builtXpiPath"
    }

    $xpiHash = (Get-FileHash -Algorithm SHA256 -Path $builtXpiPath).Hash.ToLowerInvariant()
    $hashEvidencePath = Join-Path $script:ArtifactsRoot 'firefox-xpi-sha256.txt'
    Set-Content -Path $hashEvidencePath -Value "$xpiHash  $builtXpiPath" -Encoding UTF8
    Write-DiagnosticNote "Firefox XPI hash sha256=$xpiHash path=$builtXpiPath"

    Copy-Item $builtXpiPath -Destination $packagePath -Force
    return $packagePath
}

function Enable-FirefoxUnsignedAddonSupport {
    Write-Step 'Configuring Firefox for unsigned Selenium addons...'

    $firefoxBinaryPath = Get-FirefoxBinaryPath
    if (-not $firefoxBinaryPath) {
        throw 'Firefox executable not found in the expected install locations.'
    }
    $firefoxDir = Split-Path -Parent $firefoxBinaryPath

    $defaultsPrefDir = Join-Path $firefoxDir 'defaults\pref'
    $autoconfigPath = Join-Path $defaultsPrefDir 'autoconfig.js'
    $mozillaCfgPath = Join-Path $firefoxDir 'mozilla.cfg'

    $script:FirefoxUnsignedAddonSupportState = [pscustomobject]@{
        Autoconfig = Backup-FirefoxConfigFile -Path $autoconfigPath
        MozillaCfg = Backup-FirefoxConfigFile -Path $mozillaCfgPath
    }

    Write-Utf8NoBomLfFile -Path $autoconfigPath -Lines @(
        '// OpenPath Selenium Firefox autoconfig',
        'pref("general.config.filename", "mozilla.cfg");',
        'pref("general.config.obscure_value", 0);'
    )

    Write-Utf8NoBomLfFile -Path $mozillaCfgPath -Lines @(
        '// OpenPath Selenium Firefox configuration',
        'lockPref("xpinstall.signatures.required", false);',
        'lockPref("extensions.langpacks.signatures.required", false);',
        'lockPref("extensions.blocklist.enabled", false);'
    )
}

function Restore-FirefoxUnsignedAddonSupport {
    if ($null -eq $script:FirefoxUnsignedAddonSupportState) {
        return
    }

    $restoreError = $null

    try {
        Restore-FirefoxConfigFile -Snapshot $script:FirefoxUnsignedAddonSupportState.Autoconfig
    }
    catch {
        $restoreError = $_
    }

    try {
        Restore-FirefoxConfigFile -Snapshot $script:FirefoxUnsignedAddonSupportState.MozillaCfg
    }
    catch {
        if ($null -eq $restoreError) {
            $restoreError = $_
        }
    }

    $script:FirefoxUnsignedAddonSupportState = $null

    if ($null -ne $restoreError) {
        throw $restoreError
    }
}

function Ensure-FirefoxAndGeckodriver {
    Write-Step 'Ensuring Firefox and geckodriver are available...'

    if (-not (Get-Command choco.exe -ErrorAction SilentlyContinue)) {
        throw 'Chocolatey is required to install Firefox and geckodriver on the Windows runner.'
    }

    if (-not (Get-FirefoxBinaryPath)) {
        choco install firefox-nightly --pre --no-progress -y | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-DiagnosticNote "Firefox Nightly install failed with exit $LASTEXITCODE."
        }
        elseif (-not (Get-FirefoxBinaryPath)) {
            Write-DiagnosticNote 'Firefox Nightly install completed without a usable Nightly binary.'
        }
    }

    if (-not (Get-FirefoxBinaryPath)) {
        Write-DiagnosticNote 'Trying Firefox Developer Edition because Nightly is unavailable.'
        choco install firefox-dev --pre --no-progress -y | Out-Host
        if ($LASTEXITCODE -ne 0) {
            Write-DiagnosticNote "Firefox Developer Edition install failed with exit $LASTEXITCODE."
        }
        elseif (-not (Get-FirefoxBinaryPath)) {
            Write-DiagnosticNote 'Firefox Developer Edition install completed without a usable Developer Edition binary.'
        }
    }

    if (-not (Get-FirefoxBinaryPath)) {
        $releasePath = Get-FirefoxBinaryPath -AllowRelease
        if ($releasePath) {
            throw "Only Firefox Release was found at $releasePath; the student-policy Selenium suite requires Nightly or Developer Edition so unsigned test extensions can load."
        }
    }

    if (-not (Get-FirefoxBinaryPath)) {
        throw 'Firefox Nightly or Developer Edition executable not found after Chocolatey provisioning.'
    }

    if (-not (Get-Command geckodriver.exe -ErrorAction SilentlyContinue)) {
        choco install geckodriver --no-progress -y | Out-Host
        Assert-LastExitCode 'choco install geckodriver'
    }
}

function Get-EnrollmentTicket {
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Scenario
    )

    $response = Invoke-RestMethod -Uri "http://127.0.0.1:$($script:ApiPort)/api/enroll/$($Scenario.classroom.id)/ticket" `
        -Headers @{ Authorization = "Bearer $($Scenario.auth.teacher.accessToken)" } `
        -Method Post

    return [string]$response.enrollmentToken
}

function Get-AcrylicRootCandidates {
    $roots = @()
    if (${env:ProgramFiles(x86)}) {
        $roots += Join-Path ${env:ProgramFiles(x86)} 'Acrylic DNS Proxy'
    }
    if ($env:ProgramFiles) {
        $roots += Join-Path $env:ProgramFiles 'Acrylic DNS Proxy'
    }

    return $roots | Select-Object -Unique
}

function Get-AcrylicConfigurationPath {
    foreach ($acrylicRoot in Get-AcrylicRootCandidates) {
        $candidatePath = Join-Path $acrylicRoot 'AcrylicConfiguration.ini'
        if (Test-Path $candidatePath) {
            return $candidatePath
        }
    }

    return $null
}

function Get-AcrylicHostsPath {
    foreach ($acrylicRoot in Get-AcrylicRootCandidates) {
        $candidatePath = Join-Path $acrylicRoot 'AcrylicHosts.txt'
        if (Test-Path $candidatePath) {
            return $candidatePath
        }
    }

    return $null
}

function Assert-InstalledAcrylicRuntime {
    Write-Step 'Verifying installed Windows Acrylic runtime...'

    $runtimePath = 'C:\OpenPath\lib\internal\DNS.Acrylic.Config.ps1'
    if (-not (Test-Path $runtimePath)) {
        throw "Installed Acrylic runtime missing at $runtimePath"
    }

    $runtimeContent = Get-Content $runtimePath -Raw
    $runtimeHash = (Get-FileHash -Algorithm SHA256 -Path $runtimePath).Hash
    $requiredRuntimeMarkers = @(
        'Set-AcrylicGlobalSetting',
        '"PrimaryServerPort" = "53"',
        '"PrimaryServerProtocol" = "UDP"',
        '"SecondaryServerPort" = "53"',
        '"SecondaryServerProtocol" = "UDP"',
        '"AddressCacheDisabled" = "No"',
        '[AllowedAddressesSection]'
    )
    $missingRuntimeMarkers = @($requiredRuntimeMarkers | Where-Object { -not $runtimeContent.Contains($_) })
    if ($missingRuntimeMarkers.Count -gt 0) {
        throw "Installed Acrylic runtime is stale or incomplete at $runtimePath (sha256=$runtimeHash); missing markers: $($missingRuntimeMarkers -join ', ')"
    }

    $configPath = Get-AcrylicConfigurationPath
    if (-not $configPath) {
        throw 'AcrylicConfiguration.ini was not found after Windows client install/update.'
    }

    $configContent = Get-Content $configPath -Raw
    $configHash = (Get-FileHash -Algorithm SHA256 -Path $configPath).Hash
    $requiredConfigMarkers = @(
        '[GlobalSection]',
        'PrimaryServerPort=53',
        'PrimaryServerProtocol=UDP',
        'SecondaryServerPort=53',
        'SecondaryServerProtocol=UDP',
        'LocalIPv4BindingAddress=127.0.0.1',
        'LocalIPv4BindingPort=53',
        'PrimaryServerDomainNameAffinityMask=raw.githubusercontent.com',
        'SecondaryServerDomainNameAffinityMask=raw.githubusercontent.com',
        'AddressCacheDisabled=No',
        'IP1=127.*',
        'IP2=::1',
        '[AllowedAddressesSection]'
    )
    $missingConfigMarkers = @($requiredConfigMarkers | Where-Object { -not $configContent.Contains($_) })
    if ($missingConfigMarkers.Count -gt 0) {
        throw "AcrylicConfiguration.ini is missing required Windows student-policy defaults at $configPath (sha256=$configHash); missing markers: $($missingConfigMarkers -join ', ')"
    }

    $hostsPath = Get-AcrylicHostsPath
    if (-not $hostsPath) {
        throw 'AcrylicHosts.txt was not found after Windows client install/update.'
    }

    $hostsContent = Get-Content $hostsPath -Raw
    $hostsHash = (Get-FileHash -Algorithm SHA256 -Path $hostsPath).Hash
    $requiredHostsMarkers = @(
        'FW raw.githubusercontent.com',
        'FW github.com'
    )
    # A wildcard "NX *" entry must never be present: Acrylic applies it to every
    # name, including the hosts mappings, so whitelisted domains stop resolving.
    if ($hostsContent -match '(?m)^NX \*\s*$') {
        throw "AcrylicHosts.txt contains a wildcard NX entry that disables all hosts mappings at $hostsPath (sha256=$hostsHash)"
    }
    $missingHostsMarkers = @($requiredHostsMarkers | Where-Object { -not $hostsContent.Contains($_) })
    if ($missingHostsMarkers.Count -gt 0) {
        throw "AcrylicHosts.txt is missing required Windows student-policy rules at $hostsPath (sha256=$hostsHash); missing markers: $($missingHostsMarkers -join ', ')"
    }

    Write-DiagnosticNote "Installed Acrylic runtime hash sha256=$runtimeHash path=$runtimePath"
    Write-DiagnosticNote "AcrylicConfiguration.ini hash sha256=$configHash path=$configPath"
    Write-DiagnosticNote "AcrylicHosts.txt hash sha256=$hostsHash path=$hostsPath"
}

function Assert-InstalledOpenPathAgentServiceRuntime {
    Write-Step 'Verifying installed Windows openpathd runtime...'

    $evidence = Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:OpenPathRoot -ExpectedEngine openpathd
    if ($evidence.PolicyMode -ne 'Protected') {
        throw "openpathd does not serve the classroom policy after install/enroll/update: policyMode=$($evidence.PolicyMode)"
    }

    $binaryPath = [System.IO.Path]::Combine($script:OpenPathRoot, 'bin', 'openpathd.exe')
    $binaryHash = (Get-FileHash -Algorithm SHA256 -Path $binaryPath).Hash
    Write-DiagnosticNote "openpathd hash sha256=$binaryHash path=$binaryPath pid=$($evidence.State.pid) upstreams=$($evidence.Upstreams -join ',')"
}

function Assert-WindowsDnsPolicyReady {
    Write-Step 'Verifying Windows DNS policy readiness...'

    # A listener on port 53 does not say which engine answers, or from what.
    $null = Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:OpenPathRoot -ExpectedEngine $script:DnsEngine

    $dnsErrors = @()
    foreach ($probeHost in @(
            'raw.githubusercontent.com',
            'github.com'
        )) {
        try {
            $result = Resolve-DnsName -Name $probeHost -Server 127.0.0.1 -DnsOnly -ErrorAction Stop
            if (-not $result) {
                $dnsErrors += "$probeHost returned no records"
            }
        }
        catch {
            $dnsErrors += "$probeHost failed: $($_.Exception.Message)"
        }
    }

    $blockedProbeHost = 'blocked.127.0.0.1.sslip.io'
    $blockedFixtureIp = '127.0.0.1'
    try {
        $blockedAddresses = @(
            Resolve-DnsName -Name $blockedProbeHost -Server 127.0.0.1 -DnsOnly -ErrorAction Stop |
                Where-Object { $_.IPAddress } |
                ForEach-Object { [string]$_.IPAddress }
        )
        if ($blockedAddresses -contains $blockedFixtureIp) {
            $dnsErrors += "$blockedProbeHost resolved to $blockedFixtureIp through $($script:DnsEngine), expected default deny"
        }
        elseif ($blockedAddresses.Count -gt 0) {
            # Any address is an answer, not only the one the name asks for.
            $dnsErrors += "$blockedProbeHost resolved to $($blockedAddresses -join ',') through $($script:DnsEngine), expected default deny"
        }
    }
    catch {
        Write-DiagnosticNote "$blockedProbeHost returned DNS error through $($script:DnsEngine), treating as blocked: $($_.Exception.Message)"
    }

    if ($dnsErrors.Count -gt 0) {
        throw "DNS policy readiness of $($script:DnsEngine) failed before Selenium: $($dnsErrors -join '; ')"
    }

    Write-DiagnosticNote "Windows DNS policy readiness verified through local $($script:DnsEngine)."
}

function Wait-WindowsDnsPolicyReady {
    $maxAttempts = 12
    if ($env:OPENPATH_WINDOWS_DNS_READINESS_ATTEMPTS) {
        $parsedAttempts = 0
        if (
            [int]::TryParse($env:OPENPATH_WINDOWS_DNS_READINESS_ATTEMPTS, [ref]$parsedAttempts) -and
            $parsedAttempts -gt 0
        ) {
            $maxAttempts = $parsedAttempts
        }
    }

    $delaySeconds = 5
    if ($env:OPENPATH_WINDOWS_DNS_READINESS_DELAY_SECONDS) {
        $parsedDelay = 0
        if (
            [int]::TryParse($env:OPENPATH_WINDOWS_DNS_READINESS_DELAY_SECONDS, [ref]$parsedDelay) -and
            $parsedDelay -gt 0
        ) {
            $delaySeconds = $parsedDelay
        }
    }

    $lastError = $null
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            Write-DiagnosticNote "Windows DNS policy readiness attempt $attempt/$maxAttempts"
            Protect-LabResolverDns
            Assert-WindowsDnsPolicyReady
            return
        }
        catch {
            $lastError = $_
            Write-DiagnosticNote "Windows DNS policy readiness attempt $attempt/$maxAttempts failed: $($_.Exception.Message)"
            if ($attempt -lt $maxAttempts) {
                Start-Sleep -Seconds $delaySeconds
            }
        }
    }

    Invoke-DebugDump
    throw "Windows DNS policy readiness did not converge after $maxAttempts attempts: $($lastError.Exception.Message)"
}

function Install-AndEnrollClient {
    param(
        [Parameter(Mandatory = $true)][pscustomobject]$Scenario,
        [bool]$InstallClient = $true
    )

    if ($InstallClient) {
        Write-Step 'Installing and enrolling the Windows OpenPath client...'

        $strictCatalogPath = Join-Path $script:ArtifactsRoot 'strict-empty-application-catalog.json'
        @{ schemaVersion = 1; applications = @() } | ConvertTo-Json | Set-Content -LiteralPath $strictCatalogPath -Encoding UTF8
        # Phase 3A.3 L5: the installer writes "<path>.json" (phase, rollback) and
        # "<path>.appcontrol.json" (AppControl substep and reasonCodes) so an
        # AppControl failure is diagnosable from the uploaded artifacts.
        $installFailureStatusPath = Join-Path $script:ArtifactsRoot 'windows-student-policy-install-failure'
        # Per-step and per-phase installer durations, so a slow install can be
        # attributed from the uploaded artifacts.
        $installTimingPath = Join-Path $script:ArtifactsRoot 'windows-student-policy-install-timings.json'

        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:RepoRoot 'windows\Install-OpenPath.ps1') `
            -WhitelistUrl $Scenario.machine.whitelistUrl `
            -ApiUrl "http://127.0.0.1:$($script:ApiPort)" `
            -EnforceManagedBrowserBoundary `
            -AppControlProfile StrictApplicationAllowlist `
            -ApprovedApplicationCatalogPath $strictCatalogPath `
            -FailureStatusPath $installFailureStatusPath `
            -TimingOutputPath $installTimingPath `
            -SkipPreflight `
            -Unattended

        if ($LASTEXITCODE -ne 0) {
            $failureDetail = ''
            $failureJsonPath = "$installFailureStatusPath.json"
            if (Test-Path -LiteralPath $failureJsonPath -PathType Leaf) {
                try {
                    $failureStatus = Get-Content -LiteralPath $failureJsonPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                    $appControlSubstep = [string]$failureStatus.AppControlDiagnostic.Substep
                    $appControlReasonCodes = @($failureStatus.AppControlDiagnostic.ReasonCodes) -join '+'
                    $failureDetail = " (phase=$([string]$failureStatus.Phase) appcontrolSubstep=$appControlSubstep appcontrolReasonCodes=$appControlReasonCodes)"
                }
                catch {
                    $failureDetail = ' (failure status unreadable)'
                }
            }
            throw "Install-OpenPath.ps1 failed with exit code $LASTEXITCODE$failureDetail"
        }
        Assert-WindowsProfilelessAppControlCommitted
        Prepare-WindowsUserProfile
    }
    else {
        Write-Step 'Reconfiguring existing Windows OpenPath client...'
    }

    $enrollmentToken = Get-EnrollmentTicket -Scenario $Scenario
    Write-DiagnosticNote "Enrollment ticket acquired for classroom $($Scenario.classroom.id); installClient=$InstallClient"

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:RepoRoot 'windows\scripts\Enroll-Machine.ps1') `
        -ApiUrl "http://127.0.0.1:$($script:ApiPort)" `
        -ClassroomId $Scenario.classroom.id `
        -EnrollmentToken $enrollmentToken `
        -MachineName $script:MachineName `
        -Unattended

    if ($LASTEXITCODE -ne 0) {
        throw "Enroll-Machine.ps1 failed with exit code $LASTEXITCODE"
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\OpenPath\scripts\Update-OpenPath.ps1'
    if ($LASTEXITCODE -ne 0) {
        throw "Update-OpenPath.ps1 failed with exit code $LASTEXITCODE"
    }

    # The switch probes the whitelist through the upstream, which is the fixture.
    Protect-LabResolverDns
    $script:DnsEngine = Confirm-OpenPathE2EDnsLaneEngine -RepoRoot $script:RepoRoot -OpenPathRoot $script:OpenPathRoot
    if ($script:DnsEngine -eq 'openpathd') {
        Assert-InstalledOpenPathAgentServiceRuntime
    }
    else {
        Assert-InstalledAcrylicRuntime
    }
    Wait-WindowsDnsPolicyReady

    $scenarioPath = Join-Path $script:ArtifactsRoot 'student-scenario.json'
    if (-not (Test-Path $scenarioPath)) {
        throw "student-scenario.json missing at $scenarioPath"
    }

    $config = Get-Content 'C:\OpenPath\data\config.json' -Raw | ConvertFrom-Json
    $configWhitelistUrl = [string]$config.whitelistUrl
    if (-not $configWhitelistUrl) {
        throw 'Installed client config is missing whitelistUrl'
    }

    Write-DiagnosticNote "Installed client config whitelistUrl: $configWhitelistUrl"
    Write-DiagnosticNote "Scenario file before reconciliation: $(Get-Content $scenarioPath -Raw)"

    $nodeCommand = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
    if (-not $nodeCommand) {
        throw 'node.exe was not found on PATH.'
    }

    $reconcileLogPath = Join-Path $script:ArtifactsRoot 'reconcile-student-scenario.log'
    $reconcileErrPath = Join-Path $script:ArtifactsRoot 'reconcile-student-scenario.err.log'
    & $nodeCommand --import tsx tests/e2e/student-flow/reconcile-student-scenario.ts `
        --scenario-file $scenarioPath `
        --whitelist-url $configWhitelistUrl `
        1>> $reconcileLogPath 2>> $reconcileErrPath
    Assert-LastExitCode 'student scenario reconciliation'

    Write-DiagnosticNote "Scenario file after reconciliation: $(Get-Content $scenarioPath -Raw)"
}

function Get-OpenPathWhitelistedSslipHost {
    # Returns the first exact sslip host of the installed whitelist, or '' when the
    # classroom whitelist has none yet. The DNS engine runs in default-deny mode, so
    # a name that is not in this list is answered NXDOMAIN instead of being forwarded.
    param([string]$WhitelistPath = 'C:\OpenPath\data\whitelist.txt')

    if (-not (Test-Path -LiteralPath $WhitelistPath -PathType Leaf)) { return '' }

    $inWhitelistSection = $false
    foreach ($line in @(Get-Content -LiteralPath $WhitelistPath -ErrorAction SilentlyContinue)) {
        $candidate = ([string]$line).Trim()
        if (-not $candidate) { continue }
        if ($candidate.StartsWith('##')) {
            $inWhitelistSection = $candidate.Equals('## WHITELIST', [System.StringComparison]::OrdinalIgnoreCase)
            continue
        }
        if (-not $inWhitelistSection -or $candidate.StartsWith('#')) { continue }
        if ($candidate.StartsWith('*.') -or $candidate -match '\s') { continue }
        # Only a static sslip host proves the chain without depending on the lab
        # resolver: the product answers those from its generated hosts entry.
        if ($candidate -match '(?i)(?:^|\.)\d{1,3}(?:[.-]\d{1,3}){3}\.sslip\.io$') { return $candidate }
    }
    return ''
}

function Test-ProductSslipResolverUpstreamChain {
    # Bounded (at most ~15 s) proof that the pinned upstream chain is in place.
    # The old probe resolved probe.127.0.0.1.sslip.io through Acrylic for 60 s: the
    # name is not whitelisted, so default deny answered NXDOMAIN for the whole loop.
    # Returns diagnostic notes; entries that start with WARNING are degraded, not fatal:
    # the Selenium DNS assertions are the real acceptance for this chain.
    $notes = [System.Collections.Generic.List[string]]::new()

    $fixtureAnswered = $false
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $fixtureResult = Resolve-DnsName -Name 'probe.127.0.0.1.sslip.io' -Server '127.0.0.2' -Type A -DnsOnly -QuickTimeout -ErrorAction Stop
            if (@($fixtureResult | Where-Object { $_.IPAddress -eq '127.0.0.1' }).Count -gt 0) {
                $fixtureAnswered = $true
                break
            }
        }
        catch {
        }
        if ($attempt -lt 5) { Start-Sleep -Seconds 1 }
    }
    if ($fixtureAnswered) {
        $notes.Add('sslip resolver fixture answers probe.127.0.0.1.sslip.io on 127.0.0.2')
    }
    else {
        $notes.Add('WARNING: sslip resolver fixture did not answer probe.127.0.0.1.sslip.io on 127.0.0.2')
    }

    if ($script:DnsEngine -eq 'openpathd') {
        # The upstreams the service publishes, not those of a file.
        $evidence = Wait-OpenPathE2EDnsPolicy -OpenPathRoot $script:OpenPathRoot -ExpectedEngine openpathd
        if ([string]@($evidence.Upstreams)[0] -ne '127.0.0.2:53') {
            throw "openpathd does not use the sslip resolver fixture (127.0.0.2); upstreams: $($evidence.Upstreams -join ', ')"
        }
        $notes.Add('openpathd upstream points at the sslip resolver fixture (127.0.0.2)')
    }
    else {
        $acrylicService = Get-Service -Name 'AcrylicDNSProxySvc' -ErrorAction SilentlyContinue
        if (-not $acrylicService -or [string]$acrylicService.Status -ne 'Running') {
            $notes.Add('WARNING: AcrylicDNSProxySvc is not Running after pinning primaryDNS')
            return [string[]]@($notes)
        }

        $acrylicListeners = @(Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue |
                Where-Object { $_.LocalAddress -in @('127.0.0.1', '0.0.0.0', '::', '::1') })
        if ($acrylicListeners.Count -gt 0) {
            $notes.Add('AcrylicDNSProxySvc is listening on local port 53')
        }
        else {
            $notes.Add('WARNING: AcrylicDNSProxySvc is Running but not listening on local port 53')
        }

        $configurationPath = Get-AcrylicConfigurationPath
        $upstreamAddresses = @()
        if ($configurationPath) {
            $upstreamAddresses = @(
                Select-String -LiteralPath $configurationPath -Pattern '^\s*(?:Primary|Secondary)ServerAddress\s*=' -ErrorAction SilentlyContinue |
                    ForEach-Object { (([string]$_.Line) -split '=', 2)[1].Trim() } |
                    Where-Object { $_ }
            )
        }
        if ($configurationPath -and $upstreamAddresses.Count -gt 0 -and @($upstreamAddresses | Where-Object { $_ -ne '127.0.0.2' }).Count -eq 0) {
            $notes.Add("Acrylic upstream points at the sslip resolver fixture (127.0.0.2): $configurationPath")
        }
        else {
            $notes.Add("WARNING: Acrylic upstream is not pinned to 127.0.0.2 (config: $configurationPath; values: $($upstreamAddresses -join ', '))")
        }
    }

    $whitelistedSslipHost = Get-OpenPathWhitelistedSslipHost
    if (-not $whitelistedSslipHost) {
        # The classroom whitelist can still have no sslip host at this point: the
        # Selenium suite creates them later. Default deny answers every other name
        # with NXDOMAIN, so there is no whitelisted sslip name to probe yet.
        $notes.Add("No whitelisted sslip host in the installed whitelist yet; the Selenium DNS assertions verify the $($script:DnsEngine) chain")
        return [string[]]@($notes)
    }

    try {
        $result = Resolve-DnsName -Name $whitelistedSslipHost -Server '127.0.0.1' -Type A -DnsOnly -QuickTimeout -ErrorAction Stop
        if (@($result | Where-Object { $_.IPAddress }).Count -gt 0) {
            $notes.Add("$($script:DnsEngine) resolves the whitelisted sslip host $whitelistedSslipHost through the product policy")
        }
        else {
            $notes.Add("WARNING: $($script:DnsEngine) returned no address for the whitelisted sslip host $whitelistedSslipHost")
        }
    }
    catch {
        $notes.Add("WARNING: $($script:DnsEngine) did not resolve the whitelisted sslip host ${whitelistedSslipHost}: $($_.Exception.Message)")
    }

    return [string[]]@($notes)
}

function Set-ProductSslipResolverUpstream {
    # The installer captures the live adapter DNS as the product's PrimaryDNS,
    # but the adapter value can be reverted by DHCP/cache refreshes between the
    # verification and the install. Pin the resolver fixture in the installed
    # config, which both engines read, and apply it.
    $configPath = 'C:\OpenPath\data\config.json'
    if (-not (Test-Path -LiteralPath $configPath)) {
        throw "Installed OpenPath config not found at $configPath"
    }

    $config = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    # Acrylic routes names that miss the upstream affinity mask to the secondary
    # server, so pin both upstreams to the resolver fixture; it forwards every
    # non-sslip name to the lab resolver. The installed config may not define
    # secondaryDNS yet, so add or replace the note property explicitly.
    $config | Add-Member -NotePropertyName 'primaryDNS' -NotePropertyValue '127.0.0.2' -Force
    $config | Add-Member -NotePropertyName 'secondaryDNS' -NotePropertyValue '127.0.0.2' -Force
    [IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File 'C:\OpenPath\scripts\Update-OpenPath.ps1' | Out-Host

    # Acrylic keeps serving the negative answers cached while the install still
    # pointed at the lab resolver, so reload the service and its hosts file
    # before proving the chain. openpathd keeps no answers.
    if ($script:DnsEngine -ne 'openpathd') {
        $acrylicRoot = 'C:\Program Files (x86)\Acrylic DNS Proxy'
        Stop-Service AcrylicDNSProxySvc -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 2
        Remove-Item (Join-Path $acrylicRoot 'AcrylicCache.dat') -Force -ErrorAction SilentlyContinue
        Start-Service AcrylicDNSProxySvc -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }

    $chainNotes = @(Test-ProductSslipResolverUpstreamChain)
    foreach ($chainNote in $chainNotes) {
        Write-DiagnosticNote $chainNote
    }

    # The suite's own DNS assertions retry the restart gaps and are the real
    # acceptance for this chain; surface any degraded probe without blocking.
    return (-not @($chainNotes | Where-Object { $_ -like 'WARNING:*' }).Count)
}

function Start-SslipResolver {
    # The lab upstream resolver blocks sslip.io names, so whitelisted sslip
    # subdomains (e.g. request-domain-<id>.127.0.0.1.sslip.io) cannot resolve
    # through the product's upstream forwarding even though they resolve
    # publicly in production. Start a local resolver fixture that mirrors the
    # public sslip.io service and forwards everything else to the lab resolver.
    $resolverDir = Join-Path $script:ArtifactsRoot 'sslip-resolver'
    New-Item -ItemType Directory -Path $resolverDir -Force | Out-Null
    $resolverScript = Join-Path $script:RepoRoot 'tests\e2e\ci\openpath-sslip-resolver.mjs'
    if (-not (Test-Path -LiteralPath $resolverScript)) {
        throw "sslip resolver script not found: $resolverScript"
    }
    $nodeCommand = (Get-Command node.exe -ErrorAction SilentlyContinue).Source
    if (-not $nodeCommand) {
        throw 'node.exe was not found on PATH.'
    }

    # A fixture left behind by an interrupted run keeps 127.0.0.2:53 bound and
    # the startup probe would silently keep using the stale instance while the
    # fresh one dies with EADDRINUSE. Stop stray fixtures before starting.
    Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*openpath-sslip-resolver*' } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        }
    Start-Sleep -Milliseconds 500

    $stdout = Join-Path $resolverDir 'resolver.log'
    $stderr = Join-Path $resolverDir 'resolver.err.log'
    $resolverProcess = Start-Process -FilePath $nodeCommand `
        -ArgumentList @($resolverScript) `
        -RedirectStandardOutput $stdout `
        -RedirectStandardError $stderr `
        -WindowStyle Hidden `
        -PassThru

    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        if ($resolverProcess.HasExited) {
            $errorText = if (Test-Path -LiteralPath $stderr) { Get-Content -LiteralPath $stderr -Raw } else { '' }
            throw "sslip resolver fixture exited during startup: $errorText"
        }
        try {
            $result = Resolve-DnsName -Name 'probe.127.0.0.1.sslip.io' -Server '127.0.0.2' -Type A -DnsOnly -ErrorAction Stop
            if (@($result | Where-Object { $_.IPAddress -eq '127.0.0.1' }).Count -gt 0) {
                Write-DiagnosticNote 'sslip resolver fixture is answering on 127.0.0.2:53'
                return $true
            }
        }
        catch {
            Start-Sleep -Milliseconds 500
        }
    }

    throw 'sslip resolver fixture did not answer on 127.0.0.2:53 within 30 seconds.'
}

function Protect-LabResolverDns {
    # The product reapplies its DNS default-deny policy whenever domains are
    # applied, which blocks the resolver fixture's path to the lab resolver.
    # Carve the lab resolver back out of the default-deny ranges (see
    # tests/e2e/ci/protect-lab-dns.ps1); safe to call repeatedly.
    $carveScript = Join-Path $script:RepoRoot 'tests\e2e\ci\protect-lab-dns.ps1'
    if (-not (Test-Path -LiteralPath $carveScript)) {
        return
    }

    try {
        # Explicit Bypass: the runner's execution policy context does not always
        # permit loading helper scripts.
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $carveScript | Out-Null
    }
    catch {
        Write-DiagnosticNote "Lab DNS carve-out failed: $($_.Exception.Message)"
    }
}

function Start-LabDnsGuard {
    $carveScript = Join-Path $script:RepoRoot 'tests\e2e\ci\protect-lab-dns.ps1'
    if (-not (Test-Path -LiteralPath $carveScript)) {
        throw "lab DNS carve-out script not found: $carveScript"
    }

    $script:LabDnsGuardJob = Start-Job -Name 'openpath-lab-dns-guard' -ArgumentList $carveScript -ScriptBlock {
        param([string]$CarveScript)

        while ($true) {
            try {
                & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $CarveScript | Out-Null
            }
            catch {
                # The product may be replacing the rules right now; retry next pass.
            }
            Start-Sleep -Seconds 15
        }
    }

    Protect-LabResolverDns
    Write-DiagnosticNote 'lab DNS carve-out guard is running'
}

function Set-SslipResolverUpstreamDns {
    # Point the adapter at the resolver fixture so Get-InstallerPrimaryDNS
    # captures it during install; the fixture forwards non-sslip names to the
    # lab resolver. The adapter write is verified with retries because a silent
    # failure here makes the install fall back to the lab resolver and the
    # whitelisted sslip subdomains then fail to resolve mid-suite.
    # The adapter is found by state, not by name: Windows renames it
    # ('Ethernet 2') when the runner VM gets another network card.
    $observed = 'no active network adapter'
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        $adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue |
            Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -notlike '*Loopback*' })
        foreach ($adapter in $adapters) {
            Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses @('127.0.0.2') -ErrorAction SilentlyContinue | Out-Null
        }
        Clear-DnsClientCache -ErrorAction SilentlyContinue

        $pending = 0
        $states = foreach ($adapter in $adapters) {
            $servers = @(Get-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                ForEach-Object { @($_.ServerAddresses) })
            if ($servers -notcontains '127.0.0.2') { $pending++ }
            "$($adapter.Name)=[$($servers -join ', ')]"
        }
        if ($adapters.Count -gt 0) {
            $observed = $states -join '; '
            if ($pending -eq 0) {
                Write-DiagnosticNote "Adapter DNS points at the sslip resolver fixture (127.0.0.2): $observed"
                return $true
            }
        }
        Start-Sleep -Seconds 2
    }

    throw "Adapter DNS did not accept the sslip resolver fixture address: $observed"
}

function Reset-StudentSuiteDns {
    # Before browser assertions depend on fixture resolution the active engine
    # must serve the current policy. Acrylic needs a reload for that: the update
    # cycles regenerate AcrylicHosts.txt, and it keeps stale negative answers.
    # Quiesce the watchdog repair loop for the suite: its repair storms restart
    # the DNS service and can rewrite the whitelist mid-navigation. The SSE
    # listener must stay enabled because the request-lifecycle scenarios rely on
    # SSE-driven immediate updates to map hosts they add dynamically; the
    # DNS assertions already retry the restart gaps those updates cause.
    Stop-ScheduledTask -TaskName 'OpenPath-Watchdog' -ErrorAction SilentlyContinue
    Disable-ScheduledTask -TaskName 'OpenPath-Watchdog' -ErrorAction SilentlyContinue | Out-Null
    if ($script:DnsEngine -eq 'openpathd') {
        $null = Wait-OpenPathE2EDnsPolicy -OpenPathRoot $script:OpenPathRoot -ExpectedEngine openpathd
        Write-DiagnosticNote 'openpathd serves the policy on disk for the Selenium suite'
        return
    }
    $acrylicRoot = 'C:\Program Files (x86)\Acrylic DNS Proxy'
    try {
        Stop-Service AcrylicDNSProxySvc -Force -ErrorAction Stop
        Start-Sleep -Seconds 2
        Remove-Item (Join-Path $acrylicRoot 'AcrylicCache.dat') -Force -ErrorAction SilentlyContinue
        Start-Service AcrylicDNSProxySvc -ErrorAction Stop
        Start-Sleep -Seconds 3
        Write-DiagnosticNote 'Acrylic DNS service reloaded for the Selenium suite'
    }
    catch {
        Write-DiagnosticNote "Acrylic DNS reload skipped: $_"
    }
}

function Invoke-SeleniumStudentSuite {
    param(
        [Parameter(Mandatory = $true)][string]$ScenarioPath,
        [Parameter(Mandatory = $true)][string]$ExtensionArchivePath,
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][ValidateSet('full', 'fallback-propagation', 'dns-discovery-spike', 'dns-evidence-matrix', 'dns-evidence-matrix-v2', 'browser-dependency-observability-spike')][string]$CoverageProfile,
        [ValidateSet('full', 'request-lifecycle', 'path-blocking', 'exemptions')][string]$ScenarioGroup = 'full'
    )

    Reset-StudentSuiteDns

    Push-Location (Join-Path $script:RepoRoot 'tests\selenium')
    try {
        $originalFirefoxBinary = $env:OPENPATH_FIREFOX_BINARY
        $originalCoverageProfile = $env:OPENPATH_STUDENT_COVERAGE_PROFILE
        $originalScenarioGroup = $env:OPENPATH_STUDENT_SCENARIO_GROUP
        $originalDiagnosticsDir = $env:OPENPATH_STUDENT_DIAGNOSTICS_DIR
        $originalSkipExtensionBundle = $env:OPENPATH_SKIP_EXTENSION_BUNDLE
        # When the managed browser boundary is enforced, Firefox force-installs
        # the signed extension through policy. Adding the bundled unsigned XPI
        # on top makes the extension popup unreachable for the driver, so rely
        # on the managed extension exactly like the Linux lane does.
        $managedExtensionBoundary = $false
        try {
            $installedConfigPath = 'C:\OpenPath\data\config.json'
            if (Test-Path -LiteralPath $installedConfigPath) {
                $installedConfig = Get-Content -LiteralPath $installedConfigPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                $managedExtensionBoundary = [bool]$installedConfig.enforceManagedBrowserBoundary
            }
        }
        catch {
            $managedExtensionBoundary = $false
        }
        if ($managedExtensionBoundary) {
            $env:OPENPATH_SKIP_EXTENSION_BUNDLE = '1'
        }
        else {
            Remove-Item Env:\OPENPATH_SKIP_EXTENSION_BUNDLE -ErrorAction SilentlyContinue
        }
        $env:OPENPATH_STUDENT_SCENARIO_FILE = $ScenarioPath
        $env:OPENPATH_FIXTURE_PORT = [string]$script:FixturePort
        $env:OPENPATH_EXTENSION_PATH = $ExtensionArchivePath
        $env:OPENPATH_STUDENT_DIAGNOSTICS_DIR = $script:ArtifactsRoot
        $env:OPENPATH_WHITELIST_PATH = 'C:\OpenPath\data\whitelist.txt'
        # Phase 8c T3: the forced update runs through a wrapper that records the
        # inherited child environment (PSModulePath / Get-FileHash resolution)
        # and then uses the machine+user PSModulePath of the production
        # scheduled task, instead of inheriting the pwsh 7 module path.
        $forceUpdateWrapperPath = Join-Path $script:RepoRoot 'tests\e2e\ci\Invoke-OpenPathForcedUpdate.ps1'
        $env:OPENPATH_FORCE_UPDATE_COMMAND = "powershell -NoLogo -NoProfile -File `"$forceUpdateWrapperPath`""
        if ($script:DnsEngine -eq 'openpathd') {
            # Each whitelist change of the suite is confirmed by the service.
            $env:OPENPATH_FORCE_UPDATE_COMMAND += ' -ExpectedDnsEngine openpathd'
        }
        $env:OPENPATH_DISABLE_SSE_COMMAND = 'powershell -NoLogo -Command "Disable-ScheduledTask -TaskName ''OpenPath-SSE'' -ErrorAction SilentlyContinue; Stop-ScheduledTask -TaskName ''OpenPath-SSE'' -ErrorAction SilentlyContinue"'
        $env:OPENPATH_ENABLE_SSE_COMMAND = 'powershell -NoLogo -Command "Enable-ScheduledTask -TaskName ''OpenPath-SSE'' -ErrorAction SilentlyContinue; Start-ScheduledTask -TaskName ''OpenPath-SSE'' -ErrorAction SilentlyContinue"'
        $env:CI = 'true'
        $env:OPENPATH_STUDENT_MODE = $Mode
        $env:OPENPATH_STUDENT_COVERAGE_PROFILE = $CoverageProfile
        if ($ScenarioGroup -ne 'full') {
            $env:OPENPATH_STUDENT_SCENARIO_GROUP = $ScenarioGroup
        }
        else {
            Remove-Item Env:\OPENPATH_STUDENT_SCENARIO_GROUP -ErrorAction SilentlyContinue
        }
        $env:OPENPATH_FIREFOX_BINARY = Get-FirefoxBinaryPath
        if (-not $env:OPENPATH_FIREFOX_BINARY) {
            throw 'Firefox executable not found before Selenium startup.'
        }

        Write-DiagnosticNote "Starting Selenium student-policy suite mode=$Mode coverageProfile=$CoverageProfile scenarioGroup=$ScenarioGroup scenarioPath=$ScenarioPath extensionPath=$ExtensionArchivePath"
        Write-DiagnosticNote "Scenario payload at Selenium handoff: $(Get-Content $ScenarioPath -Raw)"

        $npmCommand = (Get-Command npm.cmd -ErrorAction SilentlyContinue).Source
        if (-not $npmCommand) {
            throw 'npm.cmd was not found on PATH.'
        }

        $logPath = Join-Path $script:ArtifactsRoot ("windows-student-policy-$Mode.log")
        $errorPath = Join-Path $script:ArtifactsRoot ("windows-student-policy-$Mode.err.log")
        $timeoutMinutes = if (($Mode -eq 'sse') -and ($CoverageProfile -eq 'full') -and ($ScenarioGroup -eq 'full')) {
            35
        }
        elseif ($Mode -eq 'sse') {
            25
        }
        else {
            15
        }
        $timeoutMs = [int]($timeoutMinutes * 60 * 1000)
        Write-DiagnosticNote "Selenium student-policy suite timeoutMinutes=$timeoutMinutes mode=$Mode coverageProfile=$CoverageProfile scenarioGroup=$ScenarioGroup"
        $process = Start-Process -FilePath $npmCommand `
            -ArgumentList @('run', 'test:student-policy:ci') `
            -WorkingDirectory (Get-Location).Path `
            -NoNewWindow `
            -RedirectStandardOutput $logPath `
            -RedirectStandardError $errorPath `
            -PassThru

        if (-not $process.WaitForExit($timeoutMs)) {
            try {
                $process.Kill($true)
            }
            catch {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }

            $tail = if (Test-Path $logPath) { Get-Content $logPath -Raw } else { '' }
            $errorTail = if (Test-Path $errorPath) { Get-Content $errorPath -Raw } else { '' }
            throw "Windows student-policy Selenium ($Mode) timed out after $timeoutMinutes minutes. STDOUT:`n$tail`nSTDERR:`n$errorTail"
        }

        if (Test-Path $logPath) {
            Get-Content $logPath -Raw | Out-Host
        }

        if (Test-Path $errorPath) {
            $stderrContent = Get-Content $errorPath -Raw
            if ($stderrContent) {
                $stderrContent | Out-Host
            }
        }

        $process.Refresh()
        $exitCode = $process.ExitCode
        if ($null -eq $exitCode) {
            $exitCode = 0
        }
        if ($exitCode -ne 0) {
            throw "npm run test:student-policy:ci ($Mode) failed with exit code $exitCode"
        }
    }
    finally {
        Remove-Item Env:\OPENPATH_STUDENT_SCENARIO_FILE -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_FIXTURE_PORT -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_EXTENSION_PATH -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_WHITELIST_PATH -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_FORCE_UPDATE_COMMAND -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_DISABLE_SSE_COMMAND -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_ENABLE_SSE_COMMAND -ErrorAction SilentlyContinue
        Remove-Item Env:\OPENPATH_STUDENT_MODE -ErrorAction SilentlyContinue
        if ($null -ne $originalSkipExtensionBundle) {
            $env:OPENPATH_SKIP_EXTENSION_BUNDLE = $originalSkipExtensionBundle
        }
        else {
            Remove-Item Env:\OPENPATH_SKIP_EXTENSION_BUNDLE -ErrorAction SilentlyContinue
        }
        if ($null -ne $originalCoverageProfile) {
            $env:OPENPATH_STUDENT_COVERAGE_PROFILE = $originalCoverageProfile
        }
        else {
            Remove-Item Env:\OPENPATH_STUDENT_COVERAGE_PROFILE -ErrorAction SilentlyContinue
        }
        if ($null -ne $originalScenarioGroup) {
            $env:OPENPATH_STUDENT_SCENARIO_GROUP = $originalScenarioGroup
        }
        else {
            Remove-Item Env:\OPENPATH_STUDENT_SCENARIO_GROUP -ErrorAction SilentlyContinue
        }
        if ($null -ne $originalFirefoxBinary) {
            $env:OPENPATH_FIREFOX_BINARY = $originalFirefoxBinary
        }
        else {
            Remove-Item Env:\OPENPATH_FIREFOX_BINARY -ErrorAction SilentlyContinue
        }
        if ($null -ne $originalDiagnosticsDir) {
            $env:OPENPATH_STUDENT_DIAGNOSTICS_DIR = $originalDiagnosticsDir
        }
        else {
            Remove-Item Env:\OPENPATH_STUDENT_DIAGNOSTICS_DIR -ErrorAction SilentlyContinue
        }
        Pop-Location
    }
}

function Write-WindowsDiagnostics {
    Write-Step 'Collecting Windows student-policy diagnostics...'

    $diagnosticPath = Join-Path $script:ArtifactsRoot 'windows-diagnostics.txt'
    $whitelistPath = 'C:\OpenPath\data\whitelist.txt'
    $logPath = 'C:\OpenPath\data\logs\openpath.log'
    # R5: the install-time privacy notice (SignPath condition 9) is recorded in
    # the product log by the privacy-notice phase; extract it so the artifact
    # shows what a silent (-Unattended / /S) install recorded for the operator.
    $privacyNoticeOutput = try {
        $privacyLines = @()
        if (Test-Path $logPath) {
            $privacyLines = @(
                Select-String -LiteralPath $logPath -Pattern 'Privacy notice:' -SimpleMatch -ErrorAction Stop |
                    Select-Object -First 20 |
                    ForEach-Object { Protect-OpenPathDiagnosticText -Text $_.Line }
            )
        }
        @(
            if ($privacyLines.Count -gt 0) { $privacyLines } else { 'MISSING' }
        )
    }
    catch { @("ERROR: $($_.Exception.Message)") }
    # openpathd's record, state and log, and both services.
    $dnsEngineArtifactDir = Join-Path $script:ArtifactsRoot 'dns-engine'
    Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $script:OpenPathRoot -OutputDirectory $dnsEngineArtifactDir
    $dnsEngineOutput = foreach ($fileName in 'dns-engine.json', 'openpathd-state.json', 'dns-engine-summary.json') {
        $candidatePath = Join-Path $dnsEngineArtifactDir $fileName
        "=== DNS Engine $fileName ==="
        if (Test-Path -LiteralPath $candidatePath) { Get-Content -LiteralPath $candidatePath -Raw } else { 'MISSING' }
    }
    $acrylicArtifactDir = Join-Path $script:ArtifactsRoot 'acrylic'
    $runtimeArtifactDir = Join-Path $script:ArtifactsRoot 'installed-runtime'
    $acrylicFiles = @(
        'AcrylicConfiguration.ini',
        'AcrylicHosts.txt',
        'AcrylicCache.dat',
        'AcrylicDebug.txt'
    )
    $acrylicRoots = Get-AcrylicRootCandidates
    $installedRuntimeFiles = @(
        'C:\OpenPath\lib\DNS.psm1',
        'C:\OpenPath\lib\Firewall.psm1',
        'C:\OpenPath\lib\internal\DNS.Acrylic.Config.ps1',
        'C:\OpenPath\lib\internal\Firewall.State.ps1',
        'C:\OpenPath\lib\internal\Firewall.Policy.ps1',
        'C:\OpenPath\lib\internal\EndpointStateReconciler.ps1',
        'C:\OpenPath\lib\internal\Update.Script.Apply.ps1',
        'C:\OpenPath\lib\Update.Runtime.psm1'
    )

    New-Item -ItemType Directory -Path $acrylicArtifactDir -Force | Out-Null
    foreach ($acrylicRoot in $acrylicRoots) {
        foreach ($fileName in $acrylicFiles) {
            $candidatePath = Join-Path $acrylicRoot $fileName
            if (Test-Path $candidatePath) {
                $destinationPath = Join-Path $acrylicArtifactDir $fileName
                Copy-Item $candidatePath -Destination $destinationPath -Force
            }
        }
    }

    New-Item -ItemType Directory -Path $runtimeArtifactDir -Force | Out-Null
    foreach ($runtimeFile in $installedRuntimeFiles) {
        if (Test-Path $runtimeFile) {
            Copy-Item $runtimeFile -Destination (Join-Path $runtimeArtifactDir (Split-Path $runtimeFile -Leaf)) -Force
        }
    }

    $runtimeEvidenceOutput = foreach ($runtimeFile in $installedRuntimeFiles) {
        "=== Installed Runtime $runtimeFile ==="
        if (Test-Path $runtimeFile) {
            Get-FileHash -Algorithm SHA256 -Path $runtimeFile | Format-List | Out-String
            if ($runtimeFile -like '*DNS.Acrylic.Config.ps1') {
                $runtimeContent = Get-Content $runtimeFile -Raw
                foreach ($marker in @('Set-AcrylicGlobalSetting', 'PrimaryServerPort', 'AllowedAddressesSection')) {
                    "$marker=$($runtimeContent.Contains($marker))"
                }
            }
        }
        else {
            'MISSING'
        }
    }

    $acrylicFileEvidenceOutput = foreach ($acrylicRoot in $acrylicRoots) {
        foreach ($fileName in $acrylicFiles) {
            $candidatePath = Join-Path $acrylicRoot $fileName
            "=== Acrylic File $candidatePath ==="
            if (Test-Path $candidatePath) {
                Get-FileHash -Algorithm SHA256 -Path $candidatePath | Format-List | Out-String
            }
            else {
                'MISSING'
            }
        }
    }

    $acrylicServiceProcessOutput = try {
        $serviceProcess = Get-CimInstance -ClassName Win32_Service -Filter "Name='AcrylicDNSProxySvc'" -ErrorAction Stop
        @(
            ($serviceProcess | Select-Object Name, State, Status, ProcessId, PathName, StartName, ExitCode | Format-List | Out-String)
            $(if ($serviceProcess.ProcessId -and $serviceProcess.ProcessId -gt 0) {
                    Get-Process -Id $serviceProcess.ProcessId -ErrorAction SilentlyContinue | Format-List Id, ProcessName, Path, StartTime, Responding | Out-String
                }
                else {
                    'Acrylic service has no active process id.'
                })
        )
    }
    catch {
        "ERROR: $($_.Exception.Message)"
    }

    $acrylicEventLogOutput = try {
        $since = (Get-Date).AddHours(-2)
        @(
            '--- Application events mentioning Acrylic ---'
            (Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = $since } -ErrorAction Stop |
                Where-Object { $_.ProviderName -like '*Acrylic*' -or $_.Message -like '*Acrylic*' } |
                Select-Object -First 30 TimeCreated, ProviderName, Id, LevelDisplayName, Message |
                Format-List | Out-String)
            '--- Service Control Manager events mentioning Acrylic ---'
            (Get-WinEvent -FilterHashtable @{ LogName = 'System'; ProviderName = 'Service Control Manager'; StartTime = $since } -ErrorAction Stop |
                Where-Object { $_.Message -like '*Acrylic*' } |
                Select-Object -First 30 TimeCreated, ProviderName, Id, LevelDisplayName, Message |
                Format-List | Out-String)
        )
    }
    catch {
        "ERROR: $($_.Exception.Message)"
    }

    # Phase 8 H1: the compiled native host state is collected so a Fallback
    # (including the 1 h compile backoff armed by a previous failure) is
    # diagnosable from the uploaded artifacts instead of only from the product
    # log line.
    $nativeHostRoot = 'C:\OpenPath\browser-extension\firefox\native'
    $nativeHostArtifactDir = Join-Path $script:ArtifactsRoot 'native-host'
    New-Item -ItemType Directory -Path $nativeHostArtifactDir -Force | Out-Null

    $nativeHostFileOutput = foreach ($fileName in @(
            'OpenPath-NativeHost.build.json',
            'OpenPath-NativeHost.manifest.json',
            'whitelist_native_host.json'
        )) {
        $candidatePath = Join-Path $nativeHostRoot $fileName
        "=== Native Host File $candidatePath ==="
        if (Test-Path -LiteralPath $candidatePath -PathType Leaf) {
            Protect-OpenPathDiagnosticText -Text (Get-Content -LiteralPath $candidatePath -Raw)
            Copy-Item -LiteralPath $candidatePath -Destination (Join-Path $nativeHostArtifactDir $fileName) -Force
        }
        else {
            'MISSING'
        }
    }

    $nativeHostExecutablePath = Join-Path $nativeHostRoot 'OpenPath-NativeHost.exe'
    $nativeHostExecutableHash = ''
    $nativeHostExecutableState = $null
    $nativeHostExecutableOutput = "=== Native Host Executable $nativeHostExecutablePath ==="
    if (Test-Path -LiteralPath $nativeHostExecutablePath -PathType Leaf) {
        $nativeHostExecutableState = Get-Item -LiteralPath $nativeHostExecutablePath
        $nativeHostExecutableHash = (Get-FileHash -LiteralPath $nativeHostExecutablePath -Algorithm SHA256).Hash.ToLowerInvariant()
        $nativeHostExecutableOutput = @(
            $nativeHostExecutableOutput
            "sha256=$nativeHostExecutableHash"
            "size=$($nativeHostExecutableState.Length) mtimeUtc=$($nativeHostExecutableState.LastWriteTimeUtc.ToString('o'))"
        ) | Out-String
        Copy-Item -LiteralPath $nativeHostExecutablePath -Destination (Join-Path $nativeHostArtifactDir 'OpenPath-NativeHost.exe') -Force
    }
    else {
        $nativeHostExecutableOutput = @($nativeHostExecutableOutput, 'MISSING') | Out-String
    }

    $nativeHostDirectoryOutput = try {
        @(
            "=== Native Host Directory $nativeHostRoot ==="
            if (Test-Path -LiteralPath $nativeHostRoot) {
                (Get-ChildItem -LiteralPath $nativeHostRoot -Force -ErrorAction Stop |
                    Select-Object Name, Length, LastWriteTimeUtc | Format-Table -AutoSize | Out-String)
            }
            else {
                'MISSING'
            }
        )
    }
    catch {
        "ERROR: $($_.Exception.Message)"
    }

    $nativeHostRegistryOutput = foreach ($hostRegistryPath in @(
            'HKLM\SOFTWARE\Mozilla\NativeMessagingHosts\whitelist_native_host',
            'HKLM\SOFTWARE\WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host'
        )) {
        "=== Native Messaging Registry $hostRegistryPath ==="
        $registryValue = (reg.exe QUERY $hostRegistryPath /ve 2>$null | Out-String).Trim()
        if ([string]::IsNullOrWhiteSpace($registryValue)) { 'MISSING' } else { $registryValue }
    }

    $nativeHostUserLogOutput = foreach ($userDirectory in @(Get-ChildItem -Path 'C:\Users' -Directory -ErrorAction SilentlyContinue)) {
        $userLogPath = Join-Path $userDirectory.FullName 'AppData\Local\OpenPath\native-host.log'
        if (-not (Test-Path -LiteralPath $userLogPath -PathType Leaf)) { continue }
        $userLogContent = $null
        try { $userLogContent = Protect-OpenPathDiagnosticText -Text (Get-Content -LiteralPath $userLogPath -Raw -ErrorAction Stop) }
        catch { continue }
        $artifactLogName = "native-host-$($userDirectory.Name).log"
        Set-Content -LiteralPath (Join-Path $nativeHostArtifactDir $artifactLogName) -Value $userLogContent -Encoding UTF8
        @(
            "=== Native Host User Log $userLogPath (redacted copy: native-host/$artifactLogName) ==="
            (($userLogContent -split "`r?`n" | Select-Object -Last 60) -join "`n")
        )
    }

    # Phase 8d D3: the E2E health pings run as SYSTEM, whose native host log
    # lives in the system profile; collecting only C:\Users\* left the section
    # empty in Phase 8c.
    $systemNativeHostLogPath = 'C:\Windows\System32\config\systemprofile\AppData\Local\OpenPath\native-host.log'
    $systemNativeHostLogOutput = @(
        "=== Native Host System Log $systemNativeHostLogPath ==="
        if (Test-Path -LiteralPath $systemNativeHostLogPath -PathType Leaf) {
            $systemLogTail = Protect-OpenPathDiagnosticText -Text ((Get-Content -LiteralPath $systemNativeHostLogPath -Tail 400 -ErrorAction SilentlyContinue) -join "`n")
            if ($systemLogTail.Length -gt 65536) { $systemLogTail = $systemLogTail.Substring($systemLogTail.Length - 65536) }
            Set-Content -LiteralPath (Join-Path $nativeHostArtifactDir 'native-host-system.log') -Value $systemLogTail -Encoding UTF8
            $systemLogTail
        }
        else { 'MISSING' }
    )

    # Phase 8d D3: the native host lines of the complete product log (with its
    # rotations), not the 200-line diagnostics tail.
    $nativeHostLogLineEntries = @(
        foreach ($logCandidate in @($logPath) + @(1..10 | ForEach-Object { "$logPath.$_" })) {
            if (-not (Test-Path -LiteralPath $logCandidate -PathType Leaf)) { continue }
            foreach ($match in @(Select-String -LiteralPath $logCandidate -Pattern 'native host|native-host' -ErrorAction SilentlyContinue)) {
                Protect-OpenPathDiagnosticText -Text $match.Line
            }
        }
    )
    $nativeHostLogLines = @($nativeHostLogLineEntries | Select-Object -Last 2000)
    Set-Content -LiteralPath (Join-Path $nativeHostArtifactDir 'openpath-native-host-lines.log') -Value ($nativeHostLogLines -join "`n") -Encoding UTF8

    # Phase 8d D3: CodeIntegrity and Defender events from one minute before the
    # install until now (at most 300 each), with TimeCreated in UTC, the id, the
    # provider and 400 characters of the message.
    $securityEventsOutput = try {
        $since = if ($script:InstallStartedAtUtc) { ([datetime]$script:InstallStartedAtUtc).ToUniversalTime().AddMinutes(-1) } else { (Get-Date).ToUniversalTime().AddHours(-2) }
        $eventLogNames = @('Microsoft-Windows-CodeIntegrity/Operational', 'Microsoft-Windows-Windows Defender/Operational')
        $projection = [ordered]@{
            collectedAtUtc = [DateTime]::UtcNow.ToString('o')
            sinceUtc       = $since.ToString('o')
            logs           = [ordered]@{}
        }
        foreach ($eventLogName in $eventLogNames) {
            $entries = @()
            try {
                $events = Get-WinEvent -FilterHashtable @{ LogName = $eventLogName; StartTime = $since } -MaxEvents 300 -ErrorAction Stop
                foreach ($event in @($events | Sort-Object TimeCreated)) {
                    $message = ''
                    try { $message = [string]$event.Message } catch { $message = '' }
                    if ($message.Length -gt 400) { $message = $message.Substring(0, 400) }
                    $entries += [ordered]@{
                        timeCreatedUtc = $event.TimeCreated.ToUniversalTime().ToString('o')
                        id             = [int]$event.Id
                        provider       = [string]$event.ProviderName
                        message        = Protect-OpenPathDiagnosticText -Text $message
                    }
                }
            }
            catch {
                $entries += [ordered]@{ error = $_.Exception.Message }
            }
            $projection.logs[$eventLogName] = @($entries)
        }
        [IO.File]::WriteAllText((Join-Path $nativeHostArtifactDir 'security-events.json'), ($projection | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
        @(
            "=== CodeIntegrity / Defender Events since $($projection.sinceUtc) ==="
            "codeIntegrity=$(@($projection.logs['Microsoft-Windows-CodeIntegrity/Operational']).Count) defender=$(@($projection.logs['Microsoft-Windows-Windows Defender/Operational']).Count)"
        )
    }
    catch {
        "ERROR: $($_.Exception.Message)"
    }

    $firstRunProbePath = Join-Path $nativeHostArtifactDir 'first-run-probe.json'
    $firstRunProbeOutput = @(
        '=== Native Host First-Run Probe ==='
        if (Test-Path -LiteralPath $firstRunProbePath -PathType Leaf) { Get-Content -LiteralPath $firstRunProbePath -Raw } else { 'MISSING' }
    )

    $nativeHostBuildJsonPath = Join-Path $nativeHostRoot 'OpenPath-NativeHost.build.json'
    $nativeHostManifestJsonPath = Join-Path $nativeHostRoot 'OpenPath-NativeHost.manifest.json'
    $nativeHostMessagingManifestPath = Join-Path $nativeHostRoot 'whitelist_native_host.json'
    $nativeHostStateJson = [ordered]@{
        schemaVersion    = 1
        collectedAtUtc   = [DateTime]::UtcNow.ToString('o')
        nativeRoot       = $nativeHostRoot
        buildDiagnostics = $(if (Test-Path -LiteralPath $nativeHostBuildJsonPath -PathType Leaf) { Get-Content -LiteralPath $nativeHostBuildJsonPath -Raw | ConvertFrom-Json -ErrorAction SilentlyContinue } else { $null })
        buildManifest    = $(if (Test-Path -LiteralPath $nativeHostManifestJsonPath -PathType Leaf) { Get-Content -LiteralPath $nativeHostManifestJsonPath -Raw | ConvertFrom-Json -ErrorAction SilentlyContinue } else { $null })
        executable       = $(if ($nativeHostExecutableState) {
                [ordered]@{
                    path     = $nativeHostExecutablePath
                    sha256   = $nativeHostExecutableHash
                    size     = [long]$nativeHostExecutableState.Length
                    mtimeUtc = $nativeHostExecutableState.LastWriteTimeUtc.ToString('o')
                }
            }
            else { $null })
        messagingManifest = [ordered]@{
            path       = $nativeHostMessagingManifestPath
            targetPath = $(try { [string](Get-Content -LiteralPath $nativeHostMessagingManifestPath -Raw | ConvertFrom-Json).path } catch { '' })
        }
    }
    $nativeHostStateJson | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $nativeHostArtifactDir 'native-host-state.json') -Encoding UTF8

    $dnsProbeOutput = foreach ($probeHost in @(
            'google.com',
            'portal.127.0.0.1.sslip.io',
            'api.site.127.0.0.1.sslip.io',
            'blocked.127.0.0.1.sslip.io'
        )) {
        "=== Resolve-DnsName $probeHost via 127.0.0.1 ==="
        try {
            Resolve-DnsName -Name $probeHost -Server 127.0.0.1 -DnsOnly -ErrorAction Stop | Out-String
        }
        catch {
            "ERROR: $($_.Exception.Message)"
        }
    }

    @(
        '=== Scheduled Tasks ==='
        (Get-ScheduledTask -TaskName 'OpenPath-*' -ErrorAction SilentlyContinue | Format-List | Out-String)
        '=== DNS Engine ==='
        "laneEngine=$($script:DnsEngine)"
        ($dnsEngineOutput | Out-String)
        '=== Acrylic Service ==='
        (Get-Service -Name 'AcrylicDNSProxySvc' -ErrorAction SilentlyContinue | Format-List | Out-String)
        '=== DNS Port 53 Listeners ==='
        (Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue | Format-Table -AutoSize | Out-String)
        (Get-NetTCPConnection -LocalPort 53 -ErrorAction SilentlyContinue | Format-Table -AutoSize | Out-String)
        '=== OpenPath Firewall DNS Rules ==='
        (Get-NetFirewallRule -DisplayName 'OpenPath-DNS-*' -ErrorAction SilentlyContinue | Format-Table DisplayName, Enabled, Direction, Action -AutoSize | Out-String)
        '=== OpenPath Config ==='
        $(if (Test-Path 'C:\OpenPath\data\config.json') { Protect-OpenPathDiagnosticText -Text (Get-Content 'C:\OpenPath\data\config.json' -Raw) } else { 'Config file missing' })
        '=== Student Scenario ==='
        $(if (Test-Path (Join-Path $script:ArtifactsRoot 'student-scenario.json')) { Protect-OpenPathDiagnosticText -Text (Get-Content (Join-Path $script:ArtifactsRoot 'student-scenario.json') -Raw) } else { 'Student scenario missing' })
        '=== Installed Runtime Evidence ==='
        ($runtimeEvidenceOutput | Out-String)
        '=== Acrylic File Evidence ==='
        ($acrylicFileEvidenceOutput | Out-String)
        '=== Acrylic Service Process Evidence ==='
        ($acrylicServiceProcessOutput | Out-String)
        '=== Acrylic Event Log Evidence ==='
        ($acrylicEventLogOutput | Out-String)
        '=== Native Host State ==='
        ($nativeHostFileOutput | Out-String)
        '=== Native Host Executable Evidence ==='
        ($nativeHostExecutableOutput | Out-String)
        '=== Native Host Directory ==='
        ($nativeHostDirectoryOutput | Out-String)
        '=== Native Messaging Registry ==='
        ($nativeHostRegistryOutput | Out-String)
        '=== Native Host User Logs ==='
        ($nativeHostUserLogOutput | Out-String)
        '=== Native Host System Log ==='
        ($systemNativeHostLogOutput | Out-String)
        '=== Native Host Log Lines (openpath.log complete) ==='
        ($nativeHostLogLines | Out-String)
        '=== CodeIntegrity / Defender Events ==='
        ($securityEventsOutput | Out-String)
        '=== Native Host First-Run Probe ==='
        ($firstRunProbeOutput | Out-String)
        '=== DNS Probes ==='
        ($dnsProbeOutput | Out-String)
        '=== Whitelist ==='
        $(if (Test-Path $whitelistPath) { Protect-OpenPathDiagnosticText -Text (Get-Content $whitelistPath -Raw) } else { 'Whitelist file missing' })
        '=== OpenPath Log Tail ==='
        $(if (Test-Path $logPath) { Protect-OpenPathDiagnosticText -Text (Get-Content $logPath -Tail 200 | Out-String) } else { 'OpenPath log missing' })
        '=== Installer Privacy Notice (product log) ==='
        ($privacyNoticeOutput | Out-String)
    ) | Set-Content -Path $diagnosticPath -Encoding UTF8
}

function Stop-BackgroundJobs {
    foreach ($process in @($script:ApiProcess, $script:FixtureProcess)) {
        if ($null -ne $process -and -not $process.HasExited) {
            try {
                $process.Kill($true)
            }
            catch {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if ($script:LabDnsGuardJob) {
        Stop-Job -Job $script:LabDnsGuardJob -ErrorAction SilentlyContinue
        Remove-Job -Job $script:LabDnsGuardJob -Force -ErrorAction SilentlyContinue
        $script:LabDnsGuardJob = $null
    }

    # The resolver fixture must not survive the lane: a leftover instance binds
    # 127.0.0.2:53 and makes the next run's fixture fail with EADDRINUSE.
    Get-CimInstance Win32_Process -Filter "Name = 'node.exe'" -ErrorAction SilentlyContinue |
        Where-Object { $_.CommandLine -like '*openpath-sslip-resolver*' } |
        ForEach-Object {
            Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        }
}

function Cleanup-TestPostgres {
    if ($script:DatabaseMode -eq 'docker') {
        docker compose -f "$script:RepoRoot\docker-compose.test.yml" down | Out-Null
    }

    if ($script:DatabaseMode -eq 'local' -and $script:PostgresBinDir -and $script:PostgresDataDir) {
        $pgCtl = Join-Path $script:PostgresBinDir 'pg_ctl.exe'
        if (Test-Path $pgCtl) {
            & $pgCtl stop -D $script:PostgresDataDir -m fast | Out-Null
        }

        if (Test-Path $script:PostgresDataDir) {
            Remove-Item $script:PostgresDataDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-DebugDump {
    Write-WindowsDiagnostics
    foreach ($logPath in @(
        (Join-Path $script:ArtifactsRoot 'api.log'),
        (Join-Path $script:ArtifactsRoot 'api.err.log'),
        (Join-Path $script:ArtifactsRoot 'fixture-server.log'),
        (Join-Path $script:ArtifactsRoot 'fixture-server.err.log'),
        (Join-Path $script:ArtifactsRoot 'windows-student-policy-trace.log'),
        (Join-Path $script:ArtifactsRoot 'reconcile-student-scenario.log'),
        (Join-Path $script:ArtifactsRoot 'reconcile-student-scenario.err.log')
    )) {
        if (Test-Path $logPath) {
            Write-Host "===== $(Split-Path $logPath -Leaf) ====="
            Get-Content $logPath -Raw | Write-Host
        }
    }
}

function Invoke-WindowsBrowserEnforcementProbes {
    $probeScript = Join-Path $script:RepoRoot 'tests\e2e\ci\windows-browser-enforcement.ps1'
    if (-not (Test-Path $probeScript)) {
        throw "Windows browser enforcement probe script not found: $probeScript"
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $probeScript `
        -Scope Student `
        -ExecuteProbes `
        -PrepareProbeFiles `
        -ArtifactsRoot $script:ArtifactsRoot

    if ($LASTEXITCODE -ne 0) {
        throw "windows-browser-enforcement.ps1 failed with exit code $LASTEXITCODE"
    }
}

function Resolve-DnsDiscoverySpikeScript {
    if (-not [string]::IsNullOrWhiteSpace($env:OPENPATH_WINDOWS_DNS_DISCOVERY_SPIKE_SCRIPT)) {
        return [System.IO.Path]::GetFullPath($env:OPENPATH_WINDOWS_DNS_DISCOVERY_SPIKE_SCRIPT)
    }

    return (Join-Path $script:RepoRoot 'tests\e2e\ci\run-windows-dns-discovery-spike.ps1')
}

function Resolve-DnsEvidenceMatrixScript {
    if (-not [string]::IsNullOrWhiteSpace($env:OPENPATH_WINDOWS_DNS_EVIDENCE_MATRIX_SCRIPT)) {
        return [System.IO.Path]::GetFullPath($env:OPENPATH_WINDOWS_DNS_EVIDENCE_MATRIX_SCRIPT)
    }

    return (Join-Path $script:RepoRoot 'tests\e2e\ci\run-windows-dns-evidence-matrix.ps1')
}

function Resolve-DnsEvidenceMatrixV2Script {
    if (-not [string]::IsNullOrWhiteSpace($env:OPENPATH_WINDOWS_DNS_EVIDENCE_MATRIX_V2_SCRIPT)) {
        return [System.IO.Path]::GetFullPath($env:OPENPATH_WINDOWS_DNS_EVIDENCE_MATRIX_V2_SCRIPT)
    }

    return (Join-Path $script:RepoRoot 'tests\e2e\ci\run-windows-dns-evidence-matrix-v2.ps1')
}

function Set-DnsDiscoverySpikeSeleniumHooks {
    $spikeScript = Resolve-DnsDiscoverySpikeScript
    if (-not (Test-Path -LiteralPath $spikeScript)) {
        throw "DNS discovery spike script not found: $spikeScript"
    }

    $env:OPENPATH_STUDENT_DNS_DISCOVERY_HITLOG_CLEAR_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$spikeScript`" -Mode ClearHitLog -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
    $env:OPENPATH_STUDENT_DNS_DISCOVERY_HITLOG_SNAPSHOT_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$spikeScript`" -Mode SnapshotHitLog -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
}

function Invoke-DnsDiscoverySpikeHook {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('BeforeSelenium', 'AfterSelenium')]
        [string]$Mode
    )

    $spikeScript = Resolve-DnsDiscoverySpikeScript
    if (-not (Test-Path -LiteralPath $spikeScript)) {
        throw "DNS discovery spike script not found: $spikeScript"
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $spikeScript `
        -Mode $Mode `
        -ArtifactsRoot $script:ArtifactsRoot

    if ($LASTEXITCODE -ne 0) {
        throw "run-windows-dns-discovery-spike.ps1 $Mode failed with exit code $LASTEXITCODE"
    }
}

function Set-DnsEvidenceMatrixSeleniumHooks {
    $matrixScript = Resolve-DnsEvidenceMatrixScript
    if (-not (Test-Path -LiteralPath $matrixScript)) {
        throw "DNS evidence matrix script not found: $matrixScript"
    }

    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_CLEAR_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode ClearPhase -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_SNAPSHOT_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode SnapshotPhase -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_ENABLE_SINKHOLE_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode EnableSinkhole -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_DISABLE_SINKHOLE_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode DisableSinkhole -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
}

function Invoke-DnsEvidenceMatrixHook {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('BeforeSelenium', 'AfterSelenium')]
        [string]$Mode
    )

    $matrixScript = Resolve-DnsEvidenceMatrixScript
    if (-not (Test-Path -LiteralPath $matrixScript)) {
        throw "DNS evidence matrix script not found: $matrixScript"
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $matrixScript `
        -Mode $Mode `
        -ArtifactsRoot $script:ArtifactsRoot

    if ($LASTEXITCODE -ne 0) {
        throw "run-windows-dns-evidence-matrix.ps1 $Mode failed with exit code $LASTEXITCODE"
    }
}

function Set-DnsEvidenceMatrixV2SeleniumHooks {
    $matrixScript = Resolve-DnsEvidenceMatrixV2Script
    if (-not (Test-Path -LiteralPath $matrixScript)) {
        throw "DNS evidence matrix v2 script not found: $matrixScript"
    }

    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_V2_CLEAR_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode ClearPhase -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_V2_SNAPSHOT_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode SnapshotPhase -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
    $env:OPENPATH_STUDENT_DNS_EVIDENCE_MATRIX_V2_APPLY_FW_COMMAND = "powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"$matrixScript`" -Mode ApplyFwRules -ArtifactsRoot `"$script:ArtifactsRoot`" -Phase {phase}"
}

function Invoke-DnsEvidenceMatrixV2Hook {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('BeforeSelenium', 'AfterSelenium')]
        [string]$Mode
    )

    $matrixScript = Resolve-DnsEvidenceMatrixV2Script
    if (-not (Test-Path -LiteralPath $matrixScript)) {
        throw "DNS evidence matrix v2 script not found: $matrixScript"
    }

    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $matrixScript `
        -Mode $Mode `
        -ArtifactsRoot $script:ArtifactsRoot

    if ($LASTEXITCODE -ne 0) {
        throw "run-windows-dns-evidence-matrix-v2.ps1 $Mode failed with exit code $LASTEXITCODE"
    }
}

try {
    Ensure-ArtifactsDirectory
    Invoke-TimedStep -Name 'Build workspaces' -ScriptBlock { Build-RequiredWorkspaces }
    Invoke-TimedStep -Name 'Install Selenium dependencies' -ScriptBlock { Ensure-SeleniumDependencies }
    Invoke-TimedStep -Name 'Ensure test PostgreSQL' -ScriptBlock { Ensure-TestPostgres }
    Invoke-TimedStep -Name 'Initialize test database' -ScriptBlock { Initialize-TestDatabase }
    Invoke-TimedStep -Name 'Start API server' -ScriptBlock { Start-ApiServer }
    Invoke-TimedStep -Name 'Start fixture server' -ScriptBlock { Start-FixtureServer }
    $scenario = Invoke-TimedStep -Name 'Bootstrap scenario (sse)' -ScriptBlock { Invoke-BackendHarnessBootstrap -ScenarioName 'Windows Student Policy SSE' }
    $scenarioPath = Join-Path $script:ArtifactsRoot 'student-scenario.json'
    $extensionArchivePath = Invoke-TimedStep -Name 'Package Firefox extension' -ScriptBlock { New-FirefoxExtensionArchive }
    Invoke-TimedStep -Name 'Ensure Firefox and geckodriver' -ScriptBlock { Ensure-FirefoxAndGeckodriver }
    Invoke-TimedStep -Name 'Enable Firefox unsigned addon support' -ScriptBlock { Enable-FirefoxUnsignedAddonSupport }
    Invoke-TimedStep -Name 'Start sslip resolver fixture' -ScriptBlock {
        Start-SslipResolver | Out-Null
        Set-SslipResolverUpstreamDns
        Start-LabDnsGuard
    }
    Invoke-TimedStep -Name 'Assert profileless Windows install precondition' -ScriptBlock { Assert-WindowsProfilelessInstallPrecondition }
    $script:InstallStartedAtUtc = [DateTime]::UtcNow
    Invoke-TimedStep -Name 'Install and enroll client (sse)' -ScriptBlock { Install-AndEnrollClient -Scenario $scenario -InstallClient $true }
    Invoke-TimedStep -Name 'Pin product sslip resolver upstream' -ScriptBlock { Set-ProductSslipResolverUpstream | Out-Null }
    $windowsStudentSseGroup = if ([string]::IsNullOrWhiteSpace($env:OPENPATH_WINDOWS_STUDENT_SSE_GROUP)) {
        Resolve-WindowsStudentSseGroup
    }
    else {
        Resolve-WindowsStudentSseGroup -ScenarioGroup $env:OPENPATH_WINDOWS_STUDENT_SSE_GROUP
    }
    $windowsStudentSseCoverageProfile = if ([string]::IsNullOrWhiteSpace($env:OPENPATH_WINDOWS_STUDENT_COVERAGE_PROFILE)) {
        'full'
    }
    else {
        [string]$env:OPENPATH_WINDOWS_STUDENT_COVERAGE_PROFILE
    }
    if ($windowsStudentSseCoverageProfile -notin @('full', 'dns-discovery-spike', 'dns-evidence-matrix', 'dns-evidence-matrix-v2', 'browser-dependency-observability-spike')) {
        throw "Unsupported Windows student SSE coverage profile: $windowsStudentSseCoverageProfile"
    }
    $dnsDiscoverySpike = $windowsStudentSseCoverageProfile -eq 'dns-discovery-spike'
    $dnsEvidenceMatrix = $windowsStudentSseCoverageProfile -eq 'dns-evidence-matrix'
    $dnsEvidenceMatrixV2 = $windowsStudentSseCoverageProfile -eq 'dns-evidence-matrix-v2'
    if ($dnsDiscoverySpike) {
        Invoke-TimedStep -Name 'Prepare DNS discovery spike HitLog' -ScriptBlock {
            Set-DnsDiscoverySpikeSeleniumHooks
            Invoke-DnsDiscoverySpikeHook -Mode BeforeSelenium
        }
    }
    if ($dnsEvidenceMatrix) {
        Invoke-TimedStep -Name 'Prepare DNS evidence matrix' -ScriptBlock {
            Set-DnsEvidenceMatrixSeleniumHooks
            Invoke-DnsEvidenceMatrixHook -Mode BeforeSelenium
        }
    }
    if ($dnsEvidenceMatrixV2) {
        Invoke-TimedStep -Name 'Prepare DNS evidence matrix v2' -ScriptBlock {
            Set-DnsEvidenceMatrixV2SeleniumHooks
            Invoke-DnsEvidenceMatrixV2Hook -Mode BeforeSelenium
        }
    }
    try {
        Invoke-TimedStep -Name "Run Selenium student suite (sse, $windowsStudentSseCoverageProfile, $windowsStudentSseGroup)" -ScriptBlock { Invoke-SeleniumStudentSuite -ScenarioPath $scenarioPath -ExtensionArchivePath $extensionArchivePath -Mode 'sse' -CoverageProfile $windowsStudentSseCoverageProfile -ScenarioGroup $windowsStudentSseGroup }
    }
    finally {
        if ($dnsDiscoverySpike) {
            Invoke-TimedStep -Name 'Finalize DNS discovery spike HitLog' -ScriptBlock { Invoke-DnsDiscoverySpikeHook -Mode AfterSelenium }
        }
        if ($dnsEvidenceMatrix) {
            Invoke-TimedStep -Name 'Finalize DNS evidence matrix' -ScriptBlock { Invoke-DnsEvidenceMatrixHook -Mode AfterSelenium }
        }
        if ($dnsEvidenceMatrixV2) {
            Invoke-TimedStep -Name 'Finalize DNS evidence matrix v2' -ScriptBlock { Invoke-DnsEvidenceMatrixV2Hook -Mode AfterSelenium }
        }
    }
    if ($RunBrowserEnforcementProbes -or $env:OPENPATH_WINDOWS_BROWSER_ENFORCEMENT_PROBES -eq '1') {
        Invoke-TimedStep -Name 'Run Windows browser enforcement probes' -ScriptBlock { Invoke-WindowsBrowserEnforcementProbes }
    }
    if (-not $dnsDiscoverySpike -and -not $dnsEvidenceMatrix -and -not $dnsEvidenceMatrixV2) {
        $scenario = Invoke-TimedStep -Name 'Bootstrap scenario (fallback)' -ScriptBlock { Invoke-BackendHarnessBootstrap -ScenarioName 'Windows Student Policy Fallback' }
        Invoke-TimedStep -Name 'Install and enroll client (fallback)' -ScriptBlock { Install-AndEnrollClient -Scenario $scenario -InstallClient $false }
        Invoke-TimedStep -Name 'Run Selenium student suite (fallback, fallback-propagation)' -ScriptBlock { Invoke-SeleniumStudentSuite -ScenarioPath $scenarioPath -ExtensionArchivePath $extensionArchivePath -Mode 'fallback' -CoverageProfile 'fallback-propagation' }
        Invoke-TimedStep -Name 'Restore watchdog task for the browser boundary probes' -ScriptBlock {
            # The suite quiesces the watchdog repair loop; the boundary probes
            # expect it to return to a healthy state, so enable and start it.
            Enable-ScheduledTask -TaskName 'OpenPath-Watchdog' -ErrorAction SilentlyContinue | Out-Null
            Start-ScheduledTask -TaskName 'OpenPath-Watchdog' -ErrorAction SilentlyContinue
        }
    }
    # Phase 8d D3: the first-execution probe runs at the end of the suites,
    # before the diagnostics collection. Best-effort and never a gate.
    Invoke-TimedStep -Name 'First-run native host probe' -ScriptBlock { Invoke-OpenPathNativeHostFirstRunProbe | Out-Null }
    Invoke-TimedStep -Name 'Collect Windows diagnostics' -ScriptBlock { Write-WindowsDiagnostics }
    $script:RunSucceeded = $true
}
catch {
    $script:PrimaryFailure = $_
    Write-Host "Windows student-policy runner failed: $_" -ForegroundColor Red
    Invoke-DebugDump
    Publish-GitHubFailureAnnotations
    Publish-GitHubStepSummary -Mode 'failure'
    throw
}
finally {
    $cleanupError = $null

    # R3: every suite has run; redact the per-machine token from the scenario
    # artifact in place before it is uploaded. Runs first in the cleanup so a
    # later cleanup failure can never leave the raw token behind.
    try {
        Invoke-TimedStep -Name 'Redact student scenario artifact' -ScriptBlock { Protect-OpenPathStudentScenarioArtifact }
    }
    catch {
        if ($null -eq $cleanupError) { $cleanupError = $_ }
    }

    # Phase 8c T3: one visible line with the final compiled-host state and the
    # count of the false "no native host" errors, collected before the
    # uninstall removes the installed state. Evidence, not a gate.
    try {
        Invoke-TimedStep -Name 'Summarize native host state' -ScriptBlock { Write-OpenPathNativeHostE2eSummary | Out-Null }
    }
    catch {
        if ($null -eq $cleanupError) { $cleanupError = $_ }
    }

    try {
        Invoke-TimedStep -Name 'Uninstall OpenPath client' -ScriptBlock {
            if ($env:OPENPATH_KEEP_CLIENT_FOR_BROWSER_BOUNDARY -eq '1') {
                Write-DiagnosticNote 'Skipping OpenPath uninstall because browser-boundary CI will run before runner reset.'
                return
            }
            $uninstallArgs = Get-OpenPathUninstallArgs
            & powershell.exe @uninstallArgs
            if ($LASTEXITCODE -ne 0) {
                throw "Uninstall-OpenPath.ps1 failed with exit code $LASTEXITCODE"
            }
        }
    }
    catch {
        $cleanupError = $_
    }

    try {
        Invoke-TimedStep -Name 'Restore Firefox unsigned addon support' -ScriptBlock { Restore-FirefoxUnsignedAddonSupport }
    }
    catch {
        if ($null -eq $cleanupError) {
            $cleanupError = $_
        }
    }

    try {
        Invoke-TimedStep -Name 'Stop background jobs' -ScriptBlock { Stop-BackgroundJobs }
    }
    catch {
        if ($null -eq $cleanupError) {
            $cleanupError = $_
        }
    }

    try {
        Invoke-TimedStep -Name 'Cleanup test PostgreSQL' -ScriptBlock { Cleanup-TestPostgres }
    }
    catch {
        if ($null -eq $cleanupError) {
            $cleanupError = $_
        }
    }

    try {
        Invoke-TimedStep -Name 'Remove profileless install target' -ScriptBlock {
            if ($env:OPENPATH_KEEP_CLIENT_FOR_BROWSER_BOUNDARY -eq '1') {
                # The browser-boundary probes validate the live AppControl
                # boundary, including its restricted target; removing the
                # profileless target here makes that validation flaky. The
                # runner reset removes the target after the probes.
                Write-DiagnosticNote 'Keeping profileless install target for browser-boundary probes; runner reset removes it.'
                return
            }
            Remove-WindowsProfilelessInstallTarget
        }
    }
    catch {
        if ($null -eq $cleanupError) {
            $cleanupError = $_
        }
    }

    if (($null -ne $cleanupError) -and ($null -eq $script:PrimaryFailure)) {
        throw $cleanupError
    }

    if (($null -ne $cleanupError) -and ($null -ne $script:PrimaryFailure)) {
        Write-Host "Cleanup failed after primary error: $cleanupError" -ForegroundColor Yellow
    }

    if (($script:RunSucceeded) -and ($null -eq $cleanupError) -and ($null -eq $script:PrimaryFailure)) {
        Publish-GitHubStepSummary -Mode 'success'
        Write-Host 'Windows student-policy runner completed successfully' -ForegroundColor Green
    }
}
