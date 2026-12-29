"""Symbolicates Diri Odin crash reports. Run it through scripts/symbolicate.sh."""

import json
import os
import re
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOTS = [
    os.path.join(HERE, "..", "build", "symbols"),
    os.environ.get("DIRI_SYMBOLS_DIR", ""),
    os.path.expanduser("~/Library/Developer/diri-symbols"),
]
TEXT_BASE = 0x100000000


def find_symbols(uuid):
    for root in ROOTS:
        for name in (os.path.join("diri-odin.dSYM", "Contents", "Resources", "DWARF", "diri-odin"), "diri-odin.debug"):
            path = os.path.join(root, uuid, name)  # a Mac build's (dsym.sh); a Linux one's (linux_symbols.sh)
            if root and os.path.exists(path):
                return os.path.realpath(path)
    return None


def lookup(symbols, arch, offsets):
    """offset -> [innermost inlined call, ..., the function itself]"""
    out = {}
    if not offsets:
        return out
    if symbols.endswith(".debug"):
        return lookup_elf(symbols, offsets)
    args = ["xcrun", "llvm-symbolizer"]
    tool = subprocess.run(["xcrun", "-f", "llvm-symbolizer"], capture_output=True, text=True)
    if tool.returncode == 0:
        feed = "".join("0x%x\n" % (TEXT_BASE + o) for o in offsets)
        r = subprocess.run(args + ["--obj=" + symbols, "--inlines", "--functions=linkage", "--output-style=LLVM"],
                           input=feed, capture_output=True, text=True)
        for off, block in zip(offsets, r.stdout.strip("\n").split("\n\n")):
            lines = block.split("\n")
            out[off] = [(lines[i], lines[i + 1]) for i in range(0, len(lines) - 1, 2)]
        return out
    for off in offsets:
        r = subprocess.run(["atos", "-arch", arch, "-o", symbols, "-fullPath", "-i", "-l", hex(TEXT_BASE), hex(TEXT_BASE + off)],
                           capture_output=True, text=True)
        hits = []
        for line in r.stdout.strip().splitlines():
            m = re.match(r"(.*) \(in [^)]*\) \((.*)\)$", line)
            hits.append((m.group(1), m.group(2)) if m else (line, "?"))
        out[off] = hits
    return out


def lookup_elf(symbols, offsets):
    out, tool = {}, shutil.which("llvm-symbolizer")
    if tool:
        cmd = [tool, "--obj=" + symbols, "--inlines", "--functions=linkage", "--output-style=GNU", "--addresses"]
    else:  # binutils' own; one for another processor reads nothing
        cmd = [shutil.which("addr2line") or sys.exit("symbolicate: needs llvm-symbolizer or addr2line"), "-a", "-f", "-i", "-e", symbols]
    r = subprocess.run(cmd, input="".join("0x%x\n" % o for o in offsets), capture_output=True, text=True)
    at, fn = None, None
    for line in r.stdout.splitlines():
        if re.fullmatch(r"0x[0-9a-f]+", line):
            at, fn = int(line, 16), None
            out[at] = []
        elif fn is None:
            fn = line
        elif at is not None:
            out[at].append((fn, re.sub(r" \(discriminator \d+\)$", "", line)))
            fn = None
    return {o: hits for o, hits in out.items() if hits and hits[0][0] != "??"}


def short(where):
    m = re.match(r"(.*?):(\d+)(?::\d+)?$", where)
    if not m or m.group(1) == "??":
        return ""
    path = m.group(1)
    for mark in ("/diri-odin/", "/libexec/"):
        if mark in path:
            path = path.split(mark, 1)[1]
            break
    return "%s:%s" % (path.lstrip("/"), m.group(2))


def print_frames(title, frames, symbols, arch, returns_only=False):
    own = {}
    for i, f in enumerate(frames):
        m = re.match(r"diri-odin\+0x([0-9a-f]+)(\??)$", f)
        if m:  # a return address points after the call
            own[i] = int(m.group(1), 16) - (0 if i == 0 and not returns_only else 1)
    names = lookup(symbols, arch, sorted(set(own.values()))) if symbols else {}
    print(title)
    for i, f in enumerate(frames):
        hits = names.get(own.get(i), [])
        if not hits:
            print("  %3d  %s" % (i, f))
            continue
        for j, (fn, where) in enumerate(hits):
            note = "  (inlined)" if j < len(hits) - 1 else ""
            print("  %3s  %-48s %s%s" % (i if j == 0 else "", fn, short(where), note))


def show(record):
    f = record["f"] if isinstance(record.get("f"), dict) else record.get("fields", {})
    uuid = f.get("uuid", "")
    arch = "x86_64" if record.get("arch") == "x86_64" else "arm64"
    symbols = find_symbols(uuid) if re.fullmatch(r"[0-9A-F-]{36}", uuid) else None
    facts = []
    for key in ("signal", "reason", "location", "objc_exception", "null_pointer", "ms", "surface", "uptime_s", "count", "app_version", "build", "uuid"):
        if key in f:
            facts.append("%s=%s" % (key, f[key]))
    print("%s  %s  %s" % (record.get("k") or record.get("kind"), f.get("role", record.get("p", "")), " ".join(facts)))
    if not symbols:
        print("  no symbols for build %s in: %s" % (uuid or "?", ", ".join(r for r in ROOTS if r)))
    if f.get("exception_frames"):
        print_frames("Exception thrown at:", f["exception_frames"], symbols, arch, True)
    stack = f.get("frames") or f.get("stack") or []
    main = " (main)" if f.get("main_thread") else ""
    print_frames(("Hung thread%s:" if "stack" in f else "Crashed thread%s:") % main, stack, symbols, arch)
    for i, t in enumerate(f.get("threads", [])):
        if isinstance(t, list):
            print_frames("Thread %d:" % (i + 1), t, symbols, arch)
    print()


SIGNALS = {4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 8: "SIGFPE", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS"}


def from_file(text):
    """A report as crash_capture.m or plat_crash.c wrote it, in the shape of the record sent for it."""
    kv, images, threads, thrown = {}, [], [], []
    for line in text.splitlines():
        key, _, val = line.partition(" ")
        if key == "thread":
            threads.append((val, []))
        elif key == "f" and threads:
            threads[-1][1].append((key, int(val, 16)))
        elif key == "skip" and threads:
            threads[-1][1].append(("skip", int(val)))
        elif key == "x":
            thrown.append(("x", int(val, 16)))
        elif key == "image":
            base, size, uuid, name = val.split(" ", 3)
            images.append((int(base, 16), int(size, 16), uuid, name))
        else:
            kv[key] = val

    def name(i, f):
        kind, addr = f
        if kind == "skip":
            return "... %d more" % addr
        probe = addr if (i == 0 and kind == "f") or addr == 0 else addr - 1
        for base, size, _, nm in images:
            if base <= probe < base + size:
                return "%s+0x%x" % (nm, addr - base)
        return "0x0" if addr < 65536 else "unknown"

    stacks = [(title, [name(i, f) for i, f in enumerate(fr)]) for title, fr in threads]
    hang = kv.get("what") == "hang"
    f = {"role": kv.get("kind"), "app_version": kv.get("version", ""), "build": kv.get("build", ""),
         "uuid": images[0][2] if images else "", "main_thread": bool(stacks) and stacks[0][0].endswith("main"),
         "uptime_s": (int(kv.get("time", 0)) - int(kv.get("start", 0))) // 1000}
    if hang:
        f["ms"] = int(kv.get("hang_ms", 0))
    else:
        f["signal"] = SIGNALS.get(int(kv.get("signal", 0)), kv.get("signal"))
        if "loc" in kv:
            f["location"], _, f["reason"] = kv["loc"].partition(" ")
        if "exception" in kv:
            f["objc_exception"] = kv["exception"]
            f["exception_frames"] = [name(1, x) for x in thrown]
    f["stack" if hang else "frames"] = stacks[0][1] if stacks else []
    f["threads"] = [s[1] for s in stacks[1:]]
    return {"k": "ui.stall" if hang else "crash.report", "arch": kv.get("arch"), "f": f}


def records(value):
    if isinstance(value, list):
        for v in value:
            yield from records(v)
    elif isinstance(value, dict):
        f = value.get("f") if isinstance(value.get("f"), dict) else value.get("fields")
        if isinstance(f, dict) and ("frames" in f or "stack" in f):
            yield value
        else:
            for key in ("records", "incidents"):
                yield from records(value.get(key, []))


def main():
    path = sys.argv[1]
    text = sys.stdin.read() if path == "-" else open(path, encoding="utf-8", errors="replace").read()
    if text.startswith("diri-crash "):
        return show(from_file(text))
    try:
        found = list(records(json.loads(text)))
    except ValueError:
        found = []
        for line in text.splitlines():
            if line.strip():
                found += records(json.loads(line))
    if not found:
        sys.exit("symbolicate: no crash or hang report in %s" % path)
    for r in found:
        show(r)


main()
