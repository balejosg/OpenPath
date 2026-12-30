Describe "Common Module - Mocked Tests" {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot ".." "lib"
        Import-Module "$modulePath\Common.psm1" -Force
        InModuleScope Common {
            if (-not (Get-Command -Name 'Update-AcrylicHost' -ErrorAction SilentlyContinue)) {
                function script:Update-AcrylicHost {
                    return $true
                }
            }
            if (-not (Get-Command -Name 'Update-OpenPathDnsPolicy' -ErrorAction SilentlyContinue)) {
                function script:Update-OpenPathDnsPolicy {
                    return $true
                }
            }
            if (-not (Get-Command -Name 'Restart-OpenPathDnsEngine' -ErrorAction SilentlyContinue)) {
                function script:Restart-OpenPathDnsEngine {
                    return $true
                }
            }
            if (-not (Get-Command -Name 'Get-OpenPathDnsEngineState' -ErrorAction SilentlyContinue)) {
                function script:Get-OpenPathDnsEngineState {
                    return [PSCustomObject]@{ ActiveEngine = 'acrylic'; Phase = 'stable' }
                }
            }
            if (-not (Get-Command -Name 'Get-OpenPathDnsEngineService' -ErrorAction SilentlyContinue)) {
                function script:Get-OpenPathDnsEngineService {
                    return $null
                }
            }
            if (-not (Get-Command -Name 'Get-AcrylicPath' -ErrorAction SilentlyContinue)) {
                function script:Get-AcrylicPath {
                    return $null
                }
            }
            if (-not (Get-Command -Name 'Set-OpenPathFirewall' -ErrorAction SilentlyContinue)) {
                function script:Set-OpenPathFirewall {
                    param([string]$UpstreamDNS, [string]$AcrylicPath)
                    return $true
                }
            }
            if (-not (Get-Command -Name 'Set-LocalDNS' -ErrorAction SilentlyContinue)) {
                function script:Set-LocalDNS {
                }
            }
            if (-not (Get-Command -Name 'Enable-OpenPathFirewall' -ErrorAction SilentlyContinue)) {
                function script:Enable-OpenPathFirewall {
                    return $true
                }
            }
            if (-not (Get-Command -Name 'Get-DnsClientServerAddress' -ErrorAction SilentlyContinue)) {
                function script:Get-DnsClientServerAddress {
                    param(
                        [int]$InterfaceIndex,
                        [string]$AddressFamily,
                        [object]$ErrorAction
                    )
                }
            }
            if (-not (Get-Command -Name 'Get-NetRoute' -ErrorAction SilentlyContinue)) {
                function script:Get-NetRoute {
                    param(
                        [string]$DestinationPrefix,
                        [int]$InterfaceIndex,
                        [object]$ErrorAction
                    )
                }
            }
            if (-not (Get-Command -Name 'Get-NetAdapter' -ErrorAction SilentlyContinue)) {
                function script:Get-NetAdapter {
                    param(
                        [int]$InterfaceIndex,
                        [object]$ErrorAction
                    )
                }
            }
            if (-not (Get-Command -Name 'Resolve-DnsName' -ErrorAction SilentlyContinue)) {
                function script:Resolve-DnsName {
                    param(
                        [string]$Name,
                        [string]$Server,
                        [switch]$DnsOnly,
                        [object]$ErrorAction
                    )
                }
            }
        }
    }

    Context "Rejected machine token answer" {
        BeforeAll {
            # Answers one request on 127.0.0.1 with the given raw HTTP response and returns the caught error.
            function Get-TestHttpAnswerError {
                param([string]$Status, [string[]]$Headers = @(), [string]$Body = '')

                $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
                $listener.Start()
                $server = $null
                try {
                    $lines = @("HTTP/1.1 $Status", "Content-Length: $($Body.Length)", 'Connection: close') + $Headers
                    $answer = ($lines -join "`r`n") + "`r`n`r`n" + $Body
                    $server = [powershell]::Create().AddScript({
                            param($Listener, $Answer)
                            $client = $Listener.AcceptTcpClient()
                            $stream = $client.GetStream()
                            $buffer = New-Object byte[] 8192
                            $null = $stream.Read($buffer, 0, $buffer.Length)
                            $bytes = [System.Text.Encoding]::ASCII.GetBytes($Answer)
                            $stream.Write($bytes, 0, $bytes.Length)
                            $client.Close()
                        }).AddArgument($listener).AddArgument($answer)
                    $null = $server.BeginInvoke()
                    $url = "http://127.0.0.1:$($listener.LocalEndpoint.Port)/w/tok/whitelist.txt"
                    InModuleScope Common -Parameters @{ Url = $url } {
                        param($Url)
                        try { Invoke-OpenPathHttpGetText -RequestUrl $Url -TimeoutSec 10 | Out-Null }
                        catch { return $_.Exception }
                    }
                }
                finally {
                    $listener.Stop()
                    if ($server) { $server.Dispose() }
                }
            }

            $script:rejectionHeader = 'X-OpenPath-Token-Status: rejected'
            $script:rejectionBody = '{"success":false,"code":"MACHINE_TOKEN_REJECTED","error":"Invalid machine token"}'
        }

        It "Marks a 403 that carries both the rejection header and code" {
            $caught = Get-TestHttpAnswerError -Status '403 Forbidden' -Headers @($script:rejectionHeader) -Body $script:rejectionBody

            $caught.Message | Should -BeExactly 'HTTP 403'
            $caught.Data['OpenPathTokenRejected'] | Should -BeTrue
        }

        It "Treats <Name> as an ordinary download failure" -TestCases @(
            @{ Name = 'a 403 without the header'; Status = '403 Forbidden'; Header = ''; Body = '{"code":"MACHINE_TOKEN_REJECTED"}' }
            @{ Name = 'a 403 with another header value'; Status = '403 Forbidden'; Header = 'X-OpenPath-Token-Status: valid'; Body = '{"code":"MACHINE_TOKEN_REJECTED"}' }
            @{ Name = 'a 403 with another code'; Status = '403 Forbidden'; Header = 'X-OpenPath-Token-Status: rejected'; Body = '{"code":"FORBIDDEN"}' }
            @{ Name = 'a 403 with an HTML body'; Status = '403 Forbidden'; Header = 'X-OpenPath-Token-Status: rejected'; Body = '<html>portal</html>' }
            @{ Name = 'a 503 with header and code'; Status = '503 Service Unavailable'; Header = 'X-OpenPath-Token-Status: rejected'; Body = '{"code":"MACHINE_TOKEN_REJECTED"}' }
        ) {
            param($Name, $Status, $Header, $Body)

            $headers = @()
            if ($Header) { $headers = @($Header) }
            $caught = Get-TestHttpAnswerError -Status $Status -Headers $headers -Body $Body

            $caught.Message | Should -BeExactly "HTTP $($Status.Substring(0, 3))"
            $caught.Data['OpenPathTokenRejected'] | Should -BeNullOrEmpty
        }

        It "Does not write the machine token to the log" {
            Mock Invoke-OpenPathHttpGetText { throw 'HTTP 403' } -ModuleName Common
            Mock Write-OpenPathLog { } -ModuleName Common

            { Get-OpenPathFromUrl -Url 'http://test.example.com/w/secret-token-0123456789/whitelist.txt' } | Should -Throw

            Should -Invoke Write-OpenPathLog -ModuleName Common -Times 1 -ParameterFilter { $Message -like 'Downloading whitelist from *[[]redacted]*' }
            Should -Invoke Write-OpenPathLog -ModuleName Common -Times 0 -ParameterFilter { $Message -match 'secret-token' }
        }
    }

    Context "Get-OpenPathFromUrl parsing" {
        It "Parses whitelist sections correctly" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "domain1.com`ndomain2.com`ndomain3.com`n## BLOCKED-SUBDOMAINS`nbad.domain.com`n## BLOCKED-PATHS`n/blocked/path"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.Whitelist.Count | Should -BeGreaterOrEqual 3
            $result.Whitelist[0] | Should -Be "domain1.com"
            $result.Whitelist | Should -Contain "domain2.com"
            $result.Whitelist | Should -Contain "domain3.com"
            $result.BlockedSubdomains | Should -HaveCount 1
            $result.BlockedSubdomains[0] | Should -Be "bad.domain.com"
            $result.BlockedPaths | Should -HaveCount 1
        }

        It "Detects #DESACTIVADO marker" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 200; Content = "#DESACTIVADO`ndomain1.com`ndomain2.com`ndomain3.com"; ETag = $null }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.IsDisabled | Should -BeTrue
        }

        It "Parses sections and mid-document spaced sentinel like the file parser" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "domain1.com`n# Desactivado`n## blocked-subdomains`nbad.domain1.com`n## BLOCKED-PATHS`ndomain1.com/bad`n## ALLOWED-PATHS`ndomain1.com/ok"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.IsDisabled | Should -BeTrue
            $result.Whitelist | Should -Contain 'domain1.com'
            $result.BlockedSubdomains | Should -Contain 'bad.domain1.com'
            $result.BlockedPaths | Should -Contain 'domain1.com/bad'
            $result.AllowedPaths | Should -Contain 'domain1.com/ok'
        }

        It "Accepts disabled whitelist even without minimum domains" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 200; Content = "#DESACTIVADO"; ETag = $null }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.IsDisabled | Should -BeTrue
            $result.Whitelist | Should -HaveCount 0
        }

        It "Skips comment lines and empty lines" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "# comment`n`ndomain1.com`ndomain2.com`ndomain3.com`n# another comment"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.Whitelist.Count | Should -BeGreaterOrEqual 3
            $result.Whitelist | Should -Contain "domain1.com"
            $result.Whitelist | Should -Contain "domain2.com"
            $result.Whitelist | Should -Contain "domain3.com"
        }

        It "Accepts structured whitelist with a single valid domain" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "## WHITELIST`nsingle-domain.example"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.IsDisabled | Should -BeFalse
            $result.Whitelist.Count | Should -BeGreaterOrEqual 1
            $result.Whitelist | Should -Contain "single-domain.example"
        }

        It "Records as implicit only the protected domains the downloaded rules did not name" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "## WHITELIST`ndomain1.com`ngithub.com"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.Whitelist | Should -Contain "sourceforge.net"
            $result.ImplicitDomains | Should -Contain "sourceforge.net"
            $result.ImplicitDomains | Should -Not -Contain "github.com"
            $result.ImplicitDomains | Should -Not -Contain "domain1.com"
        }

        It "Preserves the localhost policy rule when protected domains are injected" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "## WHITELIST`nlocalhost"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.IsDisabled | Should -BeFalse
            $result.Whitelist | Should -Contain "localhost"
            $result.Whitelist | Should -Contain "github.com"
        }

        It "Preserves the file:// policy rule when protected domains are injected" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content    = "## WHITELIST`nfile://"
                    ETag       = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.IsDisabled | Should -BeFalse
            $result.Whitelist | Should -Contain "file://"
            $result.Whitelist | Should -Contain "github.com"
        }

        It "Falls back to protected domains when whitelist has insufficient valid domains" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 200; Content = "not-a-domain"; ETag = $null }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.Whitelist.Count | Should -BeGreaterOrEqual 1
            $result.Whitelist | Should -Contain "github.com"
            $result.Whitelist | Should -Not -Contain "not-a-domain"
        }

        It "Handles empty response content by retaining protected domains" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 200; Content = ""; ETag = $null }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.Whitelist.Count | Should -BeGreaterOrEqual 1
            $result.Whitelist | Should -Contain "github.com"
        }

        It "Returns a detectable NotModified property when the whitelist ETag matches" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 304; Content = ""; ETag = '"etag-123"' }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"
            $result.PSObject.Properties['NotModified'] | Should -Not -BeNullOrEmpty
            $result.NotModified | Should -BeTrue
            $result.Whitelist | Should -HaveCount 0
        }

        It "Protects always-allowed hosts from blocked sections and injects control-plane hosts into the effective whitelist" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://control.example'
                    whitelistUrl = 'https://downloads.example/w/token/whitelist.txt'
                }
            } -ModuleName Common

            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{
                    StatusCode = 200
                    Content = @"
safe.example
## BLOCKED-SUBDOMAINS
control.example
aus5.mozilla.org
## BLOCKED-PATHS
downloads.example/blocked
download.mozilla.org/firefox/releases
"@
                    ETag = $null
                }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url "http://test.example.com/whitelist.txt"

            $result.Whitelist | Should -Contain 'safe.example'
            $result.Whitelist | Should -Contain 'control.example'
            $result.Whitelist | Should -Contain 'downloads.example'
            $result.BlockedSubdomains | Should -Not -Contain 'control.example'
            $result.BlockedSubdomains | Should -Not -Contain 'aus5.mozilla.org'
            $result.BlockedPaths | Should -Not -Contain 'downloads.example/blocked'
            $result.BlockedPaths | Should -Not -Contain 'download.mozilla.org/firefox/releases'
        }
    }

    Context "Whitelist ETag cache format" {
        BeforeEach {
            $script:savedCommonRoot = InModuleScope Common { $script:OpenPathRoot }
            $script:etagRoot = Join-Path $TestDrive ('etag-root-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $script:etagRoot 'data') -Force | Out-Null
            InModuleScope Common -Parameters @{ Root = $script:etagRoot } {
                param($Root)
                $script:OpenPathRoot = $Root
            }
            $script:etagFile = Join-Path (Join-Path $script:etagRoot 'data') 'whitelist.etag'
            Mock Write-OpenPathLog { } -ModuleName Common
        }

        AfterEach {
            InModuleScope Common -Parameters @{ Root = $script:savedCommonRoot } {
                param($Root)
                $script:OpenPathRoot = $Root
            }
        }

        It "Ignores an unversioned cached ETag and stores the new one with the format version" {
            Set-Content -Path $script:etagFile -Value '"legacy-etag"' -Encoding ASCII
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 200; Content = 'example.invalid'; ETag = '"fresh-etag"' }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url 'http://test.example.invalid/whitelist.txt'

            $result.Whitelist | Should -Contain 'example.invalid'
            Should -Invoke Invoke-OpenPathHttpGetText -ModuleName Common -Times 1 -Exactly -ParameterFilter { [string]::IsNullOrEmpty($IfNoneMatch) }
            (Get-Content -LiteralPath $script:etagFile -Raw).Trim() | Should -Be 'v2 "fresh-etag"'
        }

        It "Sends only the server ETag of a versioned cache entry and handles a 304" {
            Set-Content -Path $script:etagFile -Value 'v2 "server-etag"' -Encoding ASCII
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 304; Content = ''; ETag = '"server-etag"' }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url 'http://test.example.invalid/whitelist.txt'

            $result.NotModified | Should -BeTrue
            Should -Invoke Invoke-OpenPathHttpGetText -ModuleName Common -Times 1 -Exactly -ParameterFilter { $IfNoneMatch -eq '"server-etag"' }
        }

        It "Stores the ETag with the format version when the list is disabled" {
            Mock Invoke-OpenPathHttpGetText {
                [PSCustomObject]@{ StatusCode = 200; Content = "#DESACTIVADO`nexample.invalid"; ETag = '"disabled-etag"' }
            } -ModuleName Common

            $result = Get-OpenPathFromUrl -Url 'http://test.example.invalid/whitelist.txt'

            $result.IsDisabled | Should -BeTrue
            (Get-Content -LiteralPath $script:etagFile -Raw).Trim() | Should -Be 'v2 "disabled-etag"'
        }
    }

    Context "Get-PrimaryDNS with mocked network" {
        It "Returns DNS from adapter when available" {
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ ServerAddresses = @("192.168.1.1") })
            } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '192.168.1.1' }

            $dns = Get-PrimaryDNS
            $dns | Should -Be "192.168.1.1"
        }

        It "Falls back to gateway when no DNS adapter found" {
            Mock Get-DnsClientServerAddress { @() } -ModuleName Common
            Mock Get-NetRoute {
                @([PSCustomObject]@{ NextHop = "10.0.0.1" })
            } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '10.0.0.1' }

            $dns = Get-PrimaryDNS
            $dns | Should -Be "10.0.0.1"
        }

        It "Falls back to a public resolver when adapter DNS cannot answer direct queries" {
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ ServerAddresses = @("168.63.129.16") })
            } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common -ParameterFilter { $Server -eq '168.63.129.16' }
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '8.8.8.8' }

            $dns = Get-PrimaryDNS
            $dns | Should -Be "8.8.8.8"
        }

        It "De-prioritizes platform-managed resolvers when a public fallback also works" {
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ ServerAddresses = @("168.63.129.16") })
            } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '168.63.129.16' }
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '8.8.8.8' }

            $dns = Get-PrimaryDNS
            $dns | Should -Be "8.8.8.8"
        }

        It "Still uses a platform-managed resolver when fallbacks are unreachable" {
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ ServerAddresses = @("168.63.129.16") })
            } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '168.63.129.16' }
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common -ParameterFilter { $Server -eq '8.8.8.8' }
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common -ParameterFilter { $Server -eq '1.1.1.1' }
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common -ParameterFilter { $Server -eq '9.9.9.9' }
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common -ParameterFilter { $Server -eq '8.8.4.4' }

            $dns = Get-PrimaryDNS
            $dns | Should -Be "168.63.129.16"
        }

        It "Falls back to 8.8.8.8 as ultimate default" {
            Mock Get-DnsClientServerAddress { @() } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common

            $dns = Get-PrimaryDNS
            $dns | Should -Be "8.8.8.8"
        }
    }

    Context "Get-OpenPathCaptivePortalUpstreamDns with mocked network" {
        BeforeEach {
            Mock Get-OpenPathCaptivePortalDhcpNameServerCandidates { @() } -ModuleName Common
            Mock Get-OpenPathCaptivePortalOriginalDnsCandidates { @() } -ModuleName Common
            Mock Get-OpenPathCaptivePortalDhcpServerCandidates { @() } -ModuleName Common
            Mock Get-OpenPathCaptivePortalConfiguredUpstreamCandidates { @() } -ModuleName Common
            # A probe that no test mocks must fail at once, never query the network.
            Mock Resolve-DnsName { throw 'unmocked DNS probe' } -ModuleName Common
        }

        It "Prefers the DHCP-offered DNS (registry DhcpNameServer) that resolves the declared portal domain" {
            # DhcpNameServer survives OpenPath's static 127.0.0.1 override; the adapter DNS is therefore 127.0.0.1.
            Mock Get-OpenPathCaptivePortalDhcpNameServerCandidates { @('172.23.136.5', '172.23.144.5') } -ModuleName Common
            Mock Get-NetAdapter { @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 }) } -ModuleName Common
            Mock Get-DnsClientServerAddress { @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1') }) } -ModuleName Common
            # Only the primary network resolver knows the internal portal host.
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '172.23.140.138' }) } -ModuleName Common -ParameterFilter { $Server -eq '172.23.136.5' -and $Name -eq 'nce.wedu.comunidad.madrid' }
            Mock Resolve-DnsName { throw 'portal not known by this resolver' } -ModuleName Common -ParameterFilter { $Server -eq '172.23.144.5' -and $Name -eq 'nce.wedu.comunidad.madrid' }

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.wedu.comunidad.madrid')

            $dns.Address | Should -Be '172.23.136.5'
            $dns.Source | Should -Be 'dhcp-nameserver'
            $dns.Verified | Should -BeTrue
            $dns.UsableForLimited | Should -BeTrue
        }

        It "Prefers the DHCP resolver that also answers the browser portal-detection probe" {
            # WEDU 2026-11-18: both resolvers know the portal host, but the first SERVFAILs
            # every public name, so Firefox's firefox-portal-detection.com probe never resolved.
            Mock Get-OpenPathCaptivePortalDhcpNameServerCandidates { @('172.23.140.92', '172.23.148.92') } -ModuleName Common
            Mock Get-NetAdapter { @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 }) } -ModuleName Common
            Mock Get-DnsClientServerAddress { @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1') }) } -ModuleName Common
            Mock Resolve-DnsName { throw 'Error de servidor DNS' } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '172.23.140.138' }) } -ModuleName Common -ParameterFilter { $Name -eq 'nce.wedu.comunidad.madrid' }
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '151.101.1.91' }) } -ModuleName Common -ParameterFilter { $Server -eq '172.23.148.92' -and $Name -eq 'firefox-portal-detection.com' }

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.wedu.comunidad.madrid')

            $dns.Address | Should -Be '172.23.148.92'
            $dns.Source | Should -Be 'dhcp-nameserver'
            $dns.UsableForLimited | Should -BeTrue
        }

        It "Keeps the first portal-capable DHCP resolver when none answers the detection probes" {
            Mock Get-OpenPathCaptivePortalDhcpNameServerCandidates { @('172.23.140.92', '172.23.148.92') } -ModuleName Common
            Mock Get-NetAdapter { @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 }) } -ModuleName Common
            Mock Get-DnsClientServerAddress { @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1') }) } -ModuleName Common
            Mock Resolve-DnsName { throw 'Error de servidor DNS' } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '172.23.140.138' }) } -ModuleName Common -ParameterFilter { $Name -eq 'nce.wedu.comunidad.madrid' }

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.wedu.comunidad.madrid')

            $dns.Address | Should -Be '172.23.140.92'
            $dns.Source | Should -Be 'dhcp-nameserver'
        }

        It "Prefers visible non-local adapter DNS after captive portal reset without public probes" {
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 })
            } -ModuleName Common
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('192.168.50.1') })
            } -ModuleName Common
            Mock Resolve-DnsName { throw 'public probe should not be required' } -ModuleName Common

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset

            $dns.Address | Should -Be '192.168.50.1'
            $dns.Source | Should -Be 'active-adapter-dns'
            $dns.UsableForLimited | Should -BeTrue
            $dns.PreReset | Should -BeFalse
        }

        It "Prefers the resolver that can resolve the configured captive portal domain" {
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 })
            } -ModuleName Common
            Mock Get-DnsClientServerAddress {
                @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('10.74.175.78') })
            } -ModuleName Common
            Mock Get-NetRoute {
                @([PSCustomObject]@{ InterfaceIndex = 7; NextHop = '10.112.248.1' })
            } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '142.250.184.14' }) } -ModuleName Common -ParameterFilter { $Server -eq '10.74.175.78' -and $Name -eq 'google.com' }
            Mock Resolve-DnsName { throw 'portal not known by static DNS' } -ModuleName Common -ParameterFilter { $Server -eq '10.74.175.78' -and $Name -eq 'nce.wedu.comunidad.madrid' }
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '10.112.248.1' }) } -ModuleName Common -ParameterFilter { $Server -eq '10.112.248.1' -and $Name -eq 'nce.wedu.comunidad.madrid' }

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.wedu.comunidad.madrid')

            $dns.Address | Should -Be '10.112.248.1'
            $dns.Source | Should -Be 'gateway'
            $dns.Verified | Should -BeTrue
            $dns.UsableForLimited | Should -BeTrue
        }

        It "Falls back to gateway as unverified but usable for limited mode when no adapter DNS is visible" {
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 })
            } -ModuleName Common
            Mock Get-DnsClientServerAddress { @() } -ModuleName Common
            Mock Get-NetRoute {
                @([PSCustomObject]@{ InterfaceIndex = 7; NextHop = '10.0.0.1' })
            } -ModuleName Common
            Mock Resolve-DnsName { throw 'gateway dns blocked by captive portal' } -ModuleName Common -ParameterFilter { $Server -eq '10.0.0.1' }

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset

            $dns.Address | Should -Be '10.0.0.1'
            $dns.Source | Should -Be 'gateway'
            $dns.Verified | Should -BeFalse
            $dns.UsableForLimited | Should -BeTrue
        }

        It "Marks public fallback as diagnostic and not usable for limited mode" {
            Mock Get-NetAdapter { @() } -ModuleName Common
            Mock Get-DnsClientServerAddress { @() } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common
            Mock Resolve-DnsName { throw 'unreachable' } -ModuleName Common

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset

            $dns.Address | Should -Be '8.8.8.8'
            $dns.Source | Should -Be 'fallback'
            $dns.UsableForLimited | Should -BeFalse
        }

        It "Prefers a configured upstream that verifies the declared portal domain" {
            Mock Get-OpenPathCaptivePortalConfiguredUpstreamCandidates { @('8.8.8.8', '8.8.4.4') } -ModuleName Common
            Mock Get-NetAdapter { @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 }) } -ModuleName Common
            Mock Get-DnsClientServerAddress { @() } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common
            Mock Resolve-DnsName { throw 'blocked' } -ModuleName Common
            Mock Resolve-DnsName { @([PSCustomObject]@{ IPAddress = '127.0.0.1' }) } -ModuleName Common -ParameterFilter { $Server -eq '8.8.4.4' -and $Name -eq 'nce.127.0.0.1.sslip.io' }

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.127.0.0.1.sslip.io')

            $dns.Address | Should -Be '8.8.4.4'
            $dns.Source | Should -Be 'configured-upstream'
            $dns.Verified | Should -BeTrue
            $dns.UsableForLimited | Should -BeTrue
        }

        It "Falls back to the configured upstream as unverified but usable when probes are blocked by the anti-bypass firewall" {
            # OpenPath's own firewall drops resolver probes from powershell.exe to public
            # resolvers, while AcrylicService.exe holds an explicit allow to the configured
            # upstream -- a failed probe of that address is a false negative and must not
            # leave limited mode unreachable (the captive portal would stay blocked).
            Mock Get-OpenPathCaptivePortalConfiguredUpstreamCandidates { @('8.8.8.8', '8.8.4.4') } -ModuleName Common
            Mock Get-NetAdapter { @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 }) } -ModuleName Common
            Mock Get-DnsClientServerAddress { @([PSCustomObject]@{ InterfaceIndex = 7; ServerAddresses = @('1.1.1.1') }) } -ModuleName Common
            Mock Get-NetRoute { @([PSCustomObject]@{ InterfaceIndex = 7; NextHop = '192.168.1.1' }) } -ModuleName Common
            Mock Resolve-DnsName { throw 'probe blocked or rebind-protected' } -ModuleName Common

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.127.0.0.1.sslip.io')

            $dns.Address | Should -Be '8.8.8.8'
            $dns.Source | Should -Be 'configured-upstream'
            $dns.Verified | Should -BeFalse
            $dns.UsableForLimited | Should -BeTrue
        }

        It "Keeps the unusable gateway diagnostic when no configured upstream exists" {
            Mock Get-NetAdapter { @([PSCustomObject]@{ Status = 'Up'; ifIndex = 7 }) } -ModuleName Common
            Mock Get-DnsClientServerAddress { @() } -ModuleName Common
            Mock Get-NetRoute { @([PSCustomObject]@{ InterfaceIndex = 7; NextHop = '192.168.1.1' }) } -ModuleName Common
            Mock Resolve-DnsName { throw 'rebind-protected gateway' } -ModuleName Common

            $dns = Get-OpenPathCaptivePortalUpstreamDns -AfterAdapterReset -ProbeDomains @('nce.127.0.0.1.sslip.io')

            $dns.Address | Should -Be '192.168.1.1'
            $dns.Source | Should -Be 'gateway'
            $dns.UsableForLimited | Should -BeFalse
        }
    }

    Context "Get-OpenPathCaptivePortalDhcpNameServerCandidates default-route ordering" {
        It "Returns default-route interface resolvers first when Get-NetRoute and Get-NetAdapter succeed" {
            # Two registry interfaces: WiFi (portal network, default route) and
            # Ethernet (uplink, no default route).  Without ordering the Ethernet
            # resolver would appear first in registry-enumeration order; the fix
            # must put the WiFi resolver (10.77.0.53) at index 0.
            #
            # The function is internal (unexported); call it via InModuleScope.
            # Registry access (Get-ChildItem / Get-ItemProperty) is mocked so
            # HKLM: does not need to exist on Linux.
            $wifiGuid  = '{11111111-1111-1111-1111-111111111111}'
            $etherGuid = '{22222222-2222-2222-2222-222222222222}'
            $root      = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'

            $wifiKey = [PSCustomObject]@{
                PSChildName = $wifiGuid
                PSPath      = "$root\$wifiGuid"
            }
            $etherKey = [PSCustomObject]@{
                PSChildName = $etherGuid
                PSPath      = "$root\$etherGuid"
            }

            # Ethernet interface appears FIRST in registry order -- the bug scenario.
            Mock Test-Path { $true } -ModuleName Common -ParameterFilter {
                $Path -like '*Tcpip*Interfaces*'
            }
            Mock Get-ChildItem {
                @($etherKey, $wifiKey)
            } -ModuleName Common -ParameterFilter {
                $Path -like '*Tcpip*Interfaces*'
            }
            Mock Get-ItemProperty {
                param($Path)
                if ($Path -like "*$wifiGuid*")      { [PSCustomObject]@{ DhcpNameServer = '10.77.0.53' } }
                elseif ($Path -like "*$etherGuid*") { [PSCustomObject]@{ DhcpNameServer = '8.8.8.8 8.8.4.4' } }
                else                                { [PSCustomObject]@{} }
            } -ModuleName Common

            # WiFi interface owns the default route (InterfaceIndex 5, metric 10).
            Mock Get-NetRoute {
                @([PSCustomObject]@{
                    DestinationPrefix = '0.0.0.0/0'
                    InterfaceIndex    = 5
                    NextHop           = '10.77.0.1'
                    RouteMetric       = 10
                })
            } -ModuleName Common

            # Map any InterfaceIndex lookup -> WiFi GUID (only one default route in
            # this scenario, so the adapter call will only ever receive index 5).
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ InterfaceGuid = '{11111111-1111-1111-1111-111111111111}' })
            } -ModuleName Common

            $result = InModuleScope Common { Get-OpenPathCaptivePortalDhcpNameServerCandidates }

            # WiFi portal resolver must be first; Ethernet fallbacks follow.
            $result[0] | Should -Be '10.77.0.53'
            $result    | Should -Contain '8.8.8.8'
            $result    | Should -Contain '8.8.4.4'
        }

        It "Falls back to registry order when Get-NetRoute returns no default routes" {
            $guid = '{AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA}'
            $root = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces'
            $key  = [PSCustomObject]@{
                PSChildName = $guid
                PSPath      = "$root\$guid"
            }

            Mock Test-Path { $true } -ModuleName Common -ParameterFilter {
                $Path -like '*Tcpip*Interfaces*'
            }
            Mock Get-ChildItem { @($key) } -ModuleName Common -ParameterFilter {
                $Path -like '*Tcpip*Interfaces*'
            }
            Mock Get-ItemProperty {
                [PSCustomObject]@{ DhcpNameServer = '192.168.1.53 192.168.1.54' }
            } -ModuleName Common
            Mock Get-NetRoute { @() } -ModuleName Common

            $result = InModuleScope Common { Get-OpenPathCaptivePortalDhcpNameServerCandidates }

            $result | Should -Contain '192.168.1.53'
            $result | Should -Contain '192.168.1.54'
        }

        It "References Get-NetRoute with '0.0.0.0/0' and maps to adapter InterfaceGuid for default-route ordering" {
            # Content pin: verify the implementation uses the required API surface.
            $networkContent = Get-Content (Join-Path $PSScriptRoot '..' 'lib' 'internal' 'Common.Network.ps1') -Raw
            $networkContent | Should -Match "Get-NetRoute\s+-DestinationPrefix\s+'0\.0\.0\.0/0'"
            $networkContent | Should -Match 'Get-NetAdapter\s+-InterfaceIndex'
            $networkContent | Should -Match 'InterfaceGuid'
            $networkContent | Should -Match 'RouteMetric'
            $networkContent | Should -Match 'defaultRouteGuids'
        }
    }

    Context "Send-OpenPathHealthReport" {
        BeforeEach {
            Mock Get-OpenPathHealthReportFailStreakPath {
                Join-Path $TestDrive 'streak-context-default.txt'
            } -ModuleName Common
        }

        It "Posts health reports to the tRPC endpoint with expected payload fields" {
            $script:capturedUri = $null
            $script:capturedHeaders = $null
            $script:capturedBody = $null

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    whitelistUrl = 'https://api.example.com/w/token123/whitelist.txt'
                    version = '4.1.0'
                }
            } -ModuleName Common

            Mock Invoke-RestMethod {
                param(
                    [string]$Uri,
                    [string]$Method,
                    [hashtable]$Headers,
                    [string]$Body
                )

                $script:capturedUri = $Uri
                $script:capturedHeaders = $Headers
                $script:capturedBody = $Body

                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            $previousComputerName = $env:COMPUTERNAME
            try {
                $env:COMPUTERNAME = 'OPENPATH-TEST'

                $result = Send-OpenPathHealthReport -Status 'DEGRADED' -DnsServiceRunning:$true -DnsResolving:$false -FailCount 2 -Actions 'watchdog_repair' -ReasonCodes @('appcontrol_effective_policy_absent', 'watchdog_task_missing', 'appcontrol_effective_policy_absent') -Version '4.1.0'
                $result | Should -BeTrue

                $script:capturedUri | Should -Be 'https://api.example.com/trpc/healthReports.submit'
                $script:capturedHeaders['Authorization'] | Should -Be 'Bearer token123'

                $payload = $script:capturedBody | ConvertFrom-Json
                # Phase 5.2 D3: tRPC mutations take the raw input; a `json`
                # envelope hid hostname/status from the schema and every
                # report returned 400.
                $payload.PSObject.Properties.Name | Should -Not -Contain 'json'
                $payload.status | Should -Be 'DEGRADED'
                $payload.hostname | Should -Be 'OPENPATH-TEST'
                $payload.dnsmasqRunning | Should -BeTrue
                $payload.dnsResolving | Should -BeFalse
                $payload.failCount | Should -Be 2
                $payload.actions | Should -Be 'watchdog_repair'
                $payload.version | Should -Be '4.1.0'
                @($payload.reasonCodes) | Should -Be @('appcontrol_effective_policy_absent', 'watchdog_task_missing')
            }
            finally {
                $env:COMPUTERNAME = $previousComputerName
            }
        }

        It "Carries the compiled native host reason code into the payload (Phase 8)" {
            $script:capturedBody = $null

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    whitelistUrl = 'https://api.example.com/w/token123/whitelist.txt'
                    version = '4.1.0'
                }
            } -ModuleName Common

            Mock Invoke-RestMethod {
                param(
                    [string]$Uri,
                    [string]$Method,
                    [hashtable]$Headers,
                    [string]$Body
                )

                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            $result = Send-OpenPathHealthReport -Status 'DEGRADED' -ReasonCodes @('native_host_smart_app_control_blocked') -Version '4.1.0'
            $result | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            @($payload.reasonCodes) | Should -Be @('native_host_smart_app_control_blocked')
        }

        It "Omits reasonCodes when no stable codes are supplied" {
            $script:capturedBody = $null

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    version = '4.1.0'
                }
            } -ModuleName Common
            Mock Invoke-RestMethod {
                param([string]$Uri, [string]$Method, [hashtable]$Headers, [string]$Body)
                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            Send-OpenPathHealthReport -Status 'HEALTHY' -ReasonCodes @() -Version '4.1.0' | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            $payload.PSObject.Properties.Name | Should -Not -Contain 'reasonCodes'
        }

        It "preserves the legacy positional Version argument when no reason codes are supplied" {
            $script:capturedBody = $null

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    version = 'config-version'
                }
            } -ModuleName Common
            Mock Invoke-RestMethod {
                param([string]$Uri, [string]$Method, [hashtable]$Headers, [string]$Body)
                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            Send-OpenPathHealthReport 'HEALTHY' $true $true 0 'legacy_action' '4.1.0' | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            $payload.actions | Should -Be 'legacy_action'
            $payload.version | Should -Be '4.1.0'
            $payload.PSObject.Properties.Name | Should -Not -Contain 'reasonCodes'
        }

        It "Filters invalid reasonCodes and keeps the first 32 unique stable codes" {
            $script:capturedBody = $null

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    version = '4.1.0'
                }
            } -ModuleName Common
            Mock Invoke-RestMethod {
                param([string]$Uri, [string]$Method, [hashtable]$Headers, [string]$Body)
                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            $codes = @('BadCode', 'watchdog_task_missing', 'watchdog_task_missing') +
                (1..32 | ForEach-Object { "stable_code_$_" })
            Send-OpenPathHealthReport -Status 'DEGRADED' -ReasonCodes $codes -Version '4.1.0' | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            @($payload.reasonCodes) | Should -HaveCount 32
            @($payload.reasonCodes)[0] | Should -Be 'watchdog_task_missing'
            @($payload.reasonCodes) | Should -Not -Contain 'BadCode'
        }

        It "Returns false when apiUrl is missing in config" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    version = '4.1.0'
                }
            } -ModuleName Common

            Mock Invoke-RestMethod {
                throw 'Invoke-RestMethod should not be called when apiUrl is missing'
            } -ModuleName Common

            $result = Send-OpenPathHealthReport -Status 'HEALTHY'
            $result | Should -BeFalse
        }

        It "Includes configPosture with the effective outboundEgressFloorEnabled value" {
            $script:capturedBody = $null
            $streakPath = Join-Path $TestDrive 'streak-posture.txt'

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    version = '4.1.0'
                    outboundEgressFloorEnabled = $true
                    failureMode = 'open'
                }
            } -ModuleName Common
            Mock Get-OpenPathHealthReportFailStreakPath { $streakPath } -ModuleName Common
            Mock Invoke-RestMethod {
                param([string]$Uri, [string]$Method, [hashtable]$Headers, [string]$Body)
                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            $result = Send-OpenPathHealthReport -Status 'HEALTHY' -Version '4.1.0'
            $result | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            $payload.configPosture.outboundEgressFloorEnabled | Should -Be 'true'
            $payload.configPosture.failureMode | Should -Be 'open'
            # Linux-only keys must be absent on Windows.
            $payload.configPosture.PSObject.Properties.Name | Should -Not -Contain 'sinkholeFastFail'
            # Zero streak must be omitted.
            $payload.PSObject.Properties.Name | Should -Not -Contain 'healthReportFailStreak'
        }

        It "Defaults outboundEgressFloorEnabled to false when config omits it" {
            $script:capturedBody = $null
            $streakPath = Join-Path $TestDrive 'streak-default.txt'

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    version = '4.1.0'
                }
            } -ModuleName Common
            Mock Get-OpenPathHealthReportFailStreakPath { $streakPath } -ModuleName Common
            Mock Invoke-RestMethod {
                param([string]$Uri, [string]$Method, [hashtable]$Headers, [string]$Body)
                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            Send-OpenPathHealthReport -Status 'HEALTHY' -Version '4.1.0' | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            $payload.configPosture.outboundEgressFloorEnabled | Should -Be 'false'
            $payload.configPosture.failureMode | Should -Be 'protected'
        }

        It "Counts a fail streak on delivery failure, reports it on next success, then resets" {
            $script:capturedBody = $null
            $streakPath = Join-Path $TestDrive 'streak-count.txt'

            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl = 'https://api.example.com'
                    version = '4.1.0'
                }
            } -ModuleName Common
            Mock Get-OpenPathHealthReportFailStreakPath { $streakPath } -ModuleName Common
            # Keep the WARN log write inside the mock sandbox on the failure path.
            Mock Write-OpenPathLog {} -ModuleName Common
            Mock Invoke-RestMethod { throw 'connection refused' } -ModuleName Common

            Send-OpenPathHealthReport -Status 'HEALTHY' -Version '4.1.0' | Should -BeFalse
            (Get-Content $streakPath -Raw).Trim() | Should -Be '1'
            Should -Invoke Write-OpenPathLog -ModuleName Common -Times 1 -ParameterFilter {
                $Message -match 'streak=1'
            }

            Mock Invoke-RestMethod {
                param([string]$Uri, [string]$Method, [hashtable]$Headers, [string]$Body)
                $script:capturedBody = $Body
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common

            Send-OpenPathHealthReport -Status 'HEALTHY' -Version '4.1.0' | Should -BeTrue

            $payload = $script:capturedBody | ConvertFrom-Json
            $payload.healthReportFailStreak | Should -Be 1
            (Get-Content $streakPath -Raw).Trim() | Should -Be '0'
        }

        It "Returns true on delivery success even when the streak-file reset write throws (local I/O never corrupts the delivery signal)" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl  = 'https://api.example.com'
                    version = '4.1.0'
                }
            } -ModuleName Common
            Mock Write-OpenPathLog {} -ModuleName Common
            Mock Invoke-RestMethod {
                return @{ result = @{ data = @{ json = @{ ok = $true } } } }
            } -ModuleName Common
            Mock Set-OpenPathHealthReportFailStreak {
                throw 'disk full'
            } -ModuleName Common

            $script:nonBlockingResult = $null
            { $script:nonBlockingResult = Send-OpenPathHealthReport -Status 'HEALTHY' -Version '4.1.0' } | Should -Not -Throw
            $script:nonBlockingResult | Should -BeTrue

            Should -Invoke Write-OpenPathLog -ModuleName Common -Times 0 -ParameterFilter {
                $Message -match 'Health report failed'
            }
        }

        It "Returns false without throwing when both delivery and the streak-file write fail (non-blocking guarantee)" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    apiUrl  = 'https://api.example.com'
                    version = '4.1.0'
                }
            } -ModuleName Common
            Mock Write-OpenPathLog {} -ModuleName Common
            Mock Invoke-RestMethod {
                throw 'connection refused'
            } -ModuleName Common
            Mock Set-OpenPathHealthReportFailStreak {
                throw 'disk full'
            } -ModuleName Common

            $script:nonBlockingResult = $null
            { $script:nonBlockingResult = Send-OpenPathHealthReport -Status 'HEALTHY' -Version '4.1.0' } | Should -Not -Throw
            $script:nonBlockingResult | Should -BeFalse
        }
    }

    Context "Restore-OpenPathLatestCheckpoint" {
        It "Restores checkpoint whitelist and reapplies DNS controls" {
            $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-checkpoint-" + [Guid]::NewGuid().ToString())
            $checkpointDir = Join-Path $tempDir 'checkpoint-001'
            $checkpointWhitelistPath = Join-Path $checkpointDir 'whitelist.txt'
            $targetWhitelistPath = Join-Path $tempDir 'whitelist.txt'

            try {
                New-Item -ItemType Directory -Path $checkpointDir -Force | Out-Null
                @('google.com', 'example.org') | Set-Content $checkpointWhitelistPath -Encoding UTF8

                Mock Get-OpenPathLatestCheckpoint {
                    [PSCustomObject]@{
                        Path = $checkpointDir
                        WhitelistPath = $checkpointWhitelistPath
                        Metadata = $null
                    }
                } -ModuleName Common

                Mock Update-OpenPathDnsPolicy { $true } -ModuleName Common
                Mock Restart-OpenPathDnsEngine { $true } -ModuleName Common
                Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
                Mock Set-OpenPathFirewall { $true } -ModuleName Common
                Mock Set-LocalDNS { } -ModuleName Common
                Mock Enable-OpenPathFirewall { $true } -ModuleName Common

                $config = [PSCustomObject]@{
                    enableFirewall = $true
                    primaryDNS = '8.8.8.8'
                }

                $result = Restore-OpenPathLatestCheckpoint -Config $config -WhitelistPath $targetWhitelistPath

                $result.Success | Should -BeTrue
                $result.DomainCount | Should -Be 2
                $result.CheckpointPath | Should -Be $checkpointDir

                $restoredContent = Get-Content $targetWhitelistPath -Raw
                $restoredContent.Contains('google.com') | Should -BeTrue
                $restoredContent.Contains('example.org') | Should -BeTrue

                Should -Invoke Update-OpenPathDnsPolicy -ModuleName Common -Times 1 -Exactly
                Should -Invoke Restart-OpenPathDnsEngine -ModuleName Common -Times 1 -Exactly
                Should -Invoke Get-AcrylicPath -ModuleName Common -Times 1 -Exactly
                Should -Invoke Set-OpenPathFirewall -ModuleName Common -Times 1 -Exactly
                Should -Invoke Set-LocalDNS -ModuleName Common -Times 1 -Exactly
                Should -Invoke Enable-OpenPathFirewall -ModuleName Common -Times 0 -Exactly
            }
            finally {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It "Restores a disabled checkpoint without re-arming protected mode" {
            $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-checkpoint-disabled-" + [Guid]::NewGuid().ToString())
            $checkpointDir = Join-Path $tempDir 'checkpoint-001'
            $checkpointWhitelistPath = Join-Path $checkpointDir 'whitelist.txt'
            $targetWhitelistPath = Join-Path $tempDir 'whitelist.txt'

            try {
                New-Item -ItemType Directory -Path $checkpointDir -Force | Out-Null
                Set-Content -LiteralPath $checkpointWhitelistPath -Value '# DESACTIVADO' -Encoding UTF8

                Mock Get-OpenPathLatestCheckpoint {
                    [PSCustomObject]@{
                        Path = $checkpointDir
                        WhitelistPath = $checkpointWhitelistPath
                        Metadata = $null
                    }
                } -ModuleName Common
                Mock Update-OpenPathDnsPolicy { $true } -ModuleName Common
                Mock Restore-OpenPathProtectedMode { $true } -ModuleName Common

                $result = Restore-OpenPathLatestCheckpoint -Config ([PSCustomObject]@{}) -WhitelistPath $targetWhitelistPath

                $result.Success | Should -BeTrue
                $result.DomainCount | Should -Be 0
                (Get-Content -LiteralPath $targetWhitelistPath -Raw) | Should -Match '# DESACTIVADO'
                Should -Invoke Update-OpenPathDnsPolicy -ModuleName Common -Times 0 -Exactly
                Should -Invoke Restore-OpenPathProtectedMode -ModuleName Common -Times 0 -Exactly
            }
            finally {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It "Restores a checkpoint whose only whitelist rule is localhost" {
            $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-checkpoint-localhost-" + [Guid]::NewGuid().ToString())
            $checkpointDir = Join-Path $tempDir 'checkpoint-001'
            $checkpointWhitelistPath = Join-Path $checkpointDir 'whitelist.txt'
            $targetWhitelistPath = Join-Path $tempDir 'whitelist.txt'

            try {
                New-Item -ItemType Directory -Path $checkpointDir -Force | Out-Null
                @('## WHITELIST', 'localhost') | Set-Content $checkpointWhitelistPath -Encoding UTF8

                Mock Get-OpenPathLatestCheckpoint {
                    [PSCustomObject]@{
                        Path = $checkpointDir
                        WhitelistPath = $checkpointWhitelistPath
                        Metadata = $null
                    }
                } -ModuleName Common
                Mock Update-OpenPathDnsPolicy { $true } -ModuleName Common
                Mock Restart-OpenPathDnsEngine { $true } -ModuleName Common
                Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
                Mock Set-OpenPathFirewall { $true } -ModuleName Common
                Mock Set-LocalDNS { } -ModuleName Common
                Mock Enable-OpenPathFirewall { $true } -ModuleName Common

                $result = Restore-OpenPathLatestCheckpoint -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) -WhitelistPath $targetWhitelistPath

                $result.Success | Should -BeTrue
                $result.DomainCount | Should -Be 1
                Should -Invoke Update-OpenPathDnsPolicy -ModuleName Common -Times 1 -Exactly
            }
            finally {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It "Returns failure when checkpoint whitelist has no valid domains" {
            $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-checkpoint-invalid-" + [Guid]::NewGuid().ToString())
            $checkpointDir = Join-Path $tempDir 'checkpoint-001'
            $checkpointWhitelistPath = Join-Path $checkpointDir 'whitelist.txt'
            $targetWhitelistPath = Join-Path $tempDir 'whitelist.txt'

            try {
                New-Item -ItemType Directory -Path $checkpointDir -Force | Out-Null
                @('not-a-domain', '# comment') | Set-Content $checkpointWhitelistPath -Encoding UTF8

                Mock Get-OpenPathLatestCheckpoint {
                    [PSCustomObject]@{
                        Path = $checkpointDir
                        WhitelistPath = $checkpointWhitelistPath
                        Metadata = $null
                    }
                } -ModuleName Common

                $config = [PSCustomObject]@{
                    enableFirewall = $false
                    primaryDNS = '8.8.8.8'
                }

                $result = Restore-OpenPathLatestCheckpoint -Config $config -WhitelistPath $targetWhitelistPath

                $result.Success | Should -BeFalse
                $result.Error | Should -BeLike '*no valid domains*'
            }
            finally {
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It "Suppresses protected-mode restore from a checkpoint when <Marker> blocks it" -TestCases @(
            @{ Marker = 'captive-portal-active.json'; Content = '{}' }
            @{ Marker = 'dns-failure-mode.json'; Content = '{"mode":"open"}' }
        ) {
            param($Marker, $Content)

            $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-checkpoint-policy-" + [Guid]::NewGuid().ToString())
            $checkpointDir = Join-Path $tempDir 'checkpoint-001'
            $checkpointWhitelistPath = Join-Path $checkpointDir 'whitelist.txt'
            $targetRoot = Join-Path $tempDir 'root'
            $targetWhitelistPath = Join-Path (Join-Path $targetRoot 'data') 'whitelist.txt'
            New-Item -ItemType Directory -Path (Join-Path $targetRoot 'data') -Force | Out-Null

            try {
                New-Item -ItemType Directory -Path $checkpointDir -Force | Out-Null
                @('google.com', 'example.org') | Set-Content $checkpointWhitelistPath -Encoding UTF8
                Set-Content -LiteralPath (Join-Path (Join-Path $targetRoot 'data') $Marker) -Value $Content -Encoding UTF8

                InModuleScope Common -Parameters @{ Root = $targetRoot } {
                    param($Root)
                    $script:savedCheckpointPolicyRoot = $script:OpenPathRoot
                    $script:OpenPathRoot = $Root
                }

                Mock Get-OpenPathLatestCheckpoint {
                    [PSCustomObject]@{
                        Path = $checkpointDir
                        WhitelistPath = $checkpointWhitelistPath
                        Metadata = $null
                    }
                } -ModuleName Common
                Mock Update-OpenPathDnsPolicy { $true } -ModuleName Common
                Mock Restart-OpenPathDnsEngine { $true } -ModuleName Common
                Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
                Mock Set-OpenPathFirewall { $true } -ModuleName Common
                Mock Set-LocalDNS { } -ModuleName Common
                Mock Enable-OpenPathFirewall { $true } -ModuleName Common
                Mock Write-OpenPathLog { } -ModuleName Common

                $result = Restore-OpenPathLatestCheckpoint -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) -WhitelistPath $targetWhitelistPath

                $result.Success | Should -BeTrue
                Should -Invoke Update-OpenPathDnsPolicy -ModuleName Common -Times 1 -Exactly
                Should -Invoke Restart-OpenPathDnsEngine -ModuleName Common -Times 0 -Exactly
                Should -Invoke Set-LocalDNS -ModuleName Common -Times 0 -Exactly
                Should -Invoke Set-OpenPathFirewall -ModuleName Common -Times 0 -Exactly
                Should -Invoke Enable-OpenPathFirewall -ModuleName Common -Times 0 -Exactly
            }
            finally {
                InModuleScope Common {
                    $script:OpenPathRoot = $script:savedCheckpointPolicyRoot
                }
                Remove-Item $tempDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Restore-OpenPathProtectedMode (Phase 8f F2)" {
        It "Keeps the DNS flush and the firewall when the Acrylic restart is skipped" {
            # Phase 8f: Restart-AcrylicService now returns $true without
            # touching the service when the running proxy already loaded the
            # current content; the protected-mode restore must still flush the
            # DNS client cache and reassert the firewall.
            $script:f2Flush = $false
            $script:f2Firewall = $false
            Mock Restart-OpenPathDnsEngine { $true } -ModuleName Common
            Mock Set-LocalDNS { $script:f2Flush = $true } -ModuleName Common
            # Test-FirewallActive is intentionally NOT mocked: this suite never
            # imports the Firewall module, so the restore skips the
            # active-check branch and always reaches the apply branch
            # deterministically on every platform.
            Mock Set-OpenPathFirewall { $script:f2Firewall = $true; return $true } -ModuleName Common
            Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common

            $config = [PSCustomObject]@{
                enableFirewall = $true
                primaryDNS     = '8.8.8.8'
            }
            $result = Restore-OpenPathProtectedMode -Config $config -PassThru

            $result.Executed | Should -BeTrue
            $result.Restarted | Should -BeTrue
            $result.Flushed | Should -BeTrue
            $result.FirewallConfigured | Should -BeTrue
            $script:f2Flush | Should -BeTrue
            $script:f2Firewall | Should -BeTrue
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName Common -Times 1 -Exactly
            Should -Invoke Set-LocalDNS -ModuleName Common -Times 1 -Exactly
            Should -Invoke Set-OpenPathFirewall -ModuleName Common -Times 1 -Exactly
        }
    }

    Context "Restore-OpenPathProtectedMode firewall without Acrylic" {
        BeforeEach {
            Mock Restart-OpenPathDnsEngine { $true } -ModuleName Common
            Mock Set-LocalDNS { } -ModuleName Common
            Mock Get-AcrylicPath { $null } -ModuleName Common
            Mock Enable-OpenPathFirewall { $true } -ModuleName Common
            Mock Write-OpenPathLog { } -ModuleName Common
            $script:firewallConfig = [PSCustomObject]@{ enableFirewall = $true; primaryDNS = '9.9.9.9' }
        }

        It "applies the firewall without an Acrylic path" {
            Mock Set-OpenPathFirewall { $true } -ModuleName Common

            $result = Restore-OpenPathProtectedMode -Config $script:firewallConfig -PassThru

            $result.FirewallConfigured | Should -BeTrue
            Should -Invoke Set-OpenPathFirewall -ModuleName Common -Times 1 -Exactly -ParameterFilter {
                $UpstreamDNS -eq '9.9.9.9' -and -not $AcrylicPath
            }
            Should -Invoke Enable-OpenPathFirewall -ModuleName Common -Times 0 -Exactly
        }

        It "reports failure when that apply fails" {
            Mock Set-OpenPathFirewall { $false } -ModuleName Common

            Restore-OpenPathProtectedMode -Config $script:firewallConfig | Should -BeFalse
        }

        It "does not report success when the firewall module is unavailable" {
            Mock Get-Command { $null } -ModuleName Common -ParameterFilter { $Name -eq 'Set-OpenPathFirewall' }

            $result = Restore-OpenPathProtectedMode -Config $script:firewallConfig -PassThru

            $result.FirewallConfigured | Should -BeFalse
            Should -Invoke Enable-OpenPathFirewall -ModuleName Common -Times 1 -Exactly
        }
    }

    Context "Get-OpenPathRuntimeHealth engine" {
        It "reports the openpathd service when openpathd is the active engine" {
            Mock Get-OpenPathDnsEngineState { [PSCustomObject]@{ ActiveEngine = 'openpathd'; Phase = 'stable' } } -ModuleName Common
            Mock Get-OpenPathDnsEngineService { [PSCustomObject]@{ Status = 'Running' } } -ModuleName Common

            (Get-OpenPathRuntimeHealth).DnsServiceRunning | Should -BeTrue

            Mock Get-OpenPathDnsEngineService { [PSCustomObject]@{ Status = 'Stopped' } } -ModuleName Common
            (Get-OpenPathRuntimeHealth).DnsServiceRunning | Should -BeFalse
        }

        It "does not ask for the engine service while Acrylic is the engine" {
            Mock Get-OpenPathDnsEngineService { [PSCustomObject]@{ Status = 'Running' } } -ModuleName Common

            $null = Get-OpenPathRuntimeHealth

            Should -Invoke Get-OpenPathDnsEngineService -ModuleName Common -Times 0 -Exactly
        }
    }

    Context "Restore-OpenPathProtectedMode endpoint policy gate" {
        BeforeEach {
            $script:gateRoot = Join-Path $TestDrive ('restore-gate-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $script:gateRoot 'data') -Force | Out-Null
            $script:gateRestarts = 0
            $script:gateFlushes = 0
            $script:gateFirewalls = 0
            $script:gateEnables = 0
        }

        It "executes the restore and reports PassThru evidence when the policy allows it" {
            Mock Restart-OpenPathDnsEngine { $script:gateRestarts++; return $true } -ModuleName Common
            Mock Set-LocalDNS { $script:gateFlushes++ } -ModuleName Common
            Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
            Mock Set-OpenPathFirewall { $script:gateFirewalls++; return $true } -ModuleName Common
            Mock Enable-OpenPathFirewall { $script:gateEnables++; return $true } -ModuleName Common
            Mock Write-OpenPathLog { } -ModuleName Common

            $result = Restore-OpenPathProtectedMode `
                -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) `
                -OpenPathRoot $script:gateRoot `
                -PassThru

            $result.Executed | Should -BeTrue
            $result.Restarted | Should -BeTrue
            $result.Flushed | Should -BeTrue
            $result.FirewallConfigured | Should -BeTrue
            $result.Suppressed | Should -BeFalse
            $result.SuppressedReason | Should -Be ''
            $script:gateRestarts | Should -Be 1
            $script:gateFlushes | Should -Be 1
            $script:gateFirewalls | Should -Be 1
            $script:gateEnables | Should -Be 0
        }

        It "returns the historical boolean true when the policy allows the restore" {
            Mock Restart-OpenPathDnsEngine { return $true } -ModuleName Common
            Mock Set-LocalDNS { } -ModuleName Common
            Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
            Mock Set-OpenPathFirewall { return $true } -ModuleName Common
            Mock Enable-OpenPathFirewall { return $true } -ModuleName Common
            Mock Write-OpenPathLog { } -ModuleName Common

            Restore-OpenPathProtectedMode `
                -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) `
                -OpenPathRoot $script:gateRoot | Should -BeTrue
        }

        It "suppresses the restore with <Reason> and invokes no mutator (<Case>)" -TestCases @(
            @{ Case = 'disabled'; Reason = 'classroom_disabled'; Setup = 'disabled'; PassThru = $true }
            @{ Case = 'portal'; Reason = 'captive_portal_active'; Setup = 'portal'; PassThru = $false }
            @{ Case = 'dns open'; Reason = 'dns_failure_open_active'; Setup = 'dnsopen'; PassThru = $true }
        ) {
            param($Case, $Reason, $Setup, $PassThru)

            if ($Setup -eq 'disabled') {
                Set-Content -LiteralPath (Join-Path (Join-Path $script:gateRoot 'data') 'whitelist.txt') -Value '# DESACTIVADO' -Encoding UTF8
            }
            elseif ($Setup -eq 'portal') {
                Set-Content -LiteralPath (Join-Path (Join-Path $script:gateRoot 'data') 'captive-portal-active.json') -Value '{}' -Encoding UTF8
            }
            else {
                Set-Content -LiteralPath (Join-Path (Join-Path $script:gateRoot 'data') 'dns-failure-mode.json') -Value '{"mode":"open"}' -Encoding UTF8
            }

            Mock Restart-OpenPathDnsEngine { $script:gateRestarts++; return $true } -ModuleName Common
            Mock Set-LocalDNS { $script:gateFlushes++ } -ModuleName Common
            Mock Get-AcrylicPath { $script:gateMutated = $true; return 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
            Mock Set-OpenPathFirewall { $script:gateFirewalls++; return $true } -ModuleName Common
            Mock Enable-OpenPathFirewall { $script:gateEnables++; return $true } -ModuleName Common
            Mock Write-OpenPathLog { } -ModuleName Common

            if ($PassThru) {
                $result = Restore-OpenPathProtectedMode `
                    -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) `
                    -OpenPathRoot $script:gateRoot `
                    -PassThru

                $result.Executed | Should -BeFalse
                $result.Restarted | Should -BeNull
                $result.Flushed | Should -BeNull
                $result.FirewallConfigured | Should -BeNull
                $result.Suppressed | Should -BeTrue
                $result.SuppressedReason | Should -Be $Reason
            }
            else {
                Restore-OpenPathProtectedMode `
                    -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) `
                    -OpenPathRoot $script:gateRoot | Should -BeFalse
            }

            $script:gateRestarts | Should -Be 0
            $script:gateFlushes | Should -Be 0
            $script:gateFirewalls | Should -Be 0
            $script:gateEnables | Should -Be 0
        }

        It "still allows the portal exit transition while the portal marker is on disk" {
            Set-Content -LiteralPath (Join-Path (Join-Path $script:gateRoot 'data') 'captive-portal-active.json') -Value '{}' -Encoding UTF8
            Mock Restart-OpenPathDnsEngine { return $true } -ModuleName Common
            Mock Set-LocalDNS { } -ModuleName Common
            Mock Get-AcrylicPath { 'C:\OpenPath\Acrylic DNS Proxy' } -ModuleName Common
            Mock Set-OpenPathFirewall { return $true } -ModuleName Common
            Mock Enable-OpenPathFirewall { return $true } -ModuleName Common
            Mock Write-OpenPathLog { } -ModuleName Common

            $result = Restore-OpenPathProtectedMode `
                -Config ([PSCustomObject]@{ enableFirewall = $true; primaryDNS = '8.8.8.8' }) `
                -OpenPathRoot $script:gateRoot `
                -Transition ExitCaptivePortal `
                -PassThru

            $result.Executed | Should -BeTrue
            $result.Suppressed | Should -BeFalse
        }
    }
}
