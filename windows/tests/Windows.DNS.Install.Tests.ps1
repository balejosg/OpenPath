Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

Describe "DNS Module - Install Contracts" {
    BeforeAll {
        $modulePath = Join-Path $PSScriptRoot ".." "lib"
        Import-Module "$modulePath\DNS.psm1" -Force -ErrorAction SilentlyContinue
    }

    Context "Max domains limit" {
        It "Truncates generated whitelist domains to the configured limit" {
            InModuleScope DNS {
                $definition = New-AcrylicHostsDefinition `
                    -WhitelistedDomains @('one.example.com', 'two.example.com', 'three.example.com') `
                    -DnsSettings ([PSCustomObject]@{
                        PrimaryDNS = '8.8.8.8'
                        SecondaryDNS = '8.8.4.4'
                        MaxDomains = 2
                    })

                $definition.WasTruncated | Should -BeTrue
                $definition.OriginalWhitelistedDomainCount | Should -Be 3
                @($definition.EffectiveWhitelistedDomains).Count | Should -Be 2
                @($definition.EffectiveWhitelistedDomains) | Should -Be @('one.example.com', 'two.example.com')
            }
        }
    }

    Context "Acrylic installation fallback" {
        It "Pins the Acrylic portable installer to a release with modern hosts-cache fixes" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                '$version = ''2.2.1''',
                'https://github.com/balejosg/openpath/releases/download/acrylic-mirror-v$version/Acrylic-Portable.zip',
                'https://downloads.sourceforge.net/project/acrylic/Acrylic/$version/Acrylic-Portable.zip',
                'https://sourceforge.net/projects/acrylic/files/Acrylic/$version/Acrylic-Portable.zip/download',
                'https://master.dl.sourceforge.net/project/acrylic/Acrylic/$version/Acrylic-Portable.zip?viasf=1',
                'https://sourceforge.net/projects/acrylic/files/Acrylic/$version/Acrylic.exe/download'
            )
        }

        It "Validates SourceForge portable downloads before accepting them" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Test-AcrylicPortableArchive',
                '[System.IO.Compression.ZipFile]::OpenRead($Path)',
                'AcrylicService\.exe$',
                'Downloaded Acrylic archive from ${candidateUrl} was not a valid portable release'
            )
        }

        It "Pins Acrylic 2.2.1 downloads by SHA256 before extraction or execution" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'function Assert-AcrylicDownloadHash',
                'PortableZipSha256 = ''26a5601c813257c186cd69da617ee1fff254b84f3ecb542483af8f4a5cc520cd''',
                'ExecutableInstallerSha256 = ''be60bde686766a889a8878c8b27446ea3584e425583070eeef85b0b31c60adbc''',
                '$portableZipSha256 = $artifact.PortableZipSha256',
                '$executableInstallerSha256 = $artifact.ExecutableInstallerSha256',
                'Assert-AcrylicDownloadHash -Path $zipPath -ExpectedSha256 $portableZipSha256 -ArtifactName ''Acrylic-Portable.zip''',
                'Assert-AcrylicDownloadHash -Path $exePath -ExpectedSha256 $executableInstallerSha256 -ArtifactName ''Acrylic.exe'''
            )
        }

        It "Registers the service through the portable release UI contract" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1"
            $content = Get-Content $modulePath -Raw

            $content | Should -Match 'AcrylicUI\.exe'
            $content | Should -Match "ArgumentList 'InstallAcrylicService'"
            $content | Should -Not -Match "AcrylicService\.exe' -ArgumentList '/INSTALL'"
        }

        It "Falls back to Chocolatey when the direct Acrylic download fails" {
            $modulePath = Join-Path $PSScriptRoot ".." "lib" "internal" "DNS.Acrylic.Install.ps1"
            $content = Get-Content $modulePath -Raw

            Assert-ContentContainsAll -Content $content -Needles @(
                'Direct Acrylic install failed',
                'Get-Command choco',
                'install acrylic-dns-proxy -y --no-progress',
                'ProgramData\chocolatey\lib\acrylic-dns-proxy',
                'Get-ChildItem -Path $searchRoot -Filter ''AcrylicService.exe'' -Recurse',
                'Register-AcrylicServiceFromPath -AcrylicPath $acrylicPath',
                'Acrylic DNS Proxy installed successfully via executable installer',
                'Chocolatey fallback completed with exit code $chocoExitCode but AcrylicService.exe was not found',
                'Acrylic DNS Proxy installed successfully via Chocolatey'
            )
        }
    }

    Context "Acrylic service on a machine that switched engines" {
        BeforeAll {
            if (-not (Get-Command -Name Get-Service -CommandType Cmdlet -ErrorAction SilentlyContinue)) {
                function global:Get-Service { [CmdletBinding()] param([string[]]$Name, [string[]]$DisplayName) }
                function global:Start-Service { [CmdletBinding()] param([string[]]$Name) }
                function global:Stop-Service { [CmdletBinding()] param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
                function global:Set-Service { [CmdletBinding()] param([string]$Name, $StartupType) }
                Import-Module (Join-Path $PSScriptRoot ".." "lib" "DNS.psm1") -Force
            }
        }

        BeforeEach {
            $global:acrylicTestService = [pscustomobject]@{ Name = 'AcrylicDNSProxySvc'; Status = 'Stopped'; StartType = 'Disabled' }
            $global:acrylicTestEvents = [System.Collections.Generic.List[string]]::new()
            Mock Get-AcrylicPath { 'C:\Acrylic' } -ModuleName DNS
            Mock Get-AcrylicService { $global:acrylicTestService } -ModuleName DNS
            Mock Get-Service { $global:acrylicTestService } -ModuleName DNS
            Mock Set-Service {
                $global:acrylicTestEvents.Add("set:$StartupType")
                $global:acrylicTestService.StartType = [string]$StartupType
            } -ModuleName DNS
            Mock Start-Service {
                if ($global:acrylicTestService.StartType -eq 'Disabled') { throw 'a disabled service cannot start' }
                $global:acrylicTestEvents.Add('start')
                $global:acrylicTestService.Status = 'Running'
            } -ModuleName DNS
            Mock Wait-AcrylicServiceStatus { $global:acrylicTestService } -ModuleName DNS
            Mock Start-Sleep { } -ModuleName DNS
        }

        AfterAll {
            Remove-Variable -Name acrylicTestService, acrylicTestEvents -Scope Global -ErrorAction SilentlyContinue
        }

        It "Enables a Disabled service before starting it" {
            Ensure-AcrylicService -Start | Should -BeTrue

            @($global:acrylicTestEvents) | Should -Be @('set:Automatic', 'start')
        }

        It "Leaves the start type alone when it does not start the service" {
            Ensure-AcrylicService | Should -BeTrue

            $global:acrylicTestEvents.Count | Should -Be 0
        }

        It "Does not wait without limit for a service that does not stop" {
            $global:acrylicTestService.Status = 'Running'
            Mock Stop-Service { $global:acrylicTestEvents.Add("stop nowait=$([bool]$NoWait)") } -ModuleName DNS

            Stop-AcrylicService | Should -BeFalse

            @($global:acrylicTestEvents) | Should -Be @('stop nowait=True')
        }
    }
}
