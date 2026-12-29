#!/usr/bin/env python3
"""Runs the tests a system has the features for, in groups side by side, each in a process and a HOME
of its own. What fails in a group is run again alone: failing twice fails the run, passing alone is
reported as flaky. A group that hangs, crashes or never ends is run again whole; twice fails the run, and
then its tests run one at a time, which may name the culprit.
usage: run_tests.py BINARY macos|linux|windows [names]"""
import concurrent.futures, glob, itertools, os, re, shutil, subprocess, sys, tempfile, time

MISSING = "test_(d1|diri1|%sfavicon|phone_qr|ca_marks)|(update_)?wave_test_run" % ("" if sys.argv[2] == "linux" else "crash|")  # Diri 1.0, crash reports (Windows), the browser, the pairing code, Core Animation, the wave (Metal only: elsewhere diri_os_wave_lost ends it at once and the app shows)
HELPER = ("fixture_make(", "storm_make(", "mt_host(")  # files whose tests need the remote helper built for every system (host/build.sh)
POSIX = ("test_accounts_claude_store_with_fake_home", "test_accounts_codex_switch_swaps_auth_file", "test_composer_attachment_rejects_root_and_parses_paths")  # on Windows: file modes, /etc/hosts (and the phone, which needs both)
SHELL = ("#!/bin/", '"/bin/sh"', '"/bin/cat"')  # on Windows, files whose tests run a made-up agent written as a shell script
GROUP = 40

sys.stdout.reconfigure(encoding="utf-8", errors="replace")  # Windows: a test's "✕" ended the whole run
binary, system = os.path.abspath(sys.argv[1]), sys.argv[2]
here = os.path.dirname(os.path.abspath(__file__))
src = os.path.join(here, "..", "..", "src")
OS = {"macos": "Darwin", "linux": "Linux", "windows": "Windows"}[system]


def built(text):  # the source without the `when ODIN_OS …` blocks this system leaves out
    return re.sub(r"^when ODIN_OS ([!=])= \.(\w+) \{\n(.*?)^\}", lambda m: m.group(3) if (m.group(2) == OS) == (m.group(1) == "=") else "", text, flags=re.M | re.S)


def windows(text):  # and without the tests that end at once there: their shell scripts are never run
    return re.sub(r"^\w+ :: proc\([^)\n]*\) \{\n\twhen ODIN_OS == \.Windows do return\b.*?^\}", "", text, flags=re.M | re.S)


TIMED = re.compile(r"perf_gate|perf_median\(|idle_probe_run\(")  # a test that measures itself: it runs after the others, alone
names, left, timed = [], 0, set()
for f in sorted(glob.glob(os.path.join(src, "*.odin"))):
    text = open(f, encoding="utf-8").read()
    skip = system != "macos" and any(s in text for s in HELPER) or system == "windows" and any(s in windows(text) for s in SHELL)
    for n in re.findall(r"^\s*@\(test\)\s*\n(?:\s*@.*\n)*\s*(\w+) ::", built(text), re.M):
        if skip or (system != "macos" and re.match(MISSING, n)) or (system == "windows" and (n in POSIX or n.startswith("test_phone_"))): left += 1
        else:
            names.append(n)
            at = text.index(n + " ::")
            if TIMED.search(text, at, text.find("\n}", at)): timed.add(n)
if sys.argv[3:] == ["names"]: print(",".join(names)); sys.exit(0)

# Tests known to fail on this system, one per line with the reason. They still run, and one that passes is named.
known = set()
listed = os.path.join(here, "known_failures_%s.txt" % system)
if os.path.exists(listed):
    known = {l.split("#")[0].strip() for l in open(listed, encoding="utf-8")} - {""}
    gone = known - set(names)
    if gone: print("not a test any more, take it off %s: %s" % (os.path.basename(listed), ", ".join(sorted(gone)))); sys.exit(1)


PASSED = r"(All tests were|The test was) successful"


def read(path, size=0):  # the end of it, or all of it
    with open(path, "rb") as f:
        if size: f.seek(max(0, os.path.getsize(path) - size))
        return f.read().decode("utf-8", "replace")


def run(tests, limit):
    """(exit code, None when it hung or "stuck" when it passed and didn't end, output)"""
    env, home = dict(os.environ, DIRI_NO_PSO_SAVE="1"), tempfile.mkdtemp(prefix="dt")
    if system != "windows": env["HOME"] = home
    fd, log = tempfile.mkstemp(prefix="dt")  # a file: a child left behind would keep a pipe open
    # SIGPIPE stays ignored, as Python has it and as the app and its daemon do from the start.
    p = subprocess.Popen([binary, "-tests:" + ",".join(tests)], stdout=fd, stderr=fd, stdin=subprocess.DEVNULL, env=env, start_new_session=system != "windows", restore_signals=False)
    os.close(fd)
    end, done, code = time.time() + limit, 0, None
    while code is None and time.time() < end and not (done and time.time() > done + 10):
        try: code = p.wait(0.2)
        except subprocess.TimeoutExpired:
            if not done and re.search(PASSED, read(log, 400)): done = time.time()  # what is left is the way out
    if code is None:
        if system == "windows": subprocess.run(["taskkill", "/F", "/T", "/PID", str(p.pid)], capture_output=True)
        else: os.killpg(p.pid, 9)
        p.wait()
    text = read(log)
    shutil.rmtree(home, ignore_errors=True)
    try: os.remove(log)
    except OSError: pass  # Windows, when a child still holds it
    if code is None and re.search(PASSED, text): code = "stuck"
    return code, text


def errors(out): return "\n".join("     " + l[:300] for l in out.splitlines() if "ERROR" in l or "FATAL" in l or "panic" in l.lower())[:2500]
def note(kind, text): print(("::%s::%s" % (kind, text)) if os.environ.get("GITHUB_ACTIONS") else text, flush=True)


again, named, together, began = [], [], [], time.time()  # to run again; of those, the ones a group named; groups that fail only together
todo = [n for n in names if n not in known]
beside = [n for n in todo if n not in timed]
groups = [beside[i:i + GROUP] for i in range(0, len(beside), GROUP)]
timed = [n for n in todo if n in timed]
if system == "windows": os.makedirs("/tmp", exist_ok=True)  # TEST_TMP in platform.odin
workers = min(16, (os.cpu_count() or 2) * 2)  # they wait more than they work; one test at a time in each, as they share the app's state
with concurrent.futures.ThreadPoolExecutor(workers) as pool:
    def group(g):
        t0 = time.time(); code, out = run(g, 180); bad = []
        if isinstance(code, int) and code: bad = [n for n in g if re.search(r"^ - \w+\.%s\b" % n, out, re.M)]
        # It died, hung or didn't end, and no test is to blame: what only goes wrong together must not pass alone.
        twice = code != 0 and not bad and run(g, 180)[0] != 0
        if twice and isinstance(code, int):  # a crash is quick to find: the shortest start of the group that still dies ends with the test that does
            lo, hi = 0, len(g)
            while hi - lo > 1:
                mid = (lo + hi) // 2
                if run(g[:mid], 180)[0] == 0: lo = mid
                else: hi = mid
            g = g[:hi]
        return g, code, out, time.time() - t0, bad, twice
    for g, code, out, took, bad, twice in itertools.chain(pool.map(group, groups), map(group, [timed] if timed else [])):
        if took > 30: print("%.0f s: %s … %s" % (took, g[0], g[-1]), flush=True)
        if code == 0: continue
        span = ", ".join(bad) or g[0] + " … " + g[-1]
        what = "hung" if code is None else "passed but did not end" if code == "stuck" else "failed (exit %d)" % code
        print("a group %s%s: %s" % (what, " twice" if twice else "", span))
        print(errors(out) if bad else "\n".join("     " + l[:200] for l in out.splitlines()[-6:]), flush=True)
        if twice: together.append("%s %s" % (span if len(g) > 1 else g[0], what))
        elif not bad: note("warning", "%s %s, and passed the second time" % (span, what))
        named += bad
        if bad or (twice and code != "stuck"): again += bad or g
    # Alone, so that neither another test's leftovers nor a busy machine can fail it.
    failed, flaky = [], []
    for n, (code, out) in zip(again, (pool.map if len(again) > 12 else map)(lambda n: run([n], 60), again)):
        if code == 0: flaky += [n] if n in named else []; continue
        failed.append(n)
        print("FAIL", n, "(hung)" if code is None else "(exit %s)" % code)
        print(errors(out), flush=True)
    fixed = [n for n, (code, _) in zip(sorted(known), pool.map(lambda n: run([n], 30), sorted(known))) if code == 0]
for n in flaky: note("warning", "%s failed with other tests and passed alone" % n)
for n in fixed: note("warning", "%s passes now: take it off known_failures_%s.txt" % (n, system))
for n in failed: note("error", "%s failed twice" % n)
for g in together: note("error", "%s, twice" % g)
print("%d passed, %d failed, %d known failures, %d left out, in %.0f s%s" % (len(todo) - len(failed), len(failed), len(known) - len(fixed), left, time.time() - began, "; %d groups failed together" % len(together) if together else ""))
sys.exit(bool(failed or together))
