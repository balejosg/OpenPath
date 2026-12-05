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
    A failure that is not final leaves the request, the attempt counter and the
    task in place so the next trigger retries. Completed and final failures clean
    up: request.json and state.json are deleted, the task is unregistered and the
    runner directory is removed by a one-shot task. decommission.log is kept.

    The agent has already acknowledged 'started' before this script ever runs, so
    it never sends that phase. The machine token is never logged and never put in
    an acknowledgement.

    Exit codes: 0 attempt processed (or another instance running), 3 no
    request.json, 4 request.json unusable, 5 uninstaller script missing.
.PARAMETER DecommissionRoot
    Directory holding request.json, state.json and decommission.log. Defaults to
    <Program Files>\OpenPath-Decommission (standard users cannot create folders there, so the
    directory cannot be pre-created by one).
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

$script:MaxAttempts = 5
$script:AckTries = 3
$script:AckTimeoutSeconds = 30
$script:TaskName = 'OpenPathDecommission'
$script:CleanupTaskName = 'OpenPathDecommissionCleanup'

if ([string]::IsNullOrWhiteSpace($DecommissionRoot)) {
    $DecommissionRoot = Join-Path $env:ProgramFiles 'OpenPath-Decommission'
}
if ([string]::IsNullOrWhiteSpace($UninstallerPath)) {
    $UninstallerPath = Join-Path $PSScriptRoot 'Uninstall-OpenPath.ps1'
}
$script:RequestPath = Join-Path $DecommissionRoot 'request.json'
$script:StatePath = Join-Path $DecommissionRoot 'state.json'
$script:LogPath = Join-Path $DecommissionRoot 'decommission.log'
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

function Get-DecommissionAttempt {
    # Attempts already started by earlier runs; unreadable state counts as none.
    if (-not (Test-Path -LiteralPath $script:StatePath -PathType Leaf)) { return 0 }
    try {
        $state = Get-Content -LiteralPath $script:StatePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        $value = [int]$state.attempt
        if ($value -lt 0) { return 0 }
        return $value
    }
    catch {
        return 0
    }
}

function Save-DecommissionAttempt {
    param([Parameter(Mandatory = $true)][int]$Attempt)

    $json = ([pscustomobject]@{ attempt = $Attempt } | ConvertTo-Json -Compress)
    $tempPath = "$($script:StatePath).tmp"
    Set-Content -LiteralPath $tempPath -Value $json -Encoding ASCII -ErrorAction Stop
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

function Send-DecommissionAck {
    # Posts one acknowledgement with 3 tries and a wait between them (the network may still be
    # coming back). Returns 'accepted', 'rejected' (the server answered 400/401/403: stale,
    # invalid or unauthorised, so retrying cannot help) or 'unreachable'.
    param(
        [Parameter(Mandatory = $true)]$Request,
        [Parameter(Mandatory = $true)][hashtable]$Body
    )

    $uri = "$($Request.ApiUrl)/api/machines/decommission/ack"
    $headers = @{ Authorization = "Bearer $($Request.MachineToken)" }
    $payload = $Body | ConvertTo-Json -Compress

    for ($try = 1; $try -le $script:AckTries; $try++) {
        try {
            Invoke-RestMethod -Uri $uri -Method Post -Headers $headers -Body $payload -ContentType 'application/json' -TimeoutSec $script:AckTimeoutSeconds -ErrorAction Stop | Out-Null
            return 'accepted'
        }
        catch {
            $status = Get-DecommissionHttpStatus -ErrorRecord $_
            Write-DecommissionLog "Ack '$($Body.phase)' try $try/$($script:AckTries) failed (HTTP $status): $($_.Exception.Message)"
            if ($status -in @(400, 401, 403)) { return 'rejected' }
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

function Read-DecommissionCapture {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
    try { return @(Get-Content -LiteralPath $Path -ErrorAction Stop | ForEach-Object { [string]$_ }) }
    catch { return @() }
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
    try {
        $process = Start-Process -FilePath $shellPath -ArgumentList $arguments -Wait -PassThru -NoNewWindow -RedirectStandardOutput $stdoutPath -RedirectStandardError $stderrPath -ErrorAction Stop
        $exitCode = [int]$process.ExitCode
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
    $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
    Register-ScheduledTask -TaskName $script:CleanupTaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null
}

function Complete-DecommissionCleanup {
    # Final cleanup after a completed or final-failure attempt. decommission.log stays.
    foreach ($path in @($script:RequestPath, $script:StatePath, "$($script:StatePath).tmp")) {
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
    $ack = Send-DecommissionAck -Request $script:CurrentRequest -Body @{
        commandId = $script:CurrentRequest.CommandId
        phase = 'failed'
        attempt = $attempt
        final = $final
        error = $errorText
    }
    Write-DecommissionLog "Failed acknowledgement (attempt $attempt, final=$final): $ack."
    if ($final) {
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
    if (-not (Test-Path -LiteralPath $UninstallerPath -PathType Leaf)) {
        Write-DecommissionLog "Uninstaller not found at $UninstallerPath."
        return 5
    }

    $attempt = [Math]::Min((Get-DecommissionAttempt) + 1, $script:MaxAttempts)
    Save-DecommissionAttempt -Attempt $attempt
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
        $ack = Send-DecommissionAck -Request $request -Body @{ commandId = $request.CommandId; phase = 'completed' }
        Write-DecommissionLog "Completed acknowledgement: $ack."
        Complete-DecommissionCleanup
        return 0
    }

    $detail = Get-DecommissionFirstError -StdoutLines @($run.Stdout) -StderrLines @($run.Stderr)
    Send-DecommissionFailure -Detail "Uninstaller exited with code $($run.ExitCode): $detail"
    return 0
}

$runnerMutex = $null
$ownsMutex = $false
try {
    $runnerMutex = [System.Threading.Mutex]::new($false, 'Global\OpenPathDecommissionRunner')
    try { $ownsMutex = $runnerMutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $ownsMutex = $true }
}
catch {
    # No mutex available: run anyway, the task is configured to ignore a second instance.
    $ownsMutex = $true
}

if (-not $ownsMutex) {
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
    if ($runnerMutex) {
        try { if ($ownsMutex) { $runnerMutex.ReleaseMutex() } } catch {}
        try { $runnerMutex.Dispose() } catch {}
    }
}
exit $exitCode
