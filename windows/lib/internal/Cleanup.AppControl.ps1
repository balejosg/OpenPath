# Cleanup AppControl: shared, dependency-free leaf that inspects and removes
# OpenPath-managed AppLocker rules and the OpenPath-Restricted local group. It
# defines every OpenPath helper it calls and never logs; callers choose their
# error policy. The only module load is the on-demand AppControl owner module
# used by Invoke-OpenPathAppLockerFallbackRemoval. Dot-sourced by
# Installer.Cleanup.ps1 and Uninstall-OpenPath.ps1.

function Test-OpenPathWindowsHomeEdition {
    <#
    .SYNOPSIS
        Returns true when the Windows edition is a Home SKU (Core, CoreSingleLanguage, etc.).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$EditionId
    )

    if (-not $PSBoundParameters.ContainsKey('EditionId')) {
        $EditionId = ''
        try {
            $currentVersion = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
            if ($currentVersion -and $currentVersion.PSObject.Properties['EditionID']) {
                $EditionId = [string]$currentVersion.EditionID
            }
        }
        catch {
            $EditionId = ''
        }
    }

    return ([string]$EditionId).Trim() -match '^Core'
}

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
            if (Test-OpenPathWindowsHomeEdition) {
                return 0
            }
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

function Test-OpenPathCleanupMdmClassNotFoundError {
    param([AllowNull()][object]$ErrorRecord)

    if ($null -eq $ErrorRecord) { return $false }
    $message = ''
    $fullyQualifiedId = ''
    if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) {
        if ($null -ne $ErrorRecord.Exception) {
            $message = [string]$ErrorRecord.Exception.Message
            if ($null -ne $ErrorRecord.Exception.InnerException) {
                $message = $message + ' ' + [string]$ErrorRecord.Exception.InnerException.Message
            }
        }
        $fullyQualifiedId = [string]$ErrorRecord.FullyQualifiedErrorId
    }
    elseif ($ErrorRecord.PSObject.Properties['Exception'] -and $null -ne $ErrorRecord.Exception) {
        $message = [string]$ErrorRecord.Exception.Message
        if ($ErrorRecord.PSObject.Properties['FullyQualifiedErrorId']) {
            $fullyQualifiedId = [string]$ErrorRecord.FullyQualifiedErrorId
        }
    }
    else {
        $message = [string]$ErrorRecord
    }
    if ([string]::IsNullOrWhiteSpace($message)) {
        $message = [string]$ErrorRecord
    }
    if ($message -match '(?i)(invalid class|WBEM_E_INVALID_CLASS|MI_RESULT_INVALID_CLASS|0x80041010)') { return $true }
    if ($fullyQualifiedId -match '(?i)(MI_RESULT_INVALID_CLASS|HRESULT 0x80041010|0x80041010)') { return $true }
    return $false
}

function Get-OpenPathManagedMdmAppLockerInstanceCount {
    <#
    .SYNOPSIS
        Counts AppLocker MDM bridge instances in the OpenPath group.
    .DESCRIPTION
        Runs in the caller context: SYSTEM sees the bridge, an elevated
        administrator normally does not. Returns -1 (ReturnMinusOne) or throws
        (Throw) when the CIM cmdlets are unavailable; a query failure throws
        manual-recovery guidance. Instances of other MDM groups are ignored.
    #>
    param(
        [ValidateSet('ReturnMinusOne', 'Throw')][string]$WhenCmdletUnavailable = 'ReturnMinusOne'
    )

    if (-not (Get-Command -Name 'Get-CimInstance' -ErrorAction SilentlyContinue)) {
        if ($WhenCmdletUnavailable -eq 'Throw') {
            throw 'MDM AppLocker bridge is unavailable; manual recovery is required.'
        }
        return -1
    }
    $namespace = 'root\cimv2\mdm\dmmap'
    $parentId = './Vendor/MSFT/AppLocker/ApplicationLaunchRestrictions/OpenPath'
    $requiredClasses = @(
        'MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03',
        'MDM_AppLocker_Script03',
        'MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03'
    )
    $optionalClasses = @(
        'MDM_AppLocker_MSI03',
        'MDM_AppLocker_DLL03'
    )
    $count = 0
    foreach ($className in $requiredClasses) {
        try {
            $instances = @(Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop)
        }
        catch {
            throw 'Unable to inspect OpenPath MDM AppLocker instances; manual recovery is required.'
        }
        foreach ($instance in $instances) {
            if ($null -eq $instance) { continue }
            if ($instance.PSObject.Properties['ParentID'] -and [string]$instance.ParentID -eq $parentId) {
                $count++
            }
        }
    }
    foreach ($className in $optionalClasses) {
        if (Get-Command -Name 'Get-CimClass' -ErrorAction SilentlyContinue) {
            try {
                $null = Get-CimClass -Namespace $namespace -ClassName $className -ErrorAction Stop
            }
            catch {
                if (Test-OpenPathCleanupMdmClassNotFoundError -ErrorRecord $_) { continue }
                throw 'Unable to inspect OpenPath MDM AppLocker instances; manual recovery is required.'
            }
        }
        try {
            $instances = @(Get-CimInstance -Namespace $namespace -ClassName $className -ErrorAction Stop)
        }
        catch {
            if (Test-OpenPathCleanupMdmClassNotFoundError -ErrorRecord $_) { continue }
            throw 'Unable to inspect OpenPath MDM AppLocker instances; manual recovery is required.'
        }
        foreach ($instance in $instances) {
            if ($null -eq $instance) { continue }
            if ($instance.PSObject.Properties['ParentID'] -and [string]$instance.ParentID -eq $parentId) {
                $count++
            }
        }
    }
    return $count
}

function Invoke-OpenPathAppLockerFallbackRemoval {
    <#
    .SYNOPSIS
        Removes OpenPath AppLocker rules and MDM bridge instances through the AppControl owner module.
    .DESCRIPTION
        Resolves the first AppControl.psm1 in ModuleCandidatePaths (default:
        the install root) when the local policy has managed rules or the MDM
        bridge may hold an OpenPath policy. The module removal handles both
        channels, including an elevated administrator that must use SYSTEM for
        the MDM bridge. Fails closed when the module is missing or removal does
        not verify.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string[]]$ModuleCandidatePaths = @(),
        [ValidateSet('ReturnMinusOne', 'Throw')][string]$WhenCmdletUnavailable = 'ReturnMinusOne'
    )

    $ruleCount = -1
    try {
        $ruleCount = Get-OpenPathManagedAppLockerRuleCount -WhenCmdletUnavailable 'ReturnMinusOne'
    }
    catch {
        throw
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

    if ($ruleCount -eq 0 -and -not $modulePath) {
        return [PSCustomObject]@{
            RuleCount = 0
            MdmPolicyPresent = $false
            Removed = $false
            Skipped = $true
        }
    }
    if (-not $modulePath) {
        if ($ruleCount -lt 0 -and $WhenCmdletUnavailable -ne 'Throw') {
            return [PSCustomObject]@{
                RuleCount = [int]$ruleCount
                MdmPolicyPresent = $false
                Removed = $false
                Skipped = $true
            }
        }
        if ($ruleCount -lt 0) {
            throw 'AppLocker policy cmdlet is unavailable; manual recovery is required.'
        }
        throw 'AppControl owner module is unavailable; manual recovery is required.'
    }

    Import-Module $modulePath -Force -Global -ErrorAction Stop
    if (Get-Command -Name 'Remove-OpenPathWindowsInstallerPolicy' -ErrorAction SilentlyContinue) {
        try { Remove-OpenPathWindowsInstallerPolicy | Out-Null } catch { }
    }
    if (Get-Command -Name 'Remove-OpenPathSafeBootAppControl' -ErrorAction SilentlyContinue) {
        try { Remove-OpenPathSafeBootAppControl | Out-Null } catch { }
    }
    $mdmPolicyPresent = $false
    if (Get-Command -Name 'Test-OpenPathAppControlMdmPolicyPresent' -ErrorAction SilentlyContinue) {
        try {
            $mdmPolicyPresent = [bool](Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot)
        }
        catch {
            $mdmPolicyPresent = $false
        }
    }
    if (($ruleCount -eq 0 -or $ruleCount -lt 0) -and -not $mdmPolicyPresent) {
        if ($ruleCount -lt 0 -and $WhenCmdletUnavailable -eq 'Throw') {
            throw 'AppLocker policy cmdlet is unavailable; manual recovery is required.'
        }
        return [PSCustomObject]@{
            RuleCount = [int]$ruleCount
            MdmPolicyPresent = $false
            Removed = $false
            Skipped = $true
        }
    }

    $removed = $false
    if (Get-Command -Name 'Remove-OpenPathNonAdminAppControl' -ErrorAction SilentlyContinue) {
        $removed = [bool](Remove-OpenPathNonAdminAppControl -OpenPathRoot $OpenPathRoot -Confirm:$false)
    }
    if (-not $removed) {
        $remainingRules = -1
        try {
            $remainingRules = Get-OpenPathManagedAppLockerRuleCount -WhenCmdletUnavailable 'ReturnMinusOne'
        }
        catch {
            $remainingRules = -1
        }
        $remainingMdm = $false
        if (Get-Command -Name 'Test-OpenPathAppControlMdmPolicyPresent' -ErrorAction SilentlyContinue) {
            try { $remainingMdm = [bool](Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot) } catch { $remainingMdm = $false }
        }
        if ($remainingRules -gt 0 -or $remainingMdm) {
            throw 'Central AppControl removal did not verify; manual recovery is required.'
        }
        if ($WhenCmdletUnavailable -eq 'Throw' -and $ruleCount -gt 0) {
            throw 'Central AppControl removal did not verify; manual recovery is required.'
        }
        return [PSCustomObject]@{
            RuleCount = [int]$ruleCount
            MdmPolicyPresent = [bool]$mdmPolicyPresent
            Removed = $false
            Skipped = $true
        }
    }

    return [PSCustomObject]@{
        RuleCount = [int]$ruleCount
        MdmPolicyPresent = [bool]$mdmPolicyPresent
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
