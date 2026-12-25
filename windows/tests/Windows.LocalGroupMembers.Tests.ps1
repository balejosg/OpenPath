#Requires -Modules Pester

BeforeAll {
    $windowsRoot = Split-Path $PSScriptRoot -Parent
    . (Join-Path (Join-Path (Join-Path $windowsRoot 'lib') 'internal') 'LocalGroupMembers.ps1')
    function Get-LocalGroup { param($Name, $SID, $ErrorAction) }
    function Get-LocalGroupMember { param($Group, $SID, $ErrorAction) }
}

Describe 'Local group members' {
    It 'uses the cmdlet when it works and never touches ADSI' {
        Mock Get-LocalGroupMember { @([pscustomobject]@{ SID = [pscustomobject]@{ Value = 'S-1-5-21-1-2-3-1001' } }, [pscustomobject]@{ SID = 'S-1-5-21-1-2-3-1002' }, [pscustomobject]@{ SID = $null }) }
        Mock Get-OpenPathLocalGroupMemberSidsFromAdsi { throw 'must not be called' }
        Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted' | Should -Be @('S-1-5-21-1-2-3-1001', 'S-1-5-21-1-2-3-1002')
    }

    It 'reads the members through ADSI when one unresolvable SID breaks the cmdlet' {
        Mock Get-LocalGroupMember { throw 'Failed to compare two elements in the array.' }
        Mock Get-OpenPathLocalGroupMemberSidsFromAdsi { @('S-1-5-21-1-2-3-1001', 'S-1-5-21-9-9-9-9999') }
        Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted' | Should -Be @('S-1-5-21-1-2-3-1001', 'S-1-5-21-9-9-9-9999')
    }

    It 'returns nothing for an empty group but throws for an unreadable one' {
        Mock Get-LocalGroupMember { }
        @(Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted').Count | Should -Be 0
        Mock Get-LocalGroupMember { throw 'cmdlet failed' }
        Mock Get-OpenPathLocalGroupMemberSidsFromAdsi { throw 'adsi failed' }
        { Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted' } | Should -Throw '*cmdlet failed*adsi failed*'
    }

    It 'asks for the administrators group by its localized name' {
        Mock Get-LocalGroup { [pscustomobject]@{ Name = 'Administradores' } } -ParameterFilter { $SID -eq 'S-1-5-32-544' }
        Mock Get-LocalGroupMember { [pscustomobject]@{ SID = 'S-1-5-21-1-2-3-500' } } -ParameterFilter { $Group -eq 'Administradores' }
        Get-OpenPathLocalAdminUserSids | Should -Be 'S-1-5-21-1-2-3-500'
    }

    It 'treats an empty administrators list as unreadable' {
        Mock Get-LocalGroupMember { }
        { Get-OpenPathLocalAdminUserSids } | Should -Throw '*administrators*'
    }
}
