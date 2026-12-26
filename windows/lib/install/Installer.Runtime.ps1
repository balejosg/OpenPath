function Invoke-OpenPathInstallerFirstUpdate {
    # runs the update script in a child powershell process; skips if classroom mode was
    # requested but registration did not complete.
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [bool]$ClassroomModeRequested,

        [Parameter(Mandatory = $true)]
        [string]$MachineRegistered
    )

    $shouldRunFirstUpdate = $true
    if ($ClassroomModeRequested -and $MachineRegistered -ne 'REGISTERED') {
        Write-InstallerWarning '  WARNING: Registration not completed; skipping first update'
        $shouldRunFirstUpdate = $false
    }

    if (-not $shouldRunFirstUpdate) {
        return
    }

    try {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$OpenPathRoot\scripts\Update-OpenPath.ps1"
        $updateExitCode = $LASTEXITCODE
        if ($updateExitCode -ne 0) {
            Write-InstallerWarning "  WARNING: First update failed with code $updateExitCode (will retry)"
            return
        }

        Write-InstallerVerbose '  First update completed'
    }
    catch {
        Write-InstallerWarning '  WARNING: First update failed (will retry)'
    }
}

function Get-OpenPathInstallerAppControlIntent {
    # The first update can add the classroom app list to config.json and write the classroom
    # free/class state. Set-OpenPathNonAdminAppControl validates the requested mode and list
    # against that installed config, so the installer asks for the same intent; the in-memory
    # installer config is only the fallback when config.json is missing or unreadable.
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [object]$FallbackConfig
    )

    $configPath = Join-Path (Join-Path $OpenPathRoot 'data') 'config.json'
    $installedConfig = $null
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
        try {
            $installedConfig = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 -ErrorAction Stop |
                ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            $installedConfig = $null
        }
    }

    $intentConfig = if ($null -ne $installedConfig) { $installedConfig } else { $FallbackConfig }
    return Get-OpenPathAppControlIntent -Config $intentConfig -OpenPathRoot $OpenPathRoot
}

function Restore-OpenPathInstallerConfigIfMissing {
    # rewrites config.json from the in-memory config object when the file is absent after
    # a failed first update; no-op if the file already exists.
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Config
    )

    $configPath = Join-Path $OpenPathRoot 'data\config.json'
    if (Test-Path $configPath) {
        return
    }

    $configDir = Split-Path $configPath -Parent
    if (-not (Test-Path $configDir)) {
        New-Item -ItemType Directory -Path $configDir -Force | Out-Null
    }

    Write-OpenPathAtomicJsonFile -Path $configPath -Data $Config -Depth 10
    Write-InstallerWarning '  WARNING: Configuration restored after failed first update'
}

function Start-OpenPathInstallerRealtimeUpdates {
    # starts the sse listener scheduled task after verifying request configuration is complete;
    # returns $false and logs a warning if prerequisites are not met.
    param(
        [Parameter(Mandatory = $true)]
        [bool]$ClassroomModeRequested,

        [Parameter(Mandatory = $true)]
        [string]$MachineRegistered
    )

    if ($ClassroomModeRequested -and $MachineRegistered -ne 'REGISTERED') {
        Write-InstallerWarning '  WARNING: Registration not completed; skipping SSE listener'
        return $false
    }

    try {
        $config = Get-OpenPathConfig
        $readiness = Get-OpenPathBrowserRequestReadiness -Config $config
        if (-not $readiness.Ready) {
            Write-InstallerWarning '  WARNING: Request configuration incomplete; skipping SSE listener'
            return $false
        }
    }
    catch {
        Write-InstallerWarning "  WARNING: Could not validate request configuration: $_"
        return $false
    }

    if (Start-OpenPathTask -TaskType SSE) {
        Write-InstallerVerbose '  Listener SSE iniciado'
        return $true
    }

    Write-InstallerWarning '  WARNING: Could not start SSE listener automatically'
    return $false
}

function Initialize-OpenPathInstallerIntegrity {
    # creates the integrity backup and baseline; logs a warning on failure without throwing.
    try {
        if (Save-OpenPathIntegrityBackup) {
            if (New-OpenPathIntegrityBaseline) {
                Write-InstallerVerbose '  Baseline de integridad generada'
            }
        }
    }
    catch {
        Write-InstallerWarning '  WARNING: Could not initialize integrity baseline'
    }
}

function Invoke-OpenPathInstallerDnsEngineStep {
    # the installer's last change to the machine. The switch takes its own locks and undoes
    # itself; nothing here may reach the installer trap, which would roll the install back.
    [CmdletBinding(SupportsShouldProcess)]
    param()

    if (-not $PSCmdlet.ShouldProcess('OpenPath DNS engine', 'Apply the engine of this release')) { return }
    try {
        $outcome = Invoke-OpenPathDnsEngineEnsure
        Write-Host "  DNS engine: $($outcome.Engine) ($($outcome.ReasonCode))"
    }
    catch {
        Write-Host "  DNS engine: unchanged, the switch could not run: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

function Get-OpenPathInstallerChecks {
    # returns an array of name/status pairs probing the active dns engine, dns, firewall,
    # and scheduled tasks.
    $checks = @()

    if ((Get-Command -Name 'Get-OpenPathDnsEngineState' -ErrorAction SilentlyContinue) -and
        (Get-OpenPathDnsEngineState).ActiveEngine -eq 'openpathd') {
        $service = Get-Service -Name 'OpenPathAgentSvc' -ErrorAction SilentlyContinue
        $status = if ($service -and [string]$service.Status -eq 'Running') { 'OK' } else { 'WARN' }
        $checks += @{ Name = 'openpathd DNS'; Status = $status }
    }
    elseif ((Get-Command -Name 'Test-AcrylicInstalled' -ErrorAction SilentlyContinue) -and (Test-AcrylicInstalled)) {
        $checks += @{ Name = 'Acrylic DNS'; Status = 'OK' }
    }
    else {
        $checks += @{ Name = 'Acrylic DNS'; Status = 'WARN' }
    }

    if ((Get-Command -Name 'Test-DNSResolution' -ErrorAction SilentlyContinue) -and (Test-DNSResolution)) {
        $checks += @{ Name = 'Resolucion DNS'; Status = 'OK' }
    }
    else {
        $checks += @{ Name = 'Resolucion DNS'; Status = 'FAIL' }
    }

    if ((Get-Command -Name 'Test-FirewallActive' -ErrorAction SilentlyContinue) -and (Test-FirewallActive)) {
        $checks += @{ Name = 'Firewall'; Status = 'OK' }
    }
    else {
        $checks += @{ Name = 'Firewall'; Status = 'WARN' }
    }

    $tasks = @()
    if (Get-Command -Name 'Get-ScheduledTask' -ErrorAction SilentlyContinue) {
        $tasks = @(Get-ScheduledTask -TaskName 'OpenPath-*' -ErrorAction SilentlyContinue)
    }
    if ($tasks.Count -ge 2) {
        $checks += @{ Name = 'Tareas programadas'; Status = 'OK' }
    }
    else {
        $checks += @{ Name = 'Tareas programadas'; Status = 'WARN' }
    }

    return $checks
}

function Get-OpenPathInstallerPrivacyNotice {
    <#
    .SYNOPSIS
        Lines describing what the agent sends and to which server (Phase 8b R5).
    .DESCRIPTION
        SignPath Foundation condition 9: the privacy notice is shown during the
        installation and recorded for unattended installs. The text lists the
        transfers the product cannot work without (enrollment, whitelist sync,
        health reports, student requests), the configured server and the "no
        third parties" statement. The whitelist URL carries the per-machine
        token, so it is always displayed redacted.
    #>
    param(
        [string]$ApiUrl = '',
        [string]$WhitelistUrl = ''
    )

    if (-not $ApiUrl -or -not $WhitelistUrl) {
        try {
            $config = Get-OpenPathConfig
            if ($config) {
                if (-not $ApiUrl -and $config.PSObject.Properties['apiUrl'] -and $config.apiUrl) { $ApiUrl = [string]$config.apiUrl }
                if (-not $WhitelistUrl -and $config.PSObject.Properties['whitelistUrl'] -and $config.whitelistUrl) { $WhitelistUrl = [string]$config.whitelistUrl }
            }
        }
        catch {
            # Notice generation must never break the installer.
        }
    }
    $serverDisplay = if ($ApiUrl) { $ApiUrl.TrimEnd('/') } else { 'the server configured in data\config.json' }
    $whitelistDisplay = if ($WhitelistUrl) {
        $WhitelistUrl -replace '/w/[^/\s?#]+/', '/w/[redacted]/'
    }
    else {
        'the whitelist URL configured in data\config.json'
    }
    return @(
        'Privacy: this agent sends data only to the server configured during installation; nothing is sent to third parties.',
        "- Server: $serverDisplay",
        "- Whitelist source: $whitelistDisplay",
        '- Enrollment (alta): the machine name and classroom identifiers register this computer with the server.',
        '- Whitelist sync: the agent downloads the classroom whitelist and identifies the machine with its machine token.',
        "- Health reports: hostname, DNS and service state, agent version and reason codes (POST $serverDisplay/trpc/healthReports.submit).",
        '- Student requests: when a student asks for access from the blocked page, the requested domain and the student reason are submitted to the server.',
        '- Third-party component: when the installation package does not bundle Acrylic DNS Proxy, the installer downloads it from its SourceForge open-source release.',
        '- Third-party component: when this computer has no Firefox, the installer can download it from Mozilla (download.mozilla.org). Install Firefox first to avoid it.',
        '- These transfers cannot be disabled: they are how classroom enforcement works.'
    )
}

function Write-OpenPathInstallerPrivacyNotice {
    <#
    .SYNOPSIS
        Shows and records the privacy notice (Phase 8b R5).
    .DESCRIPTION
        Interactive installs display the notice as an operator message; every
        install records it in the product log, which is the persistent record
        for silent/unattended installs (the NSIS /S path discards the console).
    #>
    param(
        [switch]$Unattended,
        [string]$ApiUrl = '',
        [string]$WhitelistUrl = ''
    )

    $lines = @(Get-OpenPathInstallerPrivacyNotice -ApiUrl $ApiUrl -WhitelistUrl $WhitelistUrl)
    if (-not $Unattended) {
        foreach ($line in $lines) {
            Write-InstallerNotice "  $line"
        }
    }
    foreach ($line in $lines) {
        try { Write-OpenPathLog "Privacy notice: $line" } catch { }
    }
    return $lines
}

function Write-OpenPathInstallerSummary {
    # prints the post-install verification table and useful operator commands; silently
    # dismisses the progress bar when not in verbose mode.
    param(
        [Parameter(Mandatory = $true)]
        [bool]$ClassroomModeRequested,

        [string]$Classroom = '',

        [string]$ClassroomId = '',

        [Parameter(Mandatory = $true)]
        [string]$MachineRegistered,

        [string]$WhitelistUrl = '',

        [string]$ApiUrl = '',

        [Parameter(Mandatory = $true)]
        [string]$AgentVersion,

        [Parameter(Mandatory = $true)]
        [string]$PrimaryDNS
    )

    if ($VerbosePreference -ne 'Continue') {
        # Phase 8b R5: the table below is suppressed in quiet/unattended mode,
        # but the privacy notice is a compliance record and belongs in the
        # install summary; interactive installs show it in the privacy-notice
        # phase instead of duplicating it here.
        foreach ($line in @(Get-OpenPathInstallerPrivacyNotice -ApiUrl $ApiUrl -WhitelistUrl $WhitelistUrl)) {
            Write-Host "  $line"
        }
        if (-not [Console]::IsOutputRedirected) {
            Write-Progress -Activity 'Installing OpenPath' -Completed
        }
        return
    }

    Write-Host ''
    Write-Host '==========================================' -ForegroundColor Cyan
    Write-Host '  Verifying installation...' -ForegroundColor Cyan
    Write-Host '==========================================' -ForegroundColor Cyan

    foreach ($check in @(Get-OpenPathInstallerChecks)) {
        $color = switch ($check.Status) {
            'OK' { 'Green' }
            'WARN' { 'Yellow' }
            'FAIL' { 'Red' }
        }
        Write-Host "  $($check.Name): $($check.Status)" -ForegroundColor $color
    }

    Write-Host ''
    Write-Host '==========================================' -ForegroundColor Green
    Write-Host '  INSTALLATION COMPLETED' -ForegroundColor Green
    Write-Host '==========================================' -ForegroundColor Green
    Write-Host ''
    Write-Host 'Configuration:'
    if ($ClassroomModeRequested) {
        if ($Classroom) { Write-Host "  - Classroom: $Classroom" }
        if ($ClassroomId) { Write-Host "  - Classroom ID: $ClassroomId" }
        Write-Host "  - Enrollment: $MachineRegistered"
        if ($ClassroomModeRequested -and $MachineRegistered -ne 'REGISTERED') {
            Write-Host '  - Domain requests: NOT CONFIGURED' -ForegroundColor Red
            Write-Host '    To repair it, run .\OpenPath.ps1 enroll with the classroom parameters.' -ForegroundColor Yellow
        }
    }
    Write-Host "  - Whitelist: $WhitelistUrl"
    Write-Host "  - Agent version: $AgentVersion"
    Write-Host "  - DNS upstream: $PrimaryDNS"
    Write-Host '  - Actualizacion: SSE real-time + cada 5 min (fallback)'
    Write-Host ''

    $dnsProbeDomain = '<allowed-domain>'
    try {
        $resolvedProbeDomain = @((Get-OpenPathDnsProbeDomains) | Select-Object -First 1)[0]
        if ($resolvedProbeDomain) {
            $dnsProbeDomain = $resolvedProbeDomain
        }
    }
    catch {
    }

    Write-Host 'Comandos utiles:'
    Write-Host '  .\OpenPath.ps1 status          # Estado del agente'
    Write-Host '  .\OpenPath.ps1 update          # Force update'
    Write-Host '  .\OpenPath.ps1 health          # Ejecutar watchdog'
    Write-Host '  .\OpenPath.ps1 self-update --check  # Comprobar actualizacion de agente'
    Write-Host "  nslookup $dnsProbeDomain 127.0.0.1  # Test DNS"
    Write-Host '  Get-ScheduledTask OpenPath-*  # Ver tareas'
    if ($ClassroomModeRequested) {
        Write-Host '  .\OpenPath.ps1 rotate-token -Secret <secret>  # Rotar token'
        Write-Host '  .\OpenPath.ps1 enroll -Classroom <classroom> -ApiUrl <url> -RegistrationToken <token>'
        Write-Host '  .\OpenPath.ps1 enroll -ApiUrl <url> -ClassroomId <id> -EnrollmentToken <token> -Unattended'
    }
    Write-Host ''

    Write-Progress -Activity 'Installing OpenPath' -Completed

    Write-Host 'Uninstall: .\Uninstall-OpenPath.ps1'
    Write-Host ''
}

if (-not (Get-Command -Name 'ConvertTo-OpenPathRedactedValue' -ErrorAction SilentlyContinue) -and $PSScriptRoot) {
    $commonRedactionPath = Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Common.Redaction.ps1'
    if (Test-Path -LiteralPath $commonRedactionPath -PathType Leaf) {
        . $commonRedactionPath
    }
}

function ConvertTo-OpenPathInstallerRedactedText {
    # Redacts known tokens, secrets, and bearer headers from installer diagnostics and
    # flattens line breaks so multi-line errors cannot forge log entries.
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Text = '',

        [string[]]$SensitiveValues = @()
    )

    if ([string]::IsNullOrEmpty($Text)) {
        return ''
    }

    $redacted = $Text
    if (Get-Command -Name 'ConvertTo-OpenPathRedactedValue' -ErrorAction SilentlyContinue) {
        $redacted = [string](ConvertTo-OpenPathRedactedValue -Value $redacted)
    }

    $redacted = $redacted -replace '/w/[^/\s?#]+/', '/w/[redacted]/'
    $redacted = $redacted -replace '(?i)(token=)[^&\s]+', '$1[redacted]'
    $redacted = $redacted -replace '(?i)(Bearer\s+)[^\s"''`]+', '$1[redacted]'
    $redacted = $redacted -replace '(?i)((?:machine|enrollment|registration|request|access|refresh|api)[_-]?token["''\s:=]+)[^\s"''&,;)}\]]+', '$1[redacted]'

    foreach ($secret in @($SensitiveValues)) {
        $secretText = [string]$secret
        if (-not [string]::IsNullOrEmpty($secretText)) {
            $redacted = [regex]::Replace($redacted, [regex]::Escape($secretText), '[redacted]')
        }
    }

    $redacted = $redacted -replace '[\r\n]+', ' '
    return $redacted.Trim()
}

function Get-OpenPathInstallerSensitiveValues {
    # Collects secret strings held by the installer so error logs never echo them.
    param(
        [string]$WhitelistUrl = '',
        [string]$EnrollmentToken = '',
        [string]$RegistrationToken = '',
        [string]$HealthApiSecret = '',
        [string]$DeferredEnrollmentPin = ''
    )

    $values = [System.Collections.Generic.List[string]]::new()
    if ($WhitelistUrl -and $WhitelistUrl -match '/w/([^/\s?#]+)/') {
        $tokenSegment = [string]$Matches[1]
        if ($tokenSegment -and $tokenSegment -ne '[redacted]') {
            [void]$values.Add($tokenSegment)
        }
    }
    foreach ($candidate in @($EnrollmentToken, $RegistrationToken, $HealthApiSecret, $DeferredEnrollmentPin)) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) {
            [void]$values.Add([string]$candidate)
        }
    }
    return $values.ToArray()
}

function Write-OpenPathInstallerLogEntry {
    # Appends a redacted diagnostic line directly to <OpenPathRoot>\data\logs\openpath.log
    # without requiring Common.psm1 or emitting Write-Error. Leaves a nonexistent log directory
    # alone unless -CreateLogDirectory is passed.
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$Message,

        [ValidateSet('INFO', 'WARN', 'ERROR')]
        [string]$Level = 'ERROR',

        [switch]$CreateLogDirectory,

        [string[]]$SensitiveValues = @()
    )

    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        return
    }

    try {
        $logDir = Join-Path $OpenPathRoot 'data\logs'
        if (-not (Test-Path -LiteralPath $logDir)) {
            if (-not $CreateLogDirectory) {
                return
            }
            New-Item -ItemType Directory -Path $logDir -Force | Out-Null
        }

        $logPath = Join-Path $logDir 'openpath.log'
        $safeMessage = ConvertTo-OpenPathInstallerRedactedText -Text $Message -SensitiveValues $SensitiveValues
        $timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        $entry = "$timestamp [$Level] [Install-OpenPath.ps1] [PID:$PID] $safeMessage$([Environment]::NewLine)"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($entry)

        for ($attempt = 1; $attempt -le 5; $attempt++) {
            $stream = $null
            try {
                $stream = [System.IO.File]::Open(
                    $logPath,
                    [System.IO.FileMode]::OpenOrCreate,
                    [System.IO.FileAccess]::Write,
                    [System.IO.FileShare]::ReadWrite
                )
                $stream.Seek(0, [System.IO.SeekOrigin]::End) | Out-Null
                $stream.Write($bytes, 0, $bytes.Length)
                break
            }
            catch {
                if ($attempt -lt 5) {
                    Start-Sleep -Milliseconds (50 * $attempt)
                }
            }
            finally {
                if ($null -ne $stream) {
                    $stream.Dispose()
                }
            }
        }
    }
    catch {
        # Failure diagnostics must never replace the original installer error.
    }
}

function Write-OpenPathInstallerFailureStatus {
    param(
        [string]$Path = '',
        [string]$Phase = 'startup',
        [string]$Code = '',
        [bool]$RollbackAttempted = $false,
        [object]$RollbackResult = $null,
        [object]$AppControlDiagnostic = $null
    )

    if (-not $Path) {
        return
    }

    $safePhase = if ($Phase -match '^[A-Za-z0-9-]{1,64}$') { $Phase } else { 'startup' }
    $safeCode = if ($Code -and $Code -match '^[A-Za-z0-9_-]{1,64}$') { $Code } else { '' }
    try {
        $parent = Split-Path $Path -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            New-Item -ItemType Directory -Path $parent -Force | Out-Null
        }
        Set-Content -LiteralPath $Path -Value $safePhase -NoNewline -Encoding ASCII -Force

        $codePath = "$Path.code"
        if ($safeCode) {
            Set-Content -LiteralPath $codePath -Value $safeCode -NoNewline -Encoding ASCII -Force
        }
        elseif (Test-Path -LiteralPath $codePath -PathType Leaf) {
            Remove-Item -LiteralPath $codePath -Force -ErrorAction SilentlyContinue
        }

        $jsonPath = "$Path.json"
        $statusObj = [pscustomobject]@{
            Phase                = $safePhase
            Code                 = $safeCode
            RollbackAttempted    = $RollbackAttempted
            RollbackResult       = $RollbackResult
            AppControlDiagnostic = $AppControlDiagnostic
        }
        Write-OpenPathAtomicJsonFile -Path $jsonPath -Data $statusObj -Depth 10
    }
    catch {
        # Failure diagnostics must never replace the original installer error.
    }
}

function Invoke-OpenPathInstallerFailureHandling {
    # Logs the first failure before running rollback, logs the rollback outcome afterwards,
    # keeps the original cause first even when rollback fails, and writes bounded status files.
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$FailureStatusPath = '',

        [string]$Phase = 'startup',

        [string]$Code = '',

        [string]$ErrorMessage = '',

        [bool]$Mutated = $false,

        [object]$AppControlDiagnostic = $null,

        [string[]]$SensitiveValues = @(),

        [scriptblock]$RollbackAction = $null
    )

    $safePhase = if ($Phase -match '^[A-Za-z0-9-]{1,64}$') { $Phase } else { 'startup' }
    $safeCode = if ($Code -and $Code -match '^[A-Za-z0-9_-]{1,64}$') { $Code } else { '' }
    if (-not $safeCode -and $AppControlDiagnostic -and $AppControlDiagnostic.PSObject.Properties['ReasonCodes']) {
        $firstReason = [string](@($AppControlDiagnostic.ReasonCodes) | Select-Object -First 1)
        if ($firstReason -match '^[A-Za-z0-9_-]{1,64}$') {
            $safeCode = $firstReason
        }
    }

    $redactedMessage = ConvertTo-OpenPathInstallerRedactedText -Text $ErrorMessage -SensitiveValues $SensitiveValues
    $codeForLog = if ($safeCode) { $safeCode } else { 'none' }

    Write-OpenPathInstallerLogEntry `
        -OpenPathRoot $OpenPathRoot `
        -Level ERROR `
        -CreateLogDirectory:$Mutated `
        -SensitiveValues $SensitiveValues `
        -Message "Install failed: phase=$safePhase code=$codeForLog message=$redactedMessage"

    $rollbackResult = $null
    $rollbackUnexpectedError = ''
    if ($Mutated) {
        try {
            if ($RollbackAction) {
                $rollbackResult = & $RollbackAction $OpenPathRoot
            }
            else {
                $rollbackResult = Invoke-OpenPathInstallRollback -OpenPathRoot $OpenPathRoot
            }
        }
        catch {
            $rollbackUnexpectedError = ConvertTo-OpenPathInstallerRedactedText -Text ([string]$_.Exception.Message) -SensitiveValues $SensitiveValues
            $rollbackResult = [pscustomobject]@{
                Attempted              = $true
                Success                = $false
                VerifiedNonOperational = $false
                DnsRestored            = $false
                Errors                 = @("dns: rollback exception: $rollbackUnexpectedError")
            }
        }

        if ($null -eq $rollbackResult) {
            $rollbackResult = $script:OpenPathInstallRollbackResult
        }
        $rbSuccess = if ($rollbackResult -and $rollbackResult.PSObject.Properties['Success']) { [bool]$rollbackResult.Success } else { $false }
        $rbVerified = if ($rollbackResult -and $rollbackResult.PSObject.Properties['VerifiedNonOperational']) { [bool]$rollbackResult.VerifiedNonOperational } else { $false }
        $rbDnsRestored = if ($rollbackResult -and $rollbackResult.PSObject.Properties['DnsRestored']) { [bool]$rollbackResult.DnsRestored } else { $false }
        $rbErrors = if ($rollbackResult -and $rollbackResult.PSObject.Properties['Errors'] -and @($rollbackResult.Errors).Count -gt 0) {
            ConvertTo-OpenPathInstallerRedactedText -Text (@($rollbackResult.Errors) -join '; ') -SensitiveValues $SensitiveValues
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
            -SensitiveValues $SensitiveValues `
            -Message "Install rollback result: phase=$safePhase code=$codeForLog success=$rbSuccess verifiedNonOperational=$rbVerified dnsRestored=$rbDnsRestored errors=$rbErrors"
    }

    Write-OpenPathInstallerFailureStatus `
        -Path $FailureStatusPath `
        -Phase $safePhase `
        -Code $safeCode `
        -RollbackAttempted $Mutated `
        -RollbackResult $rollbackResult `
        -AppControlDiagnostic $AppControlDiagnostic

    if (Get-Command -Name Write-InstallerError -ErrorAction SilentlyContinue) {
        Write-InstallerError "ERROR: $redactedMessage"
        if ($rollbackUnexpectedError) {
            Write-InstallerError "ERROR: Rollback also failed: $rollbackUnexpectedError"
        }
    }

    return [pscustomobject]@{
        Phase           = $safePhase
        Code            = $safeCode
        RedactedMessage = $redactedMessage
        RollbackResult  = $rollbackResult
    }
}

function Get-OpenPathInstallerFailurePhase {
    param(
        [string]$CurrentPhase = $script:OpenPathInstallerCurrentPhase,
        [string]$FailureStatusPath = ''
    )

    $phase = if ($CurrentPhase) { $CurrentPhase } else { 'startup' }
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
