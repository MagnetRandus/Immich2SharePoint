#!/usr/bin/env python3
"""Access to Immich, on this computer or over SSH: list assets, inspect originals, fetch bytes.

Only set-aside changes anything on the Immich host. Originals are read through the Immich
server container, so any path Immich itself can read works, whatever
characters it contains.

  list     every active asset, one JSON object per line
  inspect  everything Immich and ExifTool know about the assets given,
           plus the SHA-256 and size of their originals
  fetch    copy one original to a local file
  set-aside  move one original that is empty or holds nothing but zeros to the
           folder immichDamaged in Immich's library; any other file stays
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
from pathlib import Path

# Changing this refreshes the stored metadata of every asset on the next run.
# It never causes an original to be uploaded again.
FINGERPRINT_VERSION = "4"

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
  'month', to_char(a."localDateTime" AT TIME ZONE 'UTC', 'YYYY-MM'),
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
  'people', {people},
  'tags', {tags}
)
FROM asset a
JOIN "user" u ON u.id = a."ownerId"
LEFT JOIN asset_exif e ON e."assetId" = a.id
WHERE a."deletedAt" IS NULL AND a.status = 'active'
ORDER BY a."createdAt", a.id;
"""

# The rows Immich's own API builds its answers from, whole, so columns added by
# later Immich versions are kept too.
DETAILS_SQL = """
SELECT jsonb_build_object(
  'id', a.id,
  'localClock', to_char(a."localDateTime" AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS'),
  'asset', to_jsonb(a) || jsonb_build_object(
    'checksum', encode(a.checksum, 'base64'), 'ownerName', u.name, 'tags', {tags}, 'faces', {faces}),
  'exif', coalesce((SELECT to_jsonb(e) FROM asset_exif e WHERE e."assetId" = a.id), '{}'::jsonb),
  'custom', {custom}
)
FROM asset a JOIN "user" u ON u.id = a."ownerId"
WHERE a.id IN ({ids});
"""

# Immich renames columns between versions, so ask which ones exist.
COLUMNS_SQL = """
SELECT table_name || '.' || column_name FROM information_schema.columns
WHERE table_name IN ('asset_face', 'tag_asset', 'asset_metadata');
"""
PEOPLE_JOINS = {
    "asset_face.personId": 'p.id = f."personId"',
    "asset_face.personGroupId": 'p."personGroupId" = f."personGroupId" AND p."ownerId" = a."ownerId"',
}
TAG_JOINS = {
    "tag_asset.tagId": 't.id = ta."tagId" AND ta."assetId" = a.id',
    "tag_asset.tagsId": 't.id = ta."tagsId" AND ta."assetsId" = a.id',
}


def schema_parts(columns: list[str]) -> dict[str, str]:
    """The parts of the queries that depend on the Immich version."""
    parts = dict.fromkeys(("people", "faces", "tags", "custom"), "'[]'::jsonb")
    person = next((PEOPLE_JOINS[name] for name in PEOPLE_JOINS if name in columns), None)
    if person:
        faces = f"""FROM asset_face f LEFT JOIN person p ON {person}
    WHERE f."assetId" = a.id AND f."deletedAt" IS NULL"""
        parts["people"] = f"""(
    SELECT coalesce(jsonb_agg(DISTINCT p.name), '[]'::jsonb) {faces} AND p.name <> '')"""
        parts["faces"] = f"""(
    SELECT coalesce(jsonb_agg(to_jsonb(f) || jsonb_build_object('personName', p.name) ORDER BY f.id), '[]'::jsonb) {faces})"""
    tag = next((TAG_JOINS[name] for name in TAG_JOINS if name in columns), None)
    if tag:
        parts["tags"] = f"""(
    SELECT coalesce(jsonb_agg(t.value ORDER BY t.value), '[]'::jsonb) FROM tag t JOIN tag_asset ta ON {tag})"""
    if "asset_metadata.assetId" in columns:
        parts["custom"] = """(
    SELECT coalesce(jsonb_agg(to_jsonb(m) ORDER BY m.key), '[]'::jsonb) FROM asset_metadata m WHERE m."assetId" = a.id)"""
    return parts


def fill(sql: str, parts: dict[str, str]) -> str:
    for name, text in parts.items():
        sql = sql.replace("{" + name + "}", text)
    return sql


DAMAGED_FOLDER = "immichDamaged"

# Moves $1 to $2, but only a file that certainly holds no picture: empty, or zeros
# from start to end. A file that arrived in the last day may still be on its way.
SET_ASIDE_SCRIPT = r'''
set -e
[ -f "$1" ] && [ ! -L "$1" ] && [ ! -e "$2" ] || exit 3
[ -n "$(find "$1" -mmin +1440)" ] || exit 4
[ "$(tr -d '\000' < "$1" | head -c 1 | wc -c)" -eq 0 ] || exit 5
mkdir -p "$(dirname "$2")"
mv -n "$1" "$2"
[ -e "$2" ] && [ ! -e "$1" ]
'''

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
        if not result["bytes"]:
            raise ValueError("the original is empty")
        raw = exif(tool, path, "-ee")
        result["timedTagsOmitted"] = False
        if len(base64.b64encode(gzip.compress(raw.encode("utf-8")))) > job["maxEncodedExif"]:
            raw = exif(tool, path)
            result["timedTagsOmitted"] = True
        result["exif"] = raw
    except Exception as error:
        result = {"id": asset["id"], "error": type(error).__name__, "damage": "unreadable"}
        try:
            if run("sh", "-c", 'if [ -e "$1" ]; then echo here; fi', "sh", path).strip() != b"here":
                aside = run("sh", "-c", 'if [ -e "$1" ]; then echo here; fi', "sh", asset["aside"]).strip() == b"here"
                result["damage"] = "set aside" if aside else "missing"
            elif run("sh", "-c", "tr -d '\\000' < \"$1\" | head -c 1 | wc -c", "sh", path).strip() == b"0":
                result["damage"] = "empty"
        except Exception:
            pass
    print(json.dumps(result), flush=True)
'''


class SourceError(RuntimeError):
    """A failure that is safe to show."""


class Immich:
    def __init__(self, settings: dict):
        immich = settings["immich"]
        self.target = immich.get("sshTarget")  # none: Immich runs on this computer
        self.server = immich.get("serverContainer", "immich_server")
        self.database = immich.get("databaseContainer", "immich_postgres")
        self.library = immich.get("libraryPath", "/data").rstrip("/")

    def _run(self, command: list[str], what: str, stdin: bytes = b"", stdout=subprocess.PIPE) -> bytes:
        if self.target:
            # ssh passes one string to the remote shell, so quote every argument.
            command = ["ssh", self.target, shlex.join(command)]
        result = subprocess.run(command, input=stdin, stdout=stdout, stderr=subprocess.PIPE)
        if result.returncode:
            raise SourceError(f"{what} failed with exit code {result.returncode}")
        return result.stdout or b""

    def _query(self, sql: str) -> list[str]:
        psql = ('export PGOPTIONS="-c default_transaction_read_only=on -c TimeZone=UTC"; '
                'exec psql -X -q -v ON_ERROR_STOP=1 -t -A '
                '-U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-immich}"')
        output = self._run(["docker", "exec", "-i", self.database, "sh", "-c", psql],
                           "Immich database query", sql.encode("utf-8"))
        return [line for line in output.decode("utf-8").split("\n") if line.strip()]

    def list_assets(self) -> list[dict]:
        sql = fill(LIST_SQL, schema_parts(self._query(COLUMNS_SQL)))
        assets = [json.loads(line) for line in self._query(sql)]
        for asset in assets:
            asset["fingerprint"] = fingerprint(asset)
        return assets

    def inspect(self, assets: list[dict]) -> list[dict]:
        job = {"container": self.server, "maxEncodedExif": MAX_ENCODED_EXIF,
               "assets": [{"id": a["id"], "path": a["path"], "aside": self._aside(a)} for a in assets]}
        output = self._run(["python3", "-c", INSPECT_PROGRAM], "Inspecting originals",
                           json.dumps(job).encode("utf-8"))
        results = [json.loads(line) for line in output.decode("utf-8").split("\n") if line]
        details = self._details([a["id"] for a in assets])
        for result in results:
            if "error" in result:
                continue
            row = details.get(result["id"])
            if row is None:
                result["error"] = "no longer in Immich"
                continue
            result["localClock"] = row["localClock"]
            for name in ("asset", "exif", "custom"):
                # Text, so that it is stored exactly as it is written here.
                key = "exifRow" if name == "exif" else name
                result[key] = json.dumps(row[name], ensure_ascii=False, separators=(",", ":"))
        return results

    def _details(self, ids: list[str]) -> dict[str, dict]:
        if not all(re.fullmatch(r"[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}", i) for i in ids):
            raise SourceError("unexpected asset ID")
        parts = schema_parts(self._query(COLUMNS_SQL))
        parts["ids"] = ", ".join(f"'{i}'" for i in ids)
        return {row["id"]: row for row in map(json.loads, self._query(fill(DETAILS_SQL, parts)))}

    def _aside(self, asset: dict) -> str:
        return f"{self.library}/{DAMAGED_FOLDER}/{asset['id']}_{asset['path'].rsplit('/', 1)[-1]}"

    def set_aside(self, asset: dict) -> None:
        path = asset["path"]
        if not path.startswith(self.library + "/") or "/../" in path or path.startswith(f"{self.library}/{DAMAGED_FOLDER}/"):
            raise SourceError("the original is outside Immich's library")
        self._run(["docker", "exec", self.server, "sh", "-c", SET_ASIDE_SCRIPT, "sh", path, self._aside(asset)],
                  "Setting the original aside")

    def fetch(self, path: str, destination: Path) -> None:
        if not path.startswith("/"):
            raise SourceError("source path is not absolute")
        with destination.open("xb") as handle:
            self._run(["docker", "exec", self.server, "cat", path], "Reading the original", stdout=handle)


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
    parser.add_argument("command", choices=("list", "inspect", "fetch", "set-aside"))
    parser.add_argument("--settings", type=Path, required=True)
    parser.add_argument("--input", type=Path, help="JSON lines of assets, for all but list")
    parser.add_argument("--output", type=Path, help="for all but set-aside")
    args = parser.parse_args(argv)
    os.umask(0o077)
    try:
        immich = Immich(json.loads(args.settings.read_text(encoding="utf-8")))
        if args.command == "list":
            if args.output is None:
                parser.error("--output is required")
            write_lines(args.output, immich.list_assets())
            return 0
        if args.input is None:
            parser.error("--input is required")
        if args.output is None and args.command != "set-aside":
            parser.error("--output is required")
        assets = [json.loads(line) for line in args.input.read_text(encoding="utf-8").splitlines() if line]
        if args.command == "inspect":
            write_lines(args.output, immich.inspect(assets))
        elif args.command == "set-aside":
            immich.set_aside(assets[0])
        else:
            immich.fetch(assets[0]["path"], args.output)
        return 0
    except (SourceError, OSError, KeyError, ValueError) as error:
        message = str(error) if isinstance(error, SourceError) else type(error).__name__
        print(f"immich_source: {args.command}: {message}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
