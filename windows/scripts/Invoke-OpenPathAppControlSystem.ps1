# OpenPath - one-use SYSTEM executor for the MDM AppLocker bridge.
# The installer and uninstaller run as an elevated administrator, which cannot
# read or write root\cimv2\mdm\dmmap; this task runs as SYSTEM, reads the
# restricted request file and writes a restricted result file.

#Requires -RunAsAdministrator
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RequestPath
)

$ErrorActionPreference = 'Stop'
$OpenPathRoot = Split-Path -Path $PSScriptRoot -Parent
$resultPath = ''
$success = $false
$errorText = ''
$readPolicyXml = ''

try {
    $requestText = [System.IO.File]::ReadAllText($RequestPath, [System.Text.UTF8Encoding]::new($false))
    $request = $requestText | ConvertFrom-Json -ErrorAction Stop
    $action = [string]$request.action
    $policyXml = if ($request.PSObject.Properties['policyXml']) { [string]$request.policyXml } else { '' }
    if ($request.PSObject.Properties['resultPath'] -and -not [string]::IsNullOrWhiteSpace([string]$request.resultPath)) {
        $resultPath = [string]$request.resultPath
    }
    if ($request.PSObject.Properties['openPathRoot'] -and -not [string]::IsNullOrWhiteSpace([string]$request.openPathRoot)) {
        $OpenPathRoot = [string]$request.openPathRoot
    }
    Import-Module (Join-Path $OpenPathRoot 'lib\AppControl.psm1') -Force -Global -ErrorAction Stop
    if ($action -eq 'Apply') {
        $success = [bool](Set-OpenPathMdmAppLockerPolicy -PolicyXml $policyXml)
        if (-not $success) {
            $errorText = [string](Get-OpenPathMdmAppControlLastError)
        }
    }
    elseif ($action -eq 'Remove') {
        $success = [bool](Remove-OpenPathMdmAppLockerPolicy)
        if (-not $success) {
            $errorText = [string](Get-OpenPathMdmAppControlLastError)
        }
    }
    elseif ($action -eq 'Read') {
        try {
            $readPolicyXml = [string](Get-OpenPathMdmAppLockerPolicyXml)
            $success = $true
        }
        catch {
            $success = $false
            $errorText = [string]$_
        }
    }
    else {
        $errorText = 'appcontrol_mdm_action_invalid'
    }
}
catch {
    $success = $false
    $errorText = [string]$_
}

if (-not [string]::IsNullOrWhiteSpace($resultPath)) {
    try {
        $resultDir = Split-Path -Path $resultPath -Parent
        if ($resultDir -and -not (Test-Path -LiteralPath $resultDir -PathType Container)) {
            New-Item -ItemType Directory -Path $resultDir -Force | Out-Null
        }
        $resultJson = ([pscustomobject][ordered]@{
                Success = [bool]$success
                Error = [string]$errorText
                PolicyXml = [string]$readPolicyXml
            } | ConvertTo-Json -Depth 4)
        [System.IO.File]::WriteAllText($resultPath, $resultJson, [System.Text.UTF8Encoding]::new($false))
        if (Get-Command -Name 'Set-OpenPathAppControlSystemPathAcl' -ErrorAction SilentlyContinue) {
            Set-OpenPathAppControlSystemPathAcl -Path $resultPath
        }
    }
    catch {
        $success = $false
    }
}

if ($success) { exit 0 }
exit 1
