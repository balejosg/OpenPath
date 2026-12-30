Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Installer" {
    BeforeAll {
        # Rollback looks for AppControl.psm1 next to the installer and, when it finds it,
        # runs it against the real machine. Tests load the cleanup code from a copy that
        # has no owner module unless they stage a fake one.
        function script:Copy-OpenPathInstallerCleanupPackage {
            param([Parameter(Mandatory = $true)][string]$Destination)

            foreach ($folder in @('install', 'internal')) {
                $target = Join-Path $Destination "lib\$folder"
                New-Item -ItemType Directory -Path $target -Force | Out-Null
                Copy-Item -Path (Join-Path $PSScriptRoot "..\lib\$folder\*.ps1") -Destination $target -Force
            }
            return (Join-Path $Destination 'lib\install\Installer.Cleanup.ps1')
        }
    }

    Context "Phase pipeline" {
        BeforeAll {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Plan.ps1")
        }

        It "Builds the installer plan in execution order while preserving public parameter inputs" {
            $inputParameters = @{
                WhitelistUrl = 'https://allow.example.test'
                SkipAcrylic = $true
                SkipPreflight = $true
                Classroom = 'math'
                ApiUrl = 'https://api.example.test'
                RegistrationToken = 'reg-secret'
                EnrollmentToken = ''
                ClassroomId = ''
                MachineName = 'student-01'
                FirefoxExtensionId = 'openpath@example'
                FirefoxExtensionInstallUrl = 'https://addons.example/openpath.xpi'
                Unattended = $true
                HealthApiSecret = 'health-secret'
                EnforceManagedBrowserBoundary = $true
                ApprovedStudentBrowsers = @('Firefox')
                BrowserCleanupMode = 'ReportOnly'
                TimingOutputPath = 'C:\OpenPath\timing.json'
            }

            $plan = New-OpenPathInstallPlan -Parameters $inputParameters -OpenPathRoot 'C:\OpenPath' -ScriptDir 'C:\pkg\windows'

            $plan.Type | Should -Be 'OpenPathInstallPlan'
            @($plan.Phases.Name) | Should -Be @(
                'system-support',
                'existing-install-cleanup',
                'preflight',
                'smart-app-control',
                'firefox-install',
                'directories',
                'runtime',
                'offline-payload-verification',
                'configuration',
                'acrylic',
                'acrylic-configuration',
                'local-dns',
                'enrollment',
                'native-host',
                'first-update',
                'scheduled-tasks',
                'app-control',
                'firefox-managed-extension-ready',
                'realtime-updates',
                'browser-inventory',
                'integrity',
                'timing',
                'summary',
                'privacy-notice',
                'sac-native-host-notice',
                'app-control-edition-notice'
            )
            $plan.Context.OpenPathRoot | Should -Be 'C:\OpenPath'
            $plan.Context.ScriptDir | Should -Be 'C:\pkg\windows'
            $plan.Parameters.WhitelistUrl | Should -Be 'https://allow.example.test'
            $plan.Parameters.BrowserCleanupMode | Should -Be 'ReportOnly'
            ($plan.Phases | Where-Object Name -eq 'firefox-managed-extension-ready').RecoveryHint |
                Should -Be 'Check Firefox Release installation and executable discovery; if ExtensionSettings is owned by a domain GPO or MDM, add the OpenPath entry printed above to that policy.'
        }

        It "Returns structured success and failure results for installer phases" {
            $success = Invoke-OpenPathInstallPhase -Phase ([pscustomobject]@{
                    Name = 'configuration'
                    Step = 3
                    TotalSteps = 7
                    Status = 'Creating configuration'
                    Inputs = @{ WhitelistUrl = 'https://allow.example.test'; RegistrationToken = 'secret-token' }
                    RecoveryHint = 'Check installer configuration inputs.'
                    Action = { param($Context) $Context.Value = 42 }
                }) -Context ([pscustomobject]@{ Value = 0 })

            $success.Type | Should -Be 'OpenPathInstallResult'
            $success.Name | Should -Be 'configuration'
            $success.Success | Should -BeTrue
            $success.Status | Should -Be 'success'
            $success.DurationMs | Should -BeGreaterOrEqual 0
            $success.Inputs.WhitelistUrl | Should -Be 'https://allow.example.test'
            $success.Inputs.RegistrationToken | Should -Be '<redacted>'
            $success.Error | Should -BeNullOrEmpty

            $failure = Invoke-OpenPathInstallPhase -Phase ([pscustomobject]@{
                    Name = 'enrollment'
                    Step = 9
                    TotalSteps = 7
                    Status = 'Registrando equipo'
                    Inputs = @{ EnrollmentToken = 'enroll-secret'; MachineName = 'student-01' }
                    RecoveryHint = 'Re-run enrollment after checking API URL and token.'
                    Action = { throw 'registration failed' }
                }) -Context ([pscustomobject]@{})

            $failure.Type | Should -Be 'OpenPathInstallResult'
            $failure.Name | Should -Be 'enrollment'
            $failure.Success | Should -BeFalse
            $failure.Status | Should -Be 'failed'
            $failure.Inputs.EnrollmentToken | Should -Be '<redacted>'
            $failure.Inputs.MachineName | Should -Be 'student-01'
            $failure.Error.Message | Should -BeLike '*registration failed*'
            $failure.Error.Category | Should -Not -BeNullOrEmpty
            $failure.RecoveryHint | Should -Be 'Re-run enrollment after checking API URL and token.'
        }

        It "Writes phase durations next to the timed steps in the installer timing file" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Progress.ps1")
            $script:OpenPathInstallTimingRecords = @([pscustomobject]@{
                    name = 'acrylic'; status = 'success'; startedAt = '2026-12-16T10:00:00.0000000Z'
                    endedAt = '2026-12-16T10:00:01.0000000Z'; durationMs = 1000; durationSeconds = 1.0; error = $null
                })
            $script:OpenPathInstallPhaseResults = @(
                Invoke-OpenPathInstallPhase -Phase ([pscustomobject]@{
                        Name = 'runtime'; Inputs = @{}; RecoveryHint = ''
                        Action = { Start-Sleep -Milliseconds 30 }
                    })
                Invoke-OpenPathInstallPhase -Phase ([pscustomobject]@{
                        Name = 'native-host'; Inputs = @{}; RecoveryHint = ''
                        Action = { throw 'compile failed' }
                    })
            )
            $timingPath = Join-Path $TestDrive 'install-timing.json'

            Save-OpenPathInstallTiming -Path $timingPath

            $records = @((Get-Content -LiteralPath $timingPath -Raw | ConvertFrom-Json))
            @($records.name) | Should -Be @('acrylic', 'phase:runtime', 'phase:native-host')
            $runtime = $records | Where-Object name -eq 'phase:runtime'
            $runtime.kind | Should -Be 'phase'
            $runtime.status | Should -Be 'success'
            [int]$runtime.durationMs | Should -BeGreaterOrEqual 30
            { [DateTime]::Parse([string]$runtime.startedAt, [Globalization.CultureInfo]::InvariantCulture) } | Should -Not -Throw
            ($records | Where-Object name -eq 'phase:native-host').status | Should -Be 'failed'
            ($records | Where-Object name -eq 'acrylic').kind | Should -Be 'step'
        }

        It "Keeps Install-OpenPath public parameters compatible while using the phase pipeline helper" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '[string]$WhitelistUrl = ""',
                '[switch]$SkipAcrylic',
                '[switch]$SkipPreflight',
                '[string]$Classroom = ""',
                '[string]$ApiUrl = ""',
                '[string]$RegistrationToken = ""',
                '[string]$EnrollmentToken = ""',
                '[string]$ClassroomId = ""',
                '[string]$MachineName = ""',
                '[string]$FirefoxExtensionId = ""',
                '[string]$FirefoxExtensionInstallUrl = ""',
                '[switch]$Unattended',
                '[string]$HealthApiSecret = ""',
                '[switch]$EnforceManagedBrowserBoundary',
                '[string[]]$ApprovedStudentBrowsers = @(''Firefox'')',
                '[string]$BrowserCleanupMode = ''ReportOnly''',
                '[string]$TimingOutputPath = ""',
                'Installer.Plan.ps1',
                'New-OpenPathInstallPlan',
                'Invoke-OpenPathPlannedPhase'
            )
        }

        It "Executes representative installer phases through structured phase results" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $phaseNames = @(
                'system-support',
                'firefox-install',
                'configuration',
                'acrylic',
                'scheduled-tasks',
                'enrollment',
                'native-host',
                'first-update',
                'app-control',
                'browser-inventory',
                'integrity',
                'timing',
                'summary',
                'privacy-notice',
                'sac-native-host-notice',
                'app-control-edition-notice'
            )

            foreach ($phaseName in $phaseNames) {
                $content | Should -Match "Invoke-OpenPathPlanned(?:Warning)?Phase -Name '$phaseName'"
            }
        }

        It "Treats Acrylic service and configuration failures as fatal before local DNS" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Acrylic is installed but the AcrylicDNSProxySvc service could not be registered or started',
                'Acrylic installation failed or did not produce a running AcrylicDNSProxySvc service',
                '$acrylicConfigurationApplied = Set-AcrylicConfiguration -CaptivePortalDomains $CaptivePortalDomains -WhatIf:$WhatIfPreference',
                "throw 'Acrylic configuration failed'",
                "Invoke-OpenPathPlannedPhase -Name 'acrylic-configuration'",
                "Invoke-OpenPathPlannedPhase -Name 'local-dns'"
            )
            $content.IndexOf("Invoke-OpenPathPlannedPhase -Name 'acrylic-configuration'") | Should -BeLessThan $content.IndexOf("Invoke-OpenPathPlannedPhase -Name 'local-dns'")
        }

        It "keeps Acrylic installer failure evidence at bounded operation phases" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            foreach ($phase in @(
                    'acrylic-detect-existing',
                    'acrylic-resolve-manifest',
                'acrylic-install-local',
                'acrylic-ensure-service'
                )) {
                $content | Should -Match ([regex]::Escape($phase))
            }
        }

        It "Rolls back OpenPath-owned mutations through catchable installer failures delegating to Installer.Cleanup.ps1" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            # Install-OpenPath.ps1 must delegate exclusively to Installer.Cleanup.ps1 and not define its own orphaned Invoke-OpenPathInstallRollback
            $content | Should -Not -Match '(?m)^\s*function\s+Invoke-OpenPathInstallRollback\b'
            $content | Should -Match "Installer\.Cleanup\.ps1"

            Assert-ContentContainsAll -Content $content -Needles @(
                '$script:OpenPathInstallerMutated = $false',
                'Invoke-OpenPathInstallRollback -OpenPathRoot $OpenPathRoot',
                'Write-OpenPathInstallerFailureStatus',
                'trap {',
                'Assert-OpenPathInstallPhaseSucceeded'
            )
            $content | Should -Not -Match 'Assert-OpenPathInstallPhaseSucceeded[\s\S]*?exit 1'

            # Installer.Cleanup.ps1 is the sole canonical owner of Invoke-OpenPathInstallRollback and its cleanup steps
            $cleanupPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
            $cleanupContent = Get-Content $cleanupPath -Raw
            Assert-ContentContainsAll -Content $cleanupContent -Needles @(
                'function Invoke-OpenPathInstallRollback',
                'Stop-OpenPathInstallerScheduledTasks',
                'Restore-OpenPathInstallerDnsSettings',
                'Remove-OpenPathInstallerFirewallRules',
                'Remove-OpenPathInstallerAppLockerRules',
                'Remove-OpenPathInstallerRestrictedGroup',
                'Remove-OpenPathInstallerBrowserArtifacts',
                'Stop-OpenPathInstallerAcrylicService -KeepAcrylic',
                'Remove-Item -LiteralPath $configPath',
                '$script:OpenPathInstallRollbackResult',
                'VerifiedNonOperational'
            )

            # Installer.Plan.ps1 is the canonical owner of phase assertions and the phase runner
            $planPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Plan.ps1"
            $planContent = Get-Content $planPath -Raw
            Assert-ContentContainsAll -Content $planContent -Needles @(
                'function Assert-OpenPathInstallPhaseSucceeded',
                'throw "Installer phase failed: $($Result.Name)"',
                'function Invoke-OpenPathPlannedPhase',
                'function Get-OpenPathInstallPhaseFromPlan'
            )
        }

        It "Enforces that Install-OpenPath.ps1 does not duplicate phase runner functions" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content | Should -Not -Match '(?m)^\s*function\s+Invoke-OpenPathPlannedPhase\b'
            $content | Should -Not -Match '(?m)^\s*function\s+Get-OpenPathInstallPhaseFromPlan\b'
            $content | Should -Not -Match '(?m)^\s*function\s+Invoke-OpenPathPlannedWarningPhase\b'
            $content | Should -Not -Match '(?m)^\s*function\s+Assert-OpenPathInstallPhaseSucceeded\b'
        }

        It "Enforces that Install-OpenPath.ps1 does not duplicate Write-OpenPathInstallerFailureStatus" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $runtimePath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $runtimeContent = Get-Content $runtimePath -Raw

            $content | Should -Not -Match '(?m)^\s*function\s+Write-OpenPathInstallerFailureStatus\b'
            $runtimeContent | Should -Match '(?m)^\s*function\s+Write-OpenPathInstallerFailureStatus\b'
        }

        It "Enforces that Installer.Config.ps1 does not duplicate Write-OpenPathAtomicJsonFile" {
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            $content = Get-Content $configHelperPath -Raw

            $content | Should -Not -Match '(?m)^\s*function\s+Write-OpenPathAtomicJsonFile\b'
        }

        It "reports manual recovery when rollback lacks the AppControl owner module" {
            . (Copy-OpenPathInstallerCleanupPackage -Destination (Join-Path $TestDrive 'package-without-owner-module'))
            Get-Module -Name AppControl -All | Remove-Module -Force

            $root = Join-Path $TestDrive "rollback-lifecycle-test"
            $dataDir = Join-Path $root "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"

            if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Get-ScheduledTask { param($TaskName) } }
            if (-not (Get-Command Stop-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Stop-ScheduledTask { param($TaskName, $TaskPath) } }
            if (-not (Get-Command Unregister-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Unregister-ScheduledTask { param($TaskName, $TaskPath, [switch]$Confirm) } }
            if (-not (Get-Command Get-LocalGroup -ErrorAction SilentlyContinue)) { function global:Get-LocalGroup { param($Name) } }
            if (-not (Get-Command Remove-LocalGroup -ErrorAction SilentlyContinue)) { function global:Remove-LocalGroup { param($Name) } }
            if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Xml) } }
            if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy) } }

            $script:mockTasks = [System.Collections.Generic.List[string]]::new()
            $script:mockGroupPresent = $true
            $script:mockAppLockerRules = [System.Collections.Generic.List[string]]::new()

            Mock Get-ScheduledTask {
                param($TaskName)
                return @($script:mockTasks | ForEach-Object { [pscustomobject]@{ TaskName = $_; TaskPath = '\OpenPath\' } })
            }
            Mock Stop-ScheduledTask { param($TaskName, $TaskPath) }
            Mock Unregister-ScheduledTask {
                param($TaskName, $TaskPath, [switch]$Confirm)
                [void]$script:mockTasks.Remove($TaskName)
            }
            Mock Get-LocalGroup {
                param($Name)
                if ($script:mockGroupPresent) { return [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
                return $null
            }
            Mock Remove-LocalGroup {
                param($Name)
                $script:mockGroupPresent = $false
            }
            Mock Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Xml)
                $ruleNodes = ($script:mockAppLockerRules | ForEach-Object { "<FilePathRule Id=`"$([guid]::NewGuid())`" Name=`"OpenPath non-admin app control - $_`" Action=`"Deny`" UserOrGroupSid=`"S-1-5-32-545`"><Conditions><FilePathCondition Path=`"%OSDRIVE%\*`" /></Conditions></FilePathRule>" }) -join ''
                return "<AppLockerPolicy Version=`"1`"><RuleCollection Type=`"Exe`" EnforcementMode=`"Enabled`">$ruleNodes</RuleCollection></AppLockerPolicy>"
            }
            Mock Set-AppLockerPolicy {
                param($XMLPolicy)
                $script:mockAppLockerRules.Clear()
            }
            Mock Restore-OpenPathInstallerDnsSettings { }
            Mock Remove-OpenPathInstallerFirewallRules { }
            Mock Remove-OpenPathInstallerBrowserArtifacts { }
            Mock Stop-OpenPathInstallerAcrylicService { }
            Mock Remove-OpenPathInstallerAgentService { }
            Mock Test-OpenPathDnsLoopbackResolverPresent { $false }

            $script:OpenPathInstallerRollingBack = $false
            $script:OpenPathInstallRollbackResult = $null

            # 1. Configuration phase
            $phaseConfig = Invoke-OpenPathInstallPhase -Phase (New-OpenPathInstallPhase -Name 'configuration' -Action {
                $initialConfig = [ordered]@{
                    installState = 'installing'
                    appControlCommitState = 'pending'
                    enableNonAdminAppControl = $true
                    nonAdminAppControlMode = 'Enforced'
                    approvedStudentBrowsers = @('Firefox')
                }
                $initialConfig | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8
            })
            $phaseConfig.Success | Should -BeTrue
            Test-Path -LiteralPath $configPath | Should -BeTrue

            # 2. Scheduled-tasks phase
            $phaseTasks = Invoke-OpenPathInstallPhase -Phase (New-OpenPathInstallPhase -Name 'scheduled-tasks' -Action {
                $script:mockTasks.Add('OpenPath-Update')
                $script:mockTasks.Add('OpenPath-Watchdog')
            })
            $phaseTasks.Success | Should -BeTrue
            $script:mockTasks.Count | Should -Be 2

            # 3. App-control phase: configures boundary, commits security point
            $phaseAppControl = Invoke-OpenPathInstallPhase -Phase (New-OpenPathInstallPhase -Name 'app-control' -Action {
                $script:mockAppLockerRules.Add('BlockDownloads')
                $committed = Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json
                $committed.appControlCommitState = 'committed'
                $committed | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $configPath -Encoding UTF8
            })
            $phaseAppControl.Success | Should -BeTrue
            (Get-Content -LiteralPath $configPath -Raw | ConvertFrom-Json).appControlCommitState | Should -Be 'committed'

            # 4. Firefox-managed-extension-ready phase: throws failure
            $phaseFirefox = Invoke-OpenPathInstallPhase -Phase (New-OpenPathInstallPhase -Name 'firefox-managed-extension-ready' -Action {
                throw 'Firefox managed extension policy is not ready'
            })
            $phaseFirefox.Success | Should -BeFalse

            # 5. Rollback triggered
            $rollbackResult = Invoke-OpenPathInstallRollback -OpenPathRoot $root

            # 6. Host verified non-operational and clean
            $rollbackResult.Attempted | Should -BeTrue
            $rollbackResult.Success | Should -BeFalse
            $rollbackResult.VerifiedNonOperational | Should -BeFalse
            $rollbackResult.Errors.Count | Should -BeGreaterThan 0
            Test-Path -LiteralPath $configPath | Should -BeFalse
            $script:mockTasks.Count | Should -Be 0
            $script:mockGroupPresent | Should -BeFalse
            $script:mockAppLockerRules.Count | Should -Be 1
        }

        It "Refuses full health and degrades when interrupted install reboot occurs with pending commitState" {
            . (Join-Path $PSScriptRoot "..\lib\internal\Watchdog.Runtime.ps1")
            Import-Module (Join-Path $PSScriptRoot "..\lib\Browser.EnforcementStatus.psm1") -Force

            $interruptedConfig = [pscustomobject]@{
                installState = 'installing'
                appControlCommitState = 'pending'
                enableNonAdminAppControl = $true
                nonAdminAppControlMode = 'Enforced'
                approvedStudentBrowsers = @('Firefox')
                enableIntegrityChecks = $false
                enableAcrylic = $false
                enableLocalDns = $false
                whitelistUrl = 'https://example.com/whitelist'
                apiUrl = ''
                dnsHealthCheckDomain = 'example.com'
            }

            $status = InModuleScope Browser.EnforcementStatus -Parameters @{ Cfg = $interruptedConfig } {
                Get-OpenPathAppLockerStatus -Config $Cfg
            }
            $status | Should -Be 'Inactive'

            if (-not (Get-Command Write-OpenPathLog -ErrorAction SilentlyContinue)) { function global:Write-OpenPathLog { } }
            if (-not (Get-Command Increment-WatchdogFailCount -ErrorAction SilentlyContinue)) { function global:Increment-WatchdogFailCount { return 1 } }
            if (-not (Get-Command Reset-WatchdogFailCount -ErrorAction SilentlyContinue)) { function global:Reset-WatchdogFailCount { return 0 } }
            if (-not (Get-Command Get-OpenPathEndpointPolicyState -ErrorAction SilentlyContinue)) { function global:Get-OpenPathEndpointPolicyState { return [pscustomobject]@{ FailOpenActive = $false; ProtectedModeEligible = $true } } }
            if (-not (Get-Command Get-OpenPathWhitelistSectionsFromFile -ErrorAction SilentlyContinue)) { function global:Get-OpenPathWhitelistSectionsFromFile { return [pscustomobject]@{} } }
            if (-not (Get-Command Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks -ErrorAction SilentlyContinue)) { function global:Invoke-OpenPathCaptivePortalPassthroughEmergencyChecks { return [pscustomobject]@{ Issues = @() } } }
            if (-not (Get-Command Get-Service -ErrorAction SilentlyContinue)) { function global:Get-Service { return $null } }
            if (-not (Get-Command Test-OpenPathNonAdminAppControlActive -ErrorAction SilentlyContinue)) { function global:Test-OpenPathNonAdminAppControlActive { } }
            if (-not (Get-Command Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue)) { function global:Set-OpenPathNonAdminAppControl { } }

            $watchdogRoot = Join-Path $TestDrive "watchdog-interrupted-root"
            $watchdogData = Join-Path $watchdogRoot "data"
            New-Item -ItemType Directory -Path $watchdogData -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $watchdogData "whitelist.txt") -Value "allow test.example" -Encoding UTF8
            $staleFailsafeStatePath = Join-Path $watchdogData "stale-failsafe-state.json"

            Mock Test-OpenPathNonAdminAppControlActive { return $false }
            Mock Set-OpenPathNonAdminAppControl { return $false }
            # The checks start stopped tasks: not on a real machine.
            if (-not (Get-Command Start-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Start-ScheduledTask { param($TaskName) } }
            Mock Start-ScheduledTask { }

            $runtimeChecks = Invoke-OpenPathWatchdogChecks `
                -Config $interruptedConfig `
                -PortalModeActive $false `
                -CaptiveState 'Direct' `
                -OpenPathRoot $watchdogRoot `
                -StaleFailsafeStatePath $staleFailsafeStatePath `
                -GroupSyncFailed $false

            $outcome = Get-OpenPathWatchdogOutcome `
                -Config $interruptedConfig `
                -Issues $runtimeChecks.Issues `
                -RecoveryEligibleIssues $runtimeChecks.RecoveryEligibleIssues `
                -StaleFailsafeActive $false `
                -IntegrityTampered $false `
                -FailOpenActive $false `
                -PortalModeActive $false `
                -WatchdogFailCountPath (Join-Path $TestDrive 'watchdog-fails.txt') `
                -OpenPathRoot $watchdogRoot

            $outcome.Status | Should -Be 'DEGRADED'
            @($runtimeChecks.Issues) | Should -Contain 'AppControl commit state is uncommitted (pending)'
        }
    }

    Context "Atomic configuration writes" {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot "..\lib\Common.psm1") -Force -Global -ErrorAction Stop
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1")
        }

        It "creates new JSON file atomically and creates parent directories" {
            $testDir = Join-Path $TestDrive "atomic-create-test\sub\dir"
            $testFile = Join-Path $testDir "config.json"
            $data = [ordered]@{
                installState = 'installing'
                version = '2.5.0'
                settings = @{ enabled = $true; count = 10 }
            }

            Write-OpenPathAtomicJsonFile -Path $testFile -Data $data
            Test-Path -LiteralPath $testFile | Should -BeTrue

            $readBack = Get-Content -LiteralPath $testFile -Raw | ConvertFrom-Json
            $readBack.installState | Should -Be 'installing'
            $readBack.version | Should -Be '2.5.0'
            $readBack.settings.enabled | Should -BeTrue
            $readBack.settings.count | Should -Be 10

            # No temporary files left behind
            $orphans = @(Get-ChildItem -LiteralPath $testDir -Filter "*.tmp.*")
            $orphans.Count | Should -Be 0
        }

        It "atomically replaces existing JSON file without leaving orphaned files" {
            $testDir = Join-Path $TestDrive "atomic-replace-test"
            New-Item -ItemType Directory -Path $testDir -Force | Out-Null
            $testFile = Join-Path $testDir "config.json"

            Write-OpenPathAtomicJsonFile -Path $testFile -Data @{ stage = 'first'; value = 1 }
            $first = Get-Content -LiteralPath $testFile -Raw | ConvertFrom-Json
            $first.stage | Should -Be 'first'

            Write-OpenPathAtomicJsonFile -Path $testFile -Data @{ stage = 'second'; value = 2 }
            $second = Get-Content -LiteralPath $testFile -Raw | ConvertFrom-Json
            $second.stage | Should -Be 'second'
            $second.value | Should -Be 2

            @(Get-ChildItem -LiteralPath $testDir -Filter "*.tmp.*").Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.bak.*").Count | Should -Be 0
        }

        It "cleans up temporary files if write or replace fails" {
            $testDir = Join-Path $TestDrive "atomic-fail-test"
            New-Item -ItemType Directory -Path $testDir -Force | Out-Null

            # Attempt to write to a directory path as if it were a file
            { Write-OpenPathAtomicJsonFile -Path $testDir -Data @{ error = $true } } | Should -Throw

            @(Get-ChildItem -LiteralPath (Split-Path $testDir -Parent) -Filter "*.tmp.*").Count | Should -Be 0
        }

        It "writes temporary files in the same directory as the target destination" {
            $commonConfigPath = Join-Path $PSScriptRoot "..\lib\internal\Common.Config.ps1"
            $code = Get-Content $commonConfigPath -Raw
            $code | Should -Match '\$tempPath\s*=\s*"\$Path\.tmp\.'
            $code | Should -Match '\$backupPath\s*=\s*"\$Path\.bak\.'
        }

        It "retries an atomic text replace when Windows reports a transient sharing violation" {
            $testDir = Join-Path $TestDrive "atomic-text-retry-test"
            New-Item -ItemType Directory -Path $testDir -Force | Out-Null
            $testFile = Join-Path $testDir "whitelist.txt"
            Set-Content -LiteralPath $testFile -Value "old" -Encoding UTF8

            $global:OpenPathAtomicTextAttempts = 0
            Mock Invoke-OpenPathAtomicFileReplace -ModuleName Common {
                param($TempPath, $DestinationPath, $BackupPath)
                $global:OpenPathAtomicTextAttempts++
                if ($global:OpenPathAtomicTextAttempts -lt 3) {
                    throw [System.IO.IOException]::new('sharing violation')
                }
                [System.IO.File]::Replace($TempPath, $DestinationPath, $BackupPath, $true)
            }

            Write-OpenPathAtomicTextFile -Path $testFile -Content 'new line'

            $global:OpenPathAtomicTextAttempts | Should -Be 3
            (Get-Content -LiteralPath $testFile -Raw).Trim() | Should -Be 'new line'
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.tmp.*").Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.bak.*").Count | Should -Be 0
        }

        It "does not fall back to an in-place write when every atomic text attempt fails" {
            $testDir = Join-Path $TestDrive "atomic-text-exhaust-test"
            New-Item -ItemType Directory -Path $testDir -Force | Out-Null
            $testFile = Join-Path $testDir "whitelist.txt"
            Set-Content -LiteralPath $testFile -Value "ORIGINAL" -Encoding UTF8
            $originalBytes = [System.IO.File]::ReadAllBytes($testFile)

            Mock Invoke-OpenPathAtomicFileReplace -ModuleName Common {
                throw [System.IO.IOException]::new('persistent sharing violation')
            }

            { Write-OpenPathAtomicTextFile -Path $testFile -Content 'REPLACEMENT' -MaxAttempts 2 } |
                Should -Throw '*persistent sharing violation*'

            $currentBytes = [System.IO.File]::ReadAllBytes($testFile)
            [System.Linq.Enumerable]::SequenceEqual($originalBytes, $currentBytes) | Should -BeTrue
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.tmp.*").Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.bak.*").Count | Should -Be 0
        }

        It "does not implement non-atomic File.Copy or Copy-Item overwrite fallback" {
            $commonConfigPath = Join-Path $PSScriptRoot "..\lib\internal\Common.Config.ps1"
            $code = Get-Content $commonConfigPath -Raw
            $code | Should -Not -Match '\[System\.IO\.File\]::Copy'
            $code | Should -Not -Match '\bCopy-Item\b'
            $code | Should -Match '\.Flush\(\$true\)'
        }

        It "fails safely leaving old destination byte-for-byte unchanged when atomic write cannot proceed" {
            $testDir = Join-Path $TestDrive "atomic-preserve-test"
            New-Item -ItemType Directory -Path $testDir -Force | Out-Null
            $testFile = Join-Path $testDir "config.json"
            $originalContent = '{"installState":"complete","appControlCommitState":"committed","sentinel":"ORIGINAL_DATA_12345"}'
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($testFile, $originalContent, $utf8NoBom)
            $originalBytes = [System.IO.File]::ReadAllBytes($testFile)

            $invalidTarget = Join-Path $testFile "subfile.json"
            { Write-OpenPathAtomicJsonFile -Path $invalidTarget -Data @{ new = 'bad' } } | Should -Throw

            $currentBytes = [System.IO.File]::ReadAllBytes($testFile)
            [System.Linq.Enumerable]::SequenceEqual($originalBytes, $currentBytes) | Should -BeTrue
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.tmp.*").Count | Should -Be 0
        }

        It "preserves the old destination when File.Replace fails after the temp file is written" {
            $testDir = Join-Path $TestDrive "atomic-replace-failure-after-temp-test"
            New-Item -ItemType Directory -Path $testDir -Force | Out-Null
            $testFile = Join-Path $testDir "config.json"
            $originalContent = '{"installState":"complete","appControlCommitState":"committed","sentinel":"REPLACE_FAILURE_ORIGINAL"}'
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($testFile, $originalContent, $utf8NoBom)
            $originalBytes = [System.IO.File]::ReadAllBytes($testFile)

            Mock Invoke-OpenPathAtomicFileReplace {
                param($TempPath, $DestinationPath, $BackupPath)
                (Test-Path -LiteralPath $TempPath) | Should -BeTrue
                (Get-Content -LiteralPath $DestinationPath -Raw) | Should -Be $originalContent
                throw 'injected File.Replace failure'
            } -ModuleName Common

            {
                Write-OpenPathAtomicJsonFile -Path $testFile -Data @{ new = 'bad' }
            } | Should -Throw '*injected File.Replace failure*'

            $currentBytes = [System.IO.File]::ReadAllBytes($testFile)
            [System.Linq.Enumerable]::SequenceEqual($originalBytes, $currentBytes) | Should -BeTrue
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.tmp.*").Count | Should -Be 0
            @(Get-ChildItem -LiteralPath $testDir -Filter "*.bak.*").Count | Should -Be 0
        }
    }

    Context "Installer DNS engine step" {
        BeforeAll {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1")
        }

        BeforeEach {
            $script:engineCalls = 0
            function Invoke-OpenPathDnsEngineEnsure {
                $script:engineCalls++
                [pscustomobject]@{ Status = 'Skipped'; Engine = 'acrylic'; ReasonCode = 'dns-engine-no-whitelist' }
            }
            Mock Write-Host { }
        }

        It "shows the result of the switch in one line" {
            Invoke-OpenPathInstallerDnsEngineStep

            $script:engineCalls | Should -Be 1
            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter { "$Object" -eq '  DNS engine: acrylic (dns-engine-no-whitelist)' }
        }

        It "does nothing with -WhatIf" {
            Invoke-OpenPathInstallerDnsEngineStep -WhatIf

            $script:engineCalls | Should -Be 0
        }

        It "does not fail the installation when the switch throws" {
            function Invoke-OpenPathDnsEngineEnsure { throw 'engine step broke' }

            { Invoke-OpenPathInstallerDnsEngineStep } | Should -Not -Throw

            Should -Invoke Write-Host -Times 1 -Exactly -ParameterFilter {
                "$Object" -eq '  DNS engine: unchanged, the switch could not run: engine step broke'
            }
        }

        It "runs after the installation is marked complete and before the check list" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1") -Raw
            $summary = $content.Substring($content.IndexOf("Invoke-OpenPathPlannedPhase -Name 'summary'"))

            $step = $summary.IndexOf('Invoke-OpenPathInstallerDnsEngineStep')
            $step | Should -BeGreaterThan $summary.IndexOf('$config.installState = ''complete''')
            $step | Should -BeLessThan $summary.IndexOf('Write-OpenPathInstallerSummary')
            $content.IndexOf("Invoke-OpenPathPlannedPhase -Name 'integrity'") |
                Should -BeLessThan $content.IndexOf('Invoke-OpenPathInstallerDnsEngineStep')
        }
    }

    Context "Installer AppControl intent after the first update" {
        BeforeAll {
            # Same loading as Install-OpenPath.ps1: the AppControl module plus the
            # dot-sourced posture leaf that provides Get-OpenPathAppControlIntent.
            Import-Module (Join-Path $PSScriptRoot "..\lib\AppControl.psm1") -Force -Global -ErrorAction Stop
            . (Join-Path $PSScriptRoot "..\lib\internal\AppControl.Posture.ps1")
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1")

            function script:New-InstallerIntentRoot {
                param([string]$Name, [AllowNull()][object]$InstalledConfig, [string]$DesiredState = '')
                $root = Join-Path $TestDrive $Name
                $dataDir = Join-Path $root 'data'
                New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
                $utf8 = [System.Text.UTF8Encoding]::new($false)
                if ($null -ne $InstalledConfig) {
                    [System.IO.File]::WriteAllText((Join-Path $dataDir 'config.json'), ($InstalledConfig | ConvertTo-Json -Depth 8), $utf8)
                }
                if ($DesiredState) {
                    $state = [ordered]@{ DesiredState = $DesiredState; ListHash = ''; UpdatedAt = '2026-12-18T22:00:00.0000000Z' }
                    [System.IO.File]::WriteAllText((Join-Path $dataDir 'appcontrol-classroom-state.json'), ($state | ConvertTo-Json), $utf8)
                }
                return $root
            }

            $script:InstallerInMemoryConfig = [pscustomobject][ordered]@{
                enableNonAdminAppControl = $true
                nonAdminAppControlMode = 'Enforced'
                appControlProfile = 'ManagedBrowserCompatibility'
            }
        }

        It "uses the classroom list and free state that the first update wrote to config.json" {
            $installed = [pscustomobject][ordered]@{
                enableNonAdminAppControl = $true
                nonAdminAppControlMode = 'Enforced'
                appControlProfile = 'ManagedBrowserCompatibility'
                classroomAppControl = [pscustomobject][ordered]@{
                    available = $true
                    approvedApplications = @(
                        [pscustomobject][ordered]@{
                            publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                            productName = 'VISUAL STUDIO CODE'
                        }
                    )
                }
            }
            $root = New-InstallerIntentRoot -Name 'intent-free-with-app' -InstalledConfig $installed -DesiredState 'free'

            $intent = Get-OpenPathInstallerAppControlIntent -OpenPathRoot $root -FallbackConfig $script:InstallerInMemoryConfig

            $intent.Required | Should -BeTrue
            $intent.ClassroomFeatureActive | Should -BeTrue
            $intent.Mode | Should -Be 'AuditOnly'
            @($intent.ClassroomApplications | ForEach-Object { [string]$_.productName }) | Should -Be @('VISUAL STUDIO CODE')
            $intent.ClassroomListHash | Should -Be (Get-OpenPathAppControlIntent -Config $installed -OpenPathRoot $root).ClassroomListHash
        }

        It "falls back to the in-memory installer config when config.json is missing" {
            $root = New-InstallerIntentRoot -Name 'intent-no-config' -InstalledConfig $null

            $intent = Get-OpenPathInstallerAppControlIntent -OpenPathRoot $root -FallbackConfig $script:InstallerInMemoryConfig

            $intent.Required | Should -BeTrue
            $intent.ClassroomFeatureActive | Should -BeFalse
            $intent.Mode | Should -Be 'Enforced'
        }

        It "falls back to the in-memory installer config when config.json is unreadable" {
            $root = New-InstallerIntentRoot -Name 'intent-bad-config' -InstalledConfig $null
            [System.IO.File]::WriteAllText((Join-Path (Join-Path $root 'data') 'config.json'), '{ not json', [System.Text.UTF8Encoding]::new($false))

            $intent = Get-OpenPathInstallerAppControlIntent -OpenPathRoot $root -FallbackConfig $script:InstallerInMemoryConfig

            $intent.Mode | Should -Be 'Enforced'
        }
    }

    Context "Installer lifecycle failure injection and rollback" {
        BeforeAll {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Plan.ps1")
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1")
            $script:cleanupPackageRoot = Join-Path $TestDrive 'lifecycle-package'
            . (Copy-OpenPathInstallerCleanupPackage -Destination $script:cleanupPackageRoot)
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1")
            $script:stagedOwnerModulePath = Join-Path $script:cleanupPackageRoot 'lib\AppControl.psm1'
        }

        BeforeEach {
            # An owner module loaded by an earlier test would answer the residual MDM check.
            Get-Module -Name AppControl -All | Remove-Module -Force
            $script:mockTasks = [System.Collections.Generic.List[string]]::new()
            $script:mockGroupPresent = $false
            $script:mockAppLockerRules = [System.Collections.Generic.List[string]]::new()
            $script:OpenPathInstallerRollingBack = $false
            $script:OpenPathInstallRollbackResult = $null
            $script:OpenPathInstallPhaseResults = @()

            if (-not (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Get-ScheduledTask { param($TaskName) } }
            if (-not (Get-Command Stop-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Stop-ScheduledTask { param($TaskName, $TaskPath) } }
            if (-not (Get-Command Unregister-ScheduledTask -ErrorAction SilentlyContinue)) { function global:Unregister-ScheduledTask { param($TaskName, $TaskPath, [switch]$Confirm) } }
            if (-not (Get-Command Get-LocalGroup -ErrorAction SilentlyContinue)) { function global:Get-LocalGroup { param($Name) } }
            if (-not (Get-Command Remove-LocalGroup -ErrorAction SilentlyContinue)) { function global:Remove-LocalGroup { param($Name) } }
            if (-not (Get-Command Get-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Get-AppLockerPolicy { param([switch]$Local, [switch]$Xml) } }
            if (-not (Get-Command Set-AppLockerPolicy -ErrorAction SilentlyContinue)) { function global:Set-AppLockerPolicy { param($XMLPolicy) } }

            Mock Get-ScheduledTask {
                param($TaskName)
                return @($script:mockTasks | ForEach-Object { [pscustomobject]@{ TaskName = $_; TaskPath = '\OpenPath\' } })
            }
            Mock Stop-ScheduledTask { param($TaskName, $TaskPath) }
            Mock Unregister-ScheduledTask {
                param($TaskName, $TaskPath, [switch]$Confirm)
                [void]$script:mockTasks.Remove($TaskName)
            }
            Mock Get-LocalGroup {
                param($Name)
                if ($script:mockGroupPresent) { return [pscustomobject]@{ Name = 'OpenPath-Restricted' } }
                return $null
            }
            Mock Remove-LocalGroup {
                param($Name)
                $script:mockGroupPresent = $false
            }
            Mock Get-AppLockerPolicy {
                param([switch]$Local, [switch]$Xml)
                $ruleNodes = ($script:mockAppLockerRules | ForEach-Object { "<FilePathRule Id=`"$([guid]::NewGuid())`" Name=`"OpenPath non-admin app control - $_`" Action=`"Deny`" UserOrGroupSid=`"S-1-5-32-545`"><Conditions><FilePathCondition Path=`"%OSDRIVE%\*`" /></Conditions></FilePathRule>" }) -join ''
                return "<AppLockerPolicy Version=`"1`"><RuleCollection Type=`"Exe`" EnforcementMode=`"Enabled`">$ruleNodes</RuleCollection></AppLockerPolicy>"
            }
            Mock Set-AppLockerPolicy {
                param($XMLPolicy)
                $script:mockAppLockerRules.Clear()
            }
            Mock Restore-OpenPathInstallerDnsSettings { }
            Mock Remove-OpenPathInstallerFirewallRules { }
            Mock Remove-OpenPathInstallerBrowserArtifacts { }
            Mock Stop-OpenPathInstallerAcrylicService { }
            Mock Remove-OpenPathInstallerAgentService { }
            Mock Test-OpenPathDnsLoopbackResolverPresent { $false }
        }

        AfterEach {
            $env:OPENPATH_TEST_ENVIRONMENT = $null
            $env:OPENPATH_TEST_FAIL_PHASE = $null
            $env:OPENPATH_TEST_FAIL_AFTER_PHASE = $null
            Get-Module -Name AppControl -All | Remove-Module -Force
            Remove-Item -LiteralPath $script:stagedOwnerModulePath -Force -ErrorAction SilentlyContinue
            Remove-Variable -Name OpenPathTestAppLockerRules -Scope Global -ErrorAction SilentlyContinue
        }

        It "rolls back completely when failure is injected at firefox-managed-extension-ready after app-control" {
            # The owner module next to the installer does the AppLocker removal.
            $global:OpenPathTestAppLockerRules = $script:mockAppLockerRules
            Set-Content -LiteralPath $script:stagedOwnerModulePath -Encoding utf8 -Value @'
function Test-OpenPathAppControlMdmPolicyPresent { param($OpenPathRoot) return $false }
function Remove-OpenPathNonAdminAppControl {
    [CmdletBinding(SupportsShouldProcess)]
    param($OpenPathRoot)
    $global:OpenPathTestAppLockerRules.Clear()
    return $true
}
'@
            $root = Join-Path $TestDrive "inject-fail-firefox"
            $dataDir = Join-Path $root "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"
            $statusPath = Join-Path $dataDir "failure-status"

            $plan = New-OpenPathInstallPlan -Parameters @{ EnforceManagedBrowserBoundary = $true } -ScriptDir $PSScriptRoot -OpenPathRoot $root

            # Execute configuration phase
            Invoke-OpenPathPlannedPhase -Name 'configuration' -Plan $plan -Action {
                Write-OpenPathAtomicJsonFile -Path $configPath -Data @{
                    installState = 'installing'
                    appControlCommitState = 'pending'
                }
            }

            # Execute scheduled-tasks phase
            Invoke-OpenPathPlannedPhase -Name 'scheduled-tasks' -Plan $plan -Action {
                $script:mockTasks.Add('OpenPath-Update')
                $script:mockTasks.Add('OpenPath-Watchdog')
            }

            # Execute app-control phase
            Invoke-OpenPathPlannedPhase -Name 'app-control' -Plan $plan -Action {
                $script:mockGroupPresent = $true
                $script:mockAppLockerRules.Add('BlockDownloads')
                Write-OpenPathAtomicJsonFile -Path $configPath -Data @{
                    installState = 'installing'
                    appControlCommitState = 'committed'
                }
            }

            $script:mockGroupPresent | Should -BeTrue
            $script:mockAppLockerRules.Count | Should -Be 1
            $script:mockTasks.Count | Should -Be 2

            # Inject failure at firefox-managed-extension-ready
            $env:OPENPATH_TEST_ENVIRONMENT = '1'
            $env:OPENPATH_TEST_FAIL_PHASE = 'firefox-managed-extension-ready'

            $caughtError = $null
            try {
                Invoke-OpenPathPlannedPhase -Name 'firefox-managed-extension-ready' -Plan $plan -Action { }
            }
            catch {
                $caughtError = $_
                $rollback = Invoke-OpenPathInstallRollback -OpenPathRoot $root
                Write-OpenPathInstallerFailureStatus -Path $statusPath -Phase 'firefox-managed-extension-ready' -RollbackAttempted $true -RollbackResult $rollback
            }

            $caughtError | Should -Not -BeNullOrEmpty
            $caughtError.Exception.Message | Should -Match 'Injected test failure at phase: firefox-managed-extension-ready'

            # Rollback verification
            @($rollback).Count | Should -Be 1
            $rollback.Attempted | Should -BeTrue
            $script:OpenPathInstallRollbackResult.Success | Should -BeTrue
            $script:OpenPathInstallRollbackResult.VerifiedNonOperational | Should -BeTrue
            $script:OpenPathInstallRollbackResult.Errors.Count | Should -Be 0
            Test-Path -LiteralPath $configPath | Should -BeFalse
            $script:mockTasks.Count | Should -Be 0
            $script:mockGroupPresent | Should -BeFalse
            $script:mockAppLockerRules.Count | Should -Be 0

            # Status file verification
            Test-Path -LiteralPath "$statusPath.json" | Should -BeTrue
            $statusJson = Get-Content -LiteralPath "$statusPath.json" -Raw | ConvertFrom-Json
            $statusJson.Phase | Should -Be 'firefox-managed-extension-ready'
            $statusJson.RollbackAttempted | Should -BeTrue
            $statusJson.RollbackResult.VerifiedNonOperational | Should -BeTrue
        }

        It "rolls back cleanly without errors when failure is injected before app-control (scheduled-tasks)" {
            $root = Join-Path $TestDrive "inject-fail-pre-appcontrol"
            $dataDir = Join-Path $root "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"
            $statusPath = Join-Path $dataDir "failure-status"

            $plan = New-OpenPathInstallPlan -Parameters @{ EnforceManagedBrowserBoundary = $true } -ScriptDir $PSScriptRoot -OpenPathRoot $root

            Invoke-OpenPathPlannedPhase -Name 'configuration' -Plan $plan -Action {
                Write-OpenPathAtomicJsonFile -Path $configPath -Data @{
                    installState = 'installing'
                    appControlCommitState = 'pending'
                }
            }

            # Inject failure at scheduled-tasks (before app-control)
            $env:OPENPATH_TEST_ENVIRONMENT = '1'
            $env:OPENPATH_TEST_FAIL_PHASE = 'scheduled-tasks'

            $caughtError = $null
            try {
                Invoke-OpenPathPlannedPhase -Name 'scheduled-tasks' -Plan $plan -Action {
                    $script:mockTasks.Add('OpenPath-Update')
                }
            }
            catch {
                $caughtError = $_
                $rollback = Invoke-OpenPathInstallRollback -OpenPathRoot $root
                Write-OpenPathInstallerFailureStatus -Path $statusPath -Phase 'scheduled-tasks' -RollbackAttempted $true -RollbackResult $rollback
            }

            $caughtError | Should -Not -BeNullOrEmpty
            $caughtError.Exception.Message | Should -Match 'Injected test failure at phase: scheduled-tasks'

            $script:OpenPathInstallRollbackResult.Attempted | Should -BeTrue
            $script:OpenPathInstallRollbackResult.Success | Should -BeTrue
            $script:OpenPathInstallRollbackResult.VerifiedNonOperational | Should -BeTrue
            $script:OpenPathInstallRollbackResult.Errors.Count | Should -Be 0
            Test-Path -LiteralPath $configPath | Should -BeFalse
            $script:mockGroupPresent | Should -BeFalse
            $script:mockAppLockerRules.Count | Should -Be 0
        }

        It "rolls back committed security state when failure is injected immediately after app-control" {
            # No owner module: the AppLocker rules stay and manual recovery is reported.
            $root = Join-Path $TestDrive "inject-fail-after-appcontrol"
            $dataDir = Join-Path $root "data"
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir "config.json"
            $statusPath = Join-Path $dataDir "failure-status"

            $plan = New-OpenPathInstallPlan -Parameters @{ EnforceManagedBrowserBoundary = $true } -ScriptDir $PSScriptRoot -OpenPathRoot $root

            Invoke-OpenPathPlannedPhase -Name 'configuration' -Plan $plan -Action {
                Write-OpenPathAtomicJsonFile -Path $configPath -Data @{
                    installState = 'installing'
                    appControlCommitState = 'pending'
                }
            }

            Invoke-OpenPathPlannedPhase -Name 'scheduled-tasks' -Plan $plan -Action {
                $script:mockTasks.Add('OpenPath-Update')
            }

            # Inject failure immediately AFTER app-control completes
            $env:OPENPATH_TEST_ENVIRONMENT = '1'
            $env:OPENPATH_TEST_FAIL_AFTER_PHASE = 'app-control'

            $caughtError = $null
            try {
                Invoke-OpenPathPlannedPhase -Name 'app-control' -Plan $plan -Action {
                    $script:mockGroupPresent = $true
                    $script:mockAppLockerRules.Add('BlockDownloads')
                    Write-OpenPathAtomicJsonFile -Path $configPath -Data @{
                        installState = 'installing'
                        appControlCommitState = 'committed'
                    }
                }
            }
            catch {
                $caughtError = $_
                $rollback = Invoke-OpenPathInstallRollback -OpenPathRoot $root
                Write-OpenPathInstallerFailureStatus -Path $statusPath -Phase $script:OpenPathInstallerCurrentPhase -RollbackAttempted $true -RollbackResult $rollback
            }

            $caughtError | Should -Not -BeNullOrEmpty
            $caughtError.Exception.Message | Should -Match 'Injected test failure immediately after phase: app-control'
            $script:OpenPathInstallerCurrentPhase | Should -Be 'post-app-control'

            $script:OpenPathInstallRollbackResult.Attempted | Should -BeTrue
            $script:OpenPathInstallRollbackResult.Success | Should -BeFalse
            $script:OpenPathInstallRollbackResult.VerifiedNonOperational | Should -BeFalse
            @($script:OpenPathInstallRollbackResult.Errors) -join ' | ' | Should -Match 'applocker: .*manual recovery is required'
            Test-Path -LiteralPath $configPath | Should -BeFalse
            $script:mockGroupPresent | Should -BeFalse
            $script:mockAppLockerRules.Count | Should -Be 1
            $script:mockTasks.Count | Should -Be 0

            $statusJson = Get-Content -LiteralPath "$statusPath.json" -Raw | ConvertFrom-Json
            $statusJson.Phase | Should -Be 'post-app-control'
            $statusJson.RollbackAttempted | Should -BeTrue
            $statusJson.RollbackResult.VerifiedNonOperational | Should -BeFalse
        }
    }

    Context "Real Install-OpenPath entrypoint failure injection and trap execution" {
        BeforeAll {
            function New-OpenPathRealInstallerFailureChildScript {
                param(
                    [Parameter(Mandatory = $true)][string]$TestDir,
                    [Parameter(Mandatory = $true)][string]$InstallerPath,
                    [Parameter(Mandatory = $true)][string]$FailureStatus,
                    [Parameter(Mandatory = $true)][string]$EvidenceDir,
                    [string]$FailurePhase = '',
                    [string]$FailureAfterPhase = ''
                )

                $failureEnvironment = if ($FailurePhase) {
                    "`$env:OPENPATH_TEST_FAIL_PHASE = '$FailurePhase'`n`$env:OPENPATH_TEST_FAIL_AFTER_PHASE = `$null"
                }
                else {
                    "`$env:OPENPATH_TEST_FAIL_PHASE = `$null`n`$env:OPENPATH_TEST_FAIL_AFTER_PHASE = '$FailureAfterPhase'"
                }

                return @"
`$ErrorActionPreference = 'Stop'
`$env:OPENPATH_WINDOWS_ROOT = '$TestDir'
`$env:OPENPATH_TEST_ENVIRONMENT = '1'
$failureEnvironment

if (-not (Get-PSDrive -Name C -ErrorAction SilentlyContinue)) {
    New-PSDrive -Name C -PSProvider FileSystem -Root (Split-Path '$TestDir' -Parent) | Out-Null
}

`$tracePath = Join-Path '$EvidenceDir' 'trace.log'
`$taskStatePath = Join-Path '$EvidenceDir' 'tasks.state'
`$groupStatePath = Join-Path '$EvidenceDir' 'group.state'
`$appLockerStatePath = Join-Path '$EvidenceDir' 'applocker.xml'
`$studentSid = 'S-1-5-21-253-1001'
`$adminSid = 'S-1-5-21-253-500'
`$restrictedSid = 'S-1-5-21-253-1002'

New-Item -ItemType Directory -Path '$EvidenceDir' -Force | Out-Null
Set-Content -LiteralPath `$tracePath -Value '' -Encoding ascii
Set-Content -LiteralPath `$taskStatePath -Value '' -Encoding ascii
Set-Content -LiteralPath `$groupStatePath -Value 'absent' -Encoding ascii
Set-Content -LiteralPath `$appLockerStatePath -Value '<AppLockerPolicy Version="1" />' -Encoding utf8
`$global:MockGroupExists = `$false
`$global:MockRestrictedMembers = [System.Collections.Generic.List[string]]::new()
`$global:MockPolicyConverterEnabled = `$false
`$global:MockPolicyConverterLastRunTime = [datetime]'2026-09-14T10:00:00Z'
`$global:MockPolicyConverterLastTaskResult = 0
`$probeFixtureRoot = Join-Path (Split-Path '$TestDir' -Parent) ("appcontrol-probes-" + (Split-Path '$TestDir' -Leaf))
`$probeProfileRoot = Join-Path `$probeFixtureRoot 'student-profile'
`$probeSystemRoot = Join-Path `$probeFixtureRoot 'windows'
`$probeSourcePath = Join-Path (Join-Path `$probeSystemRoot 'System32') 'cmd.exe'
`$probeProgramFilesRoot = Join-Path `$probeFixtureRoot 'program-files'
`$probeProgramFilesX86Root = Join-Path `$probeFixtureRoot 'program-files-x86'
`$probeEdgePath = Join-Path `$probeProgramFilesRoot 'Microsoft\Edge\Application\msedge.exe'
`$probeFirefoxPath = Join-Path `$probeProgramFilesX86Root 'Mozilla Firefox\firefox.exe'
New-Item -ItemType Directory -Path `$probeProfileRoot, (Split-Path `$probeSourcePath -Parent) -Force | Out-Null
New-Item -ItemType Directory -Path (Split-Path `$probeEdgePath -Parent), (Split-Path `$probeFirefoxPath -Parent) -Force | Out-Null
[System.IO.File]::WriteAllBytes(`$probeSourcePath, [byte[]](0x4d, 0x5a, 0x90, 0x00))
[System.IO.File]::Copy(`$probeSourcePath, `$probeEdgePath, `$true)
[System.IO.File]::Copy(`$probeSourcePath, `$probeFirefoxPath, `$true)
`$env:SystemRoot = `$probeSystemRoot
`$env:ProgramFiles = `$probeProgramFilesRoot
`${env:ProgramFiles(x86)} = `$probeProgramFilesX86Root

function global:Add-OpenPathInstallerTestTrace {
    param([Parameter(Mandatory = `$true)][string]`$Value)
    Add-Content -LiteralPath `$tracePath -Value `$Value -Encoding ascii
}

function global:Get-OpenPathInstallerTestState {
    param([Parameter(Mandatory = `$true)][string]` `$Path)
    if (-not (Test-Path -LiteralPath `$Path)) { return @() }
    return @(Get-Content -LiteralPath `$Path -ErrorAction SilentlyContinue | Where-Object { -not [string]::IsNullOrWhiteSpace(`$_) })
}

function global:Set-OpenPathInstallerTestState {
    param(
        [Parameter(Mandatory = `$true)][string]` `$Path,
        [object[]]` `$Values = @()
    )
    `$cleanValues = @(`$Values | Where-Object { -not [string]::IsNullOrWhiteSpace([string]`$_) })
    if (`$cleanValues.Count -gt 0) {
        Set-Content -LiteralPath `$Path -Value `$cleanValues -Encoding ascii
    }
    else {
        Set-Content -LiteralPath `$Path -Value '' -Encoding ascii
    }
}

`$global:OpenPathInstallerProtectedRegistrySuffixes = @(
    'SOFTWARE\Mozilla\NativeMessagingHosts\whitelist_native_host',
    'SOFTWARE\WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host',
    'SOFTWARE\Policies\Mozilla\Firefox',
    'SOFTWARE\Policies\Google\Chrome',
    'SOFTWARE\Policies\Microsoft\Edge',
    'SOFTWARE\Policies\Microsoft\Windows\Installer',
    'SOFTWARE\OpenPath\PolicyStore',
    'SYSTEM\CurrentControlSet\Control\SafeBoot\Network',
    'SOFTWARE\OpenPath\SafeBoot'
)

function global:ConvertTo-OpenPathInstallerFixtureRegistryPath {
    param([Parameter(Mandatory = `$true)][string]`$Path)

    `$normalizedPath = `$Path.Replace('/', '\')
    if (`$normalizedPath -match '(?i)^HKLM:\\') {
        return (`$normalizedPath -replace '(?i)^HKLM:\\', 'Registry::HKEY_LOCAL_MACHINE\')
    }
    if (`$normalizedPath -match '(?i)^HKLM\\') {
        return (`$normalizedPath -replace '(?i)^HKLM\\', 'Registry::HKEY_LOCAL_MACHINE\')
    }
    return `$normalizedPath
}

function global:Test-OpenPathInstallerFixtureProtectedRegistryPath {
    param([Parameter(Mandatory = `$true)][string]`$Path)

    `$normalizedPath = ConvertTo-OpenPathInstallerFixtureRegistryPath -Path `$Path
    `$providerPrefix = 'Registry::HKEY_LOCAL_MACHINE\'
    foreach (`$suffix in `$global:OpenPathInstallerProtectedRegistrySuffixes) {
        `$protectedPrefix = `$providerPrefix + `$suffix
        if (`$normalizedPath -eq `$protectedPrefix -or `$normalizedPath.StartsWith(`$protectedPrefix + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return `$true
        }
    }
    return `$false
}

function global:Test-Path {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)]
        [string]`$Path,
        [string]`$LiteralPath,
        [ValidateSet('Any', 'Container', 'Leaf')]
        [string]`$PathType,
        [switch]`$IsValid
    )

    `$candidate = if (`$PSBoundParameters.ContainsKey('LiteralPath')) { `$LiteralPath } else { `$Path }
    `$protectedGlobalPath = [string]`$candidate
    `$isProtectedRegistryPath = Test-OpenPathInstallerFixtureProtectedRegistryPath -Path `$protectedGlobalPath
    `$isProtectedGlobalPath =
        `$isProtectedRegistryPath -or
        `$protectedGlobalPath -match '(?i)^C:\\OpenPath\\data\\(firewall-rules|original-dns)\.json$'
    if (`$isProtectedGlobalPath) {
        Add-OpenPathInstallerTestTrace "probe:protected-path:`$protectedGlobalPath"
        return `$false
    }

    if (`$protectedGlobalPath -match '(?i)^(?:Registry::HKEY_LOCAL_MACHINE|HKLM(?::|\\))') {
        Add-OpenPathInstallerTestTrace "probe:passthrough-path:`$protectedGlobalPath"
    }

    & Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
}

function global:Get-ItemProperty {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string]`$Path,
        [string]`$LiteralPath,
        [string[]]`$Name,
        [string]`$Filter,
        [string[]]`$Include,
        [string[]]`$Exclude,
        [switch]`$Force
    )

    `$candidate = if (`$PSBoundParameters.ContainsKey('LiteralPath')) { `$LiteralPath } else { `$Path }
    if (Test-OpenPathInstallerFixtureProtectedRegistryPath -Path ([string]`$candidate)) {
        Add-OpenPathInstallerTestTrace "probe:protected-registry-property:`$candidate"
        return [pscustomobject]@{}
    }

    # The host's Smart App Control state must not reach the installer: in evaluation or
    # enforcement the attended SAC step prompts with Read-Host and the child blocks forever.
    if ([string]`$candidate -match '(?i)\\SYSTEM\\CurrentControlSet\\Control\\CI\\Policy$') {
        Add-OpenPathInstallerTestTrace "probe:fixture-registry-property:`$candidate"
        return [pscustomobject]@{ VerifiedAndReputablePolicyState = 0 }
    }

    if ([string]`$candidate -match '(?i)^(?:Registry::HKEY_LOCAL_MACHINE|HKLM(?::|\\))') {
        Add-OpenPathInstallerTestTrace "probe:passthrough-registry-property:`$candidate"
    }
    & Microsoft.PowerShell.Management\Get-ItemProperty @PSBoundParameters
}

function global:New-Item {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0)][string]`$Path,
        [string]`$LiteralPath,
        [string]`$Name,
        [string]`$ItemType,
        [object]`$Value,
        [switch]`$Force
    )

    `$candidate = if (`$PSBoundParameters.ContainsKey('LiteralPath')) { `$LiteralPath } else { `$Path }
    if (Test-OpenPathInstallerFixtureProtectedRegistryPath -Path ([string]`$candidate)) {
        Add-OpenPathInstallerTestTrace "mutate:registry:new-item:`$candidate"
        return [pscustomobject]@{ PSPath = [string]`$candidate }
    }
    & Microsoft.PowerShell.Management\New-Item @PSBoundParameters
}

function global:New-ItemProperty {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = `$true)][string]`$Path,
        [Parameter(Mandatory = `$true)][string]`$Name,
        [object]`$Value,
        [string]`$PropertyType,
        [switch]`$Force
    )

    if (Test-OpenPathInstallerFixtureProtectedRegistryPath -Path `$Path) {
        Add-OpenPathInstallerTestTrace "mutate:registry:new-property:`$(`$Path):`$(`$Name)"
        return [pscustomobject]@{ PSPath = `$Path; PSChildName = `$Name }
    }
    & Microsoft.PowerShell.Management\New-ItemProperty @PSBoundParameters
}

function global:Set-ItemProperty {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = `$true)][string]`$Path,
        [Parameter(Mandatory = `$true)][string]`$Name,
        [object]`$Value,
        [string]`$Type,
        [switch]`$Force
    )

    if (Test-OpenPathInstallerFixtureProtectedRegistryPath -Path `$Path) {
        Add-OpenPathInstallerTestTrace "mutate:registry:set-property:`$(`$Path):`$(`$Name)"
        return
    }
    & Microsoft.PowerShell.Management\Set-ItemProperty @PSBoundParameters
}

function global:Remove-ItemProperty {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = `$true)][string]`$Path,
        [Parameter(Mandatory = `$true)][string]`$Name,
        [switch]`$Force
    )

    if (Test-OpenPathInstallerFixtureProtectedRegistryPath -Path `$Path) {
        Add-OpenPathInstallerTestTrace "mutate:registry:remove-property:`$(`$Path):`$(`$Name)"
        return
    }
    & Microsoft.PowerShell.Management\Remove-ItemProperty @PSBoundParameters
}

function global:Remove-Item {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Position = 0)][string]`$Path,
        [string]`$LiteralPath,
        [switch]`$Recurse,
        [switch]`$Force
    )

    `$candidate = if (`$PSBoundParameters.ContainsKey('LiteralPath')) { `$LiteralPath } else { `$Path }
    if (Test-OpenPathInstallerFixtureProtectedRegistryPath -Path ([string]`$candidate)) {
        Add-OpenPathInstallerTestTrace "mutate:registry:remove-item:`$candidate"
        return
    }
    & Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
}

function global:Get-DnsClientServerAddress {
    [CmdletBinding()]
    param([string]`$AddressFamily, [int]`$InterfaceIndex)
    Add-OpenPathInstallerTestTrace "probe:dns-servers:family=`$(`$AddressFamily):ifIndex=`$(`$InterfaceIndex)"
    [pscustomobject]@{
        InterfaceAlias = 'Fixture Ethernet'
        InterfaceIndex = 9
        AddressFamily = 'IPv4'
        ServerAddresses = @('192.0.2.1')
    }
}
function global:Get-NetRoute {
    [CmdletBinding()]
    param([string]`$DestinationPrefix)
    Add-OpenPathInstallerTestTrace "probe:route:destination=`$DestinationPrefix"
    [pscustomobject]@{ DestinationPrefix = '0.0.0.0/0'; NextHop = '192.0.2.1' }
}
function global:Resolve-DnsName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = `$true)][string]`$Name,
        [string]`$Server,
        [string]`$Type,
        [switch]`$DnsOnly,
        [switch]`$QuickTimeout
    )
    Add-OpenPathInstallerTestTrace "probe:resolve-dns:name=`$(`$Name):server=`$(`$Server):type=`$(`$Type):dnsOnly=`$(`$DnsOnly):quickTimeout=`$(`$QuickTimeout)"
    [pscustomobject]@{ Name = `$Name; Type = if (`$Type) { `$Type } else { 'A' }; IPAddress = '192.0.2.1' }
}
function global:Get-NetAdapter {
    [CmdletBinding()]
    param([int]`$InterfaceIndex)
    Add-OpenPathInstallerTestTrace "probe:adapter:ifIndex=`$(`$InterfaceIndex)"
    [pscustomobject]@{
        Name = 'Fixture Ethernet'
        ifIndex = 9
        InterfaceIndex = 9
        InterfaceGuid = '{00000000-0000-0000-0000-000000000009}'
        Status = 'Up'
    }
}
function global:Set-DnsClientServerAddress {
    [CmdletBinding()]
    param([int]`$InterfaceIndex, [string[]]`$ServerAddresses, [switch]`$ResetServerAddresses)
    Add-OpenPathInstallerTestTrace "mutate:dns:ifIndex=`$(`$InterfaceIndex):servers=`$(`$ServerAddresses -join ','):reset=`$(`$ResetServerAddresses)"
}
function global:Clear-DnsClientCache {
    Add-OpenPathInstallerTestTrace 'mutate:dns:clear-cache'
}

# The child has no operator: any prompt must fail fast instead of waiting on stdin.
function global:Read-Host {
    param([Parameter(Position = 0, ValueFromRemainingArguments = `$true)][object[]]`$Prompt)
    Add-OpenPathInstallerTestTrace "probe:read-host:`$(`$Prompt -join ' ')"
    throw 'Installer test fixture: interactive prompt is not available.'
}

function global:powershell.exe {
    param(
        [switch]`$NoProfile,
        [string]`$ExecutionPolicy,
        [string]`$File,
        [Parameter(ValueFromRemainingArguments = `$true)][object[]]`$Remaining
    )

    `$commonModules = @(Get-Module -Name Common -All)
    foreach (`$commonModule in `$commonModules) {
        & `$commonModule {
            `$script:OpenPathWindowsIdentityFactory = { [pscustomobject]@{ Name = 'test-admin' } }
            `$script:OpenPathWindowsPrincipalFactory = { param(`$Identity) [pscustomobject]@{ Name = 'test-principal' } }
            `$script:OpenPathWindowsAdminRoleProbe = { param(`$Principal) `$true }
        }
    }
    `$commonModule = `$commonModules | Select-Object -First 1
    Add-OpenPathInstallerTestTrace "admin-probe=`$(& `$commonModule { Test-AdminPrivileges })"
}

function global:Trace-OpenPathInstallerTestConfig {
    `$candidates = @(
        "`$env:OPENPATH_WINDOWS_ROOT\data\config.json",
        (Join-Path `$env:OPENPATH_WINDOWS_ROOT 'data\config.json'),
        (Join-Path `$env:OPENPATH_WINDOWS_ROOT 'data' 'config.json')
    )
    foreach (`$candidate in `$candidates) {
        if (-not (Test-Path -LiteralPath `$candidate)) { continue }
        try {
            `$configEvidence = Get-Content -LiteralPath `$candidate -Raw | ConvertFrom-Json
            Add-OpenPathInstallerTestTrace "config-enforce=`$(`$configEvidence.enableNonAdminAppControl)"
            Add-OpenPathInstallerTestTrace "config-commit=`$(`$configEvidence.appControlCommitState)"
        }
        catch {
        }
        return
    }
}

function global:Get-ScheduledTask {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath)
    Add-OpenPathInstallerTestTrace "probe:scheduled-task:`$TaskName"
    if (`$TaskName -eq 'PolicyConverter' -and `$TaskPath -eq '\Microsoft\Windows\AppID\') {
        return [pscustomobject]@{
            TaskName = 'PolicyConverter'
            TaskPath = '\Microsoft\Windows\AppID\'
            State = 'Ready'
            Settings = [pscustomobject]@{ Enabled = `$global:MockPolicyConverterEnabled }
        }
    }
    `$fixtureTaskNames = @(Get-OpenPathInstallerTestState -Path `$taskStatePath)
    Add-OpenPathInstallerTestTrace "fixture:scheduled-task-count=`$(`$fixtureTaskNames.Count)"
    foreach (`$name in `$fixtureTaskNames) {
        if (`$TaskName -eq '*' -or `$name -like `$TaskName) {
            [pscustomobject]@{ TaskName = `$name; TaskPath = '\'; State = 'Ready' }
        }
    }
}
function global:Get-ScheduledTaskInfo {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath)
    [pscustomobject]@{
        LastRunTime = `$global:MockPolicyConverterLastRunTime
        LastTaskResult = `$global:MockPolicyConverterLastTaskResult
    }
}
function global:Enable-ScheduledTask {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath)
    Add-OpenPathInstallerTestTrace 'mutate:policy-converter:enable'
    `$global:MockPolicyConverterEnabled = `$true
}
function global:Start-ScheduledTask {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath)
    if (`$TaskName -like '*-AppControlSystem') {
        # Stands in for the one-use SYSTEM executor of the MDM bridge, which holds no
        # policy here. Without an answer the installer waits 60 seconds per request.
        `$request = [System.IO.File]::ReadAllText(`$global:MockSystemRequestPath) | ConvertFrom-Json
        Add-OpenPathInstallerTestTrace "fixture:system-bridge:`$(`$request.action)"
        `$answer = [pscustomobject]@{ Success = (`$request.action -eq 'Read'); Error = ''; PolicyXml = '' }
        [System.IO.File]::WriteAllText(`$request.resultPath, (`$answer | ConvertTo-Json))
        return
    }
    Add-OpenPathInstallerTestTrace 'mutate:policy-converter:start'
    `$global:MockPolicyConverterLastRunTime = `$global:MockPolicyConverterLastRunTime.AddSeconds(1)
    `$global:MockPolicyConverterLastTaskResult = 0
}
function global:Disable-ScheduledTask {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath)
    Add-OpenPathInstallerTestTrace 'mutate:policy-converter:disable'
    `$global:MockPolicyConverterEnabled = `$false
}
function global:Stop-ScheduledTask {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath)
    Add-OpenPathInstallerTestTrace "mutate:scheduled-task:stop:`$TaskName"
}
function global:Unregister-ScheduledTask {
    [CmdletBinding()]
    param([string]`$TaskName, [string]`$TaskPath, [switch]`$Confirm)
    Add-OpenPathInstallerTestTrace "mutate:scheduled-task:unregister:`$TaskName"
    `$remaining = @(Get-OpenPathInstallerTestState -Path `$taskStatePath | Where-Object { `$_ -ne `$TaskName })
    Set-OpenPathInstallerTestState -Path `$taskStatePath -Values `$remaining
}
function global:New-ScheduledTaskAction {
    param(`$Execute, `$Argument)
    if (`$Argument -match '-RequestPath "([^"]+)"') { `$global:MockSystemRequestPath = `$Matches[1] }
    [pscustomobject]@{ Execute = `$Execute; Argument = `$Argument }
}
function global:New-ScheduledTaskTrigger { param([switch]`$AtStartup, [switch]`$Once, [switch]`$Daily, `$At, `$RepetitionInterval, `$RandomDelay) [pscustomobject]@{} }
function global:New-ScheduledTaskPrincipal { param(`$UserId, `$LogonType, `$RunLevel) [pscustomobject]@{} }
function global:New-ScheduledTaskSettingsSet { param([switch]`$AllowStartIfOnBatteries, [switch]`$DontStopIfGoingOnBatteries, [switch]`$StartWhenAvailable, `$ExecutionTimeLimit, `$RestartCount, `$RestartInterval, [string]`$MultipleInstances) [pscustomobject]@{} }
function global:Register-ScheduledTask {
    param(`$TaskName, `$TaskPath, `$Action, `$Trigger, `$Principal, `$Settings, `$User, [switch]`$Force)
    `$names = @(Get-OpenPathInstallerTestState -Path `$taskStatePath)
    if (`$TaskName -notin `$names) { `$names += `$TaskName }
    Set-OpenPathInstallerTestState -Path `$taskStatePath -Values `$names
    [pscustomobject]@{ TaskName = `$TaskName }
}

function global:Get-LocalGroup {
    [CmdletBinding()]
    param([string]`$Name, [string]`$SID)
    Add-OpenPathInstallerTestTrace "probe:local-group:name=`$Name:sid=`$SID"
    if (`$SID -eq 'S-1-5-32-544') {
        return [pscustomobject]@{ Name = 'Administrators' }
    }
    if (`$Name -eq 'OpenPath-Restricted' -and `$global:MockGroupExists) {
        return [pscustomobject]@{ Name = 'OpenPath-Restricted'; SID = [pscustomobject]@{ Value = `$restrictedSid } }
    }
    if (`$Name -eq 'OpenPath-Restricted') {
        Write-Error -Message 'OpenPath-Restricted group not found' -Category ObjectNotFound -ErrorId GroupNotFound -TargetObject `$Name
        return
    }
    return `$null
}
function global:New-LocalGroup {
    [CmdletBinding()]
    param([string]`$Name, [string]`$Description)
    `$global:MockGroupExists = `$true
    Set-Content -LiteralPath `$groupStatePath -Value 'present' -Encoding ascii
    [pscustomobject]@{ Name = `$Name; SID = [pscustomobject]@{ Value = `$restrictedSid } }
}
function global:Remove-LocalGroup {
    [CmdletBinding()]
    param([string]`$Name)
    Add-OpenPathInstallerTestTrace "mutate:local-group:remove:`$Name"
    `$global:MockGroupExists = `$false
    `$global:MockRestrictedMembers.Clear()
    Set-Content -LiteralPath `$groupStatePath -Value 'absent' -Encoding ascii
}
function global:Get-LocalGroupMember {
    param([string]`$Group)
    if (`$Group -eq 'Administrators') {
        return [pscustomobject]@{ SID = [pscustomobject]@{ Value = `$adminSid } }
    }
    foreach (`$sid in `$global:MockRestrictedMembers) {
        [pscustomobject]@{ SID = [pscustomobject]@{ Value = `$sid } }
    }
}
function global:Get-CimInstance {
    [CmdletBinding()]
    param([string]`$ClassName, [string]`$Namespace, [string]`$Filter)
    Add-OpenPathInstallerTestTrace "probe:cim:class=`$ClassName"
    if (`$ClassName -like 'RSOP_*' -or `$ClassName -eq 'Win32_Process') {
        return @()
    }
    [pscustomobject]@{ SID = `$studentSid; LocalPath = `$probeProfileRoot; Special = `$false }
}
function global:Get-Process {
    [CmdletBinding()]
    param([string]`$Name, [string]`$FileVersionInfo, [string]`$Path)
    Add-OpenPathInstallerTestTrace "probe:process:name=`$Name:path=`$Path"
    return @()
}
function global:Stop-Process {
    [CmdletBinding()]
    param([object]`$InputObject, [int]`$Id, [switch]`$Force)
    Add-OpenPathInstallerTestTrace 'mutate:process:stop'
}
function global:Get-LocalUser {
    [pscustomobject]@{ Name = 'student'; Enabled = `$true; SID = [pscustomobject]@{ Value = `$studentSid } }
    [pscustomobject]@{ Name = 'local-admin'; Enabled = `$true; SID = [pscustomobject]@{ Value = `$adminSid } }
}
function global:Add-LocalGroupMember {
    param([string]`$Group, [string]`$Member)
    if (`$Member -eq 'student' -and `$studentSid -notin `$global:MockRestrictedMembers) {
        Trace-OpenPathInstallerTestConfig
        [void]`$global:MockRestrictedMembers.Add(`$studentSid)
        Add-OpenPathInstallerTestTrace 'Sync'
    }
}
function global:Remove-LocalGroupMember { param([string]`$Group, [string]`$Member) }

# Hides the inbox AppX packages of the machine: LTSC lacks the ones the installer checks.
function global:Get-AppxPackage { param([string]`$Name, [switch]`$AllUsers) }
function global:Get-AppLockerPolicy {
    [CmdletBinding()]
    param([switch]`$Local, [switch]`$Effective, [switch]`$Xml)
    Add-OpenPathInstallerTestTrace "probe:applocker:local=`$(`$Local):effective=`$(`$Effective):xml=`$(`$Xml)"
    `$policyText = Get-Content -LiteralPath `$appLockerStatePath -Raw
    Add-OpenPathInstallerTestTrace "fixture:applocker-has-openpath=`$([bool](`$policyText -match 'OpenPath non-admin app control'))"
    if (`$Xml) { return `$policyText }
    return [pscustomobject]@{ RuleCollections = @([pscustomobject]@{ Type = 'Exe' }) }
}
function global:Set-AppLockerPolicy {
    [CmdletBinding()]
    param([Parameter(Mandatory = `$true)][string]`$XMLPolicy)
    `$policyText = Get-Content -LiteralPath `$XMLPolicy -Raw
    Set-Content -LiteralPath `$appLockerStatePath -Value `$policyText -Encoding utf8
    Add-OpenPathInstallerTestTrace 'mutate:applocker:set'
    Add-OpenPathInstallerTestTrace 'Set'
}
function global:Get-NetFirewallRule {
    [CmdletBinding()]
    param(
        [string]`$DisplayName,
        [string]`$Group
    )
    Add-OpenPathInstallerTestTrace "probe:firewall:display=`$(`$DisplayName):group=`$(`$Group)"
    Add-OpenPathInstallerTestTrace 'fixture:firewall-count=0'
}
function global:Remove-NetFirewallRule {
    [CmdletBinding()]
    param(
        [string[]]`$DisplayName,
        [string]`$Group,
        [Parameter(ValueFromPipeline = `$true)]`$InputObject
    )
    process {
        Add-OpenPathInstallerTestTrace 'mutate:firewall:remove'
    }
}
function global:reg.exe {
    [CmdletBinding()]
    param([Parameter(ValueFromRemainingArguments = `$true)][string[]]`$Arguments)
    Add-OpenPathInstallerTestTrace "fixture:reg.exe:`$(`$Arguments -join ' ')"
    if (`$Arguments -contains 'QUERY') {
        `$global:LASTEXITCODE = 1
        return
    }
    `$global:LASTEXITCODE = 0
}
function global:sc.exe {
    [CmdletBinding()]
    param([Parameter(ValueFromRemainingArguments = `$true)][string[]]`$Arguments)
    Add-OpenPathInstallerTestTrace "fixture:sc.exe:`$(`$Arguments -join ' ')"
    `$global:LASTEXITCODE = 0
}
function global:Test-AppLockerPolicy {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = `$true)]`$XmlPolicy,
        [string[]]`$Path,
        [string]`$User
    )
    process {
        Add-OpenPathInstallerTestTrace 'Test'
        if (`$User -ne `$studentSid) { throw "Unexpected AppControl validation user: `$User" }
        foreach (`$candidate in @(`$Path)) {
            if (`$candidate -match '(?i)\\alumno\\') { throw "Unexpected hardcoded profile path: `$candidate" }
            `$decision = if (`$candidate -match '(?i)firefox\.exe$') { 'Allowed' } elseif (`$candidate -match '(?i)msedge\.exe$') { 'Denied' } else { 'DeniedByDefault' }
            [pscustomobject]@{ FilePath = `$candidate; PolicyDecision = `$decision }
        }
    }
}
function global:Get-Service {
    param([string]`$Name, [string]`$DisplayName)
    if (`$DisplayName) { return `$null }
    [pscustomobject]@{ Name = if (`$Name) { `$Name } else { 'AppIDSvc' }; Status = 'Running'; StartType = 'Automatic' }
}
function global:Stop-Service { param([string]`$Name, [switch]`$Force) }
function global:Start-Service { param([string]`$Name) }
function global:Set-Service { param([string]`$Name, `$StartupType) }

`$browserPathsAreFixtureOwned =
    `$probeEdgePath.StartsWith(`$probeFixtureRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
    `$probeFirefoxPath.StartsWith(`$probeFixtureRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
    `$probeEdgePath -notmatch '(?i)^C:\\Program Files' -and
    `$probeFirefoxPath -notmatch '(?i)^C:\\Program Files'
Add-OpenPathInstallerTestTrace "fixture:browser-paths-temporary=`$browserPathsAreFixtureOwned"
Add-OpenPathInstallerTestTrace "fixture:browser-root=`$probeFixtureRoot"

`$protectedRegistryProbeCount = 0
foreach (`$registrySuffix in `$global:OpenPathInstallerProtectedRegistrySuffixes) {
    if (-not (Test-Path -LiteralPath ("Registry::HKEY_LOCAL_MACHINE\" + `$registrySuffix))) {
        `$protectedRegistryProbeCount++
    }
}
Add-OpenPathInstallerTestTrace "fixture:protected-registry-probes=`$protectedRegistryProbeCount"
`$unrelatedRegistryProbe = 'Registry::HKEY_LOCAL_MACHINE\SOFTWARE\OpenPathHarnessUnrelatedProbe\does-not-exist'
`$unrelatedRegistryProbeResult = Test-Path -LiteralPath `$unrelatedRegistryProbe
Add-OpenPathInstallerTestTrace "fixture:unrelated-registry-result=`$unrelatedRegistryProbeResult"
`$null = Test-Path -LiteralPath 'C:\OpenPath\data\firewall-rules.json'
`$null = Test-Path -LiteralPath 'C:\OpenPath\data\original-dns.json'

`$env:OPENPATH_TEST_POST_PHASE_CONFIG_EVIDENCE = Join-Path '$EvidenceDir' 'post-phase-config.json'

`$installerArguments = @{
    WhitelistUrl = 'https://allow.example.test'
    ApiUrl = 'https://bootstrap.example.test'
    SkipPreflight = `$true
    SkipAcrylic = `$true
    FailureStatusPath = '$FailureStatus'
    EnforceManagedBrowserBoundary = `$true
    ApprovedStudentBrowsers = @('Firefox')
}
Add-OpenPathInstallerTestTrace "root-exists-before-installer=`$(Test-Path -LiteralPath `$env:OPENPATH_WINDOWS_ROOT)"
foreach (`$commandName in @(
        'Test-Path',
        'Get-ScheduledTask',
        'Stop-ScheduledTask',
        'Unregister-ScheduledTask',
        'Get-NetFirewallRule',
        'Remove-NetFirewallRule',
        'Get-AppLockerPolicy',
        'Set-AppLockerPolicy',
        'Get-LocalGroup',
        'Get-LocalGroupMember',
        'Remove-LocalGroup',
        'Get-ItemProperty',
        'New-Item',
        'New-ItemProperty',
        'Set-ItemProperty',
        'Remove-ItemProperty',
        'Remove-Item',
        'Get-CimInstance',
        'Get-Process',
        'Stop-Process',
        'Get-DnsClientServerAddress',
        'Get-NetAdapter',
        'Get-NetRoute',
        'Resolve-DnsName',
        'Set-DnsClientServerAddress',
        'Clear-DnsClientCache',
        'reg.exe'
    )) {
    Add-OpenPathInstallerTestTrace "command:`$commandName=`$((Get-Command `$commandName -ErrorAction SilentlyContinue).CommandType)"
}
Add-OpenPathInstallerTestTrace "entrypoint-enforce=`$(`$installerArguments['EnforceManagedBrowserBoundary'])"
Add-OpenPathInstallerTestTrace "entrypoint-approved=`$(`$installerArguments['ApprovedStudentBrowsers'] -join ',')"

`$installerExitCode = 1
try {
    & '$InstallerPath' @installerArguments
    `$installerExitCode = [int]`$LASTEXITCODE
}
catch {
    `$installerExitCode = 1
}
exit `$installerExitCode
"@
            }

            function Assert-OpenPathRealInstallerRollbackEvidence {
                param(
                    [Parameter(Mandatory = $true)][string]$TestDir,
                    [Parameter(Mandatory = $true)][string]$FailureStatus,
                    [Parameter(Mandatory = $true)][string]$EvidenceDir,
                    [Parameter(Mandatory = $true)][string]$ExpectedPhase,
                    [switch]$RequireCommittedAppControl
                )

                Test-Path -LiteralPath "$FailureStatus.json" | Should -BeTrue
                $status = Get-Content -LiteralPath "$FailureStatus.json" -Raw | ConvertFrom-Json
                if ($status.Phase -ne $ExpectedPhase) {
                    $persistentEvidenceDir = Join-Path $env:TEMP "openpath-253-child-evidence-$ExpectedPhase"
                    New-Item -ItemType Directory -Path $persistentEvidenceDir -Force | Out-Null
                    foreach ($evidenceName in @('trace.log', 'child.stdout.log', 'child.stderr.log')) {
                        $sourceEvidencePath = Join-Path $EvidenceDir $evidenceName
                        if (Test-Path -LiteralPath $sourceEvidencePath) {
                            Copy-Item -LiteralPath $sourceEvidencePath -Destination (Join-Path $persistentEvidenceDir $evidenceName) -Force -ErrorAction SilentlyContinue
                        }
                    }
                    Write-Host "persistent-child-evidence: $persistentEvidenceDir"
                    Write-Host "child-trace: $((Get-Content -LiteralPath (Join-Path $EvidenceDir 'trace.log') -Raw -ErrorAction SilentlyContinue).Trim())"
                    Write-Host "child-stdout: $((Get-Content -LiteralPath (Join-Path $EvidenceDir 'child.stdout.log') -Raw -ErrorAction SilentlyContinue).Trim())"
                    Write-Host "child-stderr: $((Get-Content -LiteralPath (Join-Path $EvidenceDir 'child.stderr.log') -Raw -ErrorAction SilentlyContinue).Trim())"
                }
                $status.Phase | Should -Be $ExpectedPhase
                $status.RollbackAttempted | Should -BeTrue
                $status.RollbackResult.Attempted | Should -BeTrue
                if (-not $status.RollbackResult.Success) {
                    Write-Host "rollback-errors: $(@($status.RollbackResult.Errors) -join ' | ')"
                }
                $status.RollbackResult.Success | Should -BeTrue
                $status.RollbackResult.VerifiedNonOperational | Should -BeTrue
                $status.RollbackResult.Errors.Count | Should -Be 0

                $childStdout = Get-Content -LiteralPath (Join-Path $EvidenceDir 'child.stdout.log') -Raw -ErrorAction SilentlyContinue
                $childStderr = Get-Content -LiteralPath (Join-Path $EvidenceDir 'child.stderr.log') -Raw -ErrorAction SilentlyContinue
                "$childStdout`n$childStderr" | Should -Not -Match 'ParameterBindingException|A parameter cannot be found that matches parameter name'

                Test-Path -LiteralPath "$TestDir\data\config.json" | Should -BeFalse
                $taskNames = @(Get-Content -LiteralPath (Join-Path $EvidenceDir 'tasks.state') -ErrorAction SilentlyContinue | Where-Object { $_ })
                $taskNames | Should -Not -Contain 'OpenPath-Watchdog'
                $taskNames | Should -Not -Contain 'OpenPath-Update'
                (Get-Content -LiteralPath (Join-Path $EvidenceDir 'group.state') -Raw).Trim() | Should -Be 'absent'
                (Get-Content -LiteralPath (Join-Path $EvidenceDir 'applocker.xml') -Raw) | Should -Not -Match 'OpenPath non-admin app control'

                $trace = @(Get-Content -LiteralPath (Join-Path $EvidenceDir 'trace.log'))
                $trace | Should -Contain 'root-exists-before-installer=False'
                foreach ($commandName in @(
                        'Test-Path',
                        'Get-ScheduledTask',
                        'Stop-ScheduledTask',
                        'Unregister-ScheduledTask',
                        'Get-NetFirewallRule',
                        'Remove-NetFirewallRule',
                        'Get-AppLockerPolicy',
                        'Set-AppLockerPolicy',
                        'Get-LocalGroup',
                        'Get-LocalGroupMember',
                        'Remove-LocalGroup',
                        'Get-ItemProperty',
                        'New-Item',
                        'New-ItemProperty',
                        'Set-ItemProperty',
                        'Remove-ItemProperty',
                        'Remove-Item',
                        'Get-CimInstance',
                        'Get-Process',
                        'Stop-Process',
                        'Get-DnsClientServerAddress',
                        'Get-NetAdapter',
                        'Get-NetRoute',
                        'Set-DnsClientServerAddress',
                        'Clear-DnsClientCache',
                        'Resolve-DnsName',
                        'reg.exe'
                    )) {
                    $trace | Should -Contain "command:$commandName=Function"
                }
                $trace | Should -Contain 'fixture:firewall-count=0'
                $trace | Should -Contain 'fixture:browser-paths-temporary=True'
                $trace | Should -Contain 'fixture:protected-registry-probes=9'
                $trace | Should -Contain 'fixture:unrelated-registry-result=False'
                @($trace | Where-Object { $_ -like 'probe:passthrough-path:Registry::HKEY_LOCAL_MACHINE\SOFTWARE\OpenPathHarnessUnrelatedProbe*' }).Count | Should -BeGreaterThan 0
                @($trace | Where-Object { $_ -like 'probe:protected-path:Registry::HKEY_LOCAL_MACHINE*' }).Count | Should -BeGreaterThan 0
                @($trace | Where-Object { $_ -like 'probe:resolve-dns:*:dnsOnly=True:quickTimeout=False' }).Count | Should -BeGreaterThan 0
                @($trace | Where-Object { $_ -like 'probe:resolve-dns:*:dnsOnly=False:quickTimeout=True' }).Count | Should -BeGreaterThan 0
                $trace | Should -Contain 'entrypoint-enforce=True'
                $trace | Should -Contain 'entrypoint-approved=Firefox'
                $trace | Should -Contain 'admin-probe=True'
                @($trace | Where-Object { $_ -like 'fixture:system-bridge:*' -and $_ -ne 'fixture:system-bridge:Read' }).Count | Should -Be 0
                if ($RequireCommittedAppControl) {
                    $trace | Should -Contain 'config-enforce=True'
                    $trace | Should -Contain 'config-commit=pending'
                    $postPhaseConfigPath = Join-Path $EvidenceDir 'post-phase-config.json'
                    Test-Path -LiteralPath $postPhaseConfigPath -PathType Leaf | Should -BeTrue
                    $postPhaseConfig = Get-Content -LiteralPath $postPhaseConfigPath -Raw | ConvertFrom-Json
                    $postPhaseConfig.appControlCommitState | Should -Be 'committed'
                    $syncIndex = [array]::IndexOf([array]$trace, 'Sync')
                    $setIndex = [array]::IndexOf([array]$trace, 'Set')
                    $testIndex = [array]::IndexOf([array]$trace, 'Test')
                    $syncIndex | Should -BeGreaterOrEqual 0
                    $setIndex | Should -BeGreaterThan $syncIndex
                    $testIndex | Should -BeGreaterThan $setIndex
                }
                return $trace
            }
        }

        It "Executes the real installer trap and rolls back before app-control" {
            $testDir = Join-Path $TestDrive "real-trap-pre-appcontrol-$([guid]::NewGuid().ToString('N'))"
            $evidenceDir = Join-Path $TestDrive "real-trap-pre-appcontrol-evidence-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
            $installerPath = (Resolve-Path (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1")).Path
            $failureStatus = Join-Path $testDir "data\failure-status"
            $childScript = New-OpenPathRealInstallerFailureChildScript -TestDir $testDir -InstallerPath $installerPath -FailureStatus $failureStatus -EvidenceDir $evidenceDir -FailurePhase 'scheduled-tasks'
            $childScriptPath = Join-Path $evidenceDir 'run-installer-test.ps1'
            Set-Content -LiteralPath $childScriptPath -Value $childScript -Encoding utf8

            $pwshExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
            $proc = Start-Process $pwshExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScriptPath -RedirectStandardOutput (Join-Path $evidenceDir 'child.stdout.log') -RedirectStandardError (Join-Path $evidenceDir 'child.stderr.log') -PassThru -Wait
            $proc.ExitCode | Should -Not -Be 0
            $trace = Assert-OpenPathRealInstallerRollbackEvidence -TestDir $testDir -FailureStatus $failureStatus -EvidenceDir $evidenceDir -ExpectedPhase 'scheduled-tasks'
            $trace | Should -Not -Contain 'Sync'
            $trace | Should -Not -Contain 'Set'
            $trace | Should -Not -Contain 'Test'
            $trace | Should -Not -Contain 'config-commit=committed'
            {
                Assert-OpenPathRealInstallerRollbackEvidence -TestDir $testDir -FailureStatus $failureStatus -EvidenceDir $evidenceDir -ExpectedPhase 'scheduled-tasks' -RequireCommittedAppControl
            } | Should -Throw
        }

        It "Executes Sync, Set, Test, commit before the real post-app-control trap rollback" {
            $testDir = Join-Path $TestDrive "real-trap-post-appcontrol-$([guid]::NewGuid().ToString('N'))"
            $evidenceDir = Join-Path $TestDrive "real-trap-post-appcontrol-evidence-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
            $installerPath = (Resolve-Path (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1")).Path
            $failureStatus = Join-Path $testDir "data\failure-status"
            $childScript = New-OpenPathRealInstallerFailureChildScript -TestDir $testDir -InstallerPath $installerPath -FailureStatus $failureStatus -EvidenceDir $evidenceDir -FailureAfterPhase 'app-control'
            $childScriptPath = Join-Path $evidenceDir 'run-installer-test.ps1'
            Set-Content -LiteralPath $childScriptPath -Value $childScript -Encoding utf8

            $pwshExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
            $proc = Start-Process $pwshExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScriptPath -RedirectStandardOutput (Join-Path $evidenceDir 'child.stdout.log') -RedirectStandardError (Join-Path $evidenceDir 'child.stderr.log') -PassThru -Wait
            $proc.ExitCode | Should -Not -Be 0
            Assert-OpenPathRealInstallerRollbackEvidence -TestDir $testDir -FailureStatus $failureStatus -EvidenceDir $evidenceDir -ExpectedPhase 'post-app-control' -RequireCommittedAppControl | Out-Null
        }

        It "Applies the DNS engine as the real installer's last change to the machine" {
            $testDir = Join-Path $TestDrive "real-trap-summary-$([guid]::NewGuid().ToString('N'))"
            $evidenceDir = Join-Path $TestDrive "real-trap-summary-evidence-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
            $installerPath = (Resolve-Path (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1")).Path
            $failureStatus = Join-Path $testDir "data\failure-status"
            $childScript = New-OpenPathRealInstallerFailureChildScript -TestDir $testDir -InstallerPath $installerPath -FailureStatus $failureStatus -EvidenceDir $evidenceDir -FailureAfterPhase 'summary'
            $childScriptPath = Join-Path $evidenceDir 'run-installer-test.ps1'
            Set-Content -LiteralPath $childScriptPath -Value $childScript -Encoding utf8

            $pwshExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
            $null = Start-Process $pwshExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScriptPath -RedirectStandardOutput (Join-Path $evidenceDir 'child.stdout.log') -RedirectStandardError (Join-Path $evidenceDir 'child.stderr.log') -PassThru -Wait

            $stdout = Get-Content -LiteralPath (Join-Path $evidenceDir 'child.stdout.log') -Raw
            # A real run of the step: it is past the unfinished-install guard. CI stages the
            # openpathd binary in the checkout; then the missing whitelist is what stops it.
            $stagedBinary = [IO.Path]::Combine((Split-Path $installerPath -Parent), 'agent', 'prebuilt', 'openpathd.exe')
            $reason = if (Test-Path -LiteralPath $stagedBinary -PathType Leaf) { 'dns-engine-no-whitelist' } else { 'dns-engine-no-staged-binary' }
            $stdout | Should -Match "DNS engine: acrylic \($reason\)"
            $status = Get-Content -LiteralPath "$failureStatus.json" -Raw | ConvertFrom-Json
            $status.Phase | Should -Be 'post-summary'
        }

        It "Executes AppControl before the real Firefox-readiness trap rollback" {
            $testDir = Join-Path $TestDrive "real-trap-firefox-$([guid]::NewGuid().ToString('N'))"
            $evidenceDir = Join-Path $TestDrive "real-trap-firefox-evidence-$([guid]::NewGuid().ToString('N'))"
            New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
            $installerPath = (Resolve-Path (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1")).Path
            $failureStatus = Join-Path $testDir "data\failure-status"
            $childScript = New-OpenPathRealInstallerFailureChildScript -TestDir $testDir -InstallerPath $installerPath -FailureStatus $failureStatus -EvidenceDir $evidenceDir -FailurePhase 'firefox-managed-extension-ready'
            $childScriptPath = Join-Path $evidenceDir 'run-installer-test.ps1'
            Set-Content -LiteralPath $childScriptPath -Value $childScript -Encoding utf8

            $pwshExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
            $proc = Start-Process $pwshExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childScriptPath -RedirectStandardOutput (Join-Path $evidenceDir 'child.stdout.log') -RedirectStandardError (Join-Path $evidenceDir 'child.stderr.log') -PassThru -Wait
            $proc.ExitCode | Should -Not -Be 0
            Assert-OpenPathRealInstallerRollbackEvidence -TestDir $testDir -FailureStatus $failureStatus -EvidenceDir $evidenceDir -ExpectedPhase 'firefox-managed-extension-ready' -RequireCommittedAppControl | Out-Null
        }
    }

    Context "ACL lockdown" {
        BeforeAll {
            . (Join-Path $PSScriptRoot "..\lib\internal\CapabilityStorage.ps1")
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Progress.ps1")
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1")
        }

        It "Keeps SYSTEM and Administrators able to traverse the restricted install tree" -Skip:($env:OS -ne 'Windows_NT' -or -not (Test-IsAdmin)) {
            $root = Join-Path $TestDrive "OpenPath-install-root"

            {
                Initialize-OpenPathInstallDirectories -OpenPathRoot $root
            } | Should -Not -Throw

            foreach ($relativePath in @(
                    '',
                    'data',
                    'data\runtime-dependency-queue',
                    'browser-extension'
                )) {
                $path = if ($relativePath) { Join-Path $root $relativePath } else { $root }
                $acl = Get-Acl -LiteralPath $path
                $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))

                @($rules | Where-Object {
                        ([string]$_.IdentityReference.Value) -eq 'S-1-5-18' -and
                        ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) -eq [System.Security.AccessControl.FileSystemRights]::FullControl
                    }).Count | Should -BeGreaterThan 0 -Because "SYSTEM must retain full control at $relativePath"

                @($rules | Where-Object {
                        ([string]$_.IdentityReference.Value) -eq 'S-1-5-32-544' -and
                        ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl) -eq [System.Security.AccessControl.FileSystemRights]::FullControl
                    }).Count | Should -BeGreaterThan 0 -Because "Administrators must retain full control at $relativePath"
            }
        }

        It "Sets restrictive file permissions during installation" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Set-OpenPathCapabilityStorageAcl -Path $OpenPathRoot -Profile RestrictedRoot',
                'CapabilityStorage.ps1'
            )
        }

        It "Grants local users read access to staged browser extension artifacts" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$browserExtensionAclPath = "$OpenPathRoot\browser-extension"',
                'Set-OpenPathCapabilityStorageAcl -Path $browserExtensionAclPath -Profile BrowserExtensionRead',
                'Read access granted for browser extension artifacts'
            )
        }

        It "Creates captive portal recovery queue and result directories with narrow ACLs" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryQueue',
                'Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryResult',
                'Get-OpenPathCapabilityStoragePath -Name CaptivePortalRecoveryProgress',
                'Set-OpenPathCapabilityStorageAcl -Path $captivePortalRecoveryQueuePath -Profile CaptivePortalRecoveryQueue',
                'Set-OpenPathCapabilityStorageAcl -Path $captivePortalRecoveryResultPath -Profile CaptivePortalRecoveryResultRead',
                'Set-OpenPathCapabilityStorageAcl -Path $captivePortalRecoveryProgressPath -Profile CaptivePortalRecoveryResultRead'
            )
        }

        It "Stages Firefox release assets beneath the user-readable browser-extension ACL root" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$browserExtensionAclPath = "$OpenPathRoot\browser-extension"',
                '$firefoxReleaseTarget = "$OpenPathRoot\browser-extension\firefox-release"',
                'Signed Firefox Release artifacts staged in $OpenPathRoot\browser-extension\firefox-release'
            )
        }

        It "Drops Chromium extension artifacts staged by older installers" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '"$OpenPathRoot\browser-extension\chromium-managed"',
                '"$OpenPathRoot\browser-extension\chromium-unmanaged"',
                'Remove-Item $legacyChromiumDir -Recurse -Force'
            )
            $content.Contains('$chromiumManagedCandidates') | Should -BeFalse
            $content.Contains('Install-OpenPathChromiumUnmanagedGuidance') | Should -BeFalse
        }

        It "Stages Windows native host assets beneath the user-readable Firefox native directory" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $catalogPath = Join-Path $PSScriptRoot "..\lib\internal\NativeHost.ArtifactCatalog.ps1"
            $content = Get-Content $scriptPath -Raw

            . $catalogPath
            $artifactNames = @(Get-OpenPathNativeHostArtifactNames)
            $artifactNames | Should -Contain 'OpenPath-NativeHost.ps1'
            $artifactNames | Should -Contain 'OpenPath-NativeHost.cmd'
            $artifactNames | Should -Contain 'NativeHost.Actions.ps1'
            $artifactNames | Should -Contain 'RuntimeDependency.Protocol.ps1'

            $scriptRoot = Join-Path $TestDrive 'package\scripts'
            $libRoot = Join-Path $TestDrive 'package\lib'
            $internalRoot = Join-Path $libRoot 'internal'
            New-Item -ItemType Directory -Path $scriptRoot, $libRoot, $internalRoot -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $scriptRoot 'OpenPath-NativeHost.ps1') -Force | Out-Null
            New-Item -ItemType File -Path (Join-Path $internalRoot 'NativeHost.Actions.ps1') -Force | Out-Null

            $candidateRoots = @(Get-OpenPathNativeHostArtifactCandidateRoots -SourceRoot $scriptRoot)
            $resolution = Resolve-OpenPathNativeHostArtifactSources `
                -ArtifactNames @('OpenPath-NativeHost.ps1', 'NativeHost.Actions.ps1', 'missing.ps1') `
                -CandidateRoots $candidateRoots
            $resolution.Sources['OpenPath-NativeHost.ps1'] | Should -Be $scriptRoot
            $resolution.Sources['NativeHost.Actions.ps1'] | Should -Be $internalRoot
            @($resolution.Missing) | Should -Contain 'missing.ps1'

            Assert-ContentContainsAll -Content $content -Needles @(
                '$firefoxNativeHostTarget = "$OpenPathRoot\browser-extension\firefox\native"',
                'NativeHost.ArtifactCatalog.ps1',
                'Get-OpenPathNativeHostArtifactNames',
                'Get-OpenPathNativeHostArtifactCandidateRoots -SourceRoot $nativeHostSourceRoot',
                'Resolve-OpenPathNativeHostArtifactSources -ArtifactNames $nativeHostArtifacts -CandidateRoots $nativeHostSourceRoots',
                'Firefox native host assets staged in $OpenPathRoot\browser-extension\firefox\native'
            )
        }

        It "Copies command wrappers into the installed scripts directory for later re-registration" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$requiredScriptFiles = @(',
                'Enroll-Machine.ps1',
                'Recover-OpenPathAgentUpdate.ps1',
                'Test-OpenPathAgentUpdateHealth.ps1',
                'Required installer script missing from bootstrap package',
                'Required installer script was not staged into OpenPath runtime',
                'Get-ChildItem "$ScriptDir\scripts\*.cmd" -ErrorAction SilentlyContinue',
                'Copy-Item -Destination "$OpenPathRoot\scripts\" -Force'
            )
        }

        It "Requires the update recovery and health gate scripts inside the required script list" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw
            $listStart = $content.IndexOf('$requiredScriptFiles = @(')
            $listEnd = $content.IndexOf(')', $listStart)

            $listStart | Should -BeGreaterThan -1
            $listEnd | Should -BeGreaterThan $listStart
            $requiredList = $content.Substring($listStart, $listEnd - $listStart)
            $requiredList | Should -Match 'Recover-OpenPathAgentUpdate\.ps1'
            $requiredList | Should -Match 'Test-OpenPathAgentUpdateHealth\.ps1'
        }

        It "Stages installer helpers so installed reinstall entrypoints remain runnable" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'New-Item -ItemType Directory -Path "$OpenPathRoot\lib\install" -Force',
                'Get-ChildItem "$ScriptDir\lib\install\*.ps1" -ErrorAction Stop',
                'Copy-Item -Destination "$OpenPathRoot\lib\install\" -Force',
                'Installer.Cleanup.ps1'
            )
        }

        It "Registers Firefox native messaging host in both 64-bit and WOW6432Node registry views" {
            $nativeHostModulePath = Join-Path $PSScriptRoot "..\lib\Browser.FirefoxNativeHost.psm1"
            $content = Get-Content $nativeHostModulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Mozilla\NativeMessagingHosts\whitelist_native_host',
                'WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host',
                "allowed_extensions = @('openpath-block-monitor@openpath')",
                'name = Get-OpenPathFirefoxNativeHostName'
            )
        }

        It "Uses braced interpolation for SourceRoot error messages before a colon" {
            $nativeHostModulePath = Join-Path $PSScriptRoot "..\lib\Browser.FirefoxNativeHost.psm1"
            $content = Get-Content $nativeHostModulePath -Raw

            $content.Contains('Firefox native host artifacts not found in ${SourceRoot}:') | Should -BeTrue
            $content.Contains('Firefox native host artifacts not found in $SourceRoot:') | Should -BeFalse
        }

        It "Skips registry deletion when Firefox native host keys are already absent in the shared browser helpers" {
            $browserCommonModulePath = Join-Path $PSScriptRoot "..\lib\Browser.Common.psm1"
            $nativeHostModulePath = Join-Path $PSScriptRoot "..\lib\Browser.FirefoxNativeHost.psm1"
            $browserCommonContent = Get-Content $browserCommonModulePath -Raw
            $nativeHostContent = Get-Content $nativeHostModulePath -Raw

            Assert-ContentContainsAll -Content $browserCommonContent -Needles @(
                'function ConvertTo-OpenPathRegistryProviderPath',
                'return "Registry::HKEY_LOCAL_MACHINE\\$($RegistryPath.Substring(5))"',
                'if ($RegistryPath -match ''^HKLM\\'')',
                'if (Test-Path $providerPath)'
            )
            Assert-ContentContainsAll -Content $nativeHostContent -Needles @(
                'Remove-OpenPathRegistryKeyIfPresent -RegistryPath $registryPath'
            )
            $browserCommonContent.Contains('& reg.exe DELETE $registryPath /f 2>$null | Out-Null') | Should -BeFalse
        }

        It "Falls back to the staged native host directory during re-registration after self-update" {
            $nativeHostModulePath = Join-Path $PSScriptRoot "..\lib\Browser.FirefoxNativeHost.psm1"
            $content = Get-Content $nativeHostModulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Get-OpenPathNativeHostArtifactCandidateRoots -SourceRoot $SourceRoot -NativeRoot $nativeRoot',
                'Resolve-OpenPathNativeHostArtifactSources -ArtifactNames $artifactNames -CandidateRoots $candidateRoots',
                '[string]::Equals($sourcePath, $destinationPath, [System.StringComparison]::OrdinalIgnoreCase)'
            )
        }
    }

    Context "Source path validation" {
        It "Validates modules exist before copying" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Modules not found',
                'Test-Path "$scriptDir\lib\*.psm1"'
            )
        }
    }

    Context "Checkpoint defaults" {
        It "Configures checkpoint rollback defaults during install" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            $content = Get-Content $scriptPath -Raw
            $configHelper = Get-Content $configHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'New-OpenPathInstallerConfig',
                'Installer.Config.ps1'
            )
            Assert-ContentContainsAll -Content $configHelper -Needles @(
                'enableCheckpointRollback',
                'maxCheckpoints',
                'enableDohIpBlocking',
                'dohResolverIps',
                'vpnBlockRules',
                'torBlockPorts',
                'Get-DefaultDohResolverIps',
                'Get-DefaultVpnBlockRules',
                'Get-DefaultTorBlockPorts'
            )
        }
    }

    Context "Enrollment extraction" {
        It "Uses Enroll-Machine script for classroom registration" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Enrollment.ps1"
            $enrollScriptPath = Join-Path $PSScriptRoot "..\scripts\Enroll-Machine.ps1"
            $content = Get-Content $scriptPath -Raw

            Test-Path $enrollScriptPath | Should -BeTrue
            Assert-ContentContainsAll -Content $content -Needles @(
                'Enroll-Machine.ps1',
                'SkipTokenValidation',
                'Machine registration completed'
            )
        }
    }

    Context "Enrollment argument forwarding" {
        It "Uses named parameter splatting for classroom registration" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Enrollment.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$enrollParams = @{',
                '& $enrollScript @enrollParams'
            )
            $content.Contains('$enrollArgs = @(') | Should -BeFalse
            $content.Contains('& $enrollScript @enrollArgs') | Should -BeFalse
        }
    }

    Context "Unattended enrollment support" {
        It "Supports enrollment-token unattended parameters in installer" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '[string]$EnrollmentToken = ""',
                '[string]$ClassroomId = ""',
                '[switch]$Unattended',
                '-EnrollmentToken',
                '-ClassroomId',
                '-Unattended'
            )
        }

        It "Does not offer Chromium extension store guidance" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            $content = Get-Content $scriptPath -Raw
            $configHelper = Get-Content $configHelperPath -Raw

            $content | Should -Not -Match 'ExtensionStoreUrl'
            $content.Contains('Installer.ChromiumGuidance.ps1') | Should -BeFalse
            $configHelper | Should -Not -Match 'ExtensionStoreUrl'
            Test-Path (Join-Path $PSScriptRoot "..\lib\install\Installer.ChromiumGuidance.ps1") | Should -BeFalse
        }

        It "Supports managed browser boundary and cleanup installer options" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            $content = Get-Content $scriptPath -Raw
            $configHelper = Get-Content $configHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '[switch]$EnforceManagedBrowserBoundary',
                '[string[]]$ApprovedStudentBrowsers = @(''Firefox'')',
                "[ValidateSet('ReportOnly', 'RemoveKnownInstallers', 'Disabled')]",
                '[string]$BrowserCleanupMode = ''ReportOnly''',
                '-EnforceManagedBrowserBoundary:$enforceManagedBrowserBoundary',
                '-ApprovedStudentBrowsers $ApprovedStudentBrowsers',
                '-BrowserCleanupMode $BrowserCleanupMode'
            )

            Assert-ContentContainsAll -Content $configHelper -Needles @(
                '[bool]$EnforceManagedBrowserBoundary = $false',
                '[string[]]$ApprovedStudentBrowsers = @(''Firefox'')',
                "[ValidateSet('ReportOnly', 'RemoveKnownInstallers', 'Disabled')]",
                '[string]$BrowserCleanupMode = ''ReportOnly''',
                'enforceManagedBrowserBoundary = $EnforceManagedBrowserBoundary',
                'approvedStudentBrowsers = @($ApprovedStudentBrowsers)',
                'browserCleanupMode = $BrowserCleanupMode'
            )
        }

        It "Exposes explicit strict profile and approved catalog installer options" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            $content = Get-Content $scriptPath -Raw
            $configHelper = Get-Content $configHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "[ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]",
                '[string]$AppControlProfile = ''ManagedBrowserCompatibility''',
                '[string]$ApprovedApplicationCatalogPath = ''''',
                '-AppControlProfile $AppControlProfile',
                '-ApprovedApplicationCatalog $ApprovedApplicationCatalog',
                'Test-OpenPathApplicationApprovalCatalog -Profile $AppControlProfile'
            )
            Assert-ContentContainsAll -Content $configHelper -Needles @(
                '[ValidateSet(''ManagedBrowserCompatibility'', ''StrictApplicationAllowlist'')]',
                '[string]$AppControlProfile = ''ManagedBrowserCompatibility''',
                '[object]$ApprovedApplicationCatalog = $null',
                'appControlProfile = $AppControlProfile',
                'approvedApplicationCatalog = $normalizedCatalog'
            )
        }

        It "Persists managed browser boundary and cleanup mode in installer config" {
            $firewallCatalogPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Catalog.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            . $firewallCatalogPath
            . $configHelperPath

            $config = New-OpenPathInstallerConfig `
                -WhitelistUrl '' `
                -AgentVersion 'test-version' `
                -PrimaryDNS '8.8.8.8' `
                -EnforceManagedBrowserBoundary:$true `
                -BrowserCleanupMode RemoveKnownInstallers

            $config.enforceManagedBrowserBoundary | Should -BeTrue
            @($config.approvedStudentBrowsers) | Should -Be @('Firefox')
            $config.browserCleanupMode | Should -Be 'RemoveKnownInstallers'
        }

        It "Persists strict profile and approved catalog in installer config" {
            $firewallCatalogPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Catalog.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            . $firewallCatalogPath
            . $configHelperPath
            $catalog = [pscustomobject]@{ schemaVersion = 1; applications = @() }

            $config = New-OpenPathInstallerConfig `
                -WhitelistUrl '' `
                -AgentVersion 'test-version' `
                -PrimaryDNS '8.8.8.8' `
                -EnforceManagedBrowserBoundary:$true `
                -AppControlProfile StrictApplicationAllowlist `
                -ApprovedApplicationCatalog $catalog

            $config.appControlProfile | Should -Be 'StrictApplicationAllowlist'
            $config.approvedApplicationCatalog.schemaVersion | Should -Be 1
        }

        It "Defaults browser cleanup to report-only in installer config" {
            $firewallCatalogPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Catalog.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            . $firewallCatalogPath
            . $configHelperPath

            $config = New-OpenPathInstallerConfig `
                -WhitelistUrl '' `
                -AgentVersion 'test-version' `
                -PrimaryDNS '8.8.8.8'

            $config.browserCleanupMode | Should -Be 'ReportOnly'
            $config.enforceManagedBrowserBoundary | Should -BeFalse
        }

        It "Defaults classroom unattended installs to managed browser boundary enforcement" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$enforceManagedBrowserBoundary = [bool]$EnforceManagedBrowserBoundary',
                'if ($classroomModeRequested -and $Unattended -and -not $PSBoundParameters.ContainsKey(''EnforceManagedBrowserBoundary''))',
                '$enforceManagedBrowserBoundary = $true'
            )
        }
    }

    Context "Enrollment before first update" {
        It "Allows enrollment-mode config to start without a whitelist URL" {
            $firewallCatalogPath = Join-Path $PSScriptRoot "..\lib\internal\Firewall.Catalog.ps1"
            $configHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Config.ps1"
            . $firewallCatalogPath
            . $configHelperPath

            $config = New-OpenPathInstallerConfig `
                -WhitelistUrl '' `
                -AgentVersion 'test-version' `
                -PrimaryDNS '8.8.8.8' `
                -ApiBaseUrl 'https://api.example.test' `
                -ClassroomId 'cls_test'

            $config.whitelistUrl | Should -Be ''
            $config.apiUrl | Should -Be 'https://api.example.test'
            $config.classroomId | Should -Be 'cls_test'
        }

        It "Registers Firefox native host after enrollment produces complete request setup" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$nativeHostConfig = Get-OpenPathConfig',
                '$nativeHostRequestSetup = Get-OpenPathRequestSetupState -Config $nativeHostConfig',
                '$nativeHostRegistered = Register-OpenPathFirefoxNativeHost -Config $nativeHostConfig -ClearWhitelist',
                '$nativeHostRequestSetup.DiagnosticMessage',
                'Could not register Firefox native host after enrollment'
            )

            $content | Should -Match 'try \{\s+Import-Module "\$OpenPathRoot\\lib\\RequestSetup\.State\.psm1" -Force -Global\s+\$nativeHostConfig = Get-OpenPathConfig'
        }

        It "Defers local DNS activation until remote bootstrap can write Acrylic hosts" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$deferLocalDnsUntilRemoteBootstrap = $classroomModeRequested -or [bool]$WhitelistUrl',
                'DNS local se activara tras descargar y aplicar la primera whitelist',
                'Ensure-InstallerRemoteBootstrapDns -ApiBaseUrl $apiBaseUrl -PrimaryDNS $primaryDNS -WhatIf:$WhatIfPreference',
                'DNS remoto verificado para enrollment',
                'Set-LocalDNS',
                'Invoke-OpenPathInstallerFirstUpdate'
            )

            $content | Should -Match '(?s)if \(\$deferLocalDnsUntilRemoteBootstrap\).*?Ensure-InstallerRemoteBootstrapDns.*?else \{\s+Set-LocalDNS'
            $content | Should -Match '(?s)Invoke-OpenPathInstallerFirstUpdate'
            $content | Should -Not -Match '(?s)Set-LocalDNS\s+Write-InstallerVerbose ''  DNS configurado a 127\.0\.0\.1''\s+Show-InstallerProgress -Step 6'
        }

        It "Fails unattended classroom installs when enrollment or native host registration is incomplete" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'if ($classroomModeRequested -and $Unattended -and $machineRegistered -ne ''REGISTERED'')',
                'ERROR: Classroom enrollment did not complete; domain requests will not be configured.',
                'if ($classroomModeRequested -and $Unattended -and -not $pendingEnrollment -and (-not $nativeHostRegistered -or -not $nativeHostRequestSetup -or -not $nativeHostRequestSetup.Ready))',
                'ERROR: Firefox native host registration incomplete; domain requests will not be configured.',
                'exit 1'
            )
        }

        It "Fails ClassroomPath installs when Firefox managed extension policy is not ready" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $browserModulePath = Join-Path $PSScriptRoot "..\lib\Browser.psm1"
            $content = Get-Content $scriptPath -Raw
            $browserModule = Get-Content $browserModulePath -Raw

            $content | Should -Match 'if \(\$classroomModeRequested\)'
            $content | Should -Match 'Test-OpenPathFirefoxManagedExtensionReady -Config \$firefoxReadyConfig'
            $content | Should -Not -Match 'Test-OpenPathFirefoxManagedExtensionReady -Config \$firefoxReadyConfig -RequireRuntimeRegistration'

            Assert-ContentContainsAll -Content $content -Needles @(
                'Test-OpenPathFirefoxManagedExtensionReady -Config $firefoxReadyConfig',
                'ERROR: Firefox managed extension policy is not ready after installation.',
                '$firefoxReady.FailureCode',
                '$firefoxReady.Message',
                'exit 1'
            )

            $content | Should -Match '(?s)Invoke-OpenPathInstallerFirstUpdate.*Test-OpenPathFirefoxManagedExtensionReady'
            $browserModule | Should -Match 'function Test-OpenPathFirefoxManagedExtensionReady'
        }

        It "Restores installer config after first-update rollback before Firefox readiness" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Restore-OpenPathInstallerConfigIfMissing',
                '-Config $config',
                '$firefoxReadyConfig = Get-OpenPathConfig'
            )

            $content | Should -Match '(?s)Invoke-OpenPathInstallerFirstUpdate.*Restore-OpenPathInstallerConfigIfMissing.*\$firefoxReadyConfig = Get-OpenPathConfig'
        }

        It "Exits successfully after writing the installer summary" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content | Should -Match 'Write-OpenPathInstallerSummary[\s\S]*exit 0'
        }

        It "Skips first update when classroom registration fails" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $runtimeHelper = Get-Content $runtimeHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Invoke-OpenPathInstallerFirstUpdate',
                'Installer.Runtime.ps1'
            )

            Assert-ContentContainsAll -Content $runtimeHelper -Needles @(
                'Registration not completed; skipping first update',
                '$ClassroomModeRequested -and $MachineRegistered -ne ''REGISTERED'''
            )
        }

        It "Runs the first update in a subprocess so retryable update failures do not exit the installer" {
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $runtimeHelper = Get-Content $runtimeHelperPath -Raw

            Assert-ContentContainsAll -Content $runtimeHelper -Needles @(
                'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$OpenPathRoot\scripts\Update-OpenPath.ps1"',
                '$updateExitCode = $LASTEXITCODE',
                'First update failed with code $updateExitCode (will retry)'
            )

            $runtimeHelper | Should -Not -Match '(?m)^\s*& "\$OpenPathRoot\\scripts\\Update-OpenPath\.ps1"\s*$'
        }

        It "Fails closed when browser policy spec is missing from installer runtime" {
            $stagingHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $stagingHelper = Get-Content $stagingHelperPath -Raw

            Assert-ContentContainsAll -Content $stagingHelper -Needles @(
                '$browserPolicySpecInstalled = $false',
                '$browserPolicySpecInstalled = $true',
                'Browser policy spec not found in installer runtime'
            )

            $stagingHelper | Should -Match '(?s)foreach \(\$browserPolicySpecSource in \$browserPolicySpecCandidates\).*?\$browserPolicySpecInstalled = \$true.*?if \(-not \$browserPolicySpecInstalled\).*?throw'
        }

        It "Allows optional summary fields to be empty" {
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $runtimeHelper = Get-Content $runtimeHelperPath -Raw

            Assert-ContentContainsAll -Content $runtimeHelper -Needles @(
                '[string]$Classroom = ''''',
                '[string]$ClassroomId = ''''',
                '[string]$WhitelistUrl = '''''
            )

            $runtimeHelper | Should -Not -Match '\[Parameter\(Mandatory = \$true\)\]\s+\[string\]\$Classroom\s*,'
            $runtimeHelper | Should -Not -Match '\[Parameter\(Mandatory = \$true\)\]\s+\[string\]\$ClassroomId\s*,'
            $runtimeHelper | Should -Not -Match '\[Parameter\(Mandatory = \$true\)\]\s+\[string\]\$WhitelistUrl\s*,'
        }

        It "Warns when classroom installs finish without enrollment" {
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $runtimeHelper = Get-Content $runtimeHelperPath -Raw

            Assert-ContentContainsAll -Content $runtimeHelper -Needles @(
                '$ClassroomModeRequested -and $MachineRegistered -ne ''REGISTERED''',
                'Domain requests: NOT CONFIGURED',
                'run .\OpenPath.ps1 enroll'
            )
        }
    }

    Context "Operational script installation" {
        It "Copies OpenPath.ps1 and Rotate-Token.ps1 into install root" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            $content.Contains("'OpenPath.ps1', 'Rotate-Token.ps1'") | Should -BeTrue
        }

        It "Stages internal PowerShell helpers alongside lib modules" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$OpenPathRoot\lib\internal',
                'Get-ChildItem "$ScriptDir\lib\internal\*.ps1"',
                'Destination "$OpenPathRoot\lib\internal\"'
            )
        }
    }

    Context "Pre-install validation integration" {
        It "Runs pre-install validation by default and supports SkipPreflight" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'SkipPreflight',
                'scripts\Pre-Install-Validation.ps1',
                'powershell.exe -NoProfile -ExecutionPolicy Bypass -File'
            )
            $content.Contains('tests\Pre-Install-Validation.ps1') | Should -BeFalse
        }

        It "Passes the network adapter check with a single up adapter" {
            $preInstallPath = (Resolve-Path (Join-Path $PSScriptRoot "..\scripts\Pre-Install-Validation.ps1")).Path
            $hostExe = (Get-Process -Id $PID).Path
            $wrapperPath = Join-Path $TestDrive ('preinstall-' + [guid]::NewGuid().ToString('N') + '.ps1')
            $escapedPreInstall = $preInstallPath.Replace("'", "''")
            $wrapper = @"
function global:Get-Service { [CmdletBinding()] param([string]`$Name) [pscustomobject]@{ Status = 'Running' } }
function global:Get-NetAdapter { [pscustomobject]@{ Name = 'Ethernet'; Status = 'Up' } }
function global:Resolve-DnsName { [CmdletBinding()] param([string]`$Name, [string]`$Type) [pscustomobject]@{ IPAddress = '1.1.1.1' } }
function global:Get-Command { [CmdletBinding()] param([Parameter(Position=0)][string]`$Name) if (`$Name -eq 'choco') { return `$null } Microsoft.PowerShell.Core\Get-Command @PSBoundParameters }
function global:Get-PSDrive { param([string]`$Name) [pscustomobject]@{ Free = [double](10GB) } }
& '$escapedPreInstall'
"@
            Set-Content -LiteralPath $wrapperPath -Value $wrapper -Encoding UTF8
            $output = @(& $hostExe -NoProfile -File $wrapperPath 2>&1 | ForEach-Object { [string]$_ })
            $text = $output -join "`n"
            $text | Should -Match '\[PASS\] Network adapter present'
            $text | Should -Not -Match '\[WARN\] Network adapter present'
        }

        It "Uses SkipPreflight in Windows CI harnesses that install inside constrained runner environments" {
            $windowsE2EPath = Join-Path $PSScriptRoot "..\..\tests\e2e\ci\run-windows-e2e.ps1"
            $windowsStudentPath = Join-Path $PSScriptRoot "..\..\tests\e2e\ci\run-windows-student-flow.ps1"
            $windowsE2EContent = Get-Content $windowsE2EPath -Raw
            $windowsStudentContent = Get-Content $windowsStudentPath -Raw

            $windowsE2EContent | Should -Match '(?s)Install-OpenPath\.ps1.*?-SkipPreflight.*?-Unattended'
            $windowsStudentContent | Should -Match '(?s)Install-OpenPath\.ps1.*?-SkipPreflight.*?-Unattended'
        }
    }

    Context "Quiet progress output" {
        It "Uses PowerShell verbose semantics and progress helpers for installer output" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $progressHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Progress.ps1"
            $progressHelper = Get-Content $progressHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '[CmdletBinding(SupportsShouldProcess)]',
                'Invoke-OpenPathPlannedPhase -Name ''directories''',
                'Installer.Progress.ps1',
                "Installer.Plan.ps1"
            )

            Assert-ContentContainsAll -Content $progressHelper -Needles @(
                'function Show-InstallerProgress',
                'Write-Progress -Activity ''Installing OpenPath''',
                'function Write-InstallerVerbose',
                'Write-Verbose $Message'
            )
        }

        It "Does not emit empty verbose installer messages during classroom enrollment" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content.Contains('Write-InstallerVerbose ""') | Should -BeFalse
        }

        It "Keeps redirected progress silent and centralizes installer output levels" {
            $progressHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Progress.ps1"
            $progressHelper = Get-Content $progressHelperPath -Raw

            Assert-ContentContainsAll -Content $progressHelper -Needles @(
                'function Write-InstallerError',
                'function Write-InstallerWarning',
                'function Write-InstallerNotice',
                "if (`$VerbosePreference -ne 'Continue') { return }",
                'Write-Progress -Activity ''Installing OpenPath'''
            )

            $progressHelper.Contains('Write-Host "Progress ${Step}/${Total}: $Status"') | Should -BeFalse
        }

        It "Suppresses non-error installer output by default" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$script:OpenPathInstallerQuietMode = $VerbosePreference -ne ''Continue''',
                '$WarningPreference = ''SilentlyContinue''',
                '$InformationPreference = ''SilentlyContinue''',
                '$env:OPENPATH_QUIET_INSTALL = ''1'''
            )
            $content | Should -Not -Match '\$ProgressPreference\s*=\s*''SilentlyContinue'''

            $content | Should -Match '(?s)if \(\$VerbosePreference -eq ''Continue''\).*?OpenPath DNS para Windows - Instalador'
            $content | Should -Not -Match 'else \{\s+Write-InstallerNotice ''Installing OpenPath DNS for Windows\.\.\.''\s+\}'
        }

        It "Keeps the PowerShell progress bar available in normal installer runs" {
            $progressHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Progress.ps1"
            $progressHelper = Get-Content $progressHelperPath -Raw
            $showProgressFunction = [regex]::Match(
                $progressHelper,
                '(?s)function Show-InstallerProgress \{.*?\n\}'
            ).Value

            $showProgressFunction | Should -Match "Write-Progress -Activity 'Installing OpenPath'"
            $showProgressFunction | Should -Not -Match "if \(\`$VerbosePreference -ne 'Continue'\)"
            $showProgressFunction | Should -Not -Match "(?s)if \(\`$VerbosePreference -eq 'Continue'\) \{[^}]*return"
        }

        It "Keeps enrollment script host output quiet during normal installer enrollment" {
            $enrollmentHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Enrollment.ps1"
            $enrollScriptPath = Join-Path $PSScriptRoot "..\scripts\Enroll-Machine.ps1"
            $enrollmentHelper = Get-Content $enrollmentHelperPath -Raw
            $enrollScript = Get-Content $enrollScriptPath -Raw

            Assert-ContentContainsAll -Content $enrollmentHelper -Needles @(
                'if ($VerbosePreference -ne ''Continue'') {',
                '$enrollParams.Quiet = $true'
            )

            Assert-ContentContainsAll -Content $enrollScript -Needles @(
                '[switch]$Quiet',
                'function Write-EnrollmentNotice',
                'if ($Quiet) { return }'
            )

            $enrollScript | Should -Not -Match '(?m)^\s*Write-Host\s+'
        }

        It "Suppresses non-error module logs during quiet installer runs" {
            $commonSystemPath = Join-Path $PSScriptRoot "..\lib\internal\Common.System.ps1"
            $commonSystem = Get-Content $commonSystemPath -Raw

            $commonSystem | Should -Match 'if \(\$env:OPENPATH_QUIET_INSTALL -eq ''1'' -and \$Level -ne "ERROR"\)'
            $commonSystem | Should -Match 'return'
        }

        It "Downloads Acrylic without curl progress in quiet installer runs" {
            $acrylicInstallPath = Join-Path $PSScriptRoot "..\lib\internal\DNS.Acrylic.Install.ps1"
            $acrylicInstall = Get-Content $acrylicInstallPath -Raw

            $acrylicInstall | Should -Match '& \$curl\.Source -fL -sS --retry 3 --retry-delay 2'
        }

        It "Routes non-fatal installer messages through warning or verbose-only helpers" {
            $installHelperPaths = @(
                (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"),
                (Join-Path $PSScriptRoot "..\lib\install\Installer.Enrollment.ps1"),
                (Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"),
                (Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1")
            )

            foreach ($helperPath in $installHelperPaths) {
                $content = Get-Content $helperPath -Raw
                $content | Should -Not -Match 'Write-Host\s+[''"][^''"]*WARNING:'
                $content | Should -Not -Match "Write-Warning\s+"
            }
        }

        It "Supports WhatIf and distinguishes browser cleanup from enforcement" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '[CmdletBinding(SupportsShouldProcess)]',
                'Browser cleanup is hygiene. Application allowlist is the enforcement boundary.',
                '$PSCmdlet.ShouldProcess(''OpenPath install root'', ''Create install directories'')',
                '-WhatIf:$WhatIfPreference',
                '$WhatIfPreference'
            )
        }
    }

    Context "Primary DNS detection" {
        It "Uses an installer helper instead of indexing directly into adapter DNS arrays" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $dnsHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Dns.ps1"
            $dnsHelper = Get-Content $dnsHelperPath -Raw

            $content.Contains('Installer.Dns.ps1') | Should -BeTrue
            $content.Contains('$primaryDNS = Get-InstallerPrimaryDNS') | Should -BeTrue
            $content.Contains('Select-Object -First 1).ServerAddresses[0]') | Should -BeFalse
            $dnsHelper.Contains('function Get-InstallerPrimaryDNS') | Should -BeTrue
            $dnsHelper.Contains('function Ensure-InstallerRemoteBootstrapDns') | Should -BeTrue
            $dnsHelper.Contains('Set-DnsClientServerAddress') | Should -BeTrue
            $dnsHelper.Contains('Resolve-DnsName -Name $hostname') | Should -BeTrue
        }

        It "Does not mutate adapter DNS during remote bootstrap WhatIf" {
            $dnsHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Dns.ps1"
            . $dnsHelperPath

            $script:setDnsCalls = 0
            $script:clearCacheCalls = 0

            function Resolve-DnsName {
                [CmdletBinding()]
                param(
                    [string]$Name,
                    [string]$Type,
                    [switch]$QuickTimeout,
                    [string]$Server,
                    [switch]$DnsOnly
                )

                throw "Simulated DNS failure for $Name"
            }

            function Get-NetAdapter {
                [CmdletBinding()]
                param()

                [pscustomobject]@{ Status = 'Up'; ifIndex = 12 }
            }

            function Set-DnsClientServerAddress {
                [CmdletBinding()]
                param(
                    [int]$InterfaceIndex,
                    [string[]]$ServerAddresses
                )

                $script:setDnsCalls += 1
                throw 'WhatIf should not mutate live adapter DNS'
            }

            function Clear-DnsClientCache {
                [CmdletBinding()]
                param()

                $script:clearCacheCalls += 1
            }

            try {
                {
                    Ensure-InstallerRemoteBootstrapDns -ApiBaseUrl 'https://api.example.test' -PrimaryDNS '8.8.8.8' -WhatIf
                } | Should -Not -Throw

                $script:setDnsCalls | Should -Be 0
                $script:clearCacheCalls | Should -Be 0
            }
            finally {
                Remove-Item function:\Resolve-DnsName -ErrorAction SilentlyContinue
                Remove-Item function:\Get-NetAdapter -ErrorAction SilentlyContinue
                Remove-Item function:\Set-DnsClientServerAddress -ErrorAction SilentlyContinue
                Remove-Item function:\Clear-DnsClientCache -ErrorAction SilentlyContinue
                Remove-Variable -Name setDnsCalls -Scope Script -ErrorAction SilentlyContinue
                Remove-Variable -Name clearCacheCalls -Scope Script -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Original DNS snapshot capture" {
        It "Writes the v3 snapshot with per-adapter origin from the registry" {
            $dnsHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Dns.ps1"
            . $dnsHelperPath

            $script:installerSnapshotRoot = Join-Path $TestDrive 'installer-v3'
            function global:Get-NetAdapter {
                [CmdletBinding()] param()
                [pscustomobject]@{ InterfaceGuid = 'dhcp-guid'; Name = 'Ethernet'; ifIndex = 12; Status = 'Up' }
                [pscustomobject]@{ InterfaceGuid = 'static-guid'; Name = 'Wi-Fi'; ifIndex = 7; Status = 'Up' }
            }

            function global:Get-DnsClientServerAddress {
                [CmdletBinding()] param([int]$InterfaceIndex, [string]$AddressFamily)
                [pscustomobject]@{ ServerAddresses = @('127.0.0.1') }
            }

            function global:Get-ItemProperty {
                [CmdletBinding()] param([string]$Path)
                if ([string]$Path -like '*dhcp-guid') {
                    return [pscustomobject]@{ NameServer = '127.0.0.1'; DhcpNameServer = '10.0.0.53'; EnableDHCP = 1 }
                }
                return [pscustomobject]@{ NameServer = '127.0.0.1, 10.0.0.54'; DhcpNameServer = '192.168.1.1'; EnableDHCP = 0 }
            }

            try {
                Save-OpenPathInstallerOriginalDnsSnapshot -OpenPathRoot $script:installerSnapshotRoot | Should -BeTrue

                $snapshotPath = Get-OpenPathInstallerOriginalDnsSnapshotPath -OpenPathRoot $script:installerSnapshotRoot
                $payload = Get-Content -LiteralPath $snapshotPath -Raw | ConvertFrom-Json
                $payload.version | Should -Be 3
                $payload.PSObject.Properties['adapters'] | Should -Not -BeNullOrEmpty
                @($payload.adapters).Count | Should -Be 2

                $entries = @{}
                foreach ($entry in @($payload.adapters)) {
                    $entries[[string]$entry.InterfaceGuid] = $entry
                }

                [string]$entries['dhcp-guid'].Origin | Should -Be 'dhcp'
                @($entries['dhcp-guid'].ServerAddresses) | Should -Not -Contain '127.0.0.1'
                [string]$entries['static-guid'].Origin | Should -Be 'static'
                (@($entries['static-guid'].ServerAddresses) -join ',') | Should -Be '10.0.0.54'
            }
            finally {
                Remove-Item Function:\Get-NetAdapter -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-DnsClientServerAddress -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-ItemProperty -ErrorAction SilentlyContinue
                Remove-Variable -Name installerSnapshotRoot -Scope Script -ErrorAction SilentlyContinue
            }
        }
    }

    Context "DNS probe guidance" {
        It "Derives the suggested nslookup domain from the shared probe list" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $runtimeHelper = Get-Content $runtimeHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Write-OpenPathInstallerSummary',
                'Installer.Runtime.ps1'
            )
            Assert-ContentContainsAll -Content $runtimeHelper -Needles @(
                'Get-OpenPathDnsProbeDomains',
                'nslookup $dnsProbeDomain 127.0.0.1'
            )
            $content.Contains('Test-DNSResolution -Domain "google.com"') | Should -BeFalse
            $content.Contains('nslookup google.com 127.0.0.1') | Should -BeFalse
        }

        It "Does not fail the installer summary when the firewall helper is unavailable" {
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"

            function Test-AcrylicInstalled { return $true }
            function Test-DNSResolution { return $true }
            function Get-ScheduledTask { return @() }
            Remove-Item function:\Test-FirewallActive -ErrorAction SilentlyContinue

            . $runtimeHelperPath

            { Get-OpenPathInstallerChecks } | Should -Not -Throw
            $checks = @(Get-OpenPathInstallerChecks)
            ($checks | Where-Object { $_.Name -eq 'Firewall' }).Status | Should -Be 'WARN'
        }

        It "Imports runtime modules globally for dot-sourced installer helpers" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\Common.psm1" -Force -Global',
                'Import-Module "$OpenPathRoot\lib\Firewall.psm1" -Force -Global',
                'Import-Module "$OpenPathRoot\lib\AppControl.psm1" -Force -Global',
                "Get-Command -Name 'AppControl\Set-OpenPathNonAdminAppControl' -ErrorAction Stop",
                "Get-Command -Name 'AppControl\Test-OpenPathNonAdminAppControlActive' -ErrorAction Stop",
                "Get-Command -Name 'AppControl\Remove-OpenPathNonAdminAppControl' -ErrorAction Stop",
                "Get-Command -Name 'AppControl\Sync-OpenPathRestrictedGroup' -ErrorAction Stop",
                'Import-Module "$OpenPathRoot\lib\DNS.psm1" -Force -Global',
                'Import-Module "$OpenPathRoot\lib\Browser.psm1" -Force -Global',
                'Import-Module "$OpenPathRoot\lib\Services.psm1" -Force -Global'
            )
        }

        It "Keeps deferred enrollment save failures diagnosable without exposing state" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $offlinePath = Join-Path $PSScriptRoot "..\lib\install\Installer.Offline.ps1"
            $offlineContent = Get-Content $offlinePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "`$script:OpenPathInstallerCurrentPhase = 'enrollment-attempt'",
                "`$script:OpenPathInstallerCurrentPhase = 'enrollment-save-pending'",
                "`$script:OpenPathInstallerCurrentPhase = 'enrollment-pending-saved'"
            )
            Assert-ContentContainsAll -Content $offlineContent -Needles @(
                "Write-OpenPathOfflineInstallPhase -Path `$FailureStatusPath -Phase 'enrollment-pending-protect'",
                "Write-OpenPathOfflineInstallPhase -Path `$FailureStatusPath -Phase 'enrollment-pending-write'",
                "Write-OpenPathOfflineInstallPhase -Path `$FailureStatusPath -Phase 'enrollment-pending-acl'",
                "Write-OpenPathOfflineInstallPhase -Path `$FailureStatusPath -Phase 'enrollment-pending-complete'"
            )
            $content | Should -Match ([regex]::Escape("if (`$phase -notin @('acrylic-install-local', 'enrollment-save-pending') -or -not `$FailureStatusPath)"))
        }

        It "Classifies pending ACL failures without exposing raw exception data" {
            $offlinePath = Join-Path $PSScriptRoot "..\lib\install\Installer.Offline.ps1"
            $content = Get-Content $offlinePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Get-OpenPathPendingEnrollmentAclFailurePhase',
                'enrollment-pending-acl-access',
                'enrollment-pending-acl-descriptor',
                'enrollment-pending-acl-command',
                'enrollment-pending-acl-failed',
                'Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase $aclFailurePhase'
            )
            $content | Should -Not -Match 'Write-OpenPathOfflineInstallPhase\s+-Path\s+\$FailureStatusPath\s+-Phase\s+\$\{?\$_'
        }

        It "Loads the installer cleanup helper before install steps can mutate an existing runtime" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                ". (Join-Path `$installerHelperRoot 'Installer.Cleanup.ps1')",
                'Copy-OpenPathInstallerSourceForReinstall',
                'Invoke-OpenPathInstallerExistingInstallCleanup',
                '-KeepAcrylic',
                '-KeepLogs'
            )

            $snapshotIndex = $content.IndexOf('Copy-OpenPathInstallerSourceForReinstall')
            $cleanupIndex = $content.IndexOf('Invoke-OpenPathInstallerExistingInstallCleanup')
            $directoryIndex = $content.IndexOf('Initialize-OpenPathInstallDirectories')
            $copyIndex = $content.IndexOf('Copy-OpenPathInstallerRuntime')

            $snapshotIndex | Should -BeGreaterThan -1
            $cleanupIndex | Should -BeGreaterThan -1
            $snapshotIndex | Should -BeLessThan $cleanupIndex
            $cleanupIndex | Should -BeLessThan $directoryIndex
            $cleanupIndex | Should -BeLessThan $copyIndex
        }

        It "Stages the advertised uninstaller into the installed root" {
            $stagingPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $stagingPath -Raw

            $content | Should -Match '\$rootScripts\s*=\s*@\(''OpenPath\.ps1'',\s*''Rotate-Token\.ps1'',\s*''Uninstall-OpenPath\.ps1''\)'
            $content | Should -Match 'Copy-Item \$sourcePath -Destination \(Join-Path \$OpenPathRoot \$rootScript\)'
        }

        It "Stages the prebuilt openpathd and its metadata into the installed root" {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1")
            function Write-InstallerVerbose { param($Message) }
            function Write-InstallerWarning { param($Message) }

            $package = Join-Path $TestDrive 'package'
            $windows = Join-Path $package 'windows'
            New-Item -ItemType Directory -Path $windows -Force | Out-Null
            foreach ($name in 'lib', 'scripts') {
                Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\$name") -Destination $windows -Recurse -Force
            }
            Copy-Item -LiteralPath (Join-Path $PSScriptRoot "..\..\runtime") -Destination $package -Recurse -Force
            $prebuilt = Join-Path $windows 'agent\prebuilt'
            New-Item -ItemType Directory -Path $prebuilt -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $prebuilt 'openpathd.exe') -Value 'binary' -Encoding ASCII
            Set-Content -LiteralPath (Join-Path $prebuilt 'openpathd.prebuilt.json') -Value '{}' -Encoding ASCII

            $installed = Join-Path $TestDrive 'installed'
            foreach ($name in 'lib\internal', 'scripts', 'browser-extension\firefox') {
                New-Item -ItemType Directory -Path (Join-Path $installed $name) -Force | Out-Null
            }

            Copy-OpenPathInstallerRuntime -ScriptDir $windows -OpenPathRoot $installed

            Test-Path -LiteralPath (Join-Path $installed 'agent\prebuilt\openpathd.exe') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $installed 'agent\prebuilt\openpathd.prebuilt.json') | Should -BeTrue
        }

        It "Names <Engine> in the final check list" -ForEach @(
            @{ Engine = 'openpathd'; CheckName = 'openpathd DNS' },
            @{ Engine = 'acrylic'; CheckName = 'Acrylic DNS' }
        ) {
            . (Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1")
            $script:checkEngine = $Engine
            function Get-OpenPathDnsEngineState { [pscustomobject]@{ ActiveEngine = $script:checkEngine } }
            function Get-Service { param($Name, $ErrorAction) [pscustomobject]@{ Name = $Name; Status = 'Running' } }
            function Test-AcrylicInstalled { return $true }
            function Test-DNSResolution { return $true }
            function Get-ScheduledTask { return @() }

            $checks = @(Get-OpenPathInstallerChecks)

            ($checks | Where-Object { $_.Name -eq $CheckName }).Status | Should -Be 'OK'
            @($checks | Where-Object { $_.Name -in 'openpathd DNS', 'Acrylic DNS' }).Count | Should -Be 1
        }

        It "Skips blank preflight validation lines before reporting installer errors" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content | Should -Match '\$validationOutput\s*\|\s*Where-Object\s*\{\s*-not\s*\[string\]::IsNullOrWhiteSpace\(\$_\)\s*\}\s*\|\s*ForEach-Object\s*\{\s*Write-InstallerError\s+"\$_"\s*\}'
        }

        It "Stages the agent release public key so a fresh install can verify canary releases" {
            # The extension-filtered lib copy skips data files; without the key the
            # canary verifier rejects every signed release (fresh enrollments never
            # leave the stable build).
            $stagingPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Staging.ps1"
            $content = Get-Content $stagingPath -Raw

            $content | Should -Match '(?s)function Copy-OpenPathInstallerRuntime.*?lib\\agent-release-public-key\.xml.*?Copy-Item.*?\$OpenPathRoot\\lib\\'
            $content | Should -Match 'Agent release public key not found in installer package'
        }

        It "Defines reinstall cleanup as full OpenPath removal while preserving Acrylic and logs" {
            $cleanupHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Cleanup.ps1"
            Test-Path $cleanupHelperPath | Should -BeTrue
            $cleanupHelper = Get-Content $cleanupHelperPath -Raw

            Assert-ContentContainsAll -Content $cleanupHelper -Needles @(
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
                'Remove-OpenPathInstallerInstallRoot -KeepLogs:$KeepLogs'
            )
            $cleanupHelper | Should -Not -Match '/UNINSTALL'
            $cleanupHelper | Should -Not -Match 'Remove-Item.*Acrylic DNS Proxy'
        }

        It "Reads installer config values through the dictionary returned by the config helper" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Get-OpenPathInstallerConfigValue',
                '$Config -is [System.Collections.IDictionary]',
                '$Config.Contains($PropertyName)',
                '$appControlIntent = Get-OpenPathInstallerAppControlIntent -OpenPathRoot $OpenPathRoot -FallbackConfig $config',
                '$enableNonAdminAppControl = [bool]$appControlIntent.Required',
                '$nonAdminAppControlMode = [string]$appControlIntent.Mode',
                '$classroomApplications = @($appControlIntent.ClassroomApplications)',
                '$appControlProfile = [string](Get-OpenPathInstallerConfigValue -Config $config -PropertyName ''appControlProfile'''
            )
        }

        It "Removes stale OpenPath AppLocker rules when managed browser boundary is disabled" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content | Should -Match '(?s)if \(\$enableNonAdminAppControl\).*?\$script:OpenPathAppControlCommands\.Set.*?else \{.*?\$script:OpenPathAppControlCommands\.Remove.*?-Confirm:\$false.*?Managed browser boundary disabled; AppLocker boundary not applied'
        }

        It "Syncs the restricted group before applying AppControl in the app-control phase" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content (Join-Path $PSScriptRoot "..\lib\AppControl.psm1") -Raw

            $content | Should -Match '(?s)Enter-OpenPathAppControlTransaction.*?Sync-OpenPathRestrictedGroup\s+-CreateIfMissing \$true'
            $syncIndex = [regex]::Match(
                $content,
                '(?s)Sync-OpenPathRestrictedGroup\s+-CreateIfMissing \$true').Index
            $setIndex = $content.IndexOf('Set-AppLockerPolicy -XMLPolicy $policyPath')
            $syncIndex | Should -BeGreaterThan -1
            $setIndex | Should -BeGreaterThan -1
            $syncIndex | Should -BeLessThan $setIndex
        }

        It "Fails the app-control phase when restricted group sync returns false" {
            $scriptPath = Join-Path $PSScriptRoot "..\lib\AppControl.psm1"
            $content = Get-Content $scriptPath -Raw

            $content | Should -Match '(?s)if \(-not \(Sync-OpenPathRestrictedGroup\s+-CreateIfMissing \$true\s+-DiagnosticStatusPath \$DiagnosticStatusPath\)\) \{.*?throw ''appcontrol_restricted_group_sync_failed'''
        }

        It "Fails the app-control phase when required AppControl cannot be applied and validated" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content | Should -Match "\$phaseResult = Invoke-OpenPathPlannedPhase -Name 'app-control'"
            $content | Should -Not -Match "\$phaseResult = Invoke-OpenPathPlannedWarningPhase -Name 'app-control'"
            $content | Should -Match '(?s)\$appControlApplied = \[bool\]\(& \$script:OpenPathAppControlCommands\.Set.*?-ApprovedBrowsers \$approvedStudentBrowsers'
            $content | Should -Match '(?s)if \(-not \$appControlApplied\) \{.*?throw ''Set-OpenPathNonAdminAppControl did not apply the required AppControl boundary\.'''
            $content | Should -Match '(?s)\$script:OpenPathAppControlCommands\.Test\s+`?\s*-Mode \$nonAdminAppControlMode\s+`?\s*-ApprovedBrowsers \$approvedStudentBrowsers'
            $content | Should -Match 'Assert-OpenPathInstallPhaseSucceeded -Result \$phaseResult'
        }
    }

    Context "SSE bootstrap" {
        It "Starts the SSE listener only after enrollment and first update can provide request config" {
            $scriptPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
            $runtimeHelperPath = Join-Path $PSScriptRoot "..\lib\install\Installer.Runtime.ps1"
            $content = Get-Content $scriptPath -Raw
            $runtimeHelper = Get-Content $runtimeHelperPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Register-OpenPathTask -OpenPathRoot $OpenPathRoot -UpdateIntervalMinutes 5 -WatchdogIntervalMinutes 1',
                'Invoke-OpenPathInstallerFirstUpdate',
                'Start-OpenPathInstallerRealtimeUpdates'
            )

            Assert-ContentContainsAll -Content $runtimeHelper -Needles @(
                'function Start-OpenPathInstallerRealtimeUpdates',
                'Get-OpenPathBrowserRequestReadiness',
                'Start-OpenPathTask -TaskType SSE'
            )

            $content | Should -Match '(?s)Invoke-OpenPathInstallerEnrollment.*Invoke-OpenPathInstallerFirstUpdate.*Register-OpenPathTask -OpenPathRoot \$OpenPathRoot -UpdateIntervalMinutes 5 -WatchdogIntervalMinutes 1.*Start-OpenPathInstallerRealtimeUpdates'
            $content | Should -Not -Match '(?s)Register-OpenPathTask -OpenPathRoot \$OpenPathRoot -UpdateIntervalMinutes 5 -WatchdogIntervalMinutes 1.*Start-OpenPathTask -TaskType SSE.*Invoke-OpenPathInstallerEnrollment'
        }
    }

    Context "Firefox readiness phase after a forced policy refresh" {
        BeforeAll {
            function Get-OpenPathReadinessPhaseAction {
                $installerPath = Join-Path $PSScriptRoot "..\Install-OpenPath.ps1"
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($installerPath, [ref]$null, [ref]$null)
                $call = $ast.Find({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst] -and
                        $node.GetCommandName() -eq 'Invoke-OpenPathPlannedPhase' -and
                        $node.Extent.Text -match "-Name 'firefox-managed-extension-ready'"
                    }, $true)
                $scriptBlockAst = $call.Find({ param($node) $node -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }, $true)
                return [scriptblock]::Create($scriptBlockAst.Extent.Text.Trim().TrimStart('{').TrimEnd('}'))
            }
        }

        BeforeEach {
            $script:readinessCalls = [System.Collections.Generic.List[string]]::new()
            $script:readinessErrors = [System.Collections.Generic.List[string]]::new()
            $script:readinessWarnings = [System.Collections.Generic.List[string]]::new()
            $script:readinessRefreshArgs = $null
            $script:readinessResult = [pscustomobject]@{ Ready = $true; FailureCode = ''; Message = '' }
            $script:readinessRefreshExitCode = 0
            $script:classroomModeRequested = $true
            $script:pendingEnrollment = $false

            function global:Start-OpenPathInstallTimedStep { param($Name) }
            function global:Complete-OpenPathInstallTimedStep { param($Name, $Status, $ErrorMessage) }
            function global:Get-OpenPathConfig { [pscustomobject]@{ apiUrl = 'https://openpath.example.invalid' } }
            function global:Write-InstallerVerbose { param($Message) }
            function global:Write-InstallerWarning { param($Message) $script:readinessWarnings.Add([string]$Message) }
            function global:Write-InstallerError { param($Message) $script:readinessErrors.Add([string]$Message) }
            function global:Invoke-OpenPathPolicyRefresh {
                param([switch]$Force, [int]$TimeoutSeconds = 0)
                $script:readinessCalls.Add('refresh')
                $script:readinessRefreshArgs = [pscustomobject]@{ Force = $Force.IsPresent; TimeoutSeconds = $TimeoutSeconds }
                return [pscustomobject]@{ ExitCode = $script:readinessRefreshExitCode; DurationMs = 12 }
            }
            function global:Test-OpenPathFirefoxManagedExtensionReady {
                param($Config)
                $script:readinessCalls.Add('ready')
                return $script:readinessResult
            }
        }

        AfterEach {
            foreach ($name in 'Start-OpenPathInstallTimedStep', 'Complete-OpenPathInstallTimedStep', 'Get-OpenPathConfig', 'Write-InstallerVerbose', 'Write-InstallerWarning', 'Write-InstallerError', 'Invoke-OpenPathPolicyRefresh', 'Test-OpenPathFirefoxManagedExtensionReady') {
                Remove-Item "Function:\$name" -ErrorAction SilentlyContinue
            }
        }

        It "Refreshes policy with -Force before testing readiness" {
            $action = Get-OpenPathReadinessPhaseAction
            & $action

            @($script:readinessCalls) | Should -Be @('refresh', 'ready')
            $script:readinessRefreshArgs.Force | Should -BeTrue
            $script:readinessRefreshArgs.TimeoutSeconds | Should -Be 120
        }

        It "Treats a failed refresh as a warning and lets readiness decide" {
            $script:readinessRefreshExitCode = 1
            $action = Get-OpenPathReadinessPhaseAction
            { & $action } | Should -Not -Throw

            @($script:readinessCalls) | Should -Be @('refresh', 'ready')
            @($script:readinessWarnings | Where-Object { $_ -match 'ExitCode' }).Count | Should -BeGreaterThan 0
            @($script:readinessWarnings | Where-Object { $_ -match 'restart' }).Count | Should -BeGreaterThan 0
        }

        It "Does not refresh or test readiness outside registered classroom mode" {
            $script:pendingEnrollment = $true
            $action = Get-OpenPathReadinessPhaseAction
            & $action

            @($script:readinessCalls).Count | Should -Be 0
        }

        It "Externally managed failure prints the full admin entry" {
            $adminEntry = '{"openpath-block-monitor@openpath":{"installation_mode":"force_installed","install_url":"https://openpath.example.invalid/api/extensions/firefox/openpath.xpi"}}'
            $script:readinessResult = [pscustomobject]@{
                Ready = $false
                FailureCode = 'firefox-machine-policy-externally-managed'
                Message = "Firefox ExtensionSettings is managed by GPO 'School Firefox' (owner=domain-gpo).`nAdd this entry to that policy:`n$adminEntry"
            }
            $action = Get-OpenPathReadinessPhaseAction
            { & $action } | Should -Throw '*readiness validation failed*'

            $printed = @($script:readinessErrors) -join "`n"
            $printed | Should -Match 'firefox-machine-policy-externally-managed'
            $printed | Should -Match 'School Firefox'
            $printed.Contains($adminEntry) | Should -BeTrue
        }

        It "Warns instead of silently skipping when the policy refresh command is unavailable" {
            Remove-Item Function:\Invoke-OpenPathPolicyRefresh -ErrorAction SilentlyContinue
            $action = Get-OpenPathReadinessPhaseAction
            & $action

            @($script:readinessCalls) | Should -Be @('ready')
            @($script:readinessWarnings | Where-Object { $_ -match 'Invoke-OpenPathPolicyRefresh is not available' }).Count | Should -Be 1
        }

        It "Browser.psm1 exports the policy refresh and Firefox removal commands the installer consumes" {
            $browserModule = Get-Content (Join-Path $PSScriptRoot "..\lib\Browser.psm1") -Raw
            $exportBlock = [regex]::Match($browserModule, '(?s)Export-ModuleMember -Function @\((.*?)\r?\n\)').Groups[1].Value
            foreach ($name in 'Invoke-OpenPathPolicyRefresh', 'Remove-OpenPathFirefoxMachineExtensionPolicy', 'Get-OpenPathPolicyValueOwner', 'Remove-BrowserPolicy') {
                $exportBlock | Should -Match "'$name'"
            }
        }

        It "Wires the refresh immediately before the readiness check in the installer source" {
            $content = Get-Content (Join-Path $PSScriptRoot "..\Install-OpenPath.ps1") -Raw
            $content | Should -Match '(?s)Invoke-OpenPathPolicyRefresh -Force -TimeoutSeconds 120.*Test-OpenPathFirefoxManagedExtensionReady -Config \$firefoxReadyConfig'
        }
    }

    Context "Update browser policy config handoff" {
        It "Passes the already loaded update config into browser policy application" {
            $applyPath = Join-Path $PSScriptRoot "..\lib\internal\Update.Script.Apply.ps1"
            $browserPath = Join-Path $PSScriptRoot "..\lib\Browser.psm1"
            $reconcilerPath = Join-Path $PSScriptRoot "..\lib\internal\EndpointStateReconciler.ps1"
            $applyContent = Get-Content $applyPath -Raw
            $browserContent = Get-Content $browserPath -Raw
            $reconcilerContent = Get-Content $reconcilerPath -Raw

            Assert-ContentContainsAll -Content $applyContent -Needles @(
                'Invoke-OpenPathEndpointStateRepairPlan `',
                '-Config $Config `',
                '-BlockedPaths $Whitelist.BlockedPaths'
            )
            Assert-ContentContainsAll -Content $reconcilerContent -Needles @(
                'Set-AllBrowserPolicy -BlockedPaths $BlockedPaths -Config $Config'
            )
            Assert-ContentContainsAll -Content $browserContent -Needles @(
                'function Set-AllBrowserPolicy',
                'Sync-OpenPathFirefoxManagedExtensionPolicy -Config $Config',
                'Set-ChromePolicy -BlockedPaths $BlockedPaths -Config $Config'
            )
        }
    }
}

Describe "Uninstaller" {
    Context "Running task cleanup" {
        It "Stops scheduled tasks and OpenPath-rooted processes before removing installed files" {
            $scriptPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $leafPath = Join-Path $PSScriptRoot "..\lib\internal\Cleanup.ProcessesAndTasks.ps1"
            $content = Get-Content $scriptPath -Raw
            $leafContent = Get-Content $leafPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Stop-OpenPathRootedProcess',
                'Remove-OpenPathInstallRoot',
                'lib\internal\Cleanup.ProcessesAndTasks.ps1'
            )
            Assert-ContentContainsAll -Content $leafContent -Needles @(
                'Stop-ScheduledTask -TaskName $task.TaskName',
                '([string]$_.Path).StartsWith($OpenPathRoot, [System.StringComparison]::OrdinalIgnoreCase)',
                '$_.CommandLine -like "*$OpenPathRoot*"'
            )
        }
    }

    Context "Acrylic service removal" {
        BeforeAll {
            if (-not (Get-Command -Name 'Stop-Service' -ErrorAction SilentlyContinue)) {
                # non-Windows pwsh has no Stop-Service cmdlet; provide a mockable stub.
                function global:Stop-Service { param([string]$Name, [switch]$Force, [switch]$NoWait) }
            }
            if (-not (Get-Command -Name 'Get-CimInstance' -ErrorAction SilentlyContinue)) {
                function global:Get-CimInstance { param([string]$ClassName, [string]$Filter) }
            }
            $script:serviceLeafPath = Join-Path $PSScriptRoot "..\lib\internal\Cleanup.ProcessesAndTasks.ps1"
            . $script:serviceLeafPath
            $uninstallPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPath, [ref]$null, [ref]$null)
            $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Remove-OpenPathAcrylicService' }, $true) | Select-Object -First 1
            . ([scriptblock]::Create($fn.Extent.Text))
        }

        BeforeEach {
            # No test here may reach a process of the machine that runs it.
            Mock Get-CimInstance { }
            Mock Get-Process { }
            Mock Stop-Process { }
            Mock Start-Sleep { }
        }

        It "Deletes the Acrylic service without waiting for the /UNINSTALL helper" {
            $scriptPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $leafContent = Get-Content $script:serviceLeafPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Remove-OpenPathAcrylicService',
                'Remove-OpenPathWindowsService -ServiceName $ServiceName'
            )
            Assert-ContentContainsAll -Content $leafContent -Needles @(
                '& sc.exe delete $ServiceName',
                '$delete.ExitCode -in @(0, 1060, 1072)'
            )
            foreach ($text in @($content, $leafContent)) {
                $text | Should -Not -Match "-ArgumentList\s+'/UNINSTALL'"
                $text | Should -Not -Match 'Start-Process -FilePath .*AcrylicService'
                $text | Should -Not -Match 'WaitForExit\(120000\)'
            }
        }

        It "Stops the service and treats an already-removed service as success" {
            $script:serviceReads = 0
            Mock Get-Service {
                $script:serviceReads++
                if ($script:serviceReads -eq 1) { [pscustomobject]@{ Name = 'AcrylicDNSProxySvc'; Status = 'Running' } }
            }
            Mock Stop-Service { }
            Mock Invoke-OpenPathScDelete { [pscustomobject]@{ ExitCode = 1060; Output = '' } }

            $result = Remove-OpenPathAcrylicService -ServiceName 'AcrylicDNSProxySvc'

            $result.Success | Should -BeTrue
            $result.ExitCode | Should -Be 1060
            Should -Invoke Stop-Service -Times 1 -Exactly -ParameterFilter { $Name -eq 'AcrylicDNSProxySvc' }
            Should -Invoke Invoke-OpenPathScDelete -Times 1 -Exactly -ParameterFilter { $ServiceName -eq 'AcrylicDNSProxySvc' }
        }

        It "Reports an unexpected service deletion failure" {
            Mock Get-Service { [pscustomobject]@{ Name = 'AcrylicDNSProxySvc'; Status = 'Stopped' } }
            Mock Stop-Service { }
            Mock Invoke-OpenPathScDelete { [pscustomobject]@{ ExitCode = 5; Output = 'Access is denied.' } }

            $result = Remove-OpenPathAcrylicService -ServiceName 'AcrylicDNSProxySvc'

            $result.Success | Should -BeFalse
            $result.Detail | Should -Match 'Access is denied'
        }
    }

    Context "Firefox native host cleanup" {
        It "Removes Firefox native messaging registry entries and staged host artifacts" {
            $scriptPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $leafPath = Join-Path $PSScriptRoot "..\lib\internal\Cleanup.Artifacts.ps1"
            $content = Get-Content $scriptPath -Raw
            $leafContent = Get-Content $leafPath -Raw

            Assert-ContentContainsAll -Content $leafContent -Needles @(
                'Mozilla\NativeMessagingHosts\whitelist_native_host',
                'WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host'
            )
            Assert-ContentContainsAll -Content $content -Needles @(
                'Get-OpenPathFirefoxNativeHostRegistryPaths',
                'OpenPath-NativeHost.ps1',
                'OpenPath-NativeHost.cmd',
                'NativeHost.State.ps1',
                'NativeHost.Protocol.ps1',
                'NativeHost.Actions.ps1'
            )
        }

        It "Skips registry deletion when Firefox native host keys are already absent" {
            $scriptPath = Join-Path $PSScriptRoot "..\Uninstall-OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Convert-ToRegistryProviderPath',
                'return "Registry::HKEY_LOCAL_MACHINE\\$($RegistryPath.Substring(5))"',
                'if ($RegistryPath -match ''^HKLM\\'')',
                'if (Test-Path $providerPath)',
                'Remove-Item -Path $providerPath -Recurse -Force -ErrorAction SilentlyContinue'
            )
            $content.Contains('& reg.exe DELETE $registryPath /f 2>$null | Out-Null') | Should -BeFalse
        }
    }

    Context 'Phase plan coverage (Phase 8)' {
        BeforeAll {
            . (Join-Path $PSScriptRoot '..\lib\install\Installer.Plan.ps1')
        }

        It 'Only invokes install phases that exist in the install plan' {
            $plan = New-OpenPathInstallPlan -Parameters @{} -OpenPathRoot 'C:\OpenPath' -ScriptDir 'C:\pkg\windows'
            $phaseNames = @($plan.Phases | ForEach-Object { [string]$_.Name })
            $phaseNames | Should -Contain 'summary'
            # A warning phase that is not declared in the plan makes
            # Get-OpenPathInstallPhaseFromPlan throw after the summary has been
            # written, which turns a completed install into a failed one.
            $installerText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\Install-OpenPath.ps1') -Raw
            $usedPhases = @(
                [regex]::Matches($installerText, "Invoke-OpenPathPlanned(?:Warning)?Phase\s+-Name\s+'([^']+)'") |
                    ForEach-Object { [string]$_.Groups[1].Value } |
                    Sort-Object -Unique
            )
            $usedPhases.Count | Should -BeGreaterThan 8
            foreach ($phaseName in $usedPhases) {
                $phaseNames | Should -Contain $phaseName -Because "Install-OpenPath.ps1 invokes phase '$phaseName'"
            }
        }
    }

    Context 'Privacy notice (Phase 8b R5)' {
        BeforeAll {
            . (Join-Path $PSScriptRoot '..\lib\install\Installer.Plan.ps1')
            . (Join-Path $PSScriptRoot '..\lib\install\Installer.Runtime.ps1')
        }

        It 'Describes every transfer and the configured server without leaking the token' {
            $lines = @(Get-OpenPathInstallerPrivacyNotice -ApiUrl 'https://api.example.test/' -WhitelistUrl 'https://api.example.test/w/secret-token-123/whitelist.txt')
            $text = $lines -join "`n"
            $text | Should -Match 'nothing is sent to third parties'
            $text | Should -Match 'Enrollment \(alta\)'
            $text | Should -Match 'Whitelist sync'
            $text | Should -Match 'Health reports'
            $text | Should -Match 'Student requests'
            $text | Should -Match 'https://api\.example\.test/trpc/healthReports\.submit'
            $text | Should -Match '/w/\[redacted\]/whitelist\.txt'
            $text | Should -Match 'Acrylic DNS Proxy'
            $text | Should -Match 'download\.mozilla\.org'
            $text.Contains('secret-token-123') | Should -BeFalse
            $text | Should -Match 'cannot be disabled'
        }

        It 'Prints the notice as part of the unattended install summary' {
            $captured = New-Object System.Collections.ArrayList
            Mock Write-Host { param($Object) $null = $captured.Add([string]$Object) }
            Mock Write-Progress { }
            $previousVerbose = $VerbosePreference
            try {
                $VerbosePreference = 'SilentlyContinue'
                Write-OpenPathInstallerSummary `
                    -ClassroomModeRequested $true `
                    -MachineRegistered 'REGISTERED' `
                    -AgentVersion '9.9.9' `
                    -PrimaryDNS '127.0.0.1' `
                    -WhitelistUrl 'https://api.example.test/w/secret-token-123/whitelist.txt' `
                    -ApiUrl 'https://api.example.test'
            }
            finally {
                $VerbosePreference = $previousVerbose
            }
            $joined = $captured -join "`n"
            $joined | Should -Match 'nothing is sent to third parties'
            $joined | Should -Match 'Enrollment \(alta\)'
            $joined.Contains('secret-token-123') | Should -BeFalse
        }

        It 'Plans and invokes the notice as a warning phase after the summary' {
            $plan = New-OpenPathInstallPlan -Parameters @{} -OpenPathRoot 'C:\OpenPath' -ScriptDir 'C:\pkg\windows'
            $phaseNames = @($plan.Phases | ForEach-Object { [string]$_.Name })
            $phaseNames | Should -Contain 'privacy-notice'
            $phaseNames.IndexOf('privacy-notice') | Should -BeGreaterThan $phaseNames.IndexOf('summary')
            $phaseNames.IndexOf('privacy-notice') | Should -BeLessThan $phaseNames.IndexOf('sac-native-host-notice')

            $installerText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\Install-OpenPath.ps1') -Raw
            $installerText | Should -Match "Invoke-OpenPathPlannedWarningPhase -Name 'privacy-notice'"

            # Interactive display plus the persistent product log for silent installs.
            $runtimeText = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\install\Installer.Runtime.ps1') -Raw
            $runtimeText | Should -Match 'Write-InstallerNotice "  \$line"'
            $runtimeText | Should -Match 'Write-OpenPathLog "Privacy notice: \$line"'
        }
    }

    Context 'Installer failure logging and status redaction' {
        BeforeAll {
            . (Join-Path $PSScriptRoot '..\lib\install\Installer.Runtime.ps1')
        }

        It 'logs the failure before rollback and logs rollback results after it while surviving rollback' {
            $root = Join-Path $TestDrive ('fail-log-order-' + [guid]::NewGuid().ToString('N'))
            $logsDir = Join-Path $root 'data\logs'
            $statusPath = Join-Path $TestDrive ('fail-log-status-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
            $logPath = Join-Path $logsDir 'openpath.log'

            $script:linesSeenDuringRollback = @()
            $null = Invoke-OpenPathInstallerFailureHandling `
                -OpenPathRoot $root `
                -FailureStatusPath $statusPath `
                -Phase 'app-control' `
                -Code 'appcontrol_commit_failed' `
                -ErrorMessage 'Set-AppLockerPolicy refused policy' `
                -Mutated $true `
                -RollbackAction {
                    param($TargetRoot)
                    $script:linesSeenDuringRollback = @(Get-Content -LiteralPath (Join-Path $TargetRoot 'data\logs\openpath.log'))
                    return [pscustomobject]@{
                        Attempted              = $true
                        Success                = $true
                        VerifiedNonOperational = $true
                        DnsRestored            = $true
                        Errors                 = @()
                    }
                }

            @($script:linesSeenDuringRollback).Count | Should -Be 1
            $script:linesSeenDuringRollback[0] | Should -Match '\[ERROR\].*phase=app-control code=appcontrol_commit_failed message=Set-AppLockerPolicy refused policy'

            Test-Path -LiteralPath $logPath | Should -BeTrue
            $finalLines = @(Get-Content -LiteralPath $logPath)
            $finalLines.Count | Should -Be 2
            $finalLines[0] | Should -Match 'Install failed: phase=app-control code=appcontrol_commit_failed'
            $finalLines[1] | Should -Match 'Install rollback result: phase=app-control code=appcontrol_commit_failed success=True verifiedNonOperational=True dnsRestored=True errors=none'
            (Get-Content -LiteralPath $statusPath -Raw).Trim() | Should -Be 'app-control'
            (Get-Content -LiteralPath "$statusPath.code" -Raw).Trim() | Should -Be 'appcontrol_commit_failed'
            $json = Get-Content -LiteralPath "$statusPath.json" -Raw | ConvertFrom-Json
            $json.Phase | Should -Be 'app-control'
            $json.Code | Should -Be 'appcontrol_commit_failed'
        }

        It 'redacts machine and enrollment tokens from logs and status outputs' {
            $root = Join-Path $TestDrive ('fail-log-redact-' + [guid]::NewGuid().ToString('N'))
            $logsDir = Join-Path $root 'data\logs'
            $statusPath = Join-Path $TestDrive ('fail-redact-status-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
            $logPath = Join-Path $logsDir 'openpath.log'

            $urlToken = 'mach-tok-secret-999'
            $enrollToken = 'enroll-tok-secret-888'
            $sensitive = @(Get-OpenPathInstallerSensitiveValues `
                    -WhitelistUrl "https://api.example.test/w/$urlToken/whitelist.txt" `
                    -EnrollmentToken $enrollToken)

            $rawError = "Failed GET https://api.example.test/w/$urlToken/whitelist.txt?token=query-secret-777 Authorization: Bearer bearer-secret-666 enroll=$enrollToken`nsecond-line"
            $result = Invoke-OpenPathInstallerFailureHandling `
                -OpenPathRoot $root `
                -FailureStatusPath $statusPath `
                -Phase 'enrollment' `
                -Code 'enrollment_failed' `
                -ErrorMessage $rawError `
                -Mutated $false `
                -SensitiveValues $sensitive

            $logText = Get-Content -LiteralPath $logPath -Raw
            $statusText = (Get-Content -LiteralPath $statusPath -Raw) + (Get-Content -LiteralPath "$statusPath.code" -Raw) + (Get-Content -LiteralPath "$statusPath.json" -Raw)
            foreach ($secret in @($urlToken, $enrollToken, 'query-secret-777', 'bearer-secret-666')) {
                $logText | Should -Not -Match ([regex]::Escape($secret))
                $statusText | Should -Not -Match ([regex]::Escape($secret))
                $result.RedactedMessage | Should -Not -Match ([regex]::Escape($secret))
            }
            $logText | Should -Match '/w/\[redacted\]/'
        }

        It 'keeps the original failure first when rollback itself throws' {
            $root = Join-Path $TestDrive ('fail-both-' + [guid]::NewGuid().ToString('N'))
            $logsDir = Join-Path $root 'data\logs'
            $statusPath = Join-Path $TestDrive ('fail-both-status-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $logsDir -Force | Out-Null
            $logPath = Join-Path $logsDir 'openpath.log'

            $null = Invoke-OpenPathInstallerFailureHandling `
                -OpenPathRoot $root `
                -FailureStatusPath $statusPath `
                -Phase 'app-control' `
                -Code 'appcontrol_failed' `
                -ErrorMessage 'primary app-control failure' `
                -Mutated $true `
                -RollbackAction { throw 'secondary rollback failure' }

            $lines = @(Get-Content -LiteralPath $logPath)
            $lines.Count | Should -Be 2
            $lines[0] | Should -Match 'primary app-control failure'
            $lines[1] | Should -Match 'secondary rollback failure'
            $json = Get-Content -LiteralPath "$statusPath.json" -Raw | ConvertFrom-Json
            $json.Phase | Should -Be 'app-control'
            $json.Code | Should -Be 'appcontrol_failed'
            $json.RollbackResult.Success | Should -BeFalse
            $json.RollbackResult.DnsRestored | Should -BeFalse
        }

        It 'writes only bounded code tokens to .code and .json and drops free text' {
            $statusPath = Join-Path $TestDrive ('fail-code-bound-' + [guid]::NewGuid().ToString('N'))

            Write-OpenPathInstallerFailureStatus -Path $statusPath -Phase 'app-control' -Code 'free text with spaces!' -RollbackAttempted $false
            (Get-Content -LiteralPath $statusPath -Raw).Trim() | Should -Be 'app-control'
            Test-Path -LiteralPath "$statusPath.code" | Should -BeFalse
            (Get-Content -LiteralPath "$statusPath.json" -Raw | ConvertFrom-Json).Code | Should -Be ''

            Write-OpenPathInstallerFailureStatus -Path $statusPath -Phase 'system-support' -Code 'install_unsupported_app_control' -RollbackAttempted $false
            (Get-Content -LiteralPath $statusPath -Raw).Trim() | Should -Be 'system-support'
            (Get-Content -LiteralPath "$statusPath.code" -Raw).Trim() | Should -Be 'install_unsupported_app_control'
            (Get-Content -LiteralPath "$statusPath.json" -Raw | ConvertFrom-Json).Code | Should -Be 'install_unsupported_app_control'

            # Clearing code removes any stale .code file from an earlier run.
            Write-OpenPathInstallerFailureStatus -Path $statusPath -Phase 'preflight' -Code '' -RollbackAttempted $false
            Test-Path -LiteralPath "$statusPath.code" | Should -BeFalse
        }
    }

    Context 'AppControl edition notice suppression under MDM' {
        BeforeAll {
            $installerPath = Join-Path $PSScriptRoot '..\Install-OpenPath.ps1'
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($installerPath, [ref]$tokens, [ref]$parseErrors)
            $parseErrors.Count | Should -Be 0
            $cmd = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Invoke-OpenPathPlannedWarningPhase' -and
                    $node.Extent.Text -match "-Name\s+'app-control-edition-notice'"
                }, $true)
            $cmd | Should -Not -BeNullOrEmpty
            $actionIndex = -1
            for ($i = 0; $i -lt $cmd.CommandElements.Count; $i++) {
                if ($cmd.CommandElements[$i] -is [System.Management.Automation.Language.CommandParameterAst] -and
                    $cmd.CommandElements[$i].ParameterName -eq 'Action') {
                    $actionIndex = $i + 1
                    break
                }
            }
            $actionIndex | Should -BeGreaterThan 0
            $script:editionNoticeBlock = $cmd.CommandElements[$actionIndex].ScriptBlock.GetScriptBlock()
            $script:createdEditionNoticeStubs = [System.Collections.Generic.List[string]]::new()
            foreach ($fnName in @('Get-OpenPathAppControlIntent', 'Get-OpenPathAppControlChannel', 'Get-OpenPathAppLockerEditionPosture', 'Write-OpenPathLog')) {
                if (-not (Get-Command -Name $fnName -ErrorAction SilentlyContinue)) {
                    Set-Item -Path "Function:\global:$fnName" -Value { param($Config, $OpenPathRoot, $Message, $Level) }
                    $script:createdEditionNoticeStubs.Add($fnName)
                }
            }
        }

        AfterAll {
            foreach ($fnName in @($script:createdEditionNoticeStubs)) {
                Remove-Item -Path "Function:\global:$fnName" -ErrorAction SilentlyContinue
            }
        }

        It 'suppresses the warning and status file when the active channel is healthy MDM' {
            $root = Join-Path $TestDrive ('ed-notice-mdm-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'lib\internal') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $root 'lib\internal\EndpointPosture.ps1') -Value '# stub' -Encoding ascii
            $warningFile = Join-Path $root 'warning.txt'
            $OpenPathRoot = $root
            $WarningStatusPath = $warningFile
            $config = [pscustomobject]@{ appControlMdmChannelEnabled = $true }
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            $script:logLines = [System.Collections.Generic.List[string]]::new()

            Mock Get-OpenPathAppControlIntent { [pscustomobject]@{ Required = $true } }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'Mdm'; ReasonCode = '' } }
            Mock Get-OpenPathAppLockerEditionPosture { throw 'must not be called when MDM is active' }
            Mock Write-Host { param($Object) $script:hostLines.Add([string]$Object) }
            Mock Write-OpenPathLog { param($Message, $Level) $script:logLines.Add([string]$Message) }

            & $script:editionNoticeBlock

            Should -Invoke Get-OpenPathAppLockerEditionPosture -Times 0 -Exactly
            $script:hostLines.Count | Should -Be 0
            $script:logLines.Count | Should -Be 0
            Test-Path -LiteralPath $warningFile | Should -BeFalse
        }

        It 'emits the warning and writes appcontrol_edition_not_enforced on unenforced GroupPolicy' {
            $root = Join-Path $TestDrive ('ed-notice-gpo-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $root 'lib\internal') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $root 'lib\internal\EndpointPosture.ps1') -Value '# stub' -Encoding ascii
            $warningFile = Join-Path $root 'warning.txt'
            $OpenPathRoot = $root
            $WarningStatusPath = $warningFile
            $config = [pscustomobject]@{ appControlMdmChannelEnabled = $false }
            $script:hostLines = [System.Collections.Generic.List[string]]::new()
            $script:logLines = [System.Collections.Generic.List[string]]::new()

            Mock Get-OpenPathAppControlIntent { [pscustomobject]@{ Required = $true } }
            Mock Get-OpenPathAppControlChannel { [pscustomobject]@{ Channel = 'GroupPolicy'; ReasonCode = 'appcontrol_edition_not_enforced' } }
            Mock Get-OpenPathAppLockerEditionPosture {
                [pscustomobject]@{
                    State     = 'not-enforced'
                    EditionId = 'Professional'
                    Build     = '19044'
                    Revision  = '1288'
                }
            }
            Mock Write-Host { param($Object) $script:hostLines.Add([string]$Object) }
            Mock Write-OpenPathLog { param($Message, $Level) $script:logLines.Add([string]$Message) }

            & $script:editionNoticeBlock

            Should -Invoke Get-OpenPathAppLockerEditionPosture -Times 1 -Exactly
            ($script:hostLines -join "`n") | Should -Match 'Web filtering is active, but AppLocker is not enforced'
            ($script:logLines -join "`n") | Should -Match 'Professional 19044\.1288'
            (Get-Content -LiteralPath $warningFile -Raw).Trim() | Should -Be 'appcontrol_edition_not_enforced'
        }
    }
}
