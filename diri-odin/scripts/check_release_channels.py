#!/usr/bin/env python3
"""Checks that a planned Odin release cannot reach people who must stay on Diri 1.0.

Both release lines publish to cristicretu/diri, and 1.0 finds its updates through GitHub's
"latest" release:

    releases/latest/download/appcast.json         macOS 1.0 before 0.12, and 0.12 as a fallback
    releases/download/updates/appcast-v2.json     macOS 1.0 from 0.12, rows list `architectures`
    releases/download/updates/appcast-diri2-beta.json   only the "Diri 2 beta" channel of 0.12
    releases/download/nightly/appcast.json        macOS 1.0 on the nightly channel

(Linux 1.0 has no updater; linux-release.json on "latest" is read by scripts and people.)

So "latest" stays on the 1.0 line (v0.*, v1.*), appcast.json never names an Odin build, and
appcast-v2.json names one only when it is marked "everyone". Every Odin release is tagged
odin-vX.Y.Z, which Homebrew's 1.0 cask ignores. The nightly feed must offer 0.12 or later, or a Mac
on the nightly channel before 0.12 never reaches Diri 2, and never a Diri 2 row itself. Homebrew's
cask is a warning, because Homebrew merges it, not us. No Odin file uses a name of the 1.0 line.
See docs/cutover.md, "Release channels". Reads only; publishes nothing.

usage: check_release_channels.py [--tag TAG] [--asset NAME ...] [--v2-feed FILE] [--beta-feed FILE]
       check_release_channels.py --self-test
env:   DIRI_CHANNELS_DIR  read latest.json, appcast.json, appcast-v2.json, appcast-diri2-beta.json,
                          nightly.json and cask.rb from this folder instead of GitHub (rehearsals and the self-test)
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
CASK_URL = "https://raw.githubusercontent.com/Homebrew/homebrew-cask/HEAD/Casks/d/diri.rb"
# What a 1.0 client looks for in the latest release.
NEEDED_IN_LATEST = ("appcast.json", "linux-release.json")
INTEL = "x86_64"


def fetch(name, url):
    """The JSON behind `url`, or None when it does not exist."""
    folder = os.environ.get("DIRI_CHANNELS_DIR")
    if folder:
        path = os.path.join(folder, name)
        return json.load(open(path, encoding="utf-8")) if os.path.exists(path) else None
    headers = {"User-Agent": "diri-release-check"}
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if token and url.startswith("https://api.github.com/"):  # 60 requests an hour without one
        headers["Authorization"] = f"Bearer {token}"
    request = urllib.request.Request(url, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=30) as reply:
            return json.load(reply)
    except urllib.error.HTTPError as error:
        if error.code == 404:
            return None
        raise


def cask_text():
    folder = os.environ.get("DIRI_CHANNELS_DIR")
    if folder:
        path = os.path.join(folder, "cask.rb")
        return open(path, encoding="utf-8").read() if os.path.exists(path) else ""
    request = urllib.request.Request(CASK_URL, headers={"User-Agent": "diri-release-check"})
    with urllib.request.urlopen(request, timeout=30) as reply:
        return reply.read().decode()


def cask_takes_odin(text):
    """Whether the cask would take a v2 tag for a new version of the universal 1.0 download."""
    if "on_arm" in text:  # the split cask: only the Intel side may not see v2
        text = text[text.index("on_intel"):] if "on_intel" in text else ""
    return any(re.search(pattern, "v2.0.0") for pattern in re.findall(r"regex\(/(.+?)/i?\)", text))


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
            if not row.get("architectures"):
                problems.append(f"{name} row {version} must list its architectures")
            if row.get("everyone") is not True:
                problems.append(f'{name} row {version} is not marked "everyone"; a pilot build belongs in appcast-diri2-beta.json')
            if f"/{REPO}/releases/download/odin-v{version}/diri-" not in row.get("url", ""):
                problems.append(f"{name} row {version} must point at odin-v{version}/diri-*.zip")


def check_beta_feed(feed, problems, name="appcast-diri2-beta.json"):
    """Only people who picked the channel read it. Empty is fine: nothing is offered."""
    for row in feed.get("releases", []):
        version = row.get("version")
        if (major(version) or 0) < 2:
            problems.append(f"{name} offers {version}: that channel already gets 1.0 builds from the stable feed")
            continue
        if not re.fullmatch(r"[0-9a-f]{64}", str(row.get("sha256"))) or not row.get("size") or not row.get("architectures"):
            problems.append(f"{name} row {version} needs size, sha256 and architectures")
        if not re.search(rf"/{REPO}/releases/download/(odin-)?v{re.escape(str(version))}/diri-", row.get("url", "")):
            problems.append(f"{name} row {version} must point at odin-v{version}/diri-*.zip")


def check_nightly_feed(feed, problems):
    """Before 0.12 the nightly channel reads only this feed (0.12 also takes Diri 2 from appcast-v2.json)."""
    rows = (feed or {}).get("releases", [])
    if not rows:
        problems.append("the nightly feed is missing or empty: Macs on the nightly channel before 0.12 never reach Diri 2")
        return
    for row in rows:
        if (major(row.get("version")) or 0) >= 2:
            problems.append(f"the nightly feed offers {row.get('version')}: apps before 0.12 would try to install Diri 2 from it")
    if not any(re.fullmatch(r"(0\.(1[2-9]|[2-9]\d)|1\.\d+)\.\d+", str(row.get("version"))) for row in rows):
        problems.append("the nightly feed has no 1.0 release from 0.12 on: Macs on the nightly channel before 0.12 never "
                        "reach Diri 2 (appcast.py nightly-bridge)")


def check_plan(tag, assets, problems):
    if tag:
        # Never v2.x.y: Homebrew's cask reads any vX.Y.Z tag as a new 1.0 version (docs/cutover.md, rule 2).
        if not re.fullmatch(r"odin-v([2-9]|[1-9]\d+)\.\d+\.\d+", tag):
            problems.append(f"tag {tag} must be odin-v2.0.0 or later, for the pilot and for everyone")
    for asset in assets:
        if asset in NEEDED_IN_LATEST or "universal" in asset:
            problems.append(f"file name {asset} belongs to the 1.0 line")


def run(tag, assets, planned, planned_beta=None):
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
    beta = fetch("appcast-diri2-beta.json", f"https://github.com/{REPO}/releases/download/updates/appcast-diri2-beta.json")
    if beta is not None:
        check_beta_feed(beta, problems)
    if planned_beta:
        check_beta_feed(json.load(open(planned_beta, encoding="utf-8")), problems)
    check_nightly_feed(fetch("nightly.json", f"https://github.com/{REPO}/releases/download/nightly/appcast.json"), problems)
    check_plan(tag, assets, problems)
    return problems


def self_test():
    digest = "0" * 64
    old = {"version": "0.12.0", "url": "x", "size": 1, "sha256": digest}
    odin = {"version": "2.0.0", "size": 1, "sha256": digest, "architectures": ["arm64", "x86_64"], "everyone": True,
            "url": f"https://github.com/{REPO}/releases/download/odin-v2.0.0/diri-2.0.0-mac.zip"}
    pilot = {key: value for key, value in odin.items() if key != "everyone"}

    def beta(*rows):
        return {"appcast-v2.json": {"releases": [old]}, "appcast-diri2-beta.json": {"releases": list(rows)}}
    assets = [{"name": name} for name in NEEDED_IN_LATEST]
    good = {"latest.json": {"tag_name": "v0.12.0", "assets": assets},
            "appcast.json": {"releases": [old]},
            "appcast-v2.json": {"releases": [odin, old]},
            "nightly.json": {"releases": [old, {**old, "version": "0.10.2-nightly.1"}]}}
    cases = [
        ("the pilot", beta(pilot), "odin-v2.0.0", ["diri-2.0.0-mac.zip"], 0),
        ("the pilot withdrawn", beta(), None, [], 0),
        ("a pilot build in everyone's feed", {"appcast-v2.json": {"releases": [pilot, old]}}, None, [], 1),
        ("everyone's row on a v2 tag", {"appcast-v2.json": {"releases": [{**odin, "url": odin["url"].replace("/odin-v", "/v")}, old]}}, None, [], 1),
        ("a 1.0 build on the beta channel", beta({**old, "version": "0.12.1"}), None, [], 1),
        ("everyone", {}, "odin-v2.0.0", ["diri-2.0.0-mac.zip"], 0),
        ("no second feed yet", {"appcast-v2.json": None}, "odin-v2.0.0", [], 0),
        ("a v2 tag", {}, "v2.0.0", [], 1),
        ("Odin marked latest", {"latest.json": {"tag_name": "v2.0.0", "assets": assets}}, None, [], 1),
        ("latest without the Linux feed", {"latest.json": {"tag_name": "v0.12.0", "assets": assets[:1]}}, None, [], 1),
        ("Odin in the old feed", {"appcast.json": {"releases": [odin, old]}}, None, [], 1),
        ("second feed without 1.0's rows for Intel", {"appcast-v2.json": {"releases": [{**odin, "architectures": ["arm64"]}]}}, None, [], 1),
        ("Odin with no architectures", {"appcast-v2.json": {"releases": [{**odin, "architectures": None}, old]}}, None, [], 1),
        ("a tag of the 1.0 line", {}, "v1.9.0", [], 1),
        ("a 1.0 file name", {}, "odin-v2.0.0", ["diri-2.0.0-universal.dmg"], 1),
        ("nightly feed stops before 0.12", {"nightly.json": {"releases": [{**old, "version": "0.10.2-nightly.1"}]}}, None, [], 1),
        ("Diri 2 in the nightly feed", {"nightly.json": {"releases": [odin, old]}}, None, [], 1),
        ("no nightly feed", {"nightly.json": None}, None, [], 1),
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
    today = r'url "#{version}/diri-#{version}-universal.dmg" livecheck do regex(/^v?(\d+(?:\.\d+)+)$/i) end'
    split = r"on_arm do regex(/^v([2-9]\d*(?:\.\d+)+)$/i) end on_intel do regex(/^v([01](?:\.\d+)+)$/i) end"
    diri2 = r'url "odin-v#{version}/diri-#{version}-mac.dmg" livecheck do regex(/^odin-v(\d+(?:\.\d+)+)$/i) end'
    for title, text, expected in (("today's cask takes v2 tags", today, True), ("the split cask does not", split, False),
                                  ("the Diri 2 cask does not", diri2, False)):
        ok = cask_takes_odin(text) == expected
        failed += not ok
        print(("ok    " if ok else "FAIL  ") + title)
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(usage=__doc__)
    parser.add_argument("--tag")
    parser.add_argument("--asset", action="append", default=[])
    parser.add_argument("--v2-feed")
    parser.add_argument("--beta-feed")
    parser.add_argument("--self-test", action="store_true")
    options = parser.parse_args()
    if options.self_test:
        return self_test()
    try:
        problems = run(options.tag, options.asset, options.v2_feed, options.beta_feed)
    except (OSError, ValueError) as error:
        print(f"error: could not read the release channels: {error}", file=sys.stderr)
        return 2
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    try:
        if not (options.tag or "").startswith("odin-") and cask_takes_odin(cask_text()):
            print("warning: Homebrew's diri cask takes any vX.Y.Z tag for a new 1.0 version. Get the change in "
                  "packaging/homebrew/README.md merged before pushing a v2 tag", file=sys.stderr)
    except OSError as error:
        print(f"warning: could not read Homebrew's cask: {error}", file=sys.stderr)
    if not problems:
        print("==> Release channels are safe: latest is on the 1.0 line, and only the beta channel or an everyone row offers Odin")
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
