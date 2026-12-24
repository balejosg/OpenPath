# Prebuilt native host resolution, health check, launch path and security
# contracts after the unified Rust native host cutover. The C# native host
# source is retired; the in-box compiler helpers stay for the tray build.

Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

Describe 'Prebuilt native host (Rust cutover)' {
    BeforeAll {
        function Get-TestOpenPathSha256 {
            param([Parameter(Mandatory = $true)][string]$Path)
            $stream = [System.IO.File]::OpenRead($Path)
            $algorithm = [System.Security.Cryptography.SHA256]::Create()
            try {
                $digest = $algorithm.ComputeHash($stream)
                return ([System.BitConverter]::ToString($digest).Replace('-', '')).ToLowerInvariant()
            }
            finally {
                $algorithm.Dispose()
                $stream.Dispose()
            }
        }

        function Write-TestOpenPathPrebuilt {
            param(
                [Parameter(Mandatory = $true)][string]$PrebuiltRoot,
                [string]$ExecutableContent = 'MZ-prebuilt-executable',
                [string]$SourceSha = ('a' * 64),
                [string]$Version = '9.9.9',
                [switch]$SkipMetadata
            )

            New-Item -ItemType Directory -Path $PrebuiltRoot -Force | Out-Null
            $executablePath = Join-Path $PrebuiltRoot 'OpenPath-NativeHost.exe'
            [IO.File]::WriteAllText($executablePath, $ExecutableContent, [Text.UTF8Encoding]::new($false))
            if ($SkipMetadata) { return $executablePath }
            $metadata = [ordered]@{
                schemaVersion    = 1
                sourceSha256     = $SourceSha
                executableSha256 = Get-TestOpenPathSha256 -Path $executablePath
                version          = $Version
            }
            [IO.File]::WriteAllText((Join-Path $PrebuiltRoot 'OpenPath-NativeHost.prebuilt.json'), ($metadata | ConvertTo-Json -Depth 4), [Text.UTF8Encoding]::new($false))
            return $executablePath
        }

        $script:BuildModulePath = Join-Path $PSScriptRoot '..\lib\internal\NativeHost.Build.ps1'
        $script:CatalogPath = Join-Path $PSScriptRoot '..\lib\internal\NativeHost.ArtifactCatalog.ps1'
        $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    }

    Context 'Compiler helpers (tray compatibility)' {
        It 'Resolves the in-box .NET Framework compiler or reports none' {
            . $script:BuildModulePath
            $compiler = Get-OpenPathNativeHostCompilerPath
            if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
                $compiler | Should -Not -Be ''
                $compiler | Should -Match 'csc\.exe$'
                (Test-Path -LiteralPath $compiler) | Should -BeTrue
            }
            else {
                $compiler | Should -Be ''
            }
        }

        It 'Reports the Smart App Control / WDAC state without throwing' {
            . $script:BuildModulePath
            $state = Get-OpenPathSmartAppControlState
            $state.PSObject.Properties['State'] | Should -Not -BeNullOrEmpty
            $state.State | Should -BeIn @('unknown', 'off', 'enforcement', 'evaluation', 'not-configured')
            ($state.BlockingUnsignedBinaries -is [bool]) | Should -BeTrue
        }

        It 'Computes the same lowercase SHA256 hex as Get-FileHash' {
            . $script:BuildModulePath
            $root = Join-Path $TestDrive ('native-hash-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $sample = Join-Path $root 'sample.bin'
            [IO.File]::WriteAllBytes($sample, [byte[]](1..97))
            $expected = (Get-FileHash -LiteralPath $sample -Algorithm SHA256).Hash.ToLowerInvariant()
            (Get-OpenPathNativeHostFileSha256 -Path $sample) | Should -Be $expected
        }

        It 'Forwards Target and References through Invoke-OpenPathNativeHostCompilation for the tray build' {
            . $script:BuildModulePath
            $root = Join-Path $TestDrive ('native-compile-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $source = Join-Path $root 'Tray.cs'
            $output = Join-Path $root 'Tray.exe'
            Set-Content -LiteralPath $source -Value '// fixture source' -Encoding ASCII
            $captured = [pscustomobject]@{ Source = ''; Output = ''; Target = ''; References = @() }
            $compiler = {
                param($sourcePath, $outputPath, $target, $references)
                $captured.Source = $sourcePath
                $captured.Output = $outputPath
                $captured.Target = $target
                $captured.References = @($references)
                Set-Content -LiteralPath $outputPath -Value 'MZ-tray' -Encoding ASCII
                [pscustomobject]@{ ExitCode = 0; Output = '' }
            }.GetNewClosure()
            $result = Invoke-OpenPathNativeHostCompilation -SourcePath $source -OutputPath $output -CompilerInvoker $compiler -Target 'winexe' -References @('System.Windows.Forms.dll', 'System.Drawing.dll')
            $result.Success | Should -BeTrue
            $result.Target | Should -Be 'winexe'
            $captured.Source | Should -Be $source
            $captured.Output | Should -Be $output
            $captured.Target | Should -Be 'winexe'
            @($captured.References) | Should -Be @('System.Windows.Forms.dll', 'System.Drawing.dll')
        }

        It 'Never relies on Get-FileHash in the native host stack (contract)' {
            foreach ($relative in @('windows/lib/internal/NativeHost.Build.ps1', 'windows/lib/Browser.FirefoxNativeHost.psm1')) {
                $path = Join-Path $script:RepoRoot $relative
                $tokens = $null
                $parseErrors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
                $calls = $ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Get-FileHash'
                    }, $true)
                @($calls).Count | Should -Be 0 -Because $relative
            }
        }
    }

    Context 'Rust prebuilt build, health check and manifest' {
        BeforeEach {
            . $script:BuildModulePath
            $script:Root = Join-Path $TestDrive ('native-prebuilt-' + [guid]::NewGuid().ToString('N'))
            $script:NativeRoot = Join-Path $script:Root 'browser-extension\firefox\native'
            $script:PrebuiltRoot = Join-Path $script:Root 'native-host\prebuilt'
            New-Item -ItemType Directory -Path $script:NativeRoot, $script:PrebuiltRoot -Force | Out-Null
            $script:SourceSha = ('a' * 64)
            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:PrebuiltRoot -SourceSha $script:SourceSha | Out-Null
            $tracker = [pscustomobject]@{ Calls = 0 }
            $script:PingTracker = $tracker
            $script:HealthyProcess = {
                param($executablePath, $timeoutSeconds)
                $tracker.Calls = $tracker.Calls + 1
                [pscustomobject]@{ Healthy = $true; Version = '9.9.9'; ProtocolVersion = 2; Capabilities = @('runtime-dependency-check-batch'); ElapsedMs = 12; Error = '' }
            }.GetNewClosure()
            $script:UnhealthyProcess = {
                param($executablePath, $timeoutSeconds)
                $tracker.Calls = $tracker.Calls + 1
                [pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 10; Error = 'health-check-timeout' }
            }.GetNewClosure()
            $script:DiagnosticsPath = Join-Path $script:NativeRoot 'OpenPath-NativeHost.build.json'
        }

        It 'Verifies, health-checks and swaps in the Rust prebuilt with hostSource rust-prebuilt' {
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Built'
            $result.BuiltNow | Should -BeTrue
            $result.HostSource | Should -Be 'rust-prebuilt'
            $result.Error | Should -Be ''
            $executable = Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe'
            (Test-Path -LiteralPath $executable -PathType Leaf) | Should -BeTrue
            $manifest = Get-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
            $manifest.healthStatus | Should -Be 'healthy'
            $manifest.hostSource | Should -Be 'rust-prebuilt'
            $manifest.anchorSource | Should -Be 'prebuilt-metadata'
            $manifest.sourceSha256 | Should -Be $script:SourceSha
            $manifest.executableSha256 | Should -Be (Get-TestOpenPathSha256 -Path $executable)
            $manifest.prebuiltVersion | Should -Be '9.9.9'
            $script:PingTracker.Calls | Should -Be 1
        }

        It 'Skips the build and health ping when the healthy Rust prebuilt manifest already matches' {
            $first = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $first.Status | Should -Be 'Built'
            $second = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $second.Status | Should -Be 'BuildSkipped'
            $second.HostSource | Should -Be 'rust-prebuilt'
            $script:PingTracker.Calls | Should -Be 1
        }

        It 'Anchors rust-prebuilt on the payload manifest entry hash' {
            $prebuiltExecutable = Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.exe'
            $manifestPath = Join-Path $script:Root 'payload-manifest.json'
            $manifest = [ordered]@{
                schemaVersion              = 1
                nativeHostPrebuilt         = $true
                nativeHostPrebuiltSourceSha256 = $script:SourceSha
                nativeHostSourceSha256     = $script:SourceSha
                payloads                   = @(
                    [ordered]@{
                        path   = 'native-host/prebuilt/OpenPath-NativeHost.exe'
                        sha256 = (Get-TestOpenPathSha256 -Path $prebuiltExecutable)
                    },
                    [ordered]@{
                        path   = 'native-host/prebuilt/OpenPath-NativeHost.prebuilt.json'
                        sha256 = (Get-TestOpenPathSha256 -Path (Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.prebuilt.json'))
                    }
                )
            }
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -PayloadManifestPath $manifestPath -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Built'
            $result.HostSource | Should -Be 'rust-prebuilt'
            $installedManifest = Get-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
            $installedManifest.anchorSource | Should -Be 'payload-manifest'
        }

        It 'Rejects a prebuilt whose payload manifest hash mismatches fail-closed' {
            $prebuiltExecutable = Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.exe'
            $manifestPath = Join-Path $script:Root 'payload-manifest.json'
            $manifest = [ordered]@{
                schemaVersion      = 1
                nativeHostPrebuilt = $true
                nativeHostSourceSha256 = $script:SourceSha
                payloads           = @(
                    [ordered]@{ path = 'native-host/prebuilt/OpenPath-NativeHost.exe'; sha256 = ('0' * 64) }
                )
            }
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -PayloadManifestPath $manifestPath -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Be 'rust-prebuilt-sha256-mismatch'
            $script:PingTracker.Calls | Should -Be 0
            (Test-Path -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe')) | Should -BeFalse
            $prebuiltExecutable | Should -Not -BeNullOrEmpty
        }

        It 'Rejects a corrupted prebuilt executable before executing it' {
            $metadataPath = Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.prebuilt.json'
            [IO.File]::WriteAllText((Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.exe'), 'MZ-tampered-after-metadata', [Text.UTF8Encoding]::new($false))
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Be 'rust-prebuilt-sha256-mismatch'
            $result.RustPrebuiltRejectedReason | Should -Be 'rust-prebuilt-sha256-mismatch'
            $script:PingTracker.Calls | Should -Be 0
            (Test-Path -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe')) | Should -BeFalse
            (Test-Path -LiteralPath $metadataPath) | Should -BeTrue
        }

        It 'Rejects a payload manifest source hash mismatch fail-closed' {
            $prebuiltExecutable = Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.exe'
            $manifestPath = Join-Path $script:Root 'payload-manifest.json'
            $manifest = [ordered]@{
                schemaVersion          = 1
                nativeHostPrebuilt     = $true
                nativeHostSourceSha256 = ('f' * 64)
                payloads               = @(
                    [ordered]@{ path = 'native-host/prebuilt/OpenPath-NativeHost.exe'; sha256 = (Get-TestOpenPathSha256 -Path $prebuiltExecutable) }
                )
            }
            [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), [Text.UTF8Encoding]::new($false))
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -PayloadManifestPath $manifestPath -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Be 'rust-prebuilt-source-mismatch'
            $script:PingTracker.Calls | Should -Be 0
        }

        It 'Never swaps in a prebuilt executable that fails the framed ping health check' {
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Be 'health-check-timeout'
            (Test-Path -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe')) | Should -BeFalse
            $diagnostics = Get-Content -LiteralPath $script:DiagnosticsPath -Raw | ConvertFrom-Json
            $diagnostics.status | Should -Be 'HealthCheckFailed'
        }

        It 'Keeps the previous healthy executable when a new prebuilt fails health after the retry' {
            Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess | Out-Null
            $executable = Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe'
            $previousHash = Get-TestOpenPathSha256 -Path $executable
            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:PrebuiltRoot -ExecutableContent 'MZ-prebuilt-v2' -SourceSha ('b' * 64) | Out-Null
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.ExecutablePath | Should -Be $executable
            (Get-TestOpenPathSha256 -Path $executable) | Should -Be $previousHash
            $manifest = Get-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
            $manifest.healthStatus | Should -Be 'healthy'
            $manifest.sourceSha256 | Should -Be $script:SourceSha
        }

        It 'Falls back to the legacy cmd wrapper when no prebuilt is available' {
            Remove-Item -LiteralPath $script:PrebuiltRoot -Recurse -Force
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Be 'native-host-prebuilt-unavailable'
            $script:PingTracker.Calls | Should -Be 0
            (Get-OpenPathNativeHostLaunchPath -NativeRoot $script:NativeRoot) | Should -Be (Join-Path $script:NativeRoot 'OpenPath-NativeHost.cmd')
            (Get-Content -LiteralPath $script:DiagnosticsPath -Raw | ConvertFrom-Json).status | Should -Be 'Failed'
        }

        It 'Points the launch path at the executable only for a healthy matching manifest and cleans it up' {
            (Get-OpenPathNativeHostLaunchPath -NativeRoot $script:NativeRoot) | Should -Be (Join-Path $script:NativeRoot 'OpenPath-NativeHost.cmd')
            Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess | Out-Null
            (Get-OpenPathNativeHostLaunchPath -NativeRoot $script:NativeRoot) | Should -Be (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe')
            Set-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe') -Value 'tampered' -Encoding ASCII
            (Get-OpenPathNativeHostLaunchPath -NativeRoot $script:NativeRoot) | Should -Be (Join-Path $script:NativeRoot 'OpenPath-NativeHost.cmd')

            New-Item -ItemType File -Path (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe.deadbeef.tmp') -Force | Out-Null
            Remove-OpenPathNativeHostExecutableArtifacts -NativeRoot $script:NativeRoot
            (Test-Path -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe')) | Should -BeFalse
            (Test-Path -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.manifest.json')) | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:NativeRoot -Filter '*.tmp' -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It 'Retries a timed-out ping once with a longer timeout before building' {
            $timeouts = New-Object System.Collections.ArrayList
            $process = {
                param($executablePath, $timeoutSeconds)
                $null = $timeouts.Add([int]$timeoutSeconds)
                if ($timeouts.Count -eq 1) {
                    [pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 20100; Error = 'health-check-timeout' }
                }
                else {
                    [pscustomobject]@{ Healthy = $true; Version = '9.9.9'; ProtocolVersion = 2; Capabilities = @(); ElapsedMs = 20; Error = '' }
                }
            }.GetNewClosure()
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $process
            $result.Status | Should -Be 'Built'
            @($timeouts).Count | Should -Be 2
            [int]$timeouts[0] | Should -Be 20
            [int]$timeouts[1] | Should -BeGreaterThan 20
            $result.Health.Attempts | Should -Be 2
        }

        It 'Classifies only timeout and AppControl-launch failures as retryable' {
            (Test-OpenPathNativeHostHealthFailureRetryable -Health ([pscustomobject]@{ Healthy = $false; Error = 'health-check-timeout' })) | Should -BeTrue
            (Test-OpenPathNativeHostHealthFailureRetryable -Health ([pscustomobject]@{ Healthy = $false; Error = 'An Application Control policy has blocked this file' })) | Should -BeTrue
            (Test-OpenPathNativeHostHealthFailureRetryable -Health ([pscustomobject]@{ Healthy = $false; Error = 'health-check-exited'; ExitCode = 0; HasExited = $true })) | Should -BeFalse
            (Test-OpenPathNativeHostHealthFailureRetryable -Health ([pscustomobject]@{ Healthy = $true; Error = '' })) | Should -BeFalse
            (Get-OpenPathNativeHostHealthRetryDelayMinutes -HealthAttempts 1) | Should -Be 5
            (Get-OpenPathNativeHostHealthRetryDelayMinutes -HealthAttempts 2) | Should -Be 15
            (Get-OpenPathNativeHostHealthRetryDelayMinutes -HealthAttempts 3) | Should -Be 60
        }

        It 'Backs off repeated prebuilt failures while the source is unchanged and clears on a new source' {
            Remove-Item -LiteralPath (Join-Path $script:PrebuiltRoot 'OpenPath-NativeHost.prebuilt.json') -Force
            $first = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $first.Status | Should -Be 'Fallback'
            $first.Error | Should -Be 'rust-prebuilt-metadata-missing'
            $second = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $second.Status | Should -Be 'Fallback'
            $second.BackoffActive | Should -BeTrue
            $second.Error | Should -Be 'native-host-compile-backoff'

            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:PrebuiltRoot -ExecutableContent 'MZ-fixed' -SourceSha ('c' * 64) | Out-Null
            $third = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $third.Status | Should -Be 'Built'
            $third.HostSource | Should -Be 'rust-prebuilt'
            $third.SourceSha256 | Should -Be ('c' * 64)
        }

        It 'Backs off rust-prebuilt health failures and skips the health ping while the window is active' {
            $first = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $first.Status | Should -Be 'Fallback'
            $first.Error | Should -Be 'health-check-timeout'
            $callsAfterFirst = $script:PingTracker.Calls
            $callsAfterFirst | Should -BeGreaterThan 0
            $diagnostics = Get-Content -LiteralPath $script:DiagnosticsPath -Raw | ConvertFrom-Json
            $diagnostics.status | Should -Be 'HealthCheckFailed'
            $diagnostics.hostSource | Should -Be 'rust-prebuilt'
            $diagnostics.retryDelayMinutes | Should -Be 5
            $attemptedAt = if ($diagnostics.attemptedAt -is [datetime]) {
                ([datetime]$diagnostics.attemptedAt).ToUniversalTime()
            }
            else {
                [datetime]::Parse([string]$diagnostics.attemptedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            }
            $nextAttemptAt = if ($diagnostics.nextAttemptAt -is [datetime]) {
                ([datetime]$diagnostics.nextAttemptAt).ToUniversalTime()
            }
            else {
                [datetime]::Parse([string]$diagnostics.nextAttemptAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            }
            ($nextAttemptAt - $attemptedAt).TotalMinutes | Should -Be 5

            $second = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $second.Status | Should -Be 'Fallback'
            $second.BackoffActive | Should -BeTrue
            $second.Error | Should -Be 'native-host-health-backoff'
            $script:PingTracker.Calls | Should -Be $callsAfterFirst
        }

        It 'Clears the rust-prebuilt health backoff when the prebuilt source hash changes' {
            $first = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $first.Status | Should -Be 'Fallback'
            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:PrebuiltRoot -ExecutableContent 'MZ-prebuilt-fixed' -SourceSha ('d' * 64) | Out-Null
            $second = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:HealthyProcess
            $second.Status | Should -Be 'Built'
            $second.BackoffActive | Should -BeFalse
            $second.HostSource | Should -Be 'rust-prebuilt'
            $second.SourceSha256 | Should -Be ('d' * 64)
        }

        It 'Clears the rust-prebuilt health backoff on -Force' {
            $first = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $first.Status | Should -Be 'Fallback'
            $second = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -Force -ProcessInvoker $script:HealthyProcess
            $second.Status | Should -Be 'Built'
            $second.BackoffActive | Should -BeFalse
            $second.HostSource | Should -Be 'rust-prebuilt'
        }

        It 'Clears the rust-prebuilt health backoff when a valid signed prebuilt is available' {
            $first = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $script:UnhealthyProcess
            $first.Status | Should -Be 'Fallback'
            $signedRoot = Join-Path $script:Root 'native-host\signed'
            New-Item -ItemType Directory -Path $signedRoot -Force | Out-Null
            $signedExe = Join-Path $signedRoot 'OpenPath-NativeHost.exe'
            [IO.File]::WriteAllText($signedExe, 'MZ-signed-prebuilt', [Text.UTF8Encoding]::new($false))
            $signedSha = Get-TestOpenPathSha256 -Path $signedExe
            @{ sourceSha256 = $script:SourceSha; executableSha256 = $signedSha } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $signedRoot 'OpenPath-NativeHost.signing.json') -Encoding UTF8
            $pin = [pscustomobject]@{ Subject = 'CN=SignPath Foundation'; Issuer = 'CN=SignPath Issuing CA'; Description = 'OpenPath native host' }
            $signatureReader = {
                param($path)
                [pscustomobject]@{
                    Status        = 'Valid'
                    StatusMessage = 'ok'
                    Subject       = 'CN=SignPath Foundation'
                    Issuer        = 'CN=SignPath Issuing CA'
                    Thumbprint    = 'ABCDEF'
                    Timestamped   = $true
                    Description   = 'OpenPath native host'
                }
            }
            $second = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SignaturePin $pin -SignatureReader $signatureReader -ProcessInvoker $script:HealthyProcess
            $second.Status | Should -Be 'Built'
            $second.BackoffActive | Should -BeFalse
            $second.HostSource | Should -Be 'signed-prebuilt'
        }
    }

    Context 'Artifact catalog and offline staging' {
        It 'Stages runtime support artifacts without any C# native host build input' {
            . $script:CatalogPath
            $artifactNames = @(Get-OpenPathNativeHostArtifactNames)
            $artifactNames | Should -Contain 'OpenPath-NativeHost.ps1'
            $artifactNames | Should -Contain 'OpenPath-NativeHost.cmd'
            $artifactNames | Should -Contain 'NativeHost.Actions.ps1'
            $artifactNames | Should -Not -Contain 'OpenPathNativeHost.cs'
            @(Get-OpenPathNativeHostBuildInputNames).Count | Should -Be 0
            (Test-OpenPathNativeHostBuildInput -Name 'OpenPathNativeHost.cs') | Should -BeFalse
            (Test-OpenPathNativeHostBuildInput -Name 'OpenPath-NativeHost.ps1') | Should -BeFalse

            $sourceRoot = Join-Path $TestDrive 'scripts'
            New-Item -ItemType Directory -Path $sourceRoot -Force | Out-Null
            $roots = @(Get-OpenPathNativeHostArtifactCandidateRoots -SourceRoot $sourceRoot)
            $roots | Should -Contain (Join-Path (Split-Path $sourceRoot -Parent) 'native-host')
        }

        It 'Requires the Rust prebuilt directory in offline and direct-runner staging still keeping tray inputs' {
            $stagingText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\install\Installer.Staging.ps1') -Raw
            $stagingText | Should -Match "Join-Path \`$ScriptDir 'native-host'"
            $stagingText | Should -Match "Join-Path \`$OpenPathRoot 'native-host'"
            $stagingText | Should -Match 'prebuilt\\OpenPath-NativeHost\.exe'
            $stagingText | Should -Match "Join-Path \`$ScriptDir 'tray'"
            $directStagingText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\windows-direct-runtime-staging.ps1') -Raw
            $directStagingText | Should -Match 'windows\\native-host\\prebuilt'
            $directStagingText | Should -Match 'OpenPath-NativeHost\.prebuilt\.json'
            $cleanupText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\install\Installer.Cleanup.ps1') -Raw
            $cleanupText | Should -Match "'native-host'"
            $syncText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\Browser.FirefoxNativeHost.psm1') -Raw
            $syncText | Should -Match 'Test-OpenPathNativeHostBuildInput'
        }
    }

    Context 'Registration contract' {
        It 'Registers the prebuilt host after a health-checked build and keeps the cmd fallback' {
            $moduleText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\Browser.FirefoxNativeHost.psm1') -Raw
            $moduleText | Should -Match 'Build-OpenPathFirefoxNativeHostExecutable'
            $moduleText | Should -Match 'Get-OpenPathNativeHostLaunchPath -NativeRoot \$nativeRoot'
            $moduleText | Should -Match 'path = \$launchPath'
            $moduleText | Should -Match 'Write-OpenPathNativeHostFallbackState'
            $moduleText | Should -Match 'Restricted student users have no native host'
        }

        It 'Removes the prebuilt host artifacts on unregister' {
            $moduleText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\Browser.FirefoxNativeHost.psm1') -Raw
            $moduleText | Should -Match 'Remove-OpenPathNativeHostExecutableArtifacts'
        }
    }

    Context 'Security contracts (B4)' {
        BeforeAll {
            $script:HostSourceText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'rust\crates\openpath-native-host\src\host.rs') -Raw
            $script:PlatformSourceText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'rust\crates\openpath-native-host\src\platform.rs') -Raw
            $script:CoreRuntimeSourceText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'rust\crates\openpath-core\src\runtime_dependency.rs') -Raw
            $script:NotifySourceText = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'rust\crates\openpath-native-host\src\windows_notify.rs') -Raw
            $script:BuildSourceText = Get-Content -LiteralPath $script:BuildModulePath -Raw
        }

        It 'Retires the C# native host source and removes its compilation path' {
            (Test-Path -LiteralPath (Join-Path $script:RepoRoot 'windows\native-host\OpenPathNativeHost.cs')) | Should -BeFalse
            $script:BuildSourceText | Should -Not -Match 'OpenPathNativeHost\.cs'
            $buildStart = $script:BuildSourceText.IndexOf('function Build-OpenPathFirefoxNativeHostExecutable {')
            $buildEnd = $script:BuildSourceText.IndexOf('function Get-OpenPathNativeHostLaunchPath {')
            $buildBody = $script:BuildSourceText.Substring($buildStart, $buildEnd - $buildStart)
            $buildBody | Should -Not -Match 'Invoke-OpenPathNativeHostCompilation'
        }

        It 'Never launches an interpreter from the native host' {
            $all = $script:HostSourceText + "`n" + $script:PlatformSourceText + "`n" + $script:NotifySourceText
            $all | Should -Not -Match 'powershell\.exe'
            $all | Should -Not -Match 'pwsh\.exe'
            $all | Should -Not -Match 'cmd\.exe'
            $script:PlatformSourceText | Should -Match 'schtasks\.exe'
        }

        It 'Invokes schtasks through the absolute system path' {
            $script:PlatformSourceText | Should -Not -Match 'Command::new\("schtasks\.exe"\)'
            $script:PlatformSourceText | Should -Match '\.join\("System32"\)'
            $script:PlatformSourceText | Should -Match '\.join\("schtasks\.exe"\)'
        }

        It 'Uses no dynamic code, runtime reflection or optional assemblies' {
            foreach ($source in @($script:HostSourceText, $script:PlatformSourceText, $script:NotifySourceText)) {
                $source | Should -Not -Match 'Assembly\.Load'
                $source | Should -Not -Match 'Add-Type'
                $source | Should -Not -Match 'System\.Web'
                $source | Should -Not -Match 'System\.Reflection'
            }
        }

        It 'Generates 32-hex request ids and enforces the 1 MiB frame cap' {
            $script:PlatformSourceText | Should -Match 'fn new_request_id_32hex\(\) -> String'
            $script:PlatformSourceText | Should -Match 'first\.len\(\), 32'
            $script:HostSourceText | Should -Match 'const MAX_MESSAGE_BYTES: usize = 1_048_576'
            $runnerText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\internal\CaptivePortal.RecoveryRunner.ps1') -Raw
            $runnerText | Should -Match 'Test-OpenPathRecoveryRequestId'
        }

        It 'Rejects sensitive dependency fields and validates protected, blocked and allowed hosts' {
            $script:CoreRuntimeSourceText | Should -Match 'Sensitive fields are not accepted'
            $script:CoreRuntimeSourceText | Should -Match 'Blocked hosts are not accepted as runtime dependencies'
            $script:CoreRuntimeSourceText | Should -Match 'Protected hosts are not accepted as runtime dependencies'
            $script:CoreRuntimeSourceText | Should -Match 'anchor_protected'
        }

        It 'Forbids unsafe code in openpath-core and allows it only in the Windows pipe notifier' {
            $coreLib = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'rust\crates\openpath-core\src\lib.rs') -Raw
            $hostLib = Get-Content -LiteralPath (Join-Path $script:RepoRoot 'rust\crates\openpath-native-host\src\lib.rs') -Raw
            $coreLib | Should -Match '#!\[forbid\(unsafe_code\)\]'
            $hostLib | Should -Match '#!\[deny\(unsafe_code\)\]'
            $script:NotifySourceText | Should -Match '#\[allow\(unsafe_code\)\]'
            $script:NotifySourceText | Should -Match '// SAFETY:'
        }
    }

    Context 'Integrity and uninstall coverage' {
        It 'Covers the compiled executable in the integrity baseline when present' {
            $integrityPath = Join-Path $PSScriptRoot '..\lib\internal\Common.Integrity.ps1'
            $root = Join-Path $TestDrive ('integrity-' + [guid]::NewGuid().ToString('N'))
            $native = Join-Path $root 'browser-extension\firefox\native'
            New-Item -ItemType Directory -Path $native -Force | Out-Null
            $scriptBlock = [scriptblock]::Create(@"
`$script:OpenPathRoot = '$root'
. '$integrityPath'
@(Get-OpenPathCriticalFiles | Where-Object { `$_ -like '*browser-extension*OpenPath-NativeHost.exe' }).Count
"@)
            Set-Content -LiteralPath (Join-Path $native 'OpenPath-NativeHost.exe') -Value 'MZ' -Encoding ASCII
            (& $scriptBlock) | Should -Be 1
            Remove-Item -LiteralPath (Join-Path $native 'OpenPath-NativeHost.exe') -Force
            (& $scriptBlock) | Should -Be 0
        }

        It 'Uninstalls the prebuilt host artifacts explicitly and no longer lists the C# source' {
            $uninstallText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\Uninstall-OpenPath.ps1') -Raw
            $uninstallText | Should -Match 'OpenPath-NativeHost\.exe'
            $uninstallText | Should -Match 'OpenPath-NativeHost\.prebuilt\.json'
            $uninstallText | Should -Match 'OpenPath-NativeHost\.manifest\.json'
            $uninstallText | Should -Not -Match 'OpenPathNativeHost\.cs'
        }
    }

    Context 'Signed prebuilt host (Phase 8)' {
        BeforeEach {
            . $script:BuildModulePath
            $script:Root = Join-Path $TestDrive ('native-signed-' + [guid]::NewGuid().ToString('N'))
            $script:NativeRoot = Join-Path $script:Root 'browser-extension\firefox\native'
            $script:SignedRoot = Join-Path $script:Root 'native-host\signed'
            New-Item -ItemType Directory -Path $script:NativeRoot, $script:SignedRoot -Force | Out-Null
            $script:Source = Join-Path $script:Root 'source-hash-fixture.txt'
            Set-Content -LiteralPath $script:Source -Value 'fixture source hash material' -Encoding ASCII
            $script:SignedExe = Join-Path $script:SignedRoot 'OpenPath-NativeHost.exe'
            Set-Content -LiteralPath $script:SignedExe -Value 'MZ-signed-executable' -Encoding ASCII
            $script:SignedMetadataPath = Join-Path $script:SignedRoot 'OpenPath-NativeHost.signing.json'
            $script:SignedSha = Get-TestOpenPathSha256 -Path $script:SignedExe
            $script:SourceSha = Get-TestOpenPathSha256 -Path $script:Source
            $script:Pin = [pscustomobject]@{
                Subject     = 'CN=SignPath Foundation'
                Issuer      = 'CN=SignPath Issuing CA'
                Description = 'OpenPath native host'
            }
            $script:GoodSignature = {
                param($path)
                [pscustomobject]@{
                    Status        = 'Valid'
                    StatusMessage = 'ok'
                    Subject       = 'CN=SignPath Foundation'
                    Issuer        = 'CN=SignPath Issuing CA'
                    Thumbprint    = 'ABCDEF'
                    Timestamped   = $true
                    Description   = 'OpenPath native host'
                }
            }
            $script:HealthyProcess = {
                param($executablePath)
                [pscustomobject]@{ Healthy = $true; Version = '9.9.9'; ProtocolVersion = 2; Capabilities = @(); ElapsedMs = 5; Error = '' }
            }
        }

        It 'Fails closed while the publisher pin is empty' {
            $verification = Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha
            $verification.Valid | Should -BeFalse
            $verification.Reason | Should -Be 'signature-pin-not-configured'
        }

        It 'Accepts a coherent signature and rejects every mismatch' {
            $good = Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha -Pin $script:Pin -SignatureReader $script:GoodSignature
            $good.Valid | Should -BeTrue
            $good.Reason | Should -Be 'signature-valid'

            $zeros = ('0' * 64) -join ''
            (Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $zeros -Pin $script:Pin -SignatureReader $script:GoodSignature).Reason | Should -Be 'signed-sha256-mismatch'
            (Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha -Pin $script:Pin -SignatureReader { param($p) [pscustomobject]@{ Status = 'UnknownError'; StatusMessage = 'untrusted root'; Timestamped = $true } }).Reason | Should -Match 'signature-invalid'
            (Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha -Pin $script:Pin -SignatureReader { param($p) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=SignPath Foundation'; Issuer = 'CN=SignPath Issuing CA'; Timestamped = $false } }).Reason | Should -Be 'signature-not-timestamped'
            (Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha -Pin $script:Pin -SignatureReader { param($p) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=Someone Else'; Issuer = 'CN=SignPath Issuing CA'; Timestamped = $true } }).Reason | Should -Be 'signature-subject-mismatch'
            (Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha -Pin $script:Pin -SignatureReader { param($p) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=SignPath Foundation'; Issuer = 'CN=Other CA'; Timestamped = $true } }).Reason | Should -Be 'signature-issuer-mismatch'
            (Test-OpenPathNativeHostSignedExecutable -ExecutablePath $script:SignedExe -ExpectedSha256 $script:SignedSha -Pin $script:Pin -SignatureReader { param($p) [pscustomobject]@{ Status = 'Valid'; Subject = 'CN=SignPath Foundation'; Issuer = 'CN=SignPath Issuing CA'; Timestamped = $true; Description = 'Something else' } }).Reason | Should -Be 'signature-description-mismatch'
        }

        It 'Anchors the signed candidate on the payload manifest and installs it without compiling' {
            $manifestPath = Join-Path $script:Root 'payload-manifest.json'
            [ordered]@{
                schemaVersion = 1
                nativeHostSigned = $true
                nativeHostSourceSha256 = $script:SourceSha
                payloads = @(@{ path = 'native-host/signed/OpenPath-NativeHost.exe'; sha256 = $script:SignedSha })
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding UTF8
            @{ sourceSha256 = $script:SourceSha; executableSha256 = $script:SignedSha; signerSubject = 'CN=SignPath Foundation'; signerIssuer = 'CN=SignPath Issuing CA' } |
                ConvertTo-Json | Set-Content -LiteralPath $script:SignedMetadataPath -Encoding UTF8

            $compileTracker = [pscustomobject]@{ Calls = 0 }
            $neverCompiler = {
                param($sourcePath, $outputPath)
                $compileTracker.Calls = $compileTracker.Calls + 1
                [pscustomobject]@{ ExitCode = 1; Output = 'compilation must not run' }
            }.GetNewClosure()

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SourcePath $script:Source -PayloadManifestPath $manifestPath -SignaturePin $script:Pin -SignatureReader $script:GoodSignature -CompilerInvoker $neverCompiler -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Built'
            $result.HostSource | Should -Be 'signed-prebuilt'
            $result.BuiltNow | Should -BeTrue
            $compileTracker.Calls | Should -Be 0
            $manifest = Get-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
            $manifest.hostSource | Should -Be 'signed-prebuilt'
            $manifest.signerSubject | Should -Be 'CN=SignPath Foundation'
            $manifest.anchorSource | Should -Be 'payload-manifest'
            $manifest.sourceSha256 | Should -Be $script:SourceSha
        }

        It 'Prefers a valid signed candidate over the Rust prebuilt' {
            $prebuiltRoot = Join-Path $script:Root 'native-host\prebuilt'
            Write-TestOpenPathPrebuilt -PrebuiltRoot $prebuiltRoot -ExecutableContent 'MZ-rust-prebuilt' -SourceSha $script:SourceSha | Out-Null
            @{ sourceSha256 = $script:SourceSha; executableSha256 = $script:SignedSha } |
                ConvertTo-Json | Set-Content -LiteralPath $script:SignedMetadataPath -Encoding UTF8
            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SourcePath $script:Source -SignaturePin $script:Pin -SignatureReader $script:GoodSignature -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Built'
            $result.HostSource | Should -Be 'signed-prebuilt'
        }

        It 'Rejects a signed candidate missing from the payload manifest and falls back without compiling' {
            @{ schemaVersion = 1; nativeHostSigned = $false; payloads = @() } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $script:Root 'payload-manifest.json') -Encoding UTF8
            @{ sourceSha256 = $script:SourceSha; executableSha256 = $script:SignedSha } |
                ConvertTo-Json | Set-Content -LiteralPath $script:SignedMetadataPath -Encoding UTF8
            $compileTracker = [pscustomobject]@{ Calls = 0 }
            $goodCompiler = {
                param($sourcePath, $outputPath)
                $compileTracker.Calls = $compileTracker.Calls + 1
                Set-Content -LiteralPath $outputPath -Value 'MZ-compiled' -Encoding ASCII
                [pscustomobject]@{ ExitCode = 0; Output = '' }
            }.GetNewClosure()

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SourcePath $script:Source -SignaturePin $script:Pin -SignatureReader $script:GoodSignature -CompilerInvoker $goodCompiler -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.SignatureRejectedReason | Should -Be 'signed-candidate-not-declared'
            $compileTracker.Calls | Should -Be 0
            (Test-Path -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.exe')) | Should -BeFalse
        }

        It 'A valid signed candidate bypasses the failure backoff' {
            @{ status = 'HealthCheckFailed'; error = 'fixture'; sourceSha256 = $script:SourceSha; attempts = 1; attemptedAt = (Get-Date).ToUniversalTime().ToString('o') } |
                ConvertTo-Json | Set-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.build.json') -Encoding UTF8
            @{ sourceSha256 = $script:SourceSha; executableSha256 = $script:SignedSha } |
                ConvertTo-Json | Set-Content -LiteralPath $script:SignedMetadataPath -Encoding UTF8
            $compileTracker = [pscustomobject]@{ Calls = 0 }
            $neverCompiler = {
                param($sourcePath, $outputPath)
                $compileTracker.Calls = $compileTracker.Calls + 1
                [pscustomobject]@{ ExitCode = 1; Output = 'compilation must not run' }
            }.GetNewClosure()

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SourcePath $script:Source -SignaturePin $script:Pin -SignatureReader $script:GoodSignature -CompilerInvoker $neverCompiler -ProcessInvoker $script:HealthyProcess
            $result.BackoffActive | Should -BeFalse
            $result.Status | Should -Be 'Built'
            $result.HostSource | Should -Be 'signed-prebuilt'
            $compileTracker.Calls | Should -Be 0
        }

        It 'Records the rejected signature reason when falling back without compiling' {
            $zeros = ('0' * 64) -join ''
            @{ sourceSha256 = $script:SourceSha; executableSha256 = $zeros } |
                ConvertTo-Json | Set-Content -LiteralPath $script:SignedMetadataPath -Encoding UTF8

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SourcePath $script:Source -SignaturePin $script:Pin -SignatureReader $script:GoodSignature -ProcessInvoker $script:HealthyProcess
            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Be 'signed-sha256-mismatch'
            $result.SignatureRejectedReason | Should -Be 'signed-sha256-mismatch'
            $diagnostics = Get-Content -LiteralPath (Join-Path $script:NativeRoot 'OpenPath-NativeHost.build.json') -Raw | ConvertFrom-Json
            $diagnostics.signatureRejectedReason | Should -Be 'signed-sha256-mismatch'
        }

        It 'Rejects an executable signed by an untrusted self-signed certificate and falls back (Windows only)' {
            if ([System.Environment]::OSVersion.Platform -ne 'Win32NT') { return }
            $compilerPath = Get-OpenPathNativeHostCompilerPath
            if (-not $compilerPath) { Set-ItResult -Skipped -Because 'the in-box csc.exe is not available'; return }
            $certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject 'CN=OpenPath Test Signer' -CertStoreLocation 'Cert:\CurrentUser\My'
            try {
                $controlSource = Join-Path $script:Root 'self-signed-control.cs'
                Set-Content -LiteralPath $controlSource -Value 'public static class OpenPathSignedTest { public static void Main() { } }' -Encoding ASCII
                $selfSignedPath = Join-Path $script:Root 'self-signed-candidate.exe'
                $compile = Invoke-OpenPathNativeHostCompilation -SourcePath $controlSource -OutputPath $selfSignedPath -CompilerPath $compilerPath
                $compile.Success | Should -BeTrue -Because "test fixture compilation failed: $($compile.Output)"
                $signResult = Set-AuthenticodeSignature -LiteralPath $selfSignedPath -Certificate $certificate -HashAlgorithm SHA256
                $signResult.Status | Should -Not -Be 'NotSigned' -Because "Set-AuthenticodeSignature: $($signResult.Status) $($signResult.StatusMessage)"
                $signatureAfterSign = Get-AuthenticodeSignature -LiteralPath $selfSignedPath
                $signatureAfterSign.SignatureType | Should -Be 'Authenticode' -Because "the fixture must carry an embedded signature, got SignatureType=$($signatureAfterSign.SignatureType) Status=$($signatureAfterSign.Status)"
                $selfSignedSha = Get-TestOpenPathSha256 -Path $selfSignedPath
                $selfSignedPin = [pscustomobject]@{ Subject = 'CN=OpenPath Test Signer'; Issuer = [string]$certificate.Issuer; Description = '' }
                $verification = Test-OpenPathNativeHostSignedExecutable -ExecutablePath $selfSignedPath -ExpectedSha256 $selfSignedSha -Pin $selfSignedPin
                $verification.Valid | Should -BeFalse
                $verification.Reason | Should -Match 'signature-invalid'

                Copy-Item -LiteralPath $selfSignedPath -Destination $script:SignedExe -Force
                $stagedSha = Get-TestOpenPathSha256 -Path $script:SignedExe
                @{ sourceSha256 = $script:SourceSha; executableSha256 = $stagedSha } |
                    ConvertTo-Json | Set-Content -LiteralPath $script:SignedMetadataPath -Encoding UTF8
                $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -SourcePath $script:Source -SignaturePin $selfSignedPin -ProcessInvoker $script:HealthyProcess
                $result.Status | Should -Be 'Fallback'
                $result.SignatureRejectedReason | Should -Match 'signature-invalid'
            }
            finally {
                Remove-Item -LiteralPath $certificate.PSPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'Hash without Get-FileHash (Phase 8c)' {
        It 'Builds and reports healthy in a child session where Get-FileHash is not recognized' {
            $childRoot = Join-Path $TestDrive ('native-hash-child-' + [guid]::NewGuid().ToString('N'))
            $childNative = Join-Path $childRoot 'browser-extension\firefox\native'
            $childPrebuilt = Join-Path $childRoot 'native-host\prebuilt'
            New-Item -ItemType Directory -Path $childNative, $childPrebuilt -Force | Out-Null
            Write-TestOpenPathPrebuilt -PrebuiltRoot $childPrebuilt -SourceSha ('d' * 64) | Out-Null
            $buildPath = (Resolve-Path $script:BuildModulePath).Path
            $nativeHostModulePath = (Resolve-Path (Join-Path $PSScriptRoot '..\lib\Browser.FirefoxNativeHost.psm1')).Path
            $childScript = @"
function global:Get-FileHash { throw [System.Management.Automation.CommandNotFoundException]::new('The term Get-FileHash is not recognized as the name of a cmdlet, function, script file, or operable program.') }
. '$buildPath'
`$process = { param(`$executablePath, `$timeoutSeconds) [pscustomobject]@{ Healthy = `$true; Version = '9.9.9'; ProtocolVersion = 2; Capabilities = @(); ElapsedMs = 5; Error = '' } }
`$result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot '$childNative' -OpenPathRoot '$childRoot' -ProcessInvoker `$process
Import-Module '$nativeHostModulePath' -Force -Global -ErrorAction Stop
`$registered = Join-Path '$childNative' 'whitelist_native_host.json'
[ordered]@{ path = (Join-Path '$childNative' 'OpenPath-NativeHost.exe') } | ConvertTo-Json | Set-Content -LiteralPath `$registered -Encoding UTF8
`$health = Get-OpenPathFirefoxNativeHostCompiledHealth -Config ([pscustomobject]@{ enableNonAdminAppControl = `$true }) -NativeRoot '$childNative' -OpenPathRoot '$childRoot' -ManifestPath `$registered
[ordered]@{
  commandType     = [string](Get-Command Get-FileHash).CommandType
  status          = [string]`$result.Status
  hostSource      = [string]`$result.HostSource
  error           = [string]`$result.Error
  compiledHealthy = [bool]`$health.CompiledHealthy
  usesCompiled    = [bool]`$health.UsesCompiledHost
} | ConvertTo-Json -Compress
"@
            $shellExe = if (Get-Command -Name 'powershell.exe' -ErrorAction SilentlyContinue) { 'powershell.exe' } else { 'pwsh' }
            $output = @(& $shellExe -NoProfile -Command $childScript 2>&1)
            $jsonLine = $output | Where-Object { $_ -match '^\{' } | Select-Object -Last 1
            $child = $jsonLine | ConvertFrom-Json

            $child.commandType | Should -Be 'Function'
            $child.status | Should -BeIn @('Built', 'BuildSkipped')
            $child.hostSource | Should -Be 'rust-prebuilt'
            $child.error | Should -Be ''
            $child.compiledHealthy | Should -BeTrue
            $child.usesCompiled | Should -BeTrue
        }
    }

    Context 'Health ping diagnosis (Phase 8d D2)' {
        BeforeEach {
            . $script:BuildModulePath
            $script:Root = Join-Path $TestDrive ('native-ping-' + [guid]::NewGuid().ToString('N'))
            $script:NativeRoot = Join-Path $script:Root 'native'
            $script:PrebuiltRoot = Join-Path $script:Root 'native-host\prebuilt'
            New-Item -ItemType Directory -Path $script:NativeRoot, $script:PrebuiltRoot -Force | Out-Null
            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:PrebuiltRoot | Out-Null
            $script:DiagnosticsPath = Join-Path $script:NativeRoot 'OpenPath-NativeHost.build.json'
        }

        BeforeAll {
            $script:PingFixtureRoot = Join-Path $TestDrive ('ping-fixtures-' + [guid]::NewGuid().ToString('N'))
            $script:PingFixtures = @{}
            $script:PingFixtureSkipReason = 'requires Windows and the in-box .NET Framework compiler'
            if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
                . $script:BuildModulePath
                $compilerPath = Get-OpenPathNativeHostCompilerPath
                if ($compilerPath) {
                    New-Item -ItemType Directory -Path $script:PingFixtureRoot -Force | Out-Null
                    $sources = @{
                        exit  = @'
using System;
public static class OpenPathPingExitFixture {
    public static int Main() {
        Console.Error.WriteLine("fixture-exit-stderr: the host refused to start");
        return 3;
    }
}
'@
                        hang  = @'
using System;
public static class OpenPathPingHangFixture {
    public static int Main() {
        System.Threading.Thread.Sleep(120000);
        return 0;
    }
}
'@
                        noisy = @'
using System;
public static class OpenPathPingNoisyFixture {
    private static void ReadFull(System.IO.Stream stream, byte[] buffer, int count) {
        int offset = 0;
        while (offset < count) {
            int read = stream.Read(buffer, offset, count - offset);
            if (read <= 0) { throw new System.IO.EndOfStreamException(); }
            offset += read;
        }
    }
    public static int Main() {
        var junk = new string('n', 1024);
        for (int i = 0; i < 64; i++) { Console.Error.WriteLine(junk); }
        var stdin = Console.OpenStandardInput();
        var lengthBytes = new byte[4];
        ReadFull(stdin, lengthBytes, 4);
        var length = BitConverter.ToInt32(lengthBytes, 0);
        var body = new byte[length];
        ReadFull(stdin, body, length);
        var payload = System.Text.Encoding.UTF8.GetBytes("{\"success\":true,\"message\":\"pong\",\"protocolVersion\":2,\"version\":\"9.9.9\",\"capabilities\":[]}");
        var stdout = Console.OpenStandardOutput();
        stdout.Write(BitConverter.GetBytes(payload.Length), 0, 4);
        stdout.Write(payload, 0, payload.Length);
        stdout.Flush();
        return 0;
    }
}
'@
                    }
                    $fixtureErrors = @()
                    foreach ($fixtureName in @($sources.Keys)) {
                        $fixtureSource = Join-Path $script:PingFixtureRoot "$fixtureName.cs"
                        $fixtureExe = Join-Path $script:PingFixtureRoot "$fixtureName.exe"
                        Set-Content -LiteralPath $fixtureSource -Value $sources[$fixtureName] -Encoding ASCII
                        $fixtureCompile = Invoke-OpenPathNativeHostCompilation -SourcePath $fixtureSource -OutputPath $fixtureExe -CompilerPath $compilerPath
                        if ($fixtureCompile.Success) { $script:PingFixtures[$fixtureName] = $fixtureExe }
                        else { $fixtureErrors += "${fixtureName}: $($fixtureCompile.Output)" }
                    }
                    if ($fixtureErrors.Count -gt 0) { $script:PingFixtureSkipReason = "fixture compilation failed: $($fixtureErrors -join ' | ')" }
                }
                else {
                    $script:PingFixtureSkipReason = 'the in-box csc.exe is not available'
                }
            }
        }

        It 'Stores the last two ping attempts with their literal diagnosis in build.json' {
            $queue = New-Object System.Collections.ArrayList
            $null = $queue.Add([pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 20050; Error = 'health-check-timeout'; StartMs = 1000; Pid = 41; HasExited = $false; ExitCode = $null; CpuMs = 12; Stderr = 'stderr first' })
            $null = $queue.Add([pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 340; Error = 'health-check-exited'; StartMs = 21000; Pid = 42; HasExited = $true; ExitCode = 3; CpuMs = 5; Stderr = 'stderr second' })
            $process = {
                param($executablePath, $timeoutSeconds)
                $record = $queue[0]
                $queue.RemoveAt(0)
                $record
            }.GetNewClosure()

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $process

            $result.Status | Should -Be 'Fallback'
            $diagnostics = Get-Content -LiteralPath $script:DiagnosticsPath -Raw | ConvertFrom-Json
            @($diagnostics.lastPings).Count | Should -Be 2
            $diagnostics.lastPings[0].attempt | Should -Be 1
            $diagnostics.lastPings[0].error | Should -Be 'health-check-timeout'
            $diagnostics.lastPings[0].pid | Should -Be 41
            $diagnostics.lastPings[0].elapsedMs | Should -Be 20050
            $diagnostics.lastPings[0].stderr | Should -Be 'stderr first'
            $diagnostics.lastPings[1].attempt | Should -Be 2
            $diagnostics.lastPings[1].error | Should -Be 'health-check-exited'
            $diagnostics.lastPings[1].exitCode | Should -Be 3
            $diagnostics.lastPings[1].cpuMs | Should -Be 5
            $diagnostics.pingAttempts | Should -Be 2
        }

        It 'Captures the parent stdin code page and preamble on every ping (Phase 8e E0.1)' {
            $health = Test-OpenPathNativeHostExecutable -ExecutablePath (Join-Path $script:NativeRoot 'missing.exe')
            $health.StdinCodePage | Should -Be ([int][Console]::InputEncoding.CodePage)
            $expectedPreamble = ''
            $preamble = [byte[]][Console]::InputEncoding.GetPreamble()
            if ($preamble.Length -gt 0) { $expectedPreamble = (@($preamble | ForEach-Object { $_.ToString('x2') }) -join '') }
            $health.StdinPreambleBytes | Should -Be $expectedPreamble
        }

        It 'Persists the stdin code page and preamble bytes on every lastPings record (Phase 8e E0.1)' {
            $queue = New-Object System.Collections.ArrayList
            $null = $queue.Add([pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 20050; Error = 'health-check-timeout'; StartMs = 1000; Pid = 41; HasExited = $false; ExitCode = $null; CpuMs = 12; Stderr = ''; StdinCodePage = 65001; StdinPreambleBytes = 'efbbbf' })
            $null = $queue.Add([pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 340; Error = 'health-check-exited'; StartMs = 21000; Pid = 42; HasExited = $true; ExitCode = 0; CpuMs = 5; Stderr = ''; StdinCodePage = 437; StdinPreambleBytes = '' })
            $process = {
                param($executablePath, $timeoutSeconds)
                $record = $queue[0]
                $queue.RemoveAt(0)
                $record
            }.GetNewClosure()

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:NativeRoot -OpenPathRoot $script:Root -ProcessInvoker $process

            $result.Status | Should -Be 'Fallback'
            $diagnostics = Get-Content -LiteralPath $script:DiagnosticsPath -Raw | ConvertFrom-Json
            @($diagnostics.lastPings).Count | Should -Be 2
            $diagnostics.lastPings[0].stdinCodePage | Should -Be 65001
            $diagnostics.lastPings[0].stdinPreambleBytes | Should -Be 'efbbbf'
            $diagnostics.lastPings[1].stdinCodePage | Should -Be 437
            $diagnostics.lastPings[1].stdinPreambleBytes | Should -Be ''
        }

        It 'Logs one WARN line per failed ping with its diagnosis' {
            $script:PingLogLines = New-Object System.Collections.ArrayList
            function global:Write-OpenPathLog {
                param([Parameter(Mandatory = $true)][string]$Message, [string]$Level = 'INFO')
                $null = $script:PingLogLines.Add("$Level $Message")
            }
            try {
                $health = Test-OpenPathNativeHostExecutableWithRetry -ExecutablePath (Join-Path $script:NativeRoot 'missing.exe') -ProcessInvoker {
                    param($executablePath, $timeoutSeconds)
                    [pscustomobject]@{ Healthy = $false; Version = ''; ProtocolVersion = 0; Capabilities = @(); ElapsedMs = 20050; Error = 'health-check-timeout'; StartMs = 100; Pid = 7; HasExited = $false; ExitCode = $null; CpuMs = 1; Stderr = 'x'; StdinCodePage = 65001; StdinPreambleBytes = 'efbbbf' }
                }
                $health.Healthy | Should -BeFalse
                @($script:PingLogLines | Where-Object { $_ -match 'health ping failed' }).Count | Should -Be 2
                ($script:PingLogLines -join "`n") | Should -Match 'attempt=1'
                ($script:PingLogLines -join "`n") | Should -Match 'attempt=2'
                ($script:PingLogLines -join "`n") | Should -Match 'health-check-timeout'
                ($script:PingLogLines -join "`n") | Should -Match 'stdinCodePage=65001'
                ($script:PingLogLines -join "`n") | Should -Match "stdinPreambleBytes='efbbbf'"
            }
            finally {
                Remove-Item Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            }
        }

        It 'Stops at stdout EOF and reports health-check-exited with the exit code (Windows only)' {
            if (-not $script:PingFixtures.ContainsKey('exit')) { Set-ItResult -Skipped -Because $script:PingFixtureSkipReason; return }
            $health = Test-OpenPathNativeHostExecutable -ExecutablePath $script:PingFixtures['exit'] -TimeoutSeconds 20
            $health.Error | Should -Be 'health-check-exited'
            $health.ExitCode | Should -Be 3
            $health.HasExited | Should -BeTrue
            $health.Stderr | Should -Match 'fixture-exit-stderr'
            $health.ElapsedMs | Should -BeLessThan 5000
            $health.Pid | Should -BeGreaterThan 0
            $health.StartMs | Should -BeGreaterThan 0
            ($health.CpuMs -ge 0) | Should -BeTrue
        }

        It 'Keeps the exit diagnosis when the host exits before the ping is written' {
            if ([System.Environment]::OSVersion.Platform -eq 'Win32NT') {
                if (-not $script:PingFixtures.ContainsKey('exit')) { Set-ItResult -Skipped -Because $script:PingFixtureSkipReason; return }
                $fixture = $script:PingFixtures['exit']
            }
            else {
                $fixture = Join-Path $script:Root 'exit-fixture'
                [System.IO.File]::WriteAllText($fixture, "#!/bin/sh`necho 'fixture-exit-stderr: the host refused to start' >&2`nexit 3`n")
                & chmod +x $fixture
            }
            # Holds the ping back until the host is gone: the order that a fast exit hits by chance.
            $breakpoint = Set-PSBreakpoint -Variable messageBytes -Mode Write -Action { $null = $process.WaitForExit(10000) }
            try { $health = Test-OpenPathNativeHostExecutable -ExecutablePath $fixture -TimeoutSeconds 20 }
            finally { $breakpoint | Remove-PSBreakpoint }

            $breakpoint.HitCount | Should -BeGreaterThan 0
            $health.Error | Should -Be 'health-check-exited'
            $health.ExitCode | Should -Be 3
            $health.HasExited | Should -BeTrue
            $health.Stderr | Should -Match 'fixture-exit-stderr'
            $health.StartMs | Should -BeGreaterThan 0
        }

        It 'Reports health-check-timeout with the still-running process and its CPU (Windows only)' {
            if (-not $script:PingFixtures.ContainsKey('hang')) { Set-ItResult -Skipped -Because $script:PingFixtureSkipReason; return }
            $health = Test-OpenPathNativeHostExecutable -ExecutablePath $script:PingFixtures['hang'] -TimeoutSeconds 2
            $health.Error | Should -Be 'health-check-timeout'
            $health.HasExited | Should -BeFalse
            $health.Pid | Should -BeGreaterThan 0
            ($health.CpuMs -ge 0) | Should -BeTrue
            $health.ElapsedMs | Should -BeGreaterThan 1500
        }

        It 'Drains a noisy stderr pipe so the host still answers pong (Windows only)' {
            if (-not $script:PingFixtures.ContainsKey('noisy')) { Set-ItResult -Skipped -Because $script:PingFixtureSkipReason; return }
            $health = Test-OpenPathNativeHostExecutable -ExecutablePath $script:PingFixtures['noisy'] -TimeoutSeconds 20
            $health.Healthy | Should -BeTrue
            ($health.Stderr.Length -le 2048) | Should -BeTrue
        }
    }

    Context 'Running-host executable swap (A-ok-2)' {
        BeforeEach {
            . $script:BuildModulePath
            $script:SwapRoot = Join-Path $TestDrive ('native-swap-' + [guid]::NewGuid().ToString('N'))
            $script:SwapNative = Join-Path $script:SwapRoot 'browser-extension\firefox\native'
            $script:SwapPrebuilt = Join-Path $script:SwapRoot 'native-host\prebuilt'
            New-Item -ItemType Directory -Path $script:SwapNative, $script:SwapPrebuilt -Force | Out-Null
            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:SwapPrebuilt -SourceSha ('a' * 64) | Out-Null
            $script:SwapHealthyProcess = {
                param($executablePath)
                [pscustomobject]@{ Healthy = $true; Version = '9.9.9'; ProtocolVersion = 2; Capabilities = @(); ElapsedMs = 12; Error = '' }
            }
        }

        It 'Swaps in the new executable while the previous one is running (Windows only)' {
            if ([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
                Set-ItResult -Skipped -Because 'requires a real Windows executable image locked by a running process'
                return
            }
            $executablePath = Join-Path $script:SwapNative 'OpenPath-NativeHost.exe'
            $manifestPath = Join-Path $script:SwapNative 'OpenPath-NativeHost.manifest.json'
            Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ProcessInvoker $script:SwapHealthyProcess | Out-Null

            Copy-Item -LiteralPath $env:ComSpec -Destination $executablePath -Force
            $previousHash = Get-TestOpenPathSha256 -Path $executablePath
            $running = Start-Process -FilePath $executablePath -ArgumentList '/c', 'ping -n 120 127.0.0.1 > nul' -PassThru -WindowStyle Hidden
            try {
                $running.Refresh()
                $running.HasExited | Should -BeFalse
                Write-TestOpenPathPrebuilt -PrebuiltRoot $script:SwapPrebuilt -ExecutableContent 'MZ-prebuilt-updated' -SourceSha ('b' * 64) | Out-Null
                $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ProcessInvoker $script:SwapHealthyProcess

                $result.Status | Should -Be 'Built'
                $result.BuiltNow | Should -BeTrue
                $result.HostSource | Should -Be 'rust-prebuilt'
                (Test-Path -LiteralPath $executablePath -PathType Leaf) | Should -BeTrue
                (Get-TestOpenPathSha256 -Path $executablePath) | Should -Be $result.ExecutableSha256
                $result.ExecutableSha256 | Should -Not -Be $previousHash
                $running.Refresh()
                $running.HasExited | Should -BeFalse
                $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
                $manifest.executable | Should -Be 'OpenPath-NativeHost.exe'
                $manifest.executableSha256 | Should -Be $result.ExecutableSha256
                @(Get-ChildItem -LiteralPath $script:SwapNative -Filter 'OpenPath-NativeHost.exe.*.old' -File).Count | Should -Be 1
            }
            finally {
                if ($running -and -not $running.HasExited) { Stop-Process -Id $running.Id -Force -ErrorAction SilentlyContinue }
            }
        }

        It 'Restores the previous executable when the second move fails' {
            $executablePath = Join-Path $script:SwapNative 'OpenPath-NativeHost.exe'
            $temporaryPath = Join-Path $script:SwapNative 'OpenPath-NativeHost.exe.fixture.tmp'
            Set-Content -LiteralPath $executablePath -Value 'previous-executable' -Encoding ASCII
            Set-Content -LiteralPath $temporaryPath -Value 'new-executable' -Encoding ASCII
            $moveState = [pscustomobject]@{ Calls = 0 }
            $moveInvoker = {
                param($from, $to)
                $moveState.Calls = $moveState.Calls + 1
                if ($moveState.Calls -eq 2) { throw 'fixture: the second move failed' }
                Move-Item -LiteralPath $from -Destination $to -Force
            }.GetNewClosure()

            { Move-OpenPathNativeHostExecutableIntoPlace -TemporaryExecutable $temporaryPath -ExecutablePath $executablePath -MoveInvoker $moveInvoker } |
                Should -Throw '*fixture: the second move failed*'

            (Get-Content -LiteralPath $executablePath -Raw).Trim() | Should -Be 'previous-executable'
            (Test-Path -LiteralPath $temporaryPath -PathType Leaf) | Should -BeTrue
            @(Get-ChildItem -LiteralPath $script:SwapNative -Filter 'OpenPath-NativeHost.exe.*.old' -File).Count | Should -Be 0
        }

        It 'Keeps the previous executable and manifest when the build swap fails' {
            $executablePath = Join-Path $script:SwapNative 'OpenPath-NativeHost.exe'
            $manifestPath = Join-Path $script:SwapNative 'OpenPath-NativeHost.manifest.json'
            Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ProcessInvoker $script:SwapHealthyProcess | Out-Null
            $previousHash = Get-TestOpenPathSha256 -Path $executablePath
            $previousManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            Write-TestOpenPathPrebuilt -PrebuiltRoot $script:SwapPrebuilt -ExecutableContent 'MZ-prebuilt-for-failing-swap' -SourceSha ('b' * 64) | Out-Null
            $moveState = [pscustomobject]@{ Calls = 0 }
            $moveInvoker = {
                param($from, $to)
                $moveState.Calls = $moveState.Calls + 1
                if ($moveState.Calls -eq 2) { throw 'fixture: the second move failed' }
                Move-Item -LiteralPath $from -Destination $to -Force
            }.GetNewClosure()

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ProcessInvoker $script:SwapHealthyProcess -MoveInvoker $moveInvoker

            $result.Status | Should -Be 'Fallback'
            $result.Error | Should -Match 'fixture: the second move failed'
            $result.ExecutablePath | Should -Be $executablePath
            (Test-Path -LiteralPath $executablePath -PathType Leaf) | Should -BeTrue
            (Get-TestOpenPathSha256 -Path $executablePath) | Should -Be $previousHash
            $failedManifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
            $failedManifest.sourceSha256 | Should -Be $previousManifest.sourceSha256
            $failedManifest.executableSha256 | Should -Be $previousHash
            ((Get-Content -LiteralPath (Join-Path $script:SwapNative 'OpenPath-NativeHost.build.json') -Raw | ConvertFrom-Json).status) | Should -Be 'Failed'
        }

        It 'Rebuilds and clears a retired executable left between the two moves' {
            $executablePath = Join-Path $script:SwapNative 'OpenPath-NativeHost.exe'
            $retiredPath = "$executablePath.$([guid]::NewGuid().ToString('N')).old"
            Set-Content -LiteralPath $retiredPath -Value 'previous-executable' -Encoding ASCII
            (Test-Path -LiteralPath $executablePath) | Should -BeFalse

            $result = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ProcessInvoker $script:SwapHealthyProcess

            $result.Status | Should -Be 'Built'
            (Test-Path -LiteralPath $executablePath -PathType Leaf) | Should -BeTrue
            (Test-Path -LiteralPath $retiredPath) | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:SwapNative -Filter 'OpenPath-NativeHost.exe.*.old' -File).Count | Should -Be 0
        }

        It 'Removes retired executables at the start of an ensure even when the build is skipped' {
            Import-Module (Join-Path $PSScriptRoot '..\lib\Browser.FirefoxNativeHost.psm1') -Force -Global -ErrorAction Stop
            $executablePath = Join-Path $script:SwapNative 'OpenPath-NativeHost.exe'
            $manifestPath = Join-Path $script:SwapNative 'whitelist_native_host.json'
            $first = Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ManifestPath $manifestPath -ProcessInvoker $script:SwapHealthyProcess
            $first.Status | Should -Be 'Built'
            $retiredPath = "$executablePath.$([guid]::NewGuid().ToString('N')).old"
            Set-Content -LiteralPath $retiredPath -Value 'fingerprint of the previous build' -Encoding ASCII

            $second = Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:SwapNative -OpenPathRoot $script:SwapRoot -ManifestPath $manifestPath -ProcessInvoker $script:SwapHealthyProcess

            $second.Status | Should -Be 'BuildSkipped'
            (Test-Path -LiteralPath $retiredPath) | Should -BeFalse
            @(Get-ChildItem -LiteralPath $script:SwapNative -Filter 'OpenPath-NativeHost.exe.*.old' -File).Count | Should -Be 0
        }

        It 'Does not add retired executables to the integrity critical files' {
            $integrityPath = Join-Path $PSScriptRoot '..\lib\internal\Common.Integrity.ps1'
            $root = Join-Path $TestDrive ('integrity-old-' + [guid]::NewGuid().ToString('N'))
            $native = Join-Path $root 'browser-extension\firefox\native'
            New-Item -ItemType Directory -Path $native -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $native 'OpenPath-NativeHost.exe') -Value 'MZ' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $native 'OpenPath-NativeHost.exe.fixture.old') -Value 'MZ' -Encoding ASCII
            $scriptBlock = [scriptblock]::Create(@"
`$script:OpenPathRoot = '$root'
. '$integrityPath'
@(Get-OpenPathCriticalFiles | Where-Object { `$_ -like '*OpenPath-NativeHost.exe*' })
"@)
            $critical = @(& $scriptBlock)
            $critical.Count | Should -Be 1
            (Split-Path -Leaf $critical[0]) | Should -Be 'OpenPath-NativeHost.exe'
        }

        It 'Uses one shared swap helper for the signed and rust prebuilt paths' {
            $moduleText = Get-Content -LiteralPath $script:BuildModulePath -Raw
            ([regex]::Matches($moduleText, 'Move-OpenPathNativeHostExecutableIntoPlace -TemporaryExecutable \$temporaryExecutable -ExecutablePath \$executablePath')).Count | Should -Be 2
            ([regex]::Matches($moduleText, 'Move-Item -LiteralPath \$temporaryExecutable -Destination \$executablePath -Force')).Count | Should -Be 0
        }
    }

    Context 'H1 stdin preamble probe (Phase 8e E0.2)' {
        It 'Answers without a preamble and discards one UTF-8 preamble before the first frame (Windows only)' {
            if ([System.Environment]::OSVersion.Platform -ne 'Win32NT') {
                Set-ItResult -Skipped -Because 'requires Windows, Windows PowerShell 5.1 and the Rust prebuilt native host'
                return
            }
            . $script:BuildModulePath
            $realExecutable = Join-Path $script:RepoRoot 'windows\native-host\prebuilt\OpenPath-NativeHost.exe'
            if (-not (Test-Path -LiteralPath $realExecutable -PathType Leaf)) {
                Set-ItResult -Skipped -Because 'the Rust prebuilt native host is not available'
                return
            }
            $probePath = Join-Path $script:RepoRoot 'tests\e2e\ci\probe-native-host-preamble.ps1'
            (Test-Path -LiteralPath $probePath -PathType Leaf) | Should -BeTrue -Because "probe=$probePath repo=$($script:RepoRoot)"

            $probeRoot = Join-Path $TestDrive ('h1-preamble-' + [guid]::NewGuid().ToString('N'))
            $probeOut = Join-Path $probeRoot 'probe.json'
            $probeError = ''
            try {
                $probeOutput = @(& $probePath -ExecutablePath $realExecutable -PingModulePath $script:BuildModulePath -WorkDir $probeRoot -JsonOut $probeOut 2>&1)
            }
            catch {
                $probeError = [string]$_
                $probeOutput = @($probeError)
            }
            (Test-Path -LiteralPath $probeOut -PathType Leaf) | Should -BeTrue -Because "probeError=$probeError output=$((($probeOutput | Out-String).Trim()))"
            $probe = Get-Content -LiteralPath $probeOut -Raw | ConvertFrom-Json

            $probe.control.healthy | Should -BeTrue
            $probe.control.protocolVersion -ge 2 | Should -BeTrue
            $probe.control.stdinPreambleBytes | Should -Be ''

            $probe.withPreamble.healthy | Should -BeTrue -Because ("$($probe.withPreamble.error) exitCode=$($probe.withPreamble.exitCode)")
            $probe.withPreamble.encodingError | Should -Be ''
            $probe.withPreamble.stdinCodePage | Should -Be 65001
            $probe.withPreamble.stdinPreambleBytes | Should -Be 'efbbbf'
            @($probe.hostStopLines | Where-Object { $_ -match 'invalid-frame-length' }).Count | Should -Be 0
        }
    }
}
