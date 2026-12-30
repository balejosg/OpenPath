# The cached whitelist.etag stores the whitelist.txt format version that produced it,
# because a matching ETag makes the server answer 304 and skips rewriting whitelist.txt.
# Bump this version when the agent starts saving in whitelist.txt something it used to
# discard, so installed PCs ignore the old cache entry and download the full list once.
$script:OpenPathWhitelistEtagFormatVersion = 'v2'

function ConvertTo-OpenPathWhitelistCachedEtagHeaderValue {
    # returns the If-None-Match value for a cached ETag written by the current format version
    param([AllowNull()][string]$StoredValue = '')

    if ([string]::IsNullOrWhiteSpace($StoredValue)) { return $null }
    $trimmed = $StoredValue.Trim()
    $prefix = "$script:OpenPathWhitelistEtagFormatVersion "
    if (-not $trimmed.StartsWith($prefix, [System.StringComparison]::Ordinal)) { return $null }
    $etag = $trimmed.Substring($prefix.Length).Trim()
    if (-not $etag) { return $null }
    return $etag
}

function ConvertTo-OpenPathWhitelistStoredEtagValue {
    # returns the versioned cache value written to whitelist.etag
    param([AllowNull()][string]$Etag = '')

    if ([string]::IsNullOrWhiteSpace($Etag)) { return $null }
    return "$script:OpenPathWhitelistEtagFormatVersion $($Etag.Trim())"
}

function Save-OpenPathWhitelistEtagCache {
    # writes the server ETag with the format version to the whitelist cache file
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [AllowNull()][string]$Etag = ''
    )

    $stored = ConvertTo-OpenPathWhitelistStoredEtagValue -Etag $Etag
    if (-not $stored) { return }
    $dir = Split-Path $Path -Parent
    if ($dir -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $stored | Set-Content -Path $Path -Encoding ASCII
}

function Get-OpenPathFromUrl {
    <#
    .SYNOPSIS
        Downloads and parses whitelist from URL
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Url
    )

    Write-OpenPathLog "Downloading whitelist from $(ConvertTo-OpenPathRedactedValue -Value $Url)"

    $etagPath = Join-Path $script:OpenPathRoot 'data\whitelist.etag'
    $cachedEtag = $null
    if (Test-Path $etagPath) {
        try {
            $cachedEtag = ConvertTo-OpenPathWhitelistCachedEtagHeaderValue -StoredValue (Get-Content $etagPath -Raw -ErrorAction Stop)
        }
        catch {
            $cachedEtag = $null
        }
    }

    $httpResult = $null
    try {
        $httpResult = Invoke-OpenPathHttpGetText -RequestUrl $Url -IfNoneMatch $cachedEtag -TimeoutSec 30
    }
    catch {
        Write-OpenPathLog "Failed to download whitelist: $_" -Level ERROR
        throw
    }

    $result = [PSCustomObject]@{
        Whitelist         = @()
        BlockedSubdomains = @()
        BlockedPaths      = @()
        AllowedPaths      = @()
        ImplicitDomains   = @()
        IsDisabled        = $false
        NotModified       = $false
    }

    if ($httpResult -and $httpResult.StatusCode -eq 304) {
        $result.NotModified = $true
        Write-OpenPathLog "Whitelist unchanged (ETag match)"
        return $result
    }

    $content = if ($httpResult) { [string]$httpResult.Content } else { '' }
    $newEtag = if ($httpResult) { [string]$httpResult.ETag } else { $null }
    $sections = Get-OpenPathWhitelistSectionsFromLines -Lines ($content -split "`n")
    $result.Whitelist = @($sections.Whitelist)
    $result.BlockedSubdomains = @($sections.BlockedSubdomains)
    $result.BlockedPaths = @($sections.BlockedPaths)
    $result.AllowedPaths = @($sections.AllowedPaths)
    $result.IsDisabled = [bool]$sections.IsDisabled

    if ($result.IsDisabled) {
        Write-OpenPathLog "Parsed: $($result.Whitelist.Count) whitelisted, $($result.BlockedSubdomains.Count) blocked subdomains, $($result.BlockedPaths.Count) blocked paths, disabled=$($result.IsDisabled)"
        Write-OpenPathLog 'Remote disable marker detected - skipping minimum-domain validation' -Level WARN
        if ($newEtag) {
            try {
                Save-OpenPathWhitelistEtagCache -Path $etagPath -Etag $newEtag
            }
            catch {
            }
        }
        return $result
    }

    $protectedDomains = @(Get-OpenPathProtectedDomains)
    $alwaysAllowedDomains = @(Get-OpenPathAlwaysAllowedDomains)
    $protectedDomainSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($domain in $alwaysAllowedDomains) {
        if ($domain) {
            $protectedDomainSet.Add($domain) | Out-Null
        }
    }

    if ($protectedDomainSet.Count -gt 0) {
        $effectiveWhitelist = [System.Collections.Generic.List[string]]::new()
        $whitelistSeen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($domain in @($result.Whitelist)) {
            $normalizedDomain = ([string]$domain).Trim().Trim('.')
            if (-not $normalizedDomain) { continue }

            $isValidWhitelistEntry = (Test-OpenPathDomainFormat -Domain $normalizedDomain) -or (Test-OpenPathWhitelistPolicyRule -Value $normalizedDomain)
            if ($isValidWhitelistEntry -and $whitelistSeen.Add($normalizedDomain)) {
                $effectiveWhitelist.Add($normalizedDomain) | Out-Null
            }
        }

        # Hosts the rules did not name are kept apart: they must resolve, but
        # nobody allowed them as pages, so they may not bring in dependencies.
        $implicitDomains = [System.Collections.Generic.List[string]]::new()
        foreach ($domain in $protectedDomains) {
            $normalizedDomain = ([string]$domain).Trim().Trim('.')
            if (-not $normalizedDomain) { continue }

            if ((Test-OpenPathDomainFormat -Domain $normalizedDomain) -and $whitelistSeen.Add($normalizedDomain)) {
                $effectiveWhitelist.Add($normalizedDomain) | Out-Null
                $implicitDomains.Add($normalizedDomain) | Out-Null
            }
        }

        $blockedSubdomainRemovals = 0
        $filteredBlockedSubdomains = @(
            foreach ($subdomain in @($result.BlockedSubdomains)) {
                $normalizedSubdomain = ([string]$subdomain).Trim().Trim('.')
                if (-not $normalizedSubdomain) { continue }

                if ($protectedDomainSet.Contains($normalizedSubdomain)) {
                    $blockedSubdomainRemovals++
                    continue
                }

                $normalizedSubdomain
            }
        )

        $blockedPathRemovals = 0
        $filteredBlockedPaths = @(
            foreach ($pathRule in @($result.BlockedPaths)) {
                $protectedPathHost = Get-OpenPathHostFromBlockedPathRule -Rule $pathRule
                if ($protectedPathHost -and $protectedDomainSet.Contains($protectedPathHost)) {
                    $blockedPathRemovals++
                    continue
                }

                $pathRule
            }
        )

        if ($blockedSubdomainRemovals -gt 0 -or $blockedPathRemovals -gt 0) {
            Write-OpenPathLog "Removed $blockedSubdomainRemovals blocked subdomains and $blockedPathRemovals blocked paths targeting protected always-allowed domains" -Level WARN
        }

        $result.Whitelist = @($effectiveWhitelist)
        $result.ImplicitDomains = @($implicitDomains)
        $result.BlockedSubdomains = @($filteredBlockedSubdomains)
        $result.BlockedPaths = @($filteredBlockedPaths)
    }

    Write-OpenPathLog "Parsed: $($result.Whitelist.Count) whitelisted, $($result.BlockedSubdomains.Count) blocked subdomains, $($result.BlockedPaths.Count) blocked paths, disabled=$($result.IsDisabled)"

    $validDomains = $result.Whitelist | Where-Object { (Test-OpenPathDomainFormat -Domain $_) -or (Test-OpenPathWhitelistPolicyRule -Value $_) }
    $minRequiredDomains = 1
    if ($validDomains.Count -lt $minRequiredDomains) {
        Write-OpenPathLog "Downloaded whitelist appears invalid ($($validDomains.Count) valid domains, minimum $minRequiredDomains required)" -Level ERROR
        throw "Invalid whitelist content: insufficient valid domains ($($validDomains.Count)/$minRequiredDomains)"
    }

    if ($newEtag) {
        try {
            Save-OpenPathWhitelistEtagCache -Path $etagPath -Etag $newEtag
        }
        catch {
        }
    }

    return $result
}
