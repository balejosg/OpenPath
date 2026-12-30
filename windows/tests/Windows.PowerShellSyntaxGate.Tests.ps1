Describe "PowerShell syntax gate" {
    BeforeAll {
        $script:GatePath = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') 'tests') (Join-Path (Join-Path 'e2e' 'ci') 'test-windows-powershell-syntax.ps1')
        $script:ShellPath = (Get-Process -Id $PID).Path

        function script:Invoke-Gate {
            param([hashtable]$Files)
            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $windows = Join-Path $root 'windows'
            New-Item -ItemType Directory -Path $windows -Force | Out-Null
            foreach ($name in $Files.Keys) {
                [System.IO.File]::WriteAllBytes((Join-Path $windows $name), [byte[]]$Files[$name])
            }
            $previousErrorActionPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $output = @(& $script:ShellPath -NoProfile -File $script:GatePath -Root $root 2>&1 | ForEach-Object { [string]$_ })
                $exitCode = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $previousErrorActionPreference
            }
            return [pscustomobject]@{ ExitCode = $exitCode; Output = ($output -join "`n") }
        }

        $script:Utf8 = [System.Text.UTF8Encoding]::new($false)
        $script:Bom = [byte[]](0xEF, 0xBB, 0xBF)
        # 'ｒ' is EF BD 92 in UTF-8; Windows PowerShell 5.1 reads a BOM-less file as
        # Windows-1252, where 0x92 is a closing single quote that ends the string.
        $script:Fullwidth = "$([char]0xFF27)$([char]0xFF4F)$([char]0xFF52)"
    }

    It "rejects a non-ASCII literal in a file without a BOM, which Windows PowerShell 5.1 misreads" {
        $run = Invoke-Gate -Files @{ 'bad.ps1' = $script:Utf8.GetBytes("`$name = '$($script:Fullwidth)'`n") }

        $run.ExitCode | Should -Be 1
        $run.Output | Should -Match 'bad\.ps1:1: NonAsciiWithoutBom'
    }

    It "accepts non-ASCII in comments without a BOM and in literals with a BOM" {
        $comment = $script:Utf8.GetBytes("# caf$([char]0x00E9) $([char]0x2014) note`n`$x = 'plain'`n")
        $withBom = $script:Bom + $script:Utf8.GetBytes("`$name = '$($script:Fullwidth)'`n")

        $run = Invoke-Gate -Files @{ 'comment.ps1' = $comment; 'bom.ps1' = $withBom }

        $run.ExitCode | Should -Be 0 -Because $run.Output
        $run.Output | Should -Match 'Parsed 2 PowerShell source files'
    }

    It "keeps every repository PowerShell source readable by Windows PowerShell 5.1" {
        $repoRoot = (Resolve-Path (Join-Path (Join-Path $PSScriptRoot '..') '..')).Path
        $output = @(& $script:ShellPath -NoProfile -File $script:GatePath -Root $repoRoot 2>&1 | ForEach-Object { [string]$_ })

        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
    }
}
