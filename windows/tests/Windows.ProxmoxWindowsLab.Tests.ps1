Import-Module (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxWindowsLab.psm1') -Force

Describe 'Proxmox Windows lab controller' {
    BeforeAll {
        function New-OpenPathLabTestState {
    return [pscustomobject]@{
        Calls             = [System.Collections.Generic.List[string]]::new()
        LockAvailable     = $true
        BootId            = 'boot-1'
        RebootBootId      = 'boot-2'
        GuestHashesByLeaf = @{}
        ScreendumpResult  = $true
        HarnessResponses  = @{}
        RebootSequence    = @()
    }
}

function New-OpenPathLabTestTransport {
    return @{
        InvokeHostCommand     = { param($ArgumentList, $InputText) $script:LabState.Calls.Add('InvokeHostCommand:' + (@($ArgumentList)[0])); if ($script:LabState.HostCommandResponse) { $script:LabState.HostCommandResponse } else { '' } }
        CopyFileToHost        = { param($LocalPath, $RemotePath) $script:LabState.Calls.Add('CopyFileToHost:' + (Split-Path -Leaf $LocalPath)); $true }
        EnsureLock            = { param($LockFile, $Owner, $TtlSeconds, $WaitSeconds = 900) $script:LabState.Calls.Add('EnsureLock'); $script:LabState.LockAvailable }
        UpdateLockHeartbeat   = { param($LockFile, $Owner) $script:LabState.Calls.Add('UpdateLockHeartbeat'); $true }
        ReleaseLock           = { param($LockFile, $Owner) $script:LabState.Calls.Add('ReleaseLock'); $true }
        GetVmStatus           = { param($Vmid) $script:LabState.Calls.Add("GetVmStatus:$Vmid"); 'stopped' }
        StopVm                = { param($Vmid) $script:LabState.Calls.Add("StopVm:$Vmid") }
        StartVm               = { param($Vmid) $script:LabState.Calls.Add("StartVm:$Vmid") }
        RollbackVm            = { param($Vmid, $Snapshot) $script:LabState.Calls.Add("RollbackVm:${Vmid}:${Snapshot}") }
        WaitGuestReady        = { param($Vmid, $TimeoutSeconds) $script:LabState.Calls.Add("WaitGuestReady:$Vmid"); $true }
        GetGuestOsInfo        = {
            param($Vmid)
            $script:LabState.Calls.Add('GetGuestOsInfo')
            [pscustomobject]@{ productType = 'client'; editionId = 'Professional'; productName = 'Windows 11 Pro'; build = '26100'; architecture = 'x64' }
        }
        GetGuestBootId        = { param($Vmid) $script:LabState.Calls.Add('GetGuestBootId'); $script:LabState.BootId }
        RequestGuestReboot    = { param($Vmid) $script:LabState.Calls.Add('RequestGuestReboot') }
        WaitGuestRebooted     = {
            param($Vmid, $PreviousBootId, $TimeoutSeconds)
            $script:LabState.Calls.Add('WaitGuestRebooted')
            if ($script:LabState.RebootSequence -and @($script:LabState.RebootSequence).Count -gt 0) {
                $next = @($script:LabState.RebootSequence)[0]
                $script:LabState.RebootSequence = @(@($script:LabState.RebootSequence) | Select-Object -Skip 1)
                $script:LabState.BootId = $next
                return $next
            }
            $script:LabState.BootId = $script:LabState.RebootBootId
            $script:LabState.BootId
        }
        PublishArtifact       = {
            param($StagingDir, $LocalPath)
            $leaf = Split-Path -Leaf $LocalPath
            $script:LabState.Calls.Add("PublishArtifact:$leaf")
            [pscustomobject]@{ url = 'http://192.0.2.10:18080/' + $leaf }
        }
        RemoveHostStaging     = { param($StagingDir) $script:LabState.Calls.Add('RemoveHostStaging') }
        DownloadGuestArtifact = {
            param($Vmid, $Url, $GuestPath)
            $script:LabState.Calls.Add('DownloadGuestArtifact')
            $leaf = Split-Path -Leaf $Url
            if ($script:LabState.GuestHashesByLeaf.ContainsKey($leaf)) {
                $script:LabState.GuestHashesByLeaf[$GuestPath] = $script:LabState.GuestHashesByLeaf[$leaf]
            }
        }
        GetGuestFileSha256    = { param($Vmid, $GuestPath) $script:LabState.Calls.Add('GetGuestFileSha256'); $script:LabState.GuestHashesByLeaf[$GuestPath] }
        RemoveGuestStaging    = { param($Vmid, $GuestPath) $script:LabState.Calls.Add('RemoveGuestStaging'); $true }
        CaptureScreendump     = { param($Vmid, $LocalPath) $script:LabState.Calls.Add('CaptureScreendump'); $script:LabState.ScreendumpResult }
        InvokeGuestPowerShell = {
            param($Vmid, $Script, $TimeoutSeconds)
            $phaseMatch = [regex]::Match([string]$Script, "-Phase '([^']+)'")
            $stepMatch = [regex]::Match([string]$Script, "-Step '([^']+)'")
            $phase = if ($phaseMatch.Success) { $phaseMatch.Groups[1].Value } else { 'unknown' }
            $step = if ($stepMatch.Success) { $stepMatch.Groups[1].Value } else { 'unknown' }
            $key = "$phase/$step"
            $script:LabState.Calls.Add("InvokeGuestPowerShell:$key")
            if (-not $script:LabState.HarnessResponses.ContainsKey($key)) {
                throw "desktop-lab-guest-step-failed-$key-test-response-missing"
            }
            $response = $script:LabState.HarnessResponses[$key]
            $json = if ($response -is [string]) { $response } else { $response | ConvertTo-Json -Depth 20 -Compress }
            return ($json + "`n__HARNESS_EXIT__=0")
        }
    }
}

function New-OpenPathLabTestConfig {
    param([string]$Mode = 'transport-dry-run')
    return [pscustomobject]@{
        schemaVersion   = 1
        mode            = $Mode
        sshHost         = 'lab-host'
        sshCommand      = 'ssh'
        scpCommand      = 'scp'
        hostAddress     = '192.0.2.10'
        lockFile        = '/run/openpath-desktop-survival.lock'
        hostStagingRoot = '/var/tmp/openpath-desktop-survival'
        timeoutSeconds  = 60
        scenarios       = @{
            'win11-pro-profileless-empty' = [pscustomobject]@{
                vmid                  = 107
                baselineSnapshot      = 'base-snap'
                expectedEditionId     = 'Professional'
                initialProfileExisted = $false
            }
        }
    }
}

function New-OpenPathLabTestArtifacts {
    param([string]$Root)
    $template = Join-Path $Root 'template.exe'
    $personalized = Join-Path $Root 'personalized.exe'
    Set-Content -LiteralPath $template -Value 'template-bytes' -Encoding ASCII
    Set-Content -LiteralPath $personalized -Value 'personalized-bytes' -Encoding ASCII
    return [pscustomobject]@{
        Template     = $template
        Personalized = $personalized
        TemplateSha  = (Get-FileHash -LiteralPath $template -Algorithm SHA256).Hash.ToLowerInvariant()
        PersonalizedSha = (Get-FileHash -LiteralPath $personalized -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function New-OpenPathLabAcceptanceConfig {
    $config = New-OpenPathLabTestConfig -Mode 'acceptance'
    $config | Add-Member -NotePropertyName studentUserName -NotePropertyValue 'alumno' -Force
    $config | Add-Member -NotePropertyName adminUserName -NotePropertyValue 'opadmin' -Force
    $config | Add-Member -NotePropertyName guestSecret -NotePropertyValue 'LabTest!Secret1' -Force
    $config.scenarios['win11-pro-profileless-empty'] | Add-Member -NotePropertyName imageIdentity -NotePropertyValue 'win11-pro-25h2-base' -Force
    return $config
}

function New-OpenPathLabTestPayload {
    param(
        [string]$ArtifactsRoot,
        [string]$TemplatePath,
        [string]$PersonalizedExePath,
        [string]$Phase = 'prepare',
        [hashtable]$Overrides = @{}
    )
    $payload = [ordered]@{
        schemaVersion          = 2
        suiteKind              = 'DesktopSurvival'
        policyConverterMode    = ''
        runId                  = 'run-test'
        runAttempt             = 1
        scenarioId             = 'win11-pro-profileless-empty'
        phase                  = $Phase
        sourceCommitSha        = ('a' * 40)
        correlationNonce       = ('b' * 32)
        outputPath             = Join-Path $ArtifactsRoot "$Phase-observation.json"
        artifactsRoot          = $ArtifactsRoot
        templatePath           = $TemplatePath
        templateSha256         = (Get-FileHash -LiteralPath $TemplatePath -Algorithm SHA256).Hash.ToLowerInvariant()
        personalizedExePath    = $PersonalizedExePath
        personalizedExeSha256  = (Get-FileHash -LiteralPath $PersonalizedExePath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    foreach ($key in $Overrides.Keys) { $payload[$key] = $Overrides[$key] }
    return [pscustomobject]$payload
}

function Write-OpenPathLabTestConfigFile {
    param([string]$Path, [object]$Config)
    $Config | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $Path -Encoding UTF8
}
    }

    BeforeEach {
        $script:LabState = New-OpenPathLabTestState
        Remove-Item -LiteralPath (Join-Path $TestDrive 'controller-state.json') -Force -ErrorAction SilentlyContinue
    }

    It 'reads and validates a lab configuration file' {
        $configPath = Join-Path $TestDrive 'lab-config.json'
        Write-OpenPathLabTestConfigFile -Path $configPath -Config (New-OpenPathLabTestConfig)
        $config = Read-OpenPathProxmoxLabConfig -Path $configPath
        $config.mode | Should -Be 'transport-dry-run'
        $config.scenarios.PSObject.Properties['win11-pro-profileless-empty'].Value.vmid | Should -Be 107
        $transport = New-OpenPathProxmoxLabTransport -Config $config
        foreach ($key in @('EnsureLock', 'UpdateLockHeartbeat', 'ReleaseLock', 'InvokeHostCommand', 'CopyFileToHost', 'GetVmStatus', 'StopVm', 'StartVm', 'RollbackVm', 'WaitGuestReady', 'GetGuestOsInfo', 'GetGuestBootId', 'RequestGuestReboot', 'WaitGuestRebooted', 'PublishArtifact', 'RemoveHostStaging', 'DownloadGuestArtifact', 'GetGuestFileSha256', 'RemoveGuestStaging', 'CaptureScreendump', 'InvokeGuestPowerShell')) {
            $transport.ContainsKey($key) | Should -BeTrue
        }
    }

    It 'rejects unsafe lab configuration values' {
        $configPath = Join-Path $TestDrive 'lab-config-bad-ssh.json'
        $config = New-OpenPathLabTestConfig
        $config.sshHost = 'lab-host; rm -rf /'
        Write-OpenPathLabTestConfigFile -Path $configPath -Config $config
        { Read-OpenPathProxmoxLabConfig -Path $configPath } | Should -Throw '*desktop-lab-config-invalid*'

        $configPath = Join-Path $TestDrive 'lab-config-bad-vmid.json'
        $config = New-OpenPathLabTestConfig
        $config.scenarios['win11-pro-profileless-empty'].vmid = 7
        Write-OpenPathLabTestConfigFile -Path $configPath -Config $config
        { Read-OpenPathProxmoxLabConfig -Path $configPath } | Should -Throw '*desktop-lab-config-invalid*'
    }

    It 'prepare runs the transport sequence and records a dry-run observation' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport
        $result.status | Should -Be 'passed'
        $result.observation.dryRun | Should -BeTrue
        $result.observation.acceptanceEligible | Should -BeFalse
        $result.observation.bootIdBefore | Should -Be 'boot-1'
        $result.observation.artifacts.guestTemplateSha256 | Should -Be $artifacts.TemplateSha
        $calls = $script:LabState.Calls
        [array]::IndexOf($calls.ToArray(), 'EnsureLock') -lt [array]::IndexOf($calls.ToArray(), 'RollbackVm:107:base-snap') | Should -BeTrue
        [array]::IndexOf($calls.ToArray(), 'RollbackVm:107:base-snap') -lt [array]::IndexOf($calls.ToArray(), 'StartVm:107') | Should -BeTrue
        $calls.Contains('PublishArtifact:template.exe') | Should -BeTrue
        $calls.Contains('PublishArtifact:personalized.exe') | Should -BeTrue
        $calls.Contains('ReleaseLock') | Should -BeTrue
        $statePath = Join-Path $TestDrive 'controller-state.json'
        (Test-Path -LiteralPath $statePath -PathType Leaf) | Should -BeTrue
        (Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json).phase | Should -Be 'prepared'
    }

    It 'compares boot ids stored as ISO timestamps without culture drift' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $script:LabState.BootId = '2026-09-20T15:26:50.5000000Z'
        $script:LabState.RebootBootId = '2026-09-20T16:00:00.0000000Z'
        $transport = New-OpenPathLabTestTransport
        Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport | Out-Null
        $observed = Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'observe') -Config (New-OpenPathLabTestConfig) -Transport $transport
        $observed.status | Should -Be 'passed'
        $observed.observation.bootIdBefore | Should -Be '2026-09-20T15:26:50.5000000Z'
        $result = Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'afterReboot') -Config (New-OpenPathLabTestConfig) -Transport $transport
        $result.status | Should -Be 'passed'
        ([datetime]$result.observation.bootIdBefore).ToUniversalTime().ToString('o') | Should -Be '2026-09-20T15:26:50.5000000Z'
        ([datetime]$result.observation.bootIdAfter).ToUniversalTime().ToString('o') | Should -Be '2026-09-20T16:00:00.0000000Z'
        $result.observation.bootIdChanged | Should -BeTrue
    }

    It 'leaves the snapshot chain untouched when baseline restore is disabled' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        $config = New-OpenPathLabTestConfig
        $config | Add-Member -NotePropertyName 'restoreBaseline' -NotePropertyValue $false
        $result = Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config $config -Transport $transport
        $result.status | Should -Be 'passed'
        $script:LabState.Calls.Contains('RollbackVm:107:base-snap') | Should -BeFalse
        $cleanupPayload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'cleanup'
        $cleanup = Invoke-OpenPathProxmoxControllerPhase -Payload $cleanupPayload -Config $config -Transport $transport
        $cleanup.status | Should -Be 'passed'
        $cleanup.observation.cleanup.rolledBack | Should -BeFalse
        $script:LabState.Calls.Contains('RollbackVm:107:base-snap') | Should -BeFalse
    }

    It 'prepare fails closed and releases the lock when the guest artifact hash differs' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = ('f' * 64); 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-guest-artifact-hash-mismatch*'
        $script:LabState.Calls.Contains('ReleaseLock') | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $TestDrive 'controller-state.json')) | Should -BeFalse
    }

    It 'prepare rejects a busy lab lock before touching the VM' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.LockAvailable = $false
        $transport = New-OpenPathLabTestTransport
        { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-lock-busy*'
        $script:LabState.Calls.Contains('RollbackVm:107:base-snap') | Should -BeFalse
    }

    It 'prepare rejects artifact bytes that do not match the payload identity before mutating the VM' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Overrides @{ templateSha256 = ('0' * 64) }
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-artifact-hash-mismatch*'
        $script:LabState.Calls.Contains('StopVm:107') | Should -BeFalse
        $script:LabState.Calls.Contains('ReleaseLock') | Should -BeTrue
    }

    It 'prepare rejects a payload without artifact identity' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Overrides @{ templateSha256 = '' }
        $transport = New-OpenPathLabTestTransport
        { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-artifact-identity-missing*'
    }

    It 'rejects an unmapped scenario and an unsupported lab mode' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Overrides @{ scenarioId = 'win11-unknown-scenario' }
        $transport = New-OpenPathLabTestTransport
        { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-scenario-unmapped*'

        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        { Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig -Mode 'unsupported-mode') -Transport $transport } |
            Should -Throw '*desktop-lab-acceptance-not-implemented*'
    }

    It 'observe requires the prepared state and an unchanged boot id' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        $observePayload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'observe'
        { Invoke-OpenPathProxmoxControllerPhase -Payload $observePayload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-state-missing*'

        Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport | Out-Null
        $script:LabState.BootId = 'boot-drifted'
        { Invoke-OpenPathProxmoxControllerPhase -Payload $observePayload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-boot-id-drift*'

        $script:LabState.BootId = 'boot-1'
        $observed = Invoke-OpenPathProxmoxControllerPhase -Payload $observePayload -Config (New-OpenPathLabTestConfig) -Transport $transport
        $observed.observation.checks.guestReady | Should -BeTrue
        (Get-Content -LiteralPath (Join-Path $TestDrive 'controller-state.json') -Raw | ConvertFrom-Json).phase | Should -Be 'observed'
    }

    It 'afterReboot requires the observed state and a different boot id' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        $afterRebootPayload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'afterReboot'
        { Invoke-OpenPathProxmoxControllerPhase -Payload $afterRebootPayload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-state-missing*'

        Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport | Out-Null
        { Invoke-OpenPathProxmoxControllerPhase -Payload $afterRebootPayload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-state-not-observed*'

        Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'observe') -Config (New-OpenPathLabTestConfig) -Transport $transport | Out-Null
        $result = Invoke-OpenPathProxmoxControllerPhase -Payload $afterRebootPayload -Config (New-OpenPathLabTestConfig) -Transport $transport
        $result.observation.bootIdBefore | Should -Be 'boot-1'
        $result.observation.bootIdAfter | Should -Be 'boot-2'
        $result.observation.bootIdChanged | Should -BeTrue
        $script:LabState.Calls.Contains('CaptureScreendump') | Should -BeTrue
        (Get-Content -LiteralPath (Join-Path $TestDrive 'controller-state.json') -Raw | ConvertFrom-Json).phase | Should -Be 'afterReboot'

        $stateFile = Join-Path $TestDrive 'controller-state.json'
        $state = Get-Content -LiteralPath $stateFile -Raw | ConvertFrom-Json
        $state.phase = 'observed'
        $state | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $stateFile -Encoding UTF8
        $script:LabState.BootId = 'boot-1'
        $script:LabState.RebootBootId = 'boot-1'
        { Invoke-OpenPathProxmoxControllerPhase -Payload $afterRebootPayload -Config (New-OpenPathLabTestConfig) -Transport $transport } |
            Should -Throw '*desktop-lab-boot-id-unchanged*'
    }

    It 'cleanup is idempotent, restores the baseline and removes the run state' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $script:LabState.GuestHashesByLeaf = @{ 'template.exe' = $artifacts.TemplateSha; 'personalized.exe' = $artifacts.PersonalizedSha }
        $transport = New-OpenPathLabTestTransport
        Invoke-OpenPathProxmoxControllerPhase -Payload $payload -Config (New-OpenPathLabTestConfig) -Transport $transport | Out-Null
        $cleanupPayload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'cleanup'
        $result = Invoke-OpenPathProxmoxControllerPhase -Payload $cleanupPayload -Config (New-OpenPathLabTestConfig) -Transport $transport
        $result.status | Should -Be 'passed'
        $script:LabState.Calls.Contains('RemoveHostStaging') | Should -BeTrue
        $script:LabState.Calls.Contains('RollbackVm:107:base-snap') | Should -BeTrue
        (Test-Path -LiteralPath (Join-Path $TestDrive 'controller-state.json')) | Should -BeFalse

        $second = Invoke-OpenPathProxmoxControllerPhase -Payload $cleanupPayload -Config (New-OpenPathLabTestConfig) -Transport $transport
        $second.status | Should -Be 'passed'
        $second.observation.cleanup.statePresent | Should -BeFalse
        $script:LabState.Calls.Contains('ReleaseLock') | Should -BeTrue
    }

    It 'releases only lock owners that belong to the current run' {
        $config = [pscustomobject]@{
            lockFile  = '/run/openpath-desktop-survival.lock'
            scenarios = [pscustomobject]@{
                'win11-pro-existing'    = [pscustomobject]@{ vmid = 110 }
                'win11-edu-profileless' = [pscustomobject]@{ vmid = 111 }
            }
        }
        $script:ReleasedLockOwners = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReleaseLock = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReleasedLockOwners.Add([string]$Owner)
                return ([string]$Owner -eq '4242/2/win11-pro-existing')
            }
        }
        $released = @(Invoke-OpenPathProxmoxLabLockRelease -Config $config -Transport $transport -RunId '4242' -RunAttempt 2)
        @($script:ReleasedLockOwners) | Should -Contain '4242/2/win11-pro-existing'
        @($script:ReleasedLockOwners) | Should -Contain '4242/2/win11-edu-profileless'
        $released | Should -Be @('win11-pro-existing')
    }

    Context 'stopping the VM of a cancelled run' {
        BeforeEach {
            $script:CancelConfig = [pscustomobject]@{
                lockFile  = '/run/openpath-desktop-survival.lock'
                scenarios = [pscustomobject]@{
                    'win11-pro-existing'    = [pscustomobject]@{ vmid = 110 }
                    'win11-edu-profileless' = [pscustomobject]@{ vmid = 111 }
                }
            }
            $script:CancelLockOwner = '4242/2/win11-pro-existing'
            $script:CancelVmStatus = 'stopped'
            $script:CancelCalls = [System.Collections.Generic.List[string]]::new()
            $script:CancelTransport = @{
                UpdateLockHeartbeat = { param($LockFile, $Owner) $null = $LockFile; [string]$Owner -eq $script:CancelLockOwner }
                StopVm              = { param($Vmid) $script:CancelCalls.Add("StopVm:$Vmid") }
                GetVmStatus         = { param($Vmid) $null = $Vmid; $script:CancelVmStatus }
            }
        }

        It 'stops only the VM of the scenario whose lock the run holds' {
            $result = @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2)
            $result | Should -Be @('stopped:110')
            @($script:CancelCalls) | Should -Be @('StopVm:110')
        }

        It 'never stops a VM while another run, attempt or nobody holds the lock' -TestCases @(
            @{ Owner = '9999/1/win11-pro-existing' }
            @{ Owner = '4242/1/win11-pro-existing' }
            @{ Owner = 'manual/lab' }
            @{ Owner = '' }
        ) {
            param($Owner)
            $script:CancelLockOwner = $Owner
            $result = @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2)
            $result.Count | Should -Be 0
            $script:CancelCalls.Count | Should -Be 0
        }

        It 'reports a VM that is still running after the stop' {
            $script:CancelVmStatus = 'running'
            $result = @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2)
            $result | Should -Be @('stop-failed:110')
        }

        It 'reports a transport failure instead of throwing, so the lock is still released' {
            $script:CancelTransport.StopVm = { param($Vmid) $null = $Vmid; throw 'ssh-failed' }
            $result = @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2)
            $result | Should -Be @('stop-failed:110')
        }

        Context 'when a first-visit scenario holds the lock' {
            BeforeEach {
                $script:CancelLockOwner = '4242/2/first-visit-settled-r1'
                $script:CancelTransport.ReadLockOwner = { param($LockFile) $null = $LockFile; $script:CancelLockOwner }
                $script:CancelTransport.ReleaseLock = { param($LockFile, $Owner) $null = $LockFile; [string]$Owner -eq $script:CancelLockOwner }
                $script:CancelTransport.InvokeHostCommand = { param($ArgumentList, $InputText) $null = $InputText; $script:CancelCalls.Add('Host:' + (@($ArgumentList) -join ' ')); 'stopped' }
            }

            It 'stops the VM of the lab scenario it borrows and its host fixtures' {
                $result = @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2 -LabScenario 'win11-edu-profileless')
                $result | Should -Be @('stopped:111')
                @($script:CancelCalls | Where-Object { $_ -like 'StopVm:*' }) | Should -Be @('StopVm:111')
                @($script:CancelCalls | Where-Object { $_ -like 'Host:*fixture*/4242*' }).Count | Should -Be 1
            }

            It 'reports an unmapped lab scenario instead of guessing a VM' -TestCases @(
                @{ LabScenario = '' }
                @{ LabScenario = 'not-in-inventory' }
            ) {
                param($LabScenario)
                $result = @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2 -LabScenario $LabScenario)
                $result | Should -Be @('stop-failed:unmapped')
                @($script:CancelCalls | Where-Object { $_ -like 'StopVm:*' }).Count | Should -Be 0
            }

            It 'touches nothing when the lock belongs to another run or attempt' -TestCases @(
                @{ Owner = '9999/1/first-visit-settled-r1' }
                @{ Owner = '4242/1/first-visit-settled-r1' }
            ) {
                param($Owner)
                $script:CancelLockOwner = $Owner
                @(Stop-OpenPathProxmoxLabOwnedVm -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2 -LabScenario 'win11-edu-profileless').Count | Should -Be 0
                @(Invoke-OpenPathProxmoxLabLockRelease -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2).Count | Should -Be 0
                $script:CancelCalls.Count | Should -Be 0
            }

            It 'releases its lock even though the inventory does not list the scenario' {
                @(Invoke-OpenPathProxmoxLabLockRelease -Config $script:CancelConfig -Transport $script:CancelTransport -RunId '4242' -RunAttempt 2) | Should -Be @('first-visit-settled-r1')
            }
        }

        It 'selects only the PowerShell processes of the cancelled attempt' {
            $processes = @(
                [pscustomobject]@{ Id = 11; CommandLine = 'pwsh -File controller.ps1 -Mode Prepare -RunId 4242 -RunAttempt 2 -ScenarioId win11-pro-existing' }
                [pscustomobject]@{ Id = 12; CommandLine = 'pwsh -File controller.ps1 -Mode Prepare -RunId 4242 -RunAttempt 21 -ScenarioId win11-pro-existing' }
                [pscustomobject]@{ Id = 13; CommandLine = 'pwsh -File controller.ps1 -Mode Prepare -RunId 42420 -RunAttempt 2 -ScenarioId win11-pro-existing' }
                [pscustomobject]@{ Id = 14; CommandLine = $null }
                [pscustomobject]@{ Id = $PID; CommandLine = 'pwsh -RunId 4242 -RunAttempt 2' }
            )
            $selected = @(Select-OpenPathProxmoxLabRunProcess -Process $processes -RunId '4242' -RunAttempt 2)
            @($selected.Id) | Should -Be @(11)
        }
    }

    It 'reclaims a lock from a finished run through compare-and-delete release' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimReleasedOwners = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; '111/1/win11-pro-existing' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimReleasedOwners.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) $false } -CurrentRunId '9999' -CurrentRunAttempt 1
        $result | Should -Be 'reclaimed:111/1/win11-pro-existing'
        @($script:ReclaimReleasedOwners) | Should -Be @('111/1/win11-pro-existing')
    }

    It 'reclaims a lock left by an earlier attempt of the current run' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimEarlierAttemptReleases = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; '4242/1/win11-pro-existing' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimEarlierAttemptReleases.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) throw 'IsRunActive must not run for the current run' } -CurrentRunId '4242' -CurrentRunAttempt 2
        $result | Should -Be 'reclaimed:4242/1/win11-pro-existing'
        @($script:ReclaimEarlierAttemptReleases) | Should -Be @('4242/1/win11-pro-existing')
    }

    It 'keeps a lock owned by the current attempt of this run' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimCurrentAttemptReleases = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; '4242/2/win11-pro-existing' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimCurrentAttemptReleases.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) throw 'IsRunActive must not run for the current run' } -CurrentRunId '4242' -CurrentRunAttempt 2
        $result | Should -Be 'active-owner'
        @($script:ReclaimCurrentAttemptReleases).Count | Should -Be 0
    }

    It 'keeps a lock whose owning run is still active' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimActiveReleases = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; '111/1/win11-pro-existing' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimActiveReleases.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) $true } -CurrentRunId '9999' -CurrentRunAttempt 1
        $result | Should -Be 'active-owner'
        @($script:ReclaimActiveReleases).Count | Should -Be 0
    }

    It 'keeps a lock when the owning run state cannot be established' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimUnknownReleases = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; '111/1/win11-pro-existing' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimUnknownReleases.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) throw 'api-unavailable' } -CurrentRunId '9999' -CurrentRunAttempt 1
        $result | Should -Be 'active-owner'
        @($script:ReclaimUnknownReleases).Count | Should -Be 0
    }

    It 'never reclaims a foreign or manual lock owner' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimForeignReleases = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; 'manual-operator' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimForeignReleases.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) throw 'IsRunActive must not run for a foreign owner' } -CurrentRunId '9999' -CurrentRunAttempt 1
        $result | Should -Be 'foreign-owner'
        @($script:ReclaimForeignReleases).Count | Should -Be 0
    }

    It 'reports a free lock when the lock owner is empty' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $script:ReclaimFreeReleases = [System.Collections.Generic.List[string]]::new()
        $transport = @{
            ReadLockOwner = { param($LockFile) $null = $LockFile; '   ' }
            ReleaseLock   = {
                param($LockFile, $Owner)
                $null = $LockFile
                $script:ReclaimFreeReleases.Add([string]$Owner)
                return $true
            }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) $false } -CurrentRunId '9999' -CurrentRunAttempt 1
        $result | Should -Be 'free'
        @($script:ReclaimFreeReleases).Count | Should -Be 0
    }

    It 'reports unsupported when the transport cannot read the lock owner' {
        $config = [pscustomobject]@{ lockFile = '/run/openpath-desktop-survival.lock' }
        $transport = @{
            ReleaseLock = { param($LockFile, $Owner) $true }
        }
        $result = Invoke-OpenPathProxmoxLabStaleLockReclaim -Config $config -Transport $transport -IsRunActive { param($RunId) $false } -CurrentRunId '9999' -CurrentRunAttempt 1
        $result | Should -Be 'unsupported'
    }

    It 'captures console and guest diagnostics when a session never arrives' {
        # The controller waits for real between polls and after a reboot. Run those
        # waits on a virtual clock that only Start-Sleep advances.
        $script:LabClock = [datetime]'2026-01-01T00:00:00'
        Mock Get-Date { $script:LabClock } -ModuleName ProxmoxWindowsLab
        Mock Start-Sleep { $script:LabClock = $script:LabClock.AddSeconds($Seconds) } -ModuleName ProxmoxWindowsLab
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'observe'
        $script:LabState.HarnessResponses = @{
            'observe/admin-verify' = @{ status = 'passed'; failures = @(); body = @{ session = '' } }
        }
        $transport = New-OpenPathLabTestTransport
        $paths = [pscustomobject]@{ GuestDir = 'C:\OpenPath\lab' }
        $settings = [pscustomobject]@{ StudentUserName = 'alumno'; AdminUserName = 'opadmin'; GuestSecret = 'LabTest!Secret1' }
        $result = @{}
        InModuleScope ProxmoxWindowsLab -Parameters @{ Payload = $payload; Transport = $transport; Paths = $paths; Settings = $settings; Result = $result } {
            param($Payload, $Transport, $Paths, $Settings, $Result)
            try {
                Wait-OpenPathLabAcceptanceSession -Payload $Payload -Transport $Transport -Vmid 107 -Paths $Paths -Settings $Settings -HarnessGuestPath 'C:\OpenPath\lab\guest-harness.ps1' -Phase 'observe' -Step 'admin-verify' -TimeoutSeconds 1 | Out-Null
            }
            catch { $Result.Message = [string]$_.Exception.Message }
        }
        $result.Message | Should -Match 'desktop-lab-session-timeout-observe-admin-verify'
        $result.Message | Should -Match 'lastAttempt='
        $result.Message | Should -Match 'diagnostics=session-timeout-observe-admin-verify\.diagnostics\.json'
        (Test-Path -LiteralPath (Join-Path $TestDrive 'session-timeout-observe-admin-verify.diagnostics.json') -PathType Leaf) | Should -BeTrue
        $script:LabState.Calls.Contains('CaptureScreendump') | Should -BeTrue
    }

    It 'stops and rolls back the VM when a cleanup guest step fails' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $harnessSource = (Resolve-Path (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\desktop-survival\Invoke-OpenPathDesktopSurvivalGuest.ps1')).Path
        $harnessHash = (Get-FileHash -LiteralPath $harnessSource -Algorithm SHA256).Hash.ToLowerInvariant()
        $script:LabState.GuestHashesByLeaf = @{
            'template.exe'                            = $artifacts.TemplateSha
            'personalized.exe'                        = $artifacts.PersonalizedSha
            'Invoke-OpenPathDesktopSurvivalGuest.ps1' = $harnessHash
        }
        $script:LabState.HarnessResponses = @{
            'prepare/install' = @{ status = 'passed'; failures = @(); body = @{ state = @{
                policyBeforeSha256      = ('c' * 64)
                policyAfterSha256       = ('d' * 64)
                initialProfileExisted   = $false
                catalogApplicationCount = 0
                installSummary          = @{ exitCode = 0; seconds = 12.5 }
                config                  = @{ appControlProfile = 'ManagedBrowserCompatibility'; appControlCommitState = 'committed'; installState = 'complete' }
                groupMembers            = @('OP-LAB\alumno')
                tasks                   = @('OpenPath-Watchdog')
                uninstaller             = $true
            } } }
        }
        $transport = New-OpenPathLabTestTransport
        $config = New-OpenPathLabAcceptanceConfig
        Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'prepare') -Config $config -Transport $transport | Out-Null
        $script:LabState.Calls.Clear()
        $cleanupPayload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'cleanup'
        { Invoke-OpenPathProxmoxControllerPhase -Payload $cleanupPayload -Config $config -Transport $transport } |
            Should -Throw '*cleanup/uninstall*'
        $calls = @($script:LabState.Calls)
        ($calls -join ',') | Should -Match 'StopVm:107'
        ($calls -join ',') | Should -Match 'RollbackVm:107:base-snap'
    }

    It 'keeps the guest step body as evidence when a step fails or uninstalls' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'cleanup'
        $script:LabState.HarnessResponses = @{
            'cleanup/uninstall'    = @{ status = 'failed'; failures = @('uninstall-nonzero-exit'); body = @{ state = @{ uninstallExitCode = 1; uninstallDiagnostics = @{ stdoutTail = @('UNINSTALL INCOMPLETE:') } } } }
            'cleanup/verify-clean' = @{ status = 'passed'; failures = @(); body = @{ clean = $true } }
            'observe/admin-verify' = @{ status = 'passed'; failures = @(); body = @{ session = 'opadmin' } }
        }
        $transport = New-OpenPathLabTestTransport
        $paths = [pscustomobject]@{ GuestDir = 'C:\Windows\Temp\openpath-desktop-survival\test' }
        $settings = [pscustomobject]@{ StudentUserName = 'alumno'; AdminUserName = 'opadmin'; GuestSecret = 'LabTest!Secret1' }
        $result = @{}
        InModuleScope ProxmoxWindowsLab -Parameters @{ Payload = $payload; Transport = $transport; Paths = $paths; Settings = $settings; Result = $result } {
            param($Payload, $Transport, $Paths, $Settings, $Result)
            try {
                Send-OpenPathLabAcceptanceStep -Payload $Payload -Transport $Transport -Vmid 107 -Paths $Paths -Phase 'cleanup' -Step 'uninstall' -Settings $Settings -HarnessGuestPath 'C:\h.ps1' | Out-Null
            }
            catch { $Result.Message = [string]$_.Exception.Message }
            Send-OpenPathLabAcceptanceStep -Payload $Payload -Transport $Transport -Vmid 107 -Paths $Paths -Phase 'cleanup' -Step 'verify-clean' -Settings $Settings -HarnessGuestPath 'C:\h.ps1' | Out-Null
            Send-OpenPathLabAcceptanceStep -Payload $Payload -Transport $Transport -Vmid 107 -Paths $Paths -Phase 'observe' -Step 'admin-verify' -Settings $Settings -HarnessGuestPath 'C:\h.ps1' | Out-Null
        }
        $result.Message | Should -Be 'desktop-lab-guest-step-failed-cleanup-uninstall-uninstall-nonzero-exit'
        $evidence = Get-Content -LiteralPath (Join-Path $TestDrive 'guest-step-cleanup-uninstall.json') -Raw | ConvertFrom-Json
        $evidence.body.state.uninstallExitCode | Should -Be 1
        @($evidence.body.state.uninstallDiagnostics.stdoutTail) | Should -Contain 'UNINSTALL INCOMPLETE:'
        (Test-Path -LiteralPath (Join-Path $TestDrive 'guest-step-cleanup-verify-clean.json')) | Should -BeFalse
        (Test-Path -LiteralPath (Join-Path $TestDrive 'guest-step-observe-admin-verify.json')) | Should -BeFalse
    }

    It 'bounds and redacts guest error details' {
        InModuleScope ProxmoxWindowsLab {
            $detail = Format-OpenPathLabGuestErrorDetail -Text ("line1`r`nline2 token=super-secret /w/machine-1/whitelist.txt " + ('x' * 400))
            $detail | Should -Not -Match 'super-secret'
            $detail | Should -Match 'token=\[redacted\]'
            $detail | Should -Match '/w/\[redacted\]/whitelist.txt'
            $detail.Length | Should -BeLessOrEqual 303
        }
    }

    It 'reports the guest error instead of the PowerShell progress records around it' {
        InModuleScope ProxmoxWindowsLab {
            $progress = '<Obj S="progress" RefId="0"><TN RefId="0"><T>System.Management.Automation.PSCustomObject</T></TN><MS><PR N="Record"><AV>Preparing modules for first use.</AV></PR></MS></Obj>'
            $clixml = '#< CLIXML' + "`r`n" + '<Objs Version="1.1.0.1" xmlns="http://schemas.microsoft.com/powershell/2004/04">' + ($progress * 4) +
                '<S S="Error">Get-CimInstance : The server &quot;x&quot; is shutting down_x000D__x000A_</S><S S="Error">token=super-secret</S></Objs>'
            $detail = Format-OpenPathLabGuestErrorDetail -Text $clixml
            $detail | Should -Match 'Get-CimInstance : The server "x" is shutting down'
            $detail | Should -Not -Match 'Preparing modules|_x000D_|super-secret'
        }
    }

    Context 'automatic disk encryption of a restored guest' {
        It 'stops it as soon as the guest answers' {
            InModuleScope ProxmoxWindowsLab {
                $calls = [System.Collections.Generic.List[string]]::new()
                $transport = @{
                    GetVmStatus           = { param($Vmid) 'stopped' }
                    StopVm                = { param($Vmid) $calls.Add('stop') }.GetNewClosure()
                    RollbackVm            = { param($Vmid, $Snapshot) $calls.Add('rollback') }.GetNewClosure()
                    StartVm               = { param($Vmid) $calls.Add('start') }.GetNewClosure()
                    WaitGuestReady        = { param($Vmid, $TimeoutSeconds) $calls.Add('ready'); $true }.GetNewClosure()
                    InvokeGuestPowerShell = { param($Vmid, $Script, $TimeoutSeconds) $calls.Add("guest:$($Script -match 'PreventDeviceEncryption')"); 'ok' }.GetNewClosure()
                }
                Start-OpenPathLabAcceptanceVm -Transport $transport -Vmid 107 -Snapshot 'base-snap' -TimeoutSeconds 5 -RestoreBaseline $true
                ($calls -join ',') | Should -Be 'rollback,start,ready,guest:True'
            }
        }

        It 'does not fail the scene when the guest rejects the command' {
            InModuleScope ProxmoxWindowsLab {
                $transport = @{ InvokeGuestPowerShell = { param($Vmid, $Script, $TimeoutSeconds) throw 'desktop-lab-guest-query-failed exitcode=1' } }
                $warnings = @()
                { Disable-OpenPathLabDeviceEncryption -Transport $transport -Vmid 107 -WarningVariable +warnings -WarningAction SilentlyContinue } | Should -Not -Throw
                Disable-OpenPathLabDeviceEncryption -Transport $transport -Vmid 107 -WarningVariable warnings -WarningAction SilentlyContinue
                ($warnings -join ' ') | Should -Match 'desktop-lab-device-encryption-not-disabled.*exitcode=1'
            }
        }

        It 'blocks it and only decrypts a volume that is already being encrypted (status <Status>)' -TestCases @(
            @{ Status = 0; Decrypts = $false }
            @{ Status = 1; Decrypts = $true }
            @{ Status = 2; Decrypts = $true }
            @{ Status = 3; Decrypts = $false }
        ) {
            param($Status, $Decrypts)
            InModuleScope ProxmoxWindowsLab -Parameters @{ Status = $Status; Decrypts = $Decrypts } {
                param($Status, $Decrypts)
                $guest = @{ Status = $Status; Methods = [System.Collections.Generic.List[string]]::new(); Registry = '' }
                function Test-Path { param($Path) $true }
                function New-Item { throw 'an existing registry key must not be recreated' }
                function Set-ItemProperty { param($Path, $Name, $Value, $Type) $guest.Registry = "$Path|$Name|$Value|$Type" }
                function Get-CimInstance { param($Namespace, $ClassName, $Filter) [pscustomobject]@{ DriveLetter = 'C:' } }
                function Invoke-CimMethod {
                    param([Parameter(ValueFromPipeline = $true)]$InputObject, $MethodName)
                    $guest.Methods.Add($MethodName)
                    if ($MethodName -eq 'GetConversionStatus') { return [pscustomobject]@{ ReturnValue = 0; ConversionStatus = $guest.Status } }
                    return [pscustomobject]@{ ReturnValue = 0 }
                }
                $output = . ([scriptblock]::Create($script:OpenPathLabDisableDeviceEncryptionScript))
                $guest.Registry | Should -Be 'HKLM:\SYSTEM\CurrentControlSet\Control\BitLocker|PreventDeviceEncryption|1|DWord'
                $guest.Methods.Contains('Decrypt') | Should -Be $Decrypts
                $output | Should -Match "conversion=$Status"
            }
        }
    }

    It 'keeps waiting when the boot id cannot be read right after a reboot' {
        InModuleScope ProxmoxWindowsLab {
            Mock Start-Sleep { }
            $script:clock = [datetime]'2026-01-01'
            Mock Get-Date { $script:clock = $script:clock.AddSeconds(2); $script:clock }
            $script:bootIdReads = 0
            $transport = @{
                RequestGuestReboot = { param($Vmid) }
                WaitGuestRebooted  = { param($Vmid, $PreviousBootId, $TimeoutSeconds) 'boot-2' }
                GetGuestBootId     = {
                    param($Vmid)
                    $script:bootIdReads++
                    if ($script:bootIdReads -eq 1) { throw 'desktop-lab-guest-query-failed exitcode=1 err=' }
                    'boot-2'
                }
            }
            Start-OpenPathLabAcceptanceReboot -Transport $transport -Vmid 111 -PreviousBootId 'boot-1' -TimeoutSeconds 60 | Should -Be 'boot-2'
            $script:bootIdReads | Should -BeGreaterThan 1
        }
    }

    It 'cleans up and names the missing observations when the scene failed before its probes' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $config = New-OpenPathLabTestConfig
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'cleanup'
        $statePath = Join-Path $TestDrive 'early-failure-state.json'
        [ordered]@{ phase = 'prepared'; harnessGuestPath = 'C:\h.ps1'; os = @{ build = '26200' } } | ConvertTo-Json | Set-Content -LiteralPath $statePath
        InModuleScope ProxmoxWindowsLab -Parameters @{ Payload = $payload; Config = $config; Transport = (New-OpenPathLabTestTransport); StatePath = $statePath } {
            param($Payload, $Config, $Transport, $StatePath)
            Mock Send-OpenPathLabAcceptanceStep { [pscustomobject]@{ body = [pscustomobject]@{ clean = $true; state = [pscustomobject]@{ uninstallFailed = $false } } } }
            Mock Get-OpenPathLabScenario { [pscustomobject]@{ imageIdentity = 'image' } }
            { Invoke-OpenPathLabAcceptanceCleanup -Payload $Payload -Config $Config -Transport $Transport -Vmid 107 -Snapshot 'base-snap' -Paths ([pscustomobject]@{ GuestDir = 'C:\g' }) -StatePath $StatePath -RestoreBaseline $true } |
                Should -Throw '*desktop-lab-observations-failed*preRebootStudentBoundary*'
        }
    }

    It 'kills the guest process and never relaunches a timed-out step (Phase 5.3 B2)' {
        InModuleScope ProxmoxWindowsLab {
            $script:qgaCalls = New-Object System.Collections.ArrayList
            Mock Start-Sleep { }
            Mock Invoke-OpenPathLabSsh {
                param($SshCommand, $SshHost, $ArgumentList, $InputText)
                $line = ($ArgumentList -join ' ')
                $null = $script:qgaCalls.Add($line)
                if ($line -like '*taskkill*') { return '{"exitcode":0}' }
                return '{"pid":4242}'
            }
            { Invoke-OpenPathLabQgaScript -SshCommand 'ssh' -SshHost 'lab' -Vmid 111 -PowerShell 'write-host x' -TimeoutSeconds 5 -Attempts 4 } |
                Should -Throw '*guest-query-timeout*pid=4242 kill=ok*'
            # Exactly two SSH calls: the timed-out exec and the taskkill. The
            # four attempt budget must not rerun the step.
            @($script:qgaCalls).Count | Should -Be 2
            ($script:qgaCalls[1] -join ' ') | Should -Match 'taskkill'
            ($script:qgaCalls[1] -join ' ') | Should -Match '/PID 4242'
            ($script:qgaCalls[1] -join ' ') | Should -Match '/T'
        }
    }

    It 'retries only when the guest process never started (Phase 5.3 B2)' {
        InModuleScope ProxmoxWindowsLab {
            $script:sshAttempts = 0
            Mock Start-Sleep { }
            Mock Invoke-OpenPathLabSsh {
                param($SshCommand, $SshHost, $ArgumentList, $InputText)
                $script:sshAttempts++
                return 'guest agent not running: qm guest exec failed'
            }
            { Invoke-OpenPathLabQgaScript -SshCommand 'ssh' -SshHost 'lab' -Vmid 111 -PowerShell 'write-host x' -TimeoutSeconds 5 -Attempts 3 } |
                Should -Throw '*guest-query-failed*'
            # The transport error (no JSON, no pid) keeps the retry budget.
            $script:sshAttempts | Should -Be 3
        }
    }

    Context 'when the guest agent is lost during an acceptance step' {
        BeforeAll {
            function Invoke-OpenPathLabLostAgentStep {
                # Runs one cleanup/uninstall step. LaunchOutputs and GuestStates
                # are consumed in order; a launch output of 'LOST' is a transport error.
                param([string[]]$LaunchOutputs, [string[]]$GuestStates)

                InModuleScope ProxmoxWindowsLab -Parameters @{ LaunchOutputs = $LaunchOutputs; GuestStates = $GuestStates; ArtifactsRoot = [string]$TestDrive } {
                    param($LaunchOutputs, $GuestStates, $ArtifactsRoot)
                    Mock Start-Sleep { }
                    $script:OpenPathLabActiveLock = $null
                    $script:lostAgent = [pscustomobject]@{
                        Launches = [System.Collections.Generic.List[string]]::new()
                        Queries  = [System.Collections.Generic.List[string]]::new()
                        Outputs  = [System.Collections.Generic.Queue[string]]::new([string[]]$LaunchOutputs)
                        States   = [System.Collections.Generic.Queue[string]]::new([string[]]$GuestStates)
                    }
                    $transport = @{
                        InvokeGuestPowerShellOnce = {
                            param($Vmid, $Script, $TimeoutSeconds)
                            $script:lostAgent.Launches.Add([string]$Script)
                            $output = $script:lostAgent.Outputs.Dequeue()
                            if ($output -eq 'LOST') { throw 'desktop-lab-guest-query-failed' }
                            if ($output -eq 'TIMEOUT') { throw 'desktop-lab-guest-query-timeout pid=4242 kill=ok timeout=1800' }
                            return $output
                        }
                        InvokeGuestPowerShell     = {
                            param($Vmid, $Script, $TimeoutSeconds)
                            $script:lostAgent.Queries.Add([string]$Script)
                            $state = $script:lostAgent.States.Dequeue()
                            if ($state -eq 'LOST') { throw 'desktop-lab-guest-query-failed' }
                            return $state
                        }
                    }
                    $payload = [pscustomobject]@{ scenarioId = 'win11-pro-existing-empty'; artifactsRoot = $ArtifactsRoot }
                    $paths = [pscustomobject]@{ GuestDir = 'C:\OpenPathLab' }
                    $settings = [pscustomobject]@{ StudentUserName = 'alumno'; AdminUserName = 'opadmin'; GuestSecret = 'x' }
                    $harness = $null
                    $message = ''
                    try {
                        $harness = Send-OpenPathLabAcceptanceStep -Payload $payload -Transport $transport -Vmid 110 -Paths $paths `
                            -Phase 'cleanup' -Step 'uninstall' -Settings $settings -HarnessGuestPath 'C:\h.ps1' -TimeoutSeconds 1800
                    }
                    catch { $message = [string]$_.Exception.Message }
                    return [pscustomobject]@{
                        Harness  = $harness
                        Message  = $message
                        Launches = @($script:lostAgent.Launches)
                        Queries  = @($script:lostAgent.Queries)
                    }
                }
            }

            $script:passedJson = '{"status":"passed","failures":[],"body":{"state":{"uninstallExitCode":0}}}'
            $script:failedJson = '{"status":"failed","failures":["uninstall-nonzero-exit"],"body":{"state":{"uninstallExitCode":1}}}'
        }

        It 'waits for the running step instead of launching a second one' {
            $result = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @('LOST') -GuestStates @(
                '__HARNESS_STATE__=running', 'LOST', '__HARNESS_STATE__=running', "__HARNESS_STATE__=finished`n$script:passedJson"
            )

            $result.Message | Should -Be ''
            $result.Launches.Count | Should -Be 1
            $result.Harness.body.state.uninstallExitCode | Should -Be 0
        }

        It 'reports the failure of a step that finished while the agent was lost' {
            $result = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @('LOST') -GuestStates @("__HARNESS_STATE__=finished`n$script:failedJson")

            $result.Message | Should -Be 'desktop-lab-guest-step-failed-cleanup-uninstall-uninstall-nonzero-exit'
            $result.Launches.Count | Should -Be 1
        }

        It 'launches again only after the guest twice shows no trace of the step' {
            $result = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @('LOST', "$script:passedJson`n__HARNESS_EXIT__=0") -GuestStates @(
                '__HARNESS_STATE__=absent', '__HARNESS_STATE__=absent'
            )

            $result.Message | Should -Be ''
            $result.Launches.Count | Should -Be 2
            $result.Queries.Count | Should -Be 2
        }

        It 'does not launch again when the step shows up after a first empty answer' {
            $result = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @('LOST') -GuestStates @(
                '__HARNESS_STATE__=absent', '__HARNESS_STATE__=running', "__HARNESS_STATE__=finished`n$script:passedJson"
            )

            $result.Message | Should -Be ''
            $result.Launches.Count | Should -Be 1
        }

        It 'never launches again after a step timeout' {
            $result = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @('TIMEOUT') -GuestStates @()

            $result.Message | Should -Match 'guest-query-timeout'
            $result.Launches.Count | Should -Be 1
            $result.Queries.Count | Should -Be 0
        }

        It 'identifies each step by its own result file' {
            $first = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @("$script:passedJson`n__HARNESS_EXIT__=0") -GuestStates @()
            $second = Invoke-OpenPathLabLostAgentStep -LaunchOutputs @("$script:passedJson`n__HARNESS_EXIT__=0") -GuestStates @()

            $pattern = "-ResultPath '([^']+)'"
            $firstPath = [regex]::Match($first.Launches[0], $pattern).Groups[1].Value
            $secondPath = [regex]::Match($second.Launches[0], $pattern).Groups[1].Value
            $firstPath | Should -Match 'result-cleanup-uninstall-[0-9a-f]{32}\.json$'
            $firstPath | Should -Not -Be $secondPath
        }
    }

    It 'acceptance mode runs the matrix step sequence and emits release-eligible evidence' {
        # The controller waits for real between polls and after a reboot. Run those
        # waits on a virtual clock that only Start-Sleep advances.
        $script:LabClock = [datetime]'2026-01-01T00:00:00'
        Mock Get-Date { $script:LabClock } -ModuleName ProxmoxWindowsLab
        Mock Start-Sleep { $script:LabClock = $script:LabClock.AddSeconds($Seconds) } -ModuleName ProxmoxWindowsLab
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $harnessSource = (Resolve-Path (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\desktop-survival\Invoke-OpenPathDesktopSurvivalGuest.ps1')).Path
        $harnessHash = (Get-FileHash -LiteralPath $harnessSource -Algorithm SHA256).Hash.ToLowerInvariant()
        $script:LabState.GuestHashesByLeaf = @{
            'template.exe'                             = $artifacts.TemplateSha
            'personalized.exe'                         = $artifacts.PersonalizedSha
            'Invoke-OpenPathDesktopSurvivalGuest.ps1'  = $harnessHash
        }
        $script:LabState.RebootSequence = @('boot-2', 'boot-3', 'boot-4', 'boot-5', 'boot-6')
        $probes = @{
            probes                    = @{
                allowedBrowser   = @{ expected = 'allowed'; ran = $true }
                allowedSystemExe = @{ expected = 'allowed'; ran = $true }
                deniedBrowser    = @{ expected = 'denied'; ran = $false }
                deniedUserExe    = @{ expected = 'denied'; ran = $false }
                deniedScript     = @{ expected = 'denied'; ran = $false }
                packagedApp      = @{ expected = 'allowed'; ran = $true }
            }
            fixtures                  = @{ exeAndDll = 'passed'; msiAndScript = 'passed'; packagedAppExecution = 'passed' }
            criticalUnexpectedDenials = @()
        }
        $script:LabState.HarnessResponses = @{
            'prepare/install'             = @{ status = 'passed'; failures = @(); body = @{ state = @{
                policyBeforeSha256      = ('c' * 64)
                policyAfterSha256       = ('d' * 64)
                initialProfileExisted   = $false
                catalogApplicationCount = 0
                installSummary          = @{ exitCode = 0; seconds = 12.5 }
                config                  = @{ appControlProfile = 'ManagedBrowserCompatibility'; appControlCommitState = 'committed'; installState = 'complete' }
                groupMembers            = @('OP-LAB\alumno')
                tasks                   = @('OpenPath-Watchdog')
                uninstaller             = $true
            } } }
            'observe/admin-autologon'     = @{ status = 'passed'; failures = @(); body = @{ autologon = 'opadmin' } }
            'observe/admin-verify'        = @{ status = 'passed'; failures = @(); body = @{ session = 'OP-LAB\opadmin' } }
            'observe/student-autologon'   = @{ status = 'passed'; failures = @(); body = @{ autologon = 'alumno' } }
            'observe/student-verify'      = @{ status = 'passed'; failures = @(); body = @{ session = 'OP-LAB\alumno'; firstStudentInteractiveLogon = $true; studentLogons = @(@{ logonType = '2'; user = 'alumno' }) } }
            'observe/boundary-arm'        = @{ status = 'passed'; failures = @(); body = @{ armed = $true; runValue = 'OpenPathProbeSuite'; suite = 'C:\OpenPath\lab\probe-suite.cmd' } }
            'observe/boundary-collect'    = @{ status = 'passed'; failures = @(); body = $probes }
            'afterReboot/login-screen'    = @{ status = 'passed'; failures = @(); body = @{ autologon = 'cleared' } }
            'afterReboot/admin-autologon' = @{ status = 'passed'; failures = @(); body = @{ autologon = 'opadmin' } }
            'afterReboot/admin-verify'    = @{ status = 'passed'; failures = @(); body = @{ session = 'OP-LAB\opadmin' } }
            'afterReboot/student-autologon' = @{ status = 'passed'; failures = @(); body = @{ autologon = 'alumno' } }
            'afterReboot/student-verify'  = @{ status = 'passed'; failures = @(); body = @{ session = 'OP-LAB\alumno' } }
            'afterReboot/boundary-arm'    = @{ status = 'passed'; failures = @(); body = @{ armed = $true; runValue = 'OpenPathProbeSuite'; suite = 'C:\OpenPath\lab\probe-suite.cmd' } }
            'afterReboot/boundary-collect' = @{ status = 'passed'; failures = @(); body = $probes }
            'cleanup/uninstall'           = @{ status = 'passed'; failures = @(); body = @{ state = @{ uninstallFailed = $false; uninstallExitCode = 0 } } }
            'cleanup/verify-clean'        = @{ status = 'passed'; failures = @(); body = @{ clean = $true; policyEqualsBefore = $true } }
        }
        $transport = New-OpenPathLabTestTransport
        $config = New-OpenPathLabAcceptanceConfig
        $prepare = Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'prepare') -Config $config -Transport $transport
        $prepare.status | Should -Be 'passed'
        $prepare.synthetic | Should -BeFalse
        $prepare.observation.state.installSummary.exitCode | Should -Be 0
        $prepare.observation.guestState.policyAfterSha256 | Should -Be ('d' * 64)
        $observe = Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'observe') -Config $config -Transport $transport
        $observe.status | Should -Be 'passed'
        $observe.observation.firstStudentInteractiveLogon.session | Should -Be 'OP-LAB\alumno'
        $afterReboot = Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'afterReboot') -Config $config -Transport $transport
        $afterReboot.status | Should -Be 'passed'
        $cleanup = Invoke-OpenPathProxmoxControllerPhase -Payload (New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized -Phase 'cleanup') -Config $config -Transport $transport
        $cleanup.status | Should -Be 'passed'
        $cleanup.synthetic | Should -BeFalse
        $cleanup.scenario.sourceCommitSha | Should -Be ('a' * 40)
        $cleanup.scenario.appControlProfile | Should -Be 'ManagedBrowserCompatibility'
        $cleanup.scenario.catalogApplicationCount | Should -Be 0
        $cleanup.scenario.bootIdBefore | Should -Not -Be $cleanup.scenario.bootIdAfter
        $cleanup.scenario.fixtures.exeAndDll | Should -Be 'passed'
        $cleanup.scenario.fixtures.msiAndScript | Should -Be 'passed'
        $cleanup.scenario.fixtures.packagedAppExecution | Should -Be 'passed'
        $cleanup.scenario.criticalUnexpectedDenials.Count | Should -Be 0
        foreach ($name in @('preRebootAdminDesktop', 'firstStudentInteractiveLogon', 'preRebootStudentBoundary', 'loginScreenAfterReboot', 'postRebootAdminDesktop', 'postRebootStudentDesktop', 'postRebootStudentBoundary', 'uninstallOrRollback', 'cleanup')) {
            $cleanup.scenario.observations.$name | Should -Be 'passed'
        }
        # Five reboots with a 10 s stable window each, plus 20 s at the login screen.
        ($script:LabClock - [datetime]'2026-01-01T00:00:00').TotalSeconds | Should -BeGreaterOrEqual 70
        $calls = $script:LabState.Calls
        $calls.Contains('PublishArtifact:Invoke-OpenPathDesktopSurvivalGuest.ps1') | Should -BeTrue
        foreach ($key in @('prepare/install', 'observe/admin-verify', 'observe/student-verify', 'observe/boundary-arm', 'observe/boundary-collect', 'afterReboot/login-screen', 'afterReboot/admin-verify', 'afterReboot/student-verify', 'afterReboot/boundary-arm', 'afterReboot/boundary-collect', 'cleanup/uninstall', 'cleanup/verify-clean')) {
            $calls.Contains("InvokeGuestPowerShell:$key") | Should -BeTrue
        }
        $calls.Contains('ReleaseLock') | Should -BeTrue
    }

    It 'CLI writes a correlated blocked observation and exits 2 when the lab config is missing' {
        $artifacts = New-OpenPathLabTestArtifacts -Root $TestDrive
        $payload = New-OpenPathLabTestPayload -ArtifactsRoot $TestDrive -TemplatePath $artifacts.Template -PersonalizedExePath $artifacts.Personalized
        $payloadPath = Join-Path $TestDrive 'cli-payload.json'
        $payload | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $payloadPath -Encoding UTF8
        $missingConfig = Join-Path $TestDrive 'missing-lab-config.json'
        $cli = (Resolve-Path (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\proxmox-disposable-windows-controller.ps1')).Path
        $outputPath = Join-Path $TestDrive 'prepare-observation.json'
        $env:OPENPATH_DESKTOP_LAB_CONFIG = $missingConfig
        try {
            & (Get-Command pwsh -ErrorAction Stop).Source -NoProfile -File $cli -PayloadPath $payloadPath -OutputPath $outputPath -Mode Prepare -RunId run-test -RunAttempt 1 -ScenarioId win11-pro-profileless-empty -CorrelationNonce ('b' * 32) | Out-Null
            $LASTEXITCODE | Should -Be 2
        }
        finally {
            Remove-Item Env:OPENPATH_DESKTOP_LAB_CONFIG -ErrorAction SilentlyContinue
        }
        $blocked = Get-Content -LiteralPath $outputPath -Raw | ConvertFrom-Json
        $blocked.status | Should -Be 'blocked'
        $blocked.correlationNonce | Should -Be ('b' * 32)
    }

    It 'persists the boundary probes before asserting them (Phase 5.2 C6c)' {
        # A red boundary scene must carry the probes and the unexpected denials
        # in acceptance-state.json; the throw used to happen first.
        $path = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\controllers\ProxmoxWindowsLab.psm1'
        $text = Get-Content -LiteralPath $path -Raw
        foreach ($code in @('desktop-lab-pre-reboot-boundary-unexpected', 'desktop-lab-post-reboot-boundary-unexpected')) {
            $index = $text.IndexOf("throw '$code'")
            $index | Should -BeGreaterThan 0 -Because $code
            $window = $text.Substring([Math]::Max(0, $index - 450), 450)
            $window | Should -Match 'Write-OpenPathLabAcceptanceState' -Because $code
            $window | Should -Match 'criticalUnexpectedDenials' -Because $code
        }
    }

    It 'polls for allowed executable startup instead of relying on a single post-sleep snapshot' {
        $guestPath = Join-Path $PSScriptRoot '..\..\tests\e2e\ci\desktop-survival\Invoke-OpenPathDesktopSurvivalGuest.ps1'
        $text = Get-Content -LiteralPath $guestPath -Raw
        $text | Should -Match 'call :ProbeExe allowed-browser "C:\\Program Files\\Mozilla Firefox\\firefox\.exe" "-foreground" firefox\.exe "" 20'
        $text | Should -Match ':ProbePollLoop'
        $text | Should -Match 'if "%P_STARTED%"=="1" goto :ProbePollDone'
        $text | Should -Match 'if %P_LEFT% GTR 0 goto :ProbePollLoop'
    }
}
