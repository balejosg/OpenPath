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
        $updatedAt = if ($parsed.PSObject.Properties['UpdatedAt']) { [string]$parsed.UpdatedAt } else { '' }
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
        [AllowNull()][AllowEmptyString()][string]$ListHash = ''
    )

    $path = Get-OpenPathAppControlClassroomStatePath -OpenPathRoot $OpenPathRoot
    $dataDir = Split-Path -Path $path -Parent
    if ($dataDir -and -not (Test-Path -LiteralPath $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }
    $state = [pscustomobject][ordered]@{
        DesiredState = $DesiredState
        ListHash = [string]$ListHash
        UpdatedAt = [DateTime]::UtcNow.ToString('o')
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
