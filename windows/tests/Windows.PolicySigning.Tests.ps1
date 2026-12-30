#Requires -Modules Pester

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $script:RepoRoot 'windows\lib\internal\CapabilityStorage.ps1')
    . (Join-Path $script:RepoRoot 'windows\lib\internal\PolicySigning.ps1')
    . (Join-Path $script:RepoRoot 'windows\lib\internal\Common.Redaction.ps1')
}

Describe 'Windows policy signing (ES256)' {
    BeforeEach {
        $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-polsign-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'data') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'browser-extension\firefox\native') -Force | Out-Null
        $script:WhitelistPath = Join-Path $script:TempRoot 'data\whitelist.txt'
        @"
## WHITELIST
example.edu
## BLOCKED-PATHS
example.edu/games*
## ALLOWED-PATHS
docs.example.edu/guide*
## BLOCKED-SUBDOMAINS
ads.example.edu
"@ | Set-Content -LiteralPath $script:WhitelistPath -Encoding UTF8
    }

    AfterEach {
        if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
            Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'creates a persistent P-256 key once and increments seq monotonically' {
        $k1 = Get-OrCreateOpenPathPolicySigningKey -OpenPathRoot $script:TempRoot
        $k2 = Get-OrCreateOpenPathPolicySigningKey -OpenPathRoot $script:TempRoot
        $k1.keyId | Should -Be $k2.keyId
        $k1.publicKeyRawB64Url | Should -Be $k2.publicKeyRawB64Url
        (ConvertFrom-OpenPathBase64Url -Text $k1.publicKeyRawB64Url).Length | Should -Be 65

        $cfg = [pscustomobject]@{
            captivePortalDomains = @('portal.example.edu.')
            firefoxNativeHostTrustDisabled = $false
        }
        $env1 = Sync-OpenPathSignedPolicyEnvelope -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -TtlSeconds 300
        $env2 = Sync-OpenPathSignedPolicyEnvelope -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -TtlSeconds 300

        $env1.alg | Should -Be 'ES256'
        $env1.keyId | Should -Be $k1.keyId
        (ConvertFrom-OpenPathBase64Url -Text $env1.signatureB64Url).Length | Should -Be 64

        $p1 = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-OpenPathBase64Url -Text $env1.payloadB64Url)) | ConvertFrom-Json
        $p2 = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-OpenPathBase64Url -Text $env2.payloadB64Url)) | ConvertFrom-Json
        [int64]$p2.seq | Should -BeGreaterThan ([int64]$p1.seq)
        $p1.policyActive | Should -BeTrue
        $p1.loopbackDecision | Should -Be 'blocked'
        $p1.localContentDecision | Should -Be 'blocked'
        @($p1.blockedPaths) | Should -Contain 'example.edu/games*'
        @($p1.allowedPaths) | Should -Contain 'docs.example.edu/guide*'
        @($p1.blockedSubdomains) | Should -Contain 'ads.example.edu'
        @($p1.captivePortalDomains) | Should -Contain 'portal.example.edu'

        Test-OpenPathSignedPolicyEnvelope -Envelope $env1 -PublicKeyRawB64Url $k1.publicKeyRawB64Url | Should -BeTrue
        $tampered = [pscustomobject]@{
            schemaVersion   = 1
            alg             = 'ES256'
            keyId           = $env1.keyId
            payloadB64Url   = ($env1.payloadB64Url + 'A')
            signatureB64Url = $env1.signatureB64Url
        }
        Test-OpenPathSignedPolicyEnvelope -Envelope $tampered -PublicKeyRawB64Url $k1.publicKeyRawB64Url | Should -BeFalse
    }

    It 'builds a 3rdparty object with killSwitch and redacts privateD_B64Url' {
        $cfg = [pscustomobject]@{ firefoxNativeHostTrustDisabled = $true }
        $tp = New-OpenPathFirefoxThirdPartyPolicyObject -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -NativeHostExpected $false
        $tp.managed | Should -BeTrue
        $tp.killSwitch | Should -BeTrue
        $tp.nativeHostExpected | Should -BeFalse
        $tp.startupPolicy.policyActive | Should -BeTrue

        $key = Get-OrCreateOpenPathPolicySigningKey -OpenPathRoot $script:TempRoot
        $redacted = ConvertTo-OpenPathRedactedObject -InputObject $key
        $redacted.privateD_B64Url | Should -Be '[redacted]'

        Remove-OpenPathPolicySigningArtifacts -OpenPathRoot $script:TempRoot
        Test-Path (Get-OpenPathCapabilityStoragePath -Name PolicySigningKey -OpenPathRoot $script:TempRoot) | Should -BeFalse
        Test-Path (Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostSignedPolicy -OpenPathRoot $script:TempRoot) | Should -BeFalse
    }

    It 'filters expired and unapplied overlay entries from embeddedOnlyDomains' {
        $overlayPath = Join-Path $script:TempRoot 'data\runtime-dependency-overlay.json'
        $future = [DateTimeOffset]::UtcNow.AddHours(2).ToString('o')
        $past = [DateTimeOffset]::UtcNow.AddHours(-2).ToString('o')
        @{
            appliedGeneration = 5
            entries = @(
                @{ dependencyHost = 'cdn-ok.example.net'; generation = 5; expiresAt = $future },
                @{ dependencyHost = 'cdn-future.example.net'; generation = 6; expiresAt = $future },
                @{ dependencyHost = 'cdn-expired.example.net'; generation = 4; expiresAt = $past }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8

        $snapshot = New-OpenPathPolicySnapshotPayload -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot
        @($snapshot.embeddedOnlyDomains) | Should -Contain 'cdn-ok.example.net'
        @($snapshot.embeddedOnlyDomains) | Should -Not -Contain 'cdn-future.example.net'
        @($snapshot.embeddedOnlyDomains) | Should -Not -Contain 'cdn-expired.example.net'
    }

    It "ignores entries under <Name> in the signing parser" -TestCases @(
        @{ Name = 'IMPLICIT-DOMAINS'; Header = '## IMPLICIT-DOMAINS' }
        @{ Name = 'an invented section'; Header = '## INVENTED-SECTION' }
    ) {
        param($Name, $Header)

        $ignoredPath = Join-Path $script:TempRoot 'data\ignored-sections.txt'
        @"
## WHITELIST
example.edu
## BLOCKED-SUBDOMAINS
ads.example.edu
## BLOCKED-PATHS
example.edu/games*
## ALLOWED-PATHS
docs.example.edu/guide*
$Header
ignored.example.invalid
"@ | Set-Content -LiteralPath $ignoredPath -Encoding UTF8

        $sections = Parse-OpenPathWhitelistSectionsForSigning -WhitelistPath $ignoredPath

        @($sections.Whitelist) | Should -Be @('example.edu')
        @($sections.BlockedSubdomains) | Should -Be @('ads.example.edu')
        @($sections.BlockedPaths) | Should -Be @('example.edu/games*')
        @($sections.AllowedPaths) | Should -Be @('docs.example.edu/guide*')
        @($sections.Whitelist) | Should -Not -Contain 'ignored.example.invalid'
        @($sections.BlockedSubdomains) | Should -Not -Contain 'ignored.example.invalid'
        @($sections.BlockedPaths) | Should -Not -Contain 'ignored.example.invalid'
        @($sections.AllowedPaths) | Should -Not -Contain 'ignored.example.invalid'

        $snapshot = New-OpenPathPolicySnapshotPayload -WhitelistPath $ignoredPath -OpenPathRoot $script:TempRoot
        @($snapshot.allowedPaths) | Should -Be @('docs.example.edu/guide*')
        @($snapshot.blockedPaths) | Should -Be @('example.edu/games*')
        @($snapshot.blockedSubdomains) | Should -Be @('ads.example.edu')
    }

    It 'keeps the startup policy identical when learned domains change' {
        $overlayPath = Join-Path $script:TempRoot 'data\runtime-dependency-overlay.json'
        $cfg = [pscustomobject]@{ firefoxNativeHostTrustDisabled = $false }

        @{
            appliedGeneration = 1
            entries = @(
                @{ dependencyHost = 'one.example.net'; generation = 1 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8
        $first = New-OpenPathFirefoxThirdPartyPolicyObject -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -NativeHostExpected $true |
            ConvertTo-Json -Depth 12 -Compress

        @{
            appliedGeneration = 1
            entries = @(
                @{ dependencyHost = 'one.example.net'; generation = 1 },
                @{ dependencyHost = 'two.example.net'; generation = 1 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8
        $second = New-OpenPathFirefoxThirdPartyPolicyObject -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -NativeHostExpected $true |
            ConvertTo-Json -Depth 12 -Compress

        $first | Should -Be $second
        $first | Should -Match '"embeddedOnlyDomains":\[\]'
    }

    It 'orders learned domains ordinally and stabilizes the signed policyVersion' {
        $overlayPath = Join-Path $script:TempRoot 'data\runtime-dependency-overlay.json'

        @{
            appliedGeneration = 1
            entries = @(
                @{ dependencyHost = 'zeta.example.net'; generation = 1 },
                @{ dependencyHost = 'alpha.example.net'; generation = 1 },
                @{ dependencyHost = 'zeta.example.net'; generation = 1 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8
        $first = New-OpenPathPolicySnapshotPayload -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot

        @{
            appliedGeneration = 1
            entries = @(
                @{ dependencyHost = 'alpha.example.net'; generation = 1 },
                @{ dependencyHost = 'zeta.example.net'; generation = 1 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8
        $second = New-OpenPathPolicySnapshotPayload -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot

        @($first.embeddedOnlyDomains) -join ',' | Should -Be 'alpha.example.net,zeta.example.net'
        @($second.embeddedOnlyDomains) -join ',' | Should -Be 'alpha.example.net,zeta.example.net'
        $first.policyVersion | Should -Be $second.policyVersion
    }

    It 'advances the signed policyVersion and includes a new learned domain' {
        $overlayPath = Join-Path $script:TempRoot 'data\runtime-dependency-overlay.json'

        @{
            appliedGeneration = 1
            entries = @(
                @{ dependencyHost = 'one.example.net'; generation = 1 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8
        $envOne = Sync-OpenPathSignedPolicyEnvelope -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot
        $payloadOne = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-OpenPathBase64Url -Text $envOne.payloadB64Url)) | ConvertFrom-Json

        @{
            appliedGeneration = 1
            entries = @(
                @{ dependencyHost = 'one.example.net'; generation = 1 },
                @{ dependencyHost = 'two.example.net'; generation = 1 }
            )
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8
        $envTwo = Sync-OpenPathSignedPolicyEnvelope -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot
        $payloadTwo = [System.Text.Encoding]::UTF8.GetString((ConvertFrom-OpenPathBase64Url -Text $envTwo.payloadB64Url)) | ConvertFrom-Json

        $payloadTwo.policyVersion | Should -Not -Be $payloadOne.policyVersion
        @($payloadOne.embeddedOnlyDomains) | Should -Not -Contain 'two.example.net'
        @($payloadTwo.embeddedOnlyDomains) | Should -Contain 'two.example.net'
    }

    It 'changes the startup policy object when a whitelist rule is added' {
        $cfg = [pscustomobject]@{ firefoxNativeHostTrustDisabled = $false }
        $before = New-OpenPathFirefoxThirdPartyPolicyObject -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -NativeHostExpected $true |
            ConvertTo-Json -Depth 12 -Compress

        @(
            '## WHITELIST'
            'example.edu'
            '## BLOCKED-PATHS'
            'example.edu/games*'
            'example.edu/new-rule*'
            '## ALLOWED-PATHS'
            'docs.example.edu/guide*'
            '## BLOCKED-SUBDOMAINS'
            'ads.example.edu'
        ) | Set-Content -LiteralPath $script:WhitelistPath -Encoding UTF8

        $after = New-OpenPathFirefoxThirdPartyPolicyObject -Config $cfg -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot -NativeHostExpected $true |
            ConvertTo-Json -Depth 12 -Compress

        $after | Should -Not -Be $before
    }

    It 'keeps the newest 300 overlay domains before ordinal sorting' {
        $overlayPath = Join-Path $script:TempRoot 'data\runtime-dependency-overlay.json'
        $entries = @()
        for ($i = 1; $i -le 300; $i++) {
            $entries += @{ dependencyHost = ('host{0:D3}.example.net' -f $i); generation = 1 }
        }
        $entries += @{ dependencyHost = 'aaa.example.net'; generation = 1 }
        @{
            appliedGeneration = 1
            entries = @($entries)
        } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $overlayPath -Encoding UTF8

        $snapshot = New-OpenPathPolicySnapshotPayload -WhitelistPath $script:WhitelistPath -OpenPathRoot $script:TempRoot

        @($snapshot.embeddedOnlyDomains).Count | Should -Be 300
        @($snapshot.embeddedOnlyDomains) | Should -Contain 'host001.example.net'
        @($snapshot.embeddedOnlyDomains) | Should -Contain 'host300.example.net'
        @($snapshot.embeddedOnlyDomains) | Should -Not -Contain 'aaa.example.net'
    }
}
