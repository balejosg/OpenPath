# Single owner of reading local group members. Leaf helper, no module state.
#
# Windows PowerShell's Get-LocalGroupMember fails for the whole group when one member is a
# SID it cannot resolve (a deleted or unreachable account). ADSI lists the same members and
# tolerates it. Verified on Windows 10 Pro 19044 on 2026-12-25.

function Get-OpenPathLocalGroupMemberSidsFromCmdlet {
    param([Parameter(Mandatory = $true)][string]$GroupName)

    foreach ($member in @(Get-LocalGroupMember -Group $GroupName -ErrorAction Stop)) {
        if ($null -eq $member -or -not $member.PSObject.Properties['SID'] -or $null -eq $member.SID) { continue }
        if ($member.SID.PSObject.Properties['Value']) { [string]$member.SID.Value } else { [string]$member.SID }
    }
}

function Get-OpenPathLocalGroupMemberSidsFromAdsi {
    param([Parameter(Mandatory = $true)][string]$GroupName)

    $group = [ADSI]"WinNT://$env:COMPUTERNAME/$GroupName,group"
    foreach ($member in @($group.Invoke('Members'))) {
        $sidBytes = $member.GetType().InvokeMember(
            'objectSid', [System.Reflection.BindingFlags]::GetProperty, $null, $member, $null)
        [System.Security.Principal.SecurityIdentifier]::new([byte[]]$sidBytes, 0).Value
    }
}

function Get-OpenPathLocalGroupMemberSids {
    # Returns the member SIDs, none for an empty group. Throws when neither reader works,
    # so that callers never mistake an unreadable group for an empty one.
    param([Parameter(Mandatory = $true)][string]$GroupName)

    try {
        return @(Get-OpenPathLocalGroupMemberSidsFromCmdlet -GroupName $GroupName | Where-Object { $_ })
    }
    catch {
        $cmdletError = $_.Exception.Message
    }
    try {
        return @(Get-OpenPathLocalGroupMemberSidsFromAdsi -GroupName $GroupName | Where-Object { $_ })
    }
    catch {
        throw "Could not read the members of ${GroupName} (Get-LocalGroupMember: $cmdletError; ADSI: $($_.Exception.Message))"
    }
}

function Get-OpenPathLocalAdminGroupName {
    # The name is localized, so it always comes from the well-known SID.
    try {
        $group = Get-LocalGroup -SID 'S-1-5-32-544' -ErrorAction Stop
        if ($group -and $group.PSObject.Properties['Name'] -and $group.Name) { return [string]$group.Name }
    }
    catch { }
    try {
        $sid = [System.Security.Principal.SecurityIdentifier]::new('S-1-5-32-544')
        return $sid.Translate([System.Security.Principal.NTAccount]).Value.Split('\')[-1]
    }
    catch {
        return 'Administrators'
    }
}

function Get-OpenPathLocalAdminUserSids {
    # Returns the SIDs of the local Administrators members. Throws when they cannot be read:
    # an empty list would make every administrator look like a student. The group is never
    # really empty, so empty counts as unreadable.
    $sids = @(Get-OpenPathLocalGroupMemberSids -GroupName (Get-OpenPathLocalAdminGroupName))
    if ($sids.Count -eq 0) {
        throw 'Could not read the local administrators (the group looks empty)'
    }
    return $sids
}
