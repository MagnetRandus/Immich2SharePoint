# The columns and views that make the photo libraries browsable.

# Internal name, display name, type, indexed. SharePoint cannot index a column
# that holds several values, so People and Albums narrow down a view further.
# The file name has its own column on purpose: SharePoint copies the built-in
# Title column into JPEG files, which changes the archived original.
$script:FilterColumns = @(
    [pscustomobject]@{ Name = 'PhotoFileName'; Title = 'File name'; Type = 'Text'; Indexed = $false; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0007' }
    [pscustomobject]@{ Name = 'PhotoPeople'; Title = 'People'; Type = 'MultiChoice'; Indexed = $false; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0001' }
    [pscustomobject]@{ Name = 'PhotoAlbums'; Title = 'Albums'; Type = 'MultiChoice'; Indexed = $false; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0002' }
    [pscustomobject]@{ Name = 'PhotoFavorite'; Title = 'Favorite'; Type = 'Boolean'; Indexed = $true; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0003' }
    [pscustomobject]@{ Name = 'PhotoKind'; Title = 'Kind'; Type = 'Text'; Indexed = $true; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0004' }
    [pscustomobject]@{ Name = 'PhotoCity'; Title = 'City'; Type = 'Text'; Indexed = $true; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0005' }
    [pscustomobject]@{ Name = 'PhotoCountry'; Title = 'Country'; Type = 'Text'; Indexed = $true; Id = '3b0b6c52-6b0e-4c39-9a55-6d1f0c1d0006' }
)
$script:ViewFields = @('DocIcon', 'LinkFilename', 'DateTaken') + $script:FilterColumns.Name

# A view fails once its first filter matches more than 5,000 files. Staying well
# below that leaves room for photos added later.
$script:ViewCapacity = 4000

function Get-FilterColumnXml([object]$Column) {
    $xml = "<Field Type='$($Column.Type)' ID='{$($Column.Id)}' Name='$($Column.Name)' StaticName='$($Column.Name)' DisplayName='$($Column.Title)' Group='Immich2SP' Required='FALSE'"
    if ($Column.Indexed) { $xml += " Indexed='TRUE'" }
    if ($Column.Type -ceq 'MultiChoice') { return "$xml FillInChoice='TRUE'><CHOICES></CHOICES></Field>" }
    if ($Column.Type -ceq 'Text') { $xml += " MaxLength='255'" }
    "$xml />"
}

function Get-FilterValues([object]$Asset, [object]$Exif) {
    $limit = { param($Text) $Text = "$Text" -replace ';#', '; '; if ($Text.Length -gt 255) { $Text.Substring(0, 255) } else { $Text } }
    $people = [string[]]@($Asset.people | Where-Object { $_ } | ForEach-Object { & $limit $_ } | Sort-Object -Unique)
    $albums = [string[]]@($Asset.albums | ForEach-Object { $_.albumName } | Where-Object { $_ } | ForEach-Object { & $limit $_ } | Sort-Object -Unique)
    @{
        PhotoFileName = & $limit $Asset.fileName
        PhotoPeople   = if ($people.Count) { $people } else { $null }
        PhotoAlbums   = if ($albums.Count) { $albums } else { $null }
        PhotoFavorite = [bool]$Asset.favorite
        # The moving half of a live photo is a separate, hidden video in Immich.
        PhotoKind     = if ($Asset.visibility -ceq 'hidden') { 'Live clip' } elseif ($Asset.type -ceq 'VIDEO') { 'Video' } else { 'Photo' }
        PhotoCity     = & $limit (Get-Optional $Exif 'city')
        PhotoCountry  = & $limit (Get-Optional $Exif 'country')
    }
}

function Get-ViewQuery([string]$Filter) {
    $visible = "<Neq><FieldRef Name='PhotoKind'/><Value Type='Text'>Live clip</Value></Neq>"
    $where = if ($Filter) { "<And>$Filter$visible</And>" } else { $visible }
    "<Where>$where</Where><OrderBy><FieldRef Name='DateTaken' Ascending='FALSE'/></OrderBy>"
}

function Get-ViewPlan([object[]]$Assets) {
    # Newest first. The first one becomes the library's default view.
    if ($Assets.Count -le $script:ViewCapacity) { [pscustomobject]@{ Title = 'All photos'; Query = Get-ViewQuery '' } }

    $months = @{}
    foreach ($asset in $Assets) { $months[[string]$asset.month] = 1 + [int]$months[[string]$asset.month] }
    foreach ($year in @($months.Keys | ForEach-Object { $_.Substring(0, 4) } | Sort-Object -Unique -Descending)) {
        # Whole years where they fit, otherwise runs of months that do.
        $periods = [Collections.Generic.List[object]]::new()
        $first = 1
        $count = 0
        foreach ($month in 1..12) {
            $size = [int]$months['{0}-{1:00}' -f $year, $month]
            if ($count -and $count + $size -gt $script:ViewCapacity) {
                $periods.Add(@($first, ($month - 1)))
                $first = $month
                $count = 0
            }
            $count += $size
            if ($size -gt $script:ViewCapacity) { Write-Warning "$year-$('{0:00}' -f $month) alone has $size files; its view may stop working above 5,000." }
        }
        $periods.Add(@($first, 12))
        $names = [cultureinfo]::InvariantCulture.DateTimeFormat
        for ($i = $periods.Count - 1; $i -ge 0; $i--) {
            $from, $to = $periods[$i]
            $title = if ($periods.Count -eq 1) { $year }
                elseif ($from -eq $to) { "$year $($names.GetAbbreviatedMonthName($from))" }
                else { "$year $($names.GetAbbreviatedMonthName($from))-$($names.GetAbbreviatedMonthName($to))" }
            $start = [datetime]::new([int]$year, $from, 1)
            $end = [datetime]::new([int]$year, $to, 1).AddMonths(1)
            $value = { param($Date) "<Value Type='DateTime' IncludeTimeValue='TRUE'>$($Date.ToString('yyyy-MM-ddTHH:mm:ss'))</Value>" }
            [pscustomobject]@{
                Title = $title
                Query = Get-ViewQuery "<And><Geq><FieldRef Name='DateTaken'/>$(& $value $start)</Geq><Lt><FieldRef Name='DateTaken'/>$(& $value $end)</Lt></And>"
            }
        }
    }

    foreach ($view in @(
        [pscustomobject]@{ Title = 'Favorites'; Count = @($Assets | Where-Object favorite).Count; Filter = "<Eq><FieldRef Name='PhotoFavorite'/><Value Type='Boolean'>1</Value></Eq>" }
        [pscustomobject]@{ Title = 'Videos'; Count = @($Assets | Where-Object { $_.type -ceq 'VIDEO' -and $_.visibility -cne 'hidden' }).Count; Filter = "<Eq><FieldRef Name='PhotoKind'/><Value Type='Text'>Video</Value></Eq>" })) {
        if ($view.Count -le $script:ViewCapacity) { [pscustomobject]@{ Title = $view.Title; Query = Get-ViewQuery $view.Filter } }
        else { Write-Warning "No '$($view.Title)' view: $($view.Count) files is too many for one view." }
    }
}
