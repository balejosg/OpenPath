# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Recovers the Windows agent from an interrupted self-update.
.DESCRIPTION
    Runs before every scheduled task and before the operator CLI loads the
    agent. It reads data\agent-update\update-journal.json using only built-in
    cmdlets, so a tree whose modules no longer load can still be repaired.
    Without a journal, a preserved journal or an unfinished run intent it exits
    immediately. A live updater holds the update lock; in that case this script
    leaves the update alone.

    A valid journal is authoritative. A committed journal, or a journal with a
    committed.marker for the same run, is left for the updater because
    finalization needs the modules. Any other valid phase is rolled back from
    this run's backups: files already at the recorded pre-update hash are left
    alone, other files are restored only when the backup matches that hash, and
    files that were new are removed. Every restore is a flushed temp sibling
    followed by a rename, so a second power cut cannot zero an installed file.

    When the journal is missing or unusable, the newest valid
    backups\run-*\journal-intent.json is used instead. With a marker it is
    promoted to a committed journal; without one it is rolled back, and a run
    that had not replaced anything is cleaned up without a DEGRADED report.
    When nothing local is valid the script quarantines the unusable bytes,
    writes a blocked recovery-state.json and does not let the watchdog integrity
    restore resume. The updater repairs a blocked tree by converging on the
    published manifest. A pending health report is left for the watchdog.

    A blocked state returns without hashing anything. A retrying state returns
    for 30 seconds after the first incomplete rollback and for five minutes
    after the second. Three incomplete rollbacks also set blocked. A swap or
    restore retries only a Windows sharing or lock violation
    for a few seconds; a definitive failure logs the relative path, exception
    type and HResult and records them in recovery-state.json.
#>

[CmdletBinding()]
param(
    [string]$OpenPathRoot = ''
)

$ErrorActionPreference = 'Stop'

# BEGIN GENERATED: EndpointLocks core. Source: lib/internal/EndpointLocks.ps1. Run: npm run windows:recovery-core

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

# END GENERATED: EndpointLocks core
# BEGIN GENERATED: AgentUpdate.Transaction core. Source: lib/internal/AgentUpdate.Transaction.ps1. Run: npm run windows:recovery-core

# Agent update transaction core: paths, durable file primitives, journal reader,
# recovery state and rollback/quarantine rules. Dependency-free: only built-in
# cmdlets, .NET types and functions defined here. It never calls
# Write-OpenPathLog, dot-sources or imports modules, and has no top-level exit.
#
# The standalone recovery script carries a generated byte-identical copy of this
# file. Load it with dot-source in Common.psm1 and Watchdog.Runtime.ps1.

function Get-OpenPathAgentUpdateRoot {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Join-Path $OpenPathRoot 'data') 'agent-update')
}

function Get-OpenPathAgentUpdateJournalPath {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'update-journal.json')
}

function Get-OpenPathAgentUpdateFailureRecordPath {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'failed-update.json')
}

function Get-OpenPathAgentUpdateTimeoutStatePath {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'timeout-state.json')
}

function Get-OpenPathAgentUpdateRecoveryReportPath {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'recovery-report.json')
}

function Get-OpenPathAgentUpdateSupersededJournalPath {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'superseded-update-journal.json')
}

function Get-OpenPathAgentUpdateRecoveryStatePath {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'recovery-state.json')
}

function Get-OpenPathAgentUpdateJournalIntentPath {
    param([Parameter(Mandatory = $true)][string]$BackupRoot)

    return (Join-Path $BackupRoot 'journal-intent.json')
}

function Get-OpenPathAgentUpdateCommittedMarkerPath {
    param([Parameter(Mandatory = $true)][string]$BackupRoot)

    return (Join-Path $BackupRoot 'committed.marker')
}

function Get-OpenPathAgentUpdateJournalRunId {
    param([AllowNull()][object]$Journal)

    if (-not $Journal) {
        return ''
    }

    if ($Journal.PSObject.Properties['runId'] -and -not [string]::IsNullOrWhiteSpace([string]$Journal.runId)) {
        return [string]$Journal.runId
    }

    $backupRoot = [string]$Journal.backupRoot
    if (-not [string]::IsNullOrWhiteSpace($backupRoot)) {
        return (Split-Path -Path $backupRoot.TrimEnd([char[]]@('\', '/')) -Leaf)
    }

    return ''
}

function Write-OpenPathAgentUpdateCommittedMarker {
    param(
        [Parameter(Mandatory = $true)][string]$BackupRoot,
        [Parameter(Mandatory = $true)][string]$RunId,
        [string]$TargetVersion = '',
        [string]$TargetBuild = ''
    )

    $marker = [PSCustomObject]@{
        schemaVersion = 1
        runId         = $RunId
        targetVersion = $TargetVersion
        targetBuild   = $TargetBuild
        committedAt   = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    }
    $markerPath = Get-OpenPathAgentUpdateCommittedMarkerPath -BackupRoot $BackupRoot
    Write-OpenPathAgentUpdateJsonFile -Path $markerPath -Object $marker
    return $markerPath
}

function Read-OpenPathAgentUpdateCommittedMarker {
    param(
        [Parameter(Mandatory = $true)][string]$MarkerPath,
        [Parameter(Mandatory = $true)][string]$RunId
    )

    if (-not (Test-Path -LiteralPath $MarkerPath -PathType Leaf)) {
        return $null
    }

    try {
        $marker = Get-Content -LiteralPath $MarkerPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $schemaVersion = 0
        [void][int]::TryParse([string]$marker.schemaVersion, [ref]$schemaVersion)
        if ($schemaVersion -ne 1) {
            return $null
        }
        if ([string]::IsNullOrWhiteSpace($RunId) -or
            -not [string]::Equals([string]$marker.runId, $RunId, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }
        return $marker
    }
    catch {
        return $null
    }
}

function Test-OpenPathAgentUpdateCommitEvidence {
    param(
        [AllowNull()][object]$Journal,
        [string]$BackupRoot = ''
    )

    if ($Journal -and [string]$Journal.phase -eq 'committed') {
        return $true
    }

    $resolvedBackupRoot = if (-not [string]::IsNullOrWhiteSpace($BackupRoot)) {
        $BackupRoot
    }
    elseif ($Journal) {
        [string]$Journal.backupRoot
    }
    else {
        ''
    }
    if ([string]::IsNullOrWhiteSpace($resolvedBackupRoot)) {
        return $false
    }

    $runId = if ($Journal) { Get-OpenPathAgentUpdateJournalRunId -Journal $Journal } else { Split-Path -Path $resolvedBackupRoot.TrimEnd([char[]]@('\', '/')) -Leaf }
    if ([string]::IsNullOrWhiteSpace($runId)) {
        return $false
    }

    $markerPath = Get-OpenPathAgentUpdateCommittedMarkerPath -BackupRoot $resolvedBackupRoot
    return ($null -ne (Read-OpenPathAgentUpdateCommittedMarker -MarkerPath $markerPath -RunId $runId))
}

function Copy-OpenPathAgentUpdateFileDurable {
    <#
    .SYNOPSIS
        Copies a file once, flushes it to disk and returns the SHA-256 of the bytes written
    .DESCRIPTION
        Reads the source and writes the destination in the same pass, feeding the
        incremental SHA-256 with exactly the bytes written. Flush($true) makes the
        data durable before the caller gives the destination a visible name. The
        destination is not replaced atomically by this helper; callers write to a
        temp sibling or a backup path they own.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [int]$BufferSize = 1048576
    )

    if ($BufferSize -lt 1) {
        $BufferSize = 1048576
    }

    $destinationDirectory = Split-Path -Path $DestinationPath -Parent
    if ($destinationDirectory -and -not (Test-Path -LiteralPath $destinationDirectory)) {
        New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $inputStream = $null
    $outputStream = $null
    try {
        $inputStream = [System.IO.File]::OpenRead($SourcePath)
        $outputStream = [System.IO.File]::Create($DestinationPath)
        $buffer = New-Object byte[] $BufferSize
        while (($read = $inputStream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
            $outputStream.Write($buffer, 0, $read)
        }
        $empty = New-Object byte[] 0
        [void]$sha.TransformFinalBlock($empty, 0, 0)
        $outputStream.Flush($true)
        $hashBytes = $sha.Hash
    }
    finally {
        if ($outputStream) {
            $outputStream.Dispose()
            $outputStream = $null
        }
        if ($inputStream) {
            $inputStream.Dispose()
            $inputStream = $null
        }
        $sha.Dispose()
    }

    return (($hashBytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Get-OpenPathAgentUpdateFileHash {
    <#
    .SYNOPSIS
        Returns the lowercase SHA-256 of a file without the Get-FileHash wrapper
    .DESCRIPTION
        Get-FileHash converts a locked-file IOException into a
        WriteErrorException with HResult 0x80131501 and no inner exception, so
        the retry rule cannot see the real sharing violation. This helper opens
        the file directly, letting the IOException and its HResult surface.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        $buffer = New-Object byte[] 1048576
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            [void]$sha.TransformBlock($buffer, 0, $read, $buffer, 0)
        }
        $empty = New-Object byte[] 0
        [void]$sha.TransformFinalBlock($empty, 0, 0)
        $hashBytes = $sha.Hash
    }
    finally {
        if ($stream) {
            $stream.Dispose()
            $stream = $null
        }
        $sha.Dispose()
    }

    return (($hashBytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function Test-OpenPathAgentUpdateSharingViolation {
    <#
    .SYNOPSIS
        Tests whether an error is a Windows sharing or lock violation
    .DESCRIPTION
        Only ERROR_SHARING_VIOLATION (0x80070020) and ERROR_LOCK_VIOLATION
        (0x80070021) are transient. The check uses HResult and never the
        localized message text. Method invocation wrappers are unwrapped
        because a .NET call from PowerShell surfaces the IOException as an
        inner exception.
    #>
    param([Parameter(Mandatory = $true)][object]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($exception) {
        if ($exception -is [System.IO.IOException]) {
            $hresult = [long]$exception.HResult -band 0xFFFFFFFFL
            if ($hresult -eq 0x80070020L -or $hresult -eq 0x80070021L) {
                return $true
            }
        }
        $exception = $exception.InnerException
    }

    return $false
}

function Get-OpenPathAgentUpdateExceptionDetail {
    <#
    .SYNOPSIS
        Returns the type, HResult and message of the exception that failed an operation
    #>
    param([Parameter(Mandatory = $true)][object]$ErrorRecord)

    $exception = $ErrorRecord.Exception
    while ($exception -and $exception.InnerException -and
        ($exception -is [System.Management.Automation.MethodInvocationException] -or
         $exception -is [System.Reflection.TargetInvocationException])) {
        $exception = $exception.InnerException
    }

    if (-not $exception) {
        return [PSCustomObject]@{
            ExceptionType = ''
            HResult       = '0x00000000'
            Message       = [string]$ErrorRecord
        }
    }

    $hresult = [long]$exception.HResult -band 0xFFFFFFFFL
    return [PSCustomObject]@{
        ExceptionType = $exception.GetType().FullName
        HResult       = ('0x{0:X8}' -f $hresult)
        Message       = [string]$exception.Message
    }
}

function Invoke-OpenPathAgentUpdateFileOperationWithRetry {
    <#
    .SYNOPSIS
        Runs one file operation, retrying only a transient sharing or lock violation
    .DESCRIPTION
        Four retries at one-second intervals cover the short holds an antivirus
        scanner, indexer or browser can put on an installed file. The worst case
        adds four seconds per locked file, well inside the three-minute P3
        bound. Every other error is rethrown on the first attempt so a damaged
        file or record is never hidden.
    #>
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Operation,
        [int]$MaxAttempts = 5,
        [int]$DelayMilliseconds = 1000
    )

    if ($MaxAttempts -lt 1) {
        $MaxAttempts = 1
    }
    if ($DelayMilliseconds -lt 0) {
        $DelayMilliseconds = 0
    }

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            return (& $Operation)
        }
        catch {
            $errorRecord = $_
            if ($attempt -ge $MaxAttempts -or -not (Test-OpenPathAgentUpdateSharingViolation -ErrorRecord $errorRecord)) {
                throw
            }
            Start-Sleep -Milliseconds $DelayMilliseconds
        }
    }
}

function Invoke-OpenPathAgentUpdateFileReplace {
    param(
        [Parameter(Mandatory = $true)][string]$TempPath,
        [Parameter(Mandatory = $true)][string]$DestinationPath,
        [Parameter(Mandatory = $true)][string]$BackupPath
    )

    [System.IO.File]::Replace($TempPath, $DestinationPath, $BackupPath, $true)
}

function Move-OpenPathAgentUpdateFileDurable {
    param(
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation {
        [System.IO.File]::Move($SourcePath, $DestinationPath)
    }
}

function Move-OpenPathAgentUpdateFileIntoPlace {
    <#
    .SYNOPSIS
        Atomically swaps an already flushed temp sibling into its destination
    .DESCRIPTION
        File.Replace is one metadata operation for an existing destination and
        File.Move is one for a new one. Both are used instead of Move-Item -Force,
        whose Windows PowerShell 5.1 implementation is not guaranteed to be a
        single rename. A transient sharing or lock violation is retried for a
        few seconds; any other failure is immediate.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$TempPath,
        [Parameter(Mandatory = $true)][string]$DestinationPath
    )

    $backupPath = "$TempPath.bak"
    try {
        if ([System.IO.File]::Exists($DestinationPath)) {
            Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation {
                Invoke-OpenPathAgentUpdateFileReplace `
                    -TempPath $TempPath `
                    -DestinationPath $DestinationPath `
                    -BackupPath $backupPath
            }
        }
        else {
            Move-OpenPathAgentUpdateFileDurable -SourcePath $TempPath -DestinationPath $DestinationPath
        }
    }
    finally {
        if ([System.IO.File]::Exists($TempPath)) {
            try { [System.IO.File]::Delete($TempPath) } catch {}
        }
        if ([System.IO.File]::Exists($backupPath)) {
            try { [System.IO.File]::Delete($backupPath) } catch {}
        }
    }
}

function Write-OpenPathAgentUpdateJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$Object
    )

    $directory = Split-Path $Path -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $temporaryPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $backupPath = "$Path.$([guid]::NewGuid().ToString('N')).bak"
    $json = $Object | ConvertTo-Json -Depth 10
    $encoding = [System.Text.UTF8Encoding]::new($false)
    $bytes = $encoding.GetBytes($json)
    $fileStream = $null
    try {
        $fileStream = [System.IO.File]::Create($temporaryPath)
        $fileStream.Write($bytes, 0, $bytes.Length)
        $fileStream.Flush($true)
    }
    finally {
        if ($fileStream) {
            $fileStream.Dispose()
            $fileStream = $null
        }
    }
    try {
        Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation {
            if ([System.IO.File]::Exists($Path)) {
                Invoke-OpenPathAgentUpdateFileReplace -TempPath $temporaryPath -DestinationPath $Path -BackupPath $backupPath
            }
            else {
                [System.IO.File]::Move($temporaryPath, $Path)
            }
        } | Out-Null
    }
    finally {
        if ([System.IO.File]::Exists($temporaryPath)) {
            try { [System.IO.File]::Delete($temporaryPath) } catch {}
        }
        if ([System.IO.File]::Exists($backupPath)) {
            try { [System.IO.File]::Delete($backupPath) } catch {}
        }
    }
}

function Write-OpenPathAgentUpdateJournal {
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [Parameter(Mandatory = $true)][object]$Journal
    )

    $journalPath = Get-OpenPathAgentUpdateJournalPath -OpenPathRoot $OpenPathRoot
    Write-OpenPathAgentUpdateJsonFile -Path $journalPath -Object $Journal
    return $journalPath
}

function Update-OpenPathAgentUpdateJournalPhase {
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [Parameter(Mandatory = $true)][object]$Journal,
        [Parameter(Mandatory = $true)][ValidateSet('replacing', 'validating', 'committed')][string]$Phase
    )

    $Journal.phase = $Phase
    $Journal.updatedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    Write-OpenPathAgentUpdateJournal -OpenPathRoot $OpenPathRoot -Journal $Journal | Out-Null
}

function Remove-OpenPathAgentUpdateJournal {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $journalPath = Get-OpenPathAgentUpdateJournalPath -OpenPathRoot $OpenPathRoot
    if (Test-Path -LiteralPath $journalPath) {
        Remove-Item -LiteralPath $journalPath -Force -ErrorAction Stop
    }
}

function Restore-OpenPathAgentUpdateJournalBackups {
    <#
    .SYNOPSIS
        Rolls back every file named by an update journal
    .DESCRIPTION
        One restore rule, shared with the standalone recovery script: leave a
        file whose current hash is the recorded pre-update hash; otherwise
        restore the backup only if the backup itself matches that hash. A file
        that did not exist before is removed. Rollback is complete only when
        every entry ends in a verified state.
    #>
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [Parameter(Mandatory = $true)][object]$Journal
    )

    $complete = $true
    $changed = 0
    $errors = New-Object System.Collections.ArrayList
    $failures = New-Object System.Collections.ArrayList
    $updateRoot = Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot
    $allowedBackupRoot = [System.IO.Path]::GetFullPath((Get-OpenPathAgentUpdateBackupsRoot -OpenPathRoot $OpenPathRoot))
    $allowedBackupPrefix = $allowedBackupRoot.TrimEnd([char[]]@('\', '/')) + [System.IO.Path]::DirectorySeparatorChar
    $backupRoot = [string]$Journal.backupRoot
    $runId = Get-OpenPathAgentUpdateJournalRunId -Journal $Journal
    if ([string]::IsNullOrWhiteSpace($runId)) {
        $runId = 'rollback'
    }

    if ([string]::IsNullOrWhiteSpace($backupRoot)) {
        return [PSCustomObject]@{ Complete = $false; Errors = @('Journal has no backup root'); Changed = 0; Failures = @() }
    }

    try {
        $resolvedBackupRoot = [System.IO.Path]::GetFullPath($backupRoot)
    }
    catch {
        return [PSCustomObject]@{ Complete = $false; Errors = @("Backup root is not a valid path: $backupRoot"); Changed = 0; Failures = @() }
    }

    if (-not $resolvedBackupRoot.StartsWith($allowedBackupPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        return [PSCustomObject]@{ Complete = $false; Errors = @("Backup root is outside the update directory: $backupRoot"); Changed = 0; Failures = @() }
    }

    foreach ($entry in @($Journal.files)) {
        $relativePath = [string]$entry.relativePath
        if (-not (Test-OpenPathAgentUpdateRelativePath -RelativePath $relativePath)) {
            [void]$errors.Add("Unsafe journal path: $relativePath")
            $complete = $false
            continue
        }

        $nativePath = ConvertTo-OpenPathAgentUpdateNativePath -RelativePath $relativePath
        $destinationPath = Join-Path $OpenPathRoot $nativePath
        $backupPath = Join-Path $resolvedBackupRoot $nativePath

        try {
            if ([bool]$entry.existedBefore) {
                $previousHash = [string]$entry.previousSha256
                if ($previousHash -notmatch '^[0-9a-fA-F]{64}$') {
                    [void]$errors.Add("Journal entry has no pre-update hash: $relativePath")
                    $complete = $false
                    continue
                }

                $destinationIsFile = Test-Path -LiteralPath $destinationPath -PathType Leaf
                if ($destinationIsFile) {
                    $currentHash = Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation {
                        Get-OpenPathAgentUpdateFileHash -Path $destinationPath
                    }
                    if ([string]::Equals($currentHash, $previousHash, [System.StringComparison]::OrdinalIgnoreCase)) {
                        continue
                    }
                }

                if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
                    [void]$errors.Add("Missing file and backup: $relativePath")
                    $complete = $false
                    continue
                }

                $backupHash = Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation {
                    Get-OpenPathAgentUpdateFileHash -Path $backupPath
                }
                if (-not [string]::Equals($backupHash, $previousHash, [System.StringComparison]::OrdinalIgnoreCase)) {
                    [void]$errors.Add("Backup hash does not match the recorded pre-update hash: $relativePath")
                    $complete = $false
                    continue
                }

                $destinationDirectory = Split-Path $destinationPath -Parent
                if (-not (Test-Path -LiteralPath $destinationDirectory)) {
                    New-Item -ItemType Directory -Path $destinationDirectory -Force | Out-Null
                }
                $tempPath = "$destinationPath.openpath-update-$runId.tmp"
                try {
                    $copiedHash = Copy-OpenPathAgentUpdateFileDurable `
                        -SourcePath $backupPath `
                        -DestinationPath $tempPath
                    if (-not [string]::Equals($copiedHash, $previousHash, [System.StringComparison]::OrdinalIgnoreCase)) {
                        [void]$errors.Add("Restored file does not match the recorded pre-update hash: $relativePath")
                        $complete = $false
                        continue
                    }
                    Move-OpenPathAgentUpdateFileIntoPlace -TempPath $tempPath -DestinationPath $destinationPath
                    $changed += 1
                }
                finally {
                    if (Test-Path -LiteralPath $tempPath -PathType Leaf) {
                        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
                    }
                }
            }
            else {
                if (Test-Path -LiteralPath $destinationPath) {
                    Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation {
                        Remove-Item -LiteralPath $destinationPath -Force -ErrorAction Stop
                    }
                    $changed += 1
                }
                if (Test-Path -LiteralPath $destinationPath) {
                    [void]$errors.Add("Could not remove new file: $relativePath")
                    $complete = $false
                }
            }
        }
        catch {
            $detail = Get-OpenPathAgentUpdateExceptionDetail -ErrorRecord $_
            $message = "Rollback failed for ${relativePath}: $($detail.ExceptionType) HResult=$($detail.HResult): $($detail.Message)"
            [void]$errors.Add($message)
            [void]$failures.Add([PSCustomObject]@{
                RelativePath  = $relativePath
                ExceptionType = $detail.ExceptionType
                HResult       = $detail.HResult
                Message       = $detail.Message
            })
            $complete = $false
        }

        $tempSibling = "$destinationPath.openpath-update-$runId.tmp"
        if (Test-Path -LiteralPath $tempSibling -PathType Leaf) {
            Remove-Item -LiteralPath $tempSibling -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path -LiteralPath "$tempSibling.bak" -PathType Leaf) {
            Remove-Item -LiteralPath "$tempSibling.bak" -Force -ErrorAction SilentlyContinue
        }
    }

    return [PSCustomObject]@{
        Complete = $complete
        Errors   = @($errors.ToArray())
        Changed  = $changed
        Failures = @($failures.ToArray())
    }
}

function Get-OpenPathAgentUpdateBackupsRoot {
    param([string]$OpenPathRoot = $script:OpenPathRoot)
    return (Join-Path (Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot) 'backups')
}


function Test-OpenPathAgentUpdateRelativePath {
    param([string]$RelativePath)

    if ([string]::IsNullOrWhiteSpace($RelativePath)) {
        return $false
    }
    if ([System.IO.Path]::IsPathRooted($RelativePath)) {
        return $false
    }
    if ($RelativePath.Contains('..')) {
        return $false
    }

    return $true
}

function ConvertTo-OpenPathAgentUpdateNativePath {
    param([string]$RelativePath)

    return (($RelativePath -replace '/', [System.IO.Path]::DirectorySeparatorChar) -replace '\\', [System.IO.Path]::DirectorySeparatorChar)
}

function Read-OpenPathAgentUpdateJournal {
    <#
    .SYNOPSIS
        Reads an update journal without ever throwing
    .DESCRIPTION
        Present is true when the path exists. Readable is true when it parses as
        JSON; SchemaSupported is true when schemaVersion parses to 2 (a numeric
        string "2" is accepted). Journal is null when not readable.
    #>
    param([Parameter(Mandatory = $true)][string]$Path)

    $result = [PSCustomObject]@{
        Present         = $false
        Readable        = $false
        SchemaSupported = $false
        Journal         = $null
        Phase           = ''
        ReasonCode      = ''
        Detail          = ''
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $result
    }
    $result.Present = $true

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace([string]$raw)) {
            throw 'The update journal is empty'
        }
        $journal = $raw | ConvertFrom-Json -ErrorAction Stop
        if (-not $journal) {
            throw 'The update journal is empty'
        }
    }
    catch {
        $result.ReasonCode = 'self_update_recovery_journal_unreadable'
        $result.Detail = "The update journal could not be parsed: $_"
        return $result
    }

    $result.Readable = $true
    $result.Journal = $journal
    if ($journal.PSObject.Properties['phase']) {
        $result.Phase = [string]$journal.phase
    }
    $schemaVersion = 0
    [void][int]::TryParse([string]$journal.schemaVersion, [ref]$schemaVersion)
    if ($schemaVersion -ne 2) {
        $result.ReasonCode = 'self_update_recovery_journal_schema_unsupported'
        $result.Detail = ("The update journal has unsupported schemaVersion '{0}'" -f $journal.schemaVersion)
        return $result
    }
    $result.SchemaSupported = $true
    return $result
}


function Format-OpenPathAgentUpdateReasonCode {
    param(
        [AllowNull()][string]$Candidate,
        [string]$Fallback = 'self_update_failed'
    )

    $candidate = [string]$Candidate
    $candidate = ($candidate -replace '[^a-zA-Z0-9_]+', '_').ToLowerInvariant()
    while ($candidate.Contains('__')) {
        $candidate = $candidate.Replace('__', '_')
    }
    $candidate = $candidate.Trim('_')
    if ($candidate.Length -gt 64) {
        $candidate = $candidate.Substring(0, 64).TrimEnd('_')
    }
    if ($candidate -notmatch '^[a-z][a-z0-9_]{2,63}$') {
        return $Fallback
    }
    return $candidate
}

function ConvertTo-OpenPathAgentUpdateRecoveryReasonCode {
    param(
        [Parameter(Mandatory = $true)][string]$Prefix,
        [string]$Version,
        [string]$Build
    )

    $candidate = ("{0}_{1}_{2}" -f $Prefix, $Version, $Build)
    return (Format-OpenPathAgentUpdateReasonCode -Candidate $candidate -Fallback 'self_update_recovery_failed')
}


function Move-OpenPathAgentUpdateJournalToQuarantine {
    <#
    .SYNOPSIS
        Moves an unusable journal out of the way and writes the recovery report
    #>
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [Parameter(Mandatory = $true)][string]$SourcePath,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [string]$Version = '',
        [string]$Build = '',
        [string]$Detail = ''
    )

    $result = [PSCustomObject]@{ Quarantined = $false; QuarantinePath = ''; Error = '' }
    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        return $result
    }

    $updateRoot = Get-OpenPathAgentUpdateRoot -OpenPathRoot $OpenPathRoot
    $timestamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ', [Globalization.CultureInfo]::InvariantCulture)
    $quarantinePath = Join-Path $updateRoot ("update-journal.quarantine-{0}-{1}.json" -f $timestamp, [guid]::NewGuid().ToString('N'))
    try {
        Move-OpenPathAgentUpdateFileDurable -SourcePath $SourcePath -DestinationPath $quarantinePath
        $result.Quarantined = $true
        $result.QuarantinePath = $quarantinePath
    }
    catch {
        $result.Error = "Could not move the unusable update journal to quarantine: $_"
        return $result
    }

    try {
        $quarantined = @(
            Get-ChildItem -LiteralPath $updateRoot -Filter 'update-journal.quarantine-*.json' -File -ErrorAction SilentlyContinue |
                Sort-Object -Property LastWriteTimeUtc -Descending
        )
        if ($quarantined.Count -gt 3) {
            $quarantined | Select-Object -Skip 3 | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }

    try {
        $report = [PSCustomObject]@{
            schemaVersion = 1
            status        = 'DEGRADED'
            reasonCode    = $ReasonCode
            actions       = $ReasonCode
            version       = $Version
            build         = $Build
            message       = $Detail
            recordedAt    = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }
        Write-OpenPathAgentUpdateJsonFile -Path (Get-OpenPathAgentUpdateRecoveryReportPath -OpenPathRoot $OpenPathRoot) -Object $report
    }
    catch {
        $result.Error = "Could not write the recovery report: $_"
    }
    return $result
}


function Restore-OpenPathAgentUpdateSupersededJournal {
    <#
    .SYNOPSIS
        Puts the superseded journal back in the journal place, or quarantines it
    #>
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $result = [PSCustomObject]@{ Present = $false; Moved = $false; Quarantined = $false; Error = '' }
    $supersededPath = Get-OpenPathAgentUpdateSupersededJournalPath -OpenPathRoot $OpenPathRoot
    if (-not (Test-Path -LiteralPath $supersededPath -PathType Leaf)) {
        return $result
    }
    $result.Present = $true

    $read = Read-OpenPathAgentUpdateJournal -Path $supersededPath
    if (-not $read.Readable -or -not $read.SchemaSupported) {
        $reasonCode = if ($read.ReasonCode) { $read.ReasonCode } else { 'self_update_recovery_journal_schema_unsupported' }
        $quarantine = Move-OpenPathAgentUpdateJournalToQuarantine `
            -OpenPathRoot $OpenPathRoot `
            -SourcePath $supersededPath `
            -ReasonCode $reasonCode `
            -Detail $read.Detail
        $result.Quarantined = [bool]$quarantine.Quarantined
        if ($quarantine.Error) {
            $result.Error = $quarantine.Error
        }
        return $result
    }

    $journalPath = Get-OpenPathAgentUpdateJournalPath -OpenPathRoot $OpenPathRoot
    try {
        if (Test-Path -LiteralPath $journalPath -PathType Leaf) {
            [System.IO.File]::Replace($supersededPath, $journalPath, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($supersededPath, $journalPath)
        }
        $result.Moved = $true
    }
    catch {
        if ((Test-Path -LiteralPath $journalPath -PathType Leaf) -and -not (Test-Path -LiteralPath $supersededPath -PathType Leaf)) {
            $result.Moved = $true
        }
        else {
            $result.Error = "Could not put the superseded update journal back: $_"
        }
    }
    return $result
}


function Complete-OpenPathAgentUpdateRollback {
    <#
    .SYNOPSIS
        Restores the superseded journal or removes the rolled-back journal
    #>
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $journalPath = Get-OpenPathAgentUpdateJournalPath -OpenPathRoot $OpenPathRoot
    $superseded = Restore-OpenPathAgentUpdateSupersededJournal -OpenPathRoot $OpenPathRoot
    if ($superseded.Moved) {
        return [PSCustomObject]@{ Outcome = 'superseded-restored'; JournalRemovalError = ''; Error = '' }
    }
    if ($superseded.Quarantined) {
        try {
            if (Test-Path -LiteralPath $journalPath -PathType Leaf) {
                Remove-Item -LiteralPath $journalPath -Force -ErrorAction Stop
            }
            return [PSCustomObject]@{ Outcome = 'superseded-quarantined'; JournalRemovalError = ''; Error = $superseded.Error }
        }
        catch {
            return [PSCustomObject]@{ Outcome = 'superseded-quarantined'; JournalRemovalError = [string]$_; Error = $superseded.Error }
        }
    }
    if ($superseded.Error) {
        return [PSCustomObject]@{ Outcome = 'superseded-restore-failed'; JournalRemovalError = ''; Error = $superseded.Error }
    }
    try {
        if (Test-Path -LiteralPath $journalPath -PathType Leaf) {
            Remove-Item -LiteralPath $journalPath -Force -ErrorAction Stop
        }
        return [PSCustomObject]@{ Outcome = 'journal-removed'; JournalRemovalError = ''; Error = '' }
    }
    catch {
        return [PSCustomObject]@{ Outcome = 'journal-removed'; JournalRemovalError = [string]$_; Error = '' }
    }
}


function Read-OpenPathAgentUpdateRecoveryState {
    <#
    .SYNOPSIS
        Reads recovery-state.json, treating an unreadable file as blocked
    #>
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $statePath = Get-OpenPathAgentUpdateRecoveryStatePath -OpenPathRoot $OpenPathRoot
    if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
        return $null
    }

    try {
        $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        $schemaVersion = 0
        [void][int]::TryParse([string]$state.schemaVersion, [ref]$schemaVersion)
        if ($schemaVersion -ne 1 -or [string]$state.state -notin @('retrying', 'blocked')) {
            throw 'unsupported recovery state'
        }
        return $state
    }
    catch {
        return [PSCustomObject]@{
            schemaVersion  = 1
            state          = 'blocked'
            reasonCode     = 'self_update_recovery_state_unreadable'
            attempts       = 0
            firstSeenAt    = ''
            lastAttemptAt  = ''
            repairAttempts = 0
            lastRepairAt   = ''
            runId          = ''
            Unreadable     = $true
        }
    }
}

function Register-OpenPathAgentUpdateRepairAttempt {
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [AllowNull()][object]$State
    )

    $attempts = 0
    $firstSeenAt = ''
    $reasonCode = 'self_update_recovery_blocked'
    $runId = ''
    if ($State) {
        if ($State.PSObject.Properties['repairAttempts']) {
            try { $attempts = [int]$State.repairAttempts } catch { $attempts = 0 }
        }
        if ($State.PSObject.Properties['firstSeenAt']) {
            $firstSeenAt = [string]$State.firstSeenAt
        }
        if ($State.PSObject.Properties['reasonCode'] -and -not [string]::IsNullOrWhiteSpace([string]$State.reasonCode)) {
            $reasonCode = [string]$State.reasonCode
        }
        if ($State.PSObject.Properties['runId']) {
            $runId = [string]$State.runId
        }
    }

    $now = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    if ([string]::IsNullOrWhiteSpace($firstSeenAt)) {
        $firstSeenAt = $now
    }
    $record = [PSCustomObject]@{
        schemaVersion  = 1
        state          = 'blocked'
        reasonCode     = $reasonCode
        attempts       = 0
        firstSeenAt    = $firstSeenAt
        lastAttemptAt  = $now
        repairAttempts = ($attempts + 1)
        lastRepairAt   = $now
        runId          = $runId
    }
    if ($State -and $State.PSObject.Properties['attempts']) {
        try { $record.attempts = [int]$State.attempts } catch { }
    }
    Write-OpenPathAgentUpdateJsonFile `
        -Path (Get-OpenPathAgentUpdateRecoveryStatePath -OpenPathRoot $OpenPathRoot) `
        -Object $record
    return $record
}

function Remove-OpenPathAgentUpdateRecoveryState {
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $statePath = Get-OpenPathAgentUpdateRecoveryStatePath -OpenPathRoot $OpenPathRoot
    if (Test-Path -LiteralPath $statePath -PathType Leaf) {
        Remove-Item -LiteralPath $statePath -Force -ErrorAction Stop
    }
}

function Test-OpenPathAgentUpdateFinalizationRetryDue {
    param(
        [AllowNull()][object]$Journal,
        [Parameter(Mandatory = $true)][string]$JournalPath,
        [DateTimeOffset]$Now = [DateTimeOffset]::UtcNow,
        [int]$StaleMinutes = 10,
        [int]$LongRetryMinutes = 1440
    )

    if (-not $Journal) {
        return $false
    }
    $attempts = 0
    if ($Journal.PSObject.Properties['finalizationAttempts']) {
        try { $attempts = [int]$Journal.finalizationAttempts } catch { $attempts = 0 }
    }
    $updatedAt = [DateTimeOffset]::MinValue
    $hasUpdatedAt = [DateTimeOffset]::TryParse(
        [string]$Journal.updatedAt,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$updatedAt
    )
    if (-not $hasUpdatedAt) {
        try { $updatedAt = [DateTimeOffset](Get-Item -LiteralPath $JournalPath).LastWriteTimeUtc } catch { $updatedAt = $Now }
    }
    $required = if ($attempts -ge 3) { $LongRetryMinutes } else { $StaleMinutes }
    return (($Now - $updatedAt).TotalMinutes -ge $required)
}


# END GENERATED: AgentUpdate.Transaction core
# A timestamp more than a few seconds ahead cannot come from a normal clock
# read on this machine; it means the wall clock was corrected backwards after
# the attempt was recorded. Treat it as an elapsed wait so recovery does not
# stall until the clock catches up. The tolerance keeps ordinary sub-second
# timestamp rounding and small NTP slew from being mistaken for a clock step.
$script:OpenPathRecoveryClockSkewToleranceSeconds = 5
$script:UpdateRoot = ''
$script:JournalPath = ''
$script:SupersededJournalPath = ''
$script:RecoveryStatePath = ''
$script:ReportPath = ''
$script:LogPath = ''
$script:BackupsRoot = ''

function Resolve-OpenPathRecoveryRoot {
    param([string]$ExplicitRoot)

    if (-not [string]::IsNullOrWhiteSpace($ExplicitRoot)) {
        return $ExplicitRoot.TrimEnd('\').TrimEnd('/')
    }

    if (-not [string]::IsNullOrWhiteSpace($env:OPENPATH_WINDOWS_ROOT)) {
        return ([string]$env:OPENPATH_WINDOWS_ROOT).TrimEnd('\').TrimEnd('/')
    }

    if (-not [string]::IsNullOrWhiteSpace($env:OPENPATH_ROOT)) {
        return ([string]$env:OPENPATH_ROOT).TrimEnd('\').TrimEnd('/')
    }

    return (Split-Path $PSScriptRoot -Parent)
}

function Write-OpenPathRecoveryLog {
    param([string]$Message)

    try {
        $logDirectory = Join-Path (Join-Path $script:OpenPathRoot 'data') 'logs'
        if (-not (Test-Path -LiteralPath $logDirectory)) {
            New-Item -ItemType Directory -Path $logDirectory -Force | Out-Null
        }
        $timestamp = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        $line = "[{0}] Self-update recovery: {1}{2}" -f $timestamp, $Message, [Environment]::NewLine
        $encoding = [System.Text.UTF8Encoding]::new($false)
        $bytes = $encoding.GetBytes($line)
        $stream = [System.IO.File]::Open(
            $script:LogPath,
            [System.IO.FileMode]::Append,
            [System.IO.FileAccess]::Write,
            [System.IO.FileShare]::ReadWrite
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        }
        finally {
            $stream.Dispose()
        }
    }
    catch {
        # Logging must never block recovery.
    }
}

function ConvertTo-OpenPathRecoveryDateTimeOffset {
    param([object]$Value)

    if ($Value -is [DateTimeOffset]) {
        return [DateTimeOffset]$Value
    }
    if ($Value -is [DateTime]) {
        return [DateTimeOffset]$Value
    }

    $parsed = [DateTimeOffset]::MinValue
    $ok = [DateTimeOffset]::TryParse(
        [string]$Value,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::RoundtripKind,
        [ref]$parsed
    )
    if ($ok) {
        return $parsed
    }

    return [DateTimeOffset]::MinValue
}

function Get-OpenPathRecoveryRetryDelaySeconds {
    param([int]$Attempts)

    if ($Attempts -le 1) {
        return 30
    }
    if ($Attempts -eq 2) {
        return 300
    }

    return 0
}

function Test-OpenPathRecoveryJournalRecord {
    param([AllowNull()][object]$Record)

    $result = [PSCustomObject]@{
        Valid      = $false
        ReasonCode = 'self_update_recovery_journal_unreadable'
        Detail     = 'The update journal could not be parsed'
    }

    if (-not $Record) {
        return $result
    }

    $schemaVersion = 0
    [void][int]::TryParse([string]$Record.schemaVersion, [ref]$schemaVersion)
    if ($schemaVersion -ne 2) {
        $result.ReasonCode = 'self_update_recovery_journal_schema_unsupported'
        $result.Detail = ("The update journal has unsupported schemaVersion '{0}'" -f $Record.schemaVersion)
        return $result
    }

    $phase = [string]$Record.phase
    if ($phase -notin @('replacing', 'validating', 'committed')) {
        $result.ReasonCode = 'self_update_recovery_journal_unreadable'
        $result.Detail = ("The update journal has an unknown phase '{0}'" -f $phase)
        return $result
    }

    $backupRoot = [string]$Record.backupRoot
    if ([string]::IsNullOrWhiteSpace($backupRoot)) {
        $result.Detail = 'The update journal has no backup root'
        return $result
    }

    $allowedBackupRoot = [System.IO.Path]::GetFullPath($script:BackupsRoot)
    $allowedBackupPrefix = $allowedBackupRoot.TrimEnd([char[]]@('\', '/')) + [System.IO.Path]::DirectorySeparatorChar
    try {
        $resolvedBackupRoot = [System.IO.Path]::GetFullPath($backupRoot)
    }
    catch {
        $result.Detail = "The update journal backup root is not a valid path: $backupRoot"
        return $result
    }
    if (-not $resolvedBackupRoot.StartsWith($allowedBackupPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
        $result.Detail = "The update journal backup root is outside the update backup directory: $backupRoot"
        return $result
    }

    $entries = @($Record.files)
    foreach ($entry in $entries) {
        if (-not $entry) {
            $result.Detail = 'The update journal has an empty file entry'
            return $result
        }
        $relativePath = [string]$entry.relativePath
        if (-not (Test-OpenPathRecoveryRelativePath -RelativePath $relativePath)) {
            $result.Detail = "The update journal contains an unsafe relative path: $relativePath"
            return $result
        }
        if (-not $entry.PSObject.Properties['existedBefore'] -or $entry.existedBefore -isnot [bool]) {
            $result.Detail = "The update journal entry has no boolean existedBefore: $relativePath"
            return $result
        }
        if ([string]$entry.sha256 -notmatch '^[0-9a-fA-F]{64}$') {
            $result.Detail = "The update journal entry has no valid target hash: $relativePath"
            return $result
        }
        if ([bool]$entry.existedBefore) {
            if ([string]$entry.previousSha256 -notmatch '^[0-9a-fA-F]{64}$') {
                $result.Detail = "The update journal entry has no valid pre-update hash: $relativePath"
                return $result
            }
        }
    }

    $result.Valid = $true
    $result.ReasonCode = ''
    $result.Detail = ''
    return $result
}

function Read-OpenPathRecoveryJsonFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return $null
    }

    try {
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function Get-OpenPathRecoveryRunIntents {
    if (-not (Test-Path -LiteralPath $script:BackupsRoot)) {
        return @()
    }

    $intents = New-Object System.Collections.ArrayList
    foreach ($directory in @(Get-ChildItem -LiteralPath $script:BackupsRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue)) {
        $intentPath = Join-Path $directory.FullName 'journal-intent.json'
        $record = Read-OpenPathRecoveryJsonFile -Path $intentPath
        $validation = Test-OpenPathRecoveryJournalRecord -Record $record
        if (-not $validation.Valid) {
            continue
        }
        $runId = Get-OpenPathRecoveryRunId -Record $record
        if ([string]::IsNullOrWhiteSpace($runId)) {
            $runId = $directory.Name
        }
        [void]$intents.Add([PSCustomObject]@{
            Record     = $record
            RunId      = $runId
            BackupRoot = $directory.FullName
            IntentPath = $intentPath
            CreatedAt  = ConvertTo-OpenPathRecoveryDateTimeOffset -Value $record.createdAt
        })
    }

    return @($intents.ToArray())
}

function Remove-OpenPathRecoveryTempSiblings {
    <#
    .SYNOPSIS
        Removes every update temp sibling under the installed tree
    .DESCRIPTION
        A killed updater can leave a flushed but uninstalled temp sibling next
        to a file that the rollback then finds already at its pre-update hash.
        The per-entry cleanup only knows the current run id, so a completed
        recovery sweeps every matching sibling. No installed name uses these
        patterns and the update lock is held here.
    #>
    foreach ($pattern in @('*.openpath-update-*.tmp', '*.openpath-update-*.bak')) {
        foreach ($leftover in @(Get-ChildItem -LiteralPath $script:OpenPathRoot -Recurse -File -Filter $pattern -ErrorAction SilentlyContinue)) {
            Remove-Item -LiteralPath $leftover.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

function Complete-OpenPathRecoveryRun {
    param(
        [Parameter(Mandatory = $true)][object]$Record,
        [bool]$Changed = $false,
        [bool]$ReportRollback = $true
    )

    $targetVersion = [string]$Record.targetVersion
    $targetBuild = [string]$Record.targetBuild
    $runBackupRoot = [string]$Record.backupRoot
    $runId = Get-OpenPathRecoveryRunId -Record $Record
    if (-not [string]::IsNullOrWhiteSpace($runId)) {
        foreach ($entry in @($Record.files)) {
            $relativePath = [string]$entry.relativePath
            if (-not (Test-OpenPathRecoveryRelativePath -RelativePath $relativePath)) {
                continue
            }
            $nativePath = ConvertTo-OpenPathRecoveryNativePath -RelativePath $relativePath
            $destinationPath = Join-Path $script:OpenPathRoot $nativePath
            $tempSibling = "$destinationPath.openpath-update-$runId.tmp"
            if (Test-Path -LiteralPath $tempSibling -PathType Leaf) {
                Remove-Item -LiteralPath $tempSibling -Force -ErrorAction SilentlyContinue
            }
            if (Test-Path -LiteralPath "$tempSibling.bak" -PathType Leaf) {
                Remove-Item -LiteralPath "$tempSibling.bak" -Force -ErrorAction SilentlyContinue
            }
        }
    }
    Remove-OpenPathRecoveryTempSiblings

    $supersededRestore = Restore-OpenPathRecoverySupersededJournal
    if ($supersededRestore -eq 'failed') {
        $failedReasonCode = ConvertTo-OpenPathRecoveryReasonCode -Prefix 'self_update_recovery_failed' -Version $targetVersion -Build $targetBuild
        Write-OpenPathRecoveryReport `
            -Status 'DEGRADED' `
            -ReasonCode $failedReasonCode `
            -Actions 'self_update_recovery_failed' `
            -Version $targetVersion `
            -Build $targetBuild `
            -Message 'Interrupted update rollback completed but the superseded update journal could not be restored'
        Write-OpenPathRecoveryLog 'Interrupted update rollback completed but the superseded update journal could not be restored; keeping both journals'
        throw 'OpenPath agent update recovery did not complete'
    }

    if ($supersededRestore -eq 'quarantined') {
        Remove-Item -LiteralPath $script:JournalPath -Force -ErrorAction SilentlyContinue
    }
    elseif ($supersededRestore -eq 'missing') {
        Remove-Item -LiteralPath $script:JournalPath -Force -ErrorAction SilentlyContinue
    }
    # A moved superseded journal now occupies the journal place and must not
    # be removed: it records the earlier update's pending finalization.

    if (-not [string]::IsNullOrWhiteSpace($runBackupRoot)) {
        $intentPath = Join-Path $runBackupRoot 'journal-intent.json'
        if (Test-Path -LiteralPath $intentPath -PathType Leaf) {
            Remove-Item -LiteralPath $intentPath -Force -ErrorAction SilentlyContinue
        }
        $markerPath = Join-Path $runBackupRoot 'committed.marker'
        if (Test-Path -LiteralPath $markerPath -PathType Leaf) {
            Remove-Item -LiteralPath $markerPath -Force -ErrorAction SilentlyContinue
        }
        try {
            $resolvedRunRoot = [System.IO.Path]::GetFullPath($runBackupRoot)
            $allowedRoot = [System.IO.Path]::GetFullPath($script:BackupsRoot).TrimEnd([char[]]@('\', '/')) + [System.IO.Path]::DirectorySeparatorChar
            if ($resolvedRunRoot.StartsWith($allowedRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
                (Test-Path -LiteralPath $resolvedRunRoot)) {
                Remove-Item -LiteralPath $resolvedRunRoot -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
        catch {
            Write-OpenPathRecoveryLog "Could not remove the recovered run directory: $_"
        }
    }

    Remove-OpenPathRecoveryState

    if ($ReportRollback -or $Changed) {
        $reasonCode = ConvertTo-OpenPathRecoveryReasonCode -Prefix 'self_update_recovery_rolled_back' -Version $targetVersion -Build $targetBuild
        Write-OpenPathRecoveryReport `
            -Status 'DEGRADED' `
            -ReasonCode $reasonCode `
            -Actions 'self_update_recovery_rolled_back' `
            -Version $targetVersion `
            -Build $targetBuild `
            -Message ("Interrupted update to {0} build {1} was rolled back" -f $targetVersion, $targetBuild)
    }

    Write-OpenPathRecoveryLog "Rolled back interrupted update to $targetVersion build $targetBuild"
}

function Register-OpenPathRecoveryFailure {
    param(
        [Parameter(Mandatory = $true)][object]$Record,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [string]$Detail = '',
        [AllowNull()][object]$Failure = $null
    )

    $existing = Get-OpenPathRecoveryState
    $attempts = 0
    $firstSeenAt = ''
    $repairAttempts = 0
    $lastRepairAt = ''
    $failedPath = ''
    $failedExceptionType = ''
    $failedHResult = ''
    $failedMessage = ''
    if ($existing.Present -and -not $existing.Unreadable -and $existing.State) {
        try { $attempts = [int]$existing.State.attempts } catch { $attempts = 0 }
        $firstSeenAt = [string]$existing.State.firstSeenAt
        try { $repairAttempts = [int]$existing.State.repairAttempts } catch { $repairAttempts = 0 }
        $lastRepairAt = [string]$existing.State.lastRepairAt
        if ($existing.State.PSObject.Properties['lastFailedPath']) {
            $failedPath = [string]$existing.State.lastFailedPath
        }
        if ($existing.State.PSObject.Properties['lastFailedExceptionType']) {
            $failedExceptionType = [string]$existing.State.lastFailedExceptionType
        }
        if ($existing.State.PSObject.Properties['lastFailedHResult']) {
            $failedHResult = [string]$existing.State.lastFailedHResult
        }
        if ($existing.State.PSObject.Properties['lastFailedMessage']) {
            $failedMessage = [string]$existing.State.lastFailedMessage
        }
    }
    if ($Failure) {
        $failedPath = [string]$Failure.RelativePath
        $failedExceptionType = [string]$Failure.ExceptionType
        $failedHResult = [string]$Failure.HResult
        $failedMessage = [string]$Failure.Message
    }
    $attempts += 1
    $state = if ($attempts -ge 3) { 'blocked' } else { 'retrying' }

    $targetVersion = [string]$Record.targetVersion
    $targetBuild = [string]$Record.targetBuild
    Write-OpenPathRecoveryState `
        -State $state `
        -ReasonCode $ReasonCode `
        -Attempts $attempts `
        -FirstSeenAt $firstSeenAt `
        -RunId (Get-OpenPathRecoveryRunId -Record $Record) `
        -RepairAttempts $repairAttempts `
        -LastRepairAt $lastRepairAt `
        -FailedPath $failedPath `
        -FailedExceptionType $failedExceptionType `
        -FailedHResult $failedHResult `
        -FailedMessage $failedMessage | Out-Null

    if ($state -eq 'blocked') {
        Write-OpenPathRecoveryReport `
            -Status 'DEGRADED' `
            -ReasonCode 'self_update_recovery_blocked' `
            -Actions 'self_update_recovery_blocked' `
            -Version $targetVersion `
            -Build $targetBuild `
            -Message ("Recovery reached its attempt bound: {0} {1}" -f $ReasonCode, $Detail)
    }
    else {
        $failedReasonCode = ConvertTo-OpenPathRecoveryReasonCode -Prefix 'self_update_recovery_failed' -Version $targetVersion -Build $targetBuild
        Write-OpenPathRecoveryReport `
            -Status 'DEGRADED' `
            -ReasonCode $failedReasonCode `
            -Actions 'self_update_recovery_failed' `
            -Version $targetVersion `
            -Build $targetBuild `
            -Message ("Recovery attempt {0} did not complete: {1}" -f $attempts, $ReasonCode)
    }
}

function Write-OpenPathRecoveryJsonFile {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][object]$Object)
    Write-OpenPathAgentUpdateJsonFile -Path $Path -Object $Object
}

function Copy-OpenPathRecoveryFileDurable {
    param([Parameter(Mandatory = $true)][string]$SourcePath, [Parameter(Mandatory = $true)][string]$DestinationPath)
    return (Copy-OpenPathAgentUpdateFileDurable -SourcePath $SourcePath -DestinationPath $DestinationPath)
}

function Get-OpenPathRecoveryFileHash {
    param([Parameter(Mandatory = $true)][string]$Path)
    return (Get-OpenPathAgentUpdateFileHash -Path $Path)
}

function Test-OpenPathRecoverySharingViolation {
    param([Parameter(Mandatory = $true)][object]$ErrorRecord)
    return (Test-OpenPathAgentUpdateSharingViolation -ErrorRecord $ErrorRecord)
}

function Get-OpenPathRecoveryExceptionDetail {
    param([Parameter(Mandatory = $true)][object]$ErrorRecord)
    return (Get-OpenPathAgentUpdateExceptionDetail -ErrorRecord $ErrorRecord)
}

function Invoke-OpenPathRecoveryFileOperationWithRetry {
    param([Parameter(Mandatory = $true)][scriptblock]$Operation, [int]$MaxAttempts = 5, [int]$DelayMilliseconds = 1000)
    return (Invoke-OpenPathAgentUpdateFileOperationWithRetry -Operation $Operation -MaxAttempts $MaxAttempts -DelayMilliseconds $DelayMilliseconds)
}

function Invoke-OpenPathRecoveryFileReplace {
    param([Parameter(Mandatory = $true)][string]$TempPath, [Parameter(Mandatory = $true)][string]$DestinationPath, [Parameter(Mandatory = $true)][string]$BackupPath)
    Invoke-OpenPathAgentUpdateFileReplace -TempPath $TempPath -DestinationPath $DestinationPath -BackupPath $BackupPath
}

function Move-OpenPathRecoveryFileDurable {
    param([Parameter(Mandatory = $true)][string]$SourcePath, [Parameter(Mandatory = $true)][string]$DestinationPath)
    Move-OpenPathAgentUpdateFileDurable -SourcePath $SourcePath -DestinationPath $DestinationPath
}

function Move-OpenPathRecoveryFileIntoPlace {
    param([Parameter(Mandatory = $true)][string]$TempPath, [Parameter(Mandatory = $true)][string]$DestinationPath)
    $backupPath = "$TempPath.bak"
    try {
        if ([System.IO.File]::Exists($DestinationPath)) {
            Invoke-OpenPathRecoveryFileOperationWithRetry -Operation {
                Invoke-OpenPathRecoveryFileReplace `
                    -TempPath $TempPath `
                    -DestinationPath $DestinationPath `
                    -BackupPath $backupPath
            }
        }
        else {
            Move-OpenPathRecoveryFileDurable -SourcePath $TempPath -DestinationPath $DestinationPath
        }
    }
    finally {
        if ([System.IO.File]::Exists($TempPath)) {
            try { [System.IO.File]::Delete($TempPath) } catch {}
        }
        if ([System.IO.File]::Exists($backupPath)) {
            try { [System.IO.File]::Delete($backupPath) } catch {}
        }
    }
}

function ConvertTo-OpenPathRecoveryNativePath {
    param([Parameter(Mandatory = $true)][string]$RelativePath)
    return (ConvertTo-OpenPathAgentUpdateNativePath -RelativePath $RelativePath)
}

function Test-OpenPathRecoveryRelativePath {
    param([Parameter(Mandatory = $true)][string]$RelativePath)
    return (Test-OpenPathAgentUpdateRelativePath -RelativePath $RelativePath)
}

function ConvertTo-OpenPathRecoveryReasonCode {
    param([Parameter(Mandatory = $true)][string]$Prefix, [string]$Version, [string]$Build)
    return (ConvertTo-OpenPathAgentUpdateRecoveryReasonCode -Prefix $Prefix -Version $Version -Build $Build)
}

function Write-OpenPathRecoveryReport {
    param([string]$Status, [string]$ReasonCode, [string]$Actions, [string]$Version, [string]$Build, [string]$Message)
    try {
        $report = [PSCustomObject]@{
            schemaVersion = 1
            status        = $Status
            reasonCode    = $ReasonCode
            actions       = $Actions
            version       = $Version
            build         = $Build
            message       = $Message
            recordedAt    = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
        }
        Write-OpenPathAgentUpdateJsonFile -Path $script:ReportPath -Object $report
    }
    catch {
        Write-OpenPathRecoveryLog "Could not write recovery report: $_"
    }
}

function Get-OpenPathRecoveryRunId {
    param([AllowNull()][object]$Record)
    return (Get-OpenPathAgentUpdateJournalRunId -Journal $Record)
}

function Get-OpenPathRecoveryState {
    param([string]$OpenPathRoot = $script:OpenPathRoot)
    $state = Read-OpenPathAgentUpdateRecoveryState -OpenPathRoot $OpenPathRoot
    if (-not $state) {
        return [PSCustomObject]@{ Present = $false; Unreadable = $false; State = $null }
    }
    if ($state.PSObject.Properties['Unreadable'] -and [bool]$state.Unreadable) {
        return [PSCustomObject]@{ Present = $true; Unreadable = $true; State = $null }
    }
    return [PSCustomObject]@{ Present = $true; Unreadable = $false; State = $state }
}

function Write-OpenPathRecoveryState {
    param(
        [Parameter(Mandatory = $true)][string]$State,
        [Parameter(Mandatory = $true)][string]$ReasonCode,
        [int]$Attempts = 1,
        [string]$FirstSeenAt = '',
        [string]$RunId = '',
        [int]$RepairAttempts = 0,
        [string]$LastRepairAt = '',
        [string]$FailedPath = '',
        [string]$FailedExceptionType = '',
        [string]$FailedHResult = '',
        [string]$FailedMessage = ''
    )
    $now = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    if ([string]::IsNullOrWhiteSpace($FirstSeenAt)) { $FirstSeenAt = $now }
    $stateRecord = [PSCustomObject]@{
        schemaVersion = 1; state = $State; reasonCode = $ReasonCode; attempts = [int]$Attempts
        firstSeenAt = $FirstSeenAt; lastAttemptAt = $now; repairAttempts = [int]$RepairAttempts
        lastRepairAt = $LastRepairAt; runId = $RunId; lastFailedPath = $FailedPath
        lastFailedExceptionType = $FailedExceptionType; lastFailedHResult = $FailedHResult
        lastFailedMessage = $FailedMessage
    }
    Write-OpenPathAgentUpdateJsonFile -Path $script:RecoveryStatePath -Object $stateRecord
    return $stateRecord
}

function Remove-OpenPathRecoveryState {
    Remove-OpenPathAgentUpdateRecoveryState -OpenPathRoot $script:OpenPathRoot
}

function Test-OpenPathRecoveryMarker {
    param([Parameter(Mandatory = $true)][string]$BackupRoot, [Parameter(Mandatory = $true)][string]$RunId)
    $markerPath = Join-Path $BackupRoot 'committed.marker'
    return ($null -ne (Read-OpenPathAgentUpdateCommittedMarker -MarkerPath $markerPath -RunId $RunId))
}

function Restore-OpenPathRecoveryJournal {
    param([Parameter(Mandatory = $true)][object]$Journal)
    return (Restore-OpenPathAgentUpdateJournalBackups -OpenPathRoot $script:OpenPathRoot -Journal $Journal)
}

function Move-OpenPathRecoveryFileToQuarantine {
    param([Parameter(Mandatory = $true)][string]$SourcePath)

    if (-not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
        return $false
    }

    $timestamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssfffZ', [Globalization.CultureInfo]::InvariantCulture)
    $quarantineName = "update-journal.quarantine-$timestamp-$([guid]::NewGuid().ToString('N')).json"
    $quarantinePath = Join-Path $script:UpdateRoot $quarantineName
    try {
        Move-OpenPathAgentUpdateFileDurable -SourcePath $SourcePath -DestinationPath $quarantinePath
    }
    catch {
        Write-OpenPathRecoveryLog "Could not quarantine the unusable update journal: $_"
        return $false
    }

    try {
        $quarantined = @(
            Get-ChildItem -LiteralPath $script:UpdateRoot -Filter 'update-journal.quarantine-*.json' -File -ErrorAction SilentlyContinue |
                Sort-Object -Property LastWriteTimeUtc -Descending
        )
        if ($quarantined.Count -gt 3) {
            $quarantined | Select-Object -Skip 3 | Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }
    catch {
        # Retention is housekeeping; the quarantine itself already succeeded.
    }

    Write-OpenPathRecoveryLog "Quarantined an unusable update journal as $quarantineName"
    return $true
}

function Move-OpenPathRecoveryJournalToQuarantine {
    param([Parameter(Mandatory = $true)][string]$ReasonCode, [string]$Version = '', [string]$Build = '', [string]$Detail = '', [string]$SourcePath = '')
    if ([string]::IsNullOrWhiteSpace($SourcePath)) { $SourcePath = $script:JournalPath }
    $result = Move-OpenPathAgentUpdateJournalToQuarantine -OpenPathRoot $script:OpenPathRoot -SourcePath $SourcePath -ReasonCode $ReasonCode -Version $Version -Build $Build -Detail $Detail
    if (-not $result.Quarantined) {
        Write-OpenPathRecoveryLog "Could not quarantine the unusable update journal: $($result.Error)"
    }
    return [bool]$result.Quarantined
}

function Restore-OpenPathRecoverySupersededJournal {
    $result = Restore-OpenPathAgentUpdateSupersededJournal -OpenPathRoot $script:OpenPathRoot
    if ($result.Moved) { return 'moved' }
    if ($result.Quarantined) {
        Write-OpenPathRecoveryLog 'Quarantined the unusable superseded update journal'
        return 'quarantined'
    }
    if (-not $result.Present) { return 'missing' }
    Write-OpenPathRecoveryLog "Could not put the superseded update journal back: $($result.Error)"
    return 'failed'
}

$script:OpenPathRoot = Resolve-OpenPathRecoveryRoot -ExplicitRoot $OpenPathRoot
$script:UpdateRoot = Join-Path (Join-Path $script:OpenPathRoot 'data') 'agent-update'
$script:BackupsRoot = Join-Path $script:UpdateRoot 'backups'
$script:JournalPath = Join-Path $script:UpdateRoot 'update-journal.json'
$script:SupersededJournalPath = Join-Path $script:UpdateRoot 'superseded-update-journal.json'
$script:RecoveryStatePath = Join-Path $script:UpdateRoot 'recovery-state.json'
$script:ReportPath = Join-Path $script:UpdateRoot 'recovery-report.json'
$script:LogPath = Join-Path (Join-Path (Join-Path $script:OpenPathRoot 'data') 'logs') 'openpath.log'

function Test-OpenPathRecoveryWorkPresent {
    foreach ($path in $script:JournalPath, $script:SupersededJournalPath, $script:RecoveryStatePath) {
        if (Test-Path -LiteralPath $path -PathType Leaf) { return $true }
    }
    if (-not (Test-Path -LiteralPath $script:BackupsRoot)) { return $false }
    return $null -ne (Get-ChildItem -LiteralPath $script:BackupsRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
        Where-Object { Test-Path -LiteralPath (Join-Path $_.FullName 'journal-intent.json') -PathType Leaf } |
        Select-Object -First 1)
}

if (-not (Test-OpenPathRecoveryWorkPresent)) {
    return
}

$lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
if (-not $lock.Acquired) {
    return
}
try {
    # The update may have finished, and deleted its records, before the lock was free.
    if (-not (Test-OpenPathRecoveryWorkPresent)) {
        return
    }

    $stateInfo = Get-OpenPathRecoveryState
    if ($stateInfo.Unreadable) {
        Write-OpenPathRecoveryLog 'Recovery state is unreadable; treating the tree as blocked and skipping hashing'
        return
    }
    if ($stateInfo.Present) {
        if ([string]$stateInfo.State.state -eq 'blocked') {
            Write-OpenPathRecoveryLog 'Recovery state is blocked; skipping hashing until the updater repairs the tree'
            return
        }
        $attempts = 0
        try { $attempts = [int]$stateInfo.State.attempts } catch { $attempts = 0 }
        $retryDelaySeconds = Get-OpenPathRecoveryRetryDelaySeconds -Attempts $attempts
        $lastAttemptAt = ConvertTo-OpenPathRecoveryDateTimeOffset -Value $stateInfo.State.lastAttemptAt
        $elapsedSeconds = [double]::PositiveInfinity
        if ($lastAttemptAt -ne [DateTimeOffset]::MinValue) {
            $elapsedSeconds = ([DateTimeOffset]::UtcNow - $lastAttemptAt).TotalSeconds
            if ($elapsedSeconds -lt 0) {
                if ($elapsedSeconds -lt -$script:OpenPathRecoveryClockSkewToleranceSeconds) {
                    # The recorded attempt is ahead of this clock: the clock
                    # moved backwards. The wait is already satisfied.
                    Write-OpenPathRecoveryLog ('Recovery state lastAttemptAt is {0:N0} seconds in the future; treating the wait as elapsed' -f (-$elapsedSeconds))
                    $elapsedSeconds = [double]::PositiveInfinity
                }
                else {
                    # Ordinary timestamp rounding or a sub-tolerance clock
                    # slew: start the wait from now instead of subtracting.
                    $elapsedSeconds = 0
                }
            }
        }
        if ($lastAttemptAt -ne [DateTimeOffset]::MinValue -and $retryDelaySeconds -gt 0 -and
            $elapsedSeconds -lt $retryDelaySeconds) {
            $backoffText = if ($retryDelaySeconds -ge 60) {
                '{0}-minute' -f [int]($retryDelaySeconds / 60)
            }
            else {
                '{0}-second' -f $retryDelaySeconds
            }
            Write-OpenPathRecoveryLog ('Recovery is retrying; its {0} backoff after attempt {1} is still active' -f $backoffText, $attempts)
            return
        }
    }

    if (-not (Test-Path -LiteralPath $script:JournalPath -PathType Leaf)) {
        if (Test-Path -LiteralPath $script:SupersededJournalPath -PathType Leaf) {
            $supersededRestore = Restore-OpenPathRecoverySupersededJournal
            if ($supersededRestore -eq 'moved') {
                Write-OpenPathRecoveryLog 'Moved the superseded update journal into place'
            }
            elseif ($supersededRestore -eq 'quarantined') {
                return
            }
            else {
                Write-OpenPathRecoveryLog 'The superseded update journal is present but could not be put back'
                return
            }
        }
    }

    $journal = $null
    $journalValidation = Test-OpenPathRecoveryJournalRecord -Record $null
    if (Test-Path -LiteralPath $script:JournalPath -PathType Leaf) {
        $journalRead = Read-OpenPathAgentUpdateJournal -Path $script:JournalPath
        if ($journalRead.Readable) {
            $journal = $journalRead.Journal
            $journalValidation = Test-OpenPathRecoveryJournalRecord -Record $journal
        }
        else {
            $journalValidation.Detail = $journalRead.Detail
        }
    }

    $supersededRunId = ''
    if (Test-Path -LiteralPath $script:SupersededJournalPath -PathType Leaf) {
        $supersededRecord = Read-OpenPathRecoveryJsonFile -Path $script:SupersededJournalPath
        if ($supersededRecord) {
            $supersededRunId = Get-OpenPathRecoveryRunId -Record $supersededRecord
        }
    }

    if ($journalValidation.Valid) {
        # Tier 1: a valid journal is authoritative.
        $runId = Get-OpenPathRecoveryRunId -Record $journal
        $hasMarker = Test-OpenPathRecoveryMarker -BackupRoot ([string]$journal.backupRoot) -RunId $runId
        if ([string]$journal.phase -eq 'committed' -or $hasMarker) {
            if ([string]$journal.phase -ne 'committed') {
                $journal.phase = 'committed'
                $journal.updatedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
                Write-OpenPathRecoveryJsonFile -Path $script:JournalPath -Object $journal
                Write-OpenPathRecoveryLog "Promoted the update journal to committed from the commit marker for run $runId"
            }
            else {
                Write-OpenPathRecoveryLog "Left the committed update journal in place for run $runId"
            }
            return
        }

        $rollback = Restore-OpenPathRecoveryJournal -Journal $journal
        if ($rollback.Complete) {
            Complete-OpenPathRecoveryRun -Record $journal -Changed ([bool]$rollback.Changed) -ReportRollback $true
            return
        }

        foreach ($rollbackError in @($rollback.Errors)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$rollbackError)) {
                Write-OpenPathRecoveryLog ([string]$rollbackError)
            }
        }
        $primaryFailure = @($rollback.Failures)[0]
        Register-OpenPathRecoveryFailure -Record $journal -ReasonCode 'self_update_recovery_failed' -Failure $primaryFailure
        $failureText = if ($primaryFailure) {
            " for $($primaryFailure.RelativePath): $($primaryFailure.ExceptionType) HResult=$($primaryFailure.HResult)"
        }
        else {
            ''
        }
        Write-OpenPathRecoveryLog "Interrupted update rollback did not complete${failureText}; keeping the journal for the next attempt"
        throw 'OpenPath agent update recovery did not complete'
    }

    # Tier 2: use the newest valid intent when the journal cannot be used.
    $intents = @(Get-OpenPathRecoveryRunIntents |
        Where-Object { [string]::IsNullOrWhiteSpace($supersededRunId) -or -not [string]::Equals($_.RunId, $supersededRunId, [System.StringComparison]::OrdinalIgnoreCase) } |
        Sort-Object -Property CreatedAt -Descending)
    $intent = if ($intents.Count -gt 0) { $intents[0] } else { $null }

    if ($intent) {
        if (Test-Path -LiteralPath $script:JournalPath -PathType Leaf) {
            if (-not (Move-OpenPathRecoveryFileToQuarantine -SourcePath $script:JournalPath)) {
                Write-OpenPathRecoveryLog 'Could not quarantine the unusable journal before using the run intent'
                return
            }
        }

        if (Test-OpenPathRecoveryMarker -BackupRoot $intent.BackupRoot -RunId $intent.RunId) {
            $intentRecord = $intent.Record
            $intentRecord.phase = 'committed'
            $intentRecord.updatedAt = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
            Write-OpenPathRecoveryJsonFile -Path $script:JournalPath -Object $intentRecord
            Write-OpenPathRecoveryLog "Promoted the run intent to a committed journal from the commit marker for run $($intent.RunId)"
            return
        }

        $rollback = Restore-OpenPathRecoveryJournal -Journal $intent.Record
        if ($rollback.Complete) {
            $changed = [bool]$rollback.Changed
            Complete-OpenPathRecoveryRun -Record $intent.Record -Changed $changed -ReportRollback $changed
            if (-not $changed) {
                Write-OpenPathRecoveryLog "Removed the orphan run $($intent.RunId) without a rollback report"
            }
            return
        }

        foreach ($rollbackError in @($rollback.Errors)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$rollbackError)) {
                Write-OpenPathRecoveryLog ([string]$rollbackError)
            }
        }
        $primaryFailure = @($rollback.Failures)[0]
        Register-OpenPathRecoveryFailure -Record $intent.Record -ReasonCode 'self_update_recovery_failed' -Failure $primaryFailure
        $failureText = if ($primaryFailure) {
            " for $($primaryFailure.RelativePath): $($primaryFailure.ExceptionType) HResult=$($primaryFailure.HResult)"
        }
        else {
            ''
        }
        Write-OpenPathRecoveryLog "Interrupted update rollback from run $($intent.RunId) did not complete${failureText}; keeping the journal and intent"
        throw 'OpenPath agent update recovery did not complete'
    }

    # Tier 3: nothing local is valid. Stop the integrity restore and let the
    # updater converge on the published manifest.
    if (Test-Path -LiteralPath $script:JournalPath -PathType Leaf) {
        if (-not (Move-OpenPathRecoveryFileToQuarantine -SourcePath $script:JournalPath)) {
            Write-OpenPathRecoveryLog 'Could not quarantine the unusable journal; leaving it in place'
            return
        }
    }

    $reasonCode = $journalValidation.ReasonCode
    if ([string]::IsNullOrWhiteSpace($reasonCode)) {
        $reasonCode = 'self_update_recovery_blocked'
    }
    $detail = $journalValidation.Detail
    Write-OpenPathRecoveryState `
        -State 'blocked' `
        -ReasonCode $reasonCode `
        -Attempts 1 `
        -RunId (Get-OpenPathRecoveryRunId -Record $journal) | Out-Null
    Write-OpenPathRecoveryReport `
        -Status 'DEGRADED' `
        -ReasonCode $reasonCode `
        -Actions 'self_update_recovery_blocked' `
        -Version ([string]$journal.targetVersion) `
        -Build ([string]$journal.targetBuild) `
        -Message $detail
    Write-OpenPathRecoveryLog "Blocked interrupted update recovery: $reasonCode $detail"
}
catch {
    Write-OpenPathRecoveryLog "Recovery failed: $_"
    throw 'OpenPath agent update recovery did not complete'
}
finally {
    Exit-OpenPathEndpointLock -Handle $lock
}
