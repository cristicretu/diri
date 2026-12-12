#!/usr/bin/env python3
"""Writes appcast-v2.json and guards appcast.json. See diri-odin/docs/diri1-updater.md, "Two feeds".

appcast.py check-v1 appcast.json --zip diri-X-universal.zip
    Fails if any row of the first feed could reach an Intel Mac with a build
    it cannot run: apps from before 0.12 install whatever is newest there.
appcast.py sync-v2 appcast-v2.json appcast.json
    Copies the first feed's (universal) rows into the second, keeping the
    second's own rows. Creates the second feed if it does not exist.
appcast.py add-v2 appcast-v2.json --version X --zip FILE --url URL
           --architectures arm64 [--minimum-system 15.0] [--published DATE]
           [--everyone]
    Adds one build to the second feed only. Diri 2 is another app: it needs
    --everyone, which offers it to every Mac on the stable and nightly channels.
appcast.py add-beta appcast-diri2-beta.json --version 2.Y.Z --zip FILE --url URL
           --architectures arm64,x86_64 [--minimum-system 15.0] [--published DATE]
    Offers a Diri 2 build to people who picked the "Diri 2 beta" channel, and
    to nobody else. Creates the feed if it does not exist.
appcast.py withdraw-beta appcast-diri2-beta.json [--version 2.Y.Z]
    Stops offering that build, or all of them.
appcast.py nightly-bridge nightly-appcast.json appcast.json
    Adds the newest release of the first feed to the nightly feed. Before 0.12 the
    nightly channel reads only that feed, and its newest build is older than 0.12, so
    without this row those Macs never reach 0.12, and so never Diri 2. Keeps the
    nightly rows, and refuses a Diri 2 row in the nightly feed: apps before 0.12 would
    install it.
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

ODIN_URL = re.compile(
    r"https://github\.com/[\w.-]+/[\w.-]+/releases/download/odin-v\d+\.\d+\.\d+/diri-[\w.-]+\.zip"
)

SUCCESSOR_MAJOR = 2  # diri-updater's constant of the same name
BETA_URL = re.compile(
    r"https://github\.com/[\w.-]+/[\w.-]+/releases/download/[\w.-]+/diri-[\w.-]+\.zip"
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
        if version_key(row.get("version"))[0] >= SUCCESSOR_MAJOR:
            fail(f"{options.feed}: {row.get('version')} is Diri 2; apps from before 0.12 would install it")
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


def make_row(options, architectures):
    data = options.zip.read_bytes()
    return {
        "version": options.version,
        "url": options.url,
        "size": len(data),
        "sha256": hashlib.sha256(data).hexdigest(),
        "minimum_system_version": options.minimum_system,
        "architectures": architectures,
        "published": options.published,
    }


def load_beta(path):
    """The beta feed's rows; a feed with none is one that was withdrawn."""
    if not path.exists():
        return []
    try:
        return json.loads(path.read_text())["releases"]
    except (OSError, ValueError, KeyError, TypeError) as error:
        fail(f"{path} did not parse ({error})")


def write_beta(path, rows):
    rows.sort(key=lambda row: version_key(row.get("version")), reverse=True)
    path.write_text(json.dumps({"feed_version": 1, "releases": rows[:KEEP]}, indent=2) + "\n")
    print(f"    {path.name}: " + (", ".join(row["version"] for row in rows[:KEEP]) or "nothing is offered"))


def add_beta(options):
    architectures = options.architectures.split(",")
    if not set(architectures) <= set(UNIVERSAL):
        fail(f"unknown architectures {options.architectures!r}")
    if version_key(options.version)[0] < SUCCESSOR_MAJOR:
        fail(f"{options.version} is not Diri 2; 0.x builds reach this channel through the stable feed")
    if not BETA_URL.fullmatch(options.url):
        fail(f"{options.url} is not a diri-*.zip release asset")
    check_archive(options.zip, architectures)
    rows = [row for row in load_beta(options.feed) if row.get("version") != options.version]
    write_beta(options.feed, rows + [make_row(options, architectures)])


def withdraw_beta(options):
    rows = load_beta(options.feed)
    kept = [row for row in rows if options.version and row.get("version") != options.version]
    if options.version and len(kept) == len(rows):
        fail(f"{options.feed} does not offer {options.version}")
    write_beta(options.feed, kept)


def nightly_bridge(options):
    nightly = load(options.feed)
    first = load(options.first)["releases"]
    for row in nightly["releases"]:
        # Nightly versions are X.Y.Z-nightly.N, which version_key refuses: read the major only.
        found = re.match(r"(\d+)\.", str(row.get("version")))
        if not found or int(found.group(1)) >= SUCCESSOR_MAJOR:
            fail(f"{options.feed}: {row.get('version')} does not belong in the nightly feed; apps before 0.12 would install it")
    newest = max(first, key=lambda row: version_key(row.get("version")))
    if version_key(newest["version"]) < (0, 12, 0):
        fail(f"{options.first}: newest release is {newest['version']}; only 0.12 or later can install Diri 2")
    if version_key(newest["version"])[0] >= SUCCESSOR_MAJOR or not ARCHIVE_URL.fullmatch(newest.get("url", "")) \
            or not newest["url"].endswith("-universal.zip"):
        fail(f"{options.first}: {newest['version']} is not a universal 1.0 archive ({newest.get('url')})")
    if newest.get("architectures") not in (None, UNIVERSAL):
        fail(f"{options.first}: {newest['version']} is not for every Mac")
    rows = [row for row in nightly["releases"] if row.get("version") != newest["version"]]
    nightly["releases"] = [dict(newest)] + rows
    options.feed.write_text(json.dumps(nightly, indent=2) + "\n")
    print(f"    {options.feed.name}: {newest['version']} added; nightly Macs before 0.12 are offered it")


def add_v2(options):
    architectures = options.architectures.split(",")
    if not set(architectures) <= set(UNIVERSAL):
        fail(f"unknown architectures {options.architectures!r}")
    successor = version_key(options.version)[0] >= SUCCESSOR_MAJOR
    if successor and not options.everyone:
        fail(f"{options.version} is Diri 2: use add-beta for the people trying it, or --everyone")
    # Diri 2 is tagged odin-v<version> (docs/cutover.md, rule 2). 1.0's updater takes any tag;
    # only the update mirror is limited to v<version>, and it falls back to GitHub.
    if not (ARCHIVE_URL if not successor else ODIN_URL).fullmatch(options.url):
        want = "odin-v<version>" if successor else "v<version>"
        fail(f"{options.url} is not a {want}/diri-*.zip release asset; the app or the mirror would refuse it")
    check_archive(options.zip, architectures)
    row = make_row(options, architectures)
    if successor:
        row["everyone"] = True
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
    for name, run in (("add-v2", add_v2), ("add-beta", add_beta)):
        add = commands.add_parser(name)
        add.add_argument("feed", type=pathlib.Path)
        add.add_argument("--version", required=True)
        add.add_argument("--zip", type=pathlib.Path, required=True)
        add.add_argument("--url", required=True)
        add.add_argument("--architectures", required=True)
        add.add_argument("--minimum-system", default="15.0")
        add.add_argument("--published", default=datetime.date.today().isoformat())
        if run is add_v2:
            add.add_argument("--everyone", action="store_true")
        add.set_defaults(run=run)
    withdraw = commands.add_parser("withdraw-beta")
    withdraw.add_argument("feed", type=pathlib.Path)
    withdraw.add_argument("--version")
    withdraw.set_defaults(run=withdraw_beta)
    bridge = commands.add_parser("nightly-bridge")
    bridge.add_argument("feed", type=pathlib.Path)
    bridge.add_argument("first", type=pathlib.Path)
    bridge.set_defaults(run=nightly_bridge)
    options = parser.parse_args()
    options.run(options)


if __name__ == "__main__":
    main()
