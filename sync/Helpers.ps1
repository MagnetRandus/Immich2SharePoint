# Verified downloads and error messages that never reveal tokens, URLs or paths.

# PowerShell waits for ever by default, so a dropped network would freeze a run.
# The first limit covers the wait for an answer, the second a pause during it.
$script:Timeouts = @{ ConnectionTimeoutSeconds = 300; OperationTimeoutSeconds = 120 }

function Save-Immich2SPGraphDriveItemContent {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$GraphBaseUri,
        [Parameter(Mandatory)][string]$DriveId,
        [Parameter(Mandatory)][string]$DriveItemId,
        [Parameter(Mandatory)][Collections.IDictionary]$Headers,
        [Parameter(Mandatory)][string]$OutFile
    )

    if ([string]::IsNullOrWhiteSpace($DriveId) -or [string]::IsNullOrWhiteSpace($DriveItemId)) {
        throw 'Cannot download a drive item without drive and item IDs.'
    }
    $uri = "$($GraphBaseUri.TrimEnd('/'))/drives/$([uri]::EscapeDataString($DriveId))/items/$([uri]::EscapeDataString($DriveItemId))/content"
    Invoke-WebRequest -Method Get -Uri $uri -Headers $Headers -OutFile $OutFile @script:Timeouts -ErrorAction Stop | Out-Null
}

function Assert-Immich2SPFileSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$ExpectedSha256,
        [string]$FailureMessage = 'Downloaded file SHA-256 mismatch.'
    )

    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
    if ($actual -cne $ExpectedSha256.ToLowerInvariant()) { throw $FailureMessage }
}

function Get-Immich2SPGraphErrorDetail {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][Management.Automation.ErrorRecord]$ErrorRecord,
        [Parameter(Mandatory)][string]$Operation,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [switch]$IsUploadSession
    )

    $statusCode = 0
    # A dropped connection has neither a response nor error details.
    $response = $ErrorRecord.Exception.PSObject.Properties['Response']
    if ($null -ne $response -and $null -ne $response.Value) {
        try { $statusCode = [int]$response.Value.StatusCode } catch { $statusCode = 0 }
    }
    $graphCode = ''
    $graphMessage = ''
    $errorText = if ($null -ne $ErrorRecord.ErrorDetails) { [string]$ErrorRecord.ErrorDetails.Message } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($errorText)) {
        try {
            $errorObject = ConvertFrom-Json -InputObject $errorText -ErrorAction Stop
            if ($null -ne $errorObject.error) {
                $graphCode = [string]$errorObject.error.code
                $graphMessage = [string]$errorObject.error.message
            }
        } catch { }
    }
    if ([string]::IsNullOrWhiteSpace($graphMessage)) { $graphMessage = [string]$ErrorRecord.Exception.Message }
    $safeUri = '[upload-session URL omitted]'
    if (-not $IsUploadSession) {
        try {
            $parsed = [uri]$Uri
            $safeUri = $parsed.GetLeftPart([UriPartial]::Path)
        } catch { $safeUri = '[invalid URL omitted]' }
    }
    $statusText = if ($statusCode) { [string]$statusCode } else { 'unavailable' }
    $codeText = if ([string]::IsNullOrWhiteSpace($graphCode)) { '' } else { " [$graphCode]" }
    [pscustomobject]@{
        StatusCode = $statusCode
        Message = "Graph operation '$Operation' failed: $($Method.ToUpperInvariant()) $safeUri; HTTP $statusText$codeText; $graphMessage"
    }
}

function Get-Immich2SPSafePowerShellError([System.Management.Automation.ErrorRecord]$ErrorRecord) {
    # Preserve actionable PowerShell diagnostics while redacting values that may
    # contain credentials, private endpoints, local paths, or upload-session URLs.
    $redact = {
        param([string]$Text)
        if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
        $safe = $Text -replace '(?i)Bearer\s+[A-Za-z0-9._~+/=-]+', 'Bearer [REDACTED]'
        $safe = $safe -replace '(?i)(x-api-key|authorization|access[_-]?token|uploadUrl)\s*[:=]\s*[^\s,;]+', '$1=[REDACTED]'
        $safe = $safe -replace 'https?://[^\s''"]+', '[REDACTED-URL]'
        $safe = $safe -replace '(?<![A-Za-z0-9._-])/(?:home|Users|mnt|data)/[^\s''"]+', '[REDACTED-PATH]'
        $safe.Trim()
    }
    $invocation = $ErrorRecord.InvocationInfo
    $scriptName = if ($invocation -and $invocation.ScriptName) { [IO.Path]::GetFileName($invocation.ScriptName) } else { '' }
    [pscustomobject]@{
        ErrorId = [string]$ErrorRecord.FullyQualifiedErrorId
        Message = & $redact ([string]$ErrorRecord.Exception.Message)
        Script = $scriptName
        Line = if ($invocation) { [int]$invocation.ScriptLineNumber } else { 0 }
        Expression = if ($invocation) { & $redact ([string]$invocation.Line) } else { '' }
    }
}
