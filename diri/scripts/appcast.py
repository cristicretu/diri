#!/usr/bin/env python3
"""Writes appcast-v2.json and guards appcast.json. See diri/UPDATING.md, "Two feeds".

appcast.py check-v1 appcast.json --zip diri-X-universal.zip
    Fails if any row of the first feed could reach an Intel Mac with a build
    it cannot run: apps from before 0.12 install whatever is newest there.
appcast.py sync-v2 appcast-v2.json appcast.json
    Copies the first feed's (universal) rows into the second, keeping the
    second's own rows. Creates the second feed if it does not exist.
appcast.py add-v2 appcast-v2.json --version X --zip FILE --url URL
           --architectures arm64 [--minimum-system 15.0] [--published DATE]
    Adds one build to the second feed only.
"""
import argparse
import datetime
import hashlib
import json
import pathlib
import re
import struct
import sys
import zipfile

UNIVERSAL = ["arm64", "x86_64"]
KEEP = 5  # per set of architectures, so neither line pushes the other out
CPU_NAMES = {0x0100000C: "arm64", 0x01000007: "x86_64"}
# The shape the app's host pin and the update mirror both accept.
ARCHIVE_URL = re.compile(
    r"https://github\.com/[\w.-]+/[\w.-]+/releases/download/v\d+\.\d+\.\d+/diri-[\w.-]+\.zip"
)


def fail(message):
    sys.exit(f"error: {message}")


def load(path):
    try:
        feed = json.loads(path.read_text())
    except (OSError, json.JSONDecodeError) as error:
        fail(f"{path} did not parse ({error})")
    if not isinstance(feed, dict) or not isinstance(feed.get("releases"), list) or not feed["releases"]:
        fail(f"{path} lists no releases")
    return feed


def version_key(version):
    if not re.fullmatch(r"\d+\.\d+\.\d+", version or ""):
        fail(f"version {version!r} is not X.Y.Z")
    return tuple(int(part) for part in version.split("."))


def macho_architectures(head):
    """CPUs of a Mach-O file, from its first bytes; None for anything else."""
    if len(head) < 8:
        return None
    magic, second = struct.unpack(">II", head[:8])
    if magic == 0xCAFEBABE and second < 20:  # a Java class has its version here
        cpus = [struct.unpack_from(">I", head, 8 + 20 * index)[0] for index in range(second)]
    elif magic == 0xCFFAEDFE:
        cpus = [struct.unpack("<I", head[4:8])[0]]
    else:
        return None
    return {CPU_NAMES.get(cpu, hex(cpu)) for cpu in cpus}


def check_archive(path, architectures):
    """Every executable of the app in `path` must run on all `architectures`."""
    checked = 0
    with zipfile.ZipFile(path) as archive:
        for name in archive.namelist():
            # remote-helpers/ is one CPU per file by design.
            if not re.fullmatch(r"[^/]+\.app/Contents/(MacOS|Resources/bin)/[^/]+", name):
                continue
            with archive.open(name) as file:
                found = macho_architectures(file.read(4096))
            if found is None:
                continue
            checked += 1
            missing = set(architectures) - found
            if missing:
                fail(f"{path}: {name} has no {', '.join(sorted(missing))} code")
    if not checked:
        fail(f"{path} holds no app executable")


def write_v2(path, rows):
    rows.sort(key=lambda row: version_key(row.get("version")), reverse=True)
    kept, counts = [], {}
    for row in rows:
        line = tuple(sorted(row["architectures"]))
        counts[line] = counts.get(line, 0) + 1
        if counts[line] <= KEEP:
            kept.append(row)
    path.write_text(json.dumps({"feed_version": 1, "releases": kept}, indent=2) + "\n")
    print(f"    {len(kept)} release(s) in {path.name}, newest {kept[0]['version']}")


def check_v1(options):
    rows = load(options.feed)["releases"]
    for row in rows:
        listed = row.get("architectures")
        if listed is not None and not set(UNIVERSAL) <= set(listed):
            fail(f"{options.feed}: {row.get('version')} is for {listed} only; list it in appcast-v2.json")
        if not str(row.get("url", "")).endswith("-universal.zip"):
            fail(f"{options.feed}: {row.get('version')} is not a universal archive ({row.get('url')})")
    if not any(row["url"].rsplit("/", 1)[-1] == options.zip.name for row in rows):
        fail(f"{options.feed} does not list {options.zip.name}")
    check_archive(options.zip, UNIVERSAL)


def sync_v2(options):
    own = load(options.feed)["releases"] if options.feed.exists() else []
    first = load(options.first)["releases"]
    for row in own:
        if not row.get("architectures"):
            fail(f"{options.feed}: {row.get('version')} lists no architectures")
    versions = {row.get("version") for row in first}
    clash = [r["version"] for r in own if r["version"] in versions and set(r["architectures"]) != set(UNIVERSAL)]
    if clash:
        fail(f"{', '.join(clash)} is in both feeds with different architectures")
    write_v2(
        options.feed,
        [row for row in own if row["version"] not in versions]
        + [{**row, "architectures": UNIVERSAL} for row in first],
    )


def add_v2(options):
    architectures = options.architectures.split(",")
    if not set(architectures) <= set(UNIVERSAL):
        fail(f"unknown architectures {options.architectures!r}")
    if not ARCHIVE_URL.fullmatch(options.url):
        fail(f"{options.url} is not a v<version>/diri-*.zip release asset; the app or the mirror would refuse it")
    check_archive(options.zip, architectures)
    data = options.zip.read_bytes()
    row = {
        "version": options.version,
        "url": options.url,
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "minimum_system_version": options.minimum_system,
        "architectures": architectures,
        "published": options.published,
    }
    rows = load(options.feed)["releases"]
    write_v2(options.feed, [r for r in rows if r.get("version") != options.version] + [row])


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(required=True)
    check = commands.add_parser("check-v1")
    check.add_argument("feed", type=pathlib.Path)
    check.add_argument("--zip", type=pathlib.Path, required=True)
    check.set_defaults(run=check_v1)
    sync = commands.add_parser("sync-v2")
    sync.add_argument("feed", type=pathlib.Path)
    sync.add_argument("first", type=pathlib.Path)
    sync.set_defaults(run=sync_v2)
    add = commands.add_parser("add-v2")
    add.add_argument("feed", type=pathlib.Path)
    add.add_argument("--version", required=True)
    add.add_argument("--zip", type=pathlib.Path, required=True)
    add.add_argument("--url", required=True)
    add.add_argument("--architectures", required=True)
    add.add_argument("--minimum-system", default="15.0")
    add.add_argument("--published", default=datetime.date.today().isoformat())
    add.set_defaults(run=add_v2)
    options = parser.parse_args()
    options.run(options)


if __name__ == "__main__":
    main()
