Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Cleanup leaves" {
    BeforeAll {
        $script:WindowsRoot = Join-Path $PSScriptRoot ".."
        $script:InternalLibPath = Join-Path (Join-Path $script:WindowsRoot "lib") "internal"
        $script:LeafProcessesPath = Join-Path $script:InternalLibPath "Cleanup.ProcessesAndTasks.ps1"
        $script:LeafAppControlPath = Join-Path $script:InternalLibPath "Cleanup.AppControl.ps1"
        $script:LeafArtifactsPath = Join-Path $script:InternalLibPath "Cleanup.Artifacts.ps1"
        $script:LeafPaths = @(
            $script:LeafProcessesPath,
            $script:LeafAppControlPath,
            $script:LeafArtifactsPath
        )

        . $script:LeafProcessesPath
        . $script:LeafAppControlPath
        . $script:LeafArtifactsPath
    }

    Context "Structure" {
        It "Keeps every cleanup leaf ASCII-only, dependency-free and logging-free" {
            foreach ($leafPath in @($script:LeafPaths)) {
                $bytes = [System.IO.File]::ReadAllBytes($leafPath)
                @($bytes | Where-Object { $_ -gt 127 }).Count | Should -Be 0 -Because "$leafPath must stay ASCII-only"
                if ($bytes.Length -ge 3) {
                    (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) |
                        Should -BeFalse -Because "$leafPath must not have a UTF-8 BOM"
                }

                $text = [System.IO.File]::ReadAllText($leafPath)
                $text | Should -Not -Match 'Write-OpenPathLog'
                $text | Should -Not -Match 'Write-InstallerWarning'
                $text | Should -Not -Match 'Write-Host'
                $text | Should -Not -Match '(?m)^\s*\.\s+'
            }

            foreach ($leafPath in @($script:LeafProcessesPath, $script:LeafArtifactsPath)) {
                $text = Get-Content -LiteralPath $leafPath -Raw
                $text | Should -Not -Match 'Import-Module'
            }
            $appControlText = Get-Content -LiteralPath $script:LeafAppControlPath -Raw
            ([regex]::Matches($appControlText, 'Import-Module')).Count | Should -Be 1
            $appControlText | Should -Match 'Import-Module \$modulePath -Force -Global -ErrorAction Stop'
        }

        It "Defines every OpenPath command it calls" {
            $externalCommands = @{
                'Cleanup.ProcessesAndTasks.ps1' = @()
                'Cleanup.AppControl.ps1'        = @('Remove-OpenPathNonAdminAppControl', 'Test-OpenPathAppControlMdmPolicyPresent', 'Remove-OpenPathWindowsInstallerPolicy', 'Remove-OpenPathSafeBootAppControl')
                'Cleanup.Artifacts.ps1'         = @('Remove-OpenPathFirefoxMachineExtensionPolicy')
            }
            foreach ($leafPath in @($script:LeafPaths)) {
                $leafName = Split-Path $leafPath -Leaf
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($leafPath, [ref]$null, [ref]$null)
                $defined = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
                        ForEach-Object { $_.Name })
                $called = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) |
                        ForEach-Object { $_.GetCommandName() } |
                        Where-Object { $_ -and $_ -match '-OpenPath' } |
                        Sort-Object -Unique)

                $called.Count | Should -BeGreaterThan 0
                foreach ($name in $called) {
                    if ($defined -contains $name) { continue }
                    if (@($externalCommands[$leafName]) -contains $name) { continue }
                    $name | Should -BeIn $defined -Because "$leafName calls $name"
                }
            }
        }

        It "Registers the three cleanup leaves in the integrity critical-file list" {
            $integrityPath = Join-Path $script:InternalLibPath "Common.Integrity.ps1"
            $integrityText = Get-Content -LiteralPath $integrityPath -Raw
            foreach ($leafName in @('Cleanup.ProcessesAndTasks.ps1', 'Cleanup.AppControl.ps1', 'Cleanup.Artifacts.ps1')) {
                $needle = "\lib\internal\$leafName"
                $integrityText | Should -Match ([regex]::Escape($needle))
            }
        }
    }

    Context "Processes and tasks leaf" {
        BeforeAll {
            if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                New-Item -Path "Function:\global:Get-CimInstance" -Value { param($ClassName, $ErrorAction) } -Force | Out-Null
                $script:CreatedCimStub = $true
            }
            else {
                $script:CreatedCimStub = $false
            }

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

        AfterAll {
            if ($script:CreatedCimStub) {
                Remove-Item -Path "Function:\global:Get-CimInstance" -ErrorAction SilentlyContinue
            }
        }

        BeforeEach {
            $ErrorActionPreference = 'Stop'
            $script:stoppedIds = [System.Collections.Generic.List[int]]::new()
            $script:cimProcesses = @()
            $script:liveProcesses = @(
                (New-TestProcess -Id 900001 -Path 'C:\OpenPath\bin\exiting.exe' -ReadsBeforeExit 1),
                (New-TestProcess -Id 900002 -Path 'c:\openpath\bin\running.exe'),
                (New-TestProcess -Id 900003 -Path 'C:\Windows\System32\notepad.exe'),
                (New-TestProcess -Id 900004 -Path $null)
            )
            Mock Get-Process { $script:liveProcesses | Where-Object { $script:stoppedIds -notcontains $_.Id } }
            Mock Get-CimInstance { $script:cimProcesses }
            Mock Stop-Process { foreach ($processId in $Id) { $script:stoppedIds.Add([int]$processId) } }
            Mock Wait-Process { }
        }

        It "Walks the ancestor chain and stops on a cycle or unknown parent" {
            $processes = @(
                [PSCustomObject]@{ ProcessId = 500; ParentProcessId = 400 },
                [PSCustomObject]@{ ProcessId = 400; ParentProcessId = 300 },
                [PSCustomObject]@{ ProcessId = 300; ParentProcessId = 0 },
                [PSCustomObject]@{ ProcessId = 700; ParentProcessId = 300 }
            )
            $ids = @(Get-OpenPathAncestorProcessIds -ProcessId 500 -Processes $processes)
            $ids | Should -Be @(500, 400, 300)
            $ids | Should -Not -Contain 700

            $cycle = @(
                [PSCustomObject]@{ ProcessId = 10; ParentProcessId = 20 },
                [PSCustomObject]@{ ProcessId = 20; ParentProcessId = 10 }
            )
            @(Get-OpenPathAncestorProcessIds -ProcessId 10 -Processes $cycle) | Should -Be @(10, 20)
            @(Get-OpenPathAncestorProcessIds -ProcessId 42 -Processes @()) | Should -Be @(42)
        }

        It "Does not abort when a process exits while its path is inspected" {
            { Stop-OpenPathRootedProcesses -OpenPathRoot 'C:\OpenPath' -MaxRounds 1 -SkipWait } | Should -Not -Throw

            $script:stoppedIds | Should -Contain 900002
            $script:stoppedIds | Should -Not -Contain 900003
            $script:stoppedIds | Should -Not -Contain 900004
        }

        It "Excludes this process and its ancestors from both process scans" {
            $parentId = 424242
            $script:cimProcesses = @(
                [PSCustomObject]@{ ProcessId = $PID; ParentProcessId = $parentId; CommandLine = 'powershell -File C:\OpenPath\script.ps1' },
                [PSCustomObject]@{ ProcessId = $parentId; ParentProcessId = 0; CommandLine = 'cmd /c C:\OpenPath\wrapper.cmd' },
                [PSCustomObject]@{ ProcessId = 555; ParentProcessId = 0; CommandLine = 'C:\OpenPath\bin\agent.exe' }
            )
            $script:liveProcesses = @(
                [PSCustomObject]@{ Id = $parentId; Path = 'C:\OpenPath\parent.exe' },
                [PSCustomObject]@{ Id = 555; Path = 'C:\OpenPath\agent.exe' }
            )

            $result = Stop-OpenPathRootedProcesses -OpenPathRoot 'C:\OpenPath' -MaxRounds 1 -SkipWait

            $result.StoppedIds | Should -Contain 555
            $result.StoppedIds | Should -Not -Contain $PID
            $result.StoppedIds | Should -Not -Contain $parentId
        }

        It "Waits for stopped processes to exit and reports when they persist" {
            $result = Stop-OpenPathRootedProcesses -OpenPathRoot 'C:\OpenPath' -MaxRounds 2
            $result.Rounds | Should -Be 1
            $result.StillRunning | Should -BeFalse
            Should -Invoke Wait-Process -Times 1 -Exactly -ParameterFilter { @($Id) -contains 900001 -or @($Id) -contains 900002 }
        }

        It "Skips Wait-Process with -SkipWait and reports StillRunning after MaxRounds" {
            Mock Get-Process { $script:liveProcesses }

            $result = Stop-OpenPathRootedProcesses -OpenPathRoot 'C:\OpenPath' -MaxRounds 2 -SkipWait

            $result.Rounds | Should -Be 2
            $result.StillRunning | Should -BeTrue
            Should -Invoke Wait-Process -Times 0 -Exactly
        }

        It "Stops scheduled tasks and respects Continue vs Stop without touching decommission tasks" {
            if (-not (Get-Command -Name Get-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Get-ScheduledTask { param($TaskName, $ErrorAction) } }
            if (-not (Get-Command -Name Stop-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Stop-ScheduledTask { param($TaskName, $TaskPath, $ErrorAction) } }
            if (-not (Get-Command -Name Unregister-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Unregister-ScheduledTask { param($TaskName, $TaskPath, [switch]$Confirm, $ErrorAction) } }

            $script:taskList = @(
                [PSCustomObject]@{ TaskName = 'OpenPath-Update'; TaskPath = '\' },
                [PSCustomObject]@{ TaskName = 'OpenPath-Watchdog'; TaskPath = '\OpenPath\' },
                [PSCustomObject]@{ TaskName = 'OpenPathDecommission'; TaskPath = '\' },
                [PSCustomObject]@{ TaskName = 'OpenPathDecommissionCleanup'; TaskPath = '\' }
            )
            $script:taskStopped = [System.Collections.Generic.List[string]]::new()
            $script:taskUnregistered = [System.Collections.Generic.List[string]]::new()
            $script:failedTask = 'OpenPath-Update'
            Mock Get-ScheduledTask { $script:taskList | Where-Object { $_.TaskName -like $TaskName } }
            Mock Stop-ScheduledTask { $script:taskStopped.Add([string]$TaskName) }
            Mock Unregister-ScheduledTask {
                param($TaskName, $TaskPath, [switch]$Confirm)
                if ([string]$TaskName -eq $script:failedTask) { throw 'task locked' }
                $script:taskUnregistered.Add([string]$TaskName)
            }

            try {
                $continueResult = Remove-OpenPathAgentScheduledTasks -OnUnregisterError Continue
                $continueResult.Errors.Count | Should -Be 1
                $continueResult.Errors[0] | Should -Match 'task locked'
                @($continueResult.StoppedNames) | Should -Contain 'OpenPath-Update'
                @($continueResult.StoppedNames) | Should -Contain 'OpenPath-Watchdog'
                @($continueResult.UnregisteredNames) | Should -Be @('OpenPath-Watchdog')

                $script:taskStopped.Clear()
                $script:taskUnregistered.Clear()
                $stopResult = Remove-OpenPathAgentScheduledTasks -OnUnregisterError Stop
                $stopResult.Errors.Count | Should -Be 1
                @($stopResult.StoppedNames) | Should -Be @('OpenPath-Update')
                @($stopResult.UnregisteredNames).Count | Should -Be 0
                $script:taskStopped | Should -Not -Contain 'OpenPathDecommission'
                $script:taskUnregistered | Should -Not -Contain 'OpenPathDecommission'
                $script:taskStopped | Should -Not -Contain 'OpenPathDecommissionCleanup'
            }
            finally {
                foreach ($name in @('Get-ScheduledTask', 'Stop-ScheduledTask', 'Unregister-ScheduledTask')) {
                    Remove-Item -Path "Function:\$name" -ErrorAction SilentlyContinue
                }
            }
        }
    }

    Context "AppControl leaf" {
        BeforeAll {
            $script:CreatedLocalGroupStubs = @()
            foreach ($commandName in @('Get-LocalGroup', 'Remove-LocalGroup')) {
                if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
                    New-Item -Path "Function:\global:$commandName" -Value { param($Name, $ErrorAction) } -Force | Out-Null
                    $script:CreatedLocalGroupStubs += $commandName
                }
            }
        }

        AfterAll {
            foreach ($commandName in @($script:CreatedLocalGroupStubs)) {
                Remove-Item -Path "Function:\global:$commandName" -ErrorAction SilentlyContinue
            }
        }

        It "Counts managed AppLocker rules and handles empty, null and malformed XML" {
            $policy = @'
<AppLockerPolicy Version="1">
  <RuleCollection Type="Exe">
    <FilePathRule Id="1" Name="OpenPath non-admin app control - allow" />
    <FilePathRule Id="2" Name="Vendor allow rule" />
    <FilePublisherRule Id="3" Name="OpenPath non-admin app control - deny" />
  </RuleCollection>
</AppLockerPolicy>
'@
            Get-OpenPathManagedAppLockerRuleCount -PolicyXml $policy | Should -Be 2
            Get-OpenPathManagedAppLockerRuleCount -PolicyXml '<AppLockerPolicy Version="1" />' | Should -Be 0
            Get-OpenPathManagedAppLockerRuleCount -PolicyXml '' | Should -Be 0
            Get-OpenPathManagedAppLockerRuleCount -PolicyXml $null | Should -Be 0
            { Get-OpenPathManagedAppLockerRuleCount -PolicyXml '<not-xml' } |
                Should -Throw '*Unable to inspect local AppLocker policy; manual recovery is required.*'
        }

        It "Returns -1 or throws when the AppLocker cmdlet is unavailable on non-Home Windows" {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-AppLockerPolicy' }
            Mock Test-OpenPathWindowsHomeEdition { $false }

            Get-OpenPathManagedAppLockerRuleCount | Should -Be -1
            { Get-OpenPathManagedAppLockerRuleCount -WhenCmdletUnavailable Throw } |
                Should -Throw '*AppLocker policy cmdlet is unavailable; manual recovery is required.*'
        }

        It "Detects Windows Home editions by EditionID prefix" {
            Test-OpenPathWindowsHomeEdition -EditionId 'Core' | Should -BeTrue
            Test-OpenPathWindowsHomeEdition -EditionId 'CoreSingleLanguage' | Should -BeTrue
            Test-OpenPathWindowsHomeEdition -EditionId 'CoreCountrySpecific' | Should -BeTrue
            Test-OpenPathWindowsHomeEdition -EditionId 'Professional' | Should -BeFalse
            Test-OpenPathWindowsHomeEdition -EditionId 'Enterprise' | Should -BeFalse
            Test-OpenPathWindowsHomeEdition -EditionId 'Education' | Should -BeFalse
            Test-OpenPathWindowsHomeEdition -EditionId '' | Should -BeFalse
        }

        It "Returns 0 rules without throwing on Windows Home when the AppLocker cmdlet is unavailable" {
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-AppLockerPolicy' }
            Mock Test-OpenPathWindowsHomeEdition { $true }

            Get-OpenPathManagedAppLockerRuleCount | Should -Be 0
            Get-OpenPathManagedAppLockerRuleCount -WhenCmdletUnavailable Throw | Should -Be 0
        }

        It "Allows fallback removal to skip on Home without cmdlets, while Pro with staged AppControl.psm1 still throws" {
            $root = Join-Path $TestDrive ('ac-edition-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $modulePath = Join-Path $root 'AppControl.psm1'
            Set-Content -LiteralPath $modulePath -Encoding ASCII -Value @'
function Test-OpenPathAppControlMdmPolicyPresent {
    param([string]$OpenPathRoot)
    return $false
}
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    return $true
}
Export-ModuleMember -Function Test-OpenPathAppControlMdmPolicyPresent, Remove-OpenPathNonAdminAppControl
'@
            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-AppLockerPolicy' }
            try {
                Mock Test-OpenPathWindowsHomeEdition { $true }
                $homeResult = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -ModuleCandidatePaths @($modulePath) -WhenCmdletUnavailable Throw
                $homeResult.RuleCount | Should -Be 0
                $homeResult.Skipped | Should -BeTrue
                $homeResult.Removed | Should -BeFalse

                Mock Test-OpenPathWindowsHomeEdition { $false }
                { Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -ModuleCandidatePaths @($modulePath) -WhenCmdletUnavailable Throw } |
                    Should -Throw '*AppLocker policy cmdlet is unavailable; manual recovery is required.*'
                { Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -WhenCmdletUnavailable Throw } |
                    Should -Throw '*AppLocker policy cmdlet is unavailable; manual recovery is required.*'
            }
            finally {
                Remove-Module -Name AppControl -Force -ErrorAction SilentlyContinue
                Remove-Item Function:\Remove-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathAppControlMdmPolicyPresent -ErrorAction SilentlyContinue
            }
        }

        It "Throws manual recovery guidance when the AppLocker query fails" {
            function global:Get-AppLockerPolicy {
                [CmdletBinding()] param([switch]$Local, [switch]$Xml)
                throw 'query failed'
            }
            try {
                { Get-OpenPathManagedAppLockerRuleCount } |
                    Should -Throw '*Unable to inspect local AppLocker policy; manual recovery is required.*'
            }
            finally {
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
            }
        }

        It "Skips the fallback removal when no managed rules exist" {
            $root = Join-Path $TestDrive ('ac-skip-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            function global:Get-AppLockerPolicy {
                [CmdletBinding()] param([switch]$Local, [switch]$Xml)
                '<AppLockerPolicy Version="1" />'
            }
            try {
                $result = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -WhenCmdletUnavailable Throw
                $result.RuleCount | Should -Be 0
                $result.Skipped | Should -BeTrue
                $result.Removed | Should -BeFalse
            }
            finally {
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
            }
        }

        It "Invokes Remove-OpenPathWindowsInstallerPolicy when exported by the loaded AppControl module" {
            $root = Join-Path $TestDrive ('ac-msi-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
            $modulePath = Join-Path $root 'lib\AppControl.psm1'
            Set-Content -LiteralPath $modulePath -Encoding ASCII -Value @'
function Remove-OpenPathWindowsInstallerPolicy {
    $global:openPathMsiCleanupCalled = $true
    return [PSCustomObject]@{ Complete = $true; Removed = $true; Restored = $false; Skipped = @(); FailureCodes = @() }
}
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    return $true
}
Export-ModuleMember -Function Remove-OpenPathWindowsInstallerPolicy, Remove-OpenPathNonAdminAppControl
'@
            function global:Get-AppLockerPolicy {
                [CmdletBinding()] param([switch]$Local, [switch]$Xml)
                '<AppLockerPolicy Version="1" />'
            }
            $global:openPathMsiCleanupCalled = $false
            try {
                $result = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -ModuleCandidatePaths @($modulePath) -WhenCmdletUnavailable ReturnMinusOne
                $global:openPathMsiCleanupCalled | Should -BeTrue
                $result.Skipped | Should -BeTrue
            }
            finally {
                Remove-Module AppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Variable -Name openPathMsiCleanupCalled -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Invokes Remove-OpenPathSafeBootAppControl when exported by the loaded AppControl module" {
            $root = Join-Path $TestDrive ('ac-sb-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
            $modulePath = Join-Path $root 'lib\AppControl.psm1'
            Set-Content -LiteralPath $modulePath -Encoding ASCII -Value @'
function Remove-OpenPathSafeBootAppControl {
    $global:openPathSafeBootCleanupCalled = $true
    return [PSCustomObject]@{ Complete = $true; RemovedKeys = @('AppID'); SkippedKeys = @(); RefusedKeys = @(); RetainedKeys = @(); FailureCodes = @() }
}
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    return $true
}
Export-ModuleMember -Function Remove-OpenPathSafeBootAppControl, Remove-OpenPathNonAdminAppControl
'@
            function global:Get-AppLockerPolicy {
                [CmdletBinding()] param([switch]$Local, [switch]$Xml)
                '<AppLockerPolicy Version="1" />'
            }
            $global:openPathSafeBootCleanupCalled = $false
            try {
                $result = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -ModuleCandidatePaths @($modulePath) -WhenCmdletUnavailable ReturnMinusOne
                $global:openPathSafeBootCleanupCalled | Should -BeTrue
                $result.Skipped | Should -BeTrue
            }
            finally {
                Remove-Module AppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Variable -Name openPathSafeBootCleanupCalled -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Fails closed when the AppControl owner module is missing" {
            $root = Join-Path $TestDrive ('ac-missing-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            function global:Get-AppLockerPolicy {
                [CmdletBinding()] param([switch]$Local, [switch]$Xml)
                '<AppLockerPolicy Version="1"><RuleCollection Type="Exe"><FilePathRule Id="1" Name="OpenPath non-admin app control - deny" /></RuleCollection></AppLockerPolicy>'
            }
            try {
                { Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -WhenCmdletUnavailable Throw } |
                    Should -Throw '*AppControl owner module is unavailable; manual recovery is required.*'
            }
            finally {
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
            }
        }

        It "Uses the first existing module candidate and fails when removal does not verify" {
            $runnerModule = Join-Path $TestDrive ('ac-runner-' + [guid]::NewGuid().ToString('N'))
            $rootModule = Join-Path $TestDrive ('ac-root-' + [guid]::NewGuid().ToString('N'))
            $failingModule = Join-Path $TestDrive ('ac-fail-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $runnerModule, $rootModule, $failingModule -Force | Out-Null
            $runnerPath = Join-Path $runnerModule 'AppControl.psm1'
            $rootPath = Join-Path $rootModule 'AppControl.psm1'
            $failingPath = Join-Path $failingModule 'AppControl.psm1'
            Set-Content -LiteralPath $runnerPath -Encoding ASCII -Value @'
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    $global:openPathAppControlOwner = 'runner'
    return $true
}
Export-ModuleMember -Function Remove-OpenPathNonAdminAppControl
'@
            Set-Content -LiteralPath $rootPath -Encoding ASCII -Value @'
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    $global:openPathAppControlOwner = 'root'
    return $true
}
Export-ModuleMember -Function Remove-OpenPathNonAdminAppControl
'@
            Set-Content -LiteralPath $failingPath -Encoding ASCII -Value @'
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    $global:openPathAppControlOwner = 'failing'
    return $false
}
Export-ModuleMember -Function Remove-OpenPathNonAdminAppControl
'@
            function global:Get-AppLockerPolicy {
                [CmdletBinding()] param([switch]$Local, [switch]$Xml)
                '<AppLockerPolicy Version="1"><RuleCollection Type="Exe"><FilePathRule Id="1" Name="OpenPath non-admin app control - deny" /></RuleCollection></AppLockerPolicy>'
            }
            try {
                $global:openPathAppControlOwner = ''
                $result = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $rootModule -ModuleCandidatePaths @($runnerPath, $rootPath) -WhenCmdletUnavailable Throw
                $result.RuleCount | Should -Be 1
                $result.Removed | Should -BeTrue
                $result.Skipped | Should -BeFalse
                $global:openPathAppControlOwner | Should -Be 'runner'

                Remove-Module -Name AppControl -Force -ErrorAction SilentlyContinue
                Remove-Item Function:\Remove-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                { Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $failingModule -ModuleCandidatePaths @($failingPath) -WhenCmdletUnavailable Throw } |
                    Should -Throw '*Central AppControl removal did not verify; manual recovery is required.*'
            }
            finally {
                Remove-Module -Name AppControl -Force -ErrorAction SilentlyContinue
                Remove-Item Function:\Remove-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
                Remove-Variable -Name openPathAppControlOwner -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "Removes the restricted local group when present and captures errors" {
            $script:removedGroupName = ''
            Mock Get-LocalGroup { param($Name, $ErrorAction) [PSCustomObject]@{ Name = [string]$Name } }
            Mock Remove-LocalGroup { param($Name, $ErrorAction) $script:removedGroupName = [string]$Name }

            $result = Remove-OpenPathRestrictedLocalGroup
            $result.Existed | Should -BeTrue
            $result.Removed | Should -BeTrue
            $result.Error | Should -BeNullOrEmpty
            $script:removedGroupName | Should -Be 'OpenPath-Restricted'

            Mock Remove-LocalGroup { param($Name, $ErrorAction) throw 'group locked' }
            $failed = Remove-OpenPathRestrictedLocalGroup
            $failed.Existed | Should -BeTrue
            $failed.Removed | Should -BeFalse
            $failed.Error | Should -Match 'group locked'
        }

        It "Is a no-op when the restricted local group is absent or unavailable" {
            Mock Get-LocalGroup { param($Name, $ErrorAction) $null }
            Mock Remove-LocalGroup { param($Name, $ErrorAction) throw 'must not run' }

            $absent = Remove-OpenPathRestrictedLocalGroup
            $absent.Existed | Should -BeFalse
            $absent.Removed | Should -BeFalse
            $absent.Error | Should -BeNullOrEmpty
            Test-OpenPathRestrictedLocalGroupPresent | Should -BeFalse

            Mock Get-Command { $null } -ParameterFilter { $Name -eq 'Get-LocalGroup' }
            Test-OpenPathRestrictedLocalGroupPresent | Should -BeFalse
        }

        It "Reports restricted local group presence safely" {
            $script:groupPresent = $true
            Mock Get-LocalGroup { param($Name, $ErrorAction) if ($script:groupPresent) { [PSCustomObject]@{ Name = [string]$Name } } }

            Test-OpenPathRestrictedLocalGroupPresent | Should -BeTrue
            $script:groupPresent = $false
            Test-OpenPathRestrictedLocalGroupPresent | Should -BeFalse
        }

        It "Removes MDM AppLocker instances through the AppControl module even without AppLocker cmdlets" {
            $moduleDir = Join-Path $TestDrive ('mdm-cleanup-module-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $moduleDir -Force | Out-Null
            $modulePath = Join-Path $moduleDir 'AppControl.psm1'
            Set-Content -LiteralPath $modulePath -Encoding ASCII -Value @'
function Test-OpenPathAppControlMdmPolicyPresent {
    param([string]$OpenPathRoot)
    return $true
}
function Remove-OpenPathNonAdminAppControl {
    param([string]$OpenPathRoot, [switch]$Confirm)
    $global:openPathMdmCleanupRemoved = $true
    return $true
}
Export-ModuleMember -Function Test-OpenPathAppControlMdmPolicyPresent, Remove-OpenPathNonAdminAppControl
'@
            $root = Join-Path $TestDrive ('mdm-cleanup-root-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $hadGetAppLockerPolicy = Get-Command -Name Get-AppLockerPolicy -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-AppLockerPolicy -ErrorAction SilentlyContinue
            $global:openPathMdmCleanupRemoved = $false
            try {
                $result = Invoke-OpenPathAppLockerFallbackRemoval -OpenPathRoot $root -ModuleCandidatePaths @($modulePath) -WhenCmdletUnavailable Throw
                $result.Removed | Should -BeTrue
                $result.MdmPolicyPresent | Should -BeTrue
                $global:openPathMdmCleanupRemoved | Should -BeTrue
            }
            finally {
                Remove-Module -Name AppControl -Force -ErrorAction SilentlyContinue
                Remove-Item Function:\Remove-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue
                Remove-Item Function:\Test-OpenPathAppControlMdmPolicyPresent -ErrorAction SilentlyContinue
                Remove-Variable -Name openPathMdmCleanupRemoved -Scope Global -ErrorAction SilentlyContinue
                if ($hadGetAppLockerPolicy) {
                    function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Xml, $ErrorAction) }
                }
            }
        }

        It "Counts only the OpenPath group in the MDM bridge" {
            if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                function global:Get-CimInstance { param($Namespace, $ClassName, $ErrorAction) }
            }
            try {
                Mock Get-CimInstance {
                    param($Namespace, $ClassName, $ErrorAction)
                    if ($ClassName -like '*EXE03') {
                        return @(
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE' },
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/Other'; InstanceID = 'EXE' }
                        )
                    }
                    if ($ClassName -like '*Script03') {
                        return @([pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'Script' })
                    }
                    return @()
                }
                Get-OpenPathManagedMdmAppLockerInstanceCount | Should -Be 2
            }
            finally {
                Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
            }
        }

        It "Counts OpenPath-owned MSI03 and DLL03 MDM instances and ignores foreign parents" {
            if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                function global:Get-CimInstance { param($Namespace, $ClassName, $ErrorAction) }
            }
            function global:Get-CimClass { param($Namespace, $ClassName, $ErrorAction) [pscustomobject]@{ CimClassName = [string]$ClassName } }
            try {
                Mock Get-CimInstance {
                    param($Namespace, $ClassName, $ErrorAction)
                    if ($ClassName -like '*EXE03') {
                        return @(
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE' },
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/Other'; InstanceID = 'EXE' }
                        )
                    }
                    if ($ClassName -like '*Script03') {
                        return @([pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'Script' })
                    }
                    if ($ClassName -eq 'MDM_AppLocker_MSI03') {
                        return @(
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'MSI' },
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/Other'; InstanceID = 'MSI' }
                        )
                    }
                    if ($ClassName -eq 'MDM_AppLocker_DLL03') {
                        return @(
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'DLL' },
                            [pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/Other'; InstanceID = 'DLL' }
                        )
                    }
                    return @()
                }
                Get-OpenPathManagedMdmAppLockerInstanceCount | Should -Be 4
            }
            finally {
                Remove-Item Function:\Get-CimClass -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
            }
        }

        It "Skips Invalid class errors on optional MSI03 and DLL03 classes" {
            if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                function global:Get-CimInstance { param($Namespace, $ClassName, $ErrorAction) }
            }
            function global:Get-CimClass { param($Namespace, $ClassName, $ErrorAction) [pscustomobject]@{ CimClassName = [string]$ClassName } }
            try {
                Mock Get-CimInstance {
                    param($Namespace, $ClassName, $ErrorAction)
                    if ($ClassName -like '*EXE03') {
                        return @([pscustomobject]@{ ParentID = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'; InstanceID = 'EXE' })
                    }
                    if ($ClassName -eq 'MDM_AppLocker_MSI03' -or $ClassName -eq 'MDM_AppLocker_DLL03') {
                        throw 'Invalid class'
                    }
                    return @()
                }
                Get-OpenPathManagedMdmAppLockerInstanceCount | Should -Be 1

                function global:Get-CimClass {
                    param($Namespace, $ClassName, $ErrorAction)
                    if ($ClassName -eq 'MDM_AppLocker_MSI03' -or $ClassName -eq 'MDM_AppLocker_DLL03') {
                        throw 'Invalid class'
                    }
                    [pscustomobject]@{ CimClassName = [string]$ClassName }
                }
                Get-OpenPathManagedMdmAppLockerInstanceCount | Should -Be 1
            }
            finally {
                Remove-Item Function:\Get-CimClass -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
            }
        }

        It "Fails with manual recovery guidance on real errors on optional classes" {
            if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                function global:Get-CimInstance { param($Namespace, $ClassName, $ErrorAction) }
            }
            function global:Get-CimClass { param($Namespace, $ClassName, $ErrorAction) [pscustomobject]@{ CimClassName = [string]$ClassName } }
            try {
                Mock Get-CimInstance {
                    param($Namespace, $ClassName, $ErrorAction)
                    if ($ClassName -eq 'MDM_AppLocker_MSI03') { throw 'Access denied' }
                    return @()
                }
                { Get-OpenPathManagedMdmAppLockerInstanceCount } |
                    Should -Throw '*Unable to inspect OpenPath MDM AppLocker instances; manual recovery is required.*'
            }
            finally {
                Remove-Item Function:\Get-CimClass -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
            }
        }

        It "Fails with manual recovery guidance on any error on required class <ClassName>" -TestCases @(
            @{ ClassName = 'MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03' }
            @{ ClassName = 'MDM_AppLocker_Script03' }
            @{ ClassName = 'MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03' }
        ) {
            param($ClassName)
            if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                function global:Get-CimInstance { param($Namespace, $ClassName, $ErrorAction) }
            }
            function global:Get-CimClass { param($Namespace, $ClassName, $ErrorAction) [pscustomobject]@{ CimClassName = [string]$ClassName } }
            try {
                $targetClassName = $ClassName
                Mock Get-CimInstance {
                    param($Namespace, $ClassName, $ErrorAction)
                    if ($ClassName -eq $targetClassName) { throw 'Invalid class' }
                    return @()
                }
                { Get-OpenPathManagedMdmAppLockerInstanceCount } |
                    Should -Throw '*Unable to inspect OpenPath MDM AppLocker instances; manual recovery is required.*'
            }
            finally {
                Remove-Item Function:\Get-CimClass -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-CimInstance -ErrorAction SilentlyContinue
            }
        }
    }

    Context "DNS service removal" {
        BeforeAll {
            # Stubs with every parameter the leaf passes: on Linux these cmdlets do not exist.
            if (-not (Get-Command -Name Get-Service -CommandType Cmdlet -ErrorAction SilentlyContinue)) {
                function global:Get-Service { [CmdletBinding()] param([string[]]$Name, [string[]]$DisplayName) }
            }
            if (-not (Get-Command -Name Stop-Service -CommandType Cmdlet -ErrorAction SilentlyContinue)) {
                function global:Stop-Service { [CmdletBinding()] param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
            }
            # Replaces the narrower stub another context may have left behind.
            $script:createdServiceCimStub = -not (Get-Command -Name Get-CimInstance -CommandType Cmdlet -ErrorAction SilentlyContinue)
            if ($script:createdServiceCimStub) {
                function global:Get-CimInstance { [CmdletBinding()] param([Parameter(Position = 0)]$ClassName, $Filter) }
            }
        }

        AfterAll {
            if ($script:createdServiceCimStub) {
                Remove-Item -Path 'Function:\global:Get-CimInstance' -ErrorAction SilentlyContinue
            }
        }

        BeforeEach {
            $script:events = [System.Collections.Generic.List[string]]::new()
            # A machine: registered services (name -> status, pid) and live processes (pid -> name).
            $script:services = @{ 'OpenPathAgentSvc' = @{ Status = 'Running'; ProcessId = 4242 } }
            $script:live = @{ 4242 = 'openpathd' }
            $script:stopHangs = $false
            $script:killFails = $false
            $script:scExit = 0

            # The real cmdlets declare Name as string[].
            Mock Get-Service {
                $serviceName = [string]$Name
                if ($script:services.ContainsKey($serviceName)) {
                    [pscustomobject]@{ Name = $serviceName; Status = $script:services[$serviceName].Status }
                }
            }
            Mock Stop-Service {
                $serviceName = [string]$Name
                $script:events.Add("stop:$serviceName nowait=$([bool]$NoWait)")
                if ($script:services.ContainsKey($serviceName) -and -not $script:stopHangs) {
                    $script:services[$serviceName].Status = 'Stopped'
                    $script:live.Remove($script:services[$serviceName].ProcessId)
                }
            }
            Mock Get-CimInstance {
                if ([string]$Filter -match "Name = '(.+)'") {
                    $serviceName = $Matches[1]
                    if ($script:services.ContainsKey($serviceName)) {
                        $row = $script:services[$serviceName]
                        [pscustomobject]@{
                            Name      = $serviceName
                            ProcessId = $(if ($row.Status -eq 'Stopped') { 0 } else { $row.ProcessId })
                        }
                    }
                }
            }
            Mock Invoke-OpenPathScDelete {
                $script:events.Add("delete:$ServiceName")
                if ($script:scExit -eq 0) { $script:services.Remove($ServiceName) }
                [pscustomobject]@{ ExitCode = $script:scExit; Output = 'sc said so' }
            }
            Mock Get-Process {
                $wanted = @()
                if ($Id) { $wanted = @($Id | Where-Object { $script:live.ContainsKey([int]$_) }) }
                elseif ($Name) { $wanted = @($script:live.Keys | Where-Object { $script:live[$_] -in $Name }) }
                foreach ($processId in $wanted) {
                    [pscustomobject]@{ Id = [int]$processId; ProcessName = $script:live[[int]$processId] }
                }
            }
            Mock Stop-Process {
                foreach ($processId in $Id) {
                    $script:events.Add("kill:$processId")
                    if (-not $script:killFails) { $script:live.Remove([int]$processId) }
                }
            }
            Mock Wait-Process { }
            Mock Start-Sleep { }
        }

        It "Stops and deletes the openpathd service and leaves no process behind" {
            $result = Remove-OpenPathAgentService

            $result.Success | Should -BeTrue
            $script:services.ContainsKey('OpenPathAgentSvc') | Should -BeFalse
            $script:live.Count | Should -Be 0
            @($script:events) | Should -Be @('stop:OpenPathAgentSvc nowait=True', 'delete:OpenPathAgentSvc')
        }

        It "Deletes a service that does not stop before ending its process" {
            $script:stopHangs = $true

            $result = Remove-OpenPathAgentService

            $result.Success | Should -BeTrue
            $script:live.Count | Should -Be 0
            # The service manager would restart a killed service that is still registered.
            @($script:events) | Should -Be @('stop:OpenPathAgentSvc nowait=True', 'delete:OpenPathAgentSvc', 'kill:4242')
        }

        It "Treats a service that is already gone or marked for deletion (<ExitCode>) as removed" -ForEach @(
            @{ ExitCode = 1060 }, @{ ExitCode = 1072 }
        ) {
            $script:scExit = $ExitCode

            $result = Remove-OpenPathAgentService

            $result.Success | Should -BeTrue
            $script:live.Count | Should -Be 0
        }

        It "Fails when the service cannot be deleted" {
            $script:scExit = 5

            $result = Remove-OpenPathAgentService

            $result.Success | Should -BeFalse
            $result.ExitCode | Should -Be 5
            $result.Detail | Should -Match 'sc said so'
        }

        It "Fails when the process outlives the deletion" {
            $script:stopHangs = $true
            $script:killFails = $true

            $result = Remove-OpenPathAgentService

            $result.Success | Should -BeFalse
            $result.Detail | Should -Match '4242'
        }

        It "Succeeds without touching anything when the service is not registered" {
            $script:services = @{}

            $result = Remove-OpenPathAgentService

            $result.Success | Should -BeTrue
            $script:events.Count | Should -Be 0
            $script:live.ContainsKey(4242) | Should -BeTrue -Because 'the rooted-process stop owns stray processes'
        }

        It "Reports a service that does not stop within the bound" {
            $script:stopHangs = $true

            Stop-OpenPathServiceBounded -ServiceName 'OpenPathAgentSvc' -TimeoutSeconds 2 | Should -BeFalse
            Should -Invoke Start-Sleep -Times 8 -Exactly
        }

        It "Leaves the registered openpathd process alone and ends any other one" {
            $script:live = @{ 4242 = 'openpathd'; 5555 = 'openpathd' }
            Mock Get-Process {
                foreach ($processId in @($script:live.Keys)) {
                    [pscustomobject]@{ Id = [int]$processId; ProcessName = 'openpathd'; Path = 'C:\OpenPath\bin\openpathd.exe' }
                }
            }

            $result = Stop-OpenPathRootedProcesses -OpenPathRoot 'C:\OpenPath'

            @($result.StoppedIds) | Should -Be @(5555)
            $result.StillRunning | Should -BeFalse
            $script:live.ContainsKey(4242) | Should -BeTrue
        }
    }

    Context "DNS engine record" {
        It "Removes the engine record and the openpathd state, and nothing else" {
            $root = Join-Path $TestDrive ('engine-record-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
            foreach ($name in 'dns-engine.json', 'openpathd-state.json', 'config.json') {
                Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') $name) -Value '{}' -Encoding ASCII
            }

            Remove-OpenPathDnsEngineRecord -OpenPathRoot $root

            Test-Path -LiteralPath (Join-Path $root 'data\dns-engine.json') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'data\openpathd-state.json') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'data\config.json') | Should -BeTrue
        }
    }

    Context "Artifacts leaf" {
        It "Removes one or more valve blocks while preserving Latin-1 bytes, CRLF and user lines" {
            $encoding = [System.Text.Encoding]::GetEncoding(28591)
            $userText = "# user caf" + [char]0xE9 + "`r`n10.1.2.3 custom.example`r`n"
            $blockOne = "# BEGIN OpenPath control-plane valve`r`n203.0.113.10 one.example.invalid`r`n# END OpenPath control-plane valve`r`n"
            $blockTwo = "# BEGIN OpenPath control-plane valve`r`n203.0.113.11 two.example.invalid`r`n# END OpenPath control-plane valve`r`n"
            $cases = @(
                @{ Name = 'one'; Content = $blockOne + $userText },
                @{ Name = 'two'; Content = $blockOne + $blockTwo + $userText }
            )
            foreach ($case in $cases) {
                $hostsPath = Join-Path $TestDrive ("hosts-" + $case.Name + "-" + [guid]::NewGuid().ToString('N'))
                [System.IO.File]::WriteAllBytes($hostsPath, $encoding.GetBytes($case.Content))

                $result = Remove-OpenPathControlPlaneHostsValveBlock -HostsPath $hostsPath

                $result.HostsPath | Should -Be $hostsPath
                $result.Changed | Should -BeTrue
                $result.Error | Should -BeNullOrEmpty
                [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($hostsPath)) |
                    Should -Be ([Convert]::ToBase64String($encoding.GetBytes($userText)))
            }

            $unchangedPath = Join-Path $TestDrive ('hosts-' + [guid]::NewGuid().ToString('N'))
            [System.IO.File]::WriteAllBytes($unchangedPath, $encoding.GetBytes($userText))
            $unchanged = Remove-OpenPathControlPlaneHostsValveBlock -HostsPath $unchangedPath
            $unchanged.Changed | Should -BeFalse
            $unchanged.Error | Should -BeNullOrEmpty
            [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($unchangedPath)) |
                Should -Be ([Convert]::ToBase64String($encoding.GetBytes($userText)))
        }

        It "Removes the hosts valve and every DNS failure artifact" {
            $root = Join-Path $TestDrive ('dns-fail-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'data\cache\acrylic') -Force | Out-Null
            $artifactPaths = @(
                (Join-Path $root 'data\dns-failure-mode.json'),
                (Join-Path $root 'data\dns-failure-mode-public.json'),
                (Join-Path $root 'data\control-plane-dns-cache.json'),
                (Join-Path $root 'data\acrylic-repair-state.json'),
                (Join-Path $root 'data\cache\acrylic\Acrylic-Portable.zip')
            )
            foreach ($artifactPath in $artifactPaths) {
                Set-Content -LiteralPath $artifactPath -Value 'payload' -Encoding ASCII
            }
            $hostsPath = Join-Path $TestDrive ('hosts-dns-' + [guid]::NewGuid().ToString('N'))
            $originalText = "# user entry`r`n10.1.2.3 custom.example`r`n"
            $blockText = "# BEGIN OpenPath control-plane valve`r`n203.0.113.10 api.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n"
            [System.IO.File]::WriteAllText($hostsPath, ($blockText + $originalText), [System.Text.Encoding]::GetEncoding(28591))

            $result = Remove-OpenPathDnsFailureCleanupArtifacts -OpenPathRoot $root -HostsPath $hostsPath

            $result.HostsPath | Should -Be $hostsPath
            $result.HostsChanged | Should -BeTrue
            $result.HostsError | Should -BeNullOrEmpty
            @($result.RemovedPaths).Count | Should -Be 5
            $result.RemovedPaths | Should -Contain (Join-Path $root 'data\dns-failure-mode-public.json')
            Test-Path -LiteralPath (Join-Path $root 'data\dns-failure-mode-public.json') | Should -BeFalse
            $result.RemovedPaths | Should -Contain (Join-Path $root 'data\dns-failure-mode.json')
            $result.RemovedPaths | Should -Contain (Join-Path $root 'data\control-plane-dns-cache.json')
            $result.RemovedPaths | Should -Contain (Join-Path $root 'data\acrylic-repair-state.json')
            $result.RemovedPaths | Should -Contain (Join-Path $root 'data\cache\acrylic')
            Test-Path -LiteralPath (Join-Path $root 'data\dns-failure-mode.json') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'data\control-plane-dns-cache.json') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'data\acrylic-repair-state.json') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $root 'data\cache\acrylic') | Should -BeFalse
            (Get-Content -LiteralPath $hostsPath -Raw) | Should -Be $originalText
        }

        It "Removes the whole student directory including app-control.json and grace" {
            $root = Join-Path $TestDrive ('student-cleanup-' + [guid]::NewGuid().ToString('N'))
            $studentDir = Join-Path $root 'student'
            New-Item -ItemType Directory -Path (Join-Path $studentDir 'grace') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $studentDir 'app-control.json') -Value '{}' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $studentDir 'grace\S-1-5-21-1.json') -Value '{}' -Encoding ASCII
            $hostsPath = Join-Path $TestDrive ('hosts-student-' + [guid]::NewGuid().ToString('N'))

            $result = Remove-OpenPathDnsFailureCleanupArtifacts -OpenPathRoot $root -HostsPath $hostsPath

            Test-Path -LiteralPath $studentDir | Should -BeFalse
            $result.RemovedPaths | Should -Contain $studentDir
        }

        It "Removes Firefox distribution policies with Continue or Stop error policy" {
            $script:firstPolicyPath = Join-Path $TestDrive ('ff-one-' + [guid]::NewGuid().ToString('N') + '.json')
            $script:secondPolicyPath = Join-Path $TestDrive ('ff-two-' + [guid]::NewGuid().ToString('N') + '.json')
            Set-Content -LiteralPath $script:firstPolicyPath -Value '{}' -Encoding ASCII
            Set-Content -LiteralPath $script:secondPolicyPath -Value '{}' -Encoding ASCII
            Mock Get-OpenPathFirefoxDistributionPolicyPaths { @($script:firstPolicyPath, $script:secondPolicyPath) }
            Mock Remove-Item { throw 'denied' } -ParameterFilter { $LiteralPath -eq $script:firstPolicyPath }

            $continueResult = Remove-OpenPathFirefoxDistributionPolicies -OnError Continue
            @($continueResult.Errors).Count | Should -Be 1
            $continueResult.Errors[0] | Should -Match 'denied'
            @($continueResult.RemovedPaths) | Should -Contain $script:secondPolicyPath
            Test-Path -LiteralPath $script:firstPolicyPath | Should -BeTrue
            Test-Path -LiteralPath $script:secondPolicyPath | Should -BeFalse

            Set-Content -LiteralPath $script:secondPolicyPath -Value '{}' -Encoding ASCII
            $stopResult = Remove-OpenPathFirefoxDistributionPolicies -OnError Stop
            @($stopResult.Errors).Count | Should -Be 1
            @($stopResult.RemovedPaths).Count | Should -Be 0
            Test-Path -LiteralPath $script:firstPolicyPath | Should -BeTrue
            Test-Path -LiteralPath $script:secondPolicyPath | Should -BeTrue
        }

        It "Exposes Firefox and Chromium browser policy paths and normalizes registry paths" {
            @(Get-OpenPathFirefoxDistributionPolicyPaths).Count | Should -Be 2
            @(Get-OpenPathFirefoxNativeHostRegistryPaths) | Should -Contain 'HKLM\SOFTWARE\Mozilla\NativeMessagingHosts\whitelist_native_host'
            @(Get-OpenPathFirefoxNativeHostRegistryPaths) | Should -Contain 'HKLM\SOFTWARE\WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host'
            $chromium = @(Get-OpenPathChromiumFallbackPolicyRegistryPaths)
            $chromium.Count | Should -Be 4
            $chromium | Should -Contain 'HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist'
            $chromium | Should -Contain 'HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist'

            ConvertTo-OpenPathCleanupRegistryProviderPath -RegistryPath 'HKLM:\SOFTWARE\Policies\Google\Chrome\URLBlocklist' |
                Should -Be 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Google\Chrome\URLBlocklist'
            ConvertTo-OpenPathCleanupRegistryProviderPath -RegistryPath 'HKLM\SOFTWARE\Mozilla\NativeMessagingHosts\whitelist_native_host' |
                Should -Be 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\Mozilla\NativeMessagingHosts\whitelist_native_host'
            { ConvertTo-OpenPathCleanupRegistryProviderPath -RegistryPath 'HKCU:\Software\Other' } |
                Should -Throw '*Unsupported registry hive path*'
        }

        It "Invokes the browser policy store and asks for -PassThru only when requested" {
            function global:Remove-BrowserPolicy {
                [CmdletBinding()] param([switch]$PassThru)
                if ($PassThru) { return [PSCustomObject]@{ Complete = $true; FailureCodes = @() } }
            }
            try {
                $result = Invoke-OpenPathBrowserPolicyStoreCleanup -PassThru
                $result.StoreAvailable | Should -BeTrue
                $result.StoreSucceeded | Should -BeTrue
                $result.StoreResult.Complete | Should -BeTrue
                $result.StoreError | Should -BeNullOrEmpty
                $result.FirefoxFallbackUsed | Should -BeFalse

                Remove-Item Function:\Remove-BrowserPolicy -ErrorAction SilentlyContinue
                function global:Remove-BrowserPolicy { }
                $withoutPassThru = Invoke-OpenPathBrowserPolicyStoreCleanup -PassThru
                $withoutPassThru.StoreAvailable | Should -BeTrue
                $withoutPassThru.StoreSucceeded | Should -BeTrue
                $withoutPassThru.StoreResult | Should -BeNullOrEmpty
            }
            finally {
                Remove-Item Function:\Remove-BrowserPolicy -ErrorAction SilentlyContinue
            }
        }

        It "Captures the browser policy store error without using the fallback" {
            function global:Remove-BrowserPolicy { throw 'store boom' }
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { throw 'fallback must not run' }
            try {
                $result = Invoke-OpenPathBrowserPolicyStoreCleanup -AllowFirefoxOnlyFallback
                $result.StoreAvailable | Should -BeTrue
                $result.StoreSucceeded | Should -BeFalse
                $result.StoreError | Should -Match 'store boom'
                $result.FirefoxFallbackUsed | Should -BeFalse
                $result.FirefoxFallbackError | Should -BeNullOrEmpty
            }
            finally {
                Remove-Item Function:\Remove-BrowserPolicy, Function:\Remove-OpenPathFirefoxMachineExtensionPolicy -ErrorAction SilentlyContinue
            }
        }

        It "Uses the Firefox-only fallback when the policy store is unavailable" {
            function global:Remove-OpenPathFirefoxMachineExtensionPolicy { return $true }
            try {
                $result = Invoke-OpenPathBrowserPolicyStoreCleanup -AllowFirefoxOnlyFallback
                $result.StoreAvailable | Should -BeFalse
                $result.StoreSucceeded | Should -BeFalse
                $result.StoreResult | Should -BeNullOrEmpty
                $result.FirefoxFallbackUsed | Should -BeTrue
                $result.FirefoxFallbackRemoved | Should -BeTrue
                $result.FirefoxFallbackError | Should -BeNullOrEmpty

                Remove-Item Function:\Remove-OpenPathFirefoxMachineExtensionPolicy -ErrorAction SilentlyContinue
                function global:Remove-OpenPathFirefoxMachineExtensionPolicy { throw 'firefox store refused' }
                $failed = Invoke-OpenPathBrowserPolicyStoreCleanup -AllowFirefoxOnlyFallback
                $failed.FirefoxFallbackUsed | Should -BeTrue
                $failed.FirefoxFallbackRemoved | Should -BeFalse
                $failed.FirefoxFallbackError | Should -Match 'firefox store refused'
            }
            finally {
                Remove-Item Function:\Remove-OpenPathFirefoxMachineExtensionPolicy -ErrorAction SilentlyContinue
            }
        }
    }
}
