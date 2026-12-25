# OpenPath Firefox managed extension policy helpers for Windows

. (Join-Path $PSScriptRoot 'internal\WindowsRoot.ps1')
$script:OpenPathRoot = Resolve-OpenPathWindowsRoot
Import-Module "$PSScriptRoot\Common.psm1" -ErrorAction Stop
Import-Module "$PSScriptRoot\Browser.Common.psm1" -ErrorAction Stop
Import-Module "$PSScriptRoot\PolicyStore.psm1" -ErrorAction Stop
$policySigningHelperPath = Join-Path $PSScriptRoot 'internal\PolicySigning.ps1'
if (Test-Path -LiteralPath $policySigningHelperPath -PathType Leaf) {
    . $policySigningHelperPath
}

$script:OpenPathFirefoxStagedXpiLastFailureReason = ''
$script:OpenPathFirefoxStagedXpiWarnedReasons = @{}

function Get-OpenPathFirefoxReleaseMetadataPath {
    <#
    .SYNOPSIS
    Returns the local path to the staged Firefox release extension metadata file.
    #>
    return "$script:OpenPathRoot\browser-extension\firefox-release\metadata.json"
}

function Get-OpenPathFirefoxReleaseXpiPath {
    <#
    .SYNOPSIS
    Returns the local path to the staged signed Firefox extension XPI file.
    #>
    return "$script:OpenPathRoot\browser-extension\firefox-release\openpath-firefox-extension.xpi"
}

function Get-OpenPathDefaultFirefoxExtensionId {
    <#
    .SYNOPSIS
    Returns the well-known fallback extension ID used when no metadata is available.
    #>
    return 'openpath-block-monitor@openpath'
}

# Firefox ExtensionSettings catch-all key. A specific extension id entry overrides it, so blocking
# "*" keeps the managed extension force-installed while users cannot install (and Firefox removes)
# any other add-on, e.g. offline game extensions from addons.mozilla.org. Mirrors the Linux agent.
$script:OpenPathFirefoxWildcardKey = '*'

function New-OpenPathFirefoxBlockOtherAddonsEntry {
    return [ordered]@{ installation_mode = 'blocked' }
}

function Test-OpenPathFirefoxBlockOtherAddonsEntry {
    <#
    .SYNOPSIS
    Returns true when an ExtensionSettings "*" entry is exactly the catch-all block OpenPath writes.
    #>
    param(
        [AllowNull()]
        [object]$Entry
    )

    if ($null -eq $Entry) {
        return $false
    }

    $names = @(if ($Entry -is [System.Collections.IDictionary]) { $Entry.Keys } else { $Entry.PSObject.Properties.Name })
    $mode = if ($Entry -is [System.Collections.IDictionary]) { $Entry['installation_mode'] } else { $Entry.installation_mode }
    return ($names.Count -eq 1 -and [string]$names[0] -eq 'installation_mode' -and [string]$mode -eq 'blocked')
}

function Get-OpenPathFirefoxMachinePolicyRegistryPath {
    <#
    .SYNOPSIS
    Returns the registry path where Firefox machine-level managed policies are stored.
    #>
    return 'HKLM:\SOFTWARE\Policies\Mozilla\Firefox'
}

function Resolve-OpenPathFirefoxMachineExtensionSettings {
    <#
    .SYNOPSIS
    Parses a Firefox ExtensionSettings policy value and reports whether every line of it was understood.
    .DESCRIPTION
    A REG_SZ value is a single JSON document. A MULTI_SZ value written by an ADMX multiText policy can
    split one JSON document across several lines, so all lines are first joined and parsed as one object.
    Only when that fails does it fall back to parsing every line as its own JSON object. Complete is false
    when any non-empty content could not be turned into entries, so callers can refuse to rewrite the value.
    #>
    param(
        [AllowNull()]
        [object]$Value
    )

    $settings = [ordered]@{}
    $complete = $true
    $lines = @(@($Value) | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() })
    if ($lines.Count -eq 0) {
        return [PSCustomObject]@{ Settings = $settings; Complete = $true }
    }

    if ($lines.Count -gt 1) {
        foreach ($separator in @("`n", '')) {
            try {
                $parsed = ($lines -join $separator) | ConvertFrom-Json -ErrorAction Stop
                if ($parsed -is [PSCustomObject]) {
                    foreach ($property in @($parsed.PSObject.Properties)) {
                        $settings[$property.Name] = $property.Value
                    }
                    return [PSCustomObject]@{ Settings = $settings; Complete = $true }
                }
            }
            catch {
                # Try the next join, then the per-line fallback.
            }
        }
    }

    foreach ($entry in $lines) {
        try {
            $parsed = $entry | ConvertFrom-Json -ErrorAction Stop
            if ($parsed -isnot [PSCustomObject]) {
                throw 'ExtensionSettings line is not a JSON object'
            }

            foreach ($property in @($parsed.PSObject.Properties)) {
                $settings[$property.Name] = $property.Value
            }
        }
        catch {
            $complete = $false
            Write-OpenPathLog "Failed to parse Firefox machine ExtensionSettings registry value: $_" -Level WARN
        }
    }

    return [PSCustomObject]@{ Settings = $settings; Complete = $complete }
}

function ConvertFrom-OpenPathFirefoxMachineExtensionSettings {
    <#
    .SYNOPSIS
    Parses the Firefox machine ExtensionSettings policy value (REG_SZ or MULTI_SZ) into an ordered dictionary.
    #>
    param(
        [AllowNull()]
        [object]$Value
    )

    return (Resolve-OpenPathFirefoxMachineExtensionSettings -Value $Value).Settings
}

function Get-OpenPathFirefoxMachinePolicyStoreKey {
    <#
    .SYNOPSIS
    Returns the policy-store key (without the HKLM:\ prefix) holding the Firefox machine policies.
    #>
    return 'Software\Policies\Mozilla\Firefox'
}

function Get-OpenPathFirefoxMachineExtensionSettingsState {
    <#
    .SYNOPSIS
    Reads the ExtensionSettings policy through the policy store as the merge base for a write.
    .DESCRIPTION
    Writable is false when the stored value could not be read or contains content that cannot be parsed;
    callers must then leave the value untouched instead of overwriting it with a partial rebuild.
    #>
    $type = $null
    $source = 'None'
    $value = $null
    try {
        $stored = Get-OpenPathManagedPolicyValue -Key (Get-OpenPathFirefoxMachinePolicyStoreKey) -ValueName 'ExtensionSettings'
        if ($stored) {
            $type = $stored.Type
            $value = $stored.Value
            if ($stored.Source) { $source = [string]$stored.Source }
        }
    }
    catch {
        return [PSCustomObject]@{
            Type = $null
            Source = $source
            Settings = [ordered]@{}
            Writable = $false
            Reason = "the existing value could not be read: $_"
        }
    }

    $parsed = Resolve-OpenPathFirefoxMachineExtensionSettings -Value $value
    return [PSCustomObject]@{
        Type = $type
        Source = $source
        Settings = $parsed.Settings
        Writable = [bool]$parsed.Complete
        Reason = if ($parsed.Complete) { '' } else { 'the existing value contains content that is not valid ExtensionSettings JSON' }
    }
}

function ConvertTo-OpenPathFirefoxMachineExtensionSettingsPolicyValue {
    <#
    .SYNOPSIS
    Serializes extension settings for the policy store, keeping a REG_SZ value as a string and defaulting to MULTI_SZ.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Settings,

        [AllowNull()]
        [string]$ExistingType = $null
    )

    $json = [string](@(ConvertTo-OpenPathFirefoxMachineExtensionSettingsValue -Settings $Settings)[0])
    if ($ExistingType -eq 'String') {
        return [PSCustomObject]@{ Type = 'String'; Value = $json }
    }

    return [PSCustomObject]@{ Type = 'MultiString'; Value = [string[]]@($json) }
}

function Get-OpenPathFirefoxMachineExtensionSettings {
    <#
    .SYNOPSIS
    Reads and parses the effective HKLM Firefox ExtensionSettings value (what Firefox uses), returning an empty dictionary when absent.
    #>
    $registryPath = Get-OpenPathFirefoxMachinePolicyRegistryPath
    try {
        $registryValue = Get-ItemProperty -Path $registryPath -Name 'ExtensionSettings' -ErrorAction Stop
        return ConvertFrom-OpenPathFirefoxMachineExtensionSettings -Value $registryValue.ExtensionSettings
    }
    catch {
        return [ordered]@{}
    }
}

function ConvertTo-OpenPathFirefoxMachineExtensionSettingsValue {
    <#
    .SYNOPSIS
    Serializes an extension settings dictionary to the multi-string format expected by the registry.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Settings
    )

    $root = [ordered]@{}
    foreach ($key in $Settings.Keys) {
        $root[[string]$key] = $Settings[$key]
    }

    return @($root | ConvertTo-Json -Depth 10 -Compress)
}

function Get-OpenPathConfiguredFirefoxManagedExtensionPolicy {
    <#
    .SYNOPSIS
    Returns a managed extension policy from explicit config properties, or null when config is incomplete.
    #>
    param(
        [AllowNull()]
        [object]$Config,

        [AllowNull()]
        [object]$Metadata = $null
    )

    $configuredExtensionId = Get-OpenPathConfigTrimmedValue -Config $Config -PropertyName 'firefoxExtensionId'
    $configuredInstallUrl = Get-OpenPathConfigTrimmedValue -Config $Config -PropertyName 'firefoxExtensionInstallUrl'

    if ($configuredExtensionId -and $configuredInstallUrl) {
        return [PSCustomObject]@{
            ExtensionId = $configuredExtensionId
            InstallUrl = Add-OpenPathFirefoxManagedApiInstallUrlVersion `
                -InstallUrl $configuredInstallUrl `
                -Metadata $Metadata
            Source = 'configured-install-url'
        }
    }

    if ($configuredExtensionId -or $configuredInstallUrl) {
        Write-OpenPathLog 'Firefox signed extension config is incomplete; both firefoxExtensionId and firefoxExtensionInstallUrl are required' -Level WARN
    }

    return $null
}

function Get-OpenPathFirefoxReleaseMetadata {
    <#
    .SYNOPSIS
    Reads and parses the staged Firefox release extension metadata JSON file, returning null when absent or invalid.
    #>
    $metadataPath = Get-OpenPathFirefoxReleaseMetadataPath
    if (-not (Test-Path $metadataPath)) {
        return $null
    }

    try {
        return Get-Content $metadataPath -Raw | ConvertFrom-Json
    }
    catch {
        Write-OpenPathLog "Failed to parse Firefox release extension metadata: $_" -Level WARN
        return $null
    }
}

function Get-OpenPathFirefoxReleaseExtensionId {
    <#
    .SYNOPSIS
    Extracts the extension ID string from a release metadata object, returning an empty string when absent.
    #>
    param(
        [AllowNull()]
        [object]$Metadata
    )

    if ($Metadata -and $Metadata.PSObject.Properties['extensionId'] -and $Metadata.extensionId) {
        return ([string]$Metadata.extensionId).Trim()
    }

    return ''
}

function Get-OpenPathFirefoxReleaseMetadataVersion {
    <#
    .SYNOPSIS
    Extracts the version string from a release metadata object, returning an empty string when absent.
    #>
    param(
        [AllowNull()]
        [object]$Metadata
    )

    if ($Metadata -and $Metadata.PSObject.Properties['version'] -and $Metadata.version) {
        return ([string]$Metadata.version).Trim()
    }

    return ''
}

function Add-OpenPathFirefoxManagedApiInstallUrlVersion {
    <#
    .SYNOPSIS
    Appends or replaces the openpath_version query parameter on a managed API install URL using the metadata version.
    .DESCRIPTION
    Only modifies URLs that match the managed API path pattern. Non-matching URLs are returned unchanged.
    If either the URL or version is empty the original URL is returned unchanged.
    #>
    param(
        [AllowNull()]
        [string]$InstallUrl,

        [AllowNull()]
        [object]$Metadata
    )

    $url = ([string]$InstallUrl).Trim()
    $version = Get-OpenPathFirefoxReleaseMetadataVersion -Metadata $Metadata
    if (-not $url -or -not $version) {
        return $url
    }

    if ($url -notmatch '^https?://' -or $url -notmatch '/api/extensions/firefox/openpath\.xpi(?:[?#]|$)') {
        return $url
    }

    $encodedVersion = [uri]::EscapeDataString($version)
    $fragment = ''
    $urlWithoutFragment = $url
    $fragmentIndex = $url.IndexOf('#')
    if ($fragmentIndex -ge 0) {
        $fragment = $url.Substring($fragmentIndex)
        $urlWithoutFragment = $url.Substring(0, $fragmentIndex)
    }

    if ($urlWithoutFragment -match '([?&])openpath_version=') {
        return (($urlWithoutFragment -replace '([?&])openpath_version=[^&]*', "`${1}openpath_version=$encodedVersion") + $fragment)
    }

    $separator = if ($urlWithoutFragment.Contains('?')) { '&' } else { '?' }
    return "$urlWithoutFragment${separator}openpath_version=$encodedVersion$fragment"
}

function Get-OpenPathFirefoxStagedXpiDetails {
    <#
    .SYNOPSIS
    Reads the manifest inside a staged Firefox XPI and reports its version, id, and failure reason.
    #>
    param(
        [AllowNull()]
        [string]$XpiPath = '',

        [AllowNull()]
        [string]$ExpectedExtensionId = ''
    )

    $path = ([string]$XpiPath).Trim()
    if (-not $path) {
        $path = Get-OpenPathFirefoxReleaseXpiPath
    }

    $expectedId = ([string]$ExpectedExtensionId).Trim()
    if (-not $expectedId) {
        $expectedId = Get-OpenPathDefaultFirefoxExtensionId
    }

    $result = [PSCustomObject]@{
        Version = ''
        ExtensionId = ''
        FailureReason = ''
    }

    if (-not (Test-Path $path)) {
        $result.FailureReason = 'missing-file'
        return $result
    }

    $archive = $null
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $archive = [System.IO.Compression.ZipFile]::OpenRead($path)
        $manifestEntry = $null
        foreach ($entry in $archive.Entries) {
            if ($entry.FullName -eq 'manifest.json') {
                $manifestEntry = $entry
                break
            }
        }

        if (-not $manifestEntry) {
            $result.FailureReason = 'missing-manifest'
            return $result
        }

        $entryStream = $manifestEntry.Open()
        try {
            $reader = New-Object System.IO.StreamReader($entryStream)
            try {
                $manifestText = $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
            }
        }
        finally {
            $entryStream.Dispose()
        }
    }
    catch {
        $result.FailureReason = 'unreadable-archive'
        return $result
    }
    finally {
        if ($archive) {
            $archive.Dispose()
        }
    }

    try {
        $manifest = $manifestText | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $result.FailureReason = 'invalid-manifest'
        return $result
    }

    if ($null -eq $manifest -or $manifest -isnot [PSCustomObject]) {
        $result.FailureReason = 'invalid-manifest'
        return $result
    }

    $version = ''
    if ($manifest.PSObject.Properties['version'] -and $null -ne $manifest.version) {
        $version = ([string]$manifest.version).Trim()
    }
    if (-not $version) {
        $result.FailureReason = 'empty-version'
        return $result
    }

    $extensionId = ''
    foreach ($rootName in @('browser_specific_settings', 'applications')) {
        if ($extensionId) { break }
        if (-not $manifest.PSObject.Properties[$rootName]) { continue }
        $root = $manifest.$rootName
        if ($null -eq $root -or -not $root.PSObject.Properties['gecko']) { continue }
        $gecko = $root.gecko
        if ($null -eq $gecko -or -not $gecko.PSObject.Properties['id'] -or $null -eq $gecko.id) { continue }
        $extensionId = ([string]$gecko.id).Trim()
    }

    if (-not $extensionId) {
        $result.FailureReason = 'missing-id'
        return $result
    }
    if ($extensionId -ne $expectedId) {
        $result.FailureReason = 'id-mismatch'
        return $result
    }

    $result.Version = $version
    $result.ExtensionId = $extensionId
    return $result
}

function Get-OpenPathFirefoxStagedXpiVersion {
    <#
    .SYNOPSIS
    Returns the manifest version and extension id of a staged signed Firefox XPI, or null when unusable.
    .DESCRIPTION
    Opens the XPI read-only and reads manifest.json so the version corresponds to the file on disk.
    Returns null when the file is missing or unreadable, manifest.json is absent or invalid, the version
    is empty, or the extension id does not match the expected id (defaulting to the well-known id).
    #>
    param(
        [AllowNull()]
        [string]$XpiPath = '',

        [AllowNull()]
        [string]$ExpectedExtensionId = ''
    )

    $details = Get-OpenPathFirefoxStagedXpiDetails -XpiPath $XpiPath -ExpectedExtensionId $ExpectedExtensionId
    $script:OpenPathFirefoxStagedXpiLastFailureReason = [string]$details.FailureReason
    if (-not $details.Version -or -not $details.ExtensionId) {
        return $null
    }

    return [PSCustomObject]@{
        Version = $details.Version
        ExtensionId = $details.ExtensionId
    }
}

function Resolve-OpenPathFirefoxReleaseInstallSpec {
    <#
    .SYNOPSIS
    Resolves the best available Firefox extension install source from config and local staged artifacts.
    .DESCRIPTION
    Prefers a readable staged signed XPI with the expected extension id as a versioned local file URL.
    Falls back to the managed API URL when an API base URL and local signed XPI are present, then to the
    metadata install URL. Returns null when no valid source can be resolved.
    #>
    param(
        [AllowNull()]
        [object]$Config,

        [AllowNull()]
        [object]$Metadata
    )

    $apiBaseUrl = Get-OpenPathConfigTrimmedValue -Config $Config -PropertyName 'apiUrl'
    if ($apiBaseUrl) {
        $apiBaseUrl = $apiBaseUrl.TrimEnd('/')
    }

    $signedXpiPath = Get-OpenPathFirefoxReleaseXpiPath
    $xpiExists = Test-Path $signedXpiPath
    if ($xpiExists) {
        $expectedExtensionId = Get-OpenPathFirefoxReleaseExtensionId -Metadata $Metadata
        if (-not $expectedExtensionId) {
            $expectedExtensionId = Get-OpenPathDefaultFirefoxExtensionId
        }

        $stagedRelease = Get-OpenPathFirefoxStagedXpiVersion `
            -XpiPath $signedXpiPath `
            -ExpectedExtensionId $expectedExtensionId
        if ($stagedRelease) {
            $fileUrl = ConvertTo-OpenPathFileUrl -Path $signedXpiPath
            $encodedVersion = [uri]::EscapeDataString([string]$stagedRelease.Version)
            $separator = if ($fileUrl.Contains('?')) { '&' } else { '?' }
            return [PSCustomObject]@{
                InstallUrl = "$fileUrl${separator}openpath_version=$encodedVersion"
                Source = 'staged-release'
            }
        }

        $failureReason = [string]$script:OpenPathFirefoxStagedXpiLastFailureReason
        if (-not $failureReason) {
            $failureReason = 'invalid-staged-xpi'
        }
        $warningKey = "$signedXpiPath|$failureReason"
        if (-not $script:OpenPathFirefoxStagedXpiWarnedReasons.ContainsKey($warningKey)) {
            $script:OpenPathFirefoxStagedXpiWarnedReasons[$warningKey] = $true
            Write-OpenPathLog "Staged Firefox release XPI at $signedXpiPath is unusable ($failureReason); falling back to the managed API install URL" -Level WARN
        }
    }

    if ($apiBaseUrl -and $xpiExists) {
        return [PSCustomObject]@{
            InstallUrl = Add-OpenPathFirefoxManagedApiInstallUrlVersion `
                -InstallUrl "$apiBaseUrl/api/extensions/firefox/openpath.xpi" `
                -Metadata $Metadata
            Source = 'managed-api'
        }
    }

    if ($Metadata -and $Metadata.PSObject.Properties['installUrl'] -and $Metadata.installUrl) {
        return [PSCustomObject]@{
            InstallUrl = ([string]$Metadata.installUrl).Trim()
            Source = 'metadata-install-url'
        }
    }

    return $null
}

function Get-OpenPathFirefoxManagedExtensionPolicy {
    <#
    .SYNOPSIS
    Resolves the effective Firefox managed extension policy from config and staged release artifacts.
    #>
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    $config = $Config
    if (-not $PSBoundParameters.ContainsKey('Config')) {
        try {
            $config = Get-OpenPathConfig
        }
        catch {
            # Allow policy generation to proceed without a persisted config.
        }
    }

    $metadata = Get-OpenPathFirefoxReleaseMetadata

    $configuredPolicy = Get-OpenPathConfiguredFirefoxManagedExtensionPolicy -Config $config -Metadata $metadata
    if ($configuredPolicy) {
        return $configuredPolicy
    }

    if (-not $metadata) {
        return $null
    }

    $extensionId = Get-OpenPathFirefoxReleaseExtensionId -Metadata $metadata
    if (-not $extensionId) {
        Write-OpenPathLog 'Firefox release extension metadata is incomplete' -Level WARN
        return $null
    }

    $installSpec = Resolve-OpenPathFirefoxReleaseInstallSpec -Config $config -Metadata $metadata
    if (-not $installSpec) {
        Write-OpenPathLog 'Firefox release extension metadata did not resolve to a signed XPI source' -Level WARN
        return $null
    }

    return [PSCustomObject]@{
        ExtensionId = $extensionId
        InstallUrl = $installSpec.InstallUrl
        Source = $installSpec.Source
    }
}

function Set-OpenPathFirefoxMachineExtensionPolicy {
    <#
    .SYNOPSIS
    Writes or updates the Firefox machine ExtensionSettings registry entry for the managed extension.
    .DESCRIPTION
    Returns $true when the entry is in place. With -PassThru returns an object with Applied and
    Changed, where Changed is true only when Registry.pol or the registry value was actually written.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$ManagedExtensionPolicy,

        [switch]$PassThru
    )

    $outcome = [PSCustomObject]@{ Applied = $false; Changed = $false }
    $complete = {
        param([bool]$Applied)
        $outcome.Applied = $Applied
        if ($PassThru) { return $outcome }
        return $Applied
    }

    if (-not $ManagedExtensionPolicy.ExtensionId -or -not $ManagedExtensionPolicy.InstallUrl) {
        return (& $complete $false)
    }

    try {
        $registryPath = Get-OpenPathFirefoxMachinePolicyRegistryPath
        $state = Get-OpenPathFirefoxMachineExtensionSettingsState
        if (-not $state.Writable) {
            Write-OpenPathLog "Firefox machine ExtensionSettings policy left untouched (source: $($state.Source)): $($state.Reason)" -Level WARN
            return (& $complete $false)
        }

        $settings = $state.Settings
        $settings[[string]$ManagedExtensionPolicy.ExtensionId] = [ordered]@{
            installation_mode = 'force_installed'
            install_url = [string]$ManagedExtensionPolicy.InstallUrl
            private_browsing = $true
        }
        $settings[$script:OpenPathFirefoxWildcardKey] = New-OpenPathFirefoxBlockOtherAddonsEntry

        $policyValue = ConvertTo-OpenPathFirefoxMachineExtensionSettingsPolicyValue -Settings $settings -ExistingType $state.Type
        $result = Set-OpenPathManagedPolicyValue `
            -Key (Get-OpenPathFirefoxMachinePolicyStoreKey) `
            -ValueName 'ExtensionSettings' `
            -Type $policyValue.Type `
            -Value $policyValue.Value

        if ($result.FailureCode -eq 'policy-externally-managed') {
            Write-OpenPathLog "Firefox machine ExtensionSettings policy is managed by $($result.Owner) ($($result.GpoName)); OpenPath cannot write it" -Level WARN
            return (& $complete $false)
        }

        if ($result.FailureCode -eq 'gpt-ini-bump-failed') {
            Write-OpenPathLog 'Firefox machine ExtensionSettings policy was written but the local GPO version bump failed; Group Policy may not re-apply it' -Level WARN
            return (& $complete $false)
        }

        if (-not $result.Applied) {
            Write-OpenPathLog "Failed to set Firefox machine ExtensionSettings policy: $($result.FailureCode)" -Level WARN
            return (& $complete $false)
        }

        $outcome.Changed = [bool]$result.Changed -or [bool]$result.RegistryChanged
        if ($outcome.Changed) {
            Write-OpenPathLog "Firefox machine ExtensionSettings policy written to: $registryPath"
        }
        return (& $complete $true)
    }
    catch {
        Write-OpenPathLog "Failed to set Firefox machine ExtensionSettings policy: $_" -Level WARN
        return (& $complete $false)
    }
}

function Test-OpenPathFirefoxMachineExtensionPolicy {
    <#
    .SYNOPSIS
    Returns true when the live registry entry matches the expected extension ID, mode, install URL, and private browsing access.
    #>
    param(
        [AllowNull()]
        [object]$ManagedExtensionPolicy = $null
    )

    if (-not $ManagedExtensionPolicy) {
        $ManagedExtensionPolicy = Get-OpenPathFirefoxManagedExtensionPolicy
    }

    if (-not $ManagedExtensionPolicy -or -not $ManagedExtensionPolicy.ExtensionId -or -not $ManagedExtensionPolicy.InstallUrl) {
        return $false
    }

    $settings = Get-OpenPathFirefoxMachineExtensionSettings
    if (-not $settings.Contains([string]$ManagedExtensionPolicy.ExtensionId)) {
        return $false
    }

    $entry = $settings[[string]$ManagedExtensionPolicy.ExtensionId]
    if (-not $entry) {
        return $false
    }

    $installMode = if ($entry.PSObject.Properties['installation_mode']) { [string]$entry.installation_mode } else { '' }
    $installUrl = if ($entry.PSObject.Properties['install_url']) { [string]$entry.install_url } else { '' }
    $privateBrowsing = $entry.PSObject.Properties['private_browsing'] -and $entry.private_browsing -eq $true

    return ($installMode -eq 'force_installed' -and $installUrl -eq [string]$ManagedExtensionPolicy.InstallUrl -and $privateBrowsing)
}

function New-OpenPathFirefoxManagedExtensionReadyResult {
    <#
    .SYNOPSIS
    Constructs a standardized readiness result object for Firefox managed extension checks.
    #>
    param(
        [bool]$Ready,

        [string]$FailureCode = '',

        [string]$Message = '',

        [string]$PolicyPath = '',

        [bool]$ExtensionInstalled = $false,

        [bool]$ExtensionActive = $false,

        [string]$InstallUrl = '',

        [string]$ExtensionId = '',

        [string]$FirefoxPath = '',

        [string]$ProfilePath = '',

        [AllowNull()]
        [object]$FirefoxDiscovery = $null
    )

    return [PSCustomObject]@{
        Ready = $Ready
        FailureCode = $FailureCode
        Message = $Message
        PolicyPath = $PolicyPath
        ExtensionInstalled = $ExtensionInstalled
        ExtensionActive = $ExtensionActive
        InstallUrl = $InstallUrl
        ExtensionId = $ExtensionId
        FirefoxPath = $FirefoxPath
        ProfilePath = $ProfilePath
        FirefoxDiscovery = $FirefoxDiscovery
    }
}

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

function Format-OpenPathFirefoxReleaseDiscoveryMessage {
    <#
    .SYNOPSIS
    Formats Firefox executable discovery evidence for a readiness failure message.
    #>
    param(
        [AllowNull()]
        [object]$Discovery = $null
    )

    $details = @()
    foreach ($candidate in @($Discovery.CheckedCandidates)) {
        if (-not $candidate) {
            continue
        }

        $status = if ($candidate.Valid) { 'accepted' } else { [string]$candidate.Reason }
        $details += "$($candidate.Source): $($candidate.Path) [$status]"
    }

    if ($details.Count -eq 0) {
        return 'Firefox Release executable could not be discovered; no registered or architecture-aware system candidates were available.'
    }

    return "Firefox Release executable could not be discovered. Consulted candidates: $($details -join '; ')."
}

function Get-OpenPathFirefoxLocalUserProfileRoots {
    <#
    .SYNOPSIS
    Returns each local user's Firefox profiles root directory when it exists.
    #>
    $roots = New-Object System.Collections.Generic.List[string]
    $profileListKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    try {
        $profileKeys = @(Get-ChildItem -Path $profileListKey -ErrorAction Stop)
    }
    catch {
        $profileKeys = @()
    }

    foreach ($profileKey in $profileKeys) {
        try {
            $profileImagePath = [string](Get-ItemProperty -Path $profileKey.PSPath -Name 'ProfileImagePath' -ErrorAction Stop).ProfileImagePath
        }
        catch {
            continue
        }
        if (-not $profileImagePath) {
            continue
        }
        $profilesRoot = Join-Path $profileImagePath 'AppData\Roaming\Mozilla\Firefox\Profiles'
        if (Test-Path $profilesRoot) {
            [void]$roots.Add($profilesRoot)
        }
    }

    return @($roots.ToArray())
}

function Get-OpenPathFirefoxProfileLastUsedUtc {
    <#
    .SYNOPSIS
    Returns the newest write time of a profile's usage markers, or null when neither exists.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProfilePath
    )

    $latest = $null
    foreach ($name in @('times.json', 'prefs.js')) {
        $candidate = Join-Path $ProfilePath $name
        if (-not (Test-Path $candidate)) {
            continue
        }
        try {
            $stamp = (Get-Item -LiteralPath $candidate -ErrorAction Stop).LastWriteTimeUtc
        }
        catch {
            continue
        }
        if ($null -eq $latest -or $stamp -gt $latest) {
            $latest = $stamp
        }
    }

    return $latest
}

function Get-OpenPathFirefoxProfileExtensionWarning {
    <#
    .SYNOPSIS
    Reports recently used local Firefox profiles that lack the managed extension.
    .DESCRIPTION
    Inspects each local user's Firefox profiles whose times.json or prefs.js was
    modified within RecentDays. Emits the firefox_extension_missing_in_profile
    reason code as a warning when any recently used profile lacks the extension.
    Never changes the endpoint health status.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [string]$ExtensionId = '',

        [ValidateRange(1, 3650)]
        [int]$RecentDays = 7,

        [AllowNull()]
        [object]$NowUtc = $null,

        [AllowNull()]
        [string[]]$ProfileRoots = $null
    )

    $resolvedExtensionId = ([string]$ExtensionId).Trim()
    if (-not $resolvedExtensionId) {
        try {
            $policy = Get-OpenPathFirefoxManagedExtensionPolicy
            if ($policy -and $policy.ExtensionId) {
                $resolvedExtensionId = [string]$policy.ExtensionId
            }
        }
        catch {
            $resolvedExtensionId = ''
        }
    }
    if (-not $resolvedExtensionId) {
        $resolvedExtensionId = Get-OpenPathDefaultFirefoxExtensionId
    }

    $now = [DateTime]::UtcNow
    if ($null -ne $NowUtc) {
        try {
            $now = ([datetime]$NowUtc).ToUniversalTime()
        }
        catch {
            $now = [DateTime]::UtcNow
        }
    }
    $threshold = $now.AddDays(-1 * $RecentDays)

    $roots = @()
    if ($PSBoundParameters.ContainsKey('ProfileRoots')) {
        $roots = @($ProfileRoots | Where-Object { $_ })
    }
    else {
        $roots = @(Get-OpenPathFirefoxLocalUserProfileRoots)
    }

    $recentProfiles = New-Object System.Collections.Generic.List[string]
    $missingProfiles = New-Object System.Collections.Generic.List[string]
    foreach ($root in $roots) {
        if (-not (Test-Path $root)) {
            continue
        }
        try {
            $profileDirs = @(Get-ChildItem -LiteralPath $root -Directory -ErrorAction Stop)
        }
        catch {
            continue
        }
        foreach ($profileDir in $profileDirs) {
            $lastUsed = Get-OpenPathFirefoxProfileLastUsedUtc -ProfilePath $profileDir.FullName
            if ($null -eq $lastUsed -or $lastUsed -lt $threshold) {
                continue
            }
            [void]$recentProfiles.Add($profileDir.FullName)
            $evidence = Get-OpenPathFirefoxProfileExtensionEvidence `
                -ProfilePath $profileDir.FullName `
                -ExtensionId $resolvedExtensionId
            if (-not $evidence.ExtensionInstalled) {
                [void]$missingProfiles.Add($profileDir.FullName)
            }
        }
    }

    $reasonCode = ''
    $message = ''
    if ($missingProfiles.Count -gt 0) {
        $reasonCode = 'firefox_extension_missing_in_profile'
        $missingSummary = @($missingProfiles.ToArray()) -join '; '
        $message = "Firefox extension $resolvedExtensionId is missing from recently used profile(s): $missingSummary"
    }

    return [PSCustomObject]@{
        ReasonCode = $reasonCode
        ExtensionId = $resolvedExtensionId
        RecentProfiles = @($recentProfiles.ToArray())
        MissingProfiles = @($missingProfiles.ToArray())
        Message = $message
    }
}

function Get-OpenPathFirefoxProfileExtensionEvidence {
    <#
    .SYNOPSIS
    Inspects a Firefox profile directory for evidence that the managed extension is installed and active.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProfilePath,

        [Parameter(Mandatory = $true)]
        [string]$ExtensionId
    )

    $registryPath = Join-Path $ProfilePath 'extensions.json'
    $profileExtensionPath = Join-Path (Join-Path $ProfilePath 'extensions') "$ExtensionId.xpi"
    $registryAddon = $null

    if (Test-Path $registryPath) {
        try {
            $registry = Get-Content $registryPath -Raw | ConvertFrom-Json -ErrorAction Stop
            $registryAddon = @($registry.addons | Where-Object { $_.id -eq $ExtensionId } | Select-Object -First 1)[0]
        }
        catch {
            $registryAddon = $null
        }
    }

    $registryAddonPresent = $null -ne $registryAddon
    $profileExtensionPresent = Test-Path $profileExtensionPath
    $registryAddonActive = $false
    if ($registryAddonPresent) {
        $activeValue = if ($registryAddon.PSObject.Properties['active']) { $registryAddon.active } else { $true }
        $userDisabled = if ($registryAddon.PSObject.Properties['userDisabled']) { [bool]$registryAddon.userDisabled } else { $false }
        $registryAddonActive = ([bool]$activeValue) -and (-not $userDisabled)
    }

    return [PSCustomObject]@{
        RegistryPath = $registryPath
        ProfileExtensionPath = $profileExtensionPath
        RegistryAddonPresent = $registryAddonPresent
        ProfileExtensionPresent = $profileExtensionPresent
        ExtensionInstalled = [bool]($registryAddonPresent -or $profileExtensionPresent)
        ExtensionActive = [bool]($registryAddonActive -or ($profileExtensionPresent -and -not $registryAddonPresent))
    }
}

function Invoke-OpenPathFirefoxManagedExtensionRuntimeProbe {
    <#
    .SYNOPSIS
    Launches Firefox headless with a temporary profile and waits to confirm the managed extension is registered.
    .DESCRIPTION
    Creates an isolated temporary profile, starts Firefox headless, and polls for extension evidence up to
    the specified timeout. The temporary profile and process are cleaned up in the finally block regardless
    of the outcome.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$FirefoxPath,

        [Parameter(Mandatory = $true)]
        [string]$ExtensionId,

        [int]$TimeoutSeconds = 30
    )

    $profileDir = Join-Path ([System.IO.Path]::GetTempPath()) "openpath-firefox-managed-extension-$([Guid]::NewGuid().ToString('N'))"
    $process = $null
    $evidence = $null

    try {
        New-Item -ItemType Directory -Force -Path $profileDir | Out-Null
        $process = Start-Process `
            -FilePath $FirefoxPath `
            -ArgumentList @('-headless', '-no-remote', '-profile', $profileDir, 'about:blank') `
            -PassThru

        $deadline = (Get-Date).AddSeconds([Math]::Max(1, $TimeoutSeconds))
        do {
            $evidence = Get-OpenPathFirefoxProfileExtensionEvidence -ProfilePath $profileDir -ExtensionId $ExtensionId
            if ($evidence.ExtensionInstalled) {
                break
            }

            Start-Sleep -Seconds 2
        } while ((Get-Date) -lt $deadline)

        if (-not $evidence) {
            $evidence = Get-OpenPathFirefoxProfileExtensionEvidence -ProfilePath $profileDir -ExtensionId $ExtensionId
        }

        return [PSCustomObject]@{
            ExtensionInstalled = [bool]$evidence.ExtensionInstalled
            ExtensionActive = [bool]$evidence.ExtensionActive
            Message = if ($evidence.ExtensionInstalled) {
                'Firefox registered the managed extension in the runtime profile.'
            }
            else {
                "Firefox did not register $ExtensionId in extensions.json or profile XPI path."
            }
            ProfilePath = $profileDir
            RegistryPath = $evidence.RegistryPath
            ProfileExtensionPath = $evidence.ProfileExtensionPath
        }
    }
    catch {
        return [PSCustomObject]@{
            ExtensionInstalled = $false
            ExtensionActive = $false
            Message = "Firefox runtime registration probe failed: $($_.Exception.Message)"
            ProfilePath = $profileDir
            RegistryPath = Join-Path $profileDir 'extensions.json'
            ProfileExtensionPath = Join-Path (Join-Path $profileDir 'extensions') "$ExtensionId.xpi"
        }
    }
    finally {
        if ($process -and -not $process.HasExited) {
            try {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
            catch {
            }
        }

        Remove-Item -LiteralPath $profileDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Test-OpenPathFirefoxManagedExtensionReady {
    <#
    .SYNOPSIS
    Checks whether the Firefox managed extension policy is fully configured and optionally verified at runtime.
    .DESCRIPTION
    Validates the machine registry policy and Firefox installation. When RequireRuntimeRegistration is set,
    also launches a headless Firefox probe to confirm the extension is registered in a live profile.
    #>
    param(
        [AllowNull()]
        [object]$Config = $null,

        [switch]$RequireRuntimeRegistration
    )

    $policyPath = Get-OpenPathFirefoxMachinePolicyRegistryPath
    if ($PSBoundParameters.ContainsKey('Config')) {
        $managedExtensionPolicy = Get-OpenPathFirefoxManagedExtensionPolicy -Config $Config
    }
    else {
        $managedExtensionPolicy = Get-OpenPathFirefoxManagedExtensionPolicy
    }

    if (-not $managedExtensionPolicy -or -not $managedExtensionPolicy.ExtensionId -or -not $managedExtensionPolicy.InstallUrl) {
        return New-OpenPathFirefoxManagedExtensionReadyResult `
            -Ready $false `
            -FailureCode 'firefox-managed-policy-missing' `
            -Message 'Firefox managed extension policy is missing; signed extension id and install_url are required.' `
            -PolicyPath $policyPath
    }

    $extensionId = [string]$managedExtensionPolicy.ExtensionId
    $installUrl = [string]$managedExtensionPolicy.InstallUrl
    $firefoxDiscovery = $null
    $firefoxPath = Resolve-OpenPathFirefoxReleaseExecutable -Diagnostics ([ref]$firefoxDiscovery)

    if (-not (Test-OpenPathFirefoxMachineExtensionPolicy -ManagedExtensionPolicy $managedExtensionPolicy)) {
        $ownerName = 'Unknown'
        $gpoName = ''
        try {
            $ownerInfo = Get-OpenPathPolicyValueOwner -Key (Get-OpenPathFirefoxMachinePolicyStoreKey) -ValueName 'ExtensionSettings'
            if ($ownerInfo -and $ownerInfo.Owner) {
                $ownerName = [string]$ownerInfo.Owner
                $gpoName = [string]$ownerInfo.GpoName
            }
        }
        catch {
            Write-OpenPathLog "Could not resolve the owner of the Firefox ExtensionSettings policy: $_" -Level WARN
        }

        if ($ownerName -eq 'DomainGpo' -or $ownerName -eq 'Mdm') {
            $ownerLabel = if ($gpoName) { "$ownerName ($gpoName)" } else { $ownerName }
            $entryJson = [ordered]@{
                installation_mode = 'force_installed'
                install_url = $installUrl
                private_browsing = $true
            } | ConvertTo-Json -Compress
            $requiredEntry = (ConvertTo-Json -InputObject $extensionId -Compress) + ': ' + $entryJson
            return New-OpenPathFirefoxManagedExtensionReadyResult `
                -Ready $false `
                -FailureCode 'firefox-machine-policy-externally-managed' `
                -Message "Firefox machine ExtensionSettings is managed by $ownerLabel and OpenPath cannot write it. Add this entry to the ExtensionSettings policy of that owner: $requiredEntry" `
                -PolicyPath $policyPath `
                -InstallUrl $installUrl `
                -ExtensionId $extensionId `
                -FirefoxPath $firefoxPath `
                -FirefoxDiscovery $firefoxDiscovery
        }

        return New-OpenPathFirefoxManagedExtensionReadyResult `
            -Ready $false `
            -FailureCode 'firefox-machine-policy-missing' `
            -Message "Firefox machine ExtensionSettings does not contain $extensionId with installation_mode=force_installed, install_url=$installUrl and private_browsing=true (owner=$ownerName)." `
            -PolicyPath $policyPath `
            -InstallUrl $installUrl `
            -ExtensionId $extensionId `
            -FirefoxPath $firefoxPath `
            -FirefoxDiscovery $firefoxDiscovery
    }

    if (-not $firefoxPath) {
        return New-OpenPathFirefoxManagedExtensionReadyResult `
            -Ready $false `
            -FailureCode 'firefox-release-missing' `
            -Message (Format-OpenPathFirefoxReleaseDiscoveryMessage -Discovery $firefoxDiscovery) `
            -PolicyPath $policyPath `
            -InstallUrl $installUrl `
            -ExtensionId $extensionId `
            -FirefoxDiscovery $firefoxDiscovery
    }

    if (-not $RequireRuntimeRegistration) {
        return New-OpenPathFirefoxManagedExtensionReadyResult `
            -Ready $true `
            -Message 'Firefox managed extension policy is ready.' `
            -PolicyPath $policyPath `
            -InstallUrl $installUrl `
            -ExtensionId $extensionId `
            -FirefoxPath $firefoxPath `
            -FirefoxDiscovery $firefoxDiscovery
    }

    $runtimeProbe = Invoke-OpenPathFirefoxManagedExtensionRuntimeProbe -FirefoxPath $firefoxPath -ExtensionId $extensionId
    if (-not $runtimeProbe.ExtensionInstalled) {
        return New-OpenPathFirefoxManagedExtensionReadyResult `
            -Ready $false `
            -FailureCode 'firefox-extension-runtime-missing' `
            -Message ([string]$runtimeProbe.Message) `
            -PolicyPath $policyPath `
            -ExtensionInstalled $false `
            -ExtensionActive $false `
            -InstallUrl $installUrl `
            -ExtensionId $extensionId `
            -FirefoxPath $firefoxPath `
            -ProfilePath ([string]$runtimeProbe.ProfilePath) `
            -FirefoxDiscovery $firefoxDiscovery
    }

    if (-not $runtimeProbe.ExtensionActive) {
        return New-OpenPathFirefoxManagedExtensionReadyResult `
            -Ready $false `
            -FailureCode 'firefox-extension-runtime-inactive' `
            -Message "Firefox registered $extensionId but did not activate it." `
            -PolicyPath $policyPath `
            -ExtensionInstalled $true `
            -ExtensionActive $false `
            -InstallUrl $installUrl `
            -ExtensionId $extensionId `
            -FirefoxPath $firefoxPath `
            -ProfilePath ([string]$runtimeProbe.ProfilePath) `
            -FirefoxDiscovery $firefoxDiscovery
    }

    return New-OpenPathFirefoxManagedExtensionReadyResult `
        -Ready $true `
        -Message ([string]$runtimeProbe.Message) `
        -PolicyPath $policyPath `
        -ExtensionInstalled $true `
        -ExtensionActive $true `
        -InstallUrl $installUrl `
        -ExtensionId $extensionId `
        -FirefoxPath $firefoxPath `
        -ProfilePath ([string]$runtimeProbe.ProfilePath) `
        -FirefoxDiscovery $firefoxDiscovery
}

function Remove-OpenPathFirefoxMachineExtensionPolicy {
    <#
    .SYNOPSIS
    Removes the OpenPath extension entry from the Firefox machine ExtensionSettings registry value.
    .DESCRIPTION
    When the entry being removed was the last one, the entire ExtensionSettings registry value is deleted.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$ManagedExtensionPolicy = $null
    )

    if (-not $ManagedExtensionPolicy) {
        $ManagedExtensionPolicy = Get-OpenPathFirefoxManagedExtensionPolicy
    }

    try {
        $registryPath = Get-OpenPathFirefoxMachinePolicyRegistryPath
        $state = Get-OpenPathFirefoxMachineExtensionSettingsState
        if (-not $state.Writable) {
            Write-OpenPathLog "Firefox machine ExtensionSettings policy left untouched (source: $($state.Source)): $($state.Reason)" -Level WARN
            return $false
        }

        $settings = $state.Settings
        $extensionId = if ($ManagedExtensionPolicy -and $ManagedExtensionPolicy.ExtensionId) {
            [string]$ManagedExtensionPolicy.ExtensionId
        }
        else {
            Get-OpenPathDefaultFirefoxExtensionId
        }

        if (-not $settings.Contains($extensionId)) {
            return $false
        }

        $settings.Remove($extensionId)
        if ($settings.Contains($script:OpenPathFirefoxWildcardKey) -and (Test-OpenPathFirefoxBlockOtherAddonsEntry -Entry $settings[$script:OpenPathFirefoxWildcardKey])) {
            # Drop the catch-all OpenPath added, so uninstalling does not leave every add-on blocked.
            $settings.Remove($script:OpenPathFirefoxWildcardKey)
        }
        $storeKey = Get-OpenPathFirefoxMachinePolicyStoreKey
        # The store recorded whether the local GPO held ExtensionSettings before OpenPath's first write.
        $original = $null
        try { $original = Get-OpenPathPolicyStoreOriginal -Key $storeKey -ValueName 'ExtensionSettings' }
        catch { Write-OpenPathLog "Could not read the original Firefox ExtensionSettings state: $_" -Level WARN }

        if ($settings.Count -eq 0) {
            $removeResult = Remove-OpenPathManagedPolicyValue -Key $storeKey -ValueName 'ExtensionSettings' -DiscardOriginal
            if ($removeResult.FailureCode) {
                Write-OpenPathLog "Failed to remove Firefox machine ExtensionSettings policy: $($removeResult.FailureCode)" -Level WARN
                return $false
            }
        }
        elseif ($original -and -not $original.InPol) {
            # The value was not in the local GPO before OpenPath: the remaining entries came from the
            # registry (another writer), so drop the local GPO entry and give them back to the registry only.
            # The Registry CSE deletes a value it applied from Registry.pol once that pol entry is gone, so
            # the remainder is written only after a policy refresh (the version bump makes a normal refresh
            # enough) has done that deletion. The registry value is never deleted by OpenPath itself:
            # the remainder overwrites it in place.
            $policyValue = ConvertTo-OpenPathFirefoxMachineExtensionSettingsPolicyValue -Settings $settings -ExistingType $state.Type
            $removeResult = Remove-OpenPathManagedPolicyValue -Key $storeKey -ValueName 'ExtensionSettings' -DiscardOriginal -KeepRegistryValue
            if ($removeResult.FailureCode) {
                Write-OpenPathLog "Failed to remove Firefox machine ExtensionSettings policy: $($removeResult.FailureCode)" -Level WARN
                return $false
            }

            $refreshExitCode = $null
            $refreshDurationMs = $null
            if (Get-Command -Name 'Invoke-OpenPathPolicyRefresh' -ErrorAction SilentlyContinue) {
                $refresh = Invoke-OpenPathPolicyRefresh -TimeoutSeconds 60
                if ($refresh) {
                    $refreshExitCode = $refresh.ExitCode
                    $refreshDurationMs = $refresh.DurationMs
                }
            }

            $handedBack = $false
            $keepReason = "Group Policy refresh before the hand-back did not complete (ExitCode=$refreshExitCode)"
            if ($null -ne $refreshExitCode -and [int]$refreshExitCode -eq 0) {
                Write-OpenPathLog "Group Policy refresh before the Firefox ExtensionSettings hand-back: ExitCode=$refreshExitCode DurationMs=$refreshDurationMs" -Level INFO
                try {
                    # The CSE deletes the whole policy key when nothing else is left in it.
                    if (-not (Test-Path -Path $registryPath)) {
                        New-Item -Path $registryPath -Force -ErrorAction Stop | Out-Null
                    }
                    New-ItemProperty -Path $registryPath -Name 'ExtensionSettings' -PropertyType $policyValue.Type -Value $policyValue.Value -Force -ErrorAction Stop | Out-Null
                    $handedBack = $true
                }
                catch {
                    $keepReason = "writing the remainder to the registry failed ($_)"
                }
            }

            if (-not $handedBack) {
                # The remaining entries must never be lost: without a completed refresh the CSE would delete a
                # registry-only remainder later, and a failed write left nothing, so keep them in the local GPO.
                Write-OpenPathLog "Firefox ExtensionSettings hand-back to the registry: $keepReason; keeping the remaining entries in the local GPO" -Level WARN
                $setResult = Set-OpenPathManagedPolicyValue -Key $storeKey -ValueName 'ExtensionSettings' -Type $policyValue.Type -Value $policyValue.Value -ReleaseOriginal
                if (-not $setResult.Applied -or $setResult.FailureCode -eq 'gpt-ini-bump-failed') {
                    Write-OpenPathLog "Failed to keep the remaining Firefox ExtensionSettings entries in the local GPO: $($setResult.FailureCode) (owner: $($setResult.Owner))" -Level WARN
                    return $false
                }
            }
        }
        else {
            $policyValue = ConvertTo-OpenPathFirefoxMachineExtensionSettingsPolicyValue -Settings $settings -ExistingType $state.Type
            $setResult = Set-OpenPathManagedPolicyValue -Key $storeKey -ValueName 'ExtensionSettings' -Type $policyValue.Type -Value $policyValue.Value -ReleaseOriginal
            if (-not $setResult.Applied -or $setResult.FailureCode -eq 'gpt-ini-bump-failed') {
                Write-OpenPathLog "Failed to remove OpenPath from Firefox machine ExtensionSettings policy: $($setResult.FailureCode) (owner: $($setResult.Owner))" -Level WARN
                return $false
            }
        }

        Write-OpenPathLog "Firefox machine ExtensionSettings OpenPath entry removed from: $registryPath"
        return $true
    }
    catch {
        Write-OpenPathLog "Failed to remove Firefox machine ExtensionSettings policy: $_" -Level WARN
        return $false
    }
}

function Test-OpenPathFirefoxPolicyFileCurrent {
    # True when the policies.json file already holds exactly the expected text (UTF-8, no BOM).
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Expected
    )

    # Same .NET path handling as Write-OpenPathUtf8NoBomFile, so both look at the same file.
    if (-not [System.IO.File]::Exists($Path)) {
        return $false
    }
    try {
        $bytes = [System.IO.File]::ReadAllBytes($Path)
    }
    catch {
        return $false
    }
    $expectedBytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Expected)
    if ($bytes.Length -ne $expectedBytes.Length) {
        return $false
    }
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -ne $expectedBytes[$i]) { return $false }
    }
    return $true
}

function Get-OpenPathFirefoxDeveloperToolsIntent {
    <#
    .SYNOPSIS
    Reads the firefoxDisableDeveloperTools opt-in: 'Disable', 'Allow' or 'Unknown'.
    .DESCRIPTION
    Uses the supplied config, otherwise config.json. 'Unknown' (unreadable config, or a value that is not
    a JSON boolean) means the caller must leave the DisableDeveloperTools policy as it is.
    #>
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    $resolvedConfig = $Config
    $loadError = 'config.json is empty'
    if (-not $resolvedConfig) {
        try {
            $resolvedConfig = Get-OpenPathConfig
        }
        catch {
            $loadError = [string]$_
        }
    }
    if (-not $resolvedConfig) {
        Write-OpenPathLog "Firefox DisableDeveloperTools policy left untouched: config.json could not be read ($loadError)" -Level WARN
        return 'Unknown'
    }

    $property = $resolvedConfig.PSObject.Properties['firefoxDisableDeveloperTools']
    if (-not $property -or $null -eq $property.Value) {
        return 'Allow'
    }
    if ($property.Value -isnot [bool]) {
        Write-OpenPathLog 'Firefox DisableDeveloperTools policy left untouched: firefoxDisableDeveloperTools must be true or false' -Level WARN
        return 'Unknown'
    }
    if ($property.Value) {
        return 'Disable'
    }
    return 'Allow'
}

function Set-OpenPathFirefoxHardeningValue {
    <#
    .SYNOPSIS
    Writes one Firefox machine policy as DWord 1 through the policy store; returns true when something changed.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$ValueName
    )

    try {
        $result = Set-OpenPathManagedPolicyValue `
            -Key (Get-OpenPathFirefoxMachinePolicyStoreKey) `
            -ValueName $ValueName `
            -Type DWord `
            -Value 1

        if ($result.FailureCode -eq 'policy-externally-managed') {
            Write-OpenPathLog "Firefox machine policy $ValueName is managed by $($result.Owner) ($($result.GpoName)); OpenPath cannot write it" -Level WARN
            return $false
        }
        if ($result.FailureCode -eq 'gpt-ini-bump-failed') {
            Write-OpenPathLog "Firefox machine policy $ValueName was written but the local GPO version bump failed; Group Policy may not re-apply it" -Level WARN
            return $true
        }
        if (-not $result.Applied) {
            Write-OpenPathLog "Failed to set Firefox machine policy ${ValueName}: $($result.FailureCode)" -Level WARN
            return $false
        }

        $changed = [bool]$result.Changed -or [bool]$result.RegistryChanged
        if ($changed) {
            Write-OpenPathLog "Firefox machine policy $ValueName written"
        }
        return $changed
    }
    catch {
        Write-OpenPathLog "Failed to set Firefox machine policy ${ValueName}: $_" -Level WARN
        return $false
    }
}

function Sync-OpenPathFirefoxHardeningPolicy {
    <#
    .SYNOPSIS
    Applies the Firefox machine policies that keep the managed extension in force.
    .DESCRIPTION
    DisableSafeMode (safe mode turns add-ons off) and BlockAboutConfig are always set.
    DisableDeveloperTools is opt-in (config firefoxDisableDeveloperTools); when the opt-in is off, only a
    value that OpenPath wrote itself is removed. Returns true when a policy was written or removed, so an
    unchanged cycle returns false. A value owned by a domain GPO or MDM is logged and skipped.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    if (-not $PSCmdlet.ShouldProcess('Firefox', 'Configure hardening machine policies')) {
        return $false
    }

    $changed = $false
    foreach ($valueName in @('DisableSafeMode', 'BlockAboutConfig')) {
        if (Set-OpenPathFirefoxHardeningValue -ValueName $valueName) {
            $changed = $true
        }
    }

    $intent = Get-OpenPathFirefoxDeveloperToolsIntent -Config $Config
    if ($intent -eq 'Disable') {
        if (Set-OpenPathFirefoxHardeningValue -ValueName 'DisableDeveloperTools') {
            $changed = $true
        }
    }
    elseif ($intent -eq 'Allow') {
        try {
            $storeKey = Get-OpenPathFirefoxMachinePolicyStoreKey
            # The store records an original only for values OpenPath wrote; anything else is not ours.
            if (Get-OpenPathPolicyStoreOriginal -Key $storeKey -ValueName 'DisableDeveloperTools') {
                $removal = Remove-OpenPathManagedPolicyValue -Key $storeKey -ValueName 'DisableDeveloperTools'
                if ($removal.FailureCode) {
                    Write-OpenPathLog "Failed to remove Firefox machine policy DisableDeveloperTools: $($removal.FailureCode)" -Level WARN
                }
                else {
                    Write-OpenPathLog 'Firefox machine policy DisableDeveloperTools removed'
                    $changed = $true
                }
            }
        }
        catch {
            Write-OpenPathLog "Failed to remove Firefox machine policy DisableDeveloperTools: $_" -Level WARN
        }
    }

    return $changed
}

function Get-OpenPathFirefoxThirdPartyExtensionsPolicyStoreKey {
    <#
    .SYNOPSIS
    Returns the policy-store key holding Firefox 3rdparty extension managed-storage objects.
    #>
    return 'Software\Policies\Mozilla\Firefox\3rdparty\Extensions'
}

function Sync-OpenPathFirefoxThirdPartyPolicy {
    <#
    .SYNOPSIS
    Writes the OpenPath 3rdparty managed-storage trust anchor as REG_MULTI_SZ via PolicyStore.
    .DESCRIPTION
    Verified in the 2026-12-25 Windows spike: Firefox reads HKLM\SOFTWARE\Policies\Mozilla\Firefox\
    3rdparty\Extensions\<extension-id> (REG_MULTI_SZ) intact (>86 KB) and prioritizes it wholly over
    HKCU\Software\Mozilla\ManagedStorage\<extension-id>. Other extensions' values are untouched.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowNull()][object]$Config = $null,
        [Parameter(Mandatory = $true)][string]$ExtensionId,
        [AllowNull()][object]$ThirdPartyPolicy = $null,
        [switch]$PassThru
    )

    $outcome = [PSCustomObject]@{ Applied = $false; Changed = $false; Policy = $null }
    if (-not $PSCmdlet.ShouldProcess($ExtensionId, 'Write Firefox 3rdparty managed-storage policy')) {
        if ($PassThru) { return $outcome }
        return $false
    }

    if (-not $ThirdPartyPolicy) {
        if (-not (Get-Command -Name 'New-OpenPathFirefoxThirdPartyPolicyObject' -ErrorAction SilentlyContinue)) {
            if ($PassThru) { return $outcome }
            return $false
        }
        $ThirdPartyPolicy = New-OpenPathFirefoxThirdPartyPolicyObject -Config $Config -OpenPathRoot $script:OpenPathRoot
    }
    if (-not $ThirdPartyPolicy) {
        if ($PassThru) { return $outcome }
        return $false
    }
    $outcome.Policy = $ThirdPartyPolicy

    $compactJson = [string]($ThirdPartyPolicy | ConvertTo-Json -Depth 12 -Compress)
    $storeKey = Get-OpenPathFirefoxThirdPartyExtensionsPolicyStoreKey
    try {
        $result = Set-OpenPathManagedPolicyValue `
            -Key $storeKey `
            -ValueName $ExtensionId `
            -Type MultiString `
            -Value ([string[]]@($compactJson))
        if ($result.FailureCode -eq 'policy-externally-managed') {
            Write-OpenPathLog "Firefox 3rdparty policy for $ExtensionId is managed by $($result.Owner) ($($result.GpoName)); OpenPath cannot write it" -Level WARN
        }
        elseif ($result.Applied) {
            $outcome.Applied = $true
            $outcome.Changed = ([bool]$result.Changed -or [bool]$result.RegistryChanged)
            if ($outcome.Changed) {
                Write-OpenPathLog "Firefox 3rdparty managed-storage policy written for $ExtensionId"
            }
        }
        else {
            Write-OpenPathLog "Failed to write Firefox 3rdparty policy for ${ExtensionId}: $($result.FailureCode)" -Level WARN
        }
    }
    catch {
        Write-OpenPathLog "Failed to write Firefox 3rdparty policy for ${ExtensionId}: $_" -Level WARN
    }

    if ($PassThru) { return $outcome }
    return $outcome.Applied
}

function Remove-OpenPathFirefoxThirdPartyPolicy {
    <#
    .SYNOPSIS
    Removes OpenPath's 3rdparty managed-storage value when OpenPath wrote it, leaving foreign extensions untouched.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$ExtensionId = ''
    )

    if (-not $ExtensionId) {
        $ExtensionId = Get-OpenPathDefaultFirefoxExtensionId
    }
    if (-not $PSCmdlet.ShouldProcess($ExtensionId, 'Remove Firefox 3rdparty managed-storage policy')) {
        return [PSCustomObject]@{ FailureCodes = @(); Skipped = @($ExtensionId) }
    }

    $storeKey = Get-OpenPathFirefoxThirdPartyExtensionsPolicyStoreKey
    try {
        if (-not (Get-OpenPathPolicyStoreOriginal -Key $storeKey -ValueName $ExtensionId)) {
            return [PSCustomObject]@{ FailureCodes = @(); Skipped = @($ExtensionId) }
        }
        $removal = Remove-OpenPathManagedPolicyValue -Key $storeKey -ValueName $ExtensionId
        if ($removal -and $removal.FailureCode) {
            Write-OpenPathLog "Could not remove Firefox 3rdparty policy for ${ExtensionId}: $($removal.FailureCode)" -Level WARN
            return [PSCustomObject]@{ FailureCodes = @([string]$removal.FailureCode); Skipped = @() }
        }
        Write-OpenPathLog "Firefox 3rdparty managed-storage policy removed for $ExtensionId"
        return [PSCustomObject]@{ FailureCodes = @(); Skipped = @() }
    }
    catch {
        Write-OpenPathLog "Failed to remove Firefox 3rdparty policy for ${ExtensionId}: $_" -Level WARN
        return [PSCustomObject]@{ FailureCodes = @('exception'); Skipped = @() }
    }
}

function Remove-OpenPathFirefoxHardeningPolicy {
    <#
    .SYNOPSIS
    Removes the Firefox hardening machine policies through the policy store (uninstall and cleanup).
    .DESCRIPTION
    Every value is attempted. DisableDeveloperTools is opt-in, so it is removed only when the store
    recorded that OpenPath wrote it; otherwise it may be the administrator's and is reported in Skipped.
    Also removes OpenPath's 3rdparty managed-storage value when owned by OpenPath.
    Returns { FailureCodes; Skipped }, FailureCodes listing the values that could not be removed. The
    policy key itself and any other value in it are never touched.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $failureCodes = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]
    if ($PSCmdlet.ShouldProcess('Firefox', 'Remove hardening machine policies')) {
        $storeKey = Get-OpenPathFirefoxMachinePolicyStoreKey
        foreach ($valueName in @('DisableSafeMode', 'BlockAboutConfig', 'DisableDeveloperTools')) {
            try {
                if ($valueName -eq 'DisableDeveloperTools' -and
                    -not (Get-OpenPathPolicyStoreOriginal -Key $storeKey -ValueName $valueName)) {
                    $skipped.Add($valueName)
                    continue
                }
                $result = Remove-OpenPathManagedPolicyValue -Key $storeKey -ValueName $valueName
                if ($result -and $result.FailureCode) {
                    Write-OpenPathLog "Could not remove Firefox machine policy ${valueName}: $($result.FailureCode)" -Level WARN
                    $failureCodes.Add([string]$result.FailureCode)
                }
            }
            catch {
                Write-OpenPathLog "Failed to remove Firefox machine policy ${valueName}: $_" -Level WARN
                $failureCodes.Add('exception')
            }
        }
        $thirdPartyRemoval = Remove-OpenPathFirefoxThirdPartyPolicy
        foreach ($code in @($thirdPartyRemoval.FailureCodes)) {
            if ($code) { $failureCodes.Add([string]$code) }
        }
    }

    return [PSCustomObject]@{ FailureCodes = [string[]]$failureCodes.ToArray(); Skipped = [string[]]$skipped.ToArray() }
}

function Sync-OpenPathFirefoxManagedExtensionPolicy {
    <#
    .SYNOPSIS
    Writes the Firefox managed extension policy to both the machine registry and the distribution policies.json file.
    .DESCRIPTION
    Iterates over known Firefox installation directories. When a managed extension policy is resolved,
    writes the force-install entry to each valid Firefox distribution directory and to the machine registry.
    When no policy is resolved, removes stale policy files and logs a warning.
    The hardening machine policies (Sync-OpenPathFirefoxHardeningPolicy) are applied in the same call.
    Returns $true when the policy is in place. With -PassThru returns an object with Applied and
    Changed; Changed is true only when a policy file or registry value was actually written or removed,
    so a periodic caller can tell a repair from an unchanged cycle. Unchanged targets are not rewritten.
    Applied describes the managed extension only, not the hardening policies.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [switch]$PassThru
    )

    $outcome = [PSCustomObject]@{ Applied = $false; Changed = $false }
    if (-not $PSCmdlet.ShouldProcess("Firefox", "Configure managed extension policy")) {
        if ($PassThru) { return $outcome }
        return $false
    }

    $firefoxPaths = @(
        "$env:ProgramFiles\Mozilla Firefox\distribution",
        "${env:ProgramFiles(x86)}\Mozilla Firefox\distribution"
    )

    $policiesSet = $false
    if ($PSBoundParameters.ContainsKey('Config')) {
        $managedExtensionPolicy = Get-OpenPathFirefoxManagedExtensionPolicy -Config $Config
    }
    else {
        $managedExtensionPolicy = Get-OpenPathFirefoxManagedExtensionPolicy
    }
    $signedExtensionWarningWritten = $false

    $thirdPartyPolicy = $null
    if ($managedExtensionPolicy) {
        $machinePolicy = Set-OpenPathFirefoxMachineExtensionPolicy -ManagedExtensionPolicy $managedExtensionPolicy -PassThru
        if ($machinePolicy.Applied) {
            $policiesSet = $true
        }
        if ($machinePolicy.Changed) {
            $outcome.Changed = $true
        }
        if (Get-Command -Name 'New-OpenPathFirefoxThirdPartyPolicyObject' -ErrorAction SilentlyContinue) {
            try {
                $thirdPartySync = Sync-OpenPathFirefoxThirdPartyPolicy -Config $Config -ExtensionId ([string]$managedExtensionPolicy.ExtensionId) -PassThru
                $thirdPartyPolicy = $thirdPartySync.Policy
                if ($thirdPartySync.Changed) {
                    $outcome.Changed = $true
                }
            }
            catch {
                Write-OpenPathLog "Failed to sync Firefox 3rdparty policy: $_" -Level WARN
            }
        }
    }
    else {
        if (Remove-OpenPathFirefoxMachineExtensionPolicy) {
            $outcome.Changed = $true
        }
    }

    # Independent of the extension: applied even when no signed extension or Firefox is present.
    if (Sync-OpenPathFirefoxHardeningPolicy -Config $Config) {
        $outcome.Changed = $true
    }

    foreach ($firefoxPath in $firefoxPaths) {
        $firefoxExe = Split-Path $firefoxPath -Parent
        if (-not (Test-Path "$firefoxExe\firefox.exe")) {
            continue
        }

        if (-not (Test-Path $firefoxPath)) {
            New-Item -ItemType Directory -Path $firefoxPath -Force | Out-Null
        }

        if ($managedExtensionPolicy) {
            # Ordered so the serialized file is byte-stable and an unchanged cycle can skip the write.
            $policyBody = [ordered]@{
                ExtensionSettings = [ordered]@{
                    ([string]$managedExtensionPolicy.ExtensionId) = [ordered]@{
                        installation_mode = 'force_installed'
                        install_url = $managedExtensionPolicy.InstallUrl
                        private_browsing = $true
                    }
                    '*' = New-OpenPathFirefoxBlockOtherAddonsEntry
                }
            }
            if ($thirdPartyPolicy) {
                $policyBody['3rdparty'] = [ordered]@{
                    Extensions = [ordered]@{
                        ([string]$managedExtensionPolicy.ExtensionId) = $thirdPartyPolicy
                    }
                }
            }
            $policies = [ordered]@{ policies = $policyBody }
        }
        else {
            $policiesPath = "$firefoxPath\policies.json"
            if (Test-Path $policiesPath) {
                Remove-Item $policiesPath -Force -ErrorAction SilentlyContinue
                Write-OpenPathLog "Removed stale Firefox policies from: $policiesPath"
                $outcome.Changed = $true
            }

            if (-not $signedExtensionWarningWritten) {
                Write-OpenPathLog 'No signed Firefox extension distribution configured; removing Firefox policies until extension auto-install is available' -Level WARN

                $signedExtensionWarningWritten = $true
            }

            continue
        }

        $policiesPath = "$firefoxPath\policies.json"
        $policiesJson = $policies | ConvertTo-Json -Depth 10
        if (-not (Test-OpenPathFirefoxPolicyFileCurrent -Path $policiesPath -Expected $policiesJson)) {
            Write-OpenPathUtf8NoBomFile -Path $policiesPath -Value $policiesJson
            Write-OpenPathLog "Firefox managed extension policy written to: $policiesPath"
            $outcome.Changed = $true
        }
        $policiesSet = $true
    }

    if (-not $policiesSet) {
        Write-OpenPathLog "Firefox not found or managed extension unavailable, skipping Firefox managed extension policy" -Level WARN
    }

    $outcome.Applied = $policiesSet
    if ($PassThru) { return $outcome }
    return $policiesSet
}

Export-ModuleMember -Function @(
    'Get-OpenPathFirefoxReleaseMetadataPath',
    'Get-OpenPathFirefoxReleaseXpiPath',
    'Get-OpenPathFirefoxManagedExtensionPolicy',
    'Get-OpenPathFirefoxProfileExtensionWarning',
    'Get-OpenPathFirefoxMachineExtensionSettings',
    'Set-OpenPathFirefoxMachineExtensionPolicy',
    'Test-OpenPathFirefoxMachineExtensionPolicy',
    'Test-OpenPathFirefoxManagedExtensionReady',
    'Remove-OpenPathFirefoxMachineExtensionPolicy',
    'Sync-OpenPathFirefoxManagedExtensionPolicy',
    'Sync-OpenPathFirefoxHardeningPolicy',
    'Remove-OpenPathFirefoxHardeningPolicy',
    'Get-OpenPathFirefoxThirdPartyExtensionsPolicyStoreKey',
    'Sync-OpenPathFirefoxThirdPartyPolicy',
    'Remove-OpenPathFirefoxThirdPartyPolicy'
)
