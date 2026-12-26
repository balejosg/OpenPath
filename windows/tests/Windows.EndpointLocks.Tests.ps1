#Requires -Modules Pester

# The lock owner leaf is the only place that opens the agent update and update
# cycle mutexes. These tests drive its public interface with real named mutexes
# and runspaces (another managed thread), plus AST checks for the leaf rules.

BeforeAll {
    $script:windowsRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
    $script:leafPath = Join-Path (Join-Path (Join-Path $script:windowsRoot 'lib') 'internal') 'EndpointLocks.ps1'

    . $script:leafPath

    function Get-OpenPathTestLockPath {
        param([Parameter(Mandatory = $true)][string]$Name)
        return (Get-OpenPathEndpointLockFilePath -Name $Name)
    }

    function Start-OpenPathTestMutexHolder {
        param(
            [Parameter(Mandatory = $true)][string]$Name,
            [int]$ReleaseAfterMilliseconds = -1
        )

        $lockPath = Get-OpenPathTestLockPath -Name $Name
        $ready = [System.Threading.ManualResetEventSlim]::new($false)
        $release = [System.Threading.ManualResetEventSlim]::new($false)
        $powerShell = [powershell]::Create()
        $null = $powerShell.AddScript({
                param($LockPath, $Ready, $Release, $ReleaseAfterMs)
                $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                $Ready.Set()
                if ($ReleaseAfterMs -ge 0) {
                    $null = $Release.Wait($ReleaseAfterMs)
                }
                else {
                    $null = $Release.Wait(15000)
                }
                try { $stream.SetLength(0); $stream.Flush() } catch { }
                $stream.Dispose()
            }).AddArgument($lockPath).AddArgument($ready).AddArgument($release).AddArgument($ReleaseAfterMilliseconds)
        $handle = $powerShell.BeginInvoke()
        if (-not $ready.Wait(5000)) {
            throw "The test lock holder for $Name did not start"
        }

        return [PSCustomObject]@{
            PowerShell = $powerShell
            Handle     = $handle
            Ready      = $ready
            Release    = $release
        }
    }

    function Stop-OpenPathTestMutexHolder {
        param([AllowNull()][object]$Holder)

        if (-not $Holder) { return }
        try { $Holder.Release.Set() } catch { }
        try { $null = $Holder.PowerShell.EndInvoke($Holder.Handle) } catch { }
        try { $Holder.PowerShell.Dispose() } catch { }
    }

    function Start-OpenPathTestAbandonedHolder {
        param([Parameter(Mandatory = $true)][string]$Name)

        $lockPath = Get-OpenPathTestLockPath -Name $Name
        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $lockPath))
        [System.IO.File]::WriteAllText($lockPath, "held pid=99999`n", [System.Text.Encoding]::ASCII)
        return [PSCustomObject]@{ LockPath = $lockPath }
    }

    function Test-OpenPathTestMutexFromAnotherThread {
        param(
            [Parameter(Mandatory = $true)][string]$Name,
            [switch]$WantAcquired
        )

        $lockPath = Get-OpenPathTestLockPath -Name $Name
        $powerShell = [powershell]::Create()
        $null = $powerShell.AddScript({
                param($LockPath)
                $stream = $null
                try {
                    $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $LockPath))
                    $stream = [System.IO.File]::Open($LockPath, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
                    return $true
                }
                catch {
                    return $false
                }
                finally {
                    if ($stream) { $stream.Dispose() }
                }
            }).AddArgument($lockPath)
        try {
            $acquired = [bool]($powerShell.Invoke() | Select-Object -Last 1)
            if ($WantAcquired) { return $acquired }
            return (-not $acquired)
        }
        finally {
            $powerShell.Dispose()
        }
    }

    function Test-OpenPathTestMutexBusy {
        param([Parameter(Mandatory = $true)][string]$Name)

        return (Test-OpenPathTestMutexFromAnotherThread -Name $Name)
    }

    function Test-OpenPathTestMutexFree {
        param([Parameter(Mandatory = $true)][string]$Name)

        return (Test-OpenPathTestMutexFromAnotherThread -Name $Name -WantAcquired)
    }
}

Describe 'Get-OpenPathEndpointLockName' {
    It 'resolves the canonical lock names' {
        $script:OpenPathAgentUpdateLockName = 'Global\OpenPathAgentUpdateLock'
        $script:OpenPathUpdateCycleLockName = 'Global\OpenPathUpdateLock'

        Get-OpenPathEndpointLockName -Lock AgentUpdate | Should -Be 'Global\OpenPathAgentUpdateLock'
        Get-OpenPathEndpointLockName -Lock UpdateCycle | Should -Be 'Global\OpenPathUpdateLock'
    }

    It 'reads the names at call time' {
        $script:OpenPathAgentUpdateLockName = 'Global\OpenPathTest.ReadAtCallTime'

        Get-OpenPathEndpointLockName -Lock AgentUpdate | Should -Be 'Global\OpenPathTest.ReadAtCallTime'
    }

    It 'rejects a lock outside the set' {
        { Get-OpenPathEndpointLockName -Lock Nope } | Should -Throw
    }
}

Describe 'Enter-OpenPathEndpointLock and Exit-OpenPathEndpointLock' {
    BeforeEach {
        $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.Agent.$([guid]::NewGuid().ToString('N'))"
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
    }

    It 'acquires a free lock without waiting' {
        # Count the waits instead of timing them: a loaded runner is slow too.
        Mock Start-Sleep {}
        $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 5000
        try {
            $lock.Acquired | Should -BeTrue
            $lock.Abandoned | Should -BeFalse
            $lock.BusyReason | Should -Be ''
            $lock.Name | Should -Be $script:OpenPathAgentUpdateLockName
            Should -Invoke Start-Sleep -Times 0 -Exactly
            $lock.Mutex | Should -Not -BeNullOrEmpty
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $lock
        }
    }

    It 'skips a lock held by another runspace' {
        Mock Start-Sleep {}
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathUpdateCycleLockName
        try {
            $lock = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
            try {
                $lock.Acquired | Should -BeFalse
                $lock.BusyReason | Should -Be 'busy'
                Should -Invoke Start-Sleep -Times 0 -Exactly
                $lock.Mutex | Should -BeNullOrEmpty
            }
            finally {
                Exit-OpenPathEndpointLock -Handle $lock
            }
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
        }
    }

    It 'waits up to the timeout' {
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathAgentUpdateLockName
        try {
            $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 300 -RetryDelayMilliseconds 10
            try {
                $lock.Acquired | Should -BeFalse
                $lock.BusyReason | Should -Be 'busy'
                $lock.WaitedMilliseconds | Should -BeGreaterOrEqual 250
                $lock.WaitedMilliseconds | Should -BeLessThan 2000
            }
            finally {
                Exit-OpenPathEndpointLock -Handle $lock
            }
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
        }
    }

    It 'acquires when the holder releases during the wait' {
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathAgentUpdateLockName -ReleaseAfterMilliseconds 200
        try {
            $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 3000
            try {
                $lock.Acquired | Should -BeTrue
            }
            finally {
                Exit-OpenPathEndpointLock -Handle $lock
            }
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
        }
    }

    It 'reports an abandoned lock as acquired' {
        $keepAlive = Start-OpenPathTestAbandonedHolder -Name $script:OpenPathAgentUpdateLockName
        $lock = $null
        try {
            $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0

            $lock.Acquired | Should -BeTrue
            $lock.Abandoned | Should -BeTrue
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $lock
        }
    }

    It 'is re-entrant on the same thread' {
        $first = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
        $second = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
        try {
            $first.Acquired | Should -BeTrue
            $second.Acquired | Should -BeTrue
            Test-OpenPathTestMutexBusy -Name $script:OpenPathUpdateCycleLockName | Should -BeTrue

            Exit-OpenPathEndpointLock -Handle $first
            Test-OpenPathTestMutexBusy -Name $script:OpenPathUpdateCycleLockName | Should -BeTrue

            Exit-OpenPathEndpointLock -Handle $second
            Test-OpenPathTestMutexFree -Name $script:OpenPathUpdateCycleLockName | Should -BeTrue
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $first
            Exit-OpenPathEndpointLock -Handle $second
        }
    }

    It 'treats access denied as busy and retries until the timeout' {
        $script:endpointMutexOpens = 0
        Mock New-OpenPathEndpointMutex {
            $script:endpointMutexOpens++
            throw [System.UnauthorizedAccessException]::new('Access is denied.')
        }

        $busy = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        $busy.Acquired | Should -BeFalse
        $busy.BusyReason | Should -Be 'access_denied'
        { Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0 } | Should -Not -Throw

        $timedOut = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 60 -RetryDelayMilliseconds 10
        $timedOut.Acquired | Should -BeFalse
        $script:endpointMutexOpens | Should -BeGreaterOrEqual 2
    }

    It 'reports an unopenable lock without throwing' {
        Mock New-OpenPathEndpointMutex { throw [System.IO.IOException]::new('cannot open') }

        $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        $lock.Acquired | Should -BeFalse
        $lock.BusyReason | Should -Be 'open_failed'
        $lock.Error | Should -Not -BeNullOrEmpty
    }

    It 'rejects timeouts outside 0..600000' {
        { Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds -1 } | Should -Throw
        { Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 600001 } | Should -Throw
    }

    It 'tolerates null and not-acquired handles when exiting' {
        { Exit-OpenPathEndpointLock -Handle $null } | Should -Not -Throw
        { Exit-OpenPathEndpointLock -Handle ([PSCustomObject]@{ Acquired = $false; Mutex = $null }) } | Should -Not -Throw
    }
}

Describe 'Invoke-OpenPathEndpointLockScope' {
    BeforeEach {
        $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.Agent.$([guid]::NewGuid().ToString('N'))"
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
    }

    It 'runs the action under the lock and releases it' {
        $script:ran = $false
        $script:heldDuringAction = $false
        $result = Invoke-OpenPathEndpointLockScope -Lock AgentUpdate -Action {
            $script:ran = $true
            $script:heldDuringAction = Test-OpenPathTestMutexBusy -Name (Get-OpenPathEndpointLockName -Lock AgentUpdate)
            return 'action-result'
        }

        $result.Ran | Should -BeTrue
        $result.Outcome | Should -Be 'ran'
        $result.Result | Should -Be 'action-result'
        $script:ran | Should -BeTrue
        $script:heldDuringAction | Should -BeTrue
        Test-OpenPathTestMutexFree -Name $script:OpenPathAgentUpdateLockName | Should -BeTrue
    }

    It 'skips the action when the lock is busy' {
        $name = $script:OpenPathUpdateCycleLockName
        $holder = Start-OpenPathTestMutexHolder -Name $name
        $script:recheckCalls = 0
        $script:actionCalls = 0
        try {
            $result = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -Recheck {
                $script:recheckCalls++
                ''
            } -Action {
                $script:actionCalls++
            }
            $result.Ran | Should -BeFalse
            $result.Outcome | Should -Be 'lock_busy'
            $result.BusyLock | Should -Be 'UpdateCycle'
            $result.Reason | Should -Be 'busy'
            $script:recheckCalls | Should -Be 0
            $script:actionCalls | Should -Be 0
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
        }
    }

    It 'runs the recheck after acquiring and before the action' {
        $script:events = [System.Collections.Generic.List[string]]::new()
        $result = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -Recheck {
            $script:events.Add('recheck')
            $script:events.Add("held=$(Test-OpenPathTestMutexBusy -Name (Get-OpenPathEndpointLockName -Lock UpdateCycle))")
            ''
        } -Action {
            $script:events.Add('action')
            'done'
        }

        $result.Outcome | Should -Be 'ran'
        @($script:events) | Should -Be @('recheck', 'held=True', 'action')
    }

    It 'does not act when the recheck reports a reason' {
        $script:actionCalls = 0
        $result = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -Recheck {
            'classroom_no_longer_open'
        } -Action {
            $script:actionCalls++
        }

        $result.Ran | Should -BeFalse
        $result.Outcome | Should -Be 'ineligible'
        $result.Reason | Should -Be 'classroom_no_longer_open'
        $script:actionCalls | Should -Be 0
        Test-OpenPathTestMutexFree -Name $script:OpenPathUpdateCycleLockName | Should -BeTrue
    }

    It 'releases the lock when the action throws and rethrows' {
        $thrown = $null
        try {
            Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -Action { throw 'boom' } | Out-Null
        }
        catch {
            $thrown = $_
        }

        $thrown | Should -Not -BeNullOrEmpty
        [string]$thrown.Exception.Message | Should -Match 'boom'
        Test-OpenPathTestMutexFree -Name $script:OpenPathUpdateCycleLockName | Should -BeTrue
    }

    It 'releases the lock when the recheck throws and rethrows' {
        $thrown = $null
        try {
            Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -Recheck { throw 'recheck-boom' } -Action { } | Out-Null
        }
        catch {
            $thrown = $_
        }

        $thrown | Should -Not -BeNullOrEmpty
        [string]$thrown.Exception.Message | Should -Match 'recheck-boom'
        Test-OpenPathTestMutexFree -Name $script:OpenPathUpdateCycleLockName | Should -BeTrue
    }

    It 'takes several locks in canonical order' {
        $script:openOrder = [System.Collections.Generic.List[string]]::new()
        Mock New-OpenPathEndpointMutex {
            $script:openOrder.Add([string]$Name)
            return [System.Threading.Mutex]::new($false, $Name)
        }

        $result = Invoke-OpenPathEndpointLockScope -Lock @('UpdateCycle', 'AgentUpdate') -Action { 'ok' }

        $result.Outcome | Should -Be 'ran'
        $script:openOrder.Count | Should -Be 2
        $script:openOrder[0] | Should -Be $script:OpenPathAgentUpdateLockName
        $script:openOrder[1] | Should -Be $script:OpenPathUpdateCycleLockName
    }

    It 'releases the first lock when the second is busy' {
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathUpdateCycleLockName
        try {
            $result = Invoke-OpenPathEndpointLockScope -Lock @('AgentUpdate', 'UpdateCycle') -Action { 'never' }

            $result.Ran | Should -BeFalse
            $result.Outcome | Should -Be 'lock_busy'
            $result.BusyLock | Should -Be 'UpdateCycle'
            Test-OpenPathTestMutexFree -Name $script:OpenPathAgentUpdateLockName | Should -BeTrue
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
        }
    }

    It 'reports abandoned through the scope' {
        $keepAlive = Start-OpenPathTestAbandonedHolder -Name $script:OpenPathUpdateCycleLockName
        try {
            $result = Invoke-OpenPathEndpointLockScope -Lock UpdateCycle -Action { 'ok' }

            $result.Ran | Should -BeTrue
            $result.Abandoned | Should -BeTrue
        }
        finally {
        }
    }

    It 'downgrades a waiting acquisition against the order to a try' {
        $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.Agent.$([guid]::NewGuid().ToString('N'))"
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
        $outer = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathAgentUpdateLockName
        try {
            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 5000
            $stopwatch.Stop()

            $lock.Acquired | Should -BeFalse
            $lock.BusyReason | Should -Be 'order_violation'
            $stopwatch.ElapsedMilliseconds | Should -BeLessThan 500
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
            Exit-OpenPathEndpointLock -Handle $outer
        }
    }

    It 'allows a waiting acquisition in order' {
        $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.Agent.$([guid]::NewGuid().ToString('N'))"
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
        $outer = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathUpdateCycleLockName -ReleaseAfterMilliseconds 200
        try {
            $lock = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 2000
            $lock.Acquired | Should -BeTrue
            Exit-OpenPathEndpointLock -Handle $lock
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
            Exit-OpenPathEndpointLock -Handle $outer
        }
    }

    It 'allows re-entry regardless of order' {
        $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.Agent.$([guid]::NewGuid().ToString('N'))"
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
        $agent = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        $cycle = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
        try {
            $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $again = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 5000
            $stopwatch.Stop()

            $again.Acquired | Should -BeTrue
            $stopwatch.ElapsedMilliseconds | Should -BeLessThan 500
            Exit-OpenPathEndpointLock -Handle $again
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $cycle
            Exit-OpenPathEndpointLock -Handle $agent
        }
    }

    It 'forgets held locks after exit' {
        $agent = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        $cycle = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
        Exit-OpenPathEndpointLock -Handle $cycle
        Exit-OpenPathEndpointLock -Handle $agent

        $again = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 500
        try {
            $again.Acquired | Should -BeTrue
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $again
        }
    }
}

Describe 'EndpointLocks leaf rules' {
    It 'calls no OpenPath function it does not define' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:leafPath, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty

        $defined = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
                }, $true) | ForEach-Object { $_.Name })
        $called = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst]
                }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        $openPathCalls = @($called | Where-Object { $_ -match '-OpenPath' } | Sort-Object -Unique)
        $undefined = @($openPathCalls | Where-Object { $defined -notcontains $_ })

        $undefined | Should -BeNullOrEmpty
    }

    It 'has no dot-source, Import-Module or top-level exit' {
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:leafPath, [ref]$tokens, [ref]$errors)
        $errors | Should -BeNullOrEmpty

        $commands = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst]
                }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
        $commands | Should -Not -Contain '.'
        $commands | Should -Not -Contain 'Import-Module'
        @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.ExitStatementAst]
                }, $true)).Count | Should -Be 0
    }

    It 'is in the integrity critical list' {
        $integrityPath = Join-Path (Join-Path (Join-Path $script:windowsRoot 'lib') 'internal') 'Common.Integrity.ps1'
        (Get-Content -LiteralPath $integrityPath -Raw) | Should -Match 'EndpointLocks\.ps1'
    }

    It 'registers every DNS or firewall mutation outside the update cycle' {
        # Keep this table as the single inventory of production call sites. A new
        # call in a function that is not registered fails with its file/function.
        # Categories: cycle (inside Invoke-OpenPathUpdateCycle), scope (inside an
        # EndpointLocks scope), holder (lock held by extra state), exempt:<reason>.
        $registry = @{
            'Handle-OpenPathDisabledWhitelist'               = 'cycle'
            'Handle-OpenPathDownloadFailure'                 = 'cycle'
            'Handle-OpenPathNotModified'                     = 'cycle'
            'Handle-OpenPathWhitelistApply'                  = 'cycle'
            'Invoke-OpenPathUpdateRollback'                  = 'cycle'
            'Enter-StaleWhitelistFailsafe'                   = 'cycle'
            'Invoke-OpenPathStartupLocalReconcile'           = 'cycle'
            'Invoke-OpenPathCaptivePortalImmediateReconcile' = 'cycle'
            'Restore-OpenPathCheckpoint'                     = 'cycle'
            'Complete-OpenPathAgentUpdateFinalization'       = 'scope'
            'Invoke-OpenPathOpenClassroomPostureRepair'      = 'scope'
            'Invoke-OpenPathWatchdogCaptivePortalClose'      = 'scope'
            'Invoke-OpenPathWatchdogDnsFailureModeEntry'     = 'scope'
            'Invoke-OpenPathWatchdogDnsFailureModeExit'      = 'scope'
            'Invoke-OpenPathWatchdogProtectedModeRepair'     = 'scope'
            'Restore-CheckpointFromWatchdog'                 = 'scope'
            'Restore-OpenPathLatestCheckpoint'               = 'scope:checkpoint-callers-hold-update-cycle'
            'Restore-OpenPathUninstallProtectedState'         = 'holder:uninstaller-holds-update-cycle'
            'Invoke-OpenPathEndpointStateRepairPlan'          = 'exempt:repair-dispatch-wrapper-all-callers-hold-a-lock'
            'Disable-OpenPathCaptivePortalMode'               = 'exempt:captive-portal-transitions-q4'
            'Restore-OpenPathLimitedCaptivePortalAttempt'     = 'exempt:captive-portal-transitions-q4'
            'Test-OpenPathCaptivePortalModeActive'            = 'exempt:captive-portal-expired-marker-close-q4'
            'Invoke-OpenPathCaptivePortalAuthenticatedRestore' = 'exempt:captive-portal-recovery-runner-q4'
        }
        $watched = @(
            'Restore-OpenPathProtectedMode',
            'Invoke-OpenPathEndpointStateRepairPlan',
            'Disable-OpenPathCaptivePortalMode',
            'Restore-OpenPathLatestCheckpoint',
            'Enable-OpenPathControlPlaneValve',
            'Enable-OpenPathDnsFailureOpenMode',
            'Close-OpenPathDnsFailureMode'
        )
        $offenders = [System.Collections.Generic.List[string]]::new()
        $files = Get-ChildItem -LiteralPath $script:windowsRoot -Recurse -File -Include '*.ps1', '*.psm1' |
            Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' }

        foreach ($file in $files) {
            $relative = $file.FullName.Substring($script:windowsRoot.Length).TrimStart('\', '/').Replace('\', '/')
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
            $functions = @($ast.FindAll({
                        param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
                    }, $true))
            foreach ($function in $functions) {
                $calls = @($function.FindAll({
                            param($node)
                            $node -is [System.Management.Automation.Language.CommandAst]
                        }, $true) | ForEach-Object { $_.GetCommandName() } | Where-Object { $_ })
                foreach ($call in $calls) {
                    if ($watched -notcontains $call) { continue }
                    if (-not $registry.ContainsKey($function.Name)) {
                        $offenders.Add("${relative}: $($function.Name) calls $call")
                    }
                }
            }
        }

        @($offenders) | Should -BeNullOrEmpty
    }

    It 'is the only production file that opens the managed locks directly' {
        $literalLockPattern = 'OpenPathUpdateLock|OpenPathAgentUpdateLock|OpenPath-AppControl-v1|OpenPathAcrylicWriteLock|OpenPathAcrylicRestartLock|OpenPathPolicyStateLock|OpenPath-LocalGpo-v1|OpenPathNativeHostEnsureLock|OpenPathVmInternetLock|OpenPathDecommissionRunner'
        $constructorPattern = 'Mutex\]::new\(|New-Object\s+System\.Threading\.Mutex'
        $offenders = [System.Collections.Generic.List[string]]::new()

        $files = Get-ChildItem -LiteralPath $script:windowsRoot -Recurse -File -Include '*.ps1', '*.psm1' |
            Where-Object { $_.FullName -notmatch '[\\/]tests[\\/]' }
        foreach ($file in $files) {
            $relative = $file.FullName.Substring($script:windowsRoot.Length).TrimStart('\', '/').Replace('\', '/')
            $lineNumber = 0
            foreach ($line in Get-Content -LiteralPath $file.FullName) {
                $lineNumber++
                if ($line -notmatch $constructorPattern) { continue }
                if ($line -match $literalLockPattern -or $line -match '\$UpdateMutexName|\$MutexName') {
                    $offenders.Add("${relative}:${lineNumber}: $($line.Trim())")
                }
            }
        }

        @($offenders) | Should -BeNullOrEmpty
    }

    It 'ignores a standard user holding the legacy Win32 mutexes (#59)' {
        $legacyNames = @(
            'Global\OpenPathUpdateLock',
            'Global\OpenPathAgentUpdateLock',
            'Global\OpenPath-AppControl-v1',
            'Global\OpenPathAcrylicWriteLock',
            'Global\OpenPath-LocalGpo-v1'
        )
        $lockKeys = @('UpdateCycle', 'AgentUpdate', 'AppControl', 'AcrylicWrite', 'LocalGpo')
        $ready = [System.Threading.ManualResetEventSlim]::new($false)
        $release = [System.Threading.ManualResetEventSlim]::new($false)
        $squatter = [powershell]::Create()
        $null = $squatter.AddScript({
                param($Names, $Ready, $Release)
                $held = @()
                foreach ($n in $Names) {
                    $m = [System.Threading.Mutex]::new($false, $n)
                    $null = $m.WaitOne(0)
                    $held += $m
                }
                $Ready.Set()
                $null = $Release.Wait(15000)
                foreach ($m in $held) {
                    try { $m.ReleaseMutex() } catch { }
                    $m.Dispose()
                }
            }).AddArgument($legacyNames).AddArgument($ready).AddArgument($release)
        $handle = $squatter.BeginInvoke()
        try {
            $ready.Wait(5000) | Should -BeTrue
            foreach ($key in $lockKeys) {
                $lock = Enter-OpenPathEndpointLock -Lock $key -TimeoutMilliseconds 0
                try {
                    $lock.Acquired | Should -BeTrue -Because "$key must not be blocked by the legacy Win32 mutex"
                }
                finally {
                    Exit-OpenPathEndpointLock -Handle $lock
                }
            }
        }
        finally {
            $release.Set()
            try { $null = $squatter.EndInvoke($handle) } catch { }
            $squatter.Dispose()
        }
    }

    It 'fails closed when the lock file is a symlink or reparse point (#59)' {
        $lockName = "Global\OpenPathTest.Symlink.$([guid]::NewGuid().ToString('N'))"
        $lockPath = Get-OpenPathEndpointLockFilePath -Name $lockName
        $target = Join-Path $TestDrive 'real-target.lock'
        Set-Content -LiteralPath $target -Value '' -Encoding ASCII
        $null = [System.IO.Directory]::CreateDirectory((Split-Path -Parent $lockPath))
        Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
        try {
            New-Item -ItemType SymbolicLink -Path $lockPath -Target $target -Force -ErrorAction Stop | Out-Null
            $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -Name $lockName -TimeoutMilliseconds 0
            $lock.Acquired | Should -BeFalse
            $lock.BusyReason | Should -Be 'access_denied'
        }
        finally {
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
        }
    }

    It 'makes double Exit-OpenPathEndpointLock idempotent on re-entrant handles (#59)' {
        $script:OpenPathAgentUpdateLockName = "Global\OpenPathTest.DoubleExit.$([guid]::NewGuid().ToString('N'))"
        $first = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        $second = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
        try {
            Exit-OpenPathEndpointLock -Handle $first
            Exit-OpenPathEndpointLock -Handle $first
            Test-OpenPathTestMutexBusy -Name $script:OpenPathAgentUpdateLockName | Should -BeTrue
            Exit-OpenPathEndpointLock -Handle $second
            Test-OpenPathTestMutexFree -Name $script:OpenPathAgentUpdateLockName | Should -BeTrue
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $first
            Exit-OpenPathEndpointLock -Handle $second
        }
    }
}

Describe 'AppControl lock order integration' {
    It 'ranks AppControl after the update cycle' {
        Get-OpenPathEndpointLockRank -Lock AgentUpdate | Should -Be 1
        Get-OpenPathEndpointLockRank -Lock UpdateCycle | Should -Be 2
        Get-OpenPathEndpointLockRank -Lock AppControl | Should -Be 3
    }

    It 'downgrades a waiting UpdateCycle acquisition while AppControl is held' {
        $transactionModule = Join-Path (Join-Path $script:windowsRoot 'lib') 'AppControl.Transaction.psm1'
        Import-Module $transactionModule -Force -Global -ErrorAction Stop
        $root = Join-Path $TestDrive ('locks-' + [guid]::NewGuid().ToString('N'))
        $appLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $root -TimeoutMilliseconds 1000
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
        $holder = Start-OpenPathTestMutexHolder -Name $script:OpenPathUpdateCycleLockName
        try {
            $appLock.Acquired | Should -BeTrue
            $lock = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 2000
            try {
                $lock.Acquired | Should -BeFalse
                $lock.BusyReason | Should -Be 'order_violation'
            }
            finally {
                Exit-OpenPathEndpointLock -Handle $lock
            }
        }
        finally {
            Stop-OpenPathTestMutexHolder -Holder $holder
            Exit-OpenPathAppControlTransaction -Lock $appLock
        }
    }

    It 'allows AppControl acquisition while UpdateCycle is held' {
        $transactionModule = Join-Path (Join-Path $script:windowsRoot 'lib') 'AppControl.Transaction.psm1'
        Import-Module $transactionModule -Force -Global -ErrorAction Stop
        $script:OpenPathUpdateCycleLockName = "Global\OpenPathTest.Cycle.$([guid]::NewGuid().ToString('N'))"
        $outer = Enter-OpenPathEndpointLock -Lock UpdateCycle -TimeoutMilliseconds 0
        $root = Join-Path $TestDrive ('locks-' + [guid]::NewGuid().ToString('N'))
        try {
            $appLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $root -TimeoutMilliseconds 1000
            try {
                $appLock.Acquired | Should -BeTrue
            }
            finally {
                Exit-OpenPathAppControlTransaction -Lock $appLock
            }
        }
        finally {
            Exit-OpenPathEndpointLock -Handle $outer
        }
    }
}
