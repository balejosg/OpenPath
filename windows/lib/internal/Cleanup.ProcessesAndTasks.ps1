# Cleanup processes, services and scheduled tasks: shared, dependency-free leaf that
# stops processes rooted under the OpenPath install directory, removes a DNS engine
# service and removes the agent's scheduled tasks without touching the decommission
# runner tasks. It defines
# every OpenPath helper it calls and never logs; callers choose their error
# policy. Dot-sourced by Installer.Cleanup.ps1 and Uninstall-OpenPath.ps1.

function Get-OpenPathAncestorProcessIds {
    <#
    .SYNOPSIS
        Returns the ids of ProcessId and its ancestors from Win32_Process-shaped rows.
    #>
    param(
        [Parameter(Mandatory = $true)][int]$ProcessId,
        [AllowEmptyCollection()][object[]]$Processes = @()
    )

    $parentById = @{}
    foreach ($process in @($Processes)) {
        if ($null -eq $process) { continue }
        $parentById[[int]$process.ProcessId] = [int]$process.ParentProcessId
    }

    $ancestors = [System.Collections.Generic.List[int]]::new()
    $current = $ProcessId
    while ($current -gt 0 -and -not $ancestors.Contains($current)) {
        $ancestors.Add($current)
        if (-not $parentById.ContainsKey($current)) { break }
        $current = $parentById[$current]
    }
    return [int[]]@($ancestors)
}

function Invoke-OpenPathScDelete {
    # sc.exe delete behind a function so tests can mock the native call, and so its
    # stderr never becomes a terminating error under $ErrorActionPreference = 'Stop'.
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $previousErrorActionPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& sc.exe delete $ServiceName 2>&1) |
            ForEach-Object { ([string]$_).Trim() } |
            Where-Object { $_ }
        return [pscustomobject]@{
            ExitCode = [int]$LASTEXITCODE
            Output = (@($output) -join ' ')
        }
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
}

function Get-OpenPathServiceProcessId {
    # process id of a registered service, 0 when it does not run or cannot be read
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    try {
        $service = @(Get-CimInstance -ClassName Win32_Service -Filter "Name = '$ServiceName'" -ErrorAction Stop |
                Where-Object { [string]$_.Name -eq $ServiceName }) | Select-Object -First 1
        if ($service) { return [int]$service.ProcessId }
    }
    catch {
        Write-Debug "Could not read the process of service ${ServiceName}: $_"
    }
    return 0
}

function Stop-OpenPathServiceBounded {
    <#
    .SYNOPSIS
        Asks a service to stop and waits a bounded time. True when it is stopped or gone.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [int]$TimeoutSeconds = 20
    )

    if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue)) { return $true }
    try {
        # Without -NoWait it waits without limit for a service that stays stopping.
        Stop-Service -Name $ServiceName -Force -NoWait -ErrorAction SilentlyContinue
    }
    catch {
        Write-Debug "Service $ServiceName did not take the stop request: $_"
    }
    for ($poll = 0; ; $poll++) {
        $service = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if (-not $service -or [string]$service.Status -eq 'Stopped') { return $true }
        if ($poll -ge $TimeoutSeconds * 4) { return $false }
        Start-Sleep -Milliseconds 250
    }
}

function Remove-OpenPathWindowsService {
    <#
    .SYNOPSIS
        Removes a service registration and ends its process, without using its binary.
    .DESCRIPTION
        1060 (does not exist) and 1072 (marked for deletion) from sc.exe are success.
        Success also requires the process to be gone.
    .OUTPUTS
        Success, ExitCode (of sc.exe delete) and Detail.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$ServiceName,
        [Parameter(Mandatory = $true)][string]$ProcessName,
        [int]$TimeoutSeconds = 10
    )

    $processId = Get-OpenPathServiceProcessId -ServiceName $ServiceName
    $stopped = Stop-OpenPathServiceBounded -ServiceName $ServiceName -TimeoutSeconds $TimeoutSeconds

    # Deleted before its process is ended: the service manager restarts a killed
    # service, but never one that is marked for deletion.
    $delete = Invoke-OpenPathScDelete -ServiceName $ServiceName
    $deleted = $delete.ExitCode -in @(0, 1060, 1072)

    $processes = @()
    if ($processId -gt 0) {
        $processes = @(Get-Process -Id $processId -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq $ProcessName })
    }
    elseif (-not $stopped) {
        $processes = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
    }
    $alive = @()
    if ($processes.Count -gt 0) {
        $ids = [int[]]@($processes | ForEach-Object { $_.Id })
        if ($stopped) { Wait-Process -Id $ids -Timeout $TimeoutSeconds -ErrorAction SilentlyContinue }
        $alive = @(Get-Process -Id $ids -ErrorAction SilentlyContinue)
        if ($alive.Count -gt 0) {
            Stop-Process -Id $ids -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $ids -Timeout $TimeoutSeconds -ErrorAction SilentlyContinue
            $alive = @(Get-Process -Id $ids -ErrorAction SilentlyContinue)
        }
    }

    $detail = ''
    if (-not $deleted) {
        $detail = "sc.exe delete $ServiceName exited with $($delete.ExitCode): $($delete.Output)"
    }
    elseif ($alive.Count -gt 0) {
        $detail = "the process of $ServiceName is still running (pid $(@($alive | ForEach-Object { $_.Id }) -join ', '))"
    }
    return [pscustomobject]@{
        Success = [bool]($deleted -and $alive.Count -eq 0)
        ExitCode = [int]$delete.ExitCode
        Detail = $detail
    }
}

function Remove-OpenPathAgentService {
    <#
    .SYNOPSIS
        Removes the openpathd service. Success when it is not registered.
    .DESCRIPTION
        Its binary is inside the install root and the service manager restarts it when
        it dies, so the folder is only emptied after this succeeds.
    #>
    if (-not (Get-Command -Name Get-Service -ErrorAction SilentlyContinue) -or
        -not (Get-Service -Name 'OpenPathAgentSvc' -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Success = $true; ExitCode = 1060; Detail = '' }
    }
    return (Remove-OpenPathWindowsService -ServiceName 'OpenPathAgentSvc' -ProcessName 'openpathd')
}

function Stop-OpenPathRootedProcesses {
    <#
    .SYNOPSIS
        Stops every process running from, or launched with, the OpenPath root.
    .DESCRIPTION
        Excludes this process and its whole ancestor chain so a wrapper that
        mentions the install root in its command line is never killed. Leaves the
        process of the registered openpathd service alone. Repeats up to
        MaxRounds so children spawned during a stop are caught too.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [int]$MaxRounds = 3,
        [int]$ExitWaitSeconds = 15,
        [switch]$SkipWait
    )

    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $rounds = 0
    $stillRunning = $false

    for ($round = 0; $round -lt $MaxRounds; $round++) {
        $cimProcesses = @()
        if (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue) {
            $cimProcesses = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
        }
        $excludedIds = @(Get-OpenPathAncestorProcessIds -ProcessId $PID -Processes $cimProcesses)
        # A registered openpathd may be serving DNS and the service manager would
        # restart it: only its removal ends it. Any other openpathd.exe is stopped.
        $agentProcessId = Get-OpenPathServiceProcessId -ServiceName 'OpenPathAgentSvc'
        if ($agentProcessId -gt 0) { $excludedIds += $agentProcessId }
        $processIds = @()

        # Read Path once: it turns null if the process exits between two reads.
        $processIds += @(Get-Process -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.Id -notin $excludedIds -and
                    ([string]$_.Path).StartsWith($OpenPathRoot, [System.StringComparison]::OrdinalIgnoreCase)
                } |
                Select-Object -ExpandProperty Id)

        $processIds += @($cimProcesses |
                Where-Object {
                    $null -ne $_ -and
                    $_.ProcessId -notin $excludedIds -and
                    $_.CommandLine -like "*$OpenPathRoot*"
                } |
                Select-Object -ExpandProperty ProcessId)

        $processIds = @($processIds | Where-Object { $_ } | Select-Object -Unique)
        if ($processIds.Count -eq 0) {
            $stillRunning = $false
            break
        }

        $rounds = $round + 1
        $stillRunning = $true
        foreach ($processId in $processIds) {
            $stoppedIds.Add([int]$processId)
            Stop-Process -Id $processId -Force -ErrorAction SilentlyContinue
        }
        if (-not $SkipWait) {
            # Stop-Process returns once termination is requested; wait for the
            # exit so a stopped watchdog cannot still be finishing a repair.
            Wait-Process -Id $processIds -Timeout $ExitWaitSeconds -ErrorAction SilentlyContinue
        }
    }

    return [PSCustomObject]@{
        StoppedIds = [int[]]@($stoppedIds | Select-Object -Unique)
        Rounds = [int]$rounds
        StillRunning = [bool]$stillRunning
    }
}

function Remove-OpenPathAgentScheduledTasks {
    <#
    .SYNOPSIS
        Stops and unregisters OpenPath agent tasks matching TaskNamePattern.
    .DESCRIPTION
        A safe no-op when Get-ScheduledTask is unavailable. Never touches the
        OpenPathDecommission tasks. With OnUnregisterError Stop the sweep stops
        at the first unregister failure; with Continue it keeps going. Failures
        are collected in Errors; the caller decides whether to throw.
    #>
    param(
        [string]$TaskNamePattern = 'OpenPath-*',
        [ValidateSet('Continue', 'Stop')][string]$OnUnregisterError = 'Continue'
    )

    $stoppedNames = [System.Collections.Generic.List[string]]::new()
    $unregisteredNames = [System.Collections.Generic.List[string]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()

    if (-not (Get-Command -Name Get-ScheduledTask -ErrorAction SilentlyContinue)) {
        return [PSCustomObject]@{
            StoppedNames = [string[]]@()
            UnregisteredNames = [string[]]@()
            Errors = [string[]]@()
        }
    }

    $tasks = @(Get-ScheduledTask -TaskName $TaskNamePattern -ErrorAction SilentlyContinue)
    # OpenPath-AppGrace is the SYSTEM-only on-demand grace task. Include it
    # explicitly so cleanup never misses it even if a custom pattern is used.
    if ($TaskNamePattern -like 'OpenPath-*') {
        $tasks += @(Get-ScheduledTask -TaskName 'OpenPath-AppGrace' -ErrorAction SilentlyContinue)
    }
    $seenTaskKeys = @{}
    $uniqueTasks = [System.Collections.Generic.List[object]]::new()
    foreach ($task in $tasks) {
        if ($null -eq $task) { continue }
        $taskKey = [string]$task.TaskPath + '|' + [string]$task.TaskName
        if ($seenTaskKeys.ContainsKey($taskKey)) { continue }
        $seenTaskKeys[$taskKey] = $true
        $uniqueTasks.Add($task)
    }
    foreach ($task in $uniqueTasks) {
        if ($null -eq $task) { continue }
        $taskName = [string]$task.TaskName
        if (-not $taskName -or $taskName -notlike $TaskNamePattern) { continue }
        if ($taskName -like 'OpenPathDecommission*') { continue }

        Stop-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -ErrorAction SilentlyContinue
        $stoppedNames.Add($taskName)

        try {
            Unregister-ScheduledTask -TaskName $task.TaskName -TaskPath $task.TaskPath -Confirm:$false -ErrorAction Stop
            $unregisteredNames.Add($taskName)
        }
        catch {
            $errors.Add([string]$_)
            if ($OnUnregisterError -eq 'Stop') { break }
        }
    }

    return [PSCustomObject]@{
        StoppedNames = [string[]]@($stoppedNames)
        UnregisteredNames = [string[]]@($unregisteredNames)
        Errors = [string[]]@($errors)
    }
}
