#Requires -Modules Pester

Describe 'AppControl MDM channel' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'AppControl.Channel.ps1')
        . (Join-Path $script:InternalPath 'AppControl.MdmChannel.ps1')

        $global:OpenPathMdmTestStore = @{}
        $global:OpenPathMdmTestFailSet = 0
        $global:OpenPathMdmTestSetCalls = 0
        $global:OpenPathMdmTestGetClassErrors = @{}
        $global:OpenPathMdmTestGetInstanceErrors = @{}
        $global:OpenPathMdmTestRefuseRemove = @()
        function global:Get-CimClass {
            param($Namespace, $ClassName, $ErrorAction)
            if ($global:OpenPathMdmTestGetClassErrors.ContainsKey([string]$ClassName)) {
                throw $global:OpenPathMdmTestGetClassErrors[[string]$ClassName]
            }
            return [pscustomobject]@{ CimClassName = [string]$ClassName }
        }
        function global:Get-CimInstance {
            param($Namespace, $ClassName, $ErrorAction)
            if ($global:OpenPathMdmTestGetInstanceErrors.ContainsKey([string]$ClassName)) {
                throw $global:OpenPathMdmTestGetInstanceErrors[[string]$ClassName]
            }
            $list = $global:OpenPathMdmTestStore[[string]$ClassName]
            if ($null -eq $list) { return @() }
            return @($list.ToArray())
        }
        function global:New-CimInstance {
            param($Namespace, $ClassName, $Property, $ErrorAction)
            if ($global:OpenPathMdmTestFailSet -gt 0) {
                $global:OpenPathMdmTestFailSet--
                throw 'injected WMI write failure'
            }
            $instance = [pscustomobject][ordered]@{
                ParentID   = [string]$Property.ParentID
                InstanceID = [string]$Property.InstanceID
                Policy     = [string]$Property.Policy
            }
            if ($null -eq $global:OpenPathMdmTestStore[[string]$ClassName]) {
                $global:OpenPathMdmTestStore[[string]$ClassName] = [System.Collections.Generic.List[object]]::new()
            }
            $global:OpenPathMdmTestStore[[string]$ClassName].Add($instance)
            return $instance
        }
        function global:Set-CimInstance {
            param($CimInstance, $ErrorAction)
            $global:OpenPathMdmTestSetCalls++
            if ($global:OpenPathMdmTestFailSet -gt 0) {
                $global:OpenPathMdmTestFailSet--
                throw 'injected WMI update failure'
            }
        }
        function global:Remove-CimInstance {
            param($CimInstance, $ErrorAction)
            if ($global:OpenPathMdmTestRefuseRemove -and
                $CimInstance.PSObject.Properties['InstanceID'] -and
                ([string]$CimInstance.InstanceID -in @($global:OpenPathMdmTestRefuseRemove))) {
                return
            }
            foreach ($className in @($global:OpenPathMdmTestStore.Keys)) {
                $list = $global:OpenPathMdmTestStore[$className]
                for ($index = $list.Count - 1; $index -ge 0; $index--) {
                    if ($list[$index] -eq $CimInstance) {
                        $list.RemoveAt($index)
                    }
                }
            }
        }
    }

    BeforeEach {
        $global:OpenPathMdmTestStore = @{}
        $global:OpenPathMdmTestFailSet = 0
        $global:OpenPathMdmTestSetCalls = 0
        $global:OpenPathMdmTestGetClassErrors = @{}
        $global:OpenPathMdmTestGetInstanceErrors = @{}
        $global:OpenPathMdmTestRefuseRemove = @()
    }

    function script:New-TestRulePolicyXml {
        param([string]$ExeName = '')
        if ([string]::IsNullOrEmpty($ExeName)) {
            $ExeName = 'caf' + [char]0x00E9 + ' & test'
        }
        $exeNameEscaped = [System.Security.SecurityElement]::Escape($ExeName)
        return @"
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="11111111-1111-1111-1111-111111111111" Name="$exeNameEscaped" Description="test" UserOrGroupSid="S-1-5-32-545" Action="Allow">
      <Conditions><FilePathCondition Path="*" /></Conditions>
    </FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Script" EnforcementMode="Enabled">
    <FilePathRule Id="22222222-2222-2222-2222-222222222222" Name="script allow" Description="test" UserOrGroupSid="S-1-5-32-545" Action="Allow">
      <Conditions><FilePathCondition Path="*" /></Conditions>
    </FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Appx" EnforcementMode="Enabled">
    <FilePublisherRule Id="33333333-3333-3333-3333-333333333333" Name="appx allow" Description="test" UserOrGroupSid="S-1-5-32-545" Action="Allow">
      <Conditions><FilePublisherCondition PublisherName="CN=Test" ProductName="*" BinaryName="*"><BinaryVersionRange LowSection="*" HighSection="*" /></FilePublisherCondition></Conditions>
    </FilePublisherRule>
  </RuleCollection>
  <RuleCollection Type="Dll" EnforcementMode="NotConfigured" />
  <RuleCollection Type="Msi" EnforcementMode="NotConfigured" />
</AppLockerPolicy>
"@
    }

    It 'writes Exe, Script and Appx and reads the same policy back with accents and ampersand' {
        $expectedName = 'caf' + [char]0x00E9 + ' & test'
        $policy = New-TestRulePolicyXml -ExeName $expectedName

        Set-OpenPathMdmAppLockerPolicy -PolicyXml $policy | Should -BeTrue

        $exeList = @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'])
        $scriptList = @($global:OpenPathMdmTestStore['MDM_AppLocker_Script03'])
        $appxList = @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03'])
        $exeList.Count | Should -Be 1
        $scriptList.Count | Should -Be 1
        $appxList.Count | Should -Be 1
        $exeList[0].ParentID | Should -Be './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'
        $exeList[0].InstanceID | Should -Be 'EXE'
        $scriptList[0].InstanceID | Should -Be 'Script'
        $appxList[0].InstanceID | Should -Be 'StoreApps'
        $exeList[0].Policy | Should -Match '^&lt;RuleCollection'

        $read = Get-OpenPathMdmAppLockerPolicyXml
        $read | Should -Match 'RuleCollection'
        $document = [xml]$read
        $exeCollection = @($document.AppLockerPolicy.RuleCollection | Where-Object { $_.GetAttribute('Type') -eq 'Exe' })[0]
        $exeCollection.FilePathRule.GetAttribute('Name') | Should -Be $expectedName
        $read | Should -Not -Match 'Type="Dll"'
        $read | Should -Not -Match 'Type="Msi"'
    }

    It 'updates an existing OpenPath instance instead of creating a duplicate' {
        $oldPolicy = [System.Net.WebUtility]::HtmlEncode('<RuleCollection Type="Exe" EnforcementMode="AuditOnly" />')
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] = [System.Collections.Generic.List[object]]::new()
        $existing = [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE'; Policy = $oldPolicy }
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'].Add($existing)

        Set-OpenPathMdmAppLockerPolicy -PolicyXml (New-TestRulePolicyXml) | Should -BeTrue

        $exeList = @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'])
        $exeList.Count | Should -Be 1
        $global:OpenPathMdmTestSetCalls | Should -Be 1
        $exeList[0].Policy | Should -Match 'caf'
    }

    It 'compares full policies by their MDM collections and ignores Dll and Msi' {
        $expected = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="11111111-1111-1111-1111-111111111111" Name="exe allow" UserOrGroupSid="S-1-5-32-545" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Dll" EnforcementMode="Enabled">
    <FilePathRule Id="44444444-4444-4444-4444-444444444444" Name="dll allow" UserOrGroupSid="S-1-5-32-545" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Msi" EnforcementMode="NotConfigured" />
</AppLockerPolicy>
'@
        $actual = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="11111111-1111-1111-1111-111111111111" Name="exe allow" UserOrGroupSid="S-1-5-32-545" Action="Allow"><Conditions><FilePathCondition Path="*" /></Conditions></FilePathRule>
  </RuleCollection>
</AppLockerPolicy>
'@
        Test-OpenPathMdmPolicyXmlEqual -Expected $expected -Actual $actual | Should -BeTrue
        Test-OpenPathMdmPolicyXmlEqual -Expected $expected -Actual ($actual -replace 'exe allow', 'other') | Should -BeFalse
    }

    It 'returns empty XML when no OpenPath policy is present' {
        Get-OpenPathMdmAppLockerPolicyXml | Should -Be ''
    }

    It 'deletes an empty collection instead of writing an empty instance' {
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE'; Policy = '&lt;RuleCollection Type=&quot;Exe&quot; /&gt;' })
        $policy = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled" />
  <RuleCollection Type="Script" EnforcementMode="Enabled">
    <FilePathRule Id="22222222-2222-2222-2222-222222222222" Name="script allow" Description="test" UserOrGroupSid="S-1-5-32-545" Action="Allow">
      <Conditions><FilePathCondition Path="*" /></Conditions>
    </FilePathRule>
  </RuleCollection>
  <RuleCollection Type="Appx" EnforcementMode="Enabled" />
</AppLockerPolicy>
'@

        Set-OpenPathMdmAppLockerPolicy -PolicyXml $policy | Should -BeTrue

        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] | Where-Object { $null -ne $_ }).Count | Should -Be 0
        @($global:OpenPathMdmTestStore['MDM_AppLocker_Script03'] | Where-Object { $null -ne $_ }).Count | Should -Be 1
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03'] | Where-Object { $null -ne $_ }).Count | Should -Be 0
    }

    It 'leaves foreign MDM instances untouched and removes only the OpenPath group' {
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] = [System.Collections.Generic.List[object]]::new()
        $foreign = [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OtherVendor'; InstanceID = 'EXE'; Policy = 'foreign' }
        $own = [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE'; Policy = 'own' }
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'].Add($foreign)
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'].Add($own)

        Set-OpenPathMdmAppLockerPolicy -PolicyXml (New-TestRulePolicyXml) | Should -BeTrue
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] | Where-Object { $_.ParentID -like '*OtherVendor' }).Count | Should -Be 1
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] | Where-Object { $_.ParentID -like '*OpenPath' }).Count | Should -Be 1

        Remove-OpenPathMdmAppLockerPolicy | Should -BeTrue
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03']).Count | Should -Be 1
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'][0].ParentID | Should -BeLike '*OtherVendor'
        @($global:OpenPathMdmTestStore['MDM_AppLocker_Script03']).Count | Should -Be 0
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03']).Count | Should -Be 0
    }

    It 'removes OpenPath-owned MSI03 and DLL03 instances and leaves foreign instances untouched' {
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE'; Policy = 'own' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'MSI'; Policy = 'own' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OtherVendor'; InstanceID = 'MSI'; Policy = 'foreign' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'DLL'; Policy = 'own' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OtherVendor'; InstanceID = 'DLL'; Policy = 'foreign' })

        Remove-OpenPathMdmAppLockerPolicy | Should -BeTrue

        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'] | Where-Object { $_.ParentID -like '*OpenPath' }).Count | Should -Be 0
        @($global:OpenPathMdmTestStore['MDM_AppLocker_MSI03']).Count | Should -Be 1
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'][0].ParentID | Should -BeLike '*OtherVendor'
        @($global:OpenPathMdmTestStore['MDM_AppLocker_DLL03']).Count | Should -Be 1
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'][0].ParentID | Should -BeLike '*OtherVendor'
    }

    It 'fails closed when an OpenPath-owned <ClassName> instance refuses to delete' -TestCases @(
        @{ ClassName = 'MDM_AppLocker_MSI03'; InstanceId = 'MSI' }
        @{ ClassName = 'MDM_AppLocker_DLL03'; InstanceId = 'DLL' }
    ) {
        param($ClassName, $InstanceId)
        $global:OpenPathMdmTestStore[$ClassName] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore[$ClassName].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = $InstanceId; Policy = 'own' })
        $global:OpenPathMdmTestRefuseRemove = @($InstanceId)

        $result = Remove-OpenPathMdmAppLockerPolicy

        $result | Should -BeFalse
        (Get-OpenPathMdmAppControlLastError) | Should -Be 'appcontrol_mdm_policy_remove_unverified'
    }

    It 'skips Invalid class errors on optional MSI03 and DLL03 classes' {
        $global:OpenPathMdmTestGetClassErrors['MDM_AppLocker_MSI03'] = 'Invalid class'
        $global:OpenPathMdmTestGetClassErrors['MDM_AppLocker_DLL03'] = 'Invalid class'
        Remove-OpenPathMdmAppLockerPolicy | Should -BeTrue

        $global:OpenPathMdmTestGetClassErrors = @{}
        $global:OpenPathMdmTestGetInstanceErrors['MDM_AppLocker_MSI03'] = 'Invalid class'
        $global:OpenPathMdmTestGetInstanceErrors['MDM_AppLocker_DLL03'] = 'Invalid class'
        Remove-OpenPathMdmAppLockerPolicy | Should -BeTrue
    }

    It 'fails closed on non-class-not-found WMI errors on optional classes' {
        $global:OpenPathMdmTestGetInstanceErrors['MDM_AppLocker_MSI03'] = 'Access denied'

        $result = Remove-OpenPathMdmAppLockerPolicy

        $result | Should -BeFalse
        (Get-OpenPathMdmAppControlLastError) | Should -Match 'Access denied'

        $global:OpenPathMdmTestGetInstanceErrors = @{}
        $global:OpenPathMdmTestGetClassErrors['MDM_AppLocker_DLL03'] = 'Access denied'

        $classProbeResult = Remove-OpenPathMdmAppLockerPolicy

        $classProbeResult | Should -BeFalse
        (Get-OpenPathMdmAppControlLastError) | Should -Match 'Access denied'
    }

    It 'returns non-empty XML when only an orphaned OpenPath-owned <ClassName> instance exists' -TestCases @(
        @{ ClassName = 'MDM_AppLocker_MSI03'; InstanceId = 'MSI'; ExpectedType = 'Msi' }
        @{ ClassName = 'MDM_AppLocker_DLL03'; InstanceId = 'DLL'; ExpectedType = 'Dll' }
    ) {
        param($ClassName, $InstanceId, $ExpectedType)
        $global:OpenPathMdmTestStore[$ClassName] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore[$ClassName].Add(
            [pscustomobject]@{
                ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'
                InstanceID = $InstanceId
                Policy = [System.Net.WebUtility]::HtmlEncode("<RuleCollection Type=`"$ExpectedType`" EnforcementMode=`"Enabled`" />")
            })

        $xml = Get-OpenPathMdmAppLockerPolicyXml

        $xml | Should -Not -BeNullOrEmpty
        $xml | Should -Match "<RuleCollection Type=`"$ExpectedType`""
    }

    It 'removes orphaned OpenPath-owned MSI03 and DLL03 during apply while keeping foreign instances' {
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'MSI'; Policy = 'own' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OtherVendor'; InstanceID = 'MSI'; Policy = 'foreign' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'DLL'; Policy = 'own' })
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OtherVendor'; InstanceID = 'DLL'; Policy = 'foreign' })

        Set-OpenPathMdmAppLockerPolicy -PolicyXml (New-TestRulePolicyXml) | Should -BeTrue

        @($global:OpenPathMdmTestStore['MDM_AppLocker_MSI03']).Count | Should -Be 1
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'][0].ParentID | Should -BeLike '*OtherVendor'
        @($global:OpenPathMdmTestStore['MDM_AppLocker_DLL03']).Count | Should -Be 1
        $global:OpenPathMdmTestStore['MDM_AppLocker_DLL03'][0].ParentID | Should -BeLike '*OtherVendor'
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03']).Count | Should -Be 1
        @($global:OpenPathMdmTestStore['MDM_AppLocker_Script03']).Count | Should -Be 1
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03']).Count | Should -Be 1
    }

    It 'never creates MSI03 or DLL03 instances while applying' {
        Set-OpenPathMdmAppLockerPolicy -PolicyXml (New-TestRulePolicyXml) | Should -BeTrue

        $global:OpenPathMdmTestStore.ContainsKey('MDM_AppLocker_MSI03') | Should -BeFalse
        $global:OpenPathMdmTestStore.ContainsKey('MDM_AppLocker_DLL03') | Should -BeFalse
    }

    It 'fails closed when an orphaned MSI03 instance refuses to delete during apply' {
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'] = [System.Collections.Generic.List[object]]::new()
        $global:OpenPathMdmTestStore['MDM_AppLocker_MSI03'].Add(
            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'MSI'; Policy = 'own' })
        $global:OpenPathMdmTestRefuseRemove = @('MSI')

        $result = Set-OpenPathMdmAppLockerPolicy -PolicyXml (New-TestRulePolicyXml)

        $result | Should -BeFalse
        (Get-OpenPathMdmAppControlLastError) | Should -Be 'appcontrol_mdm_policy_remove_unverified'
    }

    It 'returns false and keeps the error when a write fails midway' {
        $global:OpenPathMdmTestFailSet = 1

        $result = Set-OpenPathMdmAppLockerPolicy -PolicyXml (New-TestRulePolicyXml)

        $result | Should -BeFalse
        (Get-OpenPathMdmAppControlLastError) | Should -Match 'injected WMI write failure'
        @($global:OpenPathMdmTestStore['MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03']).Count | Should -Be 1
    }

    Context 'SYSTEM executor' {
        BeforeAll {
            function global:New-ScheduledTaskAction { param([string]$Execute, [string]$Argument) [pscustomobject]@{ Execute = $Execute; Argument = $Argument } }
            function global:New-ScheduledTaskPrincipal { param([string]$UserId, [string]$RunLevel) [pscustomobject]@{ UserId = $UserId; RunLevel = $RunLevel } }
            function global:New-ScheduledTaskTrigger { param([switch]$Once, [datetime]$At) [pscustomobject]@{ Once = [bool]$Once; At = $At } }
            function global:New-ScheduledTaskSettingsSet {
                param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable, [string]$MultipleInstances, $ExecutionTimeLimit)
                [pscustomobject]@{ MultipleInstances = $MultipleInstances; ExecutionTimeLimit = $ExecutionTimeLimit }
            }
            $global:OpenPathMdmTestTask = $null
            function global:Register-ScheduledTask {
                param($TaskName, $Action, $Trigger, $Principal, $Settings, [switch]$Force, $ErrorAction)
                $global:OpenPathMdmTestTask = [pscustomobject]@{ TaskName = $TaskName; Action = $Action; Principal = $Principal; Settings = $Settings; Unregistered = $false }
            }
            function global:Start-ScheduledTask {
                param($TaskName, $ErrorAction)
                $matches = [regex]::Matches([string]$global:OpenPathMdmTestTask.Action.Argument, '"-RequestPath" "([^"]+)"')
                if ($matches.Count -eq 0) { $matches = [regex]::Matches([string]$global:OpenPathMdmTestTask.Action.Argument, '-RequestPath "([^"]+)"') }
                $requestPath = $matches[0].Groups[1].Value
                $request = Get-Content -LiteralPath $requestPath -Raw -Encoding UTF8 | ConvertFrom-Json
                [System.IO.File]::WriteAllText([string]$request.resultPath, '{"Success":true,"Error":""}', [System.Text.UTF8Encoding]::new($false))
            }
            function global:Unregister-ScheduledTask { param($TaskName, [switch]$Confirm, $ErrorAction) if ($global:OpenPathMdmTestTask) { $global:OpenPathMdmTestTask.Unregistered = $true } }
        }

        BeforeEach {
            $script:ExecutorRoot = Join-Path $TestDrive ('mdm-exec-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:ExecutorRoot -Force | Out-Null
            $global:OpenPathMdmTestTask = $null
            Mock Test-OpenPathAppControlRunningAsSystem { $false }
        }

        It 'runs the one-use SYSTEM task, reads its result and unregisters the task' {
            $policy = New-TestRulePolicyXml
            Invoke-OpenPathAppControlAsSystem -Action Apply -OpenPathRoot $script:ExecutorRoot -PolicyXml $policy | Should -BeTrue

            $global:OpenPathMdmTestTask | Should -Not -BeNullOrEmpty
            $global:OpenPathMdmTestTask.TaskName | Should -Be 'OpenPath-AppControlSystem'
            $global:OpenPathMdmTestTask.Principal.UserId | Should -Be 'SYSTEM'
            $global:OpenPathMdmTestTask.Unregistered | Should -BeTrue
            $global:OpenPathMdmTestTask.Action.Argument | Should -Match 'Invoke-OpenPathAppControlSystem\.ps1'
            $resultPath = Join-Path (Join-Path (Join-Path $script:ExecutorRoot 'data') 'appcontrol-system') 'result.json'
            Test-Path -LiteralPath $resultPath | Should -BeTrue
            Test-Path -LiteralPath (Join-Path (Join-Path (Join-Path $script:ExecutorRoot 'data') 'appcontrol-system') 'request.json') | Should -BeFalse
        }

        It 'runs directly when the caller is already SYSTEM' {
            Mock Set-OpenPathMdmAppLockerPolicy { $true }
            Mock Test-OpenPathAppControlRunningAsSystem { $true }

            Invoke-OpenPathAppControlAsSystem -Action Apply -OpenPathRoot $script:ExecutorRoot -PolicyXml '<AppLockerPolicy Version="1" />' | Should -BeTrue

            Should -Invoke Set-OpenPathMdmAppLockerPolicy -Times 1 -Exactly
            $global:OpenPathMdmTestTask | Should -BeNullOrEmpty
        }
    }
}
