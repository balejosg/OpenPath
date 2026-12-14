# Cleanup AppControl: shared, dependency-free leaf that inspects and removes
# OpenPath-managed AppLocker rules and the OpenPath-Restricted local group. It
# defines every OpenPath helper it calls and never logs; callers choose their
# error policy. The only module load is the on-demand AppControl owner module
# used by Invoke-OpenPathAppLockerFallbackRemoval. Dot-sourced by
# Installer.Cleanup.ps1 and Uninstall-OpenPath.ps1.

function Get-OpenPathManagedAppLockerRuleCount {
    <#
    .SYNOPSIS
        Counts OpenPath-managed AppLocker rules in PolicyXml or the local policy.
    .DESCRIPTION
        An explicit empty PolicyXml returns 0 without querying AppLocker. With
        the parameter omitted, Get-AppLockerPolicy -Local -Xml is queried; when
        the cmdlet is missing it returns -1 (ReturnMinusOne) or throws (Throw).
        Query or XML parse failures always throw manual-recovery guidance.
    #>
    param(
        [AllowNull()][string]$PolicyXml,
        [ValidateSet('ReturnMinusOne', 'Throw')][string]$WhenCmdletUnavailable = 'ReturnMinusOne'
    )

    # An unbound [string] parameter is '' (never $null), so test whether it was
    # passed rather than whether it is null.
    if (-not $PSBoundParameters.ContainsKey('PolicyXml')) {
        if (-not (Get-Command -Name Get-AppLockerPolicy -ErrorAction SilentlyContinue)) {
            if ($WhenCmdletUnavailable -eq 'Throw') {
                throw 'AppLocker policy cmdlet is unavailable; manual recovery is required.'
            }
            return -1
        }
        try {
            $PolicyXml = [string](Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
        }
        catch {
            throw 'Unable to inspect local AppLocker policy; manual recovery is required.'
        }
    }
    if ([string]::IsNullOrWhiteSpace($PolicyXml)) { return 0 }

    try {
        $policyDocument = [xml]$PolicyXml
    }
    catch {
        throw 'Unable to inspect local AppLocker policy; manual recovery is required.'
    }

    $count = 0
    foreach ($rule in @($policyDocument.SelectNodes('//*[@Name]'))) {
        if ($rule -is [System.Xml.XmlElement] -and $rule.GetAttribute('Name') -like 'OpenPath non-admin app control*') {
            $count++
        }
    }
    return $count
}

function Invoke-OpenPathAppLockerFallbackRemoval {
    <#
    .SYNOPSIS
        Removes OpenPath AppLocker rules through the AppControl owner module.
    .DESCRIPTION
        Skips without loading the module when no managed rules exist. Otherwise
        resolves the first AppControl.psm1 in ModuleCandidatePaths (default:
        the install root) and fails closed when it is missing or removal does
        not verify.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string[]]$ModuleCandidatePaths = @(),
        [ValidateSet('ReturnMinusOne', 'Throw')][string]$WhenCmdletUnavailable = 'ReturnMinusOne'
    )

    $ruleCount = Get-OpenPathManagedAppLockerRuleCount -WhenCmdletUnavailable $WhenCmdletUnavailable
    if ($ruleCount -eq 0) {
        return [PSCustomObject]@{
            RuleCount = 0
            Removed = $false
            Skipped = $true
        }
    }

    if ($null -eq $ModuleCandidatePaths -or @($ModuleCandidatePaths).Count -eq 0) {
        $ModuleCandidatePaths = @((Join-Path $OpenPathRoot 'lib\AppControl.psm1'))
    }

    $modulePath = ''
    foreach ($candidate in @($ModuleCandidatePaths)) {
        if ([string]::IsNullOrWhiteSpace([string]$candidate)) { continue }
        if (Test-Path -LiteralPath ([string]$candidate) -PathType Leaf) {
            $modulePath = [string]$candidate
            break
        }
    }
    if (-not $modulePath) {
        throw 'AppControl owner module is unavailable; manual recovery is required.'
    }

    Import-Module $modulePath -Force -Global -ErrorAction Stop
    if (-not (Remove-OpenPathNonAdminAppControl -OpenPathRoot $OpenPathRoot -Confirm:$false)) {
        throw 'Central AppControl removal did not verify; manual recovery is required.'
    }

    return [PSCustomObject]@{
        RuleCount = [int]$ruleCount
        Removed = $true
        Skipped = $false
    }
}

function Remove-OpenPathRestrictedLocalGroup {
    <#
    .SYNOPSIS
        Removes the OpenPath-Restricted local group when it exists.
    .DESCRIPTION
        A safe no-op when Get-LocalGroup is unavailable or the group does not
        exist. Removal failures are captured in Error and never thrown.
    #>
    param([string]$GroupName = 'OpenPath-Restricted')

    $result = [PSCustomObject]@{
        Existed = $false
        Removed = $false
        Error = ''
    }
    if (-not (Get-Command -Name Get-LocalGroup -ErrorAction SilentlyContinue)) { return $result }

    try {
        if (-not (Get-LocalGroup -Name $GroupName -ErrorAction SilentlyContinue)) { return $result }
    }
    catch {
        $result.Error = [string]$_
        return $result
    }

    $result.Existed = $true
    try {
        Remove-LocalGroup -Name $GroupName -ErrorAction Stop
        $result.Removed = $true
    }
    catch {
        $result.Error = [string]$_
    }
    return $result
}

function Test-OpenPathRestrictedLocalGroupPresent {
    <#
    .SYNOPSIS
        Returns true only when the local group can be queried and exists.
    #>
    param([string]$GroupName = 'OpenPath-Restricted')

    if (-not (Get-Command -Name Get-LocalGroup -ErrorAction SilentlyContinue)) { return $false }
    try {
        return [bool](Get-LocalGroup -Name $GroupName -ErrorAction SilentlyContinue)
    }
    catch {
        return $false
    }
}
