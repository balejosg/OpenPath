<#
.SYNOPSIS
    Captures and checks the Phase 2A DNS policy and control-plane valve golden vectors.

.DESCRIPTION
    On Windows (self-hosted lab runner, exclusive use) this script configures the real
    OpenPath PowerShell modules against Acrylic DNS Proxy with local mock upstream DNS
    servers and captures the responses and upstream routing for tests/contracts/
    dns-policy-resolution.golden.json.

    On every platform it evaluates windows/lib/internal/DNS.ControlPlaneValve.ps1 and
    regenerates tests/contracts/dns-control-plane-valve.golden.json.

    With --check it validates both golden schemas and verifies the valve vectors against
    the current PowerShell implementation. On Linux the DNS vectors are schema-only
    because Acrylic is not available. On a Windows self-hosted runner --check also
    recaptures the DNS vectors and compares them with the committed file.
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$RemainingArguments = @()
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$contractsDir = Join-Path $repoRoot 'tests/contracts'
$dnsGoldenPath = Join-Path $contractsDir 'dns-policy-resolution.golden.json'
$valveGoldenPath = Join-Path $contractsDir 'dns-control-plane-valve.golden.json'
$valveSourcePath = Join-Path $repoRoot 'windows/lib/internal/DNS.ControlPlaneValve.ps1'

$script:IsWindowsHost = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$script:Latin1 = [System.Text.Encoding]::GetEncoding(28591)
$script:ValveCaseName = ''

function Write-OpenPathLog {
    param(
        [AllowNull()][string]$Message = '',
        [AllowNull()][string]$Level = 'INFO'
    )
}

function Clear-OpenPathDnsClientCache {
    return $true
}

function Get-OpenPathCapabilityStorageRoot {
    param([string]$OpenPathRoot = '')
    if ([string]::IsNullOrWhiteSpace($OpenPathRoot)) {
        return (Join-Path ([System.IO.Path]::GetTempPath()) 'openpath-golden-data')
    }
    return (Join-Path $OpenPathRoot 'data')
}

function ConvertTo-OpenPathIsoTimestamp {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [DateTimeOffset]) { return $Value.ToUniversalTime().ToString('o') }
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime().ToString('o') }
    return [string]$Value
}

function Write-OpenPathAtomicJsonFile {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Data,
        [int]$Depth = 10
    )
    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = $Data | ConvertTo-Json -Depth $Depth
    [System.IO.File]::WriteAllText($Path, [string]$json, $script:Utf8NoBom)
}

function Read-OpenPathGoldenJson {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Golden file not found: $Path"
    }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    return ($raw | ConvertFrom-Json -Depth 50)
}

function Write-OpenPathGoldenJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Data
    )
    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    $json = $Data | ConvertTo-Json -Depth 50
    [System.IO.File]::WriteAllText($Path, ([string]$json + "`n"), $script:Utf8NoBom)
}

function ConvertTo-OpenPathCanonicalJson {
    param([Parameter(Mandatory = $true)]$Data)
    return ($Data | ConvertTo-Json -Depth 50 -Compress)
}

function ConvertTo-OpenPathBase64Bytes {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)
    return [System.Convert]::ToBase64String($Bytes)
}

function ConvertFrom-OpenPathBase64Bytes {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    if ($Text.Length -eq 0) { return [byte[]]@() }
    return [System.Convert]::FromBase64String($Text)
}

function ConvertTo-OpenPathLatin1Bytes {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text)
    return $script:Latin1.GetBytes($Text)
}

function ConvertFrom-OpenPathLatin1Bytes {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes)
    return $script:Latin1.GetString($Bytes)
}

function Test-OpenPathGoldenProperty {
    param(
        [AllowNull()]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Object) { return $false }
    if ($Object -is [System.Collections.IDictionary]) {
        return $Object.Contains($Name)
    }
    return ($null -ne $Object.PSObject.Properties[$Name])
}

function Get-OpenPathGoldenPropertyValue {
    param(
        [AllowNull()]$Object,
        [Parameter(Mandatory = $true)][string]$Name
    )
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if (-not $Object.Contains($Name)) { return $null }
        return $Object[$Name]
    }
    if ($null -eq $Object.PSObject.Properties[$Name]) { return $null }
    return $Object.$Name
}

function Get-OpenPathGoldenPropertyNames {
    param([AllowNull()]$Object)
    if ($null -eq $Object) { return @() }
    if ($Object -is [System.Collections.IDictionary]) {
        return @($Object.Keys | ForEach-Object { [string]$_ })
    }
    return @($Object.PSObject.Properties | ForEach-Object { [string]$_.Name })
}

function ConvertTo-OpenPathGoldenHostsTable {
    param([AllowNull()]$CacheHosts)
    $table = @{}
    if ($null -eq $CacheHosts) { return $table }
    foreach ($name in @(Get-OpenPathGoldenPropertyNames -Object $CacheHosts)) {
        $value = Get-OpenPathGoldenPropertyValue -Object $CacheHosts -Name $name
        $table[[string]$name] = @($value | ForEach-Object { [string]$_ })
    }
    return $table
}

function New-OpenPathGoldenTempRoot {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-golden-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'data') -Force | Out-Null
    return $root
}

function Remove-OpenPathGoldenTempRoot {
    param([AllowNull()][string]$Path = '')
    if ($Path -and (Test-Path -LiteralPath $Path)) {
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Write-OpenPathGoldenHostsBytes {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes
    )
    $directory = Split-Path -Parent $Path
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force | Out-Null
    }
    [System.IO.File]::WriteAllBytes($Path, $Bytes)
}

function Write-OpenPathGoldenCacheFile {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [AllowEmptyCollection()][string[]]$HostNames = @(),
        [AllowEmptyCollection()][string[]]$Addresses = @(),
        [hashtable]$Hosts = @{},
        [double]$AgeHours = 0,
        [AllowNull()][object]$CapturedAt = $null
    )
    $cache = [ordered]@{}
    if ($null -ne $CapturedAt) {
        $cache['capturedAt'] = [string]$CapturedAt
    }
    else {
        $cache['capturedAt'] = [DateTimeOffset]::UtcNow.AddHours(-1 * $AgeHours).ToString('o')
    }
    $cacheHosts = [ordered]@{}
    if ($Hosts.Count -gt 0) {
        foreach ($key in @($Hosts.Keys)) {
            $cacheHosts[[string]$key] = @($Hosts[$key])
        }
    }
    else {
        for ($i = 0; $i -lt $HostNames.Count; $i++) {
            $entryAddresses = @()
            if ($i -lt $Addresses.Count) { $entryAddresses = @($Addresses[$i]) }
            $cacheHosts[[string]$HostNames[$i]] = @($entryAddresses)
        }
    }
    $cache['hosts'] = $cacheHosts
    $payload = $cache | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText((Join-Path (Join-Path $Root 'data') 'control-plane-dns-cache.json'), $payload, $script:Utf8NoBom)
}

function Invoke-OpenPathValveSetCase {
    param(
        [Parameter(Mandatory = $true)]$CaseInput
    )
    $root = New-OpenPathGoldenTempRoot
    try {
        $hostsPath = Join-Path $root 'hosts'
        Write-OpenPathGoldenHostsBytes -Path $hostsPath -Bytes (ConvertTo-OpenPathLatin1Bytes -Text ([string]$CaseInput.hostsLatin1))
        $lines = @($CaseInput.lines | ForEach-Object { [string]$_ })
        $first = Set-OpenPathControlPlaneValveHostsBlock -HostsPath $hostsPath -Lines $lines
        $afterFirstBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        $afterFirstText = ConvertFrom-OpenPathLatin1Bytes -Bytes $afterFirstBytes
        $second = Set-OpenPathControlPlaneValveHostsBlock -HostsPath $hostsPath -Lines $lines
        $afterSecondBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        $beginCount = ([regex]::Matches($afterFirstText, [regex]::Escape('# BEGIN OpenPath control-plane valve'))).Count

        $expected = [ordered]@{
            changed = [bool]$first.Changed
            success = [bool]$first.Success
            secondChanged = [bool]$second.Changed
            secondSuccess = [bool]$second.Success
            blockCount = [int]$beginCount
            hostsBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $afterFirstBytes
            hostsLatin1 = $afterFirstText
            secondHostsBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $afterSecondBytes
        }
        if (Test-OpenPathGoldenProperty -Object $CaseInput -Name 'staleNeedle') {
            $expected['staleNeedlePresent'] = $afterFirstText.Contains([string]$CaseInput.staleNeedle)
        }
        return $expected
    }
    finally {
        Remove-OpenPathGoldenTempRoot -Path $root
    }
}

function Invoke-OpenPathValveRemoveCase {
    param(
        [Parameter(Mandatory = $true)]$CaseInput
    )
    $text = [string]$CaseInput.textLatin1
    $firstText = Remove-OpenPathControlPlaneValveBlockFromText -Text $text
    $secondText = Remove-OpenPathControlPlaneValveBlockFromText -Text $firstText
    return [ordered]@{
        resultLatin1 = $firstText
        resultBase64 = ConvertTo-OpenPathBase64Bytes -Bytes (ConvertTo-OpenPathLatin1Bytes -Text $firstText)
        idempotent = ($firstText -eq $secondText)
        blockCount = ([regex]::Matches($firstText, [regex]::Escape('# BEGIN OpenPath control-plane valve'))).Count
    }
}

function Invoke-OpenPathValveEnableCase {
    param(
        [Parameter(Mandatory = $true)]$CaseInput
    )
    $root = New-OpenPathGoldenTempRoot
    try {
        $hostsPath = Join-Path $root 'hosts'
        $originalBytes = ConvertTo-OpenPathLatin1Bytes -Text ([string]$CaseInput.hostsLatin1)
        Write-OpenPathGoldenHostsBytes -Path $hostsPath -Bytes $originalBytes

        $cacheHosts = @{}
        if ((Test-OpenPathGoldenProperty -Object $CaseInput -Name 'cacheHosts') -and $CaseInput.cacheHosts) {
            $cacheHosts = ConvertTo-OpenPathGoldenHostsTable -CacheHosts $CaseInput.cacheHosts
        }
        else {
            $hostNames = @()
            $addresses = @()
            if (Test-OpenPathGoldenProperty -Object $CaseInput -Name 'cacheHostNames') { $hostNames = @($CaseInput.cacheHostNames | ForEach-Object { [string]$_ }) }
            if (Test-OpenPathGoldenProperty -Object $CaseInput -Name 'cacheAddresses') { $addresses = @($CaseInput.cacheAddresses | ForEach-Object { [string]$_ }) }
            for ($i = 0; $i -lt $hostNames.Count; $i++) {
                $entry = @()
                if ($i -lt $addresses.Count) { $entry = @($addresses[$i]) }
                $cacheHosts[$hostNames[$i]] = $entry
            }
        }
        $ageHours = 0.0
        if (Test-OpenPathGoldenProperty -Object $CaseInput -Name 'ageHours') { $ageHours = [double]$CaseInput.ageHours }
        Write-OpenPathGoldenCacheFile -Root $root -Hosts $cacheHosts -AgeHours $ageHours

        $result = Enable-OpenPathControlPlaneValve `
            -Reason ([string]$CaseInput.reason) `
            -OpenPathRoot $root `
            -HostsPath $hostsPath
        $afterBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        $afterText = ConvertFrom-OpenPathLatin1Bytes -Bytes $afterBytes
        $state = Read-OpenPathDnsFailureModeState -OpenPathRoot $root
        $statePath = Get-OpenPathDnsFailureModeStatePath -OpenPathRoot $root
        $blockText = ''
        $beginIndex = $afterText.IndexOf('# BEGIN OpenPath control-plane valve', [System.StringComparison]::Ordinal)
        $endIndex = $afterText.IndexOf('# END OpenPath control-plane valve', [System.StringComparison]::Ordinal)
        if ($beginIndex -ge 0 -and $endIndex -gt $beginIndex) {
            $blockText = $afterText.Substring($beginIndex, $endIndex - $beginIndex)
        }
        $blockLineCount = 0
        if ($blockText) {
            $blockLineCount = @($blockText -split "`r?`n" | Where-Object { $_ -and $_ -notlike '# *' }).Count
        }
        $stateMode = $null
        $stateReason = $null
        $stateValveHosts = @()
        if ($state) {
            if (Test-OpenPathGoldenProperty -Object $state -Name 'mode') { $stateMode = [string]$state.mode }
            if (Test-OpenPathGoldenProperty -Object $state -Name 'reason') { $stateReason = [string]$state.reason }
            if (Test-OpenPathGoldenProperty -Object $state -Name 'valveHosts') {
                $stateValveHosts = @($state.valveHosts | ForEach-Object { [string]$_ })
            }
        }

        return [ordered]@{
            activated = [bool]$result.Activated
            reasonCode = $(if ($result.ReasonCode) { [string]$result.ReasonCode } else { $null })
            valveHosts = @($result.ValveHosts | ForEach-Object { [string]$_ })
            hostsBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $afterBytes
            hostsLatin1 = $afterText
            blockCount = ([regex]::Matches($afterText, [regex]::Escape('# BEGIN OpenPath control-plane valve'))).Count
            blockLineCount = [int]$blockLineCount
            statePresent = [bool](Test-Path -LiteralPath $statePath)
            stateMode = $stateMode
            stateReason = $stateReason
            stateValveHosts = @($stateValveHosts)
        }
    }
    finally {
        Remove-OpenPathGoldenTempRoot -Path $root
    }
}

function Invoke-OpenPathValveDisableCase {
    param(
        [Parameter(Mandatory = $true)]$CaseInput
    )
    $root = New-OpenPathGoldenTempRoot
    try {
        $hostsPath = Join-Path $root 'hosts'
        $originalBytes = ConvertTo-OpenPathLatin1Bytes -Text ([string]$CaseInput.hostsLatin1)
        Write-OpenPathGoldenHostsBytes -Path $hostsPath -Bytes $originalBytes
        $cacheHosts = ConvertTo-OpenPathGoldenHostsTable -CacheHosts $CaseInput.cacheHosts
        Write-OpenPathGoldenCacheFile -Root $root -Hosts $cacheHosts -AgeHours 0
        Enable-OpenPathControlPlaneValve -Reason ([string]$CaseInput.reason) -OpenPathRoot $root -HostsPath $hostsPath | Out-Null
        $enabledBytes = [System.IO.File]::ReadAllBytes($hostsPath)

        $first = Disable-OpenPathControlPlaneValve -OpenPathRoot $root -HostsPath $hostsPath
        $restoredBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        $second = Disable-OpenPathControlPlaneValve -OpenPathRoot $root -HostsPath $hostsPath
        $statePath = Get-OpenPathDnsFailureModeStatePath -OpenPathRoot $root

        return [ordered]@{
            enabledBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $enabledBytes
            restoredBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $restoredBytes
            restoredMatchesOriginal = (ConvertTo-OpenPathBase64Bytes -Bytes $restoredBytes) -eq (ConvertTo-OpenPathBase64Bytes -Bytes $originalBytes)
            firstSuccess = [bool]$first.Success
            firstChanged = [bool]$first.Changed
            secondSuccess = [bool]$second.Success
            secondChanged = [bool]$second.Changed
            statePresent = [bool](Test-Path -LiteralPath $statePath)
        }
    }
    finally {
        Remove-OpenPathGoldenTempRoot -Path $root
    }
}

function Invoke-OpenPathValveOrphanCase {
    param(
        [Parameter(Mandatory = $true)]$CaseInput
    )
    $root = New-OpenPathGoldenTempRoot
    try {
        $hostsPath = Join-Path $root 'hosts'
        $originalBytes = ConvertTo-OpenPathLatin1Bytes -Text ([string]$CaseInput.hostsLatin1)
        Write-OpenPathGoldenHostsBytes -Path $hostsPath -Bytes $originalBytes
        $cacheHosts = ConvertTo-OpenPathGoldenHostsTable -CacheHosts $CaseInput.cacheHosts
        Write-OpenPathGoldenCacheFile -Root $root -Hosts $cacheHosts -AgeHours 0
        Enable-OpenPathControlPlaneValve -Reason 'dns_proxy_down' -OpenPathRoot $root -HostsPath $hostsPath | Out-Null
        if (-not $CaseInput.keepState) {
            Remove-Item -LiteralPath (Get-OpenPathDnsFailureModeStatePath -OpenPathRoot $root) -Force -ErrorAction SilentlyContinue
        }
        $beforeBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        $first = Remove-OpenPathOrphanControlPlaneValve -OpenPathRoot $root -HostsPath $hostsPath
        $afterFirstBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        $second = Remove-OpenPathOrphanControlPlaneValve -OpenPathRoot $root -HostsPath $hostsPath
        $afterSecondBytes = [System.IO.File]::ReadAllBytes($hostsPath)
        return [ordered]@{
            firstRemoved = [bool]$first
            secondRemoved = [bool]$second
            beforeBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $beforeBytes
            afterFirstBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $afterFirstBytes
            afterSecondBase64 = ConvertTo-OpenPathBase64Bytes -Bytes $afterSecondBytes
            restoredMatchesOriginal = (ConvertTo-OpenPathBase64Bytes -Bytes $afterFirstBytes) -eq (ConvertTo-OpenPathBase64Bytes -Bytes $originalBytes)
        }
    }
    finally {
        Remove-OpenPathGoldenTempRoot -Path $root
    }
}

function Invoke-CaptureControlPlaneValveVectors {
    . $valveSourcePath

    $cases = [System.Collections.Generic.List[object]]::new()

    $cases.Add([ordered]@{
            name = 'set-block-add-lf-preserves-latin1-user-bytes'
            operation = 'set-block'
            input = [ordered]@{
                hostsLatin1 = "# user comment`n10.1.2.3 custom.example`n# caf" + [char]0x00E9 + "`n"
                lines = @(
                    '203.0.113.10 api.openpath.example.invalid',
                    '203.0.113.11 whitelist.openpath.example.invalid'
                )
            }
            expected = (Invoke-OpenPathValveSetCase -CaseInput ([ordered]@{
                    hostsLatin1 = "# user comment`n10.1.2.3 custom.example`n# caf" + [char]0x00E9 + "`n"
                    lines = @(
                        '203.0.113.10 api.openpath.example.invalid',
                        '203.0.113.11 whitelist.openpath.example.invalid'
                    )
                }))
        })

    $cases.Add([ordered]@{
            name = 'set-block-add-crlf-preserves-latin1-user-bytes'
            operation = 'set-block'
            input = [ordered]@{
                hostsLatin1 = "# user comment`r`n10.1.2.3 custom.example`r`n# caf" + [char]0x00E9 + "`r`n# " + [char]0x00FF + "`r`n"
                lines = @('203.0.113.20 api.openpath.example.invalid')
            }
            expected = (Invoke-OpenPathValveSetCase -CaseInput ([ordered]@{
                    hostsLatin1 = "# user comment`r`n10.1.2.3 custom.example`r`n# caf" + [char]0x00E9 + "`r`n# " + [char]0x00FF + "`r`n"
                    lines = @('203.0.113.20 api.openpath.example.invalid')
                }))
        })

    $cases.Add([ordered]@{
            name = 'set-block-replaces-existing-block-idempotently'
            operation = 'set-block'
            input = [ordered]@{
                hostsLatin1 = "# BEGIN OpenPath control-plane valve`r`n198.51.100.9 old.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n# user entry`r`n10.1.2.3 custom.example`r`n"
                lines = @('203.0.113.30 api.openpath.example.invalid')
                staleNeedle = '198.51.100.9'
            }
            expected = (Invoke-OpenPathValveSetCase -CaseInput ([ordered]@{
                    hostsLatin1 = "# BEGIN OpenPath control-plane valve`r`n198.51.100.9 old.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n# user entry`r`n10.1.2.3 custom.example`r`n"
                    lines = @('203.0.113.30 api.openpath.example.invalid')
                    staleNeedle = '198.51.100.9'
                }))
        })

    $cases.Add([ordered]@{
            name = 'set-block-moves-midfile-block-to-top-preserving-user-bytes'
            operation = 'set-block'
            input = [ordered]@{
                hostsLatin1 = "# user before`r`n# BEGIN OpenPath control-plane valve`r`n198.51.100.10 old.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n# user after`n"
                lines = @('203.0.113.40 api.openpath.example.invalid')
                staleNeedle = '198.51.100.10'
            }
            expected = (Invoke-OpenPathValveSetCase -CaseInput ([ordered]@{
                    hostsLatin1 = "# user before`r`n# BEGIN OpenPath control-plane valve`r`n198.51.100.10 old.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n# user after`n"
                    lines = @('203.0.113.40 api.openpath.example.invalid')
                    staleNeedle = '198.51.100.10'
                }))
        })

    $cases.Add([ordered]@{
            name = 'remove-block-mixed-crlf-lf-and-latin1-idempotently'
            operation = 'remove-block'
            input = [ordered]@{
                textLatin1 = "# BEGIN OpenPath control-plane valve`n203.0.113.10 api.openpath.example.invalid`n# END OpenPath control-plane valve`n# user caf" + [char]0x00E9 + "`r`n# BEGIN OpenPath control-plane valve`r`n203.0.113.11 whitelist.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n10.1.2.3 custom.example`n"
            }
            expected = (Invoke-OpenPathValveRemoveCase -CaseInput ([ordered]@{
                    textLatin1 = "# BEGIN OpenPath control-plane valve`n203.0.113.10 api.openpath.example.invalid`n# END OpenPath control-plane valve`n# user caf" + [char]0x00E9 + "`r`n# BEGIN OpenPath control-plane valve`r`n203.0.113.11 whitelist.openpath.example.invalid`r`n# END OpenPath control-plane valve`r`n10.1.2.3 custom.example`n"
                }))
        })

    $ipv4Inputs = @('8.8.8.8', '10.0.0.1', '192.168.1.1', '203.0.113.10', ' 203.0.113.11 ', '0.0.0.0', '127.0.0.1', '224.0.0.1', '239.255.255.255', '::1', 'not-an-ip', '999.1.1.1', '')
    $ipv4Expected = @(
        foreach ($address in $ipv4Inputs) {
            [ordered]@{
                address = $address
                accepted = [bool](Test-OpenPathControlPlaneIpv4 -Address $address)
            }
        }
    )
    $cases.Add([ordered]@{
            name = 'ipv4-unicast-validation'
            operation = 'test-ipv4'
            input = [ordered]@{ addresses = $ipv4Inputs }
            expected = [ordered]@{ results = $ipv4Expected }
        })

    $freshnessInputs = @(
        [ordered]@{ name = 'fresh-now'; ageHours = 0.0 },
        [ordered]@{ name = 'fresh-29-days'; ageHours = (29.0 * 24.0) },
        [ordered]@{ name = 'expired-31-days'; ageHours = (31.0 * 24.0) },
        [ordered]@{ name = 'expired-30-days-1-hour'; ageHours = ((30.0 * 24.0) + 1.0) },
        [ordered]@{ name = 'missing'; capturedAt = '' },
        [ordered]@{ name = 'malformed'; capturedAt = 'not-a-timestamp' }
    )
    $freshnessExpected = @(
        foreach ($item in $freshnessInputs) {
            if ($item.Contains('capturedAt')) {
                $capturedAt = [string]$item.capturedAt
            }
            else {
                $capturedAt = [DateTimeOffset]::UtcNow.AddHours(-1.0 * [double]$item.ageHours).ToString('o')
            }
            [ordered]@{
                name = [string]$item.name
                fresh = [bool](Test-OpenPathControlPlaneDnsCacheFresh -CapturedAt $capturedAt -MaxAgeDays 30)
            }
        }
    )
    $cases.Add([ordered]@{
            name = 'cache-freshness-30-days'
            operation = 'cache-fresh'
            input = [ordered]@{ maxAgeDays = 30; cases = $freshnessInputs }
            expected = [ordered]@{ results = $freshnessExpected }
        })

    $capHosts = [ordered]@{
        'a.openpath.example.invalid' = @('203.0.113.10', '0.0.0.0', '127.0.0.1', '224.0.0.1', '203.0.113.11')
        'b.openpath.example.invalid' = @('203.0.113.12', '203.0.113.13', 'not-an-ip', '::1')
        'c.openpath.example.invalid' = @('203.0.113.14', '203.0.113.15', '203.0.113.16', '203.0.113.17', '203.0.113.18')
    }
    $capInput = [ordered]@{
        hostsLatin1 = "# user comment`r`n10.1.2.3 custom.example`r`n# caf" + [char]0x00E9 + "`r`n"
        cacheHosts = $capHosts
        ageHours = 0
        reason = 'dns_proxy_down'
    }
    $cases.Add([ordered]@{
            name = 'enable-selects-at-most-eight-unicast-ipv4-lines'
            operation = 'enable-valve'
            input = $capInput
            expected = (Invoke-OpenPathValveEnableCase -CaseInput $capInput)
        })

    $fresh29Input = [ordered]@{
        hostsLatin1 = "# user`n"
        cacheHostNames = @('api.openpath.example.invalid', 'whitelist.openpath.example.invalid')
        cacheAddresses = @(
            @('203.0.113.50'),
            @('203.0.113.51', '127.0.0.1')
        )
        ageHours = (29.0 * 24.0)
        reason = 'dns_proxy_down'
    }
    $cases.Add([ordered]@{
            name = 'enable-accepts-29-day-old-cache'
            operation = 'enable-valve'
            input = $fresh29Input
            expected = (Invoke-OpenPathValveEnableCase -CaseInput $fresh29Input)
        })

    $expiredInput = [ordered]@{
        hostsLatin1 = "# user comment`r`n10.1.2.3 custom.example`r`n"
        cacheHosts = [ordered]@{ 'api.openpath.example.invalid' = @('203.0.113.60') }
        ageHours = (31.0 * 24.0)
        reason = 'dns_proxy_down'
    }
    $cases.Add([ordered]@{
            name = 'enable-rejects-31-day-old-cache'
            operation = 'enable-valve'
            input = $expiredInput
            expected = (Invoke-OpenPathValveEnableCase -CaseInput $expiredInput)
        })

    $unusableInput = [ordered]@{
        hostsLatin1 = "# user`n"
        cacheHosts = [ordered]@{
            'api.openpath.example.invalid' = @('127.0.0.1', '224.0.0.1', '::1')
        }
        ageHours = 0
        reason = 'dns_proxy_down'
    }
    $cases.Add([ordered]@{
            name = 'enable-rejects-cache-without-usable-ipv4'
            operation = 'enable-valve'
            input = $unusableInput
            expected = (Invoke-OpenPathValveEnableCase -CaseInput $unusableInput)
        })

    $disableInput = [ordered]@{
        hostsLatin1 = "# user comment`r`n10.1.2.3 custom.example`r`n# caf" + [char]0x00E9 + "`r`n"
        cacheHosts = [ordered]@{
            'api.openpath.example.invalid' = @('203.0.113.70')
            'whitelist.openpath.example.invalid' = @('203.0.113.71')
        }
        reason = 'dns_proxy_down'
    }
    $cases.Add([ordered]@{
            name = 'disable-removes-block-and-state-restores-bytes-idempotently'
            operation = 'disable-valve'
            input = $disableInput
            expected = (Invoke-OpenPathValveDisableCase -CaseInput $disableInput)
        })

    $orphanInput = [ordered]@{
        hostsLatin1 = "# user comment`r`n10.1.2.3 custom.example`r`n# caf" + [char]0x00E9 + "`r`n"
        cacheHosts = [ordered]@{ 'api.openpath.example.invalid' = @('203.0.113.80') }
        keepState = $false
    }
    $cases.Add([ordered]@{
            name = 'orphan-cleanup-without-failure-mode-marker'
            operation = 'orphan-valve'
            input = $orphanInput
            expected = (Invoke-OpenPathValveOrphanCase -CaseInput $orphanInput)
        })

    $activeOrphanInput = [ordered]@{
        hostsLatin1 = "# user comment`r`n"
        cacheHosts = [ordered]@{ 'api.openpath.example.invalid' = @('203.0.113.81') }
        keepState = $true
    }
    $cases.Add([ordered]@{
            name = 'orphan-cleanup-leaves-active-marker-block'
            operation = 'orphan-valve'
            input = $activeOrphanInput
            expected = (Invoke-OpenPathValveOrphanCase -CaseInput $activeOrphanInput)
        })

    return [ordered]@{
        schemaVersion = 1
        source = 'windows/lib/internal/DNS.ControlPlaneValve.ps1'
        description = 'Golden vectors for the Windows control-plane hosts valve (Latin-1 byte preservation, CRLF/LF blocks, idempotence, 8-entry cap and 30-day cache freshness).'
        cases = @($cases)
    }
}

function Test-ControlPlaneValveGoldenSchema {
    param([Parameter(Mandatory = $true)]$Document)
    $errors = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Document) { $errors.Add('valve golden document is null') }
    if ((Test-OpenPathGoldenProperty -Object $Document -Name 'schemaVersion') -and [int]$Document.schemaVersion -ne 1) {
        $errors.Add('valve golden schemaVersion must be 1')
    }
    if (-not (Test-OpenPathGoldenProperty -Object $Document -Name 'source') -or [string]::IsNullOrWhiteSpace([string]$Document.source)) {
        $errors.Add('valve golden source is missing')
    }
    if (-not (Test-OpenPathGoldenProperty -Object $Document -Name 'cases') -or @($Document.cases).Count -eq 0) {
        $errors.Add('valve golden cases must be a non-empty array')
    }
    $requiredNames = @(
        'set-block-add-lf-preserves-latin1-user-bytes',
        'set-block-add-crlf-preserves-latin1-user-bytes',
        'set-block-replaces-existing-block-idempotently',
        'set-block-moves-midfile-block-to-top-preserving-user-bytes',
        'remove-block-mixed-crlf-lf-and-latin1-idempotently',
        'ipv4-unicast-validation',
        'cache-freshness-30-days',
        'enable-selects-at-most-eight-unicast-ipv4-lines',
        'enable-accepts-29-day-old-cache',
        'enable-rejects-31-day-old-cache',
        'enable-rejects-cache-without-usable-ipv4',
        'disable-removes-block-and-state-restores-bytes-idempotently',
        'orphan-cleanup-without-failure-mode-marker',
        'orphan-cleanup-leaves-active-marker-block'
    )
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($case in @($Document.cases)) {
        if (-not (Test-OpenPathGoldenProperty -Object $case -Name 'name') -or [string]::IsNullOrWhiteSpace([string]$case.name)) {
            $errors.Add('valve golden case missing name')
            continue
        }
        [void]$seen.Add([string]$case.name)
        if (-not (Test-OpenPathGoldenProperty -Object $case -Name 'operation') -or -not (Test-OpenPathGoldenProperty -Object $case -Name 'input') -or -not (Test-OpenPathGoldenProperty -Object $case -Name 'expected')) {
            $errors.Add("valve golden case $($case.name) missing operation/input/expected")
        }
    }
    foreach ($name in $requiredNames) {
        if (-not $seen.Contains($name)) { $errors.Add("valve golden missing required case: $name") }
    }
    if ($errors.Count -gt 0) {
        throw ("Control-plane valve golden schema validation failed:`n - " + ($errors -join "`n - "))
    }
}

function Get-OpenPathQtypeValue {
    param([Parameter(Mandatory = $true)][string]$Type)
    switch ($Type.ToUpperInvariant()) {
        'A' { return 1 }
        'AAAA' { return 28 }
        'HTTPS' { return 65 }
        'ANY' { return 255 }
        default { throw "Unsupported golden vector QTYPE: $Type" }
    }
}

function ConvertTo-OpenPathQtypeName {
    param([Parameter(Mandatory = $true)][int]$Value)
    switch ($Value) {
        1 { return 'A' }
        28 { return 'AAAA' }
        65 { return 'HTTPS' }
        255 { return 'ANY' }
        default { return "TYPE$Value" }
    }
}

function ConvertFrom-OpenPathRcodeName {
    param([Parameter(Mandatory = $true)][int]$Rcode)
    switch ($Rcode) {
        0 { return 'NOERROR' }
        1 { return 'FORMERR' }
        2 { return 'SERVFAIL' }
        3 { return 'NXDOMAIN' }
        4 { return 'NOTIMP' }
        5 { return 'REFUSED' }
        default { return "RCODE$Rcode" }
    }
}

function Add-OpenPathBytes {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[byte]]$List,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][byte[]]$Bytes
    )
    if ($Bytes.Count -gt 0) { $List.AddRange($Bytes) }
}

function Add-OpenPathUInt16 {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[byte]]$List,
        [Parameter(Mandatory = $true)][int]$Value
    )
    $List.Add([byte](($Value -shr 8) -band 0xFF))
    $List.Add([byte]($Value -band 0xFF))
}

function Add-OpenPathUInt32 {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][System.Collections.Generic.List[byte]]$List,
        [Parameter(Mandatory = $true)][uint32]$Value
    )
    $List.Add([byte](($Value -shr 24) -band 0xFF))
    $List.Add([byte](($Value -shr 16) -band 0xFF))
    $List.Add([byte](($Value -shr 8) -band 0xFF))
    $List.Add([byte]($Value -band 0xFF))
}

function Get-OpenPathDnsQuestionFromQuery {
    param([Parameter(Mandatory = $true)][byte[]]$Packet)
    if ($Packet.Length -lt 12) { throw 'DNS query is shorter than the header' }
    $id = ([int]$Packet[0] -shl 8) -bor [int]$Packet[1]
    $flags = ([int]$Packet[2] -shl 8) -bor [int]$Packet[3]
    $qdcount = ([int]$Packet[4] -shl 8) -bor [int]$Packet[5]
    if ($qdcount -ne 1) { throw 'DNS query must have exactly one question' }
    $offset = 12
    $labels = [System.Collections.Generic.List[string]]::new()
    while ($offset -lt $Packet.Length) {
        $length = [int]$Packet[$offset]
        $offset += 1
        if ($length -eq 0) { break }
        if (($length -band 0xC0) -ne 0) { throw 'Compressed DNS query not supported by mock upstream' }
        if ($length -gt 63 -or ($offset + $length) -gt $Packet.Length) { throw 'Invalid DNS query label' }
        $labels.Add([System.Text.Encoding]::ASCII.GetString($Packet, $offset, $length))
        $offset += $length
    }
    if (($offset + 4) -gt $Packet.Length) { throw 'Truncated DNS question' }
    $type = ([int]$Packet[$offset] -shl 8) -bor [int]$Packet[$offset + 1]
    $class = ([int]$Packet[$offset + 2] -shl 8) -bor [int]$Packet[$offset + 3]
    return [PSCustomObject]@{
        Id = $id
        Flags = $flags
        Name = ($labels -join '.')
        TypeValue = $type
        QClass = $class
        QuestionEnd = $offset + 4
    }
}

function Read-OpenPathDnsName {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Packet,
        [Parameter(Mandatory = $true)][int]$Offset
    )
    $labels = [System.Collections.Generic.List[string]]::new()
    $cursor = $Offset
    $nextOffset = -1
    $jumps = 0
    $seen = [System.Collections.Generic.HashSet[int]]::new()
    while ($true) {
        if ($cursor -lt 0 -or $cursor -ge $Packet.Length) { throw 'DNS name offset out of range' }
        if (-not $seen.Add($cursor)) { throw 'DNS name compression loop' }
        $length = [int]$Packet[$cursor]
        if ($length -eq 0) {
            if ($nextOffset -lt 0) { $nextOffset = $cursor + 1 }
            break
        }
        if (($length -band 0xC0) -eq 0xC0) {
            if (($cursor + 1) -ge $Packet.Length) { throw 'Truncated DNS compression pointer' }
            $pointer = (($length -band 0x3F) -shl 8) -bor [int]$Packet[$cursor + 1]
            if ($nextOffset -lt 0) { $nextOffset = $cursor + 2 }
            $jumps += 1
            if ($jumps -gt 16) { throw 'Too many DNS compression pointer jumps' }
            $cursor = $pointer
            continue
        }
        if (($length -band 0xC0) -ne 0) { throw 'Invalid DNS label prefix' }
        $cursor += 1
        if ($length -gt 63 -or ($cursor + $length) -gt $Packet.Length) { throw 'Invalid DNS label length' }
        $labels.Add([System.Text.Encoding]::ASCII.GetString($Packet, $cursor, $length))
        $cursor += $length
    }
    return [PSCustomObject]@{
        Name = ($labels -join '.')
        NextOffset = $nextOffset
    }
}

function Read-OpenPathDnsResponse {
    param([Parameter(Mandatory = $true)][byte[]]$Packet)
    if ($Packet.Length -lt 12) { throw 'DNS response is shorter than the header' }
    $flags = ([int]$Packet[2] -shl 8) -bor [int]$Packet[3]
    $qdcount = ([int]$Packet[4] -shl 8) -bor [int]$Packet[5]
    $ancount = ([int]$Packet[6] -shl 8) -bor [int]$Packet[7]
    $rcode = $flags -band 0xF
    if ($qdcount -lt 1) { throw 'DNS response has no question' }
    $offset = 12
    $question = $null
    for ($i = 0; $i -lt $qdcount; $i++) {
        $parsedName = Read-OpenPathDnsName -Packet $Packet -Offset $offset
        $offset = $parsedName.NextOffset
        if (($offset + 4) -gt $Packet.Length) { throw 'Truncated DNS response question' }
        $qtype = ([int]$Packet[$offset] -shl 8) -bor [int]$Packet[$offset + 1]
        $qclass = ([int]$Packet[$offset + 2] -shl 8) -bor [int]$Packet[$offset + 3]
        $offset += 4
        if ($i -eq 0) {
            $question = [ordered]@{
                qname = $parsedName.Name
                qtype = ConvertTo-OpenPathQtypeName -Value $qtype
                qtypeValue = $qtype
                qclass = $(if ($qclass -eq 1) { 'IN' } else { [string]$qclass })
            }
        }
    }
    $answers = [System.Collections.Generic.List[object]]::new()
    for ($i = 0; $i -lt $ancount; $i++) {
        $parsedName = Read-OpenPathDnsName -Packet $Packet -Offset $offset
        $offset = $parsedName.NextOffset
        if (($offset + 10) -gt $Packet.Length) { throw 'Truncated DNS response answer' }
        $type = ([int]$Packet[$offset] -shl 8) -bor [int]$Packet[$offset + 1]
        $class = ([int]$Packet[$offset + 2] -shl 8) -bor [int]$Packet[$offset + 3]
        $ttl = ([uint32]$Packet[$offset + 4] -shl 24) -bor ([uint32]$Packet[$offset + 5] -shl 16) -bor ([uint32]$Packet[$offset + 6] -shl 8) -bor [uint32]$Packet[$offset + 7]
        $rdlength = ([int]$Packet[$offset + 8] -shl 8) -bor [int]$Packet[$offset + 9]
        $offset += 10
        if (($offset + $rdlength) -gt $Packet.Length) { throw 'Truncated DNS response rdata' }
        $rdata = [byte[]]@()
        if ($rdlength -gt 0) { $rdata = $Packet[$offset..($offset + $rdlength - 1)] }
        $offset += $rdlength
        if ($type -eq 1 -and $rdlength -eq 4) {
            $answers.Add([ordered]@{
                    type = 'A'
                    ttl = [int]$ttl
                    address = ([System.Net.IPAddress]::new([byte[]]$rdata)).IPAddressToString
                })
        }
        elseif ($type -eq 28 -and $rdlength -eq 16) {
            $answers.Add([ordered]@{
                    type = 'AAAA'
                    ttl = [int]$ttl
                    address = ([System.Net.IPAddress]::new([byte[]]$rdata)).IPAddressToString
                })
        }
        else {
            $hex = ''
            if ($rdlength -gt 0) { $hex = ([System.BitConverter]::ToString([byte[]]$rdata)).Replace('-', '').ToLowerInvariant() }
            $answers.Add([ordered]@{
                    type = (ConvertTo-OpenPathQtypeName -Value $type)
                    ttl = [int]$ttl
                    rdataHex = $hex
                })
        }
    }
    return [ordered]@{
        rcode = [int]$rcode
        rcodeName = ConvertFrom-OpenPathRcodeName -Rcode ([int]$rcode)
        flags = [ordered]@{
            qr = (($flags -band 0x8000) -ne 0)
            aa = (($flags -band 0x0400) -ne 0)
            tc = (($flags -band 0x0200) -ne 0)
            rd = (($flags -band 0x0100) -ne 0)
            ra = (($flags -band 0x0080) -ne 0)
        }
        question = $question
        answers = @($answers)
    }
}

function New-OpenPathMockDnsResponse {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Query,
        [Parameter(Mandatory = $true)]$Question,
        [Parameter(Mandatory = $true)]$Behavior
    )
    $kind = 'answer'
    $kindValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'kind'
    if ($kindValue) { $kind = [string]$kindValue }
    $rcode = 0
    switch ($kind) {
        'answer' { $rcode = 0 }
        'nxdomain' { $rcode = 3 }
        'servfail' { $rcode = 2 }
        'refused' { $rcode = 5 }
        default { throw "Unknown mock DNS behavior kind: $kind" }
    }
    $ttl = 60
    $ttlValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'ttl'
    if ($null -ne $ttlValue) { $ttl = [int]$ttlValue }

    $responseAnswers = [System.Collections.Generic.List[byte[]]]::new()
    if ($kind -eq 'answer') {
        $answerType = $Question.TypeValue
        if ($answerType -eq 255) { $answerType = 1 }
        $answerRdata = $null
        if ($answerType -eq 1) {
            $address = '198.51.100.10'
            $addressValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'a'
            if ($addressValue) { $address = [string]$addressValue }
            $answerRdata = [System.Net.IPAddress]::Parse($address).GetAddressBytes()
        }
        elseif ($answerType -eq 28) {
            $address = '2001:db8::10'
            $addressValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'aaaa'
            if ($addressValue) { $address = [string]$addressValue }
            $answerRdata = [System.Net.IPAddress]::Parse($address).GetAddressBytes()
        }
        elseif ($answerType -eq 65) {
            $hex = '000100'
            $hexValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'httpsRdataHex'
            if ($hexValue) { $hex = [string]$hexValue }
            $bytes = [System.Collections.Generic.List[byte]]::new()
            for ($i = 0; ($i + 1) -lt $hex.Length; $i += 2) {
                $bytes.Add([Convert]::ToByte($hex.Substring($i, 2), 16))
            }
            $answerRdata = $bytes.ToArray()
        }
        if ($null -ne $answerRdata) {
            $answer = [System.Collections.Generic.List[byte]]::new()
            $answer.Add(0xC0); $answer.Add(0x0C)
            Add-OpenPathUInt16 -List $answer -Value $answerType
            Add-OpenPathUInt16 -List $answer -Value 1
            Add-OpenPathUInt32 -List $answer -Value ([uint32]$ttl)
            Add-OpenPathUInt16 -List $answer -Value $answerRdata.Length
            Add-OpenPathBytes -List $answer -Bytes $answerRdata
            $responseAnswers.Add($answer.ToArray())
        }
    }

    $packet = [System.Collections.Generic.List[byte]]::new()
    Add-OpenPathUInt16 -List $packet -Value $Question.Id
    $flags = 0x8000 -bor 0x0080 -bor ($Question.Flags -band 0x0100) -bor ($rcode -band 0xF)
    Add-OpenPathUInt16 -List $packet -Value $flags
    Add-OpenPathUInt16 -List $packet -Value 1
    Add-OpenPathUInt16 -List $packet -Value $responseAnswers.Count
    Add-OpenPathUInt16 -List $packet -Value 0
    Add-OpenPathUInt16 -List $packet -Value 0
    $questionBytes = [byte[]]$Query[12..($Question.QuestionEnd - 1)]
    Add-OpenPathBytes -List $packet -Bytes $questionBytes
    foreach ($answer in $responseAnswers) {
        Add-OpenPathBytes -List $packet -Bytes $answer
    }
    return $packet.ToArray()
}

function Invoke-OpenPathMockDnsServer {
    param(
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)][string]$BehaviorPath,
        [Parameter(Mandatory = $true)][string]$HitLogPath
    )
    $behavior = [System.IO.File]::ReadAllText($BehaviorPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $udp = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, $Port))
    try {
        while ($true) {
            $remote = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
            $packet = $udp.Receive([ref]$remote)
            try {
                $question = Get-OpenPathDnsQuestionFromQuery -Packet $packet
                $hit = ([ordered]@{ qname = $question.Name.ToLowerInvariant(); qtype = $question.TypeValue } | ConvertTo-Json -Compress) + "`n"
                [System.IO.File]::AppendAllText($HitLogPath, $hit, $script:Utf8NoBom)
                $kind = 'answer'
                $kindValue = Get-OpenPathGoldenPropertyValue -Object $behavior -Name 'kind'
                if ($kindValue) { $kind = [string]$kindValue }
                if ($kind -eq 'silent') { continue }
                $delayMsValue = Get-OpenPathGoldenPropertyValue -Object $behavior -Name 'delayMs'
                if ($null -ne $delayMsValue -and [int]$delayMsValue -gt 0) {
                    Start-Sleep -Milliseconds ([int]$delayMsValue)
                }
                $response = New-OpenPathMockDnsResponse -Query $packet -Question $question -Behavior $behavior
                [void]$udp.Send($response, $response.Length, $remote)
            }
            catch {
                continue
            }
        }
    }
    finally {
        $udp.Dispose()
    }
}

function Get-OpenPathFreeUdpPort {
    $listener = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 0))
    try {
        return $listener.Client.LocalEndPoint.Port
    }
    finally {
        $listener.Dispose()
    }
}

function Invoke-OpenPathGoldenDnsWireQuery {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$Type,
        [string]$Transport = 'udp',
        [int]$TimeoutMs = 6000,
        [switch]$AllowTimeout
    )
    $typeValue = Get-OpenPathQtypeValue -Type $Type
    $packet = [System.Collections.Generic.List[byte]]::new()
    Add-OpenPathUInt16 -List $packet -Value (0x5000 -bor ($script:QueryCounter++ -band 0x0FFF))
    Add-OpenPathUInt16 -List $packet -Value 0x0100
    Add-OpenPathUInt16 -List $packet -Value 1
    Add-OpenPathUInt16 -List $packet -Value 0
    Add-OpenPathUInt16 -List $packet -Value 0
    Add-OpenPathUInt16 -List $packet -Value 0
    foreach ($label in @($Name.TrimEnd('.').Split('.'))) {
        $labelBytes = [System.Text.Encoding]::ASCII.GetBytes($label)
        $packet.Add([byte]$labelBytes.Length)
        Add-OpenPathBytes -List $packet -Bytes $labelBytes
    }
    $packet.Add(0)
    Add-OpenPathUInt16 -List $packet -Value $typeValue
    Add-OpenPathUInt16 -List $packet -Value 1
    $queryBytes = $packet.ToArray()

    if ($Transport -eq 'tcp') {
        $client = [System.Net.Sockets.TcpClient]::new()
        try {
            $client.Connect([System.Net.IPAddress]::Loopback, 53)
            $stream = $client.GetStream()
            $stream.ReadTimeout = $TimeoutMs
            $stream.WriteTimeout = $TimeoutMs
            $lengthBytes = [byte[]]@([byte](($queryBytes.Length -shr 8) -and 0xFF), [byte]($queryBytes.Length -and 0xFF))
            $stream.Write($lengthBytes, 0, 2)
            $stream.Write($queryBytes, 0, $queryBytes.Length)
            $responseLengthBytes = New-Object byte[] 2
            $read = 0
            while ($read -lt 2) {
                $chunk = $stream.Read($responseLengthBytes, $read, 2 - $read)
                if ($chunk -le 0) { throw 'TCP DNS response header EOF' }
                $read += $chunk
            }
            $responseLength = ([int]$responseLengthBytes[0] -shl 8) -bor [int]$responseLengthBytes[1]
            $responseBytes = New-Object byte[] $responseLength
            $read = 0
            while ($read -lt $responseLength) {
                $chunk = $stream.Read($responseBytes, $read, $responseLength - $read)
                if ($chunk -le 0) { throw 'TCP DNS response body EOF' }
                $read += $chunk
            }
            return $responseBytes
        }
        finally {
            $client.Dispose()
        }
    }
    else {
        $udp = [System.Net.Sockets.UdpClient]::new([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0))
        try {
            $udp.Client.ReceiveTimeout = $TimeoutMs
            $sendEndpoint = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Loopback, 53)
            [void]$udp.Send($queryBytes, $queryBytes.Length, $sendEndpoint)
            $remote = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
            try {
                return $udp.Receive([ref]$remote)
            }
            catch {
                if ($AllowTimeout) { return $null }
                throw
            }
        }
        finally {
            $udp.Dispose()
        }
    }
}

function New-OpenPathGoldenQueryObject {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$QName,
        [Parameter(Mandatory = $true)][string]$QType,
        [AllowNull()]$Response = $null,
        [bool]$TimedOut = $false,
        [AllowEmptyCollection()][string[]]$UpstreamHits = @()
    )
    return [ordered]@{
        name = $Name
        qname = $QName
        qtype = $QType
        transport = 'udp'
        timedOut = $TimedOut
        response = $Response
        upstreamHits = @($UpstreamHits | Sort-Object -Unique)
    }
}

function Get-OpenPathProtocolFlags {
    param([bool]$Aa = $false)
    return [ordered]@{
        qr = $true
        aa = $Aa
        tc = $false
        rd = $true
        ra = $true
    }
}

function New-OpenPathGoldenResponse {
    param(
        [Parameter(Mandatory = $true)][string]$QName,
        [Parameter(Mandatory = $true)][string]$QType,
        [int]$Rcode = 0,
        [bool]$Aa = $false,
        [AllowEmptyCollection()][object[]]$Answers = @()
    )
    return [ordered]@{
        rcode = $Rcode
        rcodeName = ConvertFrom-OpenPathRcodeName -Rcode $Rcode
        flags = Get-OpenPathProtocolFlags -Aa $Aa
        question = [ordered]@{
            qname = $QName
            qtype = $QType
            qtypeValue = (Get-OpenPathQtypeValue -Type $QType)
            qclass = 'IN'
        }
        answers = @($Answers)
    }
}

function New-OpenPathGoldenAnswer {
    param(
        [Parameter(Mandatory = $true)][string]$Type,
        [int]$Ttl = 60,
        [AllowNull()][string]$Address = $null,
        [AllowNull()][string]$RdataHex = $null
    )
    $answer = [ordered]@{ type = $Type; ttl = $Ttl }
    if ($null -ne $Address) { $answer['address'] = $Address }
    if ($null -ne $RdataHex) { $answer['rdataHex'] = $RdataHex }
    return $answer
}

function New-OpenPathGoldenUpstreamAnswerResponse {
    param(
        [Parameter(Mandatory = $true)][string]$QName,
        [Parameter(Mandatory = $true)][string]$QType,
        [Parameter(Mandatory = $true)]$Behavior
    )
    $ttl = 60
    $ttlValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'ttl'
    if ($null -ne $ttlValue) { $ttl = [int]$ttlValue }
    $answers = @()
    if ($QType -eq 'A' -or $QType -eq 'ANY') {
        $address = '198.51.100.10'
        $addressValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'a'
        if ($addressValue) { $address = [string]$addressValue }
        $answers = @(New-OpenPathGoldenAnswer -Type 'A' -Ttl $ttl -Address $address)
    }
    elseif ($QType -eq 'AAAA') {
        $address = '2001:db8::10'
        $addressValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'aaaa'
        if ($addressValue) { $address = [string]$addressValue }
        $answers = @(New-OpenPathGoldenAnswer -Type 'AAAA' -Ttl $ttl -Address $address)
    }
    elseif ($QType -eq 'HTTPS') {
        $hex = '000100'
        $hexValue = Get-OpenPathGoldenPropertyValue -Object $Behavior -Name 'httpsRdataHex'
        if ($hexValue) { $hex = [string]$hexValue }
        $answers = @(New-OpenPathGoldenAnswer -Type 'HTTPS' -Ttl $ttl -RdataHex $hex)
    }
    return New-OpenPathGoldenResponse -QName $QName -QType $QType -Rcode 0 -Aa $false -Answers $answers
}

function New-OpenPathGoldenDefaultBehavior {
    param(
        [string]$A = '198.51.100.10',
        [string]$Aaaa = '2001:db8::10',
        [string]$HttpsRdataHex = '000100',
        [int]$Ttl = 60,
        [string]$Kind = 'answer',
        [int]$DelayMs = 0
    )
    $behavior = [ordered]@{ kind = $Kind; delayMs = $DelayMs }
    if ($Kind -eq 'answer') {
        $behavior['a'] = $A
        $behavior['aaaa'] = $Aaaa
        $behavior['httpsRdataHex'] = $HttpsRdataHex
        $behavior['ttl'] = $Ttl
    }
    return $behavior
}

function New-OpenPathGoldenPolicy {
    param(
        [int]$MaxDomains = 500,
        [string[]]$WhitelistedDomains = @(),
        [string[]]$BlockedSubdomains = @(),
        [string[]]$RuntimeDependencies = @(),
        [string[]]$CaptivePortalDomains = @(),
        [string[]]$AllowedHosts = @(),
        [string[]]$ControlDomains = @(),
        [bool]$ClassroomDisabled = $false,
        [string]$PortalMarkerMode = 'none',
        [bool]$StaleFailsafeActive = $false,
        [string]$DnsFailureMode = 'none'
    )
    return [ordered]@{
        maxDomains = $MaxDomains
        whitelistedDomains = @($WhitelistedDomains)
        blockedSubdomains = @($BlockedSubdomains)
        runtimeDependencies = @($RuntimeDependencies)
        captivePortalDomains = @($CaptivePortalDomains)
        allowedHosts = @($AllowedHosts)
        controlDomains = @($ControlDomains)
        classroomDisabled = $ClassroomDisabled
        portalMarkerMode = $PortalMarkerMode
        staleFailsafeActive = $StaleFailsafeActive
        dnsFailureMode = $DnsFailureMode
    }
}

function New-OpenPathGoldenUpstreams {
    param(
        [string[]]$Primary = @(),
        [string[]]$Portal = @(),
        [AllowNull()][object]$PortalMarkerUpstream = $null,
        [Parameter(Mandatory = $true)][hashtable]$Behaviors
    )
    $orderedBehaviors = [ordered]@{}
    foreach ($name in @($Primary + $Portal | Select-Object -Unique)) {
        if (-not $Behaviors.ContainsKey($name)) {
            throw "Missing upstream behavior for $name"
        }
        $orderedBehaviors[$name] = $Behaviors[$name]
    }
    return [ordered]@{
        primary = @($Primary)
        portal = @($Portal)
        portalMarkerUpstream = $PortalMarkerUpstream
        behaviors = $orderedBehaviors
    }
}

function New-OpenPathGoldenQueryDef {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][string]$QName,
        [Parameter(Mandatory = $true)][string]$QType,
        [Parameter(Mandatory = $true)][string]$ExpectedRcode,
        [AllowEmptyCollection()][object[]]$ExpectedAnswers = @(),
        [bool]$AaLocally = $false,
        [AllowEmptyCollection()][string[]]$ExpectedUpstreams = @(),
        [AllowNull()][string]$ExpectedAnswerUpstream = $null
    )
    return [ordered]@{
        name = $Name
        qname = $QName
        qtype = $QType
        expectedRcode = $ExpectedRcode
        expectedAnswers = @($ExpectedAnswers)
        aa = $AaLocally
        expectedUpstreams = @($ExpectedUpstreams)
        answerUpstream = $ExpectedAnswerUpstream
    }
}

function Get-OpenPathGoldenCaseDefinitions {
    $cases = [System.Collections.Generic.List[object]]::new()

    $definedBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.11' -Aaaa '2001:db8::11' -Ttl 60) }

    $cases.Add([ordered]@{
            name = 'protected-normal'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy `
                    -MaxDomains 500 `
                    -WhitelistedDomains @('allowed.example.test', 'blocked-parent.example.test') `
                    -BlockedSubdomains @('ads.blocked-parent.example.test') `
                    -RuntimeDependencies @('exact-dependency.example.test') `
                    -CaptivePortalDomains @('portal.internal.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $definedBehavior)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'allowed-exact-a' -QName 'allowed.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'allowed-subdomain-a' -QName 'sub.allowed.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'blocked-parent-still-resolves' -QName 'blocked-parent.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'blocked-subdomain-exact' -QName 'ads.blocked-parent.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'blocked-subdomain-child' -QName 'child.ads.blocked-parent.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'runtime-dependency-exact' -QName 'exact-dependency.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'runtime-dependency-subdomain-rejected' -QName 'sub.exact-dependency.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'portal-domain-without-portal-upstreams-uses-primary' -QName 'portal.internal.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'unlisted-domain' -QName 'unlisted.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'control-probe-local' -QName 'openpath-control.local' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'essential-domain' -QName 'addons.mozilla.org' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
            )
        })

    $truncatedDomains = @()
    for ($i = 1; $i -le 501; $i++) {
        $truncatedDomains += ('d{0:000}.trunc.test' -f $i)
    }
    $cases.Add([ordered]@{
            name = 'protected-max-domains-500'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -MaxDomains 500 -WhitelistedDomains $truncatedDomains)
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $definedBehavior)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'first-allowed' -QName 'd001.trunc.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'five-hundredth-allowed' -QName 'd500.trunc.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'five-hundred-first-truncated' -QName 'd501.trunc.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
            )
        })

    $sslipWhitelistBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.21' -Aaaa '2001:db8::21' -Ttl 60) }
    $sslipWhitelistedQ = @()
    foreach ($entry in @(
            @{ label = 'dotted'; name = '203.0.113.10.sslip.io'; ip = '203.0.113.10'; synth = $true },
            @{ label = 'dashed-subdomain'; name = 'sub.198-51-100-20.sslip.io'; ip = '198.51.100.20'; synth = $true },
            @{ label = 'dashed-prefix-not-ip'; name = 'prefix-203-0-113-30.sslip.io'; ip = $null; synth = $false }
        )) {
        $qName = [string]$entry.name
        $label = [string]$entry.label
        foreach ($qtype in @('A', 'AAAA', 'HTTPS', 'ANY')) {
            if ($entry.synth) {
                if ($qtype -eq 'A' -or $qtype -eq 'ANY') {
                    $sslipWhitelistedQ += (New-OpenPathGoldenQueryDef -Name "$label-$($qtype.ToLowerInvariant())" -QName $qName -QType $qtype -ExpectedRcode 'NOERROR' -AaLocally $true -ExpectedAnswers @((New-OpenPathGoldenAnswer -Type 'A' -Ttl 300 -Address ([string]$entry.ip))))
                }
                else {
                    $sslipWhitelistedQ += (New-OpenPathGoldenQueryDef -Name "$label-$($qtype.ToLowerInvariant())" -QName $qName -QType $qtype -ExpectedRcode 'NOERROR' -AaLocally $true)
                }
            }
            else {
                $sslipWhitelistedQ += (New-OpenPathGoldenQueryDef -Name "$label-$($qtype.ToLowerInvariant())" -QName $qName -QType $qtype -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
            }
        }
    }
    $sslipWhitelistedQ += (New-OpenPathGoldenQueryDef -Name 'whitelisted-sslip-subdomain-synthesized' -QName 'child.203.0.113.10.sslip.io' -QType 'A' -ExpectedRcode 'NOERROR' -AaLocally $true -ExpectedAnswers @((New-OpenPathGoldenAnswer -Type 'A' -Ttl 300 -Address '203.0.113.10')))
    $sslipWhitelistedQ += (New-OpenPathGoldenQueryDef -Name 'whitelisted-prefix-subdomain-forwarded' -QName 'child.prefix-203-0-113-30.sslip.io' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
    $cases.Add([ordered]@{
            name = 'protected-sslip-whitelisted'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('203.0.113.10.sslip.io', 'sub.198-51-100-20.sslip.io', 'prefix-203-0-113-30.sslip.io'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $sslipWhitelistBehavior)
            queries = @($sslipWhitelistedQ)
        })

    $runtimeSslipBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.22' -Aaaa '2001:db8::22' -Ttl 60) }
    $runtimeSslipQ = @()
    foreach ($qtype in @('A', 'AAAA', 'HTTPS', 'ANY')) {
        $runtimeSslipQ += (New-OpenPathGoldenQueryDef -Name "runtime-sslip-$($qtype.ToLowerInvariant())" -QName 'dep.192-0-2-10.sslip.io' -QType $qtype -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
    }
    $runtimeSslipQ += (New-OpenPathGoldenQueryDef -Name 'runtime-sslip-subdomain-rejected' -QName 'child.dep.192-0-2-10.sslip.io' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
    $runtimeSslipQ += (New-OpenPathGoldenQueryDef -Name 'runtime-exact-normal' -QName 'exact-dependency.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
    $runtimeSslipQ += (New-OpenPathGoldenQueryDef -Name 'runtime-exact-normal-subdomain-rejected' -QName 'sub.exact-dependency.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
    $cases.Add([ordered]@{
            name = 'protected-runtime-dependency-sslip'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('anchor.example.test') -RuntimeDependencies @('dep.192-0-2-10.sslip.io', 'exact-dependency.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $runtimeSslipBehavior)
            queries = @($runtimeSslipQ)
        })

    $unlistedSslipBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.23' -Aaaa '2001:db8::23' -Ttl 60) }
    $unlistedSslipQ = @()
    foreach ($name in @('203.0.113.55.sslip.io', 'sub.198-51-100-55.sslip.io')) {
        foreach ($qtype in @('A', 'AAAA', 'HTTPS', 'ANY')) {
            $label = $name.Replace('.', '-')
            $unlistedSslipQ += (New-OpenPathGoldenQueryDef -Name "unlisted-sslip-$label-$($qtype.ToLowerInvariant())" -QName $name -QType $qtype -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
        }
    }
    $unlistedSslipQ += (New-OpenPathGoldenQueryDef -Name 'unlisted-sslip-prefix' -QName 'prefix-203-0-113-55.sslip.io' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
    $unlistedSslipQ += (New-OpenPathGoldenQueryDef -Name 'ordinary-allowed-domain-still-resolves' -QName 'allowed.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
    $cases.Add([ordered]@{
            name = 'protected-unlisted-sslip'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('allowed.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $unlistedSslipBehavior)
            queries = @($unlistedSslipQ)
        })

    $precedenceBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.24' -Aaaa '2001:db8::24' -Ttl 60) }
    $cases.Add([ordered]@{
            name = 'protected-blocked-and-essential-precedence'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy `
                    -WhitelistedDomains @('parent.example.test') `
                    -BlockedSubdomains @('ads.parent.example.test', 'www.microsoft.com', 'addons.mozilla.org', 'detectportal.firefox.com'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $precedenceBehavior)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'parent-allowed' -QName 'parent.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'parent-subdomain-allowed' -QName 'www.parent.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'blocked-child-nxdomain' -QName 'ads.parent.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'blocked-grandchild-nxdomain' -QName 'child.ads.parent.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'essential-microsoft-protected' -QName 'www.microsoft.com' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'essential-firefox-amo-protected' -QName 'addons.mozilla.org' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'essential-firefox-probe-protected' -QName 'detectportal.firefox.com' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
            )
        })

    $splitBehavior = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.25' -Aaaa '2001:db8::25' -Ttl 60)
        'portal-1' = (New-OpenPathGoldenDefaultBehavior -A '10.77.0.53' -Aaaa '2001:db8:77::53' -Ttl 60)
    }
    $cases.Add([ordered]@{
            name = 'protected-split-dns-portal-upstreams'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('allowed.example.test') -CaptivePortalDomains @('portal.internal.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Portal @('portal-1') -Behaviors $splitBehavior)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'portal-domain-goes-to-portal-upstream' -QName 'portal.internal.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
                (New-OpenPathGoldenQueryDef -Name 'portal-subdomain-goes-to-portal-upstream' -QName 'sub.portal.internal.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
                (New-OpenPathGoldenQueryDef -Name 'allowed-domain-stays-on-primary' -QName 'allowed.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'probe-domain-stays-on-primary' -QName 'detectportal.firefox.com' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'unlisted-domain-nxdomain' -QName 'unlisted.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
            )
        })

    $limitedBehavior = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.26' -Aaaa '2001:db8::26' -Ttl 60)
        'portal-1' = (New-OpenPathGoldenDefaultBehavior -A '10.77.0.54' -Aaaa '2001:db8:77::54' -Ttl 60)
    }
    $limitedQ = @(
        (New-OpenPathGoldenQueryDef -Name 'configured-portal-domain' -QName 'portal.internal.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
        (New-OpenPathGoldenQueryDef -Name 'configured-portal-subdomain' -QName 'sub.portal.internal.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
        (New-OpenPathGoldenQueryDef -Name 'configured-portal-sslip-a-synthesized' -QName 'portal.127.0.0.1.sslip.io' -QType 'A' -ExpectedRcode 'NOERROR' -AaLocally $true -ExpectedAnswers @((New-OpenPathGoldenAnswer -Type 'A' -Ttl 300 -Address '127.0.0.1')))
        (New-OpenPathGoldenQueryDef -Name 'configured-portal-sslip-any-synthesized' -QName 'portal.127.0.0.1.sslip.io' -QType 'ANY' -ExpectedRcode 'NOERROR' -AaLocally $true -ExpectedAnswers @((New-OpenPathGoldenAnswer -Type 'A' -Ttl 300 -Address '127.0.0.1')))
        (New-OpenPathGoldenQueryDef -Name 'configured-portal-sslip-aaaa-nodata' -QName 'portal.127.0.0.1.sslip.io' -QType 'AAAA' -ExpectedRcode 'NOERROR' -AaLocally $true)
        (New-OpenPathGoldenQueryDef -Name 'configured-portal-sslip-https-nodata' -QName 'portal.127.0.0.1.sslip.io' -QType 'HTTPS' -ExpectedRcode 'NOERROR' -AaLocally $true)
        (New-OpenPathGoldenQueryDef -Name 'allowed-host-exact-forwarded' -QName 'recovery.exact.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
        (New-OpenPathGoldenQueryDef -Name 'allowed-host-subdomain-nxdomain' -QName 'sub.recovery.exact.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
        (New-OpenPathGoldenQueryDef -Name 'probe-domain-forwarded' -QName 'detectportal.firefox.com' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
        (New-OpenPathGoldenQueryDef -Name 'ordinary-whitelist-suspended' -QName 'ordinary.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
        (New-OpenPathGoldenQueryDef -Name 'unlisted-domain-nxdomain' -QName 'unlisted.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
    )
    foreach ($qtype in @('A', 'AAAA', 'HTTPS', 'ANY')) {
        $limitedQ += (New-OpenPathGoldenQueryDef -Name "allowed-host-sslip-$($qtype.ToLowerInvariant())-forwarded" -QName 'allowed.198-51-100-77.sslip.io' -QType $qtype -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('portal-1') -ExpectedAnswerUpstream 'portal-1')
    }
    $cases.Add([ordered]@{
            name = 'captive-portal-limited'
            mode = 'CaptivePortalLimited'
            policy = (New-OpenPathGoldenPolicy `
                    -WhitelistedDomains @('ordinary.example.test') `
                    -CaptivePortalDomains @('portal.internal.test', 'portal.127.0.0.1.sslip.io') `
                    -AllowedHosts @('recovery.exact.test', 'allowed.198-51-100-77.sslip.io') `
                    -PortalMarkerMode 'limited')
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Portal @('portal-1') -PortalMarkerUpstream 'portal-1' -Behaviors $limitedBehavior)
            queries = @($limitedQ)
        })

    $staleBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.27' -Aaaa '2001:db8::27' -Ttl 60) }
    $cases.Add([ordered]@{
            name = 'stale-failsafe-control-domains'
            mode = 'StaleFailsafe'
            policy = (New-OpenPathGoldenPolicy `
                    -WhitelistedDomains @('old.allowed.test') `
                    -ControlDomains @('api.control.test', 'whitelist.control.test') `
                    -StaleFailsafeActive $true)
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $staleBehavior)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'api-control-domain' -QName 'api.control.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'whitelist-control-domain' -QName 'whitelist.control.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'control-domain-subdomain' -QName 'sub.api.control.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'old-whitelist-suspended' -QName 'old.allowed.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'unlisted-domain-nxdomain' -QName 'unlisted.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
                (New-OpenPathGoldenQueryDef -Name 'essential-domain-resolves' -QName 'addons.mozilla.org' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'unlisted-sslip-nxdomain' -QName '203.0.113.55.sslip.io' -QType 'A' -ExpectedRcode 'NXDOMAIN' -AaLocally $true)
            )
        })

    $failOpenBehavior = @{ 'primary-1' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.28' -Aaaa '2001:db8::28' -Ttl 60) }
    $cases.Add([ordered]@{
            name = 'fail-open-classroom-disabled'
            mode = 'FailOpen'
            policy = (New-OpenPathGoldenPolicy `
                    -WhitelistedDomains @('old.allowed.test') `
                    -ClassroomDisabled $true `
                    -DnsFailureMode 'open')
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1') -Behaviors $failOpenBehavior)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'ordinary-domain-forwarded' -QName 'ordinary.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'unlisted-domain-forwarded' -QName 'unlisted.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'unlisted-sslip-forwarded' -QName '203.0.113.55.sslip.io' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
                (New-OpenPathGoldenQueryDef -Name 'essential-domain-forwarded' -QName 'addons.mozilla.org' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1') -ExpectedAnswerUpstream 'primary-1')
            )
        })

    $raceBehaviors = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -Kind 'servfail' -DelayMs 0)
        'primary-2' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.42' -DelayMs 250)
    }
    $cases.Add([ordered]@{
            name = 'upstream-race-servfail-vs-answer'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('race.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1', 'primary-2') -Behaviors $raceBehaviors)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'servfail-fast-answer-slow' -QName 'race.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1', 'primary-2') -ExpectedAnswerUpstream 'primary-2')
            )
        })

    $raceRefusedBehaviors = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -Kind 'refused' -DelayMs 0)
        'primary-2' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.43' -DelayMs 250)
    }
    $cases.Add([ordered]@{
            name = 'upstream-race-refused-vs-answer'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('race.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1', 'primary-2') -Behaviors $raceRefusedBehaviors)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'refused-fast-answer-slow' -QName 'race.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1', 'primary-2') -ExpectedAnswerUpstream 'primary-2')
            )
        })

    $raceNxdomainBehaviors = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -Kind 'nxdomain' -DelayMs 0)
        'primary-2' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.44' -DelayMs 250)
    }
    $cases.Add([ordered]@{
            name = 'upstream-race-nxdomain-vs-answer'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('race.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1', 'primary-2') -Behaviors $raceNxdomainBehaviors)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'nxdomain-fast-answer-slow' -QName 'race.example.test' -QType 'A' -ExpectedRcode 'NXDOMAIN' -ExpectedUpstreams @('primary-1', 'primary-2'))
            )
        })

    $raceSilentBehaviors = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -Kind 'silent' -DelayMs 0)
        'primary-2' = (New-OpenPathGoldenDefaultBehavior -A '198.51.100.45' -DelayMs 100)
    }
    $cases.Add([ordered]@{
            name = 'upstream-race-silent-vs-answer'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('race.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1', 'primary-2') -Behaviors $raceSilentBehaviors)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'silent-vs-answer' -QName 'race.example.test' -QType 'A' -ExpectedRcode 'NOERROR' -ExpectedUpstreams @('primary-1', 'primary-2') -ExpectedAnswerUpstream 'primary-2')
            )
        })

    $raceAllFailBehaviors = @{
        'primary-1' = (New-OpenPathGoldenDefaultBehavior -Kind 'servfail' -DelayMs 0)
        'primary-2' = (New-OpenPathGoldenDefaultBehavior -Kind 'refused' -DelayMs 50)
    }
    $cases.Add([ordered]@{
            name = 'upstream-race-all-fail'
            mode = 'Protected'
            policy = (New-OpenPathGoldenPolicy -WhitelistedDomains @('race.example.test'))
            upstreams = (New-OpenPathGoldenUpstreams -Primary @('primary-1', 'primary-2') -Behaviors $raceAllFailBehaviors)
            queries = @(
                (New-OpenPathGoldenQueryDef -Name 'all-upstreams-fail' -QName 'race.example.test' -QType 'A' -ExpectedRcode 'SERVFAIL' -ExpectedUpstreams @('primary-1', 'primary-2'))
            )
        })

    return @($cases)
}

function Get-OpenPathGoldenCaseDefinitionByName {
    param([Parameter(Mandatory = $true)][string]$Name)
    foreach ($definition in @(Get-OpenPathGoldenCaseDefinitions)) {
        if ($definition.name -eq $Name) { return $definition }
    }
    throw "Golden case definition not found: $Name"
}

function Start-OpenPathMockUpstreamProcess {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][int]$Port,
        [Parameter(Mandatory = $true)]$Behavior,
        [Parameter(Mandatory = $true)][string]$WorkRoot
    )
    $behaviorPath = Join-Path $WorkRoot ("behavior-$Name.json")
    $hitLogPath = Join-Path $WorkRoot ("hits-$Name.log")
    $behavior | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $behaviorPath -Encoding UTF8
    [System.IO.File]::WriteAllText($hitLogPath, '', $script:Utf8NoBom)
    $shell = (Get-Process -Id $PID).Path
    $process = Start-Process -FilePath $shell -ArgumentList @(
        '-NoProfile',
        '-File', $PSCommandPath,
        '--mock-dns-server',
        [string]$Port,
        $behaviorPath,
        $hitLogPath
    ) -WindowStyle Hidden -PassThru
    return [PSCustomObject]@{
        Name = $Name
        Port = $Port
        BehaviorPath = $behaviorPath
        HitLogPath = $hitLogPath
        Process = $process
    }
}

function Read-OpenPathMockHitsForKey {
    param(
        [Parameter(Mandatory = $true)]$Servers,
        [Parameter(Mandatory = $true)][string]$QName,
        [Parameter(Mandatory = $true)][string]$QType
    )
    $typeValue = Get-OpenPathQtypeValue -Type $QType
    $hits = [System.Collections.Generic.List[string]]::new()
    foreach ($server in @($Servers)) {
        if (-not (Test-Path -LiteralPath $server.HitLogPath)) { continue }
        $lines = [System.IO.File]::ReadAllLines($server.HitLogPath, [System.Text.Encoding]::UTF8)
        foreach ($line in $lines) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $entry = $line | ConvertFrom-Json
            if ([string]$entry.qname -ieq $QName.TrimEnd('.').ToLowerInvariant() -and [int]$entry.qtype -eq $typeValue) {
                $hits.Add($server.Name)
            }
        }
    }
    return @($hits | Sort-Object -Unique)
}

function Clear-OpenPathMockHits {
    param([Parameter(Mandatory = $true)]$Servers)
    foreach ($server in @($Servers)) {
        [System.IO.File]::WriteAllText($server.HitLogPath, '', $script:Utf8NoBom)
    }
}

function Set-OpenPathAcrylicIniValue {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Key,
        [AllowEmptyString()][string]$Value = ''
    )
    $content = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $pattern = "(?m)^$([regex]::Escape($Key))=.*$"
    $replacement = "$Key=$Value"
    if ($content -match $pattern) {
        $content = [regex]::Replace($content, $pattern, $replacement)
    }
    else {
        $content = $content.TrimEnd() + "`n" + $replacement + "`n"
    }
    [System.IO.File]::WriteAllText($Path, $content, $script:Utf8NoBom)
}

function Set-OpenPathGoldenAclCaseConfiguration {
    param(
        [Parameter(Mandatory = $true)]$Definition,
        [Parameter(Mandatory = $true)]$ServerEntry
    )
    $policy = $Definition.policy
    $mode = [string]$Definition.mode
    $dnsModule = Get-Module -Name DNS
    $captiveModule = Get-Module -Name CaptivePortal
    $acrylicPath = Get-AcrylicPath
    if (-not $acrylicPath) { throw 'Acrylic DNS Proxy is not installed on this runner.' }
    $hostsPath = Join-Path $acrylicPath 'AcrylicHosts.txt'
    $iniPath = Join-Path $acrylicPath 'AcrylicConfiguration.ini'

    $config = [ordered]@{
        primaryDNS = '203.0.113.1'
        secondaryDNS = '203.0.113.2'
        maxDomains = [int]$policy.maxDomains
        captivePortalDomains = @($policy.captivePortalDomains)
        failureMode = 'protected'
        enableFirewall = $false
        enableBrowserPolicies = $false
    }
    $configPath = Join-Path (Join-Path $script:LiveOpenPathRoot 'data') 'config.json'
    [System.IO.File]::WriteAllText($configPath, ($config | ConvertTo-Json -Depth 8), $script:Utf8NoBom)

    $portalAddresses = @()
    foreach ($name in @($Definition.upstreams.portal)) {
        $portalAddresses += [string]$ServerEntry[$name].Address
    }
    & $dnsModule {
        param([string[]]$MockPortalUpstreams)
        $script:OpenPathGoldenMockPortalUpstreams = $MockPortalUpstreams
        function script:Get-OpenPathSplitDnsPortalUpstreams {
            param([string[]]$ExcludeAddresses = @())
            return @($script:OpenPathGoldenMockPortalUpstreams | Where-Object { $_ -notin $ExcludeAddresses })
        }
    } $portalAddresses

    $whitelist = @()
    $blocked = @()
    $runtime = @()
    $portal = @()
    if ($mode -eq 'Protected') {
        $whitelist = @($policy.whitelistedDomains)
        $blocked = @($policy.blockedSubdomains)
        $runtime = @($policy.runtimeDependencies)
        $portal = @($policy.captivePortalDomains)
    }
    elseif ($mode -eq 'StaleFailsafe') {
        $whitelist = @($policy.controlDomains)
    }

    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'TertiaryServerAddress' -Value ''
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'TertiaryServerPort' -Value '53'
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'TertiaryServerDomainNameAffinityMask' -Value ''
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'QuaternaryServerAddress' -Value ''
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'QuaternaryServerPort' -Value '53'
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'QuaternaryServerDomainNameAffinityMask' -Value ''

    if ($mode -eq 'CaptivePortalLimited') {
        $allowedHosts = @($policy.allowedHosts)
        $limitedRecoveryDomains = @((@($allowedHosts) + @($policy.captivePortalDomains)) | Select-Object -Unique)
        $definitionObject = & $captiveModule {
            param([string[]]$RecoveryDomains)
            return (New-OpenPathLimitedCaptivePortalHostsDefinition -PortalRecoveryDomains $RecoveryDomains -UpstreamDns '127.0.0.1')
        } $limitedRecoveryDomains
        $content = & $captiveModule {
            param($CaptiveDefinition)
            return (ConvertTo-AcrylicHostsContent -Definition $CaptiveDefinition)
        } $definitionObject
        [System.IO.File]::WriteAllText($hostsPath, [string]$content, $script:Utf8NoBom)
        $configured = & $captiveModule {
            param([string[]]$RecoveryDomains)
            return (Set-OpenPathLimitedCaptivePortalAcrylicConfiguration -UpstreamDns '127.0.0.1' -PortalRecoveryDomains $RecoveryDomains -SkipPolicyStateLock)
        } $limitedRecoveryDomains
        if (-not [bool]$configured) { throw 'Set-OpenPathLimitedCaptivePortalAcrylicConfiguration failed.' }
    }
    else {
        $dnsSettings = [PSCustomObject]@{
            PrimaryDNS = '203.0.113.1'
            SecondaryDNS = '203.0.113.2'
            MaxDomains = [int]$policy.maxDomains
        }
        $hostDefinition = & $dnsModule {
            param($Whitelisted, $Blocked, $Runtime, $Portal, $Settings)
            return (New-AcrylicHostsDefinition `
                    -WhitelistedDomains $Whitelisted `
                    -BlockedSubdomains $Blocked `
                    -RuntimeDependencyDomains $Runtime `
                    -CaptivePortalDomains $Portal `
                    -DnsSettings $Settings)
        } $whitelist $blocked $runtime $portal $dnsSettings
        $content = & $dnsModule {
            param($HostsDefinition)
            return (ConvertTo-AcrylicHostsContent -Definition $HostsDefinition)
        } $hostDefinition
        [System.IO.File]::WriteAllText($hostsPath, [string]$content, $script:Utf8NoBom)
        $configured = Set-AcrylicConfiguration `
            -WhitelistedDomains @($hostDefinition.EffectiveWhitelistedDomains) `
            -BlockedSubdomains @($hostDefinition.BlockedSubdomains) `
            -RuntimeDependencyDomains @($hostDefinition.RuntimeDependencyDomains) `
            -CaptivePortalDomains @($hostDefinition.CaptivePortalDomains)
        if (-not [bool]$configured) { throw 'Set-AcrylicConfiguration failed.' }
        if ($mode -eq 'FailOpen') {
            Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'PrimaryServerDomainNameAffinityMask' -Value '*'
            Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'SecondaryServerDomainNameAffinityMask' -Value '*'
        }
    }

    $primaryNames = @($Definition.upstreams.primary)
    if ($primaryNames.Count -eq 0) { throw "Case $($Definition.name) has no primary upstream." }
    $primaryServer = $ServerEntry[$primaryNames[0]]
    $secondaryServer = if ($primaryNames.Count -gt 1) { $ServerEntry[$primaryNames[1]] } else { $primaryServer }
    if ($mode -eq 'CaptivePortalLimited') {
        $markerName = [string]$Definition.upstreams.portalMarkerUpstream
        if (-not $markerName) { $markerName = $primaryNames[0] }
        if (-not $ServerEntry.ContainsKey($markerName)) { $markerName = $primaryNames[0] }
        $primaryServer = $ServerEntry[$markerName]
        $secondaryServer = $primaryServer
    }
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'PrimaryServerAddress' -Value ([string]$primaryServer.Address)
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'PrimaryServerPort' -Value ([string]$primaryServer.Port)
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'SecondaryServerAddress' -Value ([string]$secondaryServer.Address)
    Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'SecondaryServerPort' -Value ([string]$secondaryServer.Port)

    if ($mode -ne 'CaptivePortalLimited') {
        $portalNames = @($Definition.upstreams.portal)
        if ($portalNames.Count -ge 1) {
            $tertiary = $ServerEntry[$portalNames[0]]
            Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'TertiaryServerAddress' -Value ([string]$tertiary.Address)
            Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'TertiaryServerPort' -Value ([string]$tertiary.Port)
        }
        if ($portalNames.Count -ge 2) {
            $quaternary = $ServerEntry[$portalNames[1]]
            Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'QuaternaryServerAddress' -Value ([string]$quaternary.Address)
            Set-OpenPathAcrylicIniValue -Path $iniPath -Key 'QuaternaryServerPort' -Value ([string]$quaternary.Port)
        }
    }
}

function Get-OpenPathDnsGoldenDocumentedDifferences {
    return @(
        [ordered]@{
            name = 'unmatched-name-rcode'
            observed = 'Acrylic answered NOERROR/NODATA (RCODE=0, ANCOUNT=0, AA=1) for non-blocked names outside its positive policy/affinity mask (unlisted domains, truncated whitelist entries, runtime-dependency subdomains, exact-only captive portal hosts and unlisted sslip.io names). Explicit blocked_subdomains returned NXDOMAIN.'
            affectedQueries = @(
                'protected-normal/runtime-dependency-subdomain-rejected'
                'protected-normal/unlisted-domain'
                'protected-normal/control-probe-local'
                'protected-max-domains-500/five-hundred-first-truncated'
                'protected-runtime-dependency-sslip/runtime-sslip-subdomain-rejected'
                'protected-runtime-dependency-sslip/runtime-exact-normal-subdomain-rejected'
                'protected-unlisted-sslip/unlisted-sslip-203-0-113-55-sslip-io-a'
                'protected-unlisted-sslip/unlisted-sslip-203-0-113-55-sslip-io-aaaa'
                'protected-unlisted-sslip/unlisted-sslip-203-0-113-55-sslip-io-https'
                'protected-unlisted-sslip/unlisted-sslip-203-0-113-55-sslip-io-any'
                'protected-unlisted-sslip/unlisted-sslip-sub-198-51-100-55-sslip-io-a'
                'protected-unlisted-sslip/unlisted-sslip-sub-198-51-100-55-sslip-io-aaaa'
                'protected-unlisted-sslip/unlisted-sslip-sub-198-51-100-55-sslip-io-https'
                'protected-unlisted-sslip/unlisted-sslip-sub-198-51-100-55-sslip-io-any'
                'protected-unlisted-sslip/unlisted-sslip-prefix'
                'protected-split-dns-portal-upstreams/unlisted-domain-nxdomain'
                'captive-portal-limited/allowed-host-subdomain-nxdomain'
                'captive-portal-limited/ordinary-whitelist-suspended'
                'captive-portal-limited/unlisted-domain-nxdomain'
                'stale-failsafe-control-domains/old-whitelist-suspended'
                'stale-failsafe-control-domains/unlisted-domain-nxdomain'
                'stale-failsafe-control-domains/unlisted-sslip-nxdomain'
            )
            decision = 'The Phase 2A forwarder returns NXDOMAIN (RCODE=3) for all locally denied names as specified in Section 2.2, including unlisted names, runtime-dependency subdomains, exact-only captive portal hosts and the local openpath-control.local probe.'
        }
        [ordered]@{
            name = 'sslip-io-any-forwarded'
            observed = 'Acrylic forwarded ANY (QTYPE=255) queries for synthesized sslip.io names to the configured upstream and returned its A answer (AA=0) instead of synthesizing the embedded IPv4 address.'
            affectedQueries = @(
                'protected-sslip-whitelisted/dotted-any'
                'protected-sslip-whitelisted/dashed-subdomain-any'
                'captive-portal-limited/configured-portal-sslip-any-synthesized'
            )
            decision = 'The Phase 2A forwarder synthesizes the embedded IPv4 address for A and ANY per Section 2.2; AAAA, HTTPS and other types return NODATA without upstream traffic.'
        }
        [ordered]@{
            name = 'sslip-io-whitelisted-subdomain-forwarded'
            observed = 'Acrylic forwarded child.203.0.113.10.sslip.io to the primary upstream because the whitelisted domain wildcard affinity mask allowed it.'
            affectedQueries = @(
                'protected-sslip-whitelisted/whitelisted-sslip-subdomain-synthesized'
            )
            decision = 'The Phase 2A forwarder synthesizes the embedded IPv4 address for the subdomains of a listed sslip.io name too. It does not forward them: sslip.io prefers a dashed address anywhere in the name, so extra labels could reach another address.'
        }
        [ordered]@{
            name = 'upstream-race-all-fail-timeout'
            observed = 'Acrylic returned no reply within 30000 ms when both upstreams returned failure responses (SERVFAIL/REFUSED) with IgnoreFailureResponsesFromPrimaryServer=Yes and IgnoreFailureResponsesFromSecondaryServer=Yes.'
            affectedQueries = @(
                'upstream-race-all-fail/all-upstreams-fail'
            )
            decision = 'The Phase 2A forwarder keeps the Section 2.2 contract: it returns SERVFAIL to the client after every upstream in the group has failed or exhausted its deadline.'
        }
    )
}

function Invoke-OpenPathLiveDnsGoldenCapture {
    if (-not $script:IsWindowsHost) {
        throw 'Live DNS golden capture requires Windows with Acrylic DNS Proxy installed.'
    }
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if (-not $isAdmin) {
        throw 'Live DNS golden capture requires an elevated administrator shell.'
    }

    $previousWindowsRoot = $env:OPENPATH_WINDOWS_ROOT
    $previousRoot = $env:OPENPATH_ROOT
    $liveRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-dns-golden-' + [Guid]::NewGuid().ToString('N'))
    $script:LiveOpenPathRoot = $liveRoot
    New-Item -ItemType Directory -Path (Join-Path $liveRoot 'data') -Force | Out-Null
    $env:OPENPATH_WINDOWS_ROOT = $liveRoot
    $env:OPENPATH_ROOT = $liveRoot
    $script:QueryCounter = 1
    $startedProcesses = [System.Collections.Generic.List[object]]::new()

    try {
        . (Join-Path $repoRoot 'tests/e2e/ci/windows-direct-runtime-staging.ps1')
        Install-OpenPathDirectRunnerAcrylic -RepoRoot $repoRoot
        Import-Module (Join-Path $repoRoot 'windows/lib/Common.psm1') -Force -Global
        Import-Module (Join-Path $repoRoot 'windows/lib/DNS.psm1') -Force -Global
        Import-Module (Join-Path $repoRoot 'windows/lib/CaptivePortal.psm1') -Force -Global

        $goldenCases = [System.Collections.Generic.List[object]]::new()
        foreach ($definition in @(Get-OpenPathGoldenCaseDefinitions)) {
            foreach ($server in $startedProcesses) {
                try { if ($server.Process -and -not $server.Process.HasExited) { Stop-Process -Id $server.Process.Id -Force -ErrorAction SilentlyContinue } } catch { }
            }
            $startedProcesses.Clear()
            $workRoot = Join-Path $liveRoot ('case-' + [Guid]::NewGuid().ToString('N'))
            New-Item -ItemType Directory -Path $workRoot -Force | Out-Null
            $serverEntry = @{}
            $serverList = [System.Collections.Generic.List[object]]::new()
            foreach ($upstreamName in @((@($definition.upstreams.primary) + @($definition.upstreams.portal)) | Select-Object -Unique)) {
                $port = Get-OpenPathFreeUdpPort
                $behavior = $definition.upstreams.behaviors.$upstreamName
                $serverProcess = Start-OpenPathMockUpstreamProcess -Name $upstreamName -Port $port -Behavior $behavior -WorkRoot $workRoot
                $startedProcesses.Add($serverProcess)
                $serverList.Add($serverProcess)
                $serverEntry[$upstreamName] = [PSCustomObject]@{
                    Name = $upstreamName
                    Address = '127.0.0.1'
                    Port = $port
                }
            }
            Start-Sleep -Milliseconds 300

            Set-OpenPathGoldenAclCaseConfiguration -Definition $definition -ServerEntry $serverEntry
            & (Get-Module -Name DNS) { try { Clear-AcrylicCache | Out-Null } catch { } } | Out-Null
            $restarted = Restart-AcrylicService -TimeoutSeconds 30 -SkipBatchFallback
            if (-not $restarted) {
                throw "Could not restart Acrylic for golden case $($definition.name)."
            }
            $ready = $false
            for ($attempt = 0; $attempt -lt 20; $attempt++) {
                if (Test-OpenPathAcrylicControlQuery -TimeoutSeconds 2) { $ready = $true; break }
                Start-Sleep -Milliseconds 500
            }
            if (-not $ready) { throw "Acrylic is not answering for golden case $($definition.name)." }

            $queries = [System.Collections.Generic.List[object]]::new()
            foreach ($queryDef in @($definition.queries)) {
                Clear-OpenPathMockHits -Servers $serverList
                try {
                    $responseBytes = Invoke-OpenPathGoldenDnsWireQuery -Name $queryDef.qname -Type $queryDef.qtype -Transport 'udp' -TimeoutMs 30000 -AllowTimeout
                }
                catch {
                    throw "Golden DNS query $($definition.name)/$($queryDef.name) failed: $($_.Exception.Message)"
                }
                $timedOut = ($null -eq $responseBytes)
                $response = $null
                if (-not $timedOut) {
                    $response = Read-OpenPathDnsResponse -Packet $responseBytes
                }
                Start-Sleep -Milliseconds 150
                $hits = Read-OpenPathMockHitsForKey -Servers $serverList -QName $queryDef.qname -QType $queryDef.qtype
                $queries.Add((New-OpenPathGoldenQueryObject -Name $queryDef.name -QName $queryDef.qname -QType $queryDef.qtype -Response $response -TimedOut $timedOut -UpstreamHits $hits))
            }

            $policyWithoutUpstreams = $definition.policy
            $goldenCases.Add([ordered]@{
                    name = $definition.name
                    mode = $definition.mode
                    policy = $policyWithoutUpstreams
                    upstreams = $definition.upstreams
                    queries = @($queries)
                })
            Write-Host "Captured DNS golden case: $($definition.name)"
        }

        return [ordered]@{
            schemaVersion = 1
            source = 'Acrylic DNS Proxy on Windows through the real OpenPath PowerShell modules'
            description = 'Golden DNS policy resolution vectors captured by querying Acrylic on 127.0.0.1:53 with local mock upstream servers.'
            documentedDifferences = @(Get-OpenPathDnsGoldenDocumentedDifferences)
            cases = @($goldenCases)
        }
    }
    finally {
        foreach ($server in $startedProcesses) {
            try { if ($server.Process -and -not $server.Process.HasExited) { Stop-Process -Id $server.Process.Id -Force -ErrorAction SilentlyContinue } } catch { }
        }
        try { Stop-AcrylicService | Out-Null } catch { }
        $env:OPENPATH_WINDOWS_ROOT = $previousWindowsRoot
        $env:OPENPATH_ROOT = $previousRoot
        Remove-OpenPathGoldenTempRoot -Path $liveRoot
    }
}

function Test-DnsPolicyGoldenSchema {
    param([Parameter(Mandatory = $true)]$Document)
    $errors = [System.Collections.Generic.List[string]]::new()
    if ($null -eq $Document) { $errors.Add('DNS golden document is null') }
    if (-not (Test-OpenPathGoldenProperty -Object $Document -Name 'schemaVersion') -or [int]$Document.schemaVersion -ne 1) {
        $errors.Add('DNS golden schemaVersion must be 1')
    }
    if (-not (Test-OpenPathGoldenProperty -Object $Document -Name 'source') -or [string]::IsNullOrWhiteSpace([string]$Document.source)) {
        $errors.Add('DNS golden source is missing')
    }
    if (-not (Test-OpenPathGoldenProperty -Object $Document -Name 'cases') -or @($Document.cases).Count -eq 0) {
        $errors.Add('DNS golden cases must be a non-empty array')
    }
    $requiredNames = @(
        'protected-normal',
        'protected-max-domains-500',
        'protected-sslip-whitelisted',
        'protected-runtime-dependency-sslip',
        'protected-unlisted-sslip',
        'protected-blocked-and-essential-precedence',
        'protected-split-dns-portal-upstreams',
        'captive-portal-limited',
        'stale-failsafe-control-domains',
        'fail-open-classroom-disabled',
        'upstream-race-servfail-vs-answer',
        'upstream-race-refused-vs-answer',
        'upstream-race-nxdomain-vs-answer',
        'upstream-race-silent-vs-answer',
        'upstream-race-all-fail'
    )
    $allowedModes = @('Protected', 'CaptivePortalLimited', 'StaleFailsafe', 'FailOpen')
    $allowedQtypes = @('A', 'AAAA', 'HTTPS', 'ANY')
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $seenQtypes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $seenModes = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    $knownQueries = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)

    foreach ($case in @($Document.cases)) {
        if (-not (Test-OpenPathGoldenProperty -Object $case -Name 'name') -or [string]::IsNullOrWhiteSpace([string]$case.name)) {
            $errors.Add('DNS golden case missing name')
            continue
        }
        $caseName = [string]$case.name
        [void]$seen.Add($caseName)
        if ($allowedModes -notcontains [string]$case.mode) {
            $errors.Add("DNS golden case $caseName has invalid mode: $($case.mode)")
        }
        [void]$seenModes.Add([string]$case.mode)
        if (-not (Test-OpenPathGoldenProperty -Object $case -Name 'policy') -or -not (Test-OpenPathGoldenProperty -Object $case -Name 'upstreams') -or -not (Test-OpenPathGoldenProperty -Object $case -Name 'queries')) {
            $errors.Add("DNS golden case $caseName missing policy/upstreams/queries")
            continue
        }
        $policy = $case.policy
        if (-not (Test-OpenPathGoldenProperty -Object $policy -Name 'maxDomains') -or [int]$policy.maxDomains -le 0) {
            $errors.Add("DNS golden case $caseName has invalid maxDomains")
        }
        foreach ($field in @('whitelistedDomains', 'blockedSubdomains', 'runtimeDependencies', 'captivePortalDomains', 'allowedHosts', 'controlDomains')) {
            if (-not (Test-OpenPathGoldenProperty -Object $policy -Name $field)) {
                $errors.Add("DNS golden case $caseName policy missing $field")
            }
        }
        $upstreams = $case.upstreams
        foreach ($field in @('primary', 'portal', 'portalMarkerUpstream', 'behaviors')) {
            if (-not (Test-OpenPathGoldenProperty -Object $upstreams -Name $field)) {
                $errors.Add("DNS golden case $caseName upstreams missing $field")
            }
        }
        $upstreamNames = @()
        if (Test-OpenPathGoldenProperty -Object $upstreams -Name 'primary') { $upstreamNames += @($upstreams.primary | ForEach-Object { [string]$_ }) }
        if (Test-OpenPathGoldenProperty -Object $upstreams -Name 'portal') { $upstreamNames += @($upstreams.portal | ForEach-Object { [string]$_ }) }
        $upstreamNames = @($upstreamNames | Select-Object -Unique)
        if (@($upstreams.primary).Count -eq 0) {
            $errors.Add("DNS golden case $caseName must have at least one primary upstream")
        }
        if ((Test-OpenPathGoldenProperty -Object $upstreams -Name 'portalMarkerUpstream') -and $null -ne $upstreams.portalMarkerUpstream -and @($upstreamNames) -notcontains [string]$upstreams.portalMarkerUpstream) {
            $errors.Add("DNS golden case $caseName portalMarkerUpstream is not declared in upstreams")
        }
        foreach ($upstreamName in $upstreamNames) {
            if (-not (Test-OpenPathGoldenProperty -Object $upstreams.behaviors -Name $upstreamName)) {
                $errors.Add("DNS golden case $caseName missing behavior for $upstreamName")
            }
        }
        if (@($case.queries).Count -eq 0) {
            $errors.Add("DNS golden case $caseName has no queries")
        }
        foreach ($query in @($case.queries)) {
            if (-not (Test-OpenPathGoldenProperty -Object $query -Name 'name') -or -not (Test-OpenPathGoldenProperty -Object $query -Name 'qname') -or -not (Test-OpenPathGoldenProperty -Object $query -Name 'qtype') -or -not (Test-OpenPathGoldenProperty -Object $query -Name 'timedOut') -or -not (Test-OpenPathGoldenProperty -Object $query -Name 'response') -or -not (Test-OpenPathGoldenProperty -Object $query -Name 'upstreamHits')) {
                $errors.Add("DNS golden case $caseName has a query missing required fields")
                continue
            }
            if ($allowedQtypes -notcontains [string]$query.qtype) {
                $errors.Add("DNS golden case $caseName query $($query.name) has invalid qtype $($query.qtype)")
            }
            [void]$seenQtypes.Add([string]$query.qtype)
            [void]$knownQueries.Add("$caseName/$($query.name)")
            $timedOut = [bool]$query.timedOut
            $response = $query.response
            if ($timedOut) {
                if ($null -ne $response) {
                    $errors.Add("DNS golden case $caseName query $($query.name) timedOut query must have null response")
                }
            }
            elseif (-not (Test-OpenPathGoldenProperty -Object $response -Name 'rcode') -or -not (Test-OpenPathGoldenProperty -Object $response -Name 'rcodeName') -or -not (Test-OpenPathGoldenProperty -Object $response -Name 'flags') -or -not (Test-OpenPathGoldenProperty -Object $response -Name 'question') -or -not (Test-OpenPathGoldenProperty -Object $response -Name 'answers')) {
                $errors.Add("DNS golden case $caseName query $($query.name) has invalid response shape")
            }
            foreach ($hit in @($query.upstreamHits)) {
                if (@($upstreamNames) -notcontains [string]$hit) {
                    $errors.Add("DNS golden case $caseName query $($query.name) references unknown upstream hit $hit")
                }
            }
        }
    }
    foreach ($required in $requiredNames) {
        if (-not $seen.Contains($required)) { $errors.Add("DNS golden missing required case: $required") }
    }
    foreach ($mode in $allowedModes) {
        if (-not $seenModes.Contains($mode)) { $errors.Add("DNS golden missing mode coverage: $mode") }
    }
    foreach ($qtype in $allowedQtypes) {
        if (-not $seenQtypes.Contains($qtype)) { $errors.Add("DNS golden missing QTYPE coverage: $qtype") }
    }
    $maxCase = @($Document.cases | Where-Object { $_.name -eq 'protected-max-domains-500' })
    if ($maxCase.Count -eq 1) {
        $domains = @($maxCase[0].policy.whitelistedDomains)
        if ($domains.Count -ne 501 -or [int]$maxCase[0].policy.maxDomains -ne 500) {
            $errors.Add('protected-max-domains-500 must have maxDomains=500 and 501 whitelist entries')
        }
    }
    if (Test-OpenPathGoldenProperty -Object $Document -Name 'documentedDifferences') {
        foreach ($difference in @($Document.documentedDifferences)) {
            if (-not (Test-OpenPathGoldenProperty -Object $difference -Name 'name') -or -not (Test-OpenPathGoldenProperty -Object $difference -Name 'observed') -or -not (Test-OpenPathGoldenProperty -Object $difference -Name 'decision') -or -not (Test-OpenPathGoldenProperty -Object $difference -Name 'affectedQueries')) {
                $errors.Add('DNS golden documentedDifference missing name/observed/decision/affectedQueries')
                continue
            }
            if (@($difference.affectedQueries).Count -eq 0) {
                $errors.Add("DNS golden documentedDifference $($difference.name) has no affectedQueries")
            }
            foreach ($queryKey in @($difference.affectedQueries)) {
                if (-not $knownQueries.Contains([string]$queryKey)) {
                    $errors.Add("DNS golden documentedDifference $($difference.name) references unknown query $queryKey")
                }
            }
        }
    }
    if ($errors.Count -gt 0) {
        throw ("DNS policy golden schema validation failed:`n - " + ($errors -join "`n - "))
    }
}

function Test-ShouldRunLiveDnsCapture {
    if (-not $script:IsWindowsHost) { return $false }
    if (-not $Check) { return $true }
    if ($env:RUNNER_ENVIRONMENT -eq 'self-hosted') { return $true }
    if ($env:OPENPATH_CAPTURE_DNS_GOLDEN -eq '1') { return $true }
    return $false
}

if ($RemainingArguments.Count -ge 1 -and $RemainingArguments[0] -eq '--mock-dns-server') {
    if ($RemainingArguments.Count -lt 4) {
        [Console]::Error.WriteLine('Usage: capture-phase2a-dns-golden.ps1 --mock-dns-server <port> <behavior-path> <hit-log-path>')
        exit 2
    }
    Invoke-OpenPathMockDnsServer -Port ([int]$RemainingArguments[1]) -BehaviorPath ([string]$RemainingArguments[2]) -HitLogPath ([string]$RemainingArguments[3])
    exit 0
}

$valveGolden = Invoke-CaptureControlPlaneValveVectors

if ($Check) {
    $existingValve = Read-OpenPathGoldenJson -Path $valveGoldenPath
    Test-ControlPlaneValveGoldenSchema -Document $existingValve
    $existingValveCanonical = ConvertTo-OpenPathCanonicalJson -Data $existingValve
    $generatedValveCanonical = ConvertTo-OpenPathCanonicalJson -Data $valveGolden
    if ($existingValveCanonical -ne $generatedValveCanonical) {
        throw "Control-plane valve golden vectors are stale: $valveGoldenPath. Run scripts/capture-phase2a-dns-golden.ps1 without --check to regenerate them."
    }

    $existingDns = Read-OpenPathGoldenJson -Path $dnsGoldenPath
    Test-DnsPolicyGoldenSchema -Document $existingDns

    if (Test-ShouldRunLiveDnsCapture) {
        $capturedDns = Invoke-OpenPathLiveDnsGoldenCapture
        Test-DnsPolicyGoldenSchema -Document $capturedDns
        if ((ConvertTo-OpenPathCanonicalJson -Data $capturedDns) -ne (ConvertTo-OpenPathCanonicalJson -Data $existingDns)) {
            throw "DNS policy golden vectors differ from the live Acrylic capture: $dnsGoldenPath. Inspect the differences and update the golden file intentionally."
        }
        Write-Output 'Phase 2A DNS golden vectors match live Acrylic capture and control-plane valve golden vectors match the PowerShell implementation.'
    }
    else {
        Write-Output 'Control-plane valve golden vectors match the PowerShell implementation; DNS policy golden schema is valid (live Acrylic capture is reserved for the Windows runner).'
    }
    exit 0
}

Write-OpenPathGoldenJson -Path $valveGoldenPath -Data $valveGolden
Write-Output "Wrote $valveGoldenPath"

if (Test-ShouldRunLiveDnsCapture) {
    $capturedDns = Invoke-OpenPathLiveDnsGoldenCapture
    Test-DnsPolicyGoldenSchema -Document $capturedDns
    Write-OpenPathGoldenJson -Path $dnsGoldenPath -Data $capturedDns
    Write-Output "Wrote $dnsGoldenPath"
}
elseif (Test-Path -LiteralPath $dnsGoldenPath) {
    $existingDns = Read-OpenPathGoldenJson -Path $dnsGoldenPath
    Test-DnsPolicyGoldenSchema -Document $existingDns
    Write-Output "Validated existing DNS policy golden schema: $dnsGoldenPath (live capture requires the Windows runner)."
}
else {
    throw "DNS policy golden file not found: $dnsGoldenPath. Run this script on the Windows runner to capture it."
}
