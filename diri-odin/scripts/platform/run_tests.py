#!/usr/bin/env python3
"""Runs the tests a system has the features for, in groups, so one that hangs or crashes doesn't
hold up the rest: such a group is run again one test at a time, which names the culprit.
usage: run_tests.py BINARY linux|windows"""
import glob, os, re, subprocess, sys, tempfile

MISSING = "test_(d1|diri1|crash|favicon|phone_qr|ca_marks)|wave_test_run"  # Diri 1.0, crash reports, the browser, the pairing code, Core Animation
HELPER = ("fixture_make(", "storm_make(")  # files whose tests need the remote helper built for every system (host/build.sh)
SHELL = ("#!/bin/", '"/bin/sh"', '"/bin/cat"')  # on Windows, files whose tests run a made-up agent written as a shell script

binary, system = os.path.abspath(sys.argv[1]), sys.argv[2]
src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "src")
names, left = [], 0
for f in sorted(glob.glob(os.path.join(src, "*.odin"))):
    text = open(f, encoding="utf-8").read()
    skip = any(s in text for s in HELPER + (SHELL if system == "windows" else ()))
    for n in re.findall(r"^@\(test\)\s*\n(?:@.*\n)*(\w+) ::", text, re.M):
        if skip or re.match(MISSING, n): left += 1
        else: names.append(n)


def run(tests, limit):
    """(exit code or None when it hung, output)"""
    with tempfile.TemporaryFile() as out:  # a file: a child left behind would keep a pipe open
        p = subprocess.Popen([binary, "-tests:" + ",".join(tests)], stdout=out, stderr=out, stdin=subprocess.DEVNULL, start_new_session=system != "windows")
        try: code = p.wait(limit)
        except subprocess.TimeoutExpired:
            code = None
            if system == "windows": subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)], capture_output=True)
            else: os.killpg(p.pid, 9)
            p.wait()
        out.seek(0)
        return code, out.read().decode("utf-8", "replace")


passed, failed = 0, []
for i in range(0, len(names), 60):
    group = names[i:i + 60]
    code, out = run(group, 120)
    if code == 0 and "All tests were successful" in out: passed += len(group); continue
    for n in group:
        code, out = run([n], 45)
        if code == 0: passed += 1; continue
        failed.append(n)
        print("FAIL", n, "(hung)" if code is None else "(exit %d)" % code)
        print("\n".join("     " + l[:300] for l in out.splitlines() if "ERROR" in l or "FATAL" in l or "panic" in l.lower())[:2500], flush=True)
print("%d passed, %d failed, %d left out" % (passed, len(failed), left))
sys.exit(bool(failed))
