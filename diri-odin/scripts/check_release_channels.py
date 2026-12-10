#!/usr/bin/env python3
"""Checks that a planned Odin release cannot reach people who must stay on Diri 1.0.

Both release lines publish to cristicretu/diri, and 1.0 finds its updates through GitHub's
"latest" release:

    releases/latest/download/appcast.json         macOS 1.0 before 0.12, and 0.12 as a fallback
    releases/latest/download/linux-release.json   Linux 1.0
    releases/download/updates/appcast-v2.json     macOS 1.0 from 0.12, rows list `architectures`

So "latest" stays on the 1.0 line (v0.*, v1.*), appcast.json never names an Odin build, and an
Odin release uses a tag and file names that neither 1.0 nor Homebrew's version check picks up.
See docs/cutover.md, "Release channels". Reads only; publishes nothing.

usage: check_release_channels.py [--tag TAG] [--asset NAME ...] [--v2-feed FILE]
       check_release_channels.py --self-test
env:   DIRI_CHANNELS_DIR  read latest.json, appcast.json and appcast-v2.json from this folder
                          instead of GitHub (rehearsals and the self-test)
"""

import argparse
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.request

REPO = "cristicretu/diri"
# Homebrew's livecheck for the diri cask: any tag like this is taken for a new 1.0 version.
CASK_TAG = re.compile(r"^v?(\d+(?:\.\d+)+)$", re.I)
# What a 1.0 client looks for in the latest release.
NEEDED_IN_LATEST = ("appcast.json", "linux-release.json")
INTEL = "x86_64"


def fetch(name, url):
    """The JSON behind `url`, or None when it does not exist."""
    folder = os.environ.get("DIRI_CHANNELS_DIR")
    if folder:
        path = os.path.join(folder, name)
        return json.load(open(path, encoding="utf-8")) if os.path.exists(path) else None
    request = urllib.request.Request(url, headers={"User-Agent": "diri-release-check"})
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return json.load(reply)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def major(version):
    match = re.match(r"(\d+)\.", str(version))
    return int(match.group(1)) if match else None


def runs_on_intel(row):
    architectures = row.get("architectures")
    return architectures is None or INTEL in architectures


def check_old_feed(feed, problems):
    """appcast.json is read by Macs that ignore `architectures`, Intel ones included."""
    rows = (feed or {}).get("releases", [])
    if not rows:
        problems.append("appcast.json is missing or empty: every Mac on 1.0 before 0.12 stops updating")
    for row in rows:
        if major(row.get("version")) not in (0, 1):
            problems.append(f"appcast.json offers {row.get('version')}: only 1.0 versions may be in it")
        if not runs_on_intel(row):
            problems.append(f"appcast.json row {row.get('version')} has no Intel build; old clients ignore `architectures`")


def check_v2_feed(feed, problems, name="appcast-v2.json"):
    rows = feed.get("releases", [])
    if not any(runs_on_intel(row) for row in rows):
        problems.append(f"{name} has nothing for Intel Macs: it replaces appcast.json for 0.12, so it must keep the 1.0 rows")
    for row in rows:
        version = row.get("version")
        if not re.fullmatch(r"[0-9a-f]{64}", str(row.get("sha256"))) or not row.get("size"):
            problems.append(f"{name} row {version} needs size and sha256")
        if (major(version) or 0) >= 2:
            if row.get("architectures") != ["arm64"]:
                problems.append(f'{name} row {version} must list architectures ["arm64"]')
            if f"/{REPO}/releases/download/odin-v" not in row.get("url", ""):
                problems.append(f"{name} row {version} must point at an odin-v tag")


def check_plan(tag, assets, problems):
    if tag:
        if CASK_TAG.match(tag):
            problems.append(f"tag {tag} looks like a new version to Homebrew; use odin-v…")
        if not tag.startswith("odin-v"):
            problems.append(f"tag {tag} must start with odin-v")
    for asset in assets:
        if asset in NEEDED_IN_LATEST or "universal" in asset:
            problems.append(f"file name {asset} belongs to the 1.0 line")


def run(tag, assets, planned):
    problems = []
    latest = fetch("latest.json", f"https://api.github.com/repos/{REPO}/releases/latest")
    if latest is None:
        problems.append("there is no latest release")
    else:
        name = latest.get("tag_name", "")
        if not re.match(r"^v[01]\.", name):
            problems.append(f"the latest release is {name}; it must be a 1.0 release (v0.* or v1.*)")
        have = {asset["name"] for asset in latest.get("assets", [])}
        for needed in NEEDED_IN_LATEST:
            if needed not in have:
                problems.append(f"the latest release ({name}) has no {needed}")
    check_old_feed(fetch("appcast.json", f"https://github.com/{REPO}/releases/latest/download/appcast.json"), problems)
    published = fetch("appcast-v2.json", f"https://github.com/{REPO}/releases/download/updates/appcast-v2.json")
    if published is not None:
        check_v2_feed(published, problems)
    if planned:
        check_v2_feed(json.load(open(planned, encoding="utf-8")), problems, os.path.basename(planned))
    check_plan(tag, assets, problems)
    return problems


def self_test():
    digest = "0" * 64
    old = {"version": "0.12.0", "url": "x", "size": 1, "sha256": digest}
    odin = {"version": "2.0.0", "size": 1, "sha256": digest, "architectures": ["arm64"],
            "url": f"https://github.com/{REPO}/releases/download/odin-v2.0.0/diri-2.0.0-arm64.zip"}
    assets = [{"name": name} for name in NEEDED_IN_LATEST]
    good = {"latest.json": {"tag_name": "v0.12.0", "assets": assets},
            "appcast.json": {"releases": [old]},
            "appcast-v2.json": {"releases": [odin, old]}}
    cases = [
        ("the plan", {}, "odin-v2.0.0", ["diri-2.0.0-arm64.zip"], 0),
        ("no second feed yet", {"appcast-v2.json": None}, "odin-v2.0.0", [], 0),
        ("Odin marked latest", {"latest.json": {"tag_name": "odin-v2.0.0", "assets": assets}}, None, [], 1),
        ("latest without the Linux feed", {"latest.json": {"tag_name": "v0.12.0", "assets": assets[:1]}}, None, [], 1),
        ("Odin in the old feed", {"appcast.json": {"releases": [odin, old]}}, None, [], 2),
        ("second feed without Intel", {"appcast-v2.json": {"releases": [odin]}}, None, [], 1),
        ("Odin offered to every Mac", {"appcast-v2.json": {"releases": [{**odin, "architectures": None}, old]}}, None, [], 1),
        ("a tag Homebrew would bump to", {}, "v2.0.0", [], 2),
        ("a 1.0 file name", {}, "odin-v2.0.0", ["diri-2.0.0-universal.dmg"], 1),
    ]
    failed = 0
    for title, change, tag, files, expected in cases:
        with tempfile.TemporaryDirectory() as folder:
            for name, body in {**good, **change}.items():
                if body is not None:
                    json.dump(body, open(os.path.join(folder, name), "w", encoding="utf-8"))
            os.environ["DIRI_CHANNELS_DIR"] = folder
            problems = run(tag, files, None)
        ok = len(problems) == expected
        failed += not ok
        print(("ok    " if ok else "FAIL  ") + title + ("" if ok else f": {problems}"))
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(usage=__doc__)
    parser.add_argument("--tag")
    parser.add_argument("--asset", action="append", default=[])
    parser.add_argument("--v2-feed")
    parser.add_argument("--self-test", action="store_true")
    options = parser.parse_args()
    if options.self_test:
        return self_test()
    try:
        problems = run(options.tag, options.asset, options.v2_feed)
    except (OSError, ValueError) as error:
        print(f"error: could not read the release channels: {error}", file=sys.stderr)
        return 2
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    if not problems:
        print("==> Release channels are safe: latest is on the 1.0 line and no Intel Mac is offered Odin")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
