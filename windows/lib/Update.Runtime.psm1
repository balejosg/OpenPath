# OpenPath Windows update runtime helpers

$script:OpenPathUpdateRuntimeSessionInitialized = $false
$script:OpenPathUpdateRuntimeRoot = ''
. (Join-Path $PSScriptRoot 'internal\WindowsRoot.ps1')
. (Join-Path $PSScriptRoot 'internal\EndpointLocks.ps1')
. (Join-Path $PSScriptRoot 'internal\Common.MachineToken.ps1')
. (Join-Path $PSScriptRoot 'internal\Decommission.ps1')
. (Join-Path $PSScriptRoot 'internal\RuntimeDependency.Worker.ps1')
if (-not (Get-Command -Name 'ConvertTo-OpenPathBrandIconPath' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'internal\OpenPathConfig.Model.ps1')
}

function Import-OpenPathUpdateRuntimeHelper {
    <#
    .SYNOPSIS
    Dot-sources a helper file and promotes the specified functions into script scope.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string[]]$FunctionNames
    )

    . $Path

    $tokens = $null
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$parseErrors)
    if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
        throw "Failed to parse update runtime helper '$Path': $($parseErrors -join '; ')"
    }

    $topLevelFunctions = @(
        $ast.FindAll({
                param($node)
                if ($node -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                    return $false
                }
                $parent = $node.Parent
                while ($null -ne $parent) {
                    if ($parent -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
                        return $false
                    }
                    $parent = $parent.Parent
                }
                return $true
            }, $true)
    )

    foreach ($functionName in $FunctionNames) {
        $null = Get-Command -Name $functionName -CommandType Function -ErrorAction Stop
    }

    $namesToPromote = @(
        @($FunctionNames)
        @($topLevelFunctions | ForEach-Object { $_.Name })
    ) | Select-Object -Unique

    foreach ($functionName in @($namesToPromote)) {
        $command = Get-Command -Name $functionName -CommandType Function -ErrorAction Stop
        Set-Item -Path "Function:script:$functionName" -Value $command.ScriptBlock -Force
    }
}

function Initialize-OpenPathUpdateRuntimeSession {
    <#
    .SYNOPSIS
    Loads all modules and helper functions required for an update runtime session, skipping the load when already initialized for the same root.
    .DESCRIPTION
    Idempotent per OpenPathRoot value. On first call, bootstraps the script session, imports dependent
    modules, and dot-sources internal helper files to expose their functions in script scope.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = (Resolve-OpenPathWindowsRoot)
    )

    $OpenPathRoot = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot

    if (
        $script:OpenPathUpdateRuntimeSessionInitialized -and
        $script:OpenPathUpdateRuntimeRoot -eq $OpenPathRoot
    ) {
        return
    }

    Import-Module "$OpenPathRoot\lib\ScriptBootstrap.psm1" -Global
    Initialize-OpenPathScriptSession `
        -OpenPathRoot $OpenPathRoot `
        -DependentModules @('DNS', 'Network', 'Firewall', 'Browser', 'CaptivePortal', 'AppControl') `
        -RequiredCommands @(
        'Write-OpenPathLog',
        'Get-OpenPathConfig',
        'Set-OpenPathConfig',
        'Get-OpenPathFileAgeHours',
        'Get-HostFromUrl',
        'Get-OpenPathFromUrl',
        'Get-OpenPathRuntimeHealth',
        'Get-ValidWhitelistDomainsFromFile',
        'ConvertTo-OpenPathWhitelistFileContent',
        'Restore-OpenPathLatestCheckpoint',
        'Restore-OpenPathProtectedMode',
        'Save-OpenPathWhitelistCheckpoint',
        'Send-OpenPathHealthReport',
        'Sync-OpenPathFirefoxNativeHostState',
        'Invoke-OpenPathRuntimeDependencyQueue',
        'Get-OpenPathRuntimeDependencyOverlayState',
        'Set-OpenPathRuntimeDependencyOverlayApplied',
        'Test-OpenPathCaptivePortalState',
        'Update-OpenPathCaptivePortalObservation',
        'Disable-OpenPathCaptivePortalMode',
        'Get-OpenPathCapabilityStoragePath',
        'Set-OpenPathNonAdminAppControl',
        'Get-AcrylicPath',
        'Update-AcrylicHost',
        'Invoke-OpenPathAcrylicRestartLockScope',
        'Get-OpenPathDnsEngineState',
        'Update-OpenPathDnsPolicy',
        'Restart-OpenPathDnsEngine',
        'Get-OpenPathAgentServiceState',
        'Send-OpenPathAgentServiceReload',
        'Wait-OpenPathAgentServicePolicy',
        'Invoke-OpenPathAgentServicePolicyReload',
        'Test-OpenPathRuntimeDependencyWorkerWanted',
        'Clear-OpenPathDnsClientCache',
        'Clear-OpenPathRuntimeDependencyOverlay',
        'Restore-OriginalDNS',
        'Remove-OpenPathFirewall',
        'Test-FirewallActive',
        'Remove-BrowserPolicy',
        'Set-AllBrowserPolicy',
        'Test-OpenPathCaptivePortalModeActive',
        'Get-OpenPathCaptivePortalMarker'
    ) `
        -ScriptName 'Update-OpenPath.ps1' | Out-Null

    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\CapabilityStorage.ps1') `
        -FunctionNames @(
        'Get-OpenPathCapabilityStoragePath',
        'Set-OpenPathRuntimeDependencyReadAccess'
    )
    # AppControl.Catalog.ps1 dot-sources the generated catalog data; promotion only
    # covers a leaf's own functions, so the generated leaf is promoted explicitly.
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\AppControl.Catalog.Generated.ps1') `
        -FunctionNames @(
        'Get-OpenPathAppControlCatalogData'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\AppControl.Catalog.ps1') `
        -FunctionNames @(
        'Select-OpenPathApprovableClassroomApplications',
        'Get-OpenPathClassroomApplicationListHash'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\AppControl.ClassroomState.ps1') `
        -FunctionNames @(
        'Get-OpenPathAppControlClassroomStatePath',
        'Read-OpenPathAppControlClassroomState',
        'Write-OpenPathAppControlClassroomState',
        'Resolve-OpenPathClassroomDesiredState',
        'Write-OpenPathStudentAppControlState',
        'Invoke-OpenPathClassroomAppControlReconcile'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\AppControl.Posture.ps1') `
        -FunctionNames @(
        'Get-OpenPathAppControlIntent',
        'Get-OpenPathAppControlPosture'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\AppControl.Grace.ps1') `
        -FunctionNames @(
        'Read-OpenPathAppGraceLedger',
        'Test-OpenPathAppGraceLedgerNonEmpty',
        'Get-OpenPathAppGraceNextDeadlineUtc'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\EndpointPolicyState.ps1') `
        -FunctionNames @(
        'Get-OpenPathEndpointPolicyState',
        'Get-OpenPathCurrentEndpointPolicyState',
        'Resolve-OpenPathProtectedModeRestoreEligibility',
        'Get-OpenPathStaleFailsafeStatePath',
        'Get-OpenPathStaleFailsafeControlDomains',
        'Test-OpenPathStaleFailsafeEntryDue'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\EndpointPosture.ps1') `
        -FunctionNames @(
        'Test-OpenPathAdapterDnsPinnedToLocalResolver'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\EndpointStateReconciler.ps1') `
        -FunctionNames @(
        'New-OpenPathEndpointStateRepairPlan',
        'New-OpenPathWatchdogProtectedModeRepairPlan',
        'Invoke-OpenPathEndpointStateRepairPlan'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\AgentReleaseSignature.ps1') `
        -FunctionNames @(
        'Test-OpenPathAgentReleaseSignature'
    )
    Import-OpenPathUpdateRuntimeHelper `
        -Path (Join-Path $OpenPathRoot 'lib\internal\NativeHost.Build.ps1') `
        -FunctionNames @(
        'Invoke-OpenPathNativeHostCompilation',
        'Get-OpenPathNativeHostCompilerPath',
        'Get-OpenPathNativeHostFileSha256'
    )
    $trayBuildLeafPath = Join-Path $OpenPathRoot 'lib\internal\Tray.Build.ps1'
    if (Test-Path -LiteralPath $trayBuildLeafPath -PathType Leaf) {
        Import-OpenPathUpdateRuntimeHelper `
            -Path $trayBuildLeafPath `
            -FunctionNames @(
            'Invoke-OpenPathTrayEnsure'
        )
    }

    $script:OpenPathUpdateRuntimeSessionInitialized = $true
    $script:OpenPathUpdateRuntimeRoot = $OpenPathRoot
}

function Normalize-OpenPathMachineClientConfigDomains {
    <#
    .SYNOPSIS
    Normalizes a list of domain strings to trimmed, deduplicated, lowercase values.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Domains = $null)

    return @(
        @($Domains) |
            ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } |
            Where-Object { $_ } |
            Select-Object -Unique
    )
}

function ConvertTo-OpenPathMachineClientConfigAppControlSignature {
    param([AllowNull()][object]$AppControl = $null)

    if ($null -eq $AppControl) {
        return '<absent>'
    }
    $available = $false
    if ($AppControl -is [System.Collections.IDictionary]) {
        if ($AppControl.Contains('available')) { $available = [bool]$AppControl['available'] }
    }
    elseif ($AppControl.PSObject.Properties['available']) {
        $available = [bool]$AppControl.available
    }
    $applications = @()
    if ($AppControl -is [System.Collections.IDictionary]) {
        if ($AppControl.Contains('approvedApplications')) {
            $applications = @($AppControl['approvedApplications'])
        }
    }
    elseif ($AppControl.PSObject.Properties['approvedApplications']) {
        $applications = @($AppControl.approvedApplications)
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($application in $applications) {
        if ($null -eq $application) { continue }
        $publisher = if ($application.PSObject.Properties['publisherName']) { [string]$application.publisherName } else { '' }
        $product = if ($application.PSObject.Properties['productName']) { [string]$application.productName } else { '' }
        $lines.Add($publisher + "`n" + $product)
    }
    $lines.Sort([System.StringComparer]::Ordinal)
    return [string]$available + "`n" + ($lines.ToArray() -join "`n")
}

function ConvertTo-OpenPathMachineClientConfigVmInternet {
    # { blocked, allowedUntil } as stored locally, or $null when the server sends nothing.
    # An invalid value is kept as blocked without permission. Valid dates become ISO UTC
    # text: PowerShell 7 reads them as DateTime, Windows PowerShell 5.1 as strings.
    param([AllowNull()][object]$VmInternet = $null)

    if ($null -eq $VmInternet) {
        return $null
    }
    if (-not $VmInternet.PSObject.Properties['blocked'] -or $VmInternet.blocked -isnot [bool]) {
        return [pscustomobject][ordered]@{ blocked = $true; allowedUntil = $null }
    }

    $until = $null
    if ($VmInternet.PSObject.Properties['allowedUntil']) {
        $until = $VmInternet.allowedUntil
    }
    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    if ($until -is [string] -and $until -match '^\d{4}-\d{2}-\d{2}T[\d:.]+(Z|[+-]\d{2}:?\d{2})$') {
        $parsed = [DateTimeOffset]::MinValue
        if ([DateTimeOffset]::TryParse($until, $culture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
            $until = $parsed
        }
    }
    if ($until -is [DateTime]) {
        if ($until.Kind -eq [DateTimeKind]::Unspecified) {
            $until = [DateTime]::SpecifyKind($until, [DateTimeKind]::Utc)
        }
        $until = [DateTimeOffset]$until
    }
    if ($until -is [DateTimeOffset]) {
        $until = $until.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", $culture)
    }
    elseif ($until -isnot [string]) {
        $until = $null
    }

    return [pscustomobject][ordered]@{ blocked = [bool]$VmInternet.blocked; allowedUntil = $until }
}

function Get-OpenPathMachineClientConfigBrandingValue {
    <#
    .SYNOPSIS
    Reads one named property from a branding object or dictionary, preserving the difference between missing and null.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Branding = $null,
        [Parameter(Mandatory = $true)][string]$Name
    )

    $result = [pscustomobject]@{ HasValue = $false; Value = $null }
    if ($null -eq $Branding) {
        return $result
    }
    if ($Branding -is [System.Collections.IDictionary]) {
        if ($Branding.Contains($Name)) {
            $result.HasValue = $true
            $result.Value = $Branding[$Name]
        }
        return $result
    }
    if ($Branding -is [string] -or $Branding -is [System.ValueType] -or $Branding -is [System.Array]) {
        return $result
    }
    if ($Branding.PSObject) {
        $property = $Branding.PSObject.Properties[$Name]
        if ($null -ne $property) {
            $result.HasValue = $true
            $result.Value = $property.Value
        }
    }
    return $result
}

function Sync-OpenPathMachineClientConfig {
    <#
    .SYNOPSIS
    Fetches machine client config from the API and updates the local config when captive portal domains, classroom apps or the virtual machine Internet setting have changed.
    .DESCRIPTION
    Requires both apiUrl and a machine token in the whitelist URL. When the remote captivePortalDomains list
    or classroom appControl differs from the locally persisted value, the local config is updated on disk.
    classroomAppControl is filtered locally; a missing appControl removes the property. vmInternet is stored as
    { blocked, allowedUntil } (ISO UTC text); a successful response without it removes the property, and
    an API error keeps the last one so an expiry still applies offline. branding.name is cleaned and stored
    as brandName when a successful response carries it and removed when it is null, empty or non-textual;
    branding.iconPath is cleaned with the same root-relative rules and stored as brandIconPath, and removed
    when it is null, empty or not a valid root-relative path; a response without branding or without that
    property keeps the stored value. requestToken is
    opaque text that only a successful response changes: it is stored when new and removed when the
    response carries no usable one. Silently skips on
    network or API errors to avoid blocking the update cycle. Returns Config (the possibly updated config) and
    DecommissionCommandId (the server's decommission directive, or $null; only a positive 200 response
    carries one, so a 401/403, a timeout or a portal page never yields it).
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][PSCustomObject]$Config)

    $apiUrl = ''
    if ($Config.PSObject.Properties['apiUrl']) {
        $apiUrl = ([string]$Config.apiUrl).Trim().TrimEnd('/')
    }

    $whitelistUrl = ''
    if ($Config.PSObject.Properties['whitelistUrl']) {
        $whitelistUrl = [string]$Config.whitelistUrl
    }
    $machineToken = Get-OpenPathMachineTokenFromWhitelistUrl -WhitelistUrl $whitelistUrl

    $decommissionCommandId = $null
    $currentRequestToken = if ($Config.PSObject.Properties['requestToken']) { [string]$Config.requestToken } else { '' }
    $incomingRequestToken = ''
    $brandNameChanged = $false
    $incomingBrandName = ''
    $brandIconPathChanged = $false
    $incomingBrandIconPath = ''

    if (-not $apiUrl -or -not $machineToken) {
        return [pscustomobject]@{ Config = $Config; DecommissionCommandId = $null }
    }

    try {
        $headers = @{ Authorization = "Bearer $machineToken" }
        # PowerShell 5.1 waits forever without a timeout: a stalled connection would hang the
        # update cycle while it holds the cycle lock, so the PC would ignore classroom changes.
        $response = Invoke-RestMethod `
            -Uri "$apiUrl/api/machines/client-config" `
            -Method Get `
            -Headers $headers `
            -TimeoutSec 15 `
            -ErrorAction Stop

        if (-not $response -or ($response.PSObject.Properties['success'] -and -not [bool]$response.success)) {
            return [pscustomobject]@{ Config = $Config; DecommissionCommandId = $null }
        }

        $decommissionCommandId = Get-OpenPathDecommissionDirective -Response $response

        $responseDomains = @()
        if ($response.PSObject.Properties['captivePortalDomains']) {
            $responseDomains = $response.captivePortalDomains
        }

        $configDomains = @()
        if ($Config.PSObject.Properties['captivePortalDomains']) {
            $configDomains = $Config.captivePortalDomains
        }

        $incomingDomains = Normalize-OpenPathMachineClientConfigDomains -Domains $responseDomains
        $currentDomains = Normalize-OpenPathMachineClientConfigDomains -Domains $configDomains
        $domainsChanged = ($incomingDomains -join "`n") -ne ($currentDomains -join "`n")

        $responseHasAppControl = $null -ne $response.PSObject.Properties['appControl'] -and $null -ne $response.appControl
        $incomingAppControl = $null
        if ($responseHasAppControl) {
            if (-not (Get-Command -Name Select-OpenPathApprovableClassroomApplications -ErrorAction SilentlyContinue)) {
                $catalogPath = Join-Path $PSScriptRoot 'internal\AppControl.Catalog.ps1'
                if (Test-Path -LiteralPath $catalogPath -PathType Leaf) {
                    . $catalogPath
                }
            }
            $rawApplications = @()
            if ($response.appControl.PSObject.Properties['approvedApplications'] -and
                $null -ne $response.appControl.approvedApplications) {
                $rawApplications = @($response.appControl.approvedApplications)
            }
            $filteredApplications = @()
            if (Get-Command -Name Select-OpenPathApprovableClassroomApplications -ErrorAction SilentlyContinue) {
                $filteredApplications = @(Select-OpenPathApprovableClassroomApplications -Applications $rawApplications)
            }
            else {
                $filteredApplications = @($rawApplications)
            }
            $normalizedApplications = @(
                $filteredApplications | ForEach-Object {
                    [pscustomobject][ordered]@{
                        publisherName = [string]$_.publisherName
                        productName = [string]$_.productName
                    }
                }
            )
            $incomingAppControl = [pscustomobject][ordered]@{
                available = $true
                approvedApplications = @($normalizedApplications)
            }
        }

        $currentAppControl = if ($Config.PSObject.Properties['classroomAppControl']) { $Config.classroomAppControl } else { $null }
        $currentAppControlSignature = ConvertTo-OpenPathMachineClientConfigAppControlSignature -AppControl $currentAppControl
        $incomingAppControlSignature = ConvertTo-OpenPathMachineClientConfigAppControlSignature -AppControl $incomingAppControl
        $appControlChanged = if ($responseHasAppControl) {
            -not $Config.PSObject.Properties['classroomAppControl'] -or
                $currentAppControlSignature -ne $incomingAppControlSignature
        }
        else {
            [bool]$Config.PSObject.Properties['classroomAppControl']
        }

        $incomingVmInternet = $null
        if ($response.PSObject.Properties['vmInternet']) {
            $incomingVmInternet = ConvertTo-OpenPathMachineClientConfigVmInternet -VmInternet $response.vmInternet
        }
        $currentVmInternet = $null
        if ($Config.PSObject.Properties['vmInternet']) {
            $currentVmInternet = ConvertTo-OpenPathMachineClientConfigVmInternet -VmInternet $Config.vmInternet
        }
        $vmInternetChanged = if ($null -eq $incomingVmInternet) {
            [bool]$Config.PSObject.Properties['vmInternet']
        }
        else {
            $null -eq $currentVmInternet -or
                $currentVmInternet.blocked -ne $incomingVmInternet.blocked -or
                [string]$currentVmInternet.allowedUntil -cne [string]$incomingVmInternet.allowedUntil
        }

        # Only a confirmed answer may change requestToken: one without a usable token means the
        # server no longer accepts the stored one. A portal page or any other body keeps it.
        $requestTokenChanged = $false
        if ($response.PSObject.Properties['success'] -and $response.success -is [bool] -and $response.success) {
            if ($response.PSObject.Properties['requestToken'] -and $response.requestToken -is [string] -and
                -not [string]::IsNullOrWhiteSpace($response.requestToken)) {
                $incomingRequestToken = [string]$response.requestToken
                $requestTokenChanged = $incomingRequestToken -cne $currentRequestToken
            }
            else {
                $requestTokenChanged = $null -ne $Config.PSObject.Properties['requestToken']
            }

            if ($response.PSObject.Properties['branding']) {
                $brandingValue = $response.branding
                $brandNameProperty = Get-OpenPathMachineClientConfigBrandingValue -Branding $brandingValue -Name 'name'
                if ($brandNameProperty.HasValue) {
                    $candidateBrandName = ConvertTo-OpenPathBrandName -Name $brandNameProperty.Value
                    if ($candidateBrandName) {
                        $currentBrandName = if ($Config.PSObject.Properties['brandName']) { [string]$Config.brandName } else { '' }
                        if ($currentBrandName -cne $candidateBrandName) {
                            $brandNameChanged = $true
                            $incomingBrandName = $candidateBrandName
                        }
                    }
                    elseif ($Config.PSObject.Properties['brandName']) {
                        $brandNameChanged = $true
                        $incomingBrandName = ''
                    }
                }
                $brandIconProperty = Get-OpenPathMachineClientConfigBrandingValue -Branding $brandingValue -Name 'iconPath'
                if ($brandIconProperty.HasValue) {
                    $candidateBrandIconPath = ConvertTo-OpenPathBrandIconPath -Path $brandIconProperty.Value
                    if ($candidateBrandIconPath) {
                        $currentBrandIconPath = if ($Config.PSObject.Properties['brandIconPath']) { [string]$Config.brandIconPath } else { '' }
                        if ($currentBrandIconPath -cne $candidateBrandIconPath) {
                            $brandIconPathChanged = $true
                            $incomingBrandIconPath = $candidateBrandIconPath
                        }
                    }
                    elseif ($Config.PSObject.Properties['brandIconPath']) {
                        $brandIconPathChanged = $true
                        $incomingBrandIconPath = ''
                    }
                }
            }
        }

        if (-not $domainsChanged -and -not $appControlChanged -and -not $vmInternetChanged -and
            -not $requestTokenChanged -and -not $brandNameChanged -and -not $brandIconPathChanged) {
            return [pscustomobject]@{ Config = $Config; DecommissionCommandId = $decommissionCommandId }
        }

        if ($domainsChanged) {
            if ($Config.PSObject.Properties['captivePortalDomains']) {
                $Config.captivePortalDomains = @($incomingDomains)
            }
            else {
                $Config | Add-Member -MemberType NoteProperty -Name 'captivePortalDomains' -Value @($incomingDomains) -Force
            }
        }

        if ($appControlChanged) {
            if ($responseHasAppControl) {
                if ($Config.PSObject.Properties['classroomAppControl']) {
                    $Config.classroomAppControl = $incomingAppControl
                }
                else {
                    $Config | Add-Member -MemberType NoteProperty -Name 'classroomAppControl' -Value $incomingAppControl -Force
                }
            }
            elseif ($Config.PSObject.Properties['classroomAppControl']) {
                $Config.PSObject.Properties.Remove('classroomAppControl')
            }
        }

        if ($vmInternetChanged) {
            if ($null -eq $incomingVmInternet) {
                $Config.PSObject.Properties.Remove('vmInternet')
            }
            else {
                $Config | Add-Member -MemberType NoteProperty -Name 'vmInternet' -Value $incomingVmInternet -Force
            }
        }

        if ($requestTokenChanged) {
            if (-not $incomingRequestToken) {
                $Config.PSObject.Properties.Remove('requestToken')
            }
            elseif ($Config.PSObject.Properties['requestToken']) {
                $Config.requestToken = $incomingRequestToken
            }
            else {
                $Config | Add-Member -MemberType NoteProperty -Name 'requestToken' -Value $incomingRequestToken -Force
            }
        }

        if ($brandNameChanged) {
            if (-not $incomingBrandName) {
                $Config.PSObject.Properties.Remove('brandName')
            }
            elseif ($Config.PSObject.Properties['brandName']) {
                $Config.brandName = $incomingBrandName
            }
            else {
                $Config | Add-Member -MemberType NoteProperty -Name 'brandName' -Value $incomingBrandName -Force
            }
        }

        if ($brandIconPathChanged) {
            if (-not $incomingBrandIconPath) {
                $Config.PSObject.Properties.Remove('brandIconPath')
            }
            elseif ($Config.PSObject.Properties['brandIconPath']) {
                $Config.brandIconPath = $incomingBrandIconPath
            }
            else {
                $Config | Add-Member -MemberType NoteProperty -Name 'brandIconPath' -Value $incomingBrandIconPath -Force
            }
        }

        Set-OpenPathConfig -Config $Config | Out-Null
        if ($vmInternetChanged) {
            $summary = if ($null -eq $incomingVmInternet) { 'removed' } else { "blocked=$($incomingVmInternet.blocked) allowedUntil=$($incomingVmInternet.allowedUntil)" }
            Write-OpenPathLog "Machine client config synchronized: vmInternet $summary"
        }
        if ($requestTokenChanged) {
            $change = if ($incomingRequestToken) { 'updated' } else { 'removed' }
            Write-OpenPathLog "Machine client config synchronized: requestToken $change"
        }
        if ($brandNameChanged) {
            $change = if ($incomingBrandName) { 'updated' } else { 'removed' }
            Write-OpenPathLog "Machine client config synchronized: brandName $change"
        }
        if ($brandIconPathChanged) {
            $change = if ($incomingBrandIconPath) { 'updated' } else { 'removed' }
            Write-OpenPathLog "Machine client config synchronized: brandIconPath $change"
        }
        if ($domainsChanged) {
            Write-OpenPathLog "Machine client config synchronized: captivePortalDomains=$(@($incomingDomains).Count)"
        }
        if ($appControlChanged) {
            $count = if ($incomingAppControl) { @($incomingAppControl.approvedApplications).Count } else { 0 }
            Write-OpenPathLog "Machine client config synchronized: classroomAppControl approvedApplications=$count"
        }
    }
    catch {
        # A save failure can quote what it was writing.
        $failure = [string]$_
        foreach ($secret in @($machineToken, $currentRequestToken, $incomingRequestToken)) {
            if ($secret) { $failure = $failure.Replace($secret, '[redacted]') }
        }
        Write-OpenPathLog "Machine client config sync skipped: $failure" -Level WARN
    }

    return [pscustomobject]@{ Config = $Config; DecommissionCommandId = $decommissionCommandId }
}

function Invoke-OpenPathCaptivePortalImmediateReconcile {
    <#
    .SYNOPSIS
    Probes the current captive portal state and immediately updates the local observation record.
    #>
    [CmdletBinding()]
    param([PSCustomObject]$Config = $null)

    try {
        $state = Test-OpenPathCaptivePortalState -TimeoutSec 3
        if ($state -eq 'Authenticated') {
            Update-OpenPathCaptivePortalObservation -DetectedState Authenticated | Out-Null
            Disable-OpenPathCaptivePortalMode -Config $Config | Out-Null
            return 'Authenticated'
        }

        Update-OpenPathCaptivePortalObservation -DetectedState $state | Out-Null
        return [string]$state
    }
    catch {
        Write-OpenPathLog "Startup captive portal reconcile failed: $_" -Level WARN
        return 'Error'
    }
}

function Invoke-OpenPathStartupLocalReconcile {
    <#
    .SYNOPSIS
    Reconciles local state at update startup using the cached whitelist, respecting captive portal mode and the skip-restore flag.
    .DESCRIPTION
    Returns early when no cached whitelist exists or the whitelist marks the agent as disabled.
    When captive portal mode is active, performs an immediate portal reconcile instead of restoring
    protected mode. When SkipProtectedModeRestore is set, returns without touching the firewall
    or protected-mode configuration; this is used by SSE-triggered update cycles to avoid redundant
    firewall reconfiguration before the whitelist download.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$WhitelistPath,
        [PSCustomObject]$Config = $null,
        [switch]$SkipProtectedModeRestore
    )

    if (-not (Test-Path $WhitelistPath -ErrorAction SilentlyContinue)) {
        return 'NoCachedWhitelist'
    }

    $cachedSections = Get-OpenPathWhitelistSectionsFromFile -Path $WhitelistPath
    if ($cachedSections.IsDisabled) {
        return 'Disabled'
    }

    if (Test-OpenPathCaptivePortalModeActive) {
        return (Invoke-OpenPathCaptivePortalImmediateReconcile -Config $Config)
    }

    if ($SkipProtectedModeRestore) {
        return 'ProtectedModeRestoreSkipped'
    }

    $policyState = Get-OpenPathEndpointPolicyState -WhitelistSections $cachedSections -PortalModeActive:$false
    $eligibility = Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $policyState -Transition Reconcile
    if (-not [bool]$eligibility.Allowed) {
        Write-OpenPathLog "Startup local reconcile: protected-mode restore suppressed by endpoint policy (reason=$($eligibility.Reason))" -Level WARN
        return 'ProtectedModeSuppressed'
    }

    Restore-OpenPathProtectedMode -Config $Config -PolicyState $policyState | Out-Null
    return 'ProtectedModeRestored'
}

function Invoke-OpenPathRuntimeDependencyQueueApply {
    <#
    .SYNOPSIS
    Processes the runtime dependency queue and updates the Acrylic hosts file from the current whitelist.
    .DESCRIPTION
    With openpathd as the engine there is nothing to do: the service is the only
    consumer of the queue and the only one that seals the overlay.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$WhitelistPath,

        [switch]$PassThru
    )

    $result = [ordered]@{
        Changed = $false
        Processed = 0
        Rejected = 0
        QueueProcessedMs = 0
        OverlayWriteMs = 0
        AcrylicHostUpdateMs = 0
        AcrylicHostWritten = $false
        AcrylicHostsChanged = $false
        ClassroomDisabled = $false
    }

    $runtimeDependencyQueueSections = Get-OpenPathWhitelistSectionsFromFile -Path $WhitelistPath
    if ($runtimeDependencyQueueSections.IsDisabled) {
        # A disabled classroom is open: nothing to apply, the queue stays pending.
        $result['ClassroomDisabled'] = $true
        if ($PassThru) { return [PSCustomObject]$result }
        return $false
    }

    if ((Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') {
        if ($PassThru) { return [PSCustomObject]$result }
        return $false
    }

    $queueStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $runtimeDependencyQueueResult = Invoke-OpenPathRuntimeDependencyQueue `
        -WhitelistedDomains $runtimeDependencyQueueSections.Whitelist `
        -BlockedSubdomains $runtimeDependencyQueueSections.BlockedSubdomains `
        -ExplicitDomains $runtimeDependencyQueueSections.ExplicitWhitelist
    $queueStopwatch.Stop()

    $result['Changed'] = [bool]$runtimeDependencyQueueResult.Changed
    $result['Processed'] = [int]$runtimeDependencyQueueResult.Processed
    $result['Rejected'] = [int]$runtimeDependencyQueueResult.Rejected
    $result['QueueProcessedMs'] = [int]$queueStopwatch.ElapsedMilliseconds
    if ($runtimeDependencyQueueResult.PSObject.Properties['OverlayWriteMs']) {
        $result['OverlayWriteMs'] = [int]$runtimeDependencyQueueResult.OverlayWriteMs
    }

    if ($runtimeDependencyQueueResult.Processed -gt 0 -or $runtimeDependencyQueueResult.Rejected -gt 0) {
        Write-OpenPathLog "Runtime dependency queue processed: processed=$($runtimeDependencyQueueResult.Processed) rejected=$($runtimeDependencyQueueResult.Rejected)"
    }

    $acrylicStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $acrylicHostsPath = ''
    $acrylicHostsBefore = ''
    $acrylicPath = Get-AcrylicPath
    if ($acrylicPath) {
        $acrylicHostsPath = Join-Path $acrylicPath 'AcrylicHosts.txt'
        if (Test-Path $acrylicHostsPath -ErrorAction SilentlyContinue) {
            try {
                $acrylicHostsBefore = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($acrylicHostsPath))
            }
            catch {
                $acrylicHostsBefore = ''
            }
        }
    }
    $acrylicHostWritten = [bool](Update-AcrylicHost -WhitelistedDomains $runtimeDependencyQueueSections.Whitelist -BlockedSubdomains $runtimeDependencyQueueSections.BlockedSubdomains)
    $acrylicStopwatch.Stop()
    $result['AcrylicHostUpdateMs'] = [int]$acrylicStopwatch.ElapsedMilliseconds
    $result['AcrylicHostWritten'] = $acrylicHostWritten

    $acrylicHostsAfter = ''
    if ($acrylicHostWritten -and $acrylicHostsPath -and (Test-Path $acrylicHostsPath -ErrorAction SilentlyContinue)) {
        try {
            $acrylicHostsAfter = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes($acrylicHostsPath))
        }
        catch {
            $acrylicHostsAfter = ''
        }
    }
    $result['AcrylicHostsChanged'] = [bool]($acrylicHostWritten -and ($acrylicHostsAfter -ne $acrylicHostsBefore))

    if ($PassThru) { return [PSCustomObject]$result }
    return [bool]$runtimeDependencyQueueResult.Changed
}

function Wait-OpenPathAgentServiceRuntimeDependencies {
    <#
    .SYNOPSIS
    Asks openpathd to apply the queue and waits until it has sealed what was queued
    at the start. Returns Confirmed, Reason and AppliedGeneration.
    .DESCRIPTION
    Takes no lock: the service needs the writers lock to seal. Only the files of the
    start count, because students can write to the queue and keep it busy.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,

        [AllowEmptyCollection()][string[]]$QueueFiles = @(),

        [int]$TimeoutMs = 10000
    )

    $result = [ordered]@{ Confirmed = $false; Reason = ''; AppliedGeneration = 0 }
    if ($null -eq (Get-OpenPathAgentServiceState -OpenPathRoot $OpenPathRoot)) {
        $result['Reason'] = 'openpathd is not running'
        return [PSCustomObject]$result
    }

    $null = Send-OpenPathAgentServiceReload
    $overlayPath = Join-Path $OpenPathRoot 'data\runtime-dependency-overlay.json'
    $targetGeneration = $null
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        # One failed read does not end the wait: the service replaces the file while it runs.
        $state = Get-OpenPathAgentServiceState -OpenPathRoot $OpenPathRoot
        if ($state) { $result['AppliedGeneration'] = [long]$state.appliedOverlayGeneration }

        # The service writes the overlay before it removes the requests.
        if ($state -and $null -eq $targetGeneration -and @($QueueFiles | Where-Object { [System.IO.File]::Exists($_) }).Count -eq 0) {
            $overlay = Get-OpenPathRuntimeDependencyOverlayState -Path $overlayPath
            if ($overlay.Exists -or -not [System.IO.File]::Exists($overlayPath)) {
                $targetGeneration = [long]$overlay.Generation
            }
        }
        if ($state -and $null -ne $targetGeneration -and $result['AppliedGeneration'] -ge $targetGeneration) {
            $result['Confirmed'] = $true
            return [PSCustomObject]$result
        }

        if ($stopwatch.ElapsedMilliseconds -ge $TimeoutMs) {
            $result['Reason'] = if ($state) { "openpathd did not apply them within $TimeoutMs ms" } else { 'openpathd is not running' }
            return [PSCustomObject]$result
        }
        Start-Sleep -Milliseconds 50
    }
}

function Invoke-OpenPathRuntimeDependencyFastApply {
    <#
    .SYNOPSIS
    Acquires the update mutex and applies only the runtime dependency queue without a full whitelist download.
    .DESCRIPTION
    Intended for rapid in-session runtime dependency propagation triggered by the native host.
    Skips the whitelist download and post-download processing steps. Restarts the Acrylic service
    only when the queue produced changes. With openpathd as the engine it only waits for the
    service to apply the queue.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = (Resolve-OpenPathWindowsRoot),

        [string]$WriteMutexName = 'Global\OpenPathAcrylicWriteLock',

        [int]$LockWaitTimeoutSeconds = 20,

        [string]$WorkerStatePath = '',

        [int]$ServiceWaitTimeoutMs = 10000,

        [switch]$PassThru
    )

    $OpenPathRoot = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
    Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $OpenPathRoot

    $updateWorkerBusyStage = {
        param([string]$Stage)
        if ([string]::IsNullOrWhiteSpace($WorkerStatePath)) { return }
        if (Get-Command -Name 'Set-OpenPathRuntimeDependencyWorkerBusyState' -ErrorAction SilentlyContinue) {
            Set-OpenPathRuntimeDependencyWorkerBusyState -StatePath $WorkerStatePath -Stage $Stage | Out-Null
        }
    }

    $mutex = $null
    $lockAcquired = $false
    $lockBusy = $false
    $exitCode = 0
    $whitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
    $metrics = [ordered]@{
        mode = 'runtime-dependency-fast-apply'
        detectedQueueFiles = 0
        queueProcessedMs = 0
        queueProcessed = 0
        queueRejected = 0
        overlayWriteMs = 0
        acrylicHostUpdateMs = 0
        acrylicHostsChanged = $false
        acrylicReloadMs = 0
        dnsFlushMs = 0
        dnsFlushOk = $false
        appliedGeneration = 0
        mirrorSynced = $false
        mirrorSyncMs = 0
        changed = $false
    }

    $buildFastApplyResult = {
        param([int]$Code)

        if ($PassThru) {
            return [PSCustomObject]@{
                ExitCode = [int]$Code
                LockBusy = [bool]$lockBusy
                Metrics = [PSCustomObject]$metrics
            }
        }
        return [int]$Code
    }

    # Hot path: the mirror only changes when the whitelist or config inputs change.
    # Rebuilding it on every dependency batch cost ~5 s of the 2A baseline
    # (08:14:39 "fast apply" -> 08:14:44 "detected 6 queue file(s)").
    $syncNativeHostMirror = {
        $mirrorSyncStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $mirrorSynced = [bool](Sync-FirefoxNativeHostMirrorIfChanged -OpenPathRoot $OpenPathRoot -WhitelistPath $whitelistPath)
        $mirrorSyncStopwatch.Stop()
        $metrics['mirrorSynced'] = [bool]$mirrorSynced
        $metrics['mirrorSyncMs'] = [int]$mirrorSyncStopwatch.ElapsedMilliseconds
        if ($mirrorSynced) {
            Write-OpenPathLog "Runtime dependency fast apply synced the Firefox native host mirror (ms=$($mirrorSyncStopwatch.ElapsedMilliseconds))"
        }
    }

    try {
        if ((Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') {
            if (-not (Test-Path $whitelistPath -ErrorAction SilentlyContinue)) {
                Write-OpenPathLog "Runtime dependency fast apply skipped because local whitelist is missing" -Level WARN
                return (& $buildFastApplyResult 1)
            }
            & $syncNativeHostMirror
            # openpathd applies nothing while the classroom is open.
            if ((Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath).IsDisabled) {
                return (& $buildFastApplyResult 0)
            }

            $queuePath = Join-Path $OpenPathRoot 'data\runtime-dependency-queue'
            $queueFiles = @()
            if ([System.IO.Directory]::Exists($queuePath)) {
                $queueFiles = @([System.IO.Directory]::GetFiles($queuePath, '*.json'))
            }
            $metrics['detectedQueueFiles'] = $queueFiles.Count
            $wait = Wait-OpenPathAgentServiceRuntimeDependencies -OpenPathRoot $OpenPathRoot -QueueFiles $queueFiles -TimeoutMs $ServiceWaitTimeoutMs
            $metrics['appliedGeneration'] = [int]$wait.AppliedGeneration
            if (-not $wait.Confirmed) {
                Write-OpenPathLog "Runtime dependency fast apply: $($wait.Reason); dependencies remain pending" -Level WARN
                return (& $buildFastApplyResult 1)
            }
            Write-OpenPathLog "Runtime dependency fast apply confirmed by openpathd: queueFiles=$($queueFiles.Count) appliedGeneration=$($wait.AppliedGeneration)"
            return (& $buildFastApplyResult 0)
        }

        $mutex = [System.Threading.Mutex]::new($false, $WriteMutexName)
        try {
            $lockAcquired = $mutex.WaitOne(0)
            if (-not $lockAcquired -and $LockWaitTimeoutSeconds -gt 0) {
                # Phase 7 P2: the update cycle holds its exclusion lock for the
                # whole cycle, but only takes the Acrylic writers lock around the
                # short shared-write scopes, so this wait is bounded by those.
                # The worker's retry loop is the escalation path; it warns after
                # 30 s of continuous contention instead of every attempt here.
                $lockWaitTimeoutMs = [Math]::Max(0, $LockWaitTimeoutSeconds * 1000)
                $lockWaitStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                $lockAcquired = $mutex.WaitOne($lockWaitTimeoutMs)
                $lockWaitStopwatch.Stop()
                if ($lockAcquired) {
                    Write-OpenPathLog "Runtime dependency fast apply waited $($lockWaitStopwatch.ElapsedMilliseconds) ms for the Acrylic writers lock"
                }
            }
        }
        catch [System.Threading.AbandonedMutexException] {
            $lockAcquired = $true
            Write-OpenPathLog "OpenPath Acrylic writers lock was abandoned by a previous process - continuing runtime dependency fast apply" -Level WARN
        }

        if (-not $lockAcquired) {
            $lockBusy = $true
            Write-OpenPathLog "Another OpenPath writer is already running - skipping runtime dependency fast apply" -Level WARN
            return (& $buildFastApplyResult 1)
        }

        Write-OpenPathLog "=== Starting runtime dependency fast apply ==="
        if (-not (Test-Path $whitelistPath -ErrorAction SilentlyContinue)) {
            Write-OpenPathLog "Runtime dependency fast apply skipped because local whitelist is missing" -Level WARN
            return (& $buildFastApplyResult 1)
        }

        # The capability-storage helper is promoted into this session as a bare
        # scriptblock whose internal Join- helper is unavailable here, so build
        # the documented overlay path from the install root directly.
        $overlayPath = Join-Path $OpenPathRoot 'data\runtime-dependency-overlay.json'
        $overlayUnappliedBefore = $true
        if (Test-Path $overlayPath -ErrorAction SilentlyContinue) {
            try {
                $overlayRaw = [System.IO.File]::ReadAllText($overlayPath)
                $generationMatch = [regex]::Match($overlayRaw, '"generation"\s*:\s*(\d+)')
                $appliedMatch = [regex]::Match($overlayRaw, '"appliedGeneration"\s*:\s*(\d+)')
                $generationBefore = if ($generationMatch.Success) { [int]$generationMatch.Groups[1].Value } else { 0 }
                $appliedBefore = if ($appliedMatch.Success) { [int]$appliedMatch.Groups[1].Value } else { 0 }
                $overlayUnappliedBefore = ($appliedBefore -lt $generationBefore)
            }
            catch {
                Write-OpenPathLog "Runtime dependency fast apply could not read the overlay state: $_" -Level WARN
            }
        }

        & $syncNativeHostMirror

        $queuePath = Join-Path $OpenPathRoot 'data\runtime-dependency-queue'
        $maxDrainIterations = 3
        $drainIterations = 0
        $pendingQueueFiles = @()
        if ([System.IO.Directory]::Exists($queuePath)) {
            $metrics['detectedQueueFiles'] = @([System.IO.Directory]::GetFiles($queuePath, '*.json')).Count
        }
        if ([int]$metrics['detectedQueueFiles'] -gt 0) {
            Write-OpenPathLog "Runtime dependency fast apply detected $($metrics['detectedQueueFiles']) queue file(s)"
        }
        # Debounce: triggers that arrive together (page fan-out) should land their
        # queue files before the first scan, so a burst is applied in one overlay
        # write and one Acrylic reload instead of one reload per batch. Kept inside
        # the worker's total debounce budget (worker 100 ms + 150 ms here <= 300 ms).
        [System.Threading.Thread]::Sleep(150)
        do {
            $drainIterations += 1
            & $updateWorkerBusyStage("iteration-$drainIterations")
            $iterationStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $queueResult = Invoke-OpenPathRuntimeDependencyQueueApply -WhitelistPath $whitelistPath -PassThru
            $metrics['queueProcessedMs'] = [int]$metrics['queueProcessedMs'] + [int]$queueResult.QueueProcessedMs
            $metrics['queueProcessed'] = [int]$metrics['queueProcessed'] + [int]$queueResult.Processed
            $metrics['queueRejected'] = [int]$metrics['queueRejected'] + [int]$queueResult.Rejected
            $metrics['overlayWriteMs'] = [int]$metrics['overlayWriteMs'] + [int]$queueResult.OverlayWriteMs
            $metrics['acrylicHostUpdateMs'] = [int]$metrics['acrylicHostUpdateMs'] + [int]$queueResult.AcrylicHostUpdateMs
            $metrics['acrylicHostsChanged'] = [bool]$queueResult.AcrylicHostsChanged
            $metrics['changed'] = [bool]($metrics['changed'] -or [bool]$queueResult.Changed)

            if (-not $queueResult.AcrylicHostWritten) {
                if (-not ($queueResult.PSObject.Properties['ClassroomDisabled'] -and [bool]$queueResult.ClassroomDisabled)) {
                    Write-OpenPathLog "Runtime dependency fast apply could not write the Acrylic hosts file; dependencies remain pending" -Level WARN
                }
                break
            }
            if ($queueResult.AcrylicHostsChanged -or $overlayUnappliedBefore) {
                # Phase 8f F4: the restart, the DNS flush and the
                # appliedGeneration stamp run inside the global Acrylic restart
                # lock. Another process cannot restart Acrylic between this
                # worker's reload and its stamp, so a `ready` published from
                # this generation can only be invalidated by a real content
                # change (logged as reason=content-changed). On a bounded wait
                # timeout the scope leaves the action unrun: dependencies stay
                # pending for the next cycle instead of restarting in parallel.
                $reloadScope = Invoke-OpenPathAcrylicRestartLockScope -Stage 'runtime-dependency-fast-apply' -Action {
                    & $updateWorkerBusyStage('acrylic-reload')
                    $reloadStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                    # Phase 8g G1: the fast apply just wrote the hosts file, so
                    # the restart skips its redundant pre-lock read/hash and
                    # decides once inside the lock.
                    # Refused during an engine switch: nothing is stamped then.
                    $acrylicReloaded = [bool](Restart-OpenPathDnsEngine -ContentChanged:([bool]$queueResult.AcrylicHostsChanged))
                    $reloadStopwatch.Stop()
                    $metrics['acrylicReloadMs'] = [int]$metrics['acrylicReloadMs'] + [int]$reloadStopwatch.ElapsedMilliseconds

                    if (-not $acrylicReloaded) {
                        return $false
                    }

                    # A successful reload alone does not prove that a brand-new OS-level
                    # lookup resolves: the Windows DNS client keeps its own negative
                    # answers (NODATA/9501). Flush before stamping the applied generation
                    # so `ready` implies a fresh system lookup already succeeds.
                    & $updateWorkerBusyStage('dns-flush')
                    $dnsFlushStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
                    $dnsFlushOk = [bool](Clear-OpenPathDnsClientCache)
                    $dnsFlushStopwatch.Stop()
                    $metrics['dnsFlushMs'] = [int]$metrics['dnsFlushMs'] + [int]$dnsFlushStopwatch.ElapsedMilliseconds
                    $metrics['dnsFlushOk'] = [bool]$dnsFlushOk
                    if ($dnsFlushOk) {
                        Write-OpenPathLog "Runtime dependency fast apply flushed the Windows DNS client cache (ms=$($dnsFlushStopwatch.ElapsedMilliseconds))"
                    }
                    else {
                        Write-OpenPathLog "Runtime dependency fast apply could not flush the Windows DNS client cache" -Level WARN
                    }

                    # Only a successful reload proves the new overlay content is operative;
                    # the native host waits for this marker before reporting `ready`.
                    # Stamping at the end of every iteration is what lets the entries of
                    # this iteration become ready even when later batches are pending.
                    & $updateWorkerBusyStage('generation-stamp')
                    Set-OpenPathRuntimeDependencyOverlayApplied | Out-Null
                    $appliedGeneration = 0
                    try {
                        $overlayRawAfter = [System.IO.File]::ReadAllText($overlayPath)
                        $appliedMatchAfter = [regex]::Match($overlayRawAfter, '"appliedGeneration"\s*:\s*(\d+)')
                        if ($appliedMatchAfter.Success) { $appliedGeneration = [int]$appliedMatchAfter.Groups[1].Value }
                    }
                    catch {
                        $appliedGeneration = 0
                    }
                    $metrics['appliedGeneration'] = [int]$appliedGeneration
                    Write-OpenPathLog "Runtime dependency fast apply overlay generation stamped: appliedGeneration=$appliedGeneration"
                    return $true
                }

                if (-not $reloadScope.Acquired) {
                    Write-OpenPathLog "Runtime dependency fast apply could not take the Acrylic restart lock; dependencies remain pending" -Level WARN
                    break
                }
                if (-not [bool]$reloadScope.Result) {
                    Write-OpenPathLog "Runtime dependency fast apply could not confirm the Acrylic reload; dependencies remain pending" -Level WARN
                    break
                }
            }
            elseif ((Get-OpenPathDnsEngineState).Phase -ne 'switching') {
                # The effective Acrylic content did not change and was already applied:
                # mark the current overlay generation without paying another restart.
                Set-OpenPathRuntimeDependencyOverlayApplied | Out-Null
            }

            $iterationStopwatch.Stop()
            Write-OpenPathLog "Runtime dependency fast apply iteration $drainIterations staged ready in $($iterationStopwatch.ElapsedMilliseconds) ms"

            $overlayUnappliedBefore = $false
            # Queue files written while this run was applying would otherwise be
            # dropped (the scheduled task ignores re-triggers while it runs), so
            # drain whatever arrived during the window before completing.
            [System.Threading.Thread]::Sleep(150)
            $pendingQueueFiles = @()
            if ([System.IO.Directory]::Exists($queuePath)) {
                $pendingQueueFiles = @([System.IO.Directory]::GetFiles($queuePath, '*.json'))
            }
        } while ($pendingQueueFiles.Count -gt 0 -and $drainIterations -lt $maxDrainIterations)

        Write-OpenPathLog ("Runtime dependency fast apply metrics: processed={0} rejected={1} changed={2} acrylicHostsChanged={3} iterations={4} queueProcessedMs={5} overlayWriteMs={6} acrylicHostUpdateMs={7} acrylicReloadMs={8} detectedQueueFiles={9} dnsFlushMs={10} dnsFlushOk={11} appliedGeneration={12} mirrorSynced={13} mirrorSyncMs={14}" -f `
                $metrics['queueProcessed'], `
                $metrics['queueRejected'], `
                $metrics['changed'], `
                $metrics['acrylicHostsChanged'], `
                $drainIterations, `
                $metrics['queueProcessedMs'], `
                $metrics['overlayWriteMs'], `
                $metrics['acrylicHostUpdateMs'], `
                $metrics['acrylicReloadMs'], `
                $metrics['detectedQueueFiles'], `
                $metrics['dnsFlushMs'], `
                $metrics['dnsFlushOk'], `
                $metrics['appliedGeneration'], `
                $metrics['mirrorSynced'], `
                $metrics['mirrorSyncMs'])
        Write-OpenPathLog "=== Runtime dependency fast apply completed ==="
    }
    catch {
        Write-UpdateCatchLog "Runtime dependency fast apply failed: $_" -Level ERROR
        $exitCode = 1
    }
    finally {
        if ($lockAcquired -and $mutex) {
            try {
                $mutex.ReleaseMutex()
            }
            catch [System.ApplicationException] {
                # Ignore if mutex ownership was not held at release time
            }
        }

        if ($mutex) {
            $mutex.Dispose()
        }
    }

    return (& $buildFastApplyResult $exitCode)
}

function Invoke-OpenPathUpdateWritersLockScope {
    <#
    .SYNOPSIS
    Runs an action while holding the global Acrylic writers lock.
    .DESCRIPTION
    Phase 7 P2: the update cycle holds Global\OpenPathUpdateLock for exclusion,
    but the runtime dependency fast apply must not wait for the whole cycle.
    Every writer of the shared Acrylic state (AcrylicHosts.txt, the INI and the
    runtime dependency overlay/whitelist inputs) runs inside this short scope;
    two writers can never overlap, while the long network/reconcile work of the
    cycle stays outside it.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Action,

        [string]$MutexName = 'Global\OpenPathAcrylicWriteLock',

        [int]$TimeoutSeconds = 60,

        [string]$Stage = ''
    )

    $lockHandle = $null
    try {
        $lockWaitMs = [Math]::Max(0, $TimeoutSeconds * 1000)
        $lockHandle = Enter-OpenPathEndpointLock -Lock AcrylicWrite -Name $MutexName -TimeoutMilliseconds $lockWaitMs
        if (-not $lockHandle.Acquired) {
            if ($lockHandle.BusyReason -eq 'open_failed' -and $lockHandle.Error) {
                throw $lockHandle.Error
            }
            throw "Timed out waiting up to $TimeoutSeconds seconds for the OpenPath Acrylic writers lock"
        }

        $scopeStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
        $scopeResult = & $Action
        $scopeStopwatch.Stop()
        if ($Stage) {
            Write-OpenPathLog "OpenPath update writers scope=$Stage ms=$($scopeStopwatch.ElapsedMilliseconds)"
        }
        return $scopeResult
    }
    finally {
        Exit-OpenPathEndpointLock -Handle $lockHandle
    }
}

function Invoke-OpenPathNativeHostPostCycleEnsure {
    <#
    .SYNOPSIS
    Phase 8c T2: refreshes the compiled native host off the whitelist critical path.
    .DESCRIPTION
    Only periodic cycles (TriggerSource Update) reach this, and it must be
    called after the cycle released Global\OpenPathUpdateLock: a slow ensure
    (compile plus ping retries, ~70 s) can then never delay an SSE approval
    waiting on the update lock. SSE cycles never call the ensure at all. The
    ensure itself is guarded by its own non-blocking mutex (in
    Browser.FirefoxNativeHost.psm1), so it cannot overlap the self-update
    retries either. The stage line is logged with lock=released to keep the
    per-stage accounting in the guest log.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Update', 'SSE')][string]$TriggerSource = 'Update',

        [AllowNull()][object]$Config = $null,

        # Test seam: replaces the real ensure call.
        [scriptblock]$EnsureInvoker = $null
    )

    if ($TriggerSource -ne 'Update') { return $false }
    $ensureCommand = Get-Command -Name 'Invoke-OpenPathFirefoxNativeHostCompiledEnsure' -ErrorAction SilentlyContinue
    if (-not $ensureCommand -and -not $EnsureInvoker) { return $false }

    $ensureStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ($EnsureInvoker) { & $EnsureInvoker | Out-Null }
        else { Invoke-OpenPathFirefoxNativeHostCompiledEnsure -Config $Config | Out-Null }
    }
    catch {
        Write-OpenPathLog "Compiled native host ensure after the update cycle failed: $_" -Level WARN
    }
    $ensureStopwatch.Stop()
    Write-OpenPathLog "OpenPath update stage=native-host ms=$($ensureStopwatch.ElapsedMilliseconds) lock=released"
    return $true
}

function Invoke-OpenPathUpdateAppGraceTrigger {
    <#
    .SYNOPSIS
    Starts OpenPath-AppGrace after a classroom reconcile that hardened the
    AppControl state or returned to free with a non-empty grace ledger.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$ReconcileResult = $null,
        [Parameter(Mandatory = $true)][string]$OpenPathRoot
    )

    if ($null -eq $ReconcileResult) { return $false }
    if ($ReconcileResult.PSObject.Properties['Applied'] -and -not [bool]$ReconcileResult.Applied) { return $false }
    $hardened = [bool]($ReconcileResult.PSObject.Properties['Hardened'] -and [bool]$ReconcileResult.Hardened)
    $desiredState = if ($ReconcileResult.PSObject.Properties['DesiredState']) { [string]$ReconcileResult.DesiredState } else { '' }
    $hasLedger = $false
    if (Get-Command -Name 'Test-OpenPathAppGraceLedgerNonEmpty' -ErrorAction SilentlyContinue) {
        try { $hasLedger = [bool](Test-OpenPathAppGraceLedgerNonEmpty -OpenPathRoot $OpenPathRoot) } catch { $hasLedger = $false }
    }
    if (-not ($hardened -or ($desiredState -eq 'free' -and $hasLedger))) {
        return $false
    }
    $taskName = 'OpenPath-AppGrace'
    if (-not (Get-Command -Name 'Start-ScheduledTask' -ErrorAction SilentlyContinue)) {
        Write-OpenPathLog 'Classroom app grace task could not be started: Start-ScheduledTask is unavailable' -Level WARN
        return $false
    }
    try {
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop
        return $true
    }
    catch {
        Write-OpenPathLog "Classroom app grace task could not be started: $_" -Level WARN
        return $false
    }
}

function Invoke-OpenPathTrayPostCycleEnsure {
    <#
    .SYNOPSIS
    Compiles/refreshes the classroom tray after the native host ensure and
    outside the update cycle lock. A tray failure never blocks the cycle.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Update', 'SSE')][string]$TriggerSource = 'Update',
        [AllowNull()][object]$Config = $null,
        # Test seam: replaces the real tray ensure call.
        [scriptblock]$EnsureInvoker = $null
    )

    if ($TriggerSource -ne 'Update') { return $false }
    $ensureCommand = Get-Command -Name 'Invoke-OpenPathTrayEnsure' -ErrorAction SilentlyContinue
    if (-not $ensureCommand -and -not $EnsureInvoker) { return $false }

    $savedConfig = $null
    try {
        if (Get-Command -Name 'Get-OpenPathConfig' -ErrorAction SilentlyContinue) {
            $savedConfig = Get-OpenPathConfig
        }
    }
    catch {
        $savedConfig = $null
    }
    if ($null -eq $savedConfig) {
        Write-OpenPathLog "OpenPath tray ensure skipped: saved configuration could not be read" -Level WARN
        return $false
    }
    $brandName = Get-OpenPathBrandName -Config $savedConfig
    $brandIconPath = Get-OpenPathBrandIconPath -Config $savedConfig
    $apiUrl = ''
    if ($savedConfig -is [System.Collections.IDictionary]) {
        if ($savedConfig.Contains('apiUrl')) { $apiUrl = ([string]$savedConfig['apiUrl']).Trim().TrimEnd('/') }
    }
    elseif ($savedConfig.PSObject.Properties['apiUrl'] -and $null -ne $savedConfig.apiUrl) {
        $apiUrl = ([string]$savedConfig.apiUrl).Trim().TrimEnd('/')
    }

    $ensureStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        if ($EnsureInvoker) { & $EnsureInvoker $brandName $brandIconPath | Out-Null }
        else { Invoke-OpenPathTrayEnsure -OpenPathRoot (Resolve-OpenPathWindowsRoot) -CompilerPath '' -BrandName $brandName -BrandIconPath $brandIconPath -ApiUrl $apiUrl | Out-Null }
    }
    catch {
        Write-OpenPathLog "OpenPath tray ensure after the update cycle failed: $_" -Level WARN
    }
    $ensureStopwatch.Stop()
    Write-OpenPathLog "OpenPath update stage=tray ms=$($ensureStopwatch.ElapsedMilliseconds) lock=released"
    return $true
}

function Invoke-OpenPathDnsEnginePostCycleEnsure {
    <#
    .SYNOPSIS
    Puts the machine on the release DNS engine after a periodic cycle, once
    Global\OpenPathUpdateLock is free. Never changes the cycle outcome.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$TriggerSource,

        [AllowNull()]
        [object]$Config
    )

    if ($TriggerSource -ne 'Update') {
        return $false
    }
    if (-not (Get-Command -Name 'Invoke-OpenPathDnsEngineEnsure' -ErrorAction SilentlyContinue)) {
        return $false
    }

    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $outcome = Invoke-OpenPathDnsEngineEnsure -Config $Config
        $stopwatch.Stop()
        Write-OpenPathLog "OpenPath update stage=dns-engine ms=$($stopwatch.ElapsedMilliseconds) lock=released status=$($outcome.Status) engine=$($outcome.Engine) reason=$($outcome.ReasonCode)"
        return $true
    }
    catch {
        Write-OpenPathLog "DNS engine step after the update cycle failed: $_" -Level WARN
        return $false
    }
}

function Invoke-OpenPathUpdateVmInternetStage {
    # Applies the virtual machine Internet setting right after the configuration and the
    # policy changed. Runs under the UpdateCycle lock; never fails the cycle.
    param(
        [AllowNull()][object]$Config,
        [Parameter(Mandatory = $true)][string]$OpenPathRoot
    )

    if (-not (Get-Command -Name Sync-OpenPathVmInternetState -ErrorAction SilentlyContinue)) {
        return
    }

    try {
        # Captive portal mode counts as protected; only a disabled classroom or an open
        # failure mode allows the virtual machines.
        $policyState = Get-OpenPathCurrentEndpointPolicyState -OpenPathRoot $OpenPathRoot
        $protectionActive = -not [bool]$policyState.IsDisabled -and -not [bool]$policyState.FailureModeOpenActive
        $null = Sync-OpenPathVmInternetState -Config $Config -ProtectionActive $protectionActive
    }
    catch {
        Write-OpenPathLog "Virtual machine Internet step failed during update cycle: $_" -Level WARN
    }
}

function Invoke-OpenPathUpdateCycle {
    <#
    .SYNOPSIS
    Runs a complete OpenPath update cycle: startup reconcile, whitelist download, and policy apply.
    .DESCRIPTION
    Acquires the update mutex, synchronizes machine client config, performs startup local reconcile,
    downloads the whitelist, and dispatches to the appropriate apply or failure handler. Rolls back
    to the backup whitelist on unhandled errors and reports failure health. The TriggerSource parameter
    controls whether protected-mode restore is skipped before the download (SSE path).
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = (Resolve-OpenPathWindowsRoot),

        [string]$UpdateMutexName = 'Global\OpenPathUpdateLock',

        [int]$LockWaitTimeoutSeconds = 45,

        [ValidateSet('Update', 'SSE')]
        [string]$TriggerSource = 'Update'
    )

    $OpenPathRoot = Resolve-OpenPathWindowsRoot -OpenPathRoot $OpenPathRoot
    Initialize-OpenPathUpdateRuntimeSession -OpenPathRoot $OpenPathRoot
    . (Join-Path $OpenPathRoot 'lib\internal\Update.Script.Config.ps1')
    . (Join-Path $OpenPathRoot 'lib\internal\Update.Script.Apply.ps1')
    . (Join-Path $OpenPathRoot 'lib\internal\Update.Script.Rollback.ps1')

    $updateCycleLock = $null
    $shouldRunUpdate = $true
    $exitCode = 0
    $config = $null
    $whitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
    $backupPath = Join-Path $OpenPathRoot 'data\whitelist.backup.txt'
    $staleFailsafeStatePath = Get-OpenPathStaleFailsafeStatePath -OpenPathRoot $OpenPathRoot
    $downloadFailureStatePath = Join-Path $OpenPathRoot 'data\whitelist-download-failures.json'

    try {
        $updateCycleLock = Enter-OpenPathEndpointLock `
            -Lock UpdateCycle `
            -Name $UpdateMutexName `
            -TimeoutMilliseconds 0
        if ($updateCycleLock.BusyReason -eq 'open_failed') {
            throw $updateCycleLock.Error
        }
        if (-not $updateCycleLock.Acquired -and $LockWaitTimeoutSeconds -gt 0) {
            $lockWaitTimeoutMs = [Math]::Max(0, $LockWaitTimeoutSeconds * 1000)
            Write-OpenPathLog "Waiting up to $LockWaitTimeoutSeconds seconds for the existing OpenPath update to finish" -Level WARN
            $updateCycleLock = Enter-OpenPathEndpointLock `
                -Lock UpdateCycle `
                -Name $UpdateMutexName `
                -TimeoutMilliseconds $lockWaitTimeoutMs
            if ($updateCycleLock.BusyReason -eq 'open_failed') {
                throw $updateCycleLock.Error
            }
        }
        if ($updateCycleLock.Abandoned) {
            Write-OpenPathLog "OpenPath update lock was abandoned by a previous process - continuing" -Level WARN
        }

        if (-not $updateCycleLock.Acquired) {
            Write-OpenPathLog "Another OpenPath update is already running - skipping this cycle" -Level WARN
            $shouldRunUpdate = $false
        }

        if ($shouldRunUpdate) {
            Write-OpenPathLog "=== Starting openpath update ==="
            # Phase 7 P2: per-stage breakdown so the cost each phase adds to the
            # cycle (and whether it runs under the exclusion lock) is measurable
            # from the guest log: `OpenPath update stage=<name> ms=<n> lock=cycle`.
            $updateStages = [ordered]@{}
            $updateStageStopwatch = [System.Diagnostics.Stopwatch]::StartNew()
            $writeUpdateStage = {
                param([string]$Name)
                $updateStageStopwatch.Stop()
                $updateStages[$Name] = [int]$updateStageStopwatch.ElapsedMilliseconds
                Write-OpenPathLog "OpenPath update stage=$Name ms=$($updateStageStopwatch.ElapsedMilliseconds) lock=cycle"
                $updateStageStopwatch.Restart()
            }

            $offlineHelperPath = Join-Path $OpenPathRoot 'lib\install\Installer.Offline.ps1'
            if (Test-Path $offlineHelperPath) {
                . $offlineHelperPath
                try {
                    $pendingEnrollmentOutcome = (Invoke-OpenPathPendingEnrollmentRetry -OpenPathRoot $OpenPathRoot).Outcome
                    if ($pendingEnrollmentOutcome -eq 'REGISTERED') {
                        Write-OpenPathLog 'Pending enrollment resolved during this cycle; continuing with refreshed config'
                    }
                }
                catch {
                    Write-OpenPathLog "Pending enrollment retry could not run: $_" -Level WARN
                }
            }
            & $writeUpdateStage 'enrollment'

            $config = Get-OpenPathConfig
            $clientConfigResult = Sync-OpenPathMachineClientConfig -Config $config
            $config = $clientConfigResult.Config
            & $writeUpdateStage 'config-sync'
            if ($clientConfigResult.DecommissionCommandId) {
                $decommissionOutcome = ''
                try {
                    $decommissionOutcome = Invoke-OpenPathDecommissionRequest `
                        -Config $config `
                        -CommandId ([string]$clientConfigResult.DecommissionCommandId) `
                        -OpenPathRoot $OpenPathRoot
                }
                catch {
                    $decommissionOutcome = 'error'
                    Write-OpenPathLog "Decommission request could not be staged: $($_.Exception.Message)" -Level ERROR
                }
                Write-OpenPathLog "Decommission directive outcome: $decommissionOutcome"
                if ($decommissionOutcome -in @('scheduled', 'in-progress')) {
                    # A fresh runner starts within a minute and a running attempt freezes the
                    # agent; applying a whitelist now would only fight it. Between attempts
                    # ('already-scheduled', e.g. after a rollback to the protected state) the
                    # agent keeps its normal cycles. A cycle that races an attempt starting is
                    # stopped by the attempt's freeze before the network is touched.
                    return 0
                }
            }
            $portalActiveState = Write-OpenPathUpdatePortalActiveState `
                -OpenPathRoot $OpenPathRoot `
                -TriggerSource $TriggerSource
            & $writeUpdateStage 'portal-state'
            $updateSettings = Get-OpenPathUpdatePolicySettings -Config $config
            $null = Invoke-OpenPathStartupLocalReconcile `
                -WhitelistPath $whitelistPath `
                -Config $config `
                -SkipProtectedModeRestore:($TriggerSource -eq 'SSE')
            & $writeUpdateStage 'reconcile'
            # Phase 8c T2: the compiled-host ensure moved out of the locked
            # section (see Invoke-OpenPathNativeHostPostCycleEnsure below). It
            # used to run here, inside Global\OpenPathUpdateLock and before the
            # download; with a host whose ping retries (compile + 20 s + 45 s,
            # ~70 s) an SSE approval waited 45 s on the lock and skipped its
            # cycle.
            $null = Backup-OpenPathWhitelistState `
                -WhitelistPath $whitelistPath `
                -BackupPath $backupPath `
                -EnableCheckpointRollback $updateSettings.EnableCheckpointRollback `
                -MaxCheckpoints $updateSettings.MaxCheckpoints
            & $writeUpdateStage 'backup'

            $downloadResult = Get-OpenPathWhitelistDownloadResult -Config $config
            & $writeUpdateStage 'download'

            if ($downloadResult.DownloadFailed) {
                $downloadErrorText = ''
                if ($downloadResult.PSObject.Properties['ErrorText']) {
                    $downloadErrorText = [string]$downloadResult.ErrorText
                }
                $null = Handle-OpenPathDownloadFailure `
                    -Config $config `
                    -WhitelistPath $whitelistPath `
                    -StaleFailsafeStatePath $staleFailsafeStatePath `
                    -StaleWhitelistMaxAgeHours $updateSettings.StaleWhitelistMaxAgeHours `
                    -EnableStaleFailsafe $updateSettings.EnableStaleFailsafe `
                    -StaleFailsafeMinConsecutiveFailures $updateSettings.StaleFailsafeMinConsecutiveFailures `
                    -DownloadFailureStatePath $downloadFailureStatePath `
                    -DownloadErrorText $downloadErrorText `
                    -HealthActionSuffix $portalActiveState.HealthAction
            }
            elseif ($downloadResult.Whitelist.PSObject.Properties['NotModified'] -and $downloadResult.Whitelist.NotModified) {
                $null = Handle-OpenPathNotModified `
                    -Config $config `
                    -WhitelistPath $whitelistPath `
                    -StaleFailsafeStatePath $staleFailsafeStatePath `
                    -DownloadFailureStatePath $downloadFailureStatePath `
                    -HealthActionSuffix $portalActiveState.HealthAction
            }
            elseif ($downloadResult.Whitelist.IsDisabled) {
                $null = Handle-OpenPathDisabledWhitelist `
                    -Config $config `
                    -WhitelistPath $whitelistPath `
                    -StaleFailsafeStatePath $staleFailsafeStatePath `
                    -DownloadFailureStatePath $downloadFailureStatePath `
                    -HealthActionSuffix $portalActiveState.HealthAction
            }
            else {
                $null = Handle-OpenPathWhitelistApply `
                    -Config $config `
                    -Whitelist $downloadResult.Whitelist `
                    -WhitelistPath $whitelistPath `
                    -StaleFailsafeStatePath $staleFailsafeStatePath `
                    -DownloadFailureStatePath $downloadFailureStatePath `
                    -HealthActionSuffix $portalActiveState.HealthAction
            }
            & $writeUpdateStage 'apply'
            $reconcileResult = $null
            if (Get-Command -Name Invoke-OpenPathClassroomAppControlReconcile -ErrorAction SilentlyContinue) {
                try {
                    $reconcileResult = Invoke-OpenPathClassroomAppControlReconcile `
                        -Config $config `
                        -WhitelistPath $whitelistPath `
                        -StaleFailsafeStatePath $staleFailsafeStatePath `
                        -OpenPathRoot $OpenPathRoot
                }
                catch {
                    Write-OpenPathLog "Classroom AppControl reconcile failed during update cycle: $_" -Level WARN
                }
            }
            if ($null -ne $reconcileResult -and (Get-Command -Name Invoke-OpenPathUpdateAppGraceTrigger -ErrorAction SilentlyContinue)) {
                try {
                    $null = Invoke-OpenPathUpdateAppGraceTrigger -ReconcileResult $reconcileResult -OpenPathRoot $OpenPathRoot
                }
                catch {
                    Write-OpenPathLog "Classroom app grace trigger failed during update cycle: $_" -Level WARN
                }
            }
            & $writeUpdateStage 'appcontrol'
            Invoke-OpenPathUpdateVmInternetStage -Config $config -OpenPathRoot $OpenPathRoot
            & $writeUpdateStage 'vm-internet'
            Write-OpenPathLog ("OpenPath update stages totalMs={0} enrollment={1} config-sync={2} portal-state={3} reconcile={4} backup={5} download={6} apply={7} appcontrol={8} vm-internet={9}" -f `
                    (@($updateStages.Values) | Measure-Object -Sum).Sum, `
                    $updateStages['enrollment'], `
                    $updateStages['config-sync'], `
                    $updateStages['portal-state'], `
                    $updateStages['reconcile'], `
                    $updateStages['backup'], `
                    $updateStages['download'], `
                    $updateStages['apply'], `
                    $updateStages['appcontrol'], `
                    $updateStages['vm-internet'])
        }
    }
    catch {
        Write-UpdateCatchLog "Update failed: $_" -Level ERROR
        # The download already cached the server ETag. Keeping it after a failed
        # apply would turn every later cycle into a 304 on the old local state
        # (for example a classroom stuck open after it was re-enabled), so force
        # a full download next cycle.
        $cachedEtagPath = Join-Path $OpenPathRoot 'data\whitelist.etag'
        try {
            if (Test-Path -LiteralPath $cachedEtagPath -ErrorAction SilentlyContinue) {
                Remove-Item -LiteralPath $cachedEtagPath -Force -ErrorAction Stop
            }
        }
        catch {
            Write-UpdateCatchLog "Could not clear the cached whitelist ETag after a failed update: $_" -Level WARN
        }
        $rollbackResult = Invoke-OpenPathUpdateRollback `
            -Config $config `
            -WhitelistPath $whitelistPath `
            -BackupPath $backupPath `
            -StaleFailsafeStatePath $staleFailsafeStatePath
        $null = Send-OpenPathUpdateFailureHealth `
            -RollbackSucceeded $rollbackResult.RollbackSucceeded `
            -RollbackMethod $rollbackResult.RollbackMethod

        $exitCode = 1
    }
    finally {
        Exit-OpenPathEndpointLock -Handle $updateCycleLock
    }

    # Phase 8c T2: periodic cycles refresh the compiled host here, after apply
    # and after Global\OpenPathUpdateLock was released; SSE cycles skip it.
    if ($shouldRunUpdate) {
        Invoke-OpenPathNativeHostPostCycleEnsure -TriggerSource $TriggerSource -Config $config | Out-Null
        Invoke-OpenPathTrayPostCycleEnsure -TriggerSource $TriggerSource -Config $config | Out-Null
        # Changes the DNS engine, so only on top of a cycle that succeeded.
        if ($exitCode -eq 0) {
            Invoke-OpenPathDnsEnginePostCycleEnsure -TriggerSource $TriggerSource -Config $config | Out-Null
        }
    }

    return [int]$exitCode
}

function Write-OpenPathUpdatePortalActiveState {
    <#
    .SYNOPSIS
    Records a JSON state file when an update cycle starts while captive portal mode is active.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = (Resolve-OpenPathWindowsRoot),

        [ValidateSet('Update', 'SSE')]
        [string]$TriggerSource = 'Update'
    )

    $result = [ordered]@{
        Active = $false
        HealthAction = ''
    }

    $classroomStateUnknown = $false
    try {
        $whitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
        if (Test-Path -LiteralPath $whitelistPath -PathType Leaf -ErrorAction SilentlyContinue) {
            $classroomSections = Get-OpenPathWhitelistSectionsFromFile -Path $whitelistPath
            $classroomStateUnknown = [bool](
                $classroomSections -and
                $classroomSections.PSObject.Properties['ReadSucceeded'] -and
                -not [bool]$classroomSections.ReadSucceeded
            )
        }
    }
    catch {
        $classroomStateUnknown = $true
    }

    if ($classroomStateUnknown) {
        Write-OpenPathLog 'OpenPath update observed an unknown classroom whitelist state after read retries (reasonCode=classroom_state_unknown); keeping fail-closed enforcement' -Level WARN
        $result['HealthAction'] = 'classroom_state_unknown'
    }

    try {
        if (-not (Test-OpenPathCaptivePortalModeActive -SkipExpiredRestore)) {
            return [PSCustomObject]$result
        }

        $marker = Get-OpenPathCaptivePortalMarker
        $statePath = Join-Path $OpenPathRoot 'data\update-portal-active-state.json'
        $state = if ($marker -and $marker.PSObject.Properties['state']) { [string]$marker.state } else { 'Unknown' }
        $since = if ($marker -and $marker.PSObject.Properties['since']) { [string]$marker.since } else { '' }
        $healthAction = if ($TriggerSource -eq 'SSE') { 'sse_update_while_portal_active' } else { 'update_while_portal_active' }
        if ($classroomStateUnknown) {
            $healthAction = "$healthAction; classroom_state_unknown"
        }

        $dir = Split-Path $statePath -Parent
        if (-not (Test-Path $dir -ErrorAction SilentlyContinue)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }

        @{
            active = $true
            triggerSource = $TriggerSource
            state = $state
            since = $since
            observedAt = (Get-Date).ToString('o')
            healthAction = $healthAction
        } | ConvertTo-Json -Depth 8 | Set-Content -Path $statePath -Encoding UTF8 -Force

        Write-OpenPathLog "OpenPath $TriggerSource update observed while captive portal mode is active (state=$state)" -Level WARN

        $result['Active'] = $true
        $result['HealthAction'] = $healthAction
    }
    catch {
        Write-OpenPathLog "Failed to record update portal-active state: $_" -Level WARN
    }

    return [PSCustomObject]$result
}

function Clear-StaleFailsafeState {
    <#
    .SYNOPSIS
    Removes the stale fail-safe marker file when it exists.
    .DESCRIPTION
    openpathd stays in the fail-safe until it reloads without the file, so the removal
    is confirmed with it here, for every caller.
    #>
    [CmdletBinding()]
    param(
        [string]$StaleFailsafeStatePath = (Get-OpenPathStaleFailsafeStatePath)
    )

    if (Test-Path $StaleFailsafeStatePath) {
        Remove-Item $StaleFailsafeStatePath -Force -ErrorAction SilentlyContinue
        if (Test-Path $StaleFailsafeStatePath) {
            Write-OpenPathLog "Could not remove the stale fail-safe marker" -Level WARN
            return
        }
        Write-OpenPathLog "Cleared stale fail-safe marker"
        if ((Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') {
            $null = Invoke-OpenPathAgentServicePolicyReload -InputName 'stale-failsafe-state.json'
        }
    }
}

function Enter-StaleWhitelistFailsafe {
    <#
    .SYNOPSIS
    Activates stale-whitelist fail-safe mode by persisting a state marker and narrowing DNS to control domains.
    .DESCRIPTION
    Derives control domains from the config whitelist and API URLs. Writes a fail-safe state file with
    the entry timestamp and whitelist age so downstream logic can detect and exit the fail-safe state,
    then hands those domains to the DNS engine. openpathd enters the mode because the file exists, so
    the file comes first and is written atomically.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [PSCustomObject]$Config,

        [Parameter(Mandatory = $true)]
        [double]$WhitelistAgeHours,

        [string]$StaleFailsafeStatePath = (Get-OpenPathStaleFailsafeStatePath)
    )

    $policyState = Get-OpenPathCurrentEndpointPolicyState
    $eligibility = Resolve-OpenPathProtectedModeRestoreEligibility -PolicyState $policyState -Transition Reconcile
    if (-not [bool]$eligibility.Allowed) {
        Write-OpenPathLog "Stale-whitelist fail-safe suppressed by endpoint policy (reason=$($eligibility.Reason))" -Level WARN
        return
    }

    $controlDomains = @(Get-OpenPathStaleFailsafeControlDomains -Config $Config)

    Write-OpenPathLog "Entering stale-whitelist fail-safe mode (age=$WhitelistAgeHours h)" -Level WARN
    Write-OpenPathAtomicJsonFile -Path $StaleFailsafeStatePath -Depth 8 -Data @{
        enteredAt = (Get-Date -Format 'o')
        whitelistAgeHours = [Math]::Round($WhitelistAgeHours, 2)
        controlDomains = $controlDomains
    }
    Update-OpenPathDnsPolicy -WhitelistedDomains $controlDomains -BlockedSubdomains @()
    Restore-OpenPathProtectedMode -Config $Config -PolicyState $policyState | Out-Null

    if ((Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd' -and
        -not (Wait-OpenPathAgentServicePolicy -InputName 'stale-failsafe-state.json' -TimeoutMs 0).Confirmed) {
        Write-OpenPathLog "openpathd has not confirmed the stale fail-safe yet" -Level WARN
        return
    }
    Write-OpenPathLog "Stale fail-safe active. Control domains: $($controlDomains -join ', ')" -Level WARN
}

function Restore-OpenPathCheckpoint {
    <#
    .SYNOPSIS
    Restores the latest whitelist checkpoint and clears the stale fail-safe marker on success.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config,

        [string]$WhitelistPath = 'C:\OpenPath\data\whitelist.txt',

        [string]$StaleFailsafeStatePath = (Get-OpenPathStaleFailsafeStatePath)
    )

    $restoreResult = Restore-OpenPathLatestCheckpoint -Config $Config -WhitelistPath $WhitelistPath
    if (-not $restoreResult.Success) {
        if ($restoreResult.Error) {
            Write-OpenPathLog $restoreResult.Error -Level WARN
        }
        else {
            Write-OpenPathLog 'Checkpoint rollback failed for unknown reason' -Level WARN
        }
        return $false
    }

    if (-not $Config) {
        return
    }

    try {
        Clear-StaleFailsafeState -StaleFailsafeStatePath $StaleFailsafeStatePath
        Write-OpenPathLog "Checkpoint rollback applied from $($restoreResult.CheckpointPath)" -Level WARN
        return $true
    }
    catch {
        Write-OpenPathLog "Checkpoint rollback failed: $_" -Level WARN
        return $false
    }
}

function Write-UpdateCatchLog {
    <#
    .SYNOPSIS
    Writes a log message using the shared logger when available, or falls back to host output streams.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'INFO'
    )

    if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
        Write-OpenPathLog -Message $Message -Level $Level
        return
    }

    $fallbackEntry = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') [$Level] [Update-OpenPath.ps1] [PID:$PID] $Message"
    switch ($Level) {
        'ERROR' { Write-Error $fallbackEntry -ErrorAction Continue }
        'WARN' { Write-Warning $fallbackEntry }
        default { Write-Information $fallbackEntry -InformationAction Continue }
    }
}

function Get-OpenPathNativeHostMirrorSyncStatePath {
    # returns the small state file that records which whitelist/config fingerprint the native host mirror was last synced from
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        $OpenPathRoot = Resolve-OpenPathWindowsRoot
    }
    return (Join-Path $OpenPathRoot 'data\native-host-mirror-sync.json')
}

function Get-OpenPathFileStateFingerprint {
    # cheap change detector for an input file: write time + length, empty when the file is absent
    [CmdletBinding()]
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -ErrorAction SilentlyContinue)) { return '' }
    try {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        return ('{0}|{1}' -f $item.LastWriteTimeUtc.Ticks, $item.Length)
    }
    catch {
        return ''
    }
}

function Update-OpenPathNativeHostMirrorSyncState {
    # records the current whitelist/config fingerprint as synced; best-effort
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = '',
        [string]$WhitelistPath = ''
    )

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        $OpenPathRoot = Resolve-OpenPathWindowsRoot
    }
    if ([string]::IsNullOrWhiteSpace($WhitelistPath)) {
        $WhitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
    }

    try {
        $statePath = Get-OpenPathNativeHostMirrorSyncStatePath -OpenPathRoot $OpenPathRoot
        $directory = Split-Path $statePath -Parent
        if ($directory -and -not (Test-Path -LiteralPath $directory -ErrorAction SilentlyContinue)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        $fingerprint = ('{0}|{1}' -f (Get-OpenPathFileStateFingerprint -Path $WhitelistPath), (Get-OpenPathFileStateFingerprint -Path (Join-Path $OpenPathRoot 'data\config.json')))
        Set-Content -LiteralPath $statePath -Value $fingerprint -Encoding ASCII -Force
    }
    catch {
        Write-UpdateCatchLog "Failed to record native host mirror sync state: $_" -Level WARN
    }
}

function Sync-FirefoxNativeHostMirrorIfChanged {
    <#
    .SYNOPSIS
    Syncs the Firefox native host mirror only when the whitelist or config inputs changed since the last sync.
    .DESCRIPTION
    The runtime dependency hot path must not rebuild the mirror on every batch: the
    Phase 2A baseline spent ~5 s there before even looking at the queue. When the
    fingerprint of data\whitelist.txt and data\config.json matches the last recorded
    sync, the mirrored state is already current and the sync is skipped.
    #>
    [CmdletBinding()]
    param(
        [string]$OpenPathRoot = '',
        [string]$WhitelistPath = ''
    )

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        $OpenPathRoot = Resolve-OpenPathWindowsRoot
    }
    if ([string]::IsNullOrWhiteSpace($WhitelistPath)) {
        $WhitelistPath = Join-Path $OpenPathRoot 'data\whitelist.txt'
    }
    if (-not (Test-Path -LiteralPath $WhitelistPath -ErrorAction SilentlyContinue)) {
        return $false
    }

    $statePath = Get-OpenPathNativeHostMirrorSyncStatePath -OpenPathRoot $OpenPathRoot
    $fingerprint = ('{0}|{1}' -f (Get-OpenPathFileStateFingerprint -Path $WhitelistPath), (Get-OpenPathFileStateFingerprint -Path (Join-Path $OpenPathRoot 'data\config.json')))

    $previous = ''
    if (Test-Path -LiteralPath $statePath -ErrorAction SilentlyContinue) {
        try {
            $previous = ([string](Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop)).Trim()
        }
        catch {
            $previous = ''
        }
    }
    if ($previous -and $previous -eq $fingerprint) {
        return $false
    }

    try {
        $config = Get-OpenPathConfig
        Sync-OpenPathFirefoxNativeHostState -Config $config -WhitelistPath $WhitelistPath | Out-Null
        Set-Content -LiteralPath $statePath -Value $fingerprint -Encoding ASCII -Force
        return $true
    }
    catch {
        Write-UpdateCatchLog "Firefox native host mirror sync failed: $_" -Level WARN
        return $false
    }
}

function Sync-FirefoxNativeHostMirror {
    <#
    .SYNOPSIS
    Synchronizes the Firefox native host whitelist mirror, suppressing errors to avoid blocking the update cycle.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config,

        [string]$WhitelistPath = 'C:\OpenPath\data\whitelist.txt',

        [switch]$ClearWhitelist
    )

    try {
        Sync-OpenPathFirefoxNativeHostState -Config $Config -WhitelistPath $WhitelistPath -ClearWhitelist:$ClearWhitelist | Out-Null
        if (-not $ClearWhitelist) {
            # Record the synced input fingerprint so the runtime dependency hot path
            # can skip rebuilding the mirror until the whitelist/config changes.
            Update-OpenPathNativeHostMirrorSyncState -WhitelistPath $WhitelistPath
        }
    }
    catch {
        Write-OpenPathLog "Firefox native host mirror sync failed: $_" -Level WARN
    }
}

Export-ModuleMember -Function @(
    'Initialize-OpenPathUpdateRuntimeSession',
    'Invoke-OpenPathUpdateCycle',
    'Invoke-OpenPathUpdateAppGraceTrigger',
    'Invoke-OpenPathTrayPostCycleEnsure',
    'Clear-StaleFailsafeState',
    'Enter-StaleWhitelistFailsafe',
    'Restore-OpenPathCheckpoint',
    'Write-UpdateCatchLog',
    'Write-OpenPathUpdatePortalActiveState',
    'Invoke-OpenPathRuntimeDependencyQueueApply',
    'Invoke-OpenPathRuntimeDependencyFastApply',
    'Start-OpenPathRuntimeDependencyWorker',
    'Invoke-OpenPathRuntimeDependencyWorkerPrewarm',
    'Get-OpenPathRuntimeDependencyWorkerStatePath',
    'Set-OpenPathRuntimeDependencyWorkerBusyState',
    'Test-OpenPathRuntimeDependencyWorkerFresh',
    'Sync-FirefoxNativeHostMirror',
    'Sync-FirefoxNativeHostMirrorIfChanged',
    'Get-OpenPathNativeHostMirrorSyncStatePath',
    'Get-OpenPathFileStateFingerprint',
    'Update-OpenPathNativeHostMirrorSyncState'
)
