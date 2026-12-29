# OpenPath Internet and USB cut for VirtualBox guests.
#
# Guests in NAT or NAT network mode leave through the VirtualBox processes, which an
# outbound firewall rule per program cuts. A USB adapter handed to a guest bypasses the
# host network altogether, so the VirtualBox USB drivers are disabled and an adapter
# already handed over is taken back with VBoxManage. A machine that does not give it back
# within two minutes is closed, after a notice on the screen. The bridged adapter mode is
# handled in Network.BridgeFilters.ps1.
#
# Loaded by Network.psm1 and by Firewall.psm1 (which needs the rule descriptors during a
# rebuild): only function definitions here, no import-time side effects, and
# Restore-OpenPathVmInternet must work with nothing else loaded.

function Write-OpenPathVmInternetLog {
    param(
        [string]$Message,
        [string]$Level = 'INFO'
    )

    if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
        Write-OpenPathLog $Message -Level $Level
    }
}

# ---------------------------------------------------------------- VirtualBox and decision

function Get-OpenPathVirtualBoxRegistryInstallDir {
    try {
        $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
            [Microsoft.Win32.RegistryHive]::LocalMachine,
            [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $key = $base.OpenSubKey('SOFTWARE\Oracle\VirtualBox')
            if (-not $key) { return '' }
            try { return [string]$key.GetValue('InstallDir', '') }
            finally { $key.Dispose() }
        }
        finally { $base.Dispose() }
    }
    catch {
        return ''
    }
}

function Get-OpenPathVirtualBoxInstallDir {
    <#
    .SYNOPSIS
        Returns the VirtualBox program folder, or '' when VirtualBox is not installed.
    #>
    $folder = ([string](Get-OpenPathVirtualBoxRegistryInstallDir)).Trim().TrimEnd('\')
    if (-not $folder -or -not (Test-Path -LiteralPath $folder -PathType Container)) { return '' }
    return $folder
}

function Get-OpenPathVmNetworkPrograms {
    <#
    .SYNOPSIS
        Returns the installed VirtualBox programs that carry guest traffic.
    #>
    $folder = Get-OpenPathVirtualBoxInstallDir
    if (-not $folder) { return @() }

    return @(foreach ($name in @('VirtualBoxVM.exe', 'VBoxHeadless.exe', 'VBoxNetNAT.exe')) {
            $path = Join-Path $folder $name
            if (Test-Path -LiteralPath $path -PathType Leaf) { $path }
        })
}

function ConvertTo-OpenPathVmInternetUtcDate {
    # Returns the value as a UTC DateTime, or $null when it is not an unambiguous date.
    # PowerShell 5.1 keeps JSON dates as strings; PowerShell 7 turns them into DateTime.
    param(
        [AllowNull()]
        [object]$Value
    )

    if ($Value -is [DateTimeOffset]) { return $Value.UtcDateTime }
    if ($Value -is [DateTime]) {
        if ($Value.Kind -eq [DateTimeKind]::Unspecified) {
            return [DateTime]::SpecifyKind($Value, [DateTimeKind]::Utc)
        }
        return $Value.ToUniversalTime()
    }

    if ($Value -isnot [string] -or $Value -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})$') {
        return $null
    }
    $parsed = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)) {
        return $null
    }
    return $parsed.UtcDateTime
}

function Get-OpenPathVmInternetDecision {
    <#
    .SYNOPSIS
        Says whether virtual machines must be cut now. Pure.
    .DESCRIPTION
        Reads config.vmInternet = { blocked, allowedUntil }. Configured is $false when the
        server never sent the setting. Anything unreadable counts as blocked.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$Config,

        [bool]$ProtectionActive,

        [DateTime]$Now = [DateTime]::UtcNow
    )

    $setting = $null
    if ($Config -and $Config.PSObject.Properties['vmInternet']) { $setting = $Config.vmInternet }

    $configured = $null -ne $setting
    $blocked = $false
    if (-not $configured) {
        $reason = 'not_configured'
    }
    elseif (-not $ProtectionActive) {
        $reason = 'protection_inactive'
    }
    elseif (-not $setting.PSObject.Properties['blocked'] -or $setting.blocked -isnot [bool]) {
        $blocked = $true
        $reason = 'invalid_setting'
    }
    elseif (-not $setting.blocked) {
        $reason = 'allowed_by_default'
    }
    else {
        $until = $null
        if ($setting.PSObject.Properties['allowedUntil']) { $until = $setting.allowedUntil }

        if ($null -eq $until -or ($until -is [string] -and -not $until.Trim())) {
            $blocked = $true
            $reason = 'no_permit'
        }
        else {
            $untilUtc = ConvertTo-OpenPathVmInternetUtcDate -Value $until
            if ($null -eq $untilUtc) {
                $blocked = $true
                $reason = 'unreadable_permit'
            }
            elseif ((ConvertTo-OpenPathVmInternetUtcDate -Value $Now) -ge $untilUtc) {
                $blocked = $true
                $reason = 'permit_expired'
            }
            else {
                $reason = 'permit_active'
            }
        }
    }

    return [pscustomobject]@{
        Configured = [bool]$configured
        Blocked = [bool]$blocked
        Reason = $reason
    }
}

# ---------------------------------------------------------------- Firewall rules

function Get-OpenPathVmInternetRulePrefix {
    # Same prefix as the rest of the firewall, so teardown removes these rules too.
    return 'OpenPath-DNS'
}

function Get-OpenPathVmInternetFirewallRules {
    <#
    .SYNOPSIS
        Describes one outbound block rule per VirtualBox program. Pure.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [string[]]$Programs = @(),

        [Parameter(Mandatory = $true)]
        [string]$RulePrefix
    )

    return @(foreach ($program in @($Programs)) {
            if (-not $program) { continue }
            $stem = (@($program -split '[\\/]')[-1]) -replace '\.exe$', ''
            [pscustomobject]@{
                DisplayName = "$RulePrefix-Block-VM-$stem"
                Direction = 'Outbound'
                Action = 'Block'
                Protocol = 'Any'
                Profile = 'Any'
                Program = $program
                Description = 'Blocks Internet access of virtual machines'
            }
        })
}

function Test-OpenPathVmInternetFirewallRule {
    # $true when the installed rules with this name are exactly one rule as described.
    param(
        [object[]]$Installed,
        [object]$Expected
    )

    if (@($Installed).Count -ne 1) { return $false }
    $rule = @($Installed)[0]
    if ([string]$rule.Enabled -ne 'True' -or [string]$rule.Action -ne 'Block' -or
        [string]$rule.Direction -ne 'Outbound' -or [string]$rule.Profile -ne 'Any') {
        return $false
    }

    $filter = Get-NetFirewallApplicationFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if ([string]$filter.Program -ne [string]$Expected.Program) { return $false }

    # Any other condition would let part of the traffic through.
    $filter = Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if (@($filter.Protocol, $filter.LocalPort, $filter.RemotePort) -ne 'Any') { return $false }
    $filter = Get-NetFirewallAddressFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if (@($filter.LocalAddress, $filter.RemoteAddress) -ne 'Any') { return $false }
    $filter = Get-NetFirewallSecurityFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if (@($filter.LocalUser) -ne 'Any') { return $false }
    $filter = Get-NetFirewallInterfaceFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if (@($filter.InterfaceAlias) -ne 'Any') { return $false }
    $filter = Get-NetFirewallInterfaceTypeFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if (@($filter.InterfaceType) -ne 'Any') { return $false }
    $filter = Get-NetFirewallServiceFilter -AssociatedNetFirewallRule $rule -ErrorAction Stop
    if (@($filter.Service) -ne 'Any') { return $false }
    return $true
}

function Get-OpenPathVmInternetRegistryRules {
    # The stored text of the installed virtual machine rules, or $null when unreadable:
    # "v2.30|Action=Block|Active=TRUE|Dir=Out|App=C:\...\VirtualBoxVM.exe|Name=...|"
    try {
        $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy\FirewallRules'
        $key = Get-Item -LiteralPath $path -ErrorAction Stop
        $marker = "*|Name=$(Get-OpenPathVmInternetRulePrefix)-Block-VM-*"
        $rules = @(foreach ($name in $key.GetValueNames()) {
                $text = [string]$key.GetValue($name)
                if ($text -like $marker) { $text }
            })
        return , $rules
    }
    catch {
        return $null
    }
}

function Test-OpenPathVmInternetFirewallRulesCurrent {
    # Fast check for the minute run: the firewall cmdlets need 0.3 s per question. $true only
    # when the registry shows exactly the expected rules; any doubt goes to the cmdlets.
    param(
        [AllowEmptyCollection()]
        [object[]]$Expected = @()
    )

    $stored = Get-OpenPathVmInternetRegistryRules
    if ($null -eq $stored -or @($stored).Count -ne @($Expected).Count) { return $false }

    # Profiles, ports, addresses, users... each adds its own field, which narrows the rule.
    $known = '^(v\d+\.\d+|(Action|Active|Dir|App|Name|Desc|EmbedCtxt)=.*)?$'
    if (@(@($stored) | ForEach-Object { ([string]$_).Split('|') } | Where-Object { $_ -notmatch $known }).Count -gt 0) {
        return $false
    }

    foreach ($rule in @($Expected)) {
        $fields = @('Action=Block', 'Active=TRUE', 'Dir=Out', "App=$($rule.Program)", "Name=$($rule.DisplayName)")
        $same = @($stored | Where-Object {
                $parts = @(([string]$_).Split('|'))
                @($fields | Where-Object { $parts -notcontains $_ }).Count -eq 0
            })
        if ($same.Count -ne 1) { return $false }
    }
    return $true
}

function Update-OpenPathVmInternetFirewallRules {
    # Makes the installed virtual machine rules match $Expected, touching only what differs.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowEmptyCollection()]
        [object[]]$Expected = @()
    )

    $result = [pscustomobject]@{ Success = $true; Error = '' }
    if (-not $PSCmdlet.ShouldProcess('Windows Firewall', 'Update virtual machine rules')) { return $result }
    if (Test-OpenPathVmInternetFirewallRulesCurrent -Expected $Expected) { return $result }
    if (-not (Get-Command -Name Get-NetFirewallRule -ErrorAction SilentlyContinue)) {
        if (@($Expected).Count -gt 0) {
            $result.Success = $false
            $result.Error = 'firewall cmdlets are not available'
        }
        return $result
    }

    try {
        $pattern = "$(Get-OpenPathVmInternetRulePrefix)-Block-VM-*"
        $installed = @(Get-NetFirewallRule -DisplayName $pattern -ErrorAction SilentlyContinue)
        $correct = @{}
        foreach ($rule in @($Expected)) {
            $sameName = @($installed | Where-Object { $_.DisplayName -eq $rule.DisplayName })
            if (Test-OpenPathVmInternetFirewallRule -Installed $sameName -Expected $rule) {
                $correct[$rule.DisplayName] = $true
            }
        }

        foreach ($name in @($installed | ForEach-Object { [string]$_.DisplayName } | Sort-Object -Unique)) {
            if ($correct.ContainsKey($name)) { continue }
            Remove-NetFirewallRule -DisplayName $name -ErrorAction Stop
        }

        foreach ($rule in @($Expected)) {
            if ($correct.ContainsKey($rule.DisplayName)) { continue }
            New-NetFirewallRule -DisplayName $rule.DisplayName -Group 'OpenPath' -Direction $rule.Direction `
                -Action $rule.Action -Protocol $rule.Protocol -Profile $rule.Profile -Program $rule.Program `
                -Description $rule.Description -ErrorAction Stop | Out-Null
        }
    }
    catch {
        $result.Success = $false
        $result.Error = "$($_.Exception.Message)"
    }

    return $result
}

# ---------------------------------------------------------------- State files

function Get-OpenPathVmInternetDataPath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,

        [string]$OpenPathRoot = ''
    )

    if (-not $OpenPathRoot) {
        if (Get-Command -Name Resolve-OpenPathWindowsRoot -ErrorAction SilentlyContinue) {
            $OpenPathRoot = Resolve-OpenPathWindowsRoot
        }
        else {
            $OpenPathRoot = 'C:\OpenPath'
        }
    }
    return "$($OpenPathRoot.TrimEnd('\', '/'))\data\$Name"
}

function Get-OpenPathVmUsbStatePath {
    param([string]$OpenPathRoot = '')
    return (Get-OpenPathVmInternetDataPath -Name 'vm-usb-drivers.json' -OpenPathRoot $OpenPathRoot)
}

function Get-OpenPathVmInternetStatePath {
    param([string]$OpenPathRoot = '')
    return (Get-OpenPathVmInternetDataPath -Name 'vm-internet-state.json' -OpenPathRoot $OpenPathRoot)
}

function Get-OpenPathVmUsbRefusalPath {
    param([string]$OpenPathRoot = '')
    return (Get-OpenPathVmInternetDataPath -Name 'vm-usb-refusal.json' -OpenPathRoot $OpenPathRoot)
}

function Save-OpenPathVmInternetPosture {
    # Writes the posture only when it changes. Returns $true when it did.
    param(
        [AllowEmptyString()]
        [string]$Posture = '',

        [string]$OpenPathRoot = ''
    )

    $path = Get-OpenPathVmInternetStatePath -OpenPathRoot $OpenPathRoot
    $exists = Test-Path -LiteralPath $path
    $previous = ''
    if ($exists) {
        try { $previous = [string](Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json).posture }
        catch { $previous = '' }
    }
    if ($previous -eq $Posture -and ($Posture -or -not $exists)) { return $false }

    try {
        if (-not $Posture) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        }
        else {
            $json = [pscustomobject]@{ posture = $Posture } | ConvertTo-Json
            Write-OpenPathAtomicTextFile -Path $path -Content ([string][char]0xFEFF + $json)
        }
    }
    catch {
        Write-OpenPathVmInternetLog "Could not save the virtual machine Internet state: $_" -Level WARN
        return $false
    }
    return $true
}

# ---------------------------------------------------------------- USB drivers

function Get-OpenPathVmUsbDriverCatalog {
    # VBoxUSBMon loads at boot; VBoxUSB only exists after the first captured device.
    return @(
        [pscustomobject]@{ Name = 'VBoxUSBMon'; NormalStart = 'system' }
        [pscustomobject]@{ Name = 'VBoxUSB'; NormalStart = 'demand' }
    )
}

function Get-OpenPathVmUsbDriverStartValue {
    # The registry Start value, or $null when the driver does not exist.
    param([Parameter(Mandatory = $true)][string]$Name)

    try {
        return (Get-ItemProperty -LiteralPath "HKLM:\SYSTEM\CurrentControlSet\Services\$Name" -Name Start -ErrorAction Stop).Start
    }
    catch {
        return $null
    }
}

function Get-OpenPathVmUsbDriverRunState {
    # CIM state ('Running', 'Stopped', 'Stop Pending'...): an enum string, not localized.
    param([Parameter(Mandatory = $true)][string]$Name)

    try {
        return [string](Get-CimInstance -ClassName Win32_SystemDriver -Filter "Name='$Name'" -ErrorAction Stop).State
    }
    catch {
        return ''
    }
}

function Invoke-OpenPathServiceControl {
    # Runs sc.exe and returns its exit code. The service database only learns a new start
    # type through it; editing the registry would need a reboot.
    param([Parameter(Mandatory = $true)][string[]]$Arguments)

    try {
        & (Join-Path $env:SystemRoot 'System32\sc.exe') @Arguments | Out-Null
        return $LASTEXITCODE
    }
    catch {
        return 1
    }
}

function Get-OpenPathVmUsbDriverState {
    <#
    .SYNOPSIS
        Start type and run state of the VirtualBox USB drivers.
    #>
    $startNames = @{ 0 = 'boot'; 1 = 'system'; 2 = 'auto'; 3 = 'demand'; 4 = 'disabled' }

    return @(foreach ($driver in @(Get-OpenPathVmUsbDriverCatalog)) {
            $value = Get-OpenPathVmUsbDriverStartValue -Name $driver.Name
            $exists = $null -ne $value
            [pscustomobject]@{
                Name = $driver.Name
                Exists = $exists
                Start = $(if ($exists -and $startNames.ContainsKey([int]$value)) { $startNames[[int]$value] } else { '' })
                State = $(if ($exists) { Get-OpenPathVmUsbDriverRunState -Name $driver.Name } else { '' })
                NormalStart = $driver.NormalStart
            }
        })
}

function Read-OpenPathVmUsbOriginalState {
    # The saved original start types. A damaged file still means "we disabled something".
    param([Parameter(Mandatory = $true)][string]$Path)

    $saved = [pscustomobject]@{ Exists = $false; Drivers = @{} }
    if (-not (Test-Path -LiteralPath $Path)) { return $saved }
    $saved.Exists = $true

    try {
        $payload = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
        foreach ($driver in @(Get-OpenPathVmUsbDriverCatalog)) {
            $property = $payload.drivers.PSObject.Properties[$driver.Name]
            if ($property -and [string]$property.Value -in @('boot', 'system', 'auto', 'demand')) {
                $saved.Drivers[$driver.Name] = [string]$property.Value
            }
        }
    }
    catch {
        Write-OpenPathVmInternetLog "Unreadable USB driver state at $Path; the usual start types will be used" -Level WARN
    }
    return $saved
}

function Set-OpenPathVmUsbDriverStart {
    # $true when the driver ends up with the requested start type.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][ValidateSet('boot', 'system', 'auto', 'demand', 'disabled')][string]$Start
    )

    if (-not $PSCmdlet.ShouldProcess($Name, "Set driver start type to $Start")) { return $false }
    $values = @{ boot = 0; system = 1; auto = 2; demand = 3; disabled = 4 }
    $null = Invoke-OpenPathServiceControl -Arguments @('config', $Name, 'start=', $Start)
    return ((Get-OpenPathVmUsbDriverStartValue -Name $Name) -eq $values[$Start])
}

function Set-OpenPathVmUsbState {
    <#
    .SYNOPSIS
        Disables the VirtualBox USB drivers, or puts them back as they were.
    .DESCRIPTION
        Blocking saves each original start type once, disables the drivers and asks the
        monitor to stop without waiting: it stays "stop pending" while VirtualBox is open,
        which is fine. Allowing restores the saved start types and starts the monitor once
        VirtualBox is closed; until then Pending is $true and the saved state is kept.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory = $true)]
        [bool]$Blocked,

        [string]$OpenPathRoot = ''
    )

    $result = [pscustomobject]@{ Success = $true; Pending = $false }
    if (-not $PSCmdlet.ShouldProcess('VirtualBox USB drivers', $(if ($Blocked) { 'Disable' } else { 'Restore' }))) { return $result }

    $path = Get-OpenPathVmUsbStatePath -OpenPathRoot $OpenPathRoot
    $saved = Read-OpenPathVmUsbOriginalState -Path $path
    if (-not $Blocked -and -not $saved.Exists) { return $result }

    $drivers = @(Get-OpenPathVmUsbDriverState | Where-Object { $_.Exists })

    if ($Blocked) {
        $added = $false
        foreach ($driver in $drivers) {
            if ($saved.Drivers.ContainsKey($driver.Name)) { continue }
            $original = $driver.Start
            if (-not $original -or $original -eq 'disabled') { $original = $driver.NormalStart }
            $saved.Drivers[$driver.Name] = $original
            $added = $true
        }

        # Gone since it was read: another run restored the drivers in the meantime.
        if ($added -or -not (Test-Path -LiteralPath $path)) {
            try {
                $payload = [pscustomobject]@{ version = 1; drivers = [pscustomobject]$saved.Drivers }
                $json = $payload | ConvertTo-Json -Depth 4
                Write-OpenPathAtomicTextFile -Path $path -Content ([string][char]0xFEFF + $json)
            }
            catch {
                # Without the original values the cut could not be undone.
                Write-Verbose "Could not save the USB driver state: $_"
                $result.Success = $false
                return $result
            }
        }

        foreach ($driver in $drivers) {
            if ($driver.Start -ne 'disabled' -and -not (Set-OpenPathVmUsbDriverStart -Name $driver.Name -Start 'disabled')) {
                $result.Success = $false
            }
            if ($driver.Name -eq 'VBoxUSBMon' -and $driver.State -eq 'Running') {
                $null = Invoke-OpenPathServiceControl -Arguments @('stop', $driver.Name)
            }
        }
        return $result
    }

    foreach ($driver in $drivers) {
        $original = $driver.NormalStart
        if ($saved.Drivers.ContainsKey($driver.Name)) { $original = $saved.Drivers[$driver.Name] }

        if ($driver.Start -ne $original -and -not (Set-OpenPathVmUsbDriverStart -Name $driver.Name -Start $original)) {
            $result.Success = $false
            $result.Pending = $true
            continue
        }

        if ($driver.Name -ne 'VBoxUSBMon' -or $original -eq 'demand' -or $driver.State -eq 'Running') { continue }

        $openProcesses = @(Get-OpenPathVmProcess -Name @('VirtualBox', 'VirtualBoxVM', 'VBoxHeadless', 'VBoxSVC'))
        if ($openProcesses.Count -eq 0 -and $driver.State -ne 'Stop Pending') {
            $null = Invoke-OpenPathServiceControl -Arguments @('start', $driver.Name)
        }
        if ((Get-OpenPathVmUsbDriverRunState -Name $driver.Name) -ne 'Running') { $result.Pending = $true }
    }

    if (-not $result.Pending) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
    }
    return $result
}

# ---------------------------------------------------------------- Captured USB adapters

function Get-OpenPathVmProcess {
    param([Parameter(Mandatory = $true)][string[]]$Name)

    return @(Get-Process -Name $Name -ErrorAction SilentlyContinue | ForEach-Object {
            [pscustomobject]@{ Name = $_.ProcessName; SessionId = $_.SessionId }
        })
}

function Get-OpenPathVmCapturedUsbDevice {
    <#
    .SYNOPSIS
        Devices currently handed to a virtual machine (the VirtualBox capture identity).
    #>
    if (@(Get-OpenPathVmProcess -Name @('VirtualBoxVM', 'VBoxHeadless')).Count -eq 0) { return @() }
    if (-not (Get-Command -Name Get-PnpDevice -ErrorAction SilentlyContinue)) { return @() }

    try {
        # A captured device in Error gives the guest no network, so it does not count.
        return @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object {
                [string]$_.InstanceId -like 'USB\VID_80EE&PID_CAFE*' -and [string]$_.Status -eq 'OK'
            })
    }
    catch {
        Write-OpenPathVmInternetLog "Could not list USB devices: $_" -Level WARN
        return @()
    }
}

function Invoke-OpenPathVBoxManage {
    # One VBoxManage command as the user of a session, inside the remaining time budget.
    # Returns the output, or $null when it did not succeed.
    param(
        [Parameter(Mandatory = $true)][int]$SessionId,
        [Parameter(Mandatory = $true)][string]$VBoxManage,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][System.Diagnostics.Stopwatch]$Watch,
        [Parameter(Mandatory = $true)][int]$TotalTimeoutSeconds,
        [Parameter(Mandatory = $true)][int]$CommandTimeoutSeconds
    )

    $left = [int][Math]::Ceiling($TotalTimeoutSeconds - $Watch.Elapsed.TotalSeconds)
    if ($left -le 0) { return $null }

    try {
        $run = Invoke-OpenPathSessionProcess -SessionId $SessionId -FilePath $VBoxManage -Arguments $Arguments `
            -TimeoutSeconds ([Math]::Min($left, $CommandTimeoutSeconds))
    }
    catch {
        Write-OpenPathVmInternetLog "VBoxManage failed in session ${SessionId}: $_" -Level WARN
        return $null
    }

    if (-not $run -or -not $run.Started -or $run.TimedOut -or $run.ExitCode -ne 0) { return $null }
    return [string]$run.Output
}

function Remove-OpenPathVmUsbCapture {
    <#
    .SYNOPSIS
        Takes back the USB devices handed to virtual machines.
    .DESCRIPTION
        Runs only VBoxManage.exe, as the user of each session that owns a virtual machine.
        Machine names are chosen by students and never reach a command line: only strict
        GUIDs do. Never throws; returns how many devices are still captured.

        One machine gets at most VmTimeoutSeconds, in a random order: otherwise a decoy that is
        always first could use up the whole time every minute.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [int]$TotalTimeoutSeconds = 20,
        [int]$VmTimeoutSeconds = 8,
        [int]$CommandTimeoutSeconds = 8
    )

    $guid = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
    $remaining = 0

    try {
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $remaining = @(Get-OpenPathVmCapturedUsbDevice).Count
        if ($remaining -eq 0) { return 0 }

        $folder = Get-OpenPathVirtualBoxInstallDir
        if (-not $folder) { return $remaining }
        $vboxManage = Join-Path $folder 'VBoxManage.exe'
        if (-not (Test-Path -LiteralPath $vboxManage -PathType Leaf)) { return $remaining }
        if (-not $PSCmdlet.ShouldProcess('Virtual machines', 'Detach captured USB devices')) { return $remaining }

        $command = @{ VBoxManage = $vboxManage; Watch = $watch; CommandTimeoutSeconds = $CommandTimeoutSeconds }
        $detached = 0
        $sessions = @(Get-OpenPathVmProcess -Name @('VirtualBoxVM', 'VBoxHeadless') |
                ForEach-Object { [int]$_.SessionId } | Sort-Object -Unique)

        $machines = @(foreach ($sessionId in $sessions) {
                $running = Invoke-OpenPathVBoxManage -SessionId $sessionId -Arguments @('list', 'runningvms') -TotalTimeoutSeconds $TotalTimeoutSeconds @command
                foreach ($line in @([string]$running -split "\r?\n")) {
                    if ($line -match "\{($guid)\}\s*$") { [pscustomobject]@{ SessionId = $sessionId; Id = $Matches[1] } }
                }
            })

        foreach ($machine in @($machines | Sort-Object { Get-Random })) {
            $limit = [int][Math]::Min($TotalTimeoutSeconds, [Math]::Ceiling($watch.Elapsed.TotalSeconds) + $VmTimeoutSeconds)
            $info = Invoke-OpenPathVBoxManage -SessionId $machine.SessionId -Arguments @('showvminfo', $machine.Id, '--machinereadable') -TotalTimeoutSeconds $limit @command
            # VirtualBox 7.2 calls it USBAttachActive1. Of its USBAttach* lines, only that one is a
            # bare GUID, so the rest of the name is left open. The quotes are required: a machine
            # description can hold lines like these, but VirtualBox escapes the quotes inside it.
            $usbIds = @(foreach ($line in @([string]$info -split "\r?\n")) {
                    if ($line -match "^USBAttach[A-Za-z]*\d+=`"($guid)`"\s*$") { $Matches[1] }
                })
            foreach ($usbId in @($usbIds | Sort-Object -Unique | Sort-Object { Get-Random })) {
                $done = Invoke-OpenPathVBoxManage -SessionId $machine.SessionId -Arguments @('controlvm', $machine.Id, 'usbdetach', $usbId) -TotalTimeoutSeconds $limit @command
                if ($null -ne $done) { $detached++ }
            }
        }

        # Windows needs a moment to see the returned device as itself again.
        $settleUntil = [Math]::Min($watch.Elapsed.TotalSeconds + 3, $TotalTimeoutSeconds)
        $remaining = @(Get-OpenPathVmCapturedUsbDevice).Count
        while ($detached -gt 0 -and $remaining -gt 0 -and $watch.Elapsed.TotalSeconds -lt $settleUntil) {
            Start-Sleep -Milliseconds 500
            $remaining = @(Get-OpenPathVmCapturedUsbDevice).Count
        }
    }
    catch {
        Write-OpenPathVmInternetLog "Could not take back USB devices from virtual machines: $_" -Level WARN
    }

    return $remaining
}

# ---------------------------------------------------------------- Machines that keep the adapter

function Get-OpenPathVmClosingNotice {
    # Text for the student. Escaped, because this file is ASCII.
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet('Warning', 'Closed')]
        [string]$Kind,

        [string]$Language = [System.Globalization.CultureInfo]::CurrentUICulture.TwoLetterISOLanguageName,

        [string]$BrandName = 'OpenPath'
    )

    if (-not (Get-Command -Name 'ConvertTo-OpenPathBrandName' -ErrorAction SilentlyContinue)) {
        $configModelPath = Join-Path $PSScriptRoot 'OpenPathConfig.Model.ps1'
        if (Test-Path -LiteralPath $configModelPath -PathType Leaf) {
            . $configModelPath
        }
    }
    $cleanBrandName = 'OpenPath'
    if (Get-Command -Name 'ConvertTo-OpenPathBrandName' -ErrorAction SilentlyContinue) {
        $cleanBrandName = ConvertTo-OpenPathBrandName -Name $BrandName
        if ([string]::IsNullOrEmpty($cleanBrandName)) { $cleanBrandName = 'OpenPath' }
    }

    $texts = @{
        'es-Warning' = 'Internet y USB de las m\u00e1quinas virtuales est\u00e1n cortados, pero una m\u00e1quina sigue usando un adaptador USB. Guarda tu trabajo: si no lo libera, las m\u00e1quinas virtuales abiertas se cerrar\u00e1n en un minuto.'
        'es-Closed'  = 'OpenPath ha cerrado las m\u00e1quinas virtuales porque una segu\u00eda usando un adaptador USB con Internet y USB cortados.'
        'en-Warning' = 'Internet and USB are cut for virtual machines, but a machine is still using a USB adapter. Save your work: if it does not release the adapter, the open virtual machines will be closed in one minute.'
        'en-Closed'  = 'OpenPath closed the virtual machines because one was still using a USB adapter while Internet and USB were cut.'
    }
    $name = $(if ($Language -eq 'es') { 'es' } else { 'en' })
    $text = [regex]::Unescape($texts["$name-$Kind"])
    if ($Kind -eq 'Closed' -and $text.StartsWith('OpenPath', [System.StringComparison]::Ordinal)) {
        $text = $cleanBrandName + $text.Substring(8)
    }
    return $text
}

function Stop-OpenPathVmProcess {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory = $true)][string[]]$Name)

    if (-not $PSCmdlet.ShouldProcess(($Name -join ', '), 'Close')) { return }
    # One machine is several processes, and closing one can end the others meanwhile.
    Get-Process -Name $Name -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
    # Not Wait-Process: it returns at once for the protected processes of VirtualBox.
    for ($attempt = 0; $attempt -lt 25; $attempt++) {
        if (@(Get-Process -Name $Name -ErrorAction SilentlyContinue).Count -eq 0) { return }
        Start-Sleep -Milliseconds 200
    }
    throw 'a virtual machine is still running'
}

function Send-OpenPathVmClosingNotice {
    # One notice per session with an open machine. Session 0 has no screen.
    param(
        [Parameter(Mandatory = $true)][string]$Kind,
        [AllowEmptyCollection()][int[]]$SessionId = @()
    )

    $brandName = 'OpenPath'
    try {
        if (Get-Command -Name 'Get-OpenPathConfig' -ErrorAction SilentlyContinue) {
            $savedConfig = Get-OpenPathConfig
            if ($null -ne $savedConfig) {
                if (-not (Get-Command -Name 'Get-OpenPathBrandName' -ErrorAction SilentlyContinue)) {
                    $configModelPath = Join-Path $PSScriptRoot 'OpenPathConfig.Model.ps1'
                    if (Test-Path -LiteralPath $configModelPath -PathType Leaf) {
                        . $configModelPath
                    }
                }
                if (Get-Command -Name 'Get-OpenPathBrandName' -ErrorAction SilentlyContinue) {
                    $brandName = Get-OpenPathBrandName -Config $savedConfig
                }
            }
        }
    }
    catch {
        $brandName = 'OpenPath'
    }

    $message = Get-OpenPathVmClosingNotice -Kind $Kind -BrandName $brandName
    # Windows shows one message at a time: the warning must be gone when the next one arrives.
    $seconds = $(if ($Kind -eq 'Warning') { 45 } else { 120 })
    foreach ($id in @($SessionId | Where-Object { $_ -gt 0 })) {
        if (-not (Send-OpenPathSessionMessage -SessionId $id -Message $message -Title $brandName -TimeoutSeconds $seconds)) {
            Write-OpenPathVmInternetLog "Could not show the virtual machine notice in session $id" -Level WARN
        }
    }
}

function Get-OpenPathVmInternetClock {
    return [DateTime]::UtcNow
}

function Test-OpenPathVmInternetJustAllowed {
    # $true when an update stored a permission after this run read the setting.
    try {
        $decision = Get-OpenPathVmInternetDecision -Config (Get-OpenPathConfig) -ProtectionActive $true -Now (Get-OpenPathVmInternetClock)
        return (-not $decision.Blocked)
    }
    catch {
        return $false
    }
}

function Resolve-OpenPathVmUsbRefusal {
    <#
    .SYNOPSIS
        Closes the virtual machines when a USB device is not given back.
    .DESCRIPTION
        A student can freeze the VirtualBox service, and then nothing can take back an
        adapter that was handed over while it was allowed. Closing the machine does. The
        first run only notes the time, one a minute later shows a notice, and the one after
        that closes. Counts time and not runs, because the update cycle and the watchdog can
        run within seconds of each other. Returns how many devices are still captured.
    #>
    param([Parameter(Mandatory = $true)][int]$Captured)

    # Shorter than the minute between watchdog runs, which start a little early or late.
    $almostOneMinute = 50
    # The computer slept, or its clock moved: nobody has the notice in front any more.
    $oldNotice = 300
    $path = Get-OpenPathVmUsbRefusalPath
    if ($Captured -le 0) {
        Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        return 0
    }

    try {
        $since = $null
        $warnedAt = $null
        if (Test-Path -LiteralPath $path) {
            try {
                $saved = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
                $since = ConvertTo-OpenPathVmInternetUtcDate -Value $saved.since
                $warnedAt = ConvertTo-OpenPathVmInternetUtcDate -Value $saved.warnedAt
            }
            catch { $since = $null }
        }
        # Read after the file, so that a time saved by another run is never in the future: a
        # student who delays one run must not be able to restart the count.
        $Now = Get-OpenPathVmInternetClock
        if ($null -eq $since -or $since -gt $Now -or ($null -ne $warnedAt -and $warnedAt -gt $Now)) {
            $since = $null
            $warnedAt = $null
        }
        if ($null -ne $warnedAt -and ($Now - $warnedAt).TotalSeconds -gt $oldNotice) { $warnedAt = $null }

        $programs = @('VirtualBoxVM', 'VBoxHeadless')
        if ($null -ne $warnedAt) {
            if (($Now - $warnedAt).TotalSeconds -lt $almostOneMinute -or (Test-OpenPathVmInternetJustAllowed)) { return $Captured }
            $sessions = @(Get-OpenPathVmProcess -Name $programs | ForEach-Object { [int]$_.SessionId } | Sort-Object -Unique)
            Stop-OpenPathVmProcess -Name $programs -Confirm:$false
            Write-OpenPathVmInternetLog 'Virtual machines closed: a USB device was not given back' -Level WARN
            Send-OpenPathVmClosingNotice -Kind Closed -SessionId $sessions
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            return @(Get-OpenPathVmCapturedUsbDevice).Count
        }

        if ($null -ne $since -and ($Now - $since).TotalSeconds -lt $almostOneMinute) { return $Captured }
        $format = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        $culture = [System.Globalization.CultureInfo]::InvariantCulture
        $state = [ordered]@{ since = $Now.ToString($format, $culture) }
        if ($null -ne $since) {
            $state.since = $since.ToString($format, $culture)
            $state.warnedAt = $Now.ToString($format, $culture)
        }
        Write-OpenPathAtomicTextFile -Path $path -Content ([string][char]0xFEFF + ([pscustomobject]$state | ConvertTo-Json))
        if ($null -ne $since) {
            Write-OpenPathVmInternetLog 'A virtual machine does not give back a USB device; it will be closed in one minute' -Level WARN
            $sessions = @(Get-OpenPathVmProcess -Name $programs | ForEach-Object { [int]$_.SessionId } | Sort-Object -Unique)
            Send-OpenPathVmClosingNotice -Kind Warning -SessionId $sessions
        }
    }
    catch {
        Write-OpenPathVmInternetLog "Could not close a virtual machine that keeps a USB device: $_" -Level WARN
    }
    return $Captured
}

# ---------------------------------------------------------------- Reconciler

function Invoke-OpenPathVmInternetExclusive {
    <#
    .SYNOPSIS
        Runs an action after any other run that changes the virtual machine rules and drivers.
    .DESCRIPTION
        The update cycle and the minute watchdog can both apply the setting. Without turns, an
        old setting could be applied after a new one. It waits for its turn at most
        TimeoutMilliseconds and then runs anyway: a student program that holds the lock must
        not be able to stop a cut. This lock is always the innermost one. A call from inside
        the action of another one does not wait again.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 600000)]
        [int]$TimeoutMilliseconds = 20000,

        [Parameter(Mandatory = $true)]
        [scriptblock]$Action
    )

    if ($script:OpenPathVmInternetTurn) { return (& $Action) }

    $lockHandle = $null
    try {
        if (-not (Get-Command -Name 'Enter-OpenPathEndpointLock' -ErrorAction SilentlyContinue)) {
            $locksLeaf = Join-Path $PSScriptRoot 'EndpointLocks.ps1'
            if (Test-Path -LiteralPath $locksLeaf -PathType Leaf) {
                . $locksLeaf
            }
        }

        $lockHandle = Enter-OpenPathEndpointLock -Lock VmInternet -TimeoutMilliseconds $TimeoutMilliseconds
        if (-not $lockHandle.Acquired) {
            Write-OpenPathVmInternetLog 'Virtual machine Internet: another program holds the lock; continuing without it' -Level WARN
        }
        $script:OpenPathVmInternetTurn = $true
        & $Action
    }
    finally {
        $script:OpenPathVmInternetTurn = $false
        Exit-OpenPathEndpointLock -Handle $lockHandle
    }
}

function Invoke-OpenPathVmInternetDecision {
    # Makes rules, drivers and captured devices match the decision, and stores the posture.
    param(
        [AllowNull()][object]$Config,
        [Parameter(Mandatory = $true)][object]$Decision
    )

    $posture = ''
    $detail = $Decision.Reason
    if (-not $Decision.Blocked) { $null = Resolve-OpenPathVmUsbRefusal -Captured 0 }
    if (-not $Decision.Configured -or -not (Get-OpenPathVirtualBoxInstallDir)) {
        $null = Update-OpenPathVmInternetFirewallRules -Expected @()
        $null = Set-OpenPathVmUsbState -Blocked $false
        if ($Decision.Configured) {
            $posture = 'none'
            $detail = 'VirtualBox is not installed'
        }
    }
    elseif ($Decision.Blocked) {
        $firewallEnabled = -not ($Config.PSObject.Properties['enableFirewall'] -and -not [bool]$Config.enableFirewall)
        $expected = @()
        $ruleFailure = 'the firewall is disabled in the configuration'
        if ($firewallEnabled) {
            $programs = @(Get-OpenPathVmNetworkPrograms)
            $expected = @(Get-OpenPathVmInternetFirewallRules -Programs $programs -RulePrefix (Get-OpenPathVmInternetRulePrefix))
            $ruleFailure = $(if ($expected.Count -eq 0) { 'no VirtualBox program was found' } else { '' })
        }
        $rules = Update-OpenPathVmInternetFirewallRules -Expected $expected
        if (-not $rules.Success) { $ruleFailure = $rules.Error }

        $usb = Set-OpenPathVmUsbState -Blocked $true
        $captured = Resolve-OpenPathVmUsbRefusal -Captured (Remove-OpenPathVmUsbCapture)

        if ($ruleFailure) {
            $posture = 'failed'
            $detail = $ruleFailure
        }
        elseif ($captured -gt 0 -or -not $usb.Success) {
            $posture = 'pending'
            $detail = $(if ($captured -gt 0) { "$captured USB device(s) still captured" } else { 'a USB driver could not be disabled' })
        }
        else {
            $posture = 'blocked'
        }
    }
    else {
        $rules = Update-OpenPathVmInternetFirewallRules -Expected @()
        $null = Set-OpenPathVmUsbState -Blocked $false
        if ($rules.Success) {
            $posture = 'allowed'
        }
        else {
            # Still cut although it should not be: report what is true, not what was asked.
            $posture = 'blocked'
            $detail = $rules.Error
        }
    }

    if (Save-OpenPathVmInternetPosture -Posture $posture) {
        $level = $(if ($posture -in @('failed', 'pending') -or ($posture -eq 'blocked' -and -not $Decision.Blocked)) { 'WARN' } else { 'INFO' })
        $shown = $(if ($posture) { $posture } else { 'not managed' })
        Write-OpenPathVmInternetLog "Virtual machine Internet: $shown ($detail)" -Level $level
    }

    return [pscustomobject]@{ Posture = $posture; Reason = $detail }
}

function Sync-OpenPathVmInternetState {
    <#
    .SYNOPSIS
        Applies the virtual machine Internet setting to this computer.
    .DESCRIPTION
        Safe to run every minute: it only changes what differs, and logs when the posture
        changes. Returns Posture ('' when the setting is absent, else blocked, allowed,
        none, pending or failed) and the decision Reason.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [AllowNull()]
        [object]$Config,

        [bool]$ProtectionActive,

        [DateTime]$Now = [DateTime]::UtcNow
    )

    $decision = Get-OpenPathVmInternetDecision -Config $Config -ProtectionActive $ProtectionActive -Now $Now
    if (-not $PSCmdlet.ShouldProcess('Virtual machines', 'Apply Internet setting')) {
        return [pscustomobject]@{ Posture = ''; Reason = $decision.Reason }
    }

    return Invoke-OpenPathVmInternetExclusive -Action {
        Invoke-OpenPathVmInternetDecision -Config $Config -Decision $decision
    }
}

function Restore-OpenPathVmInternet {
    <#
    .SYNOPSIS
        Removes the virtual machine rules and puts the USB drivers back. For uninstall.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [string]$OpenPathRoot = ''
    )

    if (-not $PSCmdlet.ShouldProcess('Virtual machines', 'Restore Internet and USB access')) { return }

    Invoke-OpenPathVmInternetExclusive -Action {
        try {
            $rules = Update-OpenPathVmInternetFirewallRules -Expected @()
            if (-not $rules.Success) {
                Write-OpenPathVmInternetLog "Could not remove the virtual machine firewall rules: $($rules.Error)" -Level WARN
            }
        }
        catch {
            Write-OpenPathVmInternetLog "Could not remove the virtual machine firewall rules: $_" -Level WARN
        }

        try {
            $null = Set-OpenPathVmUsbState -Blocked $false -OpenPathRoot $OpenPathRoot
        }
        catch {
            Write-OpenPathVmInternetLog "Could not restore the VirtualBox USB drivers: $_" -Level WARN
        }

        foreach ($path in @((Get-OpenPathVmInternetStatePath -OpenPathRoot $OpenPathRoot), (Get-OpenPathVmUsbRefusalPath -OpenPathRoot $OpenPathRoot))) {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }
}
