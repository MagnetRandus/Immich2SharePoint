# Decides what each asset needs and carries it out against SharePoint.
# Dot-sourced by Invoke-Immich2SPSync.ps1 and by the tests.

. (Join-Path $PSScriptRoot 'Codec.ps1')
. (Join-Path $PSScriptRoot 'Helpers.ps1')
. (Join-Path $PSScriptRoot 'Filters.ps1')

$script:Graph = 'https://graph.microsoft.com/v1.0'
# Graph accepts less than 60 MiB per request, in multiples of 320 KiB.
$script:UploadChunkBytes = 64 * 320KB
$script:RetryDelaySeconds = 5
$script:Destinations = @{}

# --- Graph ---------------------------------------------------------------

function Get-GraphHeaders([object]$Connection) {
    # PnP caches and renews the token, so asking each time keeps long runs signed in.
    @{ Authorization = "Bearer $(Get-PnPAccessToken -Connection $Connection)" }
}

$script:AlteredFile = 'The archived file differs from the original in Immich.'

function Test-ConnectionProblem([Exception]$Exception) {
    for ($e = $Exception; $e; $e = $e.InnerException) {
        if ($e -is [Net.Http.HttpRequestException] -or $e -is [TimeoutException] -or $e -is [Threading.Tasks.TaskCanceledException] -or
            $e -is [Net.Sockets.SocketException] -or $e -is [Net.Http.HttpIOException]) { return $true }
    }
    $false
}

function Invoke-WithRetry([scriptblock]$Action, [int]$Attempts = 5) {
    for ($attempt = 1; ; $attempt++) {
        try { return & $Action }
        catch {
            $response = $_.Exception.PSObject.Properties['Response']
            $status = if ($response -and $response.Value) { [int]$response.Value.StatusCode } else { 0 }
            $transient = $status -in 408, 429, 500, 502, 503, 504 -or
                ($status -eq 0 -and (Test-ConnectionProblem $_.Exception))
            if (-not $transient -or $attempt -ge $Attempts) { throw }
            $delay = $script:RetryDelaySeconds * [math]::Pow(2, $attempt - 1)
            try {
                $after = $response.Value.Headers.RetryAfter.Delta
                if ($after) { $delay = [math]::Max($delay, $after.TotalSeconds) }
            } catch { }
            Start-Sleep -Seconds $delay
        }
    }
}

function Set-ListItemColumns([string]$List, [int]$ItemId, [Collections.IDictionary]$Values, [object]$Connection) {
    # SystemUpdate adds no version, so it uses no extra storage. SharePoint may
    # still be processing a new file and then refuses the change for a moment.
    for ($attempt = 1; ; $attempt++) {
        try {
            $null = Set-PnPListItem -List $List -Identity $ItemId -Values $Values -UpdateType SystemUpdate -Connection $Connection -ErrorAction Stop
            return
        }
        catch {
            if ($attempt -ge 6 -or $_.Exception.Message -notmatch 'version conflict|save conflict|has been modified by') { throw }
            Start-Sleep -Seconds ($script:RetryDelaySeconds * $attempt)
        }
    }
}

function Invoke-Graph {
    param([object]$Connection, [string]$Operation, [string]$Method, [string]$Path, [object]$Body, [switch]$AllowNotFound)
    $request = @{ Method = $Method; Uri = "$script:Graph/$Path"; ErrorAction = 'Stop' }
    if ($null -ne $Body) {
        $request.Body = ConvertTo-Json $Body -Compress -Depth 20
        $request.ContentType = 'application/json; charset=utf-8'
    }
    try { Invoke-WithRetry { Invoke-RestMethod @request @script:Timeouts -Headers (Get-GraphHeaders $Connection) } }
    catch {
        $detail = Get-Immich2SPGraphErrorDetail -ErrorRecord $_ -Operation $Operation -Method $Method -Uri $request.Uri
        if ($AllowNotFound -and $detail.StatusCode -eq 404) { return $null }
        throw [InvalidOperationException]::new($detail.Message, $_.Exception)
    }
}

function Send-FileInChunks([string]$UploadUrl, [string]$File) {
    # The upload URL is already authorised; Graph rejects a bearer token here.
    $stream = [IO.File]::OpenRead($File)
    try {
        $total = $stream.Length
        if ($total -lt 1) { throw 'Refusing to upload an empty original.' }
        $position = 0L
        $failures = 0
        while ($true) {
            $buffer = [byte[]]::new([math]::Min([long]$script:UploadChunkBytes, $total - $position))
            $stream.Position = $position
            $stream.ReadExactly($buffer, 0, $buffer.Length)
            $range = "bytes $position-$($position + $buffer.Length - 1)/$total"
            try {
                $result = Invoke-RestMethod -Method Put -Uri $UploadUrl -Body $buffer -Headers @{ 'Content-Range' = $range } `
                    -ContentType 'application/octet-stream' @script:Timeouts -ErrorAction Stop
                $position += $buffer.Length
                $failures = 0
                if ($position -ge $total) { return $result }
            }
            catch {
                $detail = Get-Immich2SPGraphErrorDetail $_ 'upload media bytes' PUT $UploadUrl -IsUploadSession
                $failures++
                if ($failures -ge 5 -or $detail.StatusCode -notin 0, 408, 416, 429, 500, 502, 503, 504) {
                    throw [InvalidOperationException]::new($detail.Message, $_.Exception)
                }
                Start-Sleep -Seconds ($script:RetryDelaySeconds * [math]::Pow(2, $failures - 1))
                # Ask where to resume: the failed piece may have arrived after all.
                try { $status = Invoke-WithRetry { Invoke-RestMethod -Method Get -Uri $UploadUrl @script:Timeouts -ErrorAction Stop } }
                catch { throw [InvalidOperationException]::new('The upload session ended before the file was complete.', $_.Exception) }
                $next = @($status.nextExpectedRanges)[0]
                if ($next) { $position = [long]($next -split '-')[0] }
            }
        }
    }
    finally { $stream.Dispose() }
}

function Test-InPart([string]$AssetId, [int]$Part, [int]$Parts) {
    # A fixed share by ID, so parallel runs never handle the same asset.
    $hash = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::ASCII.GetBytes($AssetId))
    ([BitConverter]::ToUInt32($hash, 0) % $Parts) -eq ($Part - 1)
}

# --- What is already archived ---------------------------------------------

function Get-ArchiveIndex([object[]]$Owners, [string]$MetadataList, [object]$Connection) {
    # One paged read per list. Later runs decide from this without touching the files.
    $photos = @{}
    $metadata = @{}
    foreach ($library in @($Owners.library | Sort-Object -Unique)) {
        Get-PnPListItem -List $library -PageSize 2000 -Connection $Connection -ErrorAction Stop `
            -Fields ID, ImmichAssetId, OriginalSha256, File_x0020_Size | ForEach-Object {
                $id = [string]$_.FieldValues['ImmichAssetId']
                if ($id) {
                    if (-not $photos.ContainsKey($id)) { $photos[$id] = [Collections.Generic.List[object]]::new() }
                    $photos[$id].Add([pscustomobject]@{
                        Library = $library
                        ItemId  = [int]$_.FieldValues['ID']
                        Sha256  = [string]$_.FieldValues['OriginalSha256']
                        Bytes   = [long]$_.FieldValues['File_x0020_Size']
                    })
                }
            }
    }
    Get-PnPListItem -List $MetadataList -PageSize 2000 -Connection $Connection -ErrorAction Stop `
        -Fields ID, ImmichAssetId, ArchiveStatus, ImmichSha1, ExtractorVersion | ForEach-Object {
            $id = [string]$_.FieldValues['ImmichAssetId']
            if ($id) {
                if (-not $metadata.ContainsKey($id)) { $metadata[$id] = [Collections.Generic.List[object]]::new() }
                $metadata[$id].Add([pscustomobject]@{
                    ItemId      = [int]$_.FieldValues['ID']
                    Status      = [string]$_.FieldValues['ArchiveStatus']
                    Sha1        = [string]$_.FieldValues['ImmichSha1']
                    Fingerprint = [string]$_.FieldValues['ExtractorVersion']
                })
            }
        }
    [pscustomobject]@{ Photos = $photos; Metadata = $metadata }
}

function Get-AssetPlan([object]$Asset, [string]$Library, [object]$Index) {
    # Unchanged  nothing to do
    # Changed    the file is archived; refresh its metadata
    # Incomplete an earlier run was interrupted, or a part is missing; repair it
    # New        not archived yet
    # Conflict   needs a person; never overwritten
    $photos = @($Index.Photos[$Asset.id] | Where-Object { $_ })
    $metadata = @($Index.Metadata[$Asset.id] | Where-Object { $_ })
    $state, $reason = & {
        if ($photos.Count -gt 1 -or $metadata.Count -gt 1) { 'Conflict', 'SharePoint holds more than one entry for this asset'; return }
        if ($photos.Count -and $photos[0].Library -cne $Library) { 'Conflict', 'archived in a different library'; return }
        if ($metadata.Count -and $metadata[0].Sha1 -and $metadata[0].Sha1 -cne $Asset.sha1) {
            'Conflict', 'the original in Immich has changed since it was archived'; return
        }
        if (-not $photos.Count -and -not $metadata.Count) { 'New', ''; return }
        if (-not $photos.Count) { 'Incomplete', 'file missing from the library'; return }
        if (-not $metadata.Count) { 'Incomplete', 'metadata missing'; return }
        if ($metadata[0].Status -cne 'verified') { 'Incomplete', 'metadata not verified'; return }
        if (-not $photos[0].Sha256) { 'Incomplete', 'file not verified'; return }
        if ($Asset.bytes -and $photos[0].Bytes -and [long]$Asset.bytes -ne $photos[0].Bytes) { 'Incomplete', 'file size differs'; return }
        if ($metadata[0].Fingerprint -cne $Asset.fingerprint) { 'Changed', 'details changed in Immich'; return }
        'Unchanged', ''
    }
    [pscustomobject]@{
        Asset = $Asset; Library = $Library; State = $state; Reason = $reason
        Photo = if ($photos.Count) { $photos[0] } else { $null }
        Metadata = if ($metadata.Count) { $metadata[0] } else { $null }
    }
}

# --- Metadata --------------------------------------------------------------

function Get-Optional([object]$InputObject, [string]$Name) {
    if ($null -eq $InputObject) { return $null }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -ne $property) { $property.Value }
}

function Get-DateTaken([object]$LocalClock, [object]$Exif) {
    # Immich's local time comes first: it is right for videos, whose embedded
    # time is UTC, and it follows corrections made in Immich.
    foreach ($candidate in @($LocalClock, (Get-Optional $Exif 'ExifIFD:DateTimeOriginal'), (Get-Optional $Exif 'QuickTime:CreateDate'))) {
        if ($candidate -is [datetime]) { $candidate = $candidate.ToString('yyyy-MM-ddTHH:mm:ss') }
        # Keep the clock reading only; a zone suffix must not shift it.
        if ([string]$candidate -match '^(\d{4})[:-](\d\d)[:-](\d\d)[T ](\d\d:\d\d:\d\d)') {
            $date = [datetime]::MinValue
            $text = "$($Matches[1])-$($Matches[2])-$($Matches[3])T$($Matches[4])"
            if ([datetime]::TryParseExact($text, 'yyyy-MM-ddTHH:mm:ss', [cultureinfo]::InvariantCulture, 'None', [ref]$date) -and $date.Year -ge 1900) {
                return [pscustomobject]@{ Raw = [string]$candidate; Clock = $date }
            }
        }
    }
    throw 'Immich has no usable date for this asset.'
}

function ConvertTo-SiteUtc([datetime]$Clock, [object]$Connection) {
    # SharePoint shows dates in the site's time zone, so convert the clock reading
    # to the UTC value that displays as that same reading.
    $argument = [uri]::EscapeDataString("'$($Clock.ToString('yyyy-MM-ddTHH:mm:ss'))'")
    $result = Invoke-PnPSPRestMethod -Method Get -Connection $Connection -ErrorAction Stop `
        -Url "/_api/web/RegionalSettings/TimeZone/LocalTimeToUTC(@date)?@date=$argument"
    $value = (Get-Optional $result 'value') ?? (Get-Optional $result 'LocalTimeToUTC')
    if (-not $value) { throw 'SharePoint did not convert the capture time.' }
    ConvertTo-Utc $value
}

function ConvertTo-Utc([object]$Value) {
    if ($Value -isnot [datetime]) {
        $Value = [datetime]::Parse([string]$Value, [cultureinfo]::InvariantCulture, 'AssumeUniversal, AdjustToUniversal')
    }
    if ($Value.Kind -eq 'Local') { return $Value.ToUniversalTime() }
    [datetime]::SpecifyKind($Value, 'Utc')
}

function Get-ArchivePath([object]$Asset, [datetime]$Clock) {
    # Named by Immich ID, so original names can repeat or contain anything.
    $extension = [IO.Path]::GetExtension([string]$Asset.fileName).ToLowerInvariant()
    if ($extension -notmatch '^\.[a-z0-9]{1,12}$') { $extension = [IO.Path]::GetExtension([string]$Asset.path).ToLowerInvariant() }
    if ($extension -notmatch '^\.[a-z0-9]{1,12}$') { $extension = '' }
    '{0:yyyy}/{0:MM}/{1}{2}' -f $Clock, $Asset.id, $extension
}

function Get-PackedMetadata([Collections.IDictionary]$Payloads) {
    # Oversized metadata must never keep a photo from being archived. Everything
    # ExifTool reads is still inside the original file, so that is what gives way.
    try { return [pscustomobject]@{ Packed = ConvertTo-Immich2SPFieldValues $Payloads; Payloads = $Payloads } }
    catch { if ($_.Exception.Message -notlike 'Metadata exceeds*') { throw } }
    $reduced = [ordered]@{}
    foreach ($name in $Payloads.Keys) { $reduced[$name] = $Payloads[$name] }
    $reduced.EmbeddedExifToolJson = '{"omitted":"too large for SharePoint; still embedded in the original file"}'
    [pscustomobject]@{ Packed = ConvertTo-Immich2SPFieldValues $reduced; Payloads = $reduced }
}

function Get-ViewerUrl([string]$FileUrl) {
    # Opens the photo in SharePoint's viewer, with the rest of its month folder
    # to page through. A link column holds at most 255 characters.
    if ($FileUrl -notmatch '^(https://[^/]+)(/.+)(/\d{4}/\d\d)/[^/]+$') { return $FileUrl }
    $site, $library, $folder = $Matches[1..3]
    $path = [uri]::EscapeDataString([uri]::UnescapeDataString($FileUrl.Substring($site.Length)))
    $parent = [uri]::EscapeDataString([uri]::UnescapeDataString($library + $folder))
    $url = "$site$library/Forms/AllItems.aspx?id=$path&parent=$parent"
    if ($url.Length -le 255) { $url } else { $FileUrl }
}

function Get-MetadataValues {
    param([object]$Plan, [object]$Facts, [object]$Embedded, [object]$Date, [datetime]$Utc, [object]$Document, [object]$Packed)
    $asset = $Plan.Asset
    $row = $Facts.asset | ConvertFrom-Json
    $exif = $Facts.exifRow | ConvertFrom-Json
    $values = [ordered]@{
        Title = [string]$asset.fileName; ImmichAssetId = $asset.id
        OriginalSha256 = $Facts.sha256; OriginalByteLength = $Facts.bytes
        OriginalFileName = [string]$asset.fileName
        OriginalMimeType = [string]((Get-Optional $Embedded 'File:MIMEType') ?? 'application/octet-stream')
        ImmichSha1 = [string]$asset.sha1; MediaType = [string]$asset.type
        DateTimeOriginal = $Utc.ToString('o'); DateTimeOriginalRaw = $Date.Raw
        PhotoLibraryName = $Plan.Library; PhotoLibraryItemId = $Document.ItemId
        PhotoUniqueId = $Document.UniqueId
        # PnP takes a link as "address, text". A comma in the address would end it early.
        PhotosLibraryUrl = "$((Get-ViewerUrl $Document.Url).Replace(',', '%2C')), View"
        AlbumNames = @($asset.albums | ForEach-Object { $_.albumName }) -join '; '
        LastSyncedAt = [datetime]::UtcNow.ToString('o')
    }
    foreach ($map in @(@('Width', 'width', 'exifImageWidth'), @('Height', 'height', 'exifImageHeight'))) {
        $value = (Get-Optional $row $map[1]) ?? (Get-Optional $exif $map[2])
        if ($null -ne $value) { $values[$map[0]] = $value }
    }
    # Written even when empty, so clearing a value in Immich clears it here too.
    foreach ($map in @(@('CameraMake', 'make'), @('CameraModel', 'model'), @('LensModel', 'lensModel'), @('GeoCity', 'city'),
            @('GeoState', 'state'), @('GeoCountry', 'country'), @('ImmichDescription', 'description'))) {
        $text = "$(Get-Optional $exif $map[1])"
        if ($map[0] -cne 'ImmichDescription' -and $text.Length -gt 255) { $text = $text.Substring(0, 255) }
        $values[$map[0]] = $text
    }
    foreach ($map in @(@('GpsLatitude', 'latitude'), @('GpsLongitude', 'longitude'))) { $values[$map[0]] = Get-Optional $exif $map[1] }
    foreach ($name in @($script:MetadataFields) + @($script:OverflowFields) + 'MetadataPayloadManifest') {
        $values[$name] = if ($Packed.Values.Contains($name)) { $Packed.Values[$name] } else { $null }
    }
    $values
}

function Assert-StoredMetadata([object]$Item, [Collections.IDictionary]$Values, [Collections.IDictionary]$Payloads, [datetime]$Utc) {
    $stored = $Item.FieldValues
    foreach ($name in 'ImmichAssetId', 'OriginalSha256', 'PhotoLibraryName', 'PhotoLibraryItemId', 'PhotoUniqueId') {
        if ([string]$stored[$name] -cne [string]$Values[$name]) { throw "Stored metadata does not match for $name." }
    }
    $link = $stored['PhotosLibraryUrl']
    if ("$(Get-Optional $link 'Url'), $(Get-Optional $link 'Description')" -cne $Values['PhotosLibraryUrl']) { throw 'The link to the photo was not stored correctly.' }
    Assert-StoredDate $stored['DateTimeOriginal'] $Utc
    $fields = @{}
    foreach ($name in @($script:MetadataFields) + @($script:OverflowFields) + 'MetadataPayloadManifest') {
        if ($null -ne $stored[$name]) { $fields[$name] = [string]$stored[$name] }
    }
    # Decoding also checks the size and hash of every value.
    $decoded = ConvertFrom-Immich2SPFieldValues -Values $fields
    foreach ($name in $Payloads.Keys) {
        if ([string]$decoded[$name] -cne [string]$Payloads[$name]) { throw "Stored metadata does not match for $name." }
    }
}

function Assert-StoredDate([object]$Stored, [datetime]$Utc) {
    if ($null -eq $Stored -or [math]::Abs(((ConvertTo-Utc $Stored) - $Utc).TotalSeconds) -gt 1) { throw 'The stored capture time does not match.' }
}

# --- Archiving one asset -----------------------------------------------------

function Get-Destination([string]$Library, [object]$Connection) {
    if (-not $script:Destinations.ContainsKey($Library)) {
        $web = [uri]$Connection.Url
        $site = Invoke-Graph $Connection 'find the site' GET "sites/$($web.Host):$($web.AbsolutePath.TrimEnd('/'))"
        $list = Get-PnPList -Identity $Library -Connection $Connection -ErrorAction Stop
        $drive = Invoke-Graph $Connection 'find the library' GET "sites/$($site.id)/lists/$($list.Id)/drive"
        $script:Destinations[$Library] = [pscustomobject]@{ SiteId = $site.id; ListId = $list.Id; DriveId = $drive.id; Folders = @{} }
    }
    $script:Destinations[$Library]
}

function Get-FolderId([object]$Destination, [string]$Folder, [object]$Connection) {
    if ($Destination.Folders.ContainsKey($Folder)) { return $Destination.Folders[$Folder] }
    $drive = "drives/$($Destination.DriveId)"
    $parent = (Invoke-Graph $Connection 'find the library root' GET "$drive/root").id
    $path = ''
    foreach ($part in $Folder -split '/') {
        $path = if ($path) { "$path/$part" } else { $part }
        if (-not $Destination.Folders.ContainsKey($path)) {
            $item = Invoke-Graph $Connection 'find a folder' GET "$drive/root:/$path" -AllowNotFound
            if (-not $item) {
                try {
                    $item = Invoke-Graph $Connection 'create a folder' POST "$drive/items/$parent/children" `
                        @{ name = $part; folder = @{}; '@microsoft.graph.conflictBehavior' = 'fail' }
                }
                catch {
                    # Another part of a parallel run may have just created it.
                    $item = Invoke-Graph $Connection 'find a folder' GET "$drive/root:/$path" -AllowNotFound
                    if (-not $item) { throw }
                }
            }
            $Destination.Folders[$path] = $item.id
        }
        $parent = $Destination.Folders[$path]
    }
    $parent
}

function Assert-ArchivedBytes([object]$Destination, [string]$DriveItemId, [string]$Sha256, [string]$WorkDirectory, [object]$Connection) {
    $file = Join-Path $WorkDirectory "verify-$([guid]::NewGuid().ToString('N'))"
    try {
        Invoke-WithRetry {
            Save-Immich2SPGraphDriveItemContent $script:Graph $Destination.DriveId $DriveItemId (Get-GraphHeaders $Connection) $file
        }
        Assert-Immich2SPFileSha256 $file $Sha256 $script:AlteredFile
    }
    finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}

function Sync-Asset {
    # $FetchOriginal is called with a path and must place the original there.
    param([object]$Plan, [object]$Facts, [object]$Settings, [scriptblock]$FetchOriginal, [string]$WorkDirectory, [object]$Connection)
    if ($Plan.State -cnotin 'New', 'Changed', 'Incomplete') { throw "Nothing to do for state $($Plan.State)." }
    $asset = $Plan.Asset
    if ($Facts.sha256 -notmatch '^[0-9a-f]{64}$') { throw 'The original could not be hashed.' }
    if ($Plan.Photo -and $Plan.Photo.Sha256 -and $Plan.Photo.Sha256 -cne $Facts.sha256) {
        throw 'CONFLICT: the original in Immich differs from the archived file.'
    }

    $exif = @($Facts.exif | ConvertFrom-Json)[0]
    $date = Get-DateTaken $Facts.localClock $exif
    $utc = ConvertTo-SiteUtc $date.Clock $Connection

    # Build everything that could fail before changing SharePoint.
    $content = Get-PackedMetadata ([ordered]@{
        ImmichAssetJson = $Facts.asset
        ImmichExifJson = $Facts.exifRow
        ImmichCustomMetadataJson = $Facts.custom
        EmbeddedExifToolJson = $Facts.exif
        VideoAudioMetadataJson = if ($asset.type -ceq 'VIDEO') { '{"sameAs":"EmbeddedExifToolJson"}' } else { '{"assetType":"IMAGE","streams":[]}' }
        AlbumMembershipJson = ConvertTo-Json @($asset.albums) -Compress
        ExporterDiagnosticsJson = ConvertTo-Json -Compress ([ordered]@{
            sourceAssetId = $asset.id; originalSha256 = $Facts.sha256; originalBytes = $Facts.bytes
            cameraClock = $date.Clock.ToString('yyyy-MM-dd HH:mm:ss'); timedTagsOmitted = [bool]$Facts.timedTagsOmitted
        })
    })

    # 1. The file. An archived file keeps its place even if its date changes later.
    $destination = Get-Destination $Plan.Library $Connection
    $drive = "drives/$($destination.DriveId)"
    $lists = "sites/$($destination.SiteId)/lists/$($destination.ListId)"
    $verified = $Plan.State -ceq 'Changed'
    if ($Plan.Photo) {
        $file = Invoke-Graph $Connection 'find the archived file' GET "$lists/items/$($Plan.Photo.ItemId)/driveItem"
    }
    else {
        $path = Get-ArchivePath $asset $date.Clock
        $file = Invoke-Graph $Connection 'check the destination' GET "$drive/root:/$path" -AllowNotFound
        if (-not $file) {
            $source = Join-Path $WorkDirectory "original-$([guid]::NewGuid().ToString('N'))"
            try {
                & $FetchOriginal $source
                Assert-Immich2SPFileSha256 $source $Facts.sha256 'The original changed while it was being read.'
                $folder = Get-FolderId $destination ($path.Substring(0, 7)) $Connection
                # SharePoint requires no request body here; an existing name makes it fail.
                $session = Invoke-Graph $Connection 'start the upload' POST "$drive/items/${folder}:/$($path.Substring(8)):/createUploadSession"
                $file = Send-FileInChunks $session.uploadUrl $source
            }
            finally { Remove-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue }
        }
    }
    if ($Plan.Photo -and -not $verified) {
        try { Assert-ArchivedBytes $destination $file.id $Facts.sha256 $WorkDirectory $Connection }
        catch {
            if ($_.Exception.Message -notlike "*$script:AlteredFile*") { throw }
            # SharePoint altered this copy before it was ever confirmed. Put the original
            # back as a new version of the same file.
            $source = Join-Path $WorkDirectory "original-$([guid]::NewGuid().ToString('N'))"
            try {
                & $FetchOriginal $source
                Assert-Immich2SPFileSha256 $source $Facts.sha256 'The original changed while it was being read.'
                $session = Invoke-Graph $Connection 'start the replacement' POST "$drive/items/$($file.id)/createUploadSession"
                $file = Send-FileInChunks $session.uploadUrl $source
            }
            finally { Remove-Item -LiteralPath $source -Force -ErrorAction SilentlyContinue }
        }
    }

    $identity = Invoke-Graph $Connection 'read the file identity' GET "$drive/items/$($file.id)?`$select=id,webUrl,sharepointIds"
    $document = [pscustomobject]@{
        ItemId = [int]$identity.sharepointIds.listItemId; UniqueId = [string]$identity.sharepointIds.listItemUniqueId; Url = [string]$identity.webUrl
    }
    if ($document.ItemId -lt 1 -or -not $document.UniqueId) { throw 'SharePoint did not identify the archived file.' }

    # 2. The columns beside the file.
    $columns = Get-FilterValues $asset ($Facts.exifRow | ConvertFrom-Json)
    $columns += @{
        ImmichAssetId = $asset.id; OriginalSha256 = $Facts.sha256; DateTaken = $utc.ToString('o')
        PhotoYear = $date.Clock.Year; PhotoMonth = $date.Clock.Month
    }
    Set-ListItemColumns $Plan.Library $document.ItemId $columns $Connection
    $stored = (Get-PnPListItem -List $Plan.Library -Id $document.ItemId -Connection $Connection -ErrorAction Stop).FieldValues
    if ([string]$stored['ImmichAssetId'] -cne $asset.id -or [string]$stored['OriginalSha256'] -cne $Facts.sha256 -or
        [int]$stored['PhotoYear'] -ne $date.Clock.Year -or [int]$stored['PhotoMonth'] -ne $date.Clock.Month -or
        [string]$stored['PhotoKind'] -cne $columns.PhotoKind -or (@($stored['PhotoPeople'] | Where-Object { $_ } | Sort-Object) -join '|') -cne (@($columns.PhotoPeople) -join '|')) {
        throw 'The columns beside the file were not stored correctly.'
    }
    Assert-StoredDate $stored['DateTaken'] $utc

    # SharePoint can write column values into the file itself, so check it afterwards.
    if ($verified) {
        $size = [long](Invoke-Graph $Connection 'read the file size' GET "$drive/items/$($file.id)?`$select=id,size").size
        if ($size -ne [long]$Facts.bytes) { throw $script:AlteredFile }
    }
    else { Assert-ArchivedBytes $destination $file.id $Facts.sha256 $WorkDirectory $Connection }

    # 3. The metadata. It counts as verified only after it has been read back.
    $list = $Settings.sharepoint.metadataList
    $values = Get-MetadataValues $Plan $Facts $exif $date $utc $document $content.Packed
    $values.ArchiveStatus = 'pending'
    if ($Plan.Metadata) {
        $itemId = $Plan.Metadata.ItemId
        Set-ListItemColumns $list $itemId $values $Connection
    }
    else {
        $null = Add-PnPListItem -List $list -Values $values -Connection $Connection -ErrorAction Stop
        # Look the item up again: PnP does not always return its ID. The column is indexed and unique.
        $query = "<View Scope='RecursiveAll'><Query><Where><Eq><FieldRef Name='ImmichAssetId'/><Value Type='Text'>$($asset.id)</Value></Eq></Where></Query></View>"
        $created = @(Get-PnPListItem -List $list -Query $query -Connection $Connection -ErrorAction Stop)
        if ($created.Count -ne 1) { throw 'The new metadata item could not be found.' }
        $itemId = [int]$created[0].FieldValues['ID']
    }
    $item = Get-PnPListItem -List $list -Id $itemId -Connection $Connection -ErrorAction Stop
    Assert-StoredMetadata $item $values $content.Payloads $utc
    Set-ListItemColumns $list $itemId @{
        ArchiveStatus = 'verified'; ExtractorVersion = $asset.fingerprint; LastVerifiedAt = [datetime]::UtcNow.ToString('o')
    } $Connection
}
