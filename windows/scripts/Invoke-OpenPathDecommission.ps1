# OpenPath - Strict Internet Access Control
# Copyright (C) 2025 OpenPath Authors
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU Affero General Public License for more details.
#
# You should have received a copy of the GNU Affero General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

# PSScriptAnalyzer suppressions:
# - Write-Host is intentional: the runner output is captured by the scheduled task host
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseBOMForUnicodeEncodedFile', '')]

<#
.SYNOPSIS
    Self-retrying runner of a remote machine decommission (uninstall request).
.DESCRIPTION
    Runs from <Program Files>\OpenPath-Decommission\runner\ as the scheduled task
    \OpenPathDecommission (SYSTEM), outside the install root the uninstaller
    deletes. Each run is one attempt: it runs the runner copy of
    Uninstall-OpenPath.ps1 with -Decommission and reports the outcome to the API
    (completed, or failed with the attempt number and whether it was the last).
    An attempt only counts as completed when the uninstaller exited 0 AND the
    install root is gone AND no OpenPath-* scheduled task is left.
    A failure that is not final leaves the request, the attempt counter and the
    task in place so the next trigger retries. Completed and final failures clean
    up: request.json and state.json are deleted, the task is unregistered and the
    runner directory is removed by a one-shot task. decommission.log is kept.

    If the uninstall succeeded but the completed acknowledgement could not be
    delivered (the network may still be coming back), state.json records
    uninstalled=true and the task stays: later firings only resend the completed
    acknowledgement (never the uninstaller) and clean up once it is accepted or
    rejected, or after 5 such firings.

    The uninstaller only retires the agent once the PC's network works without
    OpenPath. When that check fails it puts the protection back and exits 3
    (rolled back): the attempt is reported as failed with the error
    'network-check-failed' and retried like any other failure. Every
    acknowledgement is sent after the uninstaller exited, so the PC is then
    either fully protected with its agent or on its own network DNS without
    OpenPath firewall rules; both can reach the API.

    The agent has already acknowledged 'started' before this script ever runs, so
    it never sends that phase. The machine token is never logged and never put in
    an acknowledgement.

    Exit codes: 0 attempt processed (or another instance running), 3 no
    request.json, 4 request.json unusable, 5 uninstaller script missing.
.PARAMETER DecommissionRoot
    Directory holding request.json, state.json and decommission.log. Defaults to the parent
    of this script's directory: the agent stages the runner in
    <Program Files>\OpenPath-Decommission\runner (standard users cannot create folders there,
    so the directory cannot be pre-created by one). Deriving it from the script location
    keeps the runner and the agent on the same directory whatever the process bitness.
.PARAMETER UninstallerPath
    Uninstaller to run. Defaults to Uninstall-OpenPath.ps1 next to this script.
.PARAMETER AckRetryDelaySeconds
    Wait between the three tries of every acknowledgement.
#>

param(
    [string]$DecommissionRoot = '',
    [string]$UninstallerPath = '',
    [ValidateRange(0, 600)][int]$AckRetryDelaySeconds = 10
)

$ErrorActionPreference = 'Stop'
if (-not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $cleanupAppControlPath = Join-Path (Join-Path (Join-Path $PSScriptRoot 'lib') 'internal') 'Cleanup.AppControl.ps1'
    if (Test-Path -LiteralPath $cleanupAppControlPath -PathType Leaf) {
        . $cleanupAppControlPath
    }
}

$script:MaxAttempts = 5
$script:MaxAckOnlyFirings = 5
$script:AckTries = 3
$script:AckTimeoutSeconds = 30
$script:TaskName = 'OpenPathDecommission'
$script:CleanupTaskName = 'OpenPathDecommissionCleanup'
$script:SystemSid = 'S-1-5-18'
# Uninstall-OpenPath.ps1 -Decommission exit code: network check failed, protection restored.
$script:UninstallerRolledBackExitCode = 3
$script:NetworkCheckFailedError = 'network-check-failed'

if ([string]::IsNullOrWhiteSpace($DecommissionRoot)) {
    $DecommissionRoot = Split-Path -Parent $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($UninstallerPath)) {
    $UninstallerPath = Join-Path $PSScriptRoot 'Uninstall-OpenPath.ps1'
}
$script:RequestPath = Join-Path $DecommissionRoot 'request.json'
$script:StatePath = Join-Path $DecommissionRoot 'state.json'
$script:FinishedPath = Join-Path $DecommissionRoot 'finished-command'
$script:LogPath = Join-Path $DecommissionRoot 'decommission.log'
# Written by the uninstaller on its first freeze: the agent tasks a rollback re-enables.
$script:FrozenTasksPath = Join-Path $DecommissionRoot 'frozen-tasks.json'
$script:MachineToken = ''
$script:CurrentRequest = $null
$script:CurrentAttempt = 0
$script:FailureReported = $false

function Protect-DecommissionText {
    # Removes the machine token from any text that is logged or sent, and bounds its length.
    param([AllowNull()][string]$Text, [int]$MaxLength = 500)

    $value = [string]$Text
    if (-not [string]::IsNullOrEmpty($script:MachineToken)) {
        $value = $value.Replace($script:MachineToken, '[redacted]')
    }
    $value = ($value -replace '(?i)Bearer\s+\S+', 'Bearer [redacted]').Trim()
    if ($value.Length -gt $MaxLength) { $value = $value.Substring(0, $MaxLength) }
    return $value
}

function Write-DecommissionLog {
    param([Parameter(Mandatory = $true)][string]$Message)

    $line = '{0} {1}' -f ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)), (Protect-DecommissionText -Text $Message -MaxLength 4000)
    Write-Host $line
    try {
        if (-not (Test-Path -LiteralPath $DecommissionRoot)) {
            New-Item -ItemType Directory -Path $DecommissionRoot -Force | Out-Null
        }
        Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8 -ErrorAction Stop
    }
    catch {
        # Logging must never stop a decommission attempt.
    }
}

function Read-DecommissionRequest {
    # Returns the parsed request, or $null when it is missing or incomplete.
    if (-not (Test-Path -LiteralPath $script:RequestPath -PathType Leaf)) { return $null }

    try {
        $request = Get-Content -LiteralPath $script:RequestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return [pscustomobject]@{ Valid = $false }
    }

    $apiUrl = ([string]$request.apiUrl).TrimEnd('/')
    $token = [string]$request.machineToken
    $commandId = [string]$request.commandId
    $guidPattern = '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
    $valid = ($apiUrl -match '^https?://[^\s/]+') -and (-not [string]::IsNullOrWhiteSpace($token)) -and ($commandId -match $guidPattern)
    return [pscustomobject]@{ Valid = $valid; ApiUrl = $apiUrl; MachineToken = $token; CommandId = $commandId }
}

function Get-DecommissionState {
    # state.json: {attempt, uninstalled, ackOnlyFirings}. Missing, unreadable or negative
    # values count as 0 / false.
    $result = [pscustomobject]@{ Attempt = 0; Uninstalled = $false; AckOnlyFirings = 0; FinalError = '' }
    if (-not (Test-Path -LiteralPath $script:StatePath -PathType Leaf)) { return $result }
    try {
        $state = Get-Content -LiteralPath $script:StatePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        return $result
    }
    foreach ($field in @(@('attempt', 'Attempt'), @('ackOnlyFirings', 'AckOnlyFirings'))) {
        try {
            $value = [int]$state.($field[0])
            if ($value -gt 0) { $result.($field[1]) = $value }
        }
        catch {
            # A malformed field counts as 0.
        }
    }
    $result.Uninstalled = ($state.uninstalled -eq $true)
    if ($state.PSObject.Properties['finalError']) { $result.FinalError = [string]$state.finalError }
    return $result
}

function Save-DecommissionState {
    param(
        [Parameter(Mandatory = $true)][int]$Attempt,
        [bool]$Uninstalled = $false,
        [int]$AckOnlyFirings = 0,
        [string]$FinalError = ''
    )

    $json = ([pscustomobject]@{ attempt = $Attempt; uninstalled = $Uninstalled; ackOnlyFirings = $AckOnlyFirings; finalError = $FinalError } | ConvertTo-Json -Compress)
    $tempPath = "$($script:StatePath).tmp"
    Set-Content -LiteralPath $tempPath -Value $json -Encoding UTF8 -ErrorAction Stop
    Move-Item -LiteralPath $tempPath -Destination $script:StatePath -Force -ErrorAction Stop
}

function Get-DecommissionHttpStatus {
    param([Parameter(Mandatory = $true)]$ErrorRecord)

    try {
        $response = $ErrorRecord.Exception.Response
        if ($null -ne $response) { return [int]$response.StatusCode }
    }
    catch {
        # No usable response object: treat as a transport failure.
    }
    return 0
}

function Test-DecommissionStaleResponse {
    param([Parameter(Mandatory = $true)]$ErrorRecord)
    try {
        $body = [string]$ErrorRecord.ErrorDetails.Message
        if (-not $body -and $ErrorRecord.Exception.Response -is [System.Net.HttpWebResponse]) {
            $reader = [System.IO.StreamReader]::new($ErrorRecord.Exception.Response.GetResponseStream())
            try { $body = $reader.ReadToEnd() } finally { $reader.Dispose() }
        }
        $parsed = $body | ConvertFrom-Json -ErrorAction Stop
        return ($parsed.success -eq $false -and $parsed.error -ceq 'Decommission command is no longer current')
    }
    catch { return $false }
}

function Send-DecommissionAck {
    # Posts one acknowledgement with 3 tries and a wait between them (the network may still be
    # coming back). Redirects are never followed and only a JSON object with success=true
    # counts (a captive portal answering 200 HTML does not). Returns 'accepted', 'rejected'
    # (the server answered 400/401/403/404: stale, invalid, unauthorised or gone, so retrying
    # cannot help) or 'unreachable'.
    param(
        [Parameter(Mandatory = $true)]$Request,
        [Parameter(Mandatory = $true)][hashtable]$Body
    )

    $uri = "$($Request.ApiUrl)/api/machines/decommission/ack"
    $headers = @{ Authorization = "Bearer $($Request.MachineToken)" }
    $payload = $Body | ConvertTo-Json -Compress

    for ($try = 1; $try -le $script:AckTries; $try++) {
        try {
            $response = Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -Body $payload -ContentType 'application/json' -TimeoutSec $script:AckTimeoutSeconds -MaximumRedirection 0 -ErrorAction Stop
            if ($null -ne $response -and $response -isnot [string] -and $response.PSObject.Properties['success'] -and $response.success -eq $true) {
                return 'accepted'
            }
            Write-DecommissionLog "Ack '$($Body.phase)' try $try/$($script:AckTries) got a response that is not a JSON object with success=true."
        }
        catch {
            $status = Get-DecommissionHttpStatus -ErrorRecord $_
            Write-DecommissionLog "Ack '$($Body.phase)' try $try/$($script:AckTries) failed (HTTP $status): $($_.Exception.Message)"
            if ($status -eq 400 -and (Test-DecommissionStaleResponse -ErrorRecord $_)) { return 'stale' }
            if ($status -in @(400, 401, 403, 404)) { return 'rejected' }
        }
        if ($try -lt $script:AckTries -and $AckRetryDelaySeconds -gt 0) {
            Start-Sleep -Seconds $AckRetryDelaySeconds
        }
    }
    return 'unreachable'
}

function Get-DecommissionFirstError {
    # The first failure the uninstaller reported (the line after its INCOMPLETE banner on
    # stdout), else the first stderr lines (an uncaught terminating error), else the last
    # non-empty stdout line.
    param([string[]]$StdoutLines = @(), [string[]]$StderrLines = @())

    $clean = @($StdoutLines | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    $banner = [array]::IndexOf([string[]]$clean, 'UNINSTALL INCOMPLETE:')
    if ($banner -ge 0 -and ($banner + 1) -lt $clean.Count) { return $clean[$banner + 1] }
    $errors = @($StderrLines | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    # Windows PowerShell and pwsh format an uncaught error over several lines (type, message,
    # position): keep the first few so the message itself is included.
    if ($errors.Count -gt 0) { return (@($errors | Select-Object -First 4) -join ' | ') }
    if ($clean.Count -gt 0) { return $clean[$clean.Count - 1] }
    return ''
}

function ConvertFrom-DecommissionCaptureBytes {
    # The child shell writes redirected output in its console code page: UTF-8 when the parent
    # set it, the OEM code page (437, 850) under the SYSTEM scheduled task. Bytes that are valid
    # UTF-8 stay UTF-8; anything else is read with the console code page the child inherited.
    param([byte[]]$Bytes, [System.Text.Encoding]$FallbackEncoding)

    if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return '' }
    $offset = 0
    if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) { $offset = 3 }
    try {
        return (New-Object System.Text.UTF8Encoding($false, $true)).GetString($Bytes, $offset, $Bytes.Length - $offset)
    }
    catch [System.Text.DecoderFallbackException] { }
    if ($null -eq $FallbackEncoding) {
        try { $FallbackEncoding = [Console]::OutputEncoding } catch { $FallbackEncoding = $null }
        if ($null -eq $FallbackEncoding) { $FallbackEncoding = [System.Text.Encoding]::Default }
    }
    return $FallbackEncoding.GetString($Bytes, $offset, $Bytes.Length - $offset)
}

function Read-DecommissionCapture {
    param([string]$Path, [System.Text.Encoding]$FallbackEncoding)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try { $bytes = [System.IO.File]::ReadAllBytes($Path) }
    catch { return @() }
    $text = ConvertFrom-DecommissionCaptureBytes -Bytes $bytes -FallbackEncoding $FallbackEncoding
    if ([string]::IsNullOrEmpty($text)) { return @() }
    $lines = @($text -split "\r?\n")
    if ($lines.Count -gt 0 -and $lines[-1] -eq '') { $lines = @($lines[0..($lines.Count - 2)]) }
    return @($lines | ForEach-Object { [string]$_ })
}

function Invoke-DecommissionUninstaller {
    # Runs the uninstaller in a child shell so its `exit` and any terminating error cannot end
    # this script. stdout and stderr go to temp files and the exit code comes from the process
    # object: redirecting a native command's stderr into the pipeline under
    # $ErrorActionPreference = 'Stop' turns its first stderr line into a terminating error on
    # Windows PowerShell 5.1.
    $shellPath = (Get-Process -Id $PID).Path
    $stdoutPath = Join-Path $DecommissionRoot 'uninstaller.stdout.tmp'
    $stderrPath = Join-Path $DecommissionRoot 'uninstaller.stderr.tmp'
    Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -Decommission' -f $UninstallerPath
    $exitCode = -1
    try {
        $process = Start-Process -FilePath $shellPath -ArgumentList $arguments -PassThru -NoNewWindow -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -ErrorAction Stop
        # Windows PowerShell 5.1: the process object only keeps its exit code when its handle
        # was opened before the process ended; touch it right away, then wait.
        if ($null -ne $process) {
            $null = $process.Handle
            $process.WaitForExit()
            # An exit code that still cannot be read is a failure, never a success ([int]$null is 0).
            if ($null -ne $process.ExitCode) { $exitCode = [int]$process.ExitCode }
        }
    }
    finally {
        $stdout = @(Read-DecommissionCapture -Path $stdoutPath)
        $stderr = @(Read-DecommissionCapture -Path $stderrPath)
        Remove-Item -LiteralPath $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue
    }
    return [pscustomobject]@{ ExitCode = $exitCode; Stdout = $stdout; Stderr = $stderr }
}

function Register-DecommissionRunnerCleanup {
    # The runner directory holds this very script, so it cannot delete itself. A one-shot SYSTEM
    # task removes it a little later (StartWhenAvailable: it still runs after a power-off) and
    # then unregisters itself.
    $runnerPath = $PSScriptRoot
    $quoted = $runnerPath.Replace("'", "''")
    $command = @"
`$path = '$quoted'
for (`$i = 0; `$i -lt 20 -and (Test-Path -LiteralPath `$path); `$i++) {
    Remove-Item -LiteralPath `$path -Recurse -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath `$path) { Start-Sleep -Seconds 15 }
}
Unregister-ScheduledTask -TaskName '$($script:CleanupTaskName)' -Confirm:`$false -ErrorAction SilentlyContinue
"@
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($command))
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded"
    $trigger = New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.AddMinutes(2))
    $principal = New-ScheduledTaskPrincipal -UserId $script:SystemSid -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $script:CleanupTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

function Complete-DecommissionCleanup {
    # Final cleanup after a completed or final-failure attempt. decommission.log stays.
    foreach ($path in @($script:RequestPath, $script:StatePath, "$($script:StatePath).tmp", $script:FrozenTasksPath)) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    try {
        Unregister-ScheduledTask -TaskName $script:TaskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
    }
    catch {
        Write-DecommissionLog "Could not unregister task $($script:TaskName): $($_.Exception.Message)"
    }
    try {
        Register-DecommissionRunnerCleanup
    }
    catch {
        Write-DecommissionLog "Could not schedule the runner directory removal: $($_.Exception.Message)"
    }
}

function Send-DecommissionFailure {
    # Reports a failed attempt (final from the 5th on) and cleans up after a final one. Runs at
    # most once per attempt, so an unexpected exception after the counter was persisted still
    # ends in a failed ack instead of a silent retry loop.
    param([Parameter(Mandatory = $true)][string]$Detail)

    if ($script:FailureReported -or $null -eq $script:CurrentRequest) { return }
    $script:FailureReported = $true
    $attempt = $script:CurrentAttempt
    $final = ($attempt -ge $script:MaxAttempts)
    $errorText = Protect-DecommissionText -Text $Detail -MaxLength 500
    if ($final) {
        Save-DecommissionState -Attempt $attempt -FinalError $errorText
        Send-DecommissionFinalFailure -Request $script:CurrentRequest -Attempt $attempt -ErrorText $errorText
        return
    }
    $ack = Send-DecommissionAck -Request $script:CurrentRequest -Body @{
        commandId = $script:CurrentRequest.CommandId
        phase = 'failed'
        attempt = $attempt
        final = $final
        error = $errorText
    }
    Write-DecommissionLog "Failed acknowledgement (attempt $attempt, final=$final): $ack."
}

function Send-DecommissionFinalFailure {
    param($Request, [int]$Attempt, [string]$ErrorText, [int]$AckOnlyFirings = 0)
    $ack = Send-DecommissionAck -Request $Request -Body @{
        commandId = $Request.CommandId; phase = 'failed'; attempt = $Attempt; final = $true; error = $ErrorText
    }
    Write-DecommissionLog "Final failure acknowledgement: $ack."
    if ($ack -in @('accepted', 'stale')) {
        Complete-DecommissionCleanup
    }
    elseif ($AckOnlyFirings -ge $script:MaxAckOnlyFirings) {
        # Record before cleanup; if writing fails the pending state remains armed.
        $temporary = Join-Path $DecommissionRoot 'finished-command.tmp'
        Set-Content -LiteralPath $temporary -Value $Request.CommandId -Encoding ASCII -ErrorAction Stop
        Move-Item -LiteralPath $temporary -Destination $script:FinishedPath -Force -ErrorAction Stop
        Complete-DecommissionCleanup
    }
}

function Get-DecommissionInstallRoot {
    # The install root as the uninstaller resolves it: the runner copy of lib\internal carries
    # the same helper the uninstaller dot-sources.
    $helper = Join-Path (Join-Path (Join-Path $PSScriptRoot 'lib') 'internal') 'WindowsRoot.ps1'
    if (Test-Path -LiteralPath $helper -PathType Leaf) {
        . $helper
        return (Resolve-OpenPathWindowsRoot)
    }
    foreach ($candidate in @($env:OPENPATH_WINDOWS_ROOT, $env:OPENPATH_ROOT)) {
        if (-not [string]::IsNullOrWhiteSpace($candidate)) { return ([string]$candidate).TrimEnd('\') }
    }
    return 'C:\OpenPath'
}

function Get-DecommissionPostconditionFailure {
    # '' when OpenPath is really gone (install root absent, no OpenPath-* scheduled task left),
    # else a description of what remains. A check that cannot run is a failure too.
    $installRoot = Get-DecommissionInstallRoot
    if (Test-Path -LiteralPath $installRoot) {
        return "the install root $installRoot still exists"
    }
    try {
        # List every task and filter here: a -TaskName wildcard with no match is an error for
        # some ScheduledTasks module versions, which would look like a failed check.
        $tasks = @(Get-ScheduledTask -ErrorAction Stop | Where-Object { $null -ne $_ -and ([string]$_.TaskName) -like 'OpenPath-*' })
    }
    catch {
        return "could not list scheduled tasks: $($_.Exception.Message)"
    }
    if ($tasks.Count -gt 0) {
        return ('scheduled tasks still registered: {0}' -f ((@($tasks | ForEach-Object { [string]$_.TaskName }) | Sort-Object -Unique) -join ', '))
    }
    if (Get-Command -Name 'Test-OpenPathRestrictedLocalGroupPresent' -ErrorAction SilentlyContinue) {
        try {
            if (Test-OpenPathRestrictedLocalGroupPresent) {
                return 'OpenPath-Restricted group still exists'
            }
        }
        catch {
            return "could not inspect the OpenPath-Restricted group: $($_.Exception.Message)"
        }
    }
    if (Get-Command -Name 'Get-OpenPathManagedAppLockerRuleCount' -ErrorAction SilentlyContinue) {
        try {
            $rules = Get-OpenPathManagedAppLockerRuleCount -WhenCmdletUnavailable ReturnMinusOne
            if ($rules -gt 0) {
                return "$rules OpenPath AppLocker rule(s) still exist in the local policy"
            }
        }
        catch {
            return $_.Exception.Message
        }
    }
    if (Get-Command -Name 'Get-OpenPathManagedMdmAppLockerInstanceCount' -ErrorAction SilentlyContinue) {
        try {
            $instances = Get-OpenPathManagedMdmAppLockerInstanceCount -WhenCmdletUnavailable ReturnMinusOne
            if ($instances -gt 0) {
                return "$instances OpenPath MDM AppLocker instance(s) still exist"
            }
        }
        catch {
            return $_.Exception.Message
        }
    }
    return ''
}

function Send-DecommissionCompleted {
    # Sends the completed acknowledgement. Accepted or rejected (the server will never take it)
    # ends the decommission; an unreachable server keeps the task and request.json and marks
    # the state uninstalled so later firings only retry this acknowledgement, at most
    # MaxAckOnlyFirings times.
    param(
        [Parameter(Mandatory = $true)]$Request,
        [Parameter(Mandatory = $true)][int]$Attempt,
        [int]$AckOnlyFirings = 0
    )

    $ack = Send-DecommissionAck -Request $Request -Body @{ commandId = $Request.CommandId; phase = 'completed' }
    Write-DecommissionLog "Completed acknowledgement: $ack."
    if ($ack -ne 'unreachable' -or $AckOnlyFirings -ge $script:MaxAckOnlyFirings) {
        Complete-DecommissionCleanup
        return
    }
    try {
        Save-DecommissionState -Attempt $Attempt -Uninstalled $true -AckOnlyFirings $AckOnlyFirings
        Write-DecommissionLog 'Completed acknowledgement not delivered; the next firing retries it.'
    }
    catch {
        # Without a persisted state the next firing would run the uninstaller again on a clean
        # machine (and fail): give up on the acknowledgement instead.
        Write-DecommissionLog "Could not record the uninstalled state: $($_.Exception.Message)"
        Complete-DecommissionCleanup
    }
}

function Invoke-OpenPathDecommissionAttempt {
    $request = Read-DecommissionRequest
    if ($null -eq $request) {
        Write-DecommissionLog "No request.json in $DecommissionRoot; nothing to do."
        return 3
    }
    if (-not $request.Valid) {
        Write-DecommissionLog 'request.json is unusable (apiUrl, machineToken or commandId missing or malformed).'
        return 4
    }
    $script:MachineToken = $request.MachineToken
    $state = Get-DecommissionState
    if ($state.FinalError) {
        $ackOnlyFirings = $state.AckOnlyFirings + 1
        Save-DecommissionState -Attempt $state.Attempt -AckOnlyFirings $ackOnlyFirings -FinalError $state.FinalError
        Send-DecommissionFinalFailure -Request $request -Attempt $state.Attempt -ErrorText $state.FinalError -AckOnlyFirings $ackOnlyFirings
        return 0
    }
    if ($state.Uninstalled) {
        # OpenPath is already gone: only the completed acknowledgement is outstanding.
        $ackOnlyFirings = $state.AckOnlyFirings + 1
        Write-DecommissionLog "Uninstall already done; resending the completed acknowledgement (firing $ackOnlyFirings/$($script:MaxAckOnlyFirings))."
        Send-DecommissionCompleted -Request $request -Attempt $state.Attempt -AckOnlyFirings $ackOnlyFirings
        return 0
    }

    if (-not (Test-Path -LiteralPath $UninstallerPath -PathType Leaf)) {
        Write-DecommissionLog "Uninstaller not found at $UninstallerPath."
        return 5
    }

    $attempt = [Math]::Min($state.Attempt + 1, $script:MaxAttempts)
    Save-DecommissionState -Attempt $attempt
    $script:CurrentRequest = $request
    $script:CurrentAttempt = $attempt
    Write-DecommissionLog "Attempt $attempt/$($script:MaxAttempts) for command $($request.CommandId)."

    try {
        $run = Invoke-DecommissionUninstaller
    }
    catch {
        $run = [pscustomobject]@{ ExitCode = -1; Stdout = @(); Stderr = @("Could not run the uninstaller: $($_.Exception.Message)") }
    }
    foreach ($line in @($run.Stdout)) { Write-DecommissionLog "uninstaller: $line" }
    foreach ($line in @($run.Stderr)) { Write-DecommissionLog "uninstaller stderr: $line" }
    Write-DecommissionLog "Uninstaller exited with code $($run.ExitCode)."

    if ($run.ExitCode -eq 0) {
        $remaining = Get-DecommissionPostconditionFailure
        if (-not $remaining) {
            Send-DecommissionCompleted -Request $request -Attempt $attempt
            return 0
        }
        Write-DecommissionLog "Uninstaller exited 0 but OpenPath is not gone: $remaining."
        Send-DecommissionFailure -Detail "Uninstaller exited with code 0 but $remaining"
        return 0
    }

    if ($run.ExitCode -eq $script:UninstallerRolledBackExitCode) {
        # The PC is protected again with its agent alive; the next firing retries.
        Write-DecommissionLog 'The network did not work without OpenPath; the uninstaller restored the protection.'
        Send-DecommissionFailure -Detail $script:NetworkCheckFailedError
        return 0
    }

    $detail = Get-DecommissionFirstError -StdoutLines @($run.Stdout) -StderrLines @($run.Stderr)
    Send-DecommissionFailure -Detail "Uninstaller exited with code $($run.ExitCode): $detail"
    return 0
}

function Test-DecommissionReparsePoint {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not ([System.IO.File]::Exists($Path) -or [System.IO.Directory]::Exists($Path))) {
        return $false
    }
    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $true
        }
    }
    catch { }
    try {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            return $true
        }
        if ($item.PSObject.Properties['LinkTarget'] -and -not [string]::IsNullOrWhiteSpace([string]$item.LinkTarget)) {
            return $true
        }
    }
    catch { }
    return $false
}

function Enter-DecommissionRunnerLock {
    # Exclusive lock file under $DecommissionRoot (outside C:\OpenPath so uninstall
    # can remove the install root without sharing violations).
    param([Parameter(Mandatory = $true)][string]$Root)

    $lockPath = Join-Path $Root 'decommission-runner.lock'
    if (Test-DecommissionReparsePoint -Path $Root) {
        throw [System.UnauthorizedAccessException]::new("Decommission root is a reparse point: $Root")
    }
    if (-not [System.IO.Directory]::Exists($Root)) {
        $null = [System.IO.Directory]::CreateDirectory($Root)
    }
    if (Test-DecommissionReparsePoint -Path $lockPath) {
        throw [System.UnauthorizedAccessException]::new("Decommission runner lock is a reparse point: $lockPath")
    }

    $stream = [System.IO.File]::Open(
        $lockPath,
        [System.IO.FileMode]::OpenOrCreate,
        [System.IO.FileAccess]::ReadWrite,
        [System.IO.FileShare]::None
    )

    $onWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -or [string]$env:OS -eq 'Windows_NT'
    if ($onWindows) {
        try {
            $acl = Get-Acl -LiteralPath $lockPath -ErrorAction Stop
            $acl.SetSecurityDescriptorSddlForm('D:P(A;;FA;;;SY)(A;;FA;;;BA)', [System.Security.AccessControl.AccessControlSections]::Access)
            Set-Acl -LiteralPath $lockPath -AclObject $acl -ErrorAction Stop
        }
        catch {
            try { $stream.Dispose() } catch { }
            throw
        }
    }

    try {
        $stream.SetLength(0)
        $markerBytes = [System.Text.Encoding]::ASCII.GetBytes("held pid=$PID`n")
        $stream.Write($markerBytes, 0, $markerBytes.Length)
        $stream.Flush()
    }
    catch { }
    return $stream
}

function Test-DecommissionSharingViolation {
    param([AllowNull()][object]$Exception)

    $current = $Exception
    while ($null -ne $current) {
        if ($current -is [System.IO.IOException]) {
            $hr = [int]$current.HResult
            if ($hr -in @(-2147024864, -2147024863, 11, 35)) {
                return $true
            }
            if ([string]$current.Message -match '(?i)(being used by another process|sharing violation|lock violation)') {
                return $true
            }
        }
        $current = $current.InnerException
    }
    return $false
}

$runnerLockStream = $null
$ownsLock = $false
try {
    $runnerLockStream = Enter-DecommissionRunnerLock -Root $DecommissionRoot
    $ownsLock = $true
}
catch {
    if (Test-DecommissionSharingViolation -Exception $_.Exception) {
        $ownsLock = $false
    }
    else {
        Write-DecommissionLog "Could not acquire decommission runner lock: $($_.Exception.Message)"
        exit 1
    }
}

if (-not $ownsLock) {
    Write-DecommissionLog 'Another decommission attempt is already running.'
    exit 0
}

$exitCode = 1
try {
    $exitCode = Invoke-OpenPathDecommissionAttempt
}
catch {
    Write-DecommissionLog "Decommission runner failed: $($_.Exception.Message)"
    $exitCode = 1
    # After the attempt counter was persisted, an unexpected failure must still be reported
    # (and cleaned up when final) rather than retried forever without an ack.
    try { Send-DecommissionFailure -Detail "Decommission runner failed: $($_.Exception.Message)" } catch {}
}
finally {
    if ($runnerLockStream) {
        try {
            $runnerLockStream.SetLength(0)
            $runnerLockStream.Flush()
        }
        catch { }
        try { $runnerLockStream.Dispose() } catch { }
    }
}
exit $exitCode
