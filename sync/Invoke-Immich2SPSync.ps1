#Requires -Version 7.4
<#
.SYNOPSIS
Archives every active Immich asset and its metadata to SharePoint.

.DESCRIPTION
Without -Apply this only reports what a run would do and writes nothing to
SharePoint. Immich is only read, except that an original that is empty or holds
nothing but zeros is moved to the folder immichDamaged. Archived files are never overwritten or
deleted, and assets removed from Immich stay in SharePoint.

A file is uploaded once per Immich asset ID. Later runs compare Immich's
database with SharePoint's lists and touch only what is new or changed.

.PARAMETER Limit
Handle at most this many assets. Use it for a trial.

.PARAMETER AssetId
Handle only these Immich assets. Use it to try out or repair particular files.

.PARAMETER Part
With -Parts, handle only this share of the assets. Start one run per part to
upload several files at once: -Part 1 -Parts 4 to -Part 4 -Parts 4.

.PARAMETER Audit
Download archived files and compare them with Immich's originals. Read-only.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][object]$Connection,
    [string]$SettingsPath = (Join-Path $PSScriptRoot 'settings.local.json'),
    [string[]]$Owner,
    [string[]]$AssetId,
    [ValidateRange(1, [int]::MaxValue)][int]$Limit = [int]::MaxValue,
    [ValidateRange(1, 16)][int]$Part = 1,
    [ValidateRange(1, 16)][int]$Parts = 1,
    [switch]$Apply,
    [switch]$Audit,
    [int]$StopAfterFailures = 10
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($Apply -and $Audit) { throw 'Use either -Apply or -Audit, not both.' }
if ($Part -gt $Parts) { throw '-Part cannot be higher than -Parts.' }
if (-not (Get-Command Get-PnPListItem -ErrorAction Ignore)) { Import-Module PnP.PowerShell -RequiredVersion 3.4.1 }
. (Join-Path $PSScriptRoot 'Sync.ps1')

function Resolve-HomePath([string]$Path) { $Path -replace '^~(?=/|$)', $HOME }

function Invoke-ImmichSource([string]$Command, [string]$OutputPath, [string]$InputPath) {
    $arguments = @((Join-Path $PSScriptRoot 'immich_source.py'), $Command, '--settings', $SettingsPath)
    if ($OutputPath) { $arguments += '--output', $OutputPath }
    if ($InputPath) { $arguments += '--input', $InputPath }
    & python3 @arguments
    if ($LASTEXITCODE -ne 0) { throw "Reading from Immich failed ($Command)." }
}

function Write-JsonLines([object[]]$Rows, [string]$Path) {
    $Rows | ForEach-Object { ConvertTo-Json $_ -Compress -Depth 10 } | Set-Content -LiteralPath $Path -Encoding utf8NoBOM
}

function Save-Progress([string]$State) {
    # Shown by Show-Backup.ps1. What earlier runs archived counts as done.
    $script:Progress.State = $State
    $script:Progress.Updated = [datetime]::UtcNow.ToString('o')
    ConvertTo-Json $script:Progress | Set-Content -LiteralPath "$progressFile.new"
    Move-Item -LiteralPath "$progressFile.new" -Destination $progressFile -Force
}

function Read-JsonLines([string]$Path) {
    foreach ($line in [IO.File]::ReadLines($Path)) { if ($line) { $line | ConvertFrom-Json } }
}

$SettingsPath = (Resolve-Path -LiteralPath $SettingsPath).Path
$settings = Get-Content -LiteralPath $SettingsPath -Raw | ConvertFrom-Json
$owners = @($settings.owners)
if ($Owner) {
    foreach ($name in $Owner) { if ($owners.name -cnotcontains $name) { throw "Owner '$name' is not in the settings file." } }
    $owners = @($owners | Where-Object { $Owner -ccontains $_.name })
}
if (-not $owners.Count) { throw 'The settings file lists no owners.' }

$root = Resolve-HomePath $settings.workDirectory
$null = New-Item -ItemType Directory -Path $root -Force
$work = Join-Path $root "run-$([datetime]::UtcNow.ToString('yyyyMMddTHHmmssZ'))-$PID"
$null = New-Item -ItemType Directory -Path $work
& chmod 700 -- $root $work

$progressFile = Join-Path $root "progress-$Part-of-$Parts.json"
$script:Progress = [ordered]@{ State = ''; Updated = ''; Total = 0; Done = 0; Failed = 0; Unreadable = 0; Conflicts = 0; SecondsLeft = $null }
$failed = 0
$unreadable = 0
$outcome = 'stopped'
try {
    if ($Apply -or $Audit) { Save-Progress 'starting' }
    # 1. Compare Immich with SharePoint.
    Write-Host 'Reading the list of assets from Immich...'
    $listing = Join-Path $work 'assets.jsonl'
    Invoke-ImmichSource list $listing
    $all = @(Read-JsonLines $listing)
    if (-not $all.Count) { throw 'Immich returned no assets.' }
    Write-Host 'Reading what is already in SharePoint...'
    $index = Get-ArchiveIndex $owners $settings.sharepoint.metadataList $Connection

    $libraries = @{}
    foreach ($entry in $owners) { $libraries[$entry.name] = $entry }
    $known = @($settings.owners.name)
    $unlisted = @($all | Where-Object { $known -cnotcontains $_.owner })
    $selected = @($all | Where-Object { $libraries.ContainsKey($_.owner) -and ($Parts -eq 1 -or (Test-InPart $_.id $Part $Parts)) })
    # A shared archive is no place for what someone put behind a PIN.
    $locked = @($selected | Where-Object visibility -CEQ 'locked')
    $plans = @($selected | Where-Object visibility -CNE 'locked' | ForEach-Object { Get-AssetPlan $_ $libraries[$_.owner].library $index })

    Write-Host ''
    foreach ($group in $plans | Group-Object { $_.Asset.owner } | Sort-Object Name) {
        $states = $group.Group | Group-Object State | Sort-Object Name | ForEach-Object { "$($_.Name.ToLowerInvariant()) $($_.Count)" }
        Write-Host "$($group.Name): $($states -join ', ')"
    }
    $new = @($plans | Where-Object State -CEQ 'New')
    $bytes = ($new | ForEach-Object { [long]($_.Asset.bytes ?? 0) } | Measure-Object -Sum).Sum
    Write-Host ('To upload: {0} files, {1:N1} GB' -f $new.Count, ($bytes / 1GB))
    if ($locked.Count) { Write-Warning "$($locked.Count) assets in Immich's locked folder are NOT backed up." }
    foreach ($group in $unlisted | Group-Object owner) { Write-Warning "$($group.Count) assets are NOT backed up: their owner '$($group.Name)' is not in the settings file." }
    $conflicts = @($plans | Where-Object State -CEQ 'Conflict')
    foreach ($plan in $conflicts) { Write-Warning "$($plan.Asset.id): conflict: $($plan.Reason). Left as it is." }

    # 2. Choose the work. Conflicts are reported and never hold up the rest.
    if ($Audit) { $queue = @($plans | Where-Object { $_.State -cin 'Unchanged', 'Changed' }) }
    else {
        $queue = @(foreach ($state in 'Incomplete', 'New', 'Changed') { $plans | Where-Object State -CEQ $state })
        if (-not $Apply) {
            Write-Host "`nDry run: nothing was written to SharePoint. Add -Apply to carry this out."
            return
        }
    }
    if ($AssetId) { $queue = @($queue | Where-Object { $AssetId -ccontains $_.Asset.id }) }
    $queue = @($queue | Select-Object -First $Limit)

    foreach ($library in @($owners.library | Sort-Object -Unique)) {
        $names = @((Get-PnPField -List $library -Connection $Connection -ErrorAction Stop).InternalName)
        if ($script:FilterColumns.Name | Where-Object { $names -cnotcontains $_ }) { throw "'$library' has no filter columns yet. Run Add-PhotoFilters.ps1 first." }
        if (-not $Audit -and -not (Get-PnPList -Identity $library -Includes ParserDisabled -Connection $Connection -ErrorAction Stop).ParserDisabled) {
            throw "SharePoint may still rewrite photos in '$library'. Run Add-PhotoFilters.ps1 first."
        }
    }

    # 3. Work through it in small groups, so an interruption loses little.
    $report = Join-Path $root "$(Split-Path $work -Leaf).log"
    $done = 0
    $consecutive = 0
    $before = if ($Apply) { @($plans | Where-Object State -CEQ 'Unchanged').Count } else { 0 }
    $script:Progress.Total = $before + $queue.Count
    $script:Progress.Done = $before
    $script:Progress.Conflicts = $conflicts.Count
    Save-Progress 'running'
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $shown = [Diagnostics.Stopwatch]::StartNew()
    for ($start = 0; $start -lt $queue.Count; $start += 25) {
        $batch = @($queue | Select-Object -Skip $start -First 25)
        $request = Join-Path $work 'inspect.jsonl'
        $response = Join-Path $work 'facts.jsonl'
        Write-JsonLines @($batch.Asset) $request
        Invoke-ImmichSource inspect $response $request
        $facts = @{}
        foreach ($row in Read-JsonLines $response) { $facts[$row.id] = $row }

        foreach ($plan in $batch) {
            $id = $plan.Asset.id
            try {
                $fact = $facts[$id]
                if (-not $fact) { throw 'The original was not inspected.' }
                if (Get-Optional $fact 'error') {
                    # Damaged or missing in Immich itself. Trying again at once cannot
                    # help, so report it and go on; the next run looks at it again.
                    $unreadable++
                    $consecutive++
                    $damage = Get-Optional $fact 'damage'
                    if ($Apply -and $damage -ceq 'empty') {
                        $one = Join-Path $work 'damaged.jsonl'
                        Write-JsonLines @($plan.Asset) $one
                        try { Invoke-ImmichSource set-aside '' $one; $damage = 'empty, moved to immichDamaged' }
                        catch { $damage = 'empty, left in place' }
                    }
                    Write-Warning "${id}: the original in Immich is damaged or missing ($damage)."
                    Add-Content -LiteralPath $report -Value "$id UNREADABLE $($plan.State) $damage"
                    if ($consecutive -ge $StopAfterFailures) { throw "Stopped: $consecutive files in a row could not be handled. The next run continues from here." }
                    continue
                }
                if ($Audit) {
                    $destination = Get-Destination $plan.Library $Connection
                    $file = Invoke-Graph $Connection 'find the archived file' GET "sites/$($destination.SiteId)/lists/$($destination.ListId)/items/$($plan.Photo.ItemId)/driveItem"
                    Assert-ArchivedBytes $destination $file.id $fact.sha256 $work $Connection
                }
                else {
                    $fetch = {
                        param($Path)
                        $one = Join-Path $work 'fetch.jsonl'
                        Write-JsonLines @($plan.Asset) $one
                        Invoke-ImmichSource fetch $Path $one
                    }
                    Sync-Asset -Plan $plan -Facts $fact -Settings $settings `
                        -FetchOriginal $fetch -WorkDirectory $work -Connection $Connection
                }
                $done++
                $consecutive = 0
                Add-Content -LiteralPath $report -Value "$id ok $($plan.State)"
            }
            catch {
                $failed++
                $problem = Get-Immich2SPSafePowerShellError $_
                # An altered file says something about that file, not about the connection.
                if ($problem.Message -notlike "*$script:AlteredFile*") { $consecutive++ }
                Write-Warning "${id}: $($problem.Message)"
                Add-Content -LiteralPath $report -Value "$id FAILED $($plan.State) $($problem.Script):$($problem.Line) $($problem.Message)"
                if ($consecutive -ge $StopAfterFailures) { throw "Stopped after $consecutive failures in a row. The next run continues from here." }
            }
            $handled = $done + $failed + $unreadable
            $script:Progress.Done = $before + $done
            $script:Progress.Failed = $failed
            $script:Progress.Unreadable = $unreadable
            $script:Progress.SecondsLeft = [long]($clock.Elapsed.TotalSeconds / $handled * ($queue.Count - $handled))
            Save-Progress 'running'
            if ($shown.Elapsed.TotalSeconds -ge 60 -or $handled -eq $queue.Count) {
                Write-Host ('{0:HH:mm}  {1:N0} of {2:N0} done, {3} failed' -f [datetime]::Now, $script:Progress.Done, $script:Progress.Total, $failed)
                $shown.Restart()
            }
        }
    }
    $script:Progress.Unreadable = $unreadable
    $outcome = 'finished'
    Write-Host "`nFinished: $done succeeded, $failed failed, $($conflicts.Count) conflicts."
    if ($unreadable) { Write-Warning "$unreadable files are NOT backed up: their originals in Immich are damaged or missing. They are listed above." }
}
finally {
    if ($Apply -or $Audit) { Save-Progress $outcome }
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
}
if ($failed) { throw "$failed assets failed. They will be tried again on the next run." }
