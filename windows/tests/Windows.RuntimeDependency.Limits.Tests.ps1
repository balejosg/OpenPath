# Runtime dependency overlay limits and audit trail.
#
# Pure-logic Pester coverage (pwsh 7 + Pester 5, no Windows-only cmdlets).
# Every test isolates $script:OpenPathRoot under $TestDrive and passes an
# explicit audit path so nothing under C:\OpenPath is touched.

Describe 'Runtime dependency overlay limits' {
    BeforeAll {
        $script:internalLib = Join-Path $PSScriptRoot '..' 'lib' 'internal'
        $script:previousOpenPathRoot = $script:OpenPathRoot
        $script:previousAuditPath = $env:OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH
        $script:previousMaxPerAnchor = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_MAX_PER_ANCHOR
        $script:previousRateLimit = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_LIMIT
        $script:previousRateWindow = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_WINDOW_MINUTES
        $script:previousOverlayPath = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH
        $script:previousQueuePath = $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH

        . (Join-Path $script:internalLib 'CapabilityStorage.ps1')
        . (Join-Path $script:internalLib 'RuntimeDependency.Policy.ps1')

        # The audit file ACL is a Windows-only operation. Stub the shared ACL
        # helpers so the Linux lane can assert that the restricted profile is
        # requested without running icacls.
        $script:auditAclProfiles = [System.Collections.Generic.List[string]]::new()
        function Test-OpenPathCapabilityStorageAcl {
            param([string]$Path, [string]$Profile)
            return $false
        }
        function Set-OpenPathCapabilityStorageAcl {
            param([string]$Path, [string]$Profile)
            [void]$script:auditAclProfiles.Add($Profile)
        }
        function Write-OpenPathLog {
            param([string]$Message, [string]$Level = 'INFO')
            $script:capturedLogs += [string]$Message
        }
        $script:capturedLogs = @()

        . (Join-Path $script:internalLib 'RuntimeDependency.Overlay.ps1')
        . (Join-Path $script:internalLib 'RuntimeDependency.Queue.ps1')
    }

    AfterAll {
        $script:OpenPathRoot = $script:previousOpenPathRoot
        $env:OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH = $script:previousAuditPath
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_MAX_PER_ANCHOR = $script:previousMaxPerAnchor
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_LIMIT = $script:previousRateLimit
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_WINDOW_MINUTES = $script:previousRateWindow
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $script:previousOverlayPath
        $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH = $script:previousQueuePath
    }

    BeforeEach {
        $script:OpenPathRoot = Join-Path $TestDrive ('openpath-root-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:OpenPathRoot 'data') -Force | Out-Null
        $env:OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH = $null
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_MAX_PER_ANCHOR = $null
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_LIMIT = $null
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_WINDOW_MINUTES = $null
        $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $null
        $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH = $null
        $script:capturedLogs = @()
        $script:auditAclProfiles.Clear()
    }

    Context 'Per-anchor live dependency limit' {
        It 'Rejects a new dependency when the anchor already has its maximum live dependencies' {
            $auditPath = Join-Path $TestDrive 'audit-anchor.log'
            $now = [DateTimeOffset]::UtcNow
            $entries = @(
                [PSCustomObject]@{
                    dependencyHost = 'dep-one.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-30).ToString('o')
                    lastSeen = $now.AddMinutes(-30).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                },
                [PSCustomObject]@{
                    dependencyHost = 'dep-two.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('image')
                    firstSeen = $now.AddMinutes(-20).ToString('o')
                    lastSeen = $now.AddMinutes(-20).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                },
                [PSCustomObject]@{
                    dependencyHost = 'dep-three.example.net'
                    anchorHost = 'anchor-two.example.com'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-10).ToString('o')
                    lastSeen = $now.AddMinutes(-10).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
            )

            $result = Update-OpenPathRuntimeDependencyOverlay `
                -Entries $entries `
                -Requests @(
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'dep-new.example.net'; requestType = 'script' },
                    [PSCustomObject]@{ anchorHost = 'anchor-two.example.com'; dependencyHost = 'dep-four.example.net'; requestType = 'image' }
                ) `
                -WhitelistedDomains @('anchor-one.example.com', 'anchor-two.example.com') `
                -BlockedSubdomains @() `
                -Capacity 100 `
                -TtlDays 7 `
                -MaxPerAnchor 2 `
                -RateLimit 100 `
                -RateWindowMinutes 5 `
                -AuditPath $auditPath

            $result.LimitRejected | Should -Be 1
            $result.Rejected | Should -Be 1
            $result.Processed | Should -Be 1
            $result.Entries.dependencyHost | Should -Not -Contain 'dep-new.example.net'
            $result.Entries.dependencyHost | Should -Contain 'dep-four.example.net'
            $result.Rejections.Count | Should -Be 1
            $result.Rejections[0].Reason | Should -Be 'anchor-capacity'
            $result.Rejections[0].Error | Should -Match 'anchor'

            $lines = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
            $lines.Count | Should -Be 2
            @($lines | Where-Object { $_ -match 'event=rejected anchor=anchor-one\.example\.com dependency=dep-new\.example\.net type=script reason=anchor-capacity' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -match 'event=accepted anchor=anchor-two\.example\.com dependency=dep-four\.example\.net type=image reason=new-dependency' }).Count | Should -Be 1
        }

        It 'Allows an existing pair to refresh without counting it as a new acceptance' {
            $auditPath = Join-Path $TestDrive 'audit-refresh.log'
            $now = [DateTimeOffset]::UtcNow
            $entries = @(
                [PSCustomObject]@{
                    dependencyHost = 'dep-one.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-30).ToString('o')
                    lastSeen = $now.AddMinutes(-30).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                },
                [PSCustomObject]@{
                    dependencyHost = 'dep-two.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('image')
                    firstSeen = $now.AddMinutes(-20).ToString('o')
                    lastSeen = $now.AddMinutes(-20).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
            )

            $result = Update-OpenPathRuntimeDependencyOverlay `
                -Entries $entries `
                -Requests @(
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'dep-one.example.net'; requestType = 'xmlhttprequest' }
                ) `
                -WhitelistedDomains @('anchor-one.example.com') `
                -BlockedSubdomains @() `
                -Capacity 100 `
                -TtlDays 7 `
                -MaxPerAnchor 2 `
                -RateLimit 100 `
                -RateWindowMinutes 5 `
                -AuditPath $auditPath

            $result.LimitRejected | Should -Be 0
            $result.Processed | Should -Be 1
            $refreshed = @($result.Entries | Where-Object { $_.dependencyHost -eq 'dep-one.example.net' })[0]
            @($refreshed.requestTypes) | Should -Contain 'xmlhttprequest'
            Test-Path -LiteralPath $auditPath | Should -BeFalse
        }
    }

    Context 'Machine-wide new dependency rate limit' {
        It 'Rejects new dependencies once the sliding window limit is reached' {
            $auditPath = Join-Path $TestDrive 'audit-rate.log'
            $now = [DateTimeOffset]::UtcNow
            $entries = @(
                [PSCustomObject]@{
                    dependencyHost = 'recent-one.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-1).ToString('o')
                    lastSeen = $now.AddMinutes(-1).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                },
                [PSCustomObject]@{
                    dependencyHost = 'recent-two.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('image')
                    firstSeen = $now.AddMinutes(-2).ToString('o')
                    lastSeen = $now.AddMinutes(-2).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                },
                [PSCustomObject]@{
                    dependencyHost = 'old-one.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('font')
                    firstSeen = $now.AddMinutes(-30).ToString('o')
                    lastSeen = $now.AddMinutes(-30).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
            )

            $result = Update-OpenPathRuntimeDependencyOverlay `
                -Entries $entries `
                -Requests @(
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'new-one.example.net'; requestType = 'script' },
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'new-two.example.net'; requestType = 'script' },
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'new-three.example.net'; requestType = 'script' }
                ) `
                -WhitelistedDomains @('anchor-one.example.com') `
                -BlockedSubdomains @() `
                -Capacity 100 `
                -TtlDays 7 `
                -MaxPerAnchor 100 `
                -RateLimit 3 `
                -RateWindowMinutes 5 `
                -AuditPath $auditPath

            $result.LimitRejected | Should -Be 2
            $result.Rejected | Should -Be 2
            $result.Processed | Should -Be 1
            $result.Entries.dependencyHost | Should -Contain 'new-one.example.net'
            $result.Entries.dependencyHost | Should -Not -Contain 'new-two.example.net'
            $result.Entries.dependencyHost | Should -Not -Contain 'new-three.example.net'
            @($result.Rejections | Where-Object { $_.Reason -eq 'rate-limit' }).Count | Should -Be 2
            @($result.Rejections | Where-Object { $_.Error -match 'rate limit' }).Count | Should -Be 2

            $lines = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
            $lines.Count | Should -Be 3
            @($lines | Where-Object { $_ -match 'event=accepted anchor=anchor-one\.example\.com dependency=new-one\.example\.net type=script reason=new-dependency' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -match 'event=rejected .* reason=rate-limit' }).Count | Should -Be 2
        }

        It 'Does not count entries whose firstSeen is outside the window' {
            $auditPath = Join-Path $TestDrive 'audit-rate-old.log'
            $now = [DateTimeOffset]::UtcNow
            $entries = @(
                [PSCustomObject]@{
                    dependencyHost = 'old-one.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-30).ToString('o')
                    lastSeen = $now.AddMinutes(-30).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
            )

            $result = Update-OpenPathRuntimeDependencyOverlay `
                -Entries $entries `
                -Requests @(
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'new-one.example.net'; requestType = 'script' }
                ) `
                -WhitelistedDomains @('anchor-one.example.com') `
                -BlockedSubdomains @() `
                -Capacity 100 `
                -TtlDays 7 `
                -MaxPerAnchor 100 `
                -RateLimit 1 `
                -RateWindowMinutes 5 `
                -AuditPath $auditPath

            $result.LimitRejected | Should -Be 0
            $result.Entries.dependencyHost | Should -Contain 'new-one.example.net'
        }
    }

    Context 'Queue wiring' {
        It 'Passes the configured limits and audit path from settings into the overlay update' {
            $auditPath = Join-Path $TestDrive 'audit-queue.log'
            $env:OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH = $auditPath
            $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_MAX_PER_ANCHOR = '1'
            $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_LIMIT = '100'
            $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_WINDOW_MINUTES = '5'

            $queuePath = Join-Path $TestDrive 'queue'
            New-Item -ItemType Directory -Path $queuePath -Force | Out-Null
            $now = [DateTimeOffset]::UtcNow
            $overlayPath = Get-OpenPathRuntimeDependencyOverlayPath
            Write-OpenPathRuntimeDependencyOverlay -Path $overlayPath -Entries @(
                [PSCustomObject]@{
                    dependencyHost = 'dep-one.example.net'
                    anchorHost = 'anchor-one.example.com'
                    requestTypes = @('script')
                    firstSeen = $now.AddMinutes(-10).ToString('o')
                    lastSeen = $now.AddMinutes(-10).ToString('o')
                    expiresAt = $now.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
            )

            $null = Write-OpenPathRuntimeDependencyQueueRequest `
                -AnchorHost 'anchor-one.example.com' `
                -DependencyHost 'dep-two.example.net' `
                -RequestType 'script' `
                -QueuePath $queuePath
            $null = Write-OpenPathRuntimeDependencyQueueRequest `
                -AnchorHost 'anchor-two.example.com' `
                -DependencyHost 'dep-three.example.net' `
                -RequestType 'image' `
                -QueuePath $queuePath

            $result = Invoke-OpenPathRuntimeDependencyQueue `
                -WhitelistedDomains @('anchor-one.example.com', 'anchor-two.example.com') `
                -BlockedSubdomains @() `
                -QueuePath $queuePath

            $result.LimitRejected | Should -Be 1
            $result.Rejected | Should -Be 1
            $result.Processed | Should -Be 1
            $result.Rejections[0].Reason | Should -Be 'anchor-capacity'
            $overlay = @(Read-OpenPathRuntimeDependencyOverlay -Path $overlayPath)
            $overlay.dependencyHost | Should -Contain 'dep-one.example.net'
            $overlay.dependencyHost | Should -Contain 'dep-three.example.net'
            $overlay.dependencyHost | Should -Not -Contain 'dep-two.example.net'
            $lines = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)
            @($lines | Where-Object { $_ -match 'event=rejected .* reason=anchor-capacity' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -match 'event=accepted .* reason=new-dependency' }).Count | Should -Be 1
        }
    }

    Context 'Hostile queue files' {
        BeforeAll {
            $script:validQueueJson = '{"anchorHost":"anchor-one.example.com","dependencyHost":"dep-valid.example.net","requestType":"script"}'

            function New-TestQueueFile {
                param([string]$Name, [AllowEmptyString()][string]$Content, [int]$AgeMinutes = 0)
                $path = Join-Path $script:hostileQueue $Name
                [System.IO.File]::WriteAllText($path, $Content)
                [System.IO.File]::SetLastWriteTimeUtc($path, [DateTime]::UtcNow.AddMinutes(-$AgeMinutes))
                return $path
            }

            function Invoke-TestQueueDrain {
                return (Invoke-OpenPathRuntimeDependencyQueue `
                        -WhitelistedDomains @('anchor-one.example.com') `
                        -BlockedSubdomains @() `
                        -QueuePath $script:hostileQueue)
            }

            function Get-TestOverlayDependency {
                return @(Read-OpenPathRuntimeDependencyOverlay | ForEach-Object { $_.dependencyHost })
            }
        }

        BeforeEach {
            $script:hostileQueue = Join-Path $TestDrive ('queue-' + [Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:hostileQueue -Force | Out-Null
            $env:OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH = Join-Path $script:OpenPathRoot 'audit.log'
        }

        It 'Processes the valid request and removes a truncated file next to it' {
            $bad = New-TestQueueFile -Name 'bad.json' -Content '{"anchorHost":"a.example"' -AgeMinutes 2
            $good = New-TestQueueFile -Name 'good.json' -Content $script:validQueueJson

            $result = Invoke-TestQueueDrain

            $result.Processed | Should -Be 1
            $result.Rejected | Should -Be 1
            Get-TestOverlayDependency | Should -Contain 'dep-valid.example.net'
            Test-Path -LiteralPath $bad | Should -BeFalse
            Test-Path -LiteralPath $good | Should -BeFalse
            @($script:capturedLogs | Where-Object { $_ -match 'Rejected runtime dependency queue request' }).Count | Should -Be 1
        }

        It 'Rejects and deletes <Kind> content without blocking the valid request' -ForEach @(
            @{ Kind = 'empty'; Content = '' }
            @{ Kind = 'whitespace'; Content = "  `r`n`t " }
            @{ Kind = 'invalid JSON'; Content = 'not json' }
            @{ Kind = 'unterminated object'; Content = '{"anchorHost":}' }
            @{ Kind = 'two objects'; Content = '{"a":1}{"b":2}' }
            @{ Kind = 'null'; Content = 'null' }
            @{ Kind = 'number'; Content = '123' }
            @{ Kind = 'string'; Content = '"text"' }
            @{ Kind = 'empty array'; Content = '[]' }
            @{ Kind = 'array of one object'; Content = '[{"anchorHost":"anchor-one.example.com","dependencyHost":"dep-array.example.net","requestType":"script"}]' }
            @{ Kind = 'oversized'; Content = ('{"anchorHost":"anchor-one.example.com","dependencyHost":"dep-big.example.net","requestType":"script"}' + (' ' * 16384)) }
        ) {
            $bad = New-TestQueueFile -Name 'bad.json' -Content $Content -AgeMinutes 2
            $null = New-TestQueueFile -Name 'good.json' -Content $script:validQueueJson

            $result = Invoke-TestQueueDrain

            $result.Processed | Should -Be 1
            $result.Rejected | Should -Be 1
            @(Get-TestOverlayDependency) | Should -Be @('dep-valid.example.net')
            Test-Path -LiteralPath $bad | Should -BeFalse
            @($script:capturedLogs | Where-Object { $_ -match 'Rejected runtime dependency queue request' }).Count | Should -Be 1
        }

        It 'Accepts a request of exactly 16 KiB' {
            $content = $script:validQueueJson + (' ' * (16384 - $script:validQueueJson.Length))
            $null = New-TestQueueFile -Name 'limit.json' -Content $content

            $result = Invoke-TestQueueDrain

            $result.Processed | Should -Be 1
            $result.Rejected | Should -Be 0
        }

        It 'Returns valid requests oldest first with their File and Request' {
            $newer = New-TestQueueFile -Name 'a-newer.json' -Content $script:validQueueJson
            $older = New-TestQueueFile -Name 'b-older.json' -Content $script:validQueueJson -AgeMinutes 5

            $envelopes = @(Read-OpenPathRuntimeDependencyQueueRequests -QueuePath $script:hostileQueue)

            @($envelopes.File) | Should -Be @($older, $newer)
            $envelopes[0].Request.dependencyHost | Should -Be 'dep-valid.example.net'
        }

        It 'Leaves an unreadable file on disk and processes the rest' {
            $locked = New-TestQueueFile -Name 'locked.json' -Content $script:validQueueJson.Replace('dep-valid', 'dep-locked') -AgeMinutes 2
            $null = New-TestQueueFile -Name 'good.json' -Content $script:validQueueJson
            # A real exclusive handle: a sharing violation on Windows, an advisory lock .NET honours on Linux.
            $handle = [System.IO.File]::Open($locked, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            try {
                $result = Invoke-TestQueueDrain

                $result.Processed | Should -Be 1
                $result.Rejected | Should -Be 0
                @(Get-TestOverlayDependency) | Should -Be @('dep-valid.example.net')
                Test-Path -LiteralPath $locked | Should -BeTrue
            }
            finally {
                $handle.Dispose()
            }

            (Invoke-TestQueueDrain).Processed | Should -Be 1
            Get-TestOverlayDependency | Should -Contain 'dep-locked.example.net'
        }

        It 'Rejects wrong field types and missing fields without throwing: <Json>' -ForEach @(
            @{ Json = '{}' }
            @{ Json = '{"dependencyHost":"dep.example.net","requestType":"script"}' }
            @{ Json = '{"anchorHost":["anchor-one.example.com"],"dependencyHost":"dep.example.net","requestType":"script"}' }
            @{ Json = '{"anchorHost":{"host":"anchor-one.example.com"},"dependencyHost":"dep.example.net","requestType":"script"}' }
            @{ Json = '{"anchorHost":42,"dependencyHost":"dep.example.net","requestType":"script"}' }
            @{ Json = '{"anchorHost":"anchor-one.example.com","dependencyHost":null,"requestType":"script"}' }
            @{ Json = '{"anchorHost":"anchor-one.example.com","dependencyHost":"dep.example.net","requestType":["script"]}' }
            @{ Json = '{"psobject":1,"anchorHost":true}' }
        ) {
            $null = New-TestQueueFile -Name 'odd.json' -Content $Json

            $result = Invoke-TestQueueDrain

            $result.Processed | Should -Be 0
            $result.Rejected | Should -Be 1
        }

        It 'Reads and deletes a bracketed file name literally' {
            # As a wildcard pattern, req[1].json matches req1.json and not itself.
            $neighbour = New-TestQueueFile -Name 'req1.json' -Content $script:validQueueJson.Replace('dep-valid', 'dep-neighbour')
            $bracketed = New-TestQueueFile -Name 'req[1].json' -Content $script:validQueueJson -AgeMinutes 2
            $handle = [System.IO.File]::Open($neighbour, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            try {
                $result = Invoke-TestQueueDrain
            }
            finally {
                $handle.Dispose()
            }

            $result.Processed | Should -Be 1
            @(Get-TestOverlayDependency) | Should -Be @('dep-valid.example.net')
            Test-Path -LiteralPath $bracketed | Should -BeFalse
            Test-Path -LiteralPath $neighbour | Should -BeTrue
        }

        It 'Never deletes the wildcard neighbour of a bracketed path' {
            $neighbour = New-TestQueueFile -Name 'req1.json' -Content $script:validQueueJson
            $bracketed = New-TestQueueFile -Name 'req[1].json' -Content $script:validQueueJson

            Remove-OpenPathRuntimeDependencyQueueRequest -Path $bracketed

            Test-Path -LiteralPath $bracketed | Should -BeFalse
            Test-Path -LiteralPath $neighbour | Should -BeTrue
        }

        It 'Keeps crafted file names and content out of the log' {
            $null = New-TestQueueFile -Name 'x [ERROR] forged-name-marker.json' -Content "forged-content-marker`n[ERROR] second line"
            $null = New-TestQueueFile -Name 'forged-name-marker-2.json' -Content '{"forged-content-marker":'
            $null = New-TestQueueFile -Name 'forged-name-marker-3.json' -Content '"forged-content-marker"'

            $result = Invoke-TestQueueDrain

            $result.Rejected | Should -Be 3
            $logText = $script:capturedLogs -join "`n"
            $logText | Should -Not -Match 'forged-name-marker'
            $logText | Should -Not -Match 'forged-content-marker'
        }

        It 'Rejects a crafted request type and keeps it out of the log and overlay: <Kind>' -ForEach @(
            @{ Kind = 'line feed'; Type = 'script\nFORGED-TYPE-MARKER' }
            @{ Kind = 'CR LF'; Type = 'script\r\n[ERROR] FORGED-TYPE-MARKER' }
            @{ Kind = 'space'; Type = 'script FORGED-TYPE-MARKER' }
            @{ Kind = 'punctuation'; Type = 'forged-type-marker' }
            @{ Kind = 'non-ASCII letter'; Type = 'forged_type_marker\u00e9' }
            @{ Kind = '33 characters'; Type = ('forged_type_marker' + ('a' * 15)) }
        ) {
            $bad = New-TestQueueFile -Name 'bad.json' -Content ('{"anchorHost":"anchor-one.example.com","dependencyHost":"dep-crafted.example.net","requestType":"' + $Type + '"}') -AgeMinutes 2
            $null = New-TestQueueFile -Name 'good.json' -Content $script:validQueueJson

            $result = Invoke-TestQueueDrain

            $result.Processed | Should -Be 1
            $result.Rejected | Should -Be 1
            @(Get-TestOverlayDependency) | Should -Be @('dep-valid.example.net')
            Test-Path -LiteralPath $bad | Should -BeFalse
            ($script:capturedLogs -join "`n") | Should -Not -Match 'forged.type.marker'
            (Read-OpenPathRuntimeDependencyOverlay | ConvertTo-Json -Depth 5) | Should -Not -Match 'forged.type.marker'
        }

        It 'Accepts the browser request type <Type>' -ForEach @(
            @{ Type = 'xmlhttprequest' }
            @{ Type = 'sub_frame' }
            @{ Type = 'csp_report' }
            @{ Type = 'object_subrequest' }
            @{ Type = ' Script ' }
            @{ Type = ('a' * 32) }
        ) {
            $null = New-TestQueueFile -Name 'good.json' -Content $script:validQueueJson.Replace('"script"', ('"' + $Type + '"'))

            $result = Invoke-TestQueueDrain

            $result.Processed | Should -Be 1
            $result.Rejected | Should -Be 0
        }
    }

    Context 'Audit trail' {
        It 'Writes UTC timestamps that parse with invariant culture and requests the restricted ACL profile' {
            $auditPath = Join-Path $TestDrive 'audit-format.log'
            $result = Update-OpenPathRuntimeDependencyOverlay `
                -Entries @() `
                -Requests @(
                    [PSCustomObject]@{ anchorHost = 'anchor-one.example.com'; dependencyHost = 'dep-one.example.net'; requestType = 'script' }
                ) `
                -WhitelistedDomains @('anchor-one.example.com') `
                -BlockedSubdomains @() `
                -Capacity 100 `
                -TtlDays 7 `
                -MaxPerAnchor 10 `
                -RateLimit 10 `
                -RateWindowMinutes 5 `
                -AuditPath $auditPath

            $result.LimitRejected | Should -Be 0
            $line = @(Get-Content -LiteralPath $auditPath -Encoding UTF8)[0]
            $null = $line -match '^(?<timestamp>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z) '
            $Matches.timestamp | Should -Not -BeNullOrEmpty
            # ps-culture-allow: invariant culture and round-trip kind are supplied on the continued arguments
            $parsed = [DateTimeOffset]::Parse(
                $Matches.timestamp,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind
            )
            $parsed.Offset | Should -Be ([TimeSpan]::Zero)
            $line | Should -Match 'anchor=anchor-one\.example\.com dependency=dep-one\.example\.net type=script reason=new-dependency'
            $script:auditAclProfiles | Should -Contain 'RestrictedRoot'
            $script:auditAclProfiles | Should -Not -Contain 'RuntimeDependencyRead'
        }
    }

    Context 'Settings' {
        It 'Uses the evidence-backed defaults and reads environment overrides' {
            $defaults = Get-OpenPathRuntimeDependencyOverlaySettings
            $defaults.TtlDays | Should -Be 7
            $defaults.Capacity | Should -Be 300
            $defaults.MaxPerAnchor | Should -Be 32
            $defaults.RateLimit | Should -Be 60
            $defaults.RateWindowMinutes | Should -Be 5

            $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_MAX_PER_ANCHOR = '7'
            $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_LIMIT = '11'
            $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_RATE_WINDOW_MINUTES = '3'
            $env:OPENPATH_RUNTIME_DEPENDENCY_AUDIT_PATH = (Join-Path $TestDrive 'custom-audit.log')

            $overridden = Get-OpenPathRuntimeDependencyOverlaySettings
            $overridden.MaxPerAnchor | Should -Be 7
            $overridden.RateLimit | Should -Be 11
            $overridden.RateWindowMinutes | Should -Be 3
            $overridden.AuditPath | Should -Be (Join-Path $TestDrive 'custom-audit.log')
        }
    }
}
