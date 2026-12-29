# AppControl classroom app grace: per-process 120 second grace ledger,
# path-free per-student status files, PID-verified forced close, and a reserve
# notice in sessions without the tray icon.
# Leaf helper dot-sourced by AppControl, the watchdog and the update runtime.

$graceLeafRoot = $PSScriptRoot
if (-not (Get-Command -Name 'ConvertTo-OpenPathAppIdentityKey' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'AppControl.Catalog.ps1')
}
if (-not (Get-Command -Name 'Get-OpenPathWhitelistSectionsFromFile' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'Common.Whitelist.Sections.ps1')
}
if (-not (Get-Command -Name 'Read-OpenPathStaleFailsafeState' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'EndpointPolicyState.ps1')
}
if (-not (Get-Command -Name 'Read-OpenPathAppControlClassroomState' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'AppControl.ClassroomState.ps1')
}
if (-not (Get-Command -Name 'Get-OpenPathAppControlIntent' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'AppControl.Posture.ps1')
}
if (-not (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'CapabilityStorage.ps1')
}
if (-not (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'AppControl.Channel.ps1')
}
if (-not (Get-Command -Name 'Get-OpenPathMdmAppLockerPolicyXml' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'AppControl.MdmChannel.ps1')
}

if (-not (Get-Command -Name 'Get-OpenPathLocalGroupMemberSids' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'LocalGroupMembers.ps1')
}
if (-not (Get-Command -Name 'Send-OpenPathSessionMessage' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'SessionProcess.ps1')
}
if (-not (Get-Command -Name 'Get-OpenPathBrandName' -ErrorAction SilentlyContinue)) {
    . (Join-Path $graceLeafRoot 'OpenPathConfig.Model.ps1')
}

function ConvertTo-OpenPathAppGraceUtc {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Value = $null,
        [AllowNull()][object]$Default = $null
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        if ($null -ne $Default) {
            return (ConvertTo-OpenPathAppGraceUtc -Value $Default)
        }
        return [DateTimeOffset]::UtcNow
    }
    if ($Value -is [DateTimeOffset]) {
        return $Value.ToUniversalTime()
    }
    if ($Value -is [DateTime]) {
        $dateValue = [DateTime]$Value
        if ($dateValue.Kind -eq [DateTimeKind]::Unspecified) {
            $dateValue = [DateTime]::SpecifyKind($dateValue, [DateTimeKind]::Utc)
        }
        return [DateTimeOffset]::new($dateValue.ToUniversalTime())
    }
    $text = [string]$Value
    try {
        return [DateTimeOffset]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture, ([System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)).ToUniversalTime()
    }
    catch {
        if ($null -ne $Default) {
            return (ConvertTo-OpenPathAppGraceUtc -Value $Default)
        }
        return [DateTimeOffset]::UtcNow
    }
}

function ConvertTo-OpenPathAppGraceCreationTicks {
    [CmdletBinding()]
    param([AllowNull()][object]$Value = $null)

    if ($null -eq $Value) {
        return [long]0
    }
    if ($Value -is [DateTimeOffset]) {
        return [long]$Value.UtcDateTime.Ticks
    }
    if ($Value -is [DateTime]) {
        $dateValue = [DateTime]$Value
        if ($dateValue.Kind -eq [DateTimeKind]::Unspecified) {
            $dateValue = [DateTime]::SpecifyKind($dateValue, [DateTimeKind]::Utc)
        }
        return [long]$dateValue.ToUniversalTime().Ticks
    }
    $numeric = [long]0
    if ([long]::TryParse([string]$Value, [ref]$numeric)) {
        return [long]$numeric
    }
    $text = [string]$Value
    try {
        $managementConverter = [type]'System.Management.ManagementDateTimeConverter'
        if ($null -ne $managementConverter) {
            $method = $managementConverter.GetMethod('ToDateTime', [type[]]@([string]))
            if ($null -ne $method) {
                $converted = [DateTime]$method.Invoke($null, [object[]]@($text))
                return (ConvertTo-OpenPathAppGraceCreationTicks -Value $converted)
            }
        }
    }
    catch { }
    if ($text -match '^(\d{14})\.(\d{3,6})([+-])(\d{3})$') {
        try {
            $base = [DateTime]::ParseExact($Matches[1], 'yyyyMMddHHmmss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)
            $offsetMinutes = [int]$Matches[4]
            if ($Matches[3] -eq '-') { $offsetMinutes = -$offsetMinutes }
            $utc = $base.AddMinutes(-$offsetMinutes)
            return [long]$utc.Ticks
        }
        catch { }
    }
    try {
        return (ConvertTo-OpenPathAppGraceCreationTicks -Value ([DateTime]::Parse($text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal)))
    }
    catch { }
    return [long]0
}

function Get-OpenPathAppGraceFileName {
    [CmdletBinding()]
    param([AllowNull()][string]$Path = '')

    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $normalized = ([string]$Path).Replace('\', '/').TrimEnd('/')
    $index = $normalized.LastIndexOf('/')
    if ($index -ge 0) {
        return $normalized.Substring($index + 1)
    }
    return $normalized
}

function Get-OpenPathAppGraceLedgerPath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    return (Join-Path (Join-Path $OpenPathRoot 'data') 'appcontrol-grace.json')
}

function Get-OpenPathAppGraceRootPath {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    if (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue) {
        return (Get-OpenPathCapabilityStoragePath -Name StudentAppGraceRoot -OpenPathRoot $OpenPathRoot)
    }
    return (Join-Path (Join-Path $OpenPathRoot 'student') 'grace')
}

function Set-OpenPathAppGraceLedgerAcl {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $runningOnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $runningOnWindows) { return }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm('O:SYG:BAD:P(A;;FA;;;SY)')
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Failed to restrict AppControl grace ledger ACL: $_" -Level WARN
        }
    }
}

function Get-OpenPathAppGraceDirectorySddl {
    # SYSTEM and Administrators only. Users get a non-inherited traverse right
    # (FILE_TRAVERSE | SYNCHRONIZE) so a student can open the own <SID>.json by
    # full path, but cannot list which SIDs have a file, and new files never
    # inherit Users read before Set-OpenPathStudentGraceFileAcl narrows them.
    return 'O:SYG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)(A;;0x100020;;;BU)'
}

function Set-OpenPathAppGraceDirectoryAcl {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    $runningOnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $runningOnWindows) { return }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm((Get-OpenPathAppGraceDirectorySddl))
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Failed to restrict AppControl grace directory ACL: $_" -Level WARN
        }
    }
}

function Get-OpenPathAppGraceContext {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $configPath = Join-Path (Join-Path $OpenPathRoot 'data') 'config.json'
    $configAvailable = $false
    $config = $null
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try {
            $rawConfig = [System.IO.File]::ReadAllText($configPath, [System.Text.UTF8Encoding]::new($false))
            if (-not [string]::IsNullOrWhiteSpace($rawConfig)) {
                $config = $rawConfig | ConvertFrom-Json -ErrorAction Stop
                $configAvailable = $null -ne $config
            }
        }
        catch {
            $config = $null
            $configAvailable = $false
        }
    }

    $whitelistPath = Join-Path (Join-Path $OpenPathRoot 'data') 'whitelist.txt'
    $sections = $null
    if (Get-Command -Name 'Get-OpenPathWhitelistSectionsFromFile' -ErrorAction SilentlyContinue) {
        try { $sections = Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath } catch { $sections = $null }
    }
    if ($null -eq $sections) {
        $isDisabled = $false
        try {
            if (Test-Path -LiteralPath $whitelistPath -PathType Leaf) {
                $rawWhitelist = [System.IO.File]::ReadAllText($whitelistPath, [System.Text.UTF8Encoding]::new($false))
                $isDisabled = @($rawWhitelist -split "\r?\n" | Where-Object { $_.Trim() -eq '#DESACTIVADO' }).Count -gt 0
            }
        }
        catch { $isDisabled = $false }
        $sections = [pscustomobject]@{ IsDisabled = $isDisabled }
    }
    $staleActive = $false
    $stalePath = Join-Path (Join-Path $OpenPathRoot 'data') 'stale-failsafe-state.json'
    if (Get-Command -Name 'Read-OpenPathStaleFailsafeState' -ErrorAction SilentlyContinue) {
        try {
            $staleState = Read-OpenPathStaleFailsafeState -Path $stalePath
            if ($staleState -and $staleState.PSObject.Properties['Active']) {
                $staleActive = [bool]$staleState.Active
            }
        }
        catch { $staleActive = $false }
    }
    else {
        $staleActive = [bool](Test-Path -LiteralPath $stalePath)
    }

    $desiredState = 'class'
    if (Get-Command -Name 'Resolve-OpenPathClassroomDesiredState' -ErrorAction SilentlyContinue) {
        $desiredState = [string](Resolve-OpenPathClassroomDesiredState -WhitelistSections $sections -StaleFailsafeActive $staleActive)
    }
    elseif (-not $staleActive -and $null -ne $sections -and $sections.PSObject.Properties['IsDisabled'] -and [bool]$sections.IsDisabled) {
        $desiredState = 'free'
    }

    $featureActive = $true
    $applications = @()
    $listHash = ''
    if ($configAvailable) {
        if (Get-Command -Name 'Get-OpenPathAppControlIntent' -ErrorAction SilentlyContinue) {
            try {
                $intent = Get-OpenPathAppControlIntent -Config $config -OpenPathRoot $OpenPathRoot
                $featureActive = [bool]$intent.ClassroomFeatureActive
                $applications = @($intent.ClassroomApplications)
                $listHash = [string]$intent.ClassroomListHash
            }
            catch {
                $featureActive = $false
            }
        }
        else {
            $profile = if ($config.PSObject.Properties['appControlProfile']) { [string]$config.appControlProfile } else { 'ManagedBrowserCompatibility' }
            $available = $false
            if ($config.PSObject.Properties['classroomAppControl'] -and $null -ne $config.classroomAppControl) {
                $classroom = $config.classroomAppControl
                if ($classroom -is [System.Collections.IDictionary]) {
                    if ($classroom.Contains('available')) { $available = [bool]$classroom['available'] }
                }
                elseif ($classroom.PSObject.Properties['available']) {
                    $available = [bool]$classroom.available
                }
                if ($classroom -is [System.Collections.IDictionary]) {
                    if ($classroom.Contains('approvedApplications')) { $applications = @($classroom['approvedApplications']) }
                }
                elseif ($classroom.PSObject.Properties['approvedApplications']) {
                    $applications = @($classroom.approvedApplications)
                }
            }
            $required = -not ($config.PSObject.Properties['enableNonAdminAppControl'] -and -not [bool]$config.enableNonAdminAppControl)
            $featureActive = [bool]($required -and $profile -eq 'ManagedBrowserCompatibility' -and $available)
        }
    }

    $normalizedApplications = @()
    foreach ($application in @($applications)) {
        if ($null -eq $application) { continue }
        $publisherName = if ($application.PSObject.Properties['publisherName']) { [string]$application.publisherName } else { '' }
        $productName = if ($application.PSObject.Properties['productName']) { [string]$application.productName } else { '' }
        $normalizedApplications += [pscustomobject][ordered]@{
            publisherName = $publisherName
            productName   = $productName
        }
    }
    if ([string]::IsNullOrEmpty($listHash) -and (Get-Command -Name 'Get-OpenPathClassroomApplicationListHash' -ErrorAction SilentlyContinue)) {
        $listHash = [string](Get-OpenPathClassroomApplicationListHash -Applications $normalizedApplications)
    }
    # The classroom state file is rewritten only on a free/class or list transition, so its
    # UpdatedAt identifies the current class period.
    $classroomPeriod = ''
    if (Get-Command -Name 'Read-OpenPathAppControlClassroomState' -ErrorAction SilentlyContinue) {
        try {
            $classroomState = Read-OpenPathAppControlClassroomState -OpenPathRoot $OpenPathRoot
            if ($null -ne $classroomState) { $classroomPeriod = [string]$classroomState.UpdatedAt }
        }
        catch { $classroomPeriod = '' }
    }
    $fingerprint = [string]$featureActive + '|' + $desiredState + '|' + $listHash + '|' + $classroomPeriod

    return [pscustomobject][ordered]@{
        ConfigAvailable   = [bool]$configAvailable
        FeatureActive     = [bool]$featureActive
        DesiredState      = [string]$desiredState
        ClassroomListHash = [string]$listHash
        ClassroomPeriod   = [string]$classroomPeriod
        Applications      = @($normalizedApplications)
        Fingerprint       = [string]$fingerprint
    }
}

function Reset-OpenPathAppGracePolicyCache {
    [CmdletBinding()]
    param()

    $script:OpenPathAppGracePolicyEvaluationCache = @{}
}

function Read-OpenPathAppGraceLedger {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $path = Get-OpenPathAppGraceLedgerPath -OpenPathRoot $OpenPathRoot
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $null
    }
    try {
        $raw = [System.IO.File]::ReadAllText($path, [System.Text.UTF8Encoding]::new($false))
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return $null
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed) {
            return $null
        }
        $entries = @()
        if ($parsed.PSObject.Properties['entries'] -and $null -ne $parsed.entries) {
            foreach ($entry in @($parsed.entries)) {
                if ($null -eq $entry) { continue }
                $processId = if ($entry.PSObject.Properties['processId']) { [int]$entry.processId } else { 0 }
                $creationTicks = if ($entry.PSObject.Properties['creationDateUtcTicks']) {
                    [long]$entry.creationDateUtcTicks
                }
                else { [long]0 }
                $deadlineValue = if ($entry.PSObject.Properties['deadlineUtc']) { $entry.deadlineUtc } else { '' }
                if ($deadlineValue -is [DateTimeOffset]) {
                    $deadlineText = ([DateTimeOffset]$deadlineValue).ToUniversalTime().ToString('o')
                }
                elseif ($deadlineValue -is [DateTime]) {
                    $deadlineText = (ConvertTo-OpenPathAppGraceUtc -Value $deadlineValue).ToString('o')
                }
                else {
                    $deadlineText = [string]$deadlineValue
                }
                $entries += [pscustomobject][ordered]@{
                    processId            = $processId
                    creationDateUtcTicks = $creationTicks
                    userSid              = if ($entry.PSObject.Properties['userSid']) { [string]$entry.userSid } else { '' }
                    imagePath            = if ($entry.PSObject.Properties['imagePath']) { [string]$entry.imagePath } else { '' }
                    publisherName        = if ($entry.PSObject.Properties['publisherName']) { [string]$entry.publisherName } else { '' }
                    productName          = if ($entry.PSObject.Properties['productName']) { [string]$entry.productName } else { '' }
                    requestable          = if ($entry.PSObject.Properties['requestable']) { [bool]$entry.requestable } else { $false }
                    deadlineUtc          = [string]$deadlineText
                }
            }
        }
        return [pscustomobject][ordered]@{
            schemaVersion     = if ($parsed.PSObject.Properties['schemaVersion']) { [int]$parsed.schemaVersion } else { 1 }
            desiredState      = if ($parsed.PSObject.Properties['desiredState']) { [string]$parsed.desiredState } else { 'class' }
            classroomListHash = if ($parsed.PSObject.Properties['classroomListHash']) { [string]$parsed.classroomListHash } else { '' }
            classroomPeriod   = if (-not $parsed.PSObject.Properties['classroomPeriod']) { '' } elseif ($parsed.classroomPeriod -is [DateTime]) { ([DateTime]$parsed.classroomPeriod).ToUniversalTime().ToString('o') } else { [string]$parsed.classroomPeriod }
            featureActive     = if ($parsed.PSObject.Properties['featureActive']) { [bool]$parsed.featureActive } else { $true }
            updatedAt         = if ($parsed.PSObject.Properties['updatedAt']) { [string]$parsed.updatedAt } else { '' }
            entries           = @($entries)
        }
    }
    catch {
        return $null
    }
}

function Get-OpenPathAppGraceDisplayName {
    <#
    .SYNOPSIS
    Returns the executable's file description ("Visual Studio Code"), or '' when unreadable.
    #>
    [CmdletBinding()]
    param([AllowEmptyString()][string]$Path = '')

    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return '' }
        $description = [string][System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path).FileDescription
        if ([string]::IsNullOrWhiteSpace($description)) { return '' }
        return $description.Trim()
    }
    catch {
        return ''
    }
}

function Get-OpenPathAppGraceProgramGroups {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyCollection()][object[]]$Entries = @())

    # The student sees programs, not processes: VS Code alone runs ~9 Code.exe. One entry per
    # signed product (or per file name when unsigned), with the earliest deadline.
    $sids = @()
    $bySid = @{}
    $descriptions = @{}
    foreach ($entry in @($Entries)) {
        if ($null -eq $entry) { continue }
        $sid = [string]$entry.userSid
        if ([string]::IsNullOrWhiteSpace($sid)) { continue }
        if (-not $bySid.ContainsKey($sid)) {
            $bySid[$sid] = [ordered]@{}
            $sids += $sid
        }
        $imagePath = [string]$entry.imagePath
        $imageName = Get-OpenPathAppGraceFileName -Path $imagePath
        $programKey = if ([string]$entry.productName) {
            ('product|' + [string]$entry.publisherName + '|' + [string]$entry.productName).ToUpperInvariant()
        }
        else {
            ('image|' + $imageName).ToUpperInvariant()
        }
        $programs = $bySid[$sid]
        if ($programs.Contains($programKey)) {
            $current = $programs[$programKey]
            $currentDeadline = ConvertTo-OpenPathAppGraceUtc -Value $current.deadlineUtc
            $entryDeadline = ConvertTo-OpenPathAppGraceUtc -Value $entry.deadlineUtc -Default $currentDeadline
            if ($entryDeadline -lt $currentDeadline) { $current.deadlineUtc = [string]$entry.deadlineUtc }
            if ([bool]$entry.requestable) { $current.requestable = $true }
            continue
        }
        $displayName = ''
        if ($entry.PSObject.Properties['displayName'] -and [string]$entry.displayName) {
            $displayName = [string]$entry.displayName
        }
        else {
            if (-not $descriptions.ContainsKey($imagePath)) {
                $descriptions[$imagePath] = [string](Get-OpenPathAppGraceDisplayName -Path $imagePath)
            }
            $displayName = [string]$descriptions[$imagePath]
        }
        if (-not $displayName) { $displayName = if ([string]$entry.productName) { [string]$entry.productName } else { $imageName } }
        $programs[$programKey] = [pscustomobject][ordered]@{
            displayName   = [string]$displayName
            imageName     = [string]$imageName
            productName   = [string]$entry.productName
            publisherName = [string]$entry.publisherName
            requestable   = [bool]$entry.requestable
            deadlineUtc   = [string]$entry.deadlineUtc
        }
    }
    return [pscustomobject][ordered]@{
        Sids  = @($sids)
        BySid = $bySid
    }
}

function Write-OpenPathAppGraceUserFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][AllowEmptyCollection()][object[]]$Entries = @()
    )

    $graceRoot = Get-OpenPathAppGraceRootPath -OpenPathRoot $OpenPathRoot
    if (-not (Test-Path -LiteralPath $graceRoot)) {
        New-Item -ItemType Directory -Path $graceRoot -Force | Out-Null
    }
    Set-OpenPathAppGraceDirectoryAcl -Path $graceRoot

    $groups = Get-OpenPathAppGraceProgramGroups -Entries @($Entries)
    $sids = @($groups.Sids)
    $bySid = $groups.BySid

    foreach ($sid in @($sids)) {
        $sidPath = Join-Path $graceRoot ($sid + '.json')
        $state = [pscustomobject][ordered]@{
            schemaVersion = 1
            entries       = @($bySid[$sid].Values)
        }
        $json = $state | ConvertTo-Json -Depth 10
        $temporary = $sidPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $temporary -Destination $sidPath -Force -ErrorAction Stop
        }
        finally {
            Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        }
        if (Get-Command -Name 'Set-OpenPathStudentGraceFileAcl' -ErrorAction SilentlyContinue) {
            try { Set-OpenPathStudentGraceFileAcl -Path $sidPath -UserSid $sid } catch {
                if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "Failed to set grace file ACL for ${sid}: $_" -Level WARN
                }
            }
        }
    }

    if (Test-Path -LiteralPath $graceRoot -PathType Container) {
        foreach ($existing in @(Get-ChildItem -LiteralPath $graceRoot -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            $baseName = [System.IO.Path]::GetFileNameWithoutExtension($existing.Name)
            if (@($sids) -notcontains $baseName) {
                Remove-Item -LiteralPath $existing.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Write-OpenPathAppGraceLedger {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][object]$Ledger
    )

    $path = Get-OpenPathAppGraceLedgerPath -OpenPathRoot $OpenPathRoot
    $dataDir = Split-Path -Path $path -Parent
    if ($dataDir -and -not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }
    $entries = @()
    foreach ($entry in @($Ledger.entries)) {
        if ($null -eq $entry) { continue }
        $entries += [pscustomobject][ordered]@{
            processId            = [int]$entry.processId
            creationDateUtcTicks = [long]$entry.creationDateUtcTicks
            userSid              = [string]$entry.userSid
            imagePath            = [string]$entry.imagePath
            publisherName        = [string]$entry.publisherName
            productName          = [string]$entry.productName
            requestable          = [bool]$entry.requestable
            deadlineUtc          = [string]$entry.deadlineUtc
        }
    }
    $state = [pscustomobject][ordered]@{
        schemaVersion     = 1
        desiredState      = [string]$Ledger.desiredState
        classroomListHash = [string]$Ledger.classroomListHash
        classroomPeriod   = if ($Ledger.PSObject.Properties['classroomPeriod']) { [string]$Ledger.classroomPeriod } else { '' }
        featureActive     = [bool]$Ledger.featureActive
        updatedAt         = [string]$Ledger.updatedAt
        entries           = @($entries)
    }
    $json = $state | ConvertTo-Json -Depth 12
    $temporary = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporary -Destination $path -Force -ErrorAction Stop
    }
    finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
    Set-OpenPathAppGraceLedgerAcl -Path $path
    Write-OpenPathAppGraceUserFiles -OpenPathRoot $OpenPathRoot -Entries @($entries)
    return $state
}

function Clear-OpenPathAppGraceState {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $removedPaths = [System.Collections.Generic.List[string]]::new()
    $ledgerPath = Get-OpenPathAppGraceLedgerPath -OpenPathRoot $OpenPathRoot
    if (Test-Path -LiteralPath $ledgerPath) {
        Remove-Item -LiteralPath $ledgerPath -Force -ErrorAction SilentlyContinue
        $removedPaths.Add($ledgerPath)
    }
    $graceRoot = Get-OpenPathAppGraceRootPath -OpenPathRoot $OpenPathRoot
    if (Test-Path -LiteralPath $graceRoot) {
        Remove-Item -LiteralPath $graceRoot -Recurse -Force -ErrorAction SilentlyContinue
        $removedPaths.Add($graceRoot)
    }
    return [string[]]@($removedPaths.ToArray())
}

function Test-OpenPathAppGraceLedgerNonEmpty {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $ledger = Read-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot
    if ($null -eq $ledger) { return $false }
    return [bool](@($ledger.entries).Count -gt 0)
}

function Get-OpenPathAppGraceNextDeadlineUtc {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $ledger = Read-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot
    if ($null -eq $ledger -or @($ledger.entries).Count -eq 0) { return $null }
    $earliest = $null
    foreach ($entry in @($ledger.entries)) {
        $deadline = ConvertTo-OpenPathAppGraceUtc -Value ([string]$entry.deadlineUtc)
        if ($null -eq $earliest -or $deadline -lt $earliest) {
            $earliest = $deadline
        }
    }
    return $earliest
}

function Set-OpenPathAppGraceTrigger {
    [CmdletBinding()]
    param(
        [AllowNull()][object]$NextDeadlineUtc = $null,
        [switch]$Disable,
        [AllowNull()][object]$NowUtc = $null
    )

    $taskName = 'OpenPath-AppGrace'
    if (Get-Command -Name 'Get-OpenPathScheduledTaskSpec' -ErrorAction SilentlyContinue) {
        try {
            $spec = Get-OpenPathScheduledTaskSpec -TaskType AppGrace
            if ($spec -and $spec.PSObject.Properties['Name'] -and [string]$spec.Name) {
                $taskName = [string]$spec.Name
            }
        }
        catch { }
    }
    $now = if ($null -eq $NowUtc) { [DateTimeOffset]::UtcNow } else { ConvertTo-OpenPathAppGraceUtc -Value $NowUtc }
    $at = $now.UtcDateTime.AddYears(10)
    if (-not $Disable -and $null -ne $NextDeadlineUtc) {
        $requestedAt = (ConvertTo-OpenPathAppGraceUtc -Value $NextDeadlineUtc).UtcDateTime
        $earliestAt = $now.UtcDateTime.AddSeconds(10)
        if ($requestedAt -lt $earliestAt) {
            $at = $earliestAt
        }
        else {
            $at = $requestedAt
        }
    }
    $trigger = New-ScheduledTaskTrigger -Once -At $at
    if ($Disable) {
        if ($trigger -is [System.Collections.IDictionary]) {
            $trigger['Enabled'] = $false
        }
        elseif ($trigger.PSObject.Properties['Enabled']) {
            $trigger.Enabled = $false
        }
        else {
            $trigger | Add-Member -MemberType NoteProperty -Name Enabled -Value $false -Force
        }
    }
    Set-ScheduledTask -TaskName $taskName -Trigger $trigger | Out-Null
}

function Update-OpenPathAppGraceTriggerFromLedger {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $nextDeadline = Get-OpenPathAppGraceNextDeadlineUtc -OpenPathRoot $OpenPathRoot
    if ($null -eq $nextDeadline) {
        Set-OpenPathAppGraceTrigger -Disable
        return $null
    }
    Set-OpenPathAppGraceTrigger -NextDeadlineUtc $nextDeadline
    return $nextDeadline
}

function Get-OpenPathAppGraceMemberSids {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$GroupSid,
        [string]$FallbackName = ''
    )

    $result = [System.Collections.Generic.List[string]]::new()
    $addMembers = {
        param($Members)
        foreach ($member in @($Members)) {
            if ($null -eq $member) { continue }
            $sidValue = ''
            if ($member -is [string]) {
                $sidValue = $member
            }
            elseif ($member.PSObject.Properties['SID'] -and $null -ne $member.SID) {
                if ($member.SID -is [string]) { $sidValue = $member.SID }
                elseif ($member.SID.PSObject.Properties['Value']) { $sidValue = [string]$member.SID.Value }
                else { $sidValue = [string]$member.SID }
            }
            elseif ($member.PSObject.Properties['Sid']) {
                $sidValue = [string]$member.Sid
            }
            if (-not [string]::IsNullOrWhiteSpace($sidValue) -and -not $result.Contains($sidValue)) {
                [void]$result.Add($sidValue)
            }
        }
    }

    if (Get-Command -Name 'Get-LocalGroupMember' -ErrorAction SilentlyContinue) {
        try {
            $direct = @(Get-LocalGroupMember -SID $GroupSid -ErrorAction Stop)
            if ($direct.Count -gt 0) {
                & $addMembers $direct
                return [string[]]@($result.ToArray())
            }
        }
        catch { }
    }

    $groupMembers = @()
    if (Get-Command -Name 'Get-LocalGroup' -ErrorAction SilentlyContinue) {
        $group = $null
        try { $group = Get-LocalGroup -SID $GroupSid -ErrorAction Stop } catch { $group = $null }
        if ($null -eq $group -and -not [string]::IsNullOrWhiteSpace($FallbackName)) {
            try { $group = Get-LocalGroup -Name $FallbackName -ErrorAction Stop } catch { $group = $null }
        }
        if ($null -ne $group -and (Get-Command -Name 'Get-LocalGroupMember' -ErrorAction SilentlyContinue)) {
            $groupName = if ($group.PSObject.Properties['Name']) { [string]$group.Name } else { $FallbackName }
            if (-not [string]::IsNullOrWhiteSpace($groupName)) {
                try { $groupMembers = @(Get-OpenPathLocalGroupMemberSids -GroupName $groupName) } catch { $groupMembers = @() }
            }
        }
    }
    & $addMembers $groupMembers
    return [string[]]@($result.ToArray())
}

function Get-OpenPathAppGraceProcessOwnerSid {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Process)

    $ownerSid = ''
    try {
        if ($Process.PSObject.Methods.Name -contains 'GetOwnerSid') {
            $owner = $Process.GetOwnerSid()
            if ($owner) {
                if ($owner -is [string]) { $ownerSid = $owner }
                elseif ($owner.PSObject.Properties['Sid']) { $ownerSid = [string]$owner.Sid }
                elseif ($owner.PSObject.Properties['UserSid']) { $ownerSid = [string]$owner.UserSid }
            }
        }
    }
    catch { }
    if ([string]::IsNullOrWhiteSpace($ownerSid) -and (Get-Command -Name 'Invoke-CimMethod' -ErrorAction SilentlyContinue)) {
        try {
            $owner = Invoke-CimMethod -InputObject $Process -MethodName GetOwnerSid -ErrorAction Stop
            if ($owner) {
                if ($owner -is [string]) { $ownerSid = $owner }
                elseif ($owner.PSObject.Properties['Sid']) { $ownerSid = [string]$owner.Sid }
                elseif ($owner.PSObject.Properties['UserSid']) { $ownerSid = [string]$owner.UserSid }
            }
        }
        catch { }
    }
    if ([string]::IsNullOrWhiteSpace($ownerSid) -and $Process.PSObject.Properties['UserSid']) {
        $ownerSid = [string]$Process.UserSid
    }
    return [string]$ownerSid
}

function ConvertTo-OpenPathAppGraceProcessRecord {
    [CmdletBinding()]
    param([AllowNull()][object]$Process = $null)

    if ($null -eq $Process) { return $null }
    $processId = if ($Process.PSObject.Properties['ProcessId']) { [int]$Process.ProcessId } else { 0 }
    if ($processId -le 0) { return $null }
    $ownerSid = Get-OpenPathAppGraceProcessOwnerSid -Process $Process
    $creationValue = $null
    if ($Process.PSObject.Properties['CreationDateUtcTicks']) {
        $creationValue = $Process.CreationDateUtcTicks
    }
    elseif ($Process.PSObject.Properties['CreationDate']) {
        $creationValue = $Process.CreationDate
    }
    $executablePath = ''
    if ($Process.PSObject.Properties['ExecutablePath'] -and [string]$Process.ExecutablePath) {
        $executablePath = [string]$Process.ExecutablePath
    }
    elseif ($Process.PSObject.Properties['Path'] -and [string]$Process.Path) {
        $executablePath = [string]$Process.Path
    }
    $sessionId = if ($Process.PSObject.Properties['SessionId']) { [int]$Process.SessionId } else { 0 }
    return [pscustomobject][ordered]@{
        ProcessId            = $processId
        CreationDateUtcTicks = [long](ConvertTo-OpenPathAppGraceCreationTicks -Value $creationValue)
        UserSid              = [string]$ownerSid
        ExecutablePath       = $executablePath
        SessionId            = $sessionId
    }
}

function Get-OpenPathProcessOwnershipSnapshot {
    [CmdletBinding()]
    param()

    $processes = @()
    if (Get-Command -Name 'Get-CimInstance' -ErrorAction SilentlyContinue) {
        try { $processes = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop) } catch { $processes = @() }
    }
    $snapshot = [System.Collections.Generic.List[object]]::new()
    foreach ($process in $processes) {
        $record = ConvertTo-OpenPathAppGraceProcessRecord -Process $process
        if ($null -eq $record -or [string]::IsNullOrWhiteSpace([string]$record.UserSid)) { continue }
        $snapshot.Add($record)
    }
    return @($snapshot.ToArray() | Sort-Object ProcessId)
}

function Get-OpenPathAppGraceProcessById {
    <#
    .SYNOPSIS
    Reads one process from CIM and reports found, missing or a read error.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][int]$ProcessId)

    $result = [pscustomobject][ordered]@{
        Outcome = 'error'
        Process = $null
    }
    if (-not (Get-Command -Name 'Get-CimInstance' -ErrorAction SilentlyContinue)) {
        return $result
    }
    try {
        $cimProcess = Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop
    }
    catch {
        return $result
    }
    $items = @($cimProcess | Where-Object { $null -ne $_ })
    if ($items.Count -eq 0) {
        $result.Outcome = 'missing'
        return $result
    }
    $record = ConvertTo-OpenPathAppGraceProcessRecord -Process $items[0]
    if ($null -eq $record) {
        return $result
    }
    $result.Outcome = 'found'
    $result.Process = $record
    return $result
}

function Get-OpenPathRestrictedProcessSnapshot {
    <#
    .SYNOPSIS
    Returns student processes owned by members of OpenPath-Restricted but not Administrators.
    #>
    [CmdletBinding()]
    param()

    $restrictedGroupSid = ''
    if (Get-Command -Name 'Get-OpenPathRestrictedGroupSid' -ErrorAction SilentlyContinue) {
        try { $restrictedGroupSid = [string](Get-OpenPathRestrictedGroupSid) } catch { $restrictedGroupSid = '' }
    }
    if ([string]::IsNullOrWhiteSpace($restrictedGroupSid)) {
        return @()
    }
    $restrictedMembers = @(Get-OpenPathAppGraceMemberSids -GroupSid $restrictedGroupSid -FallbackName 'OpenPath-Restricted')
    $adminMembers = @(Get-OpenPathAppGraceMemberSids -GroupSid 'S-1-5-32-544' -FallbackName 'Administrators')
    if ($restrictedMembers.Count -eq 0) {
        return @()
    }
    $snapshot = [System.Collections.Generic.List[object]]::new()
    foreach ($process in @(Get-OpenPathProcessOwnershipSnapshot)) {
        if ($null -eq $process) { continue }
        $ownerSid = [string]$process.UserSid
        $isRestricted = @($restrictedMembers | Where-Object { $_ -ieq $ownerSid }).Count -gt 0
        if (-not $isRestricted) { continue }
        $isAdmin = @($adminMembers | Where-Object { $_ -ieq $ownerSid }).Count -gt 0
        if ($isAdmin) { continue }
        $snapshot.Add($process)
    }
    return @($snapshot.ToArray() | Sort-Object ProcessId)
}

function ConvertFrom-OpenPathAppGraceFqbnString {
    [CmdletBinding()]
    param([AllowNull()][string]$Value = '')

    $result = [pscustomobject][ordered]@{
        publisherName = ''
        productName   = ''
        binaryName    = ''
        version       = ''
        unsigned      = $false
    }
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $result
    }
    $trimmed = $Value.Trim()
    if ($trimmed -eq '-') {
        $result.publisherName = '-'
        $result.unsigned = $true
        return $result
    }
    if ($trimmed -match '\|') {
        $parts = @($trimmed -split '\|')
        if ($parts.Count -ge 5) {
            $result.version = [string]$parts[$parts.Count - 1]
            $result.binaryName = [string]$parts[$parts.Count - 2]
            $result.productName = [string]$parts[$parts.Count - 3]
            $result.publisherName = (@($parts[0..($parts.Count - 5)]) -join '|')
            return $result
        }
        if ($parts.Count -eq 4) {
            $result.version = [string]$parts[0]
            $result.binaryName = [string]$parts[1]
            $result.productName = [string]$parts[2]
            $result.publisherName = [string]$parts[3]
            return $result
        }
    }
    $result.publisherName = $trimmed
    return $result
}

function Get-OpenPathAppGraceFileVersionInfo {
    [CmdletBinding()]
    param([AllowNull()][string]$Path = '')

    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        if (Get-Command -Name 'Get-Item' -ErrorAction SilentlyContinue) {
            $item = Get-Item -LiteralPath $Path -ErrorAction Stop
            if ($null -ne $item -and $item.PSObject.Properties['VersionInfo'] -and $null -ne $item.VersionInfo) {
                return $item.VersionInfo
            }
        }
    }
    catch { }
    try {
        return [System.Diagnostics.FileVersionInfo]::GetVersionInfo($Path)
    }
    catch {
        return $null
    }
}

function ConvertTo-OpenPathAppGracePublisherName {
    param([AllowNull()][AllowEmptyString()][string]$Subject = '')

    $text = ([string]$Subject).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return '' }
    $segments = [System.Collections.Generic.List[string]]::new()
    $current = [System.Text.StringBuilder]::new()
    $inQuotes = $false
    for ($index = 0; $index -lt $text.Length; $index++) {
        $character = $text[$index]
        if ($character -eq '"' -and ($index -eq 0 -or $text[$index - 1] -ne '\')) {
            $inQuotes = -not $inQuotes
            [void]$current.Append($character)
            continue
        }
        if ($character -eq ',' -and -not $inQuotes) {
            $segments.Add($current.ToString().Trim())
            [void]$current.Clear()
            continue
        }
        [void]$current.Append($character)
    }
    $segments.Add($current.ToString().Trim())
    $kept = @($segments | Where-Object { $_ -and $_ -notmatch '^CN=' })
    if ($kept.Count -eq 0) { return $text }
    return ($kept -join ', ')
}

function Get-OpenPathAppGraceFileIdentity {
    [CmdletBinding()]
    param([AllowNull()][string]$Path = '')

    $publisherName = ''
    $productName = ''
    $imageName = Get-OpenPathAppGraceFileName -Path $Path
    $displayName = ''
    $versionInfo = $null
    if (-not [string]::IsNullOrWhiteSpace($Path)) {
        $versionInfo = Get-OpenPathAppGraceFileVersionInfo -Path $Path
        if ($versionInfo) {
            if ($versionInfo.PSObject.Properties['FileDescription'] -and $versionInfo.FileDescription) {
                $displayName = [string]$versionInfo.FileDescription
            }
            if ($versionInfo.PSObject.Properties['ProductName'] -and $versionInfo.ProductName) {
                $productName = ([string]$versionInfo.ProductName).Trim()
            }
        }
    }
    $appLockerInfo = $null
    if (-not [string]::IsNullOrWhiteSpace($Path) -and (Get-Command -Name 'Get-AppLockerFileInformation' -ErrorAction SilentlyContinue)) {
        try {
            $info = @(Get-AppLockerFileInformation -Path $Path -ErrorAction Stop)
            if ($info.Count -gt 0) {
                $appLockerInfo = $info[0]
            }
        }
        catch { $appLockerInfo = $null }
    }
    if ($null -ne $appLockerInfo) {
        $publisherSource = $null
        if ($appLockerInfo.PSObject.Properties['Publisher']) {
            $publisherSource = $appLockerInfo.Publisher
        }
        else {
            $publisherSource = $appLockerInfo
        }
        if ($publisherSource -is [string]) {
            $parsed = ConvertFrom-OpenPathAppGraceFqbnString -Value $publisherSource
            $publisherName = [string]$parsed.publisherName
            $productName = [string]$parsed.productName
        }
        elseif ($null -ne $publisherSource) {
            if ($publisherSource.PSObject.Properties['PublisherName']) {
                $publisherName = [string]$publisherSource.PublisherName
            }
            if ($publisherSource.PSObject.Properties['ProductName']) {
                $productName = [string]$publisherSource.ProductName
            }
        }
        if ($publisherName -eq '-' -or ($publisherName -match '^\s*-\s*$')) {
            $publisherName = '-'
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($Path) -and (Get-Command -Name 'Get-AuthenticodeSignature' -ErrorAction SilentlyContinue)) {
        try {
            $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
            $signatureStatus = if ($signature -and $signature.PSObject.Properties['Status']) { [string]$signature.Status } else { '' }
            if ($signatureStatus -in @('NotSigned', 'HashMismatch', 'NotTrusted', 'Invalid')) {
                $publisherName = '-'
            }
            elseif ($signature -and $signature.PSObject.Properties['SignerCertificate'] -and $null -ne $signature.SignerCertificate) {
                $subject = if ($signature.SignerCertificate.PSObject.Properties['Subject']) { [string]$signature.SignerCertificate.Subject } else { '' }
                $publisherName = ConvertTo-OpenPathAppGracePublisherName -Subject $subject
                if ([string]::IsNullOrWhiteSpace($publisherName)) {
                    $publisherName = '-'
                }
            }
            else {
                $publisherName = '-'
            }
        }
        catch {
            $publisherName = '-'
        }
    }
    if ([string]::IsNullOrWhiteSpace($productName)) {
        $productName = ''
    }
    if ([string]::IsNullOrWhiteSpace($displayName)) {
        $displayName = if ($productName) { $productName } else { $imageName }
    }
    $requestable = $false
    if (-not [string]::IsNullOrWhiteSpace($publisherName) -and
        $publisherName -ne '-' -and
        -not [string]::IsNullOrWhiteSpace($productName)) {
        $neverApprovable = $false
        if (Get-Command -Name 'Test-OpenPathNeverApprovableProduct' -ErrorAction SilentlyContinue) {
            try { $neverApprovable = [bool](Test-OpenPathNeverApprovableProduct -ProductName $productName) } catch { $neverApprovable = $false }
        }
        $requestable = -not $neverApprovable
    }
    return [pscustomobject][ordered]@{
        publisherName = [string]$publisherName
        productName   = [string]$productName
        displayName   = [string]$displayName
        imageName     = [string]$imageName
        requestable   = [bool]$requestable
    }
}

function Get-OpenPathAppEffectivePolicyXml {
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        if ($script:OpenPathRoot) { $OpenPathRoot = [string]$script:OpenPathRoot }
        else { $OpenPathRoot = 'C:\OpenPath' }
    }
    $config = $null
    $configPath = if ($OpenPathRoot -match '^[A-Za-z]:' -or $OpenPathRoot -match '^[\\/]{2}') {
        $OpenPathRoot.TrimEnd('\', '/') + '\data\config.json'
    }
    else {
        Join-Path (Join-Path $OpenPathRoot 'data') 'config.json'
    }
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try {
            $raw = [System.IO.File]::ReadAllText($configPath, [System.Text.UTF8Encoding]::new($false))
            if (-not [string]::IsNullOrWhiteSpace($raw)) { $config = $raw | ConvertFrom-Json -ErrorAction Stop }
        }
        catch { $config = $null }
    }
    $channel = 'GroupPolicy'
    if (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue) {
        try { $channel = [string](Get-OpenPathAppControlChannel -Config $config -OpenPathRoot $OpenPathRoot).Channel } catch { $channel = 'GroupPolicy' }
    }
    if ($channel -eq 'Mdm') {
        try {
            if (Get-Command -Name 'Get-OpenPathMdmAppLockerPolicyXml' -ErrorAction SilentlyContinue) {
                $policy = [string](Get-OpenPathMdmAppLockerPolicyXml)
                if (-not [string]::IsNullOrWhiteSpace($policy)) {
                    return $policy
                }
            }
        }
        catch { }
        return '<AppLockerPolicy Version="1" />'
    }
    if (Get-Command -Name 'Get-AppLockerPolicy' -ErrorAction SilentlyContinue) {
        try {
            $policy = [string](Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop)
            if (-not [string]::IsNullOrWhiteSpace($policy)) {
                return $policy
            }
        }
        catch { }
    }
    return '<AppLockerPolicy Version="1" />'
}

function Test-OpenPathProcessAllowedByEffectivePolicy {
    <#
    .SYNOPSIS
    Evaluates one executable path for one SID against an AppLocker policy XML using Test-AppLockerPolicy.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$ExecutablePath,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$UserSid,
        [Parameter(Mandatory = $true)][string]$PolicyXml
    )

    if ([string]::IsNullOrWhiteSpace($ExecutablePath) -or [string]::IsNullOrWhiteSpace($UserSid)) {
        return $false
    }
    if (-not (Get-Command -Name 'Test-AppLockerPolicy' -ErrorAction SilentlyContinue)) {
        return $true
    }
    if ($null -eq $script:OpenPathAppGracePolicyEvaluationCache) {
        $script:OpenPathAppGracePolicyEvaluationCache = @{}
    }
    $hashAlgorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $policyBytes = [System.Text.Encoding]::UTF8.GetBytes([string]$PolicyXml)
        $policyHash = ([System.BitConverter]::ToString($hashAlgorithm.ComputeHash($policyBytes))).Replace('-', '')
    }
    finally {
        $hashAlgorithm.Dispose()
    }
    $cacheKey = $policyHash + '|' + ([string]$ExecutablePath).ToLowerInvariant() + '|' + ([string]$UserSid).ToUpperInvariant()
    if ($script:OpenPathAppGracePolicyEvaluationCache.ContainsKey($cacheKey)) {
        return [bool]$script:OpenPathAppGracePolicyEvaluationCache[$cacheKey]
    }

    $tempPath = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-applocker-grace-' + [guid]::NewGuid().ToString('N') + '.xml')
    $allowed = $false
    try {
        $xmlText = if ([string]::IsNullOrWhiteSpace($PolicyXml)) { '<AppLockerPolicy Version="1" />' } else { [string]$PolicyXml }
        [System.IO.File]::WriteAllText($tempPath, $xmlText, [System.Text.UTF8Encoding]::new($false))
        $decisions = @(Test-AppLockerPolicy -XmlPolicy $tempPath -Path $ExecutablePath -User $UserSid -ErrorAction Stop)
        if ($decisions.Count -gt 0) {
            $decision = $decisions[0]
            $observed = ''
            if ($decision.PSObject.Properties['PolicyDecision']) {
                $observed = [string]$decision.PolicyDecision
            }
            elseif ($decision.PSObject.Properties['Decision']) {
                $observed = [string]$decision.Decision
            }
            $allowed = ($observed -eq 'Allowed')
        }
    }
    catch {
        $allowed = $false
    }
    finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
    $script:OpenPathAppGracePolicyEvaluationCache[$cacheKey] = [bool]$allowed
    return [bool]$allowed
}

function Test-OpenPathAppGracePolicyDecidesExecutables {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$PolicyXml = '')

    try {
        if ([string]::IsNullOrWhiteSpace($PolicyXml)) { return $false }
        $document = New-Object System.Xml.XmlDocument
        $document.XmlResolver = $null
        $document.LoadXml([string]$PolicyXml)
        $root = $document.DocumentElement
        if ($null -eq $root -or $root.LocalName -ne 'AppLockerPolicy') { return $false }
        if (-not (Get-Command -Name 'Test-OpenPathMdmRuleCollectionActive' -ErrorAction SilentlyContinue)) {
            return $false
        }
        foreach ($node in @($root.ChildNodes)) {
            if ($null -eq $node -or $node.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
            if ($node.LocalName -ne 'RuleCollection') { continue }
            if ([string]$node.GetAttribute('Type') -ne 'Exe') { continue }
            if (Test-OpenPathMdmRuleCollectionActive -Collection $node) { return $true }
        }
        return $false
    }
    catch {
        return $false
    }
}

function ConvertTo-OpenPathAppGraceNoticeName {
    [CmdletBinding()]
    param([AllowNull()][AllowEmptyString()][string]$Name = '')

    $text = ([regex]::Replace([string]$Name, '\s+', ' ')).Trim()
    if ($text.Length -gt 60) {
        $length = 60
        if ([char]::IsHighSurrogate($text[$length - 1])) {
            $length--
        }
        $text = $text.Substring(0, $length).TrimEnd()
    }
    return $text
}

function Get-OpenPathAppGraceClosingNotice {
    # Text for the student. Escaped, because this file is ASCII. The escapes are
    # removed before the names are inserted: a name may contain backslashes or braces.
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][string[]]$Names = @(),
        [string]$Language = [System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName
    )

    $templates = @{
        'es' = 'Guarda tu trabajo. Dentro de 2 minutos se cerrar\u00e1n estas aplicaciones, que no est\u00e1n permitidas en clase: {list}.'
        'en' = 'Save your work. In 2 minutes these apps will close because they are not allowed during class: {list}.'
    }
    $languageKey = if ($Language -eq 'es') { 'es' } else { 'en' }
    $template = [regex]::Unescape([string]$templates[$languageKey])

    $cleaned = @()
    foreach ($name in @($Names)) {
        if ($null -eq $name) { continue }
        $cleanName = ConvertTo-OpenPathAppGraceNoticeName -Name ([string]$name)
        if ([string]::IsNullOrWhiteSpace($cleanName)) { continue }
        $cleaned += $cleanName
    }
    $shown = @($cleaned | Select-Object -First 5)
    if ($cleaned.Count -gt 5) {
        $remaining = $cleaned.Count - 5
        if ($languageKey -eq 'es') {
            $more = ' y ' + $remaining + ' m' + [char]0xE1 + 's'
        }
        else {
            $more = ' and ' + $remaining + ' more'
        }
        $list = ($shown -join ', ') + $more
    }
    else {
        $list = $shown -join ', '
    }
    return $template.Replace('{list}', $list)
}

function Test-OpenPathAppGraceTrayRunning {
    [CmdletBinding()]
    param(
        [AllowNull()][AllowEmptyCollection()][object[]]$Snapshot = @(),
        [AllowNull()][string]$UserSid = '',
        [int]$SessionId = 0,
        [AllowNull()][string]$OpenPathRoot = ''
    )

    if ($SessionId -le 0) { return $false }
    if ([string]::IsNullOrWhiteSpace($UserSid)) { return $false }
    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) { return $false }
    $trayDirectory = ([string]$OpenPathRoot).Replace('\', '/').TrimEnd('/') + '/tray'
    foreach ($process in @($Snapshot)) {
        if ($null -eq $process) { continue }
        if ([int]$process.SessionId -ne $SessionId) { continue }
        if (-not ([string]$process.UserSid).Equals([string]$UserSid, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $path = ([string]$process.ExecutablePath).Replace('\', '/')
        if ([string]::IsNullOrWhiteSpace($path)) { continue }
        $separator = $path.LastIndexOf('/')
        if ($separator -lt 0) { continue }
        $directory = $path.Substring(0, $separator)
        if (-not $directory.Equals($trayDirectory, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
        $name = $path.Substring($separator + 1)
        if ($name -match '^OpenPath-Tray-[0-9A-Fa-f]{8}\.exe$') { return $true }
    }
    return $false
}

function Send-OpenPathAppGraceClosingNotices {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][AllowEmptyCollection()][object[]]$Snapshot = @(),
        [AllowNull()][AllowEmptyCollection()][object[]]$NewEntries = @(),
        [int]$GraceSeconds = 120
    )

    if (@($NewEntries).Count -eq 0) { return }
    $brandName = 'OpenPath'
    $configPath = Join-Path (Join-Path $OpenPathRoot 'data') 'config.json'
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try {
            $rawConfig = [System.IO.File]::ReadAllText($configPath, [System.Text.UTF8Encoding]::new($false))
            if (-not [string]::IsNullOrWhiteSpace($rawConfig)) {
                $graceConfig = $rawConfig | ConvertFrom-Json -ErrorAction Stop
                if (Get-Command -Name 'Get-OpenPathBrandName' -ErrorAction SilentlyContinue) {
                    $brandName = Get-OpenPathBrandName -Config $graceConfig
                }
            }
        }
        catch {
            $brandName = 'OpenPath'
        }
    }
    $timeoutSeconds = [int][Math]::Max(1, $GraceSeconds - 10)
    $sessions = [System.Collections.Generic.List[int]]::new()
    $entriesBySession = @{}
    foreach ($item in @($NewEntries)) {
        if ($null -eq $item -or $null -eq $item.Entry) { continue }
        $sessionId = [int]$item.SessionId
        if ($sessionId -le 0) { continue }
        if (-not $entriesBySession.ContainsKey($sessionId)) {
            $entriesBySession[$sessionId] = [System.Collections.Generic.List[object]]::new()
            [void]$sessions.Add($sessionId)
        }
        [void]$entriesBySession[$sessionId].Add($item.Entry)
    }

    foreach ($sessionId in @($sessions.ToArray())) {
        try {
            $userEntries = @()
            $hasTrayBySid = @{}
            foreach ($entry in @($entriesBySession[$sessionId])) {
                if ($null -eq $entry) { continue }
                $sid = [string]$entry.userSid
                if ([string]::IsNullOrWhiteSpace($sid)) { continue }
                if (-not $hasTrayBySid.ContainsKey($sid)) {
                    $hasTrayBySid[$sid] = Test-OpenPathAppGraceTrayRunning `
                        -Snapshot $Snapshot `
                        -UserSid $sid `
                        -SessionId $sessionId `
                        -OpenPathRoot $OpenPathRoot
                }
                if ($hasTrayBySid[$sid]) { continue }
                $userEntries += $entry
            }
            if (@($userEntries).Count -eq 0) { continue }

            $groups = Get-OpenPathAppGraceProgramGroups -Entries @($userEntries)
            $names = [System.Collections.Generic.List[string]]::new()
            $seen = @{}
            foreach ($sid in @($groups.Sids)) {
                foreach ($key in @($groups.BySid[$sid].Keys)) {
                    $program = $groups.BySid[$sid][$key]
                    $displayName = ConvertTo-OpenPathAppGraceNoticeName -Name ([string]$program.displayName)
                    if ([string]::IsNullOrWhiteSpace($displayName)) { continue }
                    $lookup = $displayName.ToLowerInvariant()
                    if ($seen.ContainsKey($lookup)) { continue }
                    $seen[$lookup] = $true
                    [void]$names.Add($displayName)
                }
            }
            if ($names.Count -eq 0) { continue }

            $message = Get-OpenPathAppGraceClosingNotice -Names @($names.ToArray())
            $sent = Send-OpenPathSessionMessage -SessionId $sessionId -Message $message -Title $brandName -TimeoutSeconds $timeoutSeconds
            if (-not $sent) {
                Write-OpenPathLog "Could not show the AppControl grace notice in session ${sessionId}" -Level WARN
            }
        }
        catch {
            Write-OpenPathLog "Could not show the AppControl grace notice in session ${sessionId}: $_" -Level WARN
        }
    }
}

function Update-OpenPathAppGraceLedger {
    <#
    .SYNOPSIS
    Scans restricted student processes and merges them into the grace ledger, preserving existing deadlines.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][object]$NowUtc = $null,
        [int]$GraceSeconds = 120
    )

    $now = if ($null -eq $NowUtc) { [DateTimeOffset]::UtcNow } else { ConvertTo-OpenPathAppGraceUtc -Value $NowUtc }
    if ($GraceSeconds -lt 1) { $GraceSeconds = 120 }
    $context = Get-OpenPathAppGraceContext -OpenPathRoot $OpenPathRoot
    if ($context.ConfigAvailable -and -not $context.FeatureActive) {
        $null = Clear-OpenPathAppGraceState -OpenPathRoot $OpenPathRoot
        return [pscustomobject][ordered]@{
            schemaVersion     = 1
            desiredState      = [string]$context.DesiredState
            classroomListHash = [string]$context.ClassroomListHash
            classroomPeriod   = [string]$context.ClassroomPeriod
            featureActive     = $false
            updatedAt         = $now.ToString('o')
            entries           = @()
        }
    }

    $existing = Read-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot
    $existingByKey = @{}
    if ($null -ne $existing) {
        foreach ($entry in @($existing.entries)) {
            if ($null -eq $entry) { continue }
            $key = [string][int]$entry.processId + '|' + [string][long]$entry.creationDateUtcTicks + '|' + ([string]$entry.userSid).ToLowerInvariant()
            $existingByKey[$key] = $entry
        }
    }
    if (-not (Get-Command -Name 'Test-AppLockerPolicy' -ErrorAction SilentlyContinue)) {
        Write-OpenPathLog 'App grace cannot decide allowed programs without Test-AppLockerPolicy: appcontrol_running_apps_not_closed' -Level WARN
        $emptyLedger = [pscustomobject][ordered]@{
            schemaVersion     = 1
            desiredState      = [string]$context.DesiredState
            classroomListHash = [string]$context.ClassroomListHash
            classroomPeriod   = [string]$context.ClassroomPeriod
            featureActive     = [bool]$context.FeatureActive
            updatedAt         = $now.ToString('o')
            entries           = @()
        }
        return (Write-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot -Ledger $emptyLedger)
    }
    Reset-OpenPathAppGracePolicyCache
    $effectivePolicyXml = Get-OpenPathAppEffectivePolicyXml -OpenPathRoot $OpenPathRoot
    $policyDecidesExecutables = Test-OpenPathAppGracePolicyDecidesExecutables -PolicyXml $effectivePolicyXml
    $snapshot = @(Get-OpenPathRestrictedProcessSnapshot)
    $entries = [System.Collections.Generic.List[object]]::new()
    $newEntries = [System.Collections.Generic.List[object]]::new()
    foreach ($process in $snapshot) {
        if ($null -eq $process) { continue }
        $key = [string]$process.ProcessId + '|' + [string]$process.CreationDateUtcTicks + '|' + ([string]$process.UserSid).ToLowerInvariant()
        if ($existingByKey.ContainsKey($key)) {
            $existingEntry = $existingByKey[$key]
            $allowedExisting = $false
            if ($policyDecidesExecutables) {
                $allowedExisting = Test-OpenPathProcessAllowedByEffectivePolicy `
                    -ExecutablePath ([string]$existingEntry.imagePath) `
                    -UserSid ([string]$existingEntry.userSid) `
                    -PolicyXml $effectivePolicyXml
            }
            if ($allowedExisting) { continue }
            $entries.Add($existingEntry)
            continue
        }
        # Protected processes (for example DefenderSessionHelper.exe, started by Windows
        # in every session) expose no path even to SYSTEM: they cannot be identified
        # against the policy nor closed, and the student cannot start them.
        if ([string]::IsNullOrWhiteSpace([string]$process.ExecutablePath)) { continue }
        $allowed = Test-OpenPathProcessAllowedByEffectivePolicy `
            -ExecutablePath ([string]$process.ExecutablePath) `
            -UserSid ([string]$process.UserSid) `
            -PolicyXml $effectivePolicyXml
        if ($allowed) { continue }
        $identity = Get-OpenPathAppGraceFileIdentity -Path ([string]$process.ExecutablePath)
        $deadline = $now.AddSeconds($GraceSeconds)
        $newEntry = [pscustomobject][ordered]@{
            processId            = [int]$process.ProcessId
            creationDateUtcTicks = [long]$process.CreationDateUtcTicks
            userSid              = [string]$process.UserSid
            imagePath            = [string]$process.ExecutablePath
            publisherName        = [string]$identity.publisherName
            productName          = [string]$identity.productName
            requestable          = [bool]$identity.requestable
            deadlineUtc          = $deadline.ToString('o')
        }
        $entries.Add($newEntry)
        $newEntries.Add([pscustomobject][ordered]@{
                Entry     = $newEntry
                SessionId = [int]$process.SessionId
            })
    }
    $orderedEntries = @($entries.ToArray() | Sort-Object deadlineUtc, processId)
    $ledger = [pscustomobject][ordered]@{
        schemaVersion     = 1
        desiredState      = [string]$context.DesiredState
        classroomListHash = [string]$context.ClassroomListHash
        classroomPeriod   = [string]$context.ClassroomPeriod
        featureActive     = [bool]$context.FeatureActive
        updatedAt         = $now.ToString('o')
        entries           = @($orderedEntries)
    }
    $savedLedger = Write-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot -Ledger $ledger
    if ($newEntries.Count -gt 0) {
        try {
            $null = Send-OpenPathAppGraceClosingNotices `
                -OpenPathRoot $OpenPathRoot `
                -Snapshot $snapshot `
                -NewEntries @($newEntries.ToArray()) `
                -GraceSeconds $GraceSeconds
        }
        catch {
            Write-OpenPathLog "Could not show the AppControl grace notice: $_" -Level WARN
        }
    }
    return $savedLedger
}

function Stop-OpenPathRestrictedProcessTree {
    <#
    .SYNOPSIS
    Closes one previously-graced process tree by PID after verifying creation time and SID.
    .DESCRIPTION
    The initial full listing in Invoke-OpenPathAppGraceEnforcement already proved
    that the process belongs to a restricted non-administrator student. This
    function reads only this PID instead of listing every process again.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [Parameter(Mandatory = $true)][long]$ExpectedCreationTicks,
        [Parameter(Mandatory = $true)][string]$ExpectedUserSid
    )

    $read = Get-OpenPathAppGraceProcessById -ProcessId $ProcessId
    if ($read.Outcome -eq 'missing') {
        return 'gone'
    }
    if ($read.Outcome -ne 'found' -or $null -eq $read.Process) {
        return 'failed'
    }
    $process = $read.Process
    if ([string]::IsNullOrWhiteSpace([string]$process.UserSid)) {
        return 'failed'
    }
    if ([long]$process.CreationDateUtcTicks -ne [long]$ExpectedCreationTicks) {
        return 'mismatch'
    }
    if (-not ([string]$process.UserSid).Equals([string]$ExpectedUserSid, [System.StringComparison]::OrdinalIgnoreCase)) {
        return 'mismatch'
    }
    # taskkill stderr must not become a terminating error under a caller Stop preference.
    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $null = & taskkill.exe /PID $ProcessId /T /F 2>&1
        $exitCode = $LASTEXITCODE
    }
    catch {
        return 'failed'
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    if ($exitCode -eq 0) { return 'stopped' }
    if ($exitCode -eq 128) { return 'gone' }
    $again = Get-OpenPathAppGraceProcessById -ProcessId $ProcessId
    if ($again.Outcome -eq 'missing') {
        return 'gone'
    }
    if ($again.Outcome -ne 'found' -or $null -eq $again.Process) {
        return 'failed'
    }
    $remaining = $again.Process
    if ([string]::IsNullOrWhiteSpace([string]$remaining.UserSid)) {
        return 'failed'
    }
    if ([long]$remaining.CreationDateUtcTicks -ne [long]$ExpectedCreationTicks -or
        -not ([string]$remaining.UserSid).Equals([string]$ExpectedUserSid, [System.StringComparison]::OrdinalIgnoreCase)) {
        return 'gone'
    }
    return 'failed'
}

function Invoke-OpenPathAppGraceEnforcement {
    <#
    .SYNOPSIS
    Enforces due grace entries by re-evaluating the effective policy and closing still-disallowed trees by PID.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][object]$NowUtc = $null
    )

    $now = if ($null -eq $NowUtc) { [DateTimeOffset]::UtcNow } else { ConvertTo-OpenPathAppGraceUtc -Value $NowUtc }
    $context = Get-OpenPathAppGraceContext -OpenPathRoot $OpenPathRoot
    if ($context.ConfigAvailable -and ((-not $context.FeatureActive) -or ($context.DesiredState -eq 'free'))) {
        $null = Clear-OpenPathAppGraceState -OpenPathRoot $OpenPathRoot
        return @()
    }
    $ledger = Read-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot
    if ($null -eq $ledger) {
        return @()
    }

    if (-not (Get-Command -Name 'Test-AppLockerPolicy' -ErrorAction SilentlyContinue)) {
        Write-OpenPathLog 'App grace cannot decide allowed programs without Test-AppLockerPolicy: appcontrol_running_apps_not_closed' -Level WARN
        $null = Clear-OpenPathAppGraceState -OpenPathRoot $OpenPathRoot
        return @()
    }
    Reset-OpenPathAppGracePolicyCache
    $effectivePolicyXml = Get-OpenPathAppEffectivePolicyXml -OpenPathRoot $OpenPathRoot
    $snapshot = @(Get-OpenPathRestrictedProcessSnapshot)
    $remaining = [System.Collections.Generic.List[object]]::new()
    $outcomes = [System.Collections.Generic.List[object]]::new()
    $mutated = $false

    foreach ($entry in @($ledger.entries)) {
        if ($null -eq $entry) { continue }
        $deadline = ConvertTo-OpenPathAppGraceUtc -Value ([string]$entry.deadlineUtc)
        if ($now -lt $deadline) {
            $remaining.Add($entry)
            continue
        }
        if (($now - $deadline).TotalSeconds -gt 300) {
            $newDeadline = $now.AddSeconds(120)
            $regraced = [pscustomobject][ordered]@{
                processId            = [int]$entry.processId
                creationDateUtcTicks = [long]$entry.creationDateUtcTicks
                userSid              = [string]$entry.userSid
                imagePath            = [string]$entry.imagePath
                publisherName        = [string]$entry.publisherName
                productName          = [string]$entry.productName
                requestable          = [bool]$entry.requestable
                deadlineUtc          = $newDeadline.ToString('o')
            }
            $remaining.Add($regraced)
            $outcomes.Add([pscustomobject][ordered]@{ ProcessId = [int]$entry.processId; Outcome = 'regraced' })
            $mutated = $true
            continue
        }

        $current = @($snapshot | Where-Object { [int]$_.ProcessId -eq [int]$entry.processId } | Select-Object -First 1)
        if ($current.Count -eq 0) {
            $outcomes.Add([pscustomobject][ordered]@{ ProcessId = [int]$entry.processId; Outcome = 'gone' })
            $mutated = $true
            continue
        }
        $process = $current[0]
        if ([long]$process.CreationDateUtcTicks -ne [long]$entry.creationDateUtcTicks -or
            -not ([string]$process.UserSid).Equals([string]$entry.userSid, [System.StringComparison]::OrdinalIgnoreCase)) {
            $outcomes.Add([pscustomobject][ordered]@{ ProcessId = [int]$entry.processId; Outcome = 'mismatch' })
            $mutated = $true
            continue
        }

        $recheckContext = Get-OpenPathAppGraceContext -OpenPathRoot $OpenPathRoot
        if ($recheckContext.ConfigAvailable -and ((-not $recheckContext.FeatureActive) -or ($recheckContext.DesiredState -eq 'free'))) {
            $null = Clear-OpenPathAppGraceState -OpenPathRoot $OpenPathRoot
            return @()
        }

        $allowed = Test-OpenPathProcessAllowedByEffectivePolicy `
            -ExecutablePath ([string]$entry.imagePath) `
            -UserSid ([string]$entry.userSid) `
            -PolicyXml $effectivePolicyXml
        if ($allowed) {
            $outcomes.Add([pscustomobject][ordered]@{ ProcessId = [int]$entry.processId; Outcome = 'allowed-now' })
            $mutated = $true
            continue
        }

        $stopOutcome = Stop-OpenPathRestrictedProcessTree `
            -ProcessId ([int]$entry.processId) `
            -ExpectedCreationTicks ([long]$entry.creationDateUtcTicks) `
            -ExpectedUserSid ([string]$entry.userSid)
        $outcomes.Add([pscustomobject][ordered]@{ ProcessId = [int]$entry.processId; Outcome = [string]$stopOutcome })
        $mutated = $true
        if ($stopOutcome -eq 'failed') {
            $remaining.Add($entry)
        }
    }

    if ($mutated -or @($remaining).Count -gt 0) {
        $updatedLedger = [pscustomobject][ordered]@{
            schemaVersion     = [int]$ledger.schemaVersion
            desiredState      = [string]$ledger.desiredState
            classroomListHash = [string]$ledger.classroomListHash
            classroomPeriod   = [string]$ledger.classroomPeriod
            featureActive     = [bool]$ledger.featureActive
            updatedAt         = $now.ToString('o')
            entries           = @($remaining.ToArray())
        }
        $null = Write-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot -Ledger $updatedLedger
    }
    return @($outcomes.ToArray())
}

function Invoke-OpenPathAppGraceCycle {
    <#
    .SYNOPSIS
    Runs one grace reconciliation pass: clear on free/inactive, merge ledger, enforce, rearm trigger.
    #DESCRIPTION
    Repeats once if the desired classroom fingerprint changed while this pass was running.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][object]$NowUtc = $null
    )

    $now = if ($null -eq $NowUtc) { [DateTimeOffset]::UtcNow } else { ConvertTo-OpenPathAppGraceUtc -Value $NowUtc }
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        $context = Get-OpenPathAppGraceContext -OpenPathRoot $OpenPathRoot
        $fingerprintBefore = [string]$context.Fingerprint
        if ((-not $context.FeatureActive) -or ($context.DesiredState -eq 'free')) {
            $null = Clear-OpenPathAppGraceState -OpenPathRoot $OpenPathRoot
            Set-OpenPathAppGraceTrigger -Disable
            $afterContext = Get-OpenPathAppGraceContext -OpenPathRoot $OpenPathRoot
            if ($afterContext.Fingerprint -ne $fingerprintBefore -and $attempt -eq 0) {
                continue
            }
            return
        }
        $ledger = Read-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot
        $needsUpdate = $false
        if ($null -eq $ledger) {
            $needsUpdate = $true
        }
        else {
            if ([string]$ledger.desiredState -ne [string]$context.DesiredState) { $needsUpdate = $true }
            if ([string]$ledger.classroomListHash -ne [string]$context.ClassroomListHash) { $needsUpdate = $true }
            if ([bool]$ledger.featureActive -ne [bool]$context.FeatureActive) { $needsUpdate = $true }
            # A ledger emptied in an earlier class period has the same state and hash; without
            # this the apps opened during the free period in between are never graced.
            if ([string]$ledger.classroomPeriod -ne [string]$context.ClassroomPeriod) { $needsUpdate = $true }
        }
        if ($needsUpdate) {
            $null = Update-OpenPathAppGraceLedger -OpenPathRoot $OpenPathRoot -NowUtc $now -GraceSeconds 120
        }
        $enforcementNow = if ($null -eq $NowUtc) { [DateTimeOffset]::UtcNow } else { $now }
        $null = @(Invoke-OpenPathAppGraceEnforcement -OpenPathRoot $OpenPathRoot -NowUtc $enforcementNow)
        Update-OpenPathAppGraceTriggerFromLedger -OpenPathRoot $OpenPathRoot | Out-Null
        $afterContext = Get-OpenPathAppGraceContext -OpenPathRoot $OpenPathRoot
        if ($afterContext.Fingerprint -eq $fingerprintBefore -or $attempt -ge 1) {
            return
        }
    }
}

function Invoke-OpenPathAppGraceTask {
    # Entry point of the OpenPath-AppGrace task: one cycle under the AppControl lock.
    # Returns the task's exit code. A failure is written to openpath.log, because the
    # scheduled task itself only keeps the exit code.
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $lock = $null
    try {
        $lock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -TimeoutMilliseconds 15000
        if (-not $lock.Acquired) {
            Write-OpenPathLog "App grace task skipped: AppControl transaction lock unavailable ($($lock.ReasonCode))" -Level WARN
            $lock = $null
            return 0
        }
        $null = Invoke-OpenPathAppGraceCycle -OpenPathRoot $OpenPathRoot
        return 0
    }
    catch {
        $where = ''
        if ($_.InvocationInfo -and $_.InvocationInfo.ScriptName) {
            $where = " (at $(Split-Path -Leaf $_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber))"
        }
        Write-OpenPathLog ("App grace task failed: {0}{1}" -f $_.Exception.Message, $where) -Level ERROR
        return 1
    }
    finally {
        if ($null -ne $lock) { Exit-OpenPathAppControlTransaction -Lock $lock }
    }
}
