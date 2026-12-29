# OpenPath App Control Module for Windows
# Applies AppLocker policy for non-admin users on managed endpoints.

if (Test-Path (Join-Path $PSScriptRoot 'internal\WindowsRoot.ps1')) {
    . (Join-Path $PSScriptRoot 'internal\WindowsRoot.ps1')
}
$script:OpenPathRoot = if (Get-Command -Name Resolve-OpenPathWindowsRoot -ErrorAction SilentlyContinue) { Resolve-OpenPathWindowsRoot } else { "C:\OpenPath" }
Import-Module "$PSScriptRoot\Common.psm1" -ErrorAction SilentlyContinue
Import-Module "$PSScriptRoot\PolicyStore.psm1" -ErrorAction SilentlyContinue
Import-Module "$PSScriptRoot\Browser.Inventory.psm1" -ErrorAction SilentlyContinue
$runtimeModulePath = Join-Path $PSScriptRoot 'AppControl.WindowsRuntime.psm1'
$transactionModulePath = Join-Path $PSScriptRoot 'AppControl.Transaction.psm1'
if (-not (Test-Path -LiteralPath $runtimeModulePath -PathType Leaf) -or
    -not (Test-Path -LiteralPath $transactionModulePath -PathType Leaf)) {
    throw 'appcontrol_required_dependency_missing'
}
Import-Module $runtimeModulePath -ErrorAction Stop
Import-Module $transactionModulePath -ErrorAction Stop
$catalogLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.Catalog.ps1'
$classroomStateLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.ClassroomState.ps1'
$postureLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.Posture.ps1'
$graceLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.Grace.ps1'
$groupMembersLeafPath = Join-Path $PSScriptRoot 'internal\LocalGroupMembers.ps1'
$channelLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.Channel.ps1'
$mdmChannelLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.MdmChannel.ps1'
$installerPolicyLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.InstallerPolicy.ps1'
$safeBootLeafPath = Join-Path $PSScriptRoot 'internal\AppControl.SafeBoot.ps1'
foreach ($requiredLeaf in @($catalogLeafPath, $classroomStateLeafPath, $postureLeafPath, $channelLeafPath, $mdmChannelLeafPath, $graceLeafPath, $groupMembersLeafPath, $installerPolicyLeafPath, $safeBootLeafPath)) {
    if (-not (Test-Path -LiteralPath $requiredLeaf -PathType Leaf)) {
        throw 'appcontrol_required_dependency_missing'
    }
}
. $groupMembersLeafPath
. $catalogLeafPath
. $classroomStateLeafPath
. $postureLeafPath
. $channelLeafPath
. $mdmChannelLeafPath
. $graceLeafPath
. $installerPolicyLeafPath
. $safeBootLeafPath

$script:OpenPathAppControlRulePrefix = 'OpenPath non-admin app control'
$script:OpenPathRestrictedGroupSyncReasonCode = ''
$script:OpenPathAppLockerBackupPath = "$script:OpenPathRoot\data\applocker-backup.xml"

function ConvertTo-OpenPathXmlAttribute {
    <#
    .SYNOPSIS
    Escapes a value for safe embedding in an XML attribute.
    #>
    param(
        [AllowNull()]
        [string]$Value
    )

    return [System.Security.SecurityElement]::Escape([string]$Value)
}

function Get-OpenPathAppLockerRuleName {
    <#
    .SYNOPSIS
    Extracts the Name attribute from an AppLocker rule object regardless of its underlying type.
    #>
    param(
        [AllowNull()]
        [object]$Rule
    )

    if (-not $Rule) {
        return ''
    }

    if ($Rule -is [System.Xml.XmlElement]) {
        if ($Rule.HasAttribute('Name')) {
            return [string]$Rule.GetAttribute('Name')
        }
        return ''
    }

    if ($Rule.PSObject.Methods.Name -contains 'GetAttribute') {
        try {
            return [string]$Rule.GetAttribute('Name')
        }
        catch {
            return ''
        }
    }

    if ($Rule.PSObject.Properties['Name']) {
        return [string]$Rule.Name
    }

    return ''
}

function Get-OpenPathRestrictedGroupSid {
    <#
    .SYNOPSIS
    Returns the SID of the OpenPath-Restricted local group.
    .DESCRIPTION
    Fails closed when the dedicated group cannot be resolved. Widening the scope to
    BUILTIN\Users can restrict accounts outside the configured OpenPath boundary.
    #>
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name Get-LocalGroup -ErrorAction SilentlyContinue)) {
        throw 'OpenPath-Restricted group lookup capability is unavailable'
    }

    try {
        $group = Get-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction Stop
        return [string]$group.SID.Value
    }
    catch {
        throw "OpenPath-Restricted group could not be resolved: $_"
    }
}

function Get-OpenPathRestrictedGroupSyncReasonCode {
    # Why the last Sync-OpenPathRestrictedGroup call could not read a group; empty otherwise.
    return $script:OpenPathRestrictedGroupSyncReasonCode
}

function Sync-OpenPathRestrictedGroup {
    <#
    .SYNOPSIS
    Ensures the OpenPath-Restricted local group contains every enabled non-administrator local user.
    .DESCRIPTION
    Idempotent membership reconciliation. It adds enabled non-administrators and
    removes administrators that were previously added to the restricted group. With
    -CreateIfMissing the group is created when absent. Without it a missing group is
    a no-op; callers that require the restricted-group model should opt into creation
    explicitly.
    Returns $true when the group is present after the call.
    #>
    [CmdletBinding()]
    param(
        [bool]$CreateIfMissing = $false,
        [string]$DiagnosticStatusPath = ''
    )

    $script:OpenPathRestrictedGroupSyncReasonCode = ''
    if (-not (Get-Command -Name Get-LocalGroup -ErrorAction SilentlyContinue)) {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'restricted-group-capability' -ReasonCode 'appcontrol_restricted_group_capability_unavailable')
        Write-OpenPathLog 'OpenPath-Restricted group sync unavailable; refusing to widen AppLocker scope to BUILTIN\Users' -Level WARN
        return $false
    }

    $group = $null
    try {
        $group = Get-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction Stop
    }
    catch {
        if ($CreateIfMissing -and (Get-Command -Name New-LocalGroup -ErrorAction SilentlyContinue)) {
            try {
                $group = New-LocalGroup -Name 'OpenPath-Restricted' -Description 'Users restricted by OpenPath app control' -ErrorAction Stop
                Write-OpenPathLog 'Created local group OpenPath-Restricted'
            }
            catch {
                Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
                    New-OpenPathAppControlPreconditionDiagnostic -Substep 'restricted-group-create' -ReasonCode 'appcontrol_restricted_group_create_failed')
                Write-OpenPathLog "Failed to create OpenPath-Restricted group: $_" -Level WARN
                return $false
            }
        }
        else {
            Write-OpenPathLog 'OpenPath-Restricted group absent; membership sync skipped without widening policy scope' -Level WARN
            return $false
        }
    }

    $adminMembers = @()
    try {
        $adminMembers = @(Get-OpenPathLocalAdminUserSids)
    }
    catch {
        $script:OpenPathRestrictedGroupSyncReasonCode = 'appcontrol_administrator_inventory_failed'
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'administrator-inventory' -ReasonCode 'appcontrol_administrator_inventory_failed')
        Write-OpenPathLog "Unable to reconcile OpenPath-Restricted because Administrators membership could not be enumerated: $_" -Level WARN
        return $false
    }

    $existingMembers = @()
    try {
        $existingMembers = @(Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted')
    }
    catch {
        $script:OpenPathRestrictedGroupSyncReasonCode = 'appcontrol_restricted_group_inventory_failed'
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'restricted-group-inventory' -ReasonCode 'appcontrol_restricted_group_inventory_failed')
        Write-OpenPathLog "Failed to enumerate OpenPath-Restricted members: $_" -Level WARN
        return $false
    }

    try {
        foreach ($adminSid in @($existingMembers | Where-Object { $_ -in $adminMembers })) {
            Remove-LocalGroupMember -Group 'OpenPath-Restricted' -Member $adminSid -ErrorAction Stop
            $existingMembers = @($existingMembers | Where-Object { $_ -ne $adminSid })
            Write-OpenPathLog "Removed administrator SID $adminSid from OpenPath-Restricted" -Level WARN
        }
        $added = 0
        $allUsers = @(Get-LocalUser -ErrorAction Stop)
        foreach ($user in $allUsers) {
            if (-not $user.PSObject.Properties['Enabled'] -or -not $user.Enabled) { continue }
            if (-not $user.PSObject.Properties['SID']) { continue }
            $sid = [string]$user.SID.Value
            if ($sid -in $adminMembers) { continue }
            if ($sid -in $existingMembers) { continue }
            Add-LocalGroupMember -Group 'OpenPath-Restricted' -Member $user.Name -ErrorAction Stop
            $added++
        }
        if ($added -gt 0) {
            Write-OpenPathLog "OpenPath-Restricted membership synced: added $added non-admin user(s)"
        }

        # Verify postcondition: ensure every enabled non-admin user is actually in OpenPath-Restricted
        $finalMembers = @(Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted')
        $restrictedAdministrators = @($finalMembers | Where-Object { $_ -in $adminMembers })
        if ($restrictedAdministrators.Count -gt 0) {
            Write-OpenPathLog 'Failed to sync OpenPath-Restricted membership: administrator remains in restricted group' -Level WARN
            return $false
        }
        $missingMembers = @()
        foreach ($user in $allUsers) {
            if (-not $user.PSObject.Properties['Enabled'] -or -not $user.Enabled) { continue }
            if (-not $user.PSObject.Properties['SID']) { continue }
            $sid = [string]$user.SID.Value
            if ($sid -in $adminMembers) { continue }
            if ($sid -notin $finalMembers) {
                $missingMembers += $user.Name
            }
        }

        if ($missingMembers.Count -gt 0) {
            Write-OpenPathLog "Failed to sync OpenPath-Restricted membership: users remain outside group: $($missingMembers -join ', ')" -Level WARN
            return $false
        }

        return $true
    }
    catch {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'restricted-user-inventory' -ReasonCode 'appcontrol_restricted_user_inventory_failed')
        Write-OpenPathLog "Failed to sync OpenPath-Restricted membership: $_" -Level WARN
        return $false
    }
}

function Test-OpenPathAppLockerRuleManaged {
    <#
    .SYNOPSIS
    Returns true when an AppLocker rule was created by OpenPath, based on its name prefix.
    #>
    param(
        [AllowNull()]
        [object]$Rule
    )

    $ruleName = Get-OpenPathAppLockerRuleName -Rule $Rule
    return ($ruleName -like "$script:OpenPathAppControlRulePrefix*")
}

function Get-OpenPathApprovedBrowserSet {
    <#
    .SYNOPSIS
    Converts a list of browser name strings into a normalized lookup table keyed by browser family.
    #>
    param(
        [string[]]$ApprovedBrowsers = @('Firefox')
    )

    $approvedBrowserSet = @{}
    foreach ($browser in @($ApprovedBrowsers)) {
        $normalized = ([string]$browser).Trim().ToLowerInvariant()
        if (-not $normalized) {
            continue
        }
        if ($normalized -in @('firefox', 'mozilla firefox')) {
            $approvedBrowserSet.Firefox = $true
        }
        elseif ($normalized -in @('edge', 'microsoft edge')) {
            $approvedBrowserSet.Edge = $true
        }
        elseif ($normalized -in @('chrome', 'google chrome')) {
            $approvedBrowserSet.Chrome = $true
        }
    }

    return $approvedBrowserSet
}

function Test-OpenPathApplicationApprovalCatalog {
    <#
    .SYNOPSIS
    Validates the versioned operator-managed application approval catalog.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [AllowNull()]
        [object]$Catalog = $null
    )

    if ($Profile -eq 'ManagedBrowserCompatibility') {
        return $true
    }

    try {
        if (-not $Catalog -or -not $Catalog.PSObject.Properties['schemaVersion'] -or
            [int]$Catalog.schemaVersion -ne 1 -or -not $Catalog.PSObject.Properties['applications']) {
            return $false
        }

        $applicationsValue = $Catalog.PSObject.Properties['applications'].Value
        if ($null -eq $applicationsValue -or $applicationsValue -isnot [System.Array]) {
            return $false
        }

        $ids = @{}
        $knownExtensions = @('.exe', '.com', '.dll', '.ps1', '.bat', '.cmd', '.vbs', '.js', '.wsf', '.msi', '.msp', '.mst')
        foreach ($application in @($applicationsValue)) {
            if (-not $application -or -not $application.PSObject.Properties['id'] -or
                [string]::IsNullOrWhiteSpace([string]$application.id) -or
                [string]$application.id -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$' -or
                $ids.ContainsKey([string]$application.id) -or
                -not $application.PSObject.Properties['identity'] -or -not $application.identity) {
                return $false
            }
            $ids[[string]$application.id] = $true
            if ($application.PSObject.Properties['network'] -and $application.network -isnot [bool]) {
                return $false
            }
            $identity = $application.identity
            $type = if ($identity.PSObject.Properties['type']) { [string]$identity.type } else { '' }
            switch ($type) {
                { $_ -in @('Publisher', 'AppxPublisher') } {
                    foreach ($property in @('publisherName', 'productName')) {
                        if (-not $identity.PSObject.Properties[$property] -or
                            [string]::IsNullOrWhiteSpace([string]$identity.$property) -or
                            [string]$identity.$property -match '[*?]' -or
                            [string]$identity.$property -match '[\\/\x00-\x1F]') {
                            return $false
                        }
                    }
                    $binaryWildcardAllowed = $type -eq 'AppxPublisher' -and [string]$identity.binaryName -eq '*'
                    if (-not $identity.PSObject.Properties['binaryName'] -or
                        [string]::IsNullOrWhiteSpace([string]$identity.binaryName) -or
                        ([string]$identity.binaryName -match '[*?]' -and -not $binaryWildcardAllowed) -or
                        [string]$identity.binaryName -match '[\\/:<>|\x00-\x1F]') {
                        return $false
                    }
                    if ($type -eq 'Publisher' -and $knownExtensions -notcontains ([IO.Path]::GetExtension([string]$identity.binaryName).ToLowerInvariant())) {
                        return $false
                    }
                }
                'Path' {
                    $path = if ($identity.PSObject.Properties['path']) { ([string]$identity.path).Trim() } else { '' }
                    if (-not (Test-OpenPathProgramFilesCatalogPath -Path $path)) {
                        return $false
                    }
                }
                'Hash' {
                    $hash = if ($identity.PSObject.Properties['sha256']) { [string]$identity.sha256 } else { '' }
                    $fileName = if ($identity.PSObject.Properties['fileName']) { ([string]$identity.fileName).Trim() } else { '' }
                    if ($hash -notmatch '^[0-9a-fA-F]{64}$' -or
                        $fileName -notmatch '^[^\\/:*?"<>|\x00-\x1F]+$' -or
                        $knownExtensions -notcontains ([IO.Path]::GetExtension($fileName).ToLowerInvariant())) {
                        return $false
                    }
                }
                default { return $false }
            }
        }
        return $true
    }
    catch {
        return $false
    }
}

function Get-OpenPathApplicationCatalogCollection {
    <#
    .SYNOPSIS
    Maps a validated catalog identity to the AppLocker collection it can affect.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [object]$Identity
    )

    $type = if ($Identity.PSObject.Properties['type']) { [string]$Identity.type } else { '' }
    if ($type -eq 'AppxPublisher') {
        return 'Appx'
    }

    $fileName = switch ($type) {
        'Publisher' { [string]$Identity.binaryName }
        'Path' { [string]$Identity.path }
        'Hash' { [string]$Identity.fileName }
        default { '' }
    }
    $extension = [IO.Path]::GetExtension($fileName).ToLowerInvariant()
    switch ($extension) {
        { $_ -in @('.exe', '.com') } { return 'Exe' }
        { $_ -in @('.ps1', '.bat', '.cmd', '.vbs', '.js', '.wsf') } { return 'Script' }
        { $_ -in @('.msi', '.msp', '.mst') } { return 'Msi' }
        '.dll' { return 'Dll' }
        default { return '' }
    }
}

function Get-OpenPathEdgeAppxProductNames {
    <#
    .SYNOPSIS
    Returns the set of Microsoft Edge Appx package product names, supplemented by live inventory when available.
    #>
    [CmdletBinding()]
    param()

    $products = @(
        'Microsoft.MicrosoftEdge',
        'Microsoft.MicrosoftEdge.Stable'
    )

    if (Get-Command -Name Get-AppxPackage -ErrorAction SilentlyContinue) {
        try {
            $products += @(
                Get-AppxPackage -Name 'Microsoft.MicrosoftEdge*' -AllUsers -ErrorAction SilentlyContinue |
                    ForEach-Object { [string]$_.Name } |
                    Where-Object { $_ }
            )
        }
        catch {
            # Static product names above keep the policy deterministic when Appx inventory is unavailable.
        }
    }

    return @($products | Where-Object { $_ } | Sort-Object -Unique)
}

function Get-OpenPathAlwaysDeniedAppxProductNames {
    <#
    .SYNOPSIS
    Returns the Appx package product names that must always be denied to non-admins
    regardless of approved-browser configuration.
    .DESCRIPTION
    W-2: the exact Microsoft signer DN allows (PublisherName per
    Get-OpenPathMicrosoftAppxPublisherNames, ProductName='*') are intentionally
    kept so OS inbox and Store-distributed Microsoft packages keep working. But
    several Microsoft-signed packages ship parallel,
    unfiltered network stacks that bypass the name-based DNS whitelist: WSL (full Linux
    userspace with its own resolver), Windows Terminal (a launcher that hosts arbitrary
    consoles), and the OpenSSH/Telnet Appx clients. AppLocker evaluates Deny over Allow,
    so listing these as explicit per-product denies neutralises them while leaving the
    rest of the Microsoft-signed surface allowed. Product names are matched as AppLocker
    publisher ProductName globs.
    #>
    [CmdletBinding()]
    param()

    return @(
        'Microsoft.WSL',
        'WindowsSubsystemForLinux',
        'MicrosoftCorporationII.WindowsSubsystemForLinux',
        'Microsoft.WindowsTerminal',
        'Microsoft.WindowsTerminalPreview',
        'Microsoft.OpenSSHClient',
        'Microsoft.OpenSSHServer',
        'Microsoft.TelnetClient',
        'Microsoft.PowerShell'
    )
}

function Get-OpenPathMicrosoftAppxPublisherNames {
    <#
    .SYNOPSIS
    Returns the Microsoft signer distinguished names that AppLocker matches for Microsoft-signed packaged apps.
    .DESCRIPTION
    AppLocker publisher conditions compare the complete subject distinguished
    name from the package signature.  A bare 'O=MICROSOFT CORPORATION' value
    never matches the real Microsoft DN, so compatibility mode kept denying
    inbox packages such as Notepad and Calculator (DeniedByDefault).  Keep the
    list explicit and static: every entry is a Microsoft signer DN, so no
    third-party or sideloaded subject can satisfy the packaged-app allow.
    #>
    [CmdletBinding()]
    param()

    return @(
        'CN=MICROSOFT CORPORATION, O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US',
        'CN=Microsoft Windows, O=Microsoft Corporation, L=Redmond, S=Washington, C=US'
    )
}

function Get-OpenPathBrowserPluginDllPublisherNames {
    <#
    .SYNOPSIS
    Returns the signer distinguished names for browser plugin DLLs loaded in compatibility mode.
    #>
    [CmdletBinding()]
    param()

    return @(
        'O=MOZILLA CORPORATION, L=SAN FRANCISCO, S=CALIFORNIA, C=US',
        'O=MOZILLA CORPORATION, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US',
        'O=MOZILLA FOUNDATION, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US',
        'O=GOOGLE LLC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US',
        'O=GOOGLE INC, L=MOUNTAIN VIEW, S=CALIFORNIA, C=US'
    )
}

function Get-OpenPathSkypeAppxPackageIdentity {
    <#
    .SYNOPSIS
    Returns the single Skype packaged app allowed by the compatibility policy.
    .DESCRIPTION
    Windows 10 starts the inbox Skype package at logon. Its signer is not one
    of the Microsoft DNs above, so without this narrow allow every student sees
    an AppLocker block notice on logon. ProductName is exact: other packages
    from the same publisher remain denied.
    #>
    [CmdletBinding()]
    param()

    return [pscustomobject][ordered]@{
        PublisherName = 'CN=Skype Software Sarl, O=Microsoft Corporation, L=Luxembourg, S=Luxembourg, C=LU'
        ProductName = 'Microsoft.SkypeApp'
    }
}

function Get-OpenPathInboxPackagedAppNames {
    <#
    .SYNOPSIS
    Returns the inbox Microsoft packaged apps used to prove compatibility mode keeps them runnable.
    #>
    [CmdletBinding()]
    param()

    return @(
        'Microsoft.WindowsCalculator',
        'Microsoft.WindowsNotepad'
    )
}

function Get-OpenPathAdministratorUserSids {
    <#
    .SYNOPSIS
    Returns the user SIDs that are members of the local Administrators group.

    .DESCRIPTION
    AppLocker evaluates the caller token.  A rule scoped only to the
    Administrators group does not match an administrator session created with
    User Account Control: the filtered token carries the group SID as
    deny-only, so it cannot satisfy an allow condition.  Emitting a per-user
    allow rule keeps administrators unrestricted in both elevated and
    non-elevated sessions while restricted users stay governed by the
    OpenPath-Restricted rules.
    #>
    [CmdletBinding()]
    param()

    $sids = @()
    try {
        if (-not (Get-Command Get-LocalGroup -ErrorAction SilentlyContinue)) { return @() }
        $localUserSids = @()
        if (Get-Command -Name Get-LocalUser -ErrorAction SilentlyContinue) {
            try {
                $localUserSids = @(Get-LocalUser -ErrorAction Stop | Where-Object {
                        $null -ne $_ -and $_.PSObject.Properties['SID'] -and $null -ne $_.SID
                    } | ForEach-Object {
                        if ($_.SID -is [string]) { [string]$_.SID }
                        elseif ($_.SID.PSObject.Properties['Value']) { [string]$_.SID.Value }
                        else { [string]$_.SID }
                    } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
            }
            catch {
                $localUserSids = @()
            }
        }
        $localGroupSids = @()
        try {
            $localGroupSids = @(Get-LocalGroup -ErrorAction Stop | Where-Object {
                    $null -ne $_ -and $_.PSObject.Properties['SID'] -and $null -ne $_.SID
                } | ForEach-Object {
                    if ($_.SID -is [string]) { [string]$_.SID }
                    elseif ($_.SID.PSObject.Properties['Value']) { [string]$_.SID.Value }
                    else { [string]$_.SID }
                } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        }
        catch {
            $localGroupSids = @()
        }
        $knownGroupRids = @(512, 513, 514, 515, 516, 520, 521, 522, 525, 526, 527, 544, 545, 546, 547, 548, 549, 550, 551, 552, 553, 554, 555, 556, 557, 558, 559, 560, 561, 562, 568, 569, 570, 571, 572, 573, 574, 575, 576, 577, 578, 579, 580, 581, 582, 583, 584, 585, 586, 587, 588, 589, 590)
        $memberSids = [System.Collections.Generic.List[string]]::new()
        foreach ($sid in @(Get-OpenPathLocalAdminUserSids)) { [void]$memberSids.Add($sid) }
        $lookupHasMembers = ($localUserSids.Count -gt 0) -and (@($memberSids | Where-Object { $candidateSid = $_; @($localUserSids | Where-Object { $_ -ieq $candidateSid }).Count -gt 0 }).Count -gt 0)
        foreach ($sid in @($memberSids.ToArray())) {
            if ($lookupHasMembers) {
                if (@($localUserSids | Where-Object { $_ -ieq $sid }).Count -gt 0) { $sids += $sid }
                continue
            }
            if (@($localUserSids | Where-Object { $_ -ieq $sid }).Count -gt 0) { $sids += $sid; continue }
            if ($sid -match '^S-1-5-32-') { continue }
            # Entra ID group SIDs share the S-1-12 prefix with users and no local
            # account lookup can prove the object type; never emit them as user
            # allow rules when the membership lookup is unavailable.
            if ($sid -match '^S-1-12-') { continue }
            if (@($localGroupSids | Where-Object { $_ -ieq $sid }).Count -gt 0) { continue }
            if ($sid -match '^S-1-5-21-[0-9]+-[0-9]+-[0-9]+-([0-9]+)$') {
                $rid = [int]$Matches[1]
                if ($knownGroupRids -contains $rid) { continue }
            }
            $sids += $sid
        }
    }
    catch {
        Write-OpenPathLog "Unable to enumerate administrator user SIDs for AppLocker rules: $_" -Level WARN
    }

    return @($sids | Sort-Object -Unique)
}

function New-OpenPathNonAdminAppLockerPolicySpec {
    <#
    .SYNOPSIS
    Builds the full allow/deny path and publisher specification for the non-admin AppLocker policy.
    .DESCRIPTION
    Returns a PSCustomObject describing all allow paths, user-writable deny paths, unapproved browser
    deny paths, and blocked system tools based on the approved browser set and enforcement mode.
    The returned spec is the input for the XML generator and the boundary-policy validator.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,

        [ValidateSet('AuditOnly', 'Enforced')]
        [string]$Mode = 'Enforced',

        [string[]]$ApprovedBrowsers = @('Firefox'),

        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [AllowNull()]
        [object]$ApplicationCatalog = $null,

        [AllowNull()]
        [object]$BrowserInventory = $null,

        [AllowNull()]
        [object]$WindowsRuntimeBaseline = $null,

        [AllowNull()]
        [object[]]$ClassroomApplications = @(),

        [AllowNull()]
        [string[]]$AdminUserSids = $null,

        [bool]$EnforceMsiRules = $false,

        [bool]$EnforceDllRules = $false
    )

    $effectiveEnforceMsi = ($Profile -eq 'StrictApplicationAllowlist') -or [bool]$EnforceMsiRules
    $effectiveEnforceDll = ($Profile -eq 'StrictApplicationAllowlist') -or [bool]$EnforceDllRules

    if ($null -eq $AdminUserSids) {
        $AdminUserSids = @(Get-OpenPathAdministratorUserSids)
    }
    $AdminUserSids = @($AdminUserSids | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | Sort-Object -Unique)

    # The installer constructor materializes an empty v1 catalog for strict
    # mode.  Keep the public spec builder equally deterministic for callers
    # that build a policy directly, while still rejecting malformed non-null
    # catalogs below.
    if ($Profile -eq 'StrictApplicationAllowlist' -and $null -eq $ApplicationCatalog) {
        $ApplicationCatalog = [pscustomobject][ordered]@{
            schemaVersion = 1
            applications = @()
        }
    }

    $openPathRuntimePath = "$($OpenPathRoot.TrimEnd('\'))\*"
    $approvedBrowserSet = Get-OpenPathApprovedBrowserSet -ApprovedBrowsers $ApprovedBrowsers
    if ($null -eq $ClassroomApplications) {
        $ClassroomApplications = @()
    }

    if (-not (Test-OpenPathApplicationApprovalCatalog -Profile $Profile -Catalog $ApplicationCatalog)) {
        throw 'strict_catalog_invalid'
    }

    $firefoxPaths = @(
        '%PROGRAMFILES%\Mozilla Firefox\firefox.exe',
        '%PROGRAMFILES%\Mozilla Firefox\firefox.exe',
        'C:\Program Files\Mozilla Firefox\firefox.exe',
        'C:\Program Files (x86)\Mozilla Firefox\firefox.exe'
    )
    $firefoxUserWritablePaths = @(
        '%OSDRIVE%\Users\*\AppData\Local\Mozilla Firefox\firefox.exe'
    )
    $edgePaths = @(
        '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe',
        '%PROGRAMFILES%\Microsoft\Edge\Application\msedge.exe',
        'C:\Program Files\Microsoft\Edge\Application\msedge.exe',
        'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe'
    )
    $edgeUserWritablePaths = @(
        '%OSDRIVE%\Users\*\AppData\Local\Microsoft\Edge\Application\msedge.exe'
    )
    $chromePaths = @(
        '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe',
        '%PROGRAMFILES%\Google\Chrome\Application\chrome.exe',
        'C:\Program Files\Google\Chrome\Application\chrome.exe',
        'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
    )
    $chromeUserWritablePaths = @(
        '%OSDRIVE%\Users\*\AppData\Local\Google\Chrome\Application\chrome.exe'
    )
    $alwaysDeniedBrowserPaths = @(
        '%PROGRAMFILES%\BraveSoftware\Brave-Browser\Application\brave.exe',
        '%PROGRAMFILES%\BraveSoftware\Brave-Browser\Application\brave.exe',
        'C:\Program Files\BraveSoftware\Brave-Browser\Application\brave.exe',
        'C:\Program Files (x86)\BraveSoftware\Brave-Browser\Application\brave.exe',
        '%OSDRIVE%\Users\*\AppData\Local\BraveSoftware\Brave-Browser\Application\brave.exe',
        '%PROGRAMFILES%\Opera\launcher.exe',
        '%PROGRAMFILES%\Opera\launcher.exe',
        'C:\Program Files\Opera\launcher.exe',
        'C:\Program Files (x86)\Opera\launcher.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Programs\Opera\launcher.exe',
        '%PROGRAMFILES%\Opera\opera.exe',
        '%PROGRAMFILES%\Opera\opera.exe',
        'C:\Program Files\Opera\opera.exe',
        'C:\Program Files (x86)\Opera\opera.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Programs\Opera\opera.exe',
        '%PROGRAMFILES%\Opera GX\launcher.exe',
        '%PROGRAMFILES%\Opera GX\launcher.exe',
        'C:\Program Files\Opera GX\launcher.exe',
        'C:\Program Files (x86)\Opera GX\launcher.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Programs\Opera GX\launcher.exe',
        '%PROGRAMFILES%\Vivaldi\Application\vivaldi.exe',
        '%PROGRAMFILES%\Vivaldi\Application\vivaldi.exe',
        'C:\Program Files\Vivaldi\Application\vivaldi.exe',
        'C:\Program Files (x86)\Vivaldi\Application\vivaldi.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Vivaldi\Application\vivaldi.exe',
        '%PROGRAMFILES%\Tor Browser\Browser\firefox.exe',
        '%PROGRAMFILES%\Tor Browser\Browser\firefox.exe',
        'C:\Program Files\Tor Browser\Browser\firefox.exe',
        'C:\Program Files (x86)\Tor Browser\Browser\firefox.exe',
        '%PROGRAMFILES%\Chromium\Application\chrome.exe',
        '%PROGRAMFILES%\Chromium\Application\chrome.exe',
        'C:\Program Files\Chromium\Application\chrome.exe',
        'C:\Program Files (x86)\Chromium\Application\chrome.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Chromium\Application\chrome.exe',
        '%PROGRAMFILES%\Chromium\Application\chromium.exe',
        '%PROGRAMFILES%\Chromium\Application\chromium.exe',
        'C:\Program Files\Chromium\Application\chromium.exe',
        'C:\Program Files (x86)\Chromium\Application\chromium.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Chromium\Application\chromium.exe',
        '%PROGRAMFILES%\Ungoogled Chromium\Application\chrome.exe',
        '%PROGRAMFILES%\Ungoogled Chromium\Application\chrome.exe',
        'C:\Program Files\Ungoogled Chromium\Application\chrome.exe',
        'C:\Program Files (x86)\Ungoogled Chromium\Application\chrome.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Ungoogled Chromium\Application\chrome.exe',
        '%PROGRAMFILES%\Ungoogled Chromium\Application\chromium.exe',
        '%PROGRAMFILES%\Ungoogled Chromium\Application\chromium.exe',
        'C:\Program Files\Ungoogled Chromium\Application\chromium.exe',
        'C:\Program Files (x86)\Ungoogled Chromium\Application\chromium.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Ungoogled Chromium\Application\chromium.exe',
        '%PROGRAMFILES%\Floorp\floorp.exe',
        '%PROGRAMFILES%\Floorp\floorp.exe',
        'C:\Program Files\Floorp\floorp.exe',
        'C:\Program Files (x86)\Floorp\floorp.exe',
        '%OSDRIVE%\Users\*\AppData\Local\Floorp\floorp.exe',
        '%PROGRAMFILES%\Internet Explorer\iexplore.exe',
        '%PROGRAMFILES%\Internet Explorer\iexplore.exe',
        'C:\Program Files\Internet Explorer\iexplore.exe',
        'C:\Program Files (x86)\Internet Explorer\iexplore.exe'
    )
    $windowsAppsPaths = @(
        '%PROGRAMFILES%\WindowsApps\Microsoft.*\*',
        '%PROGRAMFILES%\WindowsApps\MicrosoftWindows.*\*',
        'C:\Program Files\WindowsApps\Microsoft.*\*',
        'C:\Program Files\WindowsApps\MicrosoftWindows.*\*'
    )

    $allowPaths = @('%WINDIR%\*', $openPathRuntimePath)
    if ($Profile -eq 'ManagedBrowserCompatibility') {
        $allowPaths += '%PROGRAMFILES%\*'
        $allowPaths += $windowsAppsPaths
        if ($approvedBrowserSet.Firefox) { $allowPaths += $firefoxPaths }
        if ($approvedBrowserSet.Edge) { $allowPaths += $edgePaths }
        if ($approvedBrowserSet.Chrome) { $allowPaths += $chromePaths }
    }
    $allowPaths = @($allowPaths | ForEach-Object {
            ([string]$_).Replace('%PROGRAMFILES%', '%PROGRAMFILES%').Replace('%OSDRIVE%\Users\*\AppData\Local', '%OSDRIVE%\Users\*\AppData\Local')
        } | Sort-Object -Unique)

    # Keep collection-specific baselines separate.  A path that is safe for an
    # executable is not automatically safe for scripts, installers, or DLLs.
    # Compatibility retains the historical broad executable/script contract;
    # strict mode only gives restricted users the protected OpenPath runtime
    # script root and catalog entries in their matching collection.
    $allowPathsByCollection = @{
        Exe = @('%WINDIR%\*', $openPathRuntimePath)
        Script = @($openPathRuntimePath)
        Msi = @()
        # OpenPath ships native dependencies alongside its protected runtime.
        # Keep that allowance scoped to the exact install root; never widen DLL
        # approval to all of Program Files.
        # Enabling DLL enforcement must still permit the administrator-owned
        # Windows runtime that every approved process loads.  The student
        # cannot write this root; executable/script escape surfaces remain
        # governed by their own collections and explicit denies.
        Dll = @('%WINDIR%\*', $openPathRuntimePath)
        Appx = @()
    }
    $windowsRuntimeAllowPathsByCollection = @{
        Exe = @()
        Script = @()
        Msi = @()
        Dll = @()
        Appx = @()
    }
    if ($Profile -eq 'StrictApplicationAllowlist') {
        $windowsRuntimeAllowPathsByCollection.Exe = @('%WINDIR%\*')
        $windowsRuntimeAllowPathsByCollection.Dll = @('%WINDIR%\*')
    }
    if ($Profile -eq 'ManagedBrowserCompatibility') {
        $allowPathsByCollection.Exe = @($allowPaths)
        $allowPathsByCollection.Script = @($allowPaths)
        if ($effectiveEnforceMsi) {
            $allowPathsByCollection.Msi = @('%WINDIR%\Installer\*')
            $windowsRuntimeAllowPathsByCollection.Msi = @('%WINDIR%\Installer\*')
        }
        if ($effectiveEnforceDll) {
            $windowsRuntimeAllowPathsByCollection.Dll = @('%WINDIR%\*', '%PROGRAMFILES%\*')
            $allowPathsByCollection.Dll = @(@('%WINDIR%\*', $openPathRuntimePath, '%PROGRAMFILES%\*') + $windowsAppsPaths | Sort-Object -Unique)
        }
    }

    $unapprovedBrowserDenyPaths = @()
    if (-not $approvedBrowserSet.Firefox) {
        $unapprovedBrowserDenyPaths += $firefoxPaths
    }
    $unapprovedBrowserDenyPaths += $firefoxUserWritablePaths
    if (-not $approvedBrowserSet.Edge) {
        $unapprovedBrowserDenyPaths += $edgePaths
    }
    $unapprovedBrowserDenyPaths += $edgeUserWritablePaths
    if (-not $approvedBrowserSet.Chrome) {
        $unapprovedBrowserDenyPaths += $chromePaths
    }
    $unapprovedBrowserDenyPaths += $chromeUserWritablePaths
    $unapprovedBrowserDenyPaths += $alwaysDeniedBrowserPaths
    if ($null -eq $BrowserInventory) {
        $BrowserInventory = Get-OpenPathBrowserInventory
    }
    if ($Profile -eq 'StrictApplicationAllowlist') {
        foreach ($identity in @($BrowserInventory.ExecutableIdentities)) {
            if (-not $identity -or -not $identity.ExecutablePath -or -not $identity.IsApproved) { continue }
            if ($approvedBrowserSet.ContainsKey([string]$identity.Family)) {
                $allowPaths += [string]$identity.ExecutablePath
                $allowPathsByCollection.Exe += [string]$identity.ExecutablePath
                # An approved browser is a process plus its administrator-owned
                # native DLL directory.  Keep the DLL allowance scoped to the
                # exact discovered installation root; never widen it to all of
                # Program Files.
                # Avoid provider normalization here: inventory paths are
                # Windows AppLocker paths even when the policy is unit-tested
                # under PowerShell Core on a non-Windows host.
                $browserDirectory = ([string]$identity.ExecutablePath) -replace '[\\/][^\\/]+$', ''
                if ($browserDirectory) {
                    $allowPathsByCollection.Dll += "$($browserDirectory -replace '[\\/]+$', '')\*"
                }
            }
        }
    }
    foreach ($identity in @($BrowserInventory.ExecutableIdentities)) {
        if (-not $identity -or -not $identity.ExecutablePath) { continue }
        $familyApproved = $approvedBrowserSet.ContainsKey([string]$identity.Family)
        if (-not $familyApproved) {
            $denyPath = [string]$identity.ExecutablePath
            $denyPath = $denyPath -replace '\\\d+(?:\.\d+)+\\([^\\]+\.exe)$', '\*\$1'
            $unapprovedBrowserDenyPaths += $denyPath
        }
    }
    $unapprovedBrowserDenyPaths = @($unapprovedBrowserDenyPaths |
        ForEach-Object {
            ([string]$_).Replace('%PROGRAMFILES%', '%PROGRAMFILES%').Replace('%OSDRIVE%\Users\*\AppData\Local', '%OSDRIVE%\Users\*\AppData\Local')
        } | Sort-Object -Unique)
    $unapprovedBrowserDenyAppxProducts = @()
    $unapprovedBrowserDenyPublishers = @()
    if (-not $approvedBrowserSet.Edge) {
        $unapprovedBrowserDenyAppxProducts = @(Get-OpenPathEdgeAppxProductNames)
        # Edge ships more copies of msedge.exe than the path denies name:
        # EdgeCore\<version>, EdgeCore\Optimized and Edge\Application\<version>,
        # all under the %PROGRAMFILES%\* allow. They share one signature, so deny
        # that. WebView2 is signed as MSEDGEWEBVIEW2.EXE and stays available to
        # the applications that embed it.
        $unapprovedBrowserDenyPublishers = @(
            [pscustomobject]@{
                PublisherName = 'O=MICROSOFT CORPORATION, L=REDMOND, S=WASHINGTON, C=US'
                ProductName = 'MICROSOFT EDGE'
                BinaryName = 'MSEDGE.EXE'
            }
        )
    }

    $approvedApplicationPublishers = @()
    $approvedApplicationHashes = @()
    $approvedApplicationPublishersByCollection = @{
        Exe = @(); Script = @(); Msi = @(); Dll = @(); Appx = @()
    }
    $approvedApplicationHashesByCollection = @{
        Exe = @(); Script = @(); Msi = @(); Dll = @(); Appx = @()
    }
    if ($Profile -eq 'StrictApplicationAllowlist') {
        foreach ($application in @($ApplicationCatalog.applications)) {
            $collection = Get-OpenPathApplicationCatalogCollection -Identity $application.identity
            if (-not $collection) {
                throw 'strict_catalog_invalid'
            }
            switch ([string]$application.identity.type) {
                'Path' {
                    $allowPaths += [string]$application.identity.path
                    $allowPathsByCollection[$collection] += [string]$application.identity.path
                }
                'Publisher' {
                    $publisher = [pscustomobject]@{
                        Id = [string]$application.id
                        PublisherName = [string]$application.identity.publisherName
                        ProductName = [string]$application.identity.productName
                        BinaryName = [string]$application.identity.binaryName
                    }
                    $approvedApplicationPublishers += $publisher
                    $approvedApplicationPublishersByCollection[$collection] += $publisher
                }
                'AppxPublisher' {
                    $publisher = [pscustomobject]@{
                        Id = [string]$application.id
                        PublisherName = [string]$application.identity.publisherName
                        ProductName = [string]$application.identity.productName
                        BinaryName = [string]$application.identity.binaryName
                    }
                    $approvedApplicationPublishersByCollection.Appx += $publisher
                }
                'Hash' {
                    $hash = [pscustomobject]@{
                        Id = [string]$application.id
                        Sha256 = ([string]$application.identity.sha256).ToUpperInvariant()
                        FileName = [string]$application.identity.fileName
                    }
                    $approvedApplicationHashes += $hash
                    $approvedApplicationHashesByCollection[$collection] += $hash
                }
            }
        }
        $allowPaths = @($allowPaths | Sort-Object -Unique)
        foreach ($collection in @('Exe', 'Script', 'Msi', 'Dll', 'Appx')) {
            $allowPathsByCollection[$collection] = @($allowPathsByCollection[$collection] | Sort-Object -Unique)
            $approvedApplicationPublishersByCollection[$collection] = @($approvedApplicationPublishersByCollection[$collection])
            $approvedApplicationHashesByCollection[$collection] = @($approvedApplicationHashesByCollection[$collection])
        }
    }

    if ($Profile -eq 'StrictApplicationAllowlist' -and $null -ne $WindowsRuntimeBaseline) {
        if (-not (Test-OpenPathWindowsRuntimeBaseline -Baseline $WindowsRuntimeBaseline)) {
            throw 'appcontrol_windows_runtime_baseline_invalid'
        }
        foreach ($runtimePackage in @($WindowsRuntimeBaseline.Packages)) {
            $runtimeRoot = [string]$runtimePackage.InstallLocation
            if ($runtimeRoot) {
                $runtimeAllow = $runtimeRoot.TrimEnd('\') + '\*'
                $allowPathsByCollection.Dll += $runtimeAllow
            }
        }
        $allowPathsByCollection.Dll = @($allowPathsByCollection.Dll | Sort-Object -Unique)
    }

    $classroomApplicationPublishers = @()
    if ($Profile -eq 'ManagedBrowserCompatibility') {
        $classroomIndex = 0
        foreach ($application in @($ClassroomApplications)) {
            $classroomIndex++
            if ($null -eq $application) {
                throw 'classroom_app_identity_invalid'
            }
            $publisherName = ''
            $productName = ''
            if ($application -is [System.Collections.IDictionary]) {
                if ($application.Contains('publisherName')) { $publisherName = [string]$application['publisherName'] }
                if ($application.Contains('productName')) { $productName = [string]$application['productName'] }
            }
            else {
                if ($application.PSObject.Properties['publisherName']) { $publisherName = [string]$application.publisherName }
                if ($application.PSObject.Properties['productName']) { $productName = [string]$application.productName }
            }
            $invalidIdentity = [string]::IsNullOrWhiteSpace($publisherName) -or
                [string]::IsNullOrWhiteSpace($productName) -or
                $publisherName -eq '-' -or $productName -eq '-' -or
                $publisherName -match '[*?\\]' -or $productName -match '[*?\\]' -or
                -not (Test-OpenPathPublisherOrganizationAttribute -PublisherName $publisherName) -or
                $publisherName -match '[\x00-\x1F]' -or $productName -match '[\x00-\x1F]'
            if ($invalidIdentity) {
                throw 'classroom_app_identity_invalid'
            }
            if (Test-OpenPathNeverApprovableProduct -ProductName $productName) {
                throw 'classroom_app_never_approvable'
            }
            $classroomApplicationPublishers += [pscustomobject]@{
                Id = "classroom-$classroomIndex"
                PublisherName = $publisherName
                ProductName = $productName
                BinaryName = '*'
            }
        }
    }

    $approvedAppxBrowserProducts = if ($Profile -eq 'StrictApplicationAllowlist' -and $approvedBrowserSet.Edge) {
        @(Get-OpenPathEdgeAppxProductNames)
    }
    else {
        @()
    }

    # A student can set MOZ_SAFE_MODE_RESTART=1 from a console or with setx and
    # get Firefox restarted in safe mode, without the managed extension. Only the
    # strict profile denies these: compatibility classrooms may need a console.
    $strictOnlyBlockedTools = @()
    if ($Profile -eq 'StrictApplicationAllowlist') {
        $strictOnlyBlockedTools = @(
            '%WINDIR%\System32\cmd.exe',
            '%WINDIR%\SysWOW64\cmd.exe',
            '%WINDIR%\System32\setx.exe',
            '%WINDIR%\SysWOW64\setx.exe',
            '%WINDIR%\System32\reg.exe',
            '%WINDIR%\SysWOW64\reg.exe'
        )
    }

    return [PSCustomObject]@{
        Profile = $Profile
        Mode = $Mode
        EnforcementMode = if ($Mode -eq 'AuditOnly') { 'AuditOnly' } else { 'Enabled' }
        EnforcedCollections = if ($Profile -eq 'StrictApplicationAllowlist') { @('Exe', 'Script', 'Msi', 'Appx', 'Dll') } else {
            $enforced = @('Exe', 'Script', 'Appx')
            if ($effectiveEnforceMsi) { $enforced += 'Msi' }
            if ($effectiveEnforceDll) { $enforced += 'Dll' }
            $enforced
        }
        RestrictedSid = Get-OpenPathRestrictedGroupSid
        AdminSid = 'S-1-5-32-544'
        AdminUserSids = @($AdminUserSids)
        SystemSid = 'S-1-5-18'
        ApprovedBrowsers = @($approvedBrowserSet.Keys | Sort-Object)
        AllowPaths = @($allowPaths)
        AllowPathsByCollection = $allowPathsByCollection
        WindowsRuntimeAllowPathsByCollection = $windowsRuntimeAllowPathsByCollection
        ApprovedApplicationPublishers = @($approvedApplicationPublishers)
        ApprovedApplicationHashes = @($approvedApplicationHashes)
        ApprovedApplicationPublishersByCollection = $approvedApplicationPublishersByCollection
        ApprovedApplicationHashesByCollection = $approvedApplicationHashesByCollection
        ClassroomApplicationPublishers = @($classroomApplicationPublishers)
        BrowserPluginDllPublisherNames = if ($Profile -eq 'ManagedBrowserCompatibility' -and $effectiveEnforceDll) { @(Get-OpenPathBrowserPluginDllPublisherNames) } else { @() }
        EnforceMsiRules = [bool]$effectiveEnforceMsi
        EnforceDllRules = [bool]$effectiveEnforceDll
        ApprovedAppxBrowserProducts = @($approvedAppxBrowserProducts)
        WindowsRuntimeBaseline = $WindowsRuntimeBaseline
        BrowserInventory = $BrowserInventory
        UnapprovedBrowserDenyPaths = @($unapprovedBrowserDenyPaths)
        UnapprovedBrowserDenyPublishers = @($unapprovedBrowserDenyPublishers)
        UnapprovedBrowserDenyAppxProducts = @($unapprovedBrowserDenyAppxProducts)
        AlwaysDeniedAppxProducts = @(Get-OpenPathAlwaysDeniedAppxProductNames)
        MicrosoftAppxPublisherNames = @(Get-OpenPathMicrosoftAppxPublisherNames)
        SkypeAppxPackage = if ($strictProfile) { $null } else { Get-OpenPathSkypeAppxPackageIdentity }
        BlockedWindowsTools = @(@(
            '%WINDIR%\System32\curl.exe',
            '%WINDIR%\SysWOW64\curl.exe',
            '%WINDIR%\System32\nslookup.exe',
            '%WINDIR%\SysWOW64\nslookup.exe',
            # Inbox OpenSSH client tools live under System32\OpenSSH, not directly in
            # System32, so the full real path is required for AppLocker to match them.
            '%WINDIR%\System32\OpenSSH\ssh.exe',
            '%WINDIR%\SysWOW64\OpenSSH\ssh.exe',
            '%WINDIR%\System32\OpenSSH\scp.exe',
            '%WINDIR%\SysWOW64\OpenSSH\scp.exe',
            '%WINDIR%\System32\OpenSSH\sftp.exe',
            '%WINDIR%\SysWOW64\OpenSSH\sftp.exe',
            '%OSDRIVE%\Users\*\AppData\Local\Microsoft\WindowsApps\winget.exe',
            '%PROGRAMFILES%\WindowsApps\Microsoft.DesktopAppInstaller_*\winget.exe',
            '%WINDIR%\System32\certutil.exe',
            '%WINDIR%\SysWOW64\certutil.exe',
            '%WINDIR%\System32\bitsadmin.exe',
            '%WINDIR%\SysWOW64\bitsadmin.exe',
            '%WINDIR%\System32\mshta.exe',
            '%WINDIR%\SysWOW64\mshta.exe',
            '%WINDIR%\System32\wscript.exe',
            '%WINDIR%\SysWOW64\wscript.exe',
            '%WINDIR%\System32\cscript.exe',
            '%WINDIR%\SysWOW64\cscript.exe',
            # W-1(a) IP-literal egress: with no transport-level egress floor, any
            # interpreter that can open a socket reaches an arbitrary IP and spoofs
            # the Host header to bypass the name-based whitelist. Block the inbox
            # scripting hosts that a standard user can launch from the protected
            # %WINDIR% allow path. Windows PowerShell lives under WindowsPowerShell\v1.0,
            # not directly in System32, so the full real path is required for the
            # AppLocker FilePathCondition exception to match.
            '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe',
            '%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell.exe',
            # ISE hosts the same PowerShell engine; denying only powershell.exe leaves it open.
            '%WINDIR%\System32\WindowsPowerShell\v1.0\powershell_ise.exe',
            '%WINDIR%\SysWOW64\WindowsPowerShell\v1.0\powershell_ise.exe',
            '%PROGRAMFILES%\PowerShell\7\pwsh.exe',
            '%PROGRAMFILES%\PowerShell\7\pwsh.exe',
            '%WINDIR%\System32\ftp.exe',
            '%WINDIR%\SysWOW64\ftp.exe',
            '%WINDIR%\System32\tftp.exe',
            '%WINDIR%\SysWOW64\tftp.exe',
            # Installed file-transfer / remote-shell clients open sockets to arbitrary
            # IP literals (FTP/SFTP/SSH), bypassing the name-based whitelist. The
            # default profile allows everything under %PROGRAMFILES% (both Program
            # Files roots), so deny their whole install directories explicitly.
            '%PROGRAMFILES%\FileZilla FTP Client\*',
            '%PROGRAMFILES%\WinSCP\*',
            '%PROGRAMFILES%\PuTTY\*',
            # Hole 58: inbox DLL/COM/INF loaders with no legitimate student classroom
            # use that otherwise load arbitrary user-writable DLLs or scriptlets while
            # the AppLocker Dll collection is NotConfigured in compatibility mode.
            '%WINDIR%\System32\regsvr32.exe',
            '%WINDIR%\SysWOW64\regsvr32.exe',
            '%WINDIR%\System32\odbcconf.exe',
            '%WINDIR%\SysWOW64\odbcconf.exe',
            '%WINDIR%\System32\mavinject.exe',
            '%WINDIR%\SysWOW64\mavinject.exe',
            '%WINDIR%\System32\cmstp.exe',
            '%WINDIR%\SysWOW64\cmstp.exe',
            # Hole 44/45: legacy .NET Framework and Windows code-execution LOLBins with
            # no legitimate non-admin classroom use (modern VS/.NET SDK ships its own
            # MSBuild/dotnet under %PROGRAMFILES%; Admins and SYSTEM remain Allowed).
            '%WINDIR%\Microsoft.NET\Framework\*\InstallUtil.exe',
            '%WINDIR%\Microsoft.NET\Framework64\*\InstallUtil.exe',
            '%WINDIR%\Microsoft.NET\Framework\*\RegAsm.exe',
            '%WINDIR%\Microsoft.NET\Framework64\*\RegAsm.exe',
            '%WINDIR%\Microsoft.NET\Framework\*\RegSvcs.exe',
            '%WINDIR%\Microsoft.NET\Framework64\*\RegSvcs.exe',
            '%WINDIR%\Microsoft.NET\Framework\*\MSBuild.exe',
            '%WINDIR%\Microsoft.NET\Framework64\*\MSBuild.exe',
            '%WINDIR%\Microsoft.NET\Framework\*\ieexec.exe',
            '%WINDIR%\Microsoft.NET\Framework64\*\ieexec.exe',
            '%WINDIR%\System32\PresentationHost.exe',
            '%WINDIR%\SysWOW64\PresentationHost.exe',
            '%WINDIR%\System32\msdt.exe',
            '%WINDIR%\SysWOW64\msdt.exe'
        ) + $strictOnlyBlockedTools | ForEach-Object { ([string]$_).Replace('%PROGRAMFILES%', '%PROGRAMFILES%').Replace('%OSDRIVE%\Users\*\AppData\Local', '%OSDRIVE%\Users\*\AppData\Local') } | Sort-Object -Unique)
        UserWritableDenyPaths = @(
            '%OSDRIVE%\Users\*\Downloads\*',
            '%OSDRIVE%\Users\*\Desktop\*',
            '%OSDRIVE%\Users\*\AppData\Local\Temp\*',
            # Windows Temp is writable by standard users on supported images;
            # keep the broad system-root baseline from turning it into an
            # execution escape hatch.
            '%WINDIR%\Temp\*',
            # Default Windows images also let standard users create files in
            # these %WINDIR% subtrees, which the %WINDIR%\* runtime allow would
            # otherwise make executable (the classic AppLocker bypass set).
            '%WINDIR%\Tasks\*',
            '%WINDIR%\tracing\*',
            '%WINDIR%\Registration\CRMLog\*',
            '%WINDIR%\System32\Tasks\*',
            '%WINDIR%\System32\Tasks_Migrated\*',
            '%WINDIR%\System32\Com\dmp\*',
            '%WINDIR%\System32\FxsTmp\*',
            '%WINDIR%\System32\Microsoft\Crypto\RSA\MachineKeys\*',
            '%WINDIR%\System32\spool\drivers\color\*',
            '%WINDIR%\System32\spool\PRINTERS\*',
            '%WINDIR%\System32\spool\SERVERS\*',
            '%WINDIR%\SysWOW64\Tasks\*',
            '%WINDIR%\SysWOW64\Com\dmp\*',
            '%WINDIR%\SysWOW64\FxsTmp\*',
            # The OpenPath root is allowed for its runtime, but data\ holds the
            # queues that standard users must be able to write.
            "$($OpenPathRoot.TrimEnd('\'))\data\*",
            '%REMOVABLE%\*',
            '%HOT%\*'
        )
        BrowserInventoryStatus = if ($BrowserInventory.PSObject.Properties['DiscoveryStatus']) { [string]$BrowserInventory.DiscoveryStatus } else { 'Degraded' }
        BrowserInventoryErrors = if ($BrowserInventory.PSObject.Properties['DiscoveryErrors']) { @($BrowserInventory.DiscoveryErrors) } else { @('browser inventory diagnostics unavailable') }
    }
}

function New-OpenPathFilePathRuleXml {
    <#
    .SYNOPSIS
    Generates an AppLocker FilePathRule XML fragment for a single path with optional exceptions.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$CollectionType,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [string[]]$Exceptions = @()
    )

    $id = [guid]::NewGuid().ToString()
    $escapedName = ConvertTo-OpenPathXmlAttribute -Value $Name
    $escapedSid = ConvertTo-OpenPathXmlAttribute -Value $Sid
    $escapedPath = ConvertTo-OpenPathXmlAttribute -Value $Path
    $escapedAction = ConvertTo-OpenPathXmlAttribute -Value $Action
    $xml = "      <FilePathRule Id=`"$id`" Name=`"$escapedName`" Description=`"Managed by OpenPath`" UserOrGroupSid=`"$escapedSid`" Action=`"$escapedAction`">`n"
    $xml += "        <Conditions>`n"
    $xml += "          <FilePathCondition Path=`"$escapedPath`" />`n"
    $xml += "        </Conditions>`n"
    if ($Exceptions.Count -gt 0) {
        $xml += "        <Exceptions>`n"
        foreach ($exception in $Exceptions) {
            $escapedException = ConvertTo-OpenPathXmlAttribute -Value $exception
            $xml += "          <FilePathCondition Path=`"$escapedException`" />`n"
        }
        $xml += "        </Exceptions>`n"
    }
    $xml += "      </FilePathRule>"
    return $xml
}

function New-OpenPathFilePublisherRuleXml {
    <#
    .SYNOPSIS
    Generates an AppLocker FilePublisherRule XML fragment for a publisher/product/binary triple.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$PublisherName,

        [Parameter(Mandatory = $true)]
        [string]$ProductName,

        [Parameter(Mandatory = $true)]
        [string]$BinaryName,

        [string]$LowVersion = '*',

        [string]$HighVersion = '*'
    )

    $id = [guid]::NewGuid().ToString()
    $escapedName = ConvertTo-OpenPathXmlAttribute -Value $Name
    $escapedSid = ConvertTo-OpenPathXmlAttribute -Value $Sid
    $escapedAction = ConvertTo-OpenPathXmlAttribute -Value $Action
    $escapedPublisherName = ConvertTo-OpenPathXmlAttribute -Value $PublisherName
    $escapedProductName = ConvertTo-OpenPathXmlAttribute -Value $ProductName
    $escapedBinaryName = ConvertTo-OpenPathXmlAttribute -Value $BinaryName
    $xml = "      <FilePublisherRule Id=`"$id`" Name=`"$escapedName`" Description=`"Managed by OpenPath`" UserOrGroupSid=`"$escapedSid`" Action=`"$escapedAction`">`n"
    $xml += "        <Conditions>`n"
    $xml += "          <FilePublisherCondition PublisherName=`"$escapedPublisherName`" ProductName=`"$escapedProductName`" BinaryName=`"$escapedBinaryName`">`n"
    $escapedLowVersion = ConvertTo-OpenPathXmlAttribute -Value $LowVersion
    $escapedHighVersion = ConvertTo-OpenPathXmlAttribute -Value $HighVersion
    $xml += "            <BinaryVersionRange LowSection=`"$escapedLowVersion`" HighSection=`"$escapedHighVersion`" />`n"
    $xml += "          </FilePublisherCondition>`n"
    $xml += "        </Conditions>`n"
    $xml += "      </FilePublisherRule>"
    return $xml
}

function New-OpenPathFileHashRuleXml {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Sid,
        [Parameter(Mandatory = $true)][string]$Action,
        [Parameter(Mandatory = $true)][string]$Sha256,
        [Parameter(Mandatory = $true)][string]$FileName
    )

    $id = [guid]::NewGuid().ToString()
    $escapedName = ConvertTo-OpenPathXmlAttribute -Value $Name
    $escapedSid = ConvertTo-OpenPathXmlAttribute -Value $Sid
    $escapedAction = ConvertTo-OpenPathXmlAttribute -Value $Action
    $escapedFileName = ConvertTo-OpenPathXmlAttribute -Value $FileName
    $hashData = '0x' + $Sha256.ToUpperInvariant()
    return "      <FileHashRule Id=`"$id`" Name=`"$escapedName`" Description=`"Managed by OpenPath`" UserOrGroupSid=`"$escapedSid`" Action=`"$escapedAction`">`n        <Conditions>`n          <FileHashCondition>`n            <FileHash Type=`"SHA256`" Data=`"$hashData`" SourceFileName=`"$escapedFileName`" SourceFileLength=`"0`" />`n          </FileHashCondition>`n        </Conditions>`n      </FileHashRule>"
}

function New-OpenPathAppLockerPolicyXml {
    <#
    .SYNOPSIS
    Renders a complete AppLocker policy XML document from a policy specification object.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Spec
    )

    $ruleCollections = @()
    $strictProfile = $Spec.PSObject.Properties['Profile'] -and $Spec.Profile -eq 'StrictApplicationAllowlist'
    $enforcedMsi = 'Msi' -in @($Spec.EnforcedCollections)
    $enforcedDll = 'Dll' -in @($Spec.EnforcedCollections)
    $fileCollectionTypes = @('Exe', 'Script')
    if ($enforcedMsi) { $fileCollectionTypes += 'Msi' }
    if ($enforcedDll) { $fileCollectionTypes += 'Dll' }
    foreach ($collectionType in $fileCollectionTypes) {
        $rules = @()
        $denyPaths = @($Spec.UserWritableDenyPaths)
        if ($collectionType -eq 'Exe') {
            $denyPaths += @($Spec.UnapprovedBrowserDenyPaths)
            # W-1(a): emit BlockedWindowsTools as explicit non-admin DENY rules too, not
            # only as exceptions to the %WINDIR%\* allow. Tools such as pwsh.exe live under
            # %PROGRAMFILES%\PowerShell\7\ -- covered by the %PROGRAMFILES%\* allow, which
            # does NOT receive the %WINDIR% exception list -- so without an explicit deny
            # they would still run. AppLocker evaluates Deny over Allow, so these denies
            # block the tools wherever their allow path lives.
            $denyPaths += @($Spec.BlockedWindowsTools)
        }

        foreach ($path in $denyPaths) {
            $pathId = ($path -replace '[^0-9A-Za-z]+', '-').Trim('-')
            $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType users deny $pathId" -Sid $Spec.RestrictedSid -Action 'Deny' -Path $path
        }
        if ($collectionType -eq 'Exe') {
            foreach ($publisher in @($Spec.UnapprovedBrowserDenyPublishers)) {
                $publisherId = ("$($publisher.ProductName) $($publisher.BinaryName)" -replace '[^0-9A-Za-z]+', '-').Trim('-')
                $rules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix $collectionType users deny signed $publisherId" `
                    -Sid $Spec.RestrictedSid -Action 'Deny' -PublisherName $publisher.PublisherName `
                    -ProductName $publisher.ProductName -BinaryName $publisher.BinaryName
            }
        }

        $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType administrators allow all" -Sid $Spec.AdminSid -Action 'Allow' -Path '*'
        if ($Spec.PSObject.Properties['AdminUserSids']) {
            foreach ($adminUserSid in @($Spec.AdminUserSids)) {
                $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType administrators allow user $adminUserSid" -Sid $adminUserSid -Action 'Allow' -Path '*'
            }
        }
        $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType system allow all" -Sid $Spec.SystemSid -Action 'Allow' -Path '*'

        # The Window Manager (DWM-1) and User-Mode Font Driver (UMFD-*) service
        # accounts are neither administrators nor SYSTEM.  Without the protected
        # Windows runtime base their %WINDIR% processes (DWM.EXE,
        # FONTDRVHOST.EXE) are denied at every boot of an installed machine, the
        # logon UI never comes up, and the denied-process retry storm exhausts
        # the machine.  Every enforced file collection that must start Windows
        # binaries keeps the same base as strict; the restricted-user projection
        # below still governs what non-admin users may launch.
        $windowsRuntimeBaseCollections = if ($strictProfile) { @('Exe', 'Dll') } else { @('Exe', 'Dll', 'Msi') }
        if ($collectionType -in @('Exe', 'Dll') -and $collectionType -in $windowsRuntimeBaseCollections) {
            $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType Windows runtime base" -Sid 'S-1-1-0' -Action 'Allow' -Path '%WINDIR%\*' -Exceptions @('%WINDIR%\Temp\*')
        }
        if ($collectionType -eq 'Dll' -and -not $strictProfile) {
            $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType Windows runtime base Program Files" -Sid 'S-1-1-0' -Action 'Allow' -Path '%PROGRAMFILES%\*'
        }
        if ($collectionType -eq 'Msi' -and -not $strictProfile) {
            $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType Windows Installer cache" -Sid 'S-1-1-0' -Action 'Allow' -Path '%WINDIR%\Installer\*'
        }

        $collectionAllowPaths = @($Spec.AllowPaths)
        if ($Spec.PSObject.Properties['AllowPathsByCollection'] -and $Spec.AllowPathsByCollection.ContainsKey($collectionType)) {
            $collectionAllowPaths = @($Spec.AllowPathsByCollection[$collectionType])
        }
        foreach ($path in $collectionAllowPaths) {
            $exceptions = @()
            if ($collectionType -eq 'Dll' -and $path -eq '%WINDIR%\*') {
                # The Everyone runtime base deliberately excludes the
                # user-writable Windows temp root.  Keep the same exclusion on
                # the restricted-user projection in both profiles; otherwise
                # this narrower rule would re-open the writable location.
                $exceptions = @('%WINDIR%\Temp\*')
            }
            elseif ($strictProfile -and $collectionType -eq 'Exe' -and $path -eq '%WINDIR%\*') {
                $exceptions = @('%WINDIR%\Temp\*')
                $exceptions += @($Spec.BlockedWindowsTools)
            }
            elseif ($collectionType -eq 'Exe' -and $path -eq '%WINDIR%\*') {
                $exceptions = @($Spec.BlockedWindowsTools)
            }

            $pathId = ($path -replace '[^0-9A-Za-z]+', '-').Trim('-')
            $rules += New-OpenPathFilePathRuleXml -CollectionType $collectionType -Name "$script:OpenPathAppControlRulePrefix $collectionType users allow $pathId" -Sid $Spec.RestrictedSid -Action 'Allow' -Path $path -Exceptions $exceptions
        }

        if ($Spec.PSObject.Properties['ApprovedApplicationPublishersByCollection'] -and $Spec.ApprovedApplicationPublishersByCollection.ContainsKey($collectionType)) {
            foreach ($publisher in @($Spec.ApprovedApplicationPublishersByCollection[$collectionType])) {
                $rules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix $collectionType users allow approved app $($publisher.Id)" `
                    -Sid $Spec.RestrictedSid -Action 'Allow' -PublisherName $publisher.PublisherName `
                    -ProductName $publisher.ProductName -BinaryName $publisher.BinaryName
            }
        }
        if ($Spec.PSObject.Properties['ApprovedApplicationHashesByCollection'] -and $Spec.ApprovedApplicationHashesByCollection.ContainsKey($collectionType)) {
            foreach ($hash in @($Spec.ApprovedApplicationHashesByCollection[$collectionType])) {
                $rules += New-OpenPathFileHashRuleXml -Name "$script:OpenPathAppControlRulePrefix $collectionType users allow approved app $($hash.Id)" `
                    -Sid $Spec.RestrictedSid -Action 'Allow' -Sha256 $hash.Sha256 -FileName $hash.FileName
            }
        }
        if (($collectionType -eq 'Exe' -or ($collectionType -eq 'Dll' -and $enforcedDll -and -not $strictProfile)) -and $Spec.PSObject.Properties['ClassroomApplicationPublishers']) {
            foreach ($publisher in @($Spec.ClassroomApplicationPublishers)) {
                $rules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix $collectionType users allow classroom app $($publisher.Id)" `
                    -Sid $Spec.RestrictedSid -Action 'Allow' -PublisherName $publisher.PublisherName `
                    -ProductName $publisher.ProductName -BinaryName '*' -LowVersion '*' -HighVersion '*'
            }
        }
        if ($collectionType -eq 'Dll' -and -not $strictProfile -and $Spec.PSObject.Properties['BrowserPluginDllPublisherNames']) {
            foreach ($publisherName in @($Spec.BrowserPluginDllPublisherNames)) {
                if ([string]::IsNullOrWhiteSpace([string]$publisherName)) { continue }
                $publisherId = ([string]$publisherName -replace '[^0-9A-Za-z]+', '-').Trim('-')
                $rules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix $collectionType users allow browser plugin dll $publisherId" `
                    -Sid $Spec.RestrictedSid -Action 'Allow' -PublisherName ([string]$publisherName) `
                    -ProductName '*' -BinaryName '*' -LowVersion '*' -HighVersion '*'
            }
        }

        $ruleCollections += "    <RuleCollection Type=`"$collectionType`" EnforcementMode=`"$($Spec.EnforcementMode)`">`n$($rules -join "`n")`n    </RuleCollection>"
    }

    $appxRules = @()
    foreach ($productName in @($Spec.UnapprovedBrowserDenyAppxProducts)) {
        $productId = ($productName -replace '[^0-9A-Za-z]+', '-').Trim('-')
        $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx users deny $productId" -Sid $Spec.RestrictedSid -Action 'Deny' -PublisherName '*' -ProductName $productName -BinaryName '*'
    }
    # W-2: deny the parallel-network-stack Microsoft Appx packages (WSL, Windows
    # Terminal, OpenSSH/Telnet) ahead of the Microsoft-signed allow. AppLocker
    # evaluates Deny over Allow, so these stay blocked even though the broad
    # Microsoft-signed allow below keeps the rest of the inbox/Store surface usable.
    foreach ($productName in @($Spec.AlwaysDeniedAppxProducts)) {
        $productId = ($productName -replace '[^0-9A-Za-z]+', '-').Trim('-')
        $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx users deny parallel network stack $productId" -Sid $Spec.RestrictedSid -Action 'Deny' -PublisherName '*' -ProductName $productName -BinaryName '*'
    }
    if ($strictProfile) {
        # Appx has no useful path rule. Keep recovery scoped to administrators
        # and SYSTEM, while restricted users receive only catalog publishers.
        $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx administrators allow all" -Sid $Spec.AdminSid -Action 'Allow' -PublisherName '*' -ProductName '*' -BinaryName '*'
        if ($Spec.PSObject.Properties['AdminUserSids']) {
            foreach ($adminUserSid in @($Spec.AdminUserSids)) {
                $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx administrators allow user $adminUserSid" -Sid $adminUserSid -Action 'Allow' -PublisherName '*' -ProductName '*' -BinaryName '*'
            }
        }
        $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx system allow all" -Sid $Spec.SystemSid -Action 'Allow' -PublisherName '*' -ProductName '*' -BinaryName '*'
        if ($null -ne $Spec.WindowsRuntimeBaseline -and $null -ne $Spec.WindowsRuntimeBaseline.Packages) {
            foreach ($runtimePackage in @($Spec.WindowsRuntimeBaseline.Packages)) {
                if ([string]::IsNullOrWhiteSpace([string]$runtimePackage.PublisherName) -or [string]::IsNullOrWhiteSpace([string]$runtimePackage.ProductName) -or [string]::IsNullOrWhiteSpace([string]$runtimePackage.BinaryName)) { continue }
                $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx Windows runtime $($runtimePackage.Name)" -Sid 'S-1-1-0' -Action 'Allow' -PublisherName ([string]$runtimePackage.PublisherName) -ProductName ([string]$runtimePackage.ProductName) -BinaryName ([string]$runtimePackage.BinaryName) -LowVersion '0.0.0.0' -HighVersion '*'
            }
        }
        foreach ($productName in @($Spec.ApprovedAppxBrowserProducts)) {
            if ($null -eq $Spec.WindowsRuntimeBaseline -or $null -eq $Spec.WindowsRuntimeBaseline.Packages) { continue }
            foreach ($runtimePackage in @($Spec.WindowsRuntimeBaseline.Packages)) {
                if ([string]$runtimePackage.ProductName -ne [string]$productName) { continue }
                $productId = ($productName -replace '[^0-9A-Za-z]+', '-').Trim('-')
                $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx users allow approved Edge $productId" -Sid $Spec.RestrictedSid -Action 'Allow' -PublisherName ([string]$runtimePackage.PublisherName) -ProductName ([string]$runtimePackage.ProductName) -BinaryName ([string]$runtimePackage.BinaryName) -LowVersion '0.0.0.0' -HighVersion '*'
            }
        }
        if ($Spec.PSObject.Properties['ApprovedApplicationPublishersByCollection'] -and $Spec.ApprovedApplicationPublishersByCollection.ContainsKey('Appx')) {
            foreach ($publisher in @($Spec.ApprovedApplicationPublishersByCollection.Appx)) {
                $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx users allow approved app $($publisher.Id)" -Sid $Spec.RestrictedSid -Action 'Allow' -PublisherName $publisher.PublisherName -ProductName $publisher.ProductName -BinaryName $publisher.BinaryName
            }
        }
    }
    # Allow only Microsoft-signed packaged apps (OS inbox and Store-distributed Microsoft apps).
    # AppLocker matches the complete signer distinguished name, so emit one
    # rule per real Microsoft DN.  The previous bare 'O=MICROSOFT CORPORATION'
    # value matched no inbox package (Notepad and Calculator came back
    # DeniedByDefault) while a global ProductName='*' allow would still let any
    # publisher's Appx run.  Scoping to the Microsoft signer DNs covers the
    # signed packages in compatibility mode without opening the door to
    # third-party sideloaded packages. SID S-1-1-0 (Everyone) is kept so the
    # rule applies to all users including non-admins, matching the original intent.
    if (-not $strictProfile) {
        $microsoftAppxPublisherNames = if ($Spec.PSObject.Properties['MicrosoftAppxPublisherNames']) {
            @($Spec.MicrosoftAppxPublisherNames)
        }
        else {
            @(Get-OpenPathMicrosoftAppxPublisherNames)
        }
        foreach ($publisherName in @($microsoftAppxPublisherNames)) {
            if ([string]::IsNullOrWhiteSpace([string]$publisherName)) { continue }
            $publisherId = ($publisherName -replace '[^0-9A-Za-z]+', '-').Trim('-')
            $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx users allow Microsoft signed packaged apps $publisherId" -Sid 'S-1-1-0' -Action 'Allow' -PublisherName ([string]$publisherName) -ProductName '*' -BinaryName '*'
        }
        if ($Spec.PSObject.Properties['SkypeAppxPackage'] -and $null -ne $Spec.SkypeAppxPackage) {
            $appxRules += New-OpenPathFilePublisherRuleXml -Name "$script:OpenPathAppControlRulePrefix Appx users allow inbox Skype" -Sid $Spec.RestrictedSid -Action 'Allow' -PublisherName ([string]$Spec.SkypeAppxPackage.PublisherName) -ProductName ([string]$Spec.SkypeAppxPackage.ProductName) -BinaryName '*'
        }
    }
    $ruleCollections += "    <RuleCollection Type=`"Appx`" EnforcementMode=`"$($Spec.EnforcementMode)`">`n$($appxRules -join "`n")`n    </RuleCollection>"

    $emptyCollections = [System.Collections.Generic.List[string]]::new()
    if (-not $enforcedDll) {
        [void]$emptyCollections.Add('    <RuleCollection Type="Dll" EnforcementMode="NotConfigured" />')
    }
    if (-not $enforcedMsi) {
        [void]$emptyCollections.Add('    <RuleCollection Type="Msi" EnforcementMode="NotConfigured" />')
    }
    $emptyCollectionsXml = $emptyCollections -join "`n"
    return @"
<AppLockerPolicy Version="1">
$($ruleCollections -join "`n")
$emptyCollectionsXml
</AppLockerPolicy>
"@
}

function Merge-OpenPathAppLockerPolicyXml {
    <#
    .SYNOPSIS
    Merges an OpenPath AppLocker policy into an existing policy, replacing any previously managed rules.
    .DESCRIPTION
    For each rule collection type present in the OpenPath policy, existing managed rules are removed
    from the current policy and replaced with the incoming rules. The enforcement mode is also updated.
    Unmanaged rules in the current policy are preserved unchanged.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [xml]$CurrentPolicy,

        [Parameter(Mandatory = $true)]
        [xml]$OpenPathPolicy
    )

    foreach ($sourceCollection in @($OpenPathPolicy.AppLockerPolicy.RuleCollection)) {
        if ($null -eq $sourceCollection) {
            continue
        }

        $collectionType = $sourceCollection.GetAttribute('Type')
        # A pristine local policy (Get-AppLockerPolicy -Local -Xml on a machine that has
        # never had AppLocker configured) is '<AppLockerPolicy Version="1" />' with no
        # RuleCollection children, so .RuleCollection is a scalar $null. Piping that $null
        # into Where-Object runs the filter once with $_ = $null; the $null -ne $_ guard
        # stops $null.GetAttribute(...) from throwing "You cannot call a method on a
        # null-valued expression" and aborting the installer's app-control phase.
        $targetCollection = @($CurrentPolicy.AppLockerPolicy.RuleCollection | Where-Object { $null -ne $_ -and $_.GetAttribute('Type') -eq $collectionType })[0]

        if (-not $targetCollection) {
            $targetCollection = $CurrentPolicy.ImportNode($sourceCollection, $false)
            [void]$CurrentPolicy.AppLockerPolicy.AppendChild($targetCollection)
        }

        foreach ($rule in @($targetCollection.ChildNodes)) {
            if (Test-OpenPathAppLockerRuleManaged -Rule $rule) {
                [void]$targetCollection.RemoveChild($rule)
            }
        }

        if (@($sourceCollection.ChildNodes).Count -eq 0) {
            # An empty managed collection clears stale OpenPath rules.  Preserve
            # an administrator-owned collection's enforcement mode when it still
            # contains unrelated rules; otherwise apply the source mode (for
            # example NotConfigured when leaving strict mode).
            $unmanagedRuleCount = @($targetCollection.ChildNodes | Where-Object {
                    $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and
                    -not (Test-OpenPathAppLockerRuleManaged -Rule $_)
                }).Count
            if ($unmanagedRuleCount -eq 0 -and $sourceCollection.HasAttribute('EnforcementMode')) {
                $targetCollection.SetAttribute('EnforcementMode', $sourceCollection.GetAttribute('EnforcementMode'))
            }
            continue
        }
        if ($sourceCollection.HasAttribute('EnforcementMode')) {
            $targetCollection.SetAttribute('EnforcementMode', $sourceCollection.GetAttribute('EnforcementMode'))
        }
        foreach ($rule in @($sourceCollection.ChildNodes)) {
            $importedRule = $CurrentPolicy.ImportNode($rule, $true)
            [void]$targetCollection.AppendChild($importedRule)
        }
    }

    return $CurrentPolicy
}

function Test-OpenPathAppControlAvailable {
    <#
    .SYNOPSIS
    Returns true when this host has a usable AppControl channel for the configured switch.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config = $null,

        [string]$OpenPathRoot = ''
    )

    if (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue) {
        try {
            $channel = Get-OpenPathAppControlChannel -Config $Config -OpenPathRoot $OpenPathRoot
            return [bool]($channel.Channel -ne 'None')
        }
        catch {
            return $false
        }
    }

    $requiredCommands = @('Set-AppLockerPolicy', 'Get-AppLockerPolicy')
    foreach ($command in $requiredCommands) {
        if (-not (Get-Command -Name $command -ErrorAction SilentlyContinue)) {
            return $false
        }
    }

    return $true
}

function Get-OpenPathAppLockerCollection {
    <#
    .SYNOPSIS
    Returns the first rule collection of the specified type from a parsed AppLocker policy document.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [xml]$PolicyXml,

        [Parameter(Mandatory = $true)]
        [string]$Type
    )

    # Guard against a pristine policy whose .RuleCollection is a scalar $null (see
    # Merge-OpenPathAppLockerPolicyXml): the $null -ne $_ check prevents $null.GetAttribute().
    return @($PolicyXml.AppLockerPolicy.RuleCollection | Where-Object { $null -ne $_ -and $_.GetAttribute('Type') -eq $Type })[0]
}

function Test-OpenPathAppLockerCollectionMode {
    <#
    .SYNOPSIS
    Returns true when the given rule collection has the expected enforcement mode attribute value.
    #>
    param(
        [AllowNull()]
        [object]$Collection,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedMode
    )

    if (-not $Collection) {
        return $false
    }

    return ([string]$Collection.GetAttribute('EnforcementMode') -eq $ExpectedMode)
}

function Test-OpenPathFilePathRulePresent {
    <#
    .SYNOPSIS
    Returns true when a managed file-path rule with the given action, SID, and path exists in the collection.
    #>
    param(
        [AllowNull()]
        [object]$Collection,

        [Parameter(Mandatory = $true)]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not $Collection) {
        return $false
    }

    return [bool](@($Collection.FilePathRule | Where-Object {
                $_.GetAttribute('Action') -eq $Action -and
                $_.GetAttribute('UserOrGroupSid') -eq $Sid -and
                $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $Path -and
                (Test-OpenPathAppLockerRuleManaged -Rule $_)
            }).Count -gt 0)
}

function Test-OpenPathFilePublisherRulePresent {
    <#
    .SYNOPSIS
    Returns true when a managed publisher rule with the given action, SID, publisher name, and product name exists in the collection.
    #>
    param(
        [AllowNull()]
        [object]$Collection,

        [Parameter(Mandatory = $true)]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$ProductName,

        [string]$PublisherName = $null,

        [string]$BinaryName = '*'
    )

    if (-not $Collection) {
        return $false
    }

    return [bool](@($Collection.FilePublisherRule | Where-Object {
                $null -ne $_ -and
                $_.GetAttribute('Action') -eq $Action -and
                $_.GetAttribute('UserOrGroupSid') -eq $Sid -and
                $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq $ProductName -and
                $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -eq $BinaryName -and
                (-not $PublisherName -or $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $PublisherName) -and
                (Test-OpenPathAppLockerRuleManaged -Rule $_)
            }).Count -gt 0)
}

function Test-OpenPathFileHashRulePresent {
    <#
    .SYNOPSIS
    Returns true when a managed SHA-256 file-hash rule is present in a collection.
    #>
    param(
        [AllowNull()]
        [object]$Collection,

        [Parameter(Mandatory = $true)]
        [string]$Action,

        [Parameter(Mandatory = $true)]
        [string]$Sid,

        [Parameter(Mandatory = $true)]
        [string]$Sha256,

        [Parameter(Mandatory = $true)]
        [string]$FileName
    )

    if (-not $Collection) {
        return $false
    }

    $expectedData = '0x' + $Sha256.ToUpperInvariant()
    return [bool](@($Collection.FileHashRule | Where-Object {
                $_.GetAttribute('Action') -eq $Action -and
                $_.GetAttribute('UserOrGroupSid') -eq $Sid -and
                $_.Conditions.FileHashCondition.FileHash.GetAttribute('Data') -eq $expectedData -and
                $_.Conditions.FileHashCondition.FileHash.GetAttribute('SourceFileName') -eq $FileName -and
                (Test-OpenPathAppLockerRuleManaged -Rule $_)
            }).Count -gt 0)
}

function Test-OpenPathAppIdentityServiceRunning {
    <#
    .SYNOPSIS
    Returns true when the Application Identity service is present and currently running.
    #>
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) {
        return $false
    }

    try {
        $service = Get-Service -Name AppIDSvc -ErrorAction Stop
        return ([string]$service.Status -eq 'Running')
    }
    catch {
        return $false
    }
}

function Invoke-OpenPathAppLockerPolicyEvaluation {
    param(
        [Parameter(Mandatory = $true)][string]$PolicyXml,
        [Parameter(Mandatory = $true)][string[]]$Path,
        [Parameter(Mandatory = $true)][string]$UserSid
    )

    $policyPath = Join-Path ([System.IO.Path]::GetTempPath()) "openpath-applocker-evaluation-$([guid]::NewGuid()).xml"
    try {
        Set-Content -LiteralPath $policyPath -Value $PolicyXml -Encoding UTF8 -ErrorAction Stop
        $decisions = [System.Collections.Generic.List[object]]::new()
        foreach ($candidatePath in @($Path)) {
            foreach ($decision in @(Test-AppLockerPolicy -XmlPolicy $policyPath -Path ([string]$candidatePath) -User $UserSid -ErrorAction Stop)) {
                $decisions.Add($decision)
            }
        }
        return @($decisions)
    }
    finally {
        Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue
    }
}

function Set-OpenPathAppIdentityServiceAutomatic {
    <#
    .SYNOPSIS
    Configures protected AppIDSvc for automatic start using the Windows-supported sc.exe path.
    #>
    [CmdletBinding()]
    param()

    $scCommand = Get-Command -Name 'sc.exe' -ErrorAction Stop
    # Invoke the command by name so a test/diagnostic shim (Function) and the
    # native Windows executable follow the same supported path.  Source is
    # empty for functions and would otherwise fail before sc.exe is called.
    $scOutput = @(& $scCommand.Name config AppIDSvc start= auto 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $boundedOutput = (@($scOutput | ForEach-Object { [string]$_ }) -join ' ').Trim()
        if ($boundedOutput.Length -gt 240) {
            $boundedOutput = $boundedOutput.Substring(0, 240)
        }
        throw "sc.exe could not configure AppIDSvc for automatic start (exit $LASTEXITCODE): $boundedOutput"
    }
}

function Test-OpenPathAppLockerFilterDriverRunning {
    <#
    .SYNOPSIS
    Returns true when the applockerfltr kernel filter driver is loaded.
    .DESCRIPTION
    AppLocker only blocks launches while applockerfltr is running. Its start type is
    DEMAND_START and AppIDSvc does not reliably load it after a reboot, so a loaded
    policy plus a running AppIDSvc can still enforce nothing.

    The state comes from Get-Service (which also resolves kernel drivers) because
    sc.exe query text is localized and OpenPath runs on any Windows display language.
    #>
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) {
        return $false
    }

    try {
        $driver = Get-Service -Name applockerfltr -ErrorAction Stop
        return ([string]$driver.Status -eq 'Running')
    }
    catch {
        return $false
    }
}

function Start-OpenPathAppLockerFilterDriver {
    <#
    .SYNOPSIS
    Sets applockerfltr to automatic start and loads it when it is stopped.
    #>
    [CmdletBinding()]
    param()

    $scCommand = Get-Command -Name 'sc.exe' -ErrorAction Stop
    $configOutput = @(& $scCommand.Name config applockerfltr start= auto 2>&1)
    if ($LASTEXITCODE -ne 0) {
        $boundedOutput = (@($configOutput | ForEach-Object { [string]$_ }) -join ' ').Trim()
        if ($boundedOutput.Length -gt 240) {
            $boundedOutput = $boundedOutput.Substring(0, 240)
        }
        throw "sc.exe could not configure applockerfltr for automatic start (exit $LASTEXITCODE): $boundedOutput"
    }

    if (Test-OpenPathAppLockerFilterDriverRunning) {
        return
    }

    $startOutput = @(& $scCommand.Name start applockerfltr 2>&1)
    # 1056: the driver is already running.
    if ($LASTEXITCODE -ne 0 -and $LASTEXITCODE -ne 1056) {
        $boundedOutput = (@($startOutput | ForEach-Object { [string]$_ }) -join ' ').Trim()
        if ($boundedOutput.Length -gt 240) {
            $boundedOutput = $boundedOutput.Substring(0, 240)
        }
        throw "sc.exe could not start applockerfltr (exit $LASTEXITCODE): $boundedOutput"
    }
    if (-not (Test-OpenPathAppLockerFilterDriverRunning)) {
        throw 'applockerfltr did not reach Running after sc.exe start'
    }
}

function Get-OpenPathSidString {
    param(
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value) {
        return ''
    }
    if ($Value.PSObject.Properties['Value']) {
        return [string]$Value.Value
    }
    return [string]$Value
}

function New-OpenPathAppControlTargetException {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $true)]
        [ValidateSet('group-missing', 'group-sid-unresolvable', 'group-empty', 'member-sid-unresolvable', 'member-profile-unavailable', 'target-sid-not-member')]
        [string]$Detail,

        [string]$GroupSid = '',

        [string]$TargetSid = ''
    )

    $exception = [System.InvalidOperationException]::new($Message)
    $exception.Data['OpenPathDetail'] = $Detail
    $exception.Data['OpenPathGroupSid'] = $GroupSid
    $exception.Data['OpenPathTargetSid'] = $TargetSid
    return $exception
}

function Get-OpenPathRestrictedIdentity {
    <#
    .SYNOPSIS
    Resolves a real OpenPath-Restricted group member independently of profile state.

    The AppLocker policy is scoped to the restricted group and Test-AppLockerPolicy
    needs a representative user SID. A Windows profile is deliberately not part of
    this identity contract because installation must work before first login.
    .PARAMETER TargetSid
    Selects one known restricted member when acceptance must be bound to a specific
    profileless identity; an empty value preserves representative-member discovery.
    #>
    [CmdletBinding()]
    param([string]$TargetSid = '')

    foreach ($requiredCommand in @('Get-LocalGroup', 'Get-LocalGroupMember')) {
        if (-not (Get-Command -Name $requiredCommand -ErrorAction SilentlyContinue)) {
            throw "Required AppControl target capability is unavailable: $requiredCommand"
        }
    }

    try {
        $group = Get-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction Stop
    }
    catch {
        throw (New-OpenPathAppControlTargetException -Message 'OpenPath-Restricted group is unavailable for AppControl validation' -Detail 'group-missing')
    }
    $groupSid = Get-OpenPathSidString -Value $group.SID
    if ([string]::IsNullOrWhiteSpace($groupSid)) {
        throw (New-OpenPathAppControlTargetException -Message 'OpenPath-Restricted has no resolvable SID' -Detail 'group-sid-unresolvable')
    }

    try {
        $members = @(Get-LocalGroupMember -Group 'OpenPath-Restricted' -ErrorAction Stop)
    }
    catch {
        # An unresolvable member breaks the cmdlet and is useless as a representative
        # student, so real local accounts go first.
        $memberSids = @(Get-OpenPathLocalGroupMemberSids -GroupName 'OpenPath-Restricted')
        $localSids = @(try { Get-LocalUser -ErrorAction Stop | ForEach-Object { Get-OpenPathSidString -Value $_.SID } } catch { })
        $orderedSids = @($memberSids | Where-Object { $_ -in $localSids }) + @($memberSids | Where-Object { $_ -notin $localSids })
        $members = @($orderedSids | ForEach-Object { [pscustomobject]@{ SID = $_ } })
    }
    if ($members.Count -eq 0) {
        throw (New-OpenPathAppControlTargetException -Message 'OpenPath-Restricted has no members available for AppControl validation' -Detail 'group-empty' -GroupSid $groupSid)
    }

    foreach ($member in $members) {
        $memberSid = Get-OpenPathSidString -Value $member.SID
        if ([string]::IsNullOrWhiteSpace($memberSid)) {
            continue
        }
        if (-not [string]::IsNullOrWhiteSpace($TargetSid) -and $memberSid -ne $TargetSid) {
            continue
        }
        return [PSCustomObject]@{
            GroupSid = $groupSid
            UserSid = $memberSid
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($TargetSid)) {
        throw (New-OpenPathAppControlTargetException -Message 'Requested restricted SID is not a member of OpenPath-Restricted' -Detail 'target-sid-not-member' -GroupSid $groupSid -TargetSid $TargetSid)
    }

    throw (New-OpenPathAppControlTargetException -Message 'OpenPath-Restricted members have no resolvable SID' -Detail 'member-sid-unresolvable' -GroupSid $groupSid)
}

function Get-OpenPathAppControlProfileProbeTarget {
    <#
    .SYNOPSIS
    Resolves the optional materialized, non-special profile for a restricted identity.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Identity
    )

    if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
        throw 'Required AppControl profile capability is unavailable: Get-CimInstance'
    }

    $profiles = @(Get-CimInstance -ClassName Win32_UserProfile -ErrorAction Stop)
    foreach ($profile in $profiles) {
        $profilePath = [string]$profile.LocalPath
        if ([string]$profile.SID -ne [string]$Identity.UserSid -or [string]::IsNullOrWhiteSpace($profilePath)) {
            continue
        }
        if ($profile.PSObject.Properties['Special'] -and [bool]$profile.Special) {
            return $null
        }
        if (-not [System.IO.Directory]::Exists($profilePath)) {
            return $null
        }

        return [PSCustomObject]@{
            UserSid = [string]$Identity.UserSid
            ProfilePath = $profilePath
        }
    }

    return $null
}

function Get-OpenPathAppControlProbeTarget {
    <#
    .SYNOPSIS
    Combines a required restricted identity with an optional profile-backed probe target.
    #>
    [CmdletBinding()]
    param([string]$TargetSid = '')

    $identity = Get-OpenPathRestrictedIdentity -TargetSid $TargetSid
    $profileTarget = Get-OpenPathAppControlProfileProbeTarget -Identity $identity
    $profileAvailable = ($null -ne $profileTarget)

    return [PSCustomObject]@{
        GroupSid = [string]$identity.GroupSid
        UserSid = [string]$identity.UserSid
        ProfilePath = if ($profileAvailable) { [string]$profileTarget.ProfilePath } else { '' }
        IdentityResolved = $true
        ProfileAvailable = $profileAvailable
        ValidationMode = if ($profileAvailable) { 'profile-backed' } else { 'profileless' }
    }
}

function Get-OpenPathAppControlProbeSourcePath {
    <#
    .SYNOPSIS
    Finds a stable Windows PE that can be copied into a user-writable probe path.
    #>
    [CmdletBinding()]
    param()

    $systemRoots = @()
    if (-not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
        $systemRoots += $env:SystemRoot
    }
    try {
        $systemDirectory = [Environment]::SystemDirectory
        if (-not [string]::IsNullOrWhiteSpace($systemDirectory)) {
            $systemRoots += (Split-Path -Path $systemDirectory -Parent)
        }
    }
    catch {
    }

    foreach ($systemRoot in @($systemRoots | Select-Object -Unique)) {
        foreach ($fileName in @('cmd.exe', 'where.exe')) {
            $candidate = Join-Path (Join-Path $systemRoot 'System32') $fileName
            if ([System.IO.File]::Exists($candidate)) {
                return $candidate
            }
        }
    }

    throw 'Unable to locate a stable Windows PE for AppControl validation'
}

function Get-OpenPathAppControlExistingSamplePaths {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$Paths,

        [Parameter(Mandatory = $true)]
        [string]$Label
    )

    $seenPaths = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $existingPaths = @(
        foreach ($path in @($Paths)) {
            $candidate = [string]$path
            if ([System.IO.File]::Exists($candidate) -and $seenPaths.Add($candidate)) {
                $candidate
            }
        }
    )
    if ($existingPaths.Count -eq 0) {
        throw "Unable to locate an existing $Label executable for AppControl validation"
    }

    return $existingPaths
}

function Remove-OpenPathAppControlEvaluationProbeSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$ProbeSet
    )

    $cleanupSucceeded = $true
    foreach ($probePath in @($ProbeSet.Paths)) {
        if (-not [System.IO.File]::Exists([string]$probePath)) {
            continue
        }
        try {
            [System.IO.File]::Delete([string]$probePath)
        }
        catch {
            $cleanupSucceeded = $false
            Write-OpenPathLog "Failed to remove temporary AppControl probe $probePath`: $_" -Level WARN
        }
    }

    foreach ($directoryPath in @($ProbeSet.CreatedDirectories | Sort-Object Length -Descending)) {
        if (-not [System.IO.Directory]::Exists([string]$directoryPath)) {
            continue
        }
        try {
            if (@([System.IO.Directory]::GetFileSystemEntries([string]$directoryPath)).Count -eq 0) {
                [System.IO.Directory]::Delete([string]$directoryPath)
            }
        }
        catch {
            $cleanupSucceeded = $false
            Write-OpenPathLog "Failed to remove temporary AppControl probe directory $directoryPath`: $_" -Level WARN
        }
    }

    return $cleanupSucceeded
}

function New-OpenPathAppControlEvaluationProbeSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Target,

        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [ref]$CleanupSucceeded
    )

    $sourcePath = Get-OpenPathAppControlProbeSourcePath
    if (-not [System.IO.File]::Exists($sourcePath)) {
        throw "AppControl probe source does not exist: $sourcePath"
    }

    $probePaths = [System.Collections.Generic.List[string]]::new()
    $createdDirectories = [System.Collections.Generic.List[string]]::new()
    $probeSet = [PSCustomObject]@{
        Paths = $probePaths
        CreatedDirectories = $createdDirectories
        StrictUnknownPath = ''
    }

    try {
        $probeRoot = if ($Target.ProfileAvailable) {
            [string]$Target.ProfilePath
        }
        else {
            $machineDataRoot = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) { $env:ProgramData } else { [System.IO.Path]::GetTempPath() }
            Join-Path $machineDataRoot "OpenPath\AppControlValidation\$([guid]::NewGuid().ToString('N'))"
        }
        $relativeDirectories = if ($Target.ProfileAvailable) {
            @('Downloads', 'Desktop', 'AppData\Local\Temp')
        }
        else {
            @('Downloads', 'Desktop', 'LocalAppDataTemp', 'ArbitraryWritable')
        }

        foreach ($relativeDirectory in $relativeDirectories) {
            $directoryPath = Join-Path $probeRoot $relativeDirectory
            $missingDirectories = [System.Collections.Generic.List[string]]::new()
            $currentPath = $directoryPath
            while (-not [System.IO.Directory]::Exists($currentPath)) {
                $parentPath = Split-Path -Path $currentPath -Parent
                if ([string]::IsNullOrWhiteSpace($parentPath) -or $parentPath -eq $currentPath) {
                    throw "Unable to resolve parent directory for AppControl probe: $currentPath"
                }
                $missingDirectories.Add($currentPath)
                $currentPath = $parentPath
            }

            if ($missingDirectories.Count -gt 0) {
                [System.IO.Directory]::CreateDirectory($directoryPath) | Out-Null
                foreach ($missingDirectory in $missingDirectories) {
                    $createdDirectories.Add($missingDirectory)
                }
            }

            $probePath = Join-Path $directoryPath "openpath-appcontrol-probe-$([guid]::NewGuid().ToString('N')).exe"
            [System.IO.File]::Copy($sourcePath, $probePath, $false)
            $probePaths.Add($probePath)
        }

        if ($Profile -eq 'StrictApplicationAllowlist') {
            $programFilesRoot = [string]$env:ProgramFiles
            if ([string]::IsNullOrWhiteSpace($programFilesRoot) -or -not [System.IO.Directory]::Exists($programFilesRoot)) {
                throw 'Program Files is unavailable for strict AppControl validation'
            }
            $strictDirectory = Join-Path $programFilesRoot "OpenPathUnknownProbe-$([guid]::NewGuid().ToString('N'))"
            [System.IO.Directory]::CreateDirectory($strictDirectory) | Out-Null
            $createdDirectories.Add($strictDirectory)
            $strictUnknownPath = Join-Path $strictDirectory 'future.exe'
            [System.IO.File]::Copy($sourcePath, $strictUnknownPath, $false)
            $probePaths.Add($strictUnknownPath)
            $probeSet.StrictUnknownPath = $strictUnknownPath
        }

        return $probeSet
    }
    catch {
        $cleanupResult = $true
        try {
            $cleanupResult = [bool](Remove-OpenPathAppControlEvaluationProbeSet -ProbeSet $probeSet)
        }
        catch {
            $cleanupResult = $false
        }
        if ($PSBoundParameters.ContainsKey('CleanupSucceeded')) {
            $CleanupSucceeded.Value = $cleanupResult
        }
        throw
    }
}

function Test-OpenPathAppControlEvaluationDecisionCoverage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [string[]]$RequestedPaths,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Decisions
    )

    $requested = @($RequestedPaths | ForEach-Object { [string]$_ })
    if ($requested.Count -eq 0 -or $Decisions.Count -ne $requested.Count) {
        return $false
    }

    $requestedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($requestedPath in $requested) {
        if ([string]::IsNullOrWhiteSpace($requestedPath) -or -not $requestedSet.Add($requestedPath)) {
            return $false
        }
    }

    $observedSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($decision in @($Decisions)) {
        if ($null -eq $decision -or $null -eq $decision.PSObject.Properties['FilePath']) {
            return $false
        }
        $observedPath = [string]$decision.FilePath
        if ([string]::IsNullOrWhiteSpace($observedPath) -or
            -not $requestedSet.Contains($observedPath) -or
            -not $observedSet.Add($observedPath)) {
            return $false
        }
    }

    return ($observedSet.Count -eq $requestedSet.Count)
}

function Test-OpenPathAppLockerBoundaryPolicy {
    <#
    .SYNOPSIS
    Validates that a parsed AppLocker policy contains all required OpenPath boundary rules in the expected mode.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [xml]$PolicyXml,

        [ValidateSet('AuditOnly', 'Enforced')]
        [string]$Mode = 'Enforced',

        [string[]]$ApprovedBrowsers = @('Firefox'),

        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [AllowNull()]
        [object]$ApplicationCatalog = $null,

        [AllowNull()]
        [object]$BrowserInventory = $null,

        [AllowNull()]
        [object]$WindowsRuntimeBaseline = $null,

        [AllowNull()]
        [object[]]$ClassroomApplications = @(),

        [string]$OpenPathRoot = $script:OpenPathRoot,

        [bool]$EnforceMsiRules = $false,

        [bool]$EnforceDllRules = $false
    )

    $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $OpenPathRoot -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $BrowserInventory -WindowsRuntimeBaseline $WindowsRuntimeBaseline -ClassroomApplications $ClassroomApplications -EnforceMsiRules $EnforceMsiRules -EnforceDllRules $EnforceDllRules
    $enforcedMsi = 'Msi' -in @($spec.EnforcedCollections)
    $enforcedDll = 'Dll' -in @($spec.EnforcedCollections)
    $expectedMode = $spec.EnforcementMode
    $exeCollection = Get-OpenPathAppLockerCollection -PolicyXml $PolicyXml -Type 'Exe'
    $scriptCollection = Get-OpenPathAppLockerCollection -PolicyXml $PolicyXml -Type 'Script'
    $msiCollection = Get-OpenPathAppLockerCollection -PolicyXml $PolicyXml -Type 'Msi'
    $dllCollection = Get-OpenPathAppLockerCollection -PolicyXml $PolicyXml -Type 'Dll'
    $appxCollection = Get-OpenPathAppLockerCollection -PolicyXml $PolicyXml -Type 'Appx'

    $requiredCollections = if ($Profile -eq 'StrictApplicationAllowlist') {
        @($exeCollection, $scriptCollection, $msiCollection, $dllCollection, $appxCollection)
    }
    else {
        $required = @($exeCollection, $scriptCollection, $appxCollection)
        if ($enforcedMsi) { $required += $msiCollection }
        if ($enforcedDll) { $required += $dllCollection }
        $required
    }
    foreach ($collection in $requiredCollections) {
        if (-not (Test-OpenPathAppLockerCollectionMode -Collection $collection -ExpectedMode $expectedMode)) {
            return $false
        }
    }

    $adminFileCollections = if ($Profile -eq 'StrictApplicationAllowlist') {
        @($exeCollection, $scriptCollection, $msiCollection, $dllCollection)
    }
    else {
        $adminFiles = @($exeCollection, $scriptCollection)
        if ($enforcedMsi) { $adminFiles += $msiCollection }
        if ($enforcedDll) { $adminFiles += $dllCollection }
        $adminFiles
    }
    foreach ($collection in $adminFileCollections) {
        foreach ($sid in @($spec.AdminSid, $spec.SystemSid)) {
            if (-not (Test-OpenPathFilePathRulePresent -Collection $collection -Action 'Allow' -Sid $sid -Path '*')) {
                return $false
            }
        }
    }

    if ($Profile -eq 'StrictApplicationAllowlist') {
        foreach ($collection in @($exeCollection, $dllCollection)) {
            $runtimeBaseRules = @($collection.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })
            if ($runtimeBaseRules.Count -ne 1) { return $false }
            $exceptions = @($runtimeBaseRules[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
            if ($exceptions.Count -ne 1 -or $exceptions[0] -ne '%WINDIR%\Temp\*') { return $false }
        }
        foreach ($sid in @($spec.AdminSid, $spec.SystemSid)) {
            if (-not (Test-OpenPathFilePublisherRulePresent -Collection $appxCollection -Action 'Allow' -Sid $sid -ProductName '*' -PublisherName '*' -BinaryName '*')) {
                return $false
            }
        }
        foreach ($productName in @($spec.ApprovedAppxBrowserProducts)) {
            $runtimePackage = if ($null -ne $spec.WindowsRuntimeBaseline) {
                @($spec.WindowsRuntimeBaseline.Packages | Where-Object { [string]$_.ProductName -eq [string]$productName })[0]
            }
            if ($null -eq $runtimePackage -or
                -not (Test-OpenPathFilePublisherRulePresent -Collection $appxCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName ([string]$runtimePackage.ProductName) -PublisherName ([string]$runtimePackage.PublisherName) -BinaryName ([string]$runtimePackage.BinaryName))) {
                return $false
            }
        }

        # Strict mode must be default-deny for arbitrary managed locations and
        # packaged apps.  A brand-specific deny would not prove the invariant.
        if (@($exeCollection.FilePathRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%PROGRAMFILES%\*'
                }).Count -gt 0) {
            return $false
        }
        if (@($appxCollection.FilePublisherRule | Where-Object {
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -in @('S-1-1-0', $spec.RestrictedSid) -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -match 'O=MICROSOFT CORPORATION' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*'
                }).Count -gt 0) {
            return $false
        }

        foreach ($application in @($ApplicationCatalog.applications)) {
            $collection = Get-OpenPathApplicationCatalogCollection -Identity $application.identity
            $targetCollection = switch ($collection) {
                'Exe' { $exeCollection }
                'Script' { $scriptCollection }
                'Msi' { $msiCollection }
                'Dll' { $dllCollection }
                'Appx' { $appxCollection }
                default { $null }
            }
            if (-not $targetCollection) {
                return $false
            }
            switch ([string]$application.identity.type) {
                'Path' {
                    if (-not (Test-OpenPathFilePathRulePresent -Collection $targetCollection -Action 'Allow' -Sid $spec.RestrictedSid -Path ([string]$application.identity.path))) {
                        return $false
                    }
                }
                'Publisher' {
                    if (-not (Test-OpenPathFilePublisherRulePresent -Collection $targetCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName ([string]$application.identity.productName) -PublisherName ([string]$application.identity.publisherName) -BinaryName ([string]$application.identity.binaryName))) {
                        return $false
                    }
                }
                'AppxPublisher' {
                    if (-not (Test-OpenPathFilePublisherRulePresent -Collection $targetCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName ([string]$application.identity.productName) -PublisherName ([string]$application.identity.publisherName) -BinaryName ([string]$application.identity.binaryName))) {
                        return $false
                    }
                }
                'Hash' {
                    if (-not (Test-OpenPathFileHashRulePresent -Collection $targetCollection -Action 'Allow' -Sid $spec.RestrictedSid -Sha256 ([string]$application.identity.sha256) -FileName ([string]$application.identity.fileName))) {
                        return $false
                    }
                }
            }
        }
    }

    if ($Profile -eq 'ManagedBrowserCompatibility') {
        # Compatibility keeps the same Everyone protected Windows runtime base
        # as strict.  DWM (DWM-1) and FONTDRVHOST (UMFD-*) run as service SIDs
        # that are neither administrators nor SYSTEM, so a policy without the
        # base denies them at logon and leaves the machine with no desktop.
        $runtimeBaseRules = @($exeCollection.FilePathRule | Where-Object {
                $_.GetAttribute('Action') -eq 'Allow' -and
                $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
            })
        if ($runtimeBaseRules.Count -ne 1) { return $false }
        $runtimeBaseExceptions = @($runtimeBaseRules[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
        if ($runtimeBaseExceptions.Count -ne 1 -or $runtimeBaseExceptions[0] -ne '%WINDIR%\Temp\*') { return $false }

        if ($enforcedMsi) {
            if (-not (Test-OpenPathFilePathRulePresent -Collection $msiCollection -Action 'Allow' -Sid 'S-1-1-0' -Path '%WINDIR%\Installer\*')) { return $false }
            if (-not (Test-OpenPathFilePathRulePresent -Collection $msiCollection -Action 'Allow' -Sid $spec.RestrictedSid -Path '%WINDIR%\Installer\*')) { return $false }
            foreach ($forbiddenPath in @('%WINDIR%\*', '%PROGRAMFILES%\*')) {
                $forbiddenRules = @($msiCollection.FilePathRule | Where-Object {
                        $null -ne $_ -and
                        $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                        $_.Conditions.FilePathCondition.GetAttribute('Path') -eq $forbiddenPath
                    })
                if ($forbiddenRules.Count -gt 0) { return $false }
            }
        }

        if ($enforcedDll) {
            $dllRuntimeBaseRules = @($dllCollection.FilePathRule | Where-Object {
                    $null -ne $_ -and
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*'
                })
            if ($dllRuntimeBaseRules.Count -ne 1) { return $false }
            $dllRuntimeBaseExceptions = @($dllRuntimeBaseRules[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
            if ($dllRuntimeBaseExceptions.Count -ne 1 -or $dllRuntimeBaseExceptions[0] -ne '%WINDIR%\Temp\*') { return $false }
            if (-not (Test-OpenPathFilePathRulePresent -Collection $dllCollection -Action 'Allow' -Sid 'S-1-1-0' -Path '%PROGRAMFILES%\*')) { return $false }

            foreach ($path in @($spec.AllowPathsByCollection.Dll)) {
                if (-not (Test-OpenPathFilePathRulePresent -Collection $dllCollection -Action 'Allow' -Sid $spec.RestrictedSid -Path ([string]$path))) { return $false }
            }
            $restrictedDllWindirRules = @($dllCollection.FilePathRule | Where-Object {
                    $null -ne $_ -and
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePathCondition.GetAttribute('Path') -eq '%WINDIR%\*' -and
                    (Test-OpenPathAppLockerRuleManaged -Rule $_)
                })
            if ($restrictedDllWindirRules.Count -ne 1) { return $false }
            $restrictedDllWindirExceptions = @($restrictedDllWindirRules[0].Exceptions.FilePathCondition | ForEach-Object { $_.GetAttribute('Path') })
            if ($restrictedDllWindirExceptions.Count -ne 1 -or $restrictedDllWindirExceptions[0] -ne '%WINDIR%\Temp\*') { return $false }

            foreach ($publisherName in @($spec.BrowserPluginDllPublisherNames)) {
                if (-not (Test-OpenPathFilePublisherRulePresent -Collection $dllCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName '*' -PublisherName ([string]$publisherName) -BinaryName '*')) { return $false }
                $matchingPluginRules = @($dllCollection.FilePublisherRule | Where-Object {
                        $null -ne $_ -and
                        $_.GetAttribute('Action') -eq 'Allow' -and
                        $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq [string]$publisherName -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq '*' -and
                        $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -eq '*' -and
                        (Test-OpenPathAppLockerRuleManaged -Rule $_)
                    })
                $hasFullPluginVersionRange = $false
                foreach ($matchingRule in $matchingPluginRules) {
                    $versionRange = $matchingRule.Conditions.FilePublisherCondition.BinaryVersionRange
                    if ($null -ne $versionRange -and
                        $versionRange.GetAttribute('LowSection') -eq '*' -and
                        $versionRange.GetAttribute('HighSection') -eq '*') {
                        $hasFullPluginVersionRange = $true
                    }
                }
                if (-not $hasFullPluginVersionRange) { return $false }
            }

            if ($spec.PSObject.Properties['ClassroomApplicationPublishers']) {
                foreach ($publisher in @($spec.ClassroomApplicationPublishers)) {
                    if (-not (Test-OpenPathFilePublisherRulePresent -Collection $dllCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName $publisher.ProductName -PublisherName $publisher.PublisherName -BinaryName '*')) { return $false }
                    $matchingClassroomRules = @($dllCollection.FilePublisherRule | Where-Object {
                            $null -ne $_ -and
                            $_.GetAttribute('Action') -eq 'Allow' -and
                            $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                            $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq $publisher.ProductName -and
                            $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $publisher.PublisherName -and
                            $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -eq '*' -and
                            (Test-OpenPathAppLockerRuleManaged -Rule $_)
                        })
                    $hasFullClassroomDllRange = $false
                    foreach ($matchingRule in $matchingClassroomRules) {
                        $versionRange = $matchingRule.Conditions.FilePublisherCondition.BinaryVersionRange
                        if ($null -ne $versionRange -and
                            $versionRange.GetAttribute('LowSection') -eq '*' -and
                            $versionRange.GetAttribute('HighSection') -eq '*') {
                            $hasFullClassroomDllRange = $true
                        }
                    }
                    if (-not $hasFullClassroomDllRange) { return $false }
                }
            }
        }

        if (-not $enforcedMsi -and $null -ne $msiCollection) {
            foreach ($rule in @($msiCollection.ChildNodes)) {
                if ($null -ne $rule -and $rule.NodeType -eq [System.Xml.XmlNodeType]::Element -and
                    (Test-OpenPathAppLockerRuleManaged -Rule $rule)) {
                    return $false
                }
            }
        }
        if (-not $enforcedDll -and $null -ne $dllCollection) {
            foreach ($rule in @($dllCollection.ChildNodes)) {
                if ($null -ne $rule -and $rule.NodeType -eq [System.Xml.XmlNodeType]::Element -and
                    (Test-OpenPathAppLockerRuleManaged -Rule $rule)) {
                    return $false
                }
            }
        }

        # AppLocker matches the complete signer distinguished name.  Every
        # Microsoft DN must be present so the inbox/Store Microsoft packaged
        # apps (Notepad, Calculator) stay runnable for restricted users.
        foreach ($publisherName in @($spec.MicrosoftAppxPublisherNames)) {
            if (-not (Test-OpenPathFilePublisherRulePresent -Collection $appxCollection -Action 'Allow' -Sid 'S-1-1-0' -ProductName '*' -PublisherName ([string]$publisherName))) {
                return $false
            }
        }
        if ($spec.PSObject.Properties['SkypeAppxPackage'] -and $null -ne $spec.SkypeAppxPackage) {
            $skype = $spec.SkypeAppxPackage
            if (-not (Test-OpenPathFilePublisherRulePresent -Collection $appxCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName ([string]$skype.ProductName) -PublisherName ([string]$skype.PublisherName) -BinaryName '*')) {
                return $false
            }
            $skypeRules = @($appxCollection.FilePublisherRule | Where-Object {
                    $null -ne $_ -and
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq [string]$skype.PublisherName
                })
            if (@($skypeRules | Where-Object {
                        $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -ne [string]$skype.ProductName -or
                        $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -ne '*'
                    }).Count -gt 0) {
                return $false
            }
        }
    }

    if ($Profile -eq 'ManagedBrowserCompatibility' -and $spec.PSObject.Properties['ClassroomApplicationPublishers']) {
        foreach ($publisher in @($spec.ClassroomApplicationPublishers)) {
            if (-not (Test-OpenPathFilePublisherRulePresent -Collection $exeCollection -Action 'Allow' -Sid $spec.RestrictedSid -ProductName $publisher.ProductName -PublisherName $publisher.PublisherName -BinaryName '*')) {
                return $false
            }
            $matchingRules = @($exeCollection.FilePublisherRule | Where-Object {
                    $null -ne $_ -and
                    $_.GetAttribute('Action') -eq 'Allow' -and
                    $_.GetAttribute('UserOrGroupSid') -eq $spec.RestrictedSid -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('ProductName') -eq $publisher.ProductName -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('PublisherName') -eq $publisher.PublisherName -and
                    $_.Conditions.FilePublisherCondition.GetAttribute('BinaryName') -eq '*' -and
                    (Test-OpenPathAppLockerRuleManaged -Rule $_)
                })
            $hasFullVersionRange = $false
            foreach ($matchingRule in $matchingRules) {
                $versionRange = $matchingRule.Conditions.FilePublisherCondition.BinaryVersionRange
                if ($null -ne $versionRange -and
                    $versionRange.GetAttribute('LowSection') -eq '*' -and
                    $versionRange.GetAttribute('HighSection') -eq '*') {
                    $hasFullVersionRange = $true
                }
            }
            if (-not $hasFullVersionRange) {
                return $false
            }
        }
    }

    foreach ($productName in @($spec.AlwaysDeniedAppxProducts)) {
        if (-not (Test-OpenPathFilePublisherRulePresent -Collection $appxCollection -Action 'Deny' -Sid $spec.RestrictedSid -ProductName $productName)) {
            return $false
        }
    }

    # A policy written before a user-writable location joined the deny set must
    # read as invalid so the watchdog re-applies it; otherwise the location stays
    # executable on already-installed machines.
    $userWritableDenyCollections = @($exeCollection, $scriptCollection)
    if ($enforcedMsi) { $userWritableDenyCollections += $msiCollection }
    if ($enforcedDll) { $userWritableDenyCollections += $dllCollection }
    foreach ($collection in $userWritableDenyCollections) {
        foreach ($path in @($spec.UserWritableDenyPaths)) {
            if (-not (Test-OpenPathFilePathRulePresent -Collection $collection -Action 'Deny' -Sid $spec.RestrictedSid -Path $path)) {
                return $false
            }
        }
    }

    # Same for the blocked inbox tools: a policy written before a tool joined
    # BlockedWindowsTools (for example powershell_ise.exe) must be re-applied,
    # or the tool stays runnable for students on already-installed machines.
    foreach ($path in @($spec.BlockedWindowsTools)) {
        if (-not (Test-OpenPathFilePathRulePresent -Collection $exeCollection -Action 'Deny' -Sid $spec.RestrictedSid -Path $path)) {
            return $false
        }
    }

    $approvedSet = Get-OpenPathApprovedBrowserSet -ApprovedBrowsers $ApprovedBrowsers
    if (-not $approvedSet.Edge) {
        foreach ($path in @($spec.UnapprovedBrowserDenyPaths | Where-Object { $_ -match '\\Microsoft\\Edge\\Application\\msedge\.exe$' })) {
            if (-not (Test-OpenPathFilePathRulePresent -Collection $exeCollection -Action 'Deny' -Sid $spec.RestrictedSid -Path $path)) {
                return $false
            }
        }
        # A policy written before the signature deny existed must be re-applied, or
        # the EdgeCore copies stay runnable on already-installed machines.
        foreach ($publisher in @($spec.UnapprovedBrowserDenyPublishers)) {
            if (-not (Test-OpenPathFilePublisherRulePresent -Collection $exeCollection -Action 'Deny' -Sid $spec.RestrictedSid -ProductName $publisher.ProductName -PublisherName $publisher.PublisherName -BinaryName $publisher.BinaryName)) {
                return $false
            }
        }
        foreach ($productName in @($spec.UnapprovedBrowserDenyAppxProducts)) {
            if (-not (Test-OpenPathFilePublisherRulePresent -Collection $appxCollection -Action 'Deny' -Sid $spec.RestrictedSid -ProductName $productName)) {
                return $false
            }
        }
    }

    return $true
}

function ConvertTo-OpenPathAppControlComparablePolicyXml {
    param(
        [AllowNull()][AllowEmptyString()][string]$PolicyXml = '',
        [string[]]$Types = @('Exe', 'Script', 'Appx', 'Msi', 'Dll')
    )

    if ([string]::IsNullOrWhiteSpace($PolicyXml)) { return '' }
    try {
        $document = New-Object System.Xml.XmlDocument
        $document.LoadXml($PolicyXml)
    }
    catch { return '' }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($type in @($Types)) {
        $collection = @($document.AppLockerPolicy.RuleCollection | Where-Object {
                $null -ne $_ -and $_.NodeType -eq [System.Xml.XmlNodeType]::Element -and $_.GetAttribute('Type') -eq [string]$type
            } | Select-Object -First 1)
        if ($collection.Count -eq 0) {
            [void]$lines.Add("$type|missing")
            continue
        }
        $mode = [string]$collection[0].GetAttribute('EnforcementMode')
        $elementChildCount = @($collection[0].ChildNodes | Where-Object {
                $null -ne $_ -and $_.NodeType -eq [System.Xml.XmlNodeType]::Element
            }).Count
        if ($mode -eq 'NotConfigured' -and $elementChildCount -eq 0) {
            [void]$lines.Add("$type|missing")
            continue
        }
        $rules = [System.Collections.Generic.List[string]]::new()
        foreach ($child in @($collection[0].ChildNodes)) {
            if ($null -eq $child -or $child.NodeType -ne [System.Xml.XmlNodeType]::Element) { continue }
            $clone = $child.CloneNode($true)
            if ($clone.HasAttribute('Id')) { [void]$clone.RemoveAttribute('Id') }
            [void]$rules.Add((ConvertTo-OpenPathCanonicalXmlNode -Node $clone))
        }
        $sorted = $rules.ToArray()
        [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
        [void]$lines.Add("$type|$mode|" + ($sorted -join "`n"))
    }
    return ($lines -join "`n---`n")
}

function Get-OpenPathAppControlResolvedEnforcementRules {
    [CmdletBinding()]
    param(
        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [string]$OpenPathRoot = $script:OpenPathRoot
    )

    $msiRulesEnabled = $Profile -eq 'StrictApplicationAllowlist'
    $dllRulesEnabled = $Profile -eq 'StrictApplicationAllowlist'
    if (-not $msiRulesEnabled -or -not $dllRulesEnabled) {
        $installedConfig = $null
        if (Get-Command -Name 'Get-OpenPathAppControlInstalledConfig' -ErrorAction SilentlyContinue) {
            try { $installedConfig = Get-OpenPathAppControlInstalledConfig -OpenPathRoot $OpenPathRoot } catch { $installedConfig = $null }
        }
        if ($null -ne $installedConfig -and (Get-Command -Name 'Get-OpenPathAppControlIntent' -ErrorAction SilentlyContinue)) {
            try {
                $resolvedIntent = Get-OpenPathAppControlIntent -Config $installedConfig -OpenPathRoot $OpenPathRoot
                if ($null -ne $resolvedIntent) {
                    if ($resolvedIntent.PSObject.Properties['MsiRulesEnabled']) { $msiRulesEnabled = [bool]$resolvedIntent.MsiRulesEnabled }
                    if ($resolvedIntent.PSObject.Properties['DllRulesEnabled']) { $dllRulesEnabled = [bool]$resolvedIntent.DllRulesEnabled }
                }
            }
            catch { }
        }
    }
    return [pscustomobject][ordered]@{
        MsiRulesEnabled = [bool]$msiRulesEnabled
        DllRulesEnabled = [bool]$dllRulesEnabled
    }
}

function Get-OpenPathNonAdminAppControlHealth {
    <#
    .SYNOPSIS
    Returns a structured health snapshot for the OpenPath non-admin AppLocker boundary.
    .DESCRIPTION
    Observes capability, restricted-target, service, local-policy, effective-policy, and
    runtime-evaluation state independently. Reason codes are stable contract values; the
    detailed paths and exceptions remain in the existing operational log messages.
    The appcontrol_runtime_evaluation_failed code identifies an available runtime evaluator
    that could not complete a trustworthy observation.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('AuditOnly', 'Enforced')]
        [string]$Mode = 'Enforced',

        [string[]]$ApprovedBrowsers = @('Firefox'),

        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [AllowNull()]
        [object]$ApplicationCatalog = $null,

        [string]$TargetSid = '',

        [AllowNull()]
        [object]$WindowsRuntimeBaseline = $null,

        [AllowNull()]
        [object[]]$ClassroomApplications = @(),

        [string]$IgnoreTransactionId = '',

        [string]$OpenPathRoot = $script:OpenPathRoot,

        [bool]$EnforceMsiRules = $false,

        [bool]$EnforceDllRules = $false
    )

    $enforcementRules = Get-OpenPathAppControlResolvedEnforcementRules -Profile $Profile -OpenPathRoot $OpenPathRoot
    $resolvedEnforceMsiRules = if ($PSBoundParameters.ContainsKey('EnforceMsiRules')) { [bool]$EnforceMsiRules } else { [bool]$enforcementRules.MsiRulesEnabled }
    $resolvedEnforceDllRules = if ($PSBoundParameters.ContainsKey('EnforceDllRules')) { [bool]$EnforceDllRules } else { [bool]$enforcementRules.DllRulesEnabled }

    if (-not (Test-OpenPathApplicationApprovalCatalog -Profile $Profile -Catalog $ApplicationCatalog)) {
        return [pscustomobject][ordered]@{
            Healthy = $false
            Mode = $Mode
            Profile = $Profile
            ReasonCodes = @('strict_catalog_invalid')
            CapabilityAvailable = $false
            RestrictedTargetValid = $false
            AppIdentityServiceRunning = $false
            LocalPolicyPresent = $false
            LocalPolicyValid = $false
            EffectivePolicyPresent = $false
            EffectivePolicyValid = $false
            RuntimeEvaluationAvailable = $false
            RuntimeBoundaryValid = $false
            WindowsRuntimeBaselineValid = $false
            WindowsRuntimeValid = $false
            TransactionState = 'unknown'
            PendingRecovery = @()
            ExpectedProfile = $Profile
            RestrictedTargetDetail = 'not-observed'
            GroupSid = ''; TargetSid = ''; ProfilePath = ''
            Expected = [pscustomobject]@{}
            Observed = [pscustomobject]@{}
            CleanupAttempted = 'not-observed'; CleanupSucceeded = 'not-observed'
        }
    }

    $reasonCodes = [System.Collections.Generic.List[string]]::new()
    $addReasonCode = {
        param([string]$Code)
        if (-not $reasonCodes.Contains($Code)) {
            [void]$reasonCodes.Add($Code)
        }
    }

    $browserInventory = Get-OpenPathBrowserInventory
    if ($Profile -eq 'StrictApplicationAllowlist' -and
        (-not $browserInventory -or $browserInventory.DiscoveryStatus -ne 'Complete')) {
        & $addReasonCode 'appcontrol_browser_inventory_degraded'
    }

    $capabilityAvailable = $false
    $restrictedTargetValid = $false
    $appIdentityServiceRunning = $false
    $filterDriverRunning = $false
    $localPolicyPresent = $false
    $localPolicyValid = $false
    $effectivePolicyPresent = $false
    $effectivePolicyValid = $false
    $runtimeEvaluationAvailable = $false
    $runtimeBoundaryValid = $false
    $probeCleanupSucceeded = $true
    $probeCleanupAttempted = $false
    $probeTarget = $null
    $probeTargetError = $null
    $restrictedTargetDetail = 'not-observed'
    $identityResolved = $false
    $profileAvailable = $false
    $validationMode = 'not-observed'
    $groupSid = ''
    $resolvedTargetSid = ''
    $profilePath = ''
    $runtimeDecisions = [System.Collections.Generic.List[object]]::new()
    $windowsRuntimeBaseline = $null
    $windowsRuntimeBaselineValid = $Profile -ne 'StrictApplicationAllowlist'
    $pendingRecovery = @()
    if (Get-Command -Name 'Get-OpenPathAppControlPendingRecovery' -ErrorAction SilentlyContinue) {
        try {
            $pendingRecovery = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot |
                Where-Object { [string]$_.TransactionId -ne $IgnoreTransactionId })
            if ($pendingRecovery.Count -gt 0) {
                & $addReasonCode 'appcontrol_recovery_required'
            }
        }
        catch {
            $pendingRecovery = @([pscustomobject]@{ State = 'recovery-required'; ReasonCodes = @('appcontrol_recovery_required') })
            & $addReasonCode 'appcontrol_recovery_required'
        }
    }
    elseif ($Profile -eq 'StrictApplicationAllowlist') {
        & $addReasonCode 'appcontrol_recovery_check_unavailable'
    }

    $channelResult = Get-OpenPathAppControlChannelForRoot -OpenPathRoot $OpenPathRoot
    if ([string]$channelResult.Channel.Channel -eq 'Mdm') {
        $capabilityAvailable = $true
        $restrictedTargetValid = $true
        $identityResolved = $true
        $validationMode = 'mdm'
        $appIdentityServiceRunning = [bool](Test-OpenPathAppIdentityServiceRunning)
        if (-not $appIdentityServiceRunning) {
            & $addReasonCode 'appcontrol_appidsvc_not_running'
        }
        $localPolicyText = ''
        $readError = ''
        try {
            $localPolicyText = [string](Get-OpenPathAppControlMdmPolicyXmlRaw -OpenPathRoot $OpenPathRoot)
        }
        catch {
            $readError = [string]$_
            Write-OpenPathLog "AppControl MDM policy read failed: $_" -Level WARN
        }
        $policyMatchesDesired = $false
        if ([string]::IsNullOrWhiteSpace($localPolicyText)) {
            & $addReasonCode 'appcontrol_mdm_policy_absent'
        }
        else {
            $localPolicyPresent = $true
            try {
                $localPolicyXml = [xml]$localPolicyText
                if ($Profile -eq 'StrictApplicationAllowlist') {
                    if (-not (Get-Command -Name 'Get-OpenPathWindowsRuntimeBaseline' -ErrorAction SilentlyContinue)) {
                        throw 'appcontrol_windows_runtime_inventory_failed'
                    }
                    if ($null -eq $WindowsRuntimeBaseline) {
                        $WindowsRuntimeBaseline = Get-OpenPathWindowsRuntimeBaseline
                    }
                    $windowsRuntimeBaseline = $WindowsRuntimeBaseline
                    $windowsRuntimeBaselineValid = [bool](Test-OpenPathWindowsRuntimeBaseline -Baseline $windowsRuntimeBaseline)
                    if (-not $windowsRuntimeBaselineValid) {
                        throw 'appcontrol_windows_runtime_inventory_failed'
                    }
                }
                $localPolicyValid = [bool](Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $localPolicyXml -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $browserInventory -WindowsRuntimeBaseline $windowsRuntimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -EnforceMsiRules $resolvedEnforceMsiRules -EnforceDllRules $resolvedEnforceDllRules)
                if ($Profile -eq 'StrictApplicationAllowlist' -and $windowsRuntimeBaselineValid) {
                    $localPolicyValid = $localPolicyValid -and [bool](Test-OpenPathWindowsRuntimePolicy -WindowsRuntimeBaseline $windowsRuntimeBaseline -PolicyXml $localPolicyXml)
                }
                $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $OpenPathRoot -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $browserInventory -WindowsRuntimeBaseline $windowsRuntimeBaseline -ClassroomApplications $ClassroomApplications -EnforceMsiRules $resolvedEnforceMsiRules -EnforceDllRules $resolvedEnforceDllRules
                $desiredPolicyXml = New-OpenPathAppLockerPolicyXml -Spec $spec
                $expectedComparable = ConvertTo-OpenPathAppControlComparablePolicyXml -PolicyXml ([string]$desiredPolicyXml)
                $actualComparable = ConvertTo-OpenPathAppControlComparablePolicyXml -PolicyXml ([string]$localPolicyText)
                $policyMatchesDesired = ($expectedComparable -ne '') -and [string]::Equals($expectedComparable, $actualComparable, [System.StringComparison]::Ordinal)
                if (-not $policyMatchesDesired) {
                    & $addReasonCode 'appcontrol_mdm_policy_mismatch'
                }
                if (-not $localPolicyValid) {
                    & $addReasonCode 'appcontrol_local_policy_invalid'
                    if ($Profile -eq 'StrictApplicationAllowlist') {
                        & $addReasonCode 'strict_required_rule_missing'
                    }
                }
                $effectivePolicyPresent = $localPolicyPresent
                $effectivePolicyValid = $localPolicyValid -and $policyMatchesDesired
            }
            catch {
                $localPolicyValid = $false
                & $addReasonCode 'appcontrol_mdm_policy_mismatch'
                if ($Profile -eq 'StrictApplicationAllowlist') {
                    & $addReasonCode 'strict_required_rule_missing'
                }
                Write-OpenPathLog "AppControl MDM policy validation failed: $_" -Level WARN
            }
        }
        if ($readError) {
            & $addReasonCode 'appcontrol_mdm_policy_absent'
        }
        $runtimeEvaluationAvailable = [bool](Get-Command -Name 'Test-AppLockerPolicy' -ErrorAction SilentlyContinue)
        if (-not $runtimeEvaluationAvailable) {
            & $addReasonCode 'appcontrol_running_apps_not_closed'
        }
        $engineSignal = [pscustomobject][ordered]@{ Signal = 'unknown'; EventIds = @() }
        if (Get-Command -Name 'Get-OpenPathAppLockerEngineSignal' -ErrorAction SilentlyContinue) {
            try {
                $lastApplyUtc = Get-OpenPathAppControlLastApplyUtc -OpenPathRoot $OpenPathRoot
                $engineSignal = Get-OpenPathAppLockerEngineSignal -SinceUtc $lastApplyUtc
                if ([string]$engineSignal.Signal -eq 'ignored') {
                    Write-OpenPathLog 'AppControl engine reports this Windows ignores the policy (event 8008)' -Level WARN
                }
            }
            catch { }
        }
        $runtimeBoundaryValid = [bool]($localPolicyValid -and $policyMatchesDesired)
        $healthy = [bool]($capabilityAvailable -and $appIdentityServiceRunning -and $localPolicyPresent -and $localPolicyValid -and $policyMatchesDesired -and $pendingRecovery.Count -eq 0 -and ($Profile -ne 'StrictApplicationAllowlist' -or $windowsRuntimeBaselineValid))
        return [PSCustomObject][ordered]@{
            Healthy = $healthy
            Mode = $Mode
            Profile = $Profile
            ReasonCodes = @($reasonCodes.ToArray())
            CapabilityAvailable = $capabilityAvailable
            RestrictedTargetValid = $restrictedTargetValid
            AppIdentityServiceRunning = $appIdentityServiceRunning
            LocalPolicyPresent = $localPolicyPresent
            LocalPolicyValid = $localPolicyValid
            EffectivePolicyPresent = $effectivePolicyPresent
            EffectivePolicyValid = $effectivePolicyValid
            RuntimeEvaluationAvailable = $runtimeEvaluationAvailable
            RuntimeBoundaryValid = $runtimeBoundaryValid
            WindowsRuntimeBaselineValid = $windowsRuntimeBaselineValid
            WindowsRuntimeValid = $windowsRuntimeBaselineValid
            TransactionState = if ($pendingRecovery.Count -gt 0) { 'recovery-required' } else { 'clear' }
            PendingRecovery = @($pendingRecovery)
            IdentityResolved = $identityResolved
            ProfileAvailable = $false
            ValidationMode = $validationMode
            ExpectedProfile = $Profile
            RestrictedTargetDetail = 'not-required-mdm'
            EngineSignal = [string]$engineSignal.Signal
            EngineEventIds = @($engineSignal.EventIds)
            GroupSid = $groupSid
            TargetSid = $resolvedTargetSid
            ProfilePath = $profilePath
            Expected = [pscustomobject][ordered]@{
                RestrictedTarget = 'mdm-channel'
                AppIdentityService = 'Running'
                LocalPolicy = 'present-valid'
                EffectivePolicy = 'present-valid'
                RuntimeBoundary = 'valid'
            }
            Observed = [pscustomobject][ordered]@{
                RestrictedTarget = 'not-required-mdm'
                IdentityResolved = $identityResolved
                ProfileAvailable = $false
                ValidationMode = $validationMode
                AppIdentityService = if ($appIdentityServiceRunning) { 'Running' } else { 'not-running-or-unavailable' }
                LocalPolicyPresent = $localPolicyPresent
                LocalPolicyValid = $localPolicyValid
                EffectivePolicyPresent = $effectivePolicyPresent
                EffectivePolicyValid = $effectivePolicyValid
                RuntimeDecisions = @()
                Profile = $Profile
            }
            CleanupAttempted = 'not-observed'
            CleanupSucceeded = 'not-observed'
        }
    }
    $capabilityAvailable = [bool](Test-OpenPathAppControlAvailable)
    if (-not $capabilityAvailable) {
        & $addReasonCode 'appcontrol_capability_unavailable'
    }
    else {
        if ($Profile -eq 'StrictApplicationAllowlist') {
            try {
                if (-not (Get-Command -Name 'Get-OpenPathWindowsRuntimeBaseline' -ErrorAction SilentlyContinue)) {
                    throw 'appcontrol_windows_runtime_inventory_failed'
                }
                if ($null -eq $WindowsRuntimeBaseline) {
                    $WindowsRuntimeBaseline = Get-OpenPathWindowsRuntimeBaseline
                }
                $windowsRuntimeBaseline = $WindowsRuntimeBaseline
                $windowsRuntimeBaselineValid = [bool](Test-OpenPathWindowsRuntimeBaseline -Baseline $windowsRuntimeBaseline)
                if (-not $windowsRuntimeBaselineValid) {
                    throw 'appcontrol_windows_runtime_inventory_failed'
                }
            }
            catch {
                $windowsRuntimeBaselineValid = $false
                $runtimeBaselineDetail = if ($null -ne $windowsRuntimeBaseline) {
                    "status=$([string]$windowsRuntimeBaseline.Status); reasons=$(@($windowsRuntimeBaseline.ReasonCodes) -join ','); packages=$(@($windowsRuntimeBaseline.Packages).Count)"
                }
                else {
                    'baseline-unavailable'
                }
                Write-OpenPathLog "Windows runtime baseline probe failed: $($_.Exception.Message); $runtimeBaselineDetail" -Level WARN
                & $addReasonCode 'appcontrol_windows_runtime_inventory_failed'
                & $addReasonCode 'strict_required_rule_missing'
            }
        }
        try {
            $probeTarget = Get-OpenPathAppControlProbeTarget -TargetSid $TargetSid
            $restrictedTargetValid = $true
            $identityResolved = $true
            $profileAvailable = [bool]$probeTarget.ProfileAvailable
            $validationMode = [string]$probeTarget.ValidationMode
            $restrictedTargetDetail = if ($profileAvailable) { 'resolved' } else { 'member-profile-unavailable' }
            $groupSid = [string]$probeTarget.GroupSid
            $resolvedTargetSid = [string]$probeTarget.UserSid
            $profilePath = [string]$probeTarget.ProfilePath
        }
        catch {
            $probeTargetError = $_
            $exceptionData = $_.Exception.Data
            $restrictedTargetDetail = if ($exceptionData -and $exceptionData['OpenPathDetail']) { [string]$exceptionData['OpenPathDetail'] } else { 'not-observed' }
            $groupSid = if ($exceptionData -and $exceptionData['OpenPathGroupSid']) { [string]$exceptionData['OpenPathGroupSid'] } else { '' }
            $resolvedTargetSid = if ($exceptionData -and $exceptionData['OpenPathTargetSid']) { [string]$exceptionData['OpenPathTargetSid'] } else { '' }
            & $addReasonCode 'appcontrol_restricted_target_missing'
        }

        $appIdentityServiceRunning = [bool](Test-OpenPathAppIdentityServiceRunning)
        if (-not $appIdentityServiceRunning) {
            & $addReasonCode 'appcontrol_appidsvc_not_running'
        }

        $filterDriverRunning = [bool](Test-OpenPathAppLockerFilterDriverRunning)
        if (-not $filterDriverRunning) {
            & $addReasonCode 'appcontrol_filter_driver_not_running'
        }

        $localPolicyText = $null
        try {
            $localPolicyText = Get-AppLockerPolicy -Local -Xml -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace([string]$localPolicyText)) {
                & $addReasonCode 'appcontrol_local_policy_absent'
            }
            else {
                $localPolicyPresent = $true
                try {
                    $localPolicyXml = [xml]$localPolicyText
                        $localPolicyValid = [bool](Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $localPolicyXml -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $browserInventory -WindowsRuntimeBaseline $windowsRuntimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -EnforceMsiRules $resolvedEnforceMsiRules -EnforceDllRules $resolvedEnforceDllRules)
                        if ($Profile -eq 'StrictApplicationAllowlist' -and $windowsRuntimeBaselineValid) {
                            $localPolicyValid = $localPolicyValid -and [bool](Test-OpenPathWindowsRuntimePolicy -WindowsRuntimeBaseline $windowsRuntimeBaseline -PolicyXml $localPolicyXml)
                        }
                }
                catch {
                    $localPolicyValid = $false
                }
                if (-not $localPolicyValid) {
                    & $addReasonCode 'appcontrol_local_policy_invalid'
                    if ($Profile -eq 'StrictApplicationAllowlist') {
                        & $addReasonCode 'strict_required_rule_missing'
                    }
                }
            }
        }
        catch {
            & $addReasonCode 'appcontrol_local_policy_invalid'
            if ($Profile -eq 'StrictApplicationAllowlist') {
                & $addReasonCode 'strict_required_rule_missing'
            }
        }

        $effectivePolicyText = $null
        try {
            $effectivePolicyText = Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop
            if ([string]::IsNullOrWhiteSpace([string]$effectivePolicyText)) {
                & $addReasonCode 'appcontrol_effective_policy_absent'
            }
            else {
                $effectivePolicyPresent = $true
                try {
                    $effectivePolicyXml = [xml]$effectivePolicyText
                        $effectivePolicyValid = [bool](Test-OpenPathAppLockerBoundaryPolicy -PolicyXml $effectivePolicyXml -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $browserInventory -WindowsRuntimeBaseline $windowsRuntimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -EnforceMsiRules $resolvedEnforceMsiRules -EnforceDllRules $resolvedEnforceDllRules)
                        if ($Profile -eq 'StrictApplicationAllowlist' -and $windowsRuntimeBaselineValid) {
                            $effectivePolicyValid = $effectivePolicyValid -and [bool](Test-OpenPathWindowsRuntimePolicy -WindowsRuntimeBaseline $windowsRuntimeBaseline -PolicyXml $effectivePolicyXml)
                        }
                }
                catch {
                    $effectivePolicyValid = $false
                }
                if (-not $effectivePolicyValid) {
                    & $addReasonCode 'appcontrol_effective_policy_invalid'
                    if ($Profile -eq 'StrictApplicationAllowlist') {
                        & $addReasonCode 'strict_effective_policy_mismatch'
                    }
                }
            }
        }
        catch {
            & $addReasonCode 'appcontrol_effective_policy_invalid'
            if ($Profile -eq 'StrictApplicationAllowlist') {
                & $addReasonCode 'strict_effective_policy_mismatch'
            }
        }

        $runtimeEvaluationAvailable = [bool](Get-Command -Name 'Test-AppLockerPolicy' -ErrorAction SilentlyContinue)
        if ($Profile -eq 'StrictApplicationAllowlist' -and -not $windowsRuntimeBaselineValid) {
            $runtimeEvaluationAvailable = $false
            & $addReasonCode 'strict_runtime_probe_failed'
        }
        if (-not $runtimeEvaluationAvailable) {
            Write-OpenPathLog 'AppLocker effective runtime policy test unavailable; refusing structural-only validation' -Level WARN
            & $addReasonCode 'appcontrol_runtime_evaluation_unavailable'
            if ($Profile -eq 'StrictApplicationAllowlist') {
                & $addReasonCode 'strict_runtime_probe_failed'
            }
        }
        elseif ($restrictedTargetValid -and $effectivePolicyValid) {
            $probeSet = $null
            try {
                if ([string]::IsNullOrWhiteSpace([string]$effectivePolicyText)) {
                    throw 'Effective AppLocker policy is unavailable'
                }
                $evaluationPolicyXml = [xml]$effectivePolicyText
                if (@($evaluationPolicyXml.AppLockerPolicy.RuleCollection).Count -eq 0) {
                    throw 'Effective AppLocker policy has no rule collections'
                }

                if ($Profile -eq 'StrictApplicationAllowlist') {
                    $nativeRuntimePackages = @($windowsRuntimeBaseline.NativeAppLockerPackages)
                    $declaredRuntimePackages = @($windowsRuntimeBaseline.Packages)
                    if ($nativeRuntimePackages.Count -ne $declaredRuntimePackages.Count -or $nativeRuntimePackages.Count -eq 0) {
                        throw 'appcontrol_windows_runtime_probe_failed'
                    }
                    $runtimePackageDecisions = @(Invoke-OpenPathAppLockerPackageEvaluation -PolicyXml $effectivePolicyText -Packages $nativeRuntimePackages -UserSid $probeTarget.UserSid)
                    if ($runtimePackageDecisions.Count -ne $nativeRuntimePackages.Count) {
                        throw 'appcontrol_windows_runtime_probe_failed'
                    }
                    foreach ($decision in $runtimePackageDecisions) {
                        [void]$runtimeDecisions.Add([pscustomobject][ordered]@{
                                Kind = 'windows-runtime-package'
                                Expected = [string]$decision.Expected
                                Observed = [string]$decision.PolicyDecision
                            })
                    }
                }

                $probeCleanupAttempted = $true
                $probeSet = New-OpenPathAppControlEvaluationProbeSet -Target $probeTarget -Profile $Profile -CleanupSucceeded ([ref]$probeCleanupSucceeded)
                $probePaths = @($probeSet.Paths | ForEach-Object { [string]$_ })
                $testDecisions = @(Invoke-OpenPathAppLockerPolicyEvaluation -PolicyXml $effectivePolicyText -Path $probePaths -UserSid $probeTarget.UserSid)
                if (-not (Test-OpenPathAppControlEvaluationDecisionCoverage -RequestedPaths $probePaths -Decisions $testDecisions)) {
                    throw 'Test-AppLockerPolicy did not return one decision for every controlled AppControl probe'
                }

                $runtimeBoundaryValid = $true
                foreach ($decision in $testDecisions) {
                    [void]$runtimeDecisions.Add([pscustomobject][ordered]@{
                            Kind = 'arbitrary-executable'
                            FilePath = [string]$decision.FilePath
                            Expected = 'DeniedOrDeniedByDefault'
                            Observed = [string]$decision.PolicyDecision
                        })
                    if ($decision.PolicyDecision -in @('Denied', 'DeniedByDefault')) {
                        continue
                    }
                    $runtimeBoundaryValid = $false
                    & $addReasonCode 'appcontrol_runtime_arbitrary_exe_allowed'
                    if ($Profile -eq 'StrictApplicationAllowlist') {
                        & $addReasonCode 'strict_runtime_probe_failed'
                    }
                    Write-OpenPathLog "AppLocker effective evaluation failed for $($decision.FilePath): expected Denied/DeniedByDefault, observed $($decision.PolicyDecision)" -Level WARN
                    Write-OpenPathLog "AppLocker effective runtime policy test failed: Controlled AppControl probe was not denied: $($decision.PolicyDecision)" -Level WARN
                }

                if ($Profile -eq 'StrictApplicationAllowlist') {
                    $futureBrowserPath = [string]$probeSet.StrictUnknownPath
                    if ([string]::IsNullOrWhiteSpace($futureBrowserPath) -or -not [System.IO.File]::Exists($futureBrowserPath)) {
                        throw 'Strict unknown executable probe was not created'
                    }
                    $futureDecisions = @(Invoke-OpenPathAppLockerPolicyEvaluation -PolicyXml $effectivePolicyText -Path @($futureBrowserPath) -UserSid $probeTarget.UserSid)
                    if (-not (Test-OpenPathAppControlEvaluationDecisionCoverage -RequestedPaths @($futureBrowserPath) -Decisions $futureDecisions)) {
                        throw 'Test-AppLockerPolicy did not return a decision for the strict FutureBrowser probe'
                    }
                    foreach ($decision in $futureDecisions) {
                        [void]$runtimeDecisions.Add([pscustomobject][ordered]@{
                                Kind = 'strict-unknown-program-files-executable'
                                FilePath = [string]$decision.FilePath
                                Expected = 'DeniedOrDeniedByDefault'
                                Observed = [string]$decision.PolicyDecision
                            })
                        if ($decision.PolicyDecision -notin @('Denied', 'DeniedByDefault')) {
                            $runtimeBoundaryValid = $false
                            & $addReasonCode 'strict_runtime_probe_failed'
                            Write-OpenPathLog "Strict AppLocker evaluation failed for unknown FutureBrowser path: observed $($decision.PolicyDecision)" -Level WARN
                        }
                    }
                }

                $approvedSet = Get-OpenPathApprovedBrowserSet -ApprovedBrowsers $ApprovedBrowsers
                $programFilesRoots = @(
                    $env:ProgramFiles
                    ${env:ProgramFiles(x86)}
                ) |
                    Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
                    Select-Object -Unique

                if (-not $approvedSet.Edge) {
                    $edgeSampleCandidates = @(
                        foreach ($programFilesRoot in $programFilesRoots) {
                            Join-Path $programFilesRoot 'Microsoft\Edge\Application\msedge.exe'
                        }
                        'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
                        'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
                    )
                    $edgeSamplePaths = Get-OpenPathAppControlExistingSamplePaths -Label 'Edge' -Paths $edgeSampleCandidates
                    $edgeDecisions = @(Invoke-OpenPathAppLockerPolicyEvaluation -PolicyXml $effectivePolicyText -Path $edgeSamplePaths -UserSid $probeTarget.UserSid)
                    if (-not (Test-OpenPathAppControlEvaluationDecisionCoverage -RequestedPaths $edgeSamplePaths -Decisions $edgeDecisions)) {
                        throw 'Test-AppLockerPolicy did not return one decision for every Edge probe'
                    }
                    $edgeAllowedDecisions = @($edgeDecisions | Where-Object { $_.PolicyDecision -notin @('Denied', 'DeniedByDefault') })
                    foreach ($decision in $edgeDecisions) {
                        [void]$runtimeDecisions.Add([pscustomobject][ordered]@{
                                Kind = 'edge'
                                FilePath = [string]$decision.FilePath
                                Expected = 'DeniedOrDeniedByDefault'
                                Observed = [string]$decision.PolicyDecision
                            })
                    }
                    if ($edgeAllowedDecisions.Count -gt 0) {
                        $runtimeBoundaryValid = $false
                        & $addReasonCode 'appcontrol_runtime_edge_allowed'
                        if ($Profile -eq 'StrictApplicationAllowlist') {
                            & $addReasonCode 'strict_runtime_probe_failed'
                        }
                        Write-OpenPathLog 'AppLocker effective evaluation failed: Edge executable was not evaluated as Denied' -Level WARN
                        Write-OpenPathLog 'AppLocker effective runtime policy test failed: Edge executable was not evaluated as Denied' -Level WARN
                    }
                }

                if ($approvedSet.Firefox) {
                    $firefoxSampleCandidates = @(
                        foreach ($programFilesRoot in $programFilesRoots) {
                            Join-Path $programFilesRoot 'Mozilla Firefox\firefox.exe'
                        }
                        'C:\Program Files\Mozilla Firefox\firefox.exe',
                        'C:\Program Files (x86)\Mozilla Firefox\firefox.exe'
                    )
                    $firefoxSamplePaths = Get-OpenPathAppControlExistingSamplePaths -Label 'Firefox' -Paths $firefoxSampleCandidates
                    $firefoxDecisions = @(Invoke-OpenPathAppLockerPolicyEvaluation -PolicyXml $effectivePolicyText -Path $firefoxSamplePaths -UserSid $probeTarget.UserSid)
                    if (-not (Test-OpenPathAppControlEvaluationDecisionCoverage -RequestedPaths $firefoxSamplePaths -Decisions $firefoxDecisions)) {
                        throw 'Test-AppLockerPolicy did not return one decision for every Firefox probe'
                    }
                    $firefoxNotAllowedDecisions = @($firefoxDecisions | Where-Object { $_.PolicyDecision -ne 'Allowed' })
                    foreach ($decision in $firefoxDecisions) {
                        [void]$runtimeDecisions.Add([pscustomobject][ordered]@{
                                Kind = 'firefox'
                                FilePath = [string]$decision.FilePath
                                Expected = 'Allowed'
                                Observed = [string]$decision.PolicyDecision
                            })
                    }
                    if ($firefoxNotAllowedDecisions.Count -gt 0) {
                        $runtimeBoundaryValid = $false
                        & $addReasonCode 'appcontrol_runtime_firefox_not_allowed'
                        if ($Profile -eq 'StrictApplicationAllowlist') {
                            & $addReasonCode 'strict_runtime_probe_failed'
                        }
                        Write-OpenPathLog 'AppLocker effective evaluation failed: Firefox executable was not evaluated as Allowed' -Level WARN
                        Write-OpenPathLog 'AppLocker effective runtime policy test failed: Firefox executable was not evaluated as Allowed' -Level WARN
                    }
                }

                if ($Profile -eq 'ManagedBrowserCompatibility') {
                    # Regression guard for the bare-O Appx rule: compatibility
                    # must keep the inbox Microsoft packaged apps runnable for
                    # the restricted target, not only arbitrary path probes.
                    $inboxDecisions = @(Invoke-OpenPathInboxPackagedAppEvaluation -PolicyXml $effectivePolicyText -UserSid $probeTarget.UserSid)
                    foreach ($decision in $inboxDecisions) {
                        [void]$runtimeDecisions.Add([pscustomobject][ordered]@{
                                Kind = 'inbox-packaged-app'
                                Expected = 'Allowed'
                                Observed = [string]$decision.PolicyDecision
                            })
                    }
                    if (Test-OpenPathInboxPackagedAppDenied -Decisions $inboxDecisions) {
                        $runtimeBoundaryValid = $false
                        & $addReasonCode 'appcontrol_inbox_packaged_app_denied'
                        Write-OpenPathLog 'AppLocker effective evaluation failed: an inbox Microsoft packaged app was denied to the restricted target' -Level WARN
                    }
                }
            }
            catch {
                $runtimeBoundaryValid = $false
                & $addReasonCode 'appcontrol_runtime_evaluation_failed'
                if ($Profile -eq 'StrictApplicationAllowlist') {
                    & $addReasonCode 'strict_runtime_probe_failed'
                }
                Write-OpenPathLog "AppLocker effective runtime policy test failed: $_" -Level WARN
            }
            finally {
                if ($null -ne $probeSet) {
                    try {
                        $probeCleanupSucceeded = [bool](Remove-OpenPathAppControlEvaluationProbeSet -ProbeSet $probeSet)
                    }
                    catch {
                        $probeCleanupSucceeded = $false
                        Write-OpenPathLog "Failed to remove temporary AppControl probes: $_" -Level WARN
                    }
                }
                if (-not $probeCleanupSucceeded) {
                    & $addReasonCode 'appcontrol_probe_cleanup_failed'
                }
            }
        }
        elseif ($null -ne $probeTargetError) {
            Write-OpenPathLog "AppLocker effective runtime policy test failed: $probeTargetError" -Level WARN
        }
    }

    $healthy = [bool]($capabilityAvailable -and
        $restrictedTargetValid -and
        $appIdentityServiceRunning -and
        $filterDriverRunning -and
        $localPolicyPresent -and
        $localPolicyValid -and
        $effectivePolicyPresent -and
        $effectivePolicyValid -and
        $runtimeEvaluationAvailable -and
        $runtimeBoundaryValid -and
        $probeCleanupSucceeded -and
        $pendingRecovery.Count -eq 0 -and
        ($Profile -ne 'StrictApplicationAllowlist' -or $windowsRuntimeBaselineValid))

    return [PSCustomObject][ordered]@{
        Healthy = $healthy
        Mode = $Mode
        Profile = $Profile
        ReasonCodes = @($reasonCodes.ToArray())
        CapabilityAvailable = $capabilityAvailable
        RestrictedTargetValid = $restrictedTargetValid
        AppIdentityServiceRunning = $appIdentityServiceRunning
        LocalPolicyPresent = $localPolicyPresent
        LocalPolicyValid = $localPolicyValid
        EffectivePolicyPresent = $effectivePolicyPresent
        EffectivePolicyValid = $effectivePolicyValid
        RuntimeEvaluationAvailable = $runtimeEvaluationAvailable
        RuntimeBoundaryValid = $runtimeBoundaryValid
        WindowsRuntimeBaselineValid = $windowsRuntimeBaselineValid
        WindowsRuntimeValid = $windowsRuntimeBaselineValid
        TransactionState = if ($pendingRecovery.Count -gt 0) { 'recovery-required' } else { 'clear' }
        PendingRecovery = @($pendingRecovery)
        IdentityResolved = $identityResolved
        ProfileAvailable = $profileAvailable
        ValidationMode = $validationMode
        ExpectedProfile = $Profile
        RestrictedTargetDetail = $restrictedTargetDetail
        GroupSid = $groupSid
        TargetSid = $resolvedTargetSid
        ProfilePath = $profilePath
        Expected = [pscustomobject][ordered]@{
            RestrictedTarget = 'group-member-with-optional-materialized-profile'
            AppIdentityService = 'Running'
            LocalPolicy = 'present-valid'
            EffectivePolicy = 'present-valid'
            RuntimeBoundary = 'valid'
        }
        Observed = [pscustomobject][ordered]@{
            RestrictedTarget = $restrictedTargetDetail
            IdentityResolved = $identityResolved
            ProfileAvailable = $profileAvailable
            ValidationMode = $validationMode
            AppIdentityService = if (-not $capabilityAvailable) { 'not-observed' } elseif ($appIdentityServiceRunning) { 'Running' } else { 'not-running-or-unavailable' }
            LocalPolicyPresent = if ($capabilityAvailable) { $localPolicyPresent } else { 'not-observed' }
            LocalPolicyValid = if ($capabilityAvailable) { $localPolicyValid } else { 'not-observed' }
            EffectivePolicyPresent = if ($capabilityAvailable) { $effectivePolicyPresent } else { 'not-observed' }
            EffectivePolicyValid = if ($capabilityAvailable) { $effectivePolicyValid } else { 'not-observed' }
            RuntimeDecisions = @($runtimeDecisions.ToArray())
            Profile = $Profile
        }
        CleanupAttempted = if ($probeCleanupAttempted) { $true } else { 'not-observed' }
        CleanupSucceeded = if ($probeCleanupAttempted) { $probeCleanupSucceeded } else { 'not-observed' }
    }
}

function Write-OpenPathAppControlDiagnosticFile {
    param(
        [string]$Path,
        [Parameter(Mandatory = $true)]
        [object]$Diagnostic
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return
    }

    try {
        if (-not (Get-Command -Name Write-OpenPathAtomicJsonFile -ErrorAction SilentlyContinue)) {
            throw 'shared atomic JSON writer unavailable'
        }
        Write-OpenPathAtomicJsonFile -Path $Path -Data $Diagnostic -Depth 12
        return
    }
    catch {
        # Diagnostic transport must survive a failed Common.psm1 import without
        # changing the AppControl decision. Keep this fallback self-contained,
        # atomic, bounded by the caller's schema, and private to SYSTEM,
        # Administrators, and the current principal.
        $tempPath = "$Path.tmp-$([guid]::NewGuid().ToString('N'))"
        try {
            $parent = Split-Path -Parent $Path -ErrorAction SilentlyContinue
            if ($parent -and -not (Test-Path -LiteralPath $parent)) {
                New-Item -ItemType Directory -Path $parent -Force | Out-Null
            }
            $json = $Diagnostic | ConvertTo-Json -Depth 12
            [IO.File]::WriteAllText($tempPath, $json, [Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $tempPath -Destination $Path -Force
            $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
            & icacls.exe $Path /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' "*$currentSid`:F" | Out-Null
        }
        catch {
            if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
                Write-OpenPathLog 'Unable to persist bounded AppControl diagnostic status' -Level WARN
            }
        }
        finally {
            Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function New-OpenPathAppControlFailureDiagnostic {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Health,

        [string]$Substep = 'validation'
    )

    return [pscustomobject][ordered]@{
        Stage = 'app-control'
        Substep = $Substep
        ReasonCodes = @($Health.ReasonCodes)
        Detail = [string]$Health.RestrictedTargetDetail
        TargetSid = [string]$Health.TargetSid
        GroupSid = [string]$Health.GroupSid
        ProfilePath = [string]$Health.ProfilePath
        IdentityResolved = if ($Health.PSObject.Properties['IdentityResolved']) { [bool]$Health.IdentityResolved } else { $false }
        ProfileAvailable = if ($Health.PSObject.Properties['ProfileAvailable']) { [bool]$Health.ProfileAvailable } else { $false }
        ValidationMode = if ($Health.PSObject.Properties['ValidationMode']) { [string]$Health.ValidationMode } else { 'not-observed' }
        Expected = $Health.Expected
        Observed = $Health.Observed
        AppControlCommitState = 'not-committed'
        InternalRollbackAttempted = $false
        InternalRollbackSucceeded = 'not-observed'
        CleanupAttempted = $Health.CleanupAttempted
        CleanupSucceeded = $Health.CleanupSucceeded
        PowerShellProcessArchitecture = "$(8 * [IntPtr]::Size)-bit"
    }
}

function New-OpenPathAppControlPreconditionDiagnostic {
    param(
        [Parameter(Mandatory = $true)][string]$Substep,
        [Parameter(Mandatory = $true)][string]$ReasonCode
    )

    $health = [pscustomobject][ordered]@{
        ReasonCodes = @($ReasonCode)
        RestrictedTargetDetail = 'not-observed'
        TargetSid = ''
        GroupSid = ''
        ProfilePath = ''
        Expected = [pscustomobject][ordered]@{
            RestrictedTarget = 'group-member-with-optional-materialized-profile'
            AppIdentityService = 'Running'
            LocalPolicy = 'present-valid'
            EffectivePolicy = 'present-valid'
            RuntimeBoundary = 'valid'
        }
        Observed = [pscustomobject][ordered]@{
            RestrictedTarget = 'not-observed'
            IdentityResolved = $false
            ProfileAvailable = $false
            ValidationMode = 'not-observed'
            AppIdentityService = 'not-observed'
            LocalPolicyPresent = 'not-observed'
            LocalPolicyValid = 'not-observed'
            EffectivePolicyPresent = 'not-observed'
            EffectivePolicyValid = 'not-observed'
            RuntimeDecisions = @()
        }
        CleanupAttempted = 'not-observed'
        CleanupSucceeded = 'not-observed'
    }
    return New-OpenPathAppControlFailureDiagnostic -Health $health -Substep $Substep
}

function Invoke-OpenPathAppControlPolicyConverterActivation {
    [CmdletBinding()]
    param([ValidateRange(0, 600)][int]$TimeoutSeconds = 20)

    $taskPath = '\Microsoft\Windows\AppID\'
    $taskName = 'PolicyConverter'
    $result = [ordered]@{
        status = 'inconclusive'
        code = 'task-query-failed'
        initialEnabled = $null
        finalEnabled = $null
        restoreStatus = 'not-required'
        startRunObserved = $false
    }

    try {
        $initialTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop
        $initialInfo = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop
    }
    catch {
        return [pscustomobject]$result
    }

    $initialEnabled = if ($initialTask.Settings.PSObject.Properties['Enabled']) {
        $initialTask.Settings.Enabled
    }
    else {
        $null
    }
    $result.initialEnabled = $initialEnabled
    if ($null -eq $initialEnabled -or
        $null -eq $initialTask.State -or
        $null -eq $initialInfo.LastRunTime -or
        $null -eq $initialInfo.LastTaskResult) {
        $result.code = 'task-snapshot-unknown'
        return [pscustomobject]$result
    }
    if ([string]$initialTask.State -eq 'Running') {
        $result.code = 'task-already-running'
        return [pscustomobject]$result
    }

    $restoreRequired = -not [bool]$initialEnabled
    $activationObserved = $false
    try {
        if ($restoreRequired) {
            try {
                Enable-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop | Out-Null
            }
            catch {
                $result.code = 'task-enable-failed'
                return [pscustomobject]$result
            }
        }

        try {
            Start-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop | Out-Null
        }
        catch {
            $result.code = 'task-start-failed'
            return [pscustomobject]$result
        }

        $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
        do {
            Start-Sleep -Milliseconds 250
            try {
                $currentTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop
                $currentInfo = Get-ScheduledTaskInfo -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop
            }
            catch {
                $result.code = 'task-query-failed'
                return [pscustomobject]$result
            }

            $newRun = $currentInfo.LastRunTime -gt $initialInfo.LastRunTime
            $ready = [string]$currentTask.State -eq 'Ready'
            if ($newRun -and $ready -and $currentInfo.LastTaskResult -eq 0) {
                $activationObserved = $true
                $result.startRunObserved = $true
                $result.code = 'task-run-observed'
                break
            }
        } while ((Get-Date) -lt $deadline)

        if (-not $activationObserved) {
            $result.code = 'task-run-not-confirmed'
        }
    }
    finally {
        if ($restoreRequired) {
            $result.restoreStatus = 'not-observed'
            try {
                Disable-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop | Out-Null
            }
            catch {
                if ($activationObserved) {
                    $result.code = 'task-restore-failed'
                }
                $activationObserved = $false
            }

            if ($result.code -ne 'task-restore-failed') {
                try {
                    $finalTask = Get-ScheduledTask -TaskName $taskName -TaskPath $taskPath -ErrorAction Stop
                    $finalEnabled = if ($finalTask.Settings.PSObject.Properties['Enabled']) {
                        $finalTask.Settings.Enabled
                    }
                    else {
                        $null
                    }
                    $result.finalEnabled = $finalEnabled
                    if ($null -ne $finalEnabled -and -not [bool]$finalEnabled) {
                        $result.restoreStatus = 'observed'
                    }
                    elseif ($activationObserved) {
                        $result.code = 'task-restore-not-confirmed'
                        $activationObserved = $false
                    }
                }
                catch {
                    if ($activationObserved) {
                        $result.code = 'task-restore-not-confirmed'
                        $activationObserved = $false
                    }
                }
            }
        }
    }

    if ($activationObserved) {
        $result.status = 'observed'
    }
    return [pscustomobject]$result
}

function Get-OpenPathAppControlInstalledConfig {
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)
    $onWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $onWindows -and $OpenPathRoot -match '^[A-Za-z]:') { return $null }
    $configPath = Join-OpenPathAppControlPath -Base $OpenPathRoot -Parts @('data', 'config.json')
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { return $null }
    # config.json is UTF-8 without BOM and carries exact classroom app identities
    # (for example the (R) sign); Windows PowerShell 5.1 would otherwise decode it
    # with the ANSI code page and the intent hash would never match.
    try { return Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { return $null }
}

function ConvertTo-OpenPathCanonicalXmlNode {
    param([Parameter(Mandatory = $true)][System.Xml.XmlNode]$Node)

    switch ($Node.NodeType) {
        ([System.Xml.XmlNodeType]::Document) {
            return ConvertTo-OpenPathCanonicalXmlNode -Node $Node.DocumentElement
        }
        ([System.Xml.XmlNodeType]::Element) {
            $attributes = @($Node.Attributes | Sort-Object @{ Expression = { [string]$_.Name } })
            $attributeText = -join @($attributes | ForEach-Object {
                $name = [string]$_.Name
                $value = [System.Security.SecurityElement]::Escape([string]$_.Value)
                (' ' + $name + '="' + $value + '"')
                })

            $children = @($Node.ChildNodes | Where-Object {
                    $_.NodeType -eq [System.Xml.XmlNodeType]::Element -or
                    ($_.NodeType -eq [System.Xml.XmlNodeType]::Text -and -not [string]::IsNullOrWhiteSpace([string]$_.Value))
                })
            if ($Node.LocalName -eq 'AppLockerPolicy') {
                $children = @($children | Sort-Object `
                        @{ Expression = { [string]$_.LocalName } },
                        @{ Expression = { if ($_.HasAttribute('Type')) { [string]$_.GetAttribute('Type') } else { '' } } },
                        @{ Expression = { [string]$_.OuterXml } })
            }
            elseif ($Node.LocalName -eq 'RuleCollection') {
                $children = @($children | Sort-Object `
                        @{ Expression = { if ($_.HasAttribute('Id')) { [string]$_.GetAttribute('Id') } else { '' } } },
                        @{ Expression = { if ($_.HasAttribute('Name')) { [string]$_.GetAttribute('Name') } else { '' } } },
                        @{ Expression = { [string]$_.LocalName } },
                        @{ Expression = { [string]$_.OuterXml } })
            }

            $innerText = -join @($children | ForEach-Object {
                    if ($_.NodeType -eq [System.Xml.XmlNodeType]::Text) {
                        [System.Security.SecurityElement]::Escape([string]$_.Value)
                    }
                    else {
                        ConvertTo-OpenPathCanonicalXmlNode -Node $_
                    }
                })
            return "<$($Node.Name)$attributeText>$innerText</$($Node.Name)>"
        }
        ([System.Xml.XmlNodeType]::Text) {
            return [System.Security.SecurityElement]::Escape([string]$Node.Value)
        }
        default {
            return ''
        }
    }
}

function ConvertTo-OpenPathCanonicalPolicyXml {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$PolicyXml)
    try {
        $xml = if ($PolicyXml -is [xml]) { $PolicyXml } else { [xml][string]$PolicyXml }
        $settings = New-Object System.Xml.XmlReaderSettings
        $settings.DtdProcessing = [System.Xml.DtdProcessing]::Prohibit
        $settings.XmlResolver = $null
        $reader = [System.Xml.XmlNodeReader]::new($xml)
        $normalized = [System.Xml.XmlDocument]::new()
        $normalized.PreserveWhitespace = $false
        $normalized.Load($reader)
        $reader.Dispose()
        ConvertTo-OpenPathCanonicalXmlNode -Node $normalized
    }
    catch { throw 'appcontrol_windows_runtime_baseline_invalid' }
}

function Compare-OpenPathAppLockerPolicyXml {
    param([Parameter(Mandatory = $true)][object]$Expected, [Parameter(Mandatory = $true)][object]$Actual)
    try { return [string]::Equals((ConvertTo-OpenPathCanonicalPolicyXml $Expected), (ConvertTo-OpenPathCanonicalPolicyXml $Actual), [StringComparison]::Ordinal) }
    catch { return $false }
}

function Get-OpenPathInboxPackagedAppProbePackages {
    <#
    .SYNOPSIS
    Returns the installed AppxPackage objects used by the compatibility inbox probe.
    .DESCRIPTION
    Returns an empty collection when the Appx cmdlets are unavailable (for
    example Windows Server without the packaged-app stack), so compatibility
    health never fails for a platform that has no inbox packages.  An available
    inventory that throws is surfaced to the caller instead of being silently
    treated as an absent package.
    #>
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name 'Get-AppxPackage' -ErrorAction SilentlyContinue)) {
        return @()
    }

    $packages = [System.Collections.Generic.List[object]]::new()
    foreach ($packageName in @(Get-OpenPathInboxPackagedAppNames)) {
        try {
            foreach ($package in @(Get-AppxPackage -Name $packageName -AllUsers -ErrorAction Stop)) {
                if ($null -ne $package) { [void]$packages.Add($package) }
            }
        }
        catch {
            throw "Inbox packaged app inventory failed for $packageName`: $($_.Exception.Message)"
        }
    }
    return @($packages.ToArray())
}

function Invoke-OpenPathInboxPackagedAppEvaluation {
    <#
    .SYNOPSIS
    Evaluates the installed inbox Microsoft packaged apps against a policy for the restricted target.
    .DESCRIPTION
    Returns an empty collection when no inbox package is installed.  Policy
    denials are returned as decisions instead of throwing so the caller can
    report the bounded appcontrol_inbox_packaged_app_denied reason code.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$PolicyXml,
        [Parameter(Mandatory = $true)][string]$UserSid
    )

    $packages = @(Get-OpenPathInboxPackagedAppProbePackages)
    if ($packages.Count -eq 0) { return @() }
    return @(Invoke-OpenPathAppLockerPackageEvaluation -PolicyXml $PolicyXml -Packages $packages -UserSid $UserSid -AllowDeniedObservations)
}

function Test-OpenPathInboxPackagedAppDenied {
    <#
    .SYNOPSIS
    Returns true when any inbox packaged-app decision is a policy denial.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Decisions
    )

    return [bool](@($Decisions | Where-Object { [string]$_.PolicyDecision -in @('Denied', 'DeniedByDefault') }).Count -gt 0)
}

function Invoke-OpenPathAppLockerPackageEvaluation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$PolicyXml,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Packages,
        [Parameter(Mandatory = $true)][string]$UserSid,
        [object[]]$ProbePaths = @(),
        # Return Denied/DeniedByDefault decisions for packages expected to be
        # allowed instead of throwing, so callers can report a bounded policy
        # denial reason code (for example the compatibility inbox probe).
        [switch]$AllowDeniedObservations
    )
    if (-not (Get-Command -Name Test-AppLockerPolicy -ErrorAction SilentlyContinue)) { throw 'appcontrol_windows_runtime_probe_failed' }
    if (@($Packages).Count -eq 0) { throw 'appcontrol_windows_runtime_probe_failed' }
    $policyPath = Join-Path ([IO.Path]::GetTempPath()) ('openpath-runtime-policy-' + [guid]::NewGuid().ToString('N') + '.xml')
    try {
        [IO.File]::WriteAllText($policyPath, $PolicyXml, [Text.UTF8Encoding]::new($false))
        $nativePackages = @($Packages)
        foreach ($package in $nativePackages) {
            # Test-AppLockerPolicy -Packages binds AppxPackage objects; the
            # FileInformation readback is not accepted by the cmdlet.
            if ($null -eq $package.PSObject.Properties['PackageFullName'] -or
                [string]::IsNullOrWhiteSpace([string]$package.PackageFullName) -or
                $null -eq $package.PSObject.Properties['Publisher'] -or
                [string]::IsNullOrWhiteSpace([string]$package.Publisher)) {
                throw 'appcontrol_windows_runtime_probe_failed'
            }
        }
        # Runtime packages must be allowed to the restricted target unless the
        # policy under test explicitly denies them (unapproved browser or
        # always-denied products) ahead of the broad Microsoft-signed allow.
        $denyPatterns = @()
        try {
            [xml]$policyDocument = $PolicyXml
            foreach ($collection in @($policyDocument.AppLockerPolicy.RuleCollection)) {
                if ($null -eq $collection -or [string]$collection.GetAttribute('Type') -ne 'Appx') { continue }
                foreach ($rule in @($collection.FilePublisherRule)) {
                    if ($null -eq $rule -or [string]$rule.GetAttribute('Action') -ne 'Deny') { continue }
                    $condition = $rule.Conditions.FilePublisherCondition
                    if ($null -eq $condition) { continue }
                    $deniedProduct = [string]$condition.GetAttribute('ProductName')
                    if (-not [string]::IsNullOrWhiteSpace($deniedProduct)) { $denyPatterns += $deniedProduct }
                }
            }
        }
        catch { throw 'appcontrol_windows_runtime_probe_failed' }
        $expectedDecisions = @(foreach ($package in $nativePackages) {
                $productName = [string]$package.Name
                if (@($denyPatterns | Where-Object { $productName -like [string]$_ }).Count -gt 0) { 'Denied' } else { 'Allowed' }
            })
        $rawDecisions = @(Test-AppLockerPolicy -XmlPolicy $policyPath -Packages $nativePackages -User $UserSid -ErrorAction Stop)
        if ($rawDecisions.Count -ne $nativePackages.Count) { throw 'appcontrol_windows_runtime_probe_failed' }
        $decisions = New-Object System.Collections.Generic.List[object]
        for ($index = 0; $index -lt $nativePackages.Count; $index++) {
            $rawDecision = $rawDecisions[$index]
            $observed = if ($rawDecision.PSObject.Properties['PolicyDecision']) { [string]$rawDecision.PolicyDecision } elseif ($rawDecision.PSObject.Properties['Decision']) { [string]$rawDecision.Decision } else { '' }
            $expected = [string]$expectedDecisions[$index]
            $acceptable = if ($expected -eq 'Denied') { @('Denied', 'DeniedByDefault') } else { @('Allowed') }
            $policyDenial = $expected -eq 'Allowed' -and $observed -in @('Denied', 'DeniedByDefault')
            if ($observed -notin $acceptable -and -not ($policyDenial -and $AllowDeniedObservations)) { throw 'appcontrol_windows_runtime_probe_failed' }
            [void]$decisions.Add([PSCustomObject][ordered]@{ Expected = $expected; PolicyDecision = $observed; Raw = $rawDecision })
        }
        foreach ($probePath in @($ProbePaths)) {
            if (-not (Get-Command -Name Get-AppLockerFileInformation -ErrorAction SilentlyContinue)) { throw 'appcontrol_windows_runtime_probe_failed' }
            $fileInfo = @(Get-AppLockerFileInformation -Path ([string]$probePath) -ErrorAction Stop)
            if ($fileInfo.Count -ne 1) { throw 'appcontrol_windows_runtime_probe_failed' }
            $probeDecision = @(Test-AppLockerPolicy -XmlPolicy $policyPath -Packages @($fileInfo[0]) -User $UserSid -ErrorAction Stop)
            if ($probeDecision.Count -ne 1) { throw 'appcontrol_windows_runtime_probe_failed' }
            $probeObserved = if ($probeDecision[0].PSObject.Properties['PolicyDecision']) { [string]$probeDecision[0].PolicyDecision } elseif ($probeDecision[0].PSObject.Properties['Decision']) { [string]$probeDecision[0].Decision } else { '' }
            if ($probeObserved -notin @('Denied', 'DeniedByDefault')) { throw 'appcontrol_windows_runtime_probe_failed' }
            [void]$decisions.Add([PSCustomObject][ordered]@{ Expected = 'Denied'; PolicyDecision = $probeObserved; Raw = $probeDecision[0] })
        }
        return $decisions.ToArray()
    }
    catch { throw 'appcontrol_windows_runtime_probe_failed' }
    finally { Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue }
}

function Test-OpenPathWindowsRuntimePolicy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$WindowsRuntimeBaseline,
        [Parameter(Mandatory = $true)][object]$PolicyXml
    )
    if (-not (Test-OpenPathWindowsRuntimeBaseline -Baseline $WindowsRuntimeBaseline)) { return $false }
    try {
        $xml = if ($PolicyXml -is [xml]) { $PolicyXml } else { [xml][string]$PolicyXml }
        $publisherRules = New-Object System.Collections.Generic.List[object]
        foreach ($collection in @($xml.AppLockerPolicy.RuleCollection)) {
            if ($null -eq $collection) { continue }
            foreach ($rule in @($collection.FilePublisherRule)) {
                if ($null -ne $rule) { [void]$publisherRules.Add($rule) }
            }
        }
        foreach ($package in @($WindowsRuntimeBaseline.Packages)) {
            $found = @($publisherRules | Where-Object {
                $condition = $_.Conditions.FilePublisherCondition
                if ($null -eq $condition) { return $false }
                $versionRange = $condition.BinaryVersionRange
                if ($null -eq $versionRange) { return $false }
                $_.GetAttribute('Action') -eq 'Allow' -and
                $_.GetAttribute('UserOrGroupSid') -eq 'S-1-1-0' -and
                $condition.GetAttribute('PublisherName') -eq [string]$package.PublisherName -and
                $condition.GetAttribute('ProductName') -eq [string]$package.ProductName -and
                $condition.GetAttribute('BinaryName') -eq [string]$package.BinaryName -and
                $versionRange.GetAttribute('LowSection') -eq '0.0.0.0' -and
                $versionRange.GetAttribute('HighSection') -eq '*'
            })
            if ($found.Count -ne 1) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Set-OpenPathAppControlCommittedConfig {
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][string]$Profile,
        [Parameter(Mandatory = $true)][ValidateSet('AuditOnly', 'Enforced')][string]$Mode,
        [string]$TransactionId = '',
        [AllowNull()][object]$Config = $null
    )
    $adoption = [string]::IsNullOrWhiteSpace($TransactionId)
    $previousTransactionId = ''
    $lock = $null
    if ($adoption) {
        $lock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot
        if (-not $lock.Acquired) { throw 'appcontrol_transaction_busy' }
    }
    try {
        if ($adoption) {
            # Rechecked under the machine lock: a journal that appeared after
            # the caller's observation owns the next apply.
            $pendingRecovery = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot)
            if ($pendingRecovery.Count -gt 0) { throw 'appcontrol_recovery_required' }
        }
        $installedConfig = Get-OpenPathAppControlInstalledConfig -OpenPathRoot $OpenPathRoot
        if ($null -eq $installedConfig) { throw 'appcontrol_config_unavailable' }
        $installedIntent = Get-OpenPathAppControlIntent -Config $installedConfig -OpenPathRoot $OpenPathRoot
        if ($installedIntent.Profile -ne $Profile -or $installedIntent.Mode -ne $Mode) {
            throw 'appcontrol_configuration_intent_changed'
        }
        if ($adoption -and -not $installedIntent.Required) {
            throw 'appcontrol_configuration_intent_changed'
        }
        if ($adoption) {
            $previousTransactionId = if ($installedConfig.PSObject.Properties['appControlTransactionId']) {
                [string]$installedConfig.appControlTransactionId
            }
            else {
                ''
            }
        }

        $writes = @(
            @{ Name = 'appControlCommitState'; Value = 'committed' },
            @{ Name = 'activeAppControlProfile'; Value = $Profile }
        )
        if (-not $adoption) {
            $writes += @{ Name = 'appControlTransactionId'; Value = $TransactionId }
        }
        foreach ($entry in $writes) {
            if ($null -eq $installedConfig.PSObject.Properties[$entry.Name]) {
                $installedConfig | Add-Member -NotePropertyName $entry.Name -NotePropertyValue $entry.Value
            }
            else { $installedConfig.$($entry.Name) = $entry.Value }
        }

        $configPath = Join-Path (Join-Path $OpenPathRoot 'data') 'config.json'
        if (Get-Command -Name Write-OpenPathAtomicJsonFile -ErrorAction SilentlyContinue) {
            Write-OpenPathAtomicJsonFile -Path $configPath -Data $installedConfig -Depth 20
        }
        else {
            $json = $installedConfig | ConvertTo-Json -Depth 20
            $temporary = $configPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
            try {
                Set-Content -LiteralPath $temporary -Value $json -Encoding UTF8
                Move-Item -LiteralPath $temporary -Destination $configPath -Force -ErrorAction Stop
            }
            finally { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
        }

        $readback = Get-OpenPathAppControlInstalledConfig -OpenPathRoot $OpenPathRoot
        if ($null -eq $readback -or
            [string]$readback.appControlCommitState -ne 'committed' -or
            [string]$readback.activeAppControlProfile -ne $Profile) {
            throw 'appcontrol_config_commit_readback_failed'
        }
        if ($adoption) {
            $readbackTransactionId = if ($readback.PSObject.Properties['appControlTransactionId']) {
                [string]$readback.appControlTransactionId
            }
            else {
                ''
            }
            if ($readbackTransactionId -ne $previousTransactionId) {
                throw 'appcontrol_config_commit_readback_failed'
            }
        }
        elseif ([string]$readback.appControlTransactionId -ne $TransactionId) {
            throw 'appcontrol_config_commit_readback_failed'
        }

        if ($null -ne $Config) {
            foreach ($entry in $writes) {
                if ($Config -is [System.Collections.IDictionary]) {
                    $Config[$entry.Name] = $entry.Value
                }
                elseif ($Config.PSObject.Properties[$entry.Name]) {
                    $Config.$($entry.Name) = $entry.Value
                }
                else {
                    $Config | Add-Member -MemberType NoteProperty -Name $entry.Name -Value $entry.Value -Force
                }
            }
        }
    }
    finally {
        if ($null -ne $lock -and $lock.Acquired) {
            Exit-OpenPathAppControlTransaction -Lock $lock
        }
    }
}

function Restore-OpenPathAppControlSecurityConfig {
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot, [Parameter(Mandatory = $true)][object]$Transaction)
    $metadata = $Transaction.ConfigurationMetadata
    if ($null -eq $metadata -or $metadata.RequireConfigCommit -ne $true -or $null -eq $metadata.Before) { return }
    $configPath = Join-Path (Join-Path $OpenPathRoot 'data') 'config.json'
    $config = Get-OpenPathAppControlInstalledConfig -OpenPathRoot $OpenPathRoot
    if ($null -eq $config) { throw 'appcontrol_config_unavailable' }
    foreach ($name in @('appControlCommitState', 'activeAppControlProfile', 'appControlTransactionId')) {
        $beforeProperty = $metadata.Before.PSObject.Properties[$name]
        $currentProperty = $config.PSObject.Properties[$name]
        if ($null -ne $beforeProperty) {
            if ($null -ne $currentProperty) { $config.$name = $beforeProperty.Value }
            else { $config | Add-Member -NotePropertyName $name -NotePropertyValue $beforeProperty.Value }
        }
        elseif ($null -ne $currentProperty) {
            $config.PSObject.Properties.Remove($name)
        }
    }
    $json = $config | ConvertTo-Json -Depth 20
    $temporary = $configPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        Set-Content -LiteralPath $temporary -Value $json -Encoding UTF8
        Move-Item -LiteralPath $temporary -Destination $configPath -Force -ErrorAction Stop
    }
    finally { Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue }
}

function Join-OpenPathAppControlPath {
    param(
        [Parameter(Mandatory = $true)][string]$Base,
        [Parameter(Mandatory = $true)][string[]]$Parts
    )

    if ($Base -match '^[A-Za-z]:' -or $Base -match '^[\\/]{2}') {
        $path = $Base.TrimEnd('\', '/')
        foreach ($part in @($Parts)) {
            $path += '\' + ([string]$part).Trim('\', '/')
        }
        return $path
    }
    $path = $Base
    foreach ($part in @($Parts)) {
        $path = Join-Path $path ([string]$part)
    }
    return $path
}

function Get-OpenPathAppControlChannelForRoot {
    [CmdletBinding()]
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $installedConfig = Get-OpenPathAppControlInstalledConfig -OpenPathRoot $OpenPathRoot
    return [pscustomobject][ordered]@{
        Config = $installedConfig
        Channel = Get-OpenPathAppControlChannel -Config $installedConfig -OpenPathRoot $OpenPathRoot
    }
}

function Test-OpenPathAppControlOnWindows {
    [CmdletBinding()]
    param()

    return ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT')
}

function Test-OpenPathAppControlNeedsSystemExecution {
    [CmdletBinding()]
    param()

    if (-not (Test-OpenPathAppControlOnWindows)) { return $false }
    if (Test-OpenPathAppControlRunningAsSystem) { return $false }
    return $true
}

function Get-OpenPathAppControlMdmPolicyXmlRaw {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    if (-not (Test-OpenPathAppControlNeedsSystemExecution)) {
        return [string](Get-OpenPathMdmAppLockerPolicyXml)
    }
    if (Invoke-OpenPathAppControlAsSystem -Action Read -OpenPathRoot $OpenPathRoot) {
        return [string](Get-OpenPathMdmAppControlLastReadPolicyXml)
    }
    throw "appcontrol_mdm_read_failed: $(Get-OpenPathMdmAppControlLastError)"
}

function Get-OpenPathAppControlMdmPolicyXmlSnapshot {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $policyXml = [string](Get-OpenPathAppControlMdmPolicyXmlRaw -OpenPathRoot $OpenPathRoot)
    if ([string]::IsNullOrWhiteSpace($policyXml)) {
        return '<AppLockerPolicy Version="1" />'
    }
    return $policyXml
}

function Set-OpenPathAppControlMdmPolicy {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$PolicyXml
    )

    if (Test-OpenPathAppControlNeedsSystemExecution) {
        if (-not (Invoke-OpenPathAppControlAsSystem -Action Apply -OpenPathRoot $OpenPathRoot -PolicyXml $PolicyXml)) {
            throw "appcontrol_mdm_write_failed: $(Get-OpenPathMdmAppControlLastError)"
        }
        return $true
    }
    if (-not (Set-OpenPathMdmAppLockerPolicy -PolicyXml $PolicyXml)) {
        throw "appcontrol_mdm_write_failed: $(Get-OpenPathMdmAppControlLastError)"
    }
    return $true
}

function Remove-OpenPathAppControlMdmPolicy {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    if (Test-OpenPathAppControlNeedsSystemExecution) {
        if (-not (Invoke-OpenPathAppControlAsSystem -Action Remove -OpenPathRoot $OpenPathRoot)) {
            throw "appcontrol_mdm_write_failed: $(Get-OpenPathMdmAppControlLastError)"
        }
        return $true
    }
    if (-not (Remove-OpenPathMdmAppLockerPolicy)) {
        throw "appcontrol_mdm_write_failed: $(Get-OpenPathMdmAppControlLastError)"
    }
    return $true
}

function Test-OpenPathAppControlMdmPolicyPresent {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    try {
        $raw = [string](Get-OpenPathAppControlMdmPolicyXmlRaw -OpenPathRoot $OpenPathRoot)
        return (-not [string]::IsNullOrWhiteSpace($raw))
    }
    catch {
        return $false
    }
}

function Compare-OpenPathAppControlPolicyXml {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateSet('GroupPolicy', 'Mdm')][string]$Channel,
        [AllowNull()][AllowEmptyString()][string]$Expected = '',
        [AllowNull()][AllowEmptyString()][string]$Actual = ''
    )

    if ($Channel -eq 'Mdm') {
        return [bool](Test-OpenPathMdmPolicyXmlEqual -Expected $Expected -Actual $Actual)
    }
    return [bool](Compare-OpenPathAppLockerPolicyXml -Expected $Expected -Actual $Actual)
}

function Get-OpenPathAppControlTransactionHandlers {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $script:OpenPathAppControlHandlerRoot = $OpenPathRoot
    $applyGpo = {
        param($snapshot)
        $recoveryPath = Join-Path ([IO.Path]::GetTempPath()) ('openpath-appcontrol-recovery-' + [guid]::NewGuid().ToString('N') + '.xml')
        try {
            Set-Content -LiteralPath $recoveryPath -Value $snapshot -Encoding UTF8
            Set-AppLockerPolicy -XMLPolicy $recoveryPath -ErrorAction Stop
        }
        finally { Remove-Item -LiteralPath $recoveryPath -Force -ErrorAction SilentlyContinue }
    }
    $readGpo = {
        [string](Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
    }
    $compareGpo = {
        param($expected, $actual)
        Compare-OpenPathAppLockerPolicyXml -Expected $expected -Actual $actual
    }
    $applyMdm = {
        param($snapshot)
        Set-OpenPathAppControlMdmPolicy -OpenPathRoot $script:OpenPathAppControlHandlerRoot -PolicyXml ([string]$snapshot)
    }
    $readMdm = {
        Get-OpenPathAppControlMdmPolicyXmlSnapshot -OpenPathRoot $script:OpenPathAppControlHandlerRoot
    }
    $compareMdm = {
        param($expected, $actual)
        Compare-OpenPathAppControlPolicyXml -Channel 'Mdm' -Expected $expected -Actual $actual
    }
    return @{
        GroupPolicy = @{
            ApplyLocalPolicy = $applyGpo
            ReadLocalPolicy = $readGpo
            ComparePolicy = $compareGpo
        }
        Mdm = @{
            ApplyLocalPolicy = $applyMdm
            ReadLocalPolicy = $readMdm
            ComparePolicy = $compareMdm
            AllowDriftRecovery = $true
        }
    }
}

function Invoke-OpenPathAppControlRecovery {
    <#
    .SYNOPSIS
        Resolves a pending AppControl transaction journal under the machine lock.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $handlers = Get-OpenPathAppControlTransactionHandlers -OpenPathRoot $OpenPathRoot
    $lock = $null
    try {
        $lock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot
        if (-not $lock.Acquired) { return $false }
        $recovery = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $OpenPathRoot `
            -ApplyLocalPolicy $handlers.GroupPolicy.ApplyLocalPolicy `
            -ReadLocalPolicy $handlers.GroupPolicy.ReadLocalPolicy `
            -ComparePolicy $handlers.GroupPolicy.ComparePolicy `
            -ChannelHandlers $handlers `
            -RestoreConfiguration {
                param($recoveryTransaction)
                Restore-OpenPathAppControlSecurityConfig -OpenPathRoot $OpenPathRoot -Transaction $recoveryTransaction
            }
        return [bool]$recovery.Resolved
    }
    catch {
        Write-OpenPathLog "AppControl recovery failed: $_" -Level WARN
        return $false
    }
    finally {
        if ($null -ne $lock) { Exit-OpenPathAppControlTransaction -Lock $lock }
    }
}

function Remove-OpenPathGpoAppLockerRulesIfPresent {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    if (-not (Test-OpenPathAppLockerCommandsAvailable)) {
        return $true
    }
    $currentPolicyText = [string](Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
    if ([string]::IsNullOrWhiteSpace($currentPolicyText)) { return $true }
    $policyXml = [xml]$currentPolicyText
    $removed = 0
    foreach ($collection in @($policyXml.AppLockerPolicy.RuleCollection)) {
        if ($null -eq $collection) { continue }
        foreach ($rule in @($collection.ChildNodes)) {
            if ($rule.NodeType -eq [System.Xml.XmlNodeType]::Element -and (Test-OpenPathAppLockerRuleManaged -Rule $rule)) {
                [void]$collection.RemoveChild($rule)
                $removed++
            }
        }
    }
    if ($removed -eq 0) {
        return $true
    }
    $tempPath = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-appcontrol-gpo-cleanup-' + [guid]::NewGuid().ToString('N') + '.xml')
    try {
        $policyXml.Save($tempPath)
        Set-AppLockerPolicy -XMLPolicy $tempPath -ErrorAction Stop
        $readback = [string](Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
        if (-not (Compare-OpenPathAppLockerPolicyXml -Expected ([string]$policyXml.OuterXml) -Actual $readback)) {
            throw 'appcontrol_gpo_cleanup_unverified'
        }
        return $true
    }
    finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
}

function Write-OpenPathAppControlLastApply {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    try {
        $path = Join-OpenPathAppControlPath -Base $OpenPathRoot -Parts @('data', 'appcontrol-last-apply.json')
        $directory = Split-Path -Path $path -Parent
        if ($directory -and -not (Test-Path -LiteralPath $directory -PathType Container)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        $data = [pscustomobject][ordered]@{ appliedAt = [DateTime]::UtcNow.ToString('O') }
        if (Get-Command -Name 'Write-OpenPathAtomicJsonFile' -ErrorAction SilentlyContinue) {
            Write-OpenPathAtomicJsonFile -Path $path -Data $data -Depth 4
        }
        else {
            [System.IO.File]::WriteAllText($path, ($data | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
        }
    }
    catch { }
}

function Get-OpenPathAppControlLastApplyUtc {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $fallback = [DateTimeOffset]::UtcNow.AddHours(-24)
    try {
        $path = Join-OpenPathAppControlPath -Base $OpenPathRoot -Parts @('data', 'appcontrol-last-apply.json')
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $fallback }
        $parsed = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        if ($parsed -and $parsed.PSObject.Properties['appliedAt']) {
            $value = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse([string]$parsed.appliedAt, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$value)) {
                return $value.ToUniversalTime()
            }
        }
    }
    catch { }
    return $fallback
}

function Test-OpenPathAppControlPendingAgentUpdate {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $updateRoot = Join-OpenPathAppControlPath -Base $OpenPathRoot -Parts @('data', 'agent-update')
    if (Test-Path -LiteralPath (Join-OpenPathAppControlPath -Base $updateRoot -Parts @('update-journal.json')) -PathType Leaf) {
        return $true
    }
    if (Test-Path -LiteralPath (Join-OpenPathAppControlPath -Base $updateRoot -Parts @('recovery-state.json')) -PathType Leaf) {
        return $true
    }
    $backupsRoot = Join-OpenPathAppControlPath -Base $updateRoot -Parts @('backups')
    if (Test-Path -LiteralPath $backupsRoot -PathType Container) {
        $intent = Get-ChildItem -LiteralPath $backupsRoot -Directory -Filter 'run-*' -ErrorAction SilentlyContinue |
            Where-Object { Test-Path -LiteralPath (Join-OpenPathAppControlPath -Base $_.FullName -Parts @('journal-intent.json')) -PathType Leaf } |
            Select-Object -First 1
        if ($intent) { return $true }
    }
    return $false
}

function Set-OpenPathNonAdminAppControl {
    <#
    .SYNOPSIS
    Applies the OpenPath non-admin AppLocker policy, backing up the current policy first and restoring it on validation failure.
    .DESCRIPTION
    Requires administrator privileges. Backs up the current AppLocker policy to disk, builds the
    merged OpenPath policy, applies it, then validates the result. If validation fails the backup
    is restored. Also ensures the Application Identity service is running after a successful apply.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,

        [ValidateSet('AuditOnly', 'Enforced')]
        [string]$Mode = 'Enforced',

        [string[]]$ApprovedBrowsers = @('Firefox'),

        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [AllowNull()]
        [object]$ApplicationCatalog = $null,

        [AllowNull()]
        [object[]]$ClassroomApplications = @(),

        [ValidateRange(0, 600)]
        [int]$ActivationTimeoutSeconds = 20,

        [string]$DiagnosticStatusPath = '',

        [bool]$EnforceMsiRules = $false,

        [bool]$EnforceDllRules = $false
    )

    if (-not (Test-OpenPathApplicationApprovalCatalog -Profile $Profile -Catalog $ApplicationCatalog)) {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'catalog-validation' -ReasonCode 'strict_catalog_invalid')
        return $false
    }

    if (-not (Get-Command -Name Test-AdminPrivileges -ErrorAction SilentlyContinue)) {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'dependency-check' -ReasonCode 'appcontrol_capability_unavailable')
        return $false
    }
    if (-not (Test-AdminPrivileges)) {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'privilege-check' -ReasonCode 'appcontrol_admin_required')
        Write-OpenPathLog 'Administrator privileges required for AppLocker configuration' -Level ERROR
        return $false
    }
    $preChannel = Get-OpenPathAppControlChannelForRoot -OpenPathRoot $OpenPathRoot
    $preChannelName = [string]$preChannel.Channel.Channel
    if ($preChannelName -eq 'None') {
        if (Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot) {
            if (-not $PSCmdlet.ShouldProcess('Windows AppLocker', 'Remove OpenPath MDM app control policy')) {
                Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
                    New-OpenPathAppControlPreconditionDiagnostic -Substep 'should-process' -ReasonCode 'appcontrol_apply_not_authorized')
                return $false
            }
            $removeLock = $null
            try {
                $removeLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot
                if (-not $removeLock.Acquired) { throw 'appcontrol_transaction_busy' }
                Remove-OpenPathAppControlMdmPolicy -OpenPathRoot $OpenPathRoot | Out-Null
                Write-OpenPathLog 'OpenPath AppControl MDM policy removed because no channel is enabled'
            }
            catch {
                Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
                    New-OpenPathAppControlPreconditionDiagnostic -Substep 'capability-check' -ReasonCode 'appcontrol_capability_unavailable')
                Write-OpenPathLog "Failed to remove OpenPath AppControl MDM policy while the channel is off: $_" -Level WARN
                return $false
            }
            finally {
                if ($null -ne $removeLock) { Exit-OpenPathAppControlTransaction -Lock $removeLock }
            }
        }
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'capability-check' -ReasonCode 'appcontrol_capability_unavailable')
        Write-OpenPathLog 'AppLocker cmdlets unavailable; non-admin app control not applied' -Level WARN
        return $false
    }
    if (-not (Test-OpenPathAppControlAvailable -Config $preChannel.Config -OpenPathRoot $OpenPathRoot)) {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'capability-check' -ReasonCode 'appcontrol_capability_unavailable')
        Write-OpenPathLog 'AppLocker cmdlets unavailable; non-admin app control not applied' -Level WARN
        return $false
    }
    if (-not $PSCmdlet.ShouldProcess('Windows AppLocker', "Configure OpenPath non-admin app control in $Mode mode")) {
        Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic (
            New-OpenPathAppControlPreconditionDiagnostic -Substep 'should-process' -ReasonCode 'appcontrol_apply_not_authorized')
        return $false
    }

    $diagnosticSubstep = 'policy-backup'
    $failureDiagnostic = $null
    $policyApplied = $false
    $transactionLock = $null
    $transaction = $null
    $policyPath = $null
    $handlers = Get-OpenPathAppControlTransactionHandlers -OpenPathRoot $OpenPathRoot
    try {
        try {
            $transactionLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot
            if (-not $transactionLock.Acquired) {
                throw 'appcontrol_transaction_busy'
            }
        }
        catch {
            $diagnosticSubstep = 'transaction-lock'
            throw
        }
        $recoveryResult = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $OpenPathRoot -ApplyLocalPolicy $handlers.GroupPolicy.ApplyLocalPolicy -ReadLocalPolicy $handlers.GroupPolicy.ReadLocalPolicy -ComparePolicy $handlers.GroupPolicy.ComparePolicy -ChannelHandlers $handlers -RestoreConfiguration {
            param($recoveryTransaction)
            Restore-OpenPathAppControlSecurityConfig -OpenPathRoot $OpenPathRoot -Transaction $recoveryTransaction
        }
        if (-not $recoveryResult.Resolved) {
            throw 'appcontrol_recovery_required'
        }
        $diagnosticSubstep = 'config'
        # Read the installed intent only after the machine lock and recovery
        # fence. A concurrent installer/config writer must not be able to
        # change the requested profile or mode between the check and apply.
        $installedConfig = Get-OpenPathAppControlInstalledConfig -OpenPathRoot $OpenPathRoot
        $configuredProfile = if ($null -ne $installedConfig -and $installedConfig.PSObject.Properties['appControlProfile']) {
            [string]$installedConfig.appControlProfile
        }
        else { '' }
        $configuredMode = if ($null -ne $installedConfig -and $installedConfig.PSObject.Properties['nonAdminAppControlMode']) {
            [string]$installedConfig.nonAdminAppControlMode
        }
        else { '' }
        $installedIntent = if ($null -ne $installedConfig) {
            Get-OpenPathAppControlIntent -Config $installedConfig -OpenPathRoot $OpenPathRoot
        }
        else { $null }
        $requestedListHash = Get-OpenPathClassroomApplicationListHash -Applications $ClassroomApplications
        if ($null -eq $installedConfig -or
            [string]::IsNullOrWhiteSpace($configuredProfile) -or
            [string]::IsNullOrWhiteSpace($configuredMode) -or
            $configuredProfile -ne $Profile -or
            $installedIntent.Profile -ne $Profile -or
            $installedIntent.Mode -ne $Mode -or
            $installedIntent.ClassroomListHash -ne $requestedListHash) {
            throw 'appcontrol_config_unavailable'
        }
        $installedMsiRulesEnabled = if ($installedIntent.PSObject.Properties['MsiRulesEnabled']) { [bool]$installedIntent.MsiRulesEnabled } else { $Profile -eq 'StrictApplicationAllowlist' }
        $installedDllRulesEnabled = if ($installedIntent.PSObject.Properties['DllRulesEnabled']) { [bool]$installedIntent.DllRulesEnabled } else { $Profile -eq 'StrictApplicationAllowlist' }
        if ($Profile -eq 'ManagedBrowserCompatibility') {
            if ($PSBoundParameters.ContainsKey('EnforceMsiRules') -and [bool]$EnforceMsiRules -ne $installedMsiRulesEnabled) {
                throw 'appcontrol_config_unavailable'
            }
            if ($PSBoundParameters.ContainsKey('EnforceDllRules') -and [bool]$EnforceDllRules -ne $installedDllRulesEnabled) {
                throw 'appcontrol_config_unavailable'
            }
        }
        $effectiveEnforceMsi = $installedMsiRulesEnabled
        $effectiveEnforceDll = $installedDllRulesEnabled
        $channelName = [string](Get-OpenPathAppControlChannel -Config $installedConfig -OpenPathRoot $OpenPathRoot).Channel

        # Group membership is part of this serialized AppControl operation;
        # never reconcile it in a competing installer/watchdog path.
        if ((Get-Command -Name 'Sync-OpenPathRestrictedGroup' -ErrorAction SilentlyContinue) -and
            (Get-Command -Name 'Get-LocalGroup' -ErrorAction SilentlyContinue)) {
            if (-not (Sync-OpenPathRestrictedGroup -CreateIfMissing $true -DiagnosticStatusPath $DiagnosticStatusPath)) {
                throw 'appcontrol_restricted_group_sync_failed'
            }
        }
        if ($channelName -eq 'Mdm') {
            $diagnosticSubstep = 'mdm-update-pending'
            if (Test-OpenPathAppControlPendingAgentUpdate -OpenPathRoot $OpenPathRoot) {
                throw 'appcontrol_update_unconfirmed'
            }
            $runtimeBaseline = $null
            if ($Profile -eq 'StrictApplicationAllowlist') {
                $diagnosticSubstep = 'runtime-inventory'
                $runtimeBaseline = Get-OpenPathWindowsRuntimeBaseline
                if (-not (Test-OpenPathWindowsRuntimeBaseline -Baseline $runtimeBaseline)) {
                    throw 'appcontrol_windows_runtime_baseline_invalid'
                }
            }
            $diagnosticSubstep = 'policy-generation'
            $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $OpenPathRoot -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -WindowsRuntimeBaseline $runtimeBaseline -ClassroomApplications $ClassroomApplications -EnforceMsiRules $effectiveEnforceMsi -EnforceDllRules $effectiveEnforceDll
            $policyXml = New-OpenPathAppLockerPolicyXml -Spec $spec
            if ($Profile -eq 'StrictApplicationAllowlist' -and
                -not (Test-OpenPathAppLockerBoundaryPolicy -PolicyXml ([xml]$policyXml) -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $spec.BrowserInventory -WindowsRuntimeBaseline $runtimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -EnforceMsiRules $effectiveEnforceMsi -EnforceDllRules $effectiveEnforceDll)) {
                throw 'strict_required_rule_missing'
            }
            $diagnosticSubstep = 'service-config'
            Set-OpenPathAppIdentityServiceAutomatic
            $diagnosticSubstep = 'service-start'
            Start-Service -Name AppIDSvc -ErrorAction Stop
            if (-not (Test-OpenPathAppIdentityServiceRunning)) {
                throw 'AppIDSvc did not reach Running after Start-Service'
            }
            $currentPolicyText = Get-OpenPathAppControlMdmPolicyXmlSnapshot -OpenPathRoot $OpenPathRoot
            $configBefore = [ordered]@{}
            foreach ($name in @('appControlCommitState', 'activeAppControlProfile', 'appControlTransactionId')) {
                if ($installedConfig.PSObject.Properties[$name]) { $configBefore[$name] = $installedConfig.$name }
            }
            $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -LocalPolicyXml ([string]$currentPolicyText) -EffectivePolicyXml ([string]$currentPolicyText) -Operation 'apply' -Channel 'Mdm' -ConfigurationMetadata @{ profile = $Profile; mode = $Mode; RequireConfigCommit = $true; Before = [pscustomobject]$configBefore }
            Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml ([string]$policyXml) | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
            $diagnosticSubstep = 'mdm-policy-apply'
            & $handlers.Mdm.ApplyLocalPolicy ([string]$policyXml) | Out-Null
            $policyApplied = $true
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'applied' | Out-Null

            $diagnosticSubstep = 'validation'
            if (-not (Test-OpenPathNonAdminAppControlActive -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -WindowsRuntimeBaseline $runtimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -IgnoreTransactionId ([string]$transaction.TransactionId) -EnforceMsiRules $effectiveEnforceMsi -EnforceDllRules $effectiveEnforceDll)) {
                $health = $script:OpenPathLastAppControlHealth
                if ($null -eq $health) {
                    $health = [pscustomobject]@{
                        ReasonCodes = @('appcontrol_health_evaluation_failed')
                        RestrictedTargetDetail = 'not-observed'
                        TargetSid = ''
                        GroupSid = ''
                        ProfilePath = ''
                        Expected = [pscustomobject]@{}
                        Observed = [pscustomobject]@{}
                        CleanupAttempted = 'not-observed'
                        CleanupSucceeded = 'not-observed'
                    }
                }
                $failureDiagnostic = New-OpenPathAppControlFailureDiagnostic -Health $health
                if ($Profile -eq 'StrictApplicationAllowlist' -and
                    @($failureDiagnostic.ReasonCodes) -notcontains 'strict_transition_failed') {
                    $failureDiagnostic.ReasonCodes = @($failureDiagnostic.ReasonCodes) + 'strict_transition_failed'
                }
                Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic $failureDiagnostic
                $failureDiagnostic.InternalRollbackAttempted = $true
                try {
                    $failureDiagnostic.InternalRollbackSucceeded = Invoke-OpenPathAppControlTransactionRollback -Transaction $transaction -ApplyLocalPolicy $handlers.Mdm.ApplyLocalPolicy -ReadLocalPolicy $handlers.Mdm.ReadLocalPolicy -ComparePolicy $handlers.Mdm.ComparePolicy
                    Restore-OpenPathAppControlSecurityConfig -OpenPathRoot $OpenPathRoot -Transaction $transaction
                }
                catch {
                    $failureDiagnostic.InternalRollbackSucceeded = $false
                    Write-OpenPathLog 'AppControl MDM validation failed and the transaction rollback could not be verified' -Level WARN
                }
                Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic $failureDiagnostic
                return $false
            }
            Remove-OpenPathGpoAppLockerRulesIfPresent -OpenPathRoot $OpenPathRoot | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'validated' | Out-Null
            Set-OpenPathAppControlCommittedConfig -OpenPathRoot $OpenPathRoot -Profile $Profile -Mode $Mode -TransactionId $transaction.TransactionId
            Confirm-OpenPathAppControlTransactionConfigurationCommit -Transaction $transaction | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'committed' | Out-Null
            Write-OpenPathAppControlLastApply -OpenPathRoot $OpenPathRoot
            Write-OpenPathLog "OpenPath non-admin app control applied in $Mode mode through the MDM channel"
            return $true
        }
        $appLockerBackupPath = Join-Path (Join-Path $OpenPathRoot 'data') 'applocker-backup.xml'
        $backupDir = Split-Path $appLockerBackupPath -Parent
        if (-not (Test-Path $backupDir)) {
            New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        }

        $currentPolicyText = Get-AppLockerPolicy -Local -Xml
        if (-not (Test-Path -LiteralPath $appLockerBackupPath -PathType Leaf)) {
            Set-Content -Path $appLockerBackupPath -Value $currentPolicyText -Encoding UTF8
        }

        $runtimeBaseline = $null
        if ($Profile -eq 'StrictApplicationAllowlist') {
            $diagnosticSubstep = 'runtime-inventory'
            $runtimeBaseline = Get-OpenPathWindowsRuntimeBaseline
            if (-not (Test-OpenPathWindowsRuntimeBaseline -Baseline $runtimeBaseline)) {
                throw 'appcontrol_windows_runtime_baseline_invalid'
            }
        }

        $diagnosticSubstep = 'policy-generation'
        $spec = New-OpenPathNonAdminAppLockerPolicySpec -OpenPathRoot $OpenPathRoot -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -WindowsRuntimeBaseline $runtimeBaseline -ClassroomApplications $ClassroomApplications -EnforceMsiRules $effectiveEnforceMsi -EnforceDllRules $effectiveEnforceDll
        $policyXml = New-OpenPathAppLockerPolicyXml -Spec $spec
        $mergedPolicyXml = Merge-OpenPathAppLockerPolicyXml -CurrentPolicy ([xml]$currentPolicyText) -OpenPathPolicy ([xml]$policyXml)
        # Validate the candidate in memory before crossing the AppLocker
        # mutation boundary.  The backup remains available for failures after
        # apply, but malformed strict candidates must never be applied first.
        $diagnosticSubstep = 'policy-preflight'
        if ($Profile -eq 'StrictApplicationAllowlist' -and
            -not (Test-OpenPathAppLockerBoundaryPolicy -PolicyXml ([xml]$mergedPolicyXml) -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -BrowserInventory $spec.BrowserInventory -WindowsRuntimeBaseline $runtimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -EnforceMsiRules $effectiveEnforceMsi -EnforceDllRules $effectiveEnforceDll)) {
            throw 'strict_required_rule_missing'
        }
        if ($Profile -eq 'StrictApplicationAllowlist') {
            $diagnosticSubstep = 'runtime-preflight'
            $declaredRuntimePackages = @($runtimeBaseline.Packages)
            if ($declaredRuntimePackages.Count -gt 0) {
                $nativeRuntimePackages = @($runtimeBaseline.NativeAppLockerPackages)
                if ($nativeRuntimePackages.Count -ne $declaredRuntimePackages.Count) {
                    throw 'appcontrol_windows_runtime_probe_failed'
                }
                $preflightTarget = Get-OpenPathAppControlProbeTarget
                $preflightDecisions = @(Invoke-OpenPathAppLockerPackageEvaluation -PolicyXml ([string]$mergedPolicyXml.OuterXml) -Packages $nativeRuntimePackages -UserSid ([string]$preflightTarget.UserSid))
                if ($preflightDecisions.Count -ne $nativeRuntimePackages.Count -or
                    @($preflightDecisions | Where-Object {
                            $observed = [string]$_.PolicyDecision
                            $expected = [string]$_.Expected
                            $acceptable = if ($expected -eq 'Denied') { @('Denied', 'DeniedByDefault') } else { @('Allowed') }
                            $observed -notin $acceptable
                        }).Count -gt 0) {
                    throw 'appcontrol_windows_runtime_probe_failed'
                }
            }
        }
        if ($Profile -eq 'ManagedBrowserCompatibility') {
            $diagnosticSubstep = 'inbox-app-preflight'
            $inboxPreflightPackages = @(Get-OpenPathInboxPackagedAppProbePackages)
            if ($inboxPreflightPackages.Count -gt 0) {
                $preflightTarget = Get-OpenPathAppControlProbeTarget
                $inboxPreflightDecisions = @(Invoke-OpenPathAppLockerPackageEvaluation -PolicyXml ([string]$mergedPolicyXml.OuterXml) -Packages $inboxPreflightPackages -UserSid ([string]$preflightTarget.UserSid) -AllowDeniedObservations)
                if (Test-OpenPathInboxPackagedAppDenied -Decisions $inboxPreflightDecisions) {
                    throw 'appcontrol_inbox_packaged_app_denied'
                }
            }
        }
        $effectivePolicyText = $null
        try { $effectivePolicyText = [string](Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop) } catch { $effectivePolicyText = [string]$currentPolicyText }
        $configBefore = [ordered]@{}
        foreach ($name in @('appControlCommitState', 'activeAppControlProfile', 'appControlTransactionId')) {
            if ($installedConfig.PSObject.Properties[$name]) { $configBefore[$name] = $installedConfig.$name }
        }
        $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -LocalPolicyXml ([string]$currentPolicyText) -EffectivePolicyXml $effectivePolicyText -Operation 'apply' -Channel 'GroupPolicy' -ConfigurationMetadata @{ profile = $Profile; mode = $Mode; RequireConfigCommit = $true; Before = [pscustomobject]$configBefore }
        Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml ([string]$mergedPolicyXml.OuterXml) | Out-Null
        Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
        $policyPath = Join-Path ([System.IO.Path]::GetTempPath()) "openpath-applocker-$([guid]::NewGuid()).xml"
        $mergedPolicyXml.Save($policyPath)
        $diagnosticSubstep = 'policy-apply'
        # Set-AppLockerPolicy WindowsRuntime guard: strict inventory and its
        # canonical identity must have passed before this mutation boundary.
        Set-AppLockerPolicy -XMLPolicy $policyPath -ErrorAction Stop
        $policyApplied = $true
        Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'applied' | Out-Null
        Remove-Item $policyPath -Force -ErrorAction SilentlyContinue

        $diagnosticSubstep = 'service-config'
        Set-OpenPathAppIdentityServiceAutomatic
        $diagnosticSubstep = 'service-start'
        Start-Service -Name AppIDSvc -ErrorAction Stop
        if (-not (Test-OpenPathAppIdentityServiceRunning)) {
            throw 'AppIDSvc did not reach Running after Start-Service'
        }

        $diagnosticSubstep = 'filter-driver'
        Start-OpenPathAppLockerFilterDriver

        $diagnosticSubstep = 'policy-activation'
        $activation = Invoke-OpenPathAppControlPolicyConverterActivation -TimeoutSeconds $ActivationTimeoutSeconds
        if ($activation.status -ne 'observed') {
            Write-OpenPathLog 'AppLocker policy activation was inconclusive; continuing with validation' -Level WARN
        }

        $diagnosticSubstep = 'validation'
        if (-not (Test-OpenPathNonAdminAppControlActive -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -WindowsRuntimeBaseline $runtimeBaseline -ClassroomApplications $ClassroomApplications -OpenPathRoot $OpenPathRoot -IgnoreTransactionId ([string]$transaction.TransactionId) -EnforceMsiRules $effectiveEnforceMsi -EnforceDllRules $effectiveEnforceDll)) {
            $health = $script:OpenPathLastAppControlHealth
            if ($null -eq $health) {
                $health = [pscustomobject]@{
                    ReasonCodes = @('appcontrol_health_evaluation_failed')
                    RestrictedTargetDetail = 'not-observed'
                    TargetSid = ''
                    GroupSid = ''
                    ProfilePath = ''
                    Expected = [pscustomobject]@{}
                    Observed = [pscustomobject]@{}
                    CleanupAttempted = 'not-observed'
                    CleanupSucceeded = 'not-observed'
                }
            }
            $failureDiagnostic = New-OpenPathAppControlFailureDiagnostic -Health $health
            if ($Profile -eq 'StrictApplicationAllowlist' -and
                @($failureDiagnostic.ReasonCodes) -notcontains 'strict_transition_failed') {
                $failureDiagnostic.ReasonCodes = @($failureDiagnostic.ReasonCodes) + 'strict_transition_failed'
            }
            Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic $failureDiagnostic

            $failureDiagnostic.InternalRollbackAttempted = $true
            try {
                if ($null -ne $transaction) {
                    $failureHandlers = if ($transaction.PSObject.Properties['Channel'] -and [string]$transaction.Channel -eq 'Mdm') { $handlers.Mdm } else { $handlers.GroupPolicy }
                    $failureDiagnostic.InternalRollbackSucceeded = Invoke-OpenPathAppControlTransactionRollback -Transaction $transaction -ApplyLocalPolicy $failureHandlers.ApplyLocalPolicy -ReadLocalPolicy $failureHandlers.ReadLocalPolicy -ComparePolicy $failureHandlers.ComparePolicy
                }
                else {
                    Set-AppLockerPolicy -XMLPolicy $appLockerBackupPath -ErrorAction Stop
                    $failureDiagnostic.InternalRollbackSucceeded = $true
                }
                if ($null -ne $transaction) {
                    Restore-OpenPathAppControlSecurityConfig -OpenPathRoot $OpenPathRoot -Transaction $transaction
                }
            }
            catch {
                $failureDiagnostic.InternalRollbackSucceeded = $false
                Write-OpenPathLog 'AppLocker validation failed and the transaction rollback could not be verified' -Level WARN
            }
            Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic $failureDiagnostic
            return $false
        }

        if ($channelName -eq 'GroupPolicy' -and (Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot)) {
            Remove-OpenPathAppControlMdmPolicy -OpenPathRoot $OpenPathRoot | Out-Null
        }
        if ($null -ne $transaction) {
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'validated' | Out-Null
            Set-OpenPathAppControlCommittedConfig -OpenPathRoot $OpenPathRoot -Profile $Profile -Mode $Mode -TransactionId $transaction.TransactionId
            Confirm-OpenPathAppControlTransactionConfigurationCommit -Transaction $transaction | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'committed' | Out-Null
        }
        Write-OpenPathLog "OpenPath non-admin app control applied in $Mode mode"
        return $true
    }
    catch {
        if ($null -eq $failureDiagnostic) {
            $reasonCode = switch ($diagnosticSubstep) {
                'config' { 'appcontrol_config_unavailable' }
                'policy-backup' { 'appcontrol_policy_backup_failed' }
                'transaction-lock' { 'appcontrol_transaction_security_failed' }
                'runtime-inventory' { 'appcontrol_windows_runtime_inventory_failed' }
                'policy-generation' { 'appcontrol_policy_generation_failed' }
                'policy-preflight' { if ($Profile -eq 'StrictApplicationAllowlist') { 'strict_required_rule_missing' } else { 'appcontrol_policy_generation_failed' } }
                'runtime-preflight' { 'appcontrol_windows_runtime_probe_failed' }
                'inbox-app-preflight' { 'appcontrol_inbox_packaged_app_denied' }
                'policy-apply' { 'appcontrol_policy_apply_failed' }
                'mdm-policy-apply' { 'appcontrol_mdm_write_failed' }
                'mdm-update-pending' { 'appcontrol_update_unconfirmed' }
                'service-config' { 'appcontrol_appidsvc_configuration_failed' }
                'service-start' { 'appcontrol_appidsvc_start_failed' }
                'filter-driver' { 'appcontrol_filter_driver_start_failed' }
                'policy-activation' { 'appcontrol_policy_activation_failed' }
                default { 'appcontrol_health_evaluation_failed' }
            }
            $failureDiagnostic = [pscustomobject][ordered]@{
                Stage = 'app-control'
                Substep = $diagnosticSubstep
                ReasonCodes = @($reasonCode)
                Detail = 'not-observed'
                TargetSid = ''
                GroupSid = ''
                ProfilePath = ''
                Expected = [pscustomobject][ordered]@{
                    RestrictedTarget = 'group-member-with-optional-materialized-profile'
                    AppIdentityService = 'Running'
                    LocalPolicy = 'present-valid'
                    EffectivePolicy = 'present-valid'
                    RuntimeBoundary = 'valid'
                }
                Observed = [pscustomobject][ordered]@{
                    RestrictedTarget = 'not-observed'
                    AppIdentityService = 'not-observed'
                    LocalPolicyPresent = 'not-observed'
                    LocalPolicyValid = 'not-observed'
                    EffectivePolicyPresent = 'not-observed'
                    EffectivePolicyValid = 'not-observed'
                    RuntimeDecisions = @()
                }
                AppControlCommitState = 'not-committed'
                InternalRollbackAttempted = 'not-observed'
                InternalRollbackSucceeded = 'not-observed'
                CleanupAttempted = 'not-observed'
                CleanupSucceeded = 'not-observed'
                PowerShellProcessArchitecture = "$(8 * [IntPtr]::Size)-bit"
            }
            if ($Profile -eq 'StrictApplicationAllowlist') {
                $failureDiagnostic.ReasonCodes = @($failureDiagnostic.ReasonCodes) + 'strict_transition_failed'
            }
            $rollbackRequired = [bool]$policyApplied
            if ($null -ne $transaction) {
                try {
                    $transactionState = Get-OpenPathAppControlTransaction -StateFile $transaction.StateFile
                    if ([string]$transactionState.State -in @('apply-attempted', 'applied', 'validated', 'rollback-attempted')) {
                        $rollbackRequired = $true
                    }
                    elseif ([string]$transactionState.State -eq 'prepared') {
                        Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'aborted' | Out-Null
                    }
                }
                catch {
                    # A journal that cannot be read is itself recovery evidence;
                    # do not claim rollback succeeded or silently retry policy.
                    $rollbackRequired = $true
                    $failureDiagnostic.ReasonCodes = @($failureDiagnostic.ReasonCodes) + 'appcontrol_recovery_required'
                }
            }
            if ($rollbackRequired) {
                $failureDiagnostic.InternalRollbackAttempted = $true
                try {
                    if ($null -ne $transaction) {
                        $rollbackHandlers = if ($transaction.PSObject.Properties['Channel'] -and [string]$transaction.Channel -eq 'Mdm') { $handlers.Mdm } else { $handlers.GroupPolicy }
                        $failureDiagnostic.InternalRollbackSucceeded = Invoke-OpenPathAppControlTransactionRollback -Transaction $transaction -ApplyLocalPolicy $rollbackHandlers.ApplyLocalPolicy -ReadLocalPolicy $rollbackHandlers.ReadLocalPolicy -ComparePolicy $rollbackHandlers.ComparePolicy
                    }
                    else {
                        Set-AppLockerPolicy -XMLPolicy $appLockerBackupPath -ErrorAction Stop
                        $failureDiagnostic.InternalRollbackSucceeded = $true
                    }
                }
                catch {
                    $failureDiagnostic.InternalRollbackSucceeded = $false
                    Write-OpenPathLog 'AppLocker activation failed and the transaction rollback could not be verified' -Level WARN
                }
                if ($null -ne $transaction) {
                    try { Restore-OpenPathAppControlSecurityConfig -OpenPathRoot $OpenPathRoot -Transaction $transaction }
                    catch {
                        $failureDiagnostic.InternalRollbackSucceeded = $false
                        $failureDiagnostic.ReasonCodes = @($failureDiagnostic.ReasonCodes) + 'appcontrol_config_rollback_failed'
                    }
                }
            }
            Write-OpenPathAppControlDiagnosticFile -Path $DiagnosticStatusPath -Diagnostic $failureDiagnostic
        }
        Write-OpenPathLog "Failed to configure OpenPath non-admin app control: $_" -Level WARN
        return $false
    }
    finally {
        if ($policyPath) { Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue }
        if ($null -ne $transactionLock) {
            Exit-OpenPathAppControlTransaction -Lock $transactionLock
        }
    }
    return $true
}

function Test-OpenPathNonAdminAppControlActive {
    <#
    .SYNOPSIS
    Returns true when the structured OpenPath non-admin AppControl health is healthy.
    .DESCRIPTION
    Compatibility adapter for callers that only need the historical boolean contract.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('AuditOnly', 'Enforced')]
        [string]$Mode = 'Enforced',

        [string[]]$ApprovedBrowsers = @('Firefox'),

        [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
        [string]$Profile = 'ManagedBrowserCompatibility',

        [AllowNull()]
        [object]$ApplicationCatalog = $null,

        [AllowNull()]
        [object]$WindowsRuntimeBaseline = $null,

        [AllowNull()]
        [object[]]$ClassroomApplications = @(),

        [string]$IgnoreTransactionId = '',

        [string]$OpenPathRoot = $script:OpenPathRoot,

        [bool]$EnforceMsiRules = $false,

        [bool]$EnforceDllRules = $false
    )

    $enforcementRules = Get-OpenPathAppControlResolvedEnforcementRules -Profile $Profile -OpenPathRoot $OpenPathRoot
    $resolvedEnforceMsiRules = if ($PSBoundParameters.ContainsKey('EnforceMsiRules')) { [bool]$EnforceMsiRules } else { [bool]$enforcementRules.MsiRulesEnabled }
    $resolvedEnforceDllRules = if ($PSBoundParameters.ContainsKey('EnforceDllRules')) { [bool]$EnforceDllRules } else { [bool]$enforcementRules.DllRulesEnabled }
    $health = Get-OpenPathNonAdminAppControlHealth -Mode $Mode -ApprovedBrowsers $ApprovedBrowsers -Profile $Profile -ApplicationCatalog $ApplicationCatalog -WindowsRuntimeBaseline $WindowsRuntimeBaseline -ClassroomApplications $ClassroomApplications -IgnoreTransactionId $IgnoreTransactionId -OpenPathRoot $OpenPathRoot -EnforceMsiRules $resolvedEnforceMsiRules -EnforceDllRules $resolvedEnforceDllRules
    $script:OpenPathLastAppControlHealth = $health
    return [bool]$health.Healthy
}

function Remove-OpenPathNonAdminAppControl {
    <#
    .SYNOPSIS
    Removes all OpenPath-managed AppLocker rules from the active channel and keeps other rules.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$OpenPathRoot = $script:OpenPathRoot)

    $handlers = Get-OpenPathAppControlTransactionHandlers -OpenPathRoot $OpenPathRoot
    $commandsAvailable = [bool](Test-OpenPathAppLockerCommandsAvailable)
    $channelResult = Get-OpenPathAppControlChannelForRoot -OpenPathRoot $OpenPathRoot
    $mdmPolicyPresent = [bool](Test-OpenPathAppControlMdmPolicyPresent -OpenPathRoot $OpenPathRoot)
    if (-not $commandsAvailable -and -not $mdmPolicyPresent -and [string]$channelResult.Channel.Channel -ne 'Mdm') {
        return $true
    }
    if (-not $PSCmdlet.ShouldProcess('Windows AppLocker', 'Remove OpenPath non-admin app control rules')) {
        return $false
    }

    $transactionLock = $null
    $transaction = $null
    $policyPath = $null
    try {
        $transactionLock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot
        if (-not $transactionLock.Acquired) { return $false }
        $recoveryResult = Invoke-OpenPathAppControlTransactionRecovery -OpenPathRoot $OpenPathRoot -ApplyLocalPolicy $handlers.GroupPolicy.ApplyLocalPolicy -ReadLocalPolicy $handlers.GroupPolicy.ReadLocalPolicy -ComparePolicy $handlers.GroupPolicy.ComparePolicy -ChannelHandlers $handlers
        if (-not $recoveryResult.Resolved) { return $false }

        if ($mdmPolicyPresent -or [string]$channelResult.Channel.Channel -eq 'Mdm') {
            $beforeMdm = Get-OpenPathAppControlMdmPolicyXmlSnapshot -OpenPathRoot $OpenPathRoot
            $rawMdm = ''
            try { $rawMdm = [string](Get-OpenPathAppControlMdmPolicyXmlRaw -OpenPathRoot $OpenPathRoot) } catch { $rawMdm = '' }
            if (-not [string]::IsNullOrWhiteSpace($rawMdm)) {
                $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -LocalPolicyXml ([string]$beforeMdm) -EffectivePolicyXml ([string]$beforeMdm) -Operation 'remove' -Channel 'Mdm'
                $transactionCandidate = '<AppLockerPolicy Version="1" />'
                Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml $transactionCandidate | Out-Null
                Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
                Remove-OpenPathAppControlMdmPolicy -OpenPathRoot $OpenPathRoot
                Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'applied' | Out-Null
                $readback = Get-OpenPathAppControlMdmPolicyXmlSnapshot -OpenPathRoot $OpenPathRoot
                if (-not (Compare-OpenPathAppControlPolicyXml -Channel 'Mdm' -Expected $transactionCandidate -Actual $readback)) {
                    throw 'appcontrol_rollback_verification_failed'
                }
                Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'validated' | Out-Null
                Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'committed' | Out-Null
            }
        }

        if ($commandsAvailable) {
            $beforeLocal = [string](Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
            $beforeEffective = try { [string](Get-AppLockerPolicy -Effective -Xml -ErrorAction Stop) } catch { $beforeLocal }
            $policyXml = [xml](Get-AppLockerPolicy -Local -Xml)
            foreach ($collection in @($policyXml.AppLockerPolicy.RuleCollection)) {
                foreach ($rule in @($collection.ChildNodes)) {
                    if (Test-OpenPathAppLockerRuleManaged -Rule $rule) {
                        [void]$collection.RemoveChild($rule)
                    }
                }
            }

            $transaction = New-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot -LocalPolicyXml $beforeLocal -EffectivePolicyXml $beforeEffective -Operation 'remove' -Channel 'GroupPolicy'
            $transactionCandidate = [string]$policyXml.OuterXml
            Write-OpenPathAppControlTransactionCandidate -Transaction $transaction -CandidateXml $transactionCandidate | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'apply-attempted' | Out-Null
            $policyPath = Join-Path ([System.IO.Path]::GetTempPath()) "openpath-applocker-remove-$([guid]::NewGuid()).xml"
            $policyXml.Save($policyPath)
            Set-AppLockerPolicy -XMLPolicy $policyPath -ErrorAction Stop
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'applied' | Out-Null
            Remove-Item $policyPath -Force -ErrorAction SilentlyContinue
            $readback = [string](Get-AppLockerPolicy -Local -Xml -ErrorAction Stop)
            if (-not (Compare-OpenPathAppLockerPolicyXml -Expected $transactionCandidate -Actual $readback)) {
                throw 'appcontrol_rollback_verification_failed'
            }
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'validated' | Out-Null
            Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'committed' | Out-Null
        }
        Write-OpenPathLog 'OpenPath non-admin app control rules removed'
        return $true
    }
    catch {
        if ($null -ne $transaction) {
            try {
                $transactionState = Get-OpenPathAppControlTransaction -StateFile $transaction.StateFile
                if ([string]$transactionState.State -eq 'prepared') {
                    Set-OpenPathAppControlTransactionState -Transaction $transaction -State 'aborted' | Out-Null
                }
                elseif ([string]$transactionState.State -in @('apply-attempted', 'applied', 'validated', 'rollback-attempted')) {
                    $rollbackHandlers = if ($transaction.PSObject.Properties['Channel'] -and [string]$transaction.Channel -eq 'Mdm') { $handlers.Mdm } else { $handlers.GroupPolicy }
                    Invoke-OpenPathAppControlTransactionRollback -Transaction $transaction -ApplyLocalPolicy $rollbackHandlers.ApplyLocalPolicy -ReadLocalPolicy $rollbackHandlers.ReadLocalPolicy -ComparePolicy $rollbackHandlers.ComparePolicy | Out-Null
                }
            }
            catch { Write-OpenPathLog 'OpenPath removal rollback requires manual recovery' -Level WARN }
        }
        Write-OpenPathLog "Failed to remove OpenPath non-admin app control rules: $_" -Level WARN
        return $false
    }
    finally {
        if ($policyPath) { Remove-Item -LiteralPath $policyPath -Force -ErrorAction SilentlyContinue }
        if ($null -ne $transactionLock) { Exit-OpenPathAppControlTransaction -Lock $transactionLock }
    }
}

function Remove-OpenPathRestrictedGroup {
    <#
    .SYNOPSIS
    Removes the OpenPath-Restricted local group when it exists. No-op when absent or unavailable.
    #>
    [CmdletBinding()]
    param()

    if (-not (Get-Command -Name Get-LocalGroup -ErrorAction SilentlyContinue)) {
        return
    }
    try {
        if (Get-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction SilentlyContinue) {
            Remove-LocalGroup -Name 'OpenPath-Restricted' -ErrorAction Stop
            Write-OpenPathLog 'Removed OpenPath-Restricted group'
        }
    }
    catch {
        Write-OpenPathLog "Failed to remove OpenPath-Restricted group: $_" -Level WARN
    }
}

function Get-OpenPathAppControlDoctorReport {
    <#
    .SYNOPSIS
        Prints a read-only AppControl diagnostics report for an operator.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [AllowNull()][object]$Config = $null
    )

    $getProperty = {
        param($Object, [string]$Name)
        if ($null -eq $Object) { return $null }
        foreach ($property in @($Object.PSObject.Properties)) {
            if ($property.Name -ieq $Name) { return $property.Value }
        }
        return $null
    }
    $normalizeRollback = {
        param($Value)
        if ($null -eq $Value) { return 'not-observed' }
        if ($Value -is [bool]) { return [string]$Value }
        $text = [string]$Value
        if ($text -eq 'not-observed') { return $text }
        if ($text -match '^(?i)(true|false)$') { return [string]([bool]::Parse($text)) }
        return 'not-observed'
    }

    if ($null -eq $Config -and (Get-Command -Name 'Get-OpenPathConfig' -ErrorAction SilentlyContinue)) {
        try { $Config = Get-OpenPathConfig } catch { }
    }

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('OpenPath AppControl doctor report')

    $channelName = 'unavailable'
    $channelReason = ''
    if (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue) {
        try {
            $channel = Get-OpenPathAppControlChannel -Config $Config -OpenPathRoot $OpenPathRoot
            if ($null -ne $channel) {
                $channelName = [string]$channel.Channel
                if ($channel.PSObject.Properties['ReasonCode']) { $channelReason = [string]$channel.ReasonCode }
            }
        }
        catch { $channelName = 'unavailable' }
    }
    if ($channelName -notmatch '^[A-Za-z]+$') { $channelName = 'unavailable' }
    if ($channelReason -notmatch '^[a-z0-9_]+$') { $channelReason = '' }
    $channelLine = "Channel: $channelName"
    if ($channelReason) { $channelLine += " (reason=$channelReason)" }
    $lines.Add($channelLine)

    $posture = $null
    if (Get-Command -Name 'Get-OpenPathAppControlPosture' -ErrorAction SilentlyContinue) {
        try { $posture = Get-OpenPathAppControlPosture -Config $Config -OpenPathRoot $OpenPathRoot } catch { $posture = $null }
    }
    if ($null -ne $posture) {
        $lines.Add("Required: $([bool]$posture.Required)")
        $lines.Add("Boundary healthy: $([bool]$posture.BoundaryHealthy)")
        $lines.Add("Healthy: $([bool]$posture.Healthy)")
        if ($posture.PSObject.Properties['Intent'] -and $null -ne $posture.Intent) {
            $intent = $posture.Intent
            $intentMode = [string]$intent.Mode
            $intentProfile = [string]$intent.Profile
            $intentCommit = [string]$intent.CommitState
            if ($intentMode -notmatch '^[A-Za-z0-9._-]+$') { $intentMode = 'unknown' }
            if ($intentProfile -notmatch '^[A-Za-z0-9._-]+$') { $intentProfile = 'unknown' }
            if ($intentCommit -notmatch '^[A-Za-z0-9._-]+$') { $intentCommit = 'unknown' }
            $lines.Add("Intent: mode=$intentMode profile=$intentProfile commitState=$intentCommit")
        }
        $postureCodes = @()
        if ($posture.PSObject.Properties['ReasonCodes']) {
            $postureCodes = @($posture.ReasonCodes | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
        }
        $lines.Add("Reason codes: $($postureCodes -join ', ')")
        if ($posture.PSObject.Properties['ObservationError']) {
            $observationError = [string]$posture.ObservationError
            if ($observationError -match '^[a-z0-9_]+$') { $lines.Add("Observation error: $observationError") }
        }
    }
    else {
        $health = $null
        $healthCommand = Get-Command -Name 'Get-OpenPathNonAdminAppControlHealth' -ErrorAction SilentlyContinue
        if ($healthCommand) {
            try {
                $healthParams = @{ OpenPathRoot = $OpenPathRoot }
                if ($null -ne $Config -and $healthCommand.Parameters -and $healthCommand.Parameters.ContainsKey('Config')) {
                    $healthParams['Config'] = $Config
                }
                $health = Get-OpenPathNonAdminAppControlHealth @healthParams
            }
            catch { $health = $null }
        }
        if ($null -ne $health) {
            $healthHealthy = if ($health.PSObject.Properties['Healthy']) { [bool]$health.Healthy } else { $false }
            $lines.Add("Healthy: $healthHealthy")
            $healthCodes = @()
            if ($health.PSObject.Properties['ReasonCodes']) {
                $healthCodes = @($health.ReasonCodes | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
            }
            $lines.Add("Reason codes: $($healthCodes -join ', ')")
        }
        else {
            $lines.Add('Posture: unavailable')
        }
    }

    $pendingItems = @()
    try { $pendingItems = @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot) } catch { $pendingItems = @() }
    $lines.Add("Pending recovery journals: $($pendingItems.Count)")
    foreach ($item in $pendingItems) {
        $transactionId = [string](& $getProperty $item 'TransactionId')
        if ($transactionId -notmatch '^[A-Za-z0-9._-]+$' -or $transactionId -in @('.', '..')) { $transactionId = 'invalid-id' }
        $stateText = [string](& $getProperty $item 'State')
        if ($stateText -notmatch '^[a-z-]+$') { $stateText = 'unknown' }
        $reasonValue = & $getProperty $item 'ReasonCodes'
        $reasonCodes = @($reasonValue | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
        $lines.Add("  - transaction=$transactionId state=$stateText reasonCodes=$($reasonCodes -join ',')")
    }

    $pendingAgentUpdate = $false
    if (Get-Command -Name 'Test-OpenPathAppControlPendingAgentUpdate' -ErrorAction SilentlyContinue) {
        try { $pendingAgentUpdate = [bool](Test-OpenPathAppControlPendingAgentUpdate -OpenPathRoot $OpenPathRoot) } catch { $pendingAgentUpdate = $false }
    }
    $lines.Add("Pending agent update: $pendingAgentUpdate")

    $diagnosticPath = Join-OpenPathAppControlPath -Base $OpenPathRoot -Parts @('data', 'appcontrol-watchdog-repair-diagnostic.json')
    if (Test-Path -LiteralPath $diagnosticPath -PathType Leaf) {
        try {
            $diagnostic = Get-Content -LiteralPath $diagnosticPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $substepText = [string](& $getProperty $diagnostic 'Substep')
            if ($substepText -notmatch '^[A-Za-z0-9._-]+$') { $substepText = 'not-observed' }
            $diagnosticReasonValue = & $getProperty $diagnostic 'ReasonCodes'
            $diagnosticReasonCodes = @($diagnosticReasonValue | ForEach-Object { [string]$_ } | Where-Object { $_ -match '^[a-z0-9_]+$' } | Sort-Object -Unique)
            $rollbackAttempted = & $normalizeRollback (& $getProperty $diagnostic 'RollbackAttempted')
            $rollbackSucceeded = & $normalizeRollback (& $getProperty $diagnostic 'RollbackSucceeded')
            if ($rollbackAttempted -eq 'not-observed') {
                $rollbackAttempted = & $normalizeRollback (& $getProperty $diagnostic 'InternalRollbackAttempted')
            }
            if ($rollbackSucceeded -eq 'not-observed') {
                $rollbackSucceeded = & $normalizeRollback (& $getProperty $diagnostic 'InternalRollbackSucceeded')
            }
            $timestampRaw = & $getProperty $diagnostic 'timestamp'
            if ($null -ne $timestampRaw) {
                $timestampText = if ($timestampRaw -is [DateTime]) { ([DateTime]$timestampRaw).ToUniversalTime().ToString('O') }
                    elseif ($timestampRaw -is [DateTimeOffset]) { ([DateTimeOffset]$timestampRaw).ToUniversalTime().ToString('O') }
                    else { [string]$timestampRaw }
                if ($timestampText -match '^[A-Za-z0-9._:+-]+$') {
                    $lines.Add("Watchdog repair timestamp: $timestampText")
                }
            }
            $lines.Add("Watchdog repair diagnostic: substep=$substepText reasonCodes=$($diagnosticReasonCodes -join ',') rollbackAttempted=$rollbackAttempted rollbackSucceeded=$rollbackSucceeded")
        }
        catch {
            $lines.Add('Watchdog repair diagnostic: unreadable')
        }
    }
    else {
        $lines.Add('Watchdog repair diagnostic: none')
    }

    return ($lines -join [Environment]::NewLine)
}

function Reset-OpenPathAppControlPendingRecovery {
    <#
    .SYNOPSIS
        Archives stuck AppControl recovery journals under the machine lock.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$OpenPathRoot = $script:OpenPathRoot,
        [string[]]$TransactionIds = @(),
        [string]$Reason = 'operator-quarantine'
    )

    $getRemainingCount = {
        try { return @(Get-OpenPathAppControlPendingRecovery -OpenPathRoot $OpenPathRoot).Count } catch { return 0 }
    }
    $makeResult = {
        param([bool]$Cleared, [string[]]$Archived, [string[]]$Refused, [string]$ArchivePath, [int]$Remaining, [string]$FailureCode)
        [PSCustomObject][ordered]@{
            Cleared                = $Cleared
            ArchivedTransactionIds = @($Archived)
            RefusedTransactionIds  = @($Refused)
            ArchivePath            = $ArchivePath
            RemainingPendingCount  = $Remaining
            FailureCode            = $FailureCode
        }
    }

    if (-not (Get-Command -Name 'Test-AdminPrivileges' -ErrorAction SilentlyContinue)) {
        return & $makeResult $false @() @() '' (& $getRemainingCount) 'appcontrol_admin_required'
    }
    try { $isAdmin = [bool](Test-AdminPrivileges) } catch { $isAdmin = $false }
    if (-not $isAdmin) {
        return & $makeResult $false @() @() '' (& $getRemainingCount) 'appcontrol_admin_required'
    }
    if (-not $PSCmdlet.ShouldProcess($OpenPathRoot, 'Archive stuck AppControl recovery journals')) {
        return & $makeResult $false @() @() '' (& $getRemainingCount) 'appcontrol_apply_not_authorized'
    }

    $lock = $null
    try {
        $lock = Enter-OpenPathAppControlTransaction -OpenPathRoot $OpenPathRoot
        if (-not $lock.Acquired) {
            return & $makeResult $false @() @() '' (& $getRemainingCount) 'appcontrol_transaction_busy'
        }
        $res = Move-OpenPathAppControlPendingRecoveryToArchive -OpenPathRoot $OpenPathRoot -TransactionIds $TransactionIds -Reason $Reason
        $failureCode = if (@($res.RefusedTransactionIds).Count -gt 0) { 'appcontrol_recovery_archive_refused' } else { '' }
        return [PSCustomObject][ordered]@{
            Cleared                = [bool]($res.RemainingPendingCount -eq 0)
            ArchivedTransactionIds = @($res.ArchivedTransactionIds)
            RefusedTransactionIds  = @($res.RefusedTransactionIds)
            ArchivePath            = [string]$res.ArchivePath
            RemainingPendingCount  = [int]$res.RemainingPendingCount
            FailureCode            = $failureCode
        }
    }
    finally {
        if ($null -ne $lock) { Exit-OpenPathAppControlTransaction -Lock $lock }
    }
}

Export-ModuleMember -Function @(
    'Get-OpenPathAlwaysDeniedAppxProductNames',
    'Get-OpenPathMicrosoftAppxPublisherNames',
    'Get-OpenPathBrowserPluginDllPublisherNames',
    'Get-OpenPathSkypeAppxPackageIdentity',
    'Test-OpenPathApplicationApprovalCatalog',
    'New-OpenPathNonAdminAppLockerPolicySpec',
    'New-OpenPathAppLockerPolicyXml',
    'Merge-OpenPathAppLockerPolicyXml',
    'Test-OpenPathWindowsRuntimeBaseline',
    'Invoke-OpenPathAppLockerPackageEvaluation',
    'Test-OpenPathWindowsRuntimePolicy',
    'Test-OpenPathAppControlAvailable',
    'Get-OpenPathAppControlChannel',
    'Get-OpenPathAppControlMdmChannelEnabled',
    'Get-OpenPathMdmAppLockerCleanupCollectionCatalog',
    'Test-OpenPathMdmAppLockerClassesAvailable',
    'Set-OpenPathMdmAppLockerPolicy',
    'Get-OpenPathMdmAppLockerPolicyXml',
    'Test-OpenPathMdmRuleCollectionActive',
    'Remove-OpenPathMdmAppLockerPolicy',
    'Invoke-OpenPathAppControlAsSystem',
    'Get-OpenPathMdmAppControlLastError',
    'Get-OpenPathMdmAppControlLastReadPolicyXml',
    'Get-OpenPathMdmAppControlParentId',
    'Test-OpenPathAppControlMdmPolicyPresent',
    'Remove-OpenPathAppControlMdmPolicy',
    'Test-OpenPathAppControlPendingAgentUpdate',
    'Get-OpenPathAppControlDoctorReport',
    'Reset-OpenPathAppControlPendingRecovery',
    'Invoke-OpenPathAppControlRecovery',
    'Set-OpenPathAppControlSystemPathAcl',
    'Set-OpenPathNonAdminAppControl',
    'Set-OpenPathAppControlCommittedConfig',
    'Get-OpenPathNonAdminAppControlHealth',
    'Test-OpenPathNonAdminAppControlActive',
    'Remove-OpenPathNonAdminAppControl',
    'Get-OpenPathRestrictedGroupSid',
    'Sync-OpenPathRestrictedGroup',
    'Get-OpenPathRestrictedGroupSyncReasonCode',
    'Remove-OpenPathRestrictedGroup',
    'Get-OpenPathAppControlPendingRecovery',
    'Get-OpenPathWindowsInstallerPolicyStoreKey',
    'Get-OpenPathWindowsInstallerHardeningValueNames',
    'Sync-OpenPathWindowsInstallerPolicy',
    'Remove-OpenPathWindowsInstallerPolicy',
    'Get-OpenPathSafeBootNetworkRegistryPath',
    'Get-OpenPathSafeBootLedgerRegistryPath',
    'Get-OpenPathSafeBootAppControlKeySpec',
    'Sync-OpenPathSafeBootAppControl',
    'Remove-OpenPathSafeBootAppControl',
    # Re-exported from the nested AppControl.Transaction module so script
    # sessions (watchdog grace backup) share the instance Set uses.
    'Enter-OpenPathAppControlTransaction',
    'Exit-OpenPathAppControlTransaction'
)
