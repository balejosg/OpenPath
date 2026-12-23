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
function Register-OpenPathTask {
    param([string]$OpenPathRoot)
    $global:OpenPathFakeRunner.Calls.Add('register-tasks')
    $global:OpenPathFakeRunner.BaselineAtRegistration = Test-Path -LiteralPath (Join-Path $OpenPathRoot 'baseline.txt')
}
'@
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/lib/internal/NativeHost.ArtifactCatalog.ps1') @'
function Get-OpenPathNativeHostArtifactNames { return @() }
'@
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/scripts/Recover-CaptivePortal.ps1')
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/native-host/prebuilt/OpenPath-NativeHost.exe') 'MZ-prebuilt'
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/native-host/prebuilt/OpenPath-NativeHost.prebuilt.json') '{"schemaVersion":1}'
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/agent/prebuilt/openpathd.exe') 'MZ-openpathd'
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/agent/prebuilt/openpathd.prebuilt.json') '{"schemaVersion":1}'

        # The integrity writers of the installed tree; they run in a process of their own.
        Write-FakeFile (Join-Path $script:FakeRepo 'windows/lib/Common.psm1') @'
function Save-OpenPathIntegrityBackup {
    Add-Content -LiteralPath (Join-Path $env:OPENPATH_WINDOWS_ROOT 'baseline.txt') -Value 'backup'
    return -not (Test-Path -LiteralPath (Join-Path $env:OPENPATH_WINDOWS_ROOT 'lock-busy'))
}
function New-OpenPathIntegrityBaseline {
    Add-Content -LiteralPath (Join-Path $env:OPENPATH_WINDOWS_ROOT 'baseline.txt') -Value 'baseline'
    return $true
}
# The anchor writer of a committed self-update: it takes the hashes of the journal.
function Update-OpenPathNativeHostPayloadAnchor {
    param([string]$OpenPathRoot, [object]$Journal)
    $refused = Test-Path -LiteralPath (Join-Path $OpenPathRoot 'anchor-refused')
    $lines = foreach ($file in $Journal.files) { "$($file.relativePath)=$($file.sha256)" }
    Set-Content -LiteralPath (Join-Path $OpenPathRoot 'anchor.txt') -Value $lines
    $outcome = {
        param($Name)
        $known = -not $refused -and @($Journal.files | Where-Object { $_.relativePath -like "*$Name.exe" }).Count -eq 1
        [pscustomobject]@{ Updated = $known; Reason = "$Name-reason" }
    }
    return [pscustomobject]@{ NativeHost = (& $outcome 'OpenPath-NativeHost'); AgentService = (& $outcome 'openpathd') }
}
'@

        Mock Invoke-OpenPathE2EDnsEngineSettle { $global:OpenPathFakeRunner.Calls.Add('settle') }
        Mock Write-Host { }
        Mock Get-OpenPathE2EDnsEngineService { $null }
        Mock Remove-OpenPathE2EDnsEngineService { $global:OpenPathFakeRunner.Calls.Add('remove-openpathd') }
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

    Context 'A lane that asks for Acrylic' {
        BeforeEach {
            function Add-SwitchedLeftovers {
                Write-FakeFile (Join-Path $script:InstallRoot 'agent\prebuilt\openpathd.exe') 'MZ-old'
                Write-FakeFile (Join-Path $script:InstallRoot 'agent\prebuilt\openpathd.prebuilt.json') '{}'
                Write-FakeFile (Join-Path $script:InstallRoot 'data\dns-engine.json') '{"activeEngine":"openpathd","phase":"stable"}'
                Write-FakeFile (Join-Path $script:InstallRoot 'data\openpathd-state.json') '{}'
            }
        }

        It 'stages no openpathd, removes one that was left and switches nothing' {
            Add-SwitchedLeftovers

            Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot -DnsEngine acrylic

            foreach ($leftover in 'agent\prebuilt\openpathd.exe', 'agent\prebuilt\openpathd.prebuilt.json', 'data\dns-engine.json', 'data\openpathd-state.json') {
                Join-Path $script:InstallRoot $leftover | Should -Not -Exist
            }
            $global:OpenPathFakeRunner.Calls | Should -Contain 'remove-openpathd'
            $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'settle'
            $global:OpenPathFakeRunner.Calls.IndexOf('remove-openpathd') |
                Should -BeLessThan $global:OpenPathFakeRunner.Calls.IndexOf('auto-start')
        }

        It 'does not need the openpathd build' {
            Remove-Item -LiteralPath (Join-Path $script:FakeRepo 'windows/agent/prebuilt') -Recurse -Force

            { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot -DnsEngine acrylic } |
                Should -Not -Throw
            $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'remove-openpathd'
        }

        It 'removes a registered openpathd service that left no record' {
            Mock Get-OpenPathE2EDnsEngineService { [pscustomobject]@{ Name = 'OpenPathAgentSvc' } }

            Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot -DnsEngine acrylic

            $global:OpenPathFakeRunner.Calls | Should -Contain 'remove-openpathd'
        }

        It 'stops when openpathd cannot be removed' {
            Add-SwitchedLeftovers
            Mock Remove-OpenPathE2EDnsEngineService { 'openpathd service: access denied' }

            { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot -DnsEngine acrylic } |
                Should -Throw '*access denied*'
            $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'register-tasks'
        }
    }

    Context 'A machine that keeps an integrity baseline' {
        It 'records the staged files as the installed ones before the watchdog can run' {
            Write-FakeFile (Join-Path $script:InstallRoot 'data\integrity-baseline.json') '{}'

            Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

            Get-Content -LiteralPath (Join-Path $script:InstallRoot 'baseline.txt') | Should -Be 'backup', 'baseline'
            $global:OpenPathFakeRunner.BaselineAtRegistration | Should -BeTrue
        }

        It 'stops when the baseline cannot be written' {
            Write-FakeFile (Join-Path $script:InstallRoot 'data\integrity-baseline.json') '{}'
            Write-FakeFile (Join-Path $script:InstallRoot 'lock-busy')

            { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot } |
                Should -Throw '*integrity backup*'
            $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'register-tasks'
        }

        It 'creates none on a machine that had none' {
            Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot

            Join-Path $script:InstallRoot 'baseline.txt' | Should -Not -Exist
        }
    }

    Context 'A machine that the offline installer set up' {
        BeforeEach {
            Write-FakeFile (Join-Path $script:InstallRoot 'payload-manifest.json') '{}'
        }

        It 'vouches for the binaries staged for <Engine>, so the product runs them' -ForEach @(
            @{ Engine = 'openpathd'; Staged = 'native-host/prebuilt/OpenPath-NativeHost.exe', 'native-host/prebuilt/OpenPath-NativeHost.prebuilt.json', 'agent/prebuilt/openpathd.exe', 'agent/prebuilt/openpathd.prebuilt.json' }
            @{ Engine = 'acrylic'; Staged = 'native-host/prebuilt/OpenPath-NativeHost.exe', 'native-host/prebuilt/OpenPath-NativeHost.prebuilt.json' }
        ) {
            Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot -DnsEngine $Engine

            $expected = foreach ($path in $Staged) {
                "$path=$((Get-FileHash -LiteralPath (Join-Path $script:InstallRoot $path) -Algorithm SHA256).Hash.ToLowerInvariant())"
            }
            Get-Content -LiteralPath (Join-Path $script:InstallRoot 'anchor.txt') | Should -Be $expected
        }

        It 'stops with the reason when the manifest cannot vouch for them' {
            Write-FakeFile (Join-Path $script:InstallRoot 'anchor-refused')

            { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot } |
                Should -Throw '*OpenPath-NativeHost-reason*'
            $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'settle'
        }
    }

    It 'stops with the real reason when Acrylic cannot be installed' {
        $global:OpenPathFakeRunner.InstallWorks = $false

        { Stage-OpenPathDirectRunnerRuntime -RepoRoot $script:FakeRepo -InstalledOpenPathRoot $script:InstallRoot } |
            Should -Throw '*Acrylic*'
        $global:OpenPathFakeRunner.Calls | Should -Not -Contain 'register-tasks'
    }
}
