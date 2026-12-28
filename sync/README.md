# Archiving Immich to SharePoint

Copies every active Immich asset to its owner's SharePoint library and keeps its
details in the metadata list. Nothing in SharePoint is overwritten or deleted.
Immich is only read, with one exception: an original that is empty or holds
nothing but zeros is moved to the folder `immichDamaged` in Immich's library.

- **Each asset is uploaded once.** It is recognised by its Immich ID, so renaming
  or moving it in Immich does not upload it again.
- **Later runs only handle what is new or changed.** A new favourite, album,
  person, tag or description updates the details and leaves the file alone.
- **Uploads are checked.** Each new file is downloaded once and compared with
  the original before it counts as archived.
- **Problems do not hold up the rest.** Failures are listed and tried again on
  the next run. If an original no longer matches its archived file, the asset is
  reported as a conflict and left as it is.

Assets in Immich's PIN-locked folder, in its trash, or belonging to someone who
is not in the settings file are not archived. Each run reports the number of
locked and unlisted ones.

## Setting up

The libraries and the metadata list must already exist. The computer running
this needs PowerShell 7.4 or later, PnP.PowerShell 3.4.1 and Python 3.11 or later,
plus tmux for `backup.sh`. It can be the Immich host itself or another computer
with SSH access to it. On the Immich host, the user must be able to run `docker`
and `python3`.

Copy `settings.example.json` to `settings.local.json`, which Git ignores, and
fill it in. `name` must match the person's name in Immich exactly. `sshTarget` is
a host alias from your SSH configuration, or user and host. Leave `sshTarget`
out when running on the Immich host itself. No Immich API keys are needed: the
details come straight from Immich's database.

Then add the filter columns and thumbnail views to the libraries. Without
`-Apply` it only reports what is missing:

```powershell
./sync/Add-PhotoFilters.ps1 -Connection $connection -Apply
```

This also turns on `ParserDisabled` for the libraries. By default SharePoint
copies column values into some photos, which then no longer match the originals.
The sync refuses to upload to a library without this setting. If SharePoint has
altered a copy before it was confirmed, the next run puts the original back.

## Browsing

SharePoint copies its built-in **Title** column into JPEG files, which changes
the archived original. Leave **Title** empty. The original file name is in the
**File name** column instead.

Each library opens as thumbnails, newest first, with views for each year, for
favorites and for videos. Use the filter pane to narrow a view down by person,
album, city or country.

SharePoint refuses a view that has to go through more than 5,000 files. A
library with more than 4,000 therefore has no **All photos** view, and a busy
year is split into months. To find one person or album across all years of such
a library, use SharePoint's search box. Run `Add-PhotoFilters.ps1` again each
January to add the new year; the daily backup does it every Monday.

## Running the full backup

```bash
./sync/backup.sh          # start or continue, or return to a running backup
./sync/backup.sh check    # show what is still to do; changes nothing
./sync/backup.sh audit    # download everything again and compare it
./sync/backup.sh stop     # stop; the next start continues from there
```

It works in four parts inside tmux, or as many as `BACKUP_PARTS` says. The top pane shows the total done, to go
and failed, and when it should be ready. Press Ctrl+B, let go, and press
a small d to leave it running in the background; `backup.sh` brings you back. If there is no saved
SharePoint sign-in, it shows a code to enter in a browser before it starts.
Failed photos are tried again, and after a restart of the computer the same
command continues. Each run writes a `.log` file in the work directory.

## Running it every day

```bash
./sync/backup.sh schedule 03:00   # every day at this time; a missed run is made up later
./sync/backup.sh status           # the last daily run and the next one
```

This makes a systemd timer for the user, who must stay logged in to the desktop
with the keyring unlocked. A failed run shows a message on the desktop.

## Damaged originals

An original that is empty or all zeros is moved to `immichDamaged`, a day after
it arrived at the earliest, and is never deleted. Immich still lists the photo,
without a picture. Originals that are missing, or damaged but not empty, are only
reported. Set `libraryPath` under `immich` if Immich's library is not at `/data`
inside its container.

## Running parts of it by hand

Without `-Apply`, a run writes nothing to SharePoint. It reports what it would
do and how much it would upload.

```powershell
./sync/Invoke-Immich2SPSync.ps1 -Connection $connection                    # dry run
./sync/Invoke-Immich2SPSync.ps1 -Connection $connection -Apply -Limit 10   # trial
./sync/Invoke-Immich2SPSync.ps1 -Connection $connection -Apply             # everything
./sync/Invoke-Immich2SPSync.ps1 -Connection $connection -Audit -Limit 100  # re-check archived files
```

`$connection` is a PnP connection made with `Connect-PnPOnline -ReturnConnection`.

A first run of a large library is slow, because every file is uploaded, checked
and described. To handle several files at once, start one run per part, each in
its own terminal with its own connection:

```powershell
./sync/Invoke-Immich2SPSync.ps1 -Connection $connection -Apply -Part 1 -Parts 4   # and 2, 3, 4
```

Every part must use the same `-Parts`. Apart from that, do not start a run while
another is still going.

## Limits

- Metadata that does not fit in SharePoint's text fields is shortened, and the
  stored details say so. First the timed tags inside videos are left out, then
  the ExifTool output. Both remain in the original file.
- This archives photos and their details. It does not back up Immich's own
  database, which a full restore of Immich needs.

## Tests

`pwsh tests/Sync.Tests.ps1` runs the whole sync against an invented Immich and
SharePoint, without network access.
