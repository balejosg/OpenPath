# OpenPath Windows - SSE Coalescer Pester Tests
#
# Covers Sse.Coalescer.ps1 debounce semantics and config normalisation.
# All time is injected via the NowTime parameter — no Start-Sleep needed.
# Deferred dispatch is injected via DeferAction — no inner-function override needed.
#
# Counters use hashtables (@{ value = 0 }) so that scriptblock closures mutate
# the same object reference across PowerShell scope boundaries.

Describe "Sse.Coalescer" {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'TestHelpers.psm1') -Force

        $coalescerPath = Join-Path $PSScriptRoot ".." "lib" "internal" "Sse.Coalescer.ps1"
        . $coalescerPath

        # Suppress Write-OpenPathLog if it isn't loaded in this scope.
        if (-not (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue)) {
            function global:Write-OpenPathLog { param([string]$Message, [string]$Level) }
        }

        # Fixed reference epoch used by all time-injection tests.
        $script:T0 = [datetime]::new(2025, 1, 1, 12, 0, 0, [System.DateTimeKind]::Utc)
    }

    # -------------------------------------------------------------------------
    Context "Get-SseCoalescerDefaultCooldown" {
        It "Returns 10 to match Linux SSE_UPDATE_COOLDOWN default" {
            Get-SseCoalescerDefaultCooldown | Should -Be 10
        }
    }

    # -------------------------------------------------------------------------
    Context "New-SseCoalescerState" {
        It "Creates state with MinValue sentinels" {
            $state = New-SseCoalescerState
            $state.LastUpdateTime     | Should -Be ([datetime]::MinValue)
            $state.PendingUpdateDueAt | Should -Be ([datetime]::MinValue)
        }
    }

    # -------------------------------------------------------------------------
    Context "Get-SseUpdateCooldownFromConfig" {
        It "Returns default 10 when config is null" {
            Get-SseUpdateCooldownFromConfig -Config $null | Should -Be 10
        }

        It "Returns default 10 when sseUpdateCooldown key is absent" {
            $config = [PSCustomObject]@{ whitelistUrl = "https://example.com" }
            Get-SseUpdateCooldownFromConfig -Config $config | Should -Be 10
        }

        It "Returns the configured value when valid" {
            $config = [PSCustomObject]@{ sseUpdateCooldown = 30 }
            Get-SseUpdateCooldownFromConfig -Config $config | Should -Be 30
        }

        It "Returns default 10 when sseUpdateCooldown is zero" {
            $config = [PSCustomObject]@{ sseUpdateCooldown = 0 }
            Get-SseUpdateCooldownFromConfig -Config $config | Should -Be 10
        }

        It "Returns default 10 when sseUpdateCooldown is negative" {
            $config = [PSCustomObject]@{ sseUpdateCooldown = -5 }
            Get-SseUpdateCooldownFromConfig -Config $config | Should -Be 10
        }

        It "Returns default 10 when sseUpdateCooldown is non-numeric" {
            $config = [PSCustomObject]@{ sseUpdateCooldown = "fast" }
            Get-SseUpdateCooldownFromConfig -Config $config | Should -Be 10
        }

        It "Accepts string representation of a valid integer" {
            $config = [PSCustomObject]@{ sseUpdateCooldown = "15" }
            Get-SseUpdateCooldownFromConfig -Config $config | Should -Be 15
        }
    }

    # -------------------------------------------------------------------------
    Context "Invoke-SseCoalescerUpdate - immediate trigger (cooldown expired)" {
        It "Single event with no prior update triggers the update action once" {
            $c = @{ immediate = 0 }
            $action     = { $c.immediate++ }
            $deferAction = { param($DelaySeconds, $UpdateAction) }
            $state = New-SseCoalescerState

            $state = Invoke-SseCoalescerUpdate `
                -State $state -UpdateAction $action -CooldownSeconds 10 `
                -NowTime $script:T0 -DeferAction $deferAction

            $c.immediate | Should -Be 1
            $state.LastUpdateTime     | Should -Be $script:T0
            $state.PendingUpdateDueAt | Should -Be ([datetime]::MinValue)
        }

        It "An event after the cooldown window also triggers immediately" {
            $c = @{ immediate = 0 }
            $action     = { $c.immediate++ }
            $deferAction = { param($DelaySeconds, $UpdateAction) }
            $state = New-SseCoalescerState

            # Event 1 at T0: immediate.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            # Event 2 at T0+11s (past cooldown): immediate again.
            $t1 = $script:T0.AddSeconds(11)
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $t1 -DeferAction $deferAction

            $c.immediate | Should -Be 2
            $state.LastUpdateTime | Should -Be $t1
        }

        It "Exactly at the cooldown boundary (elapsed == cooldown) triggers immediately" {
            $c = @{ immediate = 0 }
            $action     = { $c.immediate++ }
            $deferAction = { param($DelaySeconds, $UpdateAction) }
            $state = New-SseCoalescerState

            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $script:T0.AddSeconds(10) -DeferAction $deferAction

            $c.immediate | Should -Be 2
        }
    }

    # -------------------------------------------------------------------------
    Context "Invoke-SseCoalescerUpdate - burst coalescing (within cooldown window)" {
        It "N events within the window produce exactly 1 immediate trigger" {
            $c = @{ immediate = 0; deferred = 0 }
            $action     = { $c.immediate++ }
            $deferAction = { param($DelaySeconds, $UpdateAction) $c.deferred++ }
            $state = New-SseCoalescerState

            # Event 1 at T0: elapsed from MinValue >> 10 -> immediate.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            # Events 2-5 within window.
            foreach ($offsetSeconds in @(1, 2, 5, 9)) {
                $t = $script:T0.AddSeconds($offsetSeconds)
                $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $t -DeferAction $deferAction
            }

            # Exactly 1 immediate trigger (event 1).
            $c.immediate | Should -Be 1
            # Exactly 1 deferred scheduling (event 2 schedules; events 3-5 see pending marker).
            $c.deferred  | Should -Be 1
        }

        It "Events 3..N within the window do NOT re-schedule deferred update" {
            $c = @{ deferred = 0 }
            $deferAction = { param($DelaySeconds, $UpdateAction) $c.deferred++ }
            $state = New-SseCoalescerState

            # Event 1: immediate.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            # Events 2, 3, 4 within window.
            foreach ($s in @(2, 4, 8)) {
                $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0.AddSeconds($s) -DeferAction $deferAction
            }

            # Only 1 deferred schedule, not 3.
            $c.deferred | Should -Be 1
        }

        It "Second burst after deferred fires produces a new deferred schedule" {
            $c = @{ deferred = 0 }
            $deferAction = { param($DelaySeconds, $UpdateAction) $c.deferred++ }
            $state = New-SseCoalescerState

            # Burst 1: event 1 (immediate) + event 2 (deferred).
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0.AddSeconds(2) -DeferAction $deferAction
            $c.deferred | Should -Be 1

            # Simulate deferred job having fired: advance LastUpdateTime, clear pending.
            $state.LastUpdateTime     = $script:T0.AddSeconds(10)
            $state.PendingUpdateDueAt = [datetime]::MinValue

            # Burst 2 event at T0+12 (elapsed=2 < cooldown) -> defers again.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0.AddSeconds(12) -DeferAction $deferAction
            $c.deferred | Should -Be 2
        }
    }

    # -------------------------------------------------------------------------
    Context "Invoke-SseCoalescerUpdate - state consistency" {
        It "LastUpdateTime is updated to NowTime on immediate trigger" {
            $state = New-SseCoalescerState
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0 -DeferAction { param($d, $a) }
            $state.LastUpdateTime | Should -Be $script:T0
        }

        It "PendingUpdateDueAt is cleared on immediate trigger" {
            $state = New-SseCoalescerState
            $state.PendingUpdateDueAt = $script:T0.AddSeconds(5)  # stale marker

            $tLater = $script:T0.AddSeconds(20)
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $tLater -DeferAction { param($d, $a) }
            $state.PendingUpdateDueAt | Should -Be ([datetime]::MinValue)
        }

        It "LastUpdateTime is NOT updated when deferring" {
            $deferAction = { param($DelaySeconds, $UpdateAction) }
            $state = New-SseCoalescerState

            # Immediate at T0 sets LastUpdateTime = T0.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            $state.LastUpdateTime | Should -Be $script:T0

            # Deferred call at T0+5 must NOT advance LastUpdateTime.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0.AddSeconds(5) -DeferAction $deferAction
            $state.LastUpdateTime | Should -Be $script:T0
        }

        It "PendingUpdateDueAt is set to now + remaining when deferring" {
            $captured = @{ DelaySeconds = 0 }
            $deferAction = { param($DelaySeconds, $UpdateAction) $captured.DelaySeconds = $DelaySeconds }
            $state = New-SseCoalescerState

            # Immediate at T0.
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction
            # At T0+3, within window. Remaining = ceil(10-3) = 7.
            $t3 = $script:T0.AddSeconds(3)
            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction { } -CooldownSeconds 10 -NowTime $t3 -DeferAction $deferAction

            $captured.DelaySeconds    | Should -Be 7
            $state.PendingUpdateDueAt | Should -Be $t3.AddSeconds(7)
        }
    }

    # -------------------------------------------------------------------------
    Context "Single-event behaviour" {
        It "One event fires exactly one update and no deferred scheduling" {
            $c = @{ immediate = 0; deferred = 0 }
            $action      = { $c.immediate++ }
            $deferAction = { param($DelaySeconds, $UpdateAction) $c.deferred++ }
            $state = New-SseCoalescerState

            $state = Invoke-SseCoalescerUpdate -State $state -UpdateAction $action -CooldownSeconds 10 -NowTime $script:T0 -DeferAction $deferAction

            $c.immediate | Should -Be 1
            $c.deferred  | Should -Be 0
        }
    }

    # -------------------------------------------------------------------------
    Context "SSE Coalescer - listener wiring contract" {
        It "Start-SSEListener.ps1 dot-sources Sse.Coalescer.ps1" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match "Sse\.Coalescer\.ps1"
        }

        It "Start-SSEListener.ps1 uses New-SseCoalescerState to initialise state" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match "New-SseCoalescerState"
        }

        It "Start-SSEListener.ps1 delegates to Invoke-SseCoalescerUpdate" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match "Invoke-SseCoalescerUpdate"
        }

        It "Start-SSEListener.ps1 uses Get-SseUpdateCooldownFromConfig for cooldown" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match "Get-SseUpdateCooldownFromConfig"
        }

        It "Start-SSEListener.ps1 runs one coalesced canary self-update for agent-update-available" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match 'agent-update-available'
            $content | Should -Match 'Invoke-DebouncedAgentUpdate'
            $content | Should -Match 'SseAgentUpdateCoalescerState'
            $content | Should -Match 'Invoke-SseCanarySelfUpdateProcess'
            $content | Should -Not -Match '\$LASTEXITCODE'
        }

        It "Start-SSEListener.ps1 catches up with one update after reconnecting from an outage" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw

            # Starts raised: the first connection catches up as well.
            $initIndex = $content.IndexOf('$missedEventsPossible = $true')
            $loopIndex = $content.IndexOf('while ($true)')
            $initIndex | Should -BeGreaterThan -1
            $initIndex | Should -BeLessThan $loopIndex

            # Raised on every lost connection.
            $content | Should -Match '\$missedEventsPossible = \$true\s+\$reconnecting = \$true\s+Write-OpenPathLog "SSE: Connection lost'

            # The next "connected" event lowers it and runs one coalesced whitelist update
            # followed by one coalesced canary self-update check.
            $connectedIndex = $content.IndexOf('elseif ($payload -match ''"connected"'')')
            $catchUpIndex = $content.IndexOf('if ($missedEventsPossible) {')
            $connectedIndex | Should -BeGreaterThan -1
            $catchUpIndex | Should -BeGreaterThan $connectedIndex
            $content | Should -Match 'if \(\$missedEventsPossible\) \{\s+\$missedEventsPossible = \$false\s+Write-OpenPathLog "SSE: Changes may have been missed while disconnected - triggering catch-up update"\s+Invoke-DebouncedUpdate -CooldownSeconds \$sseConfig\.UpdateCooldown\s+if \(\$reconnecting\) \{\s+Invoke-DebouncedAgentUpdate -CooldownSeconds \$sseConfig\.UpdateCooldown'
        }

        It "Start-SSEListener.ps1 refreshes the whitelist on every connection, including the first one" {
            # Runs the real connection loop against a local server that accepts two
            # connections, answers "connected" and hangs up. An approval published before
            # the first connection was never delivered, so that connection must catch up too.
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($listenerPath, [ref]$null, [ref]$null)
            $definition = $ast.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Start-SSEConnection'
                }, $true)

            $server = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $server.Start()
            $port = $server.LocalEndpoint.Port
            $serverShell = [powershell]::Create()
            $null = $serverShell.AddScript({
                    param($Server)
                    foreach ($attempt in 1..2) {
                        $client = $Server.AcceptTcpClient()
                        $stream = $client.GetStream()
                        $requestReader = [System.IO.StreamReader]::new($stream)
                        while ($requestReader.ReadLine()) { }
                        $body = "HTTP/1.1 200 OK`r`nContent-Type: text/event-stream`r`nConnection: close`r`n`r`ndata: {`"event`":`"connected`"}`n`n"
                        $bytes = [System.Text.Encoding]::ASCII.GetBytes($body)
                        $stream.Write($bytes, 0, $bytes.Length)
                        $client.Close()
                    }
                }).AddArgument($server)
            $serverRun = $serverShell.BeginInvoke()

            $calls = [System.Collections.Generic.List[string]]::new()
            function Get-SSEConfig { @{ WhitelistUrl = 'configured'; ReconnectMin = 1; ReconnectMax = 1; UpdateCooldown = 10 } }
            function Get-SSEUrl { param($WhitelistUrl) "http://127.0.0.1:$port/api/machines/events" }
            function Get-MachineToken { param($WhitelistUrl) 'token' }
            function Write-OpenPathLog { param([string]$Message, [string]$Level) }
            function Invoke-DebouncedUpdate { param([int]$CooldownSeconds) $calls.Add('whitelist') }
            function Invoke-DebouncedAgentUpdate { param([int]$CooldownSeconds) $calls.Add('agent') }
            # The loop never returns: leave it after the second connection is lost.
            function Start-Sleep {
                param([int]$Seconds)
                $calls.Add('lost')
                if (@($calls | Where-Object { $_ -eq 'lost' }).Count -ge 2) { throw 'stop the listener loop' }
            }

            try {
                . ([scriptblock]::Create($definition.Extent.Text))
                { Start-SSEConnection } | Should -Throw 'stop the listener loop'
            }
            finally {
                $server.Stop()
                try { $null = $serverShell.EndInvoke($serverRun) } catch { $null = $_ }
                $serverShell.Dispose()
            }

            # The startup check already covered canary releases for the first connection.
            $calls -join ',' | Should -Be 'whitelist,lost,whitelist,agent,lost'
        }

        It "Start-SSEListener.ps1 outwaits a slow running cycle instead of dropping the change" {
            # Turning the filter on takes over a minute; the 45 s default would skip the cycle
            # of an approval that arrives meanwhile, and nothing would retry it.
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match 'Invoke-OpenPathUpdateCycle -OpenPathRoot \$OpenPathRoot -TriggerSource SSE -LockWaitTimeoutSeconds 300'
        }

        It "Start-SSEListener.ps1 checks once for a canary release at startup" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $startupIndex = $content.LastIndexOf('Start-OpenPathSseSelfUpdateProcess')
            $connectionIndex = $content.LastIndexOf('Start-SSEConnection')
            $startupIndex | Should -BeGreaterThan -1
            $startupIndex | Should -BeLessThan $connectionIndex
        }

        It "Start-SSEListener.ps1 applies a short jitter when an agent-update-available event starts the update" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw

            $content | Should -Match 'Get-OpenPathSseAgentUpdateJitterMilliseconds'
            $content | Should -Match 'Start-OpenPathSseSelfUpdateProcess -Jitter'
            $content | Should -Match 'Start-Sleep -Milliseconds \$jitterMilliseconds'
            # The startup check stays immediate; only SSE-triggered runs jitter.
            $content | Should -Match 'Start-OpenPathSseSelfUpdateProcess\s*\r?\n\s*\r?\nStart-SSEConnection'
        }
    }

    # -------------------------------------------------------------------------
    Context "Read-SseStreamLine" {
        BeforeAll {
            # Reader double: hands out the given tasks one per ReadLineAsync call.
            function New-SseReaderDouble {
                param([System.Threading.Tasks.Task[string]]$Task)
                $reader = [PSCustomObject]@{ Task = $Task }
                $reader | Add-Member -MemberType ScriptMethod -Name ReadLineAsync -Value { return $this.Task }
                return $reader
            }
        }

        It "returns a line, an empty line, and null at the end of the stream" {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes("data: one`n`n: keep-alive`n")
            $reader = [System.IO.StreamReader]::new([System.IO.MemoryStream]::new($bytes))
            try {
                Read-SseStreamLine -Reader $reader | Should -BeExactly 'data: one'
                Read-SseStreamLine -Reader $reader | Should -BeExactly ''
                Read-SseStreamLine -Reader $reader | Should -BeExactly ': keep-alive'
                $end = Read-SseStreamLine -Reader $reader
                ($null -eq $end) | Should -BeTrue
            }
            finally { $reader.Dispose() }
        }

        It "gives up right after a resume, when the wall clock jumped over the idle limit" {
            $source = [System.Threading.Tasks.TaskCompletionSource[string]]::new()
            $ticks = @{ Calls = 0 }
            $watch = [System.Diagnostics.Stopwatch]::StartNew()
            {
                Read-SseStreamLine -Reader (New-SseReaderDouble $source.Task) -IdleTimeoutSeconds 90 -PollMilliseconds 10 -Clock {
                    $ticks.Calls++
                    if ($ticks.Calls -eq 1) { $script:T0 } else { $script:T0.AddMinutes(29) }
                }
            } | Should -Throw '*no data*'
            $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
        }

        It "still gives up when the wall clock does not advance" {
            $source = [System.Threading.Tasks.TaskCompletionSource[string]]::new()
            {
                Read-SseStreamLine -Reader (New-SseReaderDouble $source.Task) -IdleTimeoutSeconds 1 -PollMilliseconds 10 -Clock { $script:T0 }
            } | Should -Throw '*no data*'
        }

        It "returns data that already arrived even if the clock jumped" {
            $source = [System.Threading.Tasks.TaskCompletionSource[string]]::new()
            $source.SetResult('data: late')
            $ticks = @{ Calls = 0 }
            Read-SseStreamLine -Reader (New-SseReaderDouble $source.Task) -Clock {
                $ticks.Calls++
                $script:T0.AddHours($ticks.Calls)
            } | Should -BeExactly 'data: late'
        }

        It "surfaces a connection error instead of hiding it" {
            $source = [System.Threading.Tasks.TaskCompletionSource[string]]::new()
            $source.SetException([System.IO.IOException]::new('connection reset'))
            { Read-SseStreamLine -Reader (New-SseReaderDouble $source.Task) } | Should -Throw '*connection reset*'
        }

        It "waits longer than the gap between two server keep-alives" {
            # The API writes a keep-alive every 30s to clients idle for 25s, so a
            # healthy stream can be silent for almost 60s.
            Get-SseDefaultIdleTimeout | Should -BeGreaterThan 60
        }

        It "leaves a silent HTTP stream promptly, including closing it" {
            Add-Type -AssemblyName 'System.Net.Http'
            $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
            $listener.Start()
            $client = $null; $connection = $null; $response = $null; $reader = $null
            try {
                $accept = $listener.AcceptTcpClientAsync()
                $client = [System.Net.Http.HttpClient]::new()
                $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan
                $send = $client.GetAsync(
                    "http://127.0.0.1:$($listener.LocalEndpoint.Port)/",
                    [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
                )
                $connection = $accept.GetAwaiter().GetResult()
                $body = "HTTP/1.1 200 OK`r`nContent-Type: text/event-stream`r`nTransfer-Encoding: chunked`r`n`r`n" +
                "B`r`ndata: one`n`n`r`n"
                $bytes = [System.Text.Encoding]::ASCII.GetBytes($body)
                $connection.GetStream().Write($bytes, 0, $bytes.Length)
                $response = $send.GetAwaiter().GetResult()
                $reader = [System.IO.StreamReader]::new($response.Content.ReadAsStreamAsync().GetAwaiter().GetResult())

                Read-SseStreamLine -Reader $reader -IdleTimeoutSeconds 10 | Should -BeExactly 'data: one'
                Read-SseStreamLine -Reader $reader -IdleTimeoutSeconds 10 | Should -BeExactly ''

                $watch = [System.Diagnostics.Stopwatch]::StartNew()
                { Read-SseStreamLine -Reader $reader -IdleTimeoutSeconds 1 -PollMilliseconds 100 } | Should -Throw '*no data*'
                $reader.Dispose()
                $response.Dispose()
                $client.Dispose()
                $watch.Elapsed.TotalSeconds | Should -BeLessThan 10
            }
            finally {
                if ($connection) { $connection.Dispose() }
                $listener.Stop()
                if ($client) { $client.Dispose() }
            }
        }

        It "is the only way Start-SSEListener.ps1 reads the stream" {
            $listenerPath = Join-Path $PSScriptRoot ".." "scripts" "Start-SSEListener.ps1"
            $content = Get-Content $listenerPath -Raw
            $content | Should -Match 'Read-SseStreamLine -Reader \$reader'
            $content | Should -Not -Match '\$reader\.(ReadLine\(|EndOfStream)'
        }
    }

    # -------------------------------------------------------------------------
    Context "Invoke-SseCanarySelfUpdateProcess" {
        It "runs OpenPath.ps1 self-update --canary-only --silent in its own process and succeeds on exit 0" {
            $captured = @{ File = ''; Arguments = '' }
            $result = Invoke-SseCanarySelfUpdateProcess -OpenPathRoot 'C:\OpenPath' -PowerShellPath 'C:\ps.exe' -ProcessRunner {
                param([string]$FilePath, [string]$ArgumentList, [int]$WaitSeconds)
                $captured.File = $FilePath
                $captured.Arguments = $ArgumentList
                return 0
            }.GetNewClosure()

            $result.Success | Should -BeTrue
            $result.ExitCode | Should -Be 0
            $captured.File | Should -Be 'C:\ps.exe'
            $captured.Arguments | Should -Match '-File "C:\\OpenPath[\\/]OpenPath\.ps1" self-update --canary-only --silent$'
        }

        It "ignores a stale LASTEXITCODE in the caller's session" {
            $global:LASTEXITCODE = 7
            try {
                $result = Invoke-SseCanarySelfUpdateProcess -OpenPathRoot 'C:\OpenPath' -PowerShellPath 'C:\ps.exe' -ProcessRunner { return 0 }
                $result.Success | Should -BeTrue
            }
            finally {
                $global:LASTEXITCODE = 0
            }
        }

        It "reports a non-zero exit code as a failure" {
            $result = Invoke-SseCanarySelfUpdateProcess -OpenPathRoot 'C:\OpenPath' -PowerShellPath 'C:\ps.exe' -ProcessRunner { return 1 }
            $result.Success | Should -BeFalse
            $result.ExitCode | Should -Be 1
            $result.Message | Should -Match 'exited with code 1'
        }

        It "reports a process that could not start or did not finish" {
            $failed = Invoke-SseCanarySelfUpdateProcess -OpenPathRoot 'C:\OpenPath' -PowerShellPath 'C:\ps.exe' -ProcessRunner { throw 'cannot start' }
            $failed.Success | Should -BeFalse
            $failed.Message | Should -Match 'could not start'

            $running = Invoke-SseCanarySelfUpdateProcess -OpenPathRoot 'C:\OpenPath' -PowerShellPath 'C:\ps.exe' -TimeoutSeconds 5 -ProcessRunner { return $null }
            $running.Success | Should -BeFalse
            $running.Message | Should -Match 'still running'
        }
    }

    # -------------------------------------------------------------------------
    Context "OpenPathConfig.Model.ps1 - sseUpdateCooldown normalisation" {
        BeforeAll {
            . (Join-Path $PSScriptRoot ".." "lib" "internal" "OpenPathConfig.Model.ps1")
        }

        It "Defaults sseUpdateCooldown to 10 when absent" {
            $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl       = "https://example.com"
                whitelistUrl = "https://example.com/w/tok/whitelist.txt"
                classroom    = "cls-1"
            })
            $config.sseUpdateCooldown | Should -Be 10
        }

        It "Preserves a valid sseUpdateCooldown value from config" {
            $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl            = "https://example.com"
                whitelistUrl      = "https://example.com/w/tok/whitelist.txt"
                classroom         = "cls-1"
                sseUpdateCooldown = 30
            })
            $config.sseUpdateCooldown | Should -Be 30
        }

        It "Resets invalid (zero) sseUpdateCooldown to default 10" {
            $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl            = "https://example.com"
                whitelistUrl      = "https://example.com/w/tok/whitelist.txt"
                classroom         = "cls-1"
                sseUpdateCooldown = 0
            })
            $config.sseUpdateCooldown | Should -Be 10
        }

        It "Resets negative sseUpdateCooldown to default 10" {
            $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl            = "https://example.com"
                whitelistUrl      = "https://example.com/w/tok/whitelist.txt"
                classroom         = "cls-1"
                sseUpdateCooldown = -1
            })
            $config.sseUpdateCooldown | Should -Be 10
        }

        It "Resets non-numeric sseUpdateCooldown to default 10" {
            $config = ConvertTo-OpenPathNormalizedConfig -Config ([PSCustomObject]@{
                apiUrl            = "https://example.com"
                whitelistUrl      = "https://example.com/w/tok/whitelist.txt"
                classroom         = "cls-1"
                sseUpdateCooldown = "fast"
            })
            $config.sseUpdateCooldown | Should -Be 10
        }
    }
}
