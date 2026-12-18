#Requires -Modules Pester

# Real-process module contracts for the Windows OpenPath agent.
# Every verification runs in a clean child PowerShell process with no
# global stubs or mocks, so missing exports, partial helper promotion and
# nested -Force module reloads fail immediately.

BeforeAll {
    $script:WindowsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:LibRoot = Join-Path $script:WindowsRoot 'lib'
    $script:InternalRoot = Join-Path $script:LibRoot 'internal'
    $script:ScriptsRoot = Join-Path $script:WindowsRoot 'scripts'
    $script:PowerShellPath = (Get-Process -Id $PID).Path
    $script:ResultPrefix = 'OPENPATH_CONTRACT_RESULT:'
    $script:ParsedFileCache = @{}

    $script:OptionalHookAllowlist = @{
        # Cli intentionally omits the Network module and Watchdog.FailCount.ps1.
        # OpenPath.ps1 dot-sources Watchdog.Runtime.ps1 for shared status helpers,
        # not for the watchdog-only bridge-filter repair or fail-count outcome flow.
        'Cli|Get-OpenPathAdaptersWithBridgeFilters' = 'Network module is not part of the Cli profile; bridge filter checks are watchdog-only.'
        'Cli|Disable-OpenPathBridgeFilters' = 'Network module is not part of the Cli profile; bridge filter repair is watchdog-only.'
        'Cli|Get-WatchdogFailCount' = 'Watchdog.FailCount.ps1 is dot-sourced only by Test-DNSHealth.ps1; Cli status reads the file directly.'
        'Cli|Increment-WatchdogFailCount' = 'Watchdog.FailCount.ps1 is dot-sourced only by Test-DNSHealth.ps1.'
        'Cli|Reset-WatchdogFailCount' = 'Watchdog.FailCount.ps1 is dot-sourced only by Test-DNSHealth.ps1.'

        # HealthGate imports Watchdog.Runtime.ps1 for posture commands but never
        # dot-sources Watchdog.FailCount.ps1 or evaluates the fail-count outcome flow.
        'HealthGate|Get-WatchdogFailCount' = 'Watchdog.FailCount.ps1 is not loaded by the post-update health gate.'
        'HealthGate|Increment-WatchdogFailCount' = 'Watchdog.FailCount.ps1 is not loaded by the post-update health gate.'
        'HealthGate|Reset-WatchdogFailCount' = 'Watchdog.FailCount.ps1 is not loaded by the post-update health gate.'

        # Update.Runtime's resident worker prewarm calls this only as a fallback
        # when the exported Get-OpenPathWhitelistSectionsFromFile parser is missing.
        'Update|Get-OpenPathWhitelistSectionsFromLines' = 'Optional fallback parser used only when Get-OpenPathWhitelistSectionsFromFile is unavailable.'

        # Installer.Offline.ps1 is dot-sourced by Invoke-OpenPathUpdateCycle only
        # when the offline helper exists; the runtime session bootstrap does not run a cycle.
        'Update|Invoke-OpenPathPendingEnrollmentRetry' = 'Installer.Offline.ps1 is loaded by the update cycle only when the offline helper is present.'

        # The native host deliberately stages a minimal artifact set without
        # Common.System.ps1 or Common.Domains.ps1. Shared runtime-dependency
        # support files keep these agent-context hooks optional there.
        'OpenPath-NativeHost|Write-OpenPathLog' = 'Native host uses Write-NativeHostLog and stages no Common.System.ps1.'
        'OpenPath-NativeHost|Get-OpenPathProtectedDomains' = 'Optional Get-Command hook; native host stages no Common.Domains.ps1.'
        'OpenPath-NativeHost|Get-OpenPathAlwaysAllowedDomains' = 'Optional Get-Command hook; native host stages no Common.Domains.ps1.'
        'OpenPath-NativeHost|Test-OpenPathDomainFormat' = 'Shared RuntimeDependency.Overlay.ps1 validation helper; native host stages only Common.Domains.Catalog.ps1.'
    }

    $script:RegressionSymbols = @(
        'Complete-OpenPathAgentUpdateFinalization',
        'Get-OpenPathAppControlPendingRecovery',
        'Resolve-OpenPathEgressFloorRestrictedSid',
        'Get-AcrylicService',
        'Read-OpenPathRuntimeDependencyOverlay',
        'Get-OpenPathAgentReleaseCanonicalText',
        'Get-OpenPathAgentReleaseBundleCanonicalText'
    )

    $script:CanonicalOrder = @(
        'PolicyStore',
        'RequestSetup.State',
        'DNS',
        'Network',
        'Services',
        'Browser',
        'CaptivePortal',
        'AppControl',
        'Firewall',
        'Update.Runtime'
    )

    $script:ExpectedProfiles = [ordered]@{
        'Cli' = @('DNS', 'Services', 'Browser', 'CaptivePortal', 'AppControl', 'Firewall')
        'Watchdog' = @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal', 'AppControl')
        'Update' = @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal')
        'CaptivePortalRecovery' = @('DNS', 'Firewall', 'CaptivePortal')
        'Enrollment' = @('Browser')
        'TokenRotation' = @('Browser')
        'SseListener' = @()
        'HealthGate' = @('DNS', 'Network', 'Services', 'Browser', 'CaptivePortal', 'AppControl', 'Firewall', 'Update.Runtime')
    }

    function Get-OpenPathContractRelativePath {
        param([Parameter(Mandatory = $true)][string]$Path)

        $rootWithSeparator = $script:WindowsRoot + [System.IO.Path]::DirectorySeparatorChar
        if ($Path.StartsWith($rootWithSeparator, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $Path.Substring($rootWithSeparator.Length).Replace('\', '/')
        }
        return $Path.Replace('\', '/')
    }

    function Invoke-OpenPathContractChild {
        param(
            [Parameter(Mandatory = $true)][string]$ScriptText,
            [string[]]$Arguments = @()
        )

        $tempScript = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-contract-' + [guid]::NewGuid().ToString('N') + '.ps1')
        try {
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($tempScript, $ScriptText, $utf8)

            $previousErrorActionPreference = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $rawOutput = @(& $script:PowerShellPath -NoProfile -NonInteractive -File $tempScript @Arguments 2>&1)
            }
            finally {
                $ErrorActionPreference = $previousErrorActionPreference
            }
            $exitCode = $LASTEXITCODE
            $lines = @($rawOutput | ForEach-Object { [string]$_ })
            $resultLines = @($lines | Where-Object { $_.StartsWith($script:ResultPrefix, [System.StringComparison]::Ordinal) })
            if ($resultLines.Count -eq 0) {
                throw "Isolated PowerShell child returned no contract result (exit=$exitCode): $($lines -join [Environment]::NewLine)"
            }
            $resultLine = $resultLines[$resultLines.Count - 1]
            $json = $resultLine.Substring($script:ResultPrefix.Length)
            return ($json | ConvertFrom-Json)
        }
        finally {
            if (Test-Path -LiteralPath $tempScript) {
                Remove-Item -LiteralPath $tempScript -Force -ErrorAction SilentlyContinue
            }
        }
    }

    function Write-OpenPathContractInputFile {
        param([Parameter(Mandatory = $true)][object]$InputObject)

        $path = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-contract-input-' + [guid]::NewGuid().ToString('N') + '.json')
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($path, ($InputObject | ConvertTo-Json -Depth 8 -Compress), $utf8)
        return $path
    }

    function Get-OpenPathContractParse {
        param([Parameter(Mandatory = $true)][string]$Path)

        $fullPath = [System.IO.Path]::GetFullPath($Path)
        if ($script:ParsedFileCache.ContainsKey($fullPath)) {
            return $script:ParsedFileCache[$fullPath]
        }
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($fullPath, [ref]$tokens, [ref]$parseErrors)
        $parsed = [pscustomobject]@{
            Path   = $fullPath
            Ast    = $ast
            Errors = @($parseErrors)
        }
        $script:ParsedFileCache[$fullPath] = $parsed
        return $parsed
    }

    function Get-OpenPathContractExportedNames {
        param([Parameter(Mandatory = $true)][string]$Path)

        $parsed = Get-OpenPathContractParse -Path $Path
        $names = @()
        $commands = @($parsed.Ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Export-ModuleMember'
                }, $true))
        foreach ($command in $commands) {
            $elements = @($command.CommandElements)
            $collect = $false
            for ($index = 1; $index -lt $elements.Count; $index++) {
                $element = $elements[$index]
                $text = $element.Extent.Text
                if ($text -ieq '-Function') {
                    $collect = $true
                    continue
                }
                if ($collect -and $element -is [System.Management.Automation.Language.CommandParameterAst]) {
                    break
                }
                if ($collect) {
                    $strings = @($element.FindAll({
                                param($node)
                                $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
                            }, $true))
                    foreach ($stringNode in $strings) {
                        if ($stringNode.Value -and -not ([string]$stringNode.Value).StartsWith('-')) {
                            $names += [string]$stringNode.Value
                        }
                    }
                }
            }
        }
        return @($names | Select-Object -Unique)
    }

    function Get-OpenPathContractTopLevelFunctionNames {
        param([Parameter(Mandatory = $true)][string]$Path)

        $parsed = Get-OpenPathContractParse -Path $Path
        if ($parsed.Errors.Count -gt 0) {
            throw "Parse error in $Path"
        }
        $names = @()
        $definitions = @($parsed.Ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
                }, $true))
        foreach ($definition in $definitions) {
            $parent = $definition.Parent
            $nested = $false
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
                    $nested = $true
                    break
                }
                $parent = $parent.Parent
            }
            if (-not $nested) {
                $names += [string]$definition.Name
            }
        }
        return @($names | Select-Object -Unique)
    }

    function Get-OpenPathContractAllDefinedFunctions {
        $paths = @()
        $paths += @(Get-ChildItem -Path $script:LibRoot -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in @('.ps1', '.psm1') } | ForEach-Object { $_.FullName })
        $paths += @(Get-ChildItem -Path $script:ScriptsRoot -File -Filter '*.ps1' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
        $paths += @(Get-ChildItem -Path $script:WindowsRoot -File -Filter '*.ps1' -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })

        $defined = @{}
        foreach ($path in @($paths | Sort-Object -Unique)) {
            $parsed = Get-OpenPathContractParse -Path $path
            if ($parsed.Errors.Count -gt 0) {
                throw "Parse error in $path"
            }
            $definitions = @($parsed.Ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
                    }, $true))
            foreach ($definition in $definitions) {
                $defined[[string]$definition.Name] = $true
            }
        }
        return $defined
    }

    function Get-OpenPathContractLiteralCommandName {
        param([object]$Command)

        $elements = @($Command.CommandElements)
        for ($index = 1; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                $parameterName = [string]$element.ParameterName
                if ($parameterName -ieq 'Name' -or $parameterName -like 'Name:*') {
                    if ($null -ne $element.Argument) {
                        if ($element.Argument -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                            return [string]$element.Argument.Value
                        }
                        return ''
                    }
                    if ($index + 1 -lt $elements.Count) {
                        $next = $elements[$index + 1]
                        if ($next -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                            return [string]$next.Value
                        }
                    }
                    return ''
                }
            }
            if ($index -eq 1 -and $element -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
                return [string]$element.Value
            }
        }
        return ''
    }

    function Get-OpenPathContractReferences {
        param(
            [Parameter(Mandatory = $true)][string[]]$Paths,
            [Parameter(Mandatory = $true)][hashtable]$DefinedFunctions
        )

        $references = @()
        foreach ($path in $Paths) {
            $parsed = Get-OpenPathContractParse -Path $path
            if ($parsed.Errors.Count -gt 0) {
                throw "Parse error in $path"
            }
            $relativePath = Get-OpenPathContractRelativePath -Path $path
            $commands = @($parsed.Ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.CommandAst]
                    }, $true))
            foreach ($command in $commands) {
                $commandName = $command.GetCommandName()
                if (-not $commandName) {
                    continue
                }
                if ($DefinedFunctions.ContainsKey($commandName)) {
                    $references += [pscustomobject]@{
                        Kind = 'Direct'
                        Name = $commandName
                        File = $relativePath
                        Line = [int]$command.Extent.StartLineNumber
                    }
                }
                if ($commandName -ieq 'Get-Command') {
                    $literalName = Get-OpenPathContractLiteralCommandName -Command $command
                    if ($literalName -and $DefinedFunctions.ContainsKey($literalName)) {
                        $references += [pscustomobject]@{
                            Kind = 'GetCommand'
                            Name = $literalName
                            File = $relativePath
                            Line = [int]$command.Extent.StartLineNumber
                        }
                    }
                }
            }
        }
        return @($references | Sort-Object File, Line, Kind, Name -Unique)
    }

    function Test-OpenPathContractAllowlisted {
        param(
            [Parameter(Mandatory = $true)][string]$Scenario,
            [Parameter(Mandatory = $true)][string]$Name
        )

        return $script:OptionalHookAllowlist.ContainsKey(($Scenario + '|' + $Name))
    }

    function Get-OpenPathContractScenario {
        param([Parameter(Mandatory = $true)][string]$Name)

        $root = $script:WindowsRoot
        $lib = $script:LibRoot
        $internal = $script:InternalRoot
        $scripts = $script:ScriptsRoot
        $watchdogRuntimeLeaves = @(
            (Join-Path $internal 'EndpointLocks.ps1'),
            (Join-Path $internal 'AgentUpdate.Transaction.ps1'),
            (Join-Path $internal 'EndpointPolicyState.ps1'),
            (Join-Path $internal 'EndpointHealth.ps1'),
            (Join-Path $internal 'EndpointStateReconciler.ps1'),
            (Join-Path $internal 'EndpointPosture.ps1'),
            (Join-Path $internal 'AppControl.Posture.ps1'),
            (Join-Path $internal 'Watchdog.CaptivePortalPolicy.ps1')
        )

        $files = @()
        $extraChecks = @()
        switch ($Name) {
            'Cli' {
                $files = @(
                    (Join-Path $root 'OpenPath.ps1'),
                    (Join-Path $internal 'Common.Redaction.ps1'),
                    (Join-Path $internal 'Watchdog.Runtime.ps1'),
                    (Join-Path $internal 'ScheduledTaskCatalog.ps1'),
                    (Join-Path $internal 'Common.Whitelist.ps1')
                ) + $watchdogRuntimeLeaves
                $extraChecks = @(
                    'Complete-OpenPathAgentUpdateFinalization',
                    'Get-OpenPathAppControlPendingRecovery',
                    'Resolve-OpenPathEgressFloorRestrictedSid'
                )
            }
            'Watchdog' {
                $files = @(
                    (Join-Path $scripts 'Test-DNSHealth.ps1'),
                    (Join-Path $internal 'Watchdog.FailCount.ps1'),
                    (Join-Path $internal 'Watchdog.Runtime.ps1'),
                    (Join-Path $internal 'Common.Config.ps1'),
                    (Join-Path $internal 'ScheduledTaskCatalog.ps1')
                ) + $watchdogRuntimeLeaves
                $extraChecks = @(
                    'Complete-OpenPathAgentUpdateFinalization',
                    'Get-OpenPathAppControlPendingRecovery',
                    'Resolve-OpenPathEgressFloorRestrictedSid'
                )
            }
            'Update' {
                $files = @(
                    (Join-Path $lib 'Update.Runtime.psm1'),
                    (Join-Path $internal 'WindowsRoot.ps1'),
                    (Join-Path $internal 'EndpointLocks.ps1'),
                    (Join-Path $internal 'Common.MachineToken.ps1'),
                    (Join-Path $internal 'Decommission.ps1'),
                    (Join-Path $internal 'RuntimeDependency.Worker.ps1'),
                    (Join-Path $internal 'CapabilityStorage.ps1'),
                    (Join-Path $internal 'EndpointPolicyState.ps1'),
                    (Join-Path $internal 'EndpointPosture.ps1'),
                    (Join-Path $internal 'EndpointStateReconciler.ps1'),
                    (Join-Path $internal 'AgentReleaseSignature.ps1'),
                    (Join-Path $internal 'Update.Script.Config.ps1'),
                    (Join-Path $internal 'Update.Script.Apply.ps1'),
                    (Join-Path $internal 'Update.Script.Rollback.ps1')
                )
                $extraChecks = @(
                    'Get-AcrylicService',
                    'Read-OpenPathRuntimeDependencyOverlay',
                    'Get-OpenPathAgentReleaseCanonicalText',
                    'Get-OpenPathAgentReleaseBundleCanonicalText'
                )
            }
            'CaptivePortalRecovery' {
                $files = @(
                    (Join-Path $scripts 'Recover-CaptivePortal.ps1'),
                    (Join-Path $internal 'CaptivePortal.RecoveryTransition.ps1'),
                    (Join-Path $internal 'CaptivePortal.RecoveryRunner.ps1')
                )
            }
            'Enrollment' {
                $files = @(
                    (Join-Path $scripts 'Enroll-Machine.ps1')
                )
            }
            'TokenRotation' {
                $files = @(
                    (Join-Path $root 'Rotate-Token.ps1'),
                    (Join-Path $internal 'RotateToken.Compat.ps1')
                )
            }
            'HealthGate' {
                $files = @(
                    (Join-Path $scripts 'Test-OpenPathAgentUpdateHealth.ps1'),
                    (Join-Path $internal 'Watchdog.Runtime.ps1'),
                    (Join-Path $internal 'Common.Config.ps1'),
                    (Join-Path $internal 'ScheduledTaskCatalog.ps1')
                ) + $watchdogRuntimeLeaves
            }
            'OpenPath-NativeHost' {
                $files = @(
                    (Join-Path $scripts 'OpenPath-NativeHost.ps1'),
                    (Join-Path $internal 'NativeHost.State.ps1'),
                    (Join-Path $internal 'NativeHost.Protocol.ps1'),
                    (Join-Path $internal 'NativeHost.Actions.ps1'),
                    (Join-Path $internal 'NativeHost.Actions.Bootstrap.ps1'),
                    (Join-Path $internal 'NativeHost.Actions.Shared.ps1'),
                    (Join-Path $internal 'NativeHost.Actions.RuntimeDependency.ps1'),
                    (Join-Path $internal 'NativeHost.Actions.CaptivePortal.ps1'),
                    (Join-Path $internal 'NativeHost.Actions.MessageDispatch.ps1'),
                    (Join-Path $internal 'NativeHost.CaptivePortalRecoveryQueue.ps1'),
                    (Join-Path $internal 'Common.Redaction.ps1'),
                    (Join-Path $internal 'Common.Whitelist.Sections.ps1'),
                    (Join-Path $internal 'CapabilityStorage.ps1'),
                    (Join-Path $internal 'RuntimeDependency.Protocol.ps1'),
                    (Join-Path $internal 'RuntimeDependency.Policy.ps1'),
                    (Join-Path $internal 'RuntimeDependency.Queue.ps1'),
                    (Join-Path $internal 'RuntimeDependency.Overlay.ps1'),
                    (Join-Path $internal 'TaskRunner.ps1'),
                    (Join-Path $internal 'CaptivePortal.RecoveryTransition.ps1'),
                    (Join-Path $internal 'CaptivePortal.StateFiles.ps1')
                )
            }
            default {
                throw "Unknown module contract scenario: $Name"
            }
        }

        return [pscustomobject]@{
            Name        = $Name
            Files       = @($files | Select-Object -Unique)
            ExtraChecks = @($extraChecks | Select-Object -Unique)
        }
    }

    $script:ScenarioChildScript = @'
param(
    [Parameter(Mandatory = $true)][string]$Scenario,
    [Parameter(Mandatory = $true)][string]$WindowsRoot,
    [Parameter(Mandatory = $true)][string]$ChecksPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

$lib = Join-Path $WindowsRoot 'lib'
$internal = Join-Path $lib 'internal'
$scriptsRoot = Join-Path $WindowsRoot 'scripts'

function Import-OpenPathContractEntryPointFunctions {
    param([Parameter(Mandatory = $true)][string]$Path)

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
        throw "Parse error in $Path"
    }
    $definitions = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))
    foreach ($definition in $definitions) {
        $definitionName = [string]$definition.Name
        . ([scriptblock]::Create($definition.Extent.Text))
        $command = Get-Command -Name $definitionName -CommandType Function -ErrorAction SilentlyContinue
        if ($command) {
            Set-Item -Path "Function:script:$definitionName" -Value $command.ScriptBlock -Force
        }
    }
}

function Invoke-OpenPathContractBootstrapProfile {
    param(
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][string[]]$RequiredCommands,
        [Parameter(Mandatory = $true)][string]$ScriptName
    )

    Import-Module (Join-Path $lib 'ScriptBootstrap.psm1') -Force
    Initialize-OpenPathScriptSession `
        -OpenPathRoot $WindowsRoot `
        -Profile $Profile `
        -RequiredCommands $RequiredCommands `
        -ScriptName $ScriptName | Out-Null
}

$result = [ordered]@{
    Scenario = $Scenario
    Ok       = $false
    Error    = ''
    Missing  = @()
}

try {
    switch ($Scenario) {
        'Cli' {
            Import-OpenPathContractEntryPointFunctions -Path (Join-Path $WindowsRoot 'OpenPath.ps1')
            Invoke-OpenPathContractBootstrapProfile -Profile 'Cli' -RequiredCommands @(
                'Get-OpenPathConfig',
                'Get-OpenPathMachineTokenFromWhitelistUrl',
                'Invoke-OpenPathAgentSelfUpdate',
                'Test-FirewallActive',
                'Get-OpenPathNonAdminAppControlHealth',
                'Test-OpenPathCaptivePortalModeActive'
            ) -ScriptName 'OpenPath.ps1'
            . (Join-Path $internal 'Common.Redaction.ps1')
            . (Join-Path $internal 'Watchdog.Runtime.ps1')
            . (Join-Path $internal 'Common.Whitelist.ps1')
        }
        'Watchdog' {
            . (Join-Path $internal 'WindowsRoot.ps1')
            . (Join-Path $internal 'Watchdog.FailCount.ps1')
            . (Join-Path $internal 'Watchdog.Runtime.ps1')
            Import-Module (Join-Path $lib 'ScriptBootstrap.psm1') -Force
            Initialize-OpenPathScriptSession `
                -OpenPathRoot $WindowsRoot `
                -DependentModules @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal', 'AppControl') `
                -RequiredCommands @(
                'Write-OpenPathLog',
                'Get-OpenPathConfig',
                'Get-OpenPathRuntimeHealth',
                'Get-OpenPathWhitelistSectionsFromFile',
                'Restore-OpenPathProtectedMode',
                'Send-OpenPathHealthReport',
                'Test-OpenPathIntegrity',
                'Restore-OpenPathIntegrity',
                'Test-OpenPathCaptivePortalModeActive',
                'Test-OpenPathCaptivePortalClassroomDisabled',
                'Close-OpenPathCaptivePortalForDisabledClassroom',
                'Test-OpenPathCaptivePortalMarkerExpired',
                'Test-OpenPathCaptivePortalState',
                'Test-DNSResolution',
                'Test-DNSSinkhole',
                'Test-FirewallActive',
                'Get-AcrylicPath',
                'Set-OpenPathFirewall',
                'Test-OpenPathStudentEgressFloorDrift',
                'Set-OpenPathStudentEgressFloor',
                'Get-OpenPathEgressFloorStudentProgramsFromConfig',
                'Sync-OpenPathFirefoxManagedExtensionPolicy',
                'Set-LocalDNS',
                'Start-AcrylicService',
                'Restart-AcrylicService',
                'Set-AcrylicServiceAutoStart',
                'Restore-OpenPathCaptivePortalDNS',
                'Enable-OpenPathCaptivePortalMode',
                'Disable-OpenPathCaptivePortalMode',
                'Read-OpenPathDnsFailureModeState',
                'Enable-OpenPathControlPlaneValve',
                'Disable-OpenPathControlPlaneValve',
                'Enable-OpenPathDnsFailureOpenMode',
                'Close-OpenPathDnsFailureMode',
                'Remove-OpenPathOrphanControlPlaneValve',
                'Send-OpenPathAgentUpdateRecoveryReport'
            ) -ScriptName 'Test-DNSHealth.ps1' | Out-Null
        }
        'Update' {
            Import-Module (Join-Path $lib 'Update.Runtime.psm1') -Force -Global
            Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $WindowsRoot
        }
        'CaptivePortalRecovery' {
            Import-OpenPathContractEntryPointFunctions -Path (Join-Path $scriptsRoot 'Recover-CaptivePortal.ps1')
            Invoke-OpenPathContractBootstrapProfile -Profile 'CaptivePortalRecovery' -RequiredCommands @(
                'Write-OpenPathLog',
                'Get-OpenPathCapabilityStoragePath',
                'Get-OpenPathCaptivePortalMarker',
                'Get-OpenPathCaptivePortalAllowedHosts',
                'Select-OpenPathCaptivePortalAllowedRecoveryHosts',
                'Get-OpenPathConfiguredCaptivePortalDomains',
                'Get-OpenPathCaptivePortalProtectedModeExitEvidence',
                'Test-OpenPathCaptivePortalState',
                'Test-OpenPathCaptivePortalModeActive',
                'Test-OpenPathCaptivePortalClassroomDisabled',
                'Close-OpenPathCaptivePortalForDisabledClassroom',
                'Update-OpenPathCaptivePortalObservation',
                'Enable-OpenPathCaptivePortalMode',
                'Disable-OpenPathCaptivePortalMode'
            ) -ScriptName 'Recover-CaptivePortal.ps1'
            . (Join-Path $internal 'CaptivePortal.RecoveryTransition.ps1')
            . (Join-Path $internal 'CaptivePortal.RecoveryRunner.ps1')
        }
        'Enrollment' {
            Import-OpenPathContractEntryPointFunctions -Path (Join-Path $scriptsRoot 'Enroll-Machine.ps1')
            Invoke-OpenPathContractBootstrapProfile -Profile 'Enrollment' -RequiredCommands @(
                'Get-OpenPathConfig',
                'Set-OpenPathConfig',
                'Set-OpenPathConfigValue',
                'Get-OpenPathMachineName',
                'New-OpenPathScopedMachineName',
                'New-OpenPathMachineRegistrationBody',
                'Resolve-OpenPathMachineRegistration',
                'Set-OpenPathMachineName',
                'Register-OpenPathFirefoxNativeHost'
            ) -ScriptName 'Enroll-Machine.ps1'
        }
        'TokenRotation' {
            Invoke-OpenPathContractBootstrapProfile -Profile 'TokenRotation' -RequiredCommands @(
                'Get-OpenPathConfig',
                'Set-OpenPathConfig',
                'Set-OpenPathConfigValue',
                'Get-OpenPathMachineName',
                'Sync-OpenPathFirefoxNativeHostState'
            ) -ScriptName 'Rotate-Token.ps1'
            . (Join-Path $internal 'RotateToken.Compat.ps1')
        }
        'HealthGate' {
            Import-OpenPathContractEntryPointFunctions -Path (Join-Path $scriptsRoot 'Test-OpenPathAgentUpdateHealth.ps1')
            . (Join-Path $internal 'Watchdog.Runtime.ps1')
            Invoke-OpenPathContractBootstrapProfile -Profile 'HealthGate' -RequiredCommands @(
                'Write-OpenPathLog',
                'Get-OpenPathConfig',
                'Get-OpenPathRuntimeHealth',
                'Send-OpenPathHealthReport',
                'Invoke-OpenPathAgentSelfUpdate',
                'Read-OpenPathAgentUpdateJournal',
                'Get-OpenPathCriticalFiles',
                'Test-OpenPathIntegrity',
                'Restore-OpenPathIntegrity',
                'Get-AcrylicPath',
                'Test-DNSResolution',
                'Set-LocalDNS',
                'Restart-AcrylicService',
                'Get-OpenPathBridgeFilterCatalog',
                'Get-OpenPathTaskStatus',
                'Get-OpenPathBrowserDoctorReport',
                'Test-OpenPathCaptivePortalModeActive',
                'Test-OpenPathNonAdminAppControlActive',
                'Set-OpenPathFirewall',
                'Test-FirewallActive',
                'Invoke-OpenPathUpdateCycle',
                'Invoke-OpenPathEndpointLockScope',
                'Invoke-OpenPathWatchdogChecks',
                'Get-OpenPathOpenClassroomPosture',
                'Get-OpenPathAppLockerEditionPosture',
                'Merge-OpenPathReasonCodes',
                'Invoke-OpenPathOpenClassroomPostureRepair',
                'Clear-OpenPathOpenClassroomPostureState',
                'Test-OpenPathAdapterDnsPinnedToLocalResolver'
            ) -ScriptName 'Test-OpenPathAgentUpdateHealth.ps1'
        }
        'OpenPath-NativeHost' {
            $nativeHostPath = Join-Path $scriptsRoot 'OpenPath-NativeHost.ps1'
            $nativeScriptRoot = Split-Path -Parent $nativeHostPath
            $content = [System.IO.File]::ReadAllText($nativeHostPath)
            $boundary = $content.IndexOf('$script:NativeHostMessageCount = 0')
            if ($boundary -lt 0) {
                throw 'Native host initialization boundary not found'
            }
            $initText = $content.Substring(0, $boundary)
            $escapedRoot = $nativeScriptRoot.Replace("'", "''")
            $initText = $initText.Replace('$script:NativeRoot = Split-Path -Parent $PSCommandPath', ("`$script:NativeRoot = '" + $escapedRoot + "'"))
            $initText = $initText.Replace('$PSScriptRoot', ("'" + $escapedRoot + "'"))
            Invoke-Expression $initText
            Initialize-NativeHostRequestSetupSupport
            Initialize-NativeHostTaskRunnerSupport
            Initialize-NativeHostCaptivePortalSupport
            Initialize-NativeHostCaptivePortalSupportFiles
        }
        default {
            throw "Unknown module contract scenario: $Scenario"
        }
    }

    $inputSpec = Get-Content -LiteralPath $ChecksPath -Raw | ConvertFrom-Json
    $checkNames = @($inputSpec.Names)
    if ($Scenario -eq 'Update') {
        $updateModule = Get-Module -Name 'Update.Runtime'
        if ($null -eq $updateModule) {
            throw 'Update.Runtime module is not loaded'
        }
        $missingNames = & $updateModule {
            param([string]$Root, [object[]]$Names)

            $internalDir = Join-Path (Join-Path $Root 'lib') 'internal'
            . (Join-Path $internalDir 'Update.Script.Config.ps1')
            . (Join-Path $internalDir 'Update.Script.Apply.ps1')
            . (Join-Path $internalDir 'Update.Script.Rollback.ps1')

            $missing = @()
            foreach ($name in @($Names)) {
                if (-not (Get-Command -Name ([string]$name) -ErrorAction SilentlyContinue)) {
                    $missing += [string]$name
                }
            }
            return @($missing)
        } $WindowsRoot $checkNames
        $result.Missing = @($missingNames | ForEach-Object { [string]$_ })
    }
    else {
        $missing = @()
        foreach ($name in $checkNames) {
            if (-not (Get-Command -Name ([string]$name) -ErrorAction SilentlyContinue)) {
                $missing += [string]$name
            }
        }
        $result.Missing = @($missing)
    }
    $result.Ok = $true
}
catch {
    $result.Error = [string]$_
}

$json = $result | ConvertTo-Json -Depth 6 -Compress
[Console]::Out.WriteLine('OPENPATH_CONTRACT_RESULT:' + $json)
'@

    $script:ImportChildScript = @'
param([Parameter(Mandatory = $true)][string]$ModulePath)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

$result = [ordered]@{
    Ok       = $false
    Error    = ''
    Exported = @()
}
try {
    $module = Import-Module $ModulePath -Force -Global -PassThru -ErrorAction Stop
    $result.Exported = @($module.ExportedFunctions.Keys | Sort-Object)
    $result.Ok = $true
}
catch {
    $result.Error = [string]$_
}
$json = $result | ConvertTo-Json -Depth 4 -Compress
[Console]::Out.WriteLine('OPENPATH_CONTRACT_RESULT:' + $json)
'@

    $script:BrowserRegressionChildScript = @'
param([Parameter(Mandatory = $true)][string]$WindowsRoot)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

$lib = Join-Path $WindowsRoot 'lib'
$result = [ordered]@{
    Ok           = $false
    Error        = ''
    Firewall     = $false
    AppControl   = $false
    RequestSetup = $false
}
try {
    Import-Module (Join-Path $lib 'Common.psm1') -Force -Global -ErrorAction Stop
    Import-Module (Join-Path $lib 'RequestSetup.State.psm1') -Force -Global -ErrorAction Stop
    Import-Module (Join-Path $lib 'Firewall.psm1') -Force -Global -ErrorAction Stop
    Import-Module (Join-Path $lib 'AppControl.psm1') -Force -Global -ErrorAction Stop
    Import-Module (Join-Path $lib 'DNS.psm1') -Force -Global -ErrorAction Stop
    Import-Module (Join-Path $lib 'Browser.psm1') -Force -Global -ErrorAction Stop
    Import-Module (Join-Path $lib 'Services.psm1') -Force -Global -ErrorAction Stop
    $result.Firewall = [bool](Get-Command -Name 'Test-FirewallActive' -ErrorAction SilentlyContinue)
    $result.AppControl = [bool](Get-Command -Name 'Set-OpenPathNonAdminAppControl' -ErrorAction SilentlyContinue)
    $result.RequestSetup = [bool](Get-Command -Name 'Get-OpenPathRequestSetupState' -ErrorAction SilentlyContinue)
    $result.Ok = $true
}
catch {
    $result.Error = [string]$_
}
$json = $result | ConvertTo-Json -Depth 4 -Compress
[Console]::Out.WriteLine('OPENPATH_CONTRACT_RESULT:' + $json)
'@

    $script:UpdatePromotionChildScript = @'
param(
    [Parameter(Mandatory = $true)][string]$WindowsRoot,
    [Parameter(Mandatory = $true)][string]$LeavesPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

$result = [ordered]@{
    Ok       = $false
    Error    = ''
    Missing  = @()
    V1Called = $false
    V2Called = $false
    V1Result = $true
    V2Result = $true
    ClassroomSelect = @()
    ClassroomSelectError = ''
}
try {
    $lib = Join-Path $WindowsRoot 'lib'
    Import-Module (Join-Path $lib 'Update.Runtime.psm1') -Force -Global -ErrorAction Stop
    Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $WindowsRoot
    $leafSpec = Get-Content -LiteralPath $LeavesPath -Raw | ConvertFrom-Json
    $updateModule = Get-Module -Name 'Update.Runtime'
    if ($null -eq $updateModule) {
        throw 'Update.Runtime module is not loaded'
    }
    $observed = & $updateModule {
        param([object]$LeafSpec)

        $missing = @()
        foreach ($leaf in @($LeafSpec.Leaves)) {
            foreach ($functionName in @($leaf.Functions)) {
                if (-not (Get-Command -Name ([string]$functionName) -CommandType Function -ErrorAction SilentlyContinue)) {
                    $missing += [string]$functionName
                }
            }
        }

        $v1Original = Get-Command -Name 'Get-OpenPathAgentReleaseCanonicalText' -CommandType Function -ErrorAction Stop
        $v2Original = Get-Command -Name 'Get-OpenPathAgentReleaseBundleCanonicalText' -CommandType Function -ErrorAction Stop
        Set-Variable -Name ContractV1Called -Scope Script -Value $false
        Set-Variable -Name ContractV2Called -Scope Script -Value $false
        Set-Variable -Name ContractV1Original -Scope Script -Value $v1Original.ScriptBlock
        Set-Variable -Name ContractV2Original -Scope Script -Value $v2Original.ScriptBlock

        Set-Item -Path 'Function:script:Get-OpenPathAgentReleaseCanonicalText' -Value {
            param($Manifest)
            $script:ContractV1Called = $true
            return (& $script:ContractV1Original -Manifest $Manifest)
        } -Force
        Set-Item -Path 'Function:script:Get-OpenPathAgentReleaseBundleCanonicalText' -Value {
            param($Manifest)
            $script:ContractV2Called = $true
            return (& $script:ContractV2Original -Manifest $Manifest)
        } -Force

        $invalidSignature = [Convert]::ToBase64String([byte[]]@(1, 2, 3, 4))
        $fileEntry = [pscustomobject]@{
            path   = 'lib/Example.psm1'
            sha256 = ('a' * 64)
        }
        $v1Manifest = [pscustomobject]@{
            ring      = 'canary'
            build     = 'contract-build'
            sourceSha = '0123456789abcdef0123456789abcdef01234567'
            files     = @($fileEntry)
            signature = $invalidSignature
        }
        $v1Result = [bool](Test-OpenPathAgentReleaseSignature -Manifest $v1Manifest)
        $v1Called = [bool]$script:ContractV1Called

        $v2Manifest = [pscustomobject]@{
            ring      = 'canary'
            build     = 'contract-build'
            sourceSha = '0123456789abcdef0123456789abcdef01234567'
            files     = @($fileEntry)
            bundle    = [pscustomobject]@{
                path   = '/api/agent/windows/bundle.zip'
                url    = '/api/agent/windows/bundle.zip?build=contract-build'
                sha256 = ('c' * 64)
                size   = 1234
            }
            signature = $invalidSignature
        }
        $v2Result = [bool](Test-OpenPathAgentReleaseSignature -Manifest $v2Manifest)
        $v2Called = [bool]$script:ContractV2Called

        # The client-config sync filters the classroom app list in this scope; the
        # filter needs the generated catalog data that AppControl.Catalog.ps1 dot-sources.
        $classroomSelect = @()
        $classroomSelectError = ''
        # Dropping a browser logs a warning; keep the log off the real machine paths.
        Set-Item -Path 'Function:script:Write-OpenPathLog' -Value { param($Message, $Level) } -Force
        try {
            $classroomSelect = @(Select-OpenPathApprovableClassroomApplications -Applications @(
                    [pscustomobject]@{ publisherName = 'O=EXAMPLE EDITOR LTD, L=CITY, C=US'; productName = 'EXAMPLE EDITOR' },
                    [pscustomobject]@{ publisherName = 'O=GOOGLE LLC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'; productName = 'GOOGLE CHROME' }
                ) | ForEach-Object { [string]$_.productName })
        }
        catch {
            $classroomSelectError = [string]$_
        }

        return [pscustomobject]@{
            Missing  = @($missing)
            V1Called = $v1Called
            V2Called = $v2Called
            V1Result = $v1Result
            V2Result = $v2Result
            ClassroomSelect = @($classroomSelect)
            ClassroomSelectError = $classroomSelectError
        }
    } $leafSpec

    $result.Missing = @($observed.Missing | ForEach-Object { [string]$_ })
    $result.V1Called = [bool]$observed.V1Called
    $result.V2Called = [bool]$observed.V2Called
    $result.V1Result = [bool]$observed.V1Result
    $result.V2Result = [bool]$observed.V2Result
    $result.ClassroomSelect = @($observed.ClassroomSelect | ForEach-Object { [string]$_ })
    $result.ClassroomSelectError = [string]$observed.ClassroomSelectError
    $result.Ok = $true
}
catch {
    $result.Error = [string]$_
}
$json = $result | ConvertTo-Json -Depth 5 -Compress
[Console]::Out.WriteLine('OPENPATH_CONTRACT_RESULT:' + $json)
'@

    $script:ScriptBootstrapMetadataChildScript = @'
param([Parameter(Mandatory = $true)][string]$WindowsRoot)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

$result = [ordered]@{
    Ok             = $false
    Error          = ''
    CanonicalOrder = @()
    Profiles       = @{}
    UnknownThrew   = $false
    UnknownMessage = ''
}
try {
    $lib = Join-Path $WindowsRoot 'lib'
    Import-Module (Join-Path $lib 'ScriptBootstrap.psm1') -Force
    $result.CanonicalOrder = @(Get-OpenPathCanonicalModuleOrder)
    foreach ($profileName in @('Cli', 'Watchdog', 'Update', 'CaptivePortalRecovery', 'Enrollment', 'TokenRotation', 'SseListener', 'HealthGate')) {
        $result.Profiles[$profileName] = @(Get-OpenPathScriptSessionProfile -Profile $profileName)
    }
    try {
        Get-OpenPathScriptSessionProfile -Profile 'DoesNotExist' | Out-Null
    }
    catch {
        $result.UnknownThrew = $true
        $result.UnknownMessage = [string]$_
    }
    $result.Ok = $true
}
catch {
    $result.Error = [string]$_
}
$json = $result | ConvertTo-Json -Depth 6 -Compress
[Console]::Out.WriteLine('OPENPATH_CONTRACT_RESULT:' + $json)
'@

    $script:ProfileImportChildScript = @'
param(
    [Parameter(Mandatory = $true)][string]$WindowsRoot,
    [Parameter(Mandatory = $true)][string]$Profile
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$WarningPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'

$result = [ordered]@{
    Ok        = $false
    Error     = ''
    Available = @()
}
try {
    $lib = Join-Path $WindowsRoot 'lib'
    Import-Module (Join-Path $lib 'ScriptBootstrap.psm1') -Force
    Initialize-OpenPathScriptSession -OpenPathRoot $WindowsRoot -Profile $Profile -ScriptName ('Profile ' + $Profile) | Out-Null
    $probeCommands = @(
        'Get-OpenPathConfig',
        'Test-FirewallActive',
        'Set-OpenPathNonAdminAppControl',
        'Test-OpenPathCaptivePortalModeActive',
        'Test-OpenPathCaptivePortalState',
        'Get-OpenPathBrowserDoctorReport',
        'Register-OpenPathFirefoxNativeHost',
        'Sync-OpenPathFirefoxNativeHostState',
        'Invoke-OpenPathUpdateCycle'
    )
    $available = @()
    foreach ($commandName in $probeCommands) {
        if (Get-Command -Name $commandName -ErrorAction SilentlyContinue) {
            $available += $commandName
        }
    }
    $result.Available = @($available)
    $result.Ok = $true
}
catch {
    $result.Error = [string]$_
}
$json = $result | ConvertTo-Json -Depth 4 -Compress
[Console]::Out.WriteLine('OPENPATH_CONTRACT_RESULT:' + $json)
'@

    $script:DefinedFunctions = Get-OpenPathContractAllDefinedFunctions
}

Describe "Windows module contracts" {
    Context "Test 1 - isolated module imports and phantom exports" {
        It "parses and imports <ModuleName> cleanly with every exported name present" -TestCases @(
            Get-ChildItem -Path (Join-Path (Resolve-Path (Join-Path $PSScriptRoot '..')).Path 'lib') -Filter '*.psm1' -File |
                Sort-Object Name |
                ForEach-Object { @{ ModulePath = $_.FullName; ModuleName = $_.Name } }
        ) {
            param($ModulePath, $ModuleName)

            $parsed = Get-OpenPathContractParse -Path $ModulePath
            $parsed.Errors.Count | Should -Be 0 -Because "$ModuleName must parse without syntax errors"

            $expectedNames = @(Get-OpenPathContractExportedNames -Path $ModulePath)
            $expectedNames.Count | Should -BeGreaterThan 0 -Because "$ModuleName must declare its exports"

            $result = Invoke-OpenPathContractChild -ScriptText $script:ImportChildScript -Arguments @('-ModulePath', $ModulePath)
            $result.Ok | Should -BeTrue -Because "importing $ModuleName in a clean process must succeed: $($result.Error)"
            $result.Error | Should -BeNullOrEmpty

            $exported = @($result.Exported | ForEach-Object { [string]$_ })
            foreach ($expectedName in $expectedNames) {
                $exported -contains $expectedName | Should -BeTrue -Because "$ModuleName Export-ModuleMember lists $expectedName but the module does not export it"
            }
        }
    }

    Context "Test 2 - nested -Force imports and Browser regression" {
        It "has no nested Import-Module -Force without -Global in windows/lib/*.psm1 outside ScriptBootstrap" {
            $violations = @()
            $moduleFiles = @(Get-ChildItem -Path $script:LibRoot -Filter '*.psm1' -File | Sort-Object Name)
            foreach ($moduleFile in $moduleFiles) {
                if ($moduleFile.Name -eq 'ScriptBootstrap.psm1') {
                    continue
                }
                $parsed = Get-OpenPathContractParse -Path $moduleFile.FullName
                $parsed.Errors.Count | Should -Be 0 -Because "$($moduleFile.Name) must parse"
                $commands = @($parsed.Ast.FindAll({
                            param($node)
                            $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -ieq 'Import-Module'
                        }, $true))
                foreach ($command in $commands) {
                    $elements = @($command.CommandElements | ForEach-Object { $_.Extent.Text.Trim() })
                    $hasForce = [bool]@($elements | Where-Object { $_ -match '^-Force($|:)' }).Count
                    $hasGlobal = [bool]@($elements | Where-Object { $_ -match '^-Global($|:)' }).Count
                    if ($hasForce -and -not $hasGlobal) {
                        $violations += "$($moduleFile.Name):$($command.Extent.StartLineNumber) invokes Import-Module -Force without -Global"
                    }
                }
            }

            @($violations) | Should -BeNullOrEmpty -Because "nested -Force imports unload modules from the caller session: $($violations -join '; ')"
        }

        It "keeps Firewall, AppControl and RequestSetup.State loaded after importing Browser like the installer" {
            $result = Invoke-OpenPathContractChild -ScriptText $script:BrowserRegressionChildScript -Arguments @('-WindowsRoot', $script:WindowsRoot)
            $result.Ok | Should -BeTrue -Because "the installer import sequence must succeed: $($result.Error)"
            $result.Firewall | Should -BeTrue -Because 'Test-FirewallActive must stay loaded after Browser'
            $result.AppControl | Should -BeTrue -Because 'Set-OpenPathNonAdminAppControl must stay loaded after Browser'
            $result.RequestSetup | Should -BeTrue -Because 'Get-OpenPathRequestSetupState must stay loaded after Browser'
        }
    }

    Context "Test 3 - AST and real session checks per entrypoint" {
        It "resolves direct calls and Get-Command literals in the <Scenario> session" -TestCases @(
            @{ Scenario = 'Cli' },
            @{ Scenario = 'Watchdog' },
            @{ Scenario = 'Update' },
            @{ Scenario = 'CaptivePortalRecovery' },
            @{ Scenario = 'Enrollment' },
            @{ Scenario = 'TokenRotation' },
            @{ Scenario = 'HealthGate' },
            @{ Scenario = 'OpenPath-NativeHost' }
        ) {
            param($Scenario)

            $definition = Get-OpenPathContractScenario -Name $Scenario
            $references = @(Get-OpenPathContractReferences -Paths $definition.Files -DefinedFunctions $script:DefinedFunctions)
            $activeReferences = @($references | Where-Object { -not (Test-OpenPathContractAllowlisted -Scenario $Scenario -Name $_.Name) })
            $symbols = @()
            $symbols += @($activeReferences | ForEach-Object { $_.Name })
            $symbols += @($definition.ExtraChecks | Where-Object { -not (Test-OpenPathContractAllowlisted -Scenario $Scenario -Name $_) })
            $uniqueSymbols = @($symbols | Sort-Object -Unique)

            $checksFile = Write-OpenPathContractInputFile -InputObject ([pscustomobject]@{ Names = @($uniqueSymbols) })
            try {
                $result = Invoke-OpenPathContractChild -ScriptText $script:ScenarioChildScript -Arguments @(
                    '-Scenario', $Scenario,
                    '-WindowsRoot', $script:WindowsRoot,
                    '-ChecksPath', $checksFile
                )
            }
            finally {
                if (Test-Path -LiteralPath $checksFile) {
                    Remove-Item -LiteralPath $checksFile -Force -ErrorAction SilentlyContinue
                }
            }

            $result.Ok | Should -BeTrue -Because "the real $Scenario bootstrap must succeed: $($result.Error)"
            $result.Error | Should -BeNullOrEmpty

            $missing = @($result.Missing | ForEach-Object { [string]$_ })
            $details = @()
            foreach ($missingName in $missing) {
                $locations = @($activeReferences | Where-Object { $_.Name -eq $missingName })
                if ($locations.Count -eq 0) {
                    $details += "$missingName (explicit regression check)"
                }
                else {
                    foreach ($location in $locations) {
                        $details += "$missingName [$($location.Kind)] at $($location.File):$($location.Line)"
                    }
                }
            }
            $missing | Should -BeNullOrEmpty -Because "these OpenPath functions do not resolve in the real $Scenario session: $($details -join '; ')"
        }

        It "resolves the six fixed bug commands explicitly in their real sessions" {
            $watchdogSymbols = @(
                'Complete-OpenPathAgentUpdateFinalization',
                'Get-OpenPathAppControlPendingRecovery',
                'Resolve-OpenPathEgressFloorRestrictedSid'
            )
            $updateSymbols = @(
                'Get-AcrylicService',
                'Read-OpenPathRuntimeDependencyOverlay',
                'Get-OpenPathAgentReleaseCanonicalText',
                'Get-OpenPathAgentReleaseBundleCanonicalText'
            )

            foreach ($symbol in @($watchdogSymbols + $updateSymbols)) {
                Test-OpenPathContractAllowlisted -Scenario 'Watchdog' -Name $symbol | Should -BeFalse -Because "$symbol must not be allowlisted"
                Test-OpenPathContractAllowlisted -Scenario 'Update' -Name $symbol | Should -BeFalse -Because "$symbol must not be allowlisted"
            }
            foreach ($allowlistKey in @($script:OptionalHookAllowlist.Keys)) {
                $allowlistParts = ([string]$allowlistKey).Split('|')
                if ($allowlistParts.Count -ge 2) {
                    $script:RegressionSymbols -contains $allowlistParts[1] | Should -BeFalse -Because "$allowlistKey must not hide a fixed regression"
                }
            }

            $watchdogChecks = Write-OpenPathContractInputFile -InputObject ([pscustomobject]@{ Names = @($watchdogSymbols) })
            try {
                $watchdogResult = Invoke-OpenPathContractChild -ScriptText $script:ScenarioChildScript -Arguments @(
                    '-Scenario', 'Watchdog',
                    '-WindowsRoot', $script:WindowsRoot,
                    '-ChecksPath', $watchdogChecks
                )
            }
            finally {
                if (Test-Path -LiteralPath $watchdogChecks) {
                    Remove-Item -LiteralPath $watchdogChecks -Force -ErrorAction SilentlyContinue
                }
            }
            $watchdogResult.Ok | Should -BeTrue -Because "the Watchdog bootstrap must succeed: $($watchdogResult.Error)"
            @($watchdogResult.Missing) | Should -BeNullOrEmpty

            $updateChecks = Write-OpenPathContractInputFile -InputObject ([pscustomobject]@{ Names = @($updateSymbols) })
            try {
                $updateResult = Invoke-OpenPathContractChild -ScriptText $script:ScenarioChildScript -Arguments @(
                    '-Scenario', 'Update',
                    '-WindowsRoot', $script:WindowsRoot,
                    '-ChecksPath', $updateChecks
                )
            }
            finally {
                if (Test-Path -LiteralPath $updateChecks) {
                    Remove-Item -LiteralPath $updateChecks -Force -ErrorAction SilentlyContinue
                }
            }
            $updateResult.Ok | Should -BeTrue -Because "the Update bootstrap must succeed: $($updateResult.Error)"
            @($updateResult.Missing) | Should -BeNullOrEmpty
        }
    }

    Context "Test 4 - Update.Runtime promoted helper leaves and canary signature" {
        It "promotes every top-level function of every helper leaf and runs both canary canonical helpers" {
            $runtimePath = Join-Path $script:LibRoot 'Update.Runtime.psm1'
            $runtimeContent = Get-Content -LiteralPath $runtimePath -Raw
            $leafPattern = "Import-OpenPathUpdateRuntimeHelper[\s\S]*?-Path\s+\(Join-Path\s+\`$OpenPathRoot\s+'lib\\internal\\([^']+)'\)"
            $matches = @([regex]::Matches($runtimeContent, $leafPattern))
            $leafNames = @($matches | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
            $leafNames.Count | Should -BeGreaterThan 0
            $leafNames -contains 'AgentReleaseSignature.ps1' | Should -BeTrue

            $leaves = @()
            foreach ($leafName in $leafNames) {
                $leafPath = Join-Path $script:InternalRoot $leafName
                Test-Path -LiteralPath $leafPath -PathType Leaf | Should -BeTrue
                $functions = @(Get-OpenPathContractTopLevelFunctionNames -Path $leafPath)
                $functions.Count | Should -BeGreaterThan 0 -Because "$leafName must define top-level functions"
                # The promotion only sees the leaf's own functions; a file the leaf
                # dot-sources at top level must reach module scope as well.
                $leafContent = Get-Content -LiteralPath $leafPath -Raw
                $nestedPattern = "(?m)^\.\s+\(Join-Path\s+\`$PSScriptRoot\s+'([^']+\.ps1)'\)"
                foreach ($nestedMatch in @([regex]::Matches($leafContent, $nestedPattern))) {
                    $nestedPath = Join-Path $script:InternalRoot $nestedMatch.Groups[1].Value
                    Test-Path -LiteralPath $nestedPath -PathType Leaf | Should -BeTrue -Because "$leafName dot-sources $($nestedMatch.Groups[1].Value)"
                    $functions += @(Get-OpenPathContractTopLevelFunctionNames -Path $nestedPath)
                }
                $leaves += [pscustomobject]@{
                    Name      = $leafName
                    Functions = @($functions)
                }
            }

            $leavesFile = Write-OpenPathContractInputFile -InputObject ([pscustomobject]@{ Leaves = @($leaves) })
            try {
                $result = Invoke-OpenPathContractChild -ScriptText $script:UpdatePromotionChildScript -Arguments @(
                    '-WindowsRoot', $script:WindowsRoot,
                    '-LeavesPath', $leavesFile
                )
            }
            finally {
                if (Test-Path -LiteralPath $leavesFile) {
                    Remove-Item -LiteralPath $leavesFile -Force -ErrorAction SilentlyContinue
                }
            }

            $result.Ok | Should -BeTrue -Because "Update.Runtime promotion must load cleanly: $($result.Error)"
            @($result.Missing) | Should -BeNullOrEmpty -Because "every top-level helper function must be promoted into Update.Runtime module scope"
            $result.V1Called | Should -BeTrue -Because 'the canary v1 signature path must execute Get-OpenPathAgentReleaseCanonicalText'
            $result.V2Called | Should -BeTrue -Because 'the canary v2 bundle path must execute Get-OpenPathAgentReleaseBundleCanonicalText'
            $result.V1Result | Should -BeFalse -Because 'an invalid canary signature must be rejected'
            $result.V2Result | Should -BeFalse -Because 'an invalid canary bundle signature must be rejected'
            $result.ClassroomSelectError | Should -BeNullOrEmpty -Because 'the classroom app filter must run in the update session'
            @($result.ClassroomSelect) | Should -Be @('EXAMPLE EDITOR') -Because 'the update session keeps approvable apps and drops never-approvable browsers'
        }
    }

    Context "Test 5 - ScriptBootstrap canonical order and profiles" {
        It "exposes the canonical order, every named profile and rejects unknown profiles" {
            $result = Invoke-OpenPathContractChild -ScriptText $script:ScriptBootstrapMetadataChildScript -Arguments @('-WindowsRoot', $script:WindowsRoot)
            $result.Ok | Should -BeTrue -Because "ScriptBootstrap metadata query must succeed: $($result.Error)"
            (@($result.CanonicalOrder) -join ',') | Should -Be ($script:CanonicalOrder -join ',')
            foreach ($profileName in $script:ExpectedProfiles.Keys) {
                $actual = @($result.Profiles.$profileName)
                $expected = @($script:ExpectedProfiles[$profileName])
                ($actual -join ',') | Should -Be ($expected -join ',') -Because "profile $profileName must match its documented module list"
            }
            $result.UnknownThrew | Should -BeTrue
            ([string]$result.UnknownMessage) | Should -Match 'Unknown OpenPath script session profile'
        }

        It "imports the <Profile> profile cleanly and keeps the expected modules available" -TestCases @(
            @{ Profile = 'Cli'; MustHave = @('Get-OpenPathConfig', 'Test-FirewallActive', 'Set-OpenPathNonAdminAppControl', 'Test-OpenPathCaptivePortalModeActive') },
            @{ Profile = 'Watchdog'; MustHave = @('Get-OpenPathConfig', 'Test-FirewallActive', 'Set-OpenPathNonAdminAppControl', 'Test-OpenPathCaptivePortalModeActive') },
            @{ Profile = 'Update'; MustHave = @('Get-OpenPathConfig', 'Test-FirewallActive', 'Test-OpenPathCaptivePortalState') },
            @{ Profile = 'CaptivePortalRecovery'; MustHave = @('Get-OpenPathConfig', 'Test-FirewallActive', 'Test-OpenPathCaptivePortalState') },
            @{ Profile = 'Enrollment'; MustHave = @('Get-OpenPathConfig', 'Get-OpenPathBrowserDoctorReport', 'Register-OpenPathFirefoxNativeHost') },
            @{ Profile = 'TokenRotation'; MustHave = @('Get-OpenPathConfig', 'Sync-OpenPathFirefoxNativeHostState') },
            @{ Profile = 'SseListener'; MustHave = @('Get-OpenPathConfig') },
            @{ Profile = 'HealthGate'; MustHave = @('Get-OpenPathConfig', 'Test-FirewallActive', 'Set-OpenPathNonAdminAppControl', 'Test-OpenPathCaptivePortalModeActive', 'Invoke-OpenPathUpdateCycle') }
        ) {
            param($Profile, $MustHave)

            $result = Invoke-OpenPathContractChild -ScriptText $script:ProfileImportChildScript -Arguments @(
                '-WindowsRoot', $script:WindowsRoot,
                '-Profile', $Profile
            )
            $result.Ok | Should -BeTrue -Because "profile $Profile must import cleanly: $($result.Error)"
            $available = @($result.Available | ForEach-Object { [string]$_ })
            foreach ($requiredCommand in @($MustHave)) {
                $available -contains $requiredCommand | Should -BeTrue -Because "profile $Profile must leave $requiredCommand available"
            }
        }
    }
}
