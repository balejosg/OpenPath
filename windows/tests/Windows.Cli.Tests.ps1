Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Operational Command Script" {
    Context "Script existence" {
        It "OpenPath.ps1 exists" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            Test-Path $scriptPath | Should -BeTrue
        }
    }

    Context "Command routing" {
        It "Routes key commands through a unified dispatcher" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content.Contains('switch ($commandName)') | Should -BeTrue
            $content.Contains("'status'") | Should -BeTrue
            $content.Contains("'update'") | Should -BeTrue
            $content.Contains("'health'") | Should -BeTrue
            $content.Contains("'self-update'") | Should -BeTrue
            $content.Contains("'enroll'") | Should -BeTrue
            $content.Contains("'rotate-token'") | Should -BeTrue
            $content.Contains("'restart'") | Should -BeTrue
            $content.Contains('Show-OpenPathStatus') | Should -BeTrue
            $content.Contains('Invoke-OpenPathAgentSelfUpdate') | Should -BeTrue
            $content.Contains('Enroll-Machine.ps1') | Should -BeTrue
        }
    }

    Context "AppControl doctor and recovery commands" {
        It "Documents and routes doctor appcontrol plus fail-closed recover-appcontrol" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "'appcontrol' {",
                'Get-OpenPathAppControlDoctorReport -OpenPathRoot $openPathRoot',
                'Unknown doctor target: $doctorTarget. Supported targets: browser, appcontrol',
                "'recover-appcontrol' {",
                '$archiveStuck = ($Arguments -contains ''--archive-stuck'') -or ($Arguments -contains ''-ArchiveStuck'')',
                'Invoke-OpenPathAppControlRecovery -OpenPathRoot $openPathRoot',
                'Get-OpenPathAppControlPendingRecovery -OpenPathRoot $openPathRoot',
                'recover-appcontrol --archive-stuck only after verifying live AppLocker policy',
                'Reset-OpenPathAppControlPendingRecovery -OpenPathRoot $openPathRoot -Confirm:$false',
                'Write-Host ''  recover-appcontrol [--archive-stuck]'
            )
            $content | Should -Match "(?s)'recover-appcontrol' \{.*?exit 1.*?Reset-OpenPathAppControlPendingRecovery"
        }
    }

    Context "Egress floor report command" {
        It "Routes egress-report to the blocked-connection report and documents it in help" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            Assert-ContentContainsAll -Content $content -Needles @(
                "'egress-report' {",
                'Get-OpenPathEgressFloorBlockedConnections -Since (Get-Date).AddHours(-$hours)',
                'Format-OpenPathEgressFloorReport -Connections $connections',
                "Write-Host '  egress-report [hours]"
            )
        }
    }

    Context "Argument forwarding" {
        It "Normalizes named arguments before invoking child scripts" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function ConvertTo-OpenPathInvocationSplat',
                '$namedArguments = @{}',
                '& $ScriptPath @namedArguments @positionalArguments'
            )
            $content.Contains('& $ScriptPath @ScriptArguments') | Should -BeFalse
        }
    }

    Context "DNS probe selection" {
        It "Uses the shared probe selection instead of hard-coding google.com" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            $content.Contains("Test-DNSResolution -Domain 'google.com'") | Should -BeFalse
            $content.Contains('Test-DNSResolution)') | Should -BeTrue
        }
    }

    Context "Module import order" {
        It "Keeps Firewall, AppControl and CaptivePortal commands after the Cli profile bootstrap" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            Assert-ContentContainsAll -Content $content -Needles @(
                "Import-Module (Join-Path `$openPathRoot 'lib\ScriptBootstrap.psm1') -Force",
                'Initialize-OpenPathScriptSession `',
                "-Profile 'Cli'",
                "'Test-FirewallActive'",
                "'Get-OpenPathNonAdminAppControlHealth'",
                "'Test-OpenPathCaptivePortalModeActive'"
            )
            $content | Should -Not -Match 'OpenPath\.ps1 failed to import required common commands'

            $openPathRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
            $escapedRoot = $openPathRoot.Replace("'", "''")
            $replay = @(
                "`$ErrorActionPreference = 'Stop'"
                "`$ProgressPreference = 'SilentlyContinue'"
                "`$WarningPreference = 'SilentlyContinue'"
                "`$InformationPreference = 'SilentlyContinue'"
                "`$openPathRoot = '$escapedRoot'"
                "Import-Module (Join-Path `$openPathRoot 'lib\ScriptBootstrap.psm1') -Force"
                "Initialize-OpenPathScriptSession -OpenPathRoot `$openPathRoot -Profile 'Cli' -ScriptName 'OpenPath.ps1-test' | Out-Null"
                "([bool](Get-Command -Name Test-FirewallActive -ErrorAction SilentlyContinue)) -and ([bool](Get-Command -Name Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue)) -and ([bool](Get-Command -Name Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue)) -and ([bool](Get-Command -Name Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue)) -and ([bool](Get-Command -Name Get-OpenPathConfig -ErrorAction SilentlyContinue))"
            ) -join "`n"
            $shell = (Get-Process -Id $PID).Path
            $output = @(& $shell -NoProfile -NonInteractive -Command $replay 2>$null)

            [string]$output[-1] | Should -Be 'True'
        }
    }

    Context "Status redaction" {
        It "Redacts tokenized whitelist URLs in status output" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Common.Redaction.ps1',
                'ConvertTo-OpenPathRedactedValue -Value $config.whitelistUrl'
            )
            $content | Should -Not -Match 'Write-Host "Whitelist URL: \$\(\$config\.whitelistUrl\)"'
        }
    }

    Context "Required boundary health" {
        It "does not allow HEALTHY status when AppControl or watchdog readiness is unhealthy" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Get-OpenPathWatchdogTaskHealth',
                'Get-OpenPathAppControlPosture',
                'Get-OpenPathEndpointHealthFindings',
                'Resolve-OpenPathEndpointHealthStatus'
            )
        }

        It "renders the active DNS failure mode and its reason" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Read-OpenPathDnsFailureModeState',
                'DNS failure mode:',
                'DNS failure reason:',
                'DNS failure since:',
                'Get-OpenPathEndpointModeState',
                'Resolve-OpenPathEndpointHealthStatus',
                'ModeReportedStatus'
            )
        }

        It "observes required boundary health without mutating scheduled tasks" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
            $functionAst = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Show-OpenPathStatus'
                }, $true)
            $functionAst | Should -Not -BeNullOrEmpty
            $functionAst.Body.GetType().Name | Should -Be 'ScriptBlockAst'
            . ([scriptblock]::Create($functionAst.Extent.Text))
            $internalPath = Join-Path (Join-Path $PSScriptRoot '..') 'lib\internal'
            . (Join-Path $internalPath 'EndpointPolicyState.ps1')
            . (Join-Path $internalPath 'EndpointHealth.ps1')
            . (Join-Path $internalPath 'EndpointStateReconciler.ps1')
            . (Join-Path $internalPath 'AppControl.Posture.ps1')

            $testRoot = Join-Path $TestDrive 'cli-health'
            New-Item -ItemType Directory -Path (Join-Path $testRoot 'data') -Force | Out-Null
            '{}' | Set-Content -LiteralPath (Join-Path $testRoot 'data\config.json')
            function global:Get-OpenPathConfig { [pscustomobject]@{ enableNonAdminAppControl = $true } }
            function global:Get-OpenPathStaleFailsafeStatePath { param([string]$OpenPathRoot) return (Join-Path $OpenPathRoot 'data\stale-failsafe-state.json') }
            function global:Read-OpenPathStaleFailsafeState { param([string]$Path) [pscustomobject]@{ Active = (Test-Path $Path); Readable = $true; EnteredAt = $null; WhitelistAgeHours = $null; ControlDomains = @() } }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot) return $null }
            function global:Get-Service { param($DisplayName) [pscustomobject]@{ Status = 'Running' } }
            function global:Get-OpenPathDnsEngineState { param([string]$OpenPathRoot) [pscustomobject]@{ ActiveEngine = 'acrylic'; Phase = 'stable'; LastFailure = $null } }
            function global:Get-OpenPathDnsEngineService { Get-Service -DisplayName '*Acrylic*' }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { param($Domain) return $true }
            function global:Test-FirewallActive { return $true }
            function global:Get-OpenPathTaskStatus { return @() }
            function global:Get-OpenPathWatchdogTaskHealth {
                param([string]$OpenPathRoot)
                [pscustomobject]@{ Healthy = $false; ReasonCodes = @('watchdog_task_missing') }
            }
            function global:Get-OpenPathNonAdminAppControlHealth {
                param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot)
                [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
            }
            function global:Get-OpenPathNonAdminAppControlHealth {
                param($Config, $OpenPathRoot)
                [pscustomobject]@{ Healthy = $false; ReasonCodes = @('appcontrol_effective_policy_absent') }
            }
            function global:Get-OpenPathWhitelistSectionsFromFile {
                param($Path)
                [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() }
            }
            function global:ConvertTo-OpenPathRedactedValue { param([string]$Value) return '<redacted>' }
            function global:Write-OpenPathLog {}
            function global:Register-ScheduledTask { throw 'status must not register tasks' }
            function global:Start-ScheduledTask { throw 'status must not start tasks' }
            function global:Enable-ScheduledTask { throw 'status must not enable tasks' }
            function global:Disable-ScheduledTask { throw 'status must not disable tasks' }
            function global:Unregister-ScheduledTask { throw 'status must not unregister tasks' }

            try {
                $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                $output | Should -Match 'Overall: DEGRADED'
            }
            finally {
                Remove-Item Function:\Get-OpenPathConfig, Function:\Get-OpenPathStaleFailsafeStatePath, Function:\Read-OpenPathStaleFailsafeState, Function:\Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-FirewallActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathDnsEngineState, Function:\Get-OpenPathDnsEngineService -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathTaskStatus, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\ConvertTo-OpenPathRedactedValue, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
                Remove-Item Function:\Register-ScheduledTask, Function:\Start-ScheduledTask, Function:\Enable-ScheduledTask, Function:\Disable-ScheduledTask, Function:\Unregister-ScheduledTask -ErrorAction SilentlyContinue
            }
        }

        It "requires durable configuration as well as healthy runtime observations" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
            $functionAst = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Show-OpenPathStatus'
                }, $true)
            . ([scriptblock]::Create($functionAst.Extent.Text))
            $internalPath = Join-Path (Join-Path $PSScriptRoot '..') 'lib\internal'
            . (Join-Path $internalPath 'EndpointPolicyState.ps1')
            . (Join-Path $internalPath 'EndpointHealth.ps1')
            . (Join-Path $internalPath 'EndpointStateReconciler.ps1')
            . (Join-Path $internalPath 'AppControl.Posture.ps1')

            $testRoot = Join-Path $TestDrive 'cli-health-healthy'
            New-Item -ItemType Directory -Path (Join-Path $testRoot 'data') -Force | Out-Null
            '{}' | Set-Content -LiteralPath (Join-Path $testRoot 'data\config.json')
            $global:opCliHealthConfig = [pscustomobject]@{ enableNonAdminAppControl = $true; appControlCommitState = 'committed'; installState = 'complete' }
            function global:Get-OpenPathConfig { $global:opCliHealthConfig }
            function global:Get-OpenPathStaleFailsafeStatePath { param([string]$OpenPathRoot) return (Join-Path $OpenPathRoot 'data\stale-failsafe-state.json') }
            function global:Read-OpenPathStaleFailsafeState { param([string]$Path) [pscustomobject]@{ Active = (Test-Path $Path); Readable = $true; EnteredAt = $null; WhitelistAgeHours = $null; ControlDomains = @() } }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot) return $null }
            function global:Get-Service { param($DisplayName) [pscustomobject]@{ Status = 'Running' } }
            function global:Get-OpenPathDnsEngineState { param([string]$OpenPathRoot) [pscustomobject]@{ ActiveEngine = 'acrylic'; Phase = 'stable'; LastFailure = $null } }
            function global:Get-OpenPathDnsEngineService { Get-Service -DisplayName '*Acrylic*' }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { param($Domain) return $true }
            function global:Test-FirewallActive { return $true }
            function global:Get-OpenPathTaskStatus { return @() }
            function global:Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot) $global:opCliVerdictHealthCalls++; [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Config, $OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathWhitelistSectionsFromFile {
                param($Path)
                [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() }
            }
            function global:ConvertTo-OpenPathRedactedValue { param([string]$Value) return '<redacted>' }
            function global:Write-OpenPathLog {}

            try {
                $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                $output | Should -Match 'Overall: HEALTHY'
                foreach ($state in @($null, '', 'pending', 'failed')) {
                    $global:opCliHealthConfig.appControlCommitState = $state
                    $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                    $output | Should -Match 'Overall: DEGRADED'
                    $output | Should -Match 'appcontrol_uncommitted'
                }
                $global:opCliHealthConfig = [pscustomobject]@{ enableNonAdminAppControl = $true }
                $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                $output | Should -Match 'Overall: DEGRADED'
                foreach ($state in @('installing', 'failed')) {
                    $global:opCliHealthConfig = [pscustomobject]@{ enableNonAdminAppControl = $true; appControlCommitState = 'committed'; installState = $state }
                    $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                    $output | Should -Match 'Overall: DEGRADED'
                }
                $global:opCliHealthConfig = $null
                $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                $output | Should -Match 'Overall: DEGRADED'
                $output | Should -Match 'configuration_unavailable'
                $global:opCliHealthConfig = [pscustomobject]@{ enableNonAdminAppControl = $false }
                $output = (& { Show-OpenPathStatus -OpenPathRoot $testRoot } 6>&1 | Out-String)
                $output | Should -Match 'Overall: HEALTHY'
            }
            finally {
                Remove-Item Function:\Get-OpenPathConfig, Function:\Get-OpenPathStaleFailsafeStatePath, Function:\Read-OpenPathStaleFailsafeState, Function:\Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-Service, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-FirewallActive -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathDnsEngineState, Function:\Get-OpenPathDnsEngineService -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathTaskStatus, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
                Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\ConvertTo-OpenPathRedactedValue, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
                Remove-Variable -Name opCliHealthConfig -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Status verdict parity" {
        BeforeAll {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$tokens, [ref]$parseErrors)
            $functionAst = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Show-OpenPathStatus'
                }, $true)
            . ([scriptblock]::Create($functionAst.Extent.Text))
            $internalPath = Join-Path (Join-Path $PSScriptRoot '..') 'lib\internal'
            . (Join-Path $internalPath 'EndpointPolicyState.ps1')
            . (Join-Path $internalPath 'EndpointHealth.ps1')
            . (Join-Path $internalPath 'EndpointStateReconciler.ps1')
            . (Join-Path $internalPath 'AppControl.Posture.ps1')
        }

        BeforeEach {
            $script:cliVerdictRoot = Join-Path $TestDrive ('cli-verdict-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $script:cliVerdictRoot 'data') -Force | Out-Null
            '{}' | Set-Content -LiteralPath (Join-Path $script:cliVerdictRoot 'data\config.json')
            $global:opCliVerdictConfig = [pscustomobject]@{ enableNonAdminAppControl = $true; appControlCommitState = 'committed'; installState = 'complete' }
            $global:opCliVerdictWhitelist = [pscustomobject]@{ IsDisabled = $false; Whitelist = @(); BlockedSubdomains = @() }
            $global:opCliVerdictAcrylic = 'Running'
            $global:opCliVerdictDns = $true
            $global:opCliVerdictSinkhole = $true
            $global:opCliVerdictFirewall = $true
            $global:opCliVerdictHealthCalls = 0

            function global:Get-OpenPathConfig { $global:opCliVerdictConfig }
            function global:Get-OpenPathStaleFailsafeStatePath { param([string]$OpenPathRoot) return (Join-Path $OpenPathRoot 'data\stale-failsafe-state.json') }
            function global:Read-OpenPathStaleFailsafeState { param([string]$Path) [pscustomobject]@{ Active = $false; Readable = $true; EnteredAt = $null; WhitelistAgeHours = $null; ControlDomains = @() } }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot) return $null }
            function global:Get-Service { param($DisplayName) [pscustomobject]@{ Status = $global:opCliVerdictAcrylic } }
            function global:Get-OpenPathDnsEngineState { param([string]$OpenPathRoot) [pscustomobject]@{ ActiveEngine = 'acrylic'; Phase = 'stable'; LastFailure = $null } }
            function global:Get-OpenPathDnsEngineService { Get-Service -DisplayName '*Acrylic*' }
            function global:Test-DNSResolution { return [bool]$global:opCliVerdictDns }
            function global:Test-DNSSinkhole { param($Domain) return [bool]$global:opCliVerdictSinkhole }
            function global:Test-FirewallActive { return [bool]$global:opCliVerdictFirewall }
            function global:Get-OpenPathTaskStatus { return @() }
            function global:Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Config, $OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathWhitelistSectionsFromFile { param($Path) $global:opCliVerdictWhitelist }
            $global:opCliPortalActive = $false
            $global:opCliPortalExpired = $false
            $global:opCliPortalSkipExpired = $false
            $global:opCliPortalDisableCalls = 0
            $global:opCliPortalSetLocalDnsCalls = 0
            function global:Test-OpenPathCaptivePortalModeActive {
                param([switch]$SkipExpiredRestore)
                $global:opCliPortalSkipExpired = [bool]$SkipExpiredRestore
                if (-not $global:opCliPortalActive) { return $false }
                if ($global:opCliPortalExpired -and -not $SkipExpiredRestore) {
                    # Emulate the production restore path. A status observer must
                    # never reach this branch.
                    $global:opCliPortalDisableCalls++
                    $global:opCliPortalSetLocalDnsCalls++
                    return $false
                }
                return $true
            }
            function global:ConvertTo-OpenPathRedactedValue { param([string]$Value) return '<redacted>' }
            function global:Write-OpenPathLog { param($Message, $Level) }
        }

        It "reports DEGRADED when firewall rules are inactive" {
            $global:opCliVerdictFirewall = $false

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $output | Should -Match 'Overall: DEGRADED'
        }

        It "reports DEGRADED for a stopped Acrylic service before the critical threshold" {
            $global:opCliVerdictAcrylic = 'Stopped'
            Set-Content -LiteralPath (Join-Path $script:cliVerdictRoot 'data\watchdog-fails.txt') -Value '0'

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $output | Should -Match 'Overall: DEGRADED'
        }

        It "reports CRITICAL for a stopped Acrylic service at the stored threshold" {
            $global:opCliVerdictAcrylic = 'Stopped'
            Set-Content -LiteralPath (Join-Path $script:cliVerdictRoot 'data\watchdog-fails.txt') -Value '3'

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $output | Should -Match 'Overall: CRITICAL'
        }

        It "reports FAIL_OPEN when the server disabled the policy" {
            $global:opCliVerdictWhitelist = [pscustomobject]@{ IsDisabled = $true; Whitelist = @(); BlockedSubdomains = @() }

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $output | Should -Match 'Overall: FAIL_OPEN'
        }

        It "does not close an expired portal marker while observing status" {
            $global:opCliPortalActive = $true
            $global:opCliPortalExpired = $true
            $global:opCliVerdictFirewall = $false

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            # The production probe restores and resets DNS only without the
            # switch. The stub emulates that branch; reaching it would be a
            # status side effect and would also hide the portal from the verdict.
            $global:opCliPortalSkipExpired | Should -BeTrue
            $global:opCliPortalDisableCalls | Should -Be 0
            $global:opCliPortalSetLocalDnsCalls | Should -Be 0
            $output | Should -Match 'Overall: HEALTHY'
        }

        It "prints the commit findings among the AppControl reason codes" {
            $global:opCliVerdictConfig = [pscustomobject]@{ enableNonAdminAppControl = $true; appControlCommitState = 'pending'; installState = 'complete' }

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $output | Should -Match 'AppControl reason codes:.*appcontrol_uncommitted'
            $output | Should -Not -Match 'Configuration reason codes:'
        }

        It "prints AppControl healthy False for an uncommitted boundary and True for a committed clean one" {
            $global:opCliVerdictConfig = [pscustomobject]@{ enableNonAdminAppControl = $true; appControlCommitState = 'pending'; installState = 'complete' }

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)
            $output | Should -Match 'AppControl healthy: False'

            $global:opCliVerdictConfig.appControlCommitState = 'committed'
            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)
            $output | Should -Match 'AppControl healthy: True'
        }

        It "does not observe AppControl with a null configuration" {
            $global:opCliVerdictConfig = $null
            $global:opCliVerdictHealthCalls = 0

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $global:opCliVerdictHealthCalls | Should -Be 0
            $output | Should -Match 'configuration_unavailable'
        }

        It "reports HEALTHY and shows the informative running-apps code on a healthy Home MDM PC" {
            $global:opCliVerdictConfig = [pscustomobject]@{
                enableNonAdminAppControl = $true
                appControlCommitState    = 'committed'
                appControlProfile        = 'ManagedBrowserCompatibility'
                activeAppControlProfile  = 'ManagedBrowserCompatibility'
                installState             = 'complete'
            }
            function global:Get-OpenPathNonAdminAppControlHealth {
                param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications, $OpenPathRoot)
                [pscustomobject]@{
                    Healthy     = $true
                    ReasonCodes = @('appcontrol_running_apps_not_closed')
                }
            }

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            $output | Should -Match 'Overall: HEALTHY'
            $output | Should -Match 'AppControl reason codes:.*appcontrol_running_apps_not_closed'
        }

        It "matches the watchdog verdict while portal mode is active" {
            $global:opCliPortalActive = $true
            $global:opCliPortalExpired = $false
            $global:opCliVerdictFirewall = $false
            $failCountPath = Join-Path $script:cliVerdictRoot 'data\watchdog-fails.txt'
            Set-Content -LiteralPath $failCountPath -Value '3'

            $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

            # The watchdog skips protected-mode checks in portal mode, so the
            # inactive firewall is not an issue and the stored count must not
            # promote the verdict to CRITICAL.
            $global:opCliPortalSkipExpired | Should -BeTrue
            $output | Should -Match 'Overall: HEALTHY'
            (Get-Content -LiteralPath $failCountPath -Raw).Trim() | Should -Be '3'
        }

        AfterAll {
            Remove-Item Function:\Get-OpenPathConfig, Function:\Get-OpenPathStaleFailsafeStatePath, Function:\Read-OpenPathStaleFailsafeState, Function:\Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-Service, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-FirewallActive -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathDnsEngineState, Function:\Get-OpenPathDnsEngineService -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathTaskStatus, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
            Remove-Item Function:\ConvertTo-OpenPathRedactedValue, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            Remove-Variable -Name opCliVerdictConfig, opCliVerdictWhitelist, opCliVerdictAcrylic, opCliVerdictDns, opCliVerdictSinkhole, opCliVerdictFirewall -Scope Global -ErrorAction SilentlyContinue
            Remove-Variable -Name opCliPortalActive, opCliPortalExpired, opCliPortalSkipExpired, opCliPortalDisableCalls, opCliPortalSetLocalDnsCalls -Scope Global -ErrorAction SilentlyContinue
        }
    }

    Context "Rotate token sync" {
        It "Syncs the Firefox native host state after saving a rotated whitelist URL" {
            $scriptPath = Join-Path $PSScriptRoot ".." "Rotate-Token.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force',
                'Initialize-OpenPathScriptSession `',
                "-Profile 'TokenRotation'",
                "'Sync-OpenPathFirefoxNativeHostState'",
                'Sync-OpenPathFirefoxNativeHostState -Config $config -ClearWhitelist | Out-Null',
                'Failed to sync Firefox native host state after token rotation'
            )
        }
    }

    Context "New verb: domains" {
        It "OpenPath.ps1 handles the 'domains' command using Get-OpenPathWhitelistSectionsFromFile" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "'domains'",
                'Get-OpenPathWhitelistSectionsFromFile',
                'whitelist.txt'
            )
        }
    }

    Context "New verb: check" {
        It "OpenPath.ps1 handles the 'check' command using Test-DNSSinkhole and Test-DNSResolution" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "'check'",
                'Test-DNSSinkhole',
                'Test-DNSResolution'
            )
        }
    }

    Context "New verb: enable" {
        It "OpenPath.ps1 handles 'enable' by re-enabling the firewall and Acrylic service" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "'enable'",
                'Enable-OpenPathFirewall',
                'Start-OpenPathDnsEngine'
            )
        }
    }

    Context "enable reconciles the egress floor" {
        It "OpenPath.ps1 enable reapplies the configured egress floor after the update" {
            # disable tears the floor down; the update apply path does not rebuild it, so
            # enable must reconcile it explicitly instead of waiting for the watchdog.
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $start = $content.IndexOf("'enable' {")
            $end = $content.IndexOf("'disable' {")
            $body = $content.Substring($start, $end - $start)
            $body | Should -Match '(?s)Update-OpenPath\.ps1.*Invoke-OpenPathWatchdogEgressFloorCheck -Config \(Get-OpenPathConfig\)'
        }

        It "OpenPath.ps1 enable and update clear the egress floor invariant latch" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw
            $enableStart = $content.IndexOf("'enable' {")
            $enableEnd = $content.IndexOf("'disable' {")
            $updateStart = $content.IndexOf("'update' {")
            $updateEnd = $content.IndexOf("'health' {")
            $enableBody = $content.Substring($enableStart, $enableEnd - $enableStart)
            $updateBody = $content.Substring($updateStart, $updateEnd - $updateStart)

            $enableBody | Should -Match 'Clear-OpenPathEgressFloorInvariantLatch'
            $updateBody | Should -Match 'Clear-OpenPathEgressFloorInvariantLatch'
        }
    }

    Context "New verb: disable" {
        It "OpenPath.ps1 handles 'disable' by suspending the firewall and stopping Acrylic" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "'disable'",
                'Disable-OpenPathFirewall',
                'Stop-OpenPathDnsEngine',
                'Restore-OriginalDNS'
            )
        }

        It "keeps the suspend path on the restore that sweeps loopback resolvers" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $servicePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Service.ps1"
            $content = Get-Content $scriptPath -Raw
            $serviceContent = Get-Content $servicePath -Raw
            $disableStart = $content.IndexOf("'disable' {")
            $disableEnd = $content.IndexOf("'help' {")
            $disableBody = $content.Substring($disableStart, $disableEnd - $disableStart)
            $restoreStart = $serviceContent.IndexOf('function Restore-OriginalDNS')
            $restoreEnd = $serviceContent.IndexOf('function Restore-OpenPathCaptivePortalDNS')
            $restoreBody = $serviceContent.Substring($restoreStart, $restoreEnd - $restoreStart)

            $disableBody | Should -Match 'Restore-OriginalDNS'
            # Restore-OriginalDNS wraps the DNS.AdapterSnapshot.ps1 leaf, whose restore ends with the sweep.
            $leafContent = Get-Content (Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.AdapterSnapshot.ps1") -Raw
            $leafRestoreStart = $leafContent.IndexOf('function Invoke-OpenPathOriginalDnsRestore')
            $leafRestoreBody = $leafContent.Substring($leafRestoreStart)
            $restoreBody | Should -Match 'Invoke-OpenPathOriginalDnsRestore'
            $leafRestoreBody | Should -Match 'Reset-OpenPathDnsLoopbackResolverAddresses'
        }
    }

    Context "Help text completeness" {
        It "Show-OpenPathHelp documents all canonical verbs including the new parity additions" {
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $content = Get-Content $scriptPath -Raw

            foreach ($verb in @('domains', 'check', 'enable', 'disable')) {
                $content.Contains("'  $verb") | Should -BeTrue -Because "Show-OpenPathHelp must document '$verb'"
            }
        }
    }

    Context "Verbs act on the active DNS engine" {
        BeforeAll {
            $script:cliPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $script:cliAst = [System.Management.Automation.Language.Parser]::ParseFile($script:cliPath, [ref]$null, [ref]$null)
            . (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal' 'AppControl.Posture.ps1')

            # The body of one verb of the dispatcher, without the script around it.
            function script:Get-OpenPathCliVerb {
                param([Parameter(Mandatory = $true)][string]$Verb)
                $switches = $script:cliAst.FindAll({ param($n) $n -is [System.Management.Automation.Language.SwitchStatementAst] }, $true)
                foreach ($switch in $switches) {
                    foreach ($clause in $switch.Clauses) {
                        if ($clause.Item1.Extent.Text -eq "'$Verb'") {
                            $body = $clause.Item2.Extent.Text
                            return [scriptblock]::Create($body.Substring(1, $body.Length - 2))
                        }
                    }
                }
                throw "OpenPath.ps1 has no verb $Verb"
            }
        }

        BeforeEach {
            $script:events = [System.Collections.Generic.List[string]]::new()
            $script:adaptersLocal = $true
            $script:restoreClears = $true
            function Write-Host { param($Object, $ForegroundColor) $script:events.Add("say:$Object") }
            function Disable-OpenPathFirewall { $true }
            function Enable-OpenPathFirewall { $true }
            function Restore-OriginalDNS { $script:events.Add('restore'); if ($script:restoreClears) { $script:adaptersLocal = $false } }
            function Test-OpenPathDnsLoopbackResolverPresent { $script:adaptersLocal }
            function Stop-OpenPathDnsEngine { $script:events.Add('stop-engine'); $true }
            function Start-OpenPathDnsEngine { $script:events.Add('start-engine'); $true }
            function Restart-OpenPathDnsEngine { $script:events.Add('restart-engine'); $true }
            function Start-OpenPathTask { param($TaskType) $true }
            function Invoke-OpenPathScript { param($ScriptPath, $ScriptArguments) }
            function Get-OpenPathConfig { }
        }

        It "disable gives the adapters back before it stops the engine" {
            & (Get-OpenPathCliVerb -Verb 'disable')

            @($script:events | Where-Object { $_ -notlike 'say:*' }) | Should -Be @('restore', 'stop-engine')
        }

        It "disable leaves the engine running when an adapter still points at 127.0.0.1" {
            $script:restoreClears = $false

            & (Get-OpenPathCliVerb -Verb 'disable')

            $script:events | Should -Not -Contain 'stop-engine'
            @($script:events | Where-Object { $_ -like 'say:*127.0.0.1*' }).Count | Should -Be 1
        }

        It "disable leaves the engine running when the adapters cannot be read" {
            function Test-OpenPathDnsLoopbackResolverPresent { throw 'provider failed' }

            & (Get-OpenPathCliVerb -Verb 'disable')

            $script:events | Should -Contain 'restore'
            $script:events | Should -Not -Contain 'stop-engine'
            @($script:events | Where-Object { $_ -like 'say:*provider failed*' }).Count | Should -Be 1
        }

        It "<Verb> acts on the active engine" -ForEach @(
            @{ Verb = 'enable'; Expected = 'start-engine' },
            @{ Verb = 'restart'; Expected = 'restart-engine' }
        ) {
            $scriptsPath = 'scripts'

            & (Get-OpenPathCliVerb -Verb $Verb)

            $script:events | Should -Contain $Expected
        }

        It "status reports the <Engine> engine, its service and the last failed switch" -ForEach @(
            @{ Engine = 'openpathd'; Label = 'openpathd'; ServiceState = 'Running' },
            @{ Engine = 'acrylic'; Label = 'Acrylic'; ServiceState = 'Stopped' }
        ) {
            $function = $script:cliAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Show-OpenPathStatus' }, $true)
            . ([scriptblock]::Create($function.Extent.Text))

            $script:statusEngine = $Engine
            $script:statusService = $ServiceState
            function Get-OpenPathDnsEngineState {
                [pscustomobject]@{ ActiveEngine = $script:statusEngine; Phase = 'stable'; LastFailure = [pscustomobject]@{ reason = 'dns-engine-port53'; at = '2026-01-02T03:04:05Z' } }
            }
            function Get-OpenPathDnsEngineService { [pscustomobject]@{ Status = $script:statusService } }
            function Get-OpenPathStaleFailsafeStatePath { param($OpenPathRoot) 'stale.json' }
            function Read-OpenPathStaleFailsafeState { param($Path) [pscustomobject]@{ Active = $false } }
            function Read-OpenPathDnsFailureModeState { param($OpenPathRoot) }
            function Test-DNSResolution { $true }
            function Test-DNSSinkhole { param($Domain) $true }
            function Test-FirewallActive { $true }
            function Get-OpenPathTaskStatus { }
            function Get-OpenPathWatchdogTaskHealth { param($OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function Get-OpenPathAppControlPosture {
                param($Config, $OpenPathRoot)
                [pscustomobject]@{ Required = $false; Healthy = $true; ReasonCodes = @(); Observation = $null; Intent = [pscustomobject]@{ Profile = 'none'; ActiveProfileRecorded = $false } }
            }
            function Get-OpenPathEndpointModeState { param($OpenPathRoot, $WhitelistSections, [switch]$PortalModeActive, $StaleFailsafeStatePath) [pscustomobject]@{ ReportedStatus = 'HEALTHY' } }
            function Get-OpenPathEndpointHealthFindings {
                param($PolicyState, [switch]$AcrylicServiceRunning, [switch]$DnsResolutionHealthy, [switch]$DnsSinkholeHealthy, [switch]$FirewallActive, $WatchdogTaskReasonCodes, $AppControlHealth, $ConfigurationReasonCodes)
                $script:events.Add("engine-running:$([bool]$AcrylicServiceRunning)")
                [pscustomobject]@{ Issues = @(); ReasonCodes = @(); RecoveryEligibleIssues = @() }
            }
            function Resolve-OpenPathEndpointHealthStatus { param($Issues, $ReasonCodes, $RecoveryEligibleIssues, $ModeReportedStatus, $IntegrityTampered, [switch]$PortalModeActive, $CurrentFailCount, $FailCountMode, $InformationalReasonCodes) [pscustomobject]@{ Status = 'HEALTHY' } }

            Show-OpenPathStatus -OpenPathRoot $TestDrive

            $script:events | Should -Contain "say:DNS engine: $Label"
            $script:events | Should -Contain "say:DNS engine service: $ServiceState"
            $script:events | Should -Contain 'say:Last failed engine switch: dns-engine-port53 at 2026-01-02T03:04:05Z'
            $script:events | Should -Contain "engine-running:$($ServiceState -eq 'Running')"
        }
    }
}
