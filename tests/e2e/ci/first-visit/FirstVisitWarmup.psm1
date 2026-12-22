# Phase 3A.3 L2: first-visit warm-up verdicts.
#
# Two different things live in the warm-up:
#   * lane preconditions (the fixture served and the managed policy installed
#     the signed extension). A precondition failure is INFRA: without them the
#     measured visit says nothing about the product.
#   * the native host start, which is PRODUCT behaviour under test. It is
#     measured and reported (hostStarted, first `initialization completed`,
#     AppLocker 8004 events for the student) and never aborts the visit.
#
# The module is shared by the in-guest harness (staged next to it) and the
# controller so the contract tests can execute the verdicts without a VM.

function Get-FirstVisitWarmupField {
    param([AllowNull()][object]$InputObject, [Parameter(Mandatory = $true)][string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) {
        if ($InputObject.Contains($Name)) { return $InputObject[$Name] }
        return $null
    }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-FirstVisitPreconditionVerdict {
    <#
    .SYNOPSIS
    Lane preconditions for a measured first visit (INFRA when failed).
    .DESCRIPTION
      - the signed XPI was served on the managed path and fetched;
      - the add-on entry is registered and active after an orderly close;
      - the installed version matches the template's manifest version.
    #>
    [CmdletBinding()]
    param(
        [bool]$XpiFetched = $false,
        [AllowNull()][object]$ExtensionState = $null,
        [string]$ExpectedVersion = ''
    )
    $reasons = New-Object System.Collections.Generic.List[string]
    if (-not $XpiFetched) { $reasons.Add('xpi-not-fetched') }
    if ($ExtensionState -and [bool](Get-FirstVisitWarmupField -InputObject $ExtensionState -Name 'found')) {
        $active = [bool](Get-FirstVisitWarmupField -InputObject $ExtensionState -Name 'active')
        $userDisabled = [bool](Get-FirstVisitWarmupField -InputObject $ExtensionState -Name 'userDisabled')
        $appDisabled = [bool](Get-FirstVisitWarmupField -InputObject $ExtensionState -Name 'appDisabled')
        $version = [string](Get-FirstVisitWarmupField -InputObject $ExtensionState -Name 'version')
        if (-not ($active -and -not $userDisabled -and -not $appDisabled)) {
            $reasons.Add('extension-registered-inactive')
        }
        elseif ($ExpectedVersion -and $version -and ($version -ne $ExpectedVersion)) {
            $reasons.Add("extension-version-mismatch:$version-expected-$ExpectedVersion")
        }
    }
    elseif ($XpiFetched) {
        $reasons.Add('xpi-fetched-not-registered')
    }
    else {
        $reasons.Add('extension-not-registered')
    }
    return [ordered]@{
        status  = if ($reasons.Count -eq 0) { 'passed' } else { 'failed' }
        reasons = @($reasons.ToArray())
    }
}

function Select-FirstVisitAppControlEvidence {
    <#
    .SYNOPSIS
    AppLocker 8004 events that show the native host launcher being blocked.
    .DESCRIPTION
    The wrapper launches Windows PowerShell, so a deny for the restricted group
    shows up as an 8004 for powershell.exe/pwsh.exe. The event text is kept
    literally; the student filter is preferred but the blocked interpreter is
    the decisive fact. Event timestamps are used only when parseable (fail-open
    toward keeping evidence).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Events = $null,
        [string]$StudentUserName = 'alumno',
        [string]$WindowStart = ''
    )
    $window = $null
    if ($WindowStart) {
        try { $window = ([datetime]$WindowStart).ToUniversalTime() } catch { $window = $null }
    }
    # wevtutil /f:text emits one block per event: a Date line, then the
    # description with the prevented file. The date belongs to the block, not
    # to the line that names powershell.exe, so parse per block.
    $blocks = New-Object System.Collections.Generic.List[object]
    $current = $null
    foreach ($line in @(Get-FirstVisitWarmupField -InputObject $Events -Name 'events8004')) {
        $text = [string]$line
        if ($text -match '^\s*Event\[\d+\]:') {
            if ($current) { $blocks.Add($current.ToArray()) | Out-Null }
            $current = New-Object System.Collections.Generic.List[string]
        }
        if ($null -eq $current) { $current = New-Object System.Collections.Generic.List[string] }
        $current.Add($text) | Out-Null
    }
    if ($current) { $blocks.Add($current.ToArray()) | Out-Null }
    $evidence = New-Object System.Collections.Generic.List[object]
    foreach ($block in $blocks.ToArray()) {
        $blockText = (@($block) -join "`n")
        if ($blockText -notmatch '(?i)powershell\.exe|pwsh\.exe') { continue }
        if ($window) {
            $dateMatch = [regex]::Match($blockText, '(?im)^\s*(?:Date|Fecha)\s*:\s*(\S+)')
            if ($dateMatch.Success) {
                try {
                    $eventTime = ([datetime]$dateMatch.Groups[1].Value).ToUniversalTime()
                    # Keep only events from this run's warm-up window (with a
                    # small grace for log-flush jitter).
                    if ($eventTime -lt $window.AddMinutes(-10)) { continue }
                }
                catch { }
            }
        }
        $evidence.Add([ordered]@{
            student = [bool]($blockText -match [regex]::Escape($StudentUserName))
            line    = $blockText
        }) | Out-Null
    }
    return @($evidence.ToArray())
}

function Select-FirstVisitSmartAppControlEvidence {
    <#
    .SYNOPSIS
    CodeIntegrity events that name a product binary (Phase 6 B / 6.1 C).
    .DESCRIPTION
    Prefers the Phase 6.1 XML capture (file, PolicyId and correlation ids are
    preserved there) and falls back to the colon-tolerant /f:text blocks. Keeps
    the events whose id is in the decision set (3033/3034 blocked, 3076/3077
    audited) and whose text names one of the candidate files (the native host
    exe, the DNS engine, firefox). The literal block is preserved as evidence and
    `blocking` marks the enforced ids: only those may raise the product signal.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Events = $null,
        [string[]]$FileNames = @('OpenPath-NativeHost.exe', 'AcrylicDNSProxySvc.exe', 'AcrylicService.exe', 'openpathd.exe', 'firefox.exe'),
        [int[]]$DecisionIds = @(3033, 3034, 3076, 3077),
        [int[]]$BlockIds = @(3033, 3034)
    )
    $evidence = New-Object System.Collections.Generic.List[object]
    $xmlBlock = Get-FirstVisitWarmupField -InputObject $Events -Name 'codeIntegrityXml'
    $xmlText = [string](Get-FirstVisitWarmupField -InputObject $xmlBlock -Name 'xml')
    if ($xmlText -match '<Event') {
        foreach ($match in [regex]::Matches($xmlText, '(?s)<Event\b.*?</Event>')) {
            $block = $match.Value
            $idMatch = [regex]::Match($block, '<EventID>(\d+)</EventID>')
            if (-not $idMatch.Success) { continue }
            $id = [int]$idMatch.Groups[1].Value
            if ($DecisionIds -notcontains $id) { continue }
            $matchedFile = ''
            foreach ($name in @($FileNames)) {
                if ($block -match [regex]::Escape($name)) { $matchedFile = $name; break }
            }
            if (-not $matchedFile) { continue }
            $dateText = [string]([regex]::Match($block, 'SystemTime=''([^'']+)''').Groups[1].Value)
            $policy = [string]([regex]::Match($block, '(?im)<Data Name="PolicyId">([^<]*)</Data>').Groups[1].Value)
            $fileName = [string]([regex]::Match($block, '(?im)<Data Name="FileName">([^<]*)</Data>').Groups[1].Value)
            $line = if ($block.Length -gt 4000) { $block.Substring(0, 4000) + '...' } else { $block }
            $evidence.Add([ordered]@{
                    eventId  = $id
                    blocking = ($BlockIds -contains $id)
                    file     = $matchedFile
                    fileName = $fileName
                    policy   = $policy
                    date     = $dateText
                    line     = $line
                }) | Out-Null
        }
        return @($evidence.ToArray())
    }
    # Text fallback (no XML captured): split on Event[n] with or without colon.
    $blocks = New-Object System.Collections.Generic.List[object]
    $current = $null
    $textSource = Get-FirstVisitWarmupField -InputObject $Events -Name 'codeIntegrity'
    $textLines = @()
    if ($textSource -is [string]) { $textLines = @($textSource -split "`r?`n") }
    else { $textLines = @($textSource) }
    foreach ($line in $textLines) {
        $text = [string]$line
        if ($text -match '^\s*Event\[\d+\]:?') {
            if ($current) { $blocks.Add($current.ToArray()) | Out-Null }
            $current = New-Object System.Collections.Generic.List[string]
        }
        if ($null -eq $current) { $current = New-Object System.Collections.Generic.List[string] }
        $current.Add($text) | Out-Null
    }
    if ($current) { $blocks.Add($current.ToArray()) | Out-Null }
    foreach ($block in $blocks.ToArray()) {
        $blockText = (@($block) -join "`n")
        $id = -1
        $idMatch = [regex]::Match($blockText, '(?im)^\s*Event ID\s*:\s*(\d+)')
        if ($idMatch.Success) { $id = [int]$idMatch.Groups[1].Value }
        if ($DecisionIds -notcontains $id) { continue }
        $matchedFile = ''
        foreach ($name in @($FileNames)) {
            if ($blockText -match [regex]::Escape($name)) { $matchedFile = $name; break }
        }
        if (-not $matchedFile) { continue }
        $dateText = ''
        $dateMatch = [regex]::Match($blockText, '(?im)^\s*(?:Date|Fecha)\s*:\s*(\S+)')
        if ($dateMatch.Success) { $dateText = [string]$dateMatch.Groups[1].Value }
        $evidence.Add([ordered]@{
                eventId  = $id
                blocking = ($BlockIds -contains $id)
                file     = $matchedFile
                fileName = ''
                policy   = ''
                date     = $dateText
                line     = $blockText
            }) | Out-Null
    }
    return @($evidence.ToArray())
}

function Get-FirstVisitCodeIntegrityBounded {
    <#
    .SYNOPSIS
    Bounds a raw CodeIntegrity XML capture and reports the real loss.
    .DESCRIPTION
    Phase 8 H2: the guest reads the events newest first (the query filters the
    decision ids and the scene window), so a size cut drops the oldest events
    instead of the relevant recent ones. truncated is true when the awaited
    count cap, the byte cap or the persisted-string cap removed anything.
    #>
    param(
        [AllowNull()][string]$Xml = '',
        [int]$MaxEvents = 200,
        [int]$MaxBytes = 1048576,
        [int]$MaxPersistedChars = 8192
    )

    $text = if ($null -eq $Xml) { '' } else { [string]$Xml }
    $events = ([regex]::Matches($text, '(?s)<Event\s')).Count
    $truncated = ($events -gt $MaxEvents)
    if ($text.Length -gt $MaxBytes) {
        $text = $text.Substring(0, $MaxBytes)
        $truncated = $true
    }
    if ($text.Length -gt $MaxPersistedChars) {
        $text = $text.Substring(0, $MaxPersistedChars) + '...truncated'
        $truncated = $true
    }
    return [ordered]@{
        xml       = $text
        truncated = $truncated
        events    = $events
    }
}

function Get-OpenPathFirstVisitSacDecision {
    <#
    .SYNOPSIS
    Phase 6.1 C: Smart App Control counts as applied only with a positive
    control.
    .DESCRIPTION
    `applied` requires BOTH the DeviceGuard usermode code integrity enforcement
    status to be enforced (2) AND the MOTW control copy (ZoneId=3) to be
    blocked. The registry value, Defender status and CiTool listing are
    informational; they never decide on their own.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$SacState = $null,
        [AllowNull()][object]$SacControl = $null
    )
    $deviceGuard = Get-FirstVisitWarmupField -InputObject $SacState -Name 'deviceGuard'
    $umci = Get-FirstVisitWarmupField -InputObject $deviceGuard -Name 'umciEnforcementStatus'
    $umciApplied = ($null -ne $umci -and [int]$umci -eq 2)
    $plain = Get-FirstVisitWarmupField -InputObject $SacControl -Name 'plain'
    $motw = Get-FirstVisitWarmupField -InputObject $SacControl -Name 'motw'
    # Phase 8 H2: two samples per checkpoint. The samples travel in the
    # decision so a control that flips within the scene is visible; the signal
    # counts when any sample shows it (a block is the SAC-positive direction).
    $plainSamples = @(Get-FirstVisitWarmupField -InputObject $SacControl -Name 'plainSamples' | Where-Object { $null -ne $_ })
    if ($plainSamples.Count -eq 0 -and $plain) { $plainSamples = @($plain) }
    $motwSamples = @(Get-FirstVisitWarmupField -InputObject $SacControl -Name 'motwSamples' | Where-Object { $null -ne $_ })
    if ($motwSamples.Count -eq 0 -and $motw) { $motwSamples = @($motw) }
    $plainRan = $false
    foreach ($sample in $plainSamples) {
        $sampleStarted = Get-FirstVisitWarmupField -InputObject $sample -Name 'started'
        $sampleExit = Get-FirstVisitWarmupField -InputObject $sample -Name 'exitCode'
        if (([bool]$sampleStarted) -and ($null -ne $sampleExit) -and ([int]$sampleExit -in @(0, 7))) { $plainRan = $true }
    }
    $motwStarted = if ($motwSamples.Count -gt 0) { [bool](Get-FirstVisitWarmupField -InputObject $motwSamples[0] -Name 'started') } else { $null }
    $motwStartedCount = @($motwSamples | Where-Object { [bool](Get-FirstVisitWarmupField -InputObject $_ -Name 'started') }).Count
    $motwBlockedCount = $motwSamples.Count - $motwStartedCount
    $motwBlocked = ($motwSamples.Count -gt 0) -and ($motwBlockedCount -gt 0)
    return [ordered]@{
        umciEnforcementStatus     = if ($null -ne $umci) { [int]$umci } else { -1 }
        umciApplied               = $umciApplied
        plainRan                  = $plainRan
        motwStarted               = $motwStarted
        motwBlocked               = $motwBlocked
        plainSamples              = @($plainSamples)
        motwSamples               = @($motwSamples)
        motwBlockedCount          = $motwBlockedCount
        positiveControlConsistent = ($motwSamples.Count -eq 0) -or ($motwStartedCount -eq 0) -or ($motwBlockedCount -eq 0)
        applied                   = ($umciApplied -and $motwBlocked)
    }
}

function Get-FirstVisitHostSignalsVerdict {
    <#
    .SYNOPSIS
    Product verdict for the native host start (never a lane precondition).
    .DESCRIPTION
    Reasons (both PRODUCT):
      - native-host-blocked-by-appcontrol: the student's launcher interpreter
        was denied by AppLocker (8004 for powershell.exe/pwsh.exe);
      - native-host-blocked-by-smart-app-control: a Code Integrity block event
        (3033/3034/3076/3077/3089) names the native host (or the browser) and
        the host never started;
      - native-host-not-started: the template ships the per-user native host
        log but no `initialization completed` line appeared.
      - dns-engine-blocked-by-smart-app-control: a Code Integrity block event
        names openpathd, whether or not the host started.
    A build without the per-user log capability and without deny events yields
    no product reason (the signals are simply not observable).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Live = $null,
        [AllowNull()][object]$Events = $null,
        [AllowNull()][string]$Capabilities = '',
        [string]$StudentUserName = 'alumno',
        [string]$WindowStart = '',
        # Phase 6 B: Smart App Control evidence and the effective state.
        [AllowNull()][object]$CodeIntegrityEvents = $null,
        [string]$SmartAppControlState = '',
        # Phase 8 H2: product-side evidence for the SAC block (the build
        # diagnostics error written by the failed compiled-host build and the
        # compiled-health reason code), so the classification does not depend on
        # the lane only capturing the matching CodeIntegrity event.
        [AllowNull()][object]$HostCompile = $null,
        [AllowNull()][object]$HostRecompile = $null
    )
    $hostStarted = [bool](Get-FirstVisitWarmupField -InputObject $Live -Name 'hostStarted')
    $evidence = @(Select-FirstVisitAppControlEvidence -Events $Events -StudentUserName $StudentUserName -WindowStart $WindowStart)
    $blocked = ($evidence.Count -gt 0)
    $sacEvidence = @(Select-FirstVisitSmartAppControlEvidence -Events $CodeIntegrityEvents)
    $engineBlocked = (@($sacEvidence | Where-Object { $_.blocking -and $_.file -eq 'openpathd.exe' }).Count -gt 0)
    # A block of the engine does not explain a native host that did not start.
    $sacBlockedFromEvents = (@($sacEvidence | Where-Object { $_.blocking -and $_.file -ne 'openpathd.exe' }).Count -gt 0)
    $productSacEvidence = [ordered]@{}
    foreach ($source in @($HostCompile, $HostRecompile)) {
        if ($null -eq $source) { continue }
        foreach ($errorHolder in @(
                (Get-FirstVisitWarmupField -InputObject $source -Name 'buildDiagnostics'),
                (Get-FirstVisitWarmupField -InputObject $source -Name 'buildDiagnosticsJson'),
                (Get-FirstVisitWarmupField -InputObject $source -Name 'ensure')
            )) {
            $buildError = [string](Get-FirstVisitWarmupField -InputObject $errorHolder -Name 'error')
            if ($buildError -and ($buildError -match '(?i)smart app control')) {
                if (-not $productSacEvidence.Contains('buildError')) { $productSacEvidence['buildError'] = $buildError }
            }
        }
        $healthReason = [string](Get-FirstVisitWarmupField -InputObject $source -Name 'healthReasonCode')
        if (-not $healthReason) {
            $health = Get-FirstVisitWarmupField -InputObject $source -Name 'health'
            $healthReason = [string](Get-FirstVisitWarmupField -InputObject $health -Name 'ReasonCode')
        }
        if ($healthReason -eq 'native_host_smart_app_control_blocked') { $productSacEvidence['reasonCode'] = $healthReason }
    }
    $sacBlocked = ($sacBlockedFromEvents -or ($productSacEvidence.Keys.Count -gt 0))
    $hostLogCapable = $false
    $backgroundStartCapable = $false
    $diagnosticBatchCapable = $false
    foreach ($capability in @(([string]$Capabilities) -split ',')) {
        switch ($capability.Trim()) {
            'native-host-log' { $hostLogCapable = $true }
            'background-start' { $backgroundStartCapable = $true }
            'diagnostic-batch' { $diagnosticBatchCapable = $true }
        }
    }
    $productReasons = New-Object System.Collections.Generic.List[string]
    if (-not $hostStarted) {
        if ($sacBlocked) { $productReasons.Add('native-host-blocked-by-smart-app-control') }
        elseif ($blocked) { $productReasons.Add('native-host-blocked-by-appcontrol') }
        elseif ($hostLogCapable) { $productReasons.Add('native-host-not-started') }
    }
    if ($engineBlocked) { $productReasons.Add('dns-engine-blocked-by-smart-app-control') }
    $signals = [ordered]@{
        hostStarted          = $hostStarted
        hostPids             = @(Get-FirstVisitWarmupField -InputObject $Live -Name 'hostPids')
        firstInitLine        = [string](Get-FirstVisitWarmupField -InputObject $Live -Name 'firstInitLine')
        diagnosticLines      = [int](Get-FirstVisitWarmupField -InputObject $Live -Name 'diagnosticLines')
        backgroundStart      = [bool](Get-FirstVisitWarmupField -InputObject $Live -Name 'backgroundStart')
        diagnosticBatchFirst = [bool](Get-FirstVisitWarmupField -InputObject $Live -Name 'diagnosticBatchFirst')
        hostLogCapable       = $hostLogCapable
        backgroundStartCapable = $backgroundStartCapable
        diagnosticBatchCapable = $diagnosticBatchCapable
        smartAppControlState = [string]$SmartAppControlState
        blockedBySmartAppControl = ($sacBlocked -or $engineBlocked)
        productSacEvidence = $productSacEvidence
    }
    return [ordered]@{
        status               = if ($productReasons.Count -eq 0) { 'passed' } else { 'failed' }
        productReasons       = @($productReasons.ToArray())
        blockedByAppControl  = $blocked
        blockedBySmartAppControl = ($sacBlocked -or $engineBlocked)
        appControlEvidence   = $evidence
        smartAppControlEvidence = $sacEvidence
        productSacEvidence   = $productSacEvidence
        signals              = $signals
    }
}

function Invoke-OpenPathFirstVisitSacAssessmentUntilApplied {
    <#
    .SYNOPSIS
    Phase 8b: re-samples the SAC assessment until the positive control proves
    enforcement (bounded).
    .DESCRIPTION
    The SAC positive control flips within minutes on the lab image: right after
    apply the MOTW copy is blocked (4551), a few minutes later both copies run
    (permissive window) and later both are blocked again. A single checkpoint
    landing in the permissive window rejects an otherwise valid machine (lab
    dispatch 38141964263: umci=2, motwBlocked=False). Re-sample up to
    MaxAttempts times with DelaySeconds between attempts; the verdict still
    requires UMCI enforcement plus a blocked MOTW sample, so a truly
    unenforced machine still fails after the bounded attempts.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Assess,
        [int]$MaxAttempts = 3,
        [int]$DelaySeconds = 120,
        # Test seam: replaces Start-Sleep; receives the delay in seconds.
        [scriptblock]$Delay = $null
    )

    $attempt = 0
    $assessment = $null
    $decision = $null
    while ($attempt -lt $MaxAttempts) {
        $attempt++
        $assessment = & $Assess $attempt
        $decision = Get-OpenPathFirstVisitSacDecision `
            -SacState (Get-FirstVisitWarmupField -InputObject $assessment -Name 'state') `
            -SacControl (Get-FirstVisitWarmupField -InputObject $assessment -Name 'control')
        if ($decision.applied) {
            return [ordered]@{ applied = $true; attempts = $attempt; assessment = $assessment; decision = $decision }
        }
        if ($attempt -lt $MaxAttempts) {
            if ($Delay) { & $Delay $DelaySeconds } else { Start-Sleep -Seconds $DelaySeconds }
        }
    }
    return [ordered]@{ applied = $false; attempts = $attempt; assessment = $assessment; decision = $decision }
}

Export-ModuleMember -Function Get-FirstVisitPreconditionVerdict, Get-FirstVisitHostSignalsVerdict, Get-OpenPathFirstVisitSacDecision, Invoke-OpenPathFirstVisitSacAssessmentUntilApplied, Select-FirstVisitAppControlEvidence, Select-FirstVisitSmartAppControlEvidence, Get-FirstVisitCodeIntegrityBounded
