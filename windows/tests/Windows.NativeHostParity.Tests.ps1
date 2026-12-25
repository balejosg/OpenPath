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
        # Each host session counts heartbeats in its own file; the variable is
        # read by the host process, so it is set right before each session starts.
        $script:ParityPreviousActivityPath = $env:OPENPATH_BROWSER_ACTIVITY_PATH
        $script:ParityReferenceActivityPath = Join-Path $script:ParityReferenceFixture.Root 'browser-activity.json'
        $script:ParityCandidateActivityPath = Join-Path $script:ParityCandidateFixture.Root 'browser-activity.json'
        $env:OPENPATH_BROWSER_ACTIVITY_PATH = $script:ParityReferenceActivityPath
        $script:ParityReferenceResponses = @(Invoke-NativeHostParitySession `
                -FilePath $script:ParityHostCommand.FilePath `
                -Arguments (@($script:ParityHostCommand.Arguments) + (Join-Path $script:ParityReferenceFixture.Native 'OpenPath-NativeHost.ps1')) `
                -Cases $script:ParityCases `
                -PerMessageTimeoutSeconds 60 `
                -TouchFilesByCase $referenceTouch)
        $script:ParityCandidateExecutable = ''
        if ($script:ParityPrebuiltAvailable) {
            $script:ParityCandidateExecutable = Build-NativeHostParityExecutable -NativeRoot $script:ParityCandidateFixture.Native -PrebuiltPath (Get-NativeHostParityPrebuiltPath)
        }
        $script:ParityCandidateResponses = @()
        if ($script:ParityCandidateExecutable) {
            $candidateTouch = @{ 'recover-recent-success' = (Join-Path $script:ParityCandidateFixture.Data 'captive-portal-active.json') }
            $env:OPENPATH_BROWSER_ACTIVITY_PATH = $script:ParityCandidateActivityPath
            $script:ParityCandidateResponses = @(Invoke-NativeHostParitySession `
                    -FilePath $script:ParityCandidateExecutable `
                    -Cases $script:ParityCases `
                    -PerMessageTimeoutSeconds 60 `
                    -TouchFilesByCase $candidateTouch)
        }
        $env:OPENPATH_BROWSER_ACTIVITY_PATH = $script:ParityPreviousActivityPath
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
