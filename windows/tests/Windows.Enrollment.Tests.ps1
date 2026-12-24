Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "Enrollment script" {
    Context "Standalone bootstrap" {
        It "Uses the shared standalone bootstrap helper for enrollment reconfiguration" {
            $scriptPath = Join-Path $PSScriptRoot ".." "scripts" "Enroll-Machine.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Force',
                'Initialize-OpenPathScriptSession `',
                '-OpenPathRoot $OpenPathRoot',
                '-DependentModules @(''Browser'')',
                '-RequiredCommands @(',
                '''Get-OpenPathConfig''',
                '''Set-OpenPathConfigValue''',
                '''Register-OpenPathFirefoxNativeHost''',
                '-ScriptName ''Enroll-Machine.ps1'''
            )
        }
    }

    Context "Token modes" {
        It "Supports registration and enrollment token parameters" {
            $scriptPath = Join-Path $PSScriptRoot ".." "scripts" "Enroll-Machine.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '[string]$EnrollmentToken = ""',
                '[string]$ClassroomId = ""',
                '[switch]$Unattended',
                'RegistrationToken and EnrollmentToken cannot be used together',
                'ClassroomId requires EnrollmentToken mode',
                'New-OpenPathMachineRegistrationBody',
                'Resolve-OpenPathMachineRegistration'
            )
        }

        It "Preserves enrollment errors for the installer to surface" {
            $scriptPath = Join-Path $PSScriptRoot ".." "lib" "install" "Installer.Enrollment.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                "EnrollmentError = ''",
                '$result.EnrollmentError = "Enrollment script not found: $enrollScript"',
                '$result.EnrollmentError = ''Machine registration returned an incomplete result''',
                '$result.EnrollmentError = [string]$_'
            )
        }
    }

    Context "Firefox native host sync" {
        It "Registers the Firefox native host after persisting enrollment config" {
            $scriptPath = Join-Path $PSScriptRoot ".." "scripts" "Enroll-Machine.ps1"
            $content = Get-Content $scriptPath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '-DependentModules @(''Browser'')',
                'Register-OpenPathFirefoxNativeHost -Config $config -ClearWhitelist | Out-Null',
                'Failed to register Firefox native host after enrollment'
            )
        }
    }

    Context "Request token" {
        BeforeAll {
            $libPath = Join-Path (Join-Path $PSScriptRoot '..') 'lib'
            . (Join-Path (Join-Path $libPath 'internal') 'Common.Redaction.ps1')
            . (Join-Path (Join-Path $libPath 'internal') 'Common.Config.ps1')
            . (Join-Path (Join-Path $libPath 'internal') 'OpenPathConfig.Model.ps1')
            $script:enrollScript = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'scripts') 'Enroll-Machine.ps1'
        }

        BeforeEach {
            $script:enrollRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path (Join-Path $script:enrollRoot 'data') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $script:enrollRoot 'lib') -Force | Out-Null
            # The script's own session bootstrap is replaced: the commands it needs are the ones below.
            Set-Content -LiteralPath (Join-Path (Join-Path $script:enrollRoot 'lib') 'ScriptBootstrap.psm1') -Value @'
function Initialize-OpenPathScriptSession { param($OpenPathRoot, $DependentModules, $RequiredCommands, $ScriptName) }
'@
            # The stubs run inside the enrollment script, so what they share with the test is global.
            $global:OpenPathTestEnrollConfigPath = Join-Path (Join-Path $script:enrollRoot 'data') 'config.json'
            Set-Content -LiteralPath $global:OpenPathTestEnrollConfigPath -Value '{"version":"1.0.0","whitelistUrl":"https://api.example.test/w/old-machine-token/whitelist.txt","requestToken":"request-token-old"}'
            $global:OpenPathTestEnrollSaved = @()
            $global:OpenPathTestEnrollRegistered = @()

            function Get-OpenPathConfig { Get-Content -LiteralPath $global:OpenPathTestEnrollConfigPath -Raw | ConvertFrom-Json }
            function Set-OpenPathConfig {
                param([PSCustomObject]$Config)
                $json = $Config | ConvertTo-Json -Depth 10
                $global:OpenPathTestEnrollSaved += $json
                Set-Content -LiteralPath $global:OpenPathTestEnrollConfigPath -Value $json
            }
            function Set-OpenPathMachineName { param($Config, $MachineName) Set-OpenPathConfigValue -Config $Config -Name 'machineName' -Value $MachineName; return $MachineName }
            function Get-OpenPathMachineName { return 'pc-01' }
            function Register-OpenPathFirefoxNativeHost { param($Config, [switch]$ClearWhitelist) $global:OpenPathTestEnrollRegistered += $Config; return $true }
        }

        AfterEach {
            Remove-Module ScriptBootstrap -Force -ErrorAction SilentlyContinue
            Remove-Variable -Name 'OpenPathTestEnroll*' -Scope Global -ErrorAction SilentlyContinue
        }

        It "Saves the new requestToken in the same write as whitelistUrl and does not output it" {
            Mock Invoke-RestMethod {
                [pscustomobject]@{ success = $true; whitelistUrl = 'https://api.example.test/w/new-machine-token/whitelist.txt'; requestToken = 'request-token-new' }
            }

            $output = @(& $script:enrollScript -ApiUrl 'https://api.example.test' -ClassroomId 'room-1' -EnrollmentToken 'enrollment' -MachineName 'pc-01' -OpenPathRoot $script:enrollRoot -Unattended -Quiet *>&1)

            $global:OpenPathTestEnrollSaved.Count | Should -Be 1
            $saved = $global:OpenPathTestEnrollSaved[0] | ConvertFrom-Json
            $saved.whitelistUrl | Should -Be 'https://api.example.test/w/new-machine-token/whitelist.txt'
            $saved.requestToken | Should -BeExactly 'request-token-new'
            $global:OpenPathTestEnrollRegistered[0].requestToken | Should -BeExactly 'request-token-new'
            ($output | Format-List * | Out-String -Width 500) | Should -Not -Match 'request-token-'
        }

        It "Drops the previous registration's requestToken when registration returns <Case>" -ForEach @(
            @{ Case = 'none'; Extra = '' }
            @{ Case = 'an empty one'; Extra = ',"requestToken":""' }
            @{ Case = 'a blank one'; Extra = ',"requestToken":"  "' }
            @{ Case = 'a number'; Extra = ',"requestToken":7' }
        ) {
            $global:OpenPathTestEnrollReply = '{"success":true,"whitelistUrl":"https://api.example.test/w/new-machine-token/whitelist.txt"' + $Extra + '}'
            Mock Invoke-RestMethod { $global:OpenPathTestEnrollReply | ConvertFrom-Json }

            & $script:enrollScript -ApiUrl 'https://api.example.test' -ClassroomId 'room-1' -EnrollmentToken 'enrollment' -MachineName 'pc-01' -OpenPathRoot $script:enrollRoot -Unattended -Quiet | Out-Null

            $global:OpenPathTestEnrollSaved.Count | Should -Be 1
            $saved = $global:OpenPathTestEnrollSaved[0] | ConvertFrom-Json
            $saved.whitelistUrl | Should -Be 'https://api.example.test/w/new-machine-token/whitelist.txt'
            $saved.PSObject.Properties['requestToken'] | Should -BeNullOrEmpty
        }

        It "Keeps tokens out of the registration failure message" {
            $response = [pscustomobject]@{
                success = $false
                requestToken = 'request-token-new'
                whitelistUrl = 'https://api.example.test/w/new-machine-token/whitelist.txt'
            }

            $message = ''
            try { Resolve-OpenPathMachineRegistration -Response $response | Out-Null }
            catch { $message = [string]$_ }

            $message | Should -Match 'Machine registration failed'
            $message | Should -Not -Match 'request-token-new|new-machine-token'
        }
    }
}
