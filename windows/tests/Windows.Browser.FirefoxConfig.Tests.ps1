BeforeAll {
    Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

    $modulePath = Join-Path $PSScriptRoot ".." "lib"
    Import-Module "$modulePath\Browser.FirefoxConfig.psm1" -Force -Global -ErrorAction Stop
}

Describe "Firefox network autoconfig" {
    Context "New-OpenPathFirefoxNetworkAutoconfigContent" {
        It "Locks DoH and DNS prefetch without using Firefox enterprise DNSOverHTTPS policy" {
            $content = Browser.FirefoxConfig\New-OpenPathFirefoxNetworkAutoconfigContent

            $content.AutoconfigJs | Should -Match 'general\.config\.filename'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.proxy\.type", 0\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.trr\.mode", 5\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.trr\.uri", ""\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.dns\.disablePrefetch", true\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.dnsCacheExpiration", 0\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.dnsCacheExpirationGracePeriod", 0\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.dns\.refresh_negative_addr_on_use", true\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.dnsNegativeCacheExpiration", 0\)'
            $content.MozillaCfg | Should -Match 'lockPref\("network\.dnsNegativeCacheExpirationGracePeriod", 0\)'
            $content.MozillaCfg | Should -Not -Match 'DNSOverHTTPS'
        }
    }

    Context "New-OpenPathFirefoxNetworkAutoconfigContent user.js hardening" {
        BeforeAll {
            $script:ExpectedDomains = @(
                'accounts-static.cdn.mozilla.net', 'accounts.firefox.com', 'addons.cdn.mozilla.net',
                'addons.mozilla.org', 'api.accounts.firefox.com', 'content.cdn.mozilla.net',
                'discovery.addons.mozilla.org', 'install.mozilla.org', 'oauth.accounts.firefox.com',
                'profile.accounts.firefox.com', 'support.mozilla.org', 'sync.services.mozilla.com'
            ) -join ','
        }

        It "Locks the four user.js override prefs with exact values, in order" {
            $content = Browser.FirefoxConfig\New-OpenPathFirefoxNetworkAutoconfigContent

            $lines = @($content.MozillaCfg -split "`r?`n" | Where-Object {
                    $_ -match 'restrictedDomains|forceResolve|localDomains|autoconfig_url'
                })

            $lines | Should -Be @(
                "lockPref(`"extensions.webextensions.restrictedDomains`", `"$script:ExpectedDomains`");",
                'lockPref("network.dns.forceResolve", "");',
                'lockPref("network.dns.localDomains", "");',
                'lockPref("network.proxy.autoconfig_url", "");'
            )
        }

        It "Reads restrictedDomains from the browser policy spec" {
            Mock Get-OpenPathBrowserPolicySpec -ModuleName Browser.FirefoxConfig {
                [PSCustomObject]@{ firefox = [PSCustomObject]@{ restrictedDomains = @('one.example', 'two.example') } }
            }

            $content = Browser.FirefoxConfig\New-OpenPathFirefoxNetworkAutoconfigContent

            $content.MozillaCfg | Should -Match 'lockPref\("extensions\.webextensions\.restrictedDomains", "one\.example,two\.example"\);'
        }

        It "Falls back to the canonical list when the spec <Case>" -ForEach @(
            @{ Case = 'lacks the key'; Spec = { [PSCustomObject]@{ firefox = [PSCustomObject]@{} } } }
            @{ Case = 'cannot be loaded'; Spec = { throw 'Browser policy spec not found' } }
        ) {
            Mock Get-OpenPathBrowserPolicySpec -ModuleName Browser.FirefoxConfig $Spec

            $content = Browser.FirefoxConfig\New-OpenPathFirefoxNetworkAutoconfigContent

            $content.MozillaCfg | Should -Match ([regex]::Escape("lockPref(`"extensions.webextensions.restrictedDomains`", `"$script:ExpectedDomains`");"))
        }
    }

    Context "Sync-OpenPathFirefoxNetworkAutoconfig" {
        BeforeEach {
            $script:FirefoxDir = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path (Join-Path $script:FirefoxDir 'defaults') 'pref') -Force | Out-Null
            $script:AutoconfigPath = Join-Path (Join-Path (Join-Path $script:FirefoxDir 'defaults') 'pref') 'autoconfig.js'
            $script:MozillaCfgPath = Join-Path $script:FirefoxDir 'mozilla.cfg'
            $script:OldWriteTime = [datetime]::new(2000, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)

            $dir = $script:FirefoxDir
            Mock Get-OpenPathFirefoxInstallDirectories -ModuleName Browser.FirefoxConfig { $dir }.GetNewClosure()
            Mock Write-OpenPathLog -ModuleName Browser.FirefoxConfig { }
        }

        It "Does not rewrite files that already match byte for byte" {
            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue
            foreach ($path in @($script:AutoconfigPath, $script:MozillaCfgPath)) {
                [System.IO.File]::SetLastWriteTimeUtc($path, $script:OldWriteTime)
            }

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse

            [System.IO.File]::GetLastWriteTimeUtc($script:AutoconfigPath) | Should -Be $script:OldWriteTime
            [System.IO.File]::GetLastWriteTimeUtc($script:MozillaCfgPath) | Should -Be $script:OldWriteTime
        }

        It "Rewrites a managed file whose bytes differ only by a BOM" {
            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Out-Null
            $expected = [System.IO.File]::ReadAllBytes($script:MozillaCfgPath)
            [System.IO.File]::WriteAllBytes($script:MozillaCfgPath, [byte[]](@(0xEF, 0xBB, 0xBF) + $expected))

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue

            [System.IO.File]::ReadAllBytes($script:MozillaCfgPath) | Should -Be $expected
        }

        It "Never overwrites a file without the OpenPath marker" {
            [System.IO.File]::WriteAllText($script:MozillaCfgPath, '// vendor config')

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse

            [System.IO.File]::ReadAllText($script:MozillaCfgPath) | Should -Be '// vendor config'
            Test-Path $script:AutoconfigPath | Should -BeFalse
        }
    }
}
