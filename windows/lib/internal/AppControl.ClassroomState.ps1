# AppControl classroom state: free/class marker and the effective-mode input.
# Leaf helper, dot-sourced by AppControl.psm1 and the posture leaf; pure
# read/write helpers with no profile or portal logic.

function Get-OpenPathAppControlClassroomStatePath {
    [CmdletBinding()]
    param([AllowNull()][string]$OpenPathRoot = '')

    $root = $OpenPathRoot
    if ([string]::IsNullOrWhiteSpace($root)) {
        if ($script:OpenPathRoot) {
            $root = [string]$script:OpenPathRoot
        }
        elseif (Get-Command -Name Resolve-OpenPathWindowsRoot -ErrorAction SilentlyContinue) {
            $root = Resolve-OpenPathWindowsRoot
        }
        else {
            $root = 'C:\OpenPath'
        }
    }
    $root = ([string]$root).TrimEnd('\', '/')
    return (Join-Path (Join-Path $root 'data') 'appcontrol-classroom-state.json')
}

function Set-OpenPathAppControlClassroomStateAcl {
    param([Parameter(Mandatory = $true)][string]$Path)

    $runningOnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if (-not $runningOnWindows) {
        return
    }
    try {
        $acl = Get-Acl -LiteralPath $Path -ErrorAction Stop
        $acl.SetSecurityDescriptorSddlForm('O:SYG:BAD:P(A;;FA;;;SY)(A;;FA;;;BA)')
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    catch {
        Write-OpenPathLog "Failed to restrict AppControl classroom state ACL: $_" -Level WARN
    }
}

function Read-OpenPathAppControlClassroomState {
    <#
    .SYNOPSIS
    Reads data\appcontrol-classroom-state.json, returning $null when absent or corrupt.
    #>
    [CmdletBinding()]
    param([AllowNull()][string]$OpenPathRoot = '')

    $path = Get-OpenPathAppControlClassroomStatePath -OpenPathRoot $OpenPathRoot
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $null
    }
    try {
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8 -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace([string]$raw)) {
            return $null
        }
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
        if ($null -eq $parsed -or -not $parsed.PSObject.Properties['DesiredState']) {
            return $null
        }
        $desiredState = [string]$parsed.DesiredState
        if ($desiredState -notin @('free', 'class')) {
            return $null
        }
        $listHash = if ($parsed.PSObject.Properties['ListHash']) { [string]$parsed.ListHash } else { '' }
        # PowerShell 7 parses ISO dates into DateTime; keep the exact ISO text on every host.
        $updatedAt = ''
        if ($parsed.PSObject.Properties['UpdatedAt']) {
            $updatedAt = if ($parsed.UpdatedAt -is [DateTime]) { ([DateTime]$parsed.UpdatedAt).ToUniversalTime().ToString('o') } else { [string]$parsed.UpdatedAt }
        }
        return [pscustomobject][ordered]@{
            DesiredState = $desiredState
            ListHash = $listHash
            UpdatedAt = $updatedAt
        }
    }
    catch {
        return $null
    }
}

function Write-OpenPathAppControlClassroomState {
    <#
    .SYNOPSIS
    Atomically writes the classroom free/class state file under data\.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][ValidateSet('free', 'class')][string]$DesiredState,
        [AllowNull()][AllowEmptyString()][string]$ListHash = '',
        [AllowNull()][AllowEmptyString()][string]$UpdatedAt = ''
    )

    $path = Get-OpenPathAppControlClassroomStatePath -OpenPathRoot $OpenPathRoot
    $dataDir = Split-Path -Path $path -Parent
    if ($dataDir -and -not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }
    $state = [pscustomobject][ordered]@{
        DesiredState = $DesiredState
        ListHash = [string]$ListHash
        UpdatedAt = if ([string]::IsNullOrEmpty([string]$UpdatedAt)) { [DateTime]::UtcNow.ToString('o') } else { [string]$UpdatedAt }
    }
    if (Get-Command -Name Write-OpenPathAtomicJsonFile -ErrorAction SilentlyContinue) {
        Write-OpenPathAtomicJsonFile -Path $path -Data $state -Depth 10
    }
    else {
        $json = $state | ConvertTo-Json -Depth 10
        $temporary = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
        try {
            [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
            Move-Item -LiteralPath $temporary -Destination $path -Force -ErrorAction Stop
        }
        finally {
            Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
        }
    }
    Set-OpenPathAppControlClassroomStateAcl -Path $path
}

function Resolve-OpenPathClassroomDesiredState {
    <#
    .SYNOPSIS
    Resolves free only from #DESACTIVADO and a non-stale fail-safe; never from the portal or DNS failure mode.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$WhitelistSections = $null,
        [bool]$StaleFailsafeActive = $false
    )

    $isDisabled = $false
    if ($null -ne $WhitelistSections) {
        if ($WhitelistSections -is [System.Collections.IDictionary]) {
            if ($WhitelistSections.Contains('IsDisabled')) {
                $isDisabled = [bool]$WhitelistSections['IsDisabled']
            }
        }
        elseif ($WhitelistSections.PSObject.Properties['IsDisabled']) {
            $isDisabled = [bool]$WhitelistSections.IsDisabled
        }
    }
    if ($isDisabled -and -not $StaleFailsafeActive) {
        return 'free'
    }
    return 'class'
}

function Restore-OpenPathAppControlClassroomState {
    <#
    .SYNOPSIS
    Restores data\appcontrol-classroom-state.json to a previous snapshot (or removes it when none existed).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [AllowNull()][object]$PreviousState = $null
    )

    if ($null -eq $PreviousState) {
        $path = Get-OpenPathAppControlClassroomStatePath -OpenPathRoot $OpenPathRoot
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
        return
    }
    Write-OpenPathAppControlClassroomState `
        -OpenPathRoot $OpenPathRoot `
        -DesiredState ([string]$PreviousState.DesiredState) `
        -ListHash ([string]$PreviousState.ListHash) `
        -UpdatedAt ([string]$PreviousState.UpdatedAt)
}

function Write-OpenPathStudentAppControlState {
    <#
    .SYNOPSIS
    Writes the student-readable app-control.json state under <root>\student\.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][object]$Intent
    )

    $path = if (Get-Command -Name Get-OpenPathCapabilityStoragePath -ErrorAction SilentlyContinue) {
        Get-OpenPathCapabilityStoragePath -Name StudentAppControlState -OpenPathRoot $OpenPathRoot
    }
    else {
        Join-Path (Join-Path $OpenPathRoot 'student') 'app-control.json'
    }
    $studentDir = Split-Path -Path $path -Parent
    if ($studentDir -and -not (Test-Path -LiteralPath $studentDir)) {
        New-Item -ItemType Directory -Path $studentDir -Force | Out-Null
    }

    if (-not (Get-Command -Name Get-OpenPathNeverApprovableProductKeys -ErrorAction SilentlyContinue)) {
        $catalogPath = Join-Path $PSScriptRoot 'AppControl.Catalog.ps1'
        if (Test-Path -LiteralPath $catalogPath -PathType Leaf) {
            . $catalogPath
        }
    }
    $neverApprovableKeys = if (Get-Command -Name Get-OpenPathNeverApprovableProductKeys -ErrorAction SilentlyContinue) {
        @(Get-OpenPathNeverApprovableProductKeys)
    }
    else { @() }

    $featureAvailable = $false
    if ($Intent -and $Intent.PSObject.Properties['ClassroomFeatureActive']) {
        $featureAvailable = [bool]$Intent.ClassroomFeatureActive
    }
    elseif ($Intent -and $Intent.PSObject.Properties['featureAvailable']) {
        $featureAvailable = [bool]$Intent.featureAvailable
    }
    $state = 'unavailable'
    if ($featureAvailable) {
        $candidateState = if ($Intent.PSObject.Properties['ClassroomState']) { [string]$Intent.ClassroomState } else { '' }
        if ($candidateState -in @('free', 'class')) {
            $state = $candidateState
        }
    }

    $restrictedSid = ''
    if ($Intent -and $Intent.PSObject.Properties['RestrictedGroupSid']) {
        $restrictedSid = [string]$Intent.RestrictedGroupSid
    }
    elseif (Get-Command -Name Get-OpenPathRestrictedGroupSid -ErrorAction SilentlyContinue) {
        try { $restrictedSid = [string](Get-OpenPathRestrictedGroupSid) } catch { $restrictedSid = '' }
    }

    $applications = @()
    if ($Intent -and $Intent.PSObject.Properties['ClassroomApplications']) {
        $applications = @(
            @($Intent.ClassroomApplications) | Where-Object { $null -ne $_ } | ForEach-Object {
                [pscustomobject][ordered]@{
                    publisherName = [string]$_.publisherName
                    productName = [string]$_.productName
                }
            }
        )
    }

    $data = [pscustomobject][ordered]@{
        schemaVersion = 1
        featureAvailable = [bool]$featureAvailable
        state = $state
        restrictedGroupSid = $restrictedSid
        approvedApplications = @($applications)
        neverApprovableKeys = @($neverApprovableKeys)
        updatedAt = [DateTime]::UtcNow.ToString('o')
    }
    $json = $data | ConvertTo-Json -Depth 12
    $temporary = $path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllText($temporary, $json, [System.Text.UTF8Encoding]::new($false))
        Move-Item -LiteralPath $temporary -Destination $path -Force -ErrorAction Stop
    }
    finally {
        Remove-Item -LiteralPath $temporary -Force -ErrorAction SilentlyContinue
    }
    if (Get-Command -Name Set-OpenPathCapabilityStorageAcl -ErrorAction SilentlyContinue) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $studentDir -Profile 'StudentStateRead'
            Set-OpenPathCapabilityStorageAcl -Path $path -Profile 'StudentStateRead'
        }
        catch {
            if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Failed to set student app-control ACL: $_" -Level WARN
            }
        }
    }
    return $path
}

function Invoke-OpenPathClassroomAppControlReconcile {
    <#
    .SYNOPSIS
    Reconciles the effective classroom AppControl policy against the local whitelist state.
    .DESCRIPTION
    Reads the local whitelist and stale fail-safe marker, computes the desired free/class state
    and classroom list hash, and calls Set-OpenPathNonAdminAppControl only when the applied tuple
    changes. Returns Changed, DesiredState, Applied and Hardened.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config = $null,
        [Parameter(Mandatory = $true)][string]$WhitelistPath,
        [Parameter(Mandatory = $true)][string]$StaleFailsafeStatePath,
        [Parameter(Mandatory = $true)][string]$OpenPathRoot
    )

    $result = [ordered]@{
        Changed = $false
        DesiredState = 'class'
        Applied = $false
        Hardened = $false
    }
    $wroteCandidateState = $false
    try {
        $sections = Get-OpenPathWhitelistSectionsFromFile -Path $WhitelistPath
        $staleActive = $false
        if (Get-Command -Name Read-OpenPathStaleFailsafeState -ErrorAction SilentlyContinue) {
            try {
                $staleState = Read-OpenPathStaleFailsafeState -Path $StaleFailsafeStatePath
                if ($staleState -and $staleState.PSObject.Properties['Active']) {
                    $staleActive = [bool]$staleState.Active
                }
            }
            catch { $staleActive = $false }
        }
        $desiredState = Resolve-OpenPathClassroomDesiredState -WhitelistSections $sections -StaleFailsafeActive $staleActive
        $result.DesiredState = $desiredState

        if (-not (Get-Command -Name Get-OpenPathAppControlIntent -ErrorAction SilentlyContinue)) {
            return [pscustomobject]$result
        }
        $beforeIntent = Get-OpenPathAppControlIntent -Config $Config -OpenPathRoot $OpenPathRoot
        if (-not $beforeIntent.ConfigAvailable) {
            return [pscustomobject]$result
        }

        if (-not $beforeIntent.ClassroomFeatureActive) {
            if (Get-Command -Name Write-OpenPathStudentAppControlState -ErrorAction SilentlyContinue) {
                try { Write-OpenPathStudentAppControlState -OpenPathRoot $OpenPathRoot -Intent $beforeIntent | Out-Null } catch { }
            }
            return [pscustomobject]$result
        }

        $applications = @($beforeIntent.ClassroomApplications)
        $listHash = [string]$beforeIntent.ClassroomListHash
        $previous = Read-OpenPathAppControlClassroomState -OpenPathRoot $OpenPathRoot
        $previousState = if ($previous) { [string]$previous.DesiredState } else { 'class' }
        $previousHash = if ($previous) { [string]$previous.ListHash } else { $listHash }
        $stateChanged = ($null -eq $previous) -or
            $previousState -ne $desiredState -or
            $previousHash -ne $listHash
        $hardened = ($desiredState -eq 'class') -and
            (($previousState -eq 'free') -or ($previousHash -ne $listHash))
        $result.Hardened = [bool]$hardened

        if (-not $stateChanged) {
            if (Get-Command -Name Write-OpenPathStudentAppControlState -ErrorAction SilentlyContinue) {
                try { Write-OpenPathStudentAppControlState -OpenPathRoot $OpenPathRoot -Intent $beforeIntent | Out-Null } catch { }
            }
            return [pscustomobject]$result
        }

        Write-OpenPathAppControlClassroomState -OpenPathRoot $OpenPathRoot -DesiredState $desiredState -ListHash $listHash
        $wroteCandidateState = $true
        $afterIntent = Get-OpenPathAppControlIntent -Config $Config -OpenPathRoot $OpenPathRoot
        $applied = $false
        try {
            $setCommand = Get-Command -Name 'Set-OpenPathNonAdminAppControl' -ErrorAction SilentlyContinue
            if ($setCommand) {
                $setParams = @{
                    OpenPathRoot             = $OpenPathRoot
                    Mode                     = $afterIntent.Mode
                    ApprovedBrowsers         = $afterIntent.ApprovedBrowsers
                    Profile                  = $afterIntent.Profile
                    ApplicationCatalog       = $afterIntent.ApplicationCatalog
                    ClassroomApplications    = $applications
                    ActivationTimeoutSeconds = 6
                }
                if ($setCommand.Parameters -and $setCommand.Parameters.ContainsKey('EnforceMsiRules')) {
                    $setParams['EnforceMsiRules'] = [bool]$afterIntent.MsiRulesEnabled
                }
                if ($setCommand.Parameters -and $setCommand.Parameters.ContainsKey('EnforceDllRules')) {
                    $setParams['EnforceDllRules'] = [bool]$afterIntent.DllRulesEnabled
                }
                $applied = [bool](Set-OpenPathNonAdminAppControl @setParams)
            }
        }
        catch {
            $applied = $false
            if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Classroom AppControl apply failed: $_" -Level WARN
            }
        }
        if (-not $applied) {
            if ($wroteCandidateState) {
                Restore-OpenPathAppControlClassroomState -OpenPathRoot $OpenPathRoot -PreviousState $previous
                $wroteCandidateState = $false
            }
            $result.Changed = $true
            $result.Applied = $false
            $result.Hardened = $false
            return [pscustomobject]$result
        }
        $result.Changed = $true
        $result.Applied = $applied
        if (Get-Command -Name 'Sync-OpenPathWindowsInstallerPolicy' -ErrorAction SilentlyContinue) {
            try {
                Sync-OpenPathWindowsInstallerPolicy -Mode $afterIntent.Mode | Out-Null
            }
            catch {
                if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
                    Write-OpenPathLog "Classroom Windows Installer policy sync failed: $_" -Level WARN
                }
            }
        }
        if (Get-Command -Name Write-OpenPathStudentAppControlState -ErrorAction SilentlyContinue) {
            try { Write-OpenPathStudentAppControlState -OpenPathRoot $OpenPathRoot -Intent $afterIntent | Out-Null } catch { }
        }
        return [pscustomobject]$result
    }
    catch {
        if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Classroom AppControl reconcile failed: $_" -Level WARN
        }
        return [pscustomobject]$result
    }
}
