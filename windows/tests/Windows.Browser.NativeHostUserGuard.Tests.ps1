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
