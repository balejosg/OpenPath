Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

# The scripts that write DNS policy, executed against a real engine record and a
# real service state file in a temporary root. Only the service itself, the pipe
# and Windows are replaced.

Describe "Policy writers follow the active DNS engine" {
    BeforeAll {
        foreach ($stub in @{
                'Get-Service'  = { param([string[]]$Name, [string[]]$DisplayName) }
                'Start-Service' = { param([string[]]$Name) }
                'Stop-Service' = { param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
                'Set-Service'  = { param($Name, $StartupType) }
            }.GetEnumerator()) {
            if (-not (Get-Command -Name $stub.Key -ErrorAction SilentlyContinue)) {
                Set-Item -Path "Function:global:$($stub.Key)" -Value $stub.Value
            }
        }

        $script:libPath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $script:libPath "Common.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $script:libPath "DNS.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $script:libPath "Update.Runtime.psm1") -Force -Global -ErrorAction Stop

        # The update session loads these from the installed tree.
        function global:Get-OpenPathCurrentEndpointPolicyState { param($OpenPathRoot, $WhitelistSections) }
        function global:Resolve-OpenPathProtectedModeRestoreEligibility { param($PolicyState, $Transition) }
        function global:Get-OpenPathStaleFailsafeControlDomains { param($Config) }
        function global:Get-OpenPathStaleFailsafeStatePath { param($OpenPathRoot) }

        function global:Set-WriterTestFile {
            param([string]$Name, [AllowEmptyString()][string]$Content)
            $path = [System.IO.Path]::Combine($global:writerTestRoot, 'data', $Name)
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
            [System.IO.File]::WriteAllText($path, $Content)
        }

        function global:Get-WriterTestPath {
            param([string]$Name)
            return [System.IO.Path]::Combine($global:writerTestRoot, 'data', $Name)
        }

        function global:Set-WriterTestEngine {
            param([string]$Engine, [string]$Phase = 'stable')
            Set-WriterTestFile 'dns-engine.json' ('{"activeEngine":"' + $Engine + '","phase":"' + $Phase + '"}')
        }

        # What a running openpathd publishes after it loaded the files on disk.
        function global:Publish-WriterTestServiceState {
            param([long]$OverlayGeneration = 0, [switch]$Stale)
            $applied = [ordered]@{}
            foreach ($name in 'config.json', 'whitelist.txt', 'captive-portal-active.json', 'stale-failsafe-state.json', 'dns-failure-mode.json') {
                $path = Get-WriterTestPath $name
                $applied[$name] = $null
                if ([System.IO.File]::Exists($path)) {
                    $sha256 = [System.Security.Cryptography.SHA256]::Create()
                    $hash = [BitConverter]::ToString($sha256.ComputeHash([System.IO.File]::ReadAllBytes($path))).Replace('-', '').ToLowerInvariant()
                    $sha256.Dispose()
                    $applied[$name] = if ($Stale) { '0' * 64 } else { $hash }
                }
            }
            Set-WriterTestFile 'openpathd-state.json' (@{
                    pid = 4242; appliedInputs = $applied; rejectedInputs = @()
                    appliedOverlayGeneration = $OverlayGeneration; dnsListening = $true
                } | ConvertTo-Json -Depth 4)
        }

        function global:Add-WriterTestQueueFile {
            param([string]$Name)
            Set-WriterTestFile (Join-Path 'runtime-dependency-queue' $Name) '{}'
            return (Get-WriterTestPath (Join-Path 'runtime-dependency-queue' $Name))
        }

        function Get-WriterTestLog {
            param([string]$Level = '*')
            return @($global:writerTestLogs | Where-Object { $_.Level -like $Level } | ForEach-Object { $_.Message })
        }
    }

    BeforeEach {
        $global:writerTestRoot = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path (Join-Path $global:writerTestRoot 'data') -Force
        $global:writerTestPreviousRoot = $env:OPENPATH_WINDOWS_ROOT
        $env:OPENPATH_WINDOWS_ROOT = $global:writerTestRoot
        $global:writerTestLogs = [System.Collections.Generic.List[object]]::new()
        Set-WriterTestFile 'whitelist.txt' "## WHITELIST`nallowed.example`n"

        foreach ($module in 'DNS', 'Update.Runtime') {
            Mock Write-OpenPathLog {
                $global:writerTestLogs.Add([pscustomobject]@{ Message = [string]$Message; Level = [string]$Level })
            } -ModuleName $module
        }
        Mock Get-Process { [pscustomobject]@{ ProcessName = 'openpathd' } } -ModuleName DNS -ParameterFilter { $Id -eq 4242 }
        Mock Get-Service { [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = 'Running' } } -ModuleName DNS
        Mock Send-OpenPathAgentServiceReload { $true } -ModuleName DNS
        # On Windows this asks 127.0.0.1:53 for real.
        Mock Test-OpenPathDnsControlQuery { $true } -ModuleName DNS
        Mock Update-AcrylicHost { $true } -ModuleName DNS
        Mock Update-AcrylicHost { $true } -ModuleName Update.Runtime
        Mock Restart-AcrylicService { $true } -ModuleName DNS
    }

    AfterEach {
        $env:OPENPATH_WINDOWS_ROOT = $global:writerTestPreviousRoot
    }

    AfterAll {
        Remove-Item Function:\Get-OpenPathCurrentEndpointPolicyState, Function:\Resolve-OpenPathProtectedModeRestoreEligibility,
        Function:\Get-OpenPathStaleFailsafeControlDomains, Function:\Get-OpenPathStaleFailsafeStatePath -ErrorAction SilentlyContinue
        Remove-Variable -Name writerTestRoot, writerTestPreviousRoot, writerTestLogs, writerTestMarkerSeen -Scope Global -ErrorAction SilentlyContinue
    }

    Context "Runtime dependency queue apply" {
        BeforeEach {
            Mock Invoke-OpenPathRuntimeDependencyQueue { [pscustomobject]@{ Changed = $true; Processed = 2; Rejected = 0 } } -ModuleName Update.Runtime
            Mock Get-AcrylicPath { '' } -ModuleName Update.Runtime
        }

        It "Leaves queue, overlay and hosts to openpathd" {
            Set-WriterTestEngine openpathd

            $result = Invoke-OpenPathRuntimeDependencyQueueApply -WhitelistPath (Get-WriterTestPath 'whitelist.txt') -PassThru

            $result.Processed | Should -Be 0
            $result.Changed | Should -BeFalse
            $result.AcrylicHostWritten | Should -BeFalse
            $result.ClassroomDisabled | Should -BeFalse
            Invoke-OpenPathRuntimeDependencyQueueApply -WhitelistPath (Get-WriterTestPath 'whitelist.txt') | Should -BeFalse
            Should -Invoke Invoke-OpenPathRuntimeDependencyQueue -ModuleName Update.Runtime -Times 0 -Exactly
            Should -Invoke Update-AcrylicHost -ModuleName Update.Runtime -Times 0 -Exactly
        }

        It "Reports a disabled classroom first with openpathd" {
            Set-WriterTestEngine openpathd
            Set-WriterTestFile 'whitelist.txt' "# DESACTIVADO`n"

            $result = Invoke-OpenPathRuntimeDependencyQueueApply -WhitelistPath (Get-WriterTestPath 'whitelist.txt') -PassThru

            $result.ClassroomDisabled | Should -BeTrue
        }

        It "Processes the queue and writes the hosts with Acrylic" {
            $result = Invoke-OpenPathRuntimeDependencyQueueApply -WhitelistPath (Get-WriterTestPath 'whitelist.txt') -PassThru

            $result.Processed | Should -Be 2
            $result.AcrylicHostWritten | Should -BeTrue
            Should -Invoke Update-AcrylicHost -ModuleName Update.Runtime -Times 1 -Exactly
        }
    }

    Context "Fast apply with Acrylic" {
        BeforeEach {
            Mock Initialize-OpenPathUpdateRuntimeSession { } -ModuleName Update.Runtime
            Mock Sync-FirefoxNativeHostMirrorIfChanged { $false } -ModuleName Update.Runtime
            Mock Invoke-OpenPathRuntimeDependencyQueueApply {
                [pscustomobject]@{ Changed = $true; Processed = 1; Rejected = 0; QueueProcessedMs = 0; OverlayWriteMs = 0; AcrylicHostUpdateMs = 0; AcrylicHostWritten = $true; AcrylicHostsChanged = $global:writerTestHostsChanged; ClassroomDisabled = $false }
            } -ModuleName Update.Runtime
            Mock Invoke-OpenPathAcrylicRestartLockScope { [pscustomobject]@{ Acquired = $true; Result = (& $Action) } } -ModuleName Update.Runtime
            Mock Clear-OpenPathDnsClientCache { $true } -ModuleName Update.Runtime
            Mock Set-OpenPathRuntimeDependencyOverlayApplied { $true } -ModuleName Update.Runtime
            Set-WriterTestFile 'runtime-dependency-overlay.json' '{"generation":2,"appliedGeneration":2}'
        }

        AfterAll {
            Remove-Variable -Name writerTestHostsChanged -Scope Global -ErrorAction SilentlyContinue
        }

        It "Restarts Acrylic and stamps the generation while stable" {
            $global:writerTestHostsChanged = $true

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -WriteMutexName "Global\OpenPathTest.$([guid]::NewGuid().ToString('N'))" -PassThru

            $result.ExitCode | Should -Be 0
            Should -Invoke Restart-AcrylicService -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $ContentChanged }
            Should -Invoke Set-OpenPathRuntimeDependencyOverlayApplied -ModuleName Update.Runtime -Times 1 -Exactly
        }

        It "Neither restarts nor stamps during an engine switch (hosts changed: <Changed>)" -TestCases @(
            @{ Changed = $true }
            @{ Changed = $false }
        ) {
            param($Changed)
            $global:writerTestHostsChanged = $Changed
            Set-WriterTestEngine acrylic switching

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -WriteMutexName "Global\OpenPathTest.$([guid]::NewGuid().ToString('N'))" -PassThru

            $result.ExitCode | Should -Be 0
            Should -Invoke Restart-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Set-OpenPathRuntimeDependencyOverlayApplied -ModuleName Update.Runtime -Times 0 -Exactly
        }
    }

    Context "Fast apply with openpathd" {
        BeforeEach {
            Mock Initialize-OpenPathUpdateRuntimeSession { } -ModuleName Update.Runtime
            Mock Sync-FirefoxNativeHostMirrorIfChanged { $true } -ModuleName Update.Runtime
            Mock Invoke-OpenPathRuntimeDependencyQueueApply { throw 'the queue belongs to openpathd' } -ModuleName Update.Runtime
            Mock Set-OpenPathRuntimeDependencyOverlayApplied { throw 'the overlay belongs to openpathd' } -ModuleName Update.Runtime
            Mock Send-OpenPathAgentServiceReload { $true } -ModuleName Update.Runtime
            Set-WriterTestEngine openpathd
            Set-WriterTestFile 'runtime-dependency-overlay.json' '{"generation":2,"appliedGeneration":2}'
        }

        It "Waits for the service without holding the writers lock it needs" {
            $first = Add-WriterTestQueueFile 'a.json'
            Publish-WriterTestServiceState -OverlayGeneration 2
            $mutexName = "Global\OpenPathTest.$([guid]::NewGuid().ToString('N'))"
            $lockPath = Get-OpenPathEndpointLockFilePath -Name $mutexName
            $sent = [System.Threading.ManualResetEventSlim]::new($false)
            $overlayPath = Get-WriterTestPath 'runtime-dependency-overlay.json'
            $statePath = Get-WriterTestPath 'openpathd-state.json'
            $service = [powershell]::Create()
            $null = $service.AddScript({
                    param($LockPath, $Sent, $QueueFile, $OverlayPath, $StatePath)
                    if (-not $Sent.Wait(10000)) { return 'no reload' }
                    $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                    $stream = $null
                    $deadline = (Get-Date).AddMilliseconds(3000)
                    while (-not $stream) {
                        try {
                            $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                        }
                        catch {
                            if ((Get-Date) -ge $deadline) { return 'lock busy' }
                            Start-Sleep -Milliseconds 15
                        }
                    }
                    try {
                        [System.IO.File]::WriteAllText($OverlayPath, '{"generation":3,"appliedGeneration":3}')
                        [System.IO.File]::Delete($QueueFile)
                        $state = [System.IO.File]::ReadAllText($StatePath) | ConvertFrom-Json
                        $state.appliedOverlayGeneration = 3
                        [System.IO.File]::WriteAllText($StatePath, ($state | ConvertTo-Json -Depth 4))
                    }
                    finally { try { $stream.SetLength(0); $stream.Flush() } catch { }; $stream.Dispose() }
                    return 'sealed'
                }).AddArgument($lockPath).AddArgument($sent).AddArgument($first).AddArgument($overlayPath).AddArgument($statePath)
            $global:writerTestReloadSent = $sent
            Mock Send-OpenPathAgentServiceReload { $global:writerTestReloadSent.Set(); $true } -ModuleName Update.Runtime
            $handle = $service.BeginInvoke()
            try {
                $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -WriteMutexName $mutexName -PassThru
                @($service.EndInvoke($handle)) | Should -Be @('sealed')
            }
            finally {
                $service.Dispose()
                Remove-Variable -Name writerTestReloadSent -Scope Global -ErrorAction SilentlyContinue
            }

            $result.ExitCode | Should -Be 0
            $result.LockBusy | Should -BeFalse
            $result.Metrics.detectedQueueFiles | Should -Be 1
            $result.Metrics.appliedGeneration | Should -Be 3
            $result.Metrics.mirrorSynced | Should -BeTrue
        }

        It "Waits only for the files that were there at the start" {
            $first = Add-WriterTestQueueFile 'a.json'
            Publish-WriterTestServiceState -OverlayGeneration 2
            $global:writerTestFirst = $first
            Mock Send-OpenPathAgentServiceReload {
                [System.IO.File]::Delete($global:writerTestFirst)
                $null = Add-WriterTestQueueFile 'later.json'
                $true
            } -ModuleName Update.Runtime

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -ServiceWaitTimeoutMs 3000 -PassThru
            Remove-Variable -Name writerTestFirst -Scope Global

            $result.ExitCode | Should -Be 0
            Test-Path -LiteralPath (Get-WriterTestPath 'runtime-dependency-queue/later.json') | Should -BeTrue
        }

        It "Gives up after the timeout when <Case>" -TestCases @(
            @{ Case = 'the queue file stays'; RemoveFile = $false; Generation = 2 }
            @{ Case = 'the overlay is not sealed'; RemoveFile = $true; Generation = 3 }
        ) {
            param($RemoveFile, $Generation)
            $first = Add-WriterTestQueueFile 'a.json'
            Publish-WriterTestServiceState -OverlayGeneration 2
            Set-WriterTestFile 'runtime-dependency-overlay.json' ('{"generation":' + $Generation + ',"appliedGeneration":2}')
            if ($RemoveFile) { [System.IO.File]::Delete($first) }

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -ServiceWaitTimeoutMs 300 -PassThru

            $result.ExitCode | Should -Be 1
            @(Get-WriterTestLog WARN) -join ' ' | Should -Match 'remain pending'
        }

        It "Keeps waiting when one read of the state file fails" {
            $global:writerTestReads = 0
            Mock Get-OpenPathAgentServiceState {
                $global:writerTestReads++
                if ($global:writerTestReads -ne 2) { [pscustomobject]@{ appliedOverlayGeneration = 2 } }
            } -ModuleName Update.Runtime

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -ServiceWaitTimeoutMs 3000 -PassThru
            Remove-Variable -Name writerTestReads -Scope Global

            $result.ExitCode | Should -Be 0
        }

        It "Returns at once when no openpathd is running" {
            $null = Add-WriterTestQueueFile 'a.json'
            $watch = [System.Diagnostics.Stopwatch]::StartNew()

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -ServiceWaitTimeoutMs 60000 -PassThru

            $result.ExitCode | Should -Be 1
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
            @(Get-WriterTestLog WARN) -join ' ' | Should -Match 'not running'
            Should -Invoke Send-OpenPathAgentServiceReload -ModuleName Update.Runtime -Times 0 -Exactly
        }

        It "Does not wait in a disabled classroom, where openpathd applies nothing" {
            $null = Add-WriterTestQueueFile 'a.json'
            Set-WriterTestFile 'whitelist.txt' "# DESACTIVADO`n"
            Publish-WriterTestServiceState

            $result = Invoke-OpenPathRuntimeDependencyFastApply -OpenPathRoot $global:writerTestRoot -ServiceWaitTimeoutMs 60000 -PassThru

            $result.ExitCode | Should -Be 0
            Should -Invoke Send-OpenPathAgentServiceReload -ModuleName Update.Runtime -Times 0 -Exactly
        }
    }

    Context "Stale fail-safe marker" {
        BeforeEach {
            $global:writerTestMarker = Get-WriterTestPath 'stale-failsafe-state.json'
            $global:writerTestMarkerSeen = [System.Collections.Generic.List[string]]::new()
            Mock Get-OpenPathCurrentEndpointPolicyState { [pscustomobject]@{} } -ModuleName Update.Runtime
            Mock Resolve-OpenPathProtectedModeRestoreEligibility { [pscustomobject]@{ Allowed = $true } } -ModuleName Update.Runtime
            Mock Get-OpenPathStaleFailsafeControlDomains { @('control.example') } -ModuleName Update.Runtime
            Mock Update-OpenPathDnsPolicy {
                $global:writerTestMarkerSeen.Add("policy=$([System.IO.File]::Exists($global:writerTestMarker))")
                $true
            } -ModuleName Update.Runtime
            Mock Write-OpenPathAtomicJsonFile {
                [System.IO.File]::WriteAllText($Path, ($Data | ConvertTo-Json -Depth $Depth))
            } -ModuleName Update.Runtime
            Mock Restore-OpenPathProtectedMode {
                $global:writerTestMarkerSeen.Add("restore=$([System.IO.File]::Exists($global:writerTestMarker))")
            } -ModuleName Update.Runtime
        }

        AfterAll {
            Remove-Variable -Name writerTestMarker -Scope Global -ErrorAction SilentlyContinue
        }

        It "Is written atomically before <Engine> is told to apply it" -TestCases @(
            @{ Engine = 'acrylic' }
            @{ Engine = 'openpathd' }
        ) {
            param($Engine)
            Set-WriterTestEngine $Engine
            Publish-WriterTestServiceState

            InModuleScope Update.Runtime {
                Enter-StaleWhitelistFailsafe -Config $null -WhitelistAgeHours 30.5 -StaleFailsafeStatePath $global:writerTestMarker
            }

            @($global:writerTestMarkerSeen) | Should -Be @('policy=True', 'restore=True')
            $marker = [System.IO.File]::ReadAllText($global:writerTestMarker) | ConvertFrom-Json
            $marker.whitelistAgeHours | Should -Be 30.5
            @($marker.controlDomains) | Should -Be @('control.example')
            Should -Invoke Write-OpenPathAtomicJsonFile -ModuleName Update.Runtime -Times 1 -Exactly -ParameterFilter { $Path -eq $global:writerTestMarker }
        }

        It "Does not claim the fail-safe is active while openpathd has not confirmed it" {
            Set-WriterTestEngine openpathd
            Publish-WriterTestServiceState

            Enter-StaleWhitelistFailsafe -Config $null -WhitelistAgeHours 30 -StaleFailsafeStatePath $global:writerTestMarker

            @(Get-WriterTestLog) -join ' ' | Should -Not -Match 'Stale fail-safe active'
            @(Get-WriterTestLog WARN) -join ' ' | Should -Match 'has not confirmed'
        }

        It "Is confirmed by openpathd when it is cleared" {
            Set-WriterTestEngine openpathd
            Set-WriterTestFile 'stale-failsafe-state.json' '{}'
            Mock Send-OpenPathAgentServiceReload { Publish-WriterTestServiceState; $true } -ModuleName DNS

            Clear-StaleFailsafeState -StaleFailsafeStatePath $global:writerTestMarker

            Test-Path -LiteralPath $global:writerTestMarker | Should -BeFalse
            Should -Invoke Send-OpenPathAgentServiceReload -ModuleName DNS -Times 1 -Exactly
            @(Get-WriterTestLog) | Should -Be @('Cleared stale fail-safe marker')
        }

        It "Says so when openpathd does not confirm the removal" {
            Set-WriterTestEngine openpathd
            Set-WriterTestFile 'stale-failsafe-state.json' '{}'
            Publish-WriterTestServiceState

            Clear-StaleFailsafeState -StaleFailsafeStatePath $global:writerTestMarker

            @(Get-WriterTestLog WARN) -join ' ' | Should -Match 'did not confirm.*stale-failsafe-state.json'
        }

        It "Clears without any reload with <Case>" -TestCases @(
            @{ Case = 'Acrylic'; Engine = 'acrylic'; Present = $true }
            @{ Case = 'no marker to remove'; Engine = 'openpathd'; Present = $false }
        ) {
            param($Engine, $Present)
            Set-WriterTestEngine $Engine
            if ($Present) { Set-WriterTestFile 'stale-failsafe-state.json' '{}' }

            Clear-StaleFailsafeState -StaleFailsafeStatePath $global:writerTestMarker

            Should -Invoke Send-OpenPathAgentServiceReload -ModuleName DNS -Times 0 -Exactly
            @(Get-WriterTestLog).Count | Should -Be ([int]$Present)
        }

        It "Warns instead of claiming removal when the marker stays" {
            Set-WriterTestEngine openpathd
            Set-WriterTestFile 'stale-failsafe-state.json' '{}'
            Mock Remove-Item { } -ModuleName Update.Runtime

            Clear-StaleFailsafeState -StaleFailsafeStatePath $global:writerTestMarker

            @(Get-WriterTestLog) -join ' ' | Should -Not -Match 'Cleared'
            @(Get-WriterTestLog WARN).Count | Should -Be 1
            Should -Invoke Send-OpenPathAgentServiceReload -ModuleName DNS -Times 0 -Exactly
        }
    }

    Context "Whitelist apply" {
        BeforeAll {
            $internal = Join-Path $script:libPath 'internal'
            . (Join-Path $internal 'Common.Config.ps1')
            . (Join-Path $internal 'EndpointPolicyState.ps1')
            . (Join-Path $internal 'EndpointStateReconciler.ps1')
            . (Join-Path $internal 'Update.Script.Apply.ps1')

            function Write-OpenPathLog {
                param([string]$Message, [string]$Level = 'INFO')
                $global:writerTestLogs.Add([pscustomobject]@{ Message = $Message; Level = $Level })
            }
            function ConvertTo-OpenPathWhitelistFileContent { param($Whitelist, $BlockedSubdomains, $BlockedPaths, $AllowedPaths, $ImplicitDomains) "## WHITELIST`nnew.example" }
            function Sync-FirefoxNativeHostMirror { param($Config, $WhitelistPath, [switch]$ClearWhitelist) }
            function Invoke-OpenPathRuntimeDependencyQueueApply { param($WhitelistPath, [switch]$PassThru) [pscustomobject]@{ Changed = $false } }
            function Get-OpenPathWhitelistSectionsFromFile { param($Path) [pscustomobject]@{ IsDisabled = $false } }
            function Get-OpenPathRuntimeDependencyOverlayState { [pscustomobject]@{ Generation = 3; AppliedGeneration = 1 } }
            function Set-OpenPathRuntimeDependencyOverlayApplied { param($Generation) $script:stamps++ }
            function Invoke-OpenPathUpdateWritersLockScope { param([scriptblock]$Action, [string]$Stage) return (& $Action) }
            function Clear-StaleFailsafeState {
                param($StaleFailsafeStatePath)
                $script:failsafeClears++
                if (Test-Path -LiteralPath $StaleFailsafeStatePath) { [System.IO.File]::Delete($StaleFailsafeStatePath) }
            }
            function Get-OpenPathRuntimeHealth { [pscustomobject]@{ DnsServiceRunning = $true; DnsResolving = $true } }
            function Send-OpenPathHealthReport { param($Status, $DnsServiceRunning, $DnsResolving, $FailCount, $Actions) $script:reports += "$Status|$Actions" }
            function Test-OpenPathCaptivePortalModeActive { param([switch]$SkipExpiredRestore) $script:portalActive }
            function Restore-OpenPathProtectedMode {
                param($Config, [switch]$SkipAcrylicRestart, [switch]$PassThru)
                $restarted = if ($SkipAcrylicRestart) { $null } else { [bool](Restart-OpenPathDnsEngine) }
                [pscustomobject]@{ Restarted = $restarted; Flushed = $true; Suppressed = $false }
            }

            function Invoke-WriterTestApply {
                Handle-OpenPathWhitelistApply `
                    -Config ([pscustomobject]@{ enableBrowserPolicies = $false }) `
                    -Whitelist ([pscustomobject]@{ Whitelist = @('new.example'); BlockedSubdomains = @(); BlockedPaths = @() }) `
                    -WhitelistPath (Get-WriterTestPath 'whitelist.txt') `
                    -StaleFailsafeStatePath (Get-WriterTestPath 'stale-failsafe-state.json') `
                    -HealthActionSuffix $script:suffix
            }
        }

        BeforeEach {
            $script:stamps = 0
            $script:failsafeClears = 0
            $script:reports = @()
            $script:portalActive = $false
            $script:suffix = ''
        }

        It "Reports HEALTHY for a confirmed openpathd and never stamps the overlay" {
            Set-WriterTestEngine openpathd
            Mock Send-OpenPathAgentServiceReload { Publish-WriterTestServiceState; $true } -ModuleName DNS

            Invoke-WriterTestApply

            $script:reports | Should -Be @('HEALTHY|update')
            $script:stamps | Should -Be 0
            @(Get-WriterTestLog) | Should -Contain '=== OpenPath update completed successfully ==='
        }

        It "Stamps the overlay with Acrylic" {
            Invoke-WriterTestApply

            $script:reports | Should -Be @('HEALTHY|update')
            $script:stamps | Should -Be 1
        }

        It "Reports DEGRADED and keeps the new whitelist when openpathd does not confirm it" {
            Set-WriterTestEngine openpathd
            Publish-WriterTestServiceState -Stale
            $script:suffix = 'suffix'

            { Invoke-WriterTestApply } | Should -Not -Throw

            $script:reports | Should -Be @('DEGRADED|dns_policy_not_confirmed; suffix')
            $script:stamps | Should -Be 0
            $script:failsafeClears | Should -Be 1
            [System.IO.File]::ReadAllText((Get-WriterTestPath 'whitelist.txt')) | Should -Match 'new.example'
            @(Get-WriterTestLog WARN) -join ' ' | Should -Match 'has not confirmed the new whitelist'
            @(Get-WriterTestLog) -join ' ' | Should -Not -Match 'completed successfully'
        }

        It "Reports DEGRADED while openpathd has not left the fail-safe" {
            Set-WriterTestEngine openpathd
            Set-WriterTestFile 'stale-failsafe-state.json' '{}'
            Mock Send-OpenPathAgentServiceReload { Publish-WriterTestServiceState; $true } -ModuleName DNS

            Invoke-WriterTestApply

            $script:reports | Should -Be @('DEGRADED|dns_policy_not_confirmed')
        }

        It "Reports HEALTHY with openpathd while a portal keeps the engine untouched" {
            Set-WriterTestEngine openpathd
            Publish-WriterTestServiceState -Stale
            $script:portalActive = $true

            Invoke-WriterTestApply

            $script:reports | Should -Be @('HEALTHY|update')
            $script:stamps | Should -Be 0
        }

        It "Keeps reporting <Expected> on an unchanged whitelist while <Case>" -TestCases @(
            @{ Case = 'openpathd serves an older one'; Engine = 'openpathd'; Stale = $true; Expected = 'DEGRADED|dns_policy_not_confirmed; suffix' }
            @{ Case = 'openpathd serves it'; Engine = 'openpathd'; Stale = $false; Expected = 'HEALTHY|not_modified; suffix' }
            @{ Case = 'Acrylic is the engine'; Engine = 'acrylic'; Stale = $true; Expected = 'HEALTHY|not_modified; suffix' }
        ) {
            param($Case, $Engine, $Stale, $Expected)
            function Set-OpenPathWhitelistVerified { param($WhitelistPath) }
            Set-WriterTestEngine $Engine
            Set-WriterTestFile 'whitelist.txt' "## WHITELIST`nnew.example"
            Publish-WriterTestServiceState -Stale:$Stale

            Handle-OpenPathNotModified `
                -Config ([pscustomobject]@{ enableBrowserPolicies = $false }) `
                -WhitelistPath (Get-WriterTestPath 'whitelist.txt') `
                -StaleFailsafeStatePath (Get-WriterTestPath 'stale-failsafe-state.json') `
                -HealthActionSuffix 'suffix'

            $script:reports | Should -Be @($Expected)
        }
    }

    Context "Backup rollback" {
        BeforeAll {
            . (Join-Path $script:libPath 'internal' 'Common.Config.ps1')
            . (Join-Path $script:libPath 'internal' 'Update.Script.Rollback.ps1')
            function Invoke-OpenPathUpdateWritersLockScope { param([string]$Stage, [scriptblock]$Action) return (& $Action) }
            function Get-OpenPathWhitelistSectionsFromFile { param($Path) [pscustomobject]@{ IsDisabled = $false; Whitelist = @('allowed.example'); BlockedSubdomains = @() } }
            function Sync-FirefoxNativeHostMirror { param($Config, $WhitelistPath) }
            function Restore-OpenPathProtectedMode { param($Config) }
            function Write-UpdateCatchLog { param([string]$Message, [string]$Level) }
        }

        It "Hands the restored policy to <Engine>" -TestCases @(
            @{ Engine = 'acrylic'; Writes = 1 }
            @{ Engine = 'openpathd'; Writes = 0 }
        ) {
            param($Engine, $Writes)
            Set-WriterTestEngine $Engine
            Set-WriterTestFile 'whitelist.backup.txt' "allowed.example`n"

            $result = Invoke-OpenPathUpdateRollback `
                -Config ([pscustomobject]@{ enableCheckpointRollback = $false }) `
                -WhitelistPath (Get-WriterTestPath 'whitelist.txt') `
                -BackupPath (Get-WriterTestPath 'whitelist.backup.txt') `
                -StaleFailsafeStatePath (Get-WriterTestPath 'stale-failsafe-state.json')

            $result.RollbackSucceeded | Should -BeTrue
            Should -Invoke Update-AcrylicHost -ModuleName DNS -Times $Writes -Exactly
        }
    }

    Context "Resident PowerShell worker script" {
        BeforeAll {
            $script:workerScript = Join-Path (Split-Path $script:libPath -Parent) 'scripts' 'Start-RuntimeDependencyWorker.ps1'

            function Invoke-WriterTestWorkerScript {
                param([string]$Client = 'installed')
                $internal = Join-Path $global:writerTestRoot 'lib' 'internal'
                $null = New-Item -ItemType Directory -Path $internal -Force
                foreach ($name in 'CapabilityStorage.ps1', 'WindowsRoot.ps1') {
                    Copy-Item -LiteralPath (Join-Path $script:libPath 'internal' $name) -Destination $internal
                }
                if ($Client -eq 'installed') {
                    Copy-Item -LiteralPath (Join-Path $script:libPath 'internal' 'DNS.AgentService.ps1') -Destination $internal
                }
                elseif ($Client -eq 'broken') {
                    Set-Content -LiteralPath (Join-Path $internal 'DNS.AgentService.ps1') -Value 'function Broken { if ( }'
                }
                # Stands for the agent: exit code 7 means the worker loop ran.
                Set-Content -LiteralPath (Join-Path $global:writerTestRoot 'lib' 'Update.Runtime.psm1') -Value @'
function Initialize-OpenPathUpdateRuntimeSession { param($OpenPathRoot) }
function Write-OpenPathLog { param($Message, $Level) }
function Invoke-OpenPathRuntimeDependencyWorkerPrewarm { param($OpenPathRoot) }
function Start-OpenPathRuntimeDependencyWorker { param($OpenPathRoot) return 7 }
'@
                $null = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $script:workerScript 2>&1
                return $LASTEXITCODE
            }
        }

        It "Exits with 0 before loading the agent while <Engine>/<Phase>" -TestCases @(
            @{ Engine = 'openpathd'; Phase = 'stable' }
            @{ Engine = 'openpathd'; Phase = 'switching' }
            @{ Engine = 'acrylic'; Phase = 'switching' }
        ) {
            param($Engine, $Phase)
            Set-WriterTestEngine $Engine $Phase

            Invoke-WriterTestWorkerScript | Should -Be 0
        }

        It "Runs the worker with <Case>" -TestCases @(
            @{ Case = 'no engine record'; Record = $null; Client = 'installed' }
            @{ Case = 'Acrylic'; Record = 'acrylic'; Client = 'installed' }
            @{ Case = 'the engine client missing'; Record = 'openpathd'; Client = 'missing' }
            @{ Case = 'the engine client broken'; Record = 'openpathd'; Client = 'broken' }
        ) {
            param($Record, $Client)
            if ($Record) { Set-WriterTestEngine $Record }

            Invoke-WriterTestWorkerScript -Client $Client | Should -Be 7
        }
    }
}
