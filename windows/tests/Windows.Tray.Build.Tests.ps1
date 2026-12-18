Describe "Classroom tray build and self-test" {
    BeforeAll {
        $script:WindowsRoot = Join-Path $PSScriptRoot ".."
        $script:InternalPath = Join-Path (Join-Path $script:WindowsRoot "lib") "internal"
        $script:RepoRoot = (Resolve-Path (Join-Path $script:WindowsRoot "..")).Path
        . (Join-Path $script:InternalPath "NativeHost.Build.ps1")
        . (Join-Path $script:InternalPath "Tray.Build.ps1")
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ("tray-" + [guid]::NewGuid().ToString("N"))
        New-Item -ItemType Directory -Path $script:Root -Force | Out-Null
        $script:Source = Join-Path $script:Root "OpenPathTray.cs"
        Set-Content -LiteralPath $script:Source -Value "// fixture tray source" -Encoding ASCII
    }

    It "compiles the tray as winexe with the five references and writes current.json without a BOM" {
        $script:CompilerRequest = $null
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $script:CompilerRequest = [pscustomobject]@{
                Source = $SourcePath
                Output = $OutputPath
                Target = $Target
                References = @($References)
            }
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }
        $oldExe = Join-Path (Join-Path $script:Root "tray") "OpenPath-Tray-deadbeef.exe"
        New-Item -ItemType Directory -Path (Split-Path $oldExe -Parent) -Force | Out-Null
        Set-Content -LiteralPath $oldExe -Value "old" -Encoding ASCII

        $result = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -CompilerInvoker $compiler

        $result.Success | Should -BeTrue
        $result.SourceSha256 | Should -Be (Get-OpenPathTrayFileSha256 -Path $script:Source)
        $sha8 = $result.SourceSha256.Substring(0, 8)
        (Split-Path -Leaf $result.ExecutablePath) | Should -Be "OpenPath-Tray-$sha8.exe"
        Test-Path -LiteralPath $result.ExecutablePath -PathType Leaf | Should -BeTrue
        $script:CompilerRequest.Target | Should -Be "winexe"
        $script:CompilerRequest.References | Should -Contain "System.dll"
        $script:CompilerRequest.References | Should -Contain "System.Core.dll"
        $script:CompilerRequest.References | Should -Contain "System.Windows.Forms.dll"
        $script:CompilerRequest.References | Should -Contain "System.Drawing.dll"
        $script:CompilerRequest.References | Should -Contain "System.Runtime.Serialization.dll"
        @($script:CompilerRequest.References).Count | Should -Be 5
        Test-Path -LiteralPath $oldExe | Should -BeFalse
        $currentPath = Join-Path (Join-Path $script:Root "tray") "current.json"
        $bytes = [System.IO.File]::ReadAllBytes($currentPath)
        if ($bytes.Length -ge 3) {
            (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) | Should -BeFalse
        }
        $current = Get-Content -LiteralPath $currentPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $current.exe | Should -Be "OpenPath-Tray-$sha8.exe"
        $current.sourceSha256 | Should -Be $result.SourceSha256
    }

    It "keeps the native host compilation defaults unchanged" {
        $script:NativeRequest = $null
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $script:NativeRequest = [pscustomobject]@{ Target = $Target; References = @($References) }
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-host" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }
        $output = Join-Path $script:Root "host.exe"

        $result = Invoke-OpenPathNativeHostCompilation -SourcePath $script:Source -OutputPath $output -CompilerInvoker $compiler

        $result.Success | Should -BeTrue
        $script:NativeRequest.Target | Should -Be "exe"
        @($script:NativeRequest.References) | Should -Be @("System.dll")
    }

    It "registers the Run value with the executable quoted and removes it with the tray directory" {
        $script:RegistryWrites = [System.Collections.Generic.List[object]]::new()
        Mock New-ItemProperty {
            param($Path, $Name, $Value, $PropertyType, $Force)
            $script:RegistryWrites.Add([pscustomobject]@{ Path = [string]$Path; Name = [string]$Name; Value = [string]$Value; Type = [string]$PropertyType })
        }
        Mock Remove-ItemProperty {
            param($Path, $Name, $Force)
            $script:RegistryWrites.Add([pscustomobject]@{ Path = [string]$Path; Name = [string]$Name; Value = "<removed>"; Type = "" })
        }
        $exe = Join-Path (Join-Path $script:Root "tray") "OpenPath-Tray-12345678.exe"
        New-Item -ItemType Directory -Path (Split-Path $exe -Parent) -Force | Out-Null
        Set-Content -LiteralPath $exe -Value "MZ" -Encoding ASCII

        Register-OpenPathTrayAutostart -ExecutablePath $exe | Should -BeTrue

        @($script:RegistryWrites).Count | Should -Be 1
        $script:RegistryWrites[0].Name | Should -Be "OpenPathTray"
        $script:RegistryWrites[0].Value | Should -Be ('"' + $exe + '"')
        $script:RegistryWrites[0].Path | Should -Match 'SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run'

        $removed = @(Remove-OpenPathTrayArtifacts -OpenPathRoot $script:Root)
        $removed | Should -Contain "OpenPathTray"
        Test-Path -LiteralPath (Join-Path $script:Root "tray") | Should -BeFalse
        @($script:RegistryWrites | Where-Object { $_.Value -eq "<removed>" -and $_.Name -eq "OpenPathTray" }).Count | Should -Be 1
    }

    It "includes the tray source in the Windows self-update and offline manifests and wires install and post-cycle ensures" {
        $manifestSource = Get-Content -LiteralPath (Join-Path (Join-Path $script:RepoRoot "api") "src\lib\server-asset-windows.ts") -Raw
        $manifestSource | Should -Match "WINDOWS_AGENT_TRAY_DIRECTORY = 'tray'"
        $manifestSource | Should -Match "tray/"
        $offlineSource = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "offline-installer") "scripts\build-payload-manifest.mjs") -Raw
        $offlineSource | Should -Match "TRAY_SOURCE_RELATIVE_PATH"
        $offlineSource | Should -Match "traySourceSha256"
        $installSource = Get-Content -LiteralPath (Join-Path $script:WindowsRoot "Install-OpenPath.ps1") -Raw
        $nativeIndex = $installSource.IndexOf("Register-OpenPathFirefoxNativeHost")
        $trayIndex = $installSource.IndexOf("Invoke-OpenPathTrayEnsure")
        ($trayIndex -ge 0) | Should -BeTrue
        ($trayIndex -gt $nativeIndex) | Should -BeTrue
        $updateSource = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "lib") "Update.Runtime.psm1") -Raw
        $updateSource | Should -Match "Invoke-OpenPathTrayPostCycleEnsure"
        $updateSource | Should -Match "stage=tray"
    }

    It "exposes the tray membership, single-instance, self-restart, privacy and grace UI contracts in the C# source" {
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw
        foreach ($needle in @(
                'Local\\OpenPath-Tray',
                '--self-test',
                'restrictedGroupSid',
                'WindowsIdentity.GetCurrent().Groups',
                'current.json',
                'sourceSha256',
                'EventLogWatcher',
                'EventID=8004',
                'TargetUser',
                'Microsoft-Windows-AppLocker/EXE and DLL',
                'NormalizeKey',
                'ParseFqbn',
                '%OSDRIVE%',
                '/api/machines/app-requests',
                'tray-requests.json',
                'SecurityProtocolType.Tls12',
                'Navegación libre: no hay apps bloqueadas',
                'Pedir desbloqueo',
                'No se puede pedir',
                'Espera un minuto',
                'Ya está permitida; si no abre, puede estar en Descargas o el Escritorio',
                'sampleBinary',
                'displayName',
                'publisherName',
                'productName'
            )) {
            $source.Contains($needle) | Should -BeTrue -Because "tray source must include $needle"
        }
        $source | Should -Not -Match '\.Message\b'
        $source | Should -Not -Match 'Stop-Process|taskkill'
    }

    It "runs the tray self-test fixture on Windows" -Skip:(-not $IsWindows) {
        $compiler = Get-OpenPathNativeHostCompilerPath
        $compiler | Should -Not -Be ''
        $root = Join-Path $TestDrive ("tray-selftest-" + [guid]::NewGuid().ToString("N"))
        $build = Build-OpenPathTrayExecutable -OpenPathRoot $root -SourcePath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -CompilerPath $compiler
        $build.Success | Should -BeTrue -Because $build.Error
        $fixture = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $process = Start-Process -FilePath $build.ExecutablePath -ArgumentList @('--self-test', $fixture) -Wait -PassThru -NoNewWindow
        $process.ExitCode | Should -Be 0
    }
}
