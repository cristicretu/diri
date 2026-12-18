#!/usr/bin/env python3
"""On-screen ADEMark Track A for Diri on Windows (zqkra/ademark TESTS.md §2, A1-A11).

ADEMark's own harness is macOS-only (ScreenCaptureKit, Vision, CGEvent, a dedicated macOS user).
This runner keeps its tests and rules and swaps the instruments: `ademark-win` (Windows.Graphics.Capture,
Windows.Media.Ocr, SendInput, a per-process sampler) and `replay_server.py` (ADEMark's replay server in
stdlib Python, fed ADEMark's own session files). No model is called and no token is spent.

The Diri under test is a separate copy: its own HOME (state, daemon socket, logs), its own
CLAUDE_CONFIG_DIR, and ANTHROPIC_BASE_URL at the replay server. A running Diri of yours is never touched.

usage:
  python scripts/bench/windows/ademark_windows.py --exe build/windows/diri-odin.exe \
      --ademark-dir <zqkra/ademark> --work C:/ademark-work [--tests A1,A2,...|all|quick] [--label after]

Build the instrument first: dotnet build scripts/bench/windows/AdemarkWin -c Release -o <dir>, and pass
--tool <dir>/ademark-win.exe (default: AdemarkWin/bin/Release/.../ademark-win.exe).

Differences from an official ADEMark run, all listed in the result notes: Windows instead of macOS, no
`sudo purge` before A1 (Windows needs admin to empty the standby list), the machine is the developer's
own (the quiet gate is relaxed to 0.5 cores when 0.1 is never reached), memory is the private working
set (Task Manager's "Memory") instead of macOS phys_footprint, and the display is whatever this PC has.
"""
import argparse, json, os, shutil, statistics, subprocess, sys, time

HERE = os.path.dirname(os.path.abspath(__file__))
WIN_W, WIN_H, WIN_X, WIN_Y = 1600, 1000, 100, 40
PROBE = "ademarkqz"

# Calibration for Diri at 1600x1000 DIP (ADEMark's 1600x1000 points), window-relative DIP. The runner
# multiplies sizes, regions and points by the window's DPI / 96, so any display scale gives the same layout.
HOME_COMPOSER = "550,362,810,50"      # the Home draft's text line
HOME_CLICK = "900,387"
THREAD_RECT = "380,50,1200,780"       # the transcript of an open chat
THREAD_COMPOSER = "390,880,1000,60"   # an open chat's composer (recalibrated by `calibrate`)
THREAD_CLICK = "900,905"
MASKS = ["0,860,370,140"]             # sidebar footer (today's cost ticks)

ALL = ["A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9", "A11"]
QUICK = ["A1", "A2", "A3", "A4", "A5", "A6"]


def median(xs):
    return round(statistics.median(xs), 2) if xs else None


def adaptive_done(vals):
    """TESTS.md §1.3: 6 to 10 valid runs; stop when the 95 % interval of the median is within 5 % (or 16.7 ms)."""
    n = len(vals)
    if n < 6:
        return False
    if n >= 10:
        return True
    s = sorted(vals)
    # Distribution-free ranks for the median's 95 % interval (binomial, p = 0.5).
    from math import comb
    lo, best = 0, None
    for k in range(n // 2 + 1):
        cover = sum(comb(n, i) for i in range(k, n - k + 1)) / 2 ** n
        if cover >= 0.95:
            best = k
    if best is None:
        return False
    half = (s[n - 1 - best] - s[best]) / 2
    return half <= max(0.05 * statistics.median(s), 16.7)


class Bench:
    def __init__(self, opts):
        self.o = opts
        self.scale = 1.0  # the window's DPI / 96, read at each launch
        self.work = os.path.abspath(opts.work)
        self.home = os.path.join(self.work, "home")
        self.arena = os.path.join(self.work, "arena")
        self.logs = os.path.join(self.work, "logs", opts.label)
        os.makedirs(self.logs, exist_ok=True)
        self.replay_log = os.path.join(self.logs, "replay.jsonl")
        # A copy per label, so a rebuild never replaces the binary under test mid-run.
        bin_dir = os.path.join(self.work, "bin", opts.label)
        os.makedirs(bin_dir, exist_ok=True)
        self.exe = os.path.join(bin_dir, os.path.basename(opts.exe))
        shutil.copy2(os.path.abspath(opts.exe), self.exe)
        # --vs: a second build measured in turn with the first (A1, A2), so both see the same machine.
        self.variants = [(opts.label, self.exe)]
        if opts.vs:
            vs_dir = os.path.join(self.work, "bin", opts.label + "-vs")
            os.makedirs(vs_dir, exist_ok=True)
            vs_exe = os.path.join(vs_dir, os.path.basename(opts.vs))
            shutil.copy2(os.path.abspath(opts.vs), vs_exe)
            self.variants.append((opts.vs_label, vs_exe))
        self.tool = opts.tool
        self.results, self.notes = {}, []
        self.env = dict(os.environ)
        self.env.update({
            "HOME": self.home,
            "CLAUDE_CONFIG_DIR": os.path.join(self.work, "claude"),
            "ANTHROPIC_BASE_URL": f"http://127.0.0.1:{opts.port}",
            "ANTHROPIC_API_KEY": "sk-ant-replay",
            "DIRI_TELEMETRY": "0",
            "DO_NOT_TRACK": "1",
            "ADEMARK_WORKTREE": self.arena.replace("\\", "/"),
        })
        self.replay = None

    # ---- plumbing ------------------------------------------------------------------------------

    def tool_json(self, *args, check=False, timeout=600):
        # Output goes to a file, not a pipe: Diri, when the tool launches it, inherits the tool's stdout,
        # and a pipe would then stay open (and this call wait) for as long as Diri and its daemon run.
        out_path = os.path.join(self.logs, "tool-out.txt")
        with open(out_path, "w+", encoding="utf-8") as f:
            subprocess.run([self.tool, *map(str, args)], stdout=f, stderr=subprocess.DEVNULL, stdin=subprocess.DEVNULL,
                           env=self.env, timeout=timeout)
            f.seek(0)
            text = f.read()
        line = (text.strip().splitlines() or ["{}"])[-1]
        try:
            out = json.loads(line)
        except ValueError:
            out = {"ok": False, "error": text[-500:]}
        if check and not out.get("ok"):
            raise RuntimeError(f"{args[0]} failed: {out}")
        return out

    def display(self):
        """What the screen was: Remote Desktop runs the desktop at 32 Hz, which every screen-timed test sees."""
        ps = ("Get-CimInstance Win32_VideoController | ? { $_.CurrentRefreshRate } | "
              "Select-Object Name,CurrentRefreshRate,CurrentHorizontalResolution,CurrentVerticalResolution | ConvertTo-Json -Compress")
        r = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True)
        q = subprocess.run(["query", "user"], capture_output=True, text=True).stdout
        return {"dpi": round(self.scale * 96), "adapters": json.loads(r.stdout) if r.stdout.strip() else None,
                "session": next((l.split()[1] for l in q.splitlines() if l.startswith(">")), None)}

    def snapshot(self, why):
        """When a turn stalls: what each agent process waits on (its children and TCP connections)."""
        ps = ("Get-CimInstance Win32_Process | ? { $_.Name -eq 'claude.exe' -and $_.CommandLine -like '*stream-json*' } | % { "
              "\"claude $($_.ProcessId)\"; $p = $_.ProcessId; "
              "Get-CimInstance Win32_Process -Filter \"ParentProcessId=$p\" | % { \"  child $($_.ProcessId) $($_.Name)\" }; "
              "Get-NetTCPConnection -OwningProcess $p -ErrorAction SilentlyContinue | % { \"  tcp $($_.RemoteAddress):$($_.RemotePort) $($_.State)\" } }")
        r = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True)
        path = os.path.join(self.logs, f"snapshot-{why}-{int(time.time())}.txt")
        with open(path, "w", encoding="utf-8") as f:
            f.write(r.stdout)
        self.log(f"  snapshot: {path}")

    def log(self, *a):
        print(*a, flush=True)

    def bench_procs(self):
        """(gui pids, daemon pids, helper pids) of the copy under test, by command line."""
        ps = ("Get-CimInstance Win32_Process -Filter \"Name='diri-odin.exe'\" | "
              "Select-Object ProcessId,CommandLine | ConvertTo-Json -Compress")
        r = subprocess.run(["powershell", "-NoProfile", "-Command", ps], capture_output=True, text=True)
        rows = json.loads(r.stdout) if r.stdout.strip() else []
        rows = rows if isinstance(rows, list) else [rows]
        gui, daemon, helper = [], [], []
        exes = [e.lower() for _, e in getattr(self, "variants", [(None, self.exe)])]
        home_l = self.home.replace("\\", "/").lower()
        for row in rows:
            cmd = (row.get("CommandLine") or "").lower()
            if not any(e in cmd.replace("/", "\\") for e in exes) and home_l not in cmd.replace("\\", "/"):
                continue
            pid = row["ProcessId"]
            if "--daemon" in cmd:
                daemon.append(pid)
            elif "--mcp" in cmd or "--tui" in cmd:
                helper.append(pid)
            else:
                gui.append(pid)
        return gui, daemon, helper

    def gui(self):
        g, _, _ = self.bench_procs()
        return g[0] if g else None

    def wait(self, cond, timeout, step=0.1):
        end = time.time() + timeout
        while time.time() < end:
            if cond():
                return True
            time.sleep(step)
        return False

    def start_replay(self):
        sessions = os.path.join(self.o.ademark_dir, "bench", "replay", "sessions")
        self.replay = subprocess.Popen([sys.executable, "-I", os.path.join(HERE, "replay_server.py"), "--port", str(self.o.port),
                                        "--sessions", sessions, "--log", self.replay_log],
                                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=self.env)
        self.replay.stdout.readline()

    def replay_requests(self, since_ns, session=None):
        out = []
        if not os.path.exists(self.replay_log):
            return out
        with open(self.replay_log, encoding="utf-8") as f:
            for line in f:
                e = json.loads(line)
                if e["t_ns"] >= since_ns and e["path"] == "/v1/messages" and (session is None or e["session"] == session):
                    out.append(e)
        return out

    def kill_all(self):
        g, d, h = self.bench_procs()
        for pid in g + d + h:
            subprocess.run(["taskkill", "/F", "/T", "/PID", str(pid)], capture_output=True)
        self.wait(lambda: not any(self.bench_procs()), 10)

    def px(self, spec):
        """A window-relative DIP region or point in the window's pixels."""
        return ",".join(str(round(int(v) * self.scale)) for v in spec.split(","))

    def launch(self):
        subprocess.Popen([self.exe], cwd=self.arena, env=self.env)
        if not self.wait(lambda: self.gui() and self.tool_json("find", "--pid", self.gui()).get("ok"), 20):
            raise RuntimeError("Diri did not open a window")
        pid = self.gui()
        self.scale = self.tool_json("find", "--pid", pid).get("dpi", 96) / 96
        self.tool_json("window", "--pid", pid, "--size", f"{round(WIN_W * self.scale)}x{round(WIN_H * self.scale)}", "--pos", f"{WIN_X},{WIN_Y}", "--front")
        time.sleep(1.0)
        return pid

    def quit(self, timeout=45):
        pid = self.gui()
        if not pid:
            return True
        self.tool_json("close", "--pid", pid)
        return self.wait(lambda: not self.bench_procs()[0], timeout)

    def prepare(self):
        """A fresh state with onboarding done and the arena as the only project (RUNBOOK reset)."""
        self.kill_all()
        self.wait(lambda: not any(self.bench_procs()), 15)
        if os.path.exists(self.home) and not self.o.keep_state:
            for attempt in range(10):  # a killed daemon lets go of its files a moment after it is gone
                try:
                    shutil.rmtree(self.home)
                    break
                except PermissionError:
                    time.sleep(0.5)
        os.makedirs(os.path.join(self.home, ".diri-odin"), exist_ok=True)
        os.makedirs(self.env["CLAUDE_CONFIG_DIR"], exist_ok=True)
        state = os.path.join(self.home, ".diri-odin", "state.json")
        if not os.path.exists(state):
            with open(state, "w", encoding="utf-8") as f:
                json.dump({"version": 1, "prefs": {"onboarding_completed": True, "screensaver_off": True},
                           "groups": [{"name": "arena", "path": self.arena.replace("\\", "/")}], "threads": []}, f)

    def calibrate(self):
        """Untimed: open once at 1600x1000 so Diri saves that frame (ADEMark's launch() sets it), and check the
        composer region reads typed probe text. A wrong region would time out every run instead."""
        gui = self.launch()
        self.tool_json("click", "--pid", gui, "--at", self.px(HOME_CLICK))
        self.tool_json("keys", "--pid", gui, "--text", PROBE)
        time.sleep(0.5)
        text = self.tool_json("ocr", "--pid", gui, "--region", self.px(HOME_COMPOSER)).get("text", "")
        self.tool_json("keys", "--pid", gui, "--combo", "ctrl+a", "--combo", "backspace")
        size = self.tool_json("find", "--pid", gui)
        self.log(f"calibrate: window {size.get('w')}x{size.get('h')}, composer reads {text!r}")
        # Windows OCR splits and drops letters ("a emar qz"); any 3+ letter stretch of the probe will do.
        rep = PROBE * 4
        words = "".join(c if c.isalnum() else " " for c in text.lower()).split()
        if not any(w[i:i + 3] in rep for w in words for i in range(len(w) - 2)):
            shot = os.path.join(self.logs, "calibrate.png")
            self.tool_json("shot", "--pid", gui, "--out", shot)
            raise RuntimeError(f"the composer region does not read typed text (see {shot})")
        self.quit()
        # The daemon writes state as it exits; wait for it so the next launch is a clean cold start.
        self.wait(lambda: not any(self.bench_procs()), 30)

    def gate(self):
        r = self.tool_json("gate", "--max-cores", "0.1", "--for-s", "5", "--timeout-s", "15")
        if not r.get("ok"):
            r = self.tool_json("gate", "--max-cores", "0.5", "--for-s", "3", "--timeout-s", "30")
            self.notes.append("quiet gate relaxed to 0.5 cores")
        return r.get("ok", False)

    # ---- driving -------------------------------------------------------------------------------

    def new_thread(self, gui):
        self.tool_json("keys", "--pid", gui, "--combo", "ctrl+n")
        time.sleep(0.6)

    def send(self, gui, text, click=None):
        self.tool_json("click", "--pid", gui, "--at", click or self.px(HOME_CLICK))
        self.tool_json("keys", "--pid", gui, "--combo", "ctrl+a", "--combo", "backspace")
        self.tool_json("paste", "--pid", gui, "--text", text)
        time.sleep(0.4)
        self.tool_json("keys", "--pid", gui, "--enter")

    def seed_thread(self, gui, prompt="replay:seed", wait_text="unchanged", timeout=40):
        self.new_thread(gui)
        t = time.perf_counter_ns()
        self.send(gui, prompt)
        ok = self.wait(lambda: any(True for _ in self.replay_requests(t, prompt.split(":")[1].split(" ")[0])), timeout)
        time.sleep(1.5)
        return ok

    # ---- tests ---------------------------------------------------------------------------------

    def echo_launch(self):
        return self.tool_json("echo", "--launch", self.exe, "--cwd", self.arena, "--region", self.px(HOME_COMPOSER),
                              "--probe", PROBE, "--timeout-s", "30", "--settle-ms", "1000", *sum((["--mask", self.px(m)] for m in MASKS), []))

    def a1(self):
        vals = {name: [] for name, _ in self.variants}
        for attempt in range(13):
            if all(adaptive_done(v) for v in vals.values()):
                break
            for name, exe in self.variants:
                self.exe = exe
                self.kill_all()
                self.wait(lambda: not any(self.bench_procs()), 15)
                time.sleep(2)
                self.gate()
                r = self.echo_launch()
                if r.get("ok"):
                    vals[name].append(r["t_ready_ms"])
                    self.log(f"  A1 cold {name} {len(vals[name])}: ready {r['t_ready_ms']} ms, window {r['t_window_ms']} ms")
                else:
                    self.log(f"  A1 invalid {name}: {r}")
                self.quit()
        self.exe = self.variants[0][1]
        for name, v in vals.items():
            self.results[f"A1_cold_s{'' if name == self.o.label else ':' + name}"] = {"value": round(median(v) / 1000, 3) if v else None, "runs": len(v), "ready_ms": v}

    def a2(self):
        vals = {name: [] for name, _ in self.variants}
        for attempt in range(13):
            if all(adaptive_done(v) for v in vals.values()):
                break
            for name, exe in self.variants:
                if self.exe != exe or not self.gui():  # another build: its own daemon, warmed by one untimed launch
                    self.kill_all()
                    self.wait(lambda: not any(self.bench_procs()), 15)
                    self.exe = exe
                    self.launch()
                for _ in range(2 if len(self.variants) > 1 else 1):
                    if not self.quit():
                        self.log("  A2: quit failed")
                        self.kill_all()
                        continue
                    time.sleep(1.0)
                    self.gate()
                    r = self.echo_launch()
                    if r.get("ok"):
                        vals[name].append(r["t_ready_ms"])
                        self.log(f"  A2 relaunch {name} {len(vals[name])}: ready {r['t_ready_ms']} ms")
                    else:
                        self.log(f"  A2 invalid {name}: {r}")
        self.exe = self.variants[0][1]
        for name, v in vals.items():
            self.results[f"A2_relaunch_s{'' if name == self.o.label else ':' + name}"] = {"value": round(median(v) / 1000, 3) if v else None, "runs": len(v), "ready_ms": v}

    def a3(self, gui):
        vals = []
        for attempt in range(13):
            if adaptive_done(vals):
                break
            # Untimed: a seeded thread is on screen (its marker "unchanged" in the transcript).
            if not self.seed_thread(gui):
                self.log("  A3: seed failed")
                continue
            self.tool_json("click", "--pid", gui, "--at", "1500,200")  # composer of the old thread stays empty
            r = self.tool_json("echo", "--pid", gui, "--trigger", "combo:ctrl+n", "--region", self.px(HOME_COMPOSER), "--probe", PROBE,
                               "--absent-region", self.px(THREAD_RECT), "--absent-text", "unchanged", "--timeout-s", "30")
            if r.get("ok"):
                vals.append(r["t_ready_ms"])
                self.log(f"  A3 new thread {len(vals)}: {r['t_ready_ms']} ms")
            else:
                self.log(f"  A3 invalid: {r}")
        self.results["A3_new_thread_ms"] = {"value": median(vals), "runs": len(vals), "values": vals, "bound_ms": 67}

    def a4(self, gui):
        vals, before, onscreen = [], [], []
        for attempt in range(13):
            if adaptive_done(vals):
                break
            # As a4-first-word.ts: the new thread, 1.5 s, the prompt pasted, then straight to Enter (the
            # watch starts its capture first, as ADEMark's does).
            self.new_thread(gui)
            time.sleep(0.9)
            self.tool_json("click", "--pid", gui, "--at", self.px(HOME_CLICK))
            self.tool_json("paste", "--pid", gui, "--text", "replay:hi")
            r = self.tool_json("watch", "--pid", gui, "--trigger", "key:enter", "--region", self.px(THREAD_RECT), "--text", "LEDGERMARK", "--timeout-s", "30")
            if not r.get("ok"):
                self.log(f"  A4 invalid: {r}")
                self.snapshot("a4-timeout")
                continue
            reqs = self.replay_requests(r["t0_ns"], "hi")
            if not reqs:
                self.log("  A4 invalid: no replay request")
                continue
            t_req = reqs[0]["t_ns"]
            vals.append(r["t_found_ms"])
            before.append(round((t_req - r["t0_ns"]) / 1e6, 2))
            onscreen.append(round((r["found_ns"] - t_req) / 1e6, 2))
            self.log(f"  A4 first word {len(vals)}: {r['t_found_ms']} ms (request {before[-1]}, screen {onscreen[-1]})")
            time.sleep(2)
        self.results["A4_first_word_ms"] = {"value": median(vals), "runs": len(vals), "values": vals,
                                            "before_request_ms": median(before), "on_screen_ms": median(onscreen)}

    def sample(self, seconds, hz=4, csv=None):
        g, d, h = self.bench_procs()
        args = ["sample", "--hz", hz, "--duration-s", seconds, "--name", "diri-odin.exe"]
        for pid in g + d + h:
            args += ["--root-pid", pid]
        args += ["--agent", "claude.exe", "--agent", "node.exe"]
        if csv:
            args += ["--csv", csv]
        r = self.tool_json(*args, timeout=seconds + 120)
        # Only this copy: --name matches every diri-odin.exe, so keep ours by filtering pids in the CSV.
        return r

    def a5_a6(self, gui):
        # Settle: the app's RAM slope under 1 MB/min over 60 s, at most 10 min.
        self.tool_json("click", "--pid", gui, "--at", "1500,200")
        last = None
        for _ in range(10):
            r = self.sample_ours(60)
            if last and abs(r["app_mb_median"] - last) < 1.0:
                break
            last = r["app_mb_median"]
        r = self.sample_ours(60, csv=os.path.join(self.logs, "a5.csv"))
        self.results["A5_rest_mb"] = {"value": r["app_mb_median"], "total": r["total_mb_median"], "agents": r["agents_mb_median"], "processes": r["processes"]}
        self.results["A6_idle_cpu_pct"] = {"value": r["app_cpu_pct"], "variant": "front"}
        self.log(f"  A5 {r['app_mb_median']} MB, A6 {r['app_cpu_pct']} %")

    def sample_ours(self, seconds, csv=None, hz=4):
        g, d, h = self.bench_procs()
        args = ["sample", "--hz", hz, "--duration-s", seconds, "--agent", "claude.exe", "--agent", "node.exe"]
        for pid in g + d + h:
            args += ["--root-pid", pid]
        if csv:
            args += ["--csv", csv]
        return self.tool_json(*args, timeout=seconds + 120)

    def a7_a8(self, gui):
        def start_streams():
            for n in range(1, 6):
                self.new_thread(gui)
                self.send(gui, f"replay:stream-{n}")
                time.sleep(2)
        t = time.perf_counter_ns()
        start_streams()
        r = self.sample_ours(150, csv=os.path.join(self.logs, "a7.csv"))
        self.results["A7_load_mb"] = {"value": r["app_mb_p95"], "total_p95": r["total_mb_p95"], "agents_p95": r["agents_mb_p95"],
                                      "agent_count": r["agent_count_median"], "processes": r["processes"]}
        self.log(f"  A7 app p95 {r['app_mb_p95']} MB, total p95 {r['total_mb_p95']} MB, agents {r['agent_count_median']}")
        time.sleep(40)  # streams end (3 min each)
        start_streams()
        time.sleep(3)
        r = self.tool_json("typing", "--pid", gui, "--region", self.px(THREAD_COMPOSER), "--focus-click", self.px(THREAD_CLICK), "--count", "60", "--interval-ms", "250")
        self.results["A8_typing_p95_ms"] = {"value": r.get("p95_ms"), "p50": r.get("p50_ms"), "max": r.get("max_ms"), "missed": r.get("missed")}
        self.log(f"  A8 typing p50 {r.get('p50_ms')} p95 {r.get('p95_ms')} missed {r.get('missed')}")
        time.sleep(170)

    def a9(self):
        self.quit()
        time.sleep(60)
        g, d, h = self.bench_procs()
        r = self.sample_ours(5) if (g or d or h) else {"total_mb_median": 0, "processes": {}}
        self.results["A9_ghost_mb"] = {"value": r["total_mb_median"], "left": r.get("processes", {})}
        self.log(f"  A9 ghost {r['total_mb_median']} MB")

    def a11(self, gui):
        self.new_thread(gui)
        self.send(gui, "replay:long-2000")
        t = time.time()
        while time.time() - t < 600 and len(self.replay_requests(0, "long-2000")) < 1000:
            time.sleep(2)
        time.sleep(5)
        self.seed_thread(gui)
        opens, found = [], []
        for i in range(5):
            # The sidebar lists newest first: the long thread is second under the short one.
            r = self.tool_json("watch", "--pid", gui, "--trigger", "combo:ctrl+2", "--region", self.px(THREAD_RECT),
                               "--text", "THREAD-END", "--text", "NGTHREAEND", "--settle-ms", "1000", "--timeout-s", "20", "--allow-present",
                               # TESTS.md 1.3: the composer (its blinking caret) and the calibrated masks don't count.
                               *sum((["--mask", self.px(m)] for m in [THREAD_COMPOSER] + MASKS), []))
            if r.get("ok"):
                opens.append(r["t_settled_ms"])
                found.append(r["t_found_ms"])
            self.tool_json("keys", "--pid", gui, "--combo", "ctrl+1")
            time.sleep(1.5)
        self.results["A11_long_open_ms"] = {"value": median(opens), "values": opens, "visible_ms": found}
        self.log(f"  A11 open {opens} (end visible {found})")

    def run(self):
        tests = ALL if self.o.tests == "all" else QUICK if self.o.tests == "quick" else self.o.tests.split(",")
        self.prepare()
        self.start_replay()
        try:
            self.calibrate()
            if "A1" in tests:
                self.log("A1 cold start")
                self.a1()
            if "A2" in tests:
                self.log("A2 relaunch")
                self.a2()
            gui = self.gui() or self.launch()
            if any(t in tests for t in ("A3", "A4", "A5", "A6", "A7", "A8", "A11")):
                self.log("seeding 5 threads")
                for i in range(5):
                    self.seed_thread(gui)
            if "A3" in tests:
                self.log("A3 new thread")
                self.a3(gui)
            if "A4" in tests:
                self.log("A4 first word")
                self.a4(gui)
            if "A5" in tests or "A6" in tests:
                self.log("A5/A6 at rest")
                self.quit(); time.sleep(1); gui = self.launch(); time.sleep(3)
                self.a5_a6(gui)
            if "A11" in tests:
                self.log("A11 long thread")
                self.a11(gui)
            if "A7" in tests or "A8" in tests:
                self.log("A7/A8 five streams")
                self.a7_a8(gui)
            if "A9" in tests:
                self.log("A9 ghost weight")
                self.a9()
        finally:
            out = {"label": self.o.label, "exe": self.exe, "vs": self.variants[1][1] if len(self.variants) > 1 else None,
                   "display": self.display(), "results": self.results, "notes": sorted(set(self.notes)), "replay_stats": None}
            path = os.path.join(self.logs, "results.json")
            with open(path, "w", encoding="utf-8") as f:
                json.dump(out, f, indent=2)
            self.log(json.dumps(self.results, indent=2))
            self.log(f"results: {path}")
            if self.replay:
                self.replay.terminate()
            if not self.o.leave_running:
                self.kill_all()


def main():
    ap = argparse.ArgumentParser(description="ADEMark Track A for Diri on Windows")
    ap.add_argument("--exe", required=True)
    ap.add_argument("--ademark-dir", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--tool", default=os.path.join(HERE, "AdemarkWin", "bin", "Release", "net9.0-windows10.0.22621.0", "ademark-win.exe"))
    ap.add_argument("--tests", default="quick")
    ap.add_argument("--label", default="run")
    ap.add_argument("--port", type=int, default=18787)
    ap.add_argument("--keep-state", action="store_true")
    ap.add_argument("--leave-running", action="store_true")
    ap.add_argument("--vs", help="a second build measured in turn with --exe (A1, A2)")
    ap.add_argument("--vs-label", default="vs")
    Bench(ap.parse_args()).run()


if __name__ == "__main__":
    main()
