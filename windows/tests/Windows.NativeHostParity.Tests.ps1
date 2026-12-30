# Phase 5 B1: native host parity.
#
# The PowerShell host is the protocol reference. Every request below is framed
# exactly like Firefox native messaging and the parsed responses of the unified
# Rust prebuilt host must be equivalent (timings, generated ids and live task
# scheduler fields are masked). Candidate assertions are skipped when the Rust
# prebuilt executable is unavailable (non-Windows dev machines or an unbuilt
# checkout); the reference protocol contract still runs everywhere.

Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'NativeHostParity.Helper.psm1') -Force

$script:ParityCases = @(New-NativeHostParitySequence)
$script:ParityPrebuiltAvailable = [bool](Get-NativeHostParityPrebuiltPath)
$script:ParityMaskedKeys = @(Get-NativeHostParityMaskedKeys)
$script:ParityListFields = @(Get-NativeHostParityListFields)

Describe 'Native host parity (Phase 5 B1)' {
    BeforeAll {
        # Pester 5: recompute the discovery-time pure values in the run scope.
        $script:ParityCases = @(New-NativeHostParitySequence)
        $script:ParityPrebuiltAvailable = [bool](Get-NativeHostParityPrebuiltPath)
        $script:ParityMaskedKeys = @(Get-NativeHostParityMaskedKeys)
$script:ParityListFields = @(Get-NativeHostParityListFields)
        $script:ParityRepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
        $script:ParityHostCommand = Get-NativeHostParityHostCommand
        $script:ParityReferenceFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'parity-reference')
        $script:ParityCandidateFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'parity-candidate')
        $referenceTouch = @{ 'recover-recent-success' = (Join-Path $script:ParityReferenceFixture.Data 'captive-portal-active.json') }
        # Each host session counts heartbeats under its own LOCALAPPDATA; restore
        # the inherited value even when a session fails.
        $script:ParityPreviousLocalAppData = $env:LOCALAPPDATA
        $script:ParityReferenceLocalAppData = Join-Path $script:ParityReferenceFixture.Root 'localappdata'
        $script:ParityCandidateLocalAppData = Join-Path $script:ParityCandidateFixture.Root 'localappdata'
        $script:ParityReferenceActivityPath = Join-Path (Join-Path $script:ParityReferenceLocalAppData 'OpenPath') 'browser-activity.json'
        $script:ParityCandidateActivityPath = Join-Path (Join-Path $script:ParityCandidateLocalAppData 'OpenPath') 'browser-activity.json'
        $script:ParityReferenceResponses = @()
        $script:ParityCandidateExecutable = ''
        $script:ParityCandidateResponses = @()
        try {
            $env:LOCALAPPDATA = $script:ParityReferenceLocalAppData
            $script:ParityReferenceResponses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityHostCommand.FilePath `
                    -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1')) `
                    -Cases $script:ParityCases `
                    -PerMessageTimeoutSeconds 60 `
                    -TouchFilesByCase $referenceTouch)
            if ($script:ParityPrebuiltAvailable) {
                $script:ParityCandidateExecutable = Build-NativeHostParityExecutable -NativeRoot $script:ParityCandidateFixture.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
            }
            if ($script:ParityCandidateExecutable) {
                $candidateTouch = @{ 'recover-recent-success' = (Join-Path $script:ParityCandidateFixture.Data 'captive-portal-active.json') }
                $env:LOCALAPPDATA = $script:ParityCandidateLocalAppData
                $script:ParityCandidateResponses = @(Invoke-NativeHostParitySession `
                        -FilePath $script:ParityCandidateExecutable `
                        -Cases $script:ParityCases `
                        -PerMessageTimeoutSeconds 60 `
                        -TouchFilesByCase $candidateTouch)
            }
        }
        finally {
            $env:LOCALAPPDATA = $script:ParityPreviousLocalAppData
        }
    }

    Context 'Reference protocol contract' {
        It 'Answers every request of a persistent session with a JSON object' {
            $script:ParityReferenceResponses.Count | Should -Be $script:ParityCases.Count
            foreach ($entry in $script:ParityReferenceResponses) {
                $entry.response | Should -Not -BeNullOrEmpty -Because $entry.name
                $entry.response.PSObject.Properties['success'] | Should -Not -BeNullOrEmpty -Because $entry.name
            }
        }

        It 'Echoes ids with their original JSON type and only when provided' {
            $byName = @{}
            foreach ($entry in $script:ParityReferenceResponses) { $byName[$entry.name] = $entry.response }
            $byName['ping'].PSObject.Properties['id'] | Should -BeNullOrEmpty
            $byName['ping-id-number'].id | Should -Be 42
            $byName['ping-id-string'].id | Should -Be 'client-7'
        }

        It 'Counts browser-activity heartbeats and stores only a timestamp and a counter' {
            $byName = @{}
            foreach ($entry in $script:ParityReferenceResponses) { $byName[$entry.name] = $entry.response }
            $counts = @('record-browser-activity-first', 'record-browser-activity-second', 'record-browser-activity-extra-field') |
                ForEach-Object { [long]$byName[$_].activityCount }
            $counts | Should -Be @(1, 2, 3)
            $byName['record-browser-activity-extra-field'].PSObject.Properties['url'] | Should -BeNullOrEmpty
            $stored = Get-Content -LiteralPath $script:ParityReferenceActivityPath -Raw
            $stored | Should -Not -Match 'example\.invalid'
            @(($stored | ConvertFrom-Json).PSObject.Properties.Name | Sort-Object) | Should -Be @('activityCount', 'lastActivityAt')
            ([regex]::Match($stored, '"lastActivityAt"\s*:\s*"([^"]+)"').Groups[1].Value) |
                Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
        }

        It 'Fails closed on malformed JSON and idles until stdin closes' {
            $process = Start-NativeHostParityProcess -FilePath $script:ParityHostCommand.FilePath -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1'))
            try {
                Write-NativeHostParityFrame -Process $process -Json '{"action":"ping",'
                $response = Read-NativeHostParityFrame -Process $process -TimeoutSeconds 30
                $response | Should -Not -BeNullOrEmpty
                $response.success | Should -BeFalse
                ([string]$response.error).Length | Should -BeGreaterThan 0
            }
            finally {
                try { $process.StandardInput.Close() } catch { }
                if (-not $process.WaitForExit(10000)) { try { $process.Kill($true) } catch { } }
                $process.Dispose()
            }
        }

        It 'Closes the session on an oversized frame instead of answering' {
            $process = Start-NativeHostParityProcess -FilePath $script:ParityHostCommand.FilePath -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1'))
            try {
                $process.StandardInput.BaseStream.Write([System.BitConverter]::GetBytes([int](2MB)), 0, 4)
                $payload = [System.Text.Encoding]::UTF8.GetBytes('{"action":"ping"}')
                $process.StandardInput.BaseStream.Write($payload, 0, $payload.Length)
                $process.StandardInput.BaseStream.Flush()
                $exited = $process.WaitForExit(15000)
                $exited | Should -BeTrue -Because 'a frame over 1MB is a protocol violation'
            }
            finally {
                try { $process.StandardInput.Close() } catch { }
                if (-not $process.HasExited) { try { $process.Kill($true) } catch { } }
                $process.Dispose()
            }
        }

        It 'Closes the session on a truncated frame instead of answering' {
            $process = Start-NativeHostParityProcess -FilePath $script:ParityHostCommand.FilePath -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1'))
            try {
                $process.StandardInput.BaseStream.Write([System.BitConverter]::GetBytes([int]100), 0, 4)
                $partial = [System.Text.Encoding]::UTF8.GetBytes('{"action"')
                $process.StandardInput.BaseStream.Write($partial, 0, $partial.Length)
                $process.StandardInput.BaseStream.Flush()
                $process.StandardInput.Close()
                $exited = $process.WaitForExit(15000)
                $exited | Should -BeTrue
            }
            finally {
                try { $process.StandardInput.Close() } catch { }
                if (-not $process.HasExited) { try { $process.Kill($true) } catch { } }
                $process.Dispose()
            }
        }

        It 'Names why it stops reading stdin, with the literal header bytes (Phase 8e E0.1)' {
            # The same literal line must exist in both hosts (parity).
            $referenceSource = Get-Content -LiteralPath (Join-Path $script:ParityRepoRoot 'windows/lib/internal/NativeHost.Protocol.ps1') -Raw
            $compiledSource = Get-Content -LiteralPath (Join-Path $script:ParityRepoRoot 'rust/crates/openpath-native-host/src/host.rs') -Raw
            foreach ($source in @($referenceSource, $compiledSource)) {
                $source | Should -Match ([regex]::Escape('Native host stdin read stopped: reason='))
                foreach ($reason in @('stdin-eof', 'invalid-frame-length', 'payload-eof')) {
                    $source | Should -Match ([regex]::Escape($reason))
                }
                $source | Should -Match ([regex]::Escape('header='))
            }
            # Lowercase hex without separators in both hosts: 'efbbbf22' is the
            # literal H1 signature.
            $referenceSource | Should -Match "ToString\('x2'\)"
            $compiledSource | Should -Match ([regex]::Escape('format!("{:02x}", byte)'))

            # Behavior on the reference host: a header of FF FF FF FF (-1) is
            # named with its literal bytes and never dumps the payload.
            $logPath = Get-NativeHostParityLogPath -NativeRoot $script:ParityReferenceFixture.Native
            $logPath | Should -Not -BeNullOrEmpty
            $invalidProcess = Start-NativeHostParityProcess -FilePath $script:ParityHostCommand.FilePath -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1'))
            try {
                $invalidProcess.StandardInput.BaseStream.Write([byte[]]@(0xFF, 0xFF, 0xFF, 0xFF), 0, 4)
                $invalidProcess.StandardInput.BaseStream.Flush()
                ($invalidProcess.WaitForExit(15000)) | Should -BeTrue
            }
            finally {
                try { $invalidProcess.StandardInput.Close() } catch { }
                if (-not $invalidProcess.HasExited) { try { $invalidProcess.Kill($true) } catch { } }
                $invalidProcess.Dispose()
            }

            # A truncated payload ends as payload-eof instead.
            $truncatedProcess = Start-NativeHostParityProcess -FilePath $script:ParityHostCommand.FilePath -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1'))
            try {
                $truncatedProcess.StandardInput.BaseStream.Write([System.BitConverter]::GetBytes([int]64), 0, 4)
                $partial = [System.Text.Encoding]::UTF8.GetBytes('{"action":')
                $truncatedProcess.StandardInput.BaseStream.Write($partial, 0, $partial.Length)
                $truncatedProcess.StandardInput.BaseStream.Flush()
                $truncatedProcess.StandardInput.Close()
                ($truncatedProcess.WaitForExit(15000)) | Should -BeTrue
            }
            finally {
                try { $truncatedProcess.StandardInput.Close() } catch { }
                if (-not $truncatedProcess.HasExited) { try { $truncatedProcess.Kill($true) } catch { } }
                $truncatedProcess.Dispose()
            }

            (Test-Path -LiteralPath $logPath -PathType Leaf) | Should -BeTrue
            $log = Get-Content -LiteralPath $logPath -Raw
            $log | Should -Match ([regex]::Escape('Native host stdin read stopped: reason=invalid-frame-length header=ffffffff'))
            $log | Should -Match ([regex]::Escape('Native host stdin read stopped: reason=payload-eof'))
        }

        It 'Discards one UTF-8 preamble before the first frame (Phase 8e E0.3)' {
            # The parity sequence opens with a BOM-prefixed first frame
            # (prefixHex 'efbbbf'); the reference host must answer it.
            $referenceSource = Get-Content -LiteralPath (Join-Path $script:ParityRepoRoot 'windows/lib/internal/NativeHost.Protocol.ps1') -Raw
            $compiledSource = Get-Content -LiteralPath (Join-Path $script:ParityRepoRoot 'rust/crates/openpath-native-host/src/host.rs') -Raw
            $referenceSource | Should -Match 'NativeHostStdinPreambleChecked'
            $referenceSource | Should -Match '0xEF'
            $compiledSource | Should -Match 'preamble_checked'
            $compiledSource | Should -Match '0xEF'

            $reference = @($script:ParityReferenceResponses | Where-Object { $_.name -eq 'bom-prefixed-first-frame' })[0]
            $reference.response | Should -Not -BeNullOrEmpty
            $reference.response.success | Should -BeTrue
            $reference.response.message | Should -Be 'pong'

            if ($script:ParityCandidateExecutable) {
                $candidate = @($script:ParityCandidateResponses | Where-Object { $_.name -eq 'bom-prefixed-first-frame' })[0]
                $candidate.response | Should -Not -BeNullOrEmpty
                $candidate.response.success | Should -BeTrue
                $candidate.response.message | Should -Be 'pong'
            }
        }
    }

    Context 'Loopback fixture parity' {
        It 'Applies the same loopback verdicts with and without the localhost rule' {
            $fixture = @(Get-ContractFixtureJson -FileName 'loopback-hosts.json' | Where-Object { -not $_.host.StartsWith('[') })
            $domains = @($fixture | ForEach-Object { [string]$_.host })
            $ruleFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'loopback-rule-reference') -IncludeLoopbackRule
            $ruleCases = @(
                @{ name = 'check-loopback'; message = @{ action = 'check'; domains = $domains } }
            )
            $ruleResponses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityHostCommand.FilePath `
                    -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $ruleFixture.Native 'OpenPath-NativeHost.ps1')) `
                    -Cases $ruleCases `
                    -PerMessageTimeoutSeconds 60)
            $ruleResults = @($ruleResponses[0].response.results)
            for ($index = 0; $index -lt $fixture.Count; $index++) {
                $case = $fixture[$index]
                $entry = $ruleResults[$index]
                if ($case.loopback) {
                    $entry.policy_decision | Should -Be 'allowed' -Because $case.host
                    $entry.policy_reason | Should -Be 'loopback' -Because $case.host
                }
                else {
                    $entry.policy_decision | Should -Be 'blocked' -Because $case.host
                    $entry.policy_reason | Should -Be 'default-deny' -Because $case.host
                }
            }

            if ($script:ParityPrebuiltAvailable) {
                $ruleCandidate = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'loopback-rule-candidate') -IncludeLoopbackRule
                $compiled = Build-NativeHostParityExecutable -NativeRoot $ruleCandidate.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
                $compiled | Should -Not -BeNullOrEmpty
                $candidateResponses = @(Invoke-NativeHostParitySession `
                        -FilePath $compiled `
                        -Cases $ruleCases `
                        -PerMessageTimeoutSeconds 60)
                $difference = Compare-NativeHostParityValue `
                    -Reference $ruleResponses[0].response `
                    -Candidate $candidateResponses[0].response `
                    -MaskedKeys $script:ParityMaskedKeys `
                    -ListFields $script:ParityListFields
                $difference | Should -Be ''
            }
        }
    }

    Context 'Local-content rule parity' {
        It 'Applies the same local-content verdict with and without the file:// rule' {
            $ruleFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'local-content-rule-reference') -IncludeLocalContentRule
            $ruleCases = @(
                @{ name = 'get-local-content-policy'; message = @{ action = 'get-local-content-policy' } },
                @{ name = 'get-policy-version'; message = @{ action = 'get-policy-version' } }
            )
            $ruleResponses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityHostCommand.FilePath `
                    -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $ruleFixture.Native 'OpenPath-NativeHost.ps1')) `
                    -Cases $ruleCases `
                    -PerMessageTimeoutSeconds 60)
            $policy = $ruleResponses[0].response
            $policy.success | Should -BeTrue
            $policy.action | Should -Be 'get-local-content-policy'
            $policy.policy_decision | Should -Be 'allowed'
            $policy.policy_reason | Should -Be 'local-content'
            $policy.policy_version | Should -Be $ruleResponses[1].response.version

            if ($script:ParityPrebuiltAvailable) {
                $ruleCandidate = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'local-content-rule-candidate') -IncludeLocalContentRule
                $compiled = Build-NativeHostParityExecutable -NativeRoot $ruleCandidate.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
                $compiled | Should -Not -BeNullOrEmpty
                $candidateResponses = @(Invoke-NativeHostParitySession `
                        -FilePath $compiled `
                        -Cases $ruleCases `
                        -PerMessageTimeoutSeconds 60)
                for ($index = 0; $index -lt $ruleCases.Count; $index++) {
                    $difference = Compare-NativeHostParityValue `
                        -Reference $ruleResponses[$index].response `
                        -Candidate $candidateResponses[$index].response `
                        -MaskedKeys $script:ParityMaskedKeys `
                        -ListFields $script:ParityListFields
                    $difference | Should -Be '' -Because $ruleCases[$index].name
                }
            }
        }
    }

    Context 'Signed policy envelope parity' {
        It 'Returns signed-policy-unavailable when missing or malformed and the envelope object when present' {
            $signedFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'signed-policy-reference')
            $signedPath = Join-Path $signedFixture.Native 'signed-policy.json'
            $validEnvelopeJson = '{"schemaVersion":1,"alg":"ES256","keyId":"0123456789abcdef","payloadB64Url":"eyJhIjoxfQ","signatureB64Url":"AAAA"}'
            $cases = @(
                @{ name = 'signed-missing'; message = @{ action = 'get-signed-policy' } },
                @{ name = 'signed-valid'; message = @{ action = 'get-signed-policy' } },
                @{ name = 'signed-malformed'; message = @{ action = 'get-signed-policy' } }
            )
            $hooks = @{
                'signed-valid'     = { [IO.File]::WriteAllText($signedPath, $validEnvelopeJson, [Text.UTF8Encoding]::new($false)) }.GetNewClosure()
                'signed-malformed' = { [IO.File]::WriteAllText($signedPath, '{invalid', [Text.UTF8Encoding]::new($false)) }.GetNewClosure()
            }
            $refResponses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityHostCommand.FilePath `
                    -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $signedFixture.Native 'OpenPath-NativeHost.ps1')) `
                    -Cases $cases `
                    -PerMessageTimeoutSeconds 60 `
                    -BeforeCaseScripts $hooks)
            $refResponses[0].response.success | Should -BeFalse
            $refResponses[0].response.action | Should -Be 'get-signed-policy'
            $refResponses[0].response.error | Should -Be 'signed-policy-unavailable'
            $refResponses[1].response.success | Should -BeTrue
            $refResponses[1].response.action | Should -Be 'get-signed-policy'
            $refResponses[1].response.envelope.keyId | Should -Be '0123456789abcdef'
            $refResponses[2].response.success | Should -BeFalse
            $refResponses[2].response.error | Should -Be 'signed-policy-unavailable'

            if ($script:ParityPrebuiltAvailable) {
                $candFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'signed-policy-candidate')
                $candSignedPath = Join-Path $candFixture.Native 'signed-policy.json'
                $compiled = Build-NativeHostParityExecutable -NativeRoot $candFixture.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
                $candHooks = @{
                    'signed-valid'     = { [IO.File]::WriteAllText($candSignedPath, $validEnvelopeJson, [Text.UTF8Encoding]::new($false)) }.GetNewClosure()
                    'signed-malformed' = { [IO.File]::WriteAllText($candSignedPath, '{invalid', [Text.UTF8Encoding]::new($false)) }.GetNewClosure()
                }
                $candResponses = @(Invoke-NativeHostParitySession `
                        -FilePath $compiled `
                        -Cases $cases `
                        -PerMessageTimeoutSeconds 60 `
                        -BeforeCaseScripts $candHooks)
                for ($index = 0; $index -lt $cases.Count; $index++) {
                    $difference = Compare-NativeHostParityValue `
                        -Reference $refResponses[$index].response `
                        -Candidate $candResponses[$index].response `
                        -MaskedKeys $script:ParityMaskedKeys `
                        -ListFields $script:ParityListFields
                    $difference | Should -Be '' -Because $cases[$index].name
                }
            }
        }
    }

    Context 'Navigation policy parity' {
        It 'Applies the same embedded-only verdicts under every suspension and fallback' {
            $domains = @(
                'overlaydep.parity.invalid', 'exactdep.parity.invalid', 'sub.overlaydep.parity.invalid',
                'pendingdep.parity.invalid', 'expireddep.parity.invalid', 'anchor1.parity.invalid',
                'blocked9.parity.invalid', 'portal.parity.invalid', 'login.portal.parity.invalid',
                'api.parity.invalid', 'app.localhost', '10.1.2.3', '::1', 'OverlayDep.parity.invalid.'
            )
            $ask = @{ action = 'get-navigation-policy'; domains = $domains }
            $names = @(
                'active', 'portal-projection', 'portal-projection-expired', 'failure-open',
                'failure-expired', 'failure-without-expiry', 'failure-bad-expiry', 'kill-switch', 'overlay-malformed', 'policy-inactive', 'policy-unreadable'
            )
            $cases = @($names | ForEach-Object { @{ name = $_; message = $ask } })
            $encoding = [System.Text.UTF8Encoding]::new($false)

            $runSession = {
                param([pscustomobject]$Fixture, [string]$FilePath, [string[]]$Arguments)
                $data = $Fixture.Data
                $statePath = Join-Path $Fixture.Native 'native-state.json'
                $whitelistPath = Join-Path $Fixture.Native 'whitelist.txt'
                $overlayPath = Join-Path $data 'runtime-dependency-overlay.json'
                $portalPath = Join-Path $data 'captive-portal-public.json'
                $failurePath = Join-Path $data 'dns-failure-mode-public.json'
                $write = { param($Path, $Text) [System.IO.File]::WriteAllText($Path, $Text, $encoding) }

                $overlay = Get-Content -LiteralPath $overlayPath -Raw | ConvertFrom-Json
                foreach ($name in @('blocked9', 'portal', 'login.portal', 'api', 'sub.blocked9')) {
                    $overlay.entries += [pscustomobject]@{ dependencyHost = "$name.parity.invalid"; anchorHost = 'anchor1.parity.invalid'; generation = 1; expiresAt = '2099-01-01T00:00:00Z' }
                }
                $overlay.entries += [pscustomobject]@{ dependencyHost = 'expireddep.parity.invalid'; anchorHost = 'anchor1.parity.invalid'; generation = 1; expiresAt = '2001-01-01T00:00:00Z' }
                & $write $overlayPath ($overlay | ConvertTo-Json -Depth 6)

                $hooks = @{}
                $hooks['portal-projection'] = { & $write $portalPath '{"active":true,"expiresAt":"2099-01-01T00:00:00.0000000Z"}' }.GetNewClosure()
                $hooks['portal-projection-expired'] = { & $write $portalPath '{"active":true,"expiresAt":"2001-01-01T00:00:00.0000000Z"}' }.GetNewClosure()
                $hooks['failure-open'] = { & $write $failurePath '{"mode":"open","expiresAt":"2099-01-01T00:00:00.0000000Z"}' }.GetNewClosure()
                $hooks['failure-expired'] = { & $write $failurePath '{"mode":"open","expiresAt":"2001-01-01T00:00:00.0000000Z"}' }.GetNewClosure()
                $hooks['failure-without-expiry'] = { & $write $failurePath '{"mode":"open"}' }.GetNewClosure()
                $hooks['failure-bad-expiry'] = { & $write $failurePath '{"mode":"open","expiresAt":"not-a-date"}' }.GetNewClosure()
                $hooks['kill-switch'] = {
                    Remove-Item -LiteralPath $failurePath -Force
                    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                    $state | Add-Member -NotePropertyName 'embeddedOnlyNavigationGuardDisabled' -NotePropertyValue $true -Force
                    & $write $statePath ($state | ConvertTo-Json -Depth 6)
                }.GetNewClosure()
                $hooks['overlay-malformed'] = {
                    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                    $state.embeddedOnlyNavigationGuardDisabled = $false
                    & $write $statePath ($state | ConvertTo-Json -Depth 6)
                    & $write $overlayPath '{"entries":['
                }.GetNewClosure()
                $hooks['policy-inactive'] = { & $write $whitelistPath "# DESACTIVADO`n## WHITELIST`nanchor1.parity.invalid`n" }.GetNewClosure()
                $hooks['policy-unreadable'] = { Remove-Item -LiteralPath $whitelistPath -Force }.GetNewClosure()

                return @(Invoke-NativeHostParitySession -FilePath $FilePath -Arguments $Arguments -Cases $cases `
                        -PerMessageTimeoutSeconds 60 -BeforeCaseScripts $hooks)
            }

            $reference = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'navigation-reference')
            $referenceResponses = @(& $runSession $reference $script:ParityHostCommand.FilePath (@($script:ParityHostCommand.Arguments) + (Join-Path $reference.Native 'OpenPath-NativeHost.ps1')))

            $embedded = @{}
            $versions = @{}
            foreach ($entry in $referenceResponses) {
                $entry.response.success | Should -BeTrue -Because $entry.name
                $embedded[$entry.name] = @($entry.response.results | Where-Object { $_.embedded_only } | ForEach-Object { $_.domain }) -join ' '
                $versions[$entry.name] = @($entry.response.results | ForEach-Object { $_.policy_version } | Sort-Object -Unique) -join ''
                @($entry.response.results).Count | Should -Be ($domains.Count - 1) -Because "$($entry.name): ::1 is not a domain"
            }
            $embedded['active'] | Should -BeExactly 'overlaydep.parity.invalid overlaydep.parity.invalid'
            $embedded['portal-projection'] | Should -BeExactly ''
            $versions['portal-projection'] | Should -Not -BeExactly $versions['active']
            $embedded['portal-projection-expired'] | Should -BeExactly 'overlaydep.parity.invalid overlaydep.parity.invalid'
            $versions['portal-projection-expired'] | Should -BeExactly $versions['active']
            $embedded['failure-open'] | Should -BeExactly ''
            $versions['failure-open'] | Should -Not -BeExactly $versions['active']
            foreach ($name in @('failure-expired', 'failure-without-expiry', 'failure-bad-expiry')) {
                $embedded[$name] | Should -BeExactly 'overlaydep.parity.invalid overlaydep.parity.invalid' -Because $name
                $versions[$name] | Should -BeExactly $versions['active'] -Because $name
            }
            $embedded['kill-switch'] | Should -BeExactly ''
            $embedded['overlay-malformed'] | Should -BeExactly 'exactdep.parity.invalid'
            $embedded['policy-inactive'] | Should -BeExactly ''
            $embedded['policy-unreadable'] | Should -BeExactly ''
            @($referenceResponses[-1].response.results | ForEach-Object { $_.policy_version } | Sort-Object -Unique) -join '' | Should -BeExactly ''

            if ($script:ParityPrebuiltAvailable) {
                $candidate = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'navigation-candidate')
                $compiled = Build-NativeHostParityExecutable -NativeRoot $candidate.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
                $compiled | Should -Not -BeNullOrEmpty
                $candidateResponses = @(& $runSession $candidate $compiled @())
                for ($index = 0; $index -lt $cases.Count; $index++) {
                    $difference = Compare-NativeHostParityValue `
                        -Reference $referenceResponses[$index].response `
                        -Candidate $candidateResponses[$index].response `
                        -MaskedKeys $script:ParityMaskedKeys `
                        -ListFields $script:ParityListFields
                    $difference | Should -Be '' -Because $cases[$index].name
                }
            }
        }
    }

    Context 'Local hosts parity' {
        It 'Returns sorted non-loopback IPs and hostnames including .local' {
            $lhFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'local-hosts-reference')
            $cases = @(@{ name = 'local-hosts'; message = @{ action = 'get-local-hosts' } })
            $refResponses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityHostCommand.FilePath `
                    -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $lhFixture.Native 'OpenPath-NativeHost.ps1')) `
                    -Cases $cases `
                    -PerMessageTimeoutSeconds 60)
            $res = $refResponses[0].response
            $res.success | Should -BeTrue
            $res.action | Should -Be 'get-local-hosts'
            @($res.ips) | Should -Not -Contain '127.0.0.1'
            @($res.ips) | Should -Not -Contain '::1'
            @($res.ips) | Should -Not -Contain '0.0.0.0'
            @($res.ips) | Should -Not -Contain '::'
            @($res.hostnames) | Should -Not -Contain 'localhost'
            @((@($res.hostnames) | Where-Object { $_ -like '*.local' })).Count | Should -BeGreaterThan 0

            if ($script:ParityPrebuiltAvailable) {
                $candFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'local-hosts-candidate')
                $compiled = Build-NativeHostParityExecutable -NativeRoot $candFixture.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
                $candResponses = @(Invoke-NativeHostParitySession `
                        -FilePath $compiled `
                        -Cases $cases `
                        -PerMessageTimeoutSeconds 60)
                $difference = Compare-NativeHostParityValue `
                    -Reference $refResponses[0].response `
                    -Candidate $candResponses[0].response `
                    -MaskedKeys $script:ParityMaskedKeys `
                    -ListFields $script:ParityListFields
                $difference | Should -Be ''
            }
        }
    }

    Context 'Hook mechanism (Phase 5.3 P1)' {
        It 'Runs BeforeCaseScripts before the matching case on every platform' {
            # The mechanism must be exercised on Linux too: the producer suite
            # (which needs powershell.exe) used to hide this until CI.
            $hookFixture = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'hook-fixture')
            $statePath = Join-Path $hookFixture.Native 'native-state.json'
            $cases = @(
                @{ name = 'hook-before'; message = @{ action = 'get-config' } },
                @{ name = 'hook-after'; message = @{ action = 'get-config' } }
            )
            $hooks = @{}
            $hooks['hook-after'] = { Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue }.GetNewClosure()
            $responses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityHostCommand.FilePath `
                    -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $hookFixture.Native 'OpenPath-NativeHost.ps1')) `
                    -Cases $cases `
                    -PerMessageTimeoutSeconds 60 `
                    -BeforeCaseScripts $hooks)
            $responses[0].response.success | Should -BeTrue -Because 'the state is still present before the hook'
            $responses[1].response.success | Should -BeFalse -Because 'the hook removed native-state.json before the second case'
            ([string]$responses[1].response.error) | Should -Match 'not configured'
        }
    }

    Context 'Hostile environment' {
        It 'Answers the hostile environment exactly like the clean one with embedded_only true' {
            $learned = 'overlaydep.parity.invalid'
            $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
            $write = {
                param([string]$Path, [string]$Text)
                $parent = Split-Path -Path $Path -Parent
                if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                    New-Item -ItemType Directory -Path $parent -Force | Out-Null
                }
                [System.IO.File]::WriteAllText($Path, $Text, $utf8NoBom)
            }

            $restrictive = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'hostile-restrictive')
            $restrictiveMarker = Join-Path $restrictive.Data 'captive-portal-active.json'
            Remove-Item -LiteralPath $restrictiveMarker -Force -ErrorAction SilentlyContinue
            (Test-Path -LiteralPath $restrictiveMarker) | Should -BeFalse -Because 'the hostile parity fixture must not trigger portal probes'
            & $write (Join-Path $restrictive.Native 'signed-policy.json') '{"schemaVersion":1,"alg":"ES256","seq":2,"payloadB64Url":"eyJhIjoxfQ","signatureB64Url":"AAAA"}'

            $permissive = New-NativeHostParityFixture -RepoRoot $script:ParityRepoRoot -Root (Join-Path $TestDrive 'hostile-permissive')
            & $write (Join-Path $permissive.Native 'signed-policy.json') '{"schemaVersion":1,"alg":"ES256","seq":77,"payloadB64Url":"eyJiIjoyfQ","signatureB64Url":"BBBB"}'
            & $write (Join-Path $permissive.Native 'whitelist.txt') "## WHITELIST`r`nanchor1.parity.invalid`r`n$learned`r`n"
            & $write (Join-Path $permissive.Data 'runtime-dependency-overlay.json') '{"version":1,"generation":0,"appliedGeneration":0,"entries":[]}'
            & $write (Join-Path $permissive.Data 'captive-portal-public.json') '{"active":true,"expiresAt":"2099-01-01T00:00:00.0000000Z"}'
            & $write (Join-Path $permissive.Data 'dns-failure-mode-public.json') '{"mode":"open","expiresAt":"2099-01-01T00:00:00.0000000Z"}'
            & $write (Join-Path $permissive.Data 'captive-portal-active.state') "9999999999`n"
            & $write (Join-Path $permissive.Data 'health-status') '{"status":"FAIL_OPEN"}'
            $permissiveStatePath = Join-Path $permissive.Native 'native-state.json'
            $permissiveState = Get-Content -LiteralPath $permissiveStatePath -Raw | ConvertFrom-Json
            $permissiveState | Add-Member -NotePropertyName 'embeddedOnlyNavigationGuardDisabled' -NotePropertyValue $true -Force
            $permissiveState | Add-Member -NotePropertyName 'captivePortalDomains' -NotePropertyValue @($learned) -Force
            & $write $permissiveStatePath ($permissiveState | ConvertTo-Json -Depth 6)

            $pRoot = $permissive.Root
            $pNative = $permissive.Native
            $pData = $permissive.Data
            $pEtc = Join-Path (Join-Path $pRoot 'etc') 'openpath'
            $pDataFile = { param([string]$Name) Join-Path $pData $Name }
            $hostileModules = Join-Path $pRoot 'hostile-modules'
            New-Item -ItemType Directory -Path $hostileModules -Force | Out-Null
            $hostileEnv = @{
                OPENPATH_NATIVE_ROOT                        = $pNative
                OPENPATH_ROOT                               = $pRoot
                OPENPATH_OPENPATH_ROOT                      = $pRoot
                OPENPATH_WINDOWS_ROOT                       = $pRoot
                OPENPATH_ETC_DIR                            = $pEtc
                OPENPATH_DATA_DIR                           = $pData
                OPENPATH_NATIVE_STATE_PATH                  = (Join-Path $pNative 'native-state.json')
                OPENPATH_WHITELIST_FILE                     = (Join-Path $pNative 'whitelist.txt')
                OPENPATH_CONFIG_PATH                        = (& $pDataFile 'config.json')
                OPENPATH_SIGNED_POLICY_PATH                 = (Join-Path $pNative 'signed-policy.json')
                OPENPATH_SYSTEM_DISABLED_FLAG               = (& $pDataFile 'system-disabled.flag')
                OPENPATH_EMBEDDED_ONLY_NAVIGATION_GUARD_CONF = (Join-Path $pEtc 'embedded-only-navigation-guard.conf')
                OPENPATH_RUNTIME_DEPENDENCY_TRANSPORT_CONF  = (Join-Path $pEtc 'runtime-dependency-persistent-transport.conf')
                OPENPATH_EXTENSION_DIAGNOSTICS_CONF         = (Join-Path $pEtc 'extension-diagnostics.conf')
                OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH    = (& $pDataFile 'runtime-dependency-overlay.json')
                OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_FILE    = (& $pDataFile 'runtime-dependency-overlay.json')
                OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH      = (Join-Path $pData 'runtime-dependency-queue')
                OPENPATH_RUNTIME_DEPENDENCY_QUEUE_DIR       = (Join-Path $pData 'runtime-dependency-queue')
                OPENPATH_RUNTIME_DEPENDENCY_WORKER_STATE_PATH = (& $pDataFile 'runtime-dependency-worker-state.json')
                OPENPATH_RUNTIME_DEPENDENCY_READY_TIMEOUT_MS = '10'
                OPENPATH_RUNTIME_DEPENDENCY_READY_POLL_MS   = '5'
                OPENPATH_CAPTIVE_PORTAL_ACTIVE_MARKER_PATH  = (& $pDataFile 'captive-portal-active.json')
                OPENPATH_CAPTIVE_PORTAL_OBSERVATION_PATH    = (& $pDataFile 'captive-portal-observation.json')
                OPENPATH_CAPTIVE_PORTAL_RECOVERY_QUEUE_PATH = (Join-Path $pData 'captive-portal-recovery-queue')
                OPENPATH_CAPTIVE_PORTAL_RECOVERY_RESULT_PATH = (Join-Path $pData 'captive-portal-recovery-result')
                OPENPATH_CAPTIVE_PORTAL_RECOVERY_PROGRESS_PATH = (Join-Path $pData 'captive-portal-recovery-progress')
                OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH         = (& $pDataFile 'captive-portal-public.json')
                OPENPATH_CAPTIVE_PORTAL_DOMAINS_CONF        = (Join-Path $pEtc 'captive-portal-domains.conf')
                CAPTIVE_PORTAL_STATE_FILE                   = (& $pDataFile 'captive-portal-active.state')
                CAPTIVE_PORTAL_SPLIT_DNS_HOSTS              = $learned
                OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH       = (& $pDataFile 'dns-failure-mode-public.json')
                OPENPATH_HEALTH_STATUS_FILE                 = (& $pDataFile 'health-status')
                OPENPATH_NATIVE_HOST_UPDATE_SCRIPT          = (Join-Path (Join-Path (Join-Path (Join-Path $pRoot 'usr') 'local') 'bin') 'openpath-update.sh')
                OPENPATH_NATIVE_HOST_UPDATE_TIMEOUT_MS      = '5'
                OPENPATH_NATIVE_HOST_UPDATE_LOCK            = (Join-Path (Join-Path $pRoot 'tmp') 'openpath-native-host-update.lock')
                OPENPATH_AGENT_CONTROL_SOCKET               = (Join-Path (Join-Path (Join-Path $pRoot 'run') 'openpath') 'agent.sock')
                OPENPATH_LOG_PATH                           = (Join-Path $pRoot 'native-host.log')
                OPENPATH_BROWSER_ACTIVITY_PATH              = (Join-Path $pRoot 'browser-activity.json')
                OPENPATH_DISABLE_DNS_LOOKUP                 = '0'
                OPENPATH_DISABLE_PORTAL_PROBE               = '0'
                OPENPATH_VERSION                            = '1.1.1'
                COMPUTERNAME                                = 'permissive-machine'
                HOSTNAME                                    = 'permissive-machine'
                PSModulePath                                = $hostileModules
            }
            if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
                $hostileEnv['SystemRoot'] = Join-Path $pRoot 'system-root'
                $hostileEnv['WINDIR'] = Join-Path $pRoot 'system-root'
            }

            $cases = @(
                @{ name = 'ping'; message = @{ action = 'ping' } },
                @{ name = 'check'; message = @{ action = 'check'; domains = @($learned, 'unlisted1.parity.invalid') } },
                @{ name = 'get-navigation-policy'; message = @{ action = 'get-navigation-policy'; domains = @($learned) } },
                @{ name = 'get-signed-policy'; message = @{ action = 'get-signed-policy' } },
                @{ name = 'get-config'; message = @{ action = 'get-config' } },
                @{ name = 'get-machine-token'; message = @{ action = 'get-machine-token' } },
                @{ name = 'get-policy-version'; message = @{ action = 'get-policy-version' } },
                @{ name = 'get-allowed-paths'; message = @{ action = 'get-allowed-paths' } },
                @{ name = 'get-blocked-paths'; message = @{ action = 'get-blocked-paths' } },
                @{ name = 'get-blocked-subdomains'; message = @{ action = 'get-blocked-subdomains' } }
            )

            $previous = @{}
            foreach ($name in $hostileEnv.Keys) {
                $previous[$name] = [System.Environment]::GetEnvironmentVariable($name, 'Process')
            }
            $previousLocalAppData = $env:LOCALAPPDATA
            try {
                $env:LOCALAPPDATA = Join-Path $restrictive.Root 'localappdata'
                foreach ($name in $hostileEnv.Keys) {
                    if ($name -like 'OPENPATH_*' -or $name -like 'CAPTIVE_PORTAL_*') {
                        [System.Environment]::SetEnvironmentVariable($name, $null, 'Process')
                    }
                }
                $clean = @(Invoke-NativeHostParitySession `
                        -FilePath $script:ParityHostCommand.FilePath `
                        -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $restrictive.Native 'OpenPath-NativeHost.ps1')) `
                        -Cases $cases `
                        -PerMessageTimeoutSeconds 60)

                foreach ($name in $hostileEnv.Keys) {
                    [System.Environment]::SetEnvironmentVariable($name, [string]$hostileEnv[$name], 'Process')
                }
                $hostile = @(Invoke-NativeHostParitySession `
                        -FilePath $script:ParityHostCommand.FilePath `
                        -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $restrictive.Native 'OpenPath-NativeHost.ps1')) `
                        -Cases $cases `
                        -PerMessageTimeoutSeconds 60)
            }
            finally {
                $env:LOCALAPPDATA = $previousLocalAppData
                foreach ($name in $hostileEnv.Keys) {
                    [System.Environment]::SetEnvironmentVariable($name, $previous[$name], 'Process')
                }
            }

            $cleanNavigation = @($clean | Where-Object { $_.name -eq 'get-navigation-policy' })[0].response
            $hostileNavigation = @($hostile | Where-Object { $_.name -eq 'get-navigation-policy' })[0].response
            $cleanNavigation.results[0].embedded_only | Should -BeTrue
            $hostileNavigation.results[0].embedded_only | Should -BeTrue
            for ($index = 0; $index -lt $cases.Count; $index++) {
                $difference = Compare-NativeHostParityValue `
                    -Reference $clean[$index].response `
                    -Candidate $hostile[$index].response `
                    -MaskedKeys $script:ParityMaskedKeys `
                    -ListFields $script:ParityListFields
                $difference | Should -Be '' -Because $cases[$index].name
            }
        }
    }

    Context 'Comparison rules' {
        It 'Treats a single-element array and its element as equivalent' {
            (Compare-NativeHostParityValue -Reference @('one') -Candidate 'one') | Should -Be ''
            (Compare-NativeHostParityValue -Reference 'one' -Candidate @('one')) | Should -Be ''
            (Compare-NativeHostParityValue -Reference @('one', 'two') -Candidate 'one') | Should -Not -Be ''
            (Compare-NativeHostParityValue -Reference 'one' -Candidate 'two') | Should -Not -Be ''
        }

        It 'Equates an empty string, empty object and empty list on list fields only (Phase 5.3 P1)' {
            $listFields = @(Get-NativeHostParityListFields)
            (Compare-NativeHostParityValue -Reference '' -Candidate @() -KeyName 'bootstrapHosts' -ListFields $listFields) | Should -Be ''
            (Compare-NativeHostParityValue -Reference @() -Candidate $null -KeyName 'bootstrapHosts' -ListFields $listFields) | Should -Be ''
            # Windows PowerShell 5.1 renders empty recovery lists as {}.
            (Compare-NativeHostParityValue -Reference ('{}' | ConvertFrom-Json) -Candidate @() -KeyName 'bootstrapHosts' -ListFields $listFields) | Should -Be ''
            (Compare-NativeHostParityValue -Reference ('{}' | ConvertFrom-Json) -Candidate 'portal.parity.invalid' -KeyName 'bootstrapHosts' -ListFields $listFields) | Should -Not -Be ''
            (Compare-NativeHostParityValue -Reference '' -Candidate @('x') -KeyName 'bootstrapHosts' -ListFields $listFields) | Should -Not -Be ''
            (Compare-NativeHostParityValue -Reference '' -Candidate @() -KeyName 'someOtherField' -ListFields $listFields) | Should -Not -Be ''
        }

        It 'Treats null and an empty array as equivalent but not a value' {
            (Compare-NativeHostParityValue -Reference $null -Candidate @()) | Should -Be ''
            (Compare-NativeHostParityValue -Reference @() -Candidate $null) | Should -Be ''
            (Compare-NativeHostParityValue -Reference $null -Candidate @('x')) | Should -Not -Be ''
        }

        It 'Masks only the documented nondeterministic keys' {
            (Compare-NativeHostParityValue -Reference 'a' -Candidate 'b' -KeyName 'expiresAt' -MaskedKeys @('expiresAt')) | Should -Be ''
            (Compare-NativeHostParityValue -Reference 'a' -Candidate 'b' -KeyName 'source') | Should -Not -Be ''
            (Compare-NativeHostParityValue -Reference 'a' -Candidate 'b' -KeyName 'state') | Should -Not -Be ''
        }
    }

    Context 'Rust prebuilt host equivalence' -Skip:(-not $script:ParityPrebuiltAvailable) {
        It 'Stages the Rust prebuilt executable into the fixture' {
            $script:ParityCandidateExecutable | Should -Not -BeNullOrEmpty
        }

        It 'Answers the same persistent session as the PowerShell host' {
            $script:ParityCandidateResponses.Count | Should -Be $script:ParityCases.Count
        }

        It 'Matches the reference: <ParityName>' -TestCases (@($script:ParityCases | ForEach-Object { @{ ParityCase = $_; ParityName = $_.name } })) -Skip:(-not $script:ParityPrebuiltAvailable) {
            param($ParityCase)
            $reference = @($script:ParityReferenceResponses | Where-Object { $_.name -eq $ParityCase.name })
            $candidate = @($script:ParityCandidateResponses | Where-Object { $_.name -eq $ParityCase.name })
            $reference.Count | Should -Be 1
            $candidate.Count | Should -Be 1
            $candidate[0].response | Should -Not -BeNullOrEmpty -Because $ParityCase.name
            $difference = Compare-NativeHostParityValue -Reference $reference[0].response -Candidate $candidate[0].response -MaskedKeys $script:ParityMaskedKeys -ListFields $script:ParityListFields
            if ($difference) {
                # Full evidence in the job log: the assertion message is budget-capped.
                Write-Host ("PARITY-DIFF " + $ParityCase.name + " :: " + $difference)
                Write-Host ("PARITY-REF " + $ParityCase.name + " :: " + (($reference[0].response | ConvertTo-Json -Depth 10 -Compress)))
                Write-Host ("PARITY-CAND " + $ParityCase.name + " :: " + (($candidate[0].response | ConvertTo-Json -Depth 10 -Compress)))
            }
            $difference | Should -Be '' -Because $ParityCase.name
        }

        It 'Fails closed on malformed JSON like the reference' -Skip:(-not $script:ParityPrebuiltAvailable) {
            $process = Start-NativeHostParityProcess -FilePath $script:ParityCandidateExecutable
            try {
                Write-NativeHostParityFrame -Process $process -Json '{"action":"ping",'
                $response = Read-NativeHostParityFrame -Process $process -TimeoutSeconds 30
                $response | Should -Not -BeNullOrEmpty
                $response.success | Should -BeFalse
                ([string]$response.error).Length | Should -BeGreaterThan 0
            }
            finally {
                try { $process.StandardInput.Close() } catch { }
                if (-not $process.WaitForExit(10000)) { try { $process.Kill($true) } catch { } }
                $process.Dispose()
            }
        }

        It 'Closes the Rust host session on an oversized frame like the reference' {
            $process = Start-NativeHostParityProcess -FilePath $script:ParityCandidateExecutable
            try {
                $process.StandardInput.BaseStream.Write([System.BitConverter]::GetBytes([int](2MB)), 0, 4)
                $payload = [System.Text.Encoding]::UTF8.GetBytes('{"action":"ping"}')
                $process.StandardInput.BaseStream.Write($payload, 0, $payload.Length)
                $process.StandardInput.BaseStream.Flush()
                $process.WaitForExit(15000) | Should -BeTrue
            }
            finally {
                try { $process.StandardInput.Close() } catch { }
                if (-not $process.HasExited) { try { $process.Kill($true) } catch { } }
                $process.Dispose()
            }
        }
    }
}
