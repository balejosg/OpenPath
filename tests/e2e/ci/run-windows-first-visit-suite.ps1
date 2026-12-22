<##
.SYNOPSIS
    Runs the first-visit lane scenarios through the external Proxmox controller.
.DESCRIPTION
    Scenario matrix (each one uses the repo guest harness and the per-run
    fixture plan; no site-specific hostnames anywhere):

      first-visit-settled    W  settled system, fresh Firefox -> anchor 1
      first-visit-hot        W2 same Firefox open >=5 min -> anchor 2
      first-visit-class-boot B  install, warm-up, reboot, autologon, Firefox <=60 s
      first-visit-floor      C  like W but with the dependency hosts pre-whitelisted
                                (environment floor; `control` is accepted as alias)
      first-visit-site       S  real-site canary, settled-like (dispatch only)
      first-visit-site-class-boot SB real-site canary through the class-boot
      first-visit-sac-eval-off / sac-on-off / sac-on-keep
                             SAC scenes (dispatch only): evaluation + flag,
                             SAC applied before install + flag, and the SAC-on
                             control without the flag. They self-configure the
                             posture and require smart_app_control=unchanged.
                                refresh (dispatch only)

    Each repetition creates a fresh run/attempt/scenario artifact boundary. The
    verdict comes from the page self-report; the caller aggregates metrics.

    A scene spoiled by the lab (INFRA, or red with whole-VM pauses recorded) is
    repeated once as `<scene>-retry` after the planned scenes; the repeat
    decides. A product failure measured without lab trouble is never repeated.
##>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')][string]$RunId,
    [Parameter(Mandatory)][ValidateRange(1, 2147483647)][int]$RunAttempt,
    [Parameter(Mandatory)][ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })][string]$ArtifactsRoot,
    [Parameter(Mandatory)][ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })][string]$TemplatePath,
    [Parameter(Mandatory)][ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })][string]$PersonalizedExePath,
    [string]$ControllerCommand,
    [string[]]$Scenarios = @('settled', 'class-boot'),
    [ValidateRange(1, 20)][int]$Repetitions = 1,
    # Phase 6 B / Phase 7 L2: unchanged (default) | on | on-before-install
    # (SAC before install only makes sense for class-boot).
    [ValidateSet('unchanged', 'on', 'on-before-install')][string]$SmartAppControl = 'unchanged',
    # Phase 6 C: real-site canary inputs (site scenario only).
    [string]$SiteUrl = '',
    [string]$SiteWhitelist = '',
    # A repeat only starts when its worst case ends before this many minutes of
    # suite time; the job times out at 360 and also downloads and uploads.
    [double]$RetryDeadlineMinutes = 270,
    # More spoiled scenes than this means a broken lab, not a hiccup.
    [ValidateRange(0, 9)][int]$MaxRetries = 2
)

$ErrorActionPreference = 'Stop'
$suiteClock = [Diagnostics.Stopwatch]::StartNew()
foreach ($module in @('FirstVisitOutcome.psm1', 'FirstVisitBudget.psm1')) {
    Import-Module (Join-Path (Join-Path $PSScriptRoot 'first-visit') $module) -Force
}
# Phase 6: fail fast before touching the lab.
$siteScenarios = @($Scenarios | Where-Object { $_ -like 'site*' })
if ($siteScenarios.Count -gt 0 -and [string]::IsNullOrWhiteSpace($SiteUrl)) {
    [Console]::Error.WriteLine("first-visit-site-url-required: the site canary needs site_url (scenarios=$($siteScenarios -join ',')).")
    exit 2
}
if ($SmartAppControl -in @('on', 'on-before-install')) {
    $invalid = @($Scenarios | ForEach-Object {
            if ($_ -match '^([a-z0-9-]+):(\d+)$') { $Matches[1] } else { [string]$_ }
        } | Where-Object { $_ -ne 'class-boot' })
    if ($invalid.Count -gt 0) {
        [Console]::Error.WriteLine("first-visit-smart-app-control-requires-class-boot: scenarios=$($invalid -join ',')")
        exit 2
    }
}
# Phase 8e: the sac-* scenes set the Smart App Control posture themselves (the
# installer receives /DisableSmartAppControl for the two "off" scenes); mixing
# them with the class-boot simulation input would measure two postures at once.
$sacScenarios = @($Scenarios | ForEach-Object {
        if ($_ -match '^([a-z0-9-]+):(\d+)$') { $Matches[1] } else { [string]$_ }
    } | Where-Object { $_ -like 'sac-*' })
if ($sacScenarios.Count -gt 0 -and $SmartAppControl -ne 'unchanged') {
    [Console]::Error.WriteLine("first-visit-sac-scenes-self-configure: smart_app_control must stay unchanged (scenarios=$($sacScenarios -join ',')).")
    exit 2
}
if ([string]::IsNullOrWhiteSpace($ControllerCommand) -or -not (Test-Path -LiteralPath $ControllerCommand -PathType Leaf)) {
    [Console]::Error.WriteLine('BLOCKED_PLATFORM_VALIDATION: no authorized disposable Windows controller is configured.')
    exit 2
}
$phaseScript = Join-Path $PSScriptRoot 'run-windows-desktop-survival.ps1'
$hostCommand = Get-Command -Name 'powershell.exe' -ErrorAction SilentlyContinue
if ($null -eq $hostCommand) { $hostCommand = Get-Command -Name 'pwsh' -ErrorAction SilentlyContinue }
if ($null -eq $hostCommand) { [Console]::Error.WriteLine('BLOCKED_PLATFORM_VALIDATION: PowerShell host unavailable.'); exit 2 }
$env:OPENPATH_SUITE_KIND = 'FirstVisit'
$env:OPENPATH_POLICY_CONVERTER_MODE = ''
# The template artifact ships the payload manifest with the exact signed xpi
# digest the fixture must serve on the managed API path (Phase 3A.2 K1).
$templateXpiSha = ''
# The same manifest says whether the template ships openpathd: older builds have
# no such field and stay on Acrylic. '' when there is no manifest.
$templateDnsEngine = ''
try {
    $manifestPath = Join-Path (Split-Path -Parent $TemplatePath) 'payload-manifest.json'
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
        $xpiEntry = @($manifest.payloads | Where-Object { [string]$_.path -like '*openpath-firefox-extension.xpi' }) | Select-Object -First 1
        if ($xpiEntry) { $templateXpiSha = [string]$xpiEntry.sha256 }
        $shipsAgent = $manifest.PSObject.Properties['agentServicePrebuilt']
        $templateDnsEngine = if ($shipsAgent -and [bool]$shipsAgent.Value) { 'openpathd' } else { 'acrylic' }
    }
}
catch { $templateXpiSha = '' }
# Phase 7 L1: a scenario token may cap its own repetitions with a `name:N`
# suffix (the nightly runs update-contention once to stay inside the worst-case
# scene budget); every other token keeps the global repetition count.
$scenarioRepetitionLimit = @{}
$scenarioNames = New-Object System.Collections.Generic.List[string]
foreach ($token in $Scenarios) {
    $name = [string]$token
    $limit = $Repetitions
    if ($token -match '^([a-z0-9-]+):(\d+)$') {
        $name = $Matches[1]
        $limit = [int]$Matches[2]
    }
    if ($name -eq 'control') { $name = 'floor' }
    $scenarioRepetitionLimit[$name] = $limit
    $scenarioNames.Add($name) | Out-Null
}
function Invoke-FirstVisitScene {
    param(
        [Parameter(Mandatory)][string]$Scenario,
        [Parameter(Mandatory)][int]$Repetition,
        [string]$Suffix = ''
    )
    $scenarioId = "first-visit-$Scenario-r$Repetition$Suffix"
    $scenarioRoot = Join-Path (Join-Path (Join-Path $ArtifactsRoot $RunId) ([string]$RunAttempt)) $scenarioId
    New-Item -ItemType Directory -Path $scenarioRoot -Force | Out-Null
    $payloadPath = Join-Path $scenarioRoot 'controller-payload.json'
    $labScenario = if ($env:OPENPATH_FIRST_VISIT_LAB_SCENARIO) { [string]$env:OPENPATH_FIRST_VISIT_LAB_SCENARIO } else { 'win11-education-existing-empty' }
    $payload = [ordered]@{
        schemaVersion = 2
        firstVisit    = [ordered]@{
            scenario          = "first-visit-$Scenario"
            repetition        = $Repetition
            labScenario       = $labScenario
            templateXpiSha256 = $templateXpiSha
            templateDnsEngine = $templateDnsEngine
            # Phase 6 B/C: only dispatch inputs reach the guest; they travel
            # inside the per-scenario payload so no site ever lands in the
            # repo or in the nightly/auto-run plans.
            smartAppControl   = $SmartAppControl
            siteUrl           = $SiteUrl
            siteWhitelist     = $SiteWhitelist
        }
    }
    [IO.File]::WriteAllText($payloadPath, ($payload | ConvertTo-Json -Depth 8), [Text.UTF8Encoding]::new($false))
    $scenarioFailed = $false
    $sceneBlocked = $false
    $cleanupFailed = $false
    foreach ($mode in @('Prepare', 'Observe')) {
        $phaseArguments = @('-NoProfile', '-NonInteractive')
        if ([IO.Path]::GetFileName($hostCommand.Source) -ieq 'powershell.exe') { $phaseArguments += @('-ExecutionPolicy', 'Bypass') }
        & $hostCommand.Source @phaseArguments -File $phaseScript -Mode $mode -RunId $RunId -RunAttempt $RunAttempt -ScenarioId $scenarioId -ArtifactsRoot $ArtifactsRoot -TemplatePath $TemplatePath -PersonalizedExePath $PersonalizedExePath -ControllerCommand $ControllerCommand -ControllerPayloadPath $payloadPath | Out-Host
        $phaseExit = $LASTEXITCODE
        if ($phaseExit -ne 0) {
            $scenarioFailed = $true
            if ($phaseExit -eq 2) { $sceneBlocked = $true }
            break
        }
    }
    # Teardown is unconditional: cleanup rolls the VM back and releases the
    # lab lock even when prepare or observe failed (Phase 3A requirement).
    $cleanupArguments = @('-NoProfile', '-NonInteractive')
    if ([IO.Path]::GetFileName($hostCommand.Source) -ieq 'powershell.exe') { $cleanupArguments += @('-ExecutionPolicy', 'Bypass') }
    & $hostCommand.Source @cleanupArguments -File $phaseScript -Mode 'Cleanup' -RunId $RunId -RunAttempt $RunAttempt -ScenarioId $scenarioId -ArtifactsRoot $ArtifactsRoot -TemplatePath $TemplatePath -PersonalizedExePath $PersonalizedExePath -ControllerCommand $ControllerCommand -ControllerPayloadPath $payloadPath | Out-Host
    $cleanupExit = $LASTEXITCODE
    if ($cleanupExit -ne 0) {
        $scenarioFailed = $true
        $cleanupFailed = $true
        if ($cleanupExit -eq 2) { $sceneBlocked = $true }
    }
    # A scene whose VM could not be restored is not a candidate for a repeat.
    $retryReason = ''
    if (-not $sceneBlocked -and -not $cleanupFailed) {
        $retryReason = Get-OpenPathFirstVisitSceneRetryReason -SceneRoot $scenarioRoot -Scenario $scenarioId
    }
    return [pscustomobject]@{
        Id          = $scenarioId
        Scenario    = $Scenario
        Repetition  = $Repetition
        Failed      = $scenarioFailed
        Blocked     = $sceneBlocked
        RetryReason = $retryReason
    }
}

$scenes = New-Object System.Collections.Generic.List[object]
foreach ($repetition in 1..$Repetitions) {
    foreach ($scenario in $scenarioNames.ToArray()) {
        if ($repetition -gt [int]$scenarioRepetitionLimit[$scenario]) { continue }
        $scenes.Add((Invoke-FirstVisitScene -Scenario $scenario -Repetition $repetition)) | Out-Null
    }
}
$retryable = @($scenes | Where-Object { $_.RetryReason })
if ($retryable.Count -gt $MaxRetries) {
    Write-Host "first-visit retry skipped: $($retryable.Count) scenes spoiled by the lab (limit $MaxRetries)"
}
else {
    $sceneMinutes = [double](Get-OpenPathFirstVisitSceneBudgetSeconds) / 60.0
    foreach ($scene in $retryable) {
        if (($suiteClock.Elapsed.TotalMinutes + $sceneMinutes) -gt $RetryDeadlineMinutes) {
            Write-Host "first-visit retry skipped: no time left for $($scene.Id) ($($scene.RetryReason))"
            continue
        }
        Write-Host "first-visit retry: $($scene.Id) reason=$($scene.RetryReason)"
        $repeat = Invoke-FirstVisitScene -Scenario $scene.Scenario -Repetition $scene.Repetition -Suffix '-retry'
        $scene.Failed = $repeat.Failed
        $scene.Blocked = $repeat.Blocked
    }
}
if (@($scenes | Where-Object { $_.Blocked }).Count -gt 0) { exit 2 }
if (@($scenes | Where-Object { $_.Failed }).Count -gt 0) { exit 1 }
exit 0
