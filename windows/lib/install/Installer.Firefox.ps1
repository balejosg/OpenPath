# Installs Firefox Release when this computer has none.
#
# Firefox is the browser students use, and app control validates its rules
# against an existing one, so an install cannot finish without it. The package
# does not carry Firefox:
# only the computers that lack it download it, from Mozilla, in its current
# version. What makes the download trustworthy is Mozilla's Authenticode
# signature, checked before the file runs, so no version or hash is pinned here.

. (Join-Path (Split-Path $PSScriptRoot -Parent) 'internal\Browser.FirefoxDiscovery.ps1')

$script:OpenPathFirefoxSetupSigner = 'Mozilla Corporation'

function Get-OpenPathFirefoxSetupLanguages {
    <#
    .SYNOPSIS
        Returns the Mozilla language codes to try, best match first
    .DESCRIPTION
        Mozilla names some builds by language and region (es-ES) and others by
        language alone (ca, fr), so both forms of the Windows display language
        are tried. en-US always exists.
    #>
    $culture = [string](Get-UICulture).Name
    $languages = @()
    if ($culture) {
        $languages += $culture
        $languages += ($culture -split '-')[0]
    }
    $languages += 'en-US'
    return @($languages | Select-Object -Unique)
}

function Save-OpenPathFirefoxSetup {
    <#
    .SYNOPSIS
        Downloads the current Firefox Release installer from Mozilla
    .DESCRIPTION
        Mozilla answers 404 for a language it does not publish, which moves on to
        the next one. Any other failure is retried and then thrown.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$DestinationPath,

        [int]$MaximumAttempts = 3,

        [int]$RetryDelaySeconds = 5
    )

    # Windows PowerShell 5.1 redraws its progress bar for every block it reads,
    # which makes a 100 MB download many times slower.
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    $platform = if ([Environment]::Is64BitOperatingSystem) { 'win64' } else { 'win' }
    foreach ($language in Get-OpenPathFirefoxSetupLanguages) {
        $uri = "https://download.mozilla.org/?product=firefox-latest-ssl&os=$platform&lang=$language"
        for ($attempt = 1; $attempt -le $MaximumAttempts; $attempt++) {
            try {
                Invoke-WebRequest -Uri $uri -OutFile $DestinationPath -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop
                return
            }
            catch {
                $failure = $_
                $statusCode = 0
                try { $statusCode = [int]$failure.Exception.Response.StatusCode } catch { $statusCode = 0 }
                if ($statusCode -eq 404) { break }
                if ($attempt -eq $MaximumAttempts) { throw $failure }
                Start-Sleep -Seconds $RetryDelaySeconds
            }
        }
    }

    throw "Mozilla publishes no Firefox installer for platform $platform"
}

function Test-OpenPathFirefoxSetupSignature {
    <#
    .SYNOPSIS
        Returns true only when Mozilla signed the file and Windows trusts the signature
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $signature = Get-AuthenticodeSignature -LiteralPath $Path -ErrorAction Stop
    if ([string]$signature.Status -ne 'Valid' -or $null -eq $signature.SignerCertificate) {
        return $false
    }

    $signer = $signature.SignerCertificate.GetNameInfo(
        [System.Security.Cryptography.X509Certificates.X509NameType]::SimpleName,
        $false
    )
    return ([string]$signer -ceq $script:OpenPathFirefoxSetupSigner)
}

function Invoke-OpenPathFirefoxSetup {
    <#
    .SYNOPSIS
        Runs the Firefox installer silently for all users and returns its exit code
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [int]$TimeoutSeconds = 600
    )

    $process = Start-Process -FilePath $Path -ArgumentList '/S' -PassThru -ErrorAction Stop
    # Without -Wait, Windows PowerShell keeps ExitCode readable only if the
    # handle was opened while the process was alive.
    $null = $process.Handle
    if (-not $process.WaitForExit($TimeoutSeconds * 1000)) {
        Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
        throw "the Firefox installer did not finish in $TimeoutSeconds seconds"
    }
    return [int]$process.ExitCode
}

function New-OpenPathFirefoxInstallResult {
    param(
        [ValidateSet('present', 'installed', 'failed')]
        [string]$Status,

        [string]$ReasonCode = '',

        [string]$Message = '',

        [string]$Path = ''
    )

    return [PSCustomObject][ordered]@{
        Status     = $Status
        ReasonCode = $ReasonCode
        Message    = $Message
        Path       = $Path
    }
}

function Install-OpenPathFirefoxIfMissing {
    <#
    .SYNOPSIS
        Makes sure this computer has Firefox Release, installing it from Mozilla if needed
    .DESCRIPTION
        Never throws: the caller decides whether a missing Firefox stops the
        install. A computer that already has another edition (ESR, Beta,
        Developer, Nightly) is left alone, because installing Release would
        replace a browser somebody chose.
    #>
    [CmdletBinding()]
    param()

    $discovery = Get-OpenPathFirefoxReleaseDiscovery
    if ($discovery.Path) {
        return New-OpenPathFirefoxInstallResult -Status present -Path $discovery.Path
    }

    foreach ($candidate in @($discovery.RejectedCandidates)) {
        $channel = Get-OpenPathFirefoxReleaseInstallationChannel -FirefoxPath ([string]$candidate.Path)
        if ($channel -and $channel -ne 'release') {
            return New-OpenPathFirefoxInstallResult `
                -Status failed `
                -ReasonCode 'firefox_unsupported_edition' `
                -Message "Firefox at $($candidate.Path) is the '$channel' edition, which OpenPath does not support. Replace it with the standard Firefox and run the installer again."
        }
    }

    $downloadRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('openpath-firefox-' + [Guid]::NewGuid().ToString('N'))
    $setupPath = Join-Path $downloadRoot 'Firefox-Setup.exe'
    $reasonCode = 'firefox_download_failed'
    try {
        New-Item -ItemType Directory -Path $downloadRoot -Force -ErrorAction Stop | Out-Null
        Save-OpenPathFirefoxSetup -DestinationPath $setupPath

        # A captive portal or a filtering proxy can answer with something else.
        $reasonCode = 'firefox_signature_invalid'
        if (-not (Test-OpenPathFirefoxSetupSignature -Path $setupPath)) {
            throw 'the downloaded file is not signed by Mozilla, so it was not run'
        }

        $reasonCode = 'firefox_setup_failed'
        $exitCode = Invoke-OpenPathFirefoxSetup -Path $setupPath
        if ($exitCode -ne 0) {
            throw "the Firefox installer ended with code $exitCode"
        }

        $discovery = Get-OpenPathFirefoxReleaseDiscovery
        if (-not $discovery.Path) {
            throw 'the Firefox installer finished but Firefox was not found'
        }
        return New-OpenPathFirefoxInstallResult -Status installed -Path $discovery.Path
    }
    catch {
        return New-OpenPathFirefoxInstallResult `
            -Status failed `
            -ReasonCode $reasonCode `
            -Message "Firefox could not be installed from Mozilla: $($_.Exception.Message)"
    }
    finally {
        Remove-Item -LiteralPath $downloadRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
