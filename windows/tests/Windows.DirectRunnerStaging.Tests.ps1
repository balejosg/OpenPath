# The captive portal lanes stage the product runtime by hand instead of running
# the installer, on a runner that other jobs wipe. They must not depend on an
# Acrylic install left behind by an earlier job.

Describe 'Direct runner runtime staging' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\windows-direct-runtime-staging.ps1')

        function Write-FakeFile {
            param([string]$Path, [string]$Content = '')

            New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
            Set-Content -LiteralPath $Path -Value $Content
        }
    }

    BeforeEach {
        $script:FakeRepo = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:InstallRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $global:OpenPathFakeRunner = @{
            Calls             = [System.Collections.Generic.List[string]]::new()
            Installed         = $false
            ServiceRegistered = $false
            InstallWorks      = $true
            AutoStartWorks    = $true
        }

        Write-FakeFile (Join-Path $script:FakeRepo 'windows/lib/DNS.psm1') @'
function Test-AcrylicInstalled { return [bool]$global:OpenPathFakeRunner.Installed }
function Install-AcrylicDNS {
    $global:OpenPathFakeRunner.Calls.Add('install')
    if ($global:OpenPathFakeRunner.InstallWorks) {
        $global:OpenPathFakeRunner.Installed = $true
        $global:OpenPathFakeRunner.ServiceRegistered = $true
        return $true
    }
    # The Chocolatey fallback leaks its console output into the return value, so
    # a failed install is still truthy for the caller.
    'Chocolatey v2.4.1'
    return $false
}
function Ensure-AcrylicService {
    $global:OpenPathFakeRunner.Calls.Add('ensure-service')
    if ($global:OpenPathFakeRunner.Installed) { $global:OpenPathFakeRunner.ServiceRegistered = $true }
    return [bool]$global:OpenPathFakeRunner.ServiceRegistered
}
function Stop-AcrylicService { $global:OpenPathFakeRunner.Calls.Add('stop'); return $true }
function Set-AcrylicServiceAutoStart {
    $global:OpenPathFakeRunner.Calls.Add('auto-start')
    return [bool]$global:OpenPathFakeRunner.AutoStartWorks
}
'@
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/lib/Services.psm1') @'
function Register-OpenPathTask { param([string]$OpenPathRoot) $global:OpenPathFakeRunner.Calls.Add('register-tasks') }
'@
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/lib/internal/NativeHost.ArtifactCatalog.ps1') @'
function Get-OpenPathNativeHostArtifactNames { return @() }
'@
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/scripts/Recover-CaptivePortal.ps1')
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/native-host/prebuilt/OpenPath-NativeHost.exe') 'MZ-prebuilt'
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/native-host/prebuilt/OpenPath-NativeHost.prebuilt.json') '{"schemaVersion":1}'
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/agent/prebuilt/openpathd.exe') 'MZ-openpathd'
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/agent/prebuilt/openpathd.prebuilt.json') '{"schemaVersion":1}'

        Mock Invoke-OpenPathE2EDnsEngineSettle { $global:OpenPathFakeRunner.Calls.Add('settle') }
        Mock Write-Host { }
    }

    AfterEach {
        Get-Module -Name DNS, Services |
            Where-Object { $_.Path -like "$script:FakeRepo*" } |
            Remove-Module -Force
        Remove-Variable -Name OpenPathFakeRunner -Scope Global -ErrorAction SilentlyContinue
    }

    It 'installs Acrylic before registering the tasks when an earlier job wiped it' {
        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        $global:OpenPathFakeRunner.Installed | Should -BeTrue
        $global:OpenPathFakeRunner.Calls | Should -Contain 'install'
        $global:OpenPathFakeRunner.Calls.IndexOf('install') |
            Should -BeLessThan $global:OpenPathFakeRunner.Calls.IndexOf('register-tasks')
    }

    It 'stages the Rust prebuilt native host under the install-root native-host layout' {
        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        (Test-Path -LiteralPath (Join-Path $script:InstallRoot 'native-host\prebuilt\OpenPath-NativeHost.exe')) | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $script:InstallRoot 'native-host\prebuilt\OpenPath-NativeHost.prebuilt.json')) | Should -BeTrue
    }

    It 'stages openpathd and its metadata where the product looks for them' {
        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        Get-Content -LiteralPath (Join-Path $script:InstallRoot 'agent\prebuilt\openpathd.exe') | Should -Be 'MZ-openpathd'
        (Test-Path -LiteralPath (Join-Path $script:InstallRoot 'agent\prebuilt\openpathd.prebuilt.json')) | Should -BeTrue
    }

    It 'fails when <Missing> was not built' -ForEach @(
        @{ Missing = 'openpathd.exe' }
        @{ Missing = 'openpathd.prebuilt.json' }
    ) {
        Remove-Item -LiteralPath (Join-Path $script:FakeRepo "windows/agent/prebuilt/$Missing")

        { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot } |
            Should -Throw "*$Missing*"
        $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'register-tasks'
    }

    It 'settles the DNS engine after the tasks exist, before the lane starts' {
        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        Should -Invoke Invoke-OpenPathE2EDnsEngineSettle -Times 1 -Exactly -ParameterFilter { $OpenPathRoot -eq $script:InstallRoot }
        $global:OpenPathFakeRunner.Calls.IndexOf('settle') |
            Should -BeGreaterThan $global:OpenPathFakeRunner.Calls.IndexOf('register-tasks')
    }

    It 'leaves an Acrylic that a switched runner disabled able to start' {
        $global:OpenPathFakeRunner.Installed = $true
        $global:OpenPathFakeRunner.ServiceRegistered = $true

        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        $global:OpenPathFakeRunner.Calls | Should -Contain 'auto-start'
    }

    It 'stops when Acrylic cannot be set to start' {
        $global:OpenPathFakeRunner.AutoStartWorks = $false

        { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot } |
            Should -Throw '*Acrylic*'
    }

    It 'leaves a freshly installed service stopped, like the runner reset does' {
        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        $global:OpenPathFakeRunner.Calls | Should -Contain 'stop'
    }

    It 'does not reinstall or stop an Acrylic that is already there' {
        $global:OpenPathFakeRunner.Installed = $true
        $global:OpenPathFakeRunner.ServiceRegistered = $true

        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'install'
        $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'stop'
    }

    It 'registers the service again when only the Acrylic files survived the cleanup' {
        $global:OpenPathFakeRunner.Installed = $true

        Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

        $global:OpenPathFakeRunner.ServiceRegistered | Should -BeTrue
    }

    It 'stops with the real reason when Acrylic cannot be installed' {
        $global:OpenPathFakeRunner.InstallWorks = $false

        { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot } |
            Should -Throw '*Acrylic*'
        $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'register-tasks'
    }
}
