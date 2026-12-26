Describe 'Classroom AppControl reconcile and public state' {
    BeforeAll {
        $script:InternalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $script:InternalPath 'AppControl.Catalog.ps1')
        . (Join-Path $script:InternalPath 'AppControl.ClassroomState.ps1')
        . (Join-Path $script:InternalPath 'AppControl.Posture.ps1')
        . (Join-Path $script:InternalPath 'Common.Whitelist.Sections.ps1')
        . (Join-Path $script:InternalPath 'EndpointPolicyState.ps1')
        . (Join-Path $script:InternalPath 'CapabilityStorage.ps1')
        if (-not (Get-Command Write-OpenPathLog -ErrorAction SilentlyContinue)) {
            function global:Write-OpenPathLog { param($Message, $Level) }
        }
        function global:Get-OpenPathRestrictedGroupSid { 'S-1-5-32-545' }
        if (-not (Get-Command Set-OpenPathNonAdminAppControl -ErrorAction SilentlyContinue)) {
            function global:Set-OpenPathNonAdminAppControl { param($OpenPathRoot, $Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications, $ActivationTimeoutSeconds) return $true }
        }
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('classroom-reconcile-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'data') -Force | Out-Null
        $script:WhitelistPath = Join-Path (Join-Path $script:Root 'data') 'whitelist.txt'
        $script:StalePath = Join-Path (Join-Path $script:Root 'data') 'stale-failsafe-state.json'
        $script:App = [pscustomobject]@{
            publisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
            productName   = 'VISUAL STUDIO CODE'
        }
        $script:Config = [pscustomobject]@{
            appControlProfile       = 'ManagedBrowserCompatibility'
            nonAdminAppControlMode  = 'Enforced'
            appControlCommitState   = 'committed'
            activeAppControlProfile = 'ManagedBrowserCompatibility'
            classroomAppControl     = [pscustomobject]@{
                available            = $true
                approvedApplications = @($script:App)
            }
        }
        Set-Content -LiteralPath $script:WhitelistPath -Value "## WHITELIST`nexample.org" -Encoding UTF8
    }

    It 'applies a changed classroom app list and hardens from free to class' {
        $script:setArgs = $null
        Mock Set-OpenPathNonAdminAppControl {
            param($OpenPathRoot, $Mode, $ApprovedBrowsers, $Profile, $ApplicationCatalog, $ClassroomApplications, $ActivationTimeoutSeconds)
            $script:setArgs = [pscustomobject]@{
                Root = $OpenPathRoot
                Mode = $Mode
                Applications = @($ClassroomApplications)
                Timeout = $ActivationTimeoutSeconds
            }
            return $true
        }
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState 'free' -ListHash 'old-hash'

        $result = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $script:Config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $result.Changed | Should -BeTrue
        $result.Applied | Should -BeTrue
        $result.Hardened | Should -BeTrue
        $result.DesiredState | Should -Be 'class'
        $script:setArgs.Mode | Should -Be 'Enforced'
        $script:setArgs.Timeout | Should -Be 6
        $script:setArgs.Applications[0].productName | Should -Be 'VISUAL STUDIO CODE'
        $saved = Read-OpenPathAppControlClassroomState -OpenPathRoot $script:Root
        $saved.DesiredState | Should -Be 'class'
        $saved.ListHash | Should -Be (Get-OpenPathClassroomApplicationListHash -Applications @($script:App))
    }

    It 'does not call Set when nothing changed' {
        $script:setCalls = 0
        Mock Set-OpenPathNonAdminAppControl { $script:setCalls++; return $true }
        $hash = Get-OpenPathClassroomApplicationListHash -Applications @($script:App)
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState 'class' -ListHash $hash

        $result = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $script:Config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $result.Changed | Should -BeFalse
        $script:setCalls | Should -Be 0
    }

    It 'never applies AppLocker when the operator disabled non-admin AppControl' {
        $script:setCalls = 0
        Mock Set-OpenPathNonAdminAppControl { $script:setCalls++; return $true }
        $config = $script:Config | Select-Object *
        $config | Add-Member -MemberType NoteProperty -Name enableNonAdminAppControl -Value $false -Force

        $result = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $result.Changed | Should -BeFalse
        $result.Applied | Should -BeFalse
        $script:setCalls | Should -Be 0
        Read-OpenPathAppControlClassroomState -OpenPathRoot $script:Root | Should -BeNullOrEmpty
    }

    It 'keeps class when the stale fail-safe is active even with a disabled whitelist' {
        Set-Content -LiteralPath $script:WhitelistPath -Value '#DESACTIVADO' -Encoding UTF8
        Set-Content -LiteralPath $script:StalePath -Value '{"enteredAt":"2026-12-18T00:00:00Z"}' -Encoding UTF8
        Mock Set-OpenPathNonAdminAppControl { return $true }
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState 'class' -ListHash (Get-OpenPathClassroomApplicationListHash -Applications @($script:App))

        $result = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $script:Config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $result.DesiredState | Should -Be 'class'
        $result.Changed | Should -BeFalse
    }

    It 'writes public student app-control.json without BOM with the expected fields' {
        $script:aclProfile = ''
        Mock Set-OpenPathCapabilityStorageAcl { $script:aclProfile = $Profile }
        $intent = Get-OpenPathAppControlIntent -Config $script:Config -ClassroomState ([pscustomobject]@{ DesiredState = 'class'; ListHash = 'h'; UpdatedAt = 'now' })

        Write-OpenPathStudentAppControlState -OpenPathRoot $script:Root -Intent $intent

        $path = Join-Path (Join-Path $script:Root 'student') 'app-control.json'
        Test-Path -LiteralPath $path -PathType Leaf | Should -BeTrue
        $bytes = [System.IO.File]::ReadAllBytes($path)
        if ($bytes.Length -ge 3) {
            (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) | Should -BeFalse
        }
        $state = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        $state.schemaVersion | Should -Be 1
        $state.featureAvailable | Should -BeTrue
        $state.state | Should -Be 'class'
        $state.restrictedGroupSid | Should -Be 'S-1-5-32-545'
        $state.approvedApplications[0].productName | Should -Be 'VISUAL STUDIO CODE'
        @($state.neverApprovableKeys) | Should -Contain 'GOOGLECHROME'
        $state.updatedAt | Should -Not -BeNullOrEmpty
        $script:aclProfile | Should -Be 'StudentStateRead'
    }

    It 'restores the previous classroom state and retries when applying AppLocker fails' {
        $script:setResult = $false
        $script:setCalls = 0
        Mock Set-OpenPathNonAdminAppControl {
            $script:setCalls++
            return $script:setResult
        }
        Write-OpenPathAppControlClassroomState -OpenPathRoot $script:Root -DesiredState 'free' -ListHash 'old-hash' -UpdatedAt '2026-12-18T10:00:00.0000000Z'
        $studentPath = Join-Path (Join-Path $script:Root 'student') 'app-control.json'

        $result = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $script:Config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $result.Changed | Should -BeTrue
        $result.Applied | Should -BeFalse
        $result.Hardened | Should -BeFalse
        $saved = Read-OpenPathAppControlClassroomState -OpenPathRoot $script:Root
        $saved.DesiredState | Should -Be 'free'
        $saved.ListHash | Should -Be 'old-hash'
        $saved.UpdatedAt | Should -Be '2026-12-18T10:00:00.0000000Z'
        if (Test-Path -LiteralPath $studentPath) {
            (Get-Content -LiteralPath $studentPath -Raw -Encoding UTF8 | ConvertFrom-Json).state | Should -Not -Be 'class'
        }

        $script:setResult = $true
        $second = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $script:Config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $script:setCalls | Should -Be 2
        $second.Changed | Should -BeTrue
        $second.Applied | Should -BeTrue
        $second.Hardened | Should -BeTrue
        (Read-OpenPathAppControlClassroomState -OpenPathRoot $script:Root).DesiredState | Should -Be 'class'
    }

    It 'removes the candidate classroom state when the first apply fails' {
        Mock Set-OpenPathNonAdminAppControl { return $false }

        $result = Invoke-OpenPathClassroomAppControlReconcile `
            -Config $script:Config -WhitelistPath $script:WhitelistPath `
            -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root

        $result.Changed | Should -BeTrue
        $result.Applied | Should -BeFalse
        $result.Hardened | Should -BeFalse
        Test-Path -LiteralPath (Get-OpenPathAppControlClassroomStatePath -OpenPathRoot $script:Root) | Should -BeFalse
    }

    It 'exposes the student capability storage slots and StudentStateRead ACL profile' {
        Get-OpenPathCapabilityStoragePath -Name StudentAppControlState -OpenPathRoot $script:Root |
            Should -Be (Join-Path $script:Root 'student\app-control.json')
        Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $script:Root |
            Should -Be (Join-Path $script:Root 'student\grace')
    }

    It 'syncs Windows Installer policy only after Set-OpenPathNonAdminAppControl succeeds' {
        $script:installerSyncModes = [System.Collections.Generic.List[string]]::new()
        function global:Sync-OpenPathWindowsInstallerPolicy {
            param([string]$Mode)
            $script:installerSyncModes.Add($Mode)
            return $true
        }
        try {
            $script:applyResult = $false
            Mock Set-OpenPathNonAdminAppControl { return $script:applyResult }
            $failed = Invoke-OpenPathClassroomAppControlReconcile `
                -Config $script:Config -WhitelistPath $script:WhitelistPath `
                -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root
            $failed.Applied | Should -BeFalse
            $script:installerSyncModes.Count | Should -Be 0

            $script:applyResult = $true
            $ok = Invoke-OpenPathClassroomAppControlReconcile `
                -Config $script:Config -WhitelistPath $script:WhitelistPath `
                -StaleFailsafeStatePath $script:StalePath -OpenPathRoot $script:Root
            $ok.Applied | Should -BeTrue
            @($script:installerSyncModes) | Should -Be @('Enforced')
        }
        finally {
            Remove-Item Function:\Sync-OpenPathWindowsInstallerPolicy -ErrorAction SilentlyContinue
        }
    }
}
