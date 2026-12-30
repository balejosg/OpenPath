Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Services Module" {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot "..\lib"
        Import-Module "$modulePath\Services.psm1" -Force -ErrorAction SilentlyContinue
    }

    Context "Get-OpenPathTaskStatus" {
        # Get-OpenPathTaskStatus is always defined by Services.psm1 (Test-FunctionExists is
        # never a meaningful gate here and, being evaluated at Pester discovery time before this
        # Describe's BeforeAll imports the module, was actually always false -> perpetual skip).
        # The real platform dependency is Get-ScheduledTask itself, a Windows-only cmdlet that
        # throws a command-not-found error on non-Windows hosts, so gate on $env:OS instead.
        It "Returns an array or empty result" -Skip:($env:OS -ne 'Windows_NT') {
            $status = Get-OpenPathTaskStatus
            # Status can be empty array, null, or array of objects
            { $status } | Should -Not -Throw
        }
    }

    Context "Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess" {
        It "Treats the normalized read/execute mask Task Scheduler stores as already granted" {
            InModuleScope Services {
                $sd = 'O:BAG:S-1-5-21-1-2-3-513D:AI(A;;0x1200a9;;;BU)(A;;FR;;;SY)(A;ID;0x1f019f;;;BA)(A;ID;FA;;;BA)'
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor $sd | Should -BeNullOrEmpty
            }
        }

        It "Treats the literal GRGX ACE and the Users SID form as already granted" {
            InModuleScope Services {
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:(A;;GRGX;;;BU)' | Should -BeNullOrEmpty
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:(A;;GA;;;S-1-5-32-545)' | Should -BeNullOrEmpty
            }
        }

        It "Inserts the Users ACE after the DACL flags so the ACL stays valid" {
            InModuleScope Services {
                $sd = 'O:BAG:S-1-5-21-1-2-3-513D:AI(A;ID;0x1f019f;;;BA)(A;ID;FA;;;SY)'
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor $sd |
                    Should -Be 'O:BAG:S-1-5-21-1-2-3-513D:AI(A;;GRGX;;;BU)(A;ID;0x1f019f;;;BA)(A;ID;FA;;;SY)'

                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:PAI(A;;FA;;;SY)' |
                    Should -Be 'O:BAD:PAI(A;;GRGX;;;BU)(A;;FA;;;SY)'

                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:(A;;FA;;;SY)' |
                    Should -Be 'O:BAD:(A;;GRGX;;;BU)(A;;FA;;;SY)'
            }
        }

        It "Still grants access when Users only hold partial or inherit-only rights" {
            InModuleScope Services {
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:(A;;GR;;;BU)(A;;FA;;;SY)' |
                    Should -Be 'O:BAD:(A;;GRGX;;;BU)(A;;GR;;;BU)(A;;FA;;;SY)'
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:(A;OICIIO;GA;;;BU)' |
                    Should -Be 'O:BAD:(A;;GRGX;;;BU)(A;OICIIO;GA;;;BU)'
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAD:(A;CIOI;GA;;;BU)' |
                    Should -BeNullOrEmpty
            }
        }

        It "Adds a DACL when the descriptor has none, keeping the SACL last" {
            InModuleScope Services {
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAG:SY' |
                    Should -Be 'O:BAG:SYD:(A;;GRGX;;;BU)'
                Get-OpenPathTaskSecurityDescriptorWithUsersRunAccess -SecurityDescriptor 'O:BAS:(AU;FA;FA;;;WD)' |
                    Should -Be 'O:BAD:(A;;GRGX;;;BU)S:(AU;FA;FA;;;WD)'
            }
        }
    }

    Context "Register-OpenPathTask" {
        It "Defines scheduled task names and user run permissions in the catalog" {
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1"
            Test-Path $catalogPath | Should -BeTrue

            . $catalogPath
            $catalog = Get-OpenPathScheduledTaskCatalog

            $catalog.Prefix | Should -Be "OpenPath"
            $catalog.UsersRunTaskAce | Should -Be "(A;;GRGX;;;BU)"
            $catalog.Tasks.Update.Name | Should -Be "OpenPath-Update"
            $catalog.Tasks.RuntimeDependencyApply.Name | Should -Be "OpenPath-RuntimeDependencyApply"
            $catalog.Tasks.RuntimeDependencyApply.Script | Should -Be "scripts\Apply-RuntimeDependencyQueue.ps1"
            $catalog.Tasks.RuntimeDependencyApply.GrantUsersRunAccess | Should -BeTrue
            $catalog.Tasks.CaptivePortalRecovery.Name | Should -Be "OpenPath-CaptivePortalRecovery"
            $catalog.Tasks.CaptivePortalRecovery.Script | Should -Be "scripts\Recover-CaptivePortal.ps1"
            $catalog.Tasks.CaptivePortalRecovery.GrantUsersRunAccess | Should -BeTrue
            $catalog.Tasks.SSE.Name | Should -Be "OpenPath-SSE"
            $catalog.Tasks.AppGrace.Name | Should -Be "OpenPath-AppGrace"
            $catalog.Tasks.AppGrace.Script | Should -Be "scripts\Invoke-OpenPathAppGrace.ps1"
            $catalog.Tasks.AppGrace.GrantUsersRunAccess | Should -BeFalse
            @($catalog.ValidTaskTypes) | Should -Contain "RuntimeDependencyApply"
            @($catalog.ValidTaskTypes) | Should -Contain "CaptivePortalRecovery"
        }

        It "Builds scheduled task definitions from catalog specs without changing task names" {
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1"
            $helperPath = Join-Path $PSScriptRoot "..\lib\internal\Services.TaskBuilders.ps1"
            . $catalogPath
            . $helperPath

            function New-ScheduledTaskAction {
                param([string]$Execute, [string]$Argument)
                [PSCustomObject]@{ Execute = $Execute; Argument = $Argument }
            }
            function New-ScheduledTaskTrigger {
                param(
                    [switch]$Once,
                    [datetime]$At,
                    [timespan]$RepetitionInterval,
                    [switch]$AtStartup,
                    [switch]$Daily,
                    [timespan]$RandomDelay
                )
                [PSCustomObject]@{
                    Once = [bool]$Once
                    At = $At
                    RepetitionInterval = $RepetitionInterval
                    AtStartup = [bool]$AtStartup
                    Daily = [bool]$Daily
                    RandomDelay = $RandomDelay
                }
            }
            function New-ScheduledTaskSettingsSet {
                param(
                    [switch]$AllowStartIfOnBatteries,
                    [switch]$DontStopIfGoingOnBatteries,
                    [switch]$StartWhenAvailable,
                    [int]$RestartCount,
                    [timespan]$RestartInterval,
                    [timespan]$ExecutionTimeLimit,
                    [string]$MultipleInstances
                )
                [PSCustomObject]@{
                    RestartCount = $RestartCount
                    RestartInterval = $RestartInterval
                    ExecutionTimeLimit = $ExecutionTimeLimit
                    MultipleInstances = $MultipleInstances
                }
            }

            $definition = New-OpenPathRuntimeDependencyApplyTaskDefinition `
                -OpenPathRoot "C:\OpenPath" `
                -Principal ([PSCustomObject]@{ UserId = "SYSTEM" })

            $definition.TaskName | Should -Be "OpenPath-RuntimeDependencyApply"
            $definition.Action.Argument | Should -Match ([regex]::Escape('C:\OpenPath\scripts\Apply-RuntimeDependencyQueue.ps1'))
            $definition.Settings.ExecutionTimeLimit.TotalMinutes | Should -Be 2
            $definition.Settings.MultipleInstances | Should -Be 'Queue'
        }

        It "<Name>" -ForEach @(
            @{ Name = 'Runs the startup reconcile on resume as well as at boot'; CimAvailable = $true; ExpectedTriggers = 2 }
            @{ Name = 'Keeps the boot trigger when the resume trigger cannot be built'; CimAvailable = $false; ExpectedTriggers = 1 }
        ) {
            . (Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1")
            . (Join-Path $PSScriptRoot "..\lib\internal\Services.TaskBuilders.ps1")
            $script:cimAvailable = $CimAvailable

            function New-ScheduledTaskAction { param([string]$Execute, [string]$Argument) [PSCustomObject]@{ Execute = $Execute; Argument = $Argument } }
            function New-ScheduledTaskTrigger { param([switch]$AtStartup) [PSCustomObject]@{ AtStartup = [bool]$AtStartup } }
            function Get-CimClass {
                param([string]$ClassName, [string]$Namespace)
                if (-not $script:cimAvailable) { throw 'Task Scheduler CIM classes unavailable' }
                [PSCustomObject]@{ CimClassName = $ClassName; Namespace = $Namespace }
            }
            function New-CimInstance {
                param($CimClass, [switch]$ClientOnly)
                [PSCustomObject]@{ ClassName = $CimClass.CimClassName; Enabled = $false; Subscription = $null; Delay = $null }
            }

            $definition = New-OpenPathStartupTaskDefinition `
                -OpenPathRoot 'C:\OpenPath' `
                -Principal ([PSCustomObject]@{ UserId = 'SYSTEM' }) `
                -DefaultSettings ([PSCustomObject]@{})

            $triggers = @($definition.Trigger)
            $definition.TaskName | Should -Be 'OpenPath-Startup'
            $triggers.Count | Should -Be $ExpectedTriggers
            $triggers[0].AtStartup | Should -BeTrue
            if ($ExpectedTriggers -eq 2) {
                $resume = $triggers[1]
                $resume.ClassName | Should -Be 'MSFT_TaskEventTrigger'
                $resume.Enabled | Should -BeTrue
                $resume.Delay | Should -Be 'PT30S'
                $resume.Subscription | Should -Match "Provider\[@Name='Microsoft-Windows-Power-Troubleshooter'\] and EventID=1\]"
                $resume.Subscription | Should -Match "Provider\[@Name='Microsoft-Windows-Kernel-Power'\] and EventID=107\]"
                ([xml]$resume.Subscription).QueryList.Query.Path | Should -Be 'System'
            }
        }

        # The watchdog and the native host both start the recovery task: a second
        # start while one runs must not queue behind it or run next to it.
        It "Never runs two captive portal recoveries at once" {
            foreach ($name in 'New-ScheduledTaskPrincipal', 'New-ScheduledTaskTrigger', 'New-ScheduledTaskAction') {
                if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                    Set-Item -Path "Function:global:$name" -Value { [PSCustomObject]@{} }
                }
            }
            InModuleScope Services {
                $script:registered = @{}
                function New-ScheduledTaskPrincipal { param($UserId, $RunLevel) [PSCustomObject]@{} }
                function New-ScheduledTaskTrigger { param([switch]$Once, $At) [PSCustomObject]@{} }
                function New-ScheduledTaskSettingsSet {
                    param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable,
                        $RestartCount, $RestartInterval, $ExecutionTimeLimit, [string]$MultipleInstances)
                    [PSCustomObject]@{ MultipleInstances = $MultipleInstances }
                }
                foreach ($builder in 'Update', 'RuntimeDependencyApply', 'RuntimeDependencyWorker', 'Watchdog', 'Startup', 'Sse', 'AgentUpdate', 'AppGrace') {
                    Mock "New-OpenPath${builder}TaskDefinition" { [PSCustomObject]@{ TaskName = 'other' } }
                }
                Mock New-OpenPathTaskAction { [PSCustomObject]@{} }
                Mock New-OpenPathTaskDefinition { [PSCustomObject]@{ TaskName = $TaskName; Settings = $Settings } }
                Mock Register-OpenPathTaskDefinition { $script:registered[$Definition.TaskName] = $Definition }
                Mock Grant-OpenPathTaskRunAccessToUsers { $true }
                Mock Write-OpenPathLog { }

                Register-OpenPathTask -OpenPathRoot 'C:\OpenPath' | Out-Null

                $script:registered['OpenPath-CaptivePortalRecovery'].Settings.MultipleInstances | Should -Be 'IgnoreNew'
            }
        }

        It "Ends a hung update run long before the Windows default of three days" {
            foreach ($name in 'New-ScheduledTaskPrincipal', 'New-ScheduledTaskTrigger', 'New-ScheduledTaskAction') {
                if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                    Set-Item -Path "Function:global:$name" -Value { [PSCustomObject]@{} }
                }
            }
            InModuleScope Services {
                $script:settings = @{}
                function New-ScheduledTaskPrincipal { param($UserId, $RunLevel) [PSCustomObject]@{} }
                function New-ScheduledTaskTrigger { param([switch]$Once, $At) [PSCustomObject]@{} }
                function New-ScheduledTaskSettingsSet {
                    param([switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries, [switch]$StartWhenAvailable,
                        $RestartCount, $RestartInterval, $ExecutionTimeLimit, [string]$MultipleInstances)
                    [PSCustomObject]@{ ExecutionTimeLimit = $ExecutionTimeLimit }
                }
                foreach ($builder in 'RuntimeDependencyApply', 'RuntimeDependencyWorker', 'Sse', 'AgentUpdate', 'AppGrace') {
                    Mock "New-OpenPath${builder}TaskDefinition" { [PSCustomObject]@{ TaskName = 'other' } }
                }
                Mock New-OpenPathTaskAction { [PSCustomObject]@{} }
                Mock New-OpenPathTaskDefinition { [PSCustomObject]@{ TaskName = $TaskName } }
                Mock Register-OpenPathTaskDefinition { }
                Mock Grant-OpenPathTaskRunAccessToUsers { $true }
                Mock Write-OpenPathLog { }
                Mock New-OpenPathUpdateTaskDefinition { $script:settings.Update = $DefaultSettings; [PSCustomObject]@{ TaskName = 'other' } }
                Mock New-OpenPathStartupTaskDefinition { $script:settings.Startup = $DefaultSettings; [PSCustomObject]@{ TaskName = 'other' } }
                Mock New-OpenPathWatchdogTaskDefinition { $script:settings.Watchdog = $DefaultSettings; [PSCustomObject]@{ TaskName = 'other' } }

                Register-OpenPathTask -OpenPathRoot 'C:\OpenPath' | Out-Null

                $script:settings.Update.ExecutionTimeLimit.TotalMinutes | Should -Be 30
                $script:settings.Startup.ExecutionTimeLimit.TotalMinutes | Should -Be 30
                $script:settings.Watchdog.ExecutionTimeLimit | Should -BeNullOrEmpty
            }
        }

        # Register-OpenPathTask is always defined by Services.psm1, and -WhatIf short-circuits
        # via $PSCmdlet.ShouldProcess() before any privileged Task Scheduler cmdlet runs, so
        # neither a Test-FunctionExists nor a Test-IsAdmin gate is needed (verified: runs clean,
        # unprivileged, on non-Windows too). The old combined gate was evaluated at Pester
        # discovery time, before this Describe's BeforeAll imports the module, so it was always
        # false -> perpetual skip regardless of platform or privilege.
        It "Accepts custom interval parameters" {
            # Just verify the function signature works
            { Register-OpenPathTask -UpdateIntervalMinutes 15 -WatchdogIntervalMinutes 2 -WhatIf } | Should -Not -Throw
        }

        It "Accepts an explicit installation root for scheduled task actions" {
            $servicesPath = Join-Path $PSScriptRoot "..\lib\Services.psm1"
            $content = Get-Content $servicesPath -Raw

            $content | Should -Match '\[string\]\$OpenPathRoot\s*=\s*''C:\\OpenPath'''
            ([regex]::Matches($content, '-OpenPathRoot \$OpenPathRoot')).Count | Should -Be 9
        }

        It "Includes daily silent agent update task" {
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1"
            $helperPath = Join-Path $PSScriptRoot "..\lib\internal\Services.TaskBuilders.ps1"
            $catalogContent = Get-Content $catalogPath -Raw
            $content = Get-Content $helperPath -Raw

            $catalogContent.Contains('$prefix-AgentUpdate') | Should -BeTrue
            $catalogContent.Contains('self-update --silent') | Should -BeTrue
            $content.Contains('Get-OpenPathScheduledTaskSpec -TaskType AgentUpdate') | Should -BeTrue
        }

        It "Includes on-demand runtime dependency apply task" {
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1"
            $helperPath = Join-Path $PSScriptRoot "..\lib\internal\Services.TaskBuilders.ps1"
            $servicesPath = Join-Path $PSScriptRoot "..\lib\Services.psm1"
            $installerPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $catalogContent = Get-Content $catalogPath -Raw
            $helperContent = Get-Content $helperPath -Raw
            $servicesContent = Get-Content $servicesPath -Raw
            $installerContent = Get-Content $installerPath -Raw

            Assert-ContentContainsAll -Content $catalogContent -Needles @(
                '$prefix-RuntimeDependencyApply',
                'scripts\Apply-RuntimeDependencyQueue.ps1',
                'GrantUsersRunAccess = $true'
            )
            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'function New-OpenPathRuntimeDependencyApplyTaskDefinition',
                'Get-OpenPathScheduledTaskSpec -TaskType RuntimeDependencyApply',
                '-TaskName $taskSpec.Name',
                '-MultipleInstances Queue',
                '-ExecutionTimeLimit (New-TimeSpan -Minutes 2)'
            )
            Assert-ContentContainsAll -Content $servicesContent -Needles @(
                '$runtimeDependencyDefinition = New-OpenPathRuntimeDependencyApplyTaskDefinition',
                'Grant-OpenPathTaskRunAccessToUsers -TaskName $runtimeDependencyDefinition.TaskName',
                '"RuntimeDependencyApply"'
            )
            $installerContent.Contains("'Apply-RuntimeDependencyQueue.ps1'") | Should -BeTrue
        }

        It "Includes the resident runtime dependency worker task" {
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1"
            $helperPath = Join-Path $PSScriptRoot "..\lib\internal\Services.TaskBuilders.ps1"
            $servicesPath = Join-Path $PSScriptRoot "..\lib\Services.psm1"
            $installerPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $catalogContent = Get-Content $catalogPath -Raw
            $helperContent = Get-Content $helperPath -Raw
            $servicesContent = Get-Content $servicesPath -Raw
            $installerContent = Get-Content $installerPath -Raw

            Assert-ContentContainsAll -Content $catalogContent -Needles @(
                '$prefix-RuntimeDependencyWorker',
                'scripts\Start-RuntimeDependencyWorker.ps1',
                'GrantUsersRunAccess = $false'
            )
            Assert-ContentContainsAll -Content $helperContent -Needles @(
                'function New-OpenPathRuntimeDependencyWorkerTaskDefinition',
                'Get-OpenPathScheduledTaskSpec -TaskType RuntimeDependencyWorker',
                'New-ScheduledTaskTrigger -AtStartup',
                '-MultipleInstances IgnoreNew',
                '-ExecutionTimeLimit (New-TimeSpan -Days 0)'
            )
            Assert-ContentContainsAll -Content $servicesContent -Needles @(
                '$runtimeDependencyWorkerDefinition = New-OpenPathRuntimeDependencyWorkerTaskDefinition',
                '"RuntimeDependencyWorker"'
            )
            $installerContent.Contains("'Start-RuntimeDependencyWorker.ps1'") | Should -BeTrue
        }

        It "Includes on-demand captive portal recovery task with unelevated run access" {
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\ScheduledTaskCatalog.ps1"
            $servicesPath = Join-Path $PSScriptRoot "..\lib\Services.psm1"
            $installerPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $catalogContent = Get-Content $catalogPath -Raw
            $servicesContent = Get-Content $servicesPath -Raw
            $installerContent = Get-Content $installerPath -Raw

            Assert-ContentContainsAll -Content $catalogContent -Needles @(
                '$prefix-CaptivePortalRecovery',
                'scripts\Recover-CaptivePortal.ps1',
                'GrantUsersRunAccess = $true',
                "'CaptivePortalRecovery'"
            )
            Assert-ContentContainsAll -Content $servicesContent -Needles @(
                '$captivePortalRecoverySpec = Get-OpenPathScheduledTaskSpec -TaskType CaptivePortalRecovery',
                '$captivePortalRecoveryDefinition = New-OpenPathTaskDefinition',
                'Grant-OpenPathTaskRunAccessToUsers -TaskName $captivePortalRecoveryDefinition.TaskName',
                '"CaptivePortalRecovery"'
            )
            $installerContent.Contains("'Recover-CaptivePortal.ps1'") | Should -BeTrue
        }

        It "Avoids explicit max repetition duration for recurring tasks" {
            $helperPath = Join-Path $PSScriptRoot "..\lib\internal\Services.TaskBuilders.ps1"
            $content = Get-Content $helperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$updateTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2)',
                '-RepetitionInterval (New-TimeSpan -Minutes $UpdateIntervalMinutes)',
                '$watchdogTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1)',
                '-RepetitionInterval (New-TimeSpan -Minutes $WatchdogIntervalMinutes)'
            )

            $content.Contains('RepetitionDuration ([TimeSpan]::MaxValue)') | Should -BeFalse
        }
    }

    Context "Agent self-update" {
        It "Re-registers the Firefox native host after applying updated files" {
            $modulePath = Join-Path $PSScriptRoot "..\lib\internal\Common.Update.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$copiedHash = Copy-OpenPathAgentUpdateFileDurable',
                '-SourcePath $download.StagedPath',
                '-DestinationPath $tempDestinationPath',
                'Move-OpenPathAgentUpdateFileIntoPlace `',
                '-TempPath $tempDestinationPath `',
                '-DestinationPath $download.DestinationPath',
                'Register-OpenPathFirefoxNativeHost -Config $Config -PreserveExistingOnNotReady | Out-Null'
            )
            # The flush-and-swap protocol still copies before it swaps.
            $content | Should -Match '(?s)\$copiedHash = Copy-OpenPathAgentUpdateFileDurable.*?Move-OpenPathAgentUpdateFileIntoPlace'
        }

        It "Reapplies protected DNS mode after applying updated files" {
            $modulePath = Join-Path $PSScriptRoot "..\lib\internal\Common.Update.ps1"
            $content = Get-Content $modulePath -Raw

            $content | Should -Match '(?s)Register-OpenPathTask -OpenPathRoot \$OpenPathRoot.*?Enable-OpenPathTask.*?Register-OpenPathFirefoxNativeHost -Config \$Config -PreserveExistingOnNotReady.*?Restore-OpenPathProtectedMode -Config \$Config.*?Start-OpenPathTask -TaskType SSE'
        }
    }

    Context "Start-OpenPathTask" {
        It "uses the TaskRunner adapter for successful task starts" {
            $runnerPath = Join-Path $PSScriptRoot "..\lib\internal\TaskRunner.ps1"
            Test-Path $runnerPath | Should -BeTrue

            . $runnerPath
            $calls = @()
            $runner = New-OpenPathFakeTaskRunner -RunResults @{
                "OpenPath-Update" = @{ success = $true; exitCode = 0; elapsedMs = 3 }
            } -OnRun {
                param([string]$TaskName)
                $script:calls += $TaskName
            }

            $result = Invoke-OpenPathScheduledTask -TaskName "OpenPath-Update" -Runner $runner

            $result.success | Should -BeTrue
            $result.taskName | Should -Be "OpenPath-Update"
            $script:calls | Should -Contain "OpenPath-Update"
        }

        It "returns timeout evidence from the fake TaskRunner wait path" {
            $runnerPath = Join-Path $PSScriptRoot "..\lib\internal\TaskRunner.ps1"
            . $runnerPath
            $runner = New-OpenPathFakeTaskRunner -RunResults @{
                "OpenPath-RuntimeDependencyApply" = @{ success = $true; exitCode = 0; elapsedMs = 2 }
            } -WaitResults @{
                "OpenPath-RuntimeDependencyApply" = @{ success = $false; timedOut = $true; elapsedMs = 14000; error = "Timed out waiting for task condition" }
            }

            $result = Invoke-OpenPathScheduledTask `
                -TaskName "OpenPath-RuntimeDependencyApply" `
                -Runner $runner `
                -TimeoutSeconds 14 `
                -WaitCondition { $false }

            $result.success | Should -BeFalse
            $result.timedOut | Should -BeTrue
            $result.error | Should -Be "Timed out waiting for task condition"
            $result.waitMs | Should -Be 14000
        }

        It "returns scheduled task diagnostics when a task wait times out" {
            $runnerPath = Join-Path $PSScriptRoot "..\lib\internal\TaskRunner.ps1"
            . $runnerPath
            $runner = New-OpenPathFakeTaskRunner -RunResults @{
                "OpenPath-CaptivePortalRecovery" = @{ success = $true; exitCode = 0; elapsedMs = 5; error = "" }
            } -WaitResults @{
                "OpenPath-CaptivePortalRecovery" = @{
                    success = $false
                    taskName = "OpenPath-CaptivePortalRecovery"
                    timedOut = $true
                    elapsedMs = 20000
                    error = "Timed out waiting for task condition"
                }
            } -Diagnostics @{
                "OpenPath-CaptivePortalRecovery" = @{
                    taskState = "Running"
                    taskLastResult = 267009
                    taskLastResultHex = "0x00041301"
                }
            }

            $result = Invoke-OpenPathScheduledTask `
                -TaskName "OpenPath-CaptivePortalRecovery" `
                -Runner $runner `
                -TimeoutSeconds 20 `
                -WaitCondition { return $false }

            $result.success | Should -BeFalse
            $result.timedOut | Should -BeTrue
            $result.taskState | Should -Be "Running"
            $result.taskLastResult | Should -Be 267009
            $result.taskLastResultHex | Should -Be "0x00041301"
        }

        # Start-OpenPathTask is always defined by Services.psm1, and -WhatIf short-circuits via
        # $PSCmdlet.ShouldProcess() before Invoke-OpenPathScheduledTask (the Windows-only part)
        # ever runs, so no gate is needed (verified: runs clean on non-Windows too). The old
        # Test-FunctionExists gates were evaluated at Pester discovery time, before this
        # Describe's BeforeAll imports the module, so they were always false -> perpetual skip.
        It "Accepts SSE as a valid task type" {
            # Verify the SSE task type is accepted in the ValidateSet
            { Start-OpenPathTask -TaskType SSE -WhatIf } | Should -Not -Throw
        }

        It "Accepts AgentUpdate as a valid task type" {
            { Start-OpenPathTask -TaskType AgentUpdate -WhatIf } | Should -Not -Throw
        }

        It "Accepts RuntimeDependencyApply as a valid task type" {
            { Start-OpenPathTask -TaskType RuntimeDependencyApply -WhatIf } | Should -Not -Throw
        }

        It "Accepts RuntimeDependencyWorker as a valid task type" {
            { Start-OpenPathTask -TaskType RuntimeDependencyWorker -WhatIf } | Should -Not -Throw
        }

        It "Accepts CaptivePortalRecovery as a valid task type" {
            { Start-OpenPathTask -TaskType CaptivePortalRecovery -WhatIf } | Should -Not -Throw
        }
    }
}

Describe "Script Bootstrap Module" {
    Context "Standalone script initialization" {
        It "Provides a shared initializer for standalone Windows scripts" {
            $modulePath = Join-Path $PSScriptRoot "..\lib\ScriptBootstrap.psm1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Initialize-OpenPathScriptSession',
                '[string[]]$DependentModules = @()',
                '[string[]]$RequiredCommands = @()',
                '[string]$ScriptName = ''OpenPath script''',
                '$orderedModules = @($DependentModules)',
                'Import-Module (Join-Path $OpenPathRoot "lib\$moduleName.psm1") -Force -Global',
                'Import-Module (Join-Path $OpenPathRoot ''lib\Common.psm1'') -Global',
                'failed to import required commands',
                'Export-ModuleMember -Function @('
            )
        }

        It "Keeps firewall commands available after browser-dependent module imports" {
            $modulePath = Join-Path $PSScriptRoot "..\lib\ScriptBootstrap.psm1"
            Import-Module $modulePath -Force

            {
                Initialize-OpenPathScriptSession `
                    -OpenPathRoot (Join-Path $PSScriptRoot '..') `
                    -DependentModules @('DNS', 'Firewall', 'Browser', 'CaptivePortal', 'AppControl') `
                    -RequiredCommands @(
                    'Get-OpenPathConfig',
                    'Update-AcrylicHost',
                    'Remove-OpenPathFirewall',
                    'Test-FirewallActive',
                    'Remove-BrowserPolicy',
                    'Test-OpenPathCaptivePortalState',
                    'Set-OpenPathNonAdminAppControl'
                ) `
                    -ScriptName 'test-bootstrap'
            } | Should -Not -Throw
        }
    }
}

Describe "SSE Listener" {
    Context "Script existence" {
        It "Start-SSEListener.ps1 exists" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            Test-Path $scriptPath | Should -BeTrue
        }

        It "Keeps parser-sensitive messages ASCII-only" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            $content = Get-Content $scriptPath -Raw

            $content.Contains('—') | Should -BeFalse
        }

        It "Uses the shared standalone bootstrap helper and loads HTTP assembly support" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force',
                'Initialize-OpenPathScriptSession `',
                '-OpenPathRoot $OpenPathRoot',
                '-RequiredCommands @(',
                '-ScriptName ''Start-SSEListener.ps1''',
                "Add-Type -AssemblyName 'System.Net.Http' -ErrorAction Stop",
                "[System.Reflection.Assembly]::Load('System.Net.Http')",
                '[System.Net.Http.HttpClientHandler]::new()'
            )
        }
    }

    Context "Update process triggering" {
        It "runs the shared OpenPath update runtime directly for SSE-triggered local policy refreshes" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\Update.Runtime.psm1" -Force',
                'Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $OpenPathRoot',
                '[int]$exitCode = Invoke-OpenPathUpdateCycle',
                'SSE: Starting in-process OpenPath update',
                'SSE: In-process OpenPath update completed'
            )

            $content | Should -Not -Match 'Start-ScheduledTask\s+-TaskName\s+''OpenPath-Update'''
        }

        It "does not rely on detached PowerShell launchers for SSE-triggered updates" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Start-OpenPathSseUpdateProcess',
                'SSE: In-process OpenPath update failed'
            )

            $content | Should -Not -Match '\.ArgumentList\.Add'
            $content | Should -Not -Match 'Start-Job\s+-ScriptBlock'
            $content | Should -Not -Match 'Get-Job\s+-Name'
            $content | Should -Not -Match '\[System\.Diagnostics\.ProcessStartInfo\]::new'
            $content | Should -Not -Match '\[System\.Diagnostics\.Process\]::Start'
        }

        It "queues one delayed catch-up update when whitelist changes arrive during cooldown" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'New-SseCoalescerState',
                'function Start-OpenPathSseUpdateProcess',
                'Start-OpenPathSseUpdateProcess -DelaySeconds',
                'Start-Sleep -Seconds',
                'SSE: Queuing delayed update'
            )
        }

        It "logs SSE update process boundaries for production diagnostics" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Start-SSEListener.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'SSE: Starting in-process OpenPath update',
                'SSE: In-process OpenPath update completed',
                'SSE: In-process OpenPath update failed'
            )
        }
    }
}

Describe "Update Runtime" {
    Context "Reusable update cycle" {
        It "exposes the OpenPath update cycle as a reusable runtime function" {
            $modulePath = Join-Path $PSScriptRoot "..\lib\Update.Runtime.psm1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Initialize-OpenPathUpdateRuntimeSession',
                '$script:OpenPathUpdateRuntimeSessionInitialized',
                'function Invoke-OpenPathUpdateCycle',
                'function Invoke-OpenPathRuntimeDependencyFastApply',
                '[string]$OpenPathRoot = (Resolve-OpenPathWindowsRoot)',
                '$OpenPathRoot = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot',
                '[string]$UpdateMutexName = ''Global\OpenPathUpdateLock''',
                '$null = Backup-OpenPathWhitelistState',
                '$null = Handle-OpenPathWhitelistApply',
                'Write-OpenPathLog "=== Starting openpath update ==="',
                'return [int]$exitCode',
                "'Initialize-OpenPathUpdateRuntimeSession'",
                "'Invoke-OpenPathUpdateCycle'",
                "'Invoke-OpenPathRuntimeDependencyFastApply'"
            )
        }

        It "keeps Update-OpenPath.ps1 as a thin wrapper around the reusable runtime" {
            $scriptPath = Join-Path $PSScriptRoot "..\scripts\Update-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\Update.Runtime.psm1" -Force',
                '$exitCode = Invoke-OpenPathUpdateCycle -OpenPathRoot $OpenPathRoot',
                'exit $exitCode'
            )

            $content | Should -Not -Match '\[System\.Threading\.Mutex\]::new'
            $content | Should -Not -Match 'Handle-OpenPathWhitelistApply'
        }
    }
}

Describe "TaskRunner schtasks errors" {
    It "returns a failed result when schtasks writes an error under ErrorActionPreference Stop" {
        $runnerPath = Join-Path $PSScriptRoot "..\lib\internal\TaskRunner.ps1"
        . $runnerPath
        $previousErrorActionPreference = $ErrorActionPreference
        try {
            function global:schtasks.exe {
                param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
                Write-Error 'ERROR: The specified task name does not exist.'
                $global:LASTEXITCODE = 1
            }
            $ErrorActionPreference = 'Stop'
            $runner = New-OpenPathSchtasksRunner
            $result = & $runner.RunTask 'OpenPath-Update'
        }
        finally {
            $ErrorActionPreference = $previousErrorActionPreference
            Remove-Item -Path Function:\schtasks.exe -ErrorAction SilentlyContinue
        }

        $result.success | Should -BeFalse
        $result.exitCode | Should -Be 1
        $result.error | Should -Match 'schtasks exit code 1'
    }
}
