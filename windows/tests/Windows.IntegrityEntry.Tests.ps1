Describe "Update-OpenPathIntegrityEntry" {
    BeforeAll {
        $modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $modulePath "Common.psm1") -Force -Global -ErrorAction Stop
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('oproot-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'data') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'lib') -Force | Out-Null
        $script:FileA = Join-Path $script:Root 'lib/a.bin'
        $script:FileB = Join-Path $script:Root 'lib/b.bin'
        Set-Content -LiteralPath $script:FileA -Value 'old-a' -Encoding ASCII
        Set-Content -LiteralPath $script:FileB -Value 'old-b' -Encoding ASCII
        $script:BaselinePath = Join-Path $script:Root 'data/integrity-baseline.json'
        $script:BackupPath = Join-Path $script:Root 'data/integrity-backup'
        $r = $script:Root; $bl = $script:BaselinePath; $bk = $script:BackupPath
        InModuleScope Common -Parameters @{ r = $r; bl = $bl; bk = $bk } {
            $script:OpenPathRoot = $r
            $script:IntegrityBaselinePath = $bl
            $script:IntegrityBackupPath = $bk
        }
        $hashA = (Get-FileHash -LiteralPath $script:FileA -Algorithm SHA256).Hash
        $hashB = (Get-FileHash -LiteralPath $script:FileB -Algorithm SHA256).Hash
        $script:OldHashA = $hashA
        $script:OldHashB = $hashB
        [PSCustomObject]@{
            generatedAt = '2026-01-01T00:00:00Z'
            entryCount = 2
            entries = @(
                [PSCustomObject]@{ path = $script:FileA; hash = $hashA },
                [PSCustomObject]@{ path = $script:FileB; hash = $hashB }
            )
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:BaselinePath -Encoding UTF8
        New-Item -ItemType Directory -Path (Join-Path $script:BackupPath 'lib') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:BackupPath 'lib/a.bin') -Value 'old-a' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $script:BackupPath 'lib/b.bin') -Value 'old-b' -Encoding ASCII
    }

    It "Refreshes the backup and only that entry's hash" {
        Set-Content -LiteralPath $script:FileA -Value 'new-a' -Encoding ASCII
        Set-Content -LiteralPath $script:FileB -Value 'tampered-b' -Encoding ASCII

        (Update-OpenPathIntegrityEntry -Path $script:FileA) | Should -BeTrue

        $baseline = Get-Content -LiteralPath $script:BaselinePath -Raw | ConvertFrom-Json
        $baseline.entryCount | Should -Be 2
        @($baseline.entries).Count | Should -Be 2
        ($baseline.entries | Where-Object { $_.path -eq $script:FileA }).hash |
            Should -Be (Get-FileHash -LiteralPath $script:FileA -Algorithm SHA256).Hash
        ($baseline.entries | Where-Object { $_.path -eq $script:FileB }).hash | Should -Be $script:OldHashB
        (Get-Content -LiteralPath (Join-Path $script:BackupPath 'lib/a.bin') -Raw).Trim() | Should -Be 'new-a'
        (Get-Content -LiteralPath (Join-Path $script:BackupPath 'lib/b.bin') -Raw).Trim() | Should -Be 'old-b'
    }

    It "Returns false for an untracked path and leaves the baseline unchanged" {
        $other = Join-Path $script:Root 'lib/other.bin'
        Set-Content -LiteralPath $other -Value 'x' -Encoding ASCII
        $before = Get-Content -LiteralPath $script:BaselinePath -Raw

        (Update-OpenPathIntegrityEntry -Path $other) | Should -BeFalse

        (Get-Content -LiteralPath $script:BaselinePath -Raw) | Should -Be $before
        Test-Path -LiteralPath (Join-Path $script:BackupPath 'lib/other.bin') | Should -BeFalse
    }

    It "Returns false when the baseline is missing" {
        Remove-Item -LiteralPath $script:BaselinePath -Force
        (Update-OpenPathIntegrityEntry -Path $script:FileA) | Should -BeFalse
    }

    It "Returns false without throwing when the baseline is corrupt" {
        Set-Content -LiteralPath $script:BaselinePath -Value '{not json' -Encoding UTF8
        { Update-OpenPathIntegrityEntry -Path $script:FileA } | Should -Not -Throw
        (Update-OpenPathIntegrityEntry -Path $script:FileA) | Should -BeFalse
    }
}

Describe "Invoke-OpenPathFirefoxNativeHostCompiledEnsure integrity refresh" {
    BeforeAll {
        $modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $modulePath "Common.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $modulePath "Browser.Common.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $modulePath "Browser.FirefoxNativeHost.psm1") -Force -Global -ErrorAction Stop
    }

    BeforeEach {
        $script:EnsureNative = Join-Path $TestDrive ('native-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:EnsureNative -Force | Out-Null
        $script:EnsureManifest = Join-Path $script:EnsureNative 'whitelist_native_host.json'
        $script:ExePath = Join-Path $script:EnsureNative 'OpenPath-NativeHost.exe'
        Mock -ModuleName Browser.FirefoxNativeHost Update-OpenPathIntegrityEntry { $true }
        Mock -ModuleName Browser.FirefoxNativeHost Write-OpenPathNativeHostFallbackState { }
        Mock -ModuleName Browser.FirefoxNativeHost Sync-OpenPathFirefoxNativeHostMessagingManifest { $false }
    }

    It "Refreshes the integrity entry for the executable when it was built now" {
        $exe = $script:ExePath
        Mock -ModuleName Browser.FirefoxNativeHost Build-OpenPathFirefoxNativeHostExecutable {
            [pscustomobject]@{ Status = 'Built'; BuiltNow = $true; ExecutablePath = $exe; ExecutableSha256 = 'x'; HostSource = 'c' }
        }.GetNewClosure()

        Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:EnsureNative -OpenPathRoot $TestDrive -ManifestPath $script:EnsureManifest | Out-Null

        Should -Invoke -ModuleName Browser.FirefoxNativeHost Update-OpenPathIntegrityEntry -Times 1 -Exactly -ParameterFilter { $Path -eq $exe }
    }

    It "Does not refresh when the build was skipped or failed" {
        $exe = $script:ExePath
        Mock -ModuleName Browser.FirefoxNativeHost Build-OpenPathFirefoxNativeHostExecutable {
            [pscustomobject]@{ Status = 'BuildSkipped'; BuiltNow = $false; ExecutablePath = $exe; ExecutableSha256 = 'x'; HostSource = 'c' }
        }.GetNewClosure()
        Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:EnsureNative -OpenPathRoot $TestDrive -ManifestPath $script:EnsureManifest | Out-Null

        Mock -ModuleName Browser.FirefoxNativeHost Build-OpenPathFirefoxNativeHostExecutable { throw 'compile boom' }
        Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:EnsureNative -OpenPathRoot $TestDrive -ManifestPath $script:EnsureManifest | Out-Null

        Should -Invoke -ModuleName Browser.FirefoxNativeHost Update-OpenPathIntegrityEntry -Times 0 -Exactly
    }

    It "Leaves the baseline alone when the agent update lock is held by someone else" {
        # A concurrent self-update owns the lock and is about to write a whole new
        # baseline; a read-modify-write of the old one here would clobber it.
        $exe = $script:ExePath
        Mock -ModuleName Browser.FirefoxNativeHost Enter-OpenPathAgentUpdateLock { [pscustomobject]@{ Acquired = $false } }
        Mock -ModuleName Browser.FirefoxNativeHost Exit-OpenPathAgentUpdateLock { }
        Mock -ModuleName Browser.FirefoxNativeHost Build-OpenPathFirefoxNativeHostExecutable {
            [pscustomobject]@{ Status = 'Built'; BuiltNow = $true; ExecutablePath = $exe; ExecutableSha256 = 'x'; HostSource = 'c' }
        }.GetNewClosure()

        Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:EnsureNative -OpenPathRoot $TestDrive -ManifestPath $script:EnsureManifest | Out-Null

        Should -Invoke -ModuleName Browser.FirefoxNativeHost Build-OpenPathFirefoxNativeHostExecutable -Times 1 -Exactly
        Should -Invoke -ModuleName Browser.FirefoxNativeHost Update-OpenPathIntegrityEntry -Times 0 -Exactly
    }

    It "Holds the agent update lock during the build and releases it afterwards" {
        $exe = $script:ExePath
        $probe = [pscustomobject]@{ Held = $false }
        Mock -ModuleName Browser.FirefoxNativeHost Build-OpenPathFirefoxNativeHostExecutable {
            # A different thread cannot take the lock while the build runs.
            $ps = [powershell]::Create()
            $null = $ps.AddScript({
                $m = [System.Threading.Mutex]::new($false, 'Global\OpenPathAgentUpdateLock')
                try { $got = $m.WaitOne(0); if ($got) { $m.ReleaseMutex() }; -not $got } finally { $m.Dispose() }
            })
            $probe.Held = [bool]($ps.Invoke() | Select-Object -First 1)
            $ps.Dispose()
            [pscustomobject]@{ Status = 'Built'; BuiltNow = $true; ExecutablePath = $exe; ExecutableSha256 = 'x'; HostSource = 'c' }
        }.GetNewClosure()

        Invoke-OpenPathFirefoxNativeHostCompiledEnsure -NativeRoot $script:EnsureNative -OpenPathRoot $TestDrive -ManifestPath $script:EnsureManifest | Out-Null

        $probe.Held | Should -BeTrue
        $after = Enter-OpenPathAgentUpdateLock -TimeoutMilliseconds 0
        try { $after.Acquired | Should -BeTrue } finally { Exit-OpenPathAgentUpdateLock -Lock $after }
    }
}

Describe "Integrity backup restore" {
    BeforeAll {
        $modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $modulePath "Common.psm1") -Force -Global -ErrorAction Stop
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('integrity-restore-' + [guid]::NewGuid().ToString('N'))
        $script:BaselinePath = Join-Path $script:Root 'data/integrity-baseline.json'
        $script:BackupPath = Join-Path $script:Root 'data/integrity-backup'
        $script:FileA = Join-Path $script:Root 'lib/a.ps1'
        $script:BackupA = Join-Path $script:BackupPath 'lib/a.ps1'
        New-Item -ItemType Directory -Path (Split-Path $script:FileA -Parent) -Force | Out-Null
        New-Item -ItemType Directory -Path (Split-Path $script:BackupA -Parent) -Force | Out-Null
        Set-Content -LiteralPath $script:FileA -Value 'tampered' -Encoding ASCII
        Set-Content -LiteralPath $script:BackupA -Value 'good' -Encoding ASCII
        $script:GoodHash = (Get-FileHash -LiteralPath $script:BackupA -Algorithm SHA256).Hash
        [PSCustomObject]@{
            generatedAt = '2026-01-01T00:00:00Z'
            entryCount = 1
            entries = @([PSCustomObject]@{ path = $script:FileA; hash = $script:GoodHash })
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:BaselinePath -Encoding UTF8
        $r = $script:Root
        $bl = $script:BaselinePath
        $bk = $script:BackupPath
        InModuleScope Common -Parameters @{ r = $r; bl = $bl; bk = $bk } {
            $script:OpenPathRoot = $r
            $script:IntegrityBaselinePath = $bl
            $script:IntegrityBackupPath = $bk
        }
    }

    It "Restores a backup only when its hash matches the baseline entry" {
        $path = $script:FileA
        $result = InModuleScope Common -Parameters @{ Path = $path } {
            Restore-OpenPathIntegrity -IntegrityResult ([PSCustomObject]@{
                BaselinePresent = $true
                MissingFiles    = @()
                TamperedFiles   = @($Path)
                Errors          = @()
            })
        }

        $result.RestoredFiles | Should -Contain $path
        @($result.PendingFiles).Count | Should -Be 0
        (Get-Content -LiteralPath $path -Raw).Trim() | Should -Be 'good'
    }

    It "Leaves a file pending when the backup hash differs from the baseline (<Case>)" -ForEach @(
        @{ Case = 'different-bytes'; Content = 'corrupt' }
        @{ Case = 'zero-filled'; Content = $null }
    ) {
        if ($null -eq $Content) {
            [System.IO.File]::WriteAllBytes($script:BackupA, (New-Object byte[] 279))
        }
        else {
            Set-Content -LiteralPath $script:BackupA -Value $Content -Encoding ASCII
        }
        $path = $script:FileA
        $result = InModuleScope Common -Parameters @{ Path = $path } {
            Restore-OpenPathIntegrity -IntegrityResult ([PSCustomObject]@{
                BaselinePresent = $true
                MissingFiles    = @()
                TamperedFiles   = @($Path)
                Errors          = @()
            })
        }

        $result.RestoredFiles | Should -Not -Contain $path
        $result.PendingFiles | Should -Contain $path
        (Get-Content -LiteralPath $path -Raw).Trim() | Should -Be 'tampered'
    }

    It "Leaves a missing backup pending without touching the file" {
        Remove-Item -LiteralPath $script:BackupA -Force
        $path = $script:FileA
        $result = InModuleScope Common -Parameters @{ Path = $path } {
            Restore-OpenPathIntegrity -IntegrityResult ([PSCustomObject]@{
                BaselinePresent = $true
                MissingFiles    = @()
                TamperedFiles   = @($Path)
                Errors          = @()
            })
        }

        $result.RestoredFiles | Should -Not -Contain $path
        $result.PendingFiles | Should -Contain $path
        (Get-Content -LiteralPath $path -Raw).Trim() | Should -Be 'tampered'
    }
}

Describe "Root launcher integrity coverage" {
    BeforeAll {
        $modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $modulePath "Common.psm1") -Force -Global -ErrorAction Stop
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('launcher-root-' + [guid]::NewGuid().ToString('N'))
        $script:Launcher = Join-Path $script:Root 'OpenPath.ps1'
        $script:Tracked = Join-Path $script:Root 'lib/tracked.ps1'
        New-Item -ItemType Directory -Path (Split-Path $script:Tracked -Parent) -Force | Out-Null
        Set-Content -LiteralPath $script:Launcher -Value 'Write-Output "launcher"' -Encoding ASCII
        Set-Content -LiteralPath $script:Tracked -Value 'Write-Output "tracked"' -Encoding ASCII
        $script:BaselinePath = Join-Path $script:Root 'data/integrity-baseline.json'
        $script:BackupPath = Join-Path $script:Root 'data/integrity-backup'
        $r = $script:Root
        $bl = $script:BaselinePath
        $bk = $script:BackupPath
        InModuleScope Common -Parameters @{ r = $r; bl = $bl; bk = $bk } {
            $script:OpenPathRoot = $r
            $script:IntegrityBaselinePath = $bl
            $script:IntegrityBackupPath = $bk
        }
    }

    It "Includes the root launcher in the critical file list" {
        InModuleScope Common {
            @(Get-OpenPathCriticalFiles | Where-Object { (([string]$_ -split '[\\/]')[-1]) -eq 'OpenPath.ps1' }).Count | Should -Be 1
        }
    }

    It "Does not treat a critical file absent from an older baseline as tampered" {
        New-Item -ItemType Directory -Path (Split-Path $script:BaselinePath -Parent) -Force | Out-Null
        $trackedHash = (Get-FileHash -LiteralPath $script:Tracked -Algorithm SHA256).Hash
        [PSCustomObject]@{
            generatedAt = '2026-01-01T00:00:00Z'
            entryCount = 1
            entries = @([PSCustomObject]@{ path = $script:Tracked; hash = $trackedHash })
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:BaselinePath -Encoding UTF8

        $result = InModuleScope Common { Test-OpenPathIntegrity }

        $result.Healthy | Should -BeTrue
        $result.BaselinePresent | Should -BeTrue
        $result.CheckedFiles | Should -Be 1
        @($result.TamperedFiles).Count | Should -Be 0
        @($result.MissingFiles).Count | Should -Be 0
    }

    It "Adds the root launcher when the baseline is regenerated" {
        InModuleScope Common {
            New-OpenPathIntegrityBaseline | Should -BeTrue
            $baseline = Get-Content -LiteralPath $script:IntegrityBaselinePath -Raw | ConvertFrom-Json
            $launcher = Join-Path $script:OpenPathRoot 'OpenPath.ps1'
            $entry = @($baseline.entries | Where-Object { (([string]$_.path -split '[\\/]')[-1]) -eq 'OpenPath.ps1' })[0]

            $entry | Should -Not -BeNullOrEmpty
            $entry.hash | Should -Be (Get-FileHash -LiteralPath $launcher -Algorithm SHA256).Hash
        }
    }
}

Describe "Integrity baseline writers take the agent update lock" {
    BeforeAll {
        $modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"
        Import-Module (Join-Path $modulePath "Common.psm1") -Force -Global -ErrorAction Stop

        function Start-IntegrityLockHolder {
            param([Parameter(Mandatory = $true)][string]$Name)
            $release = [System.Threading.ManualResetEventSlim]::new($false)
            $acquired = [System.Threading.ManualResetEventSlim]::new($false)
            $powerShell = [powershell]::Create()
            $null = $powerShell.AddScript({
                    param($MutexName, $Release, $Acquired)
                    $mutex = [System.Threading.Mutex]::new($false, $MutexName)
                    $null = $mutex.WaitOne()
                    $Acquired.Set()
                    $null = $Release.Wait(15000)
                    try { $mutex.ReleaseMutex() } catch { }
                    $mutex.Dispose()
                }).AddArgument($Name).AddArgument($release).AddArgument($acquired)
            $handle = $powerShell.BeginInvoke()
            if (-not $acquired.Wait(5000)) { throw "The integrity lock holder for $Name did not start" }
            return [pscustomobject]@{ Release = $release; PowerShell = $powerShell; Handle = $handle }
        }

        function Stop-IntegrityLockHolder {
            param([AllowNull()][object]$Holder)
            if (-not $Holder) { return }
            $Holder.Release.Set()
            try { $null = $Holder.PowerShell.EndInvoke($Holder.Handle) } catch { }
            $Holder.PowerShell.Dispose()
        }
    }

    BeforeEach {
        $script:Root = Join-Path $TestDrive ('integrity-lock-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'data') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'lib') -Force | Out-Null
        $script:FileA = Join-Path $script:Root 'lib/a.bin'
        $script:FileB = Join-Path $script:Root 'lib/b.bin'
        Set-Content -LiteralPath $script:FileA -Value 'old-a' -Encoding ASCII
        Set-Content -LiteralPath $script:FileB -Value 'old-b' -Encoding ASCII
        $script:BaselinePath = Join-Path $script:Root 'data/integrity-baseline.json'
        $script:BackupPath = Join-Path $script:Root 'data/integrity-backup'
        $r = $script:Root; $bl = $script:BaselinePath; $bk = $script:BackupPath
        $script:LockName = "Global\OpenPathTest.IntegrityWriter.$([guid]::NewGuid().ToString('N'))"
        $lockName = $script:LockName
        InModuleScope Common -Parameters @{ r = $r; bl = $bl; bk = $bk; lockName = $lockName } {
            $script:OpenPathRoot = $r
            $script:IntegrityBaselinePath = $bl
            $script:IntegrityBackupPath = $bk
            $script:OpenPathAgentUpdateLockName = $lockName
        }
        $hashA = (Get-FileHash -LiteralPath $script:FileA -Algorithm SHA256).Hash
        $hashB = (Get-FileHash -LiteralPath $script:FileB -Algorithm SHA256).Hash
        [PSCustomObject]@{
            generatedAt = '2026-01-01T00:00:00Z'
            entryCount  = 2
            entries     = @(
                [PSCustomObject]@{ path = $script:FileA; hash = $hashA },
                [PSCustomObject]@{ path = $script:FileB; hash = $hashB }
            )
        } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $script:BaselinePath -Encoding UTF8
        New-Item -ItemType Directory -Path (Join-Path $script:BackupPath 'lib') -Force | Out-Null
        Set-Content -LiteralPath (Join-Path $script:BackupPath 'lib/a.bin') -Value 'old-a' -Encoding ASCII
        Set-Content -LiteralPath (Join-Path $script:BackupPath 'lib/b.bin') -Value 'old-b' -Encoding ASCII
    }

    It "refuses to write the baseline while another process holds the lock" {
        $before = (Get-FileHash -LiteralPath $script:BaselinePath -Algorithm SHA256).Hash
        $holder = Start-IntegrityLockHolder -Name $script:LockName
        try {
            $result = InModuleScope Common -Parameters @{ Path = $script:FileA } {
                $script:logs = [System.Collections.Generic.List[string]]::new()
                Mock Write-OpenPathLog { param($Message, $Level) $script:logs.Add([string]$Message) }
                [pscustomobject]@{
                    Baseline = [bool](New-OpenPathIntegrityBaseline)
                    Backup   = [bool](Save-OpenPathIntegrityBackup)
                    Entry    = [bool](Update-OpenPathIntegrityEntry -Path $Path)
                    Logs     = @($script:logs)
                }
            }

            $result.Baseline | Should -BeFalse
            $result.Backup | Should -BeFalse
            $result.Entry | Should -BeFalse
            ($result.Logs -join "`n") | Should -Match 'integrity_write_lock_busy'
            (Get-FileHash -LiteralPath $script:BaselinePath -Algorithm SHA256).Hash | Should -Be $before
        }
        finally {
            Stop-IntegrityLockHolder -Holder $holder
        }
    }

    It "writes when the caller already holds the lock" {
        Set-Content -LiteralPath $script:FileA -Value 'new-a' -Encoding ASCII
        $result = InModuleScope Common -Parameters @{ Path = $script:FileA } {
            Mock Write-OpenPathLog { }
            $lock = Enter-OpenPathEndpointLock -Lock AgentUpdate -TimeoutMilliseconds 0
            try {
                [pscustomobject]@{
                    Entry    = [bool](Update-OpenPathIntegrityEntry -Path $Path)
                    Baseline = [bool](New-OpenPathIntegrityBaseline)
                    Backup   = [bool](Save-OpenPathIntegrityBackup)
                }
            }
            finally {
                Exit-OpenPathEndpointLock -Handle $lock
            }
        }

        $result.Baseline | Should -BeTrue
        $result.Backup | Should -BeTrue
        $result.Entry | Should -BeTrue
    }

    It "takes and releases a free lock" {
        $result = InModuleScope Common -Parameters @{ Path = $script:FileA } {
            Mock Write-OpenPathLog { }
            [pscustomobject]@{
                Baseline = [bool](New-OpenPathIntegrityBaseline)
                Backup   = [bool](Save-OpenPathIntegrityBackup)
            }
        }
        $result.Baseline | Should -BeTrue
        $result.Backup | Should -BeTrue

        $holder = Start-IntegrityLockHolder -Name $script:LockName
        Stop-IntegrityLockHolder -Holder $holder
    }

    It "cannot rewrite the baseline from Restore-OpenPathIntegrity without the lock" {
        Set-Content -LiteralPath $script:FileA -Value 'tampered-a' -Encoding ASCII
        $before = (Get-FileHash -LiteralPath $script:BaselinePath -Algorithm SHA256).Hash
        $holder = Start-IntegrityLockHolder -Name $script:LockName
        try {
            InModuleScope Common -Parameters @{ Path = $script:FileA } {
                Mock Write-OpenPathLog { }
                Restore-OpenPathIntegrity -IntegrityResult ([pscustomobject]@{
                        BaselinePresent = $true
                        MissingFiles    = @()
                        TamperedFiles   = @($Path)
                        Errors          = @()
                    }) | Out-Null
            }
            (Get-FileHash -LiteralPath $script:BaselinePath -Algorithm SHA256).Hash | Should -Be $before
        }
        finally {
            Stop-IntegrityLockHolder -Holder $holder
        }
    }
}
