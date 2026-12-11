#!/usr/bin/env python3
"""The tests for a system, for -define:ODIN_TEST_NAMES: all but those of things it doesn't have yet.
usage: test_names.py linux|windows"""
import glob, os, re, sys

MISSING = "crash|favicon|phone_qr|ca_marks|remote_bootstrap_corrupt"  # crash reports, the browser, the pairing code, Core Animation, the remote helper's build
SHELL = ("#!/bin/", '"/bin/sh"', '"/bin/cat"')  # on Windows, files whose tests run a made-up agent written as a shell script
if sys.argv[1] == "windows": MISSING += "|d1|diri1"  # nor can a crash in one be caught there: it stops the rest
src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "src")
names, left = [], 0
for f in sorted(glob.glob(os.path.join(src, "*.odin"))):
    text = open(f, encoding="utf-8").read()
    shell = sys.argv[1] == "windows" and any(s in text for s in SHELL)
    for n in re.findall(r"^@\(test\)\s*\n(?:@.*\n)*(\w+) ::", text, re.M):
        if shell or re.match("test_(%s)" % MISSING, n): left += 1
        else: names.append(n)
print("%d tests, %d left out" % (len(names), left), file=sys.stderr)
print(",".join(names))
