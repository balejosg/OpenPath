function Get-OpenPathScheduledTaskCatalog {
    # returns the full catalog of known scheduled task descriptors keyed by type, including prefix, acl string, and ordered task list
    $prefix = 'OpenPath'
    $tasks = [ordered]@{
        Update = [PSCustomObject]@{
            Type = 'Update'
            Name = "$prefix-Update"
            Script = 'scripts\Update-OpenPath.ps1'
            GrantUsersRunAccess = $true
        }
        RuntimeDependencyApply = [PSCustomObject]@{
            Type = 'RuntimeDependencyApply'
            Name = "$prefix-RuntimeDependencyApply"
            Script = 'scripts\Apply-RuntimeDependencyQueue.ps1'
            GrantUsersRunAccess = $true
        }
        RuntimeDependencyWorker = [PSCustomObject]@{
            Type = 'RuntimeDependencyWorker'
            Name = "$prefix-RuntimeDependencyWorker"
            Script = 'scripts\Start-RuntimeDependencyWorker.ps1'
            GrantUsersRunAccess = $false
        }
        CaptivePortalRecovery = [PSCustomObject]@{
            Type = 'CaptivePortalRecovery'
            Name = "$prefix-CaptivePortalRecovery"
            Script = 'scripts\Recover-CaptivePortal.ps1'
            GrantUsersRunAccess = $true
        }
        Watchdog = [PSCustomObject]@{
            Type = 'Watchdog'
            Name = "$prefix-Watchdog"
            Script = 'scripts\Test-DNSHealth.ps1'
            GrantUsersRunAccess = $false
        }
        Startup = [PSCustomObject]@{
            Type = 'Startup'
            Name = "$prefix-Startup"
            Script = 'scripts\Update-OpenPath.ps1'
            GrantUsersRunAccess = $false
        }
        SSE = [PSCustomObject]@{
            Type = 'SSE'
            Name = "$prefix-SSE"
            Script = 'scripts\Start-SSEListener.ps1'
            GrantUsersRunAccess = $false
        }
        AgentUpdate = [PSCustomObject]@{
            Type = 'AgentUpdate'
            Name = "$prefix-AgentUpdate"
            Script = 'OpenPath.ps1'
            Arguments = 'self-update --silent'
            GrantUsersRunAccess = $false
        }
        AppGrace = [PSCustomObject]@{
            Type = 'AppGrace'
            Name = "$prefix-AppGrace"
            Script = 'scripts\Invoke-OpenPathAppGrace.ps1'
            GrantUsersRunAccess = $false
        }
        AppControlSystem = [PSCustomObject]@{
            Type = 'AppControlSystem'
            Name = "$prefix-AppControlSystem"
            Script = 'scripts\Invoke-OpenPathAppControlSystem.ps1'
            GrantUsersRunAccess = $false
        }
    }

    [PSCustomObject]@{
        Prefix = $prefix
        UsersRunTaskAce = '(A;;GRGX;;;BU)'
        Tasks = [PSCustomObject]$tasks
        ValidTaskTypes = @($tasks.Keys)
    }
}

function Get-OpenPathScheduledTaskSpec {
    # returns the descriptor for a single task type by looking up $TaskType in the catalog
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Update', 'RuntimeDependencyApply', 'RuntimeDependencyWorker', 'CaptivePortalRecovery', 'Watchdog', 'Startup', 'SSE', 'AgentUpdate', 'AppGrace', 'AppControlSystem')]
        [string]$TaskType
    )

    $catalog = Get-OpenPathScheduledTaskCatalog
    return $catalog.Tasks.$TaskType
}
