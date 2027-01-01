function Set-OpenPathConfigValue {
    # sets or adds a named property on a pscustomobject config, using add-member when the property is absent
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [AllowNull()]
        [AllowEmptyString()]
        [object]$Value
    )

    if ($Config.PSObject.Properties[$Name]) {
        $Config.$Name = $Value
    }
    else {
        $Config | Add-Member -MemberType NoteProperty -Name $Name -Value $Value -Force
    }
}

function Get-OpenPathConfigValue {
    # returns the named property from config, or $DefaultValue when the config is null/missing/the property is absent
    param(
        [AllowNull()]
        [object]$Config = $null,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [AllowNull()]
        [object]$DefaultValue = ''
    )

    if (-not $Config -or -not $Config.PSObject -or -not $Config.PSObject.Properties[$Name] -or $null -eq $Config.$Name) {
        return $DefaultValue
    }

    return $Config.$Name
}

function ConvertTo-OpenPathBrandName {
    <#
    .SYNOPSIS
    Cleans a server brand name into safe single-line text of at most 40 UTF-16 units.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Name = $null
    )

    if ($Name -isnot [string]) {
        return ''
    }
    $text = [string]$Name
    if ($text.Length -eq 0) {
        return ''
    }
    $builder = [System.Text.StringBuilder]::new()
    $index = 0
    while ($index -lt $text.Length) {
        $character = $text[$index]
        if ([char]::IsHighSurrogate($character)) {
            if ($index + 1 -lt $text.Length -and [char]::IsLowSurrogate($text[$index + 1])) {
                [void]$builder.Append($character)
                [void]$builder.Append($text[$index + 1])
                $index += 2
                continue
            }
            $index++
            continue
        }
        if ([char]::IsLowSurrogate($character)) {
            $index++
            continue
        }
        $code = [int]$character
        $isBreak = [char]::IsControl($character) -or $code -eq 0x2028 -or $code -eq 0x2029
        $cleaned = if ($isBreak) { ' ' } else { $character }
        if ($cleaned -eq ' ' -and $builder.Length -gt 0 -and $builder[$builder.Length - 1] -eq ' ') {
            $index++
            continue
        }
        [void]$builder.Append($cleaned)
        $index++
    }
    $result = $builder.ToString().Trim()
    if ($result.Length -gt 40) {
        $length = 40
        if ([char]::IsHighSurrogate($result[$length - 1]) -and [char]::IsLowSurrogate($result[$length])) {
            $length--
        }
        $result = $result.Substring(0, $length).TrimEnd()
    }
    return $result
}

function Get-OpenPathBrandName {
    <#
    .SYNOPSIS
    Returns the cleaned config brand name, or OpenPath when missing or empty. Never throws.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    try {
        $value = $null
        if ($null -ne $Config) {
            if ($Config -is [System.Collections.IDictionary]) {
                if ($Config.Contains('brandName')) {
                    $value = $Config['brandName']
                }
            }
            elseif ($Config.PSObject -and $Config.PSObject.Properties['brandName']) {
                $value = $Config.brandName
            }
        }
        $brandName = ConvertTo-OpenPathBrandName -Name $value
        if ([string]::IsNullOrEmpty($brandName)) {
            return 'OpenPath'
        }
        return $brandName
    }
    catch {
        return 'OpenPath'
    }
}

function ConvertTo-OpenPathBrandIconPath {
    <#
    .SYNOPSIS
    Cleans a server brand icon path into a safe root-relative path of at most 300 characters.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Path = $null
    )

    try {
        if ($Path -isnot [string]) {
            return ''
        }
        $text = ([string]$Path).Trim()
        if ($text.Length -eq 0 -or $text.Length -gt 300) {
            return ''
        }
        if ($text.Length -le 1 -or -not $text.StartsWith('/')) {
            return ''
        }
        if ($text[1] -eq '/' -or $text[1] -eq '\') {
            return ''
        }
        for ($index = 0; $index -lt $text.Length; $index++) {
            $character = $text[$index]
            if ($character -eq '\' -or [char]::IsControl($character) -or [char]::IsWhiteSpace($character)) {
                return ''
            }
        }
        return $text
    }
    catch {
        return ''
    }
}

function Get-OpenPathBrandIconPath {
    <#
    .SYNOPSIS
    Returns the cleaned config brand icon path, or an empty string when missing or invalid. Never throws.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    try {
        $value = $null
        if ($null -ne $Config) {
            if ($Config -is [System.Collections.IDictionary]) {
                if ($Config.Contains('brandIconPath')) {
                    $value = $Config['brandIconPath']
                }
            }
            elseif ($Config -isnot [string] -and $Config -isnot [System.ValueType] -and $Config -isnot [System.Array] -and
                $Config.PSObject -and $Config.PSObject.Properties['brandIconPath']) {
                $value = $Config.brandIconPath
            }
        }
        return (ConvertTo-OpenPathBrandIconPath -Path $value)
    }
    catch {
        return ''
    }
}

function ConvertTo-OpenPathNormalizedConfig {
    # converts a hashtable or pscustomobject config into a normalized pscustomobject with trimmed urls and validated numeric defaults
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    $normalized = [PSCustomObject]@{}
    if ($Config -is [System.Collections.IDictionary]) {
        foreach ($key in $Config.Keys) {
            Set-OpenPathConfigValue -Config $normalized -Name ([string]$key) -Value $Config[$key]
        }
    }
    elseif ($Config -and $Config.PSObject) {
        foreach ($property in $Config.PSObject.Properties) {
            Set-OpenPathConfigValue -Config $normalized -Name $property.Name -Value $property.Value
        }
    }

    $apiUrl = [string](Get-OpenPathConfigValue -Config $normalized -Name 'apiUrl' -DefaultValue '')
    $requestApiUrl = [string](Get-OpenPathConfigValue -Config $normalized -Name 'requestApiUrl' -DefaultValue '')
    $resolvedApiUrl = if (-not [string]::IsNullOrWhiteSpace($requestApiUrl)) { $requestApiUrl } else { $apiUrl }
    $resolvedApiUrl = $resolvedApiUrl.Trim().TrimEnd('/')

    if ($resolvedApiUrl) {
        Set-OpenPathConfigValue -Config $normalized -Name 'apiUrl' -Value $resolvedApiUrl
        Set-OpenPathConfigValue -Config $normalized -Name 'requestApiUrl' -Value $resolvedApiUrl
    }

    foreach ($stringProperty in @('whitelistUrl', 'classroom', 'classroomId', 'machineName', 'version')) {
        $value = [string](Get-OpenPathConfigValue -Config $normalized -Name $stringProperty -DefaultValue '')
        Set-OpenPathConfigValue -Config $normalized -Name $stringProperty -Value $value.Trim()
    }

    # Log rotation defaults: 5 MB threshold, keep 3 archives
    $logMaxSizeMb = Get-OpenPathConfigValue -Config $normalized -Name 'logMaxSizeMb' -DefaultValue 5
    $logMaxSizeMb = try { [int]$logMaxSizeMb } catch { 5 }
    if ($logMaxSizeMb -lt 1) { $logMaxSizeMb = 5 }
    Set-OpenPathConfigValue -Config $normalized -Name 'logMaxSizeMb' -Value $logMaxSizeMb

    $logKeepFiles = Get-OpenPathConfigValue -Config $normalized -Name 'logKeepFiles' -DefaultValue 3
    $logKeepFiles = try { [int]$logKeepFiles } catch { 3 }
    if ($logKeepFiles -lt 1) { $logKeepFiles = 3 }
    Set-OpenPathConfigValue -Config $normalized -Name 'logKeepFiles' -Value $logKeepFiles

    # SSE update cooldown default: 10 seconds (mirrors Linux SSE_UPDATE_COOLDOWN=10)
    $sseUpdateCooldown = Get-OpenPathConfigValue -Config $normalized -Name 'sseUpdateCooldown' -DefaultValue 10
    $sseUpdateCooldown = try { [int]$sseUpdateCooldown } catch { 10 }
    if ($sseUpdateCooldown -lt 1) { $sseUpdateCooldown = 10 }
    Set-OpenPathConfigValue -Config $normalized -Name 'sseUpdateCooldown' -Value $sseUpdateCooldown

    # Failure posture mirrors Linux FAILURE_MODE. Unknown values fail closed.
    $failureMode = [string](Get-OpenPathConfigValue -Config $normalized -Name 'failureMode' -DefaultValue 'protected')
    $failureMode = $failureMode.Trim().ToLowerInvariant()
    if ($failureMode -notin @('protected', 'open')) { $failureMode = 'protected' }
    Set-OpenPathConfigValue -Config $normalized -Name 'failureMode' -Value $failureMode

    # MDM AppLocker channel switch. A missing or null key stays as written so
    # the channel selector can apply its platform default; an explicit value is
    # normalized to a boolean.
    $mdmChannelProperty = $normalized.PSObject.Properties['appControlMdmChannelEnabled']
    if ($null -ne $mdmChannelProperty -and $null -ne $mdmChannelProperty.Value) {
        $mdmChannelValue = $mdmChannelProperty.Value
        if ($mdmChannelValue -is [string]) {
            $mdmText = ([string]$mdmChannelValue).Trim().ToLowerInvariant()
            if ($mdmText -in @('true', '1', 'yes', 'on', 'enabled')) { $mdmChannelEnabled = $true }
            else { $mdmChannelEnabled = $false }
        }
        else {
            try { $mdmChannelEnabled = [bool]$mdmChannelValue } catch { $mdmChannelEnabled = $false }
        }
        Set-OpenPathConfigValue -Config $normalized -Name 'appControlMdmChannelEnabled' -Value ([bool]$mdmChannelEnabled)
    }

    # Opt-in AppLocker enforcement for MSI and DLL collections. Both default off
    # for two-release rollback safety; missing keys keep the published default.
    foreach ($ruleFlagName in @('appControlMsiRulesEnabled', 'appControlDllRulesEnabled')) {
        $ruleFlagValue = Get-OpenPathConfigValue -Config $normalized -Name $ruleFlagName -DefaultValue $false
        if ($ruleFlagValue -is [string]) {
            $ruleFlagText = ([string]$ruleFlagValue).Trim().ToLowerInvariant()
            if ($ruleFlagText -in @('true', '1', 'yes', 'on', 'enabled')) { $ruleFlagEnabled = $true }
            else { $ruleFlagEnabled = $false }
        }
        else {
            try { $ruleFlagEnabled = [bool]$ruleFlagValue } catch { $ruleFlagEnabled = $false }
        }
        Set-OpenPathConfigValue -Config $normalized -Name $ruleFlagName -Value ([bool]$ruleFlagEnabled)
    }

    # Kill switch of the embedded-only navigation guard; a missing key keeps the rule active.
    $navigationGuardValue = Get-OpenPathConfigValue -Config $normalized -Name 'embeddedOnlyNavigationGuardDisabled' -DefaultValue $false
    $navigationGuardDisabled = ([string]$navigationGuardValue).Trim().ToLowerInvariant() -in @('1', 'true', 'yes', 'on', 'disabled')
    Set-OpenPathConfigValue -Config $normalized -Name 'embeddedOnlyNavigationGuardDisabled' -Value ([bool]$navigationGuardDisabled)

    return $normalized
}

function Test-OpenPathConfigUrlSecure {
    # https everywhere; http only for loopback (dev/CI), never for remote endpoints.
    param([string]$Url)
    if ($Url -match '^https://\S+$') { return $true }
    return ($Url -match '^http://(localhost|127\.0\.0\.1)(:\d+)?(/\S*)?$')
}

function Test-OpenPathConfig {
    # validates that a config object has a reachable apiUrl, whitelistUrl, and at least one of classroom/classroomId; returns Valid, MissingFields, Config
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    $normalized = ConvertTo-OpenPathNormalizedConfig -Config $Config
    $missingFields = @()
    $apiUrl = [string](Get-OpenPathConfigValue -Config $normalized -Name 'apiUrl' -DefaultValue '')
    $whitelistUrl = [string](Get-OpenPathConfigValue -Config $normalized -Name 'whitelistUrl' -DefaultValue '')
    $classroom = [string](Get-OpenPathConfigValue -Config $normalized -Name 'classroom' -DefaultValue '')
    $classroomId = [string](Get-OpenPathConfigValue -Config $normalized -Name 'classroomId' -DefaultValue '')

    if (-not (Test-OpenPathConfigUrlSecure -Url $apiUrl)) {
        $missingFields += 'apiUrl'
    }
    if (-not (Test-OpenPathConfigUrlSecure -Url $whitelistUrl)) {
        $missingFields += 'whitelistUrl'
    }
    if (-not $classroom -and -not $classroomId) {
        $missingFields += 'classroom'
    }

    return [PSCustomObject]@{
        Valid = ($missingFields.Count -eq 0)
        MissingFields = @($missingFields)
        Config = $normalized
    }
}
