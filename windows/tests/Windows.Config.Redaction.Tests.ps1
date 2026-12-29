# OpenPath Windows config model and redaction tests

Describe "Common Redaction" {
    BeforeAll {
        . (Join-Path $PSScriptRoot ".." "lib" "internal" "Common.Redaction.ps1")
    }

    It "Redacts tokenized whitelist URLs while preserving the route shape" {
        $value = ConvertTo-OpenPathRedactedValue -Value "https://school.example/w/machine-token-123/whitelist.txt?etag=abc"

        $value | Should -Be "https://school.example/w/[redacted]/whitelist.txt?etag=abc"
        $value | Should -Not -Match "machine-token-123"
    }

    It "Leaves nonsensitive scalar values unchanged" {
        ConvertTo-OpenPathRedactedValue -Value "https://school.example/api" | Should -Be "https://school.example/api"
        ConvertTo-OpenPathRedactedValue -Value "classroom-123" | Should -Be "classroom-123"
        ConvertTo-OpenPathRedactedValue -Value 42 | Should -Be 42
    }

    It "Redacts nested object values without changing nonsensitive fields" {
        $redacted = ConvertTo-OpenPathRedactedObject -InputObject ([PSCustomObject]@{
                whitelistUrl = "https://school.example/w/machine-token-123/whitelist.txt"
                apiUrl = "https://school.example"
                nested = [PSCustomObject]@{
                    callback = "https://school.example/w/other-token/whitelist.txt"
                    classroom = "group-a"
                }
            })

        $redacted.whitelistUrl | Should -Be "https://school.example/w/[redacted]/whitelist.txt"
        $redacted.apiUrl | Should -Be "https://school.example"
        $redacted.nested.callback | Should -Be "https://school.example/w/[redacted]/whitelist.txt"
        $redacted.nested.classroom | Should -Be "group-a"
    }
}

Describe "Common Redaction of secret properties" {
    BeforeAll {
        . (Join-Path $PSScriptRoot ".." "lib" "internal" "Common.Redaction.ps1")
    }

    It "Redacts token and secret properties at any depth regardless of case" {
        $redacted = ConvertTo-OpenPathRedactedObject -InputObject ([PSCustomObject]@{
                requestToken = "request-secret"
                healthApiSecret = "health-secret"
                nested = [PSCustomObject]@{
                    RequestToken = "nested-request-secret"
                    machineToken = "machine-secret"
                }
                list = @(@{ REQUESTTOKEN = "list-request-secret"; enrollmentToken = "enrollment-secret" })
                tokenState = "configured"
            })

        ($redacted | ConvertTo-Json -Depth 10) | Should -Not -Match "-secret"
        $redacted.requestToken | Should -Be "[redacted]"
        $redacted.nested.machineToken | Should -Be "[redacted]"
        $redacted.list[0].enrollmentToken | Should -Be "[redacted]"
        $redacted.tokenState | Should -Be "configured"
    }

    It "Leaves an absent secret value empty" {
        $redacted = ConvertTo-OpenPathRedactedObject -InputObject ([PSCustomObject]@{
                requestToken = ""
                machineToken = $null
            })

        $redacted.requestToken | Should -Be ""
        $redacted.machineToken | Should -BeNullOrEmpty
    }

    It "Keeps dates and the shape of empty and single-item arrays" {
        $redacted = ConvertTo-OpenPathRedactedObject -InputObject ([PSCustomObject]@{
                decidedAtUtc = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc)
                domains = @("portal.example")
                allowlist = @()
            })

        $redacted.decidedAtUtc | Should -Be ([datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc))
        $json = $redacted | ConvertTo-Json -Depth 5 -Compress
        $json | Should -Match '"domains":\["portal\.example"\]'
        $json | Should -Match '"allowlist":\[\]'
    }
}

Describe "WEDU diagnostics snapshot redaction" {
    BeforeAll {
        . (Join-Path $PSScriptRoot ".." "lib" "internal" "Common.Redaction.ps1")
        $collector = Join-Path $PSScriptRoot ".." "scripts" "Collect-WeduCaptivePortalDiagnostics.ps1"
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($collector, [ref]$null, [ref]$null)
        $definition = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Copy-OpenPathDiagnosticFile'
            }, $true)
        . ([scriptblock]::Create($definition.Extent.Text))
    }

    BeforeEach {
        $bundle = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $bundle -Force | Out-Null
        $source = Join-Path $TestDrive 'config.json'
    }

    It "Copies config.json without its tokens" {
        Set-Content -LiteralPath $source -Value (@{
                apiUrl = "https://school.example"
                whitelistUrl = "https://school.example/w/url-secret/whitelist.txt"
                requestToken = "request-secret"
                healthApiSecret = "health-secret"
                captivePortalDomains = @("portal.example")
            } | ConvertTo-Json)

        $entry = Copy-OpenPathDiagnosticFile -Source $source -DestinationDirectory $bundle -Redaction Json

        $entry.copied | Should -BeTrue
        $text = Get-Content -LiteralPath $entry.destination -Raw
        $text | Should -Not -Match "-secret"
        $copy = $text | ConvertFrom-Json
        $copy.apiUrl | Should -Be "https://school.example"
        $copy.whitelistUrl | Should -Be "https://school.example/w/[redacted]/whitelist.txt"
        @($copy.captivePortalDomains) | Should -Be @("portal.example")
    }

    It "Copies a log with the tokens in its URLs removed" {
        Set-Content -LiteralPath $source -Value @(
            "Downloading https://school.example/w/url-secret/whitelist.txt"
            "GET https://school.example/sse?token=query-secret&v=1"
            "Update completed"
        )

        $entry = Copy-OpenPathDiagnosticFile -Source $source -DestinationDirectory $bundle -Redaction Text

        $text = Get-Content -LiteralPath $entry.destination -Raw
        $text | Should -Not -Match "-secret"
        $text | Should -Match "Update completed"
    }

    It "Leaves out a config that cannot be read as JSON, including an earlier copy" {
        Set-Content -LiteralPath $source -Value '{"requestToken": "request-secret",'
        $earlier = Join-Path $bundle (($source -replace '[:\\\/]+', '_').Trim('_'))
        Set-Content -LiteralPath $earlier -Value "request-secret"

        $entry = Copy-OpenPathDiagnosticFile -Source $source -DestinationDirectory $bundle -Redaction Json

        $entry.copied | Should -BeFalse
        @(Get-ChildItem -LiteralPath $bundle).Count | Should -Be 0
        ($entry | ConvertTo-Json) | Should -Not -Match "request-secret"
    }

    It "Leaves the file out when it cannot be redacted" {
        Set-Content -LiteralPath $source -Value "https://school.example/w/url-secret/whitelist.txt"
        Mock ConvertTo-OpenPathRedactedValue { throw "redaction unavailable" }

        $entry = Copy-OpenPathDiagnosticFile -Source $source -DestinationDirectory $bundle -Redaction Text

        $entry.copied | Should -BeFalse
        @(Get-ChildItem -LiteralPath $bundle).Count | Should -Be 0
    }
}

Describe "OpenPath Config Model" {
    BeforeAll {
        . (Join-Path $PSScriptRoot ".." "lib" "internal" "OpenPathConfig.Model.ps1")
    }

    It "Normalizes existing request setup config shapes without losing compatibility" {
        $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                requestApiUrl = "https://school.example/"
                whitelistUrl = "https://school.example/w/machine-token-123/whitelist.txt"
                classroom = "group-a"
                machineName = "lab-pc-01"
            })

        Get-OpenPathConfigValue -Config $config -Name "apiUrl" | Should -Be "https://school.example"
        Get-OpenPathConfigValue -Config $config -Name "requestApiUrl" | Should -Be "https://school.example"
        Get-OpenPathConfigValue -Config $config -Name "classroom" | Should -Be "group-a"
        Get-OpenPathConfigValue -Config $config -Name "classroomId" | Should -Be ""
        $config.PSObject.Properties["whitelistUrl"] | Should -Not -BeNullOrEmpty
    }

    It "Normalizes the embedded-only navigation guard kill switch to a boolean (<Case>)" -TestCases @(
        @{ Case = 'missing'; Value = $null; Expected = $false }
        @{ Case = 'true'; Value = $true; Expected = $true }
        @{ Case = 'false'; Value = $false; Expected = $false }
        @{ Case = 'text true'; Value = ' TRUE '; Expected = $true }
        @{ Case = 'text disabled'; Value = 'disabled'; Expected = $true }
        @{ Case = 'text false'; Value = 'false'; Expected = $false }
        @{ Case = 'number one'; Value = 1; Expected = $true }
    ) {
        param($Case, $Value, $Expected)
        $inputConfig = [PSCustomObject]@{}
        if ($null -ne $Value) {
            $inputConfig | Add-Member -NotePropertyName 'embeddedOnlyNavigationGuardDisabled' -NotePropertyValue $Value
        }

        $config = ConvertTo-OpenPathNormalizedConfig -Config $inputConfig

        $config.embeddedOnlyNavigationGuardDisabled | Should -BeOfType [bool]
        $config.embeddedOnlyNavigationGuardDisabled | Should -Be $Expected
    }

    It "Accepts existing classroomId request setup configs as valid" {
        $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl = "https://school.example"
                whitelistUrl = "https://school.example/w/machine-token-123/whitelist.txt"
                classroomId = "classroom-123"
            })

        $result = Test-OpenPathConfig -Config $config

        $result.Valid | Should -BeTrue
        @($result.MissingFields).Count | Should -Be 0
    }

    It "Accepts legacy non-tokenized http whitelist URLs as valid config" {
        $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl = "https://school.example"
                whitelistUrl = "https://school.example/export/group.txt"
                classroomId = "classroom-123"
            })

        $result = Test-OpenPathConfig -Config $config

        $result.Valid | Should -BeTrue
        @($result.MissingFields) | Should -Not -Contain "whitelistUrl"
    }

    It "Rejects plaintext http:// apiUrl and whitelistUrl" {
        $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl = "http://school.example"
                whitelistUrl = "http://school.example/w/machine-token-123/whitelist.txt"
                classroomId = "classroom-123"
            })

        $result = Test-OpenPathConfig -Config $config

        $result.Valid | Should -BeFalse
        @($result.MissingFields) | Should -Contain "apiUrl"
        @($result.MissingFields) | Should -Contain "whitelistUrl"
    }

    It "Accepts https and loopback http (dev) endpoints as secure" {
        (Test-OpenPathConfig -Config (ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                    apiUrl = "https://school.example"
                    whitelistUrl = "https://school.example/w/token/whitelist.txt"
                    classroomId = "classroom-123" }))).Valid | Should -BeTrue

        (Test-OpenPathConfig -Config (ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                    apiUrl = "http://localhost:3000"
                    whitelistUrl = "http://127.0.0.1:3000/w/token/whitelist.txt"
                    classroomId = "classroom-123" }))).Valid | Should -BeTrue
    }

    It "Normalizes hashtable config input using config keys" {
        $config = ConvertTo-OpenPathNormalizedConfig -Config @{
            requestApiUrl = "https://school.example/"
            whitelistUrl = "https://school.example/export/group.txt"
            classroomId = "classroom-123"
        }

        Get-OpenPathConfigValue -Config $config -Name "apiUrl" | Should -Be "https://school.example"
        Get-OpenPathConfigValue -Config $config -Name "requestApiUrl" | Should -Be "https://school.example"
        Get-OpenPathConfigValue -Config $config -Name "whitelistUrl" | Should -Be "https://school.example/export/group.txt"
        Get-OpenPathConfigValue -Config $config -Name "classroomId" | Should -Be "classroom-123"
    }

    It "Keeps Set-OpenPathConfigValue semantics for existing and new properties" {
        $config = [PSCustomObject]@{ apiUrl = "https://old.example" }

        Set-OpenPathConfigValue -Config $config -Name "apiUrl" -Value "https://new.example"
        Set-OpenPathConfigValue -Config $config -Name "classroomId" -Value "classroom-123"

        $config.apiUrl | Should -Be "https://new.example"
        $config.classroomId | Should -Be "classroom-123"
    }

    It "Cleans control characters, NULs and line breaks in brand names" {
        ConvertTo-OpenPathBrandName -Name ("Example" + [char]0 + "School") | Should -Be "Example School"
        ConvertTo-OpenPathBrandName -Name ("A" + [char]1 + [char]31 + [char]127 + "B") | Should -Be "A B"
        $breaks = "Line" + [char]13 + [char]10 + "Two" + [char]0x0085 + "Three" + [char]0x2028 + "Four" + [char]0x2029 + "Five"
        ConvertTo-OpenPathBrandName -Name $breaks | Should -Be "Line Two Three Four Five"
        ConvertTo-OpenPathBrandName -Name "  A   B  " | Should -Be "A B"
    }

    It "Returns an empty brand name for non-textual input" {
        ConvertTo-OpenPathBrandName -Name $null | Should -Be ""
        ConvertTo-OpenPathBrandName -Name 42 | Should -Be ""
        ConvertTo-OpenPathBrandName -Name @("a") | Should -Be ""
        ConvertTo-OpenPathBrandName -Name ([PSCustomObject]@{ brandName = "Example School" }) | Should -Be ""
        ConvertTo-OpenPathBrandName -Name ([System.Text.StringBuilder]::new("Example")) | Should -Be ""
    }

    It "Limits the brand name to 40 UTF-16 units without splitting a surrogate pair" {
        ConvertTo-OpenPathBrandName -Name ("a" * 41) | Should -Be ("a" * 40)

        $pair = [char]::ConvertFromUtf32(0x1F600)
        ConvertTo-OpenPathBrandName -Name ("a" * 38 + $pair) | Should -Be ("a" * 38 + $pair)
        ConvertTo-OpenPathBrandName -Name ("a" * 39 + $pair) | Should -Be ("a" * 39)
        ConvertTo-OpenPathBrandName -Name ("a" * 39 + $pair + "b") | Should -Be ("a" * 39)
    }

    It "Discards orphan surrogate code units from brand names" {
        $orphan = "A" + [char]0xD800 + "B" + [char]0xDC00 + "C"
        ConvertTo-OpenPathBrandName -Name $orphan | Should -Be "ABC"
        ConvertTo-OpenPathBrandName -Name ([char]0xD800) | Should -Be ""
    }

    It "Uses the cleaned config brand name or falls back to OpenPath without throwing" {
        $brand = "Centro " + [char]0x00F1 + "and" + [char]0x00FA
        (Get-OpenPathBrandName -Config ([PSCustomObject]@{ brandName = ("  Centro   " + [char]0x00F1 + "and" + [char]0x00FA + "  ") })) | Should -Be $brand
        (Get-OpenPathBrandName -Config ([PSCustomObject]@{ brandName = 42 })) | Should -Be "OpenPath"
        (Get-OpenPathBrandName -Config ([PSCustomObject]@{ brandName = (" " + [char]0 + " ") })) | Should -Be "OpenPath"
        (Get-OpenPathBrandName -Config ([PSCustomObject]@{})) | Should -Be "OpenPath"
        (Get-OpenPathBrandName -Config $null) | Should -Be "OpenPath"
        (Get-OpenPathBrandName -Config "not a config object") | Should -Be "OpenPath"
        (Get-OpenPathBrandName -Config @{ brandName = "Example School" }) | Should -Be "Example School"
    }
}
