function ConvertTo-OpenPathRedactedValue {
    # redacts machine-token path segments and token query parameters from string values; passes non-string values through unchanged.
    param(
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value) {
        return $null
    }

    if ($Value -is [string]) {
        $text = [string]$Value
        $text = $text -replace '/w/[^/\s?#]+/whitelist\.txt', '/w/[redacted]/whitelist.txt'
        $text = $text -replace '(?i)(token=)[^&\s]+', '$1[redacted]'
        return $text
    }

    return $Value
}

function ConvertTo-OpenPathRedactedObject {
    # recursively redacts all string leaves of $InputObject whether it is a string, dictionary, enumerable, or psobject.
    # Token and secret properties are redacted whole, whatever their name's case.
    param(
        [AllowNull()]
        [object]$InputObject
    )

    if ($null -eq $InputObject) {
        return $null
    }

    if ($InputObject -is [string]) {
        return (ConvertTo-OpenPathRedactedValue -Value $InputObject)
    }

    # Numbers and dates carry no token, and walking a date's properties never ends.
    if ($InputObject -is [System.ValueType]) {
        return $InputObject
    }

    $secretNames = @('requestToken', 'machineToken', 'enrollmentToken', 'healthApiSecret', 'privateD_B64Url')

    if ($InputObject -is [System.Collections.IDictionary]) {
        $redacted = [ordered]@{}
        foreach ($key in $InputObject.Keys) {
            $redacted[$key] = if ($secretNames -contains $key -and $InputObject[$key]) {
                '[redacted]'
            }
            else {
                ConvertTo-OpenPathRedactedObject -InputObject $InputObject[$key]
            }
        }
        return [PSCustomObject]$redacted
    }

    if ($InputObject -is [System.Collections.IEnumerable] -and -not ($InputObject -is [string])) {
        # The comma keeps empty and single-item arrays as arrays.
        return , @($InputObject | ForEach-Object { ConvertTo-OpenPathRedactedObject -InputObject $_ })
    }

    if ($InputObject.PSObject -and $InputObject.PSObject.Properties.Count -gt 0) {
        $redacted = [ordered]@{}
        foreach ($property in $InputObject.PSObject.Properties) {
            $redacted[$property.Name] = if ($secretNames -contains $property.Name -and $property.Value) {
                '[redacted]'
            }
            else {
                ConvertTo-OpenPathRedactedObject -InputObject $property.Value
            }
        }
        return [PSCustomObject]$redacted
    }

    return (ConvertTo-OpenPathRedactedValue -Value $InputObject)
}
