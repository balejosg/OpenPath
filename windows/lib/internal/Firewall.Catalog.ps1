function Get-DefaultDohResolverIps {
    <#
    .SYNOPSIS
        Returns default DoH resolver IP catalog used for egress blocking
    #>
    return @(
        '8.8.8.8', '8.8.4.4',
        '2001:4860:4860::8888', '2001:4860:4860::8844',
        '1.1.1.1', '1.0.0.1',
        '2606:4700:4700::1111', '2606:4700:4700::1001',
        '9.9.9.9', '149.112.112.112',
        '2620:fe::fe', '2620:fe::9',
        '208.67.222.222', '208.67.220.220',
        '45.90.28.0', '45.90.30.0',
        '194.242.2.2', '194.242.2.3',
        '94.140.14.14', '94.140.15.15',
        '76.76.2.0', '76.76.10.0'
    )
}

function Get-DefaultVpnBlockRules {
    <#
    .SYNOPSIS
        Returns default VPN egress block rules (protocol/port/name)
    #>
    return @(
        [PSCustomObject]@{ Protocol = 'UDP'; Port = 1194; Name = 'OpenVPN' },
        [PSCustomObject]@{ Protocol = 'TCP'; Port = 1194; Name = 'OpenVPN-TCP' },
        [PSCustomObject]@{ Protocol = 'UDP'; Port = 51820; Name = 'WireGuard' },
        [PSCustomObject]@{ Protocol = 'TCP'; Port = 1723; Name = 'PPTP' },
        [PSCustomObject]@{ Protocol = 'UDP'; Port = 500; Name = 'IKE' },
        [PSCustomObject]@{ Protocol = 'UDP'; Port = 4500; Name = 'IPSec-NAT' }
    )
}

function Get-DefaultTorBlockPorts {
    <#
    .SYNOPSIS
        Returns default Tor-related TCP ports to block
    #>
    return @(9001, 9030, 9050, 9051, 9150)
}

function Get-DefaultResolverBypassClientPrograms {
    <#
    .SYNOPSIS
        Returns user-facing clients that must not reach public resolver IPs directly.
    #>
    $windowsRoot = if ($env:SystemRoot) { [string]$env:SystemRoot } elseif ($env:WINDIR) { [string]$env:WINDIR } else { 'C:\Windows' }
    $programFiles = if ($env:ProgramFiles) { [string]$env:ProgramFiles } else { 'C:\Program Files' }
    $programFilesX86 = if (${env:ProgramFiles(x86)}) { [string]${env:ProgramFiles(x86)} } else { 'C:\Program Files (x86)' }

    return @(
        "$windowsRoot\System32\curl.exe",
        "$windowsRoot\SysWOW64\curl.exe",
        "$windowsRoot\System32\nslookup.exe",
        "$windowsRoot\SysWOW64\nslookup.exe",
        "$windowsRoot\System32\WindowsPowerShell\v1.0\powershell.exe",
        "$windowsRoot\SysWOW64\WindowsPowerShell\v1.0\powershell.exe",
        "$programFiles\PowerShell\7\pwsh.exe",
        "$programFilesX86\PowerShell\7\pwsh.exe",
        "$programFiles\Mozilla Firefox\firefox.exe",
        "$programFilesX86\Mozilla Firefox\firefox.exe",
        "$programFiles\Google\Chrome\Application\chrome.exe",
        "$programFilesX86\Google\Chrome\Application\chrome.exe",
        "$programFiles\Microsoft\Edge\Application\msedge.exe",
        "$programFilesX86\Microsoft\Edge\Application\msedge.exe"
    ) | Where-Object { $_ } | Select-Object -Unique
}

function Get-OpenPathEmbeddedInterpreterPrograms {
    <#
    .SYNOPSIS
        Discovers embedded Python interpreters shipped inside GIMP, Inkscape, and LibreOffice.
    .DESCRIPTION
        Checks only fixed subdirectories under Program Files roots (never recursively scans
        all of Program Files and ignores standalone Python installations). Rejects reparse
        points (symlinks/junctions) and paths resolving outside the normalized root boundary.
        Never throws.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ProgramFilesRoots = @()
    )

    if ($null -eq $ProgramFilesRoots -or @($ProgramFilesRoots).Count -eq 0) {
        $pf = if ($env:ProgramFiles) { [string]$env:ProgramFiles } else { 'C:\Program Files' }
        $pf86 = if (${env:ProgramFiles(x86)}) { [string]${env:ProgramFiles(x86)} } else { 'C:\Program Files (x86)' }
        $ProgramFilesRoots = @($pf, $pf86)
    }

    $seenRoots = @{}
    $seenPrograms = @{}
    $results = New-Object 'System.Collections.Generic.List[string]'

    $testRegularSafeItem = {
        param([object]$Item, [string]$RootPrefix)
        if ($null -eq $Item) { return $false }
        if (($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        try {
            $fullPath = [System.IO.Path]::GetFullPath([string]$Item.FullName)
            return $fullPath.StartsWith($RootPrefix, [System.StringComparison]::OrdinalIgnoreCase)
        }
        catch {
            return $false
        }
    }

    $appPatterns = @(
        @{ DirPattern = 'GIMP*'; SubPaths = @(@('bin', 'python*.exe'), @('32', 'bin', 'python*.exe')) },
        @{ DirPattern = 'Inkscape*'; SubPaths = @(@('bin', 'python*.exe'), @('python', 'python*.exe')) },
        @{ DirPattern = 'LibreOffice*'; SubPaths = @(@('program', 'python*.exe'), @('program', 'python-core-*', 'bin', 'python*.exe')) }
    )

    foreach ($rawRoot in @($ProgramFilesRoots)) {
        if ([string]::IsNullOrWhiteSpace([string]$rawRoot)) { continue }
        try {
            $fullRoot = [System.IO.Path]::GetFullPath([string]$rawRoot).TrimEnd('\', '/')
            if (-not $fullRoot) { continue }
            $rootKey = $fullRoot.ToLowerInvariant()
            if ($seenRoots.ContainsKey($rootKey)) { continue }
            $seenRoots[$rootKey] = $true
            if (-not (Test-Path -LiteralPath $fullRoot -PathType Container)) { continue }
            $rootItem = Get-Item -LiteralPath $fullRoot -Force -ErrorAction Stop
            if (($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            $rootPrefix = $fullRoot + [System.IO.Path]::DirectorySeparatorChar
        }
        catch {
            continue
        }

        foreach ($spec in $appPatterns) {
            $appDirs = @()
            try {
                $appDirs = @(Get-ChildItem -LiteralPath $fullRoot -Filter $spec.DirPattern -Directory -ErrorAction SilentlyContinue)
            }
            catch {
                continue
            }
            foreach ($appDir in $appDirs) {
                if (-not (& $testRegularSafeItem $appDir $rootPrefix)) { continue }
                foreach ($segments in $spec.SubPaths) {
                    $candidates = @($appDir)
                    for ($i = 0; $i -lt ($segments.Count - 1); $i++) {
                        $seg = [string]$segments[$i]
                        $nextCandidates = New-Object 'System.Collections.Generic.List[object]'
                        foreach ($parentDir in $candidates) {
                            try {
                                if ($seg -match '[*?]') {
                                    $children = @(Get-ChildItem -LiteralPath $parentDir.FullName -Filter $seg -Directory -ErrorAction SilentlyContinue)
                                    foreach ($child in $children) {
                                        if (& $testRegularSafeItem $child $rootPrefix) {
                                            $nextCandidates.Add($child)
                                        }
                                    }
                                }
                                else {
                                    $childPath = Join-Path $parentDir.FullName $seg
                                    if (Test-Path -LiteralPath $childPath -PathType Container) {
                                        $child = Get-Item -LiteralPath $childPath -Force -ErrorAction Stop
                                        if (& $testRegularSafeItem $child $rootPrefix) {
                                            $nextCandidates.Add($child)
                                        }
                                    }
                                }
                            }
                            catch {
                                continue
                            }
                        }
                        $candidates = @($nextCandidates.ToArray())
                        if ($candidates.Count -eq 0) { break }
                    }
                    if ($candidates.Count -eq 0) { continue }
                    $filePattern = [string]$segments[$segments.Count - 1]
                    foreach ($targetDir in $candidates) {
                        try {
                            $matchedFiles = @(Get-ChildItem -LiteralPath $targetDir.FullName -Filter $filePattern -File -ErrorAction SilentlyContinue)
                            foreach ($fileItem in $matchedFiles) {
                                if (-not (& $testRegularSafeItem $fileItem $rootPrefix)) { continue }
                                $filePath = [System.IO.Path]::GetFullPath([string]$fileItem.FullName)
                                $fileKey = $filePath.ToLowerInvariant()
                                if (-not $seenPrograms.ContainsKey($fileKey)) {
                                    $seenPrograms[$fileKey] = $true
                                    $results.Add($filePath)
                                }
                            }
                        }
                        catch {
                            continue
                        }
                    }
                }
            }
        }
    }

    return [string[]]@($results.ToArray() | Sort-Object)
}
