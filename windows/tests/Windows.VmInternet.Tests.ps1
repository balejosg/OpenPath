Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Virtual machine Internet: decision and reconciler" {
    BeforeAll {
        $script:libPath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $script:libPath "Network.psm1") -Force -Global -ErrorAction Stop

        # These cmdlets only exist on Windows. The stubs keep the real parameter names so
        # Pester can intercept them with mocks.
        $script:createdCmdStubs = @()
        $stubs = @{
            'Get-NetFirewallRule'              = { [CmdletBinding()] param([string[]]$DisplayName) }
            'New-NetFirewallRule'              = { [CmdletBinding()] param([string]$DisplayName, [string]$Group, [string]$Direction, [string]$Action, [string]$Protocol, [string]$Profile, [string]$Program, [string]$Description) }
            'Remove-NetFirewallRule'           = { [CmdletBinding()] param([string[]]$DisplayName) }
            'Get-PnpDevice'                    = { [CmdletBinding()] param([string[]]$InstanceId, [switch]$PresentOnly) }
        }
        # One cmdlet per kind of condition that a firewall rule can have.
        $script:filterCmdlets = @('Application', 'Port', 'Address', 'Security', 'Interface', 'InterfaceType', 'Service' |
                ForEach-Object { "Get-NetFirewall$($_)Filter" })
        foreach ($name in $stubs.Keys) {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "Function:\global:$name" -Value $stubs[$name]
                $script:createdCmdStubs += $name
            }
        }

        # On Windows the filter cmdlets are CDXML functions with a DynamicParam block. Pester runs
        # that block with the original [CimInstance] parameter, which -RemoveParameterType does not
        # change, so a fake rule passed by name cannot bind. Mock plain functions of the module.
        & (Get-Module Network) {
            foreach ($name in $args[0]) {
                Set-Item -Path "Function:\script:$name" -Value { [CmdletBinding()] param($AssociatedNetFirewallRule) }
            }
        } $script:filterCmdlets

        $script:guidA = 'aaaaaaaa-1111-2222-3333-444444444444'
        $script:guidB = 'bbbbbbbb-1111-2222-3333-444444444444'
        $script:usbA = 'cccccccc-1111-2222-3333-444444444444'
        $script:usbB = 'dddddddd-1111-2222-3333-444444444444'
        $script:now = [DateTime]::SpecifyKind((Get-Date -Year 2026 -Month 12 -Day 24 -Hour 10 -Minute 0 -Second 0 -Millisecond 0), [DateTimeKind]::Utc)

        function New-VmConfig {
            param($Blocked = $true, $AllowedUntil = $null, [switch]$NoFirewall)
            $config = [pscustomobject]@{ vmInternet = [pscustomobject]@{ blocked = $Blocked; allowedUntil = $AllowedUntil } }
            if ($NoFirewall) { $config | Add-Member -MemberType NoteProperty -Name enableFirewall -Value $false }
            return $config
        }

        function New-FakeVirtualBoxFolder {
            param([string[]]$Programs = @('VirtualBoxVM.exe', 'VBoxHeadless.exe', 'VBoxNetNAT.exe', 'VBoxManage.exe'))
            $folder = Join-Path $TestDrive ('vbox-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $folder -Force | Out-Null
            foreach ($program in $Programs) { Set-Content -LiteralPath (Join-Path $folder $program) -Value 'x' }
            return $folder
        }

        # One fake PC: firewall rules, the two USB driver services, running machines and the
        # USB devices they captured. $script:pc.Actions records every change in order.
        function New-FakePc {
            $script:pc = @{
                InstallDir   = (New-FakeVirtualBoxFolder)
                Rules        = [System.Collections.ArrayList]@()
                RuleFailure  = $false
                RemoveFails  = $false
                RegistryRules = $null
                Drivers      = @{
                    VBoxUSBMon = @{ Start = 1; State = 'Running' }
                    VBoxUSB    = @{ Start = 3; State = 'Stopped' }
                }
                StopPending  = $false
                ConfigFails  = @()
                Processes    = @()
                Vms          = @{}
                HostDevices  = @()
                CafeErrors   = @()
                Actions      = [System.Collections.Generic.List[string]]::new()
                Commands     = [System.Collections.Generic.List[object]]::new()
                Logs         = [System.Collections.Generic.List[string]]::new()
            }
            $script:pc.UsbState = Join-Path $TestDrive ('usb-' + [guid]::NewGuid().ToString('N') + '.json')
            $script:pc.UsbRefusal = Join-Path $TestDrive ('refusal-' + [guid]::NewGuid().ToString('N') + '.json')
            $script:pc.Notices = [System.Collections.Generic.List[object]]::new()
            $script:pc.NoticeFails = $false
            $script:pc.Clock = $script:now
            $script:pc.StoredConfig = $null
            $script:pc.PostureState = Join-Path $TestDrive ('posture-' + [guid]::NewGuid().ToString('N') + '.json')
        }

        function Add-FakeVm {
            param([int]$SessionId, [string]$VmId, [string]$Name = 'vm', [string[]]$UsbIds = @(), [string]$Process = 'VirtualBoxVM')
            if (-not $script:pc.Vms.ContainsKey($SessionId)) { $script:pc.Vms[$SessionId] = [System.Collections.ArrayList]@() }
            [void]$script:pc.Vms[$SessionId].Add(@{ Id = $VmId; Name = $Name; Usb = [System.Collections.ArrayList]@($UsbIds) })
            $script:pc.Processes += [pscustomobject]@{ Name = $Process; SessionId = $SessionId }
        }

        function Get-FakeAttachedCount {
            $count = 0
            foreach ($session in $script:pc.Vms.Values) { foreach ($vm in $session) { $count += $vm.Usb.Count } }
            return $count
        }

        function Invoke-FakeVBoxManage {
            param([int]$SessionId, [string[]]$Arguments)
            $vms = @()
            if ($script:pc.Vms.ContainsKey($SessionId)) { $vms = @($script:pc.Vms[$SessionId]) }
            $output = ''
            $exit = 0
            if ($Arguments[0] -eq 'list') {
                $output = (@($vms | ForEach-Object { '"{0}" {{{1}}}' -f $_.Name, $_.Id }) -join "`r`n")
            }
            elseif ($Arguments[0] -eq 'showvminfo') {
                $vm = @($vms | Where-Object { $_.Id -eq $Arguments[1] })[0]
                if (-not $vm) { $exit = 1 }
                else {
                    $lines = @(('name="{0}"' -f $vm.Name), ('UUID="{0}"' -f $vm.Id))
                    $index = 0
                    # Copied from VirtualBox 7.2.10 with a captured network adapter.
                    $lines += 'usb="off"'
                    foreach ($usb in $vm.Usb) {
                        $index++
                        $lines += ('USBAttachActive{0}="{1}"' -f $index, $usb)
                        $lines += ('USBAttachVendorId{0}=0x0525' -f $index)
                        $lines += ('USBAttachProduct{0}="RNDIS/QEMU USB Network Device"' -f $index)
                        $lines += ('USBAttachAddress{0}="\\\\?\\usb#vid_80ee&pid_cafe#1-0000:00:1a.7-1#{{00873fdf-cafe-80ee-aa5e-00c04fb1720b}}"' -f $index)
                    }
                    $output = $lines -join "`r`n"
                }
            }
            elseif ($Arguments[0] -eq 'controlvm') {
                $vm = @($vms | Where-Object { $_.Id -eq $Arguments[1] })[0]
                if (-not $vm) { $exit = 1 }
                else { $vm.Usb.Remove($Arguments[3]) }
            }
            return [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = $exit; Output = $output }
        }

        function Register-FakePcMocks {
            Mock Write-OpenPathLog { $script:pc.Logs.Add([string]$Message) } -ModuleName Network
            Mock Get-OpenPathVirtualBoxRegistryInstallDir { $script:pc.InstallDir } -ModuleName Network
            Mock Get-OpenPathVmUsbStatePath { $script:pc.UsbState } -ModuleName Network
            Mock Get-OpenPathVmInternetStatePath { $script:pc.PostureState } -ModuleName Network
            Mock Get-OpenPathVmUsbRefusalPath { $script:pc.UsbRefusal } -ModuleName Network
            Mock Get-OpenPathVmInternetClock { $script:pc.Clock } -ModuleName Network
            Mock Get-OpenPathConfig { if ($script:pc.StoredConfig) { $script:pc.StoredConfig } else { throw 'no config' } } -ModuleName Network
            Mock Send-OpenPathSessionMessage {
                $script:pc.Notices.Add([pscustomobject]@{ SessionId = $SessionId; Message = $Message; Title = [string]$Title; TimeoutSeconds = $TimeoutSeconds })
                return (-not $script:pc.NoticeFails)
            } -ModuleName Network
            Mock Stop-OpenPathVmProcess {
                $script:pc.Actions.Add('close machines')
                $script:pc.Processes = @()
                $script:pc.Vms = @{}
            } -ModuleName Network
            Mock Get-OpenPathVmInternetRegistryRules { if ($null -ne $script:pc.RegistryRules) { , $script:pc.RegistryRules } } -ModuleName Network
            Mock Get-NetFirewallRule {
                $patterns = @($DisplayName)
                @($script:pc.Rules | Where-Object { $rule = $_; @($patterns | Where-Object { $rule.DisplayName -like $_ }).Count -gt 0 })
            } -ModuleName Network
            Mock New-NetFirewallRule {
                if ($script:pc.RuleFailure) { throw 'the firewall service is not available' }
                [void]$script:pc.Rules.Add([pscustomobject]@{
                        DisplayName = $DisplayName; Group = $Group; Direction = $Direction; Action = $Action
                        Protocol = $Protocol; Profile = $Profile; Program = $Program; Enabled = 'True'
                        LocalPort = 'Any'; RemotePort = 'Any'; LocalAddress = 'Any'; RemoteAddress = 'Any'
                        LocalUser = 'Any'; InterfaceAlias = 'Any'; InterfaceType = 'Any'; Service = 'Any'
                    })
                $script:pc.Actions.Add("rule+ $DisplayName")
            } -ModuleName Network
            Mock Remove-NetFirewallRule {
                if ($script:pc.RemoveFails) { throw 'the firewall service is not available' }
                foreach ($name in @($DisplayName)) {
                    foreach ($rule in @($script:pc.Rules | Where-Object { $_.DisplayName -eq $name })) { $script:pc.Rules.Remove($rule) }
                    $script:pc.Actions.Add("rule- $name")
                }
            } -ModuleName Network
            # The real cmdlets return one object per kind of condition; the fake rule has them all.
            foreach ($filter in $script:filterCmdlets) {
                Mock $filter { $AssociatedNetFirewallRule } -ModuleName Network
            }
            Mock Get-OpenPathVmUsbDriverStartValue {
                if ($script:pc.Drivers.ContainsKey($Name)) { $script:pc.Drivers[$Name].Start } else { $null }
            } -ModuleName Network
            Mock Get-OpenPathVmUsbDriverRunState {
                if ($script:pc.Drivers.ContainsKey($Name)) { $script:pc.Drivers[$Name].State } else { '' }
            } -ModuleName Network
            Mock Invoke-OpenPathServiceControl {
                $verb = $Arguments[0]; $service = $Arguments[1]
                if ($verb -eq 'config') {
                    if ($script:pc.ConfigFails -contains $service) { return 5 }
                    $values = @{ boot = 0; system = 1; auto = 2; demand = 3; disabled = 4 }
                    $script:pc.Drivers[$service].Start = $values[$Arguments[3]]
                    $script:pc.Actions.Add("config $service $($Arguments[3])")
                    return 0
                }
                if ($verb -eq 'stop') {
                    $script:pc.Drivers[$service].State = $(if ($script:pc.StopPending) { 'Stop Pending' } else { 'Stopped' })
                    $script:pc.Actions.Add("stop $service")
                    return 0
                }
                $script:pc.Actions.Add("start $service")
                if ($script:pc.Drivers[$service].Start -eq 4 -or $script:pc.Drivers[$service].State -eq 'Stop Pending') { return 1056 }
                $script:pc.Drivers[$service].State = 'Running'
                return 0
            } -ModuleName Network
            Mock Get-OpenPathVmProcess {
                $wanted = @($Name)
                @($script:pc.Processes | Where-Object { $wanted -contains $_.Name })
            } -ModuleName Network
            Mock Get-PnpDevice {
                $devices = @($script:pc.HostDevices) + @($script:pc.CafeErrors)
                $count = Get-FakeAttachedCount
                for ($index = 0; $index -lt $count; $index++) {
                    $devices += [pscustomobject]@{ InstanceId = "USB\VID_80EE&PID_CAFE\$index"; Status = 'OK' }
                }
                @($devices)
            } -ModuleName Network
            Mock Invoke-OpenPathSessionProcess {
                $script:pc.Commands.Add([pscustomobject]@{ SessionId = $SessionId; FilePath = $FilePath; Arguments = @($Arguments); TimeoutSeconds = $TimeoutSeconds })
                $script:pc.Actions.Add("vboxmanage $(@($Arguments)[0])")
                Invoke-FakeVBoxManage -SessionId $SessionId -Arguments @($Arguments)
            } -ModuleName Network
        }

        function Sync-FakePc {
            param($Config = (New-VmConfig), [bool]$ProtectionActive = $true, [DateTime]$Now = $script:now)
            $result = Sync-OpenPathVmInternetState -Config $Config -ProtectionActive $ProtectionActive -Now $Now
            # The reconciler catches errors: without this a failing test does not say why.
            if ($result.Posture -eq 'failed') { Write-Host "Virtual machine sync failed: $($result.Reason)" }
            return $result
        }

        function Get-FakeRuleNames { @($script:pc.Rules | ForEach-Object { $_.DisplayName } | Sort-Object) }

        function Get-FakePosture {
            if (-not (Test-Path -LiteralPath $script:pc.PostureState)) { return '' }
            return [string](Get-Content -LiteralPath $script:pc.PostureState -Raw | ConvertFrom-Json).posture
        }
    }

    AfterAll {
        # A fresh module drops the filter functions added in BeforeAll.
        Import-Module (Join-Path $script:libPath "Network.psm1") -Force -Global
        foreach ($cmd in @($script:createdCmdStubs)) {
            # Without the scope prefix: "Function:\global:x" removes nothing and does not fail.
            Remove-Item -Path "Function:\$cmd" -ErrorAction SilentlyContinue
        }
    }

    BeforeEach {
        New-FakePc
        Register-FakePcMocks
    }

    Context "Get-OpenPathVmInternetDecision" {
        It "does nothing without the setting (older server)" {
            $decision = Get-OpenPathVmInternetDecision -Config ([pscustomobject]@{}) -ProtectionActive $true -Now $script:now

            $decision.Configured | Should -BeFalse
            $decision.Blocked | Should -BeFalse
        }

        It "does not count a null setting or a null config as configured" {
            (Get-OpenPathVmInternetDecision -Config ([pscustomobject]@{ vmInternet = $null }) -ProtectionActive $true -Now $script:now).Configured | Should -BeFalse
            (Get-OpenPathVmInternetDecision -Config $null -ProtectionActive $true -Now $script:now).Configured | Should -BeFalse
        }

        It "<Case>" -TestCases @(
            @{ Case = 'cuts without a permission'; Blocked = $true; Until = $null; Active = $true; Expected = $true }
            @{ Case = 'cuts with an empty permission'; Blocked = $true; Until = ''; Active = $true; Expected = $true }
            @{ Case = 'cuts with an expired permission'; Blocked = $true; Until = '2026-12-24T09:59:59.000Z'; Active = $true; Expected = $true }
            @{ Case = 'cuts exactly at the end of the permission'; Blocked = $true; Until = '2026-12-24T10:00:00.000Z'; Active = $true; Expected = $true }
            @{ Case = 'allows one second before the end'; Blocked = $true; Until = '2026-12-24T10:00:01Z'; Active = $true; Expected = $false }
            @{ Case = 'compares a date with offset in UTC'; Blocked = $true; Until = '2026-12-24T10:30:00+01:00'; Active = $true; Expected = $true }
            @{ Case = 'cuts with an unreadable date'; Blocked = $true; Until = 'tomorrow'; Active = $true; Expected = $true }
            @{ Case = 'cuts with a localized date'; Blocked = $true; Until = '24/12/2026 23:00'; Active = $true; Expected = $true }
            @{ Case = 'cuts with a date without time zone'; Blocked = $true; Until = '2026-12-24T23:00:00'; Active = $true; Expected = $true }
            @{ Case = 'cuts with an impossible date'; Blocked = $true; Until = '2026-13-45T23:00:00Z'; Active = $true; Expected = $true }
            @{ Case = 'cuts with a number as date'; Blocked = $true; Until = 5; Active = $true; Expected = $true }
            @{ Case = 'allows when the classroom default is allowed'; Blocked = $false; Until = $null; Active = $true; Expected = $false }
            @{ Case = 'cuts when blocked is missing'; Blocked = $null; Until = '2026-12-24T23:00:00Z'; Active = $true; Expected = $true }
            @{ Case = 'cuts when blocked is not a boolean'; Blocked = 'false'; Until = $null; Active = $true; Expected = $true }
            @{ Case = 'allows without protection'; Blocked = $true; Until = $null; Active = $false; Expected = $false }
            @{ Case = 'allows an invalid setting without protection'; Blocked = 'x'; Until = 'x'; Active = $false; Expected = $false }
        ) {
            param($Case, $Blocked, $Until, $Active, $Expected)

            $decision = Get-OpenPathVmInternetDecision -Config (New-VmConfig -Blocked $Blocked -AllowedUntil $Until) -ProtectionActive $Active -Now $script:now

            $decision.Configured | Should -BeTrue
            $decision.Blocked | Should -Be $Expected
            $decision.Reason | Should -Not -BeNullOrEmpty
        }

        It "accepts the permission as a DateTime (PowerShell 7 JSON)" {
            $later = $script:now.AddMinutes(5)
            (Get-OpenPathVmInternetDecision -Config (New-VmConfig -AllowedUntil $later) -ProtectionActive $true -Now $script:now).Blocked | Should -BeFalse
            (Get-OpenPathVmInternetDecision -Config (New-VmConfig -AllowedUntil $later.ToLocalTime()) -ProtectionActive $true -Now $script:now).Blocked | Should -BeFalse
            (Get-OpenPathVmInternetDecision -Config (New-VmConfig -AllowedUntil $script:now) -ProtectionActive $true -Now $script:now).Blocked | Should -BeTrue
        }

        It "compares a local Now in UTC" {
            $config = New-VmConfig -AllowedUntil '2026-12-24T10:00:01Z'
            (Get-OpenPathVmInternetDecision -Config $config -ProtectionActive $true -Now $script:now.ToLocalTime()).Blocked | Should -BeFalse
        }

        It "expires offline: the same stored setting cuts once the time passes" {
            $config = New-VmConfig -AllowedUntil '2026-12-24T11:00:00Z'
            (Get-OpenPathVmInternetDecision -Config $config -ProtectionActive $true -Now $script:now).Blocked | Should -BeFalse
            (Get-OpenPathVmInternetDecision -Config $config -ProtectionActive $true -Now $script:now.AddHours(1)).Blocked | Should -BeTrue
        }
    }

    Context "VirtualBox programs and firewall rules" {
        It "returns an empty folder when the registry has nothing or the folder is gone" {
            $script:pc.InstallDir = ''
            Get-OpenPathVirtualBoxInstallDir | Should -Be ''
            $script:pc.InstallDir = Join-Path $TestDrive 'gone'
            Get-OpenPathVirtualBoxInstallDir | Should -Be ''
            @(Get-OpenPathVmNetworkPrograms).Count | Should -Be 0
        }

        It "returns only the network programs that exist" {
            $script:pc.InstallDir = New-FakeVirtualBoxFolder -Programs @('VirtualBoxVM.exe', 'VBoxNetNAT.exe', 'VBoxManage.exe')

            $programs = @(Get-OpenPathVmNetworkPrograms)

            $programs.Count | Should -Be 2
            @($programs | ForEach-Object { Split-Path $_ -Leaf } | Sort-Object) | Should -Be @('VBoxNetNAT.exe', 'VirtualBoxVM.exe')
        }

        It "describes one outbound block rule per program" {
            $rules = @(Get-OpenPathVmInternetFirewallRules -Programs @('C:\Program Files\Oracle\VirtualBox\VirtualBoxVM.exe', 'C:\Program Files\Oracle\VirtualBox\VBoxHeadless.exe') -RulePrefix 'OpenPath-DNS')

            $rules.Count | Should -Be 2
            $rules[0].DisplayName | Should -Be 'OpenPath-DNS-Block-VM-VirtualBoxVM'
            $rules[1].DisplayName | Should -Be 'OpenPath-DNS-Block-VM-VBoxHeadless'
            $rules[0].Program | Should -Be 'C:\Program Files\Oracle\VirtualBox\VirtualBoxVM.exe'
            foreach ($rule in $rules) {
                $rule.Direction | Should -Be 'Outbound'
                $rule.Action | Should -Be 'Block'
                $rule.Protocol | Should -Be 'Any'
                $rule.Profile | Should -Be 'Any'
            }
        }
    }

    Context "Sync-OpenPathVmInternetState" {
        It "touches no rule and no driver without VirtualBox" {
            $script:pc.InstallDir = ''

            $result = Sync-FakePc

            $result.Posture | Should -Be 'none'
            Get-FakePosture | Should -Be 'none'
            $script:pc.Actions.Count | Should -Be 0
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeFalse
        }

        It "creates the three rules and disables both drivers when blocked" {
            $result = Sync-FakePc

            $result.Posture | Should -Be 'blocked'
            Get-FakePosture | Should -Be 'blocked'
            Get-FakeRuleNames | Should -Be @('OpenPath-DNS-Block-VM-VBoxHeadless', 'OpenPath-DNS-Block-VM-VBoxNetNAT', 'OpenPath-DNS-Block-VM-VirtualBoxVM')
            @($script:pc.Rules | Where-Object { $_.Group -ne 'OpenPath' }).Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 4
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 4
        }

        It "changes nothing and logs nothing on the second run" {
            Sync-FakePc | Out-Null
            $written = (Get-Item -LiteralPath $script:pc.PostureState).LastWriteTimeUtc
            $stateText = Get-Content -LiteralPath $script:pc.PostureState -Raw
            $script:pc.Actions.Clear()
            $script:pc.Logs.Clear()

            Sync-FakePc -Now $script:now.AddMinutes(1) | Out-Null

            $script:pc.Actions.Count | Should -Be 0
            $script:pc.Logs.Count | Should -Be 0
            Get-Content -LiteralPath $script:pc.PostureState -Raw | Should -BeExactly $stateText
            (Get-Item -LiteralPath $script:pc.PostureState).LastWriteTimeUtc | Should -Be $written
        }

        It "asks the firewall nothing when the registry already shows the expected rules" {
            Sync-FakePc | Out-Null
            # Text stored by Windows 10 for the real rules.
            $script:pc.RegistryRules = @($script:pc.Rules | ForEach-Object {
                    "v2.30|Action=Block|Active=TRUE|Dir=Out|App=$($_.Program)|Name=$($_.DisplayName)|Desc=Blocks Internet access of virtual machines|EmbedCtxt=OpenPath|"
                })

            (Sync-FakePc).Posture | Should -Be 'blocked'

            Should -Invoke Get-NetFirewallRule -ModuleName Network -Times 1 -Exactly
            Should -Invoke Get-NetFirewallApplicationFilter -ModuleName Network -Times 0 -Exactly
        }

        It "asks the firewall nothing on a PC without rules to remove" {
            $script:pc.RegistryRules = @()

            (Sync-FakePc -Config ([pscustomobject]@{})).Posture | Should -Be ''

            Should -Invoke Get-NetFirewallRule -ModuleName Network -Times 0 -Exactly
        }

        It "does the full check when a stored rule <Case>" -TestCases @(
            @{ Case = 'is disabled'; From = 'Active=TRUE'; To = 'Active=FALSE' }
            @{ Case = 'allows'; From = 'Action=Block'; To = 'Action=Allow' }
            @{ Case = 'is inbound'; From = 'Dir=Out'; To = 'Dir=In' }
            @{ Case = 'points at another program'; From = 'VBoxNetNAT.exe'; To = 'Other.exe' }
            @{ Case = 'has another name'; From = 'VM-VBoxHeadless'; To = 'VM-Old' }
            @{ Case = 'covers one profile'; From = '|Dir=Out|'; To = '|Dir=Out|Profile=Domain|' }
            @{ Case = 'covers one port'; From = '|Dir=Out|'; To = '|Dir=Out|Protocol=6|RPort=9999|' }
            @{ Case = 'covers one address'; From = '|Dir=Out|'; To = '|Dir=Out|RA4=192.0.2.1|' }
            @{ Case = 'covers one user'; From = '|Dir=Out|'; To = '|Dir=Out|LUAuth=O:LSD:(A;;CC;;;S-1-5-18)|' }
        ) {
            param($Case, $From, $To)
            Sync-FakePc | Out-Null
            $script:pc.RegistryRules = @($script:pc.Rules | ForEach-Object {
                    "v2.30|Action=Block|Active=TRUE|Dir=Out|App=$($_.Program)|Name=$($_.DisplayName)|".Replace($From, $To)
                })

            Sync-FakePc | Out-Null

            Should -Invoke Get-NetFirewallRule -ModuleName Network -Times 2 -Exactly
        }

        It "replaces only the rule that <Case>" -TestCases @(
            @{ Case = 'points to an old folder'; Property = 'Program'; Value = 'C:\old\VBoxHeadless.exe' }
            @{ Case = 'is disabled'; Property = 'Enabled'; Value = 'False' }
            @{ Case = 'allows'; Property = 'Action'; Value = 'Allow' }
            @{ Case = 'is inbound'; Property = 'Direction'; Value = 'Inbound' }
            @{ Case = 'covers one profile'; Property = 'Profile'; Value = 'Domain' }
            @{ Case = 'covers one protocol'; Property = 'Protocol'; Value = 'TCP' }
            @{ Case = 'covers one port'; Property = 'RemotePort'; Value = '9999' }
            @{ Case = 'covers one address'; Property = 'RemoteAddress'; Value = '192.0.2.1' }
            @{ Case = 'covers one user'; Property = 'LocalUser'; Value = 'O:LSD:(A;;CC;;;S-1-5-18)' }
            @{ Case = 'covers one kind of network card'; Property = 'InterfaceType'; Value = 'Wireless' }
        ) {
            param($Case, $Property, $Value)
            Sync-FakePc | Out-Null
            $rule = @($script:pc.Rules | Where-Object { $_.DisplayName -like '*VBoxHeadless' })[0]
            $rule.$Property = $Value
            $script:pc.Actions.Clear()

            Sync-FakePc | Out-Null

            @($script:pc.Actions) | Should -Be @('rule- OpenPath-DNS-Block-VM-VBoxHeadless', 'rule+ OpenPath-DNS-Block-VM-VBoxHeadless')
            @($script:pc.Rules | Where-Object { $_.DisplayName -like '*VBoxHeadless' })[0].$Property | Should -Not -Be $Value
        }

        It "removes the rules and restores the drivers when allowed, rules first" {
            Sync-FakePc | Out-Null
            $script:pc.Actions.Clear()

            $result = Sync-FakePc -Config (New-VmConfig -AllowedUntil '2026-12-24T11:00:00Z')

            $result.Posture | Should -Be 'allowed'
            $script:pc.Rules.Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 3
            $script:pc.Drivers.VBoxUSBMon.State | Should -Be 'Running'
            $actions = @($script:pc.Actions)
            $lastRuleRemoval = 0
            $firstDriver = $actions.Count
            for ($index = 0; $index -lt $actions.Count; $index++) {
                if ($actions[$index] -like 'rule- *') { $lastRuleRemoval = $index }
                elseif ($index -lt $firstDriver) { $firstDriver = $index }
            }
            $lastRuleRemoval | Should -BeLessThan $firstDriver
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeFalse
        }

        It "allows when protection is not active" {
            Sync-FakePc | Out-Null

            $result = Sync-FakePc -ProtectionActive $false

            $result.Posture | Should -Be 'allowed'
            $script:pc.Rules.Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
        }

        It "undoes its changes and reports no posture once the setting disappears" {
            Sync-FakePc | Out-Null

            $result = Sync-FakePc -Config ([pscustomobject]@{})

            $result.Posture | Should -Be ''
            Test-Path -LiteralPath $script:pc.PostureState | Should -BeFalse
            $script:pc.Rules.Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 3
        }

        It "does nothing on a PC that never had the setting" {
            Sync-FakePc -Config ([pscustomobject]@{}) | Out-Null

            $script:pc.Actions.Count | Should -Be 0
            $script:pc.Logs.Count | Should -Be 0
        }

        It "starts cut after booting with an expired permission" {
            $result = Sync-FakePc -Config (New-VmConfig -AllowedUntil '2026-12-23T11:00:00Z')

            $result.Posture | Should -Be 'blocked'
            $script:pc.Rules.Count | Should -Be 3
        }

        It "orders rules, then drivers, then the take-back" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            $script:pc.StopPending = $true

            Sync-FakePc | Out-Null

            $actions = @($script:pc.Actions)
            $lastRule = [array]::LastIndexOf($actions, 'rule+ OpenPath-DNS-Block-VM-VBoxNetNAT')
            $driver = [array]::IndexOf($actions, 'config VBoxUSBMon disabled')
            $lastDriver = [array]::IndexOf($actions, 'config VBoxUSB disabled')
            $detach = [array]::IndexOf($actions, 'vboxmanage controlvm')
            $lastRule | Should -BeGreaterThan -1
            $driver | Should -BeGreaterThan $lastRule
            $detach | Should -BeGreaterThan $lastDriver
        }

        It "picks up VirtualBox installed later" {
            $folder = $script:pc.InstallDir
            $script:pc.InstallDir = ''
            (Sync-FakePc).Posture | Should -Be 'none'

            $script:pc.InstallDir = $folder

            (Sync-FakePc).Posture | Should -Be 'blocked'
            $script:pc.Rules.Count | Should -Be 3
        }

        It "cuts again the drivers a VirtualBox repair re-enabled, keeping the originals" {
            Sync-FakePc | Out-Null
            $saved = Get-Content -LiteralPath $script:pc.UsbState -Raw
            $script:pc.Drivers.VBoxUSBMon.Start = 2
            $script:pc.Drivers.VBoxUSBMon.State = 'Running'

            (Sync-FakePc).Posture | Should -Be 'blocked'

            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 4
            $script:pc.Drivers.VBoxUSBMon.State | Should -Be 'Stopped'
            Get-Content -LiteralPath $script:pc.UsbState -Raw | Should -BeExactly $saved
        }

        It "removes our drivers cut when VirtualBox is uninstalled" {
            Sync-FakePc | Out-Null
            $script:pc.InstallDir = ''
            $script:pc.Drivers = @{}

            (Sync-FakePc).Posture | Should -Be 'none'

            $script:pc.Rules.Count | Should -Be 0
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeFalse
        }

        It "reports failed when the rules cannot be made, and still cuts USB" {
            $script:pc.RuleFailure = $true

            $result = Sync-FakePc

            $result.Posture | Should -Be 'failed'
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 4
        }

        It "keeps reporting blocked while the rules cannot be removed" {
            Sync-FakePc | Out-Null
            $script:pc.RemoveFails = $true
            $allowed = New-VmConfig -AllowedUntil '2026-12-24T11:00:00Z'

            (Sync-FakePc -Config $allowed).Posture | Should -Be 'blocked'

            $script:pc.RemoveFails = $false
            (Sync-FakePc -Config $allowed).Posture | Should -Be 'allowed'
        }

        It "makes no rules and reports failed when the firewall is disabled by configuration" {
            $result = Sync-FakePc -Config (New-VmConfig -NoFirewall)

            $result.Posture | Should -Be 'failed'
            $script:pc.Rules.Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 4
        }

        It "reports pending when a driver cannot be disabled, without logging every run" {
            $script:pc.ConfigFails = @('VBoxUSB')

            (Sync-FakePc).Posture | Should -Be 'pending'
            $script:pc.Logs.Clear()
            (Sync-FakePc).Posture | Should -Be 'pending'

            $script:pc.Logs.Count | Should -Be 0
        }
    }

    Context "USB drivers" {
        It "can still undo a cut when another run restored the drivers halfway" {
            Set-OpenPathVmUsbState -Blocked $true | Out-Null
            $script:allowed = $false
            Mock Get-OpenPathVmUsbDriverStartValue {
                if (-not $script:allowed) {
                    # An allow that ran without its turn, after this run read the saved state.
                    $script:allowed = $true
                    $script:pc.Drivers.VBoxUSBMon.Start = 1
                    $script:pc.Drivers.VBoxUSB.Start = 3
                    Remove-Item -LiteralPath $script:pc.UsbState -Force
                }
                $script:pc.Drivers[$Name].Start
            } -ModuleName Network

            (Set-OpenPathVmUsbState -Blocked $true).Success | Should -BeTrue
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 4
            Set-OpenPathVmUsbState -Blocked $false | Out-Null

            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 3
        }

        It "saves the original start types once and restores them" {
            $script:pc.Drivers.VBoxUSBMon.Start = 2

            (Set-OpenPathVmUsbState -Blocked $true).Success | Should -BeTrue
            $first = Get-Content -LiteralPath $script:pc.UsbState -Raw
            Set-OpenPathVmUsbState -Blocked $true | Out-Null

            Get-Content -LiteralPath $script:pc.UsbState -Raw | Should -BeExactly $first
            $bytes = [System.IO.File]::ReadAllBytes($script:pc.UsbState)
            @($bytes[0..2]) | Should -Be @(0xEF, 0xBB, 0xBF)
            $saved = (Get-Content -LiteralPath $script:pc.UsbState -Raw | ConvertFrom-Json).drivers
            $saved.VBoxUSBMon | Should -Be 'auto'
            $saved.VBoxUSB | Should -Be 'demand'

            Set-OpenPathVmUsbState -Blocked $false | Out-Null

            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 2
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 3
        }

        It "uses the normal values for drivers found disabled with nothing saved" {
            $script:pc.Drivers.VBoxUSBMon.Start = 4
            $script:pc.Drivers.VBoxUSB.Start = 4

            Set-OpenPathVmUsbState -Blocked $true | Out-Null
            Set-OpenPathVmUsbState -Blocked $false | Out-Null

            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 3
        }

        It "accepts VBoxUSB absent and saves it when it appears" {
            $script:pc.Drivers.Remove('VBoxUSB')

            (Set-OpenPathVmUsbState -Blocked $true).Success | Should -BeTrue
            $script:pc.Drivers.VBoxUSB = @{ Start = 3; State = 'Stopped' }
            (Set-OpenPathVmUsbState -Blocked $true).Success | Should -BeTrue

            $script:pc.Drivers.VBoxUSB.Start | Should -Be 4
            (Get-Content -LiteralPath $script:pc.UsbState -Raw | ConvertFrom-Json).drivers.VBoxUSB | Should -Be 'demand'
        }

        It "does not treat a stop that stays pending as pending or failed" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA
            $script:pc.StopPending = $true

            (Sync-FakePc).Posture | Should -Be 'blocked'
            $script:pc.Actions.Clear()
            (Sync-FakePc).Posture | Should -Be 'blocked'

            @($script:pc.Actions | Where-Object { $_ -like 'stop *' }).Count | Should -Be 0
        }

        It "defers the driver start while VirtualBox is open and finishes on the next run" {
            $script:pc.StopPending = $true
            Sync-FakePc | Out-Null
            Add-FakeVm -SessionId 2 -VmId $script:guidA
            $allowed = New-VmConfig -Blocked $false
            $script:pc.Actions.Clear()

            (Sync-FakePc -Config $allowed).Posture | Should -Be 'allowed'

            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
            @($script:pc.Actions | Where-Object { $_ -like 'start *' }).Count | Should -Be 0
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeTrue

            $script:pc.Processes = @()
            $script:pc.Drivers.VBoxUSBMon.State = 'Stopped'
            Sync-FakePc -Config $allowed | Out-Null

            $script:pc.Drivers.VBoxUSBMon.State | Should -Be 'Running'
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeFalse
        }

        It "waits for VBoxSVC too before starting the monitor" {
            Set-OpenPathVmUsbState -Blocked $true | Out-Null
            $script:pc.Processes = @([pscustomobject]@{ Name = 'VBoxSVC'; SessionId = 2 })

            Set-OpenPathVmUsbState -Blocked $false | Out-Null

            @($script:pc.Actions | Where-Object { $_ -like 'start *' }).Count | Should -Be 0
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeTrue
        }

        It "keeps the state file while the monitor is still stopping" {
            $script:pc.StopPending = $true
            Set-OpenPathVmUsbState -Blocked $true | Out-Null

            Set-OpenPathVmUsbState -Blocked $false | Out-Null

            Test-Path -LiteralPath $script:pc.UsbState | Should -BeTrue
        }

        It "touches nothing when nothing was saved" {
            $script:pc.Drivers.VBoxUSBMon.Start = 4

            (Set-OpenPathVmUsbState -Blocked $false).Success | Should -BeTrue

            $script:pc.Actions.Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 4
        }

        It "does not disable a driver whose original could not be saved" {
            Mock Write-OpenPathAtomicTextFile { throw 'disk full' } -ModuleName Network

            (Set-OpenPathVmUsbState -Blocked $true).Success | Should -BeFalse

            $script:pc.Actions.Count | Should -Be 0
        }

        It "reports the start type and run state of both drivers" {
            $script:pc.Drivers.Remove('VBoxUSB')

            $states = @(Get-OpenPathVmUsbDriverState)

            $states.Count | Should -Be 2
            $states[0].Name | Should -Be 'VBoxUSBMon'
            $states[0].Exists | Should -BeTrue
            $states[0].Start | Should -Be 'system'
            $states[0].State | Should -Be 'Running'
            $states[1].Name | Should -Be 'VBoxUSB'
            $states[1].Exists | Should -BeFalse
        }
    }

    Context "Taking back a captured adapter" {
        It "does not look for devices when no virtual machine process is running" {
            @(Get-OpenPathVmCapturedUsbDevice).Count | Should -Be 0

            Should -Invoke Get-PnpDevice -ModuleName Network -Times 0 -Exactly
        }

        It "counts only captured devices that work" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            $script:pc.HostDevices = @([pscustomobject]@{ InstanceId = 'USB\VID_046D&PID_C077\1'; Status = 'OK' })
            $script:pc.CafeErrors = @([pscustomobject]@{ InstanceId = 'USB\VID_80EE&PID_CAFE\9'; Status = 'Error' })

            $devices = @(Get-OpenPathVmCapturedUsbDevice)

            $devices.Count | Should -Be 1
            $devices[0].InstanceId | Should -Be 'USB\VID_80EE&PID_CAFE\0'
        }

        It "runs nothing when nothing is captured" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA

            Remove-OpenPathVmUsbCapture | Should -Be 0

            $script:pc.Commands.Count | Should -Be 0
        }

        It "detaches from two machines in two sessions, running only VBoxManage.exe" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Add-FakeVm -SessionId 3 -VmId $script:guidB -UsbIds @($script:usbB) -Process 'VBoxHeadless'
            $script:order = 0
            Mock Get-Random { $script:order++; $script:order } -ModuleName Network

            Remove-OpenPathVmUsbCapture | Should -Be 0

            @($script:pc.Commands | ForEach-Object { Split-Path $_.FilePath -Leaf } | Select-Object -Unique) | Should -Be @('VBoxManage.exe')
            @($script:pc.Commands | Where-Object { $_.TimeoutSeconds -gt 8 -or $_.TimeoutSeconds -lt 1 }).Count | Should -Be 0
            $detach = @($script:pc.Commands | Where-Object { $_.Arguments[0] -eq 'controlvm' })
            $detach.Count | Should -Be 2
            $detach[0].SessionId | Should -Be 2
            $detach[0].Arguments | Should -Be @('controlvm', $script:guidA, 'usbdetach', $script:usbA)
            $detach[1].SessionId | Should -Be 3
            $detach[1].Arguments | Should -Be @('controlvm', $script:guidB, 'usbdetach', $script:usbB)
            $list = @($script:pc.Commands | Where-Object { $_.Arguments[0] -eq 'list' })
            $list[0].Arguments | Should -Be @('list', 'runningvms')
            $info = @($script:pc.Commands | Where-Object { $_.Arguments[0] -eq 'showvminfo' })
            $info[0].Arguments | Should -Be @('showvminfo', $script:guidA, '--machinereadable')
        }

        It "reports what stays captured when nobody is logged in" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Mock Invoke-OpenPathSessionProcess { [pscustomobject]@{ Started = $false; TimedOut = $false; ExitCode = -1; Output = '' } } -ModuleName Network

            Remove-OpenPathVmUsbCapture | Should -Be 1
        }

        It "survives a machine that closes halfway" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Add-FakeVm -SessionId 2 -VmId $script:guidB -UsbIds @($script:usbB)
            Mock Invoke-OpenPathSessionProcess {
                $script:pc.Commands.Add([pscustomobject]@{ Arguments = @($Arguments) })
                if (@($Arguments)[0] -eq 'showvminfo' -and @($Arguments)[1] -eq $script:guidA) {
                    $script:pc.Vms[2].RemoveAt(0)
                    return [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 1; Output = 'VBoxManage: error' }
                }
                Invoke-FakeVBoxManage -SessionId $SessionId -Arguments @($Arguments)
            } -ModuleName Network

            Remove-OpenPathVmUsbCapture | Should -Be 0

            @($script:pc.Commands | Where-Object { $_.Arguments[0] -eq 'controlvm' }).Count | Should -Be 1
        }

        It "returns what stays captured when VBoxManage fails or throws" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Mock Invoke-OpenPathSessionProcess { [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 1; Output = 'error' } } -ModuleName Network
            Remove-OpenPathVmUsbCapture | Should -Be 1

            Mock Invoke-OpenPathSessionProcess { throw 'boom' } -ModuleName Network
            { Remove-OpenPathVmUsbCapture } | Should -Not -Throw
            Remove-OpenPathVmUsbCapture | Should -Be 1
        }

        It "stops at the total time limit when VBoxManage hangs" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Add-FakeVm -SessionId 3 -VmId $script:guidB -UsbIds @($script:usbB)
            Add-FakeVm -SessionId 4 -VmId $script:guidB -UsbIds @($script:usbB)
            Mock Invoke-OpenPathSessionProcess {
                $script:pc.Commands.Add([pscustomobject]@{ TimeoutSeconds = $TimeoutSeconds })
                Start-Sleep -Milliseconds 1100
                [pscustomobject]@{ Started = $true; TimedOut = $true; ExitCode = -1; Output = '' }
            } -ModuleName Network

            Remove-OpenPathVmUsbCapture -TotalTimeoutSeconds 2 | Should -Be 3

            $script:pc.Commands.Count | Should -Be 2
            @($script:pc.Commands | Where-Object { $_.TimeoutSeconds -gt 2 -or $_.TimeoutSeconds -lt 1 }).Count | Should -Be 0
        }

        It "reaches the machine with the adapter although a decoy uses up its own time" {
            $decoy = @(1..60 | ForEach-Object { 'eeeeeeee-1111-2222-3333-{0:d12}' -f $_ })
            Add-FakeVm -SessionId 2 -VmId $script:guidA
            Add-FakeVm -SessionId 3 -VmId $script:guidB -UsbIds @($script:usbB)
            Mock Get-Random { $script:order++; $script:order } -ModuleName Network
            $script:order = 0
            Mock Invoke-OpenPathSessionProcess {
                $script:pc.Commands.Add([pscustomobject]@{ Arguments = @($Arguments) })
                if (@($Arguments)[1] -eq $script:guidA) {
                    Start-Sleep -Milliseconds 100
                    $text = @($decoy | ForEach-Object { "USBAttachActive1=`"$_`"" }) -join "`r`n"
                    return [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 0; Output = $text }
                }
                Invoke-FakeVBoxManage -SessionId $SessionId -Arguments @($Arguments)
            } -ModuleName Network

            Remove-OpenPathVmUsbCapture -TotalTimeoutSeconds 5 -VmTimeoutSeconds 1 | Should -Be 0

            # The decoy went first and was left halfway.
            $forDecoy = @($script:pc.Commands | Where-Object { $_.Arguments[1] -eq $script:guidA }).Count
            $forDecoy | Should -BeGreaterThan 1
            $forDecoy | Should -BeLessThan 60
        }

        It "does not always start with the same machine" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Add-FakeVm -SessionId 3 -VmId $script:guidB -UsbIds @($script:usbB)
            $script:order = 0
            Mock Get-Random { $script:order--; $script:order } -ModuleName Network

            Remove-OpenPathVmUsbCapture | Should -Be 0

            @($script:pc.Commands | Where-Object { $_.Arguments[0] -eq 'showvminfo' } | ForEach-Object { $_.Arguments[1] }) |
                Should -Be @($script:guidB, $script:guidA)
        }

        It "ignores adapters that are only written in a machine description" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Mock Invoke-OpenPathSessionProcess {
                $script:pc.Commands.Add([pscustomobject]@{ Arguments = @($Arguments) })
                $run = Invoke-FakeVBoxManage -SessionId $SessionId -Arguments @($Arguments)
                # Copied from VirtualBox 7.2.10: it keeps the lines and escapes the quotes.
                if (@($Arguments)[0] -eq 'showvminfo') {
                    $run.Output += "`r`ndescription=`"x`nUSBAttachActive1=\`"$($script:usbB)\`"`nUSBAttachActive2=$($script:usbB)`ny`""
                }
                $run
            } -ModuleName Network

            Remove-OpenPathVmUsbCapture | Should -Be 0

            @($script:pc.Commands | Where-Object { $_.Arguments[0] -eq 'controlvm' } | ForEach-Object { $_.Arguments[3] }) | Should -Be @($script:usbA)
        }

        It "never passes a machine name to a command line" {
            $hostile = 'x" & calc.exe "{eeeeeeee-1111-2222-3333-444444444444}'
            Add-FakeVm -SessionId 2 -VmId $script:guidA -Name $hostile -UsbIds @($script:usbA)

            Remove-OpenPathVmUsbCapture | Should -Be 0

            foreach ($command in $script:pc.Commands) {
                foreach ($argument in $command.Arguments) {
                    $argument | Should -Match '^(list|runningvms|showvminfo|--machinereadable|controlvm|usbdetach|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$'
                }
            }
        }

        It "ignores output that is not a GUID" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Mock Invoke-OpenPathSessionProcess {
                $script:pc.Commands.Add([pscustomobject]@{ Arguments = @($Arguments) })
                $text = switch (@($Arguments)[0]) {
                    'list' { "`"a`" {not-a-guid}`r`n`"b`" {$($script:guidA)} trailing`r`n`"c`" {$($script:guidA)}" }
                    'showvminfo' { "USBAttachActive1=`"; del *`"`r`nUSBAttachActive2=`"$($script:usbA) extra`"`r`nSomething=`"$($script:usbB)`"" }
                    default { '' }
                }
                [pscustomobject]@{ Started = $true; TimedOut = $false; ExitCode = 0; Output = $text }
            } -ModuleName Network

            Remove-OpenPathVmUsbCapture | Should -Be 1

            @($script:pc.Commands | ForEach-Object { $_.Arguments[0] }) | Should -Be @('list', 'showvminfo')
        }

        It "reports pending while something stays captured, then blocked" {
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)
            Mock Invoke-OpenPathSessionProcess { [pscustomobject]@{ Started = $false; TimedOut = $false; ExitCode = -1; Output = '' } } -ModuleName Network

            (Sync-FakePc).Posture | Should -Be 'pending'

            $script:pc.Vms = @{}
            (Sync-FakePc).Posture | Should -Be 'blocked'
        }

        It "never calls pnputil and never touches host devices" {
            $leaf = Get-Content -LiteralPath (Join-Path (Join-Path $script:libPath 'internal') 'Network.VmInternet.ps1') -Raw

            $leaf | Should -Not -Match 'pnputil'
            $leaf | Should -Not -Match 'Disable-PnpDevice|Enable-PnpDevice'
        }
    }

    Context "A machine that does not give the adapter back" {
        BeforeEach {
            # The student froze VirtualBox: every VBoxManage call times out.
            Mock Invoke-OpenPathSessionProcess {
                if ($script:pc.Frozen) { return [pscustomobject]@{ Started = $true; TimedOut = $true; ExitCode = -1; Output = '' } }
                Invoke-FakeVBoxManage -SessionId $SessionId -Arguments @($Arguments)
            } -ModuleName Network
            $script:pc.Frozen = $true
            Add-FakeVm -SessionId 2 -VmId $script:guidA -UsbIds @($script:usbA)

            function Sync-After {
                param([int]$Seconds, $Config = (New-VmConfig), [int]$StartedBefore = 0)
                $script:pc.Clock = $script:now.AddSeconds($Seconds)
                (Sync-FakePc -Config $Config -Now $script:pc.Clock.AddSeconds(-$StartedBefore)).Posture
            }
            function Test-FakeClosed { $script:pc.Actions -contains 'close machines' }
        }

        It "warns after a minute and closes the machine after two" {
            Sync-After 0 | Should -Be 'pending'
            $script:pc.Notices.Count | Should -Be 0

            Sync-After 60 | Should -Be 'pending'
            $script:pc.Notices.Count | Should -Be 1
            $script:pc.Notices[0].SessionId | Should -Be 2
            $script:pc.Notices[0].Title | Should -BeExactly 'OpenPath'
            # Still on the screen, it would hide the next one.
            $script:pc.Notices[0].TimeoutSeconds | Should -BeLessThan 50
            Test-FakeClosed | Should -BeFalse

            Sync-After 120 | Should -Be 'blocked'
            Test-FakeClosed | Should -BeTrue
            $script:pc.Notices.Count | Should -Be 2
            $script:pc.Notices[1].Message | Should -Not -Be $script:pc.Notices[0].Message
            $script:pc.Notices[1].Title | Should -BeExactly 'OpenPath'
            Test-Path -LiteralPath $script:pc.UsbRefusal | Should -BeFalse
            @($script:pc.Logs | Where-Object { $_ -match '^Virtual machines closed' }).Count | Should -Be 1
        }

        It "uses the saved brand as the title and in the closed notice" {
            $script:pc.StoredConfig = New-VmConfig
            $script:pc.StoredConfig | Add-Member -MemberType NoteProperty -Name 'brandName' -Value 'Example School' -Force
            Sync-After 0 | Should -Be 'pending'
            Sync-After 60 | Should -Be 'pending'
            $script:pc.Notices.Count | Should -Be 1
            $script:pc.Notices[0].Title | Should -BeExactly 'Example School'

            Sync-After 120 | Should -Be 'blocked'
            $script:pc.Notices.Count | Should -Be 2
            $script:pc.Notices[1].Title | Should -BeExactly 'Example School'
            $script:pc.Notices[1].Message | Should -Match 'Example School'
        }

        It "uses OpenPath as the title when the saved config is unreadable" {
            $script:pc.StoredConfig = $null
            Sync-After 0 | Should -Be 'pending'
            Sync-After 60 | Should -Be 'pending'

            $script:pc.Notices.Count | Should -Be 1
            $script:pc.Notices[0].Title | Should -BeExactly 'OpenPath'
            $script:pc.Notices[0].Message | Should -Match ('m' + [char]0xE1 + 'quinas virtuales|virtual machines')
        }

        It "does not count runs that follow each other within seconds" {
            foreach ($second in 0, 5, 20, 40) { Sync-After $second | Should -Be 'pending' }
            $script:pc.Notices.Count | Should -Be 0

            foreach ($second in 60, 62, 90, 105) { Sync-After $second | Should -Be 'pending' }
            $script:pc.Notices.Count | Should -Be 1
            Test-FakeClosed | Should -BeFalse
        }

        It "closes nothing when the adapter comes back after the warning" {
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null
            $script:pc.Frozen = $false

            Sync-After 120 | Should -Be 'blocked'

            Test-FakeClosed | Should -BeFalse
            $script:pc.Notices.Count | Should -Be 1
            Test-Path -LiteralPath $script:pc.UsbRefusal | Should -BeFalse
        }

        It "starts again after the teacher allowed it in between" {
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null
            Sync-After 90 -Config (New-VmConfig -Blocked $false) | Should -Be 'allowed'
            Test-Path -LiteralPath $script:pc.UsbRefusal | Should -BeFalse

            Sync-After 150 | Should -Be 'pending'
            Test-FakeClosed | Should -BeFalse
            $script:pc.Notices.Count | Should -Be 1
        }

        It "is not put off by a run that started earlier and finishes later" {
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null
            Sync-After 65 -StartedBefore 40 | Out-Null
            $script:pc.Notices.Count | Should -Be 1

            Sync-After 120 -StartedBefore 30 | Should -Be 'blocked'
            Test-FakeClosed | Should -BeTrue
        }

        It "gives the whole minute from the moment the notice is shown" {
            Sync-After 0 | Out-Null
            Sync-After 100 -StartedBefore 40 | Out-Null
            $script:pc.Notices.Count | Should -Be 1

            Sync-After 125 | Should -Be 'pending'
            Test-FakeClosed | Should -BeFalse
        }

        It "warns again after the computer slept" {
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null

            Sync-After 28800 | Should -Be 'pending'
            Test-FakeClosed | Should -BeFalse
            $script:pc.Notices.Count | Should -Be 2

            Sync-After 28860 | Should -Be 'blocked'
            Test-FakeClosed | Should -BeTrue
        }

        It "does not close when the teacher has just allowed it" {
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null
            # Stored by an update that ran while this one was taking the adapter back.
            $script:pc.StoredConfig = New-VmConfig -Blocked $false

            Sync-After 120 | Should -Be 'pending'
            Test-FakeClosed | Should -BeFalse

            $script:pc.StoredConfig = New-VmConfig
            Sync-After 180 | Should -Be 'blocked'
            Test-FakeClosed | Should -BeTrue
        }

        It "closes the machine although the notice could not be shown" {
            $script:pc.NoticeFails = $true
            foreach ($second in 0, 60, 120) { Sync-After $second | Out-Null }

            Test-FakeClosed | Should -BeTrue
        }

        It "warns every session with a machine once, but not the services session" {
            Add-FakeVm -SessionId 0 -VmId $script:guidB -Process 'VBoxHeadless'
            Add-FakeVm -SessionId 3 -VmId $script:guidB
            Add-FakeVm -SessionId 3 -VmId $script:guidB
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null

            @($script:pc.Notices | ForEach-Object { $_.SessionId }) | Should -Be @(2, 3)
        }

        It "starts counting again when the saved time is <Case>" -TestCases @(
            @{ Case = 'damaged'; Text = '{ not json' }
            @{ Case = 'empty'; Text = '{}' }
            @{ Case = 'in the future'; Text = '{"since":"2027-01-01T00:00:00Z","warnedAt":"2027-01-01T00:00:00Z"}' }
        ) {
            param($Case, $Text)
            Set-Content -LiteralPath $script:pc.UsbRefusal -Value $Text

            Sync-After 0 | Should -Be 'pending'
            Test-FakeClosed | Should -BeFalse
            $script:pc.Notices.Count | Should -Be 0
            Sync-After 60 | Out-Null
            $script:pc.Notices.Count | Should -Be 1
        }

        It "stays pending when the machine survives" {
            Mock Stop-OpenPathVmProcess { throw 'access denied' } -ModuleName Network
            Sync-After 0 | Out-Null
            Sync-After 60 | Out-Null

            Sync-After 120 | Should -Be 'pending'
            Sync-After 180 | Should -Be 'pending'

            Should -Invoke Stop-OpenPathVmProcess -ModuleName Network -Times 2 -Exactly
            $script:pc.Notices.Count | Should -Be 1
        }

        It "waits until the machine processes are gone" -Skip:($env:OS -eq 'Windows_NT') {
            $program = Join-Path $TestDrive 'FakeVm'
            Copy-Item -LiteralPath (Get-Command sleep -CommandType Application | Select-Object -First 1).Source -Destination $program
            1..3 | ForEach-Object { Start-Process -FilePath $program -ArgumentList 60 }
            $leaf = Join-Path (Join-Path $script:libPath 'internal') 'Network.VmInternet.ps1'

            & { . $leaf; Stop-OpenPathVmProcess -Name @('FakeVm', 'NotRunning') -Confirm:$false }

            @(Get-Process -Name FakeVm -ErrorAction SilentlyContinue).Count | Should -Be 0
        }

        It "is forgotten when OpenPath is removed" {
            Sync-After 0 | Out-Null
            Test-Path -LiteralPath $script:pc.UsbRefusal | Should -BeTrue

            Restore-OpenPathVmInternet -Confirm:$false

            Test-Path -LiteralPath $script:pc.UsbRefusal | Should -BeFalse
        }

        It "writes the notices in Spanish or English" {
            InModuleScope Network {
                foreach ($kind in 'Warning', 'Closed') {
                    $spanish = Get-OpenPathVmClosingNotice -Kind $kind -Language 'es'
                    $spanish | Should -Match ('m' + [char]0xE1 + 'quinas virtuales')
                    $spanish.Contains('\u') | Should -BeFalse
                    Get-OpenPathVmClosingNotice -Kind $kind -Language 'en' | Should -Match 'virtual machines'
                    Get-OpenPathVmClosingNotice -Kind $kind -Language 'fr' | Should -Match 'virtual machines'
                }
            }
        }

        It "starts the closed notice with the brand name" {
            InModuleScope Network {
                $brand = 'Centro ' + [char]0x00F1 + 'and' + [char]0x00FA
                $spanish = Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'es' -BrandName $brand
                $spanish | Should -Match ('^' + [regex]::Escape($brand) + ' ha cerrado')
                $english = Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'en' -BrandName $brand
                $english | Should -Match ('^' + [regex]::Escape($brand) + ' closed')
                $cleaned = Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'en' -BrandName '  Example   School  '
                $cleaned | Should -Match '^Example School closed'
                $literal = Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'en' -BrandName 'Tool\u0041'
                $literal | Should -Match '^Tool\\u0041 closed'
                $warning = Get-OpenPathVmClosingNotice -Kind 'Warning' -Language 'en' -BrandName $brand
                $warning | Should -Not -Match ([regex]::Escape($brand))
            }
        }

        It "falls back to OpenPath in the closed notice when the brand is empty" {
            InModuleScope Network {
                foreach ($case in @($null, '', '   ', [string][char]0 + [char]10)) {
                    $notice = if ($null -eq $case) {
                        Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'en'
                    }
                    else {
                        Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'en' -BrandName ([string]$case)
                    }
                    $notice | Should -Match '^OpenPath closed'
                }
                $spanish = Get-OpenPathVmClosingNotice -Kind 'Closed' -Language 'es' -BrandName '   '
                $spanish | Should -Match '^OpenPath ha cerrado'
            }
        }
    }

    Context "One run at a time" {
        BeforeAll {
            # Holds the lock in another process, as the update cycle does against the watchdog.
            function Start-LockHolder {
                param([int]$Seconds)
                $lockPath = & (Get-Module Network) { Get-OpenPathEndpointLockFilePath -Lock VmInternet }
                $flag = Join-Path $TestDrive ('held-' + [guid]::NewGuid().ToString('N'))
                $code = "`$null = [IO.Directory]::CreateDirectory((Split-Path -Parent '$lockPath')); `$s = [IO.File]::Open('$lockPath', [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None); Set-Content -LiteralPath '$flag' -Value 1; Start-Sleep $Seconds; try { `$s.SetLength(0); `$s.Flush() } catch { }; `$s.Dispose()"
                $process = Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-NonInteractive', '-EncodedCommand', ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($code))) -PassThru
                $deadline = (Get-Date).AddSeconds(30)
                while (-not (Test-Path -LiteralPath $flag) -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
                return $process
            }
        }

        It "gives back the result of the action, also from inside another run" {
            Invoke-OpenPathVmInternetExclusive -Action { Invoke-OpenPathVmInternetExclusive -Action { 'inner' } } | Should -Be 'inner'
        }

        It "waits only once when the watchdog and the setting both ask for a turn" {
            $holder = Start-LockHolder -Seconds 60
            try {
                $watch = [Diagnostics.Stopwatch]::StartNew()
                Invoke-OpenPathVmInternetExclusive -TimeoutMilliseconds 300 -Action {
                    Invoke-OpenPathVmInternetExclusive -TimeoutMilliseconds 5000 -Action { 'inner' }
                } | Should -Be 'inner'
                $watch.Elapsed.TotalSeconds | Should -BeLessThan 4

                # The next run asks for its own turn again.
                Invoke-OpenPathVmInternetExclusive -TimeoutMilliseconds 300 -Action { 'next' } | Should -Be 'next'
                Should -Invoke Write-OpenPathLog -ModuleName Network -Times 2 -Exactly -ParameterFilter { $Level -eq 'WARN' }
            }
            finally {
                $holder.Kill()
                $holder.WaitForExit()
            }
        }

        It "waits for its turn" {
            $holder = Start-LockHolder -Seconds 2
            $watch = [Diagnostics.Stopwatch]::StartNew()

            Invoke-OpenPathVmInternetExclusive -Action { $watch.Elapsed.TotalSeconds } | Should -BeGreaterThan 0.5

            $watch.Elapsed.TotalSeconds | Should -BeLessThan 15
            $holder.WaitForExit()
            Should -Invoke Write-OpenPathLog -ModuleName Network -Times 0 -Exactly
        }

        It "cuts anyway while a student program holds the lock" {
            $holder = Start-LockHolder -Seconds 60
            try {
                Invoke-OpenPathVmInternetExclusive -TimeoutMilliseconds 300 -Action { 'cut' } | Should -Be 'cut'
                Should -Invoke Write-OpenPathLog -ModuleName Network -Times 1 -Exactly -ParameterFilter { $Level -eq 'WARN' }
            }
            finally {
                $holder.Kill()
                $holder.WaitForExit()
            }
        }

        It "releases the lock when the action throws" {
            { Invoke-OpenPathVmInternetExclusive -Action { throw 'boom' } } | Should -Throw '*boom*'

            $lockPath = & (Get-Module Network) { Get-OpenPathEndpointLockFilePath -Lock VmInternet }
            $code = "try { `$s = [IO.File]::Open('$lockPath', [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None); `$s.Dispose(); 'free' } catch { 'held' }"
            & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -Command $code | Should -Be 'free'
        }

        It "is used to apply and to restore" {
            Mock Invoke-OpenPathVmInternetExclusive { } -ModuleName Network

            Sync-FakePc | Out-Null
            Restore-OpenPathVmInternet -Confirm:$false

            Should -Invoke Invoke-OpenPathVmInternetExclusive -ModuleName Network -Times 2 -Exactly
            $script:pc.Actions.Count | Should -Be 0
        }
    }

    Context "Restore-OpenPathVmInternet" {
        It "removes the rules, restores the drivers and forgets the posture" {
            Sync-FakePc | Out-Null

            Restore-OpenPathVmInternet -Confirm:$false

            $script:pc.Rules.Count | Should -Be 0
            $script:pc.Drivers.VBoxUSBMon.Start | Should -Be 1
            $script:pc.Drivers.VBoxUSB.Start | Should -Be 3
            Test-Path -LiteralPath $script:pc.UsbState | Should -BeFalse
            Test-Path -LiteralPath $script:pc.PostureState | Should -BeFalse
        }

        It "does not throw when the firewall and the services are unavailable" {
            Mock Get-NetFirewallRule { throw 'no firewall' } -ModuleName Network
            Mock Get-OpenPathVmUsbDriverStartValue { throw 'no registry' } -ModuleName Network
            Set-Content -LiteralPath $script:pc.UsbState -Value '{"version":1,"drivers":{"VBoxUSBMon":"system"}}'

            { Restore-OpenPathVmInternet -Confirm:$false } | Should -Not -Throw
        }

        It "runs from the leaf alone, without the agent modules" {
            $leaf = Join-Path (Join-Path $script:libPath 'internal') 'Network.VmInternet.ps1'
            $script = Join-Path $TestDrive 'standalone.ps1'
            Set-Content -LiteralPath $script -Value @"
`$ErrorActionPreference = 'Stop'
. '$leaf'
Restore-OpenPathVmInternet -OpenPathRoot '$TestDrive' -Confirm:`$false
'done'
"@
            $pwsh = (Get-Process -Id $PID).Path

            $output = & $pwsh -NoProfile -NonInteractive -File $script 2>&1

            @($output)[-1] | Should -Be 'done'
        }

        It "is run by the uninstaller next to the bridge filters and by the installer cleanup and rollback" {
            $windowsRoot = Join-Path $PSScriptRoot '..'
            $uninstaller = Get-Content -LiteralPath (Join-Path $windowsRoot 'Uninstall-OpenPath.ps1') -Raw
            $uninstaller | Should -Match 'Restore-OpenPathVmInternet'
            $uninstaller.IndexOf('Restore-OpenPathVmInternet') | Should -BeGreaterThan $uninstaller.IndexOf('Restore-OpenPathOriginalBridgeFilters')

            $cleanup = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path $windowsRoot 'lib') 'install') 'Installer.Cleanup.ps1') -Raw
            $reinstall = $cleanup.IndexOf('function Invoke-OpenPathInstallerExistingInstallCleanup')
            $rollback = $cleanup.IndexOf('function Invoke-OpenPathInstallRollback')
            $cleanup.Substring($reinstall, $rollback - $reinstall) | Should -Match 'Restore-OpenPathVmInternet'
            $cleanup.Substring($rollback) | Should -Match 'Restore-OpenPathVmInternet'
        }
    }

    Context "Invoke-OpenPathSessionProcess" {
        It "compiles as C# 5" {
            . (Join-Path (Join-Path $script:libPath 'internal') 'SessionProcess.ps1')
            $source = Get-OpenPathSessionProcessSource

            $compileParameters = @{
                TypeDefinition = ($source -replace 'namespace OpenPath\b', 'namespace OpenPathCompileCheck')
                Language       = 'CSharp'
                ErrorAction    = 'Stop'
            }
            if ((Get-Command Add-Type).Parameters.ContainsKey('CompilerOptions')) {
                $compileParameters.CompilerOptions = '-langversion:5'
            }
            { Add-Type @compileParameters } |
                Should -Not -Throw
        }

        It "does not compile anything at import time" {
            $pwsh = (Get-Process -Id $PID).Path
            $module = Join-Path $script:libPath 'Network.psm1'

            $output = & $pwsh -NoProfile -NonInteractive -Command "Import-Module '$module'; [bool]('OpenPath.SessionProcess' -as [type])"

            @($output)[-1] | Should -Be 'False'
        }

        It "reports not started instead of throwing where the session cannot be opened" -Skip:($env:OS -eq 'Windows_NT') {
            Mock Write-OpenPathLog { } -ModuleName Network
            $leaf = Join-Path (Join-Path $script:libPath 'internal') 'SessionProcess.ps1'
            . $leaf

            $result = Invoke-OpenPathSessionProcess -SessionId 1 -FilePath '/bin/true' -Arguments @('list') -TimeoutSeconds 2

            $result.Started | Should -BeFalse
            $result.TimedOut | Should -BeFalse
            $result.Output | Should -Be ''
        }

        It "says that a message was not shown instead of throwing" -Skip:($env:OS -eq 'Windows_NT') {
            . (Join-Path (Join-Path $script:libPath 'internal') 'SessionProcess.ps1')

            Send-OpenPathSessionMessage -SessionId 1 -Message 'x' | Should -BeFalse
        }

        It "quotes only the arguments that need it" {
            . (Join-Path (Join-Path $script:libPath 'internal') 'SessionProcess.ps1')

            ConvertTo-OpenPathCommandLine -FilePath 'C:\Program Files\Oracle\VirtualBox\VBoxManage.exe' -Arguments @('list', 'a b', 'say "x"') |
                Should -Be '"C:\Program Files\Oracle\VirtualBox\VBoxManage.exe" list "a b" "say \"x\""'
        }
    }
}

Describe "Virtual machine Internet: firewall rebuild" {
    BeforeAll {
        $libPath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $libPath "Firewall.psm1") -Force -Global -ErrorAction Stop
        $script:vmPrograms = @('C:\VBox\VirtualBoxVM.exe', 'C:\VBox\VBoxHeadless.exe', 'C:\VBox\VBoxNetNAT.exe')
    }

    BeforeEach {
        Initialize-FirewallRuleCaptureMocks
        Mock Get-OpenPathVmNetworkPrograms { $script:vmPrograms } -ModuleName Firewall
        Set-FirewallAcrylicServicePresent -Present $false
    }

    It "creates the VM rules early when the decision is blocked" {
        Mock Get-OpenPathConfig { [pscustomobject]@{ vmInternet = [pscustomobject]@{ blocked = $true; allowedUntil = $null } } } -ModuleName Firewall

        Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

        $rules = @(Get-CapturedFirewallRules)
        $vm = @($rules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Block-VM-*' })
        $vm.Count | Should -Be 3
        @($vm | ForEach-Object { $_.Program }) | Should -Be $script:vmPrograms
        @($vm | Where-Object { $_.Action -ne 'Block' -or $_.Direction -ne 'Outbound' }).Count | Should -Be 0
        @($rules | Select-Object -First 3 | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Block-VM-*' }).Count | Should -Be 3
    }

    It "does not create them when <Case>" -TestCases @(
        @{ Case = 'the permission is valid'; Config = [pscustomobject]@{ vmInternet = [pscustomobject]@{ blocked = $true; allowedUntil = '2999-01-01T00:00:00Z' } } }
        @{ Case = 'the classroom allows them'; Config = [pscustomobject]@{ vmInternet = [pscustomobject]@{ blocked = $false; allowedUntil = $null } } }
        @{ Case = 'there is no setting'; Config = [pscustomobject]@{} }
    ) {
        param($Case, $Config)
        $script:vmConfig = $Config
        Mock Get-OpenPathConfig { $script:vmConfig } -ModuleName Firewall

        Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

        @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -like 'OpenPath-DNS-Block-VM-*' }).Count | Should -Be 0
    }

    It "still applies the DNS firewall when the VM rules fail" {
        Mock Get-OpenPathConfig { [pscustomobject]@{ vmInternet = [pscustomobject]@{ blocked = $true; allowedUntil = $null } } } -ModuleName Firewall
        Mock Get-OpenPathVmNetworkPrograms { throw 'registry unavailable' } -ModuleName Firewall

        Set-OpenPathFirewall -UpstreamDNS '8.8.8.8' | Should -BeTrue

        @(Get-CapturedFirewallRules | Where-Object { $_.DisplayName -eq 'OpenPath-DNS-Block-DoT' }).Count | Should -Be 1
    }

    It "does not count the VM rules as an active DNS firewall" {
        if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
            function global:Get-NetFirewallRule { param($DisplayName) }
        }
        Mock Get-NetFirewallRule {
            foreach ($name in 'VirtualBoxVM', 'VBoxHeadless', 'VBoxNetNAT') {
                [pscustomobject]@{ DisplayName = "OpenPath-DNS-Block-VM-$name"; Action = 'Block'; Enabled = $true }
            }
        } -ModuleName Firewall

        Test-FirewallActive | Should -BeFalse
    }
}

Describe "Virtual machine Internet: client config, posture and cycles" {
    BeforeAll {
        $libPath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $libPath "Update.Runtime.psm1") -Force
        Import-Module (Join-Path $libPath "Common.psm1") -Force -Global

        function Invoke-VmConfigSync {
            param($Config, $Response)
            InModuleScope Update.Runtime -Parameters @{ Config = $Config; Response = $Response } {
                param($Config, $Response)
                $script:vmReply = $Response
                $script:vmWrites = 0
                function Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') }
                function Set-OpenPathConfig { param($Config) }
                Mock Set-OpenPathConfig { $script:vmWrites++ }
                Mock Invoke-RestMethod { if ($script:vmReply -is [string]) { throw $script:vmReply }; $script:vmReply }
                $result = Sync-OpenPathMachineClientConfig -Config $Config
                [pscustomobject]@{ Config = $result.Config; Writes = $script:vmWrites }
            }
        }

        function New-SyncConfig {
            param($VmInternet)
            $config = [pscustomobject]@{
                apiUrl = 'https://api.example.test'
                whitelistUrl = 'https://api.example.test/w/token/whitelist.txt'
                captivePortalDomains = @()
            }
            if ($VmInternet) { $config | Add-Member -MemberType NoteProperty -Name vmInternet -Value $VmInternet }
            return $config
        }

        function New-Reply {
            param($VmInternet, [switch]$Absent)
            $reply = [pscustomobject]@{ success = $true; captivePortalDomains = @() }
            if (-not $Absent) { $reply | Add-Member -MemberType NoteProperty -Name vmInternet -Value $VmInternet }
            return $reply
        }
    }

    Context "Client config sync" {
        It "stores the setting with the ISO text" {
            $result = Invoke-VmConfigSync -Config (New-SyncConfig) -Response (New-Reply -VmInternet ([pscustomobject]@{ blocked = $true; allowedUntil = '2026-12-24T11:00:00.000Z' }))

            $result.Writes | Should -Be 1
            $result.Config.vmInternet.blocked | Should -BeTrue
            $result.Config.vmInternet.allowedUntil | Should -BeExactly '2026-12-24T11:00:00.000Z'
            @($result.Config.vmInternet.PSObject.Properties.Name) | Should -Be @('blocked', 'allowedUntil')
        }

        It "writes a DateTime back as ISO UTC text" {
            $until = [DateTime]::SpecifyKind((Get-Date -Year 2026 -Month 12 -Day 24 -Hour 11 -Minute 0 -Second 0 -Millisecond 0), [DateTimeKind]::Utc)

            $result = Invoke-VmConfigSync -Config (New-SyncConfig) -Response (New-Reply -VmInternet ([pscustomobject]@{ blocked = $true; allowedUntil = $until }))

            $result.Config.vmInternet.allowedUntil | Should -BeOfType [string]
            $result.Config.vmInternet.allowedUntil | Should -BeExactly '2026-12-24T11:00:00.000Z'
        }

        It "does not write when nothing changed, also after PowerShell 7 read the date as DateTime" {
            $stored = '{"blocked":true,"allowedUntil":"2026-12-24T11:00:00.000Z"}' | ConvertFrom-Json

            $result = Invoke-VmConfigSync -Config (New-SyncConfig -VmInternet $stored) -Response (New-Reply -VmInternet ([pscustomobject]@{ blocked = $true; allowedUntil = '2026-12-24T11:00:00.000Z' }))

            $result.Writes | Should -Be 0
        }

        It "removes it when a successful response does not carry it" {
            $result = Invoke-VmConfigSync -Config (New-SyncConfig -VmInternet ([pscustomobject]@{ blocked = $true; allowedUntil = $null })) -Response (New-Reply -Absent)

            $result.Writes | Should -Be 1
            $result.Config.PSObject.Properties['vmInternet'] | Should -BeNullOrEmpty
        }

        It "keeps it on <Case>" -TestCases @(
            @{ Case = 'an API error'; Response = 'the server is unreachable' }
            @{ Case = 'an unsuccessful response'; Response = [pscustomobject]@{ success = $false } }
        ) {
            param($Case, $Response)

            $result = Invoke-VmConfigSync -Config (New-SyncConfig -VmInternet ([pscustomobject]@{ blocked = $true; allowedUntil = $null })) -Response $Response

            $result.Writes | Should -Be 0
            $result.Config.vmInternet.blocked | Should -BeTrue
        }

        It "stores an invalid value as blocked without permission" {
            $result = Invoke-VmConfigSync -Config (New-SyncConfig) -Response (New-Reply -VmInternet ([pscustomobject]@{ blocked = 'no'; allowedUntil = '2999-01-01T00:00:00Z' }))

            $result.Config.vmInternet.blocked | Should -BeTrue
            $result.Config.vmInternet.allowedUntil | Should -BeNullOrEmpty
        }
    }

    Context "Health report posture" {
        It "reports the posture from the state file" {
            $statePath = Join-Path $TestDrive 'vm-internet-state.json'
            Set-Content -LiteralPath $statePath -Value '{"posture":"pending"}'
            Mock Get-OpenPathVmInternetPostureStatePath { $statePath } -ModuleName Common

            $posture = InModuleScope Common { Get-OpenPathConfigPosture -Config ([pscustomobject]@{}) }

            $posture['vmInternet'] | Should -Be 'pending'
        }

        It "omits the key <Case>" -TestCases @(
            @{ Case = 'without a state file'; Content = $null }
            @{ Case = 'with a damaged state file'; Content = '{nope' }
            @{ Case = 'with an unknown value'; Content = '{"posture":"<script>"}' }
        ) {
            param($Case, $Content)
            $statePath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N') + '.json')
            if ($Content) { Set-Content -LiteralPath $statePath -Value $Content }
            Mock Get-OpenPathVmInternetPostureStatePath { $statePath } -ModuleName Common

            $posture = InModuleScope Common { Get-OpenPathConfigPosture -Config ([pscustomobject]@{}) }

            $posture.ContainsKey('vmInternet') | Should -BeFalse
        }
    }

    Context "Update cycle stage" {
        BeforeAll {
            InModuleScope Update.Runtime {
                function script:Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') }
                function script:Sync-OpenPathVmInternetState { param($Config, [bool]$ProtectionActive, $Now) }
                function script:Get-OpenPathCurrentEndpointPolicyState { param($OpenPathRoot) }
            }
        }

        It "cuts with protection <Expected> when <Case>" -TestCases @(
            @{ Case = 'protected'; Disabled = $false; Open = $false; Portal = $false; Expected = $true }
            @{ Case = 'the captive portal mode is active'; Disabled = $false; Open = $false; Portal = $true; Expected = $true }
            @{ Case = 'the classroom is disabled'; Disabled = $true; Open = $false; Portal = $false; Expected = $false }
            @{ Case = 'the DNS failure mode is open'; Disabled = $false; Open = $true; Portal = $false; Expected = $false }
        ) {
            param($Case, $Disabled, $Open, $Portal, $Expected)
            InModuleScope Update.Runtime -Parameters @{ Disabled = $Disabled; Open = $Open; Portal = $Portal; Expected = $Expected } {
                param($Disabled, $Open, $Portal, $Expected)
                $script:vmPolicy = [pscustomobject]@{ IsDisabled = $Disabled; FailureModeOpenActive = $Open; PortalModeActive = $Portal }
                Mock Get-OpenPathCurrentEndpointPolicyState { $script:vmPolicy }
                Mock Sync-OpenPathVmInternetState { }

                Invoke-OpenPathUpdateVmInternetStage -Config ([pscustomobject]@{}) -OpenPathRoot 'C:\OpenPath'

                $script:vmExpected = $Expected
                Should -Invoke Sync-OpenPathVmInternetState -Times 1 -Exactly -ParameterFilter { $ProtectionActive -eq $script:vmExpected }
            }
        }

        It "does not fail the cycle when the reconciler throws" {
            InModuleScope Update.Runtime {
                Mock Get-OpenPathCurrentEndpointPolicyState { [pscustomobject]@{ IsDisabled = $false; FailureModeOpenActive = $false } }
                Mock Sync-OpenPathVmInternetState { throw 'boom' }

                { Invoke-OpenPathUpdateVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath' } | Should -Not -Throw
            }
        }

        It "runs after the apply stage inside the cycle lock" {
            $runtime = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'Update.Runtime.psm1') -Raw
            $start = $runtime.IndexOf('function Invoke-OpenPathUpdateCycle')
            $body = $runtime.Substring($start, $runtime.IndexOf('function Write-OpenPathUpdatePortalActiveState') - $start)

            $stage = $body.IndexOf('Invoke-OpenPathUpdateVmInternetStage')
            $stage | Should -BeGreaterThan $body.IndexOf("& `$writeUpdateStage 'apply'")
            $stage | Should -BeLessThan $body.IndexOf('Exit-OpenPathEndpointLock')
        }
    }
}

Describe "Virtual machine Internet: watchdog stage" {
    BeforeAll {
        $internal = Join-Path (Join-Path (Join-Path $PSScriptRoot "..") "lib") "internal"
        . (Join-Path $internal "Watchdog.Runtime.ps1")
        $script:createdWatchdogStubs = @()
        $stubs = @{
            'Write-OpenPathLog'            = { param($Message, $Level) }
            'Get-OpenPathConfig'           = { }
            'Sync-OpenPathVmInternetState' = { param($Config, [bool]$ProtectionActive, $Now) }
            'Get-OpenPathVmInternetDecision' = { param($Config, [bool]$ProtectionActive, $Now) }
            'Invoke-OpenPathVmInternetExclusive' = { param([int]$TimeoutMilliseconds, [scriptblock]$Action) & $Action }
        }
        foreach ($name in $stubs.Keys) {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "Function:\global:$name" -Value $stubs[$name]
                $script:createdWatchdogStubs += $name
            }
        }
    }

    BeforeEach {
        $script:vmPolicy = [pscustomobject]@{ IsDisabled = $false; FailureModeOpenActive = $false }
        Mock Write-OpenPathLog { }
        Mock Get-OpenPathConfig { [pscustomobject]@{ fresh = $true } }
        Mock Get-OpenPathCurrentEndpointPolicyState { $script:vmPolicy }
        Mock Sync-OpenPathVmInternetState { [pscustomobject]@{ Posture = 'blocked' } }
        Mock Invoke-OpenPathEndpointLockScope {
            [pscustomobject]@{ Ran = $true; Result = (& $Action) }
        }
    }

    AfterAll {
        foreach ($name in @($script:createdWatchdogStubs)) {
            Remove-Item -Path "Function:\$name" -ErrorAction SilentlyContinue
        }
    }

    It "reconciles with the config read under the update cycle lock" {
        Mock Sync-OpenPathVmInternetState { [pscustomobject]@{ Posture = 'blocked' } }

        $result = Invoke-OpenPathWatchdogVmInternetStage -Config ([pscustomobject]@{ stale = $true }) -OpenPathRoot 'C:\OpenPath'

        Should -Invoke Invoke-OpenPathEndpointLockScope -Times 1 -Exactly -ParameterFilter { $Lock -contains 'UpdateCycle' -and $TimeoutMilliseconds -eq 0 }
        Should -Invoke Sync-OpenPathVmInternetState -Times 1 -Exactly -ParameterFilter { $Config.fresh -and $ProtectionActive }
        @($result.ReasonCodes).Count | Should -Be 0
        @($result.Issues).Count | Should -Be 0
    }

    Context "while the update cycle holds its lock" {
        BeforeEach {
            # Without the server a cycle keeps the lock for two minutes of download retries.
            Mock Invoke-OpenPathEndpointLockScope { [pscustomobject]@{ Ran = $false; Outcome = 'lock_busy'; Result = $null } }
            $script:vmDecision = [pscustomobject]@{ Configured = $true; Blocked = $true; Reason = 'permit_expired' }
            Mock Get-OpenPathVmInternetDecision { $script:vmDecision }
        }

        It "still cuts when the permission has expired" {
            Invoke-OpenPathWatchdogVmInternetStage -Config ([pscustomobject]@{ stale = $true }) -OpenPathRoot 'C:\OpenPath' | Out-Null

            Should -Invoke Sync-OpenPathVmInternetState -Times 1 -Exactly -ParameterFilter { $Config.fresh -and $ProtectionActive }
        }

        It "leaves opening to the cycle" {
            $script:vmDecision = [pscustomobject]@{ Configured = $true; Blocked = $false; Reason = 'permit_active' }

            Invoke-OpenPathWatchdogVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath' | Out-Null

            Should -Invoke Sync-OpenPathVmInternetState -Times 0 -Exactly
        }

        It "reads the setting only once nobody else is applying one" {
            Mock Invoke-OpenPathVmInternetExclusive { }

            $result = Invoke-OpenPathWatchdogVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath'

            Should -Invoke Invoke-OpenPathVmInternetExclusive -Times 1 -Exactly
            Should -Invoke Get-OpenPathConfig -Times 0 -Exactly
            Should -Invoke Sync-OpenPathVmInternetState -Times 0 -Exactly
            @($result.ReasonCodes).Count | Should -Be 0
        }

        It "reports a cut that failed" {
            Mock Sync-OpenPathVmInternetState { [pscustomobject]@{ Posture = 'failed' } }

            $result = Invoke-OpenPathWatchdogVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath'

            @($result.ReasonCodes) | Should -Be @('vm_internet_block_failed')
        }
    }

    It "adds only a reason code when the block failed" {
        Mock Sync-OpenPathVmInternetState { [pscustomobject]@{ Posture = 'failed' } }

        $result = Invoke-OpenPathWatchdogVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath'

        @($result.ReasonCodes) | Should -Be @('vm_internet_block_failed')
        @($result.Issues).Count | Should -Be 0
        @($result.RecoveryEligibleIssues).Count | Should -Be 0
    }

    It "allows the machines in an open classroom" {
        $script:vmPolicy = [pscustomobject]@{ IsDisabled = $true; FailureModeOpenActive = $false }
        Mock Sync-OpenPathVmInternetState { [pscustomobject]@{ Posture = 'allowed' } }

        Invoke-OpenPathWatchdogVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath' | Out-Null

        Should -Invoke Sync-OpenPathVmInternetState -Times 1 -Exactly -ParameterFilter { -not $ProtectionActive }
    }

    It "never throws" {
        Mock Sync-OpenPathVmInternetState { throw 'boom' }

        { Invoke-OpenPathWatchdogVmInternetStage -Config $null -OpenPathRoot 'C:\OpenPath' } | Should -Not -Throw
    }

    It "runs right after the bridge filter stage" {
        $runtime = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Watchdog.Runtime.ps1') -Raw
        $body = $runtime.Substring($runtime.IndexOf('function Invoke-OpenPathWatchdogChecks'))

        $bridge = $body.IndexOf('Invoke-OpenPathWatchdogBridgeFilterStage')
        $vm = $body.IndexOf('Invoke-OpenPathWatchdogVmInternetStage')
        $vm | Should -BeGreaterThan $bridge
        $vm | Should -BeLessThan $body.IndexOf('Invoke-OpenPathWatchdogSplitDnsStage')
    }
}
