# Cleanup artifacts: shared, dependency-free leaf that removes hosts valve
# blocks, DNS failure-mode artifacts, browser policy files, registry keys and
# policy-store entries. It defines every OpenPath helper it calls and never
# logs; callers choose their error policy. Dot-sourced by Installer.Cleanup.ps1
# and Uninstall-OpenPath.ps1.

function Remove-OpenPathControlPlaneHostsValveBlock {
    <#
    .SYNOPSIS
        Removes OpenPath control-plane valve blocks from the hosts file.
    .DESCRIPTION
        Preserves the file's Latin-1 bytes and line endings, rewrites only when
        a block was removed, and captures read/write failures in Error.
    #>
    param([string]$HostsPath = '')

    if ([string]::IsNullOrWhiteSpace($HostsPath)) {
        $systemRoot = [string]$env:SystemRoot
        if ([string]::IsNullOrWhiteSpace($systemRoot)) { $systemRoot = 'C:\Windows' }
        $HostsPath = "$systemRoot\System32\drivers\etc\hosts"
    }

    $result = [PSCustomObject]@{
        HostsPath = [string]$HostsPath
        Changed = $false
        Error = ''
    }

    try {
        if (-not (Test-Path -LiteralPath $HostsPath)) { return $result }

        $encoding = [System.Text.Encoding]::GetEncoding(28591)
        $text = $encoding.GetString([System.IO.File]::ReadAllBytes($HostsPath))
        $beginMarker = '# BEGIN OpenPath control-plane valve'
        $endMarker = '# END OpenPath control-plane valve'
        $changed = $false
        while ($true) {
            $startIndex = $text.IndexOf($beginMarker, [System.StringComparison]::Ordinal)
            if ($startIndex -lt 0) { break }
            $endIndex = $text.IndexOf($endMarker, $startIndex, [System.StringComparison]::Ordinal)
            if ($endIndex -lt 0) { break }
            $endIndex += $endMarker.Length
            if ($endIndex -lt $text.Length -and $text[$endIndex] -eq "`r") { $endIndex++ }
            if ($endIndex -lt $text.Length -and $text[$endIndex] -eq "`n") { $endIndex++ }
            if ($startIndex -ge 2 -and $text.Substring($startIndex - 2, 2) -eq "`r`n") {
                $startIndex -= 2
            }
            elseif ($startIndex -ge 1 -and $text[$startIndex - 1] -eq "`n") {
                $startIndex -= 1
            }
            $text = $text.Remove($startIndex, $endIndex - $startIndex)
            $changed = $true
        }
        if ($changed) {
            [System.IO.File]::WriteAllBytes($HostsPath, $encoding.GetBytes($text))
            $result.Changed = $true
        }
    }
    catch {
        $result.Error = [string]$_
    }

    return $result
}

function Remove-OpenPathDnsEngineRecord {
    <#
    .SYNOPSIS
        Removes the DNS engine record and the openpathd state file.
    .DESCRIPTION
        Without them the install reads as Acrylic. Only for callers that have removed
        openpathd: a running engine needs both.
    #>
    param([Parameter(Mandatory = $true)][string]$OpenPathRoot)

    foreach ($relativePath in @('data\dns-engine.json', 'data\openpathd-state.json')) {
        $path = Join-Path $OpenPathRoot $relativePath
        if (Test-Path -LiteralPath $path) {
            Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        }
    }
}

function Remove-OpenPathDnsFailureCleanupArtifacts {
    <#
    .SYNOPSIS
        Removes the hosts valve block and the DNS failure-mode state/cache files.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$OpenPathRoot,
        [string]$HostsPath = ''
    )

    $hostsResult = Remove-OpenPathControlPlaneHostsValveBlock -HostsPath $HostsPath
    $removedPaths = [System.Collections.Generic.List[string]]::new()

    foreach ($relativePath in @(
            'data\dns-failure-mode.json',
            'data\dns-failure-mode-public.json',
            'data\captive-portal-public.json',
            'data\control-plane-dns-cache.json',
            'data\acrylic-repair-state.json'
        )) {
        $artifactPath = Join-Path $OpenPathRoot $relativePath
        if (Test-Path -LiteralPath $artifactPath) {
            Remove-Item -LiteralPath $artifactPath -Force -ErrorAction SilentlyContinue
            $removedPaths.Add($artifactPath)
        }
    }

    $acrylicCachePath = Join-Path $OpenPathRoot 'data\cache\acrylic'
    if (Test-Path -LiteralPath $acrylicCachePath) {
        Remove-Item -LiteralPath $acrylicCachePath -Recurse -Force -ErrorAction SilentlyContinue
        $removedPaths.Add($acrylicCachePath)
    }
    $studentRoot = Join-Path $OpenPathRoot 'student'
    if (Test-Path -LiteralPath $studentRoot) {
        Remove-Item -LiteralPath $studentRoot -Recurse -Force -ErrorAction SilentlyContinue
        $removedPaths.Add($studentRoot)
    }
    $trayRoot = Join-Path $OpenPathRoot 'tray'
    if (Test-Path -LiteralPath $trayRoot) {
        Remove-Item -LiteralPath $trayRoot -Recurse -Force -ErrorAction SilentlyContinue
        $removedPaths.Add($trayRoot)
    }
    try {
        if (Get-Command -Name 'Remove-ItemProperty' -ErrorAction SilentlyContinue) {
            Remove-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -Name 'OpenPathTray' -Force -ErrorAction SilentlyContinue
        }
    }
    catch { }

    return [PSCustomObject]@{
        HostsPath = [string]$hostsResult.HostsPath
        HostsChanged = [bool]$hostsResult.Changed
        HostsError = [string]$hostsResult.Error
        RemovedPaths = [string[]]@($removedPaths)
    }
}

function Get-OpenPathFirefoxDistributionPolicyPaths {
    <#
    .SYNOPSIS
        Returns the Firefox distribution policy file paths.
    #>
    return @(
        "$env:ProgramFiles\Mozilla Firefox\distribution\policies.json",
        "${env:ProgramFiles(x86)}\Mozilla Firefox\distribution\policies.json"
    )
}

function Get-OpenPathFirefoxNativeHostRegistryPaths {
    <#
    .SYNOPSIS
        Returns the Firefox native messaging host registry keys.
    #>
    return @(
        'HKLM\SOFTWARE\Mozilla\NativeMessagingHosts\whitelist_native_host',
        'HKLM\SOFTWARE\WOW6432Node\Mozilla\NativeMessagingHosts\whitelist_native_host'
    )
}

function Get-OpenPathChromiumFallbackPolicyRegistryPaths {
    <#
    .SYNOPSIS
        Returns the Chromium policy registry keys removed when the store is unavailable.
    #>
    return @(
        'HKLM:\SOFTWARE\Policies\Google\Chrome\URLBlocklist',
        'HKLM:\SOFTWARE\Policies\Microsoft\Edge\URLBlocklist',
        'HKLM:\SOFTWARE\Policies\Google\Chrome\ExtensionInstallForcelist',
        'HKLM:\SOFTWARE\Policies\Microsoft\Edge\ExtensionInstallForcelist'
    )
}

function ConvertTo-OpenPathCleanupRegistryProviderPath {
    <#
    .SYNOPSIS
        Normalizes an HKLM registry path to the Registry:: provider form.
    #>
    param([string]$RegistryPath)

    if ($RegistryPath -match '^HKLM:\\') {
        return "Registry::HKEY_LOCAL_MACHINE\$($RegistryPath.Substring(6))"
    }
    if ($RegistryPath -match '^HKLM\\') {
        return "Registry::HKEY_LOCAL_MACHINE\$($RegistryPath.Substring(5))"
    }

    throw "Unsupported registry hive path: $RegistryPath"
}

function Remove-OpenPathFirefoxDistributionPolicies {
    <#
    .SYNOPSIS
        Removes the Firefox distribution policy files.
    .DESCRIPTION
        With OnError Continue every path is attempted and failures are collected;
        with OnError Stop the first removal failure ends the sweep.
    #>
    param([ValidateSet('Continue', 'Stop')][string]$OnError = 'Continue')

    $removedPaths = [System.Collections.Generic.List[string]]::new()
    $errors = [System.Collections.Generic.List[string]]::new()

    foreach ($path in @(Get-OpenPathFirefoxDistributionPolicyPaths)) {
        if (-not $path) { continue }
        try {
            if (Test-Path -LiteralPath $path) {
                Remove-Item -LiteralPath $path -Force -ErrorAction Stop
                $removedPaths.Add($path)
            }
        }
        catch {
            $errors.Add([string]$_)
            if ($OnError -eq 'Stop') { break }
        }
    }

    return [PSCustomObject]@{
        RemovedPaths = [string[]]@($removedPaths)
        Errors = [string[]]@($errors)
    }
}

function Invoke-OpenPathBrowserPolicyStoreCleanup {
    <#
    .SYNOPSIS
        Removes browser policies through the policy store, with Firefox-only fallback.
    .DESCRIPTION
        Calls Remove-BrowserPolicy when available (asking for -PassThru only when
        requested and supported). When the store command is unavailable and
        AllowFirefoxOnlyFallback is set, calls
        Remove-OpenPathFirefoxMachineExtensionPolicy instead. Errors are captured
        in the result instead of thrown.
    #>
    param(
        [switch]$AllowFirefoxOnlyFallback,
        [switch]$PassThru
    )

    $result = [PSCustomObject]@{
        StoreAvailable = $false
        StoreSucceeded = $false
        StoreResult = $null
        StoreError = ''
        FirefoxFallbackUsed = $false
        FirefoxFallbackRemoved = $false
        FirefoxFallbackError = ''
    }

    $browserPolicyCommand = Get-Command -Name 'Remove-BrowserPolicy' -ErrorAction SilentlyContinue
    if ($browserPolicyCommand) {
        $result.StoreAvailable = $true
        try {
            if ($PassThru -and $browserPolicyCommand.Parameters.ContainsKey('PassThru')) {
                $result.StoreResult = Remove-BrowserPolicy -PassThru
            }
            else {
                Remove-BrowserPolicy | Out-Null
            }
            $result.StoreSucceeded = $true
        }
        catch {
            $result.StoreError = [string]$_
        }
        return $result
    }

    if ($AllowFirefoxOnlyFallback -and (Get-Command -Name 'Remove-OpenPathFirefoxMachineExtensionPolicy' -ErrorAction SilentlyContinue)) {
        $result.FirefoxFallbackUsed = $true
        try {
            $result.FirefoxFallbackRemoved = [bool](Remove-OpenPathFirefoxMachineExtensionPolicy)
        }
        catch {
            $result.FirefoxFallbackError = [string]$_
        }
    }

    return $result
}
