# Remote machine decommission, agent side: accepts the server directive, hardens
# <Program Files>\OpenPath-Decommission and stages the detached runner that
# uninstalls OpenPath after this agent (and its install root) is gone.
#
# Dot-sourced by Update.Runtime.psm1. Everything that touches Windows-only
# security APIs sits behind a small helper so the algorithm stays testable.
# Identities are SIDs only (SYSTEM S-1-5-18, Administrators S-1-5-32-544), never
# localized account names. The machine token is never logged.

$script:OpenPathDecommissionTaskName = 'OpenPathDecommission'
$script:OpenPathDecommissionCleanupTaskName = 'OpenPathDecommissionCleanup'
$script:OpenPathDecommissionSystemSid = 'S-1-5-18'
$script:OpenPathDecommissionAdministratorsSid = 'S-1-5-32-544'
# FileSystemRights.FullControl as an integer; compared as a number so the check does not
# depend on the localized or flag-name rendering of the right.
$script:OpenPathDecommissionFullControlRights = 2032127

function Get-OpenPathDecommissionDirective {
    <#
    .SYNOPSIS
    Returns the decommission commandId from a client-config response, or $null.
    .DESCRIPTION
    Only a positive directive counts: a response object whose success is not false and whose
    decommission.commandId is a UUID v4. Anything else (null, an HTML string from a captive
    portal, a failure response, a malformed id) yields $null.
    #>
    [CmdletBinding()]
    param([AllowNull()][object]$Response = $null)

    if ($null -eq $Response -or $Response -is [string]) { return $null }
    if ($Response.PSObject.Properties['success'] -and -not [bool]$Response.success) { return $null }
    if (-not $Response.PSObject.Properties['decommission']) { return $null }

    $directive = $Response.decommission
    if ($null -eq $directive -or $directive -is [string] -or -not $directive.PSObject.Properties['commandId']) {
        return $null
    }

    $commandId = [string]$directive.commandId
    if ($commandId -notmatch '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-4[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$') {
        return $null
    }

    return $commandId
}

function Test-OpenPathDecommissionCapableUninstaller {
    <#
    .SYNOPSIS
    True when the installed Uninstall-OpenPath.ps1 declares the -Decommission parameter.
    .DESCRIPTION
    Inspects the script with the PowerShell parser; the script is never run. A PC whose
    uninstaller predates the feature must not accept the directive, because it could not
    uninstall (D8): the self-update delivers the new one first.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    $path = Join-Path $OpenPathRoot 'Uninstall-OpenPath.ps1'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $false }

    try {
        $tokens = $null
        $parseErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$parseErrors)
        if ($null -eq $ast -or @($parseErrors).Count -gt 0 -or $null -eq $ast.ParamBlock) { return $false }

        foreach ($parameter in @($ast.ParamBlock.Parameters)) {
            if ([string]::Equals($parameter.Name.VariablePath.UserPath, 'Decommission', [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
    }
    catch {
        return $false
    }

    return $false
}

function Get-OpenPathDecommissionRoot {
    # Program Files: standard users cannot create subfolders there, so they cannot pre-create
    # (squat) this directory. The hardening below stays as defense in depth. The native
    # Program Files (ProgramW6432) wins over a 32-bit host's ProgramFiles, so every caller
    # lands on the folder the 64-bit runner task derives from its own location.
    $programFiles = $env:ProgramW6432
    if ([string]::IsNullOrWhiteSpace($programFiles)) { $programFiles = $env:ProgramFiles }
    if ([string]::IsNullOrWhiteSpace($programFiles)) { return $null }
    return (Join-Path $programFiles 'OpenPath-Decommission')
}

function Get-OpenPathDecommissionPathAttributes {
    # Attributes of the item itself (a link is not followed); $null when it does not exist.
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        return [System.IO.File]::GetAttributes($Path)
    }
    catch [System.IO.FileNotFoundException] { return $null }
    catch [System.IO.DirectoryNotFoundException] { return $null }
}

function Remove-OpenPathDecommissionPath {
    # Deletes a file, a link or a directory tree without ever following a reparse point: a
    # junction or symlink is removed as a link and its target is left alone.
    param([Parameter(Mandatory = $true)][string]$Path)

    $attributes = Get-OpenPathDecommissionPathAttributes -Path $Path
    if ($null -eq $attributes) { return }

    $isDirectory = (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0)
    $isLink = (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)

    if ($isLink) {
        try { [System.IO.Directory]::Delete($Path, $false) }
        catch { [System.IO.File]::Delete($Path) }
        return
    }

    if ($isDirectory) {
        foreach ($child in @([System.IO.Directory]::GetFileSystemEntries($Path))) {
            Remove-OpenPathDecommissionPath -Path $child
        }
        [System.IO.Directory]::Delete($Path, $false)
        return
    }

    if (($attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
        [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal)
    }
    [System.IO.File]::Delete($Path)
}

function Remove-OpenPathDecommissionRunner {
    <#
    .SYNOPSIS
    Cancels a decommission runner left on this PC (a reinstall supersedes the decommission).
    .DESCRIPTION
    Stops and unregisters the \OpenPathDecommission and \OpenPathDecommissionCleanup tasks,
    then deletes request.json, state.json (and their temp files) and the runner directory
    under the decommission root, never following a reparse point. A linked root is removed as
    a link. decommission.log is kept. Without request.json a runner that survived the task
    removal has nothing to do, so failures to unregister are only warnings; failing to delete
    request.json throws.
    #>
    [CmdletBinding()]
    param([string]$Root = (Get-OpenPathDecommissionRoot))

    if (Get-Command -Name Get-ScheduledTask -ErrorAction SilentlyContinue) {
        foreach ($taskName in @($script:OpenPathDecommissionTaskName, $script:OpenPathDecommissionCleanupTaskName)) {
            $task = Get-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
            if ($null -eq $task) { continue }
            try {
                Stop-ScheduledTask -TaskName $taskName -TaskPath '\' -ErrorAction SilentlyContinue
                Unregister-ScheduledTask -TaskName $taskName -TaskPath '\' -Confirm:$false -ErrorAction Stop
            }
            catch {
                Write-Warning "Could not unregister the scheduled task $($taskName): $($_.Exception.Message)"
            }
        }
    }

    if ([string]::IsNullOrWhiteSpace($Root)) { return }
    $attributes = Get-OpenPathDecommissionPathAttributes -Path $Root
    if ($null -eq $attributes) { return }
    if (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or ($attributes -band [System.IO.FileAttributes]::Directory) -eq 0) {
        # Never look inside a linked root: drop the link (or stray file) itself.
        Remove-OpenPathDecommissionPath -Path $Root
        return
    }
    # request.json is what arms a runner: failing to delete it must stop the reinstall rather
    # than leave a runner that would uninstall the new installation.
    Remove-OpenPathDecommissionPath -Path (Join-Path $Root 'request.json')
    foreach ($name in @('request.json.tmp', 'state.json', 'state.json.tmp', 'finished-command', 'finished-command.tmp', 'runner')) {
        try {
            Remove-OpenPathDecommissionPath -Path (Join-Path $Root $name)
        }
        catch {
            Write-Warning "Could not remove $(Join-Path $Root $name): $($_.Exception.Message)"
        }
    }
}

function Get-OpenPathDecommissionAclPolicy {
    # The security every decommission directory must end up with.
    return [pscustomobject]@{
        OwnerSid = $script:OpenPathDecommissionAdministratorsSid
        FullControlSids = @($script:OpenPathDecommissionSystemSid, $script:OpenPathDecommissionAdministratorsSid)
    }
}

function Get-OpenPathDecommissionAclSummary {
    # Reads the directory's own ACL (Windows only) as plain data: OwnerSid, IsProtected and one
    # entry per ACE with Sid, Type, Rights (integer) and IsInherited.
    param([Parameter(Mandatory = $true)][string]$Path)

    $security = Get-Acl -LiteralPath $Path -ErrorAction Stop
    $owner = ''
    try { $owner = $security.GetOwner([System.Security.Principal.SecurityIdentifier]).Value } catch { $owner = '' }
    $rules = @(
        foreach ($rule in @($security.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))) {
            [pscustomobject]@{
                Sid = [string]$rule.IdentityReference.Value
                Type = [string]$rule.AccessControlType
                Rights = [int]$rule.FileSystemRights
                IsInherited = [bool]$rule.IsInherited
            }
        }
    )
    return [pscustomobject]@{
        OwnerSid = $owner
        IsProtected = [bool]$security.AreAccessRulesProtected
        Rules = $rules
    }
}

function New-OpenPathDecommissionDirectorySecurityObject {
    # Windows only: owner set, inheritance cut with no inherited ACEs copied, full control for
    # the listed SIDs only.
    param(
        [Parameter(Mandatory = $true)][string]$OwnerSid,
        [Parameter(Mandatory = $true)][string[]]$FullControlSids
    )

    $security = New-Object System.Security.AccessControl.DirectorySecurity
    $security.SetOwner((New-Object System.Security.Principal.SecurityIdentifier($OwnerSid)))
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sidText in $FullControlSids) {
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule(
            (New-Object System.Security.Principal.SecurityIdentifier($sidText)),
            [System.Security.AccessControl.FileSystemRights]::FullControl,
            ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit),
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow)
        $security.AddAccessRule($rule)
    }
    return $security
}

function Set-OpenPathDecommissionDirectoryAcl {
    # Applies the policy to an existing directory (Windows only).
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$OwnerSid,
        [Parameter(Mandatory = $true)][string[]]$FullControlSids
    )

    $security = New-OpenPathDecommissionDirectorySecurityObject -OwnerSid $OwnerSid -FullControlSids $FullControlSids
    Set-Acl -LiteralPath $Path -AclObject $security -ErrorAction Stop
}

function New-OpenPathDecommissionSecureDirectory {
    # Creates the directory with its security descriptor in the same call, so there is no
    # moment at which it exists with an inherited (user-writable) ACL. Windows only. Like
    # CreateDirectory itself it succeeds silently when the path already exists, so the caller
    # must check the owner of what it got.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$OwnerSid,
        [Parameter(Mandatory = $true)][string[]]$FullControlSids
    )

    $security = New-OpenPathDecommissionDirectorySecurityObject -OwnerSid $OwnerSid -FullControlSids $FullControlSids
    $staticOverload = [System.IO.Directory].GetMethod('CreateDirectory', [type[]]@([string], [System.Security.AccessControl.DirectorySecurity]))
    if ($null -ne $staticOverload) {
        # .NET Framework (Windows PowerShell 5.1)
        [void][System.IO.Directory]::CreateDirectory($Path, $security)
    }
    else {
        # .NET (PowerShell 7+)
        [void][System.IO.FileSystemAclExtensions]::Create((New-Object System.IO.DirectoryInfo($Path)), $security)
    }
}

function Write-OpenPathDecommissionNewFile {
    # Writes a file that must not exist yet (CreateNew), so bytes are never written into a
    # file somebody else already created and owns.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )

    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($Text)
    $stream = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try { $stream.Write($bytes, 0, $bytes.Length) }
    finally { $stream.Dispose() }
}

function Test-OpenPathDecommissionTrustedOwner {
    param([AllowNull()][string]$OwnerSid)

    return ($OwnerSid -in @($script:OpenPathDecommissionSystemSid, $script:OpenPathDecommissionAdministratorsSid))
}

function Remove-OpenPathDecommissionUntrustedChildren {
    # Removes every direct child that is a link or is not owned by SYSTEM/Administrators.
    param([Parameter(Mandatory = $true)][string]$Path)

    foreach ($child in @([System.IO.Directory]::GetFileSystemEntries($Path))) {
        $attributes = Get-OpenPathDecommissionPathAttributes -Path $child
        if ($null -eq $attributes) { continue }
        $isLink = (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
        if ($isLink -or -not (Test-OpenPathDecommissionTrustedOwner -OwnerSid ([string](Get-OpenPathDecommissionAclSummary -Path $child).OwnerSid))) {
            Remove-OpenPathDecommissionPath -Path $child
        }
    }
}

function Test-OpenPathDecommissionAclSummary {
    # True only when the summary matches the policy exactly: owner Administrators, inheritance
    # cut, and the sole ACEs are non-inherited Allow FullControl entries for SYSTEM and
    # Administrators.
    param([AllowNull()][object]$Summary)

    if ($null -eq $Summary) { return $false }
    $policy = Get-OpenPathDecommissionAclPolicy

    if ([string]$Summary.OwnerSid -ne $policy.OwnerSid) { return $false }
    if (-not [bool]$Summary.IsProtected) { return $false }

    $rules = @($Summary.Rules)
    foreach ($rule in $rules) {
        if ([string]$rule.Type -ne 'Allow') { return $false }
        if ([bool]$rule.IsInherited) { return $false }
        if ([int]$rule.Rights -ne $script:OpenPathDecommissionFullControlRights) { return $false }
    }

    $expected = (@($policy.FullControlSids) | Sort-Object) -join '|'
    $actual = (@($rules | ForEach-Object { [string]$_.Sid } | Sort-Object) -join '|')
    return ($actual -eq $expected)
}

function Initialize-OpenPathDecommissionDirectory {
    <#
    .SYNOPSIS
    Creates a directory only SYSTEM and Administrators can use, replacing anything unsafe.
    .DESCRIPTION
    The staging root lives under Program Files, where standard users cannot create folders;
    this is defense in depth should the name ever exist anyway. A link is removed without
    following it. A directory not owned by SYSTEM or Administrators is deleted without
    following reparse points, and if anything exists at the path afterwards the call fails
    (somebody re-created it in the meantime). A missing directory is created atomically with
    owner Administrators and a protected ACL granting full control to SYSTEM and Administrators
    only. Whatever ends up at the path must be owned by SYSTEM or Administrators BEFORE the ACL
    is (re)applied; children not owned by them are purged; the ACL is then read back and
    verified. Returns $false when any step or the verification fails.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Path)

    try {
        $policy = Get-OpenPathDecommissionAclPolicy

        $attributes = Get-OpenPathDecommissionPathAttributes -Path $Path
        if ($null -ne $attributes) {
            $isDirectory = (($attributes -band [System.IO.FileAttributes]::Directory) -ne 0)
            $isLink = (($attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
            $trusted = $false
            if ($isDirectory -and -not $isLink) {
                $trusted = Test-OpenPathDecommissionTrustedOwner -OwnerSid ([string](Get-OpenPathDecommissionAclSummary -Path $Path).OwnerSid)
            }
            if (-not $trusted) {
                Remove-OpenPathDecommissionPath -Path $Path
                # Anything at the path now was put there after the delete.
                if ($null -ne (Get-OpenPathDecommissionPathAttributes -Path $Path)) { return $false }
            }
        }

        if ($null -eq (Get-OpenPathDecommissionPathAttributes -Path $Path)) {
            New-OpenPathDecommissionSecureDirectory -Path $Path -OwnerSid $policy.OwnerSid -FullControlSids $policy.FullControlSids
        }

        # What exists now is either the directory just created or one that was already trusted
        # (or one somebody created in the race window, which the owner check rejects). Never
        # apply an ACL to a directory this check has not accepted.
        $current = Get-OpenPathDecommissionPathAttributes -Path $Path
        if ($null -eq $current -or ($current -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -or ($current -band [System.IO.FileAttributes]::Directory) -eq 0) { return $false }
        if (-not (Test-OpenPathDecommissionTrustedOwner -OwnerSid ([string](Get-OpenPathDecommissionAclSummary -Path $Path).OwnerSid))) { return $false }

        Set-OpenPathDecommissionDirectoryAcl -Path $Path -OwnerSid $policy.OwnerSid -FullControlSids $policy.FullControlSids

        if (-not (Test-OpenPathDecommissionAclSummary -Summary (Get-OpenPathDecommissionAclSummary -Path $Path))) {
            return $false
        }

        Remove-OpenPathDecommissionUntrustedChildren -Path $Path
        return $true
    }
    catch {
        Write-OpenPathLog "Decommission directory could not be secured: $($_.Exception.Message)" -Level WARN
        return $false
    }
}

function Get-OpenPathDecommissionAckStatus {
    param([Parameter(Mandatory = $true)]$ErrorRecord)

    try {
        $response = $ErrorRecord.Exception.Response
        if ($null -ne $response) { return [int]$response.StatusCode }
    }
    catch {
        # No usable response object: a transport failure.
    }
    return 0
}

function Remove-OpenPathDecommissionRequestFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
}

function Register-OpenPathDecommissionTask {
    param(
        [Parameter(Mandatory = $true)][string]$RunnerScriptPath,
        [Parameter(Mandatory = $true)][string]$WorkingDirectory
    )

    $argument = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $RunnerScriptPath
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $argument -WorkingDirectory $WorkingDirectory
    $triggers = @(
        (New-ScheduledTaskTrigger -Once -At ([DateTime]::Now.AddSeconds(60)) -RepetitionInterval (New-TimeSpan -Hours 1)),
        (New-ScheduledTaskTrigger -AtStartup)
    )
    $principal = New-ScheduledTaskPrincipal -UserId $script:OpenPathDecommissionSystemSid -LogonType ServiceAccount -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries

    Register-ScheduledTask -TaskName $script:OpenPathDecommissionTaskName -TaskPath '\' `
        -Action $action -Trigger $triggers -Principal $principal -Settings $settings -Force | Out-Null
}

function Invoke-OpenPathDecommissionRequest {
    <#
    .SYNOPSIS
    Accepts a decommission directive: hardens the directories, acknowledges 'started' and stages the runner.
    .DESCRIPTION
    Returns 'scheduled', 'already-scheduled' (staged, runner idle between attempts),
    'in-progress' (staged, an attempt is running), 'uninstaller-too-old', 'unsafe-directory',
    'ack-rejected' or 'ack-unreachable'. The server must accept the 'started' acknowledgement
    before anything is copied or registered, so the runner can never run for a command the
    server did not acknowledge. If staging fails after the acknowledgement, request.json is
    removed and the error is rethrown (the next cycle starts over).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][PSCustomObject]$Config,
        [Parameter(Mandatory = $true)][string]$CommandId,
        [string]$OpenPathRoot = (Resolve-OpenPathWindowsRoot)
    )

    $root = Get-OpenPathDecommissionRoot
    if ([string]::IsNullOrWhiteSpace($root)) { return 'unsafe-directory' }
    $runner = Join-Path $root 'runner'
    $requestPath = Join-Path $root 'request.json'

    # Keep exhausted final commands from being accepted again after cleanup.
    $rootAttributes = Get-OpenPathDecommissionPathAttributes -Path $root
    if ($null -ne $rootAttributes -and ($rootAttributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0 -and ($rootAttributes -band [System.IO.FileAttributes]::Directory) -ne 0) {
        $finishedPath = Join-Path $root 'finished-command'
        $finishedAttributes = Get-OpenPathDecommissionPathAttributes -Path $finishedPath
        if ($null -ne $finishedAttributes -and ($finishedAttributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0 -and ($finishedAttributes -band [System.IO.FileAttributes]::Directory) -eq 0) {
            try {
                $finished = ([string](Get-Content -LiteralPath $finishedPath -Raw -ErrorAction Stop)).Trim()
                if ([string]::Equals($finished, $CommandId, [System.StringComparison]::OrdinalIgnoreCase)) { return 'already-finished' }
            }
            catch {
                # Unreadable marker: ignore and let the normal flow proceed.
            }
        }
    }

    # 1. Already staged for this very command and the task still exists.
    if (Test-Path -LiteralPath $requestPath -PathType Leaf) {
        $existingCommandId = ''
        try {
            $existing = Get-Content -LiteralPath $requestPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $existingCommandId = [string]$existing.commandId
        }
        catch {
            $existingCommandId = ''
        }
        if ([string]::Equals($existingCommandId, $CommandId, [System.StringComparison]::OrdinalIgnoreCase)) {
            $task = Get-ScheduledTask -TaskName $script:OpenPathDecommissionTaskName -TaskPath '\' -ErrorAction SilentlyContinue
            if ($null -ne $task) {
                # State is an enum name, never localized text. A running attempt freezes the
                # agent; between attempts (for example after a rollback) the agent runs normally.
                if ([string]$task.State -eq 'Running') { return 'in-progress' }
                return 'already-scheduled'
            }
        }
    }

    # 2. An uninstaller without -Decommission cannot do the job.
    if (-not (Test-OpenPathDecommissionCapableUninstaller -OpenPathRoot $OpenPathRoot)) { return 'uninstaller-too-old' }

    # 3. Nothing is written or copied before both directories are hardened.
    if (-not (Initialize-OpenPathDecommissionDirectory -Path $root)) { return 'unsafe-directory' }
    if (-not (Initialize-OpenPathDecommissionDirectory -Path $runner)) { return 'unsafe-directory' }

    $apiUrl = ''
    if ($Config.PSObject.Properties['apiUrl']) { $apiUrl = ([string]$Config.apiUrl).Trim().TrimEnd('/') }
    $whitelistUrl = ''
    if ($Config.PSObject.Properties['whitelistUrl']) { $whitelistUrl = [string]$Config.whitelistUrl }
    $machineToken = Get-OpenPathMachineTokenFromWhitelistUrl -WhitelistUrl $whitelistUrl
    if (-not $apiUrl -or -not $machineToken) {
        Write-OpenPathLog 'Decommission directive ignored: apiUrl or machine token is missing from the local config' -Level WARN
        return 'ack-unreachable'
    }

    # 4. request.json (apiUrl, machineToken, commandId): readable by SYSTEM/Administrators only.
    $requestJson = [pscustomobject]@{
        apiUrl = $apiUrl
        machineToken = $machineToken
        commandId = $CommandId
    } | ConvertTo-Json -Compress
    $temporaryPath = "$requestPath.tmp"
    # Never write the token into a file that already exists: drop any leftover first, then
    # create the new one exclusively.
    Remove-OpenPathDecommissionPath -Path $temporaryPath
    Write-OpenPathDecommissionNewFile -Path $temporaryPath -Text $requestJson
    Move-Item -LiteralPath $temporaryPath -Destination $requestPath -Force -ErrorAction Stop

    # 5. The server must accept 'started' before anything can run.
    try {
        # No redirects: a followed redirect or a captive-portal page must not count as the
        # server accepting 'started'. Only a JSON object with success=true does.
        $ackResponse = Invoke-RestMethod `
            -Uri "$apiUrl/api/machines/decommission/ack" `
            -Method Post `
            -Headers @{ Authorization = "Bearer $machineToken" } `
            -Body (@{ commandId = $CommandId; phase = 'started' } | ConvertTo-Json -Compress) `
            -ContentType 'application/json' `
            -TimeoutSec 15 `
            -MaximumRedirection 0 `
            -ErrorAction Stop
        if ($null -eq $ackResponse -or $ackResponse -is [string] -or -not $ackResponse.PSObject.Properties['success'] -or $ackResponse.success -ne $true) {
            throw 'The acknowledgement response was not a JSON object with success=true.'
        }
    }
    catch {
        $status = Get-OpenPathDecommissionAckStatus -ErrorRecord $_
        Remove-OpenPathDecommissionRequestFile -Path $requestPath
        Remove-OpenPathDecommissionRequestFile -Path $temporaryPath
        $reason = ([string]$_.Exception.Message).Replace($machineToken, '[redacted]')
        Write-OpenPathLog "Decommission 'started' acknowledgement failed (HTTP $status): $reason" -Level WARN
        if ($status -in @(400, 401, 403)) { return 'ack-rejected' }
        return 'ack-unreachable'
    }

    try {
        # 6. The runner works outside the install root the uninstaller deletes.
        # Start from an empty runner directory: nothing left from an earlier attempt runs.
        foreach ($leftover in @([System.IO.Directory]::GetFileSystemEntries($runner))) {
            Remove-OpenPathDecommissionPath -Path $leftover
        }
        Copy-Item -LiteralPath (Join-Path $OpenPathRoot 'Uninstall-OpenPath.ps1') -Destination $runner -Force -ErrorAction Stop
        Copy-Item -LiteralPath (Join-Path $OpenPathRoot 'lib') -Destination $runner -Recurse -Force -ErrorAction Stop
        Copy-Item -LiteralPath (Join-Path (Join-Path $OpenPathRoot 'scripts') 'Invoke-OpenPathDecommission.ps1') -Destination $runner -Force -ErrorAction Stop

        # 7. Detached SYSTEM task, outside the OpenPath-* names the uninstaller sweeps.
        Register-OpenPathDecommissionTask `
            -RunnerScriptPath (Join-Path $runner 'Invoke-OpenPathDecommission.ps1') `
            -WorkingDirectory $root
    }
    catch {
        Remove-OpenPathDecommissionRequestFile -Path $requestPath
        throw
    }

    return 'scheduled'
}
