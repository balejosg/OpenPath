Import-Module (Join-Path $PSScriptRoot "TestHelpers.psm1") -Force

# Decommission-capable uninstaller and self-retrying decommission runner.
#
# The uninstaller and the runner are run end to end in a child shell through a
# wrapper script that defines global stubs for every host-mutating cmdlet
# (scheduled tasks, DNS, firewall, AppLocker, local groups, registry reads, HTTP).
# Real files are only touched inside $TestDrive. Windows-only cmdlets are stubs, so
# these are mock-level tests; the real-host behavior is covered by the Windows
# lanes.

$script:UninstallerPath = Join-Path (Join-Path $PSScriptRoot '..') 'Uninstall-OpenPath.ps1'
$script:RunnerPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'scripts') 'Invoke-OpenPathDecommission.ps1'
$script:InternalLibPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'

# The uninstaller removes the OpenPath control-plane valve from the real hosts file
# (the one host path the wrapper cannot redirect); refuse to run where one is active.
$script:SkipEndToEnd = $false
$script:SkipReason = ''
$realHostsPath = ''
if (-not [string]::IsNullOrWhiteSpace($env:SystemRoot)) {
    $realHostsPath = Join-Path (Join-Path (Join-Path (Join-Path $env:SystemRoot 'System32') 'drivers') 'etc') 'hosts'
}
if ($realHostsPath -and (Test-Path -LiteralPath $realHostsPath)) {
    $hostsText = ''
    try { $hostsText = [System.IO.File]::ReadAllText($realHostsPath) } catch { $hostsText = '' }
    if ($hostsText.Contains('# BEGIN OpenPath control-plane valve')) {
        $script:SkipEndToEnd = $true
        $script:SkipReason = 'this machine has an active OpenPath control-plane hosts valve'
    }
}
# Pester 5 evaluates -Skip during discovery: anything a -Skip reads must be set out here,
# never in BeforeAll (which only runs afterwards).
$script:IsElevatedWindowsHost = $false
if ($PSVersionTable.PSEdition -eq 'Desktop' -or ((Get-Variable -Name IsWindows -ValueOnly -ErrorAction SilentlyContinue) -eq $true)) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    $script:IsElevatedWindowsHost = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $script:IsElevatedWindowsHost) {
        $script:SkipEndToEnd = $true
        $script:SkipReason = 'the uninstaller requires an elevated session'
    }
}

Describe "Decommission-capable uninstaller and runner" {
    BeforeAll {
        $script:UninstallerPath = Join-Path (Join-Path $PSScriptRoot '..') 'Uninstall-OpenPath.ps1'
        $script:RunnerPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'scripts') 'Invoke-OpenPathDecommission.ps1'
        $script:InternalLibPath = Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal'
        $script:ShellPath = (Get-Process -Id $PID).Path

        # One wrapper for both scripts: it stubs every host mutator, runs the target
        # script, writes the recorded events and exits with the target's exit code.
        $script:WrapperPath = Join-Path $TestDrive 'harness-wrapper.ps1'
        Set-Content -LiteralPath $script:WrapperPath -Encoding UTF8 -Value @'
param([Parameter(Mandatory = $true)][string]$ConfigPath)
$ErrorActionPreference = 'Stop'
$global:Cfg = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$global:E = [System.Collections.Generic.List[string]]::new()
$global:AppLockerRules = [int]$global:Cfg.appLockerRules
# Services with state (name -> status, start type) when a test sets them.
$global:Services = @{}
if ($global:Cfg.services) {
    foreach ($property in $global:Cfg.services.PSObject.Properties) {
        $global:Services[$property.Name] = @{ status = [string]$property.Value.status; startType = [string]$property.Value.startType }
    }
    function global:Get-Process { }
    function global:Stop-Process { }
    function global:Wait-Process { }
}
$global:GroupPresent = [bool]$global:Cfg.groupPresent

# Keep the child away from the real machine wherever the environment allows it.
$env:OPENPATH_WINDOWS_ROOT = [string]$global:Cfg.root
$env:ProgramFiles = [string]$global:Cfg.sandbox
${env:ProgramFiles(x86)} = [string]$global:Cfg.sandbox

function global:Test-Path {
    [CmdletBinding()]
    param([Parameter(Position = 0)][string[]]$Path, [string[]]$LiteralPath, [string]$PathType)
    $target = @($Path) + @($LiteralPath)
    if (@($target | Where-Object { $_ -match '^(HKLM|HKCU|HKEY_|Registry::)' }).Count -gt 0) { return $false }
    Microsoft.PowerShell.Management\Test-Path @PSBoundParameters
}
function global:Get-ItemProperty {
    [CmdletBinding()]
    param([string[]]$Path, [string[]]$Name)
    if (@($Path | Where-Object { $_ -match '^(HKLM|HKCU|HKEY_|Registry::)' }).Count -gt 0) {
        $global:E.Add('registry-read-blocked')
        throw 'registry access is blocked in tests'
    }
    Microsoft.PowerShell.Management\Get-ItemProperty @PSBoundParameters
}
function global:Get-StubArgument {
    param([object[]]$Arguments, [string]$Name)
    $index = [array]::IndexOf([string[]]@($Arguments | ForEach-Object { [string]$_ }), $Name)
    if ($index -ge 0 -and ($index + 1) -lt $Arguments.Count) { return $Arguments[$index + 1] }
    return $null
}

# Scheduled tasks
function global:Get-ScheduledTask {
    $pattern = [string](Get-StubArgument -Arguments $args -Name '-TaskName')
    if (-not $pattern) { $pattern = '*' }
    foreach ($task in @($global:Cfg.tasks)) {
        if ($task.TaskName -like $pattern) { $task }
    }
}
function global:Stop-ScheduledTask { $global:E.Add('task-stop:' + [string](Get-StubArgument -Arguments $args -Name '-TaskName')) }
function global:Unregister-ScheduledTask { $global:E.Add('task-unregister:' + [string](Get-StubArgument -Arguments $args -Name '-TaskName')) }
function global:New-ScheduledTaskAction { $global:E.Add('task-action:' + [string](Get-StubArgument -Arguments $args -Name '-Argument')); 'action' }
function global:New-ScheduledTaskTrigger { 'trigger' }
function global:New-ScheduledTaskPrincipal { $global:E.Add('task-principal:' + [string](Get-StubArgument -Arguments $args -Name '-UserId') + ':' + [string](Get-StubArgument -Arguments $args -Name '-LogonType')); 'principal' }
function global:New-ScheduledTaskSettingsSet { 'settings' }
function global:Register-ScheduledTask { $global:E.Add('task-register:' + [string](Get-StubArgument -Arguments $args -Name '-TaskName')) }
function global:Disable-ScheduledTask {
    $name = [string](Get-StubArgument -Arguments $args -Name '-TaskName')
    # $true fails every task; a task name fails only that one.
    if ($global:Cfg.taskDisableFails -and ($global:Cfg.taskDisableFails -eq $true -or [string]$global:Cfg.taskDisableFails -eq $name)) { throw "simulated disable failure for $name" }
    $global:E.Add('task-disable:' + $name)
}
function global:Enable-ScheduledTask {
    $name = [string](Get-StubArgument -Arguments $args -Name '-TaskName')
    if ($global:Cfg.taskEnableFails) { $global:E.Add('task-enable-failed:' + $name); throw "simulated enable failure for $name" }
    $global:E.Add('task-enable:' + $name)
}
function global:Start-ScheduledTask { $global:E.Add('task-start:' + [string](Get-StubArgument -Arguments $args -Name '-TaskName')) }
function global:Start-Sleep { $global:E.Add('sleep:' + [string](Get-StubArgument -Arguments $args -Name '-Seconds')) }

# Processes and services
function global:Get-CimInstance { @() }
# Acrylic is only reported for the -DisplayName lookup, never for the -Name lookup that
# precedes `sc.exe delete`, so a test can never reach the real sc.exe.
function global:Get-Service {
    $byDisplayName = ([string[]]@($args | ForEach-Object { [string]$_ }) -contains '-DisplayName')
    if ($global:Cfg.services) {
        $key = [string](Get-StubArgument -Arguments $args -Name '-Name')
        if ($byDisplayName) { $key = [string](@($global:Services.Keys | Where-Object { $_ -like 'Acrylic*' })[0]) }
        if ($key -and $global:Services.ContainsKey($key)) {
            [pscustomobject]@{ Name = $key; Status = $global:Services[$key].status; StartType = $global:Services[$key].startType }
        }
        return
    }
    if ($global:Cfg.acrylic -and $byDisplayName) {
        [pscustomobject]@{ Name = 'AcrylicDNSProxySvc'; Status = [string]$global:Cfg.acrylicStatus }
    }
}
function global:Stop-Service {
    $global:E.Add('service-stop')
    $name = [string](Get-StubArgument -Arguments $args -Name '-Name')
    if ($global:Services.ContainsKey($name)) {
        $global:Services[$name].status = 'Stopped'
        $global:E.Add("stopped:$name")
    }
}
function global:Start-Service {
    $global:E.Add('service-start')
    $name = [string](Get-StubArgument -Arguments $args -Name '-Name')
    if ($name -in @($global:Cfg.unstartableServices)) { throw "$name did not start" }
    if ($global:Services.ContainsKey($name)) {
        # Windows refuses to start a disabled service.
        if ($global:Services[$name].startType -eq 'Disabled') { return }
        $global:Services[$name].status = 'Running'
        $global:E.Add("started:$name")
    }
}
function global:Set-Service {
    $name = [string](Get-StubArgument -Arguments $args -Name '-Name')
    if ($global:Services.ContainsKey($name)) { $global:Services[$name].startType = [string](Get-StubArgument -Arguments $args -Name '-StartupType') }
}
# Never let the uninstaller reach the host sc.exe (or fail where it is absent).
function global:sc.exe {
    param([Parameter(ValueFromRemainingArguments = $true)]$Arguments)
    $global:LASTEXITCODE = 0
    if ($global:Cfg.services -and [string]$Arguments[0] -eq 'delete') {
        $name = [string]$Arguments[1]
        $global:E.Add("sc-delete:$name rootPresent=$(Test-Path -LiteralPath ([string]$global:Cfg.root))")
        if ($name -in @($global:Cfg.undeletableServices)) { $global:LASTEXITCODE = 5 } else { $global:Services.Remove($name) }
    }
}
function global:Start-Process {
    if ($global:Cfg.startProcessFails) { throw 'simulated Start-Process failure' }
    $filePath = [string](Get-StubArgument -Arguments $args -Name '-FilePath')
    if ($filePath -like '*Acrylic*') { $global:E.Add('acrylic-uninstall'); return $null }
    $process = Microsoft.PowerShell.Management\Start-Process @args
    if (-not $global:Cfg.startProcessNullExitCode) { return $process }
    # Windows PowerShell 5.1 can hand back a process whose ExitCode is $null.
    if ($null -ne $process) { $process.WaitForExit() }
    $fake = [pscustomobject]@{ Handle = [IntPtr]::Zero; ExitCode = $null; HasExited = $true }
    Add-Member -InputObject $fake -MemberType ScriptMethod -Name WaitForExit -Value { }
    return $fake
}

# DNS
function global:Get-NetAdapter { [pscustomobject]@{ Name = 'Ethernet'; ifIndex = 7; Status = 'Up'; InterfaceGuid = '{00000000-0000-0000-0000-000000000007}' } }
function global:Get-DnsClientServerAddress { foreach ($entry in @($global:Cfg.dnsEntries)) { $entry } }
function global:Set-DnsClientServerAddress {
    if ($global:Cfg.dnsFail) { throw 'simulated DNS failure' }
    $index = [string](Get-StubArgument -Arguments $args -Name '-InterfaceIndex')
    if ([string[]]@($args | ForEach-Object { [string]$_ }) -contains '-ServerAddresses') {
        $global:E.Add('dns-set:' + $index + ':' + ((@(Get-StubArgument -Arguments $args -Name '-ServerAddresses')) -join ','))
        return
    }
    $global:E.Add('dns-reset:' + $index)
}
function global:Clear-DnsClientCache { }
# Name resolution against one server: answers when "<server>|<name>" or "<server>|*" is in
# dnsAnswers (with dnsAnswerIp, e.g. a captive portal address), else NXDOMAIN/timeout.
function global:Resolve-DnsName {
    $name = [string](Get-StubArgument -Arguments $args -Name '-Name')
    $server = [string](Get-StubArgument -Arguments $args -Name '-Server')
    $global:E.Add('resolve:' + $server + ':' + $name)
    $answers = [string[]]@($global:Cfg.dnsAnswers)
    if ($answers -contains "$server|$name" -or $answers -contains "$server|*") {
        return [pscustomobject]@{ Name = $name; Type = 'A'; IPAddress = [string]$global:Cfg.dnsAnswerIp }
    }
    throw "$name : DNS name does not exist"
}
function global:Invoke-WebRequest { $global:E.Add('web:' + [string](Get-StubArgument -Arguments $args -Name '-Uri')); throw 'HTTPS is not reachable in tests' }

# Firewall
function global:Get-NetFirewallProfile { [pscustomobject]@{ Name = 'x'; DefaultOutboundAction = [string]$global:Cfg.outbound } }
function global:Set-NetFirewallProfile {
    if ($global:Cfg.firewallFail) { throw 'simulated firewall failure' }
    $global:E.Add('firewall-profile-set')
}
function global:Get-NetFirewallRule { foreach ($rule in @($global:Cfg.firewallRules)) { if ($rule) { $rule } } }
function global:Remove-NetFirewallRule { $global:E.Add('firewall-rule-removed') }

# AppLocker and local groups
function global:Get-AppLockerPolicy {
    $rules = (1..([Math]::Max($global:AppLockerRules, 1)) | ForEach-Object { "<FilePathRule Id=`"$_`" Name=`"OpenPath non-admin app control - $_`" />" }) -join ''
    if ($global:AppLockerRules -eq 0) { $rules = '' }
    "<AppLockerPolicy Version=`"1`"><RuleCollection Type=`"Exe`">$rules</RuleCollection></AppLockerPolicy>"
}
function global:Get-LocalGroup { if ($global:GroupPresent) { [pscustomobject]@{ Name = 'OpenPath-Restricted' } } }

# HTTP (runner)
function global:Invoke-RestMethod {
    param($Uri, $Method, $Headers, $Body, $ContentType, $TimeoutSec, $MaximumRedirection = -1, $ErrorAction)
    $global:E.Add('ack:' + (@{ uri = [string]$Uri; auth = [string]$Headers.Authorization; timeout = $TimeoutSec; redirects = $MaximumRedirection; body = [string]$Body } | ConvertTo-Json -Compress))
    $count = @($global:E | Where-Object { $_ -like 'ack:*' }).Count
    $statuses = @($global:Cfg.ackStatuses)
    $reply = if ($count -le $statuses.Count) { [string]$statuses[$count - 1] } else { '200' }
    # 'html' and 'nosuccess' are 200 answers that are not an API success (captive portal, error body).
    if ($reply -eq 'html') { return '<html><body>Login to the network</body></html>' }
    if ($reply -eq 'nosuccess') { return [pscustomobject]@{ success = $false } }
    if ($reply -eq 'stale') {
        $exception = [System.Exception]::new('HTTP 400')
        Add-Member -InputObject $exception -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 400 })
        $record = [System.Management.Automation.ErrorRecord]::new($exception, 'stale', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)
        $record.ErrorDetails = [System.Management.Automation.ErrorDetails]::new('{"success":false,"error":"Decommission command is no longer current"}')
        throw $record
    }
    $status = [int]$reply
    if ($status -eq 200) { return [pscustomobject]@{ success = $true } }
    if ($status -ne 200) {
        $exception = [System.Exception]::new("HTTP $status")
        if ($status -gt 0) { Add-Member -InputObject $exception -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $status }) }
        throw $exception
    }
}

$code = 99
try {
    $targetArguments = @{}
    foreach ($property in $global:Cfg.arguments.PSObject.Properties) { $targetArguments[$property.Name] = $property.Value }
    & ([string]$global:Cfg.target) @targetArguments
    $code = $LASTEXITCODE
}
catch {
    $global:E.Add('threw:' + $_.Exception.Message)
    $code = 99
}
foreach ($name in @($global:Services.Keys)) {
    $global:E.Add("final:${name}:$($global:Services[$name].status)")
    $global:E.Add("start-type:${name}:$($global:Services[$name].startType)")
}
Set-Content -LiteralPath ([string]$global:Cfg.events) -Value @($global:E) -Encoding UTF8
exit $code
'@

        function script:New-FakeModule {
            param([string]$LibDirectory, [string]$Name, [string]$Label, [switch]$AppControl)
            New-Item -ItemType Directory -Path $LibDirectory -Force | Out-Null
            $body = "`$global:E.Add('module:$Name@$Label')`n"
            if ($Name -eq 'Common') {
                # The agent's own protected-state restore (Acrylic, local DNS 127.0.0.1, firewall).
                $body += @'
function Restore-OpenPathProtectedMode {
    [CmdletBinding()] param([object]$Config, [switch]$SkipAcrylicRestart, [switch]$PassThru)
    $global:E.Add('protected-mode-restore:' + [string]$Config.apiUrl)
    if (Get-Command -Name Start-OpenPathDnsEngine -ErrorAction SilentlyContinue) { $null = Start-OpenPathDnsEngine }
    $ok = -not $global:Cfg.protectedModeFails
    return [pscustomobject]@{ Executed = $true; Restarted = $ok; Flushed = $ok; FirewallConfigured = $ok }
}
function Get-OpenPathWhitelistSectionsFromFile {
    [CmdletBinding()] param([string]$Path)
    $first = ''
    if (Test-Path -LiteralPath $Path) { $first = [string](@(Get-Content -LiteralPath $Path) | Select-Object -First 1) }
    return [pscustomobject]@{ IsDisabled = ($first.Trim() -eq '#DESACTIVADO'); ReadSucceeded = $true }
}
Export-ModuleMember -Function Restore-OpenPathProtectedMode, Get-OpenPathWhitelistSectionsFromFile
'@
            }
            if ($Name -eq 'DNS' -and -not $global:NoFakeAcrylicPath) {
                $body += @'
function Get-AcrylicPath { if ($global:Cfg.noAcrylicPath) { return $null } return 'C:\Acrylic' }
function Start-AcrylicService { [CmdletBinding()] param() $global:E.Add('acrylic-start'); return $true }
Export-ModuleMember -Function Get-AcrylicPath, Start-AcrylicService
'@
            }
            if ($Name -eq 'Firewall') {
                $body += @'
function Set-OpenPathFirewall { [CmdletBinding()] param($UpstreamDNS, $AcrylicPath) $global:E.Add('firewall-apply'); return $true }
function Test-FirewallActive { $global:E.Add('firewall-verify'); return (-not $global:Cfg.firewallInactiveAfterRestore) }
Export-ModuleMember -Function Set-OpenPathFirewall, Test-FirewallActive
'@
            }
            if ($AppControl) {
                $body += @'
function Remove-OpenPathNonAdminAppControl {
    [CmdletBinding()] param([string]$OpenPathRoot)
    $global:E.Add('appcontrol-remove')
    if (-not $global:Cfg.appLockerRemovalFails) { $global:AppLockerRules = 0 }
    return (-not $global:Cfg.appLockerRemovalFails)
}
function Remove-OpenPathRestrictedGroup {
    [CmdletBinding()] param()
    $global:E.Add('restricted-group-remove')
    if (-not $global:Cfg.groupStays) { $global:GroupPresent = $false }
    return $true
}
Export-ModuleMember -Function Remove-OpenPathNonAdminAppControl, Remove-OpenPathRestrictedGroup
'@
            }
            Set-Content -LiteralPath (Join-Path $LibDirectory "$Name.psm1") -Value $body -Encoding UTF8
        }

        function script:New-UninstallSandbox {
            # Returns a sandbox with a runner copy of the uninstaller (+ the leaf scripts it
            # dot-sources) and an install root with a marker file. Fake modules go to the
            # runner lib unless -NoRunnerModules.
            param([switch]$NoRunnerModules, [switch]$NoRoot, [string]$ApiUrl = '', [switch]$DecommissionRoot, [string]$Whitelist = '', [switch]$CaptivePortalActive, [switch]$FirewallDisabled)
            $sandbox = Join-Path $TestDrive ("sb-" + [guid]::NewGuid().ToString('N'))
            $runner = Join-Path $sandbox 'runner'
            $root = Join-Path $sandbox 'OpenPath'
            New-Item -ItemType Directory -Path (Join-Path (Join-Path $runner 'lib') 'internal') -Force | Out-Null
            Copy-Item -LiteralPath $script:UninstallerPath -Destination (Join-Path $runner 'Uninstall-OpenPath.ps1')
            foreach ($leaf in @('WindowsRoot.ps1', 'DNS.AdapterSnapshot.ps1', 'Firewall.Teardown.ps1', 'Cleanup.ProcessesAndTasks.ps1', 'Cleanup.AppControl.ps1', 'Cleanup.Artifacts.ps1', 'EndpointLocks.ps1')) {
                Copy-Item -LiteralPath (Join-Path $script:InternalLibPath $leaf) -Destination (Join-Path (Join-Path (Join-Path $runner 'lib') 'internal') $leaf)
            }
            if (-not $NoRoot) {
                New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
                Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'marker.txt') -Value 'installed'
                if ($ApiUrl) {
                    $agentConfig = @{ apiUrl = $ApiUrl; primaryDNS = '10.77.0.53' }
                    if ($FirewallDisabled) { $agentConfig.enableFirewall = $false }
                    Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'config.json') -Value ($agentConfig | ConvertTo-Json) -Encoding UTF8
                }
                if ($Whitelist) {
                    Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'whitelist.txt') -Value $Whitelist -Encoding UTF8
                }
                if ($CaptivePortalActive) {
                    Set-Content -LiteralPath (Join-Path (Join-Path $root 'data') 'captive-portal-active.json') -Value '{"mode":"portal"}' -Encoding UTF8
                }
            }
            if (-not $NoRunnerModules) {
                foreach ($name in @('Common', 'DNS', 'Network', 'Firewall', 'Browser', 'Services')) {
                    New-FakeModule -LibDirectory (Join-Path $runner 'lib') -Name $name -Label 'runner'
                }
                New-FakeModule -LibDirectory (Join-Path $runner 'lib') -Name 'AppControl' -Label 'runner' -AppControl
            }
            if ($DecommissionRoot) {
                # The runner stages the uninstaller in <decommission root>\runner next to request.json.
                Set-Content -LiteralPath (Join-Path $sandbox 'request.json') -Value '{}' -Encoding ASCII
            }
            return [pscustomobject]@{ Sandbox = $sandbox; Runner = $runner; Root = $root; Uninstaller = (Join-Path $runner 'Uninstall-OpenPath.ps1') }
        }

        # A machine with the engine record, openpathd and/or Acrylic services, and a DNS
        # module that reads that record with the real leaf.
        function script:New-EngineSandbox {
            param([string]$Engine = 'openpathd', [string]$Phase = 'stable')
            $sb = New-UninstallSandbox -ApiUrl 'https://10.0.0.9'
            Set-Content -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'dns-engine.json') -Value ('{"activeEngine":"' + $Engine + '","phase":"' + $Phase + '"}') -Encoding ASCII
            $agentLeaf = Join-Path $script:InternalLibPath 'DNS.AgentService.ps1'
            $body = ". '$agentLeaf'`n" + @'
function Get-AcrylicPath { if ($global:Cfg.noAcrylicPath) { return $null } return 'C:\Acrylic' }
function Start-AcrylicService {
    $global:E.Add('acrylic-start')
    Start-Service -Name 'AcrylicDNSProxySvc'
    return $true
}
function Start-OpenPathDnsEngine {
    $global:E.Add('engine-start')
    if ((Get-OpenPathDnsEngineState -OpenPathRoot ([string]$global:Cfg.root)).ActiveEngine -ne 'openpathd') { return (Start-AcrylicService) }
    Start-Service -Name 'OpenPathAgentSvc'
    return $true
}
function Invoke-OpenPathDnsEngineRecovery {
    [CmdletBinding()] param($Config, [string]$OpenPathRoot)
    $global:E.Add('engine-recovery')
    if ($global:Cfg.recoveryFails) { return }
    $record = Join-Path (Join-Path $OpenPathRoot 'data') 'dns-engine.json'
    $engine = (Get-OpenPathDnsEngineState -OpenPathRoot $OpenPathRoot).ActiveEngine
    Set-Content -LiteralPath $record -Value ('{"activeEngine":"' + $engine + '","phase":"stable"}') -Encoding ASCII
}
Export-ModuleMember -Function Get-OpenPathDnsEngineState, Get-AcrylicPath, Start-AcrylicService, Start-OpenPathDnsEngine, Invoke-OpenPathDnsEngineRecovery
'@
            Set-Content -LiteralPath (Join-Path (Join-Path $sb.Runner 'lib') 'DNS.psm1') -Value $body -Encoding UTF8
            return $sb
        }

        function script:Set-SandboxUpdateLockBehavior {
            # Replaces the sandbox copy's lock entry with a deterministic busy reply so
            # the uninstaller's lock-before-freeze fallbacks can be tested without
            # waiting the production 60/120 s timeout. Returns $true on the first
            # busy attempt, then delegates to the real leaf.
            param(
                [Parameter(Mandatory = $true)][string]$Runner,
                [Parameter(Mandatory = $true)][string]$MarkerPath
            )
            $leafPath = Join-Path (Join-Path (Join-Path $Runner 'lib') 'internal') 'EndpointLocks.ps1'
            $override = @"

`$script:__sandboxRealEnterEndpointLock = `${function:Enter-OpenPathEndpointLock}
function Enter-OpenPathEndpointLock {
    param(`$Lock, `$TimeoutMilliseconds = 0, `$RetryDelayMilliseconds = 250, `$Name = '')
    if (`$Lock -eq 'UpdateCycle' -and -not (Test-Path -LiteralPath '$MarkerPath')) {
        Set-Content -LiteralPath '$MarkerPath' -Value 'busy' -Encoding ASCII
        return [pscustomobject]@{
            Lock = `$Lock; Name = `$Name; Acquired = `$false; Abandoned = `$false
            BusyReason = 'busy'; Error = ''; WaitedMilliseconds = 0; Mutex = `$null
        }
    }
    return (& `$script:__sandboxRealEnterEndpointLock -Lock `$Lock -TimeoutMilliseconds 0 -RetryDelayMilliseconds `$RetryDelayMilliseconds -Name `$Name)
}
"@
            Add-Content -LiteralPath $leafPath -Value $override -Encoding UTF8
        }

        function script:Invoke-Harness {
            # Runs -Target through the wrapper; returns ExitCode, Events and Output.
            param([Parameter(Mandatory = $true)][string]$Target, [hashtable]$Arguments = @{}, [hashtable]$Config = @{}, [string]$Sandbox, [string]$Root)
            $eventsPath = Join-Path $Sandbox ("events-" + [guid]::NewGuid().ToString('N') + '.txt')
            $configPath = Join-Path $Sandbox ("cfg-" + [guid]::NewGuid().ToString('N') + '.json')
            $effective = @{
                target = $Target; arguments = $Arguments; events = $eventsPath; sandbox = $Sandbox; root = $Root
                tasks = @(); dnsFail = $false; outbound = 'Allow'; firewallFail = $false
                appLockerRules = 0; appLockerRemovalFails = $false; groupPresent = $false; groupStays = $false
                ackStatuses = @(); acrylic = $false; acrylicStatus = 'Running'; startProcessFails = $false
                startProcessNullExitCode = $false; taskDisableFails = $false; protectedModeFails = $false
                firewallRules = @(); taskEnableFails = $false; firewallInactiveAfterRestore = $false; noAcrylicPath = $false
                # The network's DHCP DNS on the Up adapter (ifIndex 7) answers every name by default.
                dnsEntries = @(@{ InterfaceIndex = 7; ServerAddresses = @('10.77.0.53') })
                dnsAnswers = @('10.77.0.53|*'); dnsAnswerIp = '10.77.0.80'
            }
            foreach ($key in $Config.Keys) { $effective[$key] = $Config[$key] }
            Set-Content -LiteralPath $configPath -Value ($effective | ConvertTo-Json -Depth 6) -Encoding UTF8
            $output = @(& $script:ShellPath -NoProfile -ExecutionPolicy Bypass -File $script:WrapperPath -ConfigPath $configPath *>&1 | ForEach-Object { [string]$_ })
            $exitCode = $LASTEXITCODE
            $events = @()
            if (Test-Path -LiteralPath $eventsPath) { $events = @(Get-Content -LiteralPath $eventsPath | Where-Object { $_ }) }
            return [pscustomobject]@{ ExitCode = $exitCode; Events = $events; Output = ($output -join "`n") }
        }
    }

    Context "Uninstall-OpenPath.ps1 capability marker and task cleanup" {
        It "declares a [switch]`$Decommission parameter (the capability marker the update cycle parses for)" {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:UninstallerPath, [ref]$null, [ref]$null)
            $parameter = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Decommission' })
            $parameter.Count | Should -Be 1
            $parameter[0].StaticType.Name | Should -Be 'SwitchParameter'
        }

        It "Stop-OpenPathScheduledTask leaves \OpenPathDecommission registered and running" {
            . (Join-Path $script:InternalLibPath 'Cleanup.ProcessesAndTasks.ps1')
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:UninstallerPath, [ref]$null, [ref]$null)
            $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Stop-OpenPathScheduledTask' }, $true) | Select-Object -First 1
            . ([scriptblock]::Create($fn.Extent.Text))

            $global:DecommissionTestTasks = @(
                [pscustomobject]@{ TaskName = 'OpenPath-Update'; TaskPath = '\' },
                [pscustomobject]@{ TaskName = 'OpenPath-Watchdog'; TaskPath = '\OpenPath\' },
                [pscustomobject]@{ TaskName = 'OpenPathDecommission'; TaskPath = '\' },
                [pscustomobject]@{ TaskName = 'OpenPathDecommissionCleanup'; TaskPath = '\' }
            )
            $global:DecommissionTestStopped = [System.Collections.Generic.List[string]]::new()
            $global:DecommissionTestUnregistered = [System.Collections.Generic.List[string]]::new()
            function global:Get-ScheduledTask {
                [CmdletBinding()] param([string]$TaskName)
                # Like the real cmdlet, -TaskName is a wildcard pattern.
                $global:DecommissionTestTasks | Where-Object { $_.TaskName -like $TaskName }
            }
            function global:Stop-ScheduledTask { [CmdletBinding()] param([string]$TaskName, [string]$TaskPath) $global:DecommissionTestStopped.Add($TaskName) }
            function global:Unregister-ScheduledTask { [CmdletBinding()] param([string]$TaskName, [string]$TaskPath, [bool]$Confirm) $global:DecommissionTestUnregistered.Add($TaskName) }
            try {
                Stop-OpenPathScheduledTask

                @($global:DecommissionTestStopped) | Should -Be @('OpenPath-Update', 'OpenPath-Watchdog')
                @($global:DecommissionTestUnregistered) | Should -Be @('OpenPath-Update', 'OpenPath-Watchdog')
                @($global:DecommissionTestStopped) | Should -Not -Contain 'OpenPathDecommission'
                @($global:DecommissionTestUnregistered) | Should -Not -Contain 'OpenPathDecommission'
            }
            finally {
                foreach ($name in 'Get-ScheduledTask', 'Stop-ScheduledTask', 'Unregister-ScheduledTask') { Remove-Item "Function:\$name" -ErrorAction SilentlyContinue }
                Remove-Variable -Name DecommissionTestTasks, DecommissionTestStopped, DecommissionTestUnregistered -Scope Global -ErrorAction SilentlyContinue
            }
        }
    }

    Context "Uninstall-OpenPath.ps1 -Decommission end to end (stubbed host)" {
        It "with -Decommission, modules load from PSScriptRoot\lib when OpenPathRoot\lib is missing" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox
            # The install root has no lib directory at all; the runner copy has the modules.
            Test-Path -LiteralPath (Join-Path $sb.Root 'lib') | Should -BeFalse

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $loaded = @($run.Events | Where-Object { $_ -like 'module:*' })
            $loaded | Should -Contain 'module:Common@runner'
            $loaded | Should -Contain 'module:AppControl@runner'
            # AppControl is imported last (Windows PowerShell 5.1 scope trap).
            $loaded[-1] | Should -Be 'module:AppControl@runner'
            $run.Events | Should -Contain 'appcontrol-remove'
            Test-Path -LiteralPath $sb.Root | Should -BeFalse
        }

        It "falls back to OpenPathRoot\lib for a module the script directory does not have" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox
            Remove-Item -LiteralPath (Join-Path (Join-Path $sb.Runner 'lib') 'Services.psm1')
            New-FakeModule -LibDirectory (Join-Path $sb.Root 'lib') -Name 'Services' -Label 'root'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Events | Should -Contain 'module:Services@root'
            $run.Events | Should -Contain 'module:Common@runner'
        }

        It "with a failed DNS restore, the install root is kept and the exit code is 1" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ dnsFail = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            $run.Output | Should -Match 'DNS restore failed'
        }

        It "a decommission that cannot take the update cycle lock changes nothing" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox
            $tasks = @([pscustomobject]@{ TaskName = 'OpenPath-Update'; TaskPath = '\'; State = 'Running' })
            Set-SandboxUpdateLockBehavior -Runner $sb.Runner -MarkerPath (Join-Path $sb.Sandbox 'lock-busy.marker')

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $tasks } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Output | Should -Match 'Could not freeze the agent'
            @($run.Events | Where-Object { $_ -like 'task-disable:*' -or $_ -like 'task-stop:*' }).Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
        }

        It "a manual uninstall falls back to stop-then-lock" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox
            $tasks = @([pscustomobject]@{ TaskName = 'OpenPath-Update'; TaskPath = '\'; State = 'Running' })
            Set-SandboxUpdateLockBehavior -Runner $sb.Runner -MarkerPath (Join-Path $sb.Sandbox 'lock-busy.marker')

            $run = Invoke-Harness -Target $sb.Uninstaller -Config @{ tasks = $tasks } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Output | Should -Match 'stopping the agent first and retrying'
            $disableIndex = [array]::IndexOf($run.Events, 'task-disable:OpenPath-Update')
            $stopIndex = [array]::IndexOf($run.Events, 'task-stop:OpenPath-Update')
            $disableIndex | Should -BeGreaterThan -1
            $stopIndex | Should -BeGreaterThan $disableIndex
            Test-Path -LiteralPath (Join-Path $sb.Sandbox 'lock-busy.marker') | Should -BeTrue
        }

        It "without -Decommission, a failed DNS restore also keeps the install root and exits 1" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Config @{ dnsFail = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            Test-Path -LiteralPath (Join-Path $sb.Root 'data') | Should -BeTrue
            $run.Output | Should -Match 'run this uninstaller again'
        }

        It "a failed firewall teardown keeps the install root and exits 1" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ outbound = 'Block'; firewallFail = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            $run.Output | Should -Match 'Firewall outbound default not restored'
        }

        It "AppLocker rules that survive the removal keep the install root and exit 1" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ appLockerRules = 2; appLockerRemovalFails = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            $run.Output | Should -Match 'AppLocker rules remain'
        }

        It "a non-critical leftover (restricted group) removes the root and exits 2 with -Decommission, 1 without" -Skip:$script:SkipEndToEnd {
            $sbDecommission = New-UninstallSandbox
            $run = Invoke-Harness -Target $sbDecommission.Uninstaller -Arguments @{ Decommission = $true } -Config @{ groupPresent = $true; groupStays = $true } -Sandbox $sbDecommission.Sandbox -Root $sbDecommission.Root
            $run.ExitCode | Should -Be 2 -Because $run.Output
            Test-Path -LiteralPath $sbDecommission.Root | Should -BeFalse

            $sbInteractive = New-UninstallSandbox
            $run = Invoke-Harness -Target $sbInteractive.Uninstaller -Config @{ groupPresent = $true; groupStays = $true } -Sandbox $sbInteractive.Sandbox -Root $sbInteractive.Root
            $run.ExitCode | Should -Be 1 -Because $run.Output
            Test-Path -LiteralPath $sbInteractive.Root | Should -BeFalse
        }

        It "removes the install root and exits 0 when everything is clean" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ appLockerRules = 2 } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $sb.Root | Should -BeFalse
        }

        It "re-running after a partial uninstall exits 0 when everything is now clean" -Skip:$script:SkipEndToEnd {
            # Partial state 1: the install root is already gone.
            $absent = New-UninstallSandbox -NoRoot
            Test-Path -LiteralPath $absent.Root | Should -BeFalse
            $run = Invoke-Harness -Target $absent.Uninstaller -Arguments @{ Decommission = $true } -Sandbox $absent.Sandbox -Root $absent.Root
            $run.ExitCode | Should -Be 0 -Because $run.Output

            # Partial state 2: the root is present but emptied, tasks already deleted.
            $emptied = New-UninstallSandbox
            Remove-Item -LiteralPath (Join-Path (Join-Path $emptied.Root 'data') 'marker.txt')
            $run = Invoke-Harness -Target $emptied.Uninstaller -Arguments @{ Decommission = $true } -Sandbox $emptied.Sandbox -Root $emptied.Root
            $run.ExitCode | Should -Be 0 -Because $run.Output

            # Running twice in a row: the second run finds nothing left to do.
            $twice = New-UninstallSandbox
            (Invoke-Harness -Target $twice.Uninstaller -Arguments @{ Decommission = $true } -Sandbox $twice.Sandbox -Root $twice.Root).ExitCode | Should -Be 0
            $second = Invoke-Harness -Target $twice.Uninstaller -Arguments @{ Decommission = $true } -Sandbox $twice.Sandbox -Root $twice.Root
            $second.ExitCode | Should -Be 0 -Because $second.Output
        }

        It "with the install root already gone, only loopback resolvers are swept (a snapshot-less full DHCP reset would clobber restored DNS)" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -NoRoot
            $entries = @(
                @{ InterfaceIndex = 9; ServerAddresses = @('127.0.0.1') },
                @{ InterfaceIndex = 11; ServerAddresses = @('10.0.0.1') }
            )

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ dnsEntries = $entries } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'dns-reset:*' }) | Should -Be @('dns-reset:9')
        }

        It "keeps Acrylic running when the DNS restore failed (no stop, no uninstall)" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ dnsFail = $true; acrylic = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Events | Should -Not -Contain 'service-stop'
            $run.Events | Should -Not -Contain 'acrylic-uninstall'
            $run.Output | Should -Match 'Acrylic kept running'
        }

        It "keeps Acrylic running when the firewall teardown failed (no stop, no uninstall)" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ outbound = 'Block'; firewallFail = $true; acrylic = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Events | Should -Not -Contain 'service-stop'
            $run.Events | Should -Not -Contain 'acrylic-uninstall'
        }

        It "starts Acrylic again when it was stopped and a critical failure keeps it installed" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ dnsFail = $true; acrylic = $true; acrylicStatus = 'Stopped' } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Events | Should -Contain 'service-start'
            $run.Events | Should -Not -Contain 'service-stop'
        }

        It "still stops Acrylic on a clean uninstall" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ acrylic = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Events | Should -Contain 'service-stop'
        }

        It "never reads the real registry and leaves \OpenPathDecommission alone during a full run" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox
            $tasks = @(
                @{ TaskName = 'OpenPath-Update'; TaskPath = '\' },
                @{ TaskName = 'OpenPathDecommission'; TaskPath = '\' }
            )

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $tasks } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Events | Should -Contain 'task-unregister:OpenPath-Update'
            $run.Events | Should -Not -Contain 'task-unregister:OpenPathDecommission'
            $run.Events | Should -Not -Contain 'task-stop:OpenPathDecommission'
        }
    }

    Context "Uninstall-OpenPath.ps1 -Decommission retires the agent only after the network works without it" {
        BeforeAll {
            # A live agent: a periodic task and a resident one that is running right now.
            $script:AgentTasks = @(
                @{ TaskName = 'OpenPath-Update'; TaskPath = '\OpenPath\'; State = 'Ready' },
                @{ TaskName = 'OpenPath-SSE'; TaskPath = '\OpenPath\'; State = 'Running' },
                @{ TaskName = 'OpenPathDecommission'; TaskPath = '\'; State = 'Running' }
            )
            $script:FirewallRules = @(@{ DisplayName = 'OpenPath-DNS-Block-UDP' })

            function script:Get-EventIndex {
                param([string[]]$Events, [string]$Pattern, [switch]$Last)
                $indexes = @(for ($i = 0; $i -lt $Events.Count; $i++) { if ($Events[$i] -like $Pattern) { $i } })
                if ($indexes.Count -eq 0) { return -1 }
                if ($Last) { return $indexes[-1] }
                return $indexes[0]
            }
        }

        It "gives openpathd back, not Acrylic, when the network check fails (<Case>)" -ForEach @(
            @{ Case = 'stable'; Phase = 'stable' },
            @{ Case = 'interrupted switch'; Phase = 'switching' }
        ) -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox -Phase $Phase
            $config = @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; dnsAnswers = @(); services = @{
                    OpenPathAgentSvc   = @{ status = 'Running'; startType = 'Automatic' }
                    AcrylicDNSProxySvc = @{ status = 'Stopped'; startType = 'Disabled' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.Output | Should -Match 'UNINSTALL ROLLED BACK'
            $run.Events | Should -Contain 'stopped:OpenPathAgentSvc'
            $run.Events | Should -Contain 'final:OpenPathAgentSvc:Running'
            $run.Events | Should -Contain 'final:AcrylicDNSProxySvc:Stopped'
            $run.Events | Should -Not -Contain 'acrylic-start'
            @($run.Events | Where-Object { $_ -like 'sc-delete:*' }).Count | Should -Be 0
            if ($Phase -eq 'switching') {
                (Get-EventIndex -Events $run.Events -Pattern 'engine-recovery') | Should -BeLessThan (Get-EventIndex -Events $run.Events -Pattern 'protected-mode-restore:*')
            }
            else {
                $run.Events | Should -Not -Contain 'engine-recovery'
            }
        }

        It "forces the open network when the interrupted switch cannot be undone" -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox -Phase 'switching'
            $config = @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; dnsAnswers = @(); recoveryFails = $true; services = @{
                    OpenPathAgentSvc   = @{ status = 'Running'; startType = 'Automatic' }
                    AcrylicDNSProxySvc = @{ status = 'Running'; startType = 'Automatic' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Output | Should -Match 'interrupted DNS engine switch'
            $run.Events | Should -Contain 'final:OpenPathAgentSvc:Stopped'
            $run.Events | Should -Contain 'final:AcrylicDNSProxySvc:Stopped'
            $run.Events | Should -Not -Contain 'protected-mode-restore:https://10.0.0.9'
            Test-Path -LiteralPath $sb.Root | Should -BeTrue
        }

        It "removes both DNS services before the folder (<Case>)" -ForEach @(
            @{ Case = 'openpathd active'; Services = @{ OpenPathAgentSvc = @{ status = 'Running'; startType = 'Automatic' }; AcrylicDNSProxySvc = @{ status = 'Stopped'; startType = 'Disabled' } } },
            @{ Case = 'no Acrylic installed'; Services = @{ OpenPathAgentSvc = @{ status = 'Running'; startType = 'Automatic' } } }
        ) -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ services = $Services } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Events | Should -Contain 'sc-delete:OpenPathAgentSvc rootPresent=True'
            @($run.Events | Where-Object { $_ -like 'final:*' }).Count | Should -Be 0
            Test-Path -LiteralPath $sb.Root | Should -BeFalse
        }

        It "keeps the folder and the record when openpathd cannot be deleted" -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox
            $config = @{ undeletableServices = @('OpenPathAgentSvc'); services = @{ OpenPathAgentSvc = @{ status = 'Running'; startType = 'Automatic' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Output | Should -Match 'UNINSTALL INCOMPLETE'
            $run.Output | Should -Match 'openpathd service could not be deleted'
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'dns-engine.json') | Should -BeTrue
        }

        It "keeps openpathd <Before> and serving when the adapters cannot be restored" -ForEach @(
            @{ Before = 'running'; Status = 'Running' },
            @{ Before = 'stopped'; Status = 'Stopped' }
        ) -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox
            $config = @{ dnsFail = $true; services = @{
                    OpenPathAgentSvc   = @{ status = $Status; startType = 'Automatic' }
                    AcrylicDNSProxySvc = @{ status = 'Stopped'; startType = 'Disabled' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Output | Should -Match 'openpathd kept running'
            $run.Output | Should -Match 'openpathd kept installed'
            $run.Events | Should -Contain 'final:OpenPathAgentSvc:Running'
            $run.Events | Should -Contain 'final:AcrylicDNSProxySvc:Stopped'
            @($run.Events | Where-Object { $_ -like 'sc-delete:*' }).Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'dns-engine.json') | Should -BeTrue
        }

        It "starts Acrylic when openpathd cannot start and an adapter may still need it" -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox
            $config = @{ dnsFail = $true; unstartableServices = @('OpenPathAgentSvc'); services = @{
                    OpenPathAgentSvc   = @{ status = 'Stopped'; startType = 'Automatic' }
                    AcrylicDNSProxySvc = @{ status = 'Stopped'; startType = 'Disabled' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Events | Should -Contain 'final:AcrylicDNSProxySvc:Running'
            $run.Output | Should -Match 'Acrylic kept running'
        }

        It "drops the engine record once openpathd is gone, even if the folder stays" -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox
            $config = @{ appLockerRules = 2; appLockerRemovalFails = $true; services = @{ OpenPathAgentSvc = @{ status = 'Running'; startType = 'Automatic' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Events | Should -Contain 'sc-delete:OpenPathAgentSvc rootPresent=True'
            Test-Path -LiteralPath $sb.Root | Should -BeTrue
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'dns-engine.json') | Should -BeFalse
        }

        It "starts Acrylic, even when disabled, if the recorded openpathd has no service" -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox
            $config = @{ dnsFail = $true; services = @{ AcrylicDNSProxySvc = @{ status = 'Stopped'; startType = 'Disabled' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.Events | Should -Contain 'final:AcrylicDNSProxySvc:Running'
        }

        It "-KeepAcrylic keeps Acrylic and still removes openpathd" -Skip:$script:SkipEndToEnd {
            $sb = New-EngineSandbox
            $config = @{ services = @{
                    OpenPathAgentSvc   = @{ status = 'Running'; startType = 'Automatic' }
                    AcrylicDNSProxySvc = @{ status = 'Stopped'; startType = 'Disabled' } } }

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ KeepAcrylic = $true } -Config $config -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Events | Should -Contain 'sc-delete:OpenPathAgentSvc rootPresent=True'
            $run.Events | Should -Contain 'final:AcrylicDNSProxySvc:Stopped'
            $run.Events | Should -Contain 'start-type:AcrylicDNSProxySvc:Automatic'
            Test-Path -LiteralPath $sb.Root | Should -BeFalse
        }

        It "agent tasks are disabled, not unregistered, before the firewall and DNS teardown" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $events = [string[]]@($run.Events)
            $disabled = Get-EventIndex -Events $events -Pattern 'task-disable:OpenPath-SSE' -Last
            $disabled | Should -BeGreaterThan -1
            (Get-EventIndex -Events $events -Pattern 'task-disable:OpenPath-Update') | Should -BeLessThan (Get-EventIndex -Events $events -Pattern 'firewall-rule-removed')
            $disabled | Should -BeLessThan (Get-EventIndex -Events $events -Pattern 'firewall-rule-removed')
            $disabled | Should -BeLessThan (Get-EventIndex -Events $events -Pattern 'dns-reset:*')
            # The runner's own task is never touched.
            $events | Should -Not -Contain 'task-disable:OpenPathDecommission'
            # Unregistering only happens once the network check passed.
            $firstUnregister = Get-EventIndex -Events $events -Pattern 'task-unregister:OpenPath-*'
            $firstUnregister | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'resolve:*' -Last)
            $firstUnregister | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'dns-reset:*')
            # Acrylic is only stopped in the open state; uninstalling it waits for the check.
            (Get-EventIndex -Events $events -Pattern 'service-stop') | Should -BeLessThan (Get-EventIndex -Events $events -Pattern 'resolve:*')
            Test-Path -LiteralPath $sb.Root | Should -BeFalse
        }

        It "a failed network check rolls back to the protected state and re-enables the agent tasks" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            $events = [string[]]@($run.Events)
            $restore = Get-EventIndex -Events $events -Pattern 'protected-mode-restore:https://api.school.test'
            $restore | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'resolve:*' -Last)
            # Tasks come back after the protection, and the resident task is started again.
            (Get-EventIndex -Events $events -Pattern 'task-enable:OpenPath-Update') | Should -BeGreaterThan $restore
            (Get-EventIndex -Events $events -Pattern 'task-enable:OpenPath-SSE') | Should -BeGreaterThan $restore
            (Get-EventIndex -Events $events -Pattern 'task-start:OpenPath-SSE') | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'task-enable:OpenPath-SSE')
            $events | Should -Not -Contain 'task-start:OpenPath-Update'
            $events | Should -Not -Contain 'task-enable:OpenPathDecommission'
            # Nothing of the agent was retired.
            @($events | Where-Object { $_ -like 'task-unregister:*' }).Count | Should -Be 0
            $events | Should -Not -Contain 'acrylic-uninstall'
            $events | Should -Not -Contain 'appcontrol-remove'
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            # The check kept polling for the 60 s window before giving up.
            @($events | Where-Object { $_ -like 'sleep:*' }).Count | Should -BeGreaterThan 1
            $run.Output | Should -Match 'network-check-failed'
        }

        It "a failed rollback forces the open network state and exits as critical" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true; dnsAnswers = @(); protectedModeFails = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $events = [string[]]@($run.Events)
            $restore = Get-EventIndex -Events $events -Pattern 'protected-mode-restore:*'
            $restore | Should -BeGreaterThan -1
            # Open state again: firewall torn down, DHCP DNS, Acrylic stopped, all after the failed restore.
            (Get-EventIndex -Events $events -Pattern 'firewall-rule-removed' -Last) | Should -BeGreaterThan $restore
            (Get-EventIndex -Events $events -Pattern 'dns-reset:7' -Last) | Should -BeGreaterThan $restore
            (Get-EventIndex -Events $events -Pattern 'service-stop' -Last) | Should -BeGreaterThan $restore
            @($events | Where-Object { $_ -like 'dns-set:*' }).Count | Should -Be 0
            # The agent stays frozen (a half-restored agent must not re-arm DNS), the root is kept.
            @($events | Where-Object { $_ -like 'task-enable:*' }).Count | Should -Be 0
            @($events | Where-Object { $_ -like 'task-unregister:*' }).Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            $run.Output | Should -Match 'UNINSTALL INCOMPLETE'
            $run.Output | Should -Match 'could not be restored'
        }

        It "imports Firewall and DNS after Browser, whose nested -Force re-import drops them on Windows PowerShell 5.1" {
            $content = Get-Content -LiteralPath $script:UninstallerPath -Raw
            $moduleLoop = [regex]::Match($content, 'foreach \(\$uninstallModuleName in @\(([^)]*)\)\)')
            $moduleLoop.Success | Should -BeTrue
            $names = @($moduleLoop.Groups[1].Value -split ',' | ForEach-Object { $_.Trim().Trim("'") })
            [array]::IndexOf($names, 'Firewall') | Should -BeGreaterThan ([array]::IndexOf($names, 'Browser'))
            [array]::IndexOf($names, 'DNS') | Should -BeGreaterThan ([array]::IndexOf($names, 'Browser'))
            $names[-1] | Should -Be 'AppControl'
        }

        It "a rollback whose firewall does not verify as active is a failed rollback (forced open state)" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true; dnsAnswers = @(); firewallInactiveAfterRestore = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $events = [string[]]@($run.Events)
            $verify = Get-EventIndex -Events $events -Pattern 'firewall-verify'
            $verify | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'protected-mode-restore:*')
            (Get-EventIndex -Events $events -Pattern 'dns-reset:7' -Last) | Should -BeGreaterThan $verify
            @($events | Where-Object { $_ -like 'task-enable:*' }).Count | Should -Be 0
            $run.Output | Should -Match 'firewall is not active'

            # Without the agent's firewall function the restore is not even attempted.
            $missing = New-UninstallSandbox -ApiUrl 'https://api.school.test'
            Set-Content -LiteralPath (Join-Path (Join-Path $missing.Runner 'lib') 'Firewall.psm1') -Value "`$global:E.Add('module:Firewall@runner')" -Encoding UTF8
            $run = Invoke-Harness -Target $missing.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; dnsAnswers = @() } -Sandbox $missing.Sandbox -Root $missing.Root
            $run.ExitCode | Should -Be 1 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'protected-mode-restore:*' }).Count | Should -Be 0
            $run.Output | Should -Match 'Set-OpenPathFirewall'
        }

        It "a rollback that cannot re-enable a task freezes the agent again before forcing the open state" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true; dnsAnswers = @(); taskEnableFails = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $events = [string[]]@($run.Events)
            $failedEnable = Get-EventIndex -Events $events -Pattern 'task-enable-failed:*'
            $failedEnable | Should -BeGreaterThan -1
            $refreeze = Get-EventIndex -Events $events -Pattern 'task-disable:OpenPath-Update' -Last
            $refreeze | Should -BeGreaterThan $failedEnable
            (Get-EventIndex -Events $events -Pattern 'task-stop:OpenPath-Update' -Last) | Should -BeGreaterThan $failedEnable
            (Get-EventIndex -Events $events -Pattern 'dns-reset:7' -Last) | Should -BeGreaterThan $refreeze
            (Get-EventIndex -Events $events -Pattern 'firewall-rule-removed' -Last) | Should -BeGreaterThan $refreeze
        }

        It "rollback re-enables only the tasks that were enabled before the first freeze" -Skip:$script:SkipEndToEnd {
            $tasks = @(
                @{ TaskName = 'OpenPath-Update'; TaskPath = '\OpenPath\'; State = 'Ready' },
                @{ TaskName = 'OpenPath-AgentUpdate'; TaskPath = '\OpenPath\'; State = 'Disabled' }
            )
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test' -DecommissionRoot
            $frozenPath = Join-Path $sb.Sandbox 'frozen-tasks.json'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $tasks; dnsAnswers = @(); taskEnableFails = $false } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            $run.Events | Should -Contain 'task-enable:OpenPath-Update'
            $run.Events | Should -Not -Contain 'task-enable:OpenPath-AgentUpdate'
            # A completed rollback no longer needs the record.
            Test-Path -LiteralPath $frozenPath | Should -BeFalse

            # A later attempt after a forced open state finds every task disabled: the record
            # from the first freeze decides, and it survives a failed rollback.
            Set-Content -LiteralPath $frozenPath -Value '{"tasks":[{"name":"OpenPath-Update","path":"\\OpenPath\\"},{"name":"OpenPath-SSE","path":"\\OpenPath\\"}]}' -Encoding ASCII
            $allDisabled = @(
                @{ TaskName = 'OpenPath-Update'; TaskPath = '\OpenPath\'; State = 'Disabled' },
                @{ TaskName = 'OpenPath-SSE'; TaskPath = '\OpenPath\'; State = 'Disabled' },
                @{ TaskName = 'OpenPath-AgentUpdate'; TaskPath = '\OpenPath\'; State = 'Disabled' }
            )
            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $allDisabled; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root
            $run.ExitCode | Should -Be 3 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'task-enable:*' } | Sort-Object) | Should -Be @('task-enable:OpenPath-SSE', 'task-enable:OpenPath-Update')

            Set-Content -LiteralPath $frozenPath -Value '{"tasks":[{"name":"OpenPath-Update","path":"\\OpenPath\\"}]}' -Encoding ASCII
            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $allDisabled; dnsAnswers = @(); protectedModeFails = $true } -Sandbox $sb.Sandbox -Root $sb.Root
            $run.ExitCode | Should -Be 1 -Because $run.Output
            Test-Path -LiteralPath $frozenPath | Should -BeTrue
        }

        It "a rollback on a disabled classroom only re-enables the agent and starts Acrylic" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test' -Whitelist "#DESACTIVADO`nexample.org"

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; acrylic = $true; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'protected-mode-restore:*' -or $_ -eq 'firewall-apply' -or $_ -like 'dns-set:*' }).Count | Should -Be 0
            $run.Events | Should -Contain 'acrylic-start'
            $run.Events | Should -Contain 'task-enable:OpenPath-Update'
        }

        It "a rollback in captive-portal mode leaves the network to the watchdog reconcile" -Skip:$script:SkipEndToEnd {
            $tasks = @($script:AgentTasks) + @(@{ TaskName = 'OpenPath-Watchdog'; TaskPath = '\OpenPath\'; State = 'Ready' })
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test' -CaptivePortalActive

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $tasks; acrylic = $true; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'protected-mode-restore:*' -or $_ -eq 'firewall-apply' -or $_ -like 'dns-set:*' }).Count | Should -Be 0
            $events = [string[]]@($run.Events)
            (Get-EventIndex -Events $events -Pattern 'task-start:OpenPath-Watchdog') | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'task-enable:OpenPath-Watchdog')
            $run.Events | Should -Contain 'acrylic-start'
        }

        It "a rollback in DNS failure open mode omits the protected-mode restore and starts the agent" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'
            Set-Content -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'dns-failure-mode.json') -Value '{"mode":"open"}' -Encoding UTF8

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'protected-mode-restore:*' -or $_ -eq 'firewall-apply' -or $_ -like 'dns-set:*' }).Count | Should -Be 0
            $run.Events | Should -Contain 'acrylic-start'
            $run.Events | Should -Contain 'task-enable:OpenPath-Update'
        }

        It "the network check skips site-local placeholders and scopes zone-less link-local servers to their adapter" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'
            $entries = @(@{ InterfaceIndex = 7; ServerAddresses = @('fec0:0:0:ffff::1', 'fec0:0:0:ffff::2', 'fe80::1', '10.77.0.53') })

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; dnsEntries = $entries; dnsAnswers = @('fec0:0:0:ffff::1|*', 'fe80::1%7|*') } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'resolve:*' } | ForEach-Object { $_.Substring(8, $_.LastIndexOf(':') - 8) } | Select-Object -Unique) | Should -Be @('fe80::1%7')
        }

        It "with every task disabled and no record, a rollback re-enables every agent task (never A without its agent)" -Skip:$script:SkipEndToEnd {
            $allDisabled = @(
                @{ TaskName = 'OpenPath-Update'; TaskPath = '\OpenPath\'; State = 'Disabled' },
                @{ TaskName = 'OpenPath-Watchdog'; TaskPath = '\OpenPath\'; State = 'Disabled' }
            )
            foreach ($withRoot in @($true, $false)) {
                $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test' -DecommissionRoot:$withRoot

                $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $allDisabled; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root

                $run.ExitCode | Should -Be 3 -Because $run.Output
                @($run.Events | Where-Object { $_ -like 'task-enable:*' } | Sort-Object) | Should -Be @('task-enable:OpenPath-Update', 'task-enable:OpenPath-Watchdog')
            }
        }

        It "a rollback with the agent's firewall disabled in its config does not require an active firewall" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test' -FirewallDisabled

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; dnsAnswers = @(); firewallInactiveAfterRestore = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            $run.Events | Should -Not -Contain 'firewall-verify'
            $run.Events | Should -Contain 'task-enable:OpenPath-Update'
        }

        It "a failure after the network check leaves DHCP DNS and no OpenPath firewall rules" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; acrylic = $true; appLockerRules = 2; appLockerRemovalFails = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $events = [string[]]@($run.Events)
            $events | Should -Contain 'firewall-rule-removed'
            $events | Should -Contain 'dns-reset:7'
            # Never back to the local resolver or a restarted Acrylic once the agent is retired.
            @($events | Where-Object { $_ -like 'dns-set:*' }).Count | Should -Be 0
            @($events | Where-Object { $_ -like 'protected-mode-restore:*' }).Count | Should -Be 0
            $events | Should -Not -Contain 'service-start'
            # The open state is complete: Acrylic is stopped (no local resolver left to forward
            # to a public or stale upstream) and the failure came after a passed check.
            $events | Should -Contain 'service-stop'
            (Get-EventIndex -Events $events -Pattern 'resolve:*') | Should -BeGreaterThan -1
            $events | Should -Contain 'task-unregister:OpenPath-Update'
            # The root is kept for the retry, as before.
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            $run.Output | Should -Match 'AppLocker rules remain'
        }

        It "the network check accepts a captive-portal answer and does not require HTTPS" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            # The portal's DNS answers every name with the portal address; HTTPS goes nowhere.
            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; dnsAnswerIp = '10.77.0.1' } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $run.Events | Should -Contain 'resolve:10.77.0.53:api.school.test'
            $run.Events | Should -Contain 'resolve:10.77.0.53:www.msftconnecttest.com'
            @($run.Events | Where-Object { $_ -like 'web:*' -or $_ -like 'ack:*' }).Count | Should -Be 0
            @($run.Events | Where-Object { $_ -like 'protected-mode-restore:*' }).Count | Should -Be 0
        }

        It "the network check reads the DNS server from the adapter, never a fixed public resolver" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'
            $entries = @(
                @{ InterfaceIndex = 7; ServerAddresses = @('127.0.0.1', '10.77.0.53') },
                # A disconnected adapter's resolver is not the network's.
                @{ InterfaceIndex = 12; ServerAddresses = @('192.0.2.200') }
            )

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; dnsEntries = $entries } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $servers = @($run.Events | Where-Object { $_ -like 'resolve:*' } | ForEach-Object { $_.Split(':')[1] } | Select-Object -Unique)
            $servers | Should -Be @('10.77.0.53')

            # No DNS server on the adapter: the check fails without ever asking a public resolver.
            $empty = New-UninstallSandbox -ApiUrl 'https://api.school.test'
            $run = Invoke-Harness -Target $empty.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; dnsEntries = @(); dnsAnswers = @('8.8.8.8|*', '1.1.1.1|*') } -Sandbox $empty.Sandbox -Root $empty.Root

            $run.ExitCode | Should -Be 3 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'resolve:*' }).Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path (Join-Path $empty.Root 'data') 'marker.txt') | Should -BeTrue
        }

        It "a task that cannot be frozen aborts before touching the network and re-arms nothing it did not stop" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; taskDisableFails = $true } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            @($run.Events | Where-Object { $_ -like 'dns-*' -or $_ -eq 'firewall-rule-removed' -or $_ -like 'task-stop:*' -or $_ -like 'task-unregister:*' }).Count | Should -Be 0
            Test-Path -LiteralPath (Join-Path (Join-Path $sb.Root 'data') 'marker.txt') | Should -BeTrue
            $run.Output | Should -Match 'Could not freeze'
        }

        It "a freeze abort re-enables only the tasks this run disabled that were enabled, and drops its own record" -Skip:$script:SkipEndToEnd {
            $tasks = @(
                @{ TaskName = 'OpenPath-AgentUpdate'; TaskPath = '\OpenPath\'; State = 'Disabled' },
                @{ TaskName = 'OpenPath-Update'; TaskPath = '\OpenPath\'; State = 'Ready' },
                @{ TaskName = 'OpenPath-SSE'; TaskPath = '\OpenPath\'; State = 'Running' }
            )
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test' -DecommissionRoot

            $run = Invoke-Harness -Target $sb.Uninstaller -Arguments @{ Decommission = $true } -Config @{ tasks = $tasks; taskDisableFails = 'OpenPath-SSE' } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 1 -Because $run.Output
            $run.Events | Should -Contain 'task-enable:OpenPath-Update'
            $run.Events | Should -Not -Contain 'task-enable:OpenPath-AgentUpdate'
            Test-Path -LiteralPath (Join-Path $sb.Sandbox 'frozen-tasks.json') | Should -BeFalse
        }

        It "a lock failure gives back only the tasks that were enabled and running when the run started" {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:UninstallerPath, [ref]$null, [ref]$null)
            foreach ($fnName in @('Undo-OpenPathUninstallFreeze', 'Remove-OpenPathUninstallFrozenTaskRecord')) {
                $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $true) | Select-Object -First 1
                $fn | Should -Not -BeNullOrEmpty -Because $fnName
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $script:UndoCalls = [System.Collections.Generic.List[string]]::new()
            function Resume-OpenPathUninstallAgentTask { param([object[]]$Tasks) foreach ($t in $Tasks) { $script:UndoCalls.Add('enable:' + $t.TaskName) } }
            function Start-OpenPathUninstallAgentTask { param([object[]]$Tasks) foreach ($t in $Tasks) { $script:UndoCalls.Add('start:' + $t.TaskName) } }
            $update = [pscustomobject]@{ TaskName = 'OpenPath-Update'; TaskPath = '\OpenPath\'; State = 'Ready' }
            $sse = [pscustomobject]@{ TaskName = 'OpenPath-SSE'; TaskPath = '\OpenPath\'; State = 'Running' }
            $record = Join-Path $TestDrive 'frozen-tasks.json'
            Set-Content -LiteralPath $record -Value '{}'

            Undo-OpenPathUninstallFreeze -EnabledTasks @($update, $sse) -RunningTasks @($sse) -Record ([pscustomobject]@{ Tasks = @($update); Created = $true; Path = $record })

            @($script:UndoCalls) | Should -Be @('enable:OpenPath-Update', 'enable:OpenPath-SSE', 'start:OpenPath-SSE')
            Test-Path -LiteralPath $record | Should -BeFalse

            # A record from an earlier attempt stays: the PC may still need it to roll back.
            Set-Content -LiteralPath $record -Value '{}'
            Undo-OpenPathUninstallFreeze -EnabledTasks @() -RunningTasks @() -Record ([pscustomobject]@{ Tasks = @($update); Created = $false; Path = $record })
            Test-Path -LiteralPath $record | Should -BeTrue
        }

        It "without -Decommission the same order applies but nothing is checked or rolled back" -Skip:$script:SkipEndToEnd {
            $sb = New-UninstallSandbox -ApiUrl 'https://api.school.test'

            $run = Invoke-Harness -Target $sb.Uninstaller -Config @{ tasks = $script:AgentTasks; firewallRules = $script:FirewallRules; dnsAnswers = @() } -Sandbox $sb.Sandbox -Root $sb.Root

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $events = [string[]]@($run.Events)
            @($events | Where-Object { $_ -like 'resolve:*' -or $_ -like 'protected-mode-restore:*' }).Count | Should -Be 0
            (Get-EventIndex -Events $events -Pattern 'task-disable:OpenPath-Update') | Should -BeLessThan (Get-EventIndex -Events $events -Pattern 'firewall-rule-removed')
            (Get-EventIndex -Events $events -Pattern 'task-unregister:OpenPath-Update') | Should -BeGreaterThan (Get-EventIndex -Events $events -Pattern 'dns-reset:*')
            Test-Path -LiteralPath $sb.Root | Should -BeFalse
        }
    }

    Context "Invoke-OpenPathDecommission.ps1 uninstaller output capture" {
        # The uninstaller's child shell writes redirected output in its console code page: UTF-8
        # under a runner that set it, the OEM code page (437, 850) under the SYSTEM scheduled task.
        BeforeAll {
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:RunnerPath, [ref]$null, [ref]$null)
            foreach ($fnName in @('ConvertFrom-DecommissionCaptureBytes', 'Read-DecommissionCapture')) {
                $fn = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fnName }, $true) | Select-Object -First 1
                $fn | Should -Not -BeNullOrEmpty -Because $fnName
                . ([scriptblock]::Create($fn.Extent.Text))
            }
            $script:Oem437 = [System.Text.Encoding]::GetEncoding(437)
            $script:Accented = "fall$([char]0x00F3) la conexi$([char]0x00F3)n"
        }

        It "decodes an OEM capture with the console code page the child inherited" {
            $path = Join-Path $TestDrive 'oem.tmp'
            [System.IO.File]::WriteAllBytes($path, $script:Oem437.GetBytes($script:Accented + "`r`n"))

            @(Read-DecommissionCapture -Path $path -FallbackEncoding $script:Oem437) | Should -Be @($script:Accented)
        }

        It "keeps a UTF-8 capture, with or without a BOM, even when the console code page is OEM" {
            $plain = Join-Path $TestDrive 'utf8.tmp'
            $bom = Join-Path $TestDrive 'utf8-bom.tmp'
            [System.IO.File]::WriteAllBytes($plain, [System.Text.UTF8Encoding]::new($false).GetBytes($script:Accented + "`n"))
            [System.IO.File]::WriteAllText($bom, $script:Accented + "`n", [System.Text.UTF8Encoding]::new($true))

            @(Read-DecommissionCapture -Path $plain -FallbackEncoding $script:Oem437) | Should -Be @($script:Accented)
            @(Read-DecommissionCapture -Path $bom -FallbackEncoding $script:Oem437) | Should -Be @($script:Accented)
        }

        It "returns one line per output line and nothing for a missing or empty capture" {
            $path = Join-Path $TestDrive 'lines.tmp'
            [System.IO.File]::WriteAllBytes($path, $script:Oem437.GetBytes("UNINSTALL INCOMPLETE:`r`n  $($script:Accented)`r`n"))
            $empty = Join-Path $TestDrive 'empty.tmp'
            [System.IO.File]::WriteAllBytes($empty, [byte[]]@())

            @(Read-DecommissionCapture -Path $path -FallbackEncoding $script:Oem437) | Should -Be @('UNINSTALL INCOMPLETE:', "  $($script:Accented)")
            @(Read-DecommissionCapture -Path $empty -FallbackEncoding $script:Oem437).Count | Should -Be 0
            @(Read-DecommissionCapture -Path (Join-Path $TestDrive 'missing.tmp') -FallbackEncoding $script:Oem437).Count | Should -Be 0
        }
    }

    Context "Invoke-OpenPathDecommission.ps1" {
        BeforeEach {
            $script:Token = 'tok-' + [guid]::NewGuid().ToString('N')
            $script:CommandId = [guid]::NewGuid().ToString()
            $script:Sandbox = Join-Path $TestDrive ("rn-" + [guid]::NewGuid().ToString('N'))
            $script:DecommissionRoot = Join-Path $script:Sandbox 'OpenPath-Decommission'
            $script:RunnerDir = Join-Path $script:DecommissionRoot 'runner'
            New-Item -ItemType Directory -Path $script:RunnerDir -Force | Out-Null
            Copy-Item -LiteralPath $script:RunnerPath -Destination (Join-Path $script:RunnerDir 'Invoke-OpenPathDecommission.ps1')
            $script:RunnerCopy = Join-Path $script:RunnerDir 'Invoke-OpenPathDecommission.ps1'
            $script:RequestFile = Join-Path $script:DecommissionRoot 'request.json'
            $script:StateFile = Join-Path $script:DecommissionRoot 'state.json'
            $script:LogFile = Join-Path $script:DecommissionRoot 'decommission.log'
            $script:UninstallerMarker = Join-Path $script:Sandbox 'uninstaller-ran.txt'
            # The agent stages the whole lib tree next to the runner; the runner resolves the
            # install root with the same helper the uninstaller uses.
            $runnerInternal = Join-Path (Join-Path $script:RunnerDir 'lib') 'internal'
            New-Item -ItemType Directory -Path $runnerInternal -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path $script:InternalLibPath 'WindowsRoot.ps1') -Destination $runnerInternal
        }

        function script:New-RunnerFixture {
            # Writes request.json, an optional state.json and a fake uninstaller that exits with
            # -UninstallerExit after echoing the token (to prove it is redacted).
            param([int]$UninstallerExit = 0, [int]$PreviousAttempts = 0, [switch]$NoRequest, [int]$LongLine = 0, [string]$Body = '', [string]$StateJson = '')
            if (-not $NoRequest) {
                $request = [ordered]@{ apiUrl = 'https://api.example.test'; machineToken = $script:Token; commandId = $script:CommandId }
                Set-Content -LiteralPath $script:RequestFile -Value ($request | ConvertTo-Json) -Encoding UTF8
            }
            if ($PreviousAttempts -gt 0) {
                Set-Content -LiteralPath $script:StateFile -Value ('{"attempt":' + $PreviousAttempts + '}') -Encoding ASCII
            }
            if ($StateJson) {
                Set-Content -LiteralPath $script:StateFile -Value $StateJson -Encoding ASCII
            }
            $long = if ($LongLine -gt 0) { "Write-Host ('x' * $LongLine)" } else { '' }
            $fake = Join-Path $script:RunnerDir 'Uninstall-OpenPath.ps1'
            if ($Body) {
                Set-Content -LiteralPath $fake -Encoding UTF8 -Value ("param([switch]`$Decommission)`n" + $Body)
                return $fake
            }
            Set-Content -LiteralPath $fake -Encoding UTF8 -Value @"
param([switch]`$Decommission)
Set-Content -LiteralPath '$($script:UninstallerMarker)' -Value ('decommission=' + `$Decommission.IsPresent)
Write-Host 'UNINSTALL INCOMPLETE:'
Write-Host '  DNS restore failed: boom (token $($script:Token))'
$long
exit $UninstallerExit
"@
            return $fake
        }

        function script:Invoke-RunnerHarness {
            param([hashtable]$Config = @{}, [hashtable]$Arguments = @{})
            $fake = Join-Path $script:RunnerDir 'Uninstall-OpenPath.ps1'
            $runnerArguments = @{ DecommissionRoot = $script:DecommissionRoot; UninstallerPath = $fake }
            foreach ($key in $Arguments.Keys) { $runnerArguments[$key] = $Arguments[$key] }
            return Invoke-Harness -Target $script:RunnerCopy -Arguments $runnerArguments -Config $Config -Sandbox $script:Sandbox -Root (Join-Path $script:Sandbox 'unused')
        }

        function script:Get-AckEvents {
            param($Run)
            return @($Run.Events | Where-Object { $_ -like 'ack:*' } | ForEach-Object {
                    $ack = $_.Substring(4) | ConvertFrom-Json
                    [pscustomobject]@{ Uri = $ack.uri; Auth = $ack.auth; Timeout = $ack.timeout; Redirects = $ack.redirects; Body = ($ack.body | ConvertFrom-Json) }
                })
        }

        It "exit 0 posts completed, deletes request.json and unregisters the task" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null
            $frozen = Join-Path $script:DecommissionRoot 'frozen-tasks.json'
            Set-Content -LiteralPath $frozen -Value '{"tasks":[]}' -Encoding ASCII

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Get-Content -LiteralPath $script:UninstallerMarker | Should -Be 'decommission=True'
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Uri | Should -Be 'https://api.example.test/api/machines/decommission/ack'
            $acks[0].Auth | Should -Be "Bearer $($script:Token)"
            $acks[0].Timeout | Should -BeGreaterThan 0
            $acks[0].Body.commandId | Should -Be $script:CommandId
            $acks[0].Body.phase | Should -Be 'completed'
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            Test-Path -LiteralPath $script:StateFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
            # The runner directory is removed by a one-shot task; the log survives.
            $run.Events | Should -Contain 'task-register:OpenPathDecommissionCleanup'
            Test-Path -LiteralPath $script:LogFile | Should -BeTrue
            Test-Path -LiteralPath $frozen | Should -BeFalse
        }

        It "schedules the runner directory removal through an encoded one-shot command" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness

            $action = @($run.Events | Where-Object { $_ -like 'task-action:*' })
            $action.Count | Should -Be 1
            $encoded = ($action[0] -replace '^.*-EncodedCommand\s+', '').Trim()
            $decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
            $decoded | Should -Match ([regex]::Escape($script:RunnerDir))
            $decoded | Should -Match 'Remove-Item'
            $decoded | Should -Not -Match ([regex]::Escape($script:LogFile))
        }

        It "first attempt starts the counter at 1" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $ack = @(Get-AckEvents -Run $run)[0]
            $ack.Body.attempt | Should -Be 1
            $ack.Body.final | Should -BeFalse
            (Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json).attempt | Should -Be 1
        }

        It "exit 1 on attempt 2 posts failed final=false and keeps task and request.json" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 -PreviousAttempts 1 | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.commandId | Should -Be $script:CommandId
            $acks[0].Body.attempt | Should -Be 2
            $acks[0].Body.final | Should -BeFalse
            $acks[0].Body.error | Should -Match 'code 1'
            $acks[0].Body.error | Should -Match 'DNS restore failed'
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            (Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json).attempt | Should -Be 2
            @($run.Events | Where-Object { $_ -like 'task-unregister:*' }).Count | Should -Be 0
            @($run.Events | Where-Object { $_ -like 'task-register:*' }).Count | Should -Be 0
        }

        It "the runner reports a rollback as failed with network-check-failed and keeps retrying" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 3 -PreviousAttempts 1 | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 2
            $acks[0].Body.final | Should -BeFalse
            $acks[0].Body.error | Should -Be 'network-check-failed'
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            @($run.Events | Where-Object { $_ -like 'task-unregister:*' }).Count | Should -Be 0

            # The fifth rolled-back attempt is final and cleans up (the PC stays protected, agent alive).
            New-RunnerFixture -UninstallerExit 3 -PreviousAttempts 4 | Out-Null
            $run = Invoke-RunnerHarness
            $acks = @(Get-AckEvents -Run $run)
            $acks[0].Body.error | Should -Be 'network-check-failed'
            $acks[0].Body.attempt | Should -Be 5
            $acks[0].Body.final | Should -BeTrue
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
        }

        It "exit 2 (non-critical leftovers) also reports failed" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 2 -PreviousAttempts 2 | Out-Null

            $run = Invoke-RunnerHarness

            $ack = @(Get-AckEvents -Run $run)[0]
            $ack.Body.phase | Should -Be 'failed'
            $ack.Body.attempt | Should -Be 3
            $ack.Body.error | Should -Match 'code 2'
        }

        It "attempt 5 failure posts final=true and cleans up" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 -PreviousAttempts 4 | Out-Null
            $frozen = Join-Path $script:DecommissionRoot 'frozen-tasks.json'
            Set-Content -LiteralPath $frozen -Value '{"tasks":[]}' -Encoding ASCII

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 5
            $acks[0].Body.final | Should -BeTrue
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            Test-Path -LiteralPath $script:StateFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
            $run.Events | Should -Contain 'task-register:OpenPathDecommissionCleanup'
            Test-Path -LiteralPath $script:LogFile | Should -BeTrue
            Test-Path -LiteralPath $frozen | Should -BeFalse
        }

        It "an unconfirmed final failure retries only the sanitized failed ack after HTTP <Status>" -Skip:$script:SkipEndToEnd -ForEach @(
            @{ Status = 0 }
            @{ Status = 400 }
            @{ Status = 403 }
        ) {
            New-RunnerFixture -UninstallerExit 1 -PreviousAttempts 4 | Out-Null
            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @($Status, $Status, $Status) }
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            (Get-Content -LiteralPath $script:StateFile -Raw) | Should -Not -Match ([regex]::Escape($script:Token))
            Remove-Item -LiteralPath $script:UninstallerMarker -Force

            $retry = Invoke-RunnerHarness
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            $ack = @(Get-AckEvents -Run $retry)[0]
            $ack.Body.phase | Should -Be 'failed'
            $ack.Body.final | Should -BeTrue
            $ack.Body.attempt | Should -Be 5
            $ack.Body.error | Should -Match 'DNS restore failed'
            $ack.Body.error | Should -Not -Match ([regex]::Escape($script:Token))
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
        }

        It "exhausting final failure ack retries cleans up and retains the command marker" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 -PreviousAttempts 4 | Out-Null
            $null = Invoke-RunnerHarness -Config @{ ackStatuses = @(403) }
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            Remove-Item -LiteralPath $script:UninstallerMarker -Force
            for ($i = 0; $i -lt 5; $i++) {
                $null = Invoke-RunnerHarness -Config @{ ackStatuses = @(403) }
            }
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            (Get-Content -LiteralPath (Join-Path $script:DecommissionRoot 'finished-command') -Raw).Trim() | Should -Be $script:CommandId
        }

        It "an explicit stale response cleans up an outstanding final failure" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -StateJson '{"attempt":5,"finalError":"network-check-failed","ackOnlyFirings":0}' | Out-Null
            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @('stale') }
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            @(Get-AckEvents -Run $run)[0].Body.phase | Should -Be 'failed'
        }

        It "preserves Unicode in an undelivered final failure" -Skip:$script:SkipEndToEnd {
            $message = "fall$([char]0x00F3) la conexi$([char]0x00F3)n"
            New-RunnerFixture -PreviousAttempts 4 -Body "Write-Host '$message'; exit 1" | Out-Null
            $null = Invoke-RunnerHarness -Config @{ ackStatuses = @(403) }
            $retry = Invoke-RunnerHarness
            @(Get-AckEvents -Run $retry)[0].Body.error | Should -Match ([regex]::Escape($message))
        }

        It "the ack error never contains the machine token" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 | Out-Null

            $run = Invoke-RunnerHarness

            $ack = @(Get-AckEvents -Run $run)[0]
            $ack.Body.error | Should -Not -BeNullOrEmpty
            $ack.Body.error | Should -Not -Match ([regex]::Escape($script:Token))
            # Neither do the log or the console output.
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Not -Match ([regex]::Escape($script:Token))
            $run.Output | Should -Not -Match ([regex]::Escape($script:Token))
            # The token only travels in the Authorization header.
            $ack.Auth | Should -Be "Bearer $($script:Token)"
        }

        It "the ack error is at most 500 characters" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 -LongLine 3000 | Out-Null

            $run = Invoke-RunnerHarness

            $ack = @(Get-AckEvents -Run $run)[0]
            $ack.Body.error.Length | Should -BeLessOrEqual 500
        }

        It "an uninstaller that throws (stderr, exit 1) still gets a failed ack with the error" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -PreviousAttempts 1 -Body "throw 'uninstaller-exploded'" | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 2
            $acks[0].Body.final | Should -BeFalse
            $acks[0].Body.error | Should -Match 'uninstaller-exploded'
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
        }

        It "an uninstaller that writes to stderr then exits 1 still gets a failed ack, final with cleanup on attempt 5" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -PreviousAttempts 4 -Body "[Console]::Error.WriteLine('stderr-boom $($script:Token)'); exit 1" | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 5
            $acks[0].Body.final | Should -BeTrue
            $acks[0].Body.error | Should -Match 'stderr-boom'
            $acks[0].Body.error | Should -Not -Match ([regex]::Escape($script:Token))
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Not -Match ([regex]::Escape($script:Token))
        }

        It "an unexpected runner failure after the counter was persisted still sends a final failed ack and cleans up" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 -PreviousAttempts 4 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ startProcessFails = $true }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 5
            $acks[0].Body.final | Should -BeTrue
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
        }

        It "missing request.json exits non-zero without calling the uninstaller" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 -NoRequest | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Not -Be 0
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            @(Get-AckEvents -Run $run).Count | Should -Be 0
        }

        It "a malformed request.json exits non-zero without calling the uninstaller" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 -NoRequest | Out-Null
            Set-Content -LiteralPath $script:RequestFile -Value '{"apiUrl":"https://api.example.test","machineToken":"t","commandId":"not-a-uuid"}'

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Not -Be 0
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            @(Get-AckEvents -Run $run).Count | Should -Be 0
        }

        It "retries each ack 3 times with 10 s waits and succeeds on the third try" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @(0, 503, 200) }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @(Get-AckEvents -Run $run).Count | Should -Be 3
            @($run.Events | Where-Object { $_ -eq 'sleep:10' }).Count | Should -Be 2
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
        }

        It "gives up after 3 failed tries; an undelivered completed ack keeps the task and request for ack-only retries" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @(0, 0, 0, 0) }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            @(Get-AckEvents -Run $run).Count | Should -Be 3
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            $state = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json
            $state.attempt | Should -Be 1
            $state.uninstalled | Should -BeTrue
            $state.ackOnlyFirings | Should -Be 0
            @($run.Events | Where-Object { $_ -like 'task-unregister:*' }).Count | Should -Be 0
            @($run.Events | Where-Object { $_ -like 'task-register:*' }).Count | Should -Be 0
        }

        It "an ack-only firing sends only the completed ack, never re-runs the uninstaller, and cleans up when accepted" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 -StateJson '{"attempt":1,"uninstalled":true,"ackOnlyFirings":0}' | Out-Null

            $run = Invoke-RunnerHarness

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'completed'
            $acks[0].Body.commandId | Should -Be $script:CommandId
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            Test-Path -LiteralPath $script:StateFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
            $run.Events | Should -Contain 'task-register:OpenPathDecommissionCleanup'
        }

        It "an ack-only firing whose completed ack is rejected (HTTP <Status>) cleans up" -Skip:$script:SkipEndToEnd -ForEach @(
            @{ Status = 400 }
            @{ Status = 403 }
            @{ Status = 404 }
        ) {
            New-RunnerFixture -StateJson '{"attempt":2,"uninstalled":true,"ackOnlyFirings":1}' | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @($Status) }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            @(Get-AckEvents -Run $run).Count | Should -Be 1
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
        }

        It "an undelivered ack-only firing counts the firing and keeps everything" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -StateJson '{"attempt":2,"uninstalled":true,"ackOnlyFirings":1}' | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @(0, 0, 0) }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            @(Get-AckEvents -Run $run | Where-Object { $_.Body.phase -ne 'completed' }).Count | Should -Be 0
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            $state = Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json
            $state.attempt | Should -Be 2
            $state.uninstalled | Should -BeTrue
            $state.ackOnlyFirings | Should -Be 2
            @($run.Events | Where-Object { $_ -like 'task-unregister:*' }).Count | Should -Be 0
        }

        It "gives up on the completed ack after 5 ack-only firings and cleans up" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -StateJson '{"attempt":1,"uninstalled":true,"ackOnlyFirings":4}' | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @(0, 0, 0) }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $script:UninstallerMarker | Should -BeFalse
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
            $run.Events | Should -Contain 'task-unregister:OpenPathDecommission'
        }

        It "a null exit code from the uninstaller process is a failure, never completed" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 -PreviousAttempts 1 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ startProcessNullExitCode = $true }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 2
            $acks[0].Body.final | Should -BeFalse
            $acks[0].Body.error | Should -Match 'code -1'
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
        }

        It "exit 0 with the install root still present is a failed attempt" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null
            $root = Join-Path $script:Sandbox 'OpenPath'
            New-Item -ItemType Directory -Path $root -Force | Out-Null

            $run = Invoke-RunnerHarness -Config @{ root = $root }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.attempt | Should -Be 1
            $acks[0].Body.error | Should -Match 'install root'
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            (Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json).uninstalled | Should -Not -BeTrue
        }

        It "exit 0 with an OpenPath-* scheduled task left is a failed attempt" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ tasks = @(@{ TaskName = 'OpenPath-Watchdog'; TaskPath = '\OpenPath\' }) }

            $acks = @(Get-AckEvents -Run $run)
            $acks.Count | Should -Be 1
            $acks[0].Body.phase | Should -Be 'failed'
            $acks[0].Body.error | Should -Match 'OpenPath-Watchdog'
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
        }

        It "acks never follow redirects" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 | Out-Null

            $run = Invoke-RunnerHarness

            @(Get-AckEvents -Run $run)[0].Redirects | Should -Be 0
        }

        It "a 200 answer that is not success=true (<Reply>) is retried and never counts as delivered" -Skip:$script:SkipEndToEnd -ForEach @(
            @{ Reply = 'html' }
            @{ Reply = 'nosuccess' }
        ) {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @($Reply, $Reply, $Reply) }

            @(Get-AckEvents -Run $run).Count | Should -Be 3
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            (Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json).uninstalled | Should -BeTrue
        }

        It "the directory-removal task runs as SYSTEM by SID" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness

            $run.Events | Should -Contain 'task-principal:S-1-5-18:ServiceAccount'
        }

        It "defaults the decommission root to the parent of its own runner directory" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null
            # Program Files points elsewhere (another bitness view): the default must not use it.
            $elsewhere = Join-Path $TestDrive ('pf-' + [guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $elsewhere -Force | Out-Null

            $run = Invoke-RunnerHarness -Config @{ sandbox = $elsewhere } -Arguments @{ DecommissionRoot = '' }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Get-Content -LiteralPath $script:UninstallerMarker | Should -Be 'decommission=True'
            @(Get-AckEvents -Run $run)[0].Body.phase | Should -Be 'completed'
            Test-Path -LiteralPath $script:RequestFile | Should -BeFalse
        }

        It "a non-final failure whose ack never arrives keeps everything for the next trigger" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @(0, 0, 0) }

            $run.ExitCode | Should -Be 0 -Because $run.Output
            Test-Path -LiteralPath $script:RequestFile | Should -BeTrue
            (Get-Content -LiteralPath $script:StateFile -Raw | ConvertFrom-Json).attempt | Should -Be 1
        }

        It "does not retry an ack the server rejected (400 stale or invalid)" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 0 | Out-Null

            $run = Invoke-RunnerHarness -Config @{ ackStatuses = @(400) }

            @(Get-AckEvents -Run $run).Count | Should -Be 1
            @($run.Events | Where-Object { $_ -like 'sleep:*' }).Count | Should -Be 0
        }

        It "never sends the started phase" -Skip:$script:SkipEndToEnd {
            New-RunnerFixture -UninstallerExit 1 | Out-Null

            $run = Invoke-RunnerHarness

            @(Get-AckEvents -Run $run | Where-Object { $_.Body.phase -eq 'started' }).Count | Should -Be 0
        }

        It "does not match the install-root cleanup wildcards" {
            $content = Get-Content -LiteralPath $script:RunnerPath -Raw
            $content | Should -Match "TaskName = 'OpenPathDecommission'"
            $content | Should -Match "CleanupTaskName = 'OpenPathDecommissionCleanup'"
            'OpenPathDecommission' | Should -Not -BeLike 'OpenPath-*'
            'OpenPathDecommissionCleanup' | Should -Not -BeLike 'OpenPath-*'
        }
    }
}

# Agent side of the decommission: directive parsing, capability check, hardened
# directory and runner staging. Everything Windows-only (ACL cmdlets, scheduled
# tasks) is stubbed or mocked; the filesystem work runs for real inside $TestDrive.

Describe "Decommission directive on the agent" {
    BeforeAll {
        Import-Module (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'Update.Runtime.psm1') -Force

        # Module-scope stubs so Pester can mock commands that only exist on Windows.
        InModuleScope Update.Runtime {
            function script:Write-OpenPathLog { param([string]$Message, [string]$Level = 'INFO') }
            function script:Set-OpenPathConfig { param([PSCustomObject]$Config) }
            function script:Get-ScheduledTask { param([string]$TaskName, [string]$TaskPath) }
            function script:Unregister-ScheduledTask { param([string]$TaskName, [string]$TaskPath, [switch]$Confirm) }
            function script:Stop-ScheduledTask { param([string]$TaskName, [string]$TaskPath) }
            function script:New-ScheduledTaskAction { param([string]$Execute, [string]$Argument, [string]$WorkingDirectory) }
            function script:New-ScheduledTaskTrigger { param([switch]$Once, [switch]$AtStartup, $At, $RepetitionInterval) }
            function script:New-ScheduledTaskPrincipal { param([string]$UserId, [string]$LogonType, [string]$RunLevel) }
            function script:New-ScheduledTaskSettingsSet { param([string]$MultipleInstances, [switch]$StartWhenAvailable, [switch]$AllowStartIfOnBatteries, [switch]$DontStopIfGoingOnBatteries) }
            function script:Register-ScheduledTask { param([string]$TaskName, [string]$TaskPath, $Action, $Trigger, $Principal, $Settings, [switch]$Force) }
        }

        $script:IsWindowsHost = ($PSVersionTable.PSEdition -eq 'Desktop') -or ((Get-Variable -Name IsWindows -ValueOnly -ErrorAction SilentlyContinue) -eq $true)
        $script:CommandId = '3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b'
    }

    Context "Get-OpenPathDecommissionDirective" {
        It "returns null for <Name>" -ForEach @(
            @{ Name = 'null'; Json = $null }
            @{ Name = 'success=false with a directive'; Json = '{"success":false,"decommission":{"commandId":"3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b"}}' }
            @{ Name = 'a response without decommission'; Json = '{"success":true,"captivePortalDomains":[]}' }
            @{ Name = 'a null decommission'; Json = '{"success":true,"decommission":null}' }
            @{ Name = 'a non-uuid commandId'; Json = '{"success":true,"decommission":{"commandId":"not-a-uuid"}}' }
            @{ Name = 'a uuid that is not v4'; Json = '{"success":true,"decommission":{"commandId":"3f2b8a52-6f1e-1c7d-9a0b-1c2d3e4f5a6b"}}' }
            @{ Name = 'an HTML string'; Json = '"<html><body>Login to the network</body></html>"' }
        ) {
            $response = $null
            if ($null -ne $Json) { $response = $Json | ConvertFrom-Json }
            InModuleScope Update.Runtime -Parameters @{ Response = $response } {
                param($Response)
                Get-OpenPathDecommissionDirective -Response $Response | Should -BeNullOrEmpty
            }
        }

        It "returns the commandId for a valid directive" {
            $response = '{"success":true,"captivePortalDomains":[],"decommission":{"commandId":"3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b"}}' | ConvertFrom-Json
            InModuleScope Update.Runtime -Parameters @{ Response = $response } {
                param($Response)
                Get-OpenPathDecommissionDirective -Response $Response | Should -Be '3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b'
            }
        }
    }

    Context "Test-OpenPathDecommissionCapableUninstaller" {
        It "is true for the shipped uninstaller" {
            $shipped = Join-Path (Join-Path $PSScriptRoot '..') 'Uninstall-OpenPath.ps1'
            Copy-Item -LiteralPath $shipped -Destination (Join-Path $TestDrive 'Uninstall-OpenPath.ps1') -Force
            InModuleScope Update.Runtime -Parameters @{ Root = $TestDrive } {
                param($Root)
                Test-OpenPathDecommissionCapableUninstaller -OpenPathRoot $Root | Should -BeTrue
            }
        }

        It "is false for an uninstaller without -Decommission, a missing one and a syntax error" {
            $legacyRoot = Join-Path $TestDrive 'legacy'
            $brokenRoot = Join-Path $TestDrive 'broken'
            New-Item -ItemType Directory -Path $legacyRoot, $brokenRoot | Out-Null
            Set-Content -LiteralPath (Join-Path $legacyRoot 'Uninstall-OpenPath.ps1') -Value 'param([switch]$KeepAcrylic)'
            Set-Content -LiteralPath (Join-Path $brokenRoot 'Uninstall-OpenPath.ps1') -Value 'param([switch]$Decommission) function {{{'
            InModuleScope Update.Runtime -Parameters @{ Legacy = $legacyRoot; Broken = $brokenRoot; Missing = (Join-Path $TestDrive 'missing') } {
                param($Legacy, $Broken, $Missing)
                Test-OpenPathDecommissionCapableUninstaller -OpenPathRoot $Legacy | Should -BeFalse
                Test-OpenPathDecommissionCapableUninstaller -OpenPathRoot $Broken | Should -BeFalse
                Test-OpenPathDecommissionCapableUninstaller -OpenPathRoot $Missing | Should -BeFalse
            }
        }
    }

    Context "Remove-OpenPathDecommissionRunner (a reinstall cancels a lingering runner)" {
        BeforeEach {
            $script:Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $script:Root = Join-Path $script:Work 'OpenPath-Decommission'
            $script:Runner = Join-Path $script:Root 'runner'
            New-Item -ItemType Directory -Path (Join-Path $script:Runner 'lib') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Runner 'Invoke-OpenPathDecommission.ps1') -Value 'runner'
            Set-Content -LiteralPath (Join-Path $script:Root 'request.json') -Value '{"machineToken":"tok"}'
            Set-Content -LiteralPath (Join-Path $script:Root 'state.json') -Value '{"attempt":1}'
            Set-Content -LiteralPath (Join-Path $script:Root 'decommission.log') -Value 'history'
            $script:Victim = Join-Path $script:Work 'victim'
            New-Item -ItemType Directory -Path $script:Victim | Out-Null
            Set-Content -LiteralPath (Join-Path $script:Victim 'keep.txt') -Value 'precious'
            $script:LinkType = if ($script:IsWindowsHost) { 'Junction' } else { 'SymbolicLink' }
        }

        It "stops and unregisters both runner tasks and deletes request, state and runner without following links" {
            New-Item -ItemType $script:LinkType -Path (Join-Path $script:Runner 'lib\linked') -Target $script:Victim | Out-Null

            InModuleScope Update.Runtime -Parameters @{ Root = $script:Root } {
                param($Root)
                Mock Write-OpenPathLog {}
                Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = $TaskName; TaskPath = '\' } }
                Mock Stop-ScheduledTask {}
                Mock Unregister-ScheduledTask {}

                Remove-OpenPathDecommissionRunner -Root $Root

                foreach ($name in @('OpenPathDecommission', 'OpenPathDecommissionCleanup')) {
                    Should -Invoke Stop-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq $name -and $TaskPath -eq '\' }
                    Should -Invoke Unregister-ScheduledTask -Times 1 -Exactly -ParameterFilter { $TaskName -eq $name -and $TaskPath -eq '\' }
                }
            }

            Test-Path -LiteralPath (Join-Path $script:Root 'request.json') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Root 'state.json') | Should -BeFalse
            Test-Path -LiteralPath $script:Runner | Should -BeFalse
            # The log stays for diagnosis; the link target is never followed.
            Test-Path -LiteralPath (Join-Path $script:Root 'decommission.log') | Should -BeTrue
            (Get-Content -LiteralPath (Join-Path $script:Victim 'keep.txt') -Raw).Trim() | Should -Be 'precious'
        }

        It "removes a linked decommission root as a link and never touches its target" {
            $linkedRoot = Join-Path $script:Work 'linked-root'
            Set-Content -LiteralPath (Join-Path $script:Victim 'request.json') -Value 'not ours'
            New-Item -ItemType $script:LinkType -Path $linkedRoot -Target $script:Victim | Out-Null

            InModuleScope Update.Runtime -Parameters @{ Root = $linkedRoot } {
                param($Root)
                Mock Write-OpenPathLog {}
                Mock Get-ScheduledTask {}
                Remove-OpenPathDecommissionRunner -Root $Root
            }

            Test-Path -LiteralPath $linkedRoot | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $script:Victim 'request.json') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $script:Victim 'keep.txt') | Should -BeTrue
        }

        It "is a no-op when nothing was ever staged" {
            InModuleScope Update.Runtime -Parameters @{ Root = (Join-Path $script:Work 'absent') } {
                param($Root)
                Mock Write-OpenPathLog {}
                Mock Get-ScheduledTask {}
                Mock Unregister-ScheduledTask {}
                { Remove-OpenPathDecommissionRunner -Root $Root } | Should -Not -Throw
                Should -Invoke Unregister-ScheduledTask -Times 0 -Exactly
            }
        }
    }

    Context "Initialize-OpenPathDecommissionDirectory" {
        BeforeEach {
            $script:Work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $script:Work | Out-Null
        }

        It "replaces a junction without following it" {
            $victim = Join-Path $script:Work 'victim'
            New-Item -ItemType Directory -Path $victim | Out-Null
            Set-Content -LiteralPath (Join-Path $victim 'keep.txt') -Value 'precious'
            $link = Join-Path $script:Work 'OpenPath-Decommission'
            $linkType = if ($script:IsWindowsHost) { 'Junction' } else { 'SymbolicLink' }
            New-Item -ItemType $linkType -Path $link -Target $victim | Out-Null

            InModuleScope Update.Runtime -Parameters @{ Path = $link } {
                param($Path)
                Mock Write-OpenPathLog {}
                Mock New-OpenPathDecommissionSecureDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
                Mock Set-OpenPathDecommissionDirectoryAcl {}
                Mock Get-OpenPathDecommissionAclSummary {
                    [pscustomobject]@{ OwnerSid = 'S-1-5-32-544'; IsProtected = $true; Rules = @(
                            [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Allow'; Rights = 2032127; IsInherited = $false },
                            [pscustomobject]@{ Sid = 'S-1-5-32-544'; Type = 'Allow'; Rights = 2032127; IsInherited = $false }) }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeTrue
            }

            (Get-Item -LiteralPath $link -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint | Should -Be 0
            Test-Path -LiteralPath (Join-Path $victim 'keep.txt') | Should -BeTrue
            (Get-Content -LiteralPath (Join-Path $victim 'keep.txt') -Raw).Trim() | Should -Be 'precious'
            @(Get-ChildItem -LiteralPath $link -Force).Count | Should -Be 0
        }

        It "replaces a pre-existing directory owned by a standard user" {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            New-Item -ItemType Directory -Path (Join-Path $path 'runner') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $path 'runner\planted.ps1') -Value 'evil'
            Set-Content -LiteralPath (Join-Path $path 'request.json') -Value '{}'

            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                $script:Applied = $false
                Mock Write-OpenPathLog {}
                Mock New-OpenPathDecommissionSecureDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $script:Applied = $true }
                Mock Set-OpenPathDecommissionDirectoryAcl { $script:Applied = $true }
                Mock Get-OpenPathDecommissionAclSummary {
                    if (-not $script:Applied) {
                        return [pscustomobject]@{ OwnerSid = 'S-1-5-21-1111-2222-3333-1001'; IsProtected = $false; Rules = @() }
                    }
                    [pscustomobject]@{ OwnerSid = 'S-1-5-32-544'; IsProtected = $true; Rules = @(
                            [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Allow'; Rights = 2032127; IsInherited = $false },
                            [pscustomobject]@{ Sid = 'S-1-5-32-544'; Type = 'Allow'; Rights = 2032127; IsInherited = $false }) }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeTrue
            }

            Test-Path -LiteralPath $path -PathType Container | Should -BeTrue
            @(Get-ChildItem -LiteralPath $path -Force).Count | Should -Be 0
        }

        It "keeps the contents of a directory already owned by Administrators" {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            New-Item -ItemType Directory -Path $path | Out-Null
            Set-Content -LiteralPath (Join-Path $path 'state.json') -Value '{"attempt":2}'

            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                Mock Write-OpenPathLog {}
                Mock New-OpenPathDecommissionSecureDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
                Mock Set-OpenPathDecommissionDirectoryAcl {}
                Mock Get-OpenPathDecommissionAclSummary {
                    [pscustomobject]@{ OwnerSid = 'S-1-5-32-544'; IsProtected = $true; Rules = @(
                            [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Allow'; Rights = 2032127; IsInherited = $false },
                            [pscustomobject]@{ Sid = 'S-1-5-32-544'; Type = 'Allow'; Rights = 2032127; IsInherited = $false }) }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeTrue
            }

            Test-Path -LiteralPath (Join-Path $path 'state.json') | Should -BeTrue
        }

        It "applies owner S-1-5-32-544 and full control for only S-1-5-18 and S-1-5-32-544, protected" {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                $script:Call = $null
                Mock Write-OpenPathLog {}
                Mock New-OpenPathDecommissionSecureDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
                Mock New-OpenPathDecommissionSecureDirectory {
                    New-Item -ItemType Directory -Path $Path -Force | Out-Null
                    $script:Call = @{ OwnerSid = $OwnerSid; Sids = @($FullControlSids) }
                }
                Mock Set-OpenPathDecommissionDirectoryAcl { $script:Call = @{ OwnerSid = $OwnerSid; Sids = @($FullControlSids) } }
                Mock Get-OpenPathDecommissionAclSummary {
                    [pscustomobject]@{ OwnerSid = $script:Call.OwnerSid; IsProtected = $true; Rules = @(
                            foreach ($sid in $script:Call.Sids) { [pscustomobject]@{ Sid = $sid; Type = 'Allow'; Rights = 2032127; IsInherited = $false } }) }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeTrue
                $script:Call.OwnerSid | Should -Be 'S-1-5-32-544'
                (@($script:Call.Sids) | Sort-Object) -join '|' | Should -Be 'S-1-5-18|S-1-5-32-544'
                # The directory is created together with its security, never with an inherited ACL.
                Should -Invoke New-OpenPathDecommissionSecureDirectory -Times 1 -Exactly -ParameterFilter {
                    $OwnerSid -eq 'S-1-5-32-544' -and ((@($FullControlSids) | Sort-Object) -join '|') -eq 'S-1-5-18|S-1-5-32-544'
                }
            }
        }

        It "returns false when the re-read ACL does not match exactly (<Name>)" -ForEach @(
            @{ Name = 'extra Users entry'; Owner = 'S-1-5-32-544'; Protected = $true; Extra = @{ Sid = 'S-1-5-32-545'; Type = 'Allow'; Rights = 2032127; IsInherited = $false } }
            @{ Name = 'inheritance not cut'; Owner = 'S-1-5-32-544'; Protected = $false; Extra = $null }
            @{ Name = 'wrong owner'; Owner = 'S-1-5-21-1-2-3-1001'; Protected = $true; Extra = $null }
            @{ Name = 'inherited entry'; Owner = 'S-1-5-32-544'; Protected = $true; Extra = @{ Sid = 'S-1-5-18'; Type = 'Allow'; Rights = 2032127; IsInherited = $true } }
            @{ Name = 'reduced rights'; Owner = 'S-1-5-32-544'; Protected = $true; Extra = @{ Sid = 'S-1-5-32-544'; Type = 'Allow'; Rights = 1179817; IsInherited = $false } }
        ) {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            InModuleScope Update.Runtime -Parameters @{ Path = $path; Owner = $Owner; Protected = $Protected; Extra = $Extra } {
                param($Path, $Owner, $Protected, $Extra)
                Mock Write-OpenPathLog {}
                Mock New-OpenPathDecommissionSecureDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
                Mock Set-OpenPathDecommissionDirectoryAcl {}
                Mock Get-OpenPathDecommissionAclSummary {
                    $rules = @(
                        [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Allow'; Rights = 2032127; IsInherited = $false }
                    )
                    if ($Extra -and $Extra.Sid -eq 'S-1-5-32-544') { $rules += [pscustomobject]$Extra }
                    else {
                        $rules += [pscustomobject]@{ Sid = 'S-1-5-32-544'; Type = 'Allow'; Rights = 2032127; IsInherited = $false }
                        if ($Extra) { $rules += [pscustomobject]$Extra }
                    }
                    [pscustomobject]@{ OwnerSid = $Owner; IsProtected = $Protected; Rules = $rules }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeFalse
            }
        }

        It "fails when the directory is re-created between the delete and the create" {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            New-Item -ItemType Directory -Path $path | Out-Null
            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                Mock Write-OpenPathLog {}
                # The delete "succeeds" but the directory is back (a student re-created it).
                Mock Remove-OpenPathDecommissionPath {}
                Mock New-OpenPathDecommissionSecureDirectory {}
                Mock Set-OpenPathDecommissionDirectoryAcl {}
                Mock Get-OpenPathDecommissionAclSummary {
                    [pscustomobject]@{ OwnerSid = 'S-1-5-21-1111-2222-3333-1001'; IsProtected = $false; Rules = @() }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeFalse
                Should -Invoke Set-OpenPathDecommissionDirectoryAcl -Times 0 -Exactly
                Should -Invoke New-OpenPathDecommissionSecureDirectory -Times 0 -Exactly
            }
        }

        It "refuses a directory a student created after the existence check, without applying the ACL" {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                Mock Write-OpenPathLog {}
                # CreateDirectory succeeds silently on an existing directory: the student's one.
                Mock New-OpenPathDecommissionSecureDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
                Mock Set-OpenPathDecommissionDirectoryAcl {}
                Mock Get-OpenPathDecommissionAclSummary {
                    [pscustomobject]@{ OwnerSid = 'S-1-5-21-1111-2222-3333-1001'; IsProtected = $false; Rules = @() }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeFalse
                Should -Invoke Set-OpenPathDecommissionDirectoryAcl -Times 0 -Exactly
            }
        }

        It "purges children not owned by SYSTEM or Administrators from a kept directory" {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            New-Item -ItemType Directory -Path (Join-Path $path 'planted-dir') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $path 'state.json') -Value '{"attempt":1}'
            Set-Content -LiteralPath (Join-Path $path 'request.json.tmp') -Value 'student file'
            Set-Content -LiteralPath (Join-Path $path 'decommission.log') -Value 'student log'

            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                Mock Write-OpenPathLog {}
                Mock New-OpenPathDecommissionSecureDirectory {}
                Mock Set-OpenPathDecommissionDirectoryAcl {}
                Mock Get-OpenPathDecommissionAclSummary {
                    $owner = 'S-1-5-32-544'
                    if ($Path -match 'planted-dir|request\.json\.tmp|decommission\.log') { $owner = 'S-1-5-21-1111-2222-3333-1001' }
                    [pscustomobject]@{ OwnerSid = $owner; IsProtected = $true; Rules = @(
                            [pscustomobject]@{ Sid = 'S-1-5-18'; Type = 'Allow'; Rights = 2032127; IsInherited = $false },
                            [pscustomobject]@{ Sid = 'S-1-5-32-544'; Type = 'Allow'; Rights = 2032127; IsInherited = $false }) }
                }
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeTrue
            }

            Test-Path -LiteralPath (Join-Path $path 'state.json') | Should -BeTrue
            Test-Path -LiteralPath (Join-Path $path 'planted-dir') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $path 'request.json.tmp') | Should -BeFalse
            Test-Path -LiteralPath (Join-Path $path 'decommission.log') | Should -BeFalse
        }

        It "applies the real ACL on Windows and reads it back" -Skip:(-not $script:IsElevatedWindowsHost) {
            $path = Join-Path $script:Work 'OpenPath-Decommission'
            InModuleScope Update.Runtime -Parameters @{ Path = $path } {
                param($Path)
                Mock Write-OpenPathLog {}
                Initialize-OpenPathDecommissionDirectory -Path $Path | Should -BeTrue
                $summary = Get-OpenPathDecommissionAclSummary -Path $Path
                $summary.OwnerSid | Should -Be 'S-1-5-32-544'
                $summary.IsProtected | Should -BeTrue
                (@($summary.Rules | ForEach-Object { $_.Sid } | Sort-Object) -join '|') | Should -Be 'S-1-5-18|S-1-5-32-544'
            }
        }
    }

    Context "Invoke-OpenPathDecommissionRequest" {
        BeforeEach {
            $script:Sandbox = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $script:InstallRoot = Join-Path $script:Sandbox 'OpenPath'
            $script:DecommissionRoot = Join-Path $script:Sandbox 'OpenPath-Decommission'
            New-Item -ItemType Directory -Path (Join-Path $script:InstallRoot 'lib\internal') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $script:InstallRoot 'scripts') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'Uninstall-OpenPath.ps1') -Value 'param([switch]$Decommission)'
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'lib\Common.psm1') -Value '# module'
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'lib\internal\Firewall.Teardown.ps1') -Value '# leaf'
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'scripts\Invoke-OpenPathDecommission.ps1') -Value '# runner'
        }

        It "returns uninstaller-too-old and sends no ack when Uninstall-OpenPath.ps1 lacks -Decommission" {
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'Uninstall-OpenPath.ps1') -Value 'param([switch]$Quiet)'
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { $true }
                Mock Invoke-RestMethod {}
                Mock Register-ScheduledTask {}

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'uninstaller-too-old'
                Should -Invoke Invoke-RestMethod -Times 0 -Exactly
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
                Should -Invoke Initialize-OpenPathDecommissionDirectory -Times 0 -Exactly
            }
        }

        It "returns unsafe-directory and writes nothing when a directory cannot be secured" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { $false }
                Mock Invoke-RestMethod {}
                Mock Register-ScheduledTask {}

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'unsafe-directory'
                Should -Invoke Invoke-RestMethod -Times 0 -Exactly
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
                Test-Path -LiteralPath (Join-Path $Root 'request.json') | Should -BeFalse
            }
        }

        It "does not register the task when the started ack <Name>" -ForEach @(
            @{ Name = 'throws'; Status = 0; Expected = 'ack-unreachable' }
            @{ Name = 'returns 400'; Status = 400; Expected = 'ack-rejected' }
            @{ Name = 'returns 403'; Status = 403; Expected = 'ack-rejected' }
            @{ Name = 'returns 503'; Status = 503; Expected = 'ack-unreachable' }
        ) {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId; Status = $Status; Expected = $Expected } {
                param($Install, $Root, $CommandId, $Status, $Expected)
                $script:Logged = New-Object System.Collections.Generic.List[string]
                $script:AckStatus = $Status
                Mock Write-OpenPathLog { $script:Logged.Add([string]$Message) }
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Register-ScheduledTask {}
                Mock Invoke-RestMethod {
                    $failure = [System.Exception]::new('The server said no for Bearer tok-secret-123')
                    if ($script:AckStatus -gt 0) {
                        $failure | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $script:AckStatus })
                    }
                    throw $failure
                }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be $Expected
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
                Test-Path -LiteralPath (Join-Path $Root 'request.json') | Should -BeFalse
                Test-Path -LiteralPath (Join-Path $Root 'runner\Invoke-OpenPathDecommission.ps1') | Should -BeFalse
                ($script:Logged -join "`n") | Should -Not -Match 'tok-secret-123'
            }
        }

        It "acknowledges started before copying the runner, then registers the task" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                $script:AckSeen = $null
                $script:Registered = 0
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Register-ScheduledTask { $script:Registered++ }
                Mock Invoke-RestMethod {
                    $script:AckSeen = [pscustomobject]@{
                        Uri = $Uri
                        Method = [string]$Method
                        Authorization = $Headers.Authorization
                        Body = $Body | ConvertFrom-Json
                        RequestJsonPresent = (Test-Path -LiteralPath (Join-Path $Root 'request.json'))
                        RunnerCopied = (Test-Path -LiteralPath (Join-Path $Root 'runner\Invoke-OpenPathDecommission.ps1'))
                    }
                    [pscustomobject]@{ success = $true }
                }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test/'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'

                $script:AckSeen.Uri | Should -Be 'https://api.example.test/api/machines/decommission/ack'
                $script:AckSeen.Method | Should -Be 'Post'
                $script:AckSeen.Authorization | Should -Be 'Bearer tok-secret-123'
                $script:AckSeen.Body.commandId | Should -Be $CommandId
                $script:AckSeen.Body.phase | Should -Be 'started'
                $script:AckSeen.RequestJsonPresent | Should -BeTrue
                $script:AckSeen.RunnerCopied | Should -BeFalse
                # A stalled connection would hang the update cycle while it holds the cycle lock.
                Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $TimeoutSec -gt 0 -and $TimeoutSec -le 30 }
                $script:Registered | Should -Be 1

                $request = Get-Content -LiteralPath (Join-Path $Root 'request.json') -Raw | ConvertFrom-Json
                $request.apiUrl | Should -Be 'https://api.example.test'
                $request.machineToken | Should -Be 'tok-secret-123'
                $request.commandId | Should -Be $CommandId

                # The runner dir carries everything the runner and the uninstaller dot-source.
                foreach ($relative in @('Uninstall-OpenPath.ps1', 'Invoke-OpenPathDecommission.ps1', 'lib\Common.psm1', 'lib\internal\Firewall.Teardown.ps1')) {
                    Test-Path -LiteralPath (Join-Path (Join-Path $Root 'runner') $relative) | Should -BeTrue -Because $relative
                }
            }
        }

        It "registers \OpenPathDecommission as S-1-5-18 with a startup trigger and hourly repetition" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                $script:Task = $null
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock New-ScheduledTaskAction { [pscustomobject]@{ Execute = $Execute; Argument = $Argument; WorkingDirectory = $WorkingDirectory } }
                Mock New-ScheduledTaskTrigger {
                    [pscustomobject]@{ Kind = $(if ($AtStartup) { 'Startup' } else { 'Once' }); At = $At; RepetitionInterval = $RepetitionInterval }
                }
                Mock New-ScheduledTaskPrincipal { [pscustomobject]@{ UserId = $UserId; LogonType = $LogonType; RunLevel = $RunLevel } }
                Mock New-ScheduledTaskSettingsSet { [pscustomobject]@{ MultipleInstances = $MultipleInstances } }
                Mock Register-ScheduledTask {
                    $script:Task = [pscustomobject]@{ TaskName = $TaskName; TaskPath = $TaskPath; Action = $Action; Triggers = @($Trigger); Principal = $Principal; Settings = $Settings }
                }

                $before = [DateTime]::Now
                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'

                $script:Task.TaskName | Should -Be 'OpenPathDecommission'
                $script:Task.TaskPath | Should -Be '\'
                $script:Task.Principal.UserId | Should -Be 'S-1-5-18'
                $script:Task.Principal.RunLevel | Should -Be 'Highest'
                $script:Task.Settings.MultipleInstances | Should -Be 'IgnoreNew'
                $script:Task.Action.Execute | Should -Be 'powershell.exe'
                $script:Task.Action.Argument | Should -Be ('-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path (Join-Path $Root 'runner') 'Invoke-OpenPathDecommission.ps1'))
                $script:Task.Action.WorkingDirectory | Should -Be $Root

                @($script:Task.Triggers | Where-Object { $_.Kind -eq 'Startup' }).Count | Should -Be 1
                $once = @($script:Task.Triggers | Where-Object { $_.Kind -eq 'Once' })
                $once.Count | Should -Be 1
                $once[0].RepetitionInterval | Should -Be ([TimeSpan]::FromHours(1))
                ($once[0].At - $before).TotalSeconds | Should -BeGreaterThan 50
                ($once[0].At - $before).TotalSeconds | Should -BeLessThan 120
            }
        }

        It "does not restage an exhausted final command" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                New-Item -ItemType Directory -Path $Root -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $Root 'finished-command') -Value $CommandId -Encoding ASCII
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock Register-ScheduledTask {}
                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'already-finished'
                Should -Invoke Invoke-RestMethod -Times 0 -Exactly
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
                Test-Path -LiteralPath (Join-Path $Root 'request.json') | Should -BeFalse
            }
        }

        It "ignores an empty finished-command marker without throwing" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                New-Item -ItemType Directory -Path $Root -Force | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $Root 'finished-command'), '')
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock Register-ScheduledTask {}
                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
            }
        }

        It "second call with the same commandId returns already-scheduled and registers nothing" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                $script:TaskExists = $false
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock Register-ScheduledTask { $script:TaskExists = $true }
                Mock Get-ScheduledTask { if ($script:TaskExists) { [pscustomobject]@{ TaskName = 'OpenPathDecommission' } } }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'already-scheduled'

                Should -Invoke Register-ScheduledTask -Times 1 -Exactly
                Should -Invoke Invoke-RestMethod -Times 1 -Exactly
            }
        }

        It "reports in-progress while the runner task is running an attempt" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                $script:TaskState = 'Ready'
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock Register-ScheduledTask {}
                Mock Get-ScheduledTask { [pscustomobject]@{ TaskName = 'OpenPathDecommission'; State = $script:TaskState } }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                New-Item -ItemType Directory -Path $Root -Force | Out-Null
                Set-Content -LiteralPath (Join-Path $Root 'request.json') -Value (@{ commandId = $CommandId } | ConvertTo-Json) -Encoding ASCII
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'already-scheduled'
                $script:TaskState = 'Running'
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'in-progress'
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
            }
        }

        It "the update cycle runs fully for an already-scheduled runner and yields to a fresh or running one" {
            InModuleScope Update.Runtime -Parameters @{ Base = $TestDrive } {
                param($Base)
                $cycleRoot = Join-Path $Base ('cycle-' + [guid]::NewGuid().ToString('N'))
                $internal = Join-Path (Join-Path $cycleRoot 'lib') 'internal'
                New-Item -ItemType Directory -Path $internal -Force | Out-Null
                foreach ($leaf in @('Update.Script.Config.ps1', 'Update.Script.Apply.ps1', 'Update.Script.Rollback.ps1')) {
                    Set-Content -LiteralPath (Join-Path $internal $leaf) -Value '' -Encoding ASCII
                }
                foreach ($name in @('Handle-OpenPathWhitelistApply', 'Handle-OpenPathDownloadFailure', 'Handle-OpenPathNotModified', 'Handle-OpenPathDisabledWhitelist',
                        'Get-OpenPathWhitelistDownloadResult', 'Backup-OpenPathWhitelistState', 'Get-OpenPathUpdatePolicySettings', 'Invoke-OpenPathUpdateRollback',
                        'Send-OpenPathUpdateFailureHealth', 'Write-UpdateCatchLog', 'Write-OpenPathUpdatePortalActiveState', 'Invoke-OpenPathStartupLocalReconcile',
                        'Invoke-OpenPathNativeHostPostCycleEnsure', 'Invoke-OpenPathDnsEnginePostCycleEnsure', 'Sync-OpenPathMachineClientConfig',
                        'Get-OpenPathConfig', 'Initialize-OpenPathUpdateRuntimeSession')) {
                    if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                        Set-Item -Path "function:script:$name" -Value { param() }
                    }
                }
                if (-not (Get-Command -Name Get-OpenPathStaleFailsafeStatePath -ErrorAction SilentlyContinue)) {
                    Set-Item -Path 'function:script:Get-OpenPathStaleFailsafeStatePath' -Value {
                        param($OpenPathRoot)
                        Join-Path $OpenPathRoot 'data\stale-failsafe-state.json'
                    }
                }
                Mock Write-OpenPathLog {}
                Mock Initialize-OpenPathUpdateRuntimeSession {}
                Mock Get-OpenPathConfig { [pscustomobject]@{ apiUrl = 'https://api.example.test' } }
                Mock Sync-OpenPathMachineClientConfig { [pscustomobject]@{ Config = [pscustomobject]@{ apiUrl = 'https://api.example.test' }; DecommissionCommandId = '3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b' } }
                Mock Write-OpenPathUpdatePortalActiveState { [pscustomobject]@{ HealthAction = '' } }
                Mock Get-OpenPathUpdatePolicySettings { [pscustomobject]@{ EnableCheckpointRollback = $false; MaxCheckpoints = 1; StaleWhitelistMaxAgeHours = 24; EnableStaleFailsafe = $false; StaleFailsafeMinConsecutiveFailures = 3 } }
                Mock Invoke-OpenPathStartupLocalReconcile { 'ProtectedModeRestored' }
                Mock Backup-OpenPathWhitelistState {}
                Mock Get-OpenPathWhitelistDownloadResult { [pscustomobject]@{ DownloadFailed = $false; Whitelist = [pscustomobject]@{ IsDisabled = $false } } }
                Mock Handle-OpenPathWhitelistApply { $true }
                Mock Invoke-OpenPathNativeHostPostCycleEnsure {}
                Mock Invoke-OpenPathDnsEnginePostCycleEnsure {}

                # Runs counts the full cycles so far (Should -Invoke counts across the whole It).
                foreach ($case in @(
                        @{ Outcome = 'in-progress'; Runs = 0 },
                        @{ Outcome = 'scheduled'; Runs = 0 },
                        @{ Outcome = 'already-scheduled'; Runs = 1 })) {
                    $script:DirectiveOutcome = $case.Outcome
                    Mock Invoke-OpenPathDecommissionRequest { $script:DirectiveOutcome }

                    $exit = Invoke-OpenPathUpdateCycle -OpenPathRoot $cycleRoot -UpdateMutexName ('Local\OpenPathTestCycle-' + [guid]::NewGuid().ToString('N')) -LockWaitTimeoutSeconds 0

                    $exit | Should -Be 0 -Because $case.Outcome
                    Should -Invoke Get-OpenPathWhitelistDownloadResult -Times $case.Runs -Exactly -Because $case.Outcome
                    Should -Invoke Handle-OpenPathWhitelistApply -Times $case.Runs -Exactly -Because $case.Outcome
                    Should -Invoke Invoke-OpenPathStartupLocalReconcile -Times $case.Runs -Exactly -Because $case.Outcome
                    Should -Invoke Invoke-OpenPathDnsEnginePostCycleEnsure -Times $case.Runs -Exactly -Because $case.Outcome
                }
            }
        }

        It "re-stages when request.json holds the same commandId but the task is gone" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock Register-ScheduledTask {}
                Mock Get-ScheduledTask { $null }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
                Should -Invoke Register-ScheduledTask -Times 2 -Exactly
            }
        }

        It "removes request.json and rethrows when the task cannot be registered after the ack" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }
                Mock Register-ScheduledTask { throw 'task scheduler unavailable' }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                { Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install } | Should -Throw '*task scheduler unavailable*'
                Test-Path -LiteralPath (Join-Path $Root 'request.json') | Should -BeFalse
            }
        }
    }

    Context "Hardening of the staging files" {
        BeforeEach {
            $script:Sandbox = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
            $script:InstallRoot = Join-Path $script:Sandbox 'OpenPath'
            $script:DecommissionRoot = Join-Path $script:Sandbox 'OpenPath-Decommission'
            New-Item -ItemType Directory -Path (Join-Path $script:InstallRoot 'lib\internal') -Force | Out-Null
            New-Item -ItemType Directory -Path (Join-Path $script:InstallRoot 'scripts') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'Uninstall-OpenPath.ps1') -Value 'param([switch]$Decommission)'
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'lib\Common.psm1') -Value '# module'
            Set-Content -LiteralPath (Join-Path $script:InstallRoot 'scripts\Invoke-OpenPathDecommission.ps1') -Value '# runner'
        }

        It "does not count a 200 that is not a JSON success (<Name>) as the started ack" -ForEach @(
            @{ Name = 'captive-portal HTML'; Reply = '<html><body>Log in to Wi-Fi</body></html>' }
            @{ Name = 'empty body'; Reply = $null }
            @{ Name = 'success=false'; Reply = [pscustomobject]@{ success = $false } }
            @{ Name = 'object without success'; Reply = [pscustomobject]@{ ok = $true } }
        ) {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId; Reply = $Reply } {
                param($Install, $Root, $CommandId, $Reply)
                $script:AckReply = $Reply
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Register-ScheduledTask {}
                Mock Invoke-RestMethod { $script:AckReply }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -BeIn @('ack-unreachable', 'ack-rejected')
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
                Test-Path -LiteralPath (Join-Path $Root 'request.json') | Should -BeFalse
                Test-Path -LiteralPath (Join-Path $Root 'runner\Invoke-OpenPathDecommission.ps1') | Should -BeFalse
            }
        }

        It "sends the started ack without following redirects" {
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Register-ScheduledTask {}
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
                Should -Invoke Invoke-RestMethod -Times 1 -Exactly -ParameterFilter { $MaximumRedirection -eq 0 }
            }
        }

        It "replaces a pre-planted request.json.tmp instead of writing the token into it" {
            New-Item -ItemType Directory -Path $script:DecommissionRoot -Force | Out-Null
            $planted = Join-Path $script:DecommissionRoot 'request.json.tmp'
            Set-Content -LiteralPath $planted -Value 'student-owned'
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Register-ScheduledTask {}
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
                Test-Path -LiteralPath (Join-Path $Root 'request.json.tmp') | Should -BeFalse
                (Get-Content -LiteralPath (Join-Path $Root 'request.json') -Raw) | Should -Match 'tok-secret-123'
            }
        }

        It "never writes the token into a request.json.tmp it cannot replace" {
            New-Item -ItemType Directory -Path $script:DecommissionRoot -Force | Out-Null
            $planted = Join-Path $script:DecommissionRoot 'request.json.tmp'
            Set-Content -LiteralPath $planted -Value 'student-owned'
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Remove-OpenPathDecommissionPath {}
                Mock Register-ScheduledTask {}
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                { Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install } | Should -Throw
                Should -Invoke Invoke-RestMethod -Times 0 -Exactly
                Should -Invoke Register-ScheduledTask -Times 0 -Exactly
                (Get-Content -LiteralPath (Join-Path $Root 'request.json.tmp') -Raw) | Should -Not -Match 'tok-secret-123'
            }
        }

        It "Write-OpenPathDecommissionNewFile refuses to write into an existing file" {
            $existing = Join-Path $TestDrive 'existing.json'
            Set-Content -LiteralPath $existing -Value 'original'
            InModuleScope Update.Runtime -Parameters @{ Path = $existing } {
                param($Path)
                { Write-OpenPathDecommissionNewFile -Path $Path -Text 'secret' } | Should -Throw
            }
            (Get-Content -LiteralPath $existing -Raw).Trim() | Should -Be 'original'
        }

        It "empties the runner directory before copying the new runner" {
            $runnerDir = Join-Path $script:DecommissionRoot 'runner'
            New-Item -ItemType Directory -Path (Join-Path $runnerDir 'lib') -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $runnerDir 'evil.ps1') -Value 'planted'
            Set-Content -LiteralPath (Join-Path $runnerDir 'lib\stale.psm1') -Value 'planted'
            InModuleScope Update.Runtime -Parameters @{ Install = $script:InstallRoot; Root = $script:DecommissionRoot; CommandId = $script:CommandId } {
                param($Install, $Root, $CommandId)
                Mock Write-OpenPathLog {}
                Mock Get-OpenPathDecommissionRoot { $Root }
                Mock Initialize-OpenPathDecommissionDirectory { New-Item -ItemType Directory -Path $Path -Force | Out-Null; $true }
                Mock Register-ScheduledTask {}
                Mock Invoke-RestMethod { [pscustomobject]@{ success = $true } }

                $config = [pscustomobject]@{ apiUrl = 'https://api.example.test'; whitelistUrl = 'https://api.example.test/w/tok-secret-123/whitelist.txt' }
                Invoke-OpenPathDecommissionRequest -Config $config -CommandId $CommandId -OpenPathRoot $Install | Should -Be 'scheduled'
                Test-Path -LiteralPath (Join-Path $Root 'runner\evil.ps1') | Should -BeFalse
                Test-Path -LiteralPath (Join-Path $Root 'runner\lib\stale.psm1') | Should -BeFalse
                Test-Path -LiteralPath (Join-Path $Root 'runner\lib\Common.psm1') | Should -BeTrue
            }
        }

        It "stages under Program Files, where standard users cannot create folders" {
            $original = $env:ProgramFiles
            $originalW6432 = $env:ProgramW6432
            try {
                $env:ProgramW6432 = $null
                $env:ProgramFiles = Join-Path $TestDrive 'Program Files'
                InModuleScope Update.Runtime -Parameters @{ Expected = (Join-Path (Join-Path $TestDrive 'Program Files') 'OpenPath-Decommission') } {
                    param($Expected)
                    Get-OpenPathDecommissionRoot | Should -Be $Expected
                }
            }
            finally { $env:ProgramFiles = $original; $env:ProgramW6432 = $originalW6432 }

            # The runner finds its root next to its own directory, never through ProgramData.
            $runnerText = Get-Content -LiteralPath $script:RunnerPath -Raw
            $runnerText | Should -Match ([regex]::Escape('Split-Path -Parent $PSScriptRoot'))
            $runnerText | Should -Not -Match 'CommonApplicationData'
        }

        It "prefers the native Program Files (ProgramW6432) so a 32-bit host stages where the 64-bit runner looks" {
            $original = $env:ProgramFiles
            $originalW6432 = $env:ProgramW6432
            try {
                $env:ProgramFiles = Join-Path $TestDrive 'Program Files (x86)'
                $env:ProgramW6432 = Join-Path $TestDrive 'Program Files'
                InModuleScope Update.Runtime -Parameters @{ Expected = (Join-Path (Join-Path $TestDrive 'Program Files') 'OpenPath-Decommission') } {
                    param($Expected)
                    Get-OpenPathDecommissionRoot | Should -Be $Expected
                }
            }
            finally { $env:ProgramFiles = $original; $env:ProgramW6432 = $originalW6432 }
        }
    }

    Context "Sync-OpenPathMachineClientConfig directive handling" {
        BeforeAll {
            $script:SyncConfigJson = '{"apiUrl":"https://api.example.test","whitelistUrl":"https://api.example.test/w/tok-secret-123/whitelist.txt","captivePortalDomains":[]}'
        }

        It "returns the unchanged config and no directive on <Status>" -ForEach @(
            @{ Status = 401 }
            @{ Status = 403 }
        ) {
            InModuleScope Update.Runtime -Parameters @{ Json = $script:SyncConfigJson; Status = $Status } {
                param($Json, $Status)
                $script:FailStatus = $Status
                Mock Write-OpenPathLog {}
                Mock Set-OpenPathConfig {}
                Mock Invoke-RestMethod {
                    $failure = [System.Exception]::new("HTTP $($script:FailStatus)")
                    $failure | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = $script:FailStatus })
                    throw $failure
                }
                $config = $Json | ConvertFrom-Json
                $result = Sync-OpenPathMachineClientConfig -Config $config
                [object]::ReferenceEquals($result.Config, $config) | Should -BeTrue
                $result.DecommissionCommandId | Should -BeNullOrEmpty
                Should -Invoke Set-OpenPathConfig -Times 0 -Exactly
            }
        }

        It "returns no directive for a captive-portal HTML page and for success=false" {
            InModuleScope Update.Runtime -Parameters @{ Json = $script:SyncConfigJson } {
                param($Json)
                Mock Write-OpenPathLog {}
                Mock Set-OpenPathConfig {}
                $script:Reply = '<html>Please log in</html>'
                Mock Invoke-RestMethod { $script:Reply }
                (Sync-OpenPathMachineClientConfig -Config ($Json | ConvertFrom-Json)).DecommissionCommandId | Should -BeNullOrEmpty

                $script:Reply = '{"success":false,"decommission":{"commandId":"3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b"}}' | ConvertFrom-Json
                (Sync-OpenPathMachineClientConfig -Config ($Json | ConvertFrom-Json)).DecommissionCommandId | Should -BeNullOrEmpty
            }
        }

        It "returns the directive commandId alongside the config on a positive response" {
            InModuleScope Update.Runtime -Parameters @{ Json = $script:SyncConfigJson } {
                param($Json)
                Mock Write-OpenPathLog {}
                Mock Set-OpenPathConfig {}
                Mock Invoke-RestMethod {
                    '{"success":true,"captivePortalDomains":["portal.example.test"],"decommission":{"commandId":"3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b"}}' | ConvertFrom-Json
                }
                $result = Sync-OpenPathMachineClientConfig -Config ($Json | ConvertFrom-Json)
                $result.DecommissionCommandId | Should -Be '3f2b8a52-6f1e-4c7d-9a0b-1c2d3e4f5a6b'
                @($result.Config.captivePortalDomains) | Should -Be @('portal.example.test')
            }
        }
    }

    Context "Wiring and delivery lists" {
        It "every -Skip condition reads a variable set at discovery, not in BeforeAll" {
            $source = Get-Content -LiteralPath $PSCommandPath -Raw
            $firstDescribe = $source.IndexOf("`nDescribe ")
            foreach ($match in [regex]::Matches($source, '-Skip:\(?-?n?o?t?\s*\$script:(\w+)')) {
                $name = $match.Groups[1].Value
                $assignment = $source.IndexOf('$script:' + $name + ' =')
                $assignment | Should -BeGreaterThan -1 -Because $name
                $assignment | Should -BeLessThan $firstDescribe -Because "$name must be computed before discovery reaches the tests"
            }
        }

        It "the update cycle stages the request right after the config sync and stops on scheduled" {
            $runtime = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'Update.Runtime.psm1') -Raw
            $cycleStart = $runtime.IndexOf('function Invoke-OpenPathUpdateCycle')
            $cycleEnd = $runtime.IndexOf('function Write-OpenPathUpdatePortalActiveState')
            $cycle = $runtime.Substring($cycleStart, $cycleEnd - $cycleStart)

            $cycle.IndexOf('Sync-OpenPathMachineClientConfig') | Should -BeLessThan $cycle.IndexOf('Invoke-OpenPathDecommissionRequest')
            $cycle.IndexOf('Invoke-OpenPathDecommissionRequest') | Should -BeLessThan $cycle.IndexOf('Invoke-OpenPathStartupLocalReconcile')
            # A runner that is merely registered (for example after a rollback to the protected
            # state) must not stop the cycles; only a fresh or a running attempt does.
            $cycle | Should -Match "-in @\('scheduled', 'in-progress'\)"
        }

        It "the integrity baseline covers the uninstaller, the helper and the runner" {
            $integrity = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'internal') 'Common.Integrity.ps1') -Raw
            $integrity | Should -Match ([regex]::Escape('\Uninstall-OpenPath.ps1'))
            $integrity | Should -Match ([regex]::Escape('\lib\internal\Decommission.ps1'))
            $integrity | Should -Match ([regex]::Escape('\scripts\Invoke-OpenPathDecommission.ps1'))
        }

        It "new installs stage the uninstaller and the whole lib and scripts trees" {
            $staging = Get-Content -LiteralPath (Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') 'lib') 'install') 'Installer.Staging.ps1') -Raw
            $staging | Should -Match "rootScripts = @\([^)]*'Uninstall-OpenPath\.ps1'"
            $staging | Should -Match ([regex]::Escape('lib\internal\*.ps1'))
            $staging | Should -Match ([regex]::Escape('scripts\*.ps1'))
        }
    }
}
