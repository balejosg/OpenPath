function Get-OpenPathCapabilityStorageRoot {
    # returns the data subdirectory under $OpenPathRoot, using the script-level root or C:\OpenPath as a fallback.
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        $OpenPathRoot = if ($script:OpenPathRoot) { $script:OpenPathRoot } else { 'C:\OpenPath' }
    }

    if ($OpenPathRoot -match '^[A-Za-z]:\\' -and -not (Test-Path ([System.IO.Path]::GetPathRoot($OpenPathRoot)) -ErrorAction SilentlyContinue)) {
        return "$OpenPathRoot\data"
    }

    return (Join-Path $OpenPathRoot 'data')
}

function Join-OpenPathCapabilityStoragePath {
    # joins two path segments; uses string concatenation when $Parent is on a drive root that does not exist on the current host.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Parent,
        [Parameter(Mandatory = $true)][string]$Child
    )

    if ($Parent -match '^[A-Za-z]:\\' -and -not (Test-Path ([System.IO.Path]::GetPathRoot($Parent)) -ErrorAction SilentlyContinue)) {
        return "$Parent\$Child"
    }

    return (Join-Path $Parent $Child)
}

function Get-OpenPathCapabilityStoragePath {
    # resolves the canonical filesystem path for the named capability store slot; env overrides take precedence for testability.
    [CmdletBinding()]
    param(
        [ValidateSet(
            'RuntimeDependencyQueue',
            'CaptivePortalRecoveryQueue',
            'CaptivePortalRecoveryResult',
            'CaptivePortalRecoveryProgress',
            'RuntimeDependencyOverlay',
            'RuntimeDependencyOverlayParent',
            'RuntimeDependencyWorkerState',
            'FirefoxNativeHostRoot',
            'FirefoxNativeHostState',
            'FirefoxNativeHostWhitelistMirror',
            'StudentAppControlState',
            'StudentAppGraceRoot',
            'PolicySigningKey',
            'FirefoxNativeHostSignedPolicy',
            'FirefoxNativeHostUserGuardState',
            'CaptivePortalPublicState',
            'DnsFailureModePublicState'
        )]
        [string]$Name,

        [string]$OpenPathRoot = ''
    )

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        $OpenPathRoot = if ($script:OpenPathRoot) { $script:OpenPathRoot } else { 'C:\OpenPath' }
    }

    switch ($Name) {
        'RuntimeDependencyQueue' {
            if ($env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH) {
                return $env:OPENPATH_RUNTIME_DEPENDENCY_QUEUE_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'runtime-dependency-queue')
        }
        'CaptivePortalRecoveryQueue' {
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'captive-portal-recovery-queue')
        }
        'CaptivePortalRecoveryResult' {
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'captive-portal-recovery-result')
        }
        'CaptivePortalRecoveryProgress' {
            if ($env:OPENPATH_CAPTIVE_PORTAL_RECOVERY_PROGRESS_PATH) {
                return $env:OPENPATH_CAPTIVE_PORTAL_RECOVERY_PROGRESS_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'captive-portal-recovery-progress')
        }
        'RuntimeDependencyOverlay' {
            if ($env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH) {
                return $env:OPENPATH_RUNTIME_DEPENDENCY_OVERLAY_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'runtime-dependency-overlay.json')
        }
        'RuntimeDependencyOverlayParent' {
            return (Split-Path (Get-OpenPathCapabilityStoragePath -Name RuntimeDependencyOverlay -OpenPathRoot $OpenPathRoot) -Parent)
        }
        'RuntimeDependencyWorkerState' {
            if ($env:OPENPATH_RUNTIME_DEPENDENCY_WORKER_STATE_PATH) {
                return $env:OPENPATH_RUNTIME_DEPENDENCY_WORKER_STATE_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'runtime-dependency-worker-state.json')
        }
        'FirefoxNativeHostRoot' {
            return (Join-OpenPathCapabilityStoragePath -Parent $OpenPathRoot -Child 'browser-extension\firefox\native')
        }
        'FirefoxNativeHostState' {
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostRoot -OpenPathRoot $OpenPathRoot) -Child 'native-state.json')
        }
        'FirefoxNativeHostWhitelistMirror' {
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostRoot -OpenPathRoot $OpenPathRoot) -Child 'whitelist.txt')
        }
        'StudentAppControlState' {
            return (Join-OpenPathCapabilityStoragePath -Parent $OpenPathRoot -Child 'student\app-control.json')
        }
        'CaptivePortalPublicState' {
            if ($env:OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH) {
                return $env:OPENPATH_CAPTIVE_PORTAL_PUBLIC_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'captive-portal-public.json')
        }
        'DnsFailureModePublicState' {
            if ($env:OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH) {
                return $env:OPENPATH_DNS_FAILURE_MODE_PUBLIC_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'dns-failure-mode-public.json')
        }
        'StudentAppGraceRoot' {
            return (Join-OpenPathCapabilityStoragePath -Parent $OpenPathRoot -Child 'student\grace')
        }
        'PolicySigningKey' {
            if ($env:OPENPATH_POLICY_SIGNING_KEY_PATH) {
                return $env:OPENPATH_POLICY_SIGNING_KEY_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'policy-signing-key.json')
        }
        'FirefoxNativeHostSignedPolicy' {
            if ($env:OPENPATH_SIGNED_POLICY_PATH) {
                return $env:OPENPATH_SIGNED_POLICY_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostRoot -OpenPathRoot $OpenPathRoot) -Child 'signed-policy.json')
        }
        'FirefoxNativeHostUserGuardState' {
            if ($env:OPENPATH_NATIVE_HOST_USER_GUARD_STATE_PATH) {
                return $env:OPENPATH_NATIVE_HOST_USER_GUARD_STATE_PATH
            }
            return (Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'native-host-user-guard.json')
        }
    }
}

function New-OpenPathCapabilityStorageAccessRule {
    # constructs a FileSystemAccessRule granting $Rights to $Identity with container/object inheritance for directories or None for files.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Identity,
        [Parameter(Mandatory = $true)][string]$Rights,
        [string]$InheritanceFlags = 'ContainerInherit,ObjectInherit',
        [string]$PropagationFlags = 'None'
    )

    $identityReference = if ($Identity -match '^S-\d-\d+(?:-\d+)+$') {
        New-Object System.Security.Principal.SecurityIdentifier($Identity)
    }
    else {
        New-Object System.Security.Principal.NTAccount($Identity)
    }
    $rightsValue = [System.Enum]::Parse([System.Security.AccessControl.FileSystemRights], $Rights)
    $inheritanceValue = [System.Enum]::Parse([System.Security.AccessControl.InheritanceFlags], $InheritanceFlags)
    $propagationValue = [System.Enum]::Parse([System.Security.AccessControl.PropagationFlags], $PropagationFlags)

    return [System.Security.AccessControl.FileSystemAccessRule]::new(
        $identityReference,
        $rightsValue,
        $inheritanceValue,
        $propagationValue,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
}

function Set-OpenPathCapabilityStorageAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('RestrictedRoot', 'RuntimeDependencyQueue', 'CaptivePortalRecoveryQueue', 'CaptivePortalRecoveryResultRead', 'BrowserExtensionRead', 'RuntimeDependencyRead', 'StudentStateRead')]
        [string]$Profile = 'RestrictedRoot'
    )

    $isContainer = (Test-Path -Path $Path -PathType Container -ErrorAction SilentlyContinue)
    $inheritanceFlags = if ($isContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }

    if ($Profile -eq 'RestrictedRoot') {
        # Use the inbox Windows ACL tool for the restricted profile. It accepts
        # portable SIDs directly and avoids PowerShell/.NET descriptor behavior
        # differences across Windows PowerShell and PowerShell 7.
        $icaclsPath = Join-Path $env:SystemRoot 'System32\icacls.exe'
        if (-not (Test-Path -LiteralPath $icaclsPath -PathType Leaf)) {
            throw 'Windows ACL tool is unavailable'
        }
        $systemGrant = if ($isContainer) { '*S-1-5-18:(OI)(CI)F' } else { '*S-1-5-18:(F)' }
        $administratorsGrant = if ($isContainer) { '*S-1-5-32-544:(OI)(CI)F' } else { '*S-1-5-32-544:(F)' }
        $icaclsArguments = @(
            $Path,
            '/inheritance:r',
            '/grant:r',
            $systemGrant,
            $administratorsGrant
        )
        & $icaclsPath @icaclsArguments 2>$null | Out-Null
        $icaclsExitCode = $LASTEXITCODE
        if ($icaclsExitCode -ne 0) {
            throw "Windows ACL tool failed with exit code $icaclsExitCode"
        }
        return
    }

    # Principals are SIDs: account names such as BUILTIN\Users are localized
    # (BUILTIN\Usuarios on Spanish Windows) and do not resolve elsewhere.
    # Both stop on failure: a grant that silently does not happen leaves students unable to read, with nothing logged.
    $acl = Get-Acl $Path -ErrorAction Stop
    if ($Profile -eq 'RuntimeDependencyQueue') {
        $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity 'S-1-5-32-545' -Rights 'Modify' -InheritanceFlags $inheritanceFlags))
    }
    elseif ($Profile -eq 'CaptivePortalRecoveryQueue') {
        $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity 'S-1-5-32-545' -Rights 'Modify' -InheritanceFlags $inheritanceFlags))
    }
    elseif ($Profile -eq 'CaptivePortalRecoveryResultRead') {
        $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity 'S-1-5-32-545' -Rights 'ReadAndExecute' -InheritanceFlags $inheritanceFlags))
    }
    elseif ($Profile -eq 'BrowserExtensionRead' -or $Profile -eq 'RuntimeDependencyRead' -or $Profile -eq 'StudentStateRead') {
        $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity 'S-1-5-32-545' -Rights 'ReadAndExecute' -InheritanceFlags $inheritanceFlags))
    }

    Set-Acl $Path $acl -ErrorAction Stop
}

function Test-OpenPathCapabilityStorageAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('RestrictedRoot', 'RuntimeDependencyQueue', 'CaptivePortalRecoveryQueue', 'CaptivePortalRecoveryResultRead', 'BrowserExtensionRead', 'RuntimeDependencyRead', 'StudentStateRead')]
        [string]$Profile = 'RestrictedRoot'
    )

    if (-not (Test-Path $Path -ErrorAction SilentlyContinue)) { return $false }

    $acl = Get-Acl $Path
    $rules = @($acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
    if ($Profile -eq 'RestrictedRoot') {
        $hasSystem = @($rules | Where-Object {
                ([string]$_.IdentityReference.Value) -eq 'S-1-5-18' -and
                ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl)
            }).Count -gt 0
        $hasAdmins = @($rules | Where-Object {
                ([string]$_.IdentityReference.Value) -eq 'S-1-5-32-544' -and
                ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::FullControl)
            }).Count -gt 0
        return ($hasSystem -and $hasAdmins)
    }

    $expectedRight = if ($Profile -in @('RuntimeDependencyQueue', 'CaptivePortalRecoveryQueue')) {
        [System.Security.AccessControl.FileSystemRights]::Modify
    }
    else {
        [System.Security.AccessControl.FileSystemRights]::ReadAndExecute
    }

    return (@($rules | Where-Object {
                ([string]$_.IdentityReference.Value) -eq 'S-1-5-32-545' -and
                ($_.FileSystemRights -band $expectedRight)
            }).Count -gt 0)
}

function Ensure-OpenPathCapabilityStorageDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [ValidateSet('None', 'RestrictedRoot', 'RuntimeDependencyQueue', 'CaptivePortalRecoveryQueue', 'CaptivePortalRecoveryResultRead', 'BrowserExtensionRead', 'RuntimeDependencyRead', 'StudentStateRead')]
        [string]$AclProfile = 'None',
        [switch]$ValidateAcl
    )

    if (-not (Test-Path $Path -ErrorAction SilentlyContinue)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }

    if ($AclProfile -ne 'None') {
        Set-OpenPathCapabilityStorageAcl -Path $Path -Profile $AclProfile
        if ($ValidateAcl -and -not (Test-OpenPathCapabilityStorageAcl -Path $Path -Profile $AclProfile)) {
            throw "Capability storage ACL validation failed for $Path ($AclProfile)"
        }
    }

    return $Path
}

function Set-OpenPathRuntimeDependencyReadAccess {
    <#
    .SYNOPSIS
    Ensures an agent-owned runtime-dependency file (overlay, worker state) is readable by the browser user.
    .DESCRIPTION
    The Firefox native host runs as the logged-in student user and must read the runtime
    dependency overlay and the resident worker state to answer readiness checks. Those files
    live under the restricted data root, so an explicit BUILTIN\Users read ACE is applied.
    Idempotent and best-effort: returns $true when the ACE is present or was applied.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        if (-not (Test-Path $Path -ErrorAction SilentlyContinue)) {
            return $false
        }
        if (Test-OpenPathCapabilityStorageAcl -Path $Path -Profile 'RuntimeDependencyRead') {
            return $true
        }
        Set-OpenPathCapabilityStorageAcl -Path $Path -Profile 'RuntimeDependencyRead'
        return $true
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Failed to grant runtime dependency read access for $Path : $_" -Level WARN
        }
        return $false
    }
}

function Set-OpenPathStudentGraceFileAcl {
    <#
    .SYNOPSIS
    Restricts a per-student grace state file to SYSTEM, Administrators and that user's SID.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][ValidatePattern('^S-\d-\d+(?:-\d+)+$')][string]$UserSid
    )

    $isContainer = Test-Path -Path $Path -PathType Container -ErrorAction SilentlyContinue
    $inheritanceFlags = if ($isContainer) { 'ContainerInherit,ObjectInherit' } else { 'None' }
    $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
    if ($acl.PSObject.Methods.Name -contains 'SetSecurityDescriptorSddlForm') {
        $acl.SetSecurityDescriptorSddlForm("O:SYG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;FR;;;$UserSid)")
    }
    else {
        if ($acl.PSObject.Methods.Name -contains 'SetAccessRuleProtection') {
            $acl.SetAccessRuleProtection($true, $false)
        }
        if ($acl.PSObject.Methods.Name -contains 'AddAccessRule') {
            $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity 'S-1-5-18' -Rights 'FullControl' -InheritanceFlags $inheritanceFlags))
            $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity 'S-1-5-32-544' -Rights 'FullControl' -InheritanceFlags $inheritanceFlags))
            $acl.AddAccessRule((New-OpenPathCapabilityStorageAccessRule -Identity $UserSid -Rights 'ReadAndExecute' -InheritanceFlags $inheritanceFlags))
        }
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}
