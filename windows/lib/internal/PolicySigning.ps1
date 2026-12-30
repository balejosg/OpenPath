# OpenPath policy signing and Firefox 3rdparty trust-anchor helpers.
# Dual-runtime ECDSA P-256 (ES256, raw 65-byte uncompressed public key + IEEE P1363
# 64-byte signature, base64url): uses CNG (ECDsaCng) on Windows PowerShell 5.1 Desktop
# and System.Security.Cryptography.ECDsa on .NET Core / PowerShell 7.

if (-not (Get-Command -Name 'Get-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue) -or
    -not (Get-Command -Name 'Join-OpenPathCapabilityStoragePath' -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'CapabilityStorage.ps1')
}

function ConvertTo-OpenPathBase64Url {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    return [Convert]::ToBase64String($Bytes).TrimEnd('=').Replace('+', '-').Replace('/', '_')
}

function ConvertFrom-OpenPathBase64Url {
    param([AllowNull()][string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    $normalized = $Text.Trim().Replace('-', '+').Replace('_', '/')
    $remainder = $normalized.Length % 4
    if ($remainder -eq 2) { $normalized += '==' }
    elseif ($remainder -eq 3) { $normalized += '=' }
    elseif ($remainder -eq 1) { return $null }
    try {
        return [Convert]::FromBase64String($normalized)
    }
    catch {
        return $null
    }
}

function ConvertTo-OpenPathFixed32Bytes {
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    $start = 0
    while ($start -lt ($Bytes.Length - 1) -and $Bytes[$start] -eq 0) { $start++ }
    $trimmed = New-Object byte[] ($Bytes.Length - $start)
    [Array]::Copy($Bytes, $start, $trimmed, 0, $trimmed.Length)
    if ($trimmed.Length -gt 32) {
        throw "P-256 coordinate exceeds 32 bytes ($($trimmed.Length))"
    }
    $result = New-Object byte[] 32
    [Array]::Copy($trimmed, 0, $result, 32 - $trimmed.Length, $trimmed.Length)
    return $result
}

function Test-OpenPathUsesWindowsDesktopCng {
    return (
        $PSVersionTable.PSEdition -eq 'Desktop' -and
        [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT -and
        $null -ne [Type]::GetType('System.Security.Cryptography.ECDsaCng, System.Core')
    )
}

function Get-OpenPathPolicyKeyId {
    param([Parameter(Mandatory = $true)][byte[]]$PublicKeyRaw)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash($PublicKeyRaw)
        return ([System.BitConverter]::ToString($digest, 0, 8).Replace('-', '').ToLowerInvariant())
    }
    finally {
        $sha.Dispose()
    }
}

function Get-OpenPathSha256Hex {
    param([AllowNull()][string]$Text = '')
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '').ToLowerInvariant())
    }
    finally {
        $sha.Dispose()
    }
}

function Write-OpenPathPolicySigningFileAtomic {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content,
        [ValidateSet('RestrictedRoot', 'BrowserExtensionRead', 'StudentStateRead')]
        [string]$AclProfile = 'RestrictedRoot'
    )

    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT -and $Path -match '^[A-Za-z]:\\') {
        throw "Refusing to write Windows drive path '$Path' on non-Windows host"
    }

    $parent = Split-Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -ItemType Directory -Path $parent -Force -ErrorAction Stop | Out-Null
    }

    $tmpPath = "$Path.$([guid]::NewGuid().ToString('N')).tmp"
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $utf8NoBom)
        if (Test-Path -LiteralPath $Path -PathType Leaf) {
            [System.IO.File]::Replace($tmpPath, $Path, [System.Management.Automation.Language.NullString]::Value)
        }
        else {
            Move-Item -LiteralPath $tmpPath -Destination $Path -Force -ErrorAction Stop
        }
    }
    catch {
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
        throw
    }

    if ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT -and
        (Get-Command -Name 'Set-OpenPathCapabilityStorageAcl' -ErrorAction SilentlyContinue)) {
        try {
            Set-OpenPathCapabilityStorageAcl -Path $Path -Profile $AclProfile | Out-Null
        }
        catch {
            if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Could not set ACL ($AclProfile) on ${Path}: $_" -Level WARN
            }
        }
    }
}

function New-OpenPathPolicySigningKeyRecord {
    <#
    .SYNOPSIS
    Generates a fresh portable ECDSA P-256 signing key record (seq=0).
    #>
    [CmdletBinding()]
    param()

    $xBytes = $null
    $yBytes = $null
    $dBytes = $null

    if (Test-OpenPathUsesWindowsDesktopCng) {
        $creationParams = New-Object System.Security.Cryptography.CngKeyCreationParameters
        $creationParams.ExportPolicy = [System.Security.Cryptography.CngExportPolicies]::AllowPlaintextExport
        $cngKey = [System.Security.Cryptography.CngKey]::Create(
            [System.Security.Cryptography.CngAlgorithm]::ECDsaP256,
            $null,
            $creationParams
        )
        try {
            $blob = $cngKey.Export([System.Security.Cryptography.CngKeyBlobFormat]::EccPrivateBlob)
            $cbKey = [System.BitConverter]::ToInt32($blob, 4)
            if ($cbKey -ne 32 -or $blob.Length -lt 104) {
                throw "Unexpected CNG P-256 private blob length: $($blob.Length) (cbKey=$cbKey)"
            }
            $xBytes = New-Object byte[] 32
            $yBytes = New-Object byte[] 32
            $dBytes = New-Object byte[] 32
            [Array]::Copy($blob, 8, $xBytes, 0, 32)
            [Array]::Copy($blob, 40, $yBytes, 0, 32)
            [Array]::Copy($blob, 72, $dBytes, 0, 32)
        }
        finally {
            $cngKey.Dispose()
        }
    }
    else {
        $ecdsa = [System.Security.Cryptography.ECDsa]::Create(
            [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
        )
        try {
            $params = $ecdsa.ExportParameters($true)
            $xBytes = ConvertTo-OpenPathFixed32Bytes -Bytes $params.Q.X
            $yBytes = ConvertTo-OpenPathFixed32Bytes -Bytes $params.Q.Y
            $dBytes = ConvertTo-OpenPathFixed32Bytes -Bytes $params.D
        }
        finally {
            $ecdsa.Dispose()
        }
    }

    $rawPub = New-Object byte[] 65
    $rawPub[0] = 0x04
    [Array]::Copy($xBytes, 0, $rawPub, 1, 32)
    [Array]::Copy($yBytes, 0, $rawPub, 33, 32)

    return [ordered]@{
        schemaVersion      = 1
        alg                = 'ES256'
        keyId              = Get-OpenPathPolicyKeyId -PublicKeyRaw $rawPub
        publicKeyRawB64Url = ConvertTo-OpenPathBase64Url -Bytes $rawPub
        publicX_B64Url     = ConvertTo-OpenPathBase64Url -Bytes $xBytes
        publicY_B64Url     = ConvertTo-OpenPathBase64Url -Bytes $yBytes
        privateD_B64Url    = ConvertTo-OpenPathBase64Url -Bytes $dBytes
        seq                = 0
    }
}

function Convert-OpenPathDerSignatureToP1363 {
    param([Parameter(Mandatory = $true)][byte[]]$Signature)
    if ($Signature.Length -eq 64) {
        return $Signature
    }
    if ($Signature.Length -lt 8 -or $Signature[0] -ne 0x30) {
        throw "Unexpected ECDSA signature format (len=$($Signature.Length))"
    }
    $i = 1
    $seqLen = $Signature[$i]
    if ($seqLen -band 0x80) {
        $lenBytes = $seqLen -band 0x7F
        $i += 1 + $lenBytes
    }
    else {
        $i += 1
    }
    $parts = @()
    for ($k = 0; $k -lt 2; $k++) {
        if ($Signature[$i] -ne 0x02) { throw 'Invalid ASN.1 INTEGER tag in ECDSA signature' }
        $i++
        $intLen = $Signature[$i]
        $i++
        $coord = New-Object byte[] $intLen
        [Array]::Copy($Signature, $i, $coord, 0, $intLen)
        $i += $intLen
        $parts += , (ConvertTo-OpenPathFixed32Bytes -Bytes $coord)
    }
    $raw = New-Object byte[] 64
    [Array]::Copy($parts[0], 0, $raw, 0, 32)
    [Array]::Copy($parts[1], 0, $raw, 32, 32)
    return $raw
}

function Invoke-OpenPathPolicyPayloadSign {
    <#
    .SYNOPSIS
    Signs $PayloadBytes with ECDSA P-256 SHA-256 and returns the 64-byte IEEE P1363 r||s signature.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$KeyRecord,
        [Parameter(Mandatory = $true)][byte[]]$PayloadBytes
    )

    $xBytes = ConvertTo-OpenPathFixed32Bytes -Bytes (ConvertFrom-OpenPathBase64Url -Text ([string]$KeyRecord.publicX_B64Url))
    $yBytes = ConvertTo-OpenPathFixed32Bytes -Bytes (ConvertFrom-OpenPathBase64Url -Text ([string]$KeyRecord.publicY_B64Url))
    $dBytes = ConvertTo-OpenPathFixed32Bytes -Bytes (ConvertFrom-OpenPathBase64Url -Text ([string]$KeyRecord.privateD_B64Url))

    if (Test-OpenPathUsesWindowsDesktopCng) {
        # BCRYPT_ECCKEY_BLOB: dwMagic = BCRYPT_ECDSA_PRIVATE_P256_MAGIC (0x32534345), cbKey = 32
        $blob = New-Object byte[] 104
        $blob[0] = 0x45; $blob[1] = 0x43; $blob[2] = 0x53; $blob[3] = 0x32
        $blob[4] = 0x20; $blob[5] = 0x00; $blob[6] = 0x00; $blob[7] = 0x00
        [Array]::Copy($xBytes, 0, $blob, 8, 32)
        [Array]::Copy($yBytes, 0, $blob, 40, 32)
        [Array]::Copy($dBytes, 0, $blob, 72, 32)
        $cngKey = [System.Security.Cryptography.CngKey]::Import(
            $blob,
            [System.Security.Cryptography.CngKeyBlobFormat]::EccPrivateBlob
        )
        $ecdsa = New-Object System.Security.Cryptography.ECDsaCng -ArgumentList $cngKey
        try {
            $ecdsa.HashAlgorithm = [System.Security.Cryptography.CngAlgorithm]::Sha256
            $sig = $ecdsa.SignData($PayloadBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
            return (Convert-OpenPathDerSignatureToP1363 -Signature $sig)
        }
        finally {
            $ecdsa.Dispose()
            $cngKey.Dispose()
        }
    }

    $point = New-Object System.Security.Cryptography.ECPoint
    $point.X = $xBytes
    $point.Y = $yBytes
    $params = New-Object System.Security.Cryptography.ECParameters
    $params.Curve = [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
    $params.Q = $point
    $params.D = $dBytes
    $ecdsa = [System.Security.Cryptography.ECDsa]::Create($params)
    try {
        $sig = $ecdsa.SignData($PayloadBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        return (Convert-OpenPathDerSignatureToP1363 -Signature $sig)
    }
    finally {
        $ecdsa.Dispose()
    }
}

function Test-OpenPathSignedPolicyEnvelope {
    <#
    .SYNOPSIS
    Verifies an ES256 signed policy envelope against a raw 65-byte base64url P-256 public key.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][object]$Envelope,
        [Parameter(Mandatory = $true)][string]$PublicKeyRawB64Url
    )

    try {
        if ([int]$Envelope.schemaVersion -ne 1 -or [string]$Envelope.alg -ne 'ES256') {
            return $false
        }
        $pubBytes = ConvertFrom-OpenPathBase64Url -Text $PublicKeyRawB64Url
        $sigBytes = ConvertFrom-OpenPathBase64Url -Text ([string]$Envelope.signatureB64Url)
        $payloadB64Url = [string]$Envelope.payloadB64Url
        if (-not $pubBytes -or $pubBytes.Length -ne 65 -or $pubBytes[0] -ne 0x04) { return $false }
        if (-not $sigBytes -or $sigBytes.Length -ne 64) { return $false }
        if ([string]::IsNullOrWhiteSpace($payloadB64Url)) { return $false }

        $expectedKeyId = Get-OpenPathPolicyKeyId -PublicKeyRaw $pubBytes
        if ([string]$Envelope.keyId -cne $expectedKeyId) { return $false }

        $payloadBytes = [System.Text.UTF8Encoding]::new($false).GetBytes($payloadB64Url)
        $xBytes = New-Object byte[] 32
        $yBytes = New-Object byte[] 32
        [Array]::Copy($pubBytes, 1, $xBytes, 0, 32)
        [Array]::Copy($pubBytes, 33, $yBytes, 0, 32)

        if (Test-OpenPathUsesWindowsDesktopCng) {
            $blob = New-Object byte[] 72
            $blob[0] = 0x45; $blob[1] = 0x43; $blob[2] = 0x53; $blob[3] = 0x31
            $blob[4] = 0x20; $blob[5] = 0x00; $blob[6] = 0x00; $blob[7] = 0x00
            [Array]::Copy($xBytes, 0, $blob, 8, 32)
            [Array]::Copy($yBytes, 0, $blob, 40, 32)
            $cngKey = [System.Security.Cryptography.CngKey]::Import(
                $blob,
                [System.Security.Cryptography.CngKeyBlobFormat]::EccPublicBlob
            )
            $ecdsa = New-Object System.Security.Cryptography.ECDsaCng -ArgumentList $cngKey
            try {
                $ecdsa.HashAlgorithm = [System.Security.Cryptography.CngAlgorithm]::Sha256
                return [bool]$ecdsa.VerifyData($payloadBytes, $sigBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
            }
            finally {
                $ecdsa.Dispose()
                $cngKey.Dispose()
            }
        }

        $point = New-Object System.Security.Cryptography.ECPoint
        $point.X = $xBytes
        $point.Y = $yBytes
        $params = New-Object System.Security.Cryptography.ECParameters
        $params.Curve = [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
        $params.Q = $point
        $ecdsa = [System.Security.Cryptography.ECDsa]::Create($params)
        try {
            return [bool]$ecdsa.VerifyData($payloadBytes, $sigBytes, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        }
        finally {
            $ecdsa.Dispose()
        }
    }
    catch {
        return $false
    }
}

function Get-OrCreateOpenPathPolicySigningKey {
    <#
    .SYNOPSIS
    Loads the persistent machine policy-signing key from RestrictedRoot, or creates it once.
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    $keyPath = Get-OpenPathCapabilityStoragePath -Name PolicySigningKey -OpenPathRoot $OpenPathRoot
    if (Test-Path -LiteralPath $keyPath -PathType Leaf) {
        try {
            $existing = Get-Content -LiteralPath $keyPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($existing -and
                [int]$existing.schemaVersion -eq 1 -and
                [string]$existing.alg -eq 'ES256' -and
                $existing.publicKeyRawB64Url -and
                $existing.publicX_B64Url -and
                $existing.publicY_B64Url -and
                $existing.privateD_B64Url -and
                $existing.keyId) {
                $seqVal = 0
                if ($existing.PSObject.Properties['seq']) {
                    $seqVal = [int64]$existing.seq
                }
                return [ordered]@{
                    schemaVersion      = 1
                    alg                = 'ES256'
                    keyId              = [string]$existing.keyId
                    publicKeyRawB64Url = [string]$existing.publicKeyRawB64Url
                    publicX_B64Url     = [string]$existing.publicX_B64Url
                    publicY_B64Url     = [string]$existing.publicY_B64Url
                    privateD_B64Url    = [string]$existing.privateD_B64Url
                    seq                = $seqVal
                }
            }
        }
        catch {
            if (Get-Command -Name 'Write-OpenPathLog' -ErrorAction SilentlyContinue) {
                Write-OpenPathLog 'Policy signing key unreadable; regenerating key pair' -Level WARN
            }
        }
    }

    $record = New-OpenPathPolicySigningKeyRecord
    $json = $record | ConvertTo-Json -Depth 4 -Compress
    Write-OpenPathPolicySigningFileAtomic -Path $keyPath -Content $json -AclProfile 'RestrictedRoot'
    return $record
}

function ConvertTo-OpenPathPolicyBoolSwitch {
    param([AllowNull()][object]$Value)
    if ($null -eq $Value) { return $false }
    if ($Value -is [bool]) { return [bool]$Value }
    $text = ([string]$Value).Trim().ToLowerInvariant()
    return ($text -in @('1', 'true', 'yes', 'on', 'disabled'))
}

function Parse-OpenPathWhitelistSectionsForSigning {
    param([AllowNull()][string]$WhitelistPath = '')

    $whitelist = New-Object System.Collections.Generic.List[string]
    $blockedPaths = New-Object System.Collections.Generic.List[string]
    $allowedPaths = New-Object System.Collections.Generic.List[string]
    $blockedSubdomains = New-Object System.Collections.Generic.List[string]
    $isDisabled = $false
    $known = $false

    if ($WhitelistPath -and (Test-Path -LiteralPath $WhitelistPath -PathType Leaf)) {
        $known = $true
        $raw = Get-Content -LiteralPath $WhitelistPath -Raw -ErrorAction SilentlyContinue
        if ($null -eq $raw) { $raw = '' }
        $section = 'whitelist'
        foreach ($line in ($raw -split "`r?`n")) {
            $trimmed = $line.Trim()
            if (-not $trimmed) { continue }
            if ($trimmed -match '^#\s*DESACTIVADO$') {
                $isDisabled = $true
                continue
            }
            if ($trimmed -match '^##\s*(.+)$') {
                $header = $Matches[1].Trim().ToUpperInvariant()
                switch ($header) {
                    'BLOCKED-PATHS' { $section = 'blockedPaths' }
                    'ALLOWED-PATHS' { $section = 'allowedPaths' }
                    'BLOCKED-SUBDOMAINS' { $section = 'blockedSubdomains' }
                    'WHITELIST' { $section = 'whitelist' }
                    default { $section = 'ignored' }
                }
                continue
            }
            if ($trimmed.StartsWith('#')) { continue }

            switch ($section) {
                'blockedPaths' { $blockedPaths.Add($trimmed) }
                'allowedPaths' { $allowedPaths.Add($trimmed) }
                'blockedSubdomains' { $blockedSubdomains.Add($trimmed) }
                'whitelist' { $whitelist.Add($trimmed) }
            }
        }
    }

    return [pscustomobject]@{
        Known             = $known
        IsDisabled        = $isDisabled
        Whitelist         = [string[]]$whitelist.ToArray()
        BlockedPaths      = [string[]]$blockedPaths.ToArray()
        AllowedPaths      = [string[]]$allowedPaths.ToArray()
        BlockedSubdomains = [string[]]$blockedSubdomains.ToArray()
    }
}

function New-OpenPathPolicySnapshotPayload {
    <#
    .SYNOPSIS
    Builds the canonical policy snapshot signed into signed-policy.json and seeded into 3rdparty.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config = $null,
        [string]$WhitelistPath = '',
        [string]$OpenPathRoot = '',
        # Startup policy omits learned domains so navigation alone never rewrites Firefox policy.
        [switch]$OmitLearnedDomains
    )

    if (-not $OpenPathRoot) {
        $OpenPathRoot = if ($script:OpenPathRoot) { $script:OpenPathRoot } else { 'C:\OpenPath' }
    }
    if (-not $WhitelistPath) {
        $WhitelistPath = Join-OpenPathCapabilityStoragePath -Parent (Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot) -Child 'whitelist.txt'
    }
    if (-not $Config -and (Get-Command -Name 'Get-OpenPathConfig' -ErrorAction SilentlyContinue)) {
        try { $Config = Get-OpenPathConfig } catch { $Config = $null }
    }

    $dataRoot = Get-OpenPathCapabilityStorageRoot -OpenPathRoot $OpenPathRoot
    $sections = Parse-OpenPathWhitelistSectionsForSigning -WhitelistPath $WhitelistPath
    $nowUtc = [DateTimeOffset]::UtcNow

    $failOpen = $false
    $dnsModePath = Join-OpenPathCapabilityStoragePath -Parent $dataRoot -Child 'dns-failure-mode.json'
    if (Test-Path -LiteralPath $dnsModePath -PathType Leaf) {
        try {
            $dnsMode = Get-Content -LiteralPath $dnsModePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            if ($dnsMode -and $dnsMode.PSObject.Properties['mode'] -and ([string]$dnsMode.mode).Trim().ToLowerInvariant() -eq 'open') {
                $failOpen = $true
            }
        }
        catch { }
    }

    $captivePortalActive = $false
    $captiveMarkerPath = Join-OpenPathCapabilityStoragePath -Parent $dataRoot -Child 'captive-portal-active.json'
    if (Test-Path -LiteralPath $captiveMarkerPath -PathType Leaf) {
        try {
            $marker = Get-Content -LiteralPath $captiveMarkerPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $isInactive = $marker -and $marker.PSObject.Properties['active'] -and $marker.active -is [bool] -and -not $marker.active
            if (-not $isInactive -and $marker -and $marker.PSObject.Properties['expiresAt']) {
                $parsedExp = [DateTimeOffset]::MinValue
                if ([DateTimeOffset]::TryParse(
                        [string]$marker.expiresAt,
                        [System.Globalization.CultureInfo]::InvariantCulture,
                        [System.Globalization.DateTimeStyles]::RoundtripKind,
                        [ref]$parsedExp
                    ) -and $parsedExp.ToUniversalTime() -gt $nowUtc) {
                    $captivePortalActive = $true
                }
            }
        }
        catch { }
    }

    $embeddedOnlyGuardDisabled = $false
    $captivePortalDomains = @()
    if ($Config) {
        if ($Config.PSObject.Properties['embeddedOnlyNavigationGuardDisabled']) {
            $embeddedOnlyGuardDisabled = ConvertTo-OpenPathPolicyBoolSwitch -Value $Config.embeddedOnlyNavigationGuardDisabled
        }
        if ($Config.PSObject.Properties['captivePortalDomains']) {
            $captivePortalDomains = @(
                @($Config.captivePortalDomains) |
                    ForEach-Object { ([string]$_).Trim().TrimEnd('.').ToLowerInvariant() } |
                    Where-Object { $_ } |
                    Select-Object -Unique
            )
        }
    }

    # Learned domains are sorted ordinally after the overlay-order cap so a
    # reorder alone cannot change policyVersion; startup policy omits them.
    $embeddedOnlyDomains = [string[]]@()
    $overlayPath = Get-OpenPathCapabilityStoragePath -Name RuntimeDependencyOverlay -OpenPathRoot $OpenPathRoot
    if (-not $OmitLearnedDomains -and (Test-Path -LiteralPath $overlayPath -PathType Leaf)) {
        try {
            $overlay = Get-Content -LiteralPath $overlayPath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
            $appliedGen = $null
            if ($overlay.PSObject.Properties['appliedGeneration']) {
                $appliedGen = [int64]$overlay.appliedGeneration
            }
            $embeddedList = New-Object System.Collections.Generic.List[string]
            foreach ($entry in @($overlay.entries)) {
                if (-not $entry) { continue }
                $hostName = ([string]$entry.dependencyHost).Trim().TrimEnd('.').ToLowerInvariant()
                if (-not $hostName) { continue }
                if ($null -ne $appliedGen -and $entry.PSObject.Properties['generation']) {
                    if ([int64]$entry.generation -gt $appliedGen) { continue }
                }
                if ($entry.PSObject.Properties['expiresAt'] -and $entry.expiresAt) {
                    $entryExp = [DateTimeOffset]::MinValue
                    if ([DateTimeOffset]::TryParse(
                            [string]$entry.expiresAt,
                            [System.Globalization.CultureInfo]::InvariantCulture,
                            [System.Globalization.DateTimeStyles]::RoundtripKind,
                            [ref]$entryExp
                        ) -and $entryExp.ToUniversalTime() -le $nowUtc) {
                        continue
                    }
                }
                if (-not $embeddedList.Contains($hostName)) {
                    $embeddedList.Add($hostName)
                    if ($embeddedList.Count -ge 300) { break }
                }
            }
            $embeddedOnlyDomains = [string[]]$embeddedList.ToArray()
            if ($embeddedOnlyDomains.Length -gt 1) {
                [Array]::Sort($embeddedOnlyDomains, [System.StringComparer]::Ordinal)
            }
        }
        catch {
            $embeddedOnlyDomains = [string[]]@()
        }
    }

    $policyActive = ($sections.Known -and -not $sections.IsDisabled -and -not $failOpen)
    $hasLoopback = @($sections.Whitelist | Where-Object { $_.Trim().TrimEnd('.').ToLowerInvariant() -eq 'localhost' }).Count -gt 0
    $hasLocalContent = @($sections.Whitelist | Where-Object { $_.Trim().ToLowerInvariant() -eq 'file://' }).Count -gt 0
    $loopbackDecision = if (-not $policyActive -or $hasLoopback) { 'allowed' } else { 'blocked' }
    $localContentDecision = if (-not $policyActive -or $hasLocalContent) { 'allowed' } else { 'blocked' }

    $versionMaterial = [ordered]@{
        policyActive              = $policyActive
        disabled                  = [bool]$sections.IsDisabled
        failOpen                  = $failOpen
        captivePortalActive       = $captivePortalActive
        embeddedOnlyGuardDisabled = $embeddedOnlyGuardDisabled
        blockedPaths              = @($sections.BlockedPaths)
        allowedPaths              = @($sections.AllowedPaths)
        blockedSubdomains         = @($sections.BlockedSubdomains)
        loopbackDecision          = $loopbackDecision
        localContentDecision      = $localContentDecision
        embeddedOnlyDomains       = @($embeddedOnlyDomains)
        captivePortalDomains      = @($captivePortalDomains)
    } | ConvertTo-Json -Depth 6 -Compress

    return [ordered]@{
        policyVersion             = Get-OpenPathSha256Hex -Text $versionMaterial
        policyActive              = $policyActive
        disabled                  = [bool]$sections.IsDisabled
        failOpen                  = $failOpen
        captivePortalActive       = $captivePortalActive
        embeddedOnlyGuardDisabled = $embeddedOnlyGuardDisabled
        blockedPaths              = @($sections.BlockedPaths)
        allowedPaths              = @($sections.AllowedPaths)
        blockedSubdomains         = @($sections.BlockedSubdomains)
        loopbackDecision          = $loopbackDecision
        localContentDecision      = $localContentDecision
        embeddedOnlyDomains       = @($embeddedOnlyDomains)
        captivePortalDomains      = @($captivePortalDomains)
    }
}

function Sync-OpenPathSignedPolicyEnvelope {
    <#
    .SYNOPSIS
    Signs the current policy snapshot with a monotonic seq and TTL, writing signed-policy.json atomically.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config = $null,
        [string]$WhitelistPath = '',
        [string]$OpenPathRoot = '',
        [int]$TtlSeconds = 600
    )

    if (-not $OpenPathRoot) {
        $OpenPathRoot = if ($script:OpenPathRoot) { $script:OpenPathRoot } else { 'C:\OpenPath' }
    }
    $keyRecord = Get-OrCreateOpenPathPolicySigningKey -OpenPathRoot $OpenPathRoot
    $nextSeq = [int64]$keyRecord.seq + 1
    $keyRecord['seq'] = $nextSeq

    $keyPath = Get-OpenPathCapabilityStoragePath -Name PolicySigningKey -OpenPathRoot $OpenPathRoot
    Write-OpenPathPolicySigningFileAtomic -Path $keyPath -Content ($keyRecord | ConvertTo-Json -Depth 4 -Compress) -AclProfile 'RestrictedRoot'

    # The signed envelope keeps learned domains, sorted ordinally, so a new domain
    # still advances policyVersion without reacting to order changes.
    $snapshot = New-OpenPathPolicySnapshotPayload -Config $Config -WhitelistPath $WhitelistPath -OpenPathRoot $OpenPathRoot
    $nowUtc = [DateTimeOffset]::UtcNow
    $expiresUtc = $nowUtc.AddSeconds([Math]::Max($TtlSeconds, 30))

    $payload = [ordered]@{
        schemaVersion             = 1
        seq                       = $nextSeq
        issuedAt                  = $nowUtc.ToString('o')
        expiresAt                 = $expiresUtc.ToString('o')
        policyVersion             = $snapshot.policyVersion
        policyActive              = $snapshot.policyActive
        disabled                  = $snapshot.disabled
        failOpen                  = $snapshot.failOpen
        captivePortalActive       = $snapshot.captivePortalActive
        embeddedOnlyGuardDisabled = $snapshot.embeddedOnlyGuardDisabled
        blockedPaths              = @($snapshot.blockedPaths)
        allowedPaths              = @($snapshot.allowedPaths)
        blockedSubdomains         = @($snapshot.blockedSubdomains)
        loopbackDecision          = $snapshot.loopbackDecision
        localContentDecision      = $snapshot.localContentDecision
        embeddedOnlyDomains       = @($snapshot.embeddedOnlyDomains)
        captivePortalDomains      = @($snapshot.captivePortalDomains)
    }

    $payloadJson = $payload | ConvertTo-Json -Depth 8 -Compress
    $payloadB64Url = ConvertTo-OpenPathBase64Url -Bytes ([System.Text.UTF8Encoding]::new($false).GetBytes($payloadJson))
    $sigBytes = Invoke-OpenPathPolicyPayloadSign -KeyRecord $keyRecord -PayloadBytes ([System.Text.UTF8Encoding]::new($false).GetBytes($payloadB64Url))
    $envelope = [ordered]@{
        schemaVersion   = 1
        alg             = 'ES256'
        keyId           = [string]$keyRecord.keyId
        payloadB64Url   = $payloadB64Url
        signatureB64Url = ConvertTo-OpenPathBase64Url -Bytes $sigBytes
    }

    $signedPolicyPath = Get-OpenPathCapabilityStoragePath -Name FirefoxNativeHostSignedPolicy -OpenPathRoot $OpenPathRoot
    Write-OpenPathPolicySigningFileAtomic -Path $signedPolicyPath -Content ($envelope | ConvertTo-Json -Depth 6 -Compress) -AclProfile 'BrowserExtensionRead'
    return [pscustomobject]$envelope
}

function New-OpenPathFirefoxThirdPartyPolicyObject {
    <#
    .SYNOPSIS
    Builds the Firefox 3rdparty.Extensions policy object containing the public key and startup baseline.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()][object]$Config = $null,
        [string]$WhitelistPath = '',
        [string]$OpenPathRoot = '',
        [Nullable[bool]]$NativeHostExpected = $null
    )

    if (-not $OpenPathRoot) {
        $OpenPathRoot = if ($script:OpenPathRoot) { $script:OpenPathRoot } else { 'C:\OpenPath' }
    }
    if (-not $Config -and (Get-Command -Name 'Get-OpenPathConfig' -ErrorAction SilentlyContinue)) {
        try { $Config = Get-OpenPathConfig } catch { $Config = $null }
    }

    $keyRecord = Get-OrCreateOpenPathPolicySigningKey -OpenPathRoot $OpenPathRoot
    $killSwitch = $false
    if ($Config -and $Config.PSObject.Properties['firefoxNativeHostTrustDisabled']) {
        $killSwitch = ConvertTo-OpenPathPolicyBoolSwitch -Value $Config.firefoxNativeHostTrustDisabled
    }

    $hostExpected = $true
    if ($null -ne $NativeHostExpected) {
        $hostExpected = [bool]$NativeHostExpected
    }
    elseif (Get-Command -Name 'Get-OpenPathFirefoxNativeHostCompiledHealth' -ErrorAction SilentlyContinue) {
        try {
            $health = Get-OpenPathFirefoxNativeHostCompiledHealth -Config $Config -OpenPathRoot $OpenPathRoot
            if ($health -and $health.BoundaryActive) {
                $hostExpected = [bool]($health.UsesCompiledHost -and $health.CompiledHealthy)
            }
        }
        catch {
            $hostExpected = $true
        }
    }

    # Startup policy deliberately omits learned domains: they never affect the
    # applied rules, and including them would rewrite Firefox policy on navigation.
    $snapshot = New-OpenPathPolicySnapshotPayload -Config $Config -WhitelistPath $WhitelistPath -OpenPathRoot $OpenPathRoot -OmitLearnedDomains
    return [ordered]@{
        schemaVersion      = 1
        managed            = $true
        killSwitch         = $killSwitch
        keyId              = [string]$keyRecord.keyId
        publicKey          = [string]$keyRecord.publicKeyRawB64Url
        nativeHostExpected = $hostExpected
        startupPolicy      = $snapshot
    }
}

function Remove-OpenPathPolicySigningArtifacts {
    <#
    .SYNOPSIS
    Deletes the machine signing key and signed policy envelope (uninstall cleanup).
    #>
    [CmdletBinding()]
    param([string]$OpenPathRoot = '')

    foreach ($slot in @('PolicySigningKey', 'FirefoxNativeHostSignedPolicy')) {
        try {
            $path = Get-OpenPathCapabilityStoragePath -Name $slot -OpenPathRoot $OpenPathRoot
            if ($path -and (Test-Path -LiteralPath $path)) {
                Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue
            }
        }
        catch { }
    }
}
