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

        It "Repairs both zeroed autoconfig files and logs a WARN naming each repaired file" {
            [System.IO.File]::WriteAllBytes($script:AutoconfigPath, [byte[]]::new(134))
            [System.IO.File]::WriteAllBytes($script:MozillaCfgPath, [byte[]]::new(572))
            $content = Browser.FirefoxConfig\New-OpenPathFirefoxNetworkAutoconfigContent
            $expectedAutoconfig = [System.Text.UTF8Encoding]::new($false).GetBytes($content.AutoconfigJs)
            $expectedMozillaCfg = [System.Text.UTF8Encoding]::new($false).GetBytes($content.MozillaCfg)

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue

            [System.IO.File]::ReadAllBytes($script:AutoconfigPath) | Should -Be $expectedAutoconfig
            [System.IO.File]::ReadAllBytes($script:MozillaCfgPath) | Should -Be $expectedMozillaCfg
            Should -Invoke Write-OpenPathLog -ModuleName Browser.FirefoxConfig -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'WARN' -and $Message -like '*autoconfig.js*'
            }
            Should -Invoke Write-OpenPathLog -ModuleName Browser.FirefoxConfig -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'WARN' -and $Message -like '*mozilla.cfg*'
            }

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse
        }

        It "Repairs only the zeroed file when the other is current and managed: <Name>" -ForEach @(
            @{ Name = 'autoconfig.js' }
            @{ Name = 'mozilla.cfg' }
        ) {
            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue
            $targetPath = if ($Name -eq 'autoconfig.js') { $script:AutoconfigPath } else { $script:MozillaCfgPath }
            $expected = [System.IO.File]::ReadAllBytes($targetPath)
            [System.IO.File]::WriteAllBytes($targetPath, [byte[]]::new($expected.Length))

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue

            [System.IO.File]::ReadAllBytes($targetPath) | Should -Be $expected
            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse
        }

        It "Repairs a zero-length autoconfig file" {
            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue
            $expected = [System.IO.File]::ReadAllBytes($script:AutoconfigPath)
            [System.IO.File]::WriteAllBytes($script:AutoconfigPath, [byte[]]::new(0))

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue

            [System.IO.File]::ReadAllBytes($script:AutoconfigPath) | Should -Be $expected
            Should -Invoke Write-OpenPathLog -ModuleName Browser.FirefoxConfig -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'WARN' -and $Message -like '*autoconfig.js*'
            }
        }

        It "Leaves a zeroed file untouched when the other is a vendor file with content: zeroed <Zeroed>" -ForEach @(
            @{ Zeroed = 'autoconfig.js' }
            @{ Zeroed = 'mozilla.cfg' }
        ) {
            $zeroedPath = if ($Zeroed -eq 'autoconfig.js') { $script:AutoconfigPath } else { $script:MozillaCfgPath }
            $vendorPath = if ($Zeroed -eq 'autoconfig.js') { $script:MozillaCfgPath } else { $script:AutoconfigPath }
            [System.IO.File]::WriteAllBytes($zeroedPath, [byte[]]::new(134))
            [System.IO.File]::WriteAllText($vendorPath, '// vendor config')
            $zeroedBefore = [System.IO.File]::ReadAllBytes($zeroedPath)
            $vendorBefore = [System.IO.File]::ReadAllBytes($vendorPath)

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse

            [System.IO.File]::ReadAllBytes($zeroedPath) | Should -Be $zeroedBefore
            [System.IO.File]::ReadAllBytes($vendorPath) | Should -Be $vendorBefore
        }

        It "Treats a whitespace-only file as third-party content" {
            [System.IO.File]::WriteAllText($script:MozillaCfgPath, "   `r`n")
            $vendorBefore = [System.IO.File]::ReadAllBytes($script:MozillaCfgPath)

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse

            [System.IO.File]::ReadAllBytes($script:MozillaCfgPath) | Should -Be $vendorBefore
            Test-Path $script:AutoconfigPath | Should -BeFalse
        }

        It "Removes zeroed autoconfig files" {
            [System.IO.File]::WriteAllBytes($script:AutoconfigPath, [byte[]]::new(134))
            [System.IO.File]::WriteAllBytes($script:MozillaCfgPath, [byte[]]::new(572))

            Browser.FirefoxConfig\Remove-OpenPathFirefoxNetworkAutoconfig

            Test-Path $script:AutoconfigPath | Should -BeFalse
            Test-Path $script:MozillaCfgPath | Should -BeFalse
        }

        It "Removes a zeroed file and keeps a vendor file with content" {
            [System.IO.File]::WriteAllBytes($script:AutoconfigPath, [byte[]]::new(134))
            [System.IO.File]::WriteAllText($script:MozillaCfgPath, '// vendor config')
            $vendorBefore = [System.IO.File]::ReadAllBytes($script:MozillaCfgPath)

            Browser.FirefoxConfig\Remove-OpenPathFirefoxNetworkAutoconfig

            Test-Path $script:AutoconfigPath | Should -BeFalse
            [System.IO.File]::ReadAllBytes($script:MozillaCfgPath) | Should -Be $vendorBefore
        }

        It "Upgrades an existing OpenPath-marked mozilla.cfg lacking remote-control locks in place" {
            $preHardeningCfg = @(
                '// OpenPath managed Firefox network hardening'
                '// Force direct connections: a user-set manual HTTP/SOCKS proxy at an IP literal would bypass DNS filtering.'
                'lockPref("network.proxy.type", 0);'
                'lockPref("network.trr.mode", 5);'
                'lockPref("network.proxy.autoconfig_url", "");'
            ) -join "`n"
            $preHardeningAutoconfig = @(
                '// OpenPath managed Firefox network hardening'
                'pref("general.config.filename", "mozilla.cfg");'
                'pref("general.config.obscure_value", 0);'
            ) -join "`n"
            [System.IO.File]::WriteAllText($script:MozillaCfgPath, $preHardeningCfg, (New-Object System.Text.UTF8Encoding($false)))
            [System.IO.File]::WriteAllText($script:AutoconfigPath, $preHardeningAutoconfig, (New-Object System.Text.UTF8Encoding($false)))

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeTrue

            $upgraded = [System.IO.File]::ReadAllText($script:MozillaCfgPath)
            $upgraded | Should -Match 'lockPref\("network\.proxy\.type", 0\);'
            $upgraded | Should -Match 'lockPref\("remote\.policy\.disabled", true\);'
            $upgraded | Should -Match 'lockPref\("remote\.active-protocols", 0\);'
            $upgraded | Should -Match 'lockPref\("devtools\.debugger\.remote-enabled", false\);'
            $upgraded | Should -Match 'lockPref\("devtools\.chrome\.enabled", false\);'

            Browser.FirefoxConfig\Sync-OpenPathFirefoxNetworkAutoconfig | Should -BeFalse
        }
    }

    Context "Remote control hardening" {
        It "Locks all four remote-control prefs in exact order and values while keeping DevTools available" {
            $content = Browser.FirefoxConfig\New-OpenPathFirefoxNetworkAutoconfigContent

            $remoteLines = @($content.MozillaCfg -split "`r?`n" | Where-Object {
                    $_ -match 'lockPref\("(remote\.policy\.disabled|remote\.active-protocols|devtools\.debugger\.remote-enabled|devtools\.chrome\.enabled)"'
                })

            $remoteLines | Should -Be @(
                'lockPref("remote.policy.disabled", true);',
                'lockPref("remote.active-protocols", 0);',
                'lockPref("devtools.debugger.remote-enabled", false);',
                'lockPref("devtools.chrome.enabled", false);'
            )
            $content.MozillaCfg | Should -Not -Match 'devtools\.policy\.disabled'
            $content.MozillaCfg | Should -Not -Match 'DisableDeveloperTools'
        }
    }
}
