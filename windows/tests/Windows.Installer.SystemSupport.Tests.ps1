Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

Describe 'Installer system support pre-check' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..' 'lib' 'install' 'Installer.Plan.ps1')
        . (Join-Path $PSScriptRoot '..' 'lib' 'install' 'Installer.SystemSupport.ps1')
    }

    Context 'Test-OpenPathInstallerSystemSupport decision table' {
        It 'continues without probing AppControl when application control is not required' {
            Mock Get-OpenPathAppControlChannel { throw 'must not be called' }

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $false -OpenPathRoot (Join-Path $TestDrive 'unused-root')

            $result.Supported | Should -BeTrue
            $result.Channel | Should -Be 'None'
            $result.ReasonCode | Should -Be ''
            $result.WarningCode | Should -Be ''
            Should -Invoke Get-OpenPathAppControlChannel -Times 0 -Exactly
        }

        It 'continues without warning when a working <Channel> channel is available' -TestCases @(
            @{ Channel = 'GroupPolicy'; ReasonCode = '' }
            @{ Channel = 'Mdm'; ReasonCode = '' }
        ) {
            param($Channel, $ReasonCode)
            Mock Get-OpenPathAppControlChannel {
                [pscustomobject]@{
                    Channel    = [string]$Channel
                    ReasonCode = [string]$ReasonCode
                }
            }

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot (Join-Path $TestDrive 'root')

            $result.Supported | Should -BeTrue
            $result.Channel | Should -Be $Channel
            $result.ReasonCode | Should -Be ''
            $result.WarningCode | Should -Be ''
        }

        It 'continues with appcontrol_edition_not_enforced warning when GroupPolicy commands exist but edition ignores policy' {
            Mock Get-OpenPathAppControlChannel {
                [pscustomobject]@{
                    Channel    = 'GroupPolicy'
                    ReasonCode = 'appcontrol_edition_not_enforced'
                }
            }

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot (Join-Path $TestDrive 'root')

            $result.Supported | Should -BeTrue
            $result.Channel | Should -Be 'GroupPolicy'
            $result.ReasonCode | Should -Be ''
            $result.WarningCode | Should -Be 'appcontrol_edition_not_enforced'
        }

        It 'stops with install_unsupported_app_control when neither AppLocker commands nor MDM channel are available' {
            Mock Get-OpenPathAppControlChannel {
                [pscustomobject]@{
                    Channel    = 'None'
                    ReasonCode = 'appcontrol_capability_unavailable'
                }
            }

            $absentRoot = Join-Path $TestDrive ('read-only-check-' + [guid]::NewGuid().ToString('N'))
            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot $absentRoot

            $result.Supported | Should -BeFalse
            $result.Channel | Should -Be 'None'
            $result.ReasonCode | Should -Be 'install_unsupported_app_control'
            $result.WarningCode | Should -Be ''
            Test-Path -LiteralPath $absentRoot | Should -BeFalse
        }
    }

    Context 'Real AppControl channel selector pre-check' {
        BeforeAll {
            $internalPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
            . (Join-Path $internalPath 'EndpointPosture.ps1')
            . (Join-Path $internalPath 'AppControl.Channel.ps1')
            . (Join-Path (Join-Path $PSScriptRoot '..') 'lib' 'install' 'Installer.SystemSupport.ps1')
        }

        BeforeEach {
            $script:SupportCommands = $false
            $script:SupportClasses = $true
            $script:SupportEdition = 'Core'
            $script:SupportState = 'not-enforced'
            Mock Test-OpenPathAppLockerCommandsAvailable { [bool]$script:SupportCommands }
            Mock Test-OpenPathMdmAppLockerClassesAvailable { [bool]$script:SupportClasses }
            Mock Get-OpenPathAppLockerEditionPosture {
                [pscustomobject]@{
                    EditionId = [string]$script:SupportEdition
                    State     = [string]$script:SupportState
                    Findings  = if ([string]$script:SupportState -eq 'not-enforced') { @('appcontrol_edition_not_enforced') } else { @() }
                }
            }
        }

        It 'supports a Home PC without config.json through the real MDM default without creating files' {
            $root = Join-Path $TestDrive ('support-home-' + [guid]::NewGuid().ToString('N'))

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot $root

            $result.Supported | Should -BeTrue
            $result.Channel | Should -Be 'Mdm'
            $result.ReasonCode | Should -Be ''
            $result.WarningCode | Should -Be ''
            Test-Path -LiteralPath $root | Should -BeFalse
        }

        It 'supports a Home PC with a previous config.json that disabled the MDM key and leaves it unchanged' {
            $root = Join-Path $TestDrive ('support-home-config-' + [guid]::NewGuid().ToString('N'))
            $dataDir = Join-Path $root 'data'
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir 'config.json'
            $originalConfig = '{"appControlMdmChannelEnabled":false}'
            Set-Content -LiteralPath $configPath -Value $originalConfig -NoNewline -Encoding ascii

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot $root

            $result.Supported | Should -BeTrue
            $result.Channel | Should -Be 'Mdm'
            $result.ReasonCode | Should -Be ''
            $result.WarningCode | Should -Be ''
            Get-Content -LiteralPath $configPath -Raw | Should -Be $originalConfig
        }

        It 'warns for an older Pro PC with commands and ignores a previous config.json that enabled the MDM key' {
            $script:SupportCommands = $true
            $script:SupportEdition = 'Professional'
            $script:SupportState = 'not-enforced'
            $root = Join-Path $TestDrive ('support-pro-config-' + [guid]::NewGuid().ToString('N'))
            $dataDir = Join-Path $root 'data'
            New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
            $configPath = Join-Path $dataDir 'config.json'
            $originalConfig = '{"appControlMdmChannelEnabled":true}'
            Set-Content -LiteralPath $configPath -Value $originalConfig -NoNewline -Encoding ascii

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot $root

            $result.Supported | Should -BeTrue
            $result.Channel | Should -Be 'GroupPolicy'
            $result.ReasonCode | Should -Be ''
            $result.WarningCode | Should -Be 'appcontrol_edition_not_enforced'
            Get-Content -LiteralPath $configPath -Raw | Should -Be $originalConfig
        }

        It 'rejects a Pro PC without AppLocker commands and without config.json' {
            $script:SupportCommands = $false
            $script:SupportEdition = 'Professional'
            $script:SupportState = 'unknown'
            $root = Join-Path $TestDrive ('support-pro-' + [guid]::NewGuid().ToString('N'))

            $result = Test-OpenPathInstallerSystemSupport -AppControlRequired $true -OpenPathRoot $root

            $result.Supported | Should -BeFalse
            $result.Channel | Should -Be 'None'
            $result.ReasonCode | Should -Be 'install_unsupported_app_control'
            $result.WarningCode | Should -Be ''
            Test-Path -LiteralPath $root | Should -BeFalse
        }
    }

    Context 'Install plan ordering' {
        It 'places system-support first before existing-install-cleanup' {
            $plan = New-OpenPathInstallPlan -Parameters @{ EnforceManagedBrowserBoundary = $true } -OpenPathRoot 'C:\OpenPath' -ScriptDir 'C:\pkg\windows'
            $names = @($plan.Phases | ForEach-Object { [string]$_.Name })

            $names[0] | Should -Be 'system-support'
            $names[1] | Should -Be 'existing-install-cleanup'
        }
    }

    Context 'Real Install-OpenPath.ps1 early rejection' {
        BeforeAll {
            function New-OpenPathUnsupportedSystemChildScript {
                param(
                    [Parameter(Mandatory = $true)][string]$TestDir,
                    [Parameter(Mandatory = $true)][string]$InstallerPath,
                    [Parameter(Mandatory = $true)][string]$FailureStatusPath,
                    [Parameter(Mandatory = $true)][string]$TracePath
                )

                return @"
`$ErrorActionPreference = 'Stop'
`$env:OPENPATH_WINDOWS_ROOT = '$TestDir'
`$env:OPENPATH_TEST_ENVIRONMENT = '1'
`$tracePath = '$TracePath'
Set-Content -LiteralPath `$tracePath -Value '' -Encoding ascii

function global:Get-Command {
    [CmdletBinding()]
    param(
        [Parameter(Position = 0)][string[]]`$Name,
        [string]`$CommandType,
        [string]`$Module
    )
    if (@(`$Name) -contains 'Set-AppLockerPolicy' -or @(`$Name) -contains 'Get-AppLockerPolicy') {
        return `$null
    }
    Microsoft.PowerShell.Core\Get-Command @PSBoundParameters
}

function global:Get-CimClass {
    [CmdletBinding()]
    param([string]`$Namespace, [string]`$ClassName)
    throw 'MDM AppLocker classes unavailable'
}

function global:Invoke-OpenPathInstallerExistingInstallCleanup {
    Add-Content -LiteralPath `$tracePath -Value 'CALLED:existing-install-cleanup' -Encoding ascii
    throw 'cleanup must not run'
}

function global:Invoke-OpenPathInstallerEnrollment {
    Add-Content -LiteralPath `$tracePath -Value 'CALLED:enrollment' -Encoding ascii
    throw 'enrollment must not run'
}

function global:Invoke-OpenPathInstallRollback {
    param([string]`$OpenPathRoot)
    Add-Content -LiteralPath `$tracePath -Value 'CALLED:rollback' -Encoding ascii
    throw 'rollback must not run'
}

function global:Register-OpenPathTask {
    Add-Content -LiteralPath `$tracePath -Value 'CALLED:services' -Encoding ascii
    throw 'services must not run'
}

& '$InstallerPath' -WhitelistUrl 'https://allow.example.test' -ApiUrl 'https://api.example.test' -SkipPreflight -SkipAcrylic -EnforceManagedBrowserBoundary -FailureStatusPath '$FailureStatusPath'
exit `$LASTEXITCODE
"@
            }
        }

        It 'rejects a fresh unsupported PC without creating files or calling cleanup, enrollment, services, or rollback' {
            $testDir = Join-Path $TestDrive ('sys-fresh-' + [guid]::NewGuid().ToString('N'))
            $evidenceDir = Join-Path $TestDrive ('sys-fresh-ev-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $evidenceDir -Force | Out-Null
            $tracePath = Join-Path $evidenceDir 'trace.log'
            $failureStatusPath = Join-Path $evidenceDir 'failure-status'
            $installerPath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Install-OpenPath.ps1')).Path
            $childPath = Join-Path $evidenceDir 'run.ps1'
            Set-Content -LiteralPath $childPath -Value (New-OpenPathUnsupportedSystemChildScript -TestDir $testDir -InstallerPath $installerPath -FailureStatusPath $failureStatusPath -TracePath $tracePath) -Encoding ascii

            $pwshExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
            $proc = Start-Process $pwshExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childPath -RedirectStandardOutput (Join-Path $evidenceDir 'stdout.log') -RedirectStandardError (Join-Path $evidenceDir 'stderr.log') -PassThru -Wait

            $proc.ExitCode | Should -Not -Be 0
            Test-Path -LiteralPath $testDir | Should -BeFalse
            $trace = (Get-Content -LiteralPath $tracePath -Raw -ErrorAction SilentlyContinue)
            $trace | Should -Not -Match 'CALLED:'
            (Get-Content -LiteralPath $failureStatusPath -Raw).Trim() | Should -Be 'system-support'
            (Get-Content -LiteralPath "$failureStatusPath.code" -Raw).Trim() | Should -Be 'install_unsupported_app_control'
            $json = Get-Content -LiteralPath "$failureStatusPath.json" -Raw | ConvertFrom-Json
            $json.Phase | Should -Be 'system-support'
            $json.Code | Should -Be 'install_unsupported_app_control'
            $json.RollbackAttempted | Should -BeFalse
        }

        It 'preserves an existing protected installation untouched when system-support rejects the new installer' {
            $testDir = Join-Path $TestDrive ('sys-existing-' + [guid]::NewGuid().ToString('N'))
            $evidenceDir = Join-Path $TestDrive ('sys-existing-ev-' + [guid]::NewGuid().ToString('N'))
            $dataDir = Join-Path $testDir 'data'
            $logsDir = Join-Path $dataDir 'logs'
            New-Item -ItemType Directory -Path $logsDir, $evidenceDir -Force | Out-Null
            $configPath = Join-Path $dataDir 'config.json'
            $originalConfig = '{"installState":"complete","keep":"yes"}'
            Set-Content -LiteralPath $configPath -Value $originalConfig -NoNewline -Encoding ascii
            $logPath = Join-Path $logsDir 'openpath.log'
            Set-Content -LiteralPath $logPath -Value '2026-12-23 00:00:00 [INFO] existing' -Encoding ascii

            $tracePath = Join-Path $evidenceDir 'trace.log'
            $failureStatusPath = Join-Path $evidenceDir 'failure-status'
            $installerPath = (Resolve-Path (Join-Path $PSScriptRoot '..' 'Install-OpenPath.ps1')).Path
            $childPath = Join-Path $evidenceDir 'run.ps1'
            Set-Content -LiteralPath $childPath -Value (New-OpenPathUnsupportedSystemChildScript -TestDir $testDir -InstallerPath $installerPath -FailureStatusPath $failureStatusPath -TracePath $tracePath) -Encoding ascii

            $pwshExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { 'pwsh' } else { 'powershell.exe' }
            $proc = Start-Process $pwshExe -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $childPath -RedirectStandardOutput (Join-Path $evidenceDir 'stdout.log') -RedirectStandardError (Join-Path $evidenceDir 'stderr.log') -PassThru -Wait

            $proc.ExitCode | Should -Not -Be 0
            Get-Content -LiteralPath $configPath -Raw | Should -Be $originalConfig
            $trace = (Get-Content -LiteralPath $tracePath -Raw -ErrorAction SilentlyContinue)
            $trace | Should -Not -Match 'CALLED:'
            $logText = Get-Content -LiteralPath $logPath -Raw
            $logText | Should -Match '\[ERROR\].*phase=system-support.*code=install_unsupported_app_control'
            $json = Get-Content -LiteralPath "$failureStatusPath.json" -Raw | ConvertFrom-Json
            $json.Phase | Should -Be 'system-support'
            $json.Code | Should -Be 'install_unsupported_app_control'
            $json.RollbackAttempted | Should -BeFalse
        }
    }
}
