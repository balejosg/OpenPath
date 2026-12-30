Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force
foreach ($name in @('Get-ScheduledTask','Get-ScheduledTaskInfo','Enable-ScheduledTask','Start-ScheduledTask','Disable-ScheduledTask')) {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { Set-Item -Path "Function:global:$name" -Value { param() } }
}
if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml) } }
if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { [CmdletBinding()] param($XMLPolicy) } }
if (-not (Get-Command Set-Service -ErrorAction SilentlyContinue)) { function global:Set-Service { param($Name, $StartupType, $ErrorAction) } }
if (-not (Get-Command Start-Service -ErrorAction SilentlyContinue)) { function global:Start-Service { param($Name, $ErrorAction) } }
if (-not (Get-Command Remove-LocalGroupMember -ErrorAction SilentlyContinue)) { function global:Remove-LocalGroupMember { param($Group, $Member, $ErrorAction) } }

$modulePath = Join-Path $PSScriptRoot "..\lib"
Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
Import-Module "$modulePath\AppControl.WindowsRuntime.psm1" -Force -Global -ErrorAction Stop

# Inbox AppX packages differ per machine (full client, LTSC, Server), and a test that
# re-imports AppControl drops the module mocks, so hide the real inventory globally.
BeforeAll {
    function global:Get-AppxPackage { param($Name, [switch]$AllUsers) }
}

AfterAll {
    Remove-Item Function:\Get-AppxPackage -ErrorAction SilentlyContinue
}

function global:New-TestAppControlInstalledConfig {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [string]$Profile = 'ManagedBrowserCompatibility',
        [string]$Mode = 'Enforced'
    )
    $data = Join-Path $Root 'data'
    New-Item -ItemType Directory -Path $data -Force | Out-Null
    [pscustomobject][ordered]@{
        appControlProfile = $Profile
        nonAdminAppControlMode = $Mode
        appControlCommitState = 'pending'
        activeAppControlProfile = 'none'
        installState = 'installing'
    } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $data 'config.json') -Encoding UTF8
}

Describe "AppControl Module" {
    BeforeAll {
        # Keep policy-content assertions deterministic: the production builder
        # auto-enumerates the real administrator user SIDs when none are given.
        Mock Get-OpenPathAdministratorUserSids { @('S-1-5-21-0-0-0-1500') } -ModuleName AppControl
    }

    Context 'issue 256 strict application allowlist' -Tag 'AppControlShardB2' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl

            $strictCatalog = [pscustomobject]@{
                schemaVersion = 1
                applications = @(
                    [pscustomobject]@{
                        id = 'signed-classroom-app'
                        identity = [pscustomobject]@{
                            type = 'Publisher'
                            publisherName = 'O=CLASSROOM TOOLS LTD, L=MADRID, C=ES'
                            productName = 'Classroom Tools'
                            binaryName = 'classroom.exe'
                        }
                    },
                    [pscustomobject]@{
                        id = 'pinned-helper'
                        identity = [pscustomobject]@{
                            type = 'Hash'
                            sha256 = ('ab' * 32)
                            fileName = 'helper.exe'
                        }
                    },
                    [pscustomobject]@{
                        id = 'admin-path-tool'
                        identity = [pscustomobject]@{
                            type = 'Path'
                            path = 'C:\Program Files\Approved Tool\tool.exe'
                        }
                    }
                )
            }
        }

        It 'accepts compatibility without a catalog and valid strict catalog version 1' {
            Test-OpenPathApplicationApprovalCatalog -Profile ManagedBrowserCompatibility -Catalog $null | Should -BeTrue
            Test-OpenPathApplicationApprovalCatalog -Profile StrictApplicationAllowlist -Catalog $strictCatalog | Should -BeTrue
        }

        It 'rejects strict unsafe writable path approvals' {
            $catalog = [pscustomobject]@{
                schemaVersion = 1
                applications = @([pscustomobject]@{
                    id = 'unsafe'
                    identity = [pscustomobject]@{ type = 'Path'; path = 'C:\Users\student\Downloads\tool.exe' }
                })
            }
            Test-OpenPathApplicationApprovalCatalog -Profile StrictApplicationAllowlist -Catalog $catalog | Should -BeFalse
        }

        It 'rejects malformed publisher and hash identities' {
            foreach ($identity in @(
                [pscustomobject]@{ type = 'Publisher'; publisherName = '*'; productName = '*'; binaryName = '*' },
                [pscustomobject]@{ type = 'Hash'; sha256 = '1234'; fileName = 'tool.exe' }
            )) {
                $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @([pscustomobject]@{ id = 'bad'; identity = $identity }) }
                Test-OpenPathApplicationApprovalCatalog -Profile StrictApplicationAllowlist -Catalog $catalog | Should -BeFalse
            }
        }

        It 'rejects a catalog whose network property is not a boolean' {
            $catalog = [pscustomobject]@{
                schemaVersion = 1
                applications = @([pscustomobject]@{
                    id = 'net-app'
                    network = 'yes'
                    identity = [pscustomobject]@{ type = 'Path'; path = 'C:\Program Files\Vendor\app.exe' }
                })
            }
            Test-OpenPathApplicationApprovalCatalog -Profile StrictApplicationAllowlist -Catalog $catalog | Should -BeFalse
            $catalog.applications[0].network = $true
            Test-OpenPathApplicationApprovalCatalog -Profile StrictApplicationAllowlist -Catalog $catalog | Should -BeTrue
        }

        It 'accepts a product-scoped Appx publisher with a wildcard binary' {
            $catalog = [pscustomobject]@{
                schemaVersion = 1
                applications = @([pscustomobject]@{
                    id = 'classroom-appx'
                    identity = [pscustomobject]@{
                        type = 'AppxPublisher'
                        publisherName = 'CN=Classroom Tools'
                        productName = 'Classroom.Tools'
                        binaryName = '*'
                    }
                })
            }

            Test-OpenPathApplicationApprovalCatalog -Profile StrictApplicationAllowlist -Catalog $catalog | Should -BeTrue
        }

        It 'omits blanket Program Files and emits approved application identities in strict mode' {
            $inventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @()
                ExecutableIdentities = @([pscustomobject]@{
                    Family = 'Firefox'; Channel = 'Release'
                    ExecutablePath = 'C:\Program Files\Mozilla Firefox\firefox.exe'
                    IsApproved = $true
                })
            }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile StrictApplicationAllowlist -ApprovedBrowsers @('Firefox') `
                -ApplicationCatalog $strictCatalog -BrowserInventory $inventory

            $spec.Profile | Should -Be 'StrictApplicationAllowlist'
            $spec.AllowPaths | Should -Not -Contain '%PROGRAMFILES%\*'
            $spec.AllowPaths | Should -Contain 'C:\Program Files\Mozilla Firefox\firefox.exe'
            $spec.AllowPathsByCollection.Dll | Should -Contain 'C:\OpenPath\*'
            ($spec.AllowPaths -join "`n") | Should -Not -Match 'FutureBrowser'
            $spec.ApprovedApplicationPublishers.Count | Should -Be 1
            $spec.ApprovedApplicationHashes.Count | Should -Be 1
            $spec.AllowPaths | Should -Contain 'C:\Program Files\Approved Tool\tool.exe'

            $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
            @($xml.AppLockerPolicy.RuleCollection.FilePublisherRule | Where-Object Name -Like '*signed-classroom-app*').Count | Should -Be 1
            @($xml.AppLockerPolicy.RuleCollection.FileHashRule | Where-Object Name -Like '*pinned-helper*').Count | Should -Be 1
        }

        It 'keeps administrators unrestricted in filtered (non-elevated) tokens' {
            InModuleScope AppControl -Parameters @{ Catalog = $strictCatalog } {
                param($Catalog)

                Mock Get-OpenPathAdministratorUserSids { @('S-1-5-21-0-0-0-1600') }
                $inventory = [pscustomobject]@{
                    DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @()
                }
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                    -Profile StrictApplicationAllowlist -ApprovedBrowsers @('Firefox') `
                    -ApplicationCatalog $Catalog -BrowserInventory $inventory
                $spec.AdminUserSids | Should -Contain 'S-1-5-21-0-0-0-1600'

                $policy = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
                foreach ($type in @('Exe', 'Script', 'Msi', 'Dll')) {
                    $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object Type -eq $type)[0]
                    @($collection.FilePathRule | Where-Object {
                            $_.UserOrGroupSid -eq 'S-1-5-21-0-0-0-1600' -and $_.Action -eq 'Allow' -and
                            $_.Conditions.FilePathCondition.Path -eq '*'
                        }).Count | Should -Be 1
                }
                $appx = @($policy.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Appx')[0]
                @($appx.FilePublisherRule | Where-Object {
                        $_.UserOrGroupSid -eq 'S-1-5-21-0-0-0-1600' -and $_.Action -eq 'Allow'
                    }).Count | Should -Be 1
                # The group rule stays for elevated administrator sessions.
                @($policy.AppLockerPolicy.RuleCollection.FilePathRule | Where-Object {
                        $_.UserOrGroupSid -eq 'S-1-5-32-544' -and $_.Action -eq 'Allow'
                    }).Count | Should -Be 4
            }
        }

        It 'rejects an unmanaged blanket Program Files or Microsoft Appx allow in strict mode' {
            InModuleScope AppControl -Parameters @{ Catalog = $strictCatalog } {
                param($Catalog)

                $inventory = [pscustomobject]@{
                    DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @()
                }
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                    -Profile StrictApplicationAllowlist -ApprovedBrowsers @('Firefox') `
                    -ApplicationCatalog $Catalog -BrowserInventory $inventory
                $policy = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)

                $broadExeRule = [xml](New-OpenPathFilePathRuleXml `
                        -CollectionType 'Exe' -Name 'Administrator supplied broad Program Files allow' `
                        -Sid $spec.RestrictedSid -Action 'Allow' -Path '%PROGRAMFILES%\*')
                $exeCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]
                [void]$exeCollection.AppendChild($policy.ImportNode($broadExeRule.DocumentElement, $true))
                (Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Profile StrictApplicationAllowlist `
                    -ApprovedBrowsers @('Firefox') -ApplicationCatalog $Catalog -BrowserInventory $inventory) | Should -BeFalse

                # Both the legacy bare publisher value and the real Microsoft
                # signer DN must be rejected as unmanaged broad Appx allows in
                # strict mode.
                foreach ($broadPublisher in @(
                        'O=MICROSOFT CORPORATION*',
                        'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                    )) {
                    $strictPolicy = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
                    $broadAppxRule = [xml](New-OpenPathFilePublisherRuleXml `
                            -Name 'Administrator supplied broad Microsoft Appx allow' `
                            -Sid 'S-1-1-0' -Action 'Allow' -PublisherName $broadPublisher `
                            -ProductName '*' -BinaryName '*')
                    $appxCollection = @($strictPolicy.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Appx')[0]
                    [void]$appxCollection.AppendChild($strictPolicy.ImportNode($broadAppxRule.DocumentElement, $true))
                    (Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $strictPolicy -Profile StrictApplicationAllowlist `
                        -ApprovedBrowsers @('Firefox') -ApplicationCatalog $Catalog -BrowserInventory $inventory) | Should -BeFalse
                }
            }
        }

        It 'keeps publisher updates allowed while binding hash approvals to exact content' {
            $catalog = [pscustomobject]@{
                schemaVersion = 1
                applications = @(
                    [pscustomobject]@{
                        id = 'signed-updateable-app'
                        identity = [pscustomobject]@{
                            type = 'Publisher'
                            publisherName = 'O=CLASSROOM TOOLS LTD, L=MADRID, C=ES'
                            productName = 'Classroom Tools'
                            binaryName = 'classroom.exe'
                        }
                    },
                    [pscustomobject]@{
                        id = 'pinned-update-sensitive-app'
                        identity = [pscustomobject]@{
                            type = 'Hash'
                            sha256 = ('cd' * 32)
                            fileName = 'pinned.exe'
                        }
                    }
                )
            }
            $inventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @()
            }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile StrictApplicationAllowlist -ApprovedBrowsers @('Firefox') `
                -ApplicationCatalog $catalog -BrowserInventory $inventory
            $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
            $exe = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]

            $publisherRule = @($exe.FilePublisherRule | Where-Object {
                    $_.Conditions.FilePublisherCondition.ProductName -eq 'Classroom Tools'
                })
            $publisherRule.Count | Should -Be 1
            $publisherRule[0].Conditions.FilePublisherCondition.BinaryName | Should -Be 'classroom.exe'
            $publisherRule[0].Conditions.FilePublisherCondition.BinaryVersionRange.LowSection | Should -Be '*'
            $publisherRule[0].Conditions.FilePublisherCondition.BinaryVersionRange.HighSection | Should -Be '*'

            $hashRule = @($exe.FileHashRule | Where-Object {
                    $_.Conditions.FileHashCondition.FileHash.SourceFileName -eq 'pinned.exe'
                })
            $hashRule.Count | Should -Be 1
            $hashRule[0].Conditions.FileHashCondition.FileHash.Data | Should -Be ('0x' + ('cd' * 32).ToUpperInvariant())
        }

        It 'enforces every strict AppLocker collection with administrator and SYSTEM recovery only' {
            $inventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @()
                ExecutableIdentities = @([pscustomobject]@{
                    Family = 'Firefox'; ExecutablePath = 'C:\Program Files\Mozilla Firefox\firefox.exe'; IsApproved = $true
                })
            }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile StrictApplicationAllowlist -ApprovedBrowsers @('Firefox') `
                -ApplicationCatalog $strictCatalog -BrowserInventory $inventory
            $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)

            $spec.AllowPathsByCollection.Dll | Should -Contain '%WINDIR%\*'

            foreach ($collectionType in @('Exe', 'Script', 'Msi', 'Dll', 'Appx')) {
                $collection = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq $collectionType)
                $collection.Count | Should -Be 1
                $collection[0].EnforcementMode | Should -Be 'Enabled'
            }
            foreach ($collectionType in @('Exe', 'Script', 'Msi', 'Dll')) {
                $collection = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq $collectionType)
                foreach ($sid in @('S-1-5-32-544', 'S-1-5-18')) {
                    @($collection[0].FilePathRule | Where-Object { $_.UserOrGroupSid -eq $sid -and $_.Action -eq 'Allow' -and $_.Conditions.FilePathCondition.Path -eq '*' }).Count | Should -Be 1
                }
            }
            foreach ($sid in @('S-1-5-32-544', 'S-1-5-18')) {
                @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Appx').FilePublisherRule |
                    Where-Object { $_.UserOrGroupSid -eq $sid -and $_.Action -eq 'Allow' -and $_.Conditions.FilePublisherCondition.PublisherName -eq '*' } |
                    Measure-Object | Select-Object -ExpandProperty Count | Should -Be 1
            }
            @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Appx').FilePublisherRule |
                Where-Object { $_.UserOrGroupSid -eq 'S-1-1-0' -and $_.Action -eq 'Allow' } |
                Measure-Object | Select-Object -ExpandProperty Count | Should -Be 0
        }

        It 'keeps approved Edge Appx and browser DLL allowances scoped to discovered identities' {
            Mock Get-OpenPathEdgeAppxProductNames { @('Microsoft.MicrosoftEdge.Stable') } -ModuleName AppControl
            Import-Module (Join-Path $modulePath 'AppControl.WindowsRuntime.psm1') -Force -Global
            $inventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @()
                ExecutableIdentities = @([pscustomobject]@{
                    Family = 'Edge'; ExecutablePath = 'C:\Program Files\Microsoft\Edge\Application\msedge.exe'; IsApproved = $true
                })
            }
            $runtimePackage = [pscustomobject]@{
                Name = 'Microsoft.MicrosoftEdge.Stable'; PublisherId = 'Microsoft'; Version = '1.0.0.0'
                InstallLocation = 'C:\Windows\SystemApps\Microsoft.MicrosoftEdge.Stable_1'
                Dependencies = @()
                AppLockerIdentity = [pscustomobject]@{
                    AppX = $true
                    Publisher = [pscustomobject]@{
                        PublisherName = 'CN=Microsoft Edge'; ProductName = 'Microsoft.MicrosoftEdge.Stable'; BinaryName = '*'
                    }
                }
            }
            $runtimeBaseline = Get-OpenPathWindowsRuntimeBaseline -PackageInventory @($runtimePackage) `
                -OsIdentity ([pscustomobject]@{ ProductType = 'client'; Edition = 'Pro'; Build = '26100'; Architecture = 'x64' }) `
                -WindowsRoot 'C:\Windows' -AppLockerIdentityResolver { param($package) $package.AppLockerIdentity }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile StrictApplicationAllowlist -ApprovedBrowsers @('Edge') `
                -ApplicationCatalog ([pscustomobject]@{ schemaVersion = 1; applications = @() }) `
                -BrowserInventory $inventory -WindowsRuntimeBaseline $runtimeBaseline
            $spec.AllowPathsByCollection.Dll | Should -Contain 'C:\Program Files\Microsoft\Edge\Application\*'
            $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
            $appx = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Appx')
            @($appx.FilePublisherRule | Where-Object {
                    $_.UserOrGroupSid -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePublisherCondition.PublisherName -eq 'CN=Microsoft Edge' -and
                    $_.Conditions.FilePublisherCondition.ProductName -eq 'Microsoft.MicrosoftEdge.Stable'
                }).Count | Should -Be 1
        }

        It 'removes strict MSI and DLL rules when transitioning back to compatibility' {
            $strict = [xml]'<AppLockerPolicy Version="1"><RuleCollection Type="Msi" EnforcementMode="Enabled"><FilePathRule Name="OpenPath non-admin app control stale" Action="Allow" UserOrGroupSid="S-1-5-32-545" /></RuleCollection><RuleCollection Type="Dll" EnforcementMode="Enabled"><FilePathRule Name="OpenPath non-admin app control stale" Action="Allow" UserOrGroupSid="S-1-5-32-545" /></RuleCollection></AppLockerPolicy>'
            $compat = [xml]'<AppLockerPolicy Version="1"><RuleCollection Type="Msi" EnforcementMode="NotConfigured" /><RuleCollection Type="Dll" EnforcementMode="NotConfigured" /></AppLockerPolicy>'
            $merged = Merge-OpenPathAppLockerPolicyXml -CurrentPolicy $strict -OpenPathPolicy $compat
            foreach ($type in @('Msi', 'Dll')) {
                $collection = @($merged.AppLockerPolicy.RuleCollection | Where-Object Type -eq $type)[0]
                $collection.EnforcementMode | Should -Be 'NotConfigured'
                @($collection.ChildNodes).Count | Should -Be 0
            }
        }

        It 'preserves unrelated MSI and DLL enforcement during strict to compatibility transition' {
            $strict = [xml]'<AppLockerPolicy Version="1"><RuleCollection Type="Msi" EnforcementMode="Enabled"><FilePathRule Name="OpenPath non-admin app control stale" Action="Allow" UserOrGroupSid="S-1-5-32-545" /><FilePathRule Name="Administrator supplied MSI rule" Action="Allow" UserOrGroupSid="S-1-5-32-544" /></RuleCollection><RuleCollection Type="Dll" EnforcementMode="Enabled"><FilePathRule Name="OpenPath non-admin app control stale" Action="Allow" UserOrGroupSid="S-1-5-32-545" /><FilePathRule Name="Administrator supplied DLL rule" Action="Allow" UserOrGroupSid="S-1-5-32-544" /></RuleCollection></AppLockerPolicy>'
            $compat = [xml]'<AppLockerPolicy Version="1"><RuleCollection Type="Msi" EnforcementMode="NotConfigured" /><RuleCollection Type="Dll" EnforcementMode="NotConfigured" /></AppLockerPolicy>'
            $merged = Merge-OpenPathAppLockerPolicyXml -CurrentPolicy $strict -OpenPathPolicy $compat

            foreach ($type in @('Msi', 'Dll')) {
                $collection = @($merged.AppLockerPolicy.RuleCollection | Where-Object Type -eq $type)[0]
                $collection.EnforcementMode | Should -Be 'Enabled'
                @($collection.ChildNodes | Where-Object Name -Like 'Administrator supplied*').Count | Should -Be 1
                @($collection.ChildNodes | Where-Object Name -Like 'OpenPath non-admin*').Count | Should -Be 0
            }
        }

        It 'does not let Firefox Release approval widen to Tor Browser' {
            $inventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @()
                ExecutableIdentities = @(
                    [pscustomobject]@{ Family='Firefox'; Channel='Release'; ExecutablePath='C:\Program Files\Mozilla Firefox\firefox.exe'; IsApproved=$true },
                    [pscustomobject]@{ Family='Tor'; Channel='Stable'; ExecutablePath='C:\Program Files\Tor Browser\Browser\firefox.exe'; IsApproved=$false }
                )
            }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -Profile StrictApplicationAllowlist `
                -ApprovedBrowsers @('Firefox') -ApplicationCatalog $strictCatalog -BrowserInventory $inventory

            $spec.AllowPaths | Should -Contain 'C:\Program Files\Mozilla Firefox\firefox.exe'
            $spec.AllowPaths | Should -Not -Contain 'C:\Program Files\Tor Browser\Browser\firefox.exe'
        }

        It 'reports an invalid strict catalog before claiming policy health' {
            $health = Get-OpenPathNonAdminAppControlHealth -Profile StrictApplicationAllowlist `
                -ApplicationCatalog ([pscustomobject]@{ schemaVersion = 99; applications = @() })

            $health.Healthy | Should -BeFalse
            $health.Profile | Should -Be 'StrictApplicationAllowlist'
            $health.ReasonCodes | Should -Contain 'strict_catalog_invalid'
        }

        It 'refuses to apply an invalid strict catalog without touching AppLocker' {
            InModuleScope AppControl {
                Mock Set-AppLockerPolicy {}
                $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive `
                    -Profile StrictApplicationAllowlist `
                    -ApplicationCatalog ([pscustomobject]@{ schemaVersion = 99; applications = @() })

                $result | Should -BeFalse
                Should -Invoke Set-AppLockerPolicy -Times 0 -Exactly
            }
        }
    }

    Context 'issue 254 compatibility policy' -Tag 'AppControlShardB2' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        }

        It 'denies a discovered custom Edge executable while retaining managed application allows' {
            $inventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @()
                ExecutableIdentities = @([pscustomobject]@{ Family='Edge'; ExecutablePath='D:\ManagedApps\Microsoft Edge\Application\msedge.exe'; IsApproved=$false })
            }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -ApprovedBrowsers @('Firefox') -BrowserInventory $inventory

            $spec.UnapprovedBrowserDenyPaths | Should -Contain 'D:\ManagedApps\Microsoft Edge\Application\msedge.exe'
            $spec.AllowPaths | Should -Contain '%PROGRAMFILES%\*'
        }

        It 'uses only documented AppLocker variables and denies portable execution roots' {
            $inventory = [pscustomobject]@{ DiscoveryStatus='Complete'; DiscoveryErrors=@(); ExecutableIdentities=@() }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -BrowserInventory $inventory
            $allPaths = @($spec.AllowPaths) + @($spec.UserWritableDenyPaths) + @($spec.UnapprovedBrowserDenyPaths) + @($spec.BlockedWindowsTools)

            ($allPaths -join "`n") | Should -Not -Match '%(?:USERPROFILE|LOCALAPPDATA|TEMP|PROGRAMFILES\(X86\))%'
            $spec.UserWritableDenyPaths | Should -Contain '%OSDRIVE%\Users\*\Downloads\*'
            $spec.UserWritableDenyPaths | Should -Contain '%OSDRIVE%\Users\*\Desktop\*'
            $spec.UserWritableDenyPaths | Should -Contain '%OSDRIVE%\Users\*\AppData\Local\Temp\*'
            $spec.UserWritableDenyPaths | Should -Contain '%REMOVABLE%\*'
            $spec.UserWritableDenyPaths | Should -Contain '%HOT%\*'
        }

        It 'uses a stable narrow wildcard for a versioned discovered browser path' {
            $inventory = [pscustomobject]@{ DiscoveryStatus='Complete'; DiscoveryErrors=@(); ExecutableIdentities=@(
                    [pscustomobject]@{ Family='Brave'; ExecutablePath='D:\ManagedApps\Brave\140.2.1\brave.exe' }
                ) }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -BrowserInventory $inventory
            $spec.UnapprovedBrowserDenyPaths | Should -Contain 'D:\ManagedApps\Brave\*\brave.exe'
        }
    }
    Context 'Hole 58 opt-in MSI and DLL enforcement' -Tag 'AppControlShardB2' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
            $script:Hole58EmptyInventory = [pscustomobject]@{
                DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @()
            }
            $script:Hole58ClassroomApp = [pscustomobject]@{
                publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                productName   = 'VISUAL STUDIO CODE'
            }
        }

        It 'keeps Msi and Dll NotConfigured by default in compatibility mode' {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile ManagedBrowserCompatibility -BrowserInventory $script:Hole58EmptyInventory
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            $spec.EnforceMsiRules | Should -BeFalse
            $spec.EnforceDllRules | Should -BeFalse
            @($spec.EnforcedCollections) | Should -Not -Contain 'Msi'
            @($spec.EnforcedCollections) | Should -Not -Contain 'Dll'
            foreach ($type in @('Msi', 'Dll')) {
                $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $type })
                $collection.Count | Should -Be 1
                $collection[0].GetAttribute('EnforcementMode') | Should -Be 'NotConfigured'
                @($collection[0].ChildNodes).Count | Should -Be 0
            }
            InModuleScope AppControl -Parameters @{ Inventory = $script:Hole58EmptyInventory } {
                param($Inventory)
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory | Should -BeTrue
            }
        }

        It 'writes the Msi collection in <Expected> mode when EnforceMsiRules is enabled' -TestCases @(
            @{ Mode = 'Enforced'; Expected = 'Enabled' }
            @{ Mode = 'AuditOnly'; Expected = 'AuditOnly' }
        ) {
            param($Mode, $Expected)
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Mode $Mode -Profile ManagedBrowserCompatibility -BrowserInventory $script:Hole58EmptyInventory -EnforceMsiRules $true
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            $spec.EnforceMsiRules | Should -BeTrue
            $spec.EnforceDllRules | Should -BeFalse
            @($spec.EnforcedCollections) | Should -Contain 'Msi'
            @($spec.EnforcedCollections) | Should -Not -Contain 'Dll'
            $msi = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]
            $msi.GetAttribute('EnforcementMode') | Should -Be $Expected
            $dll = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]
            $dll.GetAttribute('EnforcementMode') | Should -Be 'NotConfigured'
            InModuleScope AppControl -Parameters @{ Inventory = $script:Hole58EmptyInventory; Mode = $Mode } {
                param($Inventory, $Mode)
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode $Mode -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode $Mode -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true | Should -BeTrue
            }
        }

        It 'enforces Msi with admin allows, Installer runtime allow, denies and no broad Program Files or Windows allow' {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile ManagedBrowserCompatibility -BrowserInventory $script:Hole58EmptyInventory -EnforceMsiRules $true
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $msi = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]

            $msi.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            @($spec.AllowPathsByCollection.Msi) | Should -Be @('%WINDIR%\Installer\*')
            @($spec.WindowsRuntimeAllowPathsByCollection.Msi) | Should -Be @('%WINDIR%\Installer\*')

            foreach ($sid in @($spec.AdminSid, $spec.SystemSid) + @($spec.AdminUserSids)) {
                @($msi.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $sid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '*'
                    }).Count | Should -Be 1
            }
            foreach ($sid in @('S-1-1-0', $spec.RestrictedSid)) {
                @($msi.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $sid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\Installer\*'
                    }).Count | Should -Be 1
            }
            foreach ($path in @($spec.UserWritableDenyPaths)) {
                @($msi.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                    }).Count | Should -Be 1
            }
            $allowPaths = @($msi.FilePathRule | Where-Object { $_.GetAttribute('Action') -eq 'Allow' } |
                    ForEach-Object { $_.Conditions.FilePathCondition.GetAttribute('Path') })
            $allowPaths | Should -Not -Contain '%PROGRAMFILES%\*'
            $allowPaths | Should -Not -Contain '%WINDIR%\*'

            InModuleScope AppControl -Parameters @{ Inventory = $script:Hole58EmptyInventory } {
                param($Inventory)
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true | Should -BeTrue

                $msi = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]
                $missingDeny = @($msi.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%OSDRIVE%\Users\*\Downloads\*'
                    })[0]
                $missingDeny | Should -Not -BeNullOrEmpty
                [void]$msi.RemoveChild($missingDeny)
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true | Should -BeFalse

                [xml]$missingInstallerPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $msi = @($missingInstallerPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]
                $installerAllow = @($msi.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\Installer\*'
                    })[0]
                $installerAllow | Should -Not -BeNullOrEmpty
                [void]$msi.RemoveChild($installerAllow)
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $missingInstallerPolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true | Should -BeFalse

                [xml]$broadPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $msi = @($broadPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]
                [xml]$broadRule = New-OpenPathFilePathRuleXml -CollectionType 'Msi' -Name 'OpenPath non-admin app control Msi users allow broad' -Sid $spec.RestrictedSid -Action 'Allow' -Path '%PROGRAMFILES%\*'
                [void]$msi.AppendChild($broadPolicy.ImportNode($broadRule.DocumentElement, $true))
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $broadPolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceMsiRules $true | Should -BeFalse
            }
        }

        It 'writes the Dll collection in <Expected> mode when EnforceDllRules is enabled' -TestCases @(
            @{ Mode = 'Enforced'; Expected = 'Enabled' }
            @{ Mode = 'AuditOnly'; Expected = 'AuditOnly' }
        ) {
            param($Mode, $Expected)
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Mode $Mode -Profile ManagedBrowserCompatibility -BrowserInventory $script:Hole58EmptyInventory -EnforceDllRules $true
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            $spec.EnforceDllRules | Should -BeTrue
            $spec.EnforceMsiRules | Should -BeFalse
            @($spec.EnforcedCollections) | Should -Contain 'Dll'
            @($spec.EnforcedCollections) | Should -Not -Contain 'Msi'
            $dll = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]
            $dll.GetAttribute('EnforcementMode') | Should -Be $Expected
            $msi = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]
            $msi.GetAttribute('EnforcementMode') | Should -Be 'NotConfigured'
        }

        It 'enforces Dll runtime base, path allows, browser plugin publishers, classroom publishers and denies' {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -Profile ManagedBrowserCompatibility -BrowserInventory $script:Hole58EmptyInventory `
                -EnforceDllRules $true -ClassroomApplications @($script:Hole58ClassroomApp)
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $dll = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]

            $dll.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            @($spec.BrowserPluginDllPublisherNames) | Should -Contain 'O=MOZILLA CORPORATION, L=SAN FRANCISCO, S=CALIFORNIA, C=US'
            @($spec.BrowserPluginDllPublisherNames) | Should -Contain 'O=MOZILLA CORPORATION, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
            @($spec.BrowserPluginDllPublisherNames) | Should -Contain 'O=MOZILLA FOUNDATION, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
            @($spec.BrowserPluginDllPublisherNames) | Should -Contain 'O=GOOGLE LLC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
            @($spec.BrowserPluginDllPublisherNames) | Should -Contain 'O=GOOGLE INC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
            @($spec.WindowsRuntimeAllowPathsByCollection.Dll) | Should -Be @('%WINDIR%\*', '%PROGRAMFILES%\*')

            foreach ($sid in @($spec.AdminSid, $spec.SystemSid) + @($spec.AdminUserSids)) {
                @($dll.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $sid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '*'
                    }).Count | Should -Be 1
            }

            $everyoneWindir = @($dll.FilePathRule | Where-Object {
                    $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })
            $everyoneWindir.Count | Should -Be 1
            $everyoneWindirExceptions = @($everyoneWindir[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
            $everyoneWindirExceptions | Should -Be @('%WINDIR%\Temp\*')
            @($dll.FilePathRule | Where-Object {
                    $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%PROGRAMFILES%\*'
                }).Count | Should -Be 1

            foreach ($path in @($spec.AllowPathsByCollection.Dll)) {
                @($dll.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                    }).Count | Should -Be 1
            }
            $restrictedWindir = @($dll.FilePathRule | Where-Object {
                    $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })[0]
            @($restrictedWindir.Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') }) | Should -Be @('%WINDIR%\Temp\*')

            foreach ($publisherName in @($spec.BrowserPluginDllPublisherNames)) {
                @($dll.FilePublisherRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $publisherName -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*' -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -eq '*'
                    }).Count | Should -Be 1
            }
            $classroomRule = @($dll.FilePublisherRule | Where-Object {
                    $null -ne $_ -and $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'VISUAL STUDIO CODE'
                })
            $classroomRule.Count | Should -Be 1
            $classroomRule[0].Conditions.FilePublisherCondition.GetAttribute('BinaryName') | Should -Be '*'
            $classroomRule[0].Conditions.FilePublisherCondition.BinaryVersionRange.GetAttribute('LowSection') | Should -Be '*'
            $classroomRule[0].Conditions.FilePublisherCondition.BinaryVersionRange.GetAttribute('HighSection') | Should -Be '*'

            foreach ($path in @($spec.UserWritableDenyPaths)) {
                @($dll.FilePathRule | Where-Object {
                        $null -ne $_ -and $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                    }).Count | Should -Be 1
            }
            @($spec.UserWritableDenyPaths) | Should -Not -Contain '%OSDRIVE%\Users\*\AppData\*'
            @($dll.FilePathRule | Where-Object {
                    $null -ne $_ -and $_.GetAttribute('Action') -eq 'Deny' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%OSDRIVE%\Users\*\AppData\*'
                }).Count | Should -Be 0
            @($spec.AllowPathsByCollection.Dll) | Should -Not -Contain '%PROGRAMFILES(X86)%\*'
            @($spec.WindowsRuntimeAllowPathsByCollection.Dll) | Should -Not -Contain '%PROGRAMFILES(X86)%\*'

            InModuleScope AppControl -Parameters @{ Inventory = $script:Hole58EmptyInventory; App = $script:Hole58ClassroomApp } {
                param($Inventory, $App)
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceDllRules $true -ClassroomApplications @($App)
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceDllRules $true -ClassroomApplications @($App) | Should -BeTrue

                [xml]$missingPluginPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $dll = @($missingPluginPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]
                $pluginRule = @($dll.FilePublisherRule | Where-Object {
                        $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq 'O=GOOGLE LLC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
                    })[0]
                $pluginRule | Should -Not -BeNullOrEmpty
                [void]$dll.RemoveChild($pluginRule)
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $missingPluginPolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceDllRules $true -ClassroomApplications @($App) | Should -BeFalse

                [xml]$missingDenyPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $dll = @($missingDenyPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]
                $denyRule = @($dll.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%OSDRIVE%\Users\*\Desktop\*'
                    })[0]
                $denyRule | Should -Not -BeNullOrEmpty
                [void]$dll.RemoveChild($denyRule)
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $missingDenyPolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceDllRules $true -ClassroomApplications @($App) | Should -BeFalse

                [xml]$missingClassroomPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $dll = @($missingClassroomPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]
                $classroomRule = @($dll.FilePublisherRule | Where-Object {
                        $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'VISUAL STUDIO CODE'
                    })[0]
                $classroomRule | Should -Not -BeNullOrEmpty
                [void]$dll.RemoveChild($classroomRule)
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $missingClassroomPolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory -EnforceDllRules $true -ClassroomApplications @($App) | Should -BeFalse
            }
        }

        It 'rejects stale OpenPath-managed Msi and Dll rules when enforcement is off and allows unmanaged admin rules' {
            InModuleScope AppControl -Parameters @{ Inventory = $script:Hole58EmptyInventory } {
                param($Inventory)
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory
                foreach ($type in @('Msi', 'Dll')) {
                    [xml]$stalePolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                    $collection = @($stalePolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $type })[0]
                    $collection.SetAttribute('EnforcementMode', 'Enabled')
                    [xml]$staleRule = New-OpenPathFilePathRuleXml -CollectionType $type -Name "OpenPath non-admin app control $type users allow stale" -Sid $spec.RestrictedSid -Action 'Allow' -Path '*'
                    [void]$collection.AppendChild($stalePolicy.ImportNode($staleRule.DocumentElement, $true))
                    Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $stalePolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory | Should -BeFalse
                }

                [xml]$unmanagedPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                foreach ($type in @('Msi', 'Dll')) {
                    $collection = @($unmanagedPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $type })[0]
                    $collection.SetAttribute('EnforcementMode', 'Enabled')
                    [xml]$adminRule = New-OpenPathFilePathRuleXml -CollectionType $type -Name "Administrator supplied $type rule" -Sid 'S-1-5-32-544' -Action 'Allow' -Path '*'
                    [void]$collection.AppendChild($unmanagedPolicy.ImportNode($adminRule.DocumentElement, $true))
                }
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $unmanagedPolicy -Mode Enforced -Profile ManagedBrowserCompatibility -BrowserInventory $Inventory | Should -BeTrue
            }
        }
    }
    Context 'applockerfltr state detection' -Tag 'AppControlShardB1' {
        BeforeAll {
            if (-not (Get-Command Get-Service -ErrorAction SilentlyContinue)) { function global:Get-Service { param($Name, $ErrorAction) } }
            if (-not (Get-Command sc.exe -ErrorAction SilentlyContinue)) { function global:sc.exe { param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments) } }
        }

        It 'reads the driver state from the service status enum, not localized sc.exe text' {
            Mock Get-Service { [pscustomobject]@{ Name = 'applockerfltr'; Status = 'Running' } } -ModuleName AppControl
            function global:sc.exe {
                param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
                throw 'sc.exe query output is localized and must not be parsed'
            }
            try {
                InModuleScope AppControl { Test-OpenPathAppLockerFilterDriverRunning } | Should -BeTrue
            }
            finally {
                Remove-Item -Path Function:\sc.exe -ErrorAction SilentlyContinue
            }
        }

        It 'reports a stopped driver' {
            Mock Get-Service { [pscustomobject]@{ Name = 'applockerfltr'; Status = 'Stopped' } } -ModuleName AppControl
            InModuleScope AppControl { Test-OpenPathAppLockerFilterDriverRunning } | Should -BeFalse
        }

        It 'reports a missing driver as not running' {
            Mock Get-Service { throw 'Cannot find any service with service name applockerfltr' } -ModuleName AppControl
            InModuleScope AppControl { Test-OpenPathAppLockerFilterDriverRunning } | Should -BeFalse
        }
    }
    Context 'PolicyConverter activation boundary' -Tag 'AppControlShardB1' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
            # The compatibility inbox probe needs real Appx inventory; these
            # activation tests isolate the policy apply path from that probe.
            Mock Get-OpenPathInboxPackagedAppProbePackages { @() } -ModuleName AppControl
        }

        It 'enables starts restores and verifies an initially disabled task in order' {
            InModuleScope AppControl {
                $script:activationTrace = [System.Collections.Generic.List[string]]::new()
                $script:taskCalls = 0
                $script:infoCalls = 0
                Mock Get-ScheduledTask {
                    $script:taskCalls++
                    $enabled = if ($script:taskCalls -ge 3) { $false } else { $script:taskCalls -gt 1 }
                    [pscustomobject]@{ State='Ready'; Settings=[pscustomobject]@{ Enabled=$enabled }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' }
                }
                Mock Get-ScheduledTaskInfo {
                    $script:infoCalls++
                    [pscustomobject]@{ LastRunTime=if($script:infoCalls -eq 1){[datetime]'2026-09-14T10:00:00Z'}else{[datetime]'2026-09-14T10:00:01Z'}; LastTaskResult=0 }
                }
                Mock Enable-ScheduledTask { $script:activationTrace.Add('enable') }
                Mock Start-ScheduledTask { $script:activationTrace.Add('start') }
                Mock Disable-ScheduledTask { $script:activationTrace.Add('disable') }

                $result = Invoke-OpenPathAppControlPolicyConverterActivation

                $result.status | Should -Be 'observed'
                $result.restoreStatus | Should -Be 'observed'
                $result.finalEnabled | Should -BeFalse
                $script:activationTrace | Should -Be @('enable','start','disable')
                Should -Invoke Start-ScheduledTask -Times 1 -Exactly
            }
        }

        It 'starts an initially enabled task without toggling its enabled state' {
            InModuleScope AppControl {
                $script:infoCalls = 0
                Mock Get-ScheduledTask { [pscustomobject]@{ State='Ready'; Settings=[pscustomobject]@{ Enabled=$true }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' } }
                Mock Get-ScheduledTaskInfo { $script:infoCalls++; [pscustomobject]@{ LastRunTime=if($script:infoCalls -eq 1){[datetime]'2026-09-14T10:00:00Z'}else{[datetime]'2026-09-14T10:00:01Z'}; LastTaskResult=0 } }
                Mock Enable-ScheduledTask {}
                Mock Start-ScheduledTask {}
                Mock Disable-ScheduledTask {}

                (Invoke-OpenPathAppControlPolicyConverterActivation).status | Should -Be 'observed'
                Should -Invoke Start-ScheduledTask -Times 1 -Exactly
                Should -Invoke Enable-ScheduledTask -Times 0 -Exactly
                Should -Invoke Disable-ScheduledTask -Times 0 -Exactly
            }
        }

        It 'bounds an already running task without starting it' {
            InModuleScope AppControl {
                Mock Get-ScheduledTask { [pscustomobject]@{ State='Running'; Settings=[pscustomobject]@{ Enabled=$true }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' } }
                Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime=[datetime]'2026-09-14T10:00:00Z'; LastTaskResult=0 } }
                Mock Start-ScheduledTask {}

                $result = Invoke-OpenPathAppControlPolicyConverterActivation

                $result.status | Should -Be 'inconclusive'
                $result.code | Should -Be 'task-already-running'
                Should -Invoke Start-ScheduledTask -Times 0 -Exactly
            }
        }

        It 'bounds missing and unknown task snapshots without mutation' {
            InModuleScope AppControl {
                foreach ($case in @('missing','unknown')) {
                    if ($case -eq 'missing') {
                        Mock Get-ScheduledTask { throw 'injected sensitive missing detail' }
                    }
                    else {
                        Mock Get-ScheduledTask { [pscustomobject]@{ State=$null; Settings=[pscustomobject]@{ Enabled=$null }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' } }
                    }
                    Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime=$null; LastTaskResult=$null } }
                    Mock Start-ScheduledTask {}

                    $result = Invoke-OpenPathAppControlPolicyConverterActivation
                    $result.status | Should -Be 'inconclusive'
                    $result.code | Should -Be $(if($case -eq 'missing'){'task-query-failed'}else{'task-snapshot-unknown'})
                    ($result | ConvertTo-Json -Depth 6) | Should -Not -Match 'sensitive|injected'
                    Should -Invoke Start-ScheduledTask -Times 0 -Exactly
                }
            }
        }

        It 'bounds query and start failures and still restores an enabled-by-helper task' {
            InModuleScope AppControl {
                foreach ($failurePoint in @('poll','start')) {
                    $script:taskCalls = 0
                    Mock Get-ScheduledTask {
                        $script:taskCalls++
                        if ($failurePoint -eq 'poll' -and $script:taskCalls -eq 2) { throw 'injected raw query detail' }
                        [pscustomobject]@{ State='Ready'; Settings=[pscustomobject]@{ Enabled=($script:taskCalls -gt 1) }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' }
                    }
                    Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime=[datetime]'2026-09-14T10:00:00Z'; LastTaskResult=0 } }
                    Mock Enable-ScheduledTask {}
                    Mock Start-ScheduledTask { if ($failurePoint -eq 'start') { throw 'injected raw start detail' } }
                    Mock Disable-ScheduledTask {}

                    $result = Invoke-OpenPathAppControlPolicyConverterActivation
                    $result.status | Should -Be 'inconclusive'
                    $result.code | Should -Be $(if($failurePoint -eq 'start'){'task-start-failed'}else{'task-query-failed'})
                    ($result | ConvertTo-Json -Depth 6) | Should -Not -Match 'raw|injected'
                }
                Should -Invoke Disable-ScheduledTask -Times 2 -Exactly
            }
        }

        It 'times out through a mocked clock without a fixed activation wait' {
            InModuleScope AppControl {
                $script:clockCalls = 0
                Mock Get-Date { $script:clockCalls++; if($script:clockCalls -ge 2){[datetime]'2026-09-14T10:00:21Z'}else{[datetime]'2026-09-14T10:00:00Z'} }
                Mock Get-ScheduledTask { [pscustomobject]@{ State='Ready'; Settings=[pscustomobject]@{ Enabled=$true }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' } }
                Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime=[datetime]'2026-09-14T10:00:00Z'; LastTaskResult=0 } }
                Mock Start-ScheduledTask {}
                Mock Start-Sleep {}

                $result = Invoke-OpenPathAppControlPolicyConverterActivation
                $result.status | Should -Be 'inconclusive'
                $result.code | Should -Be 'task-run-not-confirmed'
                Should -Invoke Start-Sleep -Times 1 -Exactly
            }
        }

        It 'does not report observation when restore command or final-state verification fails' {
            InModuleScope AppControl {
                foreach ($failurePoint in @('restore-command','restore-state')) {
                    $script:taskCalls = 0; $script:infoCalls = 0
                    Mock Get-ScheduledTask {
                        $script:taskCalls++
                        $enabled = if($script:taskCalls -eq 1){$false}else{$true}
                        [pscustomobject]@{ State='Ready'; Settings=[pscustomobject]@{ Enabled=$enabled }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' }
                    }
                    Mock Get-ScheduledTaskInfo { $script:infoCalls++; [pscustomobject]@{ LastRunTime=if($script:infoCalls -eq 1){[datetime]'2026-09-14T10:00:00Z'}else{[datetime]'2026-09-14T10:00:01Z'}; LastTaskResult=0 } }
                    Mock Enable-ScheduledTask {}; Mock Start-ScheduledTask {}
                    Mock Disable-ScheduledTask { if($failurePoint -eq 'restore-command'){throw 'injected restore detail'} }

                    $result = Invoke-OpenPathAppControlPolicyConverterActivation
                    $result.status | Should -Be 'inconclusive'
                    $result.code | Should -Be $(if($failurePoint -eq 'restore-command'){'task-restore-failed'}else{'task-restore-not-confirmed'})
                    $result.restoreStatus | Should -Be 'not-observed'
                }
            }
        }

        It 'orders policy apply service activation and health validation' {
            Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
            Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
            InModuleScope AppControl {
                $script:setTrace = [System.Collections.Generic.List[string]]::new()
                Mock Test-AdminPrivileges { $true }; Mock Test-OpenPathAppControlAvailable { $true }
                Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
                Mock Set-AppLockerPolicy { $script:setTrace.Add('policy') }
                Mock Set-OpenPathAppIdentityServiceAutomatic { $script:setTrace.Add('service') }; Mock Start-Service {}
                Mock Start-OpenPathAppLockerFilterDriver {}
                Mock Test-OpenPathAppIdentityServiceRunning { $true }
                Mock Invoke-OpenPathAppControlPolicyConverterActivation { $script:setTrace.Add('activation'); [pscustomobject]@{status='observed';code='task-run-observed'} }
                Mock Test-OpenPathNonAdminAppControlActive { $script:setTrace.Add('health'); $true }
                Mock Write-OpenPathLog {}
                Mock Sync-OpenPathRestrictedGroup { $true }

                New-TestAppControlInstalledConfig -Root $TestDrive
                Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -Confirm:$false | Should -BeTrue
                $script:setTrace | Should -Be @('policy','service','activation','health')
            }
        }

        It 'fails closed and restores the prior policy when AppIDSvc cannot start' {
            $diagnosticPath = Join-Path $TestDrive 'appidsvc-start-failed.json'
            InModuleScope AppControl -Parameters @{ DiagnosticPath = $diagnosticPath } {
                param($DiagnosticPath)
                $script:setPolicyCalls = 0
                Mock Test-AdminPrivileges { $true }
                Mock Test-OpenPathAppControlAvailable { $true }
                Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
                Mock Set-AppLockerPolicy { $script:setPolicyCalls++ }
                Mock Set-OpenPathAppIdentityServiceAutomatic {}
                Mock Start-Service { throw 'injected AppIDSvc start failure' }
                Mock Invoke-OpenPathAppControlPolicyConverterActivation { throw 'activation must not run' }
                Mock Test-OpenPathNonAdminAppControlActive { throw 'health must not run' }
                Mock Write-OpenPathLog {}
                Mock Sync-OpenPathRestrictedGroup { $true }

                New-TestAppControlInstalledConfig -Root $TestDrive
                Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -DiagnosticStatusPath $DiagnosticPath -Confirm:$false | Should -BeFalse
                $script:setPolicyCalls | Should -Be 2
                $diagnostic = Get-Content -LiteralPath $DiagnosticPath -Raw | ConvertFrom-Json
                @($diagnostic.ReasonCodes) | Should -Contain 'appcontrol_appidsvc_start_failed'
                $diagnostic.InternalRollbackAttempted | Should -BeTrue
                $diagnostic.InternalRollbackSucceeded | Should -BeTrue
            }
        }

        It 'fails closed and restores the prior policy when applockerfltr cannot start' {
            $diagnosticPath = Join-Path $TestDrive 'filter-driver-failed.json'
            InModuleScope AppControl -Parameters @{ DiagnosticPath = $diagnosticPath } {
                param($DiagnosticPath)
                $script:setPolicyCalls = 0
                Mock Test-AdminPrivileges { $true }
                Mock Test-OpenPathAppControlAvailable { $true }
                Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
                Mock Set-AppLockerPolicy { $script:setPolicyCalls++ }
                Mock Set-OpenPathAppIdentityServiceAutomatic {}
                Mock Start-Service {}
                Mock Test-OpenPathAppIdentityServiceRunning { $true }
                Mock Start-OpenPathAppLockerFilterDriver { throw 'injected applockerfltr start failure' }
                Mock Invoke-OpenPathAppControlPolicyConverterActivation { throw 'activation must not run' }
                Mock Test-OpenPathNonAdminAppControlActive { throw 'health must not run' }
                Mock Write-OpenPathLog {}
                Mock Sync-OpenPathRestrictedGroup { $true }

                New-TestAppControlInstalledConfig -Root $TestDrive
                Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -DiagnosticStatusPath $DiagnosticPath -Confirm:$false | Should -BeFalse
                $diagnostic = Get-Content -LiteralPath $DiagnosticPath -Raw | ConvertFrom-Json
                @($diagnostic.ReasonCodes) | Should -Contain 'appcontrol_filter_driver_start_failed'
                $diagnostic.InternalRollbackSucceeded | Should -BeTrue
            }
        }

        It 'fails closed and distinguishes AppIDSvc automatic-start configuration failure' {
            $diagnosticPath = Join-Path $TestDrive 'appidsvc-config-failed.json'
            InModuleScope AppControl -Parameters @{ DiagnosticPath = $diagnosticPath } {
                param($DiagnosticPath)
                $script:setPolicyCalls = 0
                Mock Test-AdminPrivileges { $true }
                Mock Test-OpenPathAppControlAvailable { $true }
                Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
                Mock Set-AppLockerPolicy { $script:setPolicyCalls++ }
                Mock Set-OpenPathAppIdentityServiceAutomatic { throw 'injected AppIDSvc config failure' }
                Mock Start-Service { throw 'service start must not run' }
                Mock Write-OpenPathLog {}
                Mock Sync-OpenPathRestrictedGroup { $true }

                New-TestAppControlInstalledConfig -Root $TestDrive
                Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -DiagnosticStatusPath $DiagnosticPath -Confirm:$false | Should -BeFalse
                $script:setPolicyCalls | Should -Be 2
                $diagnostic = Get-Content -LiteralPath $DiagnosticPath -Raw | ConvertFrom-Json
                $diagnostic.Substep | Should -Be 'service-config'
                @($diagnostic.ReasonCodes) | Should -Contain 'appcontrol_appidsvc_configuration_failed'
                $diagnostic.InternalRollbackAttempted | Should -BeTrue
                $diagnostic.InternalRollbackSucceeded | Should -BeTrue
            }
        }

        It 'continues to health validation when activation is inconclusive and health is true' {
            Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
            Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
            $diagnosticPath = Join-Path $TestDrive 'activation-failure.json'
            $backupPath = Join-Path (Join-Path $TestDrive 'data') 'applocker-backup.xml'
            $global:opExpectedActivationBackupPath = $backupPath
            $script:activationSetPolicyCalls = 0
            $script:activationSetPolicyArgs = [System.Collections.Generic.List[object]]::new()
            $script:activationWarnings = [System.Collections.Generic.List[object]]::new()
            Mock Test-AdminPrivileges { $true } -ModuleName AppControl
            Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' } -ModuleName AppControl
            Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' } -ModuleName AppControl
            Mock Set-AppLockerPolicy {
                param($XMLPolicy, $ErrorAction)
                $script:activationSetPolicyCalls++
                $script:activationSetPolicyArgs.Add([pscustomobject]@{ XMLPolicy=$XMLPolicy; ErrorAction=[string]$ErrorAction })
            } -ModuleName AppControl
            Mock Set-OpenPathAppIdentityServiceAutomatic {} -ModuleName AppControl
            Mock Start-OpenPathAppLockerFilterDriver {} -ModuleName AppControl
            Mock Start-Service {} -ModuleName AppControl
            Mock Test-OpenPathAppIdentityServiceRunning { $true } -ModuleName AppControl
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { [pscustomobject]@{status='inconclusive';code='task-run-not-confirmed'} } -ModuleName AppControl
            Mock Test-OpenPathNonAdminAppControlActive { $true } -ModuleName AppControl
            Mock Write-OpenPathLog { param($Message, $Level) $script:activationWarnings.Add([pscustomobject]@{Message=$Message;Level=$Level}) } -ModuleName AppControl
            Mock Sync-OpenPathRestrictedGroup { $true } -ModuleName AppControl

            New-TestAppControlInstalledConfig -Root $TestDrive
            Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -DiagnosticStatusPath $diagnosticPath -Confirm:$false | Should -BeTrue
            Test-Path $diagnosticPath | Should -BeFalse
            Should -Invoke Set-AppLockerPolicy -ModuleName AppControl -Times 1 -Exactly
            Should -Invoke Test-OpenPathNonAdminAppControlActive -ModuleName AppControl -Times 1 -Exactly
            @($script:activationWarnings | Where-Object Message -eq 'AppLocker policy activation was inconclusive; continuing with validation').Count | Should -Be 1
            ($script:activationWarnings | Where-Object Message -eq 'AppLocker policy activation was inconclusive; continuing with validation')[0].Level | Should -Be 'WARN'
        }

        It 'rolls back when inconclusive activation is followed by unhealthy validation' {
            Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
            Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
            $diagnosticPath = Join-Path $TestDrive 'activation-rollback-failure.json'
            $script:activationSetPolicyCalls = 0
            Mock Test-AdminPrivileges { $true } -ModuleName AppControl
            Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' } -ModuleName AppControl
            Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' } -ModuleName AppControl
            Mock Set-AppLockerPolicy {
                $script:activationSetPolicyCalls++
                if ($script:activationSetPolicyCalls -eq 2) { throw 'injected rollback detail' }
            } -ModuleName AppControl
            Mock Set-OpenPathAppIdentityServiceAutomatic {} -ModuleName AppControl
            Mock Start-OpenPathAppLockerFilterDriver {} -ModuleName AppControl
            Mock Start-Service {} -ModuleName AppControl
            Mock Test-OpenPathAppIdentityServiceRunning { $true } -ModuleName AppControl
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { [pscustomobject]@{status='inconclusive';code='task-run-not-confirmed'} } -ModuleName AppControl
            Mock Test-OpenPathNonAdminAppControlActive { $false } -ModuleName AppControl
            Mock Write-OpenPathLog {} -ModuleName AppControl
            Mock Sync-OpenPathRestrictedGroup { $true } -ModuleName AppControl

            New-TestAppControlInstalledConfig -Root $TestDrive
            Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -DiagnosticStatusPath $diagnosticPath -Confirm:$false | Should -BeFalse
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
            $diagnostic.substep | Should -Be 'validation'
            @($diagnostic.reasonCodes) | Should -Be @('appcontrol_health_evaluation_failed')
            $diagnostic.internalRollbackAttempted | Should -BeTrue
            $diagnostic.internalRollbackSucceeded | Should -BeFalse
            Should -Invoke Set-AppLockerPolicy -ModuleName AppControl -Times 2 -Exactly
            Should -Invoke Test-OpenPathNonAdminAppControlActive -ModuleName AppControl -Times 1 -Exactly
        }

        It 'keeps the activation failure path when the helper throws' {
            Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
            Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
            $testRoot = Join-Path $TestDrive 'activation-throws-root'
            $diagnosticPath = Join-Path $testRoot 'activation-throws.json'
            $script:activationSetPolicyCalls = 0
            Mock Test-AdminPrivileges { $true } -ModuleName AppControl
            Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' } -ModuleName AppControl
            Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' } -ModuleName AppControl
            Mock Set-AppLockerPolicy { $script:activationSetPolicyCalls++ } -ModuleName AppControl
            Mock Set-OpenPathAppIdentityServiceAutomatic {} -ModuleName AppControl; Mock Start-Service {} -ModuleName AppControl
            Mock Start-OpenPathAppLockerFilterDriver {} -ModuleName AppControl
            Mock Test-OpenPathAppIdentityServiceRunning { $true } -ModuleName AppControl
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { throw 'injected helper exception' } -ModuleName AppControl
            Mock Test-OpenPathNonAdminAppControlActive { throw 'health must not run' } -ModuleName AppControl
            Mock Write-OpenPathLog {} -ModuleName AppControl
            Mock Sync-OpenPathRestrictedGroup { $true } -ModuleName AppControl

            New-TestAppControlInstalledConfig -Root $testRoot
            Set-OpenPathNonAdminAppControl -OpenPathRoot $testRoot -DiagnosticStatusPath $diagnosticPath -Confirm:$false | Should -BeFalse
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
            $diagnostic.substep | Should -Be 'policy-activation'
            @($diagnostic.reasonCodes) | Should -Be @('appcontrol_policy_activation_failed')
            $diagnostic.internalRollbackAttempted | Should -BeTrue
            $diagnostic.internalRollbackSucceeded | Should -BeTrue
            $script:activationSetPolicyCalls | Should -Be 2
            Should -Invoke Test-OpenPathNonAdminAppControlActive -ModuleName AppControl -Times 0 -Exactly
        }
    }
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot "..\lib"
        Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
        function global:Get-LocalGroup { throw 'not found' }
    }

    Context "New-OpenPathNonAdminAppLockerPolicySpec" -Tag 'AppControlShardB2' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        }

        BeforeEach {
            Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
            Mock Get-OpenPathInboxPackagedAppProbePackages { @() } -ModuleName AppControl
            Mock Get-Command { [pscustomobject]@{ Name = $Name } } `
                -ModuleName AppControl `
                -ParameterFilter {
                    $Name -in @(
                        'Test-AppLockerPolicy',
                        'Get-LocalGroup',
                        'Get-LocalGroupMember',
                        'Get-CimInstance'
                    )
                }
        }

        It "Defaults non-admin users to Firefox-only browser approval plus admin-managed install paths and user-writable deny paths" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            $expectedAllowPaths = @(
                '%WINDIR%\*',
                'C:\OpenPath\*',
                '%PROGRAMFILES%\*',
                '%PROGRAMFILES%\*',
                '%PROGRAMFILES%\WindowsApps\Microsoft.*\*',
                '%PROGRAMFILES%\WindowsApps\MicrosoftWindows.*\*',
                'C:\Program Files\WindowsApps\Microsoft.*\*',
                'C:\Program Files\WindowsApps\MicrosoftWindows.*\*',
                '%PROGRAMFILES%\Mozilla Firefox\firefox.exe',
                '%PROGRAMFILES%\Mozilla Firefox\firefox.exe'
            )
            $expectedDenyPaths = @(
                '%OSDRIVE%\Users\*\Downloads\*',
                '%OSDRIVE%\Users\*\Desktop\*',
                '%OSDRIVE%\Users\*\AppData\Local\Temp\*',
                '%REMOVABLE%\*',
                '%HOT%\*'
            )
            $expectedAlwaysDeniedBrowsers = @(
                '%PROGRAMFILES%\BraveSoftware\Brave-Browser\Application\brave.exe',
                '%PROGRAMFILES%\BraveSoftware\Brave-Browser\Application\brave.exe',
                'C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe',
                'C:\Program Files (x86)\BraveSoftware\Brave-Browser\Application\brave.exe',
                '%OSDRIVE%\Users\*\AppData\Local\BraveSoftware\Brave-Browser\Application\brave.exe',
                '%PROGRAMFILES%\Opera\launcher.exe',
                '%PROGRAMFILES%\Opera\launcher.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Programs\Opera\launcher.exe',
                '%PROGRAMFILES%\Opera\opera.exe',
                '%PROGRAMFILES%\Opera\opera.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Programs\Opera\opera.exe',
                '%PROGRAMFILES%\Vivaldi\Application\vivaldi.exe',
                '%PROGRAMFILES%\Vivaldi\Application\vivaldi.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Vivaldi\Application\vivaldi.exe',
                '%PROGRAMFILES%\Tor Browser\Browser\firefox.exe',
                '%PROGRAMFILES%\Tor Browser\Browser\firefox.exe',
                '%PROGRAMFILES%\Chromium\Application\chrome.exe',
                '%PROGRAMFILES%\Chromium\Application\chrome.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Chromium\Application\chrome.exe',
                '%PROGRAMFILES%\Chromium\Application\chromium.exe',
                '%PROGRAMFILES%\Chromium\Application\chromium.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Chromium\Application\chromium.exe',
                '%PROGRAMFILES%\Ungoogled Chromium\Application\chrome.exe',
                '%PROGRAMFILES%\Ungoogled Chromium\Application\chrome.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Ungoogled Chromium\Application\chrome.exe',
                '%PROGRAMFILES%\Ungoogled Chromium\Application\chromium.exe',
                '%PROGRAMFILES%\Ungoogled Chromium\Application\chromium.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Ungoogled Chromium\Application\chromium.exe',
                '%PROGRAMFILES%\Floorp\floorp.exe',
                '%PROGRAMFILES%\Floorp\floorp.exe',
                '%OSDRIVE%\Users\*\AppData\Local\Floorp\floorp.exe',
                '%PROGRAMFILES%\Internet Explorer\iexplore.exe',
                '%PROGRAMFILES%\Internet Explorer\iexplore.exe',
                'C:\Program Files\Internet Explorer\iexplore.exe',
                'C:\Program Files (x86)\Internet Explorer\iexplore.exe'
            )

            $spec.RestrictedSid | Should -Be 'S-1-5-32-545'
            $spec.AdminSid | Should -Be 'S-1-5-32-544'
            $spec.SystemSid | Should -Be 'S-1-5-18'
            $spec.Mode | Should -Be 'Enforced'
            foreach ($path in $expectedAllowPaths) {
                @($spec.AllowPaths) | Should -Contain $path
            }
            @($spec.ApprovedBrowsers) | Should -Contain 'Firefox'
            @($spec.ApprovedBrowsers) | Should -Not -Contain 'Edge'
            @($spec.ApprovedBrowsers) | Should -Not -Contain 'Chrome'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\Program Files\Google\Chrome\Application\chrome.exe'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
            @($spec.UserWritableDenyPaths) | Should -Not -Contain '%USERPROFILE%\AppData\Local\*'
            @($spec.UserWritableDenyPaths) | Should -Not -Contain '%APPDATA%\*'
            @($spec.AllowPaths) | Should -Not -Contain '%OSDRIVE%\Users\*\AppData\Local\*'
            foreach ($path in $expectedAlwaysDeniedBrowsers) {
                @($spec.UnapprovedBrowserDenyPaths) | Should -Contain $path
            }
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\curl.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\nslookup.exe'
            @($spec.BlockedWindowsTools) | Should -Not -Contain '%WINDIR%\System32\ssh.exe'
            @($spec.BlockedWindowsTools) | Should -Not -Contain '%WINDIR%\SysWOW64\ssh.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\OpenSSH\ssh.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\OpenSSH\ssh.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\OpenSSH\scp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\OpenSSH\scp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\OpenSSH\sftp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\OpenSSH\sftp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%OSDRIVE%\Users\*\AppData\Local\Microsoft\WindowsApps\winget.exe'
            # W-1(a): the inbox scripting/transfer hosts that can open a raw socket to an
            # IP literal must be blocked because enforcement is name-only with no transport
            # floor by default. Windows PowerShell lives under WindowsPowerShell\v1.0, so
            # the bare System32\powershell.exe path is intentionally NOT used (it would
            # never match the real binary).
            @($spec.BlockedWindowsTools) | Should -Not -Contain '%WINDIR%\System32\powershell.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell_ise.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell_ise.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%PROGRAMFILES%\PowerShell\7\pwsh.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%PROGRAMFILES%\PowerShell\7\pwsh.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\ftp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\ftp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\System32\tftp.exe'
            @($spec.BlockedWindowsTools) | Should -Contain '%WINDIR%\SysWOW64\tftp.exe'
            # Installed FTP/SFTP/SSH clients reach arbitrary IP literals; the default
            # profile allows %PROGRAMFILES%\*, so their directories need explicit denies.
            @($spec.BlockedWindowsTools) | Should -Contain '%PROGRAMFILES%\FileZilla FTP Client\*'
            @($spec.BlockedWindowsTools) | Should -Contain '%PROGRAMFILES%\WinSCP\*'
            @($spec.BlockedWindowsTools) | Should -Contain '%PROGRAMFILES%\PuTTY\*'
            # Hole 58 Option B2: low-risk DLL/COM/INF loaders denied; rundll32 and msiexec stay allowed.
            foreach ($lolbin in @(
                    '%WINDIR%\System32\regsvr32.exe',
                    '%WINDIR%\SysWOW64\regsvr32.exe',
                    '%WINDIR%\System32\odbcconf.exe',
                    '%WINDIR%\SysWOW64\odbcconf.exe',
                    '%WINDIR%\System32\mavinject.exe',
                    '%WINDIR%\SysWOW64\mavinject.exe',
                    '%WINDIR%\System32\cmstp.exe',
                    '%WINDIR%\SysWOW64\cmstp.exe'
                )) {
                @($spec.BlockedWindowsTools) | Should -Contain $lolbin
            }
            @($spec.BlockedWindowsTools | Where-Object { $_ -match '\\(rundll32|msiexec)\.exe$' }) | Should -BeNullOrEmpty
            # Hole 44/45: legacy .NET Framework and Windows code-execution LOLBins denied in both profiles.
            foreach ($codeTool in @(
                    '%WINDIR%\Microsoft.NET\Framework\*\InstallUtil.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\InstallUtil.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\RegAsm.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\RegAsm.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\RegSvcs.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\RegSvcs.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\MSBuild.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\MSBuild.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\ieexec.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\ieexec.exe',
                    '%WINDIR%\System32\PresentationHost.exe',
                    '%WINDIR%\SysWOW64\PresentationHost.exe',
                    '%WINDIR%\System32\msdt.exe',
                    '%WINDIR%\SysWOW64\msdt.exe'
                )) {
                @($spec.BlockedWindowsTools) | Should -Contain $codeTool
            }
            foreach ($path in $expectedDenyPaths) {
                @($spec.UserWritableDenyPaths) | Should -Contain $path
            }
        }

        It "Uses the configured OpenPath root for runtime allow paths" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'D:\OpenPathLab'

            @($spec.AllowPaths) | Should -Contain 'D:\OpenPathLab\*'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\OpenPath\*'
            # data\ holds user-writable queues inside the allowed runtime root.
            @($spec.UserWritableDenyPaths) | Should -Contain 'D:\OpenPathLab\data\*'
            @($spec.UserWritableDenyPaths) | Should -Not -Contain 'C:\OpenPath\data\*'
        }

        It "Denies the user-writable %WINDIR% subtrees that the runtime base would otherwise allow" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'

            foreach ($path in @(
                    '%WINDIR%\Temp\*',
                    '%WINDIR%\Tasks\*',
                    '%WINDIR%\tracing\*',
                    '%WINDIR%\Registration\CRMLog\*',
                    '%WINDIR%\System32\Tasks\*',
                    '%WINDIR%\System32\Tasks_Migrated\*',
                    '%WINDIR%\System32\Com\dmp\*',
                    '%WINDIR%\System32\FxsTmp\*',
                    '%WINDIR%\System32\Microsoft\Crypto\RSA\MachineKeys\*',
                    '%WINDIR%\System32\spool\drivers\color\*',
                    '%WINDIR%\System32\spool\PRINTERS\*',
                    '%WINDIR%\System32\spool\SERVERS\*',
                    '%WINDIR%\SysWOW64\Tasks\*',
                    '%WINDIR%\SysWOW64\Com\dmp\*',
                    '%WINDIR%\SysWOW64\FxsTmp\*',
                    'C:\OpenPath\data\*'
                )) {
                @($spec.UserWritableDenyPaths) | Should -Contain $path
            }
        }

        It "Rejects an installed policy that lacks any user-writable deny rule" {
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                [xml]$completePolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $completePolicy -Mode 'Enforced' -OpenPathRoot 'C:\OpenPath' | Should -BeTrue

                foreach ($collectionType in @('Exe', 'Script')) {
                    foreach ($path in @('%WINDIR%\Tasks\*', 'C:\OpenPath\data\*')) {
                        [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                        $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $collectionType })[0]
                        $denyRule = @($collection.FilePathRule | Where-Object {
                                $_.GetAttribute('Action') -eq 'Deny' -and
                                $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                                $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                            })[0]
                        $denyRule | Should -Not -BeNullOrEmpty
                        [void]$collection.RemoveChild($denyRule)
                        Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' -OpenPathRoot 'C:\OpenPath' | Should -BeFalse
                    }
                }
            }
        }

        It "Emits the real inbox OpenSSH client paths in Exe deny rules and %WINDIR% allow exceptions" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $exe = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
            $restrictedWindowsAllow = @($exe.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })[0]
            $restrictedWindowsAllow | Should -Not -BeNullOrEmpty
            $exceptions = @($restrictedWindowsAllow.Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })

            foreach ($path in @(
                    '%WINDIR%\System32\OpenSSH\ssh.exe',
                    '%WINDIR%\SysWOW64\OpenSSH\ssh.exe',
                    '%WINDIR%\System32\OpenSSH\scp.exe',
                    '%WINDIR%\SysWOW64\OpenSSH\scp.exe',
                    '%WINDIR%\System32\OpenSSH\sftp.exe',
                    '%WINDIR%\SysWOW64\OpenSSH\sftp.exe'
                )) {
                @($spec.BlockedWindowsTools) | Should -Contain $path
                $denyRules = @($exe.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                    })
                $denyRules.Count | Should -Be 1
                $denyRules[0].GetAttribute('UserOrGroupSid') | Should -Be $spec.RestrictedSid
                $exceptions | Should -Contain $path
            }
            @($spec.BlockedWindowsTools) | Should -Not -Contain '%WINDIR%\System32\ssh.exe'
            @($spec.BlockedWindowsTools) | Should -Not -Contain '%WINDIR%\SysWOW64\ssh.exe'
        }

        It "Rejects an installed policy that has the legacy bare ssh.exe rule instead of the real OpenSSH client path" {
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                $currentTools = @($spec.BlockedWindowsTools)
                $spec.BlockedWindowsTools = @(
                    $currentTools | Where-Object { $_ -ne '%WINDIR%\System32\OpenSSH\ssh.exe' }
                ) + @('%WINDIR%\System32\ssh.exe')
                [xml]$legacyPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec

                $exe = @($legacyPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
                @($exe.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\System32\ssh.exe'
                    }).Count | Should -Be 1
                @($exe.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\System32\OpenSSH\ssh.exe'
                    }).Count | Should -Be 0
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $legacyPolicy -Mode 'Enforced' -OpenPathRoot 'C:\OpenPath' | Should -BeFalse
            }
        }

        It "Rejects an installed policy that lacks a blocked inbox tool deny rule" {
            # A machine installed before powershell_ise.exe joined BlockedWindowsTools
            # must read as invalid so the watchdog re-applies the policy.
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                foreach ($path in @(
                        '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell_ise.exe',
                        '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe',
                        '%WINDIR%\System32\OpenSSH\ssh.exe',
                        '%WINDIR%\SysWOW64\OpenSSH\ssh.exe',
                        '%WINDIR%\System32\OpenSSH\scp.exe',
                        '%WINDIR%\SysWOW64\OpenSSH\scp.exe',
                        '%WINDIR%\System32\OpenSSH\sftp.exe',
                        '%WINDIR%\SysWOW64\OpenSSH\sftp.exe',
                        '%PROGRAMFILES%\FileZilla FTP Client\*',
                        '%WINDIR%\System32\regsvr32.exe',
                        '%WINDIR%\SysWOW64\regsvr32.exe',
                        '%WINDIR%\System32\odbcconf.exe',
                        '%WINDIR%\SysWOW64\odbcconf.exe',
                        '%WINDIR%\System32\mavinject.exe',
                        '%WINDIR%\SysWOW64\mavinject.exe',
                        '%WINDIR%\System32\cmstp.exe',
                        '%WINDIR%\SysWOW64\cmstp.exe',
                        '%WINDIR%\Microsoft.NET\Framework\*\InstallUtil.exe',
                        '%WINDIR%\Microsoft.NET\Framework64\*\MSBuild.exe',
                        '%WINDIR%\Microsoft.NET\Framework\*\RegAsm.exe',
                        '%WINDIR%\Microsoft.NET\Framework64\*\RegSvcs.exe',
                        '%WINDIR%\Microsoft.NET\Framework\*\ieexec.exe',
                        '%WINDIR%\System32\PresentationHost.exe',
                        '%WINDIR%\System32\msdt.exe'
                    )) {
                    [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                    $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
                    $denyRule = @($collection.FilePathRule | Where-Object {
                            $_.GetAttribute('Action') -eq 'Deny' -and
                            $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                            $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                        })[0]
                    $denyRule | Should -Not -BeNullOrEmpty
                    [void]$collection.RemoveChild($denyRule)
                    Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' -OpenPathRoot 'C:\OpenPath' | Should -BeFalse
                }
            }
        }

        It "Denies unapproved Edge by signature so copies outside Edge\Application stay blocked (<ProfileName>)" -ForEach @(
            @{ ProfileName = 'ManagedBrowserCompatibility' }
            @{ ProfileName = 'StrictApplicationAllowlist' }
        ) {
            # Edge also ships msedge.exe in EdgeCore\<version>, EdgeCore\Optimized and
            # Edge\Application\<version>, all of them under the %PROGRAMFILES%\* allow.
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile $ProfileName
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $exeCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
            $denyRules = @($exeCollection.FilePublisherRule | Where-Object { $null -ne $_ -and $_.GetAttribute('Action') -eq 'Deny' })

            $denyRules.Count | Should -Be 1
            $denyRules[0].GetAttribute('UserOrGroupSid') | Should -Be $spec.RestrictedSid
            $condition = $denyRules[0].Conditions.FilePublisherCondition
            $condition.GetAttribute('PublisherName') | Should -BeExactly 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            $condition.GetAttribute('ProductName') | Should -BeExactly 'MICROSOFT EDGE'
            # Only the browser: WebView2 (MSEDGEWEBVIEW2.EXE) must stay runnable for other apps.
            $condition.GetAttribute('BinaryName') | Should -BeExactly 'MSEDGE.EXE'
            $condition.BinaryVersionRange.GetAttribute('LowSection') | Should -Be '*'
            $condition.BinaryVersionRange.GetAttribute('HighSection') | Should -Be '*'
        }

        It "Omits the Edge signature deny when Edge is explicitly approved" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -ApprovedBrowsers @('Firefox', 'Edge')
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $exeCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]

            @($exeCollection.FilePublisherRule | Where-Object { $null -ne $_ -and $_.GetAttribute('Action') -eq 'Deny' }).Count | Should -Be 0
        }

        It "Rejects an installed policy that lacks the Edge signature deny rule" {
            # A machine installed before this rule existed must read as invalid so the
            # watchdog re-applies the policy; otherwise EdgeCore stays runnable there.
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' -OpenPathRoot 'C:\OpenPath' | Should -BeTrue

                $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
                foreach ($denyRule in @($collection.FilePublisherRule | Where-Object { $null -ne $_ -and $_.GetAttribute('Action') -eq 'Deny' })) {
                    [void]$collection.RemoveChild($denyRule)
                }
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' -OpenPathRoot 'C:\OpenPath' | Should -BeFalse
            }
        }

        It "Allows protected Microsoft WindowsApps launchers and admin-managed Program Files without approving unmanaged browsers" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $exeCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
            $allowRules = @($exeCollection.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545'
                })
            $allowedPaths = @($allowRules | ForEach-Object { $_.Conditions.FilePathCondition.GetAttribute('Path') })

            $allowedPaths | Should -Contain '%PROGRAMFILES%\WindowsApps\Microsoft.*\*'
            $allowedPaths | Should -Contain '%PROGRAMFILES%\WindowsApps\MicrosoftWindows.*\*'
            $allowedPaths | Should -Contain 'C:\Program Files\WindowsApps\Microsoft.*\*'
            $allowedPaths | Should -Contain 'C:\Program Files\WindowsApps\MicrosoftWindows.*\*'
            $allowedPaths | Should -Contain '%PROGRAMFILES%\*'
            $allowedPaths | Should -Contain '%PROGRAMFILES%\*'

            $denyRules = @($exeCollection.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Deny' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545'
                })
            $deniedPaths = @($denyRules | ForEach-Object { $_.Conditions.FilePathCondition.GetAttribute('Path') })
            $deniedPaths | Should -Contain '%PROGRAMFILES%\BraveSoftware\Brave-Browser\Application\brave.exe'
            $deniedPaths | Should -Contain '%PROGRAMFILES%\Internet Explorer\iexplore.exe'
        }

        It "Allows future explicit Edge approval without approving Chrome" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -ApprovedBrowsers @('Firefox', 'Edge')

            @($spec.ApprovedBrowsers) | Should -Contain 'Firefox'
            @($spec.ApprovedBrowsers) | Should -Contain 'Edge'
            @($spec.ApprovedBrowsers) | Should -Not -Contain 'Chrome'
            @($spec.AllowPaths) | Should -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Contain 'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Contain 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\Program Files\Google\Chrome\Application\chrome.exe'
            @($spec.AllowPaths) | Should -Not -Contain 'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Not -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Not -Contain '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Not -Contain 'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Not -Contain 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files\Google\Chrome\Application\chrome.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
        }

        It "Denies Firefox when it is not an approved student browser" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -ApprovedBrowsers @('Edge')

            @($spec.ApprovedBrowsers) | Should -Contain 'Edge'
            @($spec.ApprovedBrowsers) | Should -Not -Contain 'Firefox'
            @($spec.AllowPaths) | Should -Not -Contain '%PROGRAMFILES%\Mozilla Firefox\firefox.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Mozilla Firefox\firefox.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain '%PROGRAMFILES%\Mozilla Firefox\firefox.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files\Mozilla Firefox\firefox.exe'
            @($spec.UnapprovedBrowserDenyPaths) | Should -Contain 'C:\Program Files (x86)\Mozilla Firefox\firefox.exe'
        }

        It "Supports AuditOnly mode without changing the target group" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode 'AuditOnly'

            $spec.Mode | Should -Be 'AuditOnly'
            $spec.RestrictedSid | Should -Be 'S-1-5-32-545'
        }

        It "Scopes user Deny and Allow rules to the restricted group SID when the group exists" {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' } -ModuleName AppControl
            $spec = New-OpenPathNonAdminAppLockerPolicySpec
            $spec.RestrictedSid | Should -Be 'S-1-5-21-10-20-30-4242'

            $xml = New-OpenPathAppLockerPolicyXml -Spec $spec
            $xml | Should -Match 'S-1-5-21-10-20-30-4242'
            $xml | Should -Not -Match ([regex]::Escape('S-1-5-32-545'))
        }

        It "Generates AppLocker rule ids without braces for GuidType compatibility" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            $rules = @($policy.AppLockerPolicy.RuleCollection.FilePathRule | Where-Object { $null -ne $_ })
            $rules.Count | Should -BeGreaterThan 0
            foreach ($rule in $rules) {
                $ruleId = $rule.GetAttribute('Id')
                $ruleId | Should -Match '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
                $ruleId | Should -Not -Match '^\{'
            }
        }

        It "Generates Appx FilePublisherRules instead of leaving packaged apps NotConfigured" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            $policyXml = New-OpenPathAppLockerPolicyXml -Spec $spec
            $policyXml | Should -Not -Match '<RuleCollection Type="Appx" EnforcementMode="NotConfigured"'
            $policyXml | Should -Match '<RuleCollection Type="Appx" EnforcementMode="Enabled">'
            [xml]$policy = $policyXml

            $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
            $appxCollection | Should -Not -BeNullOrEmpty
            $appxCollection.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            $appxCollection.GetAttribute('EnforcementMode') | Should -Not -Be 'NotConfigured'

            $publisherNames = @(Get-OpenPathMicrosoftAppxPublisherNames)
            $publisherNames | Should -Contain 'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'

            $rules = @($appxCollection.FilePublisherRule)
            $allowRules = @($rules | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -eq '*'
                })
            # One exact-DN allow per Microsoft signer name; AppLocker matches the
            # full distinguished name, not a bare organization value.
            $allowRules.Count | Should -Be $publisherNames.Count
            foreach ($publisherName in $publisherNames) {
                $matching = @($allowRules | Where-Object {
                        $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $publisherName
                    })
                $matching.Count | Should -Be 1
                $matching[0].Conditions.FilePublisherCondition.BinaryVersionRange.GetAttribute('LowSection') | Should -Be '*'
                $matching[0].Conditions.FilePublisherCondition.BinaryVersionRange.GetAttribute('HighSection') | Should -Be '*'
            }
            # The legacy bare value matched no real Microsoft package.
            @($allowRules | Where-Object {
                    $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq 'O=MICROSOFT CORPORATION'
                }).Count | Should -Be 0
        }

        It "Does not emit a global Appx allow with PublisherName wildcard and ProductName wildcard" {
            # Finding #10: a ProductName='*' allow under PublisherName='*' lets a standard user run
            # any sideloaded packaged app, bypassing the per-product Edge denies.
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]

            $globalWildcardAllowRules = @($appxCollection.FilePublisherRule | Where-Object {
                $_.GetAttribute('Action') -eq 'Allow' -and
                $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq '*' -and
                $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
            })
            $globalWildcardAllowRules.Count | Should -Be 0

            # Exact Microsoft signer DN allows take its place: never the bare
            # organization value that matched no package, and never '*'.
            $microsoftAllowRules = @($appxCollection.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
                })
            $microsoftAllowRules.Count | Should -Be @(Get-OpenPathMicrosoftAppxPublisherNames).Count
            foreach ($allowRule in $microsoftAllowRules) {
                $allowRule.Conditions.FilePublisherCondition.GetAttribute('PublisherName') |
                    Should -Not -Be 'O=MICROSOFT CORPORATION'
                $allowRule.Conditions.FilePublisherCondition.GetAttribute('PublisherName') |
                    Should -Not -Be '*'
            }
        }

        It "Generates Appx denies for unapproved Edge products while preserving the signed packaged-app allow" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]

            $appxCollection.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            $microsoftAllowRules = @($appxCollection.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
                })
            $microsoftAllowRules.Count | Should -Be @(Get-OpenPathMicrosoftAppxPublisherNames).Count
            foreach ($allowRule in $microsoftAllowRules) {
                @(Get-OpenPathMicrosoftAppxPublisherNames) |
                    Should -Contain $allowRule.Conditions.FilePublisherCondition.GetAttribute('PublisherName')
            }

            $deniedProducts = @(
                $appxCollection.FilePublisherRule |
                    Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545'
                    } |
                    ForEach-Object { $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') }
            )
            $deniedProducts | Should -Contain 'Microsoft.MicrosoftEdge'
            $deniedProducts | Should -Contain 'Microsoft.MicrosoftEdge.Stable'
        }

        It "Omits Edge Appx denies when Edge is explicitly approved" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -ApprovedBrowsers @('Firefox', 'Edge')
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]

            $deniedProducts = @(
                $appxCollection.FilePublisherRule |
                    Where-Object { $_.GetAttribute('Action') -eq 'Deny' } |
                    ForEach-Object { $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') }
            )
            $deniedProducts | Should -Not -Contain 'Microsoft.MicrosoftEdge'
            $deniedProducts | Should -Not -Contain 'Microsoft.MicrosoftEdge.Stable'
        }

        It "W-1(a): blocks socket-capable inbox interpreters wherever their allow path lives, including pwsh under Program Files" {
            # The bypass: powershell.exe -c Invoke-WebRequest -Uri https://<IP>/ reaches any
            # IP and spoofs the Host header, because enforcement is name-only with no
            # transport floor by default. pwsh.exe lives under %PROGRAMFILES%\PowerShell\7,
            # which is covered by the %PROGRAMFILES%\* allow -- that allow does NOT carry the
            # %WINDIR% exception list -- so an explicit non-admin Deny is required.
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $exeCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]

            $nonAdminDenyPaths = @(
                $exeCollection.FilePathRule |
                    Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545'
                    } |
                    ForEach-Object { $_.Conditions.FilePathCondition.GetAttribute('Path') }
            )

            foreach ($blockedTool in @(
                    '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe',
                    '%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe',
                    '%PROGRAMFILES%\PowerShell\7\pwsh.exe',
                    '%PROGRAMFILES%\PowerShell\7\pwsh.exe',
                    '%WINDIR%\System32\ftp.exe',
                    '%WINDIR%\System32\tftp.exe',
                    '%WINDIR%\System32\curl.exe'
                )) {
                $nonAdminDenyPaths | Should -Contain $blockedTool
            }

            # The %WINDIR%\* allow exception mechanism for the WINDIR tools is preserved.
            $windirAllowRule = @($exeCollection.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })[0]
            $windirAllowRule | Should -Not -BeNullOrEmpty
            $windirExceptionPaths = @($windirAllowRule.Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
            $windirExceptionPaths | Should -Contain '%WINDIR%\System32\curl.exe'
            $windirExceptionPaths | Should -Contain '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe'
        }

        It "keeps the protected Windows runtime base for service SIDs in compatibility mode" {
            # DWM (DWM-1) and FONTDRVHOST (UMFD-*) run as service SIDs that are
            # neither administrators nor SYSTEM. Without the S-1-1-0 runtime
            # base every boot of an installed machine floods the AppLocker
            # channel with 8004 denials, the logon UI never comes up, and the
            # denied-process retry storm exhausts the guest.
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $exeCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]

                $runtimeBaseRules = @($exeCollection.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                    })
                $runtimeBaseRules.Count | Should -Be 1
                $runtimeBaseExceptions = @($runtimeBaseRules[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
                $runtimeBaseExceptions | Should -Contain '%WINDIR%\Temp\*'

                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' | Should -BeTrue

                [void]$exeCollection.RemoveChild($runtimeBaseRules[0])
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' | Should -BeFalse
            }
        }

        It "W-2: denies the parallel-network-stack Microsoft Appx packages while preserving the signed allow" {
            # The blanket O=MICROSOFT CORPORATION* / ProductName='*' allow lets WSL, Windows
            # Terminal, and the OpenSSH/Telnet Appx run -- each a parallel unfiltered network
            # stack. Deny beats Allow in AppLocker, so explicit per-product denies neutralise
            # them without removing the broad allow that keeps inbox/Store apps usable.
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            $spec.AlwaysDeniedAppxProducts | Should -Contain 'Microsoft.WSL'
            $spec.AlwaysDeniedAppxProducts | Should -Contain 'Microsoft.WindowsTerminal'
            $spec.AlwaysDeniedAppxProducts | Should -Contain 'Microsoft.OpenSSHClient'

            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]

            $deniedProducts = @(
                $appxCollection.FilePublisherRule |
                    Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545'
                    } |
                    ForEach-Object { $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') }
            )
            foreach ($product in @($spec.AlwaysDeniedAppxProducts)) {
                $deniedProducts | Should -Contain $product
            }

            # The exact-DN Microsoft-signed allows are still present in their place.
            $microsoftAllowRules = @($appxCollection.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
                })
            $microsoftAllowRules.Count | Should -Be @(Get-OpenPathMicrosoftAppxPublisherNames).Count
        }

        It "W-2: keeps the parallel-network-stack Appx denies even when Edge is approved" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -ApprovedBrowsers @('Firefox', 'Edge')
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
            $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]

            $deniedProducts = @(
                $appxCollection.FilePublisherRule |
                    Where-Object { $_.GetAttribute('Action') -eq 'Deny' } |
                    ForEach-Object { $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') }
            )
            # Edge denies are dropped (Edge approved) but the parallel-stack denies remain.
            $deniedProducts | Should -Not -Contain 'Microsoft.MicrosoftEdge'
            $deniedProducts | Should -Contain 'Microsoft.WSL'
            $deniedProducts | Should -Contain 'Microsoft.OpenSSHClient'
        }

        It "W-2: boundary policy validator requires the parallel-network-stack Appx denies" {
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

                # A correct policy passes the boundary validator.
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' | Should -BeTrue

                # Stripping the WSL deny must make the boundary validator fail.
                $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
                $wslDeny = @($appxCollection.FilePublisherRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'Microsoft.WSL'
                    })[0]
                [void]$appxCollection.RemoveChild($wslDeny)
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' | Should -BeFalse
            }
        }

        It "exposes only complete Microsoft signer DNs for the packaged-app allow" {
            $publisherNames = @(Get-OpenPathMicrosoftAppxPublisherNames)
            $publisherNames.Count | Should -BeGreaterThan 0
            $publisherNames | Should -Contain 'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            $publisherNames | Should -Contain 'CN=Microsoft Windows, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
            foreach ($publisherName in $publisherNames) {
                ([string]$publisherName) | Should -Match 'O=MICROSOFT CORPORATION|O=Microsoft Corporation'
                ([string]$publisherName) | Should -Not -Match '[*?]'
            }

            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            @($spec.MicrosoftAppxPublisherNames) | Should -Be $publisherNames
        }

        It "requires every Microsoft signer DN allow and rejects the legacy bare publisher value" {
            InModuleScope AppControl {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                $publisherNames = @(Get-OpenPathMicrosoftAppxPublisherNames)

                # Removing any single Microsoft DN allow must fail the boundary
                # validator: partial Microsoft coverage is not sufficient.
                foreach ($publisherName in $publisherNames) {
                    [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec
                    $appxCollection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
                    $rule = @($appxCollection.FilePublisherRule | Where-Object {
                            $_.GetAttribute('Action') -eq 'Allow' -and
                            $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                            $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $publisherName
                        })[0]
                    $rule | Should -Not -BeNullOrEmpty
                    [void]$appxCollection.RemoveChild($rule)
                    Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -Mode 'Enforced' | Should -BeFalse
                }

                # The legacy bare organization value must not satisfy the
                # compatibility validator even when it is the only allow left.
                [xml]$legacyPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                $legacyAppx = @($legacyPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
                foreach ($allowRule in @($legacyAppx.FilePublisherRule | Where-Object {
                            $_.GetAttribute('Action') -eq 'Allow' -and
                            $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0'
                        })) {
                    [void]$legacyAppx.RemoveChild($allowRule)
                }
                $bareRule = [xml](New-OpenPathFilePublisherRuleXml `
                        -Name 'OpenPath non-admin app control Appx users allow Microsoft signed packaged apps' `
                        -Sid 'S-1-1-0' -Action 'Allow' -PublisherName 'O=MICROSOFT CORPORATION' `
                        -ProductName '*' -BinaryName '*')
                [void]$legacyAppx.AppendChild($legacyPolicy.ImportNode($bareRule.DocumentElement, $true))
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $legacyPolicy -Mode 'Enforced' | Should -BeFalse
            }
        }

        It "Generates non-admin deny rules for user-writable paths before user allow rules in Exe and Script collections" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            foreach ($collectionType in @('Exe', 'Script')) {
                $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $collectionType })[0]
                $rules = @($collection.FilePathRule)

                foreach ($path in @($spec.UserWritableDenyPaths)) {
                    $matchingRules = @($rules | Where-Object {
                            $_.GetAttribute('Action') -eq 'Deny' -and
                            $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545' -and
                            $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                        })
                    $matchingRules.Count | Should -Be 1
                }

                $firstUserAllowIndex = -1
                $lastUserDenyIndex = -1
                for ($index = 0; $index -lt $rules.Count; $index++) {
                    $rule = $rules[$index]
                    if ($rule.GetAttribute('UserOrGroupSid') -ne 'S-1-5-32-545') {
                        continue
                    }
                    if ($rule.GetAttribute('Action') -eq 'Allow' -and $firstUserAllowIndex -eq -1) {
                        $firstUserAllowIndex = $index
                    }
                    if ($rule.GetAttribute('Action') -eq 'Deny') {
                        $lastUserDenyIndex = $index
                    }
                }
                $lastUserDenyIndex | Should -BeLessThan $firstUserAllowIndex
            }
        }

        It "Preserves administrator and SYSTEM allow-all rules in generated XML" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            foreach ($collectionType in @('Exe', 'Script')) {
                $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $collectionType })[0]
                $rules = @($collection.FilePathRule)

                foreach ($sid in @('S-1-5-32-544', 'S-1-5-18')) {
                    $matchingRules = @($rules | Where-Object {
                            $_.GetAttribute('Action') -eq 'Allow' -and
                            $_.GetAttribute('UserOrGroupSid') -eq $sid -and
                            $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '*'
                        })
                    $matchingRules.Count | Should -Be 1
                }
            }
        }

        It "Sets generated rule collection enforcement to AuditOnly when requested" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode 'AuditOnly'
            [xml]$policy = New-OpenPathAppLockerPolicyXml -Spec $spec

            foreach ($collectionType in @('Exe', 'Script', 'Appx')) {
                $collection = @($policy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $collectionType })[0]
                $collection.GetAttribute('EnforcementMode') | Should -Be 'AuditOnly'
            }
        }

        It "Merges OpenPath rules while preserving non-OpenPath rules" {
            [xml]$currentPolicy = @'
<AppLockerPolicy Version="1">
    <RuleCollection Type="Exe" EnforcementMode="Enabled">
      <FilePathRule Id="11111111-1111-1111-1111-111111111111" Name="Vendor allow" Description="Existing rule" UserOrGroupSid="S-1-5-32-545" Action="Allow">
        <Conditions><FilePathCondition Path="C:\Vendor\*" /></Conditions>
      </FilePathRule>
      <FilePathRule Id="22222222-2222-2222-2222-222222222222" Name="OpenPath non-admin app control stale" Description="Managed by OpenPath" UserOrGroupSid="S-1-5-32-545" Action="Allow">
        <Conditions><FilePathCondition Path="C:\OldOpenPath\*" /></Conditions>
      </FilePathRule>
    </RuleCollection>
    <RuleCollection Type="Script" EnforcementMode="Enabled" />
    <RuleCollection Type="Appx" EnforcementMode="NotConfigured">
      <FilePublisherRule Id="33333333-3333-3333-3333-333333333333" Name="Vendor packaged allow" Description="Existing rule" UserOrGroupSid="S-1-1-0" Action="Allow">
        <Conditions><FilePublisherCondition PublisherName="CN=Vendor" ProductName="VendorApp" BinaryName="*"><BinaryVersionRange LowSection="*" HighSection="*" /></FilePublisherCondition></Conditions>
      </FilePublisherRule>
    </RuleCollection>
</AppLockerPolicy>
'@
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$openPathPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec

            $mergedPolicy = Merge-OpenPathAppLockerPolicyXml -CurrentPolicy $currentPolicy -OpenPathPolicy $openPathPolicy
            $exeRules = @($mergedPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' }).FilePathRule
            $ruleNames = @($exeRules | ForEach-Object { $_.GetAttribute('Name') })

            $ruleNames | Should -Contain 'Vendor allow'
            $ruleNames | Should -Not -Contain 'OpenPath non-admin app control stale'
            @($exeRules | Where-Object { $_.Conditions.FilePathCondition.GetAttribute('Path') -eq 'C:\OldOpenPath\*' }).Count | Should -Be 0
            @($ruleNames | Where-Object { $_ -like 'OpenPath non-admin app control*' }).Count | Should -BeGreaterThan 0

            $appxCollection = @($mergedPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
            $appxCollection.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            $appxRuleNames = @($appxCollection.FilePublisherRule | ForEach-Object { $_.GetAttribute('Name') })
            $appxRuleNames | Should -Contain 'Vendor packaged allow'
            $microsoftPublisherNames = @(Get-OpenPathMicrosoftAppxPublisherNames)
            $microsoftAllowRules = @($appxCollection.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
                })
            # Exact Microsoft signer DN allows replace the legacy bare value.
            $microsoftAllowRules.Count | Should -Be $microsoftPublisherNames.Count
            foreach ($publisherName in $microsoftPublisherNames) {
                @($microsoftAllowRules | Where-Object {
                        $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $publisherName
                    }).Count | Should -Be 1
            }
            $microsoftAllowRules[0].Conditions.FilePublisherCondition.GetAttribute('BinaryName') | Should -Be '*'
            $microsoftAllowRules[0].Conditions.FilePublisherCondition.BinaryVersionRange.GetAttribute('LowSection') | Should -Be '*'
            $microsoftAllowRules[0].Conditions.FilePublisherCondition.BinaryVersionRange.GetAttribute('HighSection') | Should -Be '*'
        }

        It "Merges OpenPath rules into a pristine policy that has no RuleCollection children" {
            # Regression: a machine that has never had AppLocker configured returns
            # '<AppLockerPolicy Version="1" />' with zero RuleCollection children, so
            # $CurrentPolicy.AppLockerPolicy.RuleCollection is a scalar $null. Piping
            # that $null into Where-Object { $_.GetAttribute(...) } ran the filter once
            # with $_ = $null and threw "You cannot call a method on a null-valued
            # expression", which aborted the mandatory installer app-control phase.
            [xml]$currentPolicy = '<AppLockerPolicy Version="1" />'
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
            [xml]$openPathPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec

            { Merge-OpenPathAppLockerPolicyXml -CurrentPolicy $currentPolicy -OpenPathPolicy $openPathPolicy } | Should -Not -Throw

            $mergedPolicy = Merge-OpenPathAppLockerPolicyXml -CurrentPolicy ([xml]'<AppLockerPolicy Version="1" />') -OpenPathPolicy $openPathPolicy
            $exeCollection = @($mergedPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
            $exeCollection | Should -Not -BeNullOrEmpty
            $exeCollection.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            @($exeCollection.FilePathRule | Where-Object { $_.GetAttribute('Name') -like 'OpenPath non-admin app control*' }).Count | Should -BeGreaterThan 0

            $appxCollection = @($mergedPolicy.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
            $appxCollection | Should -Not -BeNullOrEmpty
            $appxCollection.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
        }

        It "Classifies managed AppLocker rules using the rule Name attribute" {
            [xml]$policy = @'
<AppLockerPolicy Version="1">
    <RuleCollection Type="Exe" EnforcementMode="Enabled">
      <FilePathRule Id="11111111-1111-1111-1111-111111111111" Name="OpenPath non-admin app control stale" Description="Managed by OpenPath" UserOrGroupSid="S-1-5-32-545" Action="Allow">
        <Conditions><FilePathCondition Path="C:\OldOpenPath\*" /></Conditions>
      </FilePathRule>
      <FilePathRule Id="22222222-2222-2222-2222-222222222222" Name="Vendor allow" Description="Existing rule" UserOrGroupSid="S-1-5-32-545" Action="Allow">
        <Conditions><FilePathCondition Path="C:\Vendor\*" /></Conditions>
      </FilePathRule>
    </RuleCollection>
</AppLockerPolicy>
'@
            $rules = @($policy.AppLockerPolicy.RuleCollection.ChildNodes)

            InModuleScope AppControl -Parameters @{ ManagedRule = $rules[0]; VendorRule = $rules[1] } {
                $ManagedRule.LocalName | Should -Be 'FilePathRule'
                Get-OpenPathAppLockerRuleName -Rule $ManagedRule | Should -Be 'OpenPath non-admin app control stale'
                Test-OpenPathAppLockerRuleManaged -Rule $ManagedRule | Should -BeTrue
                Test-OpenPathAppLockerRuleManaged -Rule $VendorRule | Should -BeFalse
            }
        }

        It "Uses AppLocker rule Name attributes for active detection and removal" {
            $moduleContent = Get-Content (Join-Path $PSScriptRoot "..\lib\AppControl.psm1") -Raw

            $moduleContent | Should -Match '(?s)function Test-OpenPathFilePathRulePresent.*?Test-OpenPathAppLockerRuleManaged -Rule \$_'
            $moduleContent | Should -Match '(?s)function Test-OpenPathFilePublisherRulePresent.*?Test-OpenPathAppLockerRuleManaged -Rule \$_'
            $moduleContent | Should -Match '(?s)function Get-OpenPathNonAdminAppControlHealth.*?Test-OpenPathAppLockerBoundaryPolicy'
            $moduleContent | Should -Match '(?s)function Test-OpenPathNonAdminAppControlActive.*?Get-OpenPathNonAdminAppControlHealth'
            $moduleContent | Should -Match '(?s)function Remove-OpenPathNonAdminAppControl.*?if \(Test-OpenPathAppLockerRuleManaged -Rule \$rule\)'
            $moduleContent | Should -Not -Match '\$rule\.Name -like "\$script:OpenPathAppControlRulePrefix\*"'
            $moduleContent | Should -Not -Match '\$_\.Name -like "\$script:OpenPathAppControlRulePrefix\*"'
        }

        It "Uses backup and validation when applying AppLocker policy" {
            $moduleContent = Get-Content (Join-Path $PSScriptRoot "..\lib\AppControl.psm1") -Raw

            Assert-ContentContainsAll -Content $moduleContent -Needles @(
                'applocker-backup.xml',
                'Merge-OpenPathAppLockerPolicyXml',
                'Get-OpenPathAppLockerRuleName',
                'Test-OpenPathAppLockerRuleManaged',
                'if (@($sourceCollection.ChildNodes).Count -eq 0)',
                '$appLockerBackupPath = Join-Path (Join-Path $OpenPathRoot ''data'') ''applocker-backup.xml''',
                'Set-Content -Path $appLockerBackupPath',
                'Test-OpenPathNonAdminAppControlActive',
                'Set-AppLockerPolicy -XMLPolicy $appLockerBackupPath'
            )
        }

        It "Fails closed without modifying AppLocker when administrator detection is false" {
            if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) {
                function global:Set-AppLockerPolicy { param($XMLPolicy) }
            }

            Mock Test-AdminPrivileges { $false } -ModuleName AppControl
            Mock Set-AppLockerPolicy { throw 'AppLocker mutation must not be attempted' } -ModuleName AppControl

            New-TestAppControlInstalledConfig -Root $TestDrive
            Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -Mode Enforced -ApprovedBrowsers @('Firefox') -Confirm:$false | Should -BeFalse
            Should -Invoke Set-AppLockerPolicy -ModuleName AppControl -Times 0 -Exactly
        }

        It "preserves the first health cause when internal policy restore succeeds or fails" {
            foreach ($restoreFails in @($false, $true)) {
                $diagnosticPath = Join-Path $TestDrive "appcontrol-diagnostic-$restoreFails.json"
                $global:opSetPolicyCalls = 0
                $global:opRestoreFails = $restoreFails
                function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml) }
                function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) }

                Mock Test-AdminPrivileges { $true } -ModuleName AppControl
                Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' } -ModuleName AppControl
                Mock New-OpenPathNonAdminAppLockerPolicySpec { [pscustomobject]@{} } -ModuleName AppControl
                Mock New-OpenPathAppLockerPolicyXml { '<AppLockerPolicy Version="1" />' } -ModuleName AppControl
                Mock Merge-OpenPathAppLockerPolicyXml { [xml]'<AppLockerPolicy Version="1" />' } -ModuleName AppControl
                Mock Invoke-OpenPathAppControlPolicyConverterActivation {
                    [pscustomobject]@{ status = 'observed'; code = 'task-run-observed' }
                } -ModuleName AppControl
                Mock Set-AppLockerPolicy {
                    $global:opSetPolicyCalls++
                    if ($global:opSetPolicyCalls -eq 2 -and $global:opRestoreFails) {
                        throw 'injected restore failure'
                    }
                } -ModuleName AppControl
                Mock Get-OpenPathNonAdminAppControlHealth {
                    [pscustomobject][ordered]@{
                        Healthy = $false
                        Mode = 'Enforced'
                        ReasonCodes = @('appcontrol_restricted_target_missing')
                        RestrictedTargetDetail = 'group-empty'
                        GroupSid = 'S-1-5-21-10-20-30-4242'
                        TargetSid = ''
                        ProfilePath = ''
                        CapabilityAvailable = $true
                        RestrictedTargetValid = $false
                        AppIdentityServiceRunning = $true
                        LocalPolicyPresent = $true
                        LocalPolicyValid = $true
                        EffectivePolicyPresent = $true
                        EffectivePolicyValid = $true
                        RuntimeEvaluationAvailable = $true
                        RuntimeBoundaryValid = $false
                        CleanupAttempted = $false
                        CleanupSucceeded = 'not-observed'
                    }
                } -ModuleName AppControl
                Mock Set-OpenPathAppIdentityServiceAutomatic {} -ModuleName AppControl
                Mock Start-OpenPathAppLockerFilterDriver {} -ModuleName AppControl
                Mock Test-OpenPathAppIdentityServiceRunning { $true } -ModuleName AppControl
                Mock Sync-OpenPathRestrictedGroup { $true } -ModuleName AppControl
                function global:Start-Service {}

                try {
                    New-TestAppControlInstalledConfig -Root $TestDrive
                    $result = Set-OpenPathNonAdminAppControl `
                        -OpenPathRoot $TestDrive `
                        -Mode Enforced `
                        -ApprovedBrowsers @('Firefox') `
                        -DiagnosticStatusPath $diagnosticPath `
                        -Confirm:$false

                    $result | Should -BeFalse
                    $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
                    @($diagnostic.reasonCodes) | Should -Be @('appcontrol_restricted_target_missing')
                    $diagnostic.detail | Should -Be 'group-empty'
                    $diagnostic.internalRollbackAttempted | Should -BeTrue
                    $diagnostic.internalRollbackSucceeded | Should -Be (-not $restoreFails)
                    $diagnostic.targetSid | Should -Be ''
                    $diagnostic.groupSid | Should -Be 'S-1-5-21-10-20-30-4242'
                }
                finally {
                    Remove-Item Function:\Get-AppLockerPolicy, Function:\Set-AppLockerPolicy, Function:\Set-Service, Function:\Start-Service -ErrorAction SilentlyContinue
                    Remove-Item Variable:\opSetPolicyCalls, Variable:\opRestoreFails -ErrorAction SilentlyContinue
                }
            }
        }

        It "records a bounded capability precondition failure without changing the boolean result" {
            $diagnosticPath = Join-Path $TestDrive 'appcontrol-capability-diagnostic.json'
            Mock Test-AdminPrivileges { $true } -ModuleName AppControl
            Mock Test-OpenPathAppControlAvailable { $false } -ModuleName AppControl
            Mock Write-OpenPathAtomicJsonFile { throw 'injected diagnostic serialization failure' } -ModuleName AppControl

            New-TestAppControlInstalledConfig -Root $TestDrive
            $result = Set-OpenPathNonAdminAppControl `
                -OpenPathRoot $TestDrive `
                -DiagnosticStatusPath $diagnosticPath `
                -Confirm:$false

            $result | Should -BeFalse
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
            $diagnostic.stage | Should -Be 'app-control'
            $diagnostic.substep | Should -Be 'capability-check'
            @($diagnostic.reasonCodes) | Should -Be @('appcontrol_capability_unavailable')
            $diagnostic.detail | Should -Be 'not-observed'
            $diagnostic.powerShellProcessArchitecture | Should -Match '^(32-bit|64-bit)$'
            $diagnostic.internalRollbackAttempted | Should -BeFalse
            $diagnostic.internalRollbackSucceeded | Should -Be 'not-observed'
        }

        It "Does not treat a partial managed AppLocker policy as an active browser boundary" {
            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
@'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="11111111-1111-1111-1111-111111111111" Name="OpenPath non-admin app control Exe users allow C-OpenPath" Description="Managed by OpenPath" UserOrGroupSid="S-1-5-32-545" Action="Allow">
      <Conditions><FilePathCondition Path="C:\OpenPath\*" /></Conditions>
    </FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Appx" EnforcementMode="NotConfigured" />
</AppLockerPolicy>
'@
            }
            function global:Get-Service {
                [PSCustomObject]@{ Name = 'AppIDSvc'; Status = 'Running' }
            }

            try {
                Test-OpenPathNonAdminAppControlActive | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Set-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service -ErrorAction SilentlyContinue
            }
        }

        It "Requires AppIDSvc to be running for an active browser boundary" {
            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                New-OpenPathAppLockerPolicyXml -Spec $spec
            }
            function global:Get-Service {
                [PSCustomObject]@{ Name = 'AppIDSvc'; Status = 'Stopped' }
            }

            try {
                Test-OpenPathNonAdminAppControlActive | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Set-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service -ErrorAction SilentlyContinue
            }
        }

        It "Returns false when effective AppLocker policy is empty or missing collections" {
            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Effective, [switch]$Xml)
                if ($Effective) {
                    return '<AppLockerPolicy Version="1" />'
                }
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                return (New-OpenPathAppLockerPolicyXml -Spec $spec)
            }
            function global:Get-Service {
                [PSCustomObject]@{ Name = 'AppIDSvc'; Status = 'Running' }
            }

            try {
                Test-OpenPathNonAdminAppControlActive | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Set-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service -ErrorAction SilentlyContinue
            }
        }

        It "Returns false when Test-AppLockerPolicy allows an arbitrary user-writable executable by default" {
            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Effective, [switch]$Xml)
                if ($Xml) {
                    $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                    return (New-OpenPathAppLockerPolicyXml -Spec $spec)
                }
                return [pscustomobject]@{
                    RuleCollections = @([pscustomobject]@{ Type = 'Exe' }, [pscustomobject]@{ Type = 'Appx' })
                }
            }
            function global:Get-Service {
                [PSCustomObject]@{ Name = 'AppIDSvc'; Status = 'Running' }
            }
            function global:Test-AppLockerPolicy {
                param($Path, $User, $XmlPolicy)
                @($Path | ForEach-Object {
                    [pscustomobject]@{
                        FilePath = $_
                        PolicyDecision = 'AllowedByDefault'
                        MatchingRule = $null
                    }
                })
            }

            try {
                Test-OpenPathNonAdminAppControlActive | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Set-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-AppLockerPolicy -ErrorAction SilentlyContinue
            }
        }

        It "Returns true when local and effective policies and Test-AppLockerPolicy validate expected enforcement" {
            Mock Test-OpenPathAppLockerFilterDriverRunning { $true } -ModuleName AppControl
            $global:opLegacyProbeGroupSid = 'S-1-5-21-10-20-30-4242'
            $global:opLegacyProbeStudentSid = 'S-1-5-21-10-20-30-1001'
            $global:opLegacyProbeProfilePath = Join-Path $TestDrive 'legacy-student'
            $global:opLegacyProbeSystemRoot = Join-Path $TestDrive 'legacy-windows'
            $global:opLegacyProbeSourcePath = Join-Path (Join-Path $global:opLegacyProbeSystemRoot 'System32') 'cmd.exe'
            $global:opLegacyPreviousSystemRoot = $env:SystemRoot
            $env:SystemRoot = $global:opLegacyProbeSystemRoot
            New-Item -ItemType Directory -Path $global:opLegacyProbeProfilePath, (Split-Path $global:opLegacyProbeSourcePath -Parent) -Force | Out-Null
            [System.IO.File]::WriteAllBytes($global:opLegacyProbeSourcePath, [byte[]](0x4d, 0x5a, 0x90, 0x00))

            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Effective, [switch]$Xml)
                if ($Xml) {
                    $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                    return (New-OpenPathAppLockerPolicyXml -Spec $spec)
                }
                return [pscustomobject]@{
                    RuleCollections = @([pscustomobject]@{ Type = 'Exe' }, [pscustomobject]@{ Type = 'Appx' })
                }
            }
            function global:Get-Service {
                [PSCustomObject]@{ Name = 'AppIDSvc'; Status = 'Running' }
            }
            function global:Get-LocalGroup {
                param([string]$Name, [string]$SID)
                if ($SID -eq 'S-1-5-32-544') {
                    return [pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = $SID } }
                }
                [pscustomobject]@{ Name = $Name; SID = [pscustomobject]@{ Value = $global:opLegacyProbeGroupSid } }
            }
            function global:Get-LocalGroupMember {
                param([string]$Group)
                if ($Group -eq 'Administrators') { return }
                [pscustomobject]@{ SID = [pscustomobject]@{ Value = $global:opLegacyProbeStudentSid } }
            }
            function global:Get-LocalUser {
                [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = $global:opLegacyProbeStudentSid } }
            }
            function global:Get-CimInstance {
                param([string]$ClassName)
                [pscustomobject]@{ SID = $global:opLegacyProbeStudentSid; LocalPath = $global:opLegacyProbeProfilePath; Special = $false }
            }
            function global:Test-AppLockerPolicy {
                param($Path, $User, $XmlPolicy)
                @($Path | ForEach-Object {
                    $decision = if ($_ -like '*firefox.exe') {
                        'Allowed'
                    } elseif ($_ -like '*msedge.exe') {
                        'Denied'
                    } else {
                        'DeniedByDefault'
                    }
                    [pscustomobject]@{
                        FilePath = $_
                        PolicyDecision = $decision
                        MatchingRule = 'rule'
                    }
                })
            }

            try {
                Mock Get-OpenPathAppControlExistingSamplePaths {
                    param([string[]]$Paths, [string]$Label)
                    @($Paths | Select-Object -First 1)
                } -ModuleName AppControl
                Test-OpenPathNonAdminAppControlActive | Should -BeTrue
            }
            finally {
                if ($null -eq $global:opLegacyPreviousSystemRoot) {
                    Remove-Item Env:SystemRoot -ErrorAction SilentlyContinue
                }
                else {
                    $env:SystemRoot = $global:opLegacyPreviousSystemRoot
                }
                Remove-Item Function:\Set-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-LocalGroupMember -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Item Variable:\opLegacyProbeGroupSid, Variable:\opLegacyProbeStudentSid, Variable:\opLegacyProbeProfilePath, Variable:\opLegacyProbeSystemRoot, Variable:\opLegacyProbeSourcePath, Variable:\opLegacyPreviousSystemRoot -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Effective AppLocker probe validation" -Tag 'AppControlShardB1' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        }

        BeforeEach {
            Mock Test-OpenPathAppLockerFilterDriverRunning { $true } -ModuleName AppControl
            Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
            Mock Get-Command { [pscustomobject]@{ Name = 'Test-AppLockerPolicy' } } `
                -ModuleName AppControl `
                -ParameterFilter { $Name -eq 'Test-AppLockerPolicy' }
            Mock Get-Command { [pscustomobject]@{ Name = $Name } } `
                -ModuleName AppControl `
                -ParameterFilter { $Name -in @('Get-LocalGroup', 'Get-LocalGroupMember', 'Get-LocalUser', 'Get-CimInstance') }
            $global:opProbeGroupSid = 'S-1-5-21-10-20-30-4242'
            $global:opProbeStudentSid = 'S-1-5-21-10-20-30-1001'
            $global:opProbeProfilePath = Join-Path $TestDrive 'different-student'
            $global:opProbeSystemRoot = Join-Path $TestDrive 'windows'
            $global:opProbeSourcePath = Join-Path (Join-Path $global:opProbeSystemRoot 'System32') 'cmd.exe'
            $global:opProbeDecision = 'Denied'
            $global:opProbeThrows = $false
            $global:opProbeNoDecisions = $false
            $global:opObservedProbePaths = @()
            $global:opObservedProbeUsers = @()
            $global:opPreviousSystemRoot = $env:SystemRoot
            $env:SystemRoot = $global:opProbeSystemRoot

            New-Item -ItemType Directory -Path $global:opProbeProfilePath, (Split-Path $global:opProbeSourcePath -Parent) -Force | Out-Null
            [System.IO.File]::WriteAllBytes($global:opProbeSourcePath, [byte[]](0x4d, 0x5a, 0x90, 0x00))

            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Effective, [switch]$Xml)
                if ($Xml) {
                    $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath'
                    return (New-OpenPathAppLockerPolicyXml -Spec $spec)
                }
                return [pscustomobject]@{
                    RuleCollections = @([pscustomobject]@{ Type = 'Exe' }, [pscustomobject]@{ Type = 'Appx' })
                }
            }
            function global:Get-Service {
                [pscustomobject]@{ Name = 'AppIDSvc'; Status = 'Running' }
            }
            function global:Get-LocalGroup {
                param([string]$Name, [string]$SID)
                [pscustomobject]@{ Name = $Name; SID = [pscustomobject]@{ Value = $global:opProbeGroupSid } }
            }
            function global:Get-LocalGroupMember {
                param([string]$Group)
                if ($Group -eq 'OpenPath-Restricted') {
                    return [pscustomobject]@{ SID = [pscustomobject]@{ Value = $global:opProbeStudentSid } }
                }
                return @()
            }
            function global:Get-CimInstance {
                param([string]$ClassName)
                [pscustomobject]@{ SID = $global:opProbeStudentSid; LocalPath = $global:opProbeProfilePath; Special = $false }
            }
            function global:Test-AppLockerPolicy {
                param($Path, $User, $XmlPolicy)
                $global:opObservedProbePaths += @($Path)
                $global:opObservedProbeUsers += $User
                if ($global:opProbeThrows) {
                    throw 'injected Test-AppLockerPolicy failure'
                }
                if ($global:opProbeNoDecisions) {
                    return
                }
                @($Path | ForEach-Object {
                    $decision = if ($_ -like '*firefox.exe') { 'Allowed' } elseif ($_ -like '*msedge.exe') { 'Denied' } else { $global:opProbeDecision }
                    [pscustomobject]@{
                        FilePath = $_
                        PolicyDecision = $decision
                        MatchingRule = 'rule'
                    }
                })
            }

            Mock New-OpenPathAppControlEvaluationProbeSet {
                param($Target, $Profile, [ref]$CleanupSucceeded)
                $CleanupSucceeded.Value = $true
                $probeRoot = if ([string]::IsNullOrWhiteSpace([string]$Target.ProfilePath)) {
                    'C:\ProgramData\OpenPath\AppControlValidation\profileless-test'
                }
                else {
                    [string]$Target.ProfilePath
                }
                [pscustomobject]@{
                    Paths = @('Downloads', 'Desktop', 'AppData\Local\Temp' | ForEach-Object {
                            "$($probeRoot.TrimEnd('\'))\$_\openpath-appcontrol-probe-test.exe"
                        })
                    CreatedDirectories = @()
                }
            } -ModuleName AppControl

            Mock Get-OpenPathAppControlExistingSamplePaths {
                param([string[]]$Paths, [string]$Label)
                @($Paths | Select-Object -First 1)
            } -ModuleName AppControl
        }

        AfterEach {
            if ($null -eq $global:opPreviousSystemRoot) {
                Remove-Item Env:SystemRoot -ErrorAction SilentlyContinue
            }
            else {
                $env:SystemRoot = $global:opPreviousSystemRoot
            }
            Remove-Item Function:\Set-AppLockerPolicy, Function:\Get-AppLockerPolicy, Function:\Get-Service, Function:\Get-LocalGroup, Function:\Get-LocalGroupMember, Function:\Get-CimInstance, Function:\Test-AppLockerPolicy -ErrorAction SilentlyContinue
            Remove-Item Variable:\opProbeGroupSid, Variable:\opProbeStudentSid, Variable:\opProbeProfilePath, Variable:\opProbeSystemRoot, Variable:\opProbeSourcePath, Variable:\opProbeDecision, Variable:\opProbeThrows, Variable:\opProbeNoDecisions, Variable:\opObservedProbePaths, Variable:\opObservedProbeUsers, Variable:\opPreviousSystemRoot -ErrorAction SilentlyContinue
        }

        It "resolves the profile of a restricted user without depending on alumno" {
            Test-OpenPathNonAdminAppControlActive | Should -BeTrue
            @($global:opObservedProbePaths | Where-Object { $_ -match '(?i)\\alumno\\' }) | Should -BeNullOrEmpty
            @($global:opObservedProbePaths | Where-Object { $_ -like "$($global:opProbeProfilePath)*" }).Count | Should -BeGreaterThan 0
            @($global:opObservedProbeUsers) | Should -Contain $global:opProbeStudentSid
        }

        It "creates initially absent probes and removes them after effective evaluation" {
            $probeDirectories = @(
                (Join-Path $global:opProbeProfilePath 'Downloads'),
                (Join-Path $global:opProbeProfilePath 'Desktop'),
                (Join-Path $global:opProbeProfilePath 'AppData\Local\Temp')
            )
            foreach ($directory in $probeDirectories) {
                Test-Path -LiteralPath $directory | Should -BeFalse
            }

            Test-OpenPathNonAdminAppControlActive | Should -BeTrue

            foreach ($directory in $probeDirectories) {
                Test-Path -LiteralPath $directory | Should -BeFalse
            }
            $controlledProbePaths = @(
                $global:opObservedProbePaths |
                    Where-Object { $_ -match '(?i)(?:\\|/)openpath-appcontrol-probe-[^\\/]+\.exe$' }
            )
            $controlledProbePaths.Count | Should -Be 3
            @($controlledProbePaths | Where-Object { Test-Path -LiteralPath $_ }) | Should -BeNullOrEmpty
        }

        It "accepts an effective Denied decision for the controlled probe" {
            $global:opProbeDecision = 'Denied'
            Test-OpenPathNonAdminAppControlActive | Should -BeTrue
        }

        It "rejects AllowedByDefault for the controlled probe" {
            $global:opProbeDecision = 'AllowedByDefault'
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse
        }

        It "fails closed when the restricted identity cannot be resolved but accepts an absent profile" {
            function global:Get-LocalGroup { throw 'restricted group unavailable' }
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse

            function global:Get-LocalGroup {
                param([string]$Name, [string]$SID)
                [pscustomobject]@{ Name = $Name; SID = $null }
            }
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse

            function global:Get-LocalGroup {
                param([string]$Name, [string]$SID)
                [pscustomobject]@{ Name = $Name; SID = [pscustomobject]@{ Value = $global:opProbeGroupSid } }
            }
            function global:Get-CimInstance { return @() }
            Test-OpenPathNonAdminAppControlActive | Should -BeTrue
        }

        It "fails closed when probe preparation fails" {
            Mock New-OpenPathAppControlEvaluationProbeSet {
                throw 'injected AppControl probe source failure'
            } -ModuleName AppControl
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse
        }

        It "fails closed when policy evaluation fails or returns no decisions" {
            $global:opProbeThrows = $true
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse
            foreach ($directory in @(
                    (Join-Path $global:opProbeProfilePath 'Downloads'),
                    (Join-Path $global:opProbeProfilePath 'Desktop'),
                    (Join-Path $global:opProbeProfilePath 'AppData\Local\Temp')
                )) {
                Test-Path -LiteralPath $directory | Should -BeFalse
            }

            $global:opProbeThrows = $false
            $global:opProbeNoDecisions = $true
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse
        }

        It "fails closed when Test-AppLockerPolicy is unavailable instead of trusting XML" {
            Mock Get-Command {
                return $null
            } -ModuleName AppControl -ParameterFilter { $Name -eq 'Test-AppLockerPolicy' }
            Test-OpenPathNonAdminAppControlActive | Should -BeFalse
        }
    }

    Context "Structured AppControl health contract" {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        }

        BeforeEach {
            Mock Test-OpenPathAppControlAvailable { $true } -ModuleName AppControl
            Mock Get-Command { [pscustomobject]@{ Name = 'Test-AppLockerPolicy' } } `
                -ModuleName AppControl `
                -ParameterFilter { $Name -eq 'Test-AppLockerPolicy' }
            Mock Get-Command { [pscustomobject]@{ Name = $Name } } `
                -ModuleName AppControl `
                -ParameterFilter { $Name -in @('Get-LocalGroup', 'Get-LocalGroupMember', 'Get-CimInstance') }
            $global:opHealthGroupSid = 'S-1-5-21-10-20-30-4242'
            $global:opHealthStudentSid = 'S-1-5-21-10-20-30-1001'
            $global:opHealthProfilePath = Join-Path $TestDrive 'health-student'
            $global:opHealthSystemRoot = Join-Path $TestDrive 'health-windows'
            $global:opHealthSourcePath = Join-Path (Join-Path $global:opHealthSystemRoot 'System32') 'cmd.exe'
            $global:opHealthLocalPolicyState = 'valid'
            $global:opHealthEffectivePolicyState = 'valid'
            $global:opHealthAppIdStatus = 'Running'
            $global:opHealthArbitraryDecision = 'DeniedByDefault'
            $global:opHealthEdgeDecision = 'Denied'
            $global:opHealthFirefoxDecision = 'Allowed'
            $global:opHealthPolicyMode = 'Enforced'
            $global:opHealthTargetMissing = $false
            $global:opHealthTargetState = 'valid'
            $global:opHealthRuntimeEffectiveObjectState = 'valid'
            $global:opHealthRuntimeEvaluatorState = 'valid'
            $global:opHealthRuntimeDecisionCoverageState = 'complete'
            $global:opHealthRuntimeEvaluationCallCount = 0
            $global:opHealthRuntimeFirstPath = ''
            $global:opHealthSampleCount = 1
            $global:opHealthSampleFailureLabel = ''
            $global:opHealthInboxAppDecision = 'Allowed'
            $global:opHealthPreviousSystemRoot = $env:SystemRoot
            $env:SystemRoot = $global:opHealthSystemRoot

            New-Item -ItemType Directory -Path $global:opHealthProfilePath, (Split-Path $global:opHealthSourcePath -Parent) -Force | Out-Null
            [System.IO.File]::WriteAllBytes($global:opHealthSourcePath, [byte[]](0x4d, 0x5a, 0x90, 0x00))

            function global:Set-AppLockerPolicy {}
            function global:Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Effective, [switch]$Xml)
                if ($Xml) {
                    $state = if ($Local) { $global:opHealthLocalPolicyState } else { $global:opHealthEffectivePolicyState }
                    if ($Effective -and $global:opHealthRuntimeEffectiveObjectState -eq 'absent') {
                        return $null
                    }
                    if ($Effective -and $global:opHealthRuntimeEffectiveObjectState -eq 'empty') {
                        return '<AppLockerPolicy Version="1" />'
                    }
                    if ($state -eq 'absent') {
                        return $null
                    }
                    if ($state -eq 'invalid') {
                        return '<AppLockerPolicy'
                    }
                    $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode $global:opHealthPolicyMode
                    return (New-OpenPathAppLockerPolicyXml -Spec $spec)
                }

                if ($Effective) {
                    if ($global:opHealthRuntimeEffectiveObjectState -eq 'absent') {
                        return $null
                    }
                    if ($global:opHealthRuntimeEffectiveObjectState -eq 'empty') {
                        return [pscustomobject]@{ RuleCollections = @() }
                    }
                }
                return [pscustomobject]@{
                    RuleCollections = @([pscustomobject]@{ Type = 'Exe' }, [pscustomobject]@{ Type = 'Appx' })
                }
            }
            function global:Get-Service {
                [pscustomobject]@{ Name = 'AppIDSvc'; Status = $global:opHealthAppIdStatus }
            }
            function global:Get-LocalGroup {
                param([string]$Name, [string]$SID)
                if ($global:opHealthTargetMissing) {
                    throw 'OpenPath-Restricted group unavailable'
                }
                if ($SID -eq 'S-1-5-32-544') {
                    return [pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = $SID } }
                }
                $resolvedSid = if ($global:opHealthTargetState -eq 'group-sid-missing') { '' } else { $global:opHealthGroupSid }
                [pscustomobject]@{ Name = $Name; SID = [pscustomobject]@{ Value = $resolvedSid } }
            }
            function global:Get-LocalGroupMember {
                param([string]$Group)
                if ($Group -eq 'Administrators') { return }
                if ($global:opHealthTargetState -eq 'group-empty') {
                    return
                }
                $resolvedSid = if ($global:opHealthTargetState -eq 'member-sid-missing') { '' } else { $global:opHealthStudentSid }
                [pscustomobject]@{ SID = [pscustomobject]@{ Value = $resolvedSid } }
            }
            function global:Get-LocalUser {
                [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = $global:opHealthStudentSid } }
            }
            function global:Get-CimInstance {
                param([string]$ClassName)
                if ($global:opHealthTargetState -eq 'profile-missing') {
                    return
                }
                [pscustomobject]@{ SID = $global:opHealthStudentSid; LocalPath = $global:opHealthProfilePath; Special = $false }
            }
            function global:Test-AppLockerPolicy {
                param($Path, $User, $XmlPolicy, $Packages)
                if ($null -ne $Packages -and @($Packages).Count -gt 0) {
                    return @($Packages | ForEach-Object {
                            [pscustomobject]@{
                                PackageFullName = [string]$_.PackageFullName
                                PolicyDecision = $global:opHealthInboxAppDecision
                                MatchingRule = 'health-test-rule'
                            }
                        })
                }
                $global:opHealthRuntimeEvaluationCallCount++
                if ([string]::IsNullOrWhiteSpace($global:opHealthRuntimeFirstPath)) {
                    $global:opHealthRuntimeFirstPath = [string]$Path
                }
                if ($global:opHealthRuntimeEvaluatorState -eq 'throw') {
                    throw 'injected runtime evaluator failure'
                }
                if ($global:opHealthRuntimeEvaluatorState -eq 'no-decisions') {
                    return
                }
                $decisions = @($Path | ForEach-Object {
                    $pathText = [string]$_
                    $decision = if ($pathText -match '(?i)firefox\.exe$') {
                        if ($global:opHealthFirefoxDecision -eq 'mixed') {
                            if ($pathText -match '(?i)\(x86\)') { 'Denied' } else { 'Allowed' }
                        }
                        else {
                            $global:opHealthFirefoxDecision
                        }
                    }
                    elseif ($pathText -match '(?i)msedge\.exe$') {
                        if ($global:opHealthEdgeDecision -eq 'mixed') {
                            if ($pathText -match '(?i)\(x86\)') { 'Allowed' } else { 'Denied' }
                        }
                        else {
                            $global:opHealthEdgeDecision
                        }
                    }
                    else {
                        $global:opHealthArbitraryDecision
                    }
                    [pscustomobject]@{
                        FilePath = $pathText
                        PolicyDecision = $decision
                        MatchingRule = 'health-test-rule'
                    }
                })
                if ($global:opHealthRuntimeDecisionCoverageState -eq 'duplicate' -and $global:opHealthRuntimeEvaluationCallCount -gt 1) {
                    $decisions[0].FilePath = $global:opHealthRuntimeFirstPath
                    return $decisions
                }
                if ($global:opHealthRuntimeDecisionCoverageState -eq 'unknown' -and $global:opHealthRuntimeEvaluationCallCount -gt 1) {
                    $unknownDecision = [pscustomobject]@{
                        FilePath = 'C:\unexpected\openpath-probe.exe'
                        PolicyDecision = $decisions[0].PolicyDecision
                        MatchingRule = 'health-test-rule'
                    }
                    return @($unknownDecision) + @($decisions | Select-Object -Skip 1)
                }
                if ($global:opHealthRuntimeEvaluatorState -eq 'partial' -and $global:opHealthRuntimeEvaluationCallCount -gt 1) {
                    return
                }
                return $decisions
            }

            Mock New-OpenPathAppControlEvaluationProbeSet {
                param($Target, $Profile, [ref]$CleanupSucceeded)
                $CleanupSucceeded.Value = $true
                $probeRoot = if ([string]::IsNullOrWhiteSpace([string]$Target.ProfilePath)) {
                    'C:\ProgramData\OpenPath\AppControlValidation\profileless-test'
                }
                else {
                    [string]$Target.ProfilePath
                }
                [pscustomobject]@{
                    Paths = @('Downloads', 'Desktop', 'AppData\Local\Temp' | ForEach-Object {
                            "$($probeRoot.TrimEnd('\'))\$_\openpath-appcontrol-probe-test.exe"
                        })
                    CreatedDirectories = @()
                }
            } -ModuleName AppControl

            Mock Get-OpenPathAppControlExistingSamplePaths {
                param([string[]]$Paths, [string]$Label)
                if ($global:opHealthSampleFailureLabel -eq $Label) {
                    throw "injected $Label sample lookup failure"
                }
                @($Paths | Select-Object -First $global:opHealthSampleCount)
            } -ModuleName AppControl

            # Existing health cases isolate the compatibility inbox probe; the
            # dedicated inbox tests below override this mock with packages.
            Mock Get-OpenPathInboxPackagedAppProbePackages { @() } -ModuleName AppControl
            $global:opHealthFilterDriverRunning = $true
            Mock Test-OpenPathAppLockerFilterDriverRunning { [bool]$global:opHealthFilterDriverRunning } -ModuleName AppControl
        }

        AfterEach {
            if ($null -eq $global:opHealthPreviousSystemRoot) {
                Remove-Item Env:SystemRoot -ErrorAction SilentlyContinue
            }
            else {
                $env:SystemRoot = $global:opHealthPreviousSystemRoot
            }
            Remove-Item Function:\Set-AppLockerPolicy, Function:\Get-AppLockerPolicy, Function:\Get-Service, Function:\Get-LocalGroup, Function:\Get-LocalGroupMember, Function:\Get-CimInstance, Function:\Test-AppLockerPolicy -ErrorAction SilentlyContinue
            Remove-Item Variable:\opHealthGroupSid, Variable:\opHealthStudentSid, Variable:\opHealthProfilePath, Variable:\opHealthSystemRoot, Variable:\opHealthSourcePath, Variable:\opHealthLocalPolicyState, Variable:\opHealthEffectivePolicyState, Variable:\opHealthAppIdStatus, Variable:\opHealthFilterDriverRunning, Variable:\opHealthArbitraryDecision, Variable:\opHealthEdgeDecision, Variable:\opHealthFirefoxDecision, Variable:\opHealthPolicyMode, Variable:\opHealthTargetMissing, Variable:\opHealthTargetState, Variable:\opHealthRuntimeEffectiveObjectState, Variable:\opHealthRuntimeEvaluatorState, Variable:\opHealthRuntimeDecisionCoverageState, Variable:\opHealthRuntimeEvaluationCallCount, Variable:\opHealthRuntimeFirstPath, Variable:\opHealthSampleCount, Variable:\opHealthSampleFailureLabel, Variable:\opHealthInboxAppDecision, Variable:\opHealthPreviousSystemRoot, Variable:\opHealthRequestedTargetSid -ErrorAction SilentlyContinue
        }

        It "returns a deterministic healthy contract and keeps the boolean compatibility seam" -Tag 'AppControlShardA1' {
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeTrue
            $health.Mode | Should -Be 'Enforced'
            @($health.ReasonCodes).Count | Should -Be 0
            $health.CapabilityAvailable | Should -BeTrue
            $health.RestrictedTargetValid | Should -BeTrue
            $health.AppIdentityServiceRunning | Should -BeTrue
            $health.LocalPolicyPresent | Should -BeTrue
            $health.LocalPolicyValid | Should -BeTrue
            $health.EffectivePolicyPresent | Should -BeTrue
            $health.EffectivePolicyValid | Should -BeTrue
            $health.RuntimeEvaluationAvailable | Should -BeTrue
            $health.RuntimeBoundaryValid | Should -BeTrue
            Test-OpenPathNonAdminAppControlActive | Should -BeTrue
        }

        It "keeps degraded browser inventory fail-closed only for strict profile" -Tag 'AppControlShardA1' {
            Mock Get-OpenPathBrowserInventory {
                [pscustomobject]@{ DiscoveryStatus = 'Degraded' }
            } -ModuleName AppControl

            $compatibility = Get-OpenPathNonAdminAppControlHealth
            @($compatibility.ReasonCodes) | Should -Not -Contain 'appcontrol_browser_inventory_degraded'

            $strictCatalogForHealth = [pscustomobject]@{ schemaVersion = 1; applications = @() }
            $strict = Get-OpenPathNonAdminAppControlHealth -Profile StrictApplicationAllowlist `
                -ApplicationCatalog $strictCatalogForHealth
            @($strict.ReasonCodes) | Should -Contain 'appcontrol_browser_inventory_degraded'
        }

        It "reports unavailable AppLocker management capability" -Tag 'AppControlShardA1' {
            Mock Test-OpenPathAppControlAvailable { $false } -ModuleName AppControl
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.CapabilityAvailable | Should -BeFalse
            @($health.ReasonCodes) | Should -Be @('appcontrol_capability_unavailable')
        }

        It "preserves the requested AuditOnly mode in the health contract" -Tag 'AppControlShardA1' {
            $global:opHealthPolicyMode = 'AuditOnly'
            $health = Get-OpenPathNonAdminAppControlHealth -Mode AuditOnly

            $health.Mode | Should -Be 'AuditOnly'
            $health.Healthy | Should -BeTrue
        }

        It "distinguishes local policy absence from invalidity" -Tag 'AppControlShardA1' {
            $global:opHealthLocalPolicyState = 'absent'
            $absent = Get-OpenPathNonAdminAppControlHealth
            $absent.LocalPolicyPresent | Should -BeFalse
            $absent.LocalPolicyValid | Should -BeFalse
            @($absent.ReasonCodes) | Should -Contain 'appcontrol_local_policy_absent'
            @($absent.ReasonCodes) | Should -Not -Contain 'appcontrol_local_policy_invalid'

            $global:opHealthLocalPolicyState = 'invalid'
            $invalid = Get-OpenPathNonAdminAppControlHealth
            $invalid.LocalPolicyPresent | Should -BeTrue
            $invalid.LocalPolicyValid | Should -BeFalse
            @($invalid.ReasonCodes) | Should -Contain 'appcontrol_local_policy_invalid'
            @($invalid.ReasonCodes) | Should -Not -Contain 'appcontrol_local_policy_absent'
        }

        It "distinguishes effective policy absence from invalidity" -Tag 'AppControlShardA1' {
            $global:opHealthEffectivePolicyState = 'absent'
            $absent = Get-OpenPathNonAdminAppControlHealth
            $absent.EffectivePolicyPresent | Should -BeFalse
            $absent.EffectivePolicyValid | Should -BeFalse
            @($absent.ReasonCodes) | Should -Contain 'appcontrol_effective_policy_absent'
            @($absent.ReasonCodes) | Should -Not -Contain 'appcontrol_effective_policy_invalid'

            $global:opHealthEffectivePolicyState = 'invalid'
            $invalid = Get-OpenPathNonAdminAppControlHealth
            $invalid.EffectivePolicyPresent | Should -BeTrue
            $invalid.EffectivePolicyValid | Should -BeFalse
            @($invalid.ReasonCodes) | Should -Contain 'appcontrol_effective_policy_invalid'
            @($invalid.ReasonCodes) | Should -Not -Contain 'appcontrol_effective_policy_absent'
        }

        It "reports a missing current OpenPath restricted target instead of trusting the BUILTIN Users fallback" -Tag 'AppControlShardA1' {
            $global:opHealthTargetMissing = $true
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.RestrictedTargetValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_restricted_target_missing'
        }

        It "distinguishes empty group, unresolved SID, and missing admissible profile" -Tag 'AppControlShardA1' {
            $cases = @(
                @{ State = 'group-empty'; Detail = 'group-empty'; GroupSid = $global:opHealthGroupSid; TargetSid = '' },
                @{ State = 'group-sid-missing'; Detail = 'group-sid-unresolvable'; GroupSid = ''; TargetSid = '' },
                @{ State = 'member-sid-missing'; Detail = 'member-sid-unresolvable'; GroupSid = $global:opHealthGroupSid; TargetSid = '' }
            )

            foreach ($case in $cases) {
                $global:opHealthTargetState = $case.State
                $health = Get-OpenPathNonAdminAppControlHealth

                $health.Healthy | Should -BeFalse
                @($health.ReasonCodes) | Should -Contain 'appcontrol_restricted_target_missing'
                $health.RestrictedTargetDetail | Should -Be $case.Detail
                $health.GroupSid | Should -Be $case.GroupSid
                $health.TargetSid | Should -Be $case.TargetSid
                $health.ProfilePath | Should -Be ''
            }
        }

        It "validates a restricted identity before first login without materializing a profile" -Tag 'AppControlShardA1' {
            $global:opHealthTargetState = 'profile-missing'

            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeTrue
            $health.IdentityResolved | Should -BeTrue
            $health.ProfileAvailable | Should -BeFalse
            $health.ValidationMode | Should -Be 'profileless'
            $health.RestrictedTargetDetail | Should -Be 'member-profile-unavailable'
            $health.GroupSid | Should -Be $global:opHealthGroupSid
            $health.TargetSid | Should -Be $global:opHealthStudentSid
            $health.ProfilePath | Should -Be ''
            @($health.Observed.RuntimeDecisions).Count | Should -BeGreaterThan 0
            @($health.ReasonCodes) | Should -Not -Contain 'appcontrol_restricted_target_missing'
        }

        It "preserves an explicitly requested restricted SID through health target resolution" -Tag 'AppControlShardA1' {
            $requestedSid = 'S-1-5-21-10-20-30-2222'
            Mock Get-OpenPathAppControlProbeTarget {
                param([string]$TargetSid)
                $global:opHealthRequestedTargetSid = $TargetSid
                [pscustomobject]@{
                    GroupSid = $global:opHealthGroupSid
                    UserSid = $TargetSid
                    ProfilePath = ''
                    IdentityResolved = $true
                    ProfileAvailable = $false
                    ValidationMode = 'profileless'
                }
            } -ModuleName AppControl

            $health = Get-OpenPathNonAdminAppControlHealth -TargetSid $requestedSid

            $global:opHealthRequestedTargetSid | Should -Be $requestedSid
            $health.TargetSid | Should -Be $requestedSid
            $health.ValidationMode | Should -Be 'profileless'
        }

        It "reports a stopped Application Identity service" -Tag 'AppControlShardA1' {
            $global:opHealthAppIdStatus = 'Stopped'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.AppIdentityServiceRunning | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_appidsvc_not_running'
        }

        It "reports a stopped applockerfltr filter driver even when AppIDSvc runs" -Tag 'AppControlShardA1' {
            $global:opHealthFilterDriverRunning = $false
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.AppIdentityServiceRunning | Should -BeTrue
            @($health.ReasonCodes) | Should -Contain 'appcontrol_filter_driver_not_running'
        }

        It "reports an arbitrary executable allowed by the effective evaluator" -Tag 'AppControlShardA1' {
            $global:opHealthArbitraryDecision = 'AllowedByDefault'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.RuntimeEvaluationAvailable | Should -BeTrue
            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_arbitrary_exe_allowed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "reports an unapproved Edge executable allowed by the effective evaluator" -Tag 'AppControlShardA1' {
            $global:opHealthEdgeDecision = 'Allowed'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_edge_allowed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "accepts DeniedByDefault as a valid denied Edge decision" -Tag 'AppControlShardA1' {
            $global:opHealthEdgeDecision = 'DeniedByDefault'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeTrue
            $health.RuntimeBoundaryValid | Should -BeTrue
            @($health.ReasonCodes) | Should -BeNullOrEmpty
        }

        It "reports an approved Firefox executable that is not allowed by the effective evaluator" -Tag 'AppControlShardA1' {
            $global:opHealthFirefoxDecision = 'Denied'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_firefox_not_allowed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "fails before runtime evaluation for an unavailable or empty effective policy" -Tag 'AppControlShardA2' {
            foreach ($state in @('absent', 'empty')) {
                $global:opHealthRuntimeEffectiveObjectState = $state
                $health = Get-OpenPathNonAdminAppControlHealth

                $health.Healthy | Should -BeFalse
                $health.RuntimeEvaluationAvailable | Should -BeTrue
                $health.RuntimeBoundaryValid | Should -BeFalse
                @($health.ReasonCodes) | Should -Contain $(if ($state -eq 'absent') { 'appcontrol_effective_policy_absent' } else { 'appcontrol_effective_policy_invalid' })
                @($health.ReasonCodes).Count | Should -BeGreaterThan 0
            }
        }

        It "reports generic runtime failure when Test-AppLockerPolicy throws or returns no decisions" -Tag 'AppControlShardA2' {
            foreach ($state in @('throw', 'no-decisions')) {
                $global:opHealthRuntimeEvaluatorState = $state
                $health = Get-OpenPathNonAdminAppControlHealth

                $health.Healthy | Should -BeFalse
                $health.RuntimeEvaluationAvailable | Should -BeTrue
                $health.RuntimeBoundaryValid | Should -BeFalse
                @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_evaluation_failed'
                @($health.ReasonCodes).Count | Should -BeGreaterThan 0
            }
        }

        It "reports generic runtime failure when a probe decision is missing" -Tag 'AppControlShardA2' {
            $global:opHealthRuntimeEvaluatorState = 'partial'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.RuntimeEvaluationAvailable | Should -BeTrue
            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_evaluation_failed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "reports generic runtime failure for equal-count duplicate or unknown decisions" -Tag 'AppControlShardA2' {
            foreach ($state in @('duplicate', 'unknown')) {
                $global:opHealthRuntimeDecisionCoverageState = $state
                $health = Get-OpenPathNonAdminAppControlHealth

                $health.Healthy | Should -BeFalse
                $health.RuntimeEvaluationAvailable | Should -BeTrue
                $health.RuntimeBoundaryValid | Should -BeFalse
                @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_evaluation_failed'
                @($health.ReasonCodes).Count | Should -BeGreaterThan 0
            }
        }

        It "reports generic runtime failure when Edge or Firefox samples cannot be resolved" -Tag 'AppControlShardA2' {
            foreach ($label in @('Edge', 'Firefox')) {
                $global:opHealthSampleFailureLabel = $label
                $health = Get-OpenPathNonAdminAppControlHealth

                $health.Healthy | Should -BeFalse
                $health.RuntimeEvaluationAvailable | Should -BeTrue
                $health.RuntimeBoundaryValid | Should -BeFalse
                @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_evaluation_failed'
                @($health.ReasonCodes).Count | Should -BeGreaterThan 0
            }
        }

        It "requires every sampled Edge decision to be Denied" -Tag 'AppControlShardA2' {
            $global:opHealthSampleCount = 2
            $global:opHealthEdgeDecision = 'mixed'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_edge_allowed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "requires every sampled approved Firefox decision to be Allowed" -Tag 'AppControlShardA2' {
            $global:opHealthSampleCount = 2
            $global:opHealthFirefoxDecision = 'mixed'
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_firefox_not_allowed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "reports unavailable runtime evaluation" -Tag 'AppControlShardA2' {
            Mock Get-Command {
                return $null
            } -ModuleName AppControl -ParameterFilter { $Name -eq 'Test-AppLockerPolicy' }
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.RuntimeEvaluationAvailable | Should -BeFalse
            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_evaluation_unavailable'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "reports failed probe cleanup independently of valid runtime decisions" -Tag 'AppControlShardA2' {
            Mock Remove-OpenPathAppControlEvaluationProbeSet {
                param([object]$ProbeSet)
                foreach ($probePath in @($ProbeSet.Paths)) {
                    if ([System.IO.File]::Exists([string]$probePath)) {
                        [System.IO.File]::Delete([string]$probePath)
                    }
                }
                foreach ($directoryPath in @($ProbeSet.CreatedDirectories | Sort-Object Length -Descending)) {
                    if ([System.IO.Directory]::Exists([string]$directoryPath) -and @([System.IO.Directory]::GetFileSystemEntries([string]$directoryPath)).Count -eq 0) {
                        [System.IO.Directory]::Delete([string]$directoryPath)
                    }
                }
                return $false
            } -ModuleName AppControl
            $health = Get-OpenPathNonAdminAppControlHealth

            $health.RuntimeBoundaryValid | Should -BeTrue
            $health.Healthy | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_probe_cleanup_failed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
        }

        It "reports a partial probe creation cleanup failure" -Tag 'AppControlShardA2' {
            Mock New-OpenPathAppControlEvaluationProbeSet {
                param($Target, [ref]$CleanupSucceeded)
                $CleanupSucceeded.Value = $false
                throw 'injected partial AppControl probe creation failure'
            } -ModuleName AppControl

            $health = Get-OpenPathNonAdminAppControlHealth
            $health.Healthy | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_probe_cleanup_failed'
            @($health.ReasonCodes) | Should -Contain 'appcontrol_runtime_evaluation_failed'
            @($health.ReasonCodes).Count | Should -BeGreaterThan 0
            $health.CleanupAttempted | Should -BeTrue
            $health.CleanupSucceeded | Should -BeFalse

            $remainingProbeFiles = @(Get-ChildItem -LiteralPath $global:opHealthProfilePath -Filter 'openpath-appcontrol-probe-*.exe' -Recurse -File -ErrorAction SilentlyContinue)
            $remainingProbeFiles.Count | Should -Be 0
        }

        It "always includes a reason when a covered runtime health check is unhealthy" -Tag 'AppControlShardA2' {
            $assertHasReason = {
                param([object]$Snapshot)
                $Snapshot.Healthy | Should -BeFalse
                @($Snapshot.ReasonCodes).Count | Should -BeGreaterThan 0
            }

            $global:opHealthRuntimeEffectiveObjectState = 'absent'
            & $assertHasReason (Get-OpenPathNonAdminAppControlHealth)

            $global:opHealthRuntimeEffectiveObjectState = 'valid'
            $global:opHealthRuntimeEvaluatorState = 'no-decisions'
            & $assertHasReason (Get-OpenPathNonAdminAppControlHealth)

            $global:opHealthRuntimeEvaluatorState = 'valid'
            $global:opHealthSampleFailureLabel = 'Edge'
            & $assertHasReason (Get-OpenPathNonAdminAppControlHealth)

            $global:opHealthSampleFailureLabel = ''
            $global:opHealthEdgeDecision = 'mixed'
            $global:opHealthSampleCount = 2
            & $assertHasReason (Get-OpenPathNonAdminAppControlHealth)
        }

        It "deduplicates reasons in stable observation order without diagnostic values" -Tag 'AppControlShardA2' {
            $global:opHealthAppIdStatus = 'Stopped'
            $global:opHealthLocalPolicyState = 'absent'
            $global:opHealthEffectivePolicyState = 'absent'
            $health = Get-OpenPathNonAdminAppControlHealth
            $codes = @($health.ReasonCodes)

            $codes | Should -Be @(
                'appcontrol_appidsvc_not_running',
                'appcontrol_local_policy_absent',
                'appcontrol_effective_policy_absent'
            )
            @($codes | Select-Object -Unique).Count | Should -Be $codes.Count
            ($codes -join ' ') | Should -Not -Match '[\\/:]|https?://|S-1-|[A-Za-z]:\\'
        }

        It "keeps inbox Microsoft packaged apps allowed in compatibility health" -Tag 'AppControlShardA2' {
            $package = [pscustomobject]@{
                Name = 'Microsoft.WindowsCalculator'
                PackageFullName = 'Microsoft.WindowsCalculator_11.0.0.0_x64__8wekyb3d8bbwe'
                Publisher = 'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            }
            Mock Get-OpenPathInboxPackagedAppProbePackages { @($package) } -ModuleName AppControl

            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeTrue
            @($health.ReasonCodes) | Should -Not -Contain 'appcontrol_inbox_packaged_app_denied'
            $inboxDecisions = @($health.Observed.RuntimeDecisions | Where-Object { $_.Kind -eq 'inbox-packaged-app' })
            $inboxDecisions.Count | Should -Be 1
            $inboxDecisions[0].Expected | Should -Be 'Allowed'
            $inboxDecisions[0].Observed | Should -Be 'Allowed'
        }

        It "fails compatibility health when an inbox packaged app is denied by the effective policy" -Tag 'AppControlShardA2' {
            $global:opHealthInboxAppDecision = 'DeniedByDefault'
            $package = [pscustomobject]@{
                Name = 'Microsoft.WindowsNotepad'
                PackageFullName = 'Microsoft.WindowsNotepad_11.0.0.0_x64__8wekyb3d8bbwe'
                Publisher = 'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            }
            Mock Get-OpenPathInboxPackagedAppProbePackages { @($package) } -ModuleName AppControl

            $health = Get-OpenPathNonAdminAppControlHealth

            $health.Healthy | Should -BeFalse
            $health.RuntimeBoundaryValid | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_inbox_packaged_app_denied'
            $inboxDecisions = @($health.Observed.RuntimeDecisions | Where-Object { $_.Kind -eq 'inbox-packaged-app' })
            $inboxDecisions.Count | Should -Be 1
            $inboxDecisions[0].Observed | Should -Be 'DeniedByDefault'
        }
    }

    Context "Compatibility inbox packaged app preflight" -Tag 'AppControlShardB2' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
            # The health context removes the file-level platform shims; keep the
            # apply path deterministic on hosts without the AppLocker cmdlets.
            if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) {
                function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml, $ErrorAction) '<AppLockerPolicy Version="1" />' }
            }
            if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) {
                function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) }
            }
        }

        It "fails the compatibility preflight with a bounded reason when an inbox packaged app is denied" {
            $diagnosticPath = Join-Path $TestDrive 'inbox-app-denied.json'
            InModuleScope AppControl -Parameters @{ DiagnosticPath = $diagnosticPath } {
                param($DiagnosticPath)

                $script:setPolicyCalls = 0
                Mock Test-AdminPrivileges { $true }
                Mock Test-OpenPathAppControlAvailable { $true }
                Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
                Mock Set-AppLockerPolicy { $script:setPolicyCalls++ }
                Mock Sync-OpenPathRestrictedGroup { $true }
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathInboxPackagedAppProbePackages {
                    @([pscustomobject]@{
                            Name = 'Microsoft.WindowsCalculator'
                            PackageFullName = 'Microsoft.WindowsCalculator_11.0.0.0_x64__8wekyb3d8bbwe'
                            Publisher = 'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                        })
                }
                Mock Get-OpenPathAppControlProbeTarget {
                    [pscustomobject]@{
                        UserSid = 'S-1-5-21-10-20-30-1001'
                        GroupSid = 'S-1-5-21-10-20-30-4242'
                        ProfilePath = ''
                        ProfileAvailable = $false
                        ValidationMode = 'profileless'
                    }
                }
                Mock Invoke-OpenPathAppLockerPackageEvaluation {
                    @([pscustomobject]@{ Expected = 'Allowed'; PolicyDecision = 'DeniedByDefault'; Raw = $null })
                }

                New-TestAppControlInstalledConfig -Root $TestDrive
                Set-OpenPathNonAdminAppControl -OpenPathRoot $TestDrive -DiagnosticStatusPath $DiagnosticPath -Confirm:$false | Should -BeFalse

                $script:setPolicyCalls | Should -Be 0
                $diagnostic = Get-Content -LiteralPath $DiagnosticPath -Raw | ConvertFrom-Json
                $diagnostic.substep | Should -Be 'inbox-app-preflight'
                @($diagnostic.reasonCodes) | Should -Contain 'appcontrol_inbox_packaged_app_denied'
            }
        }
    }

    Context "AppControl packaged app evaluation probe" -Tag 'AppControlShardB2' {
        It "returns a policy denial only when the caller opts out of the fail-closed throw" {
            function global:Test-AppLockerPolicy {
                param($XmlPolicy, $Packages, $User, $ErrorAction)
                @($Packages | ForEach-Object {
                        [pscustomobject]@{
                            PackageFullName = [string]$_.PackageFullName
                            PolicyDecision = 'DeniedByDefault'
                        }
                    })
            }
            try {
                $package = [pscustomobject]@{
                    Name = 'Microsoft.WindowsCalculator'
                    PackageFullName = 'Microsoft.WindowsCalculator_11.0.0.0_x64__8wekyb3d8bbwe'
                    Publisher = 'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                }
                {
                    Invoke-OpenPathAppLockerPackageEvaluation -PolicyXml '<AppLockerPolicy Version="1" />' `
                        -Packages @($package) -UserSid 'S-1-5-21-1'
                } | Should -Throw '*appcontrol_windows_runtime_probe_failed*'

                $decisions = @(Invoke-OpenPathAppLockerPackageEvaluation -PolicyXml '<AppLockerPolicy Version="1" />' `
                        -Packages @($package) -UserSid 'S-1-5-21-1' -AllowDeniedObservations)
                $decisions.Count | Should -Be 1
                $decisions[0].Expected | Should -Be 'Allowed'
                $decisions[0].PolicyDecision | Should -Be 'DeniedByDefault'
            }
            finally {
                Remove-Item Function:\Test-AppLockerPolicy -ErrorAction SilentlyContinue
            }
        }
    }

    Context "AppControl sample path resolution" -Tag 'AppControlShardB2' {
        BeforeAll {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        }

        It "uses existing executable samples and fails closed when none exist" {
            $existingPath = Join-Path $TestDrive 'edge.exe'
            $missingPath = Join-Path $TestDrive 'missing-edge.exe'
            [System.IO.File]::WriteAllBytes($existingPath, [byte[]](0x4d, 0x5a, 0x90, 0x00))

            InModuleScope AppControl -Parameters @{ ExistingPath = $existingPath; MissingPath = $missingPath } {
                param($ExistingPath, $MissingPath)

                @(Get-OpenPathAppControlExistingSamplePaths -Paths @($ExistingPath, $MissingPath) -Label 'Edge') |
                    Should -Be $ExistingPath
                {
                    Get-OpenPathAppControlExistingSamplePaths -Paths @($MissingPath) -Label 'Edge'
                } | Should -Throw '*Unable to locate an existing Edge executable*'
            }
        }

        It "deduplicates existing executable samples case-insensitively while preserving order" {
            $firstPath = Join-Path $TestDrive 'edge-first.exe'
            $secondPath = Join-Path $TestDrive 'edge-second.exe'
            [System.IO.File]::WriteAllBytes($firstPath, [byte[]](0x4d, 0x5a, 0x90, 0x00))
            [System.IO.File]::WriteAllBytes($secondPath, [byte[]](0x4d, 0x5a, 0x90, 0x00))

            $caseVariant = Join-Path $TestDrive 'EDGE-FIRST.EXE'
            if (-not [System.IO.File]::Exists($caseVariant)) {
                [System.IO.File]::WriteAllBytes($caseVariant, [byte[]](0x4d, 0x5a, 0x90, 0x00))
            }
            $duplicatePaths = @($firstPath, $caseVariant, $firstPath, $secondPath, $secondPath)

            InModuleScope AppControl -Parameters @{ Paths = $duplicatePaths; First = $firstPath; Second = $secondPath } {
                param($Paths, $First, $Second)

                @(Get-OpenPathAppControlExistingSamplePaths -Paths $Paths -Label 'Edge') |
                    Should -Be @($First, $Second)
            }
        }
    }

    Context "Profileless controlled probe lifecycle" -Tag 'AppControlShardB2' {
        It "creates real machine-scoped and strict Program Files PEs and removes every probe" {
            $sourcePath = Join-Path $TestDrive 'probe-source.exe'
            $programDataPath = Join-Path $TestDrive 'ProgramData'
            $programFilesPath = Join-Path $TestDrive 'ProgramFiles'
            New-Item -ItemType Directory -Path $programDataPath, $programFilesPath -Force | Out-Null
            [System.IO.File]::WriteAllBytes($sourcePath, [byte[]](0x4d, 0x5a, 0x90, 0x00))
            $previousProgramData = $env:ProgramData
            $previousProgramFiles = $env:ProgramFiles
            $env:ProgramData = $programDataPath
            $env:ProgramFiles = $programFilesPath
            try {
                InModuleScope AppControl -Parameters @{ SourcePath = $sourcePath; ProgramFilesPath = $programFilesPath } {
                    param($SourcePath, $ProgramFilesPath)
                    Mock Get-OpenPathAppControlProbeSourcePath { $SourcePath }
                    $cleanupSucceeded = $false
                    $target = [pscustomobject]@{
                        UserSid = 'S-1-5-21-10-20-30-1001'
                        ProfilePath = ''
                        ProfileAvailable = $false
                        ValidationMode = 'profileless'
                    }

                    $probeSet = New-OpenPathAppControlEvaluationProbeSet -Target $target -Profile StrictApplicationAllowlist -CleanupSucceeded ([ref]$cleanupSucceeded)

                    @($probeSet.Paths).Count | Should -Be 5
                    $probeSet.StrictUnknownPath | Should -BeLike "$ProgramFilesPath*"
                    foreach ($path in @($probeSet.Paths)) {
                        [System.IO.File]::Exists([string]$path) | Should -BeTrue
                    }
                    Remove-OpenPathAppControlEvaluationProbeSet -ProbeSet $probeSet | Should -BeTrue
                    foreach ($path in @($probeSet.Paths)) {
                        [System.IO.File]::Exists([string]$path) | Should -BeFalse
                    }
                }
            }
            finally {
                $env:ProgramData = $previousProgramData
                $env:ProgramFiles = $previousProgramFiles
            }
        }
    }

    Context "Restricted group SID and membership sync" -Tag 'AppControlShardB2' {
        AfterEach {
            Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
            function global:Get-LocalGroup { throw 'not found' }
            Remove-Item Function:\New-LocalGroup -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-LocalGroupMember -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-LocalUser -ErrorAction SilentlyContinue
            Remove-Item Function:\Add-LocalGroupMember -ErrorAction SilentlyContinue
            Remove-Item Variable:\opNewGroupCalls -ErrorAction SilentlyContinue
            Remove-Item Variable:\opAddedMembers -ErrorAction SilentlyContinue
            Remove-Item Variable:\opRemovedMembers -ErrorAction SilentlyContinue
        }

        It "refuses to widen policy scope to BUILTIN\Users when the restricted group is missing" {
            function global:Get-LocalGroup { throw 'not found' }
            { Get-OpenPathRestrictedGroupSid } | Should -Throw '*OpenPath-Restricted group*'
        }

        It "preserves the missing restricted-group capability as the primary sync failure" {
            $diagnosticPath = Join-Path $TestDrive 'restricted-group-capability.json'
            Mock Get-Command {
                return $null
            } -ModuleName AppControl -ParameterFilter { $Name -eq 'Get-LocalGroup' }

            $result = Sync-OpenPathRestrictedGroup -CreateIfMissing $true -DiagnosticStatusPath $diagnosticPath

            $result | Should -BeFalse
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
            $diagnostic.stage | Should -Be 'app-control'
            $diagnostic.substep | Should -Be 'restricted-group-capability'
            @($diagnostic.reasonCodes) | Should -Be @('appcontrol_restricted_group_capability_unavailable')
            $diagnostic.powerShellProcessArchitecture | Should -Match '^(32-bit|64-bit)$'
            $diagnostic.internalRollbackAttempted | Should -BeFalse
        }

        It "Returns the restricted group SID when the group exists" {
            function global:Get-LocalGroup { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-100-200-300-999' } } }
            (Get-OpenPathRestrictedGroupSid) | Should -Be 'S-1-5-21-100-200-300-999'
        }

        It "resolves an enabled non-admin restricted identity without consulting profiles" {
            function global:Get-LocalGroup {
                param($Name, $SID)
                if ($SID) { return [pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } } }
                [pscustomobject]@{ Name = 'OpenPath-Restricted'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-2000' } }
            }
            function global:Get-LocalGroupMember {
                param($Group)
                if ($Group -eq 'Administrators') { return @() }
                @(
                    [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                    [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1002' } }
                )
            }
            function global:Get-LocalUser {
                @([pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } })
            }

            InModuleScope AppControl {
                $identity = Get-OpenPathRestrictedIdentity
                $identity.UserSid | Should -Be 'S-1-5-21-1-2-3-1001'
                $selected = Get-OpenPathRestrictedIdentity -TargetSid 'S-1-5-21-1-2-3-1002'
                $selected.UserSid | Should -Be 'S-1-5-21-1-2-3-1002'
                { Get-OpenPathRestrictedIdentity -TargetSid 'S-1-5-21-1-2-3-9999' } | Should -Throw '*not a member*'
            }
        }

        It "Creates the group and adds enabled non-admins with CreateIfMissing" {
            $global:opNewGroupCalls = 0
            $global:opAddedMembers = @()
            function global:Get-LocalGroup { throw 'not found' }
            function global:New-LocalGroup { $global:opNewGroupCalls++; [pscustomobject]@{ Name = 'OpenPath-Restricted'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                if ($Group -eq 'Administrators') { return @([pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } }) }
                return @($global:opAddedMembers | ForEach-Object { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } } })
            }
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'student';  Enabled = $true;  SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                    [pscustomobject]@{ Name = 'admin';    Enabled = $true;  SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } },
                    [pscustomobject]@{ Name = 'disabled'; Enabled = $false; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1002' } }
                )
            }
            function global:Add-LocalGroupMember { param($Group, $Member) $global:opAddedMembers += [string]$Member }

            $result = Sync-OpenPathRestrictedGroup -CreateIfMissing $true
            $result | Should -BeTrue
            $global:opNewGroupCalls | Should -Be 1
            @($global:opAddedMembers) | Should -Be @('student')
        }

        It "Does not create the group when absent and CreateIfMissing is false" {
            $global:opNewGroupCalls = 0
            function global:Get-LocalGroup { throw 'not found' }
            function global:New-LocalGroup { $global:opNewGroupCalls++ }

            $result = Sync-OpenPathRestrictedGroup
            $result | Should -BeFalse
            $global:opNewGroupCalls | Should -Be 0
        }

        It "Does not re-add existing members and removes administrators from the restricted group" {
            $global:opAddedMembers = @()
            $global:opRemovedMembers = @()
            function global:Get-LocalGroup { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                if ($Group -eq 'Administrators') { return @([pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } }) }
                $members = @([pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } })
                if ('S-1-5-21-1-2-3-500' -notin $global:opRemovedMembers) {
                    $members += [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } }
                }
                if ('student2' -in $global:opAddedMembers) {
                    $members += [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1003' } }
                }
                return $members
            }
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'student';  Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                    [pscustomobject]@{ Name = 'student2'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1003' } },
                    [pscustomobject]@{ Name = 'admin';    Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } }
                )
            }
            function global:Add-LocalGroupMember { param($Group, $Member) $global:opAddedMembers += [string]$Member }
            function global:Remove-LocalGroupMember { param($Group, $Member) $global:opRemovedMembers += [string]$Member }

            Sync-OpenPathRestrictedGroup -CreateIfMissing $true | Should -BeTrue
            @($global:opAddedMembers) | Should -Be @('student2')
            @($global:opRemovedMembers) | Should -Be @('S-1-5-21-1-2-3-500')
        }

        It "Returns false when Add-LocalGroupMember throws" {
            function global:Get-LocalGroup { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                if ($Group -eq 'Administrators') { return @([pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } }) }
                return @()
            }
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } }
                )
            }
            function global:Add-LocalGroupMember { throw 'access denied adding to group' }

            Sync-OpenPathRestrictedGroup -CreateIfMissing $true | Should -BeFalse
        }

        It "Returns false when a non-admin user remains missing from membership postcondition" {
            function global:Get-LocalGroup { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                # Returns empty even after Add-LocalGroupMember
                return @()
            }
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } }
                )
            }
            function global:Add-LocalGroupMember { param($Group, $Member) }

            Sync-OpenPathRestrictedGroup -CreateIfMissing $true | Should -BeFalse
        }

        It "Returns false and never calls Add-LocalGroupMember when Administrators enumeration throws" {
            $global:opAddedMembers = @()
            function global:Get-LocalGroup { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                throw 'RPC server unavailable enumerating Administrators'
            }
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                    [pscustomobject]@{ Name = 'admin';   Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } }
                )
            }
            function global:Add-LocalGroupMember { param($Group, $Member) $global:opAddedMembers += [string]$Member }

            $result = Sync-OpenPathRestrictedGroup -CreateIfMissing $true
            $result | Should -BeFalse
            @($global:opAddedMembers).Count | Should -Be 0
        }

        It "Adds a new student through ADSI when an unresolvable SID breaks <Broken>" -TestCases @(
            @{ Broken = 'Administrators' }
            @{ Broken = 'OpenPath-Restricted' }
        ) {
            param($Broken)
            $global:opAddedMembers = @()
            $global:opBrokenGroup = $Broken
            function global:Get-LocalGroup { param($Name, $SID) [pscustomobject]@{ Name = $(if ($SID) { 'Administrators' } else { 'OpenPath-Restricted' }); SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-2000' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                if ($Group -eq $global:opBrokenGroup) { throw 'Failed to compare two elements in the array.' }
                if ($Group -eq 'Administrators') { return [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
                if ('student' -in $global:opAddedMembers) { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } } }
            }
            Mock Get-OpenPathLocalGroupMemberSidsFromAdsi {
                param($GroupName)
                'S-1-5-21-9-9-9-9999'
                if ($GroupName -eq 'Administrators') { 'S-1-5-21-1-2-3-500' }
                elseif ('student' -in $global:opAddedMembers) { 'S-1-5-21-1-2-3-1001' }
            } -ModuleName AppControl
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'admin';   Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } },
                    [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } }
                )
            }
            function global:Add-LocalGroupMember { param($Group, $Member) $global:opAddedMembers += [string]$Member }
            try {
                Sync-OpenPathRestrictedGroup -CreateIfMissing $true | Should -BeTrue
                @($global:opAddedMembers) | Should -Be @('student')
                Get-OpenPathRestrictedGroupSyncReasonCode | Should -BeNullOrEmpty
            }
            finally { Remove-Variable -Name opBrokenGroup -Scope Global -ErrorAction SilentlyContinue }
        }

        It "Adds nobody and names the cause when the administrators cannot be read at all" {
            $global:opAddedMembers = @()
            function global:Get-LocalGroup { [pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-2000' } } }
            function global:Get-LocalGroupMember { throw 'cmdlet failed' }
            Mock Get-OpenPathLocalGroupMemberSidsFromAdsi { throw 'adsi failed' } -ModuleName AppControl
            function global:Get-LocalUser { [pscustomobject]@{ Name = 'admin'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Add-LocalGroupMember { param($Group, $Member) $global:opAddedMembers += [string]$Member }

            Sync-OpenPathRestrictedGroup -CreateIfMissing $true | Should -BeFalse
            @($global:opAddedMembers).Count | Should -Be 0
            Get-OpenPathRestrictedGroupSyncReasonCode | Should -Be 'appcontrol_administrator_inventory_failed'
        }

        It "Validates AppLocker with a real local student, not with the unresolvable SID" {
            function global:Get-LocalGroup { [pscustomobject]@{ Name = 'OpenPath-Restricted'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-2000' } } }
            function global:Get-LocalGroupMember { throw 'Failed to compare two elements in the array.' }
            function global:Get-LocalUser { [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } } }
            Mock Get-OpenPathLocalGroupMemberSidsFromAdsi { @('S-1-5-21-9-9-9-9999', 'S-1-5-21-1-2-3-1001') } -ModuleName AppControl
            InModuleScope AppControl { (Get-OpenPathRestrictedIdentity).UserSid | Should -Be 'S-1-5-21-1-2-3-1001' }
        }

        It "Never adds enabled admin accounts to OpenPath-Restricted" {
            $global:opAddedMembers = @()
            function global:Get-LocalGroup { [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } } }
            function global:Get-LocalGroupMember {
                param($Group)
                if ($Group -eq 'Administrators') {
                    return @([pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } })
                }
                $members = @()
                if ('student' -in $global:opAddedMembers) {
                    $members += [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } }
                }
                return $members
            }
            function global:Get-LocalUser {
                @(
                    [pscustomobject]@{ Name = 'admin';   Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-500' } },
                    [pscustomobject]@{ Name = 'student'; Enabled = $true; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } }
                )
            }
            function global:Add-LocalGroupMember { param($Group, $Member) $global:opAddedMembers += [string]$Member }

            $result = Sync-OpenPathRestrictedGroup -CreateIfMissing $true
            $result | Should -BeTrue
            @($global:opAddedMembers) | Should -Be @('student')
            'admin' -in @($global:opAddedMembers) | Should -BeFalse
        }

        It "Removes the restricted group when it exists and is silent when absent" {
            $global:opRemoveCalls = 0
            function global:Get-LocalGroup { [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
            function global:Remove-LocalGroup { param($Name) $global:opRemoveCalls++ }
            try {
                Remove-OpenPathRestrictedGroup
                $global:opRemoveCalls | Should -Be 1
            }
            finally {
                Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
                Remove-Item Function:\Remove-LocalGroup -ErrorAction SilentlyContinue
            }
        }
    }

    AfterAll {
        Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
    }

    Context "P0 Windows runtime and strict boundary regressions" -Tag 'AppControlShardB2' {
        BeforeEach {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        }

        It "keeps the Windows EXE and DLL base separate from Script and Msi" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode Enforced -Profile StrictApplicationAllowlist
            $spec.WindowsRuntimeAllowPathsByCollection.Exe | Should -Contain '%WINDIR%\*'
            $spec.WindowsRuntimeAllowPathsByCollection.Dll | Should -Contain '%WINDIR%\*'
            @($spec.WindowsRuntimeAllowPathsByCollection.Script) | Should -Not -Contain '%WINDIR%\*'
            @($spec.WindowsRuntimeAllowPathsByCollection.Msi) | Should -Not -Contain '%WINDIR%\*'
        }

        It "keeps the writable Windows Temp root excluded from every strict runtime projection" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode Enforced -Profile StrictApplicationAllowlist
            [xml]$xml = New-OpenPathAppLockerPolicyXml -Spec $spec
            foreach ($type in @('Exe', 'Dll')) {
                $collection = @($xml.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $type })[0]
                $rules = @($collection.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                    })
                @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' }).Count | Should -Be 1
                @($rules | Where-Object { $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545' }).Count | Should -Be 1
                foreach ($rule in $rules) {
                    @($rule.Exceptions.FilePathCondition | Where-Object { $_.GetAttribute('Path') -eq '%WINDIR%\Temp\*' }).Count | Should -Be 1
                }
            }
        }

        It "does not generate a partial publisher wildcard or a global strict Appx allow" {
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode Enforced -Profile StrictApplicationAllowlist
            [xml]$xml = New-OpenPathAppLockerPolicyXml -Spec $spec
            $appx = @($xml.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
            @($appx.FilePublisherRule | ForEach-Object { $_.Conditions.FilePublisherCondition }) |
                Where-Object { $_.GetAttribute('PublisherName') -match '\*' -and $_.GetAttribute('PublisherName') -ne '*' } |
                Should -BeNullOrEmpty
            @($appx.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
                }).Count | Should -Be 0
        }

        It "keeps cmd.exe, setx.exe and reg.exe available to students in the compatibility profile" {
            $inventory = [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile ManagedBrowserCompatibility -BrowserInventory $inventory

            @($spec.BlockedWindowsTools | Where-Object { $_ -match '\\(cmd|setx|reg)\.exe$' }) | Should -BeNullOrEmpty

            [xml]$xml = New-OpenPathAppLockerPolicyXml -Spec $spec
            @($xml.SelectNodes('//FilePathCondition') | Where-Object { $_.GetAttribute('Path') -match '\\(cmd|setx|reg)\.exe$' }) |
                Should -BeNullOrEmpty
        }

        It "denies cmd.exe, setx.exe, reg.exe and legacy .NET LOLBins to students in the strict profile" {
            $inventory = [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Profile StrictApplicationAllowlist -BrowserInventory $inventory
            [xml]$xml = New-OpenPathAppLockerPolicyXml -Spec $spec
            $exe = @($xml.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
            $restrictedWindowsAllow = @($exe.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })
            $restrictedWindowsAllow.Count | Should -Be 1
            $exceptions = @($restrictedWindowsAllow[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })

            foreach ($path in @(
                    '%WINDIR%\System32\cmd.exe',
                    '%WINDIR%\SysWOW64\cmd.exe',
                    '%WINDIR%\System32\setx.exe',
                    '%WINDIR%\SysWOW64\setx.exe',
                    '%WINDIR%\System32\reg.exe',
                    '%WINDIR%\SysWOW64\reg.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\InstallUtil.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\InstallUtil.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\RegAsm.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\RegAsm.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\RegSvcs.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\RegSvcs.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\MSBuild.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\MSBuild.exe',
                    '%WINDIR%\Microsoft.NET\Framework\*\ieexec.exe',
                    '%WINDIR%\Microsoft.NET\Framework64\*\ieexec.exe',
                    '%WINDIR%\System32\PresentationHost.exe',
                    '%WINDIR%\SysWOW64\PresentationHost.exe',
                    '%WINDIR%\System32\msdt.exe',
                    '%WINDIR%\SysWOW64\msdt.exe'
                )) {
                @($spec.BlockedWindowsTools) | Should -Contain $path
                $denyRules = @($exe.FilePathRule | Where-Object {
                        $_.GetAttribute('Action') -eq 'Deny' -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $path
                    })
                $denyRules.Count | Should -Be 1
                $denyRules[0].GetAttribute('UserOrGroupSid') | Should -Be $spec.RestrictedSid
                $exceptions | Should -Contain $path
            }
        }

        It "rejects an installed strict policy that predates the cmd.exe, setx.exe and reg.exe denies" {
            InModuleScope AppControl {
                $inventory = [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() }
                $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }
                $boundary = @{
                    Mode = 'Enforced'
                    Profile = 'StrictApplicationAllowlist'
                    OpenPathRoot = 'C:\OpenPath'
                    ApplicationCatalog = $catalog
                    BrowserInventory = $inventory
                }
                $spec = New-OpenPathNonAdminAppLockerPolicySpec @boundary
                [xml]$currentPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $currentPolicy @boundary | Should -BeTrue

                $addedTools = @(
                    '%WINDIR%\System32\cmd.exe',
                    '%WINDIR%\SysWOW64\cmd.exe',
                    '%WINDIR%\System32\setx.exe',
                    '%WINDIR%\SysWOW64\setx.exe',
                    '%WINDIR%\System32\reg.exe',
                    '%WINDIR%\SysWOW64\reg.exe'
                )
                $currentTools = @($spec.BlockedWindowsTools)

                # The XML an earlier agent wrote carries neither the denies nor
                # the exceptions for these four binaries.
                $spec.BlockedWindowsTools = @($currentTools | Where-Object { $_ -notin $addedTools })
                [xml]$oldPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $oldPolicy @boundary | Should -BeFalse

                # Each binary is required on its own.
                foreach ($missingTool in $addedTools) {
                    $spec.BlockedWindowsTools = @($currentTools | Where-Object { $_ -ne $missingTool })
                    [xml]$partialPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
                    Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $partialPolicy @boundary | Should -BeFalse
                }
            }
        }

        It "fails closed when a runtime baseline cannot be resolved before Set-AppLockerPolicy" {
            (Get-Command Test-OpenPathWindowsRuntimeBaseline -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
            (Get-Command Invoke-OpenPathAppLockerPackageEvaluation -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty
            $moduleContent = Get-Content (Join-Path $PSScriptRoot '..\lib\AppControl.psm1') -Raw
            $moduleContent | Should -Match 'appcontrol_windows_runtime_inventory_failed'
            $moduleContent | Should -Match 'Set-AppLockerPolicy.*WindowsRuntime'
        }

        It "models rollback as verified readback rather than successful cmdlet return" {
            $moduleContent = Get-Content (Join-Path $PSScriptRoot '..\lib\AppControl.Transaction.psm1') -Raw
            $moduleContent | Should -Match 'before-local\.xml'
            $moduleContent | Should -Match 'before-effective\.xml'
            $moduleContent | Should -Match 'rollback-verification-failed|appcontrol_rollback_verification_failed'
            $moduleContent | Should -Match 'recovery-required'
        }

        It "compares AppLocker readback semantically when Windows reorders XML" {
            InModuleScope AppControl {
                $expected = [xml]@'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Name="rule-b" Id="{00000000-0000-0000-0000-000000000002}" Action="Allow" UserOrGroupSid="S-1-1-0">
      <Conditions><FilePathCondition Path="C:\b" /></Conditions>
    </FilePathRule>
    <FilePathRule Name="rule-a" Id="{00000000-0000-0000-0000-000000000001}" Action="Allow" UserOrGroupSid="S-1-1-0">
      <Conditions><FilePathCondition Path="C:\a" /></Conditions>
    </FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Script" EnforcementMode="NotConfigured" />
</AppLockerPolicy>
'@
                $actual = [xml]@'
<AppLockerPolicy Version="1">
  <RuleCollection EnforcementMode="NotConfigured" Type="Script" />
  <RuleCollection EnforcementMode="Enabled" Type="Exe">
    <FilePathRule UserOrGroupSid="S-1-1-0" Action="Allow" Id="{00000000-0000-0000-0000-000000000001}" Name="rule-a">
      <Conditions><FilePathCondition Path="C:\a" /></Conditions>
    </FilePathRule>
    <FilePathRule UserOrGroupSid="S-1-1-0" Action="Allow" Id="{00000000-0000-0000-0000-000000000002}" Name="rule-b">
      <Conditions><FilePathCondition Path="C:\b" /></Conditions>
    </FilePathRule>
  </RuleCollection>
</AppLockerPolicy>
'@

                Compare-OpenPathAppLockerPolicyXml -Expected $expected -Actual $actual | Should -BeTrue
            }
        }
    }
}

Describe "Classroom application publisher rules" -Tag 'AppControlShardB1' {
    BeforeAll {
        Mock Get-OpenPathAdministratorUserSids { @('S-1-5-21-0-0-0-1500') } -ModuleName AppControl
        Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' } -ModuleName AppControl
        $script:VSCodeApp = [pscustomobject]@{
            publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            productName   = 'VISUAL STUDIO CODE'
        }
        $script:EmptyInventory = [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() }
    }

    It 'emits the exact compatible FilePublisherRule for a classroom app' {
        $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
            -Profile ManagedBrowserCompatibility -ApprovedBrowsers @('Firefox') `
            -BrowserInventory $script:EmptyInventory -ClassroomApplications @($script:VSCodeApp)
        $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
        $exe = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]
        $rule = @($exe.FilePublisherRule | Where-Object {
                $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'VISUAL STUDIO CODE'
            })
        $rule.Count | Should -Be 1
        $rule[0].GetAttribute('Action') | Should -Be 'Allow'
        $rule[0].GetAttribute('UserOrGroupSid') | Should -Be 'S-1-5-32-545'
        $condition = $rule[0].Conditions.FilePublisherCondition
        $condition.GetAttribute('PublisherName') | Should -Be 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
        $condition.GetAttribute('BinaryName') | Should -Be '*'
        $condition.BinaryVersionRange.GetAttribute('LowSection') | Should -Be '*'
        $condition.BinaryVersionRange.GetAttribute('HighSection') | Should -Be '*'
    }

    It 'preserves registered and accented characters in the rule XML' {
        $app = [pscustomobject]@{
            publisherName = 'O=EXAMPLE® CORPORACIÓN, C=ES'
            productName   = 'APLICACIÓN ÑANDÚ®'
        }
        $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
            -Profile ManagedBrowserCompatibility -BrowserInventory $script:EmptyInventory -ClassroomApplications @($app)
        $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
        $exe = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]
        $rule = @($exe.FilePublisherRule | Where-Object {
                $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'APLICACIÓN ÑANDÚ®'
            })[0]
        $rule | Should -Not -BeNullOrEmpty
        $text = $rule.Conditions.FilePublisherCondition.GetAttribute('ProductName')
        [int[]][char[]]$text | Should -Be ([int[]][char[]]'APLICACIÓN ÑANDÚ®')
        $rule.Conditions.FilePublisherCondition.GetAttribute('PublisherName') | Should -Be 'O=EXAMPLE® CORPORACIÓN, C=ES'
    }

    It 'refuses to build a policy with a never-approvable classroom product' {
        $bad = [pscustomobject]@{
            publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            productName   = 'MICROSOFT® WINDOWS® OPERATING SYSTEM'
        }
        { New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -BrowserInventory $script:EmptyInventory -ClassroomApplications @($bad) } |
            Should -Throw '*classroom_app_never_approvable*'
    }

    It 'refuses to build a policy with an invalid or unsigned classroom identity' {
        foreach ($bad in @(
                [pscustomobject]@{ publisherName = '-'; productName = 'VISUAL STUDIO CODE' },
                [pscustomobject]@{ publisherName = 'O=MICROSOFT CORPORATION'; productName = '-' },
                [pscustomobject]@{ publisherName = 'CN=NoOrg'; productName = 'VISUAL STUDIO CODE' },
                [pscustomobject]@{ publisherName = 'CN="Fake, O=SPOOF", C=US'; productName = 'VISUAL STUDIO CODE' },
                [pscustomobject]@{ publisherName = 'O=LEGO SYSTEM A/S, C=DK'; productName = 'C:\TOOLS\CODE' },
                [pscustomobject]@{ publisherName = 'O=LEGO SYSTEM A/S, C=DK'; productName = 'PL*SQL' },
                [pscustomobject]@{ publisherName = 'O=LEGO SYSTEM A/S, C=DK'; productName = 'PL?SQL' }
            )) {
            { New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -BrowserInventory $script:EmptyInventory -ClassroomApplications @($bad) } |
                Should -Throw '*classroom_app_identity_invalid*'
        }
    }

    It 'accepts slashes in classroom publisher and product identities' {
        $app = [pscustomobject]@{
            publisherName = 'O=LEGO SYSTEM A/S, C=DK'
            productName   = 'PL/SQL DEVELOPER'
        }
        $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
            -Profile ManagedBrowserCompatibility -BrowserInventory $script:EmptyInventory -ClassroomApplications @($app)
        $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
        $exe = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]
        $rule = @($exe.FilePublisherRule | Where-Object {
                $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'PL/SQL DEVELOPER'
            })[0]
        $rule | Should -Not -BeNullOrEmpty
        $rule.Conditions.FilePublisherCondition.GetAttribute('PublisherName') | Should -Be 'O=LEGO SYSTEM A/S, C=DK'
    }

    It 'fails validation when the rule for a classroom app is missing' {
        InModuleScope AppControl -Parameters @{ App = $script:VSCodeApp; Inventory = $script:EmptyInventory } {
            param($App, $Inventory)
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
                -BrowserInventory $Inventory -ClassroomApplications @($App)
            $policy = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
            Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -BrowserInventory $Inventory `
                -ClassroomApplications @($App) | Should -BeTrue
            $exe = @($policy.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]
            foreach ($rule in @($exe.FilePublisherRule | Where-Object {
                        $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq 'VISUAL STUDIO CODE'
                    })) {
                [void]$exe.RemoveChild($rule)
            }
            Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $policy -BrowserInventory $Inventory `
                -ClassroomApplications @($App) | Should -BeFalse
        }
    }

    It 'keeps the user-writable path denials when a classroom app is approved' {
        $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
            -BrowserInventory $script:EmptyInventory -ClassroomApplications @($script:VSCodeApp)
        $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
        $exe = @($xml.AppLockerPolicy.RuleCollection | Where-Object Type -eq 'Exe')[0]
        $downloadsDeny = @($exe.FilePathRule | Where-Object {
                $_.GetAttribute('Action') -eq 'Deny' -and
                $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-32-545' -and
                $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%OSDRIVE%\Users\*\Downloads\*'
            })
        $downloadsDeny.Count | Should -Be 1
    }

    It 'ignores classroom applications in the strict profile' {
        $bad = [pscustomobject]@{ publisherName = '-'; productName = 'MICROSOFT® WINDOWS® OPERATING SYSTEM' }
        $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' `
            -Profile StrictApplicationAllowlist -ApplicationCatalog ([pscustomobject]@{ schemaVersion = 1; applications = @() }) `
            -BrowserInventory $script:EmptyInventory -ClassroomApplications @($bad)
        @($spec.ClassroomApplicationPublishers).Count | Should -Be 0
    }
}

Describe "Effective classroom mode in apply" -Tag 'AppControlShardB1' {
    BeforeAll {
        if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy, $ErrorAction) } }
        if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Effective, [switch]$Xml) } }
        if (-not (Get-Command Start-Service -ErrorAction SilentlyContinue)) { function global:Start-Service { param($Name, $ErrorAction) } }
    }

    It 'honours -TimeoutSeconds in PolicyConverter activation and keeps 20s by default' {
        InModuleScope AppControl {
            foreach ($case in @(
                    @{ Timeout = 6; ExpectedSleeps = 1 },
                    @{ Timeout = 20; ExpectedSleeps = 3 }
                )) {
                $script:clock = [datetime]'2026-09-14T10:00:00Z'
                $script:sleeps = 0
                Mock Get-Date { $script:clock = $script:clock.AddSeconds(7); return $script:clock }
                Mock Get-ScheduledTask { [pscustomobject]@{ State='Ready'; Settings=[pscustomobject]@{ Enabled=$true }; TaskName='PolicyConverter'; TaskPath='\Microsoft\Windows\AppID\' } }
                Mock Get-ScheduledTaskInfo { [pscustomobject]@{ LastRunTime=[datetime]'2026-09-14T10:00:00Z'; LastTaskResult=0 } }
                Mock Start-ScheduledTask {}
                Mock Start-Sleep { $script:sleeps++ }

                $result = Invoke-OpenPathAppControlPolicyConverterActivation -TimeoutSeconds $case.Timeout

                $result.status | Should -Be 'inconclusive'
                $result.code | Should -Be 'task-run-not-confirmed'
                $script:sleeps | Should -Be $case.ExpectedSleeps
            }
        }
    }

    It 'applies AuditOnly for a free classroom without rewriting the operator mode' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = Join-Path $Root ('appcontrol-free-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            $app = [pscustomobject]@{
                publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                productName   = 'VISUAL STUDIO CODE'
            }
            $config = [pscustomobject][ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                classroomAppControl     = [pscustomobject]@{
                    available            = $true
                    approvedApplications = @($app)
                }
            }
            [IO.File]::WriteAllText((Join-Path $root 'data/config.json'), ($config | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
            Write-OpenPathAppControlClassroomState -OpenPathRoot $root -DesiredState 'free' -ListHash (Get-OpenPathClassroomApplicationListHash -Applications @($app))

            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
            Mock Set-AppLockerPolicy {}
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Start-OpenPathAppLockerFilterDriver {}
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { [pscustomobject]@{ status='observed'; code='task-run-observed' } }
            Mock Test-OpenPathNonAdminAppControlActive { $true }
            Mock Write-OpenPathLog {}
            Mock Sync-OpenPathRestrictedGroup { $true }

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode AuditOnly `
                -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility `
                -ClassroomApplications @($app) -Confirm:$false

            $result | Should -BeTrue
            $saved = Get-Content -LiteralPath (Join-Path $root 'data/config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $saved.nonAdminAppControlMode | Should -Be 'Enforced'
            $saved.appControlCommitState | Should -Be 'committed'
            Should -Invoke Set-AppLockerPolicy -Times 1 -Exactly
        }
    }

    It 'applies and commits a classroom app with non-ASCII identity when Get-Content defaults to an ANSI code page' {
        # Windows PowerShell 5.1 decodes a BOM-less file with the ANSI code page
        # unless -Encoding is given. Forcing a single-byte default inside the
        # module reproduces that on any host: an implicit read would turn the (R)
        # sign into two characters and the intent hash would never match.
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $ansiLikeEncoding = if ($PSVersionTable.PSVersion.Major -ge 6) { 'Latin1' } else { 'Default' }
            $previousDefaults = $script:PSDefaultParameterValues
            $script:PSDefaultParameterValues = @{ 'Get-Content:Encoding' = $ansiLikeEncoding }
            try {
                $root = Join-Path $Root ('appcontrol-unicode-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
                $product = 'MICROSOFT' + [char]0x00AE + ' VISUAL STUDIO' + [char]0x00AE + ' CAF' + [char]0x00C9
                $app = [pscustomobject]@{
                    publisherName = 'O=CONSEJER' + [char]0x00CD + 'A DE EDUCACI' + [char]0x00D3 + 'N, C=ES'
                    productName   = $product
                }
                $config = [pscustomobject][ordered]@{
                    appControlProfile       = 'ManagedBrowserCompatibility'
                    nonAdminAppControlMode  = 'Enforced'
                    appControlCommitState   = 'pending'
                    activeAppControlProfile = 'none'
                    classroomAppControl     = [pscustomobject]@{
                        available            = $true
                        approvedApplications = @($app)
                    }
                }
                [IO.File]::WriteAllText((Join-Path $root 'data/config.json'), ($config | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
                Write-OpenPathAppControlClassroomState -OpenPathRoot $root -DesiredState 'class' -ListHash (Get-OpenPathClassroomApplicationListHash -Applications @($app))

                Mock Test-AdminPrivileges { $true }
                Mock Test-OpenPathAppControlAvailable { $true }
                Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
                Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
                Mock Set-AppLockerPolicy {}
                Mock Set-OpenPathAppIdentityServiceAutomatic {}
                Mock Start-Service {}
                Mock Test-OpenPathAppIdentityServiceRunning { $true }
                Mock Start-OpenPathAppLockerFilterDriver {}
                Mock Invoke-OpenPathAppControlPolicyConverterActivation { [pscustomobject]@{ status='observed'; code='task-run-observed' } }
                Mock Test-OpenPathNonAdminAppControlActive { $true }
                Mock Write-OpenPathLog {}
                Mock Sync-OpenPathRestrictedGroup { $true }

                $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced `
                    -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility `
                    -ClassroomApplications @($app) -Confirm:$false

                $result | Should -BeTrue
                Should -Invoke Set-AppLockerPolicy -Times 1 -Exactly
                $saved = [IO.File]::ReadAllText((Join-Path $root 'data/config.json'), [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
                $saved.appControlCommitState | Should -Be 'committed'
                $saved.classroomAppControl.approvedApplications[0].productName | Should -BeExactly $product
                $saved.classroomAppControl.approvedApplications[0].publisherName | Should -BeExactly $app.publisherName
            }
            finally {
                $script:PSDefaultParameterValues = $previousDefaults
            }
        }
    }

    It 'rejects requesting Enforced while the classroom state is free' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = Join-Path $Root ('appcontrol-mismatch-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            $app = [pscustomobject]@{
                publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                productName   = 'VISUAL STUDIO CODE'
            }
            $config = [pscustomobject][ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                classroomAppControl     = [pscustomobject]@{
                    available            = $true
                    approvedApplications = @($app)
                }
            }
            [IO.File]::WriteAllText((Join-Path $root 'data/config.json'), ($config | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
            Write-OpenPathAppControlClassroomState -OpenPathRoot $root -DesiredState 'free' -ListHash (Get-OpenPathClassroomApplicationListHash -Applications @($app))

            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-AppLockerPolicy { '<AppLockerPolicy Version="1" />' }
            Mock Set-AppLockerPolicy {}
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Start-OpenPathAppLockerFilterDriver {}
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { [pscustomobject]@{ status='observed'; code='task-run-observed' } }
            Mock Test-OpenPathNonAdminAppControlActive { $true }
            Mock Write-OpenPathLog {}
            Mock Sync-OpenPathRestrictedGroup { $true }

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced `
                -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility `
                -ClassroomApplications @($app) -Confirm:$false

            $result | Should -BeFalse
            Should -Invoke Set-AppLockerPolicy -Times 0 -Exactly
        }
    }

    It 'keeps the effective mode when committing classroom state during class' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = Join-Path $Root ('appcontrol-commit-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            $config = [pscustomobject][ordered]@{
                appControlProfile       = 'ManagedBrowserCompatibility'
                nonAdminAppControlMode  = 'Enforced'
                appControlCommitState   = 'pending'
                activeAppControlProfile = 'none'
                classroomAppControl     = [pscustomobject]@{ available = $true; approvedApplications = @() }
            }
            [IO.File]::WriteAllText((Join-Path $root 'data/config.json'), ($config | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
            Write-OpenPathAppControlClassroomState -OpenPathRoot $root -DesiredState 'free' -ListHash (Get-OpenPathClassroomApplicationListHash -Applications @())

            Mock Enter-OpenPathAppControlTransaction { [pscustomobject]@{ Acquired = $true; Mutex = $null; MutexName = 'Global\OpenPath-AppControl-v1' } }
            Mock Exit-OpenPathAppControlTransaction {}
            Mock Get-OpenPathAppControlPendingRecovery { @() }

            Set-OpenPathAppControlCommittedConfig -OpenPathRoot $root -Profile ManagedBrowserCompatibility -Mode AuditOnly

            $saved = Get-Content -LiteralPath (Join-Path $root 'data/config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
            $saved.nonAdminAppControlMode | Should -Be 'Enforced'
            $saved.appControlCommitState | Should -Be 'committed'
        }
    }
}

Describe 'AppControl MDM channel apply, removal and health' -Tag 'AppControlShardB1' {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot "..\lib"
        Get-Module AppControl | Remove-Module -Force -ErrorAction SilentlyContinue
        Import-Module "$modulePath\AppControl.psm1" -Force -Global -ErrorAction Stop
        foreach ($name in @('Test-AppLockerPolicy', 'Get-LocalGroup', 'Get-LocalGroupMember', 'Get-LocalUser', 'Get-LocalGroupMember')) {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "Function:global:$name" -Value { param() } -Force
            }
        }
        function global:Get-LocalGroup { param($Name, $SID, $ErrorAction) }
        function global:Get-LocalGroupMember { param($Group, $SID, $ErrorAction) }
        function global:Get-LocalUser { param($SID, $ErrorAction) }
    }

    BeforeEach {
        # CI runs elevated but not as SYSTEM: without this the MDM bridge registers a real SYSTEM task.
        Mock Test-OpenPathAppControlNeedsSystemExecution { $false } -ModuleName AppControl
    }

    function global:New-TestMdmAppControlRoot {
        param(
            [Parameter(Mandatory = $true)][string]$Base,
            [bool]$MdmEnabled = $true,
            [string]$Mode = 'Enforced',
            [bool]$MsiRulesEnabled = $false,
            [bool]$DllRulesEnabled = $false
        )
        $root = Join-Path $Base ('mdm-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
        $config = [pscustomobject][ordered]@{
            appControlMdmChannelEnabled = $MdmEnabled
            appControlProfile           = 'ManagedBrowserCompatibility'
            nonAdminAppControlMode      = $Mode
            appControlMsiRulesEnabled   = $MsiRulesEnabled
            appControlDllRulesEnabled   = $DllRulesEnabled
            appControlCommitState       = 'pending'
            activeAppControlProfile     = 'none'
            installState                = 'complete'
        }
        [IO.File]::WriteAllText((Join-Path $root 'data/config.json'), ($config | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
        return $root
    }

    It 'allows only Microsoft.SkypeApp from the Skype publisher in compatibility mode' {
        InModuleScope AppControl {
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot 'C:\OpenPath' -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility
            $xml = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
            $appx = @($xml.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Appx' })[0]
            $skypePublisher = 'CN=Skype Software Sarl, O=Microsoft Corporation, L=Luxembourg, S=Luxembourg, C=LU'
            $rules = @($appx.FilePublisherRule | Where-Object { $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $skypePublisher })
            $rules.Count | Should -Be 1
            $rules[0].GetAttribute('Action') | Should -Be 'Allow'
            $rules[0].GetAttribute('UserOrGroupSid') | Should -Be 'S-1-5-21-10-20-30-4242'
            $rules[0].Conditions.FilePublisherCondition.GetAttribute('ProductName') | Should -Be 'Microsoft.SkypeApp'
            $rules[0].Conditions.FilePublisherCondition.GetAttribute('BinaryName') | Should -Be '*'
            Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $xml -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility | Should -BeTrue
        }
    }

    It 'applies through MDM after AppIDSvc is automatic and running, without GPO commands, filter or converter' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            $script:mdmTrace = [System.Collections.Generic.List[string]]::new()
            $script:storedMdmPolicy = '<AppLockerPolicy Version="1" />'
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppLockerCommandsAvailable { $false }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic { $script:mdmTrace.Add('service-config') }
            Mock Start-Service { $script:mdmTrace.Add('service-start') }
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Set-OpenPathMdmAppLockerPolicy {
                param($PolicyXml)
                $script:mdmTrace.Add('mdm-write')
                $script:storedMdmPolicy = [string]$PolicyXml
                return $true
            }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$script:storedMdmPolicy }
            Mock Get-AppLockerPolicy { throw 'Get-AppLockerPolicy must not be called' }
            Mock Set-AppLockerPolicy { throw 'Set-AppLockerPolicy must not be called' }
            Mock Test-AppLockerPolicy { throw 'Test-AppLockerPolicy must not be called' }
            Mock Start-OpenPathAppLockerFilterDriver { $script:mdmTrace.Add('filter') }
            Mock Invoke-OpenPathAppControlPolicyConverterActivation { $script:mdmTrace.Add('activation'); [pscustomobject]@{ status = 'observed'; code = 'task-run-observed' } }
            Mock Test-OpenPathNonAdminAppControlActive { $script:mdmTrace.Add('health'); return $true }
            Mock Write-OpenPathLog {}

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility -ClassroomApplications @() -Confirm:$false

            $result | Should -BeTrue
            $traceArray = @($script:mdmTrace)
            $traceArray.IndexOf('service-config') | Should -BeLessThan $traceArray.IndexOf('mdm-write')
            $traceArray.IndexOf('service-start') | Should -BeLessThan $traceArray.IndexOf('mdm-write')
            $traceArray.IndexOf('mdm-write') | Should -BeLessThan $traceArray.IndexOf('health')
            $traceArray | Should -Not -Contain 'filter'
            $traceArray | Should -Not -Contain 'activation'
            $journal = @(Get-ChildItem -LiteralPath (Join-Path $root 'data/appcontrol-transactions') -Directory | Sort-Object LastWriteTimeUtc | Select-Object -Last 1)[0]
            $state = Get-Content -LiteralPath (Join-Path $journal.FullName 'state.json') -Raw | ConvertFrom-Json
            $state.Channel | Should -Be 'Mdm'
            $state.State | Should -Be 'committed'
        }
    }

    It 'does not write the MDM policy when AppIDSvc cannot start' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            $diagnosticPath = Join-Path $root 'failure.json'
            $script:mdmWrites = 0
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service { throw 'injected service start failure' }
            Mock Set-OpenPathMdmAppLockerPolicy { $script:mdmWrites++ ; return $true }
            Mock Write-OpenPathLog {}

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -DiagnosticStatusPath $diagnosticPath -Confirm:$false

            $result | Should -BeFalse
            $script:mdmWrites | Should -Be 0
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
            @($diagnostic.ReasonCodes) | Should -Contain 'appcontrol_appidsvc_start_failed'
        }
    }

    It 'applies MDM, verifies, then removes only OpenPath GPO rules on the GPO to MDM transition' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            $script:mdmTrace = [System.Collections.Generic.List[string]]::new()
            $script:storedMdmPolicy = '<AppLockerPolicy Version="1" />'
            $script:gpoPolicy = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="1" Name="OpenPath non-admin app control Exe users allow all" UserOrGroupSid="S-1-5-21-10-20-30-4242" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule>
    <FilePathRule Id="2" Name="Vendor allow rule" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="C:\Vendor\*" /></Conditions></FilePathRule>
  </RuleCollection>
</AppLockerPolicy>
'@
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppLockerCommandsAvailable { $true }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic { $script:mdmTrace.Add('service-config') }
            Mock Start-Service { $script:mdmTrace.Add('service-start') }
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Set-OpenPathMdmAppLockerPolicy {
                param($PolicyXml)
                $script:mdmTrace.Add('mdm-write')
                $script:storedMdmPolicy = [string]$PolicyXml
                return $true
            }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$script:storedMdmPolicy }
            Mock Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Effective, [switch]$Xml)
                $script:mdmTrace.Add('gpo-get')
                return [string]$script:gpoPolicy
            }
            Mock Set-AppLockerPolicy {
                param($XMLPolicy)
                $script:mdmTrace.Add('gpo-set')
                $script:gpoPolicy = Get-Content -LiteralPath $XMLPolicy -Raw
            }
            Mock Test-OpenPathNonAdminAppControlActive { $script:mdmTrace.Add('health'); return $true }
            $script:mdmLogs = [System.Collections.Generic.List[string]]::new()
            Mock Write-OpenPathLog { [void]$script:mdmLogs.Add([string]$Message) }

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility -ClassroomApplications @() -Confirm:$false

            $result | Should -BeTrue -Because (@($script:mdmLogs) -join ' | ')
            $traceArray = @($script:mdmTrace)
            $traceArray.IndexOf('mdm-write') | Should -BeLessThan $traceArray.IndexOf('health')
            $traceArray.IndexOf('health') | Should -BeLessThan $traceArray.IndexOf('gpo-set')
            $gpo = [xml]$script:gpoPolicy
            @($gpo.AppLockerPolicy.RuleCollection.FilePathRule | Where-Object { $_.GetAttribute('Name') -like 'OpenPath non-admin app control*' }).Count | Should -Be 0
            @($gpo.AppLockerPolicy.RuleCollection.FilePathRule | Where-Object { $_.GetAttribute('Name') -eq 'Vendor allow rule' }).Count | Should -Be 1
        }
    }

    It 'does not remove OpenPath GPO rules when the MDM verification fails' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            $script:gpoSetCalls = 0
            $script:storedMdmPolicy = '<AppLockerPolicy Version="1" />'
            $script:gpoPolicy = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="1" Name="OpenPath non-admin app control Exe users allow all" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule></RuleCollection></AppLockerPolicy>'
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppLockerCommandsAvailable { $true }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Set-OpenPathMdmAppLockerPolicy { param($PolicyXml) $script:storedMdmPolicy = [string]$PolicyXml; return $true }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$script:storedMdmPolicy }
            Mock Get-AppLockerPolicy { return [string]$script:gpoPolicy }
            Mock Set-AppLockerPolicy { $script:gpoSetCalls++ }
            Mock Test-OpenPathNonAdminAppControlActive { return $false }
            $script:mdmLogs = [System.Collections.Generic.List[string]]::new()
            Mock Write-OpenPathLog { [void]$script:mdmLogs.Add([string]$Message) }

            $verifyResult = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility -ClassroomApplications @() -Confirm:$false
            $verifyResult | Should -BeFalse -Because (@($script:mdmLogs) -join ' | ')

            $script:gpoSetCalls | Should -Be 0
        }
    }

    It 'reports appcontrol_mdm_write_failed and rolls back when the MDM bridge write fails' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            $diagnosticPath = Join-Path $root 'mdm-write-failed.json'
            $script:storedMdmPolicy = '<AppLockerPolicy Version="1" />'
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Set-OpenPathMdmAppLockerPolicy { throw 'injected MDM write failure' }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$script:storedMdmPolicy }
            Mock Write-OpenPathLog {}

            $result = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -DiagnosticStatusPath $diagnosticPath -Confirm:$false

            $result | Should -BeFalse
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw | ConvertFrom-Json
            @($diagnostic.ReasonCodes) | Should -Contain 'appcontrol_mdm_write_failed'
        }
    }

    It 'reports appcontrol_running_apps_not_closed and stays healthy on Home without Test-AppLockerPolicy' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Get-Command { return $null } -ParameterFilter { $Name -eq 'Test-AppLockerPolicy' }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility
            $desiredPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$desiredPolicy }
            Mock Write-OpenPathLog {}

            $health = Get-OpenPathNonAdminAppControlHealth -OpenPathRoot $root

            @($health.ReasonCodes) | Should -Contain 'appcontrol_running_apps_not_closed'
            $health.Healthy | Should -BeTrue
        }
    }

    It 'does not apply MDM while an agent update journal is unconfirmed' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            New-Item -ItemType Directory -Path (Join-Path $root 'data/agent-update') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $root 'data/agent-update/update-journal.json') -Value '{}' -Encoding ASCII
            $script:mdmWrites = 0
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Set-OpenPathMdmAppLockerPolicy { $script:mdmWrites++; return $true }
            Mock Write-OpenPathLog {}

            Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility -ClassroomApplications @() -Confirm:$false | Should -BeFalse

            $script:mdmWrites | Should -Be 0
        }
    }

    It 'removes MDM instances when the channel switch is off' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $false
            $script:mdmRemoved = $false
            Mock Test-AdminPrivileges { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'None'; ReasonCode = 'appcontrol_capability_unavailable' } }
            Mock Test-OpenPathAppLockerCommandsAvailable { $false }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled" /></AppLockerPolicy>' }
            Mock Remove-OpenPathMdmAppLockerPolicy { $script:mdmRemoved = $true; return $true }
            $script:mdmLogs = [System.Collections.Generic.List[string]]::new()
            Mock Write-OpenPathLog { [void]$script:mdmLogs.Add([string]$Message) }

            $offResult = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Confirm:$false
            $offResult | Should -BeFalse -Because (($script:mdmLogs -join ' | ') + " removed=$($script:mdmRemoved)")

            $script:mdmRemoved | Should -BeTrue
        }
    }

    It 'removes the MDM policy when control is disabled through Remove-OpenPathNonAdminAppControl' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            $script:storedPolicy = '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="1" Name="rule" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule></RuleCollection></AppLockerPolicy>'
            $script:mdmRemoved = $false
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppLockerCommandsAvailable { $false }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$script:storedPolicy }
            Mock Remove-OpenPathMdmAppLockerPolicy { $script:mdmRemoved = $true; $script:storedPolicy = ''; return $true }
            Mock Write-OpenPathLog {}

            Remove-OpenPathNonAdminAppControl -OpenPathRoot $root -Confirm:$false | Should -BeTrue

            $script:mdmRemoved | Should -BeTrue
        }
    }

    It 'reports MDM health as healthy when instances, content, structure and AppIDSvc are right and ignores applockerfltr' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Test-OpenPathAppLockerFilterDriverRunning { throw 'applockerfltr must not be checked in MDM' }
            Mock Test-AppLockerPolicy { throw 'Test-AppLockerPolicy must not be called' }
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility
            $desiredPolicy = New-OpenPathAppLockerPolicyXml -Spec $spec
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$desiredPolicy }
            Mock Write-OpenPathLog {}

            $health = Get-OpenPathNonAdminAppControlHealth -OpenPathRoot $root

            $health.Healthy | Should -BeTrue
            $health.ReasonCodes | Should -Not -Contain 'appcontrol_mdm_policy_absent'
            $health.ReasonCodes | Should -Not -Contain 'appcontrol_mdm_policy_mismatch'
            $health.ReasonCodes | Should -Not -Contain 'appcontrol_filter_driver_not_running'
        }
    }

    It 'reports absent, mismatch and stopped AppIDSvc MDM health reasons' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Test-OpenPathAppIdentityServiceRunning { $false }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return '' }
            Mock Write-OpenPathLog {}

            $absent = Get-OpenPathNonAdminAppControlHealth -OpenPathRoot $root
            $absent.Healthy | Should -BeFalse
            @($absent.ReasonCodes) | Should -Contain 'appcontrol_mdm_policy_absent'
            @($absent.ReasonCodes) | Should -Contain 'appcontrol_appidsvc_not_running'

            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Get-OpenPathMdmAppLockerPolicyXml {
                return '<AppLockerPolicy Version="1"><RuleCollection Type="Exe" EnforcementMode="Enabled"><FilePathRule Id="1" Name="wrong" UserOrGroupSid="S-1-1-0" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule></RuleCollection></AppLockerPolicy>'
            }
            $mismatch = Get-OpenPathNonAdminAppControlHealth -OpenPathRoot $root
            $mismatch.Healthy | Should -BeFalse
            @($mismatch.ReasonCodes) | Should -Contain 'appcontrol_mdm_policy_mismatch'
            @($mismatch.ReasonCodes) | Should -Not -Contain 'appcontrol_mdm_policy_absent'
        }
    }

    It 'applies and reports healthy MDM policy with opt-in MSI and DLL collections enabled' {
        InModuleScope AppControl -Parameters @{ Root = $TestDrive } {
            param($Root)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true -MsiRulesEnabled $true -DllRulesEnabled $true
            $script:storedMdmPolicy = '<AppLockerPolicy Version="1" />'
            Mock Test-AdminPrivileges { $true }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlNeedsSystemExecution { $false }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Sync-OpenPathRestrictedGroup { $true }
            Mock Set-OpenPathAppIdentityServiceAutomatic {}
            Mock Start-Service {}
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Set-OpenPathMdmAppLockerPolicy {
                param($PolicyXml)
                $script:storedMdmPolicy = [string]$PolicyXml
                return $true
            }
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$script:storedMdmPolicy }
            Mock Write-OpenPathLog {}

            $applied = Set-OpenPathNonAdminAppControl -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility -ClassroomApplications @() -Confirm:$false

            $applied | Should -BeTrue
            [xml]$stored = [string]$script:storedMdmPolicy
            $msi = @($stored.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Msi' })[0]
            $dll = @($stored.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Dll' })[0]
            $msi.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            $dll.GetAttribute('EnforcementMode') | Should -Be 'Enabled'
            @($msi.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\Installer\*'
                }).Count | Should -Be 1
            @($dll.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-5-21-10-20-30-4242' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq 'O=GOOGLE LLC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
                }).Count | Should -Be 1

            $health = Get-OpenPathNonAdminAppControlHealth -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility -ClassroomApplications @()
            $health.Healthy | Should -BeTrue
            @($health.ReasonCodes) | Should -Not -Contain 'appcontrol_mdm_policy_mismatch'
        }
    }

    It 'detects orphaned active <Type> MDM rules while opt-in flags are false' -TestCases @(
        @{ Type = 'Msi' }
        @{ Type = 'Dll' }
    ) {
        param($Type)
        InModuleScope AppControl -Parameters @{ Root = $TestDrive; Type = $Type } {
            param($Root, $Type)
            $root = New-TestMdmAppControlRoot -Base $Root -MdmEnabled $true
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Test-OpenPathAppControlAvailable { $true }
            Mock Get-OpenPathRestrictedGroupSid { 'S-1-5-21-10-20-30-4242' }
            Mock Get-OpenPathAdministratorUserSids { @() }
            Mock Get-OpenPathBrowserInventory { [pscustomobject]@{ DiscoveryStatus = 'Complete'; DiscoveryErrors = @(); ExecutableIdentities = @() } }
            Mock Test-OpenPathAppIdentityServiceRunning { $true }
            Mock Write-OpenPathLog {}

            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $root -Mode Enforced -ApprovedBrowsers @('Firefox') -Profile ManagedBrowserCompatibility
            [xml]$stale = [xml](New-OpenPathAppLockerPolicyXml -Spec $spec)
            $collection = @($stale.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq $Type })[0]
            $collection.SetAttribute('EnforcementMode', 'Enabled')
            [xml]$orphanRule = New-OpenPathFilePathRuleXml -CollectionType $Type -Name "OpenPath non-admin app control $Type users allow orphan" -Sid $spec.RestrictedSid -Action 'Allow' -Path '*'
            [void]$collection.AppendChild($stale.ImportNode($orphanRule.DocumentElement, $true))
            Mock Get-OpenPathMdmAppLockerPolicyXml { return [string]$stale.OuterXml }

            $health = Get-OpenPathNonAdminAppControlHealth -OpenPathRoot $root

            $health.Healthy | Should -BeFalse
            @($health.ReasonCodes) | Should -Contain 'appcontrol_mdm_policy_mismatch'
        }
    }

    It 'returns administrator user SIDs by SID even when ObjectClass is localized, excluding groups' {
        InModuleScope AppControl {
            $script:adminSids = @(
                [pscustomobject]@{ ObjectClass = 'Usuario'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                [pscustomobject]@{ ObjectClass = 'User'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1002' } },
                [pscustomobject]@{ ObjectClass = 'texto desconocido'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1003' } },
                [pscustomobject]@{ ObjectClass = 'Grupo'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } },
                [pscustomobject]@{ ObjectClass = 'Grupo'; SID = [pscustomobject]@{ Value = 'S-1-5-21-9-9-9-512' } },
                [pscustomobject]@{ ObjectClass = 'Group'; SID = [pscustomobject]@{ Value = 'S-1-12-1-1-2-3-4' } }
            )
            Mock Get-LocalGroup {
                param($SID, $Name, $ErrorAction)
                if ($SID -eq 'S-1-5-32-544') { return [pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } } }
                return @([pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } }, [pscustomobject]@{ Name = 'Users'; SID = [pscustomobject]@{ Value = 'S-1-5-32-545' } })
            }
            Mock Get-LocalGroupMember { return @($script:adminSids) }
            Mock Get-LocalUser {
                return @(
                    [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                    [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1002' } },
                    [pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1003' } }
                )
            }
            Mock Write-OpenPathLog {}

            $sids = @(Get-OpenPathAdministratorUserSids)

            @($sids | Sort-Object) | Should -Be @('S-1-5-21-1-2-3-1001', 'S-1-5-21-1-2-3-1002', 'S-1-5-21-1-2-3-1003')
            $sids | Should -Not -Contain 'S-1-5-32-544'
            $sids | Should -Not -Contain 'S-1-5-21-9-9-9-512'
            $sids | Should -Not -Contain 'S-1-12-1-1-2-3-4'
        }
    }

    It 'excludes domain and Entra groups by SID even when local user lookup is empty' {
        InModuleScope AppControl {
            Mock Get-LocalGroup {
                param($SID, $Name, $ErrorAction)
                if ($SID -eq 'S-1-5-32-544') { return [pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } } }
                return @([pscustomobject]@{ Name = 'Administrators'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } }, [pscustomobject]@{ Name = 'Users'; SID = [pscustomobject]@{ Value = 'S-1-5-32-545' } })
            }
            Mock Get-LocalUser { return @() }
            Mock Get-LocalGroupMember {
                return @(
                    [pscustomobject]@{ ObjectClass = 'Usuario'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } },
                    [pscustomobject]@{ ObjectClass = 'User'; SID = [pscustomobject]@{ Value = 'S-1-5-21-9-9-9-1500' } },
                    [pscustomobject]@{ ObjectClass = 'Grupo'; SID = [pscustomobject]@{ Value = 'S-1-5-32-544' } },
                    [pscustomobject]@{ ObjectClass = 'Grupo'; SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-512' } },
                    [pscustomobject]@{ ObjectClass = 'Group'; SID = [pscustomobject]@{ Value = 'S-1-12-1-1-2-3-4' } }
                )
            }
            Mock Write-OpenPathLog {}

            $sids = @(Get-OpenPathAdministratorUserSids)

            @($sids | Sort-Object) | Should -Be @('S-1-5-21-1-2-3-1001', 'S-1-5-21-9-9-9-1500')
        }
    }
}
