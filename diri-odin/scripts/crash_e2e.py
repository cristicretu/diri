#!/usr/bin/env python3
"""Crash and hang reports, end to end, from a release build.

Makes the app (DIRI_OFFSCREEN=1: nothing on screen), the daemon and the MCP helper really crash in
scratch homes, has the next launch send the reports to a fake Worker on this Mac, and symbolicates
what arrived. Also checks what must not produce or send a report. The real Worker is never
contacted: every process gets DIRI_TELEMETRY_ENDPOINT.

usage: crash_e2e.py [APP_EXECUTABLE] [--other BIN_B] [--keep]
  APP_EXECUTABLE  default: build/Diri Odin.app/Contents/MacOS/diri-odin (./build.sh --release),
                  on Linux build/linux/diri-odin (./build_linux.sh --release), with DISPLAY a virtual
                  display (Xvfb): the window shows there
  --other         a second build, to check the daemon's upgrade handoff
ONLY=part,part    runs those parts only; they don't share anything, so they can run side by side
"""

import gzip
import http.server
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
args = sys.argv[1:]
keep = "--keep" in args
other = args[args.index("--other") + 1] if "--other" in args else None
rest = [a for i, a in enumerate(args) if not a.startswith("--") and (i == 0 or args[i - 1] != "--other")]
LINUX = sys.platform == "linux"
BIN = os.path.abspath(rest[0]) if rest else os.path.join(ROOT, "build", "linux", "diri-odin") if LINUX else os.path.join(ROOT, "build", "Diri Odin.app", "Contents", "MacOS", "diri-odin")
WORK = tempfile.mkdtemp(prefix="dcr-", dir="/tmp" if LINUX else "/private/tmp")
SECRET = "secret"

failures = []
got = []          # (header, record, raw text)
answer = [202]
procs = []


def check(ok, what):
    print("%s %s" % ("ok  " if ok else "FAIL", what))
    if not ok:
        failures.append(what)


class Worker(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0)))
        if body[:2] == b"\x1f\x8b":
            body = gzip.decompress(body)
        text = body.decode()
        lines = [json.loads(l) for l in text.splitlines() if l]
        assert lines[0]["type"] == "batch" and self.headers["x-diri-install"] == lines[0]["install"]
        if answer[0] == 202:
            for r in lines[1:]:
                if r["k"] in ("crash.report", "ui.stall"):
                    got.append((lines[0], r, text))
        self.send_response(answer[0])
        self.send_header("content-length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *a):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Worker)
threading.Thread(target=server.serve_forever, daemon=True).start()
ENDPOINT = "http://127.0.0.1:%d" % server.server_port


def home(name):
    h = os.path.join(WORK, name)
    os.makedirs(h, exist_ok=True)
    return h


def env(h, how="", **extra):
    e = {"HOME": h, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR": os.environ.get("TMPDIR", "/tmp"), "SHELL": "/bin/sh",
         "DIRI_TELEMETRY_ENDPOINT": ENDPOINT, "DIRI_TELEMETRY": "1", "DIRI_OFFSCREEN": "1", "DIRI_DAEMON_NO_LAUNCHD": "1", "DIRI_CRASH_TEST": "1"}
    if LINUX:
        e.update(PATH=os.environ["PATH"], DISPLAY=os.environ.get("DISPLAY", ""), XDG_RUNTIME_DIR=h)
    if how:
        e["DIRI_CRASH_TEST_HOW"] = how
    e.update(extra)
    return e


def files(h, ext=""):
    d = os.path.join(h, ".diri-odin", "crashes")
    return sorted(f for f in (os.listdir(d) if os.path.isdir(d) else []) if f.endswith(ext) and "-" in f and f != "sent-today")


def start(h, how="", argv=(), **extra):
    p = subprocess.Popen([BIN, *argv], env=env(h, how, **extra), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
    procs.append(p)
    return p


def wait(cond, secs):
    t0 = time.time()
    while time.time() - t0 < secs:
        if cond():
            return time.time() - t0
        time.sleep(0.05)
    return None


def stop_daemon(h):
    subprocess.run([BIN, "--daemon-stop"], env=env(h), capture_output=True, timeout=30)


def launch_and_send(h, n, secs=12, **extra):
    """Starts the app, waits for n more reports, ends it like Force Quit does."""
    had = len(got)
    p = start(h, **extra)
    took = wait(lambda: len(got) >= had + n, secs)
    time.sleep(0.4)
    p.kill()
    p.wait()
    stop_daemon(h)
    return took, got[had:]


def symbolicate(record):
    r = subprocess.run([os.path.join(HERE, "symbolicate.sh"), "-"], input=json.dumps(record), capture_output=True, text=True)
    return r.stdout


def source_line(path, needle):
    for i, line in enumerate(open(os.path.join(ROOT, "src", path)), 1):
        if needle in line:
            return i
    raise SystemExit("no %r in %s" % (needle, path))


ODIN, C = "crash_reports.odin", "plat/plat_crash.c" if LINUX else "crash_capture.m"
TRAP = "SIGILL" if LINUX else "SIGTRAP"  # what a failed check ends with
L = lambda f, s: "src/%s:%d" % (f, source_line(f, s))
CASES = {  # how -> signal, function, its file:line
    "null": ("SIGSEGV", "crash_test_null", L(ODIN, "crash_test_null ::")),
    "bounds": (TRAP, "crash_test_bounds", L(ODIN, "crash_test_bounds ::")),
    "bounds-contextless": (TRAP, "crash_test_bounds_contextless", L(ODIN, "crash_test_bounds_contextless ::")),
    "slice": (TRAP, "crash_test_slice", L(ODIN, "crash_test_slice ::")),
    "assert": (TRAP, "crash_test_assert", L(ODIN, "crash_test_assert ::")),
    "type": (TRAP, "crash_test_type", L(ODIN, "crash_test_type ::")),
    "panic": (TRAP, "crash_test", L(ODIN, 'panic("secret text')),
    "overflow": ("SIGSEGV", "cr_test_recurse", L(C, "big[0] = (char)n;")),
    "abort": ("SIGABRT", "diri_crash_test", L(C, "        abort();")),
    "thread": ("SIGSEGV", "cr_test_null_thread", L(C, "*p = 7;")),
    "thread-overflow": ("SIGSEGV" if LINUX else "SIGBUS", "cr_test_recurse", L(C, "big[0] = (char)n;")),
    "queue": ("SIGSEGV", "cr_test_null_thread", L(C, "*p = 7;")),
}
if LINUX:
    CASES["nowhere"] = ("SIGSEGV", "diri_crash_test", "src/%s:%d" % (C, source_line(C, "// not a tail call") - 1))
    CASES["busy"] = ("SIGSEGV", "cr_test_null_thread", L(C, "*p = 7;"))
else:
    CASES["exception"] = ("SIGABRT", "diri_crash_test", "src/crash_capture.m:%d" % (source_line(C, "// not a tail call") - 1))


def lines_near(out, where):
    """The report names this file and line, give or take the statement's neighbours."""
    f, n = where.rsplit(":", 1)
    return any(abs(int(m) - int(n)) <= 2 for m in re.findall(re.escape(f) + r":(\d+)", out))


def crashes_symbolicate():
    print("\n== Each kind of crash, one process each ==")
    for how, (sig, fn, where) in CASES.items():
        h = home("case-" + how)
        p = start(h, argv=("--crash-test", how))
        err = p.communicate(timeout=30)[1].decode()
        want_sig = -getattr(signal, sig)
        fs = files(h, ".crash")
        if not fs:
            check(False, "%s: wrote a report (exit %s)" % (how, p.returncode))
            continue
        took, sent = launch_and_send(h, 1)
        rec = sent[0][1] if sent else {"f": {}}
        out = symbolicate(rec)
        ok = p.returncode == want_sig and len(fs) == 1 and len(sent) == 1
        ok = ok and rec["f"].get("signal") == sig and fn in out and lines_near(out, where)
        check(ok, "%-18s %-8s -> %s %s" % (how, sig, fn, where))
        if not ok:
            print(p.returncode, fs, json.dumps(rec)[:1500], out[:1500], err[-500:], sep="\n")
        if sent:
            check(SECRET not in sent[0][2] and h not in sent[0][2] and "/Users/" not in sent[0][2] and "/private/" not in sent[0][2] and "/home/" not in sent[0][2] and "/nix/" not in sent[0][2], "%-18s no message, path or home folder in what was sent" % how)
        if how in ("bounds", "assert", "type", "slice", "panic", "bounds-contextless"):
            check(re.fullmatch(r"crash_reports\.odin:\d+", rec["f"].get("location", "")) is not None and len(rec["f"].get("reason", "")) > 3, "%-18s location %s (%s)" % (how, rec["f"].get("location"), rec["f"].get("reason")))
        if how == "exception":
            check(rec["f"].get("objc_exception") == "NSInvalidArgumentException", "exception          name kept")


def app_daemon_mcp():
    print("\n== The running app, the daemon, the MCP helper ==")
    h = home("app")
    p = start(h, "app:null")
    p.wait(timeout=30)
    check(p.returncode == -signal.SIGSEGV and len(files(h, ".crash")) == 1, "the app crashed after its first frame and left a report")
    stop_daemon(h)
    took, sent = launch_and_send(h, 1)
    f = sent[0][1]["f"] if sent else {}
    hd = sent[0][0] if sent else {}
    check(bool(sent) and f.get("role") == "app" and f.get("surface") in ("welcome", "home") and "uptime_s" in f, "sent on the next launch (%.1f s): surface=%s uptime=%ss" % (took or -1, f.get("surface"), f.get("uptime_s")))
    check(all(hd.get(k) for k in ("app_version", "build", "os_version", "arch", "support_id")) and hd.get("os") == ("linux" if LINUX else "macos"), "header: %s" % {k: hd.get(k) for k in ("app_version", "build", "os_version", "arch", "channel")})
    check(any(isinstance(x, list) and len(x) > 1 for x in f.get("threads", [])), "other threads' stacks: %d" % len(f.get("threads", [])))
    check(files(h, ".crash") == [] and len(files(h, ".sent")) == 1, "marked as sent")
    _, again = launch_and_send(h, 1, 3)
    check(again == [], "not sent twice")

    if not LINUX:
        h = home("app-exception")
        p = start(h, "app:event-exception")
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait()
        stop_daemon(h)
        _, sent = launch_and_send(h, 1)
        f = sent[0][1]["f"] if sent else {}
        check(f.get("objc_exception") == "NSInvalidArgumentException" and "diri_crash_test" in (symbolicate(sent[0][1]) if sent else ""), "an exception AppKit stops the app for: %s %s" % (f.get("signal"), f.get("objc_exception")))

    h = home("daemon")
    os.makedirs(os.path.join(h, ".diri-odin"), exist_ok=True)
    for how, sig in (("null", signal.SIGSEGV), ("overflow", signal.SIGSEGV)):
        p = start(h, "daemon:" + how, ("--daemon",))
        log = p.communicate(timeout=30)[1].decode()
        check(p.returncode == -sig and "exit: signal 11" in log, "daemon %s: report written and the daemon's own exit line still logged" % how)
    _, sent = launch_and_send(h, 2)
    check(len(sent) == 2 and all(s[1]["p"] == "daemon" and s[1]["f"]["role"] == "daemon" for s in sent), "both sent by the app's next launch")
    check("diri::daemon_run" in "".join(symbolicate(s[1]) for s in sent), "symbolicated through diri::daemon_run")

    h = home("mcp")
    p = start(h, "mcp:bounds", ("--mcp",))
    p.wait(timeout=30)
    _, sent = launch_and_send(h, 1)
    check(len(sent) == 1 and sent[0][1]["p"] == "mcp" and "mcp_diri_run_stdio" in symbolicate(sent[0][1]), "the MCP helper's crash is sent as mcp")


def hang():
    print("\n== A hang ==")
    h = home("hang")
    p = start(h, "app:hang")  # blocks the main thread for 8 s
    took = wait(lambda: files(h, ".crash"), 15)
    check(took is not None, "recorded while the app was still stuck, %.1f s after launch" % (took or -1))
    time.sleep(8)
    check(p.poll() is None and len(files(h)) == 1, "the app went on afterwards; one report for one hang")
    p.kill()
    p.wait()
    stop_daemon(h)
    _, sent = launch_and_send(h, 1)
    r = sent[0][1] if sent else {"f": {}}
    out = symbolicate(r)
    check(r.get("k") == "ui.stall" and r["f"].get("ms", 0) >= 4000 and "on_after_first_frame" in out, "sent as ui.stall with the main thread's stack (ms=%s)" % r["f"].get("ms"))
    check("time::sleep" in out and lines_near(out, L("main.odin", 'crash_test_from_env("app")')), "names what it was stuck in (time::sleep) and the line that called it")

    if LINUX:  # the main loop waits for the picker's program
        h = home("picker")
        tools = os.path.join(h, "bin")
        os.makedirs(tools)
        with open(os.path.join(tools, "zenity"), "w") as f:
            f.write('#!/bin/sh\necho > "$HOME/opened"\nsleep 7\necho > "$HOME/closed"\nexit 1\n')
        os.chmod(f.name, 0o755)
        p = start(h, "app:picker", PATH=tools + ":" + os.environ["PATH"])
        took = wait(lambda: os.path.exists(os.path.join(h, "closed")), 25)
        opened = os.path.exists(os.path.join(h, "opened"))
        check(opened and took is not None and p.poll() is None and files(h) == [], "a file picker open for 7 s is not a hang: %s" % files(h))
        p.kill()
        p.wait()
        stop_daemon(h)


def limits():
    print("\n== Folding and limits ==")
    h = home("fold")
    for _ in range(3):
        start(h, argv=("--crash-test", "null")).wait()
    _, sent = launch_and_send(h, 1)
    time.sleep(0.5)
    check(len(sent) == 1 and sent[0][1]["f"]["count"] == 3, "three crashes in one place are one report with count 3")
    start(h, argv=("--crash-test", "null")).wait()
    _, sent = launch_and_send(h, 1, 3)
    check(sent == [] and len(files(h, ".crash")) == 1, "the same crash again today waits")
    h = home("cap")
    for how in CASES:
        start(h, argv=("--crash-test", how)).wait()
    _, sent = launch_and_send(h, 10)
    check(len(sent) == 10, "at most 10 a day (%d of %d sent)" % (len(sent), len(CASES)))
    for _ in range(24):
        start(h, argv=("--crash-test", "null")).wait()
    check(len(files(h)) <= 21, "%d files kept on disk" % len(files(h)))
    biggest = max(os.path.getsize(os.path.join(h, ".diri-odin", "crashes", f)) for f in files(h))
    check(biggest < 64 * 1024, "largest report on disk: %d bytes" % biggest)
    h = home("offline")
    start(h, argv=("--crash-test", "null")).wait()
    answer[0] = 503
    launch_and_send(h, 1, 3)
    check(len(files(h, ".crash")) == 1, "kept for later while the Worker is unavailable")
    answer[0] = 202
    _, sent = launch_and_send(h, 1)
    check(len(sent) == 1, "sent once it is back")


def opted_out():
    print("\n== Sharing off ==")
    install = "0a40e747-fa0c-4e9a-b755-c195ab079cda"
    for name, setting, extra in (("the Settings switch", False, {}), ("DO_NOT_TRACK=1", True, {"DO_NOT_TRACK": "1"}), ("DIRI_TELEMETRY=0", True, {"DIRI_TELEMETRY": "0"})):
        h = home("off-" + re.sub(r"\W", "", name))
        d = os.path.join(h, ".diri-odin")
        os.makedirs(d)
        store = os.path.join(d, "analytics.json")
        json.dump({"v": 1, "install": install, "share": setting}, open(store, "w"))
        start(h, "app:null", **extra).wait(timeout=30)
        stop_daemon(h)
        _, sent = launch_and_send(h, 1, 4, **extra)
        check(sent == [] and len(files(h, ".kept")) == 1, "%s: nothing sent, report kept here" % name)
        json.dump({"v": 1, "install": install, "share": True}, open(store, "w"))
        _, sent = launch_and_send(h, 1, 4)
        check(sent == [], "%s: still not sent after sharing is turned on" % name)


def not_crashes():
    print("\n== Ends that are not crashes ==")
    for name, act in (("quit from the menu", "quit"), ("SIGTERM", signal.SIGTERM), ("Force Quit (SIGKILL)", signal.SIGKILL), ("SIGHUP", signal.SIGHUP)):
        h = home("end-" + re.sub(r"\W", "", name))
        p = start(h, "app:quit" if act == "quit" else "")
        if act != "quit":
            time.sleep(1.5)
            p.send_signal(act)
        p.wait(timeout=20)
        stop_daemon(h)
        check(files(h) == [] and p.returncode == (0 if act == "quit" else -act), "app: %s (exit %d)" % (name, p.returncode))
    for name in ("SIGTERM", "--daemon-stop", "SIGKILL"):
        h = home("dend-" + name.strip("-"))
        os.makedirs(os.path.join(h, ".diri-odin"))
        p = start(h, "", ("--daemon",))
        wait(lambda: os.path.exists(os.path.join(h, ".diri-odin", "daemon.sock")), 10)
        time.sleep(0.3)
        if name == "--daemon-stop":
            stop_daemon(h)
        else:
            p.send_signal(getattr(signal, name))
        p.wait(timeout=20)
        check(files(h) == [], "daemon: %s (exit %d)" % (name, p.returncode))
    h = home("sent-from-outside")
    os.makedirs(os.path.join(h, ".diri-odin"))
    p = start(h, "", ("--daemon",))
    wait(lambda: os.path.exists(os.path.join(h, ".diri-odin", "daemon.sock")), 10)
    time.sleep(0.3)
    p.send_signal(signal.SIGSEGV)
    p.wait(timeout=20)
    check(files(h) == [] and p.returncode == -signal.SIGSEGV, "a signal sent by another process is not our crash")
    if other:
        h = home("handoff")
        os.makedirs(os.path.join(h, ".diri-odin"))
        p = start(h, "", ("--daemon",))
        sock = os.path.join(h, ".diri-odin", "daemon.sock")
        wait(lambda: os.path.exists(sock), 10)
        time.sleep(0.3)
        r = subprocess.run([other, "--daemon-upgrade"], env=env(h, DIRI_DAEMON_NO_REHOME="1"), capture_output=True, text=True, timeout=60)
        time.sleep(1)
        alive = p.poll() is None
        log = r.stdout + r.stderr
        check(alive and files(h) == [], "daemon: upgrade handoff kept pid %d, no report (%s)" % (p.pid, log.strip().splitlines()[-1] if log.strip() else ""))
        p2 = subprocess.run([other, "--daemon-stop"], env=env(h), capture_output=True, timeout=30)
        p.wait(timeout=20)
        check(files(h) == [], "daemon: stopped after the handoff, no report")


def app_processes_gone():
    for p in procs:
        if p.poll() is None:
            p.kill()
            p.wait()


try:
    only = os.environ.get("ONLY", "").split(",") if os.environ.get("ONLY") else None
    for part in (crashes_symbolicate, app_daemon_mcp, hang, limits, opted_out, not_crashes):
        if not only or part.__name__ in only:
            part()
finally:
    app_processes_gone()
    if got and os.environ.get("DUMP"):
        with open(os.environ["DUMP"], "w") as f:
            for _, _, text in got:
                f.write(json.dumps(text) + "\n")
    if not keep:
        shutil.rmtree(WORK, ignore_errors=True)
print("\n%s" % ("%d FAILED" % len(failures) if failures else "all passed"))
sys.exit(1 if failures else 0)
