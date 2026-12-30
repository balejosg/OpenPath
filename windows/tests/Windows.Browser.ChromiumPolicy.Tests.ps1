# OpenPath Windows browser Chromium policy tests

Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force
$modulePath = Join-Path $PSScriptRoot "..\lib"
Import-Module "$modulePath\Browser.psm1" -Force -Global -ErrorAction Stop

Describe "Browser Module - Chromium Policy" {
    BeforeAll {
        $browserModulePath = Join-Path (Join-Path $PSScriptRoot "..\lib") "Browser.psm1"
        Import-Module $browserModulePath -Force -Global -ErrorAction Stop
    }

    Context "Set-ChromePolicy" {
        It "Does not throw with empty blocked paths" -Skip:(($env:OS -ne 'Windows_NT') -or -not (Test-IsAdmin)) {
            { Set-ChromePolicy -BlockedPaths @() } | Should -Not -Throw
        }

        It "Reads Chromium defaults from the shared contract fixture" {
            $contract = Get-ContractFixtureJson -FileName 'browser-chromium-policy.json'
            $contract.defaultSearchProviderName | Should -Be 'DuckDuckGo'
            $contract.defaultSearchProviderSearchURL | Should -Be 'https://duckduckgo.com/?q={searchTerms}'
            $contract.dnsOverHttpsMode | Should -Be 'off'
        }

        Context "through the local GPO policy store" {
            BeforeEach {
                $script:listCalls = @()
                $script:valueCalls = @()
                $script:logCalls = @()
                $script:removedLegacyValues = @()
                $script:legacyOwner = 'None'
                $script:forcelistValues = @()
                $script:listResultOverride = $null
                $script:valueResultOverride = $null

                Mock Get-OpenPathLegacyChromiumForcelistEntries { @($script:forcelistValues | Where-Object { $_ -match '/api/extensions/chromium/updates\.xml' }) } -ModuleName Browser
                Mock Sync-OpenPathManagedPolicyList {
                    param([string]$Key, [string[]]$Values, [object]$PrecomputedOwner, [switch]$PruneUnownedRegistryValues)
                    $script:listCalls += [PSCustomObject]@{ Key = $Key; Values = @($Values); PrecomputedOwner = $PrecomputedOwner; Prune = [bool]$PruneUnownedRegistryValues }
                    if ($script:listResultOverride) { return (& $script:listResultOverride $Key) }
                    return [PSCustomObject]@{ Applied = $true; Changed = $true; Owner = 'None'; GpoName = ''; FailureCode = '' }
                } -ModuleName Browser
                Mock Set-OpenPathManagedPolicyValue {
                    param([string]$Key, [string]$ValueName, [string]$Type, $Value)
                    $script:valueCalls += [PSCustomObject]@{ Key = $Key; ValueName = $ValueName; Type = $Type; Value = $Value }
                    if ($script:valueResultOverride) { return (& $script:valueResultOverride $Key $ValueName) }
                    return [PSCustomObject]@{ Applied = $true; Changed = $true; Owner = 'None'; GpoName = ''; FailureCode = '' }
                } -ModuleName Browser
                Mock Get-OpenPathPolicyValueOwner {
                    [PSCustomObject]@{ Owner = $script:legacyOwner; GpoName = ''; Evidence = @() }
                } -ModuleName Browser
                Mock Remove-OpenPathManagedPolicyList { [PSCustomObject]@{ Removed = $true; FailureCode = '' } } -ModuleName Browser
                Mock Remove-OpenPathManagedPolicyValue { [PSCustomObject]@{ Removed = $true; FailureCode = '' } } -ModuleName Browser
                Mock Test-Path { $true } -ModuleName Browser
                Mock Get-ItemProperty {
                    [PSCustomObject]@{ '1' = 'old-a'; '2' = 'old-b'; 'Note' = 'keep'; PSPath = 'x' }
                } -ModuleName Browser
                Mock Remove-ItemProperty {
                    param([string]$Path, [string]$LiteralPath, [string]$Name)
                    $script:removedLegacyValues += [PSCustomObject]@{ Path = "$Path$LiteralPath"; Name = $Name }
                } -ModuleName Browser
                Mock Set-ItemProperty { throw 'Set-ItemProperty must not be used for Chromium policies' } -ModuleName Browser
                Mock New-Item { throw 'New-Item must not be used for Chromium policies' } -ModuleName Browser
                Mock Remove-Item { throw 'Remove-Item must not be used for Chromium policies' } -ModuleName Browser
                Mock Write-OpenPathLog {
                    param([string]$Message, [string]$Level)
                    $script:logCalls += [PSCustomObject]@{ Message = $Message; Level = $Level }
                } -ModuleName Browser
            }

            It "Blocklist goes through Sync list for Chrome and Edge" {
                $result = Set-ChromePolicy -BlockedPaths @('https://openpath.example.invalid/a/*', '', 'https://openpath.example.invalid/b/*')
                $result | Should -BeTrue

                $spec = Get-ContractFixtureJson -FileName 'browser-chromium-policy.json'
                $expected = @('https://openpath.example.invalid/a/*', 'https://openpath.example.invalid/b/*', [string]$spec.googleSearchBlock)
                foreach ($block in @($spec.googleGameBlocks)) { if ($block) { $expected += [string]$block } }

                $blocklistCalls = @($script:listCalls | Where-Object { $_.Key -like '*\URLBlocklist' })
                $blocklistCalls.Count | Should -Be 2
                @($blocklistCalls | ForEach-Object { $_.Key }) | Should -Be @(
                    'Software\Policies\Google\Chrome\URLBlocklist',
                    'Software\Policies\Microsoft\Edge\URLBlocklist'
                )
                foreach ($call in $blocklistCalls) {
                    @($call.Values) | Should -Be $expected
                }
                @($script:logCalls | Where-Object { $_.Message -eq 'Policies written to: HKLM:\SOFTWARE\Policies\Google\Chrome' }).Count | Should -Be 1
                @($script:logCalls | Where-Object { $_.Message -eq 'Policies written to: HKLM:\SOFTWARE\Policies\Microsoft\Edge' }).Count | Should -Be 1
            }

            It "Writes the Google search URL blocklist entry for managed browsers" {
                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                $googleBlockCalls = @($script:listCalls | Where-Object {
                        $_.Key -like '*\URLBlocklist' -and @($_.Values) -contains '*://www.google.*/search*'
                    })
                $googleBlockCalls.Count | Should -Be 2
            }

            It "Sets search provider and DnsOverHttpsMode scalar values through the store" {
                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                $spec = Get-ContractFixtureJson -FileName 'browser-chromium-policy.json'
                foreach ($key in @('Software\Policies\Google\Chrome', 'Software\Policies\Microsoft\Edge')) {
                    $forKey = @($script:valueCalls | Where-Object { $_.Key -eq $key })
                    $forKey.Count | Should -Be 4

                    $enabled = $forKey | Where-Object { $_.ValueName -eq 'DefaultSearchProviderEnabled' }
                    $enabled.Type | Should -Be 'DWord'
                    $enabled.Value | Should -BeOfType [int]
                    $enabled.Value | Should -Be ([int]$spec.defaultSearchProviderEnabled)

                    ($forKey | Where-Object { $_.ValueName -eq 'DefaultSearchProviderName' }).Type | Should -Be 'String'
                    ($forKey | Where-Object { $_.ValueName -eq 'DefaultSearchProviderSearchURL' }).Type | Should -Be 'String'
                    $doh = $forKey | Where-Object { $_.ValueName -eq 'DnsOverHttpsMode' }
                    $doh.Type | Should -Be 'String'
                    $doh.Value | Should -Be 'off'
                }
            }

            It "Never writes ExtensionInstallForcelist" {
                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                @($script:listCalls | Where-Object { $_.Key -like '*ExtensionInstallForcelist' }).Count | Should -Be 0
                Should -Invoke Remove-OpenPathManagedPolicyList -ModuleName Browser -Times 0 -Exactly
            }

            It "Removes the force-install entry left by agents that shipped a Chromium extension" {
                $script:forcelistValues = @('abcdefghijklmnopabcdefghijklmnop;https://openpath.example.invalid/api/extensions/chromium/updates.xml')

                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                Should -Invoke Remove-OpenPathManagedPolicyList -ModuleName Browser -Times 1 -Exactly -ParameterFilter { $Key -eq 'Software\Policies\Google\Chrome\ExtensionInstallForcelist' }
                Should -Invoke Remove-OpenPathManagedPolicyList -ModuleName Browser -Times 1 -Exactly -ParameterFilter { $Key -eq 'Software\Policies\Microsoft\Edge\ExtensionInstallForcelist' }
                @($script:listCalls | Where-Object { $_.Key -like '*ExtensionInstallForcelist' }).Count | Should -Be 0
            }

            It "Leaves force-install lists without the OpenPath update URL alone" {
                $script:forcelistValues = @('bcdefghijklmnopabcdefghijklmnopa;https://clients2.google.com/service/update2/crx')

                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                Should -Invoke Remove-OpenPathManagedPolicyList -ModuleName Browser -Times 0 -Exactly
                @($script:removedLegacyValues).Count | Should -Be 0
            }

            It "A failed legacy force-install removal is logged but does not fail the policy sync" {
                $script:forcelistValues = @('abcdefghijklmnopabcdefghijklmnop;https://openpath.example.invalid/api/extensions/chromium/updates.xml')
                Mock Remove-OpenPathManagedPolicyList { [PSCustomObject]@{ Removed = $false; FailureCode = 'policy-externally-managed' } } -ModuleName Browser

                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                @($script:logCalls | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*legacy Chromium extension*policy-externally-managed*' }).Count | Should -Be 2
            }

            It "Externally managed key logs warning and returns false" {
                $script:listResultOverride = {
                    param($Key)
                    if ($Key -eq 'Software\Policies\Google\Chrome\URLBlocklist') {
                        return [PSCustomObject]@{ Applied = $false; Changed = $false; Owner = 'DomainGpo'; GpoName = 'School Chrome Policy'; FailureCode = 'policy-externally-managed' }
                    }
                    return [PSCustomObject]@{ Applied = $true; Changed = $true; Owner = 'None'; GpoName = ''; FailureCode = '' }
                }

                $result = Set-ChromePolicy -BlockedPaths @()
                $result | Should -BeFalse

                $warn = @($script:logCalls | Where-Object {
                        $_.Level -eq 'WARN' -and
                        $_.Message -like '*Software\Policies\Google\Chrome\URLBlocklist*' -and
                        $_.Message -like '*DomainGpo*' -and
                        $_.Message -like '*School Chrome Policy*'
                    })
                $warn.Count | Should -BeGreaterThan 0

                # other keys/browser are still processed
                @($script:listCalls | Where-Object { $_.Key -eq 'Software\Policies\Microsoft\Edge\URLBlocklist' }).Count | Should -Be 1
                @($script:valueCalls | Where-Object { $_.Key -eq 'Software\Policies\Microsoft\Edge' }).Count | Should -Be 4
            }

            It "Externally managed scalar value logs warning and returns false" {
                $script:valueResultOverride = {
                    param($Key, $ValueName)
                    if ($ValueName -eq 'DnsOverHttpsMode') {
                        return [PSCustomObject]@{ Applied = $false; Changed = $false; Owner = 'Mdm'; GpoName = ''; FailureCode = 'policy-externally-managed' }
                    }
                    return [PSCustomObject]@{ Applied = $true; Changed = $true; Owner = 'None'; GpoName = ''; FailureCode = '' }
                }

                Set-ChromePolicy -BlockedPaths @() | Should -BeFalse

                @($script:logCalls | Where-Object {
                        $_.Level -eq 'WARN' -and $_.Message -like '*DnsOverHttpsMode*' -and $_.Message -like '*Mdm*'
                    }).Count | Should -Be 2
            }

            It "Other store failure codes log a warning and return false" {
                $script:listResultOverride = {
                    param($Key)
                    return [PSCustomObject]@{ Applied = $false; Changed = $false; Owner = ''; GpoName = ''; FailureCode = 'local-gpo-unreadable' }
                }

                Set-ChromePolicy -BlockedPaths @() | Should -BeFalse

                @($script:logCalls | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*local-gpo-unreadable*' }).Count | Should -BeGreaterThan 0
            }

            It "Prunes legacy registry-only numbered list values through the sync instead of clearing them first" {
                $script:legacyOwner = 'Unknown'

                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                @($script:listCalls).Count | Should -Be 2
                @($script:listCalls | Where-Object { -not $_.Prune }).Count | Should -Be 0
                @($script:removedLegacyValues).Count | Should -Be 0
            }

            It "A failed sync of a legacy registry-only list leaves its values in place" {
                $script:legacyOwner = 'Unknown'
                $script:listResultOverride = {
                    param($Key)
                    return [PSCustomObject]@{ Applied = $false; Changed = $false; Owner = ''; GpoName = ''; FailureCode = 'local-gpo-write-failed' }
                }

                Set-ChromePolicy -BlockedPaths @() | Should -BeFalse

                @($script:removedLegacyValues).Count | Should -Be 0
            }

            It "Does not prune list values when the key is already owned by a GPO or absent" {
                foreach ($owner in @('LocalGpo', 'None', 'DomainGpo', 'Mdm')) {
                    $script:listCalls = @()
                    $script:legacyOwner = $owner
                    Set-ChromePolicy -BlockedPaths @() | Out-Null
                    @($script:listCalls | Where-Object { $_.Prune }).Count | Should -Be 0
                }
            }

            It "Looks up each list owner once and hands it to the sync" {
                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                Should -Invoke Get-OpenPathPolicyValueOwner -ModuleName Browser -Times 2 -Exactly
                @($script:listCalls | Where-Object { $null -eq $_.PrecomputedOwner }).Count | Should -Be 0
            }

            It "Lets the sync resolve the owner itself when the lookup fails" {
                Mock Get-OpenPathPolicyValueOwner { throw 'rsop down' } -ModuleName Browser

                Set-ChromePolicy -BlockedPaths @() | Should -BeTrue

                @($script:listCalls).Count | Should -Be 2
                @($script:listCalls | Where-Object { $null -ne $_.PrecomputedOwner -or $_.Prune }).Count | Should -Be 0
            }
        }
    }

    Context "Get-OpenPathLegacyChromiumForcelistEntries" {
        It "Returns only numbered values that point at the legacy OpenPath update manifest" {
            Mock Test-Path { $true } -ModuleName Browser
            Mock Get-ItemProperty {
                [PSCustomObject]@{
                    '1' = 'abcdefghijklmnopabcdefghijklmnop;https://openpath.example.invalid/api/extensions/chromium/updates.xml'
                    '2' = 'bcdefghijklmnopabcdefghijklmnopa;https://clients2.google.com/service/update2/crx'
                    'Note' = 'https://openpath.example.invalid/api/extensions/chromium/updates.xml'
                }
            } -ModuleName Browser

            $entries = InModuleScope Browser { Get-OpenPathLegacyChromiumForcelistEntries -RegistryPath 'HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist' }

            @($entries) | Should -Be @('abcdefghijklmnopabcdefghijklmnop;https://openpath.example.invalid/api/extensions/chromium/updates.xml')
        }

        It "Returns nothing when the force-install key is absent" {
            Mock Test-Path { $false } -ModuleName Browser

            $entries = InModuleScope Browser { Get-OpenPathLegacyChromiumForcelistEntries -RegistryPath 'HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist' }

            @($entries).Count | Should -Be 0
        }
    }

    Context "Remove-BrowserPolicy" {
        It "Can remove enforcement policies while preserving the Firefox managed extension policy" {
            $script:removedBrowserPolicyPaths = @()
            Mock Test-Path {
                param([string]$Path)
                return ($Path -like '*Mozilla Firefox*distribution*policies.json')
            } -ModuleName Browser
            Mock Remove-Item {
                param([string]$Path)
                $script:removedBrowserPolicyPaths += $Path
            } -ModuleName Browser
            Mock Write-OpenPathLog { } -ModuleName Browser
            Mock Remove-OpenPathManagedPolicyList { [PSCustomObject]@{ Removed = $true; FailureCode = '' } } -ModuleName Browser
            Mock Remove-OpenPathManagedPolicyValue { [PSCustomObject]@{ Removed = $true; FailureCode = '' } } -ModuleName Browser
            Mock Get-OpenPathPolicyValueOwner { [PSCustomObject]@{ Owner = 'None'; GpoName = ''; Evidence = @() } } -ModuleName Browser
            Mock Sync-OpenPathFirefoxManagedExtensionPolicy { return $true } -ModuleName Browser
            Mock Sync-OpenPathFirefoxNetworkAutoconfig { return $false } -ModuleName Browser
            Mock Get-OpenPathFirefoxMachineExtensionSettingsState { throw 'Firefox managed extension policy should be preserved' } -ModuleName Browser.FirefoxPolicy
            Mock Remove-OpenPathManagedPolicyValue { throw 'Firefox hardening policies should be preserved' } -ModuleName Browser.FirefoxPolicy
            Mock Remove-OpenPathFirefoxNetworkAutoconfig { throw 'Firefox network autoconfig should be preserved' } -ModuleName Browser

            { Remove-BrowserPolicy -PreserveFirefoxManagedExtension } | Should -Not -Throw

            Should -Invoke Remove-OpenPathManagedPolicyValue -ModuleName Browser.FirefoxPolicy -Times 0 -Exactly

            Should -Invoke Get-OpenPathFirefoxMachineExtensionSettingsState -ModuleName Browser.FirefoxPolicy -Times 0 -Exactly
            Should -Invoke Sync-OpenPathFirefoxManagedExtensionPolicy -ModuleName Browser -Times 1 -Exactly
            Should -Invoke Remove-OpenPathFirefoxNetworkAutoconfig -ModuleName Browser -Times 0 -Exactly
            Should -Invoke Sync-OpenPathFirefoxNetworkAutoconfig -ModuleName Browser -Times 1 -Exactly
            @($script:removedBrowserPolicyPaths | Where-Object { $_ -like '*Mozilla Firefox*distribution*policies.json' }).Count | Should -Be 0
        }

        It "Logs a warning and keeps removing policies when refreshing the preserved Firefox network autoconfig fails" {
            $script:removedBrowserPolicyPaths = @()
            $script:networkAutoconfigLogs = @()
            Mock Test-Path {
                param([string]$Path)
                return ($Path -like '*Mozilla Firefox*distribution*policies.json')
            } -ModuleName Browser
            Mock Remove-Item {
                param([string]$Path)
                $script:removedBrowserPolicyPaths += $Path
            } -ModuleName Browser
            Mock Write-OpenPathLog {
                param([string]$Message, [string]$Level)
                $script:networkAutoconfigLogs += [PSCustomObject]@{ Message = $Message; Level = $Level }
            } -ModuleName Browser
            Mock Remove-OpenPathManagedPolicyList { [PSCustomObject]@{ Removed = $true; FailureCode = '' } } -ModuleName Browser
            Mock Remove-OpenPathManagedPolicyValue { [PSCustomObject]@{ Removed = $true; FailureCode = '' } } -ModuleName Browser
            Mock Get-OpenPathPolicyValueOwner { [PSCustomObject]@{ Owner = 'None'; GpoName = ''; Evidence = @() } } -ModuleName Browser
            Mock Sync-OpenPathFirefoxManagedExtensionPolicy { return $true } -ModuleName Browser
            Mock Get-OpenPathFirefoxMachineExtensionSettingsState { throw 'Firefox managed extension policy should be preserved' } -ModuleName Browser.FirefoxPolicy
            Mock Remove-OpenPathManagedPolicyValue { throw 'Firefox hardening policies should be preserved' } -ModuleName Browser.FirefoxPolicy
            Mock Remove-OpenPathFirefoxNetworkAutoconfig { throw 'Firefox network autoconfig should be preserved' } -ModuleName Browser
            Mock Sync-OpenPathFirefoxNetworkAutoconfig { throw 'cannot write autoconfig' } -ModuleName Browser

            { Remove-BrowserPolicy -PreserveFirefoxManagedExtension } | Should -Not -Throw

            Should -Invoke Remove-OpenPathManagedPolicyList -ModuleName Browser -Times 4 -Exactly
            Should -Invoke Remove-OpenPathManagedPolicyValue -ModuleName Browser -Times 8 -Exactly
            Should -Invoke Sync-OpenPathFirefoxManagedExtensionPolicy -ModuleName Browser -Times 1 -Exactly
            Should -Invoke Sync-OpenPathFirefoxNetworkAutoconfig -ModuleName Browser -Times 1 -Exactly
            Should -Invoke Remove-OpenPathFirefoxNetworkAutoconfig -ModuleName Browser -Times 0 -Exactly
            @($script:networkAutoconfigLogs | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Failed to refresh preserved Firefox network autoconfig*' }).Count | Should -Be 1
            @($script:removedBrowserPolicyPaths | Where-Object { $_ -like '*Mozilla Firefox*distribution*policies.json' }).Count | Should -Be 0
        }

        Context "through the local GPO policy store" {
            BeforeEach {
                $script:removedPaths = @()
                $script:listRemovals = @()
                $script:valueRemovals = @()
                $script:logCalls = @()
                $script:listRemoveResult = $null
                $script:removedLegacy = @()
                $script:legacyOwner = 'None'

                Mock Get-OpenPathPolicyValueOwner {
                    [PSCustomObject]@{ Owner = $script:legacyOwner; GpoName = ''; Evidence = @() }
                } -ModuleName Browser
                Mock Get-ItemProperty { [PSCustomObject]@{ '1' = 'old'; 'Note' = 'keep' } } -ModuleName Browser
                Mock Remove-ItemProperty {
                    param([string]$LiteralPath, [string]$Name)
                    $script:removedLegacy += [PSCustomObject]@{ Path = $LiteralPath; Name = $Name }
                } -ModuleName Browser
                Mock Test-Path { $false } -ModuleName Browser
                Mock Remove-Item {
                    param([string]$Path)
                    $script:removedPaths += $Path
                } -ModuleName Browser
                Mock Write-OpenPathLog {
                    param([string]$Message, [string]$Level)
                    $script:logCalls += [PSCustomObject]@{ Message = $Message; Level = $Level }
                } -ModuleName Browser
                # Remove-BrowserPolicy calls the extension removal module-qualified, which skips a mock of
                # that function; without this the test reads the real registry of the machine.
                Mock Get-OpenPathFirefoxMachineExtensionSettingsState {
                    [PSCustomObject]@{ Writable = $true; Settings = [ordered]@{}; Source = 'None'; Type = ''; Reason = '' }
                } -ModuleName Browser.FirefoxPolicy
                Mock Remove-OpenPathFirefoxNetworkAutoconfig { } -ModuleName Browser
                $script:firefoxValueRemovals = @()
                $script:firefoxValueRemoveResult = $null
                # The ledger records an original only for values OpenPath wrote.
                $script:developerToolsOriginal = [PSCustomObject]@{ InPol = $false }
                Mock Get-OpenPathPolicyStoreOriginal {
                    param([string]$Key, [string]$ValueName)
                    if ($ValueName -eq 'DisableDeveloperTools') { return $script:developerToolsOriginal }
                    return $null
                } -ModuleName Browser.FirefoxPolicy
                Mock Remove-OpenPathManagedPolicyValue {
                    param([string]$Key, [string]$ValueName)
                    $script:firefoxValueRemovals += [PSCustomObject]@{ Key = $Key; ValueName = $ValueName }
                    if ($script:firefoxValueRemoveResult) { return (& $script:firefoxValueRemoveResult $ValueName) }
                    return [PSCustomObject]@{ Removed = $true; FailureCode = '' }
                } -ModuleName Browser.FirefoxPolicy
                Mock Remove-OpenPathManagedPolicyList {
                    param([string]$Key)
                    $script:listRemovals += $Key
                    if ($script:listRemoveResult) { return (& $script:listRemoveResult $Key) }
                    return [PSCustomObject]@{ Removed = $true; FailureCode = '' }
                } -ModuleName Browser
                Mock Remove-OpenPathManagedPolicyValue {
                    param([string]$Key, [string]$ValueName)
                    $script:valueRemovals += [PSCustomObject]@{ Key = $Key; ValueName = $ValueName }
                    return [PSCustomObject]@{ Removed = $true; FailureCode = '' }
                } -ModuleName Browser
            }

            It "Removes the Firefox network autoconfig without refreshing when not preserving" {
                Mock Sync-OpenPathFirefoxNetworkAutoconfig { return $false } -ModuleName Browser

                { Remove-BrowserPolicy } | Should -Not -Throw

                Should -Invoke Remove-OpenPathFirefoxNetworkAutoconfig -ModuleName Browser -Times 1 -Exactly
                Should -Invoke Sync-OpenPathFirefoxNetworkAutoconfig -ModuleName Browser -Times 0 -Exactly
            }

            It "Remove-BrowserPolicy does not Remove-Item policy keys" {
                { Remove-BrowserPolicy } | Should -Not -Throw

                @($script:removedPaths | Where-Object { $_ -like '*URLBlocklist' -or $_ -like '*ExtensionInstallForcelist' }).Count | Should -Be 0
                @($script:listRemovals) | Should -Be @(
                    'Software\Policies\Google\Chrome\URLBlocklist',
                    'Software\Policies\Google\Chrome\ExtensionInstallForcelist',
                    'Software\Policies\Microsoft\Edge\URLBlocklist',
                    'Software\Policies\Microsoft\Edge\ExtensionInstallForcelist'
                )
            }

            It "Removes the scalar Chromium policy values owned by OpenPath for both browsers" {
                Remove-BrowserPolicy

                foreach ($key in @('Software\Policies\Google\Chrome', 'Software\Policies\Microsoft\Edge')) {
                    $names = @($script:valueRemovals | Where-Object { $_.Key -eq $key } | ForEach-Object { $_.ValueName })
                    $names | Should -Be @('DefaultSearchProviderEnabled', 'DefaultSearchProviderName', 'DefaultSearchProviderSearchURL', 'DnsOverHttpsMode')
                }
            }

            It "Preserves a DisableDeveloperTools set by an administrator (no ledger original)" {
                $script:developerToolsOriginal = $null

                $r = Remove-BrowserPolicy -PassThru

                @($script:firefoxValueRemovals | ForEach-Object { $_.ValueName }) | Should -Be @('DisableSafeMode', 'BlockAboutConfig')
                $r.Complete | Should -BeTrue
                @($r.FailureCodes).Count | Should -Be 0
            }

            It "Removes the OpenPath-owned hardening values through the store and nothing else" {
                Remove-BrowserPolicy

                @($script:firefoxValueRemovals | ForEach-Object { $_.ValueName }) | Should -Be @('DisableSafeMode', 'BlockAboutConfig', 'DisableDeveloperTools')
                @($script:firefoxValueRemovals | Where-Object { $_.Key -ne 'Software\Policies\Mozilla\Firefox' }).Count | Should -Be 0
                @($script:removedPaths | Where-Object { $_ -like '*Policies\Mozilla*' }).Count | Should -Be 0
            }

            It "-PassThru includes a Firefox hardening failure code and still tries the other values" {
                $script:firefoxValueRemoveResult = {
                    param($ValueName)
                    if ($ValueName -eq 'DisableSafeMode') { return [PSCustomObject]@{ Removed = $false; FailureCode = 'policy-externally-managed' } }
                    return [PSCustomObject]@{ Removed = $true; FailureCode = '' }
                }

                $r = Remove-BrowserPolicy -PassThru

                $r.Complete | Should -BeFalse
                @($r.FailureCodes) | Should -Be @('policy-externally-managed')
                @($script:firefoxValueRemovals).Count | Should -Be 3
            }

            It "-PassThru reports incomplete when a Firefox hardening removal throws" {
                $script:firefoxValueRemoveResult = { throw 'boom' }

                $r = Remove-BrowserPolicy -PassThru

                $r.Complete | Should -BeFalse
                @($r.FailureCodes) | Should -Be @('exception', 'exception', 'exception')
            }

            It "Clears registry-only legacy numbered values left by pre-store versions" {
                $script:legacyOwner = 'Unknown'
                Mock Test-Path { $true } -ModuleName Browser -ParameterFilter { $LiteralPath -like 'HKLM:*' }

                Remove-BrowserPolicy

                @($script:removedLegacy).Count | Should -Be 4
                @($script:removedLegacy | Where-Object { $_.Name -ne '1' }).Count | Should -Be 0
            }

            It "Treats an externally managed key as a warning, not an error" {
                $script:listRemoveResult = {
                    param($Key)
                    return [PSCustomObject]@{ Removed = $false; FailureCode = 'policy-externally-managed' }
                }

                { Remove-BrowserPolicy } | Should -Not -Throw

                @($script:logCalls | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*policy-externally-managed*' }).Count | Should -BeGreaterThan 0
                @($script:logCalls | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
                @($script:logCalls | Where-Object { $_.Message -eq 'Browser policies removed' }).Count | Should -Be 1
            }

            It "Returns nothing without -PassThru" {
                $output = @(Remove-BrowserPolicy)
                $output.Count | Should -Be 0
            }

            It "-PassThru reports Complete when every store removal succeeded" {
                $r = Remove-BrowserPolicy -PassThru
                $r.Complete | Should -BeTrue
                @($r.FailureCodes).Count | Should -Be 0
            }

            It "-PassThru reports incomplete when a removal reports a failure code" {
                $script:listRemoveResult = {
                    param($Key)
                    if ($Key -like '*Edge\URLBlocklist') { return [PSCustomObject]@{ Removed = $false; FailureCode = 'policy-externally-managed' } }
                    return [PSCustomObject]@{ Removed = $true; FailureCode = '' }
                }
                $r = Remove-BrowserPolicy -PassThru
                $r.Complete | Should -BeFalse
                @($r.FailureCodes) | Should -Contain 'policy-externally-managed'
            }

            It "-PassThru reports incomplete when a removal throws" {
                Mock Remove-OpenPathManagedPolicyValue { throw 'boom' } -ModuleName Browser
                $r = Remove-BrowserPolicy -PassThru
                $r.Complete | Should -BeFalse
            }

            It "Browser.psm1 re-exports the ledger ownership lookup used by the uninstaller" {
                Get-Command -Name Get-OpenPathPolicyStoreOriginal -Module Browser -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
            }

            It "Browser.psm1 re-exports the ledger removal used by the uninstaller" {
                Get-Command -Name Remove-OpenPathPolicyStoreLedger -Module Browser -ErrorAction SilentlyContinue | Should -Not -BeNullOrEmpty
            }
        }
    }
}
