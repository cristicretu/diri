#!/usr/bin/env python3
"""Finds the lines that move a large struct or array as one value, which LLVM takes apart field by
field: `a, b = b, a` and `a, b = c, d` on a few kilobytes. One such line in a test once took 285 s of
every build. One assignment per line copies memory instead; swap_big (src/swap_big.odin) swaps.
usage: big_copies.py   (from anywhere; compiles the app and its tests to LLVM IR, links nothing)"""
import collections, glob, os, re, subprocess, sys, tempfile

LIMIT = 1000  # fields in one value; those below cost well under a second

os.chdir(os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
with tempfile.TemporaryDirectory() as out:
    r = subprocess.run(["odin", "test", "src", "-build-mode:llvm", "-o:minimal", "-use-single-module", "-out:" + out], capture_output=True, text=True)
    files = glob.glob(out + "/*.ll")
    if r.returncode or not files: sys.exit("odin made no IR:\n" + r.stderr[-3000:])
    lines = [l for f in files for l in open(f, errors="replace")]

NAME = r'%(?:"[^"]+"|[\w.$-]+)'
types = {m.group(1): m.group(2) for m in (re.match(r"(%s) = type (.*)" % NAME, l) for l in lines if l.startswith("%")) if m}
counted = {}


def fields(t):
    """How many single values a type holds."""
    t = t.strip()
    if t in counted: return counted[t]
    n, counted[t] = 1, 1
    if t.startswith("%"): n = fields(types[t]) if t in types else 1
    elif t.startswith("["):
        m = re.match(r"\[(\d+) x (.*)\]$", t)
        if m: n = int(m.group(1)) * fields(m.group(2))
    elif t.startswith(("{", "<{")):
        parts, depth, quoted, at = [], 0, False, ""
        for c in t.strip("<>")[1:-1]:
            if c == '"': quoted = not quoted
            if not quoted:
                depth += (c in "[{<(") - (c in "]}>)")
                if c == "," and depth == 0: parts.append(at); at = ""; continue
            at += c
        n = sum(fields(p) for p in parts + [at] if p.strip())
    counted[t] = n
    return n


found, proc = collections.Counter(), ""
moves = re.compile(r"(?:= load|^\s+store) (%s|\[.*?\](?=[ ,]))" % NAME)
for l in lines:
    if l.startswith("define"):
        m = re.search(r'@("[^"]+"|[\w.$-]+)\(', l); proc = m.group(1).strip('"') if m else "?"
    elif " load " in l or " store " in l:
        m = moves.search(l)
        if m and fields(m.group(1)) >= LIMIT: found[(proc, m.group(1))] = fields(m.group(1))
for (proc, t), n in found.most_common():
    print(("::error::" if os.environ.get("GITHUB_ACTIONS") else "") + "%s moves %s as one value of %d fields: give each assignment a line of its own, or use swap_big" % (proc, t, n))
print("%d large values moved whole" % len(found))
sys.exit(bool(found))
