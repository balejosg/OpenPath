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
if (-not (Get-Command -Name 'ConvertTo-OpenPathBrandIconPath' -ErrorAction SilentlyContinue)) {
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

function Test-OpenPathTrayIconFile {
    <#
    .SYNOPSIS
    Returns $true only for a plausible Windows .ico between 22 bytes and 512 KB with 1 to 32 images.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Path = $null)

    try {
        if ($null -eq $Path) { return $false }
        $filePath = [string]$Path
        if ([string]::IsNullOrWhiteSpace($filePath)) { return $false }
        if (-not [System.IO.File]::Exists($filePath)) { return $false }
        $info = [System.IO.FileInfo]::new($filePath)
        $length = [long]$info.Length
        if ($length -lt 22 -or $length -gt 524288) { return $false }
        $bytes = [System.IO.File]::ReadAllBytes($filePath)
        if ($bytes.Length -lt 22 -or $bytes.Length -gt 524288) { return $false }
        $length = [long]$bytes.Length
        $reserved = [int]$bytes[0] + ([int]$bytes[1] * 256)
        $type = [int]$bytes[2] + ([int]$bytes[3] * 256)
        if ($reserved -ne 0 -or $type -ne 1) { return $false }
        $count = [int]$bytes[4] + ([int]$bytes[5] * 256)
        if ($count -lt 1 -or $count -gt 32) { return $false }
        $directorySize = [long]6 + ([long]$count * 16)
        if ($directorySize -gt $length) { return $false }
        $pngSignature = [byte[]]@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
        for ($index = 0; $index -lt $count; $index++) {
            $entry = 6 + ($index * 16)
            $size = [long]$bytes[$entry + 8] +
                ([long]$bytes[$entry + 9] * 256) +
                ([long]$bytes[$entry + 10] * 65536) +
                ([long]$bytes[$entry + 11] * 16777216)
            $offset = [long]$bytes[$entry + 12] +
                ([long]$bytes[$entry + 13] * 256) +
                ([long]$bytes[$entry + 14] * 65536) +
                ([long]$bytes[$entry + 15] * 16777216)
            if ($size -le 0) { return $false }
            if ($offset -lt $directorySize) { return $false }
            if ($offset -gt $length) { return $false }
            if ($size -gt ($length - $offset)) { return $false }
            $start = [int]$offset
            $isPng = $false
            if ($size -ge 8) {
                $isPng = $true
                for ($sigIndex = 0; $sigIndex -lt 8; $sigIndex++) {
                    if ($bytes[$start + $sigIndex] -ne $pngSignature[$sigIndex]) {
                        $isPng = $false
                        break
                    }
                }
            }
            $isBitmap = $false
            if (-not $isPng -and $size -ge 4) {
                $headerSize = [int]$bytes[$start] +
                    ([int]$bytes[$start + 1] * 256) +
                    ([int]$bytes[$start + 2] * 65536) +
                    ([int]$bytes[$start + 3] * 16777216)
                $isBitmap = ($headerSize -eq 40)
            }
            if (-not $isPng -and -not $isBitmap) { return $false }
        }
        return $true
    }
    catch {
        return $false
    }
}

function ConvertTo-OpenPathTrayUtcDateTime {
    [CmdletBinding()]
    param([AllowNull()][object]$Value = $null)

    try {
        if ($null -eq $Value) { return $null }
        if ($Value -is [DateTimeOffset]) {
            return $Value.UtcDateTime
        }
        if ($Value -is [DateTime]) {
            $date = [DateTime]$Value
            if ($date.Kind -eq [DateTimeKind]::Local) { return $date.ToUniversalTime() }
            if ($date.Kind -eq [DateTimeKind]::Unspecified) { return [DateTime]::SpecifyKind($date, [DateTimeKind]::Utc) }
            return $date
        }
        if ($Value -isnot [string]) { return $null }
        $text = ([string]$Value).Trim()
        if ([string]::IsNullOrEmpty($text)) { return $null }
        $formats = [string[]]@(
            'o',
            "yyyy-MM-dd'T'HH:mm:ss.fff'Z'",
            "yyyy-MM-dd'T'HH:mm:ss'Z'",
            "yyyy-MM-dd'T'HH:mm:ss.fffK",
            "yyyy-MM-dd'T'HH:mm:ssK"
        )
        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        $parsed = [DateTime]::MinValue
        if ([DateTime]::TryParseExact($text, $formats, [System.Globalization.CultureInfo]::InvariantCulture, $styles, [ref]$parsed)) {
            return [DateTime]::SpecifyKind($parsed, [DateTimeKind]::Utc)
        }
        return $null
    }
    catch {
        return $null
    }
}

function Format-OpenPathTrayUtcDateTime {
    param([DateTime]$Value)
    return $Value.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

function Read-OpenPathTrayBrandIconState {
    param([Parameter(Mandatory = $true)][string]$StatePath)

    $state = [pscustomobject][ordered]@{
        path           = ''
        sha256         = ''
        checkedAtUtc   = ''
        attemptedAtUtc = ''
        rejectedSha256 = ''
    }
    try {
        if (-not [System.IO.File]::Exists($StatePath)) { return $state }
        $text = [System.IO.File]::ReadAllText($StatePath, [System.Text.UTF8Encoding]::new($false))
        if ([string]::IsNullOrWhiteSpace($text)) { return $state }
        $data = $text | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $data -or $data -is [string] -or $data -is [System.ValueType] -or $data -is [System.Array]) {
            return $state
        }
        foreach ($name in @('path', 'sha256', 'checkedAtUtc', 'attemptedAtUtc', 'rejectedSha256')) {
            $property = $data.PSObject.Properties[$name]
            if ($null -ne $property -and $null -ne $property.Value) {
                if (($name -eq 'checkedAtUtc' -or $name -eq 'attemptedAtUtc') -and
                    ($property.Value -is [DateTime] -or $property.Value -is [DateTimeOffset])) {
                    $dateValue = ConvertTo-OpenPathTrayUtcDateTime -Value $property.Value
                    if ($null -ne $dateValue) {
                        $state.$name = Format-OpenPathTrayUtcDateTime -Value $dateValue
                    }
                }
                else {
                    $state.$name = [string]$property.Value
                }
            }
        }
    }
    catch { }
    return $state
}

function Write-OpenPathTrayBrandIconState {
    param(
        [Parameter(Mandatory = $true)][string]$StatePath,
        [Parameter(Mandatory = $true)][object]$State
    )

    $temporaryPath = ''
    try {
        $parent = Split-Path -Path $StatePath -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        $payload = [pscustomobject][ordered]@{
            path           = [string]$State.path
            sha256         = [string]$State.sha256
            checkedAtUtc   = [string]$State.checkedAtUtc
            attemptedAtUtc = [string]$State.attemptedAtUtc
            rejectedSha256 = [string]$State.rejectedSha256
        }
        $json = $payload | ConvertTo-Json -Depth 4
        $temporaryPath = $StatePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        [System.IO.File]::WriteAllText($temporaryPath, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporaryPath -Destination $StatePath -Force -ErrorAction Stop
        $temporaryPath = ''
    }
    catch { }
    finally {
        if ($temporaryPath -and [System.IO.File]::Exists($temporaryPath)) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Sync-OpenPathTrayBrandIcon {
    <#
    .SYNOPSIS
    Downloads and caches the configured brand .ico for the tray, returning its local path or ''.
    .DESCRIPTION
    Never throws. A valid cached icon is reused for 24 hours; a failed attempt is not retried for
    one hour. The icon is fetched from the origin of ApiUrl without credentials or tokens.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][AllowEmptyString()][string]$ApiUrl = '',
        [AllowNull()][AllowEmptyString()][string]$BrandIconPath = '',
        [scriptblock]$Downloader = $null,
        [AllowNull()][object]$NowUtc = $null
    )

    try {
        $trayRoot = Join-Path $OpenPathRoot 'tray'
        $iconFile = Join-Path $trayRoot 'brand-icon.ico'
        $stateFile = Join-Path $trayRoot 'brand-icon.json'
        $now = ConvertTo-OpenPathTrayUtcDateTime -Value $NowUtc
        if ($null -eq $now) { $now = [DateTime]::UtcNow }

        $requestedPath = ConvertTo-OpenPathBrandIconPath -Path $BrandIconPath
        if (-not $requestedPath) {
            try {
                if ([System.IO.File]::Exists($iconFile)) { Remove-Item -LiteralPath $iconFile -Force -ErrorAction SilentlyContinue }
            }
            catch { }
            try {
                if ([System.IO.File]::Exists($stateFile)) { Remove-Item -LiteralPath $stateFile -Force -ErrorAction SilentlyContinue }
            }
            catch { }
            return ''
        }

        $state = Read-OpenPathTrayBrandIconState -StatePath $stateFile
        $checked = ConvertTo-OpenPathTrayUtcDateTime -Value $state.checkedAtUtc
        $attempted = ConvertTo-OpenPathTrayUtcDateTime -Value $state.attemptedAtUtc
        $checkedValid = ($null -ne $checked)
        $attemptedValid = ($null -ne $attempted)
        $hasCheckedText = -not [string]::IsNullOrWhiteSpace([string]$state.checkedAtUtc)
        $failedLast = $attemptedValid -and ((-not $hasCheckedText) -or ($checkedValid -and ($attempted -gt $checked)))
        $samePath = [string]::Equals([string]$state.path, $requestedPath, [StringComparison]::Ordinal)
        $hasGoodIcon = Test-OpenPathTrayIconFile -Path $iconFile
        $goodIconHash = ''
        if ($hasGoodIcon) {
            try { $goodIconHash = [string](Get-OpenPathTrayFileSha256 -Path $iconFile) } catch { $hasGoodIcon = $false }
        }

        $inBackoff = $false
        if ($samePath -and $failedLast -and $attemptedValid) {
            if ($attempted -le $now -and ($now - $attempted).TotalHours -lt 1) {
                $inBackoff = $true
            }
        }
        if ($inBackoff) {
            if (-not $hasGoodIcon) { return '' }
            if ([string]$state.rejectedSha256 -and ($goodIconHash -ceq [string]$state.rejectedSha256)) { return '' }
            return $iconFile
        }

        $needsDownload = $false
        if (-not $samePath) { $needsDownload = $true }
        elseif ($failedLast) { $needsDownload = $true }
        elseif (-not $hasGoodIcon) { $needsDownload = $true }
        elseif (([string]$state.sha256) -cne $goodIconHash) { $needsDownload = $true }
        elseif (-not $checkedValid) { $needsDownload = $true }
        elseif ($checked -gt $now) { $needsDownload = $true }
        elseif (($now - $checked).TotalHours -gt 24) { $needsDownload = $true }

        if ($needsDownload) {
            $downloadFailed = $false
            $temporaryFile = ''
            try {
                $baseUri = $null
                if ([string]::IsNullOrWhiteSpace($ApiUrl) -or
                    -not [Uri]::TryCreate($ApiUrl, [UriKind]::Absolute, [ref]$baseUri) -or
                    $null -eq $baseUri) {
                    $downloadFailed = $true
                }
                elseif ($baseUri.Scheme -notin @('http', 'https')) {
                    $downloadFailed = $true
                }
                else {
                    $resolvedUri = $null
                    try {
                        $resolvedUri = [Uri]::new([Uri]$ApiUrl, $requestedPath)
                    }
                    catch {
                        $resolvedUri = $null
                    }
                    if ($null -eq $resolvedUri -or
                        $resolvedUri.Scheme -notin @('http', 'https') -or
                        -not [string]::Equals($resolvedUri.Scheme, $baseUri.Scheme, [StringComparison]::OrdinalIgnoreCase) -or
                        -not [string]::Equals($resolvedUri.Host, $baseUri.Host, [StringComparison]::OrdinalIgnoreCase) -or
                        ($resolvedUri.Port -ne $baseUri.Port)) {
                        $downloadFailed = $true
                    }
                    else {
                        if (-not (Test-Path -LiteralPath $trayRoot)) {
                            New-Item -ItemType Directory -Path $trayRoot -Force | Out-Null
                        }
                        $temporaryFile = Join-Path $trayRoot ('brand-icon.' + [guid]::NewGuid().ToString('N') + '.tmp')
                        try {
                            if ($Downloader) {
                                & $Downloader ([string]$resolvedUri) $temporaryFile | Out-Null
                            }
                            else {
                                Invoke-WebRequest -Uri ([string]$resolvedUri) -UseBasicParsing -TimeoutSec 15 -MaximumRedirection 0 -OutFile $temporaryFile -ErrorAction Stop
                            }
                        }
                        catch {
                            $downloadFailed = $true
                        }
                        if (-not $downloadFailed -and -not (Test-OpenPathTrayIconFile -Path $temporaryFile)) {
                            $downloadFailed = $true
                        }
                        if (-not $downloadFailed) {
                            $newHash = ''
                            try {
                                $newHash = [string](Get-OpenPathTrayFileSha256 -Path $temporaryFile)
                                Move-Item -LiteralPath $temporaryFile -Destination $iconFile -Force -ErrorAction Stop
                                $temporaryFile = ''
                                $nowText = Format-OpenPathTrayUtcDateTime -Value $now
                                $state.path = $requestedPath
                                $state.sha256 = $newHash
                                $state.checkedAtUtc = $nowText
                                $state.attemptedAtUtc = $nowText
                                Write-OpenPathTrayBrandIconState -StatePath $stateFile -State $state
                            }
                            catch {
                                $downloadFailed = $true
                            }
                        }
                    }
                }
            }
            catch {
                $downloadFailed = $true
            }
            finally {
                if ($temporaryFile -and [System.IO.File]::Exists($temporaryFile)) {
                    Remove-Item -LiteralPath $temporaryFile -Force -ErrorAction SilentlyContinue
                }
            }
            if ($downloadFailed) {
                $state.path = $requestedPath
                $state.checkedAtUtc = ''
                $state.attemptedAtUtc = Format-OpenPathTrayUtcDateTime -Value $now
                Write-OpenPathTrayBrandIconState -StatePath $stateFile -State $state
                if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "OpenPath tray brand icon could not be downloaded or validated; keeping the previous icon" -Level WARN
                }
            }
        }

        if (-not (Test-OpenPathTrayIconFile -Path $iconFile)) { return '' }
        $currentHash = ''
        try { $currentHash = [string](Get-OpenPathTrayFileSha256 -Path $iconFile) } catch { return '' }
        if ([string]$state.rejectedSha256 -and ($currentHash -ceq [string]$state.rejectedSha256)) { return '' }
        return $iconFile
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "OpenPath tray brand icon synchronization failed; keeping the previous icon" -Level WARN
        }
        try {
            $iconFile = Join-Path (Join-Path $OpenPathRoot 'tray') 'brand-icon.ico'
            if (Test-OpenPathTrayIconFile -Path $iconFile) { return $iconFile }
        }
        catch { }
        return ''
    }
}

function Build-OpenPathTrayExecutable {
    <#
    .SYNOPSIS
    Compiles the tray source into OpenPath-Tray-<sha8>.exe and writes current.json.
    .OUTPUTS
    PSCustomObject with Success, ExecutablePath, SourceSha256, IconRejected and build flags.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string]$SourcePath = '',
        [string]$CompilerPath = '',
        [string]$BrandName = 'OpenPath',
        [AllowNull()][AllowEmptyString()][string]$IconPath = '',
        [scriptblock]$CompilerInvoker = $null
    )

    $result = [ordered]@{
        Success        = $false
        ExecutablePath = ''
        SourceSha256   = ''
        Error          = ''
        BuiltNow       = $false
        Skipped        = $false
        IconRejected   = $false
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
        $plainSourceHash = ''
        if ($null -ne $brandedSource) {
            $plainSourceHash = Get-OpenPathTrayTextSha256 -Text $brandedSource
        }
        else {
            $plainSourceHash = [string](Get-OpenPathTrayFileSha256 -Path $SourcePath)
        }

        $effectiveIconPath = ''
        if (-not [string]::IsNullOrWhiteSpace($IconPath) -and (Test-Path -LiteralPath $IconPath -PathType Leaf)) {
            $effectiveIconPath = $IconPath
        }
        $iconHash = ''
        if ($effectiveIconPath) {
            try { $iconHash = [string](Get-OpenPathTrayFileSha256 -Path $effectiveIconPath) } catch { $effectiveIconPath = ''; $iconHash = '' }
        }
        $useIcon = [bool]$iconHash
        $sourceHash = $plainSourceHash
        if ($useIcon) {
            $sourceHash = Get-OpenPathTrayTextSha256 -Text ($plainSourceHash + "`n" + $iconHash)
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
        $compileSourcePath = $SourcePath
        if ($null -ne $brandedSource) {
            $temporarySourcePath = Join-Path $trayRoot ('OpenPathTray.' + [guid]::NewGuid().ToString('N') + '.cs')
            [System.IO.File]::WriteAllText($temporarySourcePath, $brandedSource, [System.Text.UTF8Encoding]::new($false))
            $compileSourcePath = $temporarySourcePath
        }
        $baseReferences = @(
            '/codepage:65001',
            'System.dll',
            'System.Core.dll',
            'System.Windows.Forms.dll',
            'System.Drawing.dll',
            'System.Runtime.Serialization.dll'
        )
        $references = @($baseReferences)
        if ($useIcon) {
            $references += @('/win32icon:' + $effectiveIconPath)
            $references += @('/resource:' + $effectiveIconPath + ',brand.ico')
        }
        $temporaryPath = $executablePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        $compilation = Invoke-OpenPathNativeHostCompilation `
            -SourcePath $compileSourcePath `
            -OutputPath $temporaryPath `
            -CompilerPath $CompilerPath `
            -CompilerInvoker $CompilerInvoker `
            -Target 'winexe' `
            -References $references

        $iconRejected = $false
        if (-not $compilation.Success -and $useIcon) {
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
            $iconRejected = $true
            $sourceHash = $plainSourceHash
            $result.SourceSha256 = $sourceHash
            $sha8 = if ($sourceHash.Length -ge 8) { $sourceHash.Substring(0, 8) } else { $sourceHash.PadRight(8, '0') }
            $executableName = 'OpenPath-Tray-' + $sha8 + '.exe'
            $executablePath = Join-Path $trayRoot $executableName
            $alreadyBuiltWithoutIcon = $false
            if ((Test-Path -LiteralPath $executablePath -PathType Leaf) -and (Test-Path -LiteralPath $currentPath -PathType Leaf)) {
                try {
                    $current = [System.IO.File]::ReadAllText($currentPath, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json -ErrorAction Stop
                    if ($current -and $current.PSObject.Properties['sourceSha256'] -and
                        ([string]$current.sourceSha256 -eq $sourceHash) -and
                        ($current.PSObject.Properties['exe']) -and
                        ([System.IO.Path]::GetFileName([string]$current.exe) -eq $executableName)) {
                        $alreadyBuiltWithoutIcon = $true
                    }
                }
                catch { }
            }
            if ($alreadyBuiltWithoutIcon) {
                $result.Success = $true
                $result.ExecutablePath = $executablePath
                $result.Skipped = $true
                $result.IconRejected = $true
                if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "OpenPath tray icon rejected; using the existing build without icon" -Level WARN
                }
                return [pscustomobject]$result
            }
            $references = @($baseReferences)
            $temporaryPath = $executablePath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
            $compilation = Invoke-OpenPathNativeHostCompilation `
                -SourcePath $compileSourcePath `
                -OutputPath $temporaryPath `
                -CompilerPath $CompilerPath `
                -CompilerInvoker $CompilerInvoker `
                -Target 'winexe' `
                -References $references
            if ($compilation.Success) {
                if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "OpenPath tray icon rejected; compiled without icon" -Level WARN
                }
            }
            else {
                $iconRejected = $false
            }
        }

        if (-not $compilation.Success) {
            $result.Error = if ($compilation.Output) { ([string]$compilation.Output).Trim() } else { 'tray-compilation-failed' }
            $result.IconRejected = $false
            Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction SilentlyContinue
            return [pscustomobject]$result
        }
        $result.IconRejected = $iconRejected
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
        [AllowNull()][AllowEmptyString()][string]$BrandIconPath = '',
        [AllowNull()][AllowEmptyString()][string]$ApiUrl = '',
        [scriptblock]$CompilerInvoker = $null
    )

    try {
        $iconPath = ''
        try {
            $iconPath = Sync-OpenPathTrayBrandIcon -OpenPathRoot $OpenPathRoot -ApiUrl $ApiUrl -BrandIconPath $BrandIconPath
        }
        catch {
            $iconPath = ''
        }
        $build = Build-OpenPathTrayExecutable -OpenPathRoot $OpenPathRoot -SourcePath $SourcePath -CompilerPath $CompilerPath -BrandName $BrandName -IconPath $iconPath -CompilerInvoker $CompilerInvoker
        if ($build.IconRejected -and $iconPath -and (Test-Path -LiteralPath $iconPath -PathType Leaf)) {
            try {
                $rejectedHash = [string](Get-OpenPathTrayFileSha256 -Path $iconPath)
                $statePath = Join-Path (Join-Path $OpenPathRoot 'tray') 'brand-icon.json'
                $state = Read-OpenPathTrayBrandIconState -StatePath $statePath
                $state.rejectedSha256 = $rejectedHash
                Write-OpenPathTrayBrandIconState -StatePath $statePath -State $state
            }
            catch { }
        }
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
        return [pscustomobject]@{ Success = $false; ExecutablePath = ''; SourceSha256 = ''; Error = [string]$_; BuiltNow = $false; Skipped = $false; IconRejected = $false }
    }
}
