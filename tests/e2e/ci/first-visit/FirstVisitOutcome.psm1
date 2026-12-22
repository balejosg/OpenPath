# Phase 5.2 C1: first-visit scene outcome classification.
#
# The scene verdict is written by the controller BEFORE the heavy collect step
# (observe-verdict.json), so this pure function decides PASS / PRODUCT / INFRA
# from persisted evidence only. It is shared by the lane aggregator and the
# contract tests; the nightly of Phase 5 showed that a complete page
# self-report (all waves false) plus a hung collect must stay PRODUCT red, not
# INFRA.

function Get-OpenPathFirstVisitOutcomeField {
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

function Get-OpenPathFirstVisitDnsEngineSection {
    <#
    .SYNOPSIS
    Which DNS engine served one scene, and why it cannot be trusted.
    .DESCRIPTION
    Prepared is the evidence from the settle before the warm-up, Observed the
    evidence after the visit. `engine` is `mixed` when they differ; `reasons` is
    empty only when the same engine served both times and it is the one the
    product version should be on.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Prepared = $null,
        [AllowNull()][object]$Observed = $null
    )
    $before = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $Prepared -Name 'engine')
    $after = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $Observed -Name 'engine')
    $reasons = New-Object System.Collections.Generic.List[string]
    $engine = if ($after) { $after } else { $before }
    if (-not $before -or -not $after) { $reasons.Add('dns-engine-evidence-missing') | Out-Null }
    else {
        $notSettled = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $Prepared -Name 'notSettled')
        # The product postpones a switch when the network fails, without judging
        # the binary: that is the lab, not the product.
        if ($notSettled -match 'reason=dns-engine-network-unavailable') { $reasons.Add('dns-engine-network-unavailable') | Out-Null }
        elseif ($notSettled) { $reasons.Add('dns-engine-not-settled') | Out-Null }
        if ($before -ne $after) {
            $engine = 'mixed'
            $reasons.Add('dns-engine-changed-during-scene') | Out-Null
        }
        if ([string](Get-OpenPathFirstVisitOutcomeField -InputObject $Observed -Name 'phase') -eq 'switching') {
            $reasons.Add('dns-engine-switching') | Out-Null
        }
        elseif (-not [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $Observed -Name 'serving')) {
            $reasons.Add('dns-engine-not-serving') | Out-Null
        }
    }
    return [ordered]@{ engine = $engine; reasons = @($reasons.ToArray()); prepared = $Prepared; observed = $Observed }
}

function Get-OpenPathFirstVisitSceneOutcome {
    <#
    .SYNOPSIS
    Pure PASS / PRODUCT / INFRA decision for one first-visit scene.
    .DESCRIPTION
    Inputs are the persisted artifacts, not live state:
      - VerdictFile: observe-verdict.json (verdict + product reasons + probe),
      - Metrics: metrics.json (legacy authoritative verdict when no file),
      - observe/prepare errors for the literal cause.
    Rules:
      - a settled self-report with a failed verdict or product reasons is
        PRODUCT, even when metrics are missing (the Phase 5 nightly case);
      - a scene without a self-report cannot be measured: INFRA;
      - a green verdict with incomplete collect evidence is INFRA
        (evidence-incomplete), never a claimed pass;
      - without a verdict file the metrics verdict keeps deciding (legacy runs).
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$VerdictFile = $null,
        [AllowNull()][object]$Metrics = $null,
        [string]$ObserveStatus = '',
        [string]$ObserveError = '',
        [string]$ObserveReasonCode = '',
        [string]$PrepareError = '',
        # Phase 5.3 B4: the floor scenario is the environment control. Its
        # failures are fixture/DNS evidence, never a product verdict.
        [string]$Scenario = ''
    )
    $isFloor = ($Scenario -match 'first-visit-floor')
    # Phase 6 C: the real-site canary never fails the run: CANARY-PASS and
    # CANARY-RED are both non-blocking categories; only INFRA is a failure.
    $isSite = ($Scenario -match 'first-visit-site')
    # Phase 7 P1: a whole-VM stall overlapping a failed retention is INFRA.
    $infraVmStall = [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'infraVmStall')
    $outcome = [ordered]@{
        category            = 'UNKNOWN'
        verdict             = 'unknown'
        reasons             = @()
        error               = ''
        productReasons      = @()
        evidenceIncomplete  = $false
        blockedPathEnforced = $null
        blockedPathFinal    = $false
        hostStarted         = $null
        collectError        = ''
    }
    if ($VerdictFile) {
        $verdictObject = Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'verdict'
        $outcome.verdict = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $verdictObject -Name 'status')
        $outcome.reasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $verdictObject -Name 'reasons')
        $outcome.productReasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'productReasons')
        $outcome.evidenceIncomplete = [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'evidenceIncomplete')
        $outcome.blockedPathFinal = [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'blockedPathFinal')
        $outcome.collectError = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'collectError')
        $blockedPath = Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'blockedPathEnforced'
        if ($null -ne $blockedPath) { $outcome.blockedPathEnforced = [bool]$blockedPath }
        $hostStarted = Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'hostStarted'
        if ($null -ne $hostStarted) { $outcome.hostStarted = [bool]$hostStarted }
        # Every kind of scene: a visit without a known, serving engine that did
        # not change proves nothing about the product.
        $dnsEngine = Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'dnsEngine'
        $engineReasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $dnsEngine -Name 'reasons' | Where-Object { $_ })
        if ($engineReasons.Count -gt 0) {
            $environment = $isSite -or $isFloor -or ($engineReasons -contains 'dns-engine-evidence-missing') -or
                ($engineReasons -contains 'dns-engine-network-unavailable')
            $outcome.category = if ($environment) { 'INFRA' } else { 'PRODUCT' }
            $outcome.reasons = @(@($outcome.reasons | Where-Object { $_ }) + $engineReasons)
            $outcome.error = $engineReasons -join ','
            return [pscustomobject]$outcome
        }
        if ($isSite) {
            # Canary classification: the document was written by the controller
            # after the collect; evidence incompleteness (or an observe error
            # without a canary status) is INFRA, otherwise the canary status
            # itself is the category. Phase 6.1 B: a scene that never navigated
            # to the site host is INFRA site-not-navigated.
            $canaryStatus = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'canaryStatus')
            $siteNavigated = Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'siteNavigated'
            if ($outcome.evidenceIncomplete) {
                $outcome.category = 'INFRA'
                $outcome.error = if ($outcome.collectError) { $outcome.collectError } elseif ($ObserveError) { $ObserveError } else { 'evidence-incomplete' }
            }
            elseif ($null -ne $siteNavigated -and -not [bool]$siteNavigated) {
                $outcome.category = 'INFRA'
                $outcome.error = 'site-not-navigated'
            }
            elseif ($canaryStatus -in @('CANARY-PASS', 'CANARY-RED')) {
                if ($infraVmStall -and $canaryStatus -eq 'CANARY-RED') {
                    # Phase 7 P1: the retention that failed coincides with a
                    # whole-VM stall; the lane must not blame the product.
                    $outcome.category = 'INFRA'
                    $outcome.error = 'vm-stall'
                }
                else {
                    $outcome.category = $canaryStatus
                    $outcome.error = ''
                }
                $canaryReasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'canaryReasons')
                if ($canaryReasons.Count -gt 0) { $outcome.reasons = @($canaryReasons) }
            }
            elseif ($ObserveError) {
                $outcome.category = 'INFRA'
                $outcome.error = $ObserveError
            }
            else {
                $outcome.category = 'INFRA'
                $outcome.error = 'canary-status-missing'
            }
            return [pscustomobject]$outcome
        }
        # Phase 8d D1: the host-recovery scene keeps its own acceptance status
        # (manifest recovered within budget + student probe); the page
        # self-report is not its gate.
        if ($Scenario -match 'first-visit-host-recovery') {
            $hostRecoveryStatus = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'hostRecoveryStatus')
            if ($outcome.evidenceIncomplete) {
                $outcome.category = 'INFRA'
                $outcome.error = if ($outcome.collectError) { $outcome.collectError } elseif ($ObserveError) { $ObserveError } else { 'evidence-incomplete' }
            }
            elseif ($hostRecoveryStatus -eq 'HOST-RECOVERY-PASS') {
                $outcome.category = 'PASS'
                $outcome.error = ''
            }
            elseif ($hostRecoveryStatus -eq 'HOST-RECOVERY-RED') {
                $outcome.category = 'PRODUCT'
                $hostRecoveryReasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'hostRecoveryReasons')
                if ($hostRecoveryReasons.Count -gt 0) { $outcome.reasons = @($hostRecoveryReasons) }
                $outcome.error = if ($outcome.reasons.Count -gt 0) { (@($outcome.reasons) -join ',') } elseif ($ObserveError) { $ObserveError } else { 'host-recovery-red' }
            }
            elseif ($ObserveError) {
                $outcome.category = 'INFRA'
                $outcome.error = $ObserveError
            }
            else {
                $outcome.category = 'INFRA'
                $outcome.error = 'host-recovery-status-missing'
            }
            return [pscustomobject]$outcome
        }
        # Phase 8e: the SAC scenes keep their own acceptance status (two sampled
        # moments + positive control + host probe/recompile or watchdog warning);
        # the page self-report is not their gate.
        if ($Scenario -match 'first-visit-sac-') {
            $sacStatus = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'sacStatus')
            if ($outcome.evidenceIncomplete) {
                $outcome.category = 'INFRA'
                $outcome.error = if ($outcome.collectError) { $outcome.collectError } elseif ($ObserveError) { $ObserveError } else { 'evidence-incomplete' }
            }
            elseif ($sacStatus -eq 'SAC-PASS') {
                $outcome.category = 'PASS'
                $outcome.error = ''
            }
            elseif ($sacStatus -eq 'SAC-RED') {
                $outcome.category = 'PRODUCT'
                $sacReasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject (Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'sac') -Name 'reasons')
                if ($sacReasons.Count -gt 0) { $outcome.reasons = @($sacReasons) }
                $outcome.error = if ($outcome.reasons.Count -gt 0) { (@($outcome.reasons) -join ',') } elseif ($ObserveError) { $ObserveError } else { 'sac-red' }
            }
            elseif ($ObserveError) {
                $outcome.category = 'INFRA'
                $outcome.error = $ObserveError
            }
            else {
                $outcome.category = 'INFRA'
                $outcome.error = 'sac-status-missing'
            }
            return [pscustomobject]$outcome
        }
        if ($Metrics) {
            $outcome.evidenceIncomplete = $outcome.evidenceIncomplete -or [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'evidenceIncomplete')
            if (-not $outcome.collectError) { $outcome.collectError = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'collectError') }
            if ($null -eq $outcome.blockedPathEnforced) {
                $metricsBlocked = Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'blockedPathEnforced'
                if ($null -ne $metricsBlocked) { $outcome.blockedPathEnforced = [bool]$metricsBlocked }
            }
        }
        $reportPresent = [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $VerdictFile -Name 'reportPresent')
        if (-not $reportPresent) {
            $outcome.category = 'INFRA'
            $outcome.error = if ($ObserveError) { $ObserveError } else { 'no-self-report' }
        }
        elseif ($outcome.verdict -ne 'passed' -or $outcome.productReasons.Count -gt 0) {
            $outcome.category = 'PRODUCT'
            if ($ObserveError) { $outcome.error = $ObserveError }
            elseif ($outcome.reasons.Count -gt 0) { $outcome.error = (@($outcome.reasons) -join ',') }
            else { $outcome.error = (@($outcome.productReasons) -join ',') }
        }
        elseif (($null -ne $Metrics) -and -not $outcome.evidenceIncomplete) {
            $outcome.category = 'PASS'
        }
        else {
            $outcome.category = 'INFRA'
            $outcome.evidenceIncomplete = $true
            if ($outcome.collectError) { $outcome.error = $outcome.collectError }
            elseif ($ObserveError) { $outcome.error = $ObserveError }
            else { $outcome.error = 'evidence-incomplete' }
        }
        if ($isFloor -and $outcome.category -eq 'PRODUCT') {
            # The floor is an environment control: a red floor means the
            # fixture/DNS/warm-session path could not deliver the waves, not a
            # product regression.
            $outcome.category = 'INFRA'
            $outcome.error = 'floor-not-green: ' + [string]$outcome.error
        }
        if ($infraVmStall -and $outcome.category -eq 'PRODUCT') {
            # Phase 7 P1: the failure window coincides with a whole-VM stall.
            $outcome.category = 'INFRA'
            $outcome.error = ('vm-stall: ' + [string]$outcome.error).TrimEnd(' ', ':')
        }
        return [pscustomobject]$outcome
    }
    if ($Metrics) {
        $outcome.verdict = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'verdict')
        $outcome.reasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'reasons')
        $warmup = Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'warmup'
        $outcome.productReasons = @(Get-OpenPathFirstVisitOutcomeField -InputObject $warmup -Name 'productReasons')
        $outcome.evidenceIncomplete = [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'evidenceIncomplete')
        $metricsBlocked = Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'blockedPathEnforced'
        if ($null -ne $metricsBlocked) { $outcome.blockedPathEnforced = [bool]$metricsBlocked }
        $outcome.hostStarted = [bool](Get-OpenPathFirstVisitOutcomeField -InputObject $warmup -Name 'hostStarted')
        if ($outcome.verdict -ne 'passed' -or $outcome.productReasons.Count -gt 0) { $outcome.category = 'PRODUCT' }
        elseif ($outcome.evidenceIncomplete) {
            $outcome.category = 'INFRA'
            $outcome.error = if ($ObserveError) { $ObserveError } else { 'evidence-incomplete' }
        }
        else { $outcome.category = 'PASS' }
        if ($isFloor -and $outcome.category -eq 'PRODUCT') {
            $outcome.category = 'INFRA'
            $outcome.error = 'floor-not-green: ' + [string]$outcome.error
        }
        return [pscustomobject]$outcome
    }
    $outcome.category = 'INFRA'
    $outcome.error = if ($ObserveError) { $ObserveError }
        elseif ($PrepareError) { $PrepareError }
        else { 'no-metrics-no-error' }
    if ($ObserveReasonCode -and $outcome.error -eq 'no-metrics-no-error') { $outcome.error = "no-metrics-$ObserveReasonCode" }
    return [pscustomobject]$outcome
}

function Get-OpenPathFirstVisitRetryReason {
    <#
    .SYNOPSIS
    Why one scene deserves a single repeat; empty when its verdict stands.
    .DESCRIPTION
    Only lab trouble qualifies: a scene that could not be measured (INFRA), or
    a red verdict from a scene whose sampler recorded whole-VM pauses. The
    pauses come in bursts that slow the worker beyond the hold budget without
    one of them covering the failed hold exactly, so `infraVmStall` misses
    them. The repeat decides the result; a product failure measured without
    pauses is never repeated.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Category,
        [AllowNull()][object]$Metrics = $null
    )
    if ($Category -eq 'INFRA') { return 'infra' }
    if ($Category -eq 'PRODUCT') {
        $stall = Get-OpenPathFirstVisitOutcomeField -InputObject $Metrics -Name 'stall'
        if ([bool](Get-OpenPathFirstVisitOutcomeField -InputObject $stall -Name 'vmStall')) { return 'vm-stall' }
    }
    return ''
}

function Get-OpenPathFirstVisitSceneRetryReason {
    <#
    .SYNOPSIS
    Retry reason of one finished scene, from its evidence directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$SceneRoot,
        [Parameter(Mandatory = $true)][string]$Scenario
    )
    $evidence = @{}
    foreach ($name in @('prepare', 'observe', 'observe-verdict', 'metrics')) {
        $path = Join-Path $SceneRoot "$name.json"
        $evidence[$name] = $null
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            try { $evidence[$name] = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json } catch { $evidence[$name] = $null }
        }
    }
    $observeStatus = [string](Get-OpenPathFirstVisitOutcomeField -InputObject $evidence['observe'] -Name 'status')
    $observeError = if ($observeStatus -and $observeStatus -ne 'passed') { [string](Get-OpenPathFirstVisitOutcomeField -InputObject $evidence['observe'] -Name 'error') } else { '' }
    $outcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile $evidence['observe-verdict'] -Metrics $evidence['metrics'] `
        -ObserveStatus $observeStatus -ObserveError $observeError -Scenario $Scenario
    return Get-OpenPathFirstVisitRetryReason -Category $outcome.category -Metrics $evidence['metrics']
}

Export-ModuleMember -Function Get-OpenPathFirstVisitDnsEngineSection, Get-OpenPathFirstVisitSceneOutcome, Get-OpenPathFirstVisitOutcomeField, Get-OpenPathFirstVisitRetryReason, Get-OpenPathFirstVisitSceneRetryReason
