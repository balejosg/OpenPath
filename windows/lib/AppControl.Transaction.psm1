# Serialized AppLocker mutation journal.  AppControl owns policy cmdlets; this
# module owns the machine-wide lock, durable journal, and recovery inspection.
Set-StrictMode -Version Latest

$script:TransactionStates = @('prepared', 'apply-attempted', 'applied', 'validated', 'committed', 'rollback-attempted', 'rolled-back', 'aborted', 'recovery-required')
$script:TerminalStates = @('committed', 'rolled-back', 'aborted')
$script:HeldMutexNames = @{}
$script:MachineMutexName = 'Global\OpenPath-AppControl-v1'
$endpointLocksLeafPath = Join-Path $PSScriptRoot 'internal\EndpointLocks.ps1'
if (Test-Path -LiteralPath $endpointLocksLeafPath -PathType Leaf) {
    . $endpointLocksLeafPath
}

function Test-OpenPathTransactionWindows {
    return [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
}

function Get-OpenPathTransactionRoot {
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)
    $canonical = [IO.Path]::GetFullPath($OpenPathRoot)
    Join-Path (Join-Path $canonical 'data') 'appcontrol-transactions'
}

function Get-OpenPathTransactionSha256 {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $hash = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($hash.ComputeHash($Bytes))).Replace('-', '').ToLowerInvariant() }
    finally { $hash.Dispose() }
}

function Get-OpenPathTransactionBytes {
    param([Parameter(Mandatory = $true)][string]$Path)
    [IO.File]::ReadAllBytes($Path)
}

function Write-OpenPathTransactionCreateNew {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Content)
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $bytes = [Text.UTF8Encoding]::new($false).GetBytes($Content)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    try {
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush($true)
    }
    finally { $stream.Dispose() }
}

function Write-OpenPathTransactionAtomic {
    param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Content)
    $parent = Split-Path -Parent $Path
    [IO.Directory]::CreateDirectory($parent) | Out-Null
    $temporary = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($temporary, $Content, [Text.UTF8Encoding]::new($false))
        $stream = [IO.File]::Open($temporary, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
        try { $stream.Flush($true) } finally { $stream.Dispose() }
        Move-Item -LiteralPath $temporary -Destination $Path -Force -ErrorAction Stop
        Set-OpenPathTransactionAcl -Path $Path
    }
    finally { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
}

function Set-OpenPathTransactionAcl {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$Directory
    )
    if (-not (Test-OpenPathTransactionWindows)) { return }
    try {
        # Replacing the descriptor with a small canonical SDDL is more reliable
        # than removing inherited ACEs one at a time.  The latter can leave a
        # non-canonical descriptor on Windows runner images and make every
        # transaction fail closed even when the caller is an administrator.
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $sddl = if ($Directory) {
            'O:SYG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)'
        }
        else {
            'O:SYG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)'
        }
        $acl.SetSecurityDescriptorSddlForm($sddl)
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop

        $verified = Get-Acl -LiteralPath $Path -ErrorAction Stop
        if (-not $verified.AreAccessRulesProtected) { throw 'appcontrol_transaction_security_failed' }
        $allowedSids = @('S-1-5-18', 'S-1-5-32-544')
        $observedSids = @(
            $verified.Access | ForEach-Object {
                try { [string]$_.IdentityReference.Translate([System.Security.Principal.SecurityIdentifier]).Value }
                catch {
                    if ([string]$_.IdentityReference -match '(?i)SYSTEM') { 'S-1-5-18' }
                    elseif ([string]$_.IdentityReference -match '(?i)(Administrators|Administradores)') { 'S-1-5-32-544' }
                    else { [string]$_.IdentityReference }
                }
            }
        )
        if (@($observedSids | Where-Object { $allowedSids -notcontains $_ }).Count -gt 0 -or
            @($allowedSids | Where-Object { $observedSids -notcontains $_ }).Count -gt 0) {
            throw 'appcontrol_transaction_security_failed'
        }
    }
    catch { throw 'appcontrol_transaction_security_failed' }
}

function Enter-OpenPathAppControlTransaction {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot, [int]$TimeoutMilliseconds = 15000)
    if ($TimeoutMilliseconds -lt 1) { throw 'appcontrol_transaction_security_failed' }
    $mutexName = $script:MachineMutexName
    if ($script:HeldMutexNames.ContainsKey($mutexName)) {
        return [PSCustomObject][ordered]@{ Acquired = $false; Abandoned = $false; ReasonCode = 'appcontrol_transaction_busy'; Mutex = $null; MutexName = $mutexName; LockHandle = $null }
    }
    if (-not (Get-Command -Name 'Enter-OpenPathEndpointLock' -ErrorAction SilentlyContinue)) {
        $locksLeaf = Join-Path $PSScriptRoot 'internal\EndpointLocks.ps1'
        if (Test-Path -LiteralPath $locksLeaf -PathType Leaf) {
            . $locksLeaf
        }
    }
    # Deliberately omit -OpenPathRoot so concurrent transactions across distinct
    # roots still serialize on the single machine-wide lock file.
    $lock = Enter-OpenPathEndpointLock -Lock AppControl -Name $mutexName -TimeoutMilliseconds $TimeoutMilliseconds
    if (-not $lock.Acquired) {
        if ($lock.BusyReason -in @('open_failed', 'access_denied')) {
            $detail = if ($lock.Error) { $lock.Error } else { $lock.BusyReason }
            Write-Warning "OpenPath AppControl lock diagnostic: $detail"
            throw 'appcontrol_transaction_security_failed'
        }
        return [PSCustomObject][ordered]@{ Acquired = $false; Abandoned = $false; ReasonCode = 'appcontrol_transaction_busy'; Mutex = $null; MutexName = $mutexName; LockHandle = $null }
    }
    $script:HeldMutexNames[$mutexName] = $true
    [PSCustomObject][ordered]@{
        Acquired     = $true
        Abandoned    = [bool]$lock.Abandoned
        ReasonCode   = $null
        Mutex        = $lock.Mutex
        MutexName    = $mutexName
        LockHandle   = $lock
        OpenPathRoot = [IO.Path]::GetFullPath($OpenPathRoot)
    }
}

function Exit-OpenPathAppControlTransaction {
    param([AllowNull()][object]$Lock)
    if ($null -ne $Lock -and $Lock.Acquired) {
        if ($Lock.PSObject.Properties['LockHandle'] -and $null -ne $Lock.LockHandle) {
            Exit-OpenPathEndpointLock -Handle $Lock.LockHandle
        }
        elseif ($null -ne $Lock.Mutex) {
            if (Get-Command -Name 'Close-OpenPathEndpointLockObject' -ErrorAction SilentlyContinue) {
                Close-OpenPathEndpointLockObject -LockObject $Lock.Mutex
            }
            elseif ($Lock.Mutex -is [System.Threading.Mutex]) {
                try { $Lock.Mutex.ReleaseMutex() } catch {}
                try { $Lock.Mutex.Dispose() } catch {}
            }
            elseif ($Lock.Mutex.PSObject.Methods['Dispose']) {
                try { $Lock.Mutex.Dispose() } catch {}
            }
        }
        if ($Lock.MutexName) {
            $mutexName = [string]$Lock.MutexName
            [void]$script:HeldMutexNames.Remove($mutexName)
            if (-not ($Lock.PSObject.Properties['LockHandle'] -and $null -ne $Lock.LockHandle) -and
                (Get-Command -Name Remove-OpenPathEndpointHeldLock -ErrorAction SilentlyContinue)) {
                $heldKey = Get-OpenPathEndpointHeldKey -Name $mutexName
                Remove-OpenPathEndpointHeldLock -Key $heldKey
            }
        }
    }
}

function Get-OpenPathTransactionStateObject {
    param([Parameter(Mandatory = $true)][string]$Path)
    try {
        $text = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
        $state = $text | ConvertFrom-Json -ErrorAction Stop
    }
    catch { throw 'appcontrol_recovery_required' }
    foreach ($field in @('TransactionId', 'State', 'BeforeLocal', 'BeforeEffective', 'Candidate', 'StateFile', 'Operation', 'SchemaVersion', 'BeforeLocalSha256', 'BeforeEffectiveSha256')) {
        if ($null -eq $state.PSObject.Properties[$field] -or [string]::IsNullOrWhiteSpace([string]$state.$field)) { throw 'appcontrol_recovery_required' }
    }
    if ([int]$state.SchemaVersion -ne 2) { throw 'appcontrol_recovery_required' }
    $channel = 'GroupPolicy'
    if ($state.PSObject.Properties['Channel']) {
        $channelText = [string]$state.Channel
        if (-not [string]::IsNullOrWhiteSpace($channelText)) {
            if ($channelText -notin @('GroupPolicy', 'Mdm')) { throw 'appcontrol_recovery_required' }
            $channel = $channelText
        }
        $state.Channel = $channel
    }
    else {
        $state | Add-Member -MemberType NoteProperty -Name Channel -Value $channel -Force
    }
    if ($state.State -notin $script:TransactionStates) { throw 'appcontrol_recovery_required' }
    if (-not [string]::Equals([IO.Path]::GetFullPath([string]$state.StateFile), [IO.Path]::GetFullPath($Path), [StringComparison]::OrdinalIgnoreCase)) { throw 'appcontrol_recovery_required' }
    try {
        $directory = [IO.Path]::GetFullPath((Split-Path -Parent $Path)).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
        foreach ($entry in @(
            @{ Name = 'BeforeLocal'; File = 'before-local.xml' },
            @{ Name = 'BeforeEffective'; File = 'before-effective.xml' },
            @{ Name = 'Candidate'; File = 'candidate.xml' },
            @{ Name = 'StateFile'; File = 'state.json' }
        )) {
            $candidatePath = [IO.Path]::GetFullPath([string]$state.($entry.Name))
            if (-not $candidatePath.StartsWith($directory, [StringComparison]::OrdinalIgnoreCase) -or
                [IO.Path]::GetFileName($candidatePath) -ne $entry.File) { throw 'appcontrol_recovery_required' }
            $state.($entry.Name) = $candidatePath
        }
        foreach ($snapshot in @(
            @{ Path = [string]$state.BeforeLocal; Hash = [string]$state.BeforeLocalSha256 },
            @{ Path = [string]$state.BeforeEffective; Hash = [string]$state.BeforeEffectiveSha256 }
        )) {
            if (-not (Test-Path -LiteralPath $snapshot.Path -PathType Leaf) -or
                -not [string]::Equals((Get-OpenPathTransactionSha256 -Bytes (Get-OpenPathTransactionBytes -Path $snapshot.Path)), $snapshot.Hash, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'appcontrol_recovery_required'
            }
        }
        if ([string]$state.State -eq 'prepared' -and
            $null -eq $state.CandidateSha256 -and
            (Test-Path -LiteralPath ([string]$state.Candidate) -PathType Leaf)) {
            throw 'appcontrol_recovery_required'
        }
        $candidateRequired = [string]$state.State -ne 'prepared' -or $null -ne $state.CandidateSha256
        if ($candidateRequired) {
            if (-not (Test-Path -LiteralPath ([string]$state.Candidate) -PathType Leaf) -or [string]::IsNullOrWhiteSpace([string]$state.CandidateSha256) -or
                -not [string]::Equals((Get-OpenPathTransactionSha256 -Bytes (Get-OpenPathTransactionBytes -Path ([string]$state.Candidate))), [string]$state.CandidateSha256, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'appcontrol_recovery_required'
            }
        }
    }
    catch { throw 'appcontrol_recovery_required' }
    $state
}

function Test-OpenPathTransactionCommitUnverified {
    param([Parameter(Mandatory = $true)][object]$State)
    return ($State.State -eq 'committed' -and $State.ConfigurationMetadata.RequireConfigCommit -eq $true -and
        ($State.ConfigurationMetadata.CommitVerified -ne $true -or
            [string]::IsNullOrWhiteSpace([string]$State.ConfigurationMetadata.profile) -or
            [string]::IsNullOrWhiteSpace([string]$State.ConfigurationMetadata.mode)))
}

function Remove-OpenPathAppControlTransactionHistory {
    <#
    .SYNOPSIS
    Keeps the newest finished journals and removes older ones; callers hold the transaction lock.
    .DESCRIPTION
    Only journals that Get-OpenPathAppControlPendingRecovery would not report are candidates:
    a readable state in a terminal state, with a verified commit when one is required. Classroom
    free/class transitions open one journal each, so without this the directory grows for the
    life of the PC. Never throws: history cleanup must not block an apply.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [int]$Keep = 10
    )
    try {
        $root = Get-OpenPathTransactionRoot -OpenPathRoot $OpenPathRoot
        if (-not (Test-Path -LiteralPath $root -PathType Container)) { return }
        $finished = New-Object System.Collections.Generic.List[object]
        foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue)) {
            $stateFile = Get-Item -LiteralPath (Join-Path $directory.FullName 'state.json') -ErrorAction SilentlyContinue
            if ($null -eq $stateFile) { continue }
            try { $state = Get-OpenPathTransactionStateObject -Path $stateFile.FullName }
            catch { continue }
            if ($state.State -notin $script:TerminalStates) { continue }
            if (Test-OpenPathTransactionCommitUnverified -State $state) { continue }
            [void]$finished.Add([PSCustomObject]@{ Path = $directory.FullName; WrittenUtc = $stateFile.LastWriteTimeUtc })
        }
        foreach ($old in @($finished.ToArray() | Sort-Object WrittenUtc -Descending | Select-Object -Skip ([Math]::Max(0, $Keep)))) {
            Remove-Item -LiteralPath $old.Path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
}

function New-OpenPathAppControlTransaction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][string]$LocalPolicyXml,
        [Parameter(Mandatory = $true)][string]$EffectivePolicyXml,
        [string]$Operation = 'apply',
        [ValidateSet('GroupPolicy', 'Mdm')][string]$Channel = 'GroupPolicy',
        [hashtable]$ConfigurationMetadata = @{}
    )
    $root = Get-OpenPathTransactionRoot -OpenPathRoot $OpenPathRoot
    [IO.Directory]::CreateDirectory($root) | Out-Null
    Set-OpenPathTransactionAcl -Path $root -Directory
    Remove-OpenPathAppControlTransactionHistory -OpenPathRoot $OpenPathRoot
    $id = [guid]::NewGuid().ToString()
    $directory = Join-Path $root $id
    [IO.Directory]::CreateDirectory($directory) | Out-Null
    Set-OpenPathTransactionAcl -Path $directory -Directory
    $localPath = Join-Path $directory 'before-local.xml'
    $effectivePath = Join-Path $directory 'before-effective.xml'
    $candidatePath = Join-Path $directory 'candidate.xml'
    $statePath = Join-Path $directory 'state.json'
    Write-OpenPathTransactionCreateNew -Path $localPath -Content $LocalPolicyXml
    Write-OpenPathTransactionCreateNew -Path $effectivePath -Content $EffectivePolicyXml
    Set-OpenPathTransactionAcl -Path $localPath
    Set-OpenPathTransactionAcl -Path $effectivePath
    $normalizedMetadata = [ordered]@{}
    foreach ($property in @($ConfigurationMetadata.Keys)) { $normalizedMetadata[$property] = $ConfigurationMetadata[$property] }
    if (-not $normalizedMetadata.Contains('RequireConfigCommit')) { $normalizedMetadata.RequireConfigCommit = $Operation -eq 'apply' }
    if ($normalizedMetadata.RequireConfigCommit -eq $true -and -not $normalizedMetadata.Contains('CommitVerified')) { $normalizedMetadata.CommitVerified = $false }
    $state = [ordered]@{
        SchemaVersion = 2
        TransactionId = $id
        Operation = $Operation
        Channel = $Channel
        State = 'prepared'
        BeforeLocal = $localPath
        BeforeEffective = $effectivePath
        Candidate = $candidatePath
        StateFile = $statePath
        CreatedAt = [DateTime]::UtcNow.ToString('O')
        UpdatedAt = [DateTime]::UtcNow.ToString('O')
        BeforeLocalSha256 = Get-OpenPathTransactionSha256 -Bytes (Get-OpenPathTransactionBytes -Path $localPath)
        BeforeEffectiveSha256 = Get-OpenPathTransactionSha256 -Bytes (Get-OpenPathTransactionBytes -Path $effectivePath)
        CandidateSha256 = $null
        ApplyAttempted = $false
        InternalRollbackSucceeded = $false
        ReasonCodes = @()
        ConfigurationMetadata = $normalizedMetadata
    }
    Write-OpenPathTransactionAtomic -Path $statePath -Content ($state | ConvertTo-Json -Depth 20)
    Set-OpenPathTransactionAcl -Path $statePath
    [PSCustomObject]$state
}

function Test-OpenPathTransactionTransition {
    param([Parameter(Mandatory = $true)][string]$From, [Parameter(Mandatory = $true)][string]$To)
    $allowed = @{
        prepared = @('apply-attempted', 'aborted')
        'apply-attempted' = @('applied', 'rollback-attempted', 'recovery-required')
        applied = @('validated', 'rollback-attempted', 'recovery-required')
        validated = @('committed', 'rollback-attempted', 'recovery-required')
        'rollback-attempted' = @('rolled-back', 'recovery-required')
        committed = @()
        'rolled-back' = @()
        aborted = @()
        'recovery-required' = @()
    }
    return $allowed.ContainsKey($From) -and $allowed[$From] -contains $To
}

function Set-OpenPathAppControlTransactionState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Transaction, [Parameter(Mandatory = $true)][ValidateSet('prepared', 'apply-attempted', 'applied', 'validated', 'committed', 'rollback-attempted', 'rolled-back', 'aborted', 'recovery-required')][string]$State, [string[]]$ReasonCodes = @())
    $current = Get-OpenPathTransactionStateObject -Path $Transaction.StateFile
    if (-not (Test-OpenPathTransactionTransition -From ([string]$current.State) -To $State) -and [string]$current.State -ne $State) {
        throw 'appcontrol_recovery_required'
    }
    if ([string]$current.State -eq 'apply-attempted' -and $State -eq 'prepared') { throw 'appcontrol_recovery_required' }
    $current.State = $State
    $current.ApplyAttempted = $State -in @('apply-attempted', 'applied', 'validated', 'committed', 'rollback-attempted', 'rolled-back', 'recovery-required')
    $current.UpdatedAt = [DateTime]::UtcNow.ToString('O')
    if ($ReasonCodes.Count -gt 0) { $current.ReasonCodes = @($ReasonCodes | Sort-Object -Unique) }
    Write-OpenPathTransactionAtomic -Path $Transaction.StateFile -Content ($current | ConvertTo-Json -Depth 20)
    $current
}

function Write-OpenPathAppControlTransactionCandidate {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Transaction, [Parameter(Mandatory = $true)][string]$CandidateXml)
    $current = Get-OpenPathTransactionStateObject -Path $Transaction.StateFile
    if ([string]$current.State -ne 'prepared') { throw 'appcontrol_recovery_required' }
    if (Test-Path -LiteralPath $Transaction.Candidate -PathType Leaf) { throw 'appcontrol_recovery_required' }
    Write-OpenPathTransactionCreateNew -Path $Transaction.Candidate -Content $CandidateXml
    Set-OpenPathTransactionAcl -Path $Transaction.Candidate
    $current.CandidateSha256 = Get-OpenPathTransactionSha256 -Bytes (Get-OpenPathTransactionBytes -Path $Transaction.Candidate)
    Write-OpenPathTransactionAtomic -Path $Transaction.StateFile -Content ($current | ConvertTo-Json -Depth 20)
    $current
}

function Confirm-OpenPathAppControlTransactionConfigurationCommit {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Transaction)
    $current = Get-OpenPathTransactionStateObject -Path $Transaction.StateFile
    if ($current.ConfigurationMetadata.RequireConfigCommit -ne $true -or
        [string]::IsNullOrWhiteSpace([string]$current.ConfigurationMetadata.profile) -or
        [string]::IsNullOrWhiteSpace([string]$current.ConfigurationMetadata.mode)) {
        throw 'appcontrol_commit_metadata_invalid'
    }
    if ($current.ConfigurationMetadata.PSObject.Properties['CommitVerified']) { $current.ConfigurationMetadata.CommitVerified = $true }
    else { $current.ConfigurationMetadata | Add-Member -NotePropertyName CommitVerified -NotePropertyValue $true }
    $committedAt = [DateTime]::UtcNow.ToString('O')
    if ($current.ConfigurationMetadata.PSObject.Properties['CommittedAt']) { $current.ConfigurationMetadata.CommittedAt = $committedAt }
    else { $current.ConfigurationMetadata | Add-Member -NotePropertyName CommittedAt -NotePropertyValue $committedAt }
    $current.UpdatedAt = [DateTime]::UtcNow.ToString('O')
    Write-OpenPathTransactionAtomic -Path $Transaction.StateFile -Content ($current | ConvertTo-Json -Depth 20)
    $current
}

function Invoke-OpenPathAppControlTransactionRollback {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Transaction,
        [Parameter(Mandatory = $true)][scriptblock]$ApplyLocalPolicy,
        [Parameter(Mandatory = $true)][scriptblock]$ReadLocalPolicy,
        [scriptblock]$ComparePolicy
    )
    try { Set-OpenPathAppControlTransactionState -Transaction $Transaction -State 'rollback-attempted' | Out-Null }
    catch { return $false }
    try {
        $before = [string](Get-Content -LiteralPath $Transaction.BeforeLocal -Raw -ErrorAction Stop)
        & $ApplyLocalPolicy $before | Out-Null
        $readback = [string](& $ReadLocalPolicy)
        $same = if ($ComparePolicy) { [bool](& $ComparePolicy $before $readback) } else { $readback.Trim() -eq $before.Trim() }
        if (-not $same) {
            Set-OpenPathAppControlTransactionState -Transaction $Transaction -State 'recovery-required' -ReasonCodes @('appcontrol_rollback_verification_failed') | Out-Null
            return $false
        }
        $state = Set-OpenPathAppControlTransactionState -Transaction $Transaction -State 'rolled-back'
        $state.InternalRollbackSucceeded = $true
        Write-OpenPathTransactionAtomic -Path $Transaction.StateFile -Content ($state | ConvertTo-Json -Depth 20)
        return $true
    }
    catch {
        try { Set-OpenPathAppControlTransactionState -Transaction $Transaction -State 'recovery-required' -ReasonCodes @('appcontrol_recovery_required') | Out-Null } catch {}
        return $false
    }
}

function Get-OpenPathAppControlTransaction {
    param([Parameter(Mandatory = $true)][string]$StateFile)
    if (-not (Test-Path -LiteralPath $StateFile -PathType Leaf)) { return $null }
    Get-OpenPathTransactionStateObject -Path $StateFile
}

function Get-OpenPathAppControlPendingRecovery {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)
    $root = Get-OpenPathTransactionRoot -OpenPathRoot $OpenPathRoot
    $items = New-Object System.Collections.Generic.List[object]
    if (-not (Test-Path -LiteralPath $root -PathType Container)) { return @() }
    foreach ($stateFile in @(Get-ChildItem -LiteralPath $root -Filter 'state.json' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object FullName)) {
        try {
            $state = Get-OpenPathTransactionStateObject -Path $stateFile.FullName
            if (Test-OpenPathTransactionCommitUnverified -State $state) {
                [void]$items.Add([PSCustomObject][ordered]@{
                        TransactionId = [string]$state.TransactionId
                        State = 'recovery-required'
                        StateFile = [string]$state.StateFile
                        ReasonCodes = @('appcontrol_commit_metadata_invalid')
                    })
                continue
            }
            if ($state.State -notin $script:TerminalStates) { [void]$items.Add($state) }
        }
        catch {
            [void]$items.Add([PSCustomObject][ordered]@{
                TransactionId = [IO.Path]::GetFileName([IO.Path]::GetDirectoryName($stateFile.FullName))
                State = 'recovery-required'
                StateFile = $stateFile.FullName
                ReasonCodes = @('appcontrol_recovery_required')
            })
        }
    }
    foreach ($directory in @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Sort-Object FullName)) {
        $statePath = Join-Path $directory.FullName 'state.json'
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            [void]$items.Add([PSCustomObject][ordered]@{
                    TransactionId = [string]$directory.Name
                    State = 'recovery-required'
                    StateFile = $statePath
                    ReasonCodes = @('appcontrol_recovery_required')
                })
        }
    }
    return $items.ToArray()
}

function Invoke-OpenPathAppControlTransactionRecovery {
    <#
    Reconcile journals while the caller already owns the machine mutex.
    A prepared journal has not crossed the mutation boundary and can be
    aborted.  Every later state is resolved only when the caller can read and
    restore the local policy and prove the readback is the immutable
    before-local snapshot.  A candidate that merely looks valid is never
    committed after a process interruption.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][scriptblock]$ApplyLocalPolicy,
        [Parameter(Mandatory = $true)][scriptblock]$ReadLocalPolicy,
        [Parameter(Mandatory = $true)][scriptblock]$ComparePolicy,
        [scriptblock]$RestoreConfiguration,
        [AllowNull()][hashtable]$ChannelHandlers = $null
    )
    $pending = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot)
    if ($pending.Count -eq 0) { return [pscustomobject][ordered]@{ Resolved = $true; Pending = @() } }
    $unresolved = New-Object System.Collections.Generic.List[object]
    foreach ($item in $pending) {
        $state = [string]$item.State
        if ($state -eq 'recovery-required' -or
            $null -eq $item.PSObject.Properties['StateFile'] -or
            $null -eq $item.PSObject.Properties['BeforeLocal']) {
            [void]$unresolved.Add($item)
            continue
        }
        if ($state -eq 'prepared') {
            try {
                Set-OpenPathAppControlTransactionState -Transaction $item -State 'aborted' | Out-Null
            }
            catch {
                [void]$unresolved.Add([pscustomobject][ordered]@{ TransactionId = [string]$item.TransactionId; State = 'recovery-required'; ReasonCodes = @('appcontrol_recovery_required') })
            }
            continue
        }
        if ($state -notin @('apply-attempted', 'applied', 'validated', 'rollback-attempted')) {
            [void]$unresolved.Add($item)
            continue
        }
        $itemChannel = 'GroupPolicy'
        if ($item.PSObject.Properties['Channel'] -and -not [string]::IsNullOrWhiteSpace([string]$item.Channel)) {
            $itemChannel = [string]$item.Channel
        }
        $itemApplyLocalPolicy = $ApplyLocalPolicy
        $itemReadLocalPolicy = $ReadLocalPolicy
        $itemComparePolicy = $ComparePolicy
        $itemRestoreConfiguration = $RestoreConfiguration
        $allowDriftRecovery = $false
        if ($null -ne $ChannelHandlers -and $ChannelHandlers.ContainsKey($itemChannel)) {
            $handlers = $ChannelHandlers[$itemChannel]
            if ($null -ne $handlers) {
                if ($handlers.ContainsKey('ApplyLocalPolicy') -and $null -ne $handlers['ApplyLocalPolicy']) { $itemApplyLocalPolicy = $handlers['ApplyLocalPolicy'] }
                if ($handlers.ContainsKey('ReadLocalPolicy') -and $null -ne $handlers['ReadLocalPolicy']) { $itemReadLocalPolicy = $handlers['ReadLocalPolicy'] }
                if ($handlers.ContainsKey('ComparePolicy') -and $null -ne $handlers['ComparePolicy']) { $itemComparePolicy = $handlers['ComparePolicy'] }
                if ($handlers.ContainsKey('RestoreConfiguration') -and $null -ne $handlers['RestoreConfiguration']) { $itemRestoreConfiguration = $handlers['RestoreConfiguration'] }
                if ($handlers.ContainsKey('AllowDriftRecovery') -and [bool]$handlers['AllowDriftRecovery']) { $allowDriftRecovery = $true }
            }
        }
        try {
            # Read before deciding whether the interrupted mutation is
            # attributable.  Unknown/drifted policy is never overwritten,
            # except on a channel whose own group is the only state it writes
            # (the MDM bridge writes Exe, Script and Appx in separate calls).
            $current = [string](& $itemReadLocalPolicy)
            $before = [string](Get-Content -LiteralPath $item.BeforeLocal -Raw -ErrorAction Stop)
            $candidate = [string](Get-Content -LiteralPath $item.Candidate -Raw -ErrorAction Stop)
            $currentIsBefore = [bool](& $itemComparePolicy $before $current)
            $currentIsCandidate = [bool](& $itemComparePolicy $candidate $current)
            if (-not $currentIsBefore -and -not $currentIsCandidate -and -not $allowDriftRecovery) {
                throw 'appcontrol_recovery_drift_detected'
            }
            Set-OpenPathAppControlTransactionState -Transaction $item -State 'rollback-attempted' -ReasonCodes @('appcontrol_recovery_required') | Out-Null
            & $itemApplyLocalPolicy $before | Out-Null
            $readback = [string](& $itemReadLocalPolicy)
            if (-not [bool](& $itemComparePolicy $before $readback)) {
                throw 'appcontrol_rollback_verification_failed'
            }
            if ($itemRestoreConfiguration) { & $itemRestoreConfiguration $item }
            Set-OpenPathAppControlTransactionState -Transaction $item -State 'rolled-back' -ReasonCodes @('appcontrol_recovery_required') | Out-Null
        }
        catch {
            $failureCode = [string]$_.Exception.Message
            $failureReasons = @('appcontrol_recovery_required')
            if ($failureCode -match '^appcontrol_[a-z0-9_]+$' -and $failureCode -ne 'appcontrol_recovery_required') {
                $failureReasons += $failureCode
            }
            try {
                Set-OpenPathAppControlTransactionState -Transaction $item -State 'recovery-required' -ReasonCodes $failureReasons | Out-Null
            }
            catch {}
            [void]$unresolved.Add([pscustomobject][ordered]@{
                    TransactionId = [string]$item.TransactionId
                    State         = 'recovery-required'
                    StateFile     = [string]$item.StateFile
                    ReasonCodes   = @($failureReasons)
                })
        }
    }
    [pscustomobject][ordered]@{ Resolved = $unresolved.Count -eq 0; Pending = $unresolved.ToArray() }
}


function Move-OpenPathAppControlPendingRecoveryToArchive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string[]]$TransactionIds = @(),
        [string]$Reason = 'operator-quarantine'
    )

    $txRoot = [IO.Path]::GetFullPath((Get-OpenPathTransactionRoot -OpenPathRoot $OpenPathRoot))
    $txRootPrefix = $txRoot.TrimEnd([IO.Path]::DirectorySeparatorChar, [IO.Path]::AltDirectorySeparatorChar) + [IO.Path]::DirectorySeparatorChar
    $archiveBase = Join-Path (Join-Path ([IO.Path]::GetFullPath($OpenPathRoot)) 'data') 'appcontrol-transactions-archive'
    $safeReason = if ([string]$Reason -match '^[A-Za-z0-9._-]+$' -and [string]$Reason -notin @('.', '..')) { [string]$Reason } else { 'operator-quarantine' }

    $archivedIds = New-Object System.Collections.Generic.List[string]
    $refusedIds = New-Object System.Collections.Generic.List[string]
    $archivedEntries = New-Object System.Collections.Generic.List[object]
    $batchDirPath = ''

    $requestedList = @($TransactionIds)
    $requestedValid = New-Object System.Collections.Generic.List[string]
    foreach ($requested in $requestedList) {
        $requestedText = [string]$requested
        if ($requestedText -match '^[A-Za-z0-9._-]+$' -and $requestedText -notin @('.', '..')) {
            if (-not $requestedValid.Contains($requestedText)) { [void]$requestedValid.Add($requestedText) }
        }
        else {
            if (-not $refusedIds.Contains($requestedText)) { [void]$refusedIds.Add($requestedText) }
        }
    }
    $hasRequested = $requestedList.Count -gt 0

    $candidates = New-Object System.Collections.Generic.List[object]
    $pending = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot)
    foreach ($item in $pending) {
        $candidateId = [string]$item.TransactionId
        if ($hasRequested -and -not $requestedValid.Contains($candidateId)) { continue }
        if ($candidateId -notmatch '^[A-Za-z0-9._-]+$' -or $candidateId -in @('.', '..')) {
            if (-not $refusedIds.Contains($candidateId)) { [void]$refusedIds.Add($candidateId) }
            continue
        }
        $dirPath = if ($null -ne $item.PSObject.Properties['StateFile'] -and -not [string]::IsNullOrWhiteSpace([string]$item.StateFile)) {
            Split-Path -Parent ([string]$item.StateFile)
        }
        else {
            Join-Path $txRoot $candidateId
        }
        if ([string]::IsNullOrWhiteSpace($dirPath)) {
            if (-not $refusedIds.Contains($candidateId)) { [void]$refusedIds.Add($candidateId) }
            continue
        }
        $resolvedDir = [IO.Path]::GetFullPath($dirPath)
        if (-not $resolvedDir.StartsWith($txRootPrefix, [StringComparison]::OrdinalIgnoreCase) -or
            -not (Test-Path -LiteralPath $resolvedDir -PathType Container)) {
            if (-not $refusedIds.Contains($candidateId)) { [void]$refusedIds.Add($candidateId) }
            continue
        }
        try {
            $dirItem = Get-Item -LiteralPath $resolvedDir -Force -ErrorAction Stop
        }
        catch {
            if (-not $refusedIds.Contains($candidateId)) { [void]$refusedIds.Add($candidateId) }
            continue
        }
        if (-not $dirItem.PSIsContainer -or (($dirItem.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0)) {
            if (-not $refusedIds.Contains($candidateId)) { [void]$refusedIds.Add($candidateId) }
            continue
        }
        [void]$candidates.Add([pscustomobject][ordered]@{
                TransactionId = $candidateId
                Directory     = $resolvedDir
                PriorState    = [string]$item.State
                PriorReasonCodes = @(
                    if ($null -ne $item.PSObject.Properties['ReasonCodes']) {
                        @($item.ReasonCodes | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
                    }
                )
            })
    }

    if ($candidates.Count -gt 0) {
        [IO.Directory]::CreateDirectory($archiveBase) | Out-Null
        Set-OpenPathTransactionAcl -Path $archiveBase -Directory
        $batchName = ([DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ')) + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $batchDir = Join-Path $archiveBase $batchName
        [IO.Directory]::CreateDirectory($batchDir) | Out-Null
        Set-OpenPathTransactionAcl -Path $batchDir -Directory
        $batchDirPath = $batchDir
        foreach ($candidate in $candidates) {
            Move-Item -LiteralPath $candidate.Directory -Destination (Join-Path $batchDir $candidate.TransactionId) -ErrorAction Stop
            [void]$archivedEntries.Add([pscustomobject][ordered]@{
                    TransactionId    = $candidate.TransactionId
                    PriorState       = $candidate.PriorState
                    PriorReasonCodes = @($candidate.PriorReasonCodes)
                })
            [void]$archivedIds.Add($candidate.TransactionId)
        }
        $audit = [pscustomobject][ordered]@{
            archivedAt             = [DateTime]::UtcNow.ToString('O')
            reason                 = $safeReason
            archivedTransactionIds = @($archivedIds.ToArray())
            entries                = @($archivedEntries.ToArray())
        }
        $auditPath = Join-Path $batchDir 'quarantine-audit.json'
        Write-OpenPathTransactionAtomic -Path $auditPath -Content ($audit | ConvertTo-Json -Depth 10)
        Set-OpenPathTransactionAcl -Path $auditPath
    }

    [PSCustomObject][ordered]@{
        Archived                = ($archivedIds.Count -gt 0)
        ArchivedTransactionIds  = @($archivedIds.ToArray())
        ArchivePath             = $batchDirPath
        RefusedTransactionIds   = @($refusedIds.ToArray())
        RemainingPendingCount   = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot).Count
    }
}

Export-ModuleMember -Function Enter-OpenPathAppControlTransaction, Exit-OpenPathAppControlTransaction, New-OpenPathAppControlTransaction, Set-OpenPathAppControlTransactionState, Write-OpenPathAppControlTransactionCandidate, Confirm-OpenPathAppControlTransactionConfigurationCommit, Invoke-OpenPathAppControlTransactionRollback, Get-OpenPathAppControlTransaction, Get-OpenPathAppControlPendingRecovery, Invoke-OpenPathAppControlTransactionRecovery, Move-OpenPathAppControlPendingRecoveryToArchive
