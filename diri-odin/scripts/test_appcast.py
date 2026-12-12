#!/usr/bin/env python3
"""Regression test for appcast.py: what each feed may list, and what it keeps."""
import json
import pathlib
import struct
import subprocess
import sys
import tempfile
import zipfile

SCRIPT = pathlib.Path(__file__).with_name("appcast.py")
ARM64, X86_64 = 0x0100000C, 0x01000007
BASE = "https://github.com/example/diri/releases/download"


def macho(*cpus):
    if len(cpus) == 1:
        return struct.pack("<II", 0xFEEDFACF, cpus[0]) + bytes(64)
    return struct.pack(">II", 0xCAFEBABE, len(cpus)) + b"".join(struct.pack(">5I", cpu, 0, 0, 0, 0) for cpu in cpus)


def run(*arguments):
    return subprocess.run([sys.executable, SCRIPT, *map(str, arguments)], capture_output=True, text=True)


def ok(*arguments):
    result = run(*arguments)
    assert result.returncode == 0, result.stderr


def refused(reason, *arguments):
    result = run(*arguments)
    assert result.returncode != 0 and reason in result.stderr, (reason, result)


def row(version, **extra):
    return {"version": version, "url": f"{BASE}/v{version}/diri-{version}-universal.zip", "size": 1, **extra}


with tempfile.TemporaryDirectory() as directory:
    root = pathlib.Path(directory)
    first, second = root / "appcast.json", root / "appcast-v2.json"

    def archive(name, **files):
        path = root / name
        with zipfile.ZipFile(path, "w") as bundle:
            for file, data in files.items():
                bundle.writestr(f"diri.app/Contents/{file.replace('__', '/')}", data)
        return path

    def feed(path, *rows):
        path.write_text(json.dumps({"feed_version": 1, "releases": list(rows)}))

    def versions():
        return [release["version"] for release in json.loads(second.read_text())["releases"]]

    both = macho(X86_64, ARM64)
    universal = archive("diri-0.12.0-universal.zip", MacOS__diri=both, Resources__bin__tool=both, Resources__bin__n=b"{}")

    # The first feed: universal rows, and a universal bundle behind them.
    feed(first, row("0.12.0"), row("0.11.6"))
    ok("check-v1", first, "--zip", universal)
    feed(first, row("0.12.0", architectures=["arm64", "x86_64"]))
    ok("check-v1", first, "--zip", universal)
    for architectures in (["arm64"], ["x86_64"], []):
        feed(first, row("0.12.0"), row("0.11.6", architectures=architectures))
        refused("0.11.6 is for", "check-v1", first, "--zip", universal)
    odin = {**row("2.0.0"), "url": f"{BASE}/odin-v2.0.0/diri-2.0.0-arm64.zip"}
    feed(first, {**odin, "version": "0.12.1"}, row("0.12.0"))
    refused("not a universal archive", "check-v1", first, "--zip", universal)
    # Not even a universal one: those apps know no channel that would stop it.
    feed(first, row("2.0.0"), row("0.12.0"))
    refused("2.0.0 is Diri 2", "check-v1", first, "--zip", universal)
    feed(first, row("0.11.6"))
    refused("does not list", "check-v1", first, "--zip", universal)
    feed(first, row("0.12.0"))
    for files in (
        {"MacOS__diri": macho(ARM64), "Resources__bin__tool": both},
        {"MacOS__diri": both, "Resources__bin__tool": macho(ARM64)},
    ):
        thin = archive("diri-0.12.0-universal.zip", **files)
        refused("no x86_64 code", "check-v1", first, "--zip", thin)
    refused("no app executable", "check-v1", first, "--zip", archive("diri-0.12.0-universal.zip", Info=b"x"))

    # The second feed starts as the first, then keeps its own rows.
    feed(first, row("0.12.0"), row("0.11.6"))
    ok("sync-v2", second, first)
    assert versions() == ["0.12.0", "0.11.6"]
    assert all(r["architectures"] == ["arm64", "x86_64"] for r in json.loads(second.read_text())["releases"])
    arm = archive("diri-2.0.0-arm64.zip", **{"MacOS__diri-odin": macho(ARM64)})
    add = ["add-v2", second, "--version", "2.0.0", "--zip", arm, "--url", odin["url"], "--architectures"]
    refused("use add-beta", *add, "arm64")
    assert versions() == ["0.12.0", "0.11.6"]
    ok(*add, "arm64", "--everyone")
    assert json.loads(second.read_text())["releases"][0]["everyone"] is True
    refused("no x86_64 code", *add, "arm64,x86_64", "--everyone")
    refused("release asset", *add, "arm64", "--everyone", "--url", "https://example.test/diri-2.0.0.zip")
    # A v2 tag is never pushed: Homebrew's cask would read it as a 1.0 version (docs/cutover.md, rule 2).
    refused("odin-v<version>", *add, "arm64", "--everyone", "--url", f"{BASE}/v2.0.0/diri-2.0.0-arm64.zip")
    assert json.loads(second.read_text())["releases"][0]["size"] == arm.stat().st_size

    # Later 1.0 releases neither drop the successor nor are dropped by it.
    feed(first, *(row(f"0.12.{patch}") for patch in range(7, 2, -1)))
    ok("sync-v2", second, first)
    assert versions() == ["2.0.0", "0.12.7", "0.12.6", "0.12.5", "0.12.4", "0.12.3"]
    for patch in range(1, 7):
        ok(*add, "arm64", "--everyone", "--version", f"2.0.{patch}")
    assert versions()[:5] == ["2.0.6", "2.0.5", "2.0.4", "2.0.3", "2.0.2"]
    assert "0.12.3" in versions()
    feed(first, row("2.0.6"))
    refused("both feeds", "sync-v2", second, first)
    second.write_text("{")
    refused("did not parse", "sync-v2", second, first)

    # The beta feed starts from nothing, holds Diri 2 only, and can be emptied.
    beta = root / "appcast-diri2-beta.json"
    pilot = archive("diri-2.0.0-universal.zip", MacOS__diri=both)
    url = f"{BASE}/odin-v2.0.0/diri-2.0.0-universal.zip"

    def add_beta(version, *more):
        return ["add-beta", beta, "--version", version, "--zip", pilot, "--url", url,
                "--architectures", "arm64,x86_64", *more]

    offered = lambda: [release["version"] for release in json.loads(beta.read_text())["releases"]]
    refused("is not Diri 2", *add_beta("0.12.1"))
    refused("release asset", *add_beta("2.0.0", "--url", "https://example.test/diri-2.0.0.zip"))
    assert not beta.exists()
    ok(*add_beta("2.0.0"))
    ok(*add_beta("2.0.1"))
    ok(*add_beta("2.0.1"))
    assert offered() == ["2.0.1", "2.0.0"]
    refused("does not offer", "withdraw-beta", beta, "--version", "2.0.9")
    ok("withdraw-beta", beta, "--version", "2.0.1")
    assert offered() == ["2.0.0"]
    ok("withdraw-beta", beta)
    assert offered() == []
    ok(*add_beta("2.0.2"))
    assert offered() == ["2.0.2"]

    # The nightly feed gets the newest 1.0 release, so nightly Macs before 0.12 reach 0.12.
    nightly = root / "nightly-appcast.json"
    stuck = {"version": "0.10.2-nightly.202610251604", "url": f"{BASE}/nightly/diri-0.10.2-nightly.1-universal.zip", "size": 1}
    nightly_versions = lambda: [release["version"] for release in json.loads(nightly.read_text())["releases"]]
    feed(nightly, stuck)
    feed(first, row("0.11.6"), row("0.12.0"))
    ok("nightly-bridge", nightly, first)
    assert nightly_versions() == ["0.12.0", stuck["version"]]
    ok("nightly-bridge", nightly, first)
    assert nightly_versions() == ["0.12.0", stuck["version"]]
    feed(first, row("0.11.6"))
    feed(nightly, stuck)
    refused("only 0.12 or later", "nightly-bridge", nightly, first)
    feed(first, {**row("0.12.0"), "url": f"{BASE}/v0.12.0/diri-0.12.0-arm64.zip"})
    refused("not a universal 1.0 archive", "nightly-bridge", nightly, first)
    feed(first, row("0.12.0"))
    feed(nightly, stuck, {**odin, "everyone": True})
    refused("does not belong in the nightly feed", "nightly-bridge", nightly, first)

print("appcast regression test passed")
