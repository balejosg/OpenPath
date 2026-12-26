Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "AppControl.SafeBoot leaf" {
    BeforeAll {
        $script:LeafPath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'AppControl.SafeBoot.ps1'
        . $script:LeafPath
        function Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') }
        $script:SafeBootRoot = Get-OpenPathSafeBootNetworkRegistryPath
        $script:LedgerPath = Get-OpenPathSafeBootLedgerRegistryPath
        $script:ExpectedSpec = [ordered]@{
            'AppID'             = 'Driver'
            'appid.sys'         = 'Driver'
            'applockerfltr'     = 'Driver'
            'applockerfltr.sys' = 'Driver'
            'AppIDSvc'          = 'Service'
            'FltMgr'            = 'Driver'
            'fltmgr.sys'        = 'Driver'
            'ProfSvc_Group'     = 'Driver Group'
        }
    }

    BeforeEach {
        $script:MockKeys = @{}
        $script:MockLedger = [string[]]@()
        $script:MockLedgerExists = $false
        $script:Ops = New-Object System.Collections.Generic.List[string]
        $script:Logs = New-Object System.Collections.Generic.List[string]
        $script:FailLedgerWrite = $false
        $script:FailRemoveKeys = @()
        $script:HklmPresent = $true
        $script:SafeBootRootExists = $true

        Mock Write-OpenPathLog {
            $script:Logs.Add("${Level}: $Message")
        }

        Mock Read-OpenPathSafeBootCreatedKeys {
            if (-not $script:MockLedgerExists) { return [string[]]@() }
            return [string[]]@($script:MockLedger)
        }

        Mock Write-OpenPathSafeBootCreatedKeys {
            $script:Ops.Add("ledger-write:$($Keys -join ',')")
            if ($script:FailLedgerWrite) {
                throw 'simulated ledger write failure'
            }
            $script:MockLedgerExists = $true
            $script:MockLedger = [string[]]@($Keys)
        }

        Mock Remove-OpenPathSafeBootLedger {
            $script:Ops.Add('ledger-remove')
            $script:MockLedgerExists = $false
            $script:MockLedger = [string[]]@()
        }

        Mock Get-OpenPathSafeBootKeyDefaultValue {
            $p = [string]$Path
            $name = $p.Substring($script:SafeBootRoot.Length + 1)
            return $script:MockKeys[$name]
        }

        Mock Test-Path {
            $p = [string](@($LiteralPath)[0])
            if ($p -eq 'HKLM:\') { return $script:HklmPresent }
            if ($p -eq $script:SafeBootRoot) { return $script:SafeBootRootExists }
            if ($p -eq $script:LedgerPath) { return $script:MockLedgerExists }
            if ($p -like "$($script:SafeBootRoot)\*") {
                $name = $p.Substring($script:SafeBootRoot.Length + 1)
                return $script:MockKeys.ContainsKey($name)
            }
            return $false
        }

        Mock New-Item {
            $p = [string](@($Path)[0])
            if ($p -like "$($script:SafeBootRoot)\*") {
                $name = $p.Substring($script:SafeBootRoot.Length + 1)
                $script:Ops.Add("key-create:$name")
                $script:MockKeys[$name] = ''
            }
        }

        Mock Set-ItemProperty {
            $p = [string](@($LiteralPath)[0])
            if ($p -like "$($script:SafeBootRoot)\*" -and $Name -eq '(default)') {
                $name = $p.Substring($script:SafeBootRoot.Length + 1)
                $script:Ops.Add("key-set:$name=$Value")
                $script:MockKeys[$name] = [string]$Value
            }
        }

        Mock Remove-Item {
            $p = [string](@($LiteralPath)[0])
            if ($p -like "$($script:SafeBootRoot)\*") {
                $name = $p.Substring($script:SafeBootRoot.Length + 1)
                $script:Ops.Add("key-remove:$name")
                if ($script:FailRemoveKeys -contains $name) {
                    throw "simulated remove failure for $name"
                }
                $script:MockKeys.Remove($name)
            }
        }
    }

    It "Defines the exact 8 SafeBoot Network keys and never targets SafeBoot Minimal" {
        $spec = Get-OpenPathSafeBootAppControlKeySpec
        $spec.Count | Should -Be 8
        foreach ($key in $script:ExpectedSpec.Keys) {
            $spec.Contains($key) | Should -BeTrue
            $spec[$key] | Should -Be $script:ExpectedSpec[$key]
        }
        $script:SafeBootRoot | Should -Match '\\SafeBoot\\Network$'
        Get-Content -LiteralPath $script:LeafPath -Raw | Should -Not -Match 'SafeBoot\\Minimal'
    }

    It "Writes the ledger before creating any key and fails closed when ledger write fails" {
        $script:FailLedgerWrite = $true
        $outcome = Sync-OpenPathSafeBootAppControl -PassThru

        $outcome.Applied | Should -BeFalse
        $outcome.Changed | Should -BeFalse
        $outcome.FailureCode | Should -Be 'ledger-write-failed'
        $outcome.CreatedKeys.Count | Should -Be 0
        @($script:Ops | Where-Object { $_ -like 'key-create:*' -or $_ -like 'key-set:*' }).Count | Should -Be 0
        $script:MockKeys.Count | Should -Be 0
    }

    It "Creates missing keys ledger-first and is idempotent on repeat sync" {
        $first = Sync-OpenPathSafeBootAppControl -PassThru
        $first.Applied | Should -BeTrue
        $first.Changed | Should -BeTrue
        $first.CreatedKeys.Count | Should -Be 8
        $first.UpdatedKeys.Count | Should -Be 0
        $first.PreservedKeys.Count | Should -Be 0
        $script:Ops[0] | Should -Match '^ledger-write:'

        $script:Ops.Clear()
        $script:Logs.Clear()
        $second = Sync-OpenPathSafeBootAppControl -PassThru
        $second.Applied | Should -BeTrue
        $second.Changed | Should -BeFalse
        $second.CreatedKeys.Count | Should -Be 0
        $second.UpdatedKeys.Count | Should -Be 0
        $script:Ops.Count | Should -Be 0
        $script:Logs.Count | Should -Be 0
    }

    It "Preserves pre-existing OS keys untouched even with unexpected values" {
        $script:MockKeys['FltMgr'] = 'Driver'
        $script:MockKeys['AppIDSvc'] = 'CustomService'

        $outcome = Sync-OpenPathSafeBootAppControl -PassThru
        $outcome.Applied | Should -BeTrue
        $outcome.Changed | Should -BeTrue
        @($outcome.PreservedKeys) | Should -Be @('AppIDSvc', 'FltMgr')
        $script:MockKeys['FltMgr'] | Should -Be 'Driver'
        $script:MockKeys['AppIDSvc'] | Should -Be 'CustomService'
        $script:MockLedger | Should -Not -Contain 'FltMgr'
        $script:MockLedger | Should -Not -Contain 'AppIDSvc'
        $script:MockLedger.Count | Should -Be 6
    }

    It "Repairs drifted default values only for owned keys" {
        $script:MockKeys['AppID'] = 'WrongValue'
        $script:MockKeys['FltMgr'] = 'CustomPreExisting'
        $script:MockLedgerExists = $true
        $script:MockLedger = @('AppID')

        $outcome = Sync-OpenPathSafeBootAppControl -PassThru
        $outcome.Applied | Should -BeTrue
        $outcome.Changed | Should -BeTrue
        @($outcome.UpdatedKeys) | Should -Be @('AppID')
        @($outcome.PreservedKeys) | Should -Be @('FltMgr')
        $script:MockKeys['AppID'] | Should -Be 'Driver'
        $script:MockKeys['FltMgr'] | Should -Be 'CustomPreExisting'
    }

    It "Skips cleanly when SafeBoot Network root is absent" {
        $script:SafeBootRootExists = $false
        $script:HklmPresent = $false
        $outcome = Sync-OpenPathSafeBootAppControl -PassThru
        $outcome.Skipped | Should -BeTrue
        $outcome.FailureCode | Should -Be ''
        $script:Logs.Count | Should -Be 0

        $script:HklmPresent = $true
        $outcome2 = Sync-OpenPathSafeBootAppControl -PassThru
        $outcome2.Skipped | Should -BeTrue
        $outcome2.FailureCode | Should -Be ''
        @($script:Logs | Where-Object { $_ -like 'WARN:*' }).Count | Should -Be 1
    }

    It "Removes owned keys when enableSafeBootAppControl is explicitly false" {
        Sync-OpenPathSafeBootAppControl -PassThru | Out-Null
        $script:MockKeys['BFE'] = 'Service'

        $config = [pscustomobject]@{ enableSafeBootAppControl = $false }
        $outcome = Sync-OpenPathSafeBootAppControl -Config $config -PassThru
        $outcome.Applied | Should -BeTrue
        $outcome.Changed | Should -BeTrue
        $script:MockLedgerExists | Should -BeFalse
        $script:MockKeys.ContainsKey('BFE') | Should -BeTrue
        $script:MockKeys['BFE'] | Should -Be 'Service'
        $script:MockKeys.ContainsKey('AppID') | Should -BeFalse
    }

    It "Refuses to remove non-allowlisted foreign keys from the ledger and retains them" {
        $script:MockKeys['AppID'] = 'Driver'
        $script:MockKeys['BFE'] = 'Service'
        $script:MockKeys['CryptSvc'] = 'Service'
        $script:MockLedgerExists = $true
        $script:MockLedger = @('AppID', 'BFE', 'CryptSvc')

        $removal = Remove-OpenPathSafeBootAppControl -PassThru
        $removal.Complete | Should -BeFalse
        @($removal.RemovedKeys) | Should -Be @('AppID')
        @($removal.RefusedKeys) | Should -Be @('BFE', 'CryptSvc')
        @($removal.RetainedKeys) | Should -Be @('BFE', 'CryptSvc')
        @($removal.FailureCodes) | Should -Contain 'foreign-key-refused'
        $script:MockKeys.ContainsKey('BFE') | Should -BeTrue
        $script:MockKeys.ContainsKey('CryptSvc') | Should -BeTrue
        $script:MockLedgerExists | Should -BeTrue
        @($script:MockLedger) | Should -Be @('BFE', 'CryptSvc')
    }

    It "Retains unremoved keys in the ledger on partial removal failure" {
        $script:MockKeys['AppID'] = 'Driver'
        $script:MockKeys['appid.sys'] = 'Driver'
        $script:MockLedgerExists = $true
        $script:MockLedger = @('AppID', 'appid.sys')
        $script:FailRemoveKeys = @('appid.sys')

        $removal = Remove-OpenPathSafeBootAppControl -PassThru
        $removal.Complete | Should -BeFalse
        @($removal.RemovedKeys) | Should -Be @('AppID')
        @($removal.RetainedKeys) | Should -Be @('appid.sys')
        @($removal.FailureCodes) | Should -Contain 'key-remove-failed'
        $script:MockLedgerExists | Should -BeTrue
        @($script:MockLedger) | Should -Be @('appid.sys')
    }
}
