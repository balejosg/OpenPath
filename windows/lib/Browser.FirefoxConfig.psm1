# OpenPath Firefox network autoconfig for Windows

. (Join-Path $PSScriptRoot 'internal\WindowsRoot.ps1')
$script:OpenPathRoot = Resolve-OpenPathWindowsRoot
Import-Module "$PSScriptRoot\Common.psm1" -ErrorAction SilentlyContinue
Import-Module "$PSScriptRoot\Browser.Common.psm1" -ErrorAction Stop

$script:OpenPathFirefoxConfigMarker = '// OpenPath managed Firefox network hardening'

# Used when browser-policy-spec.json has no firefox.restrictedDomains; keep identical to the spec list.
$script:OpenPathFirefoxRestrictedDomainsFallback = @(
    'accounts-static.cdn.mozilla.net',
    'accounts.firefox.com',
    'addons.cdn.mozilla.net',
    'addons.mozilla.org',
    'api.accounts.firefox.com',
    'content.cdn.mozilla.net',
    'discovery.addons.mozilla.org',
    'install.mozilla.org',
    'oauth.accounts.firefox.com',
    'profile.accounts.firefox.com',
    'support.mozilla.org',
    'sync.services.mozilla.com'
)

function Get-OpenPathFirefoxRestrictedDomains {
    # returns the hosts where Firefox disables extensions, from the browser policy spec or the built-in fallback
    $domains = @()
    try {
        $spec = Get-OpenPathBrowserPolicySpec
        if ($spec.PSObject.Properties['firefox'] -and $spec.firefox.PSObject.Properties['restrictedDomains']) {
            $domains = @($spec.firefox.restrictedDomains | Where-Object { $_ })
        }
    }
    catch {
        Write-OpenPathLog "Browser policy spec unavailable; using built-in Firefox restricted domains: $_" -Level WARN
    }

    if ($domains.Count -eq 0) {
        return $script:OpenPathFirefoxRestrictedDomainsFallback
    }

    return $domains
}

function New-OpenPathFirefoxNetworkAutoconfigContent {
    # returns an object with AutoconfigJs and MozillaCfg strings that lock Firefox DNS settings to native resolution
    [CmdletBinding()]
    param()

    $restrictedDomains = @(Get-OpenPathFirefoxRestrictedDomains) -join ','

    return [PSCustomObject]@{
        AutoconfigJs = @"
$script:OpenPathFirefoxConfigMarker
pref("general.config.filename", "mozilla.cfg");
pref("general.config.obscure_value", 0);
"@
        MozillaCfg = @"
$script:OpenPathFirefoxConfigMarker
// Force direct connections: a user-set manual HTTP/SOCKS proxy at an IP literal would bypass DNS filtering.
lockPref("network.proxy.type", 0);
lockPref("network.trr.mode", 5);
lockPref("network.trr.uri", "");
lockPref("network.dns.disablePrefetch", true);
lockPref("network.dnsCacheExpiration", 0);
lockPref("network.dnsCacheExpirationGracePeriod", 0);
lockPref("network.dns.refresh_negative_addr_on_use", true);
lockPref("network.dnsNegativeCacheExpiration", 0);
lockPref("network.dnsNegativeCacheExpirationGracePeriod", 0);
// Block user.js overrides that would stop the extension from running on a host or redirect name resolution.
lockPref("extensions.webextensions.restrictedDomains", "$restrictedDomains");
lockPref("network.dns.forceResolve", "");
lockPref("network.dns.localDomains", "");
lockPref("network.proxy.autoconfig_url", "");
// Block Firefox remote automation and remote debugging protocols while keeping F12 DevTools available.
lockPref("remote.policy.disabled", true);
lockPref("remote.active-protocols", 0);
lockPref("devtools.debugger.remote-enabled", false);
lockPref("devtools.chrome.enabled", false);
"@
    }
}

function Get-OpenPathFirefoxInstallDirectories {
    # returns all existing Firefox install directories from the standard 64-bit and 32-bit program files locations
    [CmdletBinding()]
    param()

    return @(
        "$env:ProgramFiles\Mozilla Firefox",
        "${env:ProgramFiles(x86)}\Mozilla Firefox"
    ) | Where-Object { $_ -and (Test-Path $_) } | Select-Object -Unique
}

function Test-OpenPathFirefoxConfigFileCurrent {
    # returns true when the file already holds exactly the bytes Write-OpenPathUtf8NoBomFile would write
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Value
    )

    if (-not (Test-Path $Path)) {
        return $false
    }

    $expected = [System.Text.UTF8Encoding]::new($false).GetBytes($Value)
    $actual = [System.IO.File]::ReadAllBytes((Resolve-Path $Path).ProviderPath)
    return [System.Convert]::ToBase64String($actual) -ceq [System.Convert]::ToBase64String($expected)
}

function Test-OpenPathFirefoxConfigFileBlank {
    # returns true when the file is empty or every byte is zero
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $bytes = [System.IO.File]::ReadAllBytes((Resolve-Path $Path).ProviderPath)
    if ($bytes.Length -eq 0) {
        return $true
    }

    foreach ($byte in $bytes) {
        if ($byte -ne 0) {
            return $false
        }
    }

    return $true
}

function Sync-OpenPathFirefoxNetworkAutoconfig {
    # writes autoconfig.js and mozilla.cfg into each Firefox install directory; skips files not already OpenPath-managed or already up to date; returns true if at least one directory was updated
    [CmdletBinding(SupportsShouldProcess)]
    param()

    $firefoxDirs = @(Get-OpenPathFirefoxInstallDirectories)
    if ($firefoxDirs.Count -eq 0) {
        Write-OpenPathLog 'Firefox not detected; network autoconfig skipped' -Level WARN
        return $false
    }

    $content = New-OpenPathFirefoxNetworkAutoconfigContent
    $written = 0
    foreach ($firefoxDir in $firefoxDirs) {
        $defaultsPrefDir = Join-Path $firefoxDir 'defaults\pref'
        $autoconfigPath = Join-Path $defaultsPrefDir 'autoconfig.js'
        $mozillaCfgPath = Join-Path $firefoxDir 'mozilla.cfg'

        try {
            if ($PSCmdlet.ShouldProcess($firefoxDir, 'Write OpenPath Firefox network autoconfig')) {
                $canWrite = $true
                $blankPaths = @()
                foreach ($existingPath in @($autoconfigPath, $mozillaCfgPath)) {
                    if (Test-Path $existingPath) {
                        if (Test-OpenPathFirefoxConfigFileBlank -Path $existingPath) {
                            $blankPaths += $existingPath
                            continue
                        }
                        $existingContent = Get-Content $existingPath -Raw -ErrorAction Stop
                        if ($existingContent -notlike "*$script:OpenPathFirefoxConfigMarker*") {
                            Write-OpenPathLog "Skipping Firefox network autoconfig in $firefoxDir because $existingPath is not OpenPath-managed" -Level WARN
                            $canWrite = $false
                            break
                        }
                    }
                }
                if (-not $canWrite) { continue }
                $updated = $false
                foreach ($target in @(
                        @{ Path = $autoconfigPath; Value = $content.AutoconfigJs },
                        @{ Path = $mozillaCfgPath; Value = $content.MozillaCfg }
                    )) {
                    if (Test-OpenPathFirefoxConfigFileCurrent -Path $target.Path -Value $target.Value) { continue }
                    Write-OpenPathUtf8NoBomFile -Path $target.Path -Value $target.Value
                    if ($blankPaths -contains $target.Path) {
                        Write-OpenPathLog "Repairing blank Firefox network autoconfig file: $($target.Path)" -Level WARN
                    }
                    $updated = $true
                }
                if ($updated) { $written++ }
            }
        }
        catch {
            Write-OpenPathLog "Failed to write Firefox network autoconfig in $firefoxDir : $_" -Level WARN
        }
    }

    return ($written -gt 0)
}

function Remove-OpenPathFirefoxNetworkAutoconfig {
    # removes OpenPath-managed autoconfig files from each Firefox install directory; silently skips files not bearing the OpenPath marker
    [CmdletBinding(SupportsShouldProcess)]
    param()

    foreach ($firefoxDir in @(Get-OpenPathFirefoxInstallDirectories)) {
        $paths = @(
            (Join-Path $firefoxDir 'defaults\pref\autoconfig.js'),
            (Join-Path $firefoxDir 'mozilla.cfg')
        )

        foreach ($path in $paths) {
            if (-not (Test-Path $path)) { continue }
            try {
                $isManaged = Test-OpenPathFirefoxConfigFileBlank -Path $path
                if (-not $isManaged) {
                    $content = Get-Content $path -Raw -ErrorAction Stop
                    $isManaged = $content -like "*$script:OpenPathFirefoxConfigMarker*"
                }
                if (-not $isManaged) {
                    Write-OpenPathLog "Skipping non-OpenPath Firefox autoconfig file: $path" -Level WARN
                    continue
                }
                if ($PSCmdlet.ShouldProcess($path, 'Remove OpenPath Firefox network autoconfig')) {
                    Remove-Item $path -Force -ErrorAction SilentlyContinue
                }
            }
            catch {
                Write-OpenPathLog "Failed to remove Firefox network autoconfig file $path : $_" -Level WARN
            }
        }
    }
}

Export-ModuleMember -Function @(
    'New-OpenPathFirefoxNetworkAutoconfigContent',
    'Get-OpenPathFirefoxInstallDirectories',
    'Sync-OpenPathFirefoxNetworkAutoconfig',
    'Remove-OpenPathFirefoxNetworkAutoconfig'
)
