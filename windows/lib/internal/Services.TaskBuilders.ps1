if (-not (Get-Command -Name 'Get-OpenPathScheduledTaskCatalog' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'ScheduledTaskCatalog.ps1')
}

function New-OpenPathTaskAction {
    <#
    .SYNOPSIS
    Creates a scheduled task action that runs a PowerShell script with bypass execution policy.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Target
    )

    New-ScheduledTaskAction -Execute "PowerShell.exe" `
        -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Target`""
}

function New-OpenPathTaskDefinition {
    <#
    .SYNOPSIS
    Packages a task name, action, trigger, principal, and settings into a single definition object.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$TaskName,

        [Parameter(Mandatory = $true)]
        [object]$Action,

        [Parameter(Mandatory = $true)]
        [object]$Trigger,

        [Parameter(Mandatory = $true)]
        [object]$Principal,

        [Parameter(Mandatory = $true)]
        [object]$Settings
    )

    [PSCustomObject]@{
        TaskName = $TaskName
        Action = $Action
        Trigger = $Trigger
        Principal = $Principal
        Settings = $Settings
    }
}

function Register-OpenPathTaskDefinition {
    <#
    .SYNOPSIS
    Registers a task definition with the Windows task scheduler, replacing any existing task with the same name.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [PSCustomObject]$Definition
    )

    Register-ScheduledTask -TaskName $Definition.TaskName `
        -Action $Definition.Action `
        -Trigger $Definition.Trigger `
        -Principal $Definition.Principal `
        -Settings $Definition.Settings `
        -Force | Out-Null
}

function Join-OpenPathTaskScriptPath {
    <#
    .SYNOPSIS
    Joins an OpenPath root and a relative script path, using backslash joining for absolute Windows paths.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    if ($OpenPathRoot -match '^[A-Za-z]:\\') {
        return ("{0}\{1}" -f $OpenPathRoot.TrimEnd('\'), $RelativePath.TrimStart('\'))
    }

    return (Join-Path $OpenPathRoot $RelativePath)
}

function New-OpenPathUpdateTaskDefinition {
    <#
    .SYNOPSIS
    Builds the recurring whitelist update task definition with the given interval and principal.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [int]$UpdateIntervalMinutes,

        [Parameter(Mandatory = $true)]
        [object]$Principal,

        [Parameter(Mandatory = $true)]
        [object]$DefaultSettings
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType Update
    $updateAction = New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)
    $updateTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) `
        -RepetitionInterval (New-TimeSpan -Minutes $UpdateIntervalMinutes)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action $updateAction `
        -Trigger $updateTrigger `
        -Principal $Principal `
        -Settings $DefaultSettings
}

function New-OpenPathRuntimeDependencyApplyTaskDefinition {
    <#
    .SYNOPSIS
    Builds the on-demand runtime dependency apply task definition with a far-future trigger and short execution limit.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [object]$Principal
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType RuntimeDependencyApply
    $runtimeDependencyAction = New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)
    $runtimeDependencyTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddYears(10)
    $runtimeDependencySettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RestartCount 1 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances Queue `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 2)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action $runtimeDependencyAction `
        -Trigger $runtimeDependencyTrigger `
        -Principal $Principal `
        -Settings $runtimeDependencySettings
}

function New-OpenPathRuntimeDependencyWorkerTaskDefinition {
    <#
    .SYNOPSIS
    Builds the resident runtime dependency worker task definition: SYSTEM at startup, auto-restart, single instance, unlimited.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [object]$Principal
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType RuntimeDependencyWorker
    $workerAction = New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)
    $workerTrigger = New-ScheduledTaskTrigger -AtStartup
    $workerSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RestartCount 9999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Days 0)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action $workerAction `
        -Trigger $workerTrigger `
        -Principal $Principal `
        -Settings $workerSettings
}

function New-OpenPathWatchdogTaskDefinition {
    <#
    .SYNOPSIS
    Builds the recurring watchdog task definition with the given interval and principal.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [int]$WatchdogIntervalMinutes,

        [Parameter(Mandatory = $true)]
        [object]$Principal,

        [Parameter(Mandatory = $true)]
        [object]$DefaultSettings
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType Watchdog
    $watchdogAction = New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)
    $watchdogTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes $WatchdogIntervalMinutes)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action $watchdogAction `
        -Trigger $watchdogTrigger `
        -Principal $Principal `
        -Settings $DefaultSettings
}

$script:OpenPathResumeEventSubscription = @'
<QueryList><Query Id="0" Path="System"><Select Path="System">*[System[Provider[@Name='Microsoft-Windows-Power-Troubleshooter'] and EventID=1]]</Select><Select Path="System">*[System[Provider[@Name='Microsoft-Windows-Kernel-Power'] and EventID=107]]</Select></Query></QueryList>
'@

function New-OpenPathResumeTaskTrigger {
    <#
    .SYNOPSIS
    Builds an event trigger that fires when Windows resumes from sleep, hibernation or Fast Startup.
    .DESCRIPTION
    Laptops with Fast Startup or a lid that sleeps rarely boot for real, so a boot
    trigger alone can go days without firing. Power-Troubleshooter event 1 marks a
    resume from hibernation (including Fast Startup power-on) and Kernel-Power
    event 107 a resume from sleep. Returns $null when the Task Scheduler CIM
    classes are unavailable, so callers keep their boot trigger.
    #>
    try {
        $triggerClass = Get-CimClass -ClassName 'MSFT_TaskEventTrigger' -Namespace 'Root/Microsoft/Windows/TaskScheduler' -ErrorAction Stop
        $trigger = New-CimInstance -CimClass $triggerClass -ClientOnly -ErrorAction Stop
        $trigger.Enabled = $true
        $trigger.Subscription = $script:OpenPathResumeEventSubscription.Trim()
        # Give the network a moment to come back before the reconcile cycle runs.
        $trigger.Delay = 'PT30S'
        return $trigger
    }
    catch {
        if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
            Write-OpenPathLog "Could not build the resume trigger; the task keeps its boot trigger only: $_" -Level WARN
        }
        return $null
    }
}

function New-OpenPathStartupTaskDefinition {
    <#
    .SYNOPSIS
    Builds the startup task definition that runs the reconcile script at boot and on resume.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [object]$Principal,

        [Parameter(Mandatory = $true)]
        [object]$DefaultSettings
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType Startup
    $startupTriggers = @(New-ScheduledTaskTrigger -AtStartup)
    $resumeTrigger = New-OpenPathResumeTaskTrigger
    if ($null -ne $resumeTrigger) {
        $startupTriggers += $resumeTrigger
    }

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action (New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)) `
        -Trigger $startupTriggers `
        -Principal $Principal `
        -Settings $DefaultSettings
}

function New-OpenPathSseTaskDefinition {
    <#
    .SYNOPSIS
    Builds the SSE listener task definition that runs at startup with unlimited duration and auto-restart.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [object]$Principal
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType SSE
    $sseTrigger = New-ScheduledTaskTrigger -AtStartup
    $sseSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RestartCount 9999 `
        -RestartInterval (New-TimeSpan -Minutes 1) `
        -ExecutionTimeLimit (New-TimeSpan -Days 0)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action (New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)) `
        -Trigger $sseTrigger `
        -Principal $Principal `
        -Settings $sseSettings
}

function New-OpenPathAgentUpdateTaskDefinition {
    <#
    .SYNOPSIS
    Builds the daily silent agent self-update task definition with a randomized start delay.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [object]$Principal
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType AgentUpdate
    $agentUpdateAction = New-ScheduledTaskAction -Execute "PowerShell.exe" `
        -Argument "-ExecutionPolicy Bypass -WindowStyle Hidden -File `"$(Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)`" $($taskSpec.Arguments)"
    $agentUpdateTrigger = New-ScheduledTaskTrigger -Daily -At 3am -RandomDelay (New-TimeSpan -Minutes 45)
    $agentUpdateSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -RestartCount 3 `
        -RestartInterval (New-TimeSpan -Minutes 10) `
        -ExecutionTimeLimit (New-TimeSpan -Hours 2)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action $agentUpdateAction `
        -Trigger $agentUpdateTrigger `
        -Principal $Principal `
        -Settings $agentUpdateSettings
}

function New-OpenPathAppGraceTaskDefinition {
    <#
    .SYNOPSIS
    Builds the SYSTEM-only on-demand classroom app grace task definition.
    .DESCRIPTION
    The task has a single far-future one-time trigger. The grace runner arms or
    disables that trigger with Set-OpenPathAppGraceTrigger.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$OpenPathRoot,

        [string]$TaskPrefix = '',

        [Parameter(Mandatory = $true)]
        [object]$Principal
    )

    $taskSpec = Get-OpenPathScheduledTaskSpec -TaskType AppGrace
    $graceAction = New-OpenPathTaskAction -Target (Join-OpenPathTaskScriptPath -OpenPathRoot $OpenPathRoot -RelativePath $taskSpec.Script)
    $graceTrigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddYears(10)
    $graceSettings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -StartWhenAvailable `
        -MultipleInstances IgnoreNew `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

    New-OpenPathTaskDefinition `
        -TaskName $taskSpec.Name `
        -Action $graceAction `
        -Trigger $graceTrigger `
        -Principal $Principal `
        -Settings $graceSettings
}
