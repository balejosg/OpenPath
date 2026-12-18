# Pure PowerShell AST helpers for source-text contract tests.
# Compatible with Windows PowerShell 5.1 and PowerShell 7+.
# No production files are executed or imported.

$script:ParsedFileCache = @{}

function Get-OpenPathAstParse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$AllowParseErrors
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $parsed = $null
    if ($script:ParsedFileCache.ContainsKey($fullPath)) {
        $parsed = $script:ParsedFileCache[$fullPath]
    }
    else {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile(
            $fullPath,
            [ref]$tokens,
            [ref]$parseErrors
        )
        $parsed = [pscustomobject]@{
            Path   = $fullPath
            Ast    = $ast
            Tokens = @($tokens)
            Errors = @($parseErrors)
        }
        $script:ParsedFileCache[$fullPath] = $parsed
    }

    if (-not $AllowParseErrors -and $parsed.Errors.Count -gt 0) {
        $messages = @($parsed.Errors | ForEach-Object { [string]$_.Message }) -join '; '
        throw "Parse error in ${fullPath}: ${messages}"
    }
    return $parsed
}

function Find-OpenPathAstFunctionDefinitions {
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Language.Ast]$Ast,
        [Parameter(Mandatory = $true)][string]$Name
    )

    $definitions = @($Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -ieq $Name
            }, $true))
    return $definitions
}

function Get-OpenPathAstFunction {
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    param(
        [Parameter(Mandatory = $true, ParameterSetName = 'Path')][string]$Path,
        [Parameter(Mandatory = $true, ParameterSetName = 'Ast')][System.Management.Automation.Language.Ast]$Ast,
        [Parameter(Mandatory = $true)][string]$Name
    )

    if ($PSCmdlet.ParameterSetName -eq 'Path') {
        $parsed = Get-OpenPathAstParse -Path $Path
        $ast = $parsed.Ast
        $sourceLabel = $parsed.Path
    }
    else {
        $ast = $Ast
        $sourceLabel = '<Ast>'
    }

    $definitions = @(Find-OpenPathAstFunctionDefinitions -Ast $ast -Name $Name)
    if ($definitions.Count -eq 0) {
        throw "Function '$Name' was not found in $sourceLabel."
    }
    if ($definitions.Count -gt 1) {
        throw "Function '$Name' appears $($definitions.Count) times in $sourceLabel."
    }
    return $definitions[0]
}

function Get-OpenPathAstLiteralValue {
    param([object]$Expression)

    if ($null -eq $Expression) {
        return $null
    }
    if ($Expression -is [System.Management.Automation.Language.StringConstantExpressionAst]) {
        return [string]$Expression.Value
    }
    if ($Expression -is [System.Management.Automation.Language.ConstantExpressionAst]) {
        return $Expression.Value
    }
    if ($Expression -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) {
        return [string]$Expression.Value
    }
    if ($Expression -is [System.Management.Automation.Language.VariableExpressionAst]) {
        return [string]$Expression.Extent.Text
    }
    return [string]$Expression.Extent.Text
}

function Get-OpenPathAstCommandRecords {
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Language.Ast]$Ast,
        [string]$Name = '',
        [switch]$ExcludeNestedFunctions
    )

    $commands = @($Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst]
            }, $true))

    $records = @()
    foreach ($command in $commands) {
        $commandName = $command.GetCommandName()
        if ([string]::IsNullOrEmpty($commandName)) {
            continue
        }
        if ($Name -and $commandName -ine $Name) {
            continue
        }
        $skip = $false
        if ($ExcludeNestedFunctions) {
            $parent = $command.Parent
            while ($null -ne $parent) {
                if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    -not [object]::ReferenceEquals($parent, $Ast)) {
                    $skip = $true
                    break
                }
                $parent = $parent.Parent
            }
        }
        if ($skip) {
            continue
        }

        $elements = @($command.CommandElements)
        $parameters = @()
        $parameterNames = @()
        $parameterValues = @{}
        $arguments = @()
        for ($index = 1; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                $parameterName = [string]$element.ParameterName
                $parameters += $element
                $parameterNames += $parameterName
                $valueExpression = $element.Argument
                if ($null -eq $valueExpression -and $index + 1 -lt $elements.Count) {
                    $next = $elements[$index + 1]
                    if ($next -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                        $valueExpression = $next
                    }
                }
                if ($null -ne $valueExpression) {
                    $parameterValues[$parameterName] = Get-OpenPathAstLiteralValue -Expression $valueExpression
                }
                continue
            }
            $literalValue = Get-OpenPathAstLiteralValue -Expression $element
            if ($null -ne $literalValue) {
                $arguments += $literalValue
            }
        }

        $records += [pscustomobject]@{
            Name            = [string]$commandName
            Command         = $command
            Parameters      = @($parameters)
            ParameterNames  = @($parameterNames)
            Arguments       = @($arguments)
            ParameterValues = $parameterValues
            StartOffset     = [int]$command.Extent.StartOffset
            LineNumber      = [int]$command.Extent.StartLineNumber
        }
    }
    return @($records)
}

function Get-OpenPathAstCommands {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Language.Ast]$Ast,
        [string]$Name = '',
        [switch]$ExcludeNestedFunctions
    )

    if ($ExcludeNestedFunctions) {
        return @(Get-OpenPathAstCommandRecords -Ast $Ast -Name $Name -ExcludeNestedFunctions)
    }
    return @(Get-OpenPathAstCommandRecords -Ast $Ast -Name $Name)
}

function Test-OpenPathAstParameterMatch {
    param(
        [Parameter(Mandatory = $true)][object]$Record,
        [Parameter(Mandatory = $true)][string]$ParameterName
    )

    foreach ($name in @($Record.ParameterNames)) {
        if ([string]$name -ieq $ParameterName) {
            return $true
        }
    }
    return $false
}

function Test-OpenPathAstValueMatch {
    param(
        [object]$Actual,
        [object]$Expected
    )

    if ($Expected -is [bool]) {
        try {
            return ([bool]$Actual) -eq $Expected
        }
        catch {
            return $false
        }
    }
    return ([string]$Actual) -eq ([string]$Expected)
}

function Assert-OpenPathAstCallsCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Language.Ast]$Ast,
        [Parameter(Mandatory = $true)][string]$CommandName,
        [string[]]$WithParameter = @(),
        [hashtable]$WithParameterValue = @{},
        [string]$Because = ''
    )

    $records = @(Get-OpenPathAstCommands -Ast $Ast -Name $CommandName)
    foreach ($record in $records) {
        $matchesAll = $true
        foreach ($parameter in @($WithParameter)) {
            if (-not (Test-OpenPathAstParameterMatch -Record $record -ParameterName $parameter)) {
                $matchesAll = $false
                break
            }
        }
        if ($matchesAll) {
            foreach ($key in @($WithParameterValue.Keys)) {
                if (-not (Test-OpenPathAstParameterMatch -Record $record -ParameterName ([string]$key))) {
                    $matchesAll = $false
                    break
                }
                $actual = $null
                foreach ($existingKey in @($record.ParameterValues.Keys)) {
                    if ([string]$existingKey -ieq [string]$key) {
                        $actual = $record.ParameterValues[$existingKey]
                        break
                    }
                }
                if (-not (Test-OpenPathAstValueMatch -Actual $actual -Expected $WithParameterValue[$key])) {
                    $matchesAll = $false
                    break
                }
            }
        }
        if ($matchesAll) {
            return
        }
    }

    $requirements = @()
    if (@($WithParameter).Count -gt 0) {
        $requirements += 'parameters: ' + (@($WithParameter) -join ', ')
    }
    if ($WithParameterValue.Count -gt 0) {
        $pairs = @()
        foreach ($key in @($WithParameterValue.Keys | Sort-Object)) {
            $pairs += ("{0}={1}" -f $key, $WithParameterValue[$key])
        }
        $requirements += 'values: ' + ($pairs -join ', ')
    }
    $suffix = ''
    if ($requirements.Count -gt 0) {
        $suffix = ' with ' + ($requirements -join '; ')
    }
    $reason = ''
    if ($Because) {
        $reason = " ($Because)"
    }
    throw "Expected a PowerShell AST command invocation of '$CommandName'$suffix${reason}."
}

function Assert-OpenPathAstForbidsCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Language.Ast]$Ast,
        [Parameter(Mandatory = $true)][string]$CommandName,
        [string[]]$WithParameter = @(),
        [string]$Because = ''
    )

    $records = @(Get-OpenPathAstCommands -Ast $Ast -Name $CommandName)
    foreach ($record in $records) {
        $matchesAll = $true
        foreach ($parameter in @($WithParameter)) {
            if (-not (Test-OpenPathAstParameterMatch -Record $record -ParameterName $parameter)) {
                $matchesAll = $false
                break
            }
        }
        if ($matchesAll) {
            $suffix = ''
            if (@($WithParameter).Count -gt 0) {
                $suffix = ' with parameters: ' + (@($WithParameter) -join ', ')
            }
            $reason = ''
            if ($Because) {
                $reason = " ($Because)"
            }
            throw "Forbidden PowerShell AST command invocation of '$CommandName'$suffix${reason}."
        }
    }
}

function Assert-OpenPathAstCommandOrder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Management.Automation.Language.Ast]$Ast,
        [Parameter(Mandatory = $true)][string]$Before,
        [Parameter(Mandatory = $true)][string]$After,
        [string]$BeforeParameter = '',
        [string]$AfterParameter = '',
        [string]$Because = ''
    )

    $beforeCandidates = @(Get-OpenPathAstCommands -Ast $Ast -Name $Before | Where-Object {
            -not $BeforeParameter -or (Test-OpenPathAstParameterMatch -Record $_ -ParameterName $BeforeParameter)
        } | Sort-Object StartOffset)
    $afterCandidates = @(Get-OpenPathAstCommands -Ast $Ast -Name $After | Where-Object {
            -not $AfterParameter -or (Test-OpenPathAstParameterMatch -Record $_ -ParameterName $AfterParameter)
        } | Sort-Object StartOffset)

    $reason = ''
    if ($Because) {
        $reason = " ($Because)"
    }
    if ($beforeCandidates.Count -eq 0) {
        throw "Expected PowerShell AST command '$Before' was not found${reason}."
    }
    if ($afterCandidates.Count -eq 0) {
        throw "Expected PowerShell AST command '$After' was not found${reason}."
    }

    $beforeOffset = [int]$beforeCandidates[0].StartOffset
    $afterOffset = [int]$afterCandidates[0].StartOffset
    if ($beforeOffset -ge $afterOffset) {
        throw "Expected PowerShell AST command '$Before' (offset $beforeOffset) to precede '$After' (offset $afterOffset)${reason}."
    }
}

function Get-OpenPathAstExportedFunctions {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $parsed = Get-OpenPathAstParse -Path $Path
    $names = @()
    $commands = @($parsed.Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Export-ModuleMember'
            }, $true))
    foreach ($command in $commands) {
        $elements = @($command.CommandElements)
        $collect = $false
        for ($index = 1; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            $text = $element.Extent.Text
            if ($text -ieq '-Function') {
                $collect = $true
                continue
            }
            if ($collect -and $element -is [System.Management.Automation.Language.CommandParameterAst]) {
                break
            }
            if ($collect) {
                $strings = @($element.FindAll({
                            param($node)
                            $node -is [System.Management.Automation.Language.StringConstantExpressionAst]
                        }, $true))
                foreach ($stringNode in $strings) {
                    if ($stringNode.Value -and -not ([string]$stringNode.Value).StartsWith('-')) {
                        $names += [string]$stringNode.Value
                    }
                }
            }
        }
    }
    return @($names | Select-Object -Unique)
}

function Get-OpenPathAstTopLevelFunctions {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $parsed = Get-OpenPathAstParse -Path $Path
    $names = @()
    $definitions = @($parsed.Ast.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst]
            }, $true))
    foreach ($definition in $definitions) {
        $parent = $definition.Parent
        $nested = $false
        while ($null -ne $parent) {
            if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $nested = $true
                break
            }
            $parent = $parent.Parent
        }
        if (-not $nested) {
            $names += [string]$definition.Name
        }
    }
    return @($names | Select-Object -Unique)
}

Export-ModuleMember -Function @(
    'Get-OpenPathAstParse',
    'Get-OpenPathAstFunction',
    'Get-OpenPathAstCommands',
    'Assert-OpenPathAstCallsCommand',
    'Assert-OpenPathAstForbidsCommand',
    'Assert-OpenPathAstCommandOrder',
    'Get-OpenPathAstExportedFunctions',
    'Get-OpenPathAstTopLevelFunctions'
)
