# Packs one asset's JSON metadata into SharePoint text fields and unpacks it again.
# Large values are compressed into the overflow fields; every value is hashed.

$script:MetadataFields = @(
    'ImmichAssetJson', 'ImmichExifJson', 'ImmichCustomMetadataJson',
    'EmbeddedExifToolJson', 'VideoAudioMetadataJson', 'AlbumMembershipJson',
    'ExporterDiagnosticsJson'
)
$script:OverflowFields = @(
    'MetadataOverflow01', 'MetadataOverflow02',
    'MetadataOverflow03', 'MetadataOverflow04'
)
$script:FieldSizeLimit = 50000  # Conservative UTF-16 character ceiling per text field
$script:StrictUtf8 = [System.Text.UTF8Encoding]::new($false, $true)

function Get-Immich2SPHash {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    return [Convert]::ToHexString(
        [System.Security.Cryptography.SHA256]::HashData($Bytes)
    ).ToLowerInvariant()
}

function Compress-Immich2SPBytes {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    $stream = [System.IO.MemoryStream]::new()
    try {
        $zip = [System.IO.Compression.GZipStream]::new(
            $stream, [System.IO.Compression.CompressionLevel]::Optimal, $true
        )
        try { $zip.Write($Bytes, 0, $Bytes.Length) }
        finally { $zip.Dispose() }
        return ,$stream.ToArray()
    }
    finally { $stream.Dispose() }
}

function Expand-Immich2SPBytes {
    param([Parameter(Mandatory)][byte[]]$Bytes)
    $source = [System.IO.MemoryStream]::new($Bytes)
    $destination = [System.IO.MemoryStream]::new()
    try {
        $zip = [System.IO.Compression.GZipStream]::new(
            $source, [System.IO.Compression.CompressionMode]::Decompress
        )
        try { $zip.CopyTo($destination) }
        finally { $zip.Dispose() }
        return ,$destination.ToArray()
    }
    finally { $destination.Dispose(); $source.Dispose() }
}

function ConvertTo-Immich2SPFieldValues {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Payloads)

    # Build all values and confirm capacity before a caller could write anything.
    $values = [ordered]@{}
    $manifest = [ordered]@{ version = 1; fields = [ordered]@{} }
    $overflowCursor = 0

    foreach ($fieldName in $script:MetadataFields) {
        if (-not $Payloads.Contains($fieldName) -or $null -eq $Payloads[$fieldName]) {
            continue
        }
        $payload = [string]$Payloads[$fieldName]
        $bytes = $script:StrictUtf8.GetBytes($payload)
        $entry = [ordered]@{
            bytes  = $bytes.Length
            sha256 = Get-Immich2SPHash -Bytes $bytes
        }

        if ($payload.Length -le $script:FieldSizeLimit) {
            $entry['storage'] = 'direct'
            $values[$fieldName] = $payload
        }
        else {
            $encoded = [Convert]::ToBase64String(
                (Compress-Immich2SPBytes -Bytes $bytes)
            )
            $count = [int][Math]::Ceiling($encoded.Length / $script:FieldSizeLimit)
            if ($overflowCursor + $count -gt $script:OverflowFields.Count) {
                throw "Metadata exceeds the four overflow fields at '$fieldName' (requires $count more, $($script:OverflowFields.Count - $overflowCursor) remain). No data written."
            }
            $chunkNames = @()
            for ($i = 0; $i -lt $count; $i++) {
                $chunkName = $script:OverflowFields[$overflowCursor]
                $overflowCursor++
                $offset = $i * $script:FieldSizeLimit
                $length = [Math]::Min($script:FieldSizeLimit, $encoded.Length - $offset)
                $values[$chunkName] = $encoded.Substring($offset, $length)
                $chunkNames += $chunkName
            }
            $entry['storage'] = 'overflow'
            $entry['encoding'] = 'gzip+base64'
            $entry['chunks'] = @($chunkNames)
        }
        $manifest.fields[$fieldName] = $entry
    }

    $manifestJson = ConvertTo-Json -InputObject $manifest -Compress -Depth 20
    if ($manifestJson.Length -gt $script:FieldSizeLimit) {
        throw 'Metadata manifest exceeds the field capacity. No data written.'
    }
    $values['MetadataPayloadManifest'] = $manifestJson
    return [pscustomobject]@{
        Values = $values
        OverflowChunkCount = $overflowCursor
        MetadataCategoryCount = $manifest.fields.Count
    }
}

function ConvertFrom-Immich2SPFieldValues {
    param([Parameter(Mandatory)][System.Collections.IDictionary]$Values)

    if (-not $Values.Contains('MetadataPayloadManifest')) {
        throw 'Missing metadata manifest.'
    }
    $manifest = [string]$Values['MetadataPayloadManifest'] | ConvertFrom-Json -AsHashtable
    if ($manifest.version -ne 1 -or $null -eq $manifest.fields) {
        throw 'Unexpected manifest version or format.'
    }
    $result = [ordered]@{}
    $seenChunks = [System.Collections.Generic.HashSet[string]]::new()

    foreach ($fieldName in $manifest.fields.Keys) {
        if ($fieldName -notin $script:MetadataFields) {
            throw "Unrecognized metadata category: $fieldName"
        }
        $entry = $manifest.fields[$fieldName]
        switch ($entry.storage) {
            'direct' {
                if (-not $Values.Contains($fieldName) -or $null -eq $Values[$fieldName]) {
                    throw "Missing direct metadata field: $fieldName"
                }
                $text = [string]$Values[$fieldName]
                $bytes = $script:StrictUtf8.GetBytes($text)
            }
            'overflow' {
                if ($entry.encoding -ne 'gzip+base64' -or @($entry.chunks).Count -lt 1) {
                    throw "Invalid overflow manifest for $fieldName"
                }
                $builder = [System.Text.StringBuilder]::new()
                foreach ($chunkName in $entry.chunks) {
                    if ($chunkName -notin $script:OverflowFields -or
                        -not $seenChunks.Add([string]$chunkName)) {
                        throw "Unrecognized or reused overflow chunk: $chunkName"
                    }
                    if (-not $Values.Contains($chunkName) -or
                        [string]::IsNullOrEmpty([string]$Values[$chunkName])) {
                        throw "Missing overflow chunk: $chunkName"
                    }
                    [void]$builder.Append([string]$Values[$chunkName])
                }
                $compressed = [Convert]::FromBase64String($builder.ToString())
                $bytes = Expand-Immich2SPBytes -Bytes $compressed
                $text = $script:StrictUtf8.GetString($bytes)
            }
            default { throw "Unknown storage mode for $fieldName" }
        }
        if ($bytes.Length -ne [long]$entry.bytes -or
            (Get-Immich2SPHash -Bytes $bytes) -cne [string]$entry.sha256) {
            throw "Metadata integrity check failed for $fieldName"
        }
        $result[$fieldName] = $text
    }
    return ,$result
}
