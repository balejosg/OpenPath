# The end-to-end harnesses ask tests/e2e/ci/windows-dns-engine.ps1 which DNS engine
# a machine runs and whether it serves. A wrong "yes" makes a lane prove nothing.
# Every command that could reach the machine is a fake: this suite also runs on a
# real Windows runner.

Describe 'End-to-end DNS engine helper' {
    BeforeAll {
        . (Join-Path $PSScriptRoot '..\..\tests\e2e\ci\windows-dns-engine.ps1')
        # Loads the product code the helper reads, so that it can be mocked.
        Invoke-OpenPathE2EProduct { }

        foreach ($command in 'Get-Service', 'Set-Service', 'Stop-Service', 'Get-CimInstance',
            'Get-NetUDPEndpoint', 'Get-DnsClientServerAddress', 'Set-DnsClientServerAddress',
            'Resolve-DnsName', 'Stop-ScheduledTask', 'Disable-ScheduledTask') {
            if (-not (Get-Command -Name $command -ErrorAction SilentlyContinue)) {
                Set-Item -Path "function:global:$command" -Value {
                    [CmdletBinding()]
                    param($Name, $DisplayName, $ClassName, $Filter, $LocalPort, $InterfaceIndex, $ServerAddresses,
                        $StartupType, $AddressFamily, $Server, $Type, $TaskName, [switch]$ResetServerAddresses,
                        [switch]$Force, [switch]$NoWait, [switch]$DnsOnly, [switch]$QuickTimeout)
                }
            }
        }

        function Get-LaneFunctionScript {
            # the named functions of a lane script, without running the lane
            param([string]$Script, [string[]]$Name)

            $path = (Resolve-Path (Join-Path $PSScriptRoot "..\..\tests\e2e\ci\$Script")).Path
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            $text = foreach ($wanted in $Name) {
                $definition = $ast.Find({ param($node)
                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $wanted
                    }, $true)
                if (-not $definition) { throw "lane function missing: $wanted" }
                $definition.Extent.Text
            }
            return [scriptblock]::Create($text -join "`n")
        }

        function Write-FakeFile {
            param([string]$Path, [string]$Content = '')

            New-Item -ItemType Directory -Path (Split-Path -Parent $Path) -Force | Out-Null
            [System.IO.File]::WriteAllText($Path, $Content)
        }

        function Write-EngineRecord {
            param([string]$Engine = 'openpathd', [string]$Phase = 'stable', [string]$Failure = '')

            $record = [ordered]@{ activeEngine = $Engine; phase = $Phase; binarySha256 = 'abc' }
            if ($Failure) { $record.lastFailure = [ordered]@{ binarySha256 = 'abc'; reason = $Failure; at = '2026-01-01T00:00:00Z' } }
            Write-FakeFile (Join-Path $script:Root 'data\dns-engine.json') ($record | ConvertTo-Json -Depth 4)
        }

        function Add-SwitchableMachine {
            Write-FakeFile (Join-Path $script:Root 'agent\prebuilt\openpathd.exe') 'MZ-openpathd'
            Write-FakeFile (Join-Path $script:Root 'data\whitelist.txt') "## WHITELIST`nexample.com"
        }

        function Get-FileSha256 {
            param([string]$Path)

            return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
        }

        function Write-AgentState {
            param([int]$ProcessId = 4242)

            $applied = [ordered]@{}
            foreach ($name in 'config.json', 'whitelist.txt', 'captive-portal-active.json', 'stale-failsafe-state.json', 'dns-failure-mode.json') {
                $path = Join-Path (Join-Path $script:Root 'data') $name
                $applied[$name] = if (Test-Path -LiteralPath $path) { Get-FileSha256 $path } else { $null }
            }
            Write-FakeFile (Join-Path $script:Root 'data\openpathd-state.json') ([ordered]@{
                    pid = $ProcessId; policyMode = 'protected'; upstreams = @('8.8.8.8:53', '8.8.4.4:53')
                    appliedInputs = $applied; rejectedInputs = @(); appliedOverlayGeneration = 0; dnsListening = $true
                } | ConvertTo-Json -Depth 4)
        }

        function New-FakeService {
            param([string]$Name, [string]$Status = 'Running', [string]$StartType = 'Automatic')

            $service = [pscustomobject]@{ Name = $Name; Status = $Status; StartType = $StartType; StartWorks = $true; Starts = 0 }
            $service | Add-Member -MemberType ScriptMethod -Name Start -Value {
                $this.Starts++
                if ($this.StartWorks) { $this.Status = 'Running' }
            } -PassThru
        }
    }

    BeforeEach {
        Set-StrictMode -Version Latest
        $script:Root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:AcrylicRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $script:Root 'data') -Force | Out-Null
        $script:Services = @{}
        $script:Processes = @{}
        $script:Endpoints = @()

        Mock Get-Service {
            if ($Name) { return $script:Services[[string]@($Name)[0]] }
            if ([string]$DisplayName -like '*Acrylic*') { return $script:Services['AcrylicDNSProxySvc'] }
        }
        Mock Get-NetUDPEndpoint { $script:Endpoints }
        Mock Get-Process {
            $found = $script:Processes[[int]@($Id)[0]]
            if ($found) { return [pscustomobject]@{ Id = [int]@($Id)[0]; ProcessName = $found } }
        }
        Mock Get-Process -ModuleName OpenPathE2EProduct {
            if ([int]@($Id)[0] -eq 4242) { return [pscustomobject]@{ Id = 4242; ProcessName = 'openpathd' } }
            throw 'no such process'
        }
        Mock Set-Service { }
        Mock Stop-Service { }
        Mock Get-CimInstance { }
        Mock Stop-Process { }
        Mock Start-Sleep { }
        Mock Write-Host { }
    }

    Context 'Active engine' {
        It 'reports acrylic on a machine that has no record and nothing of openpathd' {
            (Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root).Engine | Should -Be 'acrylic'
        }

        It 'reports the engine of the record' {
            Add-SwitchableMachine
            Write-EngineRecord

            $engine = Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root

            $engine.Engine | Should -Be 'openpathd'
            $engine.Phase | Should -Be 'stable'
        }

        It 'fails without a record on a machine that must have switched' {
            Add-SwitchableMachine

            { Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root } | Should -Throw '*record is missing or unreadable*'
        }

        It 'fails on an unreadable record instead of falling back to Acrylic' {
            Add-SwitchableMachine
            Write-FakeFile (Join-Path $script:Root 'data\dns-engine.json') '{"activeEngine":'

            { Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root } | Should -Throw '*record is missing or unreadable*'
        }

        It 'fails without a record when the openpathd service is registered' {
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'

            { Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root } | Should -Throw '*record is missing or unreadable*'
        }

        It 'fails and shows the record when a machine that must have switched stayed on Acrylic' {
            Add-SwitchableMachine
            Write-EngineRecord -Engine acrylic -Failure 'dns-engine-gate-port53'

            { Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root } | Should -Throw '*openpathd is required*dns-engine-gate-port53*'
        }

        It 'takes the expectation of the caller over what the files suggest' {
            Add-SwitchableMachine

            (Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root -ExpectedEngine acrylic).Engine | Should -Be 'acrylic'
            { Get-OpenPathE2EDnsEngine -OpenPathRoot $script:Root -ExpectedEngine openpathd } | Should -Throw
        }
    }

    Context 'Policy evidence of openpathd' {
        BeforeEach {
            Add-SwitchableMachine
            Write-EngineRecord
            Write-AgentState
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'
            $script:Processes[4242] = 'openpathd'
            $script:Endpoints = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; OwningProcess = 4242 })
            # What a machine that switched leaves behind: nothing may read it.
            Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt') 'FW >example.com'
            Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') '[GlobalSection]'
        }

        It 'returns the mode and the upstreams of a service that serves the files on disk' {
            $evidence = Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot

            $evidence.Engine | Should -Be 'openpathd'
            $evidence.PolicyMode | Should -Be 'protected'
            $evidence.Upstreams | Should -Be @('8.8.8.8:53', '8.8.4.4:53')
        }

        It 'fails when the state file is left from a process that is gone' {
            Write-AgentState -ProcessId 999

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*live openpathd*'
        }

        It 'fails when the whitelist changed after the state was written' {
            Write-FakeFile (Join-Path $script:Root 'data\whitelist.txt') "## WHITELIST`nexample.org"

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*stale-input:whitelist.txt*'
        }

        It 'fails when another process owns port 53' {
            $script:Endpoints = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; OwningProcess = 77 })
            $script:Processes[77] = 'AcrylicService'

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*port 53*AcrylicService*'
        }

        It 'reads the owner of the loopback address when another process listens on all of them' {
            $script:Endpoints += [pscustomobject]@{ LocalAddress = '0.0.0.0'; OwningProcess = 88 }
            $script:Processes[88] = 'svchost'

            (Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot).Engine |
                Should -Be 'openpathd'
        }

        It 'fails when the service is stopped' {
            $script:Services['OpenPathAgentSvc'].Status = 'Stopped'

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*not running*'
        }

        It 'fails while a switch is in progress' {
            Write-EngineRecord -Phase switching

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*switching*'
        }

        It 'waits for the service to apply a change' {
            Write-FakeFile (Join-Path $script:Root 'data\whitelist.txt') "## WHITELIST`nexample.org"
            Mock Start-Sleep { Write-AgentState }

            (Wait-OpenPathE2EDnsPolicy -OpenPathRoot $script:Root -TimeoutSeconds 30).Engine | Should -Be 'openpathd'
        }

        It 'gives the last reason when the change is never applied' {
            Write-FakeFile (Join-Path $script:Root 'data\whitelist.txt') "## WHITELIST`nexample.org"

            { Wait-OpenPathE2EDnsPolicy -OpenPathRoot $script:Root -TimeoutSeconds 0 } | Should -Throw '*stale-input*'
        }
    }

    Context 'Policy evidence of Acrylic' {
        BeforeEach {
            $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc'
            $script:Processes[55] = 'AcrylicService'
            $script:Endpoints = @([pscustomobject]@{ LocalAddress = '0.0.0.0'; OwningProcess = 55 })
            Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt') 'FW >example.com'
            Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') '[GlobalSection]'
        }

        It 'returns the hosts and configuration files of a running Acrylic' {
            $evidence = Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot

            $evidence.Engine | Should -Be 'acrylic'
            $evidence.HostsPath | Should -Be (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt')
        }

        It 'fails on the files an Acrylic that is stopped left behind' {
            $script:Services['AcrylicDNSProxySvc'].Status = 'Stopped'

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*not running*'
        }

        It 'fails when nothing listens on port 53' {
            $script:Endpoints = @()

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*port 53*'
        }

        It 'fails without the hosts file' {
            Remove-Item -LiteralPath (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt')

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*AcrylicHosts.txt*'
        }

        It 'fails on a running Acrylic with old files when the machine must have switched' {
            Add-SwitchableMachine

            { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $script:Root -AcrylicRoot $script:AcrylicRoot } |
                Should -Throw '*record is missing or unreadable*'
        }
    }

    Context 'Restart' {
        BeforeEach {
            Write-EngineRecord
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'
            $script:StopWorks = $true
            Mock Stop-Service { if ($script:StopWorks) { $script:Services[[string]$Name].Status = 'Stopped' } }
            Mock Wait-OpenPathE2EDnsPolicy { 'evidence' }
        }

        It 'stops without waiting, starts, and returns the evidence' {
            Restart-OpenPathE2EDnsEngine -OpenPathRoot $script:Root -TimeoutSeconds 1 | Should -Be 'evidence'

            Should -Invoke Stop-Service -Times 1 -Exactly -ParameterFilter { $Name -eq 'OpenPathAgentSvc' -and $NoWait }
            $script:Services['OpenPathAgentSvc'].Starts | Should -Be 1
            Should -Invoke Stop-Process -Times 0 -Exactly
        }

        It 'ends the process of a service that does not stop' {
            $script:StopWorks = $false
            $script:Processes[4242] = 'openpathd'
            Mock Get-CimInstance { [pscustomobject]@{ Name = 'OpenPathAgentSvc'; ProcessId = 4242 } }
            Mock Stop-Process {
                $script:Processes.Remove(4242)
                $script:Services['OpenPathAgentSvc'].Status = 'Stopped'
            }

            Restart-OpenPathE2EDnsEngine -OpenPathRoot $script:Root -TimeoutSeconds 0 | Out-Null

            Should -Invoke Stop-Process -Times 1 -Exactly -ParameterFilter { $Id -eq 4242 }
            $script:Services['OpenPathAgentSvc'].Starts | Should -Be 1
        }

        It 'fails when the service can be neither stopped nor ended' {
            $script:StopWorks = $false

            { Restart-OpenPathE2EDnsEngine -OpenPathRoot $script:Root -TimeoutSeconds 0 } | Should -Throw '*does not stop*'
        }

        It 'fails when the service does not start in time' {
            $script:Services['OpenPathAgentSvc'].StartWorks = $false

            { Restart-OpenPathE2EDnsEngine -OpenPathRoot $script:Root -TimeoutSeconds 0 } | Should -Throw '*did not start*'
        }

        It 'leaves the services alone while a switch is in progress' {
            Write-EngineRecord -Phase switching

            { Restart-OpenPathE2EDnsEngine -OpenPathRoot $script:Root } | Should -Throw '*switching*'
            Should -Invoke Stop-Service -Times 0 -Exactly
        }
    }

    Context 'Settle' {
        BeforeEach {
            # The installed tree the child process imports.
            $lib = Join-Path $script:Root 'lib'
            Write-FakeFile (Join-Path $lib 'Common.psm1') ''
            Write-FakeFile (Join-Path $lib 'Firewall.psm1') ''
            Write-FakeFile (Join-Path $lib 'DNS.psm1') @'
function Invoke-OpenPathDnsEngineEnsure {
    param([string]$OpenPathRoot)
    $plan = Get-Content -LiteralPath (Join-Path $OpenPathRoot 'plan.json') -Raw | ConvertFrom-Json
    $calls = Join-Path $OpenPathRoot 'ensure-calls.txt'
    Add-Content -LiteralPath $calls -Value 'ensure'
    if (@(Get-Content -LiteralPath $calls).Count -le $plan.busy) {
        return [pscustomobject]@{ Status = $plan.busyStatus; Engine = 'acrylic'; ReasonCode = $plan.busyReason }
    }
    if ($plan.engine) {
        Set-Content -LiteralPath (Join-Path $OpenPathRoot 'data\dns-engine.json') -Value (@{ activeEngine = $plan.engine; phase = 'stable' } | ConvertTo-Json)
    }
    return [pscustomobject]@{ Status = $plan.status; Engine = $plan.engine; ReasonCode = $plan.reason }
}
'@
            function Set-EnsurePlan {
                param([string]$Status = 'Switched', [string]$Engine = 'openpathd', [string]$Reason = 'dns-engine-switched', [int]$Busy = 0,
                    [string]$BusyStatus = 'Skipped', [string]$BusyReason = 'dns-engine-lock-busy')

                Write-FakeFile (Join-Path $script:Root 'plan.json') (@{
                        status = $Status; engine = $Engine; reason = $Reason; busy = $Busy; busyStatus = $BusyStatus; busyReason = $BusyReason
                    } | ConvertTo-Json)
            }

            Mock Wait-OpenPathE2EDnsPolicy { 'evidence' }
        }

        It 'says that there is no whitelist and switches nothing' {
            Write-FakeFile (Join-Path $script:Root 'agent\prebuilt\openpathd.exe') 'MZ'
            Set-EnsurePlan

            $result = Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root

            $result.Settled | Should -BeFalse
            $result.Engine | Should -Be 'acrylic'
            Join-Path $script:Root 'ensure-calls.txt' | Should -Not -Exist
            Should -Invoke Write-Host -ParameterFilter { [string]$Object -like '*no data\whitelist.txt*' }
        }

        It 'runs the step of the installed tree and requires openpathd to serve' {
            Add-SwitchableMachine
            Set-EnsurePlan

            $result = Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root

            $result.Settled | Should -BeTrue
            $result.Engine | Should -Be 'openpathd'
            $result.Status | Should -Be 'Switched'
            Should -Invoke Wait-OpenPathE2EDnsPolicy -Times 1 -Exactly -ParameterFilter { $ExpectedEngine -eq 'openpathd' }
        }

        It 'tries again while the locks are taken' {
            Add-SwitchableMachine
            Set-EnsurePlan -Busy 1

            (Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root).Engine | Should -Be 'openpathd'
            @(Get-Content -LiteralPath (Join-Path $script:Root 'ensure-calls.txt')).Count | Should -Be 2
        }

        It 'tries a switch that the network postponed twice more, like the next update cycles' {
            Add-SwitchableMachine
            Set-EnsurePlan -Busy 2 -BusyStatus Postponed -BusyReason 'dns-engine-network-unavailable'

            (Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root).Engine | Should -Be 'openpathd'
            @(Get-Content -LiteralPath (Join-Path $script:Root 'ensure-calls.txt')).Count | Should -Be 3
        }

        It 'fails when the network keeps postponing the switch' {
            Add-SwitchableMachine
            Set-EnsurePlan -Busy 9 -BusyStatus Postponed -BusyReason 'dns-engine-network-unavailable'

            { Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root } | Should -Throw '*status=Postponed*'
            @(Get-Content -LiteralPath (Join-Path $script:Root 'ensure-calls.txt')).Count | Should -Be 3
        }

        It 'fails with the status, the reason and the record when the step does not switch' {
            Add-SwitchableMachine
            Set-EnsurePlan -Status Failed -Engine acrylic -Reason 'dns-engine-gate-port53'

            { Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root } |
                Should -Throw '*status=Failed reason=dns-engine-gate-port53*"activeEngine"*acrylic*'
        }

        It 'fails when a new binary was refused and the previous openpathd stayed' {
            Add-SwitchableMachine
            Set-EnsurePlan -Status Skipped -Engine openpathd -Reason 'dns-engine-recent-failure'

            { Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root } | Should -Throw '*dns-engine-recent-failure*'
        }

        It 'fails when the step claims success and the record does not say openpathd' {
            Add-SwitchableMachine
            Set-EnsurePlan -Status Unchanged -Engine '' -Reason 'dns-engine-current'

            { Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root } | Should -Throw '*did not settle on openpathd*'
        }

        It 'gives Windows PowerShell its own module path when the harness runs under pwsh' -Skip:($PSVersionTable.PSEdition -ne 'Core' -or $env:OS -ne 'Windows_NT') {
            Add-SwitchableMachine
            Set-EnsurePlan
            Add-Content -LiteralPath (Join-Path $script:Root 'lib\Common.psm1') -Value @'
Set-Content -LiteralPath (Join-Path $PSScriptRoot '..\hash.txt') -Value (Get-FileHash -LiteralPath $PSCommandPath).Hash
Set-Content -LiteralPath (Join-Path $PSScriptRoot '..\module-path.txt') -Value $env:PSModulePath
'@

            Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root | Out-Null

            Join-Path $script:Root 'hash.txt' | Should -Exist
            Get-Content -LiteralPath (Join-Path $script:Root 'module-path.txt') -Raw | Should -Not -BeLike "*$PSHOME*"
        }

        It 'fails with the output of a step that cannot run' {
            Add-SwitchableMachine
            Write-FakeFile (Join-Path $script:Root 'lib\DNS.psm1') 'throw "broken module"'

            { Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $script:Root } | Should -Throw '*broken module*'
        }
    }

    Context 'Engine of an install lane' {
        BeforeEach {
            $script:RepoRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            Mock Invoke-OpenPathE2EDnsEngineSettle { [pscustomobject]@{ Settled = $true; ReasonCode = 'dns-engine-current' } }
        }

        It 'runs on Acrylic and says so when the checkout ships no openpathd' {
            Confirm-OpenPathE2EDnsLaneEngine -RepoRoot $script:RepoRoot -OpenPathRoot $script:Root | Should -Be 'acrylic'

            Should -Invoke Write-Host -ParameterFilter { [string]$Object -like '*runs on Acrylic*openpathd.exe*' }
            Should -Invoke Invoke-OpenPathE2EDnsEngineSettle -Times 0 -Exactly
        }

        It 'fails on an Acrylic lane when the machine runs openpathd' {
            Write-EngineRecord

            { Confirm-OpenPathE2EDnsLaneEngine -RepoRoot $script:RepoRoot -OpenPathRoot $script:Root } |
                Should -Throw '*openpathd but acrylic is required*'
        }

        It 'settles when the checkout ships openpathd' {
            Write-FakeFile (Join-Path $script:RepoRoot 'windows\agent\prebuilt\openpathd.exe') 'MZ'

            Confirm-OpenPathE2EDnsLaneEngine -RepoRoot $script:RepoRoot -OpenPathRoot $script:Root | Should -Be 'openpathd'

            Should -Invoke Invoke-OpenPathE2EDnsEngineSettle -Times 1 -Exactly -ParameterFilter { $OpenPathRoot -eq $script:Root }
        }

        It 'fails when the checkout ships openpathd and the installed tree cannot switch to it' {
            Write-FakeFile (Join-Path $script:RepoRoot 'windows\agent\prebuilt\openpathd.exe') 'MZ'
            Mock Invoke-OpenPathE2EDnsEngineSettle { [pscustomobject]@{ Settled = $false; ReasonCode = 'dns-engine-no-staged-binary' } }
            Mock Write-OpenPathE2EDnsEngineDiagnostics { }

            { Confirm-OpenPathE2EDnsLaneEngine -RepoRoot $script:RepoRoot -OpenPathRoot $script:Root } |
                Should -Throw '*dns-engine-no-staged-binary*'
            Should -Invoke Write-OpenPathE2EDnsEngineDiagnostics -Times 1 -Exactly
        }
    }

    Context 'Checks of the install lanes' {
        BeforeAll {
            function Set-LaneMachine {
                # A machine that switched: Acrylic's files stay behind and still look right.
                param([string]$State = 'healthy')

                Add-SwitchableMachine
                Write-FakeFile (Join-Path $script:Root 'bin\openpathd.exe') 'MZ-openpathd'
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt') "FW >raw.githubusercontent.com`nFW >github.com"
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') '[GlobalSection]'
                Write-EngineRecord
                Write-AgentState
                $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'
                $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc' -Status Stopped -StartType Disabled
                $script:Processes[4242] = 'openpathd'
                $script:Processes[55] = 'AcrylicService'
                $script:Endpoints = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; OwningProcess = 4242 })

                switch ($State) {
                    'no engine record' { Remove-Item -LiteralPath (Join-Path $script:Root 'data\dns-engine.json') }
                    'a dead openpathd with an old state file' {
                        $script:Services['OpenPathAgentSvc'].Status = 'Stopped'
                        $script:Processes.Remove(4242)
                        $script:Endpoints = @()
                    }
                    'Acrylic answering from its old AcrylicHosts.txt' {
                        Write-EngineRecord -Engine acrylic -Failure 'dns-engine-gate-port53'
                        $script:Services['AcrylicDNSProxySvc'].Status = 'Running'
                        $script:Services['OpenPathAgentSvc'].Status = 'Stopped'
                        $script:Endpoints = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; OwningProcess = 55 })
                    }
                }
            }

            # The update downloads what the local server publishes and openpathd applies it.
            function Invoke-FakeUpdate {
                Copy-Item -LiteralPath (Join-Path $script:Server.RootPath $script:Server.WhitelistRelativePath) `
                    -Destination (Join-Path $script:Root 'data\whitelist.txt') -Force
                if ($script:Processes[4242]) { Write-AgentState }
                $global:LASTEXITCODE = 0
            }
        }

        BeforeEach {
            . (Get-LaneFunctionScript 'run-windows-student-flow.ps1' 'Assert-InstalledOpenPathAgentServiceRuntime',
                'Assert-WindowsDnsPolicyReady', 'Test-ProductSslipResolverUpstreamChain', 'Reset-StudentSuiteDns')
            . (Get-LaneFunctionScript 'run-windows-e2e.ps1' 'Fail-Step', 'Set-TestWhitelistContent',
                'Test-InstalledDnsProxyResolution', 'Publish-E2EBlockedName', 'Test-OpenPathAgentServiceBlocking',
                'Test-InstalledUpdateRefresh', 'Assert-InstalledDnsEngineServing', 'Assert-DnsEngineUninstalled')
            function Write-Step { param($Message) }
            # Only here: the settle tests look for the real one.
            function powershell.exe { }
            function Write-DiagnosticNote { param($Message) }
            function Get-OpenPathWhitelistedSslipHost { '' }
            function Resolve-OpenPathDnsWithRetry { param($Domain, $MaxAttempts, $DelayMilliseconds, $AttemptTimeoutSeconds) }
            function Write-AcrylicDiagnostics { }

            $script:DnsEngine = 'openpathd'
            $script:OpenPathRoot = $script:Root
            $script:Server = [pscustomobject]@{ RootPath = (Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))); WhitelistRelativePath = 'w/whitelist.txt' }
            $script:Reply = { param($Name) if ($Name -eq 'www.google.com') { @(3, 0) } else { @(0, 1) } }
            $global:LASTEXITCODE = 0

            # No waiting in these tests: one look at the evidence.
            Mock Wait-OpenPathE2EDnsPolicy { Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $OpenPathRoot -ExpectedEngine $ExpectedEngine }
            Mock Write-OpenPathE2EDnsEngineDiagnostics { }
            Mock Get-AcrylicPath -ModuleName OpenPathE2EProduct { $script:AcrylicRoot }
            Mock Resolve-OpenPathDnsWithRetry { [pscustomobject]@{ IPAddress = '192.0.2.1' } }
            Mock Get-DnsClientServerAddress { [pscustomobject]@{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1') } }
            Mock Resolve-DnsName {
                if ($Name -like 'blocked.*') { throw 'DNS name does not exist' }
                [pscustomobject]@{ IPAddress = '127.0.0.1' }
            }
            Mock Invoke-OpenPathDnsQuery -ModuleName OpenPathE2EProduct {
                $reply = & $script:Reply $Name
                if ($reply) { [pscustomobject]@{ Rcode = $reply[0]; Answers = $reply[1] } }
            }
            Mock Stop-ScheduledTask { }
            Mock Disable-ScheduledTask { }
            Mock powershell.exe { Invoke-FakeUpdate }

            $script:Checks = @{
                'the installed runtime'    = { Assert-InstalledOpenPathAgentServiceRuntime }
                'the policy readiness'     = { Assert-WindowsDnsPolicyReady }
                'the upstream pin'         = { Test-ProductSslipResolverUpstreamChain }
                'the reload before a suite' = { Reset-StudentSuiteDns }
                'the DNS proxy resolution' = { Test-InstalledDnsProxyResolution }
                'the blocking test'        = { Test-OpenPathAgentServiceBlocking -ServerState $script:Server }
                'the update refresh'       = { Test-InstalledUpdateRefresh -ServerState $script:Server -WhitelistDomains 'google.com', 'newdomain.example.com' }
                'the self-update'          = { Assert-InstalledDnsEngineServing }
            }
        }

        $lanes = 'the installed runtime', 'the policy readiness', 'the upstream pin', 'the reload before a suite',
        'the DNS proxy resolution', 'the blocking test', 'the update refresh', 'the self-update'
        $broken = 'no engine record', 'a dead openpathd with an old state file', 'Acrylic answering from its old AcrylicHosts.txt'
        $cases = foreach ($check in $lanes) { foreach ($state in $broken) { @{ Check = $check; State = $state } } }

        It 'passes <Check> on a machine where openpathd serves' -ForEach @($lanes | ForEach-Object { @{ Check = $_ } }) {
            Set-LaneMachine
            # The upstream the student flow pins.
            $state = Get-Content -LiteralPath (Join-Path $script:Root 'data\openpathd-state.json') -Raw | ConvertFrom-Json
            if ($Check -eq 'the upstream pin') {
                $state.upstreams = @('127.0.0.2:53')
                Write-FakeFile (Join-Path $script:Root 'data\openpathd-state.json') ($state | ConvertTo-Json -Depth 4)
            }

            { & $script:Checks[$Check] } | Should -Not -Throw
        }

        It 'fails <Check> with <State>' -ForEach $cases {
            Set-LaneMachine -State $State

            { & $script:Checks[$Check] } | Should -Throw
        }

        It 'fails the upstream pin when openpathd serves another upstream' {
            Set-LaneMachine

            { Test-ProductSslipResolverUpstreamChain } | Should -Throw '*127.0.0.2*8.8.8.8:53*'
        }

        It 'fails the installed runtime of an openpathd that does not protect' {
            Set-LaneMachine
            $path = Join-Path $script:Root 'data\openpathd-state.json'
            $state = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
            $state.policyMode = 'FailOpen'
            Write-FakeFile $path ($state | ConvertTo-Json -Depth 4)

            { Assert-InstalledOpenPathAgentServiceRuntime } | Should -Throw '*FailOpen*'
        }

        It 'fails the policy readiness of an Acrylic lane on a stopped Acrylic with old files' {
            Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt') 'FW >github.com'
            Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') '[GlobalSection]'
            $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc' -Status Stopped
            $script:DnsEngine = 'acrylic'

            { Assert-WindowsDnsPolicyReady } | Should -Throw '*not running*'
        }

        It 'blocks the name through whitelist.txt and restores the list' {
            Set-LaneMachine

            Test-OpenPathAgentServiceBlocking -ServerState $script:Server

            Should -Invoke powershell.exe -Times 2 -Exactly
            Get-Content -LiteralPath (Join-Path $script:Root 'data\whitelist.txt') | Should -Not -Contain 'www.google.com'
        }

        It 'fails the blocking test when the blocked name <Case>' -ForEach @(
            @{ Case = 'still has an address'; Answer = @(0, 1) }
            @{ Case = 'gets no reply at all'; Answer = $null }
            @{ Case = 'gets a server failure'; Answer = @(2, 0) }
        ) {
            Set-LaneMachine
            $script:Reply = { param($Name) if ($Name -eq 'www.google.com') { $Answer } else { @(0, 1) } }

            { Test-OpenPathAgentServiceBlocking -ServerState $script:Server } | Should -Throw '*www.google.com*'
        }

        It 'publishes a self-update release that knows openpathd, so the machine stays on it' {
            . (Get-LaneFunctionScript 'run-windows-e2e.ps1' 'Set-TestAgentUpdateContent')
            New-Item -ItemType Directory -Path (Join-Path $script:Root 'lib/internal') -Force | Out-Null
            'installed' | Set-Content -LiteralPath (Join-Path $script:Root 'OpenPath.ps1')
            'engine' | Set-Content -LiteralPath (Join-Path $script:Root 'lib/internal/AgentService.Build.ps1')

            Set-TestAgentUpdateContent -RootPath $script:Server.RootPath -TargetVersion '9.9.9'

            $manifest = Get-Content -LiteralPath (Join-Path $script:Server.RootPath 'api/agent/windows/manifest') -Raw | ConvertFrom-Json
            $manifest.version | Should -Be '9.9.9'
            @($manifest.files.path) | Should -Be @('OpenPath.ps1', 'lib/internal/AgentService.Build.ps1')
            foreach ($file in $manifest.files) {
                $served = Join-Path $script:Server.RootPath "update-files/$($file.path)"
                (Get-FileHash -LiteralPath $served -Algorithm SHA256).Hash | Should -Be $file.sha256
            }
        }

        Context 'After the uninstall' {
            BeforeEach {
                $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc' -Status Stopped
                $script:Adapter = @('192.168.1.1')
                Mock Get-DnsClientServerAddress { [pscustomobject]@{ InterfaceIndex = 7; ServerAddresses = $script:Adapter } }
            }

            It 'accepts a machine without openpathd that can still start Acrylic' {
                { Assert-DnsEngineUninstalled -TimeoutSeconds 0 } | Should -Not -Throw
            }

            It 'waits for Windows to drop the deleted service' {
                $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc' -Status Stopped
                Mock Start-Sleep { $script:Services.Remove('OpenPathAgentSvc') }

                { Assert-DnsEngineUninstalled -TimeoutSeconds 30 } | Should -Not -Throw
            }

            It 'fails when the openpathd service is still registered' {
                $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc' -Status Stopped

                { Assert-DnsEngineUninstalled -TimeoutSeconds 0 } | Should -Throw '*OpenPathAgentSvc*'
            }

            It 'fails when an adapter still resolves through this machine' {
                $script:Adapter = @('127.0.0.1')

                { Assert-DnsEngineUninstalled -TimeoutSeconds 0 } | Should -Throw '*127.0.0.1*'
            }

            It 'fails when the kept Acrylic is left disabled' {
                $script:Services['AcrylicDNSProxySvc'].StartType = 'Disabled'

                { Assert-DnsEngineUninstalled -TimeoutSeconds 0 } | Should -Throw '*Acrylic*Disabled*'
            }
        }

        It 'fails the policy readiness when the unlisted name gets <Address>' -ForEach @(
            @{ Address = '127.0.0.1' }
            @{ Address = '203.0.113.9' }
        ) {
            Set-LaneMachine
            Mock Resolve-DnsName { [pscustomobject]@{ IPAddress = $(if ($Name -like 'blocked.*') { $Address } else { '127.0.0.1' }) } }

            { Assert-WindowsDnsPolicyReady } | Should -Throw "*blocked.127.0.0.1.sslip.io resolved to $Address*"
        }

        It 'accepts an empty reply for the unlisted name' {
            Set-LaneMachine
            Mock Resolve-DnsName { if ($Name -notlike 'blocked.*') { [pscustomobject]@{ IPAddress = '127.0.0.1' } } }

            { Assert-WindowsDnsPolicyReady } | Should -Not -Throw
        }

        It 'runs the update again when the block did not reach the installed whitelist' {
            Set-LaneMachine
            $script:Updates = 0
            Mock powershell.exe {
                $script:Updates++
                if ($script:Updates -eq 1) { $global:LASTEXITCODE = 0 } else { Invoke-FakeUpdate }
            }

            Test-OpenPathAgentServiceBlocking -ServerState $script:Server

            $script:Updates | Should -Be 3
        }
    }

    Context 'Refusal of a name' {
        It '<Verdict> <Case>' -ForEach @(
            @{ Case = 'NXDOMAIN'; Answer = @(3, 0); Verdict = 'accepts'; Refused = $true }
            @{ Case = 'NODATA'; Answer = @(0, 0); Verdict = 'accepts'; Refused = $true }
            @{ Case = 'an address'; Answer = @(0, 1); Verdict = 'rejects'; Refused = $false }
            @{ Case = 'a server failure'; Answer = @(2, 0); Verdict = 'rejects'; Refused = $false }
            @{ Case = 'no reply'; Answer = $null; Verdict = 'rejects'; Refused = $false }
        ) {
            Mock Invoke-OpenPathDnsQuery -ModuleName OpenPathE2EProduct {
                if ($Answer) { [pscustomobject]@{ Rcode = $Answer[0]; Answers = $Answer[1] } }
            }

            (Get-OpenPathE2EDnsRefusal -Name 'blocked.example.net').Refused | Should -Be $Refused
        }

        It 'says what was received' {
            Mock Invoke-OpenPathDnsQuery -ModuleName OpenPathE2EProduct { }

            (Get-OpenPathE2EDnsRefusal -Name 'blocked.example.net').Reply | Should -Be 'no reply'
        }
    }

    Context 'Checks of the captive portal lanes' {
        BeforeAll {
            foreach ($command in 'Get-NetIPConfiguration', 'Get-NetFirewallRule') {
                if (-not (Get-Command -Name $command -ErrorAction SilentlyContinue)) {
                    Set-Item -Path "function:global:$command" -Value { [CmdletBinding()] param($DisplayName) }
                }
            }
            if (-not (Get-Command -Name 'Get-NetFirewallAddressFilter' -ErrorAction SilentlyContinue)) {
                function global:Get-NetFirewallAddressFilter { [CmdletBinding()] param([Parameter(ValueFromPipeline = $true)][ciminstance]$AssociatedNetFirewallRule) process { } }
            }

            function Set-CaptiveMachine {
                # openpathd in split DNS, with the files that Acrylic left behind.
                param([string]$State = 'openpathd', [string]$PolicyMode = 'Protected',
                    [string[]]$Upstreams = @('8.8.8.8:53', '8.8.4.4:53', '10.77.0.53:53'))

                Add-SwitchableMachine
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt') 'FW >github.com'
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') `
                    "PrimaryServerAddress=8.8.8.8`nSecondaryServerAddress=8.8.4.4`nTertiaryServerAddress=10.77.0.53"
                Write-EngineRecord
                Write-AgentState
                $statePath = Join-Path $script:Root 'data\openpathd-state.json'
                $published = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                $published.policyMode = $PolicyMode
                $published.upstreams = @($Upstreams)
                Write-FakeFile $statePath ($published | ConvertTo-Json -Depth 4)
                $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'
                $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc' -Status Stopped -StartType Disabled
                $script:Processes[4242] = 'openpathd'
                $script:Processes[55] = 'AcrylicService'
                $script:Endpoints = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; OwningProcess = 4242 })

                if ($State -eq 'dead openpathd') {
                    $script:Services['OpenPathAgentSvc'].Status = 'Stopped'
                    $script:Processes.Remove(4242)
                    $script:Endpoints = @()
                }
                elseif ($State -in 'acrylic', 'stopped acrylic') {
                    # The openpathd state file stays, and says Protected.
                    Write-EngineRecord -Engine acrylic
                    $script:Services['OpenPathAgentSvc'].Status = 'Stopped'
                    $script:Processes.Remove(4242)
                    $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc'
                    $script:Endpoints = @([pscustomobject]@{ LocalAddress = '127.0.0.1'; OwningProcess = 55 })
                    if ($State -eq 'stopped acrylic') {
                        $script:Services['AcrylicDNSProxySvc'].Status = 'Stopped'
                        $script:Endpoints = @()
                    }
                }
            }
        }

        BeforeEach {
            $script:InstalledOpenPathRoot = $script:Root
            $script:Reply = @(3, 0)
            $script:Adapters = @('127.0.0.1')
            $script:AllowedByFirewall = @('8.8.8.8', '10.77.0.53/32')

            Mock Wait-OpenPathE2EDnsPolicy {
                Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $OpenPathRoot -ExpectedEngine $ExpectedEngine
            }
            Mock Get-AcrylicPath -ModuleName OpenPathE2EProduct { $script:AcrylicRoot }
            Mock Invoke-OpenPathDnsQuery -ModuleName OpenPathE2EProduct {
                if ($script:Reply) { [pscustomobject]@{ Rcode = $script:Reply[0]; Answers = $script:Reply[1] } }
            }
            Mock Resolve-DnsName {
                if ($Name -eq 'www.msftconnecttest.com') { return [pscustomobject]@{ IPAddress = '192.0.2.7' } }
                throw 'DNS name does not exist'
            }
            Mock Get-NetIPConfiguration {
                [pscustomobject]@{
                    InterfaceAlias = 'Ethernet'; InterfaceIndex = 7
                    IPv4Address = @([pscustomobject]@{ IPAddress = '10.77.0.50' })
                    IPv4DefaultGateway = @([pscustomobject]@{ NextHop = '10.77.0.1' })
                    DNSServer = [pscustomobject]@{ ServerAddresses = $script:Adapters }
                }
            }
            Mock Get-NetFirewallRule { [pscustomobject]@{ DisplayName = $DisplayName } }
            Mock Get-NetFirewallAddressFilter { [pscustomobject]@{ RemoteAddress = $script:AllowedByFirewall } } -RemoveParameterType AssociatedNetFirewallRule
        }

        Context 'WEDU lab' {
            BeforeEach {
                . (Get-LaneFunctionScript 'run-windows-captive-portal-wedu-lab.ps1' 'ConvertTo-IPv4Number', 'Test-IPv4InSubnet',
                    'Get-WeduAcrylicIniValue', 'Get-WeduDnsEngineSnapshot', 'Get-WeduNetworkSnapshot', 'Assert-WeduLabNetwork',
                    'Test-WeduBlockedName', 'Get-WeduAgentServiceFirewallAddress', 'Get-WeduSplitDnsTopology',
                    'Test-OpenPathProtectionAfter', 'Set-WeduConfigProperty', 'Ensure-WeduDirectRunnerConfig')

                function Get-WeduAcrylicDnsSnapshot {
                    $path = Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini'
                    $content = Get-Content -LiteralPath $path -Raw
                    $primary = Get-WeduAcrylicIniValue -Content $content -Key 'PrimaryServerAddress'
                    $secondary = Get-WeduAcrylicIniValue -Content $content -Key 'SecondaryServerAddress'
                    [pscustomobject]@{
                        configPath = $path; configRead = $true; primaryServerAddress = $primary
                        secondaryServerAddress = $secondary; serverAddresses = @($primary, $secondary); error = ''
                    }
                }

                $script:WeduDnsEngine = 'openpathd'
                $script:WeduStalePrimaryDns = '8.8.8.8'
                $script:WeduStaleSecondaryDns = '8.8.4.4'
                $script:WeduExpectedNetworkDns = '10.77.0.53'
                $script:WeduConfiguredPortalDomains = @('nce.wedu.comunidad.madrid')
            }

            It 'finds protected mode restored on openpathd, whatever the old Acrylic files say' {
                Set-CaptiveMachine
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicHosts.txt') '# CAPTIVE PORTAL RECOVERY'

                $after = Test-OpenPathProtectionAfter

                $after.dnsEngine | Should -Be 'openpathd'
                $after.dnsEngineServing | Should -BeTrue
                $after.dnsEnginePolicyMode | Should -Be 'Protected'
                $after.protectedModeRestored | Should -BeTrue
            }

            It 'finds protected mode restored on Acrylic, whatever the old openpathd state says' {
                Set-CaptiveMachine -State 'acrylic' -PolicyMode 'CaptivePortalLimited'
                $script:WeduDnsEngine = 'acrylic'

                $after = Test-OpenPathProtectionAfter

                $after.dnsEngine | Should -Be 'acrylic'
                $after.dnsEngineServing | Should -BeTrue
                $after.acrylicHostsReadable | Should -BeTrue
                $after.protectedModeRestored | Should -BeTrue
            }

            It 'does not on <Engine> with <Case>' -ForEach @(
                @{ Engine = 'openpathd'; Case = 'openpathd stopped and the old Acrylic files'; State = 'dead openpathd' }
                @{ Engine = 'openpathd'; Case = 'the machine back on Acrylic'; State = 'acrylic' }
                @{ Engine = 'openpathd'; Case = 'the portal policy'; PolicyMode = 'CaptivePortalLimited' }
                @{ Engine = 'openpathd'; Case = 'an open policy'; PolicyMode = 'FailOpen' }
                @{ Engine = 'openpathd'; Case = 'a stale fail-safe nobody recorded'; PolicyMode = 'StaleFailsafe' }
                @{ Engine = 'openpathd'; Case = 'a blocked name that gets no reply'; Reply = 'none' }
                @{ Engine = 'openpathd'; Case = 'a blocked name that gets an address'; Reply = 'address' }
                @{ Engine = 'acrylic'; Case = 'Acrylic stopped'; State = 'stopped acrylic' }
                @{ Engine = 'acrylic'; Case = 'the machine on openpathd'; State = 'openpathd' }
                @{ Engine = 'acrylic'; Case = 'no hosts file'; State = 'acrylic'; Hosts = 'missing' }
                @{ Engine = 'acrylic'; Case = 'the portal section left'; State = 'acrylic'; Hosts = 'portal' }
                @{ Engine = 'acrylic'; Case = 'a blocked name that gets no reply'; State = 'acrylic'; Reply = 'none' }
            ) {
                $machine = @{}
                $case = $_
                if ($case.ContainsKey('State')) { $machine.State = $case.State }
                if ($case.ContainsKey('PolicyMode')) { $machine.PolicyMode = $case.PolicyMode }
                Set-CaptiveMachine @machine
                $script:WeduDnsEngine = $Engine
                if ($case.ContainsKey('Reply')) { $script:Reply = if ($case.Reply -eq 'address') { @(0, 1) } else { $null } }
                if ($case.ContainsKey('Hosts')) {
                    $hostsPath = Join-Path $script:AcrylicRoot 'AcrylicHosts.txt'
                    if ($case.Hosts -eq 'missing') { Remove-Item -LiteralPath $hostsPath }
                    else { Write-FakeFile $hostsPath '# CAPTIVE PORTAL RECOVERY' }
                }

                (Test-OpenPathProtectionAfter).protectedModeRestored | Should -BeFalse
            }

            It 'accepts a stale fail-safe that the agent recorded' {
                Set-CaptiveMachine -PolicyMode 'StaleFailsafe'
                Write-FakeFile (Join-Path $script:Root 'data\stale-failsafe-state.json') '{}'
                # openpathd applied that file too.
                Write-AgentState
                $statePath = Join-Path $script:Root 'data\openpathd-state.json'
                $published = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
                $published.policyMode = 'StaleFailsafe'
                Write-FakeFile $statePath ($published | ConvertTo-Json -Depth 4)

                (Test-OpenPathProtectionAfter).protectedModeRestored | Should -BeTrue
            }

            It 'sees split DNS on openpathd in the upstreams it published' {
                Set-CaptiveMachine

                $topology = Get-WeduSplitDnsTopology

                $topology.primaryServerAddress | Should -Be '8.8.8.8'
                $topology.tertiaryServerAddress | Should -Be '10.77.0.53'
                $topology.active | Should -BeTrue
            }

            It 'sees split DNS on a machine whose whitelist is stale' {
                Set-CaptiveMachine -PolicyMode 'StaleFailsafe'

                (Get-WeduSplitDnsTopology).active | Should -BeTrue
            }

            It 'sees split DNS on Acrylic in its configuration' {
                Set-CaptiveMachine -State 'acrylic'
                $script:WeduDnsEngine = 'acrylic'

                $topology = Get-WeduSplitDnsTopology

                $topology.tertiaryServerAddress | Should -Be '10.77.0.53'
                $topology.active | Should -BeTrue
            }

            It 'sees no split DNS on <Engine> with <Case>' -ForEach @(
                @{ Engine = 'openpathd'; Case = 'openpathd stopped'; State = 'dead openpathd' }
                @{ Engine = 'openpathd'; Case = 'the machine on Acrylic with that configuration'; State = 'acrylic' }
                @{ Engine = 'openpathd'; Case = 'no network resolver among its upstreams'; Upstreams = @('8.8.8.8:53', '8.8.4.4:53') }
                @{ Engine = 'openpathd'; Case = 'the network resolver first'; Upstreams = @('10.77.0.53:53', '8.8.4.4:53', '8.8.8.8:53') }
                @{ Engine = 'openpathd'; Case = 'a firewall that does not allow the network resolver'; Allowed = @('8.8.8.8') }
                @{ Engine = 'openpathd'; Case = 'the portal policy'; PolicyMode = 'CaptivePortalLimited' }
                @{ Engine = 'acrylic'; Case = 'Acrylic stopped with that configuration'; State = 'stopped acrylic' }
                @{ Engine = 'acrylic'; Case = 'the machine on openpathd'; State = 'openpathd' }
            ) {
                $machine = @{}
                $case = $_
                foreach ($key in 'State', 'PolicyMode', 'Upstreams') {
                    if ($case.ContainsKey($key)) { $machine[$key] = $case[$key] }
                }
                Set-CaptiveMachine @machine
                $script:WeduDnsEngine = $Engine
                if ($case.ContainsKey('Allowed')) { $script:AllowedByFirewall = $case.Allowed }

                (Get-WeduSplitDnsTopology).active | Should -BeFalse
            }

            It 'finds the lab resolver behind a local <Engine> that serves' -ForEach @(
                @{ Engine = 'openpathd'; State = 'openpathd'; Field = 'agentServiceDnsMatches' }
                @{ Engine = 'acrylic'; State = 'acrylic'; Field = 'acrylicDnsMatches' }
            ) {
                Set-CaptiveMachine -State $State -Upstreams @('10.77.0.53:53')
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') 'PrimaryServerAddress=10.77.0.53'

                $network = Assert-WeduLabNetwork -Snapshot (Get-WeduNetworkSnapshot) -ExpectedSubnet '10.77.0.0/24' -ExpectedDns '10.77.0.53'

                $network.$Field | Should -Be '10.77.0.53'
            }

            It 'does not take the lab resolver from <Case>' -ForEach @(
                @{ Case = 'the configuration that a stopped Acrylic left'; State = 'stopped acrylic' }
                @{ Case = 'the Acrylic configuration of a machine whose openpathd is down'; State = 'dead openpathd' }
                @{ Case = 'the Acrylic configuration of a machine on openpathd'; State = 'openpathd' }
            ) {
                Set-CaptiveMachine -State $State -Upstreams @('8.8.8.8:53')
                Write-FakeFile (Join-Path $script:AcrylicRoot 'AcrylicConfiguration.ini') 'PrimaryServerAddress=10.77.0.53'

                { Assert-WeduLabNetwork -Snapshot (Get-WeduNetworkSnapshot) -ExpectedSubnet '10.77.0.0/24' -ExpectedDns '10.77.0.53' } |
                    Should -Throw '*not using WEDU lab DNS*'
            }

            It 'applies the firewall for the stale upstream in the installed tree' {
                . (Get-LaneFunctionScript 'run-windows-captive-portal-wedu-lab.ps1' 'Set-WeduAgentServiceFirewall')
                $lib = Join-Path $script:Root 'lib'
                Write-FakeFile (Join-Path $lib 'Common.psm1') ''
                Write-FakeFile (Join-Path $lib 'DNS.psm1') 'function Get-AcrylicPath { "C:\Acrylic" }'
                Write-FakeFile (Join-Path $lib 'Firewall.psm1') @'
function Set-OpenPathFirewall {
    param([string]$UpstreamDNS, [string]$AcrylicPath)
    Set-Content -LiteralPath (Join-Path $env:OPENPATH_WINDOWS_ROOT 'firewall.txt') -Value "$UpstreamDNS $AcrylicPath"
    return -not (Test-Path -LiteralPath (Join-Path $env:OPENPATH_WINDOWS_ROOT 'refuse'))
}
'@

                Set-WeduAgentServiceFirewall

                Get-Content -LiteralPath (Join-Path $script:Root 'firewall.txt') | Should -Be '8.8.8.8 C:\Acrylic'
                Write-FakeFile (Join-Path $script:Root 'refuse')
                { Set-WeduAgentServiceFirewall } | Should -Throw '*firewall was not applied*'
            }

            Context 'Order of a run' {
                BeforeEach {
                    . (Get-LaneFunctionScript 'run-windows-captive-portal-wedu-lab.ps1' 'Invoke-WeduLabRun')
                    foreach ($name in 'Ensure-ArtifactRoot', 'Get-WeduLabConfig', 'Stop-WeduConcurrentOpenPathTasks',
                        'Invoke-WeduSplitDnsPrime', 'Invoke-GatewayControl', 'Invoke-WeduNegativeControls', 'Invoke-HttpProbe',
                        'Test-CaptivePortalEvidence', 'Save-Json', 'Stage-OpenPathDirectRunnerRuntime', 'Set-WeduAgentServiceFirewall',
                        'Enable-ScheduledTask', 'Invoke-WeduSplitDnsProtectedCheck', 'Test-WeduConfiguredUpstreamPortalResolution',
                        'Get-WeduDnsSnapshot', 'Invoke-WeduBrowserProbe', 'Test-WeduPostAuthNetworkFidelity',
                        'Invoke-WeduPostAuthBrowserProbeWithRetry', 'Assert-WeduPostconditions', 'Copy-WeduRecoveryArtifacts',
                        'Copy-Item') {
                        Set-Item -Path "function:$name" -Value { }
                    }
                    $script:Steps = [System.Collections.Generic.List[string]]::new()
                    $script:EngineAtEnd = $null
                    function Get-WeduLabConfig { [pscustomobject]@{ expectedSubnet = 's'; expectedDns = 'd'; gatewayUrl = 'http://gateway' } }
                    function Invoke-GatewayControl { [pscustomobject]@{ success = $true } }
                    function Invoke-WeduNegativeControls { [pscustomobject]@{ success = $true } }
                    function Invoke-HttpProbe { [pscustomobject]@{ location = '' } }
                    function Test-CaptivePortalEvidence { $true }
                    function Stage-OpenPathDirectRunnerRuntime {
                        param($RepoRoot, $InstalledOpenPathRoot, $InstalledRecoveryScriptPath, $MissingArtifactContext, $DnsEngine)
                        $script:Steps.Add("stage $DnsEngine")
                    }
                    function Ensure-WeduDirectRunnerConfig {
                        param($PrimaryDns = 'stale', $SecondaryDns = 'stale')
                        $script:Steps.Add("config $PrimaryDns")
                        [pscustomobject]@{ primaryDNS = $PrimaryDns }
                    }
                    function Initialize-OpenPathE2EWhitelist { param($OpenPathRoot) $script:Steps.Add('whitelist') }
                    function Set-WeduAgentServiceFirewall { $script:Steps.Add('firewall') }
                    function Get-OpenPathE2EDnsEngine { param($OpenPathRoot, $ExpectedEngine) $script:Steps.Add("require $ExpectedEngine") }
                    function Invoke-WeduSplitDnsProtectedCheck {
                        [pscustomobject]@{ portalResolvesInProtectedMode = $true; markerNeverPresent = $true; splitTopologyActive = $true; blockedDomainStillBlocked = $true }
                    }
                    function Assert-WeduLabNetwork { [pscustomobject]@{ labNetworkVerified = $true } }
                    function Get-WeduNetworkSnapshot { [pscustomobject]@{ acrylic = $null; dnsEngine = [pscustomobject]@{ upstreams = @('8.8.8.8') } } }
                    function Test-WeduConfiguredUpstreamPortalResolution {
                        param($ConfiguredUpstream)
                        $script:Steps.Add("probe $ConfiguredUpstream")
                        [pscustomobject]@{ resolves = $false }
                    }
                    function Invoke-WeduBrowserProbe { [pscustomobject]@{ portalReady = $true; finalLoginHost = 'login'; loginSubmitted = $true } }
                    function Test-WeduPostAuthNetworkFidelity { [pscustomobject]@{ postAuthExternalNetworkOpen = $true; postAuthPortalHostStillNetworkOnly = $true } }
                    function Invoke-WeduPostAuthBrowserProbeWithRetry { [pscustomobject]@{ postAuthBrowserNavigationVerified = $true; postAuthFailureKind = 'none' } }
                    function Test-OpenPathProtectionAfter { [pscustomobject]@{ protectedModeRestored = $true; dnsEngine = $script:EngineAtEnd } }
                    function Assert-WeduPostconditions { [pscustomobject]@{ success = $true } }

                    $script:RepoRoot = $script:Root
                    $script:WeduHost = 'nce.wedu.comunidad.madrid'
                    $script:WeduLoginHost = 'login'
                    $script:WatchdogTaskName = 'OpenPath-Watchdog'
                    $script:CaptiveMarkerPath = Join-Path $script:Root 'data\captive-portal-active.json'
                    foreach ($variable in 'NetworkBeforePath', 'BrowserBeforePath', 'SplitDnsProtectedPath', 'ArtifactsRoot', 'DnsBeforePath',
                        'PostAuthNetworkFidelityPath', 'BrowserAfterAuthPath', 'DnsPostAuthPath', 'NetworkAfterPath', 'OpenPathProtectionAfterPath',
                        'WeduAssetHost', 'WeduCdnHost', 'WeduAuthHost', 'InstalledRecoveryScriptPath', 'DetectionUrl') {
                        Set-Variable -Scope Script -Name $variable -Value $script:Root
                    }
                }

                It 'settles openpathd on the network resolver, then forces the stale upstreams and the firewall' {
                    $script:EngineAtEnd = 'openpathd'

                    $result = Invoke-WeduLabRun

                    $script:Steps | Should -Be 'config 10.77.0.53', 'whitelist', 'stage openpathd', 'config stale', 'firewall', 'require openpathd', 'probe 8.8.8.8'
                    $result.dnsEngine | Should -Be 'openpathd'
                    $result.success | Should -BeTrue
                }

                It 'leaves the upstream order of an Acrylic run as it was' {
                    $script:WeduDnsEngine = 'acrylic'
                    $script:EngineAtEnd = 'acrylic'

                    $result = Invoke-WeduLabRun

                    $script:Steps | Should -Be 'stage acrylic', 'config stale', 'require acrylic', 'probe stale'
                    $result.dnsEngine | Should -Be 'acrylic'
                    $result.success | Should -BeTrue
                }

                It 'refuses an engine it does not know before it touches the machine' {
                    $script:WeduDnsEngine = 'dnsmasq'

                    { Invoke-WeduLabRun } | Should -Throw '*acrylic or openpathd*'
                    $script:Steps.Count | Should -Be 0
                }
            }

            It 'writes the upstreams it is given, and the stale ones without them' {
                $path = Join-Path $script:Root 'data\config.json'

                $null = Ensure-WeduDirectRunnerConfig -PrimaryDns '10.77.0.53' -SecondaryDns '10.77.0.53'
                (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).primaryDNS | Should -Be '10.77.0.53'

                (Ensure-WeduDirectRunnerConfig).primaryDNS | Should -Be '8.8.8.8'
                (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).secondaryDNS | Should -Be '8.8.4.4'
            }
        }

        Context 'Captive portal navigation' {
            BeforeEach {
                . (Get-LaneFunctionScript 'run-windows-captive-portal-navigation.ps1' 'Test-ProtectedModeBlocksFixtureHost',
                    'Test-BlockedDomainStillBlocked', 'Confirm-NavigationDnsEngine', 'Copy-CaptivePortalEnvironmentSnapshots',
                    'Get-RedactedConfigSnapshot', 'Save-Json')

                $script:FixtureHost = 'nce.127.0.0.1.sslip.io'
                $script:ArtifactsRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
                New-Item -ItemType Directory -Path $script:ArtifactsRoot -Force | Out-Null
                $script:ConfigSnapshotPath = Join-Path $script:ArtifactsRoot 'captive-portal-config-snapshot.json'
                $script:AcrylicHostsSnapshotPath = Join-Path $script:ArtifactsRoot 'AcrylicHosts.txt.captive-portal-snapshot'
                $script:AcrylicConfigurationSnapshotPath = Join-Path $script:ArtifactsRoot 'AcrylicConfiguration.ini.captive-portal-snapshot'
                function Get-AcrylicPath { $script:AcrylicRoot }
                Mock Write-OpenPathE2EDnsEngineDiagnostics { }
                Mock Invoke-OpenPathE2EDnsEngineSettle { [pscustomobject]@{ Settled = $true; Engine = 'openpathd' } }
            }

            It '<Verdict> the fixture host and the unlisted name with <Case>' -ForEach @(
                @{ Case = 'NXDOMAIN'; Answer = @(3, 0); Verdict = 'blocks'; Blocked = $true }
                @{ Case = 'NODATA'; Answer = @(0, 0); Verdict = 'blocks'; Blocked = $true }
                @{ Case = 'an address'; Answer = @(0, 1); Verdict = 'does not block'; Blocked = $false }
                @{ Case = 'no reply'; Answer = $null; Verdict = 'does not block'; Blocked = $false }
            ) {
                $script:Reply = $Answer

                (Test-ProtectedModeBlocksFixtureHost).blocked | Should -Be $Blocked
                (Test-BlockedDomainStillBlocked).blocked | Should -Be $Blocked
            }

            It 'gives the lane a whitelist and settles on openpathd' {
                Confirm-NavigationDnsEngine

                Get-Content -LiteralPath (Join-Path $script:Root 'data\whitelist.txt') | Should -Be '## WHITELIST', 'www.msftconnecttest.com'
                Should -Invoke Invoke-OpenPathE2EDnsEngineSettle -Times 1 -Exactly -ParameterFilter { $OpenPathRoot -eq $script:Root }
            }

            It 'keeps the whitelist of a machine that has one' {
                $path = Join-Path $script:Root 'data\whitelist.txt'
                Write-FakeFile $path 'kept'

                Confirm-NavigationDnsEngine

                Get-Content -LiteralPath $path | Should -Be 'kept'
            }

            It 'fails when the lane does not end on openpathd' {
                Mock Invoke-OpenPathE2EDnsEngineSettle { [pscustomobject]@{ Settled = $false; ReasonCode = 'dns-engine-no-staged-binary' } }

                { Confirm-NavigationDnsEngine } | Should -Throw '*dns-engine-no-staged-binary*'
            }

            It 'does not take the files of a stopped Acrylic as evidence of openpathd' {
                Set-CaptiveMachine

                $snapshots = Copy-CaptivePortalEnvironmentSnapshots

                $script:AcrylicHostsSnapshotPath | Should -Not -Exist
                @($snapshots.files) | Should -Not -Contain 'AcrylicHosts.txt.captive-portal-snapshot'
                Should -Invoke Write-OpenPathE2EDnsEngineDiagnostics -Times 1 -Exactly
            }

            It 'keeps the Acrylic files of a machine on Acrylic' {
                Set-CaptiveMachine -State 'acrylic'

                $snapshots = Copy-CaptivePortalEnvironmentSnapshots

                @($snapshots.files) | Should -Contain 'AcrylicHosts.txt.captive-portal-snapshot'
                @($snapshots.files) | Should -Contain 'AcrylicConfiguration.ini.captive-portal-snapshot'
            }
        }
    }

    Context 'Diagnostics' {
        It 'collects the record, the state, the log and the service states' {
            Write-EngineRecord -Engine acrylic -Failure 'dns-engine-gate-port53'
            Write-AgentState
            Write-FakeFile (Join-Path $script:Root 'data\logs\openpath.log') '[openpathd] line'
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc' -Status Stopped -StartType Manual
            $output = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))

            Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $script:Root -OutputDirectory $output

            foreach ($name in 'dns-engine.json', 'openpathd-state.json', 'openpath.log', 'dns-engine-summary.json') {
                Join-Path $output $name | Should -Exist
            }
            $summary = Get-Content -LiteralPath (Join-Path $output 'dns-engine-summary.json') -Raw | ConvertFrom-Json
            $summary.services.openpathd.status | Should -Be 'Stopped'
            $summary.services.openpathd.startType | Should -Be 'Manual'
            $summary.services.acrylic | Should -BeNullOrEmpty
        }

        It 'keeps the whitelist token out of what it <Way>' -ForEach @(@{ Way = 'copies' }, @{ Way = 'prints' }) {
            Write-FakeFile (Join-Path $script:Root 'data\logs\openpath.log') 'Downloading whitelist from http://127.0.0.1:1/w/secret-token/whitelist.txt?token=other-secret'
            $script:Printed = [System.Collections.Generic.List[string]]::new()
            Mock Write-Host { $script:Printed.Add([string]$Object) }

            if ($Way -eq 'copies') {
                $output = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
                Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $script:Root -OutputDirectory $output
                $text = Get-Content -LiteralPath (Join-Path $output 'openpath.log') -Raw
            }
            else {
                Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $script:Root
                $text = $script:Printed -join "`n"
            }

            $text | Should -BeLike '*/w/?redacted?/whitelist.txt*'
            $text | Should -Not -Match 'secret'
        }

        It 'does not fail on a machine that has nothing' {
            Mock Get-NetUDPEndpoint { throw 'no such provider' }

            { Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot (Join-Path $TestDrive 'absent') } | Should -Not -Throw
        }
    }

    Context 'Runner reset' {
        BeforeEach {
            $script:DeleteExitCode = 0
            Mock Invoke-OpenPathScDelete {
                if ($script:DeleteExitCode -eq 0) { $script:Services.Remove($ServiceName) }
                [pscustomobject]@{ ExitCode = $script:DeleteExitCode; Output = 'sc output' }
            }
            Mock Stop-Service { if ($script:Services[[string]$Name]) { $script:Services[[string]$Name].Status = 'Stopped' } }
        }

        It 'does nothing on a machine that has neither engine' {
            @(Remove-OpenPathE2EDnsEngineService).Count | Should -Be 0

            Should -Invoke Invoke-OpenPathScDelete -Times 0 -Exactly
            Should -Invoke Set-Service -Times 0 -Exactly
        }

        It 'deletes a registered openpathd and keeps Acrylic, stopped' {
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'
            $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc'

            @(Remove-OpenPathE2EDnsEngineService).Count | Should -Be 0

            Should -Invoke Invoke-OpenPathScDelete -Times 1 -Exactly -ParameterFilter { $ServiceName -eq 'OpenPathAgentSvc' }
            Should -Invoke Stop-Service -ParameterFilter { $Name -eq 'AcrylicDNSProxySvc' -and $NoWait }
            $script:Services['AcrylicDNSProxySvc'].Status | Should -Be 'Stopped'
            Should -Invoke Set-Service -Times 0 -Exactly
        }

        It 'accepts an openpathd that is already marked for deletion and ends its process' {
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc' -Status StopPending
            $script:DeleteExitCode = 1072
            $script:Processes[4242] = 'openpathd'
            Mock Stop-Service { }
            Mock Get-CimInstance { [pscustomobject]@{ Name = 'OpenPathAgentSvc'; ProcessId = 4242 } }
            Mock Get-Process { if ($script:Processes[4242]) { [pscustomobject]@{ Id = 4242; ProcessName = 'openpathd' } } }
            Mock Stop-Process { $script:Processes.Remove(4242) }
            Mock Wait-Process { }

            @(Remove-OpenPathE2EDnsEngineService).Count | Should -Be 0

            Should -Invoke Stop-Process -Times 1 -Exactly
        }

        It 'reports an openpathd that cannot be deleted and still looks after Acrylic' {
            $script:Services['OpenPathAgentSvc'] = New-FakeService 'OpenPathAgentSvc'
            $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc' -StartType Disabled
            $script:DeleteExitCode = 5

            $failures = @(Remove-OpenPathE2EDnsEngineService)

            $failures.Count | Should -Be 1
            $failures[0] | Should -BeLike '*openpathd*exited with 5*'
            Should -Invoke Set-Service -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'AcrylicDNSProxySvc' -and $StartupType -eq 'Automatic'
            }
        }

        It 'reports an Acrylic that stays disabled' {
            $script:Services['AcrylicDNSProxySvc'] = New-FakeService 'AcrylicDNSProxySvc' -Status Stopped -StartType Disabled
            Mock Set-Service { throw 'access denied' }

            @(Remove-OpenPathE2EDnsEngineService) | Should -BeLike '*Acrylic*access denied*'
        }

        It 'takes every adapter off the loopback resolver' {
            $script:Dns = @{ 1 = @('127.0.0.1'); 7 = @('127.0.0.1'); 9 = @('10.0.0.1', '::1'); 11 = @('192.168.1.1') }
            Mock Get-DnsClientServerAddress {
                foreach ($index in $script:Dns.Keys) {
                    [pscustomobject]@{ InterfaceIndex = $index; ServerAddresses = $script:Dns[$index] }
                }
            }
            Mock Set-DnsClientServerAddress {
                # The real parameter is a list.
                $index = [int]@($InterfaceIndex)[0]
                if (-not $ResetServerAddresses) { $script:Dns[$index] = @($ServerAddresses) }
                else { $script:Dns[$index] = @() }
            }

            @(Reset-OpenPathE2ELoopbackResolver -ServerAddresses '1.1.1.1', '8.8.8.8').Count | Should -Be 0

            $script:Dns[7] | Should -Be @('1.1.1.1', '8.8.8.8')
            $script:Dns[9] | Should -Be @('1.1.1.1', '8.8.8.8')
            $script:Dns[11] | Should -Be @('192.168.1.1')
            Should -Invoke Set-DnsClientServerAddress -Times 0 -Exactly -ParameterFilter { @($InterfaceIndex)[0] -in 1, 11 }
        }

        It 'reports an adapter that keeps a loopback resolver' {
            Mock Get-DnsClientServerAddress { [pscustomobject]@{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1') } }
            Mock Set-DnsClientServerAddress { }

            @(Reset-OpenPathE2ELoopbackResolver -ServerAddresses '1.1.1.1') | Should -BeLike '*adapter 7*'
        }
    }
}
