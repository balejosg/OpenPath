Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Firewall Module" {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot "..\lib"
        Import-Module "$modulePath\Firewall.psm1" -Force -ErrorAction SilentlyContinue
    }

    Context "Test-FirewallActive" {
        It "Returns a boolean value" -Skip:($env:OS -ne 'Windows_NT') {
            $result = Test-FirewallActive
            $result | Should -BeOfType [bool]
        }
    }

    Context "Get-FirewallStatus" {
        It "Returns a hashtable with expected keys" -Skip:($env:OS -ne 'Windows_NT') {
            $status = Get-FirewallStatus
            $status | Should -Not -BeNullOrEmpty
            $status.TotalRules | Should -Not -BeNullOrEmpty
            $status.AllowRules | Should -Not -BeNullOrEmpty
            $status.BlockRules | Should -Not -BeNullOrEmpty
        }
    }

    Context "Firewall cleanup manifest" {
        It "Creates OpenPath grouped rules and removes by manifest and DNS prefix" {
            $policyPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Policy.ps1"
            $statePath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.State.ps1"
            $policyContent = Get-Content $policyPath -Raw
            $stateContent = Get-Content $statePath -Raw

            Assert-ContentContainsAll -Content $policyContent -Needles @(
                'New-OpenPathFirewallRule -DisplayName "$script:RulePrefix-Allow-Loopback-UDP"',
                'New-OpenPathFirewallRule -DisplayName "$script:RulePrefix-Block-DoT"'
            )
            Assert-ContentContainsAll -Content $stateContent -Needles @(
                "return 'C:\OpenPath\data\firewall-rules.json'",
                "Group = 'OpenPath'",
                'Add-OpenPathFirewallManifestRule -Name $DisplayName',
                'function Remove-OpenPathFirewallRuleObjects',
                'Remove-OpenPathFirewallOwnedRules -ManifestPath $manifestPath -RulePrefix $script:RulePrefix -RemoveManifest'
            )
            # Bulk removal by prefix lives in the Firewall.Teardown.ps1 leaf (2026-11-17
            # reversion owners): one selector Get and a pipeline Remove.
            $teardownContent = Get-Content (Join-Path $PSScriptRoot "..\lib\internal\Firewall.Teardown.ps1") -Raw
            Assert-ContentContainsAll -Content $teardownContent -Needles @(
                'Get-NetFirewallRule -DisplayName "$RulePrefix-*"',
                'Remove-NetFirewallRule -ErrorAction Stop'
            )
        }

        It "Writes firewall manifests atomically as JSON arrays and normalizes legacy joined names" {
            $manifestPath = Join-Path $TestDrive 'firewall-rules.json'
            Set-Content -Path $manifestPath -Value '["OpenPath-DNS-Allow-Loopback-TCP OpenPath-DNS-Allow-Loopback-UDP"]' -Encoding UTF8

            Mock Get-OpenPathFirewallManifestPath { $manifestPath } -ModuleName Firewall
            Mock Write-OpenPathLog { } -ModuleName Firewall

            InModuleScope Firewall {
                Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-Allow-Upstream-UDP'
            }

            $raw = Get-Content $manifestPath -Raw
            $raw.TrimStart() | Should -Match '^\['
            $parsed = @(($raw | ConvertFrom-Json))

            $parsed.Count | Should -Be 3
            $parsed | Should -Contain 'OpenPath-DNS-Allow-Loopback-TCP'
            $parsed | Should -Contain 'OpenPath-DNS-Allow-Loopback-UDP'
            $parsed | Should -Contain 'OpenPath-DNS-Allow-Upstream-UDP'
            Get-ChildItem -Path $TestDrive -Filter '*.tmp' | Should -BeNullOrEmpty
        }

        It "Buffers manifest names during a batch and writes them once at completion" {
            $manifestPath = Join-Path $TestDrive 'firewall-rules-batch.json'
            $global:manifestBatchWrites = 0
            $global:manifestBatchNames = @()

            Mock Get-OpenPathFirewallManifestPath { $manifestPath } -ModuleName Firewall
            Mock Write-OpenPathLog { } -ModuleName Firewall
            Mock Set-OpenPathFirewallManifestRuleNames {
                param($Path, $Names)
                $global:manifestBatchWrites++
                $global:manifestBatchNames = @($Names)
            } -ModuleName Firewall

            try {
                $outcome = InModuleScope Firewall -Parameters @{ ManifestPath = $manifestPath } {
                    param($ManifestPath)
                    $owner = Start-OpenPathFirewallManifestBatch -Path $ManifestPath
                    Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-B'
                    Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-A'
                    Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-A'
                    $before = $global:manifestBatchWrites
                    Complete-OpenPathFirewallManifestBatch
                    [pscustomobject]@{
                        Owner  = $owner
                        Before = $before
                        Writes = $global:manifestBatchWrites
                        Names  = @($global:manifestBatchNames)
                    }
                }

                $outcome.Owner | Should -BeTrue
                $outcome.Before | Should -Be 0
                $outcome.Writes | Should -Be 1
                @($outcome.Names | Sort-Object) | Should -Be @('OpenPath-DNS-A', 'OpenPath-DNS-B')
            }
            finally {
                Remove-Variable -Name manifestBatchWrites, manifestBatchNames -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Writes the batched manifest as one sorted JSON array" {
            $manifestPath = Join-Path $TestDrive 'firewall-rules-batch-real.json'
            Mock Get-OpenPathFirewallManifestPath { $manifestPath } -ModuleName Firewall
            Mock Write-OpenPathLog { } -ModuleName Firewall

            InModuleScope Firewall -Parameters @{ ManifestPath = $manifestPath } {
                param($ManifestPath)
                $null = Start-OpenPathFirewallManifestBatch -Path $ManifestPath
                Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-B'
                Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-A'
                Complete-OpenPathFirewallManifestBatch
            }

            $parsed = @((Get-Content $manifestPath -Raw | ConvertFrom-Json))
            $parsed | Should -Be @('OpenPath-DNS-A', 'OpenPath-DNS-B')
            Get-ChildItem -Path $TestDrive -Filter '*.tmp' | Should -BeNullOrEmpty
        }

        It "A nested batch joins the owner and does not flush the buffered names early" {
            $manifestPath = Join-Path $TestDrive 'firewall-rules-batch-nested.json'
            $global:manifestBatchWrites = 0

            Mock Get-OpenPathFirewallManifestPath { $manifestPath } -ModuleName Firewall
            Mock Write-OpenPathLog { } -ModuleName Firewall
            Mock Set-OpenPathFirewallManifestRuleNames { $global:manifestBatchWrites++ } -ModuleName Firewall

            try {
                $outcome = InModuleScope Firewall -Parameters @{ ManifestPath = $manifestPath } {
                    param($ManifestPath)
                    $outer = Start-OpenPathFirewallManifestBatch -Path $ManifestPath
                    Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-A'
                    $inner = Start-OpenPathFirewallManifestBatch -Path $ManifestPath
                    Add-OpenPathFirewallManifestRule -Name 'OpenPath-DNS-B'
                    $afterInnerStart = $global:manifestBatchWrites
                    if ($inner) { Complete-OpenPathFirewallManifestBatch }
                    $beforeOuterComplete = $global:manifestBatchWrites
                    Complete-OpenPathFirewallManifestBatch
                    [pscustomobject]@{
                        Outer               = $outer
                        Inner               = $inner
                        AfterInnerStart     = $afterInnerStart
                        BeforeOuterComplete = $beforeOuterComplete
                        Writes              = $global:manifestBatchWrites
                    }
                }

                $outcome.Outer | Should -BeTrue
                $outcome.Inner | Should -BeFalse
                $outcome.AfterInnerStart | Should -Be 0
                $outcome.BeforeOuterComplete | Should -Be 0
                $outcome.Writes | Should -Be 1
            }
            finally {
                Remove-Variable -Name manifestBatchWrites -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Set-OpenPathFirewall owns the batch and flushes it in a finally block" {
            $policyPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Policy.ps1"
            $policyContent = Get-Content $policyPath -Raw

            $policyContent | Should -Match '\$ownsFirewallManifestBatch\s*=\s*Start-OpenPathFirewallManifestBatch'
            $policyContent | Should -Match '(?s)finally\s*\{\s*if\s*\(\$ownsFirewallManifestBatch\)\s*\{\s*Complete-OpenPathFirewallManifestBatch\s*\}\s*\}'
        }

        It "Set-OpenPathFirewall writes the manifest once for all created rules" {
            $manifestPath = Join-Path $TestDrive 'firewall-rules-set.json'
            $global:manifestBatchWrites = 0
            $global:manifestBatchNames = @()

            Initialize-FirewallRuleCaptureMocks
            Mock Get-OpenPathFirewallManifestPath { $manifestPath } -ModuleName Firewall
            Mock Get-OpenPathConfig { [PSCustomObject]@{} } -ModuleName Firewall
            Mock Set-OpenPathFirewallManifestRuleNames {
                param($Path, $Names)
                $global:manifestBatchWrites++
                $global:manifestBatchNames = @($Names)
            } -ModuleName Firewall

            try {
                $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'

                $result | Should -BeTrue
                $global:manifestBatchWrites | Should -Be 1
                @($global:manifestBatchNames).Count | Should -BeGreaterThan 1
            }
            finally {
                Remove-Variable -Name manifestBatchWrites, manifestBatchNames -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Ignores corrupt firewall manifests and still removes grouped and DNS-prefixed rules in bulk" {
            $manifestPath = Join-Path $TestDrive 'firewall-rules.json'
            Set-Content -Path $manifestPath -Value '[ "OpenPath-DNS-Allow-Loopback-TCP", ' -Encoding UTF8
            $script:firewallTeardownEvents = @()

            if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
                function global:Get-NetFirewallRule { }
            }
            $createdRemoveRuleStub = $false
            if (-not (Get-Command -Name Remove-NetFirewallRule -ErrorAction SilentlyContinue)) {
                function global:Remove-NetFirewallRule { param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject) process { } }
                $createdRemoveRuleStub = $true
            }

            Mock Get-OpenPathFirewallManifestPath { $manifestPath } -ModuleName Firewall
            Mock Write-OpenPathLog { } -ModuleName Firewall
            # Never read, delete or apply the runner's real C:\OpenPath egress-floor state.
            Mock Restore-OpenPathEgressFloorPreviousOutbound { $script:firewallTeardownEvents += 'restore' } -ModuleName Firewall
            Mock Disable-OpenPathEgressFloorAudit { $script:firewallTeardownEvents += 'audit' } -ModuleName Firewall
            Mock Get-NetFirewallRule {
                param(
                    [string]$DisplayName,
                    [string]$Group
                )

                if ($DisplayName -eq 'OpenPath-DNS-*') {
                    return [PSCustomObject]@{ DisplayName = 'OpenPath-DNS-fallback-rule' }
                }
            } -ModuleName Firewall
            # Rule removal goes through Remove-OpenPathFirewallOwnedRules (Firewall.Teardown.ps1):
            # one prefix selector Get and a pipeline Remove per rule.
            Mock Remove-NetFirewallRule {
                param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject)
                process {
                    if ($null -ne $InputObject) {
                        $script:firewallTeardownEvents += "remove:rule:$($InputObject.DisplayName)"
                        return
                    }
                    $script:firewallTeardownEvents += "remove:names:$($DisplayName -join ',')"
                }
            } -ModuleName Firewall -RemoveParameterType InputObject

            try {
                $result = InModuleScope Firewall { Remove-OpenPathFirewall }

                $result | Should -BeTrue
                $events = @($script:firewallTeardownEvents)
                # Brick-guard: restore the outbound default and the audit setting before any delete.
                $events[0] | Should -Be 'restore'
                $events[1] | Should -Be 'audit'
                $events | Should -Contain 'remove:rule:OpenPath-DNS-fallback-rule'
                @($events | Where-Object { $_ -like 'remove:*' }).Count | Should -Be 1
                Should -Invoke -CommandName Remove-NetFirewallRule -ModuleName Firewall -Times 1 -Exactly
                Should -Invoke -CommandName Restore-OpenPathEgressFloorPreviousOutbound -ModuleName Firewall -Times 1 -Exactly
                Should -Invoke -CommandName Disable-OpenPathEgressFloorAudit -ModuleName Firewall -Times 1 -Exactly
                Test-Path $manifestPath | Should -BeFalse
            }
            finally {
                Remove-Variable -Name firewallTeardownEvents -Scope Script -ErrorAction SilentlyContinue
                Microsoft.PowerShell.Management\Remove-Item Function:\Get-NetFirewallRule -ErrorAction SilentlyContinue
                if ($createdRemoveRuleStub) {
                    Microsoft.PowerShell.Management\Remove-Item Function:\Remove-NetFirewallRule -ErrorAction SilentlyContinue
                }
            }
        }
    }

    Context "DoH egress blocking" {
        It "Matches shared DoH resolver contract fixture" {
            $expectedResolvers = @(Get-ContractFixtureLines -FileName 'doh-resolvers.txt' | Sort-Object -Unique)
            $actualResolvers = @((Get-DefaultDohResolverIps) | Sort-Object -Unique)

            $diff = Compare-Object -ReferenceObject $expectedResolvers -DifferenceObject $actualResolvers
            $diff | Should -BeNullOrEmpty
        }

        It "Exposes a default DoH resolver catalog" {
            $resolvers = Get-DefaultDohResolverIps

            $resolvers | Should -Not -BeNullOrEmpty
            @($resolvers).Count | Should -BeGreaterThan 0
            @($resolvers) | Should -Contain '8.8.8.8'
            @($resolvers) | Should -Contain '1.1.1.1'
            @($resolvers) | Should -Contain '2001:4860:4860::8888'
            @($resolvers) | Should -Contain '2606:4700:4700::1111'
            @($resolvers) | Should -Contain '2620:fe::fe'

            foreach ($resolver in @($resolvers)) {
                { [void][System.Net.IPAddress]::Parse($resolver) } | Should -Not -Throw
            }
        }

        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
        }

        It "Creates TCP and UDP 443 DoH block rules from configured resolver list" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableDohIpBlocking = $true
                    dohResolverIps = @('4.4.4.4', '5.5.5.5')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '4.4.4.4') -and $_.RemotePort -eq '443' -and $_.Protocol -eq 'TCP'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '4.4.4.4') -and $_.RemotePort -eq '443' -and $_.Protocol -eq 'UDP'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '5.5.5.5') -and $_.RemotePort -eq '443' -and $_.Protocol -eq 'TCP'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '5.5.5.5') -and $_.RemotePort -eq '443' -and $_.Protocol -eq 'UDP'
                })).Count | Should -Be 1
        }

        It "Groups the resolver blocks into one rule per protocol and port" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableDohIpBlocking = $true
                    dohResolverIps = @('4.4.4.4', '5.5.5.5', '2001:db8::53', '6.6.6.6')
                }
            } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy' | Should -BeTrue

            foreach ($port in @('53', '443')) {
                foreach ($protocol in @('TCP', 'UDP')) {
                    $rules = @(Get-CapturedFirewallRules | Where-Object {
                            $_.Action -eq 'Block' -and $_.RemotePort -eq $port -and $_.Protocol -eq $protocol -and
                            (Test-FirewallRuleTargetsAddress $_ '4.4.4.4')
                        })
                    $rules.Count | Should -Be 1
                    foreach ($address in @('5.5.5.5', '2001:db8::53', '6.6.6.6')) {
                        Test-FirewallRuleTargetsAddress $rules[0] $address | Should -BeTrue
                    }
                }
            }
        }

        It "Creates equivalent DNS and DoH blocks for configured IPv6 resolver addresses" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('2001:4860:4860::8888', '2606:4700:4700::1111')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            foreach ($resolverIp in @('2001:4860:4860::8888', '2606:4700:4700::1111')) {
                foreach ($protocol in @('TCP', 'UDP')) {
                    @((@(Get-CapturedFirewallRules) | Where-Object {
                            (Test-FirewallRuleTargetsAddress $_ $resolverIp) -and $_.RemotePort -eq '443' -and $_.Protocol -eq $protocol
                        })).Count | Should -Be 1

                    @((@(Get-CapturedFirewallRules) | Where-Object {
                            (Test-FirewallRuleTargetsAddress $_ $resolverIp) -and $_.RemotePort -eq '53' -and $_.Protocol -eq $protocol
                        })).Count | Should -Be 1
                }
            }
        }

        It "Blocks DoH to the upstream resolvers for every program and skips invalid DoH resolver entries" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('8.8.8.8', 'invalid-ip', '6.6.6.6')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            # No DNS engine uses port 443, so no program needs it on an upstream.
            foreach ($protocol in @('TCP', 'UDP')) {
                $upstreamDoh = @(Get-CapturedFirewallRules | Where-Object {
                        (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '443' -and $_.Protocol -eq $protocol
                    })
                $upstreamDoh.Count | Should -Be 1
                $upstreamDoh[0].Action | Should -Be 'Block'
                $upstreamDoh[0].Program | Should -BeNullOrEmpty
            }
            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '53' -and $_.Program
                })).Count | Should -BeGreaterThan 0
            @((@(Get-CapturedFirewallRules) | Where-Object { (Test-FirewallRuleTargetsAddress $_ 'invalid-ip') -and $_.RemotePort -eq '443' })).Count | Should -Be 0

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '6.6.6.6') -and $_.RemotePort -eq '443' -and $_.Protocol -eq 'TCP'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '6.6.6.6') -and $_.RemotePort -eq '443' -and $_.Protocol -eq 'UDP'
                })).Count | Should -Be 1
        }

        It "Blocks the proven Cloudflare DoH bypass class while leaving Acrylic upstream DNS allowed" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('1.1.1.1', '1.0.0.1', '8.8.8.8')
                }
            } -ModuleName Firewall

            Set-FirewallAcrylicServicePresent -Present $true
            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            # Regression probe references only:
            # curl.exe --doh-url https://1.1.1.1/dns-query https://blocked.example.com
            # curl.exe --resolve "cloudflare-dns.com:443:1.1.1.1" https://cloudflare-dns.com/dns-query
            foreach ($cloudflareResolver in @('1.1.1.1', '1.0.0.1')) {
                foreach ($protocol in @('TCP', 'UDP')) {
                    @((@(Get-CapturedFirewallRules) | Where-Object {
                            (Test-FirewallRuleTargetsAddress $_ $cloudflareResolver) -and $_.RemotePort -eq '443' -and $_.Protocol -eq $protocol -and $_.Action -eq 'Block'
                        })).Count | Should -Be 1

                    @((@(Get-CapturedFirewallRules) | Where-Object {
                            (Test-FirewallRuleTargetsAddress $_ $cloudflareResolver) -and $_.RemotePort -eq '53' -and $_.Protocol -eq $protocol -and $_.Action -eq 'Block'
                        })).Count | Should -Be 1
                }
            }

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -eq 'OpenPath-DNS-Allow-Upstream-UDP' -and (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '53' -and $_.Program -like '*AcrylicService.exe'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -eq 'OpenPath-DNS-Allow-Upstream-TCP' -and (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '53' -and $_.Program -like '*AcrylicService.exe'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '53' -and $_.Action -eq 'Block' -and $_.Program -notlike '*AcrylicService.exe'
                })).Count | Should -BeGreaterThan 0
        }

        It "Does not create DoH 443 rules when DoH IP blocking is disabled" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $false
                    dohResolverIps = @('4.4.4.4', '5.5.5.5')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            @((@(Get-CapturedFirewallRules) | Where-Object { $_.DisplayName -like '*Block-DoH*' -and $_.RemotePort -eq '443' })).Count | Should -Be 0
        }

        It "Creates targeted DNS/53 bypass blocks instead of a global port 53 block" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('4.4.4.4', '5.5.5.5')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '4.4.4.4') -and $_.RemotePort -eq '53' -and $_.Protocol -eq 'TCP'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '4.4.4.4') -and $_.RemotePort -eq '53' -and $_.Protocol -eq 'UDP'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Block-DNS-UDP' })).Count | Should -Be 0
            @((@(Get-CapturedFirewallRules) | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Block-DNS-TCP' })).Count | Should -Be 0
        }

        It "Blocks all IPv6 DNS using valid /1 halves instead of the Windows-rejected ::/0 prefix" {
            # Regression: New-NetFirewallRule rejects '::/0' (prefix length 0) with "One or
            # more of the address prefixes is invalid", which aborted the entire firewall
            # apply mid-way on a real Windows endpoint. All-IPv6 must be the two /1 halves.
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('4.4.4.4')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            $dns6Blocks = @(@(Get-CapturedFirewallRules) | Where-Object { $_.DisplayName -like '*Block-DefaultDeny-DNS6-*-53' })
            $dns6Blocks.Count | Should -Be 2
            foreach ($rule in $dns6Blocks) {
                $rule.RemoteAddress | Should -Match '::/1'
                $rule.RemoteAddress | Should -Match '8000::/1'
                $rule.RemoteAddress | Should -Not -Match '::/0'
            }
        }

        It "Keeps QUIC blocking resolver-specific without adding a global UDP 443 block by default" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('1.1.1.1', '8.8.8.8')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            $resolverUdp443Blocks = @(@(Get-CapturedFirewallRules) | Where-Object {
                    $_.RemotePort -eq '443' -and $_.Protocol -eq 'UDP' -and $_.Action -eq 'Block' -and $_.RemoteAddress
                })
            $resolverUdp443Blocks.Count | Should -BeGreaterThan 0

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.RemotePort -eq '443' -and $_.Protocol -eq 'UDP' -and $_.Action -eq 'Block' -and -not $_.RemoteAddress
                })).Count | Should -Be 0
        }

        It "Creates TCP and UDP allow rules for Acrylic upstream DNS" {
            Initialize-FirewallRuleCaptureMocks
            Set-FirewallAcrylicServicePresent -Present $true
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dohResolverIps = @('4.4.4.4')
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -eq 'OpenPath-DNS-Allow-Upstream-UDP' -and (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '53'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -eq 'OpenPath-DNS-Allow-Upstream-TCP' -and (Test-FirewallRuleTargetsAddress $_ '8.8.8.8') -and $_.RemotePort -eq '53'
                })).Count | Should -Be 1
        }
    }

    Context "VPN and Tor egress blocking" {
        It "Matches shared VPN/Tor contract fixtures" {
            $expectedVpnRules = @(Get-ContractFixtureLines -FileName 'vpn-block-rules.txt' | Sort-Object -Unique)
            $actualVpnRules = @(
                (Get-DefaultVpnBlockRules | ForEach-Object {
                    "$(($_.Protocol).ToString().ToLowerInvariant()):$($_.Port):$($_.Name)"
                }) | Sort-Object -Unique
            )

            $vpnDiff = Compare-Object -ReferenceObject $expectedVpnRules -DifferenceObject $actualVpnRules
            $vpnDiff | Should -BeNullOrEmpty

            $expectedTorPorts = @(Get-ContractFixtureLines -FileName 'tor-block-ports.txt' | Sort-Object -Unique)
            $actualTorPorts = @((Get-DefaultTorBlockPorts | ForEach-Object { [string]$_ }) | Sort-Object -Unique)

            $torDiff = Compare-Object -ReferenceObject $expectedTorPorts -DifferenceObject $actualTorPorts
            $torDiff | Should -BeNullOrEmpty
        }

        It "Exposes default VPN and Tor block catalogs" {
            $vpnRules = @((Get-DefaultVpnBlockRules))
            $torPorts = @((Get-DefaultTorBlockPorts))

            $vpnRules.Count | Should -BeGreaterThan 0
            $torPorts.Count | Should -BeGreaterThan 0

            @(($vpnRules | Where-Object { $_.Protocol -eq 'UDP' -and $_.Port -eq 1194 })).Count | Should -Be 1
            @(($vpnRules | Where-Object { $_.Protocol -eq 'TCP' -and $_.Port -eq 1723 })).Count | Should -Be 1
            @($torPorts) | Should -Contain 9001
            @($torPorts) | Should -Contain 9030
        }

        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
        }

        It "Applies custom VPN and Tor block configuration" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableDohIpBlocking = $false
                    vpnBlockRules = @(
                        [PSCustomObject]@{ Protocol = 'TCP'; Port = 9443; Name = 'TestVPN-TCP' },
                        [PSCustomObject]@{ Protocol = 'UDP'; Port = 5555; Name = 'TestVPN-UDP' }
                    )
                    torBlockPorts = @(10001, 10002)
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-VPN*' -and $_.Protocol -eq 'TCP' -and $_.RemotePort -eq '9443'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-VPN*' -and $_.Protocol -eq 'UDP' -and $_.RemotePort -eq '5555'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-Tor-10001' -and $_.Protocol -eq 'TCP' -and $_.RemotePort -eq '10001'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-Tor-10002' -and $_.Protocol -eq 'TCP' -and $_.RemotePort -eq '10002'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object { $_.DisplayName -like '*Block-Tor-9001' })).Count | Should -Be 0
        }

        It "Skips invalid VPN/Tor custom entries and keeps valid ones" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableDohIpBlocking = $false
                    vpnBlockRules = @('udp:6000:GoodRule', 'bad-entry', 'tcp:notaport:BadRule', 'icmp:1200:InvalidProto')
                    torBlockPorts = @('9050', 'bad', 70000)
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-VPN*' -and $_.Protocol -eq 'UDP' -and $_.RemotePort -eq '6000'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-VPN*' -and $_.RemotePort -eq '1200'
                })).Count | Should -Be 0

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-Tor-9050' -and $_.Protocol -eq 'TCP' -and $_.RemotePort -eq '9050'
                })).Count | Should -Be 1

            @((@(Get-CapturedFirewallRules) | Where-Object {
                    $_.DisplayName -like '*Block-Tor-70000'
                })).Count | Should -Be 0
        }
    }

    Context "Split DNS portal upstream firewall allow" {
        It "Extends the Acrylic allow targets with split-DNS portal upstreams" {
            $policyPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Policy.ps1"
            $content = Get-Content $policyPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'PortalUpstream$portalUpstreamIndex',
                'Get-OpenPathSplitDnsPortalUpstreams'
            )
        }
    }

    Context "openpathd DNS allow rules" {
        BeforeAll {
            if ($env:OS -ne 'Windows_NT') {
                function global:Get-NetFirewallRule { param([string]$DisplayName) }
                function global:Get-NetFirewallAddressFilter { param([Parameter(ValueFromPipeline = $true)][ciminstance]$AssociatedNetFirewallRule) }
            }
            $script:agentPrograms = @(
                'C:\OpenPath\agent\prebuilt\openpathd.exe',
                'C:\OpenPath\bin\openpathd.exe'
            )
        }

        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
            Mock Resolve-OpenPathWindowsRoot { 'C:\OpenPath' } -ModuleName Firewall
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ captivePortalDomains = @('portal.example') }
            } -ModuleName Firewall
            Mock Get-OpenPathSplitDnsPortalUpstreams { @('172.23.136.5', '172.23.136.6') } -ModuleName Firewall
            Mock Get-NetFirewallRule {
                Get-CapturedFirewallRules | Where-Object { $_.DisplayName -eq $DisplayName }
            } -ModuleName Firewall
        }

        It "Allows each openpathd program to reach every upstream with one rule per protocol" {
            Set-FirewallAcrylicServicePresent -Present $true

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy' | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules | Where-Object { $_.Program -like '*openpathd.exe' })
            $rules.Count | Should -Be 4
            foreach ($program in $script:agentPrograms) {
                foreach ($protocol in @('UDP', 'TCP')) {
                    $match = @($rules | Where-Object { $_.Program -eq $program -and $_.Protocol -eq $protocol })
                    $match.Count | Should -Be 1
                    $match[0].Action | Should -Be 'Allow'
                    $match[0].Direction | Should -Be 'Outbound'
                    $match[0].RemotePort | Should -Be '53'
                    $match[0].DisplayName | Should -BeLike 'OpenPath-DNS-*'
                    foreach ($address in @('8.8.8.8', '8.8.4.4', '172.23.136.5', '172.23.136.6')) {
                        Test-FirewallRuleTargetsAddress $match[0] $address | Should -BeTrue
                    }
                }
            }
        }

        It "Still builds the firewall with the openpathd rules on a machine without Acrylic" {
            Set-FirewallAcrylicServicePresent -Present $false

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules)
            (@($rules | Where-Object { $_.Program -like '*openpathd.exe' })).Count | Should -Be 4
            (@($rules | Where-Object { $_.Program -like '*AcrylicService.exe' })).Count | Should -Be 0
            (@($rules | Where-Object { $_.DisplayName -like '*Block-DefaultDeny-DNS-*' })).Count | Should -Be 2
        }

        It "Uses the configured secondary upstream (<Configured>)" -TestCases @(
            @{ Configured = '10.20.30.41'; Expected = '10.20.30.41'; Other = '8.8.4.4' }
            @{ Configured = 'not-an-ip'; Expected = '8.8.4.4'; Other = 'not-an-ip' }
            @{ Configured = ''; Expected = '8.8.4.4'; Other = '10.20.30.41' }
        ) {
            param($Configured, $Expected, $Other)

            $global:firewallTestSecondary = $Configured
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ secondaryDNS = $global:firewallTestSecondary; captivePortalDomains = @('portal.example') }
            } -ModuleName Firewall
            Set-FirewallAcrylicServicePresent -Present $true

            try {
                Set-OpenPathFirewall -UpstreamDNS '9.9.9.9' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy' | Should -BeTrue
                $built = @(Get-CapturedFirewallRules)
                Initialize-FirewallRuleCaptureMocks
                Add-OpenPathAgentServiceFirewallAllow -UpstreamDNS '9.9.9.9' | Should -BeTrue
                $added = @(Get-CapturedFirewallRules)
            }
            finally {
                Remove-Variable -Name firewallTestSecondary -Scope Global -ErrorAction SilentlyContinue
            }

            $allow = @($built | Where-Object { $_.DisplayName -like '*-Allow-Secondary-*' -or $_.DisplayName -like '*-Allow-AgentService*' }) + $added
            $allow.Count | Should -Be 10
            foreach ($rule in $allow) {
                Test-FirewallRuleTargetsAddress $rule $Expected | Should -BeTrue
                Test-FirewallRuleTargetsAddress $rule $Other | Should -BeFalse
            }
            Should -Invoke Get-OpenPathSplitDnsPortalUpstreams -ModuleName Firewall -Times 1 -Exactly -ParameterFilter {
                $ExcludeAddresses -contains $Expected
            }
            # Block beats Allow: the default-deny ranges must leave the upstream out.
            $deny = @($built | Where-Object { $_.DisplayName -like '*Block-DefaultDeny-DNS-UDP-53' })
            $deny.Count | Should -Be 1
            $ranges = @(Get-OpenPathDnsEgressBlockRanges -AllowIps @('127.0.0.1', '9.9.9.9', $Expected, '172.23.136.5', '172.23.136.6'))
            $deny[0].RemoteAddress | Should -Be ([string]$ranges)
        }

        It "Adds only the missing openpathd rules without rebuilding the firewall" {
            Add-OpenPathAgentServiceFirewallAllow -UpstreamDNS '8.8.8.8' | Should -BeTrue
            Add-OpenPathAgentServiceFirewallAllow -UpstreamDNS '8.8.8.8' | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules)
            $rules.Count | Should -Be 4
            (@($rules | ForEach-Object { $_.Program } | Sort-Object -Unique)) | Should -Be $script:agentPrograms
            foreach ($rule in $rules) {
                foreach ($address in @('8.8.8.8', '8.8.4.4')) {
                    Test-FirewallRuleTargetsAddress $rule $address | Should -BeTrue
                }
                # The default-deny rules may still block these: only a rebuild may claim them.
                Test-FirewallRuleTargetsAddress $rule '172.23.136.5' | Should -BeFalse
            }
            Should -Invoke Remove-OpenPathFirewall -ModuleName Firewall -Times 0 -Exactly
        }

        It "Reads back the resolvers that the rules allow" {
            Mock Get-NetFirewallAddressFilter { [PSCustomObject]@{ RemoteAddress = @('8.8.8.8', '10.0.0.1/255.255.255.255') } } -ModuleName Firewall -RemoveParameterType AssociatedNetFirewallRule
            Get-OpenPathAgentServiceFirewallAddress | Should -BeNullOrEmpty

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            Get-OpenPathAgentServiceFirewallAddress | Should -Be @('8.8.8.8', '10.0.0.1')
        }

        It "Reports failure when the openpathd rules cannot be added" {
            Mock Test-AdminPrivileges { $false } -ModuleName Firewall

            Add-OpenPathAgentServiceFirewallAllow -UpstreamDNS '8.8.8.8' | Should -BeFalse
            @(Get-CapturedFirewallRules).Count | Should -Be 0
        }
    }

    Context "Captive portal upstream firewall allow" {
        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
            if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
                function global:Get-NetFirewallRule { }
            }
            Mock Get-NetFirewallRule { @() } -ModuleName Firewall
        }

        It "Adds additive UDP+TCP/53 allow rules for the portal upstream, scoped to Acrylic and prefixed for cleanup" {
            Set-FirewallAcrylicServicePresent -Present $true

            $result = Add-OpenPathCaptivePortalUpstreamFirewallAllow -Address '172.23.136.5' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules | Where-Object {
                    (Test-FirewallRuleTargetsAddress $_ '172.23.136.5') -and $_.RemotePort -eq '53' -and $_.Action -eq 'Allow'
                })
            (@($rules | Where-Object { $_.Protocol -eq 'UDP' })).Count | Should -Be 1
            (@($rules | Where-Object { $_.Protocol -eq 'TCP' })).Count | Should -Be 1
            # OpenPath-DNS prefix => removed by the firewall rebuild on protected-mode restore
            (@($rules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Allow-PortalUpstream-*' })).Count | Should -Be 2
            # scoped to the Acrylic program (not a blanket DNS allow)
            (@($rules | Where-Object { $_.Program -like '*AcrylicService.exe' })).Count | Should -Be 2
        }

        It "Scopes the same two rules to openpathd while it is the active engine" {
            Set-FirewallAcrylicServicePresent -Present $true
            function global:Get-OpenPathDnsEngineState { }
            Mock Get-OpenPathDnsEngineState { [PSCustomObject]@{ ActiveEngine = 'openpathd'; Phase = 'stable' } } -ModuleName Firewall
            Mock Resolve-OpenPathWindowsRoot { 'C:\OpenPath' } -ModuleName Firewall

            try {
                Add-OpenPathCaptivePortalUpstreamFirewallAllow -Address '172.23.136.5' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy' | Should -BeTrue
            }
            finally {
                Remove-Item Function:\Get-OpenPathDnsEngineState -ErrorAction SilentlyContinue
            }

            $rules = @(Get-CapturedFirewallRules)
            $rules.Count | Should -Be 2
            foreach ($rule in $rules) {
                $rule.DisplayName | Should -BeLike 'OpenPath-DNS-Allow-PortalUpstream-*'
                $rule.Program | Should -Be 'C:\OpenPath\bin\openpathd.exe'
                Test-FirewallRuleTargetsAddress $rule '172.23.136.5' | Should -BeTrue
            }
        }

        It "Refuses an invalid upstream address and creates no rules" {
            $result = Add-OpenPathCaptivePortalUpstreamFirewallAllow -Address 'not-an-ip'
            $result | Should -BeFalse
            @(Get-CapturedFirewallRules).Count | Should -Be 0
        }
    }

    Context "Default-deny DNS egress" {
        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
        }

        It "Blocks outbound DNS to everything except loopback and configured upstreams" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{
                    enableKnownDnsIpBlocking = $true
                    enableDohIpBlocking = $true
                    dnsEgressDefaultDeny = $true
                }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            foreach ($protocol in @('UDP', 'TCP')) {
                $blocks = @(Get-CapturedFirewallRules | Where-Object {
                        $_.DisplayName -eq "OpenPath-DNS-Block-DefaultDeny-DNS-$protocol-53" -and
                        $_.RemotePort -eq '53' -and $_.Direction -eq 'Outbound' -and $_.Action -eq 'Block'
                    })
                $blocks.Count | Should -Be 1
                # Wide block that still carves out loopback and the configured upstreams.
                $blocks[0].RemoteAddress | Should -Match '128\.0\.0\.0-255\.255\.255\.255'
                $blocks[0].RemoteAddress | Should -Not -Match '127\.0\.0\.0'
                $blocks[0].RemoteAddress | Should -Not -Match '8\.8\.8\.8'
                $blocks[0].RemoteAddress | Should -Not -Match '8\.8\.4\.4'
            }
        }

        It "Blocks IPv6 DNS wholesale since there is no local IPv6 Acrylic listener" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ dnsEgressDefaultDeny = $true }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            foreach ($protocol in @('UDP', 'TCP')) {
                # All-IPv6 is the two valid /1 halves, not the Windows-rejected '::/0' prefix.
                (@(Get-CapturedFirewallRules | Where-Object {
                            $_.DisplayName -eq "OpenPath-DNS-Block-DefaultDeny-DNS6-$protocol-53" -and
                            $_.RemoteAddress -match '::/1' -and $_.RemoteAddress -match '8000::/1' -and
                            $_.RemoteAddress -notmatch '::/0' -and $_.Action -eq 'Block'
                        })).Count | Should -Be 1
            }
        }

        It "Does not create default-deny rules when disabled by configuration" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ dnsEgressDefaultDeny = $false }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            (@(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*DefaultDeny*' })).Count | Should -Be 0
        }
    }

    Context "Student DNS blocking" {
        BeforeAll {
            if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
                function global:Get-NetFirewallRule { param([string]$DisplayName) }
            }
            $script:studentSid = 'S-1-5-21-1-2-3-1005'
        }

        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
            Mock Get-OpenPathConfig { [PSCustomObject]@{ primaryDNS = '8.8.8.8' } } -ModuleName Firewall
            Mock Resolve-OpenPathEgressFloorRestrictedSid { 'S-1-5-21-1-2-3-1005' } -ModuleName Firewall
            Mock Get-NetFirewallRule {
                Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like $DisplayName }
            } -ModuleName Firewall
        }

        It "Blocks port 53 to every non-loopback address for students, upstreams included" {
            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Block-Student*' })
            $rules.Count | Should -Be 4
            foreach ($protocol in @('UDP', 'TCP')) {
                $user = @($rules | Where-Object { $_.DisplayName -eq "OpenPath-DNS-Block-StudentDns-$protocol-53" })
                $app = @($rules | Where-Object { $_.DisplayName -eq "OpenPath-DNS-Block-StudentAppContainerDns-$protocol-53" })
                $user.Count | Should -Be 1
                $app.Count | Should -Be 1
                $user[0].LocalUser | Should -Be "D:(A;;CC;;;$script:studentSid)"
                $user[0].Package | Should -BeNullOrEmpty
                $app[0].LocalUser | Should -Be "D:(A;;CC;;;$script:studentSid)(A;;CC;;;AC)"
                $app[0].Package | Should -Be '*'
                foreach ($rule in @($user[0], $app[0])) {
                    $rule.Protocol | Should -Be $protocol
                    $rule.Action | Should -Be 'Block'
                    $rule.Direction | Should -Be 'Outbound'
                    $rule.RemotePort | Should -Be '53'
                    $rule.Program | Should -BeNullOrEmpty
                    $rule.RemoteAddress | Should -Be '0.0.0.0-126.255.255.255 128.0.0.0-255.255.255.255'
                }
            }
        }

        It "Never blocks port 53 to the upstreams for a rule without a user" {
            # The DNS engines run as SYSTEM: Block beats Allow, so an unscoped rule would stop them.
            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            $unscoped = @(Get-CapturedFirewallRules | Where-Object {
                    $_.Action -eq 'Block' -and $_.RemotePort -eq '53' -and $_.Direction -eq 'Outbound' -and -not $_.LocalUser -and -not $_.Program
                })
            $unscoped.Count | Should -BeGreaterThan 0
            foreach ($rule in $unscoped) {
                Test-FirewallRuleTargetsAddress $rule '8.8.8.8' | Should -BeFalse
                $rule.RemoteAddress | Should -Not -Be '0.0.0.0-126.255.255.255 128.0.0.0-255.255.255.255'
            }
        }

        It "Still builds the rest of the firewall when the restricted group cannot be resolved" {
            Mock Resolve-OpenPathEgressFloorRestrictedSid { throw 'missing' } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules)
            @($rules | Where-Object { $_.DisplayName -like '*Block-Student*' }).Count | Should -Be 0
            @($rules | Where-Object { $_.DisplayName -like '*Block-DefaultDeny-DNS-*' }).Count | Should -Be 2
            @($rules | Where-Object { $_.DisplayName -like '*Block-DoH-Upstream-*' }).Count | Should -Be 2
            Should -Invoke Write-OpenPathLog -ModuleName Firewall -ParameterFilter { $Level -eq 'WARN' -and $Message -like '*student DNS*' }
        }

        It "Follows the default-deny DNS and DoH switches" {
            Mock Get-OpenPathConfig { [PSCustomObject]@{ dnsEgressDefaultDeny = $false; enableDohIpBlocking = $false } } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*Block-Student*' -or $_.DisplayName -like '*Block-DoH*' }).Count | Should -Be 0
        }

        It "Adds only the missing rules to a firewall built by an older version" {
            @(Get-OpenPathMissingClientDnsFirewallRules).Count | Should -Be 6

            Add-OpenPathMissingClientDnsFirewallRules | Should -BeTrue
            @(Get-CapturedFirewallRules).Count | Should -Be 6
            @(Get-OpenPathMissingClientDnsFirewallRules).Count | Should -Be 0

            Add-OpenPathMissingClientDnsFirewallRules | Should -BeTrue
            @(Get-CapturedFirewallRules).Count | Should -Be 6
            Should -Invoke Remove-OpenPathFirewall -ModuleName Firewall -Times 0 -Exactly
        }

        It "Keeps adding the other rules when Windows rejects one" {
            InModuleScope Firewall {
                Mock New-OpenPathFirewallRule { $script:createdNames += $DisplayName; if ($DisplayName -like '*StudentAppContainer*') { throw 'rejected' } }
                $script:createdNames = @()
                Add-OpenPathMissingClientDnsFirewallRules | Should -BeFalse
                $script:createdNames.Count | Should -Be 6
            }
        }

        It "Does not take the student rules alone for an active firewall" {
            Mock Get-NetFirewallRule {
                foreach ($name in @('Block-StudentDns-UDP-53', 'Block-StudentDns-TCP-53', 'Block-DoH-Upstream-TCP443')) {
                    [PSCustomObject]@{ DisplayName = "OpenPath-DNS-$name"; Action = 'Block'; Enabled = $true }
                }
            } -ModuleName Firewall

            Test-FirewallActive | Should -BeFalse
        }
    }

    Context "Embedded interpreter outbound blocking" {
        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
            Mock Get-OpenPathConfig { [PSCustomObject]@{ primaryDNS = '8.8.8.8' } } -ModuleName Firewall
            Mock Resolve-OpenPathEgressFloorRestrictedSid { 'S-1-5-21-1-2-3-1005' } -ModuleName Firewall
            Mock Get-NetFirewallRule {
                Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like $DisplayName }
            } -ModuleName Firewall
        }

        It "Discovers embedded Python interpreters under GIMP, Inkscape, and LibreOffice and ignores standalone Python" {
            $root = Join-Path $TestDrive ('pf-' + [guid]::NewGuid().ToString('N'))
            $expected = @(
                (Join-Path $root 'GIMP 2\bin\python.exe'),
                (Join-Path $root 'GIMP 2\32\bin\pythonw.exe'),
                (Join-Path $root 'GIMP 3\bin\python3.exe'),
                (Join-Path $root 'Inkscape\bin\python.exe'),
                (Join-Path $root 'Inkscape\python\python.exe'),
                (Join-Path $root 'LibreOffice\program\python.exe'),
                (Join-Path $root 'LibreOffice\program\python-core-3.10.12\bin\python.exe')
            )
            $ignored = @(
                (Join-Path $root 'Python312\python.exe'),
                (Join-Path $root 'SomeOtherApp\bin\python.exe')
            )
            foreach ($p in @($expected + $ignored)) {
                New-Item -ItemType Directory -Path (Split-Path -Parent $p) -Force | Out-Null
                Set-Content -LiteralPath $p -Value 'stub' -Encoding ASCII
            }

            $found = @(Get-OpenPathEmbeddedInterpreterPrograms -ProgramFilesRoots @($root))
            $found.Count | Should -Be $expected.Count
            foreach ($p in $expected) {
                $found | Should -Contain ([System.IO.Path]::GetFullPath($p))
            }
            foreach ($p in $ignored) {
                $found | Should -Not -Contain ([System.IO.Path]::GetFullPath($p))
            }
        }

        It "Emits student-scoped non-loopback IPv4 and IPv6 block rules per discovered interpreter" {
            $gimp = 'C:\Program Files\GIMP 2\bin\python.exe'
            $inkscape = 'C:\Program Files\Inkscape\bin\python.exe'
            Mock Get-OpenPathEmbeddedInterpreterPrograms { @($gimp, $inkscape, $gimp.ToUpperInvariant()) } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            $rules = @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Block-EmbeddedInterpreter-*' })
            $rules.Count | Should -Be 4
            $names = @($rules | ForEach-Object { $_.DisplayName } | Sort-Object -Unique)
            $names.Count | Should -Be 4
            foreach ($rule in $rules) {
                $rule.Action | Should -Be 'Block'
                $rule.Direction | Should -Be 'Outbound'
                $rule.Protocol | Should -Be 'Any'
                $rule.LocalUser | Should -Be 'D:(A;;CC;;;S-1-5-21-1-2-3-1005)'
                $rule.Program | Should -BeIn @($gimp, $inkscape)
            }
            foreach ($v4 in @($rules | Where-Object { $_.DisplayName -like '*-v4' })) {
                $v4.RemoteAddress | Should -Be '0.0.0.0-126.255.255.255 128.0.0.0-255.255.255.255'
            }
            foreach ($v6 in @($rules | Where-Object { $_.DisplayName -like '*-v6' })) {
                $v6.RemoteAddress | Should -Be '::/1 8000::/1'
            }
        }

        It "Honors blockEmbeddedInterpreterNetwork = false" {
            Mock Get-OpenPathConfig { [PSCustomObject]@{ primaryDNS = '8.8.8.8'; blockEmbeddedInterpreterNetwork = $false } } -ModuleName Firewall
            Mock Get-OpenPathEmbeddedInterpreterPrograms { @('C:\Program Files\Inkscape\bin\python.exe') } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*Block-EmbeddedInterpreter-*' }).Count | Should -Be 0
        }

        It "Still builds the rest of the firewall when the restricted group cannot be resolved" {
            Mock Resolve-OpenPathEgressFloorRestrictedSid { throw 'missing' } -ModuleName Firewall
            Mock Get-OpenPathEmbeddedInterpreterPrograms { @('C:\Program Files\Inkscape\bin\python.exe') } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

            @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*Block-EmbeddedInterpreter-*' }).Count | Should -Be 0
            @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*Block-DefaultDeny-DNS-*' }).Count | Should -Be 2
            Should -Invoke Write-OpenPathLog -ModuleName Firewall -ParameterFilter { $Level -eq 'WARN' -and $Message -like '*embedded interpreter*' }
        }

        It "Adds only missing embedded interpreter rules idempotently" {
            Mock Get-OpenPathEmbeddedInterpreterPrograms { @('C:\Program Files\GIMP 2\bin\python.exe') } -ModuleName Firewall

            @(Get-OpenPathMissingEmbeddedInterpreterFirewallRules).Count | Should -Be 2
            Add-OpenPathMissingEmbeddedInterpreterFirewallRules | Should -BeTrue
            @(Get-CapturedFirewallRules).Count | Should -Be 2
            @(Get-OpenPathMissingEmbeddedInterpreterFirewallRules).Count | Should -Be 0

            Add-OpenPathMissingEmbeddedInterpreterFirewallRules | Should -BeTrue
            @(Get-CapturedFirewallRules).Count | Should -Be 2
            Should -Invoke Remove-OpenPathFirewall -ModuleName Firewall -Times 0 -Exactly
        }

        It "Keeps adding the other embedded interpreter rules when Windows rejects one" {
            Mock Get-OpenPathEmbeddedInterpreterPrograms { @('C:\Program Files\GIMP 2\bin\python.exe') } -ModuleName Firewall
            InModuleScope Firewall {
                Mock New-OpenPathFirewallRule { $script:eiNames += $DisplayName; if ($DisplayName -like '*-v4') { throw 'rejected' } }
                $script:eiNames = @()
                Add-OpenPathMissingEmbeddedInterpreterFirewallRules | Should -BeFalse
                $script:eiNames.Count | Should -Be 2
            }
        }

        It "Does not take embedded interpreter rules alone for an active firewall" {
            Mock Get-NetFirewallRule {
                [PSCustomObject]@{ DisplayName = 'OpenPath-DNS-Block-EmbeddedInterpreter-python-12345678-v4'; Action = 'Block'; Enabled = $true }
                [PSCustomObject]@{ DisplayName = 'OpenPath-DNS-Block-EmbeddedInterpreter-python-12345678-v6'; Action = 'Block'; Enabled = $true }
            } -ModuleName Firewall

            Test-FirewallActive | Should -BeFalse
        }
    }

    Context "Inbound DNS blocking" {
        BeforeEach {
            Initialize-FirewallRuleCaptureMocks
        }

        It "Blocks inbound DNS on local port 53 so the host never answers LAN or guest queries" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ blockInboundDns = $true }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            foreach ($protocol in @('UDP', 'TCP')) {
                (@(Get-CapturedFirewallRules | Where-Object {
                            $_.DisplayName -eq "OpenPath-DNS-Block-Inbound-DNS-$protocol-53" -and
                            $_.Direction -eq 'Inbound' -and $_.LocalPort -eq '53' -and $_.Action -eq 'Block'
                        })).Count | Should -Be 1
            }
        }

        It "Does not create inbound DNS blocks when disabled by configuration" {
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ blockInboundDns = $false }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            (@(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*Block-Inbound-DNS*' })).Count | Should -Be 0
        }
    }

    Context "Get-OpenPathDnsEgressBlockRanges" {
        It "Returns the full non-loopback IPv4 space when no allow IPs are supplied" {
            $ranges = @(Get-OpenPathDnsEgressBlockRanges -AllowIps @())
            $ranges.Count | Should -Be 2
            $ranges | Should -Contain '0.0.0.0-126.255.255.255'
            $ranges | Should -Contain '128.0.0.0-255.255.255.255'
        }

        It "Carves out loopback and each supplied allow IP" {
            $ranges = @(Get-OpenPathDnsEgressBlockRanges -AllowIps @('8.8.8.8', '8.8.4.4'))
            $ranges.Count | Should -Be 4
            $ranges | Should -Contain '0.0.0.0-8.8.4.3'
            $ranges | Should -Contain '8.8.4.5-8.8.8.7'
            $ranges | Should -Contain '8.8.8.9-126.255.255.255'
            $ranges | Should -Contain '128.0.0.0-255.255.255.255'
        }

        It "Ignores IPv6 and unparseable allow entries" {
            $ranges = @(Get-OpenPathDnsEgressBlockRanges -AllowIps @('::1', 'not-an-ip', '9.9.9.9'))
            $ranges | Should -Contain '0.0.0.0-9.9.9.8'
            $ranges | Should -Contain '9.9.9.10-126.255.255.255'
            $ranges | Should -Contain '128.0.0.0-255.255.255.255'
        }

        It "Merges duplicate and adjacent allow IPs without emitting empty ranges" {
            $ranges = @(Get-OpenPathDnsEgressBlockRanges -AllowIps @('1.1.1.1', '1.1.1.1', '1.1.1.2'))
            $ranges | Should -Contain '0.0.0.0-1.1.1.0'
            $ranges | Should -Contain '1.1.1.3-126.255.255.255'
            foreach ($range in $ranges) { $range | Should -Match '^\d+\.\d+\.\d+\.\d+-\d+\.\d+\.\d+\.\d+$' }
        }
    }

    Context "User-scoped egress floor wiring" {
        It "Set-OpenPathFirewall does not emit egress-floor rules or flip the outbound default by default" {
            Initialize-FirewallRuleCaptureMocks
            $script:profileOutboundActions = @()
            if (-not (Get-Command -Name Set-NetFirewallProfile -ErrorAction SilentlyContinue)) {
                function global:Set-NetFirewallProfile { }
            }
            Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $script:profileOutboundActions += $DefaultOutboundAction } -ModuleName Firewall
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ enableKnownDnsIpBlocking = $true }
            } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue

            (@(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like '*EgressFloor*' })).Count | Should -Be 0
            # Default OFF: the outbound default is never flipped to Block.
            @($script:profileOutboundActions) | Should -Not -Contain 'Block'
        }

        It "Restores DefaultOutboundAction from persisted state and removes floor rules on Remove" {
            Initialize-FirewallRuleCaptureMocks
            if (-not (Get-Command -Name Set-NetFirewallProfile -ErrorAction SilentlyContinue)) {
                function global:Set-NetFirewallProfile { }
            }
            if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
                function global:Get-NetFirewallRule { }
            }
            $restored = InModuleScope Firewall {
                $captured = New-Object System.Collections.Generic.List[string]
                # A persisted baseline recording that pre-floor outbound was NotConfigured.
                Mock Test-Path { $true } -ModuleName Firewall
                Mock Get-Content { '{ "Domain": "NotConfigured", "Private": "NotConfigured", "Public": "NotConfigured" }' } -ModuleName Firewall
                Mock Remove-Item { } -ModuleName Firewall
                Mock Get-NetFirewallRule { @() } -ModuleName Firewall
                Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $captured.Add([string]$DefaultOutboundAction) } -ModuleName Firewall
                Remove-OpenPathEgressFloorRules
                @($captured)
            }
            # Restored exactly from persisted state (NotConfigured), never left at Block.
            @($restored) | Should -Contain 'NotConfigured'
            @($restored) | Should -Not -Contain 'Block'
        }

        It "Set-OpenPathFirewall applies the student floor when outboundEgressFloorEnabled is true" {
            Initialize-FirewallRuleCaptureMocks
            $script:profileOutboundActions = @()
            foreach ($name in @('Set-NetFirewallProfile', 'Get-NetFirewallProfile', 'Get-NetFirewallRule')) {
                if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { New-Item -Path "Function:\global:$name" -Value { } -Force | Out-Null }
            }
            Mock Get-NetFirewallProfile { param($Profile) [PSCustomObject]@{ DefaultOutboundAction = 'Allow' } } -ModuleName Firewall
            Mock Get-NetFirewallRule { @() } -ModuleName Firewall
            Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $script:profileOutboundActions += $DefaultOutboundAction } -ModuleName Firewall
            Mock Test-Path { $false } -ModuleName Firewall -ParameterFilter { $Path -like '*egress-floor-prev-outbound.json' }
            Mock Set-Content { } -ModuleName Firewall
            Mock New-Item { } -ModuleName Firewall
            Mock Add-OpenPathFirewallManifestRule { } -ModuleName Firewall
            Mock Resolve-OpenPathEgressFloorRestrictedSid { 'S-1-5-21-1-2-3-1005' } -ModuleName Firewall
            Mock Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow { [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow' } } -ModuleName Firewall
            Mock Get-OpenPathEgressFloorStudentProgramsFromConfig { @('C:\Program Files\Mozilla Firefox\firefox.exe') } -ModuleName Firewall
            Mock Get-OpenPathConfig { [PSCustomObject]@{ outboundEgressFloorEnabled = $true } } -ModuleName Firewall

            $result = Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy'
            $result | Should -BeTrue
            (@(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Allow-EgressFloor-NonStudent' })).Count | Should -Be 1
            (@(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Allow-EgressFloor-Student-firefox-*' })).Count | Should -Be 1
            @($script:profileOutboundActions) | Should -Contain 'Block'
        }

        It "Set-OpenPathFirewall logs a WARN for obsolete egress floor config keys" {
            Initialize-FirewallRuleCaptureMocks
            $script:floorWarnings = @()
            Mock Write-OpenPathLog { param($Message, $Level) if ($Level -eq 'WARN') { $script:floorWarnings += [string]$Message } } -ModuleName Firewall
            Mock Get-OpenPathConfig {
                [PSCustomObject]@{ outboundEgressFloorEnabled = $false; outboundEgressFloorAllowIps = @('203.0.113.10'); outboundEgressFloorSystemPrograms = @('C:\x.exe') }
            } -ModuleName Firewall
            Mock Remove-OpenPathEgressFloorRules { } -ModuleName Firewall

            Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' -AcrylicPath 'C:\OpenPath\Acrylic DNS Proxy' | Out-Null
            @($script:floorWarnings | Where-Object { $_ -match 'obsolete egress floor key outboundEgressFloorAllowIps' }).Count | Should -Be 1
            @($script:floorWarnings | Where-Object { $_ -match 'obsolete egress floor key outboundEgressFloorSystemPrograms' }).Count | Should -Be 1
        }

        It "derives student programs from approvedStudentBrowsers and the catalog, defaulting to Firefox" {
            $calls = InModuleScope Firewall {
                $seen = New-Object System.Collections.Generic.List[object]
                Mock Get-OpenPathStudentNetworkPrograms { param($ApprovedBrowsers, $BrowserInventory, $ApplicationCatalog, $OpenPathRoot) $seen.Add([pscustomobject]@{ Browsers = @($ApprovedBrowsers); Catalog = $ApplicationCatalog }); @('x') }
                $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
                Get-OpenPathEgressFloorStudentProgramsFromConfig -Config ([pscustomobject]@{ approvedStudentBrowsers = @('Chrome'); approvedApplicationCatalog = $catalog }) -OpenPathRoot 'C:\OpenPath' | Out-Null
                Get-OpenPathEgressFloorStudentProgramsFromConfig -Config ([pscustomobject]@{}) -OpenPathRoot 'C:\OpenPath' | Out-Null
                $seen.ToArray()
            }
            @($calls[0].Browsers) | Should -Be @('Chrome')
            $calls[0].Catalog.schemaVersion | Should -Be 1
            @($calls[1].Browsers) | Should -Be @('Firefox')
        }
    }

    Context "Student egress floor rule set" {
        BeforeAll {
            $script:sfSid = 'S-1-5-21-1-2-3-1005'
            $script:sfFirefox = 'C:\Program Files\Mozilla Firefox\firefox.exe'
            $script:sfNativeHost = 'C:\OpenPath\browser-extension\firefox\native\OpenPath-NativeHost.exe'
        }

        It "emits exactly the fixed rules plus one student allow per program" {
            $rules = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms @($script:sfFirefox, $script:sfNativeHost))
            $rules.Count | Should -Be 10
            foreach ($suffix in @(
                    'Allow-EgressFloor-NonStudent',
                    'Allow-EgressFloor-NonStudentAppContainers',
                    'Allow-EgressFloor-Loopback',
                    'Block-EgressFloor-StudentAppContainers',
                    'Block-EgressFloor-ICMPv4-Internet',
                    'Block-EgressFloor-ICMPv6-Internet',
                    'Block-EgressFloor-SMB-Internet',
                    'Block-EgressFloor-WebClient-Internet')) {
                @($rules | Where-Object { $_.DisplayName -eq "OpenPath-DNS-$suffix" }).Count | Should -Be 1 -Because $suffix
            }
            @($rules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Allow-EgressFloor-Student-*' }).Count | Should -Be 2
            @($rules | Where-Object { $_.Direction -ne 'Outbound' }).Count | Should -Be 0
        }

        It "scopes the non-student allow with a deny ACE for the restricted group" {
            $rules = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms @($script:sfFirefox))
            $nonStudent = @($rules | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Allow-EgressFloor-NonStudent' })[0]
            $nonStudent.LocalUser | Should -Be "D:(D;;CC;;;$($script:sfSid))(A;;CC;;;WD)"
            $nonStudent.Action | Should -Be 'Allow'
            $student = @($rules | Where-Object { $_.DisplayName -like '*-Allow-EgressFloor-Student-*' })[0]
            $student.LocalUser | Should -Be "D:(A;;CC;;;$($script:sfSid))"
            $student.Program | Should -Be $script:sfFirefox
        }

        It "includes ALL APPLICATION PACKAGES in AppContainer rules" {
            $rules = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms @($script:sfFirefox))
            $containerRules = @($rules | Where-Object { $_.Package -eq '*' })
            $containerRules.Count | Should -Be 2
            foreach ($rule in $containerRules) { $rule.LocalUser | Should -Match '\(A;;CC;;;AC\)' }
            @($containerRules | Where-Object { $_.Action -eq 'Block' })[0].LocalUser | Should -Be "D:(A;;CC;;;$($script:sfSid))(A;;CC;;;AC)"
            @($containerRules | Where-Object { $_.Action -eq 'Allow' })[0].LocalUser | Should -Be "D:(D;;CC;;;$($script:sfSid))(A;;CC;;;WD)(A;;CC;;;AC)"
        }

        It "blocks ICMP, SMB and WebClient towards the Internet" {
            $rules = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms @())
            $byName = @{}; foreach ($rule in $rules) { $byName[$rule.DisplayName] = $rule }
            $byName['OpenPath-DNS-Block-EgressFloor-ICMPv4-Internet'].Protocol | Should -Be 'ICMPv4'
            $byName['OpenPath-DNS-Block-EgressFloor-ICMPv6-Internet'].Protocol | Should -Be 'ICMPv6'
            $byName['OpenPath-DNS-Block-EgressFloor-SMB-Internet'].Protocol | Should -Be 'TCP'
            @($byName['OpenPath-DNS-Block-EgressFloor-SMB-Internet'].RemotePort) | Should -Be @('139', '445')
            $byName['OpenPath-DNS-Block-EgressFloor-WebClient-Internet'].Service | Should -Be 'WebClient'
            foreach ($name in @('ICMPv4', 'SMB', 'WebClient')) {
                $byName["OpenPath-DNS-Block-EgressFloor-$name-Internet"].RemoteAddress | Should -Be 'Internet'
            }
            # The Internet keyword includes link-local multicast (ff02::/16): blocking it
            # cuts MLD and neighbor discovery for everyone. Only global unicast is blocked.
            $byName['OpenPath-DNS-Block-EgressFloor-ICMPv6-Internet'].RemoteAddress | Should -Be '2000::/3'
            $byName['OpenPath-DNS-Allow-EgressFloor-Loopback'].RemoteAddress | Should -Be '127.0.0.0/8'
        }

        It "never allows the kernel System program" {
            $rules = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms @($script:sfFirefox, 'System'))
            @($rules | Where-Object { $_.Program -eq 'System' }).Count | Should -Be 0
        }

        It "derives distinct stable ids for two programs with the same file name" {
            $programs = @('C:\Program Files\GIMP 2\bin\python.exe', 'C:\Program Files\Inkscape\bin\python.exe')
            $first = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms $programs | Where-Object { $_.DisplayName -like '*-Student-*' } | ForEach-Object DisplayName)
            $second = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms $programs | Where-Object { $_.DisplayName -like '*-Student-*' } | ForEach-Object DisplayName)
            $first.Count | Should -Be 2
            $first[0] | Should -Not -Be $first[1]
            ($first -join '|') | Should -Be ($second -join '|')
            $first[0] | Should -Match '^OpenPath-DNS-Allow-EgressFloor-Student-python-[0-9a-f]{8}$'
        }

        It "deduplicates programs case-insensitively and drops blanks" {
            $rules = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $script:sfSid -StudentPrograms @($script:sfFirefox, $script:sfFirefox.ToUpperInvariant(), '', '  '))
            @($rules | Where-Object { $_.DisplayName -like '*-Student-*' }).Count | Should -Be 1
        }

        It "throws on a RestrictedSid that is not an S-1- SID" {
            { Get-OpenPathStudentEgressFloorRules -RestrictedSid 'BU' -StudentPrograms @() } | Should -Throw
            { Get-OpenPathStudentEgressFloorRules -RestrictedSid '' -StudentPrograms @() } | Should -Throw
        }
    }

    Context "Student network programs" {
        BeforeAll {
            $script:snInventory = [pscustomobject]@{
                ExecutableIdentities = @(
                    [pscustomobject]@{ Family = 'Firefox'; ExecutablePath = 'C:\Program Files\Mozilla Firefox\firefox.exe'; IsApproved = $true },
                    [pscustomobject]@{ Family = 'Chrome'; ExecutablePath = 'C:\Program Files\Google\Chrome\Application\chrome.exe'; IsApproved = $true },
                    [pscustomobject]@{ Family = 'Firefox'; ExecutablePath = 'C:\Users\s\AppData\Local\Firefox\firefox.exe'; IsApproved = $false }
                )
            }
            $script:snNativeHost = 'C:\OpenPath\browser-extension\firefox\native\OpenPath-NativeHost.exe'
            function script:New-SnCatalog([object[]]$Applications) { [pscustomobject]@{ schemaVersion = 1; applications = @($Applications) } }
        }

        It "returns approved browser paths and the native host" {
            $programs = @(Get-OpenPathStudentNetworkPrograms -ApprovedBrowsers @('Firefox') -BrowserInventory $script:snInventory -OpenPathRoot 'C:\OpenPath')
            $programs | Should -Contain 'C:\Program Files\Mozilla Firefox\firefox.exe'
            $programs | Should -Contain $script:snNativeHost
            $programs | Should -Not -Contain 'C:\Program Files\Google\Chrome\Application\chrome.exe'
            $programs | Should -Not -Contain 'C:\Users\s\AppData\Local\Firefox\firefox.exe'
        }

        It "adds catalog Path entries marked network true" {
            $catalog = New-SnCatalog @(
                [pscustomobject]@{ id = 'net'; network = $true; identity = [pscustomobject]@{ type = 'Path'; path = '%PROGRAMFILES%\Vendor\app.exe' } },
                [pscustomobject]@{ id = 'offline'; identity = [pscustomobject]@{ type = 'Path'; path = 'C:\Program Files\Other\tool.exe' } }
            )
            $programs = @(Get-OpenPathStudentNetworkPrograms -ApprovedBrowsers @('Firefox') -BrowserInventory $script:snInventory -ApplicationCatalog $catalog -OpenPathRoot 'C:\OpenPath')
            $programs | Should -Contain 'C:\Program Files\Vendor\app.exe'
            $programs | Should -Not -Contain 'C:\Program Files\Other\tool.exe'
        }

        It "ignores network true on Publisher and Hash identities with a WARN" {
            $catalog = New-SnCatalog @(
                [pscustomobject]@{ id = 'pub'; network = $true; identity = [pscustomobject]@{ type = 'Publisher'; publisherName = 'O=VENDOR'; productName = 'App'; binaryName = 'app.exe' } },
                [pscustomobject]@{ id = 'hash'; network = $true; identity = [pscustomobject]@{ type = 'Hash'; sha256 = ('ab' * 32); fileName = 'h.exe' } }
            )
            $result = InModuleScope Firewall -Parameters @{ Catalog = $catalog; Inventory = $script:snInventory } {
                param($Catalog, $Inventory)
                $warnings = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { param($Message, $Level) if ($Level -eq 'WARN') { $warnings.Add([string]$Message) } }
                $programs = @(Get-OpenPathStudentNetworkPrograms -ApprovedBrowsers @('Firefox') -BrowserInventory $Inventory -ApplicationCatalog $Catalog -OpenPathRoot 'C:\OpenPath')
                [pscustomobject]@{ Programs = $programs; Warnings = @($warnings) }
            }
            @($result.Programs).Count | Should -Be 2
            @($result.Warnings | Where-Object { $_ -match 'pub' }).Count | Should -Be 1
            @($result.Warnings | Where-Object { $_ -match 'hash' }).Count | Should -Be 1
        }

        It "ignores network true on a path outside Program Files" {
            $catalog = New-SnCatalog @([pscustomobject]@{ id = 'userpath'; network = $true; identity = [pscustomobject]@{ type = 'Path'; path = 'C:\Users\x\a.exe' } })
            $programs = @(Get-OpenPathStudentNetworkPrograms -ApprovedBrowsers @('Firefox') -BrowserInventory $script:snInventory -ApplicationCatalog $catalog -OpenPathRoot 'C:\OpenPath')
            $programs | Should -Not -Contain 'C:\Users\x\a.exe'
        }

        It "still returns the native host when no approved browser is installed" {
            $programs = @(Get-OpenPathStudentNetworkPrograms -ApprovedBrowsers @('Firefox') -BrowserInventory ([pscustomobject]@{ ExecutableIdentities = @() }) -OpenPathRoot 'C:\OpenPath')
            $programs | Should -Be @($script:snNativeHost)
        }
    }

    Context "Student egress floor apply, fail-open and drift" {
        BeforeAll {
            foreach ($name in @('Set-NetFirewallProfile', 'Get-NetFirewallProfile', 'Get-NetFirewallRule', 'Get-NetFirewallSecurityFilter')) {
                if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                    New-Item -Path "Function:\global:$name" -Value { param([Parameter(ValueFromPipeline = $true)]$InputObject, $Profile, $DefaultOutboundAction, $DisplayName, $ErrorAction) } -Force | Out-Null
                }
            }
            # On Windows the real NetSecurity cmdlets type their pipeline parameter as a
            # CimInstance, so a mock fed a pscustomobject fails binding silently (callers
            # use -ErrorAction SilentlyContinue). Strip that type only where it exists.
            function global:Get-OpenPathFirewallTestMockTypeRemoval([string]$Command, [string]$Parameter) {
                $info = Get-Command -Name $Command -ErrorAction SilentlyContinue | Select-Object -First 1
                $parameters = if ($info) { $info.Parameters } else { $null }
                if ($parameters -and $parameters.ContainsKey($Parameter) -and $parameters[$Parameter].ParameterType -ne [object]) {
                    return @{ RemoveParameterType = $Parameter }
                }
                return @{}
            }
            $script:sfaSid = 'S-1-5-21-1-2-3-1005'
            $script:sfaPrograms = @('C:\Program Files\Mozilla Firefox\firefox.exe')
        }

        It "fails open when the restricted group cannot be resolved" {
            $outcome = InModuleScope Firewall -Parameters @{ Programs = $script:sfaPrograms } {
                param($Programs)
                $events = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { throw 'OpenPath-Restricted group could not be resolved' }
                Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $events.Add("profile:$DefaultOutboundAction") }
                Mock Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound) $events.Add("remove:$RestoreDefaultOutbound") }
                Mock New-OpenPathFirewallRule { $events.Add('create') }
                $count = Set-OpenPathStudentEgressFloor -StudentPrograms $Programs
                [pscustomobject]@{ Count = $count; Events = @($events) }
            }
            $outcome.Count | Should -Be 0
            @($outcome.Events) | Should -Not -Contain 'profile:Block'
            @($outcome.Events) | Should -Not -Contain 'create'
            @($outcome.Events) | Should -Contain 'remove:True'
        }

        It "disable tears the floor down (default + audit restored) before disabling rules" {
            # Disabling the floor's non-student Allow while the default stays Block would cut
            # egress for every user, including administrators and SYSTEM.
            $events = InModuleScope Firewall {
                $events = New-Object System.Collections.Generic.List[string]
                if (-not (Get-Command -Name Disable-NetFirewallRule -ErrorAction SilentlyContinue)) {
                    New-Item -Path 'Function:\global:Disable-NetFirewallRule' -Value { param([Parameter(ValueFromPipeline = $true)]$InputObject, $ErrorAction) } -Force | Out-Null
                }
                Mock Write-OpenPathLog { }
                Mock Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound) $events.Add("floor-removed:$RestoreDefaultOutbound") }
                Mock Get-NetFirewallRule { [pscustomobject]@{ DisplayName = 'OpenPath-DNS-Block-DoH-x' } }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Disable-NetFirewallRule -Parameter InputObject
                Mock Disable-NetFirewallRule { $events.Add('rules-disabled') } @typeRemoval
                Disable-OpenPathFirewall | Out-Null
                @($events)
            }
            @($events) | Should -Be @('floor-removed:True', 'rules-disabled')
        }

        It "saves the previous outbound default before creating rules and setting Block" {
            $outcome = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $events = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Save-OpenPathEgressFloorPreviousOutbound { $events.Add('save') }
                Mock Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow { [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow' } }
                Mock Get-NetFirewallRule { @() }
                Mock Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound) $events.Add("remove:$RestoreDefaultOutbound") }
                Mock New-OpenPathFirewallRule { $events.Add('create') }
                Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $events.Add("profile:$DefaultOutboundAction") }
                $count = Set-OpenPathStudentEgressFloor -StudentPrograms $Programs
                [pscustomobject]@{ Count = $count; Events = @($events) }
            }
            $outcome.Count | Should -Be 9
            $events = @($outcome.Events)
            $events[0] | Should -Be 'save'
            @($events | Where-Object { $_ -eq 'create' }).Count | Should -Be 9
            $events[-1] | Should -Be 'profile:Block'
            @($events | Where-Object { $_ -like 'remove:*' }).Count | Should -Be 0
        }

        It "creates the replacement rules before removing the captured old floor rules" {
            $outcome = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $events = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Save-OpenPathEgressFloorPreviousOutbound { $events.Add('save') }
                Mock Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow { [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow' } }
                Mock Get-NetFirewallRule { @([pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent'; Id = 'old-rule' }) }
                Mock Remove-OpenPathFirewallRuleObjects { param($Rules) $events.Add('remove-old') }
                Mock Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound) $events.Add("remove-all:$RestoreDefaultOutbound") }
                Mock New-OpenPathFirewallRule { $events.Add('create') }
                Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $events.Add("profile:$DefaultOutboundAction") }
                $count = Set-OpenPathStudentEgressFloor -StudentPrograms $Programs
                [pscustomobject]@{ Count = $count; Events = @($events) }
            }
            $outcome.Count | Should -Be 9
            $events = @($outcome.Events)
            @($events | Where-Object { $_ -like 'remove-all:*' }).Count | Should -Be 0
            $firstCreate = [array]::IndexOf($events, 'create')
            $blockIndex = [array]::IndexOf($events, 'profile:Block')
            $removeIndex = [array]::IndexOf($events, 'remove-old')
            $firstCreate | Should -BeGreaterThan -1
            $blockIndex | Should -BeGreaterThan $firstCreate
            $removeIndex | Should -BeGreaterThan $blockIndex
        }

        It "does not set Block and latches when the effective non-student Allow precondition fails" {
            $outcome = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $events = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Save-OpenPathEgressFloorPreviousOutbound { $events.Add('save') }
                Mock Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow { [pscustomobject]@{ Holds = $false; Reason = 'nonstudent-allow-missing' } }
                Mock Get-NetFirewallRule { @() }
                Mock Set-OpenPathEgressFloorInvariantLatch { param($Reason) $events.Add("latch:$Reason") }
                Mock Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound, $ClearInvariantLatch) $events.Add("remove:$RestoreDefaultOutbound/$ClearInvariantLatch") }
                Mock New-OpenPathFirewallRule { $events.Add('create') }
                Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $events.Add("profile:$DefaultOutboundAction") }
                $count = Set-OpenPathStudentEgressFloor -StudentPrograms $Programs
                [pscustomobject]@{ Count = $count; Events = @($events) }
            }
            $outcome.Count | Should -Be 0
            $events = @($outcome.Events)
            @($events | Where-Object { $_ -eq 'profile:Block' }).Count | Should -Be 0
            $events | Should -Contain 'latch:nonstudent-allow-missing'
            $events | Should -Contain 'remove:True/False'
        }

        It "passes LocalUser, Package and Service through to New-NetFirewallRule" {
            Initialize-FirewallRuleCaptureMocks
            InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Save-OpenPathEgressFloorPreviousOutbound { }
                Mock Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow { [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow' } }
                Mock Remove-OpenPathEgressFloorRules { }
                Mock Add-OpenPathFirewallManifestRule { }
                Mock Set-NetFirewallProfile { }
                Set-OpenPathStudentEgressFloor -StudentPrograms $Programs | Out-Null
            }
            $captured = @(Get-CapturedFirewallRules)
            @($captured | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Allow-EgressFloor-NonStudent' })[0].LocalUser | Should -Be "D:(D;;CC;;;$($script:sfaSid))(A;;CC;;;WD)"
            @($captured | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Block-EgressFloor-StudentAppContainers' })[0].Package | Should -Be '*'
            @($captured | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Block-EgressFloor-WebClient-Internet' })[0].Service | Should -Be 'WebClient'
        }

        It "tears down with restore when a rule creation throws" {
            $outcome = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $events = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Save-OpenPathEgressFloorPreviousOutbound { }
                Mock Remove-OpenPathEgressFloorRules { param($RulePrefix, $RestoreDefaultOutbound) $events.Add("remove:$RestoreDefaultOutbound") }
                Mock New-OpenPathFirewallRule { throw 'The parameter is incorrect.' }
                Mock Set-NetFirewallProfile { param($Profile, $DefaultOutboundAction) $events.Add("profile:$DefaultOutboundAction") }
                $count = Set-OpenPathStudentEgressFloor -StudentPrograms $Programs
                [pscustomobject]@{ Count = $count; Events = @($events) }
            }
            $outcome.Count | Should -Be 0
            @($outcome.Events) | Should -Not -Contain 'profile:Block'
            @($outcome.Events)[-1] | Should -Be 'remove:True'
        }

        It "does not overwrite an existing pre-floor state file on upgrade" {
            $written = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $writes = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Test-Path { $true }
                Mock Set-Content { param($Path) $writes.Add([string]$Path) }
                Mock Test-OpenPathStudentEgressFloorEffectiveNonStudentAllow { [pscustomobject]@{ Holds = $true; Reason = 'effective-nonstudent-allow' } }
                Mock Remove-OpenPathEgressFloorRules { }
                Mock New-OpenPathFirewallRule { }
                Mock Set-NetFirewallProfile { }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Set-OpenPathStudentEgressFloor -StudentPrograms $Programs | Out-Null
                @($writes)
            }
            @($written | Where-Object { $_ -like '*egress-floor-prev-outbound.json' }).Count | Should -Be 0
        }

        It "reports drift when a profile default is Allow" {
            $drift = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $expected = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $Sid -StudentPrograms $Programs)
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Allow' } }
                Mock Get-NetFirewallRule { $expected | ForEach-Object { [pscustomobject]@{ DisplayName = $_.DisplayName } } }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = "D:(D;;CC;;;$Sid)(A;;CC;;;WD)" } } @typeRemoval
                Test-OpenPathStudentEgressFloorDrift -StudentPrograms $Programs
            }
            $drift.Drifted | Should -BeTrue
            $drift.Reason | Should -Be 'default-outbound-not-block'
        }

        It "reports drift when a student program rule is missing" {
            $drift = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $expected = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $Sid -StudentPrograms $Programs)
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { $expected | Where-Object { $_.DisplayName -notlike '*-Student-*' } | ForEach-Object { [pscustomobject]@{ DisplayName = $_.DisplayName } } }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = "D:(D;;CC;;;$Sid)(A;;CC;;;WD)" } } @typeRemoval
                Test-OpenPathStudentEgressFloorDrift -StudentPrograms $Programs
            }
            $drift.Drifted | Should -BeTrue
            $drift.Reason | Should -Be 'rule-set-mismatch'
        }

        It "reports no drift when the installed set equals the expected set" {
            $drift = InModuleScope Firewall -Parameters @{ Sid = $script:sfaSid; Programs = $script:sfaPrograms } {
                param($Sid, $Programs)
                $expected = @(Get-OpenPathStudentEgressFloorRules -RestrictedSid $Sid -StudentPrograms $Programs)
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { $expected | ForEach-Object { [pscustomobject]@{ DisplayName = $_.DisplayName } } }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = "D:(D;;CC;;;$Sid)(A;;CC;;;WD)" } } @typeRemoval
                Test-OpenPathStudentEgressFloorDrift -StudentPrograms $Programs
            }
            $drift.Drifted | Should -BeFalse
        }

        It "reports no drift when the group is unresolvable and no floor is installed" {
            $drift = InModuleScope Firewall {
                Mock Resolve-OpenPathEgressFloorRestrictedSid { throw 'missing' }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Allow' } }
                Mock Get-NetFirewallRule { @() }
                Test-OpenPathStudentEgressFloorDrift -StudentPrograms @()
            }
            $drift.Drifted | Should -BeFalse
            $drift.Reason | Should -Be 'restricted-group-unresolved'
        }
    }

    Context "Student egress floor invariant and latch" {
        BeforeAll {
            foreach ($name in @('Set-NetFirewallProfile', 'Get-NetFirewallProfile', 'Get-NetFirewallRule', 'Get-NetFirewallSecurityFilter')) {
                if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                    New-Item -Path "Function:\global:$name" -Value { param([Parameter(ValueFromPipeline = $true)]$InputObject, $Profile, $DefaultOutboundAction, $DisplayName, $ErrorAction) } -Force | Out-Null
                }
            }
            # Real NetSecurity cmdlets type their pipeline parameter as a CimInstance; strip
            # that type from the mock so a pscustomobject binds (callers use SilentlyContinue).
            function global:Get-OpenPathFirewallTestMockTypeRemoval([string]$Command, [string]$Parameter) {
                $info = Get-Command -Name $Command -ErrorAction SilentlyContinue | Select-Object -First 1
                $parameters = if ($info) { $info.Parameters } else { $null }
                if ($parameters -and $parameters.ContainsKey($Parameter) -and $parameters[$Parameter].ParameterType -ne [object]) {
                    return @{ RemoveParameterType = $Parameter }
                }
                return @{}
            }
            $script:invSid = 'S-1-5-21-1-2-3-1005'
            $script:invLocalUser = "D:(D;;CC;;;$($script:invSid))(A;;CC;;;WD)"
            $script:invPrograms = @('C:\Program Files\Mozilla Firefox\firefox.exe')
        }

        It "fails the invariant when the NonStudent rule is disabled while a profile is Block" {
            $rule = [pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent'; Enabled = $false; Action = 'Allow'; Direction = 'Outbound'; Profile = 'Any' }
            $state = InModuleScope Firewall -Parameters @{ Sid = $script:invSid; Rule = $rule; LocalUser = $script:invLocalUser } {
                param($Sid, $Rule, $LocalUser)
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { $Rule }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = "D:(D;;CC;;;$Sid)(A;;CC;;;WD)" } } @typeRemoval
                Test-OpenPathStudentEgressFloorInvariant
            }
            $state.Holds | Should -BeFalse
            $state.Reason | Should -Be 'nonstudent-allow-disabled'
        }

        It "fails the invariant when the NonStudent rule is not Allow" {
            $rule = [pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent'; Enabled = $true; Action = 'Block'; Direction = 'Outbound'; Profile = 'Any' }
            $state = InModuleScope Firewall -Parameters @{ Sid = $script:invSid; Rule = $rule; LocalUser = $script:invLocalUser } {
                param($Sid, $Rule, $LocalUser)
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { $Rule }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = "D:(D;;CC;;;$Sid)(A;;CC;;;WD)" } } @typeRemoval
                Test-OpenPathStudentEgressFloorInvariant
            }
            $state.Holds | Should -BeFalse
            $state.Reason | Should -Be 'nonstudent-allow-action-not-allow'
        }

        It "fails the invariant when the NonStudent rule has the wrong LocalUser" {
            $rule = [pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent'; Enabled = $true; Action = 'Allow'; Direction = 'Outbound'; Profile = 'Any' }
            $state = InModuleScope Firewall -Parameters @{ Sid = $script:invSid; Rule = $rule; LocalUser = $script:invLocalUser } {
                param($Sid, $Rule, $LocalUser)
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { $Rule }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = 'D:(D;;CC;;;S-1-5-21-9-9-9)(A;;CC;;;WD)' } } @typeRemoval
                Test-OpenPathStudentEgressFloorInvariant
            }
            $state.Holds | Should -BeFalse
            $state.Reason | Should -Be 'nonstudent-scope-mismatch'
        }

        It "holds when no governed profile is at Block, regardless of the rules" {
            $state = InModuleScope Firewall {
                Mock Write-OpenPathLog { }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Allow' } }
                Mock Get-NetFirewallRule { throw 'the rule store must not be read when no profile is at Block' }
                Test-OpenPathStudentEgressFloorInvariant
            }
            $state.Holds | Should -BeTrue
            $state.Reason | Should -Be 'no-governed-profile-blocked'
        }

        It "holds when a profile is at Block and the effective NonStudent rule is complete" {
            $rule = [pscustomobject]@{ DisplayName = 'OpenPath-DNS-Allow-EgressFloor-NonStudent'; Enabled = $true; Action = 'Allow'; Direction = 'Outbound'; Profile = 'Any' }
            $state = InModuleScope Firewall -Parameters @{ Sid = $script:invSid; Rule = $rule; LocalUser = $script:invLocalUser } {
                param($Sid, $Rule, $LocalUser)
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { $Rule }
                $typeRemoval = Get-OpenPathFirewallTestMockTypeRemoval -Command Get-NetFirewallSecurityFilter -Parameter AssociatedNetFirewallRule
                Mock Get-NetFirewallSecurityFilter { [pscustomobject]@{ LocalUser = "D:(D;;CC;;;$Sid)(A;;CC;;;WD)" } } @typeRemoval
                Test-OpenPathStudentEgressFloorInvariant
            }
            $state.Holds | Should -BeTrue
            $state.Reason | Should -Be 'effective-nonstudent-allow'
        }

        It "fails the invariant when the NonStudent rule is missing" {
            $state = InModuleScope Firewall -Parameters @{ Sid = $script:invSid } {
                param($Sid)
                Mock Write-OpenPathLog { }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock Get-NetFirewallProfile { [pscustomobject]@{ DefaultOutboundAction = 'Block' } }
                Mock Get-NetFirewallRule { @() }
                Test-OpenPathStudentEgressFloorInvariant
            }
            $state.Holds | Should -BeFalse
            $state.Reason | Should -Be 'nonstudent-allow-missing'
        }

        It "writes, reads and clears a culture-invariant latch" {
            $latchPath = Join-Path $TestDrive 'egress-floor-invariant-latch.json'
            $outcome = InModuleScope Firewall -Parameters @{ LatchPath = $latchPath } {
                param($LatchPath)
                Mock Write-OpenPathLog { }
                Mock Get-OpenPathEgressFloorInvariantLatchPath { $LatchPath }
                Set-OpenPathEgressFloorInvariantLatch -Reason 'nonstudent-allow-disabled'
                $read = Read-OpenPathEgressFloorInvariantLatch
                $rawText = Get-Content -LiteralPath $LatchPath -Raw
                $raw = $rawText | ConvertFrom-Json
                Clear-OpenPathEgressFloorInvariantLatch
                [pscustomobject]@{ Read = $read; RawText = $rawText; Raw = $raw; Exists = (Test-Path -LiteralPath $LatchPath) }
            }
            $outcome.Read.Reason | Should -Be 'nonstudent-allow-disabled'
            $outcome.Read.CreatedAtUtc | Should -Not -BeNullOrEmpty
            $outcome.RawText | Should -Match 'createdAtUtc"\s*:\s*"\d{4}-\d{2}-\d{2}T'
            $outcome.Exists | Should -BeFalse
        }

        It "does not apply the floor while the invariant latch exists" {
            $latchPath = Join-Path $TestDrive 'egress-floor-invariant-latch.json'
            @{ reason = 'nonstudent-allow-disabled'; createdAtUtc = [DateTimeOffset]::UtcNow.ToString('o') } |
                ConvertTo-Json | Set-Content -LiteralPath $latchPath -Encoding UTF8
            $outcome = InModuleScope Firewall -Parameters @{ Sid = $script:invSid; Programs = $script:invPrograms; LatchPath = $latchPath } {
                param($Sid, $Programs, $LatchPath)
                Mock Write-OpenPathLog { }
                Mock Get-OpenPathEgressFloorInvariantLatchPath { $LatchPath }
                Mock Resolve-OpenPathEgressFloorRestrictedSid { $Sid }
                Mock New-OpenPathFirewallRule { throw 'must not create rules while latched' }
                Mock Set-NetFirewallProfile { throw 'must not set Block while latched' }
                Set-OpenPathStudentEgressFloor -StudentPrograms $Programs
            }
            $outcome | Should -Be 0
        }
    }

    Context "Egress floor blocked-connection diagnostics" {
        BeforeAll {
            if (-not (Get-Command -Name Get-WinEvent -ErrorAction SilentlyContinue)) {
                New-Item -Path 'Function:\global:Get-WinEvent' -Value { param($FilterHashtable, $ErrorAction) } -Force | Out-Null
            }
            function script:New-WfpEvent([string]$App, [string]$Dest, [string]$Port, [string]$Direction = '%%14593', [datetime]$Time = (Get-Date)) {
                $xml = "<Event><EventData><Data Name='ProcessID'>42</Data><Data Name='Application'>$App</Data><Data Name='Direction'>$Direction</Data><Data Name='DestAddress'>$Dest</Data><Data Name='DestPort'>$Port</Data><Data Name='Protocol'>6</Data></EventData></Event>"
                $event = [pscustomobject]@{ Id = 5157; TimeCreated = $Time }
                $event | Add-Member -MemberType ScriptMethod -Name ToXml -Value ([scriptblock]::Create("'$($xml.Replace("'", "''"))'"))
                return $event
            }
        }

        It "reads the numeric audit setting from auditpol /backup rows by GUID, not localized text" {
            $value = InModuleScope Firewall {
                ConvertFrom-OpenPathAuditPolCsv -SubcategoryGuid '{0CCE9226-69AE-11D9-BED3-505054503030}' -Lines @(
                    'Nombre de equipo,Destino de directiva,Subcategoria,GUID de subcategoria,Configuracion de inclusion,Configuracion de exclusion,Valor de configuracion',
                    'PC-AULA,Sistema,Controlador IPsec,{0CCE9213-69AE-11D9-BED3-505054503030},Sin auditoria,,0',
                    'PC-AULA,Sistema,Conexion, de Plataforma de filtrado,{0cce9226-69ae-11d9-bed3-505054503030},Aciertos y errores,,3',
                    'PC-AULA,,Option:CrashOnAuditFail,,Deshabilitado,,0'
                )
            }
            $value | Should -Be 3
        }

        It "returns null for auditpol /get /r output, which has no numeric setting column" {
            $value = InModuleScope Firewall {
                ConvertFrom-OpenPathAuditPolCsv -SubcategoryGuid '{0CCE9226-69AE-11D9-BED3-505054503030}' -Lines @(
                    'Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting',
                    '',
                    'PC,System,Filtering Platform Connection,{0CCE9226-69AE-11D9-BED3-505054503030},No Auditing,'
                )
            }
            $value | Should -BeNullOrEmpty
        }

        It "records and restores the previous audit setting" {
            $calls = InModuleScope Firewall -Parameters @{ StatePath = (Join-Path $TestDrive 'egress-floor-audit-prev.json') } {
                param($StatePath)
                $seen = New-Object System.Collections.Generic.List[string]
                Mock Write-OpenPathLog { }
                Mock Get-OpenPathEgressFloorAuditStatePath { $StatePath }
                Mock Get-OpenPathAuditPolBackupLines {
                    $seen.Add('backup')
                    return @('h1,h2,h3,h4,h5,h6,h7', 'PC,System,FPC,{0CCE9226-69AE-11D9-BED3-505054503030},Success,,1')
                }
                Mock Invoke-OpenPathAuditPol {
                    param([string[]]$Arguments)
                    $seen.Add(($Arguments -join ' '))
                    return @()
                }
                Enable-OpenPathEgressFloorAudit
                Enable-OpenPathEgressFloorAudit
                $recorded = Test-Path $StatePath
                Disable-OpenPathEgressFloorAudit
                [pscustomobject]@{ Calls = $seen.ToArray(); Recorded = $recorded; Remaining = (Test-Path $StatePath) }
            }
            $calls.Recorded | Should -BeTrue
            $calls.Remaining | Should -BeFalse
            @($calls.Calls | Where-Object { $_ -eq 'backup' }).Count | Should -Be 1
            @($calls.Calls | Where-Object { $_ -like '/set */success:enable /failure:enable' }).Count | Should -Be 2
            @($calls.Calls)[-1] | Should -BeLike '/set /subcategory:{0CCE9226-69AE-11D9-BED3-505054503030} /success:enable /failure:disable'
        }

        It "reads auditpol /backup output from a temporary file and removes it" {
            $result = InModuleScope Firewall {
                $script:backupFile = $null
                Mock Invoke-OpenPathAuditPol {
                    param([string[]]$Arguments)
                    $script:backupFile = $Arguments[1].Substring('/file:'.Length)
                    Set-Content -LiteralPath $script:backupFile -Value @('h1,h2,h3,h4,h5,h6,h7', 'PC,System,FPC,{0CCE9226-69AE-11D9-BED3-505054503030},X,,2')
                    return @()
                }
                $lines = @(Get-OpenPathAuditPolBackupLines)
                [pscustomobject]@{ Lines = $lines; FileLeft = (Test-Path -LiteralPath $script:backupFile) }
            }
            @($result.Lines).Count | Should -Be 2
            $result.FileLeft | Should -BeFalse
        }

        It "groups 5157 outbound events by application and destination" {
            $result = InModuleScope Firewall -Parameters @{ Events = @(
                    (New-WfpEvent '\device\harddiskvolume3\windows\system32\curl.exe' '1.1.1.1' '443'),
                    (New-WfpEvent '\device\harddiskvolume3\windows\system32\curl.exe' '1.1.1.1' '443'),
                    (New-WfpEvent '\device\harddiskvolume3\program files\filezilla ftp client\filezilla.exe' '203.0.113.7' '21'),
                    (New-WfpEvent '\device\harddiskvolume3\windows\system32\curl.exe' '127.0.0.1' '80'),
                    (New-WfpEvent '\device\harddiskvolume3\windows\system32\svchost.exe' '203.0.113.9' '80' '%%14592')
                ) } {
                param($Events)
                Mock Get-WinEvent { $Events }
                @(Get-OpenPathEgressFloorBlockedConnections -Since (Get-Date).AddHours(-1))
            }
            $result.Count | Should -Be 2
            $curl = @($result | Where-Object { $_.Application -like '*curl.exe' })[0]
            $curl.Count | Should -Be 2
            $curl.DestAddress | Should -Be '1.1.1.1'
            @($result | Where-Object { $_.DestAddress -eq '127.0.0.1' }).Count | Should -Be 0
            @($result | Where-Object { $_.Application -like '*svchost.exe' }).Count | Should -Be 0
        }

        It "egress-report prints one line per application" {
            $lines = InModuleScope Firewall {
                $connections = @(
                    [pscustomobject]@{ Application = 'C:\a\curl.exe'; DestAddress = '1.1.1.1'; DestPort = '443'; Protocol = '6'; Count = 2; LastSeen = (Get-Date) },
                    [pscustomobject]@{ Application = 'C:\a\curl.exe'; DestAddress = '8.8.8.8'; DestPort = '443'; Protocol = '6'; Count = 1; LastSeen = (Get-Date) },
                    [pscustomobject]@{ Application = 'C:\b\filezilla.exe'; DestAddress = '203.0.113.7'; DestPort = '21'; Protocol = '6'; Count = 4; LastSeen = (Get-Date) }
                )
                @(Format-OpenPathEgressFloorReport -Connections $connections)
            }
            $lines.Count | Should -Be 2
            $lines[0] | Should -Match '^C:\\b\\filezilla\.exe: 4 blocked'
            $lines[1] | Should -Match '^C:\\a\\curl\.exe: 3 blocked .*1\.1\.1\.1:443.*8\.8\.8\.8:443'
        }

        It "reports no blocked connections in one line" {
            $lines = InModuleScope Firewall { @(Format-OpenPathEgressFloorReport -Connections @()) }
            $lines | Should -Be @('No blocked outbound connections recorded.')
        }
    }
}

Describe "Get-FirewallStatus single rule counting" {
    It "Counts a single rule object in every status field" {
        InModuleScope Firewall {
            Mock Get-NetFirewallRule {
                [pscustomobject]@{
                    DisplayName = 'OpenPath-DNS-Allow-Loopback-TCP'
                    Enabled     = $true
                    Action      = 'Allow'
                }
            }
            Mock Test-FirewallActive { $true }

            $status = Get-FirewallStatus

            $status.TotalRules | Should -Be 1
            $status.EnabledRules | Should -Be 1
            $status.BlockRules | Should -Be 0
            $status.AllowRules | Should -Be 1
        }
    }

    It "Counts only enabled rules when Enabled carries a real enum value" {
        if (-not ('OpenPathTestFirewallEnabled' -as [type])) {
            Add-Type -TypeDefinition 'public enum OpenPathTestFirewallEnabled { True = 1, False = 2 }'
        }
        $enabledValue = [OpenPathTestFirewallEnabled]::True
        $disabledValue = [OpenPathTestFirewallEnabled]::False
        InModuleScope Firewall -Parameters @{ EnabledValue = $enabledValue; DisabledValue = $disabledValue } {
            param($EnabledValue, $DisabledValue)
            Mock Get-NetFirewallRule {
                @(
                    [pscustomobject]@{
                        DisplayName = 'OpenPath-DNS-Allow-A'
                        Enabled     = $EnabledValue
                        Action      = 'Allow'
                    },
                    [pscustomobject]@{
                        DisplayName = 'OpenPath-DNS-Allow-B'
                        Enabled     = $DisabledValue
                        Action      = 'Allow'
                    }
                )
            }
            Mock Test-FirewallActive { $false }

            $status = Get-FirewallStatus

            $status.TotalRules | Should -Be 2
            $status.EnabledRules | Should -Be 1
        }
    }
}
