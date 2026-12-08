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
        It "Keeps Firewall, AppControl and CaptivePortal commands after every module import" {
            # Browser's enforcement-status module force-imports Firewall into its
            # own scope, unloading an earlier session import; status then always
            # reported "Firewall active: False". Replay the CLI's real import
            # sequence in a child session so this module state cannot leak.
            $scriptPath = Join-Path $PSScriptRoot ".." "OpenPath.ps1"
            $openPathRoot = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
            $importLines = @(Select-String -Path $scriptPath -Pattern '^\s*Import-Module "\$openPathRoot\\lib\\' | ForEach-Object { $_.Line.Trim() })
            $importLines.Count | Should -BeGreaterThan 0
            $importText = $importLines -join "`n"
            $importText | Should -Match 'Firewall\.psm1'
            $importText | Should -Match 'CaptivePortal\.psm1'
            $importText.IndexOf('CaptivePortal.psm1') | Should -BeLessThan $importText.IndexOf('Firewall.psm1')

            $replay = @(
                "`$openPathRoot = '$($openPathRoot.Replace("'", "''"))'"
                foreach ($line in $importLines) { "$line 3>`$null 2>`$null" }
                "([bool](Get-Command -Name Test-FirewallActive -ErrorAction SilentlyContinue)) -and ([bool](Get-Command -Name Get-OpenPathAppControlHealthFromConfig -ErrorAction SilentlyContinue)) -and ([bool](Get-Command -Name Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue))"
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
                'Get-OpenPathAppControlHealthFromConfig',
                'requiredBoundaryHealthy',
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

            $testRoot = Join-Path $TestDrive 'cli-health'
            New-Item -ItemType Directory -Path (Join-Path $testRoot 'data') -Force | Out-Null
            '{}' | Set-Content -LiteralPath (Join-Path $testRoot 'data\config.json')
            function global:Get-OpenPathConfig { [pscustomobject]@{ enableNonAdminAppControl = $true } }
            function global:Get-OpenPathStaleFailsafeStatePath { param([string]$OpenPathRoot) return (Join-Path $OpenPathRoot 'data\stale-failsafe-state.json') }
            function global:Read-OpenPathStaleFailsafeState { param([string]$Path) [pscustomobject]@{ Active = (Test-Path $Path); Readable = $true; EnteredAt = $null; WhitelistAgeHours = $null; ControlDomains = @() } }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot) return $null }
            function global:Get-Service { param($DisplayName) [pscustomobject]@{ Status = 'Running' } }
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
                Remove-Item Function:\Get-OpenPathTaskStatus, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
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

            $testRoot = Join-Path $TestDrive 'cli-health-healthy'
            New-Item -ItemType Directory -Path (Join-Path $testRoot 'data') -Force | Out-Null
            '{}' | Set-Content -LiteralPath (Join-Path $testRoot 'data\config.json')
            $global:opCliHealthConfig = [pscustomobject]@{ enableNonAdminAppControl = $true; appControlCommitState = 'committed'; installState = 'complete' }
            function global:Get-OpenPathConfig { $global:opCliHealthConfig }
            function global:Get-OpenPathStaleFailsafeStatePath { param([string]$OpenPathRoot) return (Join-Path $OpenPathRoot 'data\stale-failsafe-state.json') }
            function global:Read-OpenPathStaleFailsafeState { param([string]$Path) [pscustomobject]@{ Active = (Test-Path $Path); Readable = $true; EnteredAt = $null; WhitelistAgeHours = $null; ControlDomains = @() } }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot) return $null }
            function global:Get-Service { param($DisplayName) [pscustomobject]@{ Status = 'Running' } }
            function global:Test-DNSResolution { return $true }
            function global:Test-DNSSinkhole { param($Domain) return $true }
            function global:Test-FirewallActive { return $true }
            function global:Get-OpenPathTaskStatus { return @() }
            function global:Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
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
                Remove-Item Function:\Get-OpenPathTaskStatus, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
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

            function global:Get-OpenPathConfig { $global:opCliVerdictConfig }
            function global:Get-OpenPathStaleFailsafeStatePath { param([string]$OpenPathRoot) return (Join-Path $OpenPathRoot 'data\stale-failsafe-state.json') }
            function global:Read-OpenPathStaleFailsafeState { param([string]$Path) [pscustomobject]@{ Active = $false; Readable = $true; EnteredAt = $null; WhitelistAgeHours = $null; ControlDomains = @() } }
            function global:Read-OpenPathDnsFailureModeState { param([string]$OpenPathRoot) return $null }
            function global:Get-Service { param($DisplayName) [pscustomobject]@{ Status = $global:opCliVerdictAcrylic } }
            function global:Test-DNSResolution { return [bool]$global:opCliVerdictDns }
            function global:Test-DNSSinkhole { param($Domain) return [bool]$global:opCliVerdictSinkhole }
            function global:Test-FirewallActive { return [bool]$global:opCliVerdictFirewall }
            function global:Get-OpenPathTaskStatus { return @() }
            function global:Get-OpenPathWatchdogTaskHealth { [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathNonAdminAppControlHealth { param($Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $OpenPathRoot) [pscustomobject]@{ Healthy = $true; ReasonCodes = @() } }
            function global:Get-OpenPathWhitelistSectionsFromFile { param($Path) $global:opCliVerdictWhitelist }
            function global:Test-OpenPathCaptivePortalModeActive { return $false }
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
            Remove-Item Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
            Import-Module (Join-Path (Join-Path $PSScriptRoot '..') 'lib\CaptivePortal.psm1') -Force -Global -ErrorAction Stop
            (Get-Command -Name Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue) | Should -Not -BeNullOrEmpty

            $markerPath = Join-Path $script:cliVerdictRoot 'data\captive-portal-active.json'
            @{
                active = $true
                mode = 'passthrough'
                state = 'Portal'
                expiresAt = ([DateTime]::UtcNow.AddMinutes(-5)).ToString('o')
            } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $markerPath -Encoding UTF8
            InModuleScope CaptivePortal -Parameters @{ Marker = $markerPath } {
                param($Marker)
                $script:savedCliMarker = $script:CaptivePortalStatePath
                $script:CaptivePortalStatePath = $Marker
            }

            $global:portalDisableCalls = 0
            $global:setLocalDnsCalls = 0
            Mock Disable-OpenPathCaptivePortalMode -ModuleName CaptivePortal { $global:portalDisableCalls++ }
            function global:Set-LocalDNS { $global:setLocalDnsCalls++ }
            $global:opCliVerdictFirewall = $false

            try {
                $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

                # If the expired marker were closed, or treated as inactive, the
                # inactive firewall would make this DEGRADED.
                $output | Should -Match 'Overall: HEALTHY'
                $global:portalDisableCalls | Should -Be 0
                $global:setLocalDnsCalls | Should -Be 0
            }
            finally {
                InModuleScope CaptivePortal { $script:CaptivePortalStatePath = $script:savedCliMarker }
                Remove-Item Function:\Set-LocalDNS -ErrorAction SilentlyContinue
                Remove-Module CaptivePortal -Force -ErrorAction SilentlyContinue
                Remove-Variable -Name portalDisableCalls, setLocalDnsCalls -Scope Global -ErrorAction SilentlyContinue
            }
        }

        It "matches the watchdog verdict while portal mode is active" {
            Remove-Item Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
            Import-Module (Join-Path (Join-Path $PSScriptRoot '..') 'lib\CaptivePortal.psm1') -Force -Global -ErrorAction Stop

            $markerPath = Join-Path $script:cliVerdictRoot 'data\captive-portal-active.json'
            @{
                active = $true
                mode = 'limited'
                state = 'Portal'
                expiresAt = ([DateTime]::UtcNow.AddMinutes(5)).ToString('o')
            } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $markerPath -Encoding UTF8
            InModuleScope CaptivePortal -Parameters @{ Marker = $markerPath } {
                param($Marker)
                $script:savedCliMarker = $script:CaptivePortalStatePath
                $script:CaptivePortalStatePath = $Marker
            }

            $failCountPath = Join-Path $script:cliVerdictRoot 'data\watchdog-fails.txt'
            Set-Content -LiteralPath $failCountPath -Value '3'
            $global:opCliVerdictFirewall = $false

            try {
                $output = (& { Show-OpenPathStatus -OpenPathRoot $script:cliVerdictRoot } 6>&1 | Out-String)

                # The watchdog skips protected-mode checks in portal mode, so the
                # inactive firewall is not an issue and the stored count must not
                # promote the verdict to CRITICAL.
                $output | Should -Match 'Overall: HEALTHY'
                (Get-Content -LiteralPath $failCountPath -Raw).Trim() | Should -Be '3'
            }
            finally {
                InModuleScope CaptivePortal { $script:CaptivePortalStatePath = $script:savedCliMarker }
                Remove-Module CaptivePortal -Force -ErrorAction SilentlyContinue
            }
        }

        AfterAll {
            Remove-Item Function:\Get-OpenPathConfig, Function:\Get-OpenPathStaleFailsafeStatePath, Function:\Read-OpenPathStaleFailsafeState, Function:\Read-OpenPathDnsFailureModeState -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-Service, Function:\Test-DNSResolution, Function:\Test-DNSSinkhole, Function:\Test-FirewallActive -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathTaskStatus, Function:\Get-OpenPathWatchdogTaskHealth, Function:\Get-OpenPathNonAdminAppControlHealth -ErrorAction SilentlyContinue
            Remove-Item Function:\Get-OpenPathWhitelistSectionsFromFile, Function:\Test-OpenPathCaptivePortalModeActive -ErrorAction SilentlyContinue
            Remove-Item Function:\ConvertTo-OpenPathRedactedValue, Function:\Write-OpenPathLog -ErrorAction SilentlyContinue
            Remove-Variable -Name opCliVerdictConfig, opCliVerdictWhitelist, opCliVerdictAcrylic, opCliVerdictDns, opCliVerdictSinkhole, opCliVerdictFirewall -Scope Global -ErrorAction SilentlyContinue
        }
    }

    Context "Rotate token sync" {
        It "Syncs the Firefox native host state after saving a rotated whitelist URL" {
            $scriptPath = Join-Path $PSScriptRoot ".." "Rotate-Token.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$BrowserModulePath = "$OpenPathRoot\lib\Browser.psm1"',
                'Import-Module $BrowserModulePath -Force',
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
                'Start-AcrylicService'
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
                'Stop-AcrylicService',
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
}
