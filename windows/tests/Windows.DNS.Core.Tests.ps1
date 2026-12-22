Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "DNS Module" {
    BeforeAll {
        function Assert-IsAsciiEncoding {
            param([object]$Encoding)

            $Encoding | Should -Not -BeNullOrEmpty
            if ($Encoding -is [System.Text.Encoding]) {
                $Encoding.WebName | Should -Be 'us-ascii'
                return
            }

            ([string]$Encoding) | Should -Match 'ASCII'
        }

        if (-not (Get-Command -Name Get-NetAdapter -ErrorAction SilentlyContinue)) {
            function global:Get-NetAdapter { }
        }
        if (-not (Get-Command -Name Set-DnsClientServerAddress -ErrorAction SilentlyContinue)) {
            function global:Set-DnsClientServerAddress { }
        }
        if (-not (Get-Command -Name Get-DnsClientServerAddress -ErrorAction SilentlyContinue)) {
            function global:Get-DnsClientServerAddress { param($InterfaceIndex, $AddressFamily) return [pscustomobject]@{ ServerAddresses = @('8.8.8.8') } }
        }
        if (-not (Get-Command -Name Clear-DnsClientCache -ErrorAction SilentlyContinue)) {
            function global:Clear-DnsClientCache { }
        }
        if (-not (Get-Command -Name Resolve-DnsName -ErrorAction SilentlyContinue)) {
            function global:Resolve-DnsName {
                param(
                    [string]$Name,
                    [string]$Server,
                    [switch]$DnsOnly,
                    [object]$ErrorAction
                )
            }
        }
        if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) {
            function global:Get-Service { }
        }
        if (-not (Get-Command -Name Restart-Service -ErrorAction SilentlyContinue)) {
            function global:Restart-Service { }
        }
        if (-not (Get-Command -Name Start-Service -ErrorAction SilentlyContinue)) {
            function global:Start-Service { }
        }
        if (-not (Get-Command -Name Stop-Service -ErrorAction SilentlyContinue)) {
            function global:Stop-Service { }
        }

        $modulePath = Join-Path $PSScriptRoot ".." "lib"
        Import-Module "$modulePath\DNS.psm1" -Force -Global -ErrorAction Stop
    }

    Context "Test-AcrylicInstalled" {
        # Test-AcrylicInstalled is always defined by DNS.psm1 and is cross-platform safe (only
        # Test-Path / Get-ChildItem underneath), so no gate is needed. The old Test-FunctionExists
        # gate was evaluated at Pester discovery time, before this Describe's BeforeAll imports
        # the module, so it was always false -> perpetual skip regardless of platform.
        It "Returns a boolean value" {
            $result = Test-AcrylicInstalled
            $result | Should -BeOfType [bool]
        }
    }

    Context "Get-AcrylicPath" {
        # Same reasoning as Test-AcrylicInstalled above: always defined, cross-platform safe,
        # the discovery-time Test-FunctionExists gate was always false.
        It "Returns null or valid path" {
            $path = Get-AcrylicPath
            if ($path) {
                Test-Path $path | Should -BeTrue
            } else {
                $path | Should -BeNullOrEmpty
            }
        }
    }

    Context "Test-DNSResolution" {
        It "Uses the first allowed probe domain when no explicit domain is provided" {
            Mock Get-OpenPathDnsProbeDomains { @('safe.example', 'fallback.example') } -ModuleName DNS
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '203.0.113.10' }) } -ModuleName DNS -ParameterFilter { $Name -eq 'safe.example' -and $Server -eq '127.0.0.1' }
            Mock Start-Sleep { } -ModuleName DNS

            InModuleScope DNS {
                (Test-DNSResolution -MaxAttempts 1) | Should -BeTrue
                Assert-MockCalled Resolve-DnsName -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $Name -eq 'safe.example' -and $Server -eq '127.0.0.1' }
            }
        }

        It "Passes per-attempt timeouts to captive portal DNS probes" {
            $script:capturedDnsAttemptTimeoutSeconds = $null

            Mock Resolve-OpenPathDnsWithRetry {
                param(
                    [string]$Domain,
                    [string]$Server,
                    [int]$MaxAttempts,
                    [int]$DelayMilliseconds,
                    [int]$AttemptTimeoutSeconds
                )

                $script:capturedDnsAttemptTimeoutSeconds = $AttemptTimeoutSeconds
                $null
            } -ModuleName DNS

            InModuleScope DNS {
                (Test-DNSResolution -Domain 'safe.example' -MaxAttempts 1 -DelayMilliseconds 0 -AttemptTimeoutSeconds 2) | Should -BeFalse
            }

            $script:capturedDnsAttemptTimeoutSeconds | Should -Be 2
        }

        # An unlisted name is NODATA with Acrylic and NXDOMAIN with openpathd.
        It "Accepts <Case> as sinkholed: <Sinkholed>" -TestCases @(
            @{ Case = 'NODATA'; Answer = { }; Sinkholed = $true }
            @{ Case = 'NXDOMAIN'; Answer = { throw 'DNS name does not exist' }; Sinkholed = $true }
            @{ Case = 'an address'; Answer = { [PSCustomObject]@{ IPAddress = '203.0.113.10' } }; Sinkholed = $false }
        ) {
            param($Case, $Answer, $Sinkholed)

            Mock Invoke-OpenPathDnsResolveNameWithTimeout $Answer -ModuleName DNS

            Test-DNSSinkhole -Domain 'unlisted.example' | Should -Be $Sinkholed
        }

        It "Passes per-attempt timeouts to sinkhole probes" {
            $script:capturedSinkholeAttemptTimeoutSeconds = $null

            Mock Invoke-OpenPathDnsResolveNameWithTimeout {
                param(
                    [string]$Domain,
                    [string]$Server,
                    [int]$AttemptTimeoutSeconds
                )

                $script:capturedSinkholeAttemptTimeoutSeconds = $AttemptTimeoutSeconds
                $null
            } -ModuleName DNS

            InModuleScope DNS {
                (Test-DNSSinkhole -Domain 'blocked.example' -AttemptTimeoutSeconds 2) | Should -BeTrue
            }

            $script:capturedSinkholeAttemptTimeoutSeconds | Should -Be 2
        }
    }

    Context "Bounded DNS query" {
        BeforeAll {
            # A stand-in DnsClient module that is slow to load but quick to answer,
            # like a busy classroom PC. The query runs outside this session, so
            # Pester mocks cannot reach it.
            $moduleRoot = Join-Path $TestDrive 'modules'
            New-Item -ItemType Directory -Path (Join-Path $moduleRoot 'DnsClient') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $moduleRoot 'DnsClient/DnsClient.psm1') -Value @'
Start-Sleep -Milliseconds 1500
function Resolve-DnsName {
    [CmdletBinding()]
    param([string]$Name, [string]$Server, [switch]$DnsOnly, [switch]$QuickTimeout)
    if ($Name -eq 'silent.example') { Start-Sleep -Seconds 8 }
    if ($Name -eq 'missing.example') { throw 'DNS name does not exist' }
    [pscustomobject]@{ Name = $Name; IPAddress = '203.0.113.10'; Server = $Server; Quick = [bool]$QuickTimeout }
}
Export-ModuleMember -Function Resolve-DnsName
'@
            $script:OriginalModulePath = $env:PSModulePath
            $env:PSModulePath = $moduleRoot + [System.IO.Path]::PathSeparator + $env:PSModulePath
        }

        AfterAll {
            $env:PSModulePath = $script:OriginalModulePath
        }

        It "Does not count the time to get ready against the DNS timeout" {
            InModuleScope DNS {
                $answer = Invoke-OpenPathDnsResolveNameWithTimeout -Domain 'answer.example' -Server '192.0.2.53' -AttemptTimeoutSeconds 1

                $answer.IPAddress | Should -Be '203.0.113.10'
                $answer.Server | Should -Be '192.0.2.53'
                $answer.Quick | Should -BeTrue
            }
        }

        It "Cuts off a server that never answers" {
            InModuleScope DNS {
                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                { Invoke-OpenPathDnsResolveNameWithTimeout -Domain 'silent.example' -AttemptTimeoutSeconds 1 } |
                    Should -Throw '*timed out after 1 seconds for silent.example*'
                $watch.Elapsed.TotalSeconds | Should -BeLessThan 6
            }
        }

        It "Reports the DNS error instead of a timeout when the name does not exist" {
            InModuleScope DNS {
                { Invoke-OpenPathDnsResolveNameWithTimeout -Domain 'missing.example' -AttemptTimeoutSeconds 5 } |
                    Should -Throw '*does not exist*'
            }
        }
    }

    Context "Original DNS snapshot" {
        It "Snapshots adapter identity and IPv4 DNS before local DNS mutation" {
            $servicePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Service.ps1"
            $content = Get-Content $servicePath -Raw
            # The snapshot payload moved to the DNS.AdapterSnapshot.ps1 leaf (2026-11-17 reversion owners).
            $leafPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.AdapterSnapshot.ps1"
            $leafContent = Get-Content $leafPath -Raw
            $fingerprintBody = [regex]::Match($leafContent, '(?s)function Get-OpenPathDnsNetworkFingerprint \{.*?\r?\n\}\r?\n\r?\nfunction ConvertFrom-OpenPathDnsNameServerValue').Value

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Save-OpenPathOriginalDnsSnapshot',
                "return 'C:\OpenPath\data\original-dns.json'",
                '$payload = New-OpenPathOriginalDnsSnapshot',
                '$snapshotSaved = Save-OpenPathOriginalDnsSnapshot'
            )
            Assert-ContentContainsAll -Content $leafContent -Needles @(
                'InterfaceGuid = [string]$adapter.InterfaceGuid',
                'InterfaceAlias = [string]$adapter.Name',
                'InterfaceIndex = [int]$adapter.ifIndex',
                'Gateway = [string]$gateway',
                'Origin = [string]$origin',
                'ServerAddresses = @($serverAddresses)',
                'version = 3',
                'Get-OpenPathDnsInterfaceRegistryState',
                'DhcpNameServer',
                'networkFingerprint'
            )
            $fingerprintBody | Should -Not -BeNullOrEmpty
            $fingerprintBody | Should -Not -Match 'ServerAddresses'
        }

        It "Records DHCP origin when the registry NameServer is loopback" {
            $snapshotPath = Join-Path $TestDrive 'dns-v3-dhcp.json'
            $global:openPathSnapshotPath = $snapshotPath
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ InterfaceGuid = 'dhcp-guid'; Name = 'Ethernet'; ifIndex = 7; Status = 'Up' })
            } -ModuleName DNS
            Mock Get-DnsClientServerAddress {
                [PSCustomObject]@{ ServerAddresses = @('127.0.0.1') }
            } -ModuleName DNS
            Mock Get-ItemProperty {
                [PSCustomObject]@{ NameServer = '127.0.0.1'; DhcpNameServer = '10.0.0.53'; EnableDHCP = 1 }
            } -ModuleName DNS
            Mock Write-OpenPathLog { } -ModuleName DNS

            InModuleScope DNS {
                Save-OpenPathOriginalDnsSnapshot -Path $global:openPathSnapshotPath -Force | Should -BeTrue
            }

            $payload = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
            $payload.version | Should -Be 3
            @($payload.adapters).Count | Should -Be 1
            [string]$payload.adapters[0].Origin | Should -Be 'dhcp'
            @($payload.adapters[0].ServerAddresses) | Should -Not -Contain '127.0.0.1'
            Remove-Variable -Name openPathSnapshotPath -Scope Global -ErrorAction SilentlyContinue
        }

        It "Records static origin from a manual NameServer and drops loopback entries" {
            $snapshotPath = Join-Path $TestDrive 'dns-v3-static.json'
            $global:openPathSnapshotPath = $snapshotPath
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ InterfaceGuid = 'static-guid'; Name = 'Ethernet'; ifIndex = 7; Status = 'Up' })
            } -ModuleName DNS
            Mock Get-DnsClientServerAddress {
                [PSCustomObject]@{ ServerAddresses = @('127.0.0.1') }
            } -ModuleName DNS
            Mock Get-ItemProperty {
                [PSCustomObject]@{ NameServer = '127.0.0.1, 10.0.0.53'; DhcpNameServer = '192.168.1.1'; EnableDHCP = 0 }
            } -ModuleName DNS
            Mock Write-OpenPathLog { } -ModuleName DNS

            InModuleScope DNS {
                Save-OpenPathOriginalDnsSnapshot -Path $global:openPathSnapshotPath -Force | Should -BeTrue
            }

            $payload = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
            $payload.version | Should -Be 3
            [string]$payload.adapters[0].Origin | Should -Be 'static'
            (@($payload.adapters[0].ServerAddresses) -join ',') | Should -Be '10.0.0.53'
            Remove-Variable -Name openPathSnapshotPath -Scope Global -ErrorAction SilentlyContinue
        }

        It "Refreshes the original DNS snapshot with v3 origin data after a network change" {
            $snapshotPath = Join-Path $TestDrive 'dns-v2-stale.json'
            $global:openPathSnapshotPath = $snapshotPath
            [PSCustomObject]@{
                version            = 2
                networkFingerprint = 'stale-network'
                adapters           = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'old-guid'
                        InterfaceAlias  = 'Old'
                        InterfaceIndex  = 1
                        ServerAddresses = @('10.0.0.1')
                    }
                )
            } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $snapshotPath -Encoding UTF8
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ InterfaceGuid = 'new-guid'; Name = 'Ethernet'; ifIndex = 7; Status = 'Up' })
            } -ModuleName DNS
            Mock Get-DnsClientServerAddress {
                [PSCustomObject]@{ ServerAddresses = @('10.0.0.53') }
            } -ModuleName DNS
            Mock Get-ItemProperty {
                [PSCustomObject]@{ NameServer = ''; DhcpNameServer = '10.0.0.53'; EnableDHCP = 1 }
            } -ModuleName DNS
            Mock Write-OpenPathLog { } -ModuleName DNS

            InModuleScope DNS {
                Update-OpenPathOriginalDnsSnapshotForCurrentNetwork -Path $global:openPathSnapshotPath | Should -BeTrue
            }

            $payload = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
            $payload.version | Should -Be 3
            [string]$payload.adapters[0].Origin | Should -Be 'dhcp'
            Remove-Variable -Name openPathSnapshotPath -Scope Global -ErrorAction SilentlyContinue
        }

        # Regression for B1 (2026-11-17-windows-reversion-owners): before Task 3 the installer
        # snapshot has no Gateway/networkFingerprint, so the refresh sees a "new" network and
        # overwrites it with a capture taken while the adapter is pinned to 127.0.0.1.
        It "A snapshot written by the installer is not replaced on the same network" {
            . (Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Dns.ps1")
            $snapshotRoot = Join-Path $TestDrive 'installer-same-network'
            $snapshotPath = Join-Path $snapshotRoot 'data' 'original-dns.json'
            $global:openPathSnapshotPath = $snapshotPath
            $global:openPathDnsPinned = $false
            if (-not (Get-Command -Name Get-NetRoute -ErrorAction SilentlyContinue)) {
                function global:Get-NetRoute { param($DestinationPrefix, $InterfaceIndex) }
                $removeNetRouteStub = $true
            }

            $adapterMock = { @([PSCustomObject]@{ InterfaceGuid = 'manual-guid'; Name = 'Ethernet'; ifIndex = 7; Status = 'Up' }) }
            $dnsMock = {
                if ($global:openPathDnsPinned) { [PSCustomObject]@{ ServerAddresses = @('127.0.0.1') } }
                else { [PSCustomObject]@{ ServerAddresses = @('192.0.2.53') } }
            }
            $routeMock = { [PSCustomObject]@{ NextHop = '192.0.2.1' } }
            $registryMock = {
                if ($global:openPathDnsPinned) {
                    [PSCustomObject]@{ NameServer = '127.0.0.1'; DhcpNameServer = '198.51.100.1'; EnableDHCP = 1 }
                }
                else {
                    [PSCustomObject]@{ NameServer = '192.0.2.53'; DhcpNameServer = '198.51.100.1'; EnableDHCP = 1 }
                }
            }
            Mock Get-NetAdapter $adapterMock
            Mock Get-DnsClientServerAddress $dnsMock
            Mock Get-NetRoute $routeMock
            Mock Get-ItemProperty $registryMock
            Mock Get-NetAdapter $adapterMock -ModuleName DNS
            Mock Get-DnsClientServerAddress $dnsMock -ModuleName DNS
            Mock Get-NetRoute $routeMock -ModuleName DNS
            Mock Get-ItemProperty $registryMock -ModuleName DNS
            Mock Write-OpenPathLog { } -ModuleName DNS

            try {
                Save-OpenPathInstallerOriginalDnsSnapshot -OpenPathRoot $snapshotRoot | Should -BeTrue
                $global:openPathDnsPinned = $true

                InModuleScope DNS {
                    Update-OpenPathOriginalDnsSnapshotForCurrentNetwork -Path $global:openPathSnapshotPath | Should -BeTrue
                }

                $payload = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
                @($payload.adapters).Count | Should -Be 1
                [string]$payload.adapters[0].Origin | Should -Be 'static'
                (@($payload.adapters[0].ServerAddresses) -join ',') | Should -Be '192.0.2.53'
            }
            finally {
                if ($removeNetRouteStub) { Remove-Item Function:\Get-NetRoute -ErrorAction SilentlyContinue }
                Remove-Variable -Name openPathSnapshotPath, openPathDnsPinned -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Restores DNS by InterfaceGuid with index and alias fallback and resets empty server lists" {
            $servicePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Service.ps1"
            $content = Get-Content $servicePath -Raw
            # The matching rule moved to the DNS.AdapterSnapshot.ps1 leaf (2026-11-17 reversion owners).
            $leafContent = Get-Content (Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.AdapterSnapshot.ps1") -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Restore-OriginalDNS',
                '$snapshotPath = Get-OpenPathOriginalDnsSnapshotPath',
                'Invoke-OpenPathOriginalDnsRestore -SnapshotPath $snapshotPath'
            )
            Assert-ContentContainsAll -Content $leafContent -Needles @(
                'if (Test-Path $SnapshotPath)',
                '$snapshotPayload = Get-Content $SnapshotPath -Raw | ConvertFrom-Json',
                '$snapshot = if ($snapshotPayload.PSObject.Properties[''adapters''])',
                '[string]$_.InterfaceGuid -eq [string]$entry.InterfaceGuid',
                '$entryInterfaceIndex = ConvertTo-OpenPathDnsNullableInt -Value $entry.InterfaceIndex',
                '(ConvertTo-OpenPathDnsNullableInt -Value $_.ifIndex) -eq $entryInterfaceIndex',
                '$_.Name -eq [string]$entry.InterfaceAlias',
                '$adapterInterfaceIndex = ConvertTo-OpenPathDnsNullableInt -Value $adapter.ifIndex',
                'Set-DnsClientServerAddress -InterfaceIndex $step.InterfaceIndex -ServerAddresses $step.ServerAddresses',
                'Set-DnsClientServerAddress -InterfaceIndex $step.InterfaceIndex -ResetServerAddresses'
            )
        }

        It "Resets captive portal DNS from active adapters without reading stale snapshots" {
            $servicePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Service.ps1"
            $content = Get-Content $servicePath -Raw
            $portalRestoreBody = [regex]::Match($content, '(?s)function Restore-OpenPathCaptivePortalDNS \{.*?\r?\n\}\r?\n\r?\nfunction Get-AcrylicService').Value

            Assert-ContentContainsAll -Content $portalRestoreBody -Needles @(
                'function Restore-OpenPathCaptivePortalDNS',
                '$adapters = Get-NetAdapter | Where-Object { $_.Status -eq ''Up'' }',
                '$resetSucceeded',
                'Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ResetServerAddresses -ErrorAction Stop',
                'Clear-DnsClientCache',
                'return [bool]$resetSucceeded'
            )
            $portalRestoreBody | Should -Not -Match 'Get-OpenPathOriginalDnsSnapshotPath'
            $portalRestoreBody | Should -Not -Match 'original-dns\.json'
            $portalRestoreBody | Should -Not -Match 'Get-Content'
            $portalRestoreBody | Should -Not -Match 'ServerAddresses \$servers'
        }

        It "Keeps Restore-OriginalDNS snapshot rollback behavior for OpenPath cleanup" {
            $servicePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Service.ps1"
            $content = Get-Content $servicePath -Raw
            $restoreOriginalBody = [regex]::Match($content, '(?s)function Restore-OriginalDNS \{.*?\r?\n\}\r?\n\r?\nfunction Restore-OpenPathCaptivePortalDNS').Value

            # The rollback behaviour is a wrapper over the leaf; it is exercised by the
            # "Restore-OriginalDNS loopback safety" context below.
            Assert-ContentContainsAll -Content $restoreOriginalBody -Needles @(
                'Invoke-OpenPathOriginalDnsRestore',
                '-FallbackResetAllOnFailure'
            )
        }
    }

    Context "Restore-OriginalDNS loopback safety" {
        BeforeEach {
            $global:openPathRestoreDnsCalls = @()

            Mock Get-OpenPathOriginalDnsSnapshotPath { Join-Path $TestDrive 'original-dns.json' } -ModuleName DNS
            Mock Get-NetAdapter {
                @([PSCustomObject]@{
                        InterfaceGuid = 'adapter-guid'
                        Name          = 'Ethernet'
                        ifIndex       = 7
                        Status        = 'Up'
                    })
            } -ModuleName DNS
            Mock Write-OpenPathLog { } -ModuleName DNS
            Mock Clear-DnsClientCache { } -ModuleName DNS
            Mock Set-DnsClientServerAddress {
                param($InterfaceIndex, $ServerAddresses, [switch]$ResetServerAddresses)

                $global:openPathRestoreDnsCalls += [PSCustomObject]@{
                    InterfaceIndex = $InterfaceIndex
                    ServerAddresses = @($ServerAddresses)
                    ResetServerAddresses = [bool]$ResetServerAddresses
                }
            } -ModuleName DNS
            Mock Get-DnsClientServerAddress { @() } -ModuleName DNS
            Mock Get-ItemProperty { throw 'registry key unavailable' } -ModuleName DNS
        }

        AfterEach {
            Remove-Variable -Name openPathRestoreDnsCalls -Scope Global -ErrorAction SilentlyContinue
        }

        It "Resets a snapshot that only contains the OpenPath loopback pin" {
            $snapshot = [PSCustomObject]@{
                version  = 2
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        ServerAddresses = @('127.0.0.1')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 1
            $global:openPathRestoreDnsCalls[0].InterfaceIndex | Should -Be 7
            $global:openPathRestoreDnsCalls[0].ResetServerAddresses | Should -BeTrue
            $global:openPathRestoreDnsCalls[0].ServerAddresses | Should -BeNullOrEmpty
        }

        It "Restores only real resolvers and drops the loopback pin from a mixed snapshot" {
            $snapshot = [PSCustomObject]@{
                version  = 2
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        ServerAddresses = @('127.0.0.1', '10.0.0.53')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 1
            $global:openPathRestoreDnsCalls[0].InterfaceIndex | Should -Be 7
            $global:openPathRestoreDnsCalls[0].ResetServerAddresses | Should -BeFalse
            (@($global:openPathRestoreDnsCalls[0].ServerAddresses) -join ',') | Should -Be '10.0.0.53'
        }

        It "Resets a v3 snapshot entry whose origin is DHCP instead of restoring static DNS" {
            $snapshot = [PSCustomObject]@{
                version  = 3
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        Origin          = 'dhcp'
                        ServerAddresses = @('10.0.0.53')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 1
            $global:openPathRestoreDnsCalls[0].InterfaceIndex | Should -Be 7
            $global:openPathRestoreDnsCalls[0].ResetServerAddresses | Should -BeTrue
            $global:openPathRestoreDnsCalls[0].ServerAddresses | Should -BeNullOrEmpty
        }

        It "Restores non-loopback addresses from a v3 static-origin snapshot entry" {
            $snapshot = [PSCustomObject]@{
                version  = 3
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        Origin          = 'static'
                        ServerAddresses = @('127.0.0.1', '10.0.0.53')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 1
            $global:openPathRestoreDnsCalls[0].ResetServerAddresses | Should -BeFalse
            (@($global:openPathRestoreDnsCalls[0].ServerAddresses) -join ',') | Should -Be '10.0.0.53'
        }

        It "Resets a legacy snapshot entry when the adapter still gets DNS from DHCP" {
            Mock Get-ItemProperty {
                [PSCustomObject]@{ NameServer = ''; DhcpNameServer = '10.0.0.99'; EnableDHCP = 1 }
            } -ModuleName DNS
            $snapshot = [PSCustomObject]@{
                version  = 2
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        ServerAddresses = @('10.0.0.53')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 1
            $global:openPathRestoreDnsCalls[0].ResetServerAddresses | Should -BeTrue
            $global:openPathRestoreDnsCalls[0].ServerAddresses | Should -BeNullOrEmpty
        }

        It "Restores a legacy snapshot entry when the adapter does not use DHCP DNS" {
            Mock Get-ItemProperty {
                [PSCustomObject]@{ NameServer = '10.0.0.53'; DhcpNameServer = ''; EnableDHCP = 0 }
            } -ModuleName DNS
            $snapshot = [PSCustomObject]@{
                version  = 2
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        ServerAddresses = @('10.0.0.53')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 1
            $global:openPathRestoreDnsCalls[0].ResetServerAddresses | Should -BeFalse
            (@($global:openPathRestoreDnsCalls[0].ServerAddresses) -join ',') | Should -Be '10.0.0.53'
        }

        It "Sweeps an adapter that still points at loopback after the snapshot restore" {
            $snapshot = [PSCustomObject]@{
                version  = 2
                adapters = @(
                    [PSCustomObject]@{
                        InterfaceGuid   = 'adapter-guid'
                        InterfaceAlias  = 'Ethernet'
                        InterfaceIndex  = 7
                        ServerAddresses = @('10.0.0.53')
                    }
                )
            }
            $snapshotPath = Join-Path $TestDrive 'original-dns.json'
            $snapshot | ConvertTo-Json -Depth 6 | Set-Content -Path $snapshotPath -Encoding UTF8
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1') })
            } -ModuleName DNS

            InModuleScope DNS { Restore-OriginalDNS -Confirm:$false }

            @($global:openPathRestoreDnsCalls).Count | Should -Be 2
            $global:openPathRestoreDnsCalls[1].InterfaceIndex | Should -Be 7
            $global:openPathRestoreDnsCalls[1].ResetServerAddresses | Should -BeTrue
        }
    }

    Context "Set-LocalDNS capability requirements" {
        It "Fails when Get-NetAdapter is unavailable instead of reporting DNS success" {
            Mock Get-Command {
                return $null
            } -ModuleName DNS -ParameterFilter { $Name -eq 'Get-NetAdapter' }

            InModuleScope DNS {
                { Set-LocalDNS -Confirm:$false } | Should -Throw '*Get-NetAdapter*'
            }
        }

        It "Fails when Set-DnsClientServerAddress is unavailable instead of skipping mutation" {
            Mock Get-Command {
                return $null
            } -ModuleName DNS -ParameterFilter { $Name -eq 'Set-DnsClientServerAddress' }

            InModuleScope DNS {
                { Set-LocalDNS -Confirm:$false } | Should -Throw '*Set-DnsClientServerAddress*'
            }
        }

        It "Fails when Clear-DnsClientCache is unavailable instead of claiming the cache was flushed" {
            Mock Get-Command {
                return $null
            } -ModuleName DNS -ParameterFilter { $Name -eq 'Clear-DnsClientCache' }

            InModuleScope DNS {
                { Set-LocalDNS -Confirm:$false } | Should -Throw '*Clear-DnsClientCache*'
            }
        }

        It "Fails when no active adapter can be redirected" {
            Mock Get-NetAdapter { @() } -ModuleName DNS

            InModuleScope DNS {
                { Set-LocalDNS -Confirm:$false } | Should -Throw '*active network adapter*'
            }
        }
    }

    Context "Get-OpenPathDnsSettings" {
        It "Renders configured captive portal domains with subdomain coverage before the default sinkhole" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('allowed.example.test') `
                    -CaptivePortalDomains @('login.example.test', 'wifi.example.test', 'portal.127.0.0.1.sslip.io') `
                    -DnsSettings ([pscustomobject]@{ PrimaryDNS = '8.8.8.8'; SecondaryDNS = '8.8.4.4'; MaxDomains = 500 })
                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match '# Captive portal infrastructure \(configured\)'
                # Configured portal domains must cover the host AND all subdomains (FW >domain),
                # exactly like normal whitelist domains, so portal login/asset/redirect subdomains resolve.
                $content | Should -Match 'FW login\.example\.test'
                $content | Should -Match 'FW >login\.example\.test'
                $content | Should -Match 'FW wifi\.example\.test'
                $content | Should -Match 'FW >wifi\.example\.test'
                $content | Should -Match 'FW >portal\.127\.0\.0\.1\.sslip\.io'
                # Affinity mask must include the wildcard so subdomains are forwarded upstream too.
                $definition.DomainAffinityMask | Should -Match 'portal\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '\*\.login\.example\.test'
                $content | Should -Not -Match '(?m)^NX \*\s*$'
            }
        }

        It "Returns safe defaults when OpenPath config is unavailable" {
            Mock Get-OpenPathConfig { throw 'config unavailable' } -ModuleName DNS

            InModuleScope DNS {
                $settings = Get-OpenPathDnsSettings

                $settings.PrimaryDNS | Should -Be '8.8.8.8'
                $settings.SecondaryDNS | Should -Be '8.8.4.4'
                $settings.MaxDomains | Should -Be 500
            }
        }

        It "Honors DNS-related overrides from OpenPath config" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    primaryDNS = '1.1.1.1'
                    secondaryDNS = '1.0.0.1'
                    maxDomains = 42
                }
            } -ModuleName DNS

            InModuleScope DNS {
                $settings = Get-OpenPathDnsSettings

                $settings.PrimaryDNS | Should -Be '1.1.1.1'
                $settings.SecondaryDNS | Should -Be '1.0.0.1'
                $settings.MaxDomains | Should -Be 42
            }
        }
    }

    Context "Update-AcrylicHost" {
        BeforeEach {
            Mock Get-OpenPathProtectedDomains { @('raw.githubusercontent.com') } -ModuleName DNS
            # Phase 8f: the restart path evaluates the loaded-content state
            # before touching the service. These unit tests cover the
            # stop/purge/start mechanics, so the state reads as unknown
            # (fail-safe restart) on every machine and no real state file is
            # read or written.
            Mock Get-OpenPathAcrylicLoadedState { $null } -ModuleName DNS
            Mock Set-OpenPathAcrylicLoadedState { $true } -ModuleName DNS
        }

        It "Exposes runtime dependency policy, queue, and overlay as split internal modules" {
            $internalPath = Join-Path $PSScriptRoot ".." "lib" "internal"
            $policyPath = Join-Path $internalPath "RuntimeDependency.Policy.ps1"
            $queuePath = Join-Path $internalPath "RuntimeDependency.Queue.ps1"
            $overlayPath = Join-Path $internalPath "RuntimeDependency.Overlay.ps1"
            $dnsModulePath = Join-Path $PSScriptRoot ".." "lib" "DNS.psm1"
            $dnsModuleContent = Get-Content $dnsModulePath -Raw

            Test-Path $policyPath | Should -BeTrue
            Test-Path $queuePath | Should -BeTrue
            Test-Path $overlayPath | Should -BeTrue
            $dnsModuleContent | Should -Match "RuntimeDependency\.Policy\.ps1"
            $dnsModuleContent | Should -Match "RuntimeDependency\.Queue\.ps1"
            $dnsModuleContent | Should -Match "RuntimeDependency\.Overlay\.ps1"
            ([regex]::Matches($dnsModuleContent, "RuntimeDependency\.Policy\.ps1")).Count | Should -Be 1
            ([regex]::Matches($dnsModuleContent, "RuntimeDependency\.Queue\.ps1")).Count | Should -Be 1
            ([regex]::Matches($dnsModuleContent, "RuntimeDependency\.Overlay\.ps1")).Count | Should -Be 1

            $policyContent = Get-Content $policyPath -Raw
            $policyContent | Should -Match 'function Test-OpenPathRuntimeDependencyCandidate'
            $policyContent | Should -Match 'Sensitive fields are not accepted'
            $policyContent | Should -Match 'Protected hosts are not accepted as runtime dependencies'
            $policyContent | Should -Match 'Blocked hosts are not accepted as runtime dependencies'
        }

        It "Validates runtime dependency policy without accepting URLs, headers, bodies, or tokens" {
            InModuleScope DNS {
                $state = [PSCustomObject]@{
                    apiUrl = 'https://api.openpath.example'
                    whitelistUrl = 'https://api.openpath.example/w/token/whitelist.txt'
                }
                $valid = Test-OpenPathRuntimeDependencyCandidate `
                    -Message ([PSCustomObject]@{
                        anchorHost = 'www.reddit.com'
                        dependencyHost = 'www.redditstatic.com'
                        requestType = 'script'
                    }) `
                    -WhitelistedDomains @('reddit.com') `
                    -BlockedSubdomains @() `
                    -State $state
                $valid.Valid | Should -BeTrue
                $valid.AnchorHost | Should -Be 'www.reddit.com'
                $valid.DependencyHost | Should -Be 'www.redditstatic.com'
                $valid.RequestType | Should -Be 'script'

                $sensitive = Test-OpenPathRuntimeDependencyCandidate `
                    -Message ([PSCustomObject]@{
                        anchorHost = 'www.reddit.com'
                        dependencyHost = 'www.redditstatic.com'
                        requestType = 'script'
                        url = 'https://www.redditstatic.com/app.js?token=secret'
                        headers = @{ Authorization = 'Bearer secret' }
                        body = 'secret'
                        token = 'secret'
                    }) `
                    -WhitelistedDomains @('reddit.com') `
                    -BlockedSubdomains @() `
                    -State $state
                $sensitive.Valid | Should -BeFalse
                $sensitive.Result.error | Should -Be 'Sensitive fields are not accepted'

                $protected = Test-OpenPathRuntimeDependencyCandidate `
                    -Message ([PSCustomObject]@{
                        anchorHost = 'www.reddit.com'
                        dependencyHost = 'download.windowsupdate.com'
                        requestType = 'script'
                    }) `
                    -WhitelistedDomains @('reddit.com') `
                    -BlockedSubdomains @() `
                    -State $state
                $protected.Valid | Should -BeFalse
                $protected.Result.error | Should -Be 'Protected hosts are not accepted as runtime dependencies'

                $blocked = Test-OpenPathRuntimeDependencyCandidate `
                    -Message ([PSCustomObject]@{
                        anchorHost = 'www.reddit.com'
                        dependencyHost = 'ads.redditstatic.com'
                        requestType = 'script'
                    }) `
                    -WhitelistedDomains @('reddit.com') `
                    -BlockedSubdomains @('ads.redditstatic.com') `
                    -State $state
                $blocked.Valid | Should -BeFalse
                $blocked.Result.error | Should -Be 'Blocked hosts are not accepted as runtime dependencies'
            }
        }

        It "Writes runtime dependency queue requests with only sanitized host fields and batch-compatible shape" {
            InModuleScope DNS {
                $queuePath = Join-Path $TestDrive "runtime-dependency-queue"
                $first = Write-OpenPathRuntimeDependencyQueueRequest `
                    -AnchorHost 'WWW.Reddit.Com.' `
                    -DependencyHost 'WWW.RedditStatic.Com.' `
                    -RequestType 'Script' `
                    -QueuePath $queuePath
                $second = Write-OpenPathRuntimeDependencyQueueRequest `
                    -AnchorHost 'www.reddit.com' `
                    -DependencyHost 'www.redditstatic.com' `
                    -RequestType 'script' `
                    -QueuePath $queuePath

                $second | Should -Be $first
                $files = @(Get-ChildItem -Path $queuePath -Filter '*.json' -File)
                $files.Count | Should -Be 1
                $request = Get-Content $files[0].FullName -Raw | ConvertFrom-Json

                $request.anchorHost | Should -Be 'www.reddit.com'
                $request.dependencyHost | Should -Be 'www.redditstatic.com'
                $request.requestType | Should -Be 'script'
                $request.PSObject.Properties.Name | Should -Contain 'anchorHost'
                $request.PSObject.Properties.Name | Should -Contain 'dependencyHost'
                $request.PSObject.Properties.Name | Should -Contain 'requestType'
                $request.PSObject.Properties.Name | Should -Not -Contain 'url'
                $request.PSObject.Properties.Name | Should -Not -Contain 'headers'
                $request.PSObject.Properties.Name | Should -Not -Contain 'body'
                $request.PSObject.Properties.Name | Should -Not -Contain 'token'
            }
        }

        It "Tracks per-entry overlay generations for readiness checks" {
            InModuleScope DNS {
                $overlayPath = Join-Path $TestDrive "runtime-dependency-generation.json"
                $entry = [PSCustomObject]@{
                    dependencyHost = 'cdn-generation.example'
                    anchorHost = 'www.reddit.com'
                    requestTypes = @('script')
                    firstSeen = [DateTimeOffset]::UtcNow.ToString('o')
                    lastSeen = [DateTimeOffset]::UtcNow.ToString('o')
                    expiresAt = [DateTimeOffset]::UtcNow.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }

                Write-OpenPathRuntimeDependencyOverlay -Entries @($entry) -Path $overlayPath
                $firstWrite = Get-Content $overlayPath -Raw | ConvertFrom-Json
                $firstWrite.generation | Should -Be 1
                $firstWrite.appliedGeneration | Should -Be 0
                $firstWrite.entries[0].generation | Should -Be 1

                Set-OpenPathRuntimeDependencyOverlayApplied -Path $overlayPath | Should -BeTrue
                $firstApplied = Get-Content $overlayPath -Raw | ConvertFrom-Json
                $firstApplied.appliedGeneration | Should -Be 1

                # Rewriting the same content (metadata refresh / prune) keeps the
                # document generation, so already-applied entries stay ready.
                Write-OpenPathRuntimeDependencyOverlay -Entries (Read-OpenPathRuntimeDependencyOverlay -Path $overlayPath) -Path $overlayPath
                $rewrite = Get-Content $overlayPath -Raw | ConvertFrom-Json
                $rewrite.generation | Should -Be 1
                $rewrite.appliedGeneration | Should -Be 1
                (Test-OpenPathRuntimeDependencyEntryReady -Entry $rewrite.entries[0] -AppliedGeneration $rewrite.appliedGeneration -DocumentGeneration $rewrite.generation) | Should -BeTrue

                # A new pair bumps the document generation and stamps only the new entry.
                $second = [PSCustomObject]@{
                    dependencyHost = 'cdn-second.example'
                    anchorHost = 'www.reddit.com'
                    requestTypes = @('image')
                    firstSeen = [DateTimeOffset]::UtcNow.ToString('o')
                    lastSeen = [DateTimeOffset]::UtcNow.ToString('o')
                    expiresAt = [DateTimeOffset]::UtcNow.AddDays(1).ToString('o')
                    source = 'firefox-webrequest-local'
                }
                Write-OpenPathRuntimeDependencyOverlay -Entries @(@($rewrite.entries) + @($second)) -Path $overlayPath
                $secondWrite = Get-Content $overlayPath -Raw | ConvertFrom-Json
                $secondWrite.generation | Should -Be 2
                $secondWrite.appliedGeneration | Should -Be 1

                $firstEntry = @($secondWrite.entries | Where-Object { $_.dependencyHost -eq 'cdn-generation.example' })[0]
                $secondEntry = @($secondWrite.entries | Where-Object { $_.dependencyHost -eq 'cdn-second.example' })[0]
                $firstEntry.generation | Should -Be 1
                $secondEntry.generation | Should -Be 2

                # The applied entry is ready even while the new one is still unapplied.
                (Test-OpenPathRuntimeDependencyEntryReady -Entry $firstEntry -AppliedGeneration 1 -DocumentGeneration 2) | Should -BeTrue
                (Test-OpenPathRuntimeDependencyEntryReady -Entry $secondEntry -AppliedGeneration 1 -DocumentGeneration 2) | Should -BeFalse

                Set-OpenPathRuntimeDependencyOverlayApplied -Path $overlayPath | Should -BeTrue
                $secondApplied = Get-Content $overlayPath -Raw | ConvertFrom-Json
                $secondApplied.appliedGeneration | Should -Be 2
                (Test-OpenPathRuntimeDependencyEntryReady -Entry $secondEntry -AppliedGeneration 2 -DocumentGeneration 2) | Should -BeTrue

                # Legacy entries without a per-entry stamp fall back to the document rule.
                $legacyEntry = [PSCustomObject]@{ dependencyHost = 'legacy.example'; anchorHost = 'www.reddit.com' }
                (Test-OpenPathRuntimeDependencyEntryReady -Entry $legacyEntry -AppliedGeneration 2 -DocumentGeneration 2) | Should -BeTrue
                (Test-OpenPathRuntimeDependencyEntryReady -Entry $legacyEntry -AppliedGeneration 1 -DocumentGeneration 2) | Should -BeFalse

                # An already-applied overlay is a no-op.
                Set-OpenPathRuntimeDependencyOverlayApplied -Path $overlayPath | Should -BeTrue
                $unchanged = Get-Content $overlayPath -Raw | ConvertFrom-Json
                $unchanged.generation | Should -Be 2
                $unchanged.appliedGeneration | Should -Be 2
            }
        }

        It "Stamps an explicit overlay generation monotonically for the update path" {
            # Phase 7 P2: the update cycle stamps the exact generation its repair
            # plan restarted for, while a concurrent fast apply may have already
            # written a newer one. The marker must never go backwards.
            InModuleScope DNS {
                $overlayPath = Join-Path $TestDrive 'runtime-dependency-explicit-generation.json'
                $first = [PSCustomObject]@{
                    dependencyHost = 'cdn-explicit-one.example'
                    anchorHost     = 'www.reddit.com'
                    requestTypes   = @('script')
                    firstSeen      = [DateTimeOffset]::UtcNow.ToString('o')
                    lastSeen       = [DateTimeOffset]::UtcNow.ToString('o')
                    expiresAt      = [DateTimeOffset]::UtcNow.AddDays(1).ToString('o')
                    source         = 'firefox-webrequest-local'
                }
                $second = [PSCustomObject]@{
                    dependencyHost = 'cdn-explicit-two.example'
                    anchorHost     = 'www.reddit.com'
                    requestTypes   = @('image')
                    firstSeen      = [DateTimeOffset]::UtcNow.ToString('o')
                    lastSeen       = [DateTimeOffset]::UtcNow.ToString('o')
                    expiresAt      = [DateTimeOffset]::UtcNow.AddDays(1).ToString('o')
                    source         = 'firefox-webrequest-local'
                }
                Write-OpenPathRuntimeDependencyOverlay -Entries @($first) -Path $overlayPath
                Write-OpenPathRuntimeDependencyOverlay -Entries @($first, $second) -Path $overlayPath

                $state = Get-OpenPathRuntimeDependencyOverlayState -Path $overlayPath
                $state.Exists | Should -BeTrue
                $state.Generation | Should -Be 2
                $state.AppliedGeneration | Should -Be 0

                (Set-OpenPathRuntimeDependencyOverlayApplied -Path $overlayPath -Generation 1) | Should -BeTrue
                (Get-OpenPathRuntimeDependencyOverlayState -Path $overlayPath).AppliedGeneration | Should -Be 1

                # Re-stamping an older generation never lowers the marker.
                (Set-OpenPathRuntimeDependencyOverlayApplied -Path $overlayPath -Generation 1) | Should -BeTrue
                (Get-OpenPathRuntimeDependencyOverlayState -Path $overlayPath).AppliedGeneration | Should -Be 1

                # Without an explicit generation the document generation is stamped.
                (Set-OpenPathRuntimeDependencyOverlayApplied -Path $overlayPath) | Should -BeTrue
                (Get-OpenPathRuntimeDependencyOverlayState -Path $overlayPath).AppliedGeneration | Should -Be 2
            }
        }

        It "Skips rewriting generated Acrylic files whose content is unchanged" {
            InModuleScope DNS {
                $path = Join-Path $TestDrive 'AcrylicHosts.txt'
                (Write-AcrylicTextFile -Path $path -Content "line1`n" -Description 'test content') | Should -BeTrue
                $firstWrite = (Get-Item -LiteralPath $path).LastWriteTimeUtc

                Start-Sleep -Milliseconds 50
                (Write-AcrylicTextFile -Path $path -Content "line1`n" -Description 'test content' -SkipIfUnchanged) | Should -BeFalse
                (Get-Item -LiteralPath $path).LastWriteTimeUtc | Should -Be $firstWrite

                (Write-AcrylicTextFile -Path $path -Content "line2`n" -Description 'test content' -SkipIfUnchanged) | Should -BeTrue
                (Get-Content -LiteralPath $path -Raw) | Should -Be "line2`n"
            }
        }

        It "Does not rewrite AcrylicHosts.txt when only the generated timestamp changed" {
            # Phase 7 P3: the Update writes the hosts file, and seconds later the
            # runtime dependency fast apply re-renders the same effective content.
            # The `# Generated:` header changes on every render, so the file was
            # rewritten and Acrylic was restarted for a byte-level diff only.
            # The effective content (ignoring that header) must decide the write.
            InModuleScope DNS {
                $acrylicPath = Join-Path $TestDrive 'acrylic-timestamp'
                New-Item -ItemType Directory -Path $acrylicPath -Force | Out-Null
                $hostsPath = Join-Path $acrylicPath 'AcrylicHosts.txt'

                Mock Get-AcrylicPath { $acrylicPath }
                Mock Set-AcrylicConfiguration { $true }
                Mock Get-OpenPathConfig { [PSCustomObject]@{ captivePortalDomains = @() } }
                Mock Get-OpenPathDnsSettings { [PSCustomObject]@{ PrimaryDNS = '1.1.1.1'; SecondaryDNS = '1.0.0.1'; MaxDomains = 50 } }
                Mock Get-OpenPathRuntimeDependencyDomains { @() }

                (Update-AcrylicHost -WhitelistedDomains @('example.com') -BlockedSubdomains @()) | Should -BeTrue
                $firstContent = Get-Content -LiteralPath $hostsPath -Raw
                $firstContent | Should -Match '(?m)^# Generated: '
                # Simulate the timestamp of the file the Update just wrote.
                $olderContent = $firstContent -replace '(?m)^# Generated: .*$', '# Generated: 2000-01-01 00:00:00'
                Set-Content -LiteralPath $hostsPath -Value $olderContent -NoNewline -Encoding ascii

                (Update-AcrylicHost -WhitelistedDomains @('example.com') -BlockedSubdomains @()) | Should -BeTrue

                # Only the header would differ: the file must keep the previous
                # generated stamp instead of being rewritten (and reloaded).
                (Get-Content -LiteralPath $hostsPath -Raw) | Should -Be $olderContent
            }
        }

        It "Tightens the Acrylic service wait and DNS flush hot paths" {
            $servicePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Service.ps1"
            $serviceContent = Get-Content $servicePath -Raw

            Assert-ContentContainsAll -Content $serviceContent -Needles @(
                'function Wait-AcrylicServiceStatus',
                'Start-Sleep -Milliseconds 100',
                'function Clear-OpenPathDnsClientCache',
                'DnsFlushResolverCache',
                'ipconfig'
            )

            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $configContent = Get-Content $configPath -Raw
            Assert-ContentContainsAll -Content $configContent -Needles @(
                'Write-AcrylicHostsFile -Path $hostsPath -Content $content -SkipIfUnchanged',
                'Write-AcrylicConfigFile -Path $configPath -Content $iniContent -SkipIfUnchanged',
                'Acrylic configuration unchanged; skipping rewrite'
            )
        }

        It "Builds runtime dependency validation sets once per batch and caches them per process" {
            $overlayPath = Join-Path $PSScriptRoot ".." "lib" "internal" "RuntimeDependency.Overlay.ps1"
            $overlayContent = Get-Content $overlayPath -Raw
            Assert-ContentContainsAll -Content $overlayContent -Needles @(
                '$blockedSubdomainSet = New-OpenPathRuntimeDependencyBlockedSubdomainSet',
                '-WhitelistSet $whitelistSet',
                '-ProtectedHosts $protectedSet',
                '-BlockedSubdomainSet $blockedSubdomainSet'
            )

            $policyPath = Join-Path $PSScriptRoot ".." "lib" "internal" "RuntimeDependency.Policy.ps1"
            $policyContent = Get-Content $policyPath -Raw
            Assert-ContentContainsAll -Content $policyContent -Needles @(
                'function New-OpenPathRuntimeDependencyPolicyContext',
                'function Get-OpenPathRuntimeDependencyPolicyContext',
                '[System.Collections.Generic.HashSet[string]]$WhitelistSet',
                '[System.Collections.Generic.HashSet[string]]$ProtectedHosts',
                '[System.Collections.Generic.HashSet[string]]$BlockedSubdomainSet'
            )

            InModuleScope DNS {
                $contextA = Get-OpenPathRuntimeDependencyPolicyContext -CacheKey 'key-1' -WhitelistedDomains @('allowed.example') -BlockedSubdomains @()
                $contextB = Get-OpenPathRuntimeDependencyPolicyContext -CacheKey 'key-1' -WhitelistedDomains @('other.example') -BlockedSubdomains @()
                # Same cache key: the cached context is returned even when the inputs differ.
                [object]::ReferenceEquals($contextA, $contextB) | Should -BeTrue

                $contextC = Get-OpenPathRuntimeDependencyPolicyContext -CacheKey 'key-2' -WhitelistedDomains @('other.example') -BlockedSubdomains @()
                [object]::ReferenceEquals($contextA, $contextC) | Should -BeFalse
                $contextC.WhitelistSet.Contains('other.example') | Should -BeTrue
            }
        }

        It "Dedupe, prunes expired runtime dependency overlay entries, and enforces capacity" -Skip:(-not $IsWindows) {
            InModuleScope DNS {
                $overlayPath = Join-Path $TestDrive "runtime-dependency-overlay.json"
                $now = [DateTimeOffset]::UtcNow
                $entries = @(
                    [PSCustomObject]@{
                        dependencyHost = 'old.example'
                        anchorHost = 'www.reddit.com'
                        requestTypes = @('image')
                        firstSeen = $now.AddDays(-3).ToString('o')
                        lastSeen = $now.AddDays(-3).ToString('o')
                        expiresAt = $now.AddDays(-1).ToString('o')
                        source = 'firefox-webrequest-local'
                    },
                    [PSCustomObject]@{
                        dependencyHost = 'cdn-one.example'
                        anchorHost = 'www.reddit.com'
                        requestTypes = @('script')
                        firstSeen = $now.AddMinutes(-10).ToString('o')
                        lastSeen = $now.AddMinutes(-10).ToString('o')
                        expiresAt = $now.AddDays(1).ToString('o')
                        source = 'firefox-webrequest-local'
                    }
                )
                Write-OpenPathRuntimeDependencyOverlay -Entries $entries -Path $overlayPath

                $updated = Update-OpenPathRuntimeDependencyOverlay `
                    -Entries (Read-OpenPathRuntimeDependencyOverlay -Path $overlayPath) `
                    -Requests @(
                        [PSCustomObject]@{ anchorHost = 'www.reddit.com'; dependencyHost = 'cdn-one.example'; requestType = 'image' },
                        [PSCustomObject]@{ anchorHost = 'www.reddit.com'; dependencyHost = 'cdn-two.example'; requestType = 'script' },
                        [PSCustomObject]@{ anchorHost = 'www.reddit.com'; dependencyHost = 'cdn-three.example'; requestType = 'script' }
                    ) `
                    -WhitelistedDomains @('reddit.com') `
                    -BlockedSubdomains @() `
                    -Capacity 2 `
                    -TtlDays 7

                $updated.Entries.Count | Should -Be 2
                $updated.Entries.dependencyHost | Should -Not -Contain 'old.example'
                $updated.Entries.dependencyHost | Should -Contain 'cdn-one.example'
                $cdnOne = @($updated.Entries | Where-Object { $_.dependencyHost -eq 'cdn-one.example' })[0]
                @($cdnOne.requestTypes) | Should -Contain 'script'
                @($cdnOne.requestTypes) | Should -Contain 'image'
            }
        }

        It "Logs an auditable telemetry line for each net-new runtime dependency auto-allow" -Skip:(-not $IsWindows) {
            Mock Write-OpenPathLog { } -ModuleName DNS

            InModuleScope DNS {
                $updated = Update-OpenPathRuntimeDependencyOverlay `
                    -Entries @() `
                    -Requests @(
                        [PSCustomObject]@{ anchorHost = 'www.reddit.com'; dependencyHost = 'cdn-new.example'; requestType = 'script' }
                    ) `
                    -WhitelistedDomains @('reddit.com') `
                    -BlockedSubdomains @()

                $updated.Entries.dependencyHost | Should -Contain 'cdn-new.example'
            }

            Should -Invoke Write-OpenPathLog -ModuleName DNS -Times 1 -ParameterFilter {
                $Message -match 'runtime-dependency auto-allow' -and $Message -match 'cdn-new\.example'
            }
        }

        # Update-AcrylicHost genuinely needs a real Acrylic DNS Proxy installation on disk (it
        # writes AcrylicHosts.txt under the detected install path and returns $false when Acrylic
        # isn't found), so this one is legitimately environment-optional -- unlike the two Contexts
        # above. The old gate combined that with Test-FunctionExists checks and was evaluated at
        # Pester discovery time (before BeforeAll imports the module), so it was always false
        # regardless of whether Acrylic was actually installed. Move the check into the test body
        # so it runs after the module import and reflects the real install state.
        It "Generates valid hosts content" {
            if (-not (Test-AcrylicInstalled)) {
                Set-ItResult -Skipped -Because 'requires a real Acrylic DNS Proxy installation on disk'
                return
            }

            $result = Update-AcrylicHost -WhitelistedDomains @("example.com", "test.com") -BlockedSubdomains @()
            $result | Should -BeTrue
        }

        It "Builds Acrylic hosts content from a generated definition in official FW/sinkhole order" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('example.com', 'test.com') `
                    -BlockedSubdomains @('ads.other-example.com') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $expectedNeedles = @(
                    '# ESSENTIAL DOMAINS (always allowed)',
                    'FW raw.githubusercontent.com',
                    'FW >raw.githubusercontent.com',
                    '# BLOCKED SUBDOMAINS (1)',
                    'NX >ads.other-example.com',
                    '# WHITELISTED DOMAINS (2)',
                    'FW example.com',
                    'FW >example.com',
                    'FW test.com',
                    'FW >test.com',
                    '# Upstream DNS: 1.1.1.1'
                )

                foreach ($needle in $expectedNeedles) {
                    $content.Contains($needle) | Should -BeTrue -Because "Expected generated hosts content to include '$needle'"
                }

                $content | Should -Not -Match 'FORWARD >'
                $content | Should -Not -Match 'NX >\*'

                $whitelistSectionIndex = $content.IndexOf('# WHITELISTED DOMAINS')
                $whitelistSectionIndex | Should -BeGreaterThan -1
                $content | Should -Not -Match '(?m)^NX \*\s*$'

                @($definition.EffectiveWhitelistedDomains).Count | Should -Be 2
                $definition.WasTruncated | Should -BeFalse
            }
        }

        It "Keeps the localhost policy rule out of Acrylic hosts and the affinity mask" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('example.com', 'localhost') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match '(?m)^FW example\.com$'
                $content | Should -Not -Match '(?m)^FW localhost$'
                $content | Should -Not -Match '(?m)^FW >localhost$'
                $definition.EffectiveWhitelistedDomains | Should -Not -Contain 'localhost'
                $definition.DomainAffinityMask | Should -Not -Match '(?:^|;)localhost(?:;|$)'
            }
        }

        It "Keeps the file:// rule out of Acrylic hosts and the affinity mask" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('example.com', 'file://') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match '(?m)^FW example\.com$'
                $content | Should -Not -Match '(?m)^FW file://$'
                $content | Should -Not -Match '(?m)^FW >file://$'
                $definition.EffectiveWhitelistedDomains | Should -Not -Contain 'file://'
                $definition.DomainAffinityMask | Should -Not -Match '(?:^|;)file://(?:;|$)'
            }
        }

        It "Renders Microsoft system domains as essential FW rules" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('example.com') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                foreach ($domain in @(
                        'windowsupdate.com',
                        'delivery.mp.microsoft.com',
                        'definitionupdates.microsoft.com',
                        'edge.microsoft.com',
                        'login.microsoftonline.com',
                        'azureedge.net',
                        'blob.core.windows.net'
                    )) {
                    $content | Should -Match "(?m)^FW $([regex]::Escape($domain))$"
                    $content | Should -Match "(?m)^FW >$([regex]::Escape($domain))$"
                    $definition.DomainAffinityMask | Should -Match "$([regex]::Escape($domain));\*\.$([regex]::Escape($domain))"
                }

                $content | Should -Not -Match '\*\.windowsupdate\.com'
            }
        }

        It "Renders Firefox update and security domains as essential FW rules" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('example.com') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                foreach ($domain in @(
                        'aus5.mozilla.org',
                        'download.mozilla.org',
                        'download.cdn.mozilla.net',
                        'archive.mozilla.org',
                        'firefox.settings.services.mozilla.com',
                        'firefox-settings-attachments.cdn.mozilla.net',
                        'content-signature-2.cdn.mozilla.net',
                        'addons.mozilla.org',
                        'versioncheck.addons.mozilla.org',
                        'services.addons.mozilla.org',
                        'safebrowsing.googleapis.com',
                        'ciscobinary.openh264.org',
                        'redirector.gvt1.com',
                        'clients2.googleusercontent.com'
                    )) {
                    $content | Should -Match "(?m)^FW $([regex]::Escape($domain))$"
                    $content | Should -Match "(?m)^FW >$([regex]::Escape($domain))$"
                    $definition.DomainAffinityMask | Should -Match "$([regex]::Escape($domain));\*\.$([regex]::Escape($domain))"
                }

                $content | Should -Not -Match 'incoming\.telemetry\.mozilla\.org'
                $content | Should -Not -Match 'ads\.mozilla\.org'
                $content | Should -Not -Match 'mozilla\.cloudflare-dns\.com'
            }
        }

        It "Keeps blocked descendants ahead of a whitelisted parent wildcard" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('example.com') `
                    -BlockedSubdomains @('ads.example.com') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition
                $lines = @($content -split "`n")
                $regexForwardRules = @(
                    $lines | Where-Object {
                        $_.StartsWith('FW /^') -and
                        $_.Contains('ads\.example\.com') -and
                        $_.Contains('example\.com$')
                    }
                )
                $regexRule = $regexForwardRules[0]
                $regexPattern = $regexRule.Substring(4).TrimStart('/').Replace('\\', '\')

                $content.Contains('FW example.com') | Should -BeTrue
                $content.Contains('NX >ads.example.com') | Should -BeTrue
                $content.Contains('FW >example.com') | Should -BeFalse
                $regexRule | Should -Not -Match '\\\\\.'
                $regexForwardRules.Count | Should -Be 1
                'www.example.com' | Should -Match $regexPattern
                'ads.example.com' | Should -Not -Match $regexPattern
                'cdn.ads.example.com' | Should -Not -Match $regexPattern
                # Allowed siblings (www.example.com) need the parent wildcard to reach
                # an upstream; the blocked descendant is excluded by a negation that
                # precedes every positive entry.
                $definition.DomainAffinityMask | Should -Match '(?:^|;)example\.com;\*\.example\.com(?:;|$)'
                $definition.DomainAffinityMask | Should -Match '^(?:\^[^;]+;)*\^ads\.example\.com;\^\*\.ads\.example\.com;'
                $definition.DomainAffinityMask | Should -Not -Match '(?:^|;)[^\^;]+;\^'
                $definition.DomainAffinityMask | Should -Not -Match '(?:^|;)(?:\*\.)?ads\.example\.com'
            }
        }

        It "Renders runtime dependency overlay entries as exact hosts before the default block" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('allowed.example') `
                    -BlockedSubdomains @('blocked.cdn.example') `
                    -RuntimeDependencyDomains @('cdn.example', 'blocked.cdn.example') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match '# LOCAL RUNTIME DEPENDENCIES \(1\)'
                $content | Should -Match '(?m)^FW cdn\.example$'
                $content | Should -Not -Match 'FW >cdn\.example'
                $content | Should -Not -Match '(?m)^FW blocked\.cdn\.example$'

                $overlayRuleIndex = $content.IndexOf('FW cdn.example')
                $overlayRuleIndex | Should -BeGreaterThan -1
                $definition.DomainAffinityMask | Should -Match 'cdn\.example'
            }
        }

        It "Keeps runtime dependency overlays for anchors covered by a whitelisted parent domain" -Skip:(-not $IsWindows) {
            $previousOverlayPath = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH
            $overlayPath = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-runtime-overlay-" + [Guid]::NewGuid().ToString("N") + ".json")

            try {
                $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $overlayPath
                @{
                    version = 1
                    updatedAt = (Get-Date).ToUniversalTime().ToString('o')
                    entries = @(
                        @{
                            dependencyHost = 'www.redditstatic.com'
                            anchorHost = 'www.reddit.com'
                            requestTypes = @('script')
                            firstSeen = (Get-Date).ToUniversalTime().ToString('o')
                            lastSeen = (Get-Date).ToUniversalTime().ToString('o')
                            expiresAt = (Get-Date).ToUniversalTime().AddDays(1).ToString('o')
                            source = 'firefox-webrequest-local'
                        }
                    )
                } | ConvertTo-Json -Depth 8 | Set-Content $overlayPath -Encoding UTF8 -Force

                InModuleScope DNS {
                    $domains = Get-OpenPathRuntimeDependencyDomains `
                        -WhitelistedDomains @('reddit.com') `
                        -BlockedSubdomains @() `
                        -Prune

                    $domains | Should -Contain 'www.redditstatic.com'
                }
            }
            finally {
                if ($null -eq $previousOverlayPath) {
                    Remove-Item Env:\OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH -ErrorAction SilentlyContinue
                }
                else {
                    $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $previousOverlayPath
                }
                Remove-Item $overlayPath -Force -ErrorAction SilentlyContinue
            }
        }

        It "Processes queued reddit runtime dependencies into exact FW rules before the default block" -Skip:(-not $IsWindows) {
            $previousOverlayPath = $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH
            $previousQueuePath = $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH
            $tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-runtime-queue-" + [Guid]::NewGuid().ToString("N"))
            $overlayPath = Join-Path $tempRoot "runtime-dependency-overlay.json"
            $queuePath = Join-Path $tempRoot "runtime-dependency-queue"

            try {
                New-Item -ItemType Directory -Path $queuePath -Force | Out-Null
                $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $overlayPath
                $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH = $queuePath

                @{
                    version = 1
                    queuedAt = (Get-Date).ToUniversalTime().ToString('o')
                    anchorHost = 'www.reddit.com'
                    dependencyHost = 'www.redditstatic.com'
                    requestType = 'xmlhttprequest'
                    source = 'firefox-webrequest-local'
                } | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $queuePath "request.json") -Encoding UTF8 -Force
                @{
                    version = 1
                    queuedAt = (Get-Date).ToUniversalTime().ToString('o')
                    anchorHost = 'www.reddit.com'
                    dependencyHost = 'emoji.redditmedia.com'
                    requestType = 'image'
                    source = 'firefox-webrequest-local'
                } | ConvertTo-Json -Depth 8 | Set-Content (Join-Path $queuePath "request-image.json") -Encoding UTF8 -Force

                InModuleScope DNS {
                    $queueResult = Invoke-OpenPathRuntimeDependencyQueue `
                        -WhitelistedDomains @('reddit.com') `
                        -BlockedSubdomains @()

                    $queueResult.Changed | Should -BeTrue
                    $queueResult.Processed | Should -Be 2

                    $domains = Get-OpenPathRuntimeDependencyDomains `
                        -WhitelistedDomains @('reddit.com') `
                        -BlockedSubdomains @() `
                        -Prune

                    $domains | Should -Contain 'www.redditstatic.com'
                    $domains | Should -Contain 'emoji.redditmedia.com'

                    $definition = New-AcrylicHostsDefinition `
                        -WhitelistedDomains @('reddit.com') `
                        -BlockedSubdomains @() `
                        -RuntimeDependencyDomains $domains `
                        -DnsSettings ([PSCustomObject]@{
                            PrimaryDNS = '1.1.1.1'
                            SecondaryDNS = '1.0.0.1'
                            MaxDomains = 10
                        })
                    $content = ConvertTo-AcrylicHostsContent -Definition $definition

                    $content | Should -Match '(?m)^FW www\.redditstatic\.com$'
                    $content | Should -Match '(?m)^FW emoji\.redditmedia\.com$'
                    $content | Should -Not -Match '(?m)^FW >www\.redditstatic\.com$'
                    $content | Should -Not -Match '(?m)^FW >emoji\.redditmedia\.com$'
                    $dependencyRuleIndex = $content.IndexOf('FW www.redditstatic.com')
                    $dependencyRuleIndex | Should -BeGreaterThan -1
                }
            }
            finally {
                if ($null -eq $previousOverlayPath) {
                    Remove-Item Env:\OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH -ErrorAction SilentlyContinue
                }
                else {
                    $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH = $previousOverlayPath
                }
                if ($null -eq $previousQueuePath) {
                    Remove-Item Env:\OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH -ErrorAction SilentlyContinue
                }
                else {
                    $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH = $previousQueuePath
                }
                Remove-Item $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It "Renders sslip.io fixture exact hosts locally while forwarding descendants" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('portal.127.0.0.1.sslip.io', 'site.10.20.30.40.sslip.io', 'lan.192-168-56-103.sslip.io') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match '127\.0\.0\.1 portal\.127\.0\.0\.1\.sslip\.io'
                $content | Should -Match '(?m)^# FW >portal\.127\.0\.0\.1\.sslip\.io$'
                $content | Should -Match '(?m)^# FW >site\.10\.20\.30\.40\.sslip\.io$'
                $content | Should -Match '10\.20\.30\.40 site\.10\.20\.30\.40\.sslip\.io'
                $content | Should -Match '192\.168\.56\.103 lan\.192-168-56-103\.sslip\.io'
                $content | Should -Not -Match 'FW portal\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '(?<!\*\.)portal\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '(?<!\*\.)site\.10\.20\.30\.40\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '(?<!\*\.)lan\.192-168-56-103\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '\*\.portal\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '\*\.site\.10\.20\.30\.40\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '\*\.lan\.192-168-56-103\.sslip\.io'
            }
        }

        It "Forwards static sslip fixture hosts exactly when descendants are blocked" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('base-only.127.0.0.1.sslip.io') `
                    -BlockedSubdomains @('cdn.base-only.127.0.0.1.sslip.io') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match '(?m)^NX >cdn\.base-only\.127\.0\.0\.1\.sslip\.io$'
                $content | Should -Match '(?m)^127\.0\.0\.1 base-only\.127\.0\.0\.1\.sslip\.io$'
                $content | Should -Match '(?m)^# FW base-only\.127\.0\.0\.1\.sslip\.io$'
                $content | Should -Match '(?m)^# FW /\^\(\?!\(\?:\.\*\\\.\)\?\(\?:cdn\\.base-only\\.127\\.0\\.0\\.1\\.sslip\\.io\)\$\)\.\*\\.base-only\\.127\\.0\\.0\\.1\\.sslip\\.io\$$'
                $definition.DomainAffinityMask | Should -Match '(?<!\*\.)base-only\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '(?:^|;)\*\.base-only\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Match '\^cdn\.base-only\.127\.0\.0\.1\.sslip\.io;\^\*\.cdn\.base-only\.127\.0\.0\.1\.sslip\.io'
                $definition.DomainAffinityMask | Should -Not -Match '(?:^|;)(?:\*\.)?cdn\.base-only\.127\.0\.0\.1\.sslip\.io'
            }
        }

        It "Includes static sslip fixture hosts in the Acrylic affinity mask" {
            $script:capturedAcrylicConfig = $null

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '1.1.1.1'
                    SecondaryDNS = '1.0.0.1'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Test-Path { $false } -ModuleName DNS -ParameterFilter { $Path -like '*AcrylicConfiguration.ini' }
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                }
            } -ModuleName DNS

            $result = Set-AcrylicConfiguration `
                -WhitelistedDomains @('ajax-auto-allow-origin.127.0.0.1.sslip.io', 'example.com') `
                -RuntimeDependencyDomains @('ajax-auto-allow-font.127.0.0.1.sslip.io')

            $result | Should -BeTrue
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*(?:^|[=;])ajax-auto-allow-origin\.127\.0\.0\.1\.sslip\.io(?:;|$)'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*\*\.ajax-auto-allow-origin\.127\.0\.0\.1\.sslip\.io'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*(?:^|[=;])ajax-auto-allow-font\.127\.0\.0\.1\.sslip\.io'
            $script:capturedAcrylicConfig | Should -Match 'SecondaryServerDomainNameAffinityMask=.*(?:^|[=;])ajax-auto-allow-origin\.127\.0\.0\.1\.sslip\.io(?:;|$)'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*example\.com;\*\.example\.com'
        }

        It "Keeps Acrylic hosts modeling and rendering split into helpers" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "DNS.psm1"
            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $modelPath = Join-Path $PSScriptRoot ".." "lib" "internal" "AcrylicHostsModel.ps1"
            $rendererPath = Join-Path $PSScriptRoot ".." "lib" "internal" "AcrylicHostsRenderer.ps1"
            $moduleContent = Get-Content $modulePath -Raw
            $configContent = Get-Content $configPath -Raw
            $modelContent = Get-Content $modelPath -Raw
            $rendererContent = Get-Content $rendererPath -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                "AcrylicHostsModel.ps1",
                "AcrylicHostsRenderer.ps1",
                "DNS.Acrylic.Install.ps1",
                "DNS.Acrylic.Config.ps1",
                "DNS.Acrylic.Service.ps1",
                "DNS.Diagnostics.ps1"
            )

            Assert-ContentContainsAll -Content $modelContent -Needles @(
                'function Test-AcrylicStaticAddressDomain',
                'function Get-AcrylicForwardRules',
                'function New-AcrylicHostsDefinition'
            )
            $modelContent | Should -Not -Match "-Lines @\('NX \*'\)"
            Assert-ContentContainsAll -Content $rendererContent -Needles @(
                'function ConvertTo-AcrylicHostsContent'
            )
            Assert-ContentContainsAll -Content $configContent -Needles @(
                'function Get-OpenPathDnsSettings',
                '$definition = New-AcrylicHostsDefinition',
                '$content = ConvertTo-AcrylicHostsContent -Definition $definition'
            )
            foreach ($movedFunction in @(
                    'Resolve-SslipIpv4Address',
                    'Get-AcrylicForwardRules',
                    'New-AcrylicHostsDefinition',
                    'ConvertTo-AcrylicHostsContent',
                    'Set-AcrylicGlobalSetting',
                    'Set-AcrylicAllowedAddress',
                    'Get-OpenPathRuntimeDependencyOverlayPath',
                    'Read-OpenPathRuntimeDependencyOverlay',
                    'Write-OpenPathRuntimeDependencyOverlay',
                    'Invoke-OpenPathRuntimeDependencyQueue',
                    'Normalize-OpenPathRuntimeDependencyHost'
                )) {
                $configContent | Should -Not -Match "function\s+$movedFunction\b"
            }

            $configContent | Should -Not -Match '\$content = @"'
        }

        It "Retries Acrylic DNS resolution before reporting failure" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Diagnostics.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Resolve-OpenPathDnsWithRetry',
                '[int]$MaxAttempts = 12',
                'Start-Sleep -Milliseconds $DelayMilliseconds',
                'Resolve-OpenPathDnsWithRetry',
                'Write-OpenPathLog "DNS resolution failed'
            )
        }

        It "Configures Acrylic to ignore upstream negative responses while keeping hosts policy enabled" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '"IgnoreNegativeResponsesFromPrimaryServer" = "No"',
                '"IgnoreNegativeResponsesFromSecondaryServer" = "No"',
                '"AddressCacheDisabled" = "No"',
                '"AddressCacheNegativeTime" = "0"'
            )
            $content | Should -Not -Match '"AddressCacheDisabled"\s*=\s*"Yes"'
        }

        It "Limits Acrylic upstream affinity masks to essential and whitelisted domains" {
            $script:capturedAcrylicConfig = $null
            $script:capturedAcrylicConfigEncoding = $null

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '1.1.1.1'
                    SecondaryDNS = '1.0.0.1'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Test-Path { $false } -ModuleName DNS -ParameterFilter { $Path -like '*AcrylicConfiguration.ini' }
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                    $script:capturedAcrylicConfigEncoding = 'ASCII'
                }
            } -ModuleName DNS

            $result = Set-AcrylicConfiguration -WhitelistedDomains @('example.com', 'test.com')

            $result | Should -BeTrue
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            Assert-ContentContainsAll -Content $script:capturedAcrylicConfig -Needles @(
                '[GlobalSection]',
                'PrimaryServerDomainNameAffinityMask=raw.githubusercontent.com;*.raw.githubusercontent.com',
                'SecondaryServerDomainNameAffinityMask=raw.githubusercontent.com;*.raw.githubusercontent.com',
                'windowsupdate.com;*.windowsupdate.com',
                'delivery.mp.microsoft.com;*.delivery.mp.microsoft.com',
                'login.microsoftonline.com;*.login.microsoftonline.com',
                'azureedge.net;*.azureedge.net',
                'blob.core.windows.net;*.blob.core.windows.net',
                'aus5.mozilla.org;*.aus5.mozilla.org',
                'download.mozilla.org;*.download.mozilla.org',
                'archive.mozilla.org;*.archive.mozilla.org',
                'firefox.settings.services.mozilla.com;*.firefox.settings.services.mozilla.com',
                'versioncheck.addons.mozilla.org;*.versioncheck.addons.mozilla.org',
                'safebrowsing.googleapis.com;*.safebrowsing.googleapis.com',
                'ciscobinary.openh264.org;*.ciscobinary.openh264.org',
                'example.com;*.example.com',
                'test.com;*.test.com',
                'PrimaryServerPort=53',
                'PrimaryServerProtocol=UDP',
                'SecondaryServerPort=53',
                'SecondaryServerProtocol=UDP',
                'LocalIPv4BindingAddress=127.0.0.1',
                'LocalIPv6BindingAddress=',
                '[AllowedAddressesSection]',
                'IP1=127.*',
                'IP2=::1',
                'IgnoreNegativeResponsesFromPrimaryServer=No',
                'IgnoreNegativeResponsesFromSecondaryServer=No',
                # A SERVFAIL from one upstream (seen live: a school network's primary
                # resolver failing every query) must not mask the other's good answer.
                'IgnoreFailureResponsesFromPrimaryServer=Yes',
                'IgnoreFailureResponsesFromSecondaryServer=Yes',
                'AddressCacheDisabled=No'
            )
            Assert-IsAsciiEncoding $script:capturedAcrylicConfigEncoding
            $script:capturedAcrylicConfig | Should -Not -Match 'PrimaryServerDomainNameAffinityMask=.*blocked\.127\.0\.0\.1\.sslip\.io'
            $script:capturedAcrylicConfig | Should -Not -Match 'SecondaryServerDomainNameAffinityMask=.*blocked\.127\.0\.0\.1\.sslip\.io'
        }

        It "Keeps the whitelisted parent affinity wildcard when descendants are blocked" {
            $script:capturedAcrylicConfig = $null

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '1.1.1.1'
                    SecondaryDNS = '1.0.0.1'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Test-Path { $false } -ModuleName DNS -ParameterFilter { $Path -like '*AcrylicConfiguration.ini' }
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                }
            } -ModuleName DNS

            $result = Set-AcrylicConfiguration `
                -WhitelistedDomains @('base-only.example.test', 'static.example.test') `
                -BlockedSubdomains @('cdn.base-only.example.test')

            $result | Should -BeTrue
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*;base-only\.example\.test;\*\.base-only\.example\.test'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=\^cdn\.base-only\.example\.test;\^\*\.cdn\.base-only\.example\.test;'
            $script:capturedAcrylicConfig | Should -Not -Match 'PrimaryServerDomainNameAffinityMask=.*[=;](?:\*\.)?cdn\.base-only\.example\.test'
            $script:capturedAcrylicConfig | Should -Not -Match 'PrimaryServerDomainNameAffinityMask=(?:.*;)?[^\^;\r\n]+;\^'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*static\.example\.test;\*\.static\.example\.test'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*raw\.githubusercontent\.com;\*\.raw\.githubusercontent\.com'
            $script:capturedAcrylicConfig | Should -Match 'SecondaryServerDomainNameAffinityMask=\^cdn\.base-only\.example\.test;\^\*\.cdn\.base-only\.example\.test;.*;base-only\.example\.test;\*\.base-only\.example\.test'
        }

        It "Does not forward runtime dependency domains blocked by policy" {
            $script:capturedAcrylicConfig = $null

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '1.1.1.1'
                    SecondaryDNS = '1.0.0.1'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Test-Path { $false } -ModuleName DNS -ParameterFilter { $Path -like '*AcrylicConfiguration.ini' }
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                }
            } -ModuleName DNS

            $definition = InModuleScope DNS {
                New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('base-only.127.0.0.1.sslip.io') `
                    -BlockedSubdomains @('cdn.base-only.127.0.0.1.sslip.io') `
                    -RuntimeDependencyDomains @('cdn.base-only.127.0.0.1.sslip.io', 'api.base-only.127.0.0.1.sslip.io') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })
            }

            $definition.RuntimeDependencyDomains | Should -Not -Contain 'cdn.base-only.127.0.0.1.sslip.io'
            $definition.DomainAffinityMask | Should -Not -Match '(?:^|;)(?:\*\.)?cdn\.base-only\.127\.0\.0\.1\.sslip\.io'
            $definition.DomainAffinityMask | Should -Match 'api\.base-only\.127\.0\.0\.1\.sslip\.io'

            $result = Set-AcrylicConfiguration `
                -WhitelistedDomains @('base-only.127.0.0.1.sslip.io') `
                -BlockedSubdomains @('cdn.base-only.127.0.0.1.sslip.io') `
                -RuntimeDependencyDomains @('cdn.base-only.127.0.0.1.sslip.io', 'api.base-only.127.0.0.1.sslip.io')

            $result | Should -BeTrue
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            $script:capturedAcrylicConfig | Should -Not -Match 'PrimaryServerDomainNameAffinityMask=.*[=;](?:\*\.)?cdn\.base-only\.127\.0\.0\.1\.sslip\.io'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*api\.base-only\.127\.0\.0\.1\.sslip\.io'
        }

        It "Allows install-time Acrylic configuration before any classroom whitelist exists" {
            $script:capturedAcrylicConfig = $null

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '1.1.1.1'
                    SecondaryDNS = '1.0.0.1'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Test-Path { $false } -ModuleName DNS -ParameterFilter { $Path -like '*AcrylicConfiguration.ini' }
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                }
            } -ModuleName DNS

            $result = Set-AcrylicConfiguration

            $result | Should -BeTrue
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            Assert-ContentContainsAll -Content $script:capturedAcrylicConfig -Needles @(
                '[GlobalSection]',
                'PrimaryServerDomainNameAffinityMask=raw.githubusercontent.com;*.raw.githubusercontent.com',
                'PrimaryServerPort=53',
                'PrimaryServerProtocol=UDP',
                'LocalIPv4BindingAddress=127.0.0.1',
                '[AllowedAddressesSection]',
                'IP1=127.*',
                'IP2=::1',
                'IgnoreNegativeResponsesFromPrimaryServer=No',
                'AddressCacheDisabled=No'
            )
            $script:capturedAcrylicConfig | Should -Not -Match 'example\.com;'
            $script:capturedAcrylicConfig | Should -Match 'PrimaryServerDomainNameAffinityMask=.*raw\.githubusercontent\.com'
        }

        It "Rebuilds Acrylic configuration when the existing ini file is empty" {
            $script:capturedAcrylicConfig = $null
            $temporaryDirectory = Join-Path $TestDrive 'acrylic-empty-existing'
            New-Item -ItemType Directory -Path $temporaryDirectory -Force | Out-Null
            $configPath = "$temporaryDirectory\AcrylicConfiguration.ini"
            '' | Set-Content -Path $configPath -Encoding ASCII

            Mock Get-AcrylicPath { $temporaryDirectory } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '10.74.175.78'
                    SecondaryDNS = '8.8.4.4'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                }
            } -ModuleName DNS

            $result = Set-AcrylicConfiguration -WhitelistedDomains @('nce.wedu.comunidad.madrid')

            $result | Should -BeTrue
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            Assert-ContentContainsAll -Content $script:capturedAcrylicConfig -Needles @(
                '[GlobalSection]',
                'PrimaryServerAddress=10.74.175.78',
                'PrimaryServerDomainNameAffinityMask=raw.githubusercontent.com;*.raw.githubusercontent.com',
                'nce.wedu.comunidad.madrid',
                '[AllowedAddressesSection]',
                'IP1=127.*'
            )
        }

        It "Refuses to write a blank Acrylic configuration file without truncating the existing file" {
            $temporaryDirectory = Join-Path $TestDrive 'acrylic-empty-config'
            New-Item -ItemType Directory -Path $temporaryDirectory -Force | Out-Null
            $configPath = Join-Path $temporaryDirectory 'AcrylicConfiguration.ini'
            $originalContent = "[GlobalSection]`nPrimaryServerAddress=10.74.175.78`n"
            $originalContent | Set-Content -Path $configPath -Encoding ASCII
            $persistedOriginalContent = Get-Content -Path $configPath -Raw

            InModuleScope DNS -Parameters @{
                ConfigPath = $configPath
                PersistedOriginalContent = $persistedOriginalContent
            } {
                { Write-AcrylicConfigFile -Path $ConfigPath -Content " `r`n`t " } | Should -Throw
                (Get-Content -Path $ConfigPath -Raw) | Should -Be $PersistedOriginalContent
            }
        }

        It "Allows updating Acrylic hosts before any classroom whitelist exists" {
            $script:capturedAcrylicConfig = $null
            $script:capturedHostsContent = $null
            $script:capturedHostsEncoding = $null

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Get-OpenPathDnsSettings {
                [PSCustomObject]@{
                    PrimaryDNS = '1.1.1.1'
                    SecondaryDNS = '1.0.0.1'
                    MaxDomains = 10
                }
            } -ModuleName DNS
            Mock Test-Path { $false } -ModuleName DNS
            Mock Write-AcrylicConfigFile {
                param(
                    [string]$Path,
                    [string]$Content
                )

                if ($Path -like '*AcrylicConfiguration.ini') {
                    $script:capturedAcrylicConfig = $Content
                }
            } -ModuleName DNS
            Mock Write-AcrylicHostsFile {
                param(
                    [string]$Path,
                    [string]$Content
                )
                if ($Path -like '*AcrylicHosts.txt') {
                    $script:capturedHostsContent = $Content
                    $script:capturedHostsEncoding = 'ASCII'
                }
            } -ModuleName DNS

            $result = Update-AcrylicHost -WhitelistedDomains @() -BlockedSubdomains @()

            $result | Should -BeTrue
            $script:capturedHostsContent | Should -Not -BeNullOrEmpty
            $script:capturedHostsContent | Should -Match '# WHITELISTED DOMAINS \(0\)'
            $script:capturedHostsContent | Should -Not -Match '(?m)^NX \*\s*$'
            $script:capturedHostsContent | Should -Not -Match 'FW example\.com'
            Assert-IsAsciiEncoding $script:capturedHostsEncoding
            $script:capturedAcrylicConfig | Should -Not -BeNullOrEmpty
            Assert-ContentContainsAll -Content $script:capturedAcrylicConfig -Needles @(
                'PrimaryServerDomainNameAffinityMask=raw.githubusercontent.com;*.raw.githubusercontent.com',
                'IgnoreNegativeResponsesFromPrimaryServer=No',
                'AddressCacheDisabled=No'
            )
        }

        It "Always includes configured control-plane domains in the essential Acrylic allowlist" {
            InModuleScope DNS {
                Mock Get-AcrylicEssentialDomainGroups {
                    @(
                        [PSCustomObject]@{ Comment = '# Control plane and bootstrap/download'; Domains = @('control.example', 'downloads.example', 'raw.githubusercontent.com') },
                        [PSCustomObject]@{ Comment = '# NTP'; Domains = @('time.windows.com') }
                    )
                }

                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('safe.example') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '1.1.1.1'
                        SecondaryDNS = '1.0.0.1'
                        MaxDomains = 10
                    })

                $content = ConvertTo-AcrylicHostsContent -Definition $definition

                $content | Should -Match 'FW control\.example'
                $content | Should -Match 'FW downloads\.example'
                $definition.DomainAffinityMask | Should -Match 'control\.example;\*\.control\.example'
                $definition.DomainAffinityMask | Should -Match 'downloads\.example;\*\.downloads\.example'
            }
        }

                It "Stops Acrylic before purging the address cache and starting it again" {
            $script:acrylicRestartSequence = @()

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Test-Path {
                param([string]$Path)

                return ($Path -like '*AcrylicCache.dat')
            } -ModuleName DNS
            Mock Remove-Item {
                param(
                    [string]$Path,
                    [switch]$Force,
                    [object]$ErrorAction
                )

                if ($Path -like '*AcrylicCache.dat') { $script:acrylicRestartSequence += 'purge' }
            } -ModuleName DNS
            Mock Get-Service {
                [PSCustomObject]@{
                    Name = 'AcrylicDNSProxySvc'
                    Status = 'Running'
                }
            } -ModuleName DNS
            Mock Stop-Service { $script:acrylicRestartSequence += 'stop' } -ModuleName DNS
            Mock Ensure-AcrylicService {
                param(
                    [switch]$Start,
                    [int]$TimeoutSeconds
                )

                if ($Start) { $script:acrylicRestartSequence += 'start' }
                $true
            } -ModuleName DNS
            Mock Wait-AcrylicServiceStatus {
                param(
                    [string]$Name,
                    [string]$Status,
                    [int]$TimeoutSeconds
                )

                [PSCustomObject]@{
                    Name = $Name
                    Status = 'Running'
                }
            } -ModuleName DNS
            Mock Start-Sleep { } -ModuleName DNS

            $result = Restart-AcrylicService

            $result | Should -BeTrue
            $script:acrylicRestartSequence | Should -Be @('stop', 'purge', 'start')
        }

                It "Falls back to Stop-AcrylicService when Stop-Service fails while Acrylic is running" {
            $script:acrylicEnsureTimeouts = @()
            $script:acrylicStopFallbackCalls = 0

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Clear-AcrylicCache { $true } -ModuleName DNS
            Mock Get-Service {
                [PSCustomObject]@{
                    Name = 'AcrylicDNSProxySvc'
                    Status = 'Running'
                }
            } -ModuleName DNS
            Mock Stop-Service {
                throw 'stop failed'
            } -ModuleName DNS
            Mock Stop-AcrylicService {
                $script:acrylicStopFallbackCalls += 1
                $true
            } -ModuleName DNS -ParameterFilter { -not $PSBoundParameters.ContainsKey('WhatIf') }
            Mock Ensure-AcrylicService {
                param(
                    [switch]$Start,
                    [int]$TimeoutSeconds
                )

                if ($Start) {
                    $script:acrylicEnsureTimeouts += $TimeoutSeconds
                }

                $true
            } -ModuleName DNS
            Mock Wait-AcrylicServiceStatus {
                param(
                    [string]$Name,
                    [string]$Status,
                    [int]$TimeoutSeconds
                )

                [PSCustomObject]@{
                    Name = $Name
                    Status = 'Running'
                }
            } -ModuleName DNS
            Mock Start-Sleep { } -ModuleName DNS

            $result = Restart-AcrylicService

            $result | Should -BeTrue
            $script:acrylicStopFallbackCalls | Should -Be 1
            $script:acrylicEnsureTimeouts | Should -Be @(20)
        }

        It "Allows captive portal recovery to bound Acrylic restart waits without batch fallback" {
            $script:acrylicWaitTimeouts = @()
            $script:acrylicEnsureTimeouts = @()

            Mock Get-AcrylicPath { 'C:\Program Files (x86)\Acrylic DNS Proxy' } -ModuleName DNS
            Mock Clear-AcrylicCache { $true } -ModuleName DNS
            Mock Get-Service {
                [PSCustomObject]@{
                    Name = 'AcrylicDNSProxySvc'
                    Status = 'Running'
                }
            } -ModuleName DNS
            Mock Stop-Service { } -ModuleName DNS
            Mock Wait-AcrylicServiceStatus {
                param(
                    [string]$Name,
                    [string]$Status,
                    [int]$TimeoutSeconds
                )

                $script:acrylicWaitTimeouts += $TimeoutSeconds
                [PSCustomObject]@{
                    Name = $Name
                    Status = 'Starting'
                }
            } -ModuleName DNS
            Mock Ensure-AcrylicService {
                param(
                    [switch]$Start,
                    [int]$TimeoutSeconds
                )

                $script:acrylicEnsureTimeouts += $TimeoutSeconds
                $false
            } -ModuleName DNS
            Mock Start-Sleep { } -ModuleName DNS

            $result = Restart-AcrylicService -TimeoutSeconds 4 -SkipBatchFallback

            $result | Should -BeFalse
            $script:acrylicWaitTimeouts | Should -Be @(4)
            $script:acrylicEnsureTimeouts | Should -Be @(4)
        }
    }

    Context "Split DNS for captive-portal domains" {
        It "Renders permanent split DNS for declared captive-portal domains" {
            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $networkPath = Join-Path $PSScriptRoot ".." "lib" "internal" "Common.Network.ps1"
            $commonModulePath = Join-Path $PSScriptRoot ".." "lib" "Common.psm1"
            $dnsModulePath = Join-Path $PSScriptRoot ".." "lib" "DNS.psm1"

            $configContent = Get-Content $configPath -Raw
            $networkContent = Get-Content $networkPath -Raw
            $commonModuleContent = Get-Content $commonModulePath -Raw
            $dnsModuleContent = Get-Content $dnsModulePath -Raw

            Assert-ContentContainsAll -Content $configContent -Needles @(
                'Get-OpenPathSplitDnsPortalUpstreams',
                '"TertiaryServerAddress"',
                '"QuaternaryServerAddress"',
                '"^$portalDomain"',
                '"^*.$portalDomain"',
                'function Test-OpenPathSplitDnsTopologyDrift'
            )
            # Probe domains must stay OFF the network-resolver upstream, or the lab
            # network DNS (which intercepts NCSI hosts) would answer them with the
            # portal address even after authentication.
            $portalUpstreamMaskExpr = [regex]::Match($configContent, '\$portalUpstreamMask = if \(\$splitDnsActive\) \{[\s\S]*?\n    \}').Value
            $portalUpstreamMaskExpr | Should -Not -Match 'Get-OpenPathCaptivePortalProbeDomains'
            $networkContent | Should -Match 'function Get-OpenPathSplitDnsPortalUpstreams'
            $commonModuleContent | Should -Match "'Get-OpenPathSplitDnsPortalUpstreams',"
            $dnsModuleContent | Should -Match "'Test-OpenPathSplitDnsTopologyDrift',"
        }

        It "Keeps the Firefox portal-detection hosts on the configured upstreams, not the split-DNS network resolver" {
            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $catalogPath = Join-Path $PSScriptRoot ".." "lib" "internal" "Common.Domains.Catalog.ps1"
            $configContent = Get-Content $configPath -Raw
            $catalogContent = Get-Content $catalogPath -Raw

            # Both the legacy Firefox host and the Firefox 159 host are probe
            # domains, so they must never be added to the tertiary (network
            # resolver) affinity mask.
            $catalogContent | Should -Match "'detectportal\.firefox\.com'"
            $catalogContent | Should -Match "'firefox-portal-detection\.com'"
            $portalUpstreamMaskExpr = [regex]::Match($configContent, '\$portalUpstreamMask = if \(\$splitDnsActive\) \{[\s\S]*?\n    \}').Value
            $portalUpstreamMaskExpr | Should -Not -Match 'Get-OpenPathCaptivePortalProbeDomains'
            $portalUpstreamMaskExpr | Should -Match 'Get-AcrylicAffinityMaskEntries -Domains \$normalizedPortalDomains'
        }

        It "Keeps declared portal domains off the configured upstreams when split DNS is active" {
            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $configContent = Get-Content $configPath -Raw

            # Acrylic forwards to EVERY server whose mask matches and the first
            # response wins, so a portal host left positively on the primary races
            # a fast public NXDOMAIN against the network resolver's real answer.
            # The configured-upstream mask must therefore strip the portal positives.
            Assert-ContentContainsAll -Content $configContent -Needles @(
                '$portalPositiveEntries = @(Get-AcrylicExactAffinityMaskEntries -Domains $normalizedPortalDomains)',
                '@($affinityMaskEntries | Where-Object { $portalPositiveEntries -notcontains $_ })'
            )
        }

        It "Exposes Test-OpenPathSplitDnsActive as the split-DNS gate" {
            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $dnsModulePath = Join-Path $PSScriptRoot ".." "lib" "DNS.psm1"
            $configContent = Get-Content $configPath -Raw
            $dnsModuleContent = Get-Content $dnsModulePath -Raw

            $configContent | Should -Match 'function Test-OpenPathSplitDnsActive'
            $dnsModuleContent | Should -Match "'Test-OpenPathSplitDnsActive',"
        }

        It "Reads the split-DNS upstream drift markers without crossing line endings" {
            $configPath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Config.ps1"
            $configContent = Get-Content $configPath -Raw

            # \s would swallow the LF that Set-AcrylicGlobalSetting writes after an
            # empty value, making an empty QuaternaryServerAddress read as the next
            # line and falsely report drift on every watchdog cycle.
            Assert-ContentContainsAll -Content $configContent -Needles @(
                '[regex]::Match($content, "(?m)^[ \t]*$key[ \t]*=[ \t]*([^\r\n]*?)[ \t]*$")'
            )
            $configContent | Should -Not -Match '\$key\\s\*=\\s\*\(\\S\+\)'
        }
    }

    Context "Protected mode restore" {
        It "Reasserts local DNS after browser policy work during whitelist apply" {
            $scriptPath = Join-Path $PSScriptRoot ".." "lib" "internal" "Update.Script.Apply.ps1"
            $reconcilerPath = Join-Path $PSScriptRoot ".." "lib" "internal" "EndpointStateReconciler.ps1"
            $content = Get-Content $scriptPath -Raw

            . $reconcilerPath
            $plan = New-OpenPathEndpointStateRepairPlan `
                -PolicyState ([PSCustomObject]@{ ProtectedModeEligible = $true }) `
                -Mode 'ApplyWhitelist' `
                -EnableBrowserPolicies:$true

            $plan.Actions | Should -Be @(
                'RestoreProtectedMode',
                'SetAllBrowserPolicy',
                'RestoreProtectedModeNoRestart'
            )
            $content | Should -Match '(?s)Handle-OpenPathWhitelistApply.*?-BlockedPaths \$Whitelist\.BlockedPaths.*?Get-OpenPathRuntimeHealth'
        }

        It "Keeps learned runtime dependencies when the classroom is disabled" {
            # Learned dependencies carry their own TTL and are re-filtered against
            # the current whitelist when Acrylic hosts are generated, so wiping them
            # on fail-open only forces every class to relearn first visits (Linux
            # parity: the Linux agent never clears the overlay on disable).
            $reconcilerPath = Join-Path $PSScriptRoot ".." "lib" "internal" "EndpointStateReconciler.ps1"
            . $reconcilerPath

            foreach ($mode in @('FailOpen', 'FailOpenMarkerOnly')) {
                $plan = New-OpenPathEndpointStateRepairPlan `
                    -PolicyState ([PSCustomObject]@{ ProtectedModeEligible = $false; IsDisabled = $true }) `
                    -Mode $mode
                $plan.Actions | Should -Not -Contain 'ClearRuntimeDependencyOverlay'
            }
        }
    }
}
