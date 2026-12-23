Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

Describe "DNS engine layer" {
    BeforeAll {
        if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) {
            function global:Get-Service { param([string[]]$Name, [string[]]$DisplayName) }
        }
        if (-not (Get-Command -Name Start-Service -ErrorAction SilentlyContinue)) {
            function global:Start-Service { param([string[]]$Name) }
        }
        if (-not (Get-Command -Name Stop-Service -ErrorAction SilentlyContinue)) {
            function global:Stop-Service { param([string[]]$Name, [switch]$Force, [switch]$NoWait) }
        }
        if (-not (Get-Command -Name Set-Service -ErrorAction SilentlyContinue)) {
            function global:Set-Service { param($Name, $StartupType) }
        }
        if (-not (Get-Command -Name Get-NetUDPEndpoint -ErrorAction SilentlyContinue)) {
            function global:Get-NetUDPEndpoint { param($LocalAddress, $LocalPort) }
        }

        Import-Module (Join-Path $PSScriptRoot ".." "lib" "DNS.psm1") -Force -Global -ErrorAction Stop

        $script:defaultInputs = @(
            'config.json',
            'whitelist.txt',
            'captive-portal-active.json',
            'stale-failsafe-state.json',
            'dns-failure-mode.json'
        )

        function Set-TestDataFile {
            param([string]$Name, [AllowEmptyString()][string]$Content)
            [System.IO.File]::WriteAllText((Join-Path $global:agentServiceTestRoot 'data' $Name), $Content)
        }

        function Set-TestEngine {
            param([string]$Engine, [string]$Phase = 'stable')
            Set-TestDataFile -Name 'dns-engine.json' -Content ('{"activeEngine":"' + $Engine + '","phase":"' + $Phase + '"}')
        }

        function Get-TestContentHash {
            param([string]$Content)
            $sha256 = [System.Security.Cryptography.SHA256]::Create()
            try {
                $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Content))
                return [BitConverter]::ToString($bytes).Replace('-', '').ToLowerInvariant()
            }
            finally {
                $sha256.Dispose()
            }
        }

        # What the service publishes: one entry per input, $null when absent.
        function Set-TestServiceState {
            param(
                [hashtable]$Applied = @{},
                [string[]]$Rejected = @(),
                [bool]$Listening = $true,
                [long]$OverlayGeneration = 0,
                [int]$ServicePid = 4242
            )
            $inputs = [ordered]@{}
            foreach ($name in $script:defaultInputs + 'runtime-dependency-overlay.json') {
                $inputs[$name] = if ($Applied.ContainsKey($name)) { Get-TestContentHash -Content $Applied[$name] } else { $null }
            }
            $state = [ordered]@{
                pid                      = $ServicePid
                appliedInputs            = $inputs
                rejectedInputs           = @($Rejected)
                appliedOverlayGeneration = $OverlayGeneration
                dnsListening             = $Listening
            }
            Set-TestDataFile -Name 'openpathd-state.json' -Content ($state | ConvertTo-Json -Depth 4 -Compress)
        }
    }

    BeforeEach {
        $global:agentServiceTestRoot = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path (Join-Path $global:agentServiceTestRoot 'data') -Force | Out-Null
        New-Item -ItemType Directory -Path (Join-Path $global:agentServiceTestRoot 'bin') -Force | Out-Null
        $global:agentServiceTestLogs = @()
        Mock Resolve-OpenPathWindowsRoot {
            if ($OpenPathRoot) { return $OpenPathRoot }
            return $global:agentServiceTestRoot
        } -ModuleName DNS
        Mock Write-OpenPathLog {
            $global:agentServiceTestLogs += [pscustomobject]@{ Message = [string]$Message; Level = [string]$Level }
        } -ModuleName DNS
    }

    AfterAll {
        Remove-Variable -Name agentServiceTestRoot, agentServiceTestLogs, agentServiceTestStatus, agentServiceTestPolls, agentServiceTestCaller -Scope Global -ErrorAction SilentlyContinue
        Remove-Item Function:\Invoke-AgentServiceTestRestartCaller -ErrorAction SilentlyContinue
    }

    Context "Engine record" {
        # Serves mirrors serves_dns() in rust/crates/openpathd/src/policy_loader.rs:
        # activeEngine=openpathd or phase=switching, compared as exact strings.
        It "Reads <Case> as <Engine>/<Phase>" -TestCases @(
            @{ Case = 'a missing record'; Content = $null; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'an empty file'; Content = ''; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'blank text'; Content = "  `r`n"; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'a zero-filled file'; Content = "`0`0`0`0"; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'a truncated record'; Content = '{"activeEngine":"openpathd","phase":"stab'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'a JSON null'; Content = 'null'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'a one-element array'; Content = '[{"activeEngine":"openpathd"}]'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'openpathd stable'; Content = '{"activeEngine":"openpathd","phase":"stable"}'; Engine = 'openpathd'; Phase = 'stable'; Serves = $true }
            @{ Case = 'openpathd without phase'; Content = '{"activeEngine":"openpathd"}'; Engine = 'openpathd'; Phase = 'stable'; Serves = $true }
            @{ Case = 'a record with a BOM'; Content = "$([char]0xFEFF){`"activeEngine`":`"openpathd`"}"; Engine = 'openpathd'; Phase = 'stable'; Serves = $true }
            @{ Case = 'acrylic switching'; Content = '{"activeEngine":"acrylic","phase":"switching"}'; Engine = 'acrylic'; Phase = 'switching'; Serves = $true }
            @{ Case = 'openpathd switching'; Content = '{"activeEngine":"openpathd","phase":"switching"}'; Engine = 'openpathd'; Phase = 'switching'; Serves = $true }
            @{ Case = 'an unknown engine'; Content = '{"activeEngine":"other","phase":"stable"}'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'an unknown engine while switching'; Content = '{"activeEngine":"other","phase":"switching"}'; Engine = 'acrylic'; Phase = 'switching'; Serves = $true }
            @{ Case = 'an unknown phase'; Content = '{"activeEngine":"openpathd","phase":"paused"}'; Engine = 'openpathd'; Phase = 'stable'; Serves = $true }
            @{ Case = 'a differently cased value'; Content = '{"activeEngine":"OpenPathd","phase":"Switching"}'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'a differently cased key'; Content = '{"ActiveEngine":"openpathd"}'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
            @{ Case = 'a non-string value'; Content = '{"activeEngine":["openpathd"]}'; Engine = 'acrylic'; Phase = 'stable'; Serves = $false }
        ) {
            if ($null -ne $Content) { Set-TestDataFile -Name 'dns-engine.json' -Content $Content }

            $state = Get-OpenPathDnsEngineState

            $state.ActiveEngine | Should -BeExactly $Engine
            $state.Phase | Should -BeExactly $Phase
            ($state.ActiveEngine -ceq 'openpathd' -or $state.Phase -ceq 'switching') | Should -Be $Serves
        }

        It "Reads a record that is not UTF-8 as acrylic, like the service" {
            $path = Join-Path $global:agentServiceTestRoot 'data' 'dns-engine.json'
            [System.IO.File]::WriteAllText($path, '{"activeEngine":"openpathd"}', [System.Text.Encoding]::Unicode)

            (Get-OpenPathDnsEngineState).ActiveEngine | Should -BeExactly 'acrylic'
        }

        It "Returns the binary hash and the last failure with an ISO date" {
            Set-TestDataFile -Name 'dns-engine.json' -Content '{"activeEngine":"openpathd","phase":"stable","binarySha256":"abc","lastFailure":{"binarySha256":"def","reason":"health-check","at":"2026-12-20T10:00:00.0000000Z"}}'

            $state = Get-OpenPathDnsEngineState -OpenPathRoot $global:agentServiceTestRoot

            $state.RecordPresent | Should -BeTrue
            $state.BinarySha256 | Should -BeExactly 'abc'
            $state.LastFailure.binarySha256 | Should -BeExactly 'def'
            $state.LastFailure.reason | Should -BeExactly 'health-check'
            $state.LastFailure.at | Should -BeExactly '2026-12-20T10:00:00.0000000Z'
        }

        It "Reports no record, hash or failure when the file is missing" {
            $state = Get-OpenPathDnsEngineState

            $state.RecordPresent | Should -BeFalse
            $state.BinarySha256 | Should -BeNullOrEmpty
            $state.LastFailure | Should -BeNullOrEmpty
        }

        It "Re-reads the record on every call" {
            Mock Get-AcrylicService { [pscustomobject]@{ Name = 'AcrylicDNSProxySvc' } } -ModuleName DNS
            Mock Get-Service { [pscustomobject]@{ Name = 'OpenPathAgentSvc' } } -ModuleName DNS

            Set-TestEngine -Engine 'acrylic'
            (Get-OpenPathDnsEngineService).Name | Should -Be 'AcrylicDNSProxySvc'
            Set-TestEngine -Engine 'openpathd'
            (Get-OpenPathDnsEngineService).Name | Should -Be 'OpenPathAgentSvc'
        }
    }

    Context "Service state file" {
        BeforeEach {
            Mock Get-Process { [pscustomobject]@{ Id = 4242; ProcessName = 'openpathd' } } -ModuleName DNS -ParameterFilter { $Id -eq 4242 }
        }

        It "Returns the published state of a live openpathd" {
            Set-TestServiceState -OverlayGeneration 7

            $state = Get-OpenPathAgentServiceState

            $state.appliedOverlayGeneration | Should -Be 7
            $state.dnsListening | Should -BeTrue
        }

        It "Returns nothing when the file is missing or truncated" {
            Get-OpenPathAgentServiceState | Should -BeNullOrEmpty
            Set-TestDataFile -Name 'openpathd-state.json' -Content '{"pid":4242,'
            Get-OpenPathAgentServiceState | Should -BeNullOrEmpty
        }

        It "Ignores the file a dead process left behind" {
            Set-TestServiceState -ServicePid 2147483000

            Get-OpenPathAgentServiceState | Should -BeNullOrEmpty
        }

        It "Ignores a pid that now belongs to another program" {
            Set-TestServiceState -ServicePid $PID

            Get-OpenPathAgentServiceState | Should -BeNullOrEmpty
        }
    }

    Context "Reload over the pipe" {
        BeforeEach {
            $script:pipeName = 'openpath-test-' + [Guid]::NewGuid().ToString('N')
            InModuleScope DNS -Parameters @{ Name = $script:pipeName } {
                param($Name)
                $script:OpenPathAgentServicePipeName = $Name
            }
        }

        AfterAll {
            InModuleScope DNS { $script:OpenPathAgentServicePipeName = 'OpenPathAgentControl' }
        }

        It "Writes exactly one reload line, without BOM" {
            # the input buffer that openpathd gives its pipe: without one, Windows
            # holds the writer until somebody reads
            $server = [System.IO.Pipes.NamedPipeServerStream]::new(
                $script:pipeName,
                [System.IO.Pipes.PipeDirection]::In,
                1,
                [System.IO.Pipes.PipeTransmissionMode]::Byte,
                [System.IO.Pipes.PipeOptions]::Asynchronous,
                8192,
                0)
            try {
                $accept = $server.WaitForConnectionAsync()

                Send-OpenPathAgentServiceReload -TimeoutMs 2000 | Should -BeTrue

                $accept.Wait(2000) | Should -BeTrue
                $received = [System.IO.MemoryStream]::new()
                $server.CopyTo($received)
                $expected = [System.Text.Encoding]::ASCII.GetBytes('{"event":"reload-dns"}' + "`n")
                [BitConverter]::ToString($received.ToArray()) | Should -BeExactly ([BitConverter]::ToString($expected))
            }
            finally {
                $server.Dispose()
            }
        }

        It "Gives up on a program that took the pipe name and never reads" -Skip:(-not $IsWindows) {
            $server = [System.IO.Pipes.NamedPipeServerStream]::new(
                $script:pipeName,
                [System.IO.Pipes.PipeDirection]::In,
                1,
                [System.IO.Pipes.PipeTransmissionMode]::Byte,
                [System.IO.Pipes.PipeOptions]::Asynchronous,
                0,
                0)
            try {
                $null = $server.WaitForConnectionAsync()
                $clock = [System.Diagnostics.Stopwatch]::StartNew()

                Send-OpenPathAgentServiceReload -TimeoutMs 200 | Should -BeFalse

                $clock.ElapsedMilliseconds | Should -BeLessThan 5000
            }
            finally {
                $server.Dispose()
            }
        }

        It "Returns false when nothing listens on the pipe" {
            Send-OpenPathAgentServiceReload -TimeoutMs 20 | Should -BeFalse
        }
    }

    Context "Waiting for the policy" {
        BeforeEach {
            $global:agentServiceTestPolls = 0
            Mock Get-Process { [pscustomobject]@{ Id = 4242; ProcessName = 'openpathd' } } -ModuleName DNS
        }

        It "Confirms when every input matches the file on disk, absent ones included" {
            Set-TestDataFile -Name 'whitelist.txt' -Content 'a.example'
            Set-TestServiceState -Applied @{ 'whitelist.txt' = 'a.example' }

            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 2000

            $result.Confirmed | Should -BeTrue
            $result.ElapsedMs | Should -BeLessThan 1000
        }

        It "Does not compare the overlay by default" {
            Set-TestDataFile -Name 'runtime-dependency-overlay.json' -Content '{"generation":2}'
            Set-TestServiceState -Applied @{ 'runtime-dependency-overlay.json' = '{"generation":1}' }

            (Wait-OpenPathAgentServicePolicy -TimeoutMs 100).Confirmed | Should -BeTrue
        }

        It "Does not accept the overlay as an input name" {
            { Wait-OpenPathAgentServicePolicy -InputName 'runtime-dependency-overlay.json' -TimeoutMs 0 } |
                Should -Throw -ErrorId 'ParameterArgumentValidationError*'
        }

        It "Refuses a stale input and names it" {
            Set-TestDataFile -Name 'whitelist.txt' -Content 'b.example'
            Set-TestServiceState -Applied @{ 'whitelist.txt' = 'a.example' }

            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 120

            $result.Confirmed | Should -BeFalse
            $result.Reason | Should -Match 'whitelist\.txt'
            $result.ElapsedMs | Should -BeGreaterOrEqual 120
        }

        It "Refuses a removed file the service still reports" {
            Set-TestServiceState -Applied @{ 'captive-portal-active.json' = '{}' }

            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 0

            $result.Confirmed | Should -BeFalse
            $result.Reason | Should -Match 'captive-portal-active\.json'
        }

        It "Compares only the requested inputs" {
            Set-TestDataFile -Name 'config.json' -Content '{}'
            Set-TestDataFile -Name 'whitelist.txt' -Content 'a.example'
            Set-TestServiceState -Applied @{ 'whitelist.txt' = 'a.example' }

            (Wait-OpenPathAgentServicePolicy -InputName 'whitelist.txt' -TimeoutMs 0).Confirmed | Should -BeTrue
            (Wait-OpenPathAgentServicePolicy -TimeoutMs 0).Confirmed | Should -BeFalse
        }

        It "Hashes the file again at each poll" {
            Set-TestDataFile -Name 'whitelist.txt' -Content 'old.example'
            Set-TestServiceState -Applied @{ 'whitelist.txt' = 'new.example' }
            Mock Get-Process {
                $global:agentServiceTestPolls++
                if ($global:agentServiceTestPolls -eq 3) {
                    [System.IO.File]::WriteAllText((Join-Path $global:agentServiceTestRoot 'data' 'whitelist.txt'), 'new.example')
                }
                [pscustomobject]@{ Id = 4242; ProcessName = 'openpathd' }
            } -ModuleName DNS

            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 2000

            $result.Confirmed | Should -BeTrue
            $global:agentServiceTestPolls | Should -BeGreaterOrEqual 3
        }

        It "Refuses while the service is not listening" {
            Set-TestServiceState -Listening $false

            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 80

            $result.Confirmed | Should -BeFalse
            $result.Reason | Should -Be 'dns-not-listening'
        }

        It "Refuses without a state file" {
            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 0

            $result.Confirmed | Should -BeFalse
            $result.Reason | Should -Be 'service-state-unavailable'
        }

        It "Reports the rejected input once the wait is over" {
            Set-TestDataFile -Name 'whitelist.txt' -Content 'broken'
            Set-TestServiceState -Applied @{ 'whitelist.txt' = 'a.example' } -Rejected 'whitelist.txt'

            $result = Wait-OpenPathAgentServicePolicy -TimeoutMs 120

            $result.Confirmed | Should -BeFalse
            $result.Reason | Should -Be 'rejected-input:whitelist.txt'
            $result.ElapsedMs | Should -BeGreaterOrEqual 120
        }

        It "Confirms a corrected file the service had rejected" {
            Set-TestDataFile -Name 'whitelist.txt' -Content 'fixed.example'
            Set-TestServiceState -Applied @{ 'whitelist.txt' = 'a.example' } -Rejected 'whitelist.txt'
            Mock Start-Sleep {
                Set-TestServiceState -Applied @{ 'whitelist.txt' = 'fixed.example' }
            } -ModuleName DNS

            (Wait-OpenPathAgentServicePolicy -TimeoutMs 2000).Confirmed | Should -BeTrue
        }

        It "Confirms the overlay only by its applied generation" {
            Set-TestServiceState -OverlayGeneration 3
            (Wait-OpenPathAgentServicePolicy -OverlayGeneration 3 -TimeoutMs 0).Confirmed | Should -BeTrue

            $result = Wait-OpenPathAgentServicePolicy -OverlayGeneration 4 -TimeoutMs 0
            $result.Confirmed | Should -BeFalse
            $result.Reason | Should -Match 'overlay'
        }

        It "Ignores a rejected input the caller did not ask about" {
            Set-TestServiceState -Rejected 'config.json'

            (Wait-OpenPathAgentServicePolicy -InputName 'whitelist.txt' -TimeoutMs 0).Confirmed | Should -BeTrue
        }
    }

    Context "Policy reload" {
        It "Still waits when the pipe cannot be reached, and stays silent when confirmed" {
            Mock Send-OpenPathAgentServiceReload { $false } -ModuleName DNS
            Mock Wait-OpenPathAgentServicePolicy { [pscustomobject]@{ Confirmed = $true; Reason = 'confirmed'; ElapsedMs = 40 } } -ModuleName DNS

            $result = Invoke-OpenPathAgentServicePolicyReload -InputName 'whitelist.txt' -OverlayGeneration 5 -TimeoutMs 300

            $result.Confirmed | Should -BeTrue
            Should -Invoke Send-OpenPathAgentServiceReload -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Wait-OpenPathAgentServicePolicy -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                $InputName -eq 'whitelist.txt' -and $OverlayGeneration -eq 5 -and $TimeoutMs -eq 300
            }
            $global:agentServiceTestLogs.Count | Should -Be 0
        }

        It "Logs one warning with the reason when not confirmed" {
            Mock Send-OpenPathAgentServiceReload { $true } -ModuleName DNS
            Mock Wait-OpenPathAgentServicePolicy { [pscustomobject]@{ Confirmed = $false; Reason = 'stale-input:whitelist.txt'; ElapsedMs = 2000 } } -ModuleName DNS

            (Invoke-OpenPathAgentServicePolicyReload).Confirmed | Should -BeFalse

            $global:agentServiceTestLogs.Count | Should -Be 1
            $global:agentServiceTestLogs[0].Level | Should -Be 'WARN'
            $global:agentServiceTestLogs[0].Message | Should -Match 'stale-input:whitelist\.txt'
        }

        It "Logs one line when the confirmation was slow" {
            Mock Send-OpenPathAgentServiceReload { $true } -ModuleName DNS
            Mock Wait-OpenPathAgentServicePolicy { [pscustomobject]@{ Confirmed = $true; Reason = 'confirmed'; ElapsedMs = 800 } } -ModuleName DNS

            Invoke-OpenPathAgentServicePolicyReload | Out-Null

            $global:agentServiceTestLogs.Count | Should -Be 1
            $global:agentServiceTestLogs[0].Level | Should -Not -Be 'WARN'
            $global:agentServiceTestLogs[0].Message | Should -Match '800'
        }
    }

    Context "Neutral operations with Acrylic" {
        It "Passes the policy to Update-AcrylicHost and returns its result" {
            Mock Update-AcrylicHost { $false } -ModuleName DNS

            Update-OpenPathDnsPolicy -WhitelistedDomains @('a.example') -BlockedSubdomains @('b.a.example') | Should -BeFalse

            Should -Invoke Update-AcrylicHost -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                $WhitelistedDomains -eq 'a.example' -and $BlockedSubdomains -eq 'b.a.example'
            }
        }

        It "Passes the restart arguments to Restart-AcrylicService" {
            Mock Restart-AcrylicService { $true } -ModuleName DNS

            Restart-OpenPathDnsEngine -TimeoutSeconds 7 -SkipBatchFallback -ContentChanged | Should -BeTrue

            Should -Invoke Restart-AcrylicService -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                $TimeoutSeconds -eq 7 -and [bool]$SkipBatchFallback -and [bool]$ContentChanged
            }
        }

        It "Keeps the real caller in the restart log field" {
            $global:agentServiceTestCaller = ''
            Mock Invoke-OpenPathAcrylicRestart { $global:agentServiceTestCaller = $Caller; $true } -ModuleName DNS
            function global:Invoke-AgentServiceTestRestartCaller { Restart-OpenPathDnsEngine }

            Invoke-AgentServiceTestRestartCaller | Should -BeTrue

            $global:agentServiceTestCaller | Should -Be 'Invoke-AgentServiceTestRestartCaller'
        }

        It "Delegates start, auto-start and the service lookup" {
            Mock Start-AcrylicService { $true } -ModuleName DNS
            Mock Set-AcrylicServiceAutoStart { $false } -ModuleName DNS
            Mock Get-AcrylicService { [pscustomobject]@{ Name = 'AcrylicDNSProxySvc' } } -ModuleName DNS

            Start-OpenPathDnsEngine | Should -BeTrue
            Set-OpenPathDnsEngineAutoStart | Should -BeFalse
            (Get-OpenPathDnsEngineService).Name | Should -Be 'AcrylicDNSProxySvc'
            Should -Invoke Start-AcrylicService -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Set-AcrylicServiceAutoStart -ModuleName DNS -Times 1 -Exactly
        }

        It "Stops Acrylic through Stop-AcrylicService" {
            Mock Stop-AcrylicService { $true } -ModuleName DNS

            Stop-OpenPathDnsEngine | Should -BeTrue
            Stop-OpenPathDnsEngine -WhatIf | Should -BeFalse

            Should -Invoke Stop-AcrylicService -ModuleName DNS -Times 1 -Exactly
        }

        It "Changes nothing with -WhatIf" {
            Mock Get-AcrylicPath { $global:agentServiceTestRoot } -ModuleName DNS
            Mock Invoke-OpenPathPolicyStateLocked { $true } -ModuleName DNS
            Mock Invoke-OpenPathAcrylicRestart { $true } -ModuleName DNS
            Mock Ensure-AcrylicService { $true } -ModuleName DNS
            Mock Set-AcrylicServiceAutoStart { $true } -ModuleName DNS

            Update-OpenPathDnsPolicy -WhitelistedDomains @('a.example') -WhatIf | Should -BeFalse
            Restart-OpenPathDnsEngine -WhatIf | Should -BeFalse
            Start-OpenPathDnsEngine -WhatIf | Should -BeFalse
            Set-OpenPathDnsEngineAutoStart -WhatIf | Should -BeFalse

            Should -Invoke Invoke-OpenPathPolicyStateLocked -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathAcrylicRestart -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Ensure-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Set-AcrylicServiceAutoStart -ModuleName DNS -Times 0 -Exactly
        }
    }

    Context "Neutral operations with openpathd" {
        BeforeEach {
            Set-TestEngine -Engine 'openpathd'
            $global:agentServiceTestStatus = 'Running'
            Mock Get-Service {
                [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = $global:agentServiceTestStatus; StartType = 'Manual' }
            } -ModuleName DNS
            Mock Start-Service { $global:agentServiceTestStatus = 'Running' } -ModuleName DNS
            Mock Stop-Service { $global:agentServiceTestStatus = 'Stopped' } -ModuleName DNS
            Mock Set-Service { } -ModuleName DNS
            Mock Test-OpenPathDnsControlQuery { $true } -ModuleName DNS
            Mock Invoke-OpenPathAgentServicePolicyReload { [pscustomobject]@{ Confirmed = $true; Reason = 'confirmed'; ElapsedMs = 1 } } -ModuleName DNS
            Mock Update-AcrylicHost { $true } -ModuleName DNS
            Mock Restart-AcrylicService { $true } -ModuleName DNS
        }

        It "Leaves the policy files to the service" {
            Update-OpenPathDnsPolicy -WhitelistedDomains @('a.example') | Should -BeTrue

            Should -Invoke Update-AcrylicHost -ModuleName DNS -Times 0 -Exactly
        }

        It "Reloads a running service without restarting it" {
            Restart-OpenPathDnsEngine -ContentChanged -SkipBatchFallback | Should -BeTrue

            Should -Invoke Invoke-OpenPathAgentServicePolicyReload -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Start-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Stop-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Restart-AcrylicService -ModuleName DNS -Times 0 -Exactly
        }

        It "Starts a stopped service before reloading" {
            $global:agentServiceTestStatus = 'Stopped'

            Restart-OpenPathDnsEngine | Should -BeTrue

            Should -Invoke Start-Service -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Stop-Service -ModuleName DNS -Times 0 -Exactly
        }

        It "Restarts once when the control query gets no answer" {
            $global:agentServiceTestPolls = 0
            Mock Test-OpenPathDnsControlQuery { $global:agentServiceTestPolls++; $global:agentServiceTestPolls -gt 1 } -ModuleName DNS

            Restart-OpenPathDnsEngine -TimeoutSeconds 2 | Should -BeTrue

            Should -Invoke Stop-Service -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $NoWait }
            Should -Invoke Start-Service -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Invoke-OpenPathAgentServicePolicyReload -ModuleName DNS -Times 2 -Exactly
        }

        It "Gives up after one restart when nothing answers" {
            Mock Test-OpenPathDnsControlQuery { $false } -ModuleName DNS

            Restart-OpenPathDnsEngine -TimeoutSeconds 0 | Should -BeFalse

            Should -Invoke Stop-Service -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $NoWait }
            Should -Invoke Start-Service -ModuleName DNS -Times 1 -Exactly
        }

        It "Does not restart for a policy that was not confirmed" {
            Mock Invoke-OpenPathAgentServicePolicyReload { [pscustomobject]@{ Confirmed = $false; Reason = 'rejected-input:whitelist.txt'; ElapsedMs = 1 } } -ModuleName DNS

            Restart-OpenPathDnsEngine | Should -BeFalse

            Should -Invoke Stop-Service -ModuleName DNS -Times 0 -Exactly
        }

        It "Stops the openpathd service without waiting on it and leaves Acrylic alone" {
            Mock Stop-AcrylicService { $true } -ModuleName DNS

            Stop-OpenPathDnsEngine | Should -BeTrue

            $global:agentServiceTestStatus | Should -Be 'Stopped'
            Should -Invoke Stop-Service -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $Name -eq 'OpenPathAgentSvc' -and $NoWait }
            Should -Invoke Stop-AcrylicService -ModuleName DNS -Times 0 -Exactly
        }

        It "Returns false when the service is not registered" {
            Mock Get-Service { } -ModuleName DNS

            Restart-OpenPathDnsEngine | Should -BeFalse
            Start-OpenPathDnsEngine | Should -BeFalse
            Set-OpenPathDnsEngineAutoStart | Should -BeFalse
            Get-OpenPathDnsEngineService | Should -BeNullOrEmpty
            Should -Invoke Start-Service -ModuleName DNS -Times 0 -Exactly
        }

        It "Starts the service and waits for the control query" {
            $global:agentServiceTestStatus = 'Stopped'
            $global:agentServiceTestPolls = 0
            Mock Test-OpenPathDnsControlQuery { $global:agentServiceTestPolls++; $global:agentServiceTestPolls -ge 3 } -ModuleName DNS

            Start-OpenPathDnsEngine -TimeoutSeconds 5 | Should -BeTrue

            Should -Invoke Start-Service -ModuleName DNS -Times 1 -Exactly
            $global:agentServiceTestPolls | Should -Be 3
        }

        It "Does not wait without limit for a service that stays starting" {
            $global:agentServiceTestStatus = 'Stopped'
            Mock Get-Service {
                $service = [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = $global:agentServiceTestStatus; StartType = 'Manual' }
                $service | Add-Member -MemberType ScriptMethod -Name Start -Value { $global:agentServiceTestStatus = 'StartPending' } -PassThru
            } -ModuleName DNS

            Start-OpenPathDnsEngine -TimeoutSeconds 0 | Should -BeFalse

            $global:agentServiceTestStatus | Should -Be 'StartPending'
            Should -Invoke Start-Service -ModuleName DNS -Times 0 -Exactly
        }

        It "Accepts a service that the service manager started first" {
            $global:agentServiceTestStatus = 'Stopped'
            Mock Get-Service {
                $service = [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = $global:agentServiceTestStatus; StartType = 'Manual' }
                $service | Add-Member -MemberType ScriptMethod -Name Start -Value { $global:agentServiceTestStatus = 'Running'; throw 'already running' } -PassThru
            } -ModuleName DNS

            Start-OpenPathDnsEngine -TimeoutSeconds 1 | Should -BeTrue
        }

        It "Fails the start when the control query never answers" {
            Mock Test-OpenPathDnsControlQuery { $false } -ModuleName DNS

            Start-OpenPathDnsEngine -TimeoutSeconds 0 | Should -BeFalse

            Should -Invoke Start-Service -ModuleName DNS -Times 0 -Exactly
        }

        It "Sets the service to start automatically" {
            Set-OpenPathDnsEngineAutoStart | Should -BeTrue

            Should -Invoke Set-Service -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'OpenPathAgentSvc' -and [string]$StartupType -eq 'Automatic'
            }
        }

        It "Changes nothing with -WhatIf" {
            $global:agentServiceTestStatus = 'Stopped'

            Restart-OpenPathDnsEngine -WhatIf | Should -BeFalse
            Start-OpenPathDnsEngine -WhatIf | Should -BeFalse
            Set-OpenPathDnsEngineAutoStart -WhatIf | Should -BeFalse

            Should -Invoke Start-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Stop-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Set-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathAgentServicePolicyReload -ModuleName DNS -Times 0 -Exactly
        }

        It "Touches no engine while <Engine> is switching" -TestCases @(
            @{ Engine = 'openpathd' }
            @{ Engine = 'acrylic' }
        ) {
            Set-TestEngine -Engine $Engine -Phase 'switching'
            $global:agentServiceTestStatus = 'Stopped'
            Mock Start-AcrylicService { $true } -ModuleName DNS
            Mock Stop-AcrylicService { $true } -ModuleName DNS
            Mock Set-AcrylicServiceAutoStart { $true } -ModuleName DNS

            foreach ($operation in @('Restart-OpenPathDnsEngine', 'Start-OpenPathDnsEngine', 'Stop-OpenPathDnsEngine', 'Set-OpenPathDnsEngineAutoStart')) {
                $global:agentServiceTestLogs = @()
                & $operation | Should -BeFalse
                $global:agentServiceTestLogs.Count | Should -Be 1
                $global:agentServiceTestLogs[0].Level | Should -Be 'WARN'
            }

            Should -Invoke Start-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Stop-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Set-Service -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Restart-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Start-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Stop-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Set-AcrylicServiceAutoStart -ModuleName DNS -Times 0 -Exactly
        }
    }

    Context "Proxy state per engine" {
        BeforeEach {
            Set-TestEngine -Engine 'openpathd'
            Set-Content -LiteralPath (Join-Path $global:agentServiceTestRoot 'bin' 'openpathd.exe') -Value 'binary'
            $global:agentServiceTestStatus = 'Running'
            Mock Test-AcrylicInstalled { $true } -ModuleName DNS
            Mock Get-Service { [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = $global:agentServiceTestStatus } } -ModuleName DNS
            Mock Get-NetUDPEndpoint { [pscustomobject]@{ OwningProcess = 4242 } } -ModuleName DNS
            Mock Get-Process { [pscustomobject]@{ Id = 4242; ProcessName = 'openpathd' } } -ModuleName DNS
            Mock Test-OpenPathDnsControlQuery { $true } -ModuleName DNS
        }

        It "Reports listening when openpathd owns the port and answers" {
            $state = Get-OpenPathDnsProxyState

            $state.Engine | Should -Be 'openpathd'
            $state.State | Should -Be 'listening'
            $state.ListenerProcessName | Should -Be 'openpathd'
            $state.AcrylicInstalled | Should -BeTrue
        }

        It "Reports missing without the binary" {
            Remove-Item -LiteralPath (Join-Path $global:agentServiceTestRoot 'bin' 'openpathd.exe')

            (Get-OpenPathDnsProxyState).State | Should -Be 'missing'
        }

        It "Reports missing without the service registration" {
            Mock Get-Service { } -ModuleName DNS

            (Get-OpenPathDnsProxyState).State | Should -Be 'missing'
        }

        It "Reports service-down when the service is not running" {
            $global:agentServiceTestStatus = 'Stopped'

            (Get-OpenPathDnsProxyState).State | Should -Be 'service-down'
        }

        It "Reports service-down when nothing listens" {
            Mock Get-NetUDPEndpoint { throw (New-OpenPathTestNoUdpEndpointError) } -ModuleName DNS

            (Get-OpenPathDnsProxyState).State | Should -Be 'service-down'
        }

        It "Reports unknown when the listener cannot be read" {
            Mock Get-NetUDPEndpoint {
                throw [System.Management.Automation.ErrorRecord]::new(
                    [System.UnauthorizedAccessException]::new('Access is denied'), 'denied',
                    [System.Management.Automation.ErrorCategory]::PermissionDenied, $null)
            } -ModuleName DNS

            (Get-OpenPathDnsProxyState).State | Should -Be 'unknown'
        }

        It "Reports service-down when the control query gets no answer" {
            Mock Test-OpenPathDnsControlQuery { $false } -ModuleName DNS

            (Get-OpenPathDnsProxyState).State | Should -Be 'service-down'
        }

        It "Reports port-conflict when another process owns the port" {
            Mock Get-Process { [pscustomobject]@{ Id = 4242; ProcessName = 'AcrylicService' } } -ModuleName DNS

            $state = Get-OpenPathDnsProxyState

            $state.State | Should -Be 'port-conflict'
            $state.ListenerProcessName | Should -Be 'AcrylicService'
        }

        It "Reports unknown while switching so nobody repairs on it" {
            Set-TestEngine -Engine 'openpathd' -Phase 'switching'
            $global:agentServiceTestStatus = 'Stopped'

            $state = Get-OpenPathDnsProxyState

            $state.State | Should -Be 'unknown'
            $state.Engine | Should -Be 'openpathd'
        }

        It "Names Acrylic as the engine without a record" {
            Remove-Item -LiteralPath (Join-Path $global:agentServiceTestRoot 'data' 'dns-engine.json')
            Mock Test-AcrylicInstalled { $false } -ModuleName DNS

            $state = Get-OpenPathDnsProxyState

            $state.Engine | Should -Be 'acrylic'
            $state.State | Should -Be 'missing'
        }
    }

    Context "Proxy repair per engine" {
        BeforeEach {
            Set-TestEngine -Engine 'openpathd'
            Mock Ensure-AcrylicService { $true } -ModuleName DNS
            Mock Set-AcrylicServiceAutoStart { $true } -ModuleName DNS
            Mock Install-OpenPathAcrylicFromVerifiedArchive { $true } -ModuleName DNS
            Mock Restart-OpenPathDnsEngine { $true } -ModuleName DNS
            Mock Set-OpenPathDnsEngineAutoStart { $true } -ModuleName DNS
        }

        It "Restarts openpathd and fixes its start type for dns_proxy_down" {
            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_proxy_down'

            $result.Attempted | Should -BeTrue
            $result.Repaired | Should -BeTrue
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Set-OpenPathDnsEngineAutoStart -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Ensure-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Set-AcrylicServiceAutoStart -ModuleName DNS -Times 0 -Exactly
        }

        It "Falls back to another engine when a restart does not bring openpathd back" {
            Mock Restart-OpenPathDnsEngine { $false } -ModuleName DNS
            Mock Get-Service { [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = 'Stopped' } } -ModuleName DNS
            Mock Invoke-OpenPathDnsEngineFallback { [pscustomobject]@{ Status = 'Switched'; Engine = 'acrylic'; ReasonCode = 'dns-engine-returned-to-acrylic' } } -ModuleName DNS

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_proxy_down'

            $result.Repaired | Should -BeTrue
            $result.Detail | Should -Be 'dns-engine-returned-to-acrylic'
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName DNS -Times 1 -Exactly
            Should -Invoke Invoke-OpenPathDnsEngineFallback -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $Reason -eq 'dns_proxy_down' }
        }

        It "Counts openpathd serving again during the fallback as repaired" {
            Mock Restart-OpenPathDnsEngine { $false } -ModuleName DNS
            Mock Get-Service { $null } -ModuleName DNS
            Mock Invoke-OpenPathDnsEngineFallback { [pscustomobject]@{ Status = 'Unchanged'; Engine = 'openpathd'; ReasonCode = 'dns-engine-serving' } } -ModuleName DNS

            (Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_proxy_down').Repaired | Should -BeTrue
        }

        It "Says what failed when openpathd cannot be repaired" {
            Mock Restart-OpenPathDnsEngine { $false } -ModuleName DNS
            Mock Get-Service { $null } -ModuleName DNS
            Mock Invoke-OpenPathDnsEngineFallback { [pscustomobject]@{ Status = 'Failed'; Engine = 'openpathd'; ReasonCode = 'dns-engine-fallback-failed' } } -ModuleName DNS

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_proxy_down'

            $result.Repaired | Should -BeFalse
            $result.Detail | Should -Be 'openpathd service did not recover: dns-engine-fallback-failed'
        }

        It "Keeps the engine when openpathd answers and only the policy is unconfirmed" {
            Mock Restart-OpenPathDnsEngine { $false } -ModuleName DNS
            Mock Get-Service { [pscustomobject]@{ Name = 'OpenPathAgentSvc'; Status = 'Running' } } -ModuleName DNS
            Mock Test-OpenPathDnsControlQuery { $true } -ModuleName DNS
            Mock Invoke-OpenPathDnsEngineFallback { } -ModuleName DNS

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_proxy_down'

            $result.Repaired | Should -BeFalse
            Should -Invoke Invoke-OpenPathDnsEngineFallback -ModuleName DNS -Times 0 -Exactly
        }

        It "Falls back for a missing openpathd without reinstalling Acrylic from the cache" {
            $cachePath = Get-OpenPathAcrylicCachePath -OpenPathRoot $global:agentServiceTestRoot
            New-Item -ItemType Directory -Path (Split-Path -Parent $cachePath) -Force | Out-Null
            Set-Content -LiteralPath $cachePath -Value 'payload' -Encoding ASCII
            Mock Invoke-OpenPathDnsEngineFallback { [pscustomobject]@{ Status = 'Failed'; Engine = 'openpathd'; ReasonCode = 'dns-engine-fallback-failed' } } -ModuleName DNS

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_proxy_missing'

            $result.Attempted | Should -BeTrue
            $result.Repaired | Should -BeFalse
            $result.Detail | Should -Match 'openpathd'
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Install-OpenPathAcrylicFromVerifiedArchive -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathDnsEngineFallback -ModuleName DNS -Times 1 -Exactly
        }

        It "Goes straight to the fallback when Acrylic holds port 53" {
            Mock Get-OpenPathDnsListenerProxyState { [pscustomobject]@{ State = 'port-conflict'; ListenerProcessName = 'AcrylicService' } } -ModuleName DNS
            Mock Invoke-OpenPathDnsEngineFallback { [pscustomobject]@{ Status = 'Unchanged'; Engine = 'openpathd'; ReasonCode = 'dns-engine-serving' } } -ModuleName DNS

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_port_conflict'

            $result.Attempted | Should -BeTrue
            $result.Repaired | Should -BeTrue
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathDnsEngineFallback -ModuleName DNS -Times 1 -Exactly -ParameterFilter { $Reason -eq 'dns_port_conflict' }
        }

        It "Leaves a port conflict alone with <Engine> active and <Owner> on the port" -TestCases @(
            @{ Engine = 'openpathd'; Owner = 'dns' }
            @{ Engine = 'openpathd'; Owner = '' }
            @{ Engine = 'acrylic'; Owner = 'AcrylicService' }
            @{ Engine = 'acrylic'; Owner = 'dns' }
        ) {
            param($Engine, $Owner)
            Set-TestEngine -Engine $Engine
            $global:agentServiceTestOwner = $Owner
            Mock Get-OpenPathDnsListenerProxyState { [pscustomobject]@{ State = 'port-conflict'; ListenerProcessName = $global:agentServiceTestOwner } } -ModuleName DNS
            Mock Invoke-OpenPathDnsEngineFallback { } -ModuleName DNS
            Mock Invoke-OpenPathEndpointLockScope { } -ModuleName DNS

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass 'dns_port_conflict'

            $result.Attempted | Should -BeFalse
            $result.Repaired | Should -BeFalse
            Should -Invoke Invoke-OpenPathDnsEngineFallback -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Invoke-OpenPathEndpointLockScope -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Ensure-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Remove-Variable -Name agentServiceTestOwner -Scope Global
        }

        It "Repairs nothing with <Engine> while switching, for <FailureClass>" -TestCases @(
            @{ Engine = 'acrylic'; FailureClass = 'dns_proxy_down' }
            @{ Engine = 'acrylic'; FailureClass = 'dns_proxy_missing' }
            @{ Engine = 'openpathd'; FailureClass = 'dns_proxy_down' }
            @{ Engine = 'openpathd'; FailureClass = 'dns_port_conflict' }
        ) {
            param($Engine, $FailureClass)

            Set-TestEngine -Engine $Engine -Phase 'switching'

            $result = Invoke-OpenPathDnsProxyRepair -FailureClass $FailureClass

            $result.Attempted | Should -BeFalse
            $result.Detail | Should -Be 'DNS engine switch in progress'
            Should -Invoke Restart-OpenPathDnsEngine -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Ensure-AcrylicService -ModuleName DNS -Times 0 -Exactly
            Should -Invoke Install-OpenPathAcrylicFromVerifiedArchive -ModuleName DNS -Times 0 -Exactly
        }
    }

    Context "Split-DNS drift with openpathd" {
        BeforeEach {
            Set-TestEngine -Engine 'openpathd'
            $global:agentServiceTestExpected = @('10.0.0.1', '10.0.0.2')
            $global:agentServiceTestAllowed = @('9.9.9.9', '8.8.4.4', '10.0.0.2', '10.0.0.1')
            function global:Get-OpenPathAgentServiceFirewallAddress { }
            Mock Get-OpenPathAgentServiceFirewallAddress { $global:agentServiceTestAllowed } -ModuleName DNS
            Mock Get-OpenPathExpectedSplitDnsPortalUpstreams { $global:agentServiceTestExpected } -ModuleName DNS
            Mock Get-AcrylicPath { throw 'the Acrylic configuration is no longer written' } -ModuleName DNS
        }

        AfterEach {
            Remove-Item Function:\Get-OpenPathAgentServiceFirewallAddress -ErrorAction SilentlyContinue
            Remove-Variable -Name agentServiceTestExpected, agentServiceTestAllowed -Scope Global -ErrorAction SilentlyContinue
        }

        It "Reads resolvers that the firewall already allows as no drift, in any order" {
            (Test-OpenPathSplitDnsTopologyDrift).Drifted | Should -BeFalse
        }

        It "Reports drift when the firewall blocks a resolver of the new network" {
            $global:agentServiceTestExpected = @('10.0.0.1', '192.168.1.1')

            $drift = Test-OpenPathSplitDnsTopologyDrift

            $drift.Drifted | Should -BeTrue
            $drift.Reason | Should -Be 'firewall-blocks=[192.168.1.1]'
        }

        It "Closes the drift once the firewall is rebuilt" {
            $global:agentServiceTestExpected = @('192.168.1.1')
            (Test-OpenPathSplitDnsTopologyDrift).Drifted | Should -BeTrue

            $global:agentServiceTestAllowed = @('9.9.9.9', '8.8.4.4', '192.168.1.1')

            (Test-OpenPathSplitDnsTopologyDrift).Drifted | Should -BeFalse
        }

        It "Reports no drift without firewall rules, which would never close" {
            $global:agentServiceTestAllowed = @()

            $drift = Test-OpenPathSplitDnsTopologyDrift

            $drift.Drifted | Should -BeFalse
            $drift.Reason | Should -Be 'firewall-rules-missing'
        }

        It "Does not query the firewall when the network needs no portal resolver" {
            $global:agentServiceTestExpected = @()

            (Test-OpenPathSplitDnsTopologyDrift).Drifted | Should -BeFalse
            Should -Invoke Get-OpenPathAgentServiceFirewallAddress -ModuleName DNS -Times 0 -Exactly
        }
    }

    Context "Control query" {
        It "Keeps the Acrylic name as an alias with the same parameters" {
            Mock Test-OpenPathDnsControlQuery { $false } -ModuleName DNS

            Test-OpenPathAcrylicControlQuery -TimeoutSeconds 1 -Server '127.0.0.2' -Port 5353 | Should -BeFalse

            Should -Invoke Test-OpenPathDnsControlQuery -ModuleName DNS -Times 1 -Exactly -ParameterFilter {
                $TimeoutSeconds -eq 1 -and $Server -eq '127.0.0.2' -and $Port -eq 5353
            }
        }
    }
}

Describe "openpathd binary trust" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot ".." "lib" "Common.psm1") -Force -Global -ErrorAction Stop
        Import-Module (Join-Path $PSScriptRoot ".." "lib" "DNS.psm1") -Force -Global -ErrorAction Stop

        $script:exeRelative = 'agent/prebuilt/openpathd.exe'
        $script:metadataRelative = 'agent/prebuilt/openpathd.prebuilt.json'

        function Get-TrustFileHash {
            param([string]$Relative)
            return (Get-FileHash -LiteralPath (Join-Path $script:trustRoot $Relative) -Algorithm SHA256).Hash.ToLowerInvariant()
        }

        function Set-TrustFile {
            param([string]$Relative, [AllowEmptyString()][string]$Content)
            $path = Join-Path $script:trustRoot $Relative
            New-Item -ItemType Directory -Path (Split-Path $path -Parent) -Force | Out-Null
            [System.IO.File]::WriteAllText($path, $Content)
        }

        # The staged pair as the release build writes it.
        function Set-TrustPrebuilt {
            param([string]$Content = 'MZ-openpathd-v1', [hashtable]$Metadata = @{})
            Set-TrustFile -Relative $script:exeRelative -Content $Content
            $values = [ordered]@{
                schemaVersion    = 1
                sourceSha256     = 'a' * 64
                executableSha256 = Get-TrustFileHash -Relative $script:exeRelative
                version          = '4.2.1'
            }
            foreach ($key in $Metadata.Keys) { $values[$key] = $Metadata[$key] }
            Set-TrustFile -Relative $script:metadataRelative -Content ($values | ConvertTo-Json)
        }

        function Get-TrustEntries {
            param([string[]]$Relative, [string]$Separator = '/')
            return @(foreach ($item in $Relative) {
                    [ordered]@{ path = $item.Replace('/', $Separator); sha256 = Get-TrustFileHash -Relative $item }
                })
        }

        function Set-TrustPayloadManifest {
            param([object[]]$Payloads = @(), [hashtable]$Header = @{})
            $manifest = [ordered]@{ schemaVersion = 1 }
            foreach ($key in $Header.Keys) { $manifest[$key] = $Header[$key] }
            $manifest['payloads'] = @($Payloads)
            Set-TrustFile -Relative 'payload-manifest.json' -Content ($manifest | ConvertTo-Json -Depth 6)
        }

        # What the self-updater keeps in the backup directory of one run.
        function Set-TrustRunManifest {
            param([string]$Stamp, [object[]]$Files)
            Set-TrustFile -Relative "data/agent-update/backups/run-$Stamp-0123456789abcdef/manifest.json" `
                -Content ([ordered]@{ version = '4.2.1'; files = @($Files) } | ConvertTo-Json -Depth 6)
        }
    }

    BeforeEach {
        $script:trustRoot = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:trustRoot -Force | Out-Null
        Mock Write-OpenPathLog { } -ModuleName DNS
    }

    Context "Staged binary" {
        It "Reports a missing binary" {
            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Found | Should -BeFalse
            $candidate.Verified | Should -BeFalse
            $candidate.Reason | Should -Be 'agent-service-binary-missing'
        }

        It "Trusts the prebuilt metadata on a fresh online install" {
            Set-TrustPrebuilt

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Found | Should -BeTrue
            $candidate.Verified | Should -BeTrue
            $candidate.ExecutablePath | Should -Be (Join-Path $script:trustRoot 'agent' 'prebuilt' 'openpathd.exe')
            $candidate.Sha256 | Should -Be (Get-TrustFileHash -Relative $script:exeRelative)
            $candidate.Version | Should -Be '4.2.1'
            $candidate.AnchorSource | Should -Be 'prebuilt-metadata'
            $candidate.Reason | Should -Be 'agent-service-verified'
        }

        It "Ignores an update run that kept no manifest" {
            Set-TrustPrebuilt
            Set-TrustFile -Relative 'data/agent-update/backups/run-20260101T000000000Z-x/lib/Common.psm1' -Content 'old'

            (Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot).AnchorSource | Should -Be 'prebuilt-metadata'
        }

        It "Rejects <Case>" -TestCases @(
            @{ Case = 'absent metadata'; Content = $null; Metadata = @{}; Reason = 'agent-service-metadata-missing' }
            @{ Case = 'unreadable metadata'; Content = '{not json'; Metadata = @{}; Reason = 'agent-service-metadata-unreadable' }
            @{ Case = 'an unknown schema'; Content = ''; Metadata = @{ schemaVersion = 2 }; Reason = 'agent-service-metadata-schema-invalid' }
            @{ Case = 'a textual schema'; Content = ''; Metadata = @{ schemaVersion = '1' }; Reason = 'agent-service-metadata-schema-invalid' }
            @{ Case = 'no source hash'; Content = ''; Metadata = @{ sourceSha256 = '' }; Reason = 'agent-service-metadata-incomplete' }
            @{ Case = 'no version'; Content = ''; Metadata = @{ version = '' }; Reason = 'agent-service-metadata-incomplete' }
            @{ Case = 'no executable hash'; Content = ''; Metadata = @{ executableSha256 = '' }; Reason = 'agent-service-metadata-incomplete' }
            @{ Case = 'another executable hash'; Content = ''; Metadata = @{ executableSha256 = ('f' * 64) }; Reason = 'agent-service-sha256-mismatch' }
        ) {
            Set-TrustPrebuilt -Metadata $Metadata
            if ($null -eq $Content) { Remove-Item -LiteralPath (Join-Path $script:trustRoot $script:metadataRelative) }
            elseif ($Content) { Set-TrustFile -Relative $script:metadataRelative -Content $Content }

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Found | Should -BeTrue
            $candidate.Verified | Should -BeFalse
            $candidate.AnchorSource | Should -Be ''
            $candidate.Reason | Should -Be $Reason
        }

        It "Rejects an altered executable" {
            Set-TrustPrebuilt
            Set-TrustFile -Relative $script:exeRelative -Content 'MZ-altered'

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Verified | Should -BeFalse
            $candidate.Reason | Should -Be 'agent-service-sha256-mismatch'
        }
    }

    Context "Payload manifest anchor" {
        BeforeEach { Set-TrustPrebuilt }

        It "Accepts a matching entry written with either slash (<Separator>)" -TestCases @(
            @{ Separator = '/' }
            @{ Separator = '\' }
        ) {
            Set-TrustPayloadManifest -Payloads (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative -Separator $Separator)

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Verified | Should -BeTrue
            $candidate.AnchorSource | Should -Be 'payload-manifest'
        }

        It "Does not fall back to the metadata when <Case>" -TestCases @(
            @{ Case = 'it has no entry for the executable' }
            @{ Case = 'its executable entry is another hash' }
            @{ Case = 'its executable entries disagree' }
            @{ Case = 'it cannot be read' }
            @{ Case = 'it declares that no service was shipped' }
            @{ Case = 'it names another source' }
        ) {
            $entries = Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative
            switch ($Case) {
                'it has no entry for the executable' { Set-TrustPayloadManifest }
                'its executable entry is another hash' { Set-TrustPayloadManifest -Payloads @([ordered]@{ path = $script:exeRelative; sha256 = 'f' * 64 }) }
                'its executable entries disagree' { Set-TrustPayloadManifest -Payloads @($entries + [ordered]@{ path = $script:exeRelative; sha256 = 'f' * 64 }) }
                'it cannot be read' { Set-TrustFile -Relative 'payload-manifest.json' -Content '{not json' }
                'it declares that no service was shipped' { Set-TrustPayloadManifest -Payloads $entries -Header @{ agentServicePrebuilt = $false } }
                'it names another source' { Set-TrustPayloadManifest -Payloads $entries -Header @{ agentServicePrebuiltSourceSha256 = 'f' * 64 } }
            }

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Verified | Should -BeFalse
            $candidate.AnchorSource | Should -Be ''
            $candidate.Reason | Should -Be 'agent-service-anchor-missing'
        }

        It "Rejects altered metadata" {
            Set-TrustPayloadManifest -Payloads (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative)
            Set-TrustPrebuilt -Metadata @{ version = '9.9.9' }

            (Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot).Reason | Should -Be 'agent-service-anchor-missing'
        }

        It "Rejects an executable and metadata altered together" {
            Set-TrustPayloadManifest -Payloads (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative)
            Set-TrustPrebuilt -Content 'MZ-altered'

            (Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot).Reason | Should -Be 'agent-service-anchor-missing'
        }
    }

    Context "Self-update manifest anchor" {
        BeforeEach { Set-TrustPrebuilt }

        It "Accepts the entries of a retained update written with either slash (<Separator>)" -TestCases @(
            @{ Separator = '/' }
            @{ Separator = '\' }
        ) {
            Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative -Separator $Separator)

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Verified | Should -BeTrue
            $candidate.AnchorSource | Should -Be 'update-manifest'
            Test-Path -LiteralPath (Join-Path $script:trustRoot 'payload-manifest.json') | Should -BeFalse
        }

        It "Looks past the newer manifest of a rolled-back update" {
            Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative)
            Set-TrustRunManifest -Stamp '20260201T000000000Z' -Files @(
                [ordered]@{ path = $script:exeRelative; sha256 = 'f' * 64 },
                [ordered]@{ path = $script:metadataRelative; sha256 = 'e' * 64 }
            )

            (Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot).AnchorSource | Should -Be 'update-manifest'
        }

        It "Does not fall back to the metadata when <Case>" -TestCases @(
            @{ Case = 'the executable and metadata were altered together' }
            @{ Case = 'only the metadata was altered' }
            @{ Case = 'the manifest lacks the metadata entry' }
            @{ Case = 'the manifest cannot be read' }
        ) {
            Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative)
            switch ($Case) {
                'the executable and metadata were altered together' { Set-TrustPrebuilt -Content 'MZ-altered' }
                'only the metadata was altered' { Set-TrustPrebuilt -Metadata @{ version = '9.9.9' } }
                'the manifest lacks the metadata entry' { Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files (Get-TrustEntries -Relative $script:exeRelative) }
                'the manifest cannot be read' { Set-TrustFile -Relative 'data/agent-update/backups/run-20260101T000000000Z-0123456789abcdef/manifest.json' -Content '{not json' }
            }

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Verified | Should -BeFalse
            $candidate.Reason | Should -Be 'agent-service-anchor-missing'
        }

        It "Fails closed when the backups cannot be listed" {
            Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative)
            Mock Get-ChildItem { throw [System.UnauthorizedAccessException]::new('denied') } -ModuleName DNS

            $candidate = Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot

            $candidate.Verified | Should -BeFalse
            $candidate.Reason | Should -Be 'agent-service-anchor-missing'
        }

        It "Refreshes a stale payload manifest so later checks anchor on it" {
            Set-TrustPayloadManifest -Payloads @([ordered]@{ path = 'payloads/acrylic/Acrylic-Portable.zip'; sha256 = 'd' * 64 })
            Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files (Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative)

            (Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot).AnchorSource | Should -Be 'update-manifest'

            $payload = Get-Content -LiteralPath (Join-Path $script:trustRoot 'payload-manifest.json') -Raw | ConvertFrom-Json
            $payload.agentServicePrebuilt | Should -BeTrue
            $payload.agentServicePrebuiltExecutableSha256 | Should -Be (Get-TrustFileHash -Relative $script:exeRelative)
            @($payload.payloads).Count | Should -Be 3
            (Get-OpenPathAgentServiceCandidate -OpenPathRoot $script:trustRoot).AnchorSource | Should -Be 'payload-manifest'
        }
    }

    Context "Script anchor" {
        BeforeEach {
            Set-TrustPrebuilt
            $script:scriptRelative = 'lib/internal/AgentService.Build.ps1'
            Set-TrustFile -Relative $script:scriptRelative -Content 'build'
            Set-TrustFile -Relative 'lib/internal/DNS.AgentService.ps1' -Content 'client'
            Set-TrustFile -Relative 'lib/internal/Common.System.ps1' -Content 'system'
            $script:runFiles = Get-TrustEntries -Relative $script:exeRelative, $script:metadataRelative, $script:scriptRelative, 'lib/internal/DNS.AgentService.ps1', 'lib/internal/Common.System.ps1' -Separator '\'
            Set-TrustRunManifest -Stamp '20260101T000000000Z' -Files $script:runFiles
        }

        It "Returns the verified hash of <Relative>" -TestCases @(
            @{ Relative = 'lib/internal/AgentService.Build.ps1' }
            @{ Relative = 'lib\internal\DNS.AgentService.ps1' }
        ) {
            Get-OpenPathAgentServiceScriptAnchor -OpenPathRoot $script:trustRoot -RelativePath $Relative |
                Should -Be (Get-TrustFileHash -Relative ($Relative -replace '\\', '/'))
        }

        It "Returns nothing for <Case>" -TestCases @(
            @{ Case = 'an altered script' }
            @{ Case = 'another script' }
            @{ Case = 'no retained update' }
            @{ Case = 'a script that only a manifest of another build lists' }
        ) {
            $relative = $script:scriptRelative
            switch ($Case) {
                'an altered script' { Set-TrustFile -Relative $relative -Content 'altered' }
                'another script' { $relative = 'lib/internal/Common.System.ps1' }
                'no retained update' { Remove-Item -LiteralPath (Join-Path $script:trustRoot 'data') -Recurse -Force }
                'a script that only a manifest of another build lists' {
                    Set-TrustFile -Relative $relative -Content 'altered'
                    Set-TrustRunManifest -Stamp '20260201T000000000Z' -Files @(Get-TrustEntries -Relative $relative)
                }
            }

            Get-OpenPathAgentServiceScriptAnchor -OpenPathRoot $script:trustRoot -RelativePath $relative | Should -Be ''
        }
    }
}
