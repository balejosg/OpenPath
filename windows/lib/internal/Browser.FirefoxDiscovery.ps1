# Firefox Release discovery: which firefox.exe, if any, OpenPath accepts on this computer.
# Pure, read-only functions without module state. The Firefox policy module and the
# installer share them, so both apply the same rule for "Firefox is installed".

function ConvertTo-OpenPathFirefoxReleaseExecutablePath {
    <#
    .SYNOPSIS
    Converts a Firefox registry value or install directory into a firefox.exe path.
    #>
    param(
        [AllowNull()]
        [object]$Value = $null,

        [AllowNull()]
        [string]$InstallLocation = ''
    )

    $rawValue = if ($null -ne $Value) { ([string]$Value).Trim() } else { '' }
    $path = ''

    if ($rawValue) {
        $firefoxExeIndex = $rawValue.IndexOf('firefox.exe', [System.StringComparison]::OrdinalIgnoreCase)
        if ($firefoxExeIndex -ge 0) {
            $path = $rawValue.Substring(0, $firefoxExeIndex + 'firefox.exe'.Length).Trim().Trim('"')
        }
        else {
            $path = ($rawValue -split ',', 2)[0].Trim().Trim('"')
        }
    }

    if (-not $path -and $InstallLocation) {
        $path = [string]$InstallLocation
    }

    if (-not $path) {
        return ''
    }

    if ($path -notmatch '(?i)(?:^|[\\/])firefox\.exe$') {
        return [string]($path.TrimEnd('\', '/') + '\firefox.exe')
    }

    return [string]$path
}

function Test-OpenPathFirefoxReleaseDisplayName {
    <#
    .SYNOPSIS
    Checks whether an uninstall display name identifies a Mozilla Firefox product.

    .DESCRIPTION
    Release and Beta share the normal Mozilla Firefox branding. Channel identity
    is therefore established separately from the display name.
    #>
    param(
        [AllowNull()]
        [string]$DisplayName = ''
    )

    if (-not $DisplayName -or $DisplayName -notmatch '(?i)^Mozilla Firefox(?:\s+\([^)]*\))?$') {
        return $false
    }

    return $DisplayName -notmatch '(?i)(?:^|[\s(])(?:ESR|Developer(?:\s+Edition)?|Nightly|Aurora|Portable|Tor)(?:$|[\s)])'
}

function Get-OpenPathFirefoxReleaseInstallationChannel {
    <#
    .SYNOPSIS
    Reads the channel marker shipped with a Firefox installation.

    .DESCRIPTION
    Firefox writes the active update channel to defaults/pref/channel-prefs.js.
    An empty result means that the channel could not be verified.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FirefoxPath
    )

    # Split Windows paths explicitly so discovery remains testable on the
    # non-Windows PowerShell host used by the repository's local checks.
    $installLocation = [regex]::Replace($FirefoxPath, '[\\/][^\\/]+$', '')
    $channelPrefsPath = "$installLocation\defaults\pref\channel-prefs.js"

    try {
        if (-not (Test-Path -LiteralPath $channelPrefsPath -PathType Leaf)) {
            return ''
        }

        foreach ($line in @(Get-Content -LiteralPath $channelPrefsPath -ErrorAction Stop)) {
            if ([string]$line -match '^\s*pref\(\s*"app\.update\.channel"\s*,\s*"([^"]+)"\s*\)') {
                return ([string]$Matches[1]).Trim().ToLowerInvariant()
            }
        }
    }
    catch {
        return ''
    }

    return ''
}

function Open-OpenPathFirefoxReleaseRegistryBaseKey {
    <#
    .SYNOPSIS
    Opens an HKLM registry view without inheriting the PowerShell process bitness.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryView]$RegistryView
    )

    return [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        $RegistryView
    )
}

function Get-OpenPathFirefoxReleaseRegistryCandidates {
    <#
    .SYNOPSIS
    Reads Firefox Release executable candidates from explicit 64-bit and 32-bit HKLM views.

    .DESCRIPTION
    App Paths and the normal Mozilla Firefox uninstall registration are machine-level evidence
    of a system Firefox installation. Explicit RegistryView selection keeps this discovery
    independent of the bitness of the PowerShell process.
    #>
    $registryViews = @(
        [PSCustomObject]@{
            Name = 'Registry64'
            View = [Microsoft.Win32.RegistryView]::Registry64
        },
        [PSCustomObject]@{
            Name = 'Registry32'
            View = [Microsoft.Win32.RegistryView]::Registry32
        }
    )
    $candidates = @()

    foreach ($registryView in $registryViews) {
        $baseKey = $null
        $appPathsKey = $null
        $uninstallRoot = $null

        try {
            $baseKey = Open-OpenPathFirefoxReleaseRegistryBaseKey -RegistryView $registryView.View

            try {
                $appPathsKey = $baseKey.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\firefox.exe')
                if ($appPathsKey) {
                    foreach ($valueName in @('', 'Path')) {
                        $candidatePath = ConvertTo-OpenPathFirefoxReleaseExecutablePath -Value $appPathsKey.GetValue($valueName)
                        if ($candidatePath) {
                            $candidates += [PSCustomObject]@{
                                Path = $candidatePath
                                Source = "$($registryView.Name) App Paths"
                                ReleaseIdentity = $false
                            }
                        }
                    }
                }
            }
            finally {
                if ($appPathsKey) {
                    $appPathsKey.Close()
                    $appPathsKey = $null
                }
            }

            try {
                $uninstallRoot = $baseKey.OpenSubKey('SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall')
                if ($uninstallRoot) {
                    foreach ($subKeyName in @($uninstallRoot.GetSubKeyNames())) {
                        $uninstallKey = $null
                        try {
                            $uninstallKey = $uninstallRoot.OpenSubKey($subKeyName)
                            if (-not $uninstallKey) {
                                continue
                            }

                            $displayName = [string]$uninstallKey.GetValue('DisplayName')
                            if (-not (Test-OpenPathFirefoxReleaseDisplayName -DisplayName $displayName)) {
                                continue
                            }

                            $installLocation = [string]$uninstallKey.GetValue('InstallLocation')
                            $displayIcon = $uninstallKey.GetValue('DisplayIcon')
                            $urlUpdateInfo = [string]$uninstallKey.GetValue('URLUpdateInfo')
                            $registeredValues = @(
                                [PSCustomObject]@{
                                    Value = $displayIcon
                                    Source = 'DisplayIcon'
                                },
                                [PSCustomObject]@{
                                    Value = $installLocation
                                    Source = 'InstallLocation'
                                }
                            )

                            foreach ($registeredValue in $registeredValues) {
                                $candidatePath = ConvertTo-OpenPathFirefoxReleaseExecutablePath `
                                    -Value $registeredValue.Value `
                                    -InstallLocation $installLocation
                                if ($candidatePath) {
                                    $candidates += [PSCustomObject]@{
                                        Path = $candidatePath
                                        Source = "$($registryView.Name) Uninstall/$($registeredValue.Source)"
                                        # Official Release and ESR installers publish URLUpdateInfo;
                                        # ESR is already excluded by its explicit display-name suffix.
                                        ReleaseIdentity = [bool]$urlUpdateInfo
                                    }
                                }
                            }
                        }
                        catch {
                            continue
                        }
                        finally {
                            if ($uninstallKey) {
                                $uninstallKey.Close()
                            }
                        }
                    }
                }
            }
            finally {
                if ($uninstallRoot) {
                    $uninstallRoot.Close()
                    $uninstallRoot = $null
                }
            }
        }
        catch {
            # Registry access is best effort. Filesystem candidates still provide the
            # architecture-aware fallback when a view is unavailable or inaccessible.
        }
        finally {
            if ($baseKey) {
                $baseKey.Close()
            }
        }
    }

    return @($candidates)
}

function Test-OpenPathFirefoxReleaseCandidate {
    <#
    .SYNOPSIS
    Validates that a candidate is a system Firefox Release executable.
    #>
    param(
        [AllowNull()]
        [string]$Path = '',

        [switch]$RegisteredReleaseIdentity
    )

    if (-not $Path -or $Path -notmatch '(?i)(?:^|[\\/])firefox\.exe$') {
        return [PSCustomObject]@{
            Valid = $false
            Reason = 'candidate is not a firefox.exe executable path'
        }
    }

    $pathComponents = @($Path -split '[\\/]' | Where-Object { $_ })

    if (@($pathComponents | Where-Object { $_ -match '(?i)^Tor[\s._-]*Browser(?:[\s._-].*)?$' }).Count -gt 0) {
        return [PSCustomObject]@{
            Valid = $false
            Reason = 'Tor Browser is not Firefox Release'
        }
    }

    if (@($pathComponents | Where-Object { $_ -match '(?i)^(?:Firefox[\s._-]*Portable|PortableApps?|Portable)$' }).Count -gt 0) {
        return [PSCustomObject]@{
            Valid = $false
            Reason = 'portable Firefox is not Firefox Release'
        }
    }

    if (-not $RegisteredReleaseIdentity) {
        $firefoxProductComponents = @($pathComponents | Where-Object { $_ -match '(?i)firefox' })
        if (@($firefoxProductComponents | Where-Object {
                    $_ -match '(?i)(?:^|[\s._()\-])(?:ESR|Developer(?:[\s._-]*Edition)?|Nightly|Beta|Aurora)(?:$|[\s._()\-])'
                }).Count -gt 0) {
            return [PSCustomObject]@{
                Valid = $false
                Reason = 'non-Release Firefox channel is not Firefox Release'
            }
        }
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return [PSCustomObject]@{
            Valid = $false
            Reason = 'executable path is missing or not a file'
        }
    }

    if (-not $RegisteredReleaseIdentity) {
        $channel = Get-OpenPathFirefoxReleaseInstallationChannel -FirefoxPath $Path
        if (-not $channel) {
            return [PSCustomObject]@{
                Valid = $false
                Reason = 'Firefox installation channel could not be verified as Release'
            }
        }

        if ($channel -ne 'release') {
            return [PSCustomObject]@{
                Valid = $false
                Reason = "Firefox installation channel $channel is not Firefox Release"
            }
        }
    }

    return [PSCustomObject]@{
        Valid = $true
        Reason = ''
    }
}

function Get-OpenPathFirefoxReleaseDiscovery {
    <#
    .SYNOPSIS
    Discovers Firefox Release with registered system evidence before filesystem fallbacks.
    #>
    $candidateRecords = @(
        Get-OpenPathFirefoxReleaseRegistryCandidates
    )
    $releaseRegistryPathKeys = @{}

    foreach ($candidate in $candidateRecords) {
        if (-not $candidate -or -not $candidate.PSObject.Properties['Path']) {
            continue
        }

        $candidatePath = [string]$candidate.Path
        if (-not $candidatePath) {
            continue
        }

        $hasReleaseIdentity = (
            $candidate.PSObject.Properties['ReleaseIdentity'] -and
            [bool]$candidate.ReleaseIdentity
        )
        if ($hasReleaseIdentity) {
            $releaseRegistryPathKeys[$candidatePath.Trim().ToLowerInvariant()] = $true
        }
    }

    $filesystemRoots = @(
        [PSCustomObject]@{
            Root = $env:ProgramW6432
            Source = 'ProgramW6432'
        },
        [PSCustomObject]@{
            Root = $env:ProgramFiles
            Source = 'ProgramFiles'
        },
        [PSCustomObject]@{
            Root = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
            Source = 'ProgramFiles(x86)'
        }
    )

    foreach ($filesystemRoot in $filesystemRoots) {
        if (-not $filesystemRoot.Root) {
            continue
        }

        $candidateRecords += [PSCustomObject]@{
            Path = ([string]$filesystemRoot.Root).TrimEnd('\', '/') + '\Mozilla Firefox\firefox.exe'
            Source = $filesystemRoot.Source
        }
    }

    $seen = @{}
    $checkedCandidates = @()
    $rejectedCandidates = @()

    foreach ($candidate in $candidateRecords) {
        if (-not $candidate) {
            continue
        }

        $candidatePath = if ($candidate.PSObject.Properties['Path']) { [string]$candidate.Path } else { [string]$candidate }
        if (-not $candidatePath) {
            continue
        }

        $candidateKey = $candidatePath.Trim().ToLowerInvariant()
        if ($seen.ContainsKey($candidateKey)) {
            continue
        }
        $seen[$candidateKey] = $true

        $candidateSource = if ($candidate.PSObject.Properties['Source'] -and $candidate.Source) {
            [string]$candidate.Source
        }
        else {
            'Unknown'
        }
        if ($releaseRegistryPathKeys.ContainsKey($candidateKey)) {
            $hasReleaseIdentity = $true
        }

        $validationParameters = @{ Path = $candidatePath }
        if ($hasReleaseIdentity) {
            $validationParameters.RegisteredReleaseIdentity = $true
        }
        $validation = Test-OpenPathFirefoxReleaseCandidate @validationParameters

        $checked = [PSCustomObject]@{
            Path = $candidatePath
            Source = $candidateSource
            Valid = [bool]$validation.Valid
            Reason = [string]$validation.Reason
        }
        $checkedCandidates += $checked

        if (-not $validation.Valid) {
            $rejectedCandidates += $checked
            continue
        }

        return [PSCustomObject]@{
            Path = $candidatePath
            Source = $candidateSource
            CheckedCandidates = @($checkedCandidates)
            RejectedCandidates = @($rejectedCandidates)
        }
    }

    return [PSCustomObject]@{
        Path = ''
        Source = ''
        CheckedCandidates = @($checkedCandidates)
        RejectedCandidates = @($rejectedCandidates)
    }
}

function Resolve-OpenPathFirefoxReleaseExecutable {
    <#
    .SYNOPSIS
    Returns the path to the installed Firefox Release executable, or an empty string when not found.
    #>
    param(
        [ref]$Diagnostics
    )

    $discovery = Get-OpenPathFirefoxReleaseDiscovery
    if ($PSBoundParameters.ContainsKey('Diagnostics')) {
        $Diagnostics.Value = $discovery
    }

    return [string]$discovery.Path
}
