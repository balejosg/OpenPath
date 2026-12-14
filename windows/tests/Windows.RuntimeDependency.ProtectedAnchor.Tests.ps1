# Runtime dependencies of pages that are both teacher-allowed and protected.
#
# OpenPath appends its own control-plane/download hosts to the effective
# whitelist. A protected host may anchor runtime dependencies only when the
# downloaded rules name it; hosts OpenPath added on its own never may.
# Pure-logic Pester coverage (pwsh 7 + Pester 5, no Windows-only cmdlets).

Describe 'Runtime dependencies anchored on protected hosts' {
    BeforeAll {
        $script:internalLib = Join-Path $PSScriptRoot '..' 'lib' 'internal'
        $script:previousOpenPathRoot = $script:OpenPathRoot
        $script:previousOverlayPath = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH

        function Get-OpenPathProtectedDomains { @('downloads.vendor.example', 'control.example') }
        function Write-OpenPathLog {
            param([string]$Message, [string]$Level = 'INFO')
            $script:capturedLogs += [string]$Message
        }
        function Test-OpenPathDomainFormat { param([string]$Domain) return [bool]$Domain }

        . (Join-Path $script:internalLib 'CapabilityStorage.ps1')
        function Test-OpenPathCapabilityStorageAcl { param([string]$Path, [string]$Profile) return $true }
        function Set-OpenPathCapabilityStorageAcl { param([string]$Path, [string]$Profile) }
        . (Join-Path $script:internalLib 'Common.Whitelist.Sections.ps1')
        . (Join-Path $script:internalLib 'Common.Whitelist.ps1')
        . (Join-Path $script:internalLib 'RuntimeDependency.Policy.ps1')
        . (Join-Path $script:internalLib 'RuntimeDependency.Overlay.ps1')

        function Invoke-Candidate {
            param([string]$Anchor, [string]$Dependency, [string[]]$Explicit = @())
            return (Test-OpenPathRuntimeDependencyCandidate `
                    -Message ([PSCustomObject]@{ anchorHost = $Anchor; dependencyHost = $Dependency; requestType = 'script' }) `
                    -WhitelistedDomains @('school.example', 'downloads.vendor.example', 'control.example') `
                    -ExplicitDomains $Explicit `
                    -SkipOverlayCheck)
        }
    }

    AfterAll {
        $script:OpenPathRoot = $script:previousOpenPathRoot
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $script:previousOverlayPath
    }

    BeforeEach {
        $script:capturedLogs = @()
        $dataDir = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        $script:whitelistPath = Join-Path $dataDir 'whitelist.txt'
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = Join-Path $dataDir 'runtime-dependency-overlay.json'
    }

    Context 'Candidate validation' {
        It 'Accepts a dependency of a protected page that the downloaded rules allow' {
            (Invoke-Candidate -Anchor 'downloads.vendor.example' -Dependency 'cdn.vendor-assets.example' -Explicit @('school.example', 'downloads.vendor.example')).Valid | Should -BeTrue
        }

        It 'Rejects a protected anchor that only OpenPath added' {
            $candidate = Invoke-Candidate -Anchor 'downloads.vendor.example' -Dependency 'cdn.vendor-assets.example' -Explicit @('school.example')
            $candidate.Valid | Should -BeFalse
            $candidate.Result.error | Should -Be 'Protected hosts are not accepted as runtime dependencies'
        }

        It 'Rejects a protected anchor when the rule origin is unknown' {
            (Invoke-Candidate -Anchor 'downloads.vendor.example' -Dependency 'cdn.vendor-assets.example').Valid | Should -BeFalse
        }

        It 'Never accepts a protected host as the dependency, even from an allowed page' {
            $candidate = Invoke-Candidate -Anchor 'downloads.vendor.example' -Dependency 'control.example' -Explicit @('downloads.vendor.example')
            $candidate.Valid | Should -BeFalse
            $candidate.Result.error | Should -Be 'Protected hosts are not accepted as runtime dependencies'
        }
    }

    Context 'Compiled native host' {
        BeforeAll {
            # The host class is internal, so it can only be reached through -PassThru.
            $source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'native-host' 'OpenPathNativeHost.cs') -Raw
            $script:hostType = Add-Type -TypeDefinition $source -IgnoreWarnings -WarningAction SilentlyContinue -PassThru |
                Where-Object { $_.FullName -eq 'OpenPathNativeHost.Program' }
            $script:privateStatic = [System.Reflection.BindingFlags]'NonPublic,Static'

            function Invoke-HostMethod {
                param([string]$Name, [object[]]$Arguments)
                return , $script:hostType.GetMethod($Name, $script:privateStatic).Invoke($null, $Arguments)
            }
            function Get-HostField {
                param([object]$Object, [string]$Name)
                return , $Object.GetType().GetField($Name).GetValue($Object)
            }
            function Test-HostCandidate {
                param([string]$Anchor, [string]$Dependency, [string[]]$Lines)
                $jsonType = $script:hostType.GetNestedType('JsonObject', [System.Reflection.BindingFlags]::NonPublic)
                $message = [Activator]::CreateInstance($jsonType)
                foreach ($pair in @(@('anchorHost', $Anchor), @('dependencyHost', $Dependency), @('requestType', 'script'))) {
                    [void]$jsonType.GetMethod('Set').Invoke($message, [object[]]$pair)
                }
                $sections = Invoke-HostMethod -Name 'ParseWhitelistLines' -Arguments @(, $Lines)
                $whitelistSet = Invoke-HostMethod -Name 'BuildWhitelistSet' -Arguments @(, (Get-HostField $sections 'Whitelist'))
                $blockedSet = Invoke-HostMethod -Name 'BuildBlockedSubdomainSet' -Arguments @(, (Get-HostField $sections 'BlockedSubdomains'))
                $protectedSet = Invoke-HostMethod -Name 'BuildProtectedHosts' -Arguments @($null)
                $validation = Invoke-HostMethod -Name 'ValidateCandidate' -Arguments @($message, $sections, $null, $whitelistSet, $protectedSet, $blockedSet, 'test', $true)
                return (Get-HostField $validation 'Valid')
            }
        }

        It 'Accepts a dependency of a protected page only when the downloaded rules allow the page' {
            $explicit = @('## WHITELIST', 'microsoft.com', '## IMPLICIT-DOMAINS')
            $implicit = @('## WHITELIST', 'microsoft.com', '## IMPLICIT-DOMAINS', 'microsoft.com')
            $unknown = @('## WHITELIST', 'microsoft.com')

            Test-HostCandidate -Anchor 'www.microsoft.com' -Dependency 'cdn.vendor-assets.example' -Lines $explicit | Should -BeTrue
            Test-HostCandidate -Anchor 'www.microsoft.com' -Dependency 'cdn.vendor-assets.example' -Lines $implicit | Should -BeFalse
            Test-HostCandidate -Anchor 'www.microsoft.com' -Dependency 'cdn.vendor-assets.example' -Lines $unknown | Should -BeFalse
            Test-HostCandidate -Anchor 'www.microsoft.com' -Dependency 'download.mozilla.org' -Lines $explicit | Should -BeFalse
        }
    }

    Context 'Rule origin in the whitelist file' {
        It 'Round-trips which domains OpenPath added on its own' {
            $content = ConvertTo-OpenPathWhitelistFileContent `
                -Whitelist @('school.example', 'downloads.vendor.example', 'control.example') `
                -ImplicitDomains @('control.example')
            $sections = Get-OpenPathWhitelistSectionsFromLines -Lines @($content -split '\r?\n')

            $sections.Whitelist | Should -Be @('school.example', 'downloads.vendor.example', 'control.example')
            $sections.ExplicitWhitelist | Should -Be @('school.example', 'downloads.vendor.example')
        }

        It 'Keeps every rule explicit when OpenPath added none' {
            $content = ConvertTo-OpenPathWhitelistFileContent -Whitelist @('school.example') -ImplicitDomains @()
            (Get-OpenPathWhitelistSectionsFromLines -Lines @($content -split '\r?\n')).ExplicitWhitelist | Should -Be @('school.example')
        }

        It 'Reports no explicit rules for a file written before the origin was recorded' {
            $sections = Get-OpenPathWhitelistSectionsFromLines -Lines @('## WHITELIST', 'downloads.vendor.example')
            @($sections.ExplicitWhitelist).Count | Should -Be 0
            $sections.Whitelist | Should -Be @('downloads.vendor.example')
        }
    }

    Context 'Overlay' {
        BeforeAll {
            function New-ProtectedAnchorEntry {
                $now = [DateTimeOffset]::UtcNow
                return [PSCustomObject]@{
                    dependencyHost = 'cdn.vendor-assets.example'
                    anchorHost = 'downloads.vendor.example'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-30).ToString('o')
                    lastSeen = $now.AddMinutes(-30).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
            }
        }

        It 'Learns the dependency and keeps it on the next batch' {
            $first = Update-OpenPathRuntimeDependencyOverlay `
                -Requests @([PSCustomObject]@{ anchorHost = 'downloads.vendor.example'; dependencyHost = 'cdn.vendor-assets.example'; requestType = 'script' }) `
                -WhitelistedDomains @('downloads.vendor.example') -ExplicitDomains @('downloads.vendor.example')
            $first.Processed | Should -Be 1

            $second = Update-OpenPathRuntimeDependencyOverlay -Entries $first.Entries `
                -WhitelistedDomains @('downloads.vendor.example') -ExplicitDomains @('downloads.vendor.example')
            $second.Entries.dependencyHost | Should -Be @('cdn.vendor-assets.example')
        }

        It 'Stops resolving the dependency once the rule is removed' {
            @{ version = 1; generation = 1; appliedGeneration = 1; entries = @(New-ProtectedAnchorEntry) } |
                ConvertTo-Json -Depth 6 | Set-Content -Path $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH -Encoding UTF8
            $whitelist = @('school.example', 'downloads.vendor.example')

            ConvertTo-OpenPathWhitelistFileContent -Whitelist $whitelist -ImplicitDomains @() | Set-Content -Path $script:whitelistPath -Encoding UTF8
            @(Get-OpenPathRuntimeDependencyDomains -WhitelistedDomains $whitelist) | Should -Be @('cdn.vendor-assets.example')

            ConvertTo-OpenPathWhitelistFileContent -Whitelist $whitelist -ImplicitDomains @('downloads.vendor.example') | Set-Content -Path $script:whitelistPath -Encoding UTF8
            @(Get-OpenPathRuntimeDependencyDomains -WhitelistedDomains $whitelist).Count | Should -Be 0
        }

        It 'Logs why a request was rejected, once per pair and bounded per batch' {
            $requests = @(1..3 | ForEach-Object { [PSCustomObject]@{ anchorHost = 'downloads.vendor.example'; dependencyHost = 'cdn.vendor-assets.example'; requestType = 'script' } })
            $requests += @(1..40 | ForEach-Object { [PSCustomObject]@{ anchorHost = 'unknown.example'; dependencyHost = "dep$_.example"; requestType = 'script' } })
            $result = Update-OpenPathRuntimeDependencyOverlay -Requests $requests -WhitelistedDomains @('downloads.vendor.example') -ExplicitDomains @()

            $result.Rejected | Should -Be 43
            @($script:capturedLogs | Where-Object { $_ -match 'runtime-dependency rejected: reason=Protected hosts are not accepted as runtime dependencies anchor=downloads\.vendor\.example dependency=cdn\.vendor-assets\.example' }).Count | Should -Be 1
            @($script:capturedLogs | Where-Object { $_ -match 'runtime-dependency rejected:' }).Count | Should -Be 10
            @($script:capturedLogs | Where-Object { $_ -match '31 more' }).Count | Should -Be 1
        }
    }
}
