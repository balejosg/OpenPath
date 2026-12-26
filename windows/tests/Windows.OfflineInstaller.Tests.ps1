Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Offline installer" {
    BeforeAll {
        . (Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Offline.ps1")
        . (Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1")
        . (Join-Path $PSScriptRoot ".." "lib" "internal" "Common.System.ps1")

        $script:OfflineTestRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-offline-tests-" + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:OfflineTestRoot -Force | Out-Null
        $script:CreatedOfflineGetWinEventShim = $false
        if (-not (Get-Command Get-WinEvent -ErrorAction SilentlyContinue)) {
            function global:Get-WinEvent { param($FilterHashtable) }
            $script:CreatedOfflineGetWinEventShim = $true
        }
    }

    AfterAll {
        if (Test-Path $script:OfflineTestRoot) {
            Remove-Item $script:OfflineTestRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
        if ($script:CreatedOfflineGetWinEventShim) {
            Remove-Item Function:\Get-WinEvent -ErrorAction SilentlyContinue
        }
    }

    Context "Read-OpenPathOfflineConfig" {
        It "Accepts a valid schemaVersion 1 configuration and normalizes the expiry to UTC ISO-8601" {
            $configPath = Join-Path $script:OfflineTestRoot 'valid-offline-config.json'
            @'
{
  "schemaVersion": 1,
  "apiUrl": "https://api.example.test",
  "classroomId": "room_123",
  "enrollmentToken": "token-value",
  "enrollmentTokenExpiresAt": "2026-08-22T10:00:00.000Z",
  "captivePortalDomains": ["login.example.test"],
  "options": {
    "approvedStudentBrowsers": ["Firefox"],
    "installFirefoxIfMissing": true,
    "enforceManagedBrowserBoundary": true
  }
}
'@ | Set-Content -LiteralPath $configPath -Encoding UTF8

            $config = Read-OpenPathOfflineConfig -Path $configPath

            $config.ApiUrl | Should -Be 'https://api.example.test'
            $config.ClassroomId | Should -Be 'room_123'
            $config.EnrollmentToken | Should -Be 'token-value'
            $config.EnrollmentTokenExpiresAt.Kind | Should -Be ([System.DateTimeKind]::Utc)
            $config.CaptivePortalDomains | Should -Be 'login.example.test'
            $config.InstallFirefoxIfMissing | Should -BeTrue
            $config.EnforceManagedBrowserBoundary | Should -BeTrue
            # Omitting the profile keeps the product-default compatibility mode
            # used by web-generated installers (no additional catalog).
            $config.AppControlProfile | Should -Be 'ManagedBrowserCompatibility'
            $config.ApprovedApplicationCatalog | Should -BeNullOrEmpty
        }

        It "Preserves an explicit strict AppControl profile and catalog from offline options" {
            $configPath = Join-Path $script:OfflineTestRoot 'strict-offline-config.json'
            @'
{
  "schemaVersion": 1,
  "apiUrl": "https://api.example.test",
  "classroomId": "room_123",
  "enrollmentToken": "token-value",
  "enrollmentTokenExpiresAt": "2026-08-22T10:00:00.000Z",
  "options": {
    "enforceManagedBrowserBoundary": true,
    "appControlProfile": "StrictApplicationAllowlist",
    "approvedApplicationCatalog": {
      "schemaVersion": 1,
      "applications": []
    }
  }
}
'@ | Set-Content -LiteralPath $configPath -Encoding UTF8

            $config = Read-OpenPathOfflineConfig -Path $configPath

            $config.AppControlProfile | Should -Be 'StrictApplicationAllowlist'
            $config.ApprovedApplicationCatalog.schemaVersion | Should -Be 1
            @($config.ApprovedApplicationCatalog.applications).Count | Should -Be 0
        }

        It "Rejects an unsupported offline AppControl profile" {
            $json = @'
{
  "schemaVersion": 1,
  "apiUrl": "https://api.example.test",
  "classroomId": "room_123",
  "enrollmentToken": "token-value",
  "enrollmentTokenExpiresAt": "2026-08-22T10:00:00.000Z",
  "options": { "appControlProfile": "UnknownProfile" }
}
'@
            { Read-OpenPathOfflineConfigText -ConfigJson $json } | Should -Throw
        }

        It "Accepts a reusable schemaVersion 2 configuration with apiUrl and options only" {
            $configPath = Join-Path $script:OfflineTestRoot 'reusable-offline-config.json'
            @'
{
  "schemaVersion": 2,
  "apiUrl": "https://api.example.test",
  "options": {
    "approvedStudentBrowsers": ["Firefox"],
    "installFirefoxIfMissing": true,
    "enforceManagedBrowserBoundary": true
  }
}
'@ | Set-Content -LiteralPath $configPath -Encoding UTF8

            $config = Read-OpenPathOfflineConfig -Path $configPath

            $config.SchemaVersion | Should -Be 2
            $config.ConfigMode | Should -Be 'Pin'
            $config.ApiUrl | Should -Be 'https://api.example.test'
            $config.ClassroomId | Should -Be ''
            $config.EnrollmentToken | Should -Be ''
            $config.EnforceManagedBrowserBoundary | Should -BeTrue
            $config.AppControlProfile | Should -Be 'ManagedBrowserCompatibility'
        }

        It "Rejects plaintext http API URLs, wrong schema versions, malformed JSON, and missing fields" {
            $rejectCases = @(
                @{ json = '{"schemaVersion":1,"apiUrl":"http://api.example.test","classroomId":"r","enrollmentToken":"t","enrollmentTokenExpiresAt":"2026-08-22T10:00:00.000Z"}'; because = 'http apiUrl' },
                @{ json = '{"schemaVersion":3,"apiUrl":"https://api.example.test","options":{}}'; because = 'unsupported schemaVersion' },
                @{ json = '{not-json'; because = 'malformed JSON' },
                @{ json = '{"schemaVersion":1,"apiUrl":"https://api.example.test"}'; because = 'missing required fields' },
                @{ json = '{"schemaVersion":2}'; because = 'missing apiUrl' },
                @{ json = '{"schemaVersion":1,"apiUrl":"https://api.example.test","classroomId":"r","enrollmentToken":"t","enrollmentTokenExpiresAt":"not-a-date"}'; because = 'invalid date' }
            )

            foreach ($case in $rejectCases) {
                $configPath = Join-Path $script:OfflineTestRoot ("reject-" + [Guid]::NewGuid().ToString('N') + ".json")
                $case.json | Set-Content -LiteralPath $configPath -Encoding UTF8
                { Read-OpenPathOfflineConfig -Path $configPath } | Should -Throw -Because $case.because
            }
        }

        It "Normalizes enrollment PIN input and validates the unambiguous alphabet" {
            ConvertTo-OpenPathNormalizedEnrollmentPin -Pin ' a7k9-3m2p ' | Should -Be 'A7K93M2P'
            ConvertTo-OpenPathNormalizedEnrollmentPin -Pin 'A7K9 3M2P' | Should -Be 'A7K93M2P'
            ConvertTo-OpenPathNormalizedEnrollmentPin -Pin 'A7K9-3M2I' | Should -Be ''
            ConvertTo-OpenPathNormalizedEnrollmentPin -Pin 'A7K9-3M20' | Should -Be ''
        }

        It "Fails closed when the configuration file does not exist" {
            { Read-OpenPathOfflineConfig -Path (Join-Path $script:OfflineTestRoot 'missing.json') } | Should -Throw
        }
    }

    Context "Assert-OpenPathOfflinePayloadManifest" {
        It "uses a Windows PowerShell-independent literal hash provider" {
            $offlineModule = Get-Content (Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Offline.ps1") -Raw

            $offlineModule | Should -Match 'function Get-OpenPathOfflinePayloadSha256'
            $offlineModule | Should -Match '\[System\.IO\.File\]::OpenRead\(\$Path\)'
            $offlineModule | Should -Not -Match 'Get-FileHash -Path \$stagedPath'
        }

        It "Verifies every required payload by size and sha256 without network access" {
            $stagingRoot = Join-Path $script:OfflineTestRoot 'staging-ok'
            New-Item -ItemType Directory -Path (Join-Path $stagingRoot 'payloads\acrylic') -Force | Out-Null
            $payloadPath = Join-Path $stagingRoot 'payloads\acrylic\Acrylic-Portable.zip'
            'offline-payload-bytes' | Set-Content -LiteralPath $payloadPath -Encoding UTF8
            $hash = (Get-FileHash -LiteralPath $payloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $size = (Get-Item -LiteralPath $payloadPath).Length

            $manifestPath = Join-Path $stagingRoot 'payload-manifest.json'
            @{
                payloads = @(
                    @{
                        path = 'payloads/acrylic/Acrylic-Portable.zip'
                        sha256 = $hash
                        size = $size
                    }
                )
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

            { Assert-OpenPathOfflinePayloadManifest -ManifestPath $manifestPath -StagingRoot $stagingRoot } | Should -Not -Throw
        }

        It "Fails closed on missing, hash-mismatched, or resized payloads" {
            $stagingRoot = Join-Path $script:OfflineTestRoot 'staging-bad'
            New-Item -ItemType Directory -Path (Join-Path $stagingRoot 'payloads') -Force | Out-Null
            $presentPath = Join-Path $stagingRoot 'payloads\present.bin'
            'present' | Set-Content -LiteralPath $presentPath -Encoding UTF8
            $wrongHash = (Get-FileHash -LiteralPath $presentPath -Algorithm SHA256).Hash.ToLowerInvariant()

            $manifestPath = Join-Path $stagingRoot 'payload-manifest.json'
            @{
                payloads = @(
                    @{ path = 'payloads/absent.bin'; sha256 = $wrongHash; size = 7 },
                    @{ path = 'payloads/present.bin'; sha256 = ('0' * 64); size = 7 }
                )
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

            { Assert-OpenPathOfflinePayloadManifest -ManifestPath $manifestPath -StagingRoot $stagingRoot } |
                Should -Throw -ExpectedMessage '*Offline payload verification failed*'
        }

        It "Keeps payload hash IO diagnostics bounded to the payload source class" {
            $stagingRoot = Join-Path $script:OfflineTestRoot 'staging-hash-io'
            New-Item -ItemType Directory -Path (Join-Path $stagingRoot 'payloads') -Force | Out-Null
            $payloadPath = Join-Path $stagingRoot 'payloads\pinned.bin'
            'pinned' | Set-Content -LiteralPath $payloadPath -Encoding UTF8
            $manifestPath = Join-Path $stagingRoot 'payload-manifest.json'
            @{
                payloads = @(
                    @{
                        path = 'payloads/pinned.bin'
                        origin = 'pinned:firefox'
                        sha256 = ('0' * 64)
                    }
                )
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

            Mock Get-OpenPathOfflinePayloadSha256 { throw 'simulated hash IO failure' }

            { Assert-OpenPathOfflinePayloadManifest -ManifestPath $manifestPath -StagingRoot $stagingRoot } |
                Should -Throw -ExpectedMessage '*hash-io-pinned-other*'
        }

        It "does not depend on Get-FileHash being auto-loaded by Windows PowerShell" {
            $stagingRoot = Join-Path $script:OfflineTestRoot 'staging-hash-provider'
            New-Item -ItemType Directory -Path (Join-Path $stagingRoot 'payloads') -Force | Out-Null
            $payloadPath = Join-Path $stagingRoot 'payloads\provider.bin'
            'provider' | Set-Content -LiteralPath $payloadPath -Encoding UTF8
            $hash = (Get-FileHash -LiteralPath $payloadPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $size = (Get-Item -LiteralPath $payloadPath).Length
            $manifestPath = Join-Path $stagingRoot 'payload-manifest.json'
            @{
                payloads = @(
                    @{ path = 'payloads/provider.bin'; origin = 'repo:windows'; sha256 = $hash; size = $size }
                )
            } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding UTF8

            Mock Get-FileHash { throw "The term 'Get-FileHash' is not recognized as the name of a cmdlet" }

            { Assert-OpenPathOfflinePayloadManifest -ManifestPath $manifestPath -StagingRoot $stagingRoot } |
                Should -Not -Throw
        }

        It "uses a literal hash provider for the Acrylic archive too" {
            $archivePath = Join-Path $script:OfflineTestRoot 'acrylic-hash-provider.bin'
            'acrylic-provider' | Set-Content -LiteralPath $archivePath -Encoding UTF8
            $hash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash.ToLowerInvariant()

            Mock Get-FileHash { throw "The term 'Get-FileHash' is not recognized as the name of a cmdlet" }

            { Assert-AcrylicDownloadHash -Path $archivePath -ExpectedSha256 $hash -ArtifactName 'Acrylic-Portable.zip' } |
                Should -Not -Throw
        }

        It "Classifies only genuine missing-command errors as command failures" {
            try {
                throw "The term 'Get-FileHash' is not recognized as the name of a cmdlet"
            }
            catch {
                Get-OpenPathOfflinePayloadIoFailureClass -ErrorRecord $_ | Should -Be 'command'
            }

            try {
                throw 'The path could not be found'
            }
            catch {
                Get-OpenPathOfflinePayloadIoFailureClass -ErrorRecord $_ | Should -Be 'not-found'
            }
        }
    }

    Context "Install-AcrylicDNSFromLocalSource" {
        It "Exports every Acrylic helper used by the offline bootstrapper" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "DNS.psm1"
            $exportBlock = [regex]::Match(
                (Get-Content -LiteralPath $modulePath -Raw),
                'Export-ModuleMember -Function @\([\s\S]*?\n\)'
            ).Value

            foreach ($requiredName in @(
                    'Assert-AcrylicDownloadHash',
                    'Test-AcrylicPortableArchive',
                    'Register-AcrylicServiceFromPath')) {
                $exportBlock | Should -Match ("'{0}'," -f $requiredName)
            }
        }

        It "Never references download URLs or Chocolatey in the offline install path" {
            $content = Get-Content (Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Offline.ps1") -Raw
            $functionBody = [regex]::Match($content, 'function Install-AcrylicDNSFromLocalSource\s*\{[\s\S]*?\n\}').Value
            $installerContent = Get-Content (Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1") -Raw
            $installCoreBody = [regex]::Match($installerContent, 'function Install-OpenPathAcrylicFromVerifiedArchive\s*\{[\s\S]*?\n\}').Value

            $functionBody | Should -Not -Match 'https?://'
            $functionBody | Should -Not -Match 'choco'
            $functionBody | Should -Match 'Assert-AcrylicDownloadHash'
            $functionBody | Should -Match 'Install-OpenPathAcrylicFromVerifiedArchive'
            $installCoreBody | Should -Match '\[System\.IO\.Compression\.ZipFile\]::ExtractToDirectory'
            $installCoreBody | Should -Match 'Copy-Item -LiteralPath \$extractedItem\.FullName'
            $installCoreBody | Should -Match 'Write-OpenPathOfflineInstallPhase'
        }

        It "Throws when the staged ZIP is absent or fails the hash assertion" {
            { Install-AcrylicDNSFromLocalSource `
                    -AcrylicZipPath (Join-Path $script:OfflineTestRoot 'no-such.zip') `
                    -ExpectedSha256 ('0' * 64) } | Should -Throw
        }

        It "Extracts a valid archive with matching hash and stages AcrylicService.exe into the target directory" {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zipDir = Join-Path $script:OfflineTestRoot 'acrylic-zip-src'
            $innerDir = Join-Path $zipDir 'Acrylic'
            New-Item -ItemType Directory -Path $innerDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $innerDir 'AcrylicService.exe') -Value 'Mz' -Encoding ASCII
            $zipPath = Join-Path $script:OfflineTestRoot 'Acrylic-Portable.zip'
            Compress-Archive -Path (Join-Path $zipDir 'Acrylic') -DestinationPath $zipPath -Force
            $hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()

            Mock Get-AcrylicRegisteredService { return [pscustomobject]@{ Name = 'AcrylicDNSProxySvc'; Status = 'Running' } }
            Mock Register-AcrylicServiceFromPath { return $true } -ParameterFilter { $AcrylicPath -and (Test-Path (Join-Path $AcrylicPath 'AcrylicService.exe')) }
            Mock Test-AcrylicInstalled { return $false }
            Mock Write-OpenPathLog { }

            $targetDir = Join-Path $script:OfflineTestRoot 'acrylic-target'
            Install-AcrylicDNSFromLocalSource `
                -AcrylicZipPath $zipPath `
                -ExpectedSha256 $hash `
                -InstallDir $targetDir | Should -BeTrue

            Should -Invoke Register-AcrylicServiceFromPath -Times 1 -Exactly
            Should -Invoke Write-OpenPathLog -Times 0 -Exactly -ParameterFilter { $Level -eq 'ERROR' }
        }

        It "Extracts a portable archive whose files are at the ZIP root" {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zipSource = Join-Path $script:OfflineTestRoot 'acrylic-root-zip-src'
            New-Item -ItemType Directory -Path $zipSource -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $zipSource 'AcrylicService.exe') -Value 'service' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $zipSource 'AcrylicConfiguration.ini') -Value 'config' -Encoding ASCII
            $zipPath = Join-Path $script:OfflineTestRoot 'Acrylic-root-layout.zip'
            Compress-Archive -Path (Join-Path $zipSource '*') -DestinationPath $zipPath -Force
            $hash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()

            Mock Register-AcrylicServiceFromPath { return $true }
            Mock Test-AcrylicInstalled { return $false }
            Mock Write-OpenPathLog { }

            $targetDir = Join-Path $script:OfflineTestRoot 'acrylic-root-target'
            $statusPath = Join-Path $script:OfflineTestRoot 'acrylic-root-status.txt'
            Install-AcrylicDNSFromLocalSource `
                -AcrylicZipPath $zipPath `
                -ExpectedSha256 $hash `
                -InstallDir $targetDir `
                -FailureStatusPath $statusPath | Should -BeTrue

            Test-Path -LiteralPath (Join-Path $targetDir 'AcrylicService.exe') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $targetDir 'AcrylicConfiguration.ini') | Should -BeTrue
            Get-Content -LiteralPath $statusPath -Raw | Should -Be 'acrylic-local-complete'
        }

        It "Leaves a bounded extraction phase when local staging fails" {
            $zipPath = Join-Path $script:OfflineTestRoot 'invalid-acrylic.zip'
            Set-Content -LiteralPath $zipPath -Value 'not-a-zip' -Encoding ASCII
            $statusPath = Join-Path $script:OfflineTestRoot 'invalid-acrylic-status.txt'

            Mock Assert-AcrylicDownloadHash { }
            Mock Test-AcrylicPortableArchive { return $true }
            Mock Test-AcrylicInstalled { return $false }
            Mock Write-OpenPathLog { }

            {
                Install-AcrylicDNSFromLocalSource `
                    -AcrylicZipPath $zipPath `
                    -ExpectedSha256 ('0' * 64) `
                    -InstallDir (Join-Path $script:OfflineTestRoot 'invalid-acrylic-target') `
                    -FailureStatusPath $statusPath
            } | Should -Throw

            Get-Content -LiteralPath $statusPath -Raw | Should -Be 'acrylic-local-extract'
        }

        It "Distinguishes local ZIP hash and archive validation failures" {
            $zipPath = Join-Path $script:OfflineTestRoot 'validation-acrylic.zip'
            Set-Content -LiteralPath $zipPath -Value 'payload' -Encoding ASCII
            $statusPath = Join-Path $script:OfflineTestRoot 'validation-acrylic-status.txt'
            Mock Test-AcrylicInstalled { return $false }
            Mock Write-OpenPathLog { }

            Mock Assert-AcrylicDownloadHash { throw 'hash failure' }
            {
                Install-AcrylicDNSFromLocalSource `
                    -AcrylicZipPath $zipPath `
                    -ExpectedSha256 ('0' * 64) `
                    -FailureStatusPath $statusPath
            } | Should -Throw
            Get-Content -LiteralPath $statusPath -Raw | Should -Be 'acrylic-local-validate-hash-io'

            Mock Assert-AcrylicDownloadHash { }
            Mock Test-AcrylicPortableArchive { return $false }
            {
                Install-AcrylicDNSFromLocalSource `
                    -AcrylicZipPath $zipPath `
                    -ExpectedSha256 ('0' * 64) `
                    -FailureStatusPath $statusPath
            } | Should -Throw
            Get-Content -LiteralPath $statusPath -Raw | Should -Be 'acrylic-local-validate-archive'
        }

        It "Classifies local ZIP hash I/O and mismatch failures without exposing digests" {
            $zipPath = Join-Path $script:OfflineTestRoot 'hash-acrylic.zip'
            Set-Content -LiteralPath $zipPath -Value 'payload' -Encoding ASCII
            $statusPath = Join-Path $script:OfflineTestRoot 'hash-acrylic-status.txt'
            Mock Test-AcrylicInstalled { return $false }
            Mock Write-OpenPathLog { }

            Mock Get-AcrylicFileSha256 { return ('a' * 64) }
            {
                Install-AcrylicDNSFromLocalSource `
                    -AcrylicZipPath $zipPath `
                    -ExpectedSha256 ('0' * 64) `
                    -FailureStatusPath $statusPath
            } | Should -Throw
            Get-Content -LiteralPath $statusPath -Raw | Should -Be 'acrylic-local-validate-hash-mismatch'

            Mock Get-AcrylicFileSha256 { throw 'hash stream failed' }
            {
                Install-AcrylicDNSFromLocalSource `
                    -AcrylicZipPath $zipPath `
                    -ExpectedSha256 ('0' * 64) `
                    -FailureStatusPath $statusPath
            } | Should -Throw
            Get-Content -LiteralPath $statusPath -Raw | Should -Be 'acrylic-local-validate-hash-io'
        }

        It "Keeps Chocolatey as an online-only fallback that offline never reaches" {
            $onlineInstaller = Get-Content (Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1") -Raw
            $offlineModule = Get-Content (Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Offline.ps1") -Raw

            $onlineInstaller | Should -Match 'choco'
            $offlineModule | Should -Not -Match 'choco'
        }
    }

    Context "Pending enrollment state" {
        It "Saves pending state as a DPAPI blob with restrictive ACLs and reads it back" -Skip:(($null -ne $IsWindows) -and (-not $IsWindows)) {
            $openPathRoot = Join-Path $script:OfflineTestRoot 'agent-root'
            New-Item -ItemType Directory -Path (Join-Path $openPathRoot 'data') -Force | Out-Null
            Mock Write-OpenPathLog { }

            $statePath = Save-OpenPathPendingEnrollmentState `
                -OpenPathRoot $openPathRoot `
                -ApiUrl 'https://api.example.test' `
                -ClassroomId 'room_pending' `
                -EnrollmentToken 'bearer-secret-value' `
                -ExpiresAt ([System.DateTime]::UtcNow.AddHours(20).ToString('yyyy-MM-ddTHH:mm:ss.fffffff') + 'Z')

            $statePath | Should -BeLike '*.dpapi'
            Test-Path $statePath | Should -BeTrue

            $rawBytes = [System.IO.File]::ReadAllBytes($statePath)
            [System.Text.Encoding]::UTF8.GetString($rawBytes) | Should -Not -Match 'bearer-secret-value'

            $acl = Get-Acl $statePath
            @($acl.Access).Count | Should -BeGreaterThan 0
            @($acl.Access) | Where-Object { $_.IdentityReference -like '*Users*' } | Should -BeNullOrEmpty

            $state = Read-OpenPathPendingEnrollmentState -OpenPathRoot $openPathRoot
            $state.enrollmentToken | Should -Be 'bearer-secret-value'
            $state.classroomId | Should -Be 'room_pending'
        }

        It "Returns null when no pending state exists" {
            Read-OpenPathPendingEnrollmentState -OpenPathRoot (Join-Path $script:OfflineTestRoot 'empty-root') | Should -BeNullOrEmpty
        }

        It "Detects expired pending token and PIN state" {
            $expiredState = [PSCustomObject]@{ expiresAt = [System.DateTime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-ddTHH:mm:ss.fffffff') + 'Z' }
            $liveState = [PSCustomObject]@{ expiresAt = [System.DateTime]::UtcNow.AddHours(1).ToString('yyyy-MM-ddTHH:mm:ss.fffffff') + 'Z' }
            $jsonRoundTrippedExpiredState = (@{ expiresAt = $expiredState.expiresAt } | ConvertTo-Json -Compress | ConvertFrom-Json)
            $expiredPinState = [PSCustomObject]@{ mode = 'pin'; savedAtUtc = [System.DateTime]::UtcNow.AddHours(-25).ToString('o') }
            $livePinState = [PSCustomObject]@{ mode = 'pin'; savedAtUtc = [System.DateTime]::UtcNow.AddHours(-23).ToString('o') }

            Test-OpenPathPendingEnrollmentExpired -State $expiredState | Should -BeTrue
            Test-OpenPathPendingEnrollmentExpired -State $liveState | Should -BeFalse
            Test-OpenPathPendingEnrollmentExpired -State $jsonRoundTrippedExpiredState | Should -BeTrue
            Test-OpenPathPendingEnrollmentExpired -State $expiredPinState | Should -BeTrue
            Test-OpenPathPendingEnrollmentExpired -State $livePinState | Should -BeFalse
        }

        It "Saves deferred PIN state with DPAPI LocalMachine and ACL RestrictedRoot" -Skip:(($null -ne $IsWindows) -and (-not $IsWindows)) {
            $openPathRoot = Join-Path $script:OfflineTestRoot 'pin-agent-root'
            New-Item -ItemType Directory -Path (Join-Path $openPathRoot 'data') -Force | Out-Null
            Mock Write-OpenPathLog { }

            $statePath = Save-OpenPathPendingEnrollmentState `
                -OpenPathRoot $openPathRoot `
                -ApiUrl 'https://api.example.test' `
                -Mode 'pin' `
                -EnrollmentPin 'A7K9-3M2P'

            $statePath | Should -BeLike '*.dpapi'
            $rawBytes = [System.IO.File]::ReadAllBytes($statePath)
            [System.Text.Encoding]::UTF8.GetString($rawBytes) | Should -Not -Match 'A7K9'
            $state = Read-OpenPathPendingEnrollmentState -OpenPathRoot $openPathRoot
            $state.mode | Should -Be 'pin'
            $state.enrollmentPin | Should -Be 'A7K93M2P'
            $state.apiUrl | Should -Be 'https://api.example.test'
            $state.savedAtUtc | Should -Not -BeNullOrEmpty
        }

        It "Transitions expired state to an EXPIRED marker without secrets and logs re-installation guidance" -Skip:(($null -ne $IsWindows) -and (-not $IsWindows)) {
            $openPathRoot = Join-Path $script:OfflineTestRoot 'expired-root'
            New-Item -ItemType Directory -Path (Join-Path $openPathRoot 'data') -Force | Out-Null
            Mock Write-OpenPathLog { }

            Save-OpenPathPendingEnrollmentState `
                -OpenPathRoot $openPathRoot `
                -ApiUrl 'https://api.example.test' `
                -ClassroomId 'room_expired' `
                -EnrollmentToken 'expired-secret' `
                -ExpiresAt ([System.DateTime]::UtcNow.AddMinutes(-10).ToString('yyyy-MM-ddTHH:mm:ss.fffffff') + 'Z') | Out-Null

            $outcome = Invoke-OpenPathPendingEnrollmentRetry -OpenPathRoot $openPathRoot

            $outcome.Outcome | Should -Be 'EXPIRED'
            Test-Path (Get-OpenPathPendingEnrollmentStatePath -OpenPathRoot $openPathRoot) | Should -BeFalse

            $marker = Get-Content (Join-Path $openPathRoot 'data\pending-enrollment.json') -Raw | ConvertFrom-Json
            $marker.status | Should -Be 'EXPIRED'
            ($marker | ConvertTo-Json) | Should -Not -Match 'expired-secret'

            Should -Invoke Write-OpenPathLog -Times 1 -Exactly -ParameterFilter { $Level -eq 'ERROR' }
        }

        It "Clears the pending state after a successful retry enrollment and keeps the token out of logs" {
            $offlineModule = Get-Content (Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Offline.ps1") -Raw
            $retryBody = [regex]::Match($offlineModule, 'function Invoke-OpenPathPendingEnrollmentRetry\s*\{[\s\S]*?\n\}').Value

            Assert-ContentContainsAll -Content $retryBody -Needles @(
                'Clear-OpenPathPendingEnrollmentState',
                'Outcome = ''REGISTERED''',
                'Unattended = $true',
                'Quiet = $true',
                'Invoke-OpenPathEnrollmentPinExchange',
                'Write-OpenPathPendingEnrollmentExpiredMarker'
            )

            $retryBody | Should -Not -Match 'Write-OpenPathLog[^\r\n]*\$state\.enrollmentToken'
            $retryBody | Should -Not -Match 'Write-Host[^\r\n]*\$state\.enrollmentToken'
            $retryBody | Should -Not -Match 'Write-OpenPathLog[^\r\n]*\$state\.enrollmentPin'
            $retryBody | Should -Not -Match 'Write-Host[^\r\n]*\$state\.enrollmentPin'
        }

        It "Exchanges dialog keeps PIN out of logs and markers" {
            $exchangeScript = Get-Content (Join-Path $PSScriptRoot ".." "offline-installer" "scripts" "Exchange-EnrollmentPin.ps1") -Raw
            $exchangeScript | Should -Match 'Invoke-OpenPathEnrollmentPinExchange'
            $exchangeScript | Should -Match 'Set-OpenPathCapabilityStorageAcl -Path \$ResultPath -Profile RestrictedRoot'
            $exchangeScript | Should -Not -Match 'Write-Host[^\r\n]*\$pin'
            $exchangeScript | Should -Not -Match 'Write-OpenPathLog[^\r\n]*\$pin'
        }
    }

    Context "Startup consumption wiring" {
        It "Wires pending-enrollment retry into the update cycle without logging the bearer token" {
            $updateRuntime = Get-Content (Join-Path $PSScriptRoot ".." "lib" "Update.Runtime.psm1") -Raw

            Assert-ContentContainsAll -Content $updateRuntime -Needles @(
                'Invoke-OpenPathPendingEnrollmentRetry',
                'Installer.Offline.ps1'
            )

            $retryBlock = [regex]::Match(
                $updateRuntime,
                'Invoke-OpenPathPendingEnrollmentRetry[\s\S]{0,400}',
                'IgnoreCase').Value
            $retryBlock | Should -Not -Match '\.enrollmentToken'
        }
    }

    Context "Browser boundary failure evidence contract" {
        It "preserves sanitized failed Edge evidence before writing the offline E2E artifact" {
            $offlineE2e = Get-Content (Join-Path $PSScriptRoot ".." ".." "tests" "e2e" "ci" "run-windows-offline-installer-exe.ps1") -Raw

            Assert-ContentContainsAll -Content $offlineE2e -Needles @(
                'Get-OpenPathLastBoundaryProbeFailureEvidence',
                'Get-OpenPathDisposableBoundaryFailureEvidence',
                'OpenPathEdgeBoundaryEvidence',
                'edgeBoundaryEvidence',
                'edge = if ($edgeFailureContract)',
                'edgeName',
                'edgeStudentSid',
                'edgeExecutablePath',
                'edgeSamGroupSid',
                'edgeRestrictedGroupAttributes',
                'testAppLockerPolicyDecision',
                'edgeTaskRegisteredAtUtc',
                'edgeEventId',
                'edgeTokenObserver',
                'edgePolicyObserver',
                'edgeAppLockerEventQueries',
                'enforcementObservation',
                'edgeEnforcementObservation',
                'Write-SafeEvidence -Payload $failure -Path $EvidencePath'
            )
            $disposableTarget = Get-Content (Join-Path $PSScriptRoot '..' '..' 'tests' 'e2e' 'ci' 'DisposableWindowsTarget.psm1') -Raw
            Assert-ContentContainsAll -Content $disposableTarget -Needles @(
                'Get-OpenPathDisposableBoundaryFailureEvidence',
                'Get-OpenPathDisposableFlatEdgeBoundaryFailureContract',
                'Invoke-OpenPathDisposableEdgeBoundaryDiagnostic',
                "Data['OpenPathEdgeBoundaryEvidence']"
            )
            $offlineE2e | Should -Not -Match '\$failure\.edgeBoundaryEvidence\s*=\s*\$disposableTarget\.Password'
        }

        It "uses bounded Edge diagnostic attempts at T0, plus 5, 15, and 30 seconds without policy reapply" {
            $probeModule = Get-Content (Join-Path $PSScriptRoot ".." ".." "tests" "e2e" "ci" "BrowserBoundaryProbe.psm1") -Raw
            $offlineE2e = Get-Content (Join-Path $PSScriptRoot ".." ".." "tests" "e2e" "ci" "run-windows-offline-installer-exe.ps1") -Raw

            Assert-ContentContainsAll -Content $probeModule -Needles @(
                'AttemptOffsetsSeconds = @(0, 5, 15, 30)',
                'policyReapplied = $false',
                'offsetSeconds'
            )
            Assert-ContentContainsAll -Content $offlineE2e -Needles @(
                'Invoke-OpenPathEdgeBoundaryDiagnostic',
                'Invoke-OpenPathDisposableEdgeBoundaryDiagnostic',
                'edgeBoundaryEvidence'
            )
            $diagnosticBody = [regex]::Match($probeModule, 'function Invoke-OpenPathEdgeBoundaryDiagnostic\s*\{[\s\S]*?\n\}').Value
            $diagnosticBody | Should -Not -Match 'Set-OpenPathNonAdminAppControl|Get-AppLockerPolicy|Set-AppLockerPolicy'
        }

        It "round-trips nested Edge and cleanup failures through the real evidence writer" {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\DisposableWindowsTarget.psm1') -Force
            $evidencePath = Join-Path $TestDrive 'edge-failure-roundtrip.json'
            $payload = [ordered]@{
                status = 'failed'; failureDetailCode = 'boundary-edge-execution-failed'
                edgeBoundaryEvidence = [ordered]@{
                    initial = [ordered]@{
                        failureCode = 'exact-student-process-observed-without-block-event'
                        executablePath = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
                        studentSid = 'S-1-5-21-100-200-300-400'
                        processes = @([ordered]@{
                                processId = 5436
                                restrictedGroupPresent = $null
                                restrictedGroupAttributes = $null
                                restrictedGroupQueryStatus = 'unavailable'
                                tokenObserver = [ordered]@{
                                    processExists = $true
                                    processExistsStatus = 'observed'
                                    errorCode = 87
                                    errorName = 'ERROR_INVALID_PARAMETER'
                                    failureStage = 'OpenProcessToken'
                                    observerArchitecture = '64-bit'
                                    observerPid = 9882
                                    nativeStages = @([ordered]@{ stage = 'OpenProcessToken'; accessMask = '0x00000008'; win32Code = 87; win32Name = 'ERROR_INVALID_PARAMETER' })
                                }
                            })
                        testAppLockerPolicyDecision = [ordered]@{
                            status = 'observed'
                            decision = 'Denied'
                            path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
                            userSid = 'S-1-5-21-100-200-300-400'
                            runtime = [ordered]@{ edition = 'Core'; version = '7.6.5'; bitness = '64-bit'; processId = 9883 }
                            testAppLockerPolicy = [ordered]@{ available = $true; source = 'AppLocker' }
                            import = [ordered]@{ attempted = $false; result = 'not-required' }
                            nativePowerShellComparison = [ordered]@{
                                status = 'observed'
                                decision = 'Allowed'
                                path = 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
                                userSid = 'S-1-5-21-100-200-300-400'
                                runtime = [ordered]@{ edition = 'Desktop'; version = '5.1.26100'; bitness = '64-bit'; processId = 7780 }
                            }
                        }
                        appLockerEventQueries = [ordered]@{
                            '8002' = [ordered]@{
                                status = 'QUERY_SUCCEEDED_MATCHES'
                                channel = 'Microsoft-Windows-AppLocker/EXE and DLL'
                                eventId = 8002
                                channelExists = $true
                                queryAttempted = $true
                                querySucceeded = $true
                                eventCount = 1
                                events = @()
                                correlationStatus = 'CORRELATION_FAILED'
                                correlationException = [ordered]@{ type = 'System.InvalidOperationException'; fullyQualifiedErrorId = 'correlation-failed'; hResult = -1; safeReason = 'event-correlation-failed' }
                            }
                            '8004' = [ordered]@{
                                status = 'QUERY_SUCCEEDED_NO_MATCHES'
                                channel = 'Microsoft-Windows-AppLocker/EXE and DLL'
                                eventId = 8004
                                channelExists = $true
                                queryAttempted = $true
                                querySucceeded = $true
                                eventCount = 0
                                events = @()
                            }
                            '8020' = [ordered]@{
                                status = 'QUERY_FAILED'
                                channel = 'Microsoft-Windows-AppLocker/Packaged app-Execution'
                                eventId = 8020
                                channelExists = $true
                                queryAttempted = $true
                                querySucceeded = $false
                                eventCount = 0
                                exception = [ordered]@{ type = 'System.InvalidOperationException'; fullyQualifiedErrorId = 'event-query-failed'; hResult = -1; safeReason = 'event-query-failed' }
                            }
                            '8022' = [ordered]@{
                                status = 'QUERY_SUCCEEDED_NO_MATCHES'
                                channel = 'Microsoft-Windows-AppLocker/Packaged app-Execution'
                                eventId = 8022
                                channelExists = $true
                                queryAttempted = $true
                                querySucceeded = $true
                                eventCount = 0
                                events = @()
                            }
                        }
                        enforcementObservation = [ordered]@{
                            before = [ordered]@{ phase = 'before-launch'; status = 'observed'; appIdSvc = [ordered]@{ running = $true } }
                            after = [ordered]@{
                                phase = 'after-launch'; status = 'unknown'; reason = 'enforcement-observer-failed'
                                appLocker = [ordered]@{
                                    policy = [ordered]@{ hashAlgorithm = 'SHA256'; hashScope = 'UTF8-AppLockerPolicy-OuterXml' }
                                    queries = [ordered]@{ '8004' = [ordered]@{ status = 'QUERY_SUCCEEDED_NO_MATCHES'; querySucceeded = $true; nativePowerShellComparison = [ordered]@{ status = 'QUERY_SUCCEEDED_NO_MATCHES' } } }
                                }
                            }
                        }
                    }
                    repeat = [ordered]@{ attempts = @([ordered]@{ label = 'T+5'; elapsedSeconds = 5.7; taskName = 'edge-t5'; evidence = [ordered]@{ appLocker8004 = $null; queryStatus = 'failed' } }) }
                }
                cleanupAttempted = $true; cleanupSucceeded = $false
                targetCleanup = [ordered]@{ profileRemoved = $false; credentialDestroyed = $true }
            }

            Write-OpenPathOfflineInstallerEvidence -Payload $payload -Path $evidencePath
            $roundTrip = Get-Content -LiteralPath $evidencePath -Raw | ConvertFrom-Json

            $roundTrip.status | Should -Be 'failed'
            $roundTrip.failureDetailCode | Should -Be 'boundary-edge-execution-failed'
            $roundTrip.edgeBoundaryEvidence.initial.failureCode | Should -Be 'exact-student-process-observed-without-block-event'
            $roundTrip.edgeBoundaryEvidence.initial.processes[0].restrictedGroupPresent | Should -BeNullOrEmpty
            $roundTrip.edgeBoundaryEvidence.initial.processes[0].restrictedGroupQueryStatus | Should -Be 'unavailable'
            $roundTrip.edgeBoundaryEvidence.initial.processes[0].tokenObserver.failureStage | Should -Be 'OpenProcessToken'
            $roundTrip.edgeBoundaryEvidence.initial.testAppLockerPolicyDecision.runtime.edition | Should -Be 'Core'
            $roundTrip.edgeBoundaryEvidence.initial.testAppLockerPolicyDecision.nativePowerShellComparison.decision | Should -Be 'Allowed'
            $roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.'8004'.status | Should -Be 'QUERY_SUCCEEDED_NO_MATCHES'
            @($roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.PSObject.Properties.Name | Sort-Object) | Should -Be @('8002', '8004', '8020', '8022')
            $roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.'8002'.status | Should -Be 'QUERY_SUCCEEDED_MATCHES'
            $roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.'8002'.correlationStatus | Should -Be 'CORRELATION_FAILED'
            $roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.'8002'.correlationException.safeReason | Should -Be 'event-correlation-failed'
            $roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.'8020'.status | Should -Be 'QUERY_FAILED'
            $roundTrip.edgeBoundaryEvidence.initial.appLockerEventQueries.'8022'.status | Should -Be 'QUERY_SUCCEEDED_NO_MATCHES'
            $roundTrip.edgeBoundaryEvidence.initial.enforcementObservation.before.appIdSvc.running | Should -BeTrue
            $roundTrip.edgeBoundaryEvidence.initial.enforcementObservation.after.appLocker.queries.'8004'.nativePowerShellComparison.status | Should -Be 'QUERY_SUCCEEDED_NO_MATCHES'
            $roundTrip.edgeBoundaryEvidence.repeat.attempts[0].elapsedSeconds | Should -Be 5.7
            $roundTrip.edgeBoundaryEvidence.repeat.attempts[0].evidence.queryStatus | Should -Be 'failed'
            $roundTrip.cleanupSucceeded | Should -BeFalse
            $roundTrip.targetCleanup.profileRemoved | Should -BeFalse
            (Get-Content -LiteralPath $evidencePath -Raw) | Should -Not -Match 'Password|must-not-serialize'
        }

        It 'captures one lifecycle interval before cleanup without changing installer acceptance' {
            $offlineE2e = Get-Content (Join-Path $PSScriptRoot '..' '..' 'tests' 'e2e' 'ci' 'run-windows-offline-installer-exe.ps1') -Raw

            Assert-ContentContainsAll -Content $offlineE2e -Needles @(
                "Import-Module (Join-Path `$PSScriptRoot 'BrowserBoundaryProbe.psm1') -Force -ErrorAction Stop",
                '$launchRequestedAt = Get-Date',
                '$installerExitedAt = Get-Date',
                'Get-OpenPathAppLockerPolicyLifecycleEvidence',
                "`$result['appLockerPolicyLifecycle'] = `$appLockerPolicyLifecycle"
            )
            $offlineE2e.IndexOf('$launchRequestedAt = Get-Date') | Should -BeLessThan $offlineE2E.IndexOf('Start-Process -FilePath $resolvedExecutable')
            $offlineE2e.IndexOf('$installerExitedAt = Get-Date') | Should -BeGreaterThan $offlineE2e.IndexOf('Start-Process -FilePath $resolvedExecutable')
            $finallyIndex = $offlineE2e.LastIndexOf('finally {')
            $observerImportIndex = $offlineE2e.IndexOf("Import-Module (Join-Path `$PSScriptRoot 'BrowserBoundaryProbe.psm1')")
            $observerIndex = $offlineE2e.IndexOf('Get-OpenPathAppLockerPolicyLifecycleEvidence')
            $cleanupIndex = $offlineE2e.IndexOf('$e2eCleanupAttempted = $true')
            $observerImportIndex | Should -BeGreaterThan $finallyIndex
            $observerIndex | Should -BeGreaterThan $observerImportIndex
            $observerIndex | Should -BeLessThan $cleanupIndex
            $offlineE2e.Substring($finallyIndex, $cleanupIndex - $finallyIndex) | Should -Match "(?s)try\s*\{.*Import-Module.*Get-OpenPathAppLockerPolicyLifecycleEvidence.*\}\s*catch\s*\{.*lifecycle-observer-failed"
            $offlineE2e.Substring($finallyIndex, $cleanupIndex - $finallyIndex) | Should -Not -Match '\bthrow\b|\bexit\b'
            ([regex]::Matches($offlineE2e, "\['appLockerPolicyLifecycle'\]")).Count | Should -Be 1
            $offlineE2e | Should -Not -Match 'appLockerPolicyLifecycle[^\r\n]*(Assert|throw|exit)'
        }

        It 'attaches one best-effort post-8001 diagnostic pair after lifecycle capture and before cleanup' {
            $offlineE2e = Get-Content (Join-Path $PSScriptRoot '..' '..' 'tests' 'e2e' 'ci' 'run-windows-offline-installer-exe.ps1') -Raw
            $finallyIndex = $offlineE2e.LastIndexOf('finally {')
            $lifecycleIndex = $offlineE2e.IndexOf("`$result['appLockerPolicyLifecycle'] = `$appLockerPolicyLifecycle")
            $pairCallIndex = $offlineE2e.IndexOf('Invoke-OpenPathDisposablePostApplicationPair')
            $pairAttachIndex = $offlineE2e.IndexOf("`$result['postApplicationPair'] = `$postApplicationPair")
            $cleanupIndex = $offlineE2e.IndexOf('$e2eCleanupAttempted = $true')

            $pairCallIndex | Should -BeGreaterThan $lifecycleIndex
            $pairAttachIndex | Should -BeGreaterThan $pairCallIndex
            $pairAttachIndex | Should -BeLessThan $cleanupIndex
            ([regex]::Matches($offlineE2e, 'Invoke-OpenPathDisposablePostApplicationPair')).Count | Should -Be 1
            ([regex]::Matches($offlineE2e, "\['postApplicationPair'\]")).Count | Should -Be 1
            $offlineE2e.Substring($finallyIndex, $cleanupIndex - $finallyIndex) | Should -Match "(?s)try\s*\{.*Invoke-OpenPathDisposablePostApplicationPair.*\}\s*catch\s*\{.*post-application-pair-failed"
            $offlineE2e.Substring($finallyIndex, $cleanupIndex - $finallyIndex) | Should -Not -Match '\bthrow\b|\bexit\b'
            $offlineE2e | Should -Not -Match 'postApplicationPair[^\r\n]*(Assert|throw|exit|status\s*=\s*success)'
        }

        It 'captures PolicyConverter state before launch and boundary probes on both result paths' {
            $offlineE2e = Get-Content (Join-Path $PSScriptRoot '..' '..' 'tests' 'e2e' 'ci' 'run-windows-offline-installer-exe.ps1') -Raw
            $launchIndex = $offlineE2e.IndexOf('$installProcess = Start-Process')
            $boundaryIndex = $offlineE2e.IndexOf('$boundaryEvidence = Invoke-OpenPathInstalledBoundaryProbes')
            $captureIndexes = @([regex]::Matches($offlineE2e, 'Get-OpenPathDisposablePolicyConverterObservation') | ForEach-Object Index)
            $successAttachIndex = $offlineE2e.IndexOf('policyConverterObservation = $policyConverterObservation')
            $failureAttachIndex = $offlineE2e.IndexOf('policyConverterObservation = $policyConverterObservation', $successAttachIndex + 1)

            $captureIndexes.Count | Should -Be 2
            $captureIndexes[0] | Should -BeLessThan $launchIndex
            $captureIndexes[1] | Should -BeLessThan $boundaryIndex
            $captureIndexes[1] | Should -BeGreaterThan $launchIndex
            $successAttachIndex | Should -BeGreaterThan $boundaryIndex
            $failureAttachIndex | Should -BeGreaterThan $successAttachIndex
            $offlineE2e | Should -Not -Match 'Start-ScheduledTask|Restart-Service|Start-Service|Set-AppLockerPolicy|gpupdate|appidpolicyconverter\.exe'
        }

        It 'reads a rollback that reports any category the installer emits' {
            $harnessPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\run-windows-offline-installer-exe.ps1'
            $ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path $harnessPath).Path, [ref]$null, [ref]$null)
            foreach ($name in 'Get-SafeDiagnosticObservationValue', 'Get-SafeInstallerFailureDiagnostic') {
                $definition = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true)
                . ([scriptblock]::Create($definition.Extent.Text))
            }
            $cleanup = Get-Content (Join-Path $PSScriptRoot '..\lib\install\Installer.Cleanup.ps1') -Raw
            $categories = @([regex]::Matches($cleanup, '\$rollbackErrors \+= "(\w+):') |
                    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
            $categories | Should -Contain 'agentService'
            $categories | Should -Contain 'dnsFailureArtifacts'

            $path = Join-Path $TestDrive 'rollback-categories.json'
            @{
                Phase                = 'app-control'
                AppControlDiagnostic = @{
                    Stage = 'app-control'; Substep = 'commit'; ReasonCodes = @(); Detail = 'resolved'
                    Expected = @{}
                    Observed = @{ RestrictedTarget = 'not-observed'; AppIdentityService = 'not-observed'; RuntimeDecisions = @() }
                    AppControlCommitState = 'not-committed'; PowerShellProcessArchitecture = '64-bit'
                }
                RollbackResult       = @{ Success = $false; Errors = @($categories | ForEach-Object { "${_}: failed" }) }
            } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding UTF8

            $diagnostic = Get-SafeInstallerFailureDiagnostic -Path $path

            $diagnostic.status | Should -Be 'observed'
            @($diagnostic.installerRollbackErrorCategories) | Should -Be $categories
        }

        It 'executes the real failure-path capture assembly and writer without replacing the first failure' {
            $harnessPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\run-windows-offline-installer-exe.ps1'
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($harnessPath, [ref]$tokens, [ref]$parseErrors)
            $parseErrors.Count | Should -Be 0

            $writerFunction = $ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-SafeEvidence' }, $true)
            $observationInitialization = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    $node.Left.VariablePath.UserPath -eq 'policyConverterObservation'
            }, $true)
            $captureBlocks = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.TryStatementAst] -and
                    ([regex]::Matches($node.Extent.Text, 'Get-OpenPathDisposablePolicyConverterObservation')).Count -eq 1
            }, $true))
            $failureAssignment = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.AssignmentStatementAst] -and
                    $node.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    $node.Left.VariablePath.UserPath -eq 'failure'
            }, $true)) | Select-Object -Last 1
            $writeFailureCommand = @($ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Write-SafeEvidence' -and
                    $node.Extent.Text -match '-Payload\s+\$failure'
            }, $true)) | Select-Object -Last 1

            $writerFunction | Should -Not -BeNullOrEmpty
            $observationInitialization | Should -Not -BeNullOrEmpty
            $captureBlocks.Count | Should -Be 2
            $failureAssignment | Should -Not -BeNullOrEmpty
            $writeFailureCommand | Should -Not -BeNullOrEmpty

            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\DisposableWindowsTarget.psm1') -Force
            $EvidencePath = Join-Path $TestDrive 'real-harness-failure-roundtrip.json'
            $script:observerTestCallCount = 0
            function Get-OpenPathDisposablePolicyConverterObservation {
                param([string]$Context)
                $script:observerTestCallCount++
                if ($script:observerTestCallCount -eq 1) {
                    return [pscustomobject][ordered]@{
                        status='observed'; context=$Context; capturedAtUtc='2026-09-13T16:10:11.1234567Z'; runtime=$null
                        task=[pscustomobject][ordered]@{ queryStatus='observed'; enabled=$false }
                        taskInfo=[pscustomobject][ordered]@{ queryStatus='observed'; lastTaskResult=0 }
                        service=$null; process=$null
                    }
                }
                throw 'unsafe-observer-detail'
            }

            $installExitCode = 7
            $installerStatus = 'failed'
            $installerStatusSnapshot = @('first-failure')
            $installerFailurePhase = 'apply-policy'
            $installerFailureDiagnostic = $null
            $installerChildRuntime = $null
            $trailerDiagnosticStatus = 'missing'
            $trailerDiagnosticSource = 'installer-child'
            $edgeBoundaryEvidence = $null
            $edge = $null
            $edgeFailureContract = [pscustomobject]@{ edgeFailureCode='exact-student-process-observed-without-block-event' }
            $boundaryFailureCode = 'boundary-edge-execution-failed'
            $script:CurrentStage = 'run-installed-boundary-probes'

            $extractedSource = @(
                $writerFunction.Extent.Text
                $observationInitialization.Extent.Text
                $captureBlocks[0].Extent.Text
                $captureBlocks[1].Extent.Text
                $failureAssignment.Extent.Text
                $writeFailureCommand.Extent.Text
                '$failure'
            ) -join [Environment]::NewLine
            $failure = & ([scriptblock]::Create($extractedSource))
            $raw = Get-Content -LiteralPath $EvidencePath -Raw
            $roundTrip = $raw | ConvertFrom-Json

            $failure.failureDetailCode | Should -Be 'boundary-edge-execution-failed'
            $roundTrip.edgeFailureCode | Should -Be 'exact-student-process-observed-without-block-event'
            $roundTrip.policyConverterObservation.beforeExeLaunch.task.enabled | Should -BeFalse
            $roundTrip.policyConverterObservation.beforeExeLaunch.taskInfo.lastTaskResult | Should -Be 0
            $roundTrip.policyConverterObservation.beforeBoundaryProbes.status | Should -Be 'unavailable'
            $roundTrip.policyConverterObservation.beforeBoundaryProbes.reason | Should -Be 'policy-converter-observer-failed'
            $raw | Should -Not -Match 'unsafe-observer-detail|rawMessage|XmlText|Password'
        }

        It 'round-trips real lifecycle helper projection with exact timestamps and no unsafe event payload' {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\BrowserBoundaryProbe.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\DisposableWindowsTarget.psm1') -Force
            $runtime = [pscustomobject]@{ supported = $true; edition = 'Core'; version = '7.6.5'; bitness = '64-bit'; processId = 9911 }
            $start = [datetime]'2026-09-13T10:11:12.1234567Z'
            $exited = [datetime]'2026-09-13T10:11:42.4567891Z'
            $ended = [datetime]'2026-09-13T10:12:02.7891234Z'
            Mock Get-OpenPathAppLockerEventChannel { [pscustomobject]@{ channelExists = $true; channelEnabled = $true; status = 'observed' } } -ModuleName BrowserBoundaryProbe
            Mock Get-WinEvent {
                if ([int]$FilterHashtable.Id -ne 8000) { return @() }
                $event = [pscustomobject]@{
                    Id = 8000; RecordId = 201; TimeCreated = [datetime]'2026-09-13T10:11:13.1111111Z'
                    XmlText = '<Event><EventData><Data Name="Status">5</Data></EventData></Event>'
                    Message = 'must-not-serialize'; credential = 'must-not-serialize'
                }
                Add-Member -InputObject $event -MemberType ScriptMethod -Name ToXml -Value { $this.XmlText }
                @($event)
            } -ModuleName BrowserBoundaryProbe
            Mock Invoke-OpenPathNativePowerShellEventQuery {
                param($LogName, $EventId, $StartTime, $EndTime)
                [pscustomobject]@{
                    status = 'QUERY_SUCCEEDED_NO_MATCHES'; channel = $LogName; logName = $LogName; eventId = $EventId
                    startTime = $StartTime; endTime = $EndTime; channelEnabled = $true; channelExists = $true
                    queryAttempted = $true; querySucceeded = $true; eventCount = 0; exception = $null; reason = $null
                    runtime = [pscustomobject]@{ edition = 'Desktop'; version = '5.1.26100'; bitness = '64-bit'; processId = 7722; rawMessage = 'must-not-serialize' }
                }
            } -ModuleName BrowserBoundaryProbe

            $lifecycle = Get-OpenPathAppLockerPolicyLifecycleEvidence -LaunchRequestedAt $start -InstallerExitedAt $exited -CaptureEndedAt $ended -RuntimeOverride $runtime
            $evidencePath = Join-Path $TestDrive 'lifecycle-roundtrip.json'
            Write-OpenPathOfflineInstallerEvidence -Payload ([ordered]@{ status = 'failed'; failureDetailCode = 'boundary-edge-execution-failed'; appLockerPolicyLifecycle = $lifecycle }) -Path $evidencePath
            $rawEvidence = Get-Content -LiteralPath $evidencePath -Raw
            $roundTrip = $rawEvidence | ConvertFrom-Json

            $roundTrip.failureDetailCode | Should -Be 'boundary-edge-execution-failed'
            $rawEvidence | Should -Match '"launchRequestedAtUtc"\s*:\s*"2026-09-13T10:11:12\.1234567Z"'
            $rawEvidence | Should -Match '"installerExitedAtUtc"\s*:\s*"2026-09-13T10:11:42\.4567891Z"'
            $rawEvidence | Should -Match '"captureEndedAtUtc"\s*:\s*"2026-09-13T10:12:02\.7891234Z"'
            $roundTrip.appLockerPolicyLifecycle.queries.'8000'.events[0].status | Should -Be '5'
            $rawEvidence | Should -Match '"timeCreatedUtc"\s*:\s*"2026-09-13T10:11:13\.1111111Z"'
            $roundTrip.appLockerPolicyLifecycle.queries.'8000'.nativePowerShellComparison.runtime.PSObject.Properties['supported'] | Should -BeNullOrEmpty
            $rawEvidence | Should -Not -Match 'must-not-serialize|rawMessage|credential|XmlText|Message'
        }
    }

    Context "NSIS installer failure and warning messages" {
        BeforeAll {
            $script:nsiPath = Join-Path $PSScriptRoot '..' 'offline-installer' 'OpenPath-Windows-Setup.nsi'
            $script:nsiContent = Get-Content -LiteralPath $script:nsiPath -Raw
            $fnStart = $script:nsiContent.IndexOf('Function ResolveInstallerFailureMessage')
            $fnEnd = $script:nsiContent.IndexOf('FunctionEnd', $fnStart)
            $script:resolveFn = $script:nsiContent.Substring($fnStart, $fnEnd - $fnStart)

            function script:Resolve-NsisFailureMessageFromSource {
                param(
                    [AllowEmptyString()][string]$CodeContent = '',
                    [AllowEmptyString()][string]$PhaseContent = '',
                    [int]$ExitCode = 1
                )

                $safeCode = ''
                if ($CodeContent) {
                    $trimmed = $CodeContent.TrimEnd("`r", "`n")
                    if ($trimmed -match '^[A-Za-z0-9_-]{1,64}$') { $safeCode = $trimmed }
                }
                $safePhase = ''
                if ($PhaseContent) {
                    $trimmed = $PhaseContent.TrimEnd("`r", "`n")
                    if ($trimmed -match '^[A-Za-z0-9-]{1,64}$') { $safePhase = $trimmed }
                }

                $messages = @{}
                foreach ($m in [regex]::Matches($script:resolveFn, '(?m)^\s*(failure_msg_[a-z_]+):\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"')) {
                    $messages[$m.Groups[1].Value] = $m.Groups[2].Value
                }

                if ($safeCode -eq 'install_unsupported_app_control') { return $messages['failure_msg_unsupported'] }
                if ($safeCode -eq 'firefox_unsupported_edition') { return $messages['failure_msg_firefox_edition'] }
                if ($safePhase -eq 'firefox-install') { return $messages['failure_msg_firefox'] }
                if ($safePhase -eq 'app-control') { return $messages['failure_msg_app_control'] }
                if ($safePhase -eq 'enrollment' -or $safePhase.StartsWith('enrollment-')) { return $messages['failure_msg_enrollment'] }
                if ($safePhase -eq 'preflight') { return $messages['failure_msg_preflight'] }
                if ($safePhase) {
                    return $messages['failure_msg_generic'] -replace '\$InstallerFailurePhase', $safePhase -replace '\$1', "$ExitCode"
                }
                return $messages['failure_msg_generic_no_phase'] -replace '\$1', "$ExitCode"
            }
        }

        It "maps each known code and phase to its distinct English message" {
            $script:resolveFn | Should -Match 'StrCmp \$InstallerFailureCode "install_unsupported_app_control" failure_msg_unsupported'
            $script:resolveFn | Should -Match 'StrCmp \$InstallerFailureCode "firefox_unsupported_edition" failure_msg_firefox_edition'
            $script:resolveFn | Should -Match 'StrCmp \$InstallerFailurePhase "firefox-install" failure_msg_firefox'
            $script:resolveFn | Should -Match 'StrCmp \$InstallerFailurePhase "app-control" failure_msg_app_control'
            $script:resolveFn | Should -Match 'StrCmp \$InstallerFailurePhase "enrollment" failure_msg_enrollment'
            $script:resolveFn | Should -Match 'StrCmp \$R4 "enrollment-" failure_msg_enrollment'
            $script:resolveFn | Should -Match 'StrCmp \$InstallerFailurePhase "preflight" failure_msg_preflight'

            # Parse the generic phase branch directly since it precedes failure_msg_unsupported without a label.
            $genericWithPhase = [regex]::Match($script:resolveFn, 'StrCmp \$InstallerFailurePhase "" failure_msg_generic_no_phase\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"').Groups[1].Value
            $genericWithPhase | Should -Not -BeNullOrEmpty

            $unsupported = [regex]::Match($script:resolveFn, 'failure_msg_unsupported:\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"').Groups[1].Value
            $appControl = [regex]::Match($script:resolveFn, 'failure_msg_app_control:\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"').Groups[1].Value
            $enrollment = [regex]::Match($script:resolveFn, 'failure_msg_enrollment:\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"').Groups[1].Value
            $preflight = [regex]::Match($script:resolveFn, 'failure_msg_preflight:\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"').Groups[1].Value
            $genericNoPhase = [regex]::Match($script:resolveFn, 'failure_msg_generic_no_phase:\s*\r?\n\s*StrCpy \$InstallerFailureMessage "([^"]+)"').Groups[1].Value

            $unsupported | Should -Match 'cannot enforce application blocking'
            $unsupported | Should -Match 'no changes were made'
            $appControl | Should -Match 'NOT protected'
            $appControl | Should -Match 'rolled back'
            $enrollment | Should -Match 'network connection'
            $enrollment | Should -Match 'PIN'
            $preflight | Should -Match 'prerequisite'
            $preflight | Should -Match 'openpath\.log'
            $genericWithPhase | Should -Match '\$InstallerFailurePhase'
            $genericWithPhase | Should -Match 'openpath\.log'
            $genericNoPhase | Should -Match 'exit code \$1'
            $genericNoPhase | Should -Match 'openpath\.log'

            # Invalid free text must never pass validation or be echoed.
            Resolve-NsisFailureMessageFromSource -CodeContent 'not valid code!' -PhaseContent '' -ExitCode 9 | Should -Match 'exit code 9'
            Resolve-NsisFailureMessageFromSource -CodeContent '' -PhaseContent 'free text with spaces' -ExitCode 7 | Should -Not -Match 'free text'
            Resolve-NsisFailureMessageFromSource -CodeContent '' -PhaseContent '' -ExitCode 5 | Should -Match 'exit code 5'
        }

        It "wires ResolveInstallerFailureMessage and ReadBoundedStatusToken without modifying exit code register `$1" {
            $tokStart = $script:nsiContent.IndexOf('Function ReadBoundedStatusToken')
            $tokStart | Should -BeGreaterOrEqual 0
            $tokEnd = $script:nsiContent.IndexOf('FunctionEnd', $tokStart)
            $tokFn = $script:nsiContent.Substring($tokStart, $tokEnd - $tokStart)

            $tokFn | Should -Match 'StrCmp \$R8 \$R9 read_token_char_ok'
            $tokFn | Should -Not -Match '\$\{If\}.*>=\s*"A"|<=\s*"Z"'
            $tokFn | Should -Not -Match '(?m)^\s*(StrCpy|IntOp|Pop|FileRead)\s+\$1\b'
            $script:resolveFn | Should -Match 'Push "abcdefghijklmnopqrstuvwxyz0123456789-_"'
            $script:resolveFn | Should -Match 'Push "abcdefghijklmnopqrstuvwxyz0123456789-"'
            $script:resolveFn | Should -Match 'Call ReadBoundedStatusToken'
            $script:resolveFn | Should -Not -Match '\$\{If\}.*>=\s*"A"|<=\s*"Z"'
            $script:resolveFn | Should -Not -Match '(?m)^\s*(StrCpy|IntOp|Pop|FileRead)\s+\$1\b'
            $script:nsiContent | Should -Match 'installer_child_failed:\s*\r?\n\s*Call ResolveInstallerFailureMessage\s*\r?\n\s*MessageBox MB_ICONSTOP\|MB_OK "\$InstallerFailureMessage" /SD IDOK\s*\r?\n\s*SetErrorLevel \$1'
            $script:nsiContent | Should -Match 'Delete "\$TEMP\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt\.code"'
            $script:nsiContent | Should -Match 'CopyFiles /SILENT "\$INSTDIR\\OpenPathOfflineSetup-\$EXEFILE-installer-failure-phase\.txt\.code" "\$TEMP"'
        }

        It "tells a Firefox that could not be installed from one that is not supported" {
            $download = Resolve-NsisFailureMessageFromSource -CodeContent 'firefox_download_failed' -PhaseContent 'firefox-install'
            $edition = Resolve-NsisFailureMessageFromSource -CodeContent 'firefox_unsupported_edition' -PhaseContent 'firefox-install'

            $download | Should -Match 'internet connection'
            $edition | Should -Match 'ESR'
            foreach ($message in @($download, $edition)) { $message | Should -Match 'OpenPath was not installed' }
        }

        It "updates appcontrol_edition_not_enforced warning without asking for Windows updates" {
            $warningMatch = [regex]::Match($script:nsiContent, 'StrCmp \$R3 "appcontrol_edition_not_enforced" 0 installer_warning_done\s*\r?\n\s*MessageBox MB_ICONEXCLAMATION\|MB_OK "([^"]+)" /SD IDOK')
            $warningMatch.Success | Should -BeTrue
            $warningText = $warningMatch.Groups[1].Value
            $warningText | Should -Match 'web filtering is active'
            $warningText | Should -Match 'does not enforce AppLocker'
            $warningText | Should -Match 'open any program'
            $warningText | Should -Not -Match 'Windows updates'
            $warningText | Should -Not -Match 'October 2022'
        }
    }

    Context "Uninstall deletion" {
        It "Explicitly removes pending enrollment state files during uninstall" {
            $uninstall = Get-Content (Join-Path $PSScriptRoot ".." "Uninstall-OpenPath.ps1") -Raw

            Assert-ContentContainsAll -Content $uninstall -Needles @(
                'pending-enrollment.json.dpapi',
                'pending-enrollment.json'
            )
        }
    }
}
