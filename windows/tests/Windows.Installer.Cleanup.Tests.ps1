Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Installer cleanup helper" {
    It "Defines reinstall cleanup helpers that preserve Acrylic and logs" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        Test-Path $cleanupHelperPath | Should -BeTrue
        $content = Get-Content $cleanupHelperPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            'function Test-OpenPathExistingInstallation',
            'function Copy-OpenPathInstallerSourceForReinstall',
            'function Invoke-OpenPathInstallerExistingInstallCleanup',
            '[switch]$KeepAcrylic',
            '[switch]$KeepLogs',
            'openpath-reinstall-source-',
            'browser-policy-spec.json',
            'Stop-OpenPathInstallerScheduledTasks',
            'Remove-OpenPathInstallerAppLockerRules',
            'Remove-OpenPathInstallerFirewallRules',
            'Restore-OpenPathInstallerDnsSettings',
            'Remove-OpenPathInstallerBrowserArtifacts',
            'Remove-OpenPathInstallerDnsFailureArtifacts',
            'Remove-OpenPathInstallerInstallRoot -KeepLogs:$KeepLogs'
        )
    }

    It "Removes the hosts valve and DNS failure artifacts before wiping the install root" {
        . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
        $root = Join-Path $TestDrive 'dns-failure-artifacts'
        $cacheDir = Join-Path $root 'data\cache\acrylic'
        New-Item -ItemType Directory -Path $cacheDir -Force | Out-Null
        foreach ($relativePath in @('data\dns-failure-mode.json', 'data\control-plane-dns-cache.json', 'data\acrylic-repair-state.json', 'data\cache\acrylic\Acrylic-Portable.zip')) {
            Set-Content -LiteralPath (Join-Path $root $relativePath) -Value 'payload' -Encoding ASCII
        }

        $hostsPath = Join-Path $TestDrive 'hosts-cleanup'
        $originalText = "# user entry`r`n10.1.2.3 custom.example`r`n"
        $blockText = "# BEGIN OpenPath control-plane valve`r`n203.0.113.10 api.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n"
        [System.IO.File]::WriteAllText($hostsPath, ($blockText + $originalText), [System.Text.Encoding]::GetEncoding(28591))

        Remove-OpenPathInstallerDnsFailureArtifacts -OpenPathRoot $root -HostsPath $hostsPath

        (Get-Content -LiteralPath $hostsPath -Raw) | Should -Be $originalText
        Test-Path (Join-Path $root 'data\dns-failure-mode.json') | Should -BeFalse
        Test-Path (Join-Path $root 'data\control-plane-dns-cache.json') | Should -BeFalse
        Test-Path (Join-Path $root 'data\acrylic-repair-state.json') | Should -BeFalse
        Test-Path $cacheDir | Should -BeFalse
    }

    It "Does not uninstall Acrylic as part of reinstall cleanup" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        $content = Get-Content $cleanupHelperPath -Raw

        $content | Should -Not -Match '/UNINSTALL'
        $content | Should -Not -Match 'Remove-Item.*Acrylic DNS Proxy'
        $content | Should -Match 'Acrylic removal is intentionally not performed by reinstall cleanup'
    }

    It "Matches AppLocker rules by Name attribute instead of XML element name" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $leafPath = Join-Path $PSScriptRoot "..\lib\internal\Cleanup.AppControl.ps1"
        $cleanupContent = Get-Content $cleanupHelperPath -Raw
        $uninstallContent = Get-Content $uninstallPath -Raw
        $leafContent = Get-Content $leafPath -Raw

        Assert-ContentContainsAll -Content $leafContent -Needles @(
            '$rule.GetAttribute(''Name'') -like ''OpenPath non-admin app control*'''
        )
        Assert-ContentContainsAll -Content $cleanupContent -Needles @(
            'internal\Cleanup.AppControl.ps1'
        )
        Assert-ContentContainsAll -Content $uninstallContent -Needles @(
            'lib\internal\Cleanup.AppControl.ps1'
        )

        $leafContent | Should -Not -Match '\$rule\.Name\s+-like\s+''OpenPath non-admin app control'
        $leafContent | Should -Not -Match '\$_\.Name\s+-like\s+''OpenPath non-admin app control'
        $cleanupContent | Should -Not -Match 'GetAttribute\(''Name''\)'
        $uninstallContent | Should -Not -Match 'GetAttribute\(''Name''\)'
    }

    It "Ignores AppLocker policies without rule collections" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        . $cleanupHelperPath

        function global:Get-AppLockerPolicy {
            return @'
<AppLockerPolicy Version="1"></AppLockerPolicy>
'@
        }

        function global:Set-AppLockerPolicy {
            throw 'Set-AppLockerPolicy should not be called when no OpenPath rules are present'
        }

        try {
            { Remove-OpenPathInstallerAppLockerRules } | Should -Not -Throw
        }
        finally {
            Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
            Remove-Item Function:\Set-AppLockerPolicy -ErrorAction SilentlyContinue
        }
    }

    It "Removes the OpenPath-Restricted group during cleanup" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $leafPath = Join-Path $PSScriptRoot "..\lib\internal\Cleanup.AppControl.ps1"
        $cleanupHelper = Get-Content $cleanupHelperPath -Raw
        $uninstallContent = Get-Content $uninstallPath -Raw
        $leafContent = Get-Content $leafPath -Raw

        Assert-ContentContainsAll -Content $cleanupHelper -Needles @(
            'function Remove-OpenPathInstallerRestrictedGroup',
            'internal\Cleanup.AppControl.ps1'
        )
        Assert-ContentContainsAll -Content $uninstallContent -Needles @(
            'lib\internal\Cleanup.AppControl.ps1'
        )
        Assert-ContentContainsAll -Content $leafContent -Needles @(
            'function Remove-OpenPathRestrictedLocalGroup',
            "[string]`$GroupName = 'OpenPath-Restricted'",
            'Remove-LocalGroup -Name $GroupName -ErrorAction Stop'
        )
        $appLockerIndex = $cleanupHelper.IndexOf('Remove-OpenPathInstallerAppLockerRules')
        $restrictedGroupIndex = $cleanupHelper.IndexOf('Remove-OpenPathInstallerRestrictedGroup')
        $appLockerIndex | Should -BeGreaterThan -1
        $restrictedGroupIndex | Should -BeGreaterThan -1
        $appLockerIndex | Should -BeLessThan $restrictedGroupIndex
    }

    It "Removes the restricted group when cleanup runs and is silent when absent" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        . $cleanupHelperPath

        $global:opCleanupRemoveCalls = 0
        function global:Get-LocalGroup { [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
        function global:Remove-LocalGroup { param($Name) $global:opCleanupRemoveCalls++ }
        try {
            Remove-OpenPathInstallerRestrictedGroup
            $global:opCleanupRemoveCalls | Should -Be 1
        }
        finally {
            Remove-Item Function:\Get-LocalGroup -ErrorAction SilentlyContinue
            Remove-Item Function:\Remove-LocalGroup -ErrorAction SilentlyContinue
            Remove-Item Variable:\opCleanupRemoveCalls -ErrorAction SilentlyContinue
        }
    }

    It "Uninstall verifies that no OpenPath MDM policy remains and reports it as critical" {
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $content = Get-Content $uninstallPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            'Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot',
            'OpenPath AppControl MDM policy remains in the MDM bridge after uninstall.',
            'Get-OpenPathManagedMdmAppLockerInstanceCount -WhenCmdletUnavailable ReturnMinusOne'
        )
    }

    It "Uninstall removes the restricted group via AppControl when available" {
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $content = Get-Content $uninstallPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            "Get-Command -Name Remove-OpenPathRestrictedGroup -ErrorAction SilentlyContinue",
            'Remove-OpenPathRestrictedGroup | Out-Null'
        )
    }

    It "Imports AppControl after the modules that re-import it" {
        # Browser.psm1 (through Browser.ReadinessFacts/EnforcementStatus) re-imports
        # AppControl.psm1 with -Force into its own scope, which drops the global
        # copy: on Windows PowerShell 5.1 Remove-OpenPathNonAdminAppControl and
        # Remove-OpenPathRestrictedGroup were then undefined and both removals
        # were silently skipped.
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $content = Get-Content $uninstallPath -Raw

        # The modules are imported by one loop (script directory first, then the
        # install root); AppControl must be the last entry of its list.
        $moduleLoop = [regex]::Match($content, 'foreach \(\$uninstallModuleName in @\(([^)]*)\)\)')
        $moduleLoop.Success | Should -BeTrue
        $moduleNames = @($moduleLoop.Groups[1].Value -split ',' | ForEach-Object { $_.Trim().Trim("'") })
        $moduleNames | Should -Contain 'Browser'
        $moduleNames | Should -Contain 'Services'
        $moduleNames[-1] | Should -Be 'AppControl'
        $content | Should -Match 'Resolve-OpenPathUninstallModulePath -ModuleFileName "\$uninstallModuleName\.psm1"'
        $firstStep = $content.IndexOf('[1/6] Freezing the OpenPath agent')
        $firstStep | Should -BeGreaterThan $moduleLoop.Index
    }

    It "Stops OpenPath-rooted processes before removing AppControl and the restricted group" {
        # A surviving watchdog recreates the group and repairs the AppLocker rules
        # outside Global\OpenPathUpdateLock, so the process stop must come first.
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $content = Get-Content $uninstallPath -Raw

        # The update cycle lock is taken first, then the tasks are frozen (disabled)
        # so nothing restarts the stopped processes; they are only unregistered once
        # the network check passed.
        $freezeIndex = $content.IndexOf('Suspend-OpenPathUninstallAgentTask -Tasks $agentTasks')
        $stopIndex = $content.IndexOf("`nStop-OpenPathRootedProcess")
        $lockIndex = $content.IndexOf('$uninstallUpdateLock = Enter-OpenPathUninstallUpdateLock')
        $tasksIndex = $content.IndexOf("`nStop-OpenPathScheduledTask")
        $appControlIndex = $content.IndexOf('Remove-OpenPathNonAdminAppControl | Out-Null')
        $groupIndex = $content.IndexOf('Remove-OpenPathRestrictedGroup | Out-Null')
        $leftoverGateIndex = $content.IndexOf('if ($criticalFailures.Count -gt 0 -or $uninstallLeftovers.Count -gt 0)')
        $successIndex = $content.IndexOf('UNINSTALL COMPLETED')

        $freezeIndex | Should -BeGreaterThan -1
        $lockIndex | Should -BeGreaterThan -1
        $lockIndex | Should -BeLessThan $freezeIndex
        $freezeIndex | Should -BeLessThan $stopIndex
        $tasksIndex | Should -BeGreaterThan $lockIndex
        $appControlIndex | Should -BeGreaterThan $tasksIndex
        $groupIndex | Should -BeGreaterThan $appControlIndex
        $leftoverGateIndex | Should -BeGreaterThan $groupIndex
        $successIndex | Should -BeGreaterThan $leftoverGateIndex

        Assert-ContentContainsAll -Content $content -Needles @(
            'OpenPath-Restricted group still exists after uninstall.',
            'OpenPath AppLocker rules remain in the local policy after uninstall.',
            'lib\internal\Cleanup.ProcessesAndTasks.ps1'
        )
        $processLeafContent = Get-Content (Join-Path $PSScriptRoot "..\lib\internal\Cleanup.ProcessesAndTasks.ps1") -Raw
        Assert-ContentContainsAll -Content $processLeafContent -Needles @(
            'Wait-Process -Id $processIds -Timeout $ExitWaitSeconds'
        )
    }

    Context "Process that exits while it is being inspected" {
        # Windows PowerShell reads Process.Path from the live process on every access, so
        # it turns null when the process ends between two reads. The uninstaller runs with
        # ErrorActionPreference Stop: an error there aborted it with the agent tasks
        # already disabled and OpenPath still installed.
        BeforeAll {
            . (Join-Path $PSScriptRoot "..\lib\internal\Cleanup.ProcessesAndTasks.ps1")
            foreach ($source in @(
                    @{ Path = 'Uninstall-OpenPath.ps1'; Functions = @('Get-OpenPathUninstallAncestorProcessIds', 'Stop-OpenPathRootedProcess') },
                    @{ Path = 'lib/install/Installer.Cleanup.ps1'; Functions = @('Stop-OpenPathInstallerRootedProcess') }
                )) {
                $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot "..\$($source.Path)"), [ref]$null, [ref]$null)
                foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $source.Functions }, $true)) {
                    . ([scriptblock]::Create($fn.Extent.Text))
                }
            }

            function Get-CimInstance { param($ClassName, $ErrorAction) }
            function New-TestProcess {
                param([int]$Id, [AllowNull()][string]$Path, [int]$ReadsBeforeExit = [int]::MaxValue)
                $process = [PSCustomObject]@{ Id = $Id; LivePath = $Path; ReadsLeft = $ReadsBeforeExit }
                $process | Add-Member -MemberType ScriptProperty -Name Path -Value {
                    if ($this.ReadsLeft -le 0) { return $null }
                    $this.ReadsLeft--
                    $this.LivePath
                }
                $process
            }
        }

        BeforeEach {
            $ErrorActionPreference = 'Stop'
            $OpenPathRoot = 'C:\OpenPath'
            $script:stoppedIds = [System.Collections.Generic.List[int]]::new()
            $script:liveProcesses = @(
                (New-TestProcess -Id 900001 -Path 'C:\OpenPath\bin\exiting.exe' -ReadsBeforeExit 1),
                (New-TestProcess -Id 900002 -Path 'c:\openpath\bin\running.exe'),
                (New-TestProcess -Id 900003 -Path 'C:\Windows\System32\notepad.exe'),
                (New-TestProcess -Id 900004 -Path $null)
            )
            Mock Get-Process { $script:liveProcesses | Where-Object { $script:stoppedIds -notcontains $_.Id } }
            Mock Get-CimInstance { }
            Mock Stop-Process { foreach ($processId in $Id) { $script:stoppedIds.Add($processId) } }
            Mock Wait-Process { }
        }

        It "Does not abort the uninstall and still stops the other OpenPath processes" {
            { Stop-OpenPathRootedProcess } | Should -Not -Throw

            $script:stoppedIds | Should -Contain 900002
            $script:stoppedIds | Should -Not -Contain 900003
            $script:stoppedIds | Should -Not -Contain 900004
        }

        It "Does not abort the reinstall cleanup and still stops the other OpenPath processes" {
            { Stop-OpenPathInstallerRootedProcess -OpenPathRoot $OpenPathRoot } | Should -Not -Throw

            $script:stoppedIds | Should -Contain 900002
            $script:stoppedIds | Should -Not -Contain 900003
            $script:stoppedIds | Should -Not -Contain 900004
        }
    }

    Context "Uninstall process and leftover helpers" {
        BeforeAll {
            . (Join-Path $PSScriptRoot "..\lib\internal\Cleanup.ProcessesAndTasks.ps1")
            . (Join-Path $PSScriptRoot "..\lib\internal\Cleanup.AppControl.ps1")
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            $wanted = @('Get-OpenPathUninstallAncestorProcessIds', 'Get-OpenPathUninstallManagedAppLockerRuleCount')
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $wanted }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
        }

        It "Excludes the uninstaller and its whole parent chain from the process stop" {
            $processes = @(
                [PSCustomObject]@{ ProcessId = 500; ParentProcessId = 400 },
                [PSCustomObject]@{ ProcessId = 400; ParentProcessId = 300 },
                [PSCustomObject]@{ ProcessId = 300; ParentProcessId = 0 },
                [PSCustomObject]@{ ProcessId = 700; ParentProcessId = 300 }
            )

            $ids = @(Get-OpenPathUninstallAncestorProcessIds -ProcessId 500 -Processes $processes)

            $ids | Should -Be @(500, 400, 300)
            $ids | Should -Not -Contain 700
        }

        It "Stops walking on a parent cycle or an unknown parent" {
            $cycle = @(
                [PSCustomObject]@{ ProcessId = 10; ParentProcessId = 20 },
                [PSCustomObject]@{ ProcessId = 20; ParentProcessId = 10 }
            )
            @(Get-OpenPathUninstallAncestorProcessIds -ProcessId 10 -Processes $cycle) | Should -Be @(10, 20)
            @(Get-OpenPathUninstallAncestorProcessIds -ProcessId 42 -Processes @()) | Should -Be @(42)
        }

        It "Counts only OpenPath-managed AppLocker rules" {
            $policy = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe" EnforcementMode="Enabled">
    <FilePathRule Id="1" Name="OpenPath non-admin app control - allow Windows" UserOrGroupSid="S-1-1-0" Action="Allow" />
    <FilePathRule Id="2" Name="Corporate allow rule" UserOrGroupSid="S-1-1-0" Action="Allow" />
    <FilePathRule Id="3" Name="OpenPath non-admin app control - deny student" UserOrGroupSid="S-1-1-0" Action="Deny" />
  </RuleCollection>
</AppLockerPolicy>
'@
            Get-OpenPathUninstallManagedAppLockerRuleCount -PolicyXml $policy | Should -Be 2
            Get-OpenPathUninstallManagedAppLockerRuleCount -PolicyXml '<AppLockerPolicy Version="1" />' | Should -Be 0
            Get-OpenPathUninstallManagedAppLockerRuleCount -PolicyXml '' | Should -Be 0
        }

        It "Reads the live local policy when no policy XML is passed" {
            # Unbound, a [string] parameter is '' rather than $null; the no-argument
            # call must still query AppLocker instead of reporting zero rules.
            function global:Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Xml)
                '<AppLockerPolicy Version="1"><RuleCollection Type="Exe"><FilePathRule Id="1" Name="OpenPath non-admin app control - a" /><FilePathRule Id="2" Name="OpenPath non-admin app control - b" /></RuleCollection></AppLockerPolicy>'
            }
            try {
                Get-OpenPathUninstallManagedAppLockerRuleCount | Should -Be 2
            }
            finally { Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue }
        }

        It "Refuses to guess when the AppLocker policy is unreadable" {
            { Get-OpenPathUninstallManagedAppLockerRuleCount -PolicyXml '<not-xml' } |
                Should -Throw '*manual recovery is required*'
        }
    }

    It "Restores DNS from legacy snapshots with array interface indexes" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        . $cleanupHelperPath

        $createdCDrive = $false
        if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
            New-PSDrive -Name C -PSProvider FileSystem -Root $TestDrive -Scope Global | Out-Null
            $createdCDrive = $true
        }

        $script:setDnsCalls = @()

        function global:Test-Path {
            param([string]$Path)
            return ([string]$Path).Replace('/', '\') -eq 'C:\OpenPath\data\original-dns.json'
        }

        function global:Get-Content {
            param(
                [string]$Path,
                [switch]$Raw
            )

            return @'
[
  {
    "InterfaceGuid": "stale-guid",
    "InterfaceAlias": "Ethernet",
    "InterfaceIndex": [12, 99],
    "ServerAddresses": ["1.1.1.1", "8.8.8.8"]
  }
]
'@
        }

        function global:Get-NetAdapter {
            [pscustomobject]@{
                InterfaceGuid = 'live-guid'
                Name = 'Ethernet'
                ifIndex = 12
                Status = 'Up'
            }
        }

        function global:Get-DnsClientServerAddress { @() }

        function global:Set-DnsClientServerAddress {
            [CmdletBinding()]
            param(
                [int]$InterfaceIndex,
                [string[]]$ServerAddresses,
                [switch]$ResetServerAddresses
            )

            $script:setDnsCalls += [pscustomobject]@{
                InterfaceIndex = $InterfaceIndex
                ServerAddresses = @($ServerAddresses)
                ResetServerAddresses = $ResetServerAddresses.IsPresent
            }
        }

        function global:Clear-DnsClientCache {}

        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Stop'

        try {
            { Restore-OpenPathInstallerDnsSettings } | Should -Not -Throw
            $script:setDnsCalls.Count | Should -Be 1
            $script:setDnsCalls[0].InterfaceIndex | Should -Be 12
            $script:setDnsCalls[0].ResetServerAddresses | Should -BeFalse
        }
        finally {
            $ErrorActionPreference = $previousErrorActionPreference
            Remove-Item Function:\Test-Path -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-Content -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-NetAdapter -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Set-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Clear-DnsClientCache -ErrorAction SilentlyContinue
            Remove-Variable -Name setDnsCalls -Scope Script -ErrorAction SilentlyContinue
            if ($createdCDrive) {
                Remove-PSDrive -Name C -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Installer DNS restore origin handling" {
        BeforeEach {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")

            $script:createdCDrive = $false
            if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
                New-PSDrive -Name C -PSProvider FileSystem -Root $TestDrive -Scope Global | Out-Null
                $script:createdCDrive = $true
            }

            $script:setDnsCalls = @()
            $script:snapshotJson = '[]'
            $script:adapters = @()
            $script:dnsEntries = @()
            $script:registryByGuid = @{}

            function global:Test-Path {
                param([string]$Path)
                return ([string]$Path).Replace('/', '\') -eq 'C:\OpenPath\data\original-dns.json'
            }

            function global:Get-Content {
                param([string]$Path, [switch]$Raw)
                return $script:snapshotJson
            }

            function global:Get-NetAdapter {
                return @($script:adapters)
            }

            function global:Get-DnsClientServerAddress {
                return @($script:dnsEntries)
            }

            function global:Get-ItemProperty {
                param([string]$Path)
                $guid = ([string]$Path -split '[\\/]')[-1]
                return $script:registryByGuid[$guid]
            }

            function global:Set-DnsClientServerAddress {
                [CmdletBinding()]
                param(
                    [int]$InterfaceIndex,
                    [string[]]$ServerAddresses,
                    [switch]$ResetServerAddresses
                )

                $script:setDnsCalls += [pscustomobject]@{
                    InterfaceIndex = $InterfaceIndex
                    ServerAddresses = @($ServerAddresses)
                    ResetServerAddresses = $ResetServerAddresses.IsPresent
                }
            }

            function global:Clear-DnsClientCache {}
        }

        AfterEach {
            Remove-Item Function:\Test-Path -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-Content -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-NetAdapter -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-ItemProperty -ErrorAction SilentlyContinue
            Remove-Item Function:\Set-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Clear-DnsClientCache -ErrorAction SilentlyContinue
            Remove-Variable -Name setDnsCalls, snapshotJson, adapters, dnsEntries, registryByGuid -Scope Script -ErrorAction SilentlyContinue
            if ($script:createdCDrive) {
                Remove-PSDrive -Name C -Scope Global -ErrorAction SilentlyContinue
                $script:createdCDrive = $false
            }
        }

        It "Applies v3 origin rules instead of restoring DHCP DNS as static" {
            $script:snapshotJson = ([pscustomobject]@{
                    version  = 3
                    adapters = @(
                        [pscustomobject]@{ InterfaceGuid = 'dhcp-guid'; InterfaceAlias = 'Ethernet'; InterfaceIndex = 12; Origin = 'dhcp'; ServerAddresses = @('10.0.0.53') },
                        [pscustomobject]@{ InterfaceGuid = 'static-guid'; InterfaceAlias = 'Wi-Fi'; InterfaceIndex = 7; Origin = 'static'; ServerAddresses = @('127.0.0.1', '10.0.0.54') }
                    )
                } | ConvertTo-Json -Depth 8)
            $script:adapters = @(
                [pscustomobject]@{ InterfaceGuid = 'dhcp-guid'; Name = 'Ethernet'; ifIndex = 12; Status = 'Up' },
                [pscustomobject]@{ InterfaceGuid = 'static-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
            )

            Restore-OpenPathInstallerDnsSettings

            $dhcpCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 12)
            $dhcpCall.Count | Should -Be 1
            $dhcpCall[0].ResetServerAddresses | Should -BeTrue
            $dhcpCall[0].ServerAddresses | Should -BeNullOrEmpty

            $staticCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 7)
            $staticCall.Count | Should -Be 1
            $staticCall[0].ResetServerAddresses | Should -BeFalse
            (@($staticCall[0].ServerAddresses) -join ',') | Should -Be '10.0.0.54'
        }

        It "Resets legacy DHCP-backed adapters and restores legacy static adapters" {
            $script:snapshotJson = ([pscustomobject]@{
                    version  = 2
                    adapters = @(
                        [pscustomobject]@{ InterfaceGuid = 'legacy-dhcp-guid'; InterfaceAlias = 'Ethernet'; InterfaceIndex = 12; ServerAddresses = @('10.0.0.53') },
                        [pscustomobject]@{ InterfaceGuid = 'legacy-static-guid'; InterfaceAlias = 'Wi-Fi'; InterfaceIndex = 7; ServerAddresses = @('10.0.0.54') }
                    )
                } | ConvertTo-Json -Depth 8)
            $script:adapters = @(
                [pscustomobject]@{ InterfaceGuid = 'legacy-dhcp-guid'; Name = 'Ethernet'; ifIndex = 12; Status = 'Up' },
                [pscustomobject]@{ InterfaceGuid = 'legacy-static-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
            )
            $script:registryByGuid = @{
                'legacy-dhcp-guid'   = [pscustomobject]@{ NameServer = ''; DhcpNameServer = '10.0.0.99'; EnableDHCP = 1 }
                'legacy-static-guid' = [pscustomobject]@{ NameServer = '10.0.0.54'; DhcpNameServer = ''; EnableDHCP = 0 }
            }

            Restore-OpenPathInstallerDnsSettings

            $dhcpCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 12)
            $dhcpCall.Count | Should -Be 1
            $dhcpCall[0].ResetServerAddresses | Should -BeTrue
            $dhcpCall[0].ServerAddresses | Should -BeNullOrEmpty

            $staticCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 7)
            $staticCall.Count | Should -Be 1
            $staticCall[0].ResetServerAddresses | Should -BeFalse
            (@($staticCall[0].ServerAddresses) -join ',') | Should -Be '10.0.0.54'
        }

        It "Sweeps an adapter left on loopback after the snapshot restore" {
            $script:snapshotJson = ([pscustomobject]@{
                    version  = 3
                    adapters = @(
                        [pscustomobject]@{ InterfaceGuid = 'static-guid'; InterfaceAlias = 'Wi-Fi'; InterfaceIndex = 7; Origin = 'static'; ServerAddresses = @('10.0.0.54') }
                    )
                } | ConvertTo-Json -Depth 8)
            $script:adapters = @(
                [pscustomobject]@{ InterfaceGuid = 'static-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
            )
            $script:dnsEntries = @(
                [pscustomobject]@{ InterfaceIndex = 99; ServerAddresses = @('127.0.0.1') }
            )

            Restore-OpenPathInstallerDnsSettings

            $strayCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 99)
            $strayCall.Count | Should -Be 1
            $strayCall[0].ResetServerAddresses | Should -BeTrue
        }
    }

    It "Keeps firewall manifest parsing in the shared leaf instead of an installer copy" {
        # Manifest parsing stays isolated from the cleanup fallback removal: it lives in
        # Read-OpenPathFirewallManifestRuleNames (lib/internal/Firewall.Teardown.ps1), which replaced
        # the installer's own Get-OpenPathInstallerFirewallManifestRuleNames copy.
        $cleanupContent = Get-Content (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1") -Raw
        $leafContent = Get-Content (Join-Path $PSScriptRoot "..\lib\internal\Firewall.Teardown.ps1") -Raw

        $cleanupContent | Should -Not -Match 'function Get-OpenPathInstallerFirewallManifestRuleNames'
        $cleanupContent | Should -Match ([regex]::Escape("internal\Firewall.Teardown.ps1"))
        $leafContent | Should -Match 'function Read-OpenPathFirewallManifestRuleNames'
        $leafContent.IndexOf('$manifest = Read-OpenPathFirewallManifestRuleNames') |
            Should -BeLessThan $leafContent.IndexOf('Get-NetFirewallRule -DisplayName "$RulePrefix-*"')
    }

    It "Ignores a corrupt firewall manifest and still removes OpenPath firewall rules" {
        $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
        . $cleanupHelperPath

        $createdCDrive = $false
        if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
            New-PSDrive -Name C -PSProvider FileSystem -Root $TestDrive -Scope Global | Out-Null
            $createdCDrive = $true
        }
        $previousErrorActionPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Stop'

        $createdStubs = @()
        foreach ($commandName in @('Get-NetFirewallRule', 'Remove-NetFirewallRule')) {
            if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                New-Item -Path "Function:\global:$commandName" -Value {
                    param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject)
                    process { }
                } -Force | Out-Null
                $createdStubs += $commandName
            }
        }
        if (-not (Get-Command -Name Write-InstallerWarning -ErrorAction SilentlyContinue)) {
            New-Item -Path "Function:\global:Write-InstallerWarning" -Value { param($Message) } -Force | Out-Null
            $createdStubs += 'Write-InstallerWarning'
        }
        foreach ($commandName in @('Get-NetFirewallProfile', 'Set-NetFirewallProfile')) {
            if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                New-Item -Path "Function:\global:$commandName" -Value { param($Profile, $DefaultOutboundAction) } -Force | Out-Null
                $createdStubs += $commandName
            }
        }

        Mock Test-Path { $false }
        Mock Test-Path { $true } -ParameterFilter { (([string]$Path) + ([string]$LiteralPath)) -like '*OpenPath*data*firewall-rules.json' }
        Mock Get-Content { '[ "OpenPath-DNS-Allow-Loopback-TCP", ' }
        Mock Write-InstallerWarning { }
        Mock Get-NetFirewallRule {
            if (@($Group) -contains 'OpenPath') {
                return [PSCustomObject]@{ DisplayName = 'OpenPath-group-rule' }
            }
            if (@($DisplayName) -contains 'OpenPath-DNS-*') {
                return [PSCustomObject]@{ DisplayName = 'OpenPath-DNS-fallback-rule' }
            }
        }
        Mock Remove-NetFirewallRule {
            param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject)
            process { }
        } -RemoveParameterType InputObject

        # B2: the teardown restores the outbound default and the audit setting first. Keep both
        # off the runner's real firewall profile and auditpol.
        Mock Get-NetFirewallProfile { [PSCustomObject]@{ DefaultOutboundAction = 'Allow' } }
        Mock Set-NetFirewallProfile { }
        Mock Invoke-OpenPathAuditPol { }

        try {
            { Remove-OpenPathInstallerFirewallRules } | Should -Not -Throw
            # The B2 outbound/audit restore must hit mocks, never the runner's real firewall profile.
            Should -Invoke Get-NetFirewallProfile -Times 3 -Exactly
            Should -Invoke Set-NetFirewallProfile -Times 0 -Exactly
            Should -Invoke Get-Content -Times 1 -Exactly
            # Bulk removal: the prefix is one call; no per-rule queries.
            Should -Invoke Remove-NetFirewallRule -Times 1 -Exactly
            Should -Invoke Remove-NetFirewallRule -ParameterFilter {
                [string]$PesterBoundParameters['InputObject'].DisplayName -eq 'OpenPath-DNS-fallback-rule'
            } -Times 1 -Exactly
        }
        finally {
            $ErrorActionPreference = $previousErrorActionPreference
            foreach ($commandName in @($createdStubs)) {
                Microsoft.PowerShell.Management\Remove-Item "Function:\$commandName" -ErrorAction SilentlyContinue
            }
            if ($createdCDrive) {
                Microsoft.PowerShell.Management\Remove-PSDrive -Name C -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Installer firewall teardown (B2)" {
        BeforeAll {
            $script:createdInstallerFirewallStubs = @()
            $firewallStubs = @{
                'Get-NetFirewallProfile' = { param($Profile) }
                'Set-NetFirewallProfile' = { param($Profile, $DefaultOutboundAction) }
                'Get-NetFirewallRule'    = { param($DisplayName, $Group) }
                'Remove-NetFirewallRule' = { param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject) process { } }
            }
            foreach ($commandName in @($firewallStubs.Keys)) {
                if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                    New-Item -Path "Function:\global:$commandName" -Value $firewallStubs[$commandName] -Force | Out-Null
                    $script:createdInstallerFirewallStubs += @($commandName)
                }
            }
        }

        AfterAll {
            foreach ($commandName in @($script:createdInstallerFirewallStubs)) {
                if ($commandName) { Remove-Item -Path "Function:\$commandName" -ErrorAction SilentlyContinue }
            }
        }

        BeforeEach {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")

            $script:createdCDrive = $false
            if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
                New-PSDrive -Name C -PSProvider FileSystem -Root $TestDrive -Scope Global | Out-Null
                $script:createdCDrive = $true
            }

            $global:openPathInstallerFirewallEvents = [System.Collections.Generic.List[string]]::new()
            $global:openPathInstallerOutboundState = $null
            $global:openPathInstallerFirewallRulesCleared = $false
            # Never read or delete real C:\OpenPath state on a Windows runner: every data file is
            # absent unless a test provides the outbound state text.
            Mock Test-Path {
                ([string]$Path + [string]$LiteralPath) -like '*egress-floor-prev-outbound.json' -and $null -ne $global:openPathInstallerOutboundState
            } -ParameterFilter { ([string]$Path + [string]$LiteralPath) -like '*OpenPath*data*' }
            Mock Get-Content { $global:openPathInstallerOutboundState } -ParameterFilter { ([string]$Path + [string]$LiteralPath) -like '*egress-floor-prev-outbound.json' }
            Mock Remove-Item { } -ParameterFilter { ([string]$Path + [string]$LiteralPath) -like '*OpenPath*data*' }
            Mock Get-NetFirewallProfile {
                param($Name, $Profile)
                [PSCustomObject]@{
                    Name = $(if ($Name) { [string]$Name } else { [string]$Profile })
                    DefaultOutboundAction = 'Block'
                }
            }
            Mock Set-NetFirewallProfile {
                param($Name, $Profile, $DefaultOutboundAction)
                $profileName = if ($Name) { [string]$Name } else { [string]$Profile }
                $global:openPathInstallerFirewallEvents.Add("set:${profileName}:$DefaultOutboundAction")
            }
            Mock Get-NetFirewallRule {
                param($DisplayName, $Group)
                if ($global:openPathInstallerFirewallRulesCleared) { return @() }
                if ($Group) { return [PSCustomObject]@{ DisplayName = 'OpenPath-group-rule' } }
                return [PSCustomObject]@{ DisplayName = 'OpenPath-DNS-rule' }
            }
            Mock Remove-NetFirewallRule {
                param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject)
                process {
                    $global:openPathInstallerFirewallRulesCleared = $true
                    if ($null -ne $InputObject) {
                        $global:openPathInstallerFirewallEvents.Add("remove:$($InputObject.DisplayName)")
                        return
                    }
                    if ($Group) {
                        $global:openPathInstallerFirewallEvents.Add("remove:group:$Group")
                        return
                    }
                    $global:openPathInstallerFirewallEvents.Add("remove:$(@($DisplayName) -join ',')")
                }
            } -RemoveParameterType InputObject
        }

        AfterEach {
            Remove-Variable -Name openPathInstallerFirewallEvents, openPathInstallerOutboundState, openPathInstallerFirewallRulesCleared -Scope Global -ErrorAction SilentlyContinue
            if ($script:createdCDrive) {
                Microsoft.PowerShell.Management\Remove-PSDrive -Name C -Scope Global -ErrorAction SilentlyContinue
            }
        }

        # Characterized as failing before B2 (2026-11-17-windows-reversion-owners Task 1): the
        # installer cleanup deleted every OpenPath rule and left an egress-floor Block default.
        It "Reinstall cleanup never leaves the outbound default at Block" {
            Remove-OpenPathInstallerFirewallRules

            $events = @($global:openPathInstallerFirewallEvents)
            $setEvents = @($events | Where-Object { $_ -like 'set:*' })
            @($setEvents | Sort-Object) | Should -Be @('set:Domain:Allow', 'set:Private:Allow', 'set:Public:Allow')
            $firstRemove = [array]::FindIndex([string[]]$events, [Predicate[string]] { param($e) $e -like 'remove:*' })
            $lastSet = [array]::FindLastIndex([string[]]$events, [Predicate[string]] { param($e) $e -like 'set:*' })
            $firstRemove | Should -BeGreaterThan $lastSet
        }

        It "Install rollback restores the outbound default when the cleanup already removed the install root" {
            foreach ($name in @(
                    'Stop-OpenPathInstallerScheduledTasks', 'Restore-OpenPathInstallerDnsSettings',
                    'Remove-OpenPathInstallerAppLockerRules', 'Remove-OpenPathInstallerRestrictedGroup',
                    'Remove-OpenPathInstallerBrowserArtifacts', 'Stop-OpenPathInstallerAcrylicService',
                    'Remove-OpenPathInstallerDnsFailureArtifacts', 'Remove-OpenPathInstallerAgentService')) {
                Mock $name { }
            }
            Mock Test-OpenPathDnsLoopbackResolverPresent { $false }
            Mock Get-Command { $null } -ParameterFilter { $Name -in @('Write-InstallerWarning', 'Get-ScheduledTask', 'Get-LocalGroup', 'Get-AppLockerPolicy') }
            $script:OpenPathInstallerRollingBack = $false
            $missingRoot = Join-Path $TestDrive 'removed-install-root'

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $missingRoot

            @($result.Errors | Where-Object { $_ -like 'firewall:*' }).Count | Should -Be 0
            @($global:openPathInstallerFirewallEvents | Where-Object { $_ -like 'set:*' } | Sort-Object) |
                Should -Be @('set:Domain:Allow', 'set:Private:Allow', 'set:Public:Allow')
            $script:OpenPathInstallerRollingBack = $false
        }

        It "Reinstall cleanup honours a recorded NotConfigured" {
            $global:openPathInstallerOutboundState = '{ "Domain": "NotConfigured", "Private": "NotConfigured", "Public": "NotConfigured" }'

            Remove-OpenPathInstallerFirewallRules

            @($global:openPathInstallerFirewallEvents | Where-Object { $_ -like 'set:*' } | Sort-Object) |
                Should -Be @('set:Domain:NotConfigured', 'set:Private:NotConfigured', 'set:Public:NotConfigured')
        }

        It "Throws and keeps the rules when a profile cannot leave Block" {
            Mock Set-NetFirewallProfile {
                param($Name, $Profile, $DefaultOutboundAction)
                $profileName = if ($Name) { [string]$Name } else { [string]$Profile }
                throw "profile $profileName refused"
            }

            { Remove-OpenPathInstallerFirewallRules } | Should -Throw '*OpenPath firewall rules were kept*'
            @($global:openPathInstallerFirewallEvents | Where-Object { $_ -like 'remove:*' }).Count | Should -Be 0
        }

        It "Throws when the OpenPath-DNS-* removal fails, as before" {
            Mock Test-OpenPathFirewallRegistryRulesPresent { $true }
            Mock Remove-NetFirewallRule {
                param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject)
                process {
                    if ($null -ne $InputObject) { throw 'prefix removal refused' }
                    if (@($DisplayName) -contains 'OpenPath-DNS-*') { throw 'prefix removal refused' }
                }
            } -RemoveParameterType InputObject

            { Remove-OpenPathInstallerFirewallRules } | Should -Throw '*prefix removal refused*'
        }
    }

    It "Makes standalone uninstall independent of installed OpenPath modules" {
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $content = Get-Content $uninstallPath -Raw

        Assert-ContentContainsAll -Content $content -Needles @(
            'function Remove-OpenPathFallbackAppLockerRules',
            'function Restore-OpenPathOriginalDns',
            'function Remove-OpenPathFirewallRules',
            'lib\internal\DNS.AdapterSnapshot.ps1',
            'lib\internal\Firewall.Teardown.ps1',
            'lib\internal\Cleanup.ProcessesAndTasks.ps1',
            'lib\internal\Cleanup.AppControl.ps1',
            'lib\internal\Cleanup.Artifacts.ps1',
            'Get-OpenPathChromiumFallbackPolicyRegistryPaths',
            'function Remove-OpenPathAcrylicService',
            "data\original-dns.json",
            "data\firewall-rules.json"
        )
        $artifactsLeaf = Get-Content (Join-Path $PSScriptRoot "..\lib\internal\Cleanup.Artifacts.ps1") -Raw
        Assert-ContentContainsAll -Content $artifactsLeaf -Needles @(
            'ExtensionInstallForcelist'
        )
        $servicesLeaf = Get-Content (Join-Path $PSScriptRoot "..\lib\internal\Cleanup.ProcessesAndTasks.ps1") -Raw
        Assert-ContentContainsAll -Content $servicesLeaf -Needles @(
            '& sc.exe delete $ServiceName',
            '$delete.ExitCode -in @(0, 1060, 1072)'
        )
        # AcrylicService.exe /UNINSTALL only unregisters the SCM service, but it can
        # block until the caller's timeout; the uninstaller must delete the service
        # directly instead of waiting for the helper.
        $content | Should -Not -Match "-ArgumentList\s+'/UNINSTALL'"
        $content | Should -Not -Match 'WaitForExit\(120000\)'
    }
    It "Standalone uninstall restores DNS from v2 snapshots and never keeps a loopback resolver" {
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
        # The restore rule lives in the shared leaf the uninstaller dot-sources; carve only its wrapper.
        . (Join-Path $PSScriptRoot "..\lib\internal\DNS.AdapterSnapshot.ps1")
        $wanted = @('Restore-OpenPathOriginalDns')
        foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $wanted }, $true)) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }

        $createdCDrive = $false
        if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
            New-PSDrive -Name C -PSProvider FileSystem -Root $TestDrive -Scope Global | Out-Null
            $createdCDrive = $true
        }

        $OpenPathRoot = 'C:\OpenPath'
        $script:setDnsCalls = @()

        function global:Test-Path {
            param([string]$Path)
            return ([string]$Path).Replace('/', '\') -eq 'C:\OpenPath\data\original-dns.json'
        }

        function global:Get-Content {
            param([string]$Path, [switch]$Raw)
            return @'
{
  "version": 2,
  "networkFingerprint": "x",
  "adapters": [
    { "InterfaceGuid": "live-guid", "InterfaceAlias": "Ethernet", "InterfaceIndex": 12, "ServerAddresses": ["127.0.0.1"] },
    { "InterfaceGuid": "wifi-guid", "InterfaceAlias": "Wi-Fi", "InterfaceIndex": 7, "ServerAddresses": ["192.168.1.1", "127.0.0.1"] }
  ]
}
'@
        }

        function global:Get-NetAdapter {
            [pscustomobject]@{ InterfaceGuid = 'live-guid'; Name = 'Ethernet'; ifIndex = 12; Status = 'Up' }
            [pscustomobject]@{ InterfaceGuid = 'wifi-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
        }

        function global:Get-DnsClientServerAddress {
            [CmdletBinding()] param()
            [pscustomobject]@{ InterfaceIndex = 99; ServerAddresses = @('127.0.0.1') }
            [pscustomobject]@{ InterfaceIndex = 12; ServerAddresses = @() }
        }

        function global:Set-DnsClientServerAddress {
            [CmdletBinding()]
            param([int]$InterfaceIndex, [string[]]$ServerAddresses, [switch]$ResetServerAddresses)
            $script:setDnsCalls += [pscustomobject]@{
                InterfaceIndex = $InterfaceIndex
                ServerAddresses = @($ServerAddresses)
                ResetServerAddresses = $ResetServerAddresses.IsPresent
            }
        }

        function global:Clear-DnsClientCache {}

        try {
            Restore-OpenPathOriginalDns

            $ethernet = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 12)
            $ethernet.Count | Should -Be 1
            $ethernet[0].ResetServerAddresses | Should -BeTrue

            $wifi = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 7)
            $wifi.Count | Should -Be 1
            $wifi[0].ServerAddresses | Should -Be @('192.168.1.1')

            # Safety net: an adapter outside the snapshot still pinned to loopback is reset.
            $stray = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 99)
            $stray.Count | Should -Be 1
            $stray[0].ResetServerAddresses | Should -BeTrue
        }
        finally {
            Remove-Item Function:\Test-Path -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-Content -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-NetAdapter -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Set-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Clear-DnsClientCache -ErrorAction SilentlyContinue
            Remove-Variable -Name setDnsCalls -Scope Script -ErrorAction SilentlyContinue
            if ($createdCDrive) {
                Remove-PSDrive -Name C -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Standalone uninstall DNS restore origin handling" {
        BeforeEach {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            # The restore rule lives in the shared leaf the uninstaller dot-sources; carve only its wrapper.
            . (Join-Path $PSScriptRoot "..\lib\internal\DNS.AdapterSnapshot.ps1")
            $wanted = @('Restore-OpenPathOriginalDns')
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in $wanted }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }

            $OpenPathRoot = 'C:\OpenPath'
            $script:createdCDrive = $false
            if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
                New-PSDrive -Name C -PSProvider FileSystem -Root $TestDrive -Scope Global | Out-Null
                $script:createdCDrive = $true
            }
            $script:setDnsCalls = @()
            $script:snapshotJson = '[]'
            $script:adapters = @()
            $script:dnsEntries = @()
            $script:registryByGuid = @{}

            function global:Test-Path {
                param([string]$Path)
                return ([string]$Path).Replace('/', '\') -eq 'C:\OpenPath\data\original-dns.json'
            }

            function global:Get-Content {
                param([string]$Path, [switch]$Raw)
                return $script:snapshotJson
            }

            function global:Get-NetAdapter {
                return @($script:adapters)
            }

            function global:Get-DnsClientServerAddress {
                return @($script:dnsEntries)
            }

            function global:Get-ItemProperty {
                param([string]$Path)
                $guid = ([string]$Path -split '[\\/]')[-1]
                return $script:registryByGuid[$guid]
            }

            function global:Set-DnsClientServerAddress {
                [CmdletBinding()]
                param([int]$InterfaceIndex, [string[]]$ServerAddresses, [switch]$ResetServerAddresses)
                $script:setDnsCalls += [pscustomobject]@{
                    InterfaceIndex = $InterfaceIndex
                    ServerAddresses = @($ServerAddresses)
                    ResetServerAddresses = $ResetServerAddresses.IsPresent
                }
            }

            function global:Clear-DnsClientCache {}
        }

        AfterEach {
            Remove-Item Function:\Test-Path -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-Content -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-NetAdapter -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-ItemProperty -ErrorAction SilentlyContinue
            Remove-Item Function:\Set-DnsClientServerAddress -ErrorAction SilentlyContinue
            Remove-Item Function:\Clear-DnsClientCache -ErrorAction SilentlyContinue
            Remove-Variable -Name setDnsCalls, snapshotJson, adapters, dnsEntries, registryByGuid -Scope Script -ErrorAction SilentlyContinue
            if ($script:createdCDrive) {
                Remove-PSDrive -Name C -Scope Global -ErrorAction SilentlyContinue
                $script:createdCDrive = $false
            }
        }

        It "Applies v3 origin rules instead of restoring DHCP DNS as static" {
            $script:snapshotJson = ([pscustomobject]@{
                    version  = 3
                    adapters = @(
                        [pscustomobject]@{ InterfaceGuid = 'dhcp-guid'; InterfaceAlias = 'Ethernet'; InterfaceIndex = 12; Origin = 'dhcp'; ServerAddresses = @('10.0.0.53') },
                        [pscustomobject]@{ InterfaceGuid = 'static-guid'; InterfaceAlias = 'Wi-Fi'; InterfaceIndex = 7; Origin = 'static'; ServerAddresses = @('127.0.0.1', '10.0.0.54') }
                    )
                } | ConvertTo-Json -Depth 8)
            $script:adapters = @(
                [pscustomobject]@{ InterfaceGuid = 'dhcp-guid'; Name = 'Ethernet'; ifIndex = 12; Status = 'Up' },
                [pscustomobject]@{ InterfaceGuid = 'static-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
            )

            Restore-OpenPathOriginalDns

            $dhcpCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 12)
            $dhcpCall.Count | Should -Be 1
            $dhcpCall[0].ResetServerAddresses | Should -BeTrue
            $dhcpCall[0].ServerAddresses | Should -BeNullOrEmpty

            $staticCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 7)
            $staticCall.Count | Should -Be 1
            $staticCall[0].ResetServerAddresses | Should -BeFalse
            (@($staticCall[0].ServerAddresses) -join ',') | Should -Be '10.0.0.54'
        }

        It "Resets legacy DHCP-backed adapters and restores legacy static adapters" {
            $script:snapshotJson = ([pscustomobject]@{
                    version  = 2
                    adapters = @(
                        [pscustomobject]@{ InterfaceGuid = 'legacy-dhcp-guid'; InterfaceAlias = 'Ethernet'; InterfaceIndex = 12; ServerAddresses = @('10.0.0.53') },
                        [pscustomobject]@{ InterfaceGuid = 'legacy-static-guid'; InterfaceAlias = 'Wi-Fi'; InterfaceIndex = 7; ServerAddresses = @('10.0.0.54') }
                    )
                } | ConvertTo-Json -Depth 8)
            $script:adapters = @(
                [pscustomobject]@{ InterfaceGuid = 'legacy-dhcp-guid'; Name = 'Ethernet'; ifIndex = 12; Status = 'Up' },
                [pscustomobject]@{ InterfaceGuid = 'legacy-static-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
            )
            $script:registryByGuid = @{
                'legacy-dhcp-guid'   = [pscustomobject]@{ NameServer = ''; DhcpNameServer = '10.0.0.99'; EnableDHCP = 1 }
                'legacy-static-guid' = [pscustomobject]@{ NameServer = '10.0.0.54'; DhcpNameServer = ''; EnableDHCP = 0 }
            }

            Restore-OpenPathOriginalDns

            $dhcpCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 12)
            $dhcpCall.Count | Should -Be 1
            $dhcpCall[0].ResetServerAddresses | Should -BeTrue
            $dhcpCall[0].ServerAddresses | Should -BeNullOrEmpty

            $staticCall = @($script:setDnsCalls | Where-Object InterfaceIndex -eq 7)
            $staticCall.Count | Should -Be 1
            $staticCall[0].ResetServerAddresses | Should -BeFalse
            (@($staticCall[0].ServerAddresses) -join ',') | Should -Be '10.0.0.54'
        }
    }

    Context "Standalone uninstall firewall teardown" {
        BeforeAll {
            $script:createdFirewallStubs = @()
            $firewallStubs = @{
                'Get-NetFirewallProfile' = { param($Profile) }
                'Set-NetFirewallProfile' = { param($Profile, $DefaultOutboundAction) }
                'Get-NetFirewallRule'    = { param($DisplayName, $Group) }
                'Remove-NetFirewallRule' = { param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject) process { } }
            }
            foreach ($commandName in @($firewallStubs.Keys)) {
                if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                    New-Item -Path "Function:\global:$commandName" -Value $firewallStubs[$commandName] -Force | Out-Null
                    $script:createdFirewallStubs += @($commandName)
                }
            }
        }

        AfterAll {
            foreach ($commandName in @($script:createdFirewallStubs)) {
                if ($commandName) { Remove-Item -Path "Function:\$commandName" -ErrorAction SilentlyContinue }
            }
        }

        BeforeEach {
            # The teardown rule lives in the shared leaf the uninstaller dot-sources; carve only its wrapper.
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            . (Join-Path $PSScriptRoot "..\lib\internal\Firewall.Teardown.ps1")
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OpenPathFirewallRules' }, $true) | Select-Object -First 1
            . ([scriptblock]::Create($fn.Extent.Text))

            $OpenPathRoot = Join-Path $TestDrive "op-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path (Join-Path $OpenPathRoot 'data') -Force | Out-Null
            $global:openPathUninstallEvents = [System.Collections.Generic.List[string]]::new()
            Mock Get-NetFirewallProfile {
                param($Name, $Profile)
                [PSCustomObject]@{
                    Name = $(if ($Name) { [string]$Name } else { [string]$Profile })
                    DefaultOutboundAction = 'Block'
                }
            }
            Mock Set-NetFirewallProfile {
                param($Name, $Profile, $DefaultOutboundAction)
                $profileName = if ($Name) { [string]$Name } else { [string]$Profile }
                $global:openPathUninstallEvents.Add("set:${profileName}:$DefaultOutboundAction")
            }
            Mock Get-NetFirewallRule { param($DisplayName, $Group) [PSCustomObject]@{ DisplayName = 'rule' } }
            Mock Remove-NetFirewallRule {
                param([string[]]$DisplayName, [string]$Group, [Parameter(ValueFromPipeline = $true)]$InputObject)
                process { $global:openPathUninstallEvents.Add('remove') }
            } -RemoveParameterType InputObject
        }

        AfterEach {
            Remove-Variable -Name openPathUninstallEvents -Scope Global -ErrorAction SilentlyContinue
        }

        It "Standalone uninstall restores the outbound firewall default left by the egress floor" {
            Set-Content -LiteralPath (Join-Path $OpenPathRoot 'data\egress-floor-prev-outbound.json') -Value '{ "Domain": "NotConfigured", "Private": "Allow", "Public": "Block" }'

            Remove-OpenPathFirewallRules

            @($global:openPathUninstallEvents | Where-Object { $_ -like 'set:*' } | Sort-Object) |
                Should -Be @('set:Domain:NotConfigured', 'set:Private:Allow', 'set:Public:Allow')
            $content = Get-Content $uninstallPath -Raw
            Assert-ContentContainsAll -Content $content -Needles @(
                'egress-floor-prev-outbound.json',
                'Invoke-OpenPathFirewallTeardown',
                '-WhenNoState OnlyBlocked'
            )
        }

        It "Standalone uninstall restores the Filtering Platform Connection audit setting saved by the egress floor" {
            $statePath = Join-Path $OpenPathRoot 'data\egress-floor-audit-prev.json'
            Set-Content -LiteralPath $statePath -Value '{ "settingValue": 1 }'
            $script:auditCalls = @()
            function Invoke-OpenPathAuditPol { param([string[]]$Arguments) $script:auditCalls += ($Arguments -join ' ') }

            Remove-OpenPathFirewallRules

            $script:auditCalls | Should -Be @('/set /subcategory:{0CCE9226-69AE-11D9-BED3-505054503030} /success:enable /failure:disable')
            Test-Path -LiteralPath $statePath | Should -BeFalse
        }

        It "Standalone uninstall restores the outbound default before removing any rule" {
            Remove-OpenPathFirewallRules

            $events = @($global:openPathUninstallEvents)
            @($events | Where-Object { $_ -like 'set:*' }).Count | Should -Be 3
            [array]::IndexOf([string[]]$events, 'remove') | Should -BeGreaterThan 2
        }
    }

    It "Standalone uninstall removes the Firefox force-install policy and schedules the add-on uninstall" {
        $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
        foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Remove-OpenPathFirefoxManagedExtension', 'Remove-OpenPathFirefoxExtensionSettingsEntries', 'Test-OpenPathUninstallFirefoxPolicyExternallyManaged') }, $true)) {
            . ([scriptblock]::Create($fn.Extent.Text))
        }

        $OpenPathRoot = Join-Path $TestDrive 'OpenPath'
        $script:registryWrites = @()
        $script:registryRemoved = @()
        $script:extensionSettings = @(
            '{"renamed-id@openpath":{"installation_mode":"force_installed","install_url":"https://x.example/api/extensions/firefox/openpath.xpi?openpath_version=1"},"other@vendor":{"installation_mode":"allowed"}}'
        )

        function global:Test-Path {
            param([string]$Path, [string]$LiteralPath)
            $target = [string]$Path + [string]$LiteralPath
            return ($target -like '*firefox.exe')
        }
        function global:Get-ItemProperty {
            [CmdletBinding()] param([string]$Path, [string]$Name)
            if ($Name -eq 'ExtensionSettings') { return [pscustomobject]@{ ExtensionSettings = $script:extensionSettings } }
            throw 'not found'
        }
        function global:Get-Item { [CmdletBinding()] param([string]$Path) throw 'not found' }
        function global:New-Item { [CmdletBinding()] param([string]$Path, [switch]$Force) }
        function global:Remove-ItemProperty { [CmdletBinding()] param([string]$Path, [string]$Name) $script:registryRemoved += $Name }
        function global:New-ItemProperty {
            [CmdletBinding()] param([string]$Path, [string]$Name, $Value, [string]$PropertyType, [switch]$Force)
            $script:registryWrites += [pscustomobject]@{ Path = $Path; Name = $Name; Value = $Value }
        }

        try {
            Remove-OpenPathFirefoxManagedExtension

            # Only the OpenPath entry (matched by install_url, whatever its id) is dropped.
            $settingsWrite = @($script:registryWrites | Where-Object Name -eq 'ExtensionSettings')
            $settingsWrite.Count | Should -Be 1
            $settingsWrite[0].Value[0] | Should -Match 'other@vendor'
            $settingsWrite[0].Value[0] | Should -Not -Match 'renamed-id@openpath'

            $uninstallIds = @($script:registryWrites | Where-Object { $_.Path -like '*Extensions\Uninstall' } | ForEach-Object { $_.Value })
            $uninstallIds | Should -Contain 'renamed-id@openpath'
            $uninstallIds | Should -Contain 'openpath-block-monitor@openpath'
        }
        finally {
            foreach ($name in 'Test-Path', 'Get-ItemProperty', 'Get-Item', 'New-Item', 'Remove-ItemProperty', 'New-ItemProperty') {
                Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
            }
            Remove-Variable -Name registryWrites, registryRemoved, extensionSettings -Scope Script -ErrorAction SilentlyContinue
        }
    }

    Context "Standalone uninstall Firefox hardening fallback" {
        BeforeAll {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            $script:hardeningFallback = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OpenPathUninstallFirefoxHardeningValues' }, $true) | Select-Object -First 1
        }

        BeforeEach {
            $script:firefoxKeyValues = @{
                DisableSafeMode = 1
                BlockAboutConfig = 1
                DisableDeveloperTools = 1
                DisableAppUpdate = 1
                BlockAboutProfiles = 1
            }
            $script:removedValueNames = @()
            $script:removedValuePaths = @()
            $script:removedKeys = @()

            function global:Get-ItemProperty {
                [CmdletBinding()] param([string]$Path, [string]$Name)
                if ($script:firefoxKeyValues.ContainsKey($Name)) { return [pscustomobject]@{ $Name = $script:firefoxKeyValues[$Name] } }
                throw 'not found'
            }
            function global:Remove-ItemProperty {
                [CmdletBinding()] param([string]$Path, [string]$Name, [switch]$Force)
                $script:removedValueNames += $Name
                $script:removedValuePaths += $Path
            }
            function global:Remove-Item { [CmdletBinding()] param([string]$Path, [string]$LiteralPath, [switch]$Recurse, [switch]$Force) $script:removedKeys += "$Path$LiteralPath" }
        }

        AfterEach {
            foreach ($name in 'Get-ItemProperty', 'Remove-ItemProperty', 'Remove-Item') {
                Microsoft.PowerShell.Management\Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
            }
        }

        It "Removes an OpenPath-owned DisableDeveloperTools and never the Firefox policy key or neighbours" {
            $script:hardeningFallback | Should -Not -BeNullOrEmpty
            . ([scriptblock]::Create($script:hardeningFallback.Extent.Text))
            function Get-OpenPathPolicyStoreOriginal { param([string]$Key, [string]$ValueName) [pscustomobject]@{ InPol = $false } }

            Remove-OpenPathUninstallFirefoxHardeningValues

            $script:removedValueNames | Should -Be @('DisableSafeMode', 'BlockAboutConfig', 'DisableDeveloperTools')
            @($script:removedValuePaths | Where-Object { $_ -ne 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox' }).Count | Should -Be 0
            @($script:removedKeys).Count | Should -Be 0
        }

        It "Preserves a DisableDeveloperTools set by an administrator (no ledger original)" {
            . ([scriptblock]::Create($script:hardeningFallback.Extent.Text))
            function Get-OpenPathPolicyStoreOriginal { param([string]$Key, [string]$ValueName) $null }

            Remove-OpenPathUninstallFirefoxHardeningValues

            $script:removedValueNames | Should -Be @('DisableSafeMode', 'BlockAboutConfig')
            @($script:removedKeys).Count | Should -Be 0
        }

        It "Keeps DisableDeveloperTools and warns when the ledger cannot be queried" {
            . ([scriptblock]::Create($script:hardeningFallback.Extent.Text))
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-OpenPathPolicyStoreOriginal' }
            Mock Write-Host { }

            Remove-OpenPathUninstallFirefoxHardeningValues

            $script:removedValueNames | Should -Be @('DisableSafeMode', 'BlockAboutConfig')
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -like '*WARNING*DisableDeveloperTools*left in place*' }
        }

        It "Does nothing for values that are absent" {
            . ([scriptblock]::Create($script:hardeningFallback.Extent.Text))
            $script:firefoxKeyValues = @{ DisableAppUpdate = 1 }

            { Remove-OpenPathUninstallFirefoxHardeningValues } | Should -Not -Throw

            @($script:removedValueNames).Count | Should -Be 0
        }

        It "Leaves a value owned by <Owner> in place" -ForEach @(
            @{ Owner = 'DomainGpo' }
            @{ Owner = 'Mdm' }
        ) {
            . ([scriptblock]::Create($script:hardeningFallback.Extent.Text))
            function Get-OpenPathPolicyStoreOriginal { param([string]$Key, [string]$ValueName) [pscustomobject]@{ InPol = $false } }
            $script:externalOwner = $Owner
            function global:Get-OpenPathPolicyValueOwner {
                param([string]$Key, [string]$ValueName)
                $resolved = if ($ValueName -eq 'BlockAboutConfig') { $script:externalOwner } else { 'None' }
                [pscustomobject]@{ Owner = $resolved; GpoName = 'School Policy' }
            }

            try {
                Remove-OpenPathUninstallFirefoxHardeningValues

                $script:removedValueNames | Should -Be @('DisableSafeMode', 'DisableDeveloperTools')
            }
            finally {
                Microsoft.PowerShell.Management\Remove-Item Function:\Get-OpenPathPolicyValueOwner -ErrorAction SilentlyContinue
            }
        }

        It "Runs only when the policy store did not remove the browser policies" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1") -Raw
            $content | Should -Match '(?s)if \(-not \$browserPolicyRemovedViaStore\) \{\s*Remove-OpenPathUninstallFirefoxHardeningValues'
        }
    }

    Context "Browser policy cleanup through the local GPO store" {
        BeforeEach {
            $script:removedRegistryKeys = [System.Collections.Generic.List[string]]::new()
            $script:storeCalls = [System.Collections.Generic.List[string]]::new()
            $script:cleanupWarnings = [System.Collections.Generic.List[string]]::new()
            $script:removeItemTargets = [System.Collections.Generic.List[string]]::new()
        }

        AfterEach {
            foreach ($name in 'Remove-BrowserPolicy', 'Remove-OpenPathFirefoxMachineExtensionPolicy', 'Write-InstallerWarning', 'Remove-OpenPathInstallerRegistryKeyIfPresent') {
                Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
            }
            Remove-Variable -Name removedRegistryKeys, storeCalls, cleanupWarnings, removeItemTargets -Scope Script -ErrorAction SilentlyContinue
        }

        It "Rollback removes Firefox machine policy when browser module loaded" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function global:Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function global:Remove-BrowserPolicy { $script:storeCalls.Add('Remove-BrowserPolicy') }
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { $script:storeCalls.Add('Remove-OpenPathFirefoxMachineExtensionPolicy') }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param([string]$RegistryPath) $script:removedRegistryKeys.Add($RegistryPath) }

            { Remove-OpenPathInstallerBrowserArtifacts } | Should -Not -Throw

            # Remove-BrowserPolicy owns the Firefox entry; the Firefox removal is not repeated.
            @($script:storeCalls) | Should -Be @('Remove-BrowserPolicy')
            # The Chromium policy keys are no longer deleted behind the store's back.
            @($script:removedRegistryKeys | Where-Object { $_ -like '*Policies*' }).Count | Should -Be 0
            # Native messaging host keys are still removed directly.
            @($script:removedRegistryKeys | Where-Object { $_ -like '*whitelist_native_host' }).Count | Should -Be 2
            @($script:cleanupWarnings | Where-Object { $_ -match 'local GPO' }).Count | Should -Be 0
        }

        It "Rollback tolerates missing browser module" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function global:Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param([string]$RegistryPath) $script:removedRegistryKeys.Add($RegistryPath) }
            Get-Command -Name Remove-BrowserPolicy -ErrorAction SilentlyContinue | Should -BeNullOrEmpty

            { Remove-OpenPathInstallerBrowserArtifacts } | Should -Not -Throw

            # Fallback keeps the direct key removal for the Chromium lists...
            foreach ($key in @(
                    'HKLM:\SOFTWARE\Policies\Google\Chrome\URLBlocklist',
                    'HKLM:\SOFTWARE\Policies\Microsoft\Edge\URLBlocklist',
                    'HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist',
                    'HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist'
                )) {
                $script:removedRegistryKeys | Should -Contain $key
            }
            # ...and says the local GPO may still hold OpenPath entries.
            @($script:cleanupWarnings | Where-Object { $_ -match 'local GPO' }).Count | Should -BeGreaterThan 0
        }

        It "Rollback falls back to the Firefox policy removal when only that command is available" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function global:Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { $script:storeCalls.Add('Remove-OpenPathFirefoxMachineExtensionPolicy') }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param([string]$RegistryPath) $script:removedRegistryKeys.Add($RegistryPath) }

            { Remove-OpenPathInstallerBrowserArtifacts } | Should -Not -Throw

            @($script:storeCalls) | Should -Be @('Remove-OpenPathFirefoxMachineExtensionPolicy')
            $script:removedRegistryKeys | Should -Contain 'HKLM:\SOFTWARE\Policies\Google\Chrome\URLBlocklist'
        }

        It "A failing store removal does not abort the remaining browser cleanup" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function global:Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function global:Remove-BrowserPolicy { throw 'store unavailable' }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param([string]$RegistryPath) $script:removedRegistryKeys.Add($RegistryPath) }

            { Remove-OpenPathInstallerBrowserArtifacts } | Should -Not -Throw

            @($script:removedRegistryKeys | Where-Object { $_ -like '*whitelist_native_host' }).Count | Should -Be 2
            @($script:cleanupWarnings | Where-Object { $_ -match 'store unavailable' }).Count | Should -BeGreaterThan 0
        }
    }

    Context "Reinstall cleanup cancels a lingering decommission runner" {
        It "Removes the decommission runner before anything else, even when no installation is left" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            $global:OpenPathReinstallTrace = [System.Collections.Generic.List[string]]::new()
            try {
                function Remove-OpenPathDecommissionRunner { $global:OpenPathReinstallTrace.Add('remove-decommission-runner') }
                function Test-OpenPathExistingInstallation { param($OpenPathRoot) $global:OpenPathReinstallTrace.Add('detect'); $false }

                Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot (Join-Path $TestDrive 'no-install') -KeepLogs -Confirm:$false | Should -BeFalse

                @($global:OpenPathReinstallTrace) | Should -Be @('remove-decommission-runner', 'detect')
            }
            finally {
                Remove-Variable -Name OpenPathReinstallTrace -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Loads the decommission helper that owns the runner paths and task names" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1") -Raw
            $content | Should -Match ([regex]::Escape("internal\Decommission.ps1"))
        }
    }

    Context "Reinstall cleanup imports the old Browser module" {
        BeforeAll {
            function New-OpenPathReinstallRoot {
                param([string]$Name, [string]$BrowserModuleBody)
                $root = Join-Path $TestDrive $Name
                New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
                Set-Content -LiteralPath (Join-Path (Join-Path $root 'lib') 'Browser.psm1') -Value $BrowserModuleBody -Encoding UTF8
                return $root
            }
        }

        BeforeEach {
            $script:reinstallTrace = [System.Collections.Generic.List[string]]::new()
            $script:cleanupWarnings = [System.Collections.Generic.List[string]]::new()
            $global:OpenPathReinstallTrace = $script:reinstallTrace
        }

        AfterEach {
            Remove-Module -Name 'Browser' -Force -ErrorAction SilentlyContinue
            Remove-Variable -Name OpenPathReinstallTrace -Scope Global -ErrorAction SilentlyContinue
            Remove-Variable -Name reinstallTrace, cleanupWarnings -Scope Script -ErrorAction SilentlyContinue
        }

        It "Removes browser policies through the old module before the install root is wiped, then unloads it" {
            $root = New-OpenPathReinstallRoot -Name 'reinstall-ok' -BrowserModuleBody @'
function Remove-BrowserPolicy { $global:OpenPathReinstallTrace.Add('remove-browser-policy') }
Export-ModuleMember -Function Remove-BrowserPolicy
'@
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function Write-InstallerVerbose { param($Message) }
            function Test-OpenPathExistingInstallation { param($OpenPathRoot) $true }
            function Stop-OpenPathInstallerScheduledTasks { }
            function Remove-OpenPathDecommissionRunner { }
            function Restore-OpenPathInstallerDnsSettings { }
            function Remove-OpenPathInstallerFirewallRules { }
            function Remove-OpenPathInstallerAppLockerRules { param($OpenPathRoot) }
            function Remove-OpenPathInstallerRestrictedGroup { }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param($RegistryPath) }
            function Stop-OpenPathInstallerAcrylicService { param([switch]$KeepAcrylic) }
            function Remove-OpenPathInstallerAgentService { }
            function Test-OpenPathDnsLoopbackResolverPresent { $false }
            function Remove-OpenPathInstallerInstallRoot { param([switch]$KeepLogs, $OpenPathRoot) $script:reinstallTrace.Add('wipe-install-root') }

            Get-Command -Name Remove-BrowserPolicy -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $root -KeepLogs -Confirm:$false | Should -BeTrue

            @($script:reinstallTrace) | Should -Be @('remove-browser-policy', 'wipe-install-root')
            # The old module must not leak into the new install.
            Get-Command -Name Remove-BrowserPolicy -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
            @($script:cleanupWarnings | Where-Object { $_ -match 'local GPO' }).Count | Should -Be 0
        }

        It "Warns and falls back when the old Browser module cannot be imported" {
            $root = New-OpenPathReinstallRoot -Name 'reinstall-broken' -BrowserModuleBody 'throw "old module is broken"'
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function Write-InstallerVerbose { param($Message) }
            function Test-OpenPathExistingInstallation { param($OpenPathRoot) $true }
            function Stop-OpenPathInstallerScheduledTasks { }
            function Remove-OpenPathDecommissionRunner { }
            function Restore-OpenPathInstallerDnsSettings { }
            function Remove-OpenPathInstallerFirewallRules { }
            function Remove-OpenPathInstallerAppLockerRules { param($OpenPathRoot) }
            function Remove-OpenPathInstallerRestrictedGroup { }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param($RegistryPath) $script:reinstallTrace.Add("key:$RegistryPath") }
            function Stop-OpenPathInstallerAcrylicService { param([switch]$KeepAcrylic) }
            function Remove-OpenPathInstallerAgentService { }
            function Test-OpenPathDnsLoopbackResolverPresent { $false }
            function Remove-OpenPathInstallerInstallRoot { param([switch]$KeepLogs, $OpenPathRoot) $script:reinstallTrace.Add('wipe-install-root') }

            Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $root -KeepLogs -Confirm:$false | Should -BeTrue

            @($script:cleanupWarnings | Where-Object { $_ -match 'Could not load the existing Browser module' }).Count | Should -Be 1
            @($script:cleanupWarnings | Where-Object { $_ -match 'local GPO may still hold' }).Count | Should -BeGreaterThan 0
            $script:reinstallTrace | Should -Contain 'key:HKLM:\SOFTWARE\Policies\Google\Chrome\URLBlocklist'
            @($script:reinstallTrace)[-1] | Should -Be 'wipe-install-root'
        }

        It "Warns when the existing install has no Browser module to clean the local GPO with" {
            $root = New-OpenPathReinstallRoot -Name 'reinstall-no-browser' -BrowserModuleBody 'function Remove-BrowserPolicy { }'
            Remove-Item -LiteralPath (Join-Path $root 'lib\Browser.psm1') -Force
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param($RegistryPath) }

            Invoke-OpenPathInstallerBrowserArtifactsCleanupWithOldModules -OpenPathRoot $root

            @($script:cleanupWarnings | Where-Object { $_ -match 'Browser module not found' }).Count | Should -Be 1
        }

        It "Warns when the Firefox-only removal reports it removed nothing" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
            function global:Write-InstallerWarning { param($Message) $script:cleanupWarnings.Add([string]$Message) }
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { return $false }
            function Remove-OpenPathInstallerRegistryKeyIfPresent { param($RegistryPath) }
            try {
                Remove-OpenPathInstallerBrowserArtifacts
                @($script:cleanupWarnings | Where-Object { $_ -match 'was not removed' }).Count | Should -Be 1
            }
            finally {
                Remove-Item Function:\Write-InstallerWarning, Function:\Remove-OpenPathFirefoxMachineExtensionPolicy -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Standalone uninstall through the local GPO store" {
        BeforeEach {
            $script:storeRemovals = [System.Collections.Generic.List[string]]::new()
            $script:registryWrites = @()
            $script:registryRemoved = @()
            $script:extensionSettings = @()

            function global:Remove-OpenPathFirefoxMachineExtensionPolicy {
                param($ManagedExtensionPolicy)
                $script:storeRemovals.Add([string]$ManagedExtensionPolicy.ExtensionId)
                return $true
            }
            function global:Remove-BrowserPolicy { [CmdletBinding()] param() }
            function global:Test-Path {
                param([string]$Path, [string]$LiteralPath)
                $target = [string]$Path + [string]$LiteralPath
                return ($target -like '*firefox.exe')
            }
            function global:Get-ItemProperty {
                [CmdletBinding()] param([string]$Path, [string]$Name)
                if ($Name -eq 'ExtensionSettings' -and $script:extensionSettings.Count -gt 0) { return [pscustomobject]@{ ExtensionSettings = $script:extensionSettings } }
                throw 'not found'
            }
            function global:Get-Item { [CmdletBinding()] param([string]$Path) throw 'not found' }
            function global:New-Item { [CmdletBinding()] param([string]$Path, [switch]$Force) }
            function global:Remove-ItemProperty { [CmdletBinding()] param([string]$Path, [string]$Name) $script:registryRemoved += $Name }
            function global:New-ItemProperty {
                [CmdletBinding()] param([string]$Path, [string]$Name, $Value, [string]$PropertyType, [switch]$Force)
                $script:registryWrites += [pscustomobject]@{ Path = $Path; Name = $Name; Value = $Value }
            }
        }

        AfterEach {
            foreach ($name in 'Remove-OpenPathFirefoxMachineExtensionPolicy', 'Remove-BrowserPolicy', 'Test-Path', 'Get-ItemProperty', 'Get-Item', 'New-Item', 'Remove-ItemProperty', 'New-ItemProperty') {
                Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
            }
            Remove-Variable -Name storeRemovals, registryWrites, registryRemoved, extensionSettings -Scope Script -ErrorAction SilentlyContinue
        }

        It "Uninstall removes only OpenPath entry and is a no-op when value is gone" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Remove-OpenPathFirefoxManagedExtension', 'Remove-OpenPathFirefoxExtensionSettingsEntries', 'Test-OpenPathUninstallFirefoxPolicyExternallyManaged') }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $OpenPathRoot = Join-Path $TestDrive 'OpenPath'

            # Value gone (vendor already removed it): no error, nothing resurrected or rewritten directly.
            $script:extensionSettings = @()
            { Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore } | Should -Not -Throw
            @($script:registryWrites | Where-Object Name -eq 'ExtensionSettings').Count | Should -Be 0
            @($script:registryRemoved | Where-Object { $_ -eq 'ExtensionSettings' }).Count | Should -Be 0

            # Value present with a foreign entry: only OpenPath ids are handed to the store, never other@vendor.
            $script:storeRemovals.Clear()
            $script:extensionSettings = @(
                '{"renamed-id@openpath":{"installation_mode":"force_installed","install_url":"https://openpath.example.invalid/api/extensions/firefox/openpath.xpi?openpath_version=1"},"other@vendor":{"installation_mode":"allowed"}}'
            )
            { Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore } | Should -Not -Throw
            $script:storeRemovals | Should -Contain 'renamed-id@openpath'
            $script:storeRemovals | Should -Contain 'openpath-block-monitor@openpath'
            $script:storeRemovals | Should -Not -Contain 'other@vendor'
            # No direct write to the policy value: the store owns it.
            @($script:registryWrites | Where-Object Name -eq 'ExtensionSettings').Count | Should -Be 0
            # The add-on uninstall list is still scheduled.
            $uninstallIds = @($script:registryWrites | Where-Object { $_.Path -like '*Extensions\Uninstall' } | ForEach-Object { $_.Value })
            $uninstallIds | Should -Contain 'renamed-id@openpath'
        }

        It "Uninstall does not warn when an always-tried id is simply absent from ExtensionSettings" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Remove-OpenPathFirefoxManagedExtension', 'Remove-OpenPathFirefoxExtensionSettingsEntries', 'Test-OpenPathUninstallFirefoxPolicyExternallyManaged') }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $OpenPathRoot = Join-Path $TestDrive 'OpenPath'
            $script:OpenPathBrowserPolicyIssues = 0
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            function global:Write-Host { param($Object, $ForegroundColor) $script:hostLines.Add([string]$Object) }
            # Real store behavior: $true after removing a present id, $false for an id that is not in the value.
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy {
                param($ManagedExtensionPolicy)
                $id = [string]$ManagedExtensionPolicy.ExtensionId
                $script:storeRemovals.Add($id)
                $parsed = [string]$script:extensionSettings[0] | ConvertFrom-Json
                if (-not $parsed.PSObject.Properties[$id]) { return $false }
                $parsed.PSObject.Properties.Remove($id)
                $script:extensionSettings = @($parsed | ConvertTo-Json -Compress)
                return $true
            }
            $script:extensionSettings = @(
                '{"openpath-block-monitor@openpath":{"installation_mode":"force_installed","install_url":"https://openpath.example.invalid/api/extensions/firefox/openpath.xpi"},"other@vendor":{"installation_mode":"allowed"}}'
            )
            try {
                Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore

                $script:storeRemovals | Should -Contain 'monitor-bloqueos@openpath'
                $script:storeRemovals | Should -Contain 'openpath-block-monitor@openpath'
                $script:OpenPathBrowserPolicyIssues | Should -Be 0
                @($script:hostLines | Where-Object { $_ -match 'WARNING' }).Count | Should -Be 0
                @($script:registryWrites | Where-Object Name -eq 'ExtensionSettings').Count | Should -Be 0
                $script:extensionSettings[0] | Should -Match 'other@vendor'
            }
            finally {
                Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
                Remove-Variable -Name hostLines, OpenPathBrowserPolicyIssues -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "Uninstall falls back to the direct registry removal when the store cannot remove the Firefox entry" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Remove-OpenPathFirefoxManagedExtension', 'Remove-OpenPathFirefoxExtensionSettingsEntries', 'Test-OpenPathUninstallFirefoxPolicyExternallyManaged') }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $OpenPathRoot = Join-Path $TestDrive 'OpenPath'
            $script:OpenPathBrowserPolicyIssues = 0
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            function global:Write-Host { param($Object, $ForegroundColor) $script:hostLines.Add([string]$Object) }
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { param($ManagedExtensionPolicy) return $false }
            $script:extensionSettings = @(
                '{"openpath-block-monitor@openpath":{"installation_mode":"force_installed","install_url":"https://openpath.example.invalid/api/extensions/firefox/openpath.xpi"},"other@vendor":{"installation_mode":"allowed"}}'
            )
            try {
                Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore

                $settingsWrite = @($script:registryWrites | Where-Object Name -eq 'ExtensionSettings')
                $settingsWrite.Count | Should -Be 1
                $settingsWrite[0].Value[0] | Should -Match 'other@vendor'
                $settingsWrite[0].Value[0] | Should -Not -Match 'openpath-block-monitor'
                @($script:hostLines | Where-Object { $_ -match 'local GPO may re-apply' }).Count | Should -Be 1
                $script:OpenPathBrowserPolicyIssues | Should -BeGreaterThan 0
            }
            finally {
                Remove-Item Function:\Write-Host -ErrorAction SilentlyContinue
                Remove-Variable -Name hostLines, OpenPathBrowserPolicyIssues -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "Uninstall leaves a domain GPO or MDM owned Firefox policy untouched and says so" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -in @('Remove-OpenPathFirefoxManagedExtension', 'Remove-OpenPathFirefoxExtensionSettingsEntries', 'Test-OpenPathUninstallFirefoxPolicyExternallyManaged') }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $OpenPathRoot = Join-Path $TestDrive 'OpenPath'
            $script:OpenPathBrowserPolicyIssues = 0
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            function global:Write-Host { param($Object, $ForegroundColor) $script:hostLines.Add([string]$Object) }
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { param($ManagedExtensionPolicy) throw 'store refused' }
            function global:Get-OpenPathPolicyValueOwner { param($Key, $ValueName) [pscustomobject]@{ Owner = 'DomainGpo'; GpoName = 'School Firefox' } }
            $script:extensionSettings = @(
                '{"openpath-block-monitor@openpath":{"installation_mode":"force_installed","install_url":"https://openpath.example.invalid/api/extensions/firefox/openpath.xpi"},"other@vendor":{"installation_mode":"allowed"}}'
            )
            try {
                { Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore 3>$null } | Should -Not -Throw

                @($script:registryWrites | Where-Object Name -eq 'ExtensionSettings').Count | Should -Be 0
                @($script:registryRemoved | Where-Object { $_ -eq 'ExtensionSettings' }).Count | Should -Be 0
                @($script:hostLines | Where-Object { $_ -match 'domain GPO or MDM' }).Count | Should -Be 1
            }
            finally {
                Remove-Item Function:\Write-Host, Function:\Get-OpenPathPolicyValueOwner -ErrorAction SilentlyContinue
                Remove-Variable -Name hostLines, OpenPathBrowserPolicyIssues -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "Uninstall deletes the policy store ledger only after a complete browser policy removal" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OpenPathUninstallPolicyStoreLedger' }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $script:ledgerRemovals = 0
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            function global:Remove-OpenPathPolicyStoreLedger { $script:ledgerRemovals++; return $true }
            function global:Write-Host { param($Object, $ForegroundColor) $script:hostLines.Add([string]$Object) }
            try {
                $script:OpenPathBrowserPolicyIssues = 0
                Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval ([pscustomobject]@{ Complete = $true; FailureCodes = @() }) | Should -BeTrue
                $script:ledgerRemovals | Should -Be 1

                Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval ([pscustomobject]@{ Complete = $true; FailureCodes = @() }) -WindowsInstallerPolicyRemoval ([pscustomobject]@{ Complete = $false; FailureCodes = @('local-gpo-busy') }) | Should -BeFalse
                Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval ([pscustomobject]@{ Complete = $true; FailureCodes = @() }) -WindowsInstallerPolicyRemoval ([pscustomobject]@{ Complete = $true; FailureCodes = @() }) | Should -BeTrue
                $script:ledgerRemovals | Should -Be 2

                Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval ([pscustomobject]@{ Complete = $false; FailureCodes = @('policy-externally-managed') }) | Should -BeFalse
                Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval $null | Should -BeFalse
                $script:OpenPathBrowserPolicyIssues = 1
                Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval ([pscustomobject]@{ Complete = $true; FailureCodes = @() }) | Should -BeFalse
                $script:ledgerRemovals | Should -Be 2
                @($script:hostLines | Where-Object { $_ -match 'ledger kept' }).Count | Should -Be 4
            }
            finally {
                Remove-Item Function:\Remove-OpenPathPolicyStoreLedger, Function:\Write-Host -ErrorAction SilentlyContinue
                Remove-Variable -Name ledgerRemovals, hostLines, OpenPathBrowserPolicyIssues -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "Uninstall Windows Installer fallback respects external owner and requires a recorded original" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OpenPathUninstallWindowsInstallerHardeningValues' }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            $script:ownerName = 'Mdm'
            $script:original = [pscustomobject]@{ InPol = $false; Type = [uint32]0; Data = [byte[]]@() }
            $script:removedProps = [System.Collections.Generic.List[string]]::new()
            function global:Get-ItemProperty { param($Path, $Name) [pscustomobject]@{ DisableUserInstalls = 1 } }
            function global:Get-OpenPathPolicyValueOwner { param($Key, $ValueName) [pscustomobject]@{ Owner = $script:ownerName } }
            function global:Get-OpenPathPolicyStoreOriginal { param($Key, $ValueName) $script:original }
            function global:Remove-ItemProperty { param($Path, $Name, [switch]$Force) $script:removedProps.Add("$Path|$Name") }
            function global:Write-Host { param($Object, $ForegroundColor) $script:hostLines.Add([string]$Object) }
            try {
                $script:OpenPathBrowserPolicyIssues = 0
                Remove-OpenPathUninstallWindowsInstallerHardeningValues
                $script:removedProps.Count | Should -Be 0
                $script:OpenPathBrowserPolicyIssues | Should -Be 1

                $script:ownerName = 'LocalGpo'
                $script:original = $null
                Remove-OpenPathUninstallWindowsInstallerHardeningValues
                $script:removedProps.Count | Should -Be 0
                $script:OpenPathBrowserPolicyIssues | Should -Be 2

                $script:original = [pscustomobject]@{ InPol = $false; Type = [uint32]0; Data = [byte[]]@() }
                Remove-OpenPathUninstallWindowsInstallerHardeningValues
                $script:removedProps.Count | Should -Be 1
                $script:OpenPathBrowserPolicyIssues | Should -Be 3
            }
            finally {
                Remove-Item Function:\Get-ItemProperty, Function:\Get-OpenPathPolicyValueOwner, Function:\Get-OpenPathPolicyStoreOriginal, Function:\Remove-ItemProperty, Function:\Write-Host -ErrorAction SilentlyContinue
                Remove-Variable -Name hostLines, ownerName, original, removedProps, OpenPathBrowserPolicyIssues -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "Uninstall SafeBoot fallback removes only allowlisted keys and retains refused entries" {
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            foreach ($fn in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OpenPathUninstallSafeBootKeys' }, $true)) {
                . ([scriptblock]::Create($fn.Extent.Text))
            }

            $script:sbKeys = @{ 'AppID' = 'Driver'; 'BFE' = 'Service'; 'CryptSvc' = 'Service' }
            $script:sbLedger = @('AppID', 'BFE', 'CryptSvc')
            $script:sbLedgerRemoved = $false
            $script:sbHostLines = [System.Collections.Generic.List[string]]::new()
            $ledgerPath = 'HKLM:\SOFTWARE\OpenPath\SafeBoot'
            $safeBootRoot = 'HKLM:\SYSTEM\CurrentControlSet\Control\SafeBoot\Network'
            function global:Test-Path {
                param([string]$LiteralPath)
                if ($LiteralPath -eq $ledgerPath) { return (-not $script:sbLedgerRemoved) }
                if ($LiteralPath -like "$safeBootRoot\*") {
                    return $script:sbKeys.ContainsKey($LiteralPath.Substring($safeBootRoot.Length + 1))
                }
                return $false
            }
            function global:Get-ItemProperty {
                param([string]$LiteralPath, [string]$ErrorAction)
                if ($LiteralPath -eq $ledgerPath) {
                    return [pscustomobject]@{ CreatedKeys = $script:sbLedger }
                }
                return $null
            }
            function global:Remove-Item {
                param([string]$LiteralPath, [switch]$Recurse, [switch]$Force, [string]$ErrorAction)
                if ($LiteralPath -eq $ledgerPath) {
                    $script:sbLedgerRemoved = $true
                    $script:sbLedger = @()
                }
                elseif ($LiteralPath -like "$safeBootRoot\*") {
                    $script:sbKeys.Remove($LiteralPath.Substring($safeBootRoot.Length + 1))
                }
            }
            function global:New-ItemProperty {
                param([string]$LiteralPath, [string]$Name, [object]$Value, [string]$PropertyType, [switch]$Force, [string]$ErrorAction)
                if ($LiteralPath -eq $ledgerPath -and $Name -eq 'CreatedKeys') {
                    $script:sbLedger = @($Value)
                }
            }
            function global:Write-Host {
                param([string]$Object, [string]$ForegroundColor)
                $script:sbHostLines.Add($Object)
            }
            try {
                Remove-OpenPathUninstallSafeBootKeys
                $script:sbKeys.ContainsKey('AppID') | Should -BeFalse
                $script:sbKeys.ContainsKey('BFE') | Should -BeTrue
                $script:sbKeys.ContainsKey('CryptSvc') | Should -BeTrue
                $script:sbLedgerRemoved | Should -BeFalse
                @($script:sbLedger) | Should -Be @('BFE', 'CryptSvc')
                @($script:sbHostLines | Where-Object { $_ -match 'non-allowlisted' }).Count | Should -Be 2

                $script:sbLedger = @()
                Remove-OpenPathUninstallSafeBootKeys
                $script:sbLedgerRemoved | Should -BeTrue
            }
            finally {
                Microsoft.PowerShell.Management\Remove-Item Function:\Test-Path, Function:\Get-ItemProperty, Function:\Remove-Item, Function:\New-ItemProperty, Function:\Write-Host -ErrorAction SilentlyContinue
                Remove-Variable -Name sbKeys, sbLedger, sbLedgerRemoved, sbHostLines -Scope Script -ErrorAction SilentlyContinue
            }
        }

        It "Uninstall asks Remove-BrowserPolicy for its outcome and hands it to the ledger cleanup" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1") -Raw
            $content | Should -Match '\$browserPolicyRemoval = Remove-BrowserPolicy -PassThru'
            $content | Should -Match 'Remove-OpenPathUninstallPolicyStoreLedger -BrowserPolicyRemoval \$browserPolicyRemoval'
        }

        It "Uninstall messages do not claim a registry fallback that does not happen" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1") -Raw
            $content | Should -Not -Match 'using direct registry removal'
            $content | Should -Match 'Browser policies removed with warnings'
        }

        It "Uninstall calls Remove-BrowserPolicy once and skips the direct Chromium key removal when the store is available" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1") -Raw
            $content | Should -Match "Get-Command -Name Remove-BrowserPolicy -ErrorAction SilentlyContinue"
            $content | Should -Match 'Remove-OpenPathFirefoxManagedExtension -EntryRemovedByStore:\$browserPolicyStoreAvailable'
            $content | Should -Match '(?s)\$browserPolicyRemovedViaStore = \$true'
            $content | Should -Match 'if \(-not \$browserPolicyRemovedViaStore\)'
        }
    }
}

Describe "Installer cleanup with two DNS engines" {
    BeforeAll {
        # Stubs with every parameter the code passes: on Linux these cmdlets do not exist.
        if (-not (Get-Command -Name Get-Service -CommandType Cmdlet -ErrorAction SilentlyContinue)) {
            function global:Get-Service { [CmdletBinding()] param([string[]]$Name, [string[]]$DisplayName) }
            function global:Stop-Service { [CmdletBinding()] param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
            function global:Start-Service { [CmdletBinding()] param([string[]]$Name) }
            function global:Get-CimInstance { [CmdletBinding()] param([Parameter(Position = 0)]$ClassName, $Filter) }
        }
        if (-not (Get-Command -Name Set-Service -CommandType Cmdlet -ErrorAction SilentlyContinue)) {
            function global:Set-Service { [CmdletBinding()] param([string]$Name, [string]$StartupType) }
        }
        if (-not (Get-Command -Name Get-DnsClientServerAddress -ErrorAction SilentlyContinue)) {
            function global:Get-DnsClientServerAddress { [CmdletBinding()] param() }
        }

        function script:New-DualEngineInstallRoot {
            $root = Join-Path $TestDrive ('dual-' + [guid]::NewGuid().ToString('N'))
            foreach ($relativePath in 'bin\openpathd.exe', 'data\dns-engine.json', 'data\openpathd-state.json', 'data\config.json', 'data\logs\openpath.log') {
                $path = Join-Path $root $relativePath
                New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
                Set-Content -LiteralPath $path -Value '{}' -Encoding ASCII
            }
            return $root
        }

        function script:New-FakeDnsService {
            param([string]$Status = 'Running', [string]$StartType = 'Automatic', [int]$ProcessId = 0, [string]$Process = '')
            if ($Process -and $Status -eq 'Running') { $script:live[$ProcessId] = $Process }
            return @{ Status = $Status; StartType = $StartType; ProcessId = $ProcessId }
        }
    }

    BeforeEach {
        . (Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1")
        function Write-InstallerWarning { param($Message) }
        function Write-InstallerVerbose { param($Message) }

        $script:events = [System.Collections.Generic.List[string]]::new()
        $script:services = @{}
        $script:live = @{}
        $script:scExit = 0
        $script:loopback = $false
        $script:root = New-DualEngineInstallRoot

        # The real cmdlets declare Name as string[].
        Mock Get-Service {
            $wanted = [string]$Name
            if ($DisplayName) { $wanted = @($script:services.Keys | Where-Object { $_ -like 'Acrylic*' }) | Select-Object -First 1 }
            if ($wanted -and $script:services.ContainsKey($wanted)) {
                $row = $script:services[$wanted]
                [pscustomobject]@{ Name = $wanted; Status = $row.Status; StartType = $row.StartType }
            }
        }
        Mock Stop-Service {
            $serviceName = [string]$Name
            $script:events.Add("stop:$serviceName nowait=$([bool]$NoWait)")
            if ($script:services.ContainsKey($serviceName)) {
                $script:services[$serviceName].Status = 'Stopped'
                $script:live.Remove($script:services[$serviceName].ProcessId)
            }
        }
        Mock Start-Service {
            $script:events.Add("start:$Name")
            $script:services[[string]$Name].Status = 'Running'
        }
        Mock Get-CimInstance {
            if ([string]$Filter -match "Name = '(.+)'") {
                $serviceName = $Matches[1]
                if ($script:services.ContainsKey($serviceName)) {
                    $row = $script:services[$serviceName]
                    [pscustomobject]@{ Name = $serviceName; ProcessId = $(if ($row.Status -eq 'Running') { $row.ProcessId } else { 0 }) }
                }
            }
        }
        Mock Invoke-OpenPathScDelete {
            $script:events.Add("delete:$ServiceName rootPresent=$(Test-Path (Join-Path $script:root 'bin\openpathd.exe'))")
            if ($script:scExit -eq 0) { $script:services.Remove($ServiceName) }
            [pscustomobject]@{ ExitCode = $script:scExit; Output = 'sc said so' }
        }
        Mock Get-Process {
            foreach ($processId in @($Id | Where-Object { $script:live.ContainsKey([int]$_) })) {
                [pscustomobject]@{ Id = [int]$processId; ProcessName = $script:live[[int]$processId] }
            }
        }
        Mock Stop-Process { foreach ($processId in $Id) { $script:live.Remove([int]$processId) } }
        Mock Wait-Process { }
        Mock Start-Sleep { }
        Mock Get-DnsClientServerAddress {
            [pscustomobject]@{ InterfaceIndex = 7; ServerAddresses = @($(if ($script:loopback) { '127.0.0.1' } else { '192.0.2.53' })) }
        }

        Mock Remove-OpenPathDecommissionRunner { }
        Mock Test-OpenPathExistingInstallation { $true }
        Mock Stop-OpenPathInstallerScheduledTasks { }
        Mock Restore-OpenPathInstallerDnsSettings { }
        Mock Remove-OpenPathInstallerFirewallRules { }
        Mock Remove-OpenPathInstallerAppLockerRules { }
        Mock Remove-OpenPathInstallerRestrictedGroup { }
        Mock Remove-OpenPathInstallerBrowserArtifacts { }
        Mock Invoke-OpenPathInstallerBrowserArtifactsCleanupWithOldModules { }
        Mock Remove-OpenPathInstallerDnsFailureArtifacts { }
        Mock Test-OpenPathRestrictedLocalGroupPresent { $false }
        Mock Get-OpenPathManagedAppLockerRuleCount { 0 }
        $script:OpenPathInstallerRollingBack = $false
        $script:OpenPathInstallRollbackResult = $null
    }

    Context "Reinstall" {
        It "Removes openpathd before the folder is emptied when <Case>" -ForEach @(
            @{ Case = 'openpathd is active and Acrylic is Disabled'; AcrylicStatus = 'Stopped'; AcrylicStartType = 'Disabled' },
            @{ Case = 'a switch was interrupted with both running'; AcrylicStatus = 'Running'; AcrylicStartType = 'Automatic' },
            @{ Case = 'Acrylic is not installed'; AcrylicStatus = ''; AcrylicStartType = '' }
        ) {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -ProcessId 4242 -Process 'openpathd'
            if ($AcrylicStatus) {
                $script:services['AcrylicDNSProxySvc'] = New-FakeDnsService -Status $AcrylicStatus -StartType $AcrylicStartType -ProcessId 77 -Process 'AcrylicService'
            }

            Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $script:root -KeepLogs -Confirm:$false | Should -BeTrue

            $script:services.ContainsKey('OpenPathAgentSvc') | Should -BeFalse
            $script:live.ContainsKey(4242) | Should -BeFalse
            @($script:events) | Should -Contain 'delete:OpenPathAgentSvc rootPresent=True'
            Test-Path (Join-Path $script:root 'bin') | Should -BeFalse
            Test-Path (Join-Path $script:root 'data\dns-engine.json') | Should -BeFalse
            Test-Path (Join-Path $script:root 'data\logs\openpath.log') | Should -BeTrue
            if ($AcrylicStatus) { $script:services['AcrylicDNSProxySvc'].Status | Should -Be 'Stopped' }
        }

        It "Stops the install and keeps the folder when openpathd cannot be deleted" {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -ProcessId 4242 -Process 'openpathd'
            $script:scExit = 5

            { Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $script:root -KeepLogs -Confirm:$false } |
                Should -Throw '*OpenPathAgentSvc*could not be removed*'

            $script:services.ContainsKey('OpenPathAgentSvc') | Should -BeTrue
            Test-Path (Join-Path $script:root 'bin\openpathd.exe') | Should -BeTrue
        }

        It "Keeps openpathd serving when an adapter still points at 127.0.0.1" {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -ProcessId 4242 -Process 'openpathd'
            $script:loopback = $true

            { Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $script:root -KeepLogs -Confirm:$false } |
                Should -Throw '*127.0.0.1*'

            $script:services['OpenPathAgentSvc'].Status | Should -Be 'Running'
            $script:events.Count | Should -Be 0
            Test-Path (Join-Path $script:root 'bin\openpathd.exe') | Should -BeTrue
        }

        It "Keeps Acrylic running when an adapter still points at 127.0.0.1" {
            $script:services['AcrylicDNSProxySvc'] = New-FakeDnsService -ProcessId 77 -Process 'AcrylicService'
            $script:loopback = $true

            Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $script:root -KeepLogs -Confirm:$false | Should -BeTrue

            $script:services['AcrylicDNSProxySvc'].Status | Should -Be 'Running'
        }

        It "Keeps the <Engine> engine running when the adapters cannot be read" -ForEach @(
            @{ Engine = 'openpathd'; Service = 'OpenPathAgentSvc' },
            @{ Engine = 'AcrylicService'; Service = 'AcrylicDNSProxySvc' }
        ) {
            $script:services[$Service] = New-FakeDnsService -ProcessId 4242 -Process $Engine
            $script:warnings = [System.Collections.Generic.List[string]]::new()
            function Write-InstallerWarning { param($Message) $script:warnings.Add([string]$Message) }
            Mock Get-DnsClientServerAddress { throw 'provider failed' }

            $cleanup = { Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $script:root -KeepLogs -Confirm:$false }
            if ($Engine -eq 'openpathd') { $cleanup | Should -Throw '*openpathd was left running*' } else { & $cleanup | Should -BeTrue }

            $script:services[$Service].Status | Should -Be 'Running'
            @($script:warnings | Where-Object { $_ -like '*provider failed*' }).Count | Should -Be 1
        }

        It "Stops Acrylic without waiting on it and calls no service deletion on a machine without openpathd" {
            $script:services['AcrylicDNSProxySvc'] = New-FakeDnsService -ProcessId 77 -Process 'AcrylicService'

            Invoke-OpenPathInstallerExistingInstallCleanup -OpenPathRoot $script:root -KeepLogs -Confirm:$false | Should -BeTrue

            @($script:events) | Should -Be @('stop:AcrylicDNSProxySvc nowait=True')
            Test-Path (Join-Path $script:root 'bin') | Should -BeFalse
        }

        It "Carries the prebuilt openpathd into the snapshot of a reinstall from the install folder" {
            $prebuilt = Join-Path $script:root 'agent\prebuilt'
            New-Item -ItemType Directory -Path $prebuilt -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $prebuilt 'openpathd.exe') -Value 'binary' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $prebuilt 'openpathd.prebuilt.json') -Value '{}' -Encoding ASCII

            $snapshot = Copy-OpenPathInstallerSourceForReinstall -ScriptDir $script:root -OpenPathRoot $script:root
            try {
                Test-Path (Join-Path $snapshot 'agent\prebuilt\openpathd.exe') | Should -BeTrue
                Test-Path (Join-Path $snapshot 'agent\prebuilt\openpathd.prebuilt.json') | Should -BeTrue
            }
            finally {
                Remove-Item -LiteralPath $snapshot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Failed install" {
        It "Removes openpathd and its record, and keeps the folder" {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -ProcessId 4242 -Process 'openpathd'
            $script:services['AcrylicDNSProxySvc'] = New-FakeDnsService -Status 'Stopped' -StartType 'Disabled'

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $result.Errors | Should -BeNullOrEmpty
            $script:services.ContainsKey('OpenPathAgentSvc') | Should -BeFalse
            $script:live.ContainsKey(4242) | Should -BeFalse
            Test-Path (Join-Path $script:root 'bin\openpathd.exe') | Should -BeTrue
            Test-Path (Join-Path $script:root 'data\dns-engine.json') | Should -BeFalse
            Test-Path (Join-Path $script:root 'data\openpathd-state.json') | Should -BeFalse
        }

        It "Removes a record left without its service" {
            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $result.Errors | Should -BeNullOrEmpty
            Test-Path (Join-Path $script:root 'data\dns-engine.json') | Should -BeFalse
        }

        It "Reports a service it could not delete and keeps its record" {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -ProcessId 4242 -Process 'openpathd'
            $script:scExit = 5

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            @($result.Errors | Where-Object { $_ -like 'agentService:*' }).Count | Should -Be 1
            Test-Path (Join-Path $script:root 'data\dns-engine.json') | Should -BeTrue
        }

        It "Leaves the <Engine> engine running when an adapter still points at 127.0.0.1" -ForEach @(
            @{ Engine = 'openpathd'; Active = 'OpenPathAgentSvc'; Other = 'AcrylicDNSProxySvc'; OtherStartType = 'Disabled' },
            @{ Engine = 'Acrylic'; Active = 'AcrylicDNSProxySvc'; Other = 'OpenPathAgentSvc'; OtherStartType = 'Manual' }
        ) {
            $script:services[$Active] = New-FakeDnsService -Status 'Stopped' -ProcessId 4242
            $script:services[$Other] = New-FakeDnsService -Status 'Stopped' -StartType $OtherStartType
            $script:loopback = $true

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $script:services[$Active].Status | Should -Be 'Running'
            $script:services[$Other].Status | Should -Be 'Stopped'
            @($script:events | Where-Object { $_ -like 'delete:*' -or $_ -like 'stop:*' }).Count | Should -Be 0
            Test-Path (Join-Path $script:root 'data\dns-engine.json') | Should -BeTrue
            @($result.Errors | Where-Object { $_ -like 'dns:*127.0.0.1*' }).Count | Should -Be 1
        }

        It "Leaves the engine alone when the adapters cannot be read" {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -ProcessId 4242 -Process 'openpathd'
            Mock Get-DnsClientServerAddress { throw 'the adapters cannot be read' }

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $script:services['OpenPathAgentSvc'].Status | Should -Be 'Running'
            @($script:events | Where-Object { $_ -like 'delete:*' -or $_ -like 'stop:*' }).Count | Should -Be 0
            @($result.Errors | Where-Object { $_ -like 'dns:*cannot be read*' }).Count | Should -Be 1
        }

        It "Enables a disabled Acrylic when an adapter needs an engine and <Case>" -ForEach @(
            @{ Case = 'neither engine starts at boot'; AgentStartType = 'Manual'; AgentBroken = $false; Expected = 'AcrylicDNSProxySvc' },
            @{ Case = 'openpathd cannot start'; AgentStartType = 'Automatic'; AgentBroken = $true; Expected = 'AcrylicDNSProxySvc' }
        ) {
            $script:services['OpenPathAgentSvc'] = New-FakeDnsService -Status 'Stopped' -StartType $AgentStartType
            $script:services['AcrylicDNSProxySvc'] = New-FakeDnsService -Status 'Stopped' -StartType 'Disabled'
            $script:loopback = $true
            $script:agentBroken = $AgentBroken
            Mock Start-Service {
                if ($Name -eq 'OpenPathAgentSvc' -and $script:agentBroken) { throw 'the service did not start' }
                if ($script:services[[string]$Name].StartType -eq 'Disabled') { throw 'the service is disabled' }
                $script:services[[string]$Name].Status = 'Running'
            }
            Mock Set-Service { $script:services[$Name].StartType = [string]$StartupType }

            Invoke-OpenPathInstallRollback -OpenPathRoot $script:root | Out-Null

            $script:services[$Expected].Status | Should -Be 'Running'
            $script:services[$Expected].StartType | Should -Be 'Automatic'
        }

        It "Reports DnsRestored=true with no retry when neither loopback DNS nor OpenPath firewall rules remain" {
            Mock Test-OpenPathInstallerFirewallRulesPresent { $false }

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $result.DnsRestored | Should -BeTrue
            $result.DnsRestoreRetryAttempted | Should -BeFalse
            $result.Success | Should -BeTrue
            Should -Invoke Restore-OpenPathInstallerDnsSettings -Times 1 -Exactly
            Should -Invoke Remove-OpenPathInstallerFirewallRules -Times 1 -Exactly
        }

        It "Retries DNS restore once and logs it when loopback DNS remains after the first pass" {
            $script:loopbackChecks = 0
            Mock Test-OpenPathDnsLoopbackResolverPresent {
                $script:loopbackChecks++
                return ($script:loopbackChecks -eq 1)
            }
            Mock Test-OpenPathInstallerFirewallRulesPresent { $false }

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $result.DnsRestoreRetryAttempted | Should -BeTrue
            $result.DnsRestored | Should -BeTrue
            $result.Success | Should -BeTrue
            Should -Invoke Restore-OpenPathInstallerDnsSettings -Times 2 -Exactly
            Get-Content -LiteralPath (Join-Path $script:root 'data\logs\openpath.log') -Raw |
                Should -Match 'retrying DNS/firewall restore once'
        }

        It "Retries firewall removal once and logs it when OpenPath firewall rules remain after the first pass" {
            $script:fwChecks = 0
            Mock Test-OpenPathDnsLoopbackResolverPresent { $false }
            Mock Test-OpenPathInstallerFirewallRulesPresent {
                $script:fwChecks++
                return ($script:fwChecks -eq 1)
            }

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $result.DnsRestoreRetryAttempted | Should -BeTrue
            $result.DnsRestored | Should -BeTrue
            $result.Success | Should -BeTrue
            Should -Invoke Remove-OpenPathInstallerFirewallRules -Times 2 -Exactly
            Get-Content -LiteralPath (Join-Path $script:root 'data\logs\openpath.log') -Raw |
                Should -Match 'firewall-rules'
        }

        It "Reports DnsRestored=false and records a firewall error when OpenPath rules still remain after retry" {
            Mock Test-OpenPathDnsLoopbackResolverPresent { $false }
            Mock Test-OpenPathInstallerFirewallRulesPresent { $true }

            $result = Invoke-OpenPathInstallRollback -OpenPathRoot $script:root

            $result.DnsRestoreRetryAttempted | Should -BeTrue
            $result.DnsRestored | Should -BeFalse
            $result.Success | Should -BeFalse
            $result.VerifiedNonOperational | Should -BeFalse
            @($result.Errors | Where-Object { $_ -like 'firewall:*' }).Count | Should -Be 1
            Should -Invoke Remove-OpenPathInstallerFirewallRules -Times 2 -Exactly
        }

        It "Asks the registry whether OpenPath rules remain when the firewall provider fails: <Case>" -ForEach @(
            @{ Case = 'no OpenPath rule'; Rules = @('v2.30|Action=Allow|Active=TRUE|Dir=In|Name=Other-DNS-Rule|'); Expected = $false },
            @{ Case = 'a DNS rule'; Rules = @('v2.30|Action=Block|Active=TRUE|Dir=Out|Name=OpenPath-DNS-Block-DoH|'); Expected = $true },
            @{ Case = 'a virtual machine rule'; Rules = @('v2.30|Action=Block|Active=TRUE|Dir=Out|Name=OpenPath-VM-Block-VM-1|'); Expected = $true },
            @{ Case = 'unreadable registry'; Rules = $null; Expected = $true }
        ) {
            function Get-NetFirewallRule {
                [CmdletBinding()]
                param([string]$DisplayName)
                throw "A general error occurred that is not covered by a more specific error code. ($DisplayName)"
            }
            $script:firewallRegistryRules = $Rules
            Mock Get-Item -ParameterFilter { "$LiteralPath" -like '*FirewallPolicy*' } {
                if ($null -eq $script:firewallRegistryRules) { throw 'the registry cannot be read' }
                $key = [pscustomobject]@{ Values = @($script:firewallRegistryRules) }
                $key | Add-Member -MemberType ScriptMethod -Name GetValueNames -Value { 0..($this.Values.Count - 1) | ForEach-Object { "$_" } }
                $key | Add-Member -MemberType ScriptMethod -Name GetValue -Value { param($name) $this.Values[[int]$name] }
                return $key
            }

            Test-OpenPathInstallerFirewallRulesPresent | Should -Be $Expected
        }

        It "Reports no AppLocker error on Home without cmdlets, while Pro without cmdlets records applocker error" {
            $noModuleRoot = Join-Path $TestDrive ('no-module-root-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $noModuleRoot 'data\logs') -Force | Out-Null
            $noModuleCleanup = Join-Path $noModuleRoot 'pkg'
            foreach ($folder in @('install', 'internal')) {
                $target = Join-Path $noModuleCleanup "lib\$folder"
                New-Item -ItemType Directory -Path $target -Force | Out-Null
                Copy-Item -Path (Join-Path $PSScriptRoot "..\lib\$folder\*.ps1") -Destination $target -Force
            }
            $rollbackScript = @"
. '$noModuleCleanup\lib\install\Installer.Cleanup.ps1'
function global:Get-Command {
    [CmdletBinding()]
    param([Parameter(Position=0)][string[]]`$Name, [string]`$CommandType, [string]`$Module)
    if (@(`$Name) -contains 'Get-AppLockerPolicy') { return `$null }
    Microsoft.PowerShell.Core\Get-Command @PSBoundParameters
}
function global:Stop-OpenPathInstallerScheduledTasks { }
function global:Restore-OpenPathInstallerDnsSettings { }
function global:Remove-OpenPathInstallerFirewallRules { }
function global:Restore-OpenPathVmInternet { param(`$OpenPathRoot) }
function global:Remove-OpenPathInstallerRestrictedGroup { }
function global:Remove-OpenPathInstallerBrowserArtifacts { }
function global:Stop-OpenPathInstallerAcrylicService { param([switch]`$KeepAcrylic) }
function global:Remove-OpenPathInstallerAgentService { }
function global:Remove-OpenPathDnsEngineRecord { param(`$OpenPathRoot) }
function global:Remove-OpenPathInstallerDnsFailureArtifacts { param(`$OpenPathRoot) }
function global:Test-OpenPathDnsLoopbackResolverPresent { `$false }
function global:Test-OpenPathInstallerFirewallRulesPresent { `$false }
function global:Test-OpenPathRestrictedLocalGroupPresent { `$false }
function global:Test-OpenPathWindowsHomeEdition { `$true }
`$script:OpenPathInstallerRollingBack = `$false
`$homeRes = Invoke-OpenPathInstallRollback -OpenPathRoot '$noModuleRoot'
function global:Test-OpenPathWindowsHomeEdition { `$false }
`$script:OpenPathInstallerRollingBack = `$false
`$proRes = Invoke-OpenPathInstallRollback -OpenPathRoot '$noModuleRoot'
[pscustomobject]@{ Home = `$homeRes; Pro = `$proRes } | ConvertTo-Json -Depth 5 -Compress
"@
            $rollbackScriptPath = Join-Path $TestDrive ('rollback-no-modules-' + [guid]::NewGuid().ToString('N') + '.ps1')
            Set-Content -LiteralPath $rollbackScriptPath -Value $rollbackScript -Encoding UTF8
            $hostExe = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
            $resultJson = (& $hostExe -NoProfile -File $rollbackScriptPath | ConvertFrom-Json)

            $resultJson.Home.Success | Should -BeTrue
            $resultJson.Home.VerifiedNonOperational | Should -BeTrue
            @($resultJson.Home.Errors | Where-Object { $_ -like 'applocker*' }).Count | Should -Be 0
            $resultJson.Pro.Success | Should -BeFalse
            @($resultJson.Pro.Errors | Where-Object { $_ -like 'applocker:*' }).Count | Should -Be 1
            Remove-Item -LiteralPath $rollbackScriptPath -Force -ErrorAction SilentlyContinue
        }
    }
}
