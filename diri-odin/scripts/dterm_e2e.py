#!/usr/bin/env python3
"""End-to-end checks that terminals live in the daemon: they outlive the app, daemon upgrades and
(simulated) Mac restarts.

Runs scratch daemons (own --sock/--state/HOME, SHELL=/bin/bash, a fake `claude`), so it never
touches ~/.diri-odin, the real daemon, or a real account. Talks to `<sock>.term` the way the app
does (dterm_wire.odin framing).

usage: dterm_e2e.py BIN_A BIN_B [--rounds N] [--only NAME] [--root DIR]
BIN_A and BIN_B must be two different builds (different `--handoff-caps` build ids).
"""

import json
import os
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time

FAKE_CLAUDE = r'''#!/usr/bin/env python3
import os, sys, time
D = os.environ["FAKE_DIR"]
args = sys.argv[1:]
n = len([f for f in os.listdir(D) if f.startswith("claude-argv-")])
open(os.path.join(D, "claude-argv-%d" % n), "w").write("\n".join(args))
if "--session-id" in args:
    sid = args[args.index("--session-id") + 1]
    p = os.path.join(os.environ["HOME"], ".claude", "projects", "-w")
    os.makedirs(p, exist_ok=True)
    open(os.path.join(p, sid + ".jsonl"), "w").write('{"type":"user"}\n')
    print("FAKE CLAUDE NEW " + sid, flush=True)
elif "--resume" in args:
    print("FAKE CLAUDE RESUMED " + args[args.index("--resume") + 1], flush=True)
for line in sys.stdin:
    print("claude got: " + line.strip(), flush=True)
'''

SNAPSHOT, DATA, EXIT, FG, RESIZE_ACK, INFO = 1, 2, 3, 4, 5, 6
INPUT, RESIZE, CLOSE, META, RESTART = 10, 11, 12, 13, 14


class Term:
    """One app pane attached to a daemon terminal."""

    def __init__(self, env, tid, agent="Shell", cwd="", resume="", cols=100, rows=30, read=True, meta=None):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(env.sock + ".term")
        hello = {"op": "term_attach", "create": True, "id": tid, "agent": agent, "cwd": cwd,
                 "resume": resume, "meta": json.dumps(dict({"project": cwd, "ts": 1}, **(meta or {}))), "cols": cols, "rows": rows, "dark": True}
        self.s.sendall((json.dumps(hello) + "\n").encode())
        self.s.setblocking(False)
        self.buf = b""
        self.data = bytearray()  # output since the last snapshot
        self.snapshots = 0
        self.closed = False
        self.exit = None
        self.infos = []
        self.first = None  # kind of the first frame

    def send(self, kind, payload=b""):
        self.s.setblocking(True)
        self.s.sendall(struct.pack("<BI", kind, len(payload)) + payload)
        self.s.setblocking(False)

    def type(self, text):
        self.send(INPUT, text.encode())

    def pump(self, timeout=0.02):
        end = time.time() + timeout
        while True:
            try:
                chunk = self.s.recv(1 << 20)
                if not chunk:
                    self.closed = True
                    break
                self.buf += chunk
            except BlockingIOError:
                if time.time() >= end:
                    break
                time.sleep(0.001)
            except ConnectionResetError:
                self.closed = True
                break
        off = 0
        while len(self.buf) - off >= 5:
            kind, n = struct.unpack_from("<BI", self.buf, off)
            if len(self.buf) - off < 5 + n:
                break
            p = self.buf[off + 5:off + 5 + n]
            off += 5 + n
            if self.first is None:
                self.first = kind
            if kind == SNAPSHOT:
                self.snapshots += 1
                self.data = bytearray()
            elif kind == DATA:
                self.data += p
            elif kind == EXIT:
                self.exit = struct.unpack("<i", p[:4])[0]
            elif kind == INFO:
                self.infos.append(json.loads(p))
        if off:
            self.buf = self.buf[off:]

    def wait_data(self, needle, timeout=15):
        end = time.time() + timeout
        while time.time() < end:
            self.pump(0.02)
            if needle.encode() in self.data:
                return True
            if self.closed:
                raise AssertionError("terminal connection closed waiting for %r" % needle)
        raise AssertionError("timed out waiting for %r; tail %r" % (needle, bytes(self.data[-300:])))

    def close(self, end=False):
        if end:
            self.send(CLOSE)
        self.s.close()



def refuse_real_daemon(*paths):
    """Scratch only: never the real ~/.diri-odin (the passwd home, whatever HOME says)."""
    import pwd
    real = os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".diri-odin")
    for p in paths:
        rp = os.path.realpath(p)
        assert rp != real and not rp.startswith(real + os.sep), "refusing to run against the real daemon: %s" % p

class Env:
    def __init__(self, root, name, bins):
        self.root = os.path.join(root, name)
        shutil.rmtree(self.root, ignore_errors=True)
        self.home = os.path.join(self.root, "h")
        self.fake = os.path.join(self.root, "m")
        os.makedirs(os.path.join(self.home, ".local", "bin"))
        os.makedirs(self.fake)
        self.work = os.path.join(self.root, "w")
        os.makedirs(os.path.join(self.work, "sub"))
        p = os.path.join(self.home, ".local", "bin", "claude")
        open(p, "w").write(FAKE_CLAUDE)
        os.chmod(p, 0o755)
        self.sock = os.path.join(self.root, "d.sock")
        self.state = os.path.join(self.root, "state.json")
        self.log = open(os.path.join(self.root, "daemon.log"), "ab")
        self.env = dict(os.environ, HOME=self.home, FAKE_DIR=self.fake, SHELL="/bin/bash",
                        BASH_SILENCE_DEPRECATION_WARNING="1", PS1="$ ", DIRI_DAEMON_NO_REHOME="1")
        self.env.pop("DIRI_TEST_BOOT_TIME", None)
        refuse_real_daemon(self.sock, self.state, self.home)
        self.bins = bins
        self.proc = None

    def start(self, binary, boot=None):
        env = dict(self.env)
        if boot:
            env["DIRI_TEST_BOOT_TIME"] = str(boot)
        self.proc = subprocess.Popen(
            [binary, "--daemon", "--sock", self.sock, "--state", self.state],
            env=env, stdout=self.log, stderr=self.log, start_new_session=True)
        end = time.time() + 10
        while time.time() < end:
            try:
                s = socket.socket(socket.AF_UNIX)
                s.connect(self.sock + ".term")
                s.close()
                return
            except OSError:
                time.sleep(0.02)
        raise AssertionError("daemon did not start")

    def request(self, obj):
        s = socket.socket(socket.AF_UNIX)
        s.settimeout(5)
        s.connect(self.sock + ".term")
        s.sendall((json.dumps(obj) + "\n").encode())
        out = b""
        while not out.endswith(b"\n"):
            c = s.recv(1 << 20)
            if not c:
                break
            out += c
        s.close()
        return json.loads(out)

    def terms(self):
        return {t["id"]: t for t in self.request({"op": "term_list"})["terms"]}

    def text(self, tid):
        return self.request({"op": "term_text", "id": tid})["text"]

    def cli(self, binary, *args):
        r = subprocess.run([binary, *args, "--sock", self.sock, "--state", self.state],
                           env=self.env, capture_output=True, text=True, timeout=60)
        return r.returncode, r.stdout + r.stderr

    def stop(self):
        if self.proc and self.proc.poll() is None:
            self.cli(self.bins[0], "--daemon-stop", "--force")
            try:
                self.proc.wait(5)
            except subprocess.TimeoutExpired:
                os.killpg(self.proc.pid, signal.SIGKILL)
        self.log.close()


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def wait_text(env, tid, needle, timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        t = env.text(tid)
        if needle in t:
            return t
        time.sleep(0.05)
    raise AssertionError("timed out waiting for %r in %s: %r" % (needle, tid, env.text(tid)[-400:]))


def big_file(env, mb):
    p = os.path.join(env.root, "big.txt")
    line = b"%08d the quick brown fox jumps over the lazy dog 0123456789 abcdefghijklmnop\n"
    with open(p, "wb") as f:
        i = 0
        while f.tell() < mb << 20:
            f.write(line % i)
            i += 1
    return p, i


def run_upgrade_three(env):
    """Three terminals, one in the middle of a large cat, through two daemon upgrades."""
    a, b = env.bins
    env.start(a)
    pid = env.proc.pid
    big, nlines = big_file(env, 40)
    t1 = Term(env, "dtcat", cwd=env.work)
    t2 = Term(env, "dtidle", cwd=env.work)
    t3 = Term(env, "dtclaude", agent="Claude", cwd=env.work)
    t3.wait_data("FAKE CLAUDE NEW")
    for t in (t1, t2):
        t.type("echo rea''dy\n")
        t.wait_data("ready")
    pids = {k: v["pid"] for k, v in env.terms().items()}
    assert all(p > 0 for p in pids.values()), pids
    t1.type("cat %s; echo CAT-DO''NE\n" % big)
    # mid-cat: line 10000 arrived, or this (slow, Python) pane fell behind and the daemon held
    # the output back for a snapshot, which also clears what it had received
    end = time.time() + 15
    while b"00010000 the quick" not in t1.data and t1.snapshots < 2 and time.time() < end:
        t1.pump(0.02)
    assert b"00010000 the quick" in t1.data or t1.snapshots >= 2, "cat started"
    for target in (b, a):
        rc, out = env.cli(target, "--daemon-upgrade")
        assert rc == 0, "upgrade failed: " + out
        assert env.proc.poll() is None and env.proc.pid == pid, "daemon kept its pid"
        for t in (t1, t2, t3):  # the app's connections drop; it reattaches
            end = time.time() + 5
            while not t.closed and time.time() < end:
                t.pump(0.02)
            assert t.closed, "pane connection closed by the exec"
        now = env.terms()
        for k, p in pids.items():
            assert now[k]["pid"] == p and now[k]["running"], "terminal %s kept its process: %r" % (k, now[k])
            assert alive(p)
        t1 = Term(env, "dtcat", cwd=env.work)
        t2 = Term(env, "dtidle", cwd=env.work)
        t3 = Term(env, "dtclaude", agent="Claude", cwd=env.work)
        for t in (t1, t2, t3):
            end = time.time() + 5
            while t.first is None and time.time() < end:
                t.pump(0.02)
            assert t.first == SNAPSHOT, "reattach starts with a snapshot"
    wait_text(env, "dtcat", "CAT-DONE", 60)
    assert "%08d the quick" % (nlines - 1) in env.text("dtcat"), "last line of the file arrived"
    t2.type("echo after-up''grade\n")
    t2.wait_data("after-upgrade")
    t3.type("hello claude\n")
    t3.wait_data("claude got: hello claude")
    n_claude_runs = len([f for f in os.listdir(env.fake) if f.startswith("claude-argv-")])
    assert n_claude_runs == 1, "the agent was never restarted"
    for t in (t1, t2, t3):
        t.close(end=True)
    time.sleep(0.3)
    assert not env.terms(), "closed panes end their terminals"
    for p in pids.values():
        end = time.time() + 3
        while alive(p) and time.time() < end:
            time.sleep(0.05)
        assert not alive(p), "closing ended the process"


def pct(v, q):
    v = sorted(v)
    return v[min(len(v) - 1, int(len(v) * q))]


KEYLOG = r'''
import os, sys, time, tty
tty.setraw(0)
out = open(sys.argv[1], "a", buffering=1)
print("keylog-ready", flush=True)
while True:
    b = os.read(0, 64)
    if not b or b"q" in b: break
    out.write("%r %.6f\n" % (b, time.time()))
'''


def input_latency(env, t, n=80):
    """Key sent by the app -> read by the program in the PTY, in ms (same clock)."""
    log = os.path.join(env.root, "keys-%d.log" % time.time_ns())
    sent = []
    for i in range(n):
        k = chr(ord("a") + i % 16)
        sent.append(time.time())
        t.type(k)
        t.pump(0)
        time.sleep(0.01)
    end = time.time() + 5
    times = []
    while time.time() < end:
        times = []
        for l in open(env.keylog).read().splitlines():
            if l:
                keys, at = l.rsplit(" ", 1)
                times += [float(at)] * len(eval(keys))  # one read can carry several keys
        if len(times) >= n:
            break
        time.sleep(0.05)
    open(env.keylog, "w").close()
    assert len(times) == n, "every key arrived (%d of %d)" % (len(times), n)
    return [(r - s) * 1000 for r, s in zip(times, sent)]


def run_cat_no_stall(env):
    """`cat` of 100 MB in one terminal, with its pane not reading at all: typing in another
    terminal still echoes fast, and the daemon still answers."""
    a, _ = env.bins
    env.start(a)
    big, _ = big_file(env, 100)
    quiet = Term(env, "dtq", cwd=env.work)
    prog = os.path.join(env.root, "keylog.py")
    open(prog, "w").write(KEYLOG)
    env.keylog = os.path.join(env.root, "keys.log")
    quiet.type("python3 %s %s\n" % (prog, env.keylog))
    quiet.wait_data("keylog-ready")
    base = input_latency(env, quiet)
    hog = Term(env, "dthog", cwd=env.work, read=False)
    hog.type("cat %s; echo CAT-DO''NE\n" % big)
    time.sleep(0.3)
    busy = input_latency(env, quiet)
    t0 = time.perf_counter()
    rc, out = env.cli(a, "--daemon-status")
    status_ms = (time.perf_counter() - t0) * 1000
    assert rc == 0, out
    wait_text(env, "dthog", "CAT-DONE", 120)
    # The stalled pane then reads: it gets a snapshot of the current screen, not 100 MB of backlog.
    t0 = time.time()
    while time.time() - t0 < 3:
        hog.pump(0.05)
    print("    input-to-PTY p50/p95 idle %.2f/%.2f ms, during cat %.2f/%.2f ms; status %.0f ms; stalled pane got %d snapshots"
          % (pct(base, .5), pct(base, .95), pct(busy, .5), pct(busy, .95), status_ms, hog.snapshots))
    assert pct(busy, .95) <= 10, "input-to-PTY during a 100 MB cat: p95 %.2f ms" % pct(busy, .95)
    assert hog.snapshots >= 2, "a pane that fell behind is reseeded with a snapshot"
    for t in (quiet, hog):
        t.close(end=True)


def run_reboot(env):
    """Fresh daemon, new boot id: terminals come back with scrollback, cwd, and the agent resumed."""
    a, _ = env.bins
    env.start(a, boot=1111)
    sh = Term(env, "dtsh", cwd=env.work)
    cl = Term(env, "dtcl", agent="Claude", cwd=env.work)
    cl.wait_data("FAKE CLAUDE NEW")
    sid = open(os.path.join(env.fake, "claude-argv-0")).read().split("\n")
    sid = sid[sid.index("--session-id") + 1]
    sh.type("cd sub; for i in $(seq 1 300); do echo before-$i; done\n")
    sh.wait_data("before-300")
    time.sleep(1.5)  # the cwd check and the save run after output settles
    pids = [t["pid"] for t in env.terms().values()]
    # A restart: everything dies at once, no clean shutdown.
    os.killpg(env.proc.pid, signal.SIGKILL)
    env.proc.wait()
    for p in pids:
        try:
            os.killpg(p, signal.SIGKILL)
        except OSError:
            pass
    sh.close()
    cl.close()
    env.start(a, boot=2222)
    terms = env.terms()
    assert set(terms) == {"dtsh", "dtcl"}, terms
    assert not any(t["running"] for t in terms.values()), "nothing starts before the app shows it"
    assert terms["dtcl"]["resume"] == sid
    assert terms["dtsh"]["cwd"].endswith("/sub"), terms["dtsh"]
    sh = Term(env, "dtsh", cwd=env.work)
    txt = wait_text(env, "dtsh", "Restored after your Mac restarted")
    assert "before-300" in txt.split("Restored after")[0], "scrollback above the note"
    sh.type("pwd\n")
    wait_text(env, "dtsh", "/sub\n")
    cl = Term(env, "dtcl", agent="Claude", cwd=env.work)
    cl.wait_data("FAKE CLAUDE RESUMED " + sid)
    argv = open(os.path.join(env.fake, "claude-argv-1")).read().split("\n")
    assert argv[:2] == ["--resume", sid], argv
    for t in (sh, cl):
        t.close(end=True)


def run_shutdown(env):
    """A Mac shutting down sends SIGTERM: the daemon saves at once, so even output from the last
    instant comes back."""
    a, _ = env.bins
    env.start(a, boot=3333)
    sh = Term(env, "dtz", cwd=env.work)
    sh.type("echo last-wo''rds\n")
    sh.wait_data("last-words")
    os.kill(env.proc.pid, signal.SIGTERM)  # no pause: the quiet-output save hasn't run yet
    env.proc.wait(5)
    sh.close()
    env.start(a, boot=4444)
    Term(env, "dtz", cwd=env.work)
    txt = wait_text(env, "dtz", "Restored after your Mac restarted")
    assert "last-words" in txt.split("Restored after")[0], txt


def run_app_crash(env):
    """The app dies without a goodbye (force quit): terminals keep running and the next app
    attaches to the same processes."""
    a, _ = env.bins
    env.start(a)
    t = Term(env, "dtx", cwd=env.work)
    t.type("echo one\n")
    t.wait_data("one")
    pid = env.terms()["dtx"]["pid"]
    t.s.shutdown(socket.SHUT_RDWR)  # abrupt
    t.s.close()
    time.sleep(0.2)
    assert alive(pid) and env.terms()["dtx"]["running"]
    t = Term(env, "dtx", cwd=env.work)
    t.pump(0.2)
    assert t.snapshots == 1
    t.type("echo two\n")
    t.wait_data("two")
    assert env.terms()["dtx"]["pid"] == pid
    t.close(end=True)


def coalition(pid):
    """(resource, jetsam) coalition ids of a pid, via proc_pidinfo(PROC_PIDCOALITIONINFO)."""
    import ctypes
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    buf = (ctypes.c_uint64 * 5)()
    n = lib.proc_pidinfo(pid, 20, ctypes.c_uint64(0), buf, ctypes.sizeof(buf))
    return (buf[0], buf[1]) if n == ctypes.sizeof(buf) else None


def all_pids():
    import ctypes
    lib = ctypes.CDLL("/usr/lib/libproc.dylib")
    arr = (ctypes.c_int * 65536)()
    n = lib.proc_listallpids(arr, ctypes.sizeof(arr))
    return [arr[i] for i in range(max(0, n)) if arr[i] > 0]


def launchd_job(label, argv, env):
    """A transient launchd job: a stand-in for the app, in a coalition of its own."""
    plist = os.path.join(os.environ.get("TMPDIR", "/tmp"), label + ".plist")
    import plistlib
    plistlib.dump({"Label": label, "ProgramArguments": argv, "RunAtLoad": True, "KeepAlive": False,
                   "EnvironmentVariables": env, "AbandonProcessGroup": True}, open(plist, "wb"))
    r = subprocess.run(["/bin/launchctl", "bootstrap", "gui/%d" % os.getuid(), plist], capture_output=True)
    os.unlink(plist)
    return r.returncode == 0


def job_pid(label):
    out = subprocess.run(["/bin/launchctl", "list"], capture_output=True, text=True).stdout
    for line in out.splitlines():
        f = line.split("\t")
        if len(f) == 3 and f[2] == label and f[0] != "-":
            return int(f[0])
    return None


def daemon_pid(env):
    out = subprocess.run(["/usr/bin/pgrep", "-f", "daemon --sock %s --state" % env.sock], capture_output=True, text=True).stdout
    pids = [int(p) for p in out.split()]
    return pids[0] if pids else None


def coalition_kill_case(env, through_launchd):
    """The app (a launchd job here, so it has a coalition to itself) starts the daemon the way it
    always does; then every process in the app's coalition is SIGKILLed, as loginwindow does on a
    Dock force quit. Returns whether the daemon and its terminal survived."""
    a, _ = env.bins
    label = "dev.diri-odin.e2e-app.%d" % time.time_ns()
    jenv = {k: v for k, v in env.env.items() if not k.startswith("XPC_")}
    if not through_launchd:
        jenv["DIRI_DAEMON_NO_LAUNCHD"] = "1"
    script = '"$0" --daemon-spawn --sock "$1" --state "$2"; exec sleep 300'
    assert launchd_job(label, ["/bin/sh", "-c", script, a, env.sock, env.state], jenv), "launchd job for the app"
    try:
        end = time.time() + 10
        while daemon_pid(env) is None and time.time() < end:
            time.sleep(0.05)
        dpid = daemon_pid(env)
        app = job_pid(label)
        assert dpid and app, "app and daemon running"
        t = Term(env, "dtco", cwd=env.work)
        t.type("echo alive\n")
        t.wait_data("alive")
        spid = env.terms()["dtco"]["pid"]
        app_co = coalition(app)
        mine = coalition(os.getpid())
        assert app_co and app_co != mine, "the stand-in app has its own coalition"
        in_app = coalition(dpid) == app_co
        victims = [p for p in all_pids() if coalition(p) == app_co]
        assert app in victims and os.getpid() not in victims
        for p in victims:
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass
        time.sleep(0.5)
        t.close()
        survived = alive(dpid) and alive(spid)
        if survived:
            t = Term(env, "dtco", cwd=env.work)
            t.type("echo still-here\n")
            t.wait_data("still-here")
            assert env.terms()["dtco"]["pid"] == spid
            t.close(end=True)
        return in_app, survived, dpid
    finally:
        subprocess.run(["/bin/launchctl", "bootout", "gui/%d/%s" % (os.getuid(), label)], capture_output=True)


def run_coalition_kill(env):
    in_app, survived, dpid = coalition_kill_case(env, True)
    assert not in_app, "the daemon is not in the app's coalition"
    assert survived, "daemon and terminal survive the coalition kill"
    env.cli(env.bins[0], "--daemon-stop", "--force")
    end = time.time() + 5
    while alive(dpid) and time.time() < end:
        time.sleep(0.05)
    # Control: the old detached spawn shares the coalition and dies with the app.
    in_app, survived, dpid = coalition_kill_case(env, False)
    assert in_app and not survived, "control: a detached daemon dies with the app's coalition"


SCENARIOS = {
    "upgrade_three": run_upgrade_three,
    "cat_no_stall": run_cat_no_stall,
    "reboot": run_reboot,
    "app_crash": run_app_crash,
    "shutdown": run_shutdown,
    "coalition_kill": run_coalition_kill,
}


def main():
    args = sys.argv[1:]
    rounds, only, root = 1, None, os.environ.get("TMPDIR", "/tmp").rstrip("/") + "/dterm-e2e"
    bins = []
    i = 0
    while i < len(args):
        if args[i] == "--rounds":
            rounds = int(args[i + 1]); i += 2
        elif args[i] == "--only":
            only = args[i + 1]; i += 2
        elif args[i] == "--root":
            root = args[i + 1]; i += 2
        else:
            bins.append(os.path.abspath(args[i])); i += 1
    assert len(bins) == 2, __doc__
    failed = 0
    for r in range(rounds):
        for name, fn in SCENARIOS.items():
            if only and name != only:
                continue
            env = Env(root, "%s-%d" % (name, r), bins)
            t0 = time.time()
            try:
                fn(env)
                print("ok   %-14s round %d (%.1fs)" % (name, r + 1, time.time() - t0))
            except AssertionError as e:
                failed += 1
                print("FAIL %-14s round %d: %s" % (name, r + 1, e))
            finally:
                env.stop()
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
