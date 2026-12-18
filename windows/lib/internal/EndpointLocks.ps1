# Endpoint locks: the single owner of the two machine-wide mutexes that guard
# endpoint state changes.
#
# Lock order (outermost to innermost):
#   1. Global\OpenPathNativeHostEnsureLock        (not owned here)
#   2. AgentUpdate          = Global\OpenPathAgentUpdateLock   (rank 1)
#   3. UpdateCycle          = Global\OpenPathUpdateLock        (rank 2)
#   4. AppControl           = Global\OpenPath-AppControl-v1    (rank 3)
#   5. Global\OpenPathAcrylicWriteLock            (not owned here)
#   6. Global\OpenPathAcrylicRestartLock          (not owned here; innermost)
#
# Rules:
#   R1. A waiting acquisition may only ask for a rank greater than every lock
#       the calling thread already holds.
#   R2. Asking against that order is only allowed to try once (wait 0).
#       Re-entering a lock the thread already holds is always allowed.
#   R3. No infinite waits: every wait is bounded (<= 600 s).
#
# This leaf has no dependencies. It uses only built-in cmdlets, .NET types and
# the functions defined here; it never calls Write-OpenPathLog, dot-sources or
# imports modules, and has no top-level exit. That lets the standalone recovery
# script embed it unchanged later.

$script:OpenPathAgentUpdateLockName = 'Global\OpenPathAgentUpdateLock'
$script:OpenPathUpdateCycleLockName = 'Global\OpenPathUpdateLock'
$script:OpenPathAppControlLockName = 'Global\OpenPath-AppControl-v1'

$script:OpenPathEndpointHeldLocksKey = 'OpenPath.EndpointLocks.Held'
$script:OpenPathEndpointHeldRanksKey = 'OpenPath.EndpointLocks.HeldRanks'
$script:OpenPathEndpointHeldSyncKey = 'OpenPath.EndpointLocks.HeldSync'

function Get-OpenPathEndpointLockRank {
    # Total lock order used by the runtime guard.
    param([Parameter(Mandatory = $true)][string]$Lock)

    switch ($Lock) {
        'AgentUpdate' { return 1 }
        'UpdateCycle' { return 2 }
        'AppControl' { return 3 }
        default { return 0 }
    }
}

function Get-OpenPathEndpointHeldSyncRoot {
    # One process-wide object so several copies of this leaf loaded in different
    # scopes (Common module, watchdog script, update runtime) share one table.
    # The AppDomain type object is a stable process-wide monitor for this
    # initialization; callers take a local reference for their own Enter/Exit.
    [System.Threading.Monitor]::Enter([System.AppDomain])
    try {
        $syncRoot = [System.AppDomain]::CurrentDomain.GetData($script:OpenPathEndpointHeldSyncKey)
        if (-not $syncRoot) {
            $syncRoot = [System.Object]::new()
            [System.AppDomain]::CurrentDomain.SetData($script:OpenPathEndpointHeldSyncKey, $syncRoot)
        }
        return $syncRoot
    }
    finally {
        [System.Threading.Monitor]::Exit([System.AppDomain])
    }
}

function Get-OpenPathEndpointHeldLocks {
    $syncRoot = Get-OpenPathEndpointHeldSyncRoot
    [System.Threading.Monitor]::Enter($syncRoot)
    try {
        $table = [System.AppDomain]::CurrentDomain.GetData($script:OpenPathEndpointHeldLocksKey)
        if (-not $table) {
            $table = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new()
            [System.AppDomain]::CurrentDomain.SetData($script:OpenPathEndpointHeldLocksKey, $table)
        }
        return $table
    }
    finally {
        [System.Threading.Monitor]::Exit($syncRoot)
    }
}

function Get-OpenPathEndpointHeldRanks {
    $syncRoot = Get-OpenPathEndpointHeldSyncRoot
    [System.Threading.Monitor]::Enter($syncRoot)
    try {
        $table = [System.AppDomain]::CurrentDomain.GetData($script:OpenPathEndpointHeldRanksKey)
        if (-not $table) {
            $table = [System.Collections.Concurrent.ConcurrentDictionary[string, int]]::new()
            [System.AppDomain]::CurrentDomain.SetData($script:OpenPathEndpointHeldRanksKey, $table)
        }
        return $table
    }
    finally {
        [System.Threading.Monitor]::Exit($syncRoot)
    }
}

function Get-OpenPathEndpointHeldKey {
    param([Parameter(Mandatory = $true)][string]$Name)

    return ([string][System.Threading.Thread]::CurrentThread.ManagedThreadId) + '|' + $Name
}

function Get-OpenPathEndpointHeldCount {
    param([Parameter(Mandatory = $true)][string]$Key)

    $table = Get-OpenPathEndpointHeldLocks
    $count = 0
    if ($table.TryGetValue($Key, [ref]$count)) {
        return [int]$count
    }
    return 0
}

function Add-OpenPathEndpointHeldLock {
    param(
        [Parameter(Mandatory = $true)][string]$Key,
        [Parameter(Mandatory = $true)][int]$Rank
    )

    $table = Get-OpenPathEndpointHeldLocks
    do {
        $count = 0
        if ($table.TryGetValue($Key, [ref]$count)) {
            $updated = $table.TryUpdate($Key, $count + 1, $count)
        }
        else {
            $updated = $table.TryAdd($Key, 1)
        }
    } while (-not $updated)

    $ranks = Get-OpenPathEndpointHeldRanks
    if (-not $ranks.ContainsKey($Key)) {
        $null = $ranks.TryAdd($Key, $Rank)
    }
}

function Remove-OpenPathEndpointHeldLock {
    param([Parameter(Mandatory = $true)][string]$Key)

    $table = Get-OpenPathEndpointHeldLocks
    do {
        $count = 0
        if (-not $table.TryGetValue($Key, [ref]$count)) {
            break
        }
        if ($count -le 1) {
            $removed = 0
            $removedOk = $table.TryRemove($Key, [ref]$removed)
            if ($removedOk) {
                $ranks = Get-OpenPathEndpointHeldRanks
                $rank = 0
                $null = $ranks.TryRemove($Key, [ref]$rank)
                return
            }
        }
        else {
            $updated = $table.TryUpdate($Key, $count - 1, $count)
            if ($updated) { return }
        }
    } while ($true)
}

function Get-OpenPathEndpointMaxHeldRank {
    # Highest-rank lock held by the current thread, or 0 when it holds none.
    $maxRank = 0
    $table = Get-OpenPathEndpointHeldLocks
    $threadPrefix = ([string][System.Threading.Thread]::CurrentThread.ManagedThreadId) + '|'
    $ranks = Get-OpenPathEndpointHeldRanks

    foreach ($key in @($table.Keys)) {
        if (-not ([string]$key).StartsWith($threadPrefix, [System.StringComparison]::Ordinal)) { continue }
        $rank = 0
        if (-not $ranks.TryGetValue([string]$key, [ref]$rank)) { $rank = 0 }
        if ($rank -gt $maxRank) { $maxRank = $rank }
    }
    return $maxRank
}

function Get-OpenPathEndpointLockName {
    <#
    .SYNOPSIS
        Returns the current machine-wide name of a managed endpoint lock.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('AgentUpdate', 'UpdateCycle', 'AppControl')]
        [string]$Lock
    )

    if ($Lock -eq 'AgentUpdate') {
        return [string]$script:OpenPathAgentUpdateLockName
    }
    if ($Lock -eq 'AppControl') {
        return [string]$script:OpenPathAppControlLockName
    }
    return [string]$script:OpenPathUpdateCycleLockName
}

function New-OpenPathEndpointMutex {
    # Test seam: opens or creates the named mutex. Tests replace it to simulate
    # another security context denying access.
    param([Parameter(Mandatory = $true)][string]$Name)

    return [System.Threading.Mutex]::new($false, $Name)
}

function Enter-OpenPathEndpointLock {
    <#
    .SYNOPSIS
        Takes one managed endpoint lock without ever throwing for lock state.
    .DESCRIPTION
        A free lock is taken at once. A busy lock is waited for at most
        TimeoutMilliseconds (0 skips instead of waiting). Access denied while
        opening the mutex is retried until the timeout and then reported as
        access_denied; any other open failure is open_failed. An abandoned lock
        counts as acquired. A waiting acquisition against the lock order is
        downgraded to a single non-waiting attempt and reported as
        order_violation when it cannot be taken.
    .OUTPUTS
        PSCustomObject with Lock, Name, Acquired, Abandoned, BusyReason, Error,
        WaitedMilliseconds and Mutex.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('AgentUpdate', 'UpdateCycle')]
        [string]$Lock,

        [ValidateRange(0, 600000)]
        [int]$TimeoutMilliseconds = 0,

        [int]$RetryDelayMilliseconds = 250,

        [string]$Name = ''
    )

    $lockName = if ([string]::IsNullOrWhiteSpace($Name)) {
        Get-OpenPathEndpointLockName -Lock $Lock
    }
    else {
        [string]$Name
    }
    $rank = Get-OpenPathEndpointLockRank -Lock $Lock
    $heldKey = Get-OpenPathEndpointHeldKey -Name $lockName
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()

    if ((Get-OpenPathEndpointHeldCount -Key $heldKey) -gt 0) {
        # Re-entry of a lock this thread already owns is always allowed.
        $mutex = $null
        try {
            $mutex = New-OpenPathEndpointMutex -Name $lockName
            $null = $mutex.WaitOne(0)
            Add-OpenPathEndpointHeldLock -Key $heldKey -Rank $rank
            return [PSCustomObject]@{
                Lock              = $Lock
                Name              = $lockName
                Acquired          = $true
                Abandoned         = $false
                BusyReason        = ''
                Error             = ''
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex             = $mutex
            }
        }
        catch {
            if ($mutex) { try { $mutex.Dispose() } catch { } }
            return [PSCustomObject]@{
                Lock              = $Lock
                Name              = $lockName
                Acquired          = $false
                Abandoned         = $false
                BusyReason        = 'open_failed'
                Error             = [string]$_
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex             = $null
            }
        }
    }

    $orderViolation = $false
    if ($TimeoutMilliseconds -gt 0) {
        $maxHeldRank = Get-OpenPathEndpointMaxHeldRank
        if ($maxHeldRank -gt $rank) {
            # R2: never wait against the order; try once instead.
            $orderViolation = $true
            $TimeoutMilliseconds = 0
        }
    }

    $mutex = $null
    while ($true) {
        try {
            $mutex = New-OpenPathEndpointMutex -Name $lockName
            break
        }
        catch [System.UnauthorizedAccessException] {
            if ($stopwatch.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
                return [PSCustomObject]@{
                    Lock              = $Lock
                    Name              = $lockName
                    Acquired          = $false
                    Abandoned         = $false
                    BusyReason        = if ($orderViolation) { 'order_violation' } else { 'access_denied' }
                    Error             = ''
                    WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                    Mutex             = $null
                }
            }
            $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds)
            Start-Sleep -Milliseconds ([Math]::Max(1, [Math]::Min($RetryDelayMilliseconds, $remaining)))
        }
        catch {
            return [PSCustomObject]@{
                Lock              = $Lock
                Name              = $lockName
                Acquired          = $false
                Abandoned         = $false
                BusyReason        = if ($orderViolation) { 'order_violation' } else { 'open_failed' }
                Error             = [string]$_
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex             = $null
            }
        }
    }

    $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds)
    $acquired = $false
    $abandoned = $false
    try {
        $acquired = $mutex.WaitOne($remaining)
    }
    catch [System.Threading.AbandonedMutexException] {
        $acquired = $true
        $abandoned = $true
    }

    if (-not $acquired) {
        try { $mutex.Dispose() } catch { }
        $mutex = $null
        return [PSCustomObject]@{
            Lock              = $Lock
            Name              = $lockName
            Acquired          = $false
            Abandoned         = $false
            BusyReason        = if ($orderViolation) { 'order_violation' } else { 'busy' }
            Error             = ''
            WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
            Mutex             = $null
        }
    }

    Add-OpenPathEndpointHeldLock -Key $heldKey -Rank $rank
    return [PSCustomObject]@{
        Lock              = $Lock
        Name              = $lockName
        Acquired          = $true
        Abandoned         = [bool]$abandoned
        BusyReason        = ''
        Error             = ''
        WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
        Mutex             = $mutex
    }
}

function Exit-OpenPathEndpointLock {
    <#
    .SYNOPSIS
        Releases a handle returned by Enter-OpenPathEndpointLock.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Handle
    )

    if (-not $Handle) { return }

    $mutex = $null
    $acquired = $false
    $lockName = ''
    try {
        if ($Handle.PSObject.Properties['Mutex']) { $mutex = $Handle.Mutex }
        if ($Handle.PSObject.Properties['Acquired']) { $acquired = [bool]$Handle.Acquired }
        if ($Handle.PSObject.Properties['Name']) { $lockName = [string]$Handle.Name }
    }
    catch { }

    if ($acquired -and $mutex) {
        try { $mutex.ReleaseMutex() }
        catch [System.ApplicationException] { }
        catch { }
    }
    if ($mutex) {
        try { $mutex.Dispose() } catch { }
    }
    if ($acquired -and $lockName) {
        Remove-OpenPathEndpointHeldLock -Key (Get-OpenPathEndpointHeldKey -Name $lockName)
    }
}

function Invoke-OpenPathEndpointLockScope {
    <#
    .SYNOPSIS
        Runs one short action while holding one or both managed locks.
    .DESCRIPTION
        Locks are taken in canonical rank order and released in reverse order in
        a finally block. -Recheck runs with every lock held and only an empty
        return lets -Action run. Exceptions from -Recheck or -Action propagate
        after the locks are released, so callers keep their existing catches.
    .OUTPUTS
        PSCustomObject with Ran, Outcome (ran, lock_busy, ineligible), Reason,
        BusyLock, Abandoned and Result.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('AgentUpdate', 'UpdateCycle')]
        [string[]]$Lock,

        [ValidateRange(0, 600000)]
        [int]$TimeoutMilliseconds = 0,

        [scriptblock]$Recheck = $null,

        [Parameter(Mandatory = $true)]
        [scriptblock]$Action,

        [hashtable]$Name = @{}
    )

    $orderedLocks = @($Lock | Select-Object -Unique | Sort-Object @{ Expression = { Get-OpenPathEndpointLockRank -Lock $_ } })
    $handles = [System.Collections.Generic.List[object]]::new()
    $abandoned = $false

    try {
        foreach ($lockName in $orderedLocks) {
            $overrideName = ''
            if ($Name -and $Name.ContainsKey($lockName)) {
                $overrideName = [string]$Name[$lockName]
            }
            $handle = Enter-OpenPathEndpointLock -Lock $lockName -TimeoutMilliseconds $TimeoutMilliseconds -Name $overrideName
            if (-not $handle.Acquired) {
                return [PSCustomObject]@{
                    Ran       = $false
                    Outcome   = 'lock_busy'
                    Reason    = [string]$handle.BusyReason
                    BusyLock  = [string]$lockName
                    Abandoned = [bool]$abandoned
                    Result    = $null
                }
            }
            $handles.Add($handle)
            if ($handle.Abandoned) { $abandoned = $true }
        }

        if ($Recheck) {
            $reason = & $Recheck
            if (-not [string]::IsNullOrWhiteSpace([string]$reason)) {
                return [PSCustomObject]@{
                    Ran       = $false
                    Outcome   = 'ineligible'
                    Reason    = [string]$reason
                    BusyLock  = ''
                    Abandoned = [bool]$abandoned
                    Result    = $null
                }
            }
        }

        $actionResult = & $Action
        return [PSCustomObject]@{
            Ran       = $true
            Outcome   = 'ran'
            Reason    = ''
            BusyLock  = ''
            Abandoned = [bool]$abandoned
            Result    = $actionResult
        }
    }
    finally {
        for ($index = $handles.Count - 1; $index -ge 0; $index--) {
            Exit-OpenPathEndpointLock -Handle $handles[$index]
        }
    }
}
