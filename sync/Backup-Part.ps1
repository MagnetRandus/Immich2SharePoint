#Requires -Version 7.4
# Signs in and runs one part of the backup. Started by backup.sh.
[CmdletBinding()]
param(
    [ValidateSet('Prepare', 'Check', 'Run', 'Audit', 'Views')][string]$Mode = 'Check',
    [int]$Part = 1,
    [int]$Parts = 1,
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'settings.local.json')
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (-not (Get-Command Connect-PnPOnline -ErrorAction Ignore)) { Import-Module PnP.PowerShell -RequiredVersion 3.4.1 }
$settings = Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json

function Connect-Site {
    # Uses the saved sign-in. Without one it shows a code to enter in a browser.
    Connect-PnPOnline -Url $settings.sharepoint.siteUrl -ClientId $settings.sharepoint.clientId `
        -DeviceLogin -PersistLogin -ReturnConnection -ErrorAction Stop
}

if ($Mode -ceq 'Prepare') {
    $null = Get-PnPList -Identity $settings.sharepoint.metadataList -Connection (Connect-Site) -ErrorAction Stop
    Get-ChildItem -Path ($settings.workDirectory -replace '^~(?=/|$)', $HOME) -Filter 'progress-*.json' -ErrorAction Ignore | Remove-Item
    return
}

if ($Mode -ceq 'Views') {
    & (Join-Path $PSScriptRoot 'Add-PhotoFilters.ps1') -Connection (Connect-Site) -SettingsPath $SettingsPath -Apply
    return
}

$options = @{ SettingsPath = $SettingsPath; Part = $Part; Parts = $Parts }
if ($Mode -ceq 'Run') { $options.Apply = $true }
if ($Mode -ceq 'Audit') { $options.Audit = $true }

# A dropped connection or a failed photo is tried again with a new sign-in. The
# waits grow to half an hour, so an outage of about an hour needs no one.
$attempt = 0
while ($true) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    try {
        & (Join-Path $PSScriptRoot 'Invoke-Immich2SPSync.ps1') -Connection (Connect-Site) @options
        return
    }
    catch {
        Write-Warning $_.Exception.Message
        if ($Mode -cne 'Run') { exit 1 }
        $attempt = if ($clock.Elapsed.TotalMinutes -ge 30) { 1 } else { $attempt + 1 }
        if ($attempt -ge 6) {
            Write-Warning 'Giving up for now. Run backup.sh again to continue; the reasons are in the .log files in the work directory.'
            exit 1
        }
        $minutes = [math]::Pow(2, $attempt)
        Write-Host "Trying again in $minutes minutes..."
        Start-Sleep -Seconds (60 * $minutes)
    }
}
