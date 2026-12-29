# OpenPath tray executable build and lifecycle helpers.
# The tray is compiled on the target machine with the in-box .NET Framework
# compiler, after the Firefox native host, and is optional for enforcement:
# grace and forced close work without it (Smart App Control may block it).

if (-not (Get-Command -Name 'Invoke-OpenPathNativeHostCompilation' -ErrorAction SilentlyContinue)) {
    $nativeHostBuildPath = Join-Path $PSScriptRoot 'NativeHost.Build.ps1'
    if (Test-Path -LiteralPath $nativeHostBuildPath -PathType Leaf) {
        . $nativeHostBuildPath
    }
}
if (-not (Get-Command -Name 'ConvertTo-OpenPathBrandName' -ErrorAction SilentlyContinue)) {
    $configModelPath = Join-Path $PSScriptRoot 'OpenPathConfig.Model.ps1'
    if (Test-Path -LiteralPath $configModelPath -PathType Leaf) {
        . $configModelPath
    }
}

function Get-OpenPathTrayTextSha256 {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)

    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
        $digest = $algorithm.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($digest).Replace('-', '')).ToLowerInvariant()
    }
    finally {
        $algorithm.Dispose()
    }
}

function ConvertTo-OpenPathTrayBrandLiteral {
    <#
    .SYNOPSIS
    Escapes every UTF-16 code unit of the brand as a C# \uXXXX sequence.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$BrandName)

    $builder = [System.Text.StringBuilder]::new()
    for ($index = 0; $index -lt $BrandName.Length; $index++) {
        $code = [int][char]$BrandName[$index]
        [void]$builder.Append('\u')
        [void]$builder.Append($code.ToString('X4', [System.Globalization.CultureInfo]::InvariantCulture))
    }
    return $builder.ToString()
}

function ConvertTo-OpenPathTrayBrandSource {
    <#
    .SYNOPSIS
    Replaces the single AssemblyTitle("OpenPath") line with an escaped branded title.
    .OUTPUTS
    The branded source text, or $null when the title line is missing or repeated.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Source,
        [AllowNull()][object]$BrandName = ''
    )

    $literal = ConvertTo-OpenPathTrayBrandLiteral -BrandName ([string]$BrandName)
    $pattern = '(?m)^\[assembly: AssemblyTitle\("OpenPath"\)\]\r?$'
    $lineMatches = [regex]::Matches($Source, $pattern)
    if ($lineMatches.Count -ne 1) {
        return $null
    }
    $replacement = '[assembly: AssemblyTitle("' + $literal + '")]'
    if ($lineMatches[0].Value.EndsWith("`r")) {
        $replacement += "`r"
    }
    return $Source.Substring(0, $lineMatches[0].Index) + $replacement + $Source.Substring($lineMatches[0].Index + $lineMatches[0].Length)
}

function Get-OpenPathTraySourcePath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    foreach ($candidate in @(
            (Join-Path (Join-Path $OpenPathRoot 'tray') 'OpenPathTray.cs'),
            (Join-Path (Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'tray') 'OpenPathTray.cs')
        )) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    }
    return ''
}

function Get-OpenPathTrayFileSha256 {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    if (Get-Command -Name 'Get-OpenPathNativeHostFileSha256' -ErrorAction SilentlyContinue) {
        return (Get-OpenPathNativeHostFileSha256 -Path $Path)
    }
    $stream = [System.IO.File]::OpenRead($Path)
    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = $algorithm.ComputeHash($stream)
        return ([System.BitConverter]::ToString($digest).Replace('-', '')).ToLowerInvariant()
    }
    finally {
        $algorithm.Dispose()
        $stream.Dispose()
    }
}

function Get-OpenPathTrayDirectorySddl {
    # The tray runs as the student from the HKLM Run value, so Users need read and
    # execute on its directory (0x1200a9 = FILE_GENERIC_READ | FILE_GENERIC_EXECUTE).
    # The OpenPath root only grants SYSTEM and Administrators; students never write here.
    return 'O:SYG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;OICI;0x1200a9;;;BU)'
}

function Set-OpenPathTrayDirectoryAcl {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $runningOnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $runningOnWindows) { return }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm((Get-OpenPathTrayDirectorySddl))
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Failed to set the tray directory ACL: $_" -Level WARN
        }
    }
}

function Build-OpenPathTrayExecutable {
    <#
    .SYNOPSIS
    Compiles the tray source into OpenPath-Tray-<sha8>.exe and writes current.json.
    .OUTPUTS
    PSCustomObject with Success, ExecutablePath and SourceSha256.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string]$SourcePath = '',
        [string]$CompilerPath = '',
        [string]$BrandName = 'OpenPath',
        [scriptblock]$CompilerInvoker = $null
    )

    $result = [ordered]@{
        Success        = $false
        ExecutablePath = ''
        SourceSha256   = ''
        Error          = ''
        BuiltNow       = $false
        Skipped        = $false
    }
    $temporarySourcePath = ''
    try {
        if ([string]::IsNullOrWhiteSpace($SourcePath)) {
            $SourcePath = Get-OpenPathTraySourcePath -OpenPathRoot $OpenPathRoot
        }
        if ([string]::IsNullOrWhiteSpace($SourcePath) -or -not (Test-Path -LiteralPath $SourcePath -PathType Leaf)) {
            $result.Error = 'tray-source-missing'
            return [pscustomobject]$result
        }
        $normalizedBrandName = ConvertTo-OpenPathBrandName -Name $BrandName
        $brandedSource = $null
        if (-not [string]::IsNullOrEmpty($normalizedBrandName) -and $normalizedBrandName -cne 'OpenPath') {
            try {
                $sourceText = [System.IO.File]::ReadAllText($SourcePath, [System.Text.UTF8Encoding]::new($false))
                $brandedSource = ConvertTo-OpenPathTrayBrandSource -Source $sourceText -BrandName $normalizedBrandName
            }
            catch {
                $brandedSource = $null
            }
            if ($null -eq $brandedSource -and (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue)) {
                Write-OpenPathLog "OpenPath tray source does not contain exactly one AssemblyTitle line; compiling the original source" -Level WARN
            }
        }
        if ($null -ne $brandedSource) {
            $sourceHash = Get-OpenPathTrayTextSha256 -Text $brandedSource
        }
        else {
            $sourceHash = [string](Get-OpenPathTrayFileSha256 -Path $SourcePath)
        }
        $result.SourceSha256 = $sourceHash
        $sha8 = if ($sourceHash.Length -ge 8) { $sourceHash.Substring(0, 8) } else { $sourceHash.PadRight(8, '0') }
        $trayRoot = Join-Path $OpenPathRoot 'tray'
        if (-not (Test-Path -LiteralPath $trayRoot)) {
            New-Item -ItemType Directory -Path $trayRoot -Force | Out-Null
        }
        # Every ensure reapplies it, so a tray built before the ACL existed is fixed too.
        Set-OpenPathTrayDirectoryAcl -Path $trayRoot
        $executableName = 'OpenPath-Tray-' + $sha8 + '.exe'
        $executablePath = Join-Path $trayRoot $executableName
        $currentPath = Join-Path $trayRoot 'current.json'

        if ((Test-Path -LiteralPath $executablePath -PathType Leaf) -and (Test-Path -LiteralPath $currentPath -PathType Leaf)) {
            try {
                $current = [System.IO.File]::ReadAllText($currentPath, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json -ErrorAction Stop
                if ($current -and $current.PSObject.Properties['sourceSha256'] -and
                    ([string]$current.sourceSha256 -eq $sourceHash) -and
                    ($current.PSObject.Properties['exe']) -and
                    ([System.IO.Path]::GetFileName([string]$current.exe) -eq $executableName)) {
                    $result.Success = $true
                    $result.ExecutablePath = $executablePath
                    $result.Skipped = $true
                    return [pscustomobject]$result
                }
            }
            catch { }
        }

        if ([string]::IsNullOrWhiteSpace($CompilerPath) -and -not $CompilerInvoker -and
            (Get-Command -Name 'Get-OpenPathNativeHostCompilerPath' -ErrorAction SilentlyContinue)) {
            $CompilerPath = Get-OpenPathNativeHostCompilerPath
        }
        $temporaryPath = $executablePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        $compileSourcePath = $SourcePath
        if ($null -ne $brandedSource) {
            $temporarySourcePath = Join-Path $trayRoot ('OpenPathTray.' + [guid]::NewGuid().ToString('N') + '.cs')
            [System.IO.File]::WriteAllText($temporarySourcePath, $brandedSource, [System.Text.UTF8Encoding]::new($false))
            $compileSourcePath = $temporarySourcePath
        }
        $references = @(
            '/codepage:65001',
            'System.dll',
            'System.Core.dll',
            'System.Windows.Forms.dll',
            'System.Drawing.dll',
            'System.Runtime.Serialization.dll'
        )
        $compilation = Invoke-OpenPathNativeHostCompilation `
            -SourcePath $compileSourcePath `
            -OutputPath $temporaryPath `
            -CompilerPath $CompilerPath `
            -CompilerInvoker $CompilerInvoker `
            -Target 'winexe' `
            -References $references
        if (-not $compilation.Success) {
            $result.Error = if ($compilation.Output) { ([string]$compilation.Output).Trim() } else { 'tray-compilation-failed' }
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
            return [pscustomobject]$result
        }
        try {
            Move-Item -LiteralPath $temporaryPath -Destination $executablePath -Force -ErrorAction Stop
        }
        catch {
            $result.Error = 'tray-executable-swap-failed: ' + [string]$_
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
            return [pscustomobject]$result
        }

        $current = [pscustomobject][ordered]@{
            exe          = $executableName
            sourceSha256 = $sourceHash
        }
        $json = $current | ConvertTo-Json -Depth 4
        $temporaryCurrent = $currentPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [System.IO.File]::WriteAllText($temporaryCurrent, $json, [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $temporaryCurrent -Destination $currentPath -Force -ErrorAction Stop
        }
        finally {
            Remove-Item -LiteralPath $temporaryCurrent -Force -ErrorAction SilentlyContinue
        }

        # Remove old versioned executables that are not the current one. A
        # running old tray keeps its image locked on Windows; ignore that and
        # the next update retires it after the self-restart.
        foreach ($old in @(Get-ChildItem -LiteralPath $trayRoot -Filter 'OpenPath-Tray-*.exe' -File -ErrorAction SilentlyContinue)) {
            if ($old.Name -ne $executableName) {
                Remove-Item -LiteralPath $old.FullName -Force -ErrorAction SilentlyContinue
            }
        }
        $result.Success = $true
        $result.ExecutablePath = $executablePath
        $result.BuiltNow = $true
        return [pscustomobject]$result
    }
    catch {
        $result.Error = [string]$_
        return [pscustomobject]$result
    }
    finally {
        if ($temporarySourcePath -and [System.IO.File]::Exists($temporarySourcePath)) {
            try { [System.IO.File]::Delete($temporarySourcePath) } catch { }
        }
    }
}

function Register-OpenPathTrayAutostart {
    <#
    .SYNOPSIS
    Registers the tray executable under the machine Run key with a quoted path.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$ExecutablePath)

    $runKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
    $value = '"' + [string]$ExecutablePath + '"'
    if (Get-Command -Name 'New-ItemProperty' -ErrorAction SilentlyContinue) {
        if (-not (Test-Path -LiteralPath $runKey)) {
            New-Item -Path $runKey -Force -ErrorAction SilentlyContinue | Out-Null
        }
        New-ItemProperty -Path $runKey -Name 'OpenPathTray' -Value $value -PropertyType String -Force -ErrorAction Stop | Out-Null
        return $true
    }
    Set-ItemProperty -Path $runKey -Name 'OpenPathTray' -Value $value -ErrorAction Stop
    return $true
}

function Remove-OpenPathTrayArtifacts {
    <#
    .SYNOPSIS
    Removes the OpenPathTray Run value and the tray directory.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $removed = [System.Collections.Generic.List[string]]::new()
    $runKey = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
    try {
        if (Get-Command -Name 'Remove-ItemProperty' -ErrorAction SilentlyContinue) {
            Remove-ItemProperty -Path $runKey -Name 'OpenPathTray' -Force -ErrorAction SilentlyContinue
            $removed.Add('OpenPathTray')
        }
    }
    catch { }
    $trayRoot = Join-Path $OpenPathRoot 'tray'
    if (Test-Path -LiteralPath $trayRoot) {
        Remove-Item -LiteralPath $trayRoot -Recurse -Force -ErrorAction SilentlyContinue
        $removed.Add($trayRoot)
    }
    return [string[]]@($removed.ToArray())
}

function Invoke-OpenPathTrayEnsure {
    <#
    .SYNOPSIS
    Builds the tray and registers its autostart; a failure only logs a warning.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string]$SourcePath = '',
        [string]$CompilerPath = '',
        [string]$BrandName = 'OpenPath',
        [scriptblock]$CompilerInvoker = $null
    )

    try {
        $build = Build-OpenPathTrayExecutable -OpenPathRoot $OpenPathRoot -SourcePath $SourcePath -CompilerPath $CompilerPath -BrandName $BrandName -CompilerInvoker $CompilerInvoker
        if ($build.Success -and $build.ExecutablePath) {
            try { Register-OpenPathTrayAutostart -ExecutablePath ([string]$build.ExecutablePath) | Out-Null } catch {
                if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "OpenPath tray autostart registration failed: $_" -Level WARN
                }
            }
            if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "OpenPath tray ensured (built=$($build.BuiltNow), sha256=$($build.SourceSha256))."
            }
            return $build
        }
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "OpenPath tray build failed (non-blocking): $($build.Error)" -Level WARN
        }
        return $build
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "OpenPath tray ensure failed (non-blocking): $_" -Level WARN
        }
        return [pscustomobject]@{ Success = $false; ExecutablePath = ''; SourceSha256 = ''; Error = [string]$_ }
    }
}
