# Runs the real Network module against a real VirtualBox, so that a renamed
# bridge filter or program turns CI red. Installs VirtualBox (and leaves it
# installed), briefly unbinds its filter from the network cards and restores it.
# Needs an elevated shell on a disposable machine without C:\OpenPath.
#
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File <this>            pinned version
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File <this> -Latest    latest stable

#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [switch]$Latest,
    [switch]$DownloadOnly,
    [string]$DownloadDirectory = (Join-Path $env:TEMP 'openpath-virtualbox')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version 2

# A job that caches the installer keys it by this hash (VIRTUALBOX_SHA256).
$PinnedVersion = '7.2.10'
$PinnedFile = 'VirtualBox-7.2.10-174163-Win.exe'
$PinnedSha256 = 'f4750f6f64c44df03ee2921de77e63c30e84e03a3aad07fd00f292265ff164c7'
$DownloadRoot = 'https://download.virtualbox.org/virtualbox'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..')).Path
$OpenPathRoot = 'C:\OpenPath'
# The product's fixed snapshot location.
$SnapshotPath = Join-Path $OpenPathRoot 'data\original-bridge-filters.json'
$failures = New-Object System.Collections.ArrayList

function Get-VirtualBoxRelease {
    if (-not $Latest) {
        return [pscustomobject]@{ Version = $PinnedVersion; File = $PinnedFile; Sha256 = $PinnedSha256 }
    }
    $client = New-Object Net.WebClient
    $version = $client.DownloadString("$DownloadRoot/LATEST-STABLE.TXT").Trim()
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Unexpected LATEST-STABLE.TXT content: '$version'" }
    $sums = $client.DownloadString("$DownloadRoot/$version/SHA256SUMS")
    $pattern = '(?m)^([0-9a-fA-F]{64}) \*?(VirtualBox-' + [regex]::Escape($version) + '-\d+-Win\.exe)\s*$'
    if ($sums -notmatch $pattern) { throw "SHA256SUMS of $version lists no Windows installer" }
    return [pscustomobject]@{ Version = $version; File = $Matches[2]; Sha256 = $Matches[1].ToLowerInvariant() }
}

function Get-VirtualBoxInstallDirectory {
    $key = Get-ItemProperty 'HKLM:\SOFTWARE\Oracle\VirtualBox' -ErrorAction SilentlyContinue
    if ($key -and $key.PSObject.Properties['InstallDir']) { return [string]$key.InstallDir }
    return ''
}

function Get-InstalledVirtualBoxVersion {
    $directory = Get-VirtualBoxInstallDirectory
    if (-not $directory) { return '' }
    $manage = Join-Path $directory 'VBoxManage.exe'
    if (-not (Test-Path $manage)) { return '' }
    # "7.2.10r174163"
    return (([string](& $manage --version | Select-Object -Last 1)) -split 'r')[0].Trim()
}

function Save-VirtualBoxInstaller {
    param([object]$Release)

    New-Item -ItemType Directory -Path $DownloadDirectory -Force | Out-Null
    $path = Join-Path $DownloadDirectory $Release.File
    if ((Test-Path $path) -and (Get-FileHash $path -Algorithm SHA256).Hash -ieq $Release.Sha256) {
        Write-Host "Using downloaded installer $path"
        return $path
    }
    for ($attempt = 1; ; $attempt++) {
        try {
            (New-Object Net.WebClient).DownloadFile("$DownloadRoot/$($Release.Version)/$($Release.File)", $path)
            break
        }
        catch {
            if ($attempt -ge 3) { throw }
            Write-Host "Download attempt $attempt failed: $_"
            Start-Sleep -Seconds (30 * $attempt)
        }
    }
    $actual = (Get-FileHash $path -Algorithm SHA256).Hash
    if ($actual -ine $Release.Sha256) {
        Remove-Item $path -Force
        throw "Refusing $($Release.File): SHA256 is $actual, expected $($Release.Sha256)"
    }
    return $path
}

function Install-VisualCppRuntime {
    # VirtualBox 7 refuses to install without it.
    $key = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\x64' -ErrorAction SilentlyContinue
    if ($key -and $key.PSObject.Properties['Installed'] -and $key.Installed -eq 1) { return }

    $path = Join-Path $DownloadDirectory 'vc_redist.x64.exe'
    (New-Object Net.WebClient).DownloadFile('https://aka.ms/vs/17/release/vc_redist.x64.exe', $path)
    $signature = Get-AuthenticodeSignature $path
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') {
        throw "vc_redist.x64.exe signature is not a valid Microsoft one: $($signature.Status)"
    }
    $process = Start-Process $path -ArgumentList '/install /quiet /norestart' -PassThru -Wait
    if (@(0, 1638, 3010) -notcontains $process.ExitCode) { throw "vc_redist exit code $($process.ExitCode)" }
}

function Test-OracleSigner {
    # One attribute per line, so the organisation is compared whole. Windows
    # quotes it because of the comma: O="Oracle America, Inc."
    param([System.Security.Cryptography.X509Certificates.X500DistinguishedName]$Subject)

    $flags = [System.Security.Cryptography.X509Certificates.X500DistinguishedNameFlags]::UseNewLines
    return [bool](@($Subject.Decode($flags) -split '\r?\n') -match '^O="?Oracle (America, Inc\.|Corporation)"?$')
}

function Install-VirtualBox {
    param([string]$Installer)

    $signature = Get-AuthenticodeSignature $Installer
    if ($signature.Status -ne 'Valid' -or -not (Test-OracleSigner $signature.SignerCertificate.SubjectName)) {
        $subject = if ($signature.SignerCertificate) { $signature.SignerCertificate.Subject } else { 'none' }
        throw "Installer signature is not a valid Oracle one: $($signature.Status), signer $subject"
    }
    Install-VisualCppRuntime

    # Trust the driver signer for the duration of the silent install: no prompt.
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('TrustedPublisher', 'LocalMachine')
    $store.Open('ReadWrite')
    $certificate = $signature.SignerCertificate
    $alreadyTrusted = $store.Certificates.Contains($certificate)
    try {
        if (-not $alreadyTrusted) { $store.Add($certificate) }

        # "--silent" alone fails without a log when run as SYSTEM: extract and use msiexec.
        $extracted = Join-Path $DownloadDirectory 'extracted'
        if (Test-Path $extracted) { Remove-Item $extracted -Recurse -Force }
        Start-Process $Installer -ArgumentList "--extract --path `"$extracted`" --silent" -Wait
        $msi = Get-ChildItem $extracted -Recurse -Filter '*amd64.msi' | Select-Object -First 1
        if (-not $msi) { throw "No amd64 msi inside $Installer" }

        # Application, USB and bridged networking only: no host-only adapter, no Python.
        $log = Join-Path $DownloadDirectory 'virtualbox-msi.log'
        $arguments = "/i `"$($msi.FullName)`" /qn /norestart /l*v `"$log`" " +
            'ADDLOCAL=VBoxApplication,VBoxUSB,VBoxNetwork,VBoxNetworkFlt ' +
            'VBOX_INSTALLDESKTOPSHORTCUT=0 VBOX_INSTALLSTARTMENUENTRIES=0 VBOX_REGISTERFILEEXTENSIONS=0 VBOX_START=0'
        $process = Start-Process msiexec.exe -ArgumentList $arguments -PassThru -Wait
        Write-Host "msiexec exit code $($process.ExitCode)"
        if (@(0, 3010) -notcontains $process.ExitCode) {
            if (Test-Path $log) {
                Write-Host '--- end of the msi log ---'
                Get-Content $log -Tail 120 | ForEach-Object { Write-Host $_ }
            }
            throw "VirtualBox installation failed with exit code $($process.ExitCode)"
        }
    }
    finally {
        if (-not $alreadyTrusted) { $store.Remove($certificate) }
        $store.Close()
    }
}

function Get-RealBridgeBinding {
    @(Get-NetAdapterBinding -Name '*' -ErrorAction SilentlyContinue |
            Where-Object { "$($_.ComponentID) $($_.DisplayName)" -match 'VirtualBox|vbox' })
}

function Test-BindingState {
    # waits: unbinding and binding reset the adapter
    param([string]$Name, [string]$ComponentId, [bool]$Enabled)

    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        $binding = Get-NetAdapterBinding -Name $Name -ComponentID $ComponentId -ErrorAction SilentlyContinue
        if ($binding -and [bool]$binding.Enabled -eq $Enabled) { return $true }
        Start-Sleep -Seconds 2
    }
    return $false
}

function Assert-ProductHandlesBinding {
    param([object[]]$Bindings)

    $physical = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue)
    if ($physical.Count -eq 0) { $physical = @(Get-NetAdapter | Where-Object { $_.Status -eq 'Up' }) }
    $expected = @($Bindings | Where-Object { @($physical | ForEach-Object { $_.Name }) -contains $_.Name })
    if ($expected.Count -eq 0) { throw 'The VirtualBox filter is not bound to any physical network card' }

    # Start from enabled; the finally block puts every binding back as found.
    foreach ($binding in $expected) {
        if (-not $binding.Enabled) { Enable-NetAdapterBinding -Name $binding.Name -ComponentID $binding.ComponentID }
        if (-not (Test-BindingState $binding.Name $binding.ComponentID $true)) {
            throw "Could not enable $($binding.ComponentID) on $($binding.Name) before the test"
        }
    }

    $detected = @(Get-OpenPathAdaptersWithBridgeFilters | ForEach-Object { $_.Name })
    foreach ($binding in $expected) {
        if ($detected -notcontains $binding.Name) { throw "Detection missed adapter '$($binding.Name)'" }
    }

    Disable-OpenPathBridgeFilters -Confirm:$false
    foreach ($binding in $expected) {
        if (-not (Test-BindingState $binding.Name $binding.ComponentID $false)) {
            throw "Disable-OpenPathBridgeFilters left $($binding.ComponentID) bound on '$($binding.Name)'"
        }
    }

    if (-not (Test-Path $SnapshotPath)) { throw 'No snapshot was written' }
    $recorded = @((Get-Content $SnapshotPath -Raw | ConvertFrom-Json).bindings)
    foreach ($binding in $expected) {
        $entry = @($recorded | Where-Object {
                $_.InterfaceAlias -eq $binding.Name -and $_.ComponentId -eq $binding.ComponentID
            })
        if ($entry.Count -ne 1 -or -not $entry[0].Enabled) {
            throw "The snapshot does not record $($binding.ComponentID) on '$($binding.Name)' as enabled"
        }
    }

    Restore-OpenPathOriginalBridgeFilters -Confirm:$false
    foreach ($binding in $expected) {
        if (-not (Test-BindingState $binding.Name $binding.ComponentID $true)) {
            throw "Restore-OpenPathOriginalBridgeFilters did not bind $($binding.ComponentID) on '$($binding.Name)'"
        }
    }
    Write-Host "Detected, disabled, recorded and restored on: $(@($expected | ForEach-Object { $_.Name }) -join ', ')"
}

function Test-VirtualBoxNames {
    # names that virtual-machine controls depend on
    $directory = Get-VirtualBoxInstallDirectory
    foreach ($program in @('VirtualBoxVM.exe', 'VBoxHeadless.exe', 'VBoxNetNAT.exe')) {
        if (-not $directory -or -not (Test-Path (Join-Path $directory $program))) {
            [void]$failures.Add("$program is not in the registry install folder '$directory'")
        }
    }

    if (-not (Get-CimInstance Win32_SystemDriver -Filter "Name='VBoxUSBMon'")) {
        [void]$failures.Add('There is no driver service named VBoxUSBMon')
    }

    # VBoxUSB is a plug-and-play driver (USB\VID_80EE&PID_CAFE): Windows creates
    # its service when the first device is captured. Check the staged package.
    $inf = @(Get-ChildItem "$env:SystemRoot\System32\DriverStore\FileRepository\vboxusb.inf_*\VBoxUSB.inf" -ErrorAction SilentlyContinue)
    if (-not @($inf | Where-Object { (Get-Content $_.FullName -Raw) -match '(?m)^\s*AddService\s*=\s*VBoxUSB\s*,' })) {
        [void]$failures.Add('No VBoxUSB.inf in the driver store declares a service named VBoxUSB')
    }
    $service = if (Get-Service VBoxUSB -ErrorAction SilentlyContinue) { 'present' } else { 'not created yet' }
    Write-Host "VBoxUSB service: $service"
}

$exitCode = 1
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $release = Get-VirtualBoxRelease
    Write-Host "VirtualBox under test: $($release.Version)"

    if ($DownloadOnly) {
        Save-VirtualBoxInstaller -Release $release | Out-Null
        exit 0
    }
    if (Test-Path $OpenPathRoot) {
        throw "$OpenPathRoot exists. This test writes and deletes it: run it on a machine without OpenPath."
    }

    if ((Get-InstalledVirtualBoxVersion) -ne $release.Version) {
        Install-VirtualBox -Installer (Save-VirtualBoxInstaller -Release $release)
    }
    $installed = Get-InstalledVirtualBoxVersion
    if ($installed -ne $release.Version) { throw "Installed VirtualBox is '$installed', expected $($release.Version)" }

    $original = @()
    for ($attempt = 0; $attempt -lt 45 -and $original.Count -eq 0; $attempt++) {
        $original = @(Get-RealBridgeBinding)
        if ($original.Count -eq 0) { Start-Sleep -Seconds 2 }
    }

    try {
        Import-Module (Join-Path $RepoRoot 'windows\lib\Network.psm1') -Force
        Test-VirtualBoxNames

        if ($original.Count -eq 0) {
            [void]$failures.Add('No VirtualBox filter is bound to any network card')
        }
        else {
            $catalog = @(Get-OpenPathBridgeFilterCatalog)
            $unknown = @($original | Where-Object { $catalog -notcontains $_.ComponentID })
            foreach ($binding in @($unknown | Sort-Object ComponentID -Unique)) {
                [void]$failures.Add(("VirtualBox $installed binds '$($binding.DisplayName)' with component id " +
                        "'$($binding.ComponentID)', which Get-OpenPathBridgeFilterCatalog does not list. " +
                        'Add it in windows/lib/internal/Network.BridgeFilters.ps1.'))
            }
            if ($unknown.Count -eq 0) { Assert-ProductHandlesBinding -Bindings $original }
        }
    }
    finally {
        # A failing step must not skip the rest, nor replace the original error.
        foreach ($binding in $original) {
            try {
                if ($binding.Enabled) {
                    Enable-NetAdapterBinding -Name $binding.Name -ComponentID $binding.ComponentID -ErrorAction Stop
                }
                else {
                    Disable-NetAdapterBinding -Name $binding.Name -ComponentID $binding.ComponentID -ErrorAction Stop
                }
            }
            catch {
                [void]$failures.Add("Could not put $($binding.ComponentID) on '$($binding.Name)' back as found: $_")
            }
        }
        # Absent before the test (checked above), so all of it is ours.
        try {
            $log = Join-Path $OpenPathRoot 'data\logs\openpath.log'
            if (Test-Path $log) { Get-Content $log | ForEach-Object { Write-Host "  log: $_" } }
            if (Test-Path $OpenPathRoot) { Remove-Item $OpenPathRoot -Recurse -Force }
        }
        catch {
            [void]$failures.Add("Could not remove ${OpenPathRoot}: $_")
        }
    }

    if ($failures.Count -eq 0) {
        Write-Host 'PASS: the real VirtualBox matches what OpenPath expects'
        $exitCode = 0
    }
}
catch {
    [void]$failures.Add("$_`n$($_.ScriptStackTrace)")
}

foreach ($failure in $failures) { Write-Host "FAIL: $failure" }
exit $exitCode
