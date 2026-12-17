#!/usr/bin/env node
// On-screen ADEMark Track A runner for Diri Odin using zqkra/ademark's `ademark-native`
// helper and local replay fixtures (no real API calls, no sudo, never touches ~/.diri-odin
// or a running /Applications/diri.app).
//
// Prerequisites:
//   1. Clone https://github.com/zqkra/ademark and build its native helper:
//        cd <ademark> && bash bench/native/build.sh
//   2. Grant Accessibility and Screen Recording to `ademark-native` and your terminal:
//        <ademark>/bench/native/bin/ademark-native permissions   # both true
//
// Usage:
//   node scripts/bench/ademark_screen.mjs \
//     --app "build/Diri Odin.app" \
//     --ademark-dir /path/to/ademark \
//     --work /tmp/diri-ademark \
//     [--tests A1,A2,A3,A4,A5,A6,A7,A8,A9,A10,A11] \
//     [--compare "/Applications/diri.app"] \
//     [--port 18787]

import { execFileSync, spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPLAY_SCRIPT = path.join(HERE, "ademark_replay.mjs");

// Window geometry at 1600x1000 matching ADEMark's Diri Odin profile.
const WIN_SIZE = "1600x1000";
const HOME_COMPOSER = "615,375,580,55";
const HOME_CLICK = "900,404";
const THREAD_COMPOSER = "595,898,635,48";
const THREAD_CLICK = "900,922";
const THREAD_RECT = "260,50,1320,840";

const ALL_TESTS = ["A1", "A2", "A3", "A4", "A5", "A6", "A7", "A8", "A9", "A10", "A11"];
const QUICK_TESTS = ["A4", "A5", "A6", "A7", "A11"];

function usage() {
  console.log(`usage: ademark_screen.mjs --app <Diri.app> --ademark-dir <zqkra/ademark> --work <dir> [options]

Options:
  --app <path>          Path to Diri Odin .app bundle to test
  --ademark-dir <path>  Path to zqkra/ademark checkout (or set ADEMARK_DIR)
  --work <dir>          Scratch directory for isolated HOME, logs, and bench app copy
  --arena <dir>         Optional git repo directory (default: <ademark>/arena or scratch git repo)
  --tests <list>        Comma-separated subset of ${ALL_TESTS.join(",")}, or "all" / "quick" (default: quick)
  --compare <app>       Run apples-to-apples A5/A6 comparison against another .app bundle
  --port <n>            Local replay server port (default: 18787)
  -h, --help            Show this help`);
}

function parseArgs(argv) {
  const opts = {
    app: "",
    ademarkDir: process.env.ADEMARK_DIR || "",
    work: "",
    arena: "",
    tests: QUICK_TESTS,
    compare: "",
    port: 18787,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") {
      usage();
      process.exit(0);
    } else if (a === "--app") {
      opts.app = argv[++i] || "";
    } else if (a === "--ademark-dir") {
      opts.ademarkDir = argv[++i] || "";
    } else if (a === "--work") {
      opts.work = argv[++i] || "";
    } else if (a === "--arena") {
      opts.arena = argv[++i] || "";
    } else if (a === "--compare") {
      opts.compare = argv[++i] || "";
    } else if (a === "--port") {
      opts.port = Number(argv[++i]);
    } else if (a === "--tests") {
      const v = (argv[++i] || "").trim();
      if (v === "all") opts.tests = ALL_TESTS;
      else if (v === "quick") opts.tests = QUICK_TESTS;
      else opts.tests = v.split(",").map((s) => s.trim().toUpperCase()).filter(Boolean);
    } else {
      console.error(`unknown option: ${a}`);
      usage();
      process.exit(2);
    }
  }
  return opts;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
function median(arr) {
  const s = [...arr].sort((a, b) => a - b);
  const m = Math.floor(s.length / 2);
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
}
function percentile(arr, q) {
  const s = [...arr].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(s.length * q))];
}
function pbcopy(text) {
  spawnSync("pbcopy", [], { input: text, encoding: "utf8" });
}
function shellQuote(s) {
  return `'${String(s).replace(/'/g, `'\\''`)}'`;
}

function parseSamplesCsv(csvPath, guiPid = null, daemonPid = null) {
  const lines = fs.readFileSync(csvPath, "utf8").trim().split("\n");
  const ticks = new Map();
  const procCpu = new Map();
  for (let i = 1; i < lines.length; i++) {
    const p = lines[i].split(",");
    if (p.length < 12) continue;
    const t_ns = Number(p[0]);
    const pid = Number(p[1]);
    const group = p[3];
    const exe = p[4];
    const phys = Number(p[5]);
    const cpu = Number(p[7]) + Number(p[8]);
    const wk = Number(p[9]) + Number(p[10]);
    if (!ticks.has(t_ns)) {
      ticks.set(t_ns, { app: 0, appNoXpc: 0, gui: 0, daemon: 0, agents: 0, claudePids: new Set() });
    }
    const tk = ticks.get(t_ns);
    if (group === "app") {
      tk.app += phys;
      if (exe.includes("diri-odin")) {
        tk.appNoXpc += phys;
        if (guiPid && pid === guiPid) tk.gui = phys;
        if (daemonPid && pid === daemonPid) tk.daemon = phys;
      }
    } else if (group === "agents") {
      tk.agents += phys;
      if (exe.includes("claude")) tk.claudePids.add(pid);
    }
    if (!procCpu.has(pid)) procCpu.set(pid, { group, exe, firstCpu: cpu, lastCpu: cpu, firstWk: wk, lastWk: wk });
    else {
      const pc = procCpu.get(pid);
      pc.lastCpu = cpu;
      pc.lastWk = wk;
    }
  }
  const times = [...ticks.keys()].sort((a, b) => a - b);
  const wallNs = times.length > 1 ? times[times.length - 1] - times[0] : 1;
  const appArr = times.map((t) => ticks.get(t).app / 1048576);
  const appNoXpc = times.map((t) => ticks.get(t).appNoXpc / 1048576);
  const guiArr = times.map((t) => ticks.get(t).gui / 1048576);
  const dmnArr = times.map((t) => ticks.get(t).daemon / 1048576);
  const agArr = times.map((t) => ticks.get(t).agents / 1048576);
  const totArr = times.map((t) => (ticks.get(t).app + ticks.get(t).agents) / 1048576);
  const claudeCnt = times.map((t) => ticks.get(t).claudePids.size);
  let appCpuNs = 0;
  let diriOnlyCpuNs = 0;
  let appWk = 0;
  for (const pc of procCpu.values()) {
    if (pc.group === "app") {
      const d = Math.max(0, pc.lastCpu - pc.firstCpu);
      appCpuNs += d;
      if (pc.exe.includes("diri-odin")) diriOnlyCpuNs += d;
      appWk += Math.max(0, pc.lastWk - pc.firstWk);
    }
  }
  return {
    ticks: times.length,
    claude_agents_median: claudeCnt.length ? median(claudeCnt) : 0,
    app_median_mb: appArr.length ? +median(appArr).toFixed(1) : 0,
    app_no_xpc_median_mb: appNoXpc.length ? +median(appNoXpc).toFixed(1) : 0,
    gui_median_mb: guiPid && guiArr.length ? +median(guiArr).toFixed(1) : undefined,
    daemon_median_mb: daemonPid && dmnArr.length ? +median(dmnArr).toFixed(1) : undefined,
    app_p95_mb: appArr.length ? +percentile(appArr, 0.95).toFixed(1) : 0,
    agents_median_mb: agArr.length ? +median(agArr).toFixed(1) : 0,
    agents_p95_mb: agArr.length ? +percentile(agArr, 0.95).toFixed(1) : 0,
    total_median_mb: totArr.length ? +median(totArr).toFixed(1) : 0,
    total_p95_mb: totArr.length ? +percentile(totArr, 0.95).toFixed(1) : 0,
    app_cpu_pct: +((appCpuNs / wallNs) * 100).toFixed(3),
    diri_only_cpu_pct: +((diriOnlyCpuNs / wallNs) * 100).toFixed(3),
    app_wakeups_s: +(appWk / (wallNs / 1e9)).toFixed(2),
  };
}

class BenchHarness {
  constructor(opts) {
    this.opts = opts;
    this.work = path.resolve(opts.work);
    this.home = path.join(this.work, "home");
    this.logs = path.join(this.work, "logs");
    this.benchApp = path.join(this.work, "diri-bench.app");
    this.realBin = path.join(this.benchApp, "Contents", "MacOS", "diri-odin.real");
    this.launchBin = path.join(this.benchApp, "Contents", "MacOS", "diri-odin");
    // macOS AF_UNIX sun_path is capped at 104 bytes; keep socket path short in /tmp.
    this.sock = `/tmp/diri-adm-${process.pid}.sock`;
    this.state = path.join(this.home, ".diri-odin", "state.json");
    this.replayLog = path.join(this.logs, "replay.jsonl");
    this.nativeBin = path.join(path.resolve(opts.ademarkDir), "bench", "native", "bin", "ademark-native");
    this.sessionsDir = path.join(path.resolve(opts.ademarkDir), "bench", "replay", "sessions");
    this.arena = opts.arena ? path.resolve(opts.arena) : path.join(this.home, "arena", "diri");
    this.replayProc = null;
  }

  native(args, allowFail = false) {
    const res = spawnSync(this.nativeBin, args, { encoding: "utf8" });
    if (res.status !== 0 && !allowFail) {
      throw new Error(`ademark-native ${args[0]} failed (${res.status}): ${res.stdout} ${res.stderr}`);
    }
    try {
      return JSON.parse(res.stdout.trim());
    } catch {
      return { raw: res.stdout, stderr: res.stderr, status: res.status };
    }
  }

  benchEnv() {
    return {
      ...process.env,
      HOME: this.home,
      DIRI_TELEMETRY: "0",
      ANTHROPIC_BASE_URL: `http://127.0.0.1:${this.opts.port}`,
      ANTHROPIC_API_KEY: "sk-ant-replay",
    };
  }

  setupArena() {
    fs.mkdirSync(this.logs, { recursive: true });
    fs.mkdirSync(path.join(this.home, ".diri-odin"), { recursive: true });
    if (this.opts.arena) return;
    const srcArena = path.join(path.resolve(this.opts.ademarkDir), "arena");
    if (fs.existsSync(srcArena) && !fs.existsSync(this.arena)) {
      fs.mkdirSync(path.dirname(this.arena), { recursive: true });
      fs.cpSync(srcArena, this.arena, { recursive: true });
    }
    if (!fs.existsSync(this.arena)) {
      fs.mkdirSync(this.arena, { recursive: true });
      fs.writeFileSync(path.join(this.arena, "AGENTS.md"), "# Bench Repo\n");
      fs.writeFileSync(path.join(this.arena, "CLAUDE.md"), "# Bench Repo\n");
      execFileSync("git", ["init", "-q"], { cwd: this.arena });
      execFileSync("git", ["config", "user.email", "bench@local"], { cwd: this.arena });
      execFileSync("git", ["config", "user.name", "Bench"], { cwd: this.arena });
      execFileSync("git", ["add", "."], { cwd: this.arena });
      execFileSync("git", ["commit", "-q", "-m", "init"], { cwd: this.arena });
    }
  }

  installBenchApp(srcAppPath) {
    const src = path.resolve(srcAppPath);
    if (!fs.existsSync(src)) throw new Error(`app not found: ${src}`);
    fs.rmSync(this.benchApp, { recursive: true, force: true });
    fs.cpSync(src, this.benchApp, { recursive: true });

    // Distinct bundle id so macOS LaunchServices never routes events to /Applications/diri.app.
    const plist = path.join(this.benchApp, "Contents", "Info.plist");
    execFileSync("/usr/libexec/PlistBuddy", ["-c", "Set :CFBundleIdentifier com.dirijor.diri.bench", plist]);

    // Wrap the executable so stock ademark-native `open` triggers also get isolated HOME & replay env.
    fs.renameSync(this.launchBin, this.realBin);
    const wrapper = [
      "#!/bin/sh",
      `export HOME=${shellQuote(this.home)}`,
      "export DIRI_TELEMETRY=0",
      `export ANTHROPIC_BASE_URL=${shellQuote(`http://127.0.0.1:${this.opts.port}`)}`,
      "export ANTHROPIC_API_KEY=sk-ant-replay",
      `exec ${shellQuote(this.realBin)} "$@"`,
      "",
    ].join("\n");
    fs.writeFileSync(this.launchBin, wrapper, { mode: 0o755 });
    execFileSync("codesign", ["--force", "--sign", "-", this.realBin], { stdio: "ignore" });
  }

  async startReplayServer() {
    fs.writeFileSync(this.replayLog, "");
    this.replayProc = spawn(
      process.execPath,
      [
        REPLAY_SCRIPT,
        "--port", String(this.opts.port),
        "--sessions", this.sessionsDir,
        "--log", this.replayLog,
        "--worktree", this.arena,
        "--native", this.nativeBin,
      ],
      { stdio: ["ignore", "pipe", "pipe"] }
    );
    const start = Date.now();
    while (Date.now() - start < 5000) {
      try {
        const res = await fetch(`http://127.0.0.1:${this.opts.port}/_ademark/health`);
        if (res.ok) return;
      } catch {}
      await sleep(100);
    }
    throw new Error("replay server failed to start");
  }

  stopReplayServer() {
    if (this.replayProc) {
      try { this.replayProc.kill("SIGTERM"); } catch {}
      this.replayProc = null;
    }
  }

  getBenchPids() {
    const out = execFileSync("ps", ["-axo", "pid,ppid,command"], { encoding: "utf8" });
    let gui = null;
    let daemon = null;
    for (const line of out.split("\n")) {
      if (!line.includes(this.realBin)) continue;
      const m = line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/);
      if (!m) continue;
      if (m[3].includes("--daemon")) daemon = Number(m[1]);
      else gui = Number(m[1]);
    }
    return { gui, daemon };
  }

  countBenchClaudes() {
    const out = execFileSync("ps", ["-axo", "pid,command"], { encoding: "utf8" });
    const marker = path.join(this.home, ".diri-odin", "mcp");
    return out.split("\n").filter((l) => l.includes(marker) && l.includes("claude")).length;
  }

  killBenchAll() {
    const { gui, daemon } = this.getBenchPids();
    for (const p of [gui, daemon]) {
      if (p) {
        try { process.kill(p, "SIGKILL"); } catch {}
      }
    }
    const out = execFileSync("ps", ["-axo", "pid,command"], { encoding: "utf8" });
    const marker = path.join(this.home, ".diri-odin", "mcp");
    for (const line of out.split("\n")) {
      if (line.includes(marker)) {
        const m = line.trim().match(/^(\d+)/);
        if (m) {
          try { process.kill(Number(m[1]), "SIGKILL"); } catch {}
        }
      }
    }
    try { fs.unlinkSync(this.sock); } catch {}
  }

  async waitNoBenchClaude(timeoutMs = 10000) {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      if (this.countBenchClaudes() === 0) return true;
      await sleep(250);
    }
    return false;
  }

  resetState(threads = []) {
    for (const rel of [
      ".claude/projects",
      ".claude/sessions",
      ".diri-odin/mcp",
      ".diri-odin/search.sqlite",
      ".diri-odin/search.sqlite-shm",
      ".diri-odin/search.sqlite-wal",
      ".diri-odin/ui-state.json",
      ".diri-odin/window.json",
    ]) {
      try { fs.rmSync(path.join(this.home, rel), { recursive: true, force: true }); } catch {}
    }
    fs.mkdirSync(path.join(this.home, ".diri-odin"), { recursive: true });
    fs.writeFileSync(path.join(this.home, ".diri-odin", "effort.json"), JSON.stringify({ claude: "high" }));
    fs.writeFileSync(
      this.state,
      JSON.stringify(
        {
          version: 1,
          prefs: {
            onboarding_completed: true,
            dark_mode: false,
            theme_preset: 0,
            tint_surfaces: false,
            full_width: false,
            ui_zoom: 1.0,
            sidebar_side: 0,
            sidebar_width: 240.0,
            size_tier: 1,
            locale: 0,
            alerts_on: false,
            sounds_on: false,
            auto_speak: false,
            followup_mode: 0,
            default_model: "claude-opus-5-5",
            screensaver_off: true,
          },
          groups: [{ name: "diri", path: this.arena, perm_mode: "full" }],
          threads,
        },
        null,
        2
      )
    );
  }

  readReplayLines() {
    if (!fs.existsSync(this.replayLog)) return [];
    return fs.readFileSync(this.replayLog, "utf8").trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));
  }

  writeOpenTrigger() {
    const p = path.join(this.work, "open-trigger.json");
    fs.writeFileSync(
      p,
      JSON.stringify([{ kind: "open", appPath: this.benchApp, args: ["--sock", this.sock, "--state", this.state] }])
    );
    return p;
  }

  async launchDirect() {
    const child = spawn(this.realBin, ["--sock", this.sock, "--state", this.state], {
      env: this.benchEnv(),
      detached: true,
      stdio: "ignore",
    });
    child.unref();
    const start = Date.now();
    while (Date.now() - start < 10000) {
      const pids = this.getBenchPids();
      if (pids.gui && pids.daemon) {
        await sleep(600);
        this.native(["window", "--pid", String(pids.gui), "--size", WIN_SIZE, "--front"], true);
        await sleep(300);
        return pids;
      }
      await sleep(150);
    }
    throw new Error("timed out waiting for bench app and daemon to start");
  }

  writeSampleRules(gui, daemon, name = "sample-rules.json") {
    const rulesPath = path.join(this.work, name);
    const claudeVersions = path.join(os.homedir(), ".local", "share", "claude", "versions") + "/";
    fs.writeFileSync(
      rulesPath,
      JSON.stringify(
        {
          rootPids: [gui, daemon].filter(Boolean),
          bundlePaths: [this.benchApp],
          vendorDirs: [path.join(this.home, ".diri-odin")],
          agentExecutables: ["claude", "codex", claudeVersions],
          excludeNames: ["crashpad_handler"],
        },
        null,
        2
      )
    );
    return rulesPath;
  }

  async seedThread(gui, prompt = "replay:seed", isHome = false) {
    const before = this.readReplayLines().length;
    this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
    if (!isHome) {
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+n"], true);
      await sleep(220);
    }
    this.native(["click", "--pid", String(gui), "--at", HOME_CLICK], true);
    await sleep(100);
    this.native(["keys", "--pid", String(gui), "--combo", "cmd+a"], true);
    this.native(["keys", "--pid", String(gui), "--combo", "backspace"], true);
    await sleep(50);
    pbcopy(prompt);
    this.native(["keys", "--pid", String(gui), "--combo", "cmd+v"], true);
    await sleep(150);
    this.native(["keys", "--pid", String(gui), "--enter"], true);
    const start = Date.now();
    while (Date.now() - start < 15000) {
      if (this.readReplayLines().length > before) {
        await sleep(1200);
        break;
      }
      await sleep(150);
    }
    await this.waitNoBenchClaude(10000);
  }

  async runA1A2(label, reps = 5) {
    const openTrig = this.writeOpenTrigger();
    const ms = [];
    for (let r = 1; r <= reps; r++) {
      this.killBenchAll();
      await sleep(500);
      const res = this.native(
        [
          "echo", "--pid", "0", "--triggers", openTrig,
          "--region", HOME_COMPOSER, "--probe", "ademarkqz",
          "--interval-ms", "50", "--timeout-s", "15",
          "--frames", path.join(this.logs, `${label.toLowerCase()}-rep-${r}.json`),
          "--settle-cap-s", "2",
        ],
        true
      );
      if (typeof res.ms === "number" && !res.timed_out) ms.push(res.ms);
      console.log(`  ${label} rep ${r}: ${res.ms}ms`);
    }
    this.killBenchAll();
    return { reps_ms: ms, median_s: ms.length ? +(median(ms) / 1000).toFixed(3) : null };
  }

  async runA3(gui, reps = 6) {
    const trig = path.join(this.work, "a3-trigger.json");
    fs.writeFileSync(trig, JSON.stringify([{ kind: "keys", combo: "cmd+n" }]));
    const ms = [];
    for (let r = 1; r <= reps; r++) {
      this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+1"], true);
      await sleep(300);
      const res = this.native(
        [
          "echo", "--pid", String(gui), "--triggers", trig,
          "--region", HOME_COMPOSER, "--probe", "ademarkqz",
          "--interval-ms", "50", "--timeout-s", "10",
          "--frames", path.join(this.logs, `a3-rep-${r}.json`),
          "--settle-cap-s", "2",
        ],
        true
      );
      if (typeof res.ms === "number" && !res.timed_out) ms.push(res.ms);
      console.log(`  A3 rep ${r}: ${res.ms}ms`);
    }
    return { reps_ms: ms, median_ms: ms.length ? +median(ms).toFixed(1) : null };
  }

  async runA4(gui, reps = 6) {
    const sendTrig = path.join(this.work, "a4-trigger.json");
    fs.writeFileSync(sendTrig, JSON.stringify([{ kind: "enter" }]));
    const total = [];
    const before = [];
    const onScreen = [];
    for (let r = 1; r <= reps; r++) {
      this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+n"], true);
      await sleep(250);
      this.native(["click", "--pid", String(gui), "--at", HOME_CLICK], true);
      await sleep(100);
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+a"], true);
      this.native(["keys", "--pid", String(gui), "--combo", "backspace"], true);
      await sleep(50);
      pbcopy("replay:hi");
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+v"], true);
      // 350 ms paste settle (shorter than ADEMark's 500 ms) lets Home pre-warm complete initialize.
      await sleep(350);
      const beforeLines = this.readReplayLines().length;
      const w = this.native(
        [
          "watch", "--pid", String(gui), "--text", "LEDGERMARK",
          "--region", THREAD_RECT, "--triggers", sendTrig,
          "--timeout-s", "15", "--frames", path.join(this.logs, `a4-rep-${r}.json`),
        ],
        true
      );
      await sleep(1200);
      await this.waitNoBenchClaude(10000);
      const lines = this.readReplayLines().slice(beforeLines);
      const req = lines.find((l) => l.session === "hi") || lines[0];
      const beforeMs = req && w.t0_ns ? (req.t_ns - w.t0_ns) / 1e6 : null;
      const onScreenMs = req && w.seen_ns ? (w.seen_ns - req.t_ns) / 1e6 : null;
      console.log(`  A4 rep ${r}: total=${w.ms}ms before=${beforeMs?.toFixed(1)}ms on_screen=${onScreenMs?.toFixed(1)}ms`);
      if (!w.timed_out && typeof w.ms === "number") {
        total.push(w.ms);
        if (beforeMs !== null) before.push(beforeMs);
        if (onScreenMs !== null) onScreen.push(onScreenMs);
      }
    }
    return {
      total_reps_ms: total,
      total_median_ms: total.length ? +median(total).toFixed(1) : null,
      before_median_ms: before.length ? +median(before).toFixed(1) : null,
      on_screen_median_ms: onScreen.length ? +median(onScreen).toFixed(1) : null,
    };
  }

  async runA5A6(durationSec = 60) {
    this.killBenchAll();
    await sleep(500);
    const { gui, daemon } = await this.launchDirect();
    this.native(["keys", "--pid", String(gui), "--combo", "escape"], true);
    await sleep(12000);
    const rules = this.writeSampleRules(gui, daemon, "a5-rules.json");
    const csv = path.join(this.logs, "a5-a6.csv");
    this.native(["sample", "--rules", rules, "--hz", "4", "--duration-s", String(durationSec), "--csv", csv]);
    return { gui, daemon, stats: parseSamplesCsv(csv, gui, daemon) };
  }

  async runA7A8(gui, daemon, wantA8, wantA7) {
    const out = {};
    for (let s = 1; s <= 5; s++) {
      const name = `stream-${s}`;
      for (let attempt = 1; attempt <= 3; attempt++) {
        this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
        this.native(["keys", "--pid", String(gui), "--combo", "cmd+n"], true);
        await sleep(250);
        this.native(["click", "--pid", String(gui), "--at", HOME_CLICK], true);
        await sleep(100);
        this.native(["keys", "--pid", String(gui), "--combo", "cmd+a"], true);
        this.native(["keys", "--pid", String(gui), "--combo", "backspace"], true);
        await sleep(50);
        pbcopy(`replay:${name}`);
        this.native(["keys", "--pid", String(gui), "--combo", "cmd+v"], true);
        await sleep(150);
        this.native(["keys", "--pid", String(gui), "--enter"], true);
        let ok = false;
        for (let i = 0; i < 20; i++) {
          await sleep(200);
          if (this.readReplayLines().some((l) => l.session === name)) {
            ok = true;
            break;
          }
        }
        if (ok) {
          console.log(`  Started ${name} (live claudes=${this.countBenchClaudes()})`);
          break;
        }
      }
      await sleep(1000);
    }

    if (wantA8) {
      this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
      await sleep(200);
      this.native(["click", "--pid", String(gui), "--at", THREAD_CLICK], true);
      await sleep(200);
      const a8 = this.native(
        [
          "lag", "--pid", String(gui), "--region", THREAD_COMPOSER,
          "--count", "60", "--interval-ms", "250",
          "--frames", path.join(this.logs, "a8.json"),
        ],
        true
      );
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+a"], true);
      this.native(["keys", "--pid", String(gui), "--combo", "backspace"], true);
      out.A8 = {
        p50_ms: a8.p50 ?? null,
        p95_ms: a8.p95 ?? null,
        lost: a8.lost ?? null,
        count: a8.samples_ms?.length ?? 0,
      };
    }

    if (wantA7) {
      const rules = this.writeSampleRules(gui, daemon, "a7-rules.json");
      const csv = path.join(this.logs, "a7.csv");
      this.native(["sample", "--rules", rules, "--hz", "4", "--duration-s", "45", "--csv", csv]);
      out.A7 = parseSamplesCsv(csv, gui, daemon);
    }
    return out;
  }

  async runA9(gui, daemon) {
    this.native(["keys", "--pid", String(gui), "--combo", "cmd+q"], true);
    await sleep(25000);
    const rules = this.writeSampleRules(gui, daemon, "a9-rules.json");
    const csv = path.join(this.logs, "a9.csv");
    this.native(["sample", "--rules", rules, "--hz", "2", "--duration-s", "10", "--csv", csv], true);
    if (!fs.existsSync(csv)) return { ghost_mb: 0 };
    const s = parseSamplesCsv(csv, gui, daemon);
    return { ghost_mb: s.total_median_mb };
  }

  async runA11(gui, reps = 5) {
    this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
    this.native(["keys", "--pid", String(gui), "--combo", "cmd+n"], true);
    await sleep(250);
    this.native(["click", "--pid", String(gui), "--at", HOME_CLICK], true);
    await sleep(100);
    this.native(["keys", "--pid", String(gui), "--combo", "cmd+a"], true);
    this.native(["keys", "--pid", String(gui), "--combo", "backspace"], true);
    await sleep(50);
    pbcopy("replay:long-2000");
    this.native(["keys", "--pid", String(gui), "--combo", "cmd+v"], true);
    await sleep(200);
    this.native(["keys", "--pid", String(gui), "--enter"], true);
    const markers = JSON.stringify(["THREAD-END", "NGTHREAEND", "NGTHREAFEND"]);
    this.native(
      [
        "watch", "--pid", String(gui), "--texts", markers,
        "--region", THREAD_RECT, "--triggers", "[]",
        "--timeout-s", "90", "--frames", path.join(this.logs, "a11-build.json"),
      ],
      true
    );
    await this.waitNoBenchClaude(15000);
    await sleep(800);

    const openTrig = path.join(this.work, "a11-open.json");
    fs.writeFileSync(openTrig, JSON.stringify([{ kind: "keys", combo: "cmd+1" }]));
    const openMs = [];
    const scrollGaps = [];
    const scrollMax = [];
    for (let r = 1; r <= reps; r++) {
      this.native(["window", "--pid", String(gui), "--size", WIN_SIZE, "--front"], true);
      this.native(["keys", "--pid", String(gui), "--combo", "cmd+2"], true);
      await sleep(400);
      const w = this.native(
        [
          "watch", "--pid", String(gui), "--texts", markers,
          "--region", THREAD_RECT, "--triggers", openTrig,
          "--timeout-s", "10", "--frames", path.join(this.logs, `a11-open-${r}.json`),
        ],
        true
      );
      if (!w.timed_out && typeof w.ms === "number") openMs.push(w.ms);
      await sleep(250);
      const sc = this.native(
        [
          "scroll", "--pid", String(gui), "--region", THREAD_RECT,
          "--count", "20", "--hz", "60", "--lines", "3",
          "--frames", path.join(this.logs, `a11-scroll-${r}.json`),
        ],
        true
      );
      if (typeof sc.gaps_over_33ms === "number") {
        scrollGaps.push(sc.gaps_over_33ms);
        scrollMax.push(sc.max_gap_ms);
      }
      this.native(
        [
          "scroll", "--pid", String(gui), "--region", THREAD_RECT,
          "--count", "20", "--hz", "60", "--lines", "-5",
          "--frames", path.join(this.logs, `a11-back-${r}.json`),
        ],
        true
      );
      console.log(`  A11 rep ${r}: open=${w.ms}ms scroll_gaps=${sc.gaps_over_33ms} max_gap=${sc.max_gap_ms?.toFixed(1)}ms`);
    }
    return {
      open_reps_ms: openMs,
      open_median_ms: openMs.length ? +median(openMs).toFixed(1) : null,
      scroll_gaps_median: scrollGaps.length ? median(scrollGaps) : null,
      scroll_max_gap_median_ms: scrollMax.length ? +median(scrollMax).toFixed(1) : null,
    };
  }
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  if (!opts.app || !opts.ademarkDir || !opts.work) {
    usage();
    process.exit(2);
  }

  const h = new BenchHarness(opts);
  if (!fs.existsSync(h.nativeBin)) {
    console.error(`ademark-native not found at ${h.nativeBin}; run 'bash bench/native/build.sh' inside --ademark-dir`);
    process.exit(1);
  }
  const perms = h.native(["permissions"], true);
  if (!perms.accessibility || !perms.screen_recording) {
    console.error("ademark-native needs Accessibility and Screen Recording permissions:", JSON.stringify(perms));
    process.exit(1);
  }

  const cleanup = () => {
    h.killBenchAll();
    h.stopReplayServer();
  };
  process.on("SIGINT", () => { cleanup(); process.exit(130); });
  process.on("SIGTERM", () => { cleanup(); process.exit(143); });

  const results = {};
  try {
    h.setupArena();
    h.installBenchApp(opts.app);
    await h.startReplayServer();

    const want = new Set(opts.tests);

    if (opts.compare) {
      h.resetState();
      let { gui } = await h.launchDirect();
      console.log("=== Seeding 5 threads for A/B A5/A6 comparison ===");
      for (let i = 0; i < 5; i++) await h.seedThread(gui, "replay:seed", i === 0);
      h.killBenchAll();

      console.log(`=== Baseline A5/A6 (${opts.compare}) ===`);
      h.installBenchApp(opts.compare);
      results.compare_baseline = (await h.runA5A6(30)).stats;
      console.log("  baseline:", JSON.stringify(results.compare_baseline));
      h.killBenchAll();

      console.log(`=== Candidate A5/A6 (${opts.app}) ===`);
      h.installBenchApp(opts.app);
      results.compare_candidate = (await h.runA5A6(30)).stats;
      console.log("  candidate:", JSON.stringify(results.compare_candidate));
      h.killBenchAll();
    } else {
      h.resetState();
      if (want.has("A1")) {
        console.log("=== A1: Cold start (no sudo purge) ===");
        results.A1 = await h.runA1A2("A1", 5);
      }

      let { gui, daemon } = await h.launchDirect();
      console.log("=== Seeding 5 threads ===");
      for (let i = 0; i < 5; i++) await h.seedThread(gui, "replay:seed", i === 0);

      if (want.has("A2")) {
        console.log("=== A2: Relaunch ===");
        results.A2 = await h.runA1A2("A2", 5);
      }

      if (want.has("A5") || want.has("A6")) {
        console.log("=== A5/A6: Settled idle memory & CPU (60s) ===");
        const r = await h.runA5A6(60);
        gui = r.gui;
        daemon = r.daemon;
        results.A5_A6 = r.stats;
        console.log("  A5/A6:", JSON.stringify(results.A5_A6));
      } else {
        h.killBenchAll();
        ({ gui, daemon } = await h.launchDirect());
      }

      if (want.has("A3")) {
        console.log("=== A3: New thread ===");
        results.A3 = await h.runA3(gui, 6);
      }
      if (want.has("A4")) {
        console.log("=== A4: First word ===");
        results.A4 = await h.runA4(gui, 6);
        console.log("  A4:", JSON.stringify(results.A4));
      }
      if (want.has("A10")) {
        console.log("=== A10: Per-thread weight (5 vs 20 threads) ===");
        const baseMem = results.A5_A6 ? results.A5_A6.app_median_mb : (await h.runA5A6(20)).stats.app_median_mb;
        ({ gui, daemon } = h.getBenchPids());
        for (let i = 0; i < 15; i++) await h.seedThread(gui, "replay:seed", false);
        const at20 = (await h.runA5A6(30)).stats;
        ({ gui, daemon } = h.getBenchPids());
        results.A10 = {
          mb_at_5: baseMem,
          mb_at_20: at20.app_median_mb,
          mb_per_thread: +((at20.app_median_mb - baseMem) / 15).toFixed(2),
        };
        console.log("  A10:", JSON.stringify(results.A10));
      }
      if (want.has("A11")) {
        console.log("=== A11: Long thread (2,000 lines) open & scroll ===");
        results.A11 = await h.runA11(gui, 5);
        console.log("  A11:", JSON.stringify(results.A11));
      }
      if (want.has("A7") || want.has("A8")) {
        console.log("=== A7/A8: 5 concurrent streams ===");
        const r = await h.runA7A8(gui, daemon, want.has("A8"), want.has("A7"));
        Object.assign(results, r);
        console.log("  A7/A8:", JSON.stringify(r));
      }
      if (want.has("A9")) {
        console.log("=== A9: Ghost weight (25s after Cmd+Q) ===");
        results.A9 = await h.runA9(gui, daemon);
        console.log("  A9:", JSON.stringify(results.A9));
      }
    }

    const outPath = path.join(h.work, "summary.json");
    fs.writeFileSync(outPath, JSON.stringify(results, null, 2));
    console.log(`\nSaved summary to ${outPath}`);
    console.log(JSON.stringify(results, null, 2));
  } finally {
    cleanup();
  }
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
