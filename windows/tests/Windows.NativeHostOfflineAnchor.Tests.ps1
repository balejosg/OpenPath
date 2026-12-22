# Offline-installed PCs keep payload-manifest.json as the native-host trust
# anchor. Verified agent self-updates replace native-host\prebuilt\* but used to
# leave that anchor stale, so the newer prebuilt was rejected forever.

Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

Describe 'Native host payload anchor after verified self-update' {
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

        function Write-TestPrebuilt {
            param(
                [Parameter(Mandatory = $true)][string]$Root,
                [string]$ExecutableContent = 'MZ-rust-prebuilt-v2',
                [string]$SourceSha = ('b' * 64),
                [string]$Version = '2.0.0'
            )
            $prebuiltRoot = Join-Path $Root 'native-host\prebuilt'
            New-Item -ItemType Directory -Path $prebuiltRoot -Force | Out-Null
            $executablePath = Join-Path $prebuiltRoot 'OpenPath-NativeHost.exe'
            $metadataPath = Join-Path $prebuiltRoot 'OpenPath-NativeHost.prebuilt.json'
            [IO.File]::WriteAllText($executablePath, $ExecutableContent, [Text.UTF8Encoding]::new($false))
            $executableSha = Get-TestOpenPathSha256 -Path $executablePath
            @{
                schemaVersion    = 1
                sourceSha256     = $SourceSha
                executableSha256 = $executableSha
                version          = $Version
            } | ConvertTo-Json | Set-Content -LiteralPath $metadataPath -Encoding UTF8
            return [pscustomobject]@{
                PrebuiltRoot = $prebuiltRoot
                ExecutablePath = $executablePath
                MetadataPath = $metadataPath
                ExecutableSha256 = $executableSha
                MetadataSha256 = Get-TestOpenPathSha256 -Path $metadataPath
                SourceSha256 = $SourceSha
                Version = $Version
            }
        }

        function New-TestUpdateJournal {
            param([Parameter(Mandatory = $true)][object]$Prebuilt)
            return [pscustomobject]@{
                schemaVersion = 2
                phase         = 'committed'
                targetVersion = $Prebuilt.Version
                targetBuild   = 'build-v2'
                files         = @(
                    [pscustomobject]@{
                        relativePath   = 'native-host\prebuilt\OpenPath-NativeHost.exe'
                        existedBefore  = $true
                        previousSha256 = ('1' * 64)
                        sha256         = $Prebuilt.ExecutableSha256
                        unchanged      = $false
                    },
                    [pscustomobject]@{
                        relativePath   = 'native-host\prebuilt\OpenPath-NativeHost.prebuilt.json'
                        existedBefore  = $true
                        previousSha256 = ('2' * 64)
                        sha256         = $Prebuilt.MetadataSha256
                        unchanged      = $false
                    }
                )
            }
        }

        function New-TestRoot {
            param([Parameter(Mandatory = $true)][string]$Label)
            $root = Join-Path $TestDrive ("native-offline-anchor-$Label-" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            return $root
        }

        function New-TestHealthyProcess {
            $tracker = [pscustomobject]@{ Calls = 0 }
            $process = {
                param($executablePath, $timeoutSeconds)
                $tracker.Calls = $tracker.Calls + 1
                [pscustomobject]@{
                    Healthy         = $true
                    Version         = '9.9.9'
                    ProtocolVersion = 2
                    Capabilities    = @()
                    ElapsedMs       = 5
                    Error           = ''
                }
            }.GetNewClosure()
            return [pscustomobject]@{ Process = $process; Tracker = $tracker }
        }

        $script:BuildModulePath = Join-Path $PSScriptRoot '..\lib\internal\NativeHost.Build.ps1'
        $script:UpdateSourcePath = Join-Path $PSScriptRoot '..\lib\internal\Common.Update.ps1'
        Import-Module (Join-Path $PSScriptRoot '..\lib\Common.psm1') -Force -Global
        . $script:BuildModulePath
    }

    It 'Refreshes a pre-Rust offline payload manifest so the newer prebuilt is accepted (Case A)' {
        $root = New-TestRoot -Label 'case-a'
        $prebuilt = Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v2' -SourceSha ('a' * 64) -Version '2.0.0'
        $payloadManifestPath = Join-Path $root 'payload-manifest.json'
        [ordered]@{
            schemaVersion          = 1
            nativeHostSigned       = $false
            nativeHostSourceSha256 = ('c' * 64)
            payloads               = @(
                [ordered]@{
                    path   = 'payloads/acrylic/Acrylic-Portable.zip'
                    sha256 = ('d' * 64)
                    origin = 'pinned:acrylic'
                }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $payloadManifestPath -Encoding UTF8

        $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestUpdateJournal -Prebuilt $prebuilt)
        $result.Updated | Should -BeTrue
        $result.Reason | Should -Be 'native-host-anchor-refreshed'

        $updated = Get-Content -LiteralPath $payloadManifestPath -Raw | ConvertFrom-Json
        $updated.nativeHostPrebuilt | Should -BeTrue
        $updated.nativeHostPrebuiltSourceSha256 | Should -Be ('a' * 64)
        @($updated.payloads | Where-Object { $_.path -eq 'native-host/prebuilt/OpenPath-NativeHost.exe' }).Count | Should -Be 1
        @($updated.payloads | Where-Object { $_.path -eq 'native-host/prebuilt/OpenPath-NativeHost.exe' })[0].sha256 | Should -Be $prebuilt.ExecutableSha256
        @($updated.payloads | Where-Object { $_.path -eq 'native-host/prebuilt/OpenPath-NativeHost.prebuilt.json' }).Count | Should -Be 1
        @($updated.payloads | Where-Object { $_.path -eq 'payloads/acrylic/Acrylic-Portable.zip' }).Count | Should -Be 1
        @($updated.payloads | Where-Object { $_.path -eq 'payloads/acrylic/Acrylic-Portable.zip' })[0].sha256 | Should -Be ('d' * 64)

        $nativeRoot = Join-Path $root 'browser-extension\firefox\native'
        New-Item -ItemType Directory -Path $nativeRoot -Force | Out-Null
        $healthy = New-TestHealthyProcess
        $build = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $nativeRoot -OpenPathRoot $root -ProcessInvoker $healthy.Process
        $build.Status | Should -Be 'Built'
        $build.HostSource | Should -Be 'rust-prebuilt'
        $build.Error | Should -Be ''
        $manifest = Get-Content -LiteralPath (Join-Path $nativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
        $manifest.prebuiltVersion | Should -Be '2.0.0'
        $manifest.anchorSource | Should -Be 'payload-manifest'
    }

    It 'Refreshes a Rust-era v1 anchor after self-update to v2 and keeps health green (Case B)' {
        $root = New-TestRoot -Label 'case-b'
        $v1 = Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v1' -SourceSha ('1' * 64) -Version '1.0.0'
        $payloadManifestPath = Join-Path $root 'payload-manifest.json'
        [ordered]@{
            schemaVersion                    = 1
            nativeHostPrebuilt               = $true
            nativeHostPrebuiltSourceSha256   = $v1.SourceSha256
            nativeHostPrebuiltExecutableSha256 = $v1.ExecutableSha256
            nativeHostPrebuiltVersion        = $v1.Version
            payloads                         = @(
                [ordered]@{ path = 'native-host/prebuilt/OpenPath-NativeHost.exe'; sha256 = $v1.ExecutableSha256 },
                [ordered]@{ path = 'native-host/prebuilt/OpenPath-NativeHost.prebuilt.json'; sha256 = $v1.MetadataSha256 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $payloadManifestPath -Encoding UTF8

        $v2 = Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v2' -SourceSha ('2' * 64) -Version '2.0.0'
        $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestUpdateJournal -Prebuilt $v2)
        $result.Updated | Should -BeTrue

        $nativeRoot = Join-Path $root 'browser-extension\firefox\native'
        New-Item -ItemType Directory -Path $nativeRoot -Force | Out-Null
        $healthy = New-TestHealthyProcess
        $build = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $nativeRoot -OpenPathRoot $root -ProcessInvoker $healthy.Process
        $build.Status | Should -Be 'Built'
        $build.HostSource | Should -Be 'rust-prebuilt'
        $manifest = Get-Content -LiteralPath (Join-Path $nativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
        $manifest.prebuiltVersion | Should -Be '2.0.0'
        $manifest.sourceSha256 | Should -Be ('2' * 64)

        Import-Module (Join-Path $PSScriptRoot '..\lib\Browser.FirefoxNativeHost.psm1') -Force -Global
        $registered = Join-Path $nativeRoot 'whitelist_native_host.json'
        [ordered]@{ path = (Join-Path $nativeRoot 'OpenPath-NativeHost.exe') } |
            ConvertTo-Json | Set-Content -LiteralPath $registered -Encoding UTF8
        $health = Get-OpenPathFirefoxNativeHostCompiledHealth `
            -Config ([pscustomobject]@{ enableNonAdminAppControl = $true }) `
            -NativeRoot $nativeRoot -OpenPathRoot $root -ManifestPath $registered
        $health.UsesCompiledHost | Should -BeTrue
        $health.CompiledHealthy | Should -BeTrue
        $health.HostSource | Should -Be 'rust-prebuilt'
        $health.ReasonCode | Should -Be ''
    }

    It 'Keeps the metadata anchor working for an online install without a payload manifest (Control C)' {
        $root = New-TestRoot -Label 'control-c'
        Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v2' -SourceSha ('3' * 64) -Version '2.0.0' | Out-Null
        $nativeRoot = Join-Path $root 'browser-extension\firefox\native'
        New-Item -ItemType Directory -Path $nativeRoot -Force | Out-Null
        $healthy = New-TestHealthyProcess
        $build = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $nativeRoot -OpenPathRoot $root -ProcessInvoker $healthy.Process
        $build.Status | Should -Be 'Built'
        $build.HostSource | Should -Be 'rust-prebuilt'
        $manifest = Get-Content -LiteralPath (Join-Path $nativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
        $manifest.anchorSource | Should -Be 'prebuilt-metadata'
        $manifest.prebuiltVersion | Should -Be '2.0.0'
    }

    It 'Still rejects a prebuilt without a trusted anchor' {
        $root = New-TestRoot -Label 'untrusted'
        $prebuilt = Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v2' -SourceSha ('4' * 64) -Version '2.0.0'
        [ordered]@{
            schemaVersion    = 1
            nativeHostSigned = $false
            payloads         = @(
                [ordered]@{ path = 'payloads/acrylic/Acrylic-Portable.zip'; sha256 = ('d' * 64) }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $root 'payload-manifest.json') -Encoding UTF8
        $nativeRoot = Join-Path $root 'browser-extension\firefox\native'
        New-Item -ItemType Directory -Path $nativeRoot -Force | Out-Null
        $healthy = New-TestHealthyProcess
        $build = Build-OpenPathFirefoxNativeHostExecutable -NativeRoot $nativeRoot -OpenPathRoot $root -ProcessInvoker $healthy.Process
        $build.Status | Should -Be 'Fallback'
        $build.Error | Should -Be 'rust-prebuilt-payload-anchor-missing'
        $healthy.Tracker.Calls | Should -Be 0
        (Test-Path -LiteralPath (Join-Path $nativeRoot 'OpenPath-NativeHost.exe')) | Should -BeFalse
        $prebuilt.ExecutablePath | Should -Not -BeNullOrEmpty
    }

    It 'Refuses to refresh the anchor when installed bytes do not match the verified update journal' {
        $root = New-TestRoot -Label 'tampered'
        $prebuilt = Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v2' -SourceSha ('5' * 64) -Version '2.0.0'
        $payloadManifestPath = Join-Path $root 'payload-manifest.json'
        $originalManifest = [ordered]@{
            schemaVersion          = 1
            nativeHostPrebuilt     = $false
            nativeHostSourceSha256 = ('c' * 64)
            payloads               = @()
        } | ConvertTo-Json -Depth 6
        Set-Content -LiteralPath $payloadManifestPath -Value $originalManifest -Encoding UTF8
        [IO.File]::WriteAllText($prebuilt.ExecutablePath, 'MZ-tampered-after-verification', [Text.UTF8Encoding]::new($false))

        $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestUpdateJournal -Prebuilt $prebuilt)
        $result.Updated | Should -BeFalse
        $result.Reason | Should -Be 'native-host-installed-hash-mismatch'
        (Get-Content -LiteralPath $payloadManifestPath -Raw).TrimEnd() | Should -Be $originalManifest.TrimEnd()
    }

    It 'Prefers the newer Rust prebuilt over a signed candidate from an older source without a payload manifest' {
        $root = New-TestRoot -Label 'signed-older-source'
        $rustSource = 'b' * 64
        Write-TestPrebuilt -Root $root -ExecutableContent 'MZ-rust-v2' -SourceSha $rustSource -Version '2.0.0' | Out-Null
        $signedRoot = Join-Path $root 'native-host\signed'
        New-Item -ItemType Directory -Path $signedRoot -Force | Out-Null
        $signedExe = Join-Path $signedRoot 'OpenPath-NativeHost.exe'
        [IO.File]::WriteAllText($signedExe, 'MZ-signed-old-source', [Text.UTF8Encoding]::new($false))
        @{
            sourceSha256     = 'a' * 64
            executableSha256 = Get-TestOpenPathSha256 -Path $signedExe
        } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $signedRoot 'OpenPath-NativeHost.signing.json') -Encoding UTF8

        $nativeRoot = Join-Path $root 'browser-extension\firefox\native'
        New-Item -ItemType Directory -Path $nativeRoot -Force | Out-Null
        $healthy = New-TestHealthyProcess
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
        $build = Build-OpenPathFirefoxNativeHostExecutable `
            -NativeRoot $nativeRoot -OpenPathRoot $root `
            -SignaturePin $pin -SignatureReader $signatureReader -ProcessInvoker $healthy.Process
        $build.Status | Should -Be 'Built'
        $build.HostSource | Should -Be 'rust-prebuilt'
        $build.SignatureRejectedReason | Should -Be 'signed-candidate-source-mismatch'
        $manifest = Get-Content -LiteralPath (Join-Path $nativeRoot 'OpenPath-NativeHost.manifest.json') -Raw | ConvertFrom-Json
        $manifest.sourceSha256 | Should -Be $rustSource
        $manifest.prebuiltVersion | Should -Be '2.0.0'
    }

    It 'Runs the anchor refresh after target hash verification during self-update finalization' {
        $content = Get-Content -LiteralPath $script:UpdateSourcePath -Raw
        $finalizationStart = $content.IndexOf('function Complete-OpenPathAgentUpdateFinalization')
        $finalizationEnd = $content.IndexOf("`nfunction ", $finalizationStart + 1)
        if ($finalizationEnd -lt 0) { $finalizationEnd = $content.Length }
        $finalizationBody = $content.Substring($finalizationStart, $finalizationEnd - $finalizationStart)
        $targetCheckIndex = $finalizationBody.IndexOf('Test-OpenPathAgentUpdateJournalTargetHashes')
        $anchorIndex = $finalizationBody.IndexOf('Update-OpenPathNativeHostPayloadAnchor')
        $configIndex = $finalizationBody.IndexOf("`$step = 'config'")
        $targetCheckIndex | Should -BeGreaterThan 0
        $anchorIndex | Should -BeGreaterThan $targetCheckIndex
        $configIndex | Should -BeGreaterThan $anchorIndex
    }

    Context 'Per-binary refresh' {
        BeforeAll {
            function Write-TestAgentService {
                param([string]$Root, [string]$Content = 'MZ-openpathd-v2', [string]$SourceSha = ('e' * 64))
                $prebuiltRoot = Join-Path $Root 'agent\prebuilt'
                New-Item -ItemType Directory -Path $prebuiltRoot -Force | Out-Null
                $executablePath = Join-Path $prebuiltRoot 'openpathd.exe'
                $metadataPath = Join-Path $prebuiltRoot 'openpathd.prebuilt.json'
                [IO.File]::WriteAllText($executablePath, $Content)
                $executableSha = Get-TestOpenPathSha256 -Path $executablePath
                @{ schemaVersion = 1; sourceSha256 = $SourceSha; executableSha256 = $executableSha; version = '4.2.1' } |
                    ConvertTo-Json | Set-Content -LiteralPath $metadataPath -Encoding UTF8
                return [pscustomobject]@{
                    ExecutablePath   = $executablePath
                    MetadataPath     = $metadataPath
                    ExecutableSha256 = $executableSha
                    MetadataSha256   = Get-TestOpenPathSha256 -Path $metadataPath
                    SourceSha256     = $SourceSha
                }
            }

            function New-TestBinaryJournal {
                param([object]$NativeHost = $null, [object]$AgentService = $null)
                $files = @()
                if ($NativeHost) {
                    $files += @((New-TestUpdateJournal -Prebuilt $NativeHost).files)
                }
                if ($AgentService) {
                    $files += [pscustomobject]@{ relativePath = 'agent\prebuilt\openpathd.exe'; sha256 = $AgentService.ExecutableSha256 }
                    $files += [pscustomobject]@{ relativePath = 'agent\prebuilt\openpathd.prebuilt.json'; sha256 = $AgentService.MetadataSha256 }
                }
                return [pscustomobject]@{ files = $files }
            }

            function New-TestPayloadRoot {
                param([string]$Label)
                $root = New-TestRoot -Label $Label
                '{"schemaVersion":1,"payloads":[]}' | Set-Content -LiteralPath (Join-Path $root 'payload-manifest.json') -Encoding UTF8
                return $root
            }

            function Get-TestPayload {
                param([string]$Root)
                return (Get-Content -LiteralPath (Join-Path $Root 'payload-manifest.json') -Raw | ConvertFrom-Json)
            }
        }

        It 'Refreshes openpathd when the update carries only that binary' {
            $root = New-TestPayloadRoot -Label 'service-only'
            $service = Write-TestAgentService -Root $root

            $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestBinaryJournal -AgentService $service)

            $result.Updated | Should -BeTrue
            $result.Reason | Should -Be 'agent-service-anchor-refreshed'
            $result.AgentService.Updated | Should -BeTrue
            $result.NativeHost.Updated | Should -BeFalse
            $result.NativeHost.Reason | Should -Be 'native-host-prebuilt-not-updated'
            $payload = Get-TestPayload -Root $root
            $payload.agentServicePrebuilt | Should -BeTrue
            $payload.agentServicePrebuiltSourceSha256 | Should -Be $service.SourceSha256
            $payload.agentServicePrebuiltExecutableSha256 | Should -Be $service.ExecutableSha256
            $payload.agentServicePrebuiltVersion | Should -Be '4.2.1'
            $payload.PSObject.Properties['nativeHostPrebuilt'] | Should -BeNullOrEmpty
            @($payload.payloads | Where-Object { $_.path -eq 'agent/prebuilt/openpathd.exe' }).sha256 | Should -Be $service.ExecutableSha256
            @($payload.payloads | Where-Object { $_.path -eq 'agent/prebuilt/openpathd.prebuilt.json' }).sha256 | Should -Be $service.MetadataSha256
            @($payload.payloads).Count | Should -Be 2
        }

        It 'Reports the native host alone when the update carries only that binary' {
            $root = New-TestPayloadRoot -Label 'host-only'
            $nativeHost = Write-TestPrebuilt -Root $root

            $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestBinaryJournal -NativeHost $nativeHost)

            $result.Reason | Should -Be 'native-host-anchor-refreshed'
            $result.NativeHost.Updated | Should -BeTrue
            $result.AgentService.Updated | Should -BeFalse
            $result.AgentService.Reason | Should -Be 'agent-service-prebuilt-not-updated'
            (Get-TestPayload -Root $root).PSObject.Properties['agentServicePrebuilt'] | Should -BeNullOrEmpty
        }

        It 'Refreshes both binaries in one manifest' {
            $root = New-TestPayloadRoot -Label 'both'
            $nativeHost = Write-TestPrebuilt -Root $root
            $service = Write-TestAgentService -Root $root

            $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestBinaryJournal -NativeHost $nativeHost -AgentService $service)

            $result.Reason | Should -Be 'native-host-anchor-refreshed'
            $result.NativeHost.Updated | Should -BeTrue
            $result.AgentService.Updated | Should -BeTrue
            $payload = Get-TestPayload -Root $root
            $payload.nativeHostPrebuiltExecutableSha256 | Should -Be $nativeHost.ExecutableSha256
            $payload.agentServicePrebuiltExecutableSha256 | Should -Be $service.ExecutableSha256
            @($payload.payloads).Count | Should -Be 4
        }

        It 'Refreshes the other binary when <Broken> is broken' -TestCases @(
            @{ Broken = 'openpathd'; Refreshed = 'NativeHost'; Failed = 'AgentService'; Reason = 'agent-service-installed-hash-mismatch' }
            @{ Broken = 'the native host'; Refreshed = 'AgentService'; Failed = 'NativeHost'; Reason = 'native-host-installed-hash-mismatch' }
        ) {
            $root = New-TestPayloadRoot -Label 'one-broken'
            $nativeHost = Write-TestPrebuilt -Root $root
            $service = Write-TestAgentService -Root $root
            $journal = New-TestBinaryJournal -NativeHost $nativeHost -AgentService $service
            $target = if ($Failed -eq 'AgentService') { $service.ExecutablePath } else { $nativeHost.ExecutablePath }
            [IO.File]::WriteAllText($target, 'MZ-altered')

            $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal $journal

            $result.Updated | Should -BeTrue
            $result.$Refreshed.Updated | Should -BeTrue
            $result.$Failed.Updated | Should -BeFalse
            $result.$Failed.Reason | Should -Be $Reason
            @((Get-TestPayload -Root $root).payloads).Count | Should -Be 2
        }

        It 'Rejects openpathd metadata that does not describe the installed executable' {
            $root = New-TestPayloadRoot -Label 'service-metadata'
            $service = Write-TestAgentService -Root $root -SourceSha 'not-a-hash'

            $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal (New-TestBinaryJournal -AgentService $service)

            $result.Updated | Should -BeFalse
            $result.AgentService.Reason | Should -Be 'agent-service-metadata-invalid'
            @((Get-TestPayload -Root $root).payloads).Count | Should -Be 0
        }

        It 'Reports an absent payload manifest for both binaries' {
            $root = New-TestRoot -Label 'online'

            $result = Update-OpenPathNativeHostPayloadAnchor -OpenPathRoot $root -Journal ([pscustomobject]@{ files = @() })

            $result.Reason | Should -Be 'payload-manifest-absent'
            $result.NativeHost.Reason | Should -Be 'payload-manifest-absent'
            $result.AgentService.Reason | Should -Be 'payload-manifest-absent'
        }
    }
}
