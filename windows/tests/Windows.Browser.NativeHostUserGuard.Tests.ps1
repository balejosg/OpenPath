#Requires -Modules Pester

BeforeAll {
    $script:RepoRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    . (Join-Path $script:RepoRoot 'windows\lib\internal\CapabilityStorage.ps1')
    . (Join-Path $script:RepoRoot 'windows\lib\internal\Browser.NativeHostUserGuard.ps1')
}

Describe 'Windows HKU native host user guard' {
    BeforeEach {
        $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-hkuguard-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:TempRoot 'data') -Force | Out-Null
        $script:ManifestPath = 'C:\OpenPath\browser-extension\firefox\native\whitelist_native_host.json'
    }

    AfterEach {
        if ($script:TempRoot -and (Test-Path -LiteralPath $script:TempRoot)) {
            Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'skips admin SIDs, detects overrides, removes WOW6432Node, and pins non-admin hives' {
        $studentSid = 'S-1-5-21-1-2-3-1000'
        $adminSid = 'S-1-5-21-1-2-3-1001'
        $script:PinnedCalls = @()
        $script:RemovedKeys = @()

        Mock Get-OpenPathLoadedUserHiveSids { return @($studentSid, $adminSid) }
        Mock Get-OpenPathLocalAdminUserSids { return @($adminSid) }
        Mock Get-OpenPathRestrictedGroupSidValue { return 'S-1-5-21-1-2-3-2000' }
        Mock Test-OpenPathNativeHostUserRegistryKey {
            param($RegistryPath)
            return ($RegistryPath -like "*$studentSid*")
        }
        Mock Get-OpenPathNativeHostUserRegistryValue {
            return 'C:\Users\student\evil.json'
        }
        Mock Remove-OpenPathNativeHostUserRegistryKey {
            param($RegistryPath)
            $script:RemovedKeys += $RegistryPath
            return $true
        }
        Mock Set-OpenPathNativeHostUserPinnedRegistryKey {
            param($Sid, $ManifestPath, $RestrictedGroupSid)
            $script:PinnedCalls += "$Sid|$ManifestPath|$RestrictedGroupSid"
        }

        $res = Sync-OpenPathFirefoxNativeHostUserGuard -ManifestPath $script:ManifestPath -OpenPathRoot $script:TempRoot -PassThru
        $res.ScannedSids | Should -Be @($studentSid)
        $res.PinnedSids | Should -Be @($studentSid)
        $res.TamperDetected | Should -BeTrue
        $res.TamperedSids | Should -Contain $studentSid
        $res.Wow6432Removed | Should -Contain $studentSid
        @($script:RemovedKeys | Where-Object { $_ -like '*WOW6432Node*' }).Count | Should -Be 1
        $script:PinnedCalls | Should -Contain "$studentSid|$($script:ManifestPath)|S-1-5-21-1-2-3-2000"
        Get-OpenPathFirefoxNativeHostUserGuardTamperActive -OpenPathRoot $script:TempRoot | Should -BeTrue
    }

    It 'denies students every right that could reopen the pinned key, ownership included' {
        $rights = Get-OpenPathNativeHostUserDenyRights
        foreach ($name in 'WriteKey', 'Delete', 'ChangePermissions', 'TakeOwnership') {
            $right = [System.Security.AccessControl.RegistryRights]$name
            ($rights -band $right) | Should -Be $right -Because $name
        }
        # Firefox must still be able to read the manifest path.
        ($rights -band [System.Security.AccessControl.RegistryRights]::QueryValues) | Should -Be 0
    }

    It 'falls back to ADSI when Get-LocalGroupMember cannot list the administrators' {
        Mock Get-OpenPathLocalAdminSidsFromCmdlet { throw 'Failed to compare two elements in the array.' }
        Mock Get-OpenPathLocalAdminSidsFromAdsi { @('S-1-5-21-1-2-3-500', 'S-1-5-21-1-2-3-1001') }
        Get-OpenPathLocalAdminUserSids | Should -Be @('S-1-5-21-1-2-3-500', 'S-1-5-21-1-2-3-1001')
    }

    It 'throws instead of reporting no administrators when neither reader works' {
        Mock Get-OpenPathLocalAdminSidsFromCmdlet { throw 'cmdlet failed' }
        Mock Get-OpenPathLocalAdminSidsFromAdsi { throw 'adsi failed' }
        { Get-OpenPathLocalAdminUserSids } | Should -Throw '*administrators*'
    }

    It 'treats an empty administrators list as unreadable' {
        Mock Get-OpenPathLocalAdminSidsFromCmdlet { }
        Mock Get-OpenPathLocalAdminSidsFromAdsi { }
        { Get-OpenPathLocalAdminUserSids } | Should -Throw '*administrators*'
    }

    It 'repairs existing keys but pins no new hive while the administrators are unknown' {
        $script:PinnedSids = @()
        Mock Get-OpenPathLoadedUserHiveSids { @('S-1-5-21-1-2-3-1000', 'S-1-5-21-1-2-3-1001') }
        Mock Get-OpenPathLocalAdminUserSids { throw 'administrators unreadable' }
        Mock Get-OpenPathRestrictedGroupSidValue { '' }
        Mock Test-OpenPathNativeHostUserRegistryKey {
            param($RegistryPath)
            $RegistryPath -like '*-1000\Software\Mozilla*'
        }
        Mock Get-OpenPathNativeHostUserRegistryValue { 'C:\Users\student\evil.json' }
        Mock Set-OpenPathNativeHostUserPinnedRegistryKey { param($Sid) $script:PinnedSids += $Sid }

        $res = Sync-OpenPathFirefoxNativeHostUserGuard -ManifestPath $script:ManifestPath -OpenPathRoot $script:TempRoot -PassThru

        $script:PinnedSids | Should -Be @('S-1-5-21-1-2-3-1000')
        $res.ScannedSids | Should -Be @('S-1-5-21-1-2-3-1000')
        $res.TamperDetected | Should -BeTrue
        $res.Errors.Count | Should -Be 1
    }

    It 'still cleans up on uninstall while the administrators are unknown' {
        $script:Removed = @()
        Mock Get-OpenPathLoadedUserHiveSids { @('S-1-5-21-1-2-3-1000') }
        Mock Get-OpenPathLocalAdminUserSids { throw 'administrators unreadable' }
        Mock Test-OpenPathNativeHostUserRegistryKey { $true }
        Mock Get-OpenPathNativeHostUserRegistryOwnerSid { 'S-1-5-18' }
        Mock Get-OpenPathNativeHostUserRegistryValue { $script:ManifestPath }
        Mock Remove-OpenPathNativeHostUserRegistryKey { param($RegistryPath) $script:Removed += $RegistryPath; $true }

        Remove-OpenPathFirefoxNativeHostUserGuard -ManifestPath $script:ManifestPath -OpenPathRoot $script:TempRoot | Should -BeTrue
        $script:Removed.Count | Should -Be 1
    }

    It 'removes only OpenPath-owned pinned keys on uninstall and clears tamper state' {
        $studentSid = 'S-1-5-21-1-2-3-1000'
        $script:Removed = @()
        Mock Get-OpenPathLoadedUserHiveSids { return @($studentSid) }
        Mock Get-OpenPathLocalAdminUserSids { return @() }
        Mock Test-OpenPathNativeHostUserRegistryKey { return $true }
        Mock Get-OpenPathNativeHostUserRegistryOwnerSid { return 'S-1-5-18' }
        Mock Get-OpenPathNativeHostUserRegistryValue { return $script:ManifestPath }
        Mock Remove-OpenPathNativeHostUserRegistryKey {
            param($RegistryPath)
            $script:Removed += $RegistryPath
            return $true
        }

        $statePath = Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostUserGuardState -OpenPathRoot $script:TempRoot
        @{ detectedAt = [DateTimeOffset]::UtcNow.ToString('o'); tamperedSids = @($studentSid) } |
            ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding UTF8

        Remove-OpenPathFirefoxNativeHostUserGuard -ManifestPath $script:ManifestPath -OpenPathRoot $script:TempRoot | Should -BeTrue
        $script:Removed.Count | Should -Be 1
        Test-Path -LiteralPath $statePath | Should -BeFalse
    }
}
