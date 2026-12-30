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

    It "compiles the tray as winexe with the six compiler arguments and writes current.json without a BOM" {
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
        $script:CompilerRequest.References | Should -Contain "/codepage:65001"
        @($script:CompilerRequest.References).Count | Should -Be 6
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

    It "lets students read and run the tray directory but never write to it" {
        $sddl = Get-OpenPathTrayDirectorySddl
        $sddl | Should -Match '^O:SYG:BAD:P'
        $sddl | Should -Match '\(A;OICI;FA;;;SY\)'
        $sddl | Should -Match '\(A;OICI;FA;;;BA\)'
        $userAces = @([regex]::Matches($sddl, '\(A;[^;]*;[^;]*;;;(BU|S-1-5-32-545)\)') | ForEach-Object { $_.Value })
        $userAces | Should -Be @('(A;OICI;0x1200a9;;;BU)')
        @([regex]::Matches($sddl, '\(A;[^)]*\)')).Count | Should -Be 3
    }

    It "applies the tray directory ACL on every build, also when the current executable is reused" {
        $script:TrayAclPaths = [System.Collections.Generic.List[string]]::new()
        Mock Set-OpenPathTrayDirectoryAcl { param($Path) $script:TrayAclPaths.Add([string]$Path) }
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }

        $first = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -CompilerInvoker $compiler
        $second = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -CompilerInvoker $compiler

        $first.Success | Should -BeTrue
        $second.Skipped | Should -BeTrue
        $trayRoot = Join-Path $script:Root "tray"
        @($script:TrayAclPaths) | Should -Be @($trayRoot, $trayRoot)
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
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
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
                'Solicitar desbloqueo',
                'No se puede solicitar',
                'Se han enviado muchas solicitudes desde este equipo. Espera un minuto',
                'Esta aplicación ya está permitida, pero Windows la ha bloqueado',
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

    It "authenticates app requests with requestToken before the whitelist URL token" {
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $loader = [regex]::Match($source, '(?s)public static NativeConfig LoadNativeConfig\(.*?public static string GetRequestsStorePath').Value
        $loader | Should -Not -BeNullOrEmpty
        $loader | Should -Match 'obj\.GetString\("requestToken", ""\)\.Trim\(\)'
        $loader.IndexOf('"requestToken"') | Should -BeLessThan $loader.IndexOf('"/w/"')
        $loader | Should -Match 'config\.MachineToken\.Length == 0 && marker >= 0'
    }

    It "treats a 403 as not ready unless the body carries the APP_NEVER_APPROVABLE code" {
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $notReady = @($fixture.httpSubmit | Where-Object {
                $_.statusCode -eq 403 -and
                ([string]$_.body -notmatch 'APP_NEVER_APPROVABLE') -and
                $_.expectedKind -eq 'not-ready'
            })
        $never = @($fixture.httpSubmit | Where-Object {
                $_.statusCode -eq 403 -and
                ([string]$_.body -match 'APP_NEVER_APPROVABLE') -and
                $_.expectedKind -eq 'never-approvable'
            })
        $notReady.Count | Should -Be 1
        $never.Count | Should -Be 1
    }

    It "keeps the tray self-test fixture cases aligned with the shared contract" {
        $contractPath = Join-Path (Join-Path (Join-Path $script:RepoRoot "shared") "contracts") "app-control-catalog.contract.json"
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json

        $contractVectors = @($contract.normalizationVectors)
        $fixtureVectors = @($fixture.normalizationVectors)
        $fixtureVectors.Count | Should -Be $contractVectors.Count
        for ($index = 0; $index -lt $contractVectors.Count; $index++) {
            $fixtureVectors[$index].input | Should -Be $contractVectors[$index].input
            $fixtureVectors[$index].key | Should -Be $contractVectors[$index].key
        }
        @($fixture.fqbn | Where-Object { $_.fqbn -eq '-' -and $_.classification -eq 'unsigned' }).Count | Should -Be 1
        @($fixture.fqbn | Where-Object { $_.productName -eq 'VISUAL STUDIO CODE' -and $_.binaryName -eq 'ELECTRON.EXE' }).Count | Should -Be 1
        @($fixture.classifications | Where-Object { $_.productName -eq 'GOOGLE CHROME' -and $_.expected -eq 'never-approvable' }).Count | Should -Be 1
        @($fixture.classifications | Where-Object { $_.productName -eq 'VISUAL STUDIO CODE' -and $_.approved -eq $true -and $_.expected -eq 'approved-but-path-denied' -and $_.path -like '%OSDRIVE%*' }).Count | Should -Be 1
        @($fixture.pathExpansion | Where-Object { $_.input -like '%OSDRIVE%*' -and $_.expected -eq 'C:\Users\Alumno\Downloads\Code.exe' }).Count | Should -Be 1
        @($fixture.requestBody.allowedKeys) | Should -Contain 'publisherName'
        @($fixture.requestBody.allowedKeys) | Should -Contain 'productName'
        @($fixture.requestBody.allowedKeys) | Should -Contain 'displayName'
        @($fixture.requestBody.allowedKeys) | Should -Contain 'sampleBinary'
    }

    It "keeps the tray built-in never-approvable keys equal to the shared contract" {
        . (Join-Path $script:InternalPath "AppControl.Catalog.ps1")
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $match = [regex]::Match($source, 'NeverApprovableKeys\s*=\s*new\s+string\[\]\s*\{(?<body>[^}]*)\}')
        $match.Success | Should -BeTrue
        $trayKeys = @([regex]::Matches($match.Groups['body'].Value, '"(?<key>[^"]*)"') | ForEach-Object { $_.Groups['key'].Value })
        $contractKeys = @(Get-OpenPathNeverApprovableProductKeys)
        $contractKeys.Count | Should -BeGreaterThan 3
        ($trayKeys -join "`n") | Should -BeExactly ($contractKeys -join "`n")
        $source.Contains('obj.GetArray("neverApprovableKeys")') | Should -BeTrue -Because 'the tray must also honour the keys the agent writes'
        $fixture = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        @($fixture.classifications | Where-Object { $_.neverApprovableKeys -and $_.expected -eq 'never-approvable' }).Count | Should -Be 1
    }

    It "keeps blocked requestable notice cases in the self-test fixture" {
        # Lab: the notice only showed "Sysinternals Process Explorer", with no verb.
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $cases = @($fixture.notices | Where-Object { $_.kind -eq 'blocked-requestable' })
        @($cases | Where-Object { $_.spanish -eq $true -and $_.expectedTitle -eq 'Aplicación bloqueada' -and $_.expectedText -match 'solicitar el desbloqueo' }).Count | Should -Be 1
        @($cases | Where-Object { $_.spanish -eq $false -and $_.expectedTitle -eq 'App blocked' -and $_.expectedText -match 'request to unblock it' }).Count | Should -Be 1
    }

    It "keeps countdown and request window UI cases in the self-test fixture" {
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $ui = $fixture.uiSelfTest
        $ui | Should -Not -BeNullOrEmpty
        @($ui.languages) | Should -Be @('es', 'en')
        $ui.workingAreaHeight | Should -Be 720
        $ui.longNameLength | Should -Be 120
        $ui.noteLength | Should -Be 500
        @($ui.countdownRowCounts) | Should -Be @(1, 5, 12)
        foreach ($state in @('blocked', 'unanswered', 'rejected', 'rejected-again', 'pending', 'approved-on-way', 'approved', 'unsigned', 'never-approvable', 'already-allowed', 'sending')) {
            @($ui.requestStates) | Should -Contain $state
        }
    }

    It "keeps the request form field and overlap cases in the self-test fixtures" {
        # Lab: the label was hidden and never added, so the student saw an unexplained box.
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $blocked = @($fixture.requestViews | Where-Object { $_.state -eq 'blocked' -and $_.spanish -eq $true -and $_.requestAgain -eq $false -and $_.errorKey -eq '' -and $_.expectedShowReason -eq $true -and $_.expectedFieldsEnabled -eq $true })
        $blocked.Count | Should -Be 1
        $rejectedNote = @($fixture.requestViews | Where-Object { $_.name -eq 'rejected with note es' -and $_.state -eq 'rejected' -and $_.expectedShowNote -eq $true -and $_.expectedNoteText -match '^Motivo:' })
        $rejectedNote.Count | Should -Be 1
        $sending = @($fixture.requestViews | Where-Object { $_.state -eq 'sending' -and $_.expectedCancelKind -eq 'none' -and $_.expectedButtonsEnabled -eq $false })
        @($sending).Count | Should -BeGreaterThan 0
        $names = @($fixture.windowNames | Where-Object { $_.input.Length -eq 120 -and $_.expected.Length -eq 120 })
        $names.Count | Should -Be 1
        @($fixture.uiSelfTest.requestStates) | Should -Contain 'blocked'
        @($fixture.uiSelfTest.requestStates) | Should -Contain 'sending'
    }

    It "keeps countdown row count and button cases in the self-test fixture" {
        # Lab: without row styles the last row took the spare height and its Dock=Fill
        # "Request unlock" button grew into a large box.
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        @($fixture.uiSelfTest.countdownRowCounts) | Should -Be @(1, 5, 12)
        foreach ($kind in @('see-why', 'none', 'view-request', 'request')) {
            @($fixture.countdownButtons | Where-Object { $_.expectedKind -eq $kind }).Count | Should -BeGreaterThan 0
        }
        @($fixture.countdownTimes).Count | Should -Be 6
        @($fixture.restoreCases).Count | Should -BeGreaterThan 0
    }

    It "hands AppLocker block events to the UI thread instead of touching the menu from the watcher" {
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $handler = [regex]::Match($source, 'EventRecordWritten \+= delegate[\s\S]*?watcher\.Enabled = true;')
        $handler.Success | Should -BeTrue
        $handler.Value | Should -Match 'EnqueueBlockEvent\('
        $handler.Value | Should -Not -Match 'HandleBlockEvent|RebuildMenu|ShowBalloonTip'
        $tick = [regex]::Match($source, 'private void OnTimerTick\([\s\S]*?\n        \}')
        $tick.Value | Should -Match 'DrainBlockEvents\(\)'
    }

    It "moves tray HTTP work off the UI thread and avoids rebuilding a visible menu" {
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $tick = [regex]::Match($source, 'private void OnTimerTick\([\s\S]*?\n        \}')
        $tick.Success | Should -BeTrue
        $tick.Value | Should -Match 'DrainBlockEvents\(\)'
        $tick.Value | Should -Match 'DrainHttpResults\(\)'
        $tick.Value | Should -Not -Match 'TrayHttp\.(Submit|GetStatus)\('
        $submit = [regex]::Match($source, 'private void SubmitRequest\([\s\S]*?\n        \}')
        $submit.Success | Should -BeTrue
        $submit.Value | Should -Match 'ThreadPool\.QueueUserWorkItem'
        $submit.Value | Should -Match 'TrayHttp\.Submit\('
        $poll = [regex]::Match($source, 'private void QueueNextStatusPoll\([\s\S]*?\n        \}')
        $poll.Success | Should -BeTrue
        $poll.Value | Should -Match 'ThreadPool\.QueueUserWorkItem'
        $poll.Value | Should -Match 'TrayHttp\.GetStatus\('
        $form = [regex]::Match($source, '_requestButton\.Click \+= delegate[\s\S]*?\};')
        $form.Success | Should -BeTrue
        $form.Value | Should -Not -Match 'TrayHttp\.Submit\('
        $requestWindow = [regex]::Match($source, 'internal sealed class RequestWindow : Form[\s\S]*?internal sealed class CountdownWindow : Form').Value
        $requestWindow | Should -Not -BeNullOrEmpty
        $requestWindow | Should -Not -Match 'TrayHttp\.'
        $menu = [regex]::Match($source, 'private void RebuildMenu\(\)[\s\S]*?_menu\.Items\.Clear\(\);')
        $menu.Success | Should -BeTrue
        $menu.Value | Should -Match '_menu\.Visible'
        ($menu.Value.IndexOf('_menu.Visible') -lt $menu.Value.IndexOf('_menu.Items.Clear();')) | Should -BeTrue
    }

    It "governs tray lifecycle from app-control availability and the restricted group membership" {
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $source | Should -Match 'IsEligibleStudentUser\(state\)'
        $source | Should -Match 'WindowsBuiltInRole\.Administrator'
        $source | Should -Match 'new NTAccount\("OpenPath-Restricted"\)'
        $source | Should -Match 'bool active = _state != null && _state\.FeatureAvailable;'
        $source | Should -Match '_notifyIcon\.Visible = active;'
        $main = [regex]::Match($source, 'public static int Main\(string\[\] args\)[\s\S]*$')
        $main.Success | Should -BeTrue
        $main.Value | Should -Not -Match '!state\.FeatureAvailable'
        $main.Value | Should -Match 'IsEligibleStudentUser\(state\)'
        $tick = [regex]::Match($source, 'private void OnTimerTick\([\s\S]*?\n        \}')
        $tick.Value | Should -Match '_state\.RestrictedGroupSid'
        $tick.Value | Should -Match 'ExitThread\(\)'
    }

    It "reads the saved brand after first-update and passes it to the tray ensure" {
        $installSource = Get-Content -LiteralPath (Join-Path $script:WindowsRoot "Install-OpenPath.ps1") -Raw
        $firstUpdateIndex = $installSource.IndexOf("Invoke-OpenPathInstallerFirstUpdate")
        $trayIndex = $installSource.IndexOf("Invoke-OpenPathTrayEnsure")
        ($firstUpdateIndex -ge 0) | Should -BeTrue
        ($trayIndex -gt $firstUpdateIndex) | Should -BeTrue
        $installSource | Should -Match "Get-OpenPathBrandName"
        $installSource | Should -Match "Invoke-OpenPathTrayEnsure -OpenPathRoot \`$OpenPathRoot -BrandName"
    }

    It "uses the original source and hash when the brand is empty or OpenPath" {
        $script:SeenSources = [System.Collections.Generic.List[string]]::new()
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $script:SeenSources.Add([string]$SourcePath)
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }
        $marker = "[assembly: AssemblyTitle(`"OpenPath`")]" + "`n"
        [System.IO.File]::WriteAllText($script:Source, ("// fixture tray source`n" + $marker + "namespace X { }`n"), [System.Text.UTF8Encoding]::new($false))
        $expectedHash = Get-OpenPathTrayFileSha256 -Path $script:Source

        foreach ($brand in @("", "   ", "OpenPath", "  OpenPath  ")) {
            $root = Join-Path $TestDrive ("tray-unbranded-" + [guid]::NewGuid().ToString("N"))
            New-Item -ItemType Directory -Path $root -Force | Out-Null
            $source = Join-Path $root "OpenPathTray.cs"
            Copy-Item -LiteralPath $script:Source -Destination $source
            $script:UnbrandedSeen = [System.Collections.Generic.List[string]]::new()
            $localCompiler = {
                param($SourcePath, $OutputPath, $Target, $References)
                $script:UnbrandedSeen.Add([string]$SourcePath)
                Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
                [pscustomobject]@{ ExitCode = 0; Output = "" }
            }
            $result = Build-OpenPathTrayExecutable -OpenPathRoot $root -SourcePath $source -BrandName $brand -CompilerInvoker $localCompiler

            $result.Success | Should -BeTrue -Because $result.Error
            $result.SourceSha256 | Should -Be $expectedHash
            @($script:UnbrandedSeen) | Should -Be @($source)
            $sha8 = $expectedHash.Substring(0, 8)
            (Split-Path -Leaf $result.ExecutablePath) | Should -Be "OpenPath-Tray-$sha8.exe"
            @(Get-ChildItem -LiteralPath (Join-Path $root "tray") -Filter "*.cs" -File -ErrorAction SilentlyContinue).Count | Should -Be 0
        }
    }

    It "compiles a branded temporary source and hashes its UTF-8 bytes without a BOM" {
        $brand = "Centro " + [char]0x00F1 + "and" + [char]0x00FA
        $marker = '[assembly: AssemblyTitle("OpenPath")]'
        $sourceText = "// OpenPath tray`r`nusing System;`r`n" + $marker + "`r`n// " + $brand + " is kept`r`nnamespace OpenPathTray { }`r`n"
        [System.IO.File]::WriteAllText($script:Source, $sourceText, [System.Text.UTF8Encoding]::new($false))
        $originalHash = Get-OpenPathTrayFileSha256 -Path $script:Source
        $literal = ConvertTo-OpenPathTrayBrandLiteral -BrandName $brand
        $expectedText = $sourceText.Replace($marker, '[assembly: AssemblyTitle("' + $literal + '")]')
        $expectedHash = ([System.BitConverter]::ToString(
                [System.Security.Cryptography.SHA256]::Create().ComputeHash([System.Text.UTF8Encoding]::new($false).GetBytes($expectedText))
            )).Replace('-', '').ToLowerInvariant()

        $script:CompileCount = 0
        $script:TempSourcePath = ""
        $script:TempSourceText = ""
        $script:TempSourceBytes = $null
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $script:CompileCount++
            $script:TempSourcePath = [string]$SourcePath
            $script:TempSourceBytes = [System.IO.File]::ReadAllBytes($SourcePath)
            $script:TempSourceText = [System.IO.File]::ReadAllText($SourcePath, [System.Text.UTF8Encoding]::new($false))
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }

        $result = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -BrandName $brand -CompilerInvoker $compiler

        $result.Success | Should -BeTrue -Because $result.Error
        $result.SourceSha256 | Should -Be $expectedHash
        $result.SourceSha256 | Should -Not -Be $originalHash
        $sha8 = $expectedHash.Substring(0, 8)
        (Split-Path -Leaf $result.ExecutablePath) | Should -Be "OpenPath-Tray-$sha8.exe"
        $trayRoot = Join-Path $script:Root "tray"
        (Split-Path -Parent $script:TempSourcePath) | Should -Be $trayRoot
        (Split-Path -Leaf $script:TempSourcePath) | Should -Not -Be "OpenPathTray.cs"
        $script:TempSourceText | Should -Be $expectedText
        $script:TempSourceText | Should -Match ([regex]::Escape($brand))
        if ($script:TempSourceBytes.Length -ge 3) {
            (($script:TempSourceBytes[0] -eq 0xEF) -and ($script:TempSourceBytes[1] -eq 0xBB) -and ($script:TempSourceBytes[2] -eq 0xBF)) | Should -BeFalse
        }
        $current = Get-Content -LiteralPath (Join-Path $trayRoot "current.json") -Raw -Encoding UTF8 | ConvertFrom-Json
        $current.exe | Should -Be "OpenPath-Tray-$sha8.exe"
        $current.sourceSha256 | Should -Be $expectedHash
        @(Get-ChildItem -LiteralPath $trayRoot -Filter "*.cs" -File -ErrorAction SilentlyContinue).Count | Should -Be 0

        $second = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -BrandName $brand -CompilerInvoker $compiler
        $second.Skipped | Should -BeTrue
        $script:CompileCount | Should -Be 1
        @(Get-ChildItem -LiteralPath $trayRoot -Filter "*.cs" -File -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It "removes the temporary source when a branded compilation fails" {
        $marker = '[assembly: AssemblyTitle("OpenPath")]'
        [System.IO.File]::WriteAllText($script:Source, ("// fixture`n" + $marker + "`n"), [System.Text.UTF8Encoding]::new($false))
        $script:SawTemp = $false
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $script:SawTemp = (Test-Path -LiteralPath $SourcePath -PathType Leaf) -and ($SourcePath -like "*.cs")
            [pscustomobject]@{ ExitCode = 1; Output = "compile error" }
        }

        $result = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -BrandName "Example School" -CompilerInvoker $compiler

        $result.Success | Should -BeFalse
        $script:SawTemp | Should -BeTrue
        $trayRoot = Join-Path $script:Root "tray"
        @(Get-ChildItem -LiteralPath $trayRoot -Filter "*.cs" -File -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It "escapes every UTF-16 unit of a hostile brand and keeps accented source text intact" {
        $hostile = "A`"B\C`nD]E" + [char]0x00F1
        $literal = ConvertTo-OpenPathTrayBrandLiteral -BrandName $hostile
        $literal | Should -Match '^(\\u[0-9A-F]{4})+$'
        $decoded = [regex]::Replace($literal, '\\u([0-9A-F]{4})', { param($m) [string][char][Convert]::ToInt32($m.Groups[1].Value, 16) })
        $decoded | Should -BeExactly $hostile

        $marker = '[assembly: AssemblyTitle("OpenPath")]'
        $accentLine = "// " + "Centro " + [char]0x00F1 + "and" + [char]0x00FA + " intact"
        $sourceText = "using System;`n" + $marker + "`n" + $accentLine + "`nnamespace X { }`n"
        [System.IO.File]::WriteAllText($script:Source, $sourceText, [System.Text.UTF8Encoding]::new($false))
        $script:LineText = ""
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $text = [System.IO.File]::ReadAllText($SourcePath, [System.Text.UTF8Encoding]::new($false))
            $line = @($text -split "`n" | Where-Object { $_ -like '*AssemblyTitle*' })[0]
            $script:LineText = [string]$line
            $script:SourceText = $text
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }

        $result = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -BrandName $hostile -CompilerInvoker $compiler

        $result.Success | Should -BeTrue -Because $result.Error
        $expectedLiteral = ConvertTo-OpenPathTrayBrandLiteral -BrandName (ConvertTo-OpenPathBrandName -Name $hostile)
        $script:LineText | Should -BeExactly ('[assembly: AssemblyTitle("' + $expectedLiteral + '")]')
        $script:LineText | Should -Match '^\[assembly: AssemblyTitle\("(?:\\u[0-9A-F]{4})+"\)\]$'
        $script:SourceText | Should -Match ([regex]::Escape($accentLine))
    }

    It "falls back to the original source and hash with a warning when the title line is <Case>" -ForEach @(
        @{ Case = 'missing'; Text = "// no title line`nnamespace X { }`n" }
        @{ Case = 'repeated'; Text = "[assembly: AssemblyTitle(`"OpenPath`")]`n[assembly: AssemblyTitle(`"OpenPath`")]`nnamespace X { }`n" }
    ) {
        $script:SeenSource = ""
        $compiler = {
            param($SourcePath, $OutputPath, $Target, $References)
            $script:SeenSource = [string]$SourcePath
            Set-Content -LiteralPath $OutputPath -Value "MZ-fake-tray" -Encoding ASCII
            [pscustomobject]@{ ExitCode = 0; Output = "" }
        }
        [System.IO.File]::WriteAllText($script:Source, $Text, [System.Text.UTF8Encoding]::new($false))
        $expectedHash = Get-OpenPathTrayFileSha256 -Path $script:Source
        $script:TrayLogs = [System.Collections.Generic.List[object]]::new()
        function Write-OpenPathLog {
            param([string]$Message, [string]$Level = 'INFO')
            $script:TrayLogs.Add([pscustomobject]@{ Message = [string]$Message; Level = [string]$Level })
        }

        $result = Build-OpenPathTrayExecutable -OpenPathRoot $script:Root -SourcePath $script:Source -BrandName "Centro " -CompilerInvoker $compiler

        $result.Success | Should -BeTrue -Because $result.Error
        $result.SourceSha256 | Should -Be $expectedHash
        $script:SeenSource | Should -Be $script:Source
        @($script:TrayLogs | Where-Object { $_.Level -eq 'WARN' }).Count | Should -BeGreaterThan 0
        @(Get-ChildItem -LiteralPath (Join-Path $script:Root "tray") -Filter "*.cs" -File -ErrorAction SilentlyContinue).Count | Should -Be 0
    }

    It "promotes the tray build helpers through Import-OpenPathUpdateRuntimeHelper" {
        $runtimePath = Join-Path (Join-Path $script:WindowsRoot "lib") "Update.Runtime.psm1"
        $trayPath = Join-Path $script:InternalPath "Tray.Build.ps1"
        $pwshPath = (Get-Process -Id $PID).Path
        $scriptText = @"
Import-Module '$($runtimePath -replace "'", "''")' -Force
& (Get-Module Update.Runtime) {
    Import-OpenPathUpdateRuntimeHelper -Path '$($trayPath -replace "'", "''")' -FunctionNames @('Invoke-OpenPathTrayEnsure')
    foreach (`$name in @('Build-OpenPathTrayExecutable', 'Invoke-OpenPathTrayEnsure', 'ConvertTo-OpenPathTrayBrandLiteral', 'ConvertTo-OpenPathTrayBrandSource', 'ConvertTo-OpenPathBrandName', 'Get-OpenPathBrandName')) {
        if (-not (Get-Command -Name `$name -CommandType Function -ErrorAction SilentlyContinue)) { throw "missing `$name" }
    }
    'ok'
}
"@
        $output = & $pwshPath -NoProfile -NonInteractive -Command $scriptText 2>&1

        @($output)[-1] | Should -Be 'ok'
    }

    It "runs the tray self-test fixture on Windows" -Skip:($env:OS -ne 'Windows_NT') {
        $compiler = Get-OpenPathNativeHostCompilerPath
        $compiler | Should -Not -Be ''
        $root = Join-Path $TestDrive ("tray-selftest-" + [guid]::NewGuid().ToString("N"))
        $build = Build-OpenPathTrayExecutable -OpenPathRoot $root -SourcePath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -CompilerPath $compiler
        $build.Success | Should -BeTrue -Because $build.Error
        $contractPath = Join-Path (Join-Path (Join-Path $script:RepoRoot "shared") "contracts") "app-control-catalog.contract.json"
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $fixture.normalizationVectors = @($contract.normalizationVectors)
        $runtimeFixture = Join-Path $TestDrive ("tray-self-test-runtime-" + [guid]::NewGuid().ToString("N") + ".json")
        [System.IO.File]::WriteAllText($runtimeFixture, ($fixture | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        $process = Start-Process -FilePath $build.ExecutablePath -ArgumentList @('--self-test', $runtimeFixture) -Wait -PassThru -NoNewWindow
        $process.ExitCode | Should -Be 0
    }

    It "compiles the branded tray on Windows with the right FileDescription and passes its self-test" -Skip:($env:OS -ne 'Windows_NT') {
        $compiler = Get-OpenPathNativeHostCompilerPath
        $compiler | Should -Not -Be ''
        $brand = "Centro " + [char]0x00F1 + "and" + [char]0x00FA
        $root = Join-Path $TestDrive ("tray-branded-" + [guid]::NewGuid().ToString("N"))
        $build = Build-OpenPathTrayExecutable -OpenPathRoot $root -SourcePath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -CompilerPath $compiler -BrandName $brand
        $build.Success | Should -BeTrue -Because $build.Error
        [System.Diagnostics.FileVersionInfo]::GetVersionInfo($build.ExecutablePath).FileDescription | Should -BeExactly $brand
        $contractPath = Join-Path (Join-Path (Join-Path $script:RepoRoot "shared") "contracts") "app-control-catalog.contract.json"
        $fixturePath = Join-Path (Join-Path $script:WindowsRoot "tests\fixtures") "tray-self-test.json"
        $contract = Get-Content -LiteralPath $contractPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $fixture = Get-Content -LiteralPath $fixturePath -Raw -Encoding UTF8 | ConvertFrom-Json
        $fixture.normalizationVectors = @($contract.normalizationVectors)
        $runtimeFixture = Join-Path $TestDrive ("tray-branded-self-test-" + [guid]::NewGuid().ToString("N") + ".json")
        [System.IO.File]::WriteAllText($runtimeFixture, ($fixture | ConvertTo-Json -Depth 12), [System.Text.UTF8Encoding]::new($false))
        $process = Start-Process -FilePath $build.ExecutablePath -ArgumentList @('--self-test', $runtimeFixture) -Wait -PassThru -NoNewWindow
        $process.ExitCode | Should -Be 0
    }
}
