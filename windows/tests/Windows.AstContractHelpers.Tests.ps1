#Requires -Modules Pester

Describe 'AstContractHelpers' {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'AstContractHelpers.psm1') -Force

        $script:FixtureDir = Join-Path $TestDrive 'ast-contract-helpers'
        New-Item -ItemType Directory -Path $script:FixtureDir -Force | Out-Null

        function script:Write-FakeFixture {
            param(
                [Parameter(Mandatory = $true)][string]$Name,
                [Parameter(Mandatory = $true)][string]$Content
            )

            $path = Join-Path $script:FixtureDir $Name
            [System.IO.File]::WriteAllText($path, $Content, [System.Text.Encoding]::ASCII)
            return $path
        }

        $script:ParseValid = Write-FakeFixture -Name 'parse-valid.ps1' -Content @'
function Get-SampleValue {
    return 1
}
'@
        $script:ParseInvalid = Write-FakeFixture -Name 'parse-invalid.ps1' -Content @'
function Get-BrokenValue {
'@
        $script:FunctionsFile = Write-FakeFixture -Name 'functions.ps1' -Content @'
function Invoke-Beta {
    Write-Host 'beta-body'
}

function Invoke-Alpha {
    Write-Host 'alpha-body'
}
'@
        $script:CallsFile = Write-FakeFixture -Name 'calls.ps1' -Content @'
Invoke-Update -Name 'value' -Count 3
Invoke-Switch -Force -Enabled:$true

# Invoke-CommentOnly -Name 'value'
$commentTrap = 'Invoke-StringOnly -Name value'
'@
        $script:ForbidsFile = Write-FakeFixture -Name 'forbids.ps1' -Content @'
# Invoke-Forbidden -Force
$text = 'Invoke-Forbidden -Force'
'@
        $script:ForbiddenRealFile = Write-FakeFixture -Name 'forbidden-real.ps1' -Content @'
Invoke-Forbidden -Force
'@
        $script:OrderFile = Write-FakeFixture -Name 'order.ps1' -Content @'
function Invoke-Workflow {
    # Invoke-After
    Invoke-Before -Mode fast
    Invoke-Auxiliary
    Invoke-After -Mode slow
}
'@
        $script:ReversedOrderFile = Write-FakeFixture -Name 'order-reversed.ps1' -Content @'
function Invoke-Workflow {
    # Invoke-Before
    Invoke-After
    Invoke-Auxiliary
    Invoke-Before -Mode fast
}
'@
        $script:ExportsFile = Write-FakeFixture -Name 'exports.psm1' -Content @'
function Top-Level-A {
    return 'a'
}

function Top-Level-Host {
    function Nested-Helper {
        Write-Host 'nested'
        return 'nested'
    }
    Write-Host 'host'
    return 'host'
}

function Top-Level-B {
    return 'b'
}

Export-ModuleMember -Function Top-Level-A, Top-Level-B
'@
    }

    Context 'Get-OpenPathAstParse' {
        It 'caches parsed files by full path' {
            $first = Get-OpenPathAstParse -Path $script:ParseValid
            $second = Get-OpenPathAstParse -Path $script:ParseValid

            [object]::ReferenceEquals($first, $second) | Should -BeTrue
            $first.Errors.Count | Should -Be 0
            $first.Path | Should -Be ([System.IO.Path]::GetFullPath($script:ParseValid))
            $null -eq $first.Ast | Should -BeFalse
        }

        It 'throws on parse errors unless AllowParseErrors is supplied' {
            { Get-OpenPathAstParse -Path $script:ParseInvalid } | Should -Throw

            $parsed = Get-OpenPathAstParse -Path $script:ParseInvalid -AllowParseErrors
            ($parsed.Errors.Count -gt 0) | Should -BeTrue
        }
    }

    Context 'Get-OpenPathAstFunction' {
        It 'extracts only the requested function body regardless of order' {
            $definition = Get-OpenPathAstFunction -Path $script:FunctionsFile -Name 'Invoke-Alpha'

            $definition.Name | Should -Be 'Invoke-Alpha'
            $definition.Body.Extent.Text | Should -Match 'alpha-body'
            $definition.Body.Extent.Text | Should -Not -Match 'beta-body'

            $parsed = Get-OpenPathAstParse -Path $script:FunctionsFile
            $fromAst = Get-OpenPathAstFunction -Ast $parsed.Ast -Name 'Invoke-Beta'
            $fromAst.Name | Should -Be 'Invoke-Beta'
            $fromAst.Body.Extent.Text | Should -Match 'beta-body'
        }

        It 'throws for missing and duplicate function definitions' {
            { Get-OpenPathAstFunction -Path $script:FunctionsFile -Name 'Missing-Function' } | Should -Throw

            $duplicate = Write-FakeFixture -Name 'duplicate.ps1' -Content @'
function Invoke-Duplicate { return 1 }
function Invoke-Duplicate { return 2 }
'@
            { Get-OpenPathAstFunction -Path $duplicate -Name 'Invoke-Duplicate' } | Should -Throw
        }
    }

    Context 'Get-OpenPathAstCommands and Assert-OpenPathAstCallsCommand' {
        It 'finds literal command invocations with parameters and values' {
            $parsed = Get-OpenPathAstParse -Path $script:CallsFile
            $commands = @(Get-OpenPathAstCommands -Ast $parsed.Ast -Name 'Invoke-Update')

            $commands.Count | Should -Be 1
            $commands[0].Name | Should -Be 'Invoke-Update'
            ($commands[0].ParameterNames -contains 'Name') | Should -BeTrue
            $commands[0].ParameterValues['Count'] | Should -Be 3
        }

        It 'accepts a real invocation with required parameters and values' {
            $parsed = Get-OpenPathAstParse -Path $script:CallsFile

            {
                Assert-OpenPathAstCallsCommand -Ast $parsed.Ast -CommandName 'Invoke-Update' `
                    -WithParameter @('Name', 'Count') `
                    -WithParameterValue @{ Name = 'value'; Count = 3 } `
                    -Because 'test fixture'
            } | Should -Not -Throw

            {
                Assert-OpenPathAstCallsCommand -Ast $parsed.Ast -CommandName 'Invoke-Switch' `
                    -WithParameterValue @{ Enabled = $true }
            } | Should -Not -Throw
        }

        It 'fails when the command only appears in a comment or a string literal' {
            $parsed = Get-OpenPathAstParse -Path $script:CallsFile

            {
                Assert-OpenPathAstCallsCommand -Ast $parsed.Ast -CommandName 'Invoke-CommentOnly'
            } | Should -Throw
            {
                Assert-OpenPathAstCallsCommand -Ast $parsed.Ast -CommandName 'Invoke-StringOnly'
            } | Should -Throw
            {
                Assert-OpenPathAstCallsCommand -Ast $parsed.Ast -CommandName 'Invoke-Update' `
                    -WithParameterValue @{ Name = 'wrong' }
            } | Should -Throw
        }

        It 'excludes commands inside nested functions when requested' {
            $parsed = Get-OpenPathAstParse -Path $script:ExportsFile
            $all = @(Get-OpenPathAstCommands -Ast $parsed.Ast)
            $topLevel = @(Get-OpenPathAstCommands -Ast $parsed.Ast -ExcludeNestedFunctions)

            ($all.Count -gt $topLevel.Count) | Should -BeTrue
            @(($topLevel | Where-Object { $_.Name -eq 'Export-ModuleMember' })).Count | Should -Be 1
        }
    }

    Context 'Assert-OpenPathAstForbidsCommand' {
        It 'passes when the forbidden name only appears in comments or strings' {
            $parsed = Get-OpenPathAstParse -Path $script:ForbidsFile

            {
                Assert-OpenPathAstForbidsCommand -Ast $parsed.Ast -CommandName 'Invoke-Forbidden' -Because 'test fixture'
            } | Should -Not -Throw
        }

        It 'fails when a real forbidden command invocation exists' {
            $parsed = Get-OpenPathAstParse -Path $script:ForbiddenRealFile

            {
                Assert-OpenPathAstForbidsCommand -Ast $parsed.Ast -CommandName 'Invoke-Forbidden'
            } | Should -Throw
        }
    }

    Context 'Assert-OpenPathAstCommandOrder' {
        It 'passes when the real Before invocation precedes After' {
            $parsed = Get-OpenPathAstParse -Path $script:OrderFile

            {
                Assert-OpenPathAstCommandOrder -Ast $parsed.Ast -Before 'Invoke-Before' -After 'Invoke-After' `
                    -BeforeParameter 'Mode' -AfterParameter 'Mode' -Because 'test fixture'
            } | Should -Not -Throw
        }

        It 'fails when the real order is reversed even with comments and helpers between' {
            $parsed = Get-OpenPathAstParse -Path $script:ReversedOrderFile

            {
                Assert-OpenPathAstCommandOrder -Ast $parsed.Ast -Before 'Invoke-Before' -After 'Invoke-After'
            } | Should -Throw
        }
    }

    Context 'Exported and top-level function helpers' {
        It 'extracts exported functions and excludes nested functions from top-level names' {
            $exported = @(Get-OpenPathAstExportedFunctions -Path $script:ExportsFile | Sort-Object)
            $topLevel = @(Get-OpenPathAstTopLevelFunctions -Path $script:ExportsFile | Sort-Object)

            ($exported -join ',') | Should -Be 'Top-Level-A,Top-Level-B'
            ($topLevel -join ',') | Should -Be 'Top-Level-A,Top-Level-B,Top-Level-Host'
        }
    }
}
