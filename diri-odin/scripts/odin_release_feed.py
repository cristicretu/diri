#!/usr/bin/env python3
"""Writes odin-release.json and SHA256SUMS-linux-windows for the Linux and Windows packages in DIR.

    scripts/odin_release_feed.py --version 2.0.1 --tag odin-v2.0.1 DIR

odin-release.json is what Linux and Windows copies of Diri read to find an update
(src/updater_desktop.odin). Every release gets its own; it reaches people only when the maintainer
copies it to the odin-latest release (docs/releasing.md). It refuses a set that is missing a package.
"""

import argparse
import hashlib
import json
import os
import re
import sys

REPO = "cristicretu/diri"
EXPECTED = [  # file name pattern -> (os, arch, format)
    ("diri_{v}_x86_64.AppImage", "linux", "x86_64", "appimage"),
    ("diri_{v}_amd64.deb", "linux", "x86_64", "deb"),
    ("diri_{v}_aarch64.AppImage", "linux", "aarch64", "appimage"),
    ("diri_{v}_arm64.deb", "linux", "aarch64", "deb"),
    ("diri-{v}-windows-x86_64-setup.exe", "windows", "x86_64", "setup"),
    ("diri-{v}-windows-x86_64.zip", "windows", "x86_64", "zip"),
]


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--version", required=True)
    ap.add_argument("--tag", required=True)
    ap.add_argument("dir")
    a = ap.parse_args()
    if not re.fullmatch(r"\d+\.\d+\.\d+(-[0-9A-Za-z.]+)?", a.version):
        sys.exit(f"bad version {a.version!r}")
    if not re.fullmatch(r"[0-9A-Za-z._-]+", a.tag):
        sys.exit(f"bad tag {a.tag!r}")
    builds, sums = [], []
    for pattern, os_name, arch, fmt in EXPECTED:
        name = pattern.format(v=a.version)
        path = os.path.join(a.dir, name)
        if not os.path.isfile(path):
            sys.exit(f"missing {name}")
        digest = sha256(path)
        sums.append(f"{digest}  {name}\n")
        builds.append({
            "os": os_name, "arch": arch, "format": fmt, "file": name,
            "url": f"https://github.com/{REPO}/releases/download/{a.tag}/{name}",
            "sha256": digest, "size": os.path.getsize(path),
        })
    feed = {
        "schema": 1, "product": "diri", "version": a.version, "tag": a.tag,
        "page": f"https://github.com/{REPO}/releases/tag/{a.tag}",
        "builds": builds,
    }
    with open(os.path.join(a.dir, "odin-release.json"), "w") as f:
        json.dump(feed, f, indent=2)
        f.write("\n")
    with open(os.path.join(a.dir, "SHA256SUMS-linux-windows"), "w") as f:
        f.writelines(sums)
    print(json.dumps(feed, indent=2))


if __name__ == "__main__":
    main()
