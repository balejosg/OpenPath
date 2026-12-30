Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

# The switch is tested against a fake machine: services, port 53, files and the
# openpathd command line live in one object that the mocks read and change, so
# the tests assert who serves DNS at the end, not which functions ran.

Describe "DNS engine switch" {
    BeforeAll {
        foreach ($stub in @{
                'Get-Service'                             = { param([string[]]$Name, [string[]]$DisplayName) }
                'Start-Service'                           = { param([string[]]$Name) }
                'Stop-Service'                            = { param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
                'Get-CimInstance'                         = { param($ClassName, $Filter) }
                'Set-Service'                             = { param($Name, $StartupType) }
                'Get-NetUDPEndpoint'                      = { param($LocalAddress, $LocalPort) }
                'Get-NetTCPConnection'                    = { param($LocalAddress, $LocalPort, $State) }
                'Resolve-DnsName'                         = { param($Name, [switch]$DnsOnly) }
                'Start-ScheduledTask'                     = { param($TaskName) }
                'Stop-ScheduledTask'                      = { param($TaskName) }
                'Test-FirewallActive'                     = { }
                'Add-OpenPathAgentServiceFirewallAllow'   = { param($UpstreamDNS) }
            }.GetEnumerator()) {
            if (-not (Get-Command -Name $stub.Key -ErrorAction SilentlyContinue)) {
                Set-Item -Path "Function:global:$($stub.Key)" -Value $stub.Value
            }
        }

        Import-Module (Join-Path $PSScriptRoot "..\lib\DNS.psm1") -Force -Global -ErrorAction Stop
        & (Get-Module DNS) { $script:OpenPathDnsEngineStartTimeoutSeconds = 0 }
        $global:engineTestRealWrite = & (Get-Module DNS) { Get-Command -Name Write-OpenPathAtomicJsonFile }

        $global:engineTestOld = 'MZ-openpathd-old'
        $global:engineTestNew = 'MZ-openpathd-new'

        function global:Get-EngineTestHash {
            param([string]$Content)
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                return [BitConverter]::ToString($sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Content))).Replace('-', '').ToLowerInvariant()
            }
            finally { $sha256.Dispose() }
        }

        function global:Get-EngineTestPath {
            param([string]$Relative)
            return [System.IO.Path]::Combine($global:machine.Root, $Relative.Replace('\', '/'))
        }

        function global:Set-EngineTestFile {
            param([string]$Relative, [string]$Content)
            $path = Get-EngineTestPath $Relative
            $null = New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force
            [System.IO.File]::WriteAllText($path, $Content)
        }

        function global:Move-EngineTestFile {
            param([string]$Source, [string]$Destination)
            if ([System.IO.File]::Exists($Destination)) {
                [System.IO.File]::Delete($Destination)
            }
            [System.IO.File]::Move($Source, $Destination)
        }

        function global:Read-EngineTestFile {
            param([string]$Relative)
            $path = Get-EngineTestPath $Relative
            if (-not [System.IO.File]::Exists($path)) { return $null }
            return [System.IO.File]::ReadAllText($path)
        }

        function global:Get-EngineTestRecord {
            $raw = Read-EngineTestFile 'data/dns-engine.json'
            if ($null -eq $raw) { return $null }
            return ($raw | ConvertFrom-Json)
        }

        function global:Set-EngineTestStaged {
            param([string]$Content)
            Set-EngineTestFile 'agent/prebuilt/openpathd.exe' $Content
            Set-EngineTestFile 'agent/prebuilt/openpathd.prebuilt.json' (@{
                    schemaVersion = 1; sourceSha256 = ('a' * 64); version = '1.0.0'
                    executableSha256 = Get-EngineTestHash $Content
                } | ConvertTo-Json)
        }

        # Every change to the machine goes through here: after the chosen one the
        # process is dead and nothing else changes until it is revived.
        function global:Invoke-EngineTestStep {
            param([string]$Label, [scriptblock]$Change)
            if ($global:machine.Dead) { throw 'engine-test: the process is dead' }
            & $Change
            $global:machine.Ops.Add($Label)
            if ($global:machine.KillAt -gt 0 -and $global:machine.Ops.Count -eq $global:machine.KillAt) {
                $global:machine.Dead = $true
                throw 'engine-test: killed'
            }
        }

        function global:Get-EngineTestService {
            param([string]$Name)
            $service = $global:machine.Services[$Name]
            if ($service) { [pscustomobject]@{ Name = $Name; DisplayName = $Name; Status = $service.Status; StartType = $service.StartType } }
        }

        function global:Test-EngineTestOpenPathdServes {
            $record = Get-EngineTestRecord
            return [bool]($record -and ($record.activeEngine -ceq 'openpathd' -or $record.phase -ceq 'switching'))
        }

        function global:Start-EngineTestService {
            param([string]$Name)
            $service = $global:machine.Services[$Name]
            if (-not $service -or $service.StartType -eq 'Disabled') { throw "engine-test: cannot start $Name" }
            if ($service.Status -eq 'Running') { return }
            if ($service.Status -ne 'Stopped') { throw "engine-test: $Name is still stopping" }
            if ($Name -eq 'OpenPathAgentSvc') {
                $binary = Read-EngineTestFile 'bin/openpathd.exe'
                if ($null -eq $binary -or -not $global:machine.Behaviour[$binary].Start) { return }
                if (Test-EngineTestOpenPathdServes) {
                    # openpathd binds TCP and UDP 53 and exits when either is taken.
                    if ($global:machine.Port -or $global:machine.Tcp53Holder) { return }
                    $global:machine.Port = 'openpathd'
                }
                $global:machine.RunningBinary = $binary
            }
            # The other program does not stay for ever.
            elseif ($global:machine.PortTaker -and $global:machine.Port -eq $global:machine.PortTaker) {
                $global:machine.Port = 'AcrylicService'
            }
            elseif (-not $global:machine.Port) {
                if ($global:machine.AcrylicBindsAtLook -gt 1) { $global:machine.PendingLooks = $global:machine.AcrylicBindsAtLook }
                else { $global:machine.Port = 'AcrylicService' }
            }
            $service.Status = 'Running'
        }

        function global:Stop-EngineTestService {
            param([string]$Name)
            $service = $global:machine.Services[$Name]
            if (-not $service -or $global:machine.Unstoppable -contains $Name) { return }
            if ($Name -eq 'OpenPathAgentSvc' -and $global:machine.Hung) {
                $service.Status = 'StopPending'
                return
            }
            $service.Status = 'Stopped'
            $owner = if ($Name -eq 'OpenPathAgentSvc') { 'openpathd' } else { 'AcrylicService' }
            if ($global:machine.Port -eq $owner) {
                $global:machine.Port = if ($Name -eq 'AcrylicDNSProxySvc') { $global:machine.PortTaker } else { '' }
            }
        }

        function global:Stop-EngineTestProcess {
            param([int]$Id)
            if ($Id -ne 53 -or $global:machine.Unstoppable -contains 'OpenPathAgentSvc') { throw 'engine-test: cannot end the process' }
            $global:machine.Hung = $false
            Stop-EngineTestService 'OpenPathAgentSvc'
            $global:machine.CrashRestart = $true
        }

        function global:Wait-EngineTestSecond {
            # The service manager restarts a service that ended without saying so.
            param([double]$Seconds)
            if (-not $global:machine.CrashRestart -or $Seconds -lt 5) { return }
            $global:machine.CrashRestart = $false
            Start-EngineTestService 'OpenPathAgentSvc'
        }

        function global:Restart-EngineTestMachine {
            # A power cut: everything stops, then the Automatic services start.
            foreach ($service in @($global:machine.Services.Values) -ne $null) { $service.Status = 'Stopped' }
            $global:machine.Port = ''
            foreach ($name in 'AcrylicDNSProxySvc', 'OpenPathAgentSvc') {
                if ($global:machine.Services[$name] -and $global:machine.Services[$name].StartType -eq 'Automatic') {
                    Start-EngineTestService $name
                }
            }
        }

        function global:Get-EngineTestListener {
            $acrylic = $global:machine.Services.AcrylicDNSProxySvc
            if ($global:machine.PendingLooks -gt 0 -and -not $global:machine.Port -and $acrylic.Status -eq 'Running') {
                if (--$global:machine.PendingLooks -eq 0) { $global:machine.Port = 'AcrylicService' }
            }
            if (-not $global:machine.Port) { throw (New-OpenPathTestNoUdpEndpointError) }
            [pscustomobject]@{ OwningProcess = 53 }
        }

        function global:Get-EngineTestAnswer {
            param([string]$Name, [int]$QueryType = 1)
            $none = $null
            if ($global:machine.Port -eq 'openpathd') {
                $behaviour = $global:machine.Behaviour[$global:machine.RunningBinary]
                if (-not $behaviour.Answers) { return $none }
                if ($Name -eq 'openpath-control.local') { return [pscustomobject]@{ Rcode = 3; Answers = 0 } }
                # Any other name could be under a domain that the school allows.
                if ($Name -like '*unlisted*.invalid') {
                    if ($behaviour.RefusesUnlisted) { return [pscustomobject]@{ Rcode = 3; Answers = 0 } }
                    return [pscustomobject]@{ Rcode = 0; Answers = 1 }
                }
                # openpathd has no cache: every type goes upstream.
                if ($global:machine.Network -and $behaviour.Allowed) { return [pscustomobject]@{ Rcode = 0; Answers = [int]($QueryType -eq 1) } }
                return [pscustomobject]@{ Rcode = 2; Answers = 0 }
            }
            if ($global:machine.Port -eq 'AcrylicService') {
                if (-not $global:machine.AcrylicAnswers) { return $none }
                if ($Name -eq 'openpath-control.local' -or $Name -like '*unlisted*.invalid') { return [pscustomobject]@{ Rcode = 0; Answers = 0 } }
                # Acrylic caches A but not HTTPS (65), and most names have no HTTPS record.
                if ($QueryType -eq 1 -and $global:machine.Cached -contains $Name) { return [pscustomobject]@{ Rcode = 0; Answers = 1 } }
                if ($global:machine.Network) { return [pscustomobject]@{ Rcode = 0; Answers = [int]($QueryType -eq 1) } }
                return [pscustomobject]@{ Rcode = 2; Answers = 0 }
            }
            return $none
        }

        function global:Invoke-EngineTestCommand {
            param([string]$FilePath, [string[]]$Arguments)
            if (-not [System.IO.File]::Exists($FilePath)) { throw "engine-test: no executable at $FilePath" }
            $binary = [System.IO.File]::ReadAllText($FilePath)
            $behaviour = $global:machine.Behaviour[$binary]
            if (-not $behaviour) { throw "engine-test: an unknown binary was run from $FilePath" }
            $done = [pscustomobject]@{ Completed = $true; ExitCode = 0; Output = '' }
            switch ($Arguments[0]) {
                '--health-check' {
                    $report = [ordered]@{ ok = $true; probe = $true; allowed = $true; unlisted = $true; allowedDomain = 'allowed.example' }
                    if ($behaviour.Rehearsal -eq 'allowed-false') { $report.ok = $false; $report.allowed = $false }
                    if ($behaviour.Rehearsal -eq 'broken') { $report.ok = $false; $report.probe = $false }
                    if ($behaviour.Rehearsal -eq 'timeout') { return [pscustomobject]@{ Completed = $false; ExitCode = -1; Output = '' } }
                    if (-not $report.ok) { $done.ExitCode = 10 }
                    $done.Output = ($report | ConvertTo-Json)
                }
                '--swap-service-binary' {
                    $active = $Arguments[[array]::IndexOf($Arguments, '--active') + 1]
                    $previous = [System.IO.Path]::ChangeExtension($active, 'prev.exe')
                    if ($Arguments -contains '--restore') {
                        if ($global:machine.RestoreFails -or -not [System.IO.File]::Exists($previous)) { $done.ExitCode = 1; return $done }
                        Invoke-EngineTestStep 'swap-restore' { Move-EngineTestFile -Source $previous -Destination $active }
                    }
                    else {
                        $staged = $Arguments[[array]::IndexOf($Arguments, '--staged') + 1]
                        Invoke-EngineTestStep 'swap-in' {
                            if ([System.IO.File]::Exists($active)) { Move-EngineTestFile -Source $active -Destination $previous }
                            [System.IO.File]::Copy($staged, $active, $true)
                        }
                    }
                }
                '--install-service' {
                    if ([System.IO.Path]::GetFileName($FilePath) -ne 'openpathd.exe' -or (Split-Path (Split-Path $FilePath) -Leaf) -ne 'bin') {
                        throw "engine-test: the service would be registered from $FilePath"
                    }
                    if ($global:machine.InstallError) {
                        return [pscustomobject]@{ Completed = $true; ExitCode = 1; Output = ''; ErrorOutput = $global:machine.InstallError }
                    }
                    Invoke-EngineTestStep 'register' {
                        $global:machine.Services['OpenPathAgentSvc'] = @{ Status = 'Stopped'; StartType = 'Manual' }
                    }
                }
                default { throw "engine-test: unexpected command $($Arguments[0])" }
            }
            return $done
        }

        function global:New-EngineTestMachine {
            param([ValidateSet('acrylic', 'openpathd')][string]$Engine = 'acrylic', [string]$Staged = $global:engineTestNew)

            $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $behaviour = @{}
            foreach ($content in $global:engineTestOld, $global:engineTestNew) {
                $behaviour[$content] = @{ Start = $true; Answers = $true; RefusesUnlisted = $true; Allowed = $true; Reload = $true; Policy = $true; Rehearsal = 'ok' }
            }
            $global:machine = [pscustomobject]@{
                Root           = $root
                Behaviour      = $behaviour
                Services       = @{ AcrylicDNSProxySvc = @{ Status = 'Running'; StartType = 'Automatic' }; OpenPathAgentSvc = $null }
                Port           = 'AcrylicService'
                RunningBinary  = ''
                AcrylicAnswers = $true
                Network        = $true
                Cached         = @()
                ClientCached   = @()
                Tcp53Holder    = ''
                PortTaker      = ''
                AcrylicBindsAtLook = 0
                PendingLooks   = 0
                Firewall       = $true
                Worker         = 'Running'
                Unstoppable    = @()
                Hung           = $false
                CrashRestart   = $false
                RestoreFails   = $false
                RefuseEntry    = $false
                InstallError   = ''
                ScriptAnchor   = $true
                Hosts          = $null
                Reports        = [System.Collections.Generic.List[string]]::new()
                Ops            = [System.Collections.Generic.List[string]]::new()
                Logs           = [System.Collections.Generic.List[string]]::new()
                KillAt         = 0
                Dead           = $false
            }
            foreach ($directory in 'data', 'bin', 'agent/prebuilt', 'Acrylic') {
                $null = New-Item -ItemType Directory -Path (Get-EngineTestPath $directory) -Force
            }
            Set-EngineTestFile 'data/whitelist.txt' "allowed.example`n"
            if ($Staged) { Set-EngineTestStaged $Staged }
            if ($Engine -eq 'openpathd') {
                Set-EngineTestFile 'bin/openpathd.exe' $global:engineTestOld
                Set-EngineTestFile 'data/dns-engine.json' (@{
                        activeEngine = 'openpathd'; phase = 'stable'; binarySha256 = Get-EngineTestHash $global:engineTestOld
                    } | ConvertTo-Json)
                $global:machine.Services = @{
                    AcrylicDNSProxySvc = @{ Status = 'Stopped'; StartType = 'Disabled' }
                    OpenPathAgentSvc   = @{ Status = 'Running'; StartType = 'Automatic' }
                }
                $global:machine.Port = 'openpathd'
                $global:machine.RunningBinary = $global:engineTestOld
                $global:machine.Worker = 'Stopped'
            }
        }

        function global:Set-EngineTestBaseline {
            param([string[]]$Relative = @('lib/internal/AgentService.Build.ps1', 'lib/internal/DNS.AgentService.ps1'))
            $entries = @(foreach ($item in $Relative) {
                    Set-EngineTestFile $item "content of $item"
                    @{ path = (Get-EngineTestPath $item); hash = (Get-EngineTestHash "content of $item") }
                })
            Set-EngineTestFile 'data/integrity-baseline.json' (@{ entries = $entries } | ConvertTo-Json -Depth 5)
        }

        function global:Get-EngineTestBaselineHash {
            param([string]$Relative)
            $baseline = Read-EngineTestFile 'data/integrity-baseline.json' | ConvertFrom-Json
            $path = (Get-EngineTestPath $Relative).Replace('\', '/')
            return [string](@($baseline.entries | Where-Object { $_.path.Replace('\', '/') -eq $path }).hash | Select-Object -First 1)
        }

        function Revive-EngineTestMachine {
            $global:machine.Dead = $false
            $global:machine.KillAt = 0
        }

        function Get-EngineTestSummary {
            $record = Get-EngineTestRecord
            $acrylic = $global:machine.Services.AcrylicDNSProxySvc
            $agent = $global:machine.Services.OpenPathAgentSvc
            $binary = Read-EngineTestFile 'bin/openpathd.exe'
            $agentText = if ($agent) { "$($agent.Status)/$($agent.StartType)" } else { 'unregistered' }
            $recordText = if ($record) { "$($record.activeEngine)/$($record.phase)" } else { 'none' }
            $binaryText = if ($null -eq $binary) { 'none' } else { $binary -replace 'MZ-openpathd-', '' }
            return "record=$recordText acrylic=$($acrylic.Status)/$($acrylic.StartType) openpathd=$agentText port53=$($global:machine.Port) bin=$binaryText"
        }

        # One engine serves port 53, matching the record; the other cannot take it at boot.
        function Assert-EngineTestOn {
            param([ValidateSet('acrylic', 'openpathd')][string]$Engine)
            $summary = Get-EngineTestSummary
            $record = Get-EngineTestRecord
            $acrylic = $global:machine.Services.AcrylicDNSProxySvc
            $agent = $global:machine.Services.OpenPathAgentSvc
            if ($record) {
                $record.activeEngine | Should -BeExactly $Engine -Because $summary
                $record.phase | Should -BeExactly 'stable' -Because $summary
            }
            else { $Engine | Should -Be 'acrylic' -Because $summary }
            if ($Engine -eq 'openpathd') {
                $global:machine.Port | Should -Be 'openpathd' -Because $summary
                "$($agent.Status)/$($agent.StartType)" | Should -Be 'Running/Automatic' -Because $summary
                "$($acrylic.Status)/$($acrylic.StartType)" | Should -Be 'Stopped/Disabled' -Because $summary
            }
            else {
                $global:machine.Port | Should -Be 'AcrylicService' -Because $summary
                "$($acrylic.Status)/$($acrylic.StartType)" | Should -Be 'Running/Automatic' -Because $summary
                if ($agent) { "$($agent.Status)/$($agent.StartType)" | Should -Be 'Stopped/Manual' -Because $summary }
            }
        }

        function Assert-EngineTestWorkerStartedAfterRecord {
            $ops = @($global:machine.Ops)
            $global:machine.Worker | Should -Be 'Running' -Because ($ops -join ', ')
            # Against the record that ended the last switch: a failure is noted in it later.
            $switching = -1
            for ($i = 0; $i -lt $ops.Count; $i++) { if ($ops[$i] -like 'record:*/switching') { $switching = $i } }
            $stable = [array]::IndexOf($ops, 'record:acrylic/stable', $switching + 1)
            $stable | Should -BeGreaterThan -1 -Because ($ops -join ', ')
            [array]::LastIndexOf($ops, 'worker-task-start') | Should -BeGreaterThan $stable -Because ($ops -join ', ')
        }

        function Set-EngineTestFailureAge {
            param([double]$Hours)
            $record = Get-EngineTestRecord
            $record.lastFailure.at = [DateTime]::UtcNow.AddHours(-$Hours).ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
            Set-EngineTestFile 'data/dns-engine.json' ($record | ConvertTo-Json -Depth 5)
        }
    }

    BeforeEach {
        New-EngineTestMachine

        Mock Resolve-OpenPathWindowsRoot { if ($OpenPathRoot) { $OpenPathRoot } else { $global:machine.Root } } -ModuleName DNS
        Mock Write-OpenPathLog { $global:machine.Logs.Add("$Level $Message") } -ModuleName DNS
        Mock Get-OpenPathConfig {
            [pscustomobject]@{ primaryDNS = '9.9.9.9'; whitelistUrl = 'https://control.example/w/token/whitelist.txt'; apiUrl = 'https://api.example' }
        } -ModuleName DNS
        Mock Start-Sleep { Wait-EngineTestSecond $Seconds } -ModuleName DNS
        Mock Get-Service { Get-EngineTestService $(if ($Name) { "$Name" } else { 'AcrylicDNSProxySvc' }) } -ModuleName DNS
        Mock Wait-AcrylicServiceStatus { Get-EngineTestService "$Name" } -ModuleName DNS
        Mock Start-Service { Invoke-EngineTestStep "start:$Name" { Start-EngineTestService "$Name" } } -ModuleName DNS
        Mock Stop-Service {
            if (-not $NoWait) { throw 'engine-test: this waits without limit for a service that hangs' }
            Invoke-EngineTestStep "stop:$Name" { Stop-EngineTestService "$Name" }
        } -ModuleName DNS
        Mock Get-CimInstance { [pscustomobject]@{ ProcessId = 53 } } -ModuleName DNS -ParameterFilter { $ClassName -eq 'Win32_Service' }
        Mock Stop-Process { Invoke-EngineTestStep 'kill:openpathd' { Stop-EngineTestProcess -Id ([int]"$Id") } } -ModuleName DNS
        Mock Set-Service {
            Invoke-EngineTestStep "starttype:$Name=$StartupType" { $global:machine.Services["$Name"].StartType = "$StartupType" }
        } -ModuleName DNS
        # Windows raises when nothing listens; it does not answer with an empty list.
        Mock Get-NetUDPEndpoint { Get-EngineTestListener } -ModuleName DNS
        Mock Get-Process { [pscustomobject]@{ ProcessName = if ("$Id" -eq '54') { $global:machine.Tcp53Holder } else { $global:machine.Port } } } -ModuleName DNS
        Mock Invoke-OpenPathDnsQuery { Get-EngineTestAnswer $Name $(if ($QueryType) { $QueryType } else { 1 }) } -ModuleName DNS
        Mock Test-OpenPathDnsEngineUdpPortFree { -not $global:machine.Port } -ModuleName DNS
        # Both engines listen on TCP 53 too, unless another program had it first.
        Mock Get-NetTCPConnection {
            if ($global:machine.Tcp53Holder) { return [pscustomobject]@{ OwningProcess = 54 } }
            if (-not $global:machine.Port) { throw (New-OpenPathTestNoUdpEndpointError) }
            [pscustomobject]@{ OwningProcess = 53 }
        } -ModuleName DNS
        Mock Test-OpenPathDnsControlQuery { $null -ne (Get-EngineTestAnswer 'openpath-control.local') } -ModuleName DNS
        # The Windows DNS client answers from its cache with the network down.
        Mock Resolve-DnsName { if ($global:machine.Network -or $global:machine.ClientCached -contains "$Name") { [pscustomobject]@{ IPAddress = '192.0.2.1' } } else { throw 'no network' } } -ModuleName DNS
        Mock Send-OpenPathAgentServiceReload { [bool]($global:machine.Port -eq 'openpathd' -and $global:machine.Behaviour[$global:machine.RunningBinary].Reload) } -ModuleName DNS
        Mock Wait-OpenPathAgentServicePolicy {
            [pscustomobject]@{ Confirmed = [bool]$global:machine.Behaviour[$global:machine.RunningBinary].Policy; Reason = 'stale-input:whitelist.txt'; ElapsedMs = 1 }
        } -ModuleName DNS
        Mock Invoke-OpenPathAgentServiceCommand { Invoke-EngineTestCommand -FilePath $FilePath -Arguments $Arguments } -ModuleName DNS
        Mock Get-AcrylicPath { Get-EngineTestPath 'Acrylic' } -ModuleName DNS
        Mock Update-AcrylicHost {
            Invoke-EngineTestStep 'render-hosts' { $global:machine.Hosts = @($WhitelistedDomains) }
            $true
        } -ModuleName DNS
        Mock Stop-ScheduledTask { Invoke-EngineTestStep 'worker-task-stop' { $global:machine.Worker = 'Stopped' } } -ModuleName DNS
        # The worker script exits at once unless the record says acrylic and stable.
        Mock Start-ScheduledTask {
            Invoke-EngineTestStep 'worker-task-start' {
                $record = Get-EngineTestRecord
                $wanted = -not $record -or ($record.activeEngine -ceq 'acrylic' -and $record.phase -ceq 'stable')
                $global:machine.Worker = if ($wanted) { 'Running' } else { 'Stopped' }
            }
        } -ModuleName DNS
        Mock Restart-OpenPathResidentAgentProcesses { @() } -ModuleName DNS
        Mock Clear-OpenPathDnsClientCache { $global:machine.ClientCached = @() } -ModuleName DNS
        Mock Test-FirewallActive { $global:machine.Firewall } -ModuleName DNS
        Mock Add-OpenPathAgentServiceFirewallAllow { Invoke-EngineTestStep 'firewall-allow' { }; $true } -ModuleName DNS
        Mock Get-OpenPathRuntimeHealth { [pscustomobject]@{ DnsServiceRunning = $true; DnsResolving = $true } } -ModuleName DNS
        Mock Send-OpenPathHealthReport { foreach ($code in $ReasonCodes) { $global:machine.Reports.Add($code) }; $true } -ModuleName DNS
        Mock Get-OpenPathAgentServiceScriptAnchor {
            if ($global:machine.ScriptAnchor) { Get-EngineTestHash (Read-EngineTestFile $RelativePath) } else { '' }
        } -ModuleName DNS
        Mock Write-OpenPathAtomicJsonFile {
            $label = if ((Split-Path $Path -Leaf) -eq 'dns-engine.json') { "record:$($Data.activeEngine)/$($Data.phase)" } else { 'write' }
            Invoke-EngineTestStep $label { & $global:engineTestRealWrite -Path $Path -Data $Data -Depth 8 }
        } -ModuleName DNS
        Mock Update-OpenPathIntegrityEntry {
            $baselinePath = Get-EngineTestPath 'data/integrity-baseline.json'
            if (-not (Test-Path -LiteralPath $baselinePath) -or $global:machine.RefuseEntry -or -not (Test-Path -LiteralPath $Path)) { return $false }
            $hash = Get-EngineTestHash ([System.IO.File]::ReadAllText($Path))
            if ($hash -ne $ExpectedSha256) { return $false }
            Invoke-EngineTestStep 'integrity-entry' {
                $baseline = [System.IO.File]::ReadAllText($baselinePath) | ConvertFrom-Json
                $kept = @($baseline.entries | Where-Object { $_.path.Replace('\', '/') -ne $Path.Replace('\', '/') })
                [System.IO.File]::WriteAllText($baselinePath, (@{ entries = $kept + @{ path = $Path; hash = $hash } } | ConvertTo-Json -Depth 5))
            }
            $true
        } -ModuleName DNS
    }

    AfterAll {
        Remove-Variable -Name machine, engineTestRealWrite, engineTestOld, engineTestNew -Scope Global -ErrorAction SilentlyContinue
    }

    Context "First switch from Acrylic" {
        It "Ends with openpathd serving and Acrylic disabled" {
            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            $result.Engine | Should -Be 'openpathd'
            Assert-EngineTestOn openpathd
            Read-EngineTestFile 'bin/openpathd.exe' | Should -Be $global:engineTestNew
            $record = Get-EngineTestRecord
            $record.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestNew)
            $record.lastFailure | Should -BeNullOrEmpty
            $global:machine.Worker | Should -Be 'Stopped'
            $global:machine.Ops | Should -Contain 'firewall-allow'
            @($global:machine.Reports).Count | Should -Be 0
            Should -Invoke Clear-OpenPathDnsClientCache -ModuleName DNS -Times 1 -Exactly
        }

        It "Keeps Acrylic able to boot until the gate has passed" {
            $null = Invoke-OpenPathDnsEngineEnsure

            $ops = @($global:machine.Ops)
            [array]::IndexOf($ops, 'starttype:AcrylicDNSProxySvc=Disabled') | Should -BeGreaterThan ([array]::IndexOf($ops, 'record:openpathd/stable'))
            [array]::IndexOf($ops, 'starttype:OpenPathAgentSvc=Automatic') | Should -BeLessThan ([array]::IndexOf($ops, 'starttype:AcrylicDNSProxySvc=Disabled'))
        }

        It "Records the integrity of the binary and of the scripts before the record" {
            Set-EngineTestBaseline -Relative @('lib/internal/AgentService.Build.ps1')
            Set-EngineTestFile 'lib/internal/DNS.AgentService.ps1' 'untracked'

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'

            Get-EngineTestBaselineHash 'lib/internal/DNS.AgentService.ps1' | Should -Be (Get-EngineTestHash 'untracked')
            Get-EngineTestBaselineHash 'bin/openpathd.exe' | Should -Be (Get-EngineTestHash $global:engineTestNew)
            $ops = @($global:machine.Ops)
            [array]::LastIndexOf($ops, 'integrity-entry') | Should -BeLessThan ([array]::IndexOf($ops, 'record:openpathd/stable'))
        }

        It "Does not switch when no anchor vouches for an untracked script" {
            Set-EngineTestBaseline -Relative @()
            Set-EngineTestFile 'lib/internal/AgentService.Build.ps1' 'a'
            Set-EngineTestFile 'lib/internal/DNS.AgentService.ps1' 'b'
            $global:machine.ScriptAnchor = $false

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-script-anchor-missing'
            Assert-EngineTestOn acrylic
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
        }

        It "Treats a refused integrity entry as a failed gate" {
            Set-EngineTestBaseline
            $global:machine.RefuseEntry = $true

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-integrity-refused'
            Assert-EngineTestOn acrylic
        }
    }

    Context "First update that brings openpathd" {
        It "Waits out the previous release's self-update and switches on the next cycle" {
            # What that updater leaves: a baseline of its own file list and the manifest of its run.
            Set-EngineTestBaseline -Relative @('lib/DNS.psm1')
            $metadata = Read-EngineTestFile 'agent/prebuilt/openpathd.prebuilt.json'
            Set-EngineTestFile 'data/agent-update/backups/run-1/manifest.json' (@{ files = @(
                        @{ path = 'agent/prebuilt/openpathd.exe'; sha256 = Get-EngineTestHash $global:engineTestNew }
                        @{ path = 'agent/prebuilt/openpathd.prebuilt.json'; sha256 = Get-EngineTestHash $metadata }
                    )
                } | ConvertTo-Json -Depth 5)
            foreach ($relative in 'lib/internal/AgentService.Build.ps1', 'lib/internal/DNS.AgentService.ps1') {
                Set-EngineTestFile $relative "content of $relative"
            }
            $unfinished = 'data/agent-update/update-journal.json', 'data/agent-update/backups/run-1/journal-intent.json'
            foreach ($file in $unfinished) { Set-EngineTestFile $file '{}' }

            (Invoke-OpenPathDnsEngineEnsure).ReasonCode | Should -Be 'dns-engine-update-pending'
            @($global:machine.Ops).Count | Should -Be 0
            Assert-EngineTestOn acrylic

            foreach ($file in $unfinished) { Remove-Item -LiteralPath (Get-EngineTestPath $file) }
            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'

            Assert-EngineTestOn openpathd
            Get-EngineTestBaselineHash 'bin/openpathd.exe' | Should -Be (Get-EngineTestHash $global:engineTestNew)
            foreach ($relative in 'lib/DNS.psm1', 'lib/internal/AgentService.Build.ps1', 'lib/internal/DNS.AgentService.ps1') {
                Get-EngineTestBaselineHash $relative | Should -Be (Get-EngineTestHash "content of $relative")
            }
        }
    }

    Context "Update of openpathd" {
        It "Replaces the binary and keeps the previous one" {
            New-EngineTestMachine -Engine openpathd

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn openpathd
            $global:machine.RunningBinary | Should -Be $global:engineTestNew
            Read-EngineTestFile 'bin/openpathd.prev.exe' | Should -Be $global:engineTestOld
            $record = Get-EngineTestRecord
            $record.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestNew)
            $record.previousSha256 | Should -Be (Get-EngineTestHash $global:engineTestOld)
            $global:machine.Ops | Should -Not -Contain 'starttype:OpenPathAgentSvc=Manual'
        }

        It "Changes nothing when the staged binary is the active one" {
            New-EngineTestMachine -Engine openpathd -Staged $global:engineTestOld

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Unchanged'
            @($global:machine.Ops).Count | Should -Be 0
        }
    }

    Context "Start types" {
        It "Converges a record that was committed before the start types" {
            New-EngineTestMachine -Engine openpathd -Staged $global:engineTestOld
            $global:machine.Services.AcrylicDNSProxySvc = @{ Status = 'Running'; StartType = 'Automatic' }
            $global:machine.Services.OpenPathAgentSvc = @{ Status = 'Stopped'; StartType = 'Manual' }
            $global:machine.Port = 'AcrylicService'

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Unchanged'

            Assert-EngineTestOn openpathd
        }

        It "Leaves a machine that never used openpathd alone" {
            New-EngineTestMachine -Staged ''
            $global:machine.Services.AcrylicDNSProxySvc.StartType = 'Manual'

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Skipped'

            @($global:machine.Ops).Count | Should -Be 0
        }
    }

    Context "Skips" {
        It "Skips while <Case>" -TestCases @(
            @{ Case = 'an update journal exists'; File = 'data/agent-update/update-journal.json'; Reason = 'dns-engine-update-pending' }
            @{ Case = 'an update recovery is recorded'; File = 'data/agent-update/recovery-state.json'; Reason = 'dns-engine-update-pending' }
            @{ Case = 'an update run is unfinished'; File = 'data/agent-update/backups/run-1/journal-intent.json'; Reason = 'dns-engine-update-pending' }
            @{ Case = 'a captive portal is active'; File = 'data/captive-portal-active.json'; Reason = 'dns-engine-captive-portal' }
            @{ Case = 'the installer has not finished'; File = 'data/config.json'; Content = '{"installState":"installing"}'; Reason = 'dns-engine-install-pending' }
            @{ Case = 'the installation failed'; File = 'data/config.json'; Content = '{"installState":"failed"}'; Reason = 'dns-engine-install-pending' }
        ) {
            param($Case, $File, $Content, $Reason)
            Set-EngineTestFile $File $(if ($Content) { $Content } else { '{}' })

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Skipped'
            $result.ReasonCode | Should -Be $Reason
            @($global:machine.Ops).Count | Should -Be 0
        }

        It "Skips a machine that has no whitelist yet" {
            Remove-Item -LiteralPath (Get-EngineTestPath 'data/whitelist.txt')

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Skipped'
            $result.ReasonCode | Should -Be 'dns-engine-no-whitelist'
            @($global:machine.Ops).Count | Should -Be 0
        }

        It "Switches once the installer has finished" {
            Set-EngineTestFile 'data/config.json' '{"installState":"complete"}'

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'
            Assert-EngineTestOn openpathd
        }

        It "Skips without a staged binary" {
            New-EngineTestMachine -Staged ''

            (Invoke-OpenPathDnsEngineEnsure).ReasonCode | Should -Be 'dns-engine-no-staged-binary'
        }

        It "Reports an unverified binary once and tries it again a day later" {
            Set-EngineTestFile 'agent/prebuilt/openpathd.prebuilt.json' '{"schemaVersion":1}'

            $first = Invoke-OpenPathDnsEngineEnsure
            $second = Invoke-OpenPathDnsEngineEnsure
            Set-EngineTestFailureAge -Hours 25
            $third = Invoke-OpenPathDnsEngineEnsure

            $first.Status | Should -Be 'Failed'
            $first.ReasonCode | Should -Be 'agent-service-metadata-incomplete'
            $second.ReasonCode | Should -Be 'dns-engine-recent-failure'
            $third.Status | Should -Be 'Failed'
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
            Assert-EngineTestOn acrylic
            $global:machine.Ops | Should -Not -Contain 'stop:AcrylicDNSProxySvc'
        }

        It "Is skipped when the locks are busy" {
            Mock Invoke-OpenPathEndpointLockScope { [pscustomobject]@{ Ran = $false; Outcome = 'lock_busy'; Result = $null } } -ModuleName DNS

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Skipped'
            $result.ReasonCode | Should -Be 'dns-engine-lock-busy'
            Should -Invoke Invoke-OpenPathEndpointLockScope -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                ($Lock -join ',') -eq 'AgentUpdate,UpdateCycle' -and $TimeoutMilliseconds -eq 60000
            }
        }

        It "Takes no lock when there is nothing to do" {
            New-EngineTestMachine -Engine openpathd -Staged $global:engineTestOld
            Mock Invoke-OpenPathEndpointLockScope { throw 'no lock expected' } -ModuleName DNS

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Unchanged'
        }
    }

    Context "A service that Windows is still deleting" {
        It "Retries a refused registration without holding it against the binary" {
            $global:machine.InstallError = 'openpathd: The specified service has been marked for deletion. (os error 1072)'

            $first = Invoke-OpenPathDnsEngineEnsure
            $second = Invoke-OpenPathDnsEngineEnsure

            foreach ($result in $first, $second) {
                $result.Status | Should -Be 'Failed'
                $result.ReasonCode | Should -Be 'dns-engine-service-delete-pending'
            }
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
            (Get-EngineTestRecord).lastFailure.reason | Should -Be 'dns-engine-service-delete-pending'
            Assert-EngineTestOn acrylic

            $global:machine.InstallError = ''
            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'
            Assert-EngineTestOn openpathd
        }

        It "Leaves Acrylic running while the old registration is marked for deletion" {
            $global:machine.Services['OpenPathAgentSvc'] = @{ Status = 'Stopped'; StartType = 'Manual' }
            Mock Test-OpenPathAgentServiceDeletePending { $true } -ModuleName DNS

            $first = Invoke-OpenPathDnsEngineEnsure
            $second = Invoke-OpenPathDnsEngineEnsure

            $first.ReasonCode | Should -Be 'dns-engine-service-delete-pending'
            $second.ReasonCode | Should -Be 'dns-engine-service-delete-pending'
            $global:machine.Ops | Should -Not -Contain 'stop:AcrylicDNSProxySvc'
            Assert-EngineTestOn acrylic
        }

        It "Keeps a day's wait for any other registration failure" {
            $global:machine.InstallError = 'openpathd: Access is denied. (os error 5)'

            $first = Invoke-OpenPathDnsEngineEnsure
            $second = Invoke-OpenPathDnsEngineEnsure

            $first.ReasonCode | Should -Be 'dns-engine-install-failed'
            $second.ReasonCode | Should -Be 'dns-engine-recent-failure'
            Assert-EngineTestOn acrylic
        }

        It "Reads the deletion mark from the service registry key" {
            Mock Get-ItemProperty { [pscustomobject]@{ DeleteFlag = 1 } } -ModuleName DNS -ParameterFilter { "$Path" -like '*\Services\OpenPathAgentSvc' }
            (& (Get-Module DNS) { Test-OpenPathAgentServiceDeletePending }) | Should -BeTrue

            Mock Get-ItemProperty { $null } -ModuleName DNS -ParameterFilter { "$Path" -like '*\Services\OpenPathAgentSvc' }
            (& (Get-Module DNS) { Test-OpenPathAgentServiceDeletePending }) | Should -BeFalse
        }
    }

    Context "Rehearsal" {
        It "Fails without stopping Acrylic when the rehearsal is <Rehearsal>" -TestCases @(
            @{ Rehearsal = 'broken' }
            @{ Rehearsal = 'timeout' }
            @{ Rehearsal = 'allowed-false' }
        ) {
            param($Rehearsal)
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = $Rehearsal

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-rehearsal-failed'
            Assert-EngineTestOn acrylic
            $global:machine.Ops | Should -Not -Contain 'stop:AcrylicDNSProxySvc'
            (Get-EngineTestRecord).lastFailure.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestNew)
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
        }

        It "Postpones when the current engine cannot resolve the name either" {
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = 'allowed-false'
            $global:machine.Network = $false

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Postponed'
            $result.ReasonCode | Should -Be 'dns-engine-network-unavailable'
            $record = Get-EngineTestRecord
            $record.lastFailure | Should -BeNullOrEmpty
            $record.postponedSince | Should -Not -BeNullOrEmpty
            @($global:machine.Reports).Count | Should -Be 0
            $global:machine.Ops | Should -Not -Contain 'stop:AcrylicDNSProxySvc'
        }

        It "Postpones an outage that Acrylic hides behind its cache" {
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = 'allowed-false'
            $global:machine.Network = $false
            $global:machine.Cached = @('allowed.example')

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Postponed' -Because ($global:machine.Logs -join "`n")
            (Get-EngineTestRecord).lastFailure | Should -BeNullOrEmpty
            $global:machine.Ops | Should -Not -Contain 'stop:AcrylicDNSProxySvc'
        }

        It "Still blames a bad binary when the network answers" {
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = 'allowed-false'
            $global:machine.Cached = @('allowed.example')

            $first = Invoke-OpenPathDnsEngineEnsure
            $second = Invoke-OpenPathDnsEngineEnsure

            $first.ReasonCode | Should -Be 'dns-engine-rehearsal-failed'
            $second.ReasonCode | Should -Be 'dns-engine-recent-failure'
        }

        It "Does not count an answer of the Windows client cache as network" {
            Set-EngineTestFile 'data/whitelist.txt' "# DESACTIVADO`n"
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = 'allowed-false'
            $global:machine.Network = $false
            $global:machine.ClientCached = @('allowed.example')

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Postponed'
            Should -Invoke Clear-OpenPathDnsClientCache -ModuleName DNS -Times 1 -Exactly
        }

        It "Asks the system resolver when the classroom is disabled" {
            Set-EngineTestFile 'data/whitelist.txt' "# DESACTIVADO`n"
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = 'allowed-false'

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Failed'

            Should -Invoke Resolve-DnsName -ModuleName DNS -ParameterFilter { $Name -eq 'allowed.example' }
        }

        It "Reports a postponement of more than a day, once a day" {
            $global:machine.Behaviour[$global:engineTestNew].Rehearsal = 'allowed-false'
            $global:machine.Network = $false
            $null = Invoke-OpenPathDnsEngineEnsure
            $record = Get-EngineTestRecord
            $record.postponedSince = [DateTime]::UtcNow.AddHours(-25).ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)
            Set-EngineTestFile 'data/dns-engine.json' ($record | ConvertTo-Json -Depth 5)

            $null = Invoke-OpenPathDnsEngineEnsure
            $null = Invoke-OpenPathDnsEngineEnsure

            @($global:machine.Reports) | Should -Be @('dns_engine_switch_postponed')
        }
    }

    Context "Another program on TCP port 53" {
        It "Stops nothing, reports once and switches when the port is free" {
            $global:machine.Tcp53Holder = 'dns-tool'

            $first = Invoke-OpenPathDnsEngineEnsure
            $second = Invoke-OpenPathDnsEngineEnsure

            foreach ($result in $first, $second) {
                $result.Status | Should -Be 'Failed'
                $result.ReasonCode | Should -Be 'dns-engine-tcp53-busy'
            }
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
            $global:machine.Ops | Should -Not -Contain 'stop:AcrylicDNSProxySvc'
            Assert-EngineTestOn acrylic

            $global:machine.Tcp53Holder = ''
            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'
            Assert-EngineTestOn openpathd
        }

        It "Does not take Acrylic for another program" {
            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")

            Should -Invoke Get-NetTCPConnection -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                $LocalAddress -eq '127.0.0.1' -and $LocalPort -eq 53 -and "$State" -eq 'Listen'
            }
        }

        It "Goes on when <Case>" -TestCases @(
            @{ Case = 'nobody listens on TCP'; Lookup = { throw (New-OpenPathTestNoUdpEndpointError) } }
            @{ Case = 'the connections cannot be read'; Lookup = { throw 'access denied' } }
            @{ Case = 'the process has just ended'; Lookup = { [pscustomobject]@{ OwningProcess = 55 } } }
        ) {
            param($Case, $Lookup)
            Mock Get-NetTCPConnection $Lookup -ModuleName DNS
            Mock Get-Process { throw 'no process with that id' } -ModuleName DNS -ParameterFilter { "$Id" -eq '55' }

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
        }

        It "Is not checked while openpathd itself holds the port" {
            New-EngineTestMachine -Engine openpathd

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")

            $global:machine.RunningBinary | Should -Be $global:engineTestNew
        }
    }

    Context "Another program that takes UDP port 53 when Acrylic stops" {
        It "Returns to Acrylic without starting openpathd" {
            $global:machine.PortTaker = 'dns-tool'

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-port53-taken'
            # Windows would restart it again and again, also after the undo.
            $global:machine.Ops | Should -Not -Contain 'start:OpenPathAgentSvc'
            Assert-EngineTestOn acrylic
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
            (Invoke-OpenPathDnsEngineEnsure).ReasonCode | Should -Be 'dns-engine-recent-failure'
        }
    }

    Context "The port between the two engines" {
        It "Does not ask Windows who owns a free port while there is no DNS" {
            # Get-NetUDPEndpoint took up to 6 seconds at this point on Windows 10.
            Mock Get-NetUDPEndpoint { $global:machine.Ops.Add('port-owner'); Get-EngineTestListener } -ModuleName DNS

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")

            $ops = @($global:machine.Ops)
            $gap = $ops[$ops.IndexOf('stop:AcrylicDNSProxySvc')..$ops.IndexOf('start:OpenPathAgentSvc')]
            $gap | Should -Not -Contain 'port-owner'
        }
    }

    Context "Acrylic that is Running before it holds port 53" {
        It "Completes the undo and starts the worker" {
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false
            $global:machine.AcrylicBindsAtLook = 3

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.ReasonCode | Should -Be 'dns-engine-gate-policy'
            Assert-EngineTestOn acrylic
            Assert-EngineTestWorkerStartedAfterRecord
            @($global:machine.Logs | Where-Object { $_ -like 'ERROR*' }).Count | Should -Be 0
        }

        It "Falls back to it instead of to a broken openpathd" {
            New-EngineTestMachine -Engine openpathd -Staged ''
            $global:machine.Services.OpenPathAgentSvc.Status = 'Stopped'
            $global:machine.Port = ''
            $global:machine.Behaviour[$global:engineTestOld].Start = $false
            $global:machine.AcrylicBindsAtLook = 3

            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down'

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn acrylic
        }

        It "Fails the check <Reason> after ten looks when <Case>" -TestCases @(
            @{ Case = 'it never binds'; Binds = 1000; Answers = $true; Reason = 'port53' }
            @{ Case = 'it binds and never answers'; Binds = 3; Answers = $false; Reason = 'control-query' }
        ) {
            param($Case, $Binds, $Answers, $Reason)
            $global:machine.AcrylicBindsAtLook = $Binds
            $global:machine.AcrylicAnswers = $Answers
            $global:machine.Services.AcrylicDNSProxySvc.Status = 'Stopped'
            $global:machine.Port = ''
            Start-EngineTestService 'AcrylicDNSProxySvc'

            $check = InModuleScope DNS -Parameters @{ Root = $global:machine.Root } {
                param($Root)
                Test-OpenPathDnsEngineServing -Root $Root -Engine acrylic
            }

            $check | Should -Be $Reason
            Should -Invoke Get-NetUDPEndpoint -ModuleName DNS -Times 10 -Exactly
        }
    }

    Context "Gate" {
        It "Returns to Acrylic when <Case>" -TestCases @(
            @{ Case = 'the service does not start'; Property = 'Start'; Reason = 'dns-engine-start-failed' }
            @{ Case = 'the control query is not answered'; Property = 'Answers'; Reason = 'dns-engine-start-failed' }
            @{ Case = 'an unlisted name is answered'; Property = 'RefusesUnlisted'; Reason = 'dns-engine-gate-unlisted' }
            @{ Case = 'the policy is not confirmed'; Property = 'Policy'; Reason = 'dns-engine-gate-policy' }
        ) {
            param($Case, $Property, $Reason)
            $global:machine.Behaviour[$global:engineTestNew][$Property] = $false

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be $Reason
            Assert-EngineTestOn acrylic
            Assert-EngineTestWorkerStartedAfterRecord
            (Get-EngineTestRecord).lastFailure.reason | Should -Be $Reason
            (Get-EngineTestRecord).lastFailure.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestNew)
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
        }

        It "Switches with an unreachable reload pipe when the policy is confirmed" {
            $global:machine.Behaviour[$global:engineTestNew].Reload = $false

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")

            Assert-EngineTestOn openpathd
            @($global:machine.Logs | Where-Object { $_ -like 'WARN*reload*' }).Count | Should -Be 1
        }

        It "Undoes the switch when neither the pipe nor the state file confirms the policy" {
            $global:machine.Behaviour[$global:engineTestNew].Reload = $false
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false

            (Invoke-OpenPathDnsEngineEnsure).ReasonCode | Should -Be 'dns-engine-gate-policy'

            Assert-EngineTestOn acrylic
        }

        It "Returns to Acrylic when openpathd runs but another process owns port 53" {
            Mock Get-Process {
                [pscustomobject]@{ ProcessName = if ($global:machine.Port -eq 'openpathd') { 'dns' } else { $global:machine.Port } }
            } -ModuleName DNS

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.ReasonCode | Should -Be 'dns-engine-gate-port53'
            Assert-EngineTestOn acrylic
        }

        It "Fails when Acrylic does not stop and keeps port 53" {
            $global:machine.Unstoppable = @('AcrylicDNSProxySvc')

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-stop-failed'
            Assert-EngineTestOn acrylic
        }

        It "Does not require the unlisted check in a disabled classroom" {
            Set-EngineTestFile 'data/whitelist.txt' "# DESACTIVADO`n"
            $global:machine.Behaviour[$global:engineTestNew].RefusesUnlisted = $false

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'
        }

        It "Does not require the unlisted check while the DNS failure mode is open" {
            Set-EngineTestFile 'data/dns-failure-mode.json' '{"mode":"open"}'
            $global:machine.Behaviour[$global:engineTestNew].RefusesUnlisted = $false

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'
        }

        It "Returns an update to the previous binary when the new one fails" {
            New-EngineTestMachine -Engine openpathd
            Set-EngineTestBaseline
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            Assert-EngineTestOn openpathd
            $global:machine.RunningBinary | Should -Be $global:engineTestOld
            (Get-EngineTestRecord).binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestOld)
            Get-EngineTestBaselineHash 'bin/openpathd.exe' | Should -Be (Get-EngineTestHash $global:engineTestOld)
        }

        It "Counts a network that only fails through openpathd as a failure" {
            $global:machine.Behaviour[$global:engineTestNew].Allowed = $false

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-gate-network'
            Assert-EngineTestOn acrylic
        }

        It "Postpones when the network is lost after the cut" {
            Mock Invoke-OpenPathAgentServiceCommand {
                Invoke-EngineTestCommand -FilePath $FilePath -Arguments $Arguments
                if ($Arguments[0] -eq '--swap-service-binary') { $global:machine.Network = $false }
            } -ModuleName DNS

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Postponed'
            Assert-EngineTestOn acrylic
            (Get-EngineTestRecord).lastFailure | Should -BeNullOrEmpty
            @($global:machine.Reports).Count | Should -Be 0
        }
    }

    Context "Return to Acrylic" {
        BeforeEach {
            New-EngineTestMachine -Engine openpathd -Staged ''
            & (Get-Module DNS) { $script:OpenPathDesiredDnsEngine = 'acrylic' }
        }
        AfterEach { & (Get-Module DNS) { $script:OpenPathDesiredDnsEngine = 'openpathd' } }

        It "Switches back and reports it" {
            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn acrylic
            $global:machine.Hosts | Should -Be @('allowed.example')
            Assert-EngineTestWorkerStartedAfterRecord
            @($global:machine.Reports) | Should -Be @('dns_engine_returned_to_acrylic')
        }

        It "Renders only the control domains in stale fail-safe" {
            Set-EngineTestFile 'data/stale-failsafe-state.json' '{}'

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'

            $global:machine.Hosts | Should -Be @('api.example', 'control.example')
        }

        It "Keeps the Acrylic hosts in a disabled classroom" {
            Set-EngineTestFile 'data/whitelist.txt' "# DESACTIVADO`n"

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'

            $global:machine.Ops | Should -Not -Contain 'render-hosts'
            Assert-EngineTestOn acrylic
        }

        It "Stays on openpathd when Acrylic does not answer" {
            $global:machine.AcrylicAnswers = $false

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            Assert-EngineTestOn openpathd
            (Get-EngineTestRecord).lastFailure.binarySha256 | Should -Be 'acrylic'
        }
    }

    Context "Return to Acrylic before an older build" {
        # The caller, a self-update, already holds the AgentUpdate lock.
        BeforeEach { New-EngineTestMachine -Engine openpathd }

        It "Hands port 53 to Acrylic and leaves the next cycle free to switch again" {
            $result = Invoke-OpenPathDnsEngineReturnToAcrylic

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            $result.Engine | Should -Be 'acrylic'
            Assert-EngineTestOn acrylic
            Assert-EngineTestWorkerStartedAfterRecord
            $global:machine.Hosts | Should -Be @('allowed.example')
            @($global:machine.Reports) | Should -Be @('dns_engine_returned_to_acrylic')
            (Get-EngineTestRecord).lastFailure | Should -BeNullOrEmpty

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Switched'
            Assert-EngineTestOn openpathd
        }

        It "Leaves openpathd serving when Acrylic cannot take over" {
            $global:machine.AcrylicAnswers = $false

            $result = Invoke-OpenPathDnsEngineReturnToAcrylic

            $result.Status | Should -Be 'Failed'
            $result.Engine | Should -Be 'openpathd'
            Assert-EngineTestOn openpathd
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
        }

        It "Settles a switch cut while <Active> was the engine" -TestCases @(
            @{ Active = 'openpathd'; Status = 'Switched' }
            @{ Active = 'acrylic'; Status = 'Unchanged' }
        ) {
            param($Active, $Status)
            Set-EngineTestFile 'data/dns-engine.json' (@{
                    activeEngine = $Active; phase = 'switching'; binarySha256 = Get-EngineTestHash $global:engineTestOld
                } | ConvertTo-Json)

            $result = Invoke-OpenPathDnsEngineReturnToAcrylic

            $result.Status | Should -Be $Status -Because ($global:machine.Logs -join "`n")
            $result.Engine | Should -Be 'acrylic'
            Assert-EngineTestOn acrylic
        }

        It "Leaves the engine alone while a captive portal is active" {
            Set-EngineTestFile 'data/captive-portal-active.json' '{}'

            $result = Invoke-OpenPathDnsEngineReturnToAcrylic

            $result.Status | Should -Be 'Skipped'
            $result.ReasonCode | Should -Be 'dns-engine-captive-portal'
            @($global:machine.Ops).Count | Should -Be 0
            Assert-EngineTestOn openpathd
        }

        It "Takes only the update cycle lock and gives up when it stays busy" {
            Mock Invoke-OpenPathEndpointLockScope { [pscustomobject]@{ Ran = $false; Outcome = 'lock_busy'; Result = $null } } -ModuleName DNS

            $result = Invoke-OpenPathDnsEngineReturnToAcrylic

            $result.Status | Should -Be 'Skipped'
            $result.ReasonCode | Should -Be 'dns-engine-lock-busy'
            @($global:machine.Ops).Count | Should -Be 0
            Should -Invoke Invoke-OpenPathEndpointLockScope -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                ($Lock -join ',') -eq 'UpdateCycle' -and $TimeoutMilliseconds -eq 120000
            }
        }

        It "Never throws" {
            Mock Invoke-OpenPathEndpointLockScope { throw 'no mutex today' } -ModuleName DNS

            $result = Invoke-OpenPathDnsEngineReturnToAcrylic

            $result.Status | Should -Be 'Failed'
            $result.ReasonCode | Should -Be 'dns-engine-error'
        }
    }

    Context "Interrupted switch" {
        It "Keeps DNS and converges after a <Cut> at every step: <Scenario>" -TestCases @(
            foreach ($scenario in 'first switch', 'openpathd update', 'return to Acrylic',
                'failed first switch', 'failed openpathd update', 'failed return to Acrylic', 'half-committed switch') {
                foreach ($cut in 'killed process', 'power cut') { @{ Scenario = $scenario; Cut = $cut } }
            }
        ) {
            param($Scenario, $Cut)

            $newMachine = {
                switch -Wildcard ($Scenario) {
                    '*first switch' { New-EngineTestMachine; Set-EngineTestBaseline }
                    '*openpathd update' { New-EngineTestMachine -Engine openpathd; Set-EngineTestBaseline }
                    '*return to Acrylic' { New-EngineTestMachine -Engine openpathd -Staged ''; Set-EngineTestBaseline }
                    'half-committed switch' {
                        New-EngineTestMachine -Engine openpathd -Staged $global:engineTestOld
                        $global:machine.Services.AcrylicDNSProxySvc = @{ Status = 'Running'; StartType = 'Automatic' }
                        $global:machine.Services.OpenPathAgentSvc = @{ Status = 'Stopped'; StartType = 'Manual' }
                        $global:machine.Port = 'AcrylicService'
                    }
                }
                # The failing runs also cut every step of the way back.
                if ($Scenario -eq 'failed return to Acrylic') { $global:machine.AcrylicAnswers = $false }
                elseif ($Scenario -like 'failed *') { $global:machine.Behaviour[$global:engineTestNew].Policy = $false }
            }
            if ($Scenario -like '*return to Acrylic') { & (Get-Module DNS) { $script:OpenPathDesiredDnsEngine = 'acrylic' } }
            try {
                . $newMachine
                $expected = if ($Scenario -like 'failed *') { 'Failed' } elseif ($Scenario -eq 'half-committed switch') { 'Unchanged' } else { 'Switched' }
                (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be $expected
                $steps = $global:machine.Ops.Count
                $newEngine = (Get-EngineTestRecord).activeEngine
                $oldEngine = if ($Scenario -like '*first switch') { 'acrylic' } else { 'openpathd' }

                foreach ($step in 1..$steps) {
                    foreach ($resume in 'ensure', 'recovery') {
                        . $newMachine
                        $global:machine.KillAt = $step
                        $null = Invoke-OpenPathDnsEngineEnsure
                        $at = "step $step ($($global:machine.Ops[$step - 1]))"
                        $interrupted = Get-EngineTestSummary
                        if ($env:OPENPATH_ENGINE_STEP_TABLE -and $resume -eq 'ensure' -and $Cut -eq 'killed process') {
                            Add-Content -LiteralPath $env:OPENPATH_ENGINE_STEP_TABLE -Value "| $Scenario | $step | $($global:machine.Ops[$step - 1]) | $interrupted |"
                        }
                        Revive-EngineTestMachine
                        if ($Cut -eq 'power cut') {
                            Restart-EngineTestMachine
                            $global:machine.Port | Should -Not -BeNullOrEmpty -Because "DNS must be served after a reboot at $at : $interrupted"
                        }

                        if ($resume -eq 'recovery') {
                            $null = Invoke-OpenPathDnsEngineRecovery
                            (Get-EngineTestRecord).phase | Should -Not -Be 'switching' -Because "$at : $interrupted"
                        }
                        $null = Invoke-OpenPathDnsEngineEnsure

                        $record = Get-EngineTestRecord
                        $engine = if ($record) { $record.activeEngine } else { 'acrylic' }
                        $engine | Should -BeIn @($oldEngine, $newEngine) -Because "$at : $interrupted"
                        try { Assert-EngineTestOn $engine }
                        catch { throw "$Scenario, $Cut, $resume after $at ($interrupted) ended as $(Get-EngineTestSummary): $_" }
                        if ($engine -eq 'openpathd') {
                            $running = Get-EngineTestHash $global:machine.RunningBinary
                            $running | Should -Be $record.binarySha256 -Because "$at : the record names the running binary"
                        }
                    }
                }
            }
            finally {
                & (Get-Module DNS) { $script:OpenPathDesiredDnsEngine = 'openpathd' }
            }
        }

        It "Counts the interrupted switch as a failure of that binary" {
            $global:machine.KillAt = 0
            $null = Invoke-OpenPathDnsEngineEnsure
            $killAt = [array]::IndexOf(@($global:machine.Ops), 'stop:AcrylicDNSProxySvc') + 1
            New-EngineTestMachine
            $global:machine.KillAt = $killAt
            $null = Invoke-OpenPathDnsEngineEnsure
            Revive-EngineTestMachine

            $recovery = Invoke-OpenPathDnsEngineRecovery
            $again = Invoke-OpenPathDnsEngineEnsure

            $recovery.Engine | Should -Be 'acrylic'
            $again.ReasonCode | Should -Be 'dns-engine-recent-failure'
            (Get-EngineTestRecord).lastFailure.reason | Should -Be 'switch_interrupted'
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
            Assert-EngineTestOn acrylic
        }

        It "Recovers with a configuration that cannot be read" {
            Set-EngineTestFile 'data/dns-engine.json' '{"activeEngine":"acrylic","phase":"switching"}'
            Mock Get-OpenPathConfig { throw 'corrupt config' } -ModuleName DNS

            $null = Invoke-OpenPathDnsEngineRecovery

            Assert-EngineTestOn acrylic
        }

        It "Starts Acrylic again even when openpathd does not stop" {
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false
            $global:machine.Unstoppable = @('OpenPathAgentSvc')

            $null = Invoke-OpenPathDnsEngineEnsure

            $global:machine.Services.AcrylicDNSProxySvc.Status | Should -Be 'Running'
            $global:machine.Services.AcrylicDNSProxySvc.StartType | Should -Be 'Automatic'
            $global:machine.Services.OpenPathAgentSvc.StartType | Should -Be 'Manual'
        }

        It "Ends an openpathd that hangs while stopping" {
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false
            $global:machine.Hung = $true

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.ReasonCode | Should -Be 'dns-engine-gate-policy'
            $global:machine.Ops | Should -Contain 'kill:openpathd'
            Assert-EngineTestOn acrylic
        }

        It "Recovery does nothing while no switch is in progress" {
            $result = Invoke-OpenPathDnsEngineRecovery

            $result.Status | Should -Be 'Unchanged'
            @($global:machine.Ops).Count | Should -Be 0
        }

        It "Recovery does not wait for a lock" {
            Set-EngineTestFile 'data/dns-engine.json' '{"activeEngine":"acrylic","phase":"switching"}'
            Mock Invoke-OpenPathEndpointLockScope { [pscustomobject]@{ Ran = $false; Outcome = 'lock_busy'; Result = $null } } -ModuleName DNS

            (Invoke-OpenPathDnsEngineRecovery).ReasonCode | Should -Be 'dns-engine-lock-busy'

            Should -Invoke Invoke-OpenPathEndpointLockScope -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $TimeoutMilliseconds -eq 0 }
        }

        It "Recovers a swap cut between its two renames" {
            New-EngineTestMachine -Engine openpathd
            Move-EngineTestFile -Source (Get-EngineTestPath 'bin/openpathd.exe') -Destination (Get-EngineTestPath 'bin/openpathd.prev.exe')
            Set-EngineTestFile 'data/dns-engine.json' (@{
                    activeEngine = 'openpathd'; phase = 'switching'; binarySha256 = Get-EngineTestHash $global:engineTestOld
                } | ConvertTo-Json)
            Restart-EngineTestMachine

            $null = Invoke-OpenPathDnsEngineRecovery

            Assert-EngineTestOn openpathd
            $global:machine.RunningBinary | Should -Be $global:engineTestOld
        }

        It "Still starts openpathd when the restore command cannot run" {
            New-EngineTestMachine -Engine openpathd
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false
            Mock Invoke-OpenPathAgentServiceCommand {
                if ($Arguments -contains '--restore') { throw 'blocked by policy' }
                Invoke-EngineTestCommand -FilePath $FilePath -Arguments $Arguments
            } -ModuleName DNS

            (Invoke-OpenPathDnsEngineEnsure).Status | Should -Be 'Failed'

            "$($global:machine.Services.OpenPathAgentSvc.Status)/$($global:machine.Services.OpenPathAgentSvc.StartType)" | Should -Be 'Running/Automatic'
            (Get-EngineTestRecord).phase | Should -Be 'stable'
            $global:machine.Port | Should -Be 'openpathd'
        }

        It "Never runs a previous binary with an unknown hash" {
            New-EngineTestMachine -Engine openpathd
            Set-EngineTestFile 'bin/openpathd.exe' $global:engineTestNew
            Set-EngineTestFile 'bin/openpathd.prev.exe' 'MZ-something-else'
            Set-EngineTestFile 'data/dns-engine.json' (@{
                    activeEngine = 'openpathd'; phase = 'switching'; binarySha256 = Get-EngineTestHash $global:engineTestOld
                } | ConvertTo-Json)

            $result = Invoke-OpenPathDnsEngineRecovery

            $result.Status | Should -Be 'Failed'
            Read-EngineTestFile 'bin/openpathd.exe' | Should -Be $global:engineTestNew
            $record = Get-EngineTestRecord
            "$($record.activeEngine)/$($record.phase)" | Should -Be 'openpathd/stable'
            $global:machine.Services.OpenPathAgentSvc.StartType | Should -Be 'Automatic'
            @($global:machine.Logs | Where-Object { $_ -like 'ERROR*' }).Count | Should -BeGreaterThan 0
        }

        It "Writes the old engine even when the undo fails" {
            New-EngineTestMachine -Engine openpathd
            $global:machine.Behaviour[$global:engineTestNew].Policy = $false
            $global:machine.RestoreFails = $true

            $result = Invoke-OpenPathDnsEngineEnsure

            $result.Status | Should -Be 'Failed'
            $record = Get-EngineTestRecord
            "$($record.activeEngine)/$($record.phase)" | Should -Be 'openpathd/stable'
            $global:machine.Services.OpenPathAgentSvc.StartType | Should -Be 'Automatic'
            @($global:machine.Logs | Where-Object { $_ -like 'ERROR*' }).Count | Should -BeGreaterThan 0
        }
    }

    Context "Fallback" {
        BeforeEach {
            New-EngineTestMachine -Engine openpathd -Staged $global:engineTestNew
            Set-EngineTestFile 'bin/openpathd.exe' $global:engineTestNew
            Set-EngineTestFile 'bin/openpathd.prev.exe' $global:engineTestOld
            Set-EngineTestFile 'data/dns-engine.json' (@{
                    activeEngine = 'openpathd'; phase = 'stable'
                    binarySha256 = Get-EngineTestHash $global:engineTestNew
                    previousSha256 = Get-EngineTestHash $global:engineTestOld
                } | ConvertTo-Json)
            $global:machine.Services.OpenPathAgentSvc.Status = 'Stopped'
            $global:machine.Port = ''
            $global:machine.Behaviour[$global:engineTestNew].Start = $false
        }

        It "Goes back to the previous binary first" {
            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down'

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn openpathd
            $global:machine.RunningBinary | Should -Be $global:engineTestOld
            $record = Get-EngineTestRecord
            $record.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestOld)
            $record.lastFailure.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestNew)
            (Invoke-OpenPathDnsEngineEnsure).ReasonCode | Should -Be 'dns-engine-recent-failure'
        }

        It "Sees a dead openpathd as down and repairs it with <Case>" -TestCases @(
            @{ Case = 'the previous binary'; HasPrevious = $true; Engine = 'openpathd' }
            @{ Case = 'Acrylic when there is no previous binary'; HasPrevious = $false; Engine = 'acrylic' }
        ) {
            param($Case, $HasPrevious, $Engine)
            if (-not $HasPrevious) { Remove-Item -LiteralPath (Get-EngineTestPath 'bin/openpathd.prev.exe') }
            Mock Test-AcrylicInstalled { $true } -ModuleName DNS

            $state = Get-OpenPathDnsProxyState
            $state.State | Should -Be 'service-down' -Because ($global:machine.Logs -join "`n")
            $class = Get-OpenPathDnsFailureClass -ProxyState $state -LocalResolutionHealthy $false
            $class | Should -Be 'dns_proxy_down'
            $result = Invoke-OpenPathDnsProxyRepair -FailureClass $class

            $result.Repaired | Should -BeTrue -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn $Engine
            if ($HasPrevious) { $global:machine.RunningBinary | Should -Be $global:engineTestOld }
        }

        It "Replaces an openpathd that hangs with port 53" {
            $global:machine.Behaviour[$global:engineTestNew].Start = $true
            $global:machine.Behaviour[$global:engineTestNew].Answers = $false
            Start-EngineTestService 'OpenPathAgentSvc'
            $global:machine.Hung = $true

            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down'

            $result.Status | Should -Be 'Switched' -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn openpathd
            $global:machine.RunningBinary | Should -Be $global:engineTestOld
        }

        It "Goes to Acrylic when <Case>" -TestCases @(
            @{ Case = 'the previous binary does not start either'; Broken = $true }
            @{ Case = 'the previous binary is not the recorded one'; Broken = $false }
        ) {
            param($Case, $Broken)
            if ($Broken) { $global:machine.Behaviour[$global:engineTestOld].Start = $false }
            else { Set-EngineTestFile 'bin/openpathd.prev.exe' 'MZ-something-else' }

            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down'

            $result.Status | Should -Be 'Switched'
            $result.Engine | Should -Be 'acrylic'
            Assert-EngineTestOn acrylic
            Assert-EngineTestWorkerStartedAfterRecord
            (Get-EngineTestRecord).lastFailure.binarySha256 | Should -Be (Get-EngineTestHash $global:engineTestNew)
            @($global:machine.Reports) | Should -Be @('dns_engine_returned_to_acrylic')
        }

        It "Reports failure when there is no way back" {
            $global:machine.Behaviour[$global:engineTestOld].Start = $false
            $global:machine.Services.AcrylicDNSProxySvc = $null
            Mock Get-AcrylicPath { $null } -ModuleName DNS

            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down'

            $result.Status | Should -Be 'Failed'
            $record = Get-EngineTestRecord
            "$($record.activeEngine)/$($record.phase)" | Should -Be 'openpathd/stable'
            $global:machine.Services.OpenPathAgentSvc.StartType | Should -Be 'Automatic'
            @($global:machine.Reports) | Should -Be @('dns_engine_switch_failed')
        }

        It "Changes no engine for a process that took port 53" {
            $global:machine.Port = 'dns'

            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_port_conflict'

            $result.Status | Should -Be 'Skipped'
            @($global:machine.Ops).Count | Should -Be 0
        }

        It "Stops a stray Acrylic instead of changing engine" {
            $global:machine.Behaviour[$global:engineTestNew].Start = $true
            $global:machine.Services.AcrylicDNSProxySvc = @{ Status = 'Running'; StartType = 'Automatic' }
            $global:machine.Port = 'AcrylicService'

            $result = Invoke-OpenPathDnsEngineFallback -Reason 'dns_port_conflict'

            $result.Status | Should -Be 'Unchanged'
            Assert-EngineTestOn openpathd
        }

        It "Takes port 53 back from an Acrylic that a cut switch left starting at boot" {
            # Record committed, start types not yet changed, then a reboot.
            $global:machine.Behaviour[$global:engineTestNew].Start = $true
            $global:machine.Services.AcrylicDNSProxySvc = @{ Status = 'Stopped'; StartType = 'Automatic' }
            $global:machine.Services.OpenPathAgentSvc = @{ Status = 'Stopped'; StartType = 'Manual' }
            Restart-EngineTestMachine
            Start-EngineTestService 'OpenPathAgentSvc'
            $global:machine.Port | Should -Be 'AcrylicService'
            Mock Test-AcrylicInstalled { $true } -ModuleName DNS

            $class = Get-OpenPathDnsFailureClass -ProxyState (Get-OpenPathDnsProxyState)
            $class | Should -Be 'dns_port_conflict'
            $result = Invoke-OpenPathDnsProxyRepair -FailureClass $class

            $result.Repaired | Should -BeTrue -Because ($global:machine.Logs -join "`n")
            Assert-EngineTestOn openpathd
        }

        It "Keeps DNS and converges after a cut at every step" {
            (Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down').Status | Should -Be 'Switched'
            $steps = $global:machine.Ops.Count
            foreach ($step in 1..$steps) {
                New-EngineTestMachine -Engine openpathd -Staged ''
                Set-EngineTestFile 'bin/openpathd.exe' $global:engineTestNew
                Set-EngineTestFile 'bin/openpathd.prev.exe' $global:engineTestOld
                Set-EngineTestFile 'data/dns-engine.json' (@{
                        activeEngine = 'openpathd'; phase = 'stable'
                        binarySha256 = Get-EngineTestHash $global:engineTestNew
                        previousSha256 = Get-EngineTestHash $global:engineTestOld
                    } | ConvertTo-Json)
                $global:machine.Services.OpenPathAgentSvc.Status = 'Stopped'
                $global:machine.Port = ''
                $global:machine.Behaviour[$global:engineTestNew].Start = $false
                $global:machine.KillAt = $step
                $null = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down'
                $interrupted = "step $step ($($global:machine.Ops[$step - 1])): $(Get-EngineTestSummary)"
                if ($env:OPENPATH_ENGINE_STEP_TABLE) {
                    Add-Content -LiteralPath $env:OPENPATH_ENGINE_STEP_TABLE -Value "| fallback | $step | $($global:machine.Ops[$step - 1]) | $(Get-EngineTestSummary) |"
                }
                Revive-EngineTestMachine

                $null = Invoke-OpenPathDnsEngineRecovery
                (Get-EngineTestRecord).phase | Should -Be 'stable' -Because $interrupted
                # The watchdog asks again while the service does not run.
                if (-not $global:machine.Port) { $null = Invoke-OpenPathDnsEngineFallback -Reason 'dns_proxy_down' }

                $global:machine.Port | Should -Not -BeNullOrEmpty -Because $interrupted
                Assert-EngineTestOn (Get-EngineTestRecord).activeEngine
            }
        }
    }
}

Describe "DNS engine switch probes" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot "..\lib\DNS.psm1") -Force -Global -ErrorAction Stop
    }

    It "Returns the response code and answer count of a DNS reply" {
        $server = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
        $port = $server.Client.LocalEndPoint.Port
        $reply = $server.ReceiveAsync()
        $job = [powershell]::Create()
        $null = $job.AddScript({
                param($server, $reply)
                if (-not $reply.Wait(5000)) { return }
                $packet = $reply.Result.Buffer
                $packet[2] = 0x81; $packet[3] = 0x83; $packet[7] = 0x02
                $null = $server.Send($packet, $packet.Length, $reply.Result.RemoteEndPoint)
            }).AddArgument($server).AddArgument($reply)
        $handle = $job.BeginInvoke()
        try {
            $answer = InModuleScope DNS -Parameters @{ Port = $port } {
                param($Port)
                Invoke-OpenPathDnsQuery -Name 'a.example' -Port $Port -TimeoutSeconds 3
            }

            $answer.Rcode | Should -Be 3
            $answer.Answers | Should -Be 2
        }
        finally {
            $null = $job.EndInvoke($handle)
            $job.Dispose()
            $server.Dispose()
        }
    }

    It "Asks for the record type <Type>" -TestCases @(
        @{ Type = 1; Parameters = @{}; Bytes = @(0, 1) }
        @{ Type = 65; Parameters = @{ QueryType = 65 }; Bytes = @(0, 65) }
        @{ Type = 257; Parameters = @{ QueryType = 257 }; Bytes = @(1, 1) }
    ) {
        param($Type, $Parameters, $Bytes)
        $server = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
        try {
            $received = $server.ReceiveAsync()

            $null = InModuleScope DNS -Parameters @{ Port = $server.Client.LocalEndPoint.Port; Extra = $Parameters } {
                param($Port, $Extra)
                Invoke-OpenPathDnsQuery -Name 'a.example' -Port $Port -TimeoutSeconds 1 @Extra
            }

            $received.Wait(5000) | Should -BeTrue
            $expected = [byte[]](@(0x4F, 0x50, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0, 1) + [byte[]][char[]]'a' +
                @(7) + [byte[]][char[]]'example' + @(0) + $Bytes + @(0, 1))
            ($received.Result.Buffer -join ',') | Should -Be ($expected -join ',')
        }
        finally { $server.Dispose() }
    }

    It "Says whether the UDP port is free and does not keep it" {
        $holder = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
        $port = $holder.Client.LocalEndPoint.Port
        $probe = { param($Port) Test-OpenPathDnsEngineUdpPortFree -Port $Port }
        try {
            InModuleScope DNS -Parameters @{ Port = $port } $probe | Should -BeFalse
        }
        finally { $holder.Dispose() }

        InModuleScope DNS -Parameters @{ Port = $port } $probe | Should -BeTrue
        InModuleScope DNS -Parameters @{ Port = $port } $probe | Should -BeTrue
    }

    It "Returns nothing when no one answers" {
        $silent = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
        try {
            InModuleScope DNS -Parameters @{ Port = $silent.Client.LocalEndPoint.Port } {
                param($Port)
                Invoke-OpenPathDnsQuery -Name 'a.example' -Port $Port -TimeoutSeconds 1
            } | Should -BeNullOrEmpty
        }
        finally { $silent.Dispose() }
    }

    It "Captures the output and exit code of the openpathd command" {
        $shell = (Get-Process -Id $PID).Path

        $result = InModuleScope DNS -Parameters @{ Shell = $shell } {
            param($Shell)
            Invoke-OpenPathAgentServiceCommand -FilePath $Shell -Arguments @('-NoProfile', '-Command', '"out put"; exit 10') -TimeoutSeconds 60
        }

        $result.Completed | Should -BeTrue
        $result.ExitCode | Should -Be 10
        $result.Output.Trim() | Should -Be 'out put'
    }

    It "Kills a command that exceeds its time limit" {
        $shell = (Get-Process -Id $PID).Path
        $watch = [System.Diagnostics.Stopwatch]::StartNew()

        $result = InModuleScope DNS -Parameters @{ Shell = $shell } {
            param($Shell)
            Invoke-OpenPathAgentServiceCommand -FilePath $Shell -Arguments @('-NoProfile', '-Command', 'Start-Sleep -Seconds 60') -TimeoutSeconds 2
        }

        $result.Completed | Should -BeFalse
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
    }
}
