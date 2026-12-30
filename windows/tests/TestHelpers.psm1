# Shared OpenPath Windows Pester helpers

# Phase 5.3: nested 2-argument Join-Path (Windows PowerShell 5.1 has no
# multi-path overload; the lab run executes this suite under 5.1).
$script:modulePath = Join-Path (Join-Path $PSScriptRoot "..") "lib"

# Must be at module scope so -Skip checks can use the helpers during discovery.
function Test-FunctionExists {
    param([string]$FunctionName)
    return $null -ne (Get-Command -Name $FunctionName -ErrorAction SilentlyContinue)
}

function Test-IsAdmin {
    if (-not (Test-FunctionExists 'Test-AdminPrivileges')) {
        Import-OpenPathTestModules -ModuleNames @('Common')
    }

    if (Test-FunctionExists 'Test-AdminPrivileges') {
        return Test-AdminPrivileges
    }

    return $false
}

function Import-OpenPathTestModules {
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$ModuleNames
    )

    foreach ($moduleName in $ModuleNames) {
        $moduleFilePath = Join-Path $script:modulePath "$moduleName.psm1"
        Import-Module $moduleFilePath -Force -Global -ErrorAction Stop
    }
}

function Assert-ContentContainsAll {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Content,

        [Parameter(Mandatory = $true)]
        [string[]]$Needles
    )

    foreach ($needle in $Needles) {
        $Content.Contains($needle) | Should -BeTrue -Because "Expected content to include '$needle'"
    }
}

function Initialize-FirewallRuleCaptureMocks {
    $script:createdFirewallRules = @()
    $script:acrylicServicePresent = $false

    if (-not (Get-Command -Name New-NetFirewallRule -ErrorAction SilentlyContinue)) {
        function global:New-NetFirewallRule { }
    }

    Mock Test-AdminPrivileges { $true } -ModuleName Firewall
    Mock Write-OpenPathLog { } -ModuleName Firewall
    Mock Remove-OpenPathFirewall { $true } -ModuleName Firewall

    Mock New-NetFirewallRule {
        param(
            [string]$DisplayName,
            [string]$Direction,
            [string]$Protocol,
            [object]$RemoteAddress,
            [object]$RemotePort,
            [object]$LocalAddress,
            [object]$LocalPort,
            [string]$Action,
            [string]$Profile,
            [string]$Description,
            [string]$Program,
            [string]$LocalUser,
            [string]$Package,
            [string]$Service
        )

        # Mirror the real New-NetFirewallRule: it rejects a /0 (prefix length 0)
        # RemoteAddress (e.g. '::/0' or '0.0.0.0/0') with "One or more of the address
        # prefixes is invalid." Reproduce that here so this regression class fails the
        # Pester suite instead of only surfacing on a live Windows endpoint.
        foreach ($addr in @($RemoteAddress)) {
            if ([string]$addr -match '/0\s*$') {
                throw 'One or more of the address prefixes is invalid.'
            }
        }

        $script:createdFirewallRules += [PSCustomObject]@{
            DisplayName = $DisplayName
            Direction = $Direction
            Protocol = $Protocol
            RemoteAddress = [string]$RemoteAddress
            RemotePort = [string]$RemotePort
            LocalAddress = [string]$LocalAddress
            LocalPort = [string]$LocalPort
            Action = $Action
            Program = $Program
            LocalUser = $LocalUser
            Package = $Package
            Service = $Service
        }

        return [PSCustomObject]@{ DisplayName = $DisplayName }
    } -ModuleName Firewall

    Mock Test-Path { $script:acrylicServicePresent } -ModuleName Firewall -ParameterFilter { $Path -like '*AcrylicService.exe' }
}

function Get-CapturedFirewallRules {
    return @($script:createdFirewallRules)
}

function Test-FirewallRuleTargetsAddress {
    # Captured RemoteAddress is the rule's address list joined with spaces; resolver
    # blocks group many IPs in one rule.
    param($Rule, [string]$Address)
    return (@(([string]$Rule.RemoteAddress) -split '\s+') -contains $Address)
}

function Set-FirewallAcrylicServicePresent {
    param(
        [Parameter(Mandatory = $true)]
        [bool]$Present
    )

    $script:acrylicServicePresent = $Present
}

function Get-ContractFixturePath {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName
    )

    $contractsDir = Join-Path (Join-Path (Join-Path (Join-Path $PSScriptRoot '..') '..') 'tests') 'contracts'
    $fixturePath = Join-Path $contractsDir $FileName

    if (-not (Test-Path $fixturePath)) {
        throw "Contract fixture not found: $fixturePath"
    }

    return $fixturePath
}

function Get-ContractFixtureLines {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName
    )

    $fixturePath = Get-ContractFixturePath -FileName $FileName
    return @(
        Get-Content $fixturePath -ErrorAction Stop |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_ -and -not $_.StartsWith('#') }
    )
}

function Get-ContractFixtureJson {
    param(
        [Parameter(Mandatory = $true)]
        [string]$FileName
    )

    $fixturePath = Get-ContractFixturePath -FileName $FileName
    # Windows PowerShell 5.1 returns a JSON list from ConvertFrom-Json as one object;
    # storing it first and returning the variable enumerates it in both 5.1 and 7.
    $fixture = Get-Content $fixturePath -Raw | ConvertFrom-Json -ErrorAction Stop
    return $fixture
}

function New-OpenPathUpdateRollbackFixture {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [ValidateSet('partial', 'corrupt-backup', 'untouched', 'stale-backup', 'outside')][string]$Kind = 'partial'
    )

    function Get-FixtureHash {
        param([Parameter(Mandatory = $true)][string]$Content)
        $path = Join-Path $Root ('.fixture-hash-' + [guid]::NewGuid().ToString('N'))
        try {
            Set-Content -LiteralPath $path -Value $Content -Encoding ASCII
            return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        }
        finally {
            Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
        }
    }

    function New-FixtureFile {
        param([Parameter(Mandatory = $true)][string]$Path, [Parameter(Mandatory = $true)][string]$Content)
        $directory = Split-Path $Path -Parent
        if (-not (Test-Path -LiteralPath $directory)) {
            New-Item -ItemType Directory -Path $directory -Force | Out-Null
        }
        Set-Content -LiteralPath $Path -Value $Content -Encoding ASCII
    }

    $updateRoot = Join-Path $Root 'data/agent-update'
    $backupRoot = Join-Path $updateRoot 'backups/run-current'
    $oldHash = Get-FixtureHash -Content 'old-a'
    $newHash = Get-FixtureHash -Content 'new-a'
    $newBHash = Get-FixtureHash -Content 'new-b'

    New-FixtureFile -Path (Join-Path $Root 'lib/a.ps1') -Content 'new-a'

    if ($Kind -eq 'untouched') {
        New-FixtureFile -Path (Join-Path $Root 'lib/a.ps1') -Content 'old-a'
        $files = @(
            [PSCustomObject]@{
                relativePath   = 'lib\a.ps1'
                existedBefore  = $true
                previousSha256 = $oldHash
                sha256         = $newHash
            }
        )
    }
    elseif ($Kind -eq 'outside') {
        $backupRoot = Join-Path $updateRoot 'backups-x/run-current'
        New-FixtureFile -Path (Join-Path $backupRoot 'lib/a.ps1') -Content 'old-a'
        $files = @(
            [PSCustomObject]@{
                relativePath   = 'lib\a.ps1'
                existedBefore  = $true
                previousSha256 = $oldHash
                sha256         = $newHash
            }
        )
    }
    else {
        $backupContent = if ($Kind -eq 'corrupt-backup') { 'corrupt-a' } else { 'old-a' }
        New-FixtureFile -Path (Join-Path $backupRoot 'lib/a.ps1') -Content $backupContent
        if ($Kind -eq 'stale-backup') {
            New-FixtureFile -Path (Join-Path $updateRoot 'backups/9.9.8/lib/a.ps1') -Content 'stale-a'
        }
        $files = @(
            [PSCustomObject]@{
                relativePath   = 'lib\a.ps1'
                existedBefore  = $true
                previousSha256 = $oldHash
                sha256         = $newHash
            }
        )
    }

    if ($Kind -eq 'partial') {
        New-FixtureFile -Path (Join-Path $Root 'lib/b.ps1') -Content 'new-b'
        $files += [PSCustomObject]@{
            relativePath   = 'lib\b.ps1'
            existedBefore  = $false
            previousSha256 = ''
            sha256         = $newBHash
        }
    }

    New-Item -ItemType Directory -Path $updateRoot -Force | Out-Null
    if (-not (Test-Path -LiteralPath $backupRoot)) {
        New-Item -ItemType Directory -Path $backupRoot -Force | Out-Null
    }
    $now = [DateTime]::UtcNow.ToString('o', [Globalization.CultureInfo]::InvariantCulture)
    [PSCustomObject]@{
        schemaVersion   = 2
        phase           = 'replacing'
        runId           = ''
        durable         = $true
        targetVersion   = '9.9.9'
        targetBuild     = 'build-new'
        previousVersion = '9.9.8'
        previousBuild   = 'build-old'
        backupRoot      = $backupRoot
        createdAt       = $now
        updatedAt       = $now
        files           = @($files)
    } | ConvertTo-Json -Depth 10 |
        Set-Content -LiteralPath (Join-Path $updateRoot 'update-journal.json') -Encoding UTF8

    return [PSCustomObject]@{
        Root       = $Root
        BackupRoot = $backupRoot
        Files      = $files
    }
}

function New-OpenPathTestXpiArchive {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Entries
    )

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::Open($Path, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($name in $Entries.Keys) {
            $entry = $archive.CreateEntry([string]$name)
            $stream = $entry.Open()
            try {
                $bytes = [System.Text.Encoding]::UTF8.GetBytes([string]$Entries[$name])
                $stream.Write($bytes, 0, $bytes.Length)
            }
            finally {
                $stream.Dispose()
            }
        }
    }
    finally {
        $archive.Dispose()
    }
}

function New-OpenPathTestNoUdpEndpointError {
    # What Get-NetUDPEndpoint -ErrorAction Stop raises on Windows when nothing listens.
    return [System.Management.Automation.ErrorRecord]::new(
        [System.Exception]::new('No MSFT_NetUDPEndpoint objects found'),
        'CmdletizationQuery_NotFound,Get-NetUDPEndpoint',
        [System.Management.Automation.ErrorCategory]::ObjectNotFound,
        $null)
}

Export-ModuleMember -Function @(
    'Test-FunctionExists',
    'Test-IsAdmin',
    'Import-OpenPathTestModules',
    'Assert-ContentContainsAll',
    'Initialize-FirewallRuleCaptureMocks',
    'Get-CapturedFirewallRules',
    'Test-FirewallRuleTargetsAddress',
    'Set-FirewallAcrylicServicePresent',
    'Get-ContractFixturePath',
    'Get-ContractFixtureLines',
    'Get-ContractFixtureJson',
    'New-OpenPathUpdateRollbackFixture',
    'New-OpenPathTestXpiArchive',
    'New-OpenPathTestNoUdpEndpointError'
)
