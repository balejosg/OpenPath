# What the end-to-end harnesses know about the DNS engine of a Windows machine:
# which one is active, what proves that it serves, how to settle and restart it,
# and how the runner reset leaves it. A check fails when it finds no evidence of
# the active engine; a stopped engine leaves files behind that look right.
#
# Runs under Windows PowerShell 5.1 and pwsh. Loading it only defines functions.

# Bounded service stop and removal. It has no dependencies, so the runner reset
# does not depend on the rest of the product being loadable.
. ([System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'windows', 'lib', 'internal', 'Cleanup.ProcessesAndTasks.ps1'))

$script:OpenPathE2ELibRoot = [System.IO.Path]::Combine($PSScriptRoot, '..', '..', '..', 'windows', 'lib')
$script:OpenPathE2EDnsServiceNames = @{ acrylic = 'AcrylicDNSProxySvc'; openpathd = 'OpenPathAgentSvc' }
$script:OpenPathE2EDnsProcessNames = @{ acrylic = 'AcrylicService'; openpathd = 'openpathd' }

function Invoke-OpenPathE2EProduct {
    # runs product code in a module of its own, so that no product function name
    # reaches the harness
    param(
        [Parameter(Mandatory = $true)][scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @()
    )

    $module = Get-Module -Name OpenPathE2EProduct
    if (-not $module) {
        $module = New-Module -Name OpenPathE2EProduct -ArgumentList $script:OpenPathE2ELibRoot -ScriptBlock {
            param($LibRoot)
            foreach ($name in 'DNS.AgentService.ps1', 'AgentService.Build.ps1', 'DNS.Acrylic.Install.ps1', 'Common.Redaction.ps1') {
                . ([System.IO.Path]::Combine($LibRoot, 'internal', $name))
            }
            Export-ModuleMember
        }
        Import-Module $module -Global
    }
    & $module $ScriptBlock @ArgumentList
}

function Get-OpenPathE2EDnsEngineRecord {
    # data\dns-engine.json, read by the rule of the product
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    Invoke-OpenPathE2EProduct -ArgumentList $OpenPathRoot -ScriptBlock {
        param($Root)
        Get-OpenPathDnsEngineState -OpenPathRoot $Root
    }
}

function Test-OpenPathE2EStagedBinary {
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    return (Test-Path -LiteralPath ([System.IO.Path]::Combine($OpenPathRoot, 'agent', 'prebuilt', 'openpathd.exe')))
}

function Test-OpenPathE2EWhitelist {
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    return (Test-Path -LiteralPath ([System.IO.Path]::Combine($OpenPathRoot, 'data', 'whitelist.txt')))
}

function Initialize-OpenPathE2EWhitelist {
    # openpathd needs a whitelist to serve: a minimal one for a lane that stages
    # the product on a machine that has none
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    if (Test-OpenPathE2EWhitelist -OpenPathRoot $OpenPathRoot) { return }
    Set-Content -LiteralPath ([System.IO.Path]::Combine($OpenPathRoot, 'data', 'whitelist.txt')) `
        -Value '## WHITELIST', 'www.msftconnecttest.com' -Encoding ASCII
}

function Get-OpenPathE2EDnsEngineService {
    # the service of an engine, or $null when it is not registered
    param([Parameter(Mandatory = $true)][ValidateSet('acrylic', 'openpathd')][string]$Engine)

    $service = Get-Service -Name $script:OpenPathE2EDnsServiceNames[$Engine] -ErrorAction SilentlyContinue
    if (-not $service -and $Engine -eq 'acrylic') {
        $service = Get-Service -DisplayName '*Acrylic*' -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    return $service
}

function Get-OpenPathE2EDnsEngine {
    <#
    .SYNOPSIS
    The active DNS engine and the phase of its record. Throws when the machine
    should be on another one, or should have a record and has none.
    .DESCRIPTION
    Without -ExpectedEngine, a machine with a staged openpathd and a whitelist
    must be on openpathd: its install or update cycle switches it.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [ValidateSet('', 'acrylic', 'openpathd')][string]$ExpectedEngine = ''
    )

    $state = Get-OpenPathE2EDnsEngineRecord -OpenPathRoot $OpenPathRoot
    $expected = $ExpectedEngine
    if (-not $expected -and (Test-OpenPathE2EStagedBinary -OpenPathRoot $OpenPathRoot) -and
        (Test-OpenPathE2EWhitelist -OpenPathRoot $OpenPathRoot)) {
        $expected = 'openpathd'
    }
    if (-not $state.RecordPresent -and
        ($expected -eq 'openpathd' -or (Get-OpenPathE2EDnsEngineService -Engine openpathd))) {
        throw "The DNS engine record is missing or unreadable in $OpenPathRoot on a machine that must have one"
    }
    if ($expected -and $state.ActiveEngine -ne $expected) {
        throw "The active DNS engine is $($state.ActiveEngine) but $expected is required; record: $($state | ConvertTo-Json -Compress -Depth 4)"
    }
    return [pscustomobject]@{
        Engine        = $state.ActiveEngine
        Phase         = $state.Phase
        RecordPresent = $state.RecordPresent
        LastFailure   = $state.LastFailure
        ServiceName   = $script:OpenPathE2EDnsServiceNames[$state.ActiveEngine]
    }
}

function Get-OpenPathE2EDnsPortOwner {
    # the processes that answer UDP 53 on 127.0.0.1: those bound to it, else
    # those bound to every address
    $endpoints = @(Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue)
    $owners = @($endpoints | Where-Object { $_.LocalAddress -eq '127.0.0.1' })
    if ($owners.Count -eq 0) { $owners = @($endpoints | Where-Object { $_.LocalAddress -eq '0.0.0.0' }) }

    foreach ($processId in @($owners | ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)) {
        $process = Get-Process -Id $processId -ErrorAction SilentlyContinue
        [pscustomobject]@{
            ProcessId   = $processId
            ProcessName = if ($process) { [string]$process.ProcessName } else { '' }
        }
    }
}

function Get-OpenPathE2EDnsPolicyEvidence {
    <#
    .SYNOPSIS
    What proves that the active engine serves its policy now. Throws without it.
    .DESCRIPTION
    Acrylic: the service runs, owns port 53, and HostsPath and ConfigurationPath
    exist. openpathd: it also published, with a live pid, that it applied the
    files that are on disk; PolicyMode and Upstreams say what it serves.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [ValidateSet('', 'acrylic', 'openpathd')][string]$ExpectedEngine = '',
        [string]$AcrylicRoot = ''
    )

    $engine = Get-OpenPathE2EDnsEngine -OpenPathRoot $OpenPathRoot -ExpectedEngine $ExpectedEngine
    if ($engine.Phase -ne 'stable') { throw 'The DNS engine is switching; no engine can be checked' }
    $name = $engine.Engine

    $service = Get-OpenPathE2EDnsEngineService -Engine $name
    if (-not $service -or [string]$service.Status -ne 'Running') {
        throw "The $name service is not running (status=$(if ($service) { $service.Status } else { 'not registered' }))"
    }
    $owners = @(Get-OpenPathE2EDnsPortOwner)
    $processName = $script:OpenPathE2EDnsProcessNames[$name]
    if ($owners.Count -eq 0 -or @($owners | Where-Object { $_.ProcessName -ne $processName }).Count -gt 0) {
        $found = @($owners | ForEach-Object { "$($_.ProcessName)($($_.ProcessId))" }) -join ', '
        throw "UDP port 53 is not owned by $processName; owners: $found"
    }

    if ($name -eq 'acrylic') {
        if (-not $AcrylicRoot) { $AcrylicRoot = Invoke-OpenPathE2EProduct -ScriptBlock { Get-AcrylicPath } }
        if (-not $AcrylicRoot) { throw 'The Acrylic installation was not found' }
        $hostsPath = [System.IO.Path]::Combine($AcrylicRoot, 'AcrylicHosts.txt')
        $configurationPath = [System.IO.Path]::Combine($AcrylicRoot, 'AcrylicConfiguration.ini')
        foreach ($path in $hostsPath, $configurationPath) {
            if (-not (Test-Path -LiteralPath $path)) { throw "Acrylic policy file is missing: $path" }
        }
        return [pscustomobject]@{ Engine = $name; HostsPath = $hostsPath; ConfigurationPath = $configurationPath }
    }

    $published = Invoke-OpenPathE2EProduct -ArgumentList $OpenPathRoot -ScriptBlock {
        param($Root)
        [pscustomobject]@{
            State = Get-OpenPathAgentServiceState -OpenPathRoot $Root
            Check = Get-OpenPathAgentServicePolicyCheck -InputName $script:OpenPathAgentServiceInputs -OverlayGeneration 0 -OpenPathRoot $Root
        }
    }
    if ($null -eq $published.State) { throw 'openpathd-state.json does not belong to a live openpathd process' }
    if (-not $published.Check.Confirmed) {
        throw "openpathd does not serve the policy on disk: $($published.Check.Reason)"
    }
    if (@($owners | Where-Object { $_.ProcessId -ne [int]$published.State.pid }).Count -gt 0) {
        throw "UDP port 53 is owned by another openpathd than the one that published pid=$($published.State.pid)"
    }
    return [pscustomobject]@{
        Engine        = $name
        PolicyMode    = [string]$published.State.policyMode
        Upstreams     = @($published.State.upstreams)
        AppliedInputs = $published.State.appliedInputs
        State         = $published.State
    }
}

function Wait-OpenPathE2EDnsPolicy {
    # Get-OpenPathE2EDnsPolicyEvidence until it passes; the last failure after the limit
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [ValidateSet('', 'acrylic', 'openpathd')][string]$ExpectedEngine = '',
        [string]$AcrylicRoot = '',
        [int]$TimeoutSeconds = 30
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            return (Get-OpenPathE2EDnsPolicyEvidence -OpenPathRoot $OpenPathRoot -ExpectedEngine $ExpectedEngine -AcrylicRoot $AcrylicRoot)
        }
        catch {
            if ([DateTime]::UtcNow -ge $deadline) { throw }
        }
        Start-Sleep -Milliseconds 500
    }
}

function Get-OpenPathE2EDnsEngineStatus {
    <#
    .SYNOPSIS
    Get-OpenPathE2EDnsPolicyEvidence for a harness that records the outcome
    instead of failing: serving is false and error says why.
    .OUTPUTS
    engine (from the record), serving, policyMode and upstreams (addresses, both
    openpathd only) and error.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [ValidateSet('', 'acrylic', 'openpathd')][string]$ExpectedEngine = '',
        [int]$TimeoutSeconds = 0
    )

    $status = [ordered]@{ engine = ''; serving = $false; policyMode = ''; upstreams = @(); error = '' }
    try {
        $status.engine = (Get-OpenPathE2EDnsEngineRecord -OpenPathRoot $OpenPathRoot).ActiveEngine
        # Without an expected engine the recorded one is asked: whether a machine
        # should be on openpathd is for the caller to say.
        $expected = if ($ExpectedEngine) { $ExpectedEngine } else { $status.engine }
        $evidence = Wait-OpenPathE2EDnsPolicy -OpenPathRoot $OpenPathRoot -ExpectedEngine $expected -TimeoutSeconds $TimeoutSeconds
        if ($evidence.Engine -eq 'openpathd') {
            $status.policyMode = [string]$evidence.PolicyMode
            $status.upstreams = @($evidence.Upstreams | ForEach-Object { ([string]$_) -replace ':\d+$', '' })
        }
        $status.serving = $true
    }
    catch {
        $status.error = [string]$_
    }
    return [pscustomobject]$status
}

function Get-OpenPathE2EDnsRefusal {
    <#
    .SYNOPSIS
    Whether the resolver on 127.0.0.1 refuses Name: it replies, with no address.
    .DESCRIPTION
    Acrylic answers NODATA and openpathd NXDOMAIN. No reply and a failure code
    are not a refusal: a resolver that answers nothing blocks nothing.
    .OUTPUTS
    Refused and Reply (what came back, for messages).
    #>
    param([Parameter(Mandatory = $true)][string]$Name)

    $reply = Invoke-OpenPathE2EProduct -ArgumentList $Name -ScriptBlock {
        param($Query)
        Invoke-OpenPathDnsQuery -Name $Query
    }
    return [pscustomobject]@{
        Refused = [bool]($reply -and $reply.Rcode -in 0, 3 -and $reply.Answers -eq 0)
        Reply   = if ($reply) { "rcode=$($reply.Rcode) answers=$($reply.Answers)" } else { 'no reply' }
    }
}

function Restart-OpenPathE2EDnsEngine {
    <#
    .SYNOPSIS
    Restarts the active engine within a time limit and returns its policy evidence.
    .DESCRIPTION
    Restart-Service, Start-Service and Stop-Service without -NoWait wait without
    limit for a service that stays pending.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [int]$TimeoutSeconds = 30
    )

    $engine = Get-OpenPathE2EDnsEngine -OpenPathRoot $OpenPathRoot
    if ($engine.Phase -ne 'stable') { throw 'The DNS engine is switching; it must not be restarted' }
    $service = Get-OpenPathE2EDnsEngineService -Engine $engine.Engine
    if (-not $service) { throw "The $($engine.Engine) service is not registered" }
    $name = [string]$service.Name

    if (-not (Stop-OpenPathServiceBounded -ServiceName $name -TimeoutSeconds $TimeoutSeconds)) {
        $processId = Get-OpenPathServiceProcessId -ServiceName $name
        if ($processId -gt 0) { Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue }
        if ($processId -le 0 -or (Get-Process -Id $processId -ErrorAction SilentlyContinue)) {
            throw "The $name service does not stop"
        }
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $service = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($service -and [string]$service.Status -eq 'Running') { break }
        if ($service -and [string]$service.Status -eq 'Stopped') {
            # ServiceController.Start returns; Start-Service would wait.
            try { $service.Start() }
            catch { Write-Host "Starting $name failed: $_" }
            $service = Get-Service -Name $name -ErrorAction SilentlyContinue
            if ($service -and [string]$service.Status -eq 'Running') { break }
        }
        if ([DateTime]::UtcNow -ge $deadline) { throw "The $name service did not start in time" }
        Start-Sleep -Milliseconds 250
    }

    return (Wait-OpenPathE2EDnsPolicy -OpenPathRoot $OpenPathRoot -TimeoutSeconds $TimeoutSeconds)
}

function Invoke-OpenPathE2EInstalledScript {
    <#
    .SYNOPSIS
    Runs Script against the modules of the installed tree in a process of its own,
    under the PowerShell that the product runs on: the installed modules do not
    replace the ones of the harness, and the script cannot hold the lane forever.
    .OUTPUTS
    Completed, ExitCode, Output and ErrorOutput. Script sees $Root and $Argument.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [Parameter(Mandatory = $true)][string[]]$Module,
        [Parameter(Mandatory = $true)][string]$Script,
        [string]$Argument = '',
        [int]$TimeoutSeconds = 900
    )

    $shell = if (Get-Command -Name 'powershell.exe' -ErrorAction SilentlyContinue) { 'powershell.exe' } else { [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName }
    # The runner reset stops a leftover process by this name.
    $scriptPath = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "openpath-e2e-settle-$([guid]::NewGuid().ToString('N')).ps1")
    Set-Content -LiteralPath $scriptPath -Encoding ASCII -Value (@'
param([string]$Root, [string]$Modules, [string]$Argument = '')
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -ne 'Core') {
    # Started from pwsh it inherits its module path, where Get-FileHash does not load.
    $env:PSModulePath = (@('Machine', 'User') |
            ForEach-Object { [Environment]::GetEnvironmentVariable('PSModulePath', $_) } |
            Where-Object { $_ }) -join ';'
}
$env:OPENPATH_WINDOWS_ROOT = $Root
foreach ($name in $Modules -split ',') {
    Import-Module (Join-Path $Root "lib\$name.psm1") -Force -DisableNameChecking
}
'@ + "`n" + $Script)

    $arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $scriptPath, $OpenPathRoot, ($Module -join ','))
    if ($Argument) { $arguments += $Argument }
    try {
        return Invoke-OpenPathE2EProduct -ArgumentList $shell, $arguments, $TimeoutSeconds -ScriptBlock {
            param($FilePath, $Arguments, $Timeout)
            Invoke-OpenPathAgentServiceCommand -FilePath $FilePath -Arguments $Arguments -TimeoutSeconds $Timeout
        }
    }
    finally {
        Remove-Item -LiteralPath $scriptPath -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-OpenPathE2EDnsEngineSettle {
    <#
    .SYNOPSIS
    Runs the engine step of the installed tree now, so that no switch happens in
    the middle of a lane.
    .DESCRIPTION
    With a staged openpathd and a whitelist on disk, anything but openpathd
    serving throws. Without one of them nothing is required: Settled is false and
    the lane settles again once it has them.
    .OUTPUTS
    Settled, Engine, Status and ReasonCode.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [int]$TimeoutSeconds = 900
    )

    $engine = (Get-OpenPathE2EDnsEngineRecord -OpenPathRoot $OpenPathRoot).ActiveEngine
    $missing = ''
    $reason = ''
    if (-not (Test-OpenPathE2EStagedBinary -OpenPathRoot $OpenPathRoot)) {
        $missing = 'no staged agent\prebuilt\openpathd.exe'
        $reason = 'dns-engine-no-staged-binary'
    }
    elseif (-not (Test-OpenPathE2EWhitelist -OpenPathRoot $OpenPathRoot)) {
        $missing = 'no data\whitelist.txt'
        $reason = 'dns-engine-no-whitelist'
    }
    if ($missing) {
        Write-Host "DNS engine not settled: there is $missing, so the machine stays on $engine. Settle again once it has it."
        return [pscustomobject]@{ Settled = $false; Engine = $engine; Status = 'Skipped'; ReasonCode = $reason }
    }

    $script = @'
$outcome = Invoke-OpenPathDnsEngineEnsure -OpenPathRoot $Root
Write-Output ('OPENPATH-E2E-SETTLE ' + ($outcome | ConvertTo-Json -Compress))
'@

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    $postponed = 0
    while ($true) {
        $remaining = [Math]::Max(1, [int]($deadline - [DateTime]::UtcNow).TotalSeconds)
        $run = Invoke-OpenPathE2EInstalledScript -OpenPathRoot $OpenPathRoot -Module 'Common', 'DNS', 'Firewall' -Script $script -TimeoutSeconds $remaining
        $outcome = $null
        foreach ($line in @(([string]$run.Output) -split "`r?`n" | Where-Object { $_ })) {
            if ($line -like 'OPENPATH-E2E-SETTLE *') { $outcome = $line.Substring(20) | ConvertFrom-Json }
            else { Write-Host $line }
        }
        if ($null -eq $outcome) {
            Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $OpenPathRoot
            throw "The DNS engine step did not finish (completed=$($run.Completed) exit=$($run.ExitCode)): $($run.ErrorOutput)"
        }
        # The network postpones a switch without judging the binary: the product
        # tries again in its next cycle, and so does this, twice.
        if ($outcome.Status -eq 'Postponed') { $postponed++ }
        # Lock busy: a scheduled task of the lane holds the locks.
        $again = $outcome.ReasonCode -eq 'dns-engine-lock-busy' -or ($outcome.Status -eq 'Postponed' -and $postponed -lt 3)
        if (-not $again -or [DateTime]::UtcNow -ge $deadline) { break }
        Start-Sleep -Seconds 10
    }

    $record = Get-OpenPathE2EDnsEngineRecord -OpenPathRoot $OpenPathRoot
    $settled = $outcome.Status -in 'Switched', 'Unchanged' -and
        $record.ActiveEngine -eq 'openpathd' -and $record.Phase -eq 'stable'
    if (-not $settled) {
        Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $OpenPathRoot
        throw "The DNS engine did not settle on openpathd: status=$($outcome.Status) reason=$($outcome.ReasonCode) record=$($record | ConvertTo-Json -Compress -Depth 4)"
    }
    try {
        $null = Wait-OpenPathE2EDnsPolicy -OpenPathRoot $OpenPathRoot -ExpectedEngine openpathd
    }
    catch {
        Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $OpenPathRoot
        throw
    }
    Write-Host "DNS engine settled on openpathd: status=$($outcome.Status) reason=$($outcome.ReasonCode)"
    return [pscustomobject]@{ Settled = $true; Engine = 'openpathd'; Status = [string]$outcome.Status; ReasonCode = [string]$outcome.ReasonCode }
}

function Confirm-OpenPathE2EDnsLaneEngine {
    <#
    .SYNOPSIS
    The engine an install lane runs on, settled now: openpathd when the checkout
    ships it, else Acrylic. Later checks of the lane name the engine returned.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$RepoRoot,
        [string]$OpenPathRoot = 'C:\OpenPath'
    )

    # The checkout decides, not the installed tree: an installer that dropped the
    # binary must not turn the lane into an Acrylic one.
    if (-not (Test-Path -LiteralPath ([System.IO.Path]::Combine($RepoRoot, 'windows', 'agent', 'prebuilt', 'openpathd.exe')))) {
        Write-Host 'This lane runs on Acrylic: the checkout has no windows\agent\prebuilt\openpathd.exe.'
        $null = Get-OpenPathE2EDnsEngine -OpenPathRoot $OpenPathRoot -ExpectedEngine acrylic
        return 'acrylic'
    }

    $settle = Invoke-OpenPathE2EDnsEngineSettle -OpenPathRoot $OpenPathRoot
    if (-not $settle.Settled) {
        Write-OpenPathE2EDnsEngineDiagnostics -OpenPathRoot $OpenPathRoot
        throw "This lane ships openpathd but the installed tree cannot switch to it: $($settle.ReasonCode)"
    }
    return 'openpathd'
}

function Write-OpenPathE2EDnsEngineDiagnostics {
    <#
    .SYNOPSIS
    Collects what says why an engine does not serve: record, published state,
    log (openpathd and the update cycle write to it), services and port 53.
    Copies them to -OutputDirectory, or prints them, without whitelist tokens.
    Never throws.
    #>
    param(
        [string]$OpenPathRoot = 'C:\OpenPath',
        [string]$OutputDirectory = ''
    )

    try {
        $files = foreach ($relative in 'data\dns-engine.json', 'data\openpathd-state.json', 'data\logs\openpath.log') {
            $path = [System.IO.Path]::Combine([string[]](@($OpenPathRoot) + $relative.Split('\')))
            if (Test-Path -LiteralPath $path) { $path }
        }

        $services = @{}
        foreach ($engine in 'acrylic', 'openpathd') {
            $service = Get-OpenPathE2EDnsEngineService -Engine $engine
            $services[$engine] = if ($service) { @{ status = [string]$service.Status; startType = [string]$service.StartType } } else { $null }
        }
        $port53 = @()
        try { $port53 = @(Get-OpenPathE2EDnsPortOwner) }
        catch { $port53 = @("unavailable: $_") }
        $summary = [ordered]@{ services = $services; port53 = $port53; files = @($files) } | ConvertTo-Json -Depth 5

        # The update cycle logs the whitelist URL, which carries the machine token.
        $read = {
            param($Path, $Tail)
            $text = if ($Tail) { @(Get-Content -LiteralPath $Path -Encoding UTF8 -Tail $Tail) -join "`n" }
            else { Get-Content -LiteralPath $Path -Encoding UTF8 -Raw }
            Invoke-OpenPathE2EProduct -ArgumentList $text -ScriptBlock { param($Value) ConvertTo-OpenPathRedactedValue -Value $Value }
        }
        if ($OutputDirectory) {
            New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null
            foreach ($path in @($files)) {
                Set-Content -LiteralPath ([System.IO.Path]::Combine($OutputDirectory, (Split-Path -Leaf $path))) -Value (& $read $path 0) -Encoding UTF8
            }
            Set-Content -LiteralPath ([System.IO.Path]::Combine($OutputDirectory, 'dns-engine-summary.json')) -Value $summary -Encoding UTF8
            return
        }
        Write-Host "DNS engine diagnostics: $summary"
        foreach ($path in @($files)) {
            Write-Host "--- $path"
            Write-Host (& $read $path 80)
        }
    }
    catch {
        Write-Host "DNS engine diagnostics could not be collected: $_"
    }
}

function Remove-OpenPathE2EDnsEngineService {
    <#
    .SYNOPSIS
    Runner reset: deletes openpathd and leaves Acrylic stopped and able to start.
    Returns what could not be done.
    #>
    try {
        $removal = Remove-OpenPathAgentService
        if (-not $removal.Success) { "openpathd service: $($removal.Detail)" }
    }
    catch {
        "openpathd service: $_"
    }

    try {
        $service = Get-OpenPathE2EDnsEngineService -Engine acrylic
        if (-not $service) { return }
        $name = [string]$service.Name
        if (-not (Stop-OpenPathServiceBounded -ServiceName $name)) {
            $processId = Get-OpenPathServiceProcessId -ServiceName $name
            if ($processId -gt 0) { Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue }
        }
        # A machine that switched engines has it disabled, and nothing can start it like that.
        if ([string]$service.StartType -eq 'Disabled') {
            Set-Service -Name $name -StartupType Automatic -ErrorAction Stop
        }
    }
    catch {
        "Acrylic service: $_"
    }
}

function Reset-OpenPathE2ELoopbackResolver {
    <#
    .SYNOPSIS
    Runner reset: moves every adapter that still resolves through this machine to
    -ServerAddresses. Returns the adapters it could not move.
    #>
    param([Parameter(Mandatory = $true)][string[]]$ServerAddresses)

    if (-not (Get-Command -Name Get-DnsClientServerAddress -ErrorAction SilentlyContinue)) { return }

    # Interface 1 is the loopback adapter itself.
    $onLoopback = {
        @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.InterfaceIndex -ne 1 -and
                    @($_.ServerAddresses | Where-Object {
                            ($_ -like '127.*' -or $_ -eq '::1') -and $ServerAddresses -notcontains $_
                        }).Count -gt 0
                } |
                ForEach-Object { [int]$_.InterfaceIndex } |
                Sort-Object -Unique)
    }
    foreach ($index in @(& $onLoopback)) {
        # Reset first: it is the only way to clear the IPv6 list.
        Set-DnsClientServerAddress -InterfaceIndex $index -ResetServerAddresses -ErrorAction SilentlyContinue
        Set-DnsClientServerAddress -InterfaceIndex $index -ServerAddresses $ServerAddresses -ErrorAction SilentlyContinue
    }
    foreach ($index in @(& $onLoopback)) {
        "adapter $index still resolves through a loopback address"
    }
}
