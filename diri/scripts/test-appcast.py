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
    odin = {**row("2.0.0"), "url": f"{BASE}/v2.0.0/diri-2.0.0-arm64.zip"}
    feed(first, odin, row("0.12.0"))
    refused("not a universal archive", "check-v1", first, "--zip", universal)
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
    ok(*add, "arm64")
    refused("no x86_64 code", *add, "arm64,x86_64")
    refused("release asset", *add, "arm64", "--url", "https://example.test/diri-2.0.0.zip")
    assert json.loads(second.read_text())["releases"][0]["size"] == arm.stat().st_size

    # Later 1.0 releases neither drop the successor nor are dropped by it.
    feed(first, *(row(f"0.12.{patch}") for patch in range(7, 2, -1)))
    ok("sync-v2", second, first)
    assert versions() == ["2.0.0", "0.12.7", "0.12.6", "0.12.5", "0.12.4", "0.12.3"]
    for patch in range(1, 7):
        ok(*add, "arm64", "--version", f"2.0.{patch}")
    assert versions()[:5] == ["2.0.6", "2.0.5", "2.0.4", "2.0.3", "2.0.2"]
    assert "0.12.3" in versions()
    feed(first, row("2.0.6"))
    refused("both feeds", "sync-v2", second, first)
    second.write_text("{")
    refused("did not parse", "sync-v2", second, first)

print("appcast regression test passed")
