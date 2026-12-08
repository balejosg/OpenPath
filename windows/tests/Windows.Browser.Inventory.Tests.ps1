# OpenPath Windows browser inventory tests

Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force
$modulePath = Join-Path $PSScriptRoot ".." "lib"

Describe "Browser Module - Inventory" {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot ".." "lib"
        $inventoryModulePath = Join-Path $modulePath "Browser.Inventory.psm1"
        Import-Module $inventoryModulePath -Force -Global -ErrorAction Stop
    }

    It "Exports browser inventory helpers" {
        $module = Get-Module Browser.Inventory

        $module.ExportedFunctions.Keys | Should -Contain "Get-OpenPathBrowserInventory"
        $module.ExportedFunctions.Keys | Should -Contain "Get-OpenPathBrowserInventoryUninstallEntries"
        $module.ExportedFunctions.Keys | Should -Contain "Get-OpenPathBrowserInventoryFileCandidates"
    }

    It "Detects approved browsers from registry-like uninstall entries" {
        $entries = @(
            [PSCustomObject]@{
                DisplayName = "Mozilla Firefox"
                DisplayVersion = "125.0"
                InstallLocation = "C:\Program Files\Mozilla Firefox"
                UninstallString = "C:\Program Files\Mozilla Firefox\uninstall\helper.exe"
                QuietUninstallString = "C:\Program Files\Mozilla Firefox\uninstall\helper.exe /S"
            },
            [PSCustomObject]@{
                DisplayName = "Microsoft Edge"
                DisplayVersion = "124.0"
                InstallLocation = "C:\Program Files (x86)\Microsoft\Edge\Application"
                UninstallString = "msiexec /x edge"
                QuietUninstallString = "msiexec /x edge /qn"
            },
            [PSCustomObject]@{
                DisplayName = "Google Chrome"
                DisplayVersion = "123.0"
                InstallLocation = "C:\Program Files\Google\Chrome\Application"
                UninstallString = "msiexec /x chrome"
                QuietUninstallString = "msiexec /x chrome /qn"
            }
        )

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries $entries -FileCandidates @()

        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Contain "Mozilla Firefox"
        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Contain "Microsoft Edge"
        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Contain "Google Chrome"
        $inventory.Ready | Should -BeTrue
    }

    It "Does not classify Edge updater components as approved browsers" {
        $entries = @(
            [PSCustomObject]@{
                DisplayName = "Microsoft Edge Update"
                DisplayVersion = "1.3.187.37"
                InstallLocation = "C:\Program Files (x86)\Microsoft\EdgeUpdate"
                UninstallString = "MicrosoftEdgeUpdate.exe /uninstall"
                QuietUninstallString = ""
            }
        )

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries $entries -FileCandidates @()

        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Not -Contain "Microsoft Edge"
        @($inventory.UnmanagedBrowsers).Count | Should -Be 0
    }

    It "Detects approved browsers from mocked filesystem candidates" {
        $candidates = @(
            [PSCustomObject]@{
                Path = "C:\Program Files\Mozilla Firefox\firefox.exe"
                SourceRoot = "ProgramFiles"
                IsUserWritable = $false
            },
            [PSCustomObject]@{
                Path = "C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe"
                SourceRoot = "ProgramFilesX86"
                IsUserWritable = $false
            },
            [PSCustomObject]@{
                Path = "C:\Program Files\Google\Chrome\Application\chrome.exe"
                SourceRoot = "ProgramFiles"
                IsUserWritable = $false
            }
        )

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries @() -FileCandidates $candidates

        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Contain "Mozilla Firefox"
        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Contain "Microsoft Edge"
        @($inventory.ApprovedBrowsers | ForEach-Object Name) | Should -Contain "Google Chrome"
        @($inventory.PortableBrowserRisks).Count | Should -Be 0
    }

    It "Detects non-approved browsers and portable browser risks from file candidates" {
        $candidates = @(
            [PSCustomObject]@{
                Path = "C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe"
                SourceRoot = "ProgramFiles"
                IsUserWritable = $false
            },
            [PSCustomObject]@{
                Path = "C:\Users\student\Downloads\Tor Browser\Browser\firefox.exe"
                SourceRoot = "Downloads"
                IsUserWritable = $true
            },
            [PSCustomObject]@{
                Path = "C:\Users\student\Desktop\FirefoxPortable\App\Firefox64\firefox.exe"
                SourceRoot = "Desktop"
                IsUserWritable = $true
            },
            [PSCustomObject]@{
                Path = "C:\Users\student\AppData\Local\Chromium\Application\chrome.exe"
                SourceRoot = "LocalAppData"
                IsUserWritable = $true
            }
        )

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries @() -FileCandidates $candidates

        @($inventory.UnmanagedBrowsers | ForEach-Object Name) | Should -Contain "Brave"
        @($inventory.UnmanagedBrowsers | ForEach-Object Name) | Should -Contain "Tor Browser"
        @($inventory.PortableBrowserRisks | ForEach-Object Name) | Should -Contain "Firefox portable"
        @($inventory.PortableBrowserRisks | ForEach-Object Name) | Should -Contain "Chromium portable"
        $inventory.Ready | Should -BeFalse
        $inventory.ExitCode | Should -Be 1
    }

    It "Reports WebView2 separately and never marks it automatically removable" {
        $entries = @(
            [PSCustomObject]@{
                DisplayName = "Microsoft Edge WebView2 Runtime"
                DisplayVersion = "124.0"
                InstallLocation = "C:\Program Files (x86)\Microsoft\EdgeWebView\Application"
                UninstallString = "setup.exe --uninstall"
                QuietUninstallString = "setup.exe --uninstall --silent"
            }
        )

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries $entries -FileCandidates @() -Mode RemoveKnownInstallers

        @($inventory.WebRenderingSurfaces | ForEach-Object Name) | Should -Contain "Microsoft Edge WebView2 Runtime"
        @($inventory.WebRenderingSurfaces | Where-Object { $_.Name -eq "Microsoft Edge WebView2 Runtime" }).AutomaticallyRemovable | Should -BeFalse
        @($inventory.RemovalCandidates | ForEach-Object Name) | Should -Not -Contain "Microsoft Edge WebView2 Runtime"
    }

    It "Defaults to report-only posture for cleanup/reporting shape" {
        $entries = @(
            [PSCustomObject]@{
                DisplayName = "Brave Browser"
                DisplayVersion = "1.66"
                InstallLocation = "C:\Program Files\BraveSoftware\Brave-Browser\Application"
                UninstallString = "setup.exe --uninstall"
                QuietUninstallString = "setup.exe --uninstall --silent"
            }
        )

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries $entries -FileCandidates @()

        $inventory.Mode | Should -Be "ReportOnly"
        @($inventory.RemovalCandidates).Count | Should -Be 0
        @($inventory.UnmanagedBrowsers | Where-Object { $_.Name -eq "Brave" }).AutomaticallyRemovable | Should -BeFalse
    }

    It "returns normalized executable identities for a registered custom browser location" {
        $entries = @([pscustomobject]@{
                DisplayName = 'Microsoft Edge'
                DisplayVersion = '140.0'
                InstallLocation = 'D:\ManagedApps\Microsoft Edge\Application'
                DisplayIcon = 'D:\ManagedApps\Microsoft Edge\Application\msedge.exe,0'
                UninstallString = ''
                QuietUninstallString = ''
                RegistryPath = 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Edge'
            })

        $inventory = Get-OpenPathBrowserInventory -UninstallEntries $entries -FileCandidates @()

        $identity = @($inventory.ExecutableIdentities | Where-Object Family -eq 'Edge')[0]
        $identity.ExecutablePath | Should -Be 'D:\ManagedApps\Microsoft Edge\Application\msedge.exe'
        $identity.Source | Should -Be 'RegistryDisplayIcon'
        $inventory.DiscoveryStatus | Should -Be 'Complete'
    }

    It "marks injected discovery errors as degraded rather than browser absent" {
        $inventory = Get-OpenPathBrowserInventory -UninstallEntries @() -FileCandidates @() -DiscoveryErrors @('registry access denied')

        $inventory.DiscoveryStatus | Should -Be 'Degraded'
        $inventory.DiscoveryErrors | Should -Contain 'registry access denied'
    }

    It "treats an absent uninstall registry key as no entries rather than a discovery error" {
        # SYSTEM's HKCU often has no Uninstall key; that must not degrade the inventory.
        $missingKeyPath = Join-Path (Join-Path $TestDrive 'missing-uninstall-key') '*'
        $originalOs = $env:OS
        try {
            $env:OS = 'Windows_NT'
            InModuleScope Browser.Inventory -Parameters @{ MissingKeyPath = $missingKeyPath } {
                param($MissingKeyPath)
                $script:OpenPathBrowserInventoryDiscoveryErrors = @()

                $entries = @(Get-OpenPathBrowserInventoryUninstallEntries -RegistryPaths @($MissingKeyPath))

                $entries.Count | Should -Be 0
                @($script:OpenPathBrowserInventoryDiscoveryErrors).Count | Should -Be 0
            }
        }
        finally {
            $env:OS = $originalOs
        }
    }

    It "uses App Paths as a canonical executable identity source" {
        $appPaths = Get-OpenPathBrowserInventoryAppPathEntries -Items @([pscustomobject]@{ '(default)'='D:\Browsers\Brave\brave.exe' })
        $inventory = Get-OpenPathBrowserInventory -UninstallEntries @() -FileCandidates @() -AppPathEntries $appPaths

        $identity = @($inventory.ExecutableIdentities)[0]
        $identity.Family | Should -Be 'Brave'
        $identity.Source | Should -Be 'AppPaths'
        $identity.ExecutablePath | Should -Be 'D:\Browsers\Brave\brave.exe'
    }

    It "does not mark a user-writable Firefox identity as approved for strict policy derivation" {
        $inventory = Get-OpenPathBrowserInventory `
            -UninstallEntries @() `
            -FileCandidates @([pscustomobject]@{
                Path = 'C:\Users\student\AppData\Local\Mozilla Firefox\firefox.exe'
                SourceRoot = 'LocalAppData'
                IsUserWritable = $true
            })

        $identity = @($inventory.ExecutableIdentities | Where-Object Family -eq 'Firefox')[0]
        $identity.IsUserWritable | Should -BeTrue
        $identity.IsApproved | Should -BeFalse
    }

    It "does not let a Firefox Portable executable inherit Firefox Release approval" {
        $inventory = Get-OpenPathBrowserInventory `
            -UninstallEntries @() `
            -FileCandidates @([pscustomobject]@{
                Path = 'C:\Program Files\FirefoxPortable\App\Firefox64\firefox.exe'
                SourceRoot = 'ProgramFiles'
                IsUserWritable = $false
            })

        $identity = @($inventory.ExecutableIdentities | Where-Object Family -eq 'Firefox')[0]
        $identity.IsApproved | Should -BeFalse
        @($inventory.PortableBrowserRisks | ForEach-Object Name) | Should -Contain 'Firefox portable'
    }
}
