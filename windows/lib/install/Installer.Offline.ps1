if (-not (Get-Command -Name 'Set-OpenPathCapabilityStorageAcl' -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $capabilityStoragePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\CapabilityStorage.ps1'
    if (Test-Path $capabilityStoragePath -ErrorAction SilentlyContinue) {
        . $capabilityStoragePath
    }
}

$script:OpenPathOfflineConfigSchemaVersion = 1
$script:OpenPathOfflineReusableConfigSchemaVersion = 2
$script:OpenPathOfflineMaxCaptivePortalDomains = 16
$script:OpenPathOfflineMaxStringChars = 2048
$script:OpenPathOfflineApprovedBrowsers = @('Firefox', 'Chrome', 'Edge')
$script:OpenPathEnrollmentPinAlphabetPattern = '^[23456789ABCDEFGHJKMNPQRSTVWXYZ]{8}$'

function Assert-OpenPathOfflineSchemaVersion {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Config
    )

    $versionProperty = $Config.PSObject.Properties['schemaVersion']
    if (-not $versionProperty) {
        throw "Offline installer configuration schemaVersion must be $($script:OpenPathOfflineConfigSchemaVersion) or $($script:OpenPathOfflineReusableConfigSchemaVersion)"
    }
    $schemaVersion = 0
    if (-not [int]::TryParse([string]$versionProperty.Value, [ref]$schemaVersion) -or
        $schemaVersion -notin @($script:OpenPathOfflineConfigSchemaVersion, $script:OpenPathOfflineReusableConfigSchemaVersion)) {
        throw "Offline installer configuration schemaVersion must be $($script:OpenPathOfflineConfigSchemaVersion) or $($script:OpenPathOfflineReusableConfigSchemaVersion)"
    }
    return $schemaVersion
}

function Assert-OpenPathOfflineHttpsUrl {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw "Offline installer configuration field '$Name' is required"
    }
    if ($Value.Length -gt $script:OpenPathOfflineMaxStringChars) {
        throw "Offline installer configuration field '$Name' exceeds the maximum length of $($script:OpenPathOfflineMaxStringChars) characters"
    }

    $uri = [System.Uri]$null
    if (-not ([System.Uri]::TryCreate($Value, [System.UriKind]::Absolute, [ref]$uri)) -or $uri.Scheme -ne 'https') {
        throw "Offline installer configuration field '$Name' must be an absolute https URL"
    }
}

function Assert-OpenPathOfflineNonEmptyString {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Value,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [int]$MaximumLength = 512
    )

    if ([string]::IsNullOrWhiteSpace($Value)) {
        throw "Offline installer configuration field '$Name' is required"
    }
    if ($Value.Length -gt $MaximumLength) {
        throw "Offline installer configuration field '$Name' exceeds the maximum length of $MaximumLength characters"
    }
    if ($Value -match '[\x00-\x1f]') {
        throw "Offline installer configuration field '$Name' must not contain control characters"
    }
}

function ConvertTo-OpenPathOfflineUtcDateTime {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Value,

        [Parameter(Mandatory = $true)]
        [string]$Name
    )

    if ($Value -is [System.DateTime]) {
        return $Value.ToUniversalTime()
    }

    $valueText = [string]$Value
    $parsed = [System.DateTime]::MinValue
    if (-not [System.DateTime]::TryParse(
            $valueText,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::RoundtripKind,
            [ref]$parsed)) {
        throw "Offline installer configuration field '$Name' must be an ISO-8601 date"
    }

    if ($parsed.Kind -eq [System.DateTimeKind]::Unspecified) {
        throw "Offline installer configuration field '$Name' must include a UTC offset or Z designator"
    }

    return $parsed.ToUniversalTime()
}

function ConvertFrom-OpenPathOfflineConfigObject {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Config
    )

    if ($Config -isnot [PSCustomObject]) {
        throw 'Offline installer configuration must be a JSON object'
    }

    $schemaVersion = Assert-OpenPathOfflineSchemaVersion -Config $Config
    $configMode = if ($schemaVersion -eq $script:OpenPathOfflineReusableConfigSchemaVersion) { 'Pin' } else { 'EmbeddedToken' }

    if ($schemaVersion -eq $script:OpenPathOfflineReusableConfigSchemaVersion) {
        $apiUrlProperty = $Config.PSObject.Properties['apiUrl']
        if (-not $apiUrlProperty) {
            throw "Offline installer configuration is missing required field 'apiUrl'"
        }
        Assert-OpenPathOfflineHttpsUrl -Value ([string]$Config.apiUrl) -Name 'apiUrl'
        $classroomId = ''
        $enrollmentToken = ''
        $expiresAt = $null
        $captivePortalDomains = @()
    }
    else {
        foreach ($requiredName in @('apiUrl', 'classroomId', 'enrollmentToken', 'enrollmentTokenExpiresAt')) {
            $property = $Config.PSObject.Properties[$requiredName]
            if (-not $property) {
                throw "Offline installer configuration is missing required field '$requiredName'"
            }
        }

        Assert-OpenPathOfflineHttpsUrl -Value ([string]$Config.apiUrl) -Name 'apiUrl'
        Assert-OpenPathOfflineNonEmptyString `
            -Value ([string]$Config.classroomId) `
            -Name 'classroomId' `
            -MaximumLength 128
        Assert-OpenPathOfflineNonEmptyString `
            -Value ([string]$Config.enrollmentToken) `
            -Name 'enrollmentToken' `
            -MaximumLength 8192

        $expiresAt = ConvertTo-OpenPathOfflineUtcDateTime `
            -Value $Config.enrollmentTokenExpiresAt `
            -Name 'enrollmentTokenExpiresAt'
        $classroomId = [string]$Config.classroomId
        $enrollmentToken = [string]$Config.enrollmentToken

        $captivePortalDomains = @()
        $domainsProperty = $Config.PSObject.Properties['captivePortalDomains']
        if ($domainsProperty -and $null -ne $domainsProperty.Value) {
            if ($domainsProperty.Value -isnot [System.Array]) {
                throw 'Offline installer configuration field captivePortalDomains must be an array'
            }
            if (@($domainsProperty.Value).Count -gt $script:OpenPathOfflineMaxCaptivePortalDomains) {
                throw "Offline installer configuration field captivePortalDomains exceeds the maximum of $($script:OpenPathOfflineMaxCaptivePortalDomains) entries"
            }
            foreach ($domain in @($domainsProperty.Value)) {
                Assert-OpenPathOfflineNonEmptyString `
                    -Value ([string]$domain) `
                    -Name 'captivePortalDomains entry' `
                    -MaximumLength 253
            }
            $captivePortalDomains = @($domainsProperty.Value | ForEach-Object { [string]$_ })
        }
    }

    $installFirefoxIfMissing = $false
    $enforceManagedBrowserBoundary = $false
    $approvedStudentBrowsers = @('Firefox')
    $appControlProfile = 'ManagedBrowserCompatibility'
    $approvedApplicationCatalog = $null
    $optionsProperty = $Config.PSObject.Properties['options']
    if ($optionsProperty -and $null -ne $optionsProperty.Value) {
        if ($optionsProperty.Value -isnot [PSCustomObject]) {
            throw 'Offline installer configuration field options must be an object'
        }

        $firefoxProperty = $optionsProperty.Value.PSObject.Properties['installFirefoxIfMissing']
        if ($firefoxProperty -and $null -ne $firefoxProperty.Value) {
            if ($firefoxProperty.Value -isnot [bool]) {
                throw 'Offline installer configuration field options.installFirefoxIfMissing must be a boolean'
            }
            $installFirefoxIfMissing = [bool]$firefoxProperty.Value
        }

        $boundaryProperty = $optionsProperty.Value.PSObject.Properties['enforceManagedBrowserBoundary']
        if ($boundaryProperty -and $null -ne $boundaryProperty.Value) {
            if ($boundaryProperty.Value -isnot [bool]) {
                throw 'Offline installer configuration field options.enforceManagedBrowserBoundary must be a boolean'
            }
            $enforceManagedBrowserBoundary = [bool]$boundaryProperty.Value
        }

        $browsersProperty = $optionsProperty.Value.PSObject.Properties['approvedStudentBrowsers']
        if ($browsersProperty -and $null -ne $browsersProperty.Value) {
            if ($browsersProperty.Value -isnot [System.Array]) {
                throw 'Offline installer configuration field options.approvedStudentBrowsers must be an array'
            }
            foreach ($browser in @($browsersProperty.Value)) {
                $browserName = [string]$browser
                if ($script:OpenPathOfflineApprovedBrowsers -notcontains $browserName) {
                    throw "Offline installer configuration field options.approvedStudentBrowsers contains unsupported browser '$browserName'"
                }
            }
            $approvedStudentBrowsers = @($browsersProperty.Value | ForEach-Object { [string]$_ })
        }

        $profileProperty = $optionsProperty.Value.PSObject.Properties['appControlProfile']
        if ($profileProperty -and $null -ne $profileProperty.Value) {
            $profileValue = [string]$profileProperty.Value
            if ($profileValue -notin @('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')) {
                throw "Offline installer configuration field options.appControlProfile contains unsupported profile '$profileValue'"
            }
            $appControlProfile = $profileValue
        }

        $catalogProperty = $optionsProperty.Value.PSObject.Properties['approvedApplicationCatalog']
        if ($catalogProperty -and $null -ne $catalogProperty.Value) {
            if ($catalogProperty.Value -isnot [PSCustomObject]) {
                throw 'Offline installer configuration field options.approvedApplicationCatalog must be an object'
            }
            $approvedApplicationCatalog = $catalogProperty.Value
        }
    }

    return [PSCustomObject]@{
        SchemaVersion = $schemaVersion
        ConfigMode = $configMode
        ApiUrl = [string]$Config.apiUrl
        ClassroomId = $classroomId
        EnrollmentToken = $enrollmentToken
        EnrollmentTokenExpiresAt = $expiresAt
        CaptivePortalDomains = $captivePortalDomains
        InstallFirefoxIfMissing = $installFirefoxIfMissing
        EnforceManagedBrowserBoundary = $enforceManagedBrowserBoundary
        ApprovedStudentBrowsers = $approvedStudentBrowsers
        AppControlProfile = $appControlProfile
        ApprovedApplicationCatalog = $approvedApplicationCatalog
    }
}

function ConvertTo-OpenPathNormalizedEnrollmentPin {
    param(
        [AllowNull()]
        [string]$Pin
    )

    if ($null -eq $Pin) {
        return ''
    }
    $normalized = ($Pin -replace '[\s-]+', '').ToUpperInvariant()
    if ($normalized -notmatch $script:OpenPathEnrollmentPinAlphabetPattern) {
        return ''
    }
    return $normalized
}

function Invoke-OpenPathEnrollmentPinExchange {
    <#
    .SYNOPSIS
        Exchanges a temporary classroom PIN for a short-lived enrollment token.
    .DESCRIPTION
        Returns a structured outcome that distinguishes OK, INVALID_OR_EXPIRED
        (HTTP 400/403/429), and NETWORK_UNAVAILABLE. The PIN and enrollment token
        are never written to logs or diagnostic files.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ApiUrl,

        [Parameter(Mandatory = $true)]
        [string]$Pin,

        [string]$FailureStatusPath = ''
    )

    $normalizedPin = ConvertTo-OpenPathNormalizedEnrollmentPin -Pin $Pin
    if ([string]::IsNullOrEmpty($normalizedPin)) {
        return [PSCustomObject]@{
            Outcome = 'INVALID_OR_EXPIRED'
            HttpStatus = 400
            ClassroomId = ''
            ClassroomName = ''
            EnrollmentToken = ''
            ExpiresAt = ''
            CaptivePortalDomains = @()
            ErrorCode = 'invalid_pin_format'
        }
    }

    try {
        Assert-OpenPathOfflineHttpsUrl -Value $ApiUrl -Name 'apiUrl'
    }
    catch {
        return [PSCustomObject]@{
            Outcome = 'NETWORK_UNAVAILABLE'
            HttpStatus = 0
            ClassroomId = ''
            ClassroomName = ''
            EnrollmentToken = ''
            ExpiresAt = ''
            CaptivePortalDomains = @()
            ErrorCode = 'invalid_api_url'
        }
    }

    $endpoint = "$($ApiUrl.TrimEnd('/'))/api/enroll/pin/exchange"
    $requestBody = @{ pin = $normalizedPin } | ConvertTo-Json -Compress

    try {
        Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'enrollment-pin-exchange'
        $response = Invoke-RestMethod `
            -Uri $endpoint `
            -Method Post `
            -Body $requestBody `
            -ContentType 'application/json' `
            -ErrorAction Stop

        $domains = @()
        if ($response -and $response.PSObject.Properties['captivePortalDomains'] -and $null -ne $response.captivePortalDomains) {
            $domains = @($response.captivePortalDomains | ForEach-Object { [string]$_ })
        }
        return [PSCustomObject]@{
            Outcome = 'OK'
            HttpStatus = 200
            ClassroomId = if ($response -and $response.PSObject.Properties['classroomId']) { [string]$response.classroomId } else { '' }
            ClassroomName = if ($response -and $response.PSObject.Properties['classroomName']) { [string]$response.classroomName } else { '' }
            EnrollmentToken = if ($response -and $response.PSObject.Properties['enrollmentToken']) { [string]$response.enrollmentToken } else { '' }
            ExpiresAt = if ($response -and $response.PSObject.Properties['expiresAt']) { [string]$response.expiresAt } else { '' }
            CaptivePortalDomains = $domains
            ErrorCode = ''
        }
    }
    catch {
        $httpStatus = 0
        try {
            if ($_.Exception -and $_.Exception.PSObject.Properties['Response'] -and $_.Exception.Response) {
                $httpStatus = [int]$_.Exception.Response.StatusCode
            }
        }
        catch {
            try {
                $httpStatus = [int]$_.Exception.Response.StatusCode.value__
            }
            catch {
                $httpStatus = 0
            }
        }

        if ($httpStatus -in @(400, 403, 429)) {
            return [PSCustomObject]@{
                Outcome = 'INVALID_OR_EXPIRED'
                HttpStatus = $httpStatus
                ClassroomId = ''
                ClassroomName = ''
                EnrollmentToken = ''
                ExpiresAt = ''
                CaptivePortalDomains = @()
                ErrorCode = 'invalid_or_expired'
            }
        }

        return [PSCustomObject]@{
            Outcome = 'NETWORK_UNAVAILABLE'
            HttpStatus = $httpStatus
            ClassroomId = ''
            ClassroomName = ''
            EnrollmentToken = ''
            ExpiresAt = ''
            CaptivePortalDomains = @()
            ErrorCode = 'network_unavailable'
        }
    }
}

function Read-OpenPathOfflineConfigText {
    <#
    .SYNOPSIS
        Validates an already-extracted offline configuration payload.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigJson
    )

    try {
        $config = $ConfigJson | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        throw "Offline installer configuration is not valid JSON: $_"
    }

    return ConvertFrom-OpenPathOfflineConfigObject -Config $config
}

function Read-OpenPathOfflineConfig {
    <#
    .SYNOPSIS
        Reads and strictly validates the generic offline installer configuration JSON.
    .PARAMETER Path
        Path to the offline configuration file written by the bootstrapper.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-Path $Path)) {
        throw "Offline installer configuration not found: $Path"
    }

    $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    return Read-OpenPathOfflineConfigText -ConfigJson $raw
}

function Throw-OpenPathOfflinePayloadVerificationFailure {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $true)]
        [ValidatePattern('^(manifest|entry|missing|sha256|size|hash-io|size-io|io|failed)(-(repo|windows|runtime|extension|pinned|unknown)(-(command|parameter|null|access|not-found|other))?)?$')]
        [string]$Category
    )

    throw "Offline payload verification failed [$Category]:`n$Message"
}

function Get-OpenPathOfflinePayloadSourceClass {
    param(
        [AllowNull()]
        [object]$Entry
    )

    $origin = if ($Entry -and $Entry.PSObject.Properties['origin']) {
        [string]$Entry.origin
    }
    else {
        ''
    }

    switch -Regex ($origin) {
        '^repo:windows$' { return 'windows' }
        '^repo:runtime$' { return 'runtime' }
        '^repo$' { return 'repo' }
        '^build$' { return 'extension' }
        '^pinned:' { return 'pinned' }
        default { return 'unknown' }
    }
}

function Get-OpenPathOfflinePayloadIoFailureClass {
    param(
        [AllowNull()]
        [object]$ErrorRecord
    )

    $message = if ($ErrorRecord -and $ErrorRecord.Exception) {
        [string]$ErrorRecord.Exception.Message
    }
    else {
        ''
    }

    if ($message -match "The term '.+' is not recognized|is not recognized as the name of a cmdlet|command was not found") {
        return 'command'
    }
    if ($message -match 'parameter cannot be found|positional parameter') {
        return 'parameter'
    }
    if ($message -match 'null-valued expression|cannot call a method on a null') {
        return 'null'
    }
    if ($message -match 'access is denied|unauthorized|permission') {
        return 'access'
    }
    if ($message -match 'not found|does not exist|could not be found') {
        return 'not-found'
    }
    return 'other'
}

function Get-OpenPathOfflinePayloadSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    # Use the .NET stream API so the Windows PowerShell 5.1 launcher does not
    # depend on the optional Get-FileHash command being auto-loaded.
    $stream = $null
    $algorithm = $null
    try {
        $stream = [System.IO.File]::OpenRead($Path)
        $algorithm = [System.Security.Cryptography.SHA256]::Create()
        $digest = $algorithm.ComputeHash($stream)
        return ([System.BitConverter]::ToString($digest).Replace('-', '')).ToLowerInvariant()
    }
    finally {
        if ($algorithm) {
            $algorithm.Dispose()
        }
        if ($stream) {
            $stream.Dispose()
        }
    }
}

function Get-OpenPathOfflinePayloadIoFailureCategory {
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('hash-io', 'size-io')]
        [string]$Category,

        [AllowNull()]
        [object]$Entry,

        [AllowNull()]
        [object]$ErrorRecord
    )

    return "$Category-$(Get-OpenPathOfflinePayloadSourceClass -Entry $Entry)-$(Get-OpenPathOfflinePayloadIoFailureClass -ErrorRecord $ErrorRecord)"
}

function Assert-OpenPathOfflinePayloadManifest {
    <#
    .SYNOPSIS
        Verifies every required payload in the offline manifest against the staged files.
    .DESCRIPTION
        Fails closed when the manifest is missing, unreadable, or any required payload
        is absent, resized, or hash-mismatched. Performs no network operations.
    .PARAMETER ManifestPath
        Path to the payload manifest JSON produced at build time.
    .PARAMETER StagingRoot
        Directory the manifest paths are relative to.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ManifestPath,

        [Parameter(Mandatory = $true)]
        [string]$StagingRoot
    )

    if (-not (Test-Path $ManifestPath -PathType Leaf)) {
        Throw-OpenPathOfflinePayloadVerificationFailure `
            -Category 'manifest' `
            -Message "Offline payload manifest not found: $ManifestPath"
    }

    $manifest = $null
    try {
        $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Throw-OpenPathOfflinePayloadVerificationFailure `
            -Category 'manifest' `
            -Message "Offline payload manifest is not valid JSON: $_"
    }

    $entries = $manifest
    if ($manifest -isnot [System.Array] -and $manifest.PSObject.Properties['payloads']) {
        $entries = $manifest.payloads
    }
    if ($entries -isnot [System.Array]) {
        Throw-OpenPathOfflinePayloadVerificationFailure `
            -Category 'manifest' `
            -Message 'Offline payload manifest must contain a payloads array'
    }

    $failures = @()
    $failureCategories = @()
    foreach ($entry in @($entries)) {
        $relativePath = [string]$entry.path
        if ([string]::IsNullOrWhiteSpace($relativePath)) {
            $failures += 'manifest entry without a path'
            $failureCategories += 'entry'
            continue
        }

        $stagedPath = Join-Path $StagingRoot $relativePath
        if (-not (Test-Path $stagedPath -PathType Leaf)) {
            $failures += "missing payload: $relativePath"
            $failureCategories += 'missing'
            continue
        }

        $expectedSha256 = [string]$entry.sha256
        if (-not [string]::IsNullOrWhiteSpace($expectedSha256)) {
            try {
                $actualSha256 = Get-OpenPathOfflinePayloadSha256 -Path $stagedPath
            }
            catch {
                $failures += "could not hash payload: $relativePath"
                $failureCategories += Get-OpenPathOfflinePayloadIoFailureCategory `
                    -Category 'hash-io' `
                    -Entry $entry `
                    -ErrorRecord $_
                continue
            }
            if ($actualSha256 -ne $expectedSha256.ToLowerInvariant()) {
                $failures += "sha256 mismatch for ${relativePath}: expected $expectedSha256 got $actualSha256"
                $failureCategories += 'sha256'
                continue
            }
        }

        $expectedSize = $entry.size
        if ($null -ne $expectedSize) {
            try {
                $actualSize = (Get-Item -LiteralPath $stagedPath -ErrorAction Stop).Length
            }
            catch {
                $failures += "could not read payload size: $relativePath"
                $failureCategories += Get-OpenPathOfflinePayloadIoFailureCategory `
                    -Category 'size-io' `
                    -Entry $entry `
                    -ErrorRecord $_
                continue
            }
            if ([long]$actualSize -ne [long]$expectedSize) {
                $failures += "size mismatch for ${relativePath}: expected $expectedSize got $actualSize"
                $failureCategories += 'size'
            }
        }
    }

    if ($failures.Count -gt 0) {
        $category = $null
        foreach ($baseCategory in @('missing', 'sha256', 'size', 'hash-io', 'size-io', 'entry', 'io', 'manifest', 'failed')) {
            $category = $failureCategories |
                Where-Object { $_ -eq $baseCategory -or $_ -like "$baseCategory-*" } |
                Select-Object -First 1
            if ($category) {
                break
            }
        }
        if (-not $category) {
            $category = 'failed'
        }
        Throw-OpenPathOfflinePayloadVerificationFailure `
            -Category $category `
            -Message ($failures -join "`n")
    }
}

function Get-OpenPathOfflineManifestEntry {
    <#
    .SYNOPSIS
        Returns a single payload manifest entry by relative path, failing closed when absent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ManifestPath,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    if (-not (Test-Path $ManifestPath)) {
        throw "Offline payload manifest not found: $ManifestPath"
    }

    $manifest = Get-Content -LiteralPath $ManifestPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    $entries = $manifest
    if ($manifest -isnot [System.Array] -and $manifest.PSObject.Properties['payloads']) {
        $entries = $manifest.payloads
    }

    foreach ($entry in @($entries)) {
        if ([string]$entry.path -eq $RelativePath) {
            return $entry
        }
    }

    throw "Offline payload manifest has no entry for '$RelativePath'"
}

function Write-OpenPathOfflineInstallPhase {
    param(
        [string]$Path = '',

        [Parameter(Mandatory = $true)]
        [string]$Phase
    )

    if (-not $Path -or $Phase -notmatch '^[A-Za-z0-9-]{1,64}$') {
        return
    }

    try {
        Set-Content -LiteralPath $Path -Value $Phase -NoNewline -Encoding ASCII -Force
    }
    catch {
        # Diagnostic output must never replace the install result.
    }
}

function Install-AcrylicDNSFromLocalSource {
    <#
    .SYNOPSIS
        Installs Acrylic DNS Proxy from a validated local portable ZIP with no network access.
    .PARAMETER AcrylicZipPath
        Staged Acrylic-Portable.zip shipped inside the offline installer package.
    .PARAMETER ExpectedSha256
        SHA-256 digest the ZIP must match before extraction.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AcrylicZipPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256,

        [string]$InstallDir = "${env:ProgramFiles(x86)}\Acrylic DNS Proxy",

        [switch]$Force,

        [string]$FailureStatusPath = ''
    )

    Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'acrylic-local-start'
    if ((Test-AcrylicInstalled) -and -not $Force) {
        Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'acrylic-local-existing'
        Write-OpenPathLog 'Acrylic DNS Proxy already installed; local source install skipped'
        return $true
    }

    if (-not (Test-Path $AcrylicZipPath)) {
        throw "Staged Acrylic ZIP not found: $AcrylicZipPath"
    }

    if (-not $PSCmdlet.ShouldProcess("Acrylic DNS Proxy from $AcrylicZipPath", 'Install locally')) {
        return $false
    }

    Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'acrylic-local-validate-hash'
    try {
        Assert-AcrylicDownloadHash -Path $AcrylicZipPath -ExpectedSha256 $ExpectedSha256 -ArtifactName (Split-Path $AcrylicZipPath -Leaf)
    }
    catch {
        $hashFailurePhase = if ([string]$_.Exception.Message -match 'SHA256 mismatch') {
            'acrylic-local-validate-hash-mismatch'
        }
        else {
            'acrylic-local-validate-hash-io'
        }
        Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase $hashFailurePhase
        throw
    }
    Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'acrylic-local-validate-archive'
    if (-not (Test-AcrylicPortableArchive -Path $AcrylicZipPath)) {
        throw 'Staged Acrylic archive is not a valid portable release'
    }

    try {
        if (Get-Command -Name Save-OpenPathAcrylicArtifactToCache -ErrorAction SilentlyContinue) {
            Save-OpenPathAcrylicArtifactToCache -SourcePath $AcrylicZipPath -ExpectedSha256 $ExpectedSha256 | Out-Null
        }
    }
    catch {
        Write-OpenPathLog "Could not cache the offline Acrylic artifact: $_" -Level WARN
    }

    $installed = Install-OpenPathAcrylicFromVerifiedArchive `
        -AcrylicZipPath $AcrylicZipPath `
        -InstallDir $installDir `
        -FailureStatusPath $FailureStatusPath `
        -WhatIf:$WhatIfPreference
    if (-not $installed) {
        return $false
    }
    Write-OpenPathLog 'Acrylic DNS Proxy installed from local offline source'
    return $true
}

function Get-OpenPathPendingEnrollmentStatePath {
    <#
    .SYNOPSIS
        Returns the DPAPI blob path for deferred enrollment state under the agent data directory.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        $OpenPathRoot = if ($script:OpenPathRoot) { $script:OpenPathRoot } else { 'C:\OpenPath' }
    }

    return (Join-Path $OpenPathRoot 'data\pending-enrollment.json.dpapi')
}

function Get-OpenPathPendingEnrollmentAclFailurePhase {
    <#
    .SYNOPSIS
        Maps an ACL failure to a bounded diagnostic phase without emitting its raw details.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$ErrorRecord)

    $exception = if ($ErrorRecord -and $ErrorRecord.Exception) {
        $ErrorRecord.Exception
    }
    else {
        $null
    }
    $exceptionType = if ($exception) { [string]$exception.GetType().Name } else { '' }
    $failureText = if ($exception) { [string]$exception } else { [string]$ErrorRecord }

    if ($exceptionType -match 'Unauthorized|SecurityException' -or $failureText -match '(?i)access is denied|unauthorized') {
        return 'enrollment-pending-acl-access'
    }
    if ($exceptionType -match 'CommandNotFound|PlatformNotSupported|TypeLoad|FileNotFound' -or $failureText -match '(?i)not recognized|command was not found|Set-Acl|icacls') {
        return 'enrollment-pending-acl-command'
    }
    if ($exceptionType -match 'Argument|Invalid|NotSupported' -or $failureText -match '(?i)security descriptor|access rule|parameter is incorrect|invalid') {
        return 'enrollment-pending-acl-descriptor'
    }

    return 'enrollment-pending-acl-failed'
}

function Save-OpenPathPendingEnrollmentState {
    <#
    .SYNOPSIS
        Persists deferred enrollment state protected by machine-scope DPAPI and restrictive ACLs.
    .DESCRIPTION
        The enrollment token or classroom PIN is never written in plaintext. If DPAPI or ACL
        protection cannot be applied the function throws instead of leaving the credential
        readable on disk. mode='pin' stores { mode, apiUrl, enrollmentPin, savedAtUtc }.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$ApiUrl,

        [ValidateSet('token', 'pin')]
        [string]$Mode = 'token',

        [string]$ClassroomId = '',

        [string]$EnrollmentToken = '',

        [string]$ExpiresAt = '',

        [string]$EnrollmentPin = '',

        [string]$FailureStatusPath = ''
    )

    if (-not $PSBoundParameters.ContainsKey('Mode') -and -not [string]::IsNullOrWhiteSpace($EnrollmentPin)) {
        $Mode = 'pin'
    }

    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue

    if ($Mode -eq 'pin') {
        $normalizedPin = ConvertTo-OpenPathNormalizedEnrollmentPin -Pin $EnrollmentPin
        if ([string]::IsNullOrEmpty($normalizedPin)) {
            throw 'Enrollment PIN is invalid'
        }
        $state = [PSCustomObject]@{
            mode = 'pin'
            apiUrl = $ApiUrl
            enrollmentPin = $normalizedPin
            savedAtUtc = [System.DateTime]::UtcNow.ToString('o')
        }
    }
    else {
        if ([string]::IsNullOrWhiteSpace($ClassroomId) -or
            [string]::IsNullOrWhiteSpace($EnrollmentToken) -or
            [string]::IsNullOrWhiteSpace($ExpiresAt)) {
            throw 'Pending enrollment token state requires classroomId, enrollmentToken, and expiresAt'
        }
        $state = [PSCustomObject]@{
            mode = 'token'
            apiUrl = $ApiUrl
            classroomId = $ClassroomId
            enrollmentToken = $EnrollmentToken
            expiresAt = $ExpiresAt
            savedAtUtc = [System.DateTime]::UtcNow.ToString('o')
        }
    }

    Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'enrollment-pending-protect'
    $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes(($state | ConvertTo-Json -Compress))
    $protectedBytes = [System.Security.Cryptography.ProtectedData]::Protect(
        $jsonBytes,
        $null,
        [System.Security.Cryptography.DataProtectionScope]::LocalMachine)

    $dataDir = Join-Path $OpenPathRoot 'data'
    if (-not (Test-Path $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }

    $statePath = Get-OpenPathPendingEnrollmentStatePath -OpenPathRoot $OpenPathRoot
    Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'enrollment-pending-write'
    [System.IO.File]::WriteAllBytes($statePath, $protectedBytes)

    try {
        Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'enrollment-pending-acl'
        Set-OpenPathCapabilityStorageAcl -Path $statePath -Profile RestrictedRoot
    }
    catch {
        $aclFailurePhase = Get-OpenPathPendingEnrollmentAclFailurePhase -ErrorRecord $_
        Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase $aclFailurePhase
        Remove-Item $statePath -Force -ErrorAction SilentlyContinue
        throw "Could not apply restrictive ACLs to pending enrollment state; credential was not persisted: $_"
    }

    Write-OpenPathOfflineInstallPhase -Path $FailureStatusPath -Phase 'enrollment-pending-complete'
    if ($Mode -eq 'pin') {
        Write-OpenPathLog 'Saved deferred enrollment PIN state' -Level INFO
    }
    else {
        Write-OpenPathLog "Saved deferred enrollment state for classroom $ClassroomId" -Level INFO
    }
    return $statePath
}

function Read-OpenPathPendingEnrollmentState {
    <#
    .SYNOPSIS
        Reads and decrypts the pending enrollment state, returning null when absent.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    Add-Type -AssemblyName System.Security -ErrorAction SilentlyContinue

    $statePath = Get-OpenPathPendingEnrollmentStatePath -OpenPathRoot $OpenPathRoot
    if (-not (Test-Path $statePath)) {
        return $null
    }

    try {
        $protectedBytes = [System.IO.File]::ReadAllBytes($statePath)
        $jsonBytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
            $protectedBytes,
            $null,
            [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return ([System.Text.Encoding]::UTF8.GetString($jsonBytes) | ConvertFrom-Json)
    }
    catch {
        Write-OpenPathLog "Pending enrollment state could not be decrypted: $_" -Level WARN
        return $null
    }
}

function Clear-OpenPathPendingEnrollmentState {
    <#
    .SYNOPSIS
        Deletes the pending enrollment state and its expired informational marker.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    foreach ($candidate in @(
            (Get-OpenPathPendingEnrollmentStatePath -OpenPathRoot $OpenPathRoot),
            (Join-Path $OpenPathRoot 'data\pending-enrollment.json')
        )) {
        if (Test-Path $candidate) {
            Remove-Item -LiteralPath $candidate -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-OpenPathPendingEnrollmentExpired {
    <#
    .SYNOPSIS
        Returns true when the pending enrollment credential has expired.
    .DESCRIPTION
        Token mode uses the embedded token expiry. Pin mode expires 24 hours after
        savedAtUtc so deferred offline credentials are never retained indefinitely.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$State
    )

    $mode = if ($State.PSObject.Properties['mode']) { [string]$State.mode } else { 'token' }
    if ($mode -eq 'pin') {
        if (-not $State.PSObject.Properties['savedAtUtc']) {
            return $true
        }
        $savedAtUtc = ConvertTo-OpenPathOfflineUtcDateTime `
            -Value $State.savedAtUtc `
            -Name 'pending enrollment savedAtUtc'
        return ([System.DateTime]::UtcNow -gt $savedAtUtc.AddHours(24))
    }

    $expiresAt = ConvertTo-OpenPathOfflineUtcDateTime `
        -Value $State.expiresAt `
        -Name 'pending enrollment expiresAt'

    return ([System.DateTime]::UtcNow -ge $expiresAt)
}

function Write-OpenPathPendingEnrollmentExpiredMarker {
    <#
    .SYNOPSIS
        Writes a secret-free EXPIRED marker for diagnostic purposes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$Mode = 'token',

        [string]$ClassroomId = '',

        [string]$ExpiresAt = '',

        [string]$SavedAtUtc = '',

        [Parameter(Mandatory = $true)]
        [string]$Diagnostic
    )

    $dataDir = Join-Path $OpenPathRoot 'data'
    if (-not (Test-Path $dataDir)) {
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
    }
    $marker = [ordered]@{ status = 'EXPIRED' }
    if ($Mode -eq 'pin') {
        $marker.mode = 'pin'
        if (-not [string]::IsNullOrWhiteSpace($SavedAtUtc)) {
            $marker.savedAtUtc = $SavedAtUtc
        }
    }
    else {
        if (-not [string]::IsNullOrWhiteSpace($ClassroomId)) {
            $marker.classroomId = $ClassroomId
        }
        if (-not [string]::IsNullOrWhiteSpace($ExpiresAt)) {
            $marker.expiresAt = $ExpiresAt
        }
    }
    $marker.diagnostic = $Diagnostic
    ([PSCustomObject]$marker) | ConvertTo-Json -Compress |
        Set-Content -LiteralPath (Join-Path $dataDir 'pending-enrollment.json') -Encoding UTF8
}

function Update-OpenPathPendingEnrollmentCaptivePortalDomains {
    <#
    .SYNOPSIS
        Updates config.json captivePortalDomains after a successful deferred PIN exchange.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [AllowNull()]
        [object]$CaptivePortalDomains
    )

    $domains = @()
    if ($null -ne $CaptivePortalDomains) {
        $domains = @($CaptivePortalDomains | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { [string]$_ })
    }
    if ($domains.Count -eq 0) {
        return
    }

    $configPath = Join-Path $OpenPathRoot 'data\config.json'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        return
    }

    try {
        $config = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ($config.PSObject.Properties['captivePortalDomains']) {
            $config.captivePortalDomains = $domains
        }
        else {
            $config | Add-Member -NotePropertyName 'captivePortalDomains' -NotePropertyValue $domains -Force
        }
        $json = $config | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText(
            $configPath,
            $json,
            (New-Object System.Text.UTF8Encoding($false))
        )
    }
    catch {
        Write-OpenPathLog 'Deferred enrollment could not update captive portal domains' -Level WARN
    }
}

function Invoke-OpenPathPendingEnrollmentRetry {
    <#
    .SYNOPSIS
        Attempts deferred enrollment from pending state during startup/watchdog cycles.
    .DESCRIPTION
        On success the pending state is cleared immediately. After expiry or a rejected
        PIN (HTTP 400/403), the DPAPI blob is deleted, a secret-free EXPIRED marker is
        retained for diagnosis, and an actionable error is logged. Network failures and
        rate limiting keep the pending state for the next cycle. Credentials are never logged.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    $state = Read-OpenPathPendingEnrollmentState -OpenPathRoot $OpenPathRoot
    if (-not $state) {
        return [PSCustomObject]@{ Outcome = 'NOT_PENDING'; MachineRegistered = '' }
    }

    $mode = if ($state.PSObject.Properties['mode']) { [string]$state.mode } else { 'token' }
    if ($mode -eq 'pin') {
        if (Test-OpenPathPendingEnrollmentExpired -State $state) {
            Clear-OpenPathPendingEnrollmentState -OpenPathRoot $OpenPathRoot
            Write-OpenPathPendingEnrollmentExpiredMarker `
                -OpenPathRoot $OpenPathRoot `
                -Mode 'pin' `
                -SavedAtUtc ([string]$state.savedAtUtc) `
                -Diagnostic 'Deferred enrollment PIN expired after 24 hours offline. Generate a new classroom PIN and re-run the installer.'
            Write-OpenPathLog 'Deferred enrollment failed: temporary classroom PIN expired. Generate a new classroom PIN and re-run the installer.' -Level ERROR
            return [PSCustomObject]@{ Outcome = 'EXPIRED'; MachineRegistered = '' }
        }

        $exchange = Invoke-OpenPathEnrollmentPinExchange `
            -ApiUrl ([string]$state.apiUrl) `
            -Pin ([string]$state.enrollmentPin)
        if ($exchange.Outcome -eq 'INVALID_OR_EXPIRED') {
            if ([int]$exchange.HttpStatus -eq 429) {
                Write-OpenPathLog 'Deferred enrollment PIN exchange was rate limited; will retry on the next cycle' -Level WARN
                return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
            }
            Clear-OpenPathPendingEnrollmentState -OpenPathRoot $OpenPathRoot
            Write-OpenPathPendingEnrollmentExpiredMarker `
                -OpenPathRoot $OpenPathRoot `
                -Mode 'pin' `
                -SavedAtUtc ([string]$state.savedAtUtc) `
                -Diagnostic 'Temporary classroom PIN was rejected or revoked. Generate a new classroom PIN and re-run the installer.'
            Write-OpenPathLog 'Deferred enrollment failed: temporary classroom PIN was rejected or revoked. Generate a new classroom PIN and re-run the installer.' -Level ERROR
            return [PSCustomObject]@{ Outcome = 'EXPIRED'; MachineRegistered = '' }
        }
        if ($exchange.Outcome -ne 'OK') {
            Write-OpenPathLog 'Deferred enrollment retry skipped: server unreachable; will retry on the next cycle' -Level WARN
            return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
        }

        $enrollScript = Join-Path $OpenPathRoot 'scripts\Enroll-Machine.ps1'
        if (-not (Test-Path $enrollScript)) {
            Write-OpenPathLog 'Deferred enrollment retry skipped: enrollment script not found' -Level WARN
            return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
        }

        try {
            Update-OpenPathPendingEnrollmentCaptivePortalDomains `
                -OpenPathRoot $OpenPathRoot `
                -CaptivePortalDomains $exchange.CaptivePortalDomains
            $enrollParams = @{
                ApiUrl = [string]$state.apiUrl
                ClassroomId = [string]$exchange.ClassroomId
                EnrollmentToken = [string]$exchange.EnrollmentToken
                OpenPathRoot = $OpenPathRoot
                Unattended = $true
                SkipTokenValidation = $true
                Quiet = $true
            }

            $enrollResult = & $enrollScript @enrollParams
            if ($enrollResult -and $enrollResult.Success) {
                Clear-OpenPathPendingEnrollmentState -OpenPathRoot $OpenPathRoot
                Write-OpenPathLog 'Deferred enrollment completed successfully on retry' -Level INFO
                return [PSCustomObject]@{ Outcome = 'REGISTERED'; MachineRegistered = 'REGISTERED'; WhitelistUrl = [string]$enrollResult.WhitelistUrl }
            }

            Write-OpenPathLog 'Deferred enrollment retry did not complete; will retry on the next cycle' -Level WARN
            return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
        }
        catch {
            Write-OpenPathLog "Deferred enrollment retry failed without exposing credentials: $_" -Level WARN
            return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
        }
    }

    if (Test-OpenPathPendingEnrollmentExpired -State $state) {
        Clear-OpenPathPendingEnrollmentState -OpenPathRoot $OpenPathRoot
        Write-OpenPathPendingEnrollmentExpiredMarker `
            -OpenPathRoot $OpenPathRoot `
            -ClassroomId ([string]$state.classroomId) `
            -ExpiresAt ([string]$state.expiresAt) `
            -Diagnostic 'Embedded enrollment token expired before the machine obtained connectivity. Re-install with a fresh offline installer.'
        Write-OpenPathLog 'Deferred enrollment failed: embedded token expired. Re-install OpenPath with a fresh offline installer.' -Level ERROR
        return [PSCustomObject]@{ Outcome = 'EXPIRED'; MachineRegistered = '' }
    }

    $enrollScript = Join-Path $OpenPathRoot 'scripts\Enroll-Machine.ps1'
    if (-not (Test-Path $enrollScript)) {
        Write-OpenPathLog 'Deferred enrollment retry skipped: enrollment script not found' -Level WARN
        return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
    }

    try {
        $enrollParams = @{
            ApiUrl = [string]$state.apiUrl
            ClassroomId = [string]$state.classroomId
            EnrollmentToken = [string]$state.enrollmentToken
            OpenPathRoot = $OpenPathRoot
            Unattended = $true
            SkipTokenValidation = $true
            Quiet = $true
        }

        $enrollResult = & $enrollScript @enrollParams
        if ($enrollResult -and $enrollResult.Success) {
            Clear-OpenPathPendingEnrollmentState -OpenPathRoot $OpenPathRoot
            Write-OpenPathLog 'Deferred enrollment completed successfully on retry' -Level INFO
            return [PSCustomObject]@{ Outcome = 'REGISTERED'; MachineRegistered = 'REGISTERED'; WhitelistUrl = [string]$enrollResult.WhitelistUrl }
        }

        Write-OpenPathLog 'Deferred enrollment retry did not complete; will retry on the next cycle' -Level WARN
        return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
    }
    catch {
        Write-OpenPathLog "Deferred enrollment retry failed without exposing credentials: $_" -Level WARN
        return [PSCustomObject]@{ Outcome = 'FAILED'; MachineRegistered = '' }
    }
}
