#!/usr/bin/env python3
"""Runs "Diri Bench.app" (window_app.sh) on a made-up home and reports what its real window does.

The window opens behind everything else and never takes focus; it has to stay partly visible, since
macOS stops drawing a covered window. Times are from the input to the display showing the frame
(CAMetalDrawable.presentedTime); macOS gives none for the
first frame of a launch or after a long rest, nor for frames of a window being resized. Streaming runs use the real Claude CLI against a fake API here.

usage: window.py --app 'OUT/Diri Bench.app' --work DIR --arena DIR [--cases start,relaunch,rest,covered,type,scroll,long,new,firstword,stream,chatlock,perthread,resize,views,tour,marks,think,term,hidden,tag,first,shot] [--at X,Y] [--size 1600x1000] [--secs 20] [--json summary.json]
"""
import argparse, ctypes, json, os, shutil, socket, statistics, subprocess, sys, threading, time
from http.server import ThreadingHTTPServer
import tokens

ap = argparse.ArgumentParser()
ap.add_argument("--app", required=True); ap.add_argument("--work", required=True); ap.add_argument("--arena", required=True)
ap.add_argument("--cases", default="rest,type,scroll,long,new,resize,stream"); ap.add_argument("--at", default="200,120")
ap.add_argument("--size", default="1600x1000"); ap.add_argument("--secs", type=float, default=20)
ap.add_argument("--state", default="long", help="which make_states.py file: seeded, long, scale20; or a path")
ap.add_argument("--front", action="store_true", help="above other windows (still without focus)")
ap.add_argument("--no-front", action="store_true", help="never order the window in front even if covered")
ap.add_argument("--json", default="", help="optional path to write machine-readable summary JSON")
a = ap.parse_args()
a.app, a.arena, a.work = os.path.abspath(a.app), os.path.realpath(a.arena), os.path.realpath(a.work)
exe = f"{a.app}/Contents/MacOS/diri-odin"
home = f"{a.work}/home"; data = f"{home}/.diri-odin"; W, H = map(int, a.size.split("x")); X, Y = map(int, a.at.split(","))
summary = {"schema_version": 1, "cases": {}}


def _proc_tree_pids(roots):
    out = subprocess.check_output(["ps", "-axo", "pid=,ppid="], text=True)
    kids = {}
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2:
            p, pp = int(parts[0]), int(parts[1])
            kids.setdefault(pp, []).append(p)
    seen, stack = set(), [p for p in roots if p]
    while stack:
        p = stack.pop()
        if p in seen: continue
        seen.add(p)
        stack.extend(kids.get(p, ()))
    return sorted(seen)


def _phys_footprint_mb(pid):
    try:
        libproc = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
        # rusage_info_v4 is 296 bytes; ri_phys_footprint is uint64 at byte offset 72.
        buf = (ctypes.c_ubyte * 512)()
        if libproc.proc_pid_rusage(ctypes.c_int(pid), ctypes.c_int(4), ctypes.byref(buf)) == 0:
            val = int.from_bytes(bytes(buf[72:80]), "little")
            return val / (1024 * 1024)
    except Exception:
        pass
    return 0.0


def sample_tree_footprint_mb(roots, duration_s=4.0, interval_s=0.25):
    samples = []
    t_end = time.monotonic() + duration_s
    while time.monotonic() < t_end:
        pids = _proc_tree_pids(roots)
        samples.append(sum(_phys_footprint_mb(p) for p in pids))
        time.sleep(interval_s)
    samples.sort()
    if not samples:
        return {"p50_mb": 0.0, "p95_mb": 0.0, "max_mb": 0.0, "samples": 0}
    p95_idx = min(len(samples) - 1, int(round(0.95 * (len(samples) - 1))))
    return {
        "p50_mb": round(statistics.median(samples), 1),
        "p95_mb": round(samples[p95_idx], 1),
        "max_mb": round(samples[-1], 1),
        "samples": len(samples),
    }


class App:
    def __init__(self, env):
        self.t0 = time.time()
        self.p = subprocess.Popen([exe], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(f"{a.work}/app.err", "a"), text=True, bufsize=1)

    def do(self, cmd, quiet=False):
        self.p.stdin.write(cmd + "\n"); self.p.stdin.flush()
        if cmd in ("front", "back"): return {}
        for line in self.p.stdout:
            if line.startswith('{"cmd"') or line.startswith('{"error"'):
                r = json.loads(line)
                if not quiet: print(f"  {cmd[:40]:<40}", json.dumps({k: v for k, v in r.items() if k not in ("cmd", "t_ms")})[1:-1].replace('"', ""), flush=True)
                return r
        raise SystemExit("the app went away: " + open(f"{a.work}/app.err").read()[-600:])

    def cpu(self, secs, label):
        s0 = self.do("stat", True); time.sleep(secs); s1 = self.do("stat", True)
        dt = max(0.001, (s1["t_ms"] - s0["t_ms"]) / 1000)
        cpu_pct = 100 * (s1["cpu_s"] - s0["cpu_s"]) / dt
        fps = (s1["frames"] - s0["frames"]) / dt
        s1["cpu_pct"] = round(cpu_pct, 2)
        s1["fps"] = round(fps, 1)
        print(f"  {label:<40} cpu {cpu_pct:.2f} % of a core, {fps:.1f} frames/s, {s1['footprint_mb']:.0f} MB, covered {s1['covered']}", flush=True)
        return s1

    def quit(self):
        try: self.p.stdin.write("quit\n"); self.p.stdin.close(); self.p.wait(8)
        except Exception: self.p.kill()


shutil.rmtree(a.work, ignore_errors=True)
for d in (f"{home}/.claude", data, f"{a.work}/bin", f"{home}/tmp"): os.makedirs(d, mode=0o700)
here = os.path.dirname(os.path.abspath(__file__))
subprocess.run([sys.executable, f"{here}/make_states.py", f"{a.work}/states", a.arena], check=True, capture_output=True)
shutil.copy(a.state if "/" in a.state else f"{a.work}/states/{a.state}.json", f"{data}/state.json")
json.dump({"x": X, "y": Y, "w": W, "h": H, "zoomed": False, "fullscreen": False}, open(f"{data}/window.json", "w"))
json.dump({"hasCompletedOnboarding": True, "bypassPermissionsModeAccepted": True, "projects": {a.arena: {"hasTrustDialogAccepted": True}}}, open(f"{home}/.claude.json", "w"))
os.symlink(os.path.realpath(shutil.which("claude")), f"{a.work}/bin/claude")
srv = ThreadingHTTPServer(("127.0.0.1", 0), tokens.StreamH); srv.daemon_threads = True; srv.think = 0
srv.read_files, srv.cwd, srv.secs = False, a.arena, a.secs; srv.handle_error = lambda *x: None
threading.Thread(target=srv.serve_forever, daemon=True).start()
env = {"HOME": home, "CFFIXED_USER_HOME": home, "TMPDIR": f"{home}/tmp", "PATH": f"{a.work}/bin:/usr/bin:/bin", "USER": "bench", "DIRI_DAEMON_NO_LAUNCHD": "1",
       "DIRI_TELEMETRY": "0", "DO_NOT_TRACK": "1", "ANTHROPIC_API_KEY": "sk-bench-dummy", "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{srv.server_port}",
       "ENABLE_TOOL_SEARCH": "true", "WB_RESIZE_SHOTS": a.work, **{k: v for k, v in os.environ.items() if k.startswith(("WB_", "DIRI_PERF", "DIRI_LIQUID_GLASS"))}, "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"}
sock = f"{data}/daemon.sock"
daemon = subprocess.Popen([exe, "--daemon", "--sock", sock, "--state", f"{data}/state.json"], env=env, stdout=open(f"{a.work}/daemon.out", "w"), stderr=subprocess.STDOUT)
app = None


def send(prompt, tid):
    s = socket.socket(socket.AF_UNIX); s.connect(sock)
    s.sendall((json.dumps({"op": "send", "thread_id": tid, "group_idx": 0, "model_id": tokens.MODEL, "effort": "high", "mode": "auto", "perm_mode": "full", "prompt": prompt, "cwd": a.arena}) + "\n").encode())
    time.sleep(0.3); s.close()


try:
    for _ in range(100):
        if os.path.exists(sock): break
        time.sleep(0.05)
    cases = [x.strip() for x in a.cases.split(",") if x.strip()]
    if "start" in cases:
        starts = []
        for i in range(6):
            app = App(env); s = app.do("stat", True); time.sleep(0.6); s = app.do("stat", True)
            starts.append(round(s["first_frame_ms"], 1))
            print(f"start {i}: process start to the first frame handed to the display {s['first_frame_ms']:.0f} ms, {s['footprint_mb']:.0f} MB", flush=True); app.quit()
        summary["cases"]["start"] = {"first_frame_ms": starts, "median_ms": round(statistics.median(starts), 1)}
    if "relaunch" in cases:
        restarts = []
        for i in range(5):
            app = App(env); s = app.do("stat", True); time.sleep(0.4); s = app.do("stat", True)
            restarts.append(round(s["first_frame_ms"], 1))
            print(f"relaunch {i}: warm-daemon relaunch first frame {s['first_frame_ms']:.0f} ms, {s['footprint_mb']:.0f} MB", flush=True); app.quit()
        summary["cases"]["relaunch"] = {"first_frame_ms": restarts, "median_ms": round(statistics.median(restarts), 1)}
    app = App(env); time.sleep(2.5)
    if a.front and not a.no_front: app.do("front")
    s = app.do("stat")
    if s["covered"] and not a.no_front: app.do("front"); time.sleep(0.5); print("was covered: moved above the other windows"); app.do("stat")
    mid = f"{W // 2} {H // 2}"
    for c in cases:
        if c in ("start", "relaunch"): continue
        print(c, flush=True)
        if c == "rest":
            time.sleep(12); r = app.cpu(10, "at rest, nothing running")
            summary["cases"]["rest"] = {"cpu_pct": r["cpu_pct"], "fps": r["fps"], "footprint_mb": round(r["footprint_mb"], 1), "covered": r["covered"]}
        elif c == "covered":
            app.do("back"); time.sleep(2); r = app.cpu(10, "covered idle")
            summary["cases"]["covered"] = {"cpu_pct": r["cpu_pct"], "fps": r["fps"], "footprint_mb": round(r["footprint_mb"], 1), "covered": r["covered"]}
            if a.front: app.do("front")
        elif c == "type":
            r = app.do("type 60 130"); app.do("clear", True)
            summary["cases"]["type"] = r
        elif c == "first":  # the first key after the app sat still
            for i in range(4): time.sleep(12); app.do("type 1 10"); app.do(f"shot {a.work}/first{i}.png", True)
            app.do("clear", True)
        elif c == "scroll": app.do("combo 22 8"); time.sleep(0.3); app.do(f"scroll {mid} 60 240"); app.do(f"scroll {mid} -60 240")
        elif c == "long":
            res_long = [app.do(f"combo {k} 8") for k in (22, 18, 22, 19, 22)]
            summary["cases"]["long"] = res_long
        elif c == "firstword":
            app.do("combo 17 8", True); time.sleep(0.2)
            app.do("text hello", True)
            t_enter = time.monotonic()
            enter_res = app.do("combo 36 0")
            watch_res = app.do("watch 2500")
            elapsed_ms = round((time.monotonic() - t_enter) * 1000.0, 1)
            print(f"  {'firstword elapsed':<40} {elapsed_ms} ms", flush=True)
            summary["cases"]["firstword"] = {"enter": enter_res, "watch": watch_res, "window_ms": elapsed_ms}
        elif c == "tour":  # every chat once, scrolled both ways
            for k in (18, 19, 20, 21, 23, 22) * 2:
                app.do(f"combo {k} 8"); app.do(f"scroll {mid} 80 120"); app.do(f"scroll {mid} -80 120")
            app.do(f"scroll 120 {H // 2} -40 120")
        elif c == "views":
            app.do("combo 18 8", True)
            for name, code, mods in (("sidebar away", 11, 8), ("sidebar back", 11, 8), ("palette", 40, 8)): print(" ", name); app.do(f"combo {code} {mods}"); app.do(f"shot {a.work}/v-{name[:7].strip()}.png", True)
            app.do("type 12 120"); app.do("combo 53 0")
            print("  settings"); app.do("combo 43 8"); app.do(f"shot {a.work}/v-settings.png", True); app.do(f"scroll {mid} -20 120"); app.do("combo 53 0")
            print("  split"); app.do("combo 2 8"); app.do(f"shot {a.work}/v-split.png", True); app.do(f"scroll {W * 2 // 5} {H // 2} 40 120"); app.do(f"scroll {W * 4 // 5} {H // 2} 40 120")
        elif c == "marks":  # working marks under the sidebar's edges, then with a menu over them
            srv.think = 25
            ids = [t["id"] for t in json.load(open(f"{data}/state.json"))["threads"]][:24]
            for t in ids[:12]: send("replay marks", t)
            time.sleep(3)
            for i in range(6): app.do(f"scroll 120 {H // 2} -7 5", True); time.sleep(0.3); app.do(f"shot {a.work}/marks{i}.png", True)
            app.cpu(3, "12 chats waiting, sidebar scrolled")
            app.do("combo 40 8", True); time.sleep(0.4); app.do(f"shot {a.work}/marks-palette.png", True); app.cpu(3, "the same with the palette open"); app.do("combo 53 0", True)
            app.do("combo 37 9", True); time.sleep(0.5); app.do(f"shot {a.work}/marks-light.png", True); srv.think = 0
        elif c == "shot": app.do(f"shot {a.work}/shot.png")
        elif c == "new":
            res_new = []
            for _ in range(5): res_new.append(app.do("combo 17 8")); app.do("combo 18 8", True)
            summary["cases"]["new"] = res_new
        elif c == "resize": app.do("combo 22 8", True); app.do(f"resize {W - 500} {H - 200} 120"); app.do(f"resize {W} {H} 120")
        elif c == "think":  # a reply that hasn't started: the logo breathes
            srv.think = 9; send("replay think", "t-1796700000-c0"); time.sleep(2); app.do("combo 18 8"); time.sleep(1)
            app.cpu(3, "waiting for a reply to start")
            for i in range(4): app.do(f"shot {a.work}/think{i}.png", True); time.sleep(0.3)
            srv.think = 0
        elif c == "term":
            def run(line): app.do("text " + line, True); app.do("combo 36", True)
            app.do("combo 38 8"); time.sleep(1.5)
            run("printf '\\033]9;4;3\\a'; while sleep 0.02; do date +%N; done"); time.sleep(1)
            app.cpu(3, "terminal printing 50 lines/s, shown"); app.do("watch 3000")
            for i in range(3): app.do(f"shot {a.work}/term{i}.png", True); time.sleep(0.3)
            app.do("combo 19 8"); time.sleep(1); app.cpu(4, "the same terminal, hidden"); app.do(f"shot {a.work}/term-hidden.png", True)
        elif c == "tag":  # a tagged agent's reply streams into the chat it was tagged from
            app.do("combo 18 8", True); app.do("text @Sonnet say something", True); app.do("combo 53 0", True); app.do("combo 36", True); time.sleep(5)
            app.do("watch 3000"); app.do(f"shot {a.work}/tag0.png", True); time.sleep(2); app.do(f"shot {a.work}/tag1.png", True)
        elif c == "hidden":  # a hidden tab's row follows its program: working, done, gone
            app.do("combo 38 8"); time.sleep(1.5); app.do("text printf '\\033]9;4;3\\a'; sleep 6; printf '\\033]9;4;0\\a'; sleep 5; exit", True); app.do("combo 36", True); time.sleep(1.5)
            app.do("combo 19 8")
            for i, wait in enumerate((1, 6, 5)): time.sleep(wait); app.do(f"shot {a.work}/hidden{i}.png", True)
        elif c == "stream":
            for i in range(5): send(f"replay stream {i}", f"t-1796700000-c{i}")
            time.sleep(4); app.do("combo 18 8"); time.sleep(1); app.cpu(4, "five chats streaming")
            tree_fp = sample_tree_footprint_mb([app.p.pid, daemon.pid], duration_s=4.0)
            print(f"  {'process-tree footprint (A7)':<40} p50 {tree_fp['p50_mb']} MB, p95 {tree_fp['p95_mb']} MB, max {tree_fp['max_mb']} MB", flush=True)
            app.do("watch 4000"); tr = app.do("type 60 130"); app.do("clear", True); app.do(f"scroll {mid} 30 240"); app.do(f"scroll {mid} -60 240"); app.cpu(8, "five chats streaming, later")
            summary["cases"]["stream"] = {"tree_footprint": tree_fp, "typing": tr}
        elif c == "chatlock":
            for i in range(5): send(f"replay lock {i}", f"t-1796700000-c{i}")
            time.sleep(2); app.do("combo 18 8", True); time.sleep(0.5)
            tr = app.do("type 60 130")
            ent = app.do("combo 36 0")
            summary["cases"]["chatlock"] = {"typing": tr, "enter": ent}
        elif c == "perthread":
            app.quit(); app = None
            daemon.terminate()
            try: daemon.wait(6)
            except subprocess.TimeoutExpired: daemon.kill()
            fp_by_state = {}
            for name in ("seeded", "scale20"):
                shutil.copy(f"{a.work}/states/{name}.json", f"{data}/state.json")
                daemon = subprocess.Popen([exe, "--daemon", "--sock", sock, "--state", f"{data}/state.json"], env=env, stdout=open(f"{a.work}/daemon.out", "a"), stderr=subprocess.STDOUT)
                for _ in range(100):
                    if os.path.exists(sock): break
                    time.sleep(0.05)
                app = App(env); time.sleep(2.5)
                st_pt = app.do("stat", True)
                fp_by_state[name] = round(st_pt["footprint_mb"], 1)
                print(f"  perthread {name:<30} {fp_by_state[name]} MB", flush=True)
                app.quit(); app = None
                daemon.terminate()
                try: daemon.wait(6)
                except subprocess.TimeoutExpired: daemon.kill()
            delta_mb = round((fp_by_state["scale20"] - fp_by_state["seeded"]) / 15.0, 2)
            print(f"  {'per-thread memory (A10)':<40} {delta_mb} MB/thread (5->{fp_by_state['seeded']} MB, 20->{fp_by_state['scale20']} MB)", flush=True)
            summary["cases"]["perthread"] = {"seeded_mb": fp_by_state["seeded"], "scale20_mb": fp_by_state["scale20"], "mb_per_thread": delta_mb}
            # Restart daemon + app for any remaining cases.
            shutil.copy(a.state if "/" in a.state else f"{a.work}/states/{a.state}.json", f"{data}/state.json")
            daemon = subprocess.Popen([exe, "--daemon", "--sock", sock, "--state", f"{data}/state.json"], env=env, stdout=open(f"{a.work}/daemon.out", "a"), stderr=subprocess.STDOUT)
            for _ in range(100):
                if os.path.exists(sock): break
                time.sleep(0.05)
            app = App(env); time.sleep(2.0)
    if a.json:
        with open(a.json, "w") as jf:
            json.dump(summary, jf, indent=2)
        print(f"wrote summary JSON: {a.json}", flush=True)
finally:
    if app: app.quit()
    daemon.terminate()
    try: daemon.wait(6)
    except subprocess.TimeoutExpired: daemon.kill()
