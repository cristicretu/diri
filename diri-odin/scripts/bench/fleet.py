#!/usr/bin/env python3
"""Hundreds of agents working at once, through a private daemon with its own home, socket and state.

The agents are fleet_agent.c: real processes with real pipes that write Claude's stream-json, ~1 MB
each, so what is measured is Diri and not the model CLI. Every piece of text carries its number and
the time it was written. A client on the daemon's socket (what the app is) reports:

  ready      first send to the last agent's first text
  late       written by the agent to read by the client, p50 / p95 / p99 / max
  answer     how long the daemon takes to answer a command while all of them stream
  lost       pieces of text that never arrived, or are missing from the saved chat
  daemon     CPU (% of one core) and footprint

usage: fleet.py --work DIR [--diri build/diri-odin] [--agents 500] [--rate 20] [--secs 20] [--json FILE]
"""
import argparse, collections, ctypes, json, os, re, shutil, signal, socket, subprocess, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("--work", required=True); ap.add_argument("--diri", default="build/diri-odin")
ap.add_argument("--agents", type=int, default=500); ap.add_argument("--rate", type=float, default=20)
ap.add_argument("--secs", type=float, default=20); ap.add_argument("--tool-every", type=int, default=100)
ap.add_argument("--pad", type=int, default=0, help="extra letters in every piece: 250 makes a 100 KB reply in 20 s")
ap.add_argument("--nofile", type=int, default=256, help="open files the daemon may start with (256 is what launchd gives)")
ap.add_argument("--upgrade", help="another build: the daemon switches to it while all agents write")
ap.add_argument("--kill", action="store_true", help="kill -9 every agent at once and see that the daemon notices")
ap.add_argument("--json"); ap.add_argument("--profile", help="write a `sample` of the streaming daemon here")
a = ap.parse_args()
a.diri = os.path.abspath(a.diri); a.work = os.path.realpath(a.work); here = os.path.dirname(os.path.abspath(__file__))
lib = ctypes.CDLL("/usr/lib/libproc.dylib")


def usage(pid):  # rusage_info_v2: user and system time (mach ticks), phys_footprint
    buf = (ctypes.c_uint64 * 64)()
    if lib.proc_pid_rusage(pid, 2, ctypes.byref(buf)) != 0: return 0, 0
    return (buf[2] + buf[3]) * 125 / 3 / 1e9, buf[2 + 7] / 1e6


def now_us(): return time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) // 1000


shutil.rmtree(a.work, ignore_errors=True)
for d in ("home/.claude", "bin", "arena", "home/tmp"): os.makedirs(f"{a.work}/{d}")
subprocess.run(["clang", "-O2", "-o", f"{a.work}/bin/claude", f"{here}/fleet_agent.c"], check=True)
subprocess.run(["git", "init", "-q", f"{a.work}/arena"], check=True)
ids = [f"t-fleet-{i}" for i in range(a.agents)]
MODEL = "claude-opus-5-5"
json.dump({"version": 1, "prefs": {"onboarding_completed": True, "default_model": MODEL, "last_active_thread_id": ids[0]},
           "groups": [{"name": "arena", "path": f"{a.work}/arena"}],
           "threads": [{"id": t, "group_idx": 0, "title": f"Agent {i}", "cwd": f"{a.work}/arena", "model_id": MODEL, "last_provider": "claude", "claude_sid": "",
                        "codex_sid": "", "gemini_sid": "", "running": False, "pinned": False, "archived": False, "last_error": "", "updated_at": 1796700000 - i,
                        "messages": [{"from_user": True, "model_id": MODEL, "text": "hi", "steps": []}, {"from_user": False, "model_id": MODEL, "text": "Hello.", "steps": []}]}
                       for i, t in enumerate(ids)]}, open(f"{a.work}/state.json", "w"))
env = {"HOME": f"{a.work}/home", "TMPDIR": f"{a.work}/home/tmp", "PATH": f"{a.work}/bin:/usr/bin:/bin", "USER": "bench", "SHELL": "/bin/sh", "DIRI_DAEMON_NO_LAUNCHD": "1", "DIRI_TELEMETRY": "0", "DO_NOT_TRACK": "1",
       "ANTHROPIC_API_KEY": "sk-bench-dummy", "FLEET_RATE": str(a.rate), "FLEET_SECS": str(a.secs), "FLEET_TOOL_EVERY": str(a.tool_every), "FLEET_PAD": str(a.pad)}
sockp = f"/tmp/fleet-{os.getpid()}.sock"
daemon = subprocess.Popen(["/bin/sh", "-c", f"ulimit -Sn {a.nofile}; exec \"$0\" \"$@\"", a.diri, "--daemon", "--sock", sockp, "--state", f"{a.work}/state.json"],
                          env=env, stdout=open(f"{a.work}/daemon.out", "w"), stderr=subprocess.STDOUT)
DELTA = re.compile(rb'"thread_id":"t-fleet-(\d+)"')
PIECE = re.compile(rb"#(\d+)@(\d+) ")


class Client:
    def __init__(self, tail):
        for _ in range(200):
            try: self.s = socket.socket(socket.AF_UNIX); self.s.connect(sockp); break
            except OSError: time.sleep(0.02)
        self.late, self.seen, self.first, self.bytes, self.events = [], [set() for _ in ids], {}, 0, collections.Counter()
        self.done, self.answers, self.lock = set(), [], threading.Lock()
        if tail: self.send({"op": "get_state", "tail": True})  # as the app: states carry only what changed
        threading.Thread(target=self.read, daemon=True).start()

    def send(self, o): self.s.sendall((json.dumps(o) + "\n").encode())

    def read(self):
        buf = b""
        while True:
            try: b = self.s.recv(1 << 20)
            except OSError: return
            if not b: out["dropped"] = True; return
            t = now_us(); self.bytes += len(b); buf += b
            *lines, buf = buf.split(b"\n")
            for l in lines:
                ev = l[7:l.find(b'"', 7)]; self.events[ev.decode()] += 1
                if ev == b"delta":
                    m = DELTA.search(l[:80])
                    if not m: continue
                    i = int(m[1]); self.first.setdefault(i, t)
                    for p in PIECE.finditer(l): self.late.append((t, t - int(p[2]))); self.seen[i].add(int(p[1]))
                elif ev == b"done":
                    m = DELTA.search(l); m and self.done.add(int(m[1]))
                elif ev == b"pong": self.answers.append(t)


def pct(v, p): return sorted(v)[min(len(v) - 1, int(len(v) * p))] / 1000 if v else float("nan")


out = {"agents": a.agents, "rate": a.rate, "secs": a.secs}
try:
    c = Client(True); time.sleep(1); out["rest_mb"] = round(usage(daemon.pid)[1], 1)
    t0 = now_us(); cpu_start = usage(daemon.pid)[0]
    for i, t in enumerate(ids):
        c.send({"op": "send", "thread_id": t, "group_idx": 0, "model_id": MODEL, "effort": "high", "mode": "auto", "perm_mode": "full", "prompt": "hi", "cwd": f"{a.work}/arena"})
    while len(c.first) < a.agents and now_us() - t0 < 60e6 and daemon.poll() is None: time.sleep(0.01)
    out["started"] = len(c.first); out["ready_ms"] = round((max(c.first.values()) - t0) / 1000) if c.first else None
    out["start_cpu_s"] = round(usage(daemon.pid)[0] - cpu_start, 2)
    t1 = now_us(); cpu0, _ = usage(daemon.pid); window = max(3, a.secs - (t1 - t0) / 1e6 - 2); end = t1 + window * 1e6
    if a.profile: subprocess.Popen(["sample", str(daemon.pid), "3", "-file", a.profile], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if a.upgrade:  # the daemon switches to another build under working agents (daemon_handoff.odin): the same process, sockets and agents
        c.send({"op": "daemon_upgrade", "exe": os.path.abspath(a.upgrade), "force": True}); u = now_us()
        while not c.events["daemon_upgraded"] and now_us() - u < 60e6 and daemon.poll() is None: time.sleep(0.005)
        out["upgrade_ms"] = round((now_us() - u) / 1000) if c.events["daemon_upgraded"] else None
    if a.kill:  # every agent dies at once, as when the Mac runs out of memory
        kids = subprocess.run(["pgrep", "-P", str(daemon.pid), "-f", f"{a.work}/bin/claude"], capture_output=True, text=True).stdout.split()
        k = now_us()
        for p in kids: os.kill(int(p), signal.SIGKILL)
        while now_us() - k < 60e6 and subprocess.run(["pgrep", "-P", str(daemon.pid), "-f", f"{a.work}/bin/claude"], capture_output=True).stdout: time.sleep(0.02)
        out["killed"], out["cleared_ms"] = len(kids), round((now_us() - k) / 1000)
        time.sleep(1); st = json.load(open(f"{a.work}/state.json")); out["still_running"] = sum(t.get("running", False) for t in st["threads"])
    ask, peak = [], 0  # a second connection, as another window is: connect to the state it asked for
    while now_us() < end and daemon.poll() is None:
        s = socket.socket(socket.AF_UNIX); q = now_us()
        try:
            s.connect(sockp); s.settimeout(20); s.sendall(b'{"op":"get_state","tail":true}\n'); got = b""
            while b'"msg_all"' not in got:
                b = s.recv(1 << 20)
                if not b: raise OSError
                got = got[-16:] + b
            ask.append(now_us() - q)
        except OSError: ask.append(20_000_000)
        s.close(); peak = max(peak, usage(daemon.pid)[1]); time.sleep(0.25)
    cpu1, mb = usage(daemon.pid); t2 = now_us()
    lat = [d for t, d in c.late if t1 < t < t2]
    out |= {"late_ms": {k: round(pct(lat, p), 2) for k, p in (("p50", .5), ("p95", .95), ("p99", .99), ("max", 1))}, "pieces_per_s": round(len(lat) / ((t2 - t1) / 1e6)),
            "answer_ms": {"p50": round(pct(ask, .5), 1), "max": round(pct(ask, 1), 1)}, "daemon_cpu_pct": round(100 * (cpu1 - cpu0) / ((t2 - t1) / 1e6), 1), "daemon_peak_mb": round(peak, 1)}
    wait = now_us()
    while now_us() - wait < (a.secs + 30) * 1e6 and daemon.poll() is None and len(c.done) < len(c.first): time.sleep(0.1)
    time.sleep(1); want = int(a.rate * a.secs)  # text before a tool call is shortened in the saved chat by design: check what follows the last one
    last = set(range((want - 1) // a.tool_every * a.tool_every if a.tool_every else 0, want))
    st = json.load(open(f"{a.work}/state.json")); saved = {t["id"]: t for t in st["threads"]}
    txt = [saved[t]["messages"][-1]["text"] if t in saved else "" for t in ids]
    out |= {"finished": len(c.done), "lost_live": sum(want - len(s) for s in c.seen), "lost_saved": sum(len(last - set(map(int, re.findall(r"#(\d+)@", x)))) for x in txt),
            "mb_sent": round(c.bytes / 1e6, 1), "events": dict(c.events.most_common(8)), "daemon_alive": daemon.poll() is None, "after_mb": round(usage(daemon.pid)[1], 1)}
finally:
    stop = now_us()
    subprocess.run([a.diri, "--daemon-stop", "--sock", sockp], env=env, capture_output=True, timeout=20)
    try:
        daemon.wait(5)
        out["stop_ms"] = round((now_us() - stop) / 1000)
    except Exception:
        if os.environ.get("FLEET_SAMPLE"): subprocess.run(["sample", str(daemon.pid), "1", "-file", os.environ["FLEET_SAMPLE"]], capture_output=True)
        daemon.kill()
        out["stop_ms"] = None  # had to be killed
    print(json.dumps(out, indent=1))
    if a.json: json.dump(out, open(a.json, "w"))
