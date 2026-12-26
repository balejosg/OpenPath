Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

Describe 'Installer Firefox step' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..' 'lib' 'install' 'Installer.Plan.ps1')
        . (Join-Path $PSScriptRoot '..' 'lib' 'install' 'Installer.Firefox.ps1')

        # Get-AuthenticodeSignature only exists on Windows.
        if (-not (Get-Command -Name Get-AuthenticodeSignature -ErrorAction SilentlyContinue)) {
            function global:Get-AuthenticodeSignature { param($LiteralPath, $ErrorAction) }
        }

        function New-TestDiscovery {
            param([string]$Path = '', [object[]]$Rejected = @())
            [pscustomobject]@{ Path = $Path; Source = ''; CheckedCandidates = $Rejected; RejectedCandidates = $Rejected }
        }

        function New-TestSignature {
            param([string]$Status = 'Valid', [string]$Signer = 'Mozilla Corporation')
            $certificate = [pscustomobject]@{ Signer = $Signer }
            $certificate | Add-Member -MemberType ScriptMethod -Name GetNameInfo -Value { param($type, $issuer) $this.Signer }
            [pscustomobject]@{ Status = $Status; SignerCertificate = $certificate }
        }

        function New-TestHttpFailure {
            param([int]$StatusCode)
            $exception = [System.Exception]::new("HTTP $StatusCode")
            $exception | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $StatusCode })
            $exception
        }
    }

    AfterAll {
        if ($env:OS -ne 'Windows_NT') { Remove-Item function:global:Get-AuthenticodeSignature -ErrorAction SilentlyContinue }
    }

    Context 'Install-OpenPathFirefoxIfMissing' {
        BeforeEach {
            $script:installed = $false
            $script:savedPath = ''
            Mock Get-OpenPathFirefoxReleaseDiscovery {
                if ($script:installed) { New-TestDiscovery -Path 'C:\Program Files\Mozilla Firefox\firefox.exe' }
                else { New-TestDiscovery }
            }
            Mock Get-OpenPathFirefoxReleaseInstallationChannel { '' }
            Mock Save-OpenPathFirefoxSetup {
                $script:savedPath = $DestinationPath
                Set-Content -LiteralPath $DestinationPath -Value 'setup'
            }
            Mock Get-AuthenticodeSignature { New-TestSignature }
            Mock Invoke-OpenPathFirefoxSetup { $script:installed = $true; 0 }
        }

        It 'downloads nothing when Firefox Release is already installed' {
            $script:installed = $true

            $result = Install-OpenPathFirefoxIfMissing

            $result.Status | Should -Be 'present'
            Should -Invoke Save-OpenPathFirefoxSetup -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathFirefoxSetup -Times 0 -Exactly
        }

        It 'downloads, checks and installs Firefox when it is missing, and removes the download' {
            $result = Install-OpenPathFirefoxIfMissing

            $result.Status | Should -Be 'installed'
            $result.Path | Should -Be 'C:\Program Files\Mozilla Firefox\firefox.exe'
            Should -Invoke Invoke-OpenPathFirefoxSetup -Times 1 -Exactly -ParameterFilter { $Path -eq $script:savedPath }
            Test-Path -LiteralPath (Split-Path $script:savedPath -Parent) | Should -BeFalse
        }

        It 'never runs a file whose signature is <Case>' -TestCases @(
            @{ Case = 'missing'; Status = 'NotSigned'; Signer = 'Mozilla Corporation' }
            @{ Case = 'broken'; Status = 'HashMismatch'; Signer = 'Mozilla Corporation' }
            @{ Case = 'valid but from someone else'; Status = 'Valid'; Signer = 'Mozilla Corporation Ltd' }
        ) {
            param($Case, $Status, $Signer)
            $script:signature = New-TestSignature -Status $Status -Signer $Signer
            Mock Get-AuthenticodeSignature { $script:signature }

            $result = Install-OpenPathFirefoxIfMissing

            $result.Status | Should -Be 'failed'
            $result.ReasonCode | Should -Be 'firefox_signature_invalid'
            Should -Invoke Invoke-OpenPathFirefoxSetup -Times 0 -Exactly
            Test-Path -LiteralPath (Split-Path $script:savedPath -Parent) | Should -BeFalse
        }

        It 'leaves an installed <Channel> edition alone' -TestCases @(@{ Channel = 'esr' }, @{ Channel = 'beta' }) {
            param($Channel)
            $script:channel = $Channel
            Mock Get-OpenPathFirefoxReleaseDiscovery {
                New-TestDiscovery -Rejected @([pscustomobject]@{ Path = 'C:\Program Files\Mozilla Firefox\firefox.exe' })
            }
            Mock Get-OpenPathFirefoxReleaseInstallationChannel { $script:channel }

            $result = Install-OpenPathFirefoxIfMissing

            $result.ReasonCode | Should -Be 'firefox_unsupported_edition'
            $result.Message | Should -Match $Channel
            Should -Invoke Save-OpenPathFirefoxSetup -Times 0 -Exactly
        }

        It 'reports a failed download' {
            Mock Save-OpenPathFirefoxSetup { throw 'no network' }

            $result = Install-OpenPathFirefoxIfMissing

            $result.Status | Should -Be 'failed'
            $result.ReasonCode | Should -Be 'firefox_download_failed'
            $result.Message | Should -Match 'no network'
        }

        It 'reports a setup that ends with an error code' {
            Mock Invoke-OpenPathFirefoxSetup { 2 }

            (Install-OpenPathFirefoxIfMissing).ReasonCode | Should -Be 'firefox_setup_failed'
        }

        It 'reports a setup that claims success but leaves no Firefox' {
            Mock Invoke-OpenPathFirefoxSetup { 0 }

            (Install-OpenPathFirefoxIfMissing).ReasonCode | Should -Be 'firefox_setup_failed'
        }
    }

    Context 'Save-OpenPathFirefoxSetup' {
        BeforeEach {
            $script:uris = [System.Collections.Generic.List[string]]::new()
            Mock Start-Sleep { }
            Mock Get-UICulture { [pscustomobject]@{ Name = 'ca-ES' } }
        }

        It 'asks Mozilla for the current Release edition in the Windows language, then in the ones it does publish' {
            Mock Invoke-WebRequest {
                $script:uris.Add([string]$Uri)
                if ([string]$Uri -match 'lang=ca-ES$') { throw (New-TestHttpFailure -StatusCode 404) }
            }

            Save-OpenPathFirefoxSetup -DestinationPath (Join-Path $TestDrive 'setup.exe')

            $script:uris.Count | Should -Be 2
            $script:uris[0] | Should -Match '^https://download\.mozilla\.org/\?product=firefox-latest-ssl&os=win(64)?&lang=ca-ES$'
            $script:uris[1] | Should -Match 'lang=ca$'
        }

        It 'ends in en-US when Mozilla publishes neither form of the Windows language' {
            Mock Get-UICulture { [pscustomobject]@{ Name = 'es-CO' } }
            Mock Invoke-WebRequest {
                $script:uris.Add([string]$Uri)
                if ([string]$Uri -notmatch 'lang=en-US$') { throw (New-TestHttpFailure -StatusCode 404) }
            }

            Save-OpenPathFirefoxSetup -DestinationPath (Join-Path $TestDrive 'setup.exe')

            $script:uris.Count | Should -Be 3
            $script:uris[2] | Should -Match 'lang=en-US$'
        }

        It 'retries a failure that is not a 404 and then gives up without trying other languages' {
            Mock Invoke-WebRequest { $script:uris.Add([string]$Uri); throw 'connection reset' }

            { Save-OpenPathFirefoxSetup -DestinationPath (Join-Path $TestDrive 'setup.exe') -MaximumAttempts 3 } |
                Should -Throw '*connection reset*'

            $script:uris.Count | Should -Be 3
            @($script:uris | Select-Object -Unique).Count | Should -Be 1
            Should -Invoke Start-Sleep -Times 2 -Exactly
        }
    }

    Context 'Installer wiring' {
        BeforeAll {
            $script:installer = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Install-OpenPath.ps1') -Raw
        }

        It 'runs after the old installation is cleaned up and before the first change' {
            $cleanup = $script:installer.IndexOf("-Name 'existing-install-cleanup'")
            $firefox = $script:installer.IndexOf("Invoke-OpenPathPlannedPhase -Name 'firefox-install'")
            $directories = $script:installer.IndexOf("Invoke-OpenPathPlannedPhase -Name 'directories'")

            $cleanup | Should -BeGreaterThan 0
            $firefox | Should -BeGreaterThan $cleanup
            $directories | Should -BeGreaterThan $firefox
        }

        It 'takes the choice from the offline configuration unless the operator gave one' {
            $script:installer | Should -Match "(?s)ContainsKey\('InstallFirefoxIfMissing'\)\) \{\s*\`$InstallFirefoxIfMissing = \[bool\]\`$offlineConfig\.InstallFirefoxIfMissing"
        }
    }

    Context 'Installer phase outcome when Firefox cannot be installed' {
        BeforeAll {
            # Runs the real phase action taken from the installer, with the
            # install helpers replaced.
            $source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Install-OpenPath.ps1') -Raw
            $tokens = $null; $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($source, [ref]$tokens, [ref]$errors)
            $command = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Invoke-OpenPathPlannedPhase' -and
                    $node.Extent.Text -match "-Name 'firefox-install'"
                }, $true)
            $action = $command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.ScriptBlockExpressionAst] }
            $script:phaseAction = [scriptblock]::Create($action.ScriptBlock.EndBlock.Extent.Text)

            function Start-OpenPathInstallTimedStep { param($Name) }
            function Complete-OpenPathInstallTimedStep { param($Name, $Status, $ErrorMessage) }
            function Write-InstallerVerbose { param($Message) }
        }

        BeforeEach {
            $script:OpenPathInstallerFailureCode = ''
            $WarningStatusPath = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Mock Install-OpenPathFirefoxIfMissing {
                New-OpenPathFirefoxInstallResult -Status failed -ReasonCode firefox_download_failed -Message 'no network'
            }
        }

        It 'stops with the cause when <Case>' -TestCases @(
            @{ Case = 'the computer enrolls now'; Classroom = $true; Deferred = $false; Offline = $true; Mode = 'Pin' }
            @{ Case = 'the PIN waits for a connection'; Classroom = $true; Deferred = $true; Offline = $true; Mode = 'Pin' }
            @{ Case = 'the embedded token can wait for a connection'; Classroom = $true; Deferred = $false; Offline = $true; Mode = 'EmbeddedToken' }
            @{ Case = 'the computer joins no classroom'; Classroom = $false; Deferred = $false; Offline = $false; Mode = 'EmbeddedToken' }
        ) {
            param($Case, $Classroom, $Deferred, $Offline, $Mode)
            $classroomModeRequested = $Classroom; $deferredPinMode = $Deferred; $offlineMode = $Offline; $offlineConfigMode = $Mode

            { . $script:phaseAction } | Should -Throw '*no network*'

            $script:OpenPathInstallerFailureCode | Should -Be 'firefox_download_failed'
            Test-Path -LiteralPath $WarningStatusPath | Should -BeFalse
        }
    }
}
