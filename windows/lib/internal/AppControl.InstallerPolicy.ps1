# Windows Installer hardening policy leaf for OpenPath AppControl.
# Manages HKLM\SOFTWARE\Policies\Microsoft\Windows\Installer\DisableUserInstalls
# through PolicyStore.psm1 so local GPO, registry mirror, external owner refusal
# and clean uninstall restoration work across all Windows editions.
# Dot-sourced by AppControl.psm1; also standalone dot-sourceable in tests.

function Get-OpenPathWindowsInstallerPolicyStoreKey {
    <#
    .SYNOPSIS
    Returns the PolicyStore key for Windows Installer machine policies.
    #>
    [CmdletBinding()]
    param()

    return 'Software\Policies\Microsoft\Windows\Installer'
}

function Get-OpenPathWindowsInstallerHardeningValueNames {
    <#
    .SYNOPSIS
    Returns the Windows Installer policy value names managed by OpenPath.
    #>
    [CmdletBinding()]
    param()

    return @('DisableUserInstalls')
}

function Write-OpenPathWindowsInstallerPolicyLog {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )

    if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
        Write-OpenPathLog $Message -Level $Level
    }
}

function Remove-OpenPathWindowsInstallerPolicy {
    <#
    .SYNOPSIS
    Removes OpenPath-owned Windows Installer hardening values via PolicyStore.
    .DESCRIPTION
    Only removes a value when PolicyStore recorded an original for it, so any
    pre-existing administrator policy is left untouched. Never throws.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [switch]$PassThru
    )

    $failureCodes = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]
    $removed = $false
    $restored = $false
    $valueNames = @(Get-OpenPathWindowsInstallerHardeningValueNames)

    if (-not $PSCmdlet.ShouldProcess('Windows Installer', 'Remove Windows Installer hardening policy')) {
        foreach ($valueName in $valueNames) {
            $skipped.Add([string]$valueName)
        }
        return [PSCustomObject]@{
            Complete = $true
            Removed = $false
            Restored = $false
            Skipped = [string[]]$skipped.ToArray()
            FailureCodes = [string[]]$failureCodes.ToArray()
        }
    }

    $hasOriginalCommand = [bool](Get-Command -Name 'Get-OpenPathPolicyStoreOriginal' -ErrorAction SilentlyContinue)
    $hasRemoveCommand = [bool](Get-Command -Name 'Remove-OpenPathManagedPolicyValue' -ErrorAction SilentlyContinue)
    if (-not $hasOriginalCommand -or -not $hasRemoveCommand) {
        Write-OpenPathWindowsInstallerPolicyLog 'Failed to remove Windows Installer hardening policy: policy-store-unavailable' -Level WARN
        $failureCodes.Add('policy-store-unavailable')
        return [PSCustomObject]@{
            Complete = $false
            Removed = $false
            Restored = $false
            Skipped = [string[]]$skipped.ToArray()
            FailureCodes = [string[]]$failureCodes.ToArray()
        }
    }

    $storeKey = Get-OpenPathWindowsInstallerPolicyStoreKey
    foreach ($valueName in $valueNames) {
        try {
            $original = Get-OpenPathPolicyStoreOriginal -Key $storeKey -ValueName $valueName
            if (-not $original) {
                $skipped.Add([string]$valueName)
                continue
            }
            $result = Remove-OpenPathManagedPolicyValue -Key $storeKey -ValueName $valueName
            if ($result -and $result.FailureCode) {
                Write-OpenPathWindowsInstallerPolicyLog "Could not remove Windows Installer policy ${valueName}: $($result.FailureCode)" -Level WARN
                $failureCodes.Add([string]$result.FailureCode)
                continue
            }
            $itemRemoved = [bool]($result -and $result.PSObject.Properties['Removed'] -and $result.Removed)
            $itemRestored = [bool]($result -and $result.PSObject.Properties['Restored'] -and $result.Restored)
            if ($itemRemoved) { $removed = $true }
            if ($itemRestored) { $restored = $true }
            if ($itemRemoved -or $itemRestored) {
                Write-OpenPathWindowsInstallerPolicyLog "Windows Installer policy $valueName removed"
            }
        }
        catch {
            Write-OpenPathWindowsInstallerPolicyLog "Failed to remove Windows Installer policy ${valueName}: $_" -Level WARN
            $failureCodes.Add('exception')
        }
    }

    return [PSCustomObject]@{
        Complete = ($failureCodes.Count -eq 0)
        Removed = [bool]$removed
        Restored = [bool]$restored
        Skipped = [string[]]$skipped.ToArray()
        FailureCodes = [string[]]$failureCodes.ToArray()
    }
}

function Sync-OpenPathWindowsInstallerPolicy {
    <#
    .SYNOPSIS
    Applies or clears OpenPath's Windows Installer hardening policy.
    .DESCRIPTION
    In Enforced mode sets DisableUserInstalls = 1 (DWord) through PolicyStore.
    In AuditOnly mode removes only OpenPath-owned values so pre-existing admin
    settings are preserved. Never throws.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidateSet('AuditOnly', 'Enforced')]
        [string]$Mode = 'Enforced',

        [switch]$PassThru
    )

    $outcome = [PSCustomObject]@{
        Applied = $false
        Changed = $false
        Mode = $Mode
        Skipped = $false
        FailureCode = ''
    }

    if (-not $PSCmdlet.ShouldProcess('Windows Installer', "Synchronize Windows Installer hardening policy in $Mode mode")) {
        $outcome.Skipped = $true
        if ($PassThru) { return $outcome }
        return $false
    }

    if ($Mode -eq 'AuditOnly') {
        $removal = Remove-OpenPathWindowsInstallerPolicy
        $outcome.Applied = [bool]$removal.Complete
        $outcome.Changed = ([bool]$removal.Removed -or [bool]$removal.Restored)
        $outcome.Skipped = (@($removal.Skipped).Count -gt 0 -and -not $outcome.Changed)
        $outcome.FailureCode = (@($removal.FailureCodes) -join ',')
        if ($PassThru) { return $outcome }
        return [bool]$outcome.Changed
    }

    if (-not (Get-Command -Name 'Set-OpenPathManagedPolicyValue' -ErrorAction SilentlyContinue)) {
        Write-OpenPathWindowsInstallerPolicyLog 'Failed to set Windows Installer policy DisableUserInstalls: policy-store-unavailable' -Level WARN
        $outcome.FailureCode = 'policy-store-unavailable'
        if ($PassThru) { return $outcome }
        return $false
    }

    try {
        $result = Set-OpenPathManagedPolicyValue `
            -Key (Get-OpenPathWindowsInstallerPolicyStoreKey) `
            -ValueName 'DisableUserInstalls' `
            -Type DWord `
            -Value 1

        if ($result.FailureCode -eq 'policy-externally-managed') {
            Write-OpenPathWindowsInstallerPolicyLog "Windows Installer policy DisableUserInstalls is managed by $($result.Owner) ($($result.GpoName)); OpenPath cannot write it" -Level WARN
            $outcome.FailureCode = 'policy-externally-managed'
            $outcome.Applied = $false
            $outcome.Changed = $false
        }
        elseif ($result.FailureCode -eq 'gpt-ini-bump-failed') {
            Write-OpenPathWindowsInstallerPolicyLog 'Windows Installer policy DisableUserInstalls was written but the local GPO version bump failed; Group Policy may not re-apply it' -Level WARN
            $outcome.FailureCode = 'gpt-ini-bump-failed'
            $outcome.Applied = $false
            $outcome.Changed = $true
        }
        elseif (-not $result.Applied) {
            Write-OpenPathWindowsInstallerPolicyLog "Failed to set Windows Installer policy DisableUserInstalls: $($result.FailureCode)" -Level WARN
            $outcome.FailureCode = [string]$result.FailureCode
            $outcome.Applied = $false
            $outcome.Changed = $false
        }
        else {
            $outcome.Applied = $true
            $outcome.Changed = ([bool]$result.Changed -or [bool]$result.RegistryChanged)
            if ($outcome.Changed) {
                Write-OpenPathWindowsInstallerPolicyLog 'Windows Installer policy DisableUserInstalls written'
            }
        }
    }
    catch {
        Write-OpenPathWindowsInstallerPolicyLog "Failed to set Windows Installer policy DisableUserInstalls: $_" -Level WARN
        $outcome.FailureCode = 'exception'
        $outcome.Applied = $false
        $outcome.Changed = $false
    }

    if ($PassThru) { return $outcome }
    return [bool]$outcome.Changed
}
