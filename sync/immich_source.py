#!/usr/bin/env python3
"""Read-only access to Immich over SSH: list assets, inspect originals, fetch bytes.

Nothing is written on the Immich host. Originals are read through the Immich
server container, so any path Immich itself can read works, whatever
characters it contains.

  list     every active asset, one JSON object per line
  inspect  SHA-256, size and ExifTool metadata for the assets given
  fetch    copy one original to a local file
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shlex
import subprocess
import sys
from pathlib import Path

# Changing this refreshes the stored metadata of every asset on the next run.
# It never causes an original to be uploaded again.
FINGERPRINT_VERSION = "1"

# Compressed ExifTool output above this size is extracted again without the
# timed tags embedded in video streams, which can run to several megabytes.
# They remain in the original file.
MAX_ENCODED_EXIF = 150_000

LIST_SQL = """
SELECT jsonb_build_object(
  'id', a.id,
  'ownerId', a."ownerId",
  'owner', u.name,
  'type', a.type,
  'visibility', a.visibility,
  'fileName', a."originalFileName",
  'path', a."originalPath",
  'sha1', encode(a.checksum, 'base64'),
  'bytes', e."fileSizeInByte",
  'updatedAt', a."updatedAt",
  'exifUpdatedAt', e."updatedAt",
  'favorite', a."isFavorite",
  'livePhotoVideoId', a."livePhotoVideoId",
  'albums', (
    SELECT coalesce(jsonb_agg(jsonb_build_object('albumId', al.id, 'albumName', al."albumName")
                              ORDER BY al.id), '[]'::jsonb)
    FROM album_asset aa JOIN album al ON al.id = aa."albumId"
    WHERE aa."assetId" = a.id AND al."deletedAt" IS NULL),
  'people', {people}
)
FROM asset a
JOIN "user" u ON u.id = a."ownerId"
LEFT JOIN asset_exif e ON e."assetId" = a.id
WHERE a."deletedAt" IS NULL AND a.status = 'active'
ORDER BY a."createdAt", a.id;
"""

# Immich has changed how faces refer to people, so ask which column exists.
FACE_COLUMN_SQL = """
SELECT column_name FROM information_schema.columns
WHERE table_name = 'asset_face' AND column_name IN ('personId', 'personGroupId');
"""
PEOPLE_SQL = """(
    SELECT coalesce(jsonb_agg(DISTINCT p.name), '[]'::jsonb)
    FROM asset_face f JOIN person p ON {join}
    WHERE f."assetId" = a.id AND f."deletedAt" IS NULL AND p.name <> '')"""
PEOPLE_JOINS = {
    "personId": 'p.id = f."personId"',
    "personGroupId": 'p."personGroupId" = f."personGroupId" AND p."ownerId" = a."ownerId"',
}

INSPECT_PROGRAM = r'''
import base64, gzip, json, subprocess, sys
job = json.load(sys.stdin)
box = ["docker", "exec", job["container"]]
def run(*command):
    return subprocess.run(box + list(command), stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, check=True).stdout
def exif(tool, path, *extra):
    raw = run(tool, "-j", "-G1", "-a", "-s", "-n", "-u", *extra, path).decode("utf-8")
    parsed = json.loads(raw)
    if len(parsed) != 1 or not parsed[0]:
        raise ValueError("ExifTool did not return exactly one result")
    return raw
tool = run("sh", "-c", "find /usr/src/app -type f -path '*/exiftool-vendored.pl/bin/exiftool' "
           "-print -quit 2>/dev/null").decode().strip()
if not tool:
    sys.exit("ExifTool was not found in the Immich container")
for asset in job["assets"]:
    result = {"id": asset["id"]}
    try:
        path = asset["path"]
        if not path.startswith("/"):
            raise ValueError("source path is not absolute")
        result["sha256"] = run("sha256sum", path).decode("utf-8", "replace").lstrip("\\")[:64]
        result["bytes"] = int(run("stat", "-c", "%s", path))
        raw = exif(tool, path, "-ee")
        result["timedTagsOmitted"] = False
        if len(base64.b64encode(gzip.compress(raw.encode("utf-8")))) > job["maxEncodedExif"]:
            raw = exif(tool, path)
            result["timedTagsOmitted"] = True
        result["exif"] = raw
    except Exception as error:
        result = {"id": asset["id"], "error": type(error).__name__}
    print(json.dumps(result), flush=True)
'''


class SourceError(RuntimeError):
    """A failure that is safe to show."""


class Immich:
    def __init__(self, settings: dict):
        immich = settings["immich"]
        self.target = immich["sshTarget"]
        self.server = immich.get("serverContainer", "immich_server")
        self.database = immich.get("databaseContainer", "immich_postgres")

    def _ssh(self, command: list[str], what: str, stdin: bytes = b"", stdout=subprocess.PIPE) -> bytes:
        # ssh passes one string to the remote shell, so quote every argument.
        result = subprocess.run(["ssh", self.target, shlex.join(command)],
                                input=stdin, stdout=stdout, stderr=subprocess.PIPE)
        if result.returncode:
            raise SourceError(f"{what} failed with exit code {result.returncode}")
        return result.stdout or b""

    def _query(self, sql: str) -> list[str]:
        psql = ('export PGOPTIONS="-c default_transaction_read_only=on -c TimeZone=UTC"; '
                'exec psql -X -q -v ON_ERROR_STOP=1 -t -A '
                '-U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-immich}"')
        output = self._ssh(["docker", "exec", "-i", self.database, "sh", "-c", psql],
                           "Immich database query", sql.encode("utf-8"))
        return [line for line in output.decode("utf-8").split("\n") if line.strip()]

    def list_assets(self) -> list[dict]:
        columns = self._query(FACE_COLUMN_SQL)
        join = next((PEOPLE_JOINS[name] for name in PEOPLE_JOINS if name in columns), None)
        people = PEOPLE_SQL.format(join=join) if join else "'[]'::jsonb"
        assets = [json.loads(line) for line in self._query(LIST_SQL.replace("{people}", people))]
        for asset in assets:
            asset["fingerprint"] = fingerprint(asset)
        return assets

    def inspect(self, assets: list[dict]) -> list[dict]:
        job = {"container": self.server, "maxEncodedExif": MAX_ENCODED_EXIF,
               "assets": [{"id": a["id"], "path": a["path"]} for a in assets]}
        output = self._ssh(["python3", "-c", INSPECT_PROGRAM], "Inspecting originals",
                           json.dumps(job).encode("utf-8"))
        return [json.loads(line) for line in output.decode("utf-8").splitlines() if line]

    def fetch(self, path: str, destination: Path) -> None:
        if not path.startswith("/"):
            raise SourceError("source path is not absolute")
        with destination.open("xb") as handle:
            self._ssh(["docker", "exec", self.server, "cat", path], "Reading the original", stdout=handle)


def fingerprint(asset: dict) -> str:
    """Changes whenever anything we store about the asset changes in Immich."""
    text = json.dumps(asset, sort_keys=True, ensure_ascii=True, separators=(",", ":"))
    return FINGERPRINT_VERSION + ":" + hashlib.sha256(text.encode("ascii")).hexdigest()


def write_lines(path: Path, rows: list[dict]) -> None:
    with path.open("w", encoding="utf-8") as handle:
        for row in rows:
            handle.write(json.dumps(row) + "\n")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("list", "inspect", "fetch"))
    parser.add_argument("--settings", type=Path, required=True)
    parser.add_argument("--input", type=Path, help="JSON lines of assets, for inspect and fetch")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args(argv)
    os.umask(0o077)
    try:
        immich = Immich(json.loads(args.settings.read_text(encoding="utf-8")))
        if args.command == "list":
            write_lines(args.output, immich.list_assets())
            return 0
        if args.input is None:
            parser.error("--input is required")
        assets = [json.loads(line) for line in args.input.read_text(encoding="utf-8").splitlines() if line]
        if args.command == "inspect":
            write_lines(args.output, immich.inspect(assets))
        else:
            immich.fetch(assets[0]["path"], args.output)
        return 0
    except (SourceError, OSError, KeyError, ValueError) as error:
        message = str(error) if isinstance(error, SourceError) else type(error).__name__
        print(f"immich_source: {args.command}: {message}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
