# OpenPath offline installer enrollment PIN exchange helper.
# Reads the temporary classroom PIN from a private staged file, exchanges it for
# a short-lived enrollment token, and writes only the sanitized enrollment
# result (never the PIN) to an ACL-restricted file for Install-OpenPath.ps1.
# Exit codes: 0 exchanged, 20 invalid/expired/rate-limited PIN, 30 network unavailable,
# 10 invalid configuration or local failure.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigPath,

    [Parameter(Mandatory = $true)]
    [string]$PinPath,

    [Parameter(Mandatory = $true)]
    [string]$ResultPath
)

$ErrorActionPreference = 'Stop'

$offlineModuleCandidates = @(
    (Join-Path $PSScriptRoot '..\lib\install\Installer.Offline.ps1'),
    (Join-Path $PSScriptRoot '..\..\lib\install\Installer.Offline.ps1'),
    (Join-Path $PSScriptRoot '..\..\..\windows\lib\install\Installer.Offline.ps1')
)
$offlineModule = $offlineModuleCandidates |
    Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
    Select-Object -First 1
if (-not $offlineModule) {
    throw 'Offline validation module not found beside PIN exchange helper'
}

$offlineModuleRoot = Split-Path -Parent $offlineModule
$capabilityStorage = Join-Path (Join-Path (Split-Path -Parent $offlineModuleRoot) 'internal') 'CapabilityStorage.ps1'
if (-not (Test-Path -LiteralPath $capabilityStorage -PathType Leaf)) {
    throw 'Capability storage module not found beside offline validation module'
}

. $capabilityStorage
. $offlineModule

$pinValue = ''
try {
    if (-not (Test-Path -LiteralPath $ConfigPath -PathType Leaf)) {
        throw 'Offline configuration not found'
    }
    if (-not (Test-Path -LiteralPath $PinPath -PathType Leaf)) {
        throw 'Enrollment PIN input not found'
    }

    $offlineConfig = Read-OpenPathOfflineConfig -Path $ConfigPath
    $rawPin = (Get-Content -LiteralPath $PinPath -Raw -Encoding UTF8).Trim()
    if ($rawPin.StartsWith('{')) {
        $pinObject = $rawPin | ConvertFrom-Json -ErrorAction Stop
        if ($pinObject.PSObject.Properties['pin']) {
            $rawPin = [string]$pinObject.pin
        }
    }
    $pinValue = $rawPin

    $exchange = Invoke-OpenPathEnrollmentPinExchange `
        -ApiUrl ([string]$offlineConfig.ApiUrl) `
        -Pin $pinValue

    if ($exchange.Outcome -eq 'INVALID_OR_EXPIRED') {
        exit 20
    }
    if ($exchange.Outcome -ne 'OK') {
        exit 30
    }

    $result = [PSCustomObject]@{
        classroomId = [string]$exchange.ClassroomId
        classroomName = [string]$exchange.ClassroomName
        enrollmentToken = [string]$exchange.EnrollmentToken
        expiresAt = [string]$exchange.ExpiresAt
        captivePortalDomains = @($exchange.CaptivePortalDomains)
    }
    $resultJson = $result | ConvertTo-Json -Depth 5 -Compress

    $resultDir = Split-Path -Parent $ResultPath
    if ($resultDir -and -not (Test-Path -LiteralPath $resultDir)) {
        New-Item -ItemType Directory -Path $resultDir -Force | Out-Null
    }
    if (Test-Path -LiteralPath $ResultPath) {
        Remove-Item -LiteralPath $ResultPath -Force -ErrorAction SilentlyContinue
    }
    [System.IO.File]::WriteAllText($ResultPath, $resultJson, (New-Object System.Text.UTF8Encoding($false)))
    try {
        Set-OpenPathCapabilityStorageAcl -Path $ResultPath -Profile RestrictedRoot
    }
    catch {
        Remove-Item -LiteralPath $ResultPath -Force -ErrorAction SilentlyContinue
        throw
    }
    exit 0
}
catch {
    Write-Error 'Enrollment PIN exchange failed locally' -ErrorAction Continue
    exit 10
}
finally {
    $pinValue = ''
    if (Test-Path -LiteralPath $PinPath) {
        Remove-Item -LiteralPath $PinPath -Force -ErrorAction SilentlyContinue
    }
}
