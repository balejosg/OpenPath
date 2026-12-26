# SafeBoot Network AppLocker enforcement leaf for OpenPath AppControl.
# Keeps AppLocker active in SafeBoot\Network by maintaining only the exact
# 8 registry keys verified in Spike S2, tracked in a dedicated ledger so
# pre-existing OS/admin keys are preserved and only OpenPath-created keys
# are updated or removed.
# Dot-sourced by AppControl.psm1; also standalone dot-sourceable in tests.

function Get-OpenPathSafeBootNetworkRegistryPath {
    <#
    .SYNOPSIS
    Returns the SafeBoot Network registry key path.
    #>
    [CmdletBinding()]
    param()

    return 'HKLM:\SYSTEM\CurrentControlSet\Control\SafeBoot\Network'
}

function Get-OpenPathSafeBootLedgerRegistryPath {
    <#
    .SYNOPSIS
    Returns the OpenPath SafeBoot ownership ledger registry key path.
    #>
    [CmdletBinding()]
    param()

    return 'HKLM:\SOFTWARE\OpenPath\SafeBoot'
}

function Get-OpenPathSafeBootAppControlKeySpec {
    <#
    .SYNOPSIS
    Returns the exact allowlisted SafeBoot Network keys and default values
    required to keep AppLocker active in Safe Boot with Networking.
    #>
    [CmdletBinding()]
    param()

    return [ordered]@{
        'AppID'             = 'Driver'
        'appid.sys'         = 'Driver'
        'applockerfltr'     = 'Driver'
        'applockerfltr.sys' = 'Driver'
        'AppIDSvc'          = 'Service'
        'FltMgr'            = 'Driver'
        'fltmgr.sys'        = 'Driver'
        'ProfSvc_Group'     = 'Driver Group'
    }
}

function Write-OpenPathSafeBootLog {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )

    if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
        Write-OpenPathLog $Message -Level $Level
    }
}

function Test-OpenPathSafeBootEnabled {
    <#
    .SYNOPSIS
    Returns true unless config explicitly sets enableSafeBootAppControl to false.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    if ($null -eq $Config) {
        return $true
    }
    if ($Config -is [System.Collections.IDictionary]) {
        if ($Config.Contains('enableSafeBootAppControl') -and $null -ne $Config['enableSafeBootAppControl']) {
            return [bool]$Config['enableSafeBootAppControl']
        }
        return $true
    }
    if ($Config.PSObject.Properties['enableSafeBootAppControl'] -and $null -ne $Config.enableSafeBootAppControl) {
        return [bool]$Config.enableSafeBootAppControl
    }
    return $true
}

function Read-OpenPathSafeBootCreatedKeys {
    <#
    .SYNOPSIS
    Reads the list of SafeBoot Network key names created by OpenPath from the ledger.
    #>
    [CmdletBinding()]
    param()

    $ledgerPath = Get-OpenPathSafeBootLedgerRegistryPath
    if (-not (Test-Path -LiteralPath $ledgerPath)) {
        return [string[]]@()
    }

    $props = Get-ItemProperty -LiteralPath $ledgerPath -ErrorAction Stop
    if ($null -eq $props -or -not $props.PSObject.Properties['CreatedKeys'] -or $null -eq $props.CreatedKeys) {
        return [string[]]@()
    }

    $keys = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($props.CreatedKeys)) {
        $trimmed = ([string]$entry).Trim()
        if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
            $keys.Add($trimmed)
        }
    }
    return [string[]]$keys.ToArray()
}

function Write-OpenPathSafeBootCreatedKeys {
    <#
    .SYNOPSIS
    Writes the list of SafeBoot Network key names owned by OpenPath to the ledger.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]]$Keys = @()
    )

    $ledgerPath = Get-OpenPathSafeBootLedgerRegistryPath
    if (-not (Test-Path -LiteralPath $ledgerPath)) {
        New-Item -Path $ledgerPath -Force -ErrorAction Stop | Out-Null
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $clean = New-Object System.Collections.Generic.List[string]
    foreach ($entry in @($Keys)) {
        $trimmed = ([string]$entry).Trim()
        if (-not [string]::IsNullOrWhiteSpace($trimmed) -and $seen.Add($trimmed)) {
            $clean.Add($trimmed)
        }
    }

    New-ItemProperty -LiteralPath $ledgerPath -Name 'CreatedKeys' -Value ([string[]]$clean.ToArray()) -PropertyType MultiString -Force -ErrorAction Stop | Out-Null
}

function Remove-OpenPathSafeBootLedger {
    <#
    .SYNOPSIS
    Removes the OpenPath SafeBoot ownership ledger registry key if present.
    #>
    [CmdletBinding()]
    param()

    $ledgerPath = Get-OpenPathSafeBootLedgerRegistryPath
    if (Test-Path -LiteralPath $ledgerPath) {
        Remove-Item -LiteralPath $ledgerPath -Recurse -Force -ErrorAction Stop
    }
}

function Get-OpenPathSafeBootKeyDefaultValue {
    <#
    .SYNOPSIS
    Returns the default value of a SafeBoot Network subkey.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $item = Get-Item -LiteralPath $Path -ErrorAction Stop
    return $item.GetValue('')
}

function Remove-OpenPathSafeBootAppControl {
    <#
    .SYNOPSIS
    Removes only OpenPath-created SafeBoot Network keys recorded in the ledger.
    .DESCRIPTION
    Validates every ledger entry against the static 8-key allowlist and refuses
    to touch any foreign key. Unremoved or refused entries stay in the ledger so
    removal stays fail-closed and retryable. Never throws.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$PassThru
    )

    $outcome = [PSCustomObject]@{
        Complete     = $false
        RemovedKeys  = [string[]]@()
        SkippedKeys  = [string[]]@()
        RefusedKeys  = [string[]]@()
        RetainedKeys = [string[]]@()
        FailureCodes = [string[]]@()
    }

    if (-not $PSCmdlet.ShouldProcess('SafeBoot Network', 'Remove OpenPath SafeBoot AppControl keys')) {
        $outcome.Complete = $true
        if ($PassThru) { return $outcome }
        return $true
    }

    $failureCodes = New-Object System.Collections.Generic.List[string]
    $removedKeys = New-Object System.Collections.Generic.List[string]
    $skippedKeys = New-Object System.Collections.Generic.List[string]
    $refusedKeys = New-Object System.Collections.Generic.List[string]
    $retainedKeys = New-Object System.Collections.Generic.List[string]

    $ledgerKeys = @()
    try {
        $ledgerKeys = @(Read-OpenPathSafeBootCreatedKeys)
    }
    catch {
        Write-OpenPathSafeBootLog "Failed to read SafeBoot AppControl ledger: $_" -Level WARN
        $failureCodes.Add('ledger-read-failed')
        $outcome.FailureCodes = [string[]]$failureCodes.ToArray()
        if ($PassThru) { return $outcome }
        return $false
    }

    if ($ledgerKeys.Count -eq 0) {
        try {
            Remove-OpenPathSafeBootLedger
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to remove empty SafeBoot AppControl ledger: $_" -Level WARN
            $failureCodes.Add('ledger-remove-failed')
        }
        $outcome.Complete = ($failureCodes.Count -eq 0)
        $outcome.FailureCodes = [string[]]$failureCodes.ToArray()
        if ($PassThru) { return $outcome }
        return [bool]$outcome.Complete
    }

    $spec = Get-OpenPathSafeBootAppControlKeySpec
    $canonicalByLower = @{}
    foreach ($specKey in $spec.Keys) {
        $canonicalByLower[$specKey.ToLowerInvariant()] = $specKey
    }
    $safeBootRoot = Get-OpenPathSafeBootNetworkRegistryPath
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($rawKey in $ledgerKeys) {
        $keyName = ([string]$rawKey).Trim()
        if ([string]::IsNullOrWhiteSpace($keyName) -or -not $seen.Add($keyName)) {
            continue
        }

        $lookup = $keyName.ToLowerInvariant()
        if (-not $canonicalByLower.ContainsKey($lookup)) {
            Write-OpenPathSafeBootLog "Refusing to remove non-allowlisted SafeBoot key from ledger: $keyName" -Level WARN
            $refusedKeys.Add($keyName)
            $retainedKeys.Add($keyName)
            if (-not $failureCodes.Contains('foreign-key-refused')) {
                $failureCodes.Add('foreign-key-refused')
            }
            continue
        }

        $canonicalName = [string]$canonicalByLower[$lookup]
        $keyPath = "$safeBootRoot\$canonicalName"
        $exists = $false
        try {
            $exists = [bool](Test-Path -LiteralPath $keyPath)
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to inspect SafeBoot key ${canonicalName}: $_" -Level WARN
            $retainedKeys.Add($canonicalName)
            if (-not $failureCodes.Contains('key-inspect-failed')) {
                $failureCodes.Add('key-inspect-failed')
            }
            continue
        }

        if (-not $exists) {
            $skippedKeys.Add($canonicalName)
            continue
        }

        try {
            Remove-Item -LiteralPath $keyPath -Recurse -Force -ErrorAction Stop
            $removedKeys.Add($canonicalName)
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to remove SafeBoot key ${canonicalName}: $_" -Level WARN
            $retainedKeys.Add($canonicalName)
            if (-not $failureCodes.Contains('key-remove-failed')) {
                $failureCodes.Add('key-remove-failed')
            }
        }
    }

    if ($retainedKeys.Count -gt 0) {
        try {
            Write-OpenPathSafeBootCreatedKeys -Keys ([string[]]$retainedKeys.ToArray())
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to update SafeBoot AppControl ledger with retained keys: $_" -Level WARN
            if (-not $failureCodes.Contains('ledger-write-failed')) {
                $failureCodes.Add('ledger-write-failed')
            }
        }
    }
    else {
        try {
            Remove-OpenPathSafeBootLedger
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to remove SafeBoot AppControl ledger: $_" -Level WARN
            if (-not $failureCodes.Contains('ledger-remove-failed')) {
                $failureCodes.Add('ledger-remove-failed')
            }
        }
    }

    $outcome.RemovedKeys = [string[]]$removedKeys.ToArray()
    $outcome.SkippedKeys = [string[]]$skippedKeys.ToArray()
    $outcome.RefusedKeys = [string[]]$refusedKeys.ToArray()
    $outcome.RetainedKeys = [string[]]$retainedKeys.ToArray()
    $outcome.FailureCodes = [string[]]$failureCodes.ToArray()
    $outcome.Complete = ($failureCodes.Count -eq 0 -and $retainedKeys.Count -eq 0)

    if ($removedKeys.Count -gt 0) {
        Write-OpenPathSafeBootLog "Removed $($removedKeys.Count) OpenPath SafeBoot AppControl key(s)"
    }

    if ($PassThru) { return $outcome }
    return [bool]$outcome.Complete
}

function Sync-OpenPathSafeBootAppControl {
    <#
    .SYNOPSIS
    Ensures SafeBoot Network contains the AppLocker enforcement keys.
    .DESCRIPTION
    Writes the ledger before creating any key so failures fail closed without
    orphaned OS modifications. Pre-existing keys not in the ledger are always
    preserved untouched; owned keys whose default value drifted are repaired.
    Delegates to Remove-OpenPathSafeBootAppControl when disabled by config.
    Never throws.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [switch]$PassThru
    )

    $outcome = [PSCustomObject]@{
        Applied       = $false
        Changed       = $false
        Skipped       = $false
        CreatedKeys   = [string[]]@()
        UpdatedKeys   = [string[]]@()
        PreservedKeys = [string[]]@()
        FailureCode   = ''
    }

    if (-not (Test-OpenPathSafeBootEnabled -Config $Config)) {
        if (-not $PSCmdlet.ShouldProcess('SafeBoot Network', 'Remove OpenPath SafeBoot AppControl keys')) {
            $outcome.Skipped = $true
            if ($PassThru) { return $outcome }
            return $false
        }
        $removal = Remove-OpenPathSafeBootAppControl -PassThru
        $outcome.Applied = [bool]$removal.Complete
        $outcome.Changed = (@($removal.RemovedKeys).Count -gt 0)
        $outcome.FailureCode = (@($removal.FailureCodes) -join ',')
        if ($PassThru) { return $outcome }
        return [bool]$outcome.Changed
    }

    if (-not $PSCmdlet.ShouldProcess('SafeBoot Network', 'Synchronize OpenPath SafeBoot AppControl keys')) {
        $outcome.Skipped = $true
        if ($PassThru) { return $outcome }
        return $false
    }

    $safeBootRoot = Get-OpenPathSafeBootNetworkRegistryPath
    $safeBootRootExists = $false
    try {
        $safeBootRootExists = [bool](Test-Path -LiteralPath $safeBootRoot)
    }
    catch {
        $safeBootRootExists = $false
    }
    if (-not $safeBootRootExists) {
        try {
            if (Test-Path -LiteralPath 'HKLM:\') {
                Write-OpenPathSafeBootLog "SafeBoot Network registry key is absent ($safeBootRoot); skipping SafeBoot AppControl sync" -Level WARN
            }
        }
        catch { }
        $outcome.Skipped = $true
        if ($PassThru) { return $outcome }
        return $false
    }

    $spec = Get-OpenPathSafeBootAppControlKeySpec
    $canonicalByLower = @{}
    foreach ($specKey in $spec.Keys) {
        $canonicalByLower[$specKey.ToLowerInvariant()] = $specKey
    }

    $ownedRaw = @()
    try {
        $ownedRaw = @(Read-OpenPathSafeBootCreatedKeys)
    }
    catch {
        Write-OpenPathSafeBootLog "Failed to read SafeBoot AppControl ledger: $_" -Level WARN
        $outcome.FailureCode = 'ledger-read-failed'
        if ($PassThru) { return $outcome }
        return $false
    }

    $ownedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $ownedValidKeys = New-Object System.Collections.Generic.List[string]
    foreach ($entry in $ownedRaw) {
        $trimmed = ([string]$entry).Trim()
        $lookup = $trimmed.ToLowerInvariant()
        if ($canonicalByLower.ContainsKey($lookup) -and $ownedSet.Add($canonicalByLower[$lookup])) {
            $ownedValidKeys.Add([string]$canonicalByLower[$lookup])
        }
    }

    $toCreate = New-Object System.Collections.Generic.List[string]
    $toUpdate = New-Object System.Collections.Generic.List[string]
    $preservedKeys = New-Object System.Collections.Generic.List[string]
    $createdKeys = New-Object System.Collections.Generic.List[string]
    $updatedKeys = New-Object System.Collections.Generic.List[string]
    $failureCodes = New-Object System.Collections.Generic.List[string]

    foreach ($keyName in $spec.Keys) {
        $expectedValue = [string]$spec[$keyName]
        $keyPath = "$safeBootRoot\$keyName"
        $exists = $false
        try {
            $exists = [bool](Test-Path -LiteralPath $keyPath)
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to inspect SafeBoot key ${keyName}: $_" -Level WARN
            if (-not $failureCodes.Contains('key-inspect-failed')) {
                $failureCodes.Add('key-inspect-failed')
            }
            continue
        }

        if (-not $exists) {
            $toCreate.Add([string]$keyName)
            continue
        }

        if (-not $ownedSet.Contains([string]$keyName)) {
            $preservedKeys.Add([string]$keyName)
            continue
        }

        try {
            $currentValue = Get-OpenPathSafeBootKeyDefaultValue -Path $keyPath
            if ([string]$currentValue -cne $expectedValue) {
                $toUpdate.Add([string]$keyName)
            }
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to read SafeBoot key default value for ${keyName}: $_" -Level WARN
            if (-not $failureCodes.Contains('key-read-failed')) {
                $failureCodes.Add('key-read-failed')
            }
        }
    }

    if ($toCreate.Count -gt 0) {
        $plannedLedger = New-Object System.Collections.Generic.List[string]
        foreach ($existingOwned in $ownedRaw) {
            $trimmed = ([string]$existingOwned).Trim()
            if (-not [string]::IsNullOrWhiteSpace($trimmed)) {
                $plannedLedger.Add($trimmed)
            }
        }
        foreach ($newKey in $toCreate) {
            $plannedLedger.Add([string]$newKey)
        }
        try {
            Write-OpenPathSafeBootCreatedKeys -Keys ([string[]]$plannedLedger.ToArray())
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to write SafeBoot AppControl ledger before creating keys: $_" -Level WARN
            $outcome.PreservedKeys = [string[]]$preservedKeys.ToArray()
            $outcome.FailureCode = 'ledger-write-failed'
            if ($PassThru) { return $outcome }
            return $false
        }
    }

    foreach ($keyName in $toCreate) {
        $expectedValue = [string]$spec[$keyName]
        $keyPath = "$safeBootRoot\$keyName"
        try {
            New-Item -Path $keyPath -Force -ErrorAction Stop | Out-Null
            Set-ItemProperty -LiteralPath $keyPath -Name '(default)' -Value $expectedValue -ErrorAction Stop
            $createdKeys.Add([string]$keyName)
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to create SafeBoot key ${keyName}: $_" -Level WARN
            if (-not $failureCodes.Contains('key-create-failed')) {
                $failureCodes.Add('key-create-failed')
            }
        }
    }

    foreach ($keyName in $toUpdate) {
        $expectedValue = [string]$spec[$keyName]
        $keyPath = "$safeBootRoot\$keyName"
        try {
            Set-ItemProperty -LiteralPath $keyPath -Name '(default)' -Value $expectedValue -ErrorAction Stop
            $updatedKeys.Add([string]$keyName)
        }
        catch {
            Write-OpenPathSafeBootLog "Failed to repair SafeBoot key ${keyName}: $_" -Level WARN
            if (-not $failureCodes.Contains('key-update-failed')) {
                $failureCodes.Add('key-update-failed')
            }
        }
    }

    $outcome.CreatedKeys = [string[]]$createdKeys.ToArray()
    $outcome.UpdatedKeys = [string[]]$updatedKeys.ToArray()
    $outcome.PreservedKeys = [string[]]$preservedKeys.ToArray()
    $outcome.Changed = ($createdKeys.Count -gt 0 -or $updatedKeys.Count -gt 0)
    $outcome.FailureCode = (@($failureCodes.ToArray()) -join ',')
    $outcome.Applied = ($failureCodes.Count -eq 0)

    if ($outcome.Changed) {
        Write-OpenPathSafeBootLog "SafeBoot Network AppControl keys synchronized (created=$($createdKeys.Count) updated=$($updatedKeys.Count) preserved=$($preservedKeys.Count))"
    }

    if ($PassThru) { return $outcome }
    return [bool]$outcome.Changed
}
