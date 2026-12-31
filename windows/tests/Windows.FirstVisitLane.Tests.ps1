# Phase 3A first-visit lane tests: fixture-host learnability, self-report
# verdict and metrics extraction. No hypervisor or network access required.

Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxWindowsLab.psm1') -Force

Describe 'First-visit lane' {
    Context 'Fixture hosts under RuntimeDependency.Policy' {
        BeforeAll {
            $policyPath = Join-Path $PSScriptRoot '..\lib\internal\RuntimeDependency.Policy.ps1'
            $anchor = 'anchor1-ab12cd.192.168.1.150.sslip.io'
            $dependency = 'styles1-ab12cd.192.168.1.150.sslip.io'
            $blocked = 'blocked9-ab12cd.192.168.1.150.sslip.io'
            function Invoke-PolicyProbe {
                param([string]$Anchor, [string]$Dependency, [string[]]$Whitelist = @(), [string[]]$Blocked = @())
                $script = @"
`$ErrorActionPreference='Stop'
. '$policyPath'
`$result = Test-OpenPathRuntimeDependencyCandidate -Message ([pscustomobject]@{ anchorHost = '$Anchor'; dependencyHost = '$Dependency'; requestType = 'stylesheet' }) -WhitelistedDomains @($((($Whitelist | ForEach-Object { "'" + $_ + "'" }) -join ','))) -BlockedSubdomains @($((($Blocked | ForEach-Object { "'" + $_ + "'" }) -join ','))) -SkipOverlayCheck
Write-Output ('VALID=' + [string]`$result.Valid)
"@
                $scriptPath = Join-Path $TestDrive ('policy-probe-' + [guid]::NewGuid().ToString('N') + '.ps1')
                Set-Content -LiteralPath $scriptPath -Value $script -Encoding UTF8
                try {
                    $output = & (Get-Process -Id $PID).Path -NoProfile -File $scriptPath | Select-Object -Last 1
                }
                finally {
                    Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
                }
                return $output -eq 'VALID=True'
            }
        }

        It 'Accepts a fixture dependency host when the anchor is whitelisted' {
            Invoke-PolicyProbe -Anchor $anchor -Dependency $dependency -Whitelist @($anchor) | Should -BeTrue
        }

        It 'Rejects the dependency when the anchor is not whitelisted' {
            Invoke-PolicyProbe -Anchor $anchor -Dependency $dependency -Whitelist @() | Should -BeFalse
        }

        It 'Rejects the never-learnable host through the blocked-subdomains section' {
            Invoke-PolicyProbe -Anchor $anchor -Dependency $blocked -Whitelist @($anchor) -Blocked @($blocked) | Should -BeFalse
        }

        It 'Skips a dependency that is already whitelisted instead of learning it again' {
            $script = @"
`$ErrorActionPreference='Stop'
. '$policyPath'
`$result = Test-OpenPathRuntimeDependencyCandidate -Message ([pscustomobject]@{ anchorHost = '$anchor'; dependencyHost = 'www.example.org'; requestType = 'stylesheet' }) -WhitelistedDomains @('$anchor','example.org') -BlockedSubdomains @() -SkipOverlayCheck
Write-Output ('SKIPPED=' + [string]`$result.Result.skipped)
"@
            $scriptPath = Join-Path $TestDrive ('policy-probe-' + [guid]::NewGuid().ToString('N') + '.ps1')
            Set-Content -LiteralPath $scriptPath -Value $script -Encoding UTF8
            try {
                (& (Get-Process -Id $PID).Path -NoProfile -File $scriptPath | Select-Object -Last 1) | Should -Be 'SKIPPED=True'
            }
            finally {
                Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
            }
        }
    }

    Context 'Self-report verdict' {
        BeforeAll {
            function New-FirstVisitPlanFixture {
                return [pscustomobject]@{
                    anchors = [pscustomobject]@{
                        a1 = [pscustomobject]@{ host = 'anchor1-x.192.168.1.150.sslip.io'; roles = [pscustomobject]@{} }
                        a2 = [pscustomobject]@{ host = 'anchor2-x.192.168.1.150.sslip.io'; roles = [pscustomobject]@{} }
                    }
                    controlDependencies = @('styles1-x.192.168.1.150.sslip.io')
                    neverLearnable     = 'blocked9-x.192.168.1.150.sslip.io'
                }
            }
            function New-FirstVisitReportFixture {
                param(
                    [int]$Core = 3000,
                    [int]$Deferred = 5000,
                    [int]$Api = 7000,
                    [int]$Loads = 1,
                    [bool]$ApiPainted = $true,
                    [bool]$BlockedCssFailed = $true
                )
                return [pscustomobject]@{
                    anchor = 'a1'
                    loads  = $Loads
                    waves  = [pscustomobject]@{
                        cssApplied = $true; coreExecuted = $true; imageLoaded = $true
                        deferredExecuted = $true; apiPainted = $ApiPainted
                        fontLoaded = $true; blockedCssFailed = $BlockedCssFailed
                    }
                    marks  = [pscustomobject]@{ core = $Core; deferred = $Deferred; api = $Api }
                }
            }
        }

        It 'Passes a settled visit with all three waves inside 15 s and no reloads' {
            $plan = New-FirstVisitPlanFixture
            $verdict = Get-OpenPathFirstVisitReportVerdict -Report (New-FirstVisitReportFixture) -Plan $plan -Scenario 'first-visit-settled'
            $verdict.status | Should -Be 'passed'
            $verdict.reloads | Should -Be 0
            $verdict.fontLoaded | Should -BeTrue
            $verdict.neverLearnableBlocked | Should -BeTrue
        }

        It 'Fails a settled visit that reloaded (W/W2 allow zero reloads)' {
            $plan = New-FirstVisitPlanFixture
            $verdict = Get-OpenPathFirstVisitReportVerdict -Report (New-FirstVisitReportFixture -Loads 2) -Plan $plan -Scenario 'first-visit-settled'
            $verdict.status | Should -Be 'failed'
            $verdict.reasons | Should -Contain 'too-many-reloads'
        }

        It 'Passes a class-boot visit inside 30 s with at most one reload' {
            $plan = New-FirstVisitPlanFixture
            $report = New-FirstVisitReportFixture -Core 20000 -Deferred 24000 -Api 28000 -Loads 2
            $verdict = Get-OpenPathFirstVisitReportVerdict -Report $report -Plan $plan -Scenario 'first-visit-class-boot'
            $verdict.status | Should -Be 'passed'
            $verdict.reloads | Should -Be 1
        }

        It 'Fails a class-boot visit when a wave is incomplete or over 30 s' {
            $plan = New-FirstVisitPlanFixture
            $incomplete = Get-OpenPathFirstVisitReportVerdict -Report (New-FirstVisitReportFixture -ApiPainted $false) -Plan $plan -Scenario 'first-visit-class-boot'
            $incomplete.status | Should -Be 'failed'
            $overThreshold = Get-OpenPathFirstVisitReportVerdict -Report (New-FirstVisitReportFixture -Core 20000 -Deferred 24000 -Api 31000) -Plan $plan -Scenario 'first-visit-class-boot'
            $overThreshold.status | Should -Be 'failed'
            $overThreshold.reasons | Should -Contain 'wave3-incomplete-or-over-threshold'
        }

        It 'Never passes without a self-report' {
            $plan = New-FirstVisitPlanFixture
            $verdict = Get-OpenPathFirstVisitReportVerdict -Report $null -Plan $plan -Scenario 'first-visit-settled'
            $verdict.status | Should -Be 'failed'
            $verdict.reasons | Should -Contain 'self-report-missing'
        }

        It 'Fails when the never-learnable host was not blocked by the client' {
            $plan = New-FirstVisitPlanFixture
            $verdict = Get-OpenPathFirstVisitReportVerdict -Report (New-FirstVisitReportFixture -BlockedCssFailed $false) -Plan $plan -Scenario 'first-visit-settled'
            $verdict.status | Should -Be 'failed'
            $verdict.reasons | Should -Contain 'never-learnable-host-not-blocked'
        }
    }

    Context 'Controller dispatch (fake transport)' {
        BeforeAll {
            function New-FirstVisitFakePlan {
                # Built as an object so no key/value JSON literal with an
                # API-shaped key ever lands in the repository text (gitleaks).
                $roles = [ordered]@{
                    styles   = 'styles1-ab12cd.192.168.1.150.sslip.io'
                    core     = 'core1-ab12cd.192.168.1.150.sslip.io'
                    deferred = 'deferred1-ab12cd.192.168.1.150.sslip.io'
                    font     = 'font1-ab12cd.192.168.1.150.sslip.io'
                    image    = 'image1-ab12cd.192.168.1.150.sslip.io'
                    fetchsvc = 'api1-ab12cd.192.168.1.150.sslip.io'
                }
                $plan = [ordered]@{
                    schemaVersion    = 1
                    runId            = '12345'
                    anchors          = [ordered]@{
                        a1 = [ordered]@{ host = 'anchor1-ab12cd.192.168.1.150.sslip.io'; roles = $roles }
                        a2 = [ordered]@{ host = 'anchor2-ab12cd.192.168.1.150.sslip.io'; roles = [ordered]@{} }
                    }
                    controlDependencies = @($roles.Values)
                    neverLearnable   = 'blocked9-ab12cd.192.168.1.150.sslip.io'
                    unlisted         = 'unlisted8-ab12cd.192.168.1.150.sslip.io'
                    whitelistHosts   = @('anchor1-ab12cd.192.168.1.150.sslip.io', 'anchor2-ab12cd.192.168.1.150.sslip.io')
                    blockedSubdomains = @('blocked9-ab12cd.192.168.1.150.sslip.io')
                }
                return ($plan | ConvertTo-Json -Depth 8 -Compress)
            }
            function New-FirstVisitReportJson {
                param([int]$Loads = 1, [int]$ApiMark = 7000)
                return @"
{"schemaVersion":1,"runId":"12345","anchor":"a1","anchorHost":"anchor1-ab12cd.192.168.1.150.sslip.io","navigationType":"navigate","loads":$Loads,"waves":{"cssApplied":true,"fontLoaded":true,"imageLoaded":true,"coreExecuted":true,"deferredExecuted":true,"apiPainted":true,"blockedCssFailed":true},"blockedPathEnforced":true,"blockedPathFinal":true,"marks":{"start":1,"core":3000,"deferred":5000,"api":$ApiMark,"load":$ApiMark},"timings":{}}
"@
            }
            function New-FirstVisitTestState {
                param([string]$PlanJson, [string]$ReportJson = '', [int]$ApiMark = 7000)
                $state = [pscustomobject]@{
                    Calls            = [System.Collections.Generic.List[string]]::new()
                    PlanJson         = $PlanJson
                    ReportJson       = $ReportJson
                    ApiMark          = $ApiMark
                    LocalByLeaf      = @{}
                    GuestByLeaf      = @{}
                    GuestFiles       = @{}
                    EmptyBlockSteps  = @()
                    ResponseOverrides = @{}
                    EngineResult     = '{"status":"passed","body":{"state":{"dnsEngine":{"engine":"acrylic","phase":"stable","serving":true,"error":"","servingPid":100,"bootAt":"2026-10-01 19:00:00"}},"session":""}}'
                    Scripts          = @{}
                    Dumps            = 0
                }
                return $state
            }
            function New-FirstVisitTestTransport {
                param([Parameter(Mandatory = $true)][object]$State)
                $script:FirstVisitTestState = $State
                return @{
                    EnsureLock = { param($LockFile, $Owner, $TtlSeconds, $WaitSeconds = 900) $script:FirstVisitTestState.Calls.Add('EnsureLock'); $true }
                    UpdateLockHeartbeat = { param($LockFile, $Owner) $script:FirstVisitTestState.Calls.Add('UpdateLockHeartbeat'); $true }
                    ReleaseLock = { param($LockFile, $Owner) $script:FirstVisitTestState.Calls.Add('ReleaseLock'); $true }
                    InvokeHostCommand = {
                        param($ArgumentList, $InputText)
                        $first = [string](@($ArgumentList)[0])
                        $script:FirstVisitTestState.Calls.Add("InvokeHostCommand:$first")
                        if ($first -eq 'python3') {
                            # The DNS fixture probe must answer like the lab resolver.
                            return 'DNS-OK'
                        }
                        if ($first -eq 'curl') {
                            if ($script:FirstVisitTestState.ReportJson) {
                                return ('{"runId":"12345","requests":9,"browserRequests":8,"lastReport":' + $script:FirstVisitTestState.ReportJson + '}')
                            }
                            return ($script:FirstVisitTestState.PlanJson)
                        }
                        if ($first -eq 'bash') {
                            $joined = (@($ArgumentList) -join ' ')
                            if ($joined -match 'sha256sum') { return 'fake-template-xpi-sha' }
                            return 'ok'
                        }
                        return 'ok'
                    }
                    CopyFileToHost = { param($LocalPath, $RemotePath) $script:FirstVisitTestState.Calls.Add('CopyFileToHost:' + (Split-Path -Leaf $LocalPath)); $true }
                    GetVmStatus = { param($Vmid) 'stopped' }
                    StopVm = { param($Vmid) $script:FirstVisitTestState.Calls.Add('StopVm') }
                    StartVm = { param($Vmid) $script:FirstVisitTestState.Calls.Add('StartVm') }
                    RollbackVm = { param($Vmid, $Snapshot) $script:FirstVisitTestState.Calls.Add('RollbackVm') }
                    WaitGuestReady = { param($Vmid, $TimeoutSeconds) $true }
                    GetGuestOsInfo = { param($Vmid) [pscustomobject]@{ productType = 'client'; editionId = 'Education'; productName = 'Windows 11 Education'; build = '26100'; architecture = 'x64' } }
                    GetGuestBootId = { param($Vmid) 'boot-1' }
                    RequestGuestReboot = { param($Vmid) $script:FirstVisitTestState.Calls.Add('RequestGuestReboot') }
                    WaitGuestRebooted = { param($Vmid, $PreviousBootId, $TimeoutSeconds) $script:FirstVisitTestState.Calls.Add('WaitGuestRebooted'); 'boot-2' }
                    PublishArtifact = {
                        param($StagingDir, $LocalPath)
                        $leaf = Split-Path -Leaf $LocalPath
                        $script:FirstVisitTestState.LocalByLeaf[$leaf] = $LocalPath
                        [pscustomobject]@{ url = 'http://192.0.2.10:18080/' + $leaf }
                    }
                    RemoveHostStaging = { param($StagingDir) }
                    DownloadGuestArtifact = {
                        param($Vmid, $Url, $GuestPath)
                        $leaf = [IO.Path]::GetFileName($Url)
                        $script:FirstVisitTestState.GuestByLeaf[$leaf] = $GuestPath
                    }
                    GetGuestFileSha256 = {
                        param($Vmid, $GuestPath)
                        foreach ($leaf in $script:FirstVisitTestState.GuestByLeaf.Keys) {
                            if ($script:FirstVisitTestState.GuestByLeaf[$leaf] -eq $GuestPath -and $script:FirstVisitTestState.LocalByLeaf.ContainsKey($leaf)) {
                                return (Get-FileHash -LiteralPath $script:FirstVisitTestState.LocalByLeaf[$leaf] -Algorithm SHA256).Hash.ToLowerInvariant()
                            }
                        }
                        return ''
                    }
                    RemoveGuestStaging = { param($Vmid, $GuestPath) $true }
                    CaptureScreendump = { param($Vmid, $LocalPath) $script:FirstVisitTestState.Dumps += 1; $true }
                    InvokeGuestPowerShell = {
                        param($Vmid, $Script, $TimeoutSeconds)
                        $fileMatch = [regex]::Match([string]$Script, "ReadAllText\('([^']+)'\)")
                        if ($fileMatch.Success) {
                            $path = $fileMatch.Groups[1].Value
                            $script:FirstVisitTestState.Calls.Add("ReadGuestFile:$path")
                            if ($script:FirstVisitTestState.GuestFiles.ContainsKey($path)) { return [string]$script:FirstVisitTestState.GuestFiles[$path] }
                            return 'MISSING'
                        }
                        $phaseMatch = [regex]::Match([string]$Script, "-Phase '([^']+)'")
                        $stepMatch = [regex]::Match([string]$Script, "-Step '([^']+)'")
                        if (-not $stepMatch.Success) { return 'ok' }
                        $phase = $phaseMatch.Groups[1].Value
                        $step = $stepMatch.Groups[1].Value
                        $script:FirstVisitTestState.Calls.Add("InvokeGuestPowerShell:$phase/$step")
                        $script:FirstVisitTestState.Scripts["$phase/$step"] = [string]$Script
                        $responses = @{
                            'prepare/install'   = '{"status":"passed","body":{"state":{"install":{"ready":true}},"session":""}}'
                            'prepare/configure' = '{"status":"passed","body":{"state":{"registered":true,"firefoxPolicy":{"installationMode":"force_installed","fileInstallUrl":"http://192.168.1.150/api/extensions/firefox/openpath.xpi","registryInstallUrl":"http://192.168.1.150/api/extensions/firefox/openpath.xpi"}},"session":""}}'
                            'prepare/dns-engine-settle' = $script:FirstVisitTestState.EngineResult
                            'observe/dns-engine-state' = $script:FirstVisitTestState.EngineResult
                            'prepare/stage-xpi' = '{"status":"passed","body":{"state":{"xpi":{"sha256":"fake-template-xpi-sha","version":"1.2.3","bytes":254161},"xpiUpload":"200"},"session":""}}'
                            'prepare/warmup'    = '{"status":"passed","body":{"state":{"fixtureBeforeLaunch":{"serverNow":1000.0,"xpiCount":1},"closeBeforeWarmup":{"forced":false}},"session":""}}'
                            'prepare/session'   = '{"status":"passed","body":{"state":{"session":"alumno","sessionLogonAt":"2026-10-01T19:59:00.0000000Z"},"session":"alumno"}}'
                            'prepare/wait-firefox' = '{"status":"passed","body":{"state":{"firefox":[{"pid":2,"created":"2026-10-01T19:59:20.0000000Z"}]},"session":""}}'
                            'prepare/verify-warmup' = '{"status":"passed","body":{"state":{"warmupVerification":{"status":"passed","reasons":[]},"preconditions":{"status":"passed","reasons":[]},"hostSignals":{"hostStarted":true,"hostPids":["42"],"firstInitLine":"Native host initialization completed pid=42","diagnosticLines":3,"backgroundStart":true,"diagnosticBatchFirst":true},"liveSignals":{"hostStarted":true,"hostPids":["42"],"backgroundStart":true,"diagnosticBatchFirst":true,"diagnosticLines":3},"xpiFetch":{"fetched":true,"afterArmSeconds":1.9,"baseCount":1,"count":2},"extension":{"found":true,"active":true,"userDisabled":false,"appDisabled":false,"version":"1.2.3"},"closeAfterWarmup":{"forced":true}},"session":""}}'
                            'prepare/host-signals' = '{"status":"passed","body":{"state":{"hostSignals":{"hostStarted":true,"hostPids":["42"],"firstInitLine":"Native host initialization completed pid=42","appControl":{"enableNonAdminAppControl":true,"nonAdminAppControlMode":"Enforced","appControlProfile":"ClassroomStandard"},"restrictedGroup":["alumno"],"manifestPath":"C:\\OpenPath\\native\\whitelist_native_host.json","wrapperPath":"C:\\OpenPath\\native\\OpenPath-NativeHost.cmd"}},"session":""}}'
                            'prepare/host-events' = '{"status":"passed","body":{"state":{"hostEvents":{"events8004":[],"events8007":[]}},"session":""}}'
                            'prepare/sac-control' = '{"status":"passed","body":{"state":{"sacControl":{"ran":true,"languageMode":"FullLanguage","csc":"C:\\csc.exe","compileExit":0,"plain":{"started":true,"exitCode":7},"motw":{"started":true,"exitCode":7},"cleaned":true,"error":""}},"session":""}}'
                            'prepare/sac-apply' = '{"status":"passed","body":{"state":{"sacApply":{"previousValue":2,"appliedValue":1,"ciTool":{"exists":true,"exit":0,"raw":["policy"]},"at":"2026-10-07T00:00:00Z"}},"session":""}}'
                            'prepare-sac/sac-state' = '{"status":"passed","body":{"state":{"sacState":{"registryValue":1,"smartAppControlState":"On","languageMode":"FullLanguage","deviceGuard":{"umciEnforcementStatus":2,"ciEnforcementStatus":2,"securityServicesRunning":[1,2]},"ciTool":{"exists":true,"exit":0,"mode":"text","raw":["policy"],"json":""},"defender":{"status":{"amServiceEnabled":true,"smartAppControlState":"On"},"policy":[],"disabledByPolicy":[],"error":""},"codeIntegrityXml":{"exit":0,"xml":"","truncated":false,"events":0},"agentState":{},"at":"2026-10-07T00:00:01Z"}},"session":""}}'
                            'prepare-sac/sac-control' = '{"status":"passed","body":{"state":{"sacControl":{"ran":true,"languageMode":"FullLanguage","csc":"C:\\csc.exe","compileExit":0,"plain":{"started":true,"exitCode":7},"motw":{"started":false,"nativeError":1260,"error":"blocked by policy"},"cleaned":true,"error":""}},"session":""}}'
                            'observe/session'   = '{"status":"passed","body":{"state":{"session":"alumno","sessionLogonAt":"2026-10-01T20:00:00.0000000Z"},"session":"alumno"}}'
                            'observe/visit'     = '{"status":"passed","body":{"state":{"arm":{"mode":"in-session"},"anchor":"a1"},"session":""}}'
                            'observe/wait-firefox' = '{"status":"passed","body":{"state":{"launchedAt":"2026-10-01T20:00:30.0000000Z","firefox":[{"pid":3,"created":"2026-10-01T20:00:30.0000000Z"}],"firefoxLog":[]},"session":""}}'
                            'observe/collect'   = '{"status":"passed","body":{"state":{"collect":{"diagnostics":{"lines":3,"hostStarted":true,"backgroundStart":true,"batchFirst":true,"reloadReasons":["reloaded"],"all":["stage=extension-diagnostic {\"kind\":\"reload-decision\",\"reason\":\"reloaded\"}","stage=extension-diagnostic {\"kind\":\"background-start\"}","stage=extension-diagnostic {\"kind\":\"hold-outcome\",\"outcome\":\"released-budget\"}"]},"startupProfiles":["stage=startup-profile processToScriptMs=6341 pingMs=2210 firstEnqueueMs=120"]}},"session":""}}'
                            'observe/host-probe' = '{"status":"passed","body":{"state":{"hostProbe":{"scriptFound":true,"error":"","result":{"hostExists":true,"compiledHostPresent":true,"manifestHealthy":true,"manifestTargetsCompiledHost":true,"pingResponded":true,"readsResponded":true,"portalProtocolResponded":true,"deniedPowershell":true,"responses":[{"action":"ping","success":true}]}}},"session":""}}'
                            'observe/security'  = '{"status":"passed","body":{"state":{"overlay":{"unexpected":[],"missing":[]}},"session":""}}'
                            'cleanup/cleanup'   = '{"status":"passed","body":{"state":{"clean":{"rootGone":true}},"session":""}}'
                        }
                        $key = "$phase/$step"
                        if (-not $responses.ContainsKey($key)) { throw "first-visit-fake-missing-$key" }
                        if ($script:FirstVisitTestState.ResponseOverrides.ContainsKey($key)) {
                            return ("<<<GUEST_RESULT>>>`n" + $script:FirstVisitTestState.ResponseOverrides[$key] + "`n<<<END_GUEST_RESULT>>>`n__HARNESS_EXIT__=0")
                        }
                        if ($script:FirstVisitTestState.EmptyBlockSteps -contains $key) {
                            # Phase 3A.2 red-b r1: markers present, body empty.
                            return "<<<GUEST_RESULT>>>`n`n<<<END_GUEST_RESULT>>>`n__HARNESS_EXIT__=1"
                        }
                        return ("<<<GUEST_RESULT>>>`n" + $responses[$key] + "`n<<<END_GUEST_RESULT>>>`n__HARNESS_EXIT__=0")
                    }
                }
            }
            function New-FirstVisitTestConfig {
                return [pscustomobject]@{
                    schemaVersion   = 1
                    mode            = 'acceptance'
                    sshHost         = 'lab-host'
                    sshCommand      = 'ssh'
                    scpCommand      = 'scp'
                    hostAddress     = '192.168.1.150'
                    lockFile        = '/run/openpath-desktop-survival.lock'
                    hostStagingRoot = '/var/tmp/openpath-first-visit'
                    timeoutSeconds  = 600
                    scenarios       = @{
                        'win11-education-existing-empty' = [pscustomobject]@{
                            vmid                  = 111
                            baselineSnapshot      = 'surf-snap'
                            expectedEditionId     = 'Education'
                            initialProfileExisted = $true
                        }
                    }
                }
            }
            function New-FirstVisitTestPayload {
                param(
                    [Parameter(Mandatory = $true)][string]$ArtifactsRoot,
                    [Parameter(Mandatory = $true)][string]$TemplatePath,
                    [Parameter(Mandatory = $true)][string]$PersonalizedExePath,
                    [string]$Phase = 'prepare',
                    [string]$Scenario = 'first-visit-settled',
                    [string]$SmartAppControl = '',
                    [string]$SiteUrl = '',
                    [string]$SiteWhitelist = ''
                )
                return [pscustomobject]@{
                    schemaVersion    = 2
                    suiteKind        = 'FirstVisit'
                    runId            = '12345'
                    runAttempt       = 1
                    scenarioId       = "$Scenario-r1"
                    phase            = $Phase
                    sourceCommitSha  = 'abc123'
                    correlationNonce = '0123456789abcdef0123456789abcdef'
                    outputPath       = Join-Path $ArtifactsRoot 'observation.json'
                    artifactsRoot    = $ArtifactsRoot
                    templatePath     = $TemplatePath
                    templateSha256   = (Get-FileHash -LiteralPath $TemplatePath -Algorithm SHA256).Hash.ToLowerInvariant()
                    personalizedExePath = $PersonalizedExePath
                    personalizedExeSha256 = (Get-FileHash -LiteralPath $PersonalizedExePath -Algorithm SHA256).Hash.ToLowerInvariant()
                    firstVisit       = [pscustomobject]@{ scenario = $Scenario; repetition = 1; labScenario = 'win11-education-existing-empty'; templateXpiSha256 = 'fake-template-xpi-sha'; smartAppControl = $SmartAppControl; siteUrl = $SiteUrl; siteWhitelist = $SiteWhitelist }
                }
            }

            function New-FirstVisitFakeSitePlan {
                # Phase 6.1: a site plan (real URL as the anchor, no fixture
                # dependency set) for the site-class-boot canary dispatch test.
                $plan = [ordered]@{
                    schemaVersion       = 1
                    runId               = '12345'
                    siteMode            = $true
                    siteUrl             = 'https://www.example.invalid/'
                    siteDomains         = @('example.invalid')
                    anchors             = [ordered]@{
                        a1 = [ordered]@{ host = 'www.example.invalid'; url = 'https://www.example.invalid/'; roles = [ordered]@{} }
                    }
                    controlDependencies = @()
                    neverLearnable      = ''
                    unlisted            = ''
                    whitelistHosts      = @('example.invalid')
                    blockedSubdomains   = @()
                }
                return ($plan | ConvertTo-Json -Depth 8 -Compress)
            }
        }

        BeforeEach {
            # The capture offsets live in the module scope; inject a single
            # immediate capture so the dispatch tests never sleep for screendumps.
            & (Get-Module ProxmoxWindowsLab) {
                $script:OpenPathFirstVisitCaptureOffsets = @(0)
                $script:OpenPathFirstVisitRefreshSettleSeconds = 0
                $script:OpenPathFirstVisitObserveSettleSeconds = 0
                $script:OpenPathFirstVisitHotWindowSeconds = 0
                $script:OpenPathFirstVisitHotSecondSettleSeconds = 0
                $script:OpenPathFirstVisitReportGraceSeconds = 0
                $script:OpenPathFirstVisitReportWaitSeconds = 0
                # Phase 6: the post-security settle and the inter-attempt retry
                # are knobs; the dispatch tests zero them (each was spending
                # 20 s + 15 s per observe test and the Windows shard hit its
                # per-file timeout).
                $script:OpenPathFirstVisitSecuritySettleSeconds = 0
                $script:OpenPathFirstVisitStepRetryDelaySeconds = 0
            }
            $script:FirstVisitArtifacts = Join-Path $TestDrive ('first-visit-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:FirstVisitArtifacts -Force | Out-Null
            $script:FirstVisitTemplate = Join-Path $script:FirstVisitArtifacts 'template.exe'
            $script:FirstVisitPersonalized = Join-Path $script:FirstVisitArtifacts 'personalized.exe'
            Set-Content -LiteralPath $script:FirstVisitTemplate -Value 'template-bytes' -Encoding ASCII
            Set-Content -LiteralPath $script:FirstVisitPersonalized -Value 'personalized-bytes' -Encoding ASCII
        }

        It 'Dispatches a FirstVisit prepare phase: fixture, staged harness, install, configure and warmup' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $result.phase | Should -Be 'prepare'
            $result.scenarioId | Should -Be 'first-visit-settled-r1'
            @($state.Calls) | Should -Contain 'CopyFileToHost:fixture_server.py'
            @($state.Calls) | Should -Contain 'CopyFileToHost:dns_fixture.py'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/install'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/configure'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/stage-xpi'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/warmup'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/verify-warmup'
            $result.observation.state.verification.status | Should -Be 'passed'
            $result.observation.state.xpi.sha256 | Should -Be 'fake-template-xpi-sha'
            $result.observation.state.xpiServedSha256 | Should -Be 'fake-template-xpi-sha'
            $result.observation.state.plan.anchors.a1.host | Should -Be 'anchor1-ab12cd.192.168.1.150.sslip.io'
        }

        It 'Recovers the prepare result from the guest file when stdout loses the block' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $state.EmptyBlockSteps = @('prepare/verify-warmup')
            $state.GuestFiles['C:\Windows\Temp\openpath-desktop-survival\12345-1-first-visit-settled-r1\result-prepare-verify-warmup.json'] =
                '{"status":"passed","step":"verify-warmup","failures":[],"body":{"state":{"preconditions":{"status":"passed","reasons":[]},"hostSignals":{"hostStarted":false},"warmupVerification":{"status":"passed","reasons":[]}},"session":""}}'
            $transport = New-FirstVisitTestTransport -State $state
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            @($state.Calls | Where-Object { $_ -like 'ReadGuestFile:*result-prepare-verify-warmup.json' }).Count | Should -BeGreaterThan 0
            (Get-Content -LiteralPath (Join-Path $script:FirstVisitArtifacts 'guest-prepare-verify-warmup.result-source.txt') -Raw) | Should -Match 'result-file'
        }

        It 'Stops the prepare as INFRA when a lane precondition fails' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $state.ResponseOverrides['prepare/verify-warmup'] = '{"status":"passed","body":{"state":{"preconditions":{"status":"failed","reasons":["xpi-not-fetched"]},"hostSignals":{"hostStarted":false},"warmupVerification":{"status":"failed","reasons":["xpi-not-fetched"]}},"session":""}}'
            $transport = New-FirstVisitTestTransport -State $state
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport } |
                Should -Throw '*first-visit-precondition-failed-xpi-not-fetched*'
        }

        It 'Settles the DNS engine before anything is measured and keeps it in the state' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            $payload.firstVisit | Add-Member -NotePropertyName templateDnsEngine -NotePropertyValue 'openpathd'
            $state.EngineResult = $state.EngineResult.Replace('"engine":"acrylic"', '"engine":"openpathd"')

            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport

            $result.observation.state.dnsEngine.engine | Should -Be 'openpathd'
            $calls = @($state.Calls)
            $settle = [array]::IndexOf($calls, 'InvokeGuestPowerShell:prepare/dns-engine-settle')
            $settle | Should -BeGreaterThan ([array]::IndexOf($calls, 'InvokeGuestPowerShell:prepare/configure'))
            $settle | Should -BeLessThan ([array]::IndexOf($calls, 'InvokeGuestPowerShell:prepare/warmup'))
            $state.Scripts['prepare/dns-engine-settle'] | Should -Match "-DnsEngine 'openpathd'"

            # The staged helper finds the product files it needs next to it.
            $guestRoot = Join-Path $script:FirstVisitArtifacts 'guest-root'
            foreach ($leaf in @($state.GuestByLeaf.Keys | Where-Object { $state.GuestByLeaf[$_] -like '*\dns-engine\*' })) {
                $relative = ($state.GuestByLeaf[$leaf] -split '\\dns-engine\\')[1] -replace '\\', [IO.Path]::DirectorySeparatorChar
                $target = Join-Path $guestRoot $relative
                New-Item -ItemType Directory -Path (Split-Path -Parent $target) -Force | Out-Null
                Copy-Item -LiteralPath $state.LocalByLeaf[$leaf] -Destination $target
            }
            $helper = Join-Path $guestRoot (Join-Path 'tests' (Join-Path 'e2e' (Join-Path 'ci' 'windows-dns-engine.ps1')))
            $command = "`$ErrorActionPreference = 'Stop'; . '$helper'; (Get-OpenPathE2EDnsEngineRecord -OpenPathRoot '$guestRoot').ActiveEngine"
            (& (Get-Process -Id $PID).Path -NoProfile -Command $command | Select-Object -Last 1) | Should -Be 'acrylic'
        }

        It 'Stops the prepare when no DNS engine serves' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $state.EngineResult = '{"status":"failed","failures":["dns-engine-not-serving: port 53 is not owned"],"body":{"state":{}}}'
            $transport = New-FirstVisitTestTransport -State $state
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized

            { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport } |
                Should -Throw '*dns-engine*'
            @($state.Calls) | Should -Not -Contain 'InvokeGuestPowerShell:prepare/warmup'
        }

        It 'Writes the engine that served the visit into the verdict: <Name>' -ForEach @(
            @{ Name = 'unchanged'; After = 'acrylic'; Engine = 'acrylic'; Reasons = '' }
            @{ Name = 'changed during the visit'; After = 'openpathd'; Engine = 'mixed'; Reasons = 'dns-engine-changed-during-scene' }
        ) {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            $state.EngineResult = $state.EngineResult.Replace('"engine":"acrylic"', "`"engine`":`"$After`"")
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'

            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport

            $verdict = Get-Content -LiteralPath (Join-Path $script:FirstVisitArtifacts 'observe-verdict.json') -Raw | ConvertFrom-Json
            $verdict.dnsEngine.engine | Should -Be $Engine
            (@($verdict.dnsEngine.reasons) -join ',') | Should -Be $Reasons
            $result.observation.state.metrics.dnsEngine | Should -Be $Engine
            $state.Scripts['observe/dns-engine-state'] | Should -Match "-DnsEngine 'acrylic'"
        }

        It 'Dispatches a settled observe phase and writes a passing metrics verdict' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $result.observation.state.verdict.status | Should -Be 'passed'
            $result.observation.state.verdict.reloads | Should -Be 0
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:observe/visit'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:observe/collect'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:observe/security'
            $state.Dumps | Should -BeGreaterThan 0
            $metricsPath = Join-Path $script:FirstVisitArtifacts 'metrics.json'
            (Test-Path -LiteralPath $metricsPath) | Should -BeTrue
            (Get-Content -LiteralPath $metricsPath -Raw | ConvertFrom-Json).verdict | Should -Be 'passed'
        }

        It 'Dispatches a class-boot observe phase: reboot, session, visit within the window' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Scenario 'first-visit-class-boot'
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson -Loads 2
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe' -Scenario 'first-visit-class-boot'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $result.observation.state.verdict.status | Should -Be 'passed'
            $result.observation.state.visitDelaySeconds | Should -Be 30
            @($state.Calls) | Should -Contain 'RequestGuestReboot'
            @($state.Calls) | Should -Contain 'WaitGuestRebooted'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:observe/session'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:observe/visit'
        }

        It 'Requests a reboot before every SAC wait and proves enforcement in prepare' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Scenario 'first-visit-class-boot' -SmartAppControl 'on'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $result.observation.state.sacDecision.applied | Should -BeTrue
            @($result.observation.state.sacCycles).Count | Should -Be 1
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/sac-control'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare/sac-apply'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare-sac/sac-state'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:prepare-sac/sac-control'
            # Phase 6.1 fix: the (buggy) SAC cycle waited for a reboot nobody
            # requested; between sac-apply and the first assessment there must
            # be exactly one RequestGuestReboot BEFORE the WaitGuestRebooted.
            $calls = @($state.Calls)
            $applyIndex = [array]::IndexOf($calls, 'InvokeGuestPowerShell:prepare/sac-apply')
            $stateIndex = [array]::IndexOf($calls, 'InvokeGuestPowerShell:prepare-sac/sac-state')
            $applyIndex | Should -BeGreaterOrEqual 0
            $stateIndex | Should -BeGreaterThan $applyIndex
            $between = @($calls[$applyIndex..$stateIndex])
            @($between | Where-Object { $_ -eq 'RequestGuestReboot' }).Count | Should -Be 1
            @($between | Where-Object { $_ -eq 'WaitGuestRebooted' }).Count | Should -Be 1
            $requestRel = [array]::IndexOf($between, 'RequestGuestReboot')
            $waitRel = [array]::IndexOf($between, 'WaitGuestRebooted')
            $requestRel | Should -BeLessThan $waitRel
        }

        It 'Writes the canary verdict for a site-class-boot observe scene' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakeSitePlan)
            $state.ResponseOverrides['observe/collect'] = '{"status":"passed","body":{"state":{"collect":{"diagnostics":{"lines":2,"hostStarted":true},"canaryDiagnostics":["2026-10-07 08:00:00 [INFO] [NativeHost] [PID:1] stage=extension-diagnostic {\"kind\":\"navigation\",\"host\":\"www.example.invalid\",\"ts\":1791380590510}"],"overlayHosts":[],"mozExtract":[],"openpathTail":[],"holds":0,"mozFileNames":[]}},"session":""}}'
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Scenario 'first-visit-site-class-boot' -SiteUrl 'https://www.example.invalid/' -SiteWhitelist 'example.invalid'
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe' -Scenario 'first-visit-site-class-boot' -SiteUrl 'https://www.example.invalid/' -SiteWhitelist 'example.invalid'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $verdictPath = Join-Path $script:FirstVisitArtifacts 'observe-verdict.json'
            (Test-Path -LiteralPath $verdictPath) | Should -BeTrue
            $doc = Get-Content -LiteralPath $verdictPath -Raw | ConvertFrom-Json
            $doc.source | Should -Be 'canary'
            $doc.canary | Should -BeTrue
            $doc.canaryStatus | Should -Be 'CANARY-RED'
            $doc.siteNavigated | Should -BeTrue
            $result.observation.state.canary.status | Should -Be 'CANARY-RED'
        }

        It 'Restores collect values that traveled as part files' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            # The collect result references one oversized key as a part file.
            $state.ResponseOverrides['observe/collect'] = '{"status":"passed","body":{"state":{"collect":{"diagnostics":{"lines":1,"all":{"firstVisitPart":"body_state_collect_diagnostics_all.json","count":1}},"startupProfiles":[]}},"resultParts":{"body.state.collect.diagnostics.all":"body_state_collect_diagnostics_all.json"},"session":""}}'
            $partPath = 'C:\Windows\Temp\openpath-desktop-survival\12345-1-first-visit-settled-r1\result-observe-collect.json.parts\body_state_collect_diagnostics_all.json'
            $state.GuestFiles[$partPath] = '["stage=extension-diagnostic {\"kind\":\"reload-decision\",\"reason\":\"reloaded\"}"]'
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            @($state.Calls | Where-Object { $_ -like "ReadGuestFile:*$partPath" }).Count | Should -BeGreaterThan 0
            # The part was merged back before the metrics consumed it.
            $result.observation.state.metrics.diagnosticLines | Should -Be 1
            $result.observation.state.metrics.reloadReasons | Should -Contain 'reloaded'
            (Test-Path -LiteralPath (Join-Path $script:FirstVisitArtifacts 'guest-observe-collect.part-body_state_collect_diagnostics_all.json')) | Should -BeTrue
        }

        It 'Computes metrics when the serializer dropped the collect subtree' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            # The serializer dropped the collect subtree (naming it) but the step
            # itself passed: the scene must still produce metrics, not throw.
            $state.ResponseOverrides['observe/collect'] = '{"status":"passed","body":{"state":{"session":""},"bodySerializationFailures":["body.state.collect"]}}'
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $result.observation.state.metrics.diagnosticLines | Should -Be 0
            (Test-Path -LiteralPath (Join-Path $script:FirstVisitArtifacts 'metrics.json')) | Should -BeTrue
        }

        It 'Keeps the verdict when the collect step fails and marks the evidence incomplete' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            $state.ResponseOverrides['observe/collect'] = '{"status":"failed","failures":["collect-timeout"],"body":{"state":{}}}'
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            # The verdict was written before the collect and survives it.
            $result.observation.state.verdict.status | Should -Be 'passed'
            $result.observation.state.evidenceIncomplete | Should -BeTrue
            $result.observation.state.metrics.evidenceIncomplete | Should -BeTrue
            $result.observation.state.metrics.collectError | Should -Match 'collect-timeout'
            $verdictPath = Join-Path $script:FirstVisitArtifacts 'observe-verdict.json'
            (Test-Path -LiteralPath $verdictPath) | Should -BeTrue
            $verdictFile = Get-Content -LiteralPath $verdictPath -Raw | ConvertFrom-Json
            $verdictFile.reportPresent | Should -BeTrue
            $verdictFile.evidenceIncomplete | Should -BeTrue
            (Test-Path -LiteralPath (Join-Path $script:FirstVisitArtifacts 'metrics.json')) | Should -BeTrue
        }

        It 'Persists a self-report-missing verdict instead of aborting the scene' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            # No ReportJson: the fixture never saw the page report.
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            $result.observation.state.verdict.status | Should -Be 'failed'
            $verdictFile = Get-Content -LiteralPath (Join-Path $script:FirstVisitArtifacts 'observe-verdict.json') -Raw | ConvertFrom-Json
            $verdictFile.reportPresent | Should -BeFalse
        }

        It 'Carries the prepare AppControl product reason into the verdict file' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $state.ResponseOverrides['prepare/host-signals'] = '{"status":"passed","body":{"state":{"hostSignals":{"hostStarted":false,"hostPids":[],"firstInitLine":"","diagnosticLines":0,"backgroundStart":false,"diagnosticBatchFirst":false}},"session":""}}'
            $state.ResponseOverrides['prepare/host-events'] = '{"status":"passed","body":{"state":{"hostEvents":{"events8004":["Event[0]: denied C:\\\\Windows\\\\System32\\\\WindowsPowerShell\\\\v1.0\\\\powershell.exe for alumno"],"events8007":[]}},"session":""}}'
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $verdictFile = Get-Content -LiteralPath (Join-Path $script:FirstVisitArtifacts 'observe-verdict.json') -Raw | ConvertFrom-Json
            @($verdictFile.productReasons) | Should -Contain 'native-host-blocked-by-appcontrol'
            $verdictFile.blockedByAppControl | Should -BeTrue
        }

        It 'Carries the student host probe evidence into the metrics (Phase 5.2 E2)' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:observe/host-probe'
            $probe = $result.observation.state.metrics.studentHostProbe
            $probe.compiledHostPresent | Should -BeTrue
            $probe.pingResponded | Should -BeTrue
            $probe.manifestTargetsCompiledHost | Should -BeTrue
            $probe.deniedPowershell | Should -BeTrue
        }

        It 'Writes a per-step trace with timings for every guest step' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $preparePayload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized
            Invoke-OpenPathProxmoxControllerPhase -Payload $preparePayload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            $state.ReportJson = New-FirstVisitReportJson
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'observe'
            Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport | Out-Null
            foreach ($phase in @('prepare', 'observe')) {
                $stepName = if ($phase -eq 'prepare') { 'verify-warmup' } else { 'collect' }
                $tracePath = Join-Path $script:FirstVisitArtifacts "$phase-step-trace.json"
                (Test-Path -LiteralPath $tracePath) | Should -BeTrue -Because $phase
                $trace = @((Get-Content -LiteralPath $tracePath -Raw | ConvertFrom-Json))
                $entries = @($trace | Where-Object { $_.phase -eq $phase -and $_.step -eq $stepName })
                $entries.Count | Should -BeGreaterThan 0 -Because $phase
                $entry = $entries[-1]
                $entry.elapsedMs | Should -BeGreaterThan -1
                $entry.status | Should -Be 'passed'
                $entry.startedAt | Should -Not -BeNullOrEmpty
                # The running entry is updated in place, never duplicated.
                $entries.Count | Should -Be 1
            }
        }
        It 'Skips the guest uninstall when cleanup rolls the snapshot back' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $statePath = Join-Path $script:FirstVisitArtifacts 'acceptance-state.json'
            [IO.File]::WriteAllText($statePath, '{"harnessGuestPath":"C:\\Windows\\Temp\\openpath-first-visit-harness.ps1"}', [Text.UTF8Encoding]::new($false))
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'cleanup'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-FirstVisitTestConfig) -Transport $transport
            $result.status | Should -Be 'passed'
            @($state.Calls) | Should -Not -Contain 'InvokeGuestPowerShell:cleanup/cleanup'
            @($state.Calls) | Should -Contain 'StopVm'
            @($state.Calls) | Should -Contain 'RollbackVm'
            $result.observation.state.uninstall.skipped | Should -BeTrue
            $result.observation.state.uninstall.reason | Should -Be 'snapshot-rollback'
        }

        It 'Runs the guest uninstall when the lab disabled the snapshot rollback' {
            $state = New-FirstVisitTestState -PlanJson (New-FirstVisitFakePlan)
            $transport = New-FirstVisitTestTransport -State $state
            $statePath = Join-Path $script:FirstVisitArtifacts 'acceptance-state.json'
            [IO.File]::WriteAllText($statePath, '{"harnessGuestPath":"C:\\Windows\\Temp\\openpath-first-visit-harness.ps1"}', [Text.UTF8Encoding]::new($false))
            $config = New-FirstVisitTestConfig
            $config | Add-Member -NotePropertyName restoreBaseline -NotePropertyValue $false
            $payload = New-FirstVisitTestPayload -ArtifactsRoot $script:FirstVisitArtifacts -TemplatePath $script:FirstVisitTemplate -PersonalizedExePath $script:FirstVisitPersonalized -Phase 'cleanup'
            $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config $config -Transport $transport
            $result.status | Should -Be 'passed'
            @($state.Calls) | Should -Contain 'InvokeGuestPowerShell:cleanup/cleanup'
            @($state.Calls) | Should -Contain 'StopVm'
            @($state.Calls) | Should -Not -Contain 'RollbackVm'
            $result.observation.state.uninstall.rootGone | Should -BeTrue
        }
    }

    Context 'Metrics extraction' {
        It 'Accepts an empty diagnostics and startup-profile set (host-blocked visit)' {
            # A blocked native host emits no E1 lines; the metrics call must not
            # fail binding an empty array (Phase 3A.3 observe failure).
            $plan = [pscustomobject]@{
                anchors = [pscustomobject]@{ a1 = [pscustomobject]@{ host = 'anchor1-x'; roles = [pscustomobject]@{} } }
                controlDependencies = @('styles1-x')
                neverLearnable = 'blocked9-x'
            }
            $report = [pscustomobject]@{ anchor = 'a1'; loads = 1; waves = [pscustomobject]@{ cssApplied = $false }; marks = [pscustomobject]@{} }
            $verdict = [pscustomobject]@{ status = 'failed'; reasons = @('wave1-incomplete-or-over-threshold'); waves = $null; timesMs = $null; reloads = 0 }
            $metrics = Get-OpenPathFirstVisitMetrics -Plan $plan -Scenario 'first-visit-settled' -Report $report `
                -DiagnosticLines @() -StartupProfiles @() -FixtureState $null -Verdict $verdict
            $metrics.verdict | Should -Be 'failed'
            $metrics.diagnosticLines | Should -Be 0
        }

        It 'Extracts reload reasons and host startup numbers from the E1 lines' {
            $plan = [pscustomobject]@{
                anchors = [pscustomobject]@{ a1 = [pscustomobject]@{ host = 'anchor1-x'; roles = [pscustomobject]@{} } }
                controlDependencies = @('styles1-x')
                neverLearnable = 'blocked9-x'
            }
            $report = [pscustomobject]@{ anchor = 'a1'; loads = 2; waves = [pscustomobject]@{}; marks = [pscustomobject]@{} }
            $verdict = [pscustomobject]@{ status = 'passed'; reasons = @(); waves = $null; timesMs = $null; reloads = 1 }
            $metrics = Get-OpenPathFirstVisitMetrics -Plan $plan -Scenario 'first-visit-class-boot' -Report $report `
                -DiagnosticLines @(
                    'stage=extension-diagnostic {"kind":"reload-decision","reason":"reloaded"}',
                    'stage=extension-diagnostic {"kind":"reload-decision","reason":"navigation-mismatch"}',
                    'stage=extension-diagnostic {"kind":"hold-outcome","outcome":"released-budget"}'
                ) `
                -StartupProfiles @('stage=startup-profile processToScriptMs=6341 pingMs=9210 firstEnqueueMs=448') `
                -FixtureState $null -Verdict $verdict
            $metrics.reloadReasons | Should -Contain 'reloaded'
            $metrics.reloadReasons | Should -Contain 'navigation-mismatch'
            $metrics.holdOutcomes | Should -Be 1
            $metrics.diagnosticLines | Should -Be 3
            $metrics.hostProfile[0].pingMs | Should -Be 9210
            $metrics.hostProfile[0].processToScriptMs | Should -Be 6341
        }
    }

    Context 'Warm-up preconditions and product host signals (Phase 3A.3 L2)' {
        BeforeAll {
            $script:FirstVisitHarnessPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1'
            $script:FirstVisitModulesRoot = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit'
            Import-Module (Join-Path $script:FirstVisitModulesRoot 'FirstVisitWarmup.psm1') -Force
            Import-Module (Join-Path $script:FirstVisitModulesRoot 'FirstVisitResult.psm1') -Force
            Import-Module (Join-Path $script:FirstVisitModulesRoot 'FirstVisitTemplateSource.psm1') -Force
            # The lane tests never touch a real install (Phase 3A.3): the
            # modules under test are pure and this root stays a temporary.
            $script:FirstVisitTempRoot = Join-Path ([IO.Path]::GetTempPath()) ('openpath-first-visit-tests-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:FirstVisitTempRoot -Force | Out-Null
            $env:OPENPATH_WINDOWS_ROOT = $script:FirstVisitTempRoot
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:FirstVisitHarnessPath, [ref]$tokens, [ref]$parseErrors)
            foreach ($name in @('Get-WarmupLiveSignals', 'Get-ExtensionEntryFromJson')) {
                $definition = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true) | Select-Object -First 1
                if (-not $definition) { throw "first-visit-harness-function-missing: $name" }
                . ([scriptblock]::Create($definition.Extent.Text))
            }
        }
        AfterAll {
            Remove-Item Env:\OPENPATH_WINDOWS_ROOT -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $script:FirstVisitTempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }

        It 'Reads the live host start, background-start and diagnostic batch from native-host.log lines' {
            $lines = @(
                'stage=extension-diagnostic {"kind":"background-start"}',
                'Native host initialization completed pid=4242 log=C:\Users\alumno\AppData\Local\OpenPath\native-host.log',
                'stage=extension-diagnostic-batch first=true received=50 written=50 dropped=0 pid=4242'
            )
            $live = Get-WarmupLiveSignals -Lines $lines
            $live.hostStarted | Should -BeTrue
            $live.hostPids | Should -Contain '4242'
            $live.backgroundStart | Should -BeTrue
            $live.diagnosticBatchFirst | Should -BeTrue
        }

        It 'Treats a stale extensions.json without the add-on as not-registered and finds an active entry after close' {
            $stale = Get-ExtensionEntryFromJson -JsonText '{"schemaVersion":35,"addons":[{"id":"default-theme@mozilla.org","active":true}]}'
            $stale.parsed | Should -BeTrue
            $stale.found | Should -BeFalse
            $active = Get-ExtensionEntryFromJson -JsonText '{"addons":[{"id":"openpath-block-monitor@openpath","version":"2.0.1","active":true,"userDisabled":false,"appDisabled":false,"location":4,"signedState":2}]}'
            $active.found | Should -BeTrue
            $active.active | Should -BeTrue
            $active.version | Should -Be '2.0.1'
            (Get-ExtensionEntryFromJson -JsonText 'not json').parsed | Should -BeFalse
        }

        It 'Fails the lane preconditions with explicit reasons (INFRA), never the host start' {
            $stale = Get-ExtensionEntryFromJson -JsonText '{"schemaVersion":35,"addons":[{"id":"default-theme@mozilla.org","active":true}]}'
            $pre = Get-FirstVisitPreconditionVerdict -XpiFetched $false -ExtensionState $stale
            $pre.status | Should -Be 'failed'
            $pre.reasons | Should -Contain 'xpi-not-fetched'

            $pre = Get-FirstVisitPreconditionVerdict -XpiFetched $true -ExtensionState $stale
            $pre.reasons | Should -Contain 'xpi-fetched-not-registered'

            $inactive = Get-ExtensionEntryFromJson -JsonText '{"addons":[{"id":"openpath-block-monitor@openpath","version":"2.0.1","active":false,"userDisabled":true,"appDisabled":false}]}'
            $pre = Get-FirstVisitPreconditionVerdict -XpiFetched $true -ExtensionState $inactive
            $pre.reasons | Should -Contain 'extension-registered-inactive'

            $mismatch = Get-ExtensionEntryFromJson -JsonText '{"addons":[{"id":"openpath-block-monitor@openpath","version":"1.0.0","active":true,"userDisabled":false,"appDisabled":false}]}'
            $pre = Get-FirstVisitPreconditionVerdict -XpiFetched $true -ExtensionState $mismatch -ExpectedVersion '2.0.1'
            ($pre.reasons -join ',') | Should -Match 'extension-version-mismatch:1\.0\.0-expected-2\.0\.1'

            $good = Get-ExtensionEntryFromJson -JsonText '{"addons":[{"id":"openpath-block-monitor@openpath","version":"2.0.1","active":true,"userDisabled":false,"appDisabled":false}]}'
            (Get-FirstVisitPreconditionVerdict -XpiFetched $true -ExtensionState $good -ExpectedVersion '2.0.1').status | Should -Be 'passed'
        }

        It 'Reports the native host start as a product reason without aborting the visit' {
            $live = Get-WarmupLiveSignals -Lines @()
            $hostVerdict = Get-FirstVisitHostSignalsVerdict -Live $live -Events $null -Capabilities 'native-host-log,background-start,diagnostic-batch'
            $hostVerdict.status | Should -Be 'failed'
            $hostVerdict.productReasons | Should -Contain 'native-host-not-started'
            $hostVerdict.blockedByAppControl | Should -BeFalse
            $hostVerdict.signals.hostStarted | Should -BeFalse
            $hostVerdict.signals.backgroundStartCapable | Should -BeTrue
        }

        It 'Names the AppLocker deny when the student launcher interpreter was blocked' {
            $events = [ordered]@{
                events8004 = @(
                    'Event[0]:',
                    '  Date: 2026-10-03T07:30:00.1234567Z',
                    '  Description:',
                    '  %WINDIR%\System32\WindowsPowerShell\v1.0\powershell.exe was prevented from running by policy. Target user: alumno',
                    'Event[1]:',
                    '  Date: 2026-10-03T07:30:01.1234567Z',
                    '  Description:',
                    '  %WINDIR%\System32\notepad.exe was prevented from running by policy. Target user: alumno'
                )
            }
            $hostVerdict = Get-FirstVisitHostSignalsVerdict -Live (Get-WarmupLiveSignals -Lines @()) -Events $events -Capabilities 'native-host-log' -StudentUserName 'alumno' -WindowStart '2026-10-03T07:20:00Z'
            $hostVerdict.status | Should -Be 'failed'
            $hostVerdict.productReasons | Should -Contain 'native-host-blocked-by-appcontrol'
            $hostVerdict.productReasons | Should -Not -Contain 'native-host-not-started'
            $hostVerdict.blockedByAppControl | Should -BeTrue
            $hostVerdict.appControlEvidence[0].student | Should -BeTrue
        }

        It 'Ignores unrelated and pre-window 8004 events' {
            $events = [ordered]@{
                events8004 = @(
                    '  Date: 2026-10-02T06:00:00Z',
                    '  powershell.exe was prevented from running by policy (yesterday)',
                    '  Date: 2026-10-03T07:30:00Z',
                    '  cmd.exe was prevented from running by policy'
                )
            }
            $hostVerdict = Get-FirstVisitHostSignalsVerdict -Live (Get-WarmupLiveSignals -Lines @()) -Events $events -Capabilities 'native-host-log' -WindowStart '2026-10-03T07:20:00Z'
            $hostVerdict.productReasons | Should -Contain 'native-host-not-started'
            $hostVerdict.blockedByAppControl | Should -BeFalse
        }

        It 'Does not claim a reason when the build cannot emit the host log' {
            $hostVerdict = Get-FirstVisitHostSignalsVerdict -Live (Get-WarmupLiveSignals -Lines @()) -Events $null -Capabilities ''
            @($hostVerdict.productReasons).Count | Should -Be 0
            $hostVerdict.status | Should -Be 'passed'
        }

        It 'Keeps the guest harness free of any browser-policy rewrite' {
            $text = Get-Content -LiteralPath $script:FirstVisitHarnessPath -Raw
            $text | Should -Not -Match 'Set-LabFirefoxPolicy'
            $text | Should -Not -Match 'Install-DistributedExtension'
            $text | Should -Not -Match 'reg\.exe.*ExtensionSettings'
            $text | Should -Not -Match 'distribution\\extensions'
            $text | Should -Not -Match 'file:///'
            $text | Should -Not -Match 'WriteAllText\(\$policyPath'
        }

        It 'Keeps the risky policy and event reads in separate bounded steps' {
            $text = Get-Content -LiteralPath $script:FirstVisitHarnessPath -Raw
            $text | Should -Not -Match 'Get-NativeHostDiagnostics'
            $text | Should -Not -Match 'Get-AppLockerPolicy'
            $text | Should -Match 'host-signals'
            $text | Should -Match 'host-events'
            $text | Should -Match "wevtutil\.exe"
            $text | Should -Match 'Save-PartialResult'
            $text | Should -Match 'FirstVisitResult\.psm1'
        }
    }

    Context 'Guest result contract (Phase 3A.3 L3)' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitResult.psm1') -Force
        }

        It 'Recovers the red-b r1 body (empty stdout block) from the guest result file' {
            # Body equivalent to Phase 3A.2 red-b r1, including hostDiagnostics:
            # the markers were present but the JSON between them was empty.
            $body = [ordered]@{
                status   = 'failed'
                step     = 'verify-warmup'
                phase    = 'prepare'
                scenario = 'first-visit-class-boot-r1'
                failures = @('host-not-started', 'background-start-missing')
                body     = [ordered]@{
                    state = [ordered]@{
                        liveSignals = [ordered]@{ hostStarted = $false; hostPids = @(); backgroundStart = $false; diagnosticBatchFirst = $false }
                        xpiFetch = [ordered]@{ fetched = $true; delaySeconds = -14.31 }
                        hostDiagnostics = [ordered]@{
                            nativeLog = [ordered]@{ path = 'C:\Users\alumno\AppData\Local\OpenPath\native-host.log'; exists = $false; bytes = 0; tail = @() }
                            manifestPath = 'C:\OpenPath\browser-extension\firefox\native\whitelist_native_host.json'
                            manifestExists = $true
                            manifest = '{"name":"whitelist_native_host","path":"C:\\OpenPath\\browser-extension\\firefox\\native\\OpenPath-NativeHost.cmd"}'
                            wrapperExists = $true
                            wrapperHead = @('@echo off', 'setlocal')
                        }
                    }
                    session = ''
                }
            }
            $fileJson = $body | ConvertTo-Json -Depth 12 -Compress
            $emptyStdout = "<<<GUEST_RESULT>>>`r`n`r`n<<<END_GUEST_RESULT>>>`r`n__HARNESS_EXIT__=1"
            $resolved = Resolve-FirstVisitGuestResult -Output $emptyStdout -FileText $fileJson
            $resolved.source | Should -Be 'result-file'
            $resolved.stdoutValid | Should -BeFalse
            $resolved.fileValid | Should -BeTrue
            $parsed = $resolved.json | ConvertFrom-Json
            $parsed.status | Should -Be 'failed'
            $parsed.body.state.hostDiagnostics.manifestExists | Should -BeTrue
        }

        It 'Prefers the stdout block when it parses and reports missing only when both channels fail' {
            $stdout = "<<<GUEST_RESULT>>>{`"status`":`"passed`",`"body`":{`"state`":{}}}<<<END_GUEST_RESULT>>>`n__HARNESS_EXIT__=0"
            $resolved = Resolve-FirstVisitGuestResult -Output $stdout -FileText 'not json'
            $resolved.source | Should -Be 'stdout'
            (Resolve-FirstVisitGuestResult -Output 'nothing' -FileText '').error | Should -Be 'first-visit-guest-result-missing'
        }

        It 'Serializes key-by-key and names the failing key instead of losing the result' {
            $probe = { param($value) return -not ($value -is [string] -and $value -eq 'UNSERIALIZABLE') }
            $payload = [ordered]@{
                status   = 'passed'
                step     = 'verify-warmup'
                failures = @()
                body     = [ordered]@{
                    state = [ordered]@{
                        good = 'kept'
                        bad  = 'UNSERIALIZABLE'
                        hostDiagnostics = [ordered]@{ manifestPath = 'C:\x\whitelist_native_host.json' }
                    }
                    session = 'alumno'
                }
            }
            $json = ConvertTo-FirstVisitResultJson -Payload $payload -SerializableProbe $probe
            $parsed = $json | ConvertFrom-Json
            $parsed.status | Should -Be 'passed'
            $parsed.body.state.good | Should -Be 'kept'
            $parsed.body.state.hostDiagnostics.manifestPath | Should -Be 'C:\x\whitelist_native_host.json'
            ($parsed.body.bodySerializationFailures -join ',') | Should -Match 'body\.state\.bad'
            # Phase 5 A2: the failing key also carries the serializer error text.
            $parsed.body.serializationDiagnostics.'body.state.bad' | Should -Be 'custom-probe-rejected'
        }

        It 'Splits oversized values into part files so a large collect still arrives' {
            $partsDir = Join-Path ([System.IO.Path]::GetTempPath()) ('first-visit-parts-' + [guid]::NewGuid().ToString('N'))
            try {
                $payload = [ordered]@{
                    status   = 'passed'
                    step     = 'collect'
                    failures = @()
                    body     = [ordered]@{
                        state = [ordered]@{
                            collect = [ordered]@{
                                diagnostics = [ordered]@{ lines = 10; all = @(1..10 | ForEach-Object { "line-$_ " + ('x' * 20) }) }
                                workerState = '{"heartbeatEpochMs":1}'
                            }
                        }
                        session = ''
                    }
                }
                # Tiny cap forces the split; the default probe stays real.
                $json = ConvertTo-FirstVisitResultJson -Payload $payload -MaxInlineBytes 32 -PartsDirectory $partsDir
                $parsed = $json | ConvertFrom-Json
                # The big dictionary is split by its own keys: only diagnostics.all
                # exceeds the cap, the other keys stay inline.
                $parsed.body.state.collect.PSObject.Properties['firstVisitPart'] | Should -BeNullOrEmpty
                $parsed.body.state.collect.diagnostics.lines | Should -Be 10
                $parsed.body.state.collect.workerState | Should -Be '{"heartbeatEpochMs":1}'
                $parsed.body.state.collect.diagnostics.all.firstVisitPart | Should -Be 'body.state.collect.diagnostics.all.json'
                $parsed.body.resultParts.PSObject.Properties['body.state.collect.diagnostics.all'].Value | Should -Be 'body.state.collect.diagnostics.all.json'
                (Test-Path -LiteralPath (Join-Path $partsDir 'body.state.collect.diagnostics.all.json')) | Should -BeTrue
                $partValue = @((Get-Content -LiteralPath (Join-Path $partsDir 'body.state.collect.diagnostics.all.json') -Raw | ConvertFrom-Json))
                $partValue.Count | Should -Be 10
                # The inline result stays small: no unbounded value travels whole.
                $json.Length | Should -BeLessThan 2048
            }
            finally {
                Remove-Item -LiteralPath $partsDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }

        It 'Reports the serializer error text through the serialization diagnostics' {
            # Get-FirstVisitSerializationError returns '' for values that
            # serialize (the real engine error text is captured when a value
            # throws; pwsh and PS 5.1 differ on what throws).
            (Get-FirstVisitSerializationError -Value 'plain') | Should -Be ''
            (Get-FirstVisitSerializationError -Value @('a', 'b')) | Should -Be ''
            # The reducer path records the diagnostic with the custom probe; a
            # scalar value is named directly (dictionaries are split by keys).
            $probe = { param($value) return $false }
            $payload = [ordered]@{ status = 'failed'; step = 'collect'; failures = @(); body = [ordered]@{ state = [ordered]@{ collect = 'BAD' }; session = '' } }
            $parsed = (ConvertTo-FirstVisitResultJson -Payload $payload -SerializableProbe $probe) | ConvertFrom-Json
            $parsed.body.serializationDiagnostics.'body.state.collect' | Should -Be 'custom-probe-rejected'
            ($parsed.body.bodySerializationFailures -join ',') | Should -Match 'body\.state\.collect'
        }

        It 'Keeps null and empty collection values instead of listing them as failures' {
            # Phase 5.2: PowerShell collapses a returned $null or empty array to
            # no output; the reducer must not confuse that with a rejected value.
            $probe = { param($value) return -not ($value -is [string] -and $value -eq 'UNSERIALIZABLE') }
            $payload = [ordered]@{
                status   = 'passed'
                step     = 'collect'
                failures = @()
                body     = [ordered]@{
                    state = [ordered]@{
                        collect = [ordered]@{ diagnostics = [ordered]@{ all = @() }; mozExtract = @() }
                        session = $null
                    }
                    session = ''
                }
            }
            $parsed = (ConvertTo-FirstVisitResultJson -Payload $payload -SerializableProbe $probe) | ConvertFrom-Json
            $parsed.PSObject.Properties['failures'] | Should -Not -BeNullOrEmpty
            @($parsed.failures).Count | Should -Be 0
            $parsed.body.state.PSObject.Properties['session'] | Should -Not -BeNullOrEmpty
            $parsed.body.state.PSObject.Properties['collect'] | Should -Not -BeNullOrEmpty
            @($parsed.body.bodySerializationFailures).Count | Should -Be 0
        }

        It 'Bounds huge strings and arrays before serializing (Phase 5.2)' {
            $big = 'x' * 20000
            $many = @(1..5000 | ForEach-Object { "item-$_" })
            $limited = Limit-FirstVisitResultValue -Value ([ordered]@{ big = $big; many = $many; keep = 'ok' }) -MaxStringChars 100 -MaxItems 10
            $limited.big.Length | Should -BeLessOrEqual 113
            $limited.big | Should -Match 'truncated'
            @($limited.many).Count | Should -Be 10
            $limited.keep | Should -Be 'ok'
            # The serialized payload stays small (the PS 5.1 serializer wedged
            # for >500 s on the unbounded collect body in the acceptance runs).
            $json = ConvertTo-FirstVisitResultJson -Payload ([ordered]@{ status = 'passed'; step = 'collect'; failures = @(); body = [ordered]@{ state = [ordered]@{ big = $big; many = $many } } }) -MaxInlineBytes 0
            $json.Length | Should -BeLessThan 40000
        }

        It 'Drops the Get-Content ETS wrapper from strings (Phase 5.3 B1)' {
            # Get-Content -Raw returns a string wrapped with PSPath/PSDrive/
            # PSProvider note properties; the PS 5.1 serializer walked that
            # wrapper in the collect wedge. The limiter must return a plain
            # string and keep the size cap.
            $wrapped = 'payload'
            $wrapped | Add-Member -MemberType NoteProperty -Name 'PSPath' -Value 'Microsoft.PowerShell.Core\FileSystem::C:\x' -Force
            $wrapped | Add-Member -MemberType NoteProperty -Name 'PSDrive' -Value 'C' -Force
            $limited = Limit-FirstVisitResultValue -Value ([ordered]@{ state = $wrapped }) -MaxStringChars 4
            ($limited.state -is [string]) | Should -BeTrue
            $limited.state | Should -Be 'payl...truncated'
            $limited.state.PSObject.Properties['PSPath'] | Should -BeNull
            # A parsed JSON object (pscustomobject) is evidence, not poison:
            # it must survive as a property bag.
            $probe = '{"compiledHostPresent":false,"deniedPowershell":true}' | ConvertFrom-Json
            $limitedProbe = Limit-FirstVisitResultValue -Value ([ordered]@{ result = $probe })
            $limitedProbe.result.compiledHostPresent | Should -BeFalse
            $limitedProbe.result.deniedPowershell | Should -BeTrue
        }

        It 'Serializes a Get-Content -Raw payload as a plain string (Phase 5.3 B1)' {
            $wrapped = Get-Content -LiteralPath $PSCommandPath -Raw
            # The limiter + serializer stay bounded and the value arrives as a plain
            # JSON string. Without the limiter, ConvertTo-Json under Windows PowerShell
            # 5.1 needs more than 45 s for a 200 KB Get-Content -Raw string.
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            $json = ConvertTo-FirstVisitResultJson -Payload ([ordered]@{
                    status = 'passed'; step = 'collect'; failures = @()
                    body   = [ordered]@{ state = [ordered]@{ collect = [ordered]@{ workerState = $wrapped } } }
                }) -MaxInlineBytes 0
            $watch.Stop()
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 2
            $json | Should -Not -Match 'PSPath|PSDrive|PSProvider'
            $parsed = $json | ConvertFrom-Json
            ($parsed.body.state.collect.workerState -is [string]) | Should -BeTrue
        }

        It 'Splits an unserializable dictionary so healthy children still arrive' {
            $probe = {
                param($value)
                if ($value -is [System.Collections.IDictionary] -and @($value.Keys) -contains 'bad') { return $false }
                if ($value -is [string] -and $value -eq 'POISON') { return $false }
                return $true
            }
            $payload = [ordered]@{
                status   = 'passed'
                step     = 'collect'
                failures = @()
                body     = [ordered]@{
                    state = [ordered]@{
                        collect = [ordered]@{ good = 'kept'; bad = 'POISON' }
                    }
                    session = ''
                }
            }
            $json = ConvertTo-FirstVisitResultJson -Payload $payload -SerializableProbe $probe
            $parsed = $json | ConvertFrom-Json
            # The dictionary itself was rejected; its healthy child survived and
            # only the poison child was named.
            $parsed.body.state.collect.good | Should -Be 'kept'
            $parsed.body.state.collect.PSObject.Properties['bad'] | Should -BeNullOrEmpty
            ($parsed.body.bodySerializationFailures -join ',') | Should -Match 'body\.state\.collect\.bad'
            $parsed.body.serializationDiagnostics.'body.state.collect.bad' | Should -Be 'custom-probe-rejected'
        }
    }

    Context 'Template resolution (Phase 3A.3 L1)' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitTemplateSource.psm1') -Force
            # Phase 5.3 P5: the resolver contrasts the listing with main HEAD
            # (GET commits/main, then runs?head_sha=<sha>).
            $script:FirstVisitTemplateHead = '{"sha":"sha-head"}' | ConvertFrom-Json
            $script:FirstVisitTemplateHeadRuns = '{"workflow_runs":[{"id":999,"head_sha":"sha-head","head_branch":"main","event":"push","status":"completed","conclusion":"failure"}]}' | ConvertFrom-Json
        }

        It 'Uses the completing run id directly on a workflow_run trigger (no lookup)' {
            $plan = Get-FirstVisitTemplateSourcePlan -EventName 'workflow_run' -WorkflowRunId '555' -WorkflowRunHeadSha 'sha-555'
            $plan.mode | Should -Be 'workflow-run'
            $script:FirstVisitTemplateApiCalls = 0
            $api = { param($url) $script:FirstVisitTemplateApiCalls += 1; throw 'no-lookup-expected' }
            $resolved = Resolve-FirstVisitTemplateRun -Plan $plan -Repository 'o/r' -ApiGet $api
            $resolved.runId | Should -Be '555'
            $resolved.templateSha | Should -Be 'sha-555'
            $script:FirstVisitTemplateApiCalls | Should -Be 0
        }

        It 'Reads id (not database_id) and skips candidates without the template artifact' {
            # Phase 5.3 P3: completed listing + client-side conclusion filter.
            $script:FirstVisitTemplateListing = '{"workflow_runs":[
                {"id":111,"database_id":null,"head_sha":"sha-111","head_branch":"main","event":"push","conclusion":"failure"},
                {"id":112,"database_id":null,"head_sha":"sha-112","head_branch":"main","event":"push","conclusion":"success"},
                {"id":222,"database_id":null,"head_sha":"sha-222","head_branch":"main","event":"push","conclusion":"success"}
            ]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts112 = '{"artifacts":[{"name":"windows-personalized-exe"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts222 = '{"artifacts":[{"name":"windows-offline-template"}]}' | ConvertFrom-Json
            $api = {
                param($url)
                if ($url -match '/release-scripts\.yml/runs\?per_page=50') { return $script:FirstVisitTemplateListing }
                if ($url -match '/runs/112/artifacts') { return $script:FirstVisitTemplateArtifacts112 }
                if ($url -match '/runs/222/artifacts') { return $script:FirstVisitTemplateArtifacts222 }
                throw "unexpected-url:$url"
            }
            $resolved = Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'schedule') -Repository 'o/r' -ApiGet $api
            $resolved.runId | Should -Be '222'
            $resolved.templateSha | Should -Be 'sha-222'
            $resolved.candidates | Should -Be 2
            # 112 is a newer success without the artifact: the resolved run is
            # one successful run behind the newest.
            $resolved.lag | Should -Be 1
            $resolved.newestSuccessRunId | Should -Be '112'
        }

        It 'Resolves a dispatch by run id and by target SHA' {
            $script:FirstVisitTemplateRun = '{"id":777,"head_sha":"sha-777"}' | ConvertFrom-Json
            $script:FirstVisitTemplateListing = '{"workflow_runs":[{"id":777,"head_sha":"sha-777","head_branch":"main","event":"push","conclusion":"success"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts = '{"artifacts":[{"name":"windows-offline-template"}]}' | ConvertFrom-Json
            $api = {
                param($url)
                if ($url -match '/actions/runs/777$') { return $script:FirstVisitTemplateRun }
                if ($url -match 'head_sha=sha-777&per_page=50') { return $script:FirstVisitTemplateListing }
                if ($url -match '/runs/777/artifacts') { return $script:FirstVisitTemplateArtifacts }
                throw "unexpected-url:$url"
            }
            $byId = Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'workflow_dispatch' -InputRunId '777') -Repository 'o/r' -ApiGet $api
            $byId.runId | Should -Be '777'
            $byId.templateSha | Should -Be 'sha-777'
            $bySha = Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'workflow_dispatch' -InputSha 'sha-777') -Repository 'o/r' -ApiGet $api
            $bySha.runId | Should -Be '777'
            (Get-FirstVisitTemplateSourcePlan -EventName 'workflow_dispatch').mode | Should -Be 'latest'
        }

        It 'Marks a stale listing as stale when main HEAD has a newer successful REL (Phase 5.3 P5)' {
            # Recorded 2026-10-06 06:18 staleness: the unfiltered listing does
            # not contain the newest main REL; resolving the old one silently
            # would measure an outdated product.
            $script:FirstVisitTemplateListing = '{"workflow_runs":[{"id":90,"head_sha":"sha-old","head_branch":"main","event":"push","status":"completed","conclusion":"success"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateHead = '{"sha":"sha-new"}' | ConvertFrom-Json
            $script:FirstVisitTemplateHeadRuns = '{"workflow_runs":[{"id":100,"head_sha":"sha-new","head_branch":"main","event":"push","status":"completed","conclusion":"success"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts = '{"artifacts":[{"name":"windows-offline-template"}]}' | ConvertFrom-Json
            $api = {
                param($url)
                if ($url -match '/commits/main$') { return $script:FirstVisitTemplateHead }
                if ($url -match 'head_sha=sha-new') { return $script:FirstVisitTemplateHeadRuns }
                if ($url -match '/release-scripts\.yml/runs\?per_page=50') { return $script:FirstVisitTemplateListing }
                if ($url -match '/runs/90/artifacts') { return $script:FirstVisitTemplateArtifacts }
                throw "unexpected-url:$url"
            }
            $resolved = Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'schedule') -Repository 'o/r' -ApiGet $api
            $resolved.runId | Should -Be '90'
            $resolved.stale | Should -BeTrue -Because 'the workflow turns this into INFRA, never a silent old template'
            $resolved.headSha | Should -Be 'sha-new'
            $resolved.headRelRunId | Should -Be '100'
            $resolved.headRelStatus | Should -Be 'completed'
        }

        It 'Uses the last successful main REL while the HEAD REL is still running (Phase 5.3 P5)' {
            $script:FirstVisitTemplateListing = '{"workflow_runs":[{"id":90,"head_sha":"sha-old","head_branch":"main","event":"push","status":"completed","conclusion":"success"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateHead = '{"sha":"sha-new"}' | ConvertFrom-Json
            $script:FirstVisitTemplateHeadRuns = '{"workflow_runs":[{"id":100,"head_sha":"sha-new","head_branch":"main","event":"push","status":"in_progress","conclusion":null}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts = '{"artifacts":[{"name":"windows-offline-template"}]}' | ConvertFrom-Json
            $api = {
                param($url)
                if ($url -match '/commits/main$') { return $script:FirstVisitTemplateHead }
                if ($url -match 'head_sha=sha-new') { return $script:FirstVisitTemplateHeadRuns }
                if ($url -match '/release-scripts\.yml/runs\?per_page=50') { return $script:FirstVisitTemplateListing }
                if ($url -match '/runs/90/artifacts') { return $script:FirstVisitTemplateArtifacts }
                throw "unexpected-url:$url"
            }
            $resolved = Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'schedule') -Repository 'o/r' -ApiGet $api
            $resolved.runId | Should -Be '90'
            $resolved.stale | Should -BeFalse
            $resolved.headRelStatus | Should -Be 'in_progress'
            $resolved.headRelRunId | Should -Be '100'
        }

        It 'Ignores non-main, non-push and unsuccessful runs in the unfiltered listing (Phase 5.3 P5)' {
            $script:FirstVisitTemplateListing = '{"workflow_runs":[
                {"id":1,"head_sha":"s1","head_branch":"feature","event":"push","status":"completed","conclusion":"success"},
                {"id":2,"head_sha":"s2","head_branch":"main","event":"schedule","status":"completed","conclusion":"success"},
                {"id":3,"head_sha":"s3","head_branch":"main","event":"push","status":"completed","conclusion":"failure"},
                {"id":4,"head_sha":"s4","head_branch":"main","event":"push","status":"completed","conclusion":"success"}
            ]}' | ConvertFrom-Json
            $script:FirstVisitTemplateHead = '{"sha":"s4"}' | ConvertFrom-Json
            $script:FirstVisitTemplateHeadRuns = '{"workflow_runs":[{"id":4,"head_sha":"s4","head_branch":"main","event":"push","status":"completed","conclusion":"success"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts = '{"artifacts":[{"name":"windows-offline-template"}]}' | ConvertFrom-Json
            $api = {
                param($url)
                if ($url -match '/commits/main$') { return $script:FirstVisitTemplateHead }
                if ($url -match 'head_sha=s4') { return $script:FirstVisitTemplateHeadRuns }
                if ($url -match '/release-scripts\.yml/runs\?per_page=50') { return $script:FirstVisitTemplateListing }
                if ($url -match '/runs/4/artifacts') { return $script:FirstVisitTemplateArtifacts }
                throw "unexpected-url:$url"
            }
            $resolved = Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'schedule') -Repository 'o/r' -ApiGet $api
            $resolved.runId | Should -Be '4'
            $resolved.candidates | Should -Be 1
            $resolved.stale | Should -BeFalse
        }

        It 'Fails with a clear INFRA code when no candidate keeps the artifact' {
            $script:FirstVisitTemplateListing = '{"workflow_runs":[{"id":9,"database_id":null,"head_sha":"sha-9","head_branch":"main","event":"push","conclusion":"success"}]}' | ConvertFrom-Json
            $script:FirstVisitTemplateArtifacts = '{"artifacts":[]}' | ConvertFrom-Json
            $api = {
                param($url)
                if ($url -match '/runs\?') { return $script:FirstVisitTemplateListing }
                return $script:FirstVisitTemplateArtifacts
            }
            { Resolve-FirstVisitTemplateRun -Plan (Get-FirstVisitTemplateSourcePlan -EventName 'schedule') -Repository 'o/r' -ApiGet $api } |
                Should -Throw '*first-visit-template-not-found*'
        }
    }

    Context 'Template capability gating (Phase 3A.3 L2)' {
        It 'Maps supported live signals to the harness capability argument' {
            Get-OpenPathFirstVisitCapabilityArgument -NativeHostLog $true -BackgroundStart $true -DiagnosticBatch $false | Should -Be 'native-host-log,background-start'
            Get-OpenPathFirstVisitCapabilityArgument -NativeHostLog $false -BackgroundStart $false -DiagnosticBatch $false | Should -Be ''
        }

        It 'Fails open for an unknown source SHA' {
            $capabilities = Get-OpenPathFirstVisitBuildCapabilities -SourceSha '0000000000000000000000000000000000000000' -IsAncestor { param($base, $head) return $false }
            $capabilities.CapabilityArgument | Should -Be ''
        }

        It 'Requires the diagnostics sanitizer for both E1 signals (deterministic probe)' {
            $withFix = { param($base, $head) return ($head -eq 'sha-new' -and $base -in @('196664c4', '7fe4d310')) }
            $beforeFix = { param($base, $head) return ($head -eq 'sha-old' -and $base -eq '196664c4') }
            (Get-OpenPathFirstVisitBuildCapabilities -SourceSha 'sha-new' -IsAncestor $withFix).CapabilityArgument | Should -Be 'native-host-log,background-start,diagnostic-batch'
            (Get-OpenPathFirstVisitBuildCapabilities -SourceSha 'sha-old' -IsAncestor $beforeFix).CapabilityArgument | Should -Be 'native-host-log'
        }

        It 'Matches the historical templates against the real repository history' {
            # c28bf26e predates the sanitizer fix: its E1 events never reached
            # the log, so requiring background-start produced a false reason.
            # The CI checkout is shallow, so the ancestry only proves anything
            # when the full history is present (the lane itself checks out with
            # fetch-depth 0).
            if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
                Set-ItResult -Skipped -Because 'git is unavailable'
                return
            }
            $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
            $previousErrorActionPreference = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                $shallow = & git -C $repoRoot rev-parse --is-shallow-repository 2>$null | Select-Object -First 1
                $missingCommit = $null
                if ("$shallow".Trim() -ne 'true') {
                    # A source copy without a repository (the direct runner's git archive overlay)
                    # or with trimmed history cannot prove the ancestry either.
                    foreach ($sha in @('c28bf26e', '2342794d', '36f3a00c')) {
                        & git -C $repoRoot cat-file -e "$sha^{commit}" 2>$null
                        if ($LASTEXITCODE -ne 0) {
                            $missingCommit = $sha
                            break
                        }
                    }
                }
            }
            finally {
                $ErrorActionPreference = $previousErrorActionPreference
            }
            if ("$shallow".Trim() -eq 'true') {
                Set-ItResult -Skipped -Because 'the checkout is shallow'
                return
            }
            if ($null -ne $missingCommit) {
                Set-ItResult -Skipped -Because "commit $missingCommit is not in this copy's history"
                return
            }
            (Get-OpenPathFirstVisitBuildCapabilities -SourceSha 'c28bf26e').CapabilityArgument | Should -Be 'native-host-log'
            (Get-OpenPathFirstVisitBuildCapabilities -SourceSha '2342794d').CapabilityArgument | Should -Be ''
            $latest = Get-OpenPathFirstVisitBuildCapabilities -SourceSha '36f3a00c'
            $latest.nativeHostLog | Should -BeTrue
            $latest.backgroundStart | Should -BeTrue
            $latest.diagnosticBatch | Should -BeTrue
        }
    }

    Context 'Lane trigger planning (Phase 3A.2 K2)' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitLanePlan.psm1') -Force
        }

        It 'Detects first-visit-relevant changed paths' {
            Test-OpenPathFirstVisitRelevantPath -Paths @('docs/readme.md') | Should -BeFalse
            Test-OpenPathFirstVisitRelevantPath -Paths @('windows/lib/Browser.FirefoxPolicy.psm1') | Should -BeTrue
            Test-OpenPathFirstVisitRelevantPath -Paths @('tests/e2e/ci/controllers/ProxmoxFirstVisit.ps1') | Should -BeTrue
            Test-OpenPathFirstVisitRelevantPath -Paths @('docs/a.md', 'firefox-extension/src/background.ts') | Should -BeTrue
            Test-OpenPathFirstVisitRelevantPath -Paths @() | Should -BeFalse
        }

        It 'Plans scenarios per trigger' {
            $schedule = Get-OpenPathFirstVisitScenarioPlan -EventName 'schedule'
            $schedule.scenarios | Should -Be 'settled,hot:1,class-boot,floor,update-contention:1,host-recovery:1'
            $schedule.repetitions | Should -Be 2
            $afterRel = Get-OpenPathFirstVisitScenarioPlan -EventName 'workflow_run'
            $afterRel.scenarios | Should -Be 'settled,class-boot,update-contention'
            $afterRel.repetitions | Should -Be 1
            # Phase 8d D1: host-recovery is dispatch-only apart from the nightly.
            $afterRel.scenarios | Should -Not -Match 'host-recovery'
            $dispatch = Get-OpenPathFirstVisitScenarioPlan -EventName 'workflow_dispatch'
            $dispatch.scenarios | Should -Be 'settled,class-boot'
            $dispatch.repetitions | Should -Be 1
            $requested = Get-OpenPathFirstVisitScenarioPlan -EventName 'workflow_dispatch' -RequestedScenarios 'class-boot' -RequestedRepetitions '5'
            $requested.scenarios | Should -Be 'class-boot'
            $requested.repetitions | Should -Be 5
            (Get-OpenPathFirstVisitScenarioPlan -EventName 'workflow_dispatch' -RequestedScenarios 'host-recovery').scenarios | Should -Be 'host-recovery'
        }

        It 'Uses the whole push range and fails open without a comparable base' {
            $ancestor = { param($base, $head) return ($base -eq 'base-1') }
            $docsDiff = { param($base, $head) return @('docs/readme.md') }
            $laneDiff = { param($base, $head) return @('windows/scripts/OpenPath-NativeHost.ps1') }
            $candidates = @([pscustomobject]@{ sha = 'old-1' }, [pscustomobject]@{ sha = 'base-1' })

            $decision = Get-OpenPathFirstVisitScopeDecision -EventName 'workflow_run' -HeadSha 'head-1' -Candidates $candidates -IsAncestor $ancestor -DiffFiles $docsDiff
            $decision.run | Should -BeFalse
            $decision.base | Should -Be 'base-1'

            (Get-OpenPathFirstVisitScopeDecision -EventName 'workflow_run' -HeadSha 'head-1' -Candidates $candidates -IsAncestor $ancestor -DiffFiles $laneDiff).run | Should -BeTrue

            $noBase = Get-OpenPathFirstVisitScopeDecision -EventName 'workflow_run' -HeadSha 'head-1' -Candidates @() -IsAncestor $ancestor -DiffFiles $docsDiff
            $noBase.run | Should -BeTrue
            $noBase.reason | Should -Be 'no-comparable-base-fail-open'

            $emptyDiff = Get-OpenPathFirstVisitScopeDecision -EventName 'workflow_run' -HeadSha 'head-1' -Candidates $candidates -IsAncestor $ancestor -DiffFiles { param($b, $h) return @() }
            $emptyDiff.run | Should -BeTrue
            $emptyDiff.reason | Should -Be 'empty-diff-fail-open'

            (Get-OpenPathFirstVisitScopeDecision -EventName 'workflow_dispatch' -HeadSha '' -Candidates @()).run | Should -BeTrue

            # The nightly must run unconditionally, never diff-scoped.
            $schedule = Get-OpenPathFirstVisitScopeDecision -EventName 'schedule' -HeadSha '' -Candidates @() -IsAncestor $ancestor -DiffFiles $docsDiff
            $schedule.run | Should -BeTrue
            $schedule.reason | Should -Be 'non-workflow-run'
        }

        It 'Never diffs against a commit the lane did not evaluate' {
            # Shape of 2026-12-28: the releases of skipped-1 and cancelled-1 did
            # not finish, so their lane runs evaluated nothing.
            $laneRuns = @(
                [pscustomobject]@{ head_sha = 'skipped-1'; event = 'workflow_run'; conclusion = 'skipped' }
                [pscustomobject]@{ head_sha = 'cancelled-1'; event = 'workflow_run'; conclusion = 'cancelled' }
                [pscustomobject]@{ head_sha = 'running-1'; event = 'workflow_run'; conclusion = $null }
                [pscustomobject]@{ head_sha = 'nightly-1'; event = 'schedule'; conclusion = 'success' }
                [pscustomobject]@{ head_sha = 'manual-1'; event = 'workflow_dispatch'; conclusion = 'success' }
                [pscustomobject]@{ head_sha = 'red-1'; event = 'workflow_run'; conclusion = 'failure' }
                [pscustomobject]@{ head_sha = 'green-1'; event = 'workflow_run'; conclusion = 'success' }
            )
            $releaseRuns = @(
                [pscustomobject]@{ head_sha = 'cancelled-1'; conclusion = 'success' }
                [pscustomobject]@{ head_sha = 'green-1'; conclusion = 'success' }
                [pscustomobject]@{ head_sha = 'released-1'; conclusion = 'success' }
            )
            $candidates = @(Get-OpenPathFirstVisitScopeCandidates -LaneRuns $laneRuns -ReleaseRuns $releaseRuns)
            @($candidates | ForEach-Object { $_.sha }) | Should -Be @('red-1', 'green-1', 'released-1')
            @(Get-OpenPathFirstVisitScopeCandidates).Count | Should -Be 0

            # The skipped release changed the product and the head only the docs:
            # the lane must still run.
            $decision = Get-OpenPathFirstVisitScopeDecision -EventName 'workflow_run' -HeadSha 'head-1' -Candidates $candidates -IsAncestor { param($base, $head) return $true } -DiffFiles {
                param($base, $head)
                if ($base -eq 'skipped-1') { return @('docs/readme.md') }
                return @('docs/readme.md', 'windows/lib/AppControl.psm1')
            }
            $decision.run | Should -BeTrue
            $decision.base | Should -Be 'red-1'
        }

        It 'Keeps every PowerShell workflow run block parseable' {
            $workflowPath = Join-Path $PSScriptRoot '..\..\.github\workflows\windows-first-visit-lab.yml'
            $lines = @(Get-Content -LiteralPath $workflowPath)
            $blocks = @()
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -notmatch '^\s+run:\s*\|\s*$') { continue }
                $indent = $lines[$i].Length - $lines[$i].TrimStart().Length
                $start = $i + 1
                $end = $start
                while ($end -lt $lines.Count -and ($lines[$end].Trim() -eq '' -or ($lines[$end].Length - $lines[$end].TrimStart().Length) -gt $indent)) { $end++ }
                $block = ($lines[$start..($end - 1)] -join "`n")
                if ($block -match 'Invoke-RestMethod|Import-Module|\$env:') { $blocks += $block }
                $i = $end
            }
            $blocks.Count | Should -BeGreaterThan 0
            foreach ($block in $blocks) {
                # GitHub expressions are replaced before PowerShell sees the text.
                $sanitized = [regex]::Replace($block, '\$\{\{[^}]*\}\}', 'placeholder')
                $tokens = $null
                $errors = $null
                [void][System.Management.Automation.Language.Parser]::ParseInput($sanitized, [ref]$tokens, [ref]$errors)
                @($errors).Count | Should -Be 0 -Because (@($errors | ForEach-Object { $_.Message }) -join '; ')
            }
        }

        It 'Keeps the lane workflow free of the gh CLI and wired to the range resolver' {
            $workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\.github\workflows\windows-first-visit-lab.yml') -Raw
            $workflow | Should -Not -Match 'gh run '
            $workflow | Should -Not -Match 'gh workflow'
            $workflow | Should -Match 'Resolve-FirstVisitScope\.ps1'
            $workflow | Should -Match 'FirstVisitLanePlan\.psm1'
            $workflow | Should -Match 'archive_download_url'
            $workflow | Should -Match 'steps\.plan\.outputs\.scenarios'
            $workflow | Should -Match 'steps\.template\.outputs\.template_sha'
        }

        It 'Resolves the template through the tested module and never reads database_id' {
            $workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\.github\workflows\windows-first-visit-lab.yml') -Raw
            $workflow | Should -Match 'FirstVisitTemplateSource\.psm1'
            $workflow | Should -Match 'Get-FirstVisitTemplateSourcePlan'
            $workflow | Should -Match 'Resolve-FirstVisitTemplateRun'
            $workflow | Should -Not -Match 'database_id'
            # No lane run may cancel another: the concurrency group is per run.
            $workflow | Should -Match 'group: windows-first-visit-lab-\$\{\{ github\.run_id \}\}'
        }

        It 'Stages the shared result and verdict modules next to the guest harness' {
            $controller = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxFirstVisit.ps1') -Raw
            $controller | Should -Match 'FirstVisitWarmup\.psm1'
            $controller | Should -Match 'FirstVisitResult\.psm1'
            # The modules are staged through the artifact transport next to the
            # harness; a single encoded command with both module texts exceeded
            # the QGA command size and failed every prepare (Phase 3A.3).
            $controller | Should -Match 'DownloadGuestArtifact \$Vmid \$url \$guestModulePath'
            $controller | Should -Match '\$Paths\.GuestDir\.TrimEnd'
            $controller | Should -Not -Match 'warmupModuleLiteral'
            $controller | Should -Not -Match 'resultModuleLiteral'
            $controller | Should -Match 'Read-OpenPathFirstVisitGuestText'
            $controller | Should -Match 'first-visit-precondition-failed'
            $controller | Should -Match 'Get-FirstVisitHostSignalsVerdict'
        }
    }

    Context 'Aggregator honesty (Phase 5 A2)' {
        It 'Classifies an observe failure as INFRA with the literal controller error' {
            $root = Join-Path $TestDrive ('aggregate-' + [guid]::NewGuid().ToString('N'))
            $scenarioDir = Join-Path (Join-Path (Join-Path $root '12345') '1') 'first-visit-settled-r1'
            New-Item -ItemType Directory -Path $scenarioDir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'prepare.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'observe.json'), '{"status":"failed","reasonCode":"CONTROLLER_PHASE_FAILED","error":"controller-exit-1: CONTROLLER_PHASE_FAILED: first-visit-guest-step-failed-observe-collect-result-serialization-failed"}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'cleanup.json'), '{"status":"passed","error":""}')
            $summaryJson = Join-Path $root 'summary.json'
            $hostExe = (Get-Process -Id $PID).Path
            $aggregate = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\aggregate-windows-first-visit.ps1'
            $hostArguments = @('-NoProfile')
            if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
            & $hostExe @hostArguments -File $aggregate -RunId '12345' -RunAttempt 1 -EvidenceRoot $root -SummaryJsonPath $summaryJson | Out-Null
            $LASTEXITCODE | Should -Be 1
            $summary = Get-Content -LiteralPath $summaryJson -Raw | ConvertFrom-Json
            $row = $summary.scenarios[0]
            $row.category | Should -Be 'INFRA'
            $row.error | Should -Match 'first-visit-guest-step-failed-observe-collect-result-serialization-failed'
            $row.observeStatus | Should -Be 'failed'
            ($row.reasons -join ',') | Should -Match 'observe-failed'
        }

        It 'Never leaves a scene without a verdict or a literal cause' {
            $root = Join-Path $TestDrive ('aggregate-' + [guid]::NewGuid().ToString('N'))
            $scenarioDir = Join-Path (Join-Path (Join-Path $root '12345') '1') 'first-visit-hot-r1'
            New-Item -ItemType Directory -Path $scenarioDir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'prepare.json'), '{"status":"passed","error":""}')
            $summaryJson = Join-Path $root 'summary.json'
            $hostExe = (Get-Process -Id $PID).Path
            $aggregate = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\aggregate-windows-first-visit.ps1'
            $hostArguments = @('-NoProfile')
            if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
            & $hostExe @hostArguments -File $aggregate -RunId '12345' -RunAttempt 1 -EvidenceRoot $root -SummaryJsonPath $summaryJson | Out-Null
            $LASTEXITCODE | Should -Be 1
            $row = (Get-Content -LiteralPath $summaryJson -Raw | ConvertFrom-Json).scenarios[0]
            $row.category | Should -Be 'INFRA'
            $row.category | Should -Not -Be 'UNKNOWN'
            $row.error | Should -Not -Be ''
        }

        It 'Classifies a measured passing verdict as PASS (control)' {
            $root = Join-Path $TestDrive ('aggregate-' + [guid]::NewGuid().ToString('N'))
            $scenarioDir = Join-Path (Join-Path (Join-Path $root '12345') '1') 'first-visit-control-r1'
            New-Item -ItemType Directory -Path $scenarioDir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'prepare.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'observe.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'cleanup.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'metrics.json'), '{"verdict":"passed","reasons":[],"reloads":0,"waveTimesMs":{"wave1":1000},"warmup":{"productReasons":[]}}')
            $summaryJson = Join-Path $root 'summary.json'
            $hostExe = (Get-Process -Id $PID).Path
            $aggregate = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\aggregate-windows-first-visit.ps1'
            $hostArguments = @('-NoProfile')
            if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
            & $hostExe @hostArguments -File $aggregate -RunId '12345' -RunAttempt 1 -EvidenceRoot $root -SummaryJsonPath $summaryJson | Out-Null
            $LASTEXITCODE | Should -Be 0
            $row = (Get-Content -LiteralPath $summaryJson -Raw | ConvertFrom-Json).scenarios[0]
            $row.category | Should -Be 'PASS'
            $row.verdict | Should -Be 'passed'
        }
    }

    Context 'Retry of scenes the lab could not measure' {
        BeforeAll {
            $script:retryCi = Join-Path $PSScriptRoot '..\..\tests\e2e\ci'
            function Write-FirstVisitSceneEvidence {
                param([string]$Root, [string]$Scene, [string]$Verdict = 'passed', [bool]$VmStall = $false, [string]$PrepareStatus = 'passed')
                $dir = Join-Path (Join-Path (Join-Path $Root '12345') '1') $Scene
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                [IO.File]::WriteAllText((Join-Path $dir 'cleanup.json'), '{"status":"passed","error":""}')
                if ($PrepareStatus -ne 'passed') {
                    [IO.File]::WriteAllText((Join-Path $dir 'prepare.json'), '{"status":"failed","error":"first-visit-guest-result-missing-prepare-configure"}')
                    return
                }
                $reasons = @(if ($Verdict -eq 'passed') { @() } else { @('too-many-reloads') })
                $reloads = if ($Verdict -eq 'passed') { 0 } else { 1 }
                [IO.File]::WriteAllText((Join-Path $dir 'prepare.json'), '{"status":"passed","error":""}')
                [IO.File]::WriteAllText((Join-Path $dir 'observe.json'), '{"status":"passed","error":""}')
                $metrics = [ordered]@{ verdict = $Verdict; reasons = $reasons; reloads = $reloads; waveTimesMs = @{ wave1 = 1000 }; warmup = @{ productReasons = @() }; stall = @{ vmStall = $VmStall } }
                [IO.File]::WriteAllText((Join-Path $dir 'metrics.json'), ($metrics | ConvertTo-Json -Depth 6))
            }
            function Invoke-FirstVisitAggregate {
                param([string]$Root)
                $summaryJson = Join-Path $Root 'summary.json'
                $hostExe = (Get-Process -Id $PID).Path
                $hostArguments = @('-NoProfile')
                if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
                & $hostExe @hostArguments -File (Join-Path $script:retryCi 'aggregate-windows-first-visit.ps1') -RunId '12345' -RunAttempt 1 -EvidenceRoot $Root -SummaryJsonPath $summaryJson | Out-Null
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Summary = (Get-Content -LiteralPath $summaryJson -Raw | ConvertFrom-Json) }
            }
            function Invoke-FirstVisitSuiteWithStub {
                # Runs the real suite next to a stub phase runner. BadAttempts is
                # how many attempts of `settled` come out bad before a clean one.
                param([string]$Failure, [int]$BadAttempts = 1, [string[]]$Scenarios = @('settled', 'floor'), [double]$RetryDeadlineMinutes = 270, [string]$Manifest = '')
                $root = Join-Path $TestDrive ('suite-' + [guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path (Join-Path $root 'first-visit') -Force | Out-Null
                New-Item -ItemType Directory -Path (Join-Path $root 'evidence') -Force | Out-Null
                Copy-Item -LiteralPath (Join-Path $script:retryCi 'run-windows-first-visit-suite.ps1') -Destination $root
                foreach ($module in @('FirstVisitOutcome.psm1', 'FirstVisitBudget.psm1')) {
                    Copy-Item -LiteralPath (Join-Path (Join-Path $script:retryCi 'first-visit') $module) -Destination (Join-Path $root 'first-visit')
                }
                $stub = @'
param([string]$Mode, [string]$RunId, [int]$RunAttempt, [string]$ScenarioId, [string]$ArtifactsRoot, [string]$TemplatePath, [string]$PersonalizedExePath, [string]$ControllerCommand, [string]$ControllerPayloadPath)
$calls = Join-Path $ArtifactsRoot 'calls.txt'
Add-Content -LiteralPath $calls -Value "$ScenarioId $Mode"
$dir = Join-Path (Join-Path (Join-Path $ArtifactsRoot $RunId) ([string]$RunAttempt)) $ScenarioId
$attempts = @(Get-Content -LiteralPath $calls | Where-Object { $_ -like 'first-visit-settled*Prepare' }).Count
$bad = ($ScenarioId -like '*settled*') -and ($attempts -le __BAD__)
if ($Mode -eq 'Cleanup') { Set-Content -LiteralPath (Join-Path $dir 'cleanup.json') -Value '{"status":"passed","error":""}'; exit 0 }
if ($Mode -eq 'Prepare') {
    if ($bad -and '__FAILURE__' -eq 'infra') { Set-Content -LiteralPath (Join-Path $dir 'prepare.json') -Value '{"status":"failed","error":"guest-result-missing"}'; exit 1 }
    Set-Content -LiteralPath (Join-Path $dir 'prepare.json') -Value '{"status":"passed","error":""}'; exit 0
}
Set-Content -LiteralPath (Join-Path $dir 'observe.json') -Value '{"status":"passed","error":""}'
$stall = if ('__FAILURE__' -eq 'vm-stall') { 'true' } else { 'false' }
$verdict = if ($bad) { 'failed' } else { 'passed' }
Set-Content -LiteralPath (Join-Path $dir 'metrics.json') -Value ('{"verdict":"' + $verdict + '","reasons":[],"reloads":0,"warmup":{"productReasons":[]},"stall":{"vmStall":' + $stall + '}}')
exit 0
'@
                $stub = $stub.Replace('__BAD__', [string]$BadAttempts).Replace('__FAILURE__', $Failure)
                [IO.File]::WriteAllText((Join-Path $root 'run-windows-desktop-survival.ps1'), $stub)
                foreach ($name in @('template.exe', 'personalized.exe', 'controller.ps1')) { [IO.File]::WriteAllText((Join-Path $root $name), '') }
                if ($Manifest) { [IO.File]::WriteAllText((Join-Path $root 'payload-manifest.json'), $Manifest) }
                $evidence = Join-Path $root 'evidence'
                $command = "& '$(Join-Path $root 'run-windows-first-visit-suite.ps1')' -RunId 12345 -RunAttempt 1 -ArtifactsRoot '$evidence' -TemplatePath '$(Join-Path $root 'template.exe')' -PersonalizedExePath '$(Join-Path $root 'personalized.exe')' -ControllerCommand '$(Join-Path $root 'controller.ps1')' -Scenarios $($Scenarios -join ',') -RetryDeadlineMinutes $RetryDeadlineMinutes; exit `$LASTEXITCODE"
                $hostExe = (Get-Process -Id $PID).Path
                $hostArguments = @('-NoProfile')
                if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
                & $hostExe @hostArguments -Command $command | Out-Null
                return [pscustomobject]@{ ExitCode = $LASTEXITCODE; Evidence = $evidence; Calls = @(Get-Content -LiteralPath (Join-Path $evidence 'calls.txt')) }
            }
        }

        It 'Repeats a scene with <Failure> after the planned scenes and passes on a clean repeat' -TestCases @(
            @{ Failure = 'infra' }
            @{ Failure = 'vm-stall' }
        ) {
            param($Failure)
            $run = Invoke-FirstVisitSuiteWithStub -Failure $Failure
            $run.ExitCode | Should -Be 0
            $prepared = @($run.Calls | Where-Object { $_ -like '* Prepare' })
            $prepared | Should -Be @('first-visit-settled-r1 Prepare', 'first-visit-floor-r1 Prepare', 'first-visit-settled-r1-retry Prepare')
            $run.Calls[-1] | Should -Be 'first-visit-settled-r1-retry Cleanup'
            (Invoke-FirstVisitAggregate -Root $run.Evidence).ExitCode | Should -Be 0
        }

        It 'Never repeats a product failure measured without lab trouble' {
            $run = Invoke-FirstVisitSuiteWithStub -Failure 'product'
            @($run.Calls | Where-Object { $_ -like '*-retry*' }).Count | Should -Be 0
            (Invoke-FirstVisitAggregate -Root $run.Evidence).ExitCode | Should -Be 1
        }

        It 'Tells each scene which DNS engine the template ships: <Name>' -TestCases @(
            @{ Name = 'openpathd'; Manifest = '{"payloads":[],"agentServicePrebuilt":true}'; Engine = 'openpathd' }
            @{ Name = 'built without openpathd'; Manifest = '{"payloads":[],"agentServicePrebuilt":false}'; Engine = 'acrylic' }
            @{ Name = 'older than openpathd'; Manifest = '{"payloads":[]}'; Engine = 'acrylic' }
            @{ Name = 'no manifest'; Manifest = ''; Engine = '' }
        ) {
            param([string]$Name, [string]$Manifest, [string]$Engine)

            $run = Invoke-FirstVisitSuiteWithStub -Failure 'none' -BadAttempts 0 -Scenarios 'settled' -Manifest $Manifest

            $payloadPath = Join-Path $run.Evidence (Join-Path '12345' (Join-Path '1' (Join-Path 'first-visit-settled-r1' 'controller-payload.json')))
            (Get-Content -LiteralPath $payloadPath -Raw | ConvertFrom-Json).firstVisit.templateDnsEngine | Should -Be $Engine
        }

        It 'Repeats once only and stays red when the repeat is bad too' {
            $run = Invoke-FirstVisitSuiteWithStub -Failure 'infra' -BadAttempts 9
            $run.ExitCode | Should -Be 1
            @($run.Calls | Where-Object { $_ -like '*-retry Prepare' }).Count | Should -Be 1
            (Invoke-FirstVisitAggregate -Root $run.Evidence).ExitCode | Should -Be 1
        }

        It 'Skips the repeat when it would not fit the job timeout' {
            $run = Invoke-FirstVisitSuiteWithStub -Failure 'infra' -RetryDeadlineMinutes 1
            $run.ExitCode | Should -Be 1
            @($run.Calls | Where-Object { $_ -like '*-retry*' }).Count | Should -Be 0
        }

        It 'Keeps the replaced scene visible in the summary' {
            $root = Join-Path $TestDrive ('retry-' + [guid]::NewGuid().ToString('N'))
            Write-FirstVisitSceneEvidence -Root $root -Scene 'first-visit-hot-r1' -Verdict 'failed' -VmStall $true
            Write-FirstVisitSceneEvidence -Root $root -Scene 'first-visit-hot-r1-retry'
            $result = Invoke-FirstVisitAggregate -Root $root
            $result.ExitCode | Should -Be 0
            $original = @($result.Summary.scenarios | Where-Object { $_.scenario -eq 'first-visit-hot-r1' })[0]
            $original.category | Should -Be 'RETRIED'
            $original.verdict | Should -Be 'failed'
            $original.error | Should -Match 'vm-stall'
            # The baseline measures the scene that decided, once.
            $result.Summary.baselines.'first-visit-hot'.runs | Should -Be 1
            $result.Summary.baselines.'first-visit-hot'.passed | Should -Be 1
        }

        It 'Does not let a repeat hide a product failure' {
            $root = Join-Path $TestDrive ('retry-' + [guid]::NewGuid().ToString('N'))
            Write-FirstVisitSceneEvidence -Root $root -Scene 'first-visit-hot-r1' -Verdict 'failed'
            Write-FirstVisitSceneEvidence -Root $root -Scene 'first-visit-hot-r1-retry'
            (Invoke-FirstVisitAggregate -Root $root).ExitCode | Should -Be 1
        }
    }

    Context 'Acrylic INI parsing (Phase 6 A)' -Tag 'Phase6' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitDnsTopology.psm1') -Force
            $iniSample = @'
; Acrylic sample with sections, upstreams and masks
[GlobalSection]
PrimaryServerAddress=192.0.2.10
SecondaryServerAddress=192.0.2.11
TertiaryServerAddress=192.0.2.12
QuaternaryServerAddress=
DenaryServerAddress=192.0.2.19
AddressCacheDomainNameAffinityMask=example.com,example.org
AddressCacheQueryTypeAffinityMask=1,28
; PrimaryServerAddress=9.9.9.9
UseWindowsHostsFile=True
[AdditionalSection]
PrimaryServerAddress=198.51.100.7
'@
        }

        It 'Keeps the literal GlobalSection upstream values and affinity masks' {
            $parsed = ConvertFrom-OpenPathAcrylicIniText -Text $iniSample
            $parsed['GlobalSection.PrimaryServerAddress'] | Should -Be '192.0.2.10'
            $parsed['GlobalSection.SecondaryServerAddress'] | Should -Be '192.0.2.11'
            $parsed['GlobalSection.TertiaryServerAddress'] | Should -Be '192.0.2.12'
            $parsed['GlobalSection.AddressCacheDomainNameAffinityMask'] | Should -Be 'example.com,example.org'
            $parsed['GlobalSection.AddressCacheQueryTypeAffinityMask'] | Should -Be '1,28'
            $parsed['AdditionalSection.PrimaryServerAddress'] | Should -Be '198.51.100.7'
        }

        It 'Ignores commented keys and keeps empty values empty' {
            $parsed = ConvertFrom-OpenPathAcrylicIniText -Text $iniSample
            $parsed['GlobalSection.PrimaryServerAddress'] | Should -Not -Be '9.9.9.9'
            $parsed.Contains('GlobalSection.PrimaryServerAddress') | Should -BeTrue
            $parsed['GlobalSection.QuaternaryServerAddress'] | Should -Be ''
        }

        It 'Parses a CRLF file and returns an empty map for empty text' {
            $crlf = ($iniSample -replace "`n", "`r`n")
            $parsed = ConvertFrom-OpenPathAcrylicIniText -Text $crlf
            $parsed['GlobalSection.PrimaryServerAddress'] | Should -Be '192.0.2.10'
            (ConvertFrom-OpenPathAcrylicIniText -Text '').Keys.Count | Should -Be 0
        }
    }

    Context 'Real-site canary metrics (Phase 6 C)' -Tag 'Phase6' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitSiteCanary.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitWarmup.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitOutcome.psm1') -Force
            function ConvertTo-DiagLine {
                param([hashtable]$Event)
                return '2026-10-06 12:00:00 [INFO] [NativeHost] [PID:1] stage=extension-diagnostic ' + (($Event | ConvertTo-Json -Compress))
            }
            $script:canaryLines = @(
                (ConvertTo-DiagLine @{ ts = 1000; kind = 'navigation'; source = 'onBeforeNavigate'; host = 'www.example.invalid' }),
                (ConvertTo-DiagLine @{ ts = 1200; kind = 'hold'; dependencyHost = 'cdn1.example.invalid'; tabId = 5; type = 'script' }),
                (ConvertTo-DiagLine @{ ts = 2000; kind = 'hold-outcome'; dependencyHost = 'cdn1.example.invalid'; outcome = 'ready'; ms = 800; tabId = 5 }),
                (ConvertTo-DiagLine @{ ts = 2500; kind = 'hold'; dependencyHost = 'cdn2.example.invalid'; tabId = -1; type = 'image' }),
                (ConvertTo-DiagLine @{ ts = 7700; kind = 'hold-outcome'; dependencyHost = 'cdn2.example.invalid'; outcome = 'cancelled-budget'; ms = 5200; tabId = -1 }),
                (ConvertTo-DiagLine @{ ts = 8000; kind = 'reload-decision'; reason = 'ready-adopted-document'; tabId = 5 }),
                'not a diagnostic line'
            )
        }

        It 'Aggregates hold outcomes, ready times, reloads and service-worker holds' {
            $metrics = Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines $script:canaryLines
            $metrics.holds | Should -Be 2
            $metrics.outcomeCounts.ready | Should -Be 1
            $metrics.outcomeCounts.'cancelled-budget' | Should -Be 1
            $metrics.readyP50Ms | Should -Be 800
            $metrics.readyMaxMs | Should -Be 800
            $metrics.lastReadyFromNavigationMs | Should -Be 1000
            $metrics.reloads | Should -Be 1
            ($metrics.reloadReasons -join ',') | Should -Be 'ready-adopted-document'
            $metrics.serviceWorkerHolds | Should -Be 1
        }

        It 'Computes the retention to ready p95 by nearest rank (Phase 7 L1 fix)' {
            # Reviewer regression vector from run 37788016988 r2: with six
            # retentions the p95 must land on ceil(0.95 * 6) = the maximum.
            $durations = 1620, 1634, 2065, 2125, 2126, 4295
            $lines = @()
            $ts = 1000
            foreach ($duration in $durations) {
                $hostName = "cdn$duration.example.invalid"
                $ts += 250
                $lines += (ConvertTo-DiagLine @{ ts = $ts; kind = 'hold'; dependencyHost = $hostName; tabId = 5; type = 'script' })
                $ts += 250
                $lines += (ConvertTo-DiagLine @{ ts = $ts; kind = 'hold-outcome'; dependencyHost = $hostName; outcome = 'ready'; ms = $duration; tabId = 5 })
            }
            $metrics = Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines $lines
            $metrics.readyCount | Should -Be 6
            $metrics.readyP95Ms | Should -Be 4295
        }

        It 'Fails the canary when any hold is not ready, a negative follow-up appears or reloads exceed one' {
            $metrics = Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines $script:canaryLines
            $verdict = Get-OpenPathFirstVisitCanaryVerdict -Metrics $metrics -MozResult ([pscustomobject]@{ negativeCount = 0 })
            $verdict.status | Should -Be 'CANARY-RED'
            ($verdict.reasons -join ',') | Should -Match 'holds-not-ready:1'

            $okLines = @(
                (ConvertTo-DiagLine @{ ts = 1200; kind = 'hold'; dependencyHost = 'cdn1.example.invalid'; tabId = 5 }),
                (ConvertTo-DiagLine @{ ts = 2000; kind = 'hold-outcome'; dependencyHost = 'cdn1.example.invalid'; outcome = 'ready'; ms = 800; tabId = 5 })
            )
            $okMetrics = Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines $okLines
            (Get-OpenPathFirstVisitCanaryVerdict -Metrics $okMetrics -MozResult ([pscustomobject]@{ negativeCount = 0 })).status | Should -Be 'CANARY-PASS'
            (Get-OpenPathFirstVisitCanaryVerdict -Metrics $okMetrics -MozResult ([pscustomobject]@{ negativeCount = 2 })).status | Should -Be 'CANARY-RED'
            $manyReloads = Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines ($okLines + (ConvertTo-DiagLine @{ ts = 3000; kind = 'reload-decision'; reason = 'a' }) + (ConvertTo-DiagLine @{ ts = 4000; kind = 'reload-decision'; reason = 'b' }))
            (Get-OpenPathFirstVisitCanaryVerdict -Metrics $manyReloads -MozResult ([pscustomobject]@{ negativeCount = 0 })).status | Should -Be 'CANARY-RED'
        }

        It 'Only counts MOZ negatives for learned hosts after their ready time' {
            $readyTs = [long]([datetimeoffset]::ParseExact('2026-10-06 12:00:10.000000', 'yyyy-MM-dd HH:mm:ss.ffffff', [System.Globalization.CultureInfo]::InvariantCulture)).ToUnixTimeMilliseconds()
            $beforeTs = $readyTs - 5000
            $afterTs = $readyTs + 5000
            $format = { param([long]$Ts) ([datetimeoffset]::FromUnixTimeMilliseconds($Ts)).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss.ffffff') }
            $mozLines = @(
                ((& $format $beforeTs) + ' UTC - [1:1]: D/nsHostResolver DNS lookup for cdn1.example.invalid'),
                ((& $format $afterTs) + ' UTC - [1:1]: D/nsHostResolver DNS lookup for cdn1.example.invalid'),
                ((& $format $afterTs) + ' UTC - [1:1]: E/nsHostResolver failed for cdn1.example.invalid NS_ERROR_UNKNOWN_HOST'),
                ((& $format $afterTs) + ' UTC - [1:1]: D/nsHostResolver something for unrelated.example')
            )
            $result = Select-OpenPathFirstVisitMozHostLines -MozLines $mozLines -Hosts @('cdn1.example.invalid') -ReadyTimes ([pscustomobject]@{ 'cdn1.example.invalid' = $readyTs })
            $result.negativeCount | Should -Be 1
            @($result.linesByHost['cdn1.example.invalid']).Count | Should -Be 3
        }

        It 'Measures worker stamp to ready gaps over two seconds' {
            $stampText = '2026-10-06 12:00:00 [INFO] [Update.Runtime.psm1] [PID:9] Runtime dependency fast apply overlay generation stamped: appliedGeneration=3'
            $stampEpoch = [long]([datetimeoffset]::ParseExact('2026-10-06 12:00:00', 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)).ToUnixTimeMilliseconds()
            $readyEvents = @(
                [pscustomobject]@{ dependencyHost = 'slow.example'; ts = $stampEpoch + 3200 },
                [pscustomobject]@{ dependencyHost = 'fast.example'; ts = $stampEpoch + 500 }
            )
            $gaps = @(Get-OpenPathFirstVisitStampGaps -OpenPathLines @($stampText) -ReadyEvents $readyEvents)
            $gaps.Count | Should -Be 1
            $gaps[0].host | Should -Be 'slow.example'
            $gaps[0].gapMs | Should -Be 3200
        }

        It 'Names a Smart App Control block from the CodeIntegrity events' {
            $codeIntegrity = [ordered]@{
                codeIntegrity = @(
                    'Event[0]:',
                    '  Date: 2026-10-06T12:30:00.1234567Z',
                    '  Event ID: 3033',
                    '  Description:',
                    '  Code Integrity determined that a process (C:\OpenPath\browser-extension\firefox\native\OpenPath-NativeHost.exe) attempted to load a file that did not meet the Microsoft signing level requirements.',
                    'Event[1]:',
                    '  Date: 2026-10-06T12:30:01.1234567Z',
                    '  Event ID: 3077',
                    '  Description:',
                    '  Code Integrity would have blocked notepad.exe (audit).'
                )
            }
            $hostVerdict = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -CodeIntegrityEvents $codeIntegrity -SmartAppControlState 'On'
            $hostVerdict.status | Should -Be 'failed'
            $hostVerdict.productReasons | Should -Contain 'native-host-blocked-by-smart-app-control'
            $hostVerdict.blockedBySmartAppControl | Should -BeTrue
            $hostVerdict.signals.smartAppControlState | Should -Be 'On'
            $hostVerdict.smartAppControlEvidence[0].eventId | Should -Be 3033
            # Audit-only events for unrelated binaries never produce the signal.
            $auditOnly = [ordered]@{ codeIntegrity = @('Event[0]:', '  Event ID: 3077', '  notepad.exe (audit)') }
            (Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -CodeIntegrityEvents $auditOnly).blockedBySmartAppControl | Should -BeFalse
        }

        It 'Validates the site and smart_app_control dispatch inputs before touching the lab' {
            $config = [pscustomobject]@{ hostAddress = '192.168.1.150' }
            function New-FirstVisitPayload {
                param([hashtable]$FirstVisit)
                return [pscustomobject]@{ firstVisit = [pscustomobject]$FirstVisit }
            }
            $site = Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-site'; siteUrl = 'https://example.invalid/'; siteWhitelist = 'example.invalid' }) -Config $config
            $site.SiteMode | Should -BeTrue
            $site.SiteUrl | Should -Be 'https://example.invalid/'
            $site.SiteDomains | Should -Contain 'example.invalid'
            $siteClassBoot = Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-site-class-boot'; siteUrl = 'https://example.invalid/'; siteWhitelist = 'example.invalid' }) -Config $config
            $siteClassBoot.SiteMode | Should -BeTrue
            { Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-site' }) -Config $config } | Should -Throw '*first-visit-site-url-required*'
            { Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-site'; siteUrl = 'https://example.invalid/a b' }) -Config $config } | Should -Throw '*first-visit-site-url-invalid*'
            { Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-site'; siteUrl = 'https://example.invalid/'; siteWhitelist = 'bad_domain!' }) -Config $config } | Should -Throw '*first-visit-site-domain-invalid*'
            $sac = Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-class-boot'; smartAppControl = 'on' }) -Config $config
            $sac.SmartAppControl | Should -Be 'on'
            { Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-settled'; smartAppControl = 'on' }) -Config $config } | Should -Throw '*requires-class-boot*'
            { Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-class-boot'; smartAppControl = 'maybe' }) -Config $config } | Should -Throw '*smart-app-control-invalid*'
            # `site-class-boot` is a class-boot flow, so the SAC simulation is allowed there.
            { Get-OpenPathFirstVisitSettings -Payload (New-FirstVisitPayload @{ scenario = 'first-visit-site-class-boot'; siteUrl = 'https://example.invalid/'; siteWhitelist = 'example.invalid'; smartAppControl = 'on' }) -Config $config } | Should -Not -Throw
        }

        It 'Classifies a canary scene as CANARY-PASS/CANARY-RED and only INFRA fails the run' {
            $root = Join-Path $TestDrive ('aggregate-' + [guid]::NewGuid().ToString('N'))
            $scenarioDir = Join-Path (Join-Path (Join-Path $root '12345') '1') 'first-visit-site-r1'
            New-Item -ItemType Directory -Path $scenarioDir -Force | Out-Null
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'prepare.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'observe.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'cleanup.json'), '{"status":"passed","error":""}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'observe-verdict.json'), '{"schemaVersion":1,"scenario":"first-visit-site","source":"canary","canary":true,"canaryStatus":"CANARY-RED","canaryReasons":["holds-not-ready:1"],"reportPresent":false,"verdict":{"status":"canary-red","reasons":["holds-not-ready:1"]},"productReasons":[],"evidenceIncomplete":false}')
            [IO.File]::WriteAllText((Join-Path $scenarioDir 'metrics.json'), '{"scenario":"first-visit-site","verdict":"canary-red","reasons":["holds-not-ready:1"],"reloads":0,"warmup":{"productReasons":[]},"canary":{"status":"CANARY-RED","metrics":{"holds":2,"readyP50Ms":800,"readyMaxMs":900,"reloads":1},"negativeCount":0}}')
            $summaryJson = Join-Path $root 'summary.json'
            $hostExe = (Get-Process -Id $PID).Path
            $aggregate = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\aggregate-windows-first-visit.ps1'
            $hostArguments = @('-NoProfile')
            if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
            & $hostExe @hostArguments -File $aggregate -RunId '12345' -RunAttempt 1 -EvidenceRoot $root -SummaryJsonPath $summaryJson | Out-Null
            $LASTEXITCODE | Should -Be 0
            $row = (Get-Content -LiteralPath $summaryJson -Raw | ConvertFrom-Json).scenarios[0]
            $row.category | Should -Be 'CANARY-RED'
            $row.canaryStatus | Should -Be 'CANARY-RED'
            # An incomplete canary is INFRA and does fail the run. The pure
            # classifier is exercised directly so the test never needs a second
            # aggregate host process (the Windows shard's per-file timeout).
            $infraOutcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile ([pscustomobject]@{
                    scenario = 'first-visit-site'; source = 'canary'; canary = $true; canaryStatus = 'CANARY-PASS'
                    reportPresent = $false; productReasons = @(); evidenceIncomplete = $true; collectError = 'collect-timeout'
                    verdict = [pscustomobject]@{ status = 'canary-pass'; reasons = @() }
                }) -Metrics $null -Scenario 'first-visit-site'
            $infraOutcome.category | Should -Be 'INFRA'
            $infraOutcome.error | Should -Be 'collect-timeout'
        }
    }

    Context 'Visit launch wrapper (Phase 6.1 A)' -Tag 'Phase61' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitLaunch.psm1') -Force
            $firefoxPath = 'C:\Program Files\Mozilla Firefox\firefox.exe'
            $url = 'https://example.invalid/'
            $root = 'C:\OpenPath\lab\first-visit'
            $script:launchBody = ConvertTo-OpenPathFirstVisitFirefoxCmdBody -FirefoxPath $firefoxPath -Url $url -Tag 'visit' -Root $root -MozLog $true
            $script:launchLines = @($script:launchBody -split "`r?`n")
        }

        It 'Keeps every set directive on its own line and exactly one quoted launch line with -new-window and the URL' {
            $launchLines = @($script:launchLines | Where-Object { $_ -match '^\s*"' })
            $launchLines.Count | Should -Be 1
            $launchLines[0].Contains('"' + $firefoxPath + '"') | Should -BeTrue
            $launchLines[0].Contains('-new-window') | Should -BeTrue
            $launchLines[0].Contains('"' + $url + '"') | Should -BeTrue
            $launchLines[0] | Should -Match 'firefox-visit\.log'
            $script:launchLines | Should -Contain '@echo off'
            # The old here-string glued the last set directive to the launch
            # line: no set line may ever carry firefox.exe.
            foreach ($line in $script:launchLines) {
                if ($line -match '^\s*set\s') { $line | Should -Not -Match 'firefox\.exe' }
            }
        }

        It 'Uses Firefox MOZ_LOG rotation and no unknown environment variable' {
            $moz = @($script:launchLines | Where-Object { $_ -match '^\s*set\s+MOZ_LOG' })
            $moz.Count | Should -Be 2
            ($moz -join "`n") | Should -Match 'timestamp,rotate:16,nsHostResolver:5'
            ($moz -join "`n").Contains("$root\moz\hostresolver.log") | Should -BeTrue
            @($script:launchLines | Where-Object { $_ -match 'MOZ_LOG_FILE_MAX_SIZE' }).Count | Should -Be 0
        }

        It 'Omits every MOZ_LOG directive when the canary logging is off' {
            $plain = ConvertTo-OpenPathFirstVisitFirefoxCmdBody -FirefoxPath 'C:\PF\firefox.exe' -Url 'http://example.invalid/' -Tag 'warmup' -Root 'C:\root' -MozLog $false
            $plain | Should -Not -Match 'MOZ_LOG'
            @($plain -split "`r?`n" | Where-Object { $_ -match '^\s*"' }).Count | Should -Be 1
        }
    }

    Context 'SAC positive control and canary navigation (Phase 6.1 B/C)' -Tag 'Phase61' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitWarmup.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitSiteCanary.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitOutcome.psm1') -Force
            function ConvertTo-DiagLine61 {
                param([hashtable]$Event)
                return '2026-10-07 08:00:00 [INFO] [NativeHost] [PID:1] stage=extension-diagnostic ' + (($Event | ConvertTo-Json -Compress))
            }
        }

        It 'Only counts SAC as applied with UMCI enforced AND the MOTW control blocked' {
            $state = [pscustomobject]@{ deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 2 } }
            $blockedMotw = [pscustomobject]@{
                plain = [pscustomobject]@{ started = $true; exitCode = 7 }
                motw  = [pscustomobject]@{ started = $false; error = 'blocked by policy'; nativeError = 1260 }
            }
            (Get-OpenPathFirstVisitSacDecision -SacState $state -SacControl $blockedMotw).applied | Should -BeTrue
            # The registry saying On is not enough: the MOTW control must be blocked.
            $ranMotw = [pscustomobject]@{
                plain = [pscustomobject]@{ started = $true; exitCode = 7 }
                motw  = [pscustomobject]@{ started = $true; exitCode = 7 }
            }
            (Get-OpenPathFirstVisitSacDecision -SacState $state -SacControl $ranMotw).applied | Should -BeFalse
            # A blocked MOTW without UMCI enforcement is not enough either.
            $auditState = [pscustomobject]@{ deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 1 } }
            (Get-OpenPathFirstVisitSacDecision -SacState $auditState -SacControl $blockedMotw).applied | Should -BeFalse
            # No control at all can never pass.
            (Get-OpenPathFirstVisitSacDecision -SacState $state -SacControl $null).applied | Should -BeFalse
        }

        It 'Reads the Smart App Control block from the CodeIntegrity XML with file and policy' {
            $xml = @'
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>3033</EventID><TimeCreated SystemTime="2026-10-07T08:00:00.1234567Z"/></System><EventData><Data Name="PolicyId">{11111111-2222-3333-4444-555555555555}</Data><Data Name="FileName">\Device\HarddiskVolume3\Program Files\OpenPath\OpenPath-NativeHost.exe</Data></EventData></Event>
<Event xmlns="http://schemas.microsoft.com/win/2004/08/events/event"><System><EventID>3077</EventID><TimeCreated SystemTime="2026-10-07T08:00:01.1234567Z"/></System><EventData><Data Name="FileName">notepad.exe</Data></EventData></Event>
'@
            $events = [ordered]@{ codeIntegrityXml = [ordered]@{ xml = $xml } }
            $evidence = @(Select-FirstVisitSmartAppControlEvidence -Events $events)
            $evidence.Count | Should -Be 1
            $evidence[0].eventId | Should -Be 3033
            $evidence[0].blocking | Should -BeTrue
            $evidence[0].policy | Should -Be '{11111111-2222-3333-4444-555555555555}'
            $verdict = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -CodeIntegrityEvents $events
            $verdict.productReasons | Should -Contain 'native-host-blocked-by-smart-app-control'
            # Audit-only events (3076/3077) never raise the product signal.
            $auditOnly = [ordered]@{ codeIntegrityXml = [ordered]@{ xml = '<Event><System><EventID>3077</EventID><TimeCreated SystemTime="2026-10-07T08:00:02Z"/></System><EventData><Data Name="FileName">OpenPath-NativeHost.exe</Data></EventData></Event>' } }
            (Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -CodeIntegrityEvents $auditOnly).blockedBySmartAppControl | Should -BeFalse
        }

        It 'Names a Smart App Control block from the product build evidence (Phase 8 H2)' {
            $hostCompile = [ordered]@{
                buildDiagnostics = [pscustomobject]@{
                    status = 'HealthCheckFailed'
                    error  = 'health-check-timeout (Smart App Control is enforcing and may block the unsigned compiled host)'
                }
                healthReasonCode = ''
            }
            $verdict = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -CodeIntegrityEvents $null -SmartAppControlState 'On' -HostCompile $hostCompile
            $verdict.blockedBySmartAppControl | Should -BeTrue
            $verdict.productReasons | Should -Contain 'native-host-blocked-by-smart-app-control'
            $verdict.productSacEvidence.buildError | Should -Match 'Smart App Control'
            # The compiled-health reason code alone is enough too.
            $fromReason = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -HostCompile ([pscustomobject]@{ healthReasonCode = 'native_host_smart_app_control_blocked' })
            $fromReason.blockedBySmartAppControl | Should -BeTrue
            # A generic fallback without the product SAC marker keeps the AppControl classification.
            $generic = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -Events $null -Capabilities 'native-host-log' -HostCompile ([pscustomobject]@{ buildDiagnostics = [pscustomobject]@{ error = 'native-host-compile-backoff' } })
            $generic.blockedBySmartAppControl | Should -BeFalse
        }

        It 'Records both positive-control samples per checkpoint (Phase 8 H2)' {
            $state = [pscustomobject]@{ deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 2 } }
            $blockedThenRan = [pscustomobject]@{
                plainSamples = @(
                    [pscustomobject]@{ started = $true; exitCode = 7 },
                    [pscustomobject]@{ started = $true; exitCode = 7 }
                )
                motwSamples  = @(
                    [pscustomobject]@{ started = $false; error = 'blocked by policy'; nativeError = 1260 },
                    [pscustomobject]@{ started = $true; exitCode = 7 }
                )
            }
            $decision = Get-OpenPathFirstVisitSacDecision -SacState $state -SacControl $blockedThenRan
            $decision.applied | Should -BeTrue
            @($decision.motwSamples).Count | Should -Be 2
            $decision.motwBlockedCount | Should -Be 1
            $decision.positiveControlConsistent | Should -BeFalse
            $consistent = Get-OpenPathFirstVisitSacDecision -SacState $state -SacControl ([pscustomobject]@{
                    plainSamples = @([pscustomobject]@{ started = $true; exitCode = 7 }, [pscustomobject]@{ started = $true; exitCode = 7 })
                    motwSamples  = @([pscustomobject]@{ started = $false }, [pscustomobject]@{ started = $false })
                })
            $consistent.applied | Should -BeTrue
            $consistent.positiveControlConsistent | Should -BeTrue
        }

        It 'Bounds the CodeIntegrity XML with a real truncated flag (Phase 8 H2)' {
            $two = '<Event xmlns="http://x"><System><EventID>3033</EventID></System></Event><Event xmlns="http://x"><System><EventID>3077</EventID></System></Event>'
            $bounded = Get-FirstVisitCodeIntegrityBounded -Xml $two -MaxEvents 1
            $bounded.events | Should -Be 2
            $bounded.truncated | Should -BeTrue
            $fits = Get-FirstVisitCodeIntegrityBounded -Xml '<Event xmlns="http://x"><System><EventID>3033</EventID></System></Event>' -MaxEvents 5
            $fits.truncated | Should -BeFalse
            $long = ('<Event xmlns="http://x"><System><EventID>3033</EventID></System></Event>' * 400)
            $cut = Get-FirstVisitCodeIntegrityBounded -Xml $long
            $cut.truncated | Should -BeTrue
            $cut.xml.Length | Should -Be 8204
            $cut.xml.EndsWith('...truncated') | Should -BeTrue
        }

        It 'Requires the site host to be navigated or the scene is INFRA site-not-navigated' {
            $lines = @(
                (ConvertTo-DiagLine61 @{ ts = 1000; kind = 'navigation'; source = 'onCommitted'; host = 'www.example.invalid' }),
                (ConvertTo-DiagLine61 @{ ts = 1200; kind = 'hold'; dependencyHost = 'cdn.example.invalid'; tabId = 5 })
            )
            $metrics = Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines $lines -SiteHost 'www.example.invalid'
            $metrics.siteNavigated | Should -BeTrue
            $metrics.siteNavigationTs | Should -Be 1000
            (Get-OpenPathFirstVisitCanaryMetrics -DiagnosticLines $lines -SiteHost 'other.example.invalid').siteNavigated | Should -BeFalse
            $outcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile ([pscustomobject]@{
                    scenario = 'first-visit-site'; source = 'canary'; canary = $true; canaryStatus = 'CANARY-RED'
                    siteNavigated = $false; reportPresent = $false; productReasons = @()
                    verdict = [pscustomobject]@{ status = 'canary-red'; reasons = @('no-holds-observed') }
                }) -Metrics $null -Scenario 'first-visit-site'
            $outcome.category | Should -Be 'INFRA'
            $outcome.error | Should -Be 'site-not-navigated'
            # A navigated canary keeps its CANARY status as the category.
            $navigatedOutcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile ([pscustomobject]@{
                    scenario = 'first-visit-site'; source = 'canary'; canary = $true; canaryStatus = 'CANARY-PASS'
                    siteNavigated = $true; reportPresent = $false; productReasons = @()
                    verdict = [pscustomobject]@{ status = 'canary-pass'; reasons = @() }
                }) -Metrics $null -Scenario 'first-visit-site'
            $navigatedOutcome.category | Should -Be 'CANARY-PASS'
        }
    }

    Context 'Update contention and stall diagnosis (Phase 7 P1/L1/L2/L3)' -Tag 'Phase7' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitUpdateContention.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitStall.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitOutcome.psm1') -Force
        }

        It 'Parses the update runs and detects an update in course at the first retention' {
            $start = '2026-10-08 10:00:00'
            $openpath = @(
                "$start [INFO] [Update.Runtime.psm1] [PID:1] === Starting openpath update ===",
                '2026-10-08 10:00:05 [INFO] [Update.Runtime.psm1] [PID:1] OpenPath update stages totalMs=5000 enrollment=1 config-sync=1 portal-state=1 reconcile=1 backup=1 download=1 apply=1',
                '2026-10-08 10:01:00 [INFO] [RuntimeDependency.Worker.ps1] [PID:2] Runtime dependency worker detected 1 queue file(s) queueFileAgeMs=5'
            )
            $runs = @(Get-OpenPathFirstVisitUpdateRuns -OpenPathLines $openpath)
            $runs.Count | Should -Be 1
            $runs[0].endMs | Should -Not -BeNullOrEmpty
            $runStartMs = [long]$runs[0].startMs
            $firstRetention = $runStartMs + 3000

            $diag = @(
                ('2026-10-08 10:00:03 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold","dependencyHost":"i.redd.it","ts":' + $firstRetention + '}'),
                ('2026-10-08 10:00:12 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold-outcome","dependencyHost":"i.redd.it","outcome":"cancelled-budget","ms":9500,"ts":' + ($firstRetention + 9500) + '}')
            )
            (Get-OpenPathFirstVisitFirstRetentionMs -DiagnosticLines $diag) | Should -Be $firstRetention

            $red = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $openpath -DiagnosticLines $diag -CanaryMetrics ([pscustomobject]@{
                    holds = 2; readyCount = 1; readyP95Ms = 9500; readyMaxMs = 9500
                    outcomeCounts = [ordered]@{ ready = 1; 'cancelled-budget' = 1 }
                })
            $red.updateInCourse | Should -BeTrue
            $red.verdict | Should -Be 'CONTENTION-RED'
            $red.cancelledBudget | Should -Be 1
            $red.reasons | Should -Contain 'holds-not-ready:1'
            $red.reasons | Should -Contain 'ready-p95-over-budget:9500'

            # A still-running update (no completion line) counts as in course, and
            # an all-ready batch inside the budget passes.
            $openRun = @("$start [INFO] [Update.Runtime.psm1] [PID:1] === Starting openpath update ===")
            $diagReady = @(
                ('2026-10-08 10:00:03 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold","dependencyHost":"i.redd.it","ts":' + $firstRetention + '}'),
                ('2026-10-08 10:00:06 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold-outcome","dependencyHost":"i.redd.it","outcome":"ready","ms":2500,"ts":' + ($firstRetention + 2500) + '}')
            )
            $green = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $openRun -DiagnosticLines $diagReady -DnsEngine @{ engine = 'acrylic' } -CanaryMetrics ([pscustomobject]@{
                    holds = 1; readyCount = 1; readyP95Ms = 2500; readyMaxMs = 2500
                    outcomeCounts = [ordered]@{ ready = 1 }
                })
            $green.updateInCourse | Should -BeTrue
            $green.verdict | Should -Be 'CONTENTION-PASS'
            $green.cancelledBudget | Should -Be 0

            # No overlap: the update ended before the first retention.
            $late = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $openpath -DiagnosticLines @(
                ('2026-10-08 10:05:00 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold","dependencyHost":"i.redd.it","ts":' + ($runStartMs + 300000) + '}')
            ) -CanaryMetrics ([pscustomobject]@{ holds = 1; readyCount = 1; readyP95Ms = 500; readyMaxMs = 500; outcomeCounts = [ordered]@{ ready = 1 } })
            $late.updateInCourse | Should -BeFalse
            $late.verdict | Should -Be 'CONTENTION-RED'
            $late.reasons | Should -Contain 'update-not-in-course-at-first-retention'

            # Phase 7 L1 fix: the guest trigger evidence backs the precondition
            # when the collected tail no longer carries the run start.
            $tailWithoutStart = @('2026-10-08 10:00:04 [INFO] [Update.Runtime.psm1] [PID:1] OpenPath update stage=download ms=10 lock=cycle')
            $fromTrigger = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $tailWithoutStart -DiagnosticLines $diagReady -DnsEngine @{ engine = 'acrylic' } -CanaryMetrics ([pscustomobject]@{
                    holds = 1; readyCount = 1; readyP95Ms = 2500; readyMaxMs = 2500
                    outcomeCounts = [ordered]@{ ready = 1 }
                }) -TriggerEvidence ([pscustomobject]@{
                    inCourse     = $true
                    runningStart = "$start [INFO] [Update.Runtime.psm1] [PID:1] === Starting openpath update ==="
                })
            $fromTrigger.updateInCourse | Should -BeTrue
            $fromTrigger.verdict | Should -Be 'CONTENTION-PASS'
        }

        It 'Fails the restart invariants on the literal nightly update-contention log (Phase 8f F5)' {
            # Literal openpath.log of the update-contention scene from the
            # scheduled nightly 38866058026 (2026-10-16, SHA 1c363288): ten
            # Acrylic restarts in seven minutes, nine of them inside Update
            # cycles whose hosts file and INI were unchanged, plus one overlap
            # between two processes. The invariants must catch both.
            $fixture = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\fixtures\update-contention-nightly-38866058026-openpath-log.txt'
            Test-Path -LiteralPath $fixture | Should -BeTrue
            $lines = @(Get-Content -LiteralPath $fixture)

            $invariants = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $lines
            $invariants.restartCount | Should -Be 10
            $invariants.unchangedCycles | Should -Be 3
            $invariants.unchangedCycleRestarts | Should -Be 9
            $invariants.overlapCount | Should -Be 1
            $invariants.reasons | Should -Contain 'acrylic-restart-unchanged'
            $invariants.reasons | Should -Contain 'acrylic-restart-overlap'
            $invariants.reasons | Should -Not -Contain 'acrylic-restart-near-ready'

            # Through the scene verdict: the wave counters can be perfect and
            # the invariants still force CONTENTION-RED.
            $verdict = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $lines -DiagnosticLines @() -DnsEngine @{ engine = 'acrylic' } -CanaryMetrics ([pscustomobject]@{
                    holds = 1; readyCount = 1; readyP95Ms = 500; readyMaxMs = 500
                    outcomeCounts = [ordered]@{ ready = 1 }
                })
            $verdict.verdict | Should -Be 'CONTENTION-RED'
            $verdict.reasons | Should -Contain 'acrylic-restart-unchanged'
            $verdict.reasons | Should -Contain 'acrylic-restart-overlap'
            $verdict.acrylicRestarts.unchangedCycleRestarts | Should -Be 9
        }

        It 'Keeps the healthy fixed-product log green and the old-product control red (Phase 8f F5, literal runs)' {
            $fx = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\fixtures'
            # Run 38921473331 (auto-run on the fixed product, full post-visit
            # log + the visit diagnostics): the three fast-apply restarts are
            # content changes and the readies legitimately follow them (11
            # near-ready pairs, all justified), while the 60-line collect tail
            # alone - the defect that made that run's own analysis blind - sees
            # none of it.
            $autoLog = @(Get-Content -LiteralPath (Join-Path $fx 'update-contention-autorun-38921473331-openpath-log.txt'))
            $autoDiag = @(Get-Content -LiteralPath (Join-Path $fx 'update-contention-autorun-38921473331-diagnostics.txt'))
            $auto = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $autoLog -DiagnosticLines $autoDiag
            $auto.restartCount | Should -Be 4
            $auto.unchangedCycleRestarts | Should -Be 0
            $auto.overlapCount | Should -Be 0
            $auto.nearReadyCount | Should -Be 11
            $auto.unjustifiedNearReadyCount | Should -Be 0
            $auto.reasons.Count | Should -Be 0

            $tailOnly = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines @($autoLog | Select-Object -Last 60) -DiagnosticLines $autoDiag
            $tailOnly.restartCount | Should -Be 0

            # Run 38911355649 (the control: 1c363288 template + this harness,
            # full log): restarts without a reason line inside unchanged cycles
            # and one overlap stay PRODUCT-red.
            $controlLog = @(Get-Content -LiteralPath (Join-Path $fx 'update-contention-control-38911355649-openpath-log.txt'))
            $control = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $controlLog
            $control.unchangedCycleRestarts | Should -Be 9
            $control.overlapCount | Should -Be 1
            $control.reasons | Should -Contain 'acrylic-restart-unchanged'
            $control.reasons | Should -Contain 'acrylic-restart-overlap'
        }

        It 'Flags a restart next to a ready event and stays quiet otherwise (Phase 8f F5)' {
            $restartAt = [DateTimeOffset]::ParseExact('2026-10-16 10:00:00', 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)
            $baseMs = [long]$restartAt.ToUnixTimeMilliseconds()
            $restartLines = @(
                '2026-10-16 10:00:00 [INFO] [DNS.Acrylic.Service.ps1] [PID:900] Restarting Acrylic service...',
                '2026-10-16 10:00:01 [INFO] [DNS.Acrylic.Service.ps1] [PID:900] Acrylic service restarted successfully'
            )
            $nearDiagnostics = @(
                ('2026-10-16 10:00:01 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold-outcome","outcome":"ready","ts":' + ($baseMs + 1500) + '}')
            )
            $near = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $restartLines -DiagnosticLines $nearDiagnostics
            $near.reasons | Should -Contain 'acrylic-restart-near-ready'
            $near.nearReadyCount | Should -Be 1
            $near.unjustifiedNearReadyCount | Should -Be 1

            # F4: a restart identified as a real content change is the designed
            # way to load new content; the ready that follows its own stamp is
            # not a violation. Legacy logs have no reason line and always count.
            $contentChangedLines = $restartLines + @(
                '2026-10-16 10:00:01 [INFO] [DNS.Acrylic.Service.ps1] [PID:900] Acrylic restart reason=content-changed caller=Invoke-OpenPathRuntimeDependencyFastApply pid=900 ms=1400'
            )
            $contentChanged = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $contentChangedLines -DiagnosticLines $nearDiagnostics
            $contentChanged.reasons | Should -Not -Contain 'acrylic-restart-near-ready'
            $contentChanged.nearReadyCount | Should -Be 1
            $contentChanged.unjustifiedNearReadyCount | Should -Be 0

            $farDiagnostics = @(
                ('2026-10-16 10:01:00 [INFO] [OpenPath-NativeHost] stage=extension-diagnostic {"kind":"hold-outcome","outcome":"ready","ts":' + ($baseMs + 60000) + '}')
            )
            $far = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $restartLines -DiagnosticLines $farDiagnostics
            $far.reasons | Should -Not -Contain 'acrylic-restart-near-ready'
            $far.nearReadyCount | Should -Be 0

            # A completed unchanged cycle with a skip line (the Phase 8f
            # product shape) stays quiet: the skipped line is not a restart.
            $healthy = @(
                '2026-10-16 10:05:00 [INFO] [Update.Runtime.psm1] [PID:901] === Starting openpath update ===',
                '2026-10-16 10:05:01 [INFO] [DNS.Acrylic.Config.ps1] [PID:901] AcrylicHosts.txt effective content unchanged; skipping rewrite',
                '2026-10-16 10:05:01 [INFO] [DNS.Acrylic.Config.ps1] [PID:901] Acrylic configuration unchanged; skipping rewrite',
                '2026-10-16 10:05:02 [INFO] [DNS.Acrylic.Service.ps1] [PID:901] Acrylic restart skipped reason=stable caller=Restore-OpenPathProtectedMode pid=901 ms=12',
                '2026-10-16 10:05:03 [INFO] [Update.Runtime.psm1] [PID:901] OpenPath update stages totalMs=3000 enrollment=1 config-sync=1 portal-state=1 reconcile=1 backup=1 download=1 apply=1'
            )
            $quiet = Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $healthy
            $quiet.restartCount | Should -Be 0
            $quiet.reasons.Count | Should -Be 0
        }

        It 'Classifies VM stalls, guest saturation and worker-only gaps' {
            $workerGaps = @(Get-OpenPathFirstVisitWorkerGaps -OpenPathLines @(
                    '2026-10-08 10:00:00 [INFO] [RuntimeDependency.Worker.ps1] [PID:2] Runtime dependency worker detected 5 queue file(s) queueFileAgeMs=5',
                    '2026-10-08 10:00:10 [INFO] [RuntimeDependency.Worker.ps1] [PID:2] Runtime dependency worker applied queue batch: cycles=13 ms=10036 exitCode=0'
                ))
            $workerGaps.Count | Should -Be 1
            $workerGaps[0].gapMs | Should -Be 10000
            $gapStart = [long]$workerGaps[0].startMs

            # A sampler gap covering the worker gap is a whole-VM stall.
            $samplerGaps = @(Get-OpenPathFirstVisitSamplerGaps -Samples @(
                    [pscustomobject]@{ t = $gapStart - 500 },
                    [pscustomobject]@{ t = $gapStart + 5000 }
                ))
            $samplerGaps.Count | Should -Be 1
            $samplerGaps[0].gapMs | Should -Be 5500
            $vmStall = Get-OpenPathFirstVisitStallClassification -LogGaps $workerGaps -SamplerGaps $samplerGaps -SaturationWindows @() -HostPressure @()
            $vmStall.gaps[0].classification | Should -Be 'vm-stall'
            $vmStall.vmStall | Should -BeTrue

            # CPU pinned through the worker gap is guest saturation with culprits.
            $saturation = @(Get-OpenPathFirstVisitCpuSaturation -Samples @(
                    [pscustomobject]@{ t = $gapStart - 500 },
                    [pscustomobject]@{ t = $gapStart + 1000; systemCpu = 99; processes = [pscustomobject]@{ firefox = 80 } },
                    [pscustomobject]@{ t = $gapStart + 4000; systemCpu = 97; processes = [pscustomobject]@{ firefox = 75 } }
                ))
            $saturation.Count | Should -Be 1
            $saturation[0].processes | Should -Contain 'firefox'
            $saturated = Get-OpenPathFirstVisitStallClassification -LogGaps $workerGaps -SamplerGaps @() -SaturationWindows $saturation -HostPressure @()
            $saturated.gaps[0].classification | Should -Be 'guest-saturated'
            $saturated.gaps[0].culprits | Should -Contain 'firefox'

            # Sampler alive, CPU normal: only the worker paused.
            $onlyWorker = Get-OpenPathFirstVisitStallClassification -LogGaps $workerGaps -SamplerGaps @() -SaturationWindows @() -HostPressure @([pscustomobject]@{ t = $gapStart + 2000; cpuSome = 1.2; ioSome = 0.3; qemuCpu = 350 })
            $onlyWorker.gaps[0].classification | Should -Be 'worker-only'
            $onlyWorker.classification | Should -Be 'worker-only'
            $onlyWorker.gaps[0].hostPressure | Should -Match 'host cpu=1.2'

            # A tick written right after the CPU census marks sampler self-busy,
            # not a VM pause.
            @(Get-OpenPathFirstVisitSamplerGaps -Samples @([pscustomobject]@{ t = 1000 }, [pscustomobject]@{ t = 5000; cpuSample = $true })).Count | Should -Be 0
        }

        It 'Parses the sampler timeline cheaply and classifies sampler-only gaps' {
            $lines = @(
                '{"t":1000,"c":1}',
                '{"t":1100,"c":2}',
                '{"t":5200,"c":3}',
                '{"t":5300,"c":4,"cpuSample":true,"systemCpu":10}',
                '{"t":5400,"c":5}'
            )
            ((Get-OpenPathFirstVisitSamplerTickValues -Lines $lines) -join ',') | Should -Be '1000,1100,5200,5400'
            $gaps = @(Get-OpenPathFirstVisitSamplerGapsFromTicks -Ticks @(1000, 1100, 5200, 5400))
            $gaps.Count | Should -Be 1
            $gaps[0].gapMs | Should -Be 4100

            # A sampler gap with no worker gap is still a classified whole-VM
            # pause (the first Phase 7 runs only classified log gaps).
            $classification = Get-OpenPathFirstVisitStallClassification -LogGaps @() -SamplerGaps $gaps -SaturationWindows @() -HostPressure @()
            $classification.vmStall | Should -BeTrue
            $classification.gaps[0].source | Should -Be 'sampler'
            $classification.gaps[0].classification | Should -Be 'vm-stall'
        }

        It 'Never turns missing sampler data into a vm-stall (Phase 8g G2)' {
            $workerGaps = @(Get-OpenPathFirstVisitWorkerGaps -OpenPathLines @(
                    '2026-10-08 10:00:00 [INFO] [RuntimeDependency.Worker.ps1] [PID:2] Runtime dependency worker detected 5 queue file(s) queueFileAgeMs=5',
                    '2026-10-08 10:00:10 [INFO] [RuntimeDependency.Worker.ps1] [PID:2] Runtime dependency worker applied queue batch: cycles=13 ms=10036 exitCode=0'
                ))

            # The Phase 8f artifacts carried samplerGaps=[null] with
            # sampleCount=0 and the classifier wrote a fake 0-0 vm-stall gap.
            $missing = Get-OpenPathFirstVisitStallClassification -LogGaps $workerGaps -SamplerGaps @($null) -SaturationWindows @($null) -HostPressure @($null) -SamplerSampleCount 0
            $missing.gaps.Count | Should -Be 1
            $missing.gaps[0].classification | Should -Be 'unknown'
            $missing.vmStall | Should -BeFalse
            $missing.classification | Should -Be 'unknown'
            $missing.samplerAvailable | Should -BeFalse

            $empty = Get-OpenPathFirstVisitStallClassification -LogGaps @() -SamplerGaps @($null) -SaturationWindows @() -HostPressure @() -SamplerSampleCount 0
            $empty.gaps.Count | Should -Be 0
            $empty.classification | Should -Be 'none'

            # With samples present the same worker gap is worker-only, never a
            # zero-length vm-stall.
            $sampled = Get-OpenPathFirstVisitStallClassification -LogGaps $workerGaps -SamplerGaps @($null) -SaturationWindows @() -HostPressure @() -SamplerSampleCount 500
            $sampled.gaps[0].classification | Should -Be 'worker-only'
            $sampled.samplerAvailable | Should -BeTrue
        }

        It 'Wires the sampler self-kill fix and the host pressure fields (Phase 8g G2)' {
            $guestPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1'
            $guest = Get-Content -LiteralPath $guestPath -Raw
            # The stop step used to match its own command line ('-Step
            # stall-sampler-stop') and kill itself before writing the result.
            $guest | Should -Match 'stall-sampler\[\.\]ps1'
            $guest | Should -Match '\$_\.ProcessId -ne \$PID'
            $guest | Should -Match 'samplerGaps\s*=\s*@\(\)'
            $guest | Should -Match 'samplerAvailable'

            $pressureScript = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\pressure-sampler.sh') -Raw
            # Phase 8g: the sampler wrote its samples to stdout, so the output
            # file stayed empty even while the service ran.
            $pressureScript | Should -Match '>> "\$out"'
            $pressureScript | Should -Match 'memAvailableMb'
            $pressureScript | Should -Match 'swapFreeMb'
            $pressureScript | Should -Match 'qemuRssMb'

            $controllerPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxFirstVisit.ps1'
            $controller = Get-Content -LiteralPath $controllerPath -Raw
            $controller | Should -Match 'mkdir -p'
            $controller | Should -Match 'pressureStarted'
            $controller | Should -Match 'pressureSamples'
            $controller | Should -Match 'SamplerSampleCount'
        }

        It 'Normalizes the persisted scene start back to invariant ISO (Phase 7 L3)' {
            (ConvertTo-OpenPathFirstVisitSceneStartedIso -Value '2026-10-07T13:14:47.1234567Z') | Should -Be '2026-10-07T13:14:47.1234567Z'
            (ConvertTo-OpenPathFirstVisitSceneStartedIso -Value $null) | Should -Be ''
        }

        It 'Reports the canary reasons instead of no-verdict in the metrics (Phase 7 L3)' {
            $plan = [pscustomobject]@{
                anchors             = [pscustomobject]@{ a1 = [pscustomobject]@{ host = 'anchor1-x.192.168.1.150.sslip.io' } }
                controlDependencies = @()
                neverLearnable      = 'blocked9-x.192.168.1.150.sslip.io'
            }
            $canary = [pscustomobject]@{ status = 'CANARY-RED'; reasons = @('holds-not-ready:2') }
            $metrics = Get-OpenPathFirstVisitMetrics -Plan $plan -Scenario 'first-visit-site' -Report $null -DiagnosticLines @() -StartupProfiles @() -FixtureState $null -Verdict $null -Canary $canary
            $metrics.verdict | Should -Be 'CANARY-RED'
            $metrics.reasons | Should -Contain 'holds-not-ready:2'
        }

        It 'Accepts update-contention and on-before-install dispatch inputs' {            $config = [pscustomobject]@{ hostAddress = '192.168.1.150' }
            function New-Phase7FirstVisitPayload {
                param([hashtable]$FirstVisit)
                return [pscustomobject]@{ firstVisit = [pscustomobject]$FirstVisit }
            }
            $contention = Get-OpenPathFirstVisitSettings -Payload (New-Phase7FirstVisitPayload @{ scenario = 'first-visit-update-contention' }) -Config $config
            $contention.UpdateContention | Should -BeTrue
            $contention.SiteMode | Should -BeFalse
            $before = Get-OpenPathFirstVisitSettings -Payload (New-Phase7FirstVisitPayload @{ scenario = 'first-visit-class-boot'; smartAppControl = 'on-before-install' }) -Config $config
            $before.SmartAppControl | Should -Be 'on-before-install'
            { Get-OpenPathFirstVisitSettings -Payload (New-Phase7FirstVisitPayload @{ scenario = 'first-visit-settled'; smartAppControl = 'on-before-install' }) -Config $config } | Should -Throw '*requires-class-boot*'
            { Get-OpenPathFirstVisitSettings -Payload (New-Phase7FirstVisitPayload @{ scenario = 'first-visit-class-boot'; smartAppControl = 'maybe' }) -Config $config } | Should -Throw '*smart-app-control-invalid*'
        }

        It 'Binds on-before-install through the suite runner parameter set' {
            $runnerPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\run-windows-first-visit-suite.ps1'
            $runner = Get-Command -Name $runnerPath
            $validateSet = @($runner.Parameters['SmartAppControl'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] })
            $validateSet.Count | Should -BeGreaterThan 0
            $validateSet[0].ValidValues | Should -Contain 'on-before-install'
        }

        It 'Schedules update-contention in the auto-run and the nightly' {
            $planRun = Get-OpenPathFirstVisitScenarioPlan -EventName 'workflow_run'
            $planRun.scenarios | Should -Match 'update-contention'
            $planNight = Get-OpenPathFirstVisitScenarioPlan -EventName 'schedule'
            $planNight.scenarios | Should -Match 'update-contention'
            $planDispatch = Get-OpenPathFirstVisitScenarioPlan -EventName 'workflow_dispatch' -RequestedScenarios 'update-contention' -RequestedRepetitions '2'
            $planDispatch.scenarios | Should -Be 'update-contention'
            $planDispatch.repetitions | Should -Be 2
        }

        It 'Marks a failed retention as INFRA vm-stall when a whole-VM stall covers it' {
            $canary = [pscustomobject]@{
                scenario = 'first-visit-site'; source = 'canary'; canary = $true
                canaryStatus = 'CANARY-RED'; canaryReasons = @('holds-not-ready:2')
                siteNavigated = $true; infraVmStall = $true; reportPresent = $false
                productReasons = @(); evidenceIncomplete = $false
                verdict = [pscustomobject]@{ status = 'canary-red'; reasons = @('holds-not-ready:2') }
            }
            $outcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile $canary -Metrics $null -Scenario 'first-visit-site'
            $outcome.category | Should -Be 'INFRA'
            $outcome.error | Should -Be 'vm-stall'

            # A canary failure without the stall flag stays CANARY-RED.
            $canary.infraVmStall = $false
            (Get-OpenPathFirstVisitSceneOutcome -VerdictFile $canary -Metrics $null -Scenario 'first-visit-site').category | Should -Be 'CANARY-RED'

            # A settled/contention product failure with the same flag is INFRA too.
            $settled = [pscustomobject]@{
                scenario = 'first-visit-update-contention'; reportPresent = $true; productReasons = @('wave-missing')
                evidenceIncomplete = $false; infraVmStall = $true
                verdict = [pscustomobject]@{ status = 'failed'; reasons = @('wave1-missing') }
            }
            $settledOutcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile $settled -Metrics ([pscustomobject]@{ verdict = 'failed'; reasons = @('wave1-missing'); warmup = [pscustomobject]@{ productReasons = @() } }) -Scenario 'first-visit-update-contention'
            $settledOutcome.category | Should -Be 'INFRA'
            $settledOutcome.error | Should -Match '^vm-stall'
        }

        It 'Wires the Phase 7 scenario, samplers and SAC-before-install into the lane sources' {
            $controllerPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxFirstVisit.ps1'
            $controller = Get-Content -LiteralPath $controllerPath -Raw
            $controller | Should -Match 'first-visit-update-contention'
            $controller | Should -Match "-Step 'update-trigger'"
            $controller | Should -Match '-Step ''stall-sampler-start'''
            $controller | Should -Match '-Step ''stall-sampler-stop'''
            $controller | Should -Match '-Step ''host-compile-state'''
            $controller | Should -Match '-Step ''host-recompile'''
            $controller | Should -Match 'on-before-install'
            $controller | Should -Match 'Get-OpenPathFirstVisitUpdateContention'
            # Phase 8f F5: the restart invariant reasons join productReasons so
            # the scene files as PRODUCT red even when the waves pass, and the
            # analysis runs on the full post-visit openpath.log copy, never the
            # 60-line collect tail (run 38921473331 was analysis-blind).
            $controller | Should -Match 'acrylic-restart-'
            $controller | Should -Match 'restart invariants'
            $controller | Should -Match '\$contentionLines'
            $controller | Should -Match "Join-Path \`$evidenceDir 'openpath\.log'"
            $controller | Should -Match 'Get-OpenPathFirstVisitUpdateContention -OpenPathLines \$contentionLines'
            # Phase 8f follow-up: the fixture state is cleared per scene so a
            # reload from an earlier scene is never counted again.
            $controller | Should -Match 'rm -rf .{0,6}staging/state'
            $controller | Should -Match 'mkdir -p .{0,6}staging/state'
            $controller | Should -Match 'Get-OpenPathFirstVisitStallClassification'
            $controller | Should -Match 'infraVmStall'

            $guestPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1'
            $guest = Get-Content -LiteralPath $guestPath -Raw
            $guest | Should -Match "'update-trigger' \{"
            $guest | Should -Match "'stall-sampler-start' \{"
            $guest | Should -Match "'stall-sampler-stop' \{"
            $guest | Should -Match "'host-compile-state' \{"
            $guest | Should -Match "'host-recompile' \{"
            $guest | Should -Match 'Invoke-OpenPathFirefoxNativeHostCompiledEnsure'
            $guest | Should -Match 'schtasks\.exe'
            $guest | Should -Match 'pressure'
            # Phase 7 L1 fix: the contention visit pre-launches about:blank and
            # the trigger waits for the update to be in course before navigating.
            $guest | Should -Match 'in-session-contention'
            $guest | Should -Match 'Visit -Url .about:blank.'
            $guest | Should -Match 'inCourse'
            $guest | Should -Match "Tag 'visit-anchor'"

            $workflow = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\.github\workflows\windows-first-visit-lab.yml') -Raw
            $workflow | Should -Match 'update-contention'
            $workflow | Should -Match 'on-before-install'

            Test-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\pressure-sampler.sh') | Should -BeTrue
        }
    }

    Context 'Host recompilation measurement (Phase 8b)' {
        BeforeAll {
            $script:Guest8bPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1'
            $script:Guest8bText = Get-Content -LiteralPath (Resolve-Path $script:Guest8bPath).Path -Raw
        }

        It 'Imports the module that defines the ensure in the direct probe' {
            # The Phase 7/8 probe bootstrapped `-DependentModules Browser`, which
            # never exports Invoke-OpenPathFirefoxNativeHostCompiledEnsure; the
            # emitted script failed with "term not recognized" and recorded an
            # empty ensure. The probe must import the defining module directly.
            $probeStart = $script:Guest8bText.IndexOf('function Invoke-NativeHostCompileEnsureProbe')
            $probeBody = $script:Guest8bText.Substring($probeStart, 4000)
            $probeBody | Should -Match "Import-Module 'C:\\OpenPath\\lib\\Browser\.FirefoxNativeHost\.psm1' -Force"
            $probeBody | Should -Match "Import-Module 'C:\\OpenPath\\lib\\Common\.psm1' -Force -Global"
            $probeBody | Should -Match 'Invoke-OpenPathFirefoxNativeHostCompiledEnsure -Config \$config'
            $probeBody | Should -Not -Match 'DependentModules'
        }

        It 'Stops the running host and verifies the deletion before recompiling' {
            $stepStart = $script:Guest8bText.IndexOf("'host-recompile' {")
            $stepBody = $script:Guest8bText.Substring($stepStart, 12000)
            # The executable is held by a running messaging host: stop it first,
            # then delete with retries and a rename fallback.
            $stepBody | Should -Match "Get-Process -Name 'OpenPath-NativeHost'"
            $stepBody | Should -Match 'Stop-Process -Id \$hostProcess\.Id -Force'
            $stepBody | Should -Match 'Move-Item -LiteralPath \$path -Destination \$retiredPath -Force'
            $stopIndex = $stepBody.IndexOf("Get-Process -Name 'OpenPath-NativeHost'")
            $deleteIndex = $stepBody.IndexOf('Remove-Item -LiteralPath $path -Force -ErrorAction Stop')
            ($stopIndex -ge 0 -and $deleteIndex -gt $stopIndex) | Should -BeTrue
            $stepBody | Should -Match '\$recompile\.deleted\[\$entry\.name\] = \$removed'
        }

        It 'Records the second ensure (backoff) and the SAC control at the recompilation moment' {
            $stepStart = $script:Guest8bText.IndexOf("'host-recompile' {")
            $stepBody = $script:Guest8bText.Substring($stepStart, 12000)
            $stepBody | Should -Match 'ensureBackoff'
            $stepBody | Should -Match 'backoffActive = \$backoffProbe\.backoffActive'
            $stepBody | Should -Match '\$recompile\.sacControl = Invoke-FirstVisitSacControlProbe'
            # The helper is defined once and shared with the sac-control step.
            ([regex]::Matches($script:Guest8bText, 'function Invoke-FirstVisitSacControlProbe \{')).Count | Should -Be 1
            ([regex]::Matches($script:Guest8bText, 'Invoke-FirstVisitSacControlProbe')).Count | Should -BeGreaterOrEqual 2
            $sacStepStart = $script:Guest8bText.IndexOf("'sac-control' {")
            $sacStepBody = $script:Guest8bText.Substring($sacStepStart, 2200)
            $sacStepBody | Should -Match '\$control = Invoke-FirstVisitSacControlProbe'
        }
    }

    Context 'SAC pre-install re-sampling (Phase 8b)' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitWarmup.psm1') -Force
        }

        It 'Re-samples the pre-install assessment until the control proves enforcement' {
            $state = [pscustomobject]@{ deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 2 } }
            $permissive = [pscustomobject]@{
                plain = [pscustomobject]@{ started = $true; exitCode = 7 }
                motw  = [pscustomobject]@{ started = $true; exitCode = 7 }
            }
            $blocked = [pscustomobject]@{
                plain = [pscustomobject]@{ started = $true; exitCode = 7 }
                motw  = [pscustomobject]@{ started = $false; nativeError = 1260; error = 'blocked by policy' }
            }
            $calls = New-Object System.Collections.ArrayList
            $sleeps = New-Object System.Collections.ArrayList
            $sequence = @($permissive, $permissive, $blocked)
            $assess = {
                param($attempt)
                $null = $calls.Add([int]$attempt)
                [pscustomobject]@{ label = "preinstall-r$attempt"; state = $state; control = $sequence[[Math]::Min($attempt, 3) - 1] }
            }.GetNewClosure()
            $delay = { param($seconds) $null = $sleeps.Add([int]$seconds) }.GetNewClosure()

            $result = Invoke-OpenPathFirstVisitSacAssessmentUntilApplied -Assess $assess -MaxAttempts 3 -DelaySeconds 7 -Delay $delay
            $result.applied | Should -BeTrue
            $result.attempts | Should -Be 3
            (@($calls) -join ',') | Should -Be '1,2,3'
            (@($sleeps) -join ',') | Should -Be '7,7'

            # A machine that never proves enforcement still fails, bounded.
            $never = { param($attempt) [pscustomobject]@{ state = $state; control = $permissive } }.GetNewClosure()
            $failed = Invoke-OpenPathFirstVisitSacAssessmentUntilApplied -Assess $never -MaxAttempts 2 -DelaySeconds 5 -Delay { param($seconds) }
            $failed.applied | Should -BeFalse
            $failed.attempts | Should -Be 2

            # An unenforced UMCI state never counts, blocked control or not.
            $noUmci = [pscustomobject]@{ deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 0 } }
            $unenforced = { param($attempt) [pscustomobject]@{ state = $noUmci; control = $blocked } }.GetNewClosure()
            (Invoke-OpenPathFirstVisitSacAssessmentUntilApplied -Assess $unenforced -MaxAttempts 1 -DelaySeconds 1 -Delay { param($seconds) }).applied | Should -BeFalse
        }

        It 'Wires the pre-install gate through the bounded re-sampling' {
            $controllerPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxFirstVisit.ps1'
            $controllerText = Get-Content -LiteralPath (Resolve-Path $controllerPath).Path -Raw
            $controllerText | Should -Match 'Invoke-OpenPathFirstVisitSacAssessmentUntilApplied'
            # The re-sampled gate still requires the positive control and reports the attempts.
            $controllerText | Should -Match 'Get-OpenPathFirstVisitSacDecision'
            $controllerText | Should -Match 'attempts=\$\(\$sacPreInstallCycle\.attempts\)'
            $controllerText | Should -Match 'preinstall-r\$attempt'
        }
    }

    Context 'MOZ collector survives the regex automatic variable (Phase 6.1 fix)' -Tag 'Phase61' {
        BeforeAll {
            $harnessPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1'
            $tokens = $null
            $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($harnessPath, [ref]$tokens, [ref]$parseErrors)
            foreach ($name in @('Get-BoundedMozMatches', 'Get-FileTailSafe')) {
                $definition = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $name }, $true) | Select-Object -First 1
                if (-not $definition) { throw "first-visit-harness-function-missing: $name" }
                . ([scriptblock]::Create($definition.Extent.Text))
            }
            $script:mozFixtureDir = Join-Path ([IO.Path]::GetTempPath()) ('openpath-moz-fixture-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:mozFixtureDir -Force | Out-Null
            $logPath = Join-Path $script:mozFixtureDir 'hostresolver.log.0'
            [IO.File]::WriteAllLines($logPath, @(
                    '2026-10-07 08:00:00.000000 UTC - [1:1]: D/nsHostResolver DNS lookup for a.example.invalid',
                    '2026-10-07 08:00:01.000000 UTC - [1:1]: D/nsHostResolver DNS lookup for b.example.invalid'
                ))
        }
        AfterAll {
            Remove-Item -LiteralPath $script:mozFixtureDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        It 'Keeps the match list type intact while -match owns $Matches' {
            # The -match operator writes the automatic $Matches variable; a
            # local list named $matches is silently replaced by a hashtable and
            # .Add() then fails (the smoke run 37582014698 collect crash).
            $result = Get-BoundedMozMatches -Directories @($script:mozFixtureDir) -Pattern 'nsHostResolver' -FileFilter '*'
            @($result.lines).Count | Should -Be 2
            $result.fileNames | Should -Contain 'hostresolver.log.0'
        }
    }

    Context 'Host recovery (Phase 8d D1)' -Tag 'Phase8d' {
        BeforeAll {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitHostRecovery.psm1') -Force
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitOutcome.psm1') -Force
            function New-HostRecoveryPayload {
                param([hashtable]$FirstVisit)
                return [pscustomobject]@{ firstVisit = [pscustomobject]$FirstVisit }
            }
            $script:laneGuestSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1') -Raw
            $script:laneControllerSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxFirstVisit.ps1') -Raw
        }

        It 'Classifies the recovered scene as HOST-RECOVERY-PASS' {
            $trigger = [pscustomobject]@{
                manifestAfter          = 'exe'
                recoveredBeforeTrigger = $false
                recoveryMs             = 42000
                ensureLine             = 'OpenPath update stage=native-host ms=88 lock=released'
                extensionRecovery      = [pscustomobject]@{ attempted = $true; hostConnectedWithoutRestart = $true; timeToHostConnectMs = 5200; firefoxRestarted = $false }
            }
            $probe = [pscustomobject]@{ pingResponded = $true; deniedPowershell = $true; events8004Measured = $true }
            $analysis = Get-OpenPathFirstVisitHostRecovery -TriggerEvidence $trigger -StudentProbe $probe
            $analysis.verdict | Should -Be 'HOST-RECOVERY-PASS'
            @($analysis.reasons).Count | Should -Be 0
            $analysis.recoveryMs | Should -Be 42000
            $analysis.extensionRecovery.hostConnectedWithoutRestart | Should -BeTrue
        }

        It 'Classifies the pre-D1 manifest (still cmd) as HOST-RECOVERY-RED' {
            # The control: the ensure recompiles but the messaging manifest
            # keeps pointing at the cmd fallback (6f4c1c58 behaviour).
            $trigger = [pscustomobject]@{
                manifestAfter          = 'cmd'
                recoveredBeforeTrigger = $false
                recoveryMs             = -1
                ensureLine             = 'OpenPath update stage=native-host ms=88 lock=released'
            }
            $probe = [pscustomobject]@{ pingResponded = $true; deniedPowershell = $true; events8004Measured = $true }
            $analysis = Get-OpenPathFirstVisitHostRecovery -TriggerEvidence $trigger -StudentProbe $probe
            $analysis.verdict | Should -Be 'HOST-RECOVERY-RED'
            $analysis.reasons | Should -Contain 'manifest-not-recovered'

            $overBudget = Get-OpenPathFirstVisitHostRecovery -TriggerEvidence ([pscustomobject]@{ manifestAfter = 'exe'; recoveryMs = 400000; ensureLine = 'x' }) -StudentProbe $probe
            $overBudget.verdict | Should -Be 'HOST-RECOVERY-RED'
            $overBudget.reasons | Should -Contain 'recovery-over-budget:400000'

            $missingProbe = Get-OpenPathFirstVisitHostRecovery -TriggerEvidence ([pscustomobject]@{ manifestAfter = 'exe'; recoveryMs = 1000; ensureLine = 'x' }) -StudentProbe $null
            $missingProbe.verdict | Should -Be 'HOST-RECOVERY-RED'
            $missingProbe.reasons | Should -Contain 'student-probe-missing'

            # A manifest recovered before the explicit trigger is accepted when
            # the ensure stage line was observed.
            $preRecovered = Get-OpenPathFirstVisitHostRecovery -TriggerEvidence ([pscustomobject]@{ manifestAfter = 'exe'; recoveredBeforeTrigger = $true; recoveryMs = -1; ensureLine = 'x' }) -StudentProbe $probe
            $preRecovered.verdict | Should -Be 'HOST-RECOVERY-PASS'
        }

        It 'Maps the scene status into PASS / PRODUCT / INFRA' {
            $pass = Get-OpenPathFirstVisitSceneOutcome -VerdictFile ([pscustomobject]@{
                    scenario = 'first-visit-host-recovery'; hostRecoveryStatus = 'HOST-RECOVERY-PASS'
                    verdict = [pscustomobject]@{ status = 'passed'; reasons = @() }; reportPresent = $false
                    productReasons = @(); evidenceIncomplete = $false; hostRecoveryReasons = @()
                }) -Scenario 'first-visit-host-recovery'
            $pass.category | Should -Be 'PASS'

            $red = Get-OpenPathFirstVisitSceneOutcome -VerdictFile ([pscustomobject]@{
                    scenario = 'first-visit-host-recovery'; hostRecoveryStatus = 'HOST-RECOVERY-RED'
                    verdict = [pscustomobject]@{ status = 'failed'; reasons = @('manifest-not-recovered') }; reportPresent = $false
                    productReasons = @(); evidenceIncomplete = $false; hostRecoveryReasons = @('manifest-not-recovered')
                }) -Scenario 'first-visit-host-recovery'
            $red.category | Should -Be 'PRODUCT'
            $red.reasons | Should -Contain 'manifest-not-recovered'

            $missing = Get-OpenPathFirstVisitSceneOutcome -VerdictFile ([pscustomobject]@{
                    scenario = 'first-visit-host-recovery'; verdict = [pscustomobject]@{ status = 'failed'; reasons = @() }
                    reportPresent = $false; productReasons = @(); evidenceIncomplete = $false
                }) -Scenario 'first-visit-host-recovery'
            $missing.category | Should -Be 'INFRA'
            $missing.error | Should -Be 'host-recovery-status-missing'
        }

        It 'Exposes the host-recovery settings flag for the dispatch input' {
            $config = [pscustomobject]@{ hostAddress = '192.168.1.150' }
            $settings = Get-OpenPathFirstVisitSettings -Payload (New-HostRecoveryPayload @{ scenario = 'first-visit-host-recovery' }) -Config $config
            $settings.HostRecovery | Should -BeTrue
            $settings.UpdateContention | Should -BeFalse
            (Get-OpenPathFirstVisitSettings -Payload (New-HostRecoveryPayload @{ scenario = 'first-visit-settled' }) -Config $config).HostRecovery | Should -BeFalse
        }

        It 'Wires the scene into the guest harness and the controller' {
            $script:laneGuestSource | Should -Match "'host-recovery-break' \{"
            $script:laneGuestSource | Should -Match "'host-recovery-trigger' \{"
            $script:laneGuestSource | Should -Match 'Get-HostRecoveryManifestLeaf'
            $script:laneGuestSource | Should -Match "OpenPath update stage=native-host '"
            $script:laneGuestSource | Should -Match 'Test-OpenPathNativeHostAsStudent.ps1'
            $script:laneControllerSource | Should -Match "Step 'host-recovery-break'"
            $script:laneControllerSource | Should -Match "Step 'host-recovery-trigger'"
            $script:laneControllerSource | Should -Match 'Get-OpenPathFirstVisitHostRecovery -TriggerEvidence \$hostRecoveryTrigger'
            $script:laneControllerSource | Should -Match "source              = 'host-recovery'"
            $script:laneControllerSource | Should -Match 'hostRecoveryStatus'
        }

        It 'Times the recovery visit from before the navigation and records the connected host (Phase 8e M1)' {
            $script:laneGuestSource | Should -Match '\$visitStartedAt = Get-Date'
            $script:laneGuestSource | Should -Match '\$connectStopwatch = \[System\.Diagnostics\.Stopwatch\]::StartNew\(\)'
            $startIndex = $script:laneGuestSource.IndexOf('$visitStartedAt = Get-Date')
            $stopwatchIndex = $script:laneGuestSource.IndexOf('$connectStopwatch = [System.Diagnostics.Stopwatch]::StartNew()')
            $navIndex = $script:laneGuestSource.IndexOf("Start-InSessionVisit -Url `$anchorUrl -Tag 'recovery-visit'")
            ($startIndex -ge 0) | Should -BeTrue
            ($stopwatchIndex -gt $startIndex) | Should -BeTrue
            ($navIndex -gt $stopwatchIndex) | Should -BeTrue

            # Timestamped detection: only initialization lines stamped at or
            # after the visit start count, and the new pid plus whether that
            # host answered any message are recorded.
            $script:laneGuestSource | Should -Match '\$initPattern = '
            $script:laneGuestSource | Should -Match '\$lineAt -lt \$visitStartedAt'
            $script:laneGuestSource | Should -Match 'extensionRecovery\.hostPid = \$hostPid'
            $script:laneGuestSource | Should -Match 'extensionRecovery\.hostAnsweredMessages = \$hostAnsweredMessages'
            $script:laneGuestSource | Should -Not -Match '\$initCountBefore'
        }

        It 'Decides the SAC scene verdict from two sampled moments (Phase 8e, F0 criteria)' {
            Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitSacScene.psm1') -Force
            # Literal measured shapes: registry value plus the Device Guard
            # umciEnforcementStatus second signal plus the CiTool listing.
            $offRaw = @('Policy:', '    Friendly Name: VerifiedAndReputableDesktop', '    Is Currently Enforced: false')
            $onRaw = @('Policy:', '    Friendly Name: VerifiedAndReputableDesktop', '    Is Currently Enforced: true')
            $stateOffEarly = [pscustomobject]@{ registryValue = 0; deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 0 }; configSmartAppControl = [pscustomobject]@{ result = 'verified' }; at = '2026-10-13T10:00:00Z'; ciTool = [pscustomobject]@{ raw = $offRaw; json = '{}' } }
            $stateOffLate = [pscustomobject]@{ registryValue = 0; deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 0 }; configSmartAppControl = [pscustomobject]@{ result = 'verified' }; at = '2026-10-13T10:07:00Z'; ciTool = [pscustomobject]@{ raw = $offRaw; json = '{}' } }
            $stateOnEarly = [pscustomobject]@{ registryValue = 1; deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 2 }; at = '2026-10-13T10:00:00Z'; ciTool = [pscustomobject]@{ raw = $onRaw; json = '{"policies":[{"name":"VerifiedAndReputable"}]}' } }
            $stateOn = [pscustomobject]@{ registryValue = 1; deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 2 }; at = '2026-10-13T10:07:00Z'; ciTool = [pscustomobject]@{ raw = $onRaw; json = '{"policies":[{"name":"VerifiedAndReputable"}]}' } }
            # The installer turns SAC off but `CiTool -lp` keeps listing the
            # disabled policy until Windows settles: registry 0, umci 0, policy
            # listed with 'Is Currently Enforced: false' (measured on VM 111).
            $controlRan = [pscustomobject]@{ plainSamples = @([pscustomobject]@{ started = $true; exitCode = 7 }); motwSamples = @([pscustomobject]@{ started = $true; exitCode = 7 }) }
            $controlBlocked = [pscustomobject]@{ plainSamples = @([pscustomobject]@{ started = $true; exitCode = 7 }); motwSamples = @([pscustomobject]@{ started = $false; exitCode = $null }) }
            $probe = [pscustomobject]@{ pingResponded = $true; deniedPowershell = $true }
            $recompile = [pscustomobject]@{ buildDiagnosticsJson = [pscustomobject]@{ status = 'Built' } }
            $passedProduct = [pscustomobject]@{ status = 'passed' }

            $passed = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'eval-off' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOffEarly; control = $controlRan },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOffLate; control = $controlRan }
            ) -HostProbe $probe -Recompile $recompile -ProductVerdict $passedProduct
            $passed.status | Should -Be 'SAC-PASS'
            $passed.gapSeconds | Should -Be 420
            $passed.firstUmci | Should -Be 0
            $passed.secondUmci | Should -Be 0

            # Phase 8f F0: the positive control is informational now (it does
            # not discriminate with SAC on), so a blocked MOTW sample no longer
            # fails the verdict.
            $controlInformational = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'eval-off' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOffEarly; control = $controlBlocked },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOffLate; control = $controlBlocked }
            ) -HostProbe $probe -Recompile $recompile -ProductVerdict $passedProduct
            $controlInformational.status | Should -Be 'SAC-PASS'
            $controlInformational.secondMotwRan | Should -BeFalse

            $redValue = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'eval-off' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOffEarly; control = $controlRan },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOn; control = $controlRan }
            ) -HostProbe $probe -Recompile $recompile -ProductVerdict $passedProduct
            $redValue.status | Should -Be 'SAC-RED'
            $redValue.reasons | Should -Contain 'sac-second-value:1'
            $redValue.reasons | Should -Contain 'sac-second-policy-applied'
            $redValue.reasons | Should -Contain 'sac-second-umci:2'

            # The persisted installer record must not disagree: a stale
            # reboot-required record fails the scene even with SAC state off.
            $redConfig = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'eval-off' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = [pscustomobject]@{ registryValue = 0; deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 0 }; configSmartAppControl = [pscustomobject]@{ result = 'reboot-required' }; at = '2026-10-13T10:00:00Z'; ciTool = [pscustomobject]@{ raw = $offRaw; json = '{}' } }; control = $controlRan },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOffLate; control = $controlRan }
            ) -HostProbe $probe -Recompile $recompile -ProductVerdict $passedProduct
            $redConfig.reasons | Should -Contain 'sac-config-result:reboot-required'

            # Both moments must show no applied policy now: a policy still
            # enforced at install end is a real failure (the settled listing
            # variant keeps 'Is Currently Enforced: false').
            $redFirstPolicy = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'on-off' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOnEarly; control = $controlRan },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOffLate; control = $controlRan }
            ) -HostProbe $probe -Recompile $recompile -ProductVerdict $passedProduct
            $redFirstPolicy.reasons | Should -Contain 'sac-first-policy-applied'
            $redFirstPolicy.reasons | Should -Contain 'sac-first-value:1'
            $redFirstPolicy.reasons | Should -Contain 'sac-first-umci:2'

            $redEarly = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'eval-off' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOffEarly; control = $controlRan },
                [pscustomobject]@{ label = 'post-visit'; state = [pscustomobject]@{ registryValue = 0; deviceGuard = [pscustomobject]@{ umciEnforcementStatus = 0 }; at = '2026-10-13T10:02:00Z'; ciTool = [pscustomobject]@{ raw = @('none'); json = '{}' } }; control = $controlRan }
            ) -HostProbe $probe -Recompile $recompile -ProductVerdict $passedProduct
            $redEarly.reasons | Should -Contain 'sac-second-sample-too-early:120s'

            # on-keep: SAC stays enforced (policy applied and umci=2 at both
            # moments); the watchdog code and the durable installer warning are
            # required, the control stays informational.
            $keepPass = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'on-keep' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOnEarly; control = $controlBlocked },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOn; control = $controlRan }
            ) -Watchdog ([pscustomobject]@{ reasonCodes = @('smart_app_control_enforced'); installWarningSeen = $true })
            $keepPass.status | Should -Be 'SAC-PASS'

            $keepRed = Get-OpenPathFirstVisitSacSceneVerdict -Kind 'on-keep' -Samples @(
                [pscustomobject]@{ label = 'install-end'; state = $stateOnEarly; control = $controlBlocked },
                [pscustomobject]@{ label = 'post-visit'; state = $stateOffLate; control = $controlRan }
            ) -Watchdog ([pscustomobject]@{ reasonCodes = @(); installWarningSeen = $false })
            $keepRed.status | Should -Be 'SAC-RED'
            $keepRed.reasons | Should -Contain 'sac-second-value:0'
            $keepRed.reasons | Should -Contain 'sac-second-policy-missing'
            $keepRed.reasons | Should -Contain 'sac-second-umci:0'
            $keepRed.reasons | Should -Contain 'sac-watchdog-code-missing'
            $keepRed.reasons | Should -Contain 'sac-install-warning-missing'
        }

        It 'Shares one CiTool listing parser between the product and the harness (Phase 8f F0)' {
            $sacSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitSacScene.psm1') -Raw
            $installerSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\lib\install\Installer.SmartAppControl.ps1') -Raw
            # The harness dot-sources the product file and delegates: no second
            # block-splitting implementation to drift (the 8e defect).
            $sacSource | Should -Match 'Installer\.SmartAppControl\.ps1'
            $sacSource | Should -Match 'Test-OpenPathSmartAppControlPolicyApplied -ListOutput'
            $sacSource | Should -Not -Match "regex\]::Split"
            $installerSource | Should -Match 'function Test-OpenPathSmartAppControlPolicyApplied'
            $installerSource | Should -Match 'Is Currently Enforced:\\s\*true'
        }

        It 'Wires the SAC scenes into the suite, controller, harness and outcome (Phase 8e)' {
            $script:laneGuestSource | Should -Match "'sac-watchdog' \{"
            $script:laneGuestSource | Should -Match 'DisableSmartAppControlInstall'
            # Phase 8f F0: the sac-state step carries the persisted decision so
            # config.json.smartAppControl.result is scene evidence.
            $script:laneGuestSource | Should -Match 'configSmartAppControl'
            $script:laneControllerSource | Should -Match '\$sacSceneKind'
            $script:laneControllerSource | Should -Match '-DisableSmartAppControlInstall'
            # Windows PowerShell 5.1 rejects the `-Name:$true` form for -File
            # children; the controller must emit the bare switch token.
            $script:laneControllerSource | Should -Not -Match 'DisableSmartAppControlInstall:\$true'
            $script:laneControllerSource | Should -Match '-Step ''sac-watchdog'''
            $script:laneControllerSource | Should -Match 'Get-OpenPathFirstVisitSacSceneVerdict'
            $script:laneControllerSource | Should -Match "sacScene            = if"
            $script:laneControllerSource | Should -Match 'sacStatus'
            $outcomeSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\FirstVisitOutcome.psm1') -Raw
            $outcomeSource | Should -Match "first-visit-sac-"
            $outcomeSource | Should -Match 'sac-status-missing'
            $suiteSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\run-windows-first-visit-suite.ps1') -Raw
            $suiteSource | Should -Match 'sac-eval-off'
            $workflowSource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\.github\workflows\windows-first-visit-lab.yml') -Raw
            $workflowSource | Should -Match 'sac-eval-off'
        }

        It 'Builds metrics for a synthetic host-recovery verdict without page waves' {
            # The lab run 38355030489 crashed after writing the PASS verdict:
            # Get-OpenPathFirstVisitMetrics read $Verdict.waves (and timesMs /
            # reloads) directly, which strict mode rejects for the host-recovery
            # verdict shape.
            $metrics = Get-OpenPathFirstVisitMetrics `
                -Plan ([pscustomobject]@{ anchors = [pscustomobject]@{}; controlDependencies = @(); neverLearnable = '' }) `
                -Scenario 'first-visit-host-recovery' `
                -Report $null `
                -DiagnosticLines @() `
                -StartupProfiles @() `
                -FixtureState $null `
                -Verdict ([pscustomobject]@{ status = 'passed'; reasons = @() })

            $metrics.verdict | Should -Be 'passed'
            $metrics.waves | Should -BeNullOrEmpty
            $metrics.waveTimesMs | Should -BeNullOrEmpty
            $metrics.reloads | Should -Be -1
            $metrics.repairReloads | Should -Be -1
        }
    }

    Context 'Firefox XPI local install in the lab' {
        It 'Pins the explicit fixture override in config.json so the lab keeps exercising the managed API fetch path' {
            $guestPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\first-visit\Invoke-OpenPathFirstVisitGuest.ps1'
            $guest = Get-Content -LiteralPath $guestPath -Raw
            $guest | Should -Match 'firefoxExtensionId'
            $guest | Should -Match 'firefoxExtensionInstallUrl'
            $guest | Should -Match '\$fixture/api/extensions/firefox/openpath\.xpi'
            $guest | Should -Match 'config\.firefoxExtensionInstallUrl'

            $docsPath = Join-Path $PSScriptRoot '..\..\docs\windows-first-visit-lab.md'
            $docs = Get-Content -LiteralPath $docsPath -Raw
            $docs | Should -Match 'firefoxExtensionInstallUrl'
        }
    }

    Context 'DNS engine of a scene' {
        BeforeAll {
            $script:ciRoot = Join-Path $PSScriptRoot '..\..\tests\e2e\ci'
            Import-Module (Join-Path $script:ciRoot 'first-visit\FirstVisitUpdateContention.psm1') -Force
            Import-Module (Join-Path $script:ciRoot 'first-visit\FirstVisitOutcome.psm1') -Force
            Import-Module (Join-Path $script:ciRoot 'first-visit\FirstVisitWarmup.psm1') -Force

            function Get-GuestFunctionScript {
                # the named functions of the guest harness, without running a step
                param([string[]]$Name)

                $path = (Resolve-Path (Join-Path $script:ciRoot 'first-visit\Invoke-OpenPathFirstVisitGuest.ps1')).Path
                $tokens = $null
                $errors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
                $text = foreach ($wanted in $Name) {
                    $definition = $ast.Find({ param($node)
                            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $wanted
                        }, $true)
                    if (-not $definition) { throw "guest function missing: $wanted" }
                    $definition.Extent.Text
                }
                return [scriptblock]::Create($text -join "`n")
            }

            function Get-LogMs {
                param([string]$Time)
                return [datetimeoffset]::Parse("2026-10-16T${Time}Z", [System.Globalization.CultureInfo]::InvariantCulture).ToUnixTimeMilliseconds()
            }
            function New-AgentLine {
                param([string]$Time, [int]$ProcessId, [string]$Message = 'openpathd 0.1.0 listening on 127.0.0.1:53')
                return "2026-10-16 $Time [INFO] [openpathd] [PID:$ProcessId] $Message"
            }
            function New-UpdateLine {
                param([string]$Time, [string]$Message)
                return "2026-10-16 $Time [INFO] [Update.Runtime.psm1] [PID:1] $Message"
            }
            function New-ReadyLine {
                param([string]$Time)
                return ('stage=extension-diagnostic {"kind":"hold-outcome","outcome":"ready","ts":' + (Get-LogMs $Time) + '}')
            }
            function New-SceneLog {
                # booted at 10:00:00, openpathd up, one update cycle
                param([string[]]$During = @(), [string[]]$After = @())
                return @(
                    (New-UpdateLine '09:00:00' 'OpenPath update completed')
                    (New-AgentLine '10:00:05' 700)
                    (New-UpdateLine '10:01:00' '=== Starting openpath update ===')
                    $During
                    (New-UpdateLine '10:01:30' 'OpenPath update completed')
                    $After
                )
            }
            function Get-SceneInvariants {
                param([string[]]$Log, [string[]]$Diagnostics = @(), [string]$Engine = 'openpathd', [string]$BootAt = '2026-10-16 10:00:00', [int]$ServingPid = 700)
                return Get-OpenPathFirstVisitAcrylicRestartInvariants -OpenPathLines $Log -DiagnosticLines $Diagnostics -Engine $Engine -BootAt $BootAt -ServingPid $ServingPid
            }
            $script:acrylicRestartLines = @(
                '2026-10-16 10:01:10 [INFO] [DNS.Acrylic.Service.ps1] [PID:900] Restarting Acrylic service...',
                '2026-10-16 10:01:11 [INFO] [DNS.Acrylic.Service.ps1] [PID:900] Acrylic service restarted successfully'
            )
            $script:allReady = [pscustomobject]@{ holds = 1; readyCount = 1; readyP95Ms = 500; readyMaxMs = 500; outcomeCounts = [ordered]@{ ready = 1 } }
        }

        It 'Counts no openpathd restart for a process that serves since the boot' {
            $quiet = Get-SceneInvariants -Log (New-SceneLog)

            $quiet.engine | Should -Be 'openpathd'
            $quiet.restartCount | Should -Be 0
            $quiet.unchangedCycles | Should -Be 1
            @($quiet.reasons).Count | Should -Be 0
        }

        It 'Counts a second openpathd process inside an update cycle as a restart' {
            $log = New-SceneLog -During @((New-AgentLine '10:01:09' 700 'openpathd stopped'), (New-AgentLine '10:01:10' 701))

            $result = Get-SceneInvariants -Log $log -ServingPid 701

            $result.restartCount | Should -Be 1
            $result.unchangedCycleRestarts | Should -Be 1
            @($result.reasons) | Should -Be @('openpathd-restart-unchanged')
        }

        It 'Flags an openpathd restart next to a ready event' {
            $log = New-SceneLog -After @((New-AgentLine '10:02:00' 700 'openpathd stopped'), (New-AgentLine '10:02:01' 701))

            $result = Get-SceneInvariants -Log $log -ServingPid 701 -Diagnostics @(New-ReadyLine '10:02:02')

            @($result.reasons) | Should -Be @('openpathd-restart-near-ready')
        }

        It 'Flags openpathd processes that replace each other before the previous start ends' {
            $log = New-SceneLog -After @((New-AgentLine '10:02:00' 701), (New-AgentLine '10:02:01' 702))

            $result = Get-SceneInvariants -Log $log -ServingPid 702

            $result.restartCount | Should -Be 2
            $result.overlapCount | Should -Be 1
            @($result.reasons) | Should -Contain 'openpathd-restart-overlap'
        }

        It 'Counts a serving process the log never named as a restart' {
            (Get-SceneInvariants -Log (New-SceneLog) -ServingPid 999).restartCount | Should -Be 1
        }

        It 'Takes neither the start of an earlier boot nor the idle line of Acrylic for a restart' {
            $log = @(
                (New-AgentLine '09:30:00' 500)
                (New-AgentLine '10:00:04' 650 'DNS engine is Acrylic; openpathd is idle')
            ) + (New-SceneLog)

            (Get-SceneInvariants -Log $log).restartCount | Should -Be 0
        }

        It 'Fails without evidence of the active engine: <Name>' -ForEach @(
            @{ Name = 'no engine'; Engine = ''; Lines = 'scene'; Boot = '2026-10-16 10:00:00' }
            @{ Name = 'an empty log'; Engine = 'openpathd'; Lines = 'none'; Boot = '2026-10-16 10:00:00' }
            @{ Name = 'an empty log on Acrylic'; Engine = 'acrylic'; Lines = 'none'; Boot = '2026-10-16 10:00:00' }
            @{ Name = 'no boot time'; Engine = 'openpathd'; Lines = 'scene'; Boot = '' }
            @{ Name = 'a log that starts after the boot'; Engine = 'openpathd'; Lines = 'cut'; Boot = '2026-10-16 10:00:00' }
            @{ Name = 'only Acrylic lines on openpathd'; Engine = 'openpathd'; Lines = 'acrylic'; Boot = '2026-10-16 10:00:00' }
            @{ Name = 'only openpathd lines of an earlier boot'; Engine = 'openpathd'; Lines = 'stale'; Boot = '2026-10-16 10:00:00' }
        ) {
            $log = switch ($Lines) {
                'scene' { @(New-SceneLog) }
                'none' { @() }
                'cut' { @(New-SceneLog | Select-Object -Skip 1) }
                'acrylic' { @((New-UpdateLine '09:00:00' 'OpenPath update completed')) + $script:acrylicRestartLines }
                'stale' { @((New-UpdateLine '09:00:00' 'OpenPath update completed'), (New-AgentLine '09:30:00' 500)) }
            }

            $result = Get-SceneInvariants -Log $log -Engine $Engine -BootAt $Boot

            @($result.reasons) | Should -Contain 'dns-engine-evidence-missing'
        }

        It 'Ignores the restarts logged for the engine that is not active' {
            $withAcrylic = Get-SceneInvariants -Log (New-SceneLog -During $script:acrylicRestartLines)
            @($withAcrylic.reasons).Count | Should -Be 0

            $staleAgent = New-SceneLog -During @((New-AgentLine '10:01:09' 700 'openpathd stopped'), (New-AgentLine '10:01:10' 701))
            $onAcrylic = Get-SceneInvariants -Log $staleAgent -Engine 'acrylic'
            @($onAcrylic.reasons).Count | Should -Be 0
            $onAcrylic.restartCount | Should -Be 0
        }

        It 'Decides the contention verdict with the restarts of the engine that serves' {
            $log = New-SceneLog -During $script:acrylicRestartLines
            $evidence = @{ engine = 'openpathd'; servingPid = 700; bootAt = '2026-10-16 10:00:00' }
            $diagnostics = @(
                ('stage=extension-diagnostic {"kind":"hold","ts":' + (Get-LogMs '10:01:05') + '}')
            )

            $openpathd = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $log -DiagnosticLines $diagnostics -CanaryMetrics $script:allReady -DnsEngine $evidence
            $openpathd.verdict | Should -Be 'CONTENTION-PASS'
            $openpathd.dnsRestarts.engine | Should -Be 'openpathd'
            $openpathd.dnsRestarts.restartCount | Should -Be 0
            # The old field keeps saying what the log says about Acrylic.
            $openpathd.acrylicRestarts.restartCount | Should -Be 1

            $acrylic = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $log -DiagnosticLines $diagnostics -CanaryMetrics $script:allReady -DnsEngine @{ engine = 'acrylic' }
            $acrylic.verdict | Should -Be 'CONTENTION-RED'
            @($acrylic.reasons) | Should -Contain 'acrylic-restart-unchanged'

            $unknown = Get-OpenPathFirstVisitUpdateContention -OpenPathLines $log -DiagnosticLines $diagnostics -CanaryMetrics $script:allReady
            $unknown.verdict | Should -Be 'CONTENTION-RED'
            @($unknown.reasons) | Should -Contain 'dns-engine-evidence-missing'
        }

        It 'Accepts a scene that <Engine> served from the settle to the end' -ForEach @(
            @{ Engine = 'acrylic' }
            @{ Engine = 'openpathd' }
        ) {
            $evidence = [pscustomobject]@{ engine = $Engine; phase = 'stable'; serving = $true }

            $section = Get-OpenPathFirstVisitDnsEngineSection -Prepared $evidence -Observed $evidence

            $section.engine | Should -Be $Engine
            @($section.reasons).Count | Should -Be 0
        }

        It 'Rejects a scene with <Name>' -ForEach @(
            @{ Name = 'no evidence from the settle'; Prepared = $null; Observed = @{ engine = 'acrylic'; phase = 'stable'; serving = $true }; Reason = 'dns-engine-evidence-missing'; Engine = 'acrylic' }
            @{ Name = 'no evidence after the visit'; Prepared = @{ engine = 'openpathd'; phase = 'stable'; serving = $true }; Observed = $null; Reason = 'dns-engine-evidence-missing'; Engine = 'openpathd' }
            @{ Name = 'a return to Acrylic'; Prepared = @{ engine = 'openpathd'; phase = 'stable'; serving = $true }; Observed = @{ engine = 'acrylic'; phase = 'stable'; serving = $false }; Reason = 'dns-engine-changed-during-scene'; Engine = 'mixed' }
            @{ Name = 'a switch to openpathd'; Prepared = @{ engine = 'acrylic'; phase = 'stable'; serving = $true }; Observed = @{ engine = 'openpathd'; phase = 'stable'; serving = $true }; Reason = 'dns-engine-changed-during-scene'; Engine = 'mixed' }
            @{ Name = 'a switch in progress'; Prepared = @{ engine = 'openpathd'; phase = 'stable'; serving = $true }; Observed = @{ engine = 'openpathd'; phase = 'switching'; serving = $false }; Reason = 'dns-engine-switching'; Engine = 'openpathd' }
            @{ Name = 'a settle that failed'; Prepared = @{ engine = 'acrylic'; phase = 'stable'; serving = $true; notSettled = 'dns-engine-rehearsal-failed' }; Observed = @{ engine = 'acrylic'; phase = 'stable'; serving = $true }; Reason = 'dns-engine-not-settled'; Engine = 'acrylic' }
            @{ Name = 'a switch that the network postponed'; Prepared = @{ engine = 'acrylic'; phase = 'stable'; serving = $true; notSettled = 'The DNS engine did not settle on openpathd: status=Postponed reason=dns-engine-network-unavailable record={}' }; Observed = @{ engine = 'acrylic'; phase = 'stable'; serving = $true }; Reason = 'dns-engine-network-unavailable'; Engine = 'acrylic' }
            @{ Name = 'an engine that does not serve'; Prepared = @{ engine = 'openpathd'; phase = 'stable'; serving = $true }; Observed = @{ engine = 'openpathd'; phase = 'stable'; serving = $false }; Reason = 'dns-engine-not-serving'; Engine = 'openpathd' }
        ) {
            $section = Get-OpenPathFirstVisitDnsEngineSection -Prepared $Prepared -Observed $Observed

            @($section.reasons) | Should -Contain $Reason
            $section.engine | Should -Be $Engine
        }

        It 'Never passes a <Scenario> scene with <Reason>' -ForEach @(
            @{ Scenario = 'first-visit-settled-r1'; Reason = 'dns-engine-changed-during-scene'; Category = 'PRODUCT' }
            @{ Scenario = 'first-visit-settled-r1'; Reason = 'dns-engine-evidence-missing'; Category = 'INFRA' }
            @{ Scenario = 'first-visit-settled-r1'; Reason = 'dns-engine-not-settled'; Category = 'PRODUCT' }
            @{ Scenario = 'first-visit-settled-r1'; Reason = 'dns-engine-network-unavailable'; Category = 'INFRA' }
            @{ Scenario = 'first-visit-sac-on-off-r1'; Reason = 'dns-engine-not-serving'; Category = 'PRODUCT' }
            @{ Scenario = 'first-visit-host-recovery-r1'; Reason = 'dns-engine-changed-during-scene'; Category = 'PRODUCT' }
            @{ Scenario = 'first-visit-floor-r1'; Reason = 'dns-engine-not-serving'; Category = 'INFRA' }
            @{ Scenario = 'first-visit-site-r1'; Reason = 'dns-engine-not-serving'; Category = 'INFRA' }
        ) {
            $verdict = [pscustomobject]@{
                verdict = [pscustomobject]@{ status = 'passed'; reasons = @() }; reportPresent = $true; productReasons = @()
                sacStatus = 'SAC-PASS'; hostRecoveryStatus = 'HOST-RECOVERY-PASS'; canaryStatus = 'CANARY-PASS'
                dnsEngine = [pscustomobject]@{ engine = 'openpathd'; reasons = @($Reason) }
            }

            $outcome = Get-OpenPathFirstVisitSceneOutcome -VerdictFile $verdict -Metrics ([pscustomobject]@{ verdict = 'passed' }) -Scenario $Scenario

            $outcome.category | Should -Be $Category
            @($outcome.reasons) | Should -Contain $Reason
        }

        It 'Records the engine of a scene and its log lines in the metrics' {
            $metrics = Get-OpenPathFirstVisitMetrics -Plan ([pscustomobject]@{ anchors = [pscustomobject]@{}; controlDependencies = @(); neverLearnable = '' }) -Scenario 'first-visit-settled' -Report $null -DiagnosticLines @() `
                -StartupProfiles @() -FixtureState $null -Verdict $null `
                -LogLines @((New-AgentLine '10:00:05' 700), $script:acrylicRestartLines[0]) `
                -DnsEngine ([ordered]@{ engine = 'openpathd'; reasons = @() })

            $metrics.dnsEngine | Should -Be 'openpathd'
            $metrics.openpathdLines | Should -Be 1
            $metrics.acrylicLines | Should -Be 1
        }

        It 'Says when the visits of a run were served by different engines: <Name>' -ForEach @(
            @{ Name = 'two engines'; Engines = @('openpathd', 'acrylic'); Mixed = $true }
            @{ Name = 'one engine'; Engines = @('openpathd', 'openpathd'); Mixed = $false }
            @{ Name = 'a change inside a scene'; Engines = @('mixed'); Mixed = $true }
        ) {
            $root = Join-Path $TestDrive ('engines-' + [guid]::NewGuid().ToString('N'))
            $index = 0
            foreach ($engine in $Engines) {
                $index++
                $dir = Join-Path (Join-Path (Join-Path $root '12345') '1') "first-visit-settled-r$index"
                New-Item -ItemType Directory -Path $dir -Force | Out-Null
                [IO.File]::WriteAllText((Join-Path $dir 'prepare.json'), '{"status":"passed","error":""}')
                [IO.File]::WriteAllText((Join-Path $dir 'observe.json'), '{"status":"passed","error":""}')
                [IO.File]::WriteAllText((Join-Path $dir 'metrics.json'), ('{"verdict":"passed","reasons":[],"reloads":0,"warmup":{"productReasons":[]},"dnsEngine":"' + $engine + '"}'))
            }
            $summaryJson = Join-Path $root 'summary.json'
            $hostExe = (Get-Process -Id $PID).Path
            $hostArguments = @('-NoProfile')
            if ([IO.Path]::GetFileName($hostExe) -ieq 'powershell.exe') { $hostArguments += @('-ExecutionPolicy', 'Bypass') }
            $markdown = (& $hostExe @hostArguments -File (Join-Path $script:ciRoot 'aggregate-windows-first-visit.ps1') -RunId '12345' -RunAttempt 1 -EvidenceRoot $root -SummaryJsonPath $summaryJson) -join "`n"
            $summary = Get-Content -LiteralPath $summaryJson -Raw | ConvertFrom-Json

            @($summary.scenarios | ForEach-Object { $_.dnsEngine }) | Should -Be $Engines
            $summary.mixedDnsEngines | Should -Be $Mixed
            @($summary.dnsEngines | Sort-Object) | Should -Be @($Engines | Sort-Object -Unique)
            @($summary.baselines.'first-visit-settled'.dnsEngines | Sort-Object) | Should -Be @($Engines | Sort-Object -Unique)
            if ($Mixed) { $markdown | Should -Match 'different DNS engines' }
            else { $markdown | Should -Not -Match 'different DNS engines' }
        }

        It 'Counts a Code Integrity block of openpathd as a product failure' {
            $events = [pscustomobject]@{ codeIntegrityXml = [pscustomobject]@{ xml = "<Event><System><EventID>3077</EventID></System><EventData><Data Name=""FileName"">\Device\HarddiskVolume3\OpenPath\bin\openpathd.exe</Data></EventData></Event>" } }
            $blocking = [pscustomobject]@{ codeIntegrityXml = [pscustomobject]@{ xml = $events.codeIntegrityXml.xml.Replace('3077', '3033') } }

            $started = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $true }) -CodeIntegrityEvents $blocking -Capabilities 'native-host-log'
            @($started.productReasons) | Should -Be @('dns-engine-blocked-by-smart-app-control')
            $started.status | Should -Be 'failed'

            # The block of the engine does not explain a host that did not start.
            $noHost = Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $false }) -CodeIntegrityEvents $blocking -Capabilities 'native-host-log'
            @($noHost.productReasons) | Should -Contain 'dns-engine-blocked-by-smart-app-control'
            @($noHost.productReasons) | Should -Contain 'native-host-not-started'
            @($noHost.productReasons) | Should -Not -Contain 'native-host-blocked-by-smart-app-control'

            @((Get-FirstVisitHostSignalsVerdict -Live ([pscustomobject]@{ hostStarted = $true }) -CodeIntegrityEvents $events -Capabilities 'native-host-log').productReasons).Count | Should -Be 0
        }

        Context 'Guest harness' {
            BeforeAll {
                . (Join-Path $script:ciRoot 'windows-dns-engine.ps1')
            }
            BeforeEach {
                . (Get-GuestFunctionScript 'Invoke-GuestDnsEngineSettle', 'Get-GuestDnsEngineEvidence', 'Get-GuestOpenPathdTopology')
                $OpenPathRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
                $script:Staged = $false
                $script:Serving = $true
                Mock Write-Host { }
                Mock Test-OpenPathE2EStagedBinary { $script:Staged }
                Mock Invoke-OpenPathE2EDnsEngineSettle { [pscustomobject]@{ Settled = $true; ReasonCode = 'ok' } }
                Mock Get-OpenPathE2EDnsEngineStatus { [pscustomobject]@{ engine = $(if ($ExpectedEngine) { $ExpectedEngine } else { 'acrylic' }); serving = $script:Serving; policyMode = ''; upstreams = @(); error = $(if ($script:Serving) { '' } else { 'port 53 is not owned' }) } }
                Mock Get-OpenPathE2EDnsEngineRecord { [pscustomobject]@{ Phase = 'stable'; LastFailure = $null } }
                Mock Get-OpenPathE2EDnsPortOwner { [pscustomobject]@{ ProcessId = 700; ProcessName = 'openpathd' } }
                if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) {
                    function global:Get-CimInstance { param($ClassName) }
                }
                Mock Get-CimInstance { [pscustomobject]@{ LastBootUpTime = [datetime]::new(2026, 10, 16, 10, 0, 0, [System.DateTimeKind]::Utc) } }
            }

            It 'Settles openpathd when <Name>' -ForEach @(
                @{ Name = 'the template ships it'; Expected = 'openpathd'; Staged = $false }
                @{ Name = 'the installed tree has it and no manifest says otherwise'; Expected = ''; Staged = $true }
            ) {
                $script:Staged = $Staged

                $result = Invoke-GuestDnsEngineSettle -Expected $Expected

                Should -Invoke Invoke-OpenPathE2EDnsEngineSettle -Times 1 -Exactly
                $result.evidence.engine | Should -Be 'openpathd'
                $result.evidence.servingPid | Should -Be 700
                $result.evidence.bootAt | Should -Be '2026-10-16 10:00:00'
                @($result.failures).Count | Should -Be 0
            }

            It 'Stays on Acrylic for a product version without openpathd and asks for its evidence' {
                $result = Invoke-GuestDnsEngineSettle -Expected 'acrylic'

                Should -Invoke Invoke-OpenPathE2EDnsEngineSettle -Times 0
                Should -Invoke Get-OpenPathE2EDnsEngineStatus -ParameterFilter { $ExpectedEngine -eq 'acrylic' }
                $result.evidence.engine | Should -Be 'acrylic'
                @($result.failures).Count | Should -Be 0
            }

            It 'Fails the step without a serving engine' {
                $script:Serving = $false

                @((Invoke-GuestDnsEngineSettle -Expected 'acrylic').failures) -join ',' | Should -Match 'dns-engine-not-serving.*port 53'
            }

            It 'Records that the shipped openpathd did not settle: <Name>' -ForEach @(
                @{ Name = 'nothing to switch yet'; Throws = $false }
                @{ Name = 'a switch that failed'; Throws = $true }
            ) {
                $script:Throws = $Throws
                Mock Invoke-OpenPathE2EDnsEngineSettle {
                    if ($script:Throws) { throw 'The DNS engine did not settle: dns-engine-rehearsal-failed' }
                    [pscustomobject]@{ Settled = $false; ReasonCode = 'dns-engine-rehearsal-failed' }
                }

                $result = Invoke-GuestDnsEngineSettle -Expected 'openpathd'

                $result.evidence.notSettled | Should -Match 'dns-engine-rehearsal-failed'
                # The engine the product returned to is asked, and serves the visit.
                Should -Invoke Get-OpenPathE2EDnsEngineStatus -ParameterFilter { $ExpectedEngine -eq '' }
                @($result.failures).Count | Should -Be 0
            }

            It 'Fails the step when no engine serves after a failed settle' {
                $script:Serving = $false
                Mock Invoke-OpenPathE2EDnsEngineSettle { throw 'dns-engine-start-failed' }

                @((Invoke-GuestDnsEngineSettle -Expected 'openpathd').failures) -join ',' | Should -Match 'dns-engine-not-serving.*dns-engine-start-failed'
            }

            It 'Reads what openpathd published for the DNS topology, and says when there is nothing' {
                $absent = Get-GuestOpenPathdTopology
                $absent.statePresent | Should -BeFalse
                $absent.recordEngine | Should -Be ''

                New-Item -ItemType Directory -Path (Join-Path $OpenPathRoot 'data') -Force | Out-Null
                [IO.File]::WriteAllText((Join-Path $OpenPathRoot 'data\dns-engine.json'), '{"activeEngine":"openpathd","phase":"stable"}')
                [IO.File]::WriteAllText((Join-Path $OpenPathRoot 'data\openpathd-state.json'), '{"pid":700,"policyMode":"Protected","upstreams":["192.0.2.1:53"],"dnsListening":true,"appliedOverlayGeneration":3,"version":"0.1.0"}')

                $present = Get-GuestOpenPathdTopology

                $present.recordEngine | Should -Be 'openpathd'
                $present.statePresent | Should -BeTrue
                $present.policyMode | Should -Be 'Protected'
                $present.upstreams | Should -Be @('192.0.2.1:53')
                $present.appliedOverlayGeneration | Should -Be 3
            }
        }

        It 'Counts openpathd in the CPU census and reports its service next to Acrylic' {
            $guest = Get-Content -LiteralPath (Join-Path $script:ciRoot 'first-visit\Invoke-OpenPathFirstVisitGuest.ps1') -Raw

            $guest | Should -Match "'AcrylicService', 'openpathd'\)"
            # install, host-events, sac-state and cleanup
            [regex]::Matches($guest, "Get-Service -Name 'OpenPathAgentSvc'").Count | Should -Be 4
        }
    }
}
