Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Network bridge-filter neutralization" {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot ".." "lib"
        Import-Module "$modulePath\Network.psm1" -Force -Global -ErrorAction SilentlyContinue

        # The NetAdapter cmdlets only exist on Windows; stub them so the module's
        # Get-Command guards pass and Pester can intercept them with mocks.
        $script:createdCmdStubs = @()
        foreach ($cmd in @('Get-NetAdapter', 'Get-NetAdapterBinding', 'Disable-NetAdapterBinding', 'Enable-NetAdapterBinding')) {
            if (-not (Get-Command -Name $cmd -ErrorAction SilentlyContinue)) {
                Set-Item -Path "Function:\global:$cmd" -Value {
                    # Same parameter shape as the real cmdlets: a mock body only sees $Name.
                    [CmdletBinding()]
                    param([Alias('ifAlias', 'InterfaceAlias')][string[]]$Name, [string[]]$ComponentID, [switch]$Physical)
                } | Out-Null
                $script:createdCmdStubs += $cmd
            }
        }
    }

    AfterAll {
        foreach ($cmd in @($script:createdCmdStubs)) {
            Remove-Item -Path "Function:\global:$cmd" -ErrorAction SilentlyContinue
        }
    }

    Context "Get-OpenPathBridgeFilterCatalog" {
        It "Includes the id current VirtualBox registers" {
            @(Get-OpenPathBridgeFilterCatalog) | Should -Contain 'oracle_VBoxNetLwf'
        }

        It "Keeps the older VirtualBox and VMware bridge component ids" {
            $catalog = @(Get-OpenPathBridgeFilterCatalog)
            foreach ($id in @('VBoxNetLwf', 'VBoxNetFlt', 'sun_VBoxNetFlt', 'VMnetBridge', 'vmware_bridge')) {
                $catalog | Should -Contain $id
            }
        }
    }

    Context "Get-OpenPathAdaptersWithBridgeFilters" {
        BeforeEach {
            Mock Write-OpenPathLog { } -ModuleName Network
            Mock Get-NetAdapter {
                @([PSCustomObject]@{ Name = 'Ethernet'; Status = 'Up' })
            } -ModuleName Network
        }

        It "Detects an enabled bridge filter on a physical adapter and ignores ordinary bindings" {
            Mock Get-NetAdapterBinding {
                @(
                    [PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $true },
                    [PSCustomObject]@{ ComponentID = 'ms_tcpip'; Enabled = $true }
                )
            } -ModuleName Network

            $result = @(Get-OpenPathAdaptersWithBridgeFilters)
            $result.Count | Should -Be 1
            $result[0].Name | Should -Be 'Ethernet'
            $result[0].ComponentIds | Should -Contain 'oracle_VBoxNetLwf'
            $result[0].ComponentIds | Should -Not -Contain 'ms_tcpip'
        }

        It "Ignores a bridge filter that is already disabled" {
            Mock Get-NetAdapterBinding {
                @([PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $false })
            } -ModuleName Network

            @(Get-OpenPathAdaptersWithBridgeFilters).Count | Should -Be 0
        }

        It "Respects the adapter-name allowlist" {
            Mock Get-NetAdapterBinding {
                @([PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $true })
            } -ModuleName Network

            @(Get-OpenPathAdaptersWithBridgeFilters -Allowlist @('Ethernet')).Count | Should -Be 0
        }

        It "Respects the component-id allowlist" {
            Mock Get-NetAdapterBinding {
                @([PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $true })
            } -ModuleName Network

            @(Get-OpenPathAdaptersWithBridgeFilters -Allowlist @('oracle_VBoxNetLwf')).Count | Should -Be 0
        }

        It "Detects extra component ids supplied via configuration" {
            Mock Get-NetAdapterBinding {
                @([PSCustomObject]@{ ComponentID = 'custom_bridge'; Enabled = $true })
            } -ModuleName Network

            $result = @(Get-OpenPathAdaptersWithBridgeFilters -ExtraComponentIds @('custom_bridge'))
            $result.Count | Should -Be 1
            $result[0].ComponentIds | Should -Contain 'custom_bridge'
        }
    }

    Context "Disable-OpenPathBridgeFilters" {
        BeforeEach {
            Mock Write-OpenPathLog { } -ModuleName Network
            Mock Save-OpenPathOriginalBridgeFilterSnapshot { $true } -ModuleName Network
            Mock Get-NetAdapter { @([PSCustomObject]@{ Name = 'Ethernet'; Status = 'Up' }) } -ModuleName Network
            Mock Get-NetAdapterBinding { @([PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $true }) } -ModuleName Network
            Mock Disable-NetAdapterBinding { } -ModuleName Network
        }

        It "Saves a snapshot and unbinds the detected bridge filter" {
            Disable-OpenPathBridgeFilters -Confirm:$false

            Should -Invoke -CommandName Save-OpenPathOriginalBridgeFilterSnapshot -ModuleName Network -Times 1
            Should -Invoke -CommandName Disable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly
        }

        It "Does not unbind an allowlisted adapter" {
            Disable-OpenPathBridgeFilters -Allowlist @('Ethernet') -Confirm:$false

            Should -Invoke -CommandName Disable-NetAdapterBinding -ModuleName Network -Times 0 -Exactly
        }
    }

    Context "Snapshot save and restore round-trip" {
        It "Persists the original enabled state and restores only the filters that were enabled" {
            $snapshotPath = Join-Path $TestDrive 'original-bridge-filters.json'
            Mock Write-OpenPathLog { } -ModuleName Network
            Mock Get-NetAdapter { @([PSCustomObject]@{ Name = 'Ethernet' }) } -ModuleName Network
            Mock Get-NetAdapterBinding {
                @(
                    [PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $true },
                    [PSCustomObject]@{ ComponentID = 'VMnetBridge'; Enabled = $false }
                )
            } -ModuleName Network

            Save-OpenPathOriginalBridgeFilterSnapshot -Path $snapshotPath | Should -BeTrue
            Test-Path $snapshotPath | Should -BeTrue
            @((Get-Content $snapshotPath -Raw | ConvertFrom-Json).bindings).Count | Should -Be 2

            Mock Enable-NetAdapterBinding { } -ModuleName Network
            Restore-OpenPathOriginalBridgeFilters -Path $snapshotPath -Confirm:$false

            # Only the one filter that was enabled before OpenPath touched it is re-enabled.
            Should -Invoke -CommandName Enable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly
        }
    }

    Context "Existing snapshot gains missing bindings" {
        BeforeEach {
            $script:snapshotPath = Join-Path $TestDrive "snapshot-$([guid]::NewGuid()).json"
            # Written by the older catalog: no oracle_VBoxNetLwf entry.
            $script:oldSnapshot = '{"version":1,"bindings":[{"InterfaceAlias":"Ethernet","ComponentId":"VMnetBridge","Enabled":true}]}'
            Set-Content -Path $script:snapshotPath -Value $script:oldSnapshot -Encoding UTF8
            $script:enabled = @{ 'oracle_VBoxNetLwf' = $true; 'VMnetBridge' = $false }

            Mock Write-OpenPathLog { } -ModuleName Network
            Mock Get-OpenPathBridgeFilterSnapshotPath { $script:snapshotPath } -ModuleName Network
            Mock Get-NetAdapter { @([PSCustomObject]@{ Name = 'Ethernet'; Status = 'Up' }) } -ModuleName Network
            Mock Get-NetAdapterBinding {
                foreach ($id in @($script:enabled.Keys)) {
                    [PSCustomObject]@{ ComponentID = $id; Enabled = $script:enabled[$id] }
                }
            } -ModuleName Network
            Mock Disable-NetAdapterBinding {
                $script:snapshotAtDisable = Get-Content $script:snapshotPath -Raw
                $script:enabled[[string]$ComponentID] = $false
            } -ModuleName Network
            Mock Enable-NetAdapterBinding { } -ModuleName Network
        }

        It "Adds the missing pair with its current state and leaves recorded entries alone" {
            Save-OpenPathOriginalBridgeFilterSnapshot | Should -BeTrue

            $bindings = @((Get-Content $script:snapshotPath -Raw | ConvertFrom-Json).bindings)
            $bindings.Count | Should -Be 2
            ($bindings | Where-Object ComponentId -eq 'VMnetBridge').Enabled | Should -BeTrue
            ($bindings | Where-Object ComponentId -eq 'oracle_VBoxNetLwf').Enabled | Should -BeTrue
        }

        It "Records a missing pair that is already disabled as disabled" {
            $script:enabled['oracle_VBoxNetLwf'] = $false

            Save-OpenPathOriginalBridgeFilterSnapshot | Should -BeTrue

            $bindings = @((Get-Content $script:snapshotPath -Raw | ConvertFrom-Json).bindings)
            $bindings.Count | Should -Be 2
            ($bindings | Where-Object ComponentId -eq 'oracle_VBoxNetLwf').Enabled | Should -BeFalse
        }

        It "Does not write the file when nothing is missing" {
            $script:enabled.Remove('oracle_VBoxNetLwf')
            $before = Get-Content $script:snapshotPath -Raw

            Save-OpenPathOriginalBridgeFilterSnapshot | Should -BeTrue

            Get-Content $script:snapshotPath -Raw | Should -BeExactly $before
        }

        It "Rewrites the whole snapshot with -Force" {
            Save-OpenPathOriginalBridgeFilterSnapshot -Force | Should -BeTrue

            $bindings = @((Get-Content $script:snapshotPath -Raw | ConvertFrom-Json).bindings)
            ($bindings | Where-Object ComponentId -eq 'VMnetBridge').Enabled | Should -BeFalse
        }

        It "Records the state before disabling and restores it on uninstall" {
            Disable-OpenPathBridgeFilters -Confirm:$false

            $recorded = @(($script:snapshotAtDisable | ConvertFrom-Json).bindings)
            ($recorded | Where-Object ComponentId -eq 'oracle_VBoxNetLwf').Enabled | Should -BeTrue

            # A later watchdog cycle must not turn the recorded state into the disabled one.
            Save-OpenPathOriginalBridgeFilterSnapshot | Should -BeTrue
            Restore-OpenPathOriginalBridgeFilters -Confirm:$false

            Should -Invoke -CommandName Enable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly -ParameterFilter {
                [string]$ComponentID -eq 'oracle_VBoxNetLwf'
            }
        }

        It "Records a configured extra component id before disabling it" {
            $script:enabled = @{ 'custom_bridge' = $true }

            Disable-OpenPathBridgeFilters -ExtraComponentIds @('custom_bridge') -Confirm:$false

            $recorded = @(($script:snapshotAtDisable | ConvertFrom-Json).bindings)
            ($recorded | Where-Object ComponentId -eq 'custom_bridge').Enabled | Should -BeTrue
        }

        It "Still disables and keeps the file when the snapshot is <Name>" -ForEach @(
            @{ Name = 'corrupt'; Content = '{"version":1,"bindings":[' },
            @{ Name = 'empty'; Content = '' },
            @{ Name = 'without bindings'; Content = '{"version":1}' }
        ) {
            Set-Content -Path $script:snapshotPath -Value $Content -NoNewline

            Disable-OpenPathBridgeFilters -Confirm:$false

            Should -Invoke -CommandName Disable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly
            "$(Get-Content $script:snapshotPath -Raw)" | Should -BeExactly $Content
            Save-OpenPathOriginalBridgeFilterSnapshot | Should -BeFalse
        }

        It "Keeps the previous snapshot and still disables when the write fails" {
            Mock Write-OpenPathLog { } -ModuleName Common
            Mock Invoke-OpenPathAtomicFileReplace { throw [System.IO.IOException]::new('disk full') } -ModuleName Common
            $before = Get-Content $script:snapshotPath -Raw

            Save-OpenPathOriginalBridgeFilterSnapshot | Should -BeFalse
            Disable-OpenPathBridgeFilters -Confirm:$false

            Should -Invoke -CommandName Disable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly
            Get-Content $script:snapshotPath -Raw | Should -BeExactly $before
            @(Get-ChildItem "$($script:snapshotPath).*").Count | Should -Be 0
        }

        It "Writes <Count> binding(s) as an array, with a BOM and no leftover files" -ForEach @(
            @{ Count = 0; Ids = @() },
            @{ Count = 1; Ids = @('oracle_VBoxNetLwf') }
        ) {
            $script:enabled = @{}
            foreach ($id in $Ids) { $script:enabled[$id] = $true }

            Save-OpenPathOriginalBridgeFilterSnapshot -Force | Should -BeTrue

            $text = Get-Content $script:snapshotPath -Raw
            $text | Should -Match '"bindings":\s*\['
            $payload = $text | ConvertFrom-Json
            $payload.version | Should -Be 1
            @($payload.bindings).Count | Should -Be $Count
            # Windows PowerShell 5.1 reads BOM-less files as ANSI and would mangle adapter names.
            ([System.IO.File]::ReadAllBytes($script:snapshotPath)[0..2] -join ',') | Should -Be '239,187,191'
            @(Get-ChildItem "$($script:snapshotPath).*").Count | Should -Be 0
        }

        It "Records, disables and restores the same filter on each adapter separately" {
            # Built from code points so the file stays ASCII.
            $script:secondAlias = "Conexi$([char]0x00F3)n de $([char]0x00E1)rea local"
            Set-Content -Path $script:snapshotPath -Encoding UTF8 -Value '{"version":1,"bindings":[{"InterfaceAlias":"Ethernet","ComponentId":"oracle_VBoxNetLwf","Enabled":true}]}'
            $script:enabledByAlias = @{ 'Ethernet' = $true; $script:secondAlias = $true }
            Mock Get-NetAdapter {
                @('Ethernet', $script:secondAlias) | ForEach-Object { [PSCustomObject]@{ Name = $_; Status = 'Up' } }
            } -ModuleName Network
            Mock Get-NetAdapterBinding {
                [PSCustomObject]@{ ComponentID = 'oracle_VBoxNetLwf'; Enabled = $script:enabledByAlias[[string]$Name] }
            } -ModuleName Network
            Mock Disable-NetAdapterBinding { $script:enabledByAlias[[string]$Name] = $false } -ModuleName Network

            Disable-OpenPathBridgeFilters -Confirm:$false

            $bindings = @((Get-Content $script:snapshotPath -Raw -Encoding UTF8 | ConvertFrom-Json).bindings)
            $bindings.Count | Should -Be 2
            @($bindings | Where-Object { $_.Enabled }).InterfaceAlias | Should -Be @('Ethernet', $script:secondAlias)
            @($script:enabledByAlias.Values | Where-Object { $_ }).Count | Should -Be 0

            Restore-OpenPathOriginalBridgeFilters -Confirm:$false

            Should -Invoke -CommandName Enable-NetAdapterBinding -ModuleName Network -Times 2 -Exactly
            foreach ($alias in @('Ethernet', $script:secondAlias)) {
                Should -Invoke -CommandName Enable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly -ParameterFilter {
                    [string]$Name -ceq $alias
                }
            }
        }

        It "Matches a configured component id whatever its case" {
            $script:enabled = @{ 'Custom_Bridge' = $true }

            @(Get-OpenPathAdaptersWithBridgeFilters -ExtraComponentIds @('custom_bridge')).Count | Should -Be 1
            Disable-OpenPathBridgeFilters -ExtraComponentIds @('custom_bridge') -Confirm:$false

            Should -Invoke -CommandName Disable-NetAdapterBinding -ModuleName Network -Times 1 -Exactly
            $recorded = @(($script:snapshotAtDisable | ConvertFrom-Json).bindings)
            ($recorded | Where-Object ComponentId -eq 'Custom_Bridge').Enabled | Should -BeTrue
        }
    }
}
