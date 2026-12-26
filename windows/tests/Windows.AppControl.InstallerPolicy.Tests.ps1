Describe 'AppControl.InstallerPolicy' {
    BeforeAll {
        $internalLib = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        . (Join-Path $internalLib 'AppControl.InstallerPolicy.ps1')
        $script:InstallerKey = 'Software\Policies\Microsoft\Windows\Installer'
    }

    Context 'With mocked PolicyStore commands' {
        BeforeEach {
            $script:logs = [System.Collections.Generic.List[object]]::new()
            $script:setCalls = [System.Collections.Generic.List[object]]::new()
            $script:removeCalls = [System.Collections.Generic.List[object]]::new()
            $script:setOutcome = [PSCustomObject]@{ Applied = $true; Changed = $true; RegistryChanged = $true; Owner = 'None'; GpoName = ''; FailureCode = '' }
            $script:removeOutcome = [PSCustomObject]@{ Removed = $true; Restored = $false; FailureCode = '' }
            $script:originalValue = [PSCustomObject]@{ InPol = $false; Type = [uint32]0; Data = [byte[]]@() }

            function global:Write-OpenPathLog {
                param([string]$Message, [string]$Level = 'INFO')
                $script:logs.Add([PSCustomObject]@{ Message = $Message; Level = $Level })
            }
            function global:Set-OpenPathManagedPolicyValue {
                param([string]$Key, [string]$ValueName, [string]$Type, [object]$Value)
                $script:setCalls.Add([PSCustomObject]@{ Key = $Key; ValueName = $ValueName; Type = $Type; Value = $Value })
                return $script:setOutcome
            }
            function global:Get-OpenPathPolicyStoreOriginal {
                param([string]$Key, [string]$ValueName)
                return $script:originalValue
            }
            function global:Remove-OpenPathManagedPolicyValue {
                param([string]$Key, [string]$ValueName)
                $script:removeCalls.Add([PSCustomObject]@{ Key = $Key; ValueName = $ValueName })
                return $script:removeOutcome
            }
        }

        AfterEach {
            Remove-Item Function:\Write-OpenPathLog, Function:\Set-OpenPathManagedPolicyValue, Function:\Get-OpenPathPolicyStoreOriginal, Function:\Remove-OpenPathManagedPolicyValue -ErrorAction SilentlyContinue
        }

        It 'writes DisableUserInstalls as DWord 1 in Enforced mode' {
            $outcome = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru

            $outcome.Applied | Should -BeTrue
            $outcome.Changed | Should -BeTrue
            $outcome.FailureCode | Should -Be ''
            $script:setCalls.Count | Should -Be 1
            $script:setCalls[0].Key | Should -Be $script:InstallerKey
            $script:setCalls[0].ValueName | Should -Be 'DisableUserInstalls'
            $script:setCalls[0].Type | Should -Be 'DWord'
            $script:setCalls[0].Value | Should -Be 1
            @($script:logs | Where-Object { $_.Message -like '*DisableUserInstalls written*' }).Count | Should -Be 1
        }

        It 'reports Changed false and stays silent when already converged' {
            $script:setOutcome = [PSCustomObject]@{ Applied = $true; Changed = $false; RegistryChanged = $false; Owner = 'LocalGpo'; GpoName = ''; FailureCode = '' }

            $outcome = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru

            $outcome.Applied | Should -BeTrue
            $outcome.Changed | Should -BeFalse
            $script:logs.Count | Should -Be 0
        }

        It 'reports Changed true when only the registry mirror changed' {
            $script:setOutcome = [PSCustomObject]@{ Applied = $true; Changed = $false; RegistryChanged = $true; Owner = 'LocalGpo'; GpoName = ''; FailureCode = '' }

            $outcome = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru

            $outcome.Applied | Should -BeTrue
            $outcome.Changed | Should -BeTrue
        }

        It 'refuses external owner without throwing (<Owner>)' -ForEach @(
            @{ Owner = 'DomainGpo'; GpoName = 'Corp MSI Policy' }
            @{ Owner = 'Mdm'; GpoName = '' }
        ) {
            $script:setOutcome = [PSCustomObject]@{ Applied = $false; Changed = $false; RegistryChanged = $false; Owner = $Owner; GpoName = $GpoName; FailureCode = 'policy-externally-managed' }

            { $script:out = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru } | Should -Not -Throw
            $script:out.Applied | Should -BeFalse
            $script:out.Changed | Should -BeFalse
            $script:out.FailureCode | Should -Be 'policy-externally-managed'
            @($script:logs | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*managed by $Owner*" }).Count | Should -Be 1
        }

        It 'reports gpt-ini-bump-failed with Changed true and Applied false' {
            $script:setOutcome = [PSCustomObject]@{ Applied = $false; Changed = $true; RegistryChanged = $false; Owner = 'LocalGpo'; GpoName = ''; FailureCode = 'gpt-ini-bump-failed' }

            $outcome = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru

            $outcome.Applied | Should -BeFalse
            $outcome.Changed | Should -BeTrue
            $outcome.FailureCode | Should -Be 'gpt-ini-bump-failed'
        }

        It 'removes owned policy in AuditOnly mode and skips unowned admin policy' {
            $auditOwned = Sync-OpenPathWindowsInstallerPolicy -Mode AuditOnly -PassThru
            $auditOwned.Applied | Should -BeTrue
            $auditOwned.Changed | Should -BeTrue
            $script:removeCalls.Count | Should -Be 1

            $script:originalValue = $null
            $auditUnowned = Sync-OpenPathWindowsInstallerPolicy -Mode AuditOnly -PassThru
            $auditUnowned.Applied | Should -BeTrue
            $auditUnowned.Changed | Should -BeFalse
            $auditUnowned.Skipped | Should -BeTrue
            $script:removeCalls.Count | Should -Be 1
        }

        It 'Remove-OpenPathWindowsInstallerPolicy reports failure codes and exceptions without throwing' {
            $script:removeOutcome = [PSCustomObject]@{ Removed = $false; Restored = $false; FailureCode = 'local-gpo-busy' }
            $failed = Remove-OpenPathWindowsInstallerPolicy -PassThru
            $failed.Complete | Should -BeFalse
            @($failed.FailureCodes) | Should -Contain 'local-gpo-busy'

            function global:Remove-OpenPathManagedPolicyValue { throw 'store exploded' }
            { $script:excResult = Remove-OpenPathWindowsInstallerPolicy -PassThru } | Should -Not -Throw
            $script:excResult.Complete | Should -BeFalse
            @($script:excResult.FailureCodes) | Should -Contain 'exception'
        }

        It 'handles missing PolicyStore commands without throwing' {
            Remove-Item Function:\Set-OpenPathManagedPolicyValue, Function:\Get-OpenPathPolicyStoreOriginal, Function:\Remove-OpenPathManagedPolicyValue -ErrorAction SilentlyContinue

            $syncOutcome = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru
            $syncOutcome.Applied | Should -BeFalse
            $syncOutcome.FailureCode | Should -Be 'policy-store-unavailable'

            $removeOutcome = Remove-OpenPathWindowsInstallerPolicy -PassThru
            $removeOutcome.Complete | Should -BeFalse
            @($removeOutcome.FailureCodes) | Should -Contain 'policy-store-unavailable'
        }
    }

    Context 'Integration with real PolicyStore.psm1 and temp Registry.pol' {
        BeforeAll {
            $libDir = Join-Path (Join-Path $PSScriptRoot '..') 'lib'
            . (Join-Path (Join-Path $libDir 'internal') 'PolicyStore.RegistryPol.ps1')
            Import-Module (Join-Path $libDir 'PolicyStore.psm1') -Force -Global -ErrorAction Stop
            $script:TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("openpath-msi-policy-" + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:TempRoot -Force | Out-Null
        }

        AfterAll {
            Remove-Variable -Name MSIPPaths, MSIPReg, MSIPKeys -Scope Global -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $script:TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        BeforeEach {
            $case = Join-Path $script:TempRoot ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $case 'Machine') -Force | Out-Null
            $global:MSIPPaths = [pscustomobject]@{
                RegistryPol = Join-Path (Join-Path $case 'Machine') 'Registry.pol'
                GptIni = Join-Path $case 'gpt.ini'
                Ledger = Join-Path $case 'ledger.json'
            }
            $global:MSIPReg = @{}
            $global:MSIPKeys = @{}

            Mock Get-OpenPathLocalGpoPaths { [pscustomobject]@{ RegistryPol = $global:MSIPPaths.RegistryPol; GptIni = $global:MSIPPaths.GptIni } } -ModuleName PolicyStore
            Mock Read-OpenPathPolicyStoreLedgerText {
                if ([System.IO.File]::Exists($global:MSIPPaths.Ledger)) { return [System.IO.File]::ReadAllText($global:MSIPPaths.Ledger) }
                return $null
            } -ModuleName PolicyStore
            Mock Write-OpenPathPolicyStoreLedgerText { param([string]$Text) [System.IO.File]::WriteAllText($global:MSIPPaths.Ledger, $Text) } -ModuleName PolicyStore
            Mock Write-OpenPathLog { } -ModuleName PolicyStore
            Mock Get-OpenPathPolicyValueOwner { [pscustomobject]@{ Owner = 'None'; GpoName = ''; Evidence = @() } } -ModuleName PolicyStore
            Mock Get-OpenPathPolicyRegistryProperties {
                param([string]$Key)
                $prefix = "$($Key.Trim('\'))|"
                @($global:MSIPReg.Keys | Where-Object { $_.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) } | ForEach-Object {
                    [pscustomobject]@{ Name = $_.Substring($prefix.Length); Value = $global:MSIPReg[$_] }
                })
            } -ModuleName PolicyStore
            Mock Test-Path { $global:MSIPKeys.ContainsKey("$Path") } -ModuleName PolicyStore -ParameterFilter { $LiteralPath -like 'HKLM:*' -or $Path -like 'HKLM:*' }
            Mock New-Item { $global:MSIPKeys["$Path"] = $true } -ModuleName PolicyStore -ParameterFilter { $Path -like 'HKLM:*' }
            Mock New-ItemProperty {
                param($Path, $Name, $PropertyType, $Value)
                $key = ("$Path" -replace '^HKLM:\\', '').Trim('\')
                $global:MSIPReg["$key|$Name"] = if ($PropertyType -eq 'DWord') { [int]$Value } else { $Value }
            } -ModuleName PolicyStore -ParameterFilter { $Path -like 'HKLM:*' }
            Mock Remove-ItemProperty {
                param($Path, $Name)
                $key = ("$Path" -replace '^HKLM:\\', '').Trim('\')
                $global:MSIPReg.Remove("$key|$Name")
            } -ModuleName PolicyStore -ParameterFilter { $Path -like 'HKLM:*' }
        }

        It 'round-trips absent -> Enforced (1) -> idempotent Enforced -> AuditOnly removes' {
            $first = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru
            $first.Applied | Should -BeTrue
            $first.Changed | Should -BeTrue
            (Get-OpenPathManagedPolicyValue -Key $script:InstallerKey -ValueName 'DisableUserInstalls').Value | Should -Be 1

            $second = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru
            $second.Applied | Should -BeTrue
            $second.Changed | Should -BeFalse

            $removed = Sync-OpenPathWindowsInstallerPolicy -Mode AuditOnly -PassThru
            $removed.Applied | Should -BeTrue
            $removed.Changed | Should -BeTrue
            (Get-OpenPathManagedPolicyValue -Key $script:InstallerKey -ValueName 'DisableUserInstalls').Source | Should -Be 'None'
        }

        It 'restores a pre-existing DisableUserInstalls value of 0 on removal' {
            $zero = ConvertTo-OpenPathRegistryPolData -Type DWord -Value 0
            Write-OpenPathRegistryPolFile -Path $global:MSIPPaths.RegistryPol -Entries @(
                [pscustomobject]@{ Key = $script:InstallerKey; ValueName = 'DisableUserInstalls'; Type = $zero.Type; Data = $zero.Data }
            )

            Sync-OpenPathWindowsInstallerPolicy -Mode Enforced | Should -BeTrue
            (Get-OpenPathManagedPolicyValue -Key $script:InstallerKey -ValueName 'DisableUserInstalls').Value | Should -Be 1

            $removal = Remove-OpenPathWindowsInstallerPolicy -PassThru
            $removal.Complete | Should -BeTrue
            $removal.Restored | Should -BeTrue
            (Get-OpenPathManagedPolicyValue -Key $script:InstallerKey -ValueName 'DisableUserInstalls').Value | Should -Be 0
        }

        It 'leaves a pre-existing admin DisableUserInstalls value of 1 intact on removal' {
            $one = ConvertTo-OpenPathRegistryPolData -Type DWord -Value 1
            Write-OpenPathRegistryPolFile -Path $global:MSIPPaths.RegistryPol -Entries @(
                [pscustomobject]@{ Key = $script:InstallerKey; ValueName = 'DisableUserInstalls'; Type = $one.Type; Data = $one.Data }
            )
            $global:MSIPReg["$($script:InstallerKey)|DisableUserInstalls"] = 1

            $sync = Sync-OpenPathWindowsInstallerPolicy -Mode Enforced -PassThru
            $sync.Applied | Should -BeTrue
            $sync.Changed | Should -BeFalse
            (Get-OpenPathPolicyStoreOriginal -Key $script:InstallerKey -ValueName 'DisableUserInstalls') | Should -BeNullOrEmpty

            $removal = Remove-OpenPathWindowsInstallerPolicy -PassThru
            $removal.Complete | Should -BeTrue
            @($removal.Skipped) | Should -Contain 'DisableUserInstalls'
            (Get-OpenPathManagedPolicyValue -Key $script:InstallerKey -ValueName 'DisableUserInstalls').Value | Should -Be 1
        }
    }
}
