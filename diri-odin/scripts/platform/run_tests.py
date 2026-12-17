#!/usr/bin/env python3
"""Runs the tests a system has the features for, in groups, so one that hangs or crashes doesn't
hold up the rest: such a group is run again one test at a time, which names the culprit.
usage: run_tests.py BINARY linux|windows"""
import glob, os, re, subprocess, sys, tempfile

MISSING = "test_(d1|diri1|crash|favicon|phone_qr|ca_marks)|(update_)?wave_test_run"  # Diri 1.0, crash reports, the browser, the pairing code, Core Animation, the wave (Metal only: elsewhere diri_os_wave_lost ends it at once and the app shows)
HELPER = ("fixture_make(", "storm_make(", "mt_host(")  # files whose tests need the remote helper built for every system (host/build.sh)
POSIX = ("test_accounts_claude_store_with_fake_home", "test_accounts_codex_switch_swaps_auth_file", "test_composer_attachment_rejects_root_and_parses_paths")  # on Windows: file modes, /etc/hosts (and the phone, which needs both)
SHELL = ("#!/bin/", '"/bin/sh"', '"/bin/cat"')  # on Windows, files whose tests run a made-up agent written as a shell script

sys.stdout.reconfigure(encoding="utf-8", errors="replace")  # Windows: a test's "✕" ended the whole run
binary, system = os.path.abspath(sys.argv[1]), sys.argv[2]
src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "src")
names, left = [], 0
for f in sorted(glob.glob(os.path.join(src, "*.odin"))):
    text = open(f, encoding="utf-8").read()
    skip = any(s in text for s in HELPER + (SHELL if system == "windows" else ()))
    for n in re.findall(r"^@\(test\)\s*\n(?:@.*\n)*(\w+) ::", text, re.M):
        if skip or re.match(MISSING, n) or (system == "windows" and (n in POSIX or n.startswith("test_phone_"))): left += 1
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


def ok(code, out):
    if code == 0: return True
    if code is None and re.search(r"(All tests were|The test was) successful", out): stuck.append(1); return True  # it passed, then didn't end
    return False


if sys.argv[3:] == ["names"]: print(",".join(names)); sys.exit(0)
import time
for probe, how in ((["-help"], "file"), (["-help"], "inherit"), (["-help"], "pipe"), (["-tests:test_agent_events_parse"], "file")):  # how the program starts, and how long one quick test takes
    t0 = time.time()
    with tempfile.TemporaryFile() as f:
        io = {"file": dict(stdout=f, stderr=f, stdin=subprocess.DEVNULL), "inherit": {}, "pipe": dict(stdout=subprocess.PIPE, stderr=subprocess.STDOUT)}[how]
        p = subprocess.Popen([binary] + probe, **io)
        try: got, code = (p.communicate(timeout=15)[0] or b"") if how == "pipe" else b"", p.wait(15)
        except subprocess.TimeoutExpired: got, code = b"", None; p.kill(); p.wait()
        f.seek(0)
        got += f.read()
        print("probe %s via %s: exit %s after %.1f s; %s" % (probe[0], how, code, time.time() - t0, got.decode("utf-8", "replace")[-300:].replace("\n", " | ")), flush=True)
passed, failed, stuck = 0, [], []
for i in range(0, len(names), 60):
    group = names[i:i + 60]
    code, out = run(group, 120)
    if ok(code, out): passed += len(group); continue
    if code is None: print("group %d hung; its output ends:\n%s" % (i // 60, "\n".join("     " + l[:200] for l in out.splitlines()[-6:])), flush=True)
    for n in group:
        code, out = run([n], 45)
        if ok(code, out): passed += 1; continue
        failed.append(n)
        print("FAIL", n, "(hung)" if code is None else "(exit %d)" % code)
        print("\n".join("     " + l[:300] for l in out.splitlines() if "ERROR" in l or "FATAL" in l or "panic" in l.lower())[:2500], flush=True)
        if code is None and len(failed) > 3 and all(f in failed for f in group[:4]): print("every test hangs: stopping"); sys.exit(1)
print("%d passed, %d failed, %d left out%s" % (passed, len(failed), left, ", and %d runs passed but did not end" % len(stuck) if stuck else ""))
sys.exit(bool(failed or stuck))
