#Requires -Version 7.4
<#
.SYNOPSIS
Adds filter columns and thumbnail views to the photo libraries, and stops
SharePoint from rewriting the photos in them.

.DESCRIPTION
Without -Apply this only reports what is missing. It adds columns and views, and
updates the views it made before. It never deletes anything or changes files.
Run it before the first full sync, and again each January for the new year's view.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][object]$Connection,
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'settings.local.json'),
    [switch]$Apply
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not (Get-Command Get-PnPListItem -ErrorAction Ignore)) { Import-Module PnP.PowerShell -RequiredVersion 3.4.1 }
. (Join-Path $PSScriptRoot 'Sync.ps1')

$SettingsPath = (Resolve-Path -LiteralPath $SettingsPath).Path
$settings = Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json
$listing = Join-Path ([IO.Path]::GetTempPath()) "i2sp-$([guid]::NewGuid().ToString('N'))"
try {
    & python3 (Join-Path $PSScriptRoot 'immich_source.py') list --settings $SettingsPath --output $listing
    if ($LASTEXITCODE -ne 0) { throw 'Reading the list of assets from Immich failed.' }
    $assets = @(foreach ($line in [IO.File]::ReadLines($listing)) { $line | ConvertFrom-Json }) | Where-Object visibility -CNE 'locked'
}
finally { Remove-Item -LiteralPath $listing -Force -ErrorAction SilentlyContinue }

# Files only, from every folder.
$scope = if ('Microsoft.SharePoint.Client.ViewScope' -as [type]) { [Microsoft.SharePoint.Client.ViewScope]::Recursive } else { 'Recursive' }
foreach ($owner in $settings.owners) {
    $library = $owner.library
    Write-Host "$library"
    $fields = @(Get-PnPField -List $library -Connection $Connection -ErrorAction Stop)
    if ($fields.InternalName -cnotcontains 'ImmichAssetId') { throw "'$library' is not one of the backup's photo libraries." }
    # SharePoint otherwise copies column values into some photos, so that they no
    # longer match the originals.
    if (-not (Get-PnPList -Identity $library -Includes ParserDisabled -Connection $Connection -ErrorAction Stop).ParserDisabled) {
        Write-Host '  stop SharePoint from rewriting files'
        if ($Apply) { $null = Set-PnPList -Identity $library -ParserDisabled $true -Connection $Connection -ErrorAction Stop }
    }
    foreach ($column in $script:FilterColumns) {
        $existing = @($fields | Where-Object InternalName -CEQ $column.Name)
        if ($existing.Count) {
            if ($existing[0].TypeAsString -cne $column.Type) { throw "Column '$($column.Name)' in '$library' has type $($existing[0].TypeAsString), expected $($column.Type)." }
            continue
        }
        Write-Host "  add column $($column.Title)"
        if ($Apply) { $null = Add-PnPFieldFromXml -List $library -FieldXml (Get-FilterColumnXml $column) -Connection $Connection -ErrorAction Stop }
    }

    $views = @(Get-PnPView -List $library -Connection $Connection -ErrorAction Stop)
    $default = $true
    foreach ($plan in Get-ViewPlan @($assets | Where-Object owner -CEQ $owner.name)) {
        $exists = @($views | ForEach-Object Title) -ccontains $plan.Title
        Write-Host "  $(if ($exists) { 'update' } else { 'add' }) view $($plan.Title)"
        if ($Apply) {
            if (-not $exists) {
                $null = Add-PnPView -List $library -Title $plan.Title -Fields $script:ViewFields -Query $plan.Query -RowLimit 100 -Paged -Connection $Connection -ErrorAction Stop
            }
            $values = @{ ViewQuery = $plan.Query; Scope = $scope; ViewType2 = 'TILES' }
            if ($default) { $values.DefaultView = $true }
            $null = Set-PnPView -List $library -Identity $plan.Title -Fields $script:ViewFields -Values $values -Connection $Connection -ErrorAction Stop
        }
        $default = $false
    }
}
if (-not $Apply) { Write-Host "`nNothing was changed. Add -Apply to carry this out." }
