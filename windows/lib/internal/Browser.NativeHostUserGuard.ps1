# OpenPath Windows per-user HKU native-messaging-host guard.
# Verified in the 2026-12-25 Windows spike (VM 112): a SYSTEM-owned key at
# HKU\<SID>\Software\Mozilla\NativeMessagingHosts\whitelist_native_host with an
# explicit Deny (Delete, WriteKey, ChangePermissions, TakeOwnership) ACE blocks reg add, reg delete,
# CreateSubKey, and RegRenameKey/NtRenameKey on both NativeMessagingHosts and Mozilla,
# while SYSTEM can still enumerate and manage loaded HKEY_USERS hives live.

if (-not (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'CapabilityStorage.ps1')
}

function Get-OpenPathLoadedUserHiveSids {
    # Returns loaded non-system user SIDs under HKEY_USERS (mockable for tests).
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        return @()
    }
    try {
        return @(
            Get-ChildItem -LiteralPath 'Registry::HKEY_USERS' -ErrorAction Stop |
                ForEach-Object { [string]$_.PSChildName } |
                Where-Object {
                    $_ -match '^S-1-5-21-' -and
                    -not $_.EndsWith('_Classes', [System.StringComparison]::OrdinalIgnoreCase)
                }
        )
    }
    catch {
        return @()
    }
}

function Get-OpenPathLocalAdminSidsFromCmdlet {
    # Windows PowerShell throws here when the group holds a SID it cannot resolve.
    $adminGroup = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
    return @(
        Get-LocalGroupMember -Group $adminGroup.Name -ErrorAction Stop |
            Where-Object { $_.SID } |
            ForEach-Object { [string]$_.SID.Value }
    )
}

function Get-OpenPathLocalAdminSidsFromAdsi {
    # Lists the same members through ADSI, which tolerates unresolvable SIDs. The group
    # name is localized, so it is always resolved from the well-known SID.
    $groupSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
    $groupName = $groupSid.Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
    $group = [ADSI]"WinNT://$env:COMPUTERNAME/$groupName,group"
    return @(
        foreach ($member in @($group.Invoke('Members'))) {
            $sidBytes = $member.GetType().InvokeMember(
                'objectSid', [System.Reflection.BindingFlags]::GetProperty, $null, $member, $null)
            [System.Security.Principal.SecurityIdentifier]::new([byte[]]$sidBytes, 0).Value
        }
    )
}

function Get-OpenPathLocalAdminUserSids {
    # Returns SIDs of local Administrators (S-1-5-32-544) members (mockable for tests).
    # Throws when they cannot be read: an empty list would make every administrator look
    # like a student. The group is never really empty, so empty counts as unreadable.
    $failures = @()
    foreach ($reader in 'Get-OpenPathLocalAdminSidsFromCmdlet', 'Get-OpenPathLocalAdminSidsFromAdsi') {
        try {
            $sids = @(& $reader | Where-Object { $_ })
            if ($sids.Count -gt 0) { return $sids }
            $failures += "${reader}: empty"
        }
        catch {
            $failures += "${reader}: $($_.Exception.Message)"
        }
    }
    throw "Could not read the local administrators ($($failures -join '; '))"
}

function Get-OpenPathNativeHostUserDenyRights {
    # TakeOwnership is required: the hive grants the user FullControl by inheritance, and an
    # owner can always rewrite the permissions of the key.
    return [System.Security.AccessControl.RegistryRights]::WriteKey -bor
        [System.Security.AccessControl.RegistryRights]::Delete -bor
        [System.Security.AccessControl.RegistryRights]::ChangePermissions -bor
        [System.Security.AccessControl.RegistryRights]::TakeOwnership
}

function Get-OpenPathRestrictedGroupSidValue {
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        return ''
    }
    try {
        $group = Get-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction Stop
        if ($group -and $group.SID) { return [string]$group.SID.Value }
    }
    catch { }
    return ''
}

function Test-OpenPathNativeHostUserRegistryKey {
    param([Parameter(Mandatory = $true)][string]$RegistryPath)
    return (Test-Path -LiteralPath $RegistryPath -ErrorAction SilentlyContinue)
}

function Get-OpenPathNativeHostUserRegistryValue {
    param([Parameter(Mandatory = $true)][string]$RegistryPath)
    if (-not (Test-Path -LiteralPath $RegistryPath -ErrorAction SilentlyContinue)) {
        return $null
    }
    try {
        $item = Get-Item -LiteralPath $RegistryPath -ErrorAction Stop
        return [string]$item.GetValue('')
    }
    catch {
        return $null
    }
}

function Get-OpenPathNativeHostUserRegistryOwnerSid {
    param([Parameter(Mandatory = $true)][string]$RegistryPath)
    try {
        $acl = Get-Acl -LiteralPath $RegistryPath -ErrorAction Stop
        return ([string]$acl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value)
    }
    catch {
        return ''
    }
}

function Remove-OpenPathNativeHostUserRegistryKey {
    param([Parameter(Mandatory = $true)][string]$RegistryPath)
    if (Test-Path -LiteralPath $RegistryPath -ErrorAction SilentlyContinue) {
        Remove-Item -LiteralPath $RegistryPath -Recurse -Force -ErrorAction Stop
        return $true
    }
    return $false
}

function Set-OpenPathNativeHostUserPinnedRegistryKey {
    param(
        [Parameter(Mandatory = $true)][string]$Sid,
        [Parameter(Mandatory = $true)][string]$ManifestPath,
        [string]$RestrictedGroupSid = ''
    )

    $subKey = "$Sid\Software\Mozilla\NativeMessagingHosts\whitelist_native_host"
    $regPath = "Registry::HKEY_USERS\$subKey"
    $existed = Test-Path -LiteralPath $regPath -ErrorAction SilentlyContinue
    if (-not $existed) {
        New-Item -Path $regPath -Force -ErrorAction Stop | Out-Null
    }

    $rightsOpen = [System.Security.AccessControl.RegistryRights]::ReadPermissions -bor
        [System.Security.AccessControl.RegistryRights]::ChangePermissions -bor
        [System.Security.AccessControl.RegistryRights]::TakeOwnership
    $key = [Microsoft.Win32.Registry]::Users.OpenSubKey(
        $subKey,
        [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
        $rightsOpen
    )
    if (-not $key) {
        throw "Could not open $subKey to apply ACL"
    }
    try {
        $systemSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-18')
        $adminsSid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        $userSid = [System.Security.Principal.SecurityIdentifier]::new($Sid)

        # Take ownership and grant SYSTEM/Admins FullControl BEFORE writing (default),
        # so an existing key with a hostile Deny-SYSTEM ACE can still be reclaimed.
        if ($existed) {
            $ownerAcl = $key.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Owner)
            $ownerAcl.SetOwner($systemSid)
            $key.SetAccessControl($ownerAcl)
            $preAcl = $key.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
            foreach ($fullSid in @($systemSid, $adminsSid)) {
                $preAcl.AddAccessRule([System.Security.AccessControl.RegistryAccessRule]::new(
                        $fullSid,
                        [System.Security.AccessControl.RegistryRights]::FullControl,
                        [System.Security.AccessControl.InheritanceFlags]::ContainerInherit,
                        [System.Security.AccessControl.PropagationFlags]::None,
                        [System.Security.AccessControl.AccessControlType]::Allow
                    ))
            }
            $key.SetAccessControl($preAcl)
        }

        Set-ItemProperty -LiteralPath $regPath -Name '(default)' -Value $ManifestPath -ErrorAction Stop

        $acl = $key.GetAccessControl([System.Security.AccessControl.AccessControlSections]::All)
        $acl.SetOwner($systemSid)
        foreach ($fullSid in @($systemSid, $adminsSid)) {
            $acl.AddAccessRule([System.Security.AccessControl.RegistryAccessRule]::new(
                    $fullSid,
                    [System.Security.AccessControl.RegistryRights]::FullControl,
                    [System.Security.AccessControl.InheritanceFlags]::ContainerInherit,
                    [System.Security.AccessControl.PropagationFlags]::None,
                    [System.Security.AccessControl.AccessControlType]::Allow
                ))
        }
        $acl.AddAccessRule([System.Security.AccessControl.RegistryAccessRule]::new(
                $userSid,
                [System.Security.AccessControl.RegistryRights]::ReadKey,
                [System.Security.AccessControl.InheritanceFlags]::ContainerInherit,
                [System.Security.AccessControl.PropagationFlags]::None,
                [System.Security.AccessControl.AccessControlType]::Allow
            ))

        $denyRights = Get-OpenPathNativeHostUserDenyRights
        $denySids = @($Sid)
        if ($RestrictedGroupSid -and $RestrictedGroupSid -ne $Sid) {
            $denySids += $RestrictedGroupSid
        }
        foreach ($denySidText in $denySids) {
            $denySid = [System.Security.Principal.SecurityIdentifier]::new($denySidText)
            $acl.AddAccessRule([System.Security.AccessControl.RegistryAccessRule]::new(
                    $denySid,
                    $denyRights,
                    [System.Security.AccessControl.InheritanceFlags]::ContainerInherit,
                    [System.Security.AccessControl.PropagationFlags]::None,
                    [System.Security.AccessControl.AccessControlType]::Deny
                ))
        }
        $key.SetAccessControl($acl)
    }
    finally {
        $key.Close()
    }
}

function Write-OpenPathNativeHostUserGuardState {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][object]$State
    )

    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT -and $Path -match '^[A-Za-z]:\\') {
        throw "Refusing to write Windows drive path '$Path' on non-Windows host"
    }

    $parent = Split-Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
    }
    $json = $State | ConvertTo-Json -Depth 6 -Compress
    $tmp = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [System.IO.File]::Replace($tmp, $Path, [System.Management.Automation.Language.NullString]::Value)
        }
        else {
            Move-Item -LiteralPath $tmp -Destination $Path -Force -ErrorAction Stop
        }
    }
    catch {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
        throw
    }
    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT -and
        (Get-Command -Name 'Set-OpenPathCapabilityStorageAcl' -ErrorAction SilentlyContinue)) {
        try { Set-OpenPathCapabilityStorageAcl -Path $Path -Profile 'RestrictedRoot' | Out-Null } catch { }
    }
}

function Sync-OpenPathFirefoxNativeHostUserGuard {
    <#
    .SYNOPSIS
    Audits and pins whitelist_native_host in loaded non-admin HKEY_USERS hives.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$ManifestPath,
        [string]$OpenPathRoot = '',
        [switch]$PassThru
    )

    $result = [ordered]@{
        ScannedSids    = @()
        PinnedSids     = @()
        TamperedSids   = @()
        Wow6432Removed = @()
        TamperDetected = $false
        Errors         = @()
    }

    $errorsList = New-Object System.Collections.Generic.List[string]
    $adminSids = @()
    $adminsKnown = $true
    # Non-Windows hosts have neither user hives nor local groups to read.
    $loadedSids = @(Get-OpenPathLoadedUserHiveSids)
    if ($loadedSids.Count -gt 0) {
        try {
            $adminSids = @(Get-OpenPathLocalAdminUserSids)
        }
        catch {
            $adminsKnown = $false
            $errorsList.Add([string]$_.Exception.Message)
            if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Native host HKU guard: $($_.Exception.Message); only existing keys are repaired" -Level WARN
            }
        }
    }
    $restrictedGroupSid = Get-OpenPathRestrictedGroupSidValue
    $targetSids = @($loadedSids | Where-Object { $_ -and ($adminSids -notcontains $_) })
    if (-not $adminsKnown) {
        # Without the administrators list, only a hive that already holds the key is touched.
        $targetSids = @($targetSids | Where-Object {
                (Test-OpenPathNativeHostUserRegistryKey -RegistryPath "Registry::HKEY_USERS\$_\Software\Mozilla\NativeMessagingHosts\whitelist_native_host") -or
                (Test-OpenPathNativeHostUserRegistryKey -RegistryPath "Registry::HKEY_USERS\$_\Software\WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host")
            })
    }
    $result.ScannedSids = $targetSids

    $scannedList = New-Object System.Collections.Generic.List[string]
    $pinnedList = New-Object System.Collections.Generic.List[string]
    $tamperedList = New-Object System.Collections.Generic.List[string]
    $wowRemovedList = New-Object System.Collections.Generic.List[string]

    foreach ($sid in $targetSids) {
        $scannedList.Add($sid)
        $regularPath = "Registry::HKEY_USERS\$sid\Software\Mozilla\NativeMessagingHosts\whitelist_native_host"
        $wowPath = "Registry::HKEY_USERS\$sid\Software\WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host"
        try {
            if (Test-OpenPathNativeHostUserRegistryKey -RegistryPath $wowPath) {
                $null = Remove-OpenPathNativeHostUserRegistryKey -RegistryPath $wowPath
                $wowRemovedList.Add($sid)
                if (-not $tamperedList.Contains($sid)) { $tamperedList.Add($sid) }
                if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "native_host_user_override_detected: removed WOW6432Node override for $sid" -Level WARN
                }
            }

            $existingExists = Test-OpenPathNativeHostUserRegistryKey -RegistryPath $regularPath
            if ($existingExists) {
                $existingVal = Get-OpenPathNativeHostUserRegistryValue -RegistryPath $regularPath
                if ($null -ne $existingVal -and
                    -not [string]::Equals($existingVal.Trim(), $ManifestPath.Trim(), [System.StringComparison]::OrdinalIgnoreCase)) {
                    if (-not $tamperedList.Contains($sid)) { $tamperedList.Add($sid) }
                    if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                        Write-OpenPathLog "native_host_user_override_detected: replacing HKU override for $sid" -Level WARN
                    }
                }
            }

            Set-OpenPathNativeHostUserPinnedRegistryKey -Sid $sid -ManifestPath $ManifestPath -RestrictedGroupSid $restrictedGroupSid
            $pinnedList.Add($sid)
        }
        catch {
            $errorsList.Add("$sid`: $($_.Exception.Message)")
            if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Failed to guard HKU native host key for ${sid}: $_" -Level WARN
            }
        }
    }

    $result.ScannedSids = [string[]]$scannedList.ToArray()
    $result.PinnedSids = [string[]]$pinnedList.ToArray()
    $result.TamperedSids = [string[]]$tamperedList.ToArray()
    $result.Wow6432Removed = [string[]]$wowRemovedList.ToArray()
    $result.TamperDetected = ($tamperedList.Count -gt 0)
    $result.Errors = [string[]]$errorsList.ToArray()

    if ($result.TamperDetected) {
        try {
            $statePath = Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostUserGuardState -OpenPathRoot $OpenPathRoot
            Write-OpenPathNativeHostUserGuardState -Path $statePath -State ([ordered]@{
                    detectedAt     = [DateTimeOffset]::UtcNow.ToString('o')
                    tamperedSids   = $result.TamperedSids
                    wow6432Removed = $result.Wow6432Removed
                })
        }
        catch { }
    }

    if ($PassThru) { return [pscustomobject]$result }
    return ($errorsList.Count -eq 0)
}

function Get-OpenPathFirefoxNativeHostUserGuardTamperActive {
    <#
    .SYNOPSIS
    Returns true when a user HKU native-host override was detected within the TTL window.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = '',
        [int]$WindowHours = 24
    )

    try {
        $statePath = Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostUserGuardState -OpenPathRoot $OpenPathRoot
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { return $false }
        $state = Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if (-not $state -or -not $state.PSObject.Properties['detectedAt']) { return $false }
        $detectedAt = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse(
                [string]$state.detectedAt,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::RoundtripKind,
                [ref]$detectedAt
            )) {
            return $false
        }
        return ($detectedAt.ToUniversalTime().AddHours($WindowHours) -gt [DateTimeOffset]::UtcNow)
    }
    catch {
        return $false
    }
}

function Remove-OpenPathFirefoxNativeHostUserGuard {
    <#
    .SYNOPSIS
    Removes OpenPath-pinned HKU whitelist_native_host keys from loaded non-admin hives on uninstall.
    #>
    [CmdletBinding()]
    param(
        [string]$ManifestPath = '',
        [string]$OpenPathRoot = ''
    )

    # Only keys that OpenPath owns are removed below, so an unreadable list is safe here.
    $adminSids = @(try { Get-OpenPathLocalAdminUserSids } catch { })
    $loadedSids = @(Get-OpenPathLoadedUserHiveSids | Where-Object { $_ -and ($adminSids -notcontains $_) })
    foreach ($sid in $loadedSids) {
        $regularPath = "Registry::HKEY_USERS\$sid\Software\Mozilla\NativeMessagingHosts\whitelist_native_host"
        try {
            if (-not (Test-OpenPathNativeHostUserRegistryKey -RegistryPath $regularPath)) { continue }
            $ownerSid = Get-OpenPathNativeHostUserRegistryOwnerSid -RegistryPath $regularPath
            $value = Get-OpenPathNativeHostUserRegistryValue -RegistryPath $regularPath
            $matchesManifest = ($ManifestPath -and $value -and
                [string]::Equals($value.Trim(), $ManifestPath.Trim(), [System.StringComparison]::OrdinalIgnoreCase))
            if ($ownerSid -eq 'S-1-5-18' -or $matchesManifest) {
                $null = Remove-OpenPathNativeHostUserRegistryKey -RegistryPath $regularPath
            }
        }
        catch {
            if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Failed to remove pinned HKU native host key for ${sid}: $_" -Level WARN
            }
        }
    }

    try {
        $statePath = Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostUserGuardState -OpenPathRoot $OpenPathRoot
        if ($statePath -and (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            Remove-Item -LiteralPath $statePath -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }
    return $true
}
