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
                'Solicitar desbloqueo',
                'No se puede solicitar',
                'Has enviado muchas solicitudes. Espera un minuto',
                'Ya está permitida. Si no se abre, quizá la estás abriendo desde Descargas o el Escritorio',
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

    It "reports never-approvable only for the APP_NEVER_APPROVABLE code, not for any refused request" {
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $source | Should -Match 'if \(string\.Equals\(code, "APP_NEVER_APPROVABLE", StringComparison\.OrdinalIgnoreCase\)\)'
        $source | Should -Not -Match 'StatusCode == 403'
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

    It "tells the student that a requestable app was blocked and how to request it" {
        # Lab: the notice only showed "Sysinternals Process Explorer", with no verb.
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $notice = [regex]::Match($source, 'if \(showBalloon\)[\s\S]*?ShowBalloonTip\(5000, "OpenPath", message, ToolTipIcon\.Warning\);')
        $notice.Success | Should -BeTrue
        $notice.Value | Should -Match 'T\("blocked-requestable"\)'
        $source.Contains('Bloqueada. Haz doble clic en el icono de OpenPath para solicitar el desbloqueo') | Should -BeTrue
        $source.Contains('Blocked. Double-click the OpenPath icon to request it') | Should -BeTrue
    }

    It "keeps the grace countdown and the request form above the student's apps" {
        # Lab: a tray that had no recent input showed the countdown behind VS Code (Windows
        # refuses foreground to background processes), so the student never saw it.
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $grace = [regex]::Match($source, '_graceForm = new Form\(\);[\s\S]*?_graceForm\.Show\(\);')
        $grace.Success | Should -BeTrue
        $grace.Value | Should -Match '_graceForm\.TopMost = true;'
        $request = [regex]::Match($source, 'private void ShowRequestForm\(BlockInfo block\)[\s\S]*?form\.Show\(\);')
        $request.Success | Should -BeTrue
        $request.Value | Should -Match 'form\.TopMost = true;'
    }

    It "labels the reason box of the request form above it" {
        # Lab: the label was hidden and never added, so the student saw an unexplained box.
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $request = [regex]::Match($source, 'private void ShowRequestForm\(BlockInfo block\)[\s\S]*?form\.Show\(\);')
        $request.Success | Should -BeTrue
        $request.Value | Should -Match 'form\.Controls\.Add\(reasonLabel\);'
        $request.Value | Should -Not -Match 'reasonLabel\.Visible = false'
        $top = @{}
        foreach ($name in @('title', 'reasonLabel', 'reasonBox', 'send')) {
            $m = [regex]::Match($request.Value, "\b$name\.Top = (\d+);")
            $m.Success | Should -BeTrue -Because "$name sets its Top"
            $top[$name] = [int]$m.Groups[1].Value
        }
        $top['reasonLabel'] | Should -BeGreaterOrEqual ($top['title'] + 20)
        $top['reasonBox'] | Should -BeGreaterOrEqual ($top['reasonLabel'] + 20)
        $top['send'] | Should -BeGreaterOrEqual ($top['reasonBox'] + 28)
    }

    It "sizes each grace row to its content and leaves the spare height to a filler row" {
        # Lab: without row styles the last row took the spare height and its Dock=Fill
        # "Request unlock" button grew into a large box.
        $source = Get-Content -LiteralPath (Join-Path (Join-Path $script:WindowsRoot "tray") "OpenPathTray.cs") -Raw -Encoding UTF8
        $rows = [regex]::Match($source, '_graceRows\.RowStyles\.Clear\(\);[\s\S]*?\r?\n            \}\r?\n            else')
        $rows.Success | Should -BeTrue
        $rows.Value | Should -Match '_graceRows\.RowCount = _graceEntries\.Count \+ 1;'
        $rows.Value | Should -Match '_graceRows\.RowStyles\.Add\(new RowStyle\(SizeType\.AutoSize\)\);'
        $rows.Value | Should -Match '_graceRows\.RowStyles\.Add\(new RowStyle\(SizeType\.Percent, 100F\)\);'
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
        $poll = [regex]::Match($source, 'private void PollPendingRequests\([\s\S]*?\n        \}')
        $poll.Success | Should -BeTrue
        $poll.Value | Should -Match 'ThreadPool\.QueueUserWorkItem'
        $poll.Value | Should -Match 'TrayHttp\.GetStatus\('
        $form = [regex]::Match($source, 'send\.Click \+= delegate[\s\S]*?\};')
        $form.Success | Should -BeTrue
        $form.Value | Should -Not -Match 'TrayHttp\.Submit\('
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

    It "runs the tray self-test fixture on Windows" -Skip:(-not $IsWindows) {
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
}
