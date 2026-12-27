#Requires -Modules Pester

Describe 'AppControl channel selection' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'EndpointPosture.ps1')
        . (Join-Path $script:InternalPath 'AppControl.Channel.ps1')
    }

    BeforeEach {
        $script:TestCommands = $true
        $script:TestEdition = 'enforced'
        $script:TestMdmClasses = $true
        Mock Test-OpenPathAppLockerCommandsAvailable { [bool]$script:TestCommands }
        Mock Test-OpenPathMdmAppLockerClassesAvailable { [bool]$script:TestMdmClasses }
        Mock Get-OpenPathAppLockerEditionPosture {
            [pscustomobject]@{ State = [string]$script:TestEdition; Findings = @() }
        }
    }

    It 'selects <ExpectedChannel> with reason <ExpectedReason> when commands=<Commands>, edition=<Edition>, mdm classes=<Classes>, switch=<Switch>' -TestCases @(
        @{ Commands = $true; Edition = 'enforced'; Classes = $true; Switch = $true; ExpectedChannel = 'GroupPolicy'; ExpectedReason = '' }
        @{ Commands = $true; Edition = 'enforced'; Classes = $false; Switch = $false; ExpectedChannel = 'GroupPolicy'; ExpectedReason = '' }
        @{ Commands = $true; Edition = 'unknown'; Classes = $false; Switch = $false; ExpectedChannel = 'GroupPolicy'; ExpectedReason = '' }
        @{ Commands = $true; Edition = 'not-enforced'; Classes = $true; Switch = $true; ExpectedChannel = 'Mdm'; ExpectedReason = '' }
        @{ Commands = $true; Edition = 'not-enforced'; Classes = $true; Switch = $false; ExpectedChannel = 'GroupPolicy'; ExpectedReason = 'appcontrol_edition_not_enforced' }
        @{ Commands = $true; Edition = 'not-enforced'; Classes = $false; Switch = $true; ExpectedChannel = 'GroupPolicy'; ExpectedReason = 'appcontrol_edition_not_enforced' }
        @{ Commands = $false; Edition = 'enforced'; Classes = $true; Switch = $true; ExpectedChannel = 'Mdm'; ExpectedReason = '' }
        @{ Commands = $false; Edition = 'not-enforced'; Classes = $true; Switch = $true; ExpectedChannel = 'Mdm'; ExpectedReason = '' }
        @{ Commands = $false; Edition = 'unknown'; Classes = $true; Switch = $false; ExpectedChannel = 'None'; ExpectedReason = 'appcontrol_capability_unavailable' }
        @{ Commands = $false; Edition = 'enforced'; Classes = $false; Switch = $true; ExpectedChannel = 'None'; ExpectedReason = 'appcontrol_capability_unavailable' }
    ) {
        param($Commands, $Edition, $Classes, $Switch, $ExpectedChannel, $ExpectedReason)
        $script:TestCommands = $Commands
        $script:TestEdition = $Edition
        $script:TestMdmClasses = $Classes
        $config = [pscustomobject]@{ appControlMdmChannelEnabled = $Switch }

        $result = Get-OpenPathAppControlChannel -Config $config

        $result.Channel | Should -Be $ExpectedChannel
        $result.ReasonCode | Should -Be $ExpectedReason
    }

    It 'keeps the MDM channel off when the new config key is absent' {
        $script:TestCommands = $false
        $script:TestMdmClasses = $true

        $result = Get-OpenPathAppControlChannel -Config ([pscustomobject]@{})

        $result.Channel | Should -Be 'None'
        $result.ReasonCode | Should -Be 'appcontrol_capability_unavailable'
    }

    It 'reports Home Core patched without commands as MDM instead of GroupPolicy' {
        $script:TestCommands = $false
        $script:TestMdmClasses = $true
        Mock Get-OpenPathAppLockerEditionPosture {
            [pscustomobject]@{ State = (Get-OpenPathAppLockerEditionEnforcementState -EditionId 'Core' -Build '19045' -Revision '2965'); Findings = @() }
        }

        $result = Get-OpenPathAppControlChannel -Config ([pscustomobject]@{ appControlMdmChannelEnabled = $true })

        $result.Channel | Should -Be 'Mdm'
        $result.ReasonCode | Should -Be ''
        Get-OpenPathAppLockerEditionEnforcementState -EditionId 'Core' -Build '19045' -Revision '2965' | Should -Be 'not-enforced'
    }

    It 'normalizes a missing MDM switch to off and preserves an explicit true' {
        . (Join-Path $script:InternalPath 'OpenPathConfig.Model.ps1')

        $default = ConvertTo-OpenPathNormalizedConfig -Config ([pscustomobject]@{ classroomId = 'c1' })
        $enabled = ConvertTo-OpenPathNormalizedConfig -Config ([pscustomobject]@{ appControlMdmChannelEnabled = $true })

        $default.appControlMdmChannelEnabled | Should -BeFalse
        $enabled.appControlMdmChannelEnabled | Should -BeTrue
    }

    It 'normalizes opt-in MSI and DLL AppLocker flags with safe defaults and truthy strings' {
        . (Join-Path $script:InternalPath 'OpenPathConfig.Model.ps1')

        $default = ConvertTo-OpenPathNormalizedConfig -Config ([pscustomobject]@{ classroomId = 'c1' })
        $default.appControlMsiRulesEnabled | Should -BeFalse
        $default.appControlDllRulesEnabled | Should -BeFalse

        $booleans = ConvertTo-OpenPathNormalizedConfig -Config ([pscustomobject]@{
                appControlMsiRulesEnabled = $true
                appControlDllRulesEnabled = $true
            })
        $booleans.appControlMsiRulesEnabled | Should -BeTrue
        $booleans.appControlDllRulesEnabled | Should -BeTrue

        foreach ($truthy in @('true', ' TRUE ', '1', 'yes', 'on', 'Enabled')) {
            $parsed = ConvertTo-OpenPathNormalizedConfig -Config ([pscustomobject]@{
                    appControlMsiRulesEnabled = $truthy
                    appControlDllRulesEnabled = $truthy
                })
            $parsed.appControlMsiRulesEnabled | Should -BeTrue
            $parsed.appControlDllRulesEnabled | Should -BeTrue
        }

        foreach ($falsy in @('false', '0', 'no', 'off', 'disabled', '')) {
            $parsed = ConvertTo-OpenPathNormalizedConfig -Config ([pscustomobject]@{
                    appControlMsiRulesEnabled = $falsy
                    appControlDllRulesEnabled = $falsy
                })
            $parsed.appControlMsiRulesEnabled | Should -BeFalse
            $parsed.appControlDllRulesEnabled | Should -BeFalse
        }
    }

    It 'does not require the AppLocker management cmdlets when MDM is selected' {
        $script:TestCommands = $false
        $script:TestMdmClasses = $true

        $channelEnabled = Get-OpenPathAppControlChannel -Config ([pscustomobject]@{ appControlMdmChannelEnabled = $true })
        $channelDisabled = Get-OpenPathAppControlChannel -Config ([pscustomobject]@{ appControlMdmChannelEnabled = $false })
        $channelEnabled.Channel | Should -Be 'Mdm'
        $channelDisabled.Channel | Should -Be 'None'
    }

    It 'keeps the active collection catalog strictly on Exe, Script and Appx' {
        $catalog = Get-OpenPathMdmAppLockerCollectionCatalog

        @($catalog.Keys) | Should -Be @('Exe', 'Script', 'Appx')
        @($catalog.Keys).Count | Should -Be 3
    }

    It 'exposes cleanup collections including optional MSI03 and DLL03' {
        $catalog = Get-OpenPathMdmAppLockerCleanupCollectionCatalog

        @($catalog.Keys) | Should -Be @('Exe', 'Script', 'Appx', 'Msi', 'Dll')
        $catalog.Exe.Class | Should -Be 'MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'
        $catalog.Exe.Instance | Should -Be 'EXE'
        $catalog.Exe.Optional | Should -BeFalse
        $catalog.Script.Instance | Should -Be 'Script'
        $catalog.Script.Optional | Should -BeFalse
        $catalog.Appx.Instance | Should -Be 'StoreApps'
        $catalog.Appx.Optional | Should -BeFalse
        $catalog.Msi.Class | Should -Be 'MDM_AppLocker_MSI03'
        $catalog.Msi.Instance | Should -Be 'MSI'
        $catalog.Msi.Optional | Should -BeTrue
        $catalog.Dll.Class | Should -Be 'MDM_AppLocker_DLL03'
        $catalog.Dll.Instance | Should -Be 'DLL'
        $catalog.Dll.Optional | Should -BeTrue
    }
}

Describe 'AppControl MDM channel edition reason suppression' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'EndpointPosture.ps1')
        . (Join-Path $script:InternalPath 'AppControl.Channel.ps1')
    }

    It 'does not add appcontrol_edition_not_enforced when the MDM channel is active and healthy' {
        Mock Test-OpenPathAppLockerCommandsAvailable { $false }
        Mock Test-OpenPathMdmAppLockerClassesAvailable { $true }
        Mock Get-OpenPathAppLockerEditionPosture {
            [pscustomobject]@{ State = 'not-enforced'; Findings = @('appcontrol_edition_not_enforced') }
        }
        Mock Get-OpenPathOpenClassroomPosture {
            [pscustomobject]@{ Findings = @() }
        }
        $outcome = [pscustomobject]@{ Status = 'HEALTHY'; Actions = 'watchdog_ok'; ReasonCodes = @() }

        $codes = @(Get-OpenPathOutcomeReasonCodesWithPosture -Outcome $outcome -AppControlEnabled $true -Config ([pscustomobject]@{ appControlMdmChannelEnabled = $true }))

        $codes | Should -Not -Contain 'appcontrol_edition_not_enforced'
        Should -Invoke Get-OpenPathAppLockerEditionPosture -Times 0 -Exactly
    }
}
