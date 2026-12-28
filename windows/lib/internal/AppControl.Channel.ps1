# AppControl channel selection: one answer for whether this PC uses the local
# Group Policy AppLocker channel, the MDM WMI bridge, or none. Leaf helper,
# dot-sourced by AppControl.psm1 and the posture readers; holds no module state.

if (-not (Get-Command -Name 'Get-OpenPathAppLockerEditionPosture' -ErrorAction SilentlyContinue)) {
    $endpointPosturePath = Join-Path $PSScriptRoot 'EndpointPosture.ps1'
    if (Test-Path -LiteralPath $endpointPosturePath -PathType Leaf) {
        . $endpointPosturePath
    }
}

$script:OpenPathMdmNamespace = 'root\cimv2\mdm\dmmap'
$script:OpenPathMdmCollectionCatalog = [ordered]@{
    Exe = @{ Class = 'MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'; Instance = 'EXE' }
    Script = @{ Class = 'MDM_AppLocker_Script03'; Instance = 'Script' }
    Appx = @{ Class = 'MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03'; Instance = 'StoreApps' }
}
$script:OpenPathMdmCleanupCollectionCatalog = [ordered]@{
    Exe = @{ Class = 'MDM_AppLocker_ApplicationLaunchRestrictions01_EXE03'; Instance = 'EXE'; Optional = $false }
    Script = @{ Class = 'MDM_AppLocker_Script03'; Instance = 'Script'; Optional = $false }
    Appx = @{ Class = 'MDM_AppLocker_ApplicationLaunchRestrictions01_StoreApps03'; Instance = 'StoreApps'; Optional = $false }
    Msi = @{ Class = 'MDM_AppLocker_MSI03'; Instance = 'MSI'; Optional = $true }
    Dll = @{ Class = 'MDM_AppLocker_DLL03'; Instance = 'DLL'; Optional = $true }
}
# The MDM channel defaults on only on Windows Home editions that lack the
# AppLocker management commands; every other PC keeps it off unless the operator
# enables it in config.json or this switch is turned on explicitly.
$script:OpenPathAppControlMdmChannelDefaultEnabled = $false

function Get-OpenPathMdmAppLockerCollectionCatalog {
    [CmdletBinding()]
    param()

    $copy = [ordered]@{}
    foreach ($key in $script:OpenPathMdmCollectionCatalog.Keys) {
        $copy[$key] = @{
            Class = [string]$script:OpenPathMdmCollectionCatalog[$key].Class
            Instance = [string]$script:OpenPathMdmCollectionCatalog[$key].Instance
        }
    }
    return $copy
}

function Get-OpenPathMdmAppLockerCleanupCollectionCatalog {
    [CmdletBinding()]
    param()

    $copy = [ordered]@{}
    foreach ($key in $script:OpenPathMdmCleanupCollectionCatalog.Keys) {
        $copy[$key] = @{
            Class = [string]$script:OpenPathMdmCleanupCollectionCatalog[$key].Class
            Instance = [string]$script:OpenPathMdmCleanupCollectionCatalog[$key].Instance
            Optional = [bool]$script:OpenPathMdmCleanupCollectionCatalog[$key].Optional
        }
    }
    return $copy
}

function Get-OpenPathMdmAppLockerNamespace {
    [CmdletBinding()]
    param()

    return [string]$script:OpenPathMdmNamespace
}

function Test-OpenPathMdmAppLockerClassesAvailable {
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name 'Get-CimClass' -ErrorAction SilentlyContinue)) {
        return $false
    }
    foreach ($key in $script:OpenPathMdmCollectionCatalog.Keys) {
        $className = [string]$script:OpenPathMdmCollectionCatalog[$key].Class
        try {
            $null = Get-CimClass -Namespace $script:OpenPathMdmNamespace -ClassName $className -ErrorAction Stop
        }
        catch {
            return $false
        }
    }
    return $true
}

function Test-OpenPathAppLockerCommandsAvailable {
    [CmdletBinding()]
    param()

    foreach ($commandName in @('Set-AppLockerPolicy', 'Get-AppLockerPolicy')) {
        if (-not (Get-Command -Name $commandName -ErrorAction SilentlyContinue)) {
            return $false
        }
    }
    return $true
}

function Get-OpenPathAppControlMdmChannelDefault {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$CommandsAvailable = $null
    )

    if ([bool]$script:OpenPathAppControlMdmChannelDefaultEnabled) {
        return $true
    }
    $commands = $false
    if ($null -ne $CommandsAvailable) {
        $commands = [bool]$CommandsAvailable
    }
    else {
        try { $commands = [bool](Test-OpenPathAppLockerCommandsAvailable) } catch { $commands = $false }
    }
    if ($commands) {
        return $false
    }
    if (-not (Get-Command -Name 'Get-OpenPathAppLockerEditionPosture' -ErrorAction SilentlyContinue)) {
        return $false
    }
    try {
        $posture = Get-OpenPathAppLockerEditionPosture
        if ($null -eq $posture -or -not $posture.PSObject.Properties['EditionId']) {
            return $false
        }
        $editionId = ([string]$posture.EditionId).Trim()
        if ([string]::IsNullOrWhiteSpace($editionId)) {
            return $false
        }
        return $editionId.StartsWith('Core', [System.StringComparison]::OrdinalIgnoreCase)
    }
    catch {
        return $false
    }
}

function Get-OpenPathAppControlMdmChannelEnabled {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [AllowNull()]
        [object]$CommandsAvailable = $null
    )

    $value = $null
    $present = $false
    if ($Config -is [System.Collections.IDictionary]) {
        if ($Config.Contains('appControlMdmChannelEnabled')) {
            $present = $true
            $value = $Config['appControlMdmChannelEnabled']
        }
    }
    elseif ($null -ne $Config -and $Config.PSObject.Properties['appControlMdmChannelEnabled']) {
        $present = $true
        $value = $Config.appControlMdmChannelEnabled
    }
    if (-not $present -or $null -eq $value) {
        return [bool](Get-OpenPathAppControlMdmChannelDefault -CommandsAvailable $CommandsAvailable)
    }
    if ($value -is [bool]) {
        return [bool]$value
    }
    if ($value -is [string]) {
        $text = ([string]$value).Trim().ToLowerInvariant()
        if ($text -in @('true', '1', 'yes', 'on', 'enabled')) { return $true }
        if ($text -in @('false', '0', 'no', 'off', 'disabled', '')) { return $false }
    }
    try {
        return [bool]$value
    }
    catch {
        return [bool](Get-OpenPathAppControlMdmChannelDefault -CommandsAvailable $CommandsAvailable)
    }
}

function Get-OpenPathAppControlChannelConfig {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [string]$OpenPathRoot = ''
    )

    if ($null -ne $Config) {
        return $Config
    }
    $root = $OpenPathRoot
    if ([string]::IsNullOrWhiteSpace($root)) {
        if ($script:OpenPathRoot) { $root = [string]$script:OpenPathRoot }
        elseif (Get-Command -Name 'Resolve-OpenPathWindowsRoot' -ErrorAction SilentlyContinue) {
            try { $root = Resolve-OpenPathWindowsRoot } catch { $root = 'C:\OpenPath' }
        }
        else { $root = 'C:\OpenPath' }
    }
    $onWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $onWindows -and $root -match '^[A-Za-z]:') {
        return $null
    }
    $configPath = if ($root -match '^[A-Za-z]:' -or $root -match '^[\\/]{2}') {
        $root.TrimEnd('\', '/') + '\data\config.json'
    }
    else {
        Join-Path (Join-Path $root 'data') 'config.json'
    }
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($configPath, [System.Text.UTF8Encoding]::new($false))
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json -ErrorAction Stop)
    }
    catch {
        return $null
    }
}

function Get-OpenPathAppControlChannel {
    <#
    .SYNOPSIS
        Chooses the AppLocker delivery channel for this PC and its reason code.
    .DESCRIPTION
        Group Policy wins when the AppLocker management commands are present and
        the Windows edition/build enforces local or GPO policy (or the build is
        unknown). The MDM WMI bridge is used when the commands are missing or
        the edition ignores GPO policy, the three AppLocker MDM classes exist,
        and appControlMdmChannelEnabled is on. The switch defaults on only on
        Windows Home without the AppLocker commands; the config key always
        overrides that default. Otherwise the channel is None.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [string]$OpenPathRoot = '',

        [AllowNull()]
        [object]$CommandsAvailable = $null,

        [AllowNull()]
        [object]$EditionState = $null,

        [AllowNull()]
        [object]$MdmClassesAvailable = $null,

        [AllowNull()]
        [object]$MdmChannelEnabled = $null
    )

    $resolvedConfig = Get-OpenPathAppControlChannelConfig -Config $Config -OpenPathRoot $OpenPathRoot
    $commands = if ($null -ne $CommandsAvailable) {
        [bool]$CommandsAvailable
    }
    else {
        [bool](Test-OpenPathAppLockerCommandsAvailable)
    }
    $state = [string]$EditionState
    if (-not $commands) {
        if ([string]::IsNullOrWhiteSpace($state)) { $state = 'unknown' }
    }
    elseif ([string]::IsNullOrWhiteSpace($state)) {
        if (Get-Command -Name 'Get-OpenPathAppLockerEditionPosture' -ErrorAction SilentlyContinue) {
            try { $state = [string](Get-OpenPathAppLockerEditionPosture).State } catch { $state = 'unknown' }
        }
        else {
            $state = 'unknown'
        }
    }
    $mdmClasses = if ($null -ne $MdmClassesAvailable) {
        [bool]$MdmClassesAvailable
    }
    else {
        [bool](Test-OpenPathMdmAppLockerClassesAvailable)
    }
    $mdmEnabled = if ($null -ne $MdmChannelEnabled) {
        [bool]$MdmChannelEnabled
    }
    else {
        [bool](Get-OpenPathAppControlMdmChannelEnabled -Config $resolvedConfig -CommandsAvailable $commands)
    }

    $channel = 'None'
    $reasonCode = ''
    if ($commands) {
        if ($state -ne 'not-enforced') {
            $channel = 'GroupPolicy'
        }
        elseif ($mdmClasses -and $mdmEnabled) {
            $channel = 'Mdm'
        }
        else {
            $channel = 'GroupPolicy'
            $reasonCode = 'appcontrol_edition_not_enforced'
        }
    }
    elseif ($mdmClasses -and $mdmEnabled) {
        $channel = 'Mdm'
    }
    else {
        $channel = 'None'
        $reasonCode = 'appcontrol_capability_unavailable'
    }

    return [PSCustomObject][ordered]@{
        Channel = $channel
        ReasonCode = $reasonCode
        CommandsAvailable = [bool]$commands
        EditionState = $state
        MdmClassesAvailable = [bool]$mdmClasses
        MdmChannelEnabled = [bool]$mdmEnabled
    }
}
