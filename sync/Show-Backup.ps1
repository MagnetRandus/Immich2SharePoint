#Requires -Version 7.4
# Shows the combined progress of all parts until they are done. Started by backup.sh.
[CmdletBinding()]
param([int]$Parts = 4, [string]$SettingsPath = (Join-Path $PSScriptRoot 'settings.local.json'), [switch]$Once)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$settings = Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json
$root = $settings.workDirectory -replace '^~(?=/|$)', $HOME

while ($true) {
    $rows = @(foreach ($part in 1..$Parts) {
        $file = Join-Path $root "progress-$part-of-$Parts.json"
        if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file -Raw | ConvertFrom-Json }
    })
    $known = @($rows | Where-Object { $_.Total -or $_.State -ceq 'finished' })
    $sum = { param($Name) ($rows | ForEach-Object $Name | Measure-Object -Sum).Sum ?? 0 }
    $total = & $sum Total
    $done = & $sum Done

    if (-not $Once) { Clear-Host }
    if ($known.Count -lt $Parts) { Write-Host "Starting: $($known.Count) of $Parts parts have counted their photos." }
    $percent = if ($total) { 100 * $done / $total } else { 0 }
    Write-Host ('TOTAL  {0:N0} of {1:N0} done ({2:N1}%)   {3:N0} to go   {4:N0} failed   {5:N0} conflicts' -f
        $done, $total, $percent, ($total - $done), (& $sum Failed), (& $sum Conflicts))
    $left = @($rows | Where-Object { $_.State -ceq 'running' -and $null -ne $_.SecondsLeft } | ForEach-Object SecondsLeft | Sort-Object)
    if ($left.Count) {
        $end = [datetime]::Now.AddSeconds($left[-1])
        Write-Host ('Ready around {0:ddd d MMM HH:mm}, at the current pace' -f $end)
    }
    $unreadable = & $sum Unreadable
    if ($unreadable) { Write-Host "$unreadable NOT backed up: damaged or missing in Immich. The .log files list them as UNREADABLE." }
    $states = foreach ($row in $rows) {
        $quiet = ([datetime]::UtcNow - ([datetime]$row.Updated).ToUniversalTime()).TotalMinutes
        if ($row.State -ceq 'running' -and $quiet -gt 20) { "running, no news for $([int]$quiet) min" } else { $row.State }
    }
    Write-Host "Parts: $(@($states) -join ' | ')"
    if ($rows.Count -eq $Parts -and -not @($rows | Where-Object State -CNE 'finished')) {
        Write-Host $(if (& $sum Failed) { 'DONE, but some photos failed. Run backup.sh again to retry them.' } else { 'DONE' })
        if (-not @($rows | Where-Object Failed)) { return }
    }
    if ($Once) { return }
    Start-Sleep -Seconds 10
}
