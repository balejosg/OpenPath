# OpenPath Windows request setup state helpers.

if (-not (Get-Command -Name 'ConvertTo-OpenPathNormalizedConfig' -ErrorAction SilentlyContinue)) {
    $modelPath = Join-Path $PSScriptRoot 'internal\OpenPathConfig.Model.ps1'
    if (Test-Path $modelPath -ErrorAction SilentlyContinue) {
        . $modelPath
    }
}

function Get-OpenPathRequestSetupStringValue {
    # walks propertynames in order and returns the first non-empty trimmed string value
    # found on config; returns empty string if config is null or no property has a value.
    param(
        [AllowNull()]
        [object]$Config = $null,

        [Parameter(Mandatory = $true)]
        [string[]]$PropertyNames
    )

    if (-not $Config -or -not $Config.PSObject) {
        return ''
    }

    foreach ($propertyName in $PropertyNames) {
        if (
            $Config.PSObject.Properties[$propertyName] -and
            $null -ne $Config.$propertyName
        ) {
            $value = ([string]$Config.$propertyName).Trim()
            if (-not [string]::IsNullOrWhiteSpace($value)) {
                return $value
            }
        }
    }

    return ''
}

function Get-OpenPathRequestSetupMachineToken {
    # extracts the machine token segment from a whitelist url of the form /w/<token>/;
    # returns empty string if the url is blank or does not match the expected pattern.
    param(
        [AllowNull()]
        [string]$WhitelistUrl = ''
    )

    if ([string]::IsNullOrWhiteSpace($WhitelistUrl)) {
        return ''
    }

    if ($WhitelistUrl -match '/w/([^/]+)/') {
        return [string]$Matches[1]
    }

    return ''
}

function Get-OpenPathRequestSetupDiagnosticMessage {
    # returns a human-readable string describing why setup is not ready; empty when status
    # is 'ready', a listing of missing fields otherwise.
    param(
        [string]$Status = '',
        [string[]]$MissingFields = @()
    )

    switch ($Status) {
        'ready' {
            return ''
        }
        'not_requested' {
            return 'OpenPath request setup was not requested.'
        }
        default {
            $fieldList = @($MissingFields) | Where-Object { $_ } | Select-Object -Unique
            if ($fieldList.Count -eq 0) {
                return 'OpenPath request setup is incomplete.'
            }

            return "OpenPath request setup is incomplete: missing or invalid $($fieldList -join ', ')."
        }
    }
}

function Get-OpenPathRequestSetupState {
    # evaluates config fields and returns a state object describing readiness, token state,
    # and which required fields are missing; normalizes config first if the helper is available.
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    if (Get-Command -Name 'ConvertTo-OpenPathNormalizedConfig' -ErrorAction SilentlyContinue) {
        $Config = ConvertTo-OpenPathNormalizedConfig -Config $Config
    }

    $apiUrl = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('requestApiUrl', 'apiUrl')
    if ($apiUrl) {
        $apiUrl = $apiUrl.TrimEnd('/')
    }

    $whitelistUrl = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('whitelistUrl')
    $classroom = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('classroom')
    $classroomId = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('classroomId')
    $machineName = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('machineName')
    $version = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('version')
    # requestToken only authorizes requests; without it, fall back to the whitelist URL token.
    $requestToken = Get-OpenPathRequestSetupStringValue -Config $Config -PropertyNames @('requestToken')
    $machineToken = if ($requestToken) { $requestToken } else { Get-OpenPathRequestSetupMachineToken -WhitelistUrl $whitelistUrl }

    $requestSetupRequested = [bool](
        $apiUrl -or
        $whitelistUrl -or
        $requestToken -or
        $classroom -or
        $classroomId
    )
    $missingFields = @()

    if (-not $requestSetupRequested) {
        $status = 'not_requested'
        return [PSCustomObject]([ordered]@{
                Status = $status
                Ready = $false
                RequestSetupRequested = $false
                ApiUrl = ''
                RequestApiUrl = ''
                ApiUrlConfigured = $false
                WhitelistUrl = ''
                WhitelistTokenConfigured = $false
                MachineToken = ''
                RequestToken = ''
                TokenState = 'not_requested'
                Classroom = ''
                ClassroomId = ''
                ClassroomConfigured = $false
                MachineName = $machineName
                Version = $version
                MissingFields = @()
                DiagnosticMessage = Get-OpenPathRequestSetupDiagnosticMessage -Status $status
            })
    }

    $apiUrlConfigured = [bool]($apiUrl -match '^https?://\S+$')
    $whitelistTokenConfigured = [bool]($whitelistUrl -match '/w/[^/]+/whitelist\.txt($|[?#].*)')
    $classroomConfigured = [bool]($classroom -or $classroomId)

    if (-not $apiUrlConfigured) {
        $missingFields += 'apiUrl'
    }
    if (-not $whitelistTokenConfigured -and -not $requestToken) {
        $missingFields += 'whitelistUrl'
    }
    if (-not $classroomConfigured) {
        $missingFields += 'classroom'
    }

    $tokenState = if ($machineToken) { 'ready' } elseif ($whitelistUrl) { 'invalid_token_source' } else { 'missing' }
    $status = if ($missingFields.Count -eq 0) { 'ready' } else { 'incomplete' }

    return [PSCustomObject]([ordered]@{
            Status = $status
            Ready = ($status -eq 'ready')
            RequestSetupRequested = $true
            ApiUrl = $apiUrl
            RequestApiUrl = $apiUrl
            ApiUrlConfigured = $apiUrlConfigured
            WhitelistUrl = $whitelistUrl
            WhitelistTokenConfigured = $whitelistTokenConfigured
            MachineToken = $machineToken
            RequestToken = $requestToken
            TokenState = $tokenState
            Classroom = $classroom
            ClassroomId = $classroomId
            ClassroomConfigured = $classroomConfigured
            MachineName = $machineName
            Version = $version
            MissingFields = @($missingFields)
            DiagnosticMessage = Get-OpenPathRequestSetupDiagnosticMessage -Status $status -MissingFields $missingFields
        })
}

function Test-OpenPathRequestSetupReady {
    # returns $true only when the request setup state object reports ready; convenience
    # wrapper for callers that only need a boolean answer.
    param(
        [AllowNull()]
        [object]$Config = $null
    )

    $state = Get-OpenPathRequestSetupState -Config $Config
    return [bool]$state.Ready
}

function New-OpenPathRequestSetupNativeHostState {
    # builds the ordered hashtable expected by the native host from a validated config;
    # throws the diagnostic message if request setup is not ready.
    param(
        [AllowNull()]
        [object]$Config = $null,

        [string]$MachineName = '',

        [string]$SyncedAt = ''
    )

    $state = Get-OpenPathRequestSetupState -Config $Config
    if (-not $state.Ready) {
        throw $state.DiagnosticMessage
    }

    $resolvedMachineName = if ($MachineName) { $MachineName } else { [string]$state.MachineName }
    $nativeState = [ordered]@{
        machineName = $resolvedMachineName
        whitelistUrl = [string]$state.WhitelistUrl
        apiUrl = [string]$state.ApiUrl
        requestApiUrl = [string]$state.RequestApiUrl
        classroom = [string]$state.Classroom
        classroomId = [string]$state.ClassroomId
        version = [string]$state.Version
        syncedAt = $SyncedAt
    }
    if ($state.RequestToken) {
        $nativeState['requestToken'] = [string]$state.RequestToken
    }

    return $nativeState
}

Export-ModuleMember -Function @(
    'Get-OpenPathRequestSetupState',
    'Get-OpenPathRequestSetupMachineToken',
    'Get-OpenPathRequestSetupDiagnosticMessage',
    'Test-OpenPathRequestSetupReady',
    'New-OpenPathRequestSetupNativeHostState'
)
