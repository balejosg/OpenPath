# Cleanup processes and scheduled tasks: shared, dependency-free leaf that stops
# processes rooted under the OpenPath install directory and removes the agent's
# scheduled tasks without touching the decommission runner tasks. It defines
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

function Stop-OpenPathRootedProcesses {
    <#
    .SYNOPSIS
        Stops every process running from, or launched with, the OpenPath root.
    .DESCRIPTION
        Excludes this process and its whole ancestor chain so a wrapper that
        mentions the install root in its command line is never killed. Repeats
        up to MaxRounds so children spawned during a stop are caught too.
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
