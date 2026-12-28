#Requires -Version 7.4
# End-to-end test of the sync against an in-memory SharePoint and a fake Immich
# host. Everything is invented and nothing leaves this machine.
#   pwsh tests/Sync.Tests.ps1
$ErrorActionPreference = 'Stop'
$repository = Split-Path $PSScriptRoot
$sync = Join-Path $repository 'sync/Invoke-Immich2SPSync.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) "i2sp-test-$([guid]::NewGuid().ToString('N'))"
$script:passed = 0

function Assert-Equal($Expected, $Actual, [string]$Message) {
    if ("$Expected" -cne "$Actual") { throw "FAILED: $Message. Expected '$Expected', got '$Actual'." }
    $script:passed++
}
function Assert-True($Value, [string]$Message) { Assert-Equal $true ([bool]$Value) $Message }

# --- Fake SharePoint -----------------------------------------------------
$global:Sp = @{ Lists = @{}; Folders = @{}; Sessions = @{}; NextId = 1; Uploads = 0; Downloads = 0; Writes = 0; Chunks = @(); FailChunk = 0; Fail = $null; Busy = 0; Rewrites = $false; Hang = 0; HangDownload = 0; ParserDisabled = @{}; Columns = @{}; Views = @{} }
function global:Reset-Counters { $Sp.Uploads = 0; $Sp.Downloads = 0; $Sp.Writes = 0; $Sp.Chunks = @() }
foreach ($name in 'Lib A', 'Lib B', 'Photo Metadata List') { $Sp.Lists[$name] = [Collections.Generic.List[object]]::new() }
function global:Copy-Fields($Fields) { $copy = [Collections.Generic.Dictionary[string, object]]::new(); foreach ($k in $Fields.Keys) { $copy[$k] = $Fields[$k] }; $copy }
function global:Get-PnPAccessToken { 'synthetic-token' }
foreach ($name in 'Lib A', 'Lib B') { $Sp.Columns[$name] = @{ ImmichAssetId = 'Text' }; $Sp.Views[$name] = [ordered]@{} }
function global:Get-PnPField { [CmdletBinding()]param($List, $Connection) $Sp.Columns[$List].GetEnumerator() | ForEach-Object { [pscustomobject]@{ InternalName = $_.Key; TypeAsString = $_.Value } } }
function global:Add-PnPFieldFromXml { [CmdletBinding()]param($List, $FieldXml, $Connection) $field = ([xml]$FieldXml).Field; $Sp.Columns[$List][$field.Name] = $field.Type; $Sp.Writes++ }
function global:Get-PnPView { [CmdletBinding()]param($List, $Connection) $Sp.Views[$List].Keys | ForEach-Object { [pscustomobject]@{ Title = $_ } } }
function global:Add-PnPView { [CmdletBinding()]param($List, $Title, $Fields, $Query, $RowLimit, [switch]$Paged, $Connection) if ($Sp.Views[$List].Contains($Title)) { throw 'view exists' }; $null = [xml]"<Query>$Query</Query>"; $Sp.Views[$List][$Title] = @{}; $Sp.Writes++ }
function global:Set-PnPView { [CmdletBinding()]param($List, $Identity, $Fields, $Values, $Connection) $Sp.Views[$List][$Identity] = $Values; $Sp.Writes++ }
function global:Get-PnPList { [CmdletBinding()]param($Identity, $Includes, $Connection) [pscustomobject]@{ Id = $Identity; ParserDisabled = [bool]$Sp.ParserDisabled[$Identity] } }
function global:Set-PnPList { [CmdletBinding()]param($Identity, $ParserDisabled, $Connection) $Sp.ParserDisabled[$Identity] = $ParserDisabled; $Sp.Writes++ }
function global:Get-PnPListItem {
    [CmdletBinding()]param($List, $PageSize, $Fields, $Id, $Query, $Connection)
    foreach ($item in @($Sp.Lists[$List])) {
        if ($Id -and $item.Fields['ID'] -ne $Id) { continue }
        if ($Query -and -not $Query.Contains("'Text'>$($item.Fields['ImmichAssetId'])<")) { continue }
        [pscustomobject]@{ FieldValues = Copy-Fields $item.Fields }
    }
}
function global:Set-Fields($Item, $Values) {
    foreach ($k in $Values.Keys) {
        $value = $Values[$k]
        if ($k -in 'DateTaken', 'DateTimeOriginal') { $value = [datetime]::Parse($value).ToUniversalTime() }
        if ($k -eq 'PhotosLibraryUrl') { $url, $text = $value -split ', ', 2; $value = [pscustomobject]@{ Url = $url; Description = $text ?? $url } }
        $Item.Fields[$k] = $value
    }
}
function global:Set-PnPListItem {
    [CmdletBinding()]param($List, $Identity, $Values, $UpdateType, $Connection)
    if ($UpdateType -ne 'SystemUpdate') { throw 'Update would add a version.' }
    $Sp.Writes++
    if ($Sp.Busy -gt 0) { $Sp.Busy--; throw ($Sp.Busy % 2 ? 'Version conflict.' : 'The file x has been modified by y on z.') }
    if (($Sp.Fail -ceq 'confirm' -and $Values['ArchiveStatus'] -ceq 'verified') -or ($Sp.Fail -ceq 'stamp' -and $Values.Contains('PhotoYear'))) { $Sp.Fail = $null; throw 'synthetic interruption' }
    $item = $Sp.Lists[$List] | Where-Object { $_.Fields['ID'] -eq $Identity }
    Set-Fields $item $Values
    # Like SharePoint, copy the title into a JPEG. Rewrites stands for any other column doing so.
    if ($item['Path'] -like '*.jpg' -and ($Values.Contains('Title') -or $Sp.Rewrites)) {
        $item.Bytes = [byte[]]($item.Bytes + 0); $item.Fields.File_x0020_Size = "$($item.Bytes.Length)"
    }
}
function global:Add-PnPListItem {
    [CmdletBinding()]param($List, $Values, $Connection)
    $Sp.Writes++
    if ($Sp.Lists[$List] | Where-Object { $_.Fields['ImmichAssetId'] -ceq $Values.ImmichAssetId }) { throw 'unique column violated' }
    $item = @{ Fields = @{ ID = $Sp.NextId++ } }
    Set-Fields $item $Values
    $Sp.Lists[$List].Add($item)
}
function global:Invoke-PnPSPRestMethod {
    param($Method, $Url, $Connection)
    $clock = [uri]::UnescapeDataString(($Url -split '@date=')[1]).Trim("'")
    [pscustomobject]@{ value = "${clock}Z" }
}
function global:New-HttpFailure([int]$Status) {
    $e = [Exception]::new("HTTP $Status"); $e | Add-Member Response ([pscustomobject]@{ StatusCode = $Status }); $e
}
function global:Find-File([string]$Library, [scriptblock]$Match) { $Sp.Lists[$Library] | Where-Object $Match }
function global:Invoke-RestMethod {
    [CmdletBinding()]param($Method, $Uri, $Headers, $Body, $ContentType, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds)
    if (-not $ConnectionTimeoutSeconds -or -not $OperationTimeoutSeconds) { throw 'A request without a time limit can hang.' }
    if ($Sp.Hang -gt 0) { $Sp.Hang--; throw [Threading.Tasks.TaskCanceledException]::new('timed out', [TimeoutException]::new()) }
    if ($Uri -like 'https://upload.invalid/*') {
        $session = $Sp.Sessions[$Uri]
        if ($Headers -and $Headers.Contains('Authorization')) { throw 'token sent to upload URL' }
        if ($Method -eq 'Get') { return [pscustomobject]@{ nextExpectedRanges = @("$($session.Data.Length)-") } }
        if ($Body.Length -ge 60MB) { throw (New-HttpFailure 413) }
        if ($Sp.FailChunk -gt 0) { $Sp.FailChunk--; throw (New-HttpFailure 503) }
        $null = $Headers['Content-Range'] -match 'bytes (\d+)-(\d+)/(\d+)'
        if ([long]$Matches[1] -ne $session.Data.Length) { throw (New-HttpFailure 416) }
        $session.Data.Write($Body, 0, $Body.Length); $Sp.Chunks += $Body.Length
        if ($session.Data.Length -lt [long]$Matches[3]) { return [pscustomobject]@{ nextExpectedRanges = @() } }
        $Sp.Uploads++
        $bytes = $session.Data.ToArray()
        if ($session.Existing) { $session.Existing.Bytes = $bytes; $session.Existing.Fields.File_x0020_Size = "$($bytes.Length)"; return [pscustomobject]@{ id = "$($session.Existing.Fields.ID)" } }
        $id = $Sp.NextId++
        $Sp.Lists[$session.Library].Add(@{ Path = $session.Path; Bytes = $bytes; Fields = @{ ID = $id; File_x0020_Size = "$($bytes.Length)" } })
        return [pscustomobject]@{ id = "$id" }
    }
    $path = [uri]::UnescapeDataString($Uri.Substring('https://graph.microsoft.com/v1.0/'.Length))
    switch -Regex -CaseSensitive ($path) {
        '^sites/[^/]+:/sites/test$' { return [pscustomobject]@{ id = 'site' } }
        '^sites/site/lists/([^/]+)/drive$' { return [pscustomobject]@{ id = $Matches[1] } }
        '^sites/site/lists/[^/]+/items/(\d+)/driveItem$' { return [pscustomobject]@{ id = $Matches[1] } }
        '^drives/[^/]+/root$' { return [pscustomobject]@{ id = 'root' } }
        '^drives/([^/]+)/root:/(.+)$' {
            $library, $target = $Matches[1], $Matches[2]
            $file = Find-File $library { $_.Path -ceq $target }
            if ($file) { return [pscustomobject]@{ id = "$($file.Fields.ID)" } }
            if ($Sp.Folders["$library/$target"]) { return [pscustomobject]@{ id = "F:$target" } }
            throw (New-HttpFailure 404)
        }
        '^drives/([^/]+)/items/([^/]+)/children$' {
            $library = $Matches[1]; $parent = if ($Matches[2] -eq 'root') { '' } else { $Matches[2].Substring(2) + '/' }
            $folder = $parent + ($Body | ConvertFrom-Json).name
            $Sp.Folders["$library/$folder"] = $true; return [pscustomobject]@{ id = "F:$folder" }
        }
        '^drives/([^/]+)/items/(\d+)/createUploadSession$' {
            $library, $id = $Matches[1], $Matches[2]
            $url = "https://upload.invalid/$($Sp.NextId++)"
            $Sp.Sessions[$url] = @{ Library = $library; Existing = Find-File $library { $_.Fields.ID -eq $id }; Data = [IO.MemoryStream]::new() }
            return [pscustomobject]@{ uploadUrl = $url }
        }
        '^drives/([^/]+)/items/F:(.+):/(.+):/createUploadSession$' {
            if ($null -ne $Body) { throw 'body not allowed' }
            $url = "https://upload.invalid/$($Sp.NextId++)"
            $Sp.Sessions[$url] = @{ Existing = $null; Library = $Matches[1]; Path = "$($Matches[2])/$($Matches[3])"; Data = [IO.MemoryStream]::new() }
            return [pscustomobject]@{ uploadUrl = $url }
        }
        '^drives/([^/]+)/items/(\d+)\?' {
            $library, $id = $Matches[1], $Matches[2]
            $file = Find-File $library { $_.Fields.ID -eq $id }
            return [pscustomobject]@{ size = $file.Bytes.Length; webUrl = "https://sp.invalid/sites/test/$([uri]::EscapeDataString($library))/$($file.Path)"; sharepointIds = [pscustomobject]@{ listItemId = $id; listItemUniqueId = "unique-$id" } }
        }
    }
    throw "Unexpected request: $Method $path"
}
function global:Invoke-WebRequest {
    [CmdletBinding()]param($Method, $Uri, $Headers, $OutFile, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds)
    if (-not $ConnectionTimeoutSeconds -or -not $OperationTimeoutSeconds) { throw 'A request without a time limit can hang.' }
    if ($Sp.HangDownload -gt 0) { $Sp.HangDownload--; throw [AggregateException]::new([TimeoutException]::new()) }
    if ($Uri -match '/drives/([^/]+)/items/(\d+)/content$') {
        $library, $id = [uri]::UnescapeDataString($Matches[1]), [int]$Matches[2]
        $Sp.Downloads++
        [IO.File]::WriteAllBytes($OutFile, (Find-File $library { $_.Fields.ID -eq $id }).Bytes); return
    }
    throw "Unexpected request: $Uri"
}

# --- Fake Immich host: `ssh host command` runs the command here ------------
$bin = New-Item -ItemType Directory -Path (Join-Path $root 'bin') -Force
$disk = New-Item -ItemType Directory -Path (Join-Path $root 'disk') -Force
$exiftool = Join-Path $bin 'exiftool'
Set-Content (Join-Path $bin 'ssh') "#!/bin/sh`nshift`nexec sh -c `"`$1`"`n"
Set-Content (Join-Path $bin 'docker') @"
#!/bin/sh
shift; [ "`$1" = -i ] && shift
container="`$1"; shift
if [ "`$container" = db ]; then
  query=`$(cat)
  case "`$query" in *information_schema*) echo asset_face.personId;; *localClock*) cat '$root/details';; *) cat '$root/database';; esac; exit
fi
case "`$*" in *exiftool-vendored*) echo '$exiftool'; exit;; esac
exec "`$@"
"@
Set-Content $exiftool "#!/bin/sh`ntimed=no; for a in `"`$@`"; do [ `"`$a`" = -ee ] && timed=yes; done`nif [ `$timed = yes ] && [ -f '$root/huge' ]; then cat '$root/huge'; else echo '[{`"ExifIFD:DateTimeOriginal`":`"2030:05:01 23:30:00`"}]'; fi`n"
& chmod +x (Join-Path $bin 'ssh') (Join-Path $bin 'docker') $exiftool
$env:PATH = "$bin$([IO.Path]::PathSeparator)$env:PATH"

$global:Immich = [ordered]@{}
function Add-Asset([int]$Number, [string]$Owner, [string]$Name, [long]$Size = 1000, [string]$Visibility = 'timeline') {
    $id = '00000000-0000-4000-8000-{0:d12}' -f $Number
    $path = Join-Path $disk $Name
    $bytes = [byte[]]::new($Size); [Random]::new($Number).NextBytes($bytes)
    [IO.File]::WriteAllBytes($path, $bytes)
    $global:Immich[$id] = [ordered]@{
        id = $id; ownerId = "owner-$Owner"; owner = $Owner; type = if ($Name -like '*.mp4') { 'VIDEO' } else { 'IMAGE' }; visibility = $Visibility; month = '2030-05'
        fileName = $Name; path = $path; sha1 = [Convert]::ToBase64String([Security.Cryptography.SHA1]::HashData($bytes)); bytes = $Size
        updatedAt = '2030-05-02T00:00:00Z'; exifUpdatedAt = '2030-05-02T00:00:00Z'; favorite = $false; livePhotoVideoId = $null; albums = @(); people = @()
    }
    $id
}
function Invoke-Sync([hashtable]$Options = @{}) {
    $global:Immich.Values | ForEach-Object { ConvertTo-Json $_ -Compress -Depth 5 } | Set-Content (Join-Path $root 'database')
    $global:Immich.Values | ForEach-Object {
        ConvertTo-Json -Compress -Depth 5 @{
            id = $_.id; localClock = '2030-05-01T23:30:00'; custom = @()
            asset = @{ id = $_.id; isFavorite = $_.favorite; width = 40; localDateTime = '2030-05-01T23:30:00+00:00' }
            exif = @{ make = 'Synthetic'; city = 'Nowhere'; latitude = 1.5; longitude = $null; description = 'é "quoted"'; exifImageHeight = 30 }
        }
    } | Set-Content (Join-Path $root 'details')
    Reset-Counters
    $lines = [Collections.Generic.List[string]]::new()
    try {
        & $sync -Connection ([pscustomobject]@{ Url = 'https://sp.invalid/sites/test' }) -SettingsPath (Join-Path $root 'settings.json') @Options *>&1 |
            ForEach-Object { $lines.Add("$_") }
    }
    catch { $lines.Add("THREW: $($_.Exception.Message)") }
    $lines -join "`n"
}
function Get-Stored([string]$Id) { ($Sp.Lists['Photo Metadata List'] | Where-Object { $_.Fields.ImmichAssetId -ceq $Id }).Fields }

try {
    ConvertTo-Json -Depth 5 @{
        immich = @{ sshTarget = 'host'; serverContainer = 'server'; databaseContainer = 'db' }
        sharepoint = @{ metadataList = 'Photo Metadata List' }; workDirectory = Join-Path $root 'work'
        owners = @(@{ name = 'Ann'; library = 'Lib A' }, @{ name = 'Bob'; library = 'Lib B' })
    } | Set-Content (Join-Path $root 'settings.json')

    $plain = Add-Asset 1 Ann 'plain.jpg'
    $odd = Add-Asset 2 Ann "IMG+1 (é) 'a' `$(x) & b.JPG"
    $video = Add-Asset 3 Bob 'big.mp4' 45MB
    $locked = Add-Asset 4 Bob 'locked.jpg' 1000 'locked'
    $stranger = Add-Asset 5 Eve 'other.jpg'

    $output = Invoke-Sync
    Assert-True ($output.Contains('To upload: 3 files')) "Dry run counts new files: $output"
    $file = Join-Path $root 'settings.json'
    $remote = Get-Content $file -Raw
    $local = $remote | ConvertFrom-Json; $local.immich.PSObject.Properties.Remove('sshTarget'); $local | ConvertTo-Json -Depth 5 | Set-Content $file
    Rename-Item (Join-Path $bin 'ssh') 'no-ssh'
    $output = Invoke-Sync
    Assert-True ($output.Contains('To upload: 3 files')) "Immich on the same computer needs no SSH: $output"
    Rename-Item (Join-Path $bin 'no-ssh') 'ssh'
    Set-Content $file $remote
    Assert-Equal '0,0' "$($Sp.Uploads),$($Sp.Writes)" 'Dry run writes nothing'
    Assert-True ($output -match "1 assets in Immich's locked folder are NOT") 'Locked assets are reported'
    Assert-True ($output -match "1 assets are NOT backed up: their owner 'Eve'") 'Unlisted owners are reported'

    $output = Invoke-Sync @{ Apply = $true; Limit = 1 }
    Assert-True ($output -match 'no filter columns yet') "A library without filter columns is refused: $output"
    $filters = Join-Path $repository 'sync/Add-PhotoFilters.ps1'
    $connection = [pscustomobject]@{ Url = 'https://sp.invalid/sites/test' }
    Reset-Counters
    & $filters -Connection $connection -SettingsPath (Join-Path $root 'settings.json') 6>$null
    Assert-Equal 0 $Sp.Writes 'Adding filters is a dry run by default'
    foreach ($time in 1, 2) { & $filters -Connection $connection -SettingsPath (Join-Path $root 'settings.json') -Apply 6>$null }
    Assert-Equal 'True,True' "$($Sp.ParserDisabled['Lib A']),$($Sp.ParserDisabled['Lib B'])" 'SharePoint is told not to rewrite files'
    Assert-Equal 'All photos,2030,Favorites,Videos' ($Sp.Views['Lib A'].Keys -join ',') 'The views are added once'
    Assert-Equal 'True,TILES' "$($Sp.Views['Lib A']['All photos'].DefaultView),$($Sp.Views['Lib A']['2030'].ViewType2)" 'Views show thumbnails'

    $output = Invoke-Sync @{ Apply = $true; Limit = 1 }
    Assert-Equal 1 $Sp.Uploads "Limit is respected: $output"

    $output = Invoke-Sync @{ Apply = $true }
    Assert-True ($output -match '2 succeeded, 0 failed') "First full run: $output"
    Assert-Equal '20971520,20971520,5242880' (($Sp.Chunks | Where-Object { $_ -gt 1000 }) -join ',') 'Large files go in pieces'
    Assert-Equal "2030/05/$odd.jpg" (Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $odd }).Path 'Odd names are archived by ID'
    Assert-Equal $global:Immich[$odd].fileName (Get-Stored $odd).OriginalFileName 'The original name is kept'
    $link = (Get-Stored $odd).PhotosLibraryUrl
    Assert-Equal 'View' $link.Description 'The link to the photo reads View'
    Assert-True ($link.Url -cmatch '^https://sp\.invalid/sites/test/Lib%20A/Forms/AllItems\.aspx\?id=%2Fsites%2Ftest%2FLib%20A%2F(\d{4}%2F\d\d)%2F[^&]+&parent=%2Fsites%2Ftest%2FLib%20A%2F\1$') "The link opens the viewer: $($link.Url)"
    Assert-Equal 'Nowhere,40,30,é "quoted"' ((Get-Stored $plain)['GeoCity', 'Width', 'Height', 'ImmichDescription'] -join ',') 'Details are stored'
    Assert-Equal '23:30' (Get-Stored $plain).DateTimeOriginal.ToString('HH:mm') 'The capture time keeps its clock reading'
    Assert-True ($null -eq (Get-Stored $locked) -and $null -eq (Get-Stored $stranger)) 'Locked and unlisted assets are not archived'

    $output = Invoke-Sync @{ Apply = $true }
    Assert-Equal '0,0,0' "$($Sp.Uploads),$($Sp.Downloads),$($Sp.Writes)" "A second run does nothing: $output"

    $global:Immich[$plain].favorite = $true
    $global:Immich[$odd].albums = @(@{ albumId = 'x'; albumName = 'Holiday' })
    $global:Immich[$odd].people = @('Zoe', 'Adam, Jr')
    $output = Invoke-Sync @{ Apply = $true }
    Assert-True ($output -match '2 succeeded, 0 failed') "Changed details are refreshed: $output"
    Assert-Equal '0,0' "$($Sp.Uploads),$($Sp.Downloads)" 'Changed details move no files'
    Assert-Equal 'Holiday' (Get-Stored $odd).AlbumNames 'The album is stored'
    Assert-True ((Get-Stored $plain).ImmichAssetJson.Contains('"isFavorite":true')) 'The favourite is stored'

    $shown = (Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $odd }).Fields
    Assert-Equal 'Adam, Jr|Zoe / Holiday / Nowhere / Photo / False' "$($shown.PhotoPeople -join '|') / $($shown.PhotoAlbums) / $($shown.PhotoCity) / $($shown.PhotoKind) / $($shown.PhotoFavorite)" 'Filter columns are filled in'
    Assert-Equal $true (Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $plain }).Fields.PhotoFavorite 'The favourite can be filtered'

    # Interrupted right after the upload, or before the metadata is confirmed.
    foreach ($moment in 'stamp', 'confirm') {
        $late = Add-Asset ($moment.Length + 1) Ann "late-$moment.jpg"
        $Sp.Fail = $moment
        $output = Invoke-Sync @{ Apply = $true }
        Assert-True ($output -match '1 assets failed') "The interruption is reported ($moment): $output"
        $output = Invoke-Sync @{ Apply = $true }
        Assert-Equal 0 $Sp.Uploads "An interrupted asset is not uploaded twice ($moment)"
        Assert-Equal 'verified' (Get-Stored $late).ArchiveStatus "An interrupted asset is completed ($moment): $output"
    }

    # SharePoint rewriting a file while its columns are filled in must not pass as success.
    $Sp.Rewrites = $true
    $rewritten = Add-Asset 20 Ann 'rewritten.jpg'
    $global:Immich[$odd].favorite = $true
    $output = Invoke-Sync @{ Apply = $true; AssetId = $rewritten, $odd }
    Assert-True ($output -match '0 succeeded, 2 failed') "A rewritten file is reported: $output"
    $Sp.Rewrites = $false
    $output = Invoke-Sync @{ Apply = $true; AssetId = $rewritten }
    Assert-Equal "1,$($global:Immich[$rewritten].bytes)" "$($Sp.Uploads),$((Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $rewritten }).Bytes.Length)" "The original is put back in the same place: $output"
    Assert-True ($output -match '1 succeeded, 0 failed') "Only the chosen asset is handled: $output"
    $output = Invoke-Sync @{ Apply = $true }
    Assert-True ($output -match '1 succeeded, 0 failed') "The other one is restored: $output"

    # Many altered files in a row must not end the run.
    $Sp.Rewrites = $true
    $several = foreach ($n in 30..32) { Add-Asset $n Ann "altered-$n.jpg" }
    $output = Invoke-Sync @{ Apply = $true; AssetId = $several; StopAfterFailures = 2 }
    Assert-True ($output -match '0 succeeded, 3 failed') "Altered files do not stop the run: $output"
    $Sp.Rewrites = $false
    foreach ($id in $several) { $null = $Sp.Lists['Lib A'].Remove((Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $id })); $null = $global:Immich.Remove($id) }

    # Requests that time out because the network dropped are repeated.
    $dropped = Add-Asset 40 Ann 'dropped.jpg'
    $Sp.Hang = 2; $Sp.HangDownload = 2
    $output = Invoke-Sync @{ Apply = $true; AssetId = $dropped }
    Assert-True ($output -match '1 succeeded, 0 failed' -and $Sp.Hang + $Sp.HangDownload -eq 0) "Timeouts are retried: $output"
    $null = $Sp.Lists['Lib A'].Remove((Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $dropped })); $null = $global:Immich.Remove($dropped)

    # An original that is missing in Immich is reported, but does not cause retries.
    $missing = Add-Asset 41 Ann 'missing.jpg'; Remove-Item $global:Immich[$missing].path
    $output = Invoke-Sync @{ Apply = $true; AssetId = $missing }
    Assert-True ($output -match '0 succeeded, 0 failed' -and $output -match '1 files are NOT backed up' -and $output -notmatch 'THREW') "A missing original is reported: $output"
    $output = Invoke-Sync @{ Apply = $true; AssetId = $missing; StopAfterFailures = 1 }
    Assert-True ($output -match 'THREW: Stopped') "Many unreadable originals in a row stop the run: $output"
    $null = $global:Immich.Remove($missing)

    # Originals without content are set aside. Damaged ones that hold data stay.
    $settingsFile = Join-Path $root 'settings.json'
    $config = Get-Content $settingsFile -Raw | ConvertFrom-Json
    $config.immich | Add-Member libraryPath "$disk"; $config | ConvertTo-Json -Depth 5 | Set-Content $settingsFile
    $empty = Add-Asset 42 Ann 'empty.jpg' 0; $zeros = Add-Asset 43 Ann "ze'ro s.png" 5000; $broken = Add-Asset 44 Ann 'broken.jpg'; $fresh = Add-Asset 45 Ann 'fresh.jpg' 0
    [IO.File]::WriteAllBytes($global:Immich[$zeros].path, [byte[]]::new(5000))
    foreach ($id in $empty, $zeros, $broken) { (Get-Item $global:Immich[$id].path).LastWriteTime = [datetime]::Now.AddDays(-3) }
    $good = Get-Content $exiftool -Raw
    Set-Content $exiftool "#!/bin/sh`nexit 1`n"
    $output = Invoke-Sync @{ AssetId = $empty, $zeros }
    Assert-True (Test-Path $global:Immich[$zeros].path) 'A dry run moves nothing'
    $output = Invoke-Sync @{ Apply = $true; AssetId = $empty, $zeros, $broken, $fresh }
    $aside = @(Get-ChildItem (Join-Path $disk 'immichDamaged') | ForEach-Object Name | Sort-Object) -join ','
    Assert-Equal "${empty}_empty.jpg,${zeros}_ze'ro s.png" $aside "Only old originals without content are moved: $output"
    Assert-True ((Test-Path $global:Immich[$broken].path) -and (Test-Path $global:Immich[$fresh].path)) 'Others stay where they are'
    $output = Invoke-Sync @{ Apply = $true; AssetId = $empty }
    Assert-True ($output -match 'set aside') "A moved original is recognised: $output"
    Set-Content $exiftool $good
    foreach ($id in $empty, $zeros, $broken, $fresh) { $null = $global:Immich.Remove($id) }

    # A file deleted from SharePoint is put back.
    $gone = Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $late }
    $null = $Sp.Lists['Lib A'].Remove($gone)
    $output = Invoke-Sync @{ Apply = $true }
    Assert-Equal 1 $Sp.Uploads "A missing file is restored: $output"

    # One conflict must not hold up the others, nor be overwritten.
    $archived = (Get-Stored $plain).OriginalSha256
    [IO.File]::WriteAllBytes($global:Immich[$plain].path, [byte[]](1, 2, 3)); $global:Immich[$plain].sha1 = 'changed'
    $next = Add-Asset 9 Bob 'next.jpg'
    $output = Invoke-Sync @{ Apply = $true }
    Assert-True ($output -match 'conflict: the original in Immich has changed' -and $output -match '1 succeeded, 0 failed, 1 conflicts') "Conflicts are isolated: $output"
    Assert-Equal $archived (Get-Stored $plain).OriginalSha256 'A conflict is left alone'
    $null = $global:Immich.Remove($plain)

    # A photo removed from Immich stays archived.
    $output = Invoke-Sync @{ Apply = $true }
    Assert-True (Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $plain }) 'Archived files are never deleted'

    # Metadata too large for SharePoint does not keep a video out.
    $noise = [byte[]]::new(400000); [Random]::new(1).NextBytes($noise)
    Set-Content (Join-Path $root 'huge') "[{`"QuickTime:Track`":`"$([Convert]::ToBase64String($noise))`"}]"
    $big = Add-Asset 10 Bob 'gps.mp4'
    $output = Invoke-Sync @{ Apply = $true }
    Assert-True ($output -match '1 succeeded, 0 failed') "Oversized metadata: $output"
    Assert-True ((Get-Stored $big).ExporterDiagnosticsJson.Contains('"timedTagsOmitted":true')) 'Omitted tags are recorded'
    Remove-Item (Join-Path $root 'huge')

    $output = Invoke-Sync @{ Audit = $true }
    Assert-True ($output -match '7 succeeded, 0 failed') "Audit passes: $output"
    Assert-Equal 0 $Sp.Writes 'Audit writes nothing'
    (Find-File 'Lib B' { $_.Fields.ImmichAssetId -ceq $next }).Bytes[0] = (Find-File 'Lib B' { $_.Fields.ImmichAssetId -ceq $next }).Bytes[0] -bxor 1
    $output = Invoke-Sync @{ Audit = $true }
    Assert-True ($output -match 'THREW: 1 assets failed') "Audit finds a damaged file: $output"

    . (Join-Path $repository 'sync/Sync.ps1')
    $long = "https://sp.invalid/$('x' * 120)/2030/05/a.jpg"
    Assert-Equal $long (Get-ViewerUrl $long) 'A viewer link that is too long becomes a plain link'

    # The progress screen adds up the parts.
    foreach ($n in 1, 2) { @{ State = 'finished'; Updated = [datetime]::UtcNow.ToString('o'); Total = 1000; Done = 1000 - $n; Failed = $n; Unreadable = 1; Conflicts = 0; SecondsLeft = 0 } | ConvertTo-Json | Set-Content (Join-Path $root "work/progress-$n-of-2.json") }
    $screen = & (Join-Path $repository 'sync/Show-Backup.ps1') -Parts 2 -SettingsPath (Join-Path $root 'settings.json') -Once 6>&1 | Out-String
    Assert-True ($screen -match 'TOTAL  1,997 of 2,000 done \(99\.\d%\)   3 to go   3 failed' -and $screen -match 'some photos failed' -and $screen -match '2 NOT backed up') "The progress of all parts is added up: $screen"
    $saved = Get-Content (Join-Path $root 'work/progress-1-of-1.json') -Raw | ConvertFrom-Json
    Assert-Equal 'finished,1' "$($saved.State),$($saved.Failed)" 'A run records its progress'

    # A busy year is split so that no view exceeds its capacity.
    $busy = foreach ($month in 1..12) { foreach ($n in 1..900) { [pscustomobject]@{ month = '2031-{0:00}' -f $month; favorite = $false; type = 'IMAGE'; visibility = 'timeline' } } }
    Assert-Equal '2031 Sep-Dec,2031 May-Aug,2031 Jan-Apr,Favorites,Videos' (@(Get-ViewPlan $busy).Title -join ',') 'Busy years are split'
    Assert-True (@(Get-ViewPlan $busy)[0].Query -match '2031-09-01T00.*2032-01-01T00') 'Split views cover their months'

    # Each asset belongs to exactly one part.
    $global:Immich.Keys | ForEach-Object { $id = $_; Assert-Equal 1 @(1..4 | Where-Object { Test-InPart $id $_ 4 }).Count 'Parts do not overlap or miss an asset' }
    $first = Add-Asset 11 Ann 'part-a.jpg'; $second = Add-Asset 12 Ann 'part-b.jpg'
    $null = Invoke-Sync @{ Apply = $true; Part = 1; Parts = 2 }
    $uploaded = $Sp.Uploads
    $null = Invoke-Sync @{ Apply = $true; Part = 2; Parts = 2 }
    Assert-Equal 2 ($uploaded + $Sp.Uploads) 'The parts together upload everything once'

    # SharePoint is briefly busy with a new file.
    $script:RetryDelaySeconds = 0
    $Sp.Busy = 2
    Set-ListItemColumns 'Lib A' (Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $first }).Fields.ID @{ PhotoYear = 2031 } $null
    Assert-Equal 2031 (Find-File 'Lib A' { $_.Fields.ImmichAssetId -ceq $first }).Fields.PhotoYear 'A version conflict is tried again'

    # Dropped connection part-way through a large upload.
    $Sp.Sessions['https://upload.invalid/x'] = @{ Library = 'Lib A'; Path = 'x'; Data = [IO.MemoryStream]::new() }
    $Sp.FailChunk = 2
    $null = Send-FileInChunks 'https://upload.invalid/x' $global:Immich[$video].path
    $same = [Linq.Enumerable]::SequenceEqual([byte[]][IO.File]::ReadAllBytes($global:Immich[$video].path), [byte[]]$Sp.Sessions['https://upload.invalid/x'].Data.ToArray())
    Assert-True $same 'An upload resumes after errors with the right bytes'

    $reduced = Get-PackedMetadata ([ordered]@{ EmbeddedExifToolJson = [Convert]::ToBase64String($noise); ImmichAssetJson = '{}' })
    Assert-True $reduced.Payloads.EmbeddedExifToolJson.Contains('omitted') 'Metadata that still does not fit gives way'
    Assert-Equal '2030-06-30 23:30' (Get-DateTaken $null ([pscustomobject]@{ 'ExifIFD:DateTimeOriginal' = '2030:06:30 23:30:00+02:00' })).Clock.ToString('yyyy-MM-dd HH:mm') 'A zone suffix does not shift the clock'

    Write-Host "PASS: $script:passed checks."
}
finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
