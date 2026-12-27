#!/usr/bin/env python3
"""What the background service costs while little happens: CPU, wakeups and energy per second.

Each binary runs its own daemon (own HOME, socket and state; fake agents only), and the scenarios
run in turns, A B A B, for --rounds. Numbers come from proc_pid_rusage, which needs no admin rights;
energy is macOS's own estimate for the process. macOS only.

usage: daemon_energy.py --work DIR [--secs 5] [--rounds 5] [--only idle,waiting] A [B]
"""
import argparse, ctypes, json, os, shutil, signal, socket, statistics, subprocess, sys, threading, time

lib = ctypes.CDLL("/usr/lib/libproc.dylib")
FIELDS = {"user": 0, "system": 1, "idle_wk": 2, "intr_wk": 3, "energy_nj": 40}


class Tb(ctypes.Structure):
    _fields_ = [("n", ctypes.c_uint32), ("d", ctypes.c_uint32)]


tb = Tb()
ctypes.CDLL(None).mach_timebase_info(ctypes.byref(tb))


def usage(pid):
    buf = (ctypes.c_uint64 * 80)()
    assert lib.proc_pid_rusage(pid, 6, ctypes.byref(buf)) == 0, "the daemon is gone"
    v = {k: buf[2 + i] for k, i in FIELDS.items()}
    return {"cpu_ms": (v["user"] + v["system"]) * tb.n / tb.d / 1e6, "wakeups": v["idle_wk"] + v["intr_wk"], "mj": v["energy_nj"] / 1e6}


AGENT = '''#!/usr/bin/env python3
import json, sys, time
if "--input-format" not in sys.argv: print("Title"); sys.exit(0)
def out(o): sys.stdout.write(json.dumps(o, separators=(",", ":")) + "\\n"); sys.stdout.flush()
t = sys.stdin.readline()
while "control_request" in t[:40]: t = sys.stdin.readline()
out({"type": "system", "subtype": "init", "session_id": "s-%f" % time.time()})
if "ask" in t:
    out({"type": "control_request", "request_id": "r1", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "make deploy"}, "tool_use_id": "t1"}})
    time.sleep(600)
if "quiet" in t: time.sleep(600)
n = 0
while "stream" in t:
    n += 1
    out({"type": "stream_event", "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "word%d " % n}}})
    time.sleep(0.05)
'''

# name: (prompts, an app connected)
SCENARIOS = {
    "idle": ([], True),
    "waiting": (["ask"], True),
    "quiet": (["quiet"], True),
    "streaming5": (["stream"] * 5, True),
}


class Run:
    def __init__(self, work, binary, name):
        self.root = os.path.join(work, name)
        shutil.rmtree(self.root, ignore_errors=True)
        bindir = os.path.join(self.root, "home", ".local", "bin")
        os.makedirs(bindir)
        os.makedirs(os.path.join(self.root, "w"))
        p = os.path.join(bindir, "claude")
        open(p, "w").write(AGENT)
        os.chmod(p, 0o755)
        self.sock = os.path.join(self.root, "d.sock")
        threads = [{"id": "t-%d" % i, "group_idx": 0, "title": "chat %d" % i, "model_id": "claude-opus-5-5", "messages": [{"from_user": True, "text": "q"}, {"from_user": False, "text": "a " * 200}]} for i in range(40)]
        state = os.path.join(self.root, "state.json")
        json.dump({"version": 1, "groups": [{"path": self.root + "/w", "name": "w"}], "threads": threads}, open(state, "w"))
        env = {"HOME": self.root + "/home", "PATH": bindir + ":/usr/bin:/bin:/usr/sbin:/sbin", "SHELL": "/bin/sh", "USER": "bench", "TMPDIR": self.root, "DIRI_DAEMON_NO_LAUNCHD": "1", "DIRI_DAEMON_NO_REHOME": "1"}
        self.p = subprocess.Popen([binary, "--daemon", "--sock", self.sock, "--state", state], env=env, cwd=self.root, stdin=subprocess.DEVNULL,
                                  stdout=open(self.root + "/log", "w"), stderr=subprocess.STDOUT, start_new_session=True)
        for _ in range(200):
            try:
                self.c = socket.socket(socket.AF_UNIX)
                self.c.connect(self.sock)
                break
            except OSError:
                time.sleep(0.05)
        self.rx = 0
        self.tail = b""
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            while True:
                b = self.c.recv(1 << 16)
                if not b: return
                self.rx += len(b)
                self.tail = (self.tail + b)[-1 << 20:]
        except OSError:
            pass

    def send(self, o):
        self.c.sendall((json.dumps(o) + "\n").encode())

    def stop(self):
        kids = subprocess.run(["pgrep", "-P", str(self.p.pid)], capture_output=True, text=True).stdout.split()
        self.c.close()
        for pid in [self.p.pid] + [int(k) for k in kids]:
            try: os.kill(pid, signal.SIGKILL)
            except ProcessLookupError: pass
        self.p.wait()


def measure(work, binary, tag, scen, secs):
    prompts, _ = SCENARIOS[scen]
    r = Run(work, binary, tag + "-" + scen)
    try:
        r.send({"op": "set_default_perm_mode", "mode": "ask"})
        for p in prompts: r.send({"op": "send", "thread_id": "", "prompt": p, "model_id": "claude-opus-5-5", "cwd": r.root + "/w", "group_idx": 0})
        time.sleep(2.5)
        agents = len(subprocess.run(["pgrep", "-P", str(r.p.pid)], capture_output=True, text=True).stdout.split())
        assert agents == len(prompts), "%s: %d agents, wanted %d" % (scen, agents, len(prompts))  # the work really ran
        a, rx, t0 = usage(r.p.pid), r.rx, time.time()
        time.sleep(secs)
        b, dt = usage(r.p.pid), time.time() - t0
        assert scen != "streaming5" or r.rx - rx > 1000, "nothing streamed"
        assert scen != "waiting" or b"make deploy" in r.tail, "nothing asked"
        return {k: (b[k] - a[k]) / dt for k in a}
    finally:
        r.stop()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", required=True)
    ap.add_argument("--secs", type=float, default=5)
    ap.add_argument("--rounds", type=int, default=5)
    ap.add_argument("--only", default="")
    ap.add_argument("bins", nargs="+")
    a = ap.parse_args()
    work = os.path.realpath(a.work)
    if "/.diri-odin" in work + "/" and "worktrees" not in work: sys.exit("not in the real ~/.diri-odin")
    bins = [os.path.abspath(b) for b in a.bins]
    for scen in [s for s in SCENARIOS if not a.only or s in a.only.split(",")]:
        got = [[] for _ in bins]
        for rnd in range(a.rounds):
            for i in (range(len(bins)) if rnd % 2 == 0 else reversed(range(len(bins)))):
                got[i].append(measure(work, bins[i], "AB"[i], scen, a.secs))
        for i, rows in enumerate(got):
            cell = lambda k, f: "%s [%s..%s]" % tuple(f % x for x in (statistics.median(r[k] for r in rows), min(r[k] for r in rows), max(r[k] for r in rows)))
            print("%-11s %s  cpu ms/s %s  wakeups/s %s  mJ/s %s" % (scen, "AB"[i], cell("cpu_ms", "%.2f"), cell("wakeups", "%.1f"), cell("mj", "%.2f")), flush=True)


if __name__ == "__main__":
    main()
