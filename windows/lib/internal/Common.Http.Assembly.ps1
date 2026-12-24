function Ensure-OpenPathHttpAssembly {
    if ('System.Net.Http.HttpClientHandler' -as [type]) {
        return
    }

    try {
        Add-Type -AssemblyName 'System.Net.Http' -ErrorAction Stop
    }
    catch {
        try {
            [System.Reflection.Assembly]::Load('System.Net.Http') | Out-Null
        }
        catch {
            throw "Failed to load System.Net.Http assembly: $_"
        }
    }

    if (-not ('System.Net.Http.HttpClientHandler' -as [type])) {
        throw 'System.Net.Http assembly loaded, but HttpClientHandler is still unavailable'
    }
}

function Test-OpenPathTokenRejectedResponse {
    # true only for the server's explicit "this machine token is not valid" answer: 403 with both
    # the rejection header and code. A portal or proxy 403 lacks them and is an ordinary failure.
    param(
        [Parameter(Mandatory = $true)]
        [object]$Response
    )

    if ([int]$Response.StatusCode -ne 403) {
        return $false
    }

    $values = $null
    if (-not $Response.Headers.TryGetValues('X-OpenPath-Token-Status', [ref]$values)) {
        return $false
    }
    if (@($values) -notcontains 'rejected') {
        return $false
    }

    try {
        $body = $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        return ([string]$body.code -ceq 'MACHINE_TOKEN_REJECTED')
    }
    catch {
        return $false
    }
}

function Invoke-OpenPathHttpGetText {
    <#
    .SYNOPSIS
        Performs a GET request and returns status, content, and ETag.
    #>
    param(
        [Parameter(Mandatory = $true)]
        [string]$RequestUrl,

        [string]$IfNoneMatch,

        [int]$TimeoutSec = 30
    )

    $client = $null
    $response = $null

    try {
        Ensure-OpenPathHttpAssembly

        $handler = [System.Net.Http.HttpClientHandler]::new()
        if ($handler.PSObject.Properties['AutomaticDecompression']) {
            $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
        }

        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds($TimeoutSec)

        $request = [System.Net.Http.HttpRequestMessage]::new(
            [System.Net.Http.HttpMethod]::Get,
            $RequestUrl
        )

        if ($IfNoneMatch) {
            try {
                $request.Headers.IfNoneMatch.Add([System.Net.Http.Headers.EntityTagHeaderValue]::Parse($IfNoneMatch))
            }
            catch {
                # Ignore invalid cached ETag
            }
        }

        $response = $client.SendAsync($request).GetAwaiter().GetResult()

        $statusCode = [int]$response.StatusCode
        $etag = $null
        if ($response.Headers.ETag) {
            $etag = $response.Headers.ETag.ToString()
        }

        if ($statusCode -eq 304) {
            return [PSCustomObject]@{
                StatusCode = $statusCode
                Content    = ''
                ETag       = $etag
            }
        }

        if (-not $response.IsSuccessStatusCode) {
            if (Test-OpenPathTokenRejectedResponse -Response $response) {
                $rejection = [System.InvalidOperationException]::new("HTTP $statusCode")
                $rejection.Data['OpenPathTokenRejected'] = $true
                throw $rejection
            }
            throw "HTTP $statusCode"
        }

        $content = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        return [PSCustomObject]@{
            StatusCode = $statusCode
            Content    = $content
            ETag       = $etag
        }
    }
    finally {
        if ($response) { $response.Dispose() }
        if ($client) { $client.Dispose() }
    }
}
