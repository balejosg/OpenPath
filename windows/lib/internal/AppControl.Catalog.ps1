# AppControl catalog helpers: identity-key normalization and classroom app filtering.
# Pure leaf helpers shared by AppControl, update sync and the tests. They never write.

. (Join-Path $PSScriptRoot 'AppControl.Catalog.Generated.ps1')

function ConvertTo-OpenPathAppIdentityKey {
    <#
    .SYNOPSIS
    Normalizes an app identity name for exact comparison with catalog lists.
    .DESCRIPTION
    NFKC -> keep Unicode letters (L*) and decimal digits (Nd) only ->
    uppercase code point by code point without changing UTF-16 length
    (for example 'ß' stays 'ß'). Never used for the stored identity itself.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$Name = ''
    )

    if ([string]::IsNullOrEmpty($Name)) {
        return ''
    }

    $compatibility = $Name.Normalize([System.Text.NormalizationForm]::FormKC)
    $builder = [System.Text.StringBuilder]::new()
    $index = 0
    while ($index -lt $compatibility.Length) {
        $length = 1
        if ([char]::IsHighSurrogate($compatibility[$index]) -and
            ($index + 1) -lt $compatibility.Length -and
            [char]::IsLowSurrogate($compatibility[$index + 1])) {
            $length = 2
        }
        $category = [System.Globalization.CharUnicodeInfo]::GetUnicodeCategory($compatibility, $index)
        $categoryValue = [int]$category
        $isLetter = ($categoryValue -ge 0 -and $categoryValue -le 4)
        $isDecimalDigit = ($categoryValue -eq 8)
        if ($isLetter -or $isDecimalDigit) {
            $segment = $compatibility.Substring($index, $length)
            $upper = $segment.ToUpperInvariant()
            if ($upper.Length -eq $length) {
                [void]$builder.Append($upper)
            }
            else {
                [void]$builder.Append($segment)
            }
        }
        $index += $length
    }

    return $builder.ToString()
}

function Get-OpenPathNeverApprovableProductKeys {
    <#
    .SYNOPSIS
    Returns the normalized keys of products that can never be approved.
    #>
    [CmdletBinding()]
    param()

    $catalog = Get-OpenPathAppControlCatalogData
    return @($catalog.NeverApprovableProducts | ForEach-Object {
            ConvertTo-OpenPathAppIdentityKey -Name ([string]$_)
        })
}

function Get-OpenPathInterpreterWarningProductKeys {
    <#
    .SYNOPSIS
    Returns the normalized keys of products that carry an interpreter warning.
    #>
    [CmdletBinding()]
    param()

    $catalog = Get-OpenPathAppControlCatalogData
    return @($catalog.InterpreterWarningProducts | ForEach-Object {
            ConvertTo-OpenPathAppIdentityKey -Name ([string]$_)
        })
}

function Test-OpenPathNeverApprovableProduct {
    <#
    .SYNOPSIS
    Returns true when a product name matches a never-approvable product exactly after normalization.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ProductName = ''
    )

    if ([string]::IsNullOrWhiteSpace($ProductName)) {
        return $false
    }
    $key = ConvertTo-OpenPathAppIdentityKey -Name $ProductName
    return [bool](@(Get-OpenPathNeverApprovableProductKeys) -ccontains $key)
}

function Test-OpenPathInterpreterWarningProduct {
    <#
    .SYNOPSIS
    Returns true when a product name matches an interpreter-warning product exactly after normalization.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ProductName = ''
    )

    if ([string]::IsNullOrWhiteSpace($ProductName)) {
        return $false
    }
    $key = ConvertTo-OpenPathAppIdentityKey -Name $ProductName
    return [bool](@(Get-OpenPathInterpreterWarningProductKeys) -ccontains $key)
}

function Test-OpenPathPublisherOrganizationAttribute {
    <#
    .SYNOPSIS
    Returns true when the publisher DN has a top-level O= attribute outside quotes.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [AllowEmptyString()]
        [string]$PublisherName = ''
    )

    if ([string]::IsNullOrEmpty($PublisherName)) {
        return $false
    }
    $segments = [System.Collections.Generic.List[string]]::new()
    $current = [System.Text.StringBuilder]::new()
    $inQuotes = $false
    $length = $PublisherName.Length
    for ($index = 0; $index -lt $length; $index++) {
        $character = $PublisherName[$index]
        if ($character -eq '"' -and ($index -eq 0 -or $PublisherName[$index - 1] -ne '\')) {
            if ($inQuotes -and ($index + 1) -lt $length -and $PublisherName[$index + 1] -eq '"') {
                [void]$current.Append('""')
                $index++
                continue
            }
            $inQuotes = -not $inQuotes
            [void]$current.Append($character)
            continue
        }
        if ($character -eq ',' -and -not $inQuotes -and ($index -eq 0 -or $PublisherName[$index - 1] -ne '\')) {
            $segments.Add($current.ToString())
            [void]$current.Clear()
            continue
        }
        [void]$current.Append($character)
    }
    $segments.Add($current.ToString())
    foreach ($segment in $segments) {
        if ($segment.Trim() -match '^O=') {
            return $true
        }
    }
    return $false
}

function Select-OpenPathApprovableClassroomApplications {
    <#
    .SYNOPSIS
    Returns only the approvable classroom applications, logging every discarded entry.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]]$Applications = @()
    )

    $selected = [System.Collections.Generic.List[object]]::new()
    foreach ($application in @($Applications)) {
        if ($null -eq $application) {
            continue
        }
        $publisherName = if ($application.PSObject.Properties['publisherName']) { [string]$application.publisherName } else { '' }
        $productName = if ($application.PSObject.Properties['productName']) { [string]$application.productName } else { '' }
        # Same identity rules as the policy builder: an entry it would refuse must be
        # dropped here, or one bad row would block every apply of the classroom list.
        if ([string]::IsNullOrWhiteSpace($publisherName) -or
            [string]::IsNullOrWhiteSpace($productName) -or
            $publisherName -eq '-' -or
            $productName -eq '-' -or
            $publisherName -match '[*?\\]' -or
            $productName -match '[*?\\]' -or
            $publisherName -match '[\x00-\x1F]' -or
            $productName -match '[\x00-\x1F]' -or
            -not (Test-OpenPathPublisherOrganizationAttribute -PublisherName $publisherName)) {
            if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Discarding classroom application with invalid identity: publisher='$publisherName' product='$productName'" -Level WARN
            }
            continue
        }
        if (Test-OpenPathNeverApprovableProduct -ProductName $productName) {
            if (Get-Command -Name Write-OpenPathLog -ErrorAction SilentlyContinue) {
                Write-OpenPathLog "Discarding never-approvable classroom application: publisher='$publisherName' product='$productName'" -Level WARN
            }
            continue
        }
        [void]$selected.Add([pscustomobject][ordered]@{
                publisherName = $publisherName
                productName = $productName
            })
    }

    return @($selected)
}

function Get-OpenPathClassroomApplicationListHash {
    <#
    .SYNOPSIS
    Returns a lowercase SHA-256 hex hash of the classroom applications list.
    .DESCRIPTION
    Lines are publisherName + newline + productName, sorted ordinally and encoded
    as UTF-8. The same list in a different order produces the same hash.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object[]]$Applications = @()
    )

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($application in @($Applications)) {
        if ($null -eq $application) {
            continue
        }
        $publisherName = if ($application.PSObject.Properties['publisherName']) { [string]$application.publisherName } else { '' }
        $productName = if ($application.PSObject.Properties['productName']) { [string]$application.productName } else { '' }
        $lines.Add($publisherName + "`n" + $productName)
    }
    $lines.Sort([System.StringComparer]::Ordinal)
    $content = ($lines.ToArray()) -join "`n"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($content)
    $hash = [System.Security.Cryptography.SHA256]::Create()
    try {
        $computed = $hash.ComputeHash($bytes)
        return ([System.BitConverter]::ToString($computed)).Replace('-', '').ToLowerInvariant()
    }
    finally {
        $hash.Dispose()
    }
}
