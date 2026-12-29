# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseBOMForUnicodeEncodedFile', '')]

#Requires -RunAsAdministrator
<#
.SYNOPSIS
    Installs the OpenPath DNS system for Windows
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$WhitelistUrl = "",
    [switch]$SkipAcrylic,
    [switch]$SkipPreflight,
    [string]$Classroom = "",
    [string]$ApiUrl = "",
    [string]$RegistrationToken = "",
    [string]$EnrollmentToken = "",
    [string]$ClassroomId = "",
    [string[]]$CaptivePortalDomains = @(),
    [string]$MachineName = "",
    [string]$FirefoxExtensionId = "",
    [string]$FirefoxExtensionInstallUrl = "",
    [switch]$Unattended,
    # Phase 8e E1: explicit administrator decision to disable Smart App Control.
    # Without it, SAC is never changed (unattended) and the install warns.
    [switch]$DisableSmartAppControl,
    # Installs Firefox Release from Mozilla when this computer has none.
    [switch]$InstallFirefoxIfMissing,
    [string]$HealthApiSecret = "",
    [switch]$EnforceManagedBrowserBoundary,
    [string[]]$ApprovedStudentBrowsers = @('Firefox'),
    [ValidateSet('ManagedBrowserCompatibility', 'StrictApplicationAllowlist')]
    [string]$AppControlProfile = 'ManagedBrowserCompatibility',
    [string]$ApprovedApplicationCatalogPath = '',
    [AllowNull()]
    [object]$ApprovedApplicationCatalog = $null,
    [ValidateSet('ReportOnly', 'RemoveKnownInstallers', 'Disabled')]
    [string]$BrowserCleanupMode = 'ReportOnly',
    [string]$OfflineConfigPath = "",
    [string]$PinExchangeResultPath = "",
    [string]$DeferredEnrollmentPinPath = "",
    [string]$EnrollmentPin = "",
    [string]$TimingOutputPath = "",
    [string]$FailureStatusPath = "",
    [string]$RuntimeStatusPath = "",
    # Receives a bounded warning code (no paths or free text) when the install
    # succeeds with a posture the operator must act on; the offline launcher
    # turns it into a visible dialog.
    [string]$WarningStatusPath = ""
)

$ErrorActionPreference = 'Stop'
$script:OpenPathInstallerQuietMode = $VerbosePreference -ne 'Continue'
if ($script:OpenPathInstallerQuietMode) {
    $WarningPreference = 'SilentlyContinue'
    $InformationPreference = 'SilentlyContinue'
    $env:OPENPATH_QUIET_INSTALL = '1'
}
$scriptDir = $PSScriptRoot
$apiBaseUrl = if ($ApiUrl) { $ApiUrl.TrimEnd('/') } else { '' }
$installerHelperRoot = Join-Path $scriptDir 'lib\install'
$script:OpenPathInstallerCurrentPhase = 'startup'

if (-not (Test-Path "$scriptDir\lib\*.psm1")) {
    $parentDir = Split-Path $scriptDir -Parent
    if (Test-Path "$parentDir\windows\lib\*.psm1") {
        $scriptDir = "$parentDir\windows"
        $installerHelperRoot = Join-Path $scriptDir 'lib\install'
    }
    else {
        Write-Host "ERROR: Modules not found in $scriptDir\lib\" -ForegroundColor Red
        Write-Host 'ERROR: Ensure lib\*.psm1 files are in the same directory as the installer' -ForegroundColor Red
        exit 1
    }
}

. (Join-Path $scriptDir 'lib\internal\WindowsRoot.ps1')
$OpenPathRoot = Resolve-OpenPathWindowsRoot

. (Join-Path $installerHelperRoot 'Installer.Progress.ps1')
. (Join-Path $installerHelperRoot 'Installer.Plan.ps1')
. (Join-Path $installerHelperRoot 'Installer.Config.ps1')
. (Join-Path $installerHelperRoot 'Installer.Runtime.ps1')
. (Join-Path $installerHelperRoot 'Installer.Cleanup.ps1')
. (Join-Path $installerHelperRoot 'Installer.Dns.ps1')
. (Join-Path $installerHelperRoot 'Installer.Staging.ps1')
. (Join-Path $installerHelperRoot 'Installer.Enrollment.ps1')
. (Join-Path $installerHelperRoot 'Installer.Offline.ps1')
. (Join-Path $installerHelperRoot 'Installer.SmartAppControl.ps1')
. (Join-Path $installerHelperRoot 'Installer.SystemSupport.ps1')
. (Join-Path $installerHelperRoot 'Installer.Firefox.ps1')

$offlineMode = [bool]$OfflineConfigPath
$offlineConfigMode = 'EmbeddedToken'
$deferredPinMode = $false
$deferredEnrollmentPinValue = ''
$offlineEnrollmentExpiresAt = ''
if ($offlineMode) {
    if (-not (Test-Path $OfflineConfigPath)) {
        Write-Host "ERROR: Offline configuration not found: $OfflineConfigPath" -ForegroundColor Red
        exit 10
    }

    try {
        $offlineConfig = Read-OpenPathOfflineConfig -Path $OfflineConfigPath
    }
    catch {
        Write-Host "ERROR: Invalid offline configuration: $($_.Exception.Message)" -ForegroundColor Red
        exit 10
    }

    $apiBaseUrl = $offlineConfig.ApiUrl
    if ($offlineConfig.PSObject.Properties['ConfigMode'] -and [string]$offlineConfig.ConfigMode -eq 'Pin') {
        $offlineConfigMode = 'Pin'
    }

    if ($offlineConfigMode -eq 'EmbeddedToken') {
        $ClassroomId = $offlineConfig.ClassroomId
        $EnrollmentToken = $offlineConfig.EnrollmentToken
        if ($offlineConfig.EnrollmentTokenExpiresAt) {
            $offlineEnrollmentExpiresAt = $offlineConfig.EnrollmentTokenExpiresAt.ToString('o')
        }
        if (@($CaptivePortalDomains).Count -eq 0 -and @($offlineConfig.CaptivePortalDomains).Count -gt 0) {
            $CaptivePortalDomains = @($offlineConfig.CaptivePortalDomains)
        }
    }
    elseif (-not [string]::IsNullOrWhiteSpace($PinExchangeResultPath)) {
        if (-not (Test-Path -LiteralPath $PinExchangeResultPath -PathType Leaf)) {
            Write-Host 'ERROR: Enrollment PIN exchange result not found' -ForegroundColor Red
            exit 10
        }
        try {
            $pinResult = Get-Content -LiteralPath $PinExchangeResultPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            Write-Host 'ERROR: Enrollment PIN exchange result is invalid' -ForegroundColor Red
            exit 10
        }
        $ClassroomId = if ($pinResult.PSObject.Properties['classroomId']) { [string]$pinResult.classroomId } else { '' }
        $EnrollmentToken = if ($pinResult.PSObject.Properties['enrollmentToken']) { [string]$pinResult.enrollmentToken } else { '' }
        $offlineEnrollmentExpiresAt = if ($pinResult.PSObject.Properties['expiresAt']) { [string]$pinResult.expiresAt } else { '' }
        if ([string]::IsNullOrWhiteSpace($ClassroomId) -or [string]::IsNullOrWhiteSpace($EnrollmentToken) -or [string]::IsNullOrWhiteSpace($offlineEnrollmentExpiresAt)) {
            Write-Host 'ERROR: Enrollment PIN exchange result is incomplete' -ForegroundColor Red
            exit 10
        }
        if (@($CaptivePortalDomains).Count -eq 0 -and $pinResult.PSObject.Properties['captivePortalDomains'] -and $null -ne $pinResult.captivePortalDomains) {
            $CaptivePortalDomains = @($pinResult.captivePortalDomains | ForEach-Object { [string]$_ })
        }
    }
    else {
        if (-not [string]::IsNullOrWhiteSpace($DeferredEnrollmentPinPath)) {
            if (-not (Test-Path -LiteralPath $DeferredEnrollmentPinPath -PathType Leaf)) {
                Write-Host 'ERROR: Deferred enrollment PIN input not found' -ForegroundColor Red
                exit 10
            }
            try {
                $rawDeferredPin = (Get-Content -LiteralPath $DeferredEnrollmentPinPath -Raw -Encoding UTF8).Trim()
                if ($rawDeferredPin.StartsWith('{')) {
                    $pinObject = $rawDeferredPin | ConvertFrom-Json -ErrorAction Stop
                    if ($pinObject.PSObject.Properties['pin']) {
                        $rawDeferredPin = [string]$pinObject.pin
                    }
                }
                $deferredEnrollmentPinValue = $rawDeferredPin
            }
            catch {
                $deferredEnrollmentPinValue = ''
            }
            finally {
                Remove-Item -LiteralPath $DeferredEnrollmentPinPath -Force -ErrorAction SilentlyContinue
            }
        }
        elseif (-not [string]::IsNullOrWhiteSpace($EnrollmentPin)) {
            $deferredEnrollmentPinValue = $EnrollmentPin
        }

        $normalizedDeferredPin = ConvertTo-OpenPathNormalizedEnrollmentPin -Pin $deferredEnrollmentPinValue
        if ([string]::IsNullOrEmpty($normalizedDeferredPin)) {
            Write-Host 'ERROR: A valid enrollment PIN is required for this installer' -ForegroundColor Red
            exit 10
        }
        $deferredEnrollmentPinValue = $normalizedDeferredPin
        $deferredPinMode = $true
        $ClassroomId = ''
        $EnrollmentToken = ''
    }

    if (-not $PSBoundParameters.ContainsKey('InstallFirefoxIfMissing')) {
        $InstallFirefoxIfMissing = [bool]$offlineConfig.InstallFirefoxIfMissing
    }
    if (@($offlineConfig.ApprovedStudentBrowsers).Count -gt 0) {
        $ApprovedStudentBrowsers = @($offlineConfig.ApprovedStudentBrowsers)
    }
    if (-not $PSBoundParameters.ContainsKey('AppControlProfile') -and $offlineConfig.PSObject.Properties['AppControlProfile']) {
        $AppControlProfile = [string]$offlineConfig.AppControlProfile
    }
    if (-not $PSBoundParameters.ContainsKey('ApprovedApplicationCatalog') -and
        -not $PSBoundParameters.ContainsKey('ApprovedApplicationCatalogPath') -and
        $offlineConfig.PSObject.Properties['ApprovedApplicationCatalog']) {
        $ApprovedApplicationCatalog = $offlineConfig.ApprovedApplicationCatalog
    }
}

if ($ApprovedApplicationCatalogPath) {
    if (-not (Test-Path -LiteralPath $ApprovedApplicationCatalogPath -PathType Leaf)) {
        Write-InstallerError "ERROR: Approved application catalog not found: $ApprovedApplicationCatalogPath"
        throw "Approved application catalog not found: $ApprovedApplicationCatalogPath"
    }
    try {
        $ApprovedApplicationCatalog = Get-Content -LiteralPath $ApprovedApplicationCatalogPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-InstallerError "ERROR: Approved application catalog is not valid JSON: $($_.Exception.Message)"
        throw 'Approved application catalog is not valid JSON'
    }
}

if ($deferredPinMode) {
    $classroomModeRequested = $true
}
else {
    $enrollmentContext = Resolve-OpenPathInstallerEnrollmentContext `
        -ApiBaseUrl $apiBaseUrl `
        -Classroom $Classroom `
        -ClassroomId $ClassroomId `
        -RegistrationToken $RegistrationToken `
        -EnrollmentToken $EnrollmentToken `
        -Unattended:$Unattended

    $classroomModeRequested = [bool]$enrollmentContext.ClassroomModeRequested
    $RegistrationToken = [string]$enrollmentContext.RegistrationToken
    $EnrollmentToken = [string]$enrollmentContext.EnrollmentToken
}
$enforceManagedBrowserBoundary = [bool]$EnforceManagedBrowserBoundary
if ($classroomModeRequested -and $Unattended -and -not $PSBoundParameters.ContainsKey('EnforceManagedBrowserBoundary')) {
    $enforceManagedBrowserBoundary = $true
}
if ($offlineMode -and $offlineConfig.EnforceManagedBrowserBoundary -and -not $PSBoundParameters.ContainsKey('EnforceManagedBrowserBoundary')) {
    $enforceManagedBrowserBoundary = $true
}

if (-not $HealthApiSecret -and $env:OPENPATH_HEALTH_API_SECRET) {
    $HealthApiSecret = $env:OPENPATH_HEALTH_API_SECRET
}
if (-not $FirefoxExtensionId -and $env:OPENPATH_FIREFOX_EXTENSION_ID) {
    $FirefoxExtensionId = [string]$env:OPENPATH_FIREFOX_EXTENSION_ID
}
if (-not $FirefoxExtensionInstallUrl -and $env:OPENPATH_FIREFOX_EXTENSION_INSTALL_URL) {
    $FirefoxExtensionInstallUrl = [string]$env:OPENPATH_FIREFOX_EXTENSION_INSTALL_URL
}

if (($FirefoxExtensionId -and -not $FirefoxExtensionInstallUrl) -or ($FirefoxExtensionInstallUrl -and -not $FirefoxExtensionId)) {
    Write-InstallerError 'ERROR: -FirefoxExtensionId and -FirefoxExtensionInstallUrl must be provided together'
    throw '-FirefoxExtensionId and -FirefoxExtensionInstallUrl must be provided together'
}

function Get-OpenPathInstallerFailurePhase {
    $phase = $script:OpenPathInstallerCurrentPhase
    if ($phase -notin @('acrylic-install-local', 'enrollment-save-pending') -or -not $FailureStatusPath) {
        return $phase
    }

    try {
        $candidate = (Get-Content -LiteralPath $FailureStatusPath -Raw -ErrorAction Stop).Trim()
        if ($candidate -match '^[A-Za-z0-9-]{1,64}$') {
            return $candidate
        }
    }
    catch {
        # Failure diagnostics must never replace the original installer error.
    }

    return $phase
}

function Write-OpenPathInstallerRuntimeStatus {
    param([string]$Path = '')

    if (-not $Path) {
        return
    }

    try {
        $requiredLocalAccountsCommands = @(
            'Get-LocalGroup',
            'New-LocalGroup',
            'Get-LocalUser',
            'Get-LocalGroupMember',
            'Add-LocalGroupMember'
        )
        $missingLocalAccountsCommands = @(
            $requiredLocalAccountsCommands | Where-Object {
                -not (Get-Command -Name $_ -ErrorAction SilentlyContinue)
            }
        )
        $status = [pscustomobject][ordered]@{
            SchemaVersion = 1
            PowerShellProcessArchitecture = "$(8 * [IntPtr]::Size)-bit"
            LocalAccountsCapability = if ($missingLocalAccountsCommands.Count -eq 0) { 'available' } else { 'unavailable' }
            # Policy evaluation is not a desktop/reboot observation.  Only the
            # authorized disposable-client lane may replace this marker.
            DesktopRuntimeObservation = 'not-observed'
        }
        Write-OpenPathAtomicJsonFile -Path $Path -Data $status -Depth 3
    }
    catch {
        # Runtime evidence is secondary and must never replace installer behavior.
    }
}

function Set-OpenPathOfflinePayloadFailurePhase {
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

    $suffix = if ($message -match 'Offline payload verification failed \[((?:manifest|entry|missing|sha256|size|hash-io|size-io|io|failed)(?:-(?:repo|windows|runtime|extension|pinned|unknown)(?:-(?:command|parameter|null|access|not-found|other))?)?)\]') {
        $Matches[1]
    }
    else {
        'failed'
    }

    $script:OpenPathInstallerCurrentPhase = "offline-payload-verification-$suffix"
}

trap {
    $failurePhase = Get-OpenPathInstallerFailurePhase
    $failureCode = [string]$script:OpenPathInstallerFailureCode
    if (-not $failureCode -and $script:OpenPathAppControlDiagnostic -and $script:OpenPathAppControlDiagnostic.PSObject.Properties['ReasonCodes']) {
        $firstReason = [string](@($script:OpenPathAppControlDiagnostic.ReasonCodes) | Select-Object -First 1)
        if ($firstReason -match '^[A-Za-z0-9_-]{1,64}$') { $failureCode = $firstReason }
    }
    $sensitiveValues = @(Get-OpenPathInstallerSensitiveValues `
            -WhitelistUrl $WhitelistUrl `
            -EnrollmentToken $EnrollmentToken `
            -RegistrationToken $RegistrationToken `
            -HealthApiSecret $HealthApiSecret `
            -DeferredEnrollmentPin $deferredEnrollmentPinValue)
    $rawFailureMessage = if ($_.Exception) { [string]$_.Exception.Message } else { [string]$_ }
    $redactedFailureMessage = ConvertTo-OpenPathInstallerRedactedText -Text $rawFailureMessage -SensitiveValues $sensitiveValues
    $codeForLog = if ($failureCode) { $failureCode } else { 'none' }

    Write-OpenPathInstallerLogEntry `
        -OpenPathRoot $OpenPathRoot `
        -Level ERROR `
        -CreateLogDirectory:([bool]$script:OpenPathInstallerMutated) `
        -SensitiveValues $sensitiveValues `
        -Message "Install failed: phase=$failurePhase code=$codeForLog message=$redactedFailureMessage"

    $rollbackUnexpectedError = ''
    if ($script:OpenPathInstallerMutated) {
        try {
            Invoke-OpenPathInstallRollback -OpenPathRoot $OpenPathRoot | Out-Null
        }
        catch {
            $rollbackUnexpectedError = ConvertTo-OpenPathInstallerRedactedText -Text ([string]$_.Exception.Message) -SensitiveValues $sensitiveValues
            if (-not $script:OpenPathInstallRollbackResult) {
                $script:OpenPathInstallRollbackResult = [pscustomobject]@{
                    Attempted              = $true
                    Success                = $false
                    VerifiedNonOperational = $false
                    DnsRestored            = $false
                    Errors                 = @("dns: rollback exception: $rollbackUnexpectedError")
                }
            }
        }
        $rb = $script:OpenPathInstallRollbackResult
        $rbSuccess = if ($rb -and $rb.PSObject.Properties['Success']) { [bool]$rb.Success } else { $false }
        $rbVerified = if ($rb -and $rb.PSObject.Properties['VerifiedNonOperational']) { [bool]$rb.VerifiedNonOperational } else { $false }
        $rbDnsRestored = if ($rb -and $rb.PSObject.Properties['DnsRestored']) { [bool]$rb.DnsRestored } else { $false }
        $rbErrors = if ($rb -and $rb.PSObject.Properties['Errors'] -and @($rb.Errors).Count -gt 0) {
            ConvertTo-OpenPathInstallerRedactedText -Text (@($rb.Errors) -join '; ') -SensitiveValues $sensitiveValues
        }
        elseif ($rollbackUnexpectedError) {
            $rollbackUnexpectedError
        }
        else {
            'none'
        }
        Write-OpenPathInstallerLogEntry `
            -OpenPathRoot $OpenPathRoot `
            -Level ERROR `
            -CreateLogDirectory:$true `
            -SensitiveValues $sensitiveValues `
            -Message "Install rollback result: phase=$failurePhase code=$codeForLog success=$rbSuccess verifiedNonOperational=$rbVerified dnsRestored=$rbDnsRestored errors=$rbErrors"
    }

    Write-OpenPathInstallerFailureStatus `
        -Path $FailureStatusPath `
        -Phase $failurePhase `
        -Code $failureCode `
        -RollbackAttempted ([bool]$script:OpenPathInstallerMutated) `
        -RollbackResult $script:OpenPathInstallRollbackResult `
        -AppControlDiagnostic $script:OpenPathAppControlDiagnostic
    Write-InstallerError "ERROR: $redactedFailureMessage"
    if ($rollbackUnexpectedError) {
        Write-InstallerError "ERROR: Rollback also failed: $rollbackUnexpectedError"
    }
    exit 1
}

Write-OpenPathInstallerRuntimeStatus -Path $RuntimeStatusPath

$usesEnrollmentToken = [bool]$EnrollmentToken
$usesRegistrationToken = [bool]$RegistrationToken

$installerParameters = @{
    WhitelistUrl = $WhitelistUrl
    SkipAcrylic = [bool]$SkipAcrylic
    SkipPreflight = [bool]$SkipPreflight
    Classroom = $Classroom
    ApiUrl = $apiBaseUrl
    RegistrationToken = $RegistrationToken
    EnrollmentToken = $EnrollmentToken
    ClassroomId = $ClassroomId
    CaptivePortalDomains = @($CaptivePortalDomains)
    MachineName = $MachineName
    FirefoxExtensionId = $FirefoxExtensionId
    FirefoxExtensionInstallUrl = $FirefoxExtensionInstallUrl
    InstallFirefoxIfMissing = [bool]$InstallFirefoxIfMissing
    Unattended = [bool]$Unattended
    HealthApiSecret = $HealthApiSecret
    EnforceManagedBrowserBoundary = $enforceManagedBrowserBoundary
    ApprovedStudentBrowsers = @($ApprovedStudentBrowsers)
    BrowserCleanupMode = $BrowserCleanupMode
    TimingOutputPath = $TimingOutputPath
}
$installPlan = New-OpenPathInstallPlan -Parameters $installerParameters -OpenPathRoot $OpenPathRoot -ScriptDir $scriptDir
$script:installPlan = $installPlan
$script:OpenPathInstallPhaseResults = @()
$script:OpenPathInstallerMutated = $false
$script:OpenPathInstallerRollingBack = $false
$script:OpenPathInstallerFailureCode = ''
$script:OpenPathAppControlDiagnostic = $null


function Get-OpenPathInstallerConfigValue {
    param(
        [AllowNull()]
        [object]$Config,

        [Parameter(Mandatory = $true)]
        [string]$PropertyName,

        [AllowNull()]
        [object]$DefaultValue = $null
    )

    # `New-OpenPathInstallerConfig` returns an [ordered] dictionary, which is an
    # IDictionary but not a Hashtable, and dictionary keys are not exposed
    # through PSObject.Properties. Look the key up through IDictionary first so
    # the configured AppControl profile/mode is never replaced by a default.
    if ($Config -is [System.Collections.IDictionary]) {
        if ($Config.Contains($PropertyName)) { return $Config[$PropertyName] }
        return $DefaultValue
    }
    if ($Config -and $Config.PSObject.Properties[$PropertyName]) {
        return $Config.PSObject.Properties[$PropertyName].Value
    }

    return $DefaultValue
}

if ($VerbosePreference -eq 'Continue') {
    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host '  OpenPath DNS para Windows - Instalador' -ForegroundColor Cyan
    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host ''
    if ($classroomModeRequested) {
        Write-Host 'Classroom mode: enabled'
        if ($Classroom) { Write-Host "Classroom: $Classroom" }
        if ($ClassroomId) { Write-Host "Classroom ID: $ClassroomId" }
        Write-Host "API URL: $apiBaseUrl"
        if ($usesEnrollmentToken) {
            Write-Host 'Enrollment auth: enrollment token'
        }
        elseif ($usesRegistrationToken) {
            Write-Host 'Enrollment auth: registration token'
        }
        if ($HealthApiSecret) { Write-Host 'Health API secret: configured' }
        if ($FirefoxExtensionId -and $FirefoxExtensionInstallUrl) {
            Write-Host 'Firefox signed extension: configured via install URL'
        }
    }
    elseif ($WhitelistUrl) {
        Write-Host "URL: $WhitelistUrl"
    }
    else {
        Write-Host 'Mode: Standalone (no whitelist URL configured)'
    }

    if (-not $classroomModeRequested -and $FirefoxExtensionId -and $FirefoxExtensionInstallUrl) {
        Write-Host 'Firefox signed extension: configured via install URL'
    }
    Write-Host "Managed browser boundary: $enforceManagedBrowserBoundary"
    Write-Host "Browser cleanup mode: $BrowserCleanupMode"
    Write-Host ''
}

Write-InstallerNotice 'Browser cleanup is hygiene. Application allowlist is the enforcement boundary.'

if ($WhatIfPreference) {
    $PSCmdlet.ShouldProcess('OpenPath install root', 'Create install directories') | Out-Null
    $PSCmdlet.ShouldProcess('OpenPath runtime', 'Copy modules and scripts') | Out-Null
    $PSCmdlet.ShouldProcess("$OpenPathRoot\data\config.json", 'Write installer configuration') | Out-Null
    $PSCmdlet.ShouldProcess('Existing OpenPath installation', 'Remove before reinstall while keeping Acrylic and logs') | Out-Null
    if ($BrowserCleanupMode -ne 'Disabled') {
        $PSCmdlet.ShouldProcess('Browser cleanup inventory', "Report unmanaged browsers with $BrowserCleanupMode mode") | Out-Null
    }
    $PSCmdlet.ShouldProcess('All browsers', 'Configure browser policies') | Out-Null
    if ($enforceManagedBrowserBoundary) {
        $PSCmdlet.ShouldProcess('Windows AppLocker', 'Configure OpenPath non-admin app control in Enforced mode') | Out-Null
    }
    exit 0
}

$script:OpenPathSystemSupportResult = $null
$phaseResult = Invoke-OpenPathPlannedPhase -Name 'system-support' -Action {
    $support = Test-OpenPathInstallerSystemSupport `
        -AppControlRequired:$enforceManagedBrowserBoundary `
        -OpenPathRoot $OpenPathRoot
    Set-Variable -Name OpenPathSystemSupportResult -Scope Script -Value $support
    if (-not $support.Supported) {
        $script:OpenPathInstallerFailureCode = [string]$support.ReasonCode
        throw "This Windows installation cannot enforce application control ($($support.ReasonCode)). No changes were made."
    }
    if ($support.WarningCode) {
        Write-InstallerWarning "  WARNING: AppLocker pre-check reported $($support.WarningCode); continuing with web filtering while application blocking may not enforce."
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'existing-install-cleanup' -Action {
    $scriptDir = Copy-OpenPathInstallerSourceForReinstall `
        -ScriptDir $scriptDir `
        -OpenPathRoot $OpenPathRoot
    $installerHelperRoot = Join-Path $scriptDir 'lib\install'

    if (Test-OpenPathExistingInstallation -OpenPathRoot $OpenPathRoot) {
        $script:OpenPathInstallerMutated = $true
    }
    Invoke-OpenPathInstallerExistingInstallCleanup `
        -OpenPathRoot $OpenPathRoot `
        -KeepAcrylic `
        -KeepLogs | Out-Null
}
if (-not $phaseResult.Success) {
    Write-InstallerError "ERROR: Existing OpenPath cleanup failed: $($phaseResult.Error.Message)"
    throw 'Existing OpenPath cleanup failed'
}

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'preflight' -Action {
    if ($SkipPreflight) {
        Write-InstallerVerbose '[Preflight] Omitido por -SkipPreflight'
    }
    else {
        $validationScript = Join-Path $scriptDir 'scripts\Pre-Install-Validation.ps1'
        if (Test-Path $validationScript) {
            $validationOutput = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $validationScript 2>&1
            if ($LASTEXITCODE -ne 0) {
                $validationOutput |
                    Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                    ForEach-Object { Write-InstallerError "$_" }
                Write-InstallerError 'ERROR: Pre-install validation failed'
                throw 'Pre-install validation failed'
            }
            if ($VerbosePreference -eq 'Continue') {
                $validationOutput | ForEach-Object { Write-Verbose "$_" }
            }
            Write-InstallerVerbose '[Preflight] Validacion completada'
        }
        else {
            Write-InstallerWarning '[Preflight] Omitido: paquete sin script de validacion previa'
        }
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

# Phase 8e E1: Smart App Control decision, before any unsigned binary runs
# (Acrylic install, native host compilation). SAC can block the unsigned
# native host now or after Windows enforces it; there is no per-app bypass.
# The step only changes SAC on an explicit administrator decision.
$smartAppControlOutcome = $null
$phaseResult = Invoke-OpenPathPlannedPhase -Name 'smart-app-control' -Action {
    $outcome = Invoke-OpenPathSmartAppControlStep `
        -Unattended:$Unattended `
        -DisableSmartAppControl:$DisableSmartAppControl `
        -OpenPathRoot $OpenPathRoot
    Set-Variable -Name smartAppControlOutcome -Scope Script -Value $outcome
    Write-InstallerVerbose "  Smart App Control decision: previous=$($outcome.PreviousState) action=$($outcome.Action) result=$($outcome.Result) rebootRequired=$($outcome.RebootRequired) at=$($outcome.DecidedAtUtc)"
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

# After the cleanup, so a previous OpenPath no longer filters the download, and
# before the first change, so on a new computer a failure leaves nothing to undo.
if ($InstallFirefoxIfMissing) {
    $phaseResult = Invoke-OpenPathPlannedPhase -Name 'firefox-install' -Action {
        Start-OpenPathInstallTimedStep -Name 'firefox-install'
        $firefoxInstall = Install-OpenPathFirefoxIfMissing
        if ($firefoxInstall.Status -ne 'failed') {
            Complete-OpenPathInstallTimedStep -Name 'firefox-install'
            Write-InstallerVerbose "  Firefox $($firefoxInstall.Status): $($firefoxInstall.Path)"
            return
        }

        # Without Firefox the install cannot finish, not even one that enrolls
        # later: app control validates its rules against an existing Firefox.
        # Stopping here names the cause and leaves nothing to roll back.
        Complete-OpenPathInstallTimedStep -Name 'firefox-install' -Status 'failed' -ErrorMessage $firefoxInstall.ReasonCode
        $script:OpenPathInstallerFailureCode = [string]$firefoxInstall.ReasonCode
        throw $firefoxInstall.Message
    }
    Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult
}

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'directories' -Action {
    if ($PSCmdlet.ShouldProcess('OpenPath install root', 'Create install directories')) {
        Initialize-OpenPathInstallDirectories -OpenPathRoot $OpenPathRoot
        $script:OpenPathInstallerMutated = $true
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'runtime' -Action {
    if ($PSCmdlet.ShouldProcess('OpenPath runtime', 'Copy modules and scripts')) {
        Copy-OpenPathInstallerRuntime `
            -OpenPathRoot $OpenPathRoot `
            -ScriptDir $scriptDir `
            -RequireCompleteStaging:$offlineMode `
            -FirefoxExtensionId $FirefoxExtensionId `
            -FirefoxExtensionInstallUrl $FirefoxExtensionInstallUrl
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

if ($offlineMode) {
    $offlineManifestPath = Join-Path $scriptDir 'payload-manifest.json'
    $phaseResult = Invoke-OpenPathPlannedPhase -Name 'offline-payload-verification' -Action {
        Start-OpenPathInstallTimedStep -Name 'offline-payload-verification'
        try {
            Assert-OpenPathOfflinePayloadManifest `
                -ManifestPath $offlineManifestPath `
                -StagingRoot $scriptDir
        }
        catch {
            Set-OpenPathOfflinePayloadFailurePhase -ErrorRecord $_
            throw
        }
        Complete-OpenPathInstallTimedStep -Name 'offline-payload-verification'
    }
    Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult
}

Import-Module "$OpenPathRoot\lib\Common.psm1" -Force -Global
Import-Module "$OpenPathRoot\lib\RequestSetup.State.psm1" -Force -Global
Import-Module "$OpenPathRoot\lib\Firewall.psm1" -Force -Global
Import-Module "$OpenPathRoot\lib\AppControl.psm1" -Force -Global -ErrorAction Stop
$script:OpenPathAppControlCommands = @{
    Set = Get-Command -Name 'AppControl\Set-OpenPathNonAdminAppControl' -ErrorAction Stop
    Test = Get-Command -Name 'AppControl\Test-OpenPathNonAdminAppControlActive' -ErrorAction Stop
    Remove = Get-Command -Name 'AppControl\Remove-OpenPathNonAdminAppControl' -ErrorAction Stop
    Sync = Get-Command -Name 'AppControl\Sync-OpenPathRestrictedGroup' -ErrorAction Stop
}
. (Join-Path $OpenPathRoot 'lib\internal\AppControl.Posture.ps1')

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'configuration' -Action {
    $primaryDNS = Get-InstallerPrimaryDNS
    $agentVersion = Get-OpenPathInstallerAgentVersion -ScriptDir $scriptDir
    if (-not (Test-OpenPathApplicationApprovalCatalog -Profile $AppControlProfile -Catalog $ApprovedApplicationCatalog)) {
        throw "Application approval catalog is invalid for AppControl profile '$AppControlProfile'"
    }
    $config = New-OpenPathInstallerConfig `
        -WhitelistUrl $WhitelistUrl `
        -AgentVersion $agentVersion `
        -PrimaryDNS $primaryDNS `
        -ApiBaseUrl $apiBaseUrl `
        -Classroom $Classroom `
        -ClassroomId $ClassroomId `
        -CaptivePortalDomains $CaptivePortalDomains `
        -HealthApiSecret $HealthApiSecret `
        -FirefoxExtensionId $FirefoxExtensionId `
        -FirefoxExtensionInstallUrl $FirefoxExtensionInstallUrl `
        -EnforceManagedBrowserBoundary:$enforceManagedBrowserBoundary `
        -ApprovedStudentBrowsers $ApprovedStudentBrowsers `
        -AppControlProfile $AppControlProfile `
        -ApprovedApplicationCatalog $ApprovedApplicationCatalog `
        -BrowserCleanupMode $BrowserCleanupMode `
        -SmartAppControl $script:smartAppControlOutcome
    if ($PSCmdlet.ShouldProcess("$OpenPathRoot\data\config.json", 'Write installer configuration')) {
        Write-OpenPathAtomicJsonFile -Path "$OpenPathRoot\data\config.json" -Data $config -Depth 10
    }
    # Phase 8e E1: the SAC decision is a durable record (previous state,
    # action, result and date) in the product log and in the config above.
    Write-OpenPathSmartAppControlDecision -Outcome $script:smartAppControlOutcome
    Set-Variable -Name primaryDNS -Scope Script -Value $primaryDNS
    Set-Variable -Name agentVersion -Scope Script -Value $agentVersion
    Set-Variable -Name config -Scope Script -Value $config
    Write-InstallerVerbose "  DNS upstream: $primaryDNS"
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

Import-Module "$OpenPathRoot\lib\DNS.psm1" -Force -Global
Import-Module "$OpenPathRoot\lib\Browser.psm1" -Force -Global
Import-Module "$OpenPathRoot\lib\Services.psm1" -Force -Global
$deferLocalDnsUntilRemoteBootstrap = $classroomModeRequested -or [bool]$WhitelistUrl

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'acrylic' -Action {
    Start-OpenPathInstallTimedStep -Name 'acrylic'
    if (-not $SkipAcrylic) {
        $script:OpenPathInstallerCurrentPhase = 'acrylic-detect-existing'
        if (Test-AcrylicInstalled) {
            Write-InstallerVerbose '  Acrylic ya instalado'
            $script:OpenPathInstallerCurrentPhase = 'acrylic-ensure-service'
            if ($WhatIfPreference -or (Ensure-AcrylicService -Start)) {
                Write-InstallerVerbose '  Servicio Acrylic listo'
            }
            else {
                throw 'Acrylic is installed but the AcrylicDNSProxySvc service could not be registered or started'
            }
        }
        elseif ($offlineMode) {
            $script:OpenPathInstallerCurrentPhase = 'acrylic-resolve-manifest'
            $acrylicEntry = Get-OpenPathOfflineManifestEntry `
                -ManifestPath $offlineManifestPath `
                -RelativePath 'payloads/acrylic/Acrylic-Portable.zip'
            $script:OpenPathInstallerCurrentPhase = 'acrylic-install-local'
            $installed = Install-AcrylicDNSFromLocalSource `
                -AcrylicZipPath (Join-Path $scriptDir $acrylicEntry.path) `
                -ExpectedSha256 $acrylicEntry.sha256 `
                -FailureStatusPath $FailureStatusPath `
                -WhatIf:$WhatIfPreference
            $script:OpenPathInstallerCurrentPhase = 'acrylic-ensure-service'
            if ($installed -and ($WhatIfPreference -or ((Test-AcrylicInstalled) -and (Ensure-AcrylicService -Start)))) {
                Write-InstallerVerbose '  Acrylic instalado desde el paquete offline'
            }
            else {
                throw 'Local Acrylic installation failed or did not produce a running AcrylicDNSProxySvc service'
            }
        }
        else {
            $installed = Install-AcrylicDNS -WhatIf:$WhatIfPreference
            if ($installed -and ($WhatIfPreference -or ((Test-AcrylicInstalled) -and (Ensure-AcrylicService -Start)))) {
                Write-InstallerVerbose '  Acrylic instalado'
            }
            else {
                throw 'Acrylic installation failed or did not produce a running AcrylicDNSProxySvc service'
            }
        }
    }
    else {
        Write-InstallerWarning '  Acrylic installation skipped'
    }
    Complete-OpenPathInstallTimedStep -Name 'acrylic'
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'acrylic-configuration' -Action {
    Start-OpenPathInstallTimedStep -Name 'acrylic-configuration'
    if ($SkipAcrylic) {
        Write-InstallerWarning '  Acrylic configuration skipped by -SkipAcrylic'
    }
    else {
        $acrylicConfigurationApplied = Set-AcrylicConfiguration -CaptivePortalDomains $CaptivePortalDomains -WhatIf:$WhatIfPreference
        if (-not ($WhatIfPreference -or $acrylicConfigurationApplied)) {
            throw 'Acrylic configuration failed'
        }
    }
    Complete-OpenPathInstallTimedStep -Name 'acrylic-configuration'
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'local-dns' -Action {
    Start-OpenPathInstallTimedStep -Name 'local-dns'
    if ($offlineMode) {
        Write-InstallerVerbose '  DNS local se activara tras completar el enrolamiento diferido'
    }
    elseif ($deferLocalDnsUntilRemoteBootstrap) {
        Write-InstallerVerbose '  DNS local se activara tras descargar y aplicar la primera whitelist'
        Ensure-InstallerRemoteBootstrapDns -ApiBaseUrl $apiBaseUrl -PrimaryDNS $primaryDNS -WhatIf:$WhatIfPreference | Out-Null
        Write-InstallerVerbose '  DNS remoto verificado para enrollment'
    }
    else {
        Set-LocalDNS -WhatIf:$WhatIfPreference
        Write-InstallerVerbose '  DNS configurado a 127.0.0.1'
    }
    Complete-OpenPathInstallTimedStep -Name 'local-dns'
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$machineRegistered = 'NOT_REQUESTED'
$enrollmentError = ''
if ($classroomModeRequested) {
    $phaseResult = Invoke-OpenPathPlannedPhase -Name 'enrollment' -Action {
        Start-OpenPathInstallTimedStep -Name 'enrollment'
        if ($deferredPinMode) {
            $script:OpenPathInstallerCurrentPhase = 'enrollment-save-pending'
            Save-OpenPathPendingEnrollmentState `
                -OpenPathRoot $OpenPathRoot `
                -ApiUrl $apiBaseUrl `
                -Mode 'pin' `
                -EnrollmentPin $deferredEnrollmentPinValue `
                -FailureStatusPath $FailureStatusPath
            $script:OpenPathInstallerCurrentPhase = 'enrollment-pending-saved'
            $deferredEnrollmentPinValue = ''
            Set-Variable -Name deferredEnrollmentPinValue -Scope Script -Value ''
            $machineRegistered = 'PENDING'
            Set-Variable -Name machineRegistered -Scope Script -Value $machineRegistered
            Complete-OpenPathInstallTimedStep -Name 'enrollment' -Status $machineRegistered
            Write-InstallerWarning '  Enrollment deferred offline; encrypted classroom PIN saved and retry scheduled on next startup with connectivity.'
        }
        else {
            $script:OpenPathInstallerCurrentPhase = 'enrollment-attempt'
            $enrollmentResult = Invoke-OpenPathInstallerEnrollment `
                -OpenPathRoot $OpenPathRoot `
                -ApiBaseUrl $apiBaseUrl `
                -Classroom $Classroom `
                -ClassroomId $ClassroomId `
                -EnrollmentToken $EnrollmentToken `
                -RegistrationToken $RegistrationToken `
                -MachineName $MachineName `
                -Unattended:$Unattended

            $machineRegistered = [string]$enrollmentResult.MachineRegistered
            if ($enrollmentResult.PSObject.Properties['EnrollmentError'] -and $enrollmentResult.EnrollmentError) {
                $enrollmentError = [string]$enrollmentResult.EnrollmentError
            }
            if ($enrollmentResult.WhitelistUrl) {
                $WhitelistUrl = [string]$enrollmentResult.WhitelistUrl
            }
            Set-Variable -Name machineRegistered -Scope Script -Value $machineRegistered
            Set-Variable -Name enrollmentError -Scope Script -Value $enrollmentError
            Set-Variable -Name WhitelistUrl -Scope Script -Value $WhitelistUrl
            Complete-OpenPathInstallTimedStep -Name 'enrollment' -Status $machineRegistered

            if ($classroomModeRequested -and $Unattended -and $machineRegistered -ne 'REGISTERED') {
                if ($offlineMode) {
                    $script:OpenPathInstallerCurrentPhase = 'enrollment-save-pending'
                    Save-OpenPathPendingEnrollmentState `
                        -OpenPathRoot $OpenPathRoot `
                        -ApiUrl $apiBaseUrl `
                        -Mode 'token' `
                        -ClassroomId $ClassroomId `
                        -EnrollmentToken $EnrollmentToken `
                        -ExpiresAt $offlineEnrollmentExpiresAt `
                        -FailureStatusPath $FailureStatusPath
                    $script:OpenPathInstallerCurrentPhase = 'enrollment-pending-saved'
                    $machineRegistered = 'PENDING'
                    Set-Variable -Name machineRegistered -Scope Script -Value $machineRegistered
                    Write-InstallerWarning '  Enrollment deferred; pending state saved and retry scheduled on next startup with connectivity.'
                }
                else {
                    Write-InstallerError 'ERROR: Classroom enrollment did not complete; domain requests will not be configured.'
                    if ($enrollmentError) {
                        Write-InstallerError "  $enrollmentError"
                    }
                    throw 'Classroom enrollment did not complete'
                }
            }
        }
    }
    Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult
}

$nativeHostRegistered = $false
$nativeHostRequestSetup = $null
$phaseResult = Invoke-OpenPathPlannedPhase -Name 'native-host' -Action {
    try {
        Import-Module "$OpenPathRoot\lib\RequestSetup.State.psm1" -Force -Global
        $nativeHostConfig = Get-OpenPathConfig
        $nativeHostRequestSetup = Get-OpenPathRequestSetupState -Config $nativeHostConfig
        if ($PSCmdlet.ShouldProcess('Firefox native messaging host', 'Register OpenPath native host after enrollment')) {
            $nativeHostRegistered = Register-OpenPathFirefoxNativeHost -Config $nativeHostConfig -ClearWhitelist
        }
        Set-Variable -Name nativeHostRegistered -Scope Script -Value $nativeHostRegistered
        Set-Variable -Name nativeHostRequestSetup -Scope Script -Value $nativeHostRequestSetup
        if ($classroomModeRequested -and (-not $nativeHostRegistered -or -not $nativeHostRequestSetup.Ready)) {
            $requestSetupMessage = if ($nativeHostRequestSetup -and $nativeHostRequestSetup.DiagnosticMessage) {
                [string]$nativeHostRequestSetup.DiagnosticMessage
            }
            else {
                'OpenPath request setup is incomplete.'
            }
            Write-InstallerWarning "  WARNING: Firefox native host registration incomplete after enrollment. $requestSetupMessage"
        }
    }
    catch {
        Write-InstallerWarning "  WARNING: Could not register Firefox native host after enrollment: $_"
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$pendingEnrollment = ($machineRegistered -eq 'PENDING')
if ($classroomModeRequested -and $Unattended -and -not $pendingEnrollment -and (-not $nativeHostRegistered -or -not $nativeHostRequestSetup -or -not $nativeHostRequestSetup.Ready)) {
    Write-InstallerError 'ERROR: Firefox native host registration incomplete; domain requests will not be configured.'
    throw 'Firefox native host registration incomplete'
}

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'first-update' -Action {
    Start-OpenPathInstallTimedStep -Name 'first-update'
    Invoke-OpenPathInstallerFirstUpdate `
        -OpenPathRoot $OpenPathRoot `
        -ClassroomModeRequested:$classroomModeRequested `
        -MachineRegistered $machineRegistered
    Complete-OpenPathInstallTimedStep -Name 'first-update'
    Restore-OpenPathInstallerConfigIfMissing `
        -OpenPathRoot $OpenPathRoot `
        -Config $config
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

if ($PSCmdlet.ShouldProcess('OpenPath tray', 'Compile and register the tray icon')) {
    try {
        $trayBuildPath = Join-Path $OpenPathRoot 'lib\internal\Tray.Build.ps1'
        if (Test-Path -LiteralPath $trayBuildPath -PathType Leaf) {
            . $trayBuildPath
        }
        if (Get-Command -Name 'Invoke-OpenPathTrayEnsure' -ErrorAction SilentlyContinue) {
            $trayBrandName = 'OpenPath'
            try {
                $trayConfig = Get-OpenPathConfig
                if (Get-Command -Name 'Get-OpenPathBrandName' -ErrorAction SilentlyContinue) {
                    $trayBrandName = Get-OpenPathBrandName -Config $trayConfig
                }
            }
            catch {
                $trayBrandName = 'OpenPath'
            }
            $null = Invoke-OpenPathTrayEnsure -OpenPathRoot $OpenPathRoot -BrandName $trayBrandName
        }
    }
    catch {
        Write-InstallerWarning "  WARNING: OpenPath tray build failed (non-blocking): $_"
    }
}

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'scheduled-tasks' -Action {
    Start-OpenPathInstallTimedStep -Name 'scheduled-tasks'
    Register-OpenPathTask -OpenPathRoot $OpenPathRoot -UpdateIntervalMinutes 5 -WatchdogIntervalMinutes 1 -WhatIf:$WhatIfPreference
    Write-InstallerVerbose '  Tareas registradas'
    Complete-OpenPathInstallTimedStep -Name 'scheduled-tasks'
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'app-control' -Action {
    try {
        Start-OpenPathInstallTimedStep -Name 'app-control'
        $appControlIntent = Get-OpenPathInstallerAppControlIntent -OpenPathRoot $OpenPathRoot -FallbackConfig $config
        $enableNonAdminAppControl = [bool]$appControlIntent.Required
        $nonAdminAppControlMode = [string]$appControlIntent.Mode
        $classroomApplications = @($appControlIntent.ClassroomApplications)
        $approvedStudentBrowsers = @($config.approvedStudentBrowsers)
        $appControlProfile = [string](Get-OpenPathInstallerConfigValue -Config $config -PropertyName 'appControlProfile' -DefaultValue 'ManagedBrowserCompatibility')
        $approvedApplicationCatalog = Get-OpenPathInstallerConfigValue -Config $config -PropertyName 'approvedApplicationCatalog' -DefaultValue $null
        if ($enableNonAdminAppControl) {
            $appControlDiagnosticPath = if ($FailureStatusPath) { "$FailureStatusPath.appcontrol.json" } else { '' }
            $appControlSetParameters = @{}
            if ($script:OpenPathAppControlCommands.Set.Parameters -and $script:OpenPathAppControlCommands.Set.Parameters.ContainsKey('EnforceMsiRules')) {
                $appControlSetParameters['EnforceMsiRules'] = [bool]$appControlIntent.MsiRulesEnabled
            }
            if ($script:OpenPathAppControlCommands.Set.Parameters -and $script:OpenPathAppControlCommands.Set.Parameters.ContainsKey('EnforceDllRules')) {
                $appControlSetParameters['EnforceDllRules'] = [bool]$appControlIntent.DllRulesEnabled
            }
            $appControlApplied = [bool](& $script:OpenPathAppControlCommands.Set `
                    -OpenPathRoot $OpenPathRoot `
                    -Mode $nonAdminAppControlMode `
                    -ApprovedBrowsers $approvedStudentBrowsers `
                    -Profile $appControlProfile `
                    -ApplicationCatalog $approvedApplicationCatalog `
                    -ClassroomApplications $classroomApplications `
                    -DiagnosticStatusPath $appControlDiagnosticPath `
                    @appControlSetParameters `
                    -WhatIf:$WhatIfPreference)
            if ($appControlDiagnosticPath -and (Test-Path -LiteralPath $appControlDiagnosticPath -PathType Leaf)) {
                try {
                    $script:OpenPathAppControlDiagnostic = Get-Content -LiteralPath $appControlDiagnosticPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
                }
                catch {
                    # Diagnostic transport must never replace the AppControl result.
                }
            }
            if (-not $appControlApplied) {
                throw 'Set-OpenPathNonAdminAppControl did not apply the required AppControl boundary.'
            }
            $appControlTestParameters = @{}
            if ($script:OpenPathAppControlCommands.Test.Parameters -and $script:OpenPathAppControlCommands.Test.Parameters.ContainsKey('EnforceMsiRules')) {
                $appControlTestParameters['EnforceMsiRules'] = [bool]$appControlIntent.MsiRulesEnabled
            }
            if ($script:OpenPathAppControlCommands.Test.Parameters -and $script:OpenPathAppControlCommands.Test.Parameters.ContainsKey('EnforceDllRules')) {
                $appControlTestParameters['EnforceDllRules'] = [bool]$appControlIntent.DllRulesEnabled
            }
            if (-not (& $script:OpenPathAppControlCommands.Test `
                        -Mode $nonAdminAppControlMode `
                        -ApprovedBrowsers $approvedStudentBrowsers `
                        -Profile $appControlProfile `
                        -ApplicationCatalog $approvedApplicationCatalog `
                        -ClassroomApplications $classroomApplications `
                        @appControlTestParameters)) {
                throw 'OpenPath AppControl boundary did not validate after installation.'
            }

            if ($script:OpenPathAppControlDiagnostic) {
                $script:OpenPathAppControlDiagnostic.AppControlCommitState = 'committed'
            }
            if (Get-Command -Name 'Sync-OpenPathWindowsInstallerPolicy' -ErrorAction SilentlyContinue) {
                $installerPolicyOutcome = Sync-OpenPathWindowsInstallerPolicy -Mode $nonAdminAppControlMode -PassThru -WhatIf:$WhatIfPreference
                if ($installerPolicyOutcome -and $installerPolicyOutcome.FailureCode) {
                    Write-InstallerWarning "  WARNING: Windows Installer hardening policy was not applied ($($installerPolicyOutcome.FailureCode))"
                }
            }
            if (Get-Command -Name 'Sync-OpenPathSafeBootAppControl' -ErrorAction SilentlyContinue) {
                $safeBootOutcome = Sync-OpenPathSafeBootAppControl -Config $config -PassThru -WhatIf:$WhatIfPreference
                if ($safeBootOutcome -and $safeBootOutcome.FailureCode) {
                    Write-InstallerWarning "  WARNING: SafeBoot AppControl keys were not applied ($($safeBootOutcome.FailureCode))"
                }
            }
            Write-InstallerVerbose '  AppControl security boundary committed'
        }
        else {
            if (& $script:OpenPathAppControlCommands.Test) {
                & $script:OpenPathAppControlCommands.Remove -OpenPathRoot $OpenPathRoot -Confirm:$false -WhatIf:$WhatIfPreference | Out-Null
                Write-InstallerVerbose '  Stale OpenPath AppLocker rules removed'
            }
            if (Get-Command -Name 'Remove-OpenPathWindowsInstallerPolicy' -ErrorAction SilentlyContinue) {
                Remove-OpenPathWindowsInstallerPolicy -WhatIf:$WhatIfPreference | Out-Null
            }
            if (Get-Command -Name 'Remove-OpenPathSafeBootAppControl' -ErrorAction SilentlyContinue) {
                Remove-OpenPathSafeBootAppControl -WhatIf:$WhatIfPreference | Out-Null
            }
            Write-InstallerVerbose '  Managed browser boundary disabled; AppLocker boundary not applied'
        }
        Complete-OpenPathInstallTimedStep -Name 'app-control'
    }
    catch {
        Complete-OpenPathInstallTimedStep -Name 'app-control' -Status 'failed' -ErrorMessage ([string]$_)
        Write-InstallerError "ERROR: Could not configure required AppLocker boundary for non-admin users: $_"
        throw
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'firefox-managed-extension-ready' -Action {
    try {
        Start-OpenPathInstallTimedStep -Name 'firefox-managed-extension-ready'
        $firefoxReadyConfig = Get-OpenPathConfig
        if ($classroomModeRequested -and -not $pendingEnrollment) {
            # A forced Group Policy refresh first, so the readiness check sees the effective
            # policy (local GPO plus any domain GPO or MDM) rather than a stale snapshot.
            if (Get-Command -Name Invoke-OpenPathPolicyRefresh -ErrorAction SilentlyContinue) {
                $policyRefresh = Invoke-OpenPathPolicyRefresh -Force -TimeoutSeconds 120
                Write-InstallerVerbose "  Group Policy refresh: ExitCode=$($policyRefresh.ExitCode) DurationMs=$($policyRefresh.DurationMs)"
                if ($policyRefresh.ExitCode -ne 0) {
                    Write-InstallerWarning "  WARNING: Group Policy refresh did not complete cleanly (ExitCode=$($policyRefresh.ExitCode)); some policies may require a restart; readiness will decide"
                }
            }
            else {
                Write-InstallerWarning '  WARNING: Invoke-OpenPathPolicyRefresh is not available; Firefox readiness is checked without a forced Group Policy refresh'
            }
            $firefoxReady = Test-OpenPathFirefoxManagedExtensionReady -Config $firefoxReadyConfig
            if (-not $firefoxReady.Ready) {
                Complete-OpenPathInstallTimedStep -Name 'firefox-managed-extension-ready' -Status 'failed' -ErrorMessage ([string]$firefoxReady.FailureCode)
                Write-InstallerError 'ERROR: Firefox managed extension policy is not ready after installation.'
                Write-InstallerError "  Failure: $($firefoxReady.FailureCode)"
                Write-InstallerError "  $($firefoxReady.Message)"
                throw "Firefox managed extension policy is not ready after installation: $($firefoxReady.FailureCode)"
            }
        }
        Complete-OpenPathInstallTimedStep -Name 'firefox-managed-extension-ready'
    }
    catch {
        Complete-OpenPathInstallTimedStep -Name 'firefox-managed-extension-ready' -Status 'failed' -ErrorMessage ([string]$_)
        if ($classroomModeRequested -and -not $pendingEnrollment) {
            Write-InstallerError 'ERROR: Firefox managed extension policy is not ready after installation.'
            Write-InstallerError "  $_"
            throw 'Firefox managed extension readiness validation failed'
        }

        Write-InstallerWarning "  WARNING: Could not validate Firefox managed extension readiness: $_"
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'realtime-updates' -Action {
    Start-OpenPathInstallTimedStep -Name 'realtime-updates'
    Start-OpenPathInstallerRealtimeUpdates `
        -ClassroomModeRequested:$classroomModeRequested `
        -MachineRegistered $machineRegistered | Out-Null
    Complete-OpenPathInstallTimedStep -Name 'realtime-updates'
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedWarningPhase -Name 'browser-inventory' -Action {
    if ($BrowserCleanupMode -eq 'Disabled') {
        Write-InstallerVerbose '  Browser cleanup reporting disabled'
    }
    elseif ($PSCmdlet.ShouldProcess('Browser cleanup inventory', "Report unmanaged browsers with $BrowserCleanupMode mode")) {
        Invoke-OpenPathInstallTimedStep -Name 'browser-inventory' -ScriptBlock {
            try {
                $browserInventoryMode = if ($BrowserCleanupMode -eq 'RemoveKnownInstallers') { 'RemoveKnownInstallers' } else { 'ReportOnly' }
                $browserInventory = Get-OpenPathBrowserInventory -Mode $browserInventoryMode
                $unmanagedCount = @($browserInventory.UnmanagedBrowsers).Count + @($browserInventory.PortableBrowserRisks).Count
                $removalCandidateCount = @($browserInventory.RemovalCandidates).Count
                Write-InstallerVerbose "  Browser cleanup report: $unmanagedCount unmanaged finding(s), $removalCandidateCount removable known installer candidate(s)"
                if ($BrowserCleanupMode -eq 'RemoveKnownInstallers' -and $removalCandidateCount -gt 0) {
                    Write-InstallerWarning '  WARNING: RemoveKnownInstallers reports candidates only; automatic browser uninstall is not enabled in this release.'
                }
            }
            catch {
                Write-InstallerWarning "  WARNING: Could not generate browser report: $_"
            }
        }
    }
}

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'integrity' -Action {
    Initialize-OpenPathInstallerIntegrity
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'timing' -Action {
    Save-OpenPathInstallTiming -Path $TimingOutputPath
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

$phaseResult = Invoke-OpenPathPlannedPhase -Name 'summary' -Action {
    if ($PSCmdlet.ShouldProcess("$OpenPathRoot\data\config.json", 'Finalize install state')) {
        $configPath = Join-Path $OpenPathRoot 'data\config.json'
        if (Test-Path -LiteralPath $configPath) {
            $finalConfig = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $finalConfig.installState = 'complete'
            Write-OpenPathAtomicJsonFile -Path $configPath -Data $finalConfig -Depth 10
        }
    }
    $config.installState = 'complete'
    # Needs the complete state and the integrity baseline; the check list below shows the result.
    Invoke-OpenPathInstallerDnsEngineStep -WhatIf:$WhatIfPreference
    Write-OpenPathInstallerSummary `
        -ClassroomModeRequested:$classroomModeRequested `
        -Classroom $Classroom `
        -ClassroomId $ClassroomId `
        -MachineRegistered $machineRegistered `
        -WhitelistUrl $WhitelistUrl `
        -ApiUrl $apiBaseUrl `
        -AgentVersion $agentVersion `
        -PrimaryDNS $primaryDNS
    # Phase 8e E1: the summary must keep the SAC posture visible even in quiet
    # installs (the early phase output is suppressed outside verbose mode).
    if ($script:smartAppControlOutcome) {
        $sacOutcome = $script:smartAppControlOutcome
        if ($sacOutcome.Action -eq 'disabled' -and $sacOutcome.RebootRequired) {
            Write-Host '  Smart App Control: disabled; verification is pending and a reboot may be required.' -ForegroundColor Yellow
        }
        elseif ($sacOutcome.PreviousState -in @('evaluation', 'enforcement') -and $sacOutcome.Action -ne 'disabled') {
            Write-Host "  Smart App Control: still $($sacOutcome.PreviousState); the unsigned native host may be blocked. See windows/DEPLOYMENT.md (Smart App Control)." -ForegroundColor Yellow
        }
    }
}
Assert-OpenPathInstallPhaseSucceeded -Result $phaseResult

# Phase 8b: privacy notice (SignPath Foundation condition 9): what the agent
# sends and to which server. Warning only: it never changes behavior, never
# prompts and never blocks the install (the whitelist URL is logged redacted).
$phaseResult = Invoke-OpenPathPlannedWarningPhase -Name 'privacy-notice' -Action {
    Write-OpenPathInstallerPrivacyNotice `
        -Unattended:$Unattended `
        -ApiUrl $apiBaseUrl `
        -WhitelistUrl $WhitelistUrl | Out-Null
}

# Phase 8e E3: with Smart App Control still in evaluation or enforcement after
# the install, explain the risk and how to turn it off. Warning only: the
# install never aborts and never changes the SAC state (that decision belongs
# to the smart-app-control phase and to the administrator; see
# windows/DEPLOYMENT.md, Smart App Control).
$phaseResult = Invoke-OpenPathPlannedWarningPhase -Name 'sac-native-host-notice' -Action {
    try {
        $sacState = Get-OpenPathSmartAppControlState
        if ($sacState.State -in @('evaluation', 'enforcement')) {
            Write-InstallerWarning "  NOTICE: Smart App Control is $($sacState.State); Windows can block the unsigned OpenPath native host now or after it enforces SAC."
            Write-InstallerWarning '  To turn it off: Windows Security > App & browser control > Smart App Control, or follow windows/DEPLOYMENT.md (Smart App Control).'
            if ($sacState.State -eq 'enforcement') {
                $nativeHostHealth = Get-OpenPathFirefoxNativeHostCompiledHealth -Config $config
                if (-not ($nativeHostHealth.UsesCompiledHost -and $nativeHostHealth.CompiledHealthy)) {
                    Write-InstallerWarning '  No valid native host is available. While Smart App Control blocks the unsigned native host, these features will not work for restricted students:'
                    Write-InstallerWarning '    - whitelist path and subdomain rules in Firefox;'
                    Write-InstallerWarning '    - the request-access screen and approval propagation;'
                    Write-InstallerWarning '    - runtime dependency learning for allowed sites;'
                    Write-InstallerWarning '    - captive portal recovery.'
                    Write-InstallerWarning "  Reason: $($nativeHostHealth.ReasonCode)."
                }
            }
        }
    }
    catch {
        Write-InstallerWarning "  WARNING: Could not evaluate the Smart App Control native host posture: $_"
    }
}

# Warning only: Windows editions and builds without the October 2022 AppLocker
# update (KB5024351) load the policy, run AppIDSvc and applockerfltr, and block
# nothing, so the app-control phase above validates while students can still
# open any program. The install keeps DNS filtering and never aborts here; the
# watchdog keeps reporting appcontrol_edition_not_enforced until Windows is updated.
$phaseResult = Invoke-OpenPathPlannedWarningPhase -Name 'app-control-edition-notice' -Action {
    try {
        $editionNoticeAppControlEnabled = [bool](Get-OpenPathAppControlIntent -Config $config).Required
        if (-not $editionNoticeAppControlEnabled) { return }
        . (Join-Path $OpenPathRoot 'lib\internal\EndpointPosture.ps1')
        if (-not (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue)) {
            $channelHelperPath = Join-Path $OpenPathRoot 'lib\internal\AppControl.Channel.ps1'
            if (Test-Path -LiteralPath $channelHelperPath -PathType Leaf) {
                . $channelHelperPath
            }
        }
        if (Get-Command -Name 'Get-OpenPathAppControlChannel' -ErrorAction SilentlyContinue) {
            $editionChannel = Get-OpenPathAppControlChannel -Config $config -OpenPathRoot $OpenPathRoot
            if ($editionChannel -and $editionChannel.Channel -eq 'Mdm' -and [string]::IsNullOrWhiteSpace([string]$editionChannel.ReasonCode)) {
                return
            }
        }
        $editionPosture = Get-OpenPathAppLockerEditionPosture
        if ($editionPosture.State -eq 'not-enforced') {
            $editionMessage = "Web filtering is active, but AppLocker is not enforced on this Windows ($($editionPosture.EditionId) $($editionPosture.Build).$($editionPosture.Revision)): students can still open any program, including other browsers."
            Write-Host "  AppLocker: $editionMessage" -ForegroundColor Yellow
            try { Write-OpenPathLog $editionMessage -Level WARN } catch { }
            if ($WarningStatusPath) {
                Set-Content -LiteralPath $WarningStatusPath -Value 'appcontrol_edition_not_enforced' -NoNewline -Encoding ASCII
            }
        }
    }
    catch {
        Write-InstallerWarning "  WARNING: Could not evaluate the AppLocker edition posture: $_"
    }
}

if ($pendingEnrollment) {
    Write-InstallerNotice 'OpenPath is installed. Enrollment is pending; it will retry automatically on the next startup with connectivity.'
    exit 60
}

exit 0
