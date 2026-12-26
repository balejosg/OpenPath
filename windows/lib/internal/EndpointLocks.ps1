# Endpoint locks: the single owner of the privileged machine-wide locks that
# guard endpoint state changes.
#
# Each privileged lock is backed by an exclusive file handle (FileShare.None)
# under <OpenPathRoot>\data\locks\ with a protected DACL granting full control
# only to SYSTEM (S-1-5-18) and Administrators (S-1-5-32-544). Standard users
# cannot open, squat or hold these files across sessions.
#
# Lock order (outermost to innermost):
#   0. NativeHostEnsure     = Global\OpenPathNativeHostEnsureLock (non-blocking)
#   0. DecommissionRunner   = Global\OpenPathDecommissionRunner   (non-blocking)
#   1. AgentUpdate          = Global\OpenPathAgentUpdateLock      (rank 1)
#   2. UpdateCycle          = Global\OpenPathUpdateLock           (rank 2)
#   3. AppControl           = Global\OpenPath-AppControl-v1       (rank 3)
#   4. AcrylicWrite         = Global\OpenPathAcrylicWriteLock     (rank 4)
#   5. PolicyState          = Global\OpenPathPolicyStateLock      (rank 5)
#   6. AcrylicRestart       = Global\OpenPathAcrylicRestartLock   (rank 6)
#   7. LocalGpo             = Global\OpenPath-LocalGpo-v1         (rank 7)
#   8. VmInternet           = Global\OpenPathVmInternetLock       (rank 8)
#
# Rules:
#   R1. A waiting acquisition may only ask for a rank greater than every lock
#       the calling thread already holds (rank 0 locks are non-blocking only).
#   R2. Asking against that order is only allowed to try once (wait 0).
#       Re-entering a lock the thread already holds is always allowed.
#   R3. No infinite waits: every wait is bounded (<= 600 s).
#
# This leaf has no dependencies. It uses only built-in cmdlets, .NET types and
# the functions defined here; it never calls Write-OpenPathLog, dot-sources or
# imports modules, and has no top-level exit. That lets the standalone recovery
# script embed it unchanged.

$script:OpenPathNativeHostEnsureLockName = 'Global\OpenPathNativeHostEnsureLock'
$script:OpenPathAgentUpdateLockName = 'Global\OpenPathAgentUpdateLock'
$script:OpenPathUpdateCycleLockName = 'Global\OpenPathUpdateLock'
$script:OpenPathAppControlLockName = 'Global\OpenPath-AppControl-v1'
$script:OpenPathAcrylicWriteLockName = 'Global\OpenPathAcrylicWriteLock'
$script:OpenPathPolicyStateLockName = 'Global\OpenPathPolicyStateLock'
$script:OpenPathAcrylicRestartLockName = 'Global\OpenPathAcrylicRestartLock'
$script:OpenPathLocalGpoLockName = 'Global\OpenPath-LocalGpo-v1'
$script:OpenPathVmInternetLockName = 'Global\OpenPathVmInternetLock'
$script:OpenPathDecommissionRunnerLockName = 'Global\OpenPathDecommissionRunner'

$script:OpenPathEndpointHeldLocksKey = 'OpenPath.EndpointLocks.Held'
$script:OpenPathEndpointHeldRanksKey = 'OpenPath.EndpointLocks.HeldRanks'
$script:OpenPathEndpointHeldStreamsKey = 'OpenPath.EndpointLocks.HeldStreams'
$script:OpenPathEndpointHeldSyncKey = 'OpenPath.EndpointLocks.HeldSync'
$script:OpenPathEndpointLockDirectory = ''

function Test-OpenPathEndpointWindows {
    return ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT')
}

function Test-OpenPathEndpointUsableRoot {
    param([AllowNull()][string]$Root = '')

    if ([string]::IsNullOrWhiteSpace($Root)) {
        return $false
    }
    if (-not (Test-OpenPathEndpointWindows) -and $Root -match '^[A-Za-z]:') {
        return $false
    }
    return $true
}

function Get-OpenPathEndpointLockRank {
    # Total lock order used by the runtime guard.
    param([Parameter(Mandatory = $true)][string]$Lock)

    switch ($Lock) {
        'NativeHostEnsure' { return 0 }
        'DecommissionRunner' { return 0 }
        'AgentUpdate' { return 1 }
        'UpdateCycle' { return 2 }
        'AppControl' { return 3 }
        'AcrylicWrite' { return 4 }
        'PolicyState' { return 5 }
        'AcrylicRestart' { return 6 }
        'LocalGpo' { return 7 }
        'VmInternet' { return 8 }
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

function Get-OpenPathEndpointHeldStreams {
    $syncRoot = Get-OpenPathEndpointHeldSyncRoot
    [System.Threading.Monitor]::Enter($syncRoot)
    try {
        $table = [System.AppDomain]::CurrentDomain.GetData($script:OpenPathEndpointHeldStreamsKey)
        if (-not $table) {
            $table = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new()
            [System.AppDomain]::CurrentDomain.SetData($script:OpenPathEndpointHeldStreamsKey, $table)
        }
        return $table
    }
    finally {
        [System.Threading.Monitor]::Exit($syncRoot)
    }
}

function Get-OpenPathEndpointHeldKey {
    param([Parameter(Mandatory = $true)][string]$Name)

    $normalized = [string]$Name
    if (Test-OpenPathEndpointWindows) {
        $normalized = $normalized.ToLowerInvariant()
    }
    return ([string][System.Threading.Thread]::CurrentThread.ManagedThreadId) + '|' + $normalized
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
            return $true
        }
        if ($count -le 1) {
            $removed = 0
            $removedOk = $table.TryRemove($Key, [ref]$removed)
            if ($removedOk) {
                $ranks = Get-OpenPathEndpointHeldRanks
                $rank = 0
                $null = $ranks.TryRemove($Key, [ref]$rank)
                return $true
            }
        }
        else {
            $updated = $table.TryUpdate($Key, $count - 1, $count)
            if ($updated) { return $false }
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
        Returns the current machine-wide logical name of a managed endpoint lock.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('NativeHostEnsure', 'AgentUpdate', 'UpdateCycle', 'AppControl', 'AcrylicWrite', 'PolicyState', 'AcrylicRestart', 'LocalGpo', 'VmInternet', 'DecommissionRunner')]
        [string]$Lock
    )

    switch ($Lock) {
        'NativeHostEnsure' { return [string]$script:OpenPathNativeHostEnsureLockName }
        'AgentUpdate' { return [string]$script:OpenPathAgentUpdateLockName }
        'UpdateCycle' { return [string]$script:OpenPathUpdateCycleLockName }
        'AppControl' { return [string]$script:OpenPathAppControlLockName }
        'AcrylicWrite' { return [string]$script:OpenPathAcrylicWriteLockName }
        'PolicyState' { return [string]$script:OpenPathPolicyStateLockName }
        'AcrylicRestart' { return [string]$script:OpenPathAcrylicRestartLockName }
        'LocalGpo' { return [string]$script:OpenPathLocalGpoLockName }
        'VmInternet' { return [string]$script:OpenPathVmInternetLockName }
        'DecommissionRunner' { return [string]$script:OpenPathDecommissionRunnerLockName }
    }
    return [string]$script:OpenPathUpdateCycleLockName
}

function Resolve-OpenPathEndpointLockDirectory {
    <#
    .SYNOPSIS
        Resolves the directory that stores OpenPath privileged lock files.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$OpenPathRoot = ''
    )

    if (Test-OpenPathEndpointUsableRoot -Root $OpenPathRoot) {
        return (Join-Path (Join-Path ($OpenPathRoot.TrimEnd('\', '/')) 'data') 'locks')
    }
    $lockDirVar = Get-Variable -Name 'OpenPathEndpointLockDirectory' -Scope Script -ErrorAction SilentlyContinue
    if ($lockDirVar -and -not [string]::IsNullOrWhiteSpace([string]$lockDirVar.Value)) {
        return [string]$lockDirVar.Value
    }
    $rootVar = Get-Variable -Name 'OpenPathRoot' -Scope Script -ErrorAction SilentlyContinue
    if ($rootVar -and (Test-OpenPathEndpointUsableRoot -Root ([string]$rootVar.Value))) {
        return (Join-Path (Join-Path (([string]$rootVar.Value).TrimEnd('\', '/')) 'data') 'locks')
    }
    if (Test-OpenPathEndpointUsableRoot -Root ([string]$env:OPENPATH_WINDOWS_ROOT)) {
        return (Join-Path (Join-Path (([string]$env:OPENPATH_WINDOWS_ROOT).TrimEnd('\', '/')) 'data') 'locks')
    }
    if (Test-OpenPathEndpointUsableRoot -Root ([string]$env:OPENPATH_ROOT)) {
        return (Join-Path (Join-Path (([string]$env:OPENPATH_ROOT).TrimEnd('\', '/')) 'data') 'locks')
    }
    if (Test-OpenPathEndpointWindows) {
        return 'C:\OpenPath\data\locks'
    }
    return (Join-Path ([System.IO.Path]::GetTempPath()) 'openpath-locks')
}

function Get-OpenPathEndpointLockSlug {
    param([Parameter(Mandatory = $true)][string]$Name)

    switch ($Name) {
        'Global\OpenPathAgentUpdateLock' { return 'agent-update.lock' }
        'Global\OpenPathUpdateLock' { return 'update-cycle.lock' }
        'Global\OpenPath-AppControl-v1' { return 'appcontrol.lock' }
        'Global\OpenPathAcrylicWriteLock' { return 'acrylic-write.lock' }
        'Global\OpenPathAcrylicRestartLock' { return 'acrylic-restart.lock' }
        'Global\OpenPathPolicyStateLock' { return 'policy-state.lock' }
        'Global\OpenPath-LocalGpo-v1' { return 'local-gpo.lock' }
        'Global\OpenPathNativeHostEnsureLock' { return 'native-host-ensure.lock' }
        'Global\OpenPathVmInternetLock' { return 'vm-internet.lock' }
        'Global\OpenPathDecommissionRunner' { return 'decommission-runner.lock' }
    }

    $trimmed = $Name -replace '^(?i)(?:Global|Local)\\', ''
    $sanitized = ($trimmed -replace '[^A-Za-z0-9._-]+', '-').Trim('-.')
    if ([string]::IsNullOrWhiteSpace($sanitized) -or $sanitized.Length -gt 120) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Name))
            $sanitized = 'lock-' + ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant().Substring(0, 24))
        }
        finally {
            $sha.Dispose()
        }
    }
    if ($sanitized -notmatch '(?i)\.lock$') {
        $sanitized = "$sanitized.lock"
    }
    return $sanitized
}

function Get-OpenPathEndpointLockFilePath {
    <#
    .SYNOPSIS
        Returns the backing lock file path for a managed lock or custom test name.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$Lock = '',

        [AllowNull()]
        [string]$Name = '',

        [AllowNull()]
        [string]$OpenPathRoot = ''
    )

    $effectiveName = if (-not [string]::IsNullOrWhiteSpace($Name)) {
        [string]$Name
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Lock)) {
        Get-OpenPathEndpointLockName -Lock $Lock
    }
    else {
        throw 'Either -Lock or -Name must be provided.'
    }

    $directory = Resolve-OpenPathEndpointLockDirectory -OpenPathRoot $OpenPathRoot
    $fileName = Get-OpenPathEndpointLockSlug -Name $effectiveName
    return (Join-Path $directory $fileName)
}

function Test-OpenPathEndpointReparsePoint {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path))) {
        return $false
    }
    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $true
        }
    }
    catch { }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            return $true
        }
        if ($item.PSObject.Properties['LinkTarget'] -and -not [string]::IsNullOrWhiteSpace([string]$item.LinkTarget)) {
            return $true
        }
    }
    catch { }
    return $false
}

function Test-OpenPathEndpointAclRestricted {
    param([Parameter(Mandatory = $true)][object]$Acl)

    if (-not $Acl -or -not $Acl.AreAccessRulesProtected) {
        return $false
    }
    $allowedSids = @('S-1-5-18', 'S-1-5-32-544')
    $fullControl = [int][System.Security.AccessControl.FileSystemRights]::FullControl
    $seen = @{}
    foreach ($rule in @($Acl.Access)) {
        if ($null -eq $rule) { continue }
        $sid = ''
        try {
            $sid = [string]$rule.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value
        }
        catch {
            $sid = [string]$rule.IdentityReference
        }
        if ($allowedSids -notcontains $sid) {
            return $false
        }
        if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
            return $false
        }
        if (([int]$rule.FileSystemRights -band $fullControl) -ne $fullControl) {
            return $false
        }
        $seen[$sid] = $true
    }
    return ($seen.ContainsKey('S-1-5-18') -and $seen.ContainsKey('S-1-5-32-544'))
}

function Initialize-OpenPathEndpointLockDirectory {
    param([Parameter(Mandatory = $true)][string]$Directory)

    if ([System.IO.Directory]::Exists($Directory) -and (Test-OpenPathEndpointReparsePoint -Path $Directory)) {
        throw [System.UnauthorizedAccessException]::new("Lock directory is a reparse point: $Directory")
    }
    $null = [System.IO.Directory]::CreateDirectory($Directory)
    if (Test-OpenPathEndpointReparsePoint -Path $Directory) {
        throw [System.UnauthorizedAccessException]::new("Lock directory is a reparse point: $Directory")
    }

    if (-not (Test-OpenPathEndpointWindows)) {
        return
    }

    $allowedSids = @('S-1-5-18', 'S-1-5-32-544')
    $existing = Get-Acl -LiteralPath $Directory -ErrorAction Stop
    $ownerSid = ''
    try {
        $ownerSid = [string]$existing.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    }
    catch {
        $ownerSid = ''
    }
    if ((Test-OpenPathEndpointAclRestricted -Acl $existing) -and ($allowedSids -contains $ownerSid)) {
        return
    }

    $currentSid = ''
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        if ($identity -and $identity.User) {
            $currentSid = [string]$identity.User.Value
        }
    }
    catch {
        $currentSid = ''
    }
    $targetSddl = if ($currentSid -eq 'S-1-5-18') {
        'O:SYG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    }
    else {
        'O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
    }

    try {
        $acl = Get-Acl -LiteralPath $Directory -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm($targetSddl)
        Set-Acl -LiteralPath $Directory -AclObject $acl -ErrorAction Stop
    }
    catch {
        $acl = Get-Acl -LiteralPath $Directory -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm('D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)', [System.Security.AccessControl.AccessControlSections]::Access)
        Set-Acl -LiteralPath $Directory -AclObject $acl -ErrorAction Stop
    }

    $verified = Get-Acl -LiteralPath $Directory -ErrorAction Stop
    if (-not (Test-OpenPathEndpointAclRestricted -Acl $verified)) {
        throw [System.UnauthorizedAccessException]::new("Lock directory ACL is not restricted to SYSTEM and Administrators: $Directory")
    }
}

function Test-OpenPathEndpointSharingViolation {
    param([AllowNull()][object]$Exception)

    $current = $Exception
    while ($null -ne $current) {
        if ($current -is [System.IO.IOException]) {
            $hr = [int]$current.HResult
            if ($hr -in @(-2147024864, -2147024863, 11, 35)) {
                return $true
            }
            if ([string]$current.Message -match '(?i)(being used by another process|sharing violation|lock violation)') {
                return $true
            }
        }
        $current = $current.InnerException
    }
    return $false
}

function Find-OpenPathEndpointUnauthorizedException {
    param([AllowNull()][object]$Exception)

    $current = $Exception
    while ($null -ne $current) {
        if ($current -is [System.UnauthorizedAccessException]) {
            return $true
        }
        $current = $current.InnerException
    }
    return $false
}

function New-OpenPathEndpointMutex {
    # Test seam: opens the exclusive backing lock file. Tests replace it to
    # simulate another security context denying access or legacy Mutex handles.
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$OpenPathRoot = ''
    )

    $lockPath = Get-OpenPathEndpointLockFilePath -Name $Name -OpenPathRoot $OpenPathRoot
    $lockDir = Split-Path -Parent $lockPath
    Initialize-OpenPathEndpointLockDirectory -Directory $lockDir
    if (Test-OpenPathEndpointReparsePoint -Path $lockPath) {
        throw [System.UnauthorizedAccessException]::new("Lock file is a reparse point: $lockPath")
    }
    return [System.IO.File]::Open(
        $lockPath,
        [System.IO.FileMode]::OpenOrCreate,
        [System.IO.FileAccess]::ReadWrite,
        [System.IO.FileShare]::None
    )
}

function Close-OpenPathEndpointLockObject {
    param([AllowNull()][object]$LockObject)

    if (-not $LockObject) { return }
    if ($LockObject -is [System.Threading.Mutex]) {
        try { $LockObject.ReleaseMutex() }
        catch [System.ApplicationException] { }
        catch { }
        try { $LockObject.Dispose() } catch { }
        return
    }
    if ($LockObject -is [System.IO.FileStream]) {
        try {
            $LockObject.SetLength(0)
            $LockObject.Flush()
        }
        catch { }
        try { $LockObject.Dispose() } catch { }
        return
    }
    if ($LockObject.PSObject.Methods['Dispose']) {
        try { $LockObject.Dispose() } catch { }
    }
}

function Enter-OpenPathEndpointLock {
    <#
    .SYNOPSIS
        Takes one managed endpoint lock without ever throwing for lock state.
    .DESCRIPTION
        A free lock is taken at once. A busy lock is waited for at most
        TimeoutMilliseconds (0 skips instead of waiting). Access denied while
        opening the lock is retried until the timeout and then reported as
        access_denied; any other open failure is open_failed. An abandoned lock
        (non-empty lock file or AbandonedMutexException) counts as acquired.
        A waiting acquisition against the lock order is downgraded to a single
        non-waiting attempt and reported as order_violation when it cannot be
        taken.
    .OUTPUTS
        PSCustomObject with Lock, Name, LockPath, HeldKey, Acquired, Abandoned,
        BusyReason, Error, WaitedMilliseconds, Mutex and Released.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('NativeHostEnsure', 'AgentUpdate', 'UpdateCycle', 'AppControl', 'AcrylicWrite', 'PolicyState', 'AcrylicRestart', 'LocalGpo', 'VmInternet', 'DecommissionRunner')]
        [string]$Lock,

        [ValidateRange(0, 600000)]
        [int]$TimeoutMilliseconds = 0,

        [int]$RetryDelayMilliseconds = 250,

        [string]$Name = '',

        [string]$OpenPathRoot = ''
    )

    $lockName = if ([string]::IsNullOrWhiteSpace($Name)) {
        Get-OpenPathEndpointLockName -Lock $Lock
    }
    else {
        [string]$Name
    }
    $lockPath = Get-OpenPathEndpointLockFilePath -Name $lockName -OpenPathRoot $OpenPathRoot
    $rank = Get-OpenPathEndpointLockRank -Lock $Lock
    $heldKey = Get-OpenPathEndpointHeldKey -Name $lockPath
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $syncRoot = Get-OpenPathEndpointHeldSyncRoot
    $heldStreams = Get-OpenPathEndpointHeldStreams

    # Re-entry of a lock this thread already owns is always allowed without
    # re-opening the exclusive FileShare.None stream.
    [System.Threading.Monitor]::Enter($syncRoot)
    try {
        if ((Get-OpenPathEndpointHeldCount -Key $heldKey) -gt 0) {
            $existing = $null
            $null = $heldStreams.TryGetValue($heldKey, [ref]$existing)
            Add-OpenPathEndpointHeldLock -Key $heldKey -Rank $rank
            return [PSCustomObject]@{
                Lock               = $Lock
                Name               = $lockName
                LockPath           = $lockPath
                HeldKey            = $heldKey
                Acquired           = $true
                Abandoned          = $false
                BusyReason         = ''
                Error              = ''
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex              = $existing
                Released           = $false
            }
        }
    }
    finally {
        [System.Threading.Monitor]::Exit($syncRoot)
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

    $busyRetryDelay = if ($RetryDelayMilliseconds -lt 1) { 1 } elseif ($RetryDelayMilliseconds -gt 50) { 50 } else { $RetryDelayMilliseconds }
    $deniedRetryDelay = if ($RetryDelayMilliseconds -lt 1) { 1 } else { $RetryDelayMilliseconds }

    $opened = $null
    while ($true) {
        try {
            $opened = New-OpenPathEndpointMutex -Name $lockName -OpenPathRoot $OpenPathRoot
            break
        }
        catch {
            $ex = $_.Exception
            if (Find-OpenPathEndpointUnauthorizedException -Exception $ex) {
                if ($stopwatch.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
                    return [PSCustomObject]@{
                        Lock               = $Lock
                        Name               = $lockName
                        LockPath           = $lockPath
                        HeldKey            = $heldKey
                        Acquired           = $false
                        Abandoned          = $false
                        BusyReason         = if ($orderViolation) { 'order_violation' } else { 'access_denied' }
                        Error              = ''
                        WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                        Mutex              = $null
                        Released           = $false
                    }
                }
                $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds)
                Start-Sleep -Milliseconds ([Math]::Max(1, [Math]::Min($deniedRetryDelay, $remaining)))
                continue
            }
            if (Test-OpenPathEndpointSharingViolation -Exception $ex) {
                if ($stopwatch.ElapsedMilliseconds -ge $TimeoutMilliseconds) {
                    return [PSCustomObject]@{
                        Lock               = $Lock
                        Name               = $lockName
                        LockPath           = $lockPath
                        HeldKey            = $heldKey
                        Acquired           = $false
                        Abandoned          = $false
                        BusyReason         = if ($orderViolation) { 'order_violation' } else { 'busy' }
                        Error              = ''
                        WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                        Mutex              = $null
                        Released           = $false
                    }
                }
                $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds)
                Start-Sleep -Milliseconds ([Math]::Max(1, [Math]::Min($busyRetryDelay, $remaining)))
                continue
            }
            return [PSCustomObject]@{
                Lock               = $Lock
                Name               = $lockName
                LockPath           = $lockPath
                HeldKey            = $heldKey
                Acquired           = $false
                Abandoned          = $false
                BusyReason         = if ($orderViolation) { 'order_violation' } else { 'open_failed' }
                Error              = [string]$_
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex              = $null
                Released           = $false
            }
        }
    }

    $abandoned = $false
    if ($opened -is [System.Threading.Mutex]) {
        $remaining = [int][Math]::Max(0, $TimeoutMilliseconds - $stopwatch.ElapsedMilliseconds)
        $acquired = $false
        try {
            $acquired = $opened.WaitOne($remaining)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
            $abandoned = $true
        }
        if (-not $acquired) {
            try { $opened.Dispose() } catch { }
            return [PSCustomObject]@{
                Lock               = $Lock
                Name               = $lockName
                LockPath           = $lockPath
                HeldKey            = $heldKey
                Acquired           = $false
                Abandoned          = $false
                BusyReason         = if ($orderViolation) { 'order_violation' } else { 'busy' }
                Error              = ''
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex              = $null
                Released           = $false
            }
        }
    }
    elseif ($opened -is [System.IO.FileStream]) {
        try {
            $abandoned = ($opened.Length -gt 0)
            $opened.SetLength(0)
            $markerBytes = [System.Text.Encoding]::ASCII.GetBytes("held pid=$PID`n")
            $opened.Write($markerBytes, 0, $markerBytes.Length)
            $opened.Flush()
        }
        catch {
            Close-OpenPathEndpointLockObject -LockObject $opened
            return [PSCustomObject]@{
                Lock               = $Lock
                Name               = $lockName
                LockPath           = $lockPath
                HeldKey            = $heldKey
                Acquired           = $false
                Abandoned          = $false
                BusyReason         = 'open_failed'
                Error              = [string]$_
                WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
                Mutex              = $null
                Released           = $false
            }
        }
    }

    [System.Threading.Monitor]::Enter($syncRoot)
    try {
        $heldStreams[$heldKey] = $opened
        Add-OpenPathEndpointHeldLock -Key $heldKey -Rank $rank
    }
    finally {
        [System.Threading.Monitor]::Exit($syncRoot)
    }

    return [PSCustomObject]@{
        Lock               = $Lock
        Name               = $lockName
        LockPath           = $lockPath
        HeldKey            = $heldKey
        Acquired           = $true
        Abandoned          = [bool]$abandoned
        BusyReason         = ''
        Error              = ''
        WaitedMilliseconds = [int]$stopwatch.ElapsedMilliseconds
        Mutex              = $opened
        Released           = $false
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

    $acquired = $false
    $lockObject = $null
    $heldKey = ''
    $syncRoot = Get-OpenPathEndpointHeldSyncRoot
    $heldStreams = Get-OpenPathEndpointHeldStreams
    $shouldClose = $false

    [System.Threading.Monitor]::Enter($syncRoot)
    try {
        if ($Handle.PSObject.Properties['Released'] -and [bool]$Handle.Released) {
            return
        }
        if ($Handle.PSObject.Properties['Released']) {
            $Handle.Released = $true
        }
        else {
            $Handle | Add-Member -NotePropertyName Released -NotePropertyValue $true -Force
        }

        if ($Handle.PSObject.Properties['Acquired']) { $acquired = [bool]$Handle.Acquired }
        if ($Handle.PSObject.Properties['Mutex']) { $lockObject = $Handle.Mutex }
        if ($Handle.PSObject.Properties['HeldKey'] -and -not [string]::IsNullOrWhiteSpace([string]$Handle.HeldKey)) {
            $heldKey = [string]$Handle.HeldKey
        }
        elseif ($Handle.PSObject.Properties['Name'] -and -not [string]::IsNullOrWhiteSpace([string]$Handle.Name)) {
            $heldKey = Get-OpenPathEndpointHeldKey -Name ([string]$Handle.Name)
        }

        if (-not $acquired) {
            return
        }

        if ($heldKey) {
            $isLast = Remove-OpenPathEndpointHeldLock -Key $heldKey
            if ($isLast) {
                $removedStream = $null
                if ($heldStreams.TryRemove($heldKey, [ref]$removedStream) -and $removedStream) {
                    $lockObject = $removedStream
                }
                $shouldClose = $true
            }
        }
        else {
            $shouldClose = $true
        }
    }
    finally {
        [System.Threading.Monitor]::Exit($syncRoot)
    }

    if ($shouldClose -and $lockObject) {
        Close-OpenPathEndpointLockObject -LockObject $lockObject
    }
}

function Invoke-OpenPathEndpointLockScope {
    <#
    .SYNOPSIS
        Runs one short action while holding one or more managed locks.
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
        [ValidateSet('NativeHostEnsure', 'AgentUpdate', 'UpdateCycle', 'AppControl', 'AcrylicWrite', 'PolicyState', 'AcrylicRestart', 'LocalGpo', 'VmInternet', 'DecommissionRunner')]
        [string[]]$Lock,

        [ValidateRange(0, 600000)]
        [int]$TimeoutMilliseconds = 0,

        [scriptblock]$Recheck = $null,

        [Parameter(Mandatory = $true)]
        [scriptblock]$Action,

        [hashtable]$Name = @{},

        # Named LockRoot (not OpenPathRoot) so caller -Action/-Recheck scriptblocks
        # keep seeing their own dynamically scoped $OpenPathRoot variable.
        [string]$LockRoot = ''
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
            $handle = Enter-OpenPathEndpointLock -Lock $lockName -TimeoutMilliseconds $TimeoutMilliseconds -Name $overrideName -OpenPathRoot $LockRoot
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
